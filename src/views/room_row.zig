//! One joined room of the list.

const zui = @import("zui");
const Ui = zui.Ui;
const Class = zui.Tape.Class;
const Room = @import("../Room.zig");
const Cache = @import("../media.zig").Cache;
const keys = @import("keys.zig");
const look = @import("look.zig");
const time = @import("time.zig");
const RoomList = @import("RoomList.zig");

pub const Props = struct {
    room: *Room,
    revision: u64,
    is_selected: bool,
    now_ms: i64,
    /// The zone whose clocks the stamp shows.
    zone: *const time.Zone,
    /// Its place in the list, which Alt with a digit jumps to.
    place: u32,
    /// The account's user id, whose messages the preview calls "You".
    user_id: []const u8,
    /// Where the avatar comes from.
    media: ?*Cache,
};

pub fn render(_: *@This(), ui: *Ui, props: Props) !void {
    const r = props.room;
    const is_unread = r.notification_count != 0 or r.highlight_count != 0;
    const classes: []const Class = if (props.is_selected)
        comptime &.{ .named("row"), .named("room-row"), .named("selected") }
    else if (is_unread)
        comptime &.{ .named("row"), .named("room-row"), .named("unread") }
    else
        comptime &.{ .named("row"), .named("room-row") };
    const row = ui.open(.{ .id = .named("row"), .direction = .row, .width = .fill, .height = .fill, .align_cross = .center, .gap = 10, .clickable = true, .focusable = true, .classes = classes });
    defer ui.close(row);
    if (ui.wasClicked(row)) ui.dispatchAction(keys.JumpToRoom{ .key = r.key });

    try look.avatar(ui, props.media, .named("avatar"), r.name, r.id, r.avatar, 40);
    const lines = ui.open(.{ .width = .fill, .gap = 2 });
    defer ui.close(lines);
    {
        const top = ui.open(.{ .direction = .row, .width = .fill, .gap = 6, .align_cross = .center });
        defer ui.close(top);
        look.text(ui, r.name, if (is_unread) look.classes.strong else &.{}, .{ .width = .fill, .overflow = .ellipsis, .max_lines = 1 });
        if (r.latest()) |newest| {
            var buffer: [24]u8 = undefined;
            look.text(ui, time.stamp(&buffer, newest.ts, props.now_ms, props.zone), look.classes.caption_numeric, .{});
        }
    }
    const bottom = ui.open(.{ .direction = .row, .width = .fill, .gap = 6, .align_cross = .center });
    defer ui.close(bottom);
    var buffer: [160]u8 = undefined;
    if (r.typingText(&buffer)) |typing| {
        look.text(ui, typing, comptime &.{ .named("type-small"), .named("type-accent") }, .{ .width = .fill, .overflow = .ellipsis, .max_lines = 1 });
    } else {
        look.text(ui, RoomList.preview(&buffer, r, props.user_id), comptime &.{ .named("type-small"), .named("type-secondary") }, .{ .width = .fill, .overflow = .ellipsis, .max_lines = 1 });
    }
    if (r.highlight_count != 0) {
        RoomList.badge(ui, r.highlight_count, true);
    } else if (r.notification_count != 0) {
        RoomList.badge(ui, r.notification_count, false);
    }
    ui.describe(row, .{ .role = .list_item, .name = r.name });
}
