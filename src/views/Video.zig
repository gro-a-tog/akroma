//! A video, `m.video`, in the timeline: its thumbnail with a play button,
//! then zui's player with its controls, whose last part or F shows it in
//! the theater. The view destroys its player in `deinit`, unless it handed
//! it to the theater (`State.watch`), and takes it back once that closed.

const Video = @This();

const std = @import("std");
const assert = std.safety.assert;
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
/// Whether the player takes the keyboard's focus as it comes, from the play
/// button or what stood in for it.
takes_focus: bool = false,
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

/// The player with its controls, whose fullscreen part takes it to the
/// theater.
fn shown(video: *Video, ui: *Ui, props: Props, player: *Player) !void {
    const size = video.shownSize(props.attachment);
    var box = pictures.boxWithin(size[0], size[1]);
    box.id = .named("frame");
    box.position = .relative;
    box.classes = comptime &.{.named("video")};
    const frame = ui.open(box);
    defer ui.close(frame);
    // The box has the video's proportions but for a part of a pixel, which
    // `contain` would leave as a band with square corners beside it.
    const slot = ui.videoPlayer(player, .{ .width = .fill, .height = .fill }, .{ .parts = &playing.parts, .picture = .{ .fit = .cover } });
    playing.takeFocus(ui, slot, &video.takes_focus);
    if (ui.actionData(zui.video.controls.Fullscreen)) |pressed| if (pressed.player == player) {
        props.state.watch(.{ .room = props.room, .event_id = props.event_id, .player = player, .held = video.held });
        video.player = null;
        video.held = null;
    };
}

/// The box of a video that the theater shows, which says so.
fn away(video: *Video, ui: *Ui, props: Props) void {
    const size = video.shownSize(props.attachment);
    var box = pictures.boxWithin(size[0], size[1]);
    box.id = .named("away");
    box.align_main = .center;
    box.align_cross = .center;
    box.classes = comptime &.{ .named("video"), .named("away") };
    const node = ui.open(box);
    defer ui.close(node);
    look.text(ui, "Playing in fullscreen", look.classes.caption, .{});
}

/// The video before it plays: its thumbnail, or a dark box, with its
/// length in a corner and a button over it that plays it, and how far the
/// file came once asked for.
fn poster(video: *Video, ui: *Ui, props: Props) !void {
    const attachment = props.attachment;
    const size = video.shownSize(attachment);
    var box = pictures.boxWithin(size[0], size[1]);
    box.radius = .all(12);
    var frame_box = box;
    frame_box.id = .named("poster");
    frame_box.position = .relative;
    frame_box.align_main = .center;
    frame_box.align_cross = .center;
    frame_box.clickable = true;
    frame_box.cursor = .pointer;
    frame_box.classes = comptime &.{ .named("picture"), .named("poster") };
    const frame = ui.open(frame_box);
    defer ui.close(frame);
    if (attachment.thumbnail) |thumbnail| {
        const picture: Room.Picture = .{ .bytes = thumbnail.bytes, .source = thumbnail.source, .width = thumbnail.width orelse 0, .height = thumbnail.height orelse 0 };
        const behind = ui.open(.{ .position = .absolute, .inset = &.{ .top = .{ .fixed = 0 }, .bottom = .{ .fixed = 0 }, .left = .{ .fixed = 0 }, .right = .{ .fixed = 0 } } });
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
    const button = over: {
        // Positioned after the thumbnail, so that it paints over it.
        const over = ui.open(.{ .position = .relative });
        defer ui.close(over);
        break :over try playButton(video, ui, props);
    };
    ui.describe(frame, .{ .role = .button, .name = attachment.name });
    if (ui.wasClicked(frame)) {
        video.is_wanted = true;
        if (button) |node| ui.focus(node);
    }
}

/// The round button that plays, or what keeps it from playing yet. Returns
/// the element that holds the focus until the player takes it, which has one
/// id throughout, or null when nothing plays.
fn playButton(video: *Video, ui: *Ui, props: Props) !?Ui.Node {
    if (video.is_broken) {
        look.text(ui, "This cannot be played.", look.classes.caption, .{});
        return null;
    }
    if (video.is_wanted) if (props.media) |cache| {
        const loading = ui.open(.{ .id = .named("play"), .focusable = true, .key_context = look.button_context, .classes = comptime &.{.named("loading")} });
        defer ui.close(loading);
        ui.tabIndex(loading, -1);
        ui.describe(loading, .{ .role = .status, .name = "Loading" });
        playing.followFocus(ui, loading, &video.takes_focus);
        const progress = try playing.progress(ui, cache, props.attachment, .{
            .text = comptime &.{ .named("type-caption"), .named("play") },
            .again = comptime &.{ .named("droplet"), .named("small") },
        });
        // The button that was clicked goes, and the focus with it.
        if (progress == .retried) ui.focus(loading);
        return loading;
    };
    const button = ui.open(.{ .id = .named("play"), .clickable = true, .focusable = true, .key_context = look.button_context, .align_main = .center, .align_cross = .center, .classes = comptime &.{.named("play")} });
    defer ui.close(button);
    ui.icon(icons.play, .{ .size = 18 });
    ui.describe(button, .{ .role = .button, .name = "Play" });
    if (ui.wasClicked(button)) video.is_wanted = true;
    playing.followFocus(ui, button, &video.takes_focus);
    return button;
}
