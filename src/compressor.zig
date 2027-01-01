//! Archive-backed, tool-pair-safe context views. Only active messages are
//! shortened. Manual edits are replayable from successful native tool replies.
const std = @import("std");
const llm = @import("llm.zig");
const session = @import("session.zig");
const Message = llm.Message;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    keep_recent: usize,
    target_budget_bytes: ?usize = null,
    on_overflow: bool = false,
    over_budget: bool = false,
    io: ?std.Io = null,
};

pub const Compressor = union(enum) {
    drop: void,
    extractive: void,

    pub fn compact(self: Compressor, gpa: Allocator, sess: *session.Session, opts: Options) !bool {
        return rebuild(gpa, sess, sess.context, opts, self == .extractive);
    }
};

pub const default: Compressor = .{ .extractive = {} };

pub fn fromString(s: []const u8) Compressor {
    if (std.mem.eql(u8, s, "drop")) return .{ .drop = {} };
    return .{ .extractive = {} };
}

pub fn oldManifest(m: Message) bool {
    return m.role == .system and std.mem.startsWith(u8, m.content, @import("skill.zig").manifest_header);
}

pub fn historyBytes(messages: []const Message) usize {
    var bytes: usize = 0;
    for (messages) |m| {
        bytes += m.content.len;
        for (m.tool_calls) |tc| bytes += tc.name.len + tc.arguments.len;
    }
    return bytes;
}

const Range = struct { start: usize, end: usize };

/// All indices refer to the append-only archive, never the active view.
pub const Context = struct {
    group: usize = 0,
    suffix: usize = 0,
    summary: ?usize = null,
    // Only the first group of the retained suffix can have a clipped view.
    // Reconstruct the same previews on a later pin/unpin, never the raw output.
    clip_end: usize = 0,
    clip_limit: usize = 0,
    // Only hard local or provider limits can shorten an older initial goal.
    clip_first: bool = false,
    pins: [4]Range = undefined,
    count: usize = 0,

    fn pinned(self: *const Context, i: usize) bool {
        for (self.pins[0..self.count]) |r| {
            if (i >= r.start and i < r.end) return true;
        }
        return false;
    }

    fn setPin(self: *Context, archive: []const Message, seq: usize) bool {
        if (seq == 0) {
            self.count = 0;
            return true;
        }
        if (seq > self.group) return false;
        const i = seq - 1;
        if (self.pinned(i)) return true;
        if (self.count >= self.pins.len) return false;
        const start = groupStart(archive, i);
        const head = archive[start];
        if (head.role == .system or head.role == .tool) return false;
        const end = start + head.tool_calls.len + 1;
        if (end > self.group or end <= i) return false;
        for (head.tool_calls, archive[start + 1 .. end]) |call, result| {
            if (result.role != .tool or !std.mem.eql(u8, call.id, result.tool_call_id orelse return false)) return false;
        }
        var bytes = historyBytes(archive[start..end]);
        for (self.pins[0..self.count]) |r| bytes += historyBytes(archive[r.start..r.end]);
        if (bytes > 4096) return false;
        self.pins[self.count] = .{ .start = start, .end = end };
        self.count += 1;
        return true;
    }
};

const pin_prefix = "[context_pin] ";
const summary_prefix = "[context_compact] ";
const summary_limit = 2048;

pub fn summarize(arena: Allocator, _: *const session.Session, text: []const u8) ![]const u8 {
    const value = std.mem.trim(u8, text, " \t\r\n");
    if (value.len == 0 or value.len > summary_limit) return "Summary must be 1..2048 bytes.";
    return std.fmt.allocPrint(arena, summary_prefix ++ "{s}", .{value});
}

pub fn pin(arena: Allocator, sess: *const session.Session, seq: usize) ![]const u8 {
    // Account for earlier pins in the same batch before acknowledging this one.
    var next = sess.context;
    const archive = sess.archive.items;
    _ = replay(&next, archive);
    if (!next.setPin(archive, seq)) {
        return std.fmt.allocPrint(arena, "Pin prior non-system seq 1..{d}, 4 groups/4096 bytes max, 0 clears.", .{next.group});
    }
    return std.fmt.allocPrint(arena, pin_prefix ++ "{d}", .{seq});
}

/// Interpret only paired native calls and their own successful receipts.
/// The same logic runs on --resume, without executing any archived tool.
fn replay(next: *Context, archive: []const Message) bool {
    if (next.group >= archive.len) return false;
    const head = archive[next.group];
    const replies = archive[next.group + 1 ..];
    if (head.role != .assistant or replies.len > head.tool_calls.len) return false;
    var changed = false;
    for (replies, 0..) |reply, j| {
        const call = head.tool_calls[j];
        if (!std.mem.eql(u8, call.id, reply.tool_call_id orelse return false)) return false;
        if (std.mem.eql(u8, call.name, "context_compact") and std.mem.startsWith(u8, reply.content, summary_prefix)) {
            const len = reply.content.len - summary_prefix.len;
            if (len == 0 or len > summary_limit) continue;
            next.summary = next.group + 1 + j;
            next.suffix = next.group;
            changed = true;
        } else if (std.mem.eql(u8, call.name, "context_pin") and std.mem.startsWith(u8, reply.content, pin_prefix)) {
            const seq = std.fmt.parseInt(usize, reply.content[pin_prefix.len..], 10) catch continue;
            if (next.setPin(archive, seq)) changed = true;
        }
    }
    return changed;
}

pub fn afterAppend(gpa: Allocator, sess: *session.Session) !void {
    const archive = sess.archive.items;
    const i = archive.len - 1;
    if (archive[i].role != .tool) {
        sess.context.group = i;
        return;
    }
    var next = sess.context;
    if (archive[next.group].tool_calls.len == i - next.group and replay(&next, archive)) {
        // Before the first compaction, pins already refer to visible messages.
        if (next.suffix == 0) {
            sess.context = next;
        } else {
            _ = try rebuild(gpa, sess, next, null, false);
        }
    }
}

fn groupStart(archive: []const Message, i: usize) usize {
    var start = i;
    while (start > 0 and archive[start].role == .tool) start -= 1;
    return start;
}

fn utf8Prefix(text: []const u8, limit: usize) []const u8 {
    var n = @min(text.len, limit);
    while (n != 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}

const first_limit = 1024;

const Retained = struct {
    first: usize,
    prefix: usize,
    task: usize,
    receipt: usize,

    fn includes(self: Retained, archive: []const Message, i: usize, state: *const Context) bool {
        return i < self.prefix or (i >= self.task and archive[i].role == .user) or i == self.receipt or state.pinned(i);
    }

    fn bytes(self: Retained, archive: []const Message, state: Context) usize {
        var required: usize = 0;
        for (archive, 0..) |m, i| {
            if (oldManifest(m)) continue;
            if (self.includes(archive, i, &state)) {
                required += if (state.clip_first and i == self.first and !state.pinned(i)) first_limit else historyBytes(archive[i..][0..1]);
            } else if (i == state.summary) required += m.content.len;
        }
        return required;
    }
};

fn retained(sess: *const session.Session) Retained {
    const archive = sess.archiveItems();
    const n = archive.len;
    var prefix: usize = 0;
    while (prefix < n and archive[prefix].role == .system) prefix += 1;
    const first = prefix;
    if (prefix < n and archive[prefix].role == .user) prefix += 1;
    var latest = n;
    while (latest > prefix and archive[latest - 1].role != .user) latest -= 1;
    const user = if (latest > prefix) latest - 1 else n;
    // The one-shot recovery note immediately precedes the verification prompt.
    // Never let a successful response discard unseen unknown outcomes.
    const receipt = if (sess.journal.recovering and user > 0 and user < n) user - 1 else n;
    // A user message following tool results adds constraints to the current
    // task. Keep every such note and its original goal, including on replay.
    var task = user;
    while (task < n and task > first and archive[task - 1].role == .tool) {
        task -= 1;
        while (task > first and archive[task].role != .user) task -= 1;
    }
    return .{ .first = first, .prefix = prefix, .task = task, .receipt = receipt };
}

/// Use the same per-result allowance as rebuild before formatting a recall
/// page. Prefix clipping afterwards could hide both the hit and its cursor.
pub fn toolResultBudget(sess: *const session.Session, target: usize) usize {
    const archive = sess.archiveItems();
    const call = archive[sess.context.group..][0..1];
    const room = target -| retained(sess).bytes(archive, sess.context) -| historyBytes(call);
    return room / @max(1, call[0].tool_calls.len);
}

/// Build a new view off to the side. Failure leaves the prior view intact.
fn rebuild(gpa: Allocator, sess: *session.Session, state: Context, opts: ?Options, extractive: bool) !bool {
    const archive = sess.archive.items;
    const n = archive.len;
    const keep = retained(sess);
    const prefix = keep.prefix;
    const first = keep.first;
    if (n <= prefix) return false;

    var next = state;
    const summary = state.summary orelse n;
    const notice = "\n[truncated; use recall]";
    var marker_limit: usize = 0;
    if (opts) |options| {
        var target = options.target_budget_bytes orelse std.math.maxInt(usize);
        const before = historyBytes(sess.items());
        var required = keep.bytes(archive, state);
        // A user note immediately after tool receipts is steering the same
        // task. Keep that batch together with the new instruction.
        const batch_end = if (n >= 2 and archive[n - 1].role == .user and archive[n - 2].role == .tool) n - 1 else n;
        if (options.on_overflow or options.over_budget) {
            // The 65% shrink target is advisory. A retry must retain the
            // latest tool batch, including evidence of completed writes when
            // the same batch also returned a context_compact summary.
            const start = groupStart(archive, batch_end - 1);
            var batch: usize = 0;
            if (archive[start].tool_calls.len != 0 and !state.pinned(start)) {
                batch = historyBytes(archive[start..][0..1]);
                for (archive[start + 1 .. batch_end], start + 1..) |result, i| {
                    if (i != summary) batch += @min(result.content.len, 256);
                }
            }
            if (required + batch > target and !next.clip_first and first < prefix and keep.task > first and keep.task < n and
                archive[first].content.len > first_limit and !state.pinned(first))
            {
                next.clip_first = true;
                required -= archive[first].content.len - first_limit;
            }
            // A local byte budget is a hard limit. Never enlarge it.
            if (options.on_overflow) target = @max(target, required + batch);
        }
        if (required > target) return false;
        var room = target - required;
        const floor = @max(prefix, state.suffix);
        const desired = @max(floor, n -| options.keep_recent);
        var cut = n;
        var clipped = false;
        while (cut > floor) {
            const start = groupStart(archive, cut - 1);
            const newest_tools = cut == batch_end and archive[start].tool_calls.len > 0;
            if (start < desired and !newest_tools) break;
            if (!keep.includes(archive, start, &state)) {
                var cost = historyBytes(archive[start..cut]);
                if (summary >= start and summary < cut) cost -= archive[summary].content.len;
                if (cost > room) {
                    // Keep the newest batch atomic even when its results alone
                    // exceed the budget. Never truncate call arguments or IDs.
                    if (!newest_tools) break;
                    const call_bytes = historyBytes(archive[start..][0..1]);
                    if (call_bytes > room) {
                        if (!options.on_overflow and summary >= start and summary < cut) break;
                        return false;
                    }
                    next.clip_limit = (room - call_bytes) / @max(1, cut - start - 1);
                    if (options.on_overflow) next.clip_limit = @max(next.clip_limit, 256);
                    next.clip_end = batch_end;
                    clipped = true;
                    cut = start;
                    room = 0;
                    break;
                }
                room -= cost;
            }
            cut = start;
        }
        if (cut <= floor and !clipped and next.clip_first == state.clip_first) return false;
        next.suffix = cut;
        // Avoid growing a byte-triggered view just to include an explanation.
        const used = target - room;
        if (cut > floor) marker_limit = @min(room, 3500);
        if (options.target_budget_bytes != null) marker_limit = @min(marker_limit, before -| used -| 1);
    }

    var rebuilt: std.ArrayList(Message) = .empty;
    var committed = false;
    defer if (!committed) rebuilt.deinit(gpa);
    var owned: std.ArrayList([]const u8) = .empty;
    defer if (!committed) {
        for (owned.items) |content| gpa.free(content);
        owned.deinit(gpa);
    };
    for (archive, 0..) |m, i| {
        if (i == prefix and marker_limit > 0) {
            const marker = try buildMarker(gpa, archive[@max(prefix, state.suffix)..next.suffix], marker_limit, extractive);
            try adopt(gpa, &owned, marker);
            if (marker.len > 0) try rebuilt.append(gpa, .{ .role = .assistant, .content = marker });
        }
        if (oldManifest(m)) continue;
        if (i >= next.suffix or keep.includes(archive, i, &state)) {
            var shown = m;
            const clip_first = i == first and next.clip_first and !state.pinned(i);
            if (clip_first or (i >= next.suffix and i < next.clip_end and m.role == .tool and i != summary and m.content.len > next.clip_limit)) {
                const limit = if (clip_first) first_limit else next.clip_limit;
                const text = try std.mem.concat(gpa, u8, &.{
                    utf8Prefix(m.content, limit -| notice.len), notice[0..@min(limit, notice.len)],
                });
                try adopt(gpa, &owned, text);
                shown.content = text;
            }
            try rebuilt.append(gpa, shown);
        } else if (i == summary) {
            // Never elevate model-authored text to a system or user message.
            try rebuilt.append(gpa, .{ .role = .assistant, .content = m.content });
        }
    }
    if (opts) |options| {
        if (options.target_budget_bytes) |target| {
            const bytes = historyBytes(rebuilt.items);
            if ((!options.on_overflow and bytes > target) or bytes >= historyBytes(sess.items())) return false;
        }
    }
    sess.messages.deinit(gpa);
    for (sess.active_only.items) |content| gpa.free(content);
    sess.active_only.deinit(gpa);
    sess.messages = rebuilt;
    sess.active_only = owned;
    sess.context = next;
    committed = true;
    return true;
}

fn adopt(gpa: Allocator, owned: *std.ArrayList([]const u8), text: []const u8) !void {
    errdefer gpa.free(text);
    try owned.append(gpa, text);
}

fn buildMarker(gpa: Allocator, dropped: []const Message, limit: usize, extractive: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const header = "[Context compacted; use recall]";
    if (header.len > limit) return "";
    try out.appendSlice(gpa, header);
    if (extractive) for (dropped) |m| {
        if (out.items.len + 4 >= limit) break;
        const text = if (m.tool_calls.len > 0) m.tool_calls[0].name else m.content;
        if (text.len == 0 or m.role == .tool) continue;
        try out.appendSlice(gpa, "\n- ");
        try out.appendSlice(gpa, utf8Prefix(text, @min(140, limit - out.items.len)));
    };
    return out.toOwnedSlice(gpa);
}

test "extractive compaction never leaves orphan tool message at suffix start" {
    const gpa = std.testing.allocator;
    var s = session.Session.init("c1");
    defer s.deinit(gpa);

    try s.append(gpa, .system, "sys");
    try s.append(gpa, .user, "goal");
    try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "c1", .name = "bash", .arguments = "{\"command\":\"ls\"}" }});
    try s.appendToolResult(gpa, "c1", "a.txt");
    try s.append(gpa, .assistant, "done 1");
    try s.append(gpa, .user, "next");
    try s.append(gpa, .assistant, "done 2");

    const ok = try (Compressor{ .extractive = {} }).compact(gpa, &s, .{ .keep_recent = 2 });
    try std.testing.expect(ok);
    // Marker followed by kept messages; no orphan .tool right after marker.
    try std.testing.expect(s.items()[3].role != .tool);
}

test "compaction respects byte target below keep_recent and clips only active tool results on UTF-8 boundaries" {
    const gpa = std.testing.allocator;
    var s = session.Session.init("small");
    defer s.deinit(gpa);
    try s.append(gpa, .system, "instructions");
    try s.append(gpa, .user, "goal");
    try s.append(gpa, .assistant, &@as([360]u8, @splat('z')));
    try s.append(gpa, .user, "do not push");
    try s.appendAssistantToolCalls(gpa, "", &.{
        .{ .id = "a", .name = "bash", .arguments = "{\"command\":\"test\"}" },
        .{ .id = "b", .name = "grep", .arguments = "{}" },
    });
    const long = "output_id=1\n" ++
        "构建阶段完成，正在运行单元测试并收集覆盖率。" ++
        "无法匹配关键路径，请检查目标文件是否存在。";
    try s.appendToolResult(gpa, "a", long);
    try s.appendToolResult(gpa, "b", "result");
    const original = historyBytes(s.archiveItems());
    try std.testing.expect(try default.compact(gpa, &s, .{ .keep_recent = 10, .target_budget_bytes = 213 }));
    try std.testing.expect(historyBytes(s.items()) <= 213);
    try std.testing.expectEqual(original, historyBytes(s.archiveItems()));
    try std.testing.expectEqualStrings(long, s.archiveItems()[5].content);
    const active = s.items();
    try std.testing.expectEqual(6, active.len);
    try std.testing.expectEqualStrings("instructions", active[0].content);
    try std.testing.expectEqualStrings("goal", active[1].content);
    try std.testing.expectEqualStrings("do not push", active[2].content);
    try std.testing.expectEqual(2, active[3].tool_calls.len);
    try std.testing.expectEqualStrings("a", active[4].tool_call_id.?);
    try std.testing.expect(std.mem.startsWith(u8, active[4].content, "output_id=1\n"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(active[4].content));
    try std.testing.expectEqualStrings("result", active[5].content);
    try std.testing.expectEqualStrings("b", active[5].tool_call_id.?);
    // A target smaller than the immutable prefix cannot be met.
    try std.testing.expect(!try default.compact(gpa, &s, .{ .keep_recent = 2, .target_budget_bytes = 4 }));
    try std.testing.expectEqual(active.ptr, s.items().ptr);
}

test "summary and pin commit as a complete batch, retain tool pairs and replay on resume" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s = session.Session.init("manual");
    defer s.deinit(gpa);
    try s.append(gpa, .system, "sys");
    try s.append(gpa, .user, "first goal");
    try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "cmd", .name = "bash", .arguments = "{}" }});
    try s.appendToolResult(gpa, "cmd", "test #45 passed");
    try s.append(gpa, .assistant, "intermediate answer");
    try s.append(gpa, .user, "latest instruction");
    try s.appendAssistantToolCalls(gpa, "", &.{
        .{ .id = "compact", .name = "context_compact", .arguments = "{\"summary\":\"done\"}" },
        .{ .id = "pin", .name = "context_pin", .arguments = "{\"seq\":4}" },
        .{ .id = "extra", .name = "file_read", .arguments = "{}" },
    });
    try s.appendToolResult(gpa, "compact", try summarize(a, &s, "done"));
    try s.appendToolResult(gpa, "pin", try pin(a, &s, 4));
    try std.testing.expectEqual(9, s.items().len);
    try s.appendToolResult(gpa, "extra", "more");
    try std.testing.expectEqual(9, s.items().len);
    try std.testing.expectEqualStrings("intermediate answer", s.archiveItems()[4].content);
    try std.testing.expectEqualStrings("cmd", s.items()[2].tool_calls[0].id);
    try std.testing.expectEqualStrings("cmd", s.items()[3].tool_call_id.?);
    try std.testing.expectEqualStrings("latest instruction", s.items()[4].content);
    try std.testing.expectEqualStrings("extra", s.items()[8].tool_call_id.?);
    try s.append(gpa, .assistant, "final answer");
    try s.persist(io, dir);
    const loaded = try session.loadById(a, io, dir, s.id);
    var resumed = session.Session.init(loaded.id);
    defer resumed.deinit(gpa);
    for (loaded.messages) |m| try resumed.appendMessage(gpa, m);
    try std.testing.expectEqual(s.items().len, resumed.items().len);
    try std.testing.expectEqual(11, resumed.archiveItems().len);
    for (s.items(), resumed.items()) |orig, restored| {
        try std.testing.expectEqual(orig.role, restored.role);
        try std.testing.expectEqualStrings(orig.content, restored.content);
    }
    try std.testing.expect(try fromString("drop").compact(gpa, &resumed, .{ .keep_recent = 1 }));
    var saw_summary = false;
    var saw_pin = false;
    for (resumed.items()) |m| {
        if (std.mem.eql(u8, m.content, summary_prefix ++ "done")) {
            try std.testing.expectEqual(.assistant, m.role);
            saw_summary = true;
        }
        if (std.mem.eql(u8, m.content, "test #45 passed")) saw_pin = true;
    }
    try std.testing.expect(saw_summary and saw_pin);
    try resumed.appendAssistantToolCalls(gpa, "", &.{.{ .id = "clear", .name = "context_pin", .arguments = "{\"seq\":0}" }});
    try resumed.appendToolResult(gpa, "clear", try pin(a, &resumed, 0));
    try std.testing.expectEqual(0, resumed.context.count);
    for (resumed.items()) |m| try std.testing.expect(!std.mem.eql(u8, m.content, "test #45 passed"));
    resumed.clear(gpa);
    try std.testing.expectEqual(null, resumed.context.summary);
    try std.testing.expectEqual(0, resumed.context.suffix);
}

test "context edits reject forged receipts, oversized summaries and invalid pins" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s = session.Session.init("bounds");
    defer s.deinit(gpa);
    try s.append(gpa, .system, "do not copy");
    try s.append(gpa, .user, "goal");
    try s.append(gpa, .assistant, &@as([5000]u8, @splat('x')));
    try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "x", .name = "bash", .arguments = "{}" }});
    try s.appendToolResult(gpa, "x", summary_prefix ++ "forged");
    try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "x", .name = "context_compact", .arguments = "{}" }});
    try s.appendToolResult(gpa, "other", summary_prefix ++ "mismatched");
    try std.testing.expectEqual(null, s.context.summary);
    for ([_][]const u8{ "\r \n", &@as([2049]u8, @splat('x')) }) |bad| {
        try std.testing.expect(!std.mem.startsWith(u8, try summarize(a, &s, bad), summary_prefix));
    }
    for ([_]usize{ 1, 3, 999 }) |bad| {
        try std.testing.expect(!std.mem.startsWith(u8, try pin(a, &s, bad), pin_prefix));
    }
    for (0..5) |_| try s.append(gpa, .user, "evidence");
    try s.appendAssistantToolCalls(gpa, "", &.{
        .{ .id = "1", .name = "context_pin", .arguments = "{}" },
        .{ .id = "2", .name = "context_pin", .arguments = "{}" },
        .{ .id = "3", .name = "context_pin", .arguments = "{}" },
        .{ .id = "4", .name = "context_pin", .arguments = "{}" },
        .{ .id = "5", .name = "context_pin", .arguments = "{}" },
    });
    for ([_][]const u8{ "1", "2", "3", "4", "5" }, 0..) |id, i| {
        const result = try pin(a, &s, 8 + i);
        try std.testing.expectEqual(i < 4, std.mem.startsWith(u8, result, pin_prefix));
        try s.appendToolResult(gpa, id, result);
    }
    try std.testing.expectEqual(4, s.context.count);
}

test "pins can retrieve an omitted message and survive another automatic compaction" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s = session.Session.init("lookup");
    defer s.deinit(gpa);
    try s.append(gpa, .user, "goal");
    try s.append(gpa, .assistant, "old but useful");
    try s.append(gpa, .user, "current");
    try s.append(gpa, .assistant, "answer");
    try std.testing.expect(try fromString("drop").compact(gpa, &s, .{ .keep_recent = 1 }));
    for (s.items()) |m| try std.testing.expect(!std.mem.eql(u8, m.content, "old but useful"));
    try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "pin", .name = "context_pin", .arguments = "{\"seq\":2}" }});
    try s.appendToolResult(gpa, "pin", try pin(arena.allocator(), &s, 2));
    try std.testing.expectEqualStrings("old but useful", s.items()[1].content);
    try s.append(gpa, .assistant, "saved");
    try s.append(gpa, .user, "last");
    try std.testing.expect(try fromString("drop").compact(gpa, &s, .{ .keep_recent = 1, .target_budget_bytes = 30 }));
    try std.testing.expectEqual(3, s.items().len);
    try std.testing.expectEqualStrings("old but useful", s.items()[1].content);
    try std.testing.expectEqualStrings("last", s.items()[2].content);
}

test "compaction leaves the old active view intact on allocation failure" {
    const Probe = struct {
        fn run(gpa: Allocator) !void {
            var s = session.Session.init("rollback");
            defer s.deinit(gpa);
            try s.append(gpa, .user, "goal");
            try s.append(gpa, .assistant, &@as([300]u8, @splat('a')));
            try s.append(gpa, .user, "latest");
            const original = s.items();
            const ok = default.compact(gpa, &s, .{ .keep_recent = 1, .target_budget_bytes = 120 }) catch |err| {
                try std.testing.expectEqual(original.ptr, s.items().ptr);
                try std.testing.expectEqual(0, s.context.suffix);
                try std.testing.expectEqualStrings("latest", s.items()[2].content);
                return err;
            };
            try std.testing.expect(ok);
            try std.testing.expect(historyBytes(s.items()) <= 120);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "pin changes never restore hidden history or expand a clipped result" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s = session.Session.init("successive");
    defer s.deinit(gpa);
    try s.append(gpa, .system, "system");
    try s.append(gpa, .user, "goal");
    try s.append(gpa, .assistant, &@as([7000]u8, @splat('x')));
    try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "plan", .name = "context_compact", .arguments = "{}" }});
    try s.appendToolResult(gpa, "plan", try summarize(a, &s, "verified"));
    try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "test", .name = "bash", .arguments = "{}" }});
    try s.appendToolResult(gpa, "test", &@as([5000]u8, @splat('y')));
    try std.testing.expect(try default.compact(gpa, &s, .{ .keep_recent = 10, .target_budget_bytes = 256 }));
    const clipped = try a.dupe(u8, s.last().?.content);
    for ([_]usize{ 2, 2, 0 }) |seq| {
        try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "pin", .name = "context_pin", .arguments = "{}" }});
        try s.appendToolResult(gpa, "pin", try pin(a, &s, seq));
        try std.testing.expectEqualStrings(clipped, s.items()[4].content);
        try std.testing.expect(historyBytes(s.items()) < 500);
    }
    try std.testing.expectEqual(7000, s.archiveItems()[2].content.len);
    try std.testing.expectEqual(5000, s.archiveItems()[6].content.len);

    // Resume replays manual edits. The original tool output remains eligible
    // for automatic clipping to the current model's budget before sending.
    var resumed = session.Session.init(s.id);
    defer resumed.deinit(gpa);
    for (s.archiveItems()) |m| try resumed.appendMessage(gpa, m);
    for (resumed.items()) |m| try std.testing.expect(m.content.len != 7000);
    try std.testing.expect(try default.compact(gpa, &resumed, .{ .keep_recent = 10, .target_budget_bytes = 256 }));
    try std.testing.expect(historyBytes(resumed.items()) <= 256);
    try std.testing.expectEqual(5000, resumed.archiveItems()[6].content.len);
}
