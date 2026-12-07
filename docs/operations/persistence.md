# Persistence Modes

WormDB offers three persistence modes via the `--persistence` flag. The right choice depends on your tolerance for data loss versus your write throughput requirements.

## Overview

| Mode       | What It Does                         | Data Survives Crash?           | Per-Write Disk IO? |
| ---------- | ------------------------------------ | ------------------------------ | ------------------ |
| `full`     | WAL append on every write + snapshot | ✅ Up to the last flushed WAL batch | Yes (group commit) |
| `snapshot` | Snapshot on shutdown/SAVE only       | ⚠️ Last snapshot only          | No                 |
| `none`     | Pure in-memory                       | ❌ No                          | No                 |

```mermaid
flowchart TB
	start["Server Start"] --> mode{"--persistence ?"}
	mode -->|full| fullLoad["Load snapshot<br/>+ replay WAL"]
	mode -->|snapshot| snapLoad["Load snapshot only"]
	mode -->|none| memOnly["No disk load"]

	fullLoad --> run["Serve Requests"]
	snapLoad --> run
	memOnly --> run

	run --> write{"Write Command"}
	write -->|full| walAppend["Queue WAL record<br/>(CRC32, group commit)"]
	write -->|snapshot / none| memUpdate["Update memory only"]

	walAppend --> memUpdate2["Update memory"]
	memUpdate --> done["Continue"]
	memUpdate2 --> done
```

## Full Mode

```bash
./zig-out/bin/wormdb --persistence full --port 6389 --data ./data
```

Every `SET` and `DEL` is handed to the Write-Ahead Log before the response is sent. On startup, the server loads any existing snapshot and then replays the WAL to recover writes made after the last snapshot.

This is the **strongest durability mode** and the default. With the default synchronous writes, the response is sent once the record is **queued** for the WAL writer, not after it reaches disk. The writer drains continuously and fsyncs each batch, so the window is short, but a crash or power loss can drop the most recent batch, including writes the client already saw acknowledged. Recovery never applies part of a batch: every key comes back as of the same moment. See [Sync Behavior](#sync-behavior).

::: tip
Use `SAVE` periodically or before maintenance to write a fresh snapshot. This allows WAL truncation and speeds up the next startup — fewer records to replay.
:::

### Sync Behavior

By default, WAL writes are synchronous (`sync_writes=true`). The request path only copies the encoded record into one of 32 in-memory lanes and returns. A background writer gathers everything queued across the lanes into one batch, writes it, and calls fsync once for the whole batch (group commit). Under load a batch holds many writes, which is what keeps per-write latency low; the cost is that an acknowledged write is durable only once its batch's fsync completes.

The `--no-sync` flag turns fsync off:

```bash
./zig-out/bin/wormdb --persistence full --no-sync --port 6389 --data ./data
```

Without sync, each record is written to the WAL file inline, before the response, but never flushed. The operating system buffers it, so the record survives a process crash but a power loss or kernel crash can lose the last records the OS had not written yet.

| Setting | Response sent after | Process crash | Power loss |
| --- | --- | --- | --- |
| `sync_writes=true` (default) | Record queued for the WAL writer | Can lose the unflushed batch | Can lose the unflushed batch |
| `--no-sync` | Record written to the file, no fsync | Keeps written records | Can lose what the OS had buffered |

Single-threaded builds (wasm32) have no background writer: with `sync_writes` each record is written and fsynced inline before the response.

## Snapshot Mode

```bash
./zig-out/bin/wormdb --persistence snapshot --port 6389 --data ./data
```

No WAL is maintained. Writes go directly to memory. On shutdown (or when you run `SAVE`), the entire key-value state is serialized to a snapshot file.

**When to use this**: workloads with high write throughput where losing data between snapshots is acceptable. For example, a caching layer or an aggregation buffer that can be rebuilt.

::: warning
If the process crashes without a clean shutdown, all writes since the last `SAVE` are lost. Use this mode only when you have a recovery strategy (e.g., the data can be recomputed from an external source).
:::

## Memory Mode

```bash
./zig-out/bin/wormdb --persistence none --port 6389
```

No disk IO at all. No snapshot, no WAL. Data exists only in process memory and is lost completely on exit.

**When to use this**: tests, experiments, ephemeral caches, and development. The `--data` flag is not required in this mode.

## WAL Implementation Details

- Records are protected with CRC32 checksums to detect corruption during replay.
- With synchronous writes, a background writer group-commits: each pass over its queues is written as one batch between a begin marker and a commit marker, followed by a single flush. Replay applies a batch only if its commit marker is on disk, so recovery never holds part of a batch. After a crash you get every write up to one point in time, across all keys, and none after it. A batch left incomplete by the crash is removed from the log at startup.
- WAL files that contain batch markers cannot be read by builds from before they were introduced. WAL files written by those earlier builds are still read as before.
- WAL truncation happens only in `full` mode, after a successful snapshot write.
- The `wal_size` field in `STATUS` output tracks the current WAL file size in bytes — use this for monitoring growth.
- Snapshot v2 persists HNSW graphs, tombstones, timestamps, and RaBitQ parameters in an `WDBHNSW2` trailer after the KV snapshot.
- WAL replay restores durable vector keys after the latest snapshot. Vector APIs also append `vinsert`/`vdelete` metadata records so replay can apply post-snapshot mutations back into HNSW with the original namespace, metric, timestamp, and flags. Configured vector and memory namespaces still have a KV rebuild fallback from recovered `vec:*` keys. Run `EXEC vreindex <namespace>` after raw `SET` ingest, old data without vector metadata, or suspected index corruption.

```bash
bun run apps/bun/src/bin/client.ts STATUS
```

```
keys=1042
wal_size=65536
cluster_enabled=0
```

If `wal_size` grows continuously, consider scheduling periodic `SAVE` commands to trigger snapshot + truncation.

## Procedure Durability

Stored procedures have both unsafe and durable Ctx helpers. `ctx.set()` and `ctx.del()` mutate in-memory state directly and are durable only after the next snapshot. Procedures that must behave like normal client writes should use `ctx.setDurable()`, `ctx.setDurableWorm()`, or `ctx.deleteDurable()`, which go through the WAL and cluster replication path.
