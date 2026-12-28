//! The timeline of the room shown, in zui's `measuredList`, which declares
//! only the rows that show. It opens at the newest message, follows new
//! ones at the end, goes there when the user sends one, and stands where it
//! was left when its room shows again.
//! Near its top it asks for older messages, which come in front through
//! `replaceRows`; zui takes that only in an event pass.

const Timeline = @This();

const std = @import("std");
const zui = @import("zui");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const Room = Model.Room;
const State = @import("State.zig");
const time = @import("time.zig");
const Composer = @import("Composer.zig");
const Message = @import("Message.zig");

/// The room's `front` when the list was last told of the rows in front,
/// its `sent` when the list last went to its end for one, and whether the
/// view has rendered yet, before which it takes the room's own.
told_front: u32 = 0,
told_sent: u32 = 0,
has_rendered: bool = false,

pub const Props = struct {
    model: *Model,
    state: *State,
    room: *Room,
    revision: u64,
    reply_to: ?[]const u8,
    editing: ?[]const u8,
    /// The video that the theater shows over the window, by event id,
    /// whose message shows that it plays there.
    watching: ?[]const u8,
    user_id: []const u8,
    now_ms: i64,
    /// The ways this device has to get a key it lacks, which show below
    /// the last of a run of messages that a key may open.
    key_offers: KeyOffers,
};

pub const KeyOffers = Message.KeyOffers;

/// How far from the top, in rows, the list asks for older messages.
const page_margin = 4;
/// Messages of one sender this close in time group under one name.
const group_ms = 5 * std.time.ms_per_min;

pub fn render(timeline: *Timeline, ui: *Ui, props: Props) !void {
    const r = props.room;
    const is_first = !timeline.has_rendered;
    if (is_first) {
        timeline.told_front = r.front;
        timeline.told_sent = r.sent;
        timeline.has_rendered = true;
    }
    const items = r.items.items;
    const added = r.front - timeline.told_front;

    const frame = ui.open(.{ .width = .fill, .height = .fill, .position = .relative });
    defer ui.close(frame);
    // The padding at the head holds the bar of the message that starts
    // there, which the list clips where it passes its box.
    const list = ui.measuredList(.named("messages"), .{
        .count = items.len - added,
        .estimate = 64,
        .alignment = .bottom,
        .follow = .end,
        .box = .{ .width = .fill, .height = .fill, .padding = .{ .left = 12, .right = 12, .top = 12, .bottom = 12 }, .focusable = true, .key_context = .named("timeline"), .classes = comptime &.{.named("timeline")} },
    });
    // It takes the focus from a press beside the messages alone, for the
    // keys that scroll it and for what the user types on.
    ui.tabIndex(list.node, -1);
    try Message.typeOn(ui, props.state, r, list.node);
    // A paste goes into the draft as well, by way of the composer's field.
    for ([_]zui.input.Action{ zui.input.actions.paste, zui.input.actions.paste_text }) |action| {
        if (!ui.wasAction(action) or !r.allowed.send) continue;
        ui.clearSelection();
        ui.focusId(Composer.fieldId(r.key));
        ui.dispatchAction(action);
    }
    if (added != 0) {
        ui.runNextFrame(.named("front"));
        if (ui.isDue(.named("front"))) {
            ui.replaceRows(list, 0, 0, added);
            timeline.told_front = r.front;
        }
    }
    if (r.sent != timeline.told_sent) {
        timeline.told_sent = r.sent;
        // `scrollToRow` would stop at the top of a message taller than the
        // list.
        ui.scrollTo(list.node, .{ .y = std.math.floatMax(f32) });
    }
    for (list.first..list.end) |row| {
        const index = row + added;
        const item = &items[index];
        const layout = layoutOf(r, index, props.state.zone);
        _ = ui.mount(Message, .{
            .model = props.model,
            .state = props.state,
            .room = r,
            .index = @intCast(index),
            .revision = item.revision,
            .layout = layout,
            .key_offers = if (layout.has_key_offers) props.key_offers else .{},
            .user_id = props.user_id,
            .now_ms = props.now_ms,
            .is_watched = props.watching != null and std.mem.eql(u8, props.watching.?, item.event_id),
            .mark = if (props.editing != null and std.mem.eql(u8, props.editing.?, item.event_id))
                .editing
            else if (props.reply_to != null and std.mem.eql(u8, props.reply_to.?, item.event_id))
                .replying
            else
                .none,
        }, .{ .id = .index(item.serial), .width = .fill });
    }
    if (ui.rowsToCopy(list)) |rows| {
        var text: std.Io.Writer.Allocating = .init(props.state.gpa);
        defer text.deinit();
        for (rows.first..rows.end) |row| {
            text.clearRetainingCapacity();
            const index = row + added;
            Message.writeSelected(&text.writer, r, index, layoutOf(r, index, props.state.zone), props.now_ms, props.state.zone) catch return error.OutOfMemory;
            if (text.written().len != 0) ui.copyRow(list, row, text.written());
        }
    }
    ui.close(list.node);

    // Near the top, ask for the page before.
    if (list.first < page_margin and r.has_more and !r.is_paginating and added == 0) {
        ui.runAfter(.named("older"), .fromMilliseconds(120));
    }
    if (ui.isDue(.named("older"))) try props.model.paginate(r);

    if (r.is_paginating) {
        const over = ui.open(.{
            .id = .named("loading"),
            .position = .absolute,
            .inset = &.{ .top = .{ .fixed = 10 }, .left = .{ .fixed = 0 }, .right = .{ .fixed = 0 } },
            .align_cross = .center,
        });
        defer ui.close(over);
        const pill = ui.open(.{ .classes = comptime &.{ .named("frost"), .named("loading-pill") } });
        ui.write("Loading older messages…", .{});
        ui.describe(pill, .{ .role = .status });
        ui.close(pill);
    }
}

/// How the message at `index` stands among its neighbours: whether it goes
/// on from its sender's message just before, whether a day begins after it,
/// and whether the ways to get a missing key show below it. Nothing it
/// decides by the message before can change when a page of older ones
/// comes: the room's first message shows its day only once no history is
/// left, and a message that was first when a page came stays a group's
/// first (`Room.Item.is_page_start`).
pub fn layoutOf(r: *const Room, index: usize, zone: *const time.Zone) Message.Layout {
    const items = r.items.items;
    const item = items[index];
    const before = if (index == 0) null else &items[index - 1];
    const after = if (index + 1 == items.len) null else &items[index + 1];
    const is_continuation = if (before) |prior|
        !item.is_page_start and time.isSameDay(prior.ts, item.ts, zone) and prior.isMessage() and item.isMessage() and
            item.reply_to == null and std.mem.eql(u8, prior.sender, item.sender) and item.ts - prior.ts < group_ms
    else
        false;
    return .{
        .is_continuation = is_continuation,
        .is_start = index == 0 and !r.has_more,
        .day_below = if (after) |next| if (time.isSameDay(item.ts, next.ts, zone)) null else next.ts else null,
        .has_key_offers = isAwaitingKey(item) and !(if (after) |next| isAwaitingKey(next.*) else false),
    };
}

/// Whether `item` is a message this device cannot read that a key may
/// still open.
fn isAwaitingKey(item: Room.Item) bool {
    return switch (item.content) {
        .unreadable => |why| why.isOpenable(),
        else => false,
    };
}

test "messages of one sender a minute apart group, and a new day does not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: Room = .{ .key = @fromBackingInt(0), .id = "!a:example.org", .name = "A", .has_more = false };
    const day = std.time.ms_per_day;
    _ = try r.append(arena, .{ .serial = 0, .event_id = "$1", .sender = "@ada:example.org", .ts = 10 * day, .content = .{ .text = .{ .body = "one" } } });
    _ = try r.append(arena, .{ .serial = 0, .event_id = "$2", .sender = "@ada:example.org", .ts = (10 * day) + std.time.ms_per_min, .content = .{ .text = .{ .body = "two" } } });
    _ = try r.append(arena, .{ .serial = 0, .event_id = "$3", .sender = "@ada:example.org", .ts = 11 * day, .content = .{ .text = .{ .body = "three" } } });
    try std.testing.expectEqual(Message.Layout{ .is_continuation = false, .is_start = true, .day_below = null, .has_key_offers = false }, layoutOf(&r, 0, &time.Zone.utc));
    try std.testing.expectEqual(Message.Layout{ .is_continuation = true, .is_start = false, .day_below = 11 * day, .has_key_offers = false }, layoutOf(&r, 1, &time.Zone.utc));
    try std.testing.expectEqual(Message.Layout{ .is_continuation = false, .is_start = false, .day_below = null, .has_key_offers = false }, layoutOf(&r, 2, &time.Zone.utc));
}

test "the ways to get a key show once, below a run of messages that a key may open" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: Room = .{ .key = @fromBackingInt(0), .id = "!a:example.org", .name = "A", .has_more = false };
    const contents = [_]Room.Content{
        .{ .unreadable = .before_device },
        .{ .unreadable = .missing_key },
        .{ .unreadable = .{ .withheld = .unverified } },
        .{ .unreadable = .before_device },
        .{ .text = .{ .body = "read" } },
    };
    for (contents, 0..) |content, i| {
        _ = try r.append(arena, .{ .serial = 0, .event_id = "$e", .sender = "@ada:example.org", .ts = @intCast(i * 1000), .content = content });
    }
    const offers = [_]bool{ false, true, false, true, false };
    for (offers, 0..) |has_key_offers, i| try std.testing.expectEqual(has_key_offers, layoutOf(&r, i, &time.Zone.utc).has_key_offers);
}

test "a page in front changes no row that was there" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: Room = .{ .key = @fromBackingInt(0), .id = "!a:example.org", .name = "A", .has_more = true };
    const day = std.time.ms_per_day;
    _ = try r.append(arena, .{ .serial = 0, .event_id = "$2", .sender = "@ada:example.org", .ts = 10 * day + 60_000, .content = .{ .text = .{ .body = "two" } } });
    const was = layoutOf(&r, 0, &time.Zone.utc);
    try r.prepend(arena, &.{.{ .serial = 0, .event_id = "$1", .sender = "@ada:example.org", .ts = 10 * day, .content = .{ .text = .{ .body = "one" } } }});
    try std.testing.expectEqual(was, layoutOf(&r, 1, &time.Zone.utc));
}
