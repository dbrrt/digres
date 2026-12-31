//! Rules that decide who may connect and how they prove who they are.
//!
//! The file has the form of PostgreSQL's `pg_hba.conf`. The first rule that fits decides.

const std = @import("std");
const Allocator = std.mem.Allocator;
const IpAddress = std.Io.net.IpAddress;
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;

pub const default_file =
    \\# Who may connect. The first rule that fits decides; without one, access is refused.
    \\# TYPE  DATABASE  USER  ADDRESS       METHOD (trust, reject, scram-sha-256)
    \\local   all       all                 trust
    \\host    all       all   127.0.0.1/32  trust
    \\host    all       all   ::1/128       trust
    \\
;

pub const Method = enum { trust, reject, @"scram-sha-256" };

const Transport = enum { local, host, hostssl, hostnossl };

const Network = struct {
    bytes: [16]u8,
    is_ip6: bool,
    prefix_len: u8,

    fn contains(network: Network, address: IpAddress) bool {
        const bytes: []const u8 = switch (address) {
            .ip4 => |*ip4| &ip4.bytes,
            .ip6 => |*ip6| &ip6.bytes,
        };
        if (network.is_ip6 != (address == .ip6)) return false;
        const whole = network.prefix_len / 8;
        if (!std.mem.eql(u8, network.bytes[0..whole], bytes[0..whole])) return false;
        const rest: u3 = @intCast(network.prefix_len % 8);
        if (rest == 0) return true;
        const mask = ~(@as(u8, 0xff) >> rest);
        return network.bytes[whole] & mask == bytes[whole] & mask;
    }

    fn parse(text: []const u8) ?Network {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return null;
        const address = IpAddress.parse(text[0..slash], 0) catch return null;
        const prefix_len = std.fmt.parseInt(u8, text[slash + 1 ..], 10) catch return null;
        var network: Network = .{ .bytes = @splat(0), .is_ip6 = address == .ip6, .prefix_len = prefix_len };
        switch (address) {
            .ip4 => |ip4| network.bytes[0..4].* = ip4.bytes,
            .ip6 => |ip6| network.bytes = ip6.bytes,
        }
        if (prefix_len > @as(u8, if (network.is_ip6) 128 else 32)) return null;
        return network;
    }
};

pub const Client = struct {
    /// Null for a Unix socket.
    address: ?IpAddress,
    is_encrypted: bool = false,
    database: []const u8,
    user: []const u8,
};

const Rule = struct {
    transport: Transport,
    /// Comma-separated names, or `all`.
    databases: []const u8,
    users: []const u8,
    /// Null for any address.
    network: ?Network,
    method: Method,

    fn fits(rule: Rule, client: Client) bool {
        const address = client.address orelse {
            return rule.transport == .local and rule.namesFit(client);
        };
        const transport_fits = switch (rule.transport) {
            .local => false,
            .host => true,
            .hostssl => client.is_encrypted,
            .hostnossl => !client.is_encrypted,
        };
        if (!transport_fits) return false;
        if (rule.network) |network| if (!network.contains(address)) return false;
        return rule.namesFit(client);
    }

    fn namesFit(rule: Rule, client: Client) bool {
        return listFits(rule.databases, client.database, client.user) and listFits(rule.users, client.user, null);
    }
};

fn listFits(list: []const u8, name: []const u8, same_user: ?[]const u8) bool {
    var names = std.mem.splitScalar(u8, list, ',');
    while (names.next()) |entry| {
        if (std.mem.eql(u8, entry, "all")) return true;
        if (same_user) |user| {
            if (std.mem.eql(u8, entry, "sameuser") and std.mem.eql(u8, name, user)) return true;
        }
        if (std.mem.eql(u8, std.mem.trim(u8, entry, "\""), name)) return true;
    }
    return false;
}

pub const Rules = struct {
    list: []const Rule,

    /// The rules point into `text`.
    pub fn parse(diag: *Diagnostics, arena: Allocator, text: []const u8) SqlError!Rules {
        var list: std.ArrayList(Rule) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var number: usize = 0;
        while (lines.next()) |raw| {
            number += 1;
            const line = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
            const rule = parseLine(diag, line) catch |err| {
                diag.setDetail("Line {d} of the access rules.", .{number});
                return err;
            } orelse continue;
            list.append(arena, rule) catch return diag.outOfMemory();
        }
        return .{ .list = list.items };
    }

    /// Null if no rule fits.
    pub fn methodFor(rules: Rules, client: Client) ?Method {
        for (rules.list) |rule| if (rule.fits(client)) return rule.method;
        return null;
    }
};

fn parseLine(diag: *Diagnostics, line: []const u8) SqlError!?Rule {
    var words = std.mem.tokenizeAny(u8, line, " \t\r");
    const transport_text = words.next() orelse return null;
    const transport = std.meta.stringToEnum(Transport, transport_text) orelse
        return diag.fail(.config_file_error, "invalid connection type \"{s}\"", .{transport_text});
    var rule: Rule = .{ .transport = transport, .databases = "", .users = "", .network = null, .method = .reject };
    rule.databases = words.next() orelse return missing(diag, "database");
    rule.users = words.next() orelse return missing(diag, "user");
    if (transport != .local) {
        const address = words.next() orelse return missing(diag, "address");
        if (!std.mem.eql(u8, address, "all")) {
            rule.network = Network.parse(address) orelse
                return diag.fail(.config_file_error, "invalid address \"{s}\", expected ADDRESS/BITS or all", .{address});
        }
    }
    const method = words.next() orelse return missing(diag, "method");
    rule.method = std.meta.stringToEnum(Method, method) orelse
        return diag.fail(.config_file_error, "invalid authentication method \"{s}\"", .{method});
    if (words.next()) |extra| return diag.fail(.config_file_error, "unexpected \"{s}\"", .{extra});
    return rule;
}

fn missing(diag: *Diagnostics, what: []const u8) SqlError {
    return diag.fail(.config_file_error, "missing {s} in access rule", .{what});
}

const testing = std.testing;

test "the first rule that fits decides" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    const rules: Rules = try .parse(&diag, arena.allocator(),
        \\# comment
        \\local   all           all                    trust
        \\host    all           eve      all           reject
        \\hostssl all           all      10.0.0.0/8    trust
        \\host    app,sameuser  all      10.1.16.0/20  scram-sha-256  # trailing
        \\host    all           root     ::1/128       trust
    );
    const cases = [_]struct { ?[]const u8, []const u8, []const u8, ?Method }{
        .{ null, "any", "eve", .trust },
        .{ "10.1.17.1", "app", "eve", .reject },
        .{ "10.1.17.1", "app", "bob", .@"scram-sha-256" },
        .{ "10.1.17.1", "bob", "bob", .@"scram-sha-256" },
        .{ "10.1.17.1", "other", "bob", null },
        .{ "10.1.32.1", "app", "bob", null },
        .{ "::1", "app", "root", .trust },
        .{ "::2", "app", "root", null },
    };
    for (cases) |case| {
        const address: ?IpAddress = if (case[0]) |text| try IpAddress.parse(text, 0) else null;
        try testing.expectEqual(case[3], rules.methodFor(.{ .address = address, .database = case[1], .user = case[2] }));
    }
    const encrypted: Client = .{ .address = try .parse("10.1.32.1", 0), .is_encrypted = true, .database = "x", .user = "bob" };
    try testing.expectEqual(.trust, rules.methodFor(encrypted));
}

test "bad rules name their line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    _ = try Rules.parse(&diag, arena.allocator(), default_file);
    for ([_][]const u8{ "\nfoo", "\nlocal all", "\nhost all all 1.2.3.4 trust", "\nhost all all 1.2.3.4/33 trust", "\nlocal all all md5", "\nlocal all all trust x" }) |text| {
        try testing.expectError(error.SqlError, Rules.parse(&diag, arena.allocator(), text));
        try testing.expectEqualStrings("Line 2 of the access rules.", diag.report.?.detail.?);
    }
}
