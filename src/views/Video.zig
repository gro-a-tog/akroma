//! A video, `m.video`, in the timeline, at its own proportions: first its
//! thumbnail, or a dark box, with its length in a corner and a button that
//! plays it; then, once the file came, zui's player, whose controls float
//! over the foot of the picture while the pointer or the keyboard is on it
//! or it does not play, with a button that shows it over the whole window,
//! in the theater.
//!
//! The player reads the file from memory, where the media cache keeps it
//! (`playing`), so the clear bytes of an encrypted video go to no file. A
//! playing video runs no body: zui shows each picture when its time comes,
//! and its controls are a view of their own. The player lives as long as
//! this view, which destroys it in `deinit`, as `Ui.video` asks, and then
//! lets the cache free the bytes, unless the view handed both to the
//! theater (`State.watch`). The state owns them then, and the view of the
//! message takes them back once the theater closed (`State.takeWatching`),
//! so that the video plays on where it was, with no second player.

const Video = @This();

const std = @import("std");
const assert = std.lang.assert;
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Player = zui.video.Player;
const Room = @import("../Room.zig");
const media = @import("../media.zig");
const Cache = media.Cache;
const State = @import("State.zig");
const look = @import("look.zig");
const pictures = @import("pictures.zig");
const playing = @import("playing.zig");
const time = @import("time.zig");

player: ?*Player = null,
/// Whether the user asked it to play, which fetches the file.
is_wanted: bool = false,
/// The file, which the cache keeps from the user's ask until the view goes.
held: ?playing.Held = null,
/// Whether the file came but did not open.
is_broken: bool = false,
/// The size the video showed at once a player opened it, which the box
/// keeps while the theater shows the video.
size: ?[2]f32 = null,

pub const Props = struct {
    attachment: media.Attachment,
    media: ?*Cache,
    state: *State,
    /// The room and the event of its message, by which the theater finds
    /// the message.
    room: Room.Key,
    event_id: []const u8,
    /// Whether the theater shows it over the window.
    is_watched: bool,
};

/// The largest a video shows in the timeline, its width and its height.
pub const bounds: [2]f32 = .{ 480, 360 };

pub fn render(video: *Video, ui: *Ui, props: Props) !void {
    if (props.is_watched) return away(video, ui, props);
    if (props.state.takeWatching(props.event_id)) |watching| {
        // The theater closed, and the video plays on here. A view that
        // handed it over has no player, and nor has one mounted since,
        // which the theater kept from the pointer.
        assert(video.player == null and video.held == null);
        video.player = watching.player;
        video.held = watching.held;
        video.is_wanted = true;
    }
    if (video.is_wanted and video.held == null) if (props.media) |cache| {
        video.held = try playing.hold(ui, cache, props.attachment);
    };
    if (video.player == null and video.is_wanted and !video.is_broken) if (props.media) |cache| switch (try playing.open(ui, cache, props.attachment)) {
        .waiting => {},
        .broken => video.is_broken = true,
        .player => |player| video.player = player,
    };
    if (video.player) |player| return shown(video, ui, props, player);
    try poster(video, ui, props);
}

pub fn deinit(video: *Video, _: std.Io) void {
    // The bytes the player read may go once `destroy` returned.
    if (video.player) |player| player.destroy();
    if (video.held) |held| held.release();
    video.* = undefined;
}

/// The size the video shows at within `bounds`: its own once a player
/// opened it, else the size its message gives, else a wide box.
fn shownSize(video: *Video, attachment: media.Attachment) [2]f32 {
    if (video.player) |player| {
        const width, const height = player.size();
        if (width != 0 and height != 0) video.size = media.fitWithin(width, height, bounds);
    }
    if (video.size) |size| return size;
    const width = attachment.width orelse 0;
    const height = attachment.height orelse 0;
    if (width != 0 and height != 0) return media.fitWithin(width, height, bounds);
    return .{ bounds[0], @round(bounds[0] * 9 / 16) };
}

/// The player with its controls, and the button that takes it to the
/// theater, which floats at the end of the controls' bar.
fn shown(video: *Video, ui: *Ui, props: Props, player: *Player) !void {
    const size = video.shownSize(props.attachment);
    const frame = ui.open(.{
        .id = .named("frame"),
        .width = .{ .fixed = size[0] },
        .height = .{ .fixed = size[1] },
        .position = .relative,
        .classes = comptime &.{.named("video")},
    });
    defer ui.close(frame);
    ui.videoPlayer(player, .{ .width = .fill, .height = .fill }, .{ .parts = &playing.parts });
    if (fullscreenTool(ui, icons.maximize, "Fullscreen")) {
        props.state.watch(.{ .room = props.room, .event_id = props.event_id, .player = player, .held = video.held });
        video.player = null;
        video.held = null;
    }
}

/// The tool beside the end of a player's bar that shows it over the window
/// or brings it back, which zui's controls have no part for (zui-gaps 22).
/// Whether it was clicked.
pub fn fullscreenTool(ui: *Ui, icon: zui.icon.Icon, name: []const u8) bool {
    // The sheet places it at the bar's end (`.fullscreen-corner`).
    const corner = ui.open(.{ .position = .absolute, .classes = comptime &.{.named("fullscreen-corner")} });
    defer ui.close(corner);
    const tool = look.tool(ui, .named("fullscreen"), icon, name, .icon, comptime &.{ .named("tool"), .named("icon"), .named("fullscreen") });
    return ui.wasClicked(tool);
}

/// The box of a video that the theater shows, which says so.
fn away(video: *Video, ui: *Ui, props: Props) void {
    const size = video.shownSize(props.attachment);
    const box = ui.open(.{
        .id = .named("away"),
        .width = .{ .fixed = size[0] },
        .height = .{ .fixed = size[1] },
        .align_main = .center,
        .align_cross = .center,
        .classes = comptime &.{ .named("video"), .named("away") },
    });
    defer ui.close(box);
    look.text(ui, "Playing in fullscreen", look.classes.caption, .{});
}

/// The video before it plays: its thumbnail, or a dark box, with its
/// length in a corner and a button over it that plays it, and how far the
/// file came once asked for.
fn poster(video: *Video, ui: *Ui, props: Props) !void {
    const attachment = props.attachment;
    const size = video.shownSize(attachment);
    const box: zui.style.Box = .{ .width = .{ .fixed = size[0] }, .height = .{ .fixed = size[1] }, .radius = .all(12) };
    const frame = ui.open(.{
        .id = .named("poster"),
        .width = box.width,
        .height = box.height,
        .position = .relative,
        .align_main = .center,
        .align_cross = .center,
        .clickable = true,
        .cursor = .pointer,
        .classes = comptime &.{ .named("picture"), .named("poster") },
    });
    defer ui.close(frame);
    if (attachment.thumbnail) |thumbnail| {
        const picture: Room.Picture = .{ .bytes = thumbnail.bytes, .source = thumbnail.source, .width = thumbnail.width orelse 0, .height = thumbnail.height orelse 0 };
        const behind = ui.open(.{ .position = .absolute, .inset = &.{ .top = .{ .fixed = 0 }, .left = .{ .fixed = 0 } } });
        defer ui.close(behind);
        // The dark box stands in while it comes, or when it cannot show.
        _ = try pictures.image(ui, props.media, picture, pictures.timeline, box, .{ .fit = .cover });
    }
    if (attachment.duration_ms) |ms| {
        const corner = ui.open(.{ .position = .absolute, .inset = &.{ .top = .{ .fixed = 8 }, .left = .{ .fixed = 8 } }, .classes = comptime &.{.named("length-badge")} });
        defer ui.close(corner);
        var buffer: [16]u8 = undefined;
        look.text(ui, time.length(&buffer, ms), comptime &.{.named("type-caption")}, .{});
    }
    {
        // Positioned after the thumbnail, so that it paints over it.
        const over = ui.open(.{ .position = .relative });
        defer ui.close(over);
        try playButton(video, ui, props);
    }
    ui.describe(frame, .{ .role = .button, .name = attachment.name });
    if (ui.wasClicked(frame)) video.is_wanted = true;
}

/// The round button that plays, or what keeps it from playing yet.
fn playButton(video: *Video, ui: *Ui, props: Props) !void {
    if (video.is_broken) return look.text(ui, "This cannot be played.", look.classes.caption, .{});
    if (video.is_wanted) if (props.media) |cache| {
        const classes: playing.Classes = .{
            .text = comptime &.{ .named("type-caption"), .named("play") },
            .again = comptime &.{ .named("droplet"), .named("small") },
        };
        if (!try playing.progress(ui, cache, props.attachment, classes)) return;
    };
    const button = ui.open(.{ .id = .named("play"), .clickable = true, .focusable = true, .key_context = look.button_context, .align_main = .center, .align_cross = .center, .classes = comptime &.{.named("play")} });
    defer ui.close(button);
    ui.icon(icons.play, .{ .size = 18 });
    ui.describe(button, .{ .role = .button, .name = "Play" });
    if (ui.wasClicked(button)) video.is_wanted = true;
}
