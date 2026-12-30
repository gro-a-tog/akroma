//! The app's state, which every view reads: the session, the rooms, and what
//! the views asked of the source. Views change it through the calls under
//! "What the views ask", which queue a `Request`; the source answers through
//! the calls under "What the source writes". The model owns every string in
//! one arena, and `revision` moves with every change.

const Model = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Room = @import("Room.zig");
pub const Formatted = @import("Formatted.zig");
pub const Pack = @import("Pack.zig");
pub const Draft = @import("Draft.zig");
const Emoticon = Formatted.markdown.Emoticon;
// The model's field `media` holds the cache, so the parts of the media
// namespace come by their own names.
const Attachment = @import("media.zig").Attachment;
const Cache = @import("media.zig").Cache;
const sniff = @import("media.zig").sniff;
pub const Trust = @import("Trust.zig");

gpa: Allocator,
/// Holds every string, picture and list the model keeps.
arena_state: std.heap.ArenaAllocator,
sign_in: SignIn = .{},
/// The password of the sign-in the source has yet to answer, which its
/// request names. It lives apart from the arena, in `gpa`, so that the
/// model can zero it and free it as soon as the source answers.
password: ?[]u8 = null,
session: ?Session = null,
/// The form that makes a room, and the one that invites someone, while
/// the source answers them.
creating: Form = .{},
inviting: Form = .{},
/// The room the source made at the user's word, which the shell shows
/// once and takes with `takeCreated`.
created: ?Room.Key = null,
/// Every room the user is in or is invited to, in the order they came.
/// The model owns each.
rooms: std.ArrayList(*Room) = .empty,
/// The same rooms by id.
ids: std.hash_map.String(*Room) = .empty,
/// The joined rooms, the newest activity first, which the room list
/// shows. `sortRooms` keeps the order.
joined: std.ArrayList(*Room) = .empty,
/// The rooms the user is invited to, which the list shows apart.
invites: std.ArrayList(*Room) = .empty,
/// What the views asked of the source, oldest first.
requests: std.ArrayList(Request) = .empty,
/// The drafts that changed since the source took them, each as its JSON, or
/// null for one that is gone.
drafts: std.array_hash_map.Auto(Room.Key, ?[]u8) = .empty,
/// The files the account sends, while they go up or after they failed.
uploads: std.ArrayList(Upload) = .empty,
/// The messages that raised their room's unread count as they came,
/// oldest first, which the program takes to notify of them.
alerts: std.ArrayList(Alert) = .empty,
/// The media the views fetch from the server, which the program owns and
/// a source's fetcher fills. Null where nothing fetches, as in the tests
/// of the views.
media: ?*Cache = null,
/// The account's security, the verifications, and whom it trusts.
trust: Trust = .{},
/// The image packs that the account uses in every room.
packs: []const Pack = &.{},
/// The pack that the user saves or deletes, while the source answers.
saving: PackSave = .{},
/// Moves when the packs of the account or of a room change.
packs_revision: u64 = 0,
/// Moves with every change of the model.
revision: u64 = 0,
next_key: u32 = 0,
next_transaction: u32 = 0,

/// A message that came while the program listened and raised its room's
/// unread count, by the server's push rules.
pub const Alert = struct {
    room: Room.Key,
    /// The message's `Room.Item.serial`, which finds it while it is there.
    serial: u64,
    /// Whether it raised the count of highlights too, as a mention does.
    is_highlight: bool,
};

/// Who is signed in.
pub const Session = struct {
    homeserver: []const u8,
    user_id: []const u8,
    device_id: []const u8,
    display_name: []const u8,
    /// The account's avatar, as its profile gives it.
    avatar: ?Room.Picture = null,
    /// Why the messages saved on this computer are in plain text, if they
    /// are. The next start tries again to encrypt them.
    plain_store: ?PlainStore = null,

    pub const PlainStore = enum {
        /// Their file is damaged.
        damaged,
        /// The disk has no room for the encrypted copy of their file.
        no_space,
    };
};

/// A file the account sends, from when the user chose it until the server
/// took its message, by the transaction id of the message.
pub const Upload = struct {
    room: Room.Key,
    transaction_id: []const u8,
    path: []const u8,
    /// How many bytes went up, of how many.
    sent: u64 = 0,
    size: u64 = 0,
};

pub const SignIn = struct {
    is_pending: bool = false,
    /// Whether the source opens the account that was signed in when the
    /// program last ran, which the window shows in place of the form.
    is_restoring: bool = false,
    /// Whether the store of that account is encrypted first, since an older
    /// version kept it in plain text, which takes seconds when it is large.
    is_encrypting: bool = false,
    /// Why that account did not open, while it stays on this computer. The
    /// form says so, since a sign-in replaces it.
    unopened: ?Unopened = null,
    /// Whether another Akroma has the accounts open, which the window says
    /// in place of the form.
    is_in_use: bool = false,
    failure: ?Failure = null,
    /// A line the form shows under its button, which the source chooses:
    /// the demo says which account it signs in.
    hint: ?[]const u8 = null,

    pub const Unopened = enum {
        /// The desktop does not give the account's key.
        no_key,
        /// The disk has no room for what opening the store writes.
        no_space,
        /// Another program has the store open.
        in_use,
        /// The store is damaged, or its key is another.
        unreadable,

        /// What the form says over its fields, before what a sign-in does.
        pub fn message(unopened: Unopened) []const u8 {
            return switch (unopened) {
                .no_key => "The desktop's keyring did not give the key of your account on this computer.",
                .no_space => "The disk is too full to open your account on this computer.",
                .in_use => "Another program, perhaps a second Akroma, has your account on this computer open.",
                .unreadable => "Your account on this computer did not open.",
            };
        }
    };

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

/// The state of a small form that asks the source for one thing at a time.
pub const Form = struct {
    is_pending: bool = false,
    failure: ?Failure = null,

    pub const Failure = enum {
        /// What the user wrote is no user id.
        invalid_user,
        /// The homeserver refused, as `M_FORBIDDEN`.
        refused,
        /// The homeserver knows no such user, as `M_NOT_FOUND`.
        not_found,
        /// The homeserver failed, asked the client to wait, or did not
        /// answer.
        unavailable,

        /// What the form says under its field.
        pub fn message(failure: Failure) []const u8 {
            return switch (failure) {
                .invalid_user => "Write the address as @name:example.org.",
                .refused => "The homeserver refused.",
                .not_found => "The homeserver knows no such user.",
                .unavailable => "The homeserver cannot do this now. Try again later.",
            };
        }
    };
};

/// The change of a pack that the user asked for, one at a time. The pictures
/// go to the server first, one by one, and then the pack that names them.
pub const PackSave = struct {
    is_pending: bool = false,
    failure: ?Pack.Failure = null,
    /// The number of the picture that would not go up, where that is why it
    /// failed.
    failed_picture: ?u32 = null,
    /// How many changes the server took, which a view compares with the
    /// count it knew to see that its own went through.
    done: u32 = 0,
    save: Save = .{},
    /// The pictures that went up, by the number that `Pack.Edit.Added`
    /// gives each. They stay after a save that failed, so that the next one
    /// sends only the rest.
    uploaded: std.hash_map.Auto(u32, Pack.Edit.Uploaded) = .empty,

    pub const Save = struct {
        /// Where the pack goes. The source gives a new one its state key,
        /// which this has once the server took it.
        place: Pack.Place = .{},
        is_new: bool = false,
        edit: Pack.Edit = .{},
        /// Whether a new pack goes to every room.
        is_everywhere: bool = false,
    };

    /// How many of the pictures it adds the server holds, of how many.
    pub fn progress(saving: *const PackSave) struct { u32, u32 } {
        var count: u32 = 0;
        var total: u32 = 0;
        for (saving.save.edit.changes) |change| {
            if (change != .add) continue;
            total += 1;
            if (change.add.picture == .uploaded or saving.uploaded.contains(change.add.serial)) count += 1;
        }
        return .{ count, total };
    }
};

/// What a view asked of the source. Each names a room by its key, which
/// outlives any reordering, and a message by its event id.
pub const Request = union(enum) {
    /// `Client.login`. The model zeroes the password when the source
    /// answers, so the source reads it before then and keeps no copy.
    sign_in: struct { homeserver: []const u8, user: []const u8, password: []const u8 },
    sign_out,
    /// `Client.sendText`, with the transaction id of the local echo, and
    /// the HTML of its `formatted_body`, or null for text that sends its
    /// body alone.
    send: struct { room: Room.Key, transaction_id: []const u8, body: []const u8, formatted_body: ?[]const u8 = null, reply_to: ?[]const u8 },
    /// `Client.sendMedia` of the file at `path`, with the transaction id of
    /// the local echo.
    send_file: struct { room: Room.Key, transaction_id: []const u8, path: []const u8 },
    /// `Client.sendEvent` of an `m.sticker` of the picture at `url`, with
    /// the transaction id of the local echo and the JSON of its `info`.
    send_sticker: struct { room: Room.Key, transaction_id: []const u8, body: []const u8, url: []const u8, info: []const u8, reply_to: ?[]const u8 },
    /// `Client.sendEvent` of an `m.replace`.
    edit: struct { room: Room.Key, event_id: []const u8, body: []const u8, formatted_body: ?[]const u8 = null },
    /// `Client.react`, or the redaction of the reaction when `is_on` is
    /// false.
    react: struct { room: Room.Key, event_id: []const u8, key: []const u8, is_on: bool },
    /// `Client.redact`
    redact: struct { room: Room.Key, event_id: []const u8 },
    /// `Client.paginateBack`
    paginate: struct { room: Room.Key },
    /// `Client.sendReadReceipt`
    read: struct { room: Room.Key, event_id: []const u8 },
    /// `Client.setTyping`, which the views ask on each change of a draft
    /// and the source asks no more often than the server needs.
    typing: struct { room: Room.Key, is_typing: bool },
    /// `Client.leave`, and `Client.forget` when `is_forgotten`.
    leave: struct { room: Room.Key, is_forgotten: bool },
    /// `Client.join`, which accepts the invite to the room.
    join: struct { room: Room.Key },
    /// `Client.invite`
    invite: struct { room: Room.Key, user_id: []const u8 },
    /// `Client.createRoom` of a private room, which matrix-sdk encrypts.
    create: struct { name: []const u8 },
    /// `Client.upload` of the picture at `path`, which the pack being saved
    /// adds under the number `serial`.
    upload_picture: struct { serial: u32, path: []const u8 },
    /// Changes a pack as the server holds it now. Every picture that it
    /// adds is uploaded.
    save_pack: PackSave.Save,
    /// Empties the event of a pack, since Matrix takes no state away, and
    /// takes the pack out of those used in every room.
    delete_pack: struct { place: Pack.Place },
    /// Uses a pack in every room, or no longer.
    use_pack: struct { place: Pack.Place, is_on: bool },
    /// Cross-signing, verification, secret storage and key backup.
    trust: Trust.Request,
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
    model.forgetDrafts();
    model.drafts.deinit(model.gpa);
    model.uploads.deinit(model.gpa);
    model.alerts.deinit(model.gpa);
    model.saving.uploaded.deinit(model.gpa);
    model.trust.deinit(model.gpa);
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

pub const TextOptions = struct {
    /// The event id of the message it quotes.
    reply_to: ?[]const u8 = null,
    /// The custom emoticons that the text names, which it sends as
    /// pictures. The model copies what it keeps.
    emoticons: []const Emoticon = &.{},
};

/// Sends `body` to `r`, and shows it at once as being sent. Its Markdown
/// sends as the HTML of a `formatted_body`, and the echo shows it so.
pub fn sendText(model: *Model, r: *Room, body: []const u8, options: TextOptions) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, body, " \n");
    if (trimmed.len == 0) return;
    const transaction_id = try model.nextTransaction();
    const kept = try model.keep(trimmed);
    const formatted = try model.readMarkdown(kept, options.emoticons);
    _ = try r.append(model.arena(), .{
        .serial = 0,
        .event_id = transaction_id,
        .sender = model.userId(),
        .ts = r.latest_ts + 1,
        .content = .{ .text = .{ .body = kept, .formatted = formatted } },
        .reply_to = options.reply_to,
        .send_state = .sending,
    });
    model.sortRooms(r);
    try model.queue(.{ .send = .{
        .room = r.key,
        .transaction_id = transaction_id,
        .body = kept,
        .formatted_body = try model.htmlOf(formatted),
        .reply_to = options.reply_to,
    } });
}

/// Sends the sticker of `image` to `r`, and shows it at once as being
/// sent. `reply_to` is that of `TextOptions`.
pub fn sendSticker(model: *Model, r: *Room, image: Pack.Image, reply_to: ?[]const u8) Allocator.Error!void {
    const transaction_id = try model.nextTransaction();
    var sticker = image.sticker();
    sticker.body = try model.keep(sticker.body);
    sticker.picture.source = .{ .url = try model.keep(image.source) };
    sticker.info = try model.keep(sticker.info);
    _ = try r.append(model.arena(), .{
        .serial = 0,
        .event_id = transaction_id,
        .sender = model.userId(),
        .ts = r.latest_ts + 1,
        .content = .{ .sticker = sticker },
        .reply_to = reply_to,
        .send_state = .sending,
    });
    model.sortRooms(r);
    try model.queueSticker(r, transaction_id, sticker, reply_to);
}

fn queueSticker(model: *Model, r: *const Room, transaction_id: []const u8, sticker: Room.Content.Sticker, reply_to: ?[]const u8) Allocator.Error!void {
    try model.queue(.{ .send_sticker = .{
        .room = r.key,
        .transaction_id = transaction_id,
        .body = sticker.body,
        .url = sticker.picture.source.?.url,
        .info = sticker.info,
        .reply_to = reply_to,
    } });
}

/// How the Markdown of `body` formats it, kept in the model, or null for
/// text with no formatting. The reading's own memory goes when it ends.
fn readMarkdown(model: *Model, body: []const u8, emoticons: []const Emoticon) Allocator.Error!?Formatted {
    var scratch: std.heap.ArenaAllocator = .init(model.gpa);
    defer scratch.deinit();
    const tree = try Formatted.markdown.parse(scratch.allocator(), body, emoticons) orelse return null;
    return try tree.clone(model.arena());
}

/// The HTML that sends `formatted`, kept in the model, or null for none.
fn htmlOf(model: *Model, formatted: ?Formatted) Allocator.Error!?[]const u8 {
    const tree = formatted orelse return null;
    return try model.arena().print("{f}", .{tree});
}

fn nextTransaction(model: *Model) Allocator.Error![]const u8 {
    var buffer: [32]u8 = undefined;
    defer model.next_transaction += 1;
    return model.keep(std.mem.print(&buffer, "txn{d}", .{model.next_transaction}) catch unreachable);
}

/// Sends the file at `path` to `r`, and shows it at once as being sent,
/// under its name and as the kind its name says, until the server took
/// it.
pub fn sendFile(model: *Model, r: *Room, path: []const u8) Allocator.Error!void {
    try model.uploads.ensureUnusedCapacity(model.gpa, 1);
    const transaction_id = try model.nextTransaction();
    const kept = try model.keep(path);
    const name = std.Io.Dir.path.basename(kept);
    const attachment: Attachment = .{ .source = .{ .local = kept }, .name = name };
    const content: Room.Content = switch (sniff.typeOf("", name).kind) {
        .image => .{ .image = .{ .picture = .{ .source = attachment.source, .width = 0, .height = 0 }, .file = attachment } },
        .video => .{ .video = attachment },
        .audio => .{ .audio = attachment },
        .file => .{ .file = attachment },
    };
    _ = try r.append(model.arena(), .{
        .serial = 0,
        .event_id = transaction_id,
        .sender = model.userId(),
        .ts = r.latest_ts + 1,
        .content = content,
        .send_state = .sending,
    });
    model.uploads.appendAssumeCapacity(.{ .room = r.key, .transaction_id = transaction_id, .path = kept });
    model.sortRooms(r);
    try model.queue(.{ .send_file = .{ .room = r.key, .transaction_id = transaction_id, .path = kept } });
}

/// The file the message with `transaction_id` sends, while it goes up or
/// after it failed.
pub fn upload(model: *const Model, transaction_id: []const u8) ?*Upload {
    const at = model.findUpload(transaction_id) orelse return null;
    return &model.uploads.items[at];
}

fn findUpload(model: *const Model, transaction_id: []const u8) ?usize {
    for (model.uploads.items, 0..) |each, at| {
        if (std.mem.eql(u8, each.transaction_id, transaction_id)) return at;
    }
    return null;
}

/// Sends the message at `index` of `r` again, after it failed: its text,
/// its file or its sticker.
pub fn retrySend(model: *Model, r: *Room, index: usize) Allocator.Error!void {
    const item = &r.items.items[index];
    if (item.send_state != .failed) return;
    if (model.upload(item.event_id)) |sending| {
        sending.sent = 0;
        try model.queue(.{ .send_file = .{ .room = r.key, .transaction_id = sending.transaction_id, .path = sending.path } });
    } else if (item.isText()) {
        const formatted = switch (item.content) {
            .text, .emote, .notice => |text| text.formatted,
            else => unreachable,
        };
        try model.queue(.{ .send = .{
            .room = r.key,
            .transaction_id = item.event_id,
            .body = item.body().?,
            .formatted_body = try model.htmlOf(formatted),
            .reply_to = item.reply_to,
        } });
    } else if (item.content == .sticker) {
        try model.queueSticker(r, item.event_id, item.content.sticker, item.reply_to);
    } else return;
    item.send_state = .sending;
    r.touchItem(index);
    model.touch();
}

/// Replaces the body of the message `event_id` of `r` with `body`, where
/// `emoticons` are those of `TextOptions`. It shows at once, unless the
/// message is not loaded.
pub fn editText(model: *Model, r: *Room, event_id: []const u8, body: []const u8, emoticons: []const Emoticon) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, body, " \n");
    if (trimmed.len == 0) return;
    const kept = try model.keep(trimmed);
    const formatted = try model.readMarkdown(kept, emoticons);
    if (r.findItem(event_id)) |index| r.edit(index, kept, formatted);
    model.touch();
    try model.queue(.{ .edit = .{
        .room = r.key,
        .event_id = event_id,
        .body = kept,
        .formatted_body = try model.htmlOf(formatted),
    } });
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

/// Asks the source to keep `draft` for the next run as what the user left
/// unsent in `r`, or to delete the one it keeps when `draft` is empty.
pub fn keepDraft(model: *Model, r: *const Room, draft: Draft) Allocator.Error!void {
    const json = if (draft.isEmpty()) null else try draft.toJson(model.gpa);
    errdefer if (json) |bytes| model.gpa.free(bytes);
    const old = try model.drafts.fetchPut(model.gpa, r.key, json) orelse return;
    if (old.value) |bytes| model.gpa.free(bytes);
}

/// Says whether the user is typing in `r`, which a view says again on
/// each change of the draft.
pub fn setTyping(model: *Model, r: *Room, is_typing: bool) Allocator.Error!void {
    try model.queue(.{ .typing = .{ .room = r.key, .is_typing = is_typing } });
}

pub const LeaveOptions = struct {
    /// Whether the server forgets the room for the user as well, as
    /// `Client.forget` does: no sync names it again, and its history is
    /// out of the user's reach.
    is_forgotten: bool = false,
};

/// Asks to leave `r`, or to decline the invite to it. The room goes when
/// the source says the user left.
pub fn leave(model: *Model, r: *Room, options: LeaveOptions) Allocator.Error!void {
    try model.queue(.{ .leave = .{ .room = r.key, .is_forgotten = options.is_forgotten } });
}

/// Accepts the invite to `r`.
pub fn join(model: *Model, r: *Room) Allocator.Error!void {
    try model.queue(.{ .join = .{ .room = r.key } });
}

/// Asks the source to invite `user_id` to `r`. An address that is no user
/// id fails at once, and an invite that waits for its answer takes no
/// other.
pub fn invite(model: *Model, r: *Room, user_id: []const u8) Allocator.Error!void {
    if (model.inviting.is_pending) return;
    model.touch();
    const address = std.mem.trim(u8, user_id, " ");
    if (!isUserId(address)) {
        model.inviting.failure = .invalid_user;
        return;
    }
    try model.queue(.{ .invite = .{ .room = r.key, .user_id = try model.keep(address) } });
    model.inviting = .{ .is_pending = true };
}

/// Whether `address` reads as a user id, `@localpart:server`.
fn isUserId(address: []const u8) bool {
    const local = std.mem.cutPrefix(u8, address, "@") orelse return false;
    const colon = std.mem.findScalar(u8, local, ':') orelse return false;
    return colon != 0 and colon + 1 != local.len;
}

/// Asks the source to make a room named `name`, which the user joins. A
/// name of spaces asks nothing.
pub fn createRoom(model: *Model, name: []const u8) Allocator.Error!void {
    if (model.creating.is_pending) return;
    const trimmed = std.mem.trim(u8, name, " ");
    if (trimmed.len == 0) return;
    model.touch();
    try model.queue(.{ .create = .{ .name = try model.keep(trimmed) } });
    model.creating = .{ .is_pending = true };
}

/// Asks the source to change a pack, or to make a new one, after it uploads
/// the pictures that the edit adds. One change goes at a time. The model
/// copies what it keeps.
pub fn savePack(model: *Model, save: PackSave.Save) Allocator.Error!void {
    if (model.saving.is_pending) return;
    model.saving.save = .{
        .place = try save.place.clone(model.arena()),
        .is_new = save.is_new,
        .edit = try save.edit.clone(model.arena()),
        .is_everywhere = save.is_everywhere,
    };
    model.touch();
    try model.continueSave();
    model.saving.is_pending = true;
    model.saving.failure = null;
    model.saving.failed_picture = null;
}

/// Asks for the next picture of the pack being saved, or for the pack when
/// the server holds them all.
fn continueSave(model: *Model) Allocator.Error!void {
    const save = model.saving.save;
    const changes = try model.arena().dupe(Pack.Edit.Change, save.edit.changes);
    for (changes) |*change| {
        if (change.* != .add or change.add.picture == .uploaded) continue;
        const serial = change.add.serial;
        const picture = model.saving.uploaded.get(serial) orelse
            return model.queue(.{ .upload_picture = .{ .serial = serial, .path = change.add.picture.local } });
        change.add.picture = .{ .uploaded = picture };
    }
    var ready = save;
    ready.edit.changes = changes;
    try model.queue(.{ .save_pack = ready });
}

/// Asks the source to delete the pack at `place`.
pub fn deletePack(model: *Model, place: Pack.Place) Allocator.Error!void {
    if (model.saving.is_pending) return;
    model.touch();
    try model.queue(.{ .delete_pack = .{ .place = try place.clone(model.arena()) } });
    model.saving.save = .{};
    model.saving.is_pending = true;
    model.saving.failure = null;
    model.saving.failed_picture = null;
}

/// Uses `pack` in every room, or in its own alone, which shows at once.
pub fn usePack(model: *Model, pack: *const Pack, is_on: bool) Allocator.Error!void {
    const place = try pack.place.clone(model.arena());
    model.saving.failure = null;
    try model.showPackUsed(pack.*, is_on);
    try model.queue(.{ .use_pack = .{ .place = place, .is_on = is_on } });
}

fn showPackUsed(model: *Model, pack: Pack, is_on: bool) Allocator.Error!void {
    var packs: std.ArrayList(Pack) = .empty;
    defer packs.deinit(model.gpa);
    for (model.packs) |used| {
        if (!used.place.isSame(pack.place)) try packs.append(model.gpa, used);
    }
    if (is_on) try packs.append(model.gpa, pack);
    try model.setPacks(packs.items);
}

/// Forgets why the last change of a pack failed.
pub fn clearPackFailure(model: *Model) void {
    if (model.saving.failure == null) return;
    model.saving.failure = null;
    model.saving.failed_picture = null;
    model.touch();
}

/// Forgets why `form` failed, as when the user edits or closes it.
pub fn clearFailure(model: *Model, form: *Form) void {
    if (form.failure == null) return;
    form.failure = null;
    model.touch();
}

/// The room the source made since the last call, which the shell shows.
pub fn takeCreated(model: *Model) ?Room.Key {
    defer model.created = null;
    return model.created;
}

pub fn signOut(model: *Model) Allocator.Error!void {
    try model.queue(.sign_out);
}

fn queue(model: *Model, request: Request) Allocator.Error!void {
    try model.requests.append(model.gpa, request);
}

/// The alerts since the last call, oldest first.
pub fn takeAlerts(model: *Model, buffer: *std.ArrayList(Alert)) Allocator.Error!void {
    buffer.clearRetainingCapacity();
    try buffer.appendSlice(model.gpa, model.alerts.items);
    model.alerts.clearRetainingCapacity();
}

/// What the views asked since the last call, oldest first, which the
/// caller handles before its next call. The model keeps the strings they
/// name, and a sign-in's password until the source answers it.
pub fn takeRequests(model: *Model, buffer: *std.ArrayList(Request)) Allocator.Error!void {
    buffer.clearRetainingCapacity();
    try buffer.appendSlice(model.gpa, model.requests.items);
    model.requests.clearRetainingCapacity();
}

/// A change that `keepDraft` asked for: the JSON of the draft of `room`, or
/// null for one to delete.
pub const DraftChange = struct { room: Room.Key, json: ?[]u8 };

/// One change that `keepDraft` asked for and that no call returned yet, or
/// null for none. Caller owns `json`, in the model's `gpa`.
pub fn takeDraft(model: *Model) ?DraftChange {
    const change = model.drafts.pop() orelse return null;
    return .{ .room = change.key, .json = change.value };
}

fn forgetDrafts(model: *Model) void {
    while (model.takeDraft()) |change| if (change.json) |json| model.gpa.free(json);
}

// What the source writes.

/// Signs the user in once the server agrees, and zeroes the password the
/// request named.
pub fn finishSignIn(model: *Model, session: Session) void {
    model.forgetPassword();
    model.session = session;
    model.sign_in.is_pending = false;
    model.sign_in.is_restoring = false;
    model.sign_in.is_encrypting = false;
    model.sign_in.unopened = null;
    model.sign_in.failure = null;
    model.touch();
}

/// Says whether another Akroma has the accounts open.
pub fn setInUse(model: *Model, is_in_use: bool) void {
    if (model.sign_in.is_in_use == is_in_use) return;
    model.sign_in.is_in_use = is_in_use;
    model.touch();
}

/// Says that the source opens the account of the last run.
pub fn beginRestore(model: *Model) void {
    model.sign_in.is_restoring = true;
    model.touch();
}

/// Says that the source encrypts the account of the last run before it opens.
pub fn beginEncrypting(model: *Model) void {
    model.sign_in.is_encrypting = true;
    model.touch();
}

/// Shows the form, since the account of the last run did not open, and says
/// there why, unless the account is gone.
pub fn failRestore(model: *Model, unopened: ?SignIn.Unopened) void {
    model.sign_in.is_restoring = false;
    model.sign_in.is_encrypting = false;
    model.sign_in.unopened = unopened;
    model.touch();
}

/// Shows `display_name` for the account, as its profile now gives it. The
/// string must outlive the model.
pub fn setDisplayName(model: *Model, display_name: []const u8) void {
    const session = if (model.session) |*session| session else return;
    session.display_name = display_name;
    model.touch();
}

/// Sets the account's avatar, as its profile gives it.
pub fn setAvatar(model: *Model, avatar: ?Room.Picture) void {
    const session = if (model.session) |*session| session else return;
    session.avatar = avatar;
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

/// Says that the invite was sent, or why not.
pub fn finishInvite(model: *Model, failure: ?Form.Failure) void {
    model.inviting = .{ .failure = failure };
    model.touch();
}

/// Says that the source made `r` at the user's word.
pub fn finishCreate(model: *Model, r: *Room) void {
    model.creating = .{};
    model.created = r.key;
    model.touch();
}

/// Says why the source could not make the room.
pub fn refuseCreate(model: *Model, failure: Form.Failure) void {
    model.creating = .{ .failure = failure };
    model.touch();
}

/// Forgets the session and every room, as `Client.logout` does.
pub fn finishSignOut(model: *Model) void {
    for (model.rooms.items) |r| model.gpa.destroy(r);
    model.rooms.clearRetainingCapacity();
    model.joined.clearRetainingCapacity();
    model.invites.clearRetainingCapacity();
    model.ids.clearRetainingCapacity();
    model.uploads.clearRetainingCapacity();
    model.forgetDrafts();
    model.alerts.clearRetainingCapacity();
    model.session = null;
    model.creating = .{};
    model.inviting = .{};
    model.created = null;
    model.saving.uploaded.clearRetainingCapacity();
    model.saving = .{ .done = model.saving.done, .uploaded = model.saving.uploaded };
    model.trust.reset(model.gpa);
    model.packs = &.{};
    model.packs_revision +%= 1;
    model.touch();
}

/// Sets the image packs that the account uses in every room, in the order
/// they are offered. The model copies them when they are not those it has.
pub fn setPacks(model: *Model, packs: []const Pack) Allocator.Error!void {
    return model.replacePacks(&model.packs, packs);
}

/// As `setPacks`, for the packs of `r`.
pub fn setRoomPacks(model: *Model, r: *Room, packs: []const Pack) Allocator.Error!void {
    return model.replacePacks(&r.packs, packs);
}

/// Sets the space whose packs the messages of `r` may use too, by its id.
pub fn setSpace(model: *Model, r: *Room, space: ?[]const u8) Allocator.Error!void {
    if (r.space) |old| if (space) |new| if (std.mem.eql(u8, old, new)) return;
    if (r.space == null and space == null) return;
    r.space = if (space) |id| try model.keep(id) else null;
    model.packs_revision +%= 1;
    model.touch();
}

fn replacePacks(model: *Model, held: *[]const Pack, packs: []const Pack) Allocator.Error!void {
    const is_same = held.len == packs.len and for (held.*, packs) |a, b| {
        if (!a.eql(b)) break false;
    } else true;
    if (is_same) return;
    const kept = try model.arena().alloc(Pack, packs.len);
    for (kept, packs) |*copy, pack| copy.* = try pack.clone(model.arena());
    held.* = kept;
    model.packs_revision +%= 1;
    model.touch();
}

/// Says that the server holds the picture that the pack being saved adds as
/// `serial`, and asks for the next one, or for the pack once it has them
/// all. The strings must outlive the model.
pub fn finishPicture(model: *Model, serial: u32, picture: Pack.Edit.Uploaded) Allocator.Error!void {
    if (!model.saving.is_pending) return;
    try model.saving.uploaded.put(model.gpa, serial, picture);
    model.touch();
    try model.continueSave();
}

/// Says that the server took the change of the pack at `place`.
pub fn finishPack(model: *Model, place: Pack.Place) Allocator.Error!void {
    const saving = &model.saving;
    saving.save.place = try place.clone(model.arena());
    saving.is_pending = false;
    saving.failure = null;
    saving.failed_picture = null;
    saving.done +%= 1;
    saving.uploaded.clearRetainingCapacity();
    model.touch();
}

/// Says why the server did not take the change of the pack. `picture` is
/// the number of the one that would not go up, where that is why.
pub fn failPack(model: *Model, failure: Pack.Failure, picture: ?u32) void {
    model.saving.is_pending = false;
    model.saving.failure = failure;
    model.saving.failed_picture = picture;
    model.touch();
}

/// Says that the server did not take what `usePack` asked for the pack at
/// `place`, and shows it as it was.
pub fn failUsePack(model: *Model, place: Pack.Place, is_on: bool, failure: Pack.Failure) Allocator.Error!void {
    if (model.packAt(place)) |pack| try model.showPackUsed(pack.*, !is_on);
    model.saving.failure = failure;
    model.touch();
}

/// The pack at `place`, or null where the model has none.
pub fn packAt(model: *const Model, place: Pack.Place) ?*const Pack {
    if (Pack.find(model.packs, place)) |pack| return pack;
    const r = model.roomById(place.room_id) orelse return null;
    return Pack.find(r.packs, place);
}

/// Whether the account may change `pack`, by its power level in the room
/// that holds it.
pub fn canEdit(model: *const Model, pack: *const Pack) bool {
    if (pack.place.room_id.len == 0) return true;
    const r = model.roomById(pack.place.room_id) orelse return false;
    return r.allowed.edit_packs.contains(pack.place.event);
}

/// Whether a message to `r` may use an image of a pack as `usage`.
pub fn hasImages(model: *const Model, r: *const Room, usage: Pack.Usage) bool {
    var it = model.packsFor(r);
    return while (it.next()) |pack| {
        if (pack.has(usage)) break true;
    } else false;
}

/// The packs whose images a message to `r` may use, in the order the
/// specification gives: the account's, the room's, and those of the space it
/// belongs to, of that space's own, and so on, as far as the user is in
/// them. One of the account's comes once.
pub fn packsFor(model: *const Model, r: *const Room) PackIterator {
    return .{ .model = model, .packs = model.packs, .next_room = r };
}

pub const PackIterator = struct {
    model: *const Model,
    /// The packs it is at: the account's, and then those of each room.
    packs: []const Pack,
    index: usize = 0,
    /// The room whose packs come next.
    next_room: ?*const Room,
    /// The rooms it was at, so that spaces that hold each other end.
    seen: [max_spaces]Room.Key = undefined,
    seen_len: usize = 0,

    /// The most rooms it looks at, from the room up.
    const max_spaces = 8;

    pub fn next(it: *PackIterator) ?*const Pack {
        while (true) {
            while (it.index < it.packs.len) {
                const pack = &it.packs[it.index];
                it.index += 1;
                if (it.seen_len == 0 or !pack.isIn(it.model.packs)) return pack;
            }
            const r = it.next_room orelse return null;
            it.packs = r.packs;
            it.index = 0;
            it.seen[it.seen_len] = r.key;
            it.seen_len += 1;
            it.next_room = it.spaceOf(r);
        }
    }

    fn spaceOf(it: *const PackIterator, r: *const Room) ?*const Room {
        if (it.seen_len == max_spaces) return null;
        const space = it.model.roomById(r.space orelse return null) orelse return null;
        if (space.membership != .join) return null;
        return if (std.mem.findScalar(Room.Key, it.seen[0..it.seen_len], space.key) == null) space else null;
    }
};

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
    inviter: ?Room.Member = null,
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
    if (model.findUpload(transaction_id)) |at| _ = model.uploads.swapRemove(at);
    item.event_id = event_id;
    item.send_state = .remote;
    item.ts = ts;
    r.latest_ts = @max(r.latest_ts, ts);
    r.touchItem(index);
    model.sortRooms(r);
}

/// Says how much of the file that `r` sends as `transaction_id` went up.
pub fn progressUpload(model: *Model, r: *Room, transaction_id: []const u8, sent: u64, size: u64) void {
    const sending = model.upload(transaction_id) orelse return;
    sending.sent = sent;
    sending.size = size;
    const index = r.findItem(transaction_id) orelse return;
    r.touchItem(index);
    model.touch();
}

/// Gives the message that `r` sends as `transaction_id` what the server
/// holds of its file, once the server took it, so that it shows the file
/// as every other member sees it. The strings must outlive the model.
pub fn setSentContent(model: *Model, r: *Room, transaction_id: []const u8, content: Room.Content) void {
    const index = r.findItem(transaction_id) orelse return;
    r.items.items[index].content = content;
    r.touchContent(index);
    model.touch();
}

/// Says that the message that `r` sends as `transaction_id` could not be
/// sent.
pub fn failSent(model: *Model, r: *Room, transaction_id: []const u8) void {
    const index = r.findItem(transaction_id) orelse return;
    r.items.items[index].send_state = .failed;
    r.touchItem(index);
    model.touch();
}

const testing = std.testing;

test "Markdown sends as HTML beside its body, shows formatted at once, and text with none sends its body alone" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    model.finishSignIn(.{ .homeserver = "https://example.org", .user_id = "@me:example.org", .device_id = "D", .display_name = "Me" });
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    try model.sendText(r, "run `zig build` **now**", .{});
    try model.sendText(r, "plain words", .{});
    const formatted = r.items.items[0].content.text.formatted.?;
    try testing.expectEqual(Formatted.Kind.code, formatted.nodes[1].kind);
    try testing.expectEqual(null, r.items.items[1].content.text.formatted);
    var requests: std.ArrayList(Request) = .empty;
    defer requests.deinit(testing.allocator);
    try model.takeRequests(&requests);
    try testing.expectEqual(2, requests.items.len);
    try testing.expectEqualStrings("run `zig build` **now**", requests.items[0].send.body);
    try testing.expectEqualStrings("run <code>zig build</code> <strong>now</strong>", requests.items[0].send.formatted_body.?);
    try testing.expectEqual(null, requests.items[1].send.formatted_body);
    try model.editText(r, r.items.items[1].event_id, "*plain* words", &.{});
    try model.takeRequests(&requests);
    try testing.expectEqualStrings("<em>plain</em> words", requests.items[requests.items.len - 1].edit.formatted_body.?);
    try testing.expectEqual(Formatted.Kind.italic, r.items.items[1].content.text.formatted.?.nodes[0].kind);
}

test "an edit of a message that is not loaded goes to the source by its id" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    try model.editText(r, "$old", " mended ", &.{});
    try testing.expectEqual(0, r.items.items.len);
    try testing.expectEqualStrings("$old", model.requests.items[0].edit.event_id);
    try testing.expectEqualStrings("mended", model.requests.items[0].edit.body);
}

test "a message sent shows at once and asks the source to send it" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    model.finishSignIn(.{ .homeserver = "https://example.org", .user_id = "@me:example.org", .device_id = "D", .display_name = "Me" });
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    try model.sendText(r, "  hello  \n", .{});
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

test "an invite of an address that is no user id fails at once, and one waits for its answer" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    for ([_][]const u8{ "bob", "@bob", "@:example.org", "@bob:", "bob:example.org" }) |address| {
        try model.invite(r, address);
        try testing.expectEqual(Form.Failure.invalid_user, model.inviting.failure.?);
    }
    try testing.expectEqual(0, model.requests.items.len);

    try model.invite(r, " @bob:example.org ");
    try testing.expect(model.inviting.is_pending);
    try testing.expectEqual(null, model.inviting.failure);
    try model.invite(r, "@carol:example.org");
    try testing.expectEqual(1, model.requests.items.len);
    try testing.expectEqualStrings("@bob:example.org", model.requests.items[0].invite.user_id);
    model.finishInvite(.not_found);
    try testing.expect(!model.inviting.is_pending);
    try testing.expectEqual(Form.Failure.not_found, model.inviting.failure.?);
}

test "a room made at the user's word is shown once" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    try model.createRoom("   ");
    try testing.expectEqual(0, model.requests.items.len);
    try model.createRoom(" Picnic ");
    try testing.expect(model.creating.is_pending);
    try testing.expectEqualStrings("Picnic", model.requests.items[0].create.name);
    const r = try model.addRoom(.{ .id = "!picnic:example.org", .name = "Picnic" });
    model.finishCreate(r);
    try testing.expect(!model.creating.is_pending);
    try testing.expectEqual(r.key, model.takeCreated().?);
    try testing.expectEqual(null, model.takeCreated());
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

test "the packs of a room come after the account's, and one of both comes once" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:x", .name = "A" });
    const cats: Pack = .{ .place = .{ .room_id = "!a:x", .state_key = "cats" }, .name = "Cats", .images = &.{.{ .shortcode = "cat", .source = "mxc://x/1" }} };
    const dogs: Pack = .{ .place = .{ .room_id = "!a:x", .state_key = "dogs" }, .name = "Dogs", .images = &.{.{ .shortcode = "dog", .source = "mxc://x/2" }} };
    try model.setPacks(&.{dogs});
    try model.setRoomPacks(r, &.{ cats, dogs });
    var it = model.packsFor(r);
    try testing.expectEqualStrings("Dogs", it.next().?.name);
    try testing.expectEqualStrings("Cats", it.next().?.name);
    try testing.expectEqual(null, it.next());

    // The same packs again change nothing, and leave the copies in place.
    const before = .{ model.packs_revision, model.packs.ptr };
    try model.setPacks(&.{dogs});
    try testing.expectEqual(before, .{ model.packs_revision, model.packs.ptr });
    try model.setPacks(&.{});
    try testing.expectEqual(before[0] + 1, model.packs_revision);
}

test "a room offers the packs of its spaces, nearest first, that the user is in" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const names = [_][]const u8{ "!room:x", "!team:x", "!company:x", "!elsewhere:x" };
    var rooms: [names.len]*Room = undefined;
    for (names, &rooms) |id, *r| {
        r.* = try model.addRoom(.{ .id = id, .name = id });
        try model.setRoomPacks(r.*, &.{.{ .place = .{ .room_id = id }, .name = id, .images = &.{.{ .shortcode = "a", .source = "mxc://x/1" }} }});
    }
    // The company's own space is the team, which ends there.
    try model.setSpace(rooms[0], names[1]);
    try model.setSpace(rooms[1], names[2]);
    try model.setSpace(rooms[2], names[1]);
    var it = model.packsFor(rooms[0]);
    for (names[0..3]) |name| try testing.expectEqualStrings(name, it.next().?.name);
    try testing.expectEqual(null, it.next());

    const before = model.packs_revision;
    try model.setSpace(rooms[0], names[1]);
    try testing.expectEqual(before, model.packs_revision);
    try model.setMembership(rooms[1], .leave);
    it = model.packsFor(rooms[0]);
    try testing.expectEqualStrings(names[0], it.next().?.name);
    try testing.expectEqual(null, it.next());
}

test "an emoticon that a message names sends as its picture, and its body names it" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:x", .name = "A" });
    const image: Pack.Image = .{ .shortcode = "cat_wave", .source = "mxc://example.org/abc123", .body = "a waving cat" };
    try model.sendText(r, ":cat_wave: hi ", .{ .emoticons = &.{.{ .key = "cat_wave", .image = image.emoticon() }} });
    const sent = model.requests.items[0].send;
    try testing.expectEqualStrings(":cat_wave: hi", sent.body);
    try testing.expectEqualStrings("<img data-mx-emoticon src=\"mxc://example.org/abc123\" alt=\"a waving cat\" title=\"cat_wave\" height=\"32\" /> hi", sent.formatted_body.?);
    try testing.expectEqual(1, r.items.items[0].content.text.formatted.?.images.len);
}

test "a sticker shows at once and asks the source to send it, again after it failed" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:x", .name = "A" });
    const image: Pack.Image = .{ .shortcode = "wave", .source = "mxc://x/1", .body = "a waving cat", .info = "{\"w\":64,\"h\":48}", .width = 64, .height = 48 };
    try model.setPacks(&.{.{ .name = "Cats", .images = &.{image} }});
    try testing.expect(model.hasImages(r, .sticker) and model.hasImages(r, .emoticon));
    try model.sendSticker(r, image, "$asked");
    const item = &r.items.items[0];
    try testing.expectEqual(Room.SendState.sending, item.send_state);
    try testing.expectEqualStrings("$asked", item.reply_to.?);
    try testing.expectEqual([2]u32{ 64, 48 }, .{ item.content.sticker.picture.width, item.content.sticker.picture.height });
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("sent a sticker", item.summary(&buffer));

    item.send_state = .failed;
    try model.retrySend(r, 0);
    try testing.expectEqual(Room.SendState.sending, item.send_state);
    try testing.expectEqual(2, model.requests.items.len);
    for (model.requests.items) |request| {
        const send = request.send_sticker;
        try testing.expectEqualStrings(item.event_id, send.transaction_id);
        try testing.expectEqualStrings("a waving cat", send.body);
        try testing.expectEqualStrings("mxc://x/1", send.url);
        try testing.expectEqualStrings("{\"w\":64,\"h\":48}", send.info);
        try testing.expectEqualStrings("$asked", send.reply_to.?);
    }

    var inline_only = image;
    inline_only.usages = .initOne(.emoticon);
    try model.setPacks(&.{.{ .name = "Cats", .images = &.{inline_only} }});
    try testing.expect(!model.hasImages(r, .sticker));
}

test "a pack saves once its pictures went up, and one that failed sends only the rest" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    var requests: std.ArrayList(Request) = .empty;
    defer requests.deinit(testing.allocator);
    const save: PackSave.Save = .{ .place = .{ .room_id = r.id }, .is_new = true, .is_everywhere = true, .edit = .{ .name = "Cats", .changes = &.{
        .{ .add = .{ .serial = 7, .shortcode = "a", .picture = .{ .local = "/a.png" } } },
        .{ .add = .{ .serial = 9, .shortcode = "b", .picture = .{ .local = "/b.png" } } },
    } } };
    try model.savePack(save);
    // A second change waits for the first.
    try model.savePack(save);
    try model.deletePack(.{ .room_id = r.id });
    try model.takeRequests(&requests);
    try testing.expectEqual(1, requests.items.len);
    try testing.expectEqual(7, requests.items[0].upload_picture.serial);
    try testing.expectEqualStrings("/a.png", requests.items[0].upload_picture.path);
    try model.finishPicture(7, .{ .url = "mxc://x/a", .info = "{}" });
    try testing.expectEqual(.{ 1, 2 }, model.saving.progress());
    try model.takeRequests(&requests);
    try testing.expectEqual(9, requests.items[0].upload_picture.serial);
    model.failPack(.picture_too_large, 9);
    try testing.expectEqual(9, model.saving.failed_picture.?);

    try model.savePack(save);
    try testing.expectEqual(null, model.saving.failure);
    try model.takeRequests(&requests);
    try testing.expectEqual(1, requests.items.len);
    try testing.expectEqual(9, requests.items[0].upload_picture.serial);
    try model.finishPicture(9, .{ .url = "mxc://x/b", .info = "{}" });
    try model.takeRequests(&requests);
    const ready = requests.items[0].save_pack;
    try testing.expect(ready.is_new and ready.is_everywhere);
    try testing.expectEqualStrings("Cats", ready.edit.name.?);
    try testing.expectEqualStrings("mxc://x/a", ready.edit.changes[0].add.picture.uploaded.url);
    try testing.expectEqualStrings("mxc://x/b", ready.edit.changes[1].add.picture.uploaded.url);
    try model.finishPack(.{ .room_id = r.id, .state_key = "a" });
    try testing.expectEqualStrings("a", model.saving.save.place.state_key);
    try testing.expectEqual(1, model.saving.done);
    try testing.expectEqual(0, model.saving.uploaded.count());
    try testing.expect(!model.saving.is_pending);
}

test "a pack is used in every room at once, and goes back when the server refuses" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    const other = try model.addRoom(.{ .id = "!b:example.org", .name = "B" });
    const place: Pack.Place = .{ .room_id = r.id, .state_key = "cats" };
    try model.setRoomPacks(r, &.{.{ .place = place, .name = "Cats", .images = &.{.{ .shortcode = "cat", .source = "mxc://x/cat" }} }});
    const cats = model.packAt(place).?;
    try testing.expect(!model.canEdit(cats));
    r.allowed.edit_packs.insert(.room_emotes);
    try testing.expect(!model.canEdit(cats));
    r.allowed.edit_packs.insert(.image_pack);
    try testing.expect(model.canEdit(cats));

    try testing.expect(!model.hasImages(other, .sticker));
    try model.usePack(cats, true);
    try testing.expect(model.hasImages(other, .sticker));
    try model.failUsePack(place, true, .unavailable);
    try testing.expect(!model.hasImages(other, .sticker));
    try testing.expectEqual(Pack.Failure.unavailable, model.saving.failure.?);
    try model.usePack(cats, true);
    try model.usePack(&model.packs[0], false);
    try testing.expectEqual(0, model.packs.len);
    var requests: std.ArrayList(Request) = .empty;
    defer requests.deinit(testing.allocator);
    try model.takeRequests(&requests);
    try testing.expectEqual(3, requests.items.len);
    try testing.expect(!requests.items[2].use_pack.is_on);
}
