//! Pure-Zig WebAuthn (FIDO2 / Passkeys) Verifier & Minimal RFC 8949 CBOR Decoder.
//!
//! Zero external dependencies — built entirely on `std.crypto`:
//!   - ES256  (COSE alg -7): ECDSA P-256 + SHA-256 (DER signatures, 65B uncompressed SEC1 pubkey)
//!   - EdDSA  (COSE alg -8): Ed25519 (raw 64B signatures, 32B pubkey)
//!
//! Reusable across every WormDB domain app (guest-to-passkey upgrades, multi-device passkeys,
//! discoverable/resident credentials, and cloned-authenticator signCount protection).

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Ed25519 = std.crypto.sign.Ed25519;
const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;

pub const Alg = enum(i32) {
    es256 = -7,
    ed25519 = -8,

    pub fn fromInt(v: i64) ?Alg {
        return switch (v) {
            -7 => .es256,
            -8 => .ed25519,
            else => null,
        };
    }

    pub fn name(self: Alg) []const u8 {
        return switch (self) {
            .es256 => "ES256",
            .ed25519 => "EdDSA",
        };
    }
};

pub const VerifyError = error{
    InvalidClientDataJson,
    WrongCeremonyType,
    ChallengeMismatch,
    OriginMismatch,
    InvalidCbor,
    MissingAuthData,
    AuthDataTooShort,
    RpIdHashMismatch,
    UserNotPresent,
    MissingAttestedCredentialData,
    UnsupportedAlgorithm,
    InvalidPublicKey,
    InvalidSignature,
    SignCountRollback,
    InvalidBase64Url,
    OutOfMemory,
};

pub const VerifiedRegistration = struct {
    credential_id: []u8,
    alg: Alg,
    /// Uncompressed 65-byte SEC1 point (`0x04 || x || y`) for ES256, or 32-byte key for Ed25519.
    public_key: []u8,
    sign_count: u32,
    user_verified: bool,
    backup_eligible: bool,
    backup_state: bool,

    pub fn deinit(self: *const VerifiedRegistration, alloc: std.mem.Allocator) void {
        alloc.free(self.credential_id);
        alloc.free(self.public_key);
    }
};

pub const VerifiedAssertion = struct {
    sign_count: u32,
    user_verified: bool,
    backup_eligible: bool,
    backup_state: bool,
};

/// Encode raw bytes as unpadded Base64URL (WebAuthn standard).
pub fn encodeBase64Url(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(raw.len));
    _ = std.base64.url_safe_no_pad.Encoder.encode(out, raw);
    return out;
}

/// Decode Base64URL (accepts both unpadded and standard `=`-padded variants cleanly).
pub fn decodeBase64Url(alloc: std.mem.Allocator, encoded: []const u8) VerifyError![]u8 {
    const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, encoded, " \t\r\n"), "=");
    const len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(trimmed) catch return error.InvalidBase64Url;
    const out = try alloc.alloc(u8, len);
    errdefer alloc.free(out);
    std.base64.url_safe_no_pad.Decoder.decode(out, trimmed) catch return error.InvalidBase64Url;
    return out;
}

const ClientData = struct {
    type: []const u8,
    challenge: []const u8,
    origin: []const u8,
};

fn parseAndVerifyClientData(
    alloc: std.mem.Allocator,
    client_data_json: []const u8,
    expected_type: []const u8,
    expected_challenge_b64url: []const u8,
    expected_origin: []const u8,
) VerifyError!void {
    const parsed = std.json.parseFromSlice(ClientData, alloc, client_data_json, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidClientDataJson;
    defer parsed.deinit();

    if (!std.mem.eql(u8, parsed.value.type, expected_type)) return error.WrongCeremonyType;
    if (!std.mem.eql(u8, parsed.value.challenge, expected_challenge_b64url)) return error.ChallengeMismatch;
    if (!std.mem.eql(u8, parsed.value.origin, expected_origin)) return error.OriginMismatch;
}

fn checkRpIdHash(auth_data: []const u8, expected_rp_id: []const u8) VerifyError!void {
    if (auth_data.len < 37) return error.AuthDataTooShort;
    var expected: [32]u8 = undefined;
    Sha256.hash(expected_rp_id, &expected, .{});
    if (!std.crypto.timing_safe.eql([32]u8, auth_data[0..32].*, expected)) {
        return error.RpIdHashMismatch;
    }
}

/// Verify a WebAuthn `navigator.credentials.create()` registration ceremony.
pub fn verifyRegistration(
    alloc: std.mem.Allocator,
    client_data_json: []const u8,
    attestation_object: []const u8,
    expected_challenge_b64url: []const u8,
    expected_rp_id: []const u8,
    expected_origin: []const u8,
) VerifyError!VerifiedRegistration {
    try parseAndVerifyClientData(alloc, client_data_json, "webauthn.create", expected_challenge_b64url, expected_origin);

    const auth_data = try extractAuthDataFromAttestation(attestation_object);
    try checkRpIdHash(auth_data, expected_rp_id);

    const flags = auth_data[32];
    if ((flags & 0x01) == 0) return error.UserNotPresent;
    if ((flags & 0x40) == 0) return error.MissingAttestedCredentialData;

    const sign_count = std.mem.readInt(u32, auth_data[33..37], .big);

    // Attested credential data starts at offset 37: 16B AAGUID + 2B credIdLen + credId + COSE key
    if (auth_data.len < 55) return error.AuthDataTooShort;
    const cred_id_len: usize = std.mem.readInt(u16, auth_data[53..55], .big);
    if (cred_id_len == 0 or 55 + cred_id_len >= auth_data.len) return error.AuthDataTooShort;

    const cred_id_slice = auth_data[55 .. 55 + cred_id_len];
    const cose_bytes = auth_data[55 + cred_id_len ..];

    const parsed_key = try parseCosePublicKey(alloc, cose_bytes);
    errdefer alloc.free(parsed_key.public_key);

    const cred_id_copy = try alloc.dupe(u8, cred_id_slice);
    return .{
        .credential_id = cred_id_copy,
        .alg = parsed_key.alg,
        .public_key = parsed_key.public_key,
        .sign_count = sign_count,
        .user_verified = (flags & 0x04) != 0,
        .backup_eligible = (flags & 0x08) != 0,
        .backup_state = (flags & 0x10) != 0,
    };
}

/// Verify a WebAuthn `navigator.credentials.get()` authentication ceremony.
pub fn verifyAssertion(
    alloc: std.mem.Allocator,
    client_data_json: []const u8,
    authenticator_data: []const u8,
    signature: []const u8,
    expected_challenge_b64url: []const u8,
    expected_rp_id: []const u8,
    expected_origin: []const u8,
    alg: Alg,
    stored_public_key: []const u8,
    stored_sign_count: u32,
) VerifyError!VerifiedAssertion {
    try parseAndVerifyClientData(alloc, client_data_json, "webauthn.get", expected_challenge_b64url, expected_origin);
    try checkRpIdHash(authenticator_data, expected_rp_id);

    const flags = authenticator_data[32];
    if ((flags & 0x01) == 0) return error.UserNotPresent;

    const new_sign_count = std.mem.readInt(u32, authenticator_data[33..37], .big);
    // Synced passkeys legitimately emit 0 on both registration and login; enforce strict
    // monotonicity whenever either counter is non-zero (WebAuthn §7.2 step 21).
    if ((stored_sign_count > 0 or new_sign_count > 0) and new_sign_count <= stored_sign_count) {
        return error.SignCountRollback;
    }

    var client_data_hash: [32]u8 = undefined;
    Sha256.hash(client_data_json, &client_data_hash, .{});

    const signed_data = try alloc.alloc(u8, authenticator_data.len + 32);
    defer alloc.free(signed_data);
    @memcpy(signed_data[0..authenticator_data.len], authenticator_data);
    @memcpy(signed_data[authenticator_data.len..], &client_data_hash);

    switch (alg) {
        .es256 => {
            if (stored_public_key.len != 65 or stored_public_key[0] != 0x04) return error.InvalidPublicKey;
            const pk = EcdsaP256.PublicKey.fromSec1(stored_public_key) catch return error.InvalidPublicKey;
            const sig = EcdsaP256.Signature.fromDer(signature) catch return error.InvalidSignature;
            sig.verify(signed_data, pk) catch return error.InvalidSignature;
        },
        .ed25519 => {
            if (stored_public_key.len != 32) return error.InvalidPublicKey;
            if (signature.len != 64) return error.InvalidSignature;
            const pk = Ed25519.PublicKey.fromBytes(stored_public_key[0..32].*) catch return error.InvalidPublicKey;
            const sig = Ed25519.Signature.fromBytes(signature[0..64].*);
            sig.verify(signed_data, pk) catch return error.InvalidSignature;
        },
    }

    return .{
        .sign_count = new_sign_count,
        .user_verified = (flags & 0x04) != 0,
        .backup_eligible = (flags & 0x08) != 0,
        .backup_state = (flags & 0x10) != 0,
    };
}

// ============================================================================
//  Minimal RFC 8949 CBOR Reader (AttestationObject + COSE_Key)
// ============================================================================

const CborReader = struct {
    data: []const u8,
    pos: usize = 0,

    fn readByte(self: *CborReader) VerifyError!u8 {
        if (self.pos >= self.data.len) return error.InvalidCbor;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn readSlice(self: *CborReader, len: usize) VerifyError![]const u8 {
        if (len > self.data.len - self.pos) return error.InvalidCbor;
        const s = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return s;
    }

    fn readArg(self: *CborReader, addl: u5) VerifyError!u64 {
        if (addl < 24) return addl;
        return switch (addl) {
            24 => try self.readByte(),
            25 => std.mem.readInt(u16, (try self.readSlice(2))[0..2], .big),
            26 => std.mem.readInt(u32, (try self.readSlice(4))[0..4], .big),
            27 => std.mem.readInt(u64, (try self.readSlice(8))[0..8], .big),
            else => return error.InvalidCbor,
        };
    }

    fn readInt(self: *CborReader) VerifyError!i64 {
        const b = try self.readByte();
        const major: u3 = @truncate(b >> 5);
        const addl: u5 = @truncate(b & 0x1F);
        const val = try self.readArg(addl);
        return switch (major) {
            0 => if (val <= std.math.maxInt(i64)) @intCast(val) else return error.InvalidCbor,
            1 => if (val <= std.math.maxInt(i64)) -1 - @as(i64, @intCast(val)) else return error.InvalidCbor,
            else => error.InvalidCbor,
        };
    }

    fn readBytes(self: *CborReader) VerifyError![]const u8 {
        const b = try self.readByte();
        const major: u3 = @truncate(b >> 5);
        const addl: u5 = @truncate(b & 0x1F);
        if (major != 2) return error.InvalidCbor;
        const len: usize = std.math.cast(usize, try self.readArg(addl)) orelse return error.InvalidCbor;
        return self.readSlice(len);
    }

    fn readText(self: *CborReader) VerifyError![]const u8 {
        const b = try self.readByte();
        const major: u3 = @truncate(b >> 5);
        const addl: u5 = @truncate(b & 0x1F);
        if (major != 3) return error.InvalidCbor;
        const len: usize = std.math.cast(usize, try self.readArg(addl)) orelse return error.InvalidCbor;
        return self.readSlice(len);
    }

    fn readMapLen(self: *CborReader) VerifyError!usize {
        const b = try self.readByte();
        const major: u3 = @truncate(b >> 5);
        const addl: u5 = @truncate(b & 0x1F);
        if (major != 5) return error.InvalidCbor;
        return std.math.cast(usize, try self.readArg(addl)) orelse return error.InvalidCbor;
    }

    fn skipValue(self: *CborReader, depth: usize) VerifyError!void {
        if (depth > 16) return error.InvalidCbor;
        const b = try self.readByte();
        const major: u3 = @truncate(b >> 5);
        const addl: u5 = @truncate(b & 0x1F);
        switch (major) {
            0, 1 => _ = try self.readArg(addl),
            2, 3 => {
                const len: usize = std.math.cast(usize, try self.readArg(addl)) orelse return error.InvalidCbor;
                _ = try self.readSlice(len);
            },
            4 => {
                const count: usize = std.math.cast(usize, try self.readArg(addl)) orelse return error.InvalidCbor;
                for (0..count) |_| try self.skipValue(depth + 1);
            },
            5 => {
                const count: usize = std.math.cast(usize, try self.readArg(addl)) orelse return error.InvalidCbor;
                for (0..count) |_| {
                    try self.skipValue(depth + 1);
                    try self.skipValue(depth + 1);
                }
            },
            6 => {
                _ = try self.readArg(addl);
                try self.skipValue(depth + 1);
            },
            7 => {
                if (addl < 24) return;
                switch (addl) {
                    24 => _ = try self.readSlice(1),
                    25 => _ = try self.readSlice(2),
                    26 => _ = try self.readSlice(4),
                    27 => _ = try self.readSlice(8),
                    else => return error.InvalidCbor,
                }
            },
        }
    }
};

fn extractAuthDataFromAttestation(attestation_object: []const u8) VerifyError![]const u8 {
    var r = CborReader{ .data = attestation_object };
    const map_len = try r.readMapLen();
    for (0..map_len) |_| {
        const key = try r.readText();
        if (std.mem.eql(u8, key, "authData")) {
            return try r.readBytes();
        }
        try r.skipValue(0);
    }
    return error.MissingAuthData;
}

fn parseCosePublicKey(alloc: std.mem.Allocator, cose_bytes: []const u8) VerifyError!struct { alg: Alg, public_key: []u8 } {
    var r = CborReader{ .data = cose_bytes };
    const map_len = try r.readMapLen();

    var kty: ?i64 = null;
    var alg_raw: ?i64 = null;
    var crv: ?i64 = null;
    var x_bytes: ?[]const u8 = null;
    var y_bytes: ?[]const u8 = null;

    for (0..map_len) |_| {
        const label = try r.readInt();
        switch (label) {
            1 => kty = try r.readInt(),
            3 => alg_raw = try r.readInt(),
            -1 => crv = try r.readInt(),
            -2 => x_bytes = try r.readBytes(),
            -3 => y_bytes = try r.readBytes(),
            else => try r.skipValue(0),
        }
    }

    const alg = Alg.fromInt(alg_raw orelse return error.UnsupportedAlgorithm) orelse return error.UnsupportedAlgorithm;
    switch (alg) {
        .es256 => {
            // COSE EC2 (kty=2), P-256 (crv=1)
            if (kty != 2 or crv != 1) return error.InvalidPublicKey;
            const x = x_bytes orelse return error.InvalidPublicKey;
            const y = y_bytes orelse return error.InvalidPublicKey;
            if (x.len == 0 or x.len > 32 or y.len == 0 or y.len > 32) return error.InvalidPublicKey;

            const sec1 = try alloc.alloc(u8, 65);
            errdefer alloc.free(sec1);
            @memset(sec1, 0);
            sec1[0] = 0x04;
            @memcpy(sec1[1 + (32 - x.len) .. 33], x);
            @memcpy(sec1[33 + (32 - y.len) .. 65], y);

            // Validate point is on curve P-256 immediately during registration
            _ = EcdsaP256.PublicKey.fromSec1(sec1) catch return error.InvalidPublicKey;
            return .{ .alg = .es256, .public_key = sec1 };
        },
        .ed25519 => {
            // COSE OKP (kty=1), Ed25519 (crv=6)
            if (kty != 1 or crv != 6) return error.InvalidPublicKey;
            const x = x_bytes orelse return error.InvalidPublicKey;
            if (x.len != 32) return error.InvalidPublicKey;
            _ = Ed25519.PublicKey.fromBytes(x[0..32].*) catch return error.InvalidPublicKey;
            return .{ .alg = .ed25519, .public_key = try alloc.dupe(u8, x) };
        },
    }
}

// ============================================================================
//  Unit Tests (Synthetic ES256 P-256 & Ed25519 WebAuthn Ceremonies)
// ============================================================================

fn appendCborBytes(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, bytes: []const u8) !void {
    if (bytes.len < 24) {
        try list.append(alloc, 0x40 | @as(u8, @intCast(bytes.len)));
    } else if (bytes.len <= 255) {
        try list.appendSlice(alloc, &.{ 0x58, @intCast(bytes.len) });
    } else {
        var hdr: [3]u8 = .{ 0x59, 0, 0 };
        std.mem.writeInt(u16, hdr[1..3], @intCast(bytes.len), .big);
        try list.appendSlice(alloc, &hdr);
    }
    try list.appendSlice(alloc, bytes);
}

fn appendCborText(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, text: []const u8) !void {
    try list.append(alloc, 0x60 | @as(u8, @intCast(text.len)));
    try list.appendSlice(alloc, text);
}

test "webauthn ES256 (P-256) registration and assertion roundtrip + signCount guard" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const kp = EcdsaP256.KeyPair.generate(std.Io.Threaded.global_single_threaded.io());
    const sec1 = kp.public_key.toUncompressedSec1();
    const x = sec1[1..33];
    const y = sec1[33..65];

    const rp_id = "apexwake.wormdb.dev";
    const origin = "https://apexwake.wormdb.dev";
    const challenge_b64 = try encodeBase64Url(alloc, "0123456789abcdef0123456789abcdef");
    defer alloc.free(challenge_b64);

    // 1. Build COSE_Key CBOR map: { 1: 2, 3: -7, -1: 1, -2: x, -3: y }
    var cose: std.ArrayListUnmanaged(u8) = .empty;
    defer cose.deinit(alloc);
    try cose.append(alloc, 0xA5); // map(5)
    try cose.appendSlice(alloc, &.{ 0x01, 0x02 }); // 1: 2 (EC2)
    try cose.appendSlice(alloc, &.{ 0x03, 0x26 }); // 3: -7 (ES256 -> major 1, arg 6)
    try cose.appendSlice(alloc, &.{ 0x20, 0x01 }); // -1: 1 (P-256)
    try cose.append(alloc, 0x21); // -2
    try appendCborBytes(&cose, alloc, x);
    try cose.append(alloc, 0x22); // -3
    try appendCborBytes(&cose, alloc, y);

    // 2. Build authData: rpIdHash(32) + flags(UP|UV|AT=0x45) + signCount(1) + aaguid(16) + credLen(2) + credId + cose
    var auth_data: std.ArrayListUnmanaged(u8) = .empty;
    defer auth_data.deinit(alloc);
    var rp_hash: [32]u8 = undefined;
    Sha256.hash(rp_id, &rp_hash, .{});
    try auth_data.appendSlice(alloc, &rp_hash);
    try auth_data.append(alloc, 0x45); // UP | UV | AT
    try auth_data.appendSlice(alloc, &.{ 0, 0, 0, 1 }); // signCount = 1
    const aaguid = std.mem.zeroes([16]u8);
    try auth_data.appendSlice(alloc, &aaguid);
    const cred_id = "cred-es256-001";
    var clen: [2]u8 = undefined;
    std.mem.writeInt(u16, &clen, cred_id.len, .big);
    try auth_data.appendSlice(alloc, &clen);
    try auth_data.appendSlice(alloc, cred_id);
    try auth_data.appendSlice(alloc, cose.items);

    // 3. Build CBOR attestationObject: { "fmt": "none", "attStmt": {}, "authData": auth_data }
    var att: std.ArrayListUnmanaged(u8) = .empty;
    defer att.deinit(alloc);
    try att.append(alloc, 0xA3); // map(3)
    try appendCborText(&att, alloc, "fmt");
    try appendCborText(&att, alloc, "none");
    try appendCborText(&att, alloc, "attStmt");
    try att.append(alloc, 0xA0); // empty map
    try appendCborText(&att, alloc, "authData");
    try appendCborBytes(&att, alloc, auth_data.items);

    const reg_client_data = try std.fmt.allocPrint(
        alloc,
        "{{\"type\":\"webauthn.create\",\"challenge\":\"{s}\",\"origin\":\"{s}\"}}",
        .{ challenge_b64, origin },
    );
    defer alloc.free(reg_client_data);

    const reg = try verifyRegistration(alloc, reg_client_data, att.items, challenge_b64, rp_id, origin);
    defer reg.deinit(alloc);

    try testing.expectEqual(Alg.es256, reg.alg);
    try testing.expectEqualStrings(cred_id, reg.credential_id);
    try testing.expectEqualSlices(u8, &sec1, reg.public_key);
    try testing.expectEqual(@as(u32, 1), reg.sign_count);
    try testing.expect(reg.user_verified);

    // 4. Verify assertion ceremony with signCount = 2
    const get_client_data = try std.fmt.allocPrint(
        alloc,
        "{{\"type\":\"webauthn.get\",\"challenge\":\"{s}\",\"origin\":\"{s}\"}}",
        .{ challenge_b64, origin },
    );
    defer alloc.free(get_client_data);

    var get_auth_data: [37]u8 = undefined;
    @memcpy(get_auth_data[0..32], &rp_hash);
    get_auth_data[32] = 0x05; // UP | UV
    std.mem.writeInt(u32, get_auth_data[33..37], 2, .big);

    var cd_hash: [32]u8 = undefined;
    Sha256.hash(get_client_data, &cd_hash, .{});
    var signed: [69]u8 = undefined;
    @memcpy(signed[0..37], &get_auth_data);
    @memcpy(signed[37..69], &cd_hash);

    const sig = try kp.sign(&signed, null);
    var der_buf: [EcdsaP256.Signature.der_encoded_length_max]u8 = undefined;
    const der = sig.toDer(&der_buf);

    const res = try verifyAssertion(
        alloc,
        get_client_data,
        &get_auth_data,
        der,
        challenge_b64,
        rp_id,
        origin,
        reg.alg,
        reg.public_key,
        reg.sign_count,
    );
    try testing.expectEqual(@as(u32, 2), res.sign_count);
    try testing.expect(res.user_verified);

    // 5. Replaying same signCount = 2 must fail with SignCountRollback
    try testing.expectError(error.SignCountRollback, verifyAssertion(
        alloc,
        get_client_data,
        &get_auth_data,
        der,
        challenge_b64,
        rp_id,
        origin,
        reg.alg,
        reg.public_key,
        2,
    ));

    // 6. Wrong origin must fail
    try testing.expectError(error.OriginMismatch, verifyAssertion(
        alloc,
        get_client_data,
        &get_auth_data,
        der,
        challenge_b64,
        rp_id,
        "https://evil.example",
        reg.alg,
        reg.public_key,
        reg.sign_count,
    ));
}

test "webauthn Ed25519 (EdDSA) registration and synced-passkey signCount=0 roundtrip" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const kp = Ed25519.KeyPair.generate(std.Io.Threaded.global_single_threaded.io());
    const pub_bytes = kp.public_key.toBytes();

    const rp_id = "localhost";
    const origin = "http://localhost:8088";
    const challenge_b64 = "test-ed25519-challenge";

    var cose: std.ArrayListUnmanaged(u8) = .empty;
    defer cose.deinit(alloc);
    try cose.append(alloc, 0xA4); // map(4)
    try cose.appendSlice(alloc, &.{ 0x01, 0x01 }); // 1: 1 (OKP)
    try cose.appendSlice(alloc, &.{ 0x03, 0x27 }); // 3: -8 (EdDSA -> major 1, arg 7)
    try cose.appendSlice(alloc, &.{ 0x20, 0x06 }); // -1: 6 (Ed25519)
    try cose.append(alloc, 0x21); // -2
    try appendCborBytes(&cose, alloc, &pub_bytes);

    var auth_data: std.ArrayListUnmanaged(u8) = .empty;
    defer auth_data.deinit(alloc);
    var rp_hash: [32]u8 = undefined;
    Sha256.hash(rp_id, &rp_hash, .{});
    try auth_data.appendSlice(alloc, &rp_hash);
    try auth_data.append(alloc, 0x5D); // UP | UV | BE | BS | AT
    try auth_data.appendSlice(alloc, &.{ 0, 0, 0, 0 }); // signCount = 0 (synced passkey!)
    const aaguid = std.mem.zeroes([16]u8);
    try auth_data.appendSlice(alloc, &aaguid);
    const cred_id = "cred-ed25519-sync";
    var clen: [2]u8 = undefined;
    std.mem.writeInt(u16, &clen, cred_id.len, .big);
    try auth_data.appendSlice(alloc, &clen);
    try auth_data.appendSlice(alloc, cred_id);
    try auth_data.appendSlice(alloc, cose.items);

    var att: std.ArrayListUnmanaged(u8) = .empty;
    defer att.deinit(alloc);
    try att.append(alloc, 0xA1); // map(1)
    try appendCborText(&att, alloc, "authData");
    try appendCborBytes(&att, alloc, auth_data.items);

    const reg_cd = "{\"type\":\"webauthn.create\",\"challenge\":\"test-ed25519-challenge\",\"origin\":\"http://localhost:8088\"}";
    const reg = try verifyRegistration(alloc, reg_cd, att.items, challenge_b64, rp_id, origin);
    defer reg.deinit(alloc);

    try testing.expectEqual(Alg.ed25519, reg.alg);
    try testing.expect(reg.backup_eligible and reg.backup_state);

    const get_cd = "{\"type\":\"webauthn.get\",\"challenge\":\"test-ed25519-challenge\",\"origin\":\"http://localhost:8088\"}";
    var get_ad: [37]u8 = undefined;
    @memcpy(get_ad[0..32], &rp_hash);
    get_ad[32] = 0x1D; // UP | UV | BE | BS
    std.mem.writeInt(u32, get_ad[33..37], 0, .big);

    var cd_hash: [32]u8 = undefined;
    Sha256.hash(get_cd, &cd_hash, .{});
    var signed: [69]u8 = undefined;
    @memcpy(signed[0..37], &get_ad);
    @memcpy(signed[37..69], &cd_hash);

    const sig = try kp.sign(&signed, null);
    const sig_bytes = sig.toBytes();

    const res = try verifyAssertion(alloc, get_cd, &get_ad, &sig_bytes, challenge_b64, rp_id, origin, reg.alg, reg.public_key, 0);
    try testing.expectEqual(@as(u32, 0), res.sign_count);
    try testing.expect(res.backup_state);
}
