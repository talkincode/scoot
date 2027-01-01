//! POSIX shell commands run in their own process group. A single monotonic
//! deadline covers the pipe reads and the wait after both pipes reach EOF.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const proc = @import("proc.zig");
const Result = @import("tools.zig").Result;

pub const default_timeout_ms: u64 = 30_000;

/// Bash execution options. Defaults are sandbox guardrails: bounded time and output.
pub const Options = struct {
    /// Hard timeout in milliseconds. 0 means use the module default.
    timeout_ms: u64 = default_timeout_ms,
    /// Stdout byte limit; exceeding it terminates with an error.
    stdout_limit: usize = 1 << 20,
    /// Stderr byte limit.
    stderr_limit: usize = 1 << 20,
    /// Working directory; null inherits the current process cwd.
    cwd: ?[]const u8 = null,
    /// Replaces the child environment when set (issue #190). Null keeps the
    /// prior default of full inheritance from the parent process, which
    /// callers such as `secret.zig`'s credential-command source rely on. Callers
    /// that execute model-triggered commands should pass a scrubbed map so
    /// ambient secrets are not handed to the subprocess by default.
    environ_map: ?*const std.process.Environ.Map = null,
};

/// Only the single-command-at-a-time CLI opts in. Embedding Scoot must leave
/// the application's signal dispositions alone.
pub var relay_signals = false;

const Interrupts = struct {
    const signals = [_]posix.SIG{ .INT, .TERM };
    var pending = std.atomic.Value(u32).init(0);
    saved: [signals.len]posix.Sigaction = undefined,

    fn record(sig: posix.SIG) callconv(.c) void {
        pending.store(@backingInt(sig), .monotonic);
    }

    fn install(self: *Interrupts) void {
        const action: posix.Sigaction = .{
            .handler = .{ .handler = record },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        for (signals, &self.saved) |sig, *old| {
            posix.sigaction(sig, null, old);
            if (old.handler.handler == posix.SIG.DFL) posix.sigaction(sig, &action, null);
        }
    }

    fn restore(self: *Interrupts) void {
        for (signals, &self.saved) |sig, *old| {
            if (old.handler.handler == posix.SIG.DFL) posix.sigaction(sig, old, null);
        }
        // Re-deliver the original signal only after cleaning up the group.
        const sig = pending.swap(0, .monotonic);
        if (sig != 0) posix.raise(@fromBackingInt(sig)) catch {};
    }
};

/// All returned buffers belong to gpa, including output captured before a
/// timeout. A timeout or output limit has no normal exit code.
pub fn run(gpa: std.mem.Allocator, io: Io, command: []const u8, opts: Options) !Result {
    const duration = proc.effectiveTimeoutMs(opts.timeout_ms, default_timeout_ms);
    const deadline = Io.Clock.Timestamp.fromNow(io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(@intCast(@min(duration, std.math.maxInt(i64)))),
    });
    var interrupts = Interrupts{};
    if (relay_signals) interrupts.install();
    defer if (relay_signals) interrupts.restore();

    const child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", command },
        .cwd = if (opts.cwd) |path| .{ .path = path } else .inherit,
        .environ_map = opts.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0, // setpgid(0, 0) before exec, including posix_spawn on Darwin
    });
    defer child.stdout.?.close(io);
    defer child.stderr.?.close(io);

    var output = [2]std.ArrayList(u8){ .empty, .empty };
    defer for (&output) |*list| list.deinit(gpa);
    var timed_out = false;
    const code = collect(gpa, io, child, deadline, &output, .{ opts.stdout_limit, opts.stderr_limit }) catch |err| blk: {
        // Do not signal a potentially reused PID after an external reaper.
        if (err == error.ChildGone) return error.CommandTerminationFailed;
        try terminate(io, child.id.?);
        switch (err) {
            error.Timeout => timed_out = true,
            error.StreamTooLong => return .{
                .exit_code = -1,
                .stderr = try gpa.dupe(u8, "[scoot] command output exceeded the limit and was terminated"),
            },
            else => return err,
        }
        break :blk -1;
    };
    const stdout = try output[0].toOwnedSlice(gpa);
    errdefer gpa.free(stdout);
    return .{ .stdout = stdout, .stderr = try output[1].toOwnedSlice(gpa), .exit_code = code, .timed_out = timed_out };
}

/// The child remains unreaped while either pipe is open. This pins its PID
/// (also the process group ID) even if a descendant outlives the shell.
fn collect(
    gpa: std.mem.Allocator,
    io: Io,
    child: std.process.Child,
    deadline: Io.Clock.Timestamp,
    output: *[2]std.ArrayList(u8),
    limits: [2]usize,
) !i32 {
    var fds = [_]posix.pollfd{
        .{ .fd = child.stdout.?.handle, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = child.stderr.?.handle, .events = posix.POLL.IN, .revents = 0 },
    };
    var buf: [8192]u8 = undefined;
    while (true) {
        try io.checkCancel();
        if (Interrupts.pending.load(.monotonic) != 0) return error.Canceled;
        const remaining = deadline.durationFromNow(io).raw.nanoseconds;
        if (remaining <= 0) return error.Timeout;
        if (fds[0].fd < 0 and fds[1].fd < 0) {
            if (try waitForExit(child.id.?)) |code| return code;
            try io.sleep(.fromNanoseconds(@min(remaining, 5 * std.time.ns_per_ms)), .awake);
            continue;
        }
        // Periodically check cancellation even when a command is silent.
        const ms = @min(50, std.math.divCeil(i96, remaining, std.time.ns_per_ms) catch unreachable);
        if (try posix.poll(&fds, @intCast(ms)) == 0) continue;
        for (&fds, output, limits) |*fd, *list, limit| {
            if (fd.fd < 0 or fd.revents == 0) continue;
            const n = try posix.read(fd.fd, &buf);
            if (n == 0) {
                fd.fd = -1;
                continue;
            }
            if (n > limit - list.items.len) return error.StreamTooLong;
            try list.appendSlice(gpa, buf[0..n]);
        }
    }
}

fn waitForExit(pid: posix.pid_t) !?i32 {
    var status: c_int = undefined;
    while (true) {
        const rc = posix.system.waitpid(pid, &status, posix.W.NOHANG);
        switch (posix.errno(rc)) {
            .INTR => continue,
            .CHILD => return error.ChildGone,
            .SUCCESS => {
                if (rc == 0) return null;
                const s: u32 = @bitCast(status);
                return if (posix.W.IFEXITED(s)) @as(i32, posix.W.EXITSTATUS(s)) else -1;
            },
            else => return error.CommandTerminationFailed,
        }
    }
}

fn terminate(io: Io, pid: posix.pid_t) !void {
    // SIGKILL also stops shells which ignore SIGTERM. Never use group 0/-1.
    if (pid <= 1) return error.CommandTerminationFailed;
    var denied = false;
    posix.kill(-pid, .KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
        // Darwin may report EPERM for a group containing only zombies.
        error.PermissionDenied => denied = true,
        else => return error.CommandTerminationFailed,
    };
    // A process stuck in uninterruptible I/O may stay alive even after
    // SIGKILL. Bound cleanup too, leaving the outcome unknown on failure.
    const start = Io.Clock.Timestamp.now(io, .awake);
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    while ((waitForExit(pid) catch return error.CommandTerminationFailed) == null) {
        if (start.untilNow(io).raw.toMilliseconds() >= 1000) return error.CommandTerminationFailed;
        io.sleep(.fromMilliseconds(2), .awake) catch unreachable;
    }
    if (denied) {
        // After reaping, signal 0 only probes for a remaining group.
        posix.kill(-pid, @fromBackingInt(0)) catch |err| {
            if (err == error.ProcessNotFound) return;
            return error.CommandTerminationFailed;
        };
        return error.CommandTerminationFailed;
    }
}

test "bash: normal command returns exit_code" {
    const gpa = std.testing.allocator;
    const r = try run(gpa, std.testing.io, "printf 'hi world'", .{});
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expectEqualStrings("hi world", r.stdout);
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
    try std.testing.expect(!r.timed_out);
}

test "bash: failed command returns nonzero exit_code" {
    const gpa = std.testing.allocator;
    const r = try run(gpa, std.testing.io, "exit 3", .{});
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expectEqual(@as(i32, 3), r.exit_code);
    try std.testing.expect(!r.timed_out);
}

test "bash: hard timeout force-terminates and returns quickly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    const r = try run(gpa, io, "printf first; printf second >&2; sleep 5", .{ .timeout_ms = 200 });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expect(r.timed_out);
    try std.testing.expect(start.untilNow(io).raw.toMilliseconds() < 3000);
    try std.testing.expectEqualStrings("first", r.stdout);
    try std.testing.expectEqualStrings("second", r.stderr);
}

test "bash: closing both pipes cannot bypass the process deadline" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const start = Io.Clock.Timestamp.now(io, .awake);
    const r = try run(gpa, io, "exec >/dev/null 2>&1; trap '' TERM; sleep 5", .{ .timeout_ms = 200 });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expect(r.timed_out);
    try std.testing.expect(start.untilNow(io).raw.toMilliseconds() < 3000);
}

test "bash: timeout stops descendants even if their shell already exited" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = path[0..try tmp.dir.realPath(io, &path)];
    const r = try run(gpa, io, "printf ready; (sleep 0.5; printf late > marker) & exit 0", .{
        .cwd = cwd,
        .timeout_ms = 200,
    });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expect(r.timed_out);
    try std.testing.expectEqualStrings("ready", r.stdout);
    try io.sleep(.fromMilliseconds(600), .awake);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "marker", .{}));
}

test "bash: stdout and stderr limits are independent and inclusive" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const opts: Options = .{ .stdout_limit = 3, .stderr_limit = 2 };
    const ok = try run(gpa, io, "printf abc; printf de >&2", opts);
    defer gpa.free(ok.stdout);
    defer gpa.free(ok.stderr);
    try std.testing.expectEqualStrings("abc", ok.stdout);
    try std.testing.expectEqualStrings("de", ok.stderr);
    for ([_][]const u8{ "printf abcd", "printf abc >&2" }) |cmd| {
        const r = try run(gpa, io, cmd, opts);
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        try std.testing.expectEqual(@as(i32, -1), r.exit_code);
        try std.testing.expect(!r.timed_out);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "exceeded") != null);
    }
}

test "bash: environ_map is forwarded to the child process" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("SCOOT_BASH_ENV_TEST", "visible");

    // Note: this only proves the explicit map reaches the child. It does not
    // assert that ambient parent-process vars such as PATH are absent, because
    // /bin/sh on some platforms (e.g. macOS) synthesizes its own default PATH
    // when none is inherited, independent of std.process.RunOptions.environ_map
    // semantics. The replace-not-merge contract itself is documented and owned
    // by std.process.RunOptions; issue #190's scrub relies on it at the
    // agent.zig / secret.zig layer, covered by dedicated tests there.
    const r = try run(gpa, io, "printf \"$SCOOT_BASH_ENV_TEST\"", .{ .environ_map = &env });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expectEqualStrings("visible", r.stdout);
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
}

test {
    std.testing.refAllDecls(@This());
}
