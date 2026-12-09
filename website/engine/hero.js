// The hero worm. The WormDB engine (wormdb_ffi.wasm, built with `zig build wasm`) runs an
// append log in this tab and the page draws the log as a worm: every segment is a write-once
// record, the head is the newest one. Seal, rewrite, flip and verify call the real engine
// through live.js. The WormWire panel shows byte-exact frames for the same operations against
// a server; the browser build has no event bus, so its subscriber fan-out is drawn, not run.
import { boot } from "./live.js";
import * as wire from "./wire.js";

const LOG = "wormdb.dev";
const CHANNEL = `log:${LOG}`;
const SEEDS = ["hello from wormdb.dev", "order #42 paid", "v1.4.0 approved", "audit: key rotated", "sensor 7 read 21.4 °C", "lab result attached", "contract signed", "door 3 opened 08:14"];
const IDEAS = ["invoice 1042 paid", "model v7 approved", "shipment left dock 4", "consent granted", "build 5512 signed", "meter 12 read 4410 kWh"];
const STRESS = 10000;
const CHUNK = 250;
const ROOT = "0".repeat(64); // stands in for the MMR root, which the FFI receipt does not return; only its length is used

const fig = document.getElementById("worm");
const reduce = matchMedia("(prefers-reduced-motion: reduce)").matches;
const enc = new TextEncoder();
const dec = new TextDecoder();
const nf = new Intl.NumberFormat("en-US");
const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
const lerp = (a, b, t) => a + (b - a) * t;
const ease = (t) => t * t * (3 - 2 * t);
const short = (h) => `${h.slice(0, 4)}…${h.slice(-4)}`;
const hex = (b) => Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const nextFrame = () => new Promise((r) => requestAnimationFrame(() => r()));
const digits = (n) => String(n).length;

const S = {
  engine: null,
  records: [], // newest last, at most 240 kept for drawing and targets
  total: 0,
  keyPrefix: null,
  tick: 0.1,
  chain: "none",
  verifyMs: null,
  appendMs: null,
  rate: null,
  busy: true,
  target: null,
  hint: 0,
  hello: false, // WW magic already sent on this (drawn) connection
};

let ui;

// ---------------------------------------------------------------- engine actions

async function main() {
  ui = bindUi();
  view.init();
  if (!("WebAssembly" in window) || !globalThis.crypto?.subtle) {
    failed(new Error("this browser has no WebAssembly or WebCrypto"));
    return;
  }
  S.tick = timerStep();
  const url = new URL("wormdb_ffi.wasm", import.meta.url);
  try {
    S.engine = await boot(url);
    const k = await S.engine.eventKey(LOG, 0);
    S.keyPrefix = k.subarray(0, k.length - 8);
  } catch (e) {
    failed(e);
    return;
  }
  const entry = performance.getEntriesByName(url.href)[0];
  const sent = entry && entry.encodedBodySize > 0 && entry.encodedBodySize < S.engine.stats.bytes ? entry.encodedBodySize : 0;
  S.meta = `${S.engine.version} · ${kb(S.engine.stats.bytes)} wasm${sent ? ` (${kb(sent)} over the network)` : ""}`;
  ui.meta.textContent = `${S.meta} · started in ${Math.max(1, Math.round(S.engine.stats.bootMs))} ms`;
  fig.classList.add("live");
  ui.peek.classList.add("live");
  ui.tape.replaceChildren();
  view.start();
  say([["Engine ready. Scroll to start the live log.", "dim"]]);
  await view.whenVisible();
  await seedRun();
}

function failed(e) {
  fig.classList.add("down");
  ui.peek.classList.add("down");
  ui.peek.querySelector(".peek-note").textContent = "Engine unavailable here. Details below.";
  say([["The in-browser engine could not start here", "bad"], [`: ${e.message}. `], ["The picture shows what it would draw.", "dim"]]);
}

async function seedRun() {
  busy(true);
  say([["Sealing a few records…", "dim"]]);
  const landing = [];
  for (const text of SEEDS) {
    landing.push(seal(text, { quiet: true }));
    if (!reduce) await sleep(300);
  }
  await Promise.all(landing);
  await verify({ quiet: true });
  busy(false);
  say([["Ready. ", "ok"], ["Seal a record, try to rewrite one, or flip a bit and verify.", "dim"]]);
}

function seal(text, { quiet = false } = {}) {
  const t0 = performance.now();
  const r = S.engine.appendLog(LOG, text);
  const ms = performance.now() - t0;
  if (r.rc !== 0) {
    say([["wormdb_append_log", "fn"], [`("${LOG}", …) → `], [`${r.rc}`, "bad"]]);
    return Promise.resolve();
  }
  const rec = { seq: r.seq, payload: text, event: r.event, prev: r.prev, payloadHash: r.payloadHash, time: r.time };
  remember([rec]);
  S.appendMs = ms;
  hud();
  const f = framesFor(rec);
  if (!quiet) {
    say([["wormdb_append_log", "fn"], [`("${LOG}", "${text}") → `], ["OK", "ok"], [` · seq ${rec.seq} · event ${short(rec.event)} · ${fmtMs(ms)}`]]);
  }
  return view.feed(f.exec, quiet, () => {
    view.commit(rec.seq);
    const hello = S.hello ? [] : [row("out", "WW", wire.MAGIC, "magic, once per connection")];
    S.hello = true;
    tape([
      ...hello,
      row("out", "EXEC", f.exec, `append_log_append("${LOG}", "${text}")`),
      row("in", "VALUE", f.value, `{"seq":${rec.seq}, "event_hash":"${short(rec.event)}", …}`),
      row("out", "PUB", f.pub, `${CHANNEL} ← {"seq":${rec.seq}, "event_hash":…}`),
      row("push", "EVENT", f.event, "pushed to each matching SUB connection", `${nf.format(f.event.length)} B ×${matching()}`),
    ]);
    fanout(1);
  });
}

async function verify({ quiet = false } = {}) {
  const r = S.engine.verify(LOG);
  const ok = r.rc === 0;
  S.verifyMs = r.ms;
  const bad = S.records.filter((x) => x.tampered).map((x) => x.seq);
  const failSeq = ok ? null : (bad.length ? Math.min(...bad) : null);
  await view.beam(ok, failSeq);
  S.chain = ok ? "ok" : "bad";
  hud();
  const name = "append_log_verify";
  if (ok) {
    tape([
      row("out", "EXEC", wire.exec(name, [LOG]), `${name}("${LOG}")`),
      row("in", "VALUE", wire.value(`{"count":${r.count},"last_seq":${r.lastSeq},"head_hash":"${r.head}"}`), `{"count":${r.count}, "head_hash":"${short(r.head)}"}`),
    ]);
    if (!quiet) say([["wormdb_append_log_verify", "fn"], [`("${LOG}") → `], ["OK", "ok"], [` · ${nf.format(r.count)} records, every hash recomputed · head ${short(r.head)} · ${fmtMs(r.ms)}`]]);
  } else {
    const msg = "append_log_verify: payload hash mismatch";
    tape([
      row("out", "EXEC", wire.exec(name, [LOG]), `${name}("${LOG}")`),
      row("in", "ERR", wire.err(msg), msg),
    ]);
    say([["wormdb_append_log_verify", "fn"], [`("${LOG}") → `], [`${r.rc} · tampered`, "bad"], [failSeq ? ` · record #${failSeq} no longer matches its own hash` : " · the chain does not verify"], [`. Reset for a clean log.`, "dim"]]);
  }
  return ok;
}

function rewrite(seq) {
  const key = keyFor(seq);
  const value = enc.encode("rewritten");
  const rcSet = S.engine.set(key, value);
  const rcDel = S.engine.del(key);
  view.reject(seq);
  const msg = "WORM violation: key is immutable";
  tape([
    row("out", "SET", wire.set(key, value), `record #${seq}'s key ← "rewritten"`),
    row("in", "ERR", wire.err(msg), msg),
    row("out", "DEL", wire.del(key), `record #${seq}'s key`),
    row("in", "ERR", wire.err(msg), msg),
  ]);
  say([["wormdb_set", "fn"], [`(#${seq}) → `], [String(rcSet), rcSet === 0 ? "ok" : "bad"], [" · "], ["wormdb_delete", "fn"], [`(#${seq}) → `], [String(rcDel), rcDel === 0 ? "ok" : "bad"], [" · write-once: the record is unchanged.", "dim"]]);
}

async function flip(seq) {
  const rec = S.records.find((x) => x.seq === seq);
  if (!rec) return;
  busy(true);
  const len = enc.encode(rec.payload).length;
  const copies = await S.engine.tamper(LOG, seq, len);
  const env = S.engine.get(keyFor(seq));
  if (env) {
    const bytes = env.subarray(env.length - 32 - len, env.length - 32);
    rec.now = dec.decode(bytes);
    rec.nowHash = hex(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)));
  }
  rec.tampered = copies > 0;
  view.crack(seq);
  tape([row("none", "no frame", null, "this change bypassed every API, like a disk fault or a bad actor with memory access")]);
  say([[`Flipped one bit of record #${seq} directly in wasm memory`, "bad"], [` · "${rec.payload}" now reads "${rec.now ?? "?"}". No API call, so nothing refused it.`]]);
  await sleep(reduce ? 0 : 900);
  await verify();
  busy(false);
}

async function stress() {
  busy(true);
  const start = S.total;
  let done = 0;
  let ms = 0;
  let execBytes = 0;
  let valueBytes = 0;
  let msgBytes = 0;
  const execBase = wire.exec("append_log_append", [LOG, ""]).length;
  const valueBase = wire.value(valueJson({ seq: 0, time: Date.now(), prev: ROOT, payloadHash: ROOT, event: ROOT })).length - 2;
  const msgBase = wire.pub(CHANNEL, pubMessage({ seq: 0, event: ROOT })).length - 1;
  view.surge(true);
  while (done < STRESS) {
    const n = Math.min(CHUNK, STRESS - done);
    const at = start + done;
    const r = S.engine.appendRun(LOG, n, (i) => `bulk record ${at + i + 1}`, view.capacity());
    if (r.rc !== 0) break;
    ms += r.ms;
    for (let i = 0; i < n; i++) {
      const seq = at + i + 1;
      execBytes += execBase + `bulk record ${seq}`.length;
      valueBytes += valueBase + 2 * digits(seq);
      msgBytes += msgBase + digits(seq);
    }
    done += r.done;
    remember(r.tail);
    view.commit(S.total, true);
    ui.hud.records.textContent = nf.format(S.total);
    ui.hud.rate.textContent = `sealing ${nf.format(done)}…`;
    fanout(n);
    await nextFrame();
  }
  view.surge(false);
  S.rate = done / (ms / 1000);
  S.appendMs = ms / done;
  const v = S.engine.verify(LOG);
  S.verifyMs = v.ms;
  const subs = matching();
  tape([
    row("out", "EXEC", null, `append_log_append ×${nf.format(done)}, pipelined on one connection`, `${kb(execBytes)}`),
    row("in", "VALUE", null, `×${nf.format(done)} receipts, coalesced into fewer writes`, `${kb(valueBytes)}`),
    row("out", "PUB", null, `×${nf.format(done)} to ${CHANNEL}`, `${kb(msgBytes)}`),
    row("push", "EVENT", null, `×${nf.format(done * subs)} pushed to ${subs} subscribers`, `${kb(msgBytes * subs)}`),
  ]);
  const ok = v.rc === 0;
  await view.beam(ok, ok ? null : Math.min(...S.records.filter((x) => x.tampered).map((x) => x.seq), Infinity));
  S.chain = ok ? "ok" : "bad";
  hud();
  say([
    [`Sealed ${nf.format(done)} records in ${fmtMs(ms)}`, "ok"],
    [` → ${nf.format(Math.round(S.rate))} appends/s, each one hashed, chained and stored write-once. `],
    ["wormdb_append_log_verify", "fn"],
    [` → ${ok ? "OK" : v.rc} over all ${nf.format(v.count ?? S.total)} in ${fmtMs(v.ms)}. `],
    ["Measured just now, in this tab, on your machine.", "dim"],
  ]);
  busy(false);
}

async function reset() {
  busy(true);
  try {
    S.engine = await S.engine.reboot();
  } catch (e) {
    failed(e);
    return;
  }
  S.records = [];
  S.total = 0;
  S.target = null;
  S.picked = false;
  S.chain = "none";
  S.verifyMs = S.appendMs = S.rate = null;
  for (const s of ui.subs) { s.n = 0; s.count.textContent = "0"; }
  S.hello = false;
  ui.tape.replaceChildren();
  view.clear();
  hud();
  ui.meta.textContent = `${S.meta} · restarted in ${Math.max(1, Math.round(S.engine.stats.bootMs))} ms`;
  await seedRun();
}

// ---------------------------------------------------------------- WormWire panel

function keyFor(seq) {
  const key = new Uint8Array(S.keyPrefix.length + 8);
  key.set(S.keyPrefix);
  new DataView(key.buffer).setBigUint64(S.keyPrefix.length, BigInt(seq), false);
  return key;
}

// The VALUE body append_log_append returns over TCP (procedures/append_log.zig, appendResultJson).
function valueJson(rec) {
  const key = S.keyPrefix ? hex(keyFor(rec.seq)) : "";
  return `{"seq":${rec.seq},"ingest_time_ms":${rec.time},"key_hex":"${key}","prev_event_hash":"${rec.prev}","payload_hash":"${rec.payloadHash}","event_hash":"${rec.event}","accumulator_kind":"mmr_sha256_v1","accumulator_root":"${ROOT}","accumulator_leaf_count":${rec.seq}}`;
}

const pubMessage = (rec) => `{"seq":${rec.seq},"event_hash":"${rec.event}"}`;

function framesFor(rec) {
  const msg = pubMessage(rec);
  return {
    exec: wire.exec("append_log_append", [LOG, rec.payload]),
    value: wire.value(valueJson(rec)),
    pub: wire.pub(CHANNEL, msg),
    event: wire.event(CHANNEL, msg),
  };
}

const DIR = { out: "→", in: "←", push: "⇉", none: "·" };

function h(tag, cls, text) {
  const n = document.createElement(tag);
  if (cls) n.className = cls;
  if (text != null) n.textContent = text;
  return n;
}

function row(kind, name, bytes, note, size) {
  const li = h("li", `fr fr-${kind}${name === "ERR" ? " fr-err" : ""}`);
  if (note) li.title = note;
  const top = h("div", "fr-top");
  top.append(h("span", "fr-dir", DIR[kind]), h("span", "fr-name", name), h("span", "fr-size", size ?? (bytes ? `${nf.format(bytes.length)} B` : "")));
  li.append(top);
  if (bytes) {
    const code = h("code", "fr-hex");
    const x = (i) => bytes[i].toString(16).padStart(2, "0");
    if (bytes.length < 5) {
      code.textContent = Array.from(bytes, (_, i) => x(i)).join(" ");
    } else {
      const body = Array.from(bytes.subarray(5, 13), (b) => b.toString(16).padStart(2, "0")).join(" ");
      code.append(h("b", null, x(0)), " ", h("i", null, [1, 2, 3, 4].map(x).join(" ")), body ? ` ${body}${bytes.length > 13 ? " …" : ""}` : "");
    }
    li.append(code);
  }
  if (note) li.append(h("span", "fr-note", note));
  return li;
}

// The tape reads like a wire capture: oldest at the top, the latest exchange at the bottom.
const TAPE_KEEP = 32;

function tape(rows) {
  for (const old of ui.tape.children) old.classList.add("old");
  ui.tape.append(...rows);
  while (ui.tape.children.length > TAPE_KEEP) ui.tape.firstElementChild.remove();
  if (!reduce) rows.forEach((r, i) => { r.style.animationDelay = `${i * 70}ms`; r.classList.add("in"); });
  ui.tape.scrollTo({ top: ui.tape.scrollHeight, behavior: reduce ? "auto" : "smooth" });
  ui.tape.classList.toggle("more", ui.tape.scrollHeight > ui.tape.clientHeight + 4);
}

const matching = () => ui.subs.filter((s) => CHANNEL.startsWith(s.prefix)).length;

function fanout(n) {
  ui.subs.forEach((s, i) => {
    if (!CHANNEL.startsWith(s.prefix)) return;
    s.n += n;
    const update = () => {
      s.count.textContent = nf.format(s.n);
      s.li.classList.remove("hit");
      void s.li.offsetWidth;
      s.li.classList.add("hit");
    };
    if (reduce || n > 1) update();
    else setTimeout(update, 140 + i * 90);
  });
}

// ---------------------------------------------------------------- page chrome

function bindUi() {
  const q = (n) => fig.querySelector(`[data-w="${n}"]`);
  const u = {
    tank: q("tank"), canvas: q("canvas"), tip: q("tip"), form: q("form"), input: q("input"),
    peek: document.getElementById("worm-peek"), peekCanvas: document.getElementById("worm-peek-canvas"),
    out: q("out"), target: q("target"), tape: q("tape"), meta: q("meta"),
    hud: { records: q("records"), head: q("head"), chain: q("chain"), append: q("append"), verify: q("verify"), rate: q("rate") },
    acts: Array.from(fig.querySelectorAll("[data-act]")),
    subs: Array.from(fig.querySelectorAll("[data-prefix]")).map((li) => ({ li, prefix: li.dataset.prefix, count: li.querySelector(".n"), n: 0 })),
  };
  u.form.addEventListener("submit", (e) => {
    e.preventDefault();
    if (S.busy) return;
    const text = u.input.value.trim().slice(0, 64) || u.input.placeholder;
    u.input.value = "";
    u.input.placeholder = IDEAS[S.hint++ % IDEAS.length];
    seal(text);
  });
  u.target.addEventListener("change", () => { S.target = Number(u.target.value); S.picked = true; labelActs(); view.invalidate(); });
  for (const b of u.acts) {
    b.addEventListener("click", async () => {
      if (S.busy) return;
      const act = b.dataset.act;
      if (act === "verify") { busy(true); await verify(); busy(false); }
      else if (act === "rewrite" && S.target) rewrite(S.target);
      else if (act === "flip" && S.target) await flip(S.target);
      else if (act === "stress") await stress();
      else if (act === "reset") await reset();
    });
  }
  return u;
}

function busy(on) {
  S.busy = on;
  fig.classList.toggle("busy", on);
  const none = !S.records.length;
  for (const b of ui.acts) b.disabled = on || (none && b.dataset.act !== "reset");
  ui.form.querySelector("button").disabled = on;
  ui.target.disabled = on || none;
}

function remember(recs) {
  for (const r of recs) {
    S.records.push(r);
    S.total = r.seq;
  }
  if (S.records.length > 240) S.records.splice(0, S.records.length - 240);
}

function targets(shown) {
  const seqs = shown.map((r) => r.seq);
  if (!S.picked || !seqs.includes(S.target)) S.target = shown[Math.floor(shown.length / 2)]?.seq ?? null;
  ui.target.replaceChildren(...shown.map((r) => {
    const o = h("option", null, `#${r.seq} ${r.payload.length > 22 ? r.payload.slice(0, 21) + "…" : r.payload}`);
    o.value = String(r.seq);
    o.selected = r.seq === S.target;
    return o;
  }));
  labelActs();
}

function labelActs() {
  for (const b of ui.acts) {
    const t = b.querySelector(".t");
    if (b.dataset.act === "rewrite") t.textContent = S.target ? `Rewrite #${S.target}` : "Rewrite";
    if (b.dataset.act === "flip") t.textContent = S.target ? `Flip a bit in #${S.target}` : "Flip a bit";
  }
}

function hud() {
  const head = S.records[S.records.length - 1];
  ui.hud.records.textContent = nf.format(S.total);
  ui.hud.head.textContent = head ? `#${nf.format(head.seq)} ${head.event.slice(0, 8)}` : "genesis";
  ui.hud.chain.textContent = S.chain === "ok" ? "verified" : S.chain === "bad" ? "tampered" : "not checked";
  ui.hud.chain.className = S.chain === "ok" ? "ok" : S.chain === "bad" ? "bad" : "";
  ui.hud.append.textContent = S.appendMs == null ? "—" : fmtMs(S.appendMs);
  ui.hud.verify.textContent = S.verifyMs == null ? "—" : fmtMs(S.verifyMs);
  ui.hud.rate.textContent = S.rate == null ? "try Seal 10,000" : `${nf.format(Math.round(S.rate))} appends/s`;
  const last = head ? `newest is #${head.seq}, "${head.payload}"` : "no records yet";
  ui.canvas.setAttribute("aria-label", `Live append log "${LOG}" drawn as a worm: ${nf.format(S.total)} write-once records, ${last}. Chain ${ui.hud.chain.textContent}.`);
}

function say(parts) {
  ui.out.replaceChildren(...parts.map(([text, cls]) => (cls ? h("span", cls, text) : document.createTextNode(text))));
}

function timerStep() {
  let best = Infinity;
  for (let i = 0; i < 8; i++) {
    const a = performance.now();
    let b = a;
    while (b === a) b = performance.now();
    best = Math.min(best, b - a);
  }
  return best < 0.02 ? 0 : best;
}

function fmtMs(ms) {
  if (S.tick && ms < S.tick) return `< ${+S.tick.toPrecision(1)} ms`;
  if (ms < 1) return `${ms.toFixed(2)} ms`;
  if (ms < 100) return `${ms.toFixed(1)} ms`;
  return `${nf.format(Math.round(ms))} ms`;
}

const kb = (n) => `${nf.format(Math.round(n / 1024))} KB`;

// ---------------------------------------------------------------- the worm

const view = (() => {
  const W = {
    w: 0, h: 0, u: 1, dpr: 1, cap: 12, keepOut: [], keepAt: 0, labelAt: 0,
    trail: [], head: { x: 0, y: 0, a: 0 }, target: { x: 0, y: 0 }, nextTarget: 0,
    pointer: null, pointerAt: -1e9, boost: 0, surge: false,
    recs: [], upto: 0, segs: [], lastD: [], lastS: [], prevD: [], prevS: [], grow: 0, bulge: -1,
    chips: [], rings: [], glow: new Map(), shake: null, locks: [], cracks: new Set(),
    eyes: "ok", blinkAt: 3, time: 0, last: 0, running: false, visible: !document.hidden, onScreen: 0, peekOnScreen: 0, dirty: true,
    peekW: 0, peekH: 0,
    hover: null,
  };
  let g, peekG;
  let C = {};
  let entered;
  let entryTimer = 0;
  const firstView = new Promise((resolve) => { entered = resolve; });
  const whenVisible = () => firstView;

  function visibility() {
    if (entered) {
      if (W.running && W.visible && Math.max(W.onScreen, W.peekOnScreen) >= 0.35) {
        // Ignore brief passes through the hero during an initial anchor scroll.
        if (!entryTimer) entryTimer = setTimeout(() => { entered(); entered = null; }, 250);
      } else {
        clearTimeout(entryTimer);
        entryTimer = 0;
      }
    }
    loop();
  }

  function init() {
    g = ui.canvas.getContext("2d");
    peekG = ui.peekCanvas.getContext("2d");
    readColors();
    new MutationObserver(() => { readColors(); invalidate(); }).observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });
    matchMedia("(prefers-color-scheme: dark)").addEventListener?.("change", () => { readColors(); invalidate(); });
    new ResizeObserver(resize).observe(ui.tank);
    new ResizeObserver(resizePeek).observe(ui.peekCanvas);
    const observer = new IntersectionObserver((es) => {
      for (const e of es) W[e.target === ui.tank ? "onScreen" : "peekOnScreen"] = e.intersectionRatio;
      visibility();
    }, { threshold: [0, 0.35] });
    observer.observe(ui.tank);
    observer.observe(ui.peekCanvas);
    document.addEventListener("visibilitychange", () => { W.visible = !document.hidden; visibility(); });
    const pos = (e) => { const r = ui.canvas.getBoundingClientRect(); return { x: e.clientX - r.left, y: e.clientY - r.top }; };
    ui.canvas.addEventListener("pointermove", (e) => { W.pointer = pos(e); W.pointerAt = W.time; hoverAt(W.pointer); });
    ui.canvas.addEventListener("pointerleave", () => { W.pointer = null; W.hover = null; ui.tip.hidden = true; invalidate(); });
    ui.canvas.addEventListener("pointerdown", (e) => {
      const p = pos(e);
      W.pointer = p;
      W.pointerAt = W.time;
      const hit = hitTest(p);
      if (hit && hit.rec && !S.busy) {
        S.target = hit.rec.seq;
        S.picked = true;
        ui.target.value = String(S.target);
        labelActs();
      }
      hoverAt(p);
    });
    resize();
  }

  function readColors() {
    const cs = getComputedStyle(fig);
    const v = (n) => cs.getPropertyValue(n).trim();
    C = {
      seal: v("--seal"), sealInk: v("--seal-ink"), sealLine: v("--seal-line"), surface: v("--surface"), surface2: v("--surface-2"),
      bg: v("--bg"), line: v("--line"), line2: v("--line-2"), ink: v("--ink"), ink2: v("--ink-2"), muted: v("--muted"),
      ok: v("--ok"), bad: v("--bad"), info: v("--info"), dark: cs.colorScheme !== "light" && v("--bg").toLowerCase() !== "#f7f7f4",
    };
  }

  function resize() {
    const r = ui.tank.getBoundingClientRect();
    if (!r.width || !r.height) return;
    const first = !W.w;
    W.w = r.width;
    W.h = r.height;
    W.dpr = Math.min(2, window.devicePixelRatio || 1);
    W.u = clamp(Math.min(W.w / 860, W.h / 420), 0.68, 1);
    W.cap = Math.round(clamp(Math.sqrt(W.w * W.h) / 26, 9, 28));
    measureKeepOut();
    ui.canvas.width = Math.round(W.w * W.dpr);
    ui.canvas.height = Math.round(W.h * W.dpr);
    if (first || reduce) pose();
    else {
      W.head.x = clamp(W.head.x, 40, W.w - 40);
      W.head.y = clamp(W.head.y, 40, W.h - 40);
      pickTarget();
    }
    syncRecs();
    resizePeek();
    invalidate();
  }

  function resizePeek() {
    const r = ui.peekCanvas.getBoundingClientRect();
    W.peekW = r.width;
    W.peekH = r.height;
    if (r.width && r.height) {
      ui.peekCanvas.width = Math.round(r.width * W.dpr);
      ui.peekCanvas.height = Math.round(r.height * W.dpr);
    }
    invalidate();
  }

  // The HUD corners are floor the worm should not crawl over; re-measured as their text changes width.
  function measureKeepOut() {
    const r = ui.tank.getBoundingClientRect();
    const pad = 26 * W.u;
    W.keepOut = Array.from(ui.tank.querySelectorAll(".hud-l, .hud-r"), (el) => {
      const b = el.getBoundingClientRect();
      return b.width ? { x0: b.left - r.left - pad, y0: b.top - r.top - pad, x1: b.right - r.left + pad, y1: b.bottom - r.top + pad } : null;
    }).filter(Boolean);
    W.keepAt = W.time + 1;
  }

  const blocked = (x, y) => W.keepOut.some((k) => x > k.x0 && x < k.x1 && y > k.y0 && y < k.y1);

  // A resting S-curve: the starting trail with motion, the whole pose without it.
  function pose() {
    W.trail = [];
    const x0 = W.w * (reduce ? 0.86 : 0.64);
    const x1 = W.w * 0.08;
    const mid = W.h * 0.56;
    const amp = W.h * 0.2;
    const steps = 900;
    for (let i = steps; i >= 0; i--) {
      const t = i / steps;
      W.trail.push({ x: lerp(x0, x1, t), y: mid + Math.sin(t * Math.PI * 2.4 + 0.3) * amp * (0.35 + 0.65 * t) });
    }
    const a = W.trail[W.trail.length - 1];
    const b = W.trail[W.trail.length - 2];
    W.head = { x: a.x, y: a.y, a: Math.atan2(a.y - b.y, a.x - b.x) };
    pickTarget();
  }

  // Wander toward open floor: of a few random points far enough from the head, take the one furthest from the body.
  function pickTarget() {
    let best = null;
    let bestScore = -1;
    for (let i = 0; i < 14; i++) {
      const x = lerp(W.w * 0.12, W.w * 0.88, Math.random());
      const y = lerp(W.h * 0.22, W.h * 0.8, Math.random());
      if (Math.hypot(x - W.head.x, y - W.head.y) < W.w * 0.22 && i < 13) continue;
      if (blocked(x, y)) continue;
      let room = Infinity;
      for (let k = 2; k < W.segs.length; k++) room = Math.min(room, Math.hypot(x - W.segs[k].x, y - W.segs[k].y));
      if (room > bestScore) { bestScore = room; best = { x, y }; }
    }
    W.target = best || { x: W.w / 2, y: W.h / 2 };
    W.nextTarget = W.time + 5 + Math.random() * 5;
  }

  const capacity = () => W.cap;
  const sizeAt = (k) => (k === 0 ? 56 * W.u : lerp(46, 26, clamp((k - 1) / Math.max(1, W.cap - 2), 0, 1)) * W.u);

  // Records reach the body only once their bytes have landed, so overlapping feeds still grow it one at a time.
  function syncRecs() {
    const shown = S.records.filter((r) => r.seq <= W.upto).slice(-W.cap).reverse();
    W.recs = shown;
    targets(shown);
  }

  // Draw a newly sealed record: bytes fly into the mouth, then the body grows by one.
  // Landings run in submission order, even when the tank scrolls away while earlier bytes are in flight.
  let landing = Promise.resolve();
  function feed(bytes, fast, then) {
    const flown = reduce || !W.running || !W.visible || !(W.onScreen || W.peekOnScreen) ? Promise.resolve() : new Promise((resolve) => {
      let landed = false;
      const finish = () => { if (landed) return; landed = true; resolve(); };
      const r = ui.tank.getBoundingClientRect();
      const ir = ui.input.getBoundingClientRect();
      const x0 = clamp(ir.left + Math.min(ir.width * 0.3, 160) - r.left, 20, W.w - 20);
      const n = Math.min(bytes.length, fast ? 8 : 12);
      const gap = fast ? 0.03 : 0.045;
      const dur = fast ? 0.55 : 0.7;
      for (let i = 0; i < n; i++) {
        W.chips.push({
          text: bytes[i].toString(16).padStart(2, "0"), kind: i === 0 ? "code" : i < 5 ? "len" : "body",
          t0: W.time + i * gap, dur, x0: x0 + (Math.random() - 0.5) * 30, y0: W.h + 14,
          bend: (Math.random() - 0.5) * 120 * W.u, done: i === n - 1 ? finish : null,
        });
      }
      setTimeout(finish, (n * gap + dur) * 1000 + 600);
      W.boost = Math.max(W.boost, 0.6);
    });
    const landed = Promise.all([landing, flown]).then(then);
    landing = landed.catch(() => {});
    return landed;
  }

  // `seq` is the record that just landed; the body grows only when it is the new head.
  function commit(seq, bulk = false) {
    const before = W.recs[0]?.seq ?? 0;
    W.upto = Math.max(W.upto, seq);
    syncRecs();
    if (!bulk && !reduce && W.recs[0]?.seq === seq && seq > before) {
      W.prevD = W.lastD.slice();
      W.prevS = W.lastS.slice();
      W.grow = 1;
      W.boost = Math.max(W.boost, 1.2);
      W.bulge = 0;
      ring(C.info, 3);
    } else if (bulk) {
      W.bulge = W.bulge < 0 ? 0 : W.bulge;
    }
    invalidate();
  }

  function ring(color, n) {
    if (reduce) return;
    for (let i = 0; i < n; i++) W.rings.push({ t0: W.time + i * 0.16, color });
  }

  function beam(ok, failSeq) {
    const n = W.recs.length;
    if (!n) return Promise.resolve();
    const dur = reduce ? 0 : clamp(n * 0.05, 0.45, 1.1);
    const failK = failSeq == null ? -1 : (() => { const k = W.recs.findIndex((r) => r.seq === failSeq); return k < 0 ? n : k; })();
    const t0 = W.time;
    for (let k = n - 1; k >= 0; k--) {
      const at = t0 + (dur * (n - 1 - k)) / Math.max(1, n - 1);
      const seq = W.recs[k].seq;
      if (failK >= 0 && k < failK) W.glow.delete(seq);
      else if (k === failK) W.glow.set(seq, { at, color: "bad", hold: true });
      else W.glow.set(seq, { at, color: "ok" });
    }
    W.earlier = { at: t0, color: failK === n ? "bad" : "ok" };
    if (failK >= 0) W.eyes = "bad";
    invalidate();
    return new Promise((r) => setTimeout(() => {
      if (ok) ring(C.ok, 1);
      r();
    }, dur * 1000));
  }

  function reject(seq) {
    W.shake = { seq, t0: W.time };
    W.locks.push({ seq, t0: W.time });
    W.glow.set(seq, { at: W.time, color: "bad" });
    invalidate();
  }

  function crack(seq) {
    W.cracks.add(seq);
    W.shake = { seq, t0: W.time };
    invalidate();
  }

  function surge(on) { W.surge = on; if (on) W.bulge = 0; invalidate(); }

  function clear() {
    W.recs = []; W.upto = 0; W.chips = []; W.rings = []; W.glow.clear(); W.locks = []; W.cracks.clear();
    W.eyes = "ok"; W.grow = 0; W.bulge = -1; W.earlier = null;
    targets([]);
    invalidate();
  }

  function start() {
    W.running = true;
    hud();
    visibility();
  }

  function invalidate() {
    W.dirty = true;
    loop();
  }

  let raf = 0;
  function loop() {
    if (raf || !W.w) return;
    const go = W.running ? W.visible && (W.onScreen || W.peekOnScreen) && (!reduce || W.dirty || effects()) : W.dirty;
    if (!go) return;
    raf = requestAnimationFrame((now) => {
      raf = 0;
      const dt = W.last ? Math.min(0.05, (now - W.last) / 1000) : 0.016;
      W.last = now;
      W.time += dt;
      if (W.running && !reduce) step(dt);
      draw();
      W.dirty = false;
      loop();
    });
  }

  const effects = () => W.locks.length > 0 || W.shake != null || [...W.glow.values()].some((x) => !x.hold && W.time - x.at < 2.5);

  function step(dt) {
    const h = W.head;
    const p = W.pointer && W.time - W.pointerAt < 3.5 ? W.pointer : null;
    let tx = W.target.x;
    let ty = W.target.y;
    let slow = 1;
    if (p) {
      tx = p.x; ty = p.y;
      slow = clamp((Math.hypot(tx - h.x, ty - h.y) - 70 * W.u) / (140 * W.u), 0.08, 1);
    } else if (Math.hypot(tx - h.x, ty - h.y) < 40 || W.time > W.nextTarget) {
      pickTarget();
    }
    // Steer toward the target, pushed off any body segment the head is about to run into.
    let ax = Math.cos(Math.atan2(ty - h.y, tx - h.x));
    let ay = Math.sin(Math.atan2(ty - h.y, tx - h.x));
    for (let k = 3; k < W.segs.length; k++) {
      const sg = W.segs[k];
      const dx = h.x - sg.x;
      const dy = h.y - sg.y;
      const dist = Math.hypot(dx, dy);
      const reach = (sg.s + sizeAt(0)) * 0.95;
      if (dist > 0.1 && dist < reach) {
        const f = ((reach - dist) / reach) * 2.4;
        ax += (dx / dist) * f;
        ay += (dy / dist) * f;
      }
    }
    if (W.time > W.keepAt) measureKeepOut();
    const near = 44 * W.u;
    for (const k of W.keepOut) {
      const dx = h.x - clamp(h.x, k.x0, k.x1);
      const dy = h.y - clamp(h.y, k.y0, k.y1);
      const dist = Math.hypot(dx, dy);
      if (dist < 0.1) {
        ax += Math.sign(h.x - (k.x0 + k.x1) / 2) * 0.6;
        ay += 3;
      } else if (dist < near) {
        const f = ((near - dist) / near) * 3;
        ax += (dx / dist) * f;
        ay += (dy / dist) * f;
      }
    }
    const edge = 70 * W.u;
    ax += clamp((edge - h.x) / edge, 0, 1) * 2 - clamp((h.x - (W.w - edge)) / edge, 0, 1) * 2;
    ay += clamp((edge - h.y) / edge, 0, 1) * 2 - clamp((h.y - (W.h - edge)) / edge, 0, 1) * 2;
    const want = Math.atan2(ay, ax);
    const da = ((((want - h.a) % (Math.PI * 2)) + Math.PI * 3) % (Math.PI * 2)) - Math.PI;
    W.boost = Math.max(W.surge ? 2.6 : 0, W.boost - dt * 1.6);
    const speed = 38 * W.u * slow * (1 + W.boost);
    // Turning tighter than about one segment wide would fold the body onto itself.
    const turn = (p ? 2.6 : Math.min(1.7, speed / (36 * W.u))) * dt;
    h.a += clamp(da, -turn, turn);
    const dir = h.a + Math.sin(W.time * 2.7) * 0.34;
    const m = 32 * W.u;
    h.x = clamp(h.x + Math.cos(dir) * speed * dt, m, W.w - m);
    h.y = clamp(h.y + Math.sin(dir) * speed * dt, m, W.h - m);
    const lastPt = W.trail[W.trail.length - 1];
    if (Math.hypot(h.x - lastPt.x, h.y - lastPt.y) > 1.2) W.trail.push({ x: h.x, y: h.y });
    if (W.grow > 0) W.grow = Math.max(0, W.grow - dt / 0.34);
    if (W.bulge >= 0) {
      W.bulge += dt * (W.surge ? 34 : 20);
      if (W.bulge > W.recs.length + 3) W.bulge = W.surge ? 0 : -1;
    }
    if (W.surge && Math.random() < 0.7) {
      W.chips.push({ text: Math.floor(Math.random() * 256).toString(16).padStart(2, "0"), kind: Math.random() < 0.15 ? "code" : "body", t0: W.time, dur: 0.5, x0: W.w * (0.15 + Math.random() * 0.7), y0: W.h + 14, bend: (Math.random() - 0.5) * 160, done: null });
    }
    if (W.time > W.blinkAt + 0.14) W.blinkAt = W.time + 2.5 + Math.random() * 4;
  }

  // Segment centres at the given distances behind the head, walking back along the trail.
  function place(ds) {
    const T = W.trail;
    const out = [];
    let i = T.length - 1;
    let acc = 0;
    for (const d of ds) {
      while (i > 0) {
        const L = Math.hypot(T[i - 1].x - T[i].x, T[i - 1].y - T[i].y);
        if (acc + L >= d) break;
        acc += L;
        i--;
      }
      if (i > 0) {
        const a = T[i];
        const b = T[i - 1];
        const L = Math.hypot(b.x - a.x, b.y - a.y) || 1;
        const t = (d - acc) / L;
        out.push({ x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t, a: Math.atan2(a.y - b.y, a.x - b.x) });
      } else {
        const a = T[0];
        const b = T[1] || { x: a.x + 1, y: a.y };
        const ang = Math.atan2(b.y - a.y, b.x - a.x);
        out.push({ x: a.x - Math.cos(ang) * (d - acc), y: a.y - Math.sin(ang) * (d - acc), a: ang });
      }
    }
    if (!reduce && i > 400) T.splice(0, i - 400);
    return out;
  }

  function layout() {
    const n = Math.max(1, W.recs.length);
    const sizes = [];
    const ds = [];
    let d = 0;
    for (let k = 0; k < n; k++) {
      const s = sizeAt(k);
      if (k > 0) d += (sizes[k - 1] + s) / 2 + 9 * W.u;
      sizes.push(s);
      ds.push(d);
    }
    const b = ease(W.grow);
    if (b > 0) {
      for (let k = 0; k < n; k++) {
        if (k === 0) { sizes[0] *= lerp(1, 0.35, b); continue; }
        if (W.prevD[k - 1] != null) {
          ds[k] = lerp(ds[k], W.prevD[k - 1], b);
          sizes[k] = lerp(sizes[k], W.prevS[k - 1], b);
        }
      }
      for (let k = 1; k < n; k++) ds[k] = Math.max(ds[k], ds[k - 1]);
    }
    W.lastD = ds;
    W.lastS = sizes;
    const pts = place(ds);
    W.segs = pts.map((p, k) => {
      let s = sizes[k];
      if (!reduce) {
        s *= 1 + 0.035 * Math.sin(W.time * 5 - k * 0.7);
        if (W.bulge >= 0) s *= 1 + 0.2 * Math.exp(-((k - W.bulge) ** 2) / 1.4);
      }
      return { ...p, s, k, rec: W.recs[k] || null };
    });
  }

  function hitTest(p) {
    for (const sg of W.segs) if (Math.hypot(p.x - sg.x, p.y - sg.y) < sg.s * 0.62) return sg;
    return null;
  }

  function hoverAt(p) {
    const hit = hitTest(p);
    W.hover = hit?.rec ? hit.rec.seq : null;
    if (!hit || !hit.rec) { ui.tip.hidden = true; return; }
    const r = hit.rec;
    const lines = [
      [`#${nf.format(r.seq)}${hit.k === 0 ? " · head" : ""}`, "t"],
      [`"${r.tampered && r.now != null ? r.now : r.payload}"`, r.tampered ? "p bad" : "p"],
    ];
    if (r.tampered) lines.push([`sealed as "${r.payload}"`, "d"], [`payload  ${short(r.nowHash || "")} now`, "d bad"], [`stored   ${short(r.payloadHash)}`, "d"]);
    lines.push([`prev  ${r.seq === 1 ? "genesis" : short(r.prev)}`, "d"], [`hash  ${short(r.event)}`, "d"], [new Date(r.time).toLocaleTimeString() + " · write-once", "d"]);
    ui.tip.replaceChildren(...lines.map(([t, c]) => h("span", c, t)));
    ui.tip.hidden = false;
    const tw = ui.tip.offsetWidth;
    const th = ui.tip.offsetHeight;
    let x = clamp(hit.x - tw / 2, 8, W.w - tw - 8);
    let y = hit.y - hit.s / 2 - th - 12;
    if (y < 8) y = hit.y + hit.s / 2 + 12;
    ui.tip.style.transform = `translate(${Math.round(x)}px, ${Math.round(y)}px)`;
    invalidate();
  }

  function rr(x, y, w, h, r) {
    g.beginPath();
    if (g.roundRect) g.roundRect(x, y, w, h, r);
    else g.rect(x, y, w, h);
  }

  function glowOf(seq) {
    const gl = W.glow.get(seq);
    if (!gl || W.time < gl.at) return null;
    const age = W.time - gl.at;
    const alpha = gl.hold ? 1 : 1 - clamp((age - 0.9) / 0.9, 0, 1);
    if (alpha <= 0) { W.glow.delete(seq); return null; }
    return { color: gl.color === "ok" ? C.ok : C.bad, alpha };
  }

  function draw() {
    const { w, h: H, dpr } = W;
    g.setTransform(dpr, 0, 0, dpr, 0, 0);
    g.clearRect(0, 0, w, H);
    layout();
    const segs = W.segs;
    const n = segs.length;
    const hidden = Math.max(0, (W.recs[0]?.seq ?? 0) - W.recs.length);
    const fade = (k) => (hidden > 0 && n > 4 ? clamp(0.35 + (n - 1 - k) * 0.17, 0.35, 1) : 1);

    for (const rg of W.rings) {
      const t = (W.time - rg.t0) / 1.3;
      if (t < 0 || t > 1 || !segs[0]) continue;
      g.globalAlpha = (1 - t) * 0.55;
      g.strokeStyle = rg.color;
      g.lineWidth = 1.5;
      g.beginPath();
      g.arc(segs[0].x, segs[0].y, 14 + ease(t) * 190 * W.u, 0, Math.PI * 2);
      g.stroke();
    }
    W.rings = W.rings.filter((rg) => W.time - rg.t0 < 1.3);
    g.globalAlpha = 1;

    // links: each record names the hash of the one before it
    for (let k = n - 1; k >= 1; k--) {
      const a = segs[k];
      const b = segs[k - 1];
      const gl = b.rec ? glowOf(b.rec.seq) : null;
      g.globalAlpha = fade(k);
      g.strokeStyle = gl ? gl.color : C.sealLine;
      g.lineWidth = 2.4 * W.u;
      g.beginPath();
      g.moveTo(a.x, a.y);
      g.lineTo(b.x, b.y);
      g.stroke();
    }
    g.globalAlpha = 1;

    const shakeOf = (rec) => {
      if (!W.shake || !rec || rec.seq !== W.shake.seq) return 0;
      const t = W.time - W.shake.t0;
      if (t > 0.55) { W.shake = null; return 0; }
      return reduce ? 0 : Math.sin(t * 58) * 5 * (1 - t / 0.55);
    };

    for (let k = n - 1; k >= 1; k--) {
      const sg = segs[k];
      const off = shakeOf(sg.rec);
      const x = sg.x - Math.sin(sg.a) * off;
      const y = sg.y + Math.cos(sg.a) * off;
      const s = sg.s;
      const gl = sg.rec ? glowOf(sg.rec.seq) : null;
      const bad = sg.rec && W.cracks.has(sg.rec.seq);
      g.globalAlpha = fade(k);
      g.save();
      g.translate(x, y);
      g.rotate(sg.a);
      if (C.dark) { g.shadowColor = "rgba(0,0,0,.55)"; g.shadowBlur = 14; g.shadowOffsetY = 4; }
      rr(-s / 2, -s / 2, s, s, s * 0.27);
      const grad = g.createLinearGradient(0, -s / 2, 0, s / 2);
      grad.addColorStop(0, C.surface2);
      grad.addColorStop(1, C.surface);
      g.fillStyle = grad;
      g.fill();
      g.shadowColor = "transparent";
      g.lineWidth = gl || bad ? 2 : 1.2;
      g.strokeStyle = bad ? C.bad : gl ? gl.color : C.line2;
      g.stroke();
      if (gl && !bad) {
        g.globalAlpha = fade(k) * gl.alpha * 0.16;
        g.fillStyle = gl.color;
        g.fill();
        g.globalAlpha = fade(k);
      }
      if (bad) {
        g.strokeStyle = C.bad;
        g.lineWidth = 1.8;
        g.beginPath();
        g.moveTo(-s * 0.44, -s * 0.12);
        g.lineTo(-s * 0.12, s * 0.1);
        g.lineTo(s * 0.04, -s * 0.14);
        g.lineTo(s * 0.22, s * 0.12);
        g.lineTo(s * 0.44, -s * 0.02);
        g.stroke();
      }
      if (sg.rec && sg.rec.seq === S.target && W.running) {
        g.setLineDash([3, 3]);
        g.strokeStyle = C.seal;
        g.lineWidth = 1.3;
        rr(-s / 2 - 5, -s / 2 - 5, s + 10, s + 10, s * 0.32);
        g.stroke();
        g.setLineDash([]);
      }
      g.restore();
      if (sg.rec) {
        const label = nf.format(sg.rec.seq).replace(/,/g, "");
        const fs = Math.min(12.5 * W.u + 1, (s * 0.84) / (label.length * 0.62));
        g.font = `600 ${fs.toFixed(1)}px "IBM Plex Mono", ui-monospace, monospace`;
        g.textAlign = "center";
        g.textBaseline = "middle";
        g.fillStyle = bad ? C.bad : C.ink;
        const small = s < 33;
        g.fillText(label, x, small ? y : y - s * 0.12);
        if (!small) {
          g.font = `400 ${(fs * 0.78).toFixed(1)}px "IBM Plex Mono", ui-monospace, monospace`;
          g.fillStyle = C.muted;
          g.fillText(sg.rec.event.slice(0, 4), x, y + s * 0.2);
        }
      }
    }
    g.globalAlpha = 1;

    // rivets on the links, where the prev-hash pointer sits
    for (let k = n - 1; k >= 1; k--) {
      const a = segs[k];
      const b = segs[k - 1];
      const gl = b.rec ? glowOf(b.rec.seq) : null;
      const mx = (a.x + b.x) / 2;
      const my = (a.y + b.y) / 2;
      g.globalAlpha = fade(k);
      g.fillStyle = gl ? gl.color : C.seal;
      g.beginPath();
      g.arc(mx, my, 2.6 * W.u, 0, Math.PI * 2);
      g.fill();
    }
    g.globalAlpha = 1;

    if (hidden > 0 && n > 1) {
      const t = segs[n - 1];
      const e = W.earlier && W.time >= W.earlier.at && W.time - W.earlier.at < 1.8 ? (W.earlier.color === "ok" ? C.ok : C.bad) : C.muted;
      const label = `+${nf.format(hidden)} earlier`;
      g.font = `500 ${(11.5 * W.u + 1).toFixed(1)}px "IBM Plex Mono", ui-monospace, monospace`;
      const tw = g.measureText(label).width;
      // Park the label off the tail wherever it has the most clear floor, and keep it there unless that gets much worse.
      const spot = (off) => {
        const ang = t.a + Math.PI + off;
        const d = t.s * 0.5 + 12 * W.u + (tw / 2) * Math.abs(Math.cos(off)) + 10 * W.u * Math.abs(Math.sin(off));
        const x = clamp(t.x + Math.cos(ang) * d, tw / 2 + 10, W.w - tw / 2 - 10);
        const y = clamp(t.y + Math.sin(ang) * d, 14, W.h - 14);
        let room = Infinity;
        for (let k = 0; k < n - 1; k++) {
          const sg = segs[k];
          const dx = Math.max(0, Math.abs(sg.x - x) - tw / 2);
          const dy = Math.max(0, Math.abs(sg.y - y) - 9);
          room = Math.min(room, Math.hypot(dx, dy) - sg.s * 0.55);
        }
        if (blocked(x, y)) room -= 200;
        return { x, y, room };
      };
      const offs = [0, 0.7, -0.7, 1.4, -1.4];
      let pick = spot(offs[W.labelAt] ?? 0);
      for (let i = 0; i < offs.length; i++) {
        const c = spot(offs[i]);
        if (c.room > pick.room + 12) { pick = c; W.labelAt = i; }
      }
      g.globalAlpha = 0.86;
      g.fillStyle = C.bg;
      rr(pick.x - tw / 2 - 7, pick.y - 9 * W.u - 2, tw + 14, 18 * W.u + 4, 9 * W.u + 2);
      g.fill();
      g.globalAlpha = 1;
      g.fillStyle = e;
      g.textAlign = "center";
      g.textBaseline = "middle";
      g.fillText(label, pick.x, pick.y);
    }

    drawHead(segs[0], shakeOf(segs[0].rec));
    drawPeek();

    for (const lk of W.locks) {
      const t = W.time - lk.t0;
      const sg = segs.find((x) => x.rec && x.rec.seq === lk.seq);
      if (!sg) continue;
      const a = 1 - clamp((t - 1.1) / 0.5, 0, 1);
      const lift = reduce ? 0 : ease(clamp(t / 0.3, 0, 1)) * 10;
      lock(sg.x, sg.y - sg.s / 2 - 16 - lift, a);
    }
    W.locks = W.locks.filter((lk) => W.time - lk.t0 < 1.6);

    for (const c of W.chips) {
      const t = (W.time - c.t0) / c.dur;
      if (t < 0) continue;
      if (t >= 1) { if (c.done) { const d = c.done; c.done = null; d(); } continue; }
      const e = ease(t);
      const hx = segs[0].x;
      const hy = segs[0].y;
      const cx = (c.x0 + hx) / 2 + c.bend;
      const cy = Math.min(c.y0, hy) - 90 * W.u;
      const x = (1 - e) ** 2 * c.x0 + 2 * (1 - e) * e * cx + e * e * hx;
      const y = (1 - e) ** 2 * c.y0 + 2 * (1 - e) * e * cy + e * e * hy;
      const sc = t > 0.8 ? 1 - (t - 0.8) / 0.2 * 0.7 : 1;
      g.globalAlpha = t > 0.85 ? (1 - t) / 0.15 : 1;
      const bw = 21 * sc;
      const bh = 15 * sc;
      rr(x - bw / 2, y - bh / 2, bw, bh, 4 * sc);
      g.fillStyle = c.kind === "code" ? C.seal : c.kind === "len" ? C.bg : C.surface2;
      g.fill();
      g.lineWidth = 1;
      g.strokeStyle = c.kind === "len" ? C.info : c.kind === "code" ? C.seal : C.line2;
      g.stroke();
      g.font = `500 ${(9.5 * sc).toFixed(1)}px "IBM Plex Mono", ui-monospace, monospace`;
      g.textAlign = "center";
      g.textBaseline = "middle";
      g.fillStyle = c.kind === "code" ? "#12151C" : c.kind === "len" ? C.info : C.ink2;
      g.fillText(c.text, x, y + 0.5);
    }
    W.chips = W.chips.filter((c) => W.time - c.t0 < c.dur || c.done);
    g.globalAlpha = 1;
  }

  // Reuse the real frame, centered on its records; the preview never starts another engine.
  function drawPeek() {
    if (!W.peekOnScreen || !W.peekW || !W.peekH) return;
    const left = Math.min(...W.segs.map((s) => s.x - s.s));
    const right = Math.max(...W.segs.map((s) => s.x + s.s));
    const top = Math.min(...W.segs.map((s) => s.y - s.s));
    const bottom = Math.max(...W.segs.map((s) => s.y + s.s));
    const scale = Math.min(1, W.peekW / Math.max(320 * W.u, right - left + 40), W.peekH / Math.max(200 * W.u, bottom - top + 40));
    peekG.setTransform(W.dpr, 0, 0, W.dpr, 0, 0);
    peekG.clearRect(0, 0, W.peekW, W.peekH);
    peekG.drawImage(ui.canvas, W.peekW / 2 - (left + right) / 2 * scale, W.peekH / 2 - (top + bottom) / 2 * scale, W.w * scale, W.h * scale);
  }

  function drawHead(sg, off) {
    if (!sg) return;
    const s = sg.s;
    const x = sg.x - Math.sin(sg.a) * off;
    const y = sg.y + Math.cos(sg.a) * off;
    const a = sg.a;
    const gl = sg.rec ? glowOf(sg.rec.seq) : null;
    g.save();
    g.translate(x, y);
    g.rotate(a);
    g.shadowColor = C.seal;
    g.shadowBlur = C.dark ? 30 : 14;
    rr(-s / 2, -s / 2, s, s, s * 0.3);
    const grad = g.createLinearGradient(-s / 2, 0, s / 2, 0);
    grad.addColorStop(0, C.seal);
    grad.addColorStop(1, C.sealInk);
    g.fillStyle = grad;
    g.fill();
    g.shadowColor = "transparent";
    g.lineWidth = gl ? 2.4 : 1;
    g.strokeStyle = gl ? gl.color : "rgba(0,0,0,.22)";
    g.stroke();
    g.restore();

    const look = W.pointer && W.time - W.pointerAt < 3.5 ? Math.atan2(W.pointer.y - y, W.pointer.x - x) : a;
    const blink = !reduce && W.time > W.blinkAt && W.time < W.blinkAt + 0.14;
    for (const side of [-1, 1]) {
      const fx = s * 0.17;
      const fy = s * 0.2 * side;
      const ex = x + Math.cos(a) * fx - Math.sin(a) * fy;
      const ey = y + Math.sin(a) * fx + Math.cos(a) * fy;
      const r = s * 0.135;
      if (W.eyes === "bad") {
        g.strokeStyle = "#12151C";
        g.lineWidth = 2.2;
        g.beginPath();
        g.moveTo(ex - r * 0.7, ey - r * 0.7); g.lineTo(ex + r * 0.7, ey + r * 0.7);
        g.moveTo(ex + r * 0.7, ey - r * 0.7); g.lineTo(ex - r * 0.7, ey + r * 0.7);
        g.stroke();
        continue;
      }
      g.fillStyle = "#FFFDF5";
      g.beginPath();
      g.ellipse(ex, ey, r, blink ? r * 0.12 : r, 0, 0, Math.PI * 2);
      g.fill();
      if (!blink) {
        g.fillStyle = "#12151C";
        g.beginPath();
        g.arc(ex + Math.cos(look) * r * 0.42, ey + Math.sin(look) * r * 0.42, r * 0.5, 0, Math.PI * 2);
        g.fill();
      }
    }
  }

  function lock(x, y, alpha) {
    g.globalAlpha = alpha;
    g.fillStyle = C.bad;
    g.strokeStyle = C.bad;
    g.lineWidth = 2;
    g.beginPath();
    g.arc(x, y - 4, 4.5, Math.PI, 0);
    g.stroke();
    rr(x - 7, y - 4, 14, 10, 2.5);
    g.fill();
    g.globalAlpha = 1;
  }

  return { init, start, whenVisible, feed, commit, beam, reject, crack, surge, clear, capacity, invalidate };
})();

if (fig) main();
