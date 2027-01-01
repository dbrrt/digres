//! Stops a running statement: on request, at its timeout, or when the server stops.

const std = @import("std");
const Io = std.Io;
const Diagnostics = @import("diag.zig").Diagnostics;
const Error = @import("diag.zig").Error;

/// Everything that can take long calls `check` often, and waits only with `sleep`.
pub const Interrupt = struct {
    io: Io,
    is_canceled: std.atomic.Value(bool) = .init(false),
    is_terminated: std.atomic.Value(bool) = .init(false),
    wake: Io.Event = .unset,
    /// End of the statement's time.
    deadline: ?Io.Clock.Timestamp = null,

    /// Stops the running statement. Safe to call from any thread.
    pub fn cancel(i: *Interrupt) void {
        i.is_canceled.store(true, .release);
        i.wake.set(i.io);
    }

    /// Ends the session. Safe to call from any thread.
    pub fn terminate(i: *Interrupt) void {
        i.is_terminated.store(true, .release);
        i.wake.set(i.io);
    }

    /// Forgets a request to cancel that came too late for the previous query.
    pub fn startQuery(i: *Interrupt) void {
        i.is_canceled.store(false, .release);
        i.wake.reset();
        // The session may have been terminated just before the reset.
        if (i.is_terminated.load(.acquire)) i.wake.set(i.io);
    }

    /// 0 stands for no limit.
    pub fn startStatement(i: *Interrupt, timeout_ms: i64) void {
        i.deadline = if (timeout_ms == 0) null else .fromNow(i.io, .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake });
    }

    pub fn check(i: *Interrupt, diag: *Diagnostics) Error!void {
        if (i.is_terminated.load(.acquire)) {
            const err = diag.fail(.admin_shutdown, "terminating connection due to administrator command", .{});
            diag.report.?.severity = .fatal;
            return err;
        }
        if (i.is_canceled.load(.acquire)) {
            return diag.fail(.query_canceled, "canceling statement due to user request", .{});
        }
        if (i.deadline) |deadline| if (deadline.compare(.lte, .now(i.io, .awake))) {
            return diag.fail(.query_canceled, "canceling statement due to statement timeout", .{});
        };
    }

    pub fn sleep(i: *Interrupt, diag: *Diagnostics, duration: Io.Duration) Error!void {
        const end: Io.Clock.Timestamp = .fromNow(i.io, .{ .raw = duration, .clock = .awake });
        const wake_at = if (i.deadline) |deadline| (if (deadline.compare(.lt, end)) deadline else end) else end;
        while (true) {
            try i.check(diag);
            if (end.compare(.lte, .now(i.io, .awake))) return;
            // Also returns early without a reason.
            i.wake.waitTimeout(i.io, .{ .deadline = wake_at }) catch {};
        }
    }

    /// Waits until another thread has set `done` and called `notify`. Returns false at `end`.
    pub fn waitFor(i: *Interrupt, diag: *Diagnostics, done: *const std.atomic.Value(bool), end: ?Io.Clock.Timestamp) Error!bool {
        while (true) {
            // Whoever sets it from here on ends the wait below.
            i.wake.reset();
            if (done.load(.acquire)) return true;
            try i.check(diag);
            if (end) |time| if (time.compare(.lte, .now(i.io, .awake))) return false;
            const wake_at = if (i.deadline) |deadline| (if (end) |time| (if (deadline.compare(.lt, time)) deadline else time) else deadline) else end;
            if (wake_at) |time| {
                i.wake.waitTimeout(i.io, .{ .deadline = time }) catch {};
            } else i.wake.waitUncancelable(i.io);
        }
    }

    /// Makes `waitFor` look again. Safe to call from any thread.
    pub fn notify(i: *Interrupt) void {
        i.wake.set(i.io);
    }
};

const testing = std.testing;

test "a sleep ends at its time, at the timeout, or on request" {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var interrupt: Interrupt = .{ .io = testing.io };
    interrupt.startStatement(0);
    try interrupt.sleep(&diag, .fromMilliseconds(5));

    interrupt.startStatement(5);
    try testing.expectError(error.SqlError, interrupt.sleep(&diag, .fromSeconds(60)));
    try testing.expectEqualStrings("canceling statement due to statement timeout", diag.report.?.message);

    interrupt.startStatement(0);
    for ([_]*const fn (*Interrupt) void{ Interrupt.cancel, Interrupt.terminate }, [_][]const u8{ "57014", "57P01" }) |request, code| {
        interrupt.startQuery();
        var future = try testing.io.concurrent(Interrupt.sleep, .{ &interrupt, &diag, .fromSeconds(60) });
        try testing.io.sleep(.fromMilliseconds(5), .awake);
        request(&interrupt);
        try testing.expectError(error.SqlError, future.await(testing.io));
        try testing.expectEqualStrings(code, diag.report.?.state.code());
    }
    // A canceled query leaves nothing behind, but termination stays.
    interrupt.startQuery();
    try testing.expectError(error.SqlError, interrupt.sleep(&diag, .fromSeconds(60)));
}
