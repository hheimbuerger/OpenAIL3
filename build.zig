const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("openail3", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Nuked OPL3 (LGPL-2.1+), vendored, behind a small C shim. Compiled from copies: Zig 0.17.1 forgets what C files include (it
    // names included files only for the C it compiled in that very build, so after a build that compiled none, an edited header goes
    // unnoticed). A copy in a directory named after its contents changes what the compiler is given instead. So no C file and no
    // include path may come straight from the source folder.
    const c_files = b.addWriteFiles();
    _ = c_files.addCopyDirectory(b.path("vendor/nuked-opl3"), "vendor/nuked-opl3", .{});
    _ = c_files.addCopyDirectory(b.path("src/c"), "src/c", .{});
    mod.addIncludePath(c_files.getDirectory().path(b, "vendor/nuked-opl3"));
    mod.addCSourceFiles(.{
        .root = c_files.getDirectory(),
        .files = &.{ "vendor/nuked-opl3/opl3.c", "src/c/opl_shim.c" },
        .flags = &.{"-std=c99"},
    });

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    // One test reads the environment (OPENAIL3_TEST_BANK), which Zig's cache does not see: run the tests every time.
    run_tests.has_side_effects = true;
    const test_step = b.step("test", "Run the library's unit tests");
    test_step.dependOn(&run_tests.step);
    // `zig build` alone compiles the tests, which compiles every module of the library, so that it fails on a broken source.
    b.getInstallStep().dependOn(&tests.step);
}
