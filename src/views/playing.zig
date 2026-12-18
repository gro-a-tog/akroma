//! What a video and a sound share before they play: the request that asks
//! the media cache for what a player plays, the state of that request
//! while it comes, and the player opened once it came.
//!
//! The player reads the file's bytes from memory (`Player.openBytes`),
//! so the clear bytes of an encrypted file go to no file. A file on this
//! machine, which the account is sending, plays from its path. The cache
//! keeps the bytes while the view holds them (`hold`), from the user's ask
//! on, and the view lets go once it destroyed its player (`Held.release`),
//! which `Player.destroy` allows as it returns.
//!
//! A namespace of functions, as std/fs/path.zig is.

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
/// system's mixer sets and the controls' arrow keys still change, so that
/// the seek bar has the room of a narrow message, and last the part that
/// shows the video over the whole window, in the theater, or brings it
/// back.
pub const parts = [_]zui.video.controls.Part{ .play, .seek, .time, .mute, .speed, .fullscreen };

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
    /// The player, which plays.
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

/// How far the file came while it comes, as a percentage when the message
/// gave its size, and a button that asks again when it failed. Returns
/// whether the file is ready.
pub fn progress(ui: *Ui, cache: *Cache, attachment: media.Attachment, classes: Classes) !bool {
    const lookup = try cache.get(request(attachment), ui.invalidator());
    switch (lookup.state) {
        .wanted, .fetching => {
            const total = lookup.size orelse 0;
            if (total != 0) {
                look.print(ui, "{d}%", .{lookup.received * 100 / total}, classes.text, .{});
            } else look.text(ui, "…", classes.text, .{});
            return false;
        },
        .failed => {
            const again = look.tool(ui, .named("again"), null, "Try again", .icon_and_name, classes.again);
            if (ui.wasClicked(again)) try cache.retry(request(attachment), ui.invalidator());
            return false;
        },
        .ready => return true,
        // Only a picture's bytes go to zui.
        .handed => unreachable,
    }
}
