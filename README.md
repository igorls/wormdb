# WormDB

**Write-once records, compiled procedures, verifiable logs, and vector search in one Zig engine.**

WormDB is an MIT-licensed key-value store written in Zig. It keeps selected
records immutable, runs native procedures next to the data, proves what an
append-only log contains, searches embeddings stored beside your keys, and pushes
changes to subscribers. Run it as a standalone server over the WormWire binary
protocol, replicate it across a Linux mesh, or embed the engine in a Zig, C,
Swift, Kotlin, or WebAssembly application.

[Website](https://wormdb.dev/) · [Quick start](#quick-start) ·
[Features](#features) · [Documentation](#documentation) ·
[Contributing](CONTRIBUTING.md) · [Meshrooms](https://meshrooms.wormdb.dev/)

> WormDB is under active development. Start on localhost and read
> [current boundaries](#current-boundaries) before you trust it with important data.

## Contents

- [At a glance](#at-a-glance)
- [Quick start](#quick-start)
- [Features](#features)
  - [Storage engine](#storage-engine) · [Write-once records](#write-once-records) ·
    [WormWire protocol](#wormwire-protocol)
  - [Stored procedures](#stored-procedures) · [Domain packages](#domain-packages)
  - [Verifiable append logs](#verifiable-append-logs) · [Vector search](#vector-search) ·
    [Agent memory](#agent-memory)
  - [Pub/sub](#pubsub) · [Authentication and limits](#authentication-and-limits) ·
    [Clustering](#clustering)
  - [Gateways](#gateways) · [Embedding the engine](#embedding-the-engine)
- [Platforms and builds](#platforms-and-builds)
- [Configuration](#configuration)
- [Clients and tools](#clients-and-tools)
- [Current boundaries](#current-boundaries)
- [Documentation](#documentation)
- [Development](#development)

## At a glance

| Area | What you get |
| --- | --- |
| Storage | In-memory, 256-shard store with an ordered key index, a CRC32-checked write-ahead log with group commit, snapshots, and read-only memory-mapped segments for large static tables. |
| Write-once records | A per-key WORM flag. Once set, the storage layer rejects every later `SET` and `DEL` on that key. |
| Stored procedures | More than 50 built-in `EXEC` handlers compiled into the binary. Add your own in Zig, or ship them in an external domain package. |
| Verifiable logs | Hash-chained append logs with Merkle mountain range (MMR) proofs, signed checkpoints, portable proof bundles, witness co-signatures, and lease-style coordination claims. |
| Vector search | Per-namespace HNSW, binary quantization, RaBitQ, and exact search with cosine, dot product, and L2 metrics. Also filtered search, clustering, and 2D projection. |
| Agent memory | `mem_*` procedures that keep text, metadata, and embeddings together, pin the embedding model, and query with filters and recency weighting. |
| Pub/sub | Prefix-matched channels with server-side filters, pushed over the client's existing connection. |
| Access control | Ed25519-signed capability tokens, grants per operation and key pattern, namespace-scoped token minting, revocation, and per-IP and per-second limits. |
| Clustering (Linux) | MeshGuard gossip discovery, mutually authenticated and encrypted replication, org-scoped data sharing, full-state sync for joining peers, and cluster-wide vector search. |
| Gateways | A WebSocket bridge for browsers, JSON-RPC and HTTP routes for domain packages, and optional QUIC/WebTransport. |
| Embedding | A Zig library, a C FFI with Swift and Android wrappers, and a WebAssembly build that runs in a browser without a filesystem. |

## Quick start

### 1. Download and start the server

Linux and macOS, with the archive for your machine from the table below:

```sh
curl -LO https://github.com/igorls/wormdb/releases/latest/download/wormdb-linux-x86_64.tar.gz
tar -xzf wormdb-linux-x86_64.tar.gz
cd wormdb-linux-x86_64
./wormdb --config local.json
```

Windows, in PowerShell:

```powershell
curl.exe -LO https://github.com/igorls/wormdb/releases/latest/download/wormdb-windows-x86_64.zip
tar -xf wormdb-windows-x86_64.zip
cd wormdb-windows-x86_64
.\wormdb.exe --config local.json
```

| Archive | Runs on |
| --- | --- |
| `wormdb-linux-x86_64.tar.gz` | glibc 2.28 or newer (Debian 10, RHEL 8), CPU with AVX2 |
| `wormdb-linux-aarch64.tar.gz` | glibc 2.28 or newer |
| `wormdb-windows-x86_64.zip` | Windows 10 or newer, CPU with AVX2 |
| `wormdb-macos-aarch64.tar.gz` | macOS 13 or newer, Apple silicon |
| `wormdb-macos-x86_64.tar.gz` | macOS 13 or newer, Intel |

AVX2 is in Intel processors since 2013 and AMD processors since 2015. For an older
CPU or a system with musl, such as Alpine, [build from source](#build-from-source).
macOS blocks the program if a browser downloaded it, because it is not notarized;
`curl` avoids that. Each [release](https://github.com/igorls/wormdb/releases)
also has a `SHA256SUMS` file.

The archive holds the server, the `wormdb-sst` segment builder, the embedding
library with its C header, and `local.json`. That
[local configuration](examples/local.json) listens on **127.0.0.1:6389**, stores
data in `./data`, and turns off authentication and the browser gateway. Keep it on
your own machine.

#### Build from source

You need **Git** and **Zig 0.17.0**.

```sh
git clone https://github.com/igorls/wormdb.git
cd wormdb
git submodule update --init deps/meshguard
zig build -Doptimize=ReleaseSmall -Dcrypto-backend=std
./zig-out/bin/wormdb --config examples/local.json
```

On Windows, start `.\zig-out\bin\wormdb.exe` instead. The build uses Zig's
`std.crypto` backend, so it needs no libsodium, and it fetches only the MeshGuard
submodule. Zig tunes the program for the CPU it runs on; add `-Dcpu=baseline` to
use the result on other machines.

### 2. Write and read an immutable record

The example client needs [Bun](https://bun.sh) and a clone of this repository. In
another terminal, from the repository root:

```sh
bun run apps/bun/src/bin/client.ts SET audit:001 ready --worm
bun run apps/bun/src/bin/client.ts GET audit:001
```

The commands print `OK` and `ready`. Now try to change or delete the record:

```sh
bun run apps/bun/src/bin/client.ts SET audit:001 changed
bun run apps/bun/src/bin/client.ts DEL audit:001
```

Both print `ERR: WORM violation: key is immutable` and exit with a nonzero
status. Use a fresh key if you repeat the example. Leave out `--worm` to create a
mutable key.

### 3. Run a stored procedure

```sh
bun run apps/bun/src/bin/client.ts EXEC increment visits
bun run apps/bun/src/bin/client.ts EXEC increment visits 5
bun run apps/bun/src/bin/client.ts EXEC scan audit:
bun run apps/bun/src/bin/client.ts STATUS
```

`increment` prints `1`, then `6`. `scan` returns the keys under a prefix as JSON,
and `STATUS` prints server health as `key=value` lines.

WormWire is a binary protocol. Redis clients, `telnet`, and text `PING` requests
do not work with it. Use the supplied clients or implement the
[WormWire protocol](docs/protocol/index.md).

### 4. Use the Bun client in code

Save this as `example.ts` in the repository root and run `bun run example.ts`:

```ts
import { WormDB } from "./apps/bun/src/lib/wormdb";

const db = new WormDB({ host: "127.0.0.1", port: 6389 });
try {
  const sub = await db.subscribe("orders:", (evt) => {
    console.log("event", evt.channel, evt.message);
  });

  await db.set("example:greeting", "hello");
  console.log(await db.get("example:greeting")); // hello
  console.log(await db.exec("increment", "example:visits")); // 1

  await db.pub("orders:new", "order-42"); // event orders:new order-42
  await Bun.sleep(50);
  await sub.unsubscribe();
} finally {
  await db.close();
}
```

One connection carries requests and pushed events together. The client also
covers byte values, `mget`, cursor scans, `AUTH`, vectors, and append logs. See
the [Bun client](apps/bun) and the [client guide](docs/getting-started/clients.md).

## Features

### Storage engine

- **Sharded in-memory store.** Keys hash with FNV-1a into 256 shards, each with
  its own lock. A radix-partitioned ordered B+Tree indexes the same entries, so
  prefix scans, cursor pagination, and prefix counts read one range instead of
  visiting every shard.
- **Write-ahead log.** Every record carries a CRC32. With synchronous writes
  (the default), writers append to 32 independent lanes and a background thread
  commits each sweep as one atomic batch with a single fsync. Recovery applies
  only complete batches, so after a crash every key returns to the same point in
  time.
- **Snapshots.** `SAVE` writes a snapshot and truncates the WAL. Snapshot v2 also
  stores HNSW graphs, tombstones, and RaBitQ parameters, so vector indexes reload
  with the data.
- **Persistence modes.** Choose with `--persistence`:

  | Mode | Behavior | Survives a crash |
  | --- | --- | --- |
  | `full` (default) | WAL on every write, plus snapshots | Yes, up to the last flushed batch |
  | `snapshot` | Snapshots on shutdown and `SAVE` only | Last snapshot only |
  | `none` | Memory only | No |

- **Frozen segments.** Large static datasets can be served from read-only,
  memory-mapped files with no per-entry allocation:
  - `.wseg` holds u64-keyed tables. Mount them through the `segments` config
    section; domain procedures look them up by name. See the
    [WSEG format](docs/WSEG_FORMAT.md).
  - `.wsst` holds string keys and attaches to the store as a transparent overlay:
    live keys shadow frozen ones, and `GET` and prefix scans fall through to the
    segment. Build one from a snapshot with `wormdb-sst <snapshot> <out.wsst>`
    and attach it through the engine API.

See [persistence](docs/operations/persistence.md) for WAL and snapshot operations.

### Write-once records

Set the WORM flag on a write (`SET key value --worm`, or bit `0x01` in the `SET`
flags byte) and the key becomes immutable. Later `SET` and `DEL` requests return
`ERR: WORM violation: key is immutable`. The flag is stored in the WAL and in
snapshots, and it replicates with the key.

Native vector inserts and `mem_add` default to WORM. Procedure authors decide per
helper: `ctx.deleteDurable` enforces WORM, while the raw `ctx.del` does not. See
[WORM semantics](docs/architecture/worm-semantics.md).

### WormWire protocol

Connections open with the magic bytes `WW`. Every frame is
`[1B command][4B big-endian length][payload]`, with a 16 MiB cap, or 16 KiB until
`AUTH` succeeds on an enforcing listener. Clients can pipeline requests; the
server coalesces the responses into fewer writes.

| Group | Commands |
| --- | --- |
| Keys | `GET`, `SET`, `DEL` |
| Logic | `EXEC` (stored procedures) |
| Pub/sub | `SUB`, `UNSUB`, `PUB` |
| Vectors | `VINSERT`, `VDELETE`, `VBULKINSERT` |
| Server | `STATUS`, `CLUSTER STATUS`, `CLUSTER PEERS`, `SAVE`, `AUTH` |

Responses are `OK`, `VALUE`, `NULL`, `ERR`, or a pushed `EVENT`. See the
[command reference](docs/protocol/commands.md) for payload layouts and
[status fields](docs/reference/status-fields.md) for `STATUS` output.

### Stored procedures

`EXEC <name> [args...]` calls a native Zig function inside the server. It runs
under shard locks that it acquires itself, so a multi-key operation finishes in
one round trip.

| Family | Procedures | Purpose |
| --- | --- | --- |
| Keys | `mget`, `scan`, `kv_put`, `kv_get`, `kv_stats` | Batch reads, prefix scans with cursors, and reads and writes with access counters |
| Counters | `increment`, `transfer` | Atomic increment and decrement; debit and credit between two keys |
| Chat | `chat_send`, `chat_history` | Store a message under a generated key and publish it; load a room's history |
| Vectors | `vinsert`, `vdelete`, `vsearch`, `vsearch_filtered`, `vsearch_cluster`, `vsim`, `vstats`, `vreindex`, `vrabitq`, `vnsdrop`, `vcluster`, `vproject_2d` | See [vector search](#vector-search) |
| Agent memory | `mem_init`, `mem_add`, `mem_bulk_add`, `mem_meta_set`, `mem_get`, `mem_query`, `mem_range`, `mem_stats`, `mem_health`, `mem_verify`, `mem_drop`, `mem_reset_index`, `mem_capabilities` | See [agent memory](#agent-memory) |
| Append logs | `append_log_append`, `append_log_verify`, `append_log_mmr_proof`, `append_log_mmr_verify`, `append_log_checkpoint`, `append_log_proof_bundle`, `append_log_proof_verify`, `append_log_witness`, `append_log_witness_request`, `append_log_witness_import`, `append_log_witness_verify`, `proof_prefix_root` | See [verifiable append logs](#verifiable-append-logs) |
| Coordination | `append_log_claim`, `append_log_claim_status`, `append_log_claim_release`, `append_log_claim_supersede` | Task leases recorded on an append log, with no coordinator |
| Cluster | `trust_grant`, `trust_revoke`, `trust_fold`, `cluster_presence` | Signed org-to-org delegation; presence and last-seen data from gossip (Linux) |
| Auth | `auth_mint_scoped` | Mint a short-lived token for one namespace |

The [procedure registry](src/procedures/registry.zig) is the authoritative list.

**Writing your own** takes three files: the handler in `src/procedures/<name>.zig`,
an entry in `registry.zig`, and a re-export in `mod.zig`. The `Ctx` API handles
arguments, locking, store access, events, and responses. Some helpers write to
memory without the WAL; use `ctx.setDurable*` and `ctx.deleteDurable` when a write
must survive a crash and replicate. `EXEC` gives no general multi-key transaction
or rollback. Read the [procedure guide](docs/architecture/procedures.md) and the
[procedure skill](.agent/skills/wormdb-procedures/SKILL.md) before you add one.

### Domain packages

Application logic can live in its own package or repository. A domain package
exports a `manifest` with its procedures, HTTP routes, JSON-RPC WebSocket methods,
and segment tables, and the composition root registers it at startup. The engine
carries no domain code, and a domain procedure whose name collides with a built-in
fails the build.

### Verifiable append logs

The `append_log_*` procedures turn a key prefix into a tamper-evident log:

- **Hash chain.** Each record is stored as WORM and names the hash of the record
  before it. `append_log_verify` walks and checks the chain.
- **Inclusion proofs.** Records feed a Merkle mountain range;
  `append_log_mmr_proof` proves that one record is in the log.
- **Signed checkpoints.** `append_log_checkpoint` signs a sequence range and its
  MMR root with Ed25519, and stores the checkpoint as a WORM record.
- **Proof bundles.** `append_log_proof_bundle` packages a checkpoint and proofs
  into a portable byte format that anyone can verify offline, including through
  the FFI.
- **Witnesses.** A second party countersigns a checkpoint with
  `append_log_witness`, and logs can request, import, and verify those receipts.
- **Coordination claims.** `append_log_claim` records a task lease with a
  hybrid-logical-clock timestamp, so workers can claim, release, and supersede
  work without a coordinator.

`proof_prefix_root` computes a deterministic root over every key under a prefix;
cluster sync uses it to compare state between peers. See
[append logs](docs/protocol/append-log.md) and [proof bundles](docs/protocol/proofs.md).

### Vector search

Vectors are ordinary keys: `vec:<namespace>:<id>` holds raw `f32` values and
`bq:vec:<namespace>:<id>` a quantized companion. They are written through the same
durable, replicated path as other keys, with native `VINSERT` and `VBULKINSERT`
frames or `EXEC vinsert`. A namespace's metric (`cosine`, `dot`, or `l2`) is fixed
by its first insert.

- **Indexes.** Each namespace can have an HNSW graph, a binary-quantization
  prefilter, RaBitQ 1-bit codes with an unbiased distance estimate, or exact
  search. `vsearch` uses the best one the namespace has. Bulk inserts of 32 or
  more vectors are linked into the graph on several threads.
- **SIMD distance kernels** for AVX2, AVX-512, and NEON, selected at build time
  for the target CPU.
- **Filtered search.** `vsearch_filtered` applies metadata filters and
  per-field deduplication during the HNSW search, in one round trip.
- **Analysis.** `vcluster` builds a k-NN graph, stacks near-duplicates, and finds
  communities with Louvain. `vproject_2d` lays out a namespace in 2D for maps and
  scatter plots. `vsim` compares two stored vectors.
- **Cluster search.** `vsearch` queries the local node; `vsearch_cluster` fans a
  query out to peers and merges the results.

The HNSW graph is a serving index derived from the `vec:*` keys. Native vector
writes are logged and replicated with their index metadata, so WAL replay and
peers keep the graph in step. A plain `SET` of a `vec:*` key skips the index: run
`EXEC vreindex <namespace>` after loading vectors that way, or when `mem_verify`
reports drift. See [vector search](docs/VECTOR_SEARCH.md) and the
[RaBitQ notes](docs/RABITQ_IMPLEMENTATION.md).

### Agent memory

The `mem_*` procedures give AI agents a memory store in one request per operation:

- `mem_init` declares a namespace with an embedder ID and metric. Later writes
  that name a different embedder are rejected, which catches a model swap that
  keeps the same dimension.
- `mem_add` and `mem_bulk_add` store text, metadata JSON, and the embedding, with
  WORM on by default. A vector-only mode keeps document bodies outside WormDB.
- `mem_query` searches by embedding and can blend in recency, set a minimum
  score, return snippets, and filter on metadata. `mem_range` reads by timestamp.
- `mem_health` and `mem_verify` report index catch-up and drift between
  documents, vectors, and indexes. `mem_reset_index` clears the vectors so you can
  switch embedders and re-embed, keeping the document text.
- Writes publish `mem:<ns>:added` events for subscribers.

Filters use a small predicate grammar shared with `SUB`:
`meta.kind = "note" AND ts >= 1700000000000 AND meta.tag IN ("a", "b")`.
See [agent memory](docs/architecture/agent-memory.md) and the runnable
[agent memory example](examples/agent-memory).

### Pub/sub

`SUB <prefix>` subscribes to every channel that starts with the prefix, so
`SUB vec:` receives every vector insert event. An optional filter in the predicate
grammar above narrows events on the server. `PUB` sends to a channel, and
procedures such as `chat_send` and the vector and memory writers publish their own
events. A plain `SET` does not publish.

Events arrive on the subscriber's existing connection. On Linux, idle subscribers
wait on an epoll reactor instead of holding a worker thread. A subscriber whose
socket cannot take more events is evicted, one whose token expires is
disconnected, and `STATUS` reports event drops and evictions. See
[pub/sub](docs/architecture/pubsub.md).

### Authentication and limits

Authentication is on by default (`auth.require_auth`), and the TCP listener and
the gateways enforce it.

- **Signed capability tokens (SCTs).** Clients send an Ed25519-signed binary token
  with `AUTH`. A token carries an issue time, expiry, subject, ID, and a list of
  capabilities: an operation (`get`, `set`, `delete`, `subscribe`, `publish`,
  `exec`, or all) and a key pattern (exact, prefix, or wildcard). The server
  checks every command against them, and `VBULKINSERT` item by item.
- **Locked without keys.** If `auth.public_keys` is empty, protected commands stay
  locked; nothing is open by default. `SAVE` needs universal admin authority.
- **Scoped minting and revocation.** With `auth.mint_secret_key` set,
  `auth_mint_scoped` issues short-lived tokens limited to one namespace. Revoked
  token IDs are stored as durable keys.
- **Resource limits.** `max_connections`, `max_connections_per_ip`, and
  `max_commands_per_sec` apply to the TCP listener and to the gateway separately.

See [scoped auth](docs/AUTH_SCOPED.md), the [threat model](docs/THREAT_MODEL.md),
and [SECURITY.md](SECURITY.md).

### Clustering

On Linux, [MeshGuard](https://github.com/igorls/meshguard) provides SWIM gossip
discovery, failure detection, node identity, and WireGuard tunnels. There is no
central coordinator.

- **Replication.** A write commits locally first, then replicates to peers over
  persistent connections. A peer failure is logged and does not fail the client's
  write. `--replicas` sets the replication factor; `0` means all peers.
- **Joining peers** receive a full-state sync, scoped to what their org may see.
  `CLUSTER PEERS` reports each peer's sync state: healthy, behind, ahead, or
  diverged.
- **Org trust.** With `org_trust.node_cert_path` and `org_trust.grants` set, peers
  run a mutual handshake ("W3") before any data flows, each proving membership in
  a trusted org. Gossip admits only certified nodes, and the replication stream is
  encrypted with ChaCha20-Poly1305 per session, whatever route it takes. Nodes of
  your own org receive everything; other orgs receive only the key prefixes their
  grants name. `trust_grant` and `trust_revoke` record signed delegations between
  orgs.
- **Open mode.** A cluster without trust enforcement needs an explicit
  `--cluster-open`. That mode is unauthenticated and unencrypted; use it only on
  isolated test networks.

See [clustering](docs/operations/clustering.md) and
[replication trust](docs/architecture/replication-proofs.md).

### Gateways

- **WebSocket.** `--gateway-port 6390` (or `gateway.enabled`) carries WormWire
  frames over WebSocket for browsers, with the same token checks and its own
  connection and request limits.
- **Domain routes.** Text WebSocket frames carry JSON-RPC 2.0 calls to methods that
  domain packages register, and plain `GET /api/...` requests map to domain
  procedures. The engine itself ships no routes.
- **QUIC/WebTransport.** An opt-in build (`-Dquic=true`) adds a WebTransport
  listener with TLS. It needs the prebuilt `deps/msquic` and `deps/libwtf`
  submodules.

See [gateways](docs/operations/gateways.md).

### Embedding the engine

- **Zig library.** [`src/lib.zig`](src/lib.zig) is the module root. `startServer()`
  in [`src/main.zig`](src/main.zig) shows how the store, event bus, cluster, vector
  registry, server, and gateways fit together. The engine API also offers Linux
  `epoll` and `io_uring` server backends, which do not yet handle TCP `AUTH`.
- **C FFI.** `libwormdb_ffi` with [`ffi/wormdb.h`](ffi/wormdb.h) gives you an
  in-process, single-node store: open, get, set, WORM set, prefix scan, key
  metadata, append logs, and proof bundles, with WAL and snapshot persistence. A
  handle is safe to share across threads.
- **Mobile.** [Swift](ffi/swift) and [Android (JNI and Kotlin)](ffi/android)
  wrappers sit on the FFI.
- **WebAssembly.** `zig build wasm -Dtarget=wasm32-wasi` produces
  `wormdb_ffi.wasm`. It is single-threaded, needs no `SharedArrayBuffer` or
  cross-origin isolation, and with persistence off never touches a filesystem. A
  small [WASI shim](scripts/wasi-shim.mjs) is all a page needs. See
  [WebAssembly](docs/wasm.md).

See the [FFI guide](ffi/README.md).

## Platforms and builds

| Target | Standalone server | Clustering | Notes |
| --- | --- | --- | --- |
| Linux x86_64 | Yes | Yes | Links libsodium by default; `-Dcrypto-backend=std` removes it |
| Linux aarch64 | Yes | Yes | Cross-compiled with `std.crypto` |
| Windows x86_64 | Yes | No | Single node, static binary. See [Windows](docs/WINDOWS.md) |
| macOS arm64 and x86_64 | Yes | No | Single node, `std.crypto` |
| wasm32-wasi | FFI module | No | In memory, single-threaded |

CI runs the test suite on Linux and Windows. The
[release workflow](.github/workflows/release.yml) runs it on all five native
targets, then unpacks each archive and tests the server and library inside it.
Release archives use `std.crypto` on every platform.

| Build option | Effect |
| --- | --- |
| `-Doptimize=ReleaseSmall` | Production binary |
| `-Dcrypto-backend=auto\|std\|sodium` | Crypto backend (`auto` picks libsodium on Linux and `std.crypto` elsewhere) |
| `-Dquic=true` | Adds the QUIC/WebTransport gateway |
| `zig build ffi` | Builds only the FFI library |
| `zig build wasm -Dtarget=wasm32-wasi` | Builds the WebAssembly module |
| `zig build bench` | Builds the benchmarks in `bench/` |

## Configuration

WormDB reads `./wormdb.json` by default, or the file named by `--config`. CLI
flags override file values. The file has these sections: `data`, `store`,
`server`, `cluster`, `gateway`, `auth`, `org_trust`, and `segments`. Start from
[wormdb.example.json](wormdb.example.json); [config.zig](src/core/config.zig) is
the full schema.

| Flag | Default | Purpose |
| --- | --- | --- |
| `--port`, `--bind` | `6389`, `0.0.0.0` | Client listener |
| `--data` | `./data` | Directory for the WAL and snapshots |
| `--persistence` | `full` | `full`, `snapshot`, or `none` |
| `--no-sync` | off | Skip fsync on WAL writes |
| `--gateway-port` | off | Start the WebSocket gateway |
| `--no-auth`, `--no-tcp-auth` | auth on | Turn authentication off (trusted networks only) |
| `--cluster`, `--seed` | none | Join a mesh by name, through a seed's gossip address (Linux) |
| `--replicas` | `0` | Replication factor; `0` means all peers |
| `--gossip-port`, `--wg-port` | `51821`, `51830` | UDP ports for gossip and WireGuard |
| `--cluster-open` | off | Allow a cluster without org trust (tests only) |

Run `wormdb --help` for the full list, and see the [CLI reference](docs/reference/cli/index.md).

## Clients and tools

| Tool | Location | What it does |
| --- | --- | --- |
| Bun/TypeScript client | [`apps/bun`](apps/bun) | `WormDB` class with reconnect, `AUTH`, pub/sub callbacks and async iterators, vector and append-log helpers, plus the low-level `WormClient` and wire codec |
| Command-line client | `apps/bun/src/bin/client.ts` | One command per run: `GET`, `SET --worm`, `EXEC`, `SUB`, `STATUS`, and more |
| Admin UI | `apps/bun/src/bin/ui.ts` | Web dashboard for key counts, WAL size, and cluster state (`UI_PORT=8099 bun run apps/bun/src/bin/ui.ts`) |
| KV explorer | `apps/bun/src/bin/explorer.ts` | Browse and edit keys in a web page |
| Browser client | [`apps/browser`](apps/browser) | WormWire over the WebSocket gateway, with chat and benchmark demos |
| `wormdb-sst` | [`src/tools/sst_build.zig`](src/tools/sst_build.zig) | Converts a snapshot into a frozen `.wsst` segment |
| Docker | [`Dockerfile`](Dockerfile), `docker-compose.*.yml` | Packages a built binary; compose files for a demo, a cluster test, and benchmarks |

## Current boundaries

- **Network access.** Raw WormWire over TCP has no TLS. Put it behind a private
  network or a TLS tunnel, and configure token keys before you expose a listener.
- **Durability.** In `full` mode a write is acknowledged once it is queued for the
  WAL writer, not after its fsync. A crash can lose the most recent unflushed
  batch; recovery still lands every key at one consistent point. Procedure writes
  through the raw `ctx.set` and `ctx.del` helpers skip the WAL and last only until
  the next snapshot. See [persistence](docs/operations/persistence.md#sync-behavior).
- **Immutability.** WORM is an engine property. It does not stop an administrator
  from replacing data files or the binary, and procedure authors must use the
  helpers that enforce the guarantees they need.
- **Replication.** Local commits are authoritative. There are no quorum
  acknowledgements, no cross-node transactions, and no split-brain protection;
  joining peers receive full state rather than a delta.
- **Observability.** Metrics come from `STATUS` as text. There is no Prometheus
  endpoint or structured logging yet, and configuration changes need a restart.
- **Distribution.** Release archives are not code-signed. Docker images and QUIC
  builds need their own validation.

See [SECURITY.md](SECURITY.md) for deployment boundaries and private vulnerability
reporting, and [production readiness](docs/PRODUCTION_READINESS.md) for the gap list.

## Documentation

| Topic | Guides |
| --- | --- |
| Get started | [Quick start](docs/getting-started/quick-start.md), [clients](docs/getting-started/clients.md), [Windows](docs/WINDOWS.md) |
| Protocol | [WormWire framing](docs/protocol/index.md), [commands](docs/protocol/commands.md), [status fields](docs/reference/status-fields.md), [CLI](docs/reference/cli/index.md) |
| Storage | [Persistence](docs/operations/persistence.md), [WORM semantics](docs/architecture/worm-semantics.md), [WSEG format](docs/WSEG_FORMAT.md) |
| Proofs | [Append logs](docs/protocol/append-log.md), [proof bundles](docs/protocol/proofs.md), [replication trust](docs/architecture/replication-proofs.md) |
| Logic | [Procedures](docs/architecture/procedures.md), [why in-database procedures](docs/IN_DB_PROCEDURES_ADVANTAGE.md), [pub/sub](docs/architecture/pubsub.md) |
| Search and memory | [Vector search](docs/VECTOR_SEARCH.md), [RaBitQ](docs/RABITQ_IMPLEMENTATION.md), [agent memory](docs/architecture/agent-memory.md), [memory demo](docs/AGENT_MEMORY_DEMO.md) |
| Operate | [Clustering](docs/operations/clustering.md), [gateways](docs/operations/gateways.md), [server backends](docs/architecture/server-backends.md), [troubleshooting](docs/operations/troubleshooting.md) |
| Security | [Scoped auth](docs/AUTH_SCOPED.md), [threat model](docs/THREAT_MODEL.md), [SECURITY.md](SECURITY.md) |
| Embed | [FFI](ffi/README.md), [WebAssembly](docs/wasm.md), [library root](src/lib.zig), [composition root](src/main.zig) |

## Development

From the repository root:

```sh
zig build test -Dcrypto-backend=std                  # full Zig test suite
zig test src/vector/distance.zig                     # one self-contained module
bun run scripts/test-security.ts zig-out/bin/wormdb  # live security suite against a built server
bun install --frozen-lockfile && bun run docs:build  # documentation site
```

For the Bun client tests, which mock sockets and need no running server:

```sh
cd apps/bun
bun install --frozen-lockfile
bun test
```

To measure performance on your own hardware, build the suites in
[`bench/`](bench) with `zig build bench`, or run the vector microbenchmark:

```sh
zig run src/vector/bench.zig -O ReleaseFast -lc
```

Record the commit, build flags, hardware, dataset, and query settings with any
result. A microbenchmark does not establish end-to-end server throughput.

## Contributing

Bug reports, focused proposals, documentation fixes, and patches are welcome.
Read [CONTRIBUTING.md](CONTRIBUTING.md), then open a
[GitHub issue](https://github.com/igorls/wormdb/issues) or a pull request. Report
vulnerabilities through
[GitHub private reporting](https://github.com/igorls/wormdb/security/advisories/new).

## License

[MIT](LICENSE) for the first-party engine, clients, and tooling. See
[third-party notices](THIRD_PARTY_NOTICES.md) for dependency licenses.
