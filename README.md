# Digres

Digres is a lightweight, PostgreSQL-compatible database server written in Zig. It is one binary
with no third-party dependencies, and clients talk to it through the PostgreSQL v3 wire protocol.

The server keeps a database either on local disk or in S3-compatible object storage.

> **Status: 0.0.1, early development.** Do not use it for data you care about. Connections are not
> encrypted, the extended query protocol is not supported yet, and many SQL features are missing.

## Quick start

You need [Zig](https://ziglang.org/download/) 0.16.0, and `psql` or another client that uses the
simple query protocol.

```sh
zig build
zig-out/bin/digres init -D data
zig-out/bin/digres start -D data
```

The server runs in the foreground until Ctrl-C. In another terminal:

```sh
psql -h 127.0.0.1 -d postgres
```

```sql
CREATE TABLE city (name text NOT NULL, population int);
INSERT INTO city VALUES ('Paris', 2100000), ('Lyon', 520000);
SELECT name FROM city WHERE population > 1000000;
```

`postgres` is the only database. If PostgreSQL already uses port 5432, start Digres with
`-c port=5433` and pass `-p 5433` to `psql`.

## Architecture

```text
clients (psql / PostgreSQL v3 simple query protocol)
  │
  ▼
server + session (TCP / Unix sockets, access rules, SCRAM-SHA-256, cancel, timeouts)
  │
  ▼
SQL front end (lexer ─▶ parser ─▶ binder + catalog ─▶ bound plan)
  │
  ▼
executor & DML (pull-based pipeline, expression evaluator, heap, VACUUM)
  │                                        │
  │                               MVCC + lock manager
  │                       (64-bit XIDs, snapshots, deadlock detection)
  ▼                                        │
buffer pool + WAL ◀────────────────────────┘
  │  (8 KiB slotted pages, clock-sweep, WAL-before-data, checkpoints, recovery)
  │
  ▼
PageStore interface
  ├── LocalPageStore (segmented local relation files)
  └── LayeredPageStore (S3 layered storage + checksummed local disk cache)
        │
        ▼
      BlobStore interface
        ├── S3BlobStore (pure-Zig SigV4 HTTPS client, conditional writes)
        ├── DirBlobStore (local directory)
        └── MemoryBlobStore / FakeS3 (in-memory & fault simulation)
```

### Query & transaction pipeline

- **Wire protocol & sessions** (`server.zig`, `session.zig`, `protocol.zig`): Listens on TCP and
  Unix domain sockets, spawning one thread per connection. Handles PostgreSQL v3 startup,
  `pg_hba.conf`-style access rules (`access.zig`), SCRAM-SHA-256 authentication (`scram.zig`),
  query cancellation (`registry.zig`), session parameters (`session_settings.zig`), and timeouts.
- **SQL front end** (`lexer.zig`, `parser.zig`, `binder.zig`, `catalog.zig`): Tokenizes and parses
  SQL into an AST (`ast.zig`), resolves schemas, tables, columns, and PostgreSQL-compatible
  operator/type coercions (`resolve.zig`) against the bootstrapped system catalogs (`pg_class`,
  `pg_attribute`, `pg_type`, `pg_namespace`), and produces a `bound.Plan`.
- **Execution** (`executor.zig`, `changes.zig`, `eval.zig`, `vacuum.zig`): Evaluates bound plans
  through pull-based iterators (`scan`, `filter`, `project`, `values`, `join`, `aggregate`,
  `sort`, `limit`, `distinct`, `lock`) using per-query memory limits (`memory.zig`).
- **Concurrency control** (`transaction_block.zig`, `transaction.zig`, `transactions.zig`,
  `locks.zig`): Assigns 64-bit transaction IDs (no wraparound) backed by an in-memory and persisted
  commit log (`xact/`), enforces MVCC tuple visibility for `READ COMMITTED` and `REPEATABLE READ`
  snapshots, and coordinates table/row locks with wait-graph deadlock detection.

### Storage & durability

- **Buffer pool & WAL** (`buffer_pool.zig`, `page.zig`, `wal.zig`, `recovery.zig`,
  `maintenance.zig`): Manages 8 KiB CRC32C-checksummed slotted pages with pin/latch rules and
  clock-sweep eviction. Every page and catalog change is written to the CRC32C-checksummed WAL
  before dirty pages can be flushed (`WAL-before-data`). Background workers flush dirty pages and
  take checkpoints; startup replays the WAL from the last checkpoint.
- **Pluggable page storage** (`page_store.zig`): Storage above `PageStore` is backend-agnostic.
  `LocalPageStore` stores relations in segmented files on disk, while `LayeredPageStore` stores
  pages in object storage behind `BlobStore` (`blob_store.zig`).
- **S3 layered storage** (`layered/`, `s3/`):
  - Data objects in S3 are immutable. Checkpoints package dirty pages into sorted layer objects
    (`layers/<epoch>-<seq>`) with an embedded page index so individual 8 KiB pages can be fetched
    with a single HTTP range `GET`.
  - A single `manifest` object tracks live layers, relation metadata, WAL objects, commit-log
    objects, and the checkpoint LSN. It is updated exclusively via S3 conditional writes
    (`If-Match` / `If-None-Match`), and opening a database increments the manifest `epoch` to
    fence any previous writer.
  - A bounded, CRC32C-checksummed local disk cache (`layered/cache.zig`) accelerates layer index
    and page reads; corrupt or missing cache entries transparently fall back to S3.
  - Background compaction (`layered/compact.zig`) merges older layers and deletes unreferenced
    objects.
- **Deterministic simulation** (`files.zig`, `sim.zig`, `s3/fake.zig`): File I/O, clocks,
  randomness, and S3 requests sit behind injectable interfaces, enabling seeded crash and fault
  simulation (`zig build soak`).

## What works

- **Queries:** `SELECT` with `WHERE`, inner and cross joins, `GROUP BY`, `HAVING`, `DISTINCT`,
  `ORDER BY`, `LIMIT` and `OFFSET`; the aggregates `count`, `sum`, `avg`, `min` and `max`
- **Changes & maintenance:** `INSERT`, `UPDATE`, `DELETE`, `CREATE TABLE`, `DROP TABLE`, `VACUUM`
- **Transactions & locking:** `BEGIN`, `COMMIT`, `ROLLBACK`, `SAVEPOINT`, `RELEASE SAVEPOINT`,
  `ROLLBACK TO SAVEPOINT`, `READ COMMITTED` and `REPEATABLE READ` isolation, `LOCK TABLE`,
  `FOR UPDATE` / `FOR SHARE`, and deadlock detection
- **Types:** Boolean, integers, floating point, `numeric`, text types, `bytea`
- **Sessions:** `SET`, `SHOW`, `RESET`, `DISCARD`, query cancellation, timeouts, SCRAM-SHA-256 passwords
- **Storage:** checksummed 8 KiB pages, write-ahead log, checkpoints, crash recovery, and optional
  layered S3 storage with a local disk cache, background compaction, and writer fencing

Results and error codes follow PostgreSQL 17. Unsupported SQL fails with `0A000`.

## What does not work yet

- The extended query protocol (`Parse`/`Bind`/`Execute`), which many drivers use for prepared
  statements and parameters
- TLS
- Indexes, column defaults, and constraints other than `NOT NULL`
- Outer joins, subqueries, `WITH`, `UNION`, window functions, `RETURNING`, `ON CONFLICT`
- Date and time, JSON, UUID and array types
- `ALTER TABLE`, `COPY`, `EXPLAIN`

PostgreSQL data files and C extensions are not supported, by design.

## Commands

| Command | What it does |
|---|---|
| `digres init -D DIR [-c NAME=VALUE]...` | Create a data directory (and initialize S3 storage when `s3_bucket` is set) |
| `digres start -D DIR [-c NAME=VALUE]...` | Run the server until it is stopped |
| `digres stop -D DIR` | Stop the server |
| `digres status -D DIR` | Tell whether a server is running; exit code 1 if not |
| `digres password -D DIR -U USER` | Set a password, read from standard input |

## Configuration

Settings come from `-c` flags first, then from `digres.conf` in the data directory, then from the
defaults. Changes to the file take effect at the next start. Some common ones:

| Setting | Default | Meaning |
|---|---|---|
| `listen_address` | `127.0.0.1` | Address to listen on, `*` for all, empty for no TCP |
| `port` | `5432` | TCP port, also part of the Unix socket name |
| `unix_socket_directory` | `/tmp` | Directory of the Unix socket, empty for none |
| `max_connections` | `100` | Maximum number of concurrent connections |
| `shared_buffers` | `128MB` | Memory for the page cache |
| `query_memory_limit` | `256MB` | Memory one query may use |
| `fsync` | `on` | Wait for data to reach stable storage |

`SHOW ALL` lists every setting with a description.

With `fsync` on, a change is in the log on stable storage before the client gets its answer. With
`fsync` off, a crash of the machine can lose or damage data.

### S3 storage

Set `s3_bucket` to store pages, manifests, commit logs, and WAL objects in S3-compatible object
storage (requiring conditional writes). Credentials come from standard AWS environment variables
(`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `AWS_WEB_IDENTITY_TOKEN_FILE`,
`AWS_SHARED_CREDENTIALS_FILE` / `AWS_CONFIG_FILE`) or EC2/ECS instance metadata.

```sh
digres init -D data -c s3_bucket=my-bucket -c s3_endpoint=http://127.0.0.1:9000
digres start -D data
```

To start a server on a fresh, empty directory against an existing S3 database, point `start` at
the empty directory with the S3 settings; it takes over the manifest epoch (fencing any previous
writer), restores the local state from S3, and begins serving.

| Setting | Default | Meaning |
|---|---|---|
| `s3_bucket` | `""` | S3 bucket for layered page storage, or empty for local disk |
| `s3_prefix` | `""` | Prefix added to S3 keys |
| `s3_region` | `us-east-1` | AWS region for S3 requests |
| `s3_endpoint` | `""` | Custom S3 endpoint URL, or empty for AWS S3 |
| `s3_path_style` | `auto` | Use path-style S3 URLs (`auto`, `true`, `false`) |
| `commit_durability` | `remote` | Where committed transactions must be durable (`remote` or `local`) |
| `disk_cache_size` | `64MB` | Local disk cache budget for S3 layer indexes and pages |
| `wal_upload_batch_size` | `1MB` | WAL batch size before upload in `local` mode |
| `wal_upload_interval` | `200ms` | Maximum time between WAL uploads in `local` mode |
| `compaction_threshold` | `8` | Minimum number of S3 layers before compaction runs |

In **`remote`** mode (the default), every commit flushes its WAL records to S3 and updates the
manifest before acknowledging the client, so all committed data survives losing the local disk.
In **`local`** mode, commits only sync to the local WAL while a background task uploads WAL batches
to S3 on `wal_upload_batch_size` / `wal_upload_interval` and at checkpoints; a local crash recovers
from the local WAL, while total loss of the local disk can lose transactions committed since the
last WAL upload or checkpoint.

### Access

`digres.access` in the data directory decides who may connect, in the format of PostgreSQL's
`pg_hba.conf`. The first rule that fits decides. By default, **any local user can connect without
a password**. To ask for one, set it with `digres password`, change the method in the rules from
`trust` to `scram-sha-256`, and restart the server.

There is no TLS, so do not expose the port to a network you do not trust.

## Development

```sh
zig build test                  # all tests
zig build soak -Dcrashes=3000   # simulated crashes and storage faults
zig fmt --check build.zig build.zig.zon src
```

CI runs all three on Linux and macOS. A failing `soak` can be repeated with
`-Dseed=N -Dcrashes=1`, where `N` is the seed it printed.

The code is in `src/`; `src/root.zig` lists the modules, and each file starts with a description
of its purpose. The scripts in `tools/` generate the built-in catalog and the expected test
results from a real PostgreSQL 17 server. They are only needed to update those files.

The project's principles are in
[`.specify/memory/constitution.md`](.specify/memory/constitution.md). The main ones: pure Zig,
durability before speed, and tests first.
