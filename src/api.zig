//! Stable embedding API for the `scoot` package (`Runtime`, `Options`, `start`, `run`, `stop`, `version`).
const std = @import("std");
const agent = @import("agent.zig");
const audit = @import("audit.zig");
const config = @import("config.zig");
const llm = @import("llm.zig");
const paths = @import("paths.zig");
const policy = @import("policy.zig");
const session = @import("session.zig");
const mcp = @import("tools/mcp.zig");
const vault_mod = @import("vault.zig");

pub const version = @import("build_options").version;
pub const Runtime = opaque {};

pub const Options = struct {
    env: *const std.process.Environ.Map,
    scoot_home: ?[]const u8 = null,
    config_file: ?[]const u8 = null,
    tool_profile: ?config.ToolProfile = null,
    readonly: bool = false,
};

pub const RunResult = struct {
    session_id: []const u8,
    reply: []const u8,
};

/// Optional identity and recovery status, also populated on failure.
/// The ID lives in the result allocator and aliases RunResult.session_id
/// on success. A null recovery status means the journal could not be checked.
pub const RunInfo = struct {
    session_id: []const u8 = "",
    recovery_required: ?bool = null,
    started: ?struct {
        ctx: *anyopaque,
        emitFn: *const fn (*anyopaque, []const u8) anyerror!void,
    } = null,
};

pub const RunOptions = struct {
    result_allocator: ?std.mem.Allocator = null,
    /// Retry only transient failures of the current model request, never a run.
    /// Capped at two. Zero disables transient retries.
    max_retries: u32 = 2,
    event_sink: ?*const agent.EventSink = null,
    steering: ?agent.Steering = null,
    questions: ?agent.Questions = null,
    progress: ?agent.ProgressSink = null,
    info: ?*RunInfo = null,
    stream: ?bool = null,
};

const RuntimeState = struct {
    gpa: std.mem.Allocator,
    arena_state: std.heap.ArenaAllocator,
    io: std.Io,
    client: llm.Client,
    vault: vault_mod.Vault = .{},
    mcp_manager: mcp.Manager,
    agent_template: agent.Agent,
    dirs: paths.Paths,
    cfg: config.Config,
    audit_max_retained_generations: u32 = audit.default_max_retained_generations,
};

pub fn start(gpa: std.mem.Allocator, io: std.Io, options: Options) !*Runtime {
    const state = try gpa.create(RuntimeState);
    errdefer gpa.destroy(state);
    state.* = .{
        .gpa = gpa,
        .arena_state = std.heap.ArenaAllocator.init(gpa),
        .io = io,
        .client = undefined,
        .mcp_manager = mcp.Manager.init(gpa, io, .{ .env = options.env }),
        .agent_template = undefined,
        .dirs = undefined,
        .cfg = undefined,
    };
    errdefer {
        state.mcp_manager.deinit();
        state.arena_state.deinit();
    }
    const arena = state.arena_state.allocator();

    const dirs = if (options.scoot_home) |home|
        try paths.Paths.fromHome(arena, home)
    else
        try paths.Paths.resolve(arena, options.env);

    var report: config.LoadReport = .{};
    var cfg = if (options.config_file) |file| blk: {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(256 * 1024));
        break :blk if (std.mem.endsWith(u8, file, ".json"))
            try config.Config.parseJsonConfig(arena, dirs, raw)
        else
            try config.Config.parseTomlConfig(arena, dirs, raw, &report);
    } else try config.Config.loadFromDirs(arena, io, dirs, &report);
    try cfg.applyEnvOverrides(arena, options.env);
    try cfg.dirs.ensure(io);
    if (cfg.agent.max_turns == 0) return error.InvalidAgentConfig;

    state.vault = cfg.loadVault(arena, io, options.env) catch .{};

    const token_value = if (cfg.resolveTokenWithVault(arena, io, options.env, &state.vault)) |s|
        s.value
    else |err| switch (err) {
        error.NoApiKey => "",
        else => return err,
    };
    const token = try arena.dupe(u8, token_value);

    state.client = llm.Client.init(io, cfg.backend.base_url, cfg.backend.model, token);
    state.client.ca_file = cfg.backend.ca_file;
    state.client.timeout_ms = cfg.backend.timeout_ms;
    state.client.params = cfg.backend.modelParams();
    state.client.extra_body = cfg.backend.extra_body;

    state.mcp_manager.opts.timeout_ms = cfg.tools.timeout_ms;
    state.mcp_manager.opts.ca_file = cfg.backend.ca_file;
    state.mcp_manager.opts.vault = &state.vault;
    const mode = if (options.readonly) policy.Mode.readonly else policy.Mode.fromString(cfg.tools.policy);
    try state.mcp_manager.configure(cfg.mcp.servers, mode == .readonly or cfg.mcp.servers.len > cfg.mcp.eager_limit);

    state.agent_template = agent.Agent.initClient(&state.client);
    state.agent_template.max_turns = cfg.agent.max_turns;
    state.agent_template.project_instructions_dirs = cfg.skills.project_instructions_dirs;
    state.agent_template.task_timeout_ms = cfg.agent.task_timeout_ms;
    state.agent_template.max_total_tokens = cfg.agent.max_total_tokens;
    state.agent_template.tool_profile = options.tool_profile orelse try cfg.agent.toolProfile();
    state.agent_template.sessions_dir = cfg.dirs.sessions_dir;
    state.agent_template.cache_outputs = cfg.tools.cache_outputs;
    state.agent_template.budget_feedback = cfg.agent.budget_feedback;
    state.agent_template.mcp_inline_limit = cfg.mcp.inline_limit;
    state.agent_template.tool_timeout_ms = cfg.tools.timeout_ms;
    state.agent_template.policy_mode = mode;
    state.agent_template.ca_file = cfg.backend.ca_file;
    state.agent_template.env = options.env;
    state.agent_template.secret_env_names = try cfg.secretEnvNames(arena);
    state.agent_template.secret_paths = try cfg.secretPaths(arena);
    state.agent_template.redact_secret_values = try cfg.redactSecretValues(arena, token, &state.vault);
    state.agent_template.context_budget_bytes = cfg.agent.context_budget_bytes;
    state.agent_template.syncModelParams(state.client.params);
    state.agent_template.compactor = cfg.resolveCompressor();
    state.agent_template.confine_writes = cfg.tools.confine_writes;
    state.agent_template.block_internal_http = cfg.tools.block_internal_http;
    state.agent_template.mcp = &state.mcp_manager;
    state.agent_template.vault = &state.vault;
    state.dirs = cfg.dirs;
    state.cfg = cfg;
    state.audit_max_retained_generations = cfg.audit.max_retained_generations;

    return @ptrCast(state);
}

pub fn run(rt: *Runtime, goal: []const u8) ![]const u8 {
    return (try runDetailed(rt, goal)).reply;
}

/// Like run, with optional user input between complete tool batches.
pub fn runWithSteering(rt: *Runtime, goal: []const u8, steering: agent.Steering) ![]const u8 {
    return (try runDetailedWithOptions(rt, goal, .{ .steering = steering })).reply;
}

pub fn runDetailed(rt: *Runtime, goal: []const u8) !RunResult {
    return runDetailedWithOptions(rt, goal, .{});
}

pub fn runDetailedWithOptions(rt: *Runtime, goal: []const u8, options: RunOptions) !RunResult {
    const state: *RuntimeState = @ptrCast(@alignCast(rt));
    const runtime_arena = state.arena_state.allocator();
    const result_allocator = options.result_allocator orelse runtime_arena;
    var run_arena_state = std.heap.ArenaAllocator.init(state.gpa);
    defer run_arena_state.deinit();
    const arena = run_arena_state.allocator();

    // The final model reply alone does not imply that the run was saved.
    var ag = state.agent_template;
    var failed = false;
    defer if (options.event_sink) |sink| sink.emitRun(.{ .terminal = .{ .failed = failed, .usage = ag.usage } });
    errdefer failed = true;

    if (options.info) |info| {
        info.session_id = "";
        info.recovery_required = null;
    }
    const sid = try session.newId(arena, state.io, "api");
    if (options.info) |info| {
        info.session_id = try result_allocator.dupe(u8, sid);
        if (info.started) |hook| try hook.emitFn(hook.ctx, sid);
    }
    defer if (options.info) |info| {
        info.recovery_required = if (@import("recovery.zig").requireClear(state.io, state.dirs.sessions_dir, sid)) false else |err| if (err == error.RecoveryRequired) true else null;
    };
    var sess = session.Session.init(sid);
    sess.turn.state_dir = state.dirs.state_dir;
    defer sess.deinit(arena);
    try sess.append(arena, .system, agent.system_prompt);
    if (state.vault.count() > 0) {
        if (state.vault.formatContextManifest(arena)) |vm| {
            if (vm.len > 0) try sess.append(arena, .system, vm);
        } else |_| {}
    }
    try sess.append(arena, .user, goal);

    ag.skills = state.cfg.discoverSkills(arena, state.io);
    ag.events = options.event_sink;
    ag.steering = options.steering;
    ag.questions = options.questions;
    ag.progress_sink = options.progress;
    ag.stream = options.stream orelse (options.event_sink != null);

    ag.max_retries = options.max_retries;
    const reply = try ag.run(arena, &sess);
    try sess.persist(state.io, state.dirs.sessions_dir);

    return .{
        .session_id = if (options.info) |info| info.session_id else try result_allocator.dupe(u8, sid),
        .reply = try result_allocator.dupe(u8, reply),
    };
}

pub fn lastBackendErrorStatus(rt: *const Runtime) u16 {
    const state: *const RuntimeState = @ptrCast(@alignCast(rt));
    return state.client.last_error_status;
}

pub fn lastBackendErrorBody(rt: *const Runtime) []const u8 {
    const state: *const RuntimeState = @ptrCast(@alignCast(rt));
    return state.client.lastErrorBody();
}

pub fn stop(rt: *Runtime) void {
    const state: *RuntimeState = @ptrCast(@alignCast(rt));
    const gpa = state.gpa;
    state.mcp_manager.deinit();
    state.arena_state.deinit();
    gpa.destroy(state);
}

test "api: start and stop lifecycle with clean temp home" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/scoot_api_v1_test";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const rt = try start(gpa, io, .{ .env = &env, .scoot_home = dir });
    defer stop(rt);
    try std.testing.expect(version.len > 0);
}
