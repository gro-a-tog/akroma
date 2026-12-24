//! The theater: a video over the whole window in fullscreen, as a modal
//! dialog, so that nothing under it takes the pointer or the keys. It shows
//! the player that the message's view handed to the state and owns nothing.
//! F, Escape, or the window leaving fullscreen close it.

const Theater = @This();

const zui = @import("zui");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const State = @import("State.zig");
const playing = @import("playing.zig");

/// Whether the theater asked the window to go fullscreen, which it does
/// once, as it opens.
has_asked: bool = false,
/// Whether the window went fullscreen since then, so that a window that
/// leaves fullscreen closes the theater.
was_fullscreen: bool = false,

pub const Props = struct {
    model: *Model,
    state: *State,
    watching: State.Watching,
};

pub fn render(theater: *Theater, ui: *Ui, props: Props) !void {
    const state = props.state;
    if (!theater.has_asked) {
        zui.windowing.setFullscreen(ui, true);
        theater.has_asked = true;
    }
    if (zui.windowing.state(ui).fullscreen) {
        theater.was_fullscreen = true;
    } else if (theater.was_fullscreen) {
        return close(ui, state);
    }
    // A body declares one root, and a dialog is two elements of the top
    // layer, its backdrop and itself, so they stand inside an empty root.
    const root = ui.open(.{});
    defer ui.close(root);
    const dialog = ui.openModal(.{
        .id = .named("stage"),
        .width = .{ .percent = 1 },
        .height = .{ .percent = 1 },
        .position = .relative,
        .classes = comptime &.{.named("theater")},
    }, .{ .name = name(props) });
    defer ui.close(dialog.node);
    if (dialog.was_cancelled) return close(ui, state);
    _ = ui.videoPlayer(props.watching.player, .{ .width = .fill, .height = .fill }, .{ .parts = &playing.parts });
    if (ui.actionData(zui.video.controls.Fullscreen)) |pressed| if (pressed.player == props.watching.player) return close(ui, state);
}

/// The video's name, as its message gives it.
fn name(props: Props) []const u8 {
    const watching = props.watching;
    const r = props.model.room(watching.room) orelse return "Video";
    const index = r.findItem(watching.event_id) orelse return "Video";
    return switch (r.items.items[index].content) {
        .video => |attachment| attachment.name,
        else => "Video",
    };
}

/// Takes the window out of fullscreen and closes the theater.
fn close(ui: *Ui, state: *State) void {
    zui.windowing.setFullscreen(ui, false);
    state.closeTheater();
}
