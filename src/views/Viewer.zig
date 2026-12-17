//! The viewer: the picture of a message whole, over the whole window on a
//! dark backdrop, as large as the window lets it be with its proportions,
//! with its name and a button that closes it. Escape, a click on the dark
//! edge around it or the button closes it.
//!
//! The timeline shows a thumbnail, and the viewer asks the media cache for
//! the file itself, so that it shows every pixel the sender sent. Until it
//! came the thumbnail stands in, as large.
//!
//! It is an anchored element, which draws in zui's top layer over every
//! view and takes the pointer first, as the backdrop of zui's own modal
//! dialog does (src/dialog.zig of zui). The view's root fills the slot the
//! shell gives it, as large as the window, and the layer, as large as that,
//! stands below an empty box at the root's top-left corner, which puts it
//! over the window. A layer of `position: fixed` with a z-index
//! drew under the panes mounted after it, or nowhere when mounted after
//! them (.audit/probes/client-media/zui-gaps.md).

const Viewer = @This();

const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const Room = Model.Room;
const State = @import("State.zig");
const look = @import("look.zig");
const pictures = @import("pictures.zig");

/// Whether the viewer took the focus, which it does once, so that Escape
/// reaches it.
is_focused: bool = false,

pub const Props = struct {
    model: *Model,
    state: *State,
    viewing: State.Viewing,
    /// The revision of the room, so that the viewer follows a message
    /// that a sync changed or took away.
    revision: u64,
};

pub fn render(viewer: *Viewer, ui: *Ui, props: Props) !void {
    const state = props.state;
    const root = ui.open(.{ .width = .fill, .height = .fill });
    defer ui.close(root);
    const corner = ui.open(.{});
    ui.close(corner);
    const backdrop = ui.open(.{
        .id = .named("backdrop"),
        .position = .{ .anchored = .{ .to = corner } },
        .width = .{ .percent = 1 },
        .height = .{ .percent = 1 },
        .padding = .all(24),
        .gap = 12,
        .align_cross = .center,
        .clickable = true,
        .focusable = true,
        .key_context = .named("viewer"),
        .classes = comptime &.{.named("viewer")},
    });
    defer ui.close(backdrop);
    if (ui.takeAction(backdrop) == zui.input.actions.dismiss or ui.wasClicked(backdrop)) return state.closeViewer();
    if (ui.isDue(.named("focus"))) {
        ui.focus(backdrop);
        viewer.is_focused = true;
    } else if (!viewer.is_focused) ui.runNextFrame(.named("focus"));

    const r = props.model.room(props.viewing.room) orelse return state.closeViewer();
    const index = r.findItem(props.viewing.event_id) orelse return state.closeViewer();
    const image = switch (r.items.items[index].content) {
        .image => |image| image,
        else => return state.closeViewer(),
    };
    const name = if (image.file) |file| file.name else image.caption orelse "Picture";
    {
        const bar = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 8 });
        defer ui.close(bar);
        look.text(ui, name, comptime &.{ .named("type-strong"), .named("viewer-name") }, .{ .width = .fill, .overflow = .ellipsis, .max_lines = 1 });
        const close = look.tool(ui, .named("close"), icons.x, "Close (Escape)", .icon, comptime &.{ .named("tool"), .named("icon"), .named("viewer-close") });
        if (ui.wasClicked(close)) return state.closeViewer();
    }

    const stage = ui.open(.{ .id = .named("stage"), .width = .fill, .height = .fill, .align_main = .center, .align_cross = .center });
    defer ui.close(stage);
    const cache = props.model.media;
    const whole: ?Room.Picture = if (image.file) |file| .{ .source = file.source, .width = file.width orelse 0, .height = file.height orelse 0 } else null;
    const found: pictures.Found = if (whole) |picture| switch (try pictures.find(ui, cache, picture, .whole)) {
        .bytes => |bytes| .{ .bytes = bytes },
        // The thumbnail stands in while the file comes.
        .loading => try pictures.find(ui, cache, image.picture, pictures.timeline),
        .failed => .failed,
    } else try pictures.find(ui, cache, image.picture, pictures.timeline);
    switch (found) {
        .bytes => |bytes| {
            const shown = ui.image(.{ .bytes = bytes }, .{ .width = .fill, .height = .fill }, .{ .fit = .contain });
            if (shown == .failed) look.text(ui, "The picture cannot be shown.", comptime &.{ .named("type-secondary"), .named("viewer-note") }, .{});
        },
        .loading => look.text(ui, "Loading the picture…", comptime &.{ .named("type-secondary"), .named("viewer-note") }, .{}),
        .failed => look.text(ui, "The picture cannot be shown.", comptime &.{ .named("type-secondary"), .named("viewer-note") }, .{}),
    }
    ui.describe(backdrop, .{ .role = .dialog, .name = name });
}
