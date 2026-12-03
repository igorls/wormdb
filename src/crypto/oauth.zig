//! Pure-Zig OAuth 2.0 + PKCE (RFC 7636 S256) & Transactional Email Helper for WormDB Domains.
//!
//! Zero external dependencies — built directly on Zig's `std.http.Client` (TLS 1.3) and `std.crypto`:
//!   - RFC 7636 PKCE (`S256`) verifier & challenge generation
//!   - Built-in provider presets for Google, Discord, and GitHub
//!   - Authorization URL construction, token code exchange, and normalized `OAuthIdentity` parsing
//!   - Generic Resend HTTPS email helper for passwordless magic-link recovery
//!
//! IMPORTANT: Always invoke outbound HTTPS helpers (`exchangeAndFetchIdentity`, `sendEmailResend`)
//! while holding ZERO WormDB shard locks.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Provider = enum {
    google,
    discord,
    github,

    pub fn fromStr(s: []const u8) ?Provider {
        if (std.ascii.eqlIgnoreCase(s, "google")) return .google;
        if (std.ascii.eqlIgnoreCase(s, "discord")) return .discord;
        if (std.ascii.eqlIgnoreCase(s, "github")) return .github;
        return null;
    }

    pub fn name(self: Provider) []const u8 {
        return switch (self) {
            .google => "google",
            .discord => "discord",
            .github => "github",
        };
    }

    pub fn authorizeUrl(self: Provider) []const u8 {
        return switch (self) {
            .google => "https://accounts.google.com/o/oauth2/v2/auth",
            .discord => "https://discord.com/api/oauth2/authorize",
            .github => "https://github.com/login/oauth/authorize",
        };
    }

    pub fn tokenUrl(self: Provider) []const u8 {
        return switch (self) {
            .google => "https://oauth2.googleapis.com/token",
            .discord => "https://discord.com/api/oauth2/token",
            .github => "https://github.com/login/oauth/access_token",
        };
    }

    pub fn userInfoUrl(self: Provider) []const u8 {
        return switch (self) {
            .google => "https://openidconnect.googleapis.com/v1/userinfo",
            .discord => "https://discord.com/api/users/@me",
            .github => "https://api.github.com/user",
        };
    }

    pub fn defaultScope(self: Provider) []const u8 {
        return switch (self) {
            .google => "openid email profile",
            .discord => "identify email",
            .github => "read:user user:email",
        };
    }
};

pub const ProviderConfig = struct {
    client_id: []const u8 = "",
    client_secret: []const u8 = "",

    pub fn isConfigured(self: ProviderConfig) bool {
        return self.client_id.len > 0 and self.client_secret.len > 0;
    }
};

pub const OAuthIdentity = struct {
    provider: Provider,
    sub: []const u8,
    email: []const u8 = "",
    email_verified: bool = false,
    display_name: []const u8 = "",
    avatar_url: []const u8 = "",
};

pub const OAuthError = error{
    ProviderNotConfigured,
    TokenExchangeFailed,
    MissingAccessToken,
    UserInfoFailed,
    InvalidUserInfo,
    HttpError,
    EmailFailed,
    OutOfMemory,
};

// ============================================================================
//  RFC 7636 PKCE & URL Encoding Helpers
// ============================================================================

/// RFC 3986 percent-encoding for URL query & `application/x-www-form-urlencoded` fields.
pub fn percentEncode(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    const hex = "0123456789ABCDEF";
    for (input) |c| {
        const unreserved = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '-' or c == '_' or c == '.' or c == '~';
        if (unreserved) {
            try out.append(alloc, c);
        } else {
            try out.appendSlice(alloc, &.{ '%', hex[c >> 4], hex[c & 0x0F] });
        }
    }
    return try out.toOwnedSlice(alloc);
}

/// RFC 3986 percent-decoding (also decodes `+` as space for query parameters).
pub fn percentDecode(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (c == '+') {
            try out.append(alloc, ' ');
        } else if (c == '%' and i + 2 < input.len) {
            const hi = fromHex(input[i + 1]);
            const lo = fromHex(input[i + 2]);
            if (hi != null and lo != null) {
                try out.append(alloc, (hi.? << 4) | lo.?);
                i += 2;
                continue;
            }
            try out.append(alloc, c);
        } else {
            try out.append(alloc, c);
        }
    }
    return try out.toOwnedSlice(alloc);
}

fn fromHex(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' and c <= 'F') return 10 + (c - 'A');
    return null;
}

/// Generate a 43-character high-entropy Base64URL PKCE code_verifier (32 random bytes).
pub fn generateCodeVerifier(alloc: std.mem.Allocator) ![]u8 {
    var raw: [32]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&raw);
    const out = try alloc.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(raw.len));
    _ = std.base64.url_safe_no_pad.Encoder.encode(out, &raw);
    return out;
}

/// Compute `BASE64URL(SHA256(code_verifier))` per RFC 7636 §4.2 (S256).
pub fn computeCodeChallengeS256(alloc: std.mem.Allocator, verifier: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(verifier, &digest, .{});
    const out = try alloc.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(digest.len));
    _ = std.base64.url_safe_no_pad.Encoder.encode(out, &digest);
    return out;
}

/// Build the provider's OAuth 2.0 Authorization Code + PKCE redirect URL.
pub fn buildAuthorizeUrl(
    alloc: std.mem.Allocator,
    provider: Provider,
    client_id: []const u8,
    redirect_uri: []const u8,
    state: []const u8,
    code_challenge: []const u8,
) ![]u8 {
    const enc_cid = try percentEncode(alloc, client_id);
    defer alloc.free(enc_cid);
    const enc_redir = try percentEncode(alloc, redirect_uri);
    defer alloc.free(enc_redir);
    const enc_scope = try percentEncode(alloc, provider.defaultScope());
    defer alloc.free(enc_scope);
    const enc_state = try percentEncode(alloc, state);
    defer alloc.free(enc_state);
    const enc_chal = try percentEncode(alloc, code_challenge);
    defer alloc.free(enc_chal);

    return std.fmt.allocPrint(
        alloc,
        "{s}?response_type=code&client_id={s}&redirect_uri={s}&scope={s}&state={s}&code_challenge={s}&code_challenge_method=S256",
        .{ provider.authorizeUrl(), enc_cid, enc_redir, enc_scope, enc_state, enc_chal },
    );
}

// ============================================================================
//  Provider UserInfo Parsing (Pure & Unit-Testable)
// ============================================================================

fn jsonString(obj: std.json.ObjectMap, field: []const u8) []const u8 {
    const v = obj.get(field) orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

fn jsonBool(obj: std.json.ObjectMap, field: []const u8) bool {
    const v = obj.get(field) orelse return false;
    return switch (v) {
        .bool => |b| b,
        else => false,
    };
}

/// Parse normalized `OAuthIdentity` from Google, Discord, or GitHub userinfo JSON.
/// Returned slices are allocated in `alloc`.
pub fn parseUserInfo(alloc: std.mem.Allocator, provider: Provider, body: []const u8) OAuthError!OAuthIdentity {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return error.InvalidUserInfo;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidUserInfo;
    const obj = parsed.value.object;

    switch (provider) {
        .google => {
            const sub = jsonString(obj, "sub");
            if (sub.len == 0) return error.InvalidUserInfo;
            return .{
                .provider = .google,
                .sub = try alloc.dupe(u8, sub),
                .email = try alloc.dupe(u8, jsonString(obj, "email")),
                .email_verified = jsonBool(obj, "email_verified"),
                .display_name = try alloc.dupe(u8, jsonString(obj, "name")),
                .avatar_url = try alloc.dupe(u8, jsonString(obj, "picture")),
            };
        },
        .discord => {
            const id = jsonString(obj, "id");
            if (id.len == 0) return error.InvalidUserInfo;
            const global_name = jsonString(obj, "global_name");
            const username = jsonString(obj, "username");
            const display = if (global_name.len > 0) global_name else username;
            return .{
                .provider = .discord,
                .sub = try alloc.dupe(u8, id),
                .email = try alloc.dupe(u8, jsonString(obj, "email")),
                .email_verified = jsonBool(obj, "verified"),
                .display_name = try alloc.dupe(u8, display),
                .avatar_url = "",
            };
        },
        .github => {
            const id_val = obj.get("id") orelse return error.InvalidUserInfo;
            const sub = switch (id_val) {
                .integer => |n| try std.fmt.allocPrint(alloc, "{d}", .{n}),
                .string => |s| try alloc.dupe(u8, s),
                else => return error.InvalidUserInfo,
            };
            if (sub.len == 0) return error.InvalidUserInfo;
            const login = jsonString(obj, "login");
            const name = jsonString(obj, "name");
            const display = if (login.len > 0) login else name;
            return .{
                .provider = .github,
                .sub = sub,
                .email = try alloc.dupe(u8, jsonString(obj, "email")),
                .email_verified = false,
                .display_name = try alloc.dupe(u8, display),
                .avatar_url = try alloc.dupe(u8, jsonString(obj, "avatar_url")),
            };
        },
    }
}

// ============================================================================
//  Outbound TLS 1.3 HTTPS Operations (std.http.Client)
// ============================================================================

fn httpFetchBytes(
    alloc: std.mem.Allocator,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    extra_headers: []const std.http.Header,
) !struct { status: std.http.Status, body: []u8 } {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();

    var client = std.http.Client{
        .allocator = alloc,
        .io = threaded.io(),
    };
    defer client.deinit();

    var aw = std.Io.Writer.Allocating.init(alloc);
    errdefer aw.deinit();

    const res = client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = payload,
        .extra_headers = extra_headers,
        .response_writer = &aw.writer,
    }) catch return error.HttpError;

    const body = try aw.toOwnedSlice();
    return .{ .status = res.status, .body = body };
}

/// Exchange an OAuth 2.0 Authorization Code + PKCE verifier for an access token and fetch user identity.
/// Caller MUST NOT hold any WormDB shard locks.
pub fn exchangeAndFetchIdentity(
    alloc: std.mem.Allocator,
    provider: Provider,
    cfg: ProviderConfig,
    code: []const u8,
    redirect_uri: []const u8,
    code_verifier: []const u8,
) OAuthError!OAuthIdentity {
    if (!cfg.isConfigured()) return error.ProviderNotConfigured;

    const enc_code = try percentEncode(alloc, code);
    defer alloc.free(enc_code);
    const enc_cid = try percentEncode(alloc, cfg.client_id);
    defer alloc.free(enc_cid);
    const enc_sec = try percentEncode(alloc, cfg.client_secret);
    defer alloc.free(enc_sec);
    const enc_redir = try percentEncode(alloc, redirect_uri);
    defer alloc.free(enc_redir);
    const enc_ver = try percentEncode(alloc, code_verifier);
    defer alloc.free(enc_ver);

    const form_body = try std.fmt.allocPrint(
        alloc,
        "grant_type=authorization_code&code={s}&client_id={s}&client_secret={s}&redirect_uri={s}&code_verifier={s}",
        .{ enc_code, enc_cid, enc_sec, enc_redir, enc_ver },
    );
    defer alloc.free(form_body);

    const tok_headers = [_]std.http.Header{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        .{ .name = "User-Agent", .value = "WormDB-OAuth/1.0" },
    };
    const tok_resp = httpFetchBytes(alloc, .POST, provider.tokenUrl(), form_body, &tok_headers) catch return error.TokenExchangeFailed;
    defer alloc.free(tok_resp.body);
    if (tok_resp.status != .ok) return error.TokenExchangeFailed;

    const tok_parsed = std.json.parseFromSlice(std.json.Value, alloc, tok_resp.body, .{}) catch return error.TokenExchangeFailed;
    defer tok_parsed.deinit();
    if (tok_parsed.value != .object) return error.TokenExchangeFailed;
    const access_token = jsonString(tok_parsed.value.object, "access_token");
    if (access_token.len == 0) return error.MissingAccessToken;

    const bearer = try std.fmt.allocPrint(alloc, "Bearer {s}", .{access_token});
    defer alloc.free(bearer);
    const ui_headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = bearer },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "User-Agent", .value = "WormDB-OAuth/1.0" },
    };
    const ui_resp = httpFetchBytes(alloc, .GET, provider.userInfoUrl(), null, &ui_headers) catch return error.UserInfoFailed;
    defer alloc.free(ui_resp.body);
    if (ui_resp.status != .ok) return error.UserInfoFailed;

    return try parseUserInfo(alloc, provider, ui_resp.body);
}

/// Send a transactional email via Resend's HTTPS API (`https://api.resend.com/emails`) in pure Zig.
/// Caller MUST NOT hold any WormDB shard locks.
pub fn sendEmailResend(
    alloc: std.mem.Allocator,
    api_key: []const u8,
    from_addr: []const u8,
    to_addr: []const u8,
    subject: []const u8,
    text_body: []const u8,
) OAuthError!void {
    if (api_key.len == 0 or from_addr.len == 0 or to_addr.len == 0) return error.EmailFailed;

    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(alloc);
    try payload.appendSlice(alloc, "{\"from\":");
    try appendJsonStr(&payload, alloc, from_addr);
    try payload.appendSlice(alloc, ",\"to\":[");
    try appendJsonStr(&payload, alloc, to_addr);
    try payload.appendSlice(alloc, "],\"subject\":");
    try appendJsonStr(&payload, alloc, subject);
    try payload.appendSlice(alloc, ",\"text\":");
    try appendJsonStr(&payload, alloc, text_body);
    try payload.append(alloc, '}');

    const bearer = try std.fmt.allocPrint(alloc, "Bearer {s}", .{api_key});
    defer alloc.free(bearer);
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = bearer },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "User-Agent", .value = "WormDB-Mailer/1.0" },
    };
    const resp = httpFetchBytes(alloc, .POST, "https://api.resend.com/emails", payload.items, &headers) catch return error.EmailFailed;
    defer alloc.free(resp.body);
    if (@intFromEnum(resp.status) < 200 or @intFromEnum(resp.status) >= 300) return error.EmailFailed;
}

fn appendJsonStr(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    try out.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            else => if (c >= 0x20) try out.append(alloc, c),
        }
    }
    try out.append(alloc, '"');
}

// ============================================================================
//  Unit Tests
// ============================================================================

test "PKCE S256 matches RFC 7636 Appendix B test vector" {
    const testing = std.testing;
    // RFC 7636 Appendix B exact verifier -> challenge
    const verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    const challenge = try computeCodeChallengeS256(testing.allocator, verifier);
    defer testing.allocator.free(challenge);
    try testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", challenge);
}

test "percentEncode/Decode and buildAuthorizeUrl" {
    const testing = std.testing;
    const enc = try percentEncode(testing.allocator, "https://apexwake.wormdb.dev/auth/callback/google?a=1 b");
    defer testing.allocator.free(enc);
    const dec = try percentDecode(testing.allocator, enc);
    defer testing.allocator.free(dec);
    try testing.expectEqualStrings("https://apexwake.wormdb.dev/auth/callback/google?a=1 b", dec);

    const url = try buildAuthorizeUrl(
        testing.allocator,
        .discord,
        "cid_123",
        "https://apexwake.wormdb.dev/auth/callback/discord",
        "st_abc",
        "chal_xyz",
    );
    defer testing.allocator.free(url);
    try testing.expect(std.mem.startsWith(u8, url, "https://discord.com/api/oauth2/authorize?"));
    try testing.expect(std.mem.indexOf(u8, url, "code_challenge=chal_xyz") != null);
    try testing.expect(std.mem.indexOf(u8, url, "code_challenge_method=S256") != null);
}

test "parseUserInfo normalizes Google, Discord, and GitHub payloads" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const g = try parseUserInfo(alloc, .google, "{\"sub\":\"10987654321\",\"email\":\"rider@example.com\",\"email_verified\":true,\"name\":\"Apex Rider\"}");
    defer {
        alloc.free(g.sub);
        alloc.free(g.email);
        alloc.free(g.display_name);
        alloc.free(g.avatar_url);
    }
    try testing.expectEqualStrings("10987654321", g.sub);
    try testing.expect(g.email_verified);
    try testing.expectEqualStrings("Apex Rider", g.display_name);

    const d = try parseUserInfo(alloc, .discord, "{\"id\":\"99887766\",\"username\":\"wave_king\",\"global_name\":\"Wave King\",\"email\":\"d@example.com\",\"verified\":true}");
    defer {
        alloc.free(d.sub);
        alloc.free(d.email);
        alloc.free(d.display_name);
    }
    try testing.expectEqualStrings("99887766", d.sub);
    try testing.expectEqualStrings("Wave King", d.display_name);

    const gh = try parseUserInfo(alloc, .github, "{\"id\":424242,\"login\":\"hydrodev\",\"name\":\"Hydro\",\"avatar_url\":\"https://avatars.example/1\"}");
    defer {
        alloc.free(gh.sub);
        alloc.free(gh.email);
        alloc.free(gh.display_name);
        alloc.free(gh.avatar_url);
    }
    try testing.expectEqualStrings("424242", gh.sub);
    try testing.expectEqualStrings("hydrodev", gh.display_name);
}
