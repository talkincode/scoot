//! POSIX shell commands run in their own process group. A single monotonic
//! deadline covers the pipe reads and the wait after both pipes reach EOF.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const proc = @import("proc.zig");
const Result = @import("tools.zig").Result;

pub const default_timeout_ms: u64 = 30_000;
pub const capture_bytes = 2 << 20;
const total_limit = 32 << 20;

/// Bash execution options. Defaults are sandbox guardrails: bounded time and output.
pub const Options = struct {
    cancellation: ?*proc.Cancellation = null,
    /// Hard timeout in milliseconds. 0 means use the module default.
    timeout_ms: u64 = default_timeout_ms,
    /// Agent logs keep both ends and drain up to a combined hard ceiling.
    /// Other callers (especially credential commands) require exact output.
    capture_log: bool = false,
    /// Hard limits for exact output, ignored in log mode.
    stdout_limit: usize = 1 << 20,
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

    var output = [2]Capture{ .{}, .{} };
    defer for (&output) |*stream| stream.bytes.deinit(gpa);
    var result: Result = .{};
    result.exit_code = collect(gpa, io, child, deadline, &output, opts) catch |err| blk: {
        // Do not signal a potentially reused PID after an external reaper.
        if (err == error.ChildGone) return error.CommandTerminationFailed;
        try terminate(io, child.id.?);
        switch (err) {
            error.Timeout => result.timed_out = true,
            error.OutputLimit => result.output_limit_hit = true,
            error.StreamTooLong => return .{
                .exit_code = -1,
                .stderr = try gpa.dupe(u8, "[scoot] command output exceeded the limit and was terminated"),
            },
            else => return err,
        }
        break :blk -1;
    };
    result.stdout_omitted = output[0].omitted;
    result.stderr_omitted = output[1].omitted;
    result.stdout = try output[0].finish(gpa);
    errdefer gpa.free(result.stdout);
    result.stderr = try output[1].finish(gpa);
    return result;
}

/// The second half becomes a ring once the retained window fills. Rotate
/// just once at EOF, so draining a verbose command stays linear.
const Capture = struct {
    bytes: std.ArrayList(u8) = .empty,
    omitted: usize = 0,

    fn append(self: *Capture, gpa: std.mem.Allocator, chunk: []const u8) !void {
        const n = @min(chunk.len, capture_bytes - self.bytes.items.len);
        try self.bytes.appendSlice(gpa, chunk[0..n]);
        if (n == chunk.len) return;
        const tail = self.bytes.items[capture_bytes / 2 ..];
        const rest = chunk[n..];
        const pos = self.omitted % tail.len;
        const first = @min(rest.len, tail.len - pos);
        @memcpy(tail[pos..][0..first], rest[0..first]);
        @memcpy(tail[0 .. rest.len - first], rest[first..]);
        self.omitted += rest.len;
    }

    fn finish(self: *Capture, gpa: std.mem.Allocator) ![]u8 {
        if (self.omitted > 0) {
            const tail = self.bytes.items[capture_bytes / 2 ..];
            std.mem.rotate(u8, tail, self.omitted % tail.len);
        }
        return self.bytes.toOwnedSlice(gpa);
    }
};

/// The child remains unreaped while either pipe is open. This pins its PID
/// (also the process group ID) even if a descendant outlives the shell.
fn collect(
    gpa: std.mem.Allocator,
    io: Io,
    child: std.process.Child,
    deadline: Io.Clock.Timestamp,
    output: *[2]Capture,
    opts: Options,
) !i32 {
    const limits = [2]usize{ opts.stdout_limit, opts.stderr_limit };
    var remaining_bytes: usize = total_limit;
    var fds = [_]posix.pollfd{
        .{ .fd = child.stdout.?.handle, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = child.stderr.?.handle, .events = posix.POLL.IN, .revents = 0 },
    };
    var buf: [8192]u8 = undefined;
    while (true) {
        try io.checkCancel();
        try proc.checkCancel(opts.cancellation);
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
        for (&fds, output, limits) |*fd, *stream, limit| {
            if (fd.fd < 0 or fd.revents == 0) continue;
            const n = try posix.read(fd.fd, &buf);
            if (n == 0) {
                fd.fd = -1;
                continue;
            }
            if (opts.capture_log) {
                try stream.append(gpa, buf[0..@min(remaining_bytes, n)]);
                if (n > remaining_bytes) return error.OutputLimit;
                remaining_bytes -= n;
            } else {
                if (n > limit - stream.bytes.items.len) return error.StreamTooLong;
                try stream.bytes.appendSlice(gpa, buf[0..n]);
            }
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

test "bash: log capture keeps the first and last MiB across repeated ring wraps" {
    const gpa = std.testing.allocator;
    var capture: Capture = .{};
    defer capture.bytes.deinit(gpa);
    const bytes = try gpa.alloc(u8, 3 * capture_bytes + 71);
    defer gpa.free(bytes);
    for (bytes, 0..) |*b, i| b.* = @intCast(i % 251);
    var pos: usize = 0;
    while (pos < bytes.len) {
        const end = @min(pos + 7919, bytes.len);
        try capture.append(gpa, bytes[pos..end]);
        pos = end;
    }
    const kept = try capture.finish(gpa);
    defer gpa.free(kept);
    const half = capture_bytes / 2;
    try std.testing.expectEqual(bytes.len - capture_bytes, capture.omitted);
    try std.testing.expectEqualSlices(u8, bytes[0..half], kept[0..half]);
    try std.testing.expectEqualSlices(u8, bytes[bytes.len - half ..], kept[half..]);
}

test "bash: agent log ceiling counts both streams and stops runaway output" {
    const gpa = std.testing.allocator;
    const r = try run(gpa, std.testing.io, "head -c 17000000 /dev/zero; head -c 17000000 /dev/zero >&2", .{ .capture_log = true });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expect(r.output_limit_hit and !r.timed_out);
    try std.testing.expectEqual(@as(i32, -1), r.exit_code);
    try std.testing.expectEqual(@as(usize, capture_bytes), r.stdout.len);
    try std.testing.expectEqual(@as(usize, capture_bytes), r.stderr.len);
    try std.testing.expectEqual(@as(usize, total_limit), r.stdout.len + r.stderr.len + r.stdout_omitted + r.stderr_omitted);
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
