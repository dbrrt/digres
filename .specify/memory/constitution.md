# Digres Constitution

Digres is a lightweight, PostgreSQL-compatible database server written in Zig, with local disk
and S3-compatible object storage as interchangeable storage backends.

## Core Principles

### I. Pure Zig

All shipped code MUST be Zig. No C sources, no C library bindings, and no third-party packages
without an amendment to this constitution. Where the standard library has a gap, Digres implements
it. External tools (`psql`, client drivers, MinIO, PostgreSQL itself) MAY be used in tests only.

### II. Compatible at the Protocol and SQL Level

Clients MUST be able to use Digres through the PostgreSQL v3 wire protocol without changes.
Supported SQL MUST match PostgreSQL in results, types, and SQLSTATE codes. Unsupported SQL MUST
fail with `0A000` (feature_not_supported) and never be silently ignored. Compatibility with
PostgreSQL data files, WAL format, and C extensions is a non-goal.

### III. Storage Behind an Interface

The executor, indexes, and transaction code MUST NOT know which backend is in use. Every backend
MUST pass the same conformance suite. Data objects in object storage are immutable; only the
manifest is replaced, and only by conditional write.

### IV. Durability Before Speed (NON-NEGOTIABLE)

An acknowledged commit MUST survive every failure its configured durability mode covers. Each
mode MUST document what can be lost. Any change to WAL, checkpoint, recovery, or manifest code
MUST ship with a crash or fault-injection test.

### V. Test-First and Deterministic

Tests are written before the implementation and MUST fail first. I/O, time, and randomness MUST
be injectable, so that failures can be replayed from a seed.

### VI. Lightweight

Digres ships as one binary that runs with default settings. Each wave takes the simplest design
that meets its acceptance check. Added complexity MUST be justified in the wave's plan.

## Technical Constraints

- Zig 0.16.0 is the pinned toolchain. Upgrading it is a change of its own.
- Pages are 8 KiB. Transaction ids are 64-bit, so there is no wraparound.
- Every persistent structure carries a format version and a CRC32C checksum.
- Secrets, including S3 credentials, MUST NOT appear in logs, errors, or catalogs.

## Development Workflow

- One wave is one Spec Kit feature with the same number: wave 042 is `specs/042-<slug>/`.
- `specs/` is local and ignored by git. Decisions that contributors need MUST be recorded in
  versioned documentation or in code comments.
- A wave is done when its acceptance check, `zig build test`, and `zig fmt --check` all pass.

## Governance

This constitution takes precedence over specs and plans. Amendments are made by a commit that
changes this file and explains why. Versioning is semantic: MAJOR for removed or redefined
principles, MINOR for new principles or sections, PATCH for clarifications. Every plan MUST
include a check against these principles.

**Version**: 1.0.0 | **Ratified**: 2026-12-31 | **Last Amended**: 2026-12-31
