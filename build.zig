//! Builds akroma, the Matrix client, from `src/main.zig`, with zui
//! and its native backend from `../zui`, the Meniscus sheets from
//! `../meniscus` and matrix-sdk from `../matrix-sdk`, as any program takes
//! them.
//!
//! `zig build run` opens the window; `zig build run -- --demo` opens it on
//! the demo source. `-Dstrip` leaves debug information out of the program,
//! which every optimize mode but `small` keeps unless told. `zig build test`
//! tests the model, both sources and the views: the views through zui's
//! testing harness, which needs no display, and the homeserver source
//! against matrix-sdk's fake homeserver, over HTTP on 127.0.0.1.
//! `zig build lint` runs zlinter with the rules zui keeps, from the package
//! in `lint/`.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // The program's root module decides for the whole program, as zui's
    // `stripPrograms` gives its programs the choice, and null keeps what
    // the optimize mode gives (`std.Build.Module.CreateOptions.strip`).
    const strip = b.option(bool, "strip", "Omit debug information from the program");
    // zui plays the videos and sounds that messages carry, through FFmpeg
    // and PipeWire, which only its `video` option builds and links.
    const zui_dependency = b.dependency("zui", .{ .target = target, .optimize = optimize, .video = true });
    const zui = zui_dependency.module("zui");
    // Meniscus takes zui for its own tests, and std lets a package that two
    // dependents take differ in no option, so Meniscus builds for the same
    // target and mode as the program, or a `-Dcpu` sets two copies apart.
    const meniscus = b.dependency("meniscus", .{ .target = target, .optimize = optimize }).module("meniscus");
    const matrix_sdk_dependency = b.dependency("matrix_sdk", .{ .target = target, .optimize = optimize });

    // The icons of src/icons, which come from the Meniscus mockup's Lucide
    // set, turned into a module of `zui.icon.Icon` values.
    const icons: @import("zui").Icons = .init(b, zui_dependency, "src/icons");

    // The app with no window system, which the tests take whole and the
    // program opens a window of.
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

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Open the app").dependOn(&run.step);

    const tests = b.addTest(.{
        .name = "akroma",
        .root_module = app,
        .filters = b.option([]const []const u8, "test-filter", "Skip tests that do not match any filter") orelse &.{},
    });
    // The run is never taken from the cache, as zui's build/tests.zig
    // runs its tests, so that every `zig build test` prints its count.
    const run_tests = b.addRunArtifact(tests);
    run_tests.has_side_effects = true;
    b.step("test", "Test the model, the sources and the views").dependOn(&run_tests.step);

    // The linter is a package of its own, in lint/, run as a child build,
    // as zui runs its own, so that a linter that lags Zig master fails
    // `zig build lint` and nothing else.
    const lint = b.addSystemCommand(&.{ "sh", "-c", "exec \"$0\" build lint --error-style minimal -- \"$@\" 1>&2", b.graph.zig_exe });
    lint.setCwd(b.path("lint"));
    lint.addPassthruArgs();
    lint.has_side_effects = true;
    lint.expectExitCode(0);
    b.step("lint", "Check the code against the conventions std follows").dependOn(&lint.step);
}
