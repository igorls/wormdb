# Changelog

WormDB is under active development. Until 1.0, a minor version can change the
protocol, the storage format, or a public interface; this file says so when it does.

## 0.3.0

The first tagged release, and the first with ready-made programs. There is an
archive for Linux (x86_64 and ARM), Windows, and macOS (Apple silicon and Intel).

### What it does

- Keeps records that can be written once and never changed or deleted through the
  database, next to ordinary mutable keys.
- Runs more than 50 built-in procedures beside the data, and your own in Zig.
- Proves what an append-only log contains, with hash chains, Merkle proofs, and
  signed checkpoints.
- Searches vectors with HNSW, binary quantization, RaBitQ, or an exact scan.
- Pushes changes to subscribers and bridges browsers over WebSocket.
- Replicates across a Linux cluster. Windows and macOS run a single node.
- Embeds in C, Swift, Kotlin, and Zig programs through `libwormdb_ffi`.

### Start it

Unpack the archive and run `./wormdb --config local.json`, or
`.\wormdb.exe --config local.json` on Windows. `local.json` listens only on your own
machine and turns authentication off. Without a configuration file the server
listens on every network interface and refuses protected commands until you set up
[token keys](https://github.com/igorls/wormdb/blob/main/docs/AUTH_SCOPED.md).

### Requirements

- x86_64: a CPU with AVX2 (Intel since 2013, AMD since 2015).
- Linux: glibc 2.28 or newer, such as Debian 10 or RHEL 8.
- Windows 10 or macOS 13 or newer.

The programs are not code-signed. On macOS, download with `curl`, because macOS
blocks unsigned programs that a browser downloaded.

### Know before you rely on it

- All data is held in memory, with a write-ahead log and snapshots on disk.
- In the default mode a write is acknowledged before it is flushed to disk, so a
  crash can lose the last moments. What remains is always consistent.
- The TCP protocol has no TLS. Use a private network or a tunnel.
- Replication has no quorum and no split-brain protection.

See [current boundaries](https://github.com/igorls/wormdb#current-boundaries) for
the full list.
