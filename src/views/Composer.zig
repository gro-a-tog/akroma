//! The composer: a text area where Enter sends and Shift+Enter breaks the
//! line, the send button, and a banner while the draft replies or edits.
//! A colon and the first letters of a custom emoticon open the list of those
//! that match, over the text area, and the emoticon tool opens all of them.
//! The sticker tool opens the stickers, each of which goes at once.
//! It tells the room when the account types. Ctrl+V pastes text, a picture
//! or files, by `zui.desktop.paste_order`, and Ctrl+Shift+V pastes the
//! clipboard's text alone where it has text. A drop on it brings text, a link
//! or files.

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
const pictures = @import("pictures.zig");

/// Whether the room was last told the account types.
is_typing: bool = false,

pub const Props = struct {
    model: *Model,
    state: *State,
    room: *Room,
    name: []const u8,
    /// `Model.packs_revision`, whose packs give the emoticons and stickers.
    packs_revision: u64,
    reply_to: ?[]const u8,
    editing: ?[]const u8,
    /// `targetRevision` of the message that the draft replies to or edits.
    target_revision: ?u64,
};

/// The revision of the message `event_id`, or null while it is not loaded.
pub fn targetRevision(r: *const Room, event_id: ?[]const u8) ?u64 {
    const index = r.findItem(event_id orelse return null) orelse return null;
    return r.items.items[index].revision;
}

/// The id of the field that writes to the room with `key`. Each room has its
/// own, so that the focus asked for by id waits for the field of that room.
pub fn fieldId(key: Room.Key) zui.Tape.Id {
    return @fromBackingInt(std.hash.Wyhash.hash(@backingInt(key), "draft") | 1);
}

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
    if (ui.takeAction(box) == keys.actions.cancel_draft) try state.cancelDraft(r);

    if (props.editing != null or props.reply_to != null) try banner(ui, props);

    const caret = state.draft.text.field;
    const emoticons = &state.draft.emoticons;
    try emoticons.update(props.model, r, &state.draft.text);
    const picked = try takeKeys(ui, state);

    const row = ui.open(.{
        .id = .named("entry"),
        .direction = .row,
        .width = .fill,
        .gap = 8,
        .align_cross = .end,
        .key_context = if (emoticons.isOpen()) .named("emoticons") else .none,
        .classes = if (ui.isDragOver(box, []const u8) or ui.isDragOver(box, zui.Pointer.Files)) comptime &.{.named("drop")} else &.{},
    });
    defer ui.close(row);
    try attach(ui, props);
    var buffer: [128]u8 = undefined;
    const direction = look.directionOf(state.draft.text.bytes.items) orelse .left_to_right;
    const result = ui.textArea(fieldId(r.key), &state.draft.text.field, .{
        .text = &state.draft.text.bytes,
        .gpa = state.gpa,
        .placeholder = std.mem.print(&buffer, "Message {s}", .{props.name}) catch "Message",
        .classes = &.{ .named("field"), look.directionClass(direction) },
        .name = "Message",
        .rows = .{ .least = 1, .most = 6 },
        .pastes = pastes,
    });
    if (result.changed) emoticons.selected = 0;
    // A picture asks before it goes; files go as the chooser's do.
    if (result.picture) |picture| try state.holdPaste(r.key, picture);
    if (result.files) |paths| {
        var each = paths.iterator();
        while (each.next()) |path| try props.model.sendFile(r, path);
    }
    const is_dropped = try takeDrop(ui, state, r, box, result.node);

    if (props.model.hasImages(r, .emoticon)) {
        const tool = look.tool(ui, .named("emoticons-tool"), icons.smile, "Custom emoticons", .icon, if (emoticons.asked_at != null) look.classes.tool_icon_on else look.classes.tool_icon);
        if (ui.wasClicked(tool)) {
            emoticons.ask(&state.draft.text);
            ui.focus(result.node);
        }
    }
    const is_clicked = try emoticonList(ui, props, result.node, picked == .moved or result.changed);

    if (props.editing == null) try state.stickers.render(ui, props.model, state, r) else state.stickers.close();

    const send = ui.open(.{ .id = .named("send"), .clickable = true, .focusable = true, .classes = comptime &.{ .named("droplet"), .named("send") } });
    ui.icon(if (props.editing != null) icons.check else icons.send, .{ .size = 16 });
    ui.write(if (props.editing != null) "Save" else "Send", .{});
    ui.describe(send, .{ .role = .button });
    ui.close(send);

    if (result.submitted or ui.wasClicked(send)) {
        try state.sendDraft(props.model, r);
        ui.focus(result.node);
    }
    const is_typing = std.mem.trim(u8, state.draft.text.bytes.items, " \n").len != 0 and props.editing == null;
    const is_changed = result.changed or is_dropped or is_clicked or picked == .inserted;
    if (is_changed or !std.meta.eql(caret, state.draft.text.field)) try state.touchDraft();
    // A draft that waited in its room is no typing until it changes.
    const is_news = if (is_typing) is_changed else composer.is_typing;
    if (is_news) {
        composer.is_typing = is_typing;
        try props.model.setTyping(r, is_typing);
    }
}

/// What a key did in the list of emoticons.
const Key = enum { none, moved, inserted, closed };

/// Takes the keys of the list while it shows.
fn takeKeys(ui: *Ui, state: *State) !Key {
    const emoticons = &state.draft.emoticons;
    if (!emoticons.isOpen()) return .none;
    if (ui.wasAction(keys.actions.next_emoticon)) {
        emoticons.move(.next);
        return .moved;
    }
    if (ui.wasAction(keys.actions.previous_emoticon)) {
        emoticons.move(.previous);
        return .moved;
    }
    if (ui.wasAction(keys.actions.pick_emoticon)) {
        try emoticons.pick(&state.draft.text, emoticons.selected);
        return .inserted;
    }
    if (ui.wasAction(keys.actions.close_emoticons)) {
        emoticons.close();
        return .closed;
    }
    return .none;
}

const emoticon_row_height = 36;
/// How many rows of the list show at once.
const emoticon_rows = 7;

/// The list of the emoticons on offer, over the text area `anchor`, which
/// keeps the focus. Scrolls to the one selected when `is_moved`. Returns
/// whether a click put one in the draft.
fn emoticonList(ui: *Ui, props: Props, anchor: zui.Tape.Node, is_moved: bool) !bool {
    const emoticons = &props.state.draft.emoticons;
    if (!emoticons.isOpen()) return false;
    const offers = emoticons.offers.items;
    const popover = ui.open(.{
        .id = .named("emoticons"),
        .position = .{ .anchored = .{ .to = anchor, .side = .top, .alignment = .start, .gap = 6 } },
        .dismiss = .outside_press,
        .width = .{ .fixed = 340 },
        .padding = .all(5),
        .classes = comptime &.{.named("frost")},
    });
    defer ui.close(popover);
    ui.describe(popover, .{ .role = .list, .name = "Custom emoticons" });

    const shown: f32 = @floatFromInt(@min(offers.len, emoticon_rows));
    const rows = ui.scrollList(.named("rows"), .{
        .count = offers.len,
        .row_height = emoticon_row_height,
        .box = .{ .width = .fill, .height = .{ .fixed = shown * emoticon_row_height } },
    });
    var clicked: ?usize = null;
    for (offers[rows.first..rows.end], rows.first..) |offer, i| {
        const row = ui.open(.{
            .id = .index(i),
            .direction = .row,
            .width = .fill,
            .height = .{ .fixed = emoticon_row_height },
            .align_cross = .center,
            .clickable = true,
            .classes = if (i == emoticons.selected) comptime &.{ .named("menu-item"), .named("offer"), .named("selected") } else comptime &.{ .named("menu-item"), .named("offer") },
        });
        defer ui.close(row);
        ui.describe(row, .{ .role = .list_item, .name = offer.image.shortcode });
        if (ui.wasClicked(row)) clicked = i;
        const picture = ui.open(.{ .width = .{ .fixed = 24 }, .height = .{ .fixed = 24 } });
        _ = try pictures.image(
            ui,
            props.model.media,
            .{ .source = .{ .url = offer.image.source }, .width = 0, .height = 0 },
            pictures.emoticon,
            .{ .width = .{ .fixed = 24 }, .height = .{ .fixed = 24 } },
            .{ .fit = .contain },
        );
        ui.close(picture);
        ui.print(":{s}:", .{offer.image.shortcode}, .{ .width = .fill, .overflow = .ellipsis, .max_lines = 1 });
        // The pack's name gives way to the shortcode.
        const pack = ui.open(.{ .max_width = .{ .fixed = 110 }, .classes = look.classes.caption });
        ui.write(offer.pack.name, .{ .overflow = .ellipsis, .max_lines = 1 });
        ui.close(pack);
    }
    ui.close(rows.node);
    if (is_moved) ui.scrollToRow(rows, emoticons.selected);

    if (props.room.encryption != null) {
        const note = ui.open(.{ .width = .fill, .padding = .{ .left = 10, .right = 10, .top = 7, .bottom = 5 }, .classes = look.classes.caption });
        ui.write("Emoticons are not encrypted: your homeserver can see which ones you use.", .{ .width = .fill, .wrap = .words });
        ui.close(note);
    }

    const index = clicked orelse {
        if (ui.wasDismissed(popover)) emoticons.close();
        return false;
    };
    try emoticons.pick(&props.state.draft.text, index);
    ui.focus(anchor);
    return true;
}

/// What a paste into the draft may bring: text, a picture, as a screenshot
/// or a browser's copied picture is, or files, as a file manager copies
/// them.
const pastes: zui.desktop.Contents = .initMany(&.{ .text, .png, .jpeg, .webp, .gif, .files });

/// Takes what is dropped on `box`. Text, as a link is, goes into the draft at
/// the caret of `field`, and files ask before they go. Returns whether the
/// draft changed.
fn takeDrop(ui: *Ui, state: *State, r: *const Room, box: zui.Tape.Node, field: zui.Tape.Node) !bool {
    ui.acceptDrops(box);
    if (ui.dropped(box, zui.Pointer.Files)) |files| if (files.count() != 0) try state.holdFiles(r.key, files);
    const text = ui.dropped(box, []const u8) orelse return false;
    try state.draft.text.field.insert(state.gpa, &state.draft.text.bytes, text);
    ui.focus(field);
    return true;
}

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
fn banner(ui: *Ui, props: Props) !void {
    const state = props.state;
    const r = props.room;
    const node = ui.open(.{ .id = .named("banner"), .direction = .row, .width = .fill, .align_cross = .center, .gap = 8, .padding = .symmetric(10, 6), .classes = comptime &.{.named("banner")} });
    defer ui.close(node);
    const words = ui.open(.{ .width = .fill, .gap = 1 });
    const index = r.findItem(props.editing orelse props.reply_to.?);
    if (props.editing) |event_id| {
        const is_deleted = State.isDeleted(r, event_id);
        look.text(ui, if (index == null)
            "Editing a message not loaded"
        else if (is_deleted)
            "The message you were editing was deleted"
        else
            "Editing your message", comptime &.{ .named("type-caption"), .named("type-accent") }, .{});
        if (is_deleted) look.text(ui, "Stop editing to send this as a new message.", look.classes.secondary, .{});
    } else if (index) |i| {
        look.text(ui, "Replying to", comptime &.{ .named("type-caption"), .named("type-accent") }, .{});
        const quoted = r.items.items[i];
        look.text(ui, r.displayName(quoted.sender), look.classes.strong, .{ .overflow = .ellipsis, .max_lines = 1 });
        var buffer: [512]u8 = undefined;
        look.quoted(ui, quoted.body() orelse quoted.summary(&buffer), 1);
    } else look.text(ui, "Replying to a message not loaded", comptime &.{ .named("type-caption"), .named("type-accent") }, .{});
    ui.close(words);
    const cancel = look.tool(ui, .named("cancel"), icons.x, "Stop (Escape)", .icon, look.classes.tool_icon);
    if (ui.wasClicked(cancel)) try state.cancelDraft(r);
}
