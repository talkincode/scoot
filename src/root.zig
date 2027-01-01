//! Scoot stable library API.
const std = @import("std");
const api = @import("api.zig");

pub const version = api.version;
pub const Runtime = api.Runtime;
pub const Options = api.Options;
pub const start = api.start;
pub const run = api.run;
pub const Steering = @import("agent.zig").Steering;
pub const runWithSteering = api.runWithSteering;
pub const Questions = @import("agent.zig").Questions;
pub const ProgressSink = @import("agent.zig").ProgressSink;
pub const RunInfo = api.RunInfo;
pub const RunOptions = api.RunOptions;
pub const RunResult = api.RunResult;
pub const runDetailedWithOptions = api.runDetailedWithOptions;
pub const stop = api.stop;

test {
    std.testing.refAllDecls(@This());
}
