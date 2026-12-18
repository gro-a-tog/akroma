//! akroma: opens the window of the Matrix client and runs until the
//! window closes. The client signs in to the homeserver the form names,
//! through matrix-sdk, or with `--demo` to the demo source, which holds a
//! demo account and its rooms inside the program.
//!
//! The loop is the program's own, as zui's `App.poll` lets a caller keep
//! one: each turn sleeps until an event, the source's next answer or the
//! next minute, lets the source answer what the views asked, and marks the
//! window changed when the model moved. The homeserver source answers from
//! a task of its own, and wakes the loop through `App.invalidator`.
//!
//! The homeserver source keeps each account under
//! `$XDG_DATA_HOME/akroma/` and opens the last one at launch. The loop
//! hands the desktop what the source asks about its pickle key, and the
//! source the desktop's answer. It hands the desktop the notifications of
//! messages that came while the window was not looked at, and shows the
//! room of one a person clicked. A picture pasted into the composer, once
//! the person chose to send it, goes to a file of the runtime directory,
//! and from there as any file the account sends.
//!
//! The times the views show are on the clocks of the local zone, which
//! `Zone.load` finds as the C library does.
//!
//! The media the views fetch, avatars, pictures, videos and files, go
//! through one cache, which the source's fetcher fills. zui keeps the
//! pictures that the window draws and those that fit `picture_budget`, and
//! the cache keeps the bytes of pictures within its own budget, which the
//! loop trims between frames. Videos and sounds play from memory, and
//! the cache keeps their bytes while a view plays them. When the program
//! ends it logs how many frames it drew and how many bodies it ran, the
//! cost of what it showed.
//!
//! Options:
//!
//!     --light, --dark      the color scheme, over the desktop's
//!     --now=<ms>           the wall clock at the start, in milliseconds
//!                          since the epoch, so that every run reads alike
//!     --demo               the demo source instead of a homeserver
//!
//! and, with `--demo`, for a proof that shows a given state:
//!
//!     --signed-in          start signed in as the demo account
//!     --room=<id>          start in the room with that id
//!     --members            start with the members shown
//!     --still              no messages, reactions or typing on their own

const std = @import("std");
const zui = @import("zui");
const Native = @import("native");
const app_module = @import("app");
const Model = app_module.Model;
const demo = app_module.demo;
const homeserver = app_module.homeserver;
const media = app_module.media;
const Notifier = app_module.Notifier;
const State = app_module.views.State;
const Zone = app_module.views.Zone;
const Shell = app_module.views.Shell;
const keys = app_module.views.keys;
const sheet = app_module.sheet;

const log = std.log.scoped(.akroma);

/// How many bytes of decoded pictures that no view draws the window keeps,
/// so that a picture scrolled away and back shows at once. A picture of
/// the timeline takes about 1.2 MB decoded and an avatar about 36 kB.
const picture_budget = 16 << 20;

const Options = struct {
    color_scheme: ?zui.css.query.Preferences.ColorScheme = null,
    is_demo: bool = false,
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
            } else if (std.mem.eql(u8, arg, "--demo")) {
                options.is_demo = true;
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
        const needs_demo = options.is_signed_in or options.room != null or options.is_members_shown or options.is_still;
        if (needs_demo and !options.is_demo) {
            log.err("--signed-in, --room, --members and --still need --demo", .{});
            return error.InvalidArgument;
        }
        return options;
    }
};

/// Where the model's answers come from: one of two, known when the program
/// is built, so a switch picks the call.
const Source = union(enum) {
    demo: demo.Source,
    homeserver: homeserver.Source,

    fn deinit(source: *Source) void {
        switch (source.*) {
            inline else => |*s| s.deinit(),
        }
    }

    fn nextDue(source: *const Source, model: *const Model) ?i64 {
        return switch (source.*) {
            inline else => |*s| s.nextDue(model),
        };
    }

    fn serve(source: *Source, model: *Model, now_ms: i64) !void {
        switch (source.*) {
            inline else => |*s| try s.serve(model, now_ms),
        }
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
    const environment: homeserver.Accounts.Environment = .{
        .data_home = init.environ_map.get("XDG_DATA_HOME"),
        .home = init.environ_map.get("HOME"),
    };
    const options = try Options.parse(args[1..]);
    const clock: Clock = .init(io, options.now_ms);

    // The model, the state and the media cache outlive the window that
    // shows them. The source goes first: its worker reads the strings of
    // the model's requests, and wakes the app, and its fetcher fills the
    // cache, until they stop.
    var model: Model = .init(gpa);
    defer model.deinit();
    var media_dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var media_dir: media.Directory = try .create(io, init.environ_map, &media_dir_buffer);
    defer media_dir.cleanup(io);
    var cache: media.Cache = .init(gpa, io, .{});
    defer cache.deinit();
    if (!options.is_demo) model.media = &cache;
    var sdk_dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sdk_dir = try std.mem.print(&sdk_dir_buffer, "{s}/sdk", .{media_dir.path});
    var zone: Zone = .load(gpa, io, init.environ_map);
    defer zone.deinit();
    var state: State = try .init(gpa);
    defer state.deinit();
    state.now_ms = toMinute(clock.now(io));
    state.zone = &zone;
    var app: zui.App(Native) = try .init(gpa, io, .{ .app_id = "io.github.gro_a_tog.Akroma" });
    defer app.deinit();
    // The cache wakes the loop once a notification's avatar came.
    var notifier: Notifier = .init(gpa, app.invalidator(.named("notifier")));
    defer notifier.deinit();
    defer log.info("{d} wakeups, {d} events, {d} frames, {d} bodies rendered, {d} bodies in event passes, {d} layouts", .{
        app.stats.wakeups,
        app.stats.events,
        app.stats.frames,
        app.stats.views_rendered,
        app.stats.event_views,
        app.stats.layouts,
    });
    var source: Source = if (options.is_demo)
        .{ .demo = try .init(gpa, .{ .is_lively = !options.is_still }) }
    else
        .{ .homeserver = try .init(gpa, io, .{
            .wake = app.invalidator(.named("homeserver")),
            .media = &cache,
            .media_cache_path = sdk_dir,
        }) };
    defer source.deinit();
    var accounts: ?homeserver.Accounts = if (options.is_demo) null else homeserver.Accounts.open(gpa, io, environment) catch |err| accounts: {
        log.warn("accounts end with the program, since their directory does not open: {t}", .{err});
        break :accounts null;
    };
    defer if (accounts) |*kept| kept.close(gpa);
    if (accounts) |*kept| {
        try source.homeserver.keepAccounts(&model, kept);
        try source.homeserver.askDesktop(&app);
    }
    if (options.is_demo) model.sign_in.hint = demo.Source.hint;
    if (options.is_signed_in) try source.demo.signInNow(&model, clock.now(io));
    if (options.room) |id| {
        const r = model.roomById(id) orelse {
            log.err("no room has the id {s}", .{id});
            return error.InvalidArgument;
        };
        state.show(r);
        state.is_members_shown = options.is_members_shown;
    }
    const window = try app.openWindow(Shell, .{ .model = &model, .state = &state }, .{
        .title = "Matrix",
        .size = .{ .w = 1120, .h = 740 },
        .min_size = .{ .w = 360, .h = 480 },
        .keymap = &keys.keymap,
    });
    try window.content.setSheet(sheet.source, null);
    try window.content.setImageBudget(picture_budget);
    // zui drops what it cannot read of a sheet, as CSS does, and says so.
    const diagnostics = window.content.core.sheetDiagnostics();
    for (diagnostics.errors) |dropped| log.warn("app.css:{f}", .{diagnostics.fmt(dropped)});
    if (options.color_scheme) |scheme| window.content.setPreferences(.{ .color_scheme = scheme });

    var seen = model.revision;
    while (app.isRunning()) {
        const now_ms = clock.now(io);
        const next_minute = toMinute(now_ms) + std.time.ms_per_min;
        var wake_ms = if (source.nextDue(&model)) |due| @min(due, next_minute) else next_minute;
        if (notifier.nextDue()) |due| wake_ms = @min(wake_ms, due);
        try app.poll(.{ .duration = .{ .raw = .fromMilliseconds(@max(1, wake_ms - now_ms)), .clock = .awake } });
        // The frames ran in the poll, and no body holds bytes of the cache.
        cache.trim();
        // A wake of the homeserver source's worker only ends the poll, and
        // the desktop answers only what the source asked of it.
        while (app.takeEvent()) |taken| {
            var event = taken;
            defer event.deinit(gpa);
            switch (event) {
                .secret => |answered| if (source == .homeserver) try source.homeserver.answerSecret(&model, answered),
                .notification => |acted| if (Notifier.roomOf(&model, acted)) |r| {
                    state.show(r);
                    try window.activate(acted.token);
                    window.invalidate();
                },
                .notification_failed => |failed| notifier.fail(failed),
                else => {},
            }
        }
        if (app.windows.items.len == 0) break;
        if (state.takeConfirmedPaste()) |pasted| {
            defer gpa.free(pasted.bytes);
            try sendPasted(io, &media_dir, &model, pasted);
        }

        const after_ms = clock.now(io);
        try source.serve(&model, after_ms);
        if (source == .homeserver) try source.homeserver.askDesktop(&app);
        // The room shown is the one looked at while the window is active.
        const shown_state = window.state();
        const looked_at = if (shown_state.activated and !shown_state.suspended) state.shown else null;
        try notifier.update(&model, looked_at, &app, after_ms);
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

/// Writes the picture that the person pasted and chose to send to a file
/// of the runtime directory, and sends the file as the composer sends one
/// the chooser gave, since a view has no `Io` to write it.
fn sendPasted(io: std.Io, media_dir: *const media.Directory, model: *Model, pasted: State.Pasted) !void {
    const r = model.room(pasted.room) orelse return;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = media_dir.write(io, pasted.serial, pasted.name(), pasted.bytes, &buffer) catch |err| {
        log.warn("a pasted picture was not sent, since its file could not be written: {t}", .{err});
        return;
    };
    try model.sendFile(r, path);
}

/// The start of the minute that `ms` falls in, so that the times the views
/// show change once a minute and not each frame.
fn toMinute(ms: i64) i64 {
    return ms - @mod(ms, std.time.ms_per_min);
}
