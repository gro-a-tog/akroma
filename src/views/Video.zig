//! A video, `m.video`, or a sound, `m.audio`, in the timeline: first its
//! thumbnail, or its name, under a button that plays it; then, once the
//! file came, zui's player with its controls, which plays with sound.
//!
//! The file goes to disk before it plays, since zui's player seeks only in
//! a file (`.audit/probes/client-media/zui-gaps.md`): the media cache
//! writes it in its directory and wakes this body. A playing video runs no
//! body: zui shows each picture when its time comes, and its controls
//! are a view of their own. The player lives as long as this view, which
//! destroys it in `deinit`, as `Ui.video` asks, before the window's next
//! frame.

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

player: ?*Player = null,
/// Whether the user asked it to play, which fetches the file.
is_wanted: bool = false,
/// Whether the file came but did not open.
is_broken: bool = false,

pub const Props = struct {
    attachment: media.Attachment,
    media: ?*Cache,
    /// The size a video shows at, or null for a sound.
    size: ?[2]f32,
};

/// The app's id, which the system's mixer shows the sound under.
const app_id = "io.github.gro_a_tog.Akroma";

pub fn render(video: *Video, ui: *Ui, props: Props) !void {
    if (video.player == null and video.is_wanted and !video.is_broken) try video.open(ui, props);
    if (video.player) |player| {
        if (props.size) |size| {
            ui.videoPlayer(player, .{ .width = .{ .fixed = size[0] }, .height = .{ .fixed = size[1] }, .radius = .all(12), .classes = comptime &.{.named("video")} }, .{});
        } else {
            const row = ui.open(.{ .direction = .column, .gap = 4, .padding = .symmetric(12, 8), .width = .{ .fixed = 320 }, .classes = comptime &.{.named("file-card")} });
            defer ui.close(row);
            look.text(ui, props.attachment.name, look.classes.strong, .{ .overflow = .ellipsis, .max_lines = 1, .width = .fill });
            ui.videoControls(player, .{ .width = .fill }, .{});
        }
        return;
    }
    if (props.size) |size| try poster(video, ui, props, size) else try soundCard(video, ui, props);
}

pub fn deinit(video: *Video, _: std.Io) void {
    if (video.player) |player| player.destroy();
    video.* = undefined;
}

/// Opens the player once the cache wrote the file, and plays it.
fn open(video: *Video, ui: *Ui, props: Props) !void {
    if (!comptime zui.video.has_files) return;
    const cache = props.media orelse return;
    const lookup = try cache.get(request(props), ui.invalidator());
    if (lookup.state != .ready) return;
    const player = Player.openPath(cache.gpa, cache.io, .cwd(), lookup.path, .{
        .sound = .{},
        .label = .{ .title = props.attachment.name, .app_id = app_id },
    }) catch |err| {
        std.log.scoped(.media).info("{s} does not play: {t}", .{ props.attachment.name, err });
        video.is_broken = true;
        return;
    };
    player.play();
    video.player = player;
}

fn request(props: Props) Cache.Request {
    return .{ .source = props.attachment.source, .want = .file, .size = props.attachment.size };
}

/// The video before it plays: its thumbnail, or a dark box, with a button
/// over it that plays it, and how far the file came once asked for.
fn poster(video: *Video, ui: *Ui, props: Props, size: [2]f32) !void {
    const attachment = props.attachment;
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
        const picture: Room.Picture = .{ .source = thumbnail.source, .width = thumbnail.width orelse 0, .height = thumbnail.height orelse 0 };
        switch (try pictures.find(ui, props.media, picture, pictures.timeline)) {
            .bytes => |bytes| {
                const behind = ui.open(.{ .position = .absolute, .inset = &.{ .top = .{ .fixed = 0 }, .left = .{ .fixed = 0 } } });
                defer ui.close(behind);
                _ = ui.image(.{ .bytes = bytes }, box, .{ .fit = .cover });
            },
            .loading, .failed => {},
        }
    }
    try playButton(video, ui, props);
    ui.describe(frame, .{ .role = .button, .name = attachment.name });
    if (ui.wasClicked(frame)) video.is_wanted = true;
}

/// A sound before it plays: its name, how long it lasts, and a button that
/// plays it.
fn soundCard(video: *Video, ui: *Ui, props: Props) !void {
    const attachment = props.attachment;
    const row = ui.open(.{ .id = .named("sound"), .direction = .row, .align_cross = .center, .gap = 10, .padding = .symmetric(12, 8), .classes = comptime &.{.named("file-card")} });
    defer ui.close(row);
    try playButton(video, ui, props);
    const words = ui.open(.{ .gap = 1, .width = .{ .fit = .{ .max = 280 } } });
    defer ui.close(words);
    look.text(ui, attachment.name, look.classes.strong, .{ .overflow = .ellipsis, .max_lines = 1, .width = .fill });
    if (attachment.duration_ms) |ms| {
        look.print(ui, "{d}:{d:0>2}", .{ ms / std.time.ms_per_min, (ms / std.time.ms_per_s) % 60 }, look.classes.caption, .{});
    }
}

/// The round button that plays, or what keeps it from playing yet.
fn playButton(video: *Video, ui: *Ui, props: Props) !void {
    if (video.is_broken) return look.text(ui, "This cannot be played.", look.classes.caption, .{});
    if (video.is_wanted) if (props.media) |cache| {
        const lookup = try cache.get(request(props), ui.invalidator());
        switch (lookup.state) {
            .wanted, .fetching => {
                const total = lookup.size orelse 0;
                if (total != 0) {
                    look.print(ui, "{d}%", .{lookup.received * 100 / total}, comptime &.{ .named("type-caption"), .named("play") }, .{});
                } else look.text(ui, "…", comptime &.{ .named("type-caption"), .named("play") }, .{});
                return;
            },
            .failed => {
                const again = look.tool(ui, .named("again"), null, "Try again", .icon_and_name, comptime &.{ .named("droplet"), .named("small") });
                if (ui.wasClicked(again)) try cache.retry(request(props), ui.invalidator());
                return;
            },
            .ready => {},
        }
    };
    const button = ui.open(.{ .id = .named("play"), .clickable = true, .focusable = true, .align_main = .center, .align_cross = .center, .classes = comptime &.{.named("play")} });
    defer ui.close(button);
    ui.icon(icons.play, .{ .size = 18 });
    ui.describe(button, .{ .role = .button, .name = "Play" });
    if (ui.wasClicked(button)) video.is_wanted = true;
}
