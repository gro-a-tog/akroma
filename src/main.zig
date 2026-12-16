//! akroma: opens the window of the Matrix client on the demo source,
//! which signs in the demo account and holds its rooms, and runs until the
//! window closes.
//!
//! The loop is the program's own, as zui's `App.poll` lets a caller keep
//! one: each turn sleeps until an event, the source's next answer or the
//! next minute, lets the source answer what the views asked, and marks the
//! window changed when the model moved.
//!
//! Options, for a proof that shows a given state:
//!
//!     --light, --dark      the color scheme, over the desktop's
//!     --signed-in          start signed in as the demo account
//!     --room=<id>          start in the room with that id
//!     --members            start with the members shown
//!     --still              no messages, reactions or typing on their own
//!     --now=<ms>           the wall clock at the start, in milliseconds
//!                          since the epoch, so that every run reads alike

const std = @import("std");
const zui = @import("zui");
const Native = @import("native");
const app_module = @import("app");
const Model = app_module.Model;
const Source = app_module.demo.Source;
const State = app_module.views.State;
const Shell = app_module.views.Shell;
const keys = app_module.views.keys;
const sheet = app_module.sheet;

const log = std.log.scoped(.akroma);

const Options = struct {
    color_scheme: ?zui.css.query.Preferences.ColorScheme = null,
    is_signed_in: bool = false,
    room: ?[]const u8 = null,
    is_members_shown: bool = false,
    is_still: bool = false,
    /// What the wall clock read at the start, when the command line sets
    /// it, and how far it was off from the real one.
    now_ms: ?i64 = null,

    fn parse(args: []const [:0]const u8) error{InvalidArgument}!Options {
        var options: Options = .{};
        for (args) |arg| {
            if (std.mem.eql(u8, arg, "--light")) {
                options.color_scheme = .light;
            } else if (std.mem.eql(u8, arg, "--dark")) {
                options.color_scheme = .dark;
            } else if (std.mem.eql(u8, arg, "--signed-in")) {
                options.is_signed_in = true;
            } else if (std.mem.cutPrefix(u8, arg, "--room=")) |id| {
                options.room = id;
            } else if (std.mem.eql(u8, arg, "--members")) {
                options.is_members_shown = true;
            } else if (std.mem.eql(u8, arg, "--still")) {
                options.is_still = true;
            } else if (std.mem.cutPrefix(u8, arg, "--now=")) |ms| {
                options.now_ms = std.fmt.parseInt(i64, ms, 10) catch return error.InvalidArgument;
            } else {
                log.err("unknown argument {s}", .{arg});
                return error.InvalidArgument;
            }
        }
        return options;
    }
};

/// A wall clock that may start at a time the command line gives.
const Clock = struct {
    offset_ms: i64,

    fn init(io: std.Io, start_ms: ?i64) Clock {
        const real = std.Io.Clock.real.now(io).toMilliseconds();
        return .{ .offset_ms = if (start_ms) |at| at - real else 0 };
    }

    fn now(clock: Clock, io: std.Io) i64 {
        return std.Io.Clock.real.now(io).toMilliseconds() + clock.offset_ms;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try Options.parse(args[1..]);
    const clock: Clock = .init(io, options.now_ms);

    var model: Model = .init(gpa);
    defer model.deinit();
    var source: Source = try .init(gpa, .{ .is_lively = !options.is_still });
    defer source.deinit();
    var state: State = try .init(gpa);
    defer state.deinit();
    state.now_ms = toMinute(clock.now(io));
    if (options.is_signed_in) try source.signInNow(&model, clock.now(io));
    if (options.room) |id| {
        const r = model.roomById(id) orelse {
            log.err("no room has the id {s}", .{id});
            return error.InvalidArgument;
        };
        state.show(r);
        state.is_members_shown = options.is_members_shown;
    }

    var app: zui.App(Native) = try .init(gpa, io, .{ .app_id = "io.github.gro_a_tog.Akroma" });
    defer app.deinit();
    const window = try app.openWindow(Shell, .{ .model = &model, .state = &state }, .{
        .title = "Matrix",
        .size = .{ .w = 1120, .h = 740 },
        .min_size = .{ .w = 360, .h = 480 },
        .keymap = &keys.keymap,
    });
    try window.content.setSheet(sheet.source, null);
    // zui drops what it cannot read of a sheet, as CSS does, and says so.
    const diagnostics = window.content.core.sheetDiagnostics();
    for (diagnostics.errors) |dropped| log.warn("app.css:{f}", .{diagnostics.fmt(dropped)});
    if (options.color_scheme) |scheme| window.content.setPreferences(.{ .color_scheme = scheme });

    var seen = model.revision;
    while (app.isRunning()) {
        const now_ms = clock.now(io);
        const next_minute = toMinute(now_ms) + std.time.ms_per_min;
        const wake_ms = if (source.nextDue(&model)) |due| @min(due, next_minute) else next_minute;
        try app.poll(.{ .duration = .{ .raw = .fromMilliseconds(@max(1, wake_ms - now_ms)), .clock = .awake } });
        // The app asks the desktop for nothing, so its events are dropped.
        while (app.takeEvent()) |taken| {
            var event = taken;
            event.deinit(gpa);
        }
        if (app.windows.items.len == 0) break;

        const after_ms = clock.now(io);
        try source.serve(&model, after_ms);
        var is_changed = false;
        if (toMinute(after_ms) != state.now_ms) {
            state.now_ms = toMinute(after_ms);
            is_changed = true;
        }
        if (model.revision != seen) {
            seen = model.revision;
            is_changed = true;
        }
        if (is_changed) window.invalidate();
    }
}

fn toMinute(ms: i64) i64 {
    return ms - @mod(ms, std.time.ms_per_min);
}
