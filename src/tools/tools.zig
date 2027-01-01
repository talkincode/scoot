//! Built-in tool primitives callable by the agent.
const std = @import("std");

pub const bash = @import("bash.zig");
pub const file = @import("file.zig");
pub const search = @import("search.zig");
pub const http = @import("http.zig");
pub const outline = @import("outline.zig");
pub const mcp = @import("mcp.zig");
pub const proc = @import("proc.zig");

/// Unified subprocess tool execution result.
pub const Result = struct {
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    exit_code: i32 = 0,
    timed_out: bool = false,
    output_limit_hit: bool = false,
    /// When nonzero the corresponding buffer holds equal head/tail halves.
    stdout_omitted: usize = 0,
    stderr_omitted: usize = 0,
};

test {
    std.testing.refAllDecls(@This());
}
