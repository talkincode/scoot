//! LLM backend adapter for OpenAI-compatible Chat Completions (`/v1/chat/completions`).
//!
//! Supports:
//!   - Native function calling (`tools` / `tool_calls`), including multiple tool calls per turn
//!   - Real-time SSE streaming (`stream: true`) with live `reasoning_content` and `content` callbacks
//!   - Automatic fallback parsing when a backend returns non-streaming JSON
//!   - Hard request deadlines via `std.Io.Select`
//!   - Works with OpenAI, omlx, Ollama, vLLM, DeepSeek, Qwen, OpenRouter, and compatible gateways
const std = @import("std");
const jsonio = @import("jsonio.zig");
const proc = @import("tools/proc.zig");

pub const Role = enum { system, user, assistant, tool };
pub const default_timeout_ms: u64 = 180_000;

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,
};

pub const ToolDef = struct {
    name: []const u8,
    description: []const u8,
    /// Raw JSON Schema object string for `function.parameters`.
    parameters_json: []const u8,
};

pub const Message = struct {
    role: Role,
    content: []const u8,
    /// Required when `role == .tool`.
    tool_call_id: ?[]const u8 = null,
    /// Present on `.assistant` messages that requested tool executions.
    tool_calls: []const ToolCall = &.{},
};

pub const RetryNotice = struct {
    reason: enum { rate_limit, server_error, context_length_exceeded, stream_options, length, blank },
    wait_ms: u32 = 0,
};

pub const StreamSink = struct {
    ctx: *anyopaque,
    on_reasoning: ?*const fn (*anyopaque, []const u8) void = null,
    on_content: ?*const fn (*anyopaque, []const u8) void = null,
    on_retry: ?*const fn (*anyopaque, RetryNotice) void = null,

    pub fn emitReasoning(self: StreamSink, chunk: []const u8) void {
        if (chunk.len == 0) return;
        if (self.on_reasoning) |f| f(self.ctx, chunk);
    }

    pub fn emitContent(self: StreamSink, chunk: []const u8) void {
        if (chunk.len == 0) return;
        if (self.on_content) |f| f(self.ctx, chunk);
    }
};

pub const ChatOptions = struct {
    cancellation: ?*proc.Cancellation = null,
    tools: []const ToolDef = &.{},
    temperature: ?f64 = null,
    stream: bool = true,
    sink: ?StreamSink = null,
    retry: ?*Retry = null,
    remaining_tokens: ?u64 = null,

    fn notifyRetry(self: ChatOptions, notice: RetryNotice) void {
        if (self.sink) |sink| if (sink.on_retry) |emit| emit(sink.ctx, notice);
    }
};

/// One budget per completion, shared with a possible smaller-context request.
/// This state is local only. It is never serialized into a Chat Completions body.
pub const Retry = struct {
    max_retries: u32 = 2,
    // A capability fallback is allowed only before the first completion.
    // Carry the chosen mode through compaction and subsequent tool turns.
    stream_options: enum { probe, keep, omit } = .probe,
    context_overflow: bool = false,
    rejected_size: ?usize = null,
    used: u8 = 0,
    deadline: ?std.Io.Clock.Timestamp = null,

    fn begin(self: *Retry, io: std.Io, timeout_ms: u64) void {
        const timeout = proc.effectiveTimeoutMs(timeout_ms, default_timeout_ms);
        const end = std.Io.Clock.Timestamp.fromNow(io, .{
            .clock = .awake,
            .raw = .fromMilliseconds(@intCast(@min(timeout, std.math.maxInt(i64)))),
        });
        // The earlier of this completion, a previous attempt and the whole task.
        if (self.deadline == null or end.raw.nanoseconds < self.deadline.?.raw.nanoseconds)
            self.deadline = end;
    }

    fn delay(self: *Retry, io: std.Io, after_seconds: u32) ?u32 {
        // Do not retry earlier than requested, even for a very long Retry-After.
        if (self.used >= @min(self.max_retries, 2) or after_seconds > 5) return null;
        const backoff: u32 = if (self.used == 0) 200 else 400;
        const ms = @max(backoff, after_seconds * 1000);
        if (self.deadline.?.durationFromNow(io).raw.toMilliseconds() <= ms) return null;
        self.used += 1;
        return ms;
    }
};

/// Per-model context window, output limit, and sampling parameters.
pub const ModelParams = struct {
    /// Model total context window in tokens (client-side compaction & UI display; not sent in JSON body).
    context_window: ?u32 = null,
    /// Max output tokens per completion (emitted as `max_tokens` unless `max_completion_tokens` is set).
    max_output_tokens: ?u32 = null,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    top_k: ?u32 = null,
    min_p: ?f64 = null,
    max_tokens: ?u32 = null,
    max_completion_tokens: ?u32 = null,
    presence_penalty: ?f64 = null,
    frequency_penalty: ?f64 = null,
    repetition_penalty: ?f64 = null,
    seed: ?i64 = null,
    reasoning_effort: ?[]const u8 = null,
    enable_thinking: ?bool = null,
    stop: []const []const u8 = &.{},

    pub fn effectiveMaxOutputTokens(self: ModelParams) ?u32 {
        return self.max_completion_tokens orelse self.max_tokens orelse self.max_output_tokens;
    }

    pub fn hasAny(self: ModelParams) bool {
        return self.context_window != null or
            self.max_output_tokens != null or
            self.temperature != null or
            self.top_p != null or
            self.top_k != null or
            self.min_p != null or
            self.max_tokens != null or
            self.max_completion_tokens != null or
            self.presence_penalty != null or
            self.frequency_penalty != null or
            self.repetition_penalty != null or
            self.seed != null or
            (self.reasoning_effort != null and self.reasoning_effort.?.len > 0) or
            self.enable_thinking != null or
            self.stop.len > 0;
    }

    /// Writes a compact single-line summary like `ctx=65536 out=4096 temp=0.6 top_p=0.9 thinking=off`.
    pub fn writeSummary(self: ModelParams, w: *std.Io.Writer) !void {
        var first = true;
        if (self.context_window) |v| {
            try writeSep(w, &first);
            try w.print("ctx={d}", .{v});
        }
        if (self.max_completion_tokens) |v| {
            try writeSep(w, &first);
            try w.print("max_comp={d}", .{v});
        } else if (self.max_tokens orelse self.max_output_tokens) |v| {
            try writeSep(w, &first);
            try w.print("out={d}", .{v});
        }
        if (self.temperature) |v| {
            try writeSep(w, &first);
            try w.print("temp={d:.2}", .{v});
        }
        if (self.top_p) |v| {
            try writeSep(w, &first);
            try w.print("top_p={d:.2}", .{v});
        }
        if (self.top_k) |v| {
            try writeSep(w, &first);
            try w.print("top_k={d}", .{v});
        }
        if (self.min_p) |v| {
            try writeSep(w, &first);
            try w.print("min_p={d:.2}", .{v});
        }
        if (self.presence_penalty) |v| {
            try writeSep(w, &first);
            try w.print("pres={d:.2}", .{v});
        }
        if (self.frequency_penalty) |v| {
            try writeSep(w, &first);
            try w.print("freq={d:.2}", .{v});
        }
        if (self.repetition_penalty) |v| {
            try writeSep(w, &first);
            try w.print("rep={d:.2}", .{v});
        }
        if (self.seed) |v| {
            try writeSep(w, &first);
            try w.print("seed={d}", .{v});
        }
        if (self.reasoning_effort) |v| if (v.len > 0) {
            try writeSep(w, &first);
            try w.print("reasoning={s}", .{v});
        };
        if (self.enable_thinking) |v| {
            try writeSep(w, &first);
            try w.print("thinking={s}", .{if (v) "on" else "off"});
        }
        if (self.stop.len > 0) {
            try writeSep(w, &first);
            try w.print("stop={d}", .{self.stop.len});
        }
    }

    fn writeSep(w: *std.Io.Writer, first: *bool) !void {
        if (!first.*) try w.writeByte(' ');
        first.* = false;
    }

    /// Parses and applies one `<key> <value>` override (pass `"unset"` / `"null"` / `"none"` for numeric fields to clear).
    pub fn setKeyValue(self: *ModelParams, arena: std.mem.Allocator, key: []const u8, raw_val: []const u8) !void {
        const val = std.mem.trim(u8, raw_val, " \t");
        const is_clear = std.ascii.eqlIgnoreCase(val, "unset") or std.ascii.eqlIgnoreCase(val, "null") or std.mem.eql(u8, val, "-");

        if (std.mem.eql(u8, key, "context_window") or std.mem.eql(u8, key, "context_length") or std.mem.eql(u8, key, "ctx")) {
            self.context_window = if (is_clear) null else std.fmt.parseInt(u32, val, 10) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "max_output_tokens") or std.mem.eql(u8, key, "out")) {
            self.max_output_tokens = if (is_clear) null else std.fmt.parseInt(u32, val, 10) catch return error.InvalidParamValue;
            self.max_tokens = null;
            return;
        }
        if (std.mem.eql(u8, key, "temperature") or std.mem.eql(u8, key, "temp")) {
            self.temperature = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "top_p")) {
            self.top_p = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "top_k")) {
            self.top_k = if (is_clear) null else std.fmt.parseInt(u32, val, 10) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "min_p")) {
            self.min_p = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "max_tokens")) {
            self.max_tokens = if (is_clear) null else std.fmt.parseInt(u32, val, 10) catch return error.InvalidParamValue;
            self.max_output_tokens = null;
            return;
        }
        if (std.mem.eql(u8, key, "max_completion_tokens")) {
            self.max_completion_tokens = if (is_clear) null else std.fmt.parseInt(u32, val, 10) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "presence_penalty")) {
            self.presence_penalty = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "frequency_penalty")) {
            self.frequency_penalty = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "repetition_penalty")) {
            self.repetition_penalty = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "seed")) {
            self.seed = if (is_clear) null else std.fmt.parseInt(i64, val, 10) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "reasoning_effort") or std.mem.eql(u8, key, "reasoning")) {
            self.reasoning_effort = if (is_clear) null else try arena.dupe(u8, val);
            return;
        }
        if (std.mem.eql(u8, key, "enable_thinking") or std.mem.eql(u8, key, "thinking")) {
            if (is_clear) {
                self.enable_thinking = null;
            } else if (std.ascii.eqlIgnoreCase(val, "true") or std.ascii.eqlIgnoreCase(val, "on") or std.mem.eql(u8, val, "1")) {
                self.enable_thinking = true;
            } else if (std.ascii.eqlIgnoreCase(val, "false") or std.ascii.eqlIgnoreCase(val, "off") or std.mem.eql(u8, val, "0")) {
                self.enable_thinking = false;
            } else {
                return error.InvalidParamValue;
            }
            return;
        }
        return error.UnknownParam;
    }

    fn isEmittedField(self: ModelParams, opts_temp: ?f64, key: []const u8) bool {
        if (std.mem.eql(u8, key, "temperature")) return (opts_temp orelse self.temperature) != null;
        if (std.mem.eql(u8, key, "top_p")) return self.top_p != null;
        if (std.mem.eql(u8, key, "top_k")) return self.top_k != null;
        if (std.mem.eql(u8, key, "min_p")) return self.min_p != null;
        if (std.mem.eql(u8, key, "max_tokens")) return self.max_completion_tokens == null and (self.max_tokens orelse self.max_output_tokens) != null;
        if (std.mem.eql(u8, key, "max_completion_tokens")) return self.max_completion_tokens != null;
        if (std.mem.eql(u8, key, "presence_penalty")) return self.presence_penalty != null;
        if (std.mem.eql(u8, key, "frequency_penalty")) return self.frequency_penalty != null;
        if (std.mem.eql(u8, key, "repetition_penalty")) return self.repetition_penalty != null;
        if (std.mem.eql(u8, key, "seed")) return self.seed != null;
        if (std.mem.eql(u8, key, "reasoning_effort")) return self.reasoning_effort != null and self.reasoning_effort.?.len > 0;
        if (std.mem.eql(u8, key, "stop")) return self.stop.len > 0;
        return false;
    }
};

pub const Usage = struct {
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    total_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    cached_known: bool = false,
    reasoning_tokens: u64 = 0,
    tokens_per_sec: f64 = 0,
    requests: u32 = 0,
    has_usage: bool = false,
    partial: bool = false,

    pub fn cacheLabel(self: Usage, buf: *[20]u8) []const u8 {
        if (!self.cached_known) return "?";
        return std.fmt.bufPrint(buf, "{d}", .{self.cached_tokens}) catch unreachable;
    }

    pub fn add(self: *Usage, other: Usage) void {
        // Count completions even if the gateway omits their usage. A known
        // later count must not turn an unknown cumulative cost into zero.
        self.cached_known = other.has_usage and other.cached_known and (self.requests == 0 or self.cached_known);
        self.requests +|= @max(other.requests, 1);
        if (!other.has_usage) {
            self.partial = true;
            return;
        }
        self.prompt_tokens +|= other.prompt_tokens;
        self.completion_tokens +|= other.completion_tokens;
        self.total_tokens +|= other.total_tokens;
        self.cached_tokens +|= other.cached_tokens;
        self.reasoning_tokens +|= other.reasoning_tokens;
        if (other.tokens_per_sec > 0) self.tokens_per_sec = other.tokens_per_sec;
        self.has_usage = true;
        self.partial = self.partial or other.partial;
    }
};

pub const Completion = struct {
    content: []const u8 = "",
    reasoning: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    finish_reason: []const u8 = "",
    id: []const u8 = "",
    usage: Usage = .{},

    // Empty is reserved for legacy streams terminated by [DONE] and for
    // embedded callbacks. A JSON response must supply an explicit reason.
    pub fn finishKind(self: *const Completion) enum { complete, cut, refused, invalid } {
        const reason = self.finish_reason;
        if (reason.len == 0 or std.mem.eql(u8, reason, "stop") or std.mem.eql(u8, reason, "end_turn")) return .complete;
        if (std.mem.eql(u8, reason, "tool_calls") and self.tool_calls.len > 0) return .complete;
        if (std.mem.eql(u8, reason, "length") or std.mem.eql(u8, reason, "max_tokens")) return .cut;
        if (std.mem.eql(u8, reason, "refusal") or std.mem.eql(u8, reason, "content_filter")) return .refused;
        return .invalid;
    }
};

pub const Client = struct {
    io: std.Io,
    base_url: []const u8,
    model: []const u8,
    api_key: []const u8 = "",
    timeout_ms: u64 = default_timeout_ms,
    ca_file: ?[]const u8 = null,
    params: ModelParams = .{},
    extra_body: ?std.json.Value = null,
    last_error_status: u16 = 0,
    last_error_body_buf: [2048]u8 = undefined,
    last_error_body_len: usize = 0,
    last_error_body_truncated: bool = false,

    pub fn init(io: std.Io, base_url: []const u8, model: []const u8, api_key: []const u8) Client {
        return .{ .io = io, .base_url = base_url, .model = model, .api_key = api_key };
    }

    pub fn lastErrorBody(self: *const Client) []const u8 {
        return self.last_error_body_buf[0..self.last_error_body_len];
    }

    /// Requests one completion, retrying only explicit transient HTTP refusals.
    /// The returned completion belongs to the arena.
    pub fn chat(
        self: *Client,
        arena: std.mem.Allocator,
        messages: []const Message,
        options: ChatOptions,
    ) !Completion {
        var opts = options;
        var local_retry: Retry = .{};
        const retry = opts.retry orelse &local_retry;
        retry.begin(self.io, self.timeout_ms);
        opts.retry = retry;
        if (retry.stream_options == .omit and opts.remaining_tokens != null) opts.stream = false;
        var body = buildRequestBody(arena, self.model, messages, opts, self.params, self.extra_body) catch |err| {
            self.clearLastError();
            return err;
        };
        if (retry.rejected_size) |size| {
            // JSON escaping, tool declarations and message framing all count.
            // Do not clear the original provider error on a no-op compression.
            const smaller = retry.context_overflow and body.len < size;
            retry.context_overflow = false;
            if (!smaller) return error.BackendError;
            opts.notifyRetry(.{ .reason = .context_length_exceeded });
        }
        self.clearLastError();
        const trimmed_base = std.mem.trimEnd(u8, self.base_url, "/");
        const url = try std.fmt.allocPrint(arena, "{s}/chat/completions", .{trimmed_base});

        var http_client: std.http.Client = .{ .allocator = arena, .io = self.io };
        defer http_client.deinit();

        if (self.ca_file) |path| {
            const ca_now = std.Io.Clock.real.now(self.io);
            http_client.ca_bundle.addCertsFromFilePathAbsolute(arena, self.io, ca_now, path) catch
                return error.CertificateBundleLoadFailure;
            http_client.now = ca_now;
        }

        const has_key = self.api_key.len > 0;
        const auth: []const u8 = if (has_key)
            try std.fmt.allocPrint(arena, "Bearer {s}", .{self.api_key})
        else
            "";

        const fetched = while (true) {
            try proc.checkCancel(opts.cancellation);
            const deadline = retry.deadline.?;
            if (deadline.durationFromNow(self.io).raw.nanoseconds <= 0)
                break FetchOutcome{ .timed_out = true };
            const result = executeWithTimeout(arena, self.io, &http_client, url, body, has_key, auth, opts, messages, deadline);
            try proc.checkCancel(opts.cancellation);
            // Only non-2xx HTTP responses read before any stream parser runs
            // can be retried. A broken stream or lost response is final.
            if (result.err != null or result.timed_out or result.status < 400) break result;
            switch (classifyFailure(arena, result.status, result.raw_error orelse "")) {
                .terminal => break result,
                .context => {
                    retry.context_overflow = retry.rejected_size == null;
                    retry.rejected_size = body.len;
                    break result;
                },
                .stream_options => {
                    if (!opts.stream or retry.stream_options != .probe) break result;
                    const wait_ms = if (result.retry_after == 0) 0 else retry.delay(self.io, result.retry_after) orelse break result;
                    retry.stream_options = .omit;
                    // A token budget needs a usage-bearing response. Do not
                    // start a stream whose usage trailer we cannot request.
                    if (opts.remaining_tokens != null) opts.stream = false;
                    body = try buildRequestBody(arena, self.model, messages, opts, self.params, self.extra_body);
                    opts.notifyRetry(.{ .reason = .stream_options, .wait_ms = wait_ms });
                    if (wait_ms > 0) try proc.delay(self.io, wait_ms, opts.cancellation);
                },
                .transient => {
                    const ms = retry.delay(self.io, result.retry_after) orelse break result;
                    opts.notifyRetry(.{ .reason = if (result.status == 429) .rate_limit else .server_error, .wait_ms = ms });
                    try proc.delay(self.io, ms, opts.cancellation);
                },
            }
        };

        if (fetched.timed_out) {
            self.rememberBackendResponse(0, "backend request exceeded hard timeout");
            return error.BackendError;
        }
        if (fetched.err) |e| {
            self.rememberBackendResponse(fetched.status, fetched.raw_error orelse e);
            return error.BackendError;
        }
        const code = fetched.status;
        if (code < 200 or code >= 300) {
            self.rememberBackendResponse(code, fetched.raw_error orelse "");
            if (code == 401 or code == 403) return error.Unauthorized;
            return error.BackendError;
        }
        return fetched.completion orelse {
            self.rememberBackendResponse(code, fetched.raw_error orelse "empty completion");
            return error.MalformedResponse;
        };
    }

    fn clearLastError(self: *Client) void {
        self.last_error_status = 0;
        self.last_error_body_len = 0;
        self.last_error_body_truncated = false;
    }

    fn rememberBackendResponse(self: *Client, status: u16, body: []const u8) void {
        self.last_error_status = status;
        const n = @min(body.len, self.last_error_body_buf.len);
        @memcpy(self.last_error_body_buf[0..n], body[0..n]);
        self.last_error_body_len = n;
        self.last_error_body_truncated = body.len > n;
    }
};

const Failure = enum { terminal, transient, context, stream_options };

fn rejectsStreamOptions(detail: std.json.ObjectMap) bool {
    // A mention in arbitrary prose, an invalid value or a different
    // parameter never authorizes changing the request.
    const p = detail.get("param") orelse std.json.Value.null;
    if (p != .null) {
        if (p != .string or !std.mem.eql(u8, p.string, "stream_options")) return false;
        for ([_][]const u8{ "code", "type" }) |key| {
            const code = detail.get(key) orelse continue;
            if (code == .string and (std.mem.eql(u8, code.string, "unsupported_parameter") or
                std.mem.eql(u8, code.string, "unknown_parameter"))) return true;
        }
    }
    const msg = detail.get("message") orelse return false;
    if (msg != .string) return false;
    const text = std.mem.trim(u8, msg.string, " .\r\n");
    for ([_][]const u8{ "unsupported parameter: ", "unknown parameter: ", "unrecognized request argument supplied: " }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(text, prefix) and
            std.mem.eql(u8, std.mem.trim(u8, text[prefix.len..], "'\"\x60"), "stream_options")) return true;
    }
    return std.ascii.eqlIgnoreCase(text, "stream_options is not supported") or
        std.ascii.eqlIgnoreCase(text, "stream_options not supported");
}

fn accountError(text: []const u8) bool {
    for ([_][]const u8{ "quota", "billing", "balance", "credit", "authentication", "unauthorized", "invalid_api_key", "permission_denied" }) |word| {
        if (std.ascii.findIgnoreCase(text, word) != null) return true;
    }
    return false;
}

fn classifyFailure(arena: std.mem.Allocator, status: u16, raw: []const u8) Failure {
    const fallback: Failure = switch (status) {
        400, 413, 422 => .terminal,
        429, 500, 502, 503, 504 => .transient,
        else => return .terminal,
    };
    // Some gateways return plain text or wrap permanent account failures in 5xx.
    if (accountError(raw)) return .terminal;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return fallback;
    if (root != .object) return fallback;
    const detail = root.object.get("error") orelse root;
    if (detail != .object) return fallback;
    for ([_][]const u8{ "message", "code", "type" }) |key| {
        const field = detail.object.get(key) orelse continue;
        if (field != .string) continue;
        // Check decoded provider fields too, in case of JSON escapes.
        if (accountError(field.string)) return .terminal;
        // An oversized HTTP body or a quoted error in prose alone does not
        // establish that the model context was exceeded.
        if (!std.mem.eql(u8, key, "message") and
            (std.mem.eql(u8, field.string, "context_length_exceeded") or
                std.mem.eql(u8, field.string, "context_window_exceeded") or
                std.mem.eql(u8, field.string, "model_context_window_exceeded")))
            return if (fallback == .terminal) .context else .terminal;
    }
    if ((status == 400 or status == 422) and rejectsStreamOptions(detail.object)) return .stream_options;
    return fallback;
}

fn retryAfter(head: std.http.Client.Response.Head) u32 {
    var headers = head.iterateHeaders();
    var seconds: u32 = 0;
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "retry-after")) continue;
        // Unsupported dates and malformed values must not cause an early retry.
        if (header.value.len == 0) return std.math.maxInt(u32);
        var value: u32 = 0;
        for (header.value) |c| {
            if (!std.ascii.isDigit(c) or value > 5) return std.math.maxInt(u32);
            value = value * 10 + (c - '0');
        }
        seconds = @max(value, seconds);
    }
    return seconds;
}

const FetchOutcome = struct {
    status: u16 = 0,
    retry_after: u32 = 0,
    completion: ?Completion = null,
    timed_out: bool = false,
    err: ?[]const u8 = null,
    raw_error: ?[]const u8 = null,
};

fn executeWithTimeout(
    arena: std.mem.Allocator,
    io: std.Io,
    http_client: *std.http.Client,
    url: []const u8,
    body: []u8,
    has_key: bool,
    auth: []const u8,
    opts: ChatOptions,
    history: []const Message,
    deadline: std.Io.Clock.Timestamp,
) FetchOutcome {
    const Outcome = union(enum) { done: FetchOutcome, timed_out: void };
    var buf: [2]Outcome = undefined;
    var sel = std.Io.Select(Outcome).init(io, &buf);

    sel.concurrent(.done, doChatRequest, .{ arena, http_client, url, body, has_key, auth, opts, history }) catch |err| {
        return .{ .err = @errorName(err) };
    };
    sel.concurrent(.timed_out, proc.sleepUntil, .{ io, deadline, opts.cancellation }) catch |err| {
        sel.cancelDiscard();
        return .{ .err = @errorName(err) };
    };

    const winner = sel.await() catch |err| {
        sel.cancelDiscard();
        return .{ .err = @errorName(err) };
    };
    sel.cancelDiscard();

    return switch (winner) {
        .done => |r| r,
        .timed_out => .{ .timed_out = true },
    };
}

fn doChatRequest(
    arena: std.mem.Allocator,
    http_client: *std.http.Client,
    url: []const u8,
    body: []u8,
    has_key: bool,
    auth: []const u8,
    opts: ChatOptions,
    history: []const Message,
) FetchOutcome {
    const uri = std.Uri.parse(url) catch |e| return .{ .err = @errorName(e) };
    const extra_headers: []const std.http.Header = if (opts.stream)
        &.{.{ .name = "Accept", .value = "text/event-stream, application/json" }}
    else
        &.{.{ .name = "Accept", .value = "application/json" }};

    var req = http_client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .authorization = if (has_key) .{ .override = auth } else .default,
            .accept_encoding = .omit,
        },
        .extra_headers = extra_headers,
    }) catch |e| return .{ .err = @errorName(e) };
    defer req.deinit();

    req.sendBodyComplete(body) catch |e| return .{ .err = @errorName(e) };

    var redirect_buf: [4096]u8 = undefined;
    var response = req.receiveHead(&redirect_buf) catch |e| return .{ .err = @errorName(e) };

    const status = @backingInt(response.head.status);
    const is_sse = if (response.head.content_type) |ct|
        std.mem.indexOf(u8, ct, "text/event-stream") != null
    else
        false;

    // Header strings stop being valid once the body reader starts.
    const after = if (status >= 400) retryAfter(response.head) else 0;
    var transfer_buf: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buf);

    if (status < 200 or status >= 300) {
        const err_body = reader.allocRemaining(arena, .limited(64 * 1024)) catch |e|
            return .{ .status = status, .err = @errorName(e) };
        return .{ .status = status, .raw_error = err_body, .retry_after = after };
    }

    if (is_sse) {
        const comp = readSseStream(arena, reader, opts.sink, history) catch |e|
            return .{ .status = status, .err = @errorName(e) };
        return .{ .status = status, .completion = comp };
    }

    // A gateway can ignore stream:true or omit the SSE content type. Use the
    // same checks for both JSON paths. Never surface the raw 2xx body on a
    // protocol error: it can contain private text or tool arguments.
    const body_bytes = reader.allocRemaining(arena, .limited(8 * 1024 * 1024)) catch |e|
        return .{ .status = status, .err = @errorName(e) };
    const trimmed = std.mem.trimStart(u8, body_bytes, " \t\r\n");
    if (opts.stream and !std.mem.startsWith(u8, trimmed, "{")) {
        var buffered = std.Io.Reader.fixed(body_bytes);
        const comp = readSseStream(arena, &buffered, opts.sink, history) catch |e|
            return .{ .status = status, .err = @errorName(e) };
        return .{ .status = status, .completion = comp };
    }
    const comp = parseJsonResponse(arena, trimmed, history) catch |e|
        return .{ .status = status, .err = @errorName(e) };
    if (opts.sink) |sink| {
        const kind = comp.finishKind();
        if (kind == .complete or (kind == .cut and comp.tool_calls.len == 0)) {
            sink.emitReasoning(comp.reasoning);
            sink.emitContent(comp.content);
        }
    }
    return .{ .status = status, .completion = comp };
}

/// Builds a Chat Completions JSON request body.
pub fn buildRequestBody(
    arena: std.mem.Allocator,
    model: []const u8,
    messages: []const Message,
    opts: ChatOptions,
    params: ModelParams,
    extra_body: ?std.json.Value,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;

    try w.writeAll("{\"model\":");
    try jsonio.writeString(w, model);
    if (opts.stream) {
        try w.writeAll(",\"stream\":true");
        if (opts.retry == null or opts.retry.?.stream_options != .omit)
            try w.writeAll(",\"stream_options\":{\"include_usage\":true}");
    } else {
        try w.writeAll(",\"stream\":false");
    }
    if (opts.temperature orelse params.temperature) |t| try w.print(",\"temperature\":{d}", .{t});
    if (params.top_p) |v| try w.print(",\"top_p\":{d}", .{v});
    if (params.top_k) |v| try w.print(",\"top_k\":{d}", .{v});
    if (params.min_p) |v| try w.print(",\"min_p\":{d}", .{v});
    if (opts.remaining_tokens) |left| {
        // This bounds generation only. Usage reconciles the input cost after
        // the request. Respect either spelling, including provider overrides.
        var cap = @min(left, params.effectiveMaxOutputTokens() orelse std.math.maxInt(u32));
        var modern = params.max_completion_tokens != null;
        if (extra_body) |extra| {
            if (extra == .object) {
                if (jsonU64(extra.object, "max_tokens")) |n| cap = @min(cap, n);
                if (jsonU64(extra.object, "max_completion_tokens")) |n| {
                    cap = @min(cap, n);
                    modern = true;
                }
            }
        }
        try w.print(",\"{s}\":{d}", .{ if (modern) "max_completion_tokens" else "max_tokens", cap });
    } else if (params.max_completion_tokens) |v| {
        try w.print(",\"max_completion_tokens\":{d}", .{v});
    } else if (params.max_tokens orelse params.max_output_tokens) |v| {
        try w.print(",\"max_tokens\":{d}", .{v});
    }
    if (params.presence_penalty) |v| try w.print(",\"presence_penalty\":{d}", .{v});
    if (params.frequency_penalty) |v| try w.print(",\"frequency_penalty\":{d}", .{v});
    if (params.repetition_penalty) |v| try w.print(",\"repetition_penalty\":{d}", .{v});
    if (params.seed) |v| try w.print(",\"seed\":{d}", .{v});
    if (params.reasoning_effort) |v| if (v.len > 0) {
        try w.writeAll(",\"reasoning_effort\":");
        try jsonio.writeString(w, v);
    };
    if (params.stop.len > 0) {
        try w.writeAll(",\"stop\":[");
        for (params.stop, 0..) |s, si| {
            if (si != 0) try w.writeByte(',');
            try jsonio.writeString(w, s);
        }
        try w.writeByte(']');
    }
    // Emit `chat_template_kwargs.enable_thinking` unless user already provided `chat_template_kwargs` in extra_body.
    const extra_has_ctk = if (extra_body) |eb| (eb == .object and eb.object.contains("chat_template_kwargs")) else false;
    if (params.enable_thinking) |et| {
        if (!extra_has_ctk) {
            try w.print(",\"chat_template_kwargs\":{{\"enable_thinking\":{s}}}", .{if (et) "true" else "false"});
        }
    }

    try w.writeAll(",\"messages\":[");
    for (messages, 0..) |m, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"role\":\"");
        try w.writeAll(@tagName(m.role));
        try w.writeAll("\",\"content\":");
        try jsonio.writeString(w, m.content);
        if (m.role == .tool) {
            if (m.tool_call_id) |cid| {
                try w.writeAll(",\"tool_call_id\":");
                try jsonio.writeString(w, cid);
            }
        }
        if (m.role == .assistant and m.tool_calls.len > 0) {
            try w.writeAll(",\"tool_calls\":[");
            for (m.tool_calls, 0..) |tc, j| {
                if (j != 0) try w.writeByte(',');
                try w.writeAll("{\"id\":");
                try jsonio.writeString(w, tc.id);
                try w.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
                try jsonio.writeString(w, tc.name);
                try w.writeAll(",\"arguments\":");
                try jsonio.writeString(w, tc.arguments);
                try w.writeAll("}}");
            }
            try w.writeByte(']');
        }
        try w.writeByte('}');
    }
    try w.writeByte(']');

    if (opts.tools.len > 0) {
        try w.writeAll(",\"tools\":[");
        for (opts.tools, 0..) |t, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
            try jsonio.writeString(w, t.name);
            try w.writeAll(",\"description\":");
            try jsonio.writeString(w, t.description);
            try w.writeAll(",\"parameters\":");
            try w.writeAll(t.parameters_json);
            try w.writeAll("}}");
        }
        try w.writeByte(']');
    }

    if (extra_body) |extra| try writeExtraBody(w, extra, params, opts);
    try w.writeByte('}');
    return aw.writer.buffered();
}

fn writeExtraBody(w: *std.Io.Writer, extra: std.json.Value, params: ModelParams, opts: ChatOptions) !void {
    if (extra != .object) return;
    var it = extra.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        // Scoot can execute a batch of tools, but only from one candidate.
        if (std.mem.eql(u8, key, "n")) {
            const n = entry.value_ptr.*;
            if (n != .integer or n.integer != 1) return error.UnsupportedChoiceCount;
        }
        if (isReservedRequestField(key) or params.isEmittedField(opts.temperature, key)) continue;
        if (opts.remaining_tokens != null and (std.mem.eql(u8, key, "max_tokens") or std.mem.eql(u8, key, "max_completion_tokens"))) continue;
        try w.writeByte(',');
        try jsonio.writeString(w, key);
        try w.writeByte(':');
        try w.print("{f}", .{std.json.fmt(entry.value_ptr.*, .{})});
    }
}

fn isReservedRequestField(key: []const u8) bool {
    return std.mem.eql(u8, key, "model") or
        std.mem.eql(u8, key, "messages") or
        std.mem.eql(u8, key, "tools") or
        std.mem.eql(u8, key, "stream") or
        std.mem.eql(u8, key, "stream_options");
}

pub const max_tool_calls = 64;

fn toolId(item: std.json.ObjectMap) ![]const u8 {
    const raw = item.get("id") orelse return "";
    return switch (raw) {
        .null => "",
        .string => raw.string,
        else => error.MalformedResponse,
    };
}

pub fn hasCallId(calls: []const ToolCall, id: []const u8) bool {
    for (calls) |call| if (std.mem.eql(u8, call.id, id)) return true;
    return false;
}

// Reserve every provider ID before filling gaps, including IDs supplied later
// in the batch. Never manufacture a reference to a tool in the request history.
fn fillCallIds(arena: std.mem.Allocator, calls: []ToolCall, history: []const Message) !void {
    var next: usize = 0;
    for (calls, 0..) |*call, i| {
        if (call.id.len != 0) {
            if (hasCallId(calls[0..i], call.id)) return error.AmbiguousToolCall;
            continue;
        }
        next = @max(next, i);
        search: while (true) {
            var buf: [32]u8 = undefined;
            const id = try std.fmt.bufPrint(&buf, "call_{d}", .{next});
            next += 1;
            if (hasCallId(calls, id)) continue;
            for (history) |m| {
                if (hasCallId(m.tool_calls, id) or std.mem.eql(u8, m.tool_call_id orelse "", id)) continue :search;
            }
            call.id = try arena.dupe(u8, id);
            break;
        }
    }
}

// A choice is an alternative reply, not a parallel tool slot. Check the
// outer index on every frame before merging any of its inner tool deltas.
fn singleChoice(choices: std.json.Value) !std.json.ObjectMap {
    if (choices != .array or choices.array.items.len == 0) return error.MalformedResponse;
    if (choices.array.items.len != 1) return error.AmbiguousChoice;
    const choice = choices.array.items[0];
    if (choice != .object) return error.MalformedResponse;
    if (choice.object.get("index")) |idx| {
        if (idx != .integer or idx.integer != 0) return error.AmbiguousChoice;
    }
    return choice.object;
}

const PartialToolCall = struct {
    id: []const u8 = "",
    // Each bit tracks an index used by this call. Some gateways reuse an
    // index for another ID, making subsequent index-only deltas ambiguous.
    indices: u64 = 0,
    order: usize,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,
};

const SseAccumulator = struct {
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    tool_calls: std.ArrayList(PartialToolCall) = .empty,
    finish_reason: []const u8 = "",
    id: []const u8 = "",
    usage: Usage = .{},
    got_any_chunk: bool = false,
    done: bool = false,
    refused: bool = false,

    fn feedData(self: *SseAccumulator, arena: std.mem.Allocator, data: []const u8, sink: ?StreamSink) !bool {
        const payload = std.mem.trim(u8, data, " \t");
        if (payload.len == 0) return false;
        if (std.mem.eql(u8, payload, "[DONE]")) {
            self.done = true;
            return true;
        }

        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch |err| switch (err) {
            error.UnexpectedEndOfInput => return err,
            else => return error.MalformedResponse,
        };
        if (parsed == .null) return false; // JSON null keepalive from some gateways.
        if (parsed != .object) return error.MalformedResponse;
        if (parsed.object.get("error")) |e| if (e != .null) return error.IncompleteStream;
        self.got_any_chunk = true;

        if (parsed.object.get("id")) |iv| {
            if (iv == .string and iv.string.len > 0) self.id = iv.string;
        }
        if (parsed.object.get("usage")) |uv| {
            const parsed_u = parseUsageValue(uv);
            if (parsed_u.has_usage) self.usage = parsed_u;
        }
        if (hasRefusal(parsed.object)) self.refused = true;
        const choices = parsed.object.get("choices") orelse std.json.Value.null;
        // Null choice keepalives can carry usage, even after finish_reason.
        // Never skip an error, action, truncation or multiple candidates.
        if (choices == .null or (choices == .array and (choices.array.items.len == 0 or
            (choices.array.items.len == 1 and choices.array.items[0] == .null))))
        {
            for ([_][]const u8{ "delta", "message", "finish_reason", "tool_calls", "function_call", "refusal", "content" }) |key| {
                if (parsed.object.get(key)) |v| if (v != .null) return error.MalformedResponse;
            }
            return false;
        }
        const choice = try singleChoice(choices);
        // A later frame must not overwrite a truncation or add tools to a
        // finished reply. Metadata and usage-only frames returned above.
        if (self.finish_reason.len != 0) return error.IncompleteStream;

        if (choice.get("finish_reason")) |fr| {
            if (fr != .null and fr != .string) return error.MalformedResponse;
            if (fr == .string and fr.string.len > 0) self.finish_reason = fr.string;
        }
        if (hasRefusal(choice)) self.refused = true;
        const delta_val = choice.get("delta") orelse return false;
        if (delta_val != .object) return false;
        const delta = delta_val.object;
        if (hasRefusal(delta)) self.refused = true;

        if (delta.get("reasoning_content") orelse delta.get("reasoning")) |rv| {
            if (rv == .string and rv.string.len > 0) {
                try self.reasoning.appendSlice(arena, rv.string);
                if (sink) |s| s.emitReasoning(rv.string);
            }
        }
        if (delta.get("content")) |cv| {
            if (cv == .string and cv.string.len > 0) {
                try self.content.appendSlice(arena, cv.string);
                if (sink) |s| s.emitContent(cv.string);
            }
        }
        if (delta.get("tool_calls")) |tcs| {
            if (tcs != .null and tcs != .array) return error.MalformedResponse;
            if (tcs == .array) for (tcs.array.items) |item| {
                try self.mergeToolCallDelta(arena, item);
            };
        }
        return false;
    }

    fn slot(self: *SseAccumulator, arena: std.mem.Allocator, item: std.json.ObjectMap) !*PartialToolCall {
        const id = try toolId(item);
        const raw = item.get("index") orelse .null;
        const calls = self.tool_calls.items;
        var order = calls.len;
        var bit: u64 = 0;
        if (raw != .null) {
            if (raw != .integer or raw.integer < 0 or raw.integer >= max_tool_calls) return error.MalformedResponse;
            order = @intCast(raw.integer);
            bit = @as(u64, 1) << @intCast(order);
        }

        // Prefer an explicit ID, even when its index has changed. Without
        // one we need exactly one possible owner, never just the last call.
        if (id.len > 0) {
            for (calls) |*call| {
                if (std.mem.eql(u8, call.id, id)) {
                    call.indices |= bit;
                    return call;
                }
            }
        }
        var matching: ?*PartialToolCall = null;
        for (calls) |*call| {
            if (id.len != 0 and call.id.len != 0) continue;
            if (bit != 0 and call.indices & bit == 0) {
                // The first fragment can omit its index on single-call streams.
                if (bit != 1 or calls.len != 1 or call.indices != 0) continue;
            }
            if (matching != null) return error.AmbiguousToolCall;
            matching = call;
        }
        if (matching) |call| {
            if (id.len != 0) call.id = id;
            call.indices |= bit;
            return call;
        }

        if (calls.len >= max_tool_calls) return error.MalformedResponse;
        var pos = calls.len;
        while (pos > 0 and calls[pos - 1].order > order) pos -= 1;
        try self.tool_calls.insert(arena, pos, .{ .id = id, .indices = bit, .order = order });
        return &self.tool_calls.items[pos];
    }

    fn mergeToolCallDelta(self: *SseAccumulator, arena: std.mem.Allocator, item: std.json.Value) !void {
        if (item != .object) return error.MalformedResponse;
        const tc = try self.slot(arena, item.object);
        const fv = item.object.get("function") orelse return;
        if (fv != .object) return error.MalformedResponse;
        if (fv.object.get("name")) |nv| {
            if (nv != .null and nv != .string) return error.MalformedResponse;
            if (nv == .string and nv.string.len != 0) {
                // Permit split names, but not a second declaration under one ID.
                if (tc.name.items.len != 0 and (tc.arguments.items.len != 0 or @popCount(tc.indices) > 1 or
                    std.mem.eql(u8, tc.name.items, nv.string))) return error.AmbiguousToolCall;
                try tc.name.appendSlice(arena, nv.string);
            }
        }
        if (fv.object.get("arguments")) |av| {
            if (av != .string) return error.MalformedResponse;
            try tc.arguments.appendSlice(arena, av.string);
        }
    }

    fn finish(self: *SseAccumulator, arena: std.mem.Allocator, history: []const Message) !Completion {
        // Accept older gateways with just [DONE] or just a finish reason, but
        // never interpret an interrupted stream as a decision to stop.
        if (!self.done and self.finish_reason.len == 0) return error.IncompleteStream;
        var calls: std.ArrayList(ToolCall) = .empty;
        for (self.tool_calls.items) |tc| {
            if (tc.name.items.len == 0 or tc.order >= self.tool_calls.items.len) return error.MalformedResponse;
            const args = if (tc.arguments.items.len > 0) tc.arguments.items else "{}";
            try calls.append(arena, .{
                .id = tc.id,
                .name = tc.name.items,
                .arguments = args,
            });
        }
        try fillCallIds(arena, calls.items, history);
        return .{
            .content = self.content.items,
            .reasoning = self.reasoning.items,
            .tool_calls = calls.items,
            .finish_reason = if (self.refused) "refusal" else self.finish_reason,
            .id = self.id,
            .usage = self.usage,
        };
    }
};

const max_sse_event = 8 * 1024 * 1024;

fn readSseLine(reader: *std.Io.Reader, spill: *std.Io.Writer.Allocating) !?[]const u8 {
    const line = reader.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => blk: {
            // Allow "data: " and CR, plus one byte to detect an oversized line.
            spill.clearRetainingCapacity();
            _ = reader.streamDelimiterLimit(&spill.writer, '\n', .limited(max_sse_event + 8)) catch |e| switch (e) {
                error.StreamTooLong => return error.SseEventTooLarge,
                else => return e,
            };
            if (reader.bufferedLen() != 0) reader.toss(1);
            break :blk spill.written();
        },
        else => return err,
    };
    return std.mem.trimEnd(u8, line orelse return null, "\r");
}

fn readSseStream(arena: std.mem.Allocator, reader: *std.Io.Reader, sink: ?StreamSink, history: []const Message) !Completion {
    var acc: SseAccumulator = .{};
    var spill = std.Io.Writer.Allocating.init(arena);
    var event: std.ArrayList(u8) = .empty;
    var scanner = std.json.Scanner.initStreaming(arena);
    defer scanner.deinit();
    while (try readSseLine(reader, &spill)) |line| {
        const n = event.items.len;
        if (line.len == 0 and n != 0) return error.MalformedResponse;
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const value = line["data:".len..];
        const data = if (value.len > 0 and value[0] == ' ') value[1..] else value;
        if (n + @intFromBool(n != 0) + data.len > max_sse_event) return error.SseEventTooLarge;
        // Accept adjacent complete JSON frames even without blank lines.
        if (n == 0) {
            if (acc.feedData(arena, data, sink)) |done| {
                if (done) break;
                continue;
            } else |err| if (err != error.UnexpectedEndOfInput) return err;
        } else try event.append(arena, '\n');
        try event.appendSlice(arena, data);

        // Only scan newly appended data. Re-parsing the entire partial event
        // for every data line would be quadratic for pretty-printed JSON.
        scanner.feedInput(event.items[n..]);
        scanner.skipUntilStackHeight(0) catch |err| switch (err) {
            error.BufferUnderrun => continue,
            else => return error.MalformedResponse,
        };
        scanner.deinit();
        scanner = std.json.Scanner.initStreaming(arena);
        _ = try acc.feedData(arena, event.items, sink);
        event.clearRetainingCapacity();
    }
    if (event.items.len != 0 or !acc.got_any_chunk) return error.MalformedResponse;
    return acc.finish(arena, history);
}

pub fn parseSsePayload(arena: std.mem.Allocator, payload: []const u8, sink: ?StreamSink) !Completion {
    var reader = std.Io.Reader.fixed(payload);
    return readSseStream(arena, &reader, sink, &.{});
}

/// Parses a standard non-streaming Chat Completions response JSON.
pub fn parseNonStreaming(arena: std.mem.Allocator, body: []const u8) !Completion {
    return parseJsonResponse(arena, body, &.{});
}

fn parseJsonResponse(arena: std.mem.Allocator, body: []const u8, history: []const Message) !Completion {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return error.MalformedResponse;
    if (parsed != .object) return error.MalformedResponse;

    if (parsed.object.get("error")) |e| if (e != .null) return error.BackendReportedError;
    const id = if (parsed.object.get("id")) |iv| (if (iv == .string) iv.string else "") else "";
    const choice = try singleChoice(parsed.object.get("choices") orelse return error.MalformedResponse);
    const reason = choice.get("finish_reason") orelse return error.IncompleteReply;
    if (reason != .string or reason.string.len == 0) return error.IncompleteReply;
    const msg_val = choice.get("message") orelse return error.MalformedResponse;
    if (msg_val != .object) return error.MalformedResponse;
    const msg = msg_val.object;

    const content = if (msg.get("content")) |cv| (if (cv == .string) cv.string else "") else "";
    const reasoning = if (msg.get("reasoning_content") orelse msg.get("reasoning")) |rv|
        (if (rv == .string) rv.string else "")
    else
        "";

    var calls: std.ArrayList(ToolCall) = .empty;
    if (msg.get("tool_calls")) |tcs| {
        if (tcs != .null and tcs != .array) return error.MalformedResponse;
        if (tcs == .array) {
            if (tcs.array.items.len > max_tool_calls) return error.MalformedResponse;
            for (tcs.array.items) |item| {
                if (item != .object) return error.MalformedResponse;
                const fv = item.object.get("function") orelse return error.MalformedResponse;
                if (fv != .object) return error.MalformedResponse;
                const nv = fv.object.get("name") orelse return error.MalformedResponse;
                if (nv != .string or nv.string.len == 0) return error.MalformedResponse;
                const call_id = try toolId(item.object);
                const args = if (fv.object.get("arguments")) |av|
                    (if (av == .string) av.string else return error.MalformedResponse)
                else
                    "{}";
                try calls.append(arena, .{
                    .id = call_id,
                    .name = nv.string,
                    .arguments = args,
                });
            }
        }
    }

    try fillCallIds(arena, calls.items, history);
    const usage = if (parsed.object.get("usage")) |uv| parseUsageValue(uv) else Usage{};
    const reply = Completion{
        .content = content,
        .reasoning = reasoning,
        .tool_calls = calls.items,
        .finish_reason = if (hasRefusal(msg) or hasRefusal(choice) or hasRefusal(parsed.object)) "refusal" else reason.string,
        .id = id,
        .usage = usage,
    };
    if (reply.finishKind() == .invalid) return error.IncompleteReply;
    return reply;
}

fn hasRefusal(obj: std.json.ObjectMap) bool {
    // Some adapters wrap refusals as typed content parts.
    if (obj.get("content")) |content| {
        if (content == .array) for (content.array.items) |part| {
            if (part != .object) continue;
            const kind = part.object.get("type") orelse continue;
            if (kind == .string and std.mem.eql(u8, kind.string, "refusal")) return true;
        };
    }
    const v = obj.get("refusal") orelse return false;
    // Gateways also use objects or arrays. Never interpret an unfamiliar
    // refusal payload as permission to dispatch accompanying calls.
    return v != .null and (v != .string or v.string.len != 0);
}

fn jsonU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .float => |f| if (f >= 0 and f < 0x1p64 and @trunc(f) == f) @intFromFloat(f) else null,
        else => null,
    };
}

fn jsonF64(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

fn cachedInput(obj: std.json.ObjectMap) ?u64 {
    const prompt = obj.get("prompt_tokens") orelse obj.get("input_tokens") orelse return null;
    if (prompt != .integer or prompt.integer < 0) return null;
    var count = obj.get("prompt_cache_hit_tokens");
    if (obj.get("prompt_tokens_details")) |details| {
        if (details != .object) return null;
        if (details.object.get("cached_tokens")) |nested| count = nested;
    }
    const n = count orelse return null;
    if (n != .integer or n.integer < 0 or n.integer > prompt.integer) return null;
    return @intCast(n.integer);
}

fn parseUsageValue(val: std.json.Value) Usage {
    if (val != .object) return .{};
    const obj = val.object;
    const input = jsonU64(obj, "prompt_tokens") orelse jsonU64(obj, "input_tokens");
    const output = jsonU64(obj, "completion_tokens") orelse jsonU64(obj, "output_tokens");
    const pt = input orelse 0;
    const ct = output orelse 0;
    const reported = jsonU64(obj, "total_tokens") orelse 0;
    const tt = @max(reported, pt +| ct);
    if (tt == 0) return .{};

    const cached = cachedInput(obj);
    var reasoning: u64 = 0;
    if (obj.get("completion_tokens_details")) |cd| {
        if (cd == .object) reasoning = jsonU64(cd.object, "reasoning_tokens") orelse 0;
    }
    const tps = jsonF64(obj, "generation_tokens_per_second") orelse 0;

    return .{
        .prompt_tokens = pt,
        .completion_tokens = ct,
        .total_tokens = tt,
        .partial = (input == null or output == null) and reported < tt,
        .cached_tokens = cached orelse 0,
        .cached_known = cached != null,
        .reasoning_tokens = reasoning,
        .tokens_per_sec = tps,
        .requests = 1,
        .has_usage = true,
    };
}

test "buildRequestBody serializes messages, tool_calls, tool results, and tools" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tc = [_]ToolCall{.{ .id = "call_1", .name = "bash", .arguments = "{\"command\":\"ls\"}" }};
    const msgs = [_]Message{
        .{ .role = .system, .content = "sys" },
        .{ .role = .user, .content = "list files" },
        .{ .role = .assistant, .content = "", .tool_calls = &tc },
        .{ .role = .tool, .tool_call_id = "call_1", .content = "README.md" },
    };
    const tools = [_]ToolDef{
        .{
            .name = "bash",
            .description = "Run shell command",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"]}",
        },
    };

    const stops = [_][]const u8{"END"};
    const params = ModelParams{
        .context_window = 65536,
        .max_output_tokens = 2048,
        .temperature = 0.25,
        .top_p = 0.9,
        .top_k = 20,
        .min_p = 0.05,
        .repetition_penalty = 1.05,
        .seed = 42,
        .reasoning_effort = "low",
        .enable_thinking = false,
        .stop = &stops,
    };
    const body = try buildRequestBody(arena, "Qwen4-35B-A3B-4bit", &msgs, .{ .tools = &tools, .stream = true }, params, null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    try std.testing.expectEqualStrings("Qwen4-35B-A3B-4bit", parsed.object.get("model").?.string);
    try std.testing.expect(parsed.object.get("stream").?.bool);
    try std.testing.expect(parsed.object.get("context_window") == null); // client-side only
    try std.testing.expectEqual(@as(f64, 0.25), parsed.object.get("temperature").?.float);
    try std.testing.expectEqual(@as(f64, 0.9), parsed.object.get("top_p").?.float);
    try std.testing.expectEqual(@as(i64, 20), parsed.object.get("top_k").?.integer);
    try std.testing.expectEqual(@as(i64, 2048), parsed.object.get("max_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 42), parsed.object.get("seed").?.integer);
    try std.testing.expectEqualStrings("low", parsed.object.get("reasoning_effort").?.string);
    try std.testing.expect(!parsed.object.get("chat_template_kwargs").?.object.get("enable_thinking").?.bool);
    try std.testing.expectEqualStrings("END", parsed.object.get("stop").?.array.items[0].string);
    try std.testing.expectEqual(@as(usize, 4), parsed.object.get("messages").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), parsed.object.get("tools").?.array.items.len);
}

test "streamed calls follow IDs across omitted and reused indices" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const begin =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"B","function":{"name":"bash","arguments":"{\"command\":\""}},{"index":0,"id":"A","function":{"name":"bash","arguments":"{\"command\":\""}}]}}]}
        \\
    ;
    const tails =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"B","function":{"arguments":"b\"}"}},{"id":"A","function":{"arguments":"a\"}"}}]}}]}
    ;
    const finish = "\ndata: {\"choices\":[{\"finish_reason\":\"tool_calls\"}]}\n";
    const reply = try parseSsePayload(arena, begin ++ tails ++ finish, null);
    try std.testing.expectEqual(2, reply.tool_calls.len);
    try std.testing.expectEqualStrings("A", reply.tool_calls[0].id);
    try std.testing.expectEqualStrings("{\"command\":\"a\"}", reply.tool_calls[0].arguments);
    try std.testing.expectEqualStrings("B", reply.tool_calls[1].id);
    try std.testing.expectEqualStrings("{\"command\":\"b\"}", reply.tool_calls[1].arguments);

    const anonymous =
        \\data: {"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"x\"}"}}]}}]}
    ;
    try std.testing.expectError(error.AmbiguousToolCall, parseSsePayload(arena, begin ++ anonymous, null));
    const reused =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"?"}}]}}]}
    ;
    try std.testing.expectError(error.AmbiguousToolCall, parseSsePayload(arena, begin ++ tails ++ "\n" ++ reused, null));
    try std.testing.expectError(error.IncompleteStream, parseSsePayload(arena, begin ++ tails ++ finish ++ reused, null));
}

test "streamed calls accept missing indices and enforce both count and index limits" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const single =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":null,"function":{"name":"file_"}}]}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"A","function":{"name":"read","arguments":"{}"}}]}}]}
        \\data: [DONE]
    ;
    const reply = try parseSsePayload(arena, single, null);
    try std.testing.expectEqualStrings("file_read", reply.tool_calls[0].name);
    try std.testing.expectEqualStrings("A", reply.tool_calls[0].id);
    const duplicated =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"x","function":{"name":"file_"}},{"index":1,"id":"x","function":{"name":"write","arguments":"{}"}}]}}]}
        \\data: [DONE]
    ;
    try std.testing.expectError(error.AmbiguousToolCall, parseSsePayload(arena, duplicated, null));
    const invalid =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":64,"function":{"name":"x"}}]}}]}
    ;
    try std.testing.expectError(error.MalformedResponse, parseSsePayload(arena, invalid, null));
    var acc: SseAccumulator = .{};
    for (0..max_tool_calls) |n| {
        const row = try std.fmt.allocPrint(arena, "{{\"id\":\"id{d}\",\"index\":0,\"function\":{{\"name\":\"x\"}}}}", .{n});
        try acc.mergeToolCallDelta(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, row, .{}));
    }
    const excess = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"id\":\"excess\"}", .{});
    try std.testing.expectError(error.MalformedResponse, acc.mergeToolCallDelta(arena, excess));
}

test "synthetic IDs avoid request history and later supplied IDs in both formats" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const history = [_]Message{
        .{ .role = .assistant, .content = "", .tool_calls = &.{.{ .name = "x", .id = "call_0", .arguments = "{}" }} },
        .{ .role = .tool, .content = "ok", .tool_call_id = "call_0" },
    };
    const calls =
        \\[{"index":0,"function":{"name":"x"}},{"index":1,"id":"call_1","function":{"name":"y"}}]
    ;
    const stream = "data: {\"choices\":[{\"delta\":{\"tool_calls\":" ++ calls ++ "}}]}\ndata: [DONE]\n";
    var reader = std.Io.Reader.fixed(stream);
    const json = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"tool_calls\":" ++ calls ++ "}}]}";
    for ([_]Completion{ try readSseStream(arena, &reader, null, &history), try parseJsonResponse(arena, json, &history) }) |reply| {
        try std.testing.expectEqualStrings("call_2", reply.tool_calls[0].id);
        try std.testing.expectEqualStrings("call_1", reply.tool_calls[1].id);
    }
    const duplicate =
        \\{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"dup","function":{"name":"x"}},{"id":"dup","function":{"name":"y"}}]}}]}
    ;
    try std.testing.expectError(error.AmbiguousToolCall, parseNonStreaming(arena, duplicate));
}

test "SSE joins data lines across comments and keeps consecutive frames at EOF" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const sse = ": ping\r\ndata: null\r\n\r\n" ++
        "event: message\r\ndata: {\"id\":\"abc\",\"choices\":[\r\n: alive\r\n" ++
        "data:{\"delta\":{\"content\":\"a}\\\"\"},\r\ndata: \"finish_reason\":\r\ndata: null}]}\r\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"b\"}}]}\n" ++
        "data: {\"choices\": [\ndata: {\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":\ndata: {\"prompt_tokens\":5,\"completion_tokens\":7}}";
    var source = std.Io.Reader.fixed(sse);
    var buf: [11]u8 = undefined;
    var chunks = source.limited(.limited(sse.len), &buf);
    const reply = try readSseStream(state.allocator(), &chunks.interface, null, &.{});
    try std.testing.expectEqualStrings("abc", reply.id);
    try std.testing.expectEqualStrings("a}\"b", reply.content);
    try std.testing.expectEqualStrings("stop", reply.finish_reason);
    try std.testing.expectEqual(@as(u64, 12), reply.usage.total_tokens);
}

test "SSE rejects unfinished events, JSON broken inside a token and invalid multiline choices" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const final = "data: {\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n";
    try std.testing.expectError(error.MalformedResponse, parseSsePayload(arena, final ++ "data: {\"x\":\n", null));
    try std.testing.expectError(error.MalformedResponse, parseSsePayload(arena, final ++ "data: {\r\n\r\ndata: }\r\n", null));
    try std.testing.expectError(error.MalformedResponse, parseSsePayload(arena, "data: {\"id\":\"a\ndata: b\"}\ndata: [DONE]", null));
    try std.testing.expectError(error.IncompleteStream, parseSsePayload(arena, final ++ "data: {\"error\":\ndata: {}}", null));
    try std.testing.expectError(error.AmbiguousChoice, parseSsePayload(arena, "data: {\"choices\":[{},\ndata: {}]}\n\n", null));
}

test "SSE bounds both single lines and joined events" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const buf = try arena.alloc(u8, max_sse_event + 64);
    for ([_]bool{ false, true }) |split| {
        var writer = std.Io.Writer.fixed(buf);
        try writer.writeAll("data: {");
        if (split) try writer.writeAll("\ndata: ");
        // Count both braces and the newline inserted between data fields.
        try writer.splatByteAll(' ', max_sse_event - 2 - @as(usize, @intFromBool(split)));
        const end = writer.end;
        try writer.writeAll("}\r\n\r\ndata: [DONE]");
        _ = try parseSsePayload(arena, writer.buffered(), null);
        writer.end = end;
        try writer.writeAll(" }\r\n\r\ndata: [DONE]");
        try std.testing.expectError(error.SseEventTooLarge, parseSsePayload(arena, writer.buffered(), null));
    }
}

test "null events never complete a stream or swallow backend errors" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const prefix = "data: null\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"part\"}}]}\ndata: null\n";
    try std.testing.expectError(error.IncompleteStream, parseSsePayload(arena, prefix, null));
    try std.testing.expectError(error.IncompleteStream, parseSsePayload(arena, prefix ++ "data: {\"error\":{}}\n", null));
    try std.testing.expectError(error.MalformedResponse, parseSsePayload(arena, "data: null\ndata: [DONE]\n", null));
}

test "parseSsePayload accumulates reasoning, content, and chunked tool_calls" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sse =
        \\data: {"id":"c1","choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"think "}}]}
        \\
        \\data: {"id":"c1","choices":[{"index":0,"delta":{"reasoning_content":"more"}}]}
        \\
        \\data: {"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_9","type":"function","function":{"name":"file_read","arguments":"{\"path\":"}}]}}]}
        \\
        \\data: {"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"README.md\"}"}}]}}]}
        \\
        \\data: {"id":"c1","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}
        \\
        \\data: {"id":"c1","choices":[],"usage":{"prompt_tokens":120,"completion_tokens":45,"total_tokens":165,"prompt_tokens_details":{"cached_tokens":80},"completion_tokens_details":{"reasoning_tokens":20},"generation_tokens_per_second":92.5}}
        \\
        \\data: [DONE]
        \\
    ;
    const comp = try parseSsePayload(arena, sse, null);
    try std.testing.expectEqualStrings("c1", comp.id);
    try std.testing.expectEqualStrings("think more", comp.reasoning);
    try std.testing.expectEqualStrings("tool_calls", comp.finish_reason);
    try std.testing.expectEqual(@as(usize, 1), comp.tool_calls.len);
    try std.testing.expectEqualStrings("call_9", comp.tool_calls[0].id);
    try std.testing.expectEqualStrings("file_read", comp.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", comp.tool_calls[0].arguments);
    try std.testing.expect(comp.usage.has_usage);
    try std.testing.expectEqual(@as(u64, 120), comp.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 45), comp.usage.completion_tokens);
    try std.testing.expectEqual(@as(u64, 165), comp.usage.total_tokens);
    try std.testing.expectEqual(@as(u64, 80), comp.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 20), comp.usage.reasoning_tokens);
}

test "parseNonStreaming extracts content and tool_calls" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"id":"c2","choices":[{"finish_reason":"stop","message":{"role":"assistant","reasoning_content":"ok","content":"hello"}}]}
    ;
    const comp = try parseNonStreaming(arena, body);
    try std.testing.expectEqualStrings("hello", comp.content);
    try std.testing.expectEqualStrings("ok", comp.reasoning);
    try std.testing.expectEqual(@as(usize, 0), comp.tool_calls.len);
}

test "request retries: distinguish model context, permanent and transient errors" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const context =
        \\{"error":{"code":"context_length_exceeded","message":"too long"}}
    ;
    for ([_]u16{ 400, 413, 422 }) |status| {
        try std.testing.expectEqual(Failure.context, classifyFailure(arena, status, context));
        try std.testing.expectEqual(Failure.terminal, classifyFailure(arena, status,
            \\{"error":{"message":"context_length_exceeded"}}
        ));
    }
    try std.testing.expectEqual(Failure.context, classifyFailure(arena, 400,
        \\{"error":{"type":"context_length_exceeded"}}
    ));
    for ([_]u16{ 0, 200, 401, 403, 404, 501 }) |status|
        try std.testing.expectEqual(Failure.terminal, classifyFailure(arena, status, context));
    for ([_]u16{ 429, 500, 502, 503, 504 }) |status| {
        try std.testing.expectEqual(Failure.transient, classifyFailure(arena, status, "try again later"));
        try std.testing.expectEqual(Failure.terminal, classifyFailure(arena, status,
            \\{"error":{"code":"insufficient_quota"}}
        ));
        try std.testing.expectEqual(Failure.terminal, classifyFailure(arena, status,
            \\{"error":{"code":"insufficient_\u0071uota"}}
        ));
        try std.testing.expectEqual(Failure.terminal, classifyFailure(arena, status, "Insufficient credits"));
        try std.testing.expectEqual(Failure.terminal, classifyFailure(arena, status, "invalid_api_key"));
    }
}

test "request retries: Retry-After, backoff and shared deadline are bounded" {
    const io = std.testing.io;
    const head = try std.http.Client.Response.Head.parse("HTTP/1.1 429 Busy\r\nrEtRy-aFtEr: 1\r\n\r\n");
    const invalid = try std.http.Client.Response.Head.parse("HTTP/1.1 503 Busy\r\nRetry-After: 999999999999999\r\n\r\n");
    const malformed = try std.http.Client.Response.Head.parse("HTTP/1.1 503 Busy\r\nRetry-After: +1\r\n\r\n");
    var retry = Retry{ .max_retries = 100 };
    retry.begin(io, 30000);
    try std.testing.expect(retry.delay(io, retryAfter(invalid)) == null);
    try std.testing.expect(retry.delay(io, retryAfter(malformed)) == null);
    try std.testing.expect(retry.delay(io, 6) == null);
    try std.testing.expectEqual(@as(u32, 1000), retry.delay(io, retryAfter(head)).?);
    try std.testing.expectEqual(@as(u32, 400), retry.delay(io, 0).?);
    try std.testing.expect(retry.delay(io, 0) == null);
    var short: Retry = .{};
    short.begin(io, 50);
    short.begin(io, 30000);
    try std.testing.expect(short.delay(io, 0) == null);
    var task = Retry{ .deadline = retry.deadline };
    task.begin(io, 50);
    try std.testing.expect(task.delay(io, 0) == null);
    var disabled = Retry{ .max_retries = 0 };
    disabled.begin(io, 30000);
    try std.testing.expect(disabled.delay(io, 0) == null);
}

test "request retries: no larger JSON body or expired deadline is sent" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var client = Client.init(std.testing.io, "", "mock", "");
    var retry = Retry{ .context_overflow = true };
    const opts = ChatOptions{ .retry = &retry };
    const original = [_]Message{.{ .role = .user, .content = "12345" }};
    const escaped = [_]Message{.{ .role = .user, .content = "\x01" }};
    const body = try buildRequestBody(arena, client.model, &original, opts, .{}, null);
    for ([_][]const Message{ &original, &escaped }) |messages| {
        client.rememberBackendResponse(400, "prior error");
        retry.context_overflow = true;
        retry.rejected_size = body.len;
        try std.testing.expectError(error.BackendError, client.chat(arena, messages, opts));
        try std.testing.expect(!retry.context_overflow);
        try std.testing.expectEqualStrings("prior error", client.lastErrorBody());
    }
    retry = .{ .deadline = .now(std.testing.io, .awake) };
    try std.testing.expectError(error.BackendError, client.chat(arena, &original, opts));
    try std.testing.expectEqualStrings("backend request exceeded hard timeout", client.lastErrorBody());
}

test "only one requested choice can reach the model" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{ "2", "0", "-1", "\"1\"", "null", "true" }) |n| {
        const raw = try std.fmt.allocPrint(arena, "{{\"n\":{s}}}", .{n});
        const extra = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
        try std.testing.expectError(error.UnsupportedChoiceCount, buildRequestBody(arena, "model", &.{}, .{}, .{}, extra));
    }
}

test "JSON completion must be final, unambiguous and free of errors" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const valid = "{\"finish_reason\":\"stop\",\"message\":{\"content\":\"ok\"}}";
    try std.testing.expectError(error.BackendReportedError, parseNonStreaming(arena, "{\"error\":{},\"choices\":[" ++ valid ++ "]}"));
    try std.testing.expectError(error.AmbiguousChoice, parseNonStreaming(arena, "{\"choices\":[" ++ valid ++ "," ++ valid ++ "]}"));
    try std.testing.expectError(error.IncompleteReply, parseNonStreaming(arena, "{\"choices\":[{\"message\":{\"content\":\"partial\"}}]}"));
    try std.testing.expectError(error.IncompleteReply, parseNonStreaming(arena, "{\"choices\":[{\"message\":{},\"finish_reason\":\"tool_calls\"}]}"));
    const complete = try parseNonStreaming(arena, "{\"error\":null,\"choices\":[" ++ valid ++ "]}");
    try std.testing.expectEqualStrings("ok", complete.content);
}

test "usage: cache aliases require valid counts and complete coverage" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const samples = [_]struct { json: []const u8, hits: ?u64 }{
        .{ .json = "{\"input_tokens\":9,\"prompt_cache_hit_tokens\":8}", .hits = 8 },
        .{ .json = "{\"prompt_tokens\":9,\"prompt_cache_hit_tokens\":5,\"prompt_tokens_details\":{\"cached_tokens\":0}}", .hits = 0 },
        .{ .json = "{\"prompt_tokens\":9,\"prompt_cache_hit_tokens\":5,\"prompt_tokens_details\":{\"cached_tokens\":10}}", .hits = null },
        .{ .json = "{\"prompt_tokens\":9.1,\"prompt_cache_hit_tokens\":0}", .hits = null },
        .{ .json = "{\"total_tokens\":7,\"prompt_cache_hit_tokens\":0}", .hits = null },
    };
    var usage = Usage{};
    for (samples) |sample| {
        const turn = parseUsageValue(try std.json.parseFromSliceLeaky(std.json.Value, arena, sample.json, .{}));
        try std.testing.expectEqual(sample.hits != null, turn.cached_known);
        try std.testing.expectEqual(sample.hits orelse 0, turn.cached_tokens);
        usage.add(turn);
    }
    try std.testing.expect(!usage.cached_known);
    var missing = Usage{};
    missing.add(.{});
    missing.add(.{ .has_usage = true, .total_tokens = 7, .cached_known = true });
    try std.testing.expectEqual(2, missing.requests);
    try std.testing.expect(missing.partial and !missing.cached_known);
}
