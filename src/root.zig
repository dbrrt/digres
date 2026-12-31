//! Digres: a lightweight, PostgreSQL-compatible database server.
//!
//! All logic lives in this module; `main.zig` only connects it to the process.

pub const cli = @import("cli.zig");

test {
    // Referencing a file here makes its tests run.
    _ = cli;
}
