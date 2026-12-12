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

    // libdisplay implements display.h's declarations as this translates them
    const display_h = b.addTranslateC(.{
        .root_source_file = b.path("include/display.h"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = target.result.cpu.arch,
            .os_tag = .linux,
            .abi = .musl,
        }),
        .optimize = optimize,
    });
    const libdisplay = b.addLibrary(.{
        .name = "display",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("libdisplay/libdisplay.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = target.result.cpu.arch,
                .os_tag = .linux,
            }),
            .optimize = optimize,
            .pic = true,
            .imports = &.{
                .{ .name = "display", .module = display },
                .{ .name = "display_h", .module = b.createModule(.{ .root_source_file = display_h.getOutput() }) },
            },
        }),
    });
    libdisplay.bundle_compiler_rt = true;
    libdisplay.installHeader(b.path("include/display.h"), "display.h");
    b.installArtifact(libdisplay);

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
    const c_hello = b.addExecutable(.{
        .name = "c_hello",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    c_hello.root_module.addCSourceFile(.{
        .file = b.path("examples/c_hello/hello.c"),
        .flags = &.{ "-std=c23", "-Wall", "-Wextra", "-Werror", "-Wno-gcc-install-dir-libstdcxx" },
    });
    c_hello.root_module.linkLibrary(libdisplay);
    const install_c_hello = b.addInstallArtifact(c_hello, .{});
    const examples = b.step("examples", "Build the examples");
    examples.dependOn(&install_hello.step);
    examples.dependOn(&install_c_hello.step);
    const run_hello = b.addRunArtifact(hello);
    run_hello.step.dependOn(&install_hello.step);
    b.step("hello", "Run the hello example").dependOn(&run_hello.step);
    const run_c_hello = b.addRunArtifact(c_hello);
    run_c_hello.step.dependOn(&install_c_hello.step);
    b.step("c_hello", "Run the hello example in C, over display.h").dependOn(&run_c_hello.step);

    const test_step = b.step("test", "Run the tests, and build the examples");
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/display.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &imports,
    }) });
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&install_hello.step);
    test_step.dependOn(&install_c_hello.step);
}
