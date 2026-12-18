//! The dialog that asks before a picture pasted into the composer goes, as
//! Element's and Fractal's do: the picture, the room it goes to, and Send
//! or Cancel. Send has the focus, so Enter sends, and Escape or a press
//! outside the card cancels. Once the person chose Send, the program
//! writes the picture to a file and sends that (`State.Pasted`).
//!
//! The picture goes to zui under a key of its own paste, as
//! `zui.image.Source.keyed` takes a picture that a program frees, since the
//! state frees the bytes once the dialog is done.

const PasteDialog = @This();

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const State = @import("State.zig");
const TrustPage = @import("TrustPage.zig");
const look = @import("look.zig");

/// Whether Send was given the focus, which happens once, the frame after
/// the dialog shows.
has_focused: bool = false,

pub const Props = struct {
    state: *State,
    pasted: State.Pasted,
    room_name: []const u8,
};

const title = "Send a picture";
const preview_height = 300;
/// The timer that gives Send the focus.
const focus_send: zui.Tape.Id = .named("focus-send");

pub fn render(dialog_view: *PasteDialog, ui: *Ui, props: Props) !void {
    // A body declares one root, and a dialog is two elements of the top
    // layer, so they stand inside an empty root, as in `TrustPage.zig`.
    const root = ui.open(.{});
    defer ui.close(root);
    const dialog = ui.openModal(.{
        .id = .named("card"),
        .width = .{ .fixed = 540 },
        .padding = .all(28),
        .gap = 14,
        .classes = comptime &.{.named("paste-card")},
    }, .{ .name = title });
    defer ui.close(dialog.node);

    {
        const row = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 10 });
        defer ui.close(row);
        const mark = ui.open(.{ .classes = comptime &.{.named("paste-icon")} });
        ui.icon(icons.image, .{ .size = 22 });
        ui.close(mark);
        look.text(ui, title, look.classes.page_title, .{ .width = .fill });
    }
    var buffer: [256]u8 = undefined;
    look.text(ui, std.mem.print(&buffer, "To {s}", .{props.room_name}) catch "To the room", look.classes.secondary, .{ .width = .fill, .wrap = .words });

    const preview = ui.open(.{
        .id = .named("preview"),
        .width = .fill,
        .height = .{ .fixed = preview_height },
        .align_main = .center,
        .align_cross = .center,
        .classes = comptime &.{.named("paste-preview")},
    });
    var key_buffer: [32]u8 = undefined;
    const key: zui.image.Key = .fromName(std.mem.print(&key_buffer, "pasted picture {d}", .{props.pasted.serial}) catch unreachable);
    switch (ui.image(.{ .keyed = .{ .key = key, .bytes = props.pasted.bytes } }, .{ .width = .fill, .height = .fill }, .{ .fit = .contain })) {
        .shown, .loading, .missing => {},
        .failed => look.text(ui, "This picture does not show here, and goes as it is.", look.classes.tertiary, .{}),
    }
    ui.describe(preview, .{ .role = .image, .name = "The pasted picture" });
    ui.close(preview);

    const row = TrustPage.actions(ui);
    const is_cancelled = TrustPage.button(ui, .named("cancel"), "Cancel", .tool, false);
    const send = ui.open(.{ .id = .named("send"), .clickable = true, .focusable = true, .classes = comptime &.{.named("droplet")} });
    ui.write("Send", .{});
    ui.describe(send, .{ .role = .button });
    ui.close(send);
    ui.close(row);

    // The focus moves only in an event pass, so Send takes it the frame
    // after the dialog shows, as a step's field does in `TrustPage.zig`.
    if (ui.mode == .render and !dialog_view.has_focused) {
        dialog_view.has_focused = true;
        ui.runNextFrame(focus_send);
    }
    if (ui.isDue(focus_send)) ui.focus(send);
    if (is_cancelled or dialog.was_cancelled) props.state.dropPaste();
    if (ui.wasClicked(send)) props.state.confirmPaste();
}
