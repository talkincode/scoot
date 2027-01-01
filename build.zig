const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info (default: true in ReleaseSmall)") orelse (optimize == .small);

    const mod = b.addModule("scoot", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });
    const internal_mod = b.addModule("scoot-internal", .{
        .root_source_file = b.path("src/internal.zig"),
        .target = target,
    });

    const zon_version = @import("build.zig.zon").version;
    const version = b.option([]const u8, "version", "Override embedded version string") orelse zon_version;
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    const build_options_mod = build_options.createModule();
    mod.addImport("build_options", build_options_mod);
    internal_mod.addImport("build_options", build_options_mod);

    const exe = b.addExecutable(.{
        .name = "scoot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "scoot", .module = internal_mod },
                .{ .name = "build_options", .module = build_options_mod },
            },
        }),
    });
    // For Linux musl targets, link statically by default to guarantee a pure static binary.
    const linux_musl = target.result.os.tag == .linux and target.result.abi.isMusl();
    if (linux_musl) exe.linkage = .static;
    // Unwind tables alone cost ~70 KiB on x86_64 Linux. Omit them only in
    // size-optimized CLI releases. Use -Dstrip=false for stack unwinding.
    if (optimize == .small and strip and (linux_musl or target.result.os.tag == .macos)) {
        exe.root_module.unwind_tables = .none;
        if (linux_musl) exe.lto = .full;
    }
    if (target.result.abi.isAndroid()) {
        // Android's loader requires PIE. The dedicated script supplies the NDK
        // libc definition and a private Zig tree checked against bionic's ABI.
        const sdk = b.option([]const u8, "android-toolchain", "Directory with checked Zig lib and Android libc.conf") orelse
            @panic("use make android-arm64 to build against the Android NDK");
        exe.zig_lib_dir = .{ .cwd_relative = b.pathJoin(&.{ sdk, "lib" }) };
        exe.setLibCFile(.{ .cwd_relative = b.pathJoin(&.{ sdk, "libc.conf" }) });
        exe.root_module.link_libc = true;
        exe.root_module.pic = true;
        exe.pie = true;
        exe.linkage = .dynamic;
    }
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Build and run scoot");
    run_step.dependOn(&run_cmd.step);

    const embed_example = b.addExecutable(.{
        .name = "scoot-embed-minimal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/embed/minimal.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "scoot", .module = mod },
            },
        }),
    });

    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const internal_tests = b.addTest(.{ .root_module = internal_mod });
    const run_internal_tests = b.addRunArtifact(internal_tests);
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    run_internal_tests.step.dependOn(&run_mod_tests.step);
    run_exe_tests.step.dependOn(&run_internal_tests.step);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_internal_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&embed_example.step);
}
