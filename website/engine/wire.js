// WormWire frames, encoded byte for byte as src/protocol/wire.zig does:
// [1B command or response code][4B big-endian payload length][payload], with
// strings and arguments carried as [u32 big-endian length][bytes].
const enc = new TextEncoder();

export const MAGIC = Uint8Array.of(0x57, 0x57); // "WW", sent once when a client connects

export const CMD = { get: 0x01, set: 0x02, del: 0x03, sub: 0x06, unsub: 0x07, pub: 0x08, exec: 0x09 };
export const RES = { ok: 0x00, value: 0x01, null: 0x02, err: 0x03, event: 0x04 };

const bytes = (x) => (typeof x === "string" ? enc.encode(x) : x);

function concat(parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return out;
}

function u32(n) {
  const b = new Uint8Array(4);
  new DataView(b.buffer).setUint32(0, n, false);
  return b;
}

const lp = (x) => { const b = bytes(x); return concat([u32(b.length), b]); };

export function frame(code, payload) {
  return concat([Uint8Array.of(code), u32(payload.length), payload]);
}

export const exec = (name, args) =>
  frame(CMD.exec, concat([lp(name), u32(args.length), ...args.map(lp)]));
export const set = (key, value, worm = false) =>
  frame(CMD.set, concat([Uint8Array.of(worm ? 0x01 : 0x00), lp(key), lp(value)]));
export const del = (key) => frame(CMD.del, lp(key));
export const pub = (channel, message) => frame(CMD.pub, concat([lp(channel), lp(message)]));
export const sub = (channel) => frame(CMD.sub, lp(channel));
export const value = (body) => frame(RES.value, bytes(body));
export const err = (message) => frame(RES.err, bytes(message));
export const event = (channel, message) => frame(RES.event, concat([lp(channel), lp(message)]));
