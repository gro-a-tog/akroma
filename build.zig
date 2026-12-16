//! Builds akroma, the Matrix client, from `src/main.zig`, with zui
//! and its native backend from `../zui` and the Meniscus sheets from
//! `../meniscus`, as any program takes them.
//!
//! `zig build run` opens the window on the demo source. `zig build test`
//! tests the model, the demo source and the views, the views through zui's
//! testing harness, which needs no display. `zig build lint` runs zlinter
//! with the rules zui keeps, from the package in `lint/`.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zui_dependency = b.dependency("zui", .{ .target = target, .optimize = optimize });
    const zui = zui_dependency.module("zui");
    const meniscus = b.dependency("meniscus", .{}).module("meniscus");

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
        },
    });

    const exe = b.addExecutable(.{ .name = "akroma", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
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
    b.step("run", "Open the app on the demo source").dependOn(&run.step);

    const tests = b.addTest(.{
        .name = "akroma",
        .root_module = app,
        .filters = b.option([]const []const u8, "test-filter", "Skip tests that do not match any filter") orelse &.{},
    });
    // The run is never taken from the cache, as zui's build/tests.zig
    // runs its tests, so that every `zig build test` prints its count.
    const run_tests = b.addRunArtifact(tests);
    run_tests.has_side_effects = true;
    b.step("test", "Test the model, the demo source and the views").dependOn(&run_tests.step);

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
