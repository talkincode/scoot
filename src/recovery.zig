//! Recovery is separate from completed session JSONL. Only the owner of a
//! locked journal can clear it, and only after publication or explicit ack.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const suffix = ".pending";
const session = @import("session.zig");
const max_bytes = 1024 * 1024;
const max_row = 1024;

pub const Status = enum { unknown, returned, @"error", denied };

/// Deliberately exclude prompts, tool arguments, output and error strings.
/// seq is local and monotonic even when a provider reuses its call IDs.
pub const Entry = struct {
    session_id: []const u8,
    seq: u32 = 0,
    turn: u32,
    ts_ms: i64 = 0,
    tool: []const u8,
    call_id: []const u8,
    may_write: bool,
    status: Status = .unknown,
    bytes: usize = 0,
    code: ?i32 = null,
    total_tokens: u64 = 0,
    compactions: u32 = 0,
};

fn safeId(s: []const u8) bool {
    if (!session.isSafeSessionId(s) or !std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

fn safe(s: []const u8) bool {
    if (s.len == 0 or s.len > 128 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

pub fn identifier(s: []const u8, secrets: []const []const u8, env: []const []const u8) []const u8 {
    if (!safe(s)) return "redacted";
    for ([_][]const []const u8{ secrets, env }) |values| {
        for (values) |v| if (v.len > 0 and std.mem.indexOf(u8, s, v) != null) return "redacted";
    }
    return s;
}

fn path(buf: []u8, dir: []const u8, sid: []const u8) ![]const u8 {
    if (!safeId(sid)) return error.InvalidSessionId;
    return std.fmt.bufPrint(buf, "{s}/{s}" ++ suffix, .{ dir, sid });
}

pub fn requireClear(io: Io, dir: []const u8, sid: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = Io.Dir.cwd().statFile(io, try path(&buf, dir, sid), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    return error.RecoveryRequired;
}

pub const Journal = struct {
    file: ?Io.File = null,
    io: Io = undefined,
    seq: u32 = 0,
    pos: usize = 0,
    recovering: bool = false,

    pub fn close(self: *Journal) void {
        if (self.file) |file| file.close(self.io);
        self.* = .{};
    }

    pub fn begin(self: *Journal, io: Io, dir: []const u8, item: *Entry) !void {
        if (self.file == null) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            self.io = io;
            self.file = Io.Dir.cwd().createFile(io, try path(&buf, dir, item.session_id), .{
                .exclusive = true,
                .lock = .exclusive,
                .lock_nonblocking = true,
                .permissions = .fromMode(0o600),
            }) catch |err| switch (err) {
                error.PathAlreadyExists => return error.RecoveryRequired,
                else => return err,
            };
        }
        // Reserve both rows before allowing any side effect.
        if (self.pos + 2 * max_row > max_bytes) return error.RecoveryLogFull;
        self.seq += 1;
        item.seq = self.seq;
        item.ts_ms = Io.Timestamp.now(io, .real).toMilliseconds();
        try self.append(item.*);
        // The lock is acquired after open on Linux. Do not run a tool
        // against a journal that was unlinked or replaced in the meantime.
        try self.checkOwner(dir, item.session_id);
    }

    pub fn append(self: *Journal, item: Entry) !void {
        var buf: [max_row]u8 = undefined;
        const row = try std.fmt.bufPrint(&buf, "{f}\n", .{std.json.fmt(item, .{})});
        const file = self.file.?;
        try file.writePositionalAll(self.io, row, self.pos);
        try file.sync(self.io);
        self.pos += row.len;
    }

    fn checkOwner(self: *Journal, dir: []const u8, sid: []const u8) !void {
        const file = self.file.?;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const name = try path(&buf, dir, sid);
        const st = try Io.Dir.cwd().statFile(self.io, name, .{ .follow_symlinks = false });
        if (st.kind != .file or st.nlink != 1 or st.inode != (try file.stat(self.io)).inode) return error.InvalidRecoveryLog;
    }

    pub fn remove(self: *Journal, dir: []const u8, sid: []const u8) !void {
        if (self.file == null) return;
        defer self.close();
        try self.checkOwner(dir, sid);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try Io.Dir.cwd().deleteFile(self.io, try path(&buf, dir, sid));
    }

    /// Read a bounded snapshot. Claims for ack or recovery exclude a live
    /// writer. Inspection never takes ownership or changes the file.
    pub fn read(self: *Journal, arena: Allocator, io: Io, dir: []const u8, sid: []const u8, mode: enum { inspect, ack, recover }) ![]const Entry {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const name = try path(&buf, dir, sid);
        const cwd = Io.Dir.cwd();
        const claim = mode != .inspect;
        const st = try cwd.statFile(io, name, .{ .follow_symlinks = false });
        if (st.kind != .file or st.nlink != 1) return error.InvalidRecoveryLog;
        const file = cwd.openFile(io, name, .{
            .follow_symlinks = false,
            .lock = if (claim) .exclusive else .none,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.WouldBlock => return error.RecoveryBusy,
            else => return err,
        };
        self.* = .{ .file = file, .io = io, .recovering = claim };
        errdefer self.close();
        const actual = try file.stat(io);
        if (actual.kind != .file or actual.nlink != 1 or actual.inode != st.inode or actual.size > max_bytes) return error.InvalidRecoveryLog;
        var reader = file.reader(io, &.{});
        const raw = try reader.interface.allocRemaining(arena, .limited(max_bytes));
        // A crash during the very first write cannot have dispatched a
        // tool. Permit explicit cleanup, never synthesize a valid receipt.
        if (mode == .ack and std.mem.indexOfScalar(u8, raw, '\n') == null) return &.{};
        return parse(arena, raw, sid);
    }
};

fn parse(arena: Allocator, raw: []const u8, sid: []const u8) ![]const Entry {
    var entries: std.ArrayList(Entry) = .empty;
    // A torn final receipt leaves the preceding synced intent unknown.
    const last = std.mem.lastIndexOfScalar(u8, raw, '\n') orelse return error.InvalidRecoveryLog;
    var lines = std.mem.splitScalar(u8, raw[0..last], '\n');
    while (lines.next()) |line| {
        if (line.len > max_row) return error.InvalidRecoveryLog;
        const e = std.json.parseFromSliceLeaky(Entry, arena, line, .{}) catch return error.InvalidRecoveryLog;
        if (!std.mem.eql(u8, sid, e.session_id) or !safe(e.call_id) or !safe(e.tool)) return error.InvalidRecoveryLog;
        const prev = entries.getLastOrNull();
        if (prev != null and prev.?.status == .unknown) {
            const p = prev.?;
            if (e.status == .unknown or e.status == .denied or e.seq != p.seq or e.turn != p.turn or e.may_write != p.may_write or
                !std.mem.eql(u8, p.tool, e.tool) or !std.mem.eql(u8, p.call_id, e.call_id)) return error.InvalidRecoveryLog;
            entries.items[entries.items.len - 1] = e;
        } else {
            if (e.seq != entries.items.len + 1 or (e.status != .unknown and e.status != .denied)) return error.InvalidRecoveryLog;
            try entries.append(arena, e);
        }
    }
    return entries.items;
}

pub fn list(io: Io, dir_path: []const u8, out: *Io.Writer) !void {
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (!std.mem.endsWith(u8, e.name, suffix) or (e.kind != .file and e.kind != .unknown)) continue;
        const id = e.name[0 .. e.name.len - suffix.len];
        if (safeId(id)) try out.print("{s}\n", .{id});
    }
}

pub fn summarize(arena: Allocator, items: []const Entry) ![]const u8 {
    var text: Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    try w.print("Interrupted run, {d} calls. Last results below. Unknown means no receipt. Verify effects before repeating work.", .{items.len});
    for (items[items.len -| 12..]) |e| {
        try w.print("\n#{d} {s} {s}", .{ e.seq, e.tool, @tagName(e.status) });
        if (e.code) |code| try w.print(" code={d}", .{code});
    }
    return text.written();
}

test "only a complete matching receipt resolves an unknown tool outcome" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const intent: Entry = .{ .session_id = "s", .seq = 1, .turn = 1, .tool = "bash", .call_id = "c", .may_write = true };
    var receipt = intent;
    receipt.status = .returned;
    receipt.code = 7;
    const pair = try std.fmt.allocPrint(a, "{f}\n{f}\n", .{ std.json.fmt(intent, .{}), std.json.fmt(receipt, .{}) });
    const rows = try parse(a, pair, "s");
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqual(Status.returned, rows[0].status);
    try std.testing.expectEqual(7, rows[0].code.?);
    for ([_]usize{ 1, 12 }) |missing| {
        const torn = try parse(a, pair[0 .. pair.len - missing], "s");
        try std.testing.expectEqual(1, torn.len);
        try std.testing.expectEqual(Status.unknown, torn[0].status);
        try std.testing.expect(torn[0].code == null);
    }
    const Field = enum { session_id, seq, call_id, tool, may_write };
    for (std.enums.values(Field)) |field| {
        var bad = receipt;
        switch (field) {
            .session_id => bad.session_id = "other",
            .seq => bad.seq = 2,
            .call_id => bad.call_id = "other",
            .tool => bad.tool = "file_write",
            .may_write => bad.may_write = false,
        }
        const raw = try std.fmt.allocPrint(a, "{f}\n{f}\n", .{ std.json.fmt(intent, .{}), std.json.fmt(bad, .{}) });
        try std.testing.expectError(error.InvalidRecoveryLog, parse(a, raw, "s"));
    }
}

test "journal identifiers redact embedded credentials and unsafe labels" {
    const secrets = &.{"vault-token"};
    const env = &.{"env-token"};
    const long: [129]u8 = @splat('a');
    for ([_][]const u8{ "call_vault-token_1", "mcp__env-token__tool", "bad\nlabel", &long }) |id|
        try std.testing.expectEqualStrings("redacted", identifier(id, secrets, env));
    try std.testing.expectEqualStrings("call_1", identifier("call_1", secrets, env));
}

test "recovery summary keeps only the latest twelve results and omits provider IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var rows: [13]Entry = undefined;
    for (&rows, 1..) |*row, seq| {
        row.* = .{ .session_id = "sid", .seq = @intCast(seq), .turn = 1, .tool = "bash", .call_id = "private", .may_write = true, .status = .returned };
    }
    rows[12].status = .unknown;
    const summary = try summarize(arena.allocator(), &rows);
    try std.testing.expectEqual(12, std.mem.count(u8, summary, "\n#"));
    try std.testing.expect(std.mem.indexOf(u8, summary, "#1 ") == null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "#13 bash unknown") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "private") == null);
}
