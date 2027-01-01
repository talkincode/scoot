//! Shared subprocess helpers for built-in tools.
//!
//! Tool and extension subprocesses must always have a hard timeout. A configured
//! timeout of 0 is treated by callers as "use the module default", never as
//! "run forever".
const std = @import("std");

/// Owned by one run. A blocking operation hands polling to its timer and
/// joins the timer before touching the token (or its input queue) again.
pub const Cancellation = struct {
    ctx: *anyopaque,
    pollFn: *const fn (*anyopaque) bool,
    requested: bool = false,
    deadline: ?std.Io.Clock.Timestamp = null,
};

pub fn checkCancel(cancel: ?*Cancellation) error{Cancelled}!void {
    if (cancel) |c| {
        if (c.requested or c.pollFn(c.ctx)) {
            c.requested = true;
            return error.Cancelled;
        }
    }
}

fn waitUntil(io: std.Io, end: std.Io.Clock.Timestamp, cancel: ?*Cancellation) !void {
    if (cancel == null) return end.wait(io);
    while (true) {
        try checkCancel(cancel);
        const ns = end.durationFromNow(io).raw.nanoseconds;
        if (ns <= 0) return;
        try io.sleep(.fromNanoseconds(@min(ns, 40 * std.time.ns_per_ms)), .awake);
    }
}

pub fn delay(io: std.Io, ms: u64, cancel: ?*Cancellation) !void {
    try waitUntil(io, .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(@intCast(ms)) }), cancel);
}

pub fn sleepUntil(io: std.Io, end: std.Io.Clock.Timestamp, cancel: ?*Cancellation) void {
    waitUntil(io, end, cancel) catch {};
}

pub fn sleepFor(io: std.Io, ms: u64, cancel: ?*Cancellation) void {
    delay(io, ms, cancel) catch {};
}

pub fn effectiveTimeoutMs(timeout_ms: u64, default_timeout_ms: u64) u64 {
    return if (timeout_ms == 0) default_timeout_ms else timeout_ms;
}

/// Preserve a shorter tool timeout. Round up the last fraction of a
/// millisecond so it can never become the special "module default" zero.
pub fn withinDeadline(io: std.Io, deadline: ?std.Io.Clock.Timestamp, timeout_ms: u64) !u64 {
    const end = deadline orelse return timeout_ms;
    const ns = end.durationFromNow(io).raw.nanoseconds;
    if (ns <= 0) return error.TaskTimeout;
    return @intCast(@min(timeout_ms, @divTrunc(ns + 999_999, 1_000_000)));
}

const StdinWriteAttempt = union(enum) {
    ok: void,
    err: anyerror,
};

fn writeStreamingAll(io: std.Io, file: std.Io.File, input: []const u8) !void {
    file.writeStreamingAll(io, input) catch |err| switch (err) {
        // The child exited early or closed stdin. That is not itself a timeout;
        // callers can still read stdout/stderr and inspect the child exit status.
        error.BrokenPipe => {},
        else => return err,
    };
}

fn writeStreamingAllAttempt(io: std.Io, file: std.Io.File, input: []const u8) StdinWriteAttempt {
    writeStreamingAll(io, file, input) catch |err| return .{ .err = err };
    return .{ .ok = {} };
}

/// Writes a complete stdin payload under a hard deadline. If async task setup is
/// unavailable, fail closed instead of falling back to a potentially unbounded
/// blocking write.
pub fn writeStreamingAllWithTimeout(io: std.Io, file: std.Io.File, input: []const u8, timeout_ms: u64, cancel: ?*Cancellation) !void {
    if (timeout_ms == 0) return error.TimeoutRequired;

    const Outcome = union(enum) { done: StdinWriteAttempt, timed_out: void };
    var buf: [2]Outcome = undefined;
    var sel = std.Io.Select(Outcome).init(io, &buf);
    sel.concurrent(.done, writeStreamingAllAttempt, .{ io, file, input }) catch |err| return err;
    sel.concurrent(.timed_out, sleepFor, .{ io, timeout_ms, cancel }) catch |err| {
        sel.cancelDiscard();
        return err;
    };

    const winner = sel.await() catch |err| {
        sel.cancelDiscard();
        return err;
    };
    sel.cancelDiscard();
    try checkCancel(cancel);
    return switch (winner) {
        .done => |r| switch (r) {
            .ok => {},
            .err => |err| err,
        },
        .timed_out => error.Timeout,
    };
}

test "effectiveTimeoutMs treats 0 as module default" {
    try std.testing.expectEqual(@as(u64, 30_000), effectiveTimeoutMs(0, 30_000));
    try std.testing.expectEqual(@as(u64, 5), effectiveTimeoutMs(5, 30_000));
}

test {
    std.testing.refAllDecls(@This());
}
