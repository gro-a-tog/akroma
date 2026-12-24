//! What a video and a sound share before they play: the cache request for
//! the file, its state while it comes, and the player opened once it came.
//! The player reads the bytes from memory, so that the clear bytes of an
//! encrypted file go to no file, and the view lets them go only after it
//! destroyed the player.

const std = @import("std");
const zui = @import("zui");
const Ui = zui.Ui;
const Class = zui.Tape.Class;
const Player = zui.video.Player;
const media = @import("../media.zig");
const Cache = media.Cache;
const look = @import("look.zig");

/// The app's id, which the system's mixer shows the sound under.
const app_id = "io.github.gro_a_tog.Akroma";

/// The parts of a message's controls: all but the volume, which the
/// system's mixer sets and the arrow keys still change, so that the seek bar
/// has room in a narrow message, and last the part that moves the video to
/// the theater and back.
pub const parts = [_]zui.video.controls.Part{ .play, .seek, .time, .mute, .speed, .fullscreen };

/// The parts of a sound's controls, which the theater does not show.
pub const sound_parts = parts[0 .. parts.len - 1].*;

/// What a player of `attachment` asks the cache for.
pub fn request(attachment: media.Attachment) Cache.Request {
    return .{ .source = attachment.source, .want = .play, .size = attachment.size };
}

/// The file of a view that the user asked to play, which the cache keeps
/// until `release`.
pub const Held = struct {
    cache: *Cache,
    entry: *Cache.Entry,

    /// Lets the cache free the bytes, once the view destroyed the player
    /// that read them.
    pub fn release(held: Held) void {
        held.cache.release(held.entry);
    }
};

/// Asks the cache for the file of `attachment`, as the user asked to play
/// it, and keeps it until the view calls `Held.release`. Null when the
/// cache can take no such request, which `progress` shows as failed.
pub fn hold(ui: *Ui, cache: *Cache, attachment: media.Attachment) !?Held {
    const entry = try cache.hold(request(attachment), ui.invalidator()) orelse return null;
    return .{ .cache = cache, .entry = entry };
}

/// What came of asking to play.
pub const Opened = union(enum) {
    /// The file has not come, or failed, which `progress` shows.
    waiting,
    /// The file came but does not open, which it logged.
    broken,
    player: *Player,
};

/// Reads what came of the file of `attachment`, which the view holds, and
/// once it came opens a player of it and plays it. While it has not come,
/// the body runs again when it comes.
pub fn open(ui: *Ui, cache: *Cache, attachment: media.Attachment) !Opened {
    if (!comptime zui.video.has_files) return .broken;
    const lookup = try cache.get(request(attachment), ui.invalidator());
    if (lookup.state != .ready) return .waiting;
    const options: Player.File.Options = .{
        .sound = .{},
        .label = .{ .title = attachment.name, .app_id = app_id },
    };
    const opened = if (attachment.source == .local)
        Player.openPath(cache.gpa, cache.io, .cwd(), lookup.path, options)
    else
        Player.openBytes(cache.gpa, cache.io, lookup.bytes, options);
    const player = opened catch |err| {
        std.log.scoped(.media).info("{s} does not play: {t}", .{ attachment.name, err });
        return .broken;
    };
    player.play();
    return .{ .player = player };
}

/// The classes of what `progress` declares, which differ on the dark
/// frost of a video's poster and in the well of a sound's card.
pub const Classes = struct {
    text: []const Class,
    again: []const Class,
};

/// What `progress` showed of a file.
pub const Progress = enum {
    ready,
    /// The file has not come, or failed.
    waiting,
    /// This event asks for a file that failed again.
    retried,
};

/// Shows how far the file came while it comes, as a percentage when the
/// message gave its size, and a button that asks again when it failed.
pub fn progress(ui: *Ui, cache: *Cache, attachment: media.Attachment, classes: Classes) !Progress {
    const lookup = try cache.get(request(attachment), ui.invalidator());
    switch (lookup.state) {
        .wanted, .fetching => {
            const total = lookup.size orelse 0;
            if (total != 0) {
                look.print(ui, "{d}%", .{lookup.received * 100 / total}, classes.text, .{});
            } else look.text(ui, "…", classes.text, .{});
            return .waiting;
        },
        .failed => {
            const again = look.tool(ui, .named("again"), null, "Try again", .icon_and_name, classes.again);
            if (!ui.wasClicked(again)) return .waiting;
            try cache.retry(request(attachment), ui.invalidator());
            return .retried;
        },
        .ready => return .ready,
        // Only a picture's bytes go to zui.
        .handed => unreachable,
    }
}

/// Keeps in `takes_focus` whether `node`, which goes once the player
/// comes, has the keyboard's focus, so that the player takes it only from
/// there and never from a field the user went on to.
pub fn followFocus(ui: *Ui, node: Ui.Node, takes_focus: *bool) void {
    if (ui.wasFocused(node)) takes_focus.* = true;
    if (ui.wasBlurred(node)) takes_focus.* = false;
}

/// Gives the focus to the player in `slot` when `takes_focus` is set, and
/// clears it. The focus moves only in an event pass, so a body that renders
/// asks for one at the next frame.
pub fn takeFocus(ui: *Ui, slot: Ui.Node, takes_focus: *bool) void {
    if (!takes_focus.*) return;
    if (ui.mode == .render) return ui.runNextFrame(.named("take-focus"));
    ui.focus(slot);
    takes_focus.* = false;
}
