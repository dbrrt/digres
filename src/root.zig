//! Digres: a lightweight, PostgreSQL-compatible database server.
//!
//! All logic lives in this module; `main.zig` only connects it to the process.

pub const access = @import("access.zig");
pub const aggregates = @import("aggregates.zig");
pub const ast = @import("ast.zig");
pub const bind_query = @import("bind_query.zig");
pub const bind_statement = @import("bind_statement.zig");
pub const binder = @import("binder.zig");
pub const binder_test = @import("binder_test.zig");
pub const blob_store = @import("blob_store.zig");
pub const bound = @import("bound.zig");
pub const buffer_pool = @import("buffer_pool.zig");
pub const builtins = @import("builtins.zig");
pub const catalog = @import("catalog.zig");
pub const catalog_rows = @import("catalog_rows.zig");
pub const changes = @import("changes.zig");
pub const cli = @import("cli.zig");
pub const config = @import("config.zig");
pub const connection = @import("connection.zig");
pub const control = @import("control.zig");
pub const crash_test = @import("crash_test.zig");
pub const credentials = @import("credentials.zig");
pub const database = @import("database.zig");
pub const deparser = @import("deparser.zig");
pub const diag = @import("diag.zig");
pub const encoding = @import("encoding.zig");
pub const eval = @import("eval.zig");
pub const executor = @import("executor.zig");
pub const executor_test = @import("executor_test.zig");
pub const files = @import("files.zig");
pub const free_space = @import("free_space.zig");
pub const heap = @import("heap.zig");
pub const interrupt = @import("interrupt.zig");
pub const isolation_test = @import("isolation_test.zig");
pub const keywords = @import("keywords.zig");
pub const lexer = @import("lexer.zig");
pub const lifecycle = @import("lifecycle.zig");
pub const locks = @import("locks.zig");
pub const log = @import("log.zig");
pub const maintenance = @import("maintenance.zig");
pub const memory = @import("memory.zig");
pub const page = @import("page.zig");
pub const page_log = @import("page_log.zig");
pub const page_store = @import("page_store.zig");
pub const parse_ddl = @import("parse_ddl.zig");
pub const parse_dml = @import("parse_dml.zig");
pub const parse_expr = @import("parse_expr.zig");
pub const parse_query = @import("parse_query.zig");
pub const parse_utility = @import("parse_utility.zig");
pub const parser = @import("parser.zig");
pub const parser_test = @import("parser_test.zig");
pub const precise_math = @import("precise_math.zig");
pub const protocol = @import("protocol.zig");
pub const recovery = @import("recovery.zig");
pub const registry = @import("registry.zig");
pub const resolve = @import("resolve.zig");
pub const row_conflicts = @import("row_conflicts.zig");
pub const rows = @import("rows.zig");
pub const scram = @import("scram.zig");
pub const server = @import("server.zig");
pub const server_test = @import("server_test.zig");
pub const session = @import("session.zig");
pub const session_settings = @import("session_settings.zig");
pub const setting_checks = @import("setting_checks.zig");
pub const sim = @import("sim.zig");
pub const statement = @import("statement.zig");
pub const transaction_block = @import("transaction_block.zig");
pub const transaction = @import("transaction.zig");
pub const transactions = @import("transactions.zig");
pub const tuple = @import("tuple.zig");
pub const type_names = @import("type_names.zig");
pub const type_registry = @import("type_registry.zig");
pub const type_registry_test = @import("type_registry_test.zig");
pub const vacuum = @import("vacuum.zig");
pub const value = @import("value.zig");
pub const wal = @import("wal.zig");

test {
    // Makes the tests of every file above run.
    @import("std").testing.refAllDecls(@This());
}
