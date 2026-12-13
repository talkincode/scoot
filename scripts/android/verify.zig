const std = @import("std");
comptime {
    const s = std.c.Sigaction;
    if (@sizeOf(std.c.sigset_t) != 8 or @sizeOf(s) != 32 or @offsetOf(s, "flags") != 0 or @offsetOf(s, "handler") != 8 or @offsetOf(s, "mask") != 16 or @offsetOf(s, "restorer") != 24) @compileError("Unexpected ABI");
}
