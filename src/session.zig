//! Session: bounded conversation history with native tool_calls/tool_call_id
//! support, JSONL persistence, and `--resume` reload.
const std = @import("std");
const llm = @import("llm.zig");
const compressor = @import("compressor.zig");
const jsonio = @import("jsonio.zig");
const recovery = @import("recovery.zig");
const Io = std.Io;

pub const max_session_jsonl_bytes: usize = 10 * 1024 * 1024;
const jsonl_line_buffer_bytes: usize = (1 << 20) + 4096;

pub const Summary = struct {
    id: []const u8,
    mtime_ms: i64,
    message_count: usize,
    first_user_summary: []const u8,
    cwd: ?[]const u8 = null,
};

pub const Loaded = struct {
    id: []const u8,
    messages: []llm.Message,
    cwd: ?[]const u8,
    version: Version,

    pub fn requireCurrentDirectory(self: Loaded, io: Io) !void {
        const origin = self.cwd orelse return error.SessionReloadRequired;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (!std.mem.eql(u8, origin, try currentDirectory(io, &buf))) return error.SessionReloadRequired;
    }
};

pub fn newId(gpa: std.mem.Allocator, io: Io, prefix: []const u8) ![]u8 {
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    return std.fmt.allocPrint(gpa, "{s}-{d}-{x}", .{ prefix, Io.Timestamp.now(io, .real).toMilliseconds(), nonce });
}

fn currentDirectory(io: Io, buf: []u8) ![]const u8 {
    const path = buf[0..try Io.Dir.cwd().realPath(io, buf)];
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidWorkingDirectory;
    return path;
}

const Version = struct {
    inode: Io.File.INode,
    size: u64,
    mtime: Io.Timestamp,

    fn fromStat(st: Io.File.Stat) Version {
        return .{ .inode = st.inode, .size = st.size, .mtime = st.mtime };
    }
};

/// The transcript inode changes on publication and the recovery log exists
/// only while tools are active. Keep a separate, stable lock in private state.
/// Closing the descriptor releases it even on process death. Never unlink it.
pub const Turn = struct {
    state_dir: ?[]const u8 = null,
    file: ?Io.File = null,
    io: Io = undefined,

    pub fn release(self: *Turn) void {
        if (self.file) |f| f.close(self.io);
        self.file = null;
    }

    // Keep recovery's public busy error consistent for both --recover and ack.
    pub fn acquireRecovery(self: *Turn, io: Io, id: []const u8) !void {
        self.acquire(io, id) catch |err| return if (err == error.SessionBusy) error.RecoveryBusy else err;
    }

    pub fn acquire(self: *Turn, io: Io, id: []const u8) !void {
        const state = self.state_dir orelse return; // in-memory session
        if (self.file != null) return;
        if (!isSafeSessionId(id)) return error.InvalidSessionId;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}/{s}.turn.lock", .{ state, id });
        const cwd = Io.Dir.cwd();
        const file = cwd.createFile(io, path, .{
            .exclusive = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = .fromMode(0o600),
        }) catch |err| switch (err) {
            error.WouldBlock => return error.SessionBusy,
            error.PathAlreadyExists => blk: {
                const st = try cwd.statFile(io, path, .{ .follow_symlinks = false });
                if (st.kind != .file or st.nlink != 1) return error.InvalidSessionLock;
                break :blk cwd.openFile(io, path, .{
                    .follow_symlinks = false,
                    .lock = .exclusive,
                    .lock_nonblocking = true,
                }) catch |e| switch (e) {
                    error.WouldBlock => return error.SessionBusy,
                    else => return e,
                };
            },
            else => return err,
        };
        errdefer file.close(io);
        const st = try cwd.statFile(io, path, .{ .follow_symlinks = false });
        if (st.kind != .file or st.nlink != 1 or st.inode != (try file.stat(io)).inode) return error.InvalidSessionLock;
        self.io = io;
        self.file = file;
    }
};

pub const Session = struct {
    id: []const u8,
    messages: std.ArrayList(llm.Message) = .empty,
    archive: std.ArrayList(llm.Message) = .empty,
    active_only: std.ArrayList([]const u8) = .empty,
    context: compressor.Context = .{},
    journal: recovery.Journal = .{},
    needs_reload: bool = false,
    turn: Turn = .{},
    version: ?Version = null,
    origin: ?[]const u8 = null,

    /// An idle UI holds no lock. Reject its stale copy before sending a new
    /// prompt or executing tools if another writer advanced the transcript.
    pub fn beginTurn(self: *Session, io: Io, dir: []const u8) !void {
        if (self.needs_reload) return error.SessionReloadRequired;
        if (self.turn.file != null) return;
        try self.turn.acquire(io, self.id);
        errdefer self.turn.release();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}/{s}.jsonl", .{ dir, self.id });
        const disk: ?Version = if (Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |st|
            Version.fromStat(st)
        else |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (!std.meta.eql(self.version, disk)) {
            self.needs_reload = true;
            return error.SessionReloadRequired;
        }
    }

    pub fn restore(self: *Session, gpa: std.mem.Allocator, saved: Loaded) !void {
        const origin = if (saved.cwd) |d| try gpa.dupe(u8, d) else null;
        if (self.origin) |old| gpa.free(old);
        self.origin = origin;
        self.version = saved.version;
        self.needs_reload = false;
        for (saved.messages) |m| try self.appendMessage(gpa, m);
    }

    // Another process can reconcile the journal as soon as we release it.
    // This in-memory history must never overwrite that newer transcript.
    pub fn interrupt(self: *Session) void {
        if (self.journal.file != null) self.needs_reload = true;
        self.journal.close();
        self.turn.release();
    }

    pub fn init(id: []const u8) Session {
        return .{ .id = id };
    }

    pub fn append(self: *Session, gpa: std.mem.Allocator, role: llm.Role, content: []const u8) !void {
        return self.appendMessage(gpa, .{ .role = role, .content = content });
    }

    pub fn appendToolResult(self: *Session, gpa: std.mem.Allocator, tool_call_id: []const u8, content: []const u8) !void {
        return self.appendMessage(gpa, .{
            .role = .tool,
            .content = content,
            .tool_call_id = tool_call_id,
        });
    }

    pub fn appendAssistantToolCalls(
        self: *Session,
        gpa: std.mem.Allocator,
        content: []const u8,
        tool_calls: []const llm.ToolCall,
    ) !void {
        return self.appendMessage(gpa, .{
            .role = .assistant,
            .content = content,
            .tool_calls = tool_calls,
        });
    }

    pub fn appendMessage(self: *Session, gpa: std.mem.Allocator, src: llm.Message) !void {
        const owned_content = try gpa.dupe(u8, src.content);
        errdefer gpa.free(owned_content);

        const owned_call_id: ?[]const u8 = if (src.tool_call_id) |cid| try gpa.dupe(u8, cid) else null;
        errdefer if (owned_call_id) |cid| gpa.free(cid);

        var owned_calls: []llm.ToolCall = &.{};
        if (src.tool_calls.len > 0) {
            owned_calls = try gpa.alloc(llm.ToolCall, src.tool_calls.len);
            var initialized: usize = 0;
            errdefer {
                for (owned_calls[0..initialized]) |tc| {
                    gpa.free(tc.id);
                    gpa.free(tc.name);
                    gpa.free(tc.arguments);
                }
                gpa.free(owned_calls);
            }
            for (src.tool_calls, 0..) |tc, i| {
                owned_calls[i] = .{
                    .id = try gpa.dupe(u8, tc.id),
                    .name = try gpa.dupe(u8, tc.name),
                    .arguments = try gpa.dupe(u8, tc.arguments),
                };
                initialized += 1;
            }
        }

        const m: llm.Message = .{
            .role = src.role,
            .content = owned_content,
            .tool_call_id = owned_call_id,
            .tool_calls = owned_calls,
        };
        // Legacy generated skill lists remain in the immutable archive for
        // stable sequence numbers, but never in the active model view.
        const show = !compressor.oldManifest(m);
        if (show) try self.messages.append(gpa, m);
        errdefer if (show) {
            _ = self.messages.pop();
        };
        try self.archive.append(gpa, m);
        errdefer _ = self.archive.pop();
        try compressor.afterAppend(gpa, self);
    }

    pub fn items(self: *const Session) []const llm.Message {
        return self.messages.items;
    }

    pub fn archiveItems(self: *const Session) []const llm.Message {
        return if (self.archive.items.len != 0) self.archive.items else self.messages.items;
    }

    pub fn count(self: *const Session) usize {
        return self.messages.items.len;
    }

    pub fn last(self: *const Session) ?llm.Message {
        const n = self.messages.items.len;
        return if (n == 0) null else self.messages.items[n - 1];
    }

    pub fn adoptActiveOnly(self: *Session, gpa: std.mem.Allocator, content: []const u8) !void {
        try self.active_only.append(gpa, content);
    }

    pub fn clear(self: *Session, gpa: std.mem.Allocator) void {
        self.journal.close();
        self.turn.release();
        freeArchivedMessages(gpa, self.archive.items);
        for (self.active_only.items) |content| gpa.free(content);
        self.messages.clearRetainingCapacity();
        self.archive.clearRetainingCapacity();
        self.active_only.clearRetainingCapacity();
        self.context = .{};
    }

    pub fn deinit(self: *Session, gpa: std.mem.Allocator) void {
        if (self.origin) |dir| gpa.free(dir);
        self.journal.close();
        self.turn.release();
        freeArchivedMessages(gpa, self.archive.items);
        for (self.active_only.items) |content| gpa.free(content);
        self.messages.deinit(gpa);
        self.archive.deinit(gpa);
        self.active_only.deinit(gpa);
    }

    /// Publish a complete, loadable transcript in a single same-directory rename.
    pub fn persist(self: *Session, io: std.Io, sessions_dir: []const u8) !void {
        try self.publish(io, sessions_dir, self.archiveItems(), true);
    }

    fn publish(self: *Session, io: Io, sessions_dir: []const u8, history: []const llm.Message, replace: bool) !void {
        if (self.needs_reload) return error.SessionReloadRequired;
        errdefer self.interrupt();
        if (!isSafeSessionId(self.id)) return error.InvalidSessionId;
        try self.beginTurn(io, sessions_dir);
        defer self.turn.release();
        try Transcript.validate(history);
        var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&pathbuf, "{s}/{s}.jsonl", .{ sessions_dir, self.id });
        const cwd = std.Io.Dir.cwd();

        // A rename could otherwise silently replace an explicitly read-only file.
        if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |st| {
            if (st.kind != .file) return error.InvalidSessionLog;
            if (st.permissions.readOnly()) return error.AccessDenied;
        } else |err| if (err != error.FileNotFound) return err;

        var pending = try cwd.createFileAtomic(io, path, .{
            .replace = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer pending.deinit(io);
        var buf: [4096]u8 = undefined;
        var fw = pending.file.writer(io, &buf);
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const origin = self.origin orelse try currentDirectory(io, &dir_buf);
        try writeMessagesJsonl(&fw.interface, history, origin);
        try fw.interface.flush();
        if (fw.logicalPos() > max_session_jsonl_bytes) return error.SessionTooLarge;
        try pending.file.sync(io);
        if (self.journal.file == null) try recovery.requireClear(io, sessions_dir, self.id);
        const published = Version.fromStat(try pending.file.stat(io));
        if (replace) try pending.replace(io) else try pending.link(io);
        self.version = published;
        // A crash between these operations leaves a conservative warning.
        // A different session or a stale TUI view cannot clear this run.
        self.journal.remove(sessions_dir, self.id) catch |err| {
            // Publication succeeded. Reporting a failed save invites a retry.
            std.log.err("Transcript saved, recovery cleanup failed ({s}). Inspect with scoot recover show {s}", .{ @errorName(err), self.id });
        };
    }
};

/// Read a completed archive under its turn lock. A fork belongs to the
/// caller's directory even when the explicitly selected source is legacy or
/// from another directory. Only transcript messages cross the boundary.
pub fn fork(arena: std.mem.Allocator, io: Io, dir: []const u8, state_dir: []const u8, id: []const u8, current: ?*const Session) !Loaded {
    var turn = Turn{ .state_dir = state_dir };
    defer turn.release();
    try turn.acquire(io, id);
    try recovery.requireClear(io, dir, id);
    const saved = try loadById(arena, io, dir, id);
    // An idle TUI may have a newer unsaved tail or an older disk version.
    if (current) |s| {
        if (s.needs_reload or !std.meta.eql(s.version, @as(?Version, saved.version)) or
            s.archiveItems().len != saved.messages.len) return error.SessionReloadRequired;
    }
    var branch = Session.init(try newId(arena, io, "fork"));
    branch.turn.state_dir = state_dir;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    branch.origin = try arena.dupe(u8, try currentDirectory(io, &buf));
    try branch.publish(io, dir, saved.messages, false);
    return .{ .id = branch.id, .messages = saved.messages, .cwd = branch.origin, .version = branch.version.? };
}

// Scoot records one result per call in dispatch order. Compaction and
// context replay rely on that order. A later batch may reuse the same IDs.
const Transcript = struct {
    pending: []const llm.ToolCall = &.{},
    complete: bool = false,

    fn accept(self: *Transcript, msg: llm.Message) !void {
        self.complete = msg.role == .assistant and msg.tool_calls.len == 0;
        if (self.pending.len > 0) {
            const id = msg.tool_call_id orelse return error.InvalidSessionLog;
            if (msg.role != .tool or msg.tool_calls.len != 0 or !std.mem.eql(u8, id, self.pending[0].id))
                return error.InvalidSessionLog;
            self.pending = self.pending[1..];
            return;
        }
        if (msg.role == .tool or msg.tool_call_id != null) return error.InvalidSessionLog;
        const calls = msg.tool_calls;
        if (calls.len == 0) return;
        if (msg.role != .assistant or calls.len > llm.max_tool_calls) return error.InvalidSessionLog;
        for (calls, 0..) |call, i| {
            if (call.id.len == 0 or call.name.len == 0 or llm.hasCallId(calls[0..i], call.id))
                return error.InvalidSessionLog;
        }
        self.pending = calls;
    }

    fn validate(messages: []const llm.Message) !void {
        var check: Transcript = .{};
        for (messages) |msg| try check.accept(msg);
        if (!check.complete) return error.InvalidSessionLog;
    }
};

fn freeArchivedMessages(gpa: std.mem.Allocator, items: []const llm.Message) void {
    for (items) |m| {
        gpa.free(m.content);
        if (m.tool_call_id) |cid| gpa.free(cid);
        if (m.tool_calls.len > 0) {
            for (m.tool_calls) |tc| {
                gpa.free(tc.id);
                gpa.free(tc.name);
                gpa.free(tc.arguments);
            }
            gpa.free(m.tool_calls);
        }
    }
}

pub fn list(arena: std.mem.Allocator, io: std.Io, sessions_dir: []const u8) ![]Summary {
    var summaries: std.ArrayList(Summary) = .empty;
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, sessions_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return summaries.items,
        else => return err,
    };
    defer dir.close(io);

    // Reuse storage across logs and release parsed tool arguments after each row.
    const buf = try std.heap.page_allocator.alloc(u8, jsonl_line_buffer_bytes);
    defer std.heap.page_allocator.free(buf);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const is_file = switch (entry.kind) {
            .file => true,
            .unknown => blk: {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => break :blk false,
                    else => return err,
                };
                break :blk st.kind == .file;
            },
            else => false,
        };
        if (!is_file) continue;

        const id_part = entry.name[0 .. entry.name.len - ".jsonl".len];
        if (!isSafeSessionId(id_part)) continue;
        const full = try std.fs.path.join(arena, &.{ sessions_dir, entry.name });
        // Do not silently select an older session on an I/O or allocation failure.
        const summary = summarizeFile(arena, io, full, id_part, buf, &scratch) catch |err| switch (err) {
            error.FileNotFound, error.InvalidSessionLog, error.SessionTooLarge => continue,
            else => return err,
        };
        try summaries.append(arena, summary);
    }

    std.sort.heap(Summary, summaries.items, {}, summaryRecentFirst);
    return summaries.items;
}

pub fn latestSessionId(arena: std.mem.Allocator, io: std.Io, sessions_dir: []const u8) !?[]const u8 {
    const all = try list(arena, io, sessions_dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const here = try currentDirectory(io, &buf);
    for (all) |item| {
        const origin = item.cwd orelse continue;
        if (std.mem.eql(u8, origin, here)) return item.id;
    }
    return null;
}

pub fn loadById(arena: std.mem.Allocator, io: std.Io, sessions_dir: []const u8, id: []const u8) !Loaded {
    if (!isSafeSessionId(id)) return error.InvalidSessionId;
    const path = try std.fmt.allocPrint(arena, "{s}/{s}.jsonl", .{ sessions_dir, id });
    var file = std.Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.SessionNotFound,
        else => return err,
    };

    defer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file) return error.InvalidSessionLog;
    var reader = file.reader(io, &.{});
    const bytes = try reader.interface.allocRemaining(arena, .limited(max_session_jsonl_bytes));
    if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') return error.InvalidSessionLog;

    var origin: ?[]const u8 = null;
    var messages: std.ArrayList(llm.Message) = .empty;
    var it = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;
        try messages.append(arena, try parseMessageLine(arena, line, if (messages.items.len == 0) &origin else null));
    }

    try Transcript.validate(messages.items);
    return .{
        .id = try arena.dupe(u8, id),
        .messages = messages.items,
        .cwd = origin,
        .version = Version.fromStat(st),
    };
}

/// Local metadata lives only on the first archive row, never in llm.Message.
pub fn writeMessagesJsonl(w: *std.Io.Writer, messages: []const llm.Message, origin: ?[]const u8) !void {
    for (messages, 0..) |m, i| {
        try writeMessageJson(w, m, if (i == 0) origin else null);
        try w.writeByte('\n');
    }
}

fn writeMessageJson(w: *std.Io.Writer, m: llm.Message, origin: ?[]const u8) !void {
    try w.writeAll("{\"role\":\"");
    try w.writeAll(@tagName(m.role));
    try w.writeAll("\",\"content\":");
    try jsonio.writeString(w, m.content);
    if (origin) |dir| {
        try w.writeAll(",\"cwd\":");
        try jsonio.writeString(w, dir);
    }
    if (m.tool_call_id) |cid| {
        try w.writeAll(",\"tool_call_id\":");
        try jsonio.writeString(w, cid);
    }
    if (m.tool_calls.len > 0) {
        try w.writeAll(",\"tool_calls\":[");
        for (m.tool_calls, 0..) |tc, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"id\":");
            try jsonio.writeString(w, tc.id);
            try w.writeAll(",\"name\":");
            try jsonio.writeString(w, tc.name);
            try w.writeAll(",\"arguments\":");
            try jsonio.writeString(w, tc.arguments);
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    try w.writeByte('}');
}

fn summarizeFile(arena: std.mem.Allocator, io: Io, path: []const u8, id: []const u8, buf: []u8, scratch: *std.heap.ArenaAllocator) !Summary {
    var file = try Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    const st = try file.stat(io);
    var fr = file.reader(io, buf);

    if (st.size > max_session_jsonl_bytes) return error.SessionTooLarge;
    var check: Transcript = .{};
    // Keep the parsed call row alive while checking each receipt. Bound
    // temporary storage to one call row and one result even for long batches.
    var receipt = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer receipt.deinit();
    defer _ = scratch.reset(.{ .retain_with_limit = buf.len });
    var count: usize = 0;
    var origin: ?[]const u8 = null;
    var first_user_summary: []const u8 = "";
    while (true) {
        const row = if (check.pending.len == 0) scratch else &receipt;
        _ = row.reset(.{ .retain_with_limit = buf.len });
        const raw_line = try readJsonLine(&fr.interface, row.allocator(), @intCast(st.size)) orelse break;
        if (fr.logicalPos() > max_session_jsonl_bytes) return error.SessionTooLarge;
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;
        const msg = try parseMessageLine(row.allocator(), line, if (count == 0) &origin else null);
        try check.accept(msg);
        // The parsed string may borrow from the reader's refillable buffer.
        if (count == 0) {
            if (origin) |path_value| origin = try arena.dupe(u8, path_value);
        }
        count += 1;
        if (first_user_summary.len == 0 and msg.role == .user) {
            first_user_summary = try summarizeContent(arena, msg.content);
        }
    }
    if (!check.complete) return error.InvalidSessionLog;
    return .{
        .id = try arena.dupe(u8, id),
        .mtime_ms = st.mtime.toMilliseconds(),
        .message_count = count,
        .first_user_summary = first_user_summary,
        .cwd = origin,
    };
}

fn parseMessageLine(arena: std.mem.Allocator, line: []const u8, origin: ?*?[]const u8) !llm.Message {
    const RawCall = struct {
        id: []const u8,
        name: []const u8,
        arguments: []const u8 = "{}",
    };
    const Raw = struct {
        cwd: ?[]const u8 = null,
        role: []const u8,
        content: []const u8 = "",
        tool_call_id: ?[]const u8 = null,
        tool_calls: []const RawCall = &.{},
    };
    const parsed = std.json.parseFromSliceLeaky(Raw, arena, line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidSessionLog,
    };
    if (origin) |dir| dir.* = parsed.cwd;
    const role = std.meta.stringToEnum(llm.Role, parsed.role) orelse return error.InvalidSessionLog;
    var calls: []llm.ToolCall = &.{};
    if (parsed.tool_calls.len > llm.max_tool_calls) return error.InvalidSessionLog;
    if (parsed.tool_calls.len > 0) {
        calls = try arena.alloc(llm.ToolCall, parsed.tool_calls.len);
        for (parsed.tool_calls, 0..) |rc, i| {
            calls[i] = .{
                .id = try arena.dupe(u8, rc.id),
                .name = try arena.dupe(u8, rc.name),
                .arguments = try arena.dupe(u8, rc.arguments),
            };
        }
    }
    return .{
        .role = role,
        .content = try arena.dupe(u8, parsed.content),
        .tool_call_id = if (parsed.tool_call_id) |cid| try arena.dupe(u8, cid) else null,
        .tool_calls = calls,
    };
}

fn summarizeContent(arena: std.mem.Allocator, content: []const u8) ![]const u8 {
    const max_bytes = 120;
    var out: std.ArrayList(u8) = .empty;
    var last_space = false;
    for (content, 0..) |c, i| {
        const is_space = c == ' ' or c == '\t' or c == '\r' or c == '\n';
        if (is_space) {
            if (out.items.len == 0 or last_space) continue;
            try out.append(arena, ' ');
            last_space = true;
        } else {
            try out.append(arena, c);
            last_space = false;
        }
        if (out.items.len == max_bytes and i + 1 < content.len) {
            while (!std.unicode.utf8ValidateSlice(out.items)) _ = out.pop();
            try out.appendSlice(arena, "...");
            break;
        }
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
    return out.items;
}

pub fn isSafeSessionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    return std.mem.indexOfAny(u8, id, "/\\\x00") == null;
}

fn readJsonLine(in: *Io.Reader, scratch: std.mem.Allocator, file_size: usize) !?[]const u8 {
    const line = in.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.StreamTooLong => {
            // Only a row larger than the shared read buffer needs extra storage.
            // The file's checked size bounds the entire row, including its newline.
            var row = Io.Writer.fixed(try scratch.alloc(u8, file_size));
            _ = in.streamDelimiter(&row, '\n') catch |e| switch (e) {
                error.EndOfStream => return error.InvalidSessionLog,
                error.WriteFailed => return error.SessionTooLarge,
                else => return e,
            };
            in.toss(1);
            return row.buffered();
        },
        error.EndOfStream => {
            if (in.bufferedLen() != 0) return error.InvalidSessionLog;
            return null;
        },
        else => return err,
    };
    return std.mem.trimEnd(u8, line, "\r\n");
}

fn summaryRecentFirst(_: void, a: Summary, b: Summary) bool {
    if (a.mtime_ms == b.mtime_ms) return std.mem.lessThan(u8, a.id, b.id);
    return a.mtime_ms > b.mtime_ms;
}

test "session: round-trips tool_calls and tool_call_id through JSONL" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/scoot_session_toolcalls_test";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);

    var s = Session.init("s1");
    defer s.deinit(gpa);
    try s.append(gpa, .user, "check pwd");
    try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "call_1", .name = "bash", .arguments = "{\"command\":\"pwd\"}" }});
    try s.appendToolResult(gpa, "call_1", "/tmp");
    try s.append(gpa, .assistant, "You are in /tmp.");
    try s.persist(io, dir);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const loaded = try loadById(arena_state.allocator(), io, dir, "s1");
    try std.testing.expectEqual(@as(usize, 4), loaded.messages.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.messages[1].tool_calls.len);
    try std.testing.expectEqualStrings("bash", loaded.messages[1].tool_calls[0].name);
    try std.testing.expectEqualStrings("call_1", loaded.messages[2].tool_call_id.?);
}

test "session: validate ordered tool receipts within each batch" {
    const a: llm.ToolCall = .{ .name = "file_read", .arguments = "{}", .id = "a" };
    const b: llm.ToolCall = .{ .name = "file_read", .arguments = "{}", .id = "b" };
    const batch: llm.Message = .{ .role = .assistant, .content = "", .tool_calls = &.{ a, b } };
    const first: llm.Message = .{ .role = .tool, .content = "error", .tool_call_id = "a" };
    const second: llm.Message = .{ .role = .tool, .content = "", .tool_call_id = "b" };
    const answer: llm.Message = .{ .role = .assistant, .content = "done" };
    try Transcript.validate(&.{ batch, first, second, batch, first, second, answer });

    const invalid = [_][]const llm.Message{
        &.{ batch, answer },
        &.{ batch, first, answer },
        &.{ batch, first, first, answer },
        &.{ batch, second, first, answer },
        &.{ batch, first, second, first, answer },
        &.{ first, answer },
        &.{ batch, .{ .role = .tool, .content = "" }, second, answer },
        &.{ batch, first, .{ .role = .user, .content = "", .tool_call_id = "b" }, answer },
        &.{.{ .role = .assistant, .content = "done", .tool_call_id = "a" }},
        &.{ .{ .role = .user, .content = "", .tool_calls = &.{a} }, first, answer },
        &.{ .{ .role = .assistant, .content = "", .tool_calls = &.{ a, a } }, first, first, answer },
    };
    for (invalid) |rows| try std.testing.expectError(error.InvalidSessionLog, Transcript.validate(rows));
}

test "session: ignore empty, torn, and tool-only tails when choosing a session" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user = "{\"role\":\"user\",\"content\":\"hello\"}\n";
    const answer = "{\"role\":\"assistant\",\"content\":\"ok\"}";
    const invalid = [_][]const u8{
        "",
        " \n",
        user,
        user ++ answer,
        user ++ "{\"role\":\"assistant\"\n",
        user ++ "{\"role\":\"assistant\",\"tool_calls\":[{\"name\":\"read\",\"id\":\"1\"}]}\n",
    };
    for (invalid) |data| {
        try tmp.dir.writeFile(io, .{ .sub_path = "bad.jsonl", .data = data });
        try std.testing.expectError(error.InvalidSessionLog, loadById(a, io, dir, "bad"));
        try std.testing.expectError(error.InvalidSessionLog, fork(a, io, dir, dir, "bad", null));
        try std.testing.expectEqual(@as(?[]const u8, null), try latestSessionId(a, io, dir));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.jsonl", .data = user ++ answer ++ "\n" });
    try std.testing.expectEqual(@as(?[]const u8, null), try latestSessionId(a, io, dir));
    const legacy = try loadById(a, io, dir, "ok");
    var resumed = Session.init(legacy.id);
    defer resumed.deinit(a);
    try resumed.restore(a, legacy);
    try resumed.persist(io, dir);
    try std.testing.expectEqualStrings("ok", (try latestSessionId(a, io, dir)).?);
}

test "session: list and continue support long tool arguments and replies without accepting torn rows" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const large = try a.alloc(u8, jsonl_line_buffer_bytes + 1);
    @memset(large, 'x');

    var sess = Session.init("large");
    defer sess.deinit(a);
    try sess.append(a, .user, "query");
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"f\",\"content\":\"{s}\"}}", .{large});
    // The first result refills the reader before we validate the second ID.
    try sess.appendAssistantToolCalls(a, "", &.{
        .{ .id = "read", .name = "file_read", .arguments = "{}" },
        .{ .id = "写入", .name = "file_write", .arguments = args },
    });
    try sess.appendToolResult(a, "read", large);
    try sess.appendToolResult(a, "写入", "ok");
    try sess.append(a, .assistant, large);
    try sess.persist(io, dir);
    const stored = try loadById(a, io, dir, sess.id);
    try std.testing.expectEqualStrings(args, stored.messages[1].tool_calls[1].arguments);
    try std.testing.expectEqualStrings(large, stored.messages[2].content);
    try std.testing.expectEqualStrings(large, stored.messages[4].content);
    const entries = try list(a, io, dir);
    try std.testing.expectEqual(1, entries.len);
    try std.testing.expectEqual(5, entries[0].message_count);
    try std.testing.expectEqualStrings("query", entries[0].first_user_summary);
    try std.testing.expectEqualStrings(sess.id, (try latestSessionId(a, io, dir)).?);

    const torn = try std.fmt.allocPrint(a, "{{\"role\":\"assistant\",\"content\":\"{s}\"}}", .{large});
    try tmp.dir.writeFile(io, .{ .sub_path = "large.jsonl", .data = torn });
    try std.testing.expectEqual(0, (try list(a, io, dir)).len);
}

test "session: allocation failures are distinct from malformed logs" {
    try std.testing.expectError(error.OutOfMemory, parseMessageLine(std.testing.failing_allocator, "{\"role\":\"user\",\"content\":\"a\\nb\"}", null));
}

test "session: keep complete UTF-8 characters at the title boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix: [118]u8 = @splat('x');
    try std.testing.expectEqualStrings(prefix ++ "...", try summarizeContent(a, prefix ++ "中文"));
    try std.testing.expectEqualStrings(prefix[0..117] ++ "好", try summarizeContent(a, prefix[0..117] ++ "好"));
    try std.testing.expectEqualStrings(prefix ++ "...", try summarizeContent(a, prefix ++ "🐛!"));
}

test "session: oversize writes preserve the previous transcript and clean up staging files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const gpa = std.testing.allocator;
    var sess = Session.init("keep");
    defer sess.deinit(gpa);
    try sess.append(gpa, .user, "hello");
    try sess.append(gpa, .assistant, "saved");
    try sess.persist(io, dir);

    try sess.append(gpa, .user, "next");
    try std.testing.expectError(error.InvalidSessionLog, sess.persist(io, dir));
    const huge = try gpa.alloc(u8, max_session_jsonl_bytes);
    defer gpa.free(huge);
    @memset(huge, 'x');
    try sess.append(gpa, .assistant, huge);
    try std.testing.expectError(error.SessionTooLarge, sess.persist(io, dir));

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const saved = try loadById(arena.allocator(), io, dir, "keep");
    try std.testing.expectEqual(@as(usize, 2), saved.messages.len);
    try std.testing.expectEqualStrings("saved", saved.messages[1].content);
    var it = tmp.dir.iterate();
    try std.testing.expectEqualStrings("keep.jsonl", (try it.next(io)).?.name);
    try std.testing.expect((try it.next(io)) == null);
}

test "session: stale interactive history cannot overwrite an external recovery" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];

    var stale = Session.init("cli-1");
    defer stale.deinit(gpa);
    var item: recovery.Entry = .{ .session_id = stale.id, .turn = 1, .tool = "bash", .call_id = "c0", .may_write = true };
    try stale.journal.begin(io, dir, &item);
    try std.testing.expectError(error.InvalidSessionLog, stale.persist(io, dir));
    try std.testing.expect(stale.needs_reload);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var other = Session.init(stale.id);
    defer other.deinit(gpa);
    _ = try other.journal.read(a, io, dir, stale.id, .recover);
    try other.append(gpa, .user, "verified");
    try other.append(gpa, .assistant, "reconciled");
    try other.persist(io, dir);

    stale.clear(gpa);
    try stale.append(gpa, .assistant, "stale reply");
    try std.testing.expectError(error.SessionReloadRequired, stale.persist(io, dir));
    const loaded = try loadById(a, io, dir, stale.id);
    try std.testing.expectEqualStrings("reconciled", loaded.messages[1].content);
}

test "session: turn lock serializes writers and an idle copy must reload after publish" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var live = Session.init("shared");
    defer live.deinit(gpa);
    live.turn.state_dir = dir;
    try live.append(gpa, .assistant, "first");
    try live.persist(io, dir);

    var stale = Session.init(live.id);
    defer stale.deinit(gpa);
    stale.turn.state_dir = dir;
    try stale.restore(gpa, try loadById(arena.allocator(), io, dir, live.id));
    try live.beginTurn(io, dir);
    try std.testing.expectError(error.SessionBusy, stale.beginTurn(io, dir));
    try std.testing.expectError(error.SessionBusy, fork(arena.allocator(), io, dir, dir, live.id, null));
    try live.append(gpa, .assistant, "second");
    try live.persist(io, dir);
    try std.testing.expectError(error.SessionReloadRequired, fork(arena.allocator(), io, dir, dir, stale.id, &stale));
    try std.testing.expectError(error.SessionReloadRequired, stale.beginTurn(io, dir));
    try std.testing.expect(stale.turn.file == null);
    try live.beginTurn(io, dir);
}

test "session: fork republishes only saved history under a fresh id, never replacing the source" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const legacy =
        \\{"role":"user","content":"original"}
        \\{"role":"assistant","content":"ok"}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "source.jsonl", .data = legacy });
    const source = try loadById(a, io, dir, "source");
    var current = Session.init(source.id);
    defer current.deinit(gpa);
    current.turn.state_dir = dir;
    try current.restore(gpa, source);
    // Even if a destination appears after the version check, publication must fail.
    try std.testing.expectError(error.PathAlreadyExists, current.publish(io, dir, source.messages, false));
    const branch = try fork(a, io, dir, dir, source.id, &current);
    try branch.requireCurrentDirectory(io);
    try std.testing.expect(!std.mem.eql(u8, source.id, branch.id));
    try std.testing.expectEqualStrings(branch.id, (try latestSessionId(a, io, dir)).?);
    var resumed = Session.init(branch.id);
    defer resumed.deinit(gpa);
    resumed.turn.state_dir = dir;
    try resumed.restore(gpa, branch);
    try resumed.append(gpa, .user, "next");
    try resumed.append(gpa, .assistant, "fork only");
    try resumed.persist(io, dir);
    const saved = try loadById(a, io, dir, branch.id);
    try std.testing.expectEqualStrings("original", saved.messages[0].content);
    try std.testing.expectEqualStrings("fork only", saved.messages[3].content);
    const original = try loadById(a, io, dir, source.id);
    try std.testing.expectEqual(source.version, original.version);
    try std.testing.expect(original.cwd == null);

    try current.append(gpa, .user, "unsaved");
    try std.testing.expectError(error.SessionReloadRequired, fork(a, io, dir, dir, current.id, &current));
    try tmp.dir.writeFile(io, .{ .sub_path = "source.pending", .data = "" });
    try std.testing.expectError(error.RecoveryRequired, fork(a, io, dir, dir, current.id, null));
}

test "session: reject a symlink in place of a stable turn lock" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.symLink(io, "other", "shared.turn.lock", .{});
    var turn = Turn{ .state_dir = dir };
    defer turn.release();
    try std.testing.expectError(error.InvalidSessionLock, turn.acquire(io, "shared"));
}
