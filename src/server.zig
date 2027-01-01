//! Listens for clients and gives each one a session in its own thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const Config = @import("config.zig").Config;
const Database = @import("database.zig").Database;
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;
const Logger = @import("log.zig").Logger;
const Registry = @import("registry.zig").Registry;
const Rules = @import("access.zig").Rules;
const session = @import("session.zig");

/// What all sessions share. Must not move between `start` and `stop`.
pub const Server = struct {
    io: Io,
    gpa: Allocator,
    config: *const Config,
    logger: *Logger,
    /// The data directory.
    dir: Io.Dir,
    database: *Database,
    rules: Rules,
    /// Makes logins of unknown users look like those of known ones.
    login_secret: [32]u8,
    registry: Registry,
    arena: std.heap.ArenaAllocator,
    listeners: std.ArrayList(Listener) = .empty,
    accepting: Io.Group = .init,
    sessions: Io.Group = .init,

    const Listener = struct {
        server: net.Server,
        /// Null for TCP.
        path: ?[]const u8,
    };

    pub const Options = struct {
        io: Io,
        gpa: Allocator,
        config: *const Config,
        logger: *Logger,
        dir: Io.Dir,
        /// Must stay open until after `stop`.
        database: *Database,
        /// Text of the access rules.
        access_rules: []const u8,
    };

    /// Opens the sockets and begins to accept clients.
    pub fn start(s: *Server, diag: *Diagnostics, options: Options) SqlError!void {
        s.* = .{
            .io = options.io,
            .gpa = options.gpa,
            .config = options.config,
            .logger = options.logger,
            .dir = options.dir,
            .database = options.database,
            .rules = undefined,
            .login_secret = undefined,
            .registry = .{
                .io = options.io,
                .gpa = options.gpa,
                .max_sessions = @intCast(options.config.getInteger("max_connections")),
            },
            .arena = .init(options.gpa),
        };
        errdefer s.deinit();
        s.io.random(&s.login_secret);
        const arena = s.arena.allocator();
        s.rules = try .parse(diag, arena, arena.dupe(u8, options.access_rules) catch return diag.outOfMemory());

        const port = s.config.getInteger("port");
        const address = s.config.getString("listen_address");
        if (address.len > 0) try s.listenTcp(diag, address, @intCast(port));
        const directory = s.config.getString("unix_socket_directory");
        if (directory.len > 0) {
            const path = std.fmt.allocPrint(arena, "{s}/.s.PGSQL.{d}", .{ directory, port }) catch return diag.outOfMemory();
            try s.listenUnix(diag, path);
        }
        if (s.listeners.items.len == 0) return diag.fail(.config_file_error, "there is no address to listen on", .{});

        errdefer s.accepting.cancel(s.io);
        for (s.listeners.items) |*listener| {
            s.accepting.concurrent(s.io, acceptClients, .{ s, listener }) catch |err|
                return diag.fail(.io_error, "could not start a thread: {t}", .{err});
        }
    }

    /// Ends all sessions and closes the sockets. Running statements get `shutdown_timeout` to finish.
    pub fn stop(s: *Server) void {
        s.accepting.cancel(s.io);
        s.registry.shutDown(.fromMilliseconds(s.config.getInteger("shutdown_timeout")));
        s.sessions.await(s.io) catch {};
        s.deinit();
    }

    fn deinit(s: *Server) void {
        for (s.listeners.items) |*listener| {
            listener.server.deinit(s.io);
            if (listener.path) |path| Io.Dir.cwd().deleteFile(s.io, path) catch {};
        }
        s.registry.deinit();
        s.arena.deinit();
        s.* = undefined;
    }

    fn addListener(s: *Server, diag: *Diagnostics, listener: Listener) SqlError!void {
        s.listeners.append(s.arena.allocator(), listener) catch {
            var server = listener.server;
            server.deinit(s.io);
            return diag.outOfMemory();
        };
    }

    fn listenTcp(s: *Server, diag: *Diagnostics, text: []const u8, port: u16) SqlError!void {
        // An IPv6 socket for all addresses takes IPv4 clients too.
        const addresses: []const []const u8 = if (std.mem.eql(u8, text, "*")) &.{ "::", "0.0.0.0" } else &.{text};
        for (addresses, 1..) |address_text, i| {
            const address = net.IpAddress.parse(address_text, port) catch
                return diag.fail(.config_file_error, "invalid value for parameter \"listen_address\": \"{s}\"", .{text});
            const server = s.listenAt(&address) catch |err| {
                if (err == error.AddressFamilyUnsupported and i < addresses.len) continue;
                return diag.fail(.io_error, "could not listen on \"{s}\", port {d}: {t}", .{ text, port, err });
            };
            return s.addListener(diag, .{ .server = server, .path = null });
        }
    }

    fn listenAt(s: *Server, address: *const net.IpAddress) !net.Server {
        return address.listen(s.io, .{}) catch |err| {
            if (err != error.AddressInUse) return err;
            // Old connections can keep the address busy for a while. Reusing it is right only then:
            // the system would also let two servers share it.
            const other = address.connect(s.io, .{ .mode = .stream }) catch return address.listen(s.io, .{ .reuse_address = true });
            other.close(s.io);
            return err;
        };
    }

    fn listenUnix(s: *Server, diag: *Diagnostics, path: []const u8) SqlError!void {
        const address = net.UnixAddress.init(path) catch
            return diag.fail(.config_file_error, "the path of the Unix socket is too long: \"{s}\"", .{path});
        if (address.connect(s.io)) |other| {
            other.close(s.io);
            return diag.fail(.io_error, "another server is using \"{s}\"", .{path});
        } else |_| {}
        // Left behind by a server that did not stop properly.
        if (Io.Dir.cwd().statFile(s.io, path, .{ .follow_symlinks = false })) |stat| {
            if (stat.kind == .unix_domain_socket) Io.Dir.cwd().deleteFile(s.io, path) catch {};
        } else |_| {}
        const server = address.listen(s.io, .{}) catch |err|
            return diag.fail(.io_error, "could not listen on \"{s}\": {t}", .{ path, err });
        try s.addListener(diag, .{ .server = server, .path = path });
    }

    fn acceptClients(s: *Server, listener: *Listener) Io.Cancelable!void {
        while (true) {
            const stream = listener.server.accept(s.io) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                // Out of file descriptors, for instance: wait until some are free.
                s.logger.log(.warning, "could not accept a client", .{ .cause = err });
                try s.io.sleep(.fromMilliseconds(100), .awake);
                continue;
            };
            var address: ?net.IpAddress = null;
            if (listener.path == null) {
                address = withoutMapping(stream.socket.address);
                const on = std.mem.toBytes(@as(c_int, 1));
                posix.setsockopt(stream.socket.handle, posix.IPPROTO.TCP, posix.TCP.NODELAY, &on) catch {};
            }
            s.sessions.concurrent(s.io, session.serve, .{ s, stream, address }) catch |err| {
                s.logger.log(.warning, "could not start a session", .{ .cause = err });
                stream.close(s.io);
            };
        }
    }
};

/// An IPv4 client of an IPv6 socket has an address of the form `::ffff:127.0.0.1`.
fn withoutMapping(address: net.IpAddress) net.IpAddress {
    const mapped = [_]u8{0} ** 10 ++ [_]u8{0xff} ** 2;
    if (address != .ip6 or !std.mem.startsWith(u8, &address.ip6.bytes, &mapped)) return address;
    return .{ .ip4 = .{ .bytes = address.ip6.bytes[12..16].*, .port = address.ip6.port } };
}

test "mapped addresses become IPv4 addresses" {
    const mapped: net.IpAddress = try .parse("::ffff:10.1.2.3", 5);
    try std.testing.expectEqual(net.IpAddress{ .ip4 = .{ .bytes = .{ 10, 1, 2, 3 }, .port = 5 } }, withoutMapping(mapped));
    const other: net.IpAddress = try .parse("::1", 5);
    try std.testing.expectEqual(other, withoutMapping(other));
}
