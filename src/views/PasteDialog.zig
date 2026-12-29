//! The dialog that asks before a picture pasted into the composer goes, or
//! files dropped on it: the picture or the names of the files, the room they
//! go to, and Send, which has the focus, or Cancel.
//! The picture goes to zui under a key of its own paste, since the state
//! frees the bytes once the dialog is done.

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

const preview_height = 300;
/// How many files the dialog names. It counts the others.
const most_names = 6;
/// The timer that gives Send the focus.
const focus_send: zui.Tape.Id = .named("focus-send");

pub fn render(dialog_view: *PasteDialog, ui: *Ui, props: Props) !void {
    // A body declares one root, and a dialog is two elements of the top
    // layer, so they stand inside an empty root.
    const root = ui.open(.{});
    defer ui.close(root);
    const files = props.pasted.files();
    var title_buffer: [40]u8 = undefined;
    const title = if (files) |paths| switch (paths.count()) {
        1 => "Send a file",
        else => |n| std.mem.print(&title_buffer, "Send {d} files", .{n}) catch unreachable,
    } else "Send a picture";
    const dialog = ui.openModal(.{
        .id = .named("card"),
        .width = .{ .fixed = 540 },
        .gap = 14,
        .classes = comptime &.{.named("paste-card")},
    }, .{ .name = title });
    defer ui.close(dialog.node);

    {
        const row = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 10 });
        defer ui.close(row);
        const mark = ui.open(.{ .classes = comptime &.{.named("paste-icon")} });
        ui.icon(if (files == null) icons.image else icons.file, .{ .size = 22 });
        ui.close(mark);
        look.text(ui, title, look.classes.page_title, .{ .width = .fill });
    }
    var buffer: [256]u8 = undefined;
    look.text(ui, std.mem.print(&buffer, "To {s}", .{props.room_name}) catch "To the room", look.classes.secondary, .{ .width = .fill, .wrap = .words });

    if (files) |paths| listFiles(ui, paths) else showPicture(ui, props.pasted);

    const row = TrustPage.actions(ui);
    const is_cancelled = TrustPage.button(ui, .named("cancel"), "Cancel", .tool, false);
    const send = ui.open(.{ .id = .named("send"), .clickable = true, .focusable = true, .classes = comptime &.{.named("droplet")} });
    ui.write("Send", .{});
    ui.describe(send, .{ .role = .button });
    ui.close(send);
    ui.close(row);

    // The focus moves only in an event pass, so Send takes it the frame
    // after the dialog shows.
    if (ui.mode == .render and !dialog_view.has_focused) {
        dialog_view.has_focused = true;
        ui.runNextFrame(focus_send);
    }
    if (ui.isDue(focus_send)) ui.focus(send);
    if (is_cancelled or dialog.was_cancelled) props.state.dropPaste();
    if (ui.wasClicked(send)) props.state.confirmPaste();
}

/// The picture, whole within a well.
fn showPicture(ui: *Ui, pasted: State.Pasted) void {
    const preview = ui.open(.{
        .id = .named("preview"),
        .width = .fill,
        .height = .{ .fixed = preview_height },
        .align_main = .center,
        .align_cross = .center,
        .classes = comptime &.{.named("paste-preview")},
    });
    var key_buffer: [32]u8 = undefined;
    const key: zui.image.Key = .fromName(std.mem.print(&key_buffer, "pasted picture {d}", .{pasted.serial}) catch unreachable);
    switch (ui.image(.{ .keyed = .{ .key = key, .bytes = pasted.bytes } }, .{ .width = .fill, .height = .fill }, .{ .fit = .contain })) {
        .shown, .loading, .missing => {},
        .failed => look.text(ui, "This picture does not show here, and goes as it is.", look.classes.tertiary, .{}),
    }
    ui.describe(preview, .{ .role = .image, .name = "The pasted picture" });
    ui.close(preview);
}

/// The names of the files, a line each, and how many more there are.
fn listFiles(ui: *Ui, files: zui.desktop.Paths) void {
    const list = ui.open(.{
        .id = .named("files"),
        .width = .fill,
        .gap = 8,
        .padding = .symmetric(14, 12),
        .classes = comptime &.{.named("paste-preview")},
    });
    defer ui.close(list);
    var each = files.iterator();
    var index: u32 = 0;
    while (each.next()) |path| : (index += 1) {
        if (index == most_names) {
            look.print(ui, "and {d} more", .{files.count() - most_names}, look.classes.secondary, .{});
            break;
        }
        const line = ui.open(.{ .id = .index(index), .direction = .row, .width = .fill, .align_cross = .center, .gap = 10 });
        defer ui.close(line);
        ui.icon(icons.file, .{ .size = 18 });
        look.text(ui, std.Io.Dir.path.basename(path), look.classes.strong, .{ .width = .fill, .wrap = .none, .overflow = .ellipsis_middle });
    }
}
