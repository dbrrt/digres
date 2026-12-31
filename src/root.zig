//! Digres: a lightweight, PostgreSQL-compatible database server.
//!
//! All logic lives in this module; `main.zig` only connects it to the process.

pub const cli = @import("cli.zig");
pub const config = @import("config.zig");
pub const diag = @import("diag.zig");
pub const encoding = @import("encoding.zig");
pub const files = @import("files.zig");
pub const lifecycle = @import("lifecycle.zig");
pub const log = @import("log.zig");
pub const memory = @import("memory.zig");
pub const sim = @import("sim.zig");

test {
    // Makes the tests of every file above run.
    @import("std").testing.refAllDecls(@This());
}
