//! Builds Akroma from `src/main.zig`, with zui, the Meniscus sheets and
//! matrix-sdk from where build.zig.zon names them. `zig build run -- --demo`
//! runs on the demo source. `zig build test` needs no display and serves
//! matrix-sdk's fake homeserver on 127.0.0.1. `zig build lint` runs zlinter.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Null keeps what the optimize mode gives.
    const strip = b.option(bool, "strip", "Omit debug information from the program");
    // Only zui's `video` option builds FFmpeg and PipeWire, which play the
    // videos and sounds that messages carry. The options are canonical because
    // the test of the Meniscus sheets asks for zui with its own, and std.Build
    // refuses one package configured two ways.
    const zui_dependency = b.dependencyCanonical("zui", .{ .target = target, .optimize = optimize, .video = true });
    const zui = zui_dependency.module("zui");
    const meniscus = b.dependency("meniscus", .{}).module("meniscus");
    const matrix_sdk_dependency = b.dependency("matrix_sdk", .{ .target = target, .optimize = optimize });

    // The Lucide icons of src/icons, as a module of `zui.icon.Icon` values.
    const icons: @import("zui").Icons = .init(b, zui_dependency, "src/icons");

    // The app without a window system, shared by the tests and the program.
    const app = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zui", .module = zui },
            .{ .name = "meniscus", .module = meniscus },
            .{ .name = "icons", .module = icons.module },
            .{ .name = "matrix", .module = matrix_sdk_dependency.module("matrix") },
            // Only the tests import the fake homeserver.
            .{ .name = "fake", .module = matrix_sdk_dependency.module("fake") },
        },
    });

    const exe = b.addExecutable(.{ .name = "akroma", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "app", .module = app },
            .{ .name = "zui", .module = zui },
            .{ .name = "native", .module = zui_dependency.module("native") },
        },
    }) });
    b.installArtifact(exe);
    // The desktop portal looks for the entry named after the application id,
    // and hands a click on a notification only to a program that has one.
    const desktop_entry = "share/applications/io.github.gro_a_tog.Akroma.desktop";
    b.installFile(desktop_entry, desktop_entry);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Open the app").dependOn(&run.step);

    const tests = b.addTest(.{
        .name = "akroma",
        .root_module = app,
        .filters = b.option([]const []const u8, "test-filter", "Skip tests that do not match any filter") orelse &.{},
    });
    // Never cached, so that every `zig build test` prints its count.
    const run_tests = b.addRunArtifact(tests);
    run_tests.has_side_effects = true;
    const test_step = b.step("test", "Test the model, the sources and the views, and build the program");
    test_step.dependOn(&run_tests.step);
    // No test imports src/main.zig.
    test_step.dependOn(&exe.step);

    // A child build, so that a linter that lags Zig master fails only
    // `zig build lint`.
    const lint = b.addSystemCommand(&.{ "sh", "-c", "exec \"$0\" build lint --error-style minimal -- \"$@\" 1>&2", b.graph.zig_exe });
    lint.setCwd(b.path("lint"));
    lint.addPassthruArgs();
    lint.has_side_effects = true;
    lint.expectExitCode(0);
    b.step("lint", "Check the code against the conventions std follows").dependOn(&lint.step);
}
