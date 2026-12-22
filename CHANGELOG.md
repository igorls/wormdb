# Changelog

WormDB is under active development. Until 1.0, a minor version can change the protocol, the storage format, or a public interface. This file says so when it does.

## 0.3.0

WormDB is a database for records that must not change. Mark a key write-once and the database refuses every later write or delete. Around that it has tamper-evident logs, vector search, agent memory, live events, and your own procedures, all in one small program.

This is the first tagged release, and the first you can download instead of building.

### Try it

Unpack the archive for your system and start the server. On Linux:

```sh
curl -LO https://github.com/igorls/wormdb/releases/download/v0.3.0/wormdb-linux-x86_64.tar.gz
tar -xzf wormdb-linux-x86_64.tar.gz
cd wormdb-linux-x86_64
./wormdb --config local.json
```

On Windows, in PowerShell:

```powershell
curl.exe -LO https://github.com/igorls/wormdb/releases/download/v0.3.0/wormdb-windows-x86_64.zip
tar -xf wormdb-windows-x86_64.zip
cd wormdb-windows-x86_64
.\wormdb.exe --config local.json
```

On a Mac, use the Linux commands with the macOS archive from the table below.

The example client needs [Bun](https://bun.sh) and a clone of the repository. Below, `client` stands for `bun run apps/bun/src/bin/client.ts`.

```console
$ client SET invoice:1041 paid --worm
OK
$ client SET invoice:1041 unpaid
ERR: WORM violation: key is immutable
$ client DEL invoice:1041
ERR: WORM violation: key is immutable
```

### Highlights

**Write-once records.** One flag makes a key permanent. It survives restarts and travels with the key to other nodes. Ordinary keys work next to it.

**Logs you can check.** Each entry carries the hash of the one before it, so a missing or altered entry shows. You can prove that a single entry is in the log, sign a checkpoint, and hand someone a proof they can verify offline.

```console
$ client EXEC append_log_verify payments
{"count":2,"last_seq":2,"head_hash":"cdd452f333233e7e1989e7da3bac3a38fafe724260b6baf7f4383080355fcb02"}
```

**One winner per job.** Workers claim a job through a log, with no separate lock service. The second one is told who has it:

```console
$ client EXEC append_log_claim jobs resize-images worker-b lease_ms=60000
{"granted":false,"task":"resize-images","state":"claimed","winner":"worker-a", ...}
```

**Vector search beside your data.** Search with an HNSW graph, compressed vectors, or an exact scan, filtered by metadata, using cosine, dot product, or L2 distance.

**Memory for AI agents.** Store text, metadata, and embeddings together, then search by meaning and recency. WormDB rejects embeddings from a different model than the one you declared.

**More than 50 built-in procedures.** They run inside the server, next to the data. Add your own in Zig.

**Live events.** Subscribe to a prefix, and everything published under it arrives on the same connection. Browsers connect over WebSocket.

**Embed it.** Every archive includes a C library and its header. The source adds wrappers for Swift and Android, and a WebAssembly build for the browser.

**Clusters on Linux.** Nodes find each other, encrypt replication, and share only what their organization may see.

### Downloads

| System | Archive | Needs |
| --- | --- | --- |
| Linux, x86_64 | [wormdb-linux-x86_64.tar.gz](https://github.com/igorls/wormdb/releases/download/v0.3.0/wormdb-linux-x86_64.tar.gz) | glibc 2.28 or newer, a CPU with AVX2 |
| Linux, ARM | [wormdb-linux-aarch64.tar.gz](https://github.com/igorls/wormdb/releases/download/v0.3.0/wormdb-linux-aarch64.tar.gz) | glibc 2.28 or newer |
| Windows | [wormdb-windows-x86_64.zip](https://github.com/igorls/wormdb/releases/download/v0.3.0/wormdb-windows-x86_64.zip) | Windows 10 or newer, a CPU with AVX2 |
| macOS, Apple silicon | [wormdb-macos-aarch64.tar.gz](https://github.com/igorls/wormdb/releases/download/v0.3.0/wormdb-macos-aarch64.tar.gz) | macOS 13 or newer |
| macOS, Intel | [wormdb-macos-x86_64.tar.gz](https://github.com/igorls/wormdb/releases/download/v0.3.0/wormdb-macos-x86_64.tar.gz) | macOS 13 or newer |

Intel processors have AVX2 since 2013, and AMD processors since 2015. For older ones, and for Alpine, [build from source](https://github.com/igorls/wormdb#build-from-source).

Each archive holds the server, the `wormdb-sst` tool for read-only data files, the C library, and the licenses. `SHA256SUMS` lists the checksums.

The programs are not code-signed. On macOS, download with `curl`: macOS blocks unsigned programs that came through a browser.

### Know before you rely on it

- **`local.json` is for trying it out.** It listens only on your machine and turns authentication off. Without it, the server listens on every network interface and refuses protected commands until you [set up keys](https://github.com/igorls/wormdb/blob/main/docs/AUTH_SCOPED.md).
- **Live data is held in memory,** with a log and snapshots on disk. It has to fit.
- **A crash can lose the last moments.** By default a write is confirmed just before it reaches the disk. What remains is always consistent.
- **The TCP protocol is not encrypted.** Use a private network or a tunnel.
- **Clusters have no quorum.** If the network splits, both sides keep accepting writes.
- **Write-once is a promise of the database, not of the disk.** Someone who can replace its files can replace its history. A signed checkpoint kept elsewhere reveals that. Procedures you add yourself must use the helpers that respect write-once keys.

[Quick start](https://github.com/igorls/wormdb#quick-start) · [Documentation](https://github.com/igorls/wormdb#documentation) · [All current limits](https://github.com/igorls/wormdb#current-boundaries) · [Report a problem](https://github.com/igorls/wormdb/issues)
