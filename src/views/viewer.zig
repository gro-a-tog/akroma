//! The viewer: the picture of a message whole, over the whole window on a
//! dark backdrop, as large as the window lets it be with its proportions,
//! with its name and a button that closes it. Escape, a click on the dark
//! edge around it or the button closes it.
//!
//! The timeline shows a thumbnail, and the viewer asks the media cache for
//! the file itself, so that it shows every pixel the sender sent. Until it
//! came the thumbnail stands in, as large.
//!
//! It is a modal dialog as large as the window (`Ui.openModal`), so that
//! nothing under it takes the pointer or the keys while it shows, and the
//! focus goes back to the picture that opened it when it closes.

const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const Room = Model.Room;
const State = @import("State.zig");
const look = @import("look.zig");
const pictures = @import("pictures.zig");

pub const Props = struct {
    model: *Model,
    state: *State,
    viewing: State.Viewing,
    /// The revision of the room, so that the viewer follows a message
    /// that a sync changed or took away.
    revision: u64,
};

pub fn render(_: *@This(), ui: *Ui, props: Props) !void {
    const state = props.state;
    const r = props.model.room(props.viewing.room) orelse return state.closeViewer();
    const index = r.findItem(props.viewing.event_id) orelse return state.closeViewer();
    const image = switch (r.items.items[index].content) {
        .image => |image| image,
        else => return state.closeViewer(),
    };
    const name = if (image.file) |file| file.name else image.caption orelse "Picture";
    // A body declares one root, and a dialog is two elements of the top
    // layer, its backdrop and itself, so they stand inside an empty root.
    // It fills the slot, which covers the window, so that the backdrop
    // does too (.audit/probes/app-frontend/zui-gaps.md, entry 17), until
    // zui's lane modal-backdrop lands.
    const root = ui.open(.{ .width = .fill, .height = .fill });
    defer ui.close(root);
    const dialog = ui.openModal(.{
        .id = .named("backdrop"),
        .width = .{ .percent = 1 },
        .height = .{ .percent = 1 },
        .padding = .all(24),
        .gap = 12,
        .align_cross = .center,
        .clickable = true,
        .classes = comptime &.{.named("viewer")},
    }, .{ .name = name });
    const backdrop = dialog.node;
    defer ui.close(backdrop);
    if (dialog.was_cancelled or ui.wasClicked(backdrop)) return state.closeViewer();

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
        .source => |source| .{ .source = source },
        // The thumbnail stands in while the file comes.
        .loading => try pictures.find(ui, cache, image.picture, pictures.timeline),
        .failed => .failed,
    } else try pictures.find(ui, cache, image.picture, pictures.timeline);
    switch (found) {
        .source => |source| {
            const shown = ui.image(source, .{ .width = .fill, .height = .fill }, .{ .fit = .contain });
            if (shown == .failed) look.text(ui, "The picture cannot be shown.", comptime &.{ .named("type-secondary"), .named("viewer-note") }, .{});
        },
        .loading => look.text(ui, "Loading the picture…", comptime &.{ .named("type-secondary"), .named("viewer-note") }, .{}),
        .failed => look.text(ui, "The picture cannot be shown.", comptime &.{ .named("type-secondary"), .named("viewer-note") }, .{}),
    }
}
