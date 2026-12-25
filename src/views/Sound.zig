//! A sound, `m.audio`, in the timeline: a play button beside its name and
//! size, then zui's controls of its player. zui steps a player with no
//! picture wherever its element is, so the view declares one of no size.
//! The view destroys its player in `deinit`, then lets the cache free the
//! bytes.

const Sound = @This();

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Player = zui.video.Player;
const media = @import("../media.zig");
const Cache = media.Cache;
const look = @import("look.zig");
const playing = @import("playing.zig");

player: ?*Player = null,
/// Whether the user asked it to play, which fetches the file.
is_wanted: bool = false,
/// The file, which the cache keeps from the user's ask until the view goes.
held: ?playing.Held = null,
/// Whether the file came but did not open.
is_broken: bool = false,
/// Whether the controls take the keyboard's focus as they come, from the
/// play button.
takes_focus: bool = false,

pub const Props = struct {
    attachment: media.Attachment,
    media: ?*Cache,
};

/// The width of the name and of the controls under it, the same before
/// and after the sound plays, so that the card keeps its size.
const width = 300;

pub fn render(sound: *Sound, ui: *Ui, props: Props) !void {
    const attachment = props.attachment;
    if (sound.is_wanted and sound.held == null) if (props.media) |cache| {
        sound.held = try playing.hold(ui, cache, attachment);
    };
    if (sound.player == null and sound.is_wanted and !sound.is_broken) if (props.media) |cache| switch (try playing.open(ui, cache, attachment)) {
        .waiting => {},
        .broken => sound.is_broken = true,
        .player => |player| sound.player = player,
    };
    const card = ui.open(.{ .id = .named("file-card"), .direction = .row, .align_cross = .center, .gap = 10, .max_width = .{ .percent = 1 }, .padding = .symmetric(12, 8), .classes = comptime &.{.named("file-card")} });
    defer ui.close(card);
    const button = if (sound.player) |player| none: {
        if (player.hasPicture()) {
            ui.video(player, .{ .width = .{ .fixed = 44 }, .height = .{ .fixed = 44 }, .radius = .all(8) }, .{ .fit = .cover });
        } else ui.video(player, .{}, .{});
        break :none null;
    } else sound.playButton(ui);
    const words = ui.open(.{ .gap = 4, .width = .{ .fixed = width }, .min_width = .zero, .flex = .{ .shrink = 1 } });
    defer ui.close(words);
    look.text(ui, attachment.name, look.classes.strong, .{ .wrap = .none, .overflow = .ellipsis_middle });
    if (sound.player) |player| {
        // An id apart from the line that stood here, whose place would else
        // name both, and that line takes no focus.
        const controls = ui.videoControls(player, .{ .id = .named("controls"), .width = .fill }, .{ .parts = &playing.sound_parts });
        playing.takeFocus(ui, controls, &sound.takes_focus);
    } else try sound.describeState(ui, props, button.?);
}

pub fn deinit(sound: *Sound, _: std.Io) void {
    // The bytes the player read may go once `destroy` returned.
    if (sound.player) |player| player.destroy();
    if (sound.held) |held| held.release();
    sound.* = undefined;
}

fn playButton(sound: *Sound, ui: *Ui) Ui.Node {
    const button = ui.open(.{ .id = .named("play"), .clickable = true, .focusable = true, .key_context = look.button_context, .align_main = .center, .align_cross = .center, .classes = comptime &.{.named("play")} });
    defer ui.close(button);
    ui.icon(icons.play, .{ .size = 18 });
    ui.describe(button, .{ .role = .button, .name = "Play" });
    if (ui.wasClicked(button)) sound.is_wanted = true;
    playing.followFocus(ui, button, &sound.takes_focus);
    return button;
}

/// The line under the name before the sound plays: its size, how far the
/// file came, or that it does not play. `button` plays it.
fn describeState(sound: *const Sound, ui: *Ui, props: Props, button: Ui.Node) !void {
    const caption = look.classes.caption;
    if (sound.is_broken) return look.text(ui, "This cannot be played.", caption, .{});
    if (sound.is_wanted) if (props.media) |cache| {
        switch (try playing.progress(ui, cache, props.attachment, .{ .text = look.classes.caption_numeric, .again = look.classes.tool })) {
            .ready => {},
            .waiting => return,
            // The button that was clicked goes, and the focus with it.
            .retried => return ui.focus(button),
        }
    };
    if (props.attachment.size) |bytes| {
        look.print(ui, "{B:.1}", .{bytes}, caption, .{});
    } else look.text(ui, "A sound", caption, .{});
}

const testing = std.testing;

test "a sound asks the cache for its bytes to play, offers to try again when they do not come, and lets go of them as it goes" {
    const gpa = testing.allocator;
    var cache: Cache = .init(gpa, testing.io, .{});
    defer cache.deinit();
    {
        // The cache wakes the view through the window's queue, which the
        // test stands in for by invalidating the window itself.
        var wake: zui.input.Wake = .init(ignore);
        var harness: zui.testing.Harness = .init(gpa, testing.io, .{});
        defer harness.deinit();
        const attachment: media.Attachment = .{ .source = .{ .url = "mxc://example.org/talk" }, .name = "talk.opus", .size = 2048 };
        const w = try harness.openWindow(Sound, .{ .attachment = attachment, .media = &cache }, .{ .wake = &wake });
        try w.expectText("talk.opus");
        try w.expectText("2.0kB");

        try w.click(.{ .id = .named("play") });
        // Until the fetcher says how much came, a mark that it comes.
        try w.expectText("…");
        const entry = (try cache.next()).?;
        try testing.expectEqual(Cache.Want.play, std.meta.activeTag(entry.request.want));
        try testing.expectEqualStrings("mxc://example.org/talk", entry.request.source.url);
        try testing.expectEqual(1, entry.holds);
        cache.finish(entry, .failed);
        w.window.invalidate();
        try w.settle();
        try w.click(.{ .id = .named("again") });
        try testing.expectEqual(entry, (try cache.next()).?);
        cache.finish(entry, .failed);
        try testing.expectEqual(1, cache.entries.count());
    }
    // The view went with its window, and the cache forgot the file.
    try testing.expectEqual(0, cache.entries.count());
}

fn ignore(_: *zui.input.Wake, _: std.Io) void {}
