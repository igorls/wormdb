/**
 * Unpacks a release archive and uses what is inside it, the way a new user would.
 *
 *   bun run scripts/smoke-release.ts <archive> [version]
 *
 * It checks the file list, starts the packed server with the packed config, proves
 * that a write-once record survives a restart and cannot be changed, and calls the
 * packed library through its C interface. With [version] it also checks `--version`.
 */
import { strict as assert } from "node:assert";
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { mkdtempSync, readdirSync, rmSync, statSync } from "node:fs";
import { connect, createServer, type AddressInfo } from "node:net";
import { networkInterfaces, tmpdir } from "node:os";
import { basename, join, resolve } from "node:path";
import { dlopen, FFIType, ptr } from "bun:ffi";
import { WormClient } from "../apps/bun/src/lib/client";

if (process.argv[2] === "--library") {
  useLibrary(process.argv[3], process.argv[4]);
  process.exit(0);
}

const archive = resolve(process.argv[2] ?? "");
const version = process.argv[3];
const name = basename(archive).replace(/\.(tar\.gz|zip)$/, "");
const windows = name.includes("windows");
const exe = windows ? ".exe" : "";
const library = windows ? "wormdb_ffi.dll" : name.includes("macos") ? "libwormdb_ffi.dylib" : "libwormdb_ffi.so";

const work = mkdtempSync(join(tmpdir(), "wormdb-release-"));
const home = join(work, name);
const pause = (ms: number) => new Promise(done => setTimeout(done, ms));
const step = (text: string) => console.log(`ok  ${text}`);

/** Writes one record through the C interface and prints the library's version. */
function useLibrary(file: string, data: string) {
  const text = (value: string) => Buffer.from(value);
  const { symbols } = dlopen(file, {
    wormdb_version: { args: [], returns: FFIType.cstring },
    wormdb_open_sync: { args: [FFIType.ptr], returns: FFIType.ptr },
    wormdb_set_worm: { args: [FFIType.ptr, FFIType.ptr, FFIType.u64, FFIType.ptr, FFIType.u64], returns: FFIType.i32 },
    wormdb_close: { args: [FFIType.ptr], returns: FFIType.void },
  });
  const db = symbols.wormdb_open_sync(ptr(text(`${data}\0`)));
  assert.ok(db, "the library could not open a database");
  const key = text("audit"), value = text("entry");
  const write = () => symbols.wormdb_set_worm(db, ptr(key), key.length, ptr(value), value.length);
  assert.equal(write(), 0);
  assert.notEqual(write(), 0, "the library must refuse a second write");
  symbols.wormdb_close(db);
  console.log(String(symbols.wormdb_version()));
}

function freePort(): Promise<number> {
  return new Promise((done, fail) => {
    const probe = createServer().on("error", fail).listen(0, "127.0.0.1", () => {
      const { port } = probe.address() as AddressInfo;
      probe.close(() => done(port));
    });
  });
}

function reachable(host: string, port: number): Promise<boolean> {
  return new Promise(done => {
    const socket = connect({ host, port, timeout: 1000 });
    const finish = (yes: boolean) => { socket.destroy(); done(yes); };
    socket.on("connect", () => finish(true)).on("error", () => finish(false)).on("timeout", () => finish(false));
  });
}

async function start(port: number): Promise<ChildProcess> {
  const child = spawn(join(home, `wormdb${exe}`), ["--config", "local.json", "--port", String(port)], { cwd: home });
  let log = "";
  child.stderr!.on("data", data => { log += data; });
  child.stdout!.on("data", data => { log += data; });
  for (let i = 0; i < 100; i++) {
    if (child.exitCode !== null || child.signalCode !== null) break;
    if (await reachable("127.0.0.1", port)) return child;
    await pause(100);
  }
  child.kill();
  throw new Error(`the server did not start:\n${log}`);
}

async function stop(child: ChildProcess) {
  const gone = new Promise(done => child.once("exit", done));
  child.kill();
  await gone;
}

try {
  const tar = process.platform === "win32" ? join(process.env.SYSTEMROOT!, "System32", "tar.exe") : "tar";
  const unpack = spawnSync(tar, ["-xf", archive, "-C", work], { encoding: "utf8" });
  assert.equal(unpack.status, 0, unpack.stderr);
  const files = [
    `wormdb${exe}`, `wormdb-sst${exe}`, library, "wormdb.h", "local.json",
    "LICENSE", "THIRD_PARTY_NOTICES.md", "licenses/meshguard.txt", "licenses/zig.txt",
    ...(windows ? ["wormdb_ffi.lib", "licenses/mingw-w64.txt"] : []),
  ];
  for (const file of files) assert.ok(statSync(join(home, file)).size > 0, `${file} is empty`);
  assert.deepEqual(readdirSync(work), [name], "the archive must hold one folder");
  step(`${basename(archive)} holds ${files.length} files in one folder`);

  const shown = spawnSync(join(home, `wormdb${exe}`), ["--version"], { encoding: "utf8" });
  assert.equal(shown.status, 0, shown.stderr);
  assert.match(shown.stdout, /^wormdb \d+\.\d+\.\d+/);
  if (version) assert.equal(shown.stdout.trim(), `wormdb ${version}`);
  step(shown.stdout.trim());

  const port = await freePort();
  const client = new WormClient({ host: "127.0.0.1", port, timeoutMs: 5000 });
  const refused = { type: "error", message: "WORM violation: key is immutable" };
  let server = await start(port);
  try {
    const outside = Object.values(networkInterfaces()).flat().find(a => a && a.family === "IPv4" && !a.internal);
    if (outside) assert.equal(await reachable(outside.address, port), false, "local.json must stay on this machine");
    assert.deepEqual(await client.send("SET audit:001 ready WORM"), { type: "ok" });
    assert.deepEqual(await client.send("SET audit:001 changed"), refused);
    assert.deepEqual(await client.send("EXEC increment visits 5"), { type: "bulk", value: "5" });
    await pause(500); // the write-ahead log is flushed in the background
  } finally { await stop(server); }
  server = await start(port);
  try {
    assert.deepEqual(await client.send("GET audit:001"), { type: "bulk", value: "ready" });
    assert.deepEqual(await client.send("DEL audit:001"), refused);
  } finally { await stop(server); }
  step("a write-once record survives a restart and refuses changes");

  // In a process of its own: Windows cannot delete a library that is still loaded.
  const embedded = spawnSync(process.execPath, [import.meta.path, "--library", join(home, library), join(work, "embedded")], { encoding: "utf8" });
  assert.equal(embedded.status, 0, embedded.stderr);
  step(`${library} works (${embedded.stdout.trim()})`);
} finally {
  rmSync(work, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
}
