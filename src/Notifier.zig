//! The desktop's notifications of messages, as Fractal shows them: one for
//! each room whose messages came while the person did not look at it,
//! which says the newest, under the room's id, so that the next replaces
//! it and alerts again. It goes once the room is read, here or on another
//! device. A click on it shows its room and raises the window.
//!
//! The source puts each message that raised its room's unread count, by
//! the server's push rules, in `Model.alerts`. The program calls `update`
//! after each serve with the app, which asks the desktop as `zui.App.ask`
//! does, and `roomOf` with what a person did with a notification.

const Notifier = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const zui = @import("zui");
const Notification = zui.desktop.Notification;
const Model = @import("Model.zig");
const Room = Model.Room;

const log = std.log.scoped(.notifier);

gpa: Allocator,
/// The ids of the rooms whose notification is up, which the notifier owns.
shown: std.ArrayList([]u8) = .empty,
/// What `update` took of the model's alerts, kept for its capacity.
alerts: std.ArrayList(Model.Alert) = .empty,
/// Whether a notification failed, which a desktop without them says once.
has_failed: bool = false,

/// The most of a message a notification says; the desktop cuts it shorter.
const body_max = 480;

pub fn init(gpa: Allocator) Notifier {
    return .{ .gpa = gpa };
}

pub fn deinit(notifier: *Notifier) void {
    for (notifier.shown.items) |id| notifier.gpa.free(id);
    notifier.shown.deinit(notifier.gpa);
    notifier.alerts.deinit(notifier.gpa);
    notifier.* = undefined;
}

/// Shows the model's new alerts, but those of `seen`, the room the person
/// looks at in an active window, and takes down the notification of each
/// room that has nothing unread since.
pub fn update(notifier: *Notifier, model: *Model, seen: ?Room.Key, app: anytype) Allocator.Error!void {
    try model.takeAlerts(&notifier.alerts);
    for (notifier.alerts.items) |alert| {
        if (seen == alert.room) continue;
        const r = model.room(alert.room) orelse continue;
        const index = r.findSerial(alert.serial) orelse continue;
        var buffer: [body_max]u8 = undefined;
        try app.ask(.none, .{ .notify = notificationOf(r, &r.items.items[index], alert.is_highlight, &buffer) });
        try notifier.keep(r.id);
    }
    var i: usize = 0;
    while (i < notifier.shown.items.len) {
        const id = notifier.shown.items[i];
        if (model.roomById(id)) |r| if (r.notification_count != 0 or r.highlight_count != 0) {
            i += 1;
            continue;
        };
        try app.ask(.none, .{ .withdraw = id });
        notifier.gpa.free(notifier.shown.swapRemove(i));
    }
}

fn keep(notifier: *Notifier, id: []const u8) Allocator.Error!void {
    for (notifier.shown.items) |kept| if (std.mem.eql(u8, kept, id)) return;
    try notifier.shown.ensureUnusedCapacity(notifier.gpa, 1);
    notifier.shown.appendAssumeCapacity(try notifier.gpa.dupe(u8, id));
}

/// The room of the notification a person clicked, which the program shows,
/// or null when it names no room the account is in.
pub fn roomOf(model: *const Model, acted: zui.desktop.Acted) ?*Room {
    if (!std.mem.eql(u8, acted.action, default_action)) return null;
    return model.roomById(acted.id);
}

/// Logs the first notification that the desktop did not show.
pub fn fail(notifier: *Notifier, failed: zui.desktop.NotificationFailed) void {
    if (notifier.has_failed) return;
    notifier.has_failed = true;
    log.warn("the desktop shows no notifications: {t}", .{failed.err});
}

const default_action = "default";

/// The notification of `item` in `r`: the room's name above, and the
/// message below, after its sender's name in a room of more than two.
/// `buffer` holds the body.
fn notificationOf(r: *const Room, item: *const Room.Item, is_highlight: bool, buffer: []u8) Notification {
    const text = cut(if (item.isText()) item.body().? else item.summary(), body_max / 2);
    const body = if (r.is_direct)
        text
    else
        std.mem.print(buffer, "{s}: {s}", .{ cut(r.displayName(item.sender), body_max / 2 - 2), text }) catch text;
    const picture: ?Room.Picture = if (r.member(item.sender)) |m| m.avatar else null;
    return .{
        .id = r.id,
        .title = r.name,
        .body = body,
        .picture = if (picture) |p| if (p.bytes.len != 0) .{ .encoded = p.bytes } else null else null,
        .category = .im_received,
        .display = .{ .is_content_hidden_when_locked = true, .is_shown_as_new = true },
        .priority = if (is_highlight) .high else .normal,
        .default_action = default_action,
    };
}

/// `text` cut to at most `max` bytes, at the start of a character.
fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

const testing = std.testing;

/// A desktop that keeps what it was asked, as the app hands it over.
const Desktop = struct {
    arena: std.heap.ArenaAllocator,
    asked: std.ArrayList(Asked) = .empty,

    const Asked = struct { kind: std.meta.Tag(zui.desktop.Request), id: []const u8, title: []const u8 = "", body: []const u8 = "", priority: Notification.Priority = .normal };

    pub fn ask(desktop: *Desktop, _: zui.Tape.Id, request: zui.desktop.Request) Allocator.Error!void {
        const arena = desktop.arena.allocator();
        try desktop.asked.append(arena, switch (request) {
            .notify => |n| .{ .kind = .notify, .id = try arena.dupe(u8, n.id), .title = try arena.dupe(u8, n.title), .body = try arena.dupe(u8, n.body), .priority = n.priority },
            .withdraw => |id| .{ .kind = .withdraw, .id = try arena.dupe(u8, id) },
            else => unreachable,
        });
    }
};

fn testRoom(model: *Model, id: []const u8, name: []const u8, is_direct: bool) !*Room {
    const r = try model.addRoom(.{ .id = id, .name = name, .membership = .join, .is_direct = is_direct });
    try r.members.append(model.arena(), .{ .user_id = "@ada:example.org", .display_name = "Ada Lovelace" });
    return r;
}

fn message(model: *Model, r: *Room, sender: []const u8, body: []const u8, is_highlight: bool) !void {
    const index = try r.append(model.arena(), .{ .serial = 0, .event_id = "$e", .sender = sender, .ts = 0, .content = .{ .text = .{ .body = body } } });
    r.setUnread(r.notification_count + 1, r.highlight_count + @intFromBool(is_highlight));
    try model.alerts.append(model.gpa, .{ .room = r.key, .serial = r.items.items[index].serial, .is_highlight = is_highlight });
}

test "a message in a room not looked at notifies, under the room's id, and goes when the room is read" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var desktop: Desktop = .{ .arena = .init(testing.allocator) };
    defer desktop.arena.deinit();
    var notifier: Notifier = .init(testing.allocator);
    defer notifier.deinit();
    const garden = try testRoom(&model, "!garden:example.org", "Garden", false);
    const ada = try testRoom(&model, "!ada:example.org", "Ada Lovelace", true);

    try message(&model, garden, "@ada:example.org", "The roses are out\nCome and see", true);
    try message(&model, ada, "@ada:example.org", "Are you coming?", false);
    try notifier.update(&model, null, &desktop);
    try testing.expectEqual(2, desktop.asked.items.len);
    const first = desktop.asked.items[0];
    try testing.expectEqual(.notify, first.kind);
    try testing.expectEqualStrings("!garden:example.org", first.id);
    try testing.expectEqualStrings("Garden", first.title);
    try testing.expectEqualStrings("Ada Lovelace: The roses are out\nCome and see", first.body);
    try testing.expectEqual(.high, first.priority);
    // A direct chat's name is the sender's, so the body is the message.
    try testing.expectEqualStrings("Are you coming?", desktop.asked.items[1].body);
    try testing.expectEqual(0, model.alerts.items.len);

    garden.setUnread(0, 0);
    try notifier.update(&model, null, &desktop);
    try testing.expectEqual(3, desktop.asked.items.len);
    try testing.expectEqual(.withdraw, desktop.asked.items[2].kind);
    try testing.expectEqualStrings("!garden:example.org", desktop.asked.items[2].id);
    try testing.expectEqual(1, notifier.shown.items.len);
}

test "a message in the room looked at does not notify, and a click shows the room" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var desktop: Desktop = .{ .arena = .init(testing.allocator) };
    defer desktop.arena.deinit();
    var notifier: Notifier = .init(testing.allocator);
    defer notifier.deinit();
    const garden = try testRoom(&model, "!garden:example.org", "Garden", false);

    try message(&model, garden, "@ada:example.org", "Here", false);
    try notifier.update(&model, garden.key, &desktop);
    try testing.expectEqual(0, desktop.asked.items.len);

    var acted: zui.desktop.Acted = try .init(testing.allocator, "!garden:example.org", "default", "");
    defer testing.allocator.free(acted.buffer);
    try testing.expectEqual(garden, roomOf(&model, acted).?);
    acted.action = "read";
    try testing.expectEqual(null, roomOf(&model, acted));
}

test "a long message is cut at the start of a character" {
    try testing.expectEqualStrings("ab", cut("abé", 3));
    try testing.expectEqualStrings("abé", cut("abé", 4));
}
