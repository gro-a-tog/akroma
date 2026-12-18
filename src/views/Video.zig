//! A video, `m.video`, in the timeline: first its thumbnail under a button
//! that plays it; then, once the file came, zui's player with its
//! controls, which plays with sound.
//!
//! The player reads the file from memory, where the media cache keeps it
//! (`playing`), so the clear bytes of an encrypted video go to no file. A
//! playing video runs no body: zui shows each picture when its time comes,
//! and its controls are a view of their own. The player lives as long as
//! this view, which destroys it in `deinit`, as `Ui.video` asks, and then
//! lets the cache free the bytes.

const Video = @This();

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Player = zui.video.Player;
const Room = @import("../Room.zig");
const media = @import("../media.zig");
const Cache = media.Cache;
const look = @import("look.zig");
const pictures = @import("pictures.zig");
const playing = @import("playing.zig");

player: ?*Player = null,
/// Whether the user asked it to play, which fetches the file.
is_wanted: bool = false,
/// The file, which the cache keeps from the user's ask until the view goes.
held: ?playing.Held = null,
/// Whether the file came but did not open.
is_broken: bool = false,

pub const Props = struct {
    attachment: media.Attachment,
    media: ?*Cache,
    /// The size the video shows at.
    size: [2]f32,
};

pub fn render(video: *Video, ui: *Ui, props: Props) !void {
    if (video.is_wanted and video.held == null) if (props.media) |cache| {
        video.held = try playing.hold(ui, cache, props.attachment);
    };
    if (video.player == null and video.is_wanted and !video.is_broken) if (props.media) |cache| switch (try playing.open(ui, cache, props.attachment)) {
        .waiting => {},
        .broken => video.is_broken = true,
        .player => |player| video.player = player,
    };
    if (video.player) |player| {
        const size = props.size;
        return ui.videoPlayer(player, .{ .width = .{ .fixed = size[0] }, .height = .{ .fixed = size[1] }, .radius = .all(12), .classes = comptime &.{.named("video")} }, .{ .parts = &playing.parts });
    }
    try poster(video, ui, props);
}

pub fn deinit(video: *Video, _: std.Io) void {
    // The bytes the player read may go once `destroy` returned.
    if (video.player) |player| player.destroy();
    if (video.held) |held| held.release();
    video.* = undefined;
}

/// The video before it plays: its thumbnail, or a dark box, with a button
/// over it that plays it, and how far the file came once asked for.
fn poster(video: *Video, ui: *Ui, props: Props) !void {
    const attachment = props.attachment;
    const size = props.size;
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
