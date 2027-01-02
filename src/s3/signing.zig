//! Signature Version 4, with which AWS services check who sent a request and that nobody changed it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const transport = @import("transport.zig");
const Header = transport.Header;
const Request = transport.Request;

pub const Credentials = struct {
    access_key: []const u8,
    secret_key: []const u8,
    /// Comes with temporary credentials.
    session_token: ?[]const u8 = null,
};

pub const Scope = struct { region: []const u8, service: []const u8 = "s3" };

/// The same request with the headers that prove who sent it. `seconds` is the time since 1970.
pub fn sign(arena: Allocator, request: Request, credentials: Credentials, scope: Scope, seconds: u64) Allocator.Error!Request {
    const time = try formatTime(arena, seconds);
    const body_hash = try arena.dupe(u8, &hexHash(request.body));

    var headers: std.ArrayList(Header) = .empty;
    try headers.appendSlice(arena, request.headers);
    try headers.append(arena, .{ .name = "x-amz-content-sha256", .value = body_hash });
    try headers.append(arena, .{ .name = "x-amz-date", .value = time });
    if (credentials.session_token) |token| try headers.append(arena, .{ .name = "x-amz-security-token", .value = token });

    var signed = request;
    const value = try authorization(arena, signed, headers.items, credentials, scope, time, body_hash);
    try headers.append(arena, .{ .name = "authorization", .value = value });
    signed.headers = headers.items;
    return signed;
}

/// The value of the `authorization` header that fits these headers.
pub fn authorization(
    arena: Allocator,
    request: Request,
    headers: []const Header,
    credentials: Credentials,
    scope: Scope,
    time: []const u8,
    body_hash: []const u8,
) Allocator.Error![]const u8 {
    const sorted = try arena.alloc(Header, headers.len + 1);
    @memcpy(sorted[0..headers.len], headers);
    sorted[headers.len] = .{ .name = "host", .value = request.host };
    std.mem.sort(Header, sorted, {}, headerLessThan);

    var names: std.ArrayList(u8) = .empty;
    var canonical: std.ArrayList(u8) = .empty;
    try canonical.print(arena, "{s}\n{s}\n{s}\n", .{ @tagName(request.method), request.path, try sortQuery(arena, request.query) });
    for (sorted, 0..) |header, i| {
        try canonical.print(arena, "{s}:{s}\n", .{ header.name, std.mem.trim(u8, header.value, " ") });
        if (i > 0) try names.append(arena, ';');
        try names.appendSlice(arena, header.name);
    }
    try canonical.print(arena, "\n{s}\n{s}", .{ names.items, body_hash });

    const date = time[0..8];
    const text = try std.fmt.allocPrint(arena, "AWS4-HMAC-SHA256\n{s}\n{s}/{s}/{s}/aws4_request\n{s}", .{
        time, date, scope.region, scope.service, &hexHash(canonical.items),
    });
    var key = hmac(try std.mem.concat(arena, u8, &.{ "AWS4", credentials.secret_key }), date);
    key = hmac(&key, scope.region);
    key = hmac(&key, scope.service);
    key = hmac(&key, "aws4_request");
    return std.fmt.allocPrint(
        arena,
        "AWS4-HMAC-SHA256 Credential={s}/{s}/{s}/{s}/aws4_request,SignedHeaders={s},Signature={s}",
        .{ credentials.access_key, date, scope.region, scope.service, names.items, &std.fmt.bytesToHex(hmac(&key, text), .lower) },
    );
}

fn headerLessThan(_: void, a: Header, b: Header) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn sortQuery(arena: Allocator, query: []const u8) Allocator.Error![]const u8 {
    if (query.len == 0) return "";
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |part| {
        // A parameter without a value is signed as if it had an empty one.
        const has_value = std.mem.findScalar(u8, part, '=') != null;
        try parts.append(arena, if (has_value) part else try std.mem.concat(arena, u8, &.{ part, "=" }));
    }
    std.mem.sort([]const u8, parts.items, {}, stringLessThan);
    return std.mem.join(arena, "&", parts.items);
}

fn hmac(key: []const u8, text: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    HmacSha256.create(&out, text, key);
    return out;
}

pub fn hexHash(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// As in `20130524T000000Z`.
fn formatTime(arena: Allocator, seconds: u64) Allocator.Error![]const u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = epoch.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year_day.year,         month_day.month.numeric(), month_day.day_index + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(),  day.getSecondsIntoMinute(),
    });
}

/// Encodes all but letters, digits and `-._~`, the way signatures need it. Keeps `/` in paths.
pub fn percentEncode(arena: Allocator, text: []const u8, kind: enum { path, query }) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        const is_plain = std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~", c) != null or (c == '/' and kind == .path);
        if (is_plain) try out.append(arena, c) else try out.print(arena, "%{X:0>2}", .{c});
    }
    return out.items;
}

// The examples in the "Authenticating Requests" chapter of the S3 API reference.
test "published signatures" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const host = "examplebucket.s3.amazonaws.com";
    const cases = [_]struct { Request, []const u8 }{
        .{
            .{ .method = .GET, .host = host, .path = "/test.txt", .headers = &.{.{ .name = "range", .value = "bytes=0-9" }} },
            "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41",
        },
        .{
            .{
                .method = .PUT,
                .host = host,
                .path = try percentEncode(arena, "/test$file.text", .path),
                .headers = &.{
                    .{ .name = "date", .value = "Fri, 24 May 2013 00:00:00 GMT" },
                    .{ .name = "x-amz-storage-class", .value = "REDUCED_REDUNDANCY" },
                },
                .body = "Welcome to Amazon S3.",
            },
            "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd",
        },
        .{
            .{ .method = .GET, .host = host, .query = "lifecycle" },
            "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543",
        },
        .{
            .{ .method = .GET, .host = host, .query = "prefix=J&max-keys=2" },
            "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7",
        },
    };
    for (cases) |case| {
        const request, const signature = case;
        const signed = try sign(arena, request, .{
            .access_key = "AKIAIOSFODNN7EXAMPLE",
            .secret_key = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        }, .{ .region = "us-east-1" }, 1369353600);
        const value = signed.headers[signed.headers.len - 1].value;
        try testing.expectEqualStrings(signature, value[value.len - 64 ..]);
        try testing.expect(std.mem.find(u8, value, "AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request") != null);
    }
}
