//! Finds the credentials for S3 in the places where the tools of AWS look, and renews them before
//! they expire.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Credentials = @import("signing.zig").Credentials;
const percentEncode = @import("signing.zig").percentEncode;
const transport_mod = @import("transport.zig");
const Transport = transport_mod.Transport;
const xml = @import("xml.zig");

pub const Error = error{ NoCredentials, Canceled, OutOfMemory };

pub const Source = union(enum) {
    static: Credentials,
    /// The shared credentials file of AWS.
    profile: struct { path: []const u8, name: []const u8 },
    /// A token that Kubernetes or a CI service put in a file, which STS changes for credentials.
    web_identity: struct { host: []const u8, token_path: []const u8, role: []const u8, session: []const u8 },
    /// The metadata service of EC2.
    instance: struct { host: []const u8 = "169.254.169.254" },

    /// The places to look, in order. Once somebody configured one of them, no other is used.
    pub fn detect(arena: Allocator, environ: *const Environ.Map, region: []const u8) Allocator.Error![]const Source {
        var sources: std.ArrayList(Source) = .empty;
        if (value(environ, "AWS_ACCESS_KEY_ID")) |access_key| if (value(environ, "AWS_SECRET_ACCESS_KEY")) |secret_key| {
            try sources.append(arena, .{ .static = .{
                .access_key = access_key,
                .secret_key = secret_key,
                .session_token = value(environ, "AWS_SESSION_TOKEN"),
            } });
            return sources.items;
        };

        const home = value(environ, "HOME") orelse "";
        const path = value(environ, "AWS_SHARED_CREDENTIALS_FILE") orelse
            try std.fmt.allocPrint(arena, "{s}/.aws/credentials", .{home});
        if (value(environ, "AWS_PROFILE")) |name| {
            try sources.append(arena, .{ .profile = .{ .path = path, .name = name } });
            return sources.items;
        }

        if (value(environ, "AWS_WEB_IDENTITY_TOKEN_FILE")) |token_path| if (value(environ, "AWS_ROLE_ARN")) |role| {
            const domain = if (std.mem.startsWith(u8, region, "cn-")) "amazonaws.com.cn" else "amazonaws.com";
            try sources.append(arena, .{ .web_identity = .{
                .host = try std.fmt.allocPrint(arena, "sts.{s}.{s}", .{ region, domain }),
                .token_path = token_path,
                .role = role,
                .session = value(environ, "AWS_ROLE_SESSION_NAME") orelse "digres",
            } });
            return sources.items;
        };

        try sources.append(arena, .{ .profile = .{ .path = path, .name = "default" } });
        const disabled = value(environ, "AWS_EC2_METADATA_DISABLED") orelse "";
        if (!std.ascii.eqlIgnoreCase(disabled, "true")) try sources.append(arena, .{ .instance = .{} });
        return sources.items;
    }

    /// An empty variable counts as not set.
    fn value(environ: *const Environ.Map, name: []const u8) ?[]const u8 {
        const text = environ.get(name) orelse return null;
        return if (text.len > 0) text else null;
    }
};

const Loaded = struct {
    credentials: Credentials,
    /// Seconds since 1970. Null if they stay valid.
    expires: ?i64 = null,
};

/// The current credentials. Any number of threads can use it.
pub const Provider = struct {
    io: Io,
    transport: Transport,
    /// Must outlive the provider.
    sources: []const Source,
    mutex: Io.Mutex = .init,
    /// Holds `current`.
    arena: std.heap.ArenaAllocator,
    current: ?Loaded = null,
    /// After a failure, nothing is tried before this time as long as `current` is valid.
    retry_at: i64 = 0,

    /// Temporary credentials are replaced this many seconds before they expire.
    const margin = 5 * 60;
    const retry_delay = 15;
    const max_file_size = 1 << 20;

    pub fn init(gpa: Allocator, io: Io, transport: Transport, sources: []const Source) Provider {
        return .{ .io = io, .transport = transport, .sources = sources, .arena = .init(gpa) };
    }

    pub fn deinit(p: *Provider) void {
        p.arena.deinit();
    }

    /// Copies the current credentials into `arena`.
    pub fn get(p: *Provider, arena: Allocator) Error!Credentials {
        try p.mutex.lock(p.io);
        defer p.mutex.unlock(p.io);
        const now = Io.Clock.real.now(p.io).toSeconds();
        const is_valid = if (p.current) |current| current.expires == null or now < current.expires.? else false;
        const is_fresh = is_valid and (p.current.?.expires == null or now < p.current.?.expires.? - margin);
        if (!is_fresh and !(is_valid and now < p.retry_at)) p.load() catch |err| {
            if (!is_valid or err != error.NoCredentials) return err;
            p.retry_at = now + retry_delay;
        };
        return copy(arena, p.current.?.credentials);
    }

    /// Makes the next `get` load them again, after the service refused these.
    /// Returns false if that can't help.
    pub fn reject(p: *Provider, refused: Credentials) bool {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        if (p.sources.len == 1 and p.sources[0] == .static) return false;
        // Another thread may have replaced them already.
        if (p.current) |current| if (std.mem.eql(u8, current.credentials.access_key, refused.access_key)) {
            p.current = null;
        };
        return true;
    }

    fn load(p: *Provider) Error!void {
        var arena: std.heap.ArenaAllocator = .init(p.arena.child_allocator);
        errdefer arena.deinit();
        for (p.sources) |source| {
            const loaded = (try p.loadFrom(arena.allocator(), source)) orelse continue;
            p.arena.deinit();
            p.arena = arena;
            p.current = loaded;
            return;
        }
        return error.NoCredentials;
    }

    fn copy(arena: Allocator, c: Credentials) Allocator.Error!Credentials {
        return .{
            .access_key = try arena.dupe(u8, c.access_key),
            .secret_key = try arena.dupe(u8, c.secret_key),
            .session_token = if (c.session_token) |token| try arena.dupe(u8, token) else null,
        };
    }

    /// Null if there are none in this place.
    fn loadFrom(p: *Provider, arena: Allocator, source: Source) Error!?Loaded {
        switch (source) {
            .static => |credentials| return .{ .credentials = try copy(arena, credentials) },
            .profile => |profile| {
                const text = try p.readFile(arena, profile.path) orelse return null;
                return if (parseProfile(text, profile.name)) |credentials| .{ .credentials = credentials } else null;
            },
            .web_identity => |identity| {
                // The file is replaced from time to time, so it is read again each time.
                const token = try p.readFile(arena, identity.token_path) orelse return null;
                const body = try std.fmt.allocPrint(
                    arena,
                    "Action=AssumeRoleWithWebIdentity&Version=2011-06-15&RoleArn={s}&RoleSessionName={s}&WebIdentityToken={s}",
                    .{
                        try percentEncode(arena, identity.role, .query),
                        try percentEncode(arena, identity.session, .query),
                        try percentEncode(arena, std.mem.trim(u8, token, " \r\n"), .query),
                    },
                );
                const answer = try p.ask(arena, .{
                    .method = .POST,
                    .host = identity.host,
                    .headers = &.{.{ .name = "content-type", .value = "application/x-www-form-urlencoded" }},
                    .body = body,
                }) orelse return null;
                return fromXml(arena, answer) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else null;
            },
            .instance => |instance| {
                // A short timeout, since machines elsewhere don't have this address.
                const timeout: Io.Duration = .fromSeconds(2);
                const token = try p.ask(arena, .{
                    .method = .PUT,
                    .is_tls = false,
                    .host = instance.host,
                    .path = "/latest/api/token",
                    .headers = &.{.{ .name = "x-aws-ec2-metadata-token-ttl-seconds", .value = "300" }},
                    .timeout = timeout,
                }) orelse return null;
                var request: transport_mod.Request = .{
                    .method = .GET,
                    .is_tls = false,
                    .host = instance.host,
                    .path = "/latest/meta-data/iam/security-credentials/",
                    .headers = &.{.{ .name = "x-aws-ec2-metadata-token", .value = token }},
                    .timeout = timeout,
                };
                const roles = try p.ask(arena, request) orelse return null;
                const role = std.mem.trim(u8, roles[0 .. std.mem.findScalar(u8, roles, '\n') orelse roles.len], " \r");
                request.path = try std.mem.concat(arena, u8, &.{ request.path, try percentEncode(arena, role, .path) });
                return fromJson(arena, try p.ask(arena, request) orelse return null);
            },
        }
    }

    fn readFile(p: *Provider, arena: Allocator, path: []const u8) Error!?[]const u8 {
        return Io.Dir.cwd().readFileAlloc(p.io, path, arena, .limited(max_file_size)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => null,
        };
    }

    /// The body of a good answer.
    fn ask(p: *Provider, arena: Allocator, request: transport_mod.Request) Error!?[]const u8 {
        for (0..3) |attempt| {
            if (attempt > 0) try p.io.sleep(.fromMilliseconds(@as(i64, 100) << @intCast(attempt)), .awake);
            const response = p.transport.send(arena, request) catch |err| switch (err) {
                error.NotSent, error.NoResponse => continue,
                else => |e| return e,
            };
            if (response.status >= 500 or response.status == 429) continue;
            return if (response.status == 200) response.body else null;
        }
        return null;
    }
};

fn parseProfile(text: []const u8, name: []const u8) ?Credentials {
    var access_key: ?[]const u8 = null;
    var secret_key: ?[]const u8 = null;
    var session_token: ?[]const u8 = null;
    var is_inside = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            is_inside = std.mem.eql(u8, std.mem.trim(u8, line, "[] \t"), name);
            continue;
        }
        if (!is_inside) continue;
        const equals = std.mem.findScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..equals], " \t");
        const text_value = std.mem.trim(u8, line[equals + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(key, "aws_access_key_id")) access_key = text_value;
        if (std.ascii.eqlIgnoreCase(key, "aws_secret_access_key")) secret_key = text_value;
        if (std.ascii.eqlIgnoreCase(key, "aws_session_token")) session_token = text_value;
    }
    return .{
        .access_key = access_key orelse return null,
        .secret_key = secret_key orelse return null,
        .session_token = session_token,
    };
}

fn fromXml(arena: Allocator, body: []const u8) (xml.Error || error{NoCredentials})!Loaded {
    return .{
        .credentials = .{
            .access_key = try xml.find(arena, body, "AccessKeyId") orelse return error.NoCredentials,
            .secret_key = try xml.find(arena, body, "SecretAccessKey") orelse return error.NoCredentials,
            .session_token = try xml.find(arena, body, "SessionToken") orelse return error.NoCredentials,
        },
        .expires = parseTime(try xml.find(arena, body, "Expiration") orelse "") orelse return error.NoCredentials,
    };
}

fn fromJson(arena: Allocator, body: []const u8) Error!?Loaded {
    const Answer = struct { AccessKeyId: []const u8, SecretAccessKey: []const u8, Token: []const u8, Expiration: []const u8 };
    const answer = std.json.parseFromSliceLeaky(Answer, arena, body, .{ .ignore_unknown_fields = true }) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return .{
        .credentials = .{ .access_key = answer.AccessKeyId, .secret_key = answer.SecretAccessKey, .session_token = answer.Token },
        .expires = parseTime(answer.Expiration) orelse return null,
    };
}

/// Seconds since 1970 of a time such as `2026-01-31T12:00:00Z`.
pub fn parseTime(text: []const u8) ?i64 {
    if (text.len < 20 or text[text.len - 1] != 'Z') return null;
    for ([_]u8{ '-', '-', 'T', ':', ':' }, [_]usize{ 4, 7, 10, 13, 16 }) |c, at| if (text[at] != c) return null;
    const year = number(text[0..4]) orelse return null;
    const month = number(text[5..7]) orelse return null;
    const day = number(text[8..10]) orelse return null;
    if (year < 1970 or month < 1 or month > 12 or day < 1 or day > 31) return null;
    var days: i64 = day - 1;
    for (1970..@intCast(year)) |y| days += if (std.time.epoch.isLeapYear(@intCast(y))) 366 else 365;
    for (1..@intCast(month)) |m| days += std.time.epoch.getDaysInMonth(@intCast(year), @enumFromInt(m));
    const hour = number(text[11..13]) orelse return null;
    const minute = number(text[14..16]) orelse return null;
    const second = number(text[17..19]) orelse return null;
    return ((days * 24 + hour) * 60 + minute) * 60 + second;
}

fn number(digits: []const u8) ?i64 {
    return std.fmt.parseInt(u16, digits, 10) catch null;
}

const testing = std.testing;

test "times" {
    try testing.expectEqual(0, parseTime("1970-01-01T00:00:00Z"));
    try testing.expectEqual(1369353600, parseTime("2013-05-24T00:00:00Z"));
    try testing.expectEqual(1709251199, parseTime("2024-02-29T23:59:59.123Z"));
    for ([_][]const u8{ "", "2013-05-24", "2013-13-24T00:00:00Z", "2013-05-24 00:00:00Z", "20x3-05-24T00:00:00Z" }) |bad| {
        try testing.expectEqual(null, parseTime(bad));
    }
}

test "where to look" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: Environ.Map = .init(arena);
    try environ.put("HOME", "/home/me");
    try environ.put("AWS_ACCESS_KEY_ID", "");

    var sources = try Source.detect(arena, &environ, "eu-west-3");
    try testing.expectEqual(2, sources.len);
    try testing.expectEqualStrings("/home/me/.aws/credentials", sources[0].profile.path);
    try testing.expectEqualStrings("default", sources[0].profile.name);
    try testing.expect(sources[1] == .instance);
    try environ.put("AWS_EC2_METADATA_DISABLED", "true");
    try testing.expectEqual(1, (try Source.detect(arena, &environ, "eu-west-3")).len);

    try environ.put("AWS_WEB_IDENTITY_TOKEN_FILE", "/token");
    try environ.put("AWS_ROLE_ARN", "arn:x");
    sources = try Source.detect(arena, &environ, "eu-west-3");
    try testing.expectEqual(1, sources.len);
    try testing.expectEqualStrings("sts.eu-west-3.amazonaws.com", sources[0].web_identity.host);

    try environ.put("AWS_PROFILE", "work");
    sources = try Source.detect(arena, &environ, "eu-west-3");
    try testing.expectEqualStrings("work", sources[0].profile.name);

    try environ.put("AWS_ACCESS_KEY_ID", "a");
    try environ.put("AWS_SECRET_ACCESS_KEY", "b");
    sources = try Source.detect(arena, &environ, "eu-west-3");
    try testing.expectEqualStrings("a", sources[0].static.access_key);
    try testing.expectEqual(null, sources[0].static.session_token);
}

test "credentials files" {
    const text =
        \\# mine
        \\[default]
        \\aws_access_key_id = A
        \\aws_secret_access_key=B=
        \\
        \\[ work ]
        \\aws_access_key_id=C
        \\aws_secret_access_key=D
        \\aws_session_token=E
        \\[broken]
        \\aws_access_key_id=F
    ;
    try testing.expectEqualStrings("B=", parseProfile(text, "default").?.secret_key);
    try testing.expectEqualStrings("E", parseProfile(text, "work").?.session_token.?);
    try testing.expectEqual(null, parseProfile(text, "broken"));
    try testing.expectEqual(null, parseProfile(text, "other"));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "credentials", .data = text });
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/credentials", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    var service: FakeService = .{};
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { []const u8, bool }{ .{ "work", true }, .{ "other", false } }) |case| {
        var provider: Provider = .init(testing.allocator, testing.io, service.transport(), &.{.{ .profile = .{ .path = path, .name = case[0] } }});
        defer provider.deinit();
        const found = provider.get(arena_state.allocator());
        if (case[1]) try testing.expectEqualStrings("C", (try found).access_key) else try testing.expectError(error.NoCredentials, found);
    }
}

/// Answers like STS and the metadata service, with credentials that are valid for an hour.
const FakeService = struct {
    sim: ?*@import("../sim.zig").Sim = null,
    is_down: bool = false,
    issued: u32 = 0,

    fn transport(s: *FakeService) Transport {
        return .{ .ptr = s, .sendFn = send };
    }

    fn send(ctx: *anyopaque, arena: Allocator, request: transport_mod.Request) transport_mod.Error!transport_mod.Response {
        const s: *FakeService = @ptrCast(@alignCast(ctx));
        if (s.is_down) return error.NotSent;
        const expires = 3600 + Io.Clock.real.now(s.sim.?.io()).toSeconds();
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(expires) };
        const year_day = epoch.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const day = epoch.getDaySeconds();
        const time = try std.fmt.allocPrint(arena, "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
            year_day.year,         month_day.month.numeric(), month_day.day_index + 1,
            day.getHoursIntoDay(), day.getMinutesIntoHour(),  day.getSecondsIntoMinute(),
        });
        if (request.method == .POST) {
            if (std.mem.find(u8, request.body, "WebIdentityToken=secret%2Ftoken") == null) return .{ .status = 403 };
            s.issued += 1;
            return .{ .status = 200, .body = try std.fmt.allocPrint(arena,
                \\<AssumeRoleWithWebIdentityResponse><Credentials><AccessKeyId>key{d}</AccessKeyId><SecretAccessKey>s</SecretAccessKey>
                \\<SessionToken>t</SessionToken><Expiration>{s}</Expiration></Credentials></AssumeRoleWithWebIdentityResponse>
            , .{ s.issued, time }) };
        }
        if (std.mem.eql(u8, request.path, "/latest/api/token")) return .{ .status = 200, .body = try arena.dupe(u8, "tok") };
        if (!std.mem.eql(u8, request.headers[0].value, "tok")) return .{ .status = 401 };
        if (std.mem.endsWith(u8, request.path, "/")) return .{ .status = 200, .body = try arena.dupe(u8, "role one") };
        if (!std.mem.endsWith(u8, request.path, "/role%20one")) return .{ .status = 404 };
        s.issued += 1;
        return .{ .status = 200, .body = try std.fmt.allocPrint(arena,
            \\{{"Code":"Success","AccessKeyId":"key{d}","SecretAccessKey":"s","Token":"t","Expiration":"{s}"}}
        , .{ s.issued, time }) };
    }
};

fn expectKey(provider: *Provider, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(expected, (try provider.get(arena_state.allocator())).access_key);
}

test "temporary credentials are renewed before they expire" {
    var sim: @import("../sim.zig").Sim = .init(testing.allocator, 1);
    defer sim.deinit();
    var service: FakeService = .{ .sim = &sim };
    var provider: Provider = .init(testing.allocator, sim.io(), service.transport(), &.{.{ .instance = .{} }});
    defer provider.deinit();
    try expectKey(&provider, "key1");
    sim.advance(.fromSeconds(50 * 60));
    try expectKey(&provider, "key1");
    sim.advance(.fromSeconds(6 * 60));
    try expectKey(&provider, "key2");

    // While the service is down, the old ones are used as long as they are valid.
    service.is_down = true;
    sim.advance(.fromSeconds(57 * 60));
    try expectKey(&provider, "key2");
    sim.advance(.fromSeconds(4 * 60));
    try testing.expectError(error.NoCredentials, expectKey(&provider, ""));
    service.is_down = false;
    try expectKey(&provider, "key3");

    try testing.expect(provider.reject(.{ .access_key = "key2", .secret_key = "s" }));
    try expectKey(&provider, "key3");
    try testing.expect(provider.reject(.{ .access_key = "key3", .secret_key = "s" }));
    try expectKey(&provider, "key4");
}

test "web identity" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = "secret/token\n" });
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/token", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    var sim: @import("../sim.zig").Sim = .init(testing.allocator, 1);
    defer sim.deinit();
    var service: FakeService = .{ .sim = &sim };
    var provider: Provider = .init(testing.allocator, testing.io, service.transport(), &.{
        .{ .web_identity = .{ .host = "sts", .token_path = path, .role = "arn:aws:iam::1:role/x", .session = "digres" } },
    });
    defer provider.deinit();
    // The simulated clock is behind, so these have expired and each use asks again.
    try expectKey(&provider, "key1");
    try expectKey(&provider, "key2");
}
