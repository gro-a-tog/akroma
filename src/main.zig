//! Akroma, a Matrix client: opens the window and runs the event loop until the
//! window closes. `--demo` runs on a demo account built into the program
//! in place of a homeserver. Accounts live under
//! `$XDG_DATA_HOME/akroma/`, and the last one opens at launch. A launch
//! while Akroma runs raises its window and ends.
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

/// Bytes of decoded pictures that no view draws which the window keeps, so
/// that a picture scrolled away and back shows at once. A timeline picture
/// takes about 1.2 MB decoded and an avatar about 36 kB.
const picture_budget = 16 << 20;

/// The application id, which is also the name Akroma owns on the session bus,
/// and the one its entry in `share/applications` carries.
const app_id = "io.github.gro_a_tog.Akroma";

/// How long a launch waits to hear whether Akroma runs already, which a
/// program that hangs never says.
const claim_patience: std.Io.Duration = .fromSeconds(2);

/// How often a launch looks whether the accounts are free.
const accounts_retry_ms = std.time.ms_per_s;

const Options = struct {
    color_scheme: ?zui.css.query.Preferences.ColorScheme = null,
    is_demo: bool = false,
    is_signed_in: bool = false,
    room: ?[]const u8 = null,
    is_members_shown: bool = false,
    is_still: bool = false,
    /// The wall clock at the start, in milliseconds since the epoch, when
    /// the command line sets it.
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

/// Where the model's answers come from.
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
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try Options.parse(args[1..]);
    var is_launched_again = false;
    try run(init, options, &is_launched_again);
    if (is_launched_again) return std.process.replace(init.io, .{ .argv = args });
}

/// Runs the program until its window closes. Sets `is_launched_again` when a
/// launch came after that, which still found this one on the bus.
fn run(init: std.process.Init, options: Options, is_launched_again: *bool) !void {
    const gpa = init.gpa;
    const io = init.io;
    const environment: homeserver.Accounts.Environment = .{
        .data_home = init.environ_map.get("XDG_DATA_HOME"),
        .home = init.environ_map.get("HOME"),
    };
    const clock: Clock = .init(io, options.now_ms);

    // The model, the state and the media cache outlive the window. The
    // source stops first, since its worker reads the strings of the model's
    // requests and its fetcher fills the cache.
    var model: Model = .init(gpa);
    defer model.deinit();
    var media_dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var media_dir: media.Directory = try .create(io, init.environ_map, &media_dir_buffer);
    defer media_dir.cleanup(io);
    var cache: media.Cache = .init(gpa, io, .{});
    defer cache.deinit();
    model.media = &cache;
    var sdk_dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sdk_dir = try std.mem.print(&sdk_dir_buffer, "{s}/sdk", .{media_dir.path});
    var zone: Zone = .load(gpa, io, init.environ_map);
    defer zone.deinit();
    var state: State = try .init(gpa);
    defer state.deinit();
    state.now_ms = toMinute(clock.now(io));
    state.zone = &zone;
    var app: zui.App(Native) = try .init(gpa, io, .{ .app_id = app_id });
    defer app.deinit();
    // Last of all, since the account takes a moment to close.
    defer while (app.takeEvent()) |taken| {
        var event = taken;
        defer event.deinit(gpa);
        if (event == .activate and event.activate.err == null) is_launched_again.* = true;
    };
    // Asked first, since the answer comes while the rest starts. A run with
    // accounts of its own is another program than the user's.
    const is_claiming = !options.is_demo and environment.isDefault();
    if (is_claiming) try app.ask(.none, .{ .claim = .{ .id = app_id } });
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
    // Closed after the source, whose worker writes to the last moment.
    var accounts: ?homeserver.Accounts = null;
    defer if (accounts) |*kept| kept.close(gpa);
    var source: Source = if (options.is_demo)
        .{ .demo = try .init(gpa, .{ .is_lively = !options.is_still }) }
    else
        .{ .homeserver = try .init(gpa, io, .{
            .wake = app.invalidator(.named("homeserver")),
            .media = &cache,
            .media_cache_path = sdk_dir,
        }) };
    defer source.deinit();
    var demo_files: ?std.Io.Future(void) = if (options.is_demo) try io.concurrent(demo.Source.fetch, .{ &source.demo, &cache }) else null;
    defer if (demo_files) |*task| task.cancel(io);
    const start_token: []const u8 = if (is_claiming) try takeName(&app, gpa) orelse return else "";
    defer gpa.free(start_token);
    // Only now, so that of two launches at once the one that has the name
    // finds the accounts free.
    if (source == .homeserver) {
        try openAccounts(&accounts, gpa, io, environment, &source.homeserver, &model);
        try source.homeserver.askDesktop(&app);
    }
    if (options.is_demo) model.sign_in.hint = demo.Source.hint;
    if (options.is_signed_in) try source.demo.signInNow(&model, clock.now(io));
    if (options.room) |id| {
        const r = model.roomById(id) orelse {
            log.err("no room has the id {s}", .{id});
            return error.InvalidArgument;
        };
        try state.show(r);
        state.is_members_shown = options.is_members_shown;
    }
    const window = try app.openWindow(Shell, .{ .model = &model, .state = &state }, .{
        .title = "Akroma",
        .size = .{ .w = 1120, .h = 740 },
        .min_size = Shell.min_size,
        .keymap = &keys.keymap,
    });
    // Tells the launcher that the start has ended, and the compositor that a
    // person asked for this window.
    try window.activate(start_token);
    try window.content.setSheet(sheet.source, null);
    try window.content.setImageBudget(picture_budget);
    // zui drops what it cannot read of a sheet, as CSS does, and reports it.
    const diagnostics = window.content.core.sheetDiagnostics();
    for (diagnostics.errors) |dropped| log.warn("app.css:{f}", .{diagnostics.fmt(dropped)});
    if (options.color_scheme) |scheme| window.content.setPreferences(.{ .color_scheme = scheme });

    // Also where the compositor goes away and `poll` fails.
    defer keepLastDrafts(&state, &model, &source);

    var accounts_due_ms: ?i64 = null;
    var seen = model.revision;
    while (app.isRunning()) {
        const now_ms = clock.now(io);
        const next_minute = toMinute(now_ms) + std.time.ms_per_min;
        var wake_ms = if (source.nextDue(&model)) |due| @min(due, next_minute) else next_minute;
        if (notifier.nextDue()) |due| wake_ms = @min(wake_ms, due);
        if (state.draft_due_ms) |due| wake_ms = @min(wake_ms, due);
        if (model.sign_in.is_in_use and accounts_due_ms == null) accounts_due_ms = now_ms + accounts_retry_ms;
        if (accounts_due_ms) |due| wake_ms = @min(wake_ms, due);
        try app.poll(.{ .duration = .{ .raw = .fromMilliseconds(@max(1, wake_ms - now_ms)), .clock = .awake } });
        // The frames ran in the poll, so no body holds bytes of the cache.
        cache.trim();
        // A wake of the homeserver source's worker only ends the poll, and
        // the desktop answers only what the source asked of it.
        const is_open = app.windows.items.len != 0;
        while (app.takeEvent()) |taken| {
            var event = taken;
            defer event.deinit(gpa);
            switch (event) {
                .secret => |answered| if (source == .homeserver) try source.homeserver.answerSecret(&model, answered),
                .notification => |acted| if (is_open) if (Notifier.roomOf(&model, acted)) |r| {
                    try state.show(r);
                    try window.activate(acted.token);
                    window.requestAttention();
                    window.invalidate();
                },
                .notification_failed => |failed| notifier.fail(failed),
                // A launch from a terminal brings no token, and compositors
                // forget one after a while. The compositor then only marks
                // the window, unless it has the focus already.
                .activate => |launch| if (launch.err) |err| {
                    // The answer to this program's own claim, late.
                    log.info("a later launch cannot raise this window: {t}", .{err});
                } else if (!is_open) {
                    is_launched_again.* = true;
                } else {
                    try window.activate(launch.token);
                    window.requestAttention();
                },
                .timer, .woken, .handed_over => {},
            }
        }
        if (!is_open) break;
        if (state.takeConfirmedPaste()) |pasted| {
            defer gpa.free(pasted.bytes);
            try sendPasted(io, &media_dir, &model, pasted);
        }

        const after_ms = clock.now(io);
        if (accounts_due_ms) |due| if (after_ms >= due) {
            accounts_due_ms = null;
            try openAccounts(&accounts, gpa, io, environment, &source.homeserver, &model);
        };
        try state.keepDrafts(&model, after_ms);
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

/// Waits for the answer to the claim of `app_id`. Returns the launcher's token
/// for the window, empty without one, which the caller owns, or null when
/// another Akroma took this launch. Without an answer the launch goes on, and
/// the lock on the accounts keeps it from them.
fn takeName(app: *zui.App(Native), gpa: std.mem.Allocator) !?[]u8 {
    const deadline = (std.Io.Timeout{ .duration = .{ .raw = claim_patience, .clock = .awake } }).toDeadline(app.io);
    while (app.isRunning() and deadline.toDurationFromNow(app.io).?.raw.nanoseconds > 0) {
        try app.poll(deadline);
        while (app.takeEvent()) |taken| {
            var event = taken;
            defer event.deinit(gpa);
            switch (event) {
                .activate => |launch| {
                    if (launch.err) |err| log.info("a later launch cannot raise this window: {t}", .{err});
                    return try gpa.dupe(u8, launch.token);
                },
                .handed_over => {
                    log.info("Akroma runs already, and its window was raised", .{});
                    return null;
                },
                else => {},
            }
        }
    }
    log.warn("nothing says whether Akroma runs already", .{});
    return &.{};
}

/// Opens the accounts and has `source` open the last one. While another
/// Akroma has them open, the model says so, and a later call tries again.
fn openAccounts(
    accounts: *?homeserver.Accounts,
    gpa: std.mem.Allocator,
    io: std.Io,
    environment: homeserver.Accounts.Environment,
    source: *homeserver.Source,
    model: *Model,
) !void {
    accounts.* = homeserver.Accounts.open(gpa, io, environment) catch |err| {
        if (err != error.WouldBlock) log.warn("accounts end with the program, since their directory does not open: {t}", .{err});
        return model.setInUse(err == error.WouldBlock);
    };
    model.setInUse(false);
    try source.keepAccounts(model, &accounts.*.?);
}

/// Hands the source every draft that changed since it took one, which it
/// writes as it ends.
fn keepLastDrafts(state: *State, model: *Model, source: *Source) void {
    if (source.* != .homeserver) return;
    state.keepDrafts(model, null) catch |err| return log.warn("the last draft is not kept: {t}", .{err});
    source.homeserver.handDrafts(model) catch |err| log.warn("the last draft is not kept: {t}", .{err});
}

/// Sends the dropped files, or the pasted picture from a file of the runtime
/// directory that this writes, since a view has no `Io` to write it.
fn sendPasted(io: std.Io, media_dir: *const media.Directory, model: *Model, pasted: State.Pasted) !void {
    const r = model.room(pasted.room) orelse return;
    if (pasted.files()) |files| {
        var each = files.iterator();
        while (each.next()) |path| try model.sendFile(r, path);
        return;
    }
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
