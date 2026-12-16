//! Builds zlinter and runs it over akroma, one directory up, with the
//! built-in rules that zui turns on, set as zui's `lint/build.zig` sets
//! them.
//!
//! The linter is a package of its own, as zui's is, so that the app's
//! build never compiles its build script: a linter that lags a newer Zig
//! fails `zig build lint` and nothing else.

const std = @import("std");
const zlinter = @import("zlinter");

/// The directories no linter reads although git tracks them, from the
/// repository's root: the decision trail, whose probes were never meant to
/// compile.
const unlinted: []const []const u8 = &.{".audit"};

pub fn build(b: *std.Build) void {
    var builder = zlinter.builder(b, .{ .dependency = b.dependency("zlinter", .{}) });

    // Names. std has no limit on the length of a name, so those checks are
    // off, and a struct with no fields may be a type, as zui finds.
    builder.addRule(.{ .builtin = .declaration_naming }, .{
        .decl_that_is_namespace = .off,
        .decl_name_min_len = .off,
        .decl_name_max_len = .off,
    });
    builder.addRule(.{ .builtin = .field_naming }, .{
        .struct_field_that_is_type = .{ .@"error" = .snake_case },
        .error_field_min_len = .off,
        .error_field_max_len = .off,
        .enum_field_min_len = .off,
        .enum_field_max_len = .off,
        .struct_field_min_len = .off,
        .struct_field_max_len = .off,
        .union_field_min_len = .off,
        .union_field_max_len = .off,
    });
    builder.addRule(.{ .builtin = .function_naming }, .{});
    builder.addRule(.{ .builtin = .file_naming }, .{});

    // Dead and outdated code.
    builder.addRule(.{ .builtin = .no_unused }, .{ .container_declaration = .@"error" });
    builder.addRule(.{ .builtin = .no_deprecated }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_comment_out_code }, .{ .severity = .@"error" });

    // Idioms std keeps to.
    builder.addRule(.{ .builtin = .require_fmt }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_hidden_allocations }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_orelse_unreachable }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_literal_only_bool_expression }, .{});
    builder.addRule(.{ .builtin = .switch_case_ordering }, .{ .else_is_last = .@"error" });

    // Every Zig file that git does not ignore, tracked or not, so that a
    // new directory is linted without a list and the evidence of a proof
    // run, which git ignores, never is.
    const root = std.mem.trimEnd(u8, b.run(&.{ "git", "rev-parse", "--show-toplevel" }), "\n");
    const listed = b.run(&.{ "git", "-C", root, "ls-files", "--cached", "--others", "--exclude-standard", "--", "*.zig" });
    var files = std.mem.tokenizeScalar(u8, listed, '\n');
    next_file: while (files.next()) |file| {
        for (unlinted) |directory| {
            if (isUnder(file, directory)) continue :next_file;
        }
        // A file that was deleted and not yet staged is still on git's list.
        std.Io.Dir.cwd().access(b.graph.io, b.pathJoin(&.{ root, file }), .{}) catch continue;
        builder.addPaths(.{ .include_files = &.{b.path(b.fmt("../{s}", .{file}))} });
    }

    // Run from the repository's root, so the linter reports paths from it.
    const run_linter = builder.build();
    run_linter.cast(std.Build.Step.Run).?.setCwd(b.path(".."));
    b.step("lint", "Lint akroma").dependOn(run_linter);
}

/// Whether `path` names something inside `directory`.
fn isUnder(path: []const u8, directory: []const u8) bool {
    return path.len > directory.len and path[directory.len] == '/' and std.mem.startsWith(u8, path, directory);
}
