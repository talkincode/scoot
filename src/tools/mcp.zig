//! Persistent MCP (Model Context Protocol) client with live tool discovery.
//!
//! Improvements over legacy one-shot calls:
//!   - Persistent `McpManager` connects once per session/run: stdio child
//!     processes stay alive across tool calls, and Streamable HTTP reuses
//!     `Mcp-Session-Id`.
//!   - `tools/list` pages are validated and cached (`name`, `description`,
//!     `inputSchema`) so the agent exposes real MCP tools natively to the LLM.
//!   - `allowed_tools` is optional: omitting it allows all tools advertised by
//!     that configured server; setting it filters to the listed names.
//!   - Stdio child environments inherit the parent environment and overlay
//!     server-specific `env` overrides so `PATH`/`HOME` work naturally.
const std = @import("std");
const proc = @import("proc.zig");
const jsonio = @import("../jsonio.zig");
const llm = @import("../llm.zig");
const vault_mod = @import("../vault.zig");

pub const protocol_version = "2025-06-18";
pub const default_timeout_ms: u64 = 30_000;
const max_response_bytes: usize = 2 * 1024 * 1024;
// Per server. Count unadvertised tools too, so allowlists cannot bypass limits.
const max_catalog_bytes = 2 * max_response_bytes;
const max_catalog_tools = 1024;
const max_catalog_pages = 16;
const max_cursor_bytes = 4096;

pub const TransportKind = enum {
    stdio,
    http,
    sse,

    pub fn fromString(s: []const u8) ?TransportKind {
        if (std.mem.eql(u8, s, "stdio")) return .stdio;
        if (std.mem.eql(u8, s, "http") or std.mem.eql(u8, s, "streamable_http")) return .http;
        if (std.mem.eql(u8, s, "sse")) return .sse;
        return null;
    }
};

pub const EnvVar = struct {
    name: []const u8,
    value: []const u8 = "",
    value_vault: ?[]const u8 = null,
};

pub const Header = struct {
    name: []const u8,
    value: ?[]const u8 = null,
    value_env: ?[]const u8 = null,
    value_vault: ?[]const u8 = null,
    prefix: []const u8 = "",
};

pub const Server = struct {
    name: []const u8 = "",
    transport: []const u8 = "stdio",
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const EnvVar = &.{},
    /// Empty means allow all tools advertised by this configured server.
    allowed_tools: []const []const u8 = &.{},
    url: ?[]const u8 = null,
    headers: []const Header = &.{},
};

pub const Options = struct {
    cancellation: ?*proc.Cancellation = null,
    timeout_ms: u64 = default_timeout_ms,
    ca_file: ?[]const u8 = null,
    env: ?*const std.process.Environ.Map = null,
    vault: ?*const vault_mod.Vault = null,
};

pub const DiscoveredTool = struct {
    server_index: usize,
    server_name: []const u8,
    tool_name: []const u8,
    /// Exposed LLM function name: `mcp__<server>__<tool>`.
    qualified_name: []const u8,
    description: []const u8,
    /// Raw valid JSON schema object string.
    input_schema_json: []const u8,
};

pub const ServerStatus = struct {
    name: []const u8,
    transport: []const u8,
    connected: bool,
    tool_count: usize,
    err_msg: ?[]const u8 = null,
};

pub fn findServer(servers: []const Server, name: []const u8) ?Server {
    for (servers) |s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

/// When `allowed_tools` is empty, all tools from that configured server are allowed.
pub fn toolAllowed(server: Server, tool: []const u8) bool {
    if (server.allowed_tools.len == 0) return true;
    for (server.allowed_tools) |allowed| {
        if (std.mem.eql(u8, allowed, tool)) return true;
    }
    return false;
}

const StdioConn = struct {
    child: std.process.Child,
    read_buf: [16 * 1024]u8 = undefined,
    reader: std.Io.File.Reader = undefined,
    initialized_reader: bool = false,

    fn ensureReader(self: *StdioConn, io: std.Io) *std.Io.Reader {
        if (!self.initialized_reader) {
            self.reader = .init(self.child.stdout.?, io, &self.read_buf);
            self.initialized_reader = true;
        }
        return &self.reader.interface;
    }

    fn close(self: *StdioConn, io: std.Io) void {
        if (self.child.stdin) |f| {
            f.close(io);
            self.child.stdin = null;
        }
        self.child.kill(io);
    }
};

const ServerConn = struct {
    server: Server,
    kind: TransportKind,
    next_id: u64 = 1,
    connected: bool = false,
    err_msg: ?[]const u8 = null,
    tool_count: usize = 0,
    stdio: ?*StdioConn = null,
    http_session_id: ?[]const u8 = null,
    catalog: std.heap.ArenaAllocator.State = .init,

    fn close(self: *ServerConn, gpa: std.mem.Allocator, io: std.Io) void {
        if (self.stdio) |st| {
            st.close(io);
            gpa.destroy(st);
            self.stdio = null;
        }
        self.catalog.promote(gpa).deinit();
        self.catalog = .init;
    }
};

/// Long-lived MCP manager holding persistent connections and discovered tools
/// for all configured servers.
pub const Manager = struct {
    gpa: std.mem.Allocator,
    arena_state: std.heap.ArenaAllocator,
    io: std.Io,
    opts: Options,
    task_deadline: ?std.Io.Clock.Timestamp = null,
    lazy: bool = false,
    conns: std.ArrayList(ServerConn) = .empty,
    tools: std.ArrayList(DiscoveredTool) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, opts: Options) Manager {
        return .{
            .gpa = gpa,
            .arena_state = std.heap.ArenaAllocator.init(gpa),
            .io = io,
            .opts = opts,
        };
    }

    pub fn deinit(self: *Manager) void {
        for (self.conns.items) |*c| c.close(self.gpa, self.io);
        self.conns.deinit(self.gpa);
        self.tools.deinit(self.gpa);
        self.arena_state.deinit();
    }

    /// Explicit diagnostics always attempt every server, even in lazy mode.
    pub fn connectAll(self: *Manager, servers: []const Server) !void {
        try self.configure(servers, false);
    }

    /// Registration alone does not start processes, resolve secrets or send RPCs.
    pub fn configure(self: *Manager, servers: []const Server, lazy: bool) !void {
        self.lazy = lazy and servers.len != 0;
        for (servers) |srv| {
            const idx = self.conns.items.len;
            try self.conns.append(self.gpa, .{
                .server = srv,
                .kind = TransportKind.fromString(srv.transport) orelse .sse,
            });
            // Failures remain visible via statuses without hiding healthy peers.
            if (!lazy) self.ensureIndex(idx) catch {};
        }
    }

    pub fn serverNames(self: *const Manager, arena: std.mem.Allocator) ![]const u8 {
        var names: std.Io.Writer.Allocating = .init(arena);
        for (self.conns.items, 0..) |c, i| {
            if (i != 0) try names.writer.writeByte('\n');
            try names.writer.writeAll(c.server.name);
        }
        return names.written();
    }

    pub fn ensureServer(self: *Manager, name: []const u8) !void {
        var match: ?usize = null;
        for (self.conns.items, 0..) |c, idx| {
            if (!std.mem.eql(u8, c.server.name, name)) continue;
            if (match != null) return error.McpDuplicateServer;
            match = idx;
        }
        return self.ensureIndex(match orelse return error.McpServerNotFound);
    }

    /// A cancelled exchange cannot leave a partial message on the next
    /// prompt's connection. Lazy servers reconnect on explicit discovery.
    pub fn reconnect(self: *Manager) !void {
        if (self.lazy) return;
        for (self.conns.items, 0..) |c, idx| {
            if (!c.connected and c.err_msg == null) self.ensureIndex(idx) catch |err| {
                if (err == error.Cancelled) return err;
            };
        }
    }

    fn ensureIndex(self: *Manager, idx: usize) !void {
        const conn = &self.conns.items[idx];
        if (conn.connected) return;
        if (conn.err_msg != null) return error.McpNotConnected;
        const start = self.tools.items.len;
        self.connectOne(idx) catch |err| {
            self.tools.shrinkRetainingCapacity(start);
            // A task timeout during lazy discovery must not disable this
            // server for future prompts in the same TUI or serve process.
            const expired = if (self.task_deadline) |end| end.durationFromNow(self.io).raw.nanoseconds <= 0 else false;
            if (!expired and err != error.Cancelled) conn.err_msg = @errorName(err);
            conn.http_session_id = null;
            conn.close(self.gpa, self.io);
            return err;
        };
        conn.tool_count = self.tools.items.len - start;
        conn.connected = true;
    }

    /// Appends native `llm.ToolDef` entries for all discovered MCP tools.
    pub fn appendToolDefs(self: *const Manager, arena: std.mem.Allocator, out: *std.ArrayList(llm.ToolDef)) !void {
        for (self.tools.items) |t| {
            const desc = if (t.description.len > 0)
                try std.fmt.allocPrint(arena, "[MCP:{s}] {s}", .{ t.server_name, t.description })
            else
                try std.fmt.allocPrint(arena, "[MCP:{s}] Call tool {s}", .{ t.server_name, t.tool_name });
            try out.append(arena, .{
                .name = t.qualified_name,
                .description = desc,
                .parameters_json = t.input_schema_json,
            });
        }
    }

    pub fn findToolByQualifiedName(self: *const Manager, qualified: []const u8) ?DiscoveredTool {
        for (self.tools.items) |t| {
            if (std.mem.eql(u8, t.qualified_name, qualified)) return t;
        }
        return null;
    }

    /// Only list cached, allowed tools. No server receives a search string.
    pub fn search(self: *const Manager, arena: std.mem.Allocator, query: []const u8, offset: usize) ![]const u8 {
        return self.searchCached(arena, null, query, offset);
    }

    pub fn searchServer(self: *Manager, arena: std.mem.Allocator, name: []const u8, query: []const u8, offset: usize) ![]const u8 {
        try self.ensureServer(name);
        return self.searchCached(arena, name, query, offset);
    }

    fn searchCached(self: *const Manager, arena: std.mem.Allocator, server: ?[]const u8, query: []const u8, offset: usize) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(arena);
        var hits: usize = 0;
        candidates: for (self.tools.items) |t| {
            if (server) |name| if (!std.mem.eql(u8, t.server_name, name)) continue;
            // A model often searches for "server tool", while names use "__".
            var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
            while (words.next()) |word| {
                if (std.ascii.findIgnoreCase(t.qualified_name, word) == null and
                    std.ascii.findIgnoreCase(t.description, word) == null) continue :candidates;
            }
            if (hits < offset) {
                hits += 1;
                continue;
            }
            if (hits - offset == 16) {
                try aw.writer.print("More: offset={d}", .{hits});
                break;
            }
            var end = @min(t.description.len, 120);
            while (end > 0 and end < t.description.len and t.description[end] & 0xc0 == 0x80) end -= 1;
            try aw.writer.print("{s} {s}\n", .{ t.qualified_name, t.description[0..end] });
            hits += 1;
        }
        return if (aw.written().len == 0) "No matching tools." else aw.written();
    }

    pub fn statuses(self: *const Manager, arena: std.mem.Allocator) ![]ServerStatus {
        var list: std.ArrayList(ServerStatus) = .empty;
        for (self.conns.items) |c| {
            try list.append(arena, .{
                .name = c.server.name,
                .transport = c.server.transport,
                .connected = c.connected,
                .tool_count = c.tool_count,
                .err_msg = c.err_msg,
            });
        }
        return list.items;
    }

    pub fn connectedCount(self: *const Manager) usize {
        var n: usize = 0;
        for (self.conns.items) |c| if (c.connected) {
            n += 1;
        };
        return n;
    }

    /// Calls a discovered MCP tool by its qualified name (`mcp__<server>__<tool>`).
    pub fn callQualified(
        self: *Manager,
        arena: std.mem.Allocator,
        qualified_name: []const u8,
        raw_args_json: []const u8,
    ) ![]const u8 {
        const args_val: ?std.json.Value = blk: {
            const trimmed = std.mem.trim(u8, raw_args_json, " \t\r\n");
            if (trimmed.len == 0) break :blk null;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch
                return error.MalformedArgs;
            if (parsed != .object) return error.McpArgsMustBeObject;
            break :blk parsed;
        };

        return self.callValue(arena, qualified_name, args_val);
    }

    pub fn callValue(self: *Manager, arena: std.mem.Allocator, qualified_name: []const u8, args_val: ?std.json.Value) ![]const u8 {
        if (args_val) |v| if (v != .object) return error.McpArgsMustBeObject;
        const dt = self.findToolByQualifiedName(qualified_name) orelse return error.McpToolNotFound;
        const conn = &self.conns.items[dt.server_index];
        if (!conn.connected) return error.McpNotConnected;

        const req_id = conn.next_id;
        conn.next_id += 1;
        const payload = try toolsCallRequest(arena, req_id, dt.tool_name, args_val);
        const resp_body = self.exchange(arena, conn, req_id, payload, .now(self.io, .awake)) catch |err| {
            if (err == error.Cancelled) {
                const idx = dt.server_index;
                var i = self.tools.items.len;
                while (i > 0) {
                    i -= 1;
                    if (self.tools.items[i].server_index == idx) _ = self.tools.orderedRemove(i);
                }
                conn.connected = false;
                conn.tool_count = 0;
                conn.http_session_id = null;
                conn.close(self.gpa, self.io);
            }
            return err;
        };
        return formatCallResponse(arena, dt.server_name, dt.tool_name, resp_body.payload);
    }

    fn connectOne(self: *Manager, idx: usize) !void {
        const conn = &self.conns.items[idx];
        var scratch_state = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        if (conn.kind == .stdio) {
            const st = try self.gpa.create(StdioConn);
            errdefer self.gpa.destroy(st);
            st.* = try spawnStdio(scratch, self.io, conn.server, self.opts);
            conn.stdio = st;
        }

        // 1. initialize
        const init_id = conn.next_id;
        conn.next_id += 1;
        const init_req = try initializeRequest(scratch, init_id);
        const init_resp = try self.exchange(scratch, conn, init_id, init_req, .now(self.io, .awake));
        _ = try extractResultValue(scratch, init_resp.payload, init_id);

        // 2. notifications/initialized
        const notif = try initializedNotification(scratch);
        try self.notify(scratch, conn, notif);

        // 3. Paginate tools/list under a single deadline. Keep only the
        // allowed catalog and opaque cursors across scratch buffer resets.
        var catalog = std.heap.ArenaAllocator.init(self.gpa);
        errdefer catalog.deinit();
        const store = catalog.allocator();
        var remaining: usize = max_catalog_bytes;
        var remaining_tools: usize = max_catalog_tools;
        var cursors: [max_catalog_pages][]const u8 = undefined;
        const started = std.Io.Clock.Timestamp.now(self.io, .awake);
        for (0..max_catalog_pages) |page| {
            _ = scratch_state.reset(.retain_capacity);
            const id = conn.next_id;
            conn.next_id += 1;
            const req = try toolsListRequest(scratch, id, if (page == 0) null else cursors[page - 1]);
            const resp = try self.exchange(scratch, conn, id, req, started);
            if (resp.bytes > remaining) return error.McpCatalogTooLarge;
            remaining -= resp.bytes;

            const result = try extractResultValue(scratch, resp.payload, id);
            if (result != .object) return error.McpProtocolError;
            const next = result.object.get("nextCursor") orelse .null;
            if (next != .null) {
                if (next != .string or next.string.len == 0) return error.McpInvalidCursor;
                for (cursors[0..page]) |seen| {
                    if (std.mem.eql(u8, seen, next.string)) return error.McpRepeatedCursor;
                }
                if (page + 1 == max_catalog_pages or next.string.len > max_cursor_bytes) return error.McpCatalogTooLarge;
                cursors[page] = try store.dupe(u8, next.string);
            }

            const tools = result.object.get("tools") orelse return error.McpProtocolError;
            if (tools != .array) return error.McpProtocolError;
            if (tools.array.items.len > remaining_tools) return error.McpCatalogTooLarge;
            remaining_tools -= tools.array.items.len;
            for (tools.array.items) |item| {
                if (item != .object) return error.McpProtocolError;
                const name = item.object.get("name") orelse return error.McpProtocolError;
                if (name != .string or name.string.len == 0) return error.McpProtocolError;
                if (!toolAllowed(conn.server, name.string)) continue;

                const desc = item.object.get("description") orelse .null;
                const qualified = try buildQualifiedName(store, conn.server.name, name.string);
                if (self.findToolByQualifiedName(qualified) != null) return error.McpDuplicateTool;
                try self.tools.append(self.gpa, .{
                    .server_index = idx,
                    .server_name = conn.server.name,
                    .tool_name = try store.dupe(u8, name.string),
                    .qualified_name = qualified,
                    .description = if (desc == .string) try store.dupe(u8, desc.string) else "",
                    .input_schema_json = try serializeSchema(store, item.object.get("inputSchema")),
                });
            }

            if (next == .null) break;
        }
        conn.catalog = catalog.state;
    }

    fn notify(self: *Manager, arena: std.mem.Allocator, conn: *ServerConn, payload: []const u8) !void {
        const timeout_ms = try self.remainingMs(.now(self.io, .awake));
        switch (conn.kind) {
            .stdio => {
                const st = conn.stdio orelse return error.McpNotConnected;
                const line = try std.fmt.allocPrint(arena, "{s}\n", .{payload});
                try proc.writeStreamingAllWithTimeout(self.io, st.child.stdin.?, line, timeout_ms, self.opts.cancellation);
            },
            .http => {
                const url = conn.server.url orelse return error.McpMissingUrl;
                var opts = self.opts;
                opts.timeout_ms = timeout_ms;
                const ex = try postJson(arena, self.io, conn.server, url, payload, conn.http_session_id, opts);
                if (ex.session_id) |sid| {
                    conn.http_session_id = try self.arena_state.allocator().dupe(u8, sid);
                }
                if (!statusOkOrAccepted(ex.status)) return error.McpHttpStatus;
            },
            .sse => {},
        }
    }

    fn remainingMs(self: *Manager, started: std.Io.Clock.Timestamp) !u64 {
        try proc.checkCancel(self.opts.cancellation);
        const timeout = proc.effectiveTimeoutMs(self.opts.timeout_ms, default_timeout_ms);
        const elapsed = started.untilNow(self.io).raw.toMilliseconds();
        if (elapsed >= timeout) return error.Timeout;
        return proc.withinDeadline(self.io, self.task_deadline, timeout - @as(u64, @intCast(elapsed)));
    }

    fn exchange(self: *Manager, arena: std.mem.Allocator, conn: *ServerConn, req_id: u64, payload: []const u8, started: std.Io.Clock.Timestamp) !RpcResponse {
        const timeout_ms = try self.remainingMs(started);
        switch (conn.kind) {
            .stdio => {
                const st = conn.stdio orelse return error.McpNotConnected;
                const line = try std.fmt.allocPrint(arena, "{s}\n", .{payload});
                try proc.writeStreamingAllWithTimeout(self.io, st.child.stdin.?, line, timeout_ms, self.opts.cancellation);
                const reader = st.ensureReader(self.io);
                return try readJsonRpcResponseWithTimeout(arena, self.io, reader, req_id, try self.remainingMs(started), self.opts.cancellation);
            },
            .http => {
                const url = conn.server.url orelse return error.McpMissingUrl;
                var opts = self.opts;
                opts.timeout_ms = timeout_ms;
                const ex = try postJson(arena, self.io, conn.server, url, payload, conn.http_session_id, opts);
                if (ex.session_id) |sid| {
                    conn.http_session_id = try self.arena_state.allocator().dupe(u8, sid);
                }
                if (!statusOk(ex.status)) return error.McpHttpStatus;
                return .{ .payload = try extractJsonBody(arena, ex.body, req_id), .bytes = ex.body.len };
            },
            .sse => return error.UnsupportedMcpTransport,
        }
    }
};

fn spawnStdio(arena: std.mem.Allocator, io: std.Io, server: Server, opts: Options) !StdioConn {
    if (server.command.len == 0) return error.McpMissingCommand;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, server.command);
    for (server.args) |a| try argv.append(arena, a);

    var env_map: ?std.process.Environ.Map = null;
    defer if (env_map) |*m| m.deinit();
    if (server.env.len != 0) {
        env_map = std.process.Environ.Map.init(arena);
        if (opts.env) |parent| {
            var it = parent.iterator();
            while (it.next()) |e| try env_map.?.put(e.key_ptr.*, e.value_ptr.*);
        }
        for (server.env) |kv| {
            if (kv.name.len == 0) return error.McpInvalidEnv;
            const resolved = try resolveEnvValue(arena, kv, opts.vault);
            try env_map.?.put(kv.name, resolved);
        }
    }

    const child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = if (env_map) |*m| m else opts.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    return .{ .child = child };
}

// Count the entire response, including SSE framing and skipped stdio records.
const RpcResponse = struct { payload: []const u8, bytes: usize };

const ReadRpcAttempt = union(enum) {
    ok: RpcResponse,
    err: anyerror,
};

fn readJsonRpcResponseWithTimeout(
    arena: std.mem.Allocator,
    io: std.Io,
    reader: *std.Io.Reader,
    expected_id: u64,
    timeout_ms: u64,
    cancel: ?*proc.Cancellation,
) !RpcResponse {
    const Outcome = union(enum) { done: ReadRpcAttempt, timed_out: void };
    var buf: [2]Outcome = undefined;
    var sel = std.Io.Select(Outcome).init(io, &buf);

    sel.concurrent(.done, readJsonRpcAttempt, .{ arena, reader, expected_id }) catch |err| return err;
    sel.concurrent(.timed_out, proc.sleepFor, .{ io, timeout_ms, cancel }) catch |err| {
        sel.cancelDiscard();
        return err;
    };

    const winner = sel.await() catch {
        sel.cancelDiscard();
        return error.Canceled;
    };
    sel.cancelDiscard();
    try proc.checkCancel(cancel);
    return switch (winner) {
        .done => |r| switch (r) {
            .ok => |body| body,
            .err => |err| err,
        },
        .timed_out => error.Timeout,
    };
}

fn readJsonRpcAttempt(arena: std.mem.Allocator, reader: *std.Io.Reader, expected_id: u64) ReadRpcAttempt {
    return .{ .ok = readJsonRpcLine(arena, reader, expected_id) catch |err| return .{ .err = err } };
}

fn readJsonRpcLine(arena: std.mem.Allocator, reader: *std.Io.Reader, expected_id: u64) !RpcResponse {
    var line_buf: std.ArrayList(u8) = .empty;
    var skipped: usize = 0;
    var remaining: usize = max_response_bytes;
    while (skipped < 256) : (skipped += 1) {
        line_buf.clearRetainingCapacity();
        const raw = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.StreamTooLong => blk: {
                while (true) {
                    const chunk = reader.take(reader.bufferedLen()) catch "";
                    if (chunk.len > 0) {
                        if (line_buf.items.len + chunk.len > remaining) return error.McpOutputTooLarge;
                        try line_buf.appendSlice(arena, chunk);
                    }
                    if (reader.takeDelimiterInclusive('\n')) |tail| {
                        if (line_buf.items.len + tail.len > remaining) return error.McpOutputTooLarge;
                        try line_buf.appendSlice(arena, tail);
                        break;
                    } else |e2| switch (e2) {
                        error.StreamTooLong => continue,
                        error.EndOfStream => break,
                        else => return e2,
                    }
                }
                break :blk line_buf.items;
            },
            error.EndOfStream => return error.McpProtocolError,
            else => return err,
        };
        if (raw.len > remaining) return error.McpOutputTooLarge;
        remaining -= raw.len;
        const line = std.mem.trim(u8, raw, " \t\r\n");
        if (line.len == 0 or line[0] != '{') continue;
        if (jsonRpcIdMatches(arena, line, expected_id)) {
            return .{ .payload = try arena.dupe(u8, line), .bytes = max_response_bytes - remaining };
        }
    }
    return error.McpProtocolError;
}

fn jsonRpcIdMatches(arena: std.mem.Allocator, line: []const u8, expected_id: u64) bool {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch return false;
    if (v != .object) return false;
    const idv = v.object.get("id") orelse return false;
    return switch (idv) {
        .integer => |n| n >= 0 and @as(u64, @intCast(n)) == expected_id,
        else => false,
    };
}

fn extractJsonBody(arena: std.mem.Allocator, body: []const u8, expected_id: u64) ![]const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') return trimmed;
    // Streamable HTTP may wrap JSON-RPC responses in SSE `data: {...}` frames.
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r\n");
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len > 0 and data[0] == '{' and jsonRpcIdMatches(arena, data, expected_id)) {
            return data;
        }
    }
    return trimmed;
}

fn extractResultValue(arena: std.mem.Allocator, body: []const u8, expected_id: u64) !std.json.Value {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return error.McpProtocolError;
    if (v != .object) return error.McpProtocolError;
    const id = v.object.get("id") orelse return error.McpProtocolError;
    if (id != .integer or id.integer < 0 or @as(u64, @intCast(id.integer)) != expected_id) return error.McpProtocolError;
    if (v.object.get("error") != null) return error.McpProtocolError;
    return v.object.get("result") orelse error.McpProtocolError;
}

fn formatCallResponse(arena: std.mem.Allocator, server_name: []const u8, tool_name: []const u8, body: []const u8) ![]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return error.McpProtocolError;
    if (v != .object) return error.McpProtocolError;
    if (v.object.get("error")) |ev| {
        const msg = if (ev == .object)
            (if (ev.object.get("message")) |mv| (if (mv == .string) mv.string else "unknown MCP error") else "unknown MCP error")
        else
            "unknown MCP error";
        return std.fmt.allocPrint(arena, "[MCP {s}.{s} error] {s}", .{ server_name, tool_name, msg });
    }
    const result = v.object.get("result") orelse return error.McpProtocolError;
    if (result != .object) {
        return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(result, .{})});
    }
    const is_err = if (result.object.get("isError")) |ie| (ie == .bool and ie.bool) else false;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (is_err) try w.print("[MCP {s}.{s} error]\n", .{ server_name, tool_name });

    var wrote_text = false;
    if (result.object.get("content")) |cv| {
        if (cv == .array) {
            for (cv.array.items) |item| {
                if (item != .object) continue;
                if (item.object.get("text")) |tv| {
                    if (tv == .string) {
                        if (wrote_text) try w.writeByte('\n');
                        try w.writeAll(tv.string);
                        wrote_text = true;
                    }
                }
            }
        }
    }
    if (!wrote_text) {
        if (result.object.get("structuredContent")) |sc| {
            try w.print("{f}", .{std.json.fmt(sc, .{})});
        } else {
            try w.print("{f}", .{std.json.fmt(result, .{})});
        }
    }
    // The agent redacts and stores oversized results before clipping the preview.
    return out.written();
}

fn serializeSchema(arena: std.mem.Allocator, maybe_schema: ?std.json.Value) ![]const u8 {
    const schema = maybe_schema orelse return arena.dupe(u8, "{\"type\":\"object\",\"properties\":{}}");
    if (schema != .object) return arena.dupe(u8, "{\"type\":\"object\",\"properties\":{}}");
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.print("{f}", .{std.json.fmt(schema, .{})});
    return aw.written();
}

pub fn buildQualifiedName(arena: std.mem.Allocator, server_name: []const u8, tool_name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "mcp__");
    try appendSanitized(&out, arena, server_name);
    try out.appendSlice(arena, "__");
    try appendSanitized(&out, arena, tool_name);
    return out.items;
}

fn appendSanitized(out: *std.ArrayList(u8), arena: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
        try out.append(arena, if (ok) c else '_');
    }
}

fn initializeRequest(arena: std.mem.Allocator, id: u64) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\",\"params\":{{\"protocolVersion\":", .{id});
    try jsonio.writeString(w, protocol_version);
    try w.writeAll(",\"capabilities\":{},\"clientInfo\":{\"name\":\"scoot\",\"version\":\"0.10.0\"}}}");
    return aw.written();
}

fn initializedNotification(arena: std.mem.Allocator) ![]const u8 {
    return arena.dupe(u8, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":{}}");
}

fn toolsListRequest(arena: std.mem.Allocator, id: u64, cursor: ?[]const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\",\"params\":{{", .{id});
    if (cursor) |value| {
        try aw.writer.writeAll("\"cursor\":");
        try jsonio.writeString(&aw.writer, value);
    }
    try aw.writer.writeAll("}}");
    return aw.written();
}

fn toolsCallRequest(arena: std.mem.Allocator, id: u64, tool: []const u8, args: ?std.json.Value) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":", .{id});
    try jsonio.writeString(w, tool);
    try w.writeAll(",\"arguments\":");
    if (args) |v| {
        try w.print("{f}", .{std.json.fmt(v, .{})});
    } else {
        try w.writeAll("{}");
    }
    try w.writeAll("}}");
    return aw.written();
}

const HttpExchange = struct {
    status: u16,
    body: []const u8,
    session_id: ?[]const u8 = null,
};

fn postJson(
    arena: std.mem.Allocator,
    io: std.Io,
    server: Server,
    url: []const u8,
    payload: []const u8,
    session_id: ?[]const u8,
    opts: Options,
) !HttpExchange {
    const timeout_ms = proc.effectiveTimeoutMs(opts.timeout_ms, default_timeout_ms);
    const Outcome = union(enum) { done: PostAttempt, timed_out: void };
    var buf: [2]Outcome = undefined;
    var sel = std.Io.Select(Outcome).init(io, &buf);
    sel.concurrent(.done, doPostAttempt, .{ arena, io, server, url, payload, session_id, opts }) catch |err| return err;
    sel.concurrent(.timed_out, proc.sleepFor, .{ io, timeout_ms, opts.cancellation }) catch |err| {
        sel.cancelDiscard();
        return err;
    };
    const winner = sel.await() catch {
        sel.cancelDiscard();
        return error.Canceled;
    };
    sel.cancelDiscard();
    try proc.checkCancel(opts.cancellation);
    return switch (winner) {
        .done => |r| switch (r) {
            .ok => |ex| ex,
            .err => |err| err,
        },
        .timed_out => error.Timeout,
    };
}

const PostAttempt = union(enum) { ok: HttpExchange, err: anyerror };

fn doPostAttempt(
    arena: std.mem.Allocator,
    io: std.Io,
    server: Server,
    url: []const u8,
    payload: []const u8,
    session_id: ?[]const u8,
    opts: Options,
) PostAttempt {
    return .{ .ok = doPostJson(arena, io, server, url, payload, session_id, opts) catch |err| return .{ .err = err } };
}

fn doPostJson(
    arena: std.mem.Allocator,
    io: std.Io,
    server: Server,
    url: []const u8,
    payload: []const u8,
    session_id: ?[]const u8,
    opts: Options,
) !HttpExchange {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    if (opts.ca_file) |ca_path| {
        const now = std.Io.Clock.real.now(io);
        client.ca_bundle.addCertsFromFilePathAbsolute(arena, io, now, ca_path) catch
            return error.CertificateBundleLoadFailure;
        client.now = now;
    }

    const uri = try std.Uri.parse(url);
    var headers_list: std.ArrayList(std.http.Header) = .empty;
    try headers_list.append(arena, .{ .name = "Accept", .value = "application/json, text/event-stream" });
    if (session_id) |sid| {
        try headers_list.append(arena, .{ .name = "Mcp-Session-Id", .value = sid });
    }
    for (server.headers) |h| {
        const val = try resolveHeaderValue(arena, h, opts.env, opts.vault);
        try headers_list.append(arena, .{ .name = h.name, .value = val });
    }

    var req = try client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .omit,
        },
        .extra_headers = headers_list.items,
    });
    defer req.deinit();

    const body_mut = try arena.dupe(u8, payload);
    try req.sendBodyComplete(body_mut);
    var redirect_buf: [4096]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    const status = @backingInt(response.head.status);

    var resp_sid: ?[]const u8 = null;
    var it = response.head.iterateHeaders();
    while (it.next()) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "mcp-session-id")) {
            resp_sid = try arena.dupe(u8, hdr.value);
            break;
        }
    }

    var transfer_buf: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    const body = try reader.allocRemaining(arena, .limited(max_response_bytes));
    return .{ .status = status, .body = body, .session_id = resp_sid };
}

fn resolveEnvValue(arena: std.mem.Allocator, kv: EnvVar, maybe_vault: ?*const vault_mod.Vault) ![]const u8 {
    if (kv.value_vault) |vname| {
        const v = maybe_vault orelse return error.SecretNotFound;
        const secret_val = v.get(vname) orelse return error.SecretNotFound;
        return arena.dupe(u8, secret_val);
    }
    if (vault_mod.parseRef(kv.value)) |vname| {
        const v = maybe_vault orelse return error.SecretNotFound;
        const secret_val = v.get(vname) orelse return error.SecretNotFound;
        return arena.dupe(u8, secret_val);
    }
    if (maybe_vault) |v| {
        return v.interpolate(arena, kv.value);
    }
    return kv.value;
}

fn resolveHeaderValue(
    arena: std.mem.Allocator,
    h: Header,
    env: ?*const std.process.Environ.Map,
    maybe_vault: ?*const vault_mod.Vault,
) ![]const u8 {
    if (h.value_vault) |vname| {
        const v = maybe_vault orelse return error.SecretNotFound;
        const secret_val = v.get(vname) orelse return error.SecretNotFound;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ h.prefix, secret_val });
    }
    if (h.value) |raw| {
        if (vault_mod.parseRef(raw)) |vname| {
            const v = maybe_vault orelse return error.SecretNotFound;
            const secret_val = v.get(vname) orelse return error.SecretNotFound;
            return std.fmt.allocPrint(arena, "{s}{s}", .{ h.prefix, secret_val });
        }
        const interp = if (maybe_vault) |v| try v.interpolate(arena, raw) else raw;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ h.prefix, interp });
    }
    if (h.value_env) |env_name| {
        const m = env orelse return error.McpMissingHeaderEnv;
        const v = m.get(env_name) orelse return error.McpMissingHeaderEnv;
        if (v.len == 0) return error.McpMissingHeaderEnv;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ h.prefix, v });
    }
    return error.McpInvalidHeader;
}

fn statusOk(status: u16) bool {
    return status >= 200 and status < 300;
}

fn statusOkOrAccepted(status: u16) bool {
    return statusOk(status) or status == 202 or status == 204;
}

test "mcp: Manager connects to persistent stdio server, discovers tools, and reuses process across calls" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // A tiny inline POSIX sh fake MCP stdio server that counts calls in one process.
    const script =
        \\n=0
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{}}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo","description":"Echo text","inputSchema":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      n=$((n+1))
        \\      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"call#%s"}]}}\n' "$id" "$n"
        \\      ;;
        \\  esac
        \\done
    ;

    const servers = [_]Server{.{
        .name = "demo",
        .transport = "stdio",
        .command = "/bin/sh",
        .args = &.{ "-c", script },
    }};

    var mgr = Manager.init(gpa, io, .{ .timeout_ms = 5_000 });
    defer mgr.deinit();
    try mgr.connectAll(&servers);

    try std.testing.expectEqual(@as(usize, 1), mgr.connectedCount());
    try std.testing.expectEqual(@as(usize, 1), mgr.tools.items.len);
    try std.testing.expectEqualStrings("mcp__demo__echo", mgr.tools.items[0].qualified_name);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Two calls against the SAME persistent stdio process -> call#1 then call#2!
    const r1 = try mgr.callQualified(arena, "mcp__demo__echo", "{\"text\":\"hi\"}");
    try std.testing.expectEqualStrings("call#1", r1);
    const r2 = try mgr.callQualified(arena, "mcp__demo__echo", "{\"text\":\"again\"}");
    try std.testing.expectEqualStrings("call#2", r2);
}

test "toolAllowed allows all when allowed_tools is empty and filters when set" {
    const open = Server{ .name = "a" };
    try std.testing.expect(toolAllowed(open, "anything"));
    const restricted = Server{ .name = "b", .allowed_tools = &.{"read_only"} };
    try std.testing.expect(toolAllowed(restricted, "read_only"));
    try std.testing.expect(!toolAllowed(restricted, "delete_all"));
}

test "mcp: lazy discovery filters every page, quotes cursors and retains complete peers on failure" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"id":1,'*) echo '{"id":1,"result":{}}' ;;
        \\    *'"id":2,'*'"params":{}'*) printf '%s\n' '{"id":2,"result":{"tools":[{"name":"a"},{"name":"secret"}],"nextCursor":"A\"B"}}' ;;
        \\    *'"id":3,'*'"cursor":"A\"B"'*) echo '{"id":3,"result":{"tools":[{"name":"b"},{"name":"hidden"}],"nextCursor":"c"}}' ;;
        \\    *'"id":4,'*'"cursor":"c"'*)
        \\      if [ "$0" = cycle ]; then
        \\        printf '%s\n' '{"id":4,"result":{"tools":[],"nextCursor":"A\"B"}}'
        \\      else
        \\        echo '{"id":4,"result":{"tools":[]}}'
        \\      fi ;;
        \\    *'"id":5,'*'"method":"tools/call"'*) echo '{"id":5,"result":{"content":[{"text":"done"}]}}' ;;
        \\    *'"id":'*) exit 1 ;;
        \\  esac
        \\done
    ;
    const servers = [_]Server{
        .{ .name = "alpha", .command = "/bin/sh", .args = &.{ "-c", script }, .allowed_tools = &.{ "a", "b" } },
        .{ .name = "cycle", .command = "/bin/sh", .args = &.{ "-c", script, "cycle" } },
    };
    var mgr = Manager.init(gpa, std.testing.io, .{ .timeout_ms = 3000 });
    defer mgr.deinit();
    try mgr.configure(&servers, true);
    try std.testing.expectEqualStrings("alpha\ncycle", try mgr.serverNames(a));
    try std.testing.expectError(error.McpServerNotFound, mgr.ensureServer("absent"));
    try std.testing.expectEqual(@as(usize, 0), mgr.connectedCount());
    try std.testing.expect((try mgr.statuses(a))[0].err_msg == null);
    const hits = try mgr.searchServer(a, "alpha", "", 0);
    try std.testing.expect(std.mem.indexOf(u8, hits, "mcp__alpha__b") != null);
    try mgr.ensureServer("alpha");
    try std.testing.expectEqual(@as(usize, 1), mgr.connectedCount());
    try std.testing.expect((try mgr.statuses(a))[1].err_msg == null);
    try std.testing.expectError(error.McpRepeatedCursor, mgr.ensureServer("cycle"));
    try std.testing.expectError(error.McpNotConnected, mgr.ensureServer("cycle"));
    try std.testing.expectEqual(@as(usize, 2), mgr.tools.items.len);
    try std.testing.expectEqual(@as(usize, 2), (try mgr.statuses(a))[0].tool_count);
    try std.testing.expectEqual(@as(usize, 0), (try mgr.statuses(a))[1].tool_count);
    try std.testing.expectEqualStrings("mcp__alpha__a", mgr.tools.items[0].qualified_name);
    try std.testing.expectEqualStrings("done", try mgr.callQualified(a, "mcp__alpha__b", "{}"));
}

test "mcp: reject unending pages and oversized catalogs even when tools would be filtered" {
    const script =
        \\id=1
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*) echo '{"id":1,"result":{}}' ;;
        \\    *'"method":"tools/list"'*)
        \\      id=$((id + 1))
        \\      if [ "$0" = many ]; then
        \\        printf '{"id":2,"result":{"tools":['
        \\        i=0
        \\        while [ "$i" -lt 1024 ]; do printf '{"name":"x"},'; i=$((i + 1)); done
        \\        echo '{"name":"y"}]}}'
        \\      else
        \\        printf '{"id":%s,"result":{"tools":[],"nextCursor":"%s"}}\n' "$id" "$id"
        \\      fi ;;
        \\  esac
        \\done
    ;
    var mgr = Manager.init(std.testing.allocator, std.testing.io, .{ .timeout_ms = 3000 });
    defer mgr.deinit();
    try mgr.connectAll(&.{
        .{ .name = "pages", .command = "/bin/sh", .args = &.{ "-c", script } },
        .{ .name = "many", .command = "/bin/sh", .args = &.{ "-c", script, "many" }, .allowed_tools = &.{"allowed"} },
    });
    try std.testing.expectEqual(@as(usize, 0), mgr.connectedCount());
    try std.testing.expectEqual(max_catalog_pages + 2, mgr.conns.items[0].next_id);
    for (mgr.conns.items) |c| try std.testing.expectEqualStrings("McpCatalogTooLarge", c.err_msg.?);
}
