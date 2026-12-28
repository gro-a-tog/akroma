//! The sticker picker: the stickers that a message to the room may be, pack
//! by pack, under a field that finds them by name. A click on one sends it,
//! and so does Enter on the one that the arrow keys chose. The state holds
//! it, and the composer declares it.

const StickerPicker = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const Pack = Model.Pack;
const Room = Model.Room;
const Cache = @import("../media.zig").Cache;
const State = @import("State.zig");
const keys = @import("keys.zig");
const look = @import("look.zig");
const pictures = @import("pictures.zig");

gpa: Allocator,
is_open: bool = false,
/// The name the user looks for.
query: State.Text = .{},
/// The stickers whose names hold the query, pack by pack, and the rows that
/// show them.
stickers: std.ArrayList(*const Pack.Image) = .empty,
rows: std.ArrayList(Row) = .empty,
/// The sticker that Enter sends. There is none until the user typed or
/// moved, so that a stray Enter sends nothing.
selected: ?usize = null,
/// Counts the lists that showed. Each query has a list of its own, so that
/// it starts at its top.
list: u32 = 0,

pub const Row = union(enum) {
    /// The name of the pack whose stickers come next.
    pack: []const u8,
    stickers: Range,

    /// The stickers from `start` up to `end`, `columns` at most.
    pub const Range = struct { start: usize, end: usize };

    fn height(row: Row) f32 {
        return switch (row) {
            .pack => 28,
            .stickers => cell_size,
        };
    }
};

/// How many stickers stand side by side.
pub const columns = 4;
const cell_size = 80;
/// How high the list grows, which cuts a row so that it shows there are
/// more.
const most_height = 28 + (3.5 * cell_size);

pub fn init(gpa: Allocator) StickerPicker {
    return .{ .gpa = gpa };
}

pub fn deinit(picker: *StickerPicker) void {
    picker.query.deinit(picker.gpa);
    picker.stickers.deinit(picker.gpa);
    picker.rows.deinit(picker.gpa);
    picker.* = undefined;
}

pub fn close(picker: *StickerPicker) void {
    if (!picker.is_open) return;
    picker.is_open = false;
    picker.query.clear();
    picker.lookAgain();
}

/// Starts a new list, for a query that changed.
fn lookAgain(picker: *StickerPicker) void {
    picker.list +%= 1;
    picker.selected = if (picker.query.bytes.items.len != 0) 0 else null;
}

/// Fills `stickers` and `rows` from the packs a message to `r` may use. Its
/// cost grows with the stickers, and only an open picker pays it.
pub fn update(picker: *StickerPicker, model: *const Model, r: *const Room) Allocator.Error!void {
    picker.stickers.clearRetainingCapacity();
    picker.rows.clearRetainingCapacity();
    const query = std.mem.trim(u8, picker.query.bytes.items, " :");
    var packs = model.packsFor(r);
    while (packs.next()) |pack| {
        const first = picker.stickers.items.len;
        for (pack.images) |*image| {
            if (!image.usages.contains(.sticker)) continue;
            const is_found = std.ascii.findIgnoreCase(image.shortcode, query) != null or
                (if (image.body) |body| std.ascii.findIgnoreCase(body, query) != null else false);
            if (is_found) try picker.stickers.append(picker.gpa, image);
        }
        const end = picker.stickers.items.len;
        if (end == first) continue;
        try picker.rows.append(picker.gpa, .{ .pack = pack.name });
        var start = first;
        while (start < end) : (start += columns) {
            try picker.rows.append(picker.gpa, .{ .stickers = .{ .start = start, .end = @min(start + columns, end) } });
        }
    }
    const count = picker.stickers.items.len;
    if (picker.selected) |at| picker.selected = if (count != 0) @min(at, count - 1) else null;
}

pub const Direction = enum { left, right, up, down };

/// Moves the selection by one sticker, or to the row above or below, and to
/// the first sticker where there was none.
pub fn move(picker: *StickerPicker, direction: Direction) void {
    const count = picker.stickers.items.len;
    if (count == 0) return;
    const at = picker.selected orelse {
        picker.selected = 0;
        return;
    };
    picker.selected = switch (direction) {
        .left => at -| 1,
        .right => @min(at + 1, count - 1),
        .up => above: {
            const row = picker.rowOf(at);
            var i = row;
            while (i > 0) {
                i -= 1;
                if (picker.rows.items[i] == .stickers) break :above picker.inColumn(i, at - picker.rows.items[row].stickers.start);
            }
            break :above at;
        },
        .down => below: {
            const row = picker.rowOf(at);
            for (picker.rows.items[row + 1 ..], row + 1..) |next, i| {
                if (next == .stickers) break :below picker.inColumn(i, at - picker.rows.items[row].stickers.start);
            }
            break :below at;
        },
    };
}

/// The sticker of the row at `row` in `column`, or its last.
fn inColumn(picker: *const StickerPicker, row: usize, column: usize) usize {
    const range = picker.rows.items[row].stickers;
    return @min(range.start + column, range.end - 1);
}

/// The place of the row that holds the sticker at `at`.
fn rowOf(picker: *const StickerPicker, at: usize) usize {
    return for (picker.rows.items, 0..) |row, i| {
        if (row == .stickers and at < row.stickers.end) break i;
    } else unreachable;
}

/// Declares the tool that opens the picker, and the picker over it while it
/// is open. Declares nothing where the account may send `r` no sticker.
pub fn render(picker: *StickerPicker, ui: *Ui, model: *Model, state: *State, r: *Room) !void {
    if (!r.allowed.send_sticker) return picker.close();
    const tool = look.tool(ui, .named("stickers-tool"), icons.sticker, "Stickers", .icon, if (picker.is_open) look.classes.tool_icon_on else look.classes.tool_icon);
    if (ui.wasClicked(tool)) picker.is_open = true;
    if (!picker.is_open) return;

    const popover = ui.open(.{
        .id = .named("stickers"),
        .position = .{ .anchored = .{ .to = tool, .side = .top, .alignment = .end, .gap = look.nub_gap } },
        .dismiss = .outside_press,
        .key_context = .named("popover"),
        .autofocus = true,
        .width = .{ .fixed = 344 },
        .padding = .all(8),
        .gap = 6,
        .classes = look.classes.popover_end_above,
    });
    defer ui.close(popover);
    ui.describe(popover, .{ .role = .dialog, .name = "Stickers" });
    if (ui.wasDismissed(popover) or ui.takeAction(popover) == zui.input.actions.dismiss) return state.closeStickers();

    if (!model.hasImages(r, .sticker)) return offerPacks(ui, state, r);

    const finder = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 4, .key_context = .named("stickers") });
    const field = ui.textField(.named("find"), &picker.query.field, .{
        .text = &picker.query.bytes,
        .gpa = picker.gpa,
        .placeholder = "Find a sticker",
        .classes = look.classes.field,
    });
    ui.describe(field.node, .{ .role = .text_input, .name = "Find a sticker" });
    const packs = look.tool(ui, .named("packs"), icons.settings, "Packs of stickers and emoticons", .icon, look.classes.tool_icon);
    ui.close(finder);
    if (ui.wasClicked(packs)) return openPacks(state, r);
    if (field.changed) picker.lookAgain();
    try picker.update(model, r);
    const moved = picker.takeKeys(ui);

    if (picker.rows.items.len == 0) {
        const none = ui.open(.{ .width = .fill, .padding = .symmetric(6, 10), .classes = look.classes.caption });
        ui.write("No sticker has that name.", .{});
        ui.describe(none, .{ .role = .status });
        ui.close(none);
        return;
    }
    const clicked = try picker.declareList(ui, model.media, moved);

    if (r.encryption != null) {
        const note = ui.open(.{ .width = .fill, .padding = .symmetric(6, 2), .classes = look.classes.caption });
        ui.write("Stickers are not encrypted: your homeserver can see which ones you send.", .{ .width = .fill, .wrap = .words });
        ui.close(note);
    }

    const chosen = clicked orelse if (field.submitted) picker.selected else null;
    if (chosen) |at| try state.sendSticker(model, r, picker.stickers.items[at].*);
}

/// What the picker says where no pack has a sticker: how to get one.
fn offerPacks(ui: *Ui, state: *State, r: *const Room) void {
    const box = ui.open(.{ .width = .fill, .padding = .all(10), .gap = 10, .align_cross = .center });
    defer ui.close(box);
    look.text(ui, "No stickers yet", look.classes.strong, .{});
    look.text(ui, "Stickers come in packs, which a room holds.", look.classes.caption, .{ .wrap = .words });
    const open = ui.open(.{ .id = .named("packs"), .clickable = true, .focusable = true, .key_context = look.button_context, .classes = look.classes.droplet });
    ui.write("Packs…", .{});
    ui.describe(open, .{ .role = .button });
    ui.close(open);
    if (ui.wasClicked(open)) openPacks(state, r);
}

/// Closes the picker, and shows the packs in its stead.
fn openPacks(state: *State, r: *const Room) void {
    state.stickers.close();
    state.showPacks(r);
}

/// Takes the arrow keys, and returns where they moved the selection.
fn takeKeys(picker: *StickerPicker, ui: *Ui) ?Direction {
    const moves = [_]struct { zui.input.Action, Direction }{
        .{ keys.actions.sticker_left, .left },
        .{ keys.actions.sticker_right, .right },
        .{ keys.actions.sticker_up, .up },
        .{ keys.actions.sticker_down, .down },
    };
    for (moves) |each| {
        const action, const direction = each;
        if (!ui.wasAction(action)) continue;
        picker.move(direction);
        return direction;
    }
    return null;
}

/// Declares the rows, scrolled to the selection when it `moved`. Returns
/// the sticker that a click chose.
fn declareList(picker: *const StickerPicker, ui: *Ui, cache: ?*Cache, moved: ?Direction) !?usize {
    const rows = picker.rows.items;
    var height: f32 = 0;
    for (rows) |row| {
        height += row.height();
        if (height >= most_height) break;
    }
    const list = ui.measuredList(.index(picker.list), .{
        .count = rows.len,
        .estimate = cell_size,
        .box = .{ .width = .fill, .height = .{ .fixed = @min(height, most_height) } },
    });
    ui.describe(list.node, .{ .role = .list, .name = "Stickers" });
    var clicked: ?usize = null;
    for (rows[list.first..list.end], list.first..) |row, i| {
        const line = ui.open(.{
            .id = .index(i),
            .direction = .row,
            .width = .fill,
            .height = .{ .fixed = row.height() },
            .align_cross = if (row == .pack) .center else .stretch,
        });
        defer ui.close(line);
        switch (row) {
            .pack => |name| {
                const head = ui.open(.{ .width = .fill, .padding = .symmetric(6, 0), .classes = look.classes.caption });
                ui.write(name, .{ .width = .fill, .overflow = .ellipsis, .max_lines = 1 });
                ui.describe(head, .{ .role = .heading });
                ui.close(head);
            },
            .stickers => |range| for (range.start..range.end) |at| {
                if (try picker.declareSticker(ui, cache, at)) clicked = at;
            },
        }
    }
    ui.close(list.node);
    if (moved) |direction| if (picker.selected) |at| {
        const row = picker.rowOf(at);
        // On the way up, the name of a pack comes with its first row.
        const is_first = rows[row - 1] == .pack and (direction == .up or direction == .left);
        ui.scrollToRow(list, if (is_first) row - 1 else row);
    };
    return clicked;
}

/// Declares the sticker at `at`, and returns whether a click chose it.
fn declareSticker(picker: *const StickerPicker, ui: *Ui, cache: ?*Cache, at: usize) !bool {
    const sticker = picker.stickers.items[at].sticker();
    const is_selected = picker.selected == at;
    const cell = ui.open(.{
        .id = .index(at),
        .width = .{ .percent = 1.0 / @as(comptime_float, columns) },
        .padding = .all(4),
        .align_main = .center,
        .align_cross = .center,
        .clickable = true,
        .classes = if (is_selected) comptime &.{ .named("offer"), .named("sticker-offer"), .named("selected") } else comptime &.{ .named("offer"), .named("sticker-offer") },
    });
    defer ui.close(cell);
    ui.describe(cell, .{ .role = .list_item, .name = sticker.body, .selected = is_selected });
    const box: zui.style.Box = .{ .width = .{ .fixed = 68 }, .height = .{ .fixed = 68 } };
    switch (try pictures.image(ui, cache, sticker.picture, pictures.sticker_offer, box, .{ .fit = .contain })) {
        .shown => {},
        .loading => {
            var well = box;
            well.classes = comptime &.{ .named("sticker-well"), .named("coming") };
            ui.close(ui.open(well));
        },
        .failed => look.text(ui, sticker.body, look.classes.micro, .{ .width = .fill, .overflow = .ellipsis, .max_lines = 3, .wrap = .words }),
    }
    look.tip(ui, cell, sticker.body);
    return ui.wasClicked(cell);
}

const testing = std.testing;

test "the picker lists the stickers of each pack, finds them by name or words, and moves over its rows" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:x", .name = "A" });
    const cat: Pack.Image = .{ .shortcode = "cat", .source = "mxc://x/1", .body = "a ginger one" };
    var inline_only = cat;
    inline_only.usages = .initOne(.emoticon);
    try model.setPacks(&.{ .{ .name = "Cats", .images = &(@as([6]Pack.Image, @splat(cat))) }, .{ .place = .{ .state_key = "tiny" }, .name = "Tiny", .images = &.{inline_only} } });
    try model.setRoomPacks(r, &.{.{ .place = .{ .room_id = "!a:x" }, .name = "Dogs", .images = &.{
        .{ .shortcode = "dog", .source = "mxc://x/2" },
        .{ .shortcode = "Big_Dog", .source = "mxc://x/3" },
    } }});

    var picker: StickerPicker = .init(testing.allocator);
    defer picker.deinit();
    picker.is_open = true;
    try picker.update(&model, r);
    // Cats, 0 to 3, 4 and 5, then Dogs, 6 and 7. A pack of emoticons alone
    // has no row.
    try testing.expectEqual(8, picker.stickers.items.len);
    try testing.expectEqual(5, picker.rows.items.len);
    try testing.expectEqualStrings("Dogs", picker.rows.items[3].pack);
    try testing.expectEqual(Row.Range{ .start = 4, .end = 6 }, picker.rows.items[2].stickers);

    try testing.expectEqual(null, picker.selected);
    for ([_]struct { Direction, usize }{
        .{ .down, 0 }, .{ .left, 0 },  .{ .right, 1 }, .{ .right, 2 }, .{ .right, 3 }, .{ .down, 5 },
        .{ .down, 7 }, .{ .down, 7 },  .{ .right, 7 }, .{ .up, 5 },    .{ .up, 1 },    .{ .up, 1 },
        .{ .down, 5 }, .{ .right, 6 }, .{ .left, 5 },
    }) |step| {
        picker.move(step[0]);
        try testing.expectEqual(step[1], picker.selected.?);
    }

    for ([_]struct { []const u8, usize }{ .{ "DOG", 2 }, .{ "ginger", 6 }, .{ " :big", 1 }, .{ "bird", 0 } }) |case| {
        try picker.query.set(testing.allocator, case[0]);
        picker.lookAgain();
        try picker.update(&model, r);
        try testing.expectEqual(case[1], picker.stickers.items.len);
        try testing.expectEqual(@as(?usize, if (case[1] != 0) 0 else null), picker.selected);
        picker.move(.down);
    }
    picker.close();
    try testing.expectEqual(0, picker.query.bytes.items.len);
    try testing.expectEqual(null, picker.selected);
}
