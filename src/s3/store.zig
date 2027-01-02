//! S3 as a `BlobStore`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const blob_store = @import("../blob_store.zig");
const BlobStore = blob_store.BlobStore;
const Error = blob_store.Error;
const Client = @import("client.zig").Client;

pub fn store(client: *Client) BlobStore {
    return .{ .ptr = client, .vtable = &.{
        .head = head,
        .read = read,
        .get = get,
        .put = put,
        .delete = delete,
        .list = list,
    } };
}

fn of(ctx: *anyopaque) *Client {
    return @ptrCast(@alignCast(ctx));
}

fn head(ctx: *anyopaque, key: []const u8) Error!blob_store.Info {
    return of(ctx).head(key);
}

fn read(ctx: *anyopaque, key: []const u8, offset: u64, buffer: []u8) Error!usize {
    return of(ctx).read(key, offset, buffer);
}

fn get(ctx: *anyopaque, gpa: Allocator, key: []const u8) Error!BlobStore.Object {
    return of(ctx).get(gpa, key);
}

fn put(ctx: *anyopaque, key: []const u8, bytes: []const u8, condition: blob_store.Condition) Error!blob_store.Etag {
    return of(ctx).put(key, bytes, condition);
}

fn delete(ctx: *anyopaque, key: []const u8) Error!void {
    return of(ctx).delete(key);
}

fn list(ctx: *anyopaque, gpa: Allocator, prefix: []const u8) Error![]blob_store.Listed {
    return of(ctx).list(gpa, prefix);
}

/// Checks that a store can be used and that it honors conditions. Without them, two servers could
/// write to the same database, so a service that ignores them must not be used.
pub fn probe(s: BlobStore, id: u64) (Error || error{NoConditionalWrites})!void {
    var buffer: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&buffer, "probe-{x:0>16}", .{id}) catch unreachable;
    const first = try s.put(key, "1", .none);
    defer s.delete(key) catch {};
    try expectRefusal(s.put(key, "2", .absent));
    const second = s.put(key, "3", .{ .matches = first }) catch |err| return unsupported(err);
    try expectRefusal(s.put(key, "4", .{ .matches = first }));
    if (!(try s.head(key)).etag.eql(second)) return error.NoConditionalWrites;
    try s.delete(key);
    _ = s.put(key, "5", .absent) catch |err| return unsupported(err);
}

fn expectRefusal(result: Error!blob_store.Etag) (Error || error{NoConditionalWrites})!void {
    if (result) |_| return error.NoConditionalWrites else |err| if (err != error.PreconditionFailed) return unsupported(err);
}

/// Some services answer that they don't know the header.
fn unsupported(err: Error) (Error || error{NoConditionalWrites}) {
    return switch (err) {
        error.Unavailable, error.OutOfMemory => err,
        else => error.NoConditionalWrites,
    };
}
