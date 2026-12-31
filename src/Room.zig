//! A room as the app shows it: its state, members, typing, receipts, unread
//! counts, and its timeline, oldest first, with edits, reactions, replies
//! and redactions folded into the messages they change. Only the calls of
//! `Model` and of a room change one, and each moves `revision`. Its strings
//! live in the model's arena.

const Room = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const media = @import("media.zig");
const Trust = @import("Trust.zig");
const Formatted = @import("Formatted.zig");
const Pack = @import("Pack.zig");
const Draft = @import("Draft.zig");

/// Names a room for as long as the program runs, so that a view or an
/// action can name it while rooms come and go and the list reorders.
pub const Key = enum(u32) { _ };

key: Key,
/// The room's id, such as `!abc:example.org`.
id: []const u8,
membership: Membership = .join,
/// The name the room shows: `m.room.name`, or the names of the other
/// members (the summary's heroes) for a room with none.
name: []const u8,
/// `m.room.topic`
topic: ?[]const u8 = null,
/// `m.room.avatar`, decoded.
avatar: ?Picture = null,
/// Whether the room is a direct chat (`m.direct` of the account data).
is_direct: bool = false,
/// The algorithm of `m.room.encryption`, null while the room is not
/// encrypted.
encryption: ?[]const u8 = null,
members: std.ArrayList(Member) = .empty,
joined_member_count: u32 = 0,
invited_member_count: u32 = 0,
/// The server's unread counts, from the sync's `unread_notifications`.
notification_count: u32 = 0,
highlight_count: u32 = 0,
/// The others typing now, by user id. The account is never among them.
typing: std.ArrayList([]const u8) = .empty,
/// Who invited the user, for an invite, with the name their profile gives,
/// since the invite's state need not hold their member event.
inviter: ?Member = null,
/// What the account may do in the room, as its power levels allow.
allowed: Allowed = .{},
/// The room's image packs. `Model.packsFor` gives all that its messages may
/// take emoticons from.
packs: []const Pack = &.{},
/// The id of the space the room belongs to first, its canonical parent,
/// whether the user is in it or not.
space: ?[]const u8 = null,
/// The messages the app holds, oldest first.
items: std.ArrayList(Item) = .empty,
/// How many messages were put in front of the first one since the room
/// came, by paging back. A timeline that shows the room compares it with
/// the count it last showed to keep its place.
front: u32 = 0,
/// How many messages the user sent from here since the room came. A
/// timeline that shows the room compares it with the count it last showed
/// to bring each of them into view.
sent: u32 = 0,
/// Whether the server holds messages before the first one here.
has_more: bool = true,
/// Whether a page of older messages is on its way.
is_paginating: bool = false,
/// The time of the newest message, in milliseconds since the epoch, which
/// orders the room list.
latest_ts: i64 = 0,
/// What the user left unsent when the program last ran, until the composer
/// takes it.
draft: ?Draft = null,
/// Moves with every change of the room.
revision: u64 = 0,
next_serial: u64 = 0,

pub const Membership = enum(u8) { join, invite, leave };

/// What the account may do in a room, as its power levels allow each
/// action. The defaults are what the specification's default levels allow a
/// member at level 0.
pub const Allowed = struct {
    /// Inviting someone.
    invite: bool = true,
    /// Sending a message (`m.room.message`).
    send: bool = true,
    /// Sending a sticker (`m.sticker`).
    send_sticker: bool = true,
    /// Reacting to a message (`m.reaction`).
    react: bool = true,
    /// Deleting the account's own messages.
    redact_own: bool = true,
    /// Deleting the messages of others.
    redact_other: bool = false,
    /// Making and changing image packs, by the event that holds them.
    edit_packs: std.EnumSet(Pack.Event) = .empty,
};

/// One member: who it is and how far it may act, from `m.room.member` and
/// `m.room.power_levels`.
pub const Member = struct {
    user_id: []const u8,
    display_name: []const u8,
    avatar: ?Picture = null,
    power_level: i32 = 0,
    membership: Membership = .join,

    /// What the members panel says beside the name.
    pub fn role(m: Member) ?[]const u8 {
        if (m.power_level >= 100) return "Admin";
        if (m.power_level >= 50) return "Moderator";
        return null;
    }
};

/// A picture's file, which a view hands to `zui.Ui.image`, and its size,
/// so that a view lays it out before it decodes. The demo holds the bytes,
/// and a picture on the server, such as an avatar, names where it is in
/// `source`, and a view asks the media cache for its bytes.
pub const Picture = struct {
    bytes: []const u8 = "",
    source: ?media.Source = null,
    /// Zero when the server says no size, as of an avatar.
    width: u32,
    height: u32,
};

/// How far this client's own message has come.
pub const SendState = enum(u8) {
    /// The event came from the server.
    remote,
    /// The client is sending it.
    sending,
    /// The server accepted it, and its echo has not come yet.
    sent,
    /// The server refused it, or it could not be sent.
    failed,
};

/// One message of the timeline, with its relations folded in.
pub const Item = struct {
    /// Tells the item from every other of its room for as long as the room
    /// lives, whatever moves in front of it, so that a view of it keeps its
    /// identity.
    serial: u64,
    /// The event's id, or the transaction id while it is being sent.
    event_id: []const u8,
    sender: []const u8,
    /// `origin_server_ts`, in milliseconds since the epoch.
    ts: i64,
    content: Content,
    /// The event a reply quotes (`m.in_reply_to`).
    reply_to: ?[]const u8 = null,
    /// Whether an `m.replace` changed it.
    is_edited: bool = false,
    reactions: std.ArrayList(Reaction) = .empty,
    /// The users whose latest read receipt is this message.
    readers: std.ArrayList([]const u8) = .empty,
    send_state: SendState = .remote,
    /// How far the device that sent it is trusted, for a message that came
    /// encrypted, and null for one that came in the clear or that the
    /// account sent from a device matrix-sdk does not name.
    sender_trust: ?Trust.SenderTrust = null,
    /// Whether it was the oldest item the room held when a page of older
    /// ones came in front of it. A message after the page goes on no group
    /// of the page's, so that its row keeps the height it had.
    is_page_start: bool = false,
    /// Moves with every change of the item.
    revision: u64 = 0,

    /// The text of the item, or null for one with none.
    pub fn body(item: Item) ?[]const u8 {
        return switch (item.content) {
            .text, .emote, .notice => |text| text.body,
            .image => |image| image.caption,
            .file, .video, .audio => |attachment| attachment.caption,
            .sticker, .membership, .redacted, .unreadable => null,
        };
    }

    /// The item's text without markup, or null for one with none. A
    /// formatted text is written into `buffer` and cut where it fills.
    pub fn plainText(item: Item, buffer: []u8) ?[]const u8 {
        switch (item.content) {
            .text, .emote, .notice => |text| {
                const tree = text.formatted orelse return text.body;
                var w: std.Io.Writer = .fixed(buffer);
                tree.writePlain(&w, .{}) catch {};
                return wholeCharacters(w.buffered());
            },
            else => return item.body(),
        }
    }

    /// What the item says in a line, as a preview shows it: the first line
    /// of its plain text, or what it holds. `buffer` is as `plainText` takes it.
    pub fn summary(item: Item, buffer: []u8) []const u8 {
        const text = item.plainText(buffer) orelse "";
        const first_line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
        return switch (item.content) {
            .text, .emote, .notice => first_line,
            .image => "sent a picture",
            .sticker => "sent a sticker",
            .file => "sent a file",
            .video => "sent a video",
            .audio => "sent a sound",
            .membership => |change| change.phrase(),
            .redacted => "deleted a message",
            .unreadable => "sent an encrypted message",
        };
    }

    /// Whether the item is text the account may edit: no file.
    pub fn isText(item: Item) bool {
        return switch (item.content) {
            .text, .emote, .notice => true,
            .image, .sticker, .file, .video, .audio, .membership, .redacted, .unreadable => false,
        };
    }

    /// Whether the item carries a file: a picture, a video, a sound or
    /// another.
    pub fn hasFile(item: Item) bool {
        return switch (item.content) {
            .image, .sticker, .file, .video, .audio => true,
            .text, .emote, .notice, .membership, .redacted, .unreadable => false,
        };
    }

    /// Whether the item is a message a person wrote, which groups with its
    /// neighbours and has a menu.
    pub fn isMessage(item: Item) bool {
        return switch (item.content) {
            .text, .emote, .notice, .image, .sticker, .file, .video, .audio, .unreadable => true,
            .membership, .redacted => false,
        };
    }
};

/// `bytes` less a character that a full buffer cut short at its end.
pub fn wholeCharacters(bytes: []const u8) []const u8 {
    var start = bytes.len;
    while (start > 0 and start > bytes.len -| 4) {
        start -= 1;
        const length = std.unicode.utf8ByteSequenceLength(bytes[start]) catch continue;
        return if (start + length <= bytes.len) bytes else bytes[0..start];
    }
    return bytes;
}

test wholeCharacters {
    try std.testing.expectEqualStrings("ab", wholeCharacters("ab"));
    try std.testing.expectEqualStrings("a😀", wholeCharacters("a😀"));
    try std.testing.expectEqualStrings("a", wholeCharacters("a\xf0\x9f\x98"));
    try std.testing.expectEqualStrings("aé", wholeCharacters("aé"));
}

/// What an item shows, by its `msgtype` or its event type.
pub const Content = union(enum) {
    text: Text,
    emote: Text,
    notice: Text,
    image: Image,
    /// `m.sticker`, a picture that says something on its own.
    sticker: Sticker,
    /// `m.file`, which the user saves.
    file: media.Attachment,
    /// `m.video`, which plays in the timeline.
    video: media.Attachment,
    /// `m.audio`, which plays as a video with no picture does.
    audio: media.Attachment,
    /// An `m.room.member` event: someone joined, left or was invited.
    membership: MembershipChange,
    /// A message a redaction emptied.
    redacted,
    /// An encrypted message that this device cannot read, and why.
    unreadable: Unreadable,

    /// Why this device cannot read an encrypted message.
    pub const Unreadable = union(enum) {
        /// Its room key never came, and it is older than this device: its
        /// sender shared the key only with the devices the account had
        /// then.
        before_device,
        /// Its room key has not come yet, and may still.
        missing_key,
        /// This device holds its room key only from a later message on,
        /// which cannot open it. An older copy, from the key backup or
        /// another device, can.
        later_key,
        /// The sender's device chose not to share the room key with this
        /// one.
        withheld: Withheld,
        /// It names an algorithm that the client does not decrypt.
        unknown_algorithm,
        /// It is damaged, or not what it claims to be.
        bad,

        /// Why a sender's device withheld a room key, by the codes of the
        /// specification, and `other` for one it does not name.
        pub const Withheld = enum { blacklisted, unverified, unauthorised, unavailable, no_olm, other };

        /// Whether a key that comes later, from the backup or another
        /// device, may still open it.
        pub fn isOpenable(unreadable: Unreadable) bool {
            return switch (unreadable) {
                .before_device, .missing_key, .later_key => true,
                .withheld, .unknown_algorithm, .bad => false,
            };
        }
    };

    pub const Text = struct {
        /// The text as a client that knows no formatting shows it, which
        /// for a message the user wrote is its Markdown.
        body: []const u8,
        /// How it is formatted, from the message's `formatted_body`, or
        /// null for text that shows as its body.
        formatted: ?Formatted = null,
        /// A BCP 47 tag of the text's language, for the forms of Han, or
        /// null for none. Matrix events carry none, so only the demo gives
        /// one, and zui guesses the rest.
        language: ?[]const u8 = null,
    };

    pub const Image = struct {
        caption: ?[]const u8 = null,
        /// What the timeline shows: the picture, or its thumbnail.
        picture: Picture,
        /// The file as the server holds it, which the viewer shows whole,
        /// or null for a picture the demo drew, which is whole.
        file: ?media.Attachment = null,

        /// The name of its file, which stands for it in words.
        pub fn name(image: Image) []const u8 {
            return if (image.file) |file| file.name else "Picture";
        }
    };

    pub const Sticker = struct {
        /// What it shows, in words.
        body: []const u8,
        picture: Picture,
        /// The JSON of the event's `info`, for one that this client sends.
        info: []const u8 = "{}",
    };

    pub const MembershipChange = struct {
        change: enum { joined, left, invited },
        /// The member it is about, when another than the sender.
        target: ?[]const u8 = null,
        /// The display name the member had at the change, which names a
        /// member who has since left and so is no longer listed.
        name: ?[]const u8 = null,

        /// What happened, as the words after the member's name.
        pub fn phrase(change: MembershipChange) []const u8 {
            return switch (change.change) {
                .joined => "joined the room",
                .left => "left the room",
                .invited => "was invited",
            };
        }
    };
};

/// One key of reaction under a message, and who reacted with it.
pub const Reaction = struct {
    key: []const u8,
    senders: std.ArrayList([]const u8) = .empty,
};

/// The member with `user_id`, or null.
pub fn member(room: *const Room, user_id: []const u8) ?*const Member {
    for (room.members.items) |*m| {
        if (std.mem.eql(u8, m.user_id, user_id)) return m;
    }
    return null;
}

/// The name a user shows under in this room: the member's display name,
/// or the user id.
pub fn displayName(room: *const Room, user_id: []const u8) []const u8 {
    const m = room.member(user_id) orelse return user_id;
    return m.display_name;
}

/// The name of the member a membership change of `sender` is about: the
/// name they show under now, or, for a member no longer listed, the name
/// they had at the change.
pub fn changedName(room: *const Room, sender: []const u8, change: Content.MembershipChange) []const u8 {
    const user_id = change.target orelse sender;
    if (room.member(user_id)) |m| return m.display_name;
    return change.name orelse user_id;
}

/// The place of the item with `event_id`, looked for from the newest,
/// where receipts and relations mostly land.
pub fn findItem(room: *const Room, event_id: []const u8) ?usize {
    var i = room.items.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, room.items.items[i].event_id, event_id)) return i;
    }
    return null;
}

/// The place of the item whose serial is `serial`. Serials grow from the
/// oldest item to the newest, so a binary search finds it.
pub fn findSerial(room: *const Room, serial: u64) ?usize {
    return std.sort.binarySearch(Item, room.items.items, serial, orderSerial);
}

fn orderSerial(serial: u64, item: Item) std.math.Order {
    return std.math.order(serial, item.serial);
}

/// The newest item, or null for an empty timeline.
pub fn latest(room: *const Room) ?*const Item {
    if (room.items.items.len == 0) return null;
    return &room.items.items[room.items.items.len - 1];
}

/// Marks the room changed, so that every view of it runs again.
pub fn touch(room: *Room) void {
    room.revision +%= 1;
}

/// Marks the item at `index` changed, and the room with it.
pub fn touchItem(room: *Room, index: usize) void {
    room.items.items[index].revision +%= 1;
    room.touch();
}

/// Marks the item at `index` changed in what it says, and with it every
/// reply that quotes it.
pub fn touchContent(room: *Room, index: usize) void {
    const quoted = room.items.items[index].event_id;
    for (room.items.items[index + 1 ..]) |*item| {
        if (item.reply_to) |id| if (std.mem.eql(u8, id, quoted)) {
            item.revision +%= 1;
        };
    }
    room.touchItem(index);
}

/// Adds `item` after the newest, taking the next serial, as a sync's
/// timeline appends. Returns its place.
pub fn append(room: *Room, arena: Allocator, item: Item) Allocator.Error!usize {
    var added = item;
    added.serial = room.next_serial;
    room.next_serial += 1;
    try room.items.append(arena, added);
    if (added.send_state == .sending) room.sent +%= 1;
    room.latest_ts = @max(room.latest_ts, item.ts);
    room.touch();
    return room.items.items.len - 1;
}

/// Puts `older`, oldest first, in front of the first item, as a page of
/// `paginateBack` does, and counts them in `front`. Their serials come
/// before every serial the room gave out.
pub fn prepend(room: *Room, arena: Allocator, older: []const Item) Allocator.Error!void {
    if (room.items.items.len != 0) room.items.items[0].is_page_start = true;
    try room.items.insertSlice(arena, 0, older);
    const first_serial = std.math.maxInt(u64) / 2 - (@as(u64, room.front) + older.len);
    for (room.items.items[0..older.len], 0..) |*item, i| item.serial = first_serial + i;
    room.front += @intCast(older.len);
    room.touch();
}

/// Drops every item, as a sync that skipped events does: the server left a
/// gap, and paging back fills it. `front` keeps its count, which only grows.
pub fn reset(room: *Room) void {
    room.items.clearRetainingCapacity();
    room.has_more = true;
    room.touch();
}

/// Sets where `user_id` has read to: the item with `event_id`. A receipt for
/// an item the room does not hold moves nothing.
pub fn setReceipt(room: *Room, arena: Allocator, user_id: []const u8, event_id: []const u8) Allocator.Error!void {
    const to = room.findItem(event_id) orelse return;
    var i = room.items.items.len;
    while (i > 0) {
        i -= 1;
        const readers = &room.items.items[i].readers;
        for (readers.items, 0..) |reader, at| {
            if (!std.mem.eql(u8, reader, user_id)) continue;
            if (i == to) return;
            _ = readers.orderedRemove(at);
            room.touchItem(i);
            break;
        } else continue;
        break;
    }
    try room.items.items[to].readers.append(arena, user_id);
    room.touchItem(to);
}

/// Adds the reaction `key` of `sender` under the item at `index`, or takes
/// it away when the sender had it, as a reaction and its redaction do.
/// Returns whether the sender now has it.
pub fn toggleReaction(room: *Room, arena: Allocator, index: usize, key: []const u8, sender: []const u8) Allocator.Error!bool {
    const item = &room.items.items[index];
    defer room.touchItem(index);
    for (item.reactions.items, 0..) |*reaction, at| {
        if (!std.mem.eql(u8, reaction.key, key)) continue;
        for (reaction.senders.items, 0..) |s, place| {
            if (!std.mem.eql(u8, s, sender)) continue;
            _ = reaction.senders.orderedRemove(place);
            if (reaction.senders.items.len == 0) _ = item.reactions.orderedRemove(at);
            return false;
        }
        try reaction.senders.append(arena, sender);
        return true;
    }
    var reaction: Reaction = .{ .key = key };
    try reaction.senders.append(arena, sender);
    try item.reactions.append(arena, reaction);
    return true;
}

/// Whether `sender` reacted with `key` to the item at `index`.
pub fn hasReaction(room: *const Room, index: usize, key: []const u8, sender: []const u8) bool {
    for (room.items.items[index].reactions.items) |reaction| {
        if (!std.mem.eql(u8, reaction.key, key)) continue;
        for (reaction.senders.items) |s| {
            if (std.mem.eql(u8, s, sender)) return true;
        }
    }
    return false;
}

/// Replaces the body of the item at `index`, and how a text is formatted,
/// as an `m.replace` does.
pub fn edit(room: *Room, index: usize, body: []const u8, formatted: ?Formatted) void {
    const item = &room.items.items[index];
    switch (item.content) {
        .text, .emote, .notice => |*text| {
            text.body = body;
            text.formatted = formatted;
        },
        .image => |*image| image.caption = body,
        .file, .video, .audio => |*attachment| attachment.caption = body,
        .sticker, .membership, .redacted, .unreadable => return,
    }
    item.is_edited = true;
    room.touchContent(index);
}

/// Empties the item at `index`, as a redaction does.
pub fn redact(room: *Room, index: usize) void {
    const item = &room.items.items[index];
    item.content = .redacted;
    item.reactions = .empty;
    item.is_edited = false;
    room.touchContent(index);
}

/// Sets who is typing, from an `m.typing` of the sync.
pub fn setTyping(room: *Room, arena: Allocator, user_ids: []const []const u8) Allocator.Error!void {
    room.typing.clearRetainingCapacity();
    try room.typing.appendSlice(arena, user_ids);
    room.touch();
}

/// Sets the unread counts, from the sync's `unread_notifications`.
pub fn setUnread(room: *Room, notifications: u32, highlights: u32) void {
    if (room.notification_count == notifications and room.highlight_count == highlights) return;
    room.notification_count = notifications;
    room.highlight_count = highlights;
    room.touch();
}

/// The words a list shows for who is typing: "Ada is typing…", "Ada and
/// Grace are typing…", or "3 people are typing…". Null when nobody is.
pub fn typingText(room: *const Room, buffer: []u8) ?[]const u8 {
    const typing = room.typing.items;
    return switch (typing.len) {
        0 => null,
        1 => std.mem.print(buffer, "{s} is typing…", .{room.displayName(typing[0])}) catch null,
        2 => std.mem.print(buffer, "{s} and {s} are typing…", .{ room.displayName(typing[0]), room.displayName(typing[1]) }) catch null,
        else => std.mem.print(buffer, "{d} people are typing…", .{typing.len}) catch null,
    };
}

const testing = std.testing;

fn testItem(event_id: []const u8, sender: []const u8, ts: i64, body: []const u8) Item {
    return .{ .serial = 0, .event_id = event_id, .sender = sender, .ts = ts, .content = .{ .text = .{ .body = body } } };
}

test "a page put in front keeps the serials of the items that were there" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var room: Room = .{ .key = @fromBackingInt(0), .id = "!a:example.org", .name = "A" };
    _ = try room.append(arena, testItem("$3", "@ada:example.org", 3, "three"));
    const serial = room.items.items[0].serial;
    try room.prepend(arena, &.{ testItem("$1", "@ada:example.org", 1, "one"), testItem("$2", "@ada:example.org", 2, "two") });
    try testing.expectEqual(2, room.front);
    try testing.expectEqualStrings("$1", room.items.items[0].event_id);
    try testing.expectEqual(serial, room.items.items[2].serial);
    try testing.expect(room.items.items[0].serial < room.items.items[1].serial);
    try testing.expect(room.items.items[1].serial != serial);
}

test "a receipt moves its reader from the message it left" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var room: Room = .{ .key = @fromBackingInt(0), .id = "!a:example.org", .name = "A" };
    _ = try room.append(arena, testItem("$1", "@ada:example.org", 1, "one"));
    _ = try room.append(arena, testItem("$2", "@ada:example.org", 2, "two"));
    try room.setReceipt(arena, "@grace:example.org", "$1");
    try room.setReceipt(arena, "@grace:example.org", "$2");
    try testing.expectEqual(0, room.items.items[0].readers.items.len);
    try testing.expectEqualStrings("@grace:example.org", room.items.items[1].readers.items[0]);
}

test "a second reaction of one sender takes the first away" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var room: Room = .{ .key = @fromBackingInt(0), .id = "!a:example.org", .name = "A" };
    _ = try room.append(arena, testItem("$1", "@ada:example.org", 1, "one"));
    try testing.expect(try room.toggleReaction(arena, 0, "👍", "@me:example.org"));
    try testing.expect(room.hasReaction(0, "👍", "@me:example.org"));
    try testing.expect(!try room.toggleReaction(arena, 0, "👍", "@me:example.org"));
    try testing.expectEqual(0, room.items.items[0].reactions.items.len);
}

test "an edit and a deletion mark the replies that quote the message, and no other item" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var room: Room = .{ .key = @fromBackingInt(0), .id = "!a:example.org", .name = "A" };
    var reply = testItem("$3", "@grace:example.org", 3, "three");
    reply.reply_to = "$1";
    _ = try room.append(arena, testItem("$1", "@ada:example.org", 1, "one"));
    _ = try room.append(arena, testItem("$2", "@ada:example.org", 2, "two"));
    _ = try room.append(arena, reply);
    const before = room.items.items[1].revision;

    var told = room.items.items[2].revision;
    room.edit(0, "uno", null);
    try testing.expect(room.items.items[2].revision != told);
    told = room.items.items[2].revision;
    room.redact(0);
    try testing.expect(room.items.items[2].revision != told);
    try testing.expectEqual(before, room.items.items[1].revision);
}
