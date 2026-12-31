//! The half of the homeserver source that runs on a task of its own. It owns
//! matrix-sdk's `Client`, runs the views' requests one at a time, and waits
//! on the long-poll sync between them; new work cancels the sync, which
//! files nothing until its response came. Answers go back as `Batch`es: the
//! worker never touches the model, nor the window's thread the client.

const Worker = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const matrix = @import("matrix");
const zui = @import("zui");
const Model = @import("../Model.zig");
const Formatted = Model.Formatted;
const Room = Model.Room;
const media = @import("../media.zig");
const media_content = @import("media_content.zig");
const send_media = @import("send_media.zig");
pub const Fetcher = @import("Fetcher.zig");
const Drafts = @import("Drafts.zig");
const trust = @import("trust.zig");
const packs = @import("packs.zig");
const Pack = Model.Pack;

const log = std.log.scoped(.homeserver);

gpa: Allocator,
io: Io,
client: matrix.Client,
options: Options,
/// Guards `jobs` and `ready`.
mutex: Io.Mutex = .init,
/// What the views asked, oldest first, which the worker has not taken.
jobs: std.ArrayList(Job) = .empty,
/// The answers the window's thread has not taken, oldest first.
ready: std.ArrayList(*Batch) = .empty,
/// Wakes the worker: the window's thread puts `.jobs`, and each sync puts
/// `.synced` as it ends. At most one `.jobs` waits, a sync that was
/// canceled leaves at most two stale `.synced`, and one sync runs, so the
/// buffer never fills and a put never waits.
signals: Io.Queue(Signal),
signal_buffer: [8]Signal = undefined,
/// Whether a `.jobs` signal waits in `signals`, so that the window's
/// thread puts at most one.
has_jobs_signal: std.atomic.Value(bool) = .init(false),
is_stopping: std.atomic.Value(bool) = .init(false),
/// The account's store that `open` handed over, which the worker has not
/// opened. `mutex` guards it.
opening: ?Store = null,
/// What the user left unsent in the rooms of the account, which the window's
/// thread changes with `Drafts.put`.
drafts: Drafts,

// The worker's own, which no other thread reads.

/// The jobs being run, kept for their capacity.
taken: std.ArrayList(Job) = .empty,
/// The reactions the worker has seen, by event id, so that a redaction of
/// one takes the reaction away, and the user's own can be taken back.
reactions: std.hash_map.String(Reaction) = .empty,
/// The ids of the direct chats, from `m.direct` of the account data.
direct: std.hash_map.String(void) = .empty,
direct_arena: std.heap.ArenaAllocator,
/// Why the latest sync failed, which its task sets.
sync_error: ?anyerror = null,
/// How long the next sync waits before it asks, after one failed.
backoff_ms: u32 = 0,
/// Whether a sync of the session came, after which the events of a sync
/// came while the program listened. The first catches up on what came
/// before it ran.
has_synced: bool = false,
/// Fetches the media the views ask for, with a client of its own, which
/// the worker hands each session. Null without `Options.media`.
fetcher: ?*Fetcher = null,
/// What the jobs of trust keep between them.
trust_state: trust.State = .{},

pub const Options = struct {
    /// The file of matrix-sdk's store, or ":memory:" for a store that ends
    /// with the program.
    store_path: [:0]const u8 = ":memory:",
    /// How long a sync waits at the server for something to happen.
    timeout_ms: u32 = 30_000,
    /// Posted when the worker has answers for the model.
    wake: ?zui.input.Invalidator = null,
    /// The key that encrypts the device's keys in the store of
    /// `store_path`, which turns end-to-end encryption on for an account
    /// with no store of its own (matrix-sdk's `Options.pickle_key`).
    pickle_key: ?[]const u8 = null,
    /// The cache the views ask for media, which a `Fetcher` fills, or null
    /// for none.
    media: ?*media.Cache = null,
    /// Where the fetcher's client keeps the files it downloads, as
    /// `Fetcher.Options.sdk_cache_path`.
    media_cache_path: ?[]const u8 = null,
};

/// How many older events one page brings.
pub const page_size = 50;

/// How long a typing notice stands before `Client.setTyping` renews it:
/// half of how long the server keeps one.
pub const typing_renew_ms = (matrix.Client.Options{}).typing_timeout_ms / 2;

/// A request of the views, with the id of the room it names, or an empty
/// one when it names none. Its strings are the model's, which outlives the
/// worker.
pub const Job = struct {
    request: Model.Request,
    room_id: []const u8 = "",
    /// The store that a sign-in opens before it signs in, or null for one
    /// whose store ends with the program.
    store: ?Store = null,
};

/// A store on disk and the pickle key that encrypts it. Both are the
/// window's thread's, which keeps them until the worker answered, and the
/// client copies the key.
pub const Store = struct {
    path: [:0]const u8,
    pickle_key: []const u8,
};

const Signal = union(enum) {
    jobs,
    /// The sync of this generation ended.
    synced: u32,
};

/// A reaction as the worker remembers it. Every string is the worker's.
const Reaction = struct {
    room_id: []const u8,
    target: []const u8,
    key: []const u8,
    sender: []const u8,
    /// Whether the user took it back. A sync that still has it does not show
    /// it again.
    is_taken_back: bool = false,
};

/// Answers for the model, with the memory of their strings.
pub const Batch = struct {
    arena_state: std.heap.ArenaAllocator,
    updates: std.ArrayList(Update) = .empty,

    fn create(gpa: Allocator) Allocator.Error!*Batch {
        const batch = try gpa.create(Batch);
        batch.* = .{ .arena_state = .init(gpa) };
        return batch;
    }

    pub fn destroy(batch: *Batch, gpa: Allocator) void {
        // A recovery key that the model did not take is zeroed.
        for (batch.updates.items) |*update| if (update.* == .trust) update.trust.deinit(gpa);
        batch.arena_state.deinit();
        gpa.destroy(batch);
    }

    pub fn arena(batch: *Batch) Allocator {
        return batch.arena_state.allocator();
    }

    pub fn add(batch: *Batch, update: Update) Allocator.Error!void {
        try batch.updates.append(batch.arena(), update);
    }

    pub fn dupe(batch: *Batch, bytes: []const u8) Allocator.Error![]const u8 {
        return batch.arena().dupe(u8, bytes);
    }
};

pub const RestoreFailure = union(enum) {
    /// The store did not open, which a later launch may do.
    unopened: Model.SignIn.Unopened,
    /// The store opened, and holds no session.
    no_session,
};

/// One answer for the model.
pub const Update = union(enum) {
    signed_in: Model.Session,
    sign_in_failed: Model.SignIn.Failure,
    /// The store that `open` handed over is in plain text, and is encrypted
    /// before it opens.
    encrypting,
    /// The store that `open` handed over gave no account back.
    restore_failed: RestoreFailure,
    /// The account's display name or avatar changed, as its profile gives
    /// them.
    profile: struct { display_name: []const u8, avatar: ?Room.Picture },
    signed_out,
    room: RoomUpdate,
    /// The image packs that the account uses in every room.
    packs: []const Pack,
    /// The server holds the picture that a pack being saved adds as
    /// `serial`.
    picture_uploaded: struct { serial: u32, picture: Pack.Edit.Uploaded },
    /// The server took the change of the pack at this place.
    pack_saved: Pack.Place,
    /// The server did not take it, or not `picture`, which it adds.
    pack_failed: struct { failure: Pack.Failure, picture: ?u32 = null },
    /// The server did not take the pack into those used in every room, or
    /// out of them.
    pack_use_failed: struct { place: Pack.Place, is_on: bool, failure: Pack.Failure },
    /// The server took the message the model sends as `transaction_id`.
    /// With a file, `content` is what the message shows of it.
    sent: struct { room_id: []const u8, transaction_id: []const u8, event_id: []const u8, ts: i64, content: ?Room.Content = null },
    send_failed: struct { room_id: []const u8, transaction_id: []const u8 },
    /// `sent` bytes of the file of the message `transaction_id` went up, of
    /// `size`.
    upload_progress: struct { room_id: []const u8, transaction_id: []const u8, sent: u64, size: u64 },
    /// Older events, oldest first, for the front of the room.
    page: struct { room_id: []const u8, happenings: []const Happening, has_more: bool },
    /// The server made the room the user asked for.
    created: RoomUpdate,
    create_failed: Model.Form.Failure,
    /// The server sent the invite, or refused it.
    invited: ?Model.Form.Failure,
    trust: trust.Update,
};

/// What a sync changed in one room. A null field did not change.
pub const RoomUpdate = struct {
    id: []const u8,
    membership: Room.Membership,
    state: ?State = null,
    members: ?[]const Room.Member = null,
    /// Who invited the user, for an invite.
    inviter: ?Room.Member = null,
    /// What the account may do, for a room it joined.
    allowed: ?Room.Allowed = null,
    /// Its image packs, and the space whose packs it offers too, for a room
    /// the user is in.
    packs: ?Packs = null,
    typing: ?[]const []const u8 = null,
    receipts: ?[]const Receipt = null,
    unread: ?Unread = null,
    /// The server skipped events, and the room drops what it held.
    is_reset: bool = false,
    /// The new events, oldest first.
    happenings: []const Happening = &.{},
    /// Whether the events came while the program listened, in a sync after
    /// the session's first, to a room it was in: what may notify.
    is_live: bool = false,
    /// What the user left unsent in the room when the program last ran, for
    /// a restore.
    draft: ?Model.Draft = null,

    pub const State = struct {
        name: []const u8,
        topic: ?[]const u8,
        encryption: ?[]const u8,
        is_direct: bool,
        /// `m.room.avatar`, or for a direct chat with none, the other
        /// member's.
        avatar: ?Room.Picture = null,
    };

    pub const Packs = struct { own: []const Pack, space: ?[]const u8 };

    pub const Receipt = struct { user_id: []const u8, event_id: []const u8 };

    pub const Unread = struct { notifications: u32, highlights: u32 };
};

/// An event of a timeline, read: a message to show, or a change to one.
pub const Happening = union(enum) {
    message: Room.Item,
    edit: struct { event_id: []const u8, body: []const u8, formatted: ?Formatted = null },
    reaction: Annotation,
    /// A redaction took a reaction back.
    unreaction: Annotation,
    redaction: struct { event_id: []const u8 },

    pub const Annotation = struct { event_id: []const u8, key: []const u8, sender: []const u8 };
};

/// Opens matrix-sdk's client on the store of `options`. The worker does not
/// move, since the client must not once it has made a request.
pub fn create(gpa: Allocator, io: Io, options: Options) !*Worker {
    const w = try gpa.create(Worker);
    errdefer gpa.destroy(w);
    w.* = .{
        .gpa = gpa,
        .io = io,
        .client = try openClient(gpa, io, options.store_path, options.pickle_key, false),
        .options = options,
        .drafts = .init(gpa, io),
        .signals = undefined,
        .direct_arena = .init(gpa),
    };
    w.signals = .init(&w.signal_buffer);
    errdefer w.client.deinit();
    if (options.media) |cache| w.fetcher = try Fetcher.create(gpa, io, cache, .{ .sdk_cache_path = options.media_cache_path });
    return w;
}

/// `keep_plain` opens a store in plain text as it is, which is encrypted
/// first otherwise.
fn openClient(gpa: Allocator, io: Io, store_path: [:0]const u8, pickle_key: ?[]const u8, keep_plain: bool) !matrix.Client {
    return matrix.Client.init(gpa, io, .{
        .store_path = store_path,
        .pickle_key = pickle_key,
        .keep_plain_store = keep_plain,
        .device_display_name = "Akroma",
    });
}

/// Frees the worker, after `run` returned.
pub fn destroy(w: *Worker) void {
    const gpa = w.gpa;
    w.drafts.deinit();
    if (w.fetcher) |f| f.destroy();
    w.client.deinit();
    w.jobs.deinit(gpa);
    w.taken.deinit(gpa);
    for (w.ready.items) |batch| batch.destroy(gpa);
    w.ready.deinit(gpa);
    w.forgetReactions();
    w.reactions.deinit(gpa);
    w.direct.deinit(gpa);
    w.direct_arena.deinit();
    gpa.destroy(w);
}

// What the window's thread calls.

/// Hands `jobs` to the worker, and cancels the sync it waits on.
pub fn hand(w: *Worker, jobs: []const Job) Allocator.Error!void {
    if (jobs.len == 0) return;
    {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        try w.jobs.appendSlice(w.gpa, jobs);
    }
    if (w.has_jobs_signal.swap(true, .acq_rel)) return;
    // The buffer has room, as `signals` says, so the put never waits.
    _ = w.signals.put(w.io, &.{.jobs}, 0) catch {};
}

/// Hands the worker the store of an account that signed in before, which
/// it opens in place of its client, and cancels the sync it waits on.
pub fn open(w: *Worker, store: Store) void {
    {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.opening = store;
    }
    if (w.has_jobs_signal.swap(true, .acq_rel)) return;
    _ = w.signals.put(w.io, &.{.jobs}, 0) catch {};
}

/// Moves the batches the worker finished into `out`, oldest first. The
/// caller destroys each.
pub fn takeReady(w: *Worker, out: *std.ArrayList(*Batch)) Allocator.Error!void {
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    try out.appendSlice(w.gpa, w.ready.items);
    w.ready.clearRetainingCapacity();
}

/// Tells `run` to return: at once while it waits, and after the request it
/// is making otherwise.
pub fn stop(w: *Worker) void {
    w.is_stopping.store(true, .release);
    w.signals.close(w.io);
}

// The worker's task.

/// Runs the jobs and syncs until `stop`.
pub fn run(w: *Worker) void {
    var generation: u32 = 0;
    while (!w.isStopping()) {
        w.runJobs();
        if (w.isStopping()) return;
        if (!w.client.isLoggedIn()) {
            w.awaitJobs() catch return;
            continue;
        }
        generation +%= 1;
        var sync = w.io.concurrent(syncTask, .{ w, generation }) catch |err| {
            log.err("cannot sync beside the requests: {t}", .{err});
            return;
        };
        const ending: enum { synced, failed, interrupted } = while (true) {
            const signal = w.signals.getOne(w.io) catch {
                _ = sync.cancel(w.io);
                return;
            };
            switch (signal) {
                .jobs => {
                    w.has_jobs_signal.store(false, .release);
                    break if (sync.cancel(w.io)) .synced else .interrupted;
                },
                .synced => |ended| if (ended == generation) {
                    break if (sync.await(w.io)) .synced else .failed;
                },
            }
        };
        switch (ending) {
            .synced => {
                w.backoff_ms = 0;
                w.publishSync();
            },
            .interrupted => {},
            .failed => w.syncFailed(w.sync_error.?),
        }
    }
}

fn isStopping(w: *const Worker) bool {
    return w.is_stopping.load(.acquire);
}

/// Waits for jobs, while no session lets the worker sync.
fn awaitJobs(w: *Worker) (Io.QueueClosedError || Io.Cancelable)!void {
    while (true) switch (try w.signals.getOne(w.io)) {
        .jobs => {
            w.has_jobs_signal.store(false, .release);
            return;
        },
        .synced => {},
    };
}

/// One sync, which a job cancels. Says whether it filed what the server
/// sent, and keeps its error otherwise.
fn syncTask(w: *Worker, generation: u32) bool {
    defer w.signals.putOneUncancelable(w.io, .{ .synced = generation }) catch {};
    if (w.backoff_ms != 0) {
        w.io.sleep(.fromMilliseconds(w.backoff_ms), .awake) catch |err| {
            w.sync_error = err;
            return false;
        };
    }
    _ = w.client.sync(.{ .timeout_ms = w.options.timeout_ms }) catch |err| {
        w.sync_error = err;
        return false;
    };
    return true;
}

fn syncFailed(w: *Worker, err: anyerror) void {
    if (err == error.Unauthorized) {
        // The server forgot the session, as when the device was signed out
        // elsewhere.
        log.info("the homeserver ended the session", .{});
        const batch = Batch.create(w.gpa) catch return;
        w.restart() catch |e| log.err("cannot open the client again: {t}", .{e});
        batch.add(.signed_out) catch {};
        return w.publish(batch);
    }
    w.backoff_ms = std.math.clamp(w.backoff_ms *| 2, 1000, 30_000);
    log.warn("sync failed: {t}; trying again in {d} ms", .{ err, w.backoff_ms });
}

fn runJobs(w: *Worker) void {
    const opening = opening: {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        std.mem.swap(std.ArrayList(Job), &w.jobs, &w.taken);
        defer w.opening = null;
        break :opening w.opening;
    };
    defer w.taken.clearRetainingCapacity();
    if (w.taken.items.len == 0 and opening == null) return;
    const batch = Batch.create(w.gpa) catch {
        log.err("out of memory for the answers to {d} requests", .{w.taken.items.len});
        return;
    };
    if (opening) |store| w.restore(batch, store) catch |err| log.warn("could not open the account: {t}", .{err});
    for (w.taken.items) |job| {
        if (w.isStopping()) break;
        w.runJob(batch, job) catch |err| log.warn("{t} failed: {t}", .{ job.request, err });
    }
    w.publish(batch);
}

fn publish(w: *Worker, batch: *Batch) void {
    if (batch.updates.items.len == 0) return batch.destroy(w.gpa);
    {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.ready.append(w.gpa, batch) catch {
            log.err("out of memory for {d} answers", .{batch.updates.items.len});
            return batch.destroy(w.gpa);
        };
    }
    if (w.options.wake) |wake| wake.post(w.io);
}

// The requests.

fn runJob(w: *Worker, batch: *Batch, job: Job) !void {
    switch (job.request) {
        // The draft of what goes out is gone from the disk before it goes.
        .send, .send_sticker, .edit => w.drafts.flush(),
        else => {},
    }
    switch (job.request) {
        .sign_in => |form| try w.signIn(batch, form.homeserver, form.user, form.password, job.store),
        .sign_out => try w.signOut(batch),
        .send => |send| try w.sendMessage(batch, job.room_id, send.transaction_id, send.body, send.formatted_body, send.reply_to),
        .send_sticker => |send| try w.sendSticker(batch, job.room_id, send),
        .send_file => |send| try w.sendFile(batch, job.room_id, send.transaction_id, send.path),
        .edit => |edit| try w.sendEdit(job.room_id, edit.event_id, edit.body, edit.formatted_body),
        .react => |reaction| try w.react(job.room_id, reaction.event_id, reaction.key, reaction.is_on),
        .redact => |redact| {
            if (!isEventId(redact.event_id)) return;
            _ = try w.client.redact(try w.room(job.room_id), redact.event_id, null);
        },
        .paginate => try w.paginate(batch, job.room_id),
        .read => |read| {
            if (!isEventId(read.event_id)) return;
            const r = try w.room(job.room_id);
            try w.client.sendReadReceipt(r, readUpTo(&r.timeline, read.event_id));
        },
        .typing => |typing| try w.client.setTyping(try w.room(job.room_id), typing.is_typing),
        .leave => |leaving| try w.leave(batch, job.room_id, leaving.is_forgotten),
        .join => {
            _ = try w.client.join(job.room_id, .{});
            // The sync after the jobs brings the room's state and timeline.
            try batch.add(.{ .room = .{ .id = try batch.dupe(job.room_id), .membership = .join } });
        },
        .invite => |invitation| {
            w.client.invite(try w.room(job.room_id), invitation.user_id, null) catch |err| {
                log.info("could not invite {s} to {s}: {t}", .{ invitation.user_id, job.room_id, err });
                return batch.add(.{ .invited = failureOf(err) });
            };
            try batch.add(.{ .invited = null });
        },
        .create => |creation| try w.createRoom(batch, creation.name),
        .upload_picture => |upload| {
            const picture = packs.upload(w, batch, upload.path) catch |err| {
                log.info("could not upload {s} for a pack: {t}", .{ upload.path, err });
                return batch.add(.{ .pack_failed = .{ .failure = packs.failureOf(w, err), .picture = upload.serial } });
            };
            try batch.add(.{ .picture_uploaded = .{ .serial = upload.serial, .picture = picture } });
        },
        .save_pack => |save| try w.tellSaved(batch, packs.save(w, batch, save)),
        .delete_pack => |deletion| try w.tellSaved(batch, if (packs.delete(w, batch, deletion.place)) deletion.place else |err| err),
        .use_pack => |using| packs.use(w, batch, using.place, using.is_on) catch |err| {
            log.info("could not use a pack in every room: {t}", .{err});
            try batch.add(.{ .pack_use_failed = .{ .place = try using.place.clone(batch.arena()), .is_on = using.is_on, .failure = packs.failureOf(w, err) } });
        },
        .trust => |request| try trust.runJob(w, batch, request),
    }
}

/// Tells the model how the change of a pack went.
fn tellSaved(w: *Worker, batch: *Batch, result: anyerror!Pack.Place) Allocator.Error!void {
    const place = result catch |err| {
        log.info("could not change a pack: {t}", .{err});
        return batch.add(.{ .pack_failed = .{ .failure = packs.failureOf(w, err) } });
    };
    try batch.add(.{ .pack_saved = try place.clone(batch.arena()) });
}

/// What a form says of `err`, which a request of matrix-sdk returned.
fn failureOf(err: anyerror) Model.Form.Failure {
    return switch (err) {
        error.Forbidden => .refused,
        error.NotFound => .not_found,
        else => .unavailable,
    };
}

/// Why a store in plain text stays so after `err`, which `openClient`
/// returned, or null when it opens in no other way either.
fn plainStoreOf(err: anyerror) ?Model.Session.PlainStore {
    return switch (err) {
        error.Corrupt => .damaged,
        error.NoSpaceLeft, error.DiskQuota => .no_space,
        else => null,
    };
}

/// What the sign-in form says of `err`, which `openClient` returned.
fn unopenedOf(err: anyerror) Model.SignIn.Unopened {
    return switch (err) {
        error.NoSpaceLeft, error.DiskQuota => .no_space,
        error.Busy, error.Locked => .in_use,
        else => .unreadable,
    };
}

/// Whether `id` names an event the server gave, rather than a message the
/// model is still sending.
fn isEventId(id: []const u8) bool {
    return std.mem.startsWith(u8, id, "$");
}

/// The newest event that a receipt on `event_id`, the newest item the user
/// saw, may move to: past the edits, reactions, redactions and member
/// changes after it, up to the next message. A server counts an encrypted
/// edit as a new message, so a receipt that stopped at the item would leave
/// the room unread, and the room view would send it again after every sync.
fn readUpTo(timeline: *const matrix.room.Timeline, event_id: []const u8) []const u8 {
    var i = timeline.len();
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, timeline.get(i).id, event_id)) break;
    } else return event_id;
    var newest = event_id;
    for (i + 1..timeline.len()) |after| {
        const entry = timeline.get(after);
        if (isMessage(entry) or !isEventId(entry.id)) break;
        newest = entry.id;
    }
    return newest;
}

/// Whether `entry` shows as a message of its own, as `happeningOf` decides,
/// which a receipt must not pass before the user saw it. A change of the
/// members shows as a line, but the default push rules notify no one of
/// it, so a receipt may pass it.
fn isMessage(entry: matrix.room.Timeline.Entry) bool {
    switch (entry.encryption) {
        .missing_session, .failed => return true,
        .none, .decrypted => {},
    }
    if (entry.relation.kind == .replace) return false;
    return std.mem.eql(u8, entry.type, "m.room.message") or std.mem.eql(u8, entry.type, "m.sticker");
}

fn room(w: *Worker, room_id: []const u8) error{UnknownRoom}!*matrix.Room {
    return w.client.getRoom(room_id) orelse error.UnknownRoom;
}

/// Signs in, on a client of `store` when one is given. A sign-in that
/// fails leaves the client with no store, so that the window's thread may
/// delete the store's file.
fn signIn(w: *Worker, batch: *Batch, homeserver: []const u8, user: []const u8, password: []const u8, store: ?Store) !void {
    if (store) |s| {
        const client = openClient(w.gpa, w.io, s.path, s.pickle_key, false) catch |err| {
            log.err("cannot open the account's store: {t}", .{err});
            return batch.add(.{ .sign_in_failed = .unavailable });
        };
        w.replaceClient(client);
    }
    const failure: ?Model.SignIn.Failure = if (w.client.discover(homeserver)) |_| failure: {
        w.client.login(.{ .user = user, .password = password }) catch |err| {
            log.info("the homeserver refused to sign in: {t}", .{err});
            break :failure switch (err) {
                error.Forbidden, error.Unauthorized => .refused,
                error.RateLimited, error.ServerError, error.BadResponse => .unavailable,
                else => .no_server,
            };
        };
        break :failure null;
    } else |err| failure: {
        log.info("no homeserver at {s}: {t}", .{ homeserver, err });
        break :failure .no_server;
    };
    if (failure) |why| {
        if (store != null) try w.restart();
        return batch.add(.{ .sign_in_failed = why });
    }
    if (store) |s| w.openDrafts(s);
    try w.addSession(batch, null);
    try w.askAccount(batch);
}

/// Opens the drafts beside `store`. An account whose drafts do not open
/// keeps none.
fn openDrafts(w: *Worker, store: Store) void {
    w.drafts.open(store.path, store.pickle_key) catch |err| log.warn("no draft outlives this run: {t}", .{err});
}

/// The drafts that the last run kept for the rooms the account is in, by
/// room id.
fn readDrafts(w: *Worker, batch: *Batch) Allocator.Error!std.hash_map.String(Model.Draft) {
    var room_ids: std.ArrayList([]const u8) = .empty;
    for (w.client.rooms.values()) |r| if (r.membership == .join) try room_ids.append(batch.arena(), r.id);
    return w.drafts.read(batch.arena(), room_ids.items) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            log.warn("cannot read the drafts of the last run: {t}", .{err});
            return .empty;
        },
    };
}

/// Opens the store of an account that signed in before in place of the
/// client, and hands the model what it holds, so that the rooms show before
/// the server answers anything. `batch` takes what the server says of the
/// account then. The sync goes on from the stored token. A store that
/// `plainStoreOf` keeps in plain text opens as it was.
fn restore(w: *Worker, batch: *Batch, store: Store) !void {
    if (isPlain(w.io, store.path)) {
        // In a batch of its own, which the model takes meanwhile.
        const note = try Batch.create(w.gpa);
        errdefer note.destroy(w.gpa);
        try note.add(.encrypting);
        w.publish(note);
    }
    var plain_store: ?Model.Session.PlainStore = null;
    var client = while (true) {
        break openClient(w.gpa, w.io, store.path, store.pickle_key, plain_store != null) catch |err| {
            if (plain_store == null and isPlain(w.io, store.path)) if (plainStoreOf(err)) |reason| {
                log.warn("the account's store cannot be encrypted ({t}), so it stays in plain text", .{err});
                plain_store = reason;
                continue;
            };
            log.warn("the account's store does not open: {t}", .{err});
            return batch.add(.{ .restore_failed = .{ .unopened = unopenedOf(err) } });
        };
    };
    if (!client.isLoggedIn()) {
        client.deinit();
        log.warn("the account's store holds no session", .{});
        return batch.add(.{ .restore_failed = .no_session });
    }
    w.replaceClient(client);
    {
        const stored = try Batch.create(w.gpa);
        // What was read before an error shows too.
        defer w.publish(stored);
        try w.addSession(stored, plain_store);
        try w.addStoredRooms(stored, store);
    }
    try w.askAccount(batch);
    try w.nameInviters(batch);
}

/// Adds every room that the client's store holds, with the newest page of
/// each joined room's timeline as far as the store has it.
fn addStoredRooms(w: *Worker, batch: *Batch, store: Store) !void {
    try w.readDirect();
    w.openDrafts(store);
    const drafts = try w.readDrafts(batch);
    for (w.client.rooms.values()) |r| {
        if (r.membership != .join and r.membership != .invite) continue;
        try w.client.load(r);
        var change: matrix.Changes.Change = .{ .room = r, .what = if (r.membership == .join) .{ .joined = true } else .{ .invited = true } };
        if (r.membership == .join) {
            const count = w.client.paginateStored(r, page_size) catch |err| count: {
                log.warn("could not read the timeline of {s}: {t}", .{ r.id, err });
                break :count 0;
            };
            change.new_events = @intCast(count);
        }
        var update = try w.roomUpdateOf(batch, change);
        update.draft = drafts.get(r.id);
        try batch.add(.{ .room = update });
    }
    try batch.add(.{ .packs = try packs.ofAccount(w, batch) });
}

/// Whether the file at `path` is an SQLite database that is not encrypted.
fn isPlain(io: Io, path: []const u8) bool {
    // The SQLite file format, 1.3.1.
    const magic = "SQLite format 3\x00";
    var buffer: [magic.len]u8 = undefined;
    const read = Io.Dir.cwd().readFile(io, path, &buffer) catch return false;
    return std.mem.eql(u8, read, magic);
}

/// Answers a sign-in or a restore with the client's session, by the profile
/// that the client knows.
fn addSession(w: *Worker, batch: *Batch, plain_store: ?Model.Session.PlainStore) !void {
    w.has_synced = false;
    const user_id = w.client.user_id.?;
    if (w.fetcher) |f| try f.setSession(.{
        .homeserver = w.client.homeserver.?,
        .user_id = user_id,
        .device_id = w.client.device_id.?,
        .access_token = w.client.access_token.?,
    });
    const own = w.client.profile.profile;
    try batch.add(.{ .signed_in = .{
        .homeserver = try batch.dupe(w.client.homeserver.?),
        .user_id = try batch.dupe(user_id),
        .device_id = try batch.dupe(w.client.device_id.?),
        .display_name = try batch.dupe(own.display_name orelse localpart(user_id)),
        .avatar = try pictureOf(batch, own.avatar_url),
        .plain_store = plain_store,
    } });
}

/// Asks the server for the account's profile and for where its trust
/// stands. A profile that does not come leaves the known one, which a sync's
/// join of the account's own may still replace.
fn askAccount(w: *Worker, batch: *Batch) !void {
    const user_id = w.client.user_id.?;
    if (w.client.fetchProfile(user_id)) |_| {
        try w.addProfile(batch);
    } else |err| log.info("no profile of {s}: {t}", .{ user_id, err });
    if (w.isStopping()) return;
    try trust.afterSignIn(w, batch);
}

/// Adds the account's own profile as the client knows it.
fn addProfile(w: *Worker, batch: *Batch) Allocator.Error!void {
    const own = w.client.profile.profile;
    try batch.add(.{ .profile = .{
        .display_name = try batch.dupe(own.display_name orelse localpart(w.client.user_id.?)),
        .avatar = try pictureOf(batch, own.avatar_url),
    } });
}

/// Names the inviters of a restored account whose member events have no
/// name.
fn nameInviters(w: *Worker, batch: *Batch) !void {
    for (w.client.rooms.values()) |r| {
        if (w.isStopping()) return;
        var inviter = try memberOf(batch, r, w.client.getInviter(r) orelse continue);
        if (!try w.nameByProfile(batch, &inviter)) continue;
        try batch.add(.{ .room = .{ .id = try batch.dupe(r.id), .membership = .invite, .inviter = inviter } });
    }
}

/// The picture at the `mxc://` URI `url`, whose size the server says when
/// it sends it, or null for none.
fn pictureOf(batch: *Batch, url: ?[]const u8) Allocator.Error!?Room.Picture {
    const uri = url orelse return null;
    if (!std.mem.startsWith(u8, uri, "mxc://")) return null;
    return .{ .source = .{ .url = try batch.dupe(uri) }, .width = 0, .height = 0 };
}

/// The localpart of `user_id`, which names a user who set no display name.
fn localpart(user_id: []const u8) []const u8 {
    const at = std.mem.findScalar(u8, user_id, ':') orelse user_id.len;
    return user_id[@min(1, at)..at];
}

/// Leaves the room, or declines its invite, and forgets it when asked.
/// The model hears at once, since a room forgotten is in no sync.
fn leave(w: *Worker, batch: *Batch, room_id: []const u8, is_forgotten: bool) !void {
    const r = try w.room(room_id);
    try w.client.leave(r, null);
    try batch.add(.{ .room = .{ .id = try batch.dupe(room_id), .membership = .leave } });
    if (is_forgotten) try w.client.forget(r);
}

/// Makes a private room named `name`, and hands the model all that the
/// client holds of it, so that the room shows before the sync that brings
/// its timeline.
fn createRoom(w: *Worker, batch: *Batch, name: []const u8) !void {
    const r = w.client.createRoom(.{ .name = name }) catch |err| {
        log.info("could not make the room {s}: {t}", .{ name, err });
        return batch.add(.{ .create_failed = failureOf(err) });
    };
    try batch.add(.{ .created = try w.roomUpdateOf(batch, .{ .room = r, .what = .{ .joined = true } }) });
}

fn signOut(w: *Worker, batch: *Batch) !void {
    w.client.logout() catch |err| switch (err) {
        // The server forgot the session already.
        error.Unauthorized => {},
        else => return err,
    };
    try w.restart();
    try batch.add(.signed_out);
}

/// Opens a fresh client in place of the old one, with no session and no
/// rooms, so that the next account starts from nothing.
fn restart(w: *Worker) !void {
    w.replaceClient(try openClient(w.gpa, w.io, w.options.store_path, w.options.pickle_key, false));
}

/// Puts `client`, which has made no request, in place of the old one, and
/// forgets what the worker knew of the old one's rooms.
fn replaceClient(w: *Worker, client: matrix.Client) void {
    w.drafts.close();
    w.client.deinit();
    w.client = client;
    if (w.fetcher) |f| f.clearSession();
    w.forgetReactions();
    w.direct.clearRetainingCapacity();
    _ = w.direct_arena.reset(.retain_capacity);
    w.trust_state = .{};
}

fn forgetReactions(w: *Worker) void {
    var it = w.reactions.iterator();
    while (it.next()) |entry| w.freeReaction(entry.key_ptr.*, entry.value_ptr.*);
    w.reactions.clearRetainingCapacity();
}

fn freeReaction(w: *Worker, event_id: []const u8, reaction: Reaction) void {
    const gpa = w.gpa;
    gpa.free(event_id);
    gpa.free(reaction.room_id);
    gpa.free(reaction.target);
    gpa.free(reaction.key);
    gpa.free(reaction.sender);
}

/// The `format` of a `formatted_body` in HTML.
const html_format = "org.matrix.custom.html";

/// The `m.relates_to` of a reply.
const Reply = struct {
    @"m.in_reply_to": struct { event_id: []const u8 },

    /// The one to `event_id`, or null for none, and for a message that the
    /// server has no id for yet.
    fn to(event_id: ?[]const u8) ?Reply {
        const id = event_id orelse return null;
        return if (isEventId(id)) .{ .@"m.in_reply_to" = .{ .event_id = id } } else null;
    }
};

fn sendMessage(w: *Worker, batch: *Batch, room_id: []const u8, transaction_id: []const u8, body: []const u8, formatted_body: ?[]const u8, reply_to: ?[]const u8) !void {
    const Message = struct {
        msgtype: []const u8 = "m.text",
        body: []const u8,
        format: ?[]const u8 = null,
        formatted_body: ?[]const u8 = null,
        @"m.relates_to": ?Reply = null,
    };
    const content = try std.json.Stringify.valueAlloc(batch.arena(), Message{
        .body = body,
        .format = if (formatted_body != null) html_format else null,
        .formatted_body = formatted_body,
        .@"m.relates_to" = .to(reply_to),
    }, .{ .emit_null_optional_fields = false });
    try w.sendContent(batch, room_id, transaction_id, "m.room.message", content);
}

fn sendSticker(w: *Worker, batch: *Batch, room_id: []const u8, send: @FieldType(Model.Request, "send_sticker")) !void {
    const Sticker = struct {
        body: []const u8,
        url: []const u8,
        info: Json,
        @"m.relates_to": ?Reply = null,

        /// A value that is JSON as it stands.
        const Json = struct {
            text: []const u8,

            pub fn jsonStringify(json: Json, jw: *std.json.Stringify) !void {
                try jw.beginWriteRaw();
                try jw.writer.writeAll(json.text);
                jw.endWriteRaw();
            }
        };
    };
    const content = try std.json.Stringify.valueAlloc(batch.arena(), Sticker{
        .body = send.body,
        .url = send.url,
        .info = .{ .text = send.info },
        .@"m.relates_to" = .to(send.reply_to),
    }, .{ .emit_null_optional_fields = false });
    try w.sendContent(batch, room_id, send.transaction_id, "m.sticker", content);
}

/// Sends an event with `content`, which is JSON, and tells the model
/// whether the server took it.
fn sendContent(w: *Worker, batch: *Batch, room_id: []const u8, transaction_id: []const u8, event_type: []const u8, content: []const u8) !void {
    const event_id = w.client.sendEvent(try w.room(room_id), event_type, content, .{}) catch |err| {
        log.warn("could not send to {s}: {t}", .{ room_id, err });
        return batch.add(.{ .send_failed = .{ .room_id = try batch.dupe(room_id), .transaction_id = try batch.dupe(transaction_id) } });
    };
    try batch.add(.{ .sent = .{
        .room_id = try batch.dupe(room_id),
        .transaction_id = try batch.dupe(transaction_id),
        .event_id = try batch.dupe(event_id),
        .ts = Io.Clock.real.now(w.io).toMilliseconds(),
    } });
}

/// Sends the file at `path`, and tells the model how far it went up as it
/// goes, each tenth in a batch of its own, so that the message shows its
/// progress while the upload holds the worker.
fn sendFile(w: *Worker, batch: *Batch, room_id: []const u8, transaction_id: []const u8, path: []const u8) !void {
    const Progress = struct {
        w: *Worker,
        room_id: []const u8,
        transaction_id: []const u8,

        pub fn progress(p: @This(), sent: u64, size: u64) void {
            const update = Batch.create(p.w.gpa) catch return;
            update.add(.{ .upload_progress = .{
                .room_id = update.dupe(p.room_id) catch return update.destroy(p.w.gpa),
                .transaction_id = update.dupe(p.transaction_id) catch return update.destroy(p.w.gpa),
                .sent = sent,
                .size = size,
            } }) catch return update.destroy(p.w.gpa);
            p.w.publish(update);
        }
    };
    const progress: Progress = .{ .w = w, .room_id = room_id, .transaction_id = transaction_id };
    const sent = send_media.send(w.gpa, w.io, &w.client, try w.room(room_id), path, batch.arena(), progress) catch |err| {
        log.warn("could not send {s} to {s}: {t}", .{ path, room_id, err });
        return batch.add(.{ .send_failed = .{ .room_id = try batch.dupe(room_id), .transaction_id = try batch.dupe(transaction_id) } });
    };
    try batch.add(.{ .sent = .{
        .room_id = try batch.dupe(room_id),
        .transaction_id = try batch.dupe(transaction_id),
        .event_id = try batch.dupe(sent.event_id),
        .ts = Io.Clock.real.now(w.io).toMilliseconds(),
        .content = sent.content,
    } });
}

fn sendEdit(w: *Worker, room_id: []const u8, event_id: []const u8, body: []const u8, formatted_body: ?[]const u8) !void {
    if (!isEventId(event_id)) return;
    const Text = struct {
        msgtype: []const u8 = "m.text",
        body: []const u8,
        format: ?[]const u8 = null,
        formatted_body: ?[]const u8 = null,
    };
    const Edit = struct {
        msgtype: []const u8 = "m.text",
        body: []const u8,
        format: ?[]const u8 = null,
        formatted_body: ?[]const u8 = null,
        @"m.new_content": Text,
        @"m.relates_to": struct { rel_type: []const u8 = "m.replace", event_id: []const u8 },
    };
    var arena_state: std.heap.ArenaAllocator = .init(w.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The body for a client that knows no edits, marked as one.
    const fallback = try std.mem.concat(arena, u8, &.{ "* ", body });
    const format: ?[]const u8 = if (formatted_body != null) html_format else null;
    const content = try std.json.Stringify.valueAlloc(arena, Edit{
        .body = fallback,
        .format = format,
        .formatted_body = if (formatted_body) |html| try std.mem.concat(arena, u8, &.{ "* ", html }) else null,
        .@"m.new_content" = .{ .body = body, .format = format, .formatted_body = formatted_body },
        .@"m.relates_to" = .{ .event_id = event_id },
    }, .{ .emit_null_optional_fields = false });
    _ = try w.client.sendEvent(try w.room(room_id), "m.room.message", content, .{});
}

fn react(w: *Worker, room_id: []const u8, event_id: []const u8, key: []const u8, is_on: bool) !void {
    if (!isEventId(event_id)) return;
    const r = try w.room(room_id);
    const me = w.client.user_id orelse return error.NotLoggedIn;
    if (is_on) {
        const reaction_id = try w.client.react(r, event_id, key);
        return w.rememberReaction(reaction_id, room_id, event_id, key, me);
    }
    const found = w.findReaction(.{ .room_id = room_id, .target = event_id, .key = key, .sender = me }) orelse return;
    _ = try w.client.redact(r, found.key_ptr.*, null);
    found.value_ptr.is_taken_back = true;
}

/// The entry of the reaction equal to `reaction` that its sender has not
/// taken back, or null.
fn findReaction(w: *Worker, reaction: Reaction) ?std.hash_map.String(Reaction).Entry {
    var it = w.reactions.iterator();
    while (it.next()) |entry| {
        const known = entry.value_ptr;
        if (!known.is_taken_back and std.mem.eql(u8, known.room_id, reaction.room_id) and std.mem.eql(u8, known.target, reaction.target) and
            std.mem.eql(u8, known.key, reaction.key) and std.mem.eql(u8, known.sender, reaction.sender)) return entry;
    }
    return null;
}

fn rememberReaction(w: *Worker, event_id: []const u8, room_id: []const u8, target: []const u8, key: []const u8, sender: []const u8) Allocator.Error!void {
    if (w.reactions.contains(event_id)) return;
    const gpa = w.gpa;
    try w.reactions.ensureUnusedCapacity(gpa, 1);
    const id = try gpa.dupe(u8, event_id);
    errdefer gpa.free(id);
    const kept_room = try gpa.dupe(u8, room_id);
    errdefer gpa.free(kept_room);
    const kept_target = try gpa.dupe(u8, target);
    errdefer gpa.free(kept_target);
    const kept_key = try gpa.dupe(u8, key);
    errdefer gpa.free(kept_key);
    const kept_sender = try gpa.dupe(u8, sender);
    w.reactions.putAssumeCapacity(id, .{ .room_id = kept_room, .target = kept_target, .key = kept_key, .sender = kept_sender });
}

fn paginate(w: *Worker, batch: *Batch, room_id: []const u8) !void {
    const r = try w.room(room_id);
    const page = w.client.paginateBack(r, page_size) catch |err| {
        // The room stops paging rather than ask again and again.
        log.warn("could not page back {s}: {t}", .{ room_id, err });
        return batch.add(.{ .page = .{ .room_id = try batch.dupe(room_id), .happenings = &.{}, .has_more = false } });
    };
    var happenings: std.ArrayList(Happening) = .empty;
    for (0..page.count) |i| {
        if (try w.happeningOf(batch, r.id, r.timeline.get(i))) |happening| try happenings.append(batch.arena(), happening);
    }
    try batch.add(.{ .page = .{ .room_id = try batch.dupe(room_id), .happenings = happenings.items, .has_more = !page.is_start } });
}

// The sync's changes.

fn publishSync(w: *Worker) void {
    const batch = Batch.create(w.gpa) catch {
        log.err("out of memory for the changes of a sync", .{});
        return;
    };
    w.fillSync(batch, &w.client.changes) catch |err| {
        log.err("could not read the changes of a sync: {t}", .{err});
        return batch.destroy(w.gpa);
    };
    w.publish(batch);
}

fn fillSync(w: *Worker, batch: *Batch, changes: *const matrix.Changes) !void {
    if (changes.has_account_data or changes.is_initial) try w.readDirect();
    if (changes.has_profile) try w.addProfile(batch);
    // A pack of a room may be one that the account uses in every room.
    var has_packs_changed = changes.has_account_data or changes.is_initial;
    for (changes.rooms.items) |change| {
        var update = try w.roomUpdateOf(batch, change);
        if (update.inviter) |*inviter| _ = try w.nameByProfile(batch, inviter);
        if (update.packs != null) has_packs_changed = true;
        update.is_live = w.has_synced and !(change.what.joined or change.what.invited);
        try batch.add(.{ .room = update });
    }
    if (has_packs_changed) try batch.add(.{ .packs = try packs.ofAccount(w, batch) });
    w.has_synced = true;
    // Last, since a restore of the key backup makes changes of its own.
    try trust.afterSync(w, batch, changes);
}

/// Reads the direct chats from `m.direct`: each user's rooms by user id.
fn readDirect(w: *Worker) !void {
    w.direct.clearRetainingCapacity();
    _ = w.direct_arena.reset(.retain_capacity);
    const json = w.client.account_data.get("m.direct") orelse return;
    const arena = w.direct_arena.allocator();
    const by_user = std.json.parseFromSliceLeaky(std.json.ArrayHashMap([]const []const u8), arena, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| {
        log.warn("m.direct does not read: {t}", .{err});
        return;
    };
    for (by_user.map.values()) |rooms| {
        for (rooms) |id| try w.direct.put(w.gpa, id, {});
    }
}

/// `user_id` as the model shows them in `r`: by the name of their member
/// event, else by their id.
fn memberOf(batch: *Batch, r: *const matrix.Room, user_id: []const u8) Allocator.Error!Room.Member {
    const kept = try batch.dupe(user_id);
    if (r.members.get(user_id)) |m| if (m.display_name) |name| return .{
        .user_id = kept,
        .display_name = try batch.dupe(name),
        .avatar = try pictureOf(batch, m.avatar_url),
    };
    return .{ .user_id = kept, .display_name = kept };
}

/// Shows `member`, whom only their id names, as their profile does, which
/// the server is asked for. Whether the profile came.
fn nameByProfile(w: *Worker, batch: *Batch, member: *Room.Member) Allocator.Error!bool {
    if (!std.mem.eql(u8, member.display_name, member.user_id)) return false;
    const profile = w.client.fetchProfile(member.user_id) catch |err| {
        log.info("no profile of {s}: {t}", .{ member.user_id, err });
        return false;
    };
    if (profile.display_name) |name| member.display_name = try batch.dupe(name);
    member.avatar = try pictureOf(batch, profile.avatar_url);
    return true;
}

/// What `change` did to its room, as the model reads it, with its strings
/// in the batch's arena.
fn roomUpdateOf(w: *Worker, batch: *Batch, change: matrix.Changes.Change) !RoomUpdate {
    const arena = batch.arena();
    const r = change.room;
    const what = change.what;
    const is_new = what.joined or what.invited;
    var update: RoomUpdate = .{
        .id = try batch.dupe(r.id),
        .membership = switch (r.membership) {
            .join => .join,
            .invite => .invite,
            .leave, .ban, .knock => .leave,
        },
        .is_reset = what.timeline_reset,
    };
    if (is_new or what.state or what.members) update.state = .{
        .name = try arena.print("{f}", .{r}),
        .topic = if (r.topic) |topic| try batch.dupe(topic) else null,
        .encryption = if (r.encryption) |algorithm| try batch.dupe(algorithm) else null,
        .is_direct = w.direct.contains(r.id),
        .avatar = try pictureOf(batch, r.avatar_url orelse if (w.direct.contains(r.id)) w.otherAvatar(r) else null),
    };
    // A member's level shows beside their name, so the members are read
    // again when the levels change.
    if (is_new or what.members or what.power_levels) {
        const levels = try w.client.getPowerLevels(r);
        var members: std.ArrayList(Room.Member) = .empty;
        for (r.members.keys(), r.members.values()) |user_id, m| {
            const membership: Room.Membership = switch (m.membership) {
                .join => .join,
                .invite => .invite,
                .leave, .ban, .knock => continue,
            };
            const kept = try batch.dupe(user_id);
            try members.append(arena, .{
                .user_id = kept,
                .display_name = if (m.display_name) |name| try batch.dupe(name) else kept,
                // The `PowerLevels.infinite` of a creator in room version
                // 12 stays above every other level.
                .power_level = std.math.lossyCast(i32, levels.getUserLevel(user_id)),
                .membership = membership,
                .avatar = try pictureOf(batch, m.avatar_url),
            });
        }
        update.members = members.items;
    }
    if (r.membership == .invite and (is_new or what.members)) {
        if (w.client.getInviter(r)) |inviter| update.inviter = try memberOf(batch, r, inviter);
    }
    if (r.membership == .join and (is_new or what.power_levels)) {
        const levels = try w.client.getPowerLevels(r);
        const me = w.client.user_id.?;
        update.allowed = .{
            .invite = levels.allows(me, .invite),
            .send = levels.allows(me, .{ .send_message = "m.room.message" }),
            .send_sticker = levels.allows(me, .{ .send_message = "m.sticker" }),
            .react = levels.allows(me, .{ .send_message = "m.reaction" }),
            .redact_own = levels.allows(me, .redact_own),
            .redact_other = levels.allows(me, .redact_other),
            .edit_packs = packs.editable(levels, me),
        };
    }
    if (r.membership == .join and (is_new or what.other_state)) {
        update.packs = .{ .own = try packs.ofRoom(w, batch, r), .space = try packs.spaceOf(w, batch, r) };
    }
    if (is_new or what.typing) {
        const typing = try arena.alloc([]const u8, r.typing.items.len);
        for (typing, r.typing.items) |*kept, user_id| kept.* = try batch.dupe(user_id);
        update.typing = typing;
    }
    if (is_new or what.receipts) {
        var receipts: std.ArrayList(RoomUpdate.Receipt) = .empty;
        for (r.receipts.keys(), r.receipts.values()) |user_id, receipt| {
            if (receipt.is_private) continue;
            try receipts.append(arena, .{ .user_id = try batch.dupe(user_id), .event_id = try batch.dupe(receipt.event_id) });
        }
        update.receipts = receipts.items;
    }
    if (is_new or what.unread) update.unread = .{ .notifications = r.notification_count, .highlights = r.highlight_count };

    // The newest `new_events` events the server sent. This client's own
    // messages that wait for their echo stay behind them.
    const timeline = &r.timeline;
    var first = timeline.len();
    var remaining = change.new_events;
    while (first > 0 and remaining > 0) {
        first -= 1;
        if (timeline.get(first).send_state == .remote) remaining -= 1;
    }
    var happenings: std.ArrayList(Happening) = .empty;
    for (first..timeline.len()) |i| {
        const entry = timeline.get(i);
        if (entry.send_state != .remote) continue;
        if (try w.happeningOf(batch, r.id, entry)) |happening| try happenings.append(arena, happening);
    }
    update.happenings = happenings.items;
    return update;
}

/// The avatar of the first other member of `r` who has one, which a direct
/// chat with no avatar of its own shows, as Fractal shows it.
fn otherAvatar(w: *const Worker, r: *const matrix.Room) ?[]const u8 {
    const me = w.client.user_id orelse return null;
    for (r.members.keys(), r.members.values()) |user_id, m| {
        if (std.mem.eql(u8, user_id, me) or m.membership != .join) continue;
        if (m.avatar_url) |url| return url;
    }
    return null;
}

// Events.

/// The fields of message content that the app reads.
const MessageContent = struct {
    msgtype: ?[]const u8 = null,
    body: ?[]const u8 = null,
    format: ?[]const u8 = null,
    formatted_body: ?[]const u8 = null,
    @"m.new_content": ?struct {
        body: ?[]const u8 = null,
        format: ?[]const u8 = null,
        formatted_body: ?[]const u8 = null,
    } = null,
};

/// How a message's `formatted_body` formats it, read in `allocator`, or
/// null where it has none in HTML, or none that shows anything.
fn formattedOf(allocator: Allocator, format: ?[]const u8, formatted_body: ?[]const u8) Allocator.Error!?Formatted {
    const html = formatted_body orelse return null;
    if (!std.mem.eql(u8, format orelse return null, html_format)) return null;
    const tree = try Formatted.html.parse(allocator, html);
    return if (tree.nodes.len == 0) null else tree;
}

/// The fields of a whole event that the app reads beside its content.
const EventFields = struct {
    redacts: ?[]const u8 = null,
    content: ?struct { redacts: ?[]const u8 = null, membership: ?[]const u8 = null, displayname: ?[]const u8 = null } = null,
    unsigned: ?struct { prev_content: ?struct { membership: ?[]const u8 = null, displayname: ?[]const u8 = null } = null } = null,
};

/// Reads `json` into `T` in the batch's arena, or null when it does not
/// read as `T`. Every string is copied, so that it outlives the timeline.
fn readJson(comptime T: type, batch: *Batch, json: []const u8) ?T {
    return std.json.parseFromSliceLeaky(T, batch.arena(), json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch null;
}

/// Why this device cannot read `entry`, an encrypted event that did not
/// decrypt, as matrix-sdk says why it failed or what it waits for.
fn unreadableOf(entry: matrix.room.Timeline.Entry) Room.Content.Unreadable {
    if (entry.encryption == .failed) return switch (entry.failure) {
        .unsupported_algorithm => .unknown_algorithm,
        .none, .bad_event, .mismatched, .bad_message, .replayed => .bad,
    };
    switch (entry.withheld) {
        .none => {},
        inline else => |code| return .{ .withheld = @field(Room.Content.Unreadable.Withheld, @tagName(code)) },
    }
    return switch (entry.missing) {
        .sent_before_device => .before_device,
        .unknown_message_index => .later_key,
        .none, .unknown_session => .missing_key,
    };
}

/// What `entry` of the room `room_id` does to the room as the app shows it,
/// or null for an event the app does not show.
pub fn happeningOf(w: *Worker, batch: *Batch, room_id: []const u8, entry: matrix.room.Timeline.Entry) !?Happening {
    const event_type = entry.type;
    if (std.mem.eql(u8, event_type, "m.room.redaction")) {
        const fields = readJson(EventFields, batch, entry.raw) orelse return null;
        // Room version 11 moved `redacts` into the content.
        const target = fields.redacts orelse redacts: {
            const content = fields.content orelse return null;
            break :redacts content.redacts orelse return null;
        };
        if (w.reactions.fetchRemove(target)) |removed| {
            defer w.freeReaction(removed.key, removed.value);
            const reaction = removed.value;
            // The user gave the same one again, which stays.
            if (reaction.is_taken_back and w.findReaction(reaction) != null) return null;
            return .{ .unreaction = .{ .event_id = try batch.dupe(reaction.target), .key = try batch.dupe(reaction.key), .sender = try batch.dupe(reaction.sender) } };
        }
        return .{ .redaction = .{ .event_id = target } };
    }
    if (std.mem.eql(u8, event_type, "m.reaction")) {
        if (entry.is_redacted or entry.relation.kind != .annotation) return null;
        try w.rememberReaction(entry.id, room_id, entry.relation.event_id, entry.relation.key, entry.sender);
        if (w.reactions.getPtr(entry.id).?.is_taken_back) return null;
        return .{ .reaction = .{ .event_id = try batch.dupe(entry.relation.event_id), .key = try batch.dupe(entry.relation.key), .sender = try batch.dupe(entry.sender) } };
    }
    var item: Room.Item = .{
        .serial = 0,
        .event_id = try batch.dupe(entry.id),
        .sender = try batch.dupe(entry.sender),
        .ts = entry.origin_server_ts,
        .content = .redacted,
    };
    if (std.mem.eql(u8, event_type, "m.room.member")) {
        if (entry.is_redacted) return null;
        const fields = readJson(EventFields, batch, entry.raw) orelse return null;
        const content = fields.content orelse return null;
        const membership = content.membership orelse return null;
        const prev_content = if (fields.unsigned) |unsigned| unsigned.prev_content else null;
        const before: ?[]const u8 = if (prev_content) |prev| prev.membership else null;
        const change: @FieldType(Room.Content.MembershipChange, "change") = if (std.mem.eql(u8, membership, "join")) change: {
            // A member who changed a name or picture joined before.
            if (before != null and std.mem.eql(u8, before.?, "join")) return null;
            break :change .joined;
        } else if (std.mem.eql(u8, membership, "invite"))
            .invited
        else if (std.mem.eql(u8, membership, "leave") or std.mem.eql(u8, membership, "ban"))
            .left
        else
            return null;
        const target = entry.state_key orelse return null;
        // A leave names no one, so the name is the one it ended.
        const name = if (change == .left) if (prev_content) |prev| prev.displayname else null else content.displayname;
        item.content = .{ .membership = .{
            .change = change,
            .target = if (std.mem.eql(u8, target, entry.sender)) null else try batch.dupe(target),
            .name = name,
        } };
        return .{ .message = item };
    }
    switch (entry.encryption) {
        .missing_session, .failed => {
            // A redaction empties an encrypted event's content, which then
            // cannot decrypt, and the message shows as deleted.
            if (entry.is_redacted) return .{ .message = item };
            item.content = .{ .unreadable = unreadableOf(entry) };
            return .{ .message = item };
        },
        .none, .decrypted => {},
    }
    item.sender_trust = trust.senderTrust(w, entry);
    const is_sticker = std.mem.eql(u8, event_type, "m.sticker");
    if (!is_sticker and !std.mem.eql(u8, event_type, "m.room.message")) return null;
    if (entry.is_redacted) return .{ .message = item };
    if (is_sticker) {
        // A sticker has no words to edit.
        if (entry.relation.kind == .replace) return null;
        item.content = .{ .sticker = try media_content.readSticker(batch.arena(), entry.content) orelse return null };
        if (entry.relation.kind == .reply) item.reply_to = try batch.dupe(entry.relation.event_id);
        return .{ .message = item };
    }
    const content = readJson(MessageContent, batch, entry.content) orelse return null;
    const body = content.body orelse return null;
    switch (entry.relation.kind) {
        .replace => {
            const new = content.@"m.new_content" orelse return .{ .edit = .{ .event_id = try batch.dupe(entry.relation.event_id), .body = body } };
            return .{ .edit = .{
                .event_id = try batch.dupe(entry.relation.event_id),
                .body = new.body orelse body,
                .formatted = try formattedOf(batch.arena(), new.format, new.formatted_body),
            } };
        },
        .reply => {
            item.reply_to = try batch.dupe(entry.relation.event_id);
            // The HTML reader drops the quote of the reply's fallback, in
            // its `mx-reply`.
            item.content = .{ .text = .{
                .body = stripReplyFallback(body),
                .formatted = try formattedOf(batch.arena(), content.format, content.formatted_body),
            } };
        },
        .none, .annotation, .thread, .other => item.content = .{ .text = .{
            .body = body,
            .formatted = try formattedOf(batch.arena(), content.format, content.formatted_body),
        } },
    }
    const msgtype = content.msgtype orelse "m.text";
    if (try media_content.read(batch.arena(), msgtype, entry.content)) |file| {
        item.content = file;
    } else if (std.mem.eql(u8, msgtype, "m.emote")) {
        item.content = .{ .emote = item.content.text };
    } else if (std.mem.eql(u8, msgtype, "m.notice")) {
        item.content = .{ .notice = item.content.text };
    } else if (std.mem.eql(u8, msgtype, "m.key.verification.request")) {
        // Its body is for a client that cannot verify, which this one can.
        item.content = .{ .notice = .{ .body = "Asked to verify with emoji." } };
    }
    // Any other msgtype shows its body, as the specification asks of a
    // client that does not know it.
    return .{ .message = item };
}

/// The body of a reply without the lines that quote the message it
/// answers, which a reply of the specification before v1.13 begins with:
/// lines that start with ">", then an empty line.
fn stripReplyFallback(body: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, body, ">")) return body;
    var rest = body;
    while (std.mem.startsWith(u8, rest, ">")) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse return body;
        rest = rest[end + 1 ..];
    }
    return std.mem.cutPrefix(u8, rest, "\n") orelse rest;
}

test isPlain {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const path = try std.mem.print(&buffer, ".zig-cache/tmp/{s}/store.db", .{&tmp.sub_path});
    try std.testing.expect(!isPlain(io, path));
    for ([_]struct { []const u8, bool }{
        .{ "SQLite format 3\x00 and a page", true },
        .{ "SQLite format 3", false },
        .{ "another program's file", false },
        .{ "", false },
    }) |case| {
        const bytes, const expected = case;
        try tmp.dir.writeFile(io, .{ .sub_path = "store.db", .data = bytes });
        try std.testing.expectEqual(expected, isPlain(io, path));
    }
}

test stripReplyFallback {
    try std.testing.expectEqualStrings("yes", stripReplyFallback("> <@bob:x> lunch?\n> soon\n\nyes"));
    try std.testing.expectEqualStrings("> not a fallback", stripReplyFallback("> not a fallback"));
    try std.testing.expectEqualStrings("plain", stripReplyFallback("plain"));
}

test "a deleted encrypted message shows as deleted, not as one this device cannot read" {
    const gpa = std.testing.allocator;
    const w = try Worker.create(gpa, std.testing.io, .{});
    defer w.destroy();
    const batch = try Batch.create(gpa);
    defer batch.destroy(gpa);
    var timeline: matrix.room.Timeline = .empty;
    defer timeline.deinit(gpa);
    // A redaction empties the content, and with it the algorithm.
    try timeline.append(gpa, .{ .raw = "{}", .id = "$gone", .type = "m.room.encrypted", .sender = "@bob:x", .is_redacted = true }, .{}, .{ .chunk = 1 }, .{ .encryption = .failed, .failure = .unsupported_algorithm });
    const happening = (try w.happeningOf(batch, "!a:x", timeline.get(0))).?;
    try std.testing.expect(happening.message.content == .redacted);
}

test "a reaction the user took back stays away, and its redaction leaves the one given after it" {
    const gpa = std.testing.allocator;
    const w = try Worker.create(gpa, std.testing.io, .{});
    defer w.destroy();
    const batch = try Batch.create(gpa);
    defer batch.destroy(gpa);
    var timeline: matrix.room.Timeline = .empty;
    defer timeline.deinit(gpa);
    for ([_][]const u8{ "$first", "$second" }) |id| {
        try timeline.append(gpa, .{ .raw = "{}", .id = id, .type = "m.reaction", .sender = "@alice:x" }, .{ .kind = .annotation, .event_id = "$message", .key = "👍" }, .{ .chunk = 1 }, .{});
    }
    try timeline.append(gpa, .{ .raw = "{\"redacts\":\"$first\"}", .id = "$redaction", .type = "m.room.redaction", .sender = "@alice:x" }, .{}, .{ .chunk = 1 }, .{});

    // The worker sent the first and took it back before a sync returned it.
    try w.rememberReaction("$first", "!a:x", "$message", "👍", "@alice:x");
    w.reactions.getPtr("$first").?.is_taken_back = true;
    try std.testing.expectEqual(null, try w.happeningOf(batch, "!a:x", timeline.get(0)));
    try std.testing.expect((try w.happeningOf(batch, "!a:x", timeline.get(1))).? == .reaction);
    try std.testing.expectEqual(null, try w.happeningOf(batch, "!a:x", timeline.get(2)));

    // The model may still have got the first from an earlier sync, so where
    // no other followed it, its redaction takes it away.
    w.forgetReactions();
    try w.rememberReaction("$first", "!a:x", "$message", "👍", "@alice:x");
    w.reactions.getPtr("$first").?.is_taken_back = true;
    try std.testing.expect((try w.happeningOf(batch, "!a:x", timeline.get(2))).? == .unreaction);
}

test "a sticker is a message that shows its picture, answers another, and shows as deleted once it is" {
    const gpa = std.testing.allocator;
    const w = try Worker.create(gpa, std.testing.io, .{});
    defer w.destroy();
    const batch = try Batch.create(gpa);
    defer batch.destroy(gpa);
    var timeline: matrix.room.Timeline = .empty;
    defer timeline.deinit(gpa);
    const content =
        \\{"body":"a waving cat","url":"mxc://example.org/wave","info":{"w":256,"h":192,"thumbnail_url":"mxc://example.org/small"}}
    ;
    const events = [_]struct { @FieldType(matrix.room.Timeline.Entry, "relation"), []const u8, bool }{
        .{ .{ .kind = .reply, .event_id = "$asked" }, content, false },
        .{ .{}, "{}", true },
        .{ .{ .kind = .replace, .event_id = "$0" }, content, false },
        .{ .{}, "[]", false },
    };
    for (events, 0..) |event, i| {
        const relation, const event_content, const is_redacted = event;
        try timeline.append(gpa, .{ .raw = "{}", .id = "$e", .type = "m.sticker", .sender = "@bob:x", .content = event_content, .is_redacted = is_redacted }, relation, .{ .chunk = 1, .index = @intCast(i) }, .{});
    }
    const item = (try w.happeningOf(batch, "!a:x", timeline.get(0))).?.message;
    try std.testing.expectEqualStrings("a waving cat", item.content.sticker.body);
    try std.testing.expectEqualStrings("mxc://example.org/wave", item.content.sticker.picture.source.?.url);
    try std.testing.expectEqual(256, item.content.sticker.picture.width);
    try std.testing.expectEqualStrings("$asked", item.reply_to.?);
    try std.testing.expect((try w.happeningOf(batch, "!a:x", timeline.get(1))).?.message.content == .redacted);
    try std.testing.expectEqual(null, try w.happeningOf(batch, "!a:x", timeline.get(2)));
    try std.testing.expectEqual(null, try w.happeningOf(batch, "!a:x", timeline.get(3)));
}

test "a message's formatted body reads as a tree, without a reply's fallback, and an edit carries its own" {
    const gpa = std.testing.allocator;
    const w = try Worker.create(gpa, std.testing.io, .{});
    defer w.destroy();
    const batch = try Batch.create(gpa);
    defer batch.destroy(gpa);
    var timeline: matrix.room.Timeline = .empty;
    defer timeline.deinit(gpa);
    const Kind = Formatted.Kind;
    try timeline.append(gpa, .{
        .raw = "{}",
        .id = "$code",
        .type = "m.room.message",
        .sender = "@bob:x",
        .content =
        \\{"msgtype":"m.text","body":"`zig build`","format":"org.matrix.custom.html","formatted_body":"<code>zig build</code>"}
        ,
    }, .{}, .{ .chunk = 1, .index = 0 }, .{});
    try timeline.append(gpa, .{
        .raw = "{}",
        .id = "$reply",
        .type = "m.room.message",
        .sender = "@bob:x",
        .content =
        \\{"msgtype":"m.text","body":"> <@a:x> hi\n\n**yes**","format":"org.matrix.custom.html","formatted_body":"<mx-reply><blockquote>hi</blockquote></mx-reply><strong>yes</strong>"}
        ,
    }, .{ .kind = .reply, .event_id = "$code" }, .{ .chunk = 1, .index = 1 }, .{});
    try timeline.append(gpa, .{
        .raw = "{}",
        .id = "$edit",
        .type = "m.room.message",
        .sender = "@bob:x",
        .content =
        \\{"msgtype":"m.text","body":"* _no_","m.new_content":{"msgtype":"m.text","body":"_no_","format":"org.matrix.custom.html","formatted_body":"<em>no</em>"}}
        ,
    }, .{ .kind = .replace, .event_id = "$reply" }, .{ .chunk = 1, .index = 2 }, .{});
    try timeline.append(gpa, .{
        .raw = "{}",
        .id = "$plain",
        .type = "m.room.message",
        .sender = "@bob:x",
        .content =
        \\{"msgtype":"m.text","body":"<b>as text</b>","format":"text/markdown","formatted_body":"<b>as text</b>"}
        ,
    }, .{}, .{ .chunk = 1, .index = 3 }, .{});

    const code = (try w.happeningOf(batch, "!a:x", timeline.get(0))).?.message.content.text.formatted.?;
    try std.testing.expectEqual(Kind.code, code.nodes[0].kind);
    try std.testing.expectEqualStrings("zig build", code.nodes[1].text);

    const reply = (try w.happeningOf(batch, "!a:x", timeline.get(1))).?.message.content.text;
    try std.testing.expectEqualStrings("**yes**", reply.body);
    try std.testing.expectEqual(2, reply.formatted.?.nodes.len);
    try std.testing.expectEqual(Kind.bold, reply.formatted.?.nodes[0].kind);

    const edit = (try w.happeningOf(batch, "!a:x", timeline.get(2))).?.edit;
    try std.testing.expectEqualStrings("_no_", edit.body);
    try std.testing.expectEqual(Kind.italic, edit.formatted.?.nodes[0].kind);

    // Only HTML formats a message.
    try std.testing.expectEqual(null, (try w.happeningOf(batch, "!a:x", timeline.get(3))).?.message.content.text.formatted);
}

test "a message this device cannot read says why" {
    const gpa = std.testing.allocator;
    const w = try Worker.create(gpa, std.testing.io, .{});
    defer w.destroy();
    const batch = try Batch.create(gpa);
    defer batch.destroy(gpa);
    var timeline: matrix.room.Timeline = .empty;
    defer timeline.deinit(gpa);
    const Clear = matrix.room.Timeline.Clear;
    const cases = [_]struct { clear: Clear, why: Room.Content.Unreadable }{
        .{ .clear = .{ .encryption = .missing_session, .missing = .sent_before_device }, .why = .before_device },
        .{ .clear = .{ .encryption = .missing_session, .missing = .unknown_session }, .why = .missing_key },
        .{ .clear = .{ .encryption = .missing_session, .missing = .unknown_message_index }, .why = .later_key },
        .{ .clear = .{ .encryption = .missing_session }, .why = .missing_key },
        .{ .clear = .{ .encryption = .missing_session, .missing = .sent_before_device, .withheld = .unverified }, .why = .{ .withheld = .unverified } },
        .{ .clear = .{ .encryption = .missing_session, .withheld = .no_olm }, .why = .{ .withheld = .no_olm } },
        .{ .clear = .{ .encryption = .failed, .failure = .unsupported_algorithm }, .why = .unknown_algorithm },
        .{ .clear = .{ .encryption = .failed, .failure = .bad_message }, .why = .bad },
    };
    for (cases, 0..) |case, i| {
        try timeline.append(gpa, .{ .raw = "{}", .id = "$e", .type = "m.room.encrypted", .sender = "@bob:x", .origin_server_ts = 1_000 }, .{}, .{ .chunk = 1, .index = @intCast(i) }, case.clear);
    }
    for (cases, 0..) |case, i| {
        const happening = (try w.happeningOf(batch, "!a:x", timeline.get(i))).?;
        try std.testing.expectEqual(case.why, happening.message.content.unreadable);
    }
}

test readUpTo {
    const gpa = std.testing.allocator;
    var timeline: matrix.room.Timeline = .empty;
    defer timeline.deinit(gpa);
    const events = [_]struct { id: []const u8, type: []const u8, relation: matrix.event.Relation = .{} }{
        .{ .id = "$seen", .type = "m.room.message" },
        .{ .id = "$edit", .type = "m.room.message", .relation = .{ .kind = .replace, .event_id = "$seen" } },
        .{ .id = "$like", .type = "m.reaction", .relation = .{ .kind = .annotation, .event_id = "$seen", .key = "👍" } },
        .{ .id = "$renamed", .type = "m.room.member" },
        .{ .id = "$new", .type = "m.sticker" },
        .{ .id = "$after", .type = "m.reaction" },
    };
    for (events, 0..) |e, i| {
        try timeline.append(gpa, .{ .raw = "{}", .id = e.id, .type = e.type }, e.relation, .{ .chunk = 1, .index = @intCast(i) }, .{});
    }
    try std.testing.expectEqualStrings("$renamed", readUpTo(&timeline, "$seen"));
    try std.testing.expectEqualStrings("$after", readUpTo(&timeline, "$new"));
    try std.testing.expectEqualStrings("$gone", readUpTo(&timeline, "$gone"));
}
