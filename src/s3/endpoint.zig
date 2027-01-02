//! Where a bucket is, and how its objects are addressed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const percentEncode = @import("signing.zig").percentEncode;

pub const Config = struct {
    bucket: []const u8,
    /// Put before every key as it is, so that databases can share a bucket. Usually ends in `/`.
    prefix: []const u8 = "",
    region: []const u8 = "us-east-1",
    /// As in `http://localhost:9000`, for services other than AWS.
    url: ?[]const u8 = null,
    /// Puts the bucket in the path and not in the host name. By default only where that is safer.
    path_style: ?bool = null,
};

pub const Endpoint = struct {
    region: []const u8,
    prefix: []const u8,
    is_tls: bool,
    host: []const u8,
    /// Path of the bucket, empty if it is part of the host name.
    base: []const u8,

    pub fn init(arena: Allocator, config: Config) error{ InvalidConfig, OutOfMemory }!Endpoint {
        try checkBucket(config.bucket);
        if (config.region.len == 0) return error.InvalidConfig;
        for (config.region) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidConfig;
        if (std.mem.startsWith(u8, config.prefix, "/")) return error.InvalidConfig;

        var is_tls = true;
        var service: []const u8 = undefined;
        if (config.url) |url| {
            var rest = url;
            if (std.mem.cutPrefix(u8, url, "http://")) |host| {
                is_tls = false;
                rest = host;
            } else rest = std.mem.cutPrefix(u8, url, "https://") orelse return error.InvalidConfig;
            service = std.mem.trimEnd(u8, rest, "/");
            if (service.len == 0) return error.InvalidConfig;
            for (service) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-.:[]", c) == null) return error.InvalidConfig;
        } else {
            const domain = if (std.mem.startsWith(u8, config.region, "cn-")) "amazonaws.com.cn" else "amazonaws.com";
            service = try std.fmt.allocPrint(arena, "s3.{s}.{s}", .{ config.region, domain });
        }

        // The certificate of AWS does not cover names with more dots, and other services often
        // have no host name for each bucket.
        const path_style = config.path_style orelse
            (config.url != null or std.mem.findScalar(u8, config.bucket, '.') != null);
        return .{
            .region = try arena.dupe(u8, config.region),
            .prefix = try arena.dupe(u8, config.prefix),
            .is_tls = is_tls,
            .host = if (path_style) try arena.dupe(u8, service) else try std.mem.concat(arena, u8, &.{ config.bucket, ".", service }),
            .base = if (path_style) try std.mem.concat(arena, u8, &.{ "/", config.bucket }) else "",
        };
    }

    /// Path of an object, or of the bucket itself.
    pub fn path(e: Endpoint, arena: Allocator, key: ?[]const u8) Allocator.Error![]const u8 {
        const name = key orelse return if (e.base.len > 0) e.base else "/";
        return std.mem.concat(arena, u8, &.{
            e.base, "/", try percentEncode(arena, e.prefix, .path), try percentEncode(arena, name, .path),
        });
    }

    fn checkBucket(name: []const u8) error{InvalidConfig}!void {
        if (name.len < 3 or name.len > 63) return error.InvalidConfig;
        for (name) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '.') return error.InvalidConfig;
        if (!std.ascii.isAlphanumeric(name[0]) or !std.ascii.isAlphanumeric(name[name.len - 1])) return error.InvalidConfig;
        if (std.mem.find(u8, name, "..") != null) return error.InvalidConfig;
    }
};

test "addresses of objects" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { Config, []const u8 }{
        .{ .{ .bucket = "data" }, "https://data.s3.us-east-1.amazonaws.com/a/1" },
        .{ .{ .bucket = "my.data", .region = "eu-west-3" }, "https://s3.eu-west-3.amazonaws.com/my.data/a/1" },
        .{ .{ .bucket = "data", .region = "cn-north-1", .prefix = "db one/" }, "https://data.s3.cn-north-1.amazonaws.com.cn/db%20one/a/1" },
        .{ .{ .bucket = "data", .url = "http://localhost:9000/" }, "http://localhost:9000/data/a/1" },
        .{ .{ .bucket = "data", .url = "https://s3.example.com", .path_style = false }, "https://data.s3.example.com/a/1" },
    };
    for (cases) |case| {
        const e: Endpoint = try .init(arena, case[0]);
        const url = try std.mem.concat(arena, u8, &.{ if (e.is_tls) "https://" else "http://", e.host, try e.path(arena, "a/1") });
        try testing.expectEqualStrings(case[1], url);
    }
    const bad = [_]Config{
        .{ .bucket = "ab" },                          .{ .bucket = "Data" },
        .{ .bucket = "a/b" },                         .{ .bucket = "data-" },
        .{ .bucket = "data", .region = "" },          .{ .bucket = "data", .region = "x/y" },
        .{ .bucket = "data", .url = "localhost" },    .{ .bucket = "data", .url = "http://" },
        .{ .bucket = "data", .url = "http://a/b/c" }, .{ .bucket = "data", .prefix = "/x" },
    };
    for (bad) |config| try testing.expectError(error.InvalidConfig, Endpoint.init(arena, config));
}
