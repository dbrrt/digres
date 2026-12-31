//! Digres: a lightweight, PostgreSQL-compatible database server.
//!
//! All logic lives in this module; `main.zig` only connects it to the process.

pub const cli = @import("cli.zig");
pub const config = @import("config.zig");
pub const diag = @import("diag.zig");
pub const log = @import("log.zig");
pub const memory = @import("memory.zig");

test {
    // Referencing a file here makes its tests run.
    _ = cli;
    _ = config;
    _ = diag;
    _ = log;
    _ = memory;
}
