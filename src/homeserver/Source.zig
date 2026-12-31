//! The source that talks to a homeserver through matrix-sdk's `Client`. A
//! `Worker` makes the client's blocking requests on a task of its own, and
//! `serve` writes its answers into the model, which must outlive the source.
//! zui reaches the Secret Service only from the window's thread, so
//! `askDesktop` and `answerSecret` carry the pickle key's requests.

const Source = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const zui = @import("zui");
const Model = @import("../Model.zig");
const Room = Model.Room;
pub const Worker = @import("Worker.zig");
const trust = @import("trust.zig");
pub const Accounts = @import("Accounts.zig");

const log = std.log.scoped(.homeserver);

gpa: Allocator,
io: Io,
worker: *Worker,
task: Io.Future(void),
/// The fetcher's task, while the worker has a fetcher.
fetch_task: ?Io.Future(void) = null,
/// The requests, jobs and batches of the last `serve`, kept for their
/// capacity.
requests: std.ArrayList(Model.Request) = .empty,
jobs: std.ArrayList(Worker.Job) = .empty,
batches: std.ArrayList(*Worker.Batch) = .empty,
/// The typing notice the worker was handed last, and when, so that each
/// change of a draft does not cancel the sync.
typing: ?Typing = null,
/// Where accounts live between runs, or null for a source whose store ends
/// with the program, as the tests have.
accounts: ?*Accounts = null,
/// The account the client has open, or opens.
account: ?Accounts.Name = null,
/// Whether the account being opened signed in when the program last ran,
/// rather than now.
is_restoring: bool = false,
/// The path of the store being opened, which the worker reads until it
/// answers.
store_path: ?[:0]u8 = null,
/// The pickle key of the account being opened, which the worker reads
/// until it answers and the source keeps until the desktop has it. It is
/// zeroed then.
key: Accounts.Key = undefined,
has_key: bool = false,
/// What labels the key in the Secret Service, in `label_buffer`.
label: []const u8 = "",
label_buffer: [320]u8 = undefined,
/// What the source asks of the desktop until `askDesktop` hands it over.
asks: std.ArrayList(Ask) = .empty,

const Typing = struct {
    request: @FieldType(Model.Request, "typing"),
    at_ms: i64,
};

pub const Options = Worker.Options;

/// A request to the desktop about the pickle key of `account`. It keeps
/// its own copy of the name, which the attributes `askDesktop` hands over
/// point into, since the source's account may have changed by then.
pub const Ask = struct {
    kind: Kind,
    account: Accounts.Name,

    pub const Kind = enum { lookup, store, delete };

    /// The id the desktop answers it under.
    pub fn id(ask: Ask) zui.Tape.Id {
        return switch (ask.kind) {
            .lookup => key_lookup,
            .store => key_store,
            .delete => key_delete,
        };
    }
};

/// The ids of the source's requests about the pickle key.
pub const key_lookup: zui.Tape.Id = .named("pickle-key-lookup");
pub const key_store: zui.Tape.Id = .named("pickle-key-store");
pub const key_delete: zui.Tape.Id = .named("pickle-key-delete");

/// Opens matrix-sdk's client and starts its worker.
pub fn init(gpa: Allocator, io: Io, options: Options) !Source {
    const worker = try Worker.create(gpa, io, options);
    errdefer worker.destroy();
    var fetch_task: ?Io.Future(void) = if (worker.fetcher) |f| try io.concurrent(Worker.Fetcher.run, .{f}) else null;
    errdefer if (fetch_task) |*task| task.cancel(io);
    return .{
        .gpa = gpa,
        .io = io,
        .worker = worker,
        .task = try io.concurrent(Worker.run, .{worker}),
        .fetch_task = fetch_task,
    };
}

/// Stops the worker, canceling the request it is making, and closes the
/// client.
pub fn deinit(source: *Source) void {
    source.worker.stop();
    source.task.cancel(source.io);
    if (source.fetch_task) |*task| task.cancel(source.io);
    source.worker.destroy();
    for (source.batches.items) |batch| batch.destroy(source.gpa);
    source.batches.deinit(source.gpa);
    source.requests.deinit(source.gpa);
    source.jobs.deinit(source.gpa);
    source.forgetKey();
    source.forgetStorePath();
    source.asks.deinit(source.gpa);
    source.* = undefined;
}

/// Keeps each account between runs in `accounts`, which outlives the
/// source, and opens the account that was signed in when the program last
/// ran: the source asks the desktop for its key, and the model shows that
/// it opens meanwhile.
pub fn keepAccounts(source: *Source, model: *Model, accounts: *Accounts) Allocator.Error!void {
    source.accounts = accounts;
    const last = accounts.readLast();
    accounts.removeOthers(last);
    source.account = last orelse return;
    source.is_restoring = true;
    model.beginRestore();
    try source.asks.append(source.gpa, .{ .kind = .lookup, .account = last.? });
}

/// Hands what the source asks of the desktop to `app`, a zui `App`, whose
/// `ask` copies it, so its attributes need last only through the call.
pub fn askDesktop(source: *Source, app: anytype) Allocator.Error!void {
    defer source.asks.clearRetainingCapacity();
    for (source.asks.items) |*asked| {
        const attributes = Accounts.attributes(&asked.account);
        // Without the application, whose id was another when older versions
        // stored their keys, so that it finds those too.
        const account = attributes[1..];
        try app.ask(asked.id(), switch (asked.kind) {
            .lookup => .{ .lookup = account },
            .store => .{ .store = .{ .label = source.label, .attributes = &attributes, .bytes = &source.key } },
            .delete => .{ .delete = account },
        });
    }
}

/// Takes the desktop's answer to a request about the pickle key.
pub fn answerSecret(source: *Source, model: *Model, answered: zui.desktop.SecretAnswered) Allocator.Error!void {
    if (answered.id == key_lookup) {
        if (!source.is_restoring or source.account == null) return;
        switch (answered.result) {
            .found => |bytes| if (Accounts.isKey(bytes)) {
                @memcpy(&source.key, bytes);
                source.has_key = true;
                return source.openAccount();
            } else log.warn("what the Secret Service holds for the account is no pickle key", .{}),
            .missing => log.info("the Secret Service holds no pickle key for the account; it may be in a file", .{}),
            .failed => |err| log.warn("no Secret Service answers ({t}); the pickle key may be in a file", .{err}),
            .stored, .deleted => return,
        }
        // A desktop with no Secret Service when the account signed in left
        // the key in a file.
        if (source.accounts.?.readKey(source.account.?, &source.key)) {
            source.has_key = true;
            return source.openAccount();
        }
        // The store waits for its key rather than be deleted: the service
        // may be away, or another desktop's may answer in its place.
        log.warn("the account's pickle key is out of reach; sign in again", .{});
        source.forgetKey();
        source.is_restoring = false;
        source.account = null;
        model.failRestore(.no_key);
    } else if (answered.id == key_store) {
        if (!source.has_key) return;
        switch (answered.result) {
            .stored => {},
            .failed => |err| {
                log.warn("no Secret Service keeps the pickle key ({t}); it goes in a file beside the store", .{err});
                if (source.account) |name| source.accounts.?.writeKey(name, &source.key) catch |e| {
                    log.err("cannot keep the pickle key: {t}; the next launch asks to sign in", .{e});
                };
            },
            .found, .missing, .deleted => return,
        }
        source.forgetKey();
    }
}

/// Hands the worker the store of the account of the last run with its key.
fn openAccount(source: *Source) Allocator.Error!void {
    const accounts = source.accounts.?;
    const name = source.account.?;
    const path = try accounts.storePath(source.gpa, name);
    source.forgetStorePath();
    source.store_path = path;
    source.worker.open(.{ .path = path, .pickle_key = &source.key });
}

/// Makes the store and the key of the account a sign-in opens, or none
/// when the directory refuses, and the account then ends with the program.
fn prepareAccount(source: *Source) Allocator.Error!?Worker.Store {
    const accounts = source.accounts orelse return null;
    const name = accounts.create() catch |err| {
        log.err("cannot make the account's store: {t}; it ends with the program", .{err});
        return null;
    };
    Accounts.makeKey(source.io, &source.key) catch |err| {
        log.err("no entropy for the pickle key: {t}; the account ends with the program", .{err});
        accounts.remove(name);
        return null;
    };
    source.has_key = true;
    source.account = name;
    source.is_restoring = false;
    source.forgetStorePath();
    source.store_path = try accounts.storePath(source.gpa, name);
    return .{ .path = source.store_path.?, .pickle_key = &source.key };
}

/// Follows what `update` means for the account on disk: a sign-in keeps
/// it and asks the desktop to keep its key, a failed one deletes it, and a
/// sign-out deletes it with its key. An account that does not open stays. A
/// room that the user left loses its draft.
fn followAccount(source: *Source, update: Worker.Update) Allocator.Error!void {
    const accounts = source.accounts orelse return;
    switch (update) {
        .signed_in => |session| {
            const name = source.account orelse return;
            source.forgetStorePath();
            if (source.is_restoring) {
                source.is_restoring = false;
                return source.forgetKey();
            }
            accounts.setLast(name) catch |err| log.err("cannot name the account for the next launch: {t}", .{err});
            source.label = std.mem.print(&source.label_buffer, "Akroma: the key of {s}", .{session.user_id}) catch "Akroma: an account's key";
            try source.asks.append(source.gpa, .{ .kind = .store, .account = name });
        },
        .sign_in_failed => {
            const name = source.account orelse return;
            accounts.remove(name);
            source.account = null;
            source.forgetStorePath();
            source.forgetKey();
        },
        .restore_failed => |failure| {
            source.forgetStorePath();
            source.forgetKey();
            source.is_restoring = false;
            switch (failure) {
                // What keeps it from opening may pass, so it stays the
                // account that the next launch opens.
                .unopened => source.account = null,
                .no_session => try source.removeAccount(),
            }
        },
        .signed_out => try source.removeAccount(),
        .room => |room_update| if (room_update.membership == .leave) try source.worker.drafts.put(room_update.id, null),
        else => {},
    }
}

/// Deletes the account's store, its key and the name of the last account.
fn removeAccount(source: *Source) Allocator.Error!void {
    const accounts = source.accounts.?;
    const name = source.account orelse return;
    accounts.remove(name);
    accounts.setLast(null) catch |err| log.err("cannot forget the last account: {t}", .{err});
    try source.asks.append(source.gpa, .{ .kind = .delete, .account = name });
    source.account = null;
}

fn forgetKey(source: *Source) void {
    std.crypto.secureZero(u8, &source.key);
    source.has_key = false;
}

fn forgetStorePath(source: *Source) void {
    const path = source.store_path orelse return;
    source.gpa.free(path);
    source.store_path = null;
}

/// When the source next has something to do: never by the clock, since its
/// worker wakes the loop.
pub fn nextDue(source: *const Source, model: *const Model) ?i64 {
    _ = source;
    _ = model;
    return null;
}

/// Hands the worker what the views asked, and writes what it answered into
/// the model.
pub fn serve(source: *Source, model: *Model, now_ms: i64) Allocator.Error!void {
    try source.handRequests(model, now_ms);
    try source.worker.takeReady(&source.batches);
    defer {
        for (source.batches.items) |batch| batch.destroy(source.gpa);
        source.batches.clearRetainingCapacity();
    }
    for (source.batches.items) |batch| {
        for (batch.updates.items) |*update| {
            try source.followAccount(update.*);
            switch (update.*) {
                // The model takes the recovery key from the batch.
                .trust => |*answer| try trust.apply(model, answer),
                else => try apply(model, update.*),
            }
        }
    }
    // The answer for one picture of a pack asks for the next.
    try source.handRequests(model, now_ms);
}

/// Hands over the drafts that the model asks to keep, which are on the disk
/// before the worker sends anything asked later, and at the latest when
/// `deinit` returns.
pub fn handDrafts(source: *Source, model: *Model) Allocator.Error!void {
    while (model.takeDraft()) |change| {
        defer if (change.json) |json| model.gpa.free(json);
        const r = model.room(change.room) orelse continue;
        try source.worker.drafts.put(r.id, change.json);
    }
}

fn handRequests(source: *Source, model: *Model, now_ms: i64) Allocator.Error!void {
    try source.handDrafts(model);
    try model.takeRequests(&source.requests);
    if (source.requests.items.len == 0) return;
    source.jobs.clearRetainingCapacity();
    for (source.requests.items) |request| {
        if (request == .typing and !source.takesTyping(request.typing, now_ms)) continue;
        const store = if (request == .sign_in) try source.prepareAccount() else null;
        try source.jobs.append(source.gpa, .{ .request = request, .room_id = roomIdOf(model, request), .store = store });
    }
    try source.worker.hand(source.jobs.items);
}

/// Whether the worker must hear of `typing`: the user started or stopped,
/// moved to another room, or typed on for as long as the server's notice
/// stands before it is renewed. `Client.setTyping` sends nothing for any
/// other, which would cancel the sync for nothing.
fn takesTyping(source: *Source, typing: @FieldType(Model.Request, "typing"), now_ms: i64) bool {
    if (source.typing) |last| {
        const is_same = last.request.room == typing.room and last.request.is_typing == typing.is_typing;
        if (is_same and (!typing.is_typing or now_ms - last.at_ms < Worker.typing_renew_ms)) return false;
    } else if (!typing.is_typing) return false;
    source.typing = .{ .request = typing, .at_ms = now_ms };
    return true;
}

/// The id of the room `request` names, or an empty one.
fn roomIdOf(model: *const Model, request: Model.Request) []const u8 {
    const key = switch (request) {
        // A pack names its room by its id.
        .sign_in, .sign_out, .create, .trust, .upload_picture, .save_pack, .delete_pack, .use_pack => return "",
        inline else => |named| named.room,
    };
    const r = model.room(key) orelse return "";
    return r.id;
}

fn apply(model: *Model, update: Worker.Update) Allocator.Error!void {
    switch (update) {
        .signed_in => |session| model.finishSignIn(.{
            .homeserver = try model.keep(session.homeserver),
            .user_id = try model.keep(session.user_id),
            .device_id = try model.keep(session.device_id),
            .display_name = try model.keep(session.display_name),
            .avatar = try keepPicture(model, null, session.avatar),
            .plain_store = session.plain_store,
        }),
        .sign_in_failed => |failure| model.refuseSignIn(failure),
        .encrypting => model.beginEncrypting(),
        .restore_failed => |failure| model.failRestore(switch (failure) {
            .unopened => |unopened| unopened,
            .no_session => null,
        }),
        .profile => |profile| {
            model.setDisplayName(try model.keep(profile.display_name));
            const old = if (model.session) |session| session.avatar else null;
            model.setAvatar(try keepPicture(model, old, profile.avatar));
        },
        .signed_out => model.finishSignOut(),
        .room => |room_update| try applyRoom(model, room_update),
        .packs => |packs| try model.setPacks(packs),
        .picture_uploaded => |uploaded| try model.finishPicture(uploaded.serial, .{
            .url = try model.keep(uploaded.picture.url),
            .info = try model.keep(uploaded.picture.info),
        }),
        .pack_saved => |place| try model.finishPack(place),
        .pack_failed => |failed| model.failPack(failed.failure, failed.picture),
        .pack_use_failed => |failed| try model.failUsePack(failed.place, failed.is_on, failed.failure),
        .sent => |sent| {
            const r = model.roomById(sent.room_id) orelse return;
            if (sent.content) |content| model.setSentContent(r, sent.transaction_id, try keepContent(model, r, content));
            model.confirmSent(r, sent.transaction_id, try model.keep(sent.event_id), sent.ts);
        },
        .upload_progress => |progress| {
            const r = model.roomById(progress.room_id) orelse return;
            model.progressUpload(r, progress.transaction_id, progress.sent, progress.size);
        },
        .send_failed => |failed| {
            const r = model.roomById(failed.room_id) orelse return;
            model.failSent(r, failed.transaction_id);
        },
        .created => |room_update| {
            try applyRoom(model, room_update);
            if (model.roomById(room_update.id)) |r| model.finishCreate(r);
        },
        .create_failed => |failure| model.refuseCreate(failure),
        .invited => |failure| model.finishInvite(failure),
        // `serve` hands the answers of trust to `trust.apply`.
        .trust => unreachable,
        .page => |page| {
            const r = model.roomById(page.room_id) orelse return;
            try applyPage(model, r, page.happenings);
            r.has_more = page.has_more;
            r.is_paginating = false;
            r.touch();
            model.touch();
        },
    }
}

fn applyRoom(model: *Model, update: Worker.RoomUpdate) Allocator.Error!void {
    const r = model.roomById(update.id) orelse r: {
        if (update.membership == .leave) return;
        const state = update.state orelse Worker.RoomUpdate.State{ .name = update.id, .topic = null, .encryption = null, .is_direct = false };
        break :r try model.addRoom(.{
            .id = try model.keep(update.id),
            .name = try model.keep(state.name),
            .membership = update.membership,
            .is_direct = state.is_direct,
        });
    };
    if (r.membership != update.membership) {
        try model.setMembership(r, update.membership);
        if (update.membership == .leave) return;
    }
    if (update.state) |state| {
        if (!std.mem.eql(u8, r.name, state.name)) r.name = try model.keep(state.name);
        r.topic = try keepOptional(model, r.topic, state.topic);
        r.encryption = try keepOptional(model, r.encryption, state.encryption);
        r.is_direct = state.is_direct;
        r.avatar = try keepPicture(model, r.avatar, state.avatar);
    }
    const arena = model.arena();
    if (update.members) |members| {
        r.members.clearRetainingCapacity();
        try r.members.ensureUnusedCapacity(arena, members.len);
        var joined: u32 = 0;
        var invited: u32 = 0;
        for (members) |m| {
            r.members.appendAssumeCapacity(try keepMember(model, m));
            switch (m.membership) {
                .join => joined += 1,
                .invite => invited += 1,
                .leave => {},
            }
        }
        r.joined_member_count = joined;
        r.invited_member_count = invited;
    }
    if (update.draft) |draft| r.draft = try draft.clone(arena);
    if (update.inviter) |inviter| r.inviter = try keepMember(model, inviter);
    if (update.allowed) |allowed| r.allowed = allowed;
    if (update.packs) |packs| {
        try model.setRoomPacks(r, packs.own);
        try model.setSpace(r, packs.space);
    }
    if (update.is_reset) r.reset();
    const first_new = r.items.items.len;
    for (update.happenings) |happening| try applyHappening(model, r, happening, .append);
    if (update.typing) |typing| {
        // The server sends the account's own notice back, and the account
        // need not be told that it types.
        const own: []const u8 = if (model.session) |session| session.user_id else "";
        var kept: std.ArrayList([]const u8) = .empty;
        defer kept.deinit(model.gpa);
        for (typing) |user_id| {
            if (std.mem.eql(u8, user_id, own)) continue;
            try kept.append(model.gpa, try keepUser(model, r, user_id));
        }
        try r.setTyping(arena, kept.items);
    }
    if (update.receipts) |receipts| {
        for (receipts) |receipt| try r.setReceipt(arena, try keepUser(model, r, receipt.user_id), receipt.event_id);
    }
    if (update.unread) |unread| {
        if (update.is_live and unread.notifications > r.notification_count) {
            if (newestFromOthers(model, r, first_new)) |item| try model.alerts.append(model.gpa, .{
                .room = r.key,
                .serial = item.serial,
                .is_highlight = unread.highlights > r.highlight_count,
            });
        }
        r.setUnread(unread.notifications, unread.highlights);
    }
    r.touch();
    if (r.membership == .join) model.sortRooms(r);
    model.touch();
}

/// The newest message from `first` on that someone else sent, which is
/// what a notification of the room says.
fn newestFromOthers(model: *const Model, r: *const Room, first: usize) ?*const Room.Item {
    const own = model.userId();
    var i = r.items.items.len;
    while (i > first) {
        i -= 1;
        const item = &r.items.items[i];
        if (item.isMessage() and !std.mem.eql(u8, item.sender, own)) return item;
    }
    return null;
}

/// The model's copy of `m`, whose name is its id when it has no other.
fn keepMember(model: *Model, m: Room.Member) Allocator.Error!Room.Member {
    var kept = m;
    kept.user_id = try model.keep(m.user_id);
    kept.display_name = if (std.mem.eql(u8, m.display_name, m.user_id)) kept.user_id else try model.keep(m.display_name);
    kept.avatar = try keepPicture(model, null, m.avatar);
    return kept;
}

/// `old` when it names the picture `new` names, else a copy of `new`, so
/// that a room's state that moved for another reason copies no avatar.
fn keepPicture(model: *Model, old: ?Room.Picture, new: ?Room.Picture) Allocator.Error!?Room.Picture {
    const picture = new orelse return null;
    if (old) |had| if (had.source != null and picture.source != null and had.source.?.eql(picture.source.?)) return had;
    var kept = picture;
    if (picture.bytes.len != 0) kept.bytes = try model.keep(picture.bytes);
    if (picture.source) |source| kept.source = try source.clone(model.arena());
    return kept;
}

/// `old` when it reads as `new`, else a copy of `new`.
fn keepOptional(model: *Model, old: ?[]const u8, new: ?[]const u8) Allocator.Error!?[]const u8 {
    const bytes = new orelse return null;
    if (old) |had| if (std.mem.eql(u8, had, bytes)) return had;
    return try model.keep(bytes);
}

/// The model's copy of `user_id`: the member's, when the room has one, so
/// that a receipt or a typing notice copies nothing.
fn keepUser(model: *Model, r: *const Room, user_id: []const u8) Allocator.Error![]const u8 {
    if (r.member(user_id)) |m| return m.user_id;
    return model.keep(user_id);
}

/// How many of a room's newest items a message from the server is checked
/// against, which finds the echo of one this client sent, as it comes soon
/// after the message.
const echo_reach = 64;

fn applyHappening(model: *Model, r: *Room, happening: Worker.Happening, comptime place: enum { append, page }) Allocator.Error!void {
    const arena = model.arena();
    switch (happening) {
        .message => |item| {
            if (place == .page) unreachable;
            const items = r.items.items;
            for (items[items.len -| echo_reach..]) |held| {
                if (!std.mem.eql(u8, held.event_id, item.event_id)) continue;
                // The echo of a message this client sent, which carries the
                // server's time for it.
                if (held.ts != item.ts) model.confirmSent(r, held.event_id, held.event_id, item.ts);
                return;
            }
            _ = try r.append(arena, try keepItem(model, r, item));
        },
        .edit => |edit| {
            const index = r.findItem(edit.event_id) orelse return;
            if (r.items.items[index].body()) |body| if (std.mem.eql(u8, body, edit.body)) return;
            const formatted = if (edit.formatted) |tree| try tree.clone(model.arena()) else null;
            r.edit(index, try model.keep(edit.body), formatted);
        },
        .reaction => |reaction| {
            const index = r.findItem(reaction.event_id) orelse return;
            if (r.hasReaction(index, reaction.key, reaction.sender)) return;
            _ = try r.toggleReaction(arena, index, try model.keep(reaction.key), try keepUser(model, r, reaction.sender));
        },
        .unreaction => |reaction| {
            const index = r.findItem(reaction.event_id) orelse return;
            if (!r.hasReaction(index, reaction.key, reaction.sender)) return;
            _ = try r.toggleReaction(arena, index, reaction.key, reaction.sender);
        },
        .redaction => |redaction| {
            const index = r.findItem(redaction.event_id) orelse return;
            if (r.items.items[index].content == .redacted) return;
            r.redact(index);
        },
    }
}

/// Puts the messages of a page in front of the room's first, then applies
/// the changes the page holds to the messages it changes.
fn applyPage(model: *Model, r: *Room, happenings: []const Worker.Happening) Allocator.Error!void {
    var older: std.ArrayList(Room.Item) = .empty;
    defer older.deinit(model.gpa);
    for (happenings) |happening| switch (happening) {
        .message => |item| try older.append(model.gpa, try keepItem(model, r, item)),
        else => {},
    };
    if (older.items.len != 0) try r.prepend(model.arena(), older.items);
    for (happenings) |happening| switch (happening) {
        .message => {},
        else => try applyHappening(model, r, happening, .page),
    };
}

/// A copy of `item` whose strings live in the model.
pub fn keepItem(model: *Model, r: *const Room, item: Room.Item) Allocator.Error!Room.Item {
    var kept = item;
    kept.event_id = try model.keep(item.event_id);
    kept.sender = try keepUser(model, r, item.sender);
    if (item.reply_to) |id| kept.reply_to = try model.keep(id);
    kept.content = try keepContent(model, r, item.content);
    return kept;
}

/// A copy of `content` whose strings live in the model.
fn keepContent(model: *Model, r: *const Room, content: Room.Content) Allocator.Error!Room.Content {
    var kept = content;
    switch (kept) {
        .text, .emote, .notice => |*text| {
            text.body = try model.keep(text.body);
            if (text.formatted) |tree| text.formatted = try tree.clone(model.arena());
        },
        .image => |*image| {
            if (image.caption) |caption| image.caption = try model.keep(caption);
            image.picture = (try keepPicture(model, null, image.picture)).?;
            if (image.file) |file| image.file = try file.clone(model.arena());
        },
        .sticker => |*sticker| {
            sticker.body = try model.keep(sticker.body);
            sticker.picture = (try keepPicture(model, null, sticker.picture)).?;
            sticker.info = try model.keep(sticker.info);
        },
        .file, .video, .audio => |*attachment| attachment.* = try attachment.clone(model.arena()),
        .membership => |*change| {
            if (change.target) |target| change.target = try keepUser(model, r, target);
            if (change.name) |name| change.name = try model.keep(name);
        },
        .redacted, .unreadable => {},
    }
    return kept;
}

const testing = std.testing;
const fake = @import("fake");
const matrix = @import("matrix");

/// A world of matrix-sdk's fake homeserver, `fake.World.initSmall`: alice
/// in "The Garden" (60 messages, a receipt, typing, an unread count), the
/// encrypted "Vault", a direct chat with bob, and an invite to "Party".
const Server = struct {
    world: fake.World,
    hs: *fake.Homeserver,
    url_buffer: [64]u8,

    fn start() !*Server {
        const s = try testing.allocator.create(Server);
        errdefer testing.allocator.destroy(s);
        s.world = try fake.World.initSmall(testing.allocator);
        errdefer s.world.deinit();
        s.hs = try fake.Homeserver.start(testing.allocator, testing.io, &s.world, 0);
        return s;
    }

    fn stop(s: *Server) void {
        s.hs.stop();
        s.world.deinit();
        testing.allocator.destroy(s);
    }

    fn url(s: *Server) []const u8 {
        return s.hs.url(&s.url_buffer);
    }

    fn say(s: *Server, room_id: []const u8, sender: []const u8, body: []const u8) !void {
        const world = s.hs.lock();
        defer s.hs.unlock();
        _ = try world.say(world.findRoom(room_id).?, sender, body);
    }

    fn setProfile(s: *Server, user_id: []const u8, display_name: []const u8) !void {
        const world = s.hs.lock();
        defer s.hs.unlock();
        try world.setProfile(user_id, display_name, null);
    }

    /// Sets the account data `event_type` of alice.
    fn setAccountData(s: *Server, event_type: []const u8, content: []const u8) !void {
        const world = s.hs.lock();
        defer s.hs.unlock();
        try world.setAccountData(null, "@alice:fake.local", event_type, content);
    }

    /// Sends the state event of `event_type` with an empty state key.
    fn setState(s: *Server, room_id: []const u8, sender: []const u8, event_type: []const u8, content: []const u8) !void {
        return s.setKeyedState(room_id, sender, event_type, "", content);
    }

    fn setKeyedState(s: *Server, room_id: []const u8, sender: []const u8, event_type: []const u8, state_key: []const u8, content: []const u8) !void {
        const world = s.hs.lock();
        defer s.hs.unlock();
        _ = try world.addEvent(world.findRoom(room_id).?, .{ .type = event_type, .sender = sender, .state_key = state_key, .content = content });
    }
};

/// Serves `model` until `isDone` says so, or fails after a minute.
fn serveUntil(source: *Source, model: *Model, context: anytype, comptime isDone: fn (@TypeOf(context), *Model) bool) !void {
    for (0..12_000) |_| {
        try source.serve(model, 0);
        if (isDone(context, model)) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn isSignedIn(_: void, model: *Model) bool {
    return model.session != null and model.rooms.items.len >= 4;
}

/// A model signed in as alice, with the rooms of the first sync.
fn signInAlice(source: *Source, model: *Model, s: *Server) !void {
    try model.requestSignIn(s.url(), "alice", "wonderland");
    try serveUntil(source, model, {}, isSignedIn);
}

const garden_id = "!garden:fake.local";
const chat_id = "!chat:fake.local";

test "alice signs in, and the first sync fills her rooms" {
    const s = try Server.start();
    defer s.stop();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 200 });
    defer source.deinit();

    try signInAlice(&source, &model, s);
    try testing.expectEqualStrings("@alice:fake.local", model.userId());
    try testing.expectEqual(1, model.invites.items.len);
    try testing.expectEqualStrings("Party", model.invites.items[0].name);
    const garden = model.roomById(garden_id).?;
    try testing.expectEqualStrings("The Garden", garden.name);
    try testing.expectEqualStrings("Flowers and \"weeds\"", garden.topic.?);
    try testing.expectEqualStrings("garden message 59", garden.latest().?.body().?);
    try testing.expectEqual(4, garden.notification_count);
    try testing.expectEqual(3, garden.joined_member_count);
    try testing.expectEqualStrings("@carol:fake.local", garden.typing.items[0]);
    try testing.expectEqualStrings("@bob:fake.local", garden.latest().?.readers.items[0]);
    try testing.expect(model.roomById(chat_id).?.is_direct);
    try testing.expect(model.roomById("!vault:fake.local").?.encryption != null);
}

fn isSignedOut(_: void, model: *Model) bool {
    return model.session == null;
}

fn isRestored(_: void, model: *Model) bool {
    return !model.sign_in.is_restoring;
}

/// What keeps the account of the last run from opening.
const Obstacle = enum {
    /// A directory in the store's place.
    not_a_file,
    /// A byte of the store that changed.
    damaged,
    /// The key of another account.
    wrong_key,
    /// No key, neither in the Secret Service nor in a file.
    no_key,

    /// Puts the obstacle in the way of the account `name`, or takes it away.
    fn set(obstacle: Obstacle, accounts: *Accounts, name: Accounts.Name, key: *const Accounts.Key, is_there: bool) !void {
        const io = testing.io;
        var dir = try accounts.handle.openDir(io, &name, .{});
        defer dir.close(io);
        switch (obstacle) {
            .not_a_file => if (is_there) {
                try dir.rename("store.db", dir, "aside", io);
                try dir.createDir(io, "store.db", .default_dir);
            } else {
                try dir.deleteDir(io, "store.db");
                try dir.rename("aside", dir, "store.db", io);
            },
            .damaged => {
                const file = try dir.openFile(io, "store.db", .{ .mode = .read_write });
                defer file.close(io);
                var byte: [1]u8 = undefined;
                _ = try file.readPositionalAll(io, &byte, 1000);
                byte[0] ^= 1;
                try file.writePositionalAll(io, &byte, 1000);
            },
            .wrong_key => {
                var other: Accounts.Key = undefined;
                try Accounts.makeKey(io, &other);
                try accounts.writeKey(name, if (is_there) &other else key);
            },
            .no_key => if (is_there) try dir.deleteFile(io, "pickle-key") else try accounts.writeKey(name, key),
        }
    }
};

test "an account whose store or key is out of reach stays on disk, and opens at a later launch" {
    const s = try Server.start();
    defer s.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    var accounts: Accounts = try .open(testing.allocator, testing.io, .{ .data_home = data_home });
    defer accounts.close(testing.allocator);
    var run: Run = undefined;
    {
        try run.start(&accounts, .{ .failed = error.NoSessionBus });
        defer run.end();
        try signInAlice(&run.source, &run.model, s);
        run.source.asks.clearRetainingCapacity();
        try run.source.answerSecret(&run.model, .{ .id = key_store, .result = .{ .failed = error.NoSessionBus } });
    }

    const name = accounts.readLast().?;
    var key: Accounts.Key = undefined;
    try testing.expect(accounts.readKey(name, &key));
    for (std.enums.values(Obstacle)) |obstacle| for ([_]bool{ true, false }) |is_there| {
        try obstacle.set(&accounts, name, &key, is_there);
        try run.start(&accounts, .missing);
        defer run.end();
        const last = accounts.readLast() orelse return error.AccountDeleted;
        try testing.expectEqualStrings(&name, &last);
        try testing.expectEqual(!is_there, run.model.session != null);
        const why: ?Model.SignIn.Unopened = if (!is_there) null else if (obstacle == .no_key) .no_key else .unreadable;
        try testing.expectEqual(why, run.model.sign_in.unopened);
        // The desktop keeps the key too.
        for (run.source.asks.items) |asked| try testing.expect(asked.kind != .delete);
    };
}

test "an account of a version that kept its messages in plain text is encrypted when it opens" {
    const io = testing.io;
    const s = try Server.start();
    defer s.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    var accounts: Accounts = try .open(testing.allocator, io, .{ .data_home = data_home });
    defer accounts.close(testing.allocator);
    const name = try accounts.create();
    var key: Accounts.Key = undefined;
    try Accounts.makeKey(io, &key);
    try accounts.writeKey(name, &key);
    try accounts.setLast(name);
    const store_path = try accounts.storePath(testing.allocator, name);
    defer testing.allocator.free(store_path);

    var token_buffer: [256]u8 = undefined;
    const token = token: {
        var former: matrix.Client = try .init(testing.allocator, io, .{ .store_path = store_path });
        defer former.deinit();
        try former.discover(s.url());
        try former.login(.{ .user = "alice", .password = "wonderland" });
        _ = try former.sync(.{});
        // The store cannot be encrypted while another program has it open.
        var run: Run = undefined;
        try run.start(&accounts, .missing);
        defer run.end();
        try testing.expectEqual(.in_use, run.model.sign_in.unopened.?);
        try testing.expect(!run.model.sign_in.is_encrypting);
        break :token try std.mem.print(&token_buffer, "{s}", .{former.access_token.?});
    };
    for ([_][]const u8{ "garden message 59", token }) |words| try testing.expect(try isOnDisk(&accounts, name, words));

    // A disk without room for the encrypted copy leaves it in plain text.
    for (0..2) |_| {
        var run: Run = undefined;
        try run.startOn(full_disk.init(), &accounts, .missing);
        defer run.end();
        try testing.expectEqual(.no_space, run.model.session.?.plain_store.?);
        try testing.expectEqualStrings("garden message 59", run.model.roomById(garden_id).?.latest().?.body().?);
        try testing.expect(try isOnDisk(&accounts, name, "garden message 59"));
    }

    for (0..2) |_| {
        var run: Run = undefined;
        try run.start(&accounts, .missing);
        defer run.end();
        try testing.expectEqual(null, run.model.session.?.plain_store);
        try testing.expectEqualStrings("@alice:fake.local", run.model.userId());
        try testing.expectEqualStrings("garden message 59", run.model.roomById(garden_id).?.latest().?.body().?);
        for ([_][]const u8{ "garden message", "The Garden", token }) |words| try testing.expect(!try isOnDisk(&accounts, name, words));
    }
}

test "an account whose store is too damaged to encrypt opens in plain text, and says so" {
    const io = testing.io;
    const s = try Server.start();
    defer s.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    var accounts: Accounts = try .open(testing.allocator, io, .{ .data_home = data_home });
    defer accounts.close(testing.allocator);
    const name = try accounts.create();
    var key: Accounts.Key = undefined;
    try Accounts.makeKey(io, &key);
    try accounts.writeKey(name, &key);
    try accounts.setLast(name);
    const store_path = try accounts.storePath(testing.allocator, name);
    defer testing.allocator.free(store_path);
    {
        // A store made without the key is in plain text, and stays so with it
        // while the option says so. Then it has the device's keys too, like
        // the store of an older version.
        var plain: matrix.Client = try .init(testing.allocator, io, .{ .store_path = store_path });
        plain.deinit();
        var former: matrix.Client = try .init(testing.allocator, io, .{
            .store_path = store_path,
            .pickle_key = &key,
            .keep_plain_store = true,
        });
        defer former.deinit();
        try former.discover(s.url());
        try former.login(.{ .user = "alice", .password = "wonderland" });
        _ = try former.sync(.{});
        // The rows of another room are gone while an index still names them.
        try former.store.db.exec(
            \\CREATE TABLE kept AS SELECT * FROM sqlite_schema WHERE name = 'event_by_position';
            \\PRAGMA writable_schema = ON;
            \\DELETE FROM sqlite_schema WHERE name = 'event_by_position';
            \\PRAGMA writable_schema = RESET;
            \\DELETE FROM event WHERE room = (SELECT id FROM room WHERE room_id = '!chat:fake.local');
            \\PRAGMA writable_schema = ON;
            \\INSERT INTO sqlite_schema SELECT * FROM kept;
            \\DROP TABLE kept;
        , null);
    }

    for (0..2) |_| {
        var run: Run = undefined;
        try run.start(&accounts, .missing);
        defer run.end();
        try testing.expectEqual(.damaged, run.model.session.?.plain_store.?);
        try testing.expectEqualStrings("garden message 59", run.model.roomById(garden_id).?.latest().?.body().?);
        // It reads and writes encrypted messages all the same.
        try testing.expect(run.source.worker.client.crypto != null);
        try testing.expect(try isOnDisk(&accounts, name, "garden message 59"));
    }

    // Once it can be encrypted, it is, and nothing is said.
    {
        var repaired: matrix.Client = try .init(testing.allocator, io, .{
            .store_path = store_path,
            .pickle_key = &key,
            .keep_plain_store = true,
        });
        defer repaired.deinit();
        try repaired.store.db.exec("REINDEX", null);
    }
    var run: Run = undefined;
    try run.start(&accounts, .missing);
    defer run.end();
    try testing.expectEqual(null, run.model.session.?.plain_store);
    try testing.expect(!try isOnDisk(&accounts, name, "garden message"));
}

test "an account opens at the next launch from its store, and a sign-out deletes it" {
    const s = try Server.start();
    defer s.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    var accounts: Accounts = try .open(testing.allocator, testing.io, .{ .data_home = data_home });
    defer accounts.close(testing.allocator);

    {
        var model: Model = .init(testing.allocator);
        defer model.deinit();
        var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 200 });
        defer source.deinit();
        try source.keepAccounts(&model, &accounts);
        try testing.expect(!model.sign_in.is_restoring);
        try signInAlice(&source, &model, s);
        // The source asks the desktop to keep the key, and a desktop with
        // no Secret Service leaves it in a file.
        try testing.expectEqual(key_store, source.asks.items[0].id());
        source.asks.clearRetainingCapacity();
        try source.answerSecret(&model, .{ .id = key_store, .result = .{ .failed = error.NoSessionBus } });
        try testing.expect(!source.has_key);
    }

    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 200 });
    defer source.deinit();
    try source.keepAccounts(&model, &accounts);
    try testing.expect(model.sign_in.is_restoring);
    var desktop: Desktop = .{};
    try source.askDesktop(&desktop);
    try testing.expectEqual(1, desktop.len);
    try testing.expectEqual(key_lookup, desktop.ids[0]);
    // A key stored under another application is found too.
    try testing.expect(desktop.is_by_account[0]);
    try source.answerSecret(&model, .{ .id = key_lookup, .result = .{ .failed = error.NoSessionBus } });
    try serveUntil(&source, &model, {}, isSignedIn);
    try testing.expect(!model.sign_in.is_restoring);
    try testing.expectEqualStrings("@alice:fake.local", model.userId());
    // The rooms and their newest messages came from the store, with no
    // sync between.
    const garden = model.roomById(garden_id).?;
    try testing.expectEqualStrings("The Garden", garden.name);
    try testing.expectEqualStrings("garden message 59", garden.latest().?.body().?);
    try testing.expectEqualStrings("Party", model.invites.items[0].name);

    const name = source.account.?;
    try model.signOut();
    try serveUntil(&source, &model, {}, isSignedOut);
    try testing.expectEqual(null, accounts.readLast());
    try testing.expectError(error.FileNotFound, accounts.handle.openDir(testing.io, &name, .{}));
    try source.askDesktop(&desktop);
    try testing.expectEqual(2, desktop.len);
    try testing.expectEqual(key_delete, desktop.ids[1]);
    try testing.expectEqualStrings(&name, &desktop.accounts[1]);
    try testing.expect(desktop.is_by_account[1]);
}

fn hasSecurity(_: void, model: *Model) bool {
    return model.trust.security != null;
}

test "the rooms of an account that opens show before the server answers" {
    const s = try Server.start();
    defer s.stop();
    try s.setProfile("@carol:fake.local", "Carol Singer");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    var accounts: Accounts = try .open(testing.allocator, testing.io, .{ .data_home = data_home });
    defer accounts.close(testing.allocator);
    var run: Run = undefined;
    {
        try run.start(&accounts, .{ .failed = error.NoSessionBus });
        defer run.end();
        try signInAlice(&run.source, &run.model, s);
        run.source.asks.clearRetainingCapacity();
        try run.source.answerSecret(&run.model, .{ .id = key_store, .result = .{ .failed = error.NoSessionBus } });
    }
    try s.setProfile("@alice:fake.local", "Alice Liddell");
    {
        // The server takes requests and answers none.
        _ = s.hs.lock();
        defer s.hs.unlock();
        try run.start(&accounts, .missing);
        {
            errdefer run.end();
            try testing.expectEqualStrings("alice", run.model.session.?.display_name);
            try testing.expectEqualStrings("garden message 59", run.model.roomById(garden_id).?.latest().?.body().?);
            try testing.expectEqualStrings("@carol:fake.local", run.model.invites.items[0].inviter.?.display_name);
            try testing.expectEqual(null, run.model.trust.security);
        }
        // The program ends without the answers too.
        const began = std.Io.Clock.awake.now(testing.io);
        run.end();
        try testing.expect(began.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 5000);
    }
    try run.start(&accounts, .missing);
    defer run.end();
    try serveUntil(&run.source, &run.model, {}, hasSecurity);
    try testing.expectEqualStrings("Alice Liddell", run.model.session.?.display_name);
    try testing.expectEqualStrings("Carol Singer", run.model.invites.items[0].inviter.?.display_name);
    try testing.expectEqual(4, run.model.rooms.items.len);
}

/// A run of the program on the accounts of a directory, whose pickle key is
/// in a file, or in none.
const Run = struct {
    model: Model,
    source: Source,

    /// `answer` is what the Secret Service says of the key.
    fn start(run: *Run, accounts: *Accounts, answer: zui.desktop.SecretAnswered.Result) !void {
        return run.startOn(testing.io, accounts, answer);
    }

    fn startOn(run: *Run, io: std.Io, accounts: *Accounts, answer: zui.desktop.SecretAnswered.Result) !void {
        run.model = .init(testing.allocator);
        errdefer run.model.deinit();
        run.source = try .init(testing.allocator, io, .{ .timeout_ms = 200 });
        errdefer run.source.deinit();
        try run.source.keepAccounts(&run.model, accounts);
        run.source.asks.clearRetainingCapacity();
        if (!run.source.is_restoring) return;
        try run.source.answerSecret(&run.model, .{ .id = key_lookup, .result = answer });
        try serveUntil(&run.source, &run.model, {}, isRestored);
    }

    fn end(run: *Run) void {
        run.source.deinit();
        run.model.deinit();
    }
};

/// `testing.io` on a disk that has no room for the encrypted copy of a store.
const full_disk = struct {
    var vtable: std.Io.VTable = undefined;

    fn init() std.Io {
        vtable = testing.io.vtable.*;
        vtable.dirCreateFile = dirCreateFile;
        return .{ .userdata = testing.io.userdata, .vtable = &vtable };
    }

    fn dirCreateFile(userdata: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
        if (std.mem.endsWith(u8, sub_path, "-encrypting")) return error.NoSpaceLeft;
        return testing.io.vtable.dirCreateFile(userdata, dir, sub_path, options);
    }
};

/// How many drafts the account `name` has on the disk.
fn countDrafts(accounts: *Accounts, name: Accounts.Name) !usize {
    var account = try accounts.handle.openDir(testing.io, &name, .{});
    defer account.close(testing.io);
    var dir = try account.openDir(testing.io, "drafts", .{ .iterate = true });
    defer dir.close(testing.io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(testing.io)) |_| count += 1;
    return count;
}

/// Whether a file of the account `name` holds `words`.
fn isOnDisk(accounts: *Accounts, name: Accounts.Name, words: []const u8) !bool {
    var account = try accounts.handle.openDir(testing.io, &name, .{ .iterate = true });
    defer account.close(testing.io);
    var walker = try account.walk(testing.allocator);
    defer walker.deinit(testing.io);
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind != .file) continue;
        const bytes = try entry.dir.readFileAlloc(testing.io, entry.basename, testing.allocator, .unlimited);
        defer testing.allocator.free(bytes);
        if (std.mem.find(u8, bytes, words) != null) return true;
    }
    return false;
}

test "drafts open again with their rooms, encrypted on the disk, until they are sent, their room is left, or the account signs out" {
    const s = try Server.start();
    defer s.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    var accounts: Accounts = try .open(testing.allocator, testing.io, .{ .data_home = data_home });
    defer accounts.close(testing.allocator);
    var run: Run = undefined;
    const reply: Model.Draft = .{
        .text = "tulips :rose:",
        .caret = 6,
        .anchor = 2,
        .emoticons = &.{.{ .key = "rose", .image = .{ .source = "mxc://fake.local/rose", .alt = "rose", .title = "rose", .is_emoticon = true } }},
        .reply_to = "$asked",
    };
    const edit: Model.Draft = .{ .text = "mended words", .caret = 12, .anchor = 12, .editing = "$sent" };
    {
        try run.start(&accounts, .{ .failed = error.NoSessionBus });
        defer run.end();
        try signInAlice(&run.source, &run.model, s);
        try run.source.answerSecret(&run.model, .{ .id = key_store, .result = .{ .failed = error.NoSessionBus } });
        try run.model.keepDraft(run.model.roomById(garden_id).?, .{ .text = "daisies" });
        try run.model.keepDraft(run.model.roomById(garden_id).?, reply);
        try run.model.keepDraft(run.model.roomById(chat_id).?, edit);
        try run.model.keepDraft(run.model.roomById(vault_id).?, .{ .text = "the combination" });
        try run.source.handDrafts(&run.model);
    }
    const name = accounts.readLast().?;
    try testing.expectEqual(3, try countDrafts(&accounts, name));
    for ([_][]const u8{ "garden message", "daisies", "tulips", "mended words", "combination", "$asked" }) |words| {
        try testing.expect(!try isOnDisk(&accounts, name, words));
    }
    {
        try run.start(&accounts, .{ .failed = error.NoSessionBus });
        defer run.end();
        const chat = run.model.roomById(chat_id).?;
        try testing.expectEqualDeep(reply, run.model.roomById(garden_id).?.draft.?);
        try testing.expectEqualDeep(edit, chat.draft.?);
        // What goes out takes its draft along, while the program still runs.
        try run.model.keepDraft(chat, .{});
        try run.model.sendText(chat, "hello bob", .{});
        try serveUntil(&run.source, &run.model, chat, isSent);
        try testing.expectEqual(2, try countDrafts(&accounts, name));
        try run.model.leave(run.model.roomById(vault_id).?, .{});
        try serveUntil(&run.source, &run.model, {}, isVaultGone);
        run.source.worker.drafts.flush();
        try testing.expectEqual(1, try countDrafts(&accounts, name));
    }
    try run.start(&accounts, .{ .failed = error.NoSessionBus });
    defer run.end();
    try testing.expectEqual(null, run.model.roomById(chat_id).?.draft);
    try testing.expectEqualDeep(reply, run.model.roomById(garden_id).?.draft.?);
    try run.model.keepDraft(run.model.roomById(garden_id).?, .{ .text = "too late" });
    try run.model.signOut();
    try serveUntil(&run.source, &run.model, {}, isSignedOut);
    try testing.expectError(error.FileNotFound, accounts.handle.openDir(testing.io, &name, .{}));
}

/// A desktop that keeps the id and the account of each request the source
/// hands it, as zui's `App.ask` takes them.
const Desktop = struct {
    ids: [4]zui.Tape.Id = undefined,
    accounts: [4]Accounts.Name = undefined,
    /// Whether the account is all that the request names.
    is_by_account: [4]bool = undefined,
    len: usize = 0,

    pub fn ask(desktop: *Desktop, id: zui.Tape.Id, request: zui.desktop.Request) Allocator.Error!void {
        const attributes = switch (request) {
            .lookup, .delete => |attributes| attributes,
            .store => |secret| secret.attributes,
            else => unreachable,
        };
        desktop.ids[desktop.len] = id;
        @memcpy(&desktop.accounts[desktop.len], attributes[attributes.len - 1].value);
        desktop.is_by_account[desktop.len] = attributes.len == 1;
        desktop.len += 1;
    }
};

fn isRenamed(name: []const u8, model: *Model) bool {
    return std.mem.eql(u8, model.session.?.display_name, name);
}

test "an invite names who sent it by their profile, and alice's name follows hers" {
    const s = try Server.start();
    defer s.stop();
    try s.setProfile("@carol:fake.local", "Carol Singer");
    try s.setProfile("@alice:fake.local", "Alice Liddell");
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 60_000 });
    defer source.deinit();

    try signInAlice(&source, &model, s);
    try testing.expectEqualStrings("Alice Liddell", model.session.?.display_name);
    // The invite's state holds alice's member event and not carol's, so
    // carol's name comes from her profile.
    const party = model.invites.items[0];
    try testing.expectEqualStrings("@carol:fake.local", party.inviter.?.user_id);
    try testing.expectEqualStrings("Carol Singer", party.inviter.?.display_name);

    // A change of the profile comes as a join in each of alice's rooms.
    try s.setProfile("@alice:fake.local", "Alice");
    try serveUntil(&source, &model, @as([]const u8, "Alice"), isRenamed);
    try testing.expectEqualStrings("Alice", model.roomById(garden_id).?.displayName("@alice:fake.local"));
}

fn isDemoted(r: *Room, _: *Model) bool {
    return !r.allowed.invite;
}

test "the garden's power levels say what alice may do, and who leads it" {
    const s = try Server.start();
    defer s.stop();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 60_000 });
    defer source.deinit();

    try signInAlice(&source, &model, s);
    // Alice made the garden, and its levels give her 100.
    const garden = model.roomById(garden_id).?;
    try testing.expect(garden.allowed.invite and garden.allowed.redact_other);
    try testing.expectEqualStrings("Admin", garden.member("@alice:fake.local").?.role().?);
    try testing.expectEqual(null, garden.member("@bob:fake.local").?.role());

    // Alice hands the garden to bob, and inviting now needs 50, and
    // reacting and sending a sticker 10.
    try s.setState(garden_id, "@alice:fake.local", "m.room.power_levels",
        \\{"users":{"@bob:fake.local":100,"@carol:fake.local":50},"invite":50,"events":{"m.reaction":10,"m.sticker":10}}
    );
    try serveUntil(&source, &model, garden, isDemoted);
    try testing.expect(!garden.allowed.redact_other);
    try testing.expect(!garden.allowed.react);
    try testing.expect(!garden.allowed.send_sticker);
    try testing.expect(garden.allowed.send and garden.allowed.redact_own);
    try testing.expectEqual(null, garden.member("@alice:fake.local").?.role());
    try testing.expectEqualStrings("Admin", garden.member("@bob:fake.local").?.role().?);
    try testing.expectEqualStrings("Moderator", garden.member("@carol:fake.local").?.role().?);
}

/// The names of the packs that a message to the garden may use, in order.
fn packNames(model: *Model, buffer: *[8][]const u8) []const []const u8 {
    const garden = model.roomById(garden_id) orelse return &.{};
    var it = model.packsFor(garden);
    var len: usize = 0;
    while (it.next()) |pack| : (len += 1) buffer[len] = pack.name;
    return buffer[0..len];
}

fn hasPacks(names: []const []const u8, model: *Model) bool {
    var buffer: [8][]const u8 = undefined;
    const found = packNames(model, &buffer);
    if (found.len != names.len) return false;
    for (found, names) |a, b| if (!std.mem.eql(u8, a, b)) return false;
    return true;
}

test "alice's packs come with the first sync, follow their events, and open again from the store" {
    const s = try Server.start();
    defer s.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    var accounts: Accounts = try .open(testing.allocator, testing.io, .{ .data_home = data_home });
    defer accounts.close(testing.allocator);

    // The chat's pack is used everywhere, and the garden's only there. A
    // pack with no name goes by the room's. The vault stands for a space
    // that holds the garden.
    try s.setState(garden_id, "@alice:fake.local", "m.room.image_pack",
        \\{"images":{"rose":{"url":"mxc://fake.local/rose"}}}
    );
    try s.setState(chat_id, "@bob:fake.local", "im.ponies.room_emotes",
        \\{"images":{"wave":{"url":"mxc://fake.local/wave","body":"bob waves"}},"pack":{"display_name":"Bob"}}
    );
    try s.setAccountData("im.ponies.emote_rooms",
        \\{"rooms":{"!elsewhere:fake.local":{"":{}},"!chat:fake.local":{"":{},"none":{}}}}
    );
    try s.setKeyedState(garden_id, "@alice:fake.local", "m.room.image_pack", "herbs",
        \\{"images":{"mint":{"url":"mxc://fake.local/mint"}},"pack":{"display_name":"Herbs"}}
    );
    try s.setKeyedState(garden_id, "@alice:fake.local", "m.space.parent", "!vault:fake.local",
        \\{"canonical":true,"via":["fake.local"]}
    );
    const all = [_][]const u8{ "Mine", "Roses", "Bob", "Herbs", "Shed" };
    {
        var model: Model = .init(testing.allocator);
        defer model.deinit();
        var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 60_000 });
        defer source.deinit();
        try source.keepAccounts(&model, &accounts);
        try signInAlice(&source, &model, s);
        try source.answerSecret(&model, .{ .id = key_store, .result = .{ .failed = error.NoSessionBus } });
        source.asks.clearRetainingCapacity();
        const first = [_][]const u8{ "Bob", "The Garden", "Herbs" };
        try serveUntil(&source, &model, @as([]const []const u8, &first), hasPacks);
        try testing.expectEqualStrings("bob waves", model.packs[0].images[0].body.?);

        // The garden's pack takes a name while alice listens, the space
        // gets a pack, and her account data puts the garden's before bob's.
        try s.setState(garden_id, "@alice:fake.local", "m.room.image_pack",
            \\{"images":{"rose":{"url":"mxc://fake.local/rose"}},"pack":{"display_name":"Roses"}}
        );
        try s.setKeyedState("!vault:fake.local", "@alice:fake.local", "m.room.image_pack", "shed",
            \\{"images":{"spade":{"url":"mxc://fake.local/spade"}},"pack":{"display_name":"Shed"}}
        );
        const renamed = [_][]const u8{ "Bob", "Roses", "Herbs", "Shed" };
        try serveUntil(&source, &model, @as([]const []const u8, &renamed), hasPacks);
        try s.setAccountData("m.image_pack.rooms",
            \\{"rooms":{"!garden:fake.local":{"":{}}}}
        );
        try s.setAccountData("im.ponies.user_emotes",
            \\{"images":{"me":{"url":"mxc://fake.local/me"}},"pack":{"display_name":"Mine"}}
        );
        try serveUntil(&source, &model, @as([]const []const u8, &all), hasPacks);
    }

    // The packs show again from the store, and go with the account.
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 200 });
    defer source.deinit();
    try source.keepAccounts(&model, &accounts);
    source.asks.clearRetainingCapacity();
    try source.answerSecret(&model, .{ .id = key_lookup, .result = .{ .failed = error.NoSessionBus } });
    try serveUntil(&source, &model, @as([]const []const u8, &all), hasPacks);
    try model.signOut();
    try serveUntil(&source, &model, {}, isSignedOut);
    try testing.expectEqual(0, model.packs.len);
}

/// Whether the server took `done` changes of packs, or refused one.
fn isPackAnswered(done: u32, model: *Model) bool {
    return model.saving.failure != null or model.saving.done == done;
}

fn hasTwoPictures(_: void, model: *Model) bool {
    return model.packs.len == 1 and model.packs[0].images.len == 2;
}

const Used = struct { *Server, []const u8 };

/// Whether the server holds exactly the JSON of `expected` as the packs that
/// alice uses in every room.
fn hasUsed(expected: Used, _: *Model) bool {
    const s, const content = expected;
    const world = s.hs.lock();
    defer s.hs.unlock();
    const held = world.getAccountData("@alice:fake.local", "m.image_pack.rooms") orelse return false;
    return std.mem.eql(u8, held, content);
}

test "a change of a pack keeps what the server holds beside it, and uploads its pictures" {
    const s = try Server.start();
    defer s.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const png = try zui.image.encodePng(testing.allocator, 3, 2, &@as([3 * 2 * 4]u8, @splat(200)));
    defer testing.allocator.free(png);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "grey.png", .data = png });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "hello" });
    const picture_path = try tmp.dir.realPathFileAlloc(testing.io, "grey.png", testing.allocator);
    defer testing.allocator.free(picture_path);
    const notes_path = try tmp.dir.realPathFileAlloc(testing.io, "notes.txt", testing.allocator);
    defer testing.allocator.free(notes_path);
    try s.setAccountData("im.ponies.user_emotes",
        \\{"images":{"me":{"url":"mxc://fake.local/me","since":1.50}},"pack":{"display_name":"Mine","attribution":"Ada"}}
    );
    try s.setState(garden_id, "@alice:fake.local", "m.room.image_pack",
        \\{"images":{"rose":{"url":"mxc://fake.local/rose"}}}
    );

    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 60_000 });
    defer source.deinit();
    try signInAlice(&source, &model, s);
    const garden = model.roomById(garden_id).?;
    try testing.expect(garden.allowed.edit_packs.eql(.initMany(&.{ .image_pack, .room_emotes })));
    try testing.expect(model.canEdit(&garden.packs[0]));

    const mine: Model.Pack.Place = .{ .event = .user_emotes };
    var changes = [_]Model.Pack.Edit.Change{
        .{ .edit = .{ .was = "me", .shortcode = "myself", .body = "me" } },
        .{ .add = .{ .serial = 1, .shortcode = "grey", .picture = .{ .local = picture_path } } },
        .{ .add = .{ .serial = 2, .shortcode = "notes", .picture = .{ .local = notes_path } } },
    };
    try model.savePack(.{ .place = mine, .edit = .{ .changes = &changes } });
    try serveUntil(&source, &model, @as(u32, 1), isPackAnswered);
    try testing.expectEqual(Model.Pack.Failure.picture_unreadable, model.saving.failure.?);
    try testing.expectEqual(2, model.saving.failed_picture.?);

    try model.savePack(.{ .place = mine, .edit = .{ .changes = changes[0..2] } });
    try serveUntil(&source, &model, @as(u32, 1), isPackAnswered);
    try testing.expectEqual(null, model.saving.failure);
    try serveUntil(&source, &model, {}, hasTwoPictures);
    const grey = model.packs[0].images[1];
    try testing.expectEqual(3, grey.width);
    {
        const world = s.hs.lock();
        defer s.hs.unlock();
        var buffer: [512]u8 = undefined;
        // The picture that went up before the failure did not go again.
        try testing.expectEqual(1, world.upload_count);
        try testing.expectEqualStrings(
            std.mem.print(&buffer, "{{\"images\":{{\"myself\":{{\"url\":\"mxc://fake.local/me\",\"since\":1.50,\"body\":\"me\"}},\"grey\":{{\"url\":\"{s}\",\"info\":{{\"w\":3,\"h\":2,\"mimetype\":\"image/png\",\"size\":{d}}}}}}},\"pack\":{{\"display_name\":\"Mine\",\"attribution\":\"Ada\"}}}}", .{ grey.source, png.len }) catch unreachable,
            world.getAccountData("@alice:fake.local", "im.ponies.user_emotes").?,
        );
    }

    // The specification's account data takes a pack, and both lose it.
    try s.setAccountData("im.ponies.emote_rooms", "{\"rooms\":{\"!garden:fake.local\":{\"\":{}},\"!chat:fake.local\":{\"\":{}}}}");
    try model.usePack(&garden.packs[0], true);
    try serveUntil(&source, &model, Used{ s, "{\"rooms\":{\"!garden:fake.local\":{\"\":{}}}}" }, hasUsed);
    try model.usePack(&garden.packs[0], false);
    try serveUntil(&source, &model, Used{ s, "{\"rooms\":{}}" }, hasUsed);
    try model.deletePack(mine);
    try serveUntil(&source, &model, @as(u32, 2), isPackAnswered);
    try testing.expectEqual(null, model.saving.failure);
    const world = s.hs.lock();
    defer s.hs.unlock();
    try testing.expectEqualStrings("{\"rooms\":{\"!chat:fake.local\":{\"\":{}}}}", world.getAccountData("@alice:fake.local", "im.ponies.emote_rooms").?);
    try testing.expectEqualStrings("{}", world.getAccountData("@alice:fake.local", "im.ponies.user_emotes").?);
}

const Held = struct { *Server, Model.Pack.Place, []const u8 };

/// Whether the server holds exactly the JSON of `expected` in its room, and
/// the model the pack that it is.
fn isHeld(expected: Held, model: *Model) bool {
    const s, const place, const json = expected;
    const is_shown = model.packAt(place) != null;
    if (is_shown == std.mem.eql(u8, json, "{}")) return false;
    const world = s.hs.lock();
    defer s.hs.unlock();
    const event = world.findRoom(place.room_id).?.getState(place.event.name(), place.state_key) orelse return false;
    return std.mem.eql(u8, event.content, json);
}

test "a pack is made in a room, changed over what another device wrote, deleted, and refused without the right" {
    const s = try Server.start();
    defer s.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const png = try zui.image.encodePng(testing.allocator, 3, 2, &@as([3 * 2 * 4]u8, @splat(200)));
    defer testing.allocator.free(png);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "grey.png", .data = png });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "grey.png", testing.allocator);
    defer testing.allocator.free(path);

    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 60_000 });
    defer source.deinit();
    try signInAlice(&source, &model, s);

    const add = [_]Model.Pack.Edit.Change{.{ .add = .{ .serial = 1, .shortcode = "grey", .picture = .{ .local = path } } }};
    const new: Model.PackSave.Save = .{ .place = .{ .room_id = garden_id }, .is_new = true, .is_everywhere = true, .edit = .{ .name = "Greys", .changes = &add } };
    try model.savePack(new);
    try serveUntil(&source, &model, @as(u32, 1), isPackAnswered);
    try testing.expectEqual(null, model.saving.failure);
    try serveUntil(&source, &model, {}, hasGreys);
    const greys = &model.packs[0];
    // Its state key is the media id of its picture.
    var place_buffer: [64]u8 = undefined;
    const place: Model.Pack.Place = .{ .room_id = garden_id, .state_key = try std.mem.print(&place_buffer, "{s}", .{greys.place.state_key}) };
    try testing.expectStringEndsWith(greys.images[0].source, place.state_key);
    var buffer: [256]u8 = undefined;
    try serveUntil(&source, &model, Used{ s, try std.mem.print(&buffer, "{{\"rooms\":{{\"{s}\":{{\"{s}\":{{}}}}}}}}", .{ garden_id, place.state_key }) }, hasUsed);

    try s.setKeyedState(garden_id, "@alice:fake.local", "m.room.image_pack", place.state_key,
        \\{"images":{"grey":{"url":"mxc://fake.local/g","since":2},"rose":{"url":"mxc://fake.local/rose"}},"pack":{"attribution":"Ada"}}
    );
    const rename = [_]Model.Pack.Edit.Change{.{ .edit = .{ .was = "grey", .shortcode = "gray", .body = null } }};
    try model.savePack(.{ .place = place, .edit = .{ .name = "Grays", .changes = &rename } });
    try serveUntil(&source, &model, Held{
        s, place,
        \\{"images":{"gray":{"url":"mxc://fake.local/g","since":2},"rose":{"url":"mxc://fake.local/rose"}},"pack":{"attribution":"Ada","display_name":"Grays"}}
    }, isHeld);
    try serveUntil(&source, &model, @as(u32, 2), isPackAnswered);

    try model.deletePack(place);
    try serveUntil(&source, &model, Held{ s, place, "{}" }, isHeld);
    try serveUntil(&source, &model, Used{ s, "{\"rooms\":{}}" }, hasUsed);
    try serveUntil(&source, &model, @as(u32, 3), isPackAnswered);

    try s.setState(garden_id, "@alice:fake.local", "m.room.power_levels",
        \\{"users":{"@alice:fake.local":100},"events":{"m.room.image_pack":101}}
    );
    try model.savePack(new);
    try serveUntil(&source, &model, @as(u32, 4), isPackAnswered);
    try testing.expectEqual(Model.Pack.Failure.refused, model.saving.failure.?);
}

fn hasGreys(_: void, model: *Model) bool {
    return model.packs.len == 1 and model.packs[0].images.len == 1 and std.mem.eql(u8, model.packs[0].name, "Greys");
}

/// Whether the newest message of `r` is a sticker that the server took.
fn isStuck(r: *Room, _: *Model) bool {
    const newest = r.latest() orelse return false;
    return newest.content == .sticker and newest.send_state == .remote;
}

fn hasStickers(_: void, model: *Model) bool {
    for ([_][]const u8{ garden_id, vault_id }) |id| if (!isStuck(model.roomById(id) orelse return false, model)) return false;
    return true;
}

test "stickers go to a room in the clear and to an encrypted one, and show again from the store" {
    const s = try Server.start();
    defer s.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    var accounts: Accounts = try .open(testing.allocator, testing.io, .{ .data_home = data_home });
    defer accounts.close(testing.allocator);
    const image: Model.Pack.Image = .{ .shortcode = "wave", .source = "mxc://fake.local/wave", .body = "a \"waving\" cat", .info = "{\"w\":64,\"h\":48,\"mimetype\":\"image/webp\"}", .width = 64, .height = 48 };
    {
        var model: Model = .init(testing.allocator);
        defer model.deinit();
        var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 60_000 });
        defer source.deinit();
        try source.keepAccounts(&model, &accounts);
        try signInAlice(&source, &model, s);
        try source.answerSecret(&model, .{ .id = key_store, .result = .{ .failed = error.NoSessionBus } });
        source.asks.clearRetainingCapacity();
        const garden = model.roomById(garden_id).?;
        const vault = model.roomById(vault_id).?;
        const asked = garden.latest().?.event_id;
        try model.sendSticker(garden, image, asked);
        try serveUntil(&source, &model, garden, isStuck);
        try model.sendSticker(vault, image, null);
        try serveUntil(&source, &model, vault, isStuck);

        const world = s.hs.lock();
        defer s.hs.unlock();
        const events = world.findRoom(garden_id).?.events.items;
        try testing.expectEqualStrings("m.sticker", events[events.len - 1].type);
        const content = try testing.allocator.print(
            \\{{"body":"a \"waving\" cat","url":"mxc://fake.local/wave","info":{{"w":64,"h":48,"mimetype":"image/webp"}},"m.relates_to":{{"m.in_reply_to":{{"event_id":"{s}"}}}}}}
        , .{asked});
        defer testing.allocator.free(content);
        try testing.expectEqualStrings(content, events[events.len - 1].content);
        const secrets = world.findRoom(vault_id).?.events.items;
        try testing.expectEqualStrings("m.room.encrypted", secrets[secrets.len - 1].type);

        // Bob's comes in the next sync.
        _ = try world.addEvent(world.findRoom(garden_id).?, .{ .type = "m.sticker", .sender = "@bob:fake.local", .content = "{\"body\":\"a dog\",\"info\":{},\"url\":\"mxc://fake.local/dog\"}" });
    }

    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 200 });
    defer source.deinit();
    try source.keepAccounts(&model, &accounts);
    source.asks.clearRetainingCapacity();
    try source.answerSecret(&model, .{ .id = key_lookup, .result = .{ .failed = error.NoSessionBus } });
    try serveUntil(&source, &model, {}, hasStickers);
    const secret = model.roomById(vault_id).?.latest().?.content.sticker;
    try testing.expectEqualStrings("a \"waving\" cat", secret.body);
    try testing.expectEqualStrings("mxc://fake.local/wave", secret.picture.source.?.url);
    try testing.expectEqual([2]u32{ 64, 48 }, .{ secret.picture.width, secret.picture.height });
    const garden = model.roomById(garden_id).?;
    const Newest = struct {
        fn isBobs(r: *Room, _: *Model) bool {
            return std.mem.eql(u8, r.latest().?.sender, "@bob:fake.local") and r.latest().?.content == .sticker;
        }
    };
    try serveUntil(&source, &model, garden, Newest.isBobs);
    try testing.expectEqualStrings("a dog", garden.latest().?.content.sticker.body);
    try testing.expect(garden.items.items[garden.items.items.len - 2].reply_to != null);
}

fn isRefused(_: void, model: *Model) bool {
    return model.sign_in.failure != null;
}

test "a wrong password is refused, and no server is no server" {
    const s = try Server.start();
    defer s.stop();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 200 });
    defer source.deinit();

    try model.requestSignIn(s.url(), "alice", "wrong");
    try serveUntil(&source, &model, {}, isRefused);
    try testing.expectEqual(Model.SignIn.Failure.refused, model.sign_in.failure.?);
    try testing.expect(model.session == null);

    try model.requestSignIn("http://127.0.0.1:1", "alice", "wonderland");
    try testing.expect(model.sign_in.failure == null);
    try serveUntil(&source, &model, {}, isRefused);
    try testing.expectEqual(Model.SignIn.Failure.no_server, model.sign_in.failure.?);
}

fn isEchoed(r: *Room, _: *Model) bool {
    const newest = r.latest() orelse return false;
    return std.mem.eql(u8, newest.sender, "@bob:fake.local");
}

fn isSent(r: *Room, _: *Model) bool {
    for (r.items.items) |item| {
        if (item.body()) |body| if (std.mem.eql(u8, body, "hello bob")) return item.send_state == .remote;
    }
    return false;
}

test "a message sent while the sync waits is confirmed once, and an answer comes" {
    const s = try Server.start();
    defer s.stop();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    // A sync that would wait longer than the test, so that the send must
    // cancel it.
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 60_000 });
    defer source.deinit();

    try signInAlice(&source, &model, s);
    const chat = model.roomById(chat_id).?;
    const before = chat.items.items.len;
    try model.sendText(chat, "hello bob", .{});
    try serveUntil(&source, &model, chat, isSent);
    try testing.expect(std.mem.startsWith(u8, chat.items.items[before].event_id, "$"));

    try s.say(chat_id, "@bob:fake.local", "hi again");
    try serveUntil(&source, &model, chat, isEchoed);
    // The echo of "hello bob" came in the same sync, and made no second
    // message.
    try testing.expectEqual(before + 2, chat.items.items.len);
    try testing.expectEqualStrings("hi again", chat.latest().?.body().?);
    try testing.expect(chat.items.items[before].ts < chat.items.items[before + 1].ts);
}

fn isPaged(r: *Room, _: *Model) bool {
    return !r.is_paginating;
}

test "paging back puts the garden's older messages in front" {
    const s = try Server.start();
    defer s.stop();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 60_000 });
    defer source.deinit();

    try signInAlice(&source, &model, s);
    const garden = model.roomById(garden_id).?;
    const first = garden.items.items[0];
    const before = garden.items.items.len;
    try model.paginate(garden);
    try serveUntil(&source, &model, garden, isPaged);
    try testing.expect(garden.items.items.len > before);
    try testing.expectEqual(first.serial, garden.items.items[garden.front].serial);
    try testing.expect(garden.items.items[0].ts <= first.ts);
}

/// The id of the newest event of `event_type` from `sender` in the world's
/// room `room_id`, or null.
fn findWorldEvent(s: *Server, room_id: []const u8, event_type: []const u8, sender: []const u8, buffer: []u8) ?[]const u8 {
    const world = s.hs.lock();
    defer s.hs.unlock();
    const events = world.findRoom(room_id).?.events.items;
    var i = events.len;
    while (i > 0) {
        i -= 1;
        const e = events[i];
        if (!std.mem.eql(u8, e.type, event_type) or !std.mem.eql(u8, e.sender, sender)) continue;
        @memcpy(buffer[0..e.id.len], e.id);
        return buffer[0..e.id.len];
    }
    return null;
}

fn hasAliceReacted(s: *Server, _: *Model) bool {
    var buffer: [128]u8 = undefined;
    return findWorldEvent(s, garden_id, "m.reaction", "@alice:fake.local", &buffer) != null;
}

fn hasAliceRedacted(s: *Server, _: *Model) bool {
    var buffer: [128]u8 = undefined;
    return findWorldEvent(s, garden_id, "m.room.redaction", "@alice:fake.local", &buffer) != null;
}

const Bob = struct { garden: *Room, index: usize };

fn hasBobReacted(bob: Bob, _: *Model) bool {
    return bob.garden.hasReaction(bob.index, "👍", "@bob:fake.local");
}

fn hasBobTakenBack(bob: Bob, _: *Model) bool {
    return !bob.garden.hasReaction(bob.index, "👍", "@bob:fake.local");
}

test "a reaction goes to the server and back, and so does its redaction" {
    const s = try Server.start();
    defer s.stop();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 60_000 });
    defer source.deinit();

    try signInAlice(&source, &model, s);
    const garden = model.roomById(garden_id).?;
    const newest = garden.items.items.len - 1;
    const target = garden.items.items[newest].event_id;

    // Alice's own, given and taken back.
    try model.toggleReaction(garden, newest, "🌹");
    try serveUntil(&source, &model, s, hasAliceReacted);
    try model.toggleReaction(garden, newest, "🌹");
    try serveUntil(&source, &model, s, hasAliceRedacted);
    var reaction_buffer: [128]u8 = undefined;
    var redaction_buffer: [128]u8 = undefined;
    const reaction_id = findWorldEvent(s, garden_id, "m.reaction", "@alice:fake.local", &reaction_buffer).?;
    const redaction_id = findWorldEvent(s, garden_id, "m.room.redaction", "@alice:fake.local", &redaction_buffer).?;
    {
        const world = s.hs.lock();
        defer s.hs.unlock();
        const room_events = world.findRoom(garden_id).?;
        const redaction = room_events.events.items[room_events.findEvent(redaction_id).?];
        try testing.expect(std.mem.find(u8, redaction.head, reaction_id) != null);
    }

    // Bob's, from the sync, and its redaction.
    const bob_reaction = reaction: {
        const world = s.hs.lock();
        defer s.hs.unlock();
        const content = try testing.allocator.print("{{\"m.relates_to\":{{\"rel_type\":\"m.annotation\",\"event_id\":\"{s}\",\"key\":\"👍\"}}}}", .{target});
        defer testing.allocator.free(content);
        const added = try world.addEvent(world.findRoom(garden_id).?, .{ .type = "m.reaction", .sender = "@bob:fake.local", .content = content });
        break :reaction try testing.allocator.dupe(u8, added.id);
    };
    defer testing.allocator.free(bob_reaction);
    const bob: Bob = .{ .garden = garden, .index = newest };
    try serveUntil(&source, &model, bob, hasBobReacted);
    // That sync, or one before it, had the redaction of Alice's.
    try testing.expect(!garden.hasReaction(newest, "🌹", model.userId()));
    {
        const world = s.hs.lock();
        defer s.hs.unlock();
        _ = try world.redact(world.findRoom(garden_id).?, bob_reaction, "@bob:fake.local", null, null, null);
    }
    try serveUntil(&source, &model, bob, hasBobTakenBack);
}

test "a typing notice goes to the worker when it changes, and again when the server's notice needs renewing" {
    var source: Source = undefined;
    source.typing = null;
    const a: Room.Key = @fromBackingInt(@intCast(1));
    const b: Room.Key = @fromBackingInt(@intCast(2));
    try testing.expect(!source.takesTyping(.{ .room = a, .is_typing = false }, 0));
    try testing.expect(source.takesTyping(.{ .room = a, .is_typing = true }, 0));
    try testing.expect(!source.takesTyping(.{ .room = a, .is_typing = true }, 100));
    try testing.expect(!source.takesTyping(.{ .room = a, .is_typing = true }, Worker.typing_renew_ms - 1));
    try testing.expect(source.takesTyping(.{ .room = a, .is_typing = true }, Worker.typing_renew_ms));
    try testing.expect(source.takesTyping(.{ .room = b, .is_typing = true }, Worker.typing_renew_ms + 1));
    try testing.expect(source.takesTyping(.{ .room = b, .is_typing = false }, Worker.typing_renew_ms + 2));
    try testing.expect(!source.takesTyping(.{ .room = b, .is_typing = false }, Worker.typing_renew_ms + 3));
}

fn isAliceTyping(s: *Server, _: *Model) bool {
    const world = s.hs.lock();
    defer s.hs.unlock();
    for (world.findRoom(garden_id).?.typing) |user_id| {
        if (std.mem.eql(u8, user_id, "@alice:fake.local")) return true;
    }
    return false;
}

fn isAliceIdle(s: *Server, model: *Model) bool {
    return !isAliceTyping(s, model);
}

test "the account's own typing notice, which the server sends back, is left out" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    try apply(&model, .{ .signed_in = .{ .homeserver = "http://fake.local", .user_id = "@alice:fake.local", .device_id = "ALICE", .display_name = "alice" } });
    try apply(&model, .{ .room = .{ .id = garden_id, .membership = .join, .typing = &.{ "@carol:fake.local", "@alice:fake.local" } } });
    const typing = model.roomById(garden_id).?.typing.items;
    try testing.expectEqual(1, typing.len);
    try testing.expectEqualStrings("@carol:fake.local", typing[0]);
}

test "the server hears that alice types, and that she stopped" {
    const s = try Server.start();
    defer s.stop();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 200 });
    defer source.deinit();

    try signInAlice(&source, &model, s);
    const garden = model.roomById(garden_id).?;
    try model.setTyping(garden, true);
    try model.setTyping(garden, true);
    try serveUntil(&source, &model, s, isAliceTyping);
    try model.setTyping(garden, false);
    try serveUntil(&source, &model, s, isAliceIdle);
}

const party_id = "!party:fake.local";
const vault_id = "!vault:fake.local";

fn isPartyJoined(_: void, model: *Model) bool {
    const party = model.roomById(party_id) orelse return false;
    return party.membership == .join and model.invites.items.len == 0;
}

/// Whether the sync after the join brought the line that alice joined,
/// which comes after the worker's answer to the join itself.
fn isJoinShown(_: void, model: *Model) bool {
    const party = model.roomById(party_id) orelse return false;
    const newest = party.latest() orelse return false;
    return newest.content == .membership and newest.content.membership.change == .joined;
}

fn isVaultGone(_: void, model: *Model) bool {
    return model.roomById(vault_id) == null;
}

fn isCreateAnswered(_: void, model: *Model) bool {
    return !model.creating.is_pending;
}

fn isInviteAnswered(_: void, model: *Model) bool {
    return !model.inviting.is_pending;
}

fn isBobInvited(picnic: *Room, _: *Model) bool {
    const bob = picnic.member("@bob:fake.local") orelse return false;
    return bob.membership == .invite;
}

/// The membership of `user_id` in the room `room_id`, as the server holds it.
fn worldMembership(s: *Server, room_id: []const u8, user_id: []const u8) ?[]const u8 {
    const world = s.hs.lock();
    defer s.hs.unlock();
    return world.findRoom(room_id).?.membershipOf(user_id);
}

test "alice joins an invite, leaves and forgets a room, makes one, and invites bob to it" {
    const s = try Server.start();
    defer s.stop();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var source: Source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 200 });
    defer source.deinit();
    const alice = "@alice:fake.local";

    try signInAlice(&source, &model, s);
    try model.join(model.invites.items[0]);
    try serveUntil(&source, &model, {}, isPartyJoined);
    try testing.expectEqualStrings("join", worldMembership(s, party_id, alice).?);
    // The name a member event gives outlives the worker's batch.
    try serveUntil(&source, &model, {}, isJoinShown);
    try testing.expectEqualStrings("alice", model.roomById(party_id).?.latest().?.content.membership.name.?);

    try model.leave(model.roomById(vault_id).?, .{ .is_forgotten = true });
    try serveUntil(&source, &model, {}, isVaultGone);
    try testing.expectEqualStrings("leave", worldMembership(s, vault_id, alice).?);

    try model.createRoom("Picnic");
    try serveUntil(&source, &model, {}, isCreateAnswered);
    try testing.expectEqual(null, model.creating.failure);
    // The syncs since the forget, which bring the leave as Synapse does,
    // do not bring the room back.
    try testing.expectEqual(null, model.roomById(vault_id));
    const picnic = model.room(model.takeCreated().?).?;
    try testing.expectEqualStrings("Picnic", picnic.name);
    try testing.expectEqual(Room.Membership.join, picnic.membership);
    try testing.expect(picnic.encryption != null);
    try testing.expectEqualStrings("join", worldMembership(s, picnic.id, alice).?);

    try model.invite(picnic, "@bob:fake.local");
    try serveUntil(&source, &model, {}, isInviteAnswered);
    try testing.expectEqual(null, model.inviting.failure);
    try testing.expectEqualStrings("invite", worldMembership(s, picnic.id, "@bob:fake.local").?);
    try serveUntil(&source, &model, picnic, isBobInvited);

    // A user of the server whom it does not know is invited all the same,
    // as Synapse invites one.
    try model.invite(picnic, "@nobody:fake.local");
    try serveUntil(&source, &model, {}, isInviteAnswered);
    try testing.expectEqual(null, model.inviting.failure);
}
