<h1 align="center">Digres</h1>

<p align="center">
<b>PostgreSQL-compatible database server for local disk and S3, in Zig.</b>
</p>

<p align="center">
  <a href="https://ziglang.org/download/"><img alt="Zig 0.16.0" src="https://img.shields.io/badge/zig-0.16.0-f7a41d.svg" /></a>
  <a href="https://github.com/dbrrt/digres/actions/workflows/ci.yml"><img alt="tests" src="https://img.shields.io/github/actions/workflow/status/dbrrt/digres/ci.yml?branch=main&label=tests" /></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#features">Features</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#usage">Usage</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="#security">Security</a>
</p>

```sql
CREATE TABLE city (name text NOT NULL, population int);
INSERT INTO city VALUES ('Paris', 2100000), ('Lyon', 520000);
SELECT name FROM city WHERE population > 1000000;
```

## Install

Zig 0.16.0 is required to build from source.

```bash
git clone https://github.com/dbrrt/digres.git
cd digres
zig build -Doptimize=ReleaseSafe
```

The binary is `zig-out/bin/digres`.

## Features

- PostgreSQL v3 simple query protocol (`psql`), matching PostgreSQL 17 results and SQLSTATE codes.
- Tables, joins, aggregates, ordering, `READ COMMITTED` and `REPEATABLE READ` transactions, savepoints, locks, and `VACUUM`.
- Crash recovery over a checksummed write-ahead log and 8 KiB pages.
- Local disk or S3-compatible object storage with writer fencing, disk cache, compaction, branches, and point-in-time recovery.
- Unsupported SQL returns `0A000`; indexes, TLS, and the extended query protocol are not implemented yet.

## Quick start

`postgres` is the only database; pass `-c port=5433` (and `-p 5433` to `psql`) when port 5432 is already in use.

Create a data directory

```bash
digres init -D data
```

Start the server

```bash
digres start -D data
```

Connect with `psql` in another terminal

```bash
psql -h 127.0.0.1 -d postgres
```

## Usage

- `digres init -D data -c s3_bucket=my-bucket -c s3_endpoint=http://127.0.0.1:9000` initializes an S3-backed database using `AWS_*` environment variables, shared credentials files, or instance metadata.
- `digres start -D empty_dir -c s3_bucket=my-bucket` recovers an existing S3 database onto a fresh machine and fences any previous writer.

| Name | What it does |
| --- | --- |
| `digres init -D DIR [-c NAME=VALUE]...` | Create a data directory (and initialize S3 when `s3_bucket` is set) |
| `digres start -D DIR [-c NAME=VALUE]...` | Run the server until it is stopped |
| `digres stop -D DIR` | Stop the server running on `DIR` |
| `digres status -D DIR` | Exit 0 if a server is running on `DIR`, 1 otherwise |
| `digres password -D DIR -U USER` | Set a SCRAM-SHA-256 password read from standard input |

Settings come from `-c` flags first, then `digres.conf` in the data directory, then defaults (`SHOW ALL` lists every setting).

| Name | What it does |
| --- | --- |
| `listen_address` | TCP listen address (`127.0.0.1` by default, `*` for all, empty for no TCP) |
| `port` | TCP port and Unix socket suffix (`5432` by default) |
| `shared_buffers` | Page cache memory (`128MB` by default) |
| `fsync` | Flush WAL and data to stable storage (`on` by default) |
| `s3_bucket` | S3 bucket for layered storage (empty by default, using local disk) |
| `s3_endpoint` | Custom S3 endpoint URL (empty by default, using AWS S3 in `s3_region`) |
| `commit_durability` | `remote` (default; WAL in S3 before commit) or `local` (batched S3 upload) |
| `disk_cache_size` | Local disk cache budget for S3 layers (`64MB` by default) |

## Build from source

A checkout uses the install commands, then these tasks.

| Task | Description |
| --- | --- |
| `zig build test` | Run the test suite |
| `zig build soak -Dcrashes=3000` | Simulate crashes and S3 faults (`-Dseed=N -Dcrashes=1` replays a seed) |
| `zig build run -- start -D data` | Run `digres` from the build |
| `zig fmt --check build.zig build.zig.zon src` | Check formatting |

## Security

Connections are not encrypted and `digres.access` allows local `trust` logins by default: keep the port off untrusted networks, set a password with `digres password`, and change `digres.access` rules to `scram-sha-256`.
