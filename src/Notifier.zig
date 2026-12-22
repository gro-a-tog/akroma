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
//!
//! A notification shows its sender's avatar. A view's avatar is a 96-pixel
//! thumbnail, whose bytes the cache lets go once zui holds the picture, so
//! the notifier asks the cache for a size of its own, which no view draws.
//! It waits for it at most `picture_wait_ms`, and then shows without it.
//! The cache runs `wake` once the avatar came, which wakes the program as
//! a view's invalidator wakes its body, and `nextDue` says when the wait
//! of the next is over.

const Notifier = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const zui = @import("zui");
const Notification = zui.desktop.Notification;
const Invalidator = zui.input.Invalidator;
const Model = @import("Model.zig");
const Room = Model.Room;
const Cache = @import("media.zig").Cache;

const log = std.log.scoped(.notifier);

gpa: Allocator,
/// What the cache runs once an avatar came, or null for nothing.
wake: ?Invalidator,
/// The alerts whose notification waits for its sender's avatar, oldest
/// first, one for each room.
waiting: std.ArrayList(Waiting) = .empty,
/// The ids of the rooms whose notification is up, which the notifier owns.
shown: std.ArrayList([]u8) = .empty,
/// What `update` took of the model's alerts, kept for its capacity.
alerts: std.ArrayList(Model.Alert) = .empty,
/// Whether a notification failed, which a desktop without them says once.
has_failed: bool = false,

const Waiting = struct {
    alert: Model.Alert,
    /// When it shows without the avatar, in milliseconds since the epoch.
    due_ms: i64,
};

/// The most of a message a notification says; the desktop cuts it shorter.
const body_max = 480;

/// The avatar a notification asks for: as large as zui sends one, and so
/// an entry of the cache that no view's avatar shares.
pub const picture_want: Cache.Want = .{ .thumbnail = .{
    .width = Notification.Image.max_side,
    .height = Notification.Image.max_side,
    .is_cropped = true,
} };

/// How long a notification waits for its sender's avatar.
pub const picture_wait_ms = 3 * std.time.ms_per_s;

pub fn init(gpa: Allocator, wake: ?Invalidator) Notifier {
    return .{ .gpa = gpa, .wake = wake };
}

pub fn deinit(notifier: *Notifier) void {
    for (notifier.shown.items) |id| notifier.gpa.free(id);
    notifier.shown.deinit(notifier.gpa);
    notifier.waiting.deinit(notifier.gpa);
    notifier.alerts.deinit(notifier.gpa);
    notifier.* = undefined;
}

/// Shows the notification of each of the model's alerts once its sender's
/// avatar came or the wait for it is over, at `now_ms`, but none of `seen`,
/// the room the person looks at in an active window. Takes down the
/// notification of each room that has nothing unread since.
pub fn update(notifier: *Notifier, model: *Model, seen: ?Room.Key, app: anytype, now_ms: i64) Allocator.Error!void {
    try model.takeAlerts(&notifier.alerts);
    for (notifier.alerts.items) |alert| {
        // The newest message of a room is what its notification says, and
        // it waits no longer than the one it replaces would have.
        const due_ms = notifier.forget(alert.room) orelse (now_ms + picture_wait_ms);
        try notifier.waiting.append(notifier.gpa, .{ .alert = alert, .due_ms = due_ms });
    }
    var w: usize = 0;
    while (w < notifier.waiting.items.len) {
        const waiting = notifier.waiting.items[w];
        const r = model.room(waiting.alert.room) orelse {
            _ = notifier.waiting.orderedRemove(w);
            continue;
        };
        const index = r.findSerial(waiting.alert.serial) orelse {
            _ = notifier.waiting.orderedRemove(w);
            continue;
        };
        if (seen == r.key) {
            _ = notifier.waiting.orderedRemove(w);
            continue;
        }
        const item = &r.items.items[index];
        const picture = try notifier.pictureOf(model, r, item);
        if (picture == .waiting and now_ms < waiting.due_ms) {
            w += 1;
            continue;
        }
        var buffer: [body_max]u8 = undefined;
        try app.ask(.none, .{ .notify = notificationOf(r, item, waiting.alert.is_highlight, picture, &buffer) });
        try notifier.keep(r.id);
        _ = notifier.waiting.orderedRemove(w);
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

/// When the wait of the next notification that waits for an avatar is
/// over, or null when none waits.
pub fn nextDue(notifier: *const Notifier) ?i64 {
    var due: ?i64 = null;
    for (notifier.waiting.items) |waiting| due = @min(due orelse waiting.due_ms, waiting.due_ms);
    return due;
}

/// Drops what waits for the notification of `room`, and returns when its
/// wait would have been over.
fn forget(notifier: *Notifier, room: Room.Key) ?i64 {
    for (notifier.waiting.items, 0..) |waiting, at| {
        if (waiting.alert.room != room) continue;
        _ = notifier.waiting.orderedRemove(at);
        return waiting.due_ms;
    }
    return null;
}

const Picture = union(enum) {
    none,
    /// The bytes of an image file, which the cache or the model holds.
    bytes: []const u8,
    /// On its way from the server.
    waiting,
};

/// The avatar of `item`'s sender, as a notification shows it.
fn pictureOf(notifier: *const Notifier, model: *const Model, r: *const Room, item: *const Room.Item) Allocator.Error!Picture {
    const m = r.member(item.sender) orelse return .none;
    const avatar = m.avatar orelse return .none;
    if (avatar.bytes.len != 0) return .{ .bytes = avatar.bytes };
    const source = avatar.source orelse return .none;
    const cache = model.media orelse return .none;
    const lookup = try cache.get(.{ .source = source, .want = picture_want }, notifier.wake);
    return switch (lookup.state) {
        .ready => .{ .bytes = lookup.bytes },
        .wanted, .fetching => .waiting,
        // No view hands this size to zui, so none is ever `handed`.
        .handed, .failed => .none,
    };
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
/// message below, after its sender's name in a room of more than two, with
/// the sender's avatar beside them. `buffer` holds the body.
fn notificationOf(r: *const Room, item: *const Room.Item, is_highlight: bool, picture: Picture, buffer: *[body_max]u8) Notification {
    var plain: [body_max / 2]u8 = undefined;
    const text = if (item.isText()) item.plainText(&plain).? else item.summary(&plain);
    var w: std.Io.Writer = .fixed(buffer);
    if (!r.is_direct) w.print("{s}: ", .{cut(r.displayName(item.sender), body_max / 2 - 2)}) catch unreachable;
    w.writeAll(cut(text, body_max / 2)) catch unreachable;
    return .{
        .id = r.id,
        .title = r.name,
        .body = w.buffered(),
        .picture = switch (picture) {
            .bytes => |bytes| .{ .encoded = bytes },
            .none, .waiting => null,
        },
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

    const Asked = struct {
        kind: std.meta.Tag(zui.desktop.Request),
        id: []const u8,
        title: []const u8 = "",
        body: []const u8 = "",
        priority: Notification.Priority = .normal,
        /// The bytes of the picture, or empty for none.
        picture: []const u8 = "",
    };

    pub fn ask(desktop: *Desktop, _: zui.Tape.Id, request: zui.desktop.Request) Allocator.Error!void {
        const arena = desktop.arena.allocator();
        try desktop.asked.append(arena, switch (request) {
            .notify => |n| .{
                .kind = .notify,
                .id = try arena.dupe(u8, n.id),
                .title = try arena.dupe(u8, n.title),
                .body = try arena.dupe(u8, n.body),
                .priority = n.priority,
                .picture = if (n.picture) |picture| try arena.dupe(u8, picture.encoded) else "",
            },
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
    var notifier: Notifier = .init(testing.allocator, null);
    defer notifier.deinit();
    const garden = try testRoom(&model, "!garden:example.org", "Garden", false);
    const ada = try testRoom(&model, "!ada:example.org", "Ada Lovelace", true);

    try message(&model, garden, "@ada:example.org", "The roses are out\nCome and see", true);
    try message(&model, ada, "@ada:example.org", "Are you coming?", false);
    try notifier.update(&model, null, &desktop, 0);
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
    try notifier.update(&model, null, &desktop, 0);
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
    var notifier: Notifier = .init(testing.allocator, null);
    defer notifier.deinit();
    const garden = try testRoom(&model, "!garden:example.org", "Garden", false);

    try message(&model, garden, "@ada:example.org", "Here", false);
    try notifier.update(&model, garden.key, &desktop, 0);
    try testing.expectEqual(0, desktop.asked.items.len);

    var acted: zui.desktop.Acted = try .init(testing.allocator, "!garden:example.org", "default", "");
    defer testing.allocator.free(acted.buffer);
    try testing.expectEqual(garden, roomOf(&model, acted).?);
    acted.action = "read";
    try testing.expectEqual(null, roomOf(&model, acted));
}

test "a notification waits for its sender's avatar, and shows without it once the wait is over" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var cache: Cache = .init(testing.allocator, testing.io, .{});
    defer cache.deinit();
    model.media = &cache;
    var desktop: Desktop = .{ .arena = .init(testing.allocator) };
    defer desktop.arena.deinit();
    var notifier: Notifier = .init(testing.allocator, null);
    defer notifier.deinit();
    const garden = try testRoom(&model, "!garden:example.org", "Garden", false);
    garden.members.items[0].avatar = .{ .source = .{ .url = "mxc://example.org/ada" }, .width = 0, .height = 0 };
    try garden.members.append(model.arena(), .{
        .user_id = "@grace:example.org",
        .display_name = "Grace Hopper",
        .avatar = .{ .source = .{ .url = "mxc://example.org/grace" }, .width = 0, .height = 0 },
    });

    try message(&model, garden, "@ada:example.org", "Look", false);
    try notifier.update(&model, null, &desktop, 0);
    try testing.expectEqual(0, desktop.asked.items.len);
    try testing.expectEqual(picture_wait_ms, notifier.nextDue().?);
    // The avatar comes at the size of a notification, which no view asks.
    const entry = (try cache.next()).?;
    try testing.expectEqual(Notification.Image.max_side, entry.request.want.thumbnail.width);
    cache.finish(entry, .{ .bytes = try testing.allocator.dupe(u8, "png") });
    try notifier.update(&model, null, &desktop, 10);
    try testing.expectEqual(1, desktop.asked.items.len);
    try testing.expectEqualStrings("png", desktop.asked.items[0].picture);
    try testing.expectEqual(null, notifier.nextDue());

    // Grace's avatar never comes.
    try message(&model, garden, "@grace:example.org", "Me too", false);
    try notifier.update(&model, null, &desktop, 100);
    try testing.expectEqual(1, desktop.asked.items.len);
    try notifier.update(&model, null, &desktop, 100 + picture_wait_ms);
    try testing.expectEqual(2, desktop.asked.items.len);
    try testing.expectEqualStrings("Grace Hopper: Me too", desktop.asked.items[1].body);
    try testing.expectEqualStrings("", desktop.asked.items[1].picture);
}

test "a formatted message notifies as its plain text, with its spoiler hidden" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var desktop: Desktop = .{ .arena = .init(testing.allocator) };
    defer desktop.arena.deinit();
    var notifier: Notifier = .init(testing.allocator, null);
    defer notifier.deinit();
    const garden = try testRoom(&model, "!garden:example.org", "Garden", false);
    const tree = try Model.Formatted.html.parse(model.arena(), "<p>The <em>roses</em> are out</p><ul><li>by <span data-mx-spoiler>the shed</span></li></ul>");
    const index = try garden.append(model.arena(), .{ .serial = 0, .event_id = "$e", .sender = "@ada:example.org", .ts = 0, .content = .{ .text = .{ .body = "The *roses* are out\n\n- by ||the shed||", .formatted = tree } } });
    garden.setUnread(1, 0);
    try model.alerts.append(model.gpa, .{ .room = garden.key, .serial = garden.items.items[index].serial, .is_highlight = false });

    try notifier.update(&model, null, &desktop, 0);
    try testing.expectEqual(1, desktop.asked.items.len);
    try testing.expectEqualStrings("Ada Lovelace: The roses are out\nby (spoiler)", desktop.asked.items[0].body);
}

test "a long message is cut at the start of a character" {
    try testing.expectEqualStrings("ab", cut("abé", 3));
    try testing.expectEqualStrings("abé", cut("abé", 4));
}
