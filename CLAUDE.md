# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

WormDB is a distributed key-value store written in **Zig 0.17**, with a WORM (write-once-read-many) mode, pub/sub event streaming, verifiable append logs, encrypted clustering, and a co-located vector-search engine. The server is a single static binary; the engine also builds as a C FFI library and a WebAssembly module. The Bun/TypeScript code under `apps/` is reference clients and tooling, not part of the server.

## Build, Test, Run

**Linux** is the only platform with clustering and the epoll/io_uring engine backends. **Windows** and **macOS** run single-node (threadpool backend, no clustering) — see [docs/WINDOWS.md](docs/WINDOWS.md). CI runs the test suite on Linux and Windows; the release workflow also builds macOS (arm64, x86_64) and Linux aarch64.

Requires **Zig 0.17+**. **libsodium is optional**: `-Dcrypto-backend=auto` (default) links it on Linux (vendored `deps/lib/libsodium.so`) and uses `std.crypto` everywhere else; `-Dcrypto-backend=std` (alias `-Dno-sodium`) drops it on every target; `-Dcrypto-backend=sodium` forces it (Windows then links the vendored static `deps/lib/windows-x86_64/libsodium.a`). [build.zig](build.zig)'s `linkCrypto` holds the branching.

Platform-specific code is centralized: OS branching lives in [src/core/compat.zig](src/core/compat.zig) (time, socket I/O, `setNoDelay`), with Linux-only backends gated in [src/server/mod.zig](src/server/mod.zig) and cluster/WireGuard calls comptime-gated in [src/cluster/node.zig](src/cluster/node.zig). Prefer adding to `compat.zig` over reaching into `std` directly.

```bash
# First-time setup. deps/meshguard is a required submodule and is empty until fetched;
# the build fails without it. libwtf/msquic are needed only for -Dquic=true.
git submodule update --init deps/meshguard   # enough for every build except QUIC
git submodule update --init --recursive      # also fetches the QUIC dependencies

zig build                            # debug build: zig-out/bin/wormdb, wormdb-sst, and the FFI library
zig build -Doptimize=ReleaseSmall    # production build
zig build -Dcrypto-backend=std       # no libsodium on any target
zig build -Dquic=true                # opt-in QUIC/WebTransport gateway (needs prebuilt deps/msquic + deps/libwtf)
zig build ffi                        # only the embedding FFI library (libwormdb_ffi)
zig build wasm -Dtarget=wasm32-wasi  # browser/WASI module: zig-out/bin/wormdb_ffi.wasm
zig build run -- --port 6389 --data ./data   # build + run with args after `--`
```

### Tests

```bash
zig build test                  # full Zig suite — src/lib.zig refAllDecls walks every module's tests
zig test src/vector/distance.zig    # single self-contained module (no libsodium link)
zig build wasm-smoke -Dtarget=wasm32-wasi   # FFI smoke tests against the wasm module (needs bun)
bun run scripts/test-security.ts zig-out/bin/wormdb   # live security suite against a built server (CI runs it)
cd apps/bun && bun test         # TypeScript client tests (mocked sockets, no running server needed)
zig build bench                 # benchmark binaries from bench/*.zig
zig run src/vector/bench.zig -O ReleaseFast -lc   # vector search microbench
```

There is no single-test-by-name runner for Zig here; isolate by passing one file to `zig test`. That works only for files whose imports stay inside their own directory, such as `src/vector/distance.zig`. Most of `storage`, `server`, `cluster`, and `procedures` import `../core` and friends ("import of file outside module path"), so test those through `zig build test`.

## Architecture

`src/lib.zig` is the module root; `src/main.zig` is the executable (arg parsing, config load, wiring, backend selection). Everything is composed in `startServer()` in [src/main.zig](src/main.zig) — read that function to see how Store, EventBus, Cluster, NamespaceRegistry, Server, and the gateways connect. `src/ffi.zig` is the C-ABI surface over `Store` (header in `ffi/wormdb.h`, Swift and Android wrappers under `ffi/`); `src/wasm_root.zig` is the wasm entry, where cluster code is compiled out and cluster procedures return `error.ClusterUnsupportedOnThisTarget`.

Module map (each is a directory with `mod.zig`):

- **core** — `types.zig` (Entry/Command/Response/CommandId), `config.zig` (JSON config + CLI override schema), `compat.zig` (Zig-0.17 std shims: Io, Mutex, net, time, randomBytes), `hlc.zig` (64-bit hybrid logical clock), `predicate.zig` (the small filter grammar shared by `SUB` filters, `mem_query`, and `mem_range`).
- **storage** — `store.zig` is a **256-shard** `StringHashMap`, sharded by `FNV1a(key) & 255`; each shard has its own mutex. A single radix-partitioned (first-byte) ordered B+Tree (`btree.zig`, `Store.ordered`) indexes the same `*Entry` objects, so prefix scans, cursor pagination, and prefix counts touch one bucket instead of every shard. Every mutation must go through `shardPutLocked`/`shardRemoveLocked` (or `Store.deleteUnsafe`) to keep the hashmap and the B+Tree in sync; lock order is strictly `shard.mutex -> bucket.lock`. `wal.zig` is an append-only WAL with per-record CRC32 (see the write path below). Snapshots use magic `WDBSNAP1`; **v2** appends an HNSW trailer (`WDBHNSW2`) so vector graphs persist alongside KV. Frozen read-only segments: `segment.zig` (`.wseg`, u64-keyed tables mounted from the `segments` config section, read by domain procedures; spec in [docs/WSEG_FORMAT.md](docs/WSEG_FORMAT.md)) and `sst.zig` (`.wsst`, string-keyed, attached with `Store.attachSst` as a transparent overlay that live keys shadow; built offline from a snapshot by `wormdb-sst` in `src/tools/sst_build.zig`).
- **protocol** — `wire.zig` is the WormWire binary codec. Client connections open with magic `0x57 0x57` ("WW"); replication connections use `0x57 0x33` ("W3": mutual org handshake, then every frame travels in an encrypted `cluster/secure_channel.zig` record), with `0x57 0x32` ("W2", one-way auth, plaintext) accepted inbound for rolling upgrades and `0x57 0x52` ("WR", unauthenticated) only under `--cluster-open`. Frames are `[1B id/code][4B big-endian len][payload]`, 16 MiB max; enforcing listeners accept only 16 KiB frames until `AUTH` succeeds. Raw `nc`/`telnet` is rejected.
- **server** — `executor.zig` is the transport-agnostic command dispatcher (used by all backends). The standalone binary accepts only `--backend threadpool` (`tcp.zig`, thread-per-connection, pipelined responses coalesced into fewer writes); `epoll.zig` and `uring.zig` are Linux engine-API backends that lack TCP `AUTH`, resource limits, and replication integration, and `validateBackend` in main.zig rejects them. On Linux, `tcp.zig` parks idle pub/sub sessions on an epoll `SubReactor` instead of holding a worker thread. `gateway.zig` is a WebSocket bridge for browsers (WormWire binary frames, plus JSON-RPC 2.0 text frames and plain `GET /api/...` routes registered by domain packages); `quic_gateway.zig` is compile-time gated behind `-Dquic`. `auth.zig` validates Ed25519 SCT tokens (per-gateway enforcement); `connection_limit.zig` and `metrics.zig` back the per-IP caps, request budgets, and `STATUS` counters.
- **event** — `bus.zig`, prefix-matched pub/sub channels with optional predicate filters. `SUB vec:` catches every `vec:*` event. A plain `SET` publishes nothing; events come from `PUB` and from procedures and vector writes.
- **cluster** — `node.zig` embeds meshguard for SWIM gossip discovery and failure detection; with `org_trust` enforced only certificate-holding nodes join the mesh. Replication is WormWire over TCP with the W3 handshake and ChaCha20-Poly1305 session encryption (`secure_channel.zig`), independent of the WireGuard route. No central coordinator. Holds persistent `PeerConnection`s; new peers trigger an anti-entropy full-state sync, scoped by the peer's org (`peerMayReceive`). `org_trust.zig` holds grants, `presence.zig` backs `cluster_presence`.
- **proof** — append-log and proof primitives behind the `append_log_*` procedures: hash chain (`append_log.zig`), Merkle mountain range (`mmr.zig`), signed checkpoints (`checkpoint.zig`), witness receipts (`witness.zig`), portable proof bundles (`proof_bundle.zig`), prefix roots used by anti-entropy (`prefix_root.zig`), and the org-to-org delegation log (`trust_log.zig`). Wire formats are in [docs/protocol/proofs.md](docs/protocol/proofs.md).
- **procedures** — compiled-in `EXEC` handlers (see below).
- **vector** — `distance.zig` (target-adaptive `@Vector` SIMD: AVX-512, AVX2, NEON/SSE2/simd128; cosine/dot/L2 + Hamming + binary quantization), `hnsw.zig` (flat-slab graph index; `insertBatchParallel` links batches of 32+ vectors on several threads), `index.zig` (`NamespaceIndex` + `NamespaceRegistry`, per-namespace), `metric.zig`, `topk.zig` (bounded min-heap), `rabitq.zig` (1-bit RaBitQ quantization with FastScan rerank).

### Write path

`SET`/`DEL` → `executor.execute` → `store.set`/`store.delete` (local commit is authoritative, WAL appended) → if a cluster is attached, `cluster.replicateWrite`/`replicateDelete` (failures are logged, never fail the client write). WORM violations surface as `error.WormViolation` → `ERR` response.

WAL timing matters for any durability claim. In `full` persistence with `sync_writes` (the default), `Store.startBackgroundTasks` starts a background writer: producers enqueue records into 32 lanes (`Wal.commitRecordBytesForLane`) and **the client is acknowledged after the enqueue, not after the fsync**. The writer drains every lane into one batch bracketed by `batch_begin`/`batch_commit` markers, writes it, and fsyncs once. Replay applies only committed batches and trims a torn tail, so recovery lands every key at one point in time, but the latest unflushed batch can be lost. With `--no-sync`, or on single-threaded (wasm) builds, records go through `writeDirect` inline (fsync only when `sync_writes` is on).

### Vector path

Writes go through the normal durable/replicated WormWire path (`VINSERT`/`VBULKINSERT` native frames, or `EXEC vinsert`). Key layout: `vec:<ns>:<id>` (raw f32), `bq:vec:<ns>:<id>` (1-bit-per-dim hash). `vsearch` auto-selects HNSW → BQ-prefilter → brute-force by what the namespace supports; metric is frozen on a namespace's first insert. The HNSW graph is a *serving index derived from durable `vec:*` entries*. Native vector writes also append `vinsert`/`vdelete` WAL records and replicate as native frames (`replicateVinsert`/`replicateVbulkinsert`/`replicateVdelete`), so WAL replay and peers keep the graph in step. A plain `SET` of a `vec:*` key bypasses all of that: run `EXEC vreindex <ns>` after raw `SET` ingest, after recovering data written before vector WAL records existed, or when `mem_verify` reports drift. `vsearch` is local-node; `vsearch_cluster` does cluster-wide scatter-gather (Linux). `vsearch_filtered`, `vcluster`, and `vproject_2d` add filtered search, k-NN graph clustering, and 2D layout.

## Stored Procedures (`EXEC`)

Procedures are native Zig functions compiled into the binary, executed server-side under automatic shard locking — atomic multi-key ops in one round-trip. **There is a dedicated skill at [.agent/skills/wormdb-procedures/SKILL.md](.agent/skills/wormdb-procedures/SKILL.md) — read it before writing a procedure.**

Adding one touches three files:
1. `src/procedures/<name>.zig` — `pub fn execute(ctx: *Ctx) anyerror!Ctx.Result`
2. `src/procedures/registry.zig` — add the `@import` and a `PROCEDURES` table entry (name → fn)
3. `src/procedures/mod.zig` — add the `pub const` re-export

Domain-specific procedures do not belong in this repo: an external domain package exports a `manifest` (`src/procedures/domain.zig`) and the composition root registers it with `registry.registerDomains` at startup. A domain procedure whose name collides with a built-in is a build error.

The `Ctx` API ([src/procedures/context.zig](src/procedures/context.zig)) handles args, locking, store access, and responses. Non-obvious hazards baked into this design:

- **`ctx.set()`/`ctx.setInt()` bypass the WAL** (they call `store.setUnsafe`). Procedure-written data is durable only at the next snapshot. Use `ctx.setDurable*` for WAL + replication.
- **`ctx.del()` bypasses the WORM check** and the WAL. `ctx.deleteDurable` enforces WORM and replicates.
- **Lock before read**, always. Use `lockKeys2` for two keys (deadlock-safe ordering). **Max 16 shard locks** per call — exceeding silently no-ops. Locks auto-release on return; never unlock manually.
- **`setDurable`/`deleteDurable` release all held shard locks during the store-write + replicate**, then re-acquire in ascending order. This is deliberate: `replicateWrite` can trigger an anti-entropy scan that locks every shard, which would deadlock against a held lock.
- **Scratch-buffer aliasing**: `ctx.fmt()` and `ctx.randomHex()` share one 512B buffer (each call overwrites the last); `ctx.setInt()`/`ctx.valueInt()` share a separate 32B buffer. Copy a result before producing another.

## Conventions

- **Zig 0.17 is young and the std API churns.** This code uses 0.17-isms (`std.process.Init` "Juicy Main", the new `std.Io` interface, `Module`-based linking in `build.zig`). `src/core/compat.zig` centralizes std shims — prefer it over reaching into `std` directly for IO/time/random/net/mutex so a single API break is patched in one place.
- Big-endian for all multi-byte wire integers. Payloads cap at 16 MiB.
- Default ports: client **6389** (deliberately not Redis 6379), WebSocket gateway **6390**, QUIC **6393**, gossip **51821** (UDP), WireGuard **51830** (UDP).
- Config is JSON (`./wormdb.json` by default, `--config` to override); CLI flags override file values. See `printHelp` in main.zig for the full flag list and `core/config.zig` for the schema.
- Bun client test files are `apps/bun/src/lib/*.test.ts`.

## Repo Workflow

This repo runs a **PM-led agent workflow** documented in [agents/README.md](agents/README.md): work packages live in `agents/work-packages/`, reviews in `agents/reviews/`, priorities in [agents/BACKLOG.md](agents/BACKLOG.md). Execution agents stay strictly in package scope (no unrelated refactors), run the package's listed validation commands, and don't mark work complete without passing them. Commit messages follow Conventional Commits (`feat(memory):`, `fix(memory):`, `docs(rabitq):`).
