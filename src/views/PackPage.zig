//! The dialog of image packs, from a room's menu or its stickers: the packs
//! of the room and of the user's other rooms, each with a switch that uses
//! it in every room, and the editor of one of them or of a new one. The
//! state holds what the user writes, so that a save goes on, and one that
//! failed waits, while the dialog is closed.

const PackPage = @This();

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const Pack = Model.Pack;
const Room = Model.Room;
const State = @import("State.zig");
const PackEditor = @import("PackEditor.zig");
const TrustPage = @import("TrustPage.zig");
const look = @import("look.zig");
const pictures = @import("pictures.zig");

/// What the dialog showed in the last frame. Its first control takes the
/// focus when that changes, as it does when the dialog opens, since the one
/// that had the focus went.
shown: Shown = .packs,
/// Whether the list has yet to show the pack that was just made. The
/// server's answer may come before the sync that brings the pack.
awaits_new: bool = false,

const Shown = enum { packs, editor, saving };

pub const Props = struct {
    model: *Model,
    state: *State,
    /// The room it opened from.
    room: *Room,
    packs_revision: u64,
    state_revision: u64,
    saving: Saving,
};

/// What the dialog shows of `Model.saving`.
pub const Saving = struct {
    is_pending: bool,
    failure: ?Pack.Failure,
    failed_picture: ?u32,
    done: u32,
    /// How many pictures the server holds, of how many.
    progress: struct { u32, u32 },

    pub fn of(saving: *const Model.PackSave) Saving {
        return .{
            .is_pending = saving.is_pending,
            .failure = saving.failure,
            .failed_picture = saving.failed_picture,
            .done = saving.done,
            .progress = saving.progress(),
        };
    }
};

/// A row of the list of packs.
pub const Row = union(enum) {
    heading: []const u8,
    pack: struct {
        pack: *const Pack,
        /// The name of the room that holds it, for one of another room.
        room_name: ?[]const u8 = null,
    },

    fn height(row: Row) f32 {
        return switch (row) {
            .heading => 30,
            .pack => 56,
        };
    }
};

const wrap: zui.style.Text = .{ .width = .fill, .wrap = .words };
const one_line: zui.style.Text = .{ .width = .fill, .overflow = .ellipsis, .max_lines = 1 };
/// How much of the list of packs shows in whole rows.
const packs_height = 340;
/// How high the list of pictures grows, which cuts a row so that it shows
/// there are more.
const entries_height = entry_height * 5.5;
const entry_height = 48;
/// The timer that gives the first control the focus.
const focus_first: zui.Tape.Id = .named("focus-first");

pub fn render(page: *PackPage, ui: *Ui, props: Props) !void {
    const state = props.state;
    // The editor closes before it is drawn once the server took its pack.
    if (state.pack_editor) |*editor| if (editor.asked) |done| if (!props.saving.is_pending) {
        if (props.saving.done != done) {
            page.awaits_new = editor.is_new;
            state.closePackEditor();
        } else editor.asked = null;
    };
    const shown: Shown = if (state.pack_editor) |editor| if (editor.asked != null) .saving else .editor else .packs;
    if (ui.mode == .render and shown != page.shown) {
        page.shown = shown;
        if (shown != .packs) page.awaits_new = false;
        ui.runNextFrame(focus_first);
    }

    // A body declares one root, and a dialog is two elements of the top
    // layer, so they stand inside an empty root.
    const root = ui.open(.{});
    defer ui.close(root);
    const dialog = ui.openModal(.{
        .id = .named("card"),
        .width = .{ .fixed = 600 },
        .gap = 12,
        .classes = comptime &.{.named("pack-card")},
    }, .{ .name = "Stickers and emoticons" });
    defer ui.close(dialog.node);
    switch (shown) {
        .packs => try page.showPacks(ui, props, dialog.was_cancelled),
        .editor => try showEditor(ui, props, &state.pack_editor.?, dialog.was_cancelled),
        .saving => showSaving(ui, props, &state.pack_editor.?, dialog.was_cancelled),
    }
}

fn showPacks(page: *PackPage, ui: *Ui, props: Props, was_cancelled: bool) !void {
    const model = props.model;
    const state = props.state;
    const r = props.room;
    {
        const head = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 10 });
        defer ui.close(head);
        look.text(ui, "Stickers and emoticons", look.classes.page_title, .{ .width = .fill });
        const close = look.tool(ui, .named("close"), icons.x, "Close", .icon, look.classes.tool_icon);
        if (ui.isDue(focus_first)) ui.focus(close);
        if (ui.wasClicked(close) or was_cancelled) {
            model.clearPackFailure();
            state.closePacks();
        }
    }
    look.text(ui, "Everyone in a room can use its packs. Switch one on to use it in every room.", look.classes.secondary, wrap);

    const rows = try state.listPacks(model, r);
    if (rows.len == 0) {
        const none = ui.open(.{ .id = .named("none"), .width = .fill, .padding = .symmetric(12, 16), .align_cross = .center, .classes = comptime &.{.named("status")} });
        look.text(ui, "Your rooms have no packs yet.", look.classes.secondary, .{});
        ui.close(none);
    } else {
        const list = ui.measuredList(.named("packs"), .{
            .count = rows.len,
            .estimate = 56,
            .box = .{ .width = .fill, .height = .{ .fixed = listHeight(rows) } },
        });
        defer ui.close(list.node);
        ui.describe(list.node, .{ .role = .list, .name = "Packs" });
        for (rows[list.first..list.end], list.first..) |row, i| switch (row) {
            .heading => |words| {
                const head = ui.open(.{ .id = .index(i), .width = .fill, .height = .{ .fixed = row.height() }, .align_main = .center, .classes = look.classes.section });
                ui.write(words, one_line);
                ui.describe(head, .{ .role = .heading });
                ui.close(head);
            },
            .pack => |held| try showPack(ui, props, i, held.pack, held.room_name),
        };
        if (page.awaits_new) if (rowOf(rows, model.saving.save.place)) |at| {
            page.awaits_new = false;
            // A heading comes with the first pack under it.
            ui.scrollToRow(list, if (rows[at - 1] == .heading) at - 1 else at);
        };
    }
    failure(ui, props.saving.failure);

    const can_make = r.allowed.edit_packs.contains(.image_pack);
    if (!can_make) look.print(ui, "Only members who may change the settings of {s} can add a pack to it. A room of your own can hold yours.", .{r.name}, look.classes.caption, wrap);
    const row = TrustPage.actions(ui);
    const make = TrustPage.button(ui, .named("new-pack"), "New pack", .droplet, !can_make);
    ui.close(row);
    if (make) try state.startPack(model, r);
}

/// The row of the pack at `place`, or null for none. The packs of a room
/// stand under a heading, so it is never the first.
fn rowOf(rows: []const Row, place: Pack.Place) ?usize {
    return for (rows, 0..) |row, i| {
        if (row == .pack and row.pack.pack.place.isSame(place)) break i;
    } else null;
}

/// How high the list of `rows` stands: all of them, or up to the middle of
/// the first that does not fit, so that it shows there are more.
fn listHeight(rows: []const Row) f32 {
    var height: f32 = 0;
    for (rows) |row| {
        if (height + row.height() > packs_height) return height + row.height() / 2;
        height += row.height();
    }
    return height;
}

test listHeight {
    const pack: Row = .{ .pack = .{ .pack = undefined } };
    const rows = [_]Row{ .{ .heading = "In this room" }, pack, pack, .{ .heading = "In your other rooms" }, pack, pack, pack, pack };
    try std.testing.expectEqual(340, listHeight(rows[0..7]));
    try std.testing.expectEqual(340 + 28, listHeight(&rows));
}

fn showPack(ui: *Ui, props: Props, index: usize, pack: *const Pack, room_name: ?[]const u8) !void {
    const model = props.model;
    const row = ui.open(.{ .id = .index(index), .direction = .row, .width = .fill, .height = .{ .fixed = 56 }, .align_cross = .center, .gap = 12, .padding = .symmetric(8, 0), .classes = comptime &.{.named("pack-row")} });
    defer ui.close(row);
    ui.describe(row, .{ .role = .list_item, .name = pack.name });
    try thumbnail(ui, props, .{ .source = .{ .url = pack.images[0].source }, .width = 0, .height = 0 }, 40);
    {
        const words = ui.open(.{ .width = .fill, .gap = 1 });
        defer ui.close(words);
        look.text(ui, pack.name, look.classes.strong, one_line);
        const kind = if (pack.has(.sticker) and pack.has(.emoticon)) "picture" else if (pack.has(.sticker)) "sticker" else "emoticon";
        const plural = if (pack.images.len == 1) "" else "s";
        if (room_name) |name| {
            look.print(ui, "{d} {s}{s} · {s}", .{ pack.images.len, kind, plural, name }, look.classes.caption, one_line);
        } else look.print(ui, "{d} {s}{s}", .{ pack.images.len, kind, plural }, look.classes.caption, one_line);
    }
    // The account's own goes everywhere already.
    if (pack.place.room_id.len != 0) {
        const is_on = pack.isIn(model.packs);
        if (toggle(ui, .named("everywhere"), "In every room", .{ .fit = .{} }, is_on)) try model.usePack(pack, !is_on);
    }
    // The place of the tool stays where there is none, so that the
    // switches stand in one column.
    const slot = ui.open(.{ .width = .{ .fixed = 32 } });
    defer ui.close(slot);
    if (!model.canEdit(pack)) return;
    const edit = look.tool(ui, .named("edit"), icons.pencil, "Edit the pack", .icon, look.classes.tool_icon);
    if (ui.wasClicked(edit)) try props.state.editPack(model, pack);
}

/// The first picture of a pack, or one of its pictures, in a well of its
/// own size.
fn thumbnail(ui: *Ui, props: Props, picture: Room.Picture, size: f32) !void {
    const box: zui.style.Box = .{ .width = .{ .fixed = size }, .height = .{ .fixed = size } };
    switch (try pictures.image(ui, props.model.media, picture, pictures.sticker_offer, box, .{ .fit = .contain })) {
        .shown => {},
        .loading, .failed => {
            var well = box;
            well.classes = comptime &.{ .named("sticker-well"), .named("coming") };
            ui.close(ui.open(well));
        },
    }
}

/// A switch with `name` before it, at the end of its `width`. Returns
/// whether it was clicked.
fn toggle(ui: *Ui, id: zui.Tape.Id, name: []const u8, width: zui.style.Sizing, is_on: bool) bool {
    const node = ui.open(.{
        .id = id,
        .direction = .row,
        .width = width,
        .align_main = .space_between,
        .align_cross = .center,
        .gap = 8,
        .clickable = true,
        .focusable = true,
        .key_context = look.button_context,
        .classes = if (is_on) comptime &.{ .named("switch"), .named("on") } else comptime &.{.named("switch")},
    });
    defer ui.close(node);
    const words = ui.open(.{ .classes = comptime &.{.named("switch-name")} });
    ui.write(name, .{});
    ui.close(words);
    const track = ui.open(.{ .width = .{ .fixed = 34 }, .height = .{ .fixed = 20 }, .padding = .all(2), .classes = comptime &.{.named("switch-track")} });
    ui.close(ui.open(.{ .width = .{ .fixed = 16 }, .height = .{ .fixed = 16 }, .classes = comptime &.{.named("switch-knob")} }));
    ui.close(track);
    ui.describe(node, .{ .role = .check_box, .name = name, .checked = if (is_on) .on else .off });
    return ui.wasClicked(node);
}

fn failure(ui: *Ui, why: ?Pack.Failure) void {
    const words = (why orelse return).message();
    const node = ui.open(.{ .id = .named("failure"), .width = .fill, .classes = look.classes.danger });
    defer ui.close(node);
    ui.write(words, wrap);
    ui.describe(node, .{ .role = .alert, .name = words });
}

/// The dialog while the server takes the pack, or deletes it.
fn showSaving(ui: *Ui, props: Props, editor: *const PackEditor, was_cancelled: bool) void {
    look.text(ui, if (editor.is_deleting) "Deleting the pack…" else "Saving the pack…", look.classes.page_title, .{});
    const count, const total = props.saving.progress;
    const status = ui.open(.{ .id = .named("progress"), .width = .fill, .classes = look.classes.secondary });
    if (total != 0) ui.print("{d} of {d} new pictures are on the server.", .{ count, total }, wrap) else ui.write("The homeserver answers in a moment.", wrap);
    ui.describe(status, .{ .role = .status });
    ui.close(status);
    look.text(ui, "You can close this, and it goes on.", look.classes.caption, wrap);
    const row = TrustPage.actions(ui);
    const close = look.tool(ui, .named("close"), null, "Close", .icon_and_name, comptime &.{ .named("tool"), .named("edged") });
    ui.close(row);
    if (ui.isDue(focus_first)) ui.focus(close);
    if (ui.wasClicked(close) or was_cancelled) props.state.closePacks();
}

fn showEditor(ui: *Ui, props: Props, editor: *PackEditor, was_cancelled: bool) !void {
    const model = props.model;
    const state = props.state;
    const can_save = try editor.check();
    const home = model.roomById(editor.place.room_id);
    const room_name = if (home) |r| r.name else "Your pack";
    var is_leaving = was_cancelled;
    {
        const head = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 6 });
        defer ui.close(head);
        const back = look.tool(ui, .named("back"), icons.chevron_left, "Back to the packs", .icon, look.classes.tool_icon);
        if (ui.wasClicked(back)) is_leaving = true;
        look.text(ui, if (editor.is_new) "New pack" else "Edit the pack", look.classes.page_title, .{ .width = .fill });
        if (home != null) look.print(ui, "In {s}", .{room_name}, look.classes.caption, .{ .overflow = .ellipsis, .max_lines = 1 });
    }

    const name = ui.textField(.named("name"), &editor.name.field, .{
        .text = &editor.name.bytes,
        .gpa = editor.gpa,
        .placeholder = "Name of the pack",
        .classes = look.classes.field,
    });
    ui.describe(name.node, .{ .role = .text_input, .name = "Name of the pack" });
    if (ui.isDue(focus_first)) ui.focus(name.node);
    var is_edited = name.changed;

    if (usageSegments(ui, editor.usages)) |usages| {
        editor.usages = usages;
        is_edited = true;
    }
    if (editor.is_new and toggle(ui, .named("everywhere"), "Use it in every room", .fill, editor.is_everywhere)) {
        editor.is_everywhere = !editor.is_everywhere;
        is_edited = true;
    }

    {
        const head = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 8 });
        defer ui.close(head);
        look.text(ui, "Pictures", look.classes.section, .{ .width = .fill });
        const add = look.tool(ui, .named("add"), icons.plus, "Add pictures…", .icon_and_name, comptime &.{ .named("tool"), .named("edged") });
        if (ui.wasClicked(add)) ui.chooseFile(.named("chooser"), .{
            .kind = .open,
            .title = "Add pictures to the pack",
            .accept_label = "Add",
            .is_multiple = true,
            .filters = &.{.{ .name = "Pictures", .patterns = &.{ .{ .mime = "image/png" }, .{ .mime = "image/webp" }, .{ .mime = "image/gif" }, .{ .mime = "image/jpeg" } } }},
        });
    }
    if (ui.fileChosen(.named("chooser"))) |answer| switch (answer) {
        .chosen => |paths| {
            var each = paths.iterator();
            while (each.next()) |path| try state.addPicture(path);
            is_edited = true;
        },
        .cancelled, .failed => {},
    };
    if (editor.entries.items.len == 0) {
        const none = ui.open(.{ .id = .named("none"), .width = .fill, .padding = .symmetric(14, 16), .classes = comptime &.{.named("status")} });
        defer ui.close(none);
        look.text(ui, "Add pictures from this computer. Emoticons look best from 128 pixels, stickers from 512.", look.classes.caption, wrap);
    } else if (try showEntries(ui, props, editor)) is_edited = true;

    // The first fault that keeps the pack from being saved.
    const fault = for (editor.entries.items) |entry| {
        if (entry.fault) |why| break why;
    } else null;
    if (fault) |why| if (!can_save and editor.isChanged()) look.text(ui, why.message(), look.classes.danger, wrap);
    failure(ui, props.saving.failure);
    look.text(ui, if (home != null)
        "Pictures here are not encrypted: your homeserver and everyone in the room can see them."
    else
        "Pictures here are not encrypted: your homeserver can see them.", look.classes.caption, wrap);

    const row = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 8, .padding = .{ .top = 6 } });
    if (!editor.is_new and TrustPage.button(ui, .named("delete"), "Delete the pack…", .destructive, false)) ui.chooseAnswer(.named("delete"), .{
        .level = .destructive,
        .message = "Delete this pack?",
        .detail = "Nobody can use its pictures any more. Messages that were sent with them stay as they are.",
        .choices = &.{ .{ .label = "Keep it" }, .{ .label = "Delete", .is_destructive = true } },
        .default_choice = 0,
    });
    ui.close(ui.open(.{ .width = .fill }));
    if (TrustPage.button(ui, .named("cancel"), "Cancel", .tool, false)) is_leaving = true;
    const save = TrustPage.button(ui, .named("save"), "Save", .droplet, !can_save);
    ui.close(row);

    if (is_edited) {
        model.clearPackFailure();
        state.touch();
    }
    if (ui.answerChosen(.named("delete"))) |answer| switch (answer) {
        .chosen => |index| if (index == 1) return state.deletePack(model),
        .cancelled => {},
    };
    if (ui.answerChosen(.named("discard"))) |answer| switch (answer) {
        .chosen => |index| if (index == 1) return state.leavePackEditor(model),
        .cancelled => {},
    };
    if (save) return state.savePack(model);
    if (!is_leaving) return;
    if (!editor.isChanged()) return state.leavePackEditor(model);
    ui.chooseAnswer(.named("discard"), .{
        .level = .destructive,
        .message = "Discard your changes?",
        .detail = if (editor.is_new) "No pack is made." else "The pack stays as it was.",
        .choices = &.{ .{ .label = "Go on editing" }, .{ .label = "Discard", .is_destructive = true } },
        .default_choice = 0,
    });
}

/// Declares what the pack's images are for, and returns what a click chose.
fn usageSegments(ui: *Ui, usages: Pack.Usages) ?Pack.Usages {
    const choices = [_]struct { zui.Tape.Id, []const u8, Pack.Usages }{
        .{ .named("both"), "Stickers and emoticons", .full },
        .{ .named("stickers"), "Stickers", .initOne(.sticker) },
        .{ .named("emoticons"), "Emoticons", .initOne(.emoticon) },
    };
    const row = ui.open(.{ .id = .named("usage"), .width = .fill, .classes = comptime &.{.named("segments")} });
    defer ui.close(row);
    ui.describe(row, .{ .role = .group, .name = "What the pictures are for" });
    var chosen: ?Pack.Usages = null;
    for (choices) |choice| {
        const id, const label, const each = choice;
        const is_on = usages.eql(each);
        const segment = ui.open(.{
            .id = id,
            .clickable = true,
            .focusable = true,
            .key_context = look.button_context,
            .classes = if (is_on) comptime &.{ .named("segment"), .named("on") } else comptime &.{.named("segment")},
        });
        defer ui.close(segment);
        ui.write(label, .{});
        ui.describe(segment, .{ .role = .radio_button, .name = label, .checked = if (is_on) .on else .off });
        if (ui.wasClicked(segment) and !is_on) chosen = each;
    }
    return chosen;
}

/// Declares the pictures with their fields. Returns whether the user
/// changed one, or took one away.
fn showEntries(ui: *Ui, props: Props, editor: *PackEditor) !bool {
    const entries = editor.entries.items;
    const list = ui.scrollList(.named("entries"), .{
        .count = entries.len,
        .row_height = entry_height,
        .box = .{ .width = .fill, .height = .{ .fixed = @min(entry_height * @as(f32, @floatFromInt(entries.len)), entries_height) } },
    });
    defer ui.close(list.node);
    ui.describe(list.node, .{ .role = .list, .name = "Pictures" });
    var is_edited = false;
    var removed: ?usize = null;
    for (entries[list.first..list.end], list.first..) |entry, i| {
        const row = ui.open(.{ .id = .index(entry.serial), .direction = .row, .width = .fill, .height = .{ .fixed = entry_height }, .align_cross = .center, .gap = 8, .padding = .{ .left = 2, .right = 6 } });
        defer ui.close(row);
        ui.describe(row, .{ .role = .list_item, .name = entry.shortcode.bytes.items });
        const is_refused = props.saving.failed_picture == entry.serial;
        const frame = ui.open(.{ .id = .named("frame"), .classes = if (is_refused) comptime &.{ .named("pack-picture"), .named("refused") } else comptime &.{.named("pack-picture")} });
        try thumbnail(ui, props, entry.picture, 40);
        ui.close(frame);
        const shortcode_slot = ui.open(.{ .width = .{ .fixed = 190 }, .classes = comptime &.{.named("pack-shortcode")} });
        const shortcode = ui.textField(.named("shortcode"), &entry.shortcode.field, .{
            .text = &entry.shortcode.bytes,
            .gpa = editor.gpa,
            .placeholder = "Name",
            .classes = look.classes.field,
            .invalid = entry.fault != null,
        });
        ui.close(shortcode_slot);
        ui.describe(shortcode.node, .{ .role = .text_input, .name = "Name" });
        const body = ui.textField(.named("body"), &entry.body.field, .{
            .text = &entry.body.bytes,
            .gpa = editor.gpa,
            .placeholder = "What it shows, in words",
            .classes = look.classes.field,
        });
        ui.describe(body.node, .{ .role = .text_input, .name = "Description" });
        if (shortcode.changed or body.changed) is_edited = true;
        const remove = look.tool(ui, .named("remove"), icons.trash_2, "Take the picture out", .icon, look.classes.tool_icon);
        if (ui.wasClicked(remove)) removed = i;
    }
    if (removed) |i| try editor.remove(i);
    return is_edited or removed != null;
}
