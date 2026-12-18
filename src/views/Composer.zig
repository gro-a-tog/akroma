//! The composer: a text area of several lines where Enter sends and Shift
//! with Enter breaks the line, as the window's keymap says with zui's
//! `field.enter_sends`, the button that sends, and above them a banner
//! while the draft replies to a message or edits one. Escape drops the
//! reply or the edit.
//!
//! It tells the room when the account starts or stops typing, and again on
//! each change of the draft while it types, so that the source can renew
//! the notice for as long as the typing goes on.
//!
//! The paperclip sends files: the desktop's file chooser picks them, and
//! each goes as a message of its kind, a picture, a video, a sound or a
//! file.
//!
//! Ctrl+V pastes text, a picture or files, the best that the clipboard
//! offers in the order of `zui.desktop.paste_order`. Files go as the
//! chooser's do. A picture waits in the state for the dialog that asks
//! whether to send it (`PasteDialog.zig`). Ctrl+Shift+V pastes only text.

const Composer = @This();

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const Room = Model.Room;
const State = @import("State.zig");
const keys = @import("keys.zig");
const look = @import("look.zig");

/// Whether the room was last told the account types.
is_typing: bool = false,

pub const Props = struct {
    model: *Model,
    state: *State,
    room: *Room,
    name: []const u8,
    reply_to: ?[]const u8,
    editing: ?[]const u8,
    wants_focus: bool,
};

pub fn render(composer: *Composer, ui: *Ui, props: Props) !void {
    const state = props.state;
    const r = props.room;
    const box = ui.open(.{
        .id = .named("box"),
        .width = .fill,
        .gap = 6,
        .padding = .{ .left = 14, .right = 14, .top = 6, .bottom = 12 },
        .key_context = .named("composer"),
        .classes = comptime &.{.named("composer")},
    });
    defer ui.close(box);
    const action = ui.takeAction(box);
    if (action == keys.actions.cancel_draft) state.cancelDraft();
    // The field has the focus, so the text the paste brings goes in as
    // any paste does.
    if (action == keys.actions.paste_text) ui.requestPasteOf(.clipboard, .initOne(.text));

    if (props.editing != null) {
        banner(ui, state, "Editing your message", null, r);
    } else if (props.reply_to) |event_id| {
        banner(ui, state, "Replying to", event_id, r);
    }

    const row = ui.open(.{ .id = .named("entry"), .direction = .row, .width = .fill, .gap = 8, .align_cross = .end });
    defer ui.close(row);
    try attach(ui, props);
    var buffer: [128]u8 = undefined;
    const result = ui.textArea(.named("draft"), &state.draft.field, .{
        .text = &state.draft.bytes,
        .gpa = state.gpa,
        .placeholder = std.mem.print(&buffer, "Message {s}", .{props.name}) catch "Message",
        .classes = look.classes.field,
        .name = "Message",
        .rows = .{ .least = 1, .most = 6 },
        .pastes = pastes,
    });
    // A picture asks before it goes; files go as the chooser's do.
    if (result.picture) |picture| try state.holdPaste(r.key, picture);
    if (result.files) |paths| {
        var each = paths.iterator();
        while (each.next()) |path| try props.model.sendFile(r, path);
    }
    if (props.wants_focus) ui.runNextFrame(.named("focus"));
    if (ui.isDue(.named("focus"))) {
        ui.focus(result.node);
        state.focus = .none;
    }

    const send = ui.open(.{ .id = .named("send"), .clickable = true, .focusable = true, .classes = comptime &.{ .named("droplet"), .named("send") } });
    ui.icon(if (props.editing != null) icons.check else icons.send, .{ .size = 16 });
    ui.write(if (props.editing != null) "Save" else "Send", .{});
    ui.describe(send, .{ .role = .button });
    ui.close(send);

    if (result.submitted or ui.wasClicked(send)) {
        try state.sendDraft(props.model, r);
        ui.focus(result.node);
    }
    const is_typing = std.mem.trim(u8, state.draft.bytes.items, " \n").len != 0 and props.editing == null;
    if (is_typing != composer.is_typing or (is_typing and result.changed)) {
        composer.is_typing = is_typing;
        try props.model.setTyping(r, is_typing);
    }
}

/// What a paste into the draft may bring: text, a picture, as a screenshot
/// or a browser's copied picture is, or files, as a file manager copies
/// them.
const pastes: zui.desktop.Contents = .initMany(&.{ .text, .png, .jpeg, .webp, .gif, .files });

/// The button that sends files, and the files the chooser gave.
fn attach(ui: *Ui, props: Props) !void {
    const button = look.tool(ui, .named("attach"), icons.paperclip, "Send files", .icon, comptime &.{ .named("tool"), .named("icon"), .named("attach") });
    if (ui.wasClicked(button)) ui.chooseFile(.named("chooser"), .{
        .kind = .open,
        .title = "Send files",
        .accept_label = "Send",
        .is_multiple = true,
    });
    if (ui.fileChosen(.named("chooser"))) |answer| switch (answer) {
        .chosen => |paths| {
            var each = paths.iterator();
            while (each.next()) |path| try props.model.sendFile(props.room, path);
        },
        .cancelled, .failed => {},
    };
}

/// What the draft does to another message, with a button that drops it.
fn banner(ui: *Ui, state: *State, what: []const u8, event_id: ?[]const u8, r: *const Room) void {
    const node = ui.open(.{ .id = .named("banner"), .direction = .row, .width = .fill, .align_cross = .center, .gap = 8, .padding = .symmetric(10, 6), .classes = comptime &.{.named("banner")} });
    defer ui.close(node);
    const words = ui.open(.{ .width = .fill, .gap = 1 });
    look.text(ui, what, comptime &.{ .named("type-caption"), .named("type-accent") }, .{});
    if (event_id) |id| if (r.findItem(id)) |index| {
        const quoted = r.items.items[index];
        look.text(ui, r.displayName(quoted.sender), look.classes.strong, .{ .overflow = .ellipsis, .max_lines = 1 });
        look.text(ui, quoted.body() orelse "", look.classes.secondary, .{ .overflow = .ellipsis, .max_lines = 1, .width = .fill });
    };
    ui.close(words);
    const cancel = look.tool(ui, .named("cancel"), icons.x, "Stop (Escape)", .icon, look.classes.tool_icon);
    if (ui.wasClicked(cancel)) state.cancelDraft();
}
