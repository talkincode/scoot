//! A short preview goes into the transcript. Only clipped results get a
//! private, session-scoped copy. Rotating a slot invalidates its previous ID.
const std = @import("std");
const obs = @import("obs.zig");
const secret = @import("secret.zig");
const session = @import("session.zig");
const tools = @import("tools/tools.zig");

const Allocator = std.mem.Allocator;
const slots = 8;
const max_body = tools.bash.capture_bytes;
const id_bytes = 17;
const max_age_s = 7 * 24 * 3600;
const stderr_mark = "--- stderr ---\n";

pub const RecallArgs = struct {
    query: ?[]const u8 = null,
    seq: ?usize = null,
    context: ?usize = null,
    limit: ?usize = null,
    output_id: ?[]const u8 = null,
    offset: ?usize = null,
};

pub const Log = struct {
    io: std.Io,
    sessions_dir: ?[]const u8,
    session_id: []const u8,
    secrets: []const []const u8 = &.{},
    env: ?*const std.process.Environ.Map = null,
    /// Optional byte ceiling, independent of the per-tool token estimate.
    recall_budget: usize = 0,

    fn open(self: Log, arena: Allocator, create: bool) !std.Io.Dir {
        const path = self.sessions_dir orelse return error.OutputUnavailable;
        if (!session.isSafeSessionId(self.session_id) or std.mem.indexOfScalar(u8, self.session_id, 0) != null)
            return error.InvalidSessionId;
        const dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .follow_symlinks = false });
        defer dir.close(self.io);
        const name = try std.fmt.allocPrint(arena, "{s}.outputs", .{self.session_id});
        if (create) dir.createDir(self.io, name, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        return dir.openDir(self.io, name, .{ .follow_symlinks = false });
    }

    fn save(self: Log, arena: Allocator, out: []const u8, err: []const u8) ![id_bytes]u8 {
        if (out.len + err.len > max_body) return error.StreamTooLong;
        const dir = try self.open(arena, true);
        defer dir.close(self.io);
        const now = std.Io.Timestamp.now(self.io, .real).toSeconds();
        var oldest: i96 = std.math.maxInt(i96);
        var slot: u8 = '0';
        for (0..slots) |i| {
            const name = [_]u8{'0' + @as(u8, @intCast(i))};
            const stat = dir.statFile(self.io, &name, .{ .follow_symlinks = false }) catch |e| switch (e) {
                error.FileNotFound => {
                    oldest = std.math.minInt(i96);
                    slot = name[0];
                    continue;
                },
                else => return e,
            };
            if (stat.kind != .file) return error.InvalidOutput;
            if (now - stat.mtime.toSeconds() > max_age_s) {
                try dir.deleteFile(self.io, &name);
                oldest = std.math.minInt(i96);
                slot = name[0];
            } else if (stat.mtime.nanoseconds < oldest) {
                oldest = stat.mtime.nanoseconds;
                slot = name[0];
            }
        }

        var nonce: [8]u8 = undefined;
        self.io.random(&nonce);
        const id = [_]u8{slot} ++ std.fmt.bytesToHex(nonce, .lower);
        var pending = try dir.createFileAtomic(self.io, id[0..1], .{ .replace = true, .permissions = .fromMode(0o600) });
        defer pending.deinit(self.io);
        var buf: [4096]u8 = undefined;
        var writer = pending.file.writer(self.io, &buf);
        const w = &writer.interface;
        // Bind the exact session ID too, including on case-insensitive filesystems.
        try w.writeAll(&id);
        try w.writeAll(self.session_id);
        try w.writeByte('\n');
        try w.writeAll(out);
        if (err.len > 0) {
            if (out.len > 0 and out[out.len - 1] != '\n') try w.writeByte('\n');
            try w.writeAll(stderr_mark);
            try w.writeAll(err);
        }
        try w.flush();
        try pending.replace(self.io);
        return id;
    }

    fn load(self: Log, arena: Allocator, id: []const u8) ![]const u8 {
        if (id.len != id_bytes or id[0] < '0' or id[0] >= '0' + slots) return error.InvalidOutputId;
        for (id[1..]) |c| if (!std.ascii.isHex(c)) return error.InvalidOutputId;
        const dir = try self.open(arena, false);
        defer dir.close(self.io);
        // Never put arbitrary model-provided paths into a filesystem call.
        const name = id[0..1];
        if ((try dir.statFile(self.io, name, .{ .follow_symlinks = false })).kind != .file) return error.InvalidOutput;
        const file = try dir.openFile(self.io, name, .{ .follow_symlinks = false });
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        const max_bytes = max_body + 256; // Includes ID, session and stream labels.
        if (stat.kind != .file or stat.nlink != 1 or stat.size > max_bytes) return error.InvalidOutput;
        if (std.Io.Timestamp.now(self.io, .real).toSeconds() - stat.mtime.toSeconds() > max_age_s)
            return error.OutputExpired;
        var reader = file.reader(self.io, &.{});
        const raw = try reader.interface.allocRemaining(arena, .limited(max_bytes));
        const end = id.len + self.session_id.len;
        if (raw.len <= end or raw[end] != '\n' or !std.mem.eql(u8, raw[0..id.len], id) or
            !std.mem.eql(u8, raw[id.len..end], self.session_id)) return error.OutputExpired;
        return raw[end + 1 ..];
    }

    fn reference(self: Log, arena: Allocator, out: []const u8, err: []const u8) ![]const u8 {
        // A cache failure must never look like a failed command or cause a replay.
        const id = self.save(arena, out, err) catch return "[truncated; full output unavailable]";
        return std.fmt.allocPrint(arena, "[recall output_id={s}]", .{&id});
    }

    /// Preserve whitespace and line breaks in HTTP, MCP and file data.
    pub fn previewText(self: Log, arena: Allocator, text: []const u8, max_tokens: usize) ![]const u8 {
        const env_values = if (self.env) |env| try secret.collectSecretEnvValues(arena, env, &.{}) else &.{};
        const safe = try clean(arena, text, self.secrets, env_values);
        // Preserve each tool's existing token budget, with space for the omission marker.
        const ceiling = if (max_tokens == 0) 10000 else @min(max_body, max_tokens *| 4 +| 128);
        const cap = if (self.recall_budget == 0) ceiling else @min(self.recall_budget, ceiling);
        if (safe.len <= cap and (max_tokens == 0 or obs.estimateTokens(safe) <= max_tokens)) return safe;
        if (cap < 40) return "..."[0..@min(cap, 3)];
        const marker = try self.reference(arena, safe, "");
        const shown = try preview(arena, safe, max_tokens, cap - marker.len - 1);
        return std.fmt.allocPrint(arena, "{s}\n{s}", .{ marker, shown });
    }

    pub fn format(self: Log, arena: Allocator, r: tools.Result) ![]const u8 {
        const cap = if (self.recall_budget == 0) 10000 else @min(self.recall_budget, 10000);
        var result: std.Io.Writer.Allocating = .init(arena);
        const w = &result.writer;
        if (r.timed_out)
            try w.writeAll("Command timed out and was terminated.")
        else if (r.output_limit_hit)
            try w.writeAll("Command exceeded 32 MiB output limit and was terminated.")
        else
            try w.print("exit_code={d}", .{r.exit_code});
        if (cap < 64) return clippedPrefix(result.written(), cap);
        const env_values = if (self.env) |env| try secret.collectSecretEnvValues(arena, env, &.{}) else &.{};
        var o = try Stream.init(arena, r.stdout, r.stdout_omitted, self.secrets, env_values);
        var e = try Stream.init(arena, r.stderr, r.stderr_omitted, self.secrets, env_values);
        if (r.output_limit_hit or r.timed_out) {
            try o.maskPartialEnd(arena, self.secrets, env_values);
            try e.maskPartialEnd(arena, self.secrets, env_values);
        }
        // Split fairly when both streams grow, lending either unused share to the other.
        const out = try o.fit(arena, @max(max_body / 2, max_body -| e.size()));
        const err = try e.fit(arena, max_body - out.len);
        const missing = o.missing + e.missing;
        if (missing != 0) try w.print(" [{d} bytes omitted from capture]", .{missing});
        const stdout = try obs.collapseBlank(arena, out);
        const stderr = try obs.collapseBlank(arena, err);
        // Reserve space for the reference and both stream labels.
        const available = cap -| (result.written().len + 72);
        const out_cap = if (stderr.len == 0) available else @min(stdout.len, @max(available / 2, available -| stderr.len));
        const a = try preview(arena, stdout, 1500, out_cap);
        const b = try preview(arena, stderr, 800, available - a.len);
        if (missing != 0 or a.ptr != stdout.ptr or b.ptr != stderr.ptr or out.len + err.len > cap) {
            try w.writeByte(' ');
            try w.writeAll(try self.reference(arena, out, err));
        }
        try w.writeByte('\n');
        if (b.len != 0) try w.writeAll("--- stdout ---\n");
        try w.writeAll(a);
        if (b.len != 0) {
            try w.writeAll("\n" ++ stderr_mark);
            try w.writeAll(b);
        }
        return clippedPrefix(result.written(), cap);
    }

    pub fn recallCap(self: Log) usize {
        return if (self.recall_budget == 0) 8192 else @min(self.recall_budget, 8192);
    }

    pub fn recall(self: Log, arena: Allocator, args: RecallArgs) ![]const u8 {
        const id = args.output_id orelse return error.InvalidOutputId;
        const raw = self.load(arena, id) catch return "Invalid, expired or unavailable output_id for this session.";
        const start = args.offset orelse 1;
        const limit = @min(args.limit orelse 80, 200);
        const query = args.query orelse "";
        if (start == 0 or limit == 0) return "Use positive offset and limit.";
        const cap = self.recallCap();
        if (cap < 64) return "..."[0..@min(cap, 3)];
        const context = if (query.len == 0) 0 else @min(args.context orelse 0, 3, (limit - 1) / 2);
        var writer: std.Io.Writer.Allocating = .init(arena);
        const data = if (std.mem.endsWith(u8, raw, "\n")) raw[0 .. raw.len - 1] else raw;
        var lines = std.mem.splitScalar(u8, data, '\n');
        // At most three preceding lines are needed when a match is found.
        var recent: [4][]const u8 = undefined;
        var n: usize = 0;
        var next = start;
        var through: usize = 0;
        var shown: usize = 0;
        while (lines.next()) |line| {
            n += 1;
            if (n < start) continue;
            recent[n % recent.len] = line;
            const hit = std.mem.indexOf(u8, line, query);
            if (hit != null) through = n + context;
            if (n > through) continue;
            next = @max(next, n -| context);
            while (next <= n) : (next += 1) {
                const remaining = cap - writer.written().len;
                if (shown == limit or remaining < 64) {
                    try writer.writer.print("... offset={d}", .{next});
                    return writer.written();
                }
                // Leading context should never crowd out its actual match.
                if (next < n and (remaining < 128 or shown + 1 == limit)) continue;
                const s = recent[next % recent.len];
                const pos = if (next == n) hit orelse 0 else 0;
                const width = @min(3072, remaining - @as(usize, if (next < n) 112 else 48));
                try writer.writer.print("{d}: ", .{next});
                try writeExcerpt(&writer.writer, s, pos, query.len, width);
                shown += 1;
            }
        }
        if (shown == 0) return "No matching output lines.";
        return writer.written();
    }
};

const gap_reserve = 48;
const gap_format = "{s}\n...(omitted middle {d} bytes)\n{s}";

const Stream = struct {
    head: []const u8,
    tail: []const u8 = "",
    missing: usize = 0,

    fn init(arena: Allocator, bytes: []const u8, missing: usize, secrets: []const []const u8, env: []const []const u8) !Stream {
        const end = if (missing == 0) bytes.len else bytes.len / 2;
        const head = try clean(arena, try obs.stripAnsi(arena, bytes[0..end]), secrets, env);
        if (missing == 0) return .{ .head = head };
        const tail = try clean(arena, try obs.stripAnsi(arena, bytes[end..]), secrets, env);

        // A secret may straddle either edge of the discarded middle. Mask full
        // matches first, then drop the longest possible partial match on each
        // side. Never concatenate the raw halves or parse ANSI across the gap.
        var guard: usize = 0;
        for (secrets) |s| guard = @max(guard, s.len -| 1);
        for (env) |s| guard = @max(guard, s.len -| 1);
        const left = clippedPrefix(head, head.len -| guard);
        const right = suffix(tail, tail.len -| guard);
        return .{
            .head = left,
            .tail = right,
            .missing = missing + head.len - left.len + tail.len - right.len,
        };
    }

    // A hard stop can cut the final token mid-write on either pipe. Full
    // matches have already been redacted. Bound comparisons for large values.
    fn maskPartialEnd(self: *Stream, arena: Allocator, secrets: []const []const u8, env: []const []const u8) !void {
        const last = if (self.missing == 0) &self.head else &self.tail;
        const text = last.*;
        var remove: usize = 0;
        for ([_][]const []const u8{ secrets, env }) |values| {
            for (values) |s| {
                if (s.len < 6) continue;
                var n = @min(s.len - 1, text.len);
                while (n > remove) : (n -= 1) {
                    const check = @min(n, 64);
                    if (std.mem.startsWith(u8, text[text.len - n ..], s[0..check])) {
                        remove = n;
                        break;
                    }
                }
            }
        }
        if (remove > 0) last.* = try std.mem.concat(arena, u8, &.{ clippedPrefix(text, text.len - remove), secret.redaction_placeholder });
    }

    fn size(self: Stream) usize {
        return self.head.len + self.tail.len + @as(usize, if (self.missing > 0) gap_reserve else 0);
    }

    fn fit(self: *Stream, arena: Allocator, cap: usize) ![]const u8 {
        if (self.missing == 0 and self.head.len <= cap) return self.head;
        const available = cap - gap_reserve;
        const tail = if (self.missing == 0) self.head else self.tail;
        const left = clippedPrefix(self.head, @max(available / 2, available -| tail.len));
        const right = suffix(tail, available - left.len);
        self.missing += self.head.len + self.tail.len - left.len - right.len;
        return std.fmt.allocPrint(arena, gap_format, .{ left, self.missing, right });
    }
};

pub fn suffix(text: []const u8, cap: usize) []const u8 {
    var start = text.len -| cap;
    while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
    return text[start..];
}

fn clean(arena: Allocator, text: []const u8, secrets: []const []const u8, env: []const []const u8) ![]const u8 {
    const safe = try secret.redactSecretsInText(arena, text, secrets);
    const bytes = try secret.redactSecretsInText(arena, safe, env);
    // Shell commands can emit binary data. Never let a bad byte poison a
    // subsequent JSON request, and leave adjacent valid Unicode intact.
    var fixed: ?[]u8 = null;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] < 0x80) continue;
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        if (n != 0 and i + n <= bytes.len) {
            if (std.unicode.utf8Decode(bytes[i..][0..n])) |_| {
                i += n - 1;
                continue;
            } else |_| {}
        }
        if (fixed == null) fixed = try arena.dupe(u8, bytes);
        fixed.?[i] = '?';
    }
    return fixed orelse bytes;
}

/// Write up to width bytes plus clipping marks and a newline. Keep the
/// entire match when it fits, including when either cut falls inside UTF-8.
pub fn writeExcerpt(w: *std.Io.Writer, text: []const u8, pos: usize, match_len: usize, width: usize) !void {
    var lo = @min(text.len -| width, pos -| ((width -| match_len) / 3));
    // Round the left edge forward so backing up to a codepoint boundary
    // cannot push the end of a long match outside the window.
    while (lo < pos and text[lo] & 0xc0 == 0x80) lo += 1;
    const hi = boundary(text, @min(text.len, lo + width));
    if (lo != 0) try w.writeAll("...");
    try w.writeAll(text[lo..hi]);
    if (hi != text.len) try w.writeAll("...");
    try w.writeByte('\n');
}

fn boundary(text: []const u8, i: usize) usize {
    var end = i;
    while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    return end;
}

fn clippedPrefix(text: []const u8, cap: usize) []const u8 {
    return text[0..boundary(text, @min(text.len, cap))];
}

// Even one minified line can exceed the context window. Keep both ends in
// that case, without splitting a UTF-8 code point.
pub fn preview(arena: Allocator, text: []const u8, tokens: usize, cap: usize) ![]const u8 {
    const short = try obs.truncateTokens(arena, text, tokens);
    if (short.len <= cap and (tokens == 0 or obs.estimateTokens(short) <= tokens +| 32)) return short;
    const limit = @min(cap, text.len, if (tokens == 0) cap else tokens *| 3);
    if (limit <= gap_reserve) return "..."[0..@min(limit, 3)];
    var stream: Stream = .{ .head = text };
    return stream.fit(arena, limit);
}

const testing = std.testing;

fn repeat(comptime bytes: []const u8, comptime count: usize) *const [bytes.len * count]u8 {
    const lines: [count][bytes.len]u8 = @splat(bytes[0..bytes.len].*);
    return @ptrCast(&lines);
}

test "clipped Bash output survives restart, keeps line numbers, and masks secrets in both streams" {
    const io = testing.io;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try temp.dir.realPath(io, &buf)];
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("SERVICE_TOKEN", "private-env");
    const log: Log = .{ .io = io, .sessions_dir = home, .session_id = "one", .secrets = &.{"private-vault"}, .env = &env };
    try testing.expectEqualStrings("exit_code=0\nsmall", try log.format(a, .{ .stdout = "small\n" }));
    try testing.expectError(error.FileNotFound, temp.dir.statFile(io, "one.outputs", .{}));

    const sample = "start private-vault\n" ++ repeat("filler line\n", 498) ++
        "\x1b[31mFAIL\x1b[0m here private-env\n" ++ repeat("filler line\n", 499) ++ "end\n";
    const display = try log.format(a, .{ .stdout = sample, .stderr = "tail private-vault\n", .exit_code = 1 });
    const prefix = "exit_code=1 [recall output_id=";
    try testing.expect(std.mem.startsWith(u8, display, prefix));
    try testing.expect(std.mem.indexOf(u8, display, "private-") == null);
    try testing.expect(std.mem.indexOf(u8, display, "FAIL") == null);
    const id = display[prefix.len..][0..id_bytes];

    const resumed: Log = .{ .io = io, .sessions_dir = home, .session_id = "one" };
    const raw = try resumed.load(a, id);
    try testing.expect(std.mem.indexOf(u8, raw, "private-") == null);
    try testing.expect(std.mem.indexOf(u8, raw, "tail [REDACTED]") != null);
    const dir = try resumed.open(a, false);
    defer dir.close(io);
    const stat = try dir.statFile(io, id[0..1], .{});
    try testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    const found = try resumed.recall(a, .{ .output_id = id, .query = "FAIL", .context = 1 });
    try testing.expectEqualStrings("499: filler line\n500: FAIL here [REDACTED]\n501: filler line\n", found);
    const page = try resumed.recall(a, .{ .output_id = id, .offset = 500, .limit = 2 });
    try testing.expectEqualStrings("500: FAIL here [REDACTED]\n501: filler line\n... offset=502", page);
    const other: Log = .{ .io = io, .sessions_dir = home, .session_id = "two" };
    _ = try other.save(a, "other", "");
    try testing.expectError(error.OutputExpired, other.load(a, id));
    try testing.expectError(error.InvalidOutputId, log.load(a, "../one.outputs/0"));
    const unsafe: Log = .{ .io = io, .sessions_dir = home, .session_id = "../one" };
    try testing.expectError(error.InvalidSessionId, unsafe.load(a, id));
    try temp.dir.symLink(io, "one.outputs", "alias.outputs", .{ .is_directory = true });
    const alias: Log = .{ .io = io, .sessions_dir = home, .session_id = "alias" };
    if (alias.open(a, false)) |linked| {
        linked.close(io);
        return error.FollowedOutputSymlink;
    } else |_| {}
}

test "budgeted single line preview and failed cache never mask a command result" {
    const io = testing.io;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try temp.dir.realPath(io, &buf)];
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const log: Log = .{ .io = io, .sessions_dir = home, .session_id = "one", .recall_budget = 300 };
    const sample = repeat("中文", 2000) ++ "the needle" ++ repeat("测试", 2000);
    const display = try log.format(a, .{ .stdout = sample });
    try testing.expect(display.len <= 300);
    try testing.expect(std.unicode.utf8ValidateSlice(display));
    const id = display["exit_code=0 [recall output_id=".len..][0..id_bytes];
    const hit = try log.recall(a, .{ .output_id = id, .query = "needle" });
    try testing.expect(std.unicode.utf8ValidateSlice(hit));
    try testing.expect(std.mem.indexOf(u8, hit, "the needle") != null);

    const dir = try log.open(a, false);
    defer dir.close(io);
    try dir.deleteFile(io, id[0..1]);
    try dir.symLink(io, "not-a-log", id[0..1], .{});
    try testing.expectError(error.InvalidOutput, log.load(a, id));
    const failed = try log.format(a, .{ .stderr = sample, .exit_code = 23 });
    try testing.expect(std.mem.startsWith(u8, failed, "exit_code=23 [truncated; full output unavailable]"));
    try testing.expectError(error.FileNotFound, dir.statFile(io, "not-a-log", .{}));
}

test "rotating Bash logs rejects stale IDs and purges expired entries" {
    const io = testing.io;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try temp.dir.realPath(io, &buf)];
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const log: Log = .{ .io = io, .sessions_dir = home, .session_id = "one" };
    var ids: [slots][id_bytes]u8 = undefined;
    for (&ids) |*id| id.* = try log.save(a, "original", "");
    for (&ids) |*id| try testing.expectEqualStrings("original", try log.load(a, id));
    const extra = try log.save(a, "new", "");
    for (&ids) |*id| {
        if (id[0] == extra[0]) try testing.expectError(error.OutputExpired, log.load(a, id));
    }
    const dir = try log.open(a, false);
    defer dir.close(io);
    const file = try dir.openFile(io, extra[0..1], .{});
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .zero } });
    try testing.expectError(error.OutputExpired, log.load(a, &extra));
    _ = try log.save(a, "fresh", "");
    try testing.expectError(error.OutputExpired, log.load(a, &extra));
}

test "text previews keep whitespace, replace invalid bytes, and respect tiny byte budgets" {
    const io = testing.io;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try temp.dir.realPath(io, &buf)];
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var log: Log = .{ .io = io, .sessions_dir = home, .session_id = "plain", .secrets = &.{"fake-auth"} };
    const text = "  x \n\n  中\xff文 \t\n\xc0\x80\xed\xa0\x80\xf0";
    try testing.expectEqualStrings("  x \n\n  中?文 \t\n??????", try log.previewText(a, text, 50));
    const within_budget = repeat("0123456789", 1200);
    try testing.expectEqualStrings(within_budget, try log.previewText(a, within_budget, 4000));
    const long = "  x \n\n\n" ++ repeat("中", 2500) ++ "NEEDLE fake-auth" ++ repeat("文", 2500) ++ "\xff\n";
    const clipped = try log.previewText(a, long, 100);
    try testing.expect(std.mem.startsWith(u8, clipped, "[recall output_id="));
    try testing.expect(std.mem.indexOf(u8, clipped, "NEEDLE") == null);
    const id = clipped["[recall output_id=".len..][0..id_bytes];
    const cached = try log.load(a, id);
    try testing.expect(std.mem.startsWith(u8, cached, "  x \n\n\n"));
    try testing.expect(std.mem.endsWith(u8, cached, "?\n"));
    try testing.expect(std.mem.indexOf(u8, cached, "fake-auth") == null);
    for ([_]usize{ 1, 2, 3, 16, 39, 40, 48, 63, 64, 128, 2048 }) |cap| {
        log.recall_budget = cap;
        const found = try log.recall(a, .{ .output_id = id, .query = "NEEDLE" });
        try testing.expect(found.len <= cap);
        try testing.expect(std.unicode.utf8ValidateSlice(found));
        if (cap >= 128) try testing.expect(std.mem.indexOf(u8, found, "NEEDLE") != null);
        const preview_text = try log.previewText(a, long, 1500);
        try testing.expect(preview_text.len <= cap);
        try testing.expect(std.unicode.utf8ValidateSlice(preview_text));
    }
}

test "Bash preview never overflows a tiny budget, even with binary data and two streams" {
    const io = testing.io;
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const output = repeat("\x80", 400) ++ "中间" ++ repeat("abc", 200);
    for ([_]usize{ 1, 5, 31, 63, 64, 65, 96, 97, 112, 116, 130, 144, 180, 800 }) |cap| {
        const log: Log = .{ .io = io, .sessions_dir = null, .session_id = "test", .recall_budget = cap };
        const display = try log.format(a, .{ .stdout = output, .stderr = output, .exit_code = std.math.minInt(i32) });
        try testing.expect(display.len <= cap);
        try testing.expect(std.unicode.utf8ValidateSlice(display));
    }
}

test "Bash cache marks gaps and hides partial secrets along both cut edges" {
    const io = testing.io;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try temp.dir.realPath(io, &buf)];
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("SERVICE_TOKEN", "SENSITIVE-END");
    const log: Log = .{ .io = io, .sessions_dir = home, .session_id = "gap", .secrets = &.{"START-PRIVATE"}, .env = &env };
    // Separate matches cross the beginning and end of the missing middle.
    const head = "start " ++ repeat("a", 100) ++ "START-PRIV";
    const tail = "SITIVE-END" ++ repeat("b", 100) ++ " final";
    try testing.expectEqual(head.len, tail.len);
    const text = try log.format(a, .{
        .stdout = head ++ tail,
        .stdout_omitted = 1234,
        .stderr = "error SENSITIVE-END",
        .exit_code = 7,
    });
    const marker = "[recall output_id=";
    const offset = (std.mem.indexOf(u8, text, marker) orelse return error.MissingId) + marker.len;
    const raw = try log.load(a, text[offset..][0..id_bytes]);
    try testing.expect(std.mem.startsWith(u8, text, "exit_code=7 [1258 bytes omitted from capture]"));
    for ([_][]const u8{ text, raw }) |view| {
        for ([_][]const u8{ "start ", " final", "omitted middle 1258 bytes", "error [REDACTED]" }) |part|
            try testing.expect(std.mem.indexOf(u8, view, part) != null);
        try testing.expect(std.mem.indexOf(u8, view, "SITIVE-END") == null);
        try testing.expect(std.mem.indexOf(u8, view, "START-PRIV") == null);
    }
}

test "Bash cache shares one body budget and keeps both streams' Unicode ends" {
    const io = testing.io;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try temp.dir.realPath(io, &buf)];
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const log: Log = .{ .io = io, .sessions_dir = home, .session_id = "mixed" };
    const bytes = try a.alloc(u8, 1200000);
    var start: usize = 0;
    while (start < bytes.len) : (start += 3) @memcpy(bytes[start..][0..3], "中");
    const out = try std.mem.concat(a, u8, &.{ "out-head", bytes, "out-tail" });
    const err = try std.mem.concat(a, u8, &.{ "err-head", bytes, "err-tail" });
    const display = try log.format(a, .{ .stdout = out, .stderr = err, .exit_code = 19 });
    const marker = "[recall output_id=";
    const offset = (std.mem.indexOf(u8, display, marker) orelse return error.MissingId) + marker.len;
    const raw = try log.load(a, display[offset..][0..id_bytes]);
    try testing.expect(raw.len <= max_body + stderr_mark.len + 1);
    for ([_][]const u8{ display, raw }) |view| {
        try testing.expect(std.unicode.utf8ValidateSlice(view));
        for ([_][]const u8{ "out-head", "out-tail", "err-head", "err-tail", "omitted" }) |part|
            try testing.expect(std.mem.indexOf(u8, view, part) != null);
    }
}

test "Bash hard limits hide a secret prefix at an interrupted write" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const log: Log = .{ .io = testing.io, .sessions_dir = null, .session_id = "cut", .secrets = &.{"private-key"} };
    for ([_]bool{ false, true }) |timeout| {
        const text = try log.format(state.allocator(), .{
            .stdout = "head private-k",
            .stderr = "error private",
            .timed_out = timeout,
            .output_limit_hit = !timeout,
        });
        try testing.expect(std.mem.indexOf(u8, text, "private") == null);
        try testing.expect(std.mem.indexOf(u8, text, "head [REDACTED]") != null);
        try testing.expect(std.mem.indexOf(u8, text, "error [REDACTED]") != null);
    }
}
