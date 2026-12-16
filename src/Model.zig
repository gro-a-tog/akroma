//! The app's state, which every view reads: the session, the rooms with
//! their members and timelines, and what the views asked of the source
//! that fills it.
//!
//! Views read the model and never a source. A view changes the model only
//! through the calls under "What the views ask", in an event pass, and
//! each such call does at once what a client shows at once (a message
//! sent shows as it is sent, a reaction shows as it is given) and queues a
//! `Request` for the source. A source drains the queue with
//! `takeRequests` and writes what the server answers through the calls
//! under "What the source writes", as matrix-sdk's `Client.sync` writes a
//! sync's changes (`src/Client.zig` and `src/sync.zig` there). No runtime
//! interface stands between the two: the source calls the model directly.
//!
//! The model owns every string and picture it keeps in one arena, as
//! zui's `examples/composer.zig` keeps its messages, and frees them when
//! it goes. A room's `revision` and the model's move with each change, so
//! that a view hands them to the views under it and they run only when
//! what they read changed.

const Model = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Room = @import("Room.zig");

gpa: Allocator,
/// Holds every string, picture and list the model keeps.
arena_state: std.heap.ArenaAllocator,
sign_in: SignIn = .{},
/// The password of the sign-in the source has yet to answer, which its
/// request names. It lives apart from the arena, in `gpa`, so that the
/// model can zero it and free it as soon as the source answers.
password: ?[]u8 = null,
session: ?Session = null,
/// Every room the user is in or is invited to, in the order they came.
/// The model owns each.
rooms: std.ArrayList(*Room) = .empty,
/// The same rooms by id, so that a source finds the room a sync names
/// without a search through every room.
ids: std.hash_map.String(*Room) = .empty,
/// The joined rooms, the newest activity first, which the room list
/// shows. `sortRooms` keeps the order.
joined: std.ArrayList(*Room) = .empty,
/// The rooms the user is invited to, which the list shows apart.
invites: std.ArrayList(*Room) = .empty,
/// What the views asked of the source, oldest first.
requests: std.ArrayList(Request) = .empty,
/// Moves with every change of the model.
revision: u64 = 0,
next_key: u32 = 0,
next_transaction: u32 = 0,

/// Who is signed in, as matrix-sdk's `Client.setSession` keeps it.
pub const Session = struct {
    homeserver: []const u8,
    user_id: []const u8,
    device_id: []const u8,
    display_name: []const u8,
};

/// The state of the form that signs in.
pub const SignIn = struct {
    is_pending: bool = false,
    failure: ?Failure = null,
    /// A line the form shows under its button, which the source chooses:
    /// the demo says which account it signs in.
    hint: ?[]const u8 = null,

    pub const Failure = enum {
        /// The homeserver refused the user and password, as `M_FORBIDDEN`.
        refused,
        /// Nothing answers at the homeserver's address.
        no_server,
        /// The homeserver answered, but failed or asked the client to wait.
        unavailable,
        /// The form left a field empty.
        missing,

        /// What the form says under its fields.
        pub fn message(failure: Failure) []const u8 {
            return switch (failure) {
                .refused => "The homeserver refused this user and password.",
                .no_server => "No homeserver answers at this address.",
                .unavailable => "The homeserver cannot sign you in now. Try again later.",
                .missing => "Fill in the homeserver, the user and the password.",
            };
        }
    };
};

/// What a view asked of the source. Each names a room by its key, which
/// outlives any reordering, and a message by its event id.
pub const Request = union(enum) {
    /// `Client.login`. The model zeroes the password when the source
    /// answers, so the source reads it before then and keeps no copy.
    sign_in: struct { homeserver: []const u8, user: []const u8, password: []const u8 },
    sign_out,
    /// `Client.sendText`, with the transaction id of the local echo.
    send: struct { room: Room.Key, transaction_id: []const u8, body: []const u8, reply_to: ?[]const u8 },
    /// `Client.sendEvent` of an `m.replace`.
    edit: struct { room: Room.Key, event_id: []const u8, body: []const u8 },
    /// `Client.react`, or the redaction of the reaction when `is_on` is
    /// false.
    react: struct { room: Room.Key, event_id: []const u8, key: []const u8, is_on: bool },
    /// `Client.redact`
    redact: struct { room: Room.Key, event_id: []const u8 },
    /// `Client.paginateBack`
    paginate: struct { room: Room.Key },
    /// `Client.sendReadReceipt`
    read: struct { room: Room.Key, event_id: []const u8 },
    /// The typing notice, `PUT /rooms/{id}/typing/{user}`, which matrix-sdk
    /// lacks.
    typing: struct { room: Room.Key, is_typing: bool },
    /// `POST /rooms/{id}/leave`, which matrix-sdk lacks.
    leave: struct { room: Room.Key },
    /// `POST /join/{id}`, which matrix-sdk lacks.
    join: struct { room: Room.Key },
};

pub fn init(gpa: Allocator) Model {
    return .{ .gpa = gpa, .arena_state = .init(gpa) };
}

pub fn deinit(model: *Model) void {
    model.forgetPassword();
    for (model.rooms.items) |r| model.gpa.destroy(r);
    model.rooms.deinit(model.gpa);
    model.ids.deinit(model.gpa);
    model.joined.deinit(model.gpa);
    model.invites.deinit(model.gpa);
    model.requests.deinit(model.gpa);
    model.arena_state.deinit();
    model.* = undefined;
}

/// The allocator of everything the model keeps, which a source hands to
/// the calls of `Room` that grow a room.
pub fn arena(model: *Model) Allocator {
    return model.arena_state.allocator();
}

/// A copy of `bytes` that lives as long as the model.
pub fn keep(model: *Model, bytes: []const u8) Allocator.Error![]const u8 {
    return model.arena().dupe(u8, bytes);
}

/// Marks the model changed, so that the root view runs again.
pub fn touch(model: *Model) void {
    model.revision +%= 1;
}

/// The room with `key`, or null when it left.
pub fn room(model: *const Model, key: Room.Key) ?*Room {
    for (model.rooms.items) |r| {
        if (r.key == key) return r;
    }
    return null;
}

/// The room with `id`, or null.
pub fn roomById(model: *const Model, id: []const u8) ?*Room {
    return model.ids.get(id);
}

/// The id of the user signed in, or an empty string.
pub fn userId(model: *const Model) []const u8 {
    const session = model.session orelse return "";
    return session.user_id;
}

// What the views ask.

/// Asks the source to sign in. A form with an empty field fails at once,
/// and a sign-in that waits for its answer takes no other.
pub fn requestSignIn(model: *Model, homeserver: []const u8, user: []const u8, password: []const u8) Allocator.Error!void {
    if (model.sign_in.is_pending) return;
    model.touch();
    if (homeserver.len == 0 or user.len == 0 or password.len == 0) {
        model.sign_in.failure = .missing;
        return;
    }
    const kept = try model.gpa.dupe(u8, password);
    errdefer {
        std.crypto.secureZero(u8, kept);
        model.gpa.free(kept);
    }
    try model.queue(.{ .sign_in = .{ .homeserver = try model.keep(homeserver), .user = try model.keep(user), .password = kept } });
    model.password = kept;
    model.sign_in.is_pending = true;
    model.sign_in.failure = null;
}

/// Sends `body` to `r`, quoting the message with `reply_to`, and shows it
/// at once as being sent, as matrix-sdk's timeline holds a local echo.
pub fn sendText(model: *Model, r: *Room, body: []const u8, reply_to: ?[]const u8) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, body, " \n");
    if (trimmed.len == 0) return;
    var buffer: [32]u8 = undefined;
    const transaction_id = try model.keep(std.mem.print(&buffer, "txn{d}", .{model.next_transaction}) catch unreachable);
    model.next_transaction += 1;
    const kept = try model.keep(trimmed);
    _ = try r.append(model.arena(), .{
        .serial = 0,
        .event_id = transaction_id,
        .sender = model.userId(),
        .ts = r.latest_ts + 1,
        .content = .{ .text = .{ .body = kept } },
        .reply_to = reply_to,
        .send_state = .sending,
    });
    model.sortRooms(r);
    try model.queue(.{ .send = .{ .room = r.key, .transaction_id = transaction_id, .body = kept, .reply_to = reply_to } });
}

/// Replaces the body of the message at `index` of `r` with `body`, shown
/// at once.
pub fn editText(model: *Model, r: *Room, index: usize, body: []const u8) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, body, " \n");
    if (trimmed.len == 0) return;
    const kept = try model.keep(trimmed);
    r.edit(index, kept);
    model.touch();
    try model.queue(.{ .edit = .{ .room = r.key, .event_id = r.items.items[index].event_id, .body = kept } });
}

/// Gives the user's reaction `key` to the message at `index` of `r`, or
/// takes it back when the user had given it.
pub fn toggleReaction(model: *Model, r: *Room, index: usize, key: []const u8) Allocator.Error!void {
    const is_on = try r.toggleReaction(model.arena(), index, key, model.userId());
    model.touch();
    try model.queue(.{ .react = .{ .room = r.key, .event_id = r.items.items[index].event_id, .key = key, .is_on = is_on } });
}

/// Deletes the message at `index` of `r`, as a redaction does.
pub fn redact(model: *Model, r: *Room, index: usize) Allocator.Error!void {
    const event_id = r.items.items[index].event_id;
    r.redact(index);
    model.touch();
    try model.queue(.{ .redact = .{ .room = r.key, .event_id = event_id } });
}

/// Asks for a page of the messages before the first of `r`, unless one is
/// on its way or the room has none before.
pub fn paginate(model: *Model, r: *Room) Allocator.Error!void {
    if (r.is_paginating or !r.has_more) return;
    r.is_paginating = true;
    r.touch();
    model.touch();
    try model.queue(.{ .paginate = .{ .room = r.key } });
}

/// Says that the user read `r` up to its newest message: the unread counts
/// go, and the source sends the receipt.
pub fn markRead(model: *Model, r: *Room) Allocator.Error!void {
    const newest = r.latest() orelse return;
    if (r.notification_count == 0 and r.highlight_count == 0 and hasRead(r, newest, model.userId())) return;
    const event_id = newest.event_id;
    r.setUnread(0, 0);
    try r.setReceipt(model.arena(), model.userId(), event_id);
    model.touch();
    try model.queue(.{ .read = .{ .room = r.key, .event_id = event_id } });
}

fn hasRead(r: *const Room, item: *const Room.Item, user_id: []const u8) bool {
    _ = r;
    for (item.readers.items) |reader| {
        if (std.mem.eql(u8, reader, user_id)) return true;
    }
    return false;
}

/// Says whether the user is typing in `r`.
pub fn setTyping(model: *Model, r: *Room, is_typing: bool) Allocator.Error!void {
    try model.queue(.{ .typing = .{ .room = r.key, .is_typing = is_typing } });
}

/// Asks to leave `r`. The room goes when the source says the user left.
pub fn leave(model: *Model, r: *Room) Allocator.Error!void {
    try model.queue(.{ .leave = .{ .room = r.key } });
}

/// Accepts the invite to `r`.
pub fn join(model: *Model, r: *Room) Allocator.Error!void {
    try model.queue(.{ .join = .{ .room = r.key } });
}

/// Asks to sign out.
pub fn signOut(model: *Model) Allocator.Error!void {
    try model.queue(.sign_out);
}

fn queue(model: *Model, request: Request) Allocator.Error!void {
    try model.requests.append(model.gpa, request);
}

/// What the views asked since the last call, oldest first, which the
/// caller handles before its next call. The model keeps the strings they
/// name, and a sign-in's password until the source answers it.
pub fn takeRequests(model: *Model, buffer: *std.ArrayList(Request)) Allocator.Error!void {
    buffer.clearRetainingCapacity();
    try buffer.appendSlice(model.gpa, model.requests.items);
    model.requests.clearRetainingCapacity();
}

// What the source writes.

/// Signs the user in, as `Client.login` does once the server agrees, and
/// zeroes the password the request named.
pub fn finishSignIn(model: *Model, session: Session) void {
    model.forgetPassword();
    model.session = session;
    model.sign_in.is_pending = false;
    model.sign_in.failure = null;
    model.touch();
}

/// Says why the server refused to sign in, and zeroes the password the
/// request named.
pub fn refuseSignIn(model: *Model, failure: SignIn.Failure) void {
    model.forgetPassword();
    model.sign_in.is_pending = false;
    model.sign_in.failure = failure;
    model.touch();
}

/// Zeroes the password of the sign-in and frees it, which the source must
/// no longer read.
fn forgetPassword(model: *Model) void {
    const password = model.password orelse return;
    std.crypto.secureZero(u8, password);
    model.gpa.free(password);
    model.password = null;
}

/// Forgets the session and every room, as `Client.logout` does.
pub fn finishSignOut(model: *Model) void {
    for (model.rooms.items) |r| model.gpa.destroy(r);
    model.rooms.clearRetainingCapacity();
    model.joined.clearRetainingCapacity();
    model.invites.clearRetainingCapacity();
    model.ids.clearRetainingCapacity();
    model.session = null;
    model.touch();
}

/// What `addRoom` takes: the room's state as a sync's `state` and summary
/// give it.
pub const NewRoom = struct {
    id: []const u8,
    name: []const u8,
    membership: Room.Membership = .join,
    topic: ?[]const u8 = null,
    avatar: ?Room.Picture = null,
    is_direct: bool = false,
    encryption: ?[]const u8 = null,
    inviter: ?[]const u8 = null,
};

/// Adds a room the user joined or is invited to, as a sync's `joined` or
/// `invited` change brings one. The strings must outlive the model.
pub fn addRoom(model: *Model, new: NewRoom) Allocator.Error!*Room {
    try model.rooms.ensureUnusedCapacity(model.gpa, 1);
    try model.joined.ensureUnusedCapacity(model.gpa, 1);
    try model.invites.ensureUnusedCapacity(model.gpa, 1);
    try model.ids.ensureUnusedCapacity(model.gpa, 1);
    const r = try model.gpa.create(Room);
    r.* = .{
        .key = @fromBackingInt(model.next_key),
        .id = new.id,
        .name = new.name,
        .membership = new.membership,
        .topic = new.topic,
        .avatar = new.avatar,
        .is_direct = new.is_direct,
        .encryption = new.encryption,
        .inviter = new.inviter,
    };
    model.next_key += 1;
    model.rooms.appendAssumeCapacity(r);
    model.ids.putAssumeCapacity(r.id, r);
    switch (r.membership) {
        .join => model.joined.appendAssumeCapacity(r),
        .invite => model.invites.appendAssumeCapacity(r),
        .leave => {},
    }
    model.touch();
    return r;
}

/// Moves `r` among the joined rooms by its newest message, as a list that
/// shows the newest activity first keeps it. Only `r` moves, so the cost
/// is a search and a move.
pub fn sortRooms(model: *Model, r: *Room) void {
    const joined = model.joined.items;
    const from = std.mem.findScalar(*Room, joined, r) orelse return;
    var to = from;
    while (to > 0 and joined[to - 1].latest_ts < r.latest_ts) to -= 1;
    while (to + 1 < joined.len and joined[to + 1].latest_ts > r.latest_ts) to += 1;
    if (to < from) {
        std.mem.copyBackwards(*Room, joined[to + 1 .. from + 1], joined[to..from]);
    } else if (to > from) {
        std.mem.copyForwards(*Room, joined[from..to], joined[from + 1 .. to + 1]);
    }
    joined[to] = r;
    model.touch();
}

/// Sets the user's membership of `r`: a room the user joined moves from
/// the invites to the list, and one the user left goes.
pub fn setMembership(model: *Model, r: *Room, membership: Room.Membership) Allocator.Error!void {
    removeFrom(&model.joined, r);
    removeFrom(&model.invites, r);
    r.membership = membership;
    r.touch();
    model.touch();
    switch (membership) {
        .join => {
            try model.joined.insert(model.gpa, 0, r);
            model.sortRooms(r);
        },
        .invite => try model.invites.append(model.gpa, r),
        .leave => {
            removeFrom(&model.rooms, r);
            _ = model.ids.remove(r.id);
            model.gpa.destroy(r);
        },
    }
}

fn removeFrom(list: *std.ArrayList(*Room), r: *Room) void {
    const at = std.mem.findScalar(*Room, list.items, r) orelse return;
    _ = list.orderedRemove(at);
}

/// Says that the server accepted the message that `r` sends as
/// `transaction_id`, gave it `event_id` and stamped it `ts`, as the remote
/// echo of a sync does.
pub fn confirmSent(model: *Model, r: *Room, transaction_id: []const u8, event_id: []const u8, ts: i64) void {
    const index = r.findItem(transaction_id) orelse return;
    const item = &r.items.items[index];
    item.event_id = event_id;
    item.send_state = .remote;
    item.ts = ts;
    r.latest_ts = @max(r.latest_ts, ts);
    r.touchItem(index);
    model.sortRooms(r);
}

/// Says that the message that `r` sends as `transaction_id` could not be
/// sent, as matrix-sdk's timeline marks it `failed`.
pub fn failSent(model: *Model, r: *Room, transaction_id: []const u8) void {
    const index = r.findItem(transaction_id) orelse return;
    r.items.items[index].send_state = .failed;
    r.touchItem(index);
    model.touch();
}

const testing = std.testing;

test "a message sent shows at once and asks the source to send it" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    model.finishSignIn(.{ .homeserver = "https://example.org", .user_id = "@me:example.org", .device_id = "D", .display_name = "Me" });
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    try model.sendText(r, "  hello  \n", null);
    try testing.expectEqual(1, r.items.items.len);
    try testing.expectEqual(Room.SendState.sending, r.items.items[0].send_state);
    try testing.expectEqualStrings("hello", r.items.items[0].body().?);
    var requests: std.ArrayList(Request) = .empty;
    defer requests.deinit(testing.allocator);
    try model.takeRequests(&requests);
    try testing.expectEqual(1, requests.items.len);
    try testing.expectEqualStrings("hello", requests.items[0].send.body);
    model.confirmSent(r, requests.items[0].send.transaction_id, "$sent", 7);
    try testing.expectEqual(Room.SendState.remote, r.items.items[0].send_state);
    try testing.expectEqualStrings("$sent", r.items.items[0].event_id);
    try model.takeRequests(&requests);
    try testing.expectEqual(0, requests.items.len);
}

test "a room with a newer message moves to the top of the list" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const a = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    const b = try model.addRoom(.{ .id = "!b:example.org", .name = "B" });
    const c = try model.addRoom(.{ .id = "!c:example.org", .name = "C" });
    a.latest_ts = 30;
    b.latest_ts = 20;
    c.latest_ts = 10;
    c.latest_ts = 40;
    model.sortRooms(c);
    try testing.expectEqualSlices(*Room, &.{ c, a, b }, model.joined.items);
    a.latest_ts = 5;
    model.sortRooms(a);
    try testing.expectEqualSlices(*Room, &.{ c, b, a }, model.joined.items);
}

test "the password of a sign-in is forgotten once the source answers" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    try model.requestSignIn("https://example.org", "me", "secret");
    // A second sign-in waits for the answer to the first.
    try model.requestSignIn("https://example.org", "me", "other");
    var requests: std.ArrayList(Request) = .empty;
    defer requests.deinit(testing.allocator);
    try model.takeRequests(&requests);
    try testing.expectEqual(1, requests.items.len);
    try testing.expectEqualStrings("secret", requests.items[0].sign_in.password);
    try testing.expectEqualStrings("secret", model.password.?);

    model.refuseSignIn(.refused);
    try testing.expectEqual(null, model.password);
    try model.requestSignIn("https://example.org", "me", "better");
    try testing.expectEqualStrings("better", model.password.?);
    model.finishSignIn(.{ .homeserver = "https://example.org", .user_id = "@me:example.org", .device_id = "D", .display_name = "Me" });
    try testing.expectEqual(null, model.password);
}

test "an empty field fails the sign-in at once, and asks nothing" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    try model.requestSignIn("https://example.org", "", "secret");
    try testing.expectEqual(SignIn.Failure.missing, model.sign_in.failure.?);
    try testing.expectEqual(0, model.requests.items.len);
}

test "an invite joined moves to the list, and a room left goes" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A", .membership = .invite });
    try testing.expectEqual(1, model.invites.items.len);
    try model.setMembership(r, .join);
    try testing.expectEqual(0, model.invites.items.len);
    try testing.expectEqualSlices(*Room, &.{r}, model.joined.items);
    try model.setMembership(r, .leave);
    try testing.expectEqual(0, model.joined.items.len);
    try testing.expectEqual(0, model.rooms.items.len);
}
