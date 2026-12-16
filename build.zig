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
    const icons = b.createModule(.{
        .root_source_file = convertIcons(b, zui_dependency, "src/icons"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    });

    // The app with no window system, which the tests take whole and the
    // program opens a window of.
    const app = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zui", .module = zui },
            .{ .name = "meniscus", .module = meniscus },
            .{ .name = "icons", .module = icons },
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

/// Converts each SVG file of `directory`, a path from the build root, to
/// TinyVG and returns the Zig file of them, as zui's `build/icons.zig`
/// does for its own icons: for each file `<name>.svg`, a `zui.icon.Icon`
/// named `<name>` with each `-` made `_`.
///
/// zui offers no step that converts a dependent's icons: its option
/// `icons-dir` reads from zui's own root. So the app builds zui's converter
/// itself, from the same file and in the same way, and the gap is in
/// `.audit/probes/app-frontend/zui-gaps.md`.
fn convertIcons(b: *std.Build, zui_dependency: *std.Build.Dependency, directory: []const u8) std.Build.LazyPath {
    const svg2tvg = b.dependency("svg2tvg", .{ .target = b.graph.host, .optimize = .safe });
    const converter = b.addExecutable(.{
        .name = "icon-converter",
        .root_module = b.createModule(.{
            .root_source_file = zui_dependency.path("build/icons.zig"),
            .target = b.graph.host,
            .optimize = .safe,
            .imports = &.{.{ .name = "svg2tvg", .module = svg2tvg.module("svg2tvg") }},
        }),
        .use_llvm = false,
    });

    const write = b.addRunArtifact(converter);
    write.setName(b.fmt("write the icons of {s}", .{directory}));
    write.addArg("generate");
    const zig_file = write.addOutputFileArg("icons.zig");
    for (svgNames(b, directory)) |name| {
        const convert = b.addRunArtifact(converter);
        convert.setName(b.fmt("convert {s}/{s}", .{ directory, name }));
        convert.addArg("convert");
        convert.addFileArg(b.path(b.fmt("{s}/{s}", .{ directory, name })));
        const stem = std.Io.Dir.path.stem(name);
        // A converter warning fails the build: svg2tvg leaves out what it
        // does not know, and the icon would look unlike its SVG.
        convert.expectStdErrEqual("");
        write.addArg(stem);
        write.addFileArg(convert.addOutputFileArg(b.fmt("{s}.tvg", .{stem})));
    }
    write.expectStdErrEqual("");
    return zig_file;
}

/// The names of the SVG files in `directory`, a path from the build root,
/// sorted, so that the generated file is the same on every machine.
fn svgNames(b: *std.Build, directory: []const u8) []const []const u8 {
    b.dependOnDirectoryMetadata(b.path(directory));
    const io = b.graph.io;
    var dir = b.package.root.openDir(io, directory, .{ .iterate = true }) catch |err|
        std.debug.panic("unable to open the icon directory {s}: {t}", .{ directory, err });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |err| std.debug.panic("unable to list {s}: {t}", .{ directory, err })) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".svg")) continue;
        names.append(b.allocator, b.graph.dupeString(entry.name)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    return names.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
