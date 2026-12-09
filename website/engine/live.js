// The WormDB engine, compiled to WebAssembly, driven from the page.
//
// Everything here calls the real FFI exported by `zig build wasm` (see docs/wasm.md):
// append_log, append_log_verify, set, delete, proof bundles. Nothing is simulated.
// The store is opened with persistence=none, so it lives in this tab's memory only.
import { createWasi } from "./wasi-shim.mjs";

const OK = 0;
const PERSIST_NONE = 2;
const RECEIPT = 144; // u64 seq, u64 ingest_ms, prev[32], payload[32], event[32], record[32]
const REPORT = 48; // usize count, u64 last_seq, head[32]
const INFO = 104; // c_int kind, u64 from, u64 to, usize records, usize checkpoints, c_int acc_kind, root[32], cp_hash[32]

const enc = new TextEncoder();
const dec = new TextDecoder();

export const hex = (bytes) => Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");

async function sha256(bytes) {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
}

// Ed25519 key for signing checkpoints, made in this tab. The engine takes Zig's 64-byte secret
// key layout: the 32-byte seed followed by the 32-byte public key.
async function makeSigningKey() {
  const kp = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
  const pub = new Uint8Array(await crypto.subtle.exportKey("raw", kp.publicKey));
  const pkcs8 = new Uint8Array(await crypto.subtle.exportKey("pkcs8", kp.privateKey));
  const secret = new Uint8Array(64);
  secret.set(pkcs8.subarray(pkcs8.length - 32), 0);
  secret.set(pub, 32);
  return { pub, secret };
}

async function instantiate(module) {
  const memRef = {};
  const inst = await WebAssembly.instantiate(module, { wasi_snapshot_preview1: createWasi(memRef) });
  memRef.buffer = inst.exports.memory;
  return inst.exports;
}

export async function boot(source) {
  const t0 = performance.now();
  let module;
  let bytes = 0;
  if (source instanceof ArrayBuffer || ArrayBuffer.isView(source)) {
    bytes = source.byteLength;
    module = await WebAssembly.compile(source);
  } else {
    const res = await fetch(source);
    if (!res.ok) throw new Error(`fetch ${source}: ${res.status}`);
    const buf = await res.arrayBuffer();
    bytes = buf.byteLength;
    module = await WebAssembly.compile(buf);
  }
  const ex = await instantiate(module);
  return new Engine(ex, module, { bytes, bootMs: performance.now() - t0 });
}

class Engine {
  constructor(ex, module, stats) {
    this.ex = ex;
    this.module = module;
    this.stats = stats;
    this.version = this.#cstr(ex.wormdb_version());
    const dir = this.#str("mem");
    this.db = ex.wormdb_open(dir.ptr, PERSIST_NONE);
    this.#free(dir);
    if (!this.db) throw new Error("wormdb_open failed");
    this.key = null;
  }

  #mem() { return new Uint8Array(this.ex.memory.buffer); }
  #dv() { return new DataView(this.ex.memory.buffer); }
  #alloc(n) {
    const ptr = this.ex.wormdb_alloc(Math.max(n, 1));
    if (!ptr) throw new Error(`wormdb_alloc(${n}) failed`);
    return { ptr, len: n };
  }
  #free(buf) { if (buf && buf.ptr) this.ex.wormdb_free(buf.ptr, Math.max(buf.len, 1)); }
  #bytes(b) {
    const buf = this.#alloc(b.length);
    this.#mem().set(b, buf.ptr);
    return buf;
  }
  #str(s) {
    const b = enc.encode(s);
    const buf = this.#alloc(b.length + 1);
    const m = this.#mem();
    m.set(b, buf.ptr);
    m[buf.ptr + b.length] = 0;
    return { ptr: buf.ptr, len: b.length, cap: b.length + 1 };
  }
  #freeStr(s) { this.ex.wormdb_free(s.ptr, s.cap); }
  #cstr(ptr) {
    const m = this.#mem();
    let end = ptr;
    while (m[end] !== 0) end++;
    return dec.decode(m.subarray(ptr, end));
  }
  #copy(ptr, len) { return this.#mem().slice(ptr, ptr + len); }
  // Runs `fn` with temporary byte buffers that are released afterwards.
  #with(inputs, fn) {
    const bufs = inputs.map((x) => (typeof x === "string" ? this.#str(x) : this.#bytes(x)));
    try { return fn(...bufs); } finally {
      for (const b of bufs) (b.cap ? this.#freeStr(b) : this.#free(b));
    }
  }

  appendLog(logId, payload) {
    const out = this.#alloc(RECEIPT);
    try {
      const rc = this.#with([logId, payload], (l, p) =>
        this.ex.wormdb_append_log(this.db, l.ptr, l.len, p.ptr, p.len, 0, 0, 0n, out.ptr));
      if (rc !== OK) return { rc };
      return { rc, ...this.#receipt(out.ptr) };
    } finally { this.#free(out); }
  }

  #receipt(ptr) {
    const dv = this.#dv();
    return {
      seq: Number(dv.getBigUint64(ptr, true)),
      time: Number(dv.getBigUint64(ptr + 8, true)),
      prev: hex(this.#copy(ptr + 16, 32)),
      payloadHash: hex(this.#copy(ptr + 48, 32)),
      event: hex(this.#copy(ptr + 80, 32)),
      record: hex(this.#copy(ptr + 112, 32)),
    };
  }

  // Appends `count` records with as little JavaScript between engine calls as possible, so
  // the elapsed time is mostly the engine's. Receipts are decoded only for the last `keep`.
  appendRun(logId, count, payloadAt, keep = 0) {
    const l = this.#str(logId);
    const out = this.#alloc(RECEIPT);
    const cap = 256;
    const p = this.#alloc(cap);
    const tail = [];
    let spent = 0;
    try {
      const t0 = performance.now();
      for (let i = 0; i < count; i++) {
        const text = payloadAt(i);
        const { written } = enc.encodeInto(text, new Uint8Array(this.ex.memory.buffer, p.ptr, cap));
        const rc = this.ex.wormdb_append_log(this.db, l.ptr, l.len, p.ptr, written, 0, 0, 0n, out.ptr);
        if (rc !== OK) return { rc, done: i, ms: performance.now() - t0 - spent, tail };
        if (i >= count - keep) {
          const d0 = performance.now();
          tail.push({ ...this.#receipt(out.ptr), payload: text });
          spent += performance.now() - d0;
        }
      }
      return { rc: OK, done: count, ms: performance.now() - t0 - spent, tail };
    } finally { this.#freeStr(l); this.#free(out); this.#free(p); }
  }

  // A fresh engine on a new instance of the already-compiled module: new memory, empty store.
  async reboot() {
    const t0 = performance.now();
    const ex = await instantiate(this.module);
    this.close();
    return new Engine(ex, this.module, { bytes: this.stats.bytes, bootMs: performance.now() - t0 });
  }

  verify(logId) {
    const out = this.#alloc(REPORT);
    try {
      const t0 = performance.now();
      const rc = this.#with([logId], (l) => this.ex.wormdb_append_log_verify(this.db, l.ptr, l.len, out.ptr));
      const ms = performance.now() - t0;
      if (rc !== OK) return { rc, ms };
      const dv = this.#dv();
      return {
        rc, ms,
        count: dv.getUint32(out.ptr, true),
        lastSeq: Number(dv.getBigUint64(out.ptr + 8, true)),
        head: hex(this.#copy(out.ptr + 16, 32)),
      };
    } finally { this.#free(out); }
  }

  // The storage key the engine writes event `seq` of `logId` under (see proof/append_log.zig).
  async eventKey(logId, seq) {
    const prefix = enc.encode(`proof:append-log:v1:${hex(await sha256(enc.encode(logId)))}:event:`);
    const key = new Uint8Array(prefix.length + 8);
    key.set(prefix);
    new DataView(key.buffer).setBigUint64(prefix.length, BigInt(seq), false);
    return key;
  }

  set(key, value) {
    return this.#with([key, value], (k, v) => this.ex.wormdb_set(this.db, k.ptr, k.len, v.ptr, v.len));
  }

  del(key) {
    return this.#with([key], (k) => this.ex.wormdb_delete(this.db, k.ptr, k.len));
  }

  get(key) {
    const out = this.#alloc(8);
    try {
      const rc = this.#with([key], (k) => this.ex.wormdb_get(this.db, k.ptr, k.len, out.ptr, out.ptr + 4));
      if (rc !== OK) return null;
      const dv = this.#dv();
      const ptr = dv.getUint32(out.ptr, true);
      const len = dv.getUint32(out.ptr + 4, true);
      const value = this.#copy(ptr, len);
      this.ex.wormdb_free(ptr, len);
      return value;
    } finally { this.#free(out); }
  }

  // Flip one bit of a stored record's payload directly in linear memory, behind every API.
  // Each copy of the envelope bytes is flipped, so the live entry is among them.
  async tamper(logId, seq, payloadLen) {
    const envelope = this.get(await this.eventKey(logId, seq));
    if (!envelope) return 0;
    const at = envelope.length - 32 - payloadLen;
    const mem = this.#mem();
    let flipped = 0;
    const first = envelope[0];
    outer: for (let i = mem.indexOf(first); i !== -1 && i + envelope.length <= mem.length; i = mem.indexOf(first, i + 1)) {
      for (let j = 1; j < envelope.length; j++) if (mem[i + j] !== envelope[j]) continue outer;
      mem[i + at] ^= 0x01;
      flipped++;
      i += envelope.length - 1;
    }
    return flipped;
  }

  async signingKey() {
    if (!this.key) this.key = await makeSigningKey();
    return this.key;
  }

  async buildBundle(logId, fromSeq, toSeq) {
    const { pub, secret } = await this.signingKey();
    const out = this.#alloc(8);
    const info = this.#alloc(INFO);
    try {
      const rc = this.#with([logId, pub, secret], (l, p, s) =>
        this.ex.wormdb_proof_build_mmr_bundle(this.db, l.ptr, l.len, BigInt(fromSeq), BigInt(toSeq),
          p.ptr, s.ptr, 0n, 0n, 0, 0, 0, 0, out.ptr, out.ptr + 4, info.ptr));
      if (rc !== OK) return { rc };
      const dv = this.#dv();
      const ptr = dv.getUint32(out.ptr, true);
      const len = dv.getUint32(out.ptr + 4, true);
      const bytes = this.#copy(ptr, len);
      this.ex.wormdb_free(ptr, len);
      return { rc, bytes, info: this.#info(info.ptr), signer: hex(pub) };
    } finally { this.#free(out); this.#free(info); }
  }

  // Verification needs no database handle: any holder of the bytes can check them.
  verifyBundle(bytes) {
    const info = this.#alloc(INFO);
    try {
      const rc = this.#with([bytes], (b) => this.ex.wormdb_proof_verify_bundle(b.ptr, b.len, info.ptr));
      return rc === OK ? { rc, info: this.#info(info.ptr) } : { rc };
    } finally { this.#free(info); }
  }

  #info(ptr) {
    const dv = this.#dv();
    return {
      kind: dv.getInt32(ptr, true),
      fromSeq: Number(dv.getBigUint64(ptr + 8, true)),
      toSeq: Number(dv.getBigUint64(ptr + 16, true)),
      records: dv.getUint32(ptr + 24, true),
      checkpoints: dv.getUint32(ptr + 28, true),
      accumulatorKind: dv.getInt32(ptr + 32, true),
      root: hex(this.#copy(ptr + 36, 32)),
      checkpointHash: hex(this.#copy(ptr + 68, 32)),
    };
  }

  close() {
    if (this.db) this.ex.wormdb_close(this.db);
    this.db = 0;
  }
}
