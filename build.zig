const std = @import("std");

pub fn build(b: *std.Build) void {
    const imports = [_]std.Build.Module.Import{
        .{ .name = "x11", .module = b.dependency("x11", .{}).module("x11") },
        .{ .name = "wl", .module = b.dependency("wayland", .{}).module("wl") },
        .{ .name = "linux", .module = b.dependency("linux", .{}).module("linux") },
    };
    const display = b.addModule("display", .{
        .root_source_file = b.path("src/display.zig"),
        .imports = &imports,
    });
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const hello = b.addExecutable(.{
        .name = "hello",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/hello/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "display", .module = display }},
        }),
    });
    const install_hello = b.addInstallArtifact(hello, .{});
    b.step("examples", "Build the examples").dependOn(&install_hello.step);
    const run_hello = b.addRunArtifact(hello);
    run_hello.step.dependOn(&install_hello.step);
    b.step("hello", "Run the hello example").dependOn(&run_hello.step);

    const test_step = b.step("test", "Run the tests, and build the examples");
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/display.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &imports,
    }) });
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&install_hello.step);
}
