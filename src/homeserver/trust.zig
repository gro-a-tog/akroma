//! The worker's jobs of trust: setting the account up at its first sign-in,
//! verifying by emoji, opening secret storage, restoring the key backup, and
//! telling the model how far each device and user is trusted. Every secret
//! that passes through here is zeroed when it is done with.

const std = @import("std");
const Allocator = std.mem.Allocator;
const matrix = @import("matrix");
const Model = @import("../Model.zig");
const Trust = Model.Trust;
const Worker = @import("Worker.zig");
const Batch = Worker.Batch;
const Verification = matrix.crypto.Verification;

const log = std.log.scoped(.trust);

/// What the worker keeps of trust between jobs.
pub const State = struct {
    /// This device was verified by another of the account's, which sends
    /// the backup's key after it: once the key comes, the backup is
    /// restored.
    is_awaiting_backup: bool = false,
    /// This device made the account's secret storage, which the account
    /// data of a later sync shows.
    has_made_storage: bool = false,
    /// What the model was last told of the account's security, so that a
    /// sync tells it only of a change.
    security: ?Trust.Security = null,
};

/// An answer about trust for the model.
pub const Update = union(enum) {
    security: struct { security: Trust.Security, devices: []const Trust.Device },
    /// The step the page shows, and why its request failed.
    step: struct { step: Trust.Step, failure: ?Trust.Failure = null },
    /// The request was answered, and the step stays.
    answered: ?Trust.Failure,
    /// The recovery key, which the model takes, and null once it took it.
    recovery_key: ?*Trust.RecoveryKey,
    /// Every flow the client knows, and the one the user just asked for.
    flows: struct { flows: []const Trust.Flow, opened: ?[]const u8 = null },
    users: []const UserMark,
    /// Messages whose keys came late, or whose senders' devices were
    /// checked late.
    decrypted: struct { room_id: []const u8, events: []const Decrypted },
    /// How many room keys the backup lacks, before a sign-out.
    unbacked: usize,

    /// Zeroes and frees what the model did not take.
    pub fn deinit(update: *Update, gpa: Allocator) void {
        switch (update.*) {
            .recovery_key => |*key| if (key.*) |k| {
                k.destroy(gpa);
                key.* = null;
            },
            else => {},
        }
    }
};

pub const UserMark = struct { user_id: []const u8, trust: Trust.UserTrust };

/// A message that came encrypted, as it reads now.
pub const Decrypted = struct {
    event_id: []const u8,
    sender_trust: ?Trust.SenderTrust,
    /// The message, for one that decrypted.
    happening: ?Worker.Happening,
};

pub fn runJob(w: *Worker, batch: *Batch, request: Trust.Request) !void {
    switch (request) {
        .set_up => |set_up| try setUp(w, batch, set_up.password),
        .new_recovery_key => try makeRecoveryKey(w, batch),
        .recover => |r| try recover(w, batch, r.kind, r.secret),
        .verify_this_device => {
            const me = w.client.user_id orelse return error.NotLoggedIn;
            const v = w.client.requestVerification(me, .{}) catch |err| {
                log.warn("could not ask the other devices to verify: {t}", .{err});
                return add(batch, .{ .answered = .unavailable });
            };
            try addFlows(w, batch, v.flow_id);
        },
        .verify_user => |asked| {
            const r = w.client.getRoom(asked.room_id) orelse return error.UnknownRoom;
            const v = w.client.requestVerification(asked.user_id, .{ .room = r }) catch |err| {
                log.warn("could not ask {s} to verify: {t}", .{ asked.user_id, err });
                return add(batch, .{ .answered = .unavailable });
            };
            try addFlows(w, batch, v.flow_id);
        },
        .accept => |id| try step(w, batch, id, matrix.Client.acceptVerification),
        .confirm => |id| try step(w, batch, id, matrix.Client.confirmSas),
        .mismatch => |id| try step(w, batch, id, matrix.Client.mismatchSas),
        .cancel => |id| try step(w, batch, id, matrix.Client.cancelVerification),
        .check_sign_out => {
            // A device that backs up sends what the backup lacks first, so
            // that its sign-out loses nothing.
            w.client.uploadBackup() catch |err| log.warn("could not back up the room keys: {t}", .{err});
            try add(batch, .{ .unbacked = try countUnbacked(w) });
        },
        .dismiss => |id| {
            if (findFlow(w, id)) |v| w.client.dismissVerification(v);
            try addFlows(w, batch, null);
        },
    }
}

fn add(batch: *Batch, update: Update) Allocator.Error!void {
    try batch.add(.{ .trust = update });
}

/// Runs `call` on the flow `id`, and tells the model where the flows
/// stand after it, the flow included when the call failed.
fn step(w: *Worker, batch: *Batch, id: []const u8, comptime call: anytype) !void {
    const v = findFlow(w, id) orelse return addFlows(w, batch, null);
    call(&w.client, v) catch |err| log.warn("a step of the verification {s} failed: {t}", .{ id, err });
    startReady(w);
    try addFlows(w, batch, null);
    try addAfterFlows(w, batch);
}

fn findFlow(w: *Worker, id: []const u8) ?*Verification {
    for (w.client.verifications()) |v| {
        if (std.mem.eql(u8, v.flow_id, id)) return v;
    }
    return null;
}

// Signing in.

/// Reads where the account stands after a sign-in: an account with no
/// identity is set up, and a new device of one that has an identity asks
/// to be verified.
pub fn afterSignIn(w: *Worker, batch: *Batch) !void {
    // A client with no pickle key encrypts nothing, and has no trust.
    if (w.client.crypto == null) return;
    const me = w.client.user_id orelse return;
    _ = w.client.queryKeys(&.{me}) catch |err| {
        log.warn("could not read the account's keys: {t}", .{err});
        return;
    };
    if (try w.client.masterKey(me) == null) return setUp(w, batch, null);
    const security = try addSecurity(w, batch);
    if (!security.is_verified) try add(batch, .{ .step = .{ .step = .unverified } });
}

/// Makes the account's cross-signing keys with `password` for a server
/// that asks for it, turns key backup on and keeps both in a new secret
/// storage, whose recovery key goes to the model.
fn setUp(w: *Worker, batch: *Batch, password: ?[]const u8) !void {
    const c = &w.client;
    c.bootstrapCrossSigning(.{ .password = password }) catch |err| {
        log.info("could not make the cross-signing keys: {t}", .{err});
        return add(batch, .{
            .step = switch (err) {
                // The server asks who the user is, or did not take the
                // password.
                error.Unauthorized, error.Forbidden => .{ .step = .password, .failure = if (password != null) .refused else null },
                else => .{ .step = .none, .failure = .unavailable },
            },
        });
    };
    _ = c.enableBackup() catch |err| log.warn("could not turn key backup on: {t}", .{err});
    try addRecoveryKey(w, batch);
    c.uploadBackup() catch |err| log.warn("could not back up the room keys: {t}", .{err});
    _ = try addSecurity(w, batch);
}

/// Makes a new secret storage of every secret this device holds, with a
/// backup that its key goes into when the account has none, and hands its
/// recovery key to the model.
fn makeRecoveryKey(w: *Worker, batch: *Batch) !void {
    const c = &w.client;
    const me = c.user_id orelse return error.NotLoggedIn;
    if (try c.masterKey(me) == null) return setUp(w, batch, null);
    const security = try securityOf(w);
    if (!security.holds_keys) {
        // A storage made now would lack the keys that sign, which this
        // device has not got.
        return add(batch, .{ .step = .{ .step = .unverified } });
    }
    if (!security.has_backup) {
        _ = c.enableBackup() catch |err| log.warn("could not turn key backup on: {t}", .{err});
    }
    try addRecoveryKey(w, batch);
    if (!security.has_backup) c.uploadBackup() catch |err| log.warn("could not back up the room keys: {t}", .{err});
    _ = try addSecurity(w, batch);
}

fn addRecoveryKey(w: *Worker, batch: *Batch) !void {
    var key = w.client.enableSecretStorage(.{}) catch |err| {
        log.warn("could not make secret storage: {t}", .{err});
        return add(batch, .{ .step = .{ .step = .none, .failure = .unavailable } });
    };
    defer std.crypto.secureZero(u8, &key.buffer);
    w.trust_state.has_made_storage = true;
    const kept = try w.gpa.create(Trust.RecoveryKey);
    errdefer kept.destroy(w.gpa);
    kept.* = .{};
    const text = key.text();
    @memcpy(kept.buffer[0..text.len], text);
    kept.len = text.len;
    try add(batch, .{ .recovery_key = kept });
}

/// Opens secret storage with `secret`, a recovery key or a passphrase, and
/// restores the key backup.
fn recover(w: *Worker, batch: *Batch, kind: Trust.SecretKind, secret: []const u8) !void {
    const c = &w.client;
    c.openSecretStorage(switch (kind) {
        .recovery_key => .{ .recovery_key = secret },
        .passphrase, .password => .{ .passphrase = secret },
    }) catch |err| {
        log.info("could not open secret storage: {t}", .{err});
        return add(batch, .{ .answered = switch (err) {
            error.WrongRecoveryKey => .wrong_key,
            error.NoSecretStorage => .no_storage,
            else => .unavailable,
        } });
    };
    const failure = try restore(w, batch);
    try add(batch, .{ .step = .{ .step = .none, .failure = failure } });
    _ = try addSecurity(w, batch);
}

/// Restores the key backup, and tells the model of every message that
/// read after it.
fn restore(w: *Worker, batch: *Batch) !?Trust.Failure {
    const changes = w.client.restoreBackup() catch |err| {
        log.warn("could not restore the key backup: {t}", .{err});
        return switch (err) {
            error.UntrustedBackup => .untrusted_backup,
            // An account with no backup has nothing to restore.
            error.NotFound, error.NoBackupKey => null,
            else => .unavailable,
        };
    };
    for (changes.rooms.items) |change| {
        if (change.decrypted_events != 0) try addDecrypted(w, batch, change.room);
    }
    return null;
}

// What a sync changed.

/// Tells the model what the sync changed of trust: messages that read or
/// were checked late, users whose identity changed, the verifications,
/// and where the account stands once a verification ends; and restores
/// the backup once its key came. A sync that changed none of these and
/// waits for no key does nothing.
pub fn afterSync(w: *Worker, batch: *Batch, changes: *const matrix.Changes) !void {
    if (w.client.crypto == null) return;
    for (changes.rooms.items) |change| {
        // matrix-sdk notes `missing` when it learns anew why an event waits
        // for its key, and the line that says why reads otherwise.
        if (change.decrypted_events != 0 or change.checked_events != 0 or change.what.missing) try addDecrypted(w, batch, change.room);
        if ((change.what.joined or change.what.members) and change.room.encryption != null) {
            try addUsers(w, batch, change.room.members.keys());
        }
    }
    if (changes.identities.len != 0) {
        var users: std.ArrayList([]const u8) = .empty;
        defer users.deinit(w.gpa);
        var is_own = false;
        for (changes.identities) |change| {
            try users.append(w.gpa, change.user_id);
            if (std.mem.eql(u8, change.user_id, w.client.user_id orelse "")) is_own = true;
        }
        try addUsers(w, batch, users.items);
        // The account's own trust changes when another of its devices signs
        // in or out, or is verified elsewhere, and the device list with it.
        if (is_own) _ = try addSecurity(w, batch);
    }
    if (changes.has_verifications) {
        startReady(w);
        try addFlows(w, batch, null);
        try addAfterFlows(w, batch);
    }
    if (w.trust_state.is_awaiting_backup and try holdsBackupKey(w)) {
        w.trust_state.is_awaiting_backup = false;
        if (try restore(w, batch)) |failure| log.warn("the backup did not restore: {t}", .{failure});
        _ = try addSecurity(w, batch);
    } else if (changes.has_account_data or w.trust_state.is_awaiting_backup) {
        // Secret storage shows in the account data, and the keys that a
        // verification brings come in a later sync than its end.
        if (w.trust_state.security) |told| {
            const security = try securityOf(w);
            if (!std.meta.eql(security, told)) _ = try addSecurity(w, batch);
        }
    }
}

/// Starts the emoji of each flow this device asked for once the other
/// side is ready, as the side that asked starts them.
fn startReady(w: *Worker) void {
    for (w.client.verifications()) |v| {
        if (v.state == .ready and v.we_requested and !v.we_started) {
            w.client.startSas(v) catch |err| log.warn("could not start the emoji of {s}: {t}", .{ v.flow_id, err });
        }
    }
}

/// After the flows moved: the users whose flows ended, and where the
/// account stands. A verification of this device by another of the
/// account's waits for the backup's key.
fn addAfterFlows(w: *Worker, batch: *Batch) !void {
    const me = w.client.user_id orelse return;
    var users: std.ArrayList([]const u8) = .empty;
    defer users.deinit(w.gpa);
    for (w.client.verifications()) |v| {
        if (v.state != .done) continue;
        try users.append(w.gpa, v.other_user);
        if (std.mem.eql(u8, v.other_user, me) and !try holdsBackupKey(w)) w.trust_state.is_awaiting_backup = true;
    }
    if (users.items.len != 0) try addUsers(w, batch, users.items);
    _ = try addSecurity(w, batch);
}

/// How many room keys this device holds that the key backup lacks. A key
/// restored from the backup is in it already.
fn countUnbacked(w: *Worker) !usize {
    if (w.client.crypto == null) return 0;
    return @intCast(try w.client.countUnbackedKeys());
}

fn holdsBackupKey(w: *Worker) !bool {
    if (w.client.crypto == null) return false;
    return (try w.client.getKeyStatus()).has_backup_key;
}

/// Hands the model every flow the client knows. `opened` names the one the
/// user just asked for, whose page opens.
fn addFlows(w: *Worker, batch: *Batch, opened: ?[]const u8) !void {
    const arena = batch.arena();
    const list = w.client.verifications();
    const flows = try arena.alloc(Trust.Flow, list.len);
    for (flows, list) |*f, v| f.* = try flowOf(batch, v);
    try add(batch, .{ .flows = .{ .flows = flows, .opened = if (opened) |id| try batch.dupe(id) else null } });
}

/// What the model shows of `v`, with its strings in the batch.
fn flowOf(batch: *Batch, v: *const Verification) !Trust.Flow {
    var f: Trust.Flow = .{
        .id = try batch.dupe(v.flow_id),
        .other_user = try batch.dupe(v.other_user),
        .other_device = if (v.other_device) |d| try batch.dupe(d) else null,
        .room_id = if (v.room_id) |r| try batch.dupe(r) else null,
        .is_ours = v.we_requested,
        .state = switch (v.state) {
            .requested => .requested,
            .ready => .ready,
            .started, .accepted, .keys_sent => .exchanging,
            .keys_exchanged => if (v.is_confirmed) .confirmed else .comparing,
            .confirmed, .mac_verified => .confirmed,
            .done => .done,
            .cancelled => .cancelled,
        },
        .decimals = v.decimals(),
        .is_cancelled_by_us = v.is_cancelled_by_us,
    };
    // The emoji's strings are the constants of matrix-sdk's table, which
    // live as long as the program.
    if (v.emoji()) |emoji| {
        var shown: [7]Trust.Emoji = undefined;
        for (&shown, emoji) |*s, e| s.* = .{ .symbol = e.symbol, .description = e.description };
        f.emoji = shown;
    }
    if (v.cancel_code) |code| f.cancel_reason = reasonOf(code);
    return f;
}

/// What the page says of a flow that ended with `code`.
fn reasonOf(code: Verification.CancelCode) []const u8 {
    return switch (code) {
        .user => "The verification was cancelled.",
        .timeout => "The verification took too long.",
        .mismatched_sas => "The emoji did not match, so the devices do not trust each other.",
        .key_mismatch, .mismatched_commitment => "The keys did not match. Someone may be in between.",
        .accepted => "Another device answered the request.",
        .unknown_method, .unknown_transaction => "The other device cannot verify with emoji.",
        .unexpected_message, .invalid_message, .user_mismatch => "The other device sent something unexpected.",
    };
}

/// Tells the model how far each of `user_ids` is trusted.
fn addUsers(w: *Worker, batch: *Batch, user_ids: []const []const u8) !void {
    const marks = try batch.arena().alloc(UserMark, user_ids.len);
    for (marks, user_ids) |*mark, user_id| {
        mark.* = .{ .user_id = try batch.dupe(user_id), .trust = userTrustOf(w, user_id) };
    }
    try add(batch, .{ .users = marks });
}

fn userTrustOf(w: *Worker, user_id: []const u8) Trust.UserTrust {
    const user_trust = w.client.userTrust(user_id) catch return .unknown;
    return switch (user_trust) {
        inline else => |t| @field(Trust.UserTrust, @tagName(t)),
    };
}

/// How far the device that sent `entry` is trusted, for an event that came
/// encrypted, and null for one that did not.
pub fn senderTrust(w: *Worker, entry: matrix.room.Timeline.Entry) ?Trust.SenderTrust {
    if (entry.encryption != .decrypted) return null;
    // matrix-sdk names this device as the sender of a message of its own
    // session, so only a key from the backup or another device names none.
    const device_id = entry.sender_device orelse return .unknown_device;
    const device_trust = w.client.deviceTrust(entry.sender, device_id) catch return .unverified;
    return switch (device_trust) {
        inline else => |t| @field(Trust.SenderTrust, @tagName(t)),
    };
}

/// Tells the model how every message that came encrypted in `r` reads
/// now, and why each that still waits for its key does. Its cost grows
/// with the events the client holds of the room, so it runs only when a
/// sync or a restore says keys came, senders were checked, or a reason to
/// wait changed.
fn addDecrypted(w: *Worker, batch: *Batch, r: *const matrix.Room) !void {
    const arena = batch.arena();
    var events: std.ArrayList(Decrypted) = .empty;
    const timeline = &r.timeline;
    for (0..timeline.len()) |i| {
        const entry = timeline.get(i);
        if (entry.encryption != .decrypted and entry.encryption != .missing_session) continue;
        const happening = try w.happeningOf(batch, r.id, entry);
        try events.append(arena, .{
            .event_id = try batch.dupe(entry.id),
            .sender_trust = senderTrust(w, entry),
            .happening = happening,
        });
    }
    if (events.items.len == 0) return;
    try add(batch, .{ .decrypted = .{ .room_id = try batch.dupe(r.id), .events = events.items } });
}

/// Reads where the account stands, and tells the model, with its devices.
fn addSecurity(w: *Worker, batch: *Batch) !Trust.Security {
    const security = try securityOf(w);
    const devices = try devicesOf(w, batch);
    try add(batch, .{ .security = .{ .security = security, .devices = devices } });
    w.trust_state.security = security;
    return security;
}

/// Where the account stands, as matrix-sdk's `Client` says: which private
/// keys this device holds, whether it backs up, and whether the account's
/// self-signing key signed it, which `deviceTrust` judges by signatures.
fn securityOf(w: *Worker) !Trust.Security {
    const c = &w.client;
    const me = c.user_id orelse return .{};
    const this = c.device_id orelse return .{};
    if (c.crypto == null) return .{};
    const status = try c.getKeyStatus();
    return .{
        .has_identity = try c.masterKey(me) != null,
        .is_verified = try c.deviceTrust(me, this) == .verified,
        .holds_keys = status.has_master and status.has_self_signing and status.has_user_signing,
        .has_backup = status.has_backup_key,
        .is_backing_up = status.is_backing_up,
        .has_storage = w.trust_state.has_made_storage or c.account_data.contains("m.secret_storage.default_key"),
    };
}

/// The account's devices, this one first, with their strings in the
/// batch.
fn devicesOf(w: *Worker, batch: *Batch) ![]const Trust.Device {
    const c = &w.client;
    const me = c.user_id orelse return &.{};
    const this = c.device_id orelse return &.{};
    const arena = batch.arena();
    const Visitor = struct {
        arena: Allocator,
        ids: std.ArrayList([]const u8) = .empty,

        pub fn device(v: *@This(), device_id: []const u8, curve25519: []const u8, ed25519: []const u8) !void {
            _ = curve25519;
            _ = ed25519;
            try v.ids.append(v.arena, try v.arena.dupe(u8, device_id));
        }
    };
    var visitor: Visitor = .{ .arena = arena };
    try c.loadDevices(me, &visitor);
    var devices: std.ArrayList(Trust.Device) = .empty;
    try devices.append(arena, .{ .id = try batch.dupe(this), .trust = deviceTrustOf(w, me, this), .is_this = true });
    // The trust of a device reads the store, so it waits until the
    // statement that lists them is done.
    for (visitor.ids.items) |id| {
        if (std.mem.eql(u8, id, this)) continue;
        try devices.append(arena, .{ .id = id, .trust = deviceTrustOf(w, me, id) });
    }
    return devices.items;
}

fn deviceTrustOf(w: *Worker, user_id: []const u8, device_id: []const u8) Trust.DeviceTrust {
    const device_trust = w.client.deviceTrust(user_id, device_id) catch return .unverified;
    return switch (device_trust) {
        inline else => |t| @field(Trust.DeviceTrust, @tagName(t)),
    };
}

// The model's side, on the window's thread.

/// Writes `update` into the model. The recovery key goes to the model,
/// and the update holds it no more.
pub fn apply(model: *Model, update: *Update) Allocator.Error!void {
    const trust = &model.trust;
    switch (update.*) {
        .security => |s| {
            const devices = try model.arena().alloc(Trust.Device, s.devices.len);
            for (devices, s.devices) |*kept, d| kept.* = .{ .id = try model.keep(d.id), .trust = d.trust, .is_this = d.is_this };
            trust.setSecurity(s.security, devices);
        },
        .step => |s| trust.setStep(s.step, s.failure),
        .answered => |failure| trust.finishRequest(failure),
        .recovery_key => |*key| if (key.*) |k| {
            key.* = null;
            trust.showRecoveryKey(k);
        },
        .flows => |f| try trust.setFlows(f.flows, f.opened),
        .users => |marks| for (marks) |mark| try trust.setUserTrust(mark.user_id, mark.trust),
        .decrypted => |d| try applyDecrypted(model, d.room_id, d.events),
        .unbacked => |count| try trust.finishSignOutCheck(count),
    }
}

/// Gives each message of `events` that the room holds the trust of its
/// sender's device, and the content it now reads with in place of the
/// line that said it could not be read. A walk over the room's items with
/// a set of the ids finds them, so the cost grows with the room's items
/// and not with their product.
fn applyDecrypted(model: *Model, room_id: []const u8, events: []const Decrypted) Allocator.Error!void {
    const r = model.roomById(room_id) orelse return;
    var by_id: std.hash_map.String(usize) = .empty;
    defer by_id.deinit(model.gpa);
    try by_id.ensureTotalCapacity(model.gpa, @intCast(events.len));
    for (events, 0..) |e, i| by_id.putAssumeCapacity(e.event_id, i);
    var is_changed = false;
    for (r.items.items, 0..) |*item, index| {
        // A reply shows what the message it quotes says.
        var is_item_changed = if (item.reply_to) |id| by_id.contains(id) else false;
        if (by_id.get(item.event_id)) |at| {
            const e = events[at];
            if (item.sender_trust != e.sender_trust) is_item_changed = true;
            item.sender_trust = e.sender_trust;
            if (isUnreadable(item.*)) if (e.happening) |happening| switch (happening) {
                .message => |message| {
                    const kept = try Source.keepItem(model, r, message);
                    item.content = kept.content;
                    item.reply_to = kept.reply_to;
                    is_item_changed = true;
                },
                else => {},
            };
        }
        if (is_item_changed) {
            r.touchItem(index);
            is_changed = true;
        }
    }
    if (is_changed) {
        r.touch();
        model.touch();
    }
}

const Source = @import("Source.zig");

/// Whether `item` is a message that this device could not read.
fn isUnreadable(item: Model.Room.Item) bool {
    return item.content == .unreadable;
}

const testing = std.testing;
const fake = @import("fake");

/// matrix-sdk's fake homeserver with its small world, whose events the
/// clock dates, since a client takes a request in a room only while it is
/// young.
const Server = struct {
    world: fake.World,
    hs: *fake.Homeserver,
    url_buffer: [64]u8,

    fn start() !*Server {
        const s = try testing.allocator.create(Server);
        errdefer testing.allocator.destroy(s);
        s.world = try fake.World.initSmall(testing.allocator);
        errdefer s.world.deinit();
        s.world.clock = testing.io;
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

    /// How many room keys the backup of `user_id` holds.
    fn backedUp(s: *Server, user_id: []const u8) usize {
        const world = s.hs.lock();
        defer s.hs.unlock();
        var count: usize = 0;
        for (world.trust.backups.items) |b| {
            if (std.mem.eql(u8, b.user_id, user_id) and !b.is_deleted) count += b.keys.items.len;
        }
        return count;
    }
};

/// One device: a model and the homeserver source that fills it, with a
/// store on disk in a data home of its own, since only a store on disk has
/// the pickle key that encryption needs, and `keepAccounts` removes the
/// other accounts of its data home.
const Device = struct {
    model: Model,
    source: Source,
    tmp: testing.TmpDir,
    data_home: [:0]u8,
    accounts: Source.Accounts,

    fn open(d: *Device) !void {
        d.tmp = testing.tmpDir(.{});
        errdefer d.tmp.cleanup();
        d.data_home = try d.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(d.data_home);
        d.accounts = try .open(testing.allocator, testing.io, .{ .data_home = d.data_home });
        errdefer d.accounts.close(testing.allocator);
        d.model = .init(testing.allocator);
        errdefer d.model.deinit();
        d.source = try .init(testing.allocator, testing.io, .{ .timeout_ms = 100 });
        errdefer d.source.deinit();
        try d.source.keepAccounts(&d.model, &d.accounts);
    }

    fn close(d: *Device) void {
        d.source.deinit();
        d.model.deinit();
        d.accounts.close(testing.allocator);
        testing.allocator.free(d.data_home);
        d.tmp.cleanup();
    }

    fn serve(d: *Device) !void {
        try d.source.serve(&d.model, 0);
    }
};

/// Serves `devices` until `isDone` says so, or fails after a minute.
fn serveUntil(devices: []const *Device, context: anytype, comptime isDone: fn (@TypeOf(context)) bool) !void {
    for (0..12_000) |_| {
        for (devices) |d| try d.serve();
        if (isDone(context)) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn isStep(d: *Device, s: Trust.Step) bool {
    return d.model.trust.step == s and !d.model.trust.is_pending;
}

fn isPasswordAsked(d: *Device) bool {
    return isStep(d, .password);
}

fn isKeyShown(d: *Device) bool {
    return isStep(d, .recovery_key) and d.model.trust.security != null and d.model.rooms.items.len != 0;
}

fn isUnverifiedAsked(d: *Device) bool {
    return isStep(d, .unverified) and d.model.rooms.items.len >= 4;
}

const alice = "@alice:fake.local";
const vault_id = "!vault:fake.local";

/// Signs `d` in as alice, until the trust page asks what `isAsked` reads.
fn signIn(d: *Device, s: *Server, comptime isAsked: fn (*Device) bool) !void {
    try d.model.requestSignIn(s.url(), "alice", "wonderland");
    try serveUntil(&.{d}, d, isAsked);
}

/// Sets alice's first device up, and returns its recovery key, which the
/// caller frees.
fn setUpFirst(d: *Device, s: *Server) ![]u8 {
    try signIn(d, s, isKeyShown);
    const key = try testing.allocator.dupe(u8, d.model.trust.recovery_key.?.text());
    d.model.trust.finishRecoveryKey();
    return key;
}

fn isSent(d: *Device) bool {
    const r = d.model.roomById(vault_id) orelse return false;
    const newest = r.latest() orelse return false;
    return newest.send_state == .remote and std.mem.eql(u8, newest.body() orelse "", "before the new device");
}

const Backed = struct { s: *Server, d: *Device };

fn isBackedUp(b: Backed) bool {
    return b.s.backedUp(alice) != 0;
}

/// Sends a message to the vault from `d`, and waits until its room key is
/// in the backup.
fn sendBackedUp(d: *Device, s: *Server) !void {
    const vault = d.model.roomById(vault_id).?;
    try d.model.sendText(vault, "before the new device", .{});
    try serveUntil(&.{d}, d, isSent);
    try serveUntil(&.{d}, Backed{ .s = s, .d = d }, isBackedUp);
}

fn readsBefore(d: *Device) bool {
    const r = d.model.roomById(vault_id) orelse return false;
    for (r.items.items) |item| {
        if (std.mem.eql(u8, item.body() orelse "", "before the new device")) return true;
    }
    return false;
}

/// Whether the vault shows two messages that this device cannot read
/// because they came before it signed in.
fn isVaultUnread(d: *Device) bool {
    const r = d.model.roomById(vault_id) orelse return false;
    var count: usize = 0;
    for (r.items.items) |item| switch (item.content) {
        .unreadable => |why| if (why == .before_device) {
            count += 1;
        },
        else => {},
    };
    return count >= 2;
}

test "the first sign-in asks the password again, sets the account up, and shows the recovery key once" {
    const s = try Server.start();
    defer s.stop();
    {
        const world = s.hs.lock();
        defer s.hs.unlock();
        world.trust.is_password_required = true;
    }
    var d: Device = undefined;
    try d.open();
    defer d.close();

    try signIn(&d, s, isPasswordAsked);
    try testing.expectEqual(null, d.model.trust.failure);
    try d.model.trust.setUpWithPassword("not hers");
    try testing.expectEqualStrings("not hers", d.model.trust.secret.?);
    try serveUntil(&.{&d}, &d, isPasswordAsked);
    try testing.expectEqual(Trust.Failure.refused, d.model.trust.failure.?);
    try testing.expectEqual(null, d.model.trust.secret);

    try d.model.trust.setUpWithPassword("wonderland");
    try serveUntil(&.{&d}, &d, isKeyShown);
    try testing.expectEqual(null, d.model.trust.secret);
    const security = d.model.trust.security.?;
    try testing.expect(security.has_identity and security.is_verified and security.holds_keys);
    try testing.expect(security.has_backup and security.is_backing_up and security.has_storage);
    try testing.expectEqual(1, d.model.trust.devices.len);
    try testing.expectEqual(Trust.DeviceTrust.verified, d.model.trust.devices[0].trust);
    // The key reads as matrix-sdk prints one: base58 in groups of four.
    const text = d.model.trust.recovery_key.?.text();
    try testing.expectEqual(' ', text[4]);
    d.model.trust.finishRecoveryKey();
    try testing.expectEqual(null, d.model.trust.recovery_key);
    try testing.expectEqual(Trust.Step.none, d.model.trust.step);
}

test "a new device reads the messages from before once the recovery key opens the backup" {
    const s = try Server.start();
    defer s.stop();
    var first: Device = undefined;
    try first.open();
    defer first.close();
    const key = try setUpFirst(&first, s);
    defer {
        std.crypto.secureZero(u8, key);
        testing.allocator.free(key);
    }
    try sendBackedUp(&first, s);

    var second: Device = undefined;
    try second.open();
    defer second.close();
    try signIn(&second, s, isUnverifiedAsked);
    try serveUntil(&.{&second}, &second, isVaultUnread);
    try testing.expect(!second.model.trust.security.?.is_verified);

    // A wrong key is refused, and the page stays.
    second.model.trust.show(.recovery);
    try second.model.trust.recover("EsTc LW2K 5yGu QhvJ", .recovery_key);
    try serveUntil(&.{&second}, &second, struct {
        fn f(d: *Device) bool {
            return d.model.trust.failure != null and !d.model.trust.is_pending;
        }
    }.f);
    try testing.expectEqual(Trust.Failure.wrong_key, second.model.trust.failure.?);
    try testing.expectEqual(Trust.Step.recovery, second.model.trust.step);

    try second.model.trust.recover(key, .recovery_key);
    try serveUntil(&.{&second}, &second, readsBefore);
    // A key from the backup names no device that sent the message, so this
    // device cannot confirm its sender, the account's own as any other.
    const vault = second.model.roomById(vault_id).?;
    for (vault.items.items) |item| {
        if (std.mem.eql(u8, item.body() orelse "", "before the new device")) try testing.expectEqual(Trust.SenderTrust.unknown_device, item.sender_trust.?);
    }
    try serveUntil(&.{&second}, &second, struct {
        fn f(d: *Device) bool {
            return d.model.trust.step == .none and d.model.trust.security.?.is_verified;
        }
    }.f);
    try testing.expect(second.model.trust.security.?.holds_keys);
    try testing.expect(second.model.trust.security.?.has_backup);
    // The device adds its own room keys to the backup it restored from.
    try testing.expect(second.model.trust.security.?.is_backing_up);
    try testing.expectEqual(null, second.model.trust.secret);
}

/// The flow of `d` that is not dismissed, newest first.
fn shownFlow(d: *Device) ?*Trust.Flow {
    return d.model.trust.openFlow() orelse d.model.trust.incoming();
}

const Pair = struct { a: *Device, b: *Device, state: Trust.Flow.State };

fn areBoth(p: Pair) bool {
    const fa = shownFlow(p.a) orelse return false;
    const fb = shownFlow(p.b) orelse return false;
    return fa.state == p.state and fb.state == p.state;
}

fn hasIncoming(d: *Device) bool {
    return d.model.trust.incoming() != null;
}

/// Walks a verification that `asker` asked of `answerer` to the emoji,
/// and checks that both show the same.
fn walkToEmoji(asker: *Device, answerer: *Device) !void {
    try serveUntil(&.{ asker, answerer }, answerer, hasIncoming);
    try answerer.model.trust.accept(answerer.model.trust.incoming().?);
    try serveUntil(&.{ asker, answerer }, Pair{ .a = asker, .b = answerer, .state = .comparing }, areBoth);
    const ea = asker.model.trust.openFlow().?.emoji.?;
    const eb = answerer.model.trust.openFlow().?.emoji.?;
    for (ea, eb) |x, y| try testing.expectEqualStrings(x.symbol, y.symbol);
}

fn isVerifiedWithBackup(d: *Device) bool {
    const security = d.model.trust.security orelse return false;
    return security.is_verified and security.has_backup and readsBefore(d);
}

test "two devices of alice verify each other by emoji, and the new one reads the messages from before" {
    const s = try Server.start();
    defer s.stop();
    var first: Device = undefined;
    try first.open();
    defer first.close();
    const key = try setUpFirst(&first, s);
    testing.allocator.free(key);
    try sendBackedUp(&first, s);

    var second: Device = undefined;
    try second.open();
    defer second.close();
    try signIn(&second, s, isUnverifiedAsked);
    // The new device's list marks it as its status does, not verified,
    // since matrix-sdk judges this device by its signatures.
    try testing.expect(second.model.trust.devices[0].is_this);
    try testing.expectEqual(Trust.DeviceTrust.unverified, second.model.trust.devices[0].trust);
    try second.model.trust.verifyThisDevice();
    try serveUntil(&.{ &first, &second }, &second, struct {
        fn f(d: *Device) bool {
            return d.model.trust.openFlow() != null;
        }
    }.f);
    try testing.expectEqual(Trust.Step.none, second.model.trust.step);
    try testing.expect(second.model.trust.openFlow().?.isOwn(alice));

    try walkToEmoji(&second, &first);
    try first.model.trust.confirm(first.model.trust.openFlow().?);
    try second.model.trust.confirm(second.model.trust.openFlow().?);
    try serveUntil(&.{ &first, &second }, Pair{ .a = &first, .b = &second, .state = .done }, areBoth);

    // The new device takes the keys from the first, and the backup.
    try serveUntil(&.{ &first, &second }, &second, isVerifiedWithBackup);
    try testing.expect(second.model.trust.security.?.holds_keys);
    try testing.expectEqual(Trust.DeviceTrust.verified, second.model.trust.devices[0].trust);
    // Both show the other verified.
    try serveUntil(&.{ &first, &second }, &first, struct {
        fn f(d: *Device) bool {
            for (d.model.trust.devices) |device| {
                if (!device.is_this and device.trust == .verified) return true;
            }
            return false;
        }
    }.f);
    try first.model.trust.dismiss(first.model.trust.openFlow().?);
    try testing.expectEqual(null, first.model.trust.openFlow());
}

test "emoji that differ, and a cancel, end the verification on both sides" {
    const s = try Server.start();
    defer s.stop();
    var first: Device = undefined;
    try first.open();
    defer first.close();
    const key = try setUpFirst(&first, s);
    testing.allocator.free(key);
    var second: Device = undefined;
    try second.open();
    defer second.close();
    try signIn(&second, s, isUnverifiedAsked);

    try second.model.trust.verifyThisDevice();
    try walkToEmoji(&second, &first);
    try first.model.trust.mismatch(first.model.trust.openFlow().?);
    try serveUntil(&.{ &first, &second }, Pair{ .a = &first, .b = &second, .state = .cancelled }, areBoth);
    try testing.expect(first.model.trust.openFlow().?.is_cancelled_by_us);
    try testing.expect(!second.model.trust.openFlow().?.is_cancelled_by_us);
    try testing.expect(std.mem.find(u8, second.model.trust.openFlow().?.cancel_reason.?, "emoji") != null);
    try first.model.trust.dismiss(first.model.trust.openFlow().?);
    try second.model.trust.dismiss(second.model.trust.openFlow().?);
    try testing.expect(!second.model.trust.security.?.is_verified);

    // Asked again, and cancelled by the side that asked while it waits.
    try second.model.trust.verifyThisDevice();
    try serveUntil(&.{ &first, &second }, &first, hasIncoming);
    try second.model.trust.cancel(second.model.trust.openFlow().?);
    try serveUntil(&.{ &first, &second }, &first, struct {
        fn f(d: *Device) bool {
            for (d.model.trust.flows.items) |f_| {
                if (!f_.is_dismissed and f_.state == .cancelled) return true;
            }
            return false;
        }
    }.f);
    try testing.expectEqual(null, first.model.trust.incoming());
}

const bob = "@bob:fake.local";
const chat_id = "!chat:fake.local";

fn isBobVerified(d: *Device) bool {
    return d.model.trust.userTrust(bob) == .verified;
}

test "alice verifies bob in their chat, and his mark changes" {
    const s = try Server.start();
    defer s.stop();
    var a: Device = undefined;
    try a.open();
    defer a.close();
    const key = try setUpFirst(&a, s);
    testing.allocator.free(key);
    var b: Device = undefined;
    try b.open();
    defer b.close();
    try b.model.requestSignIn(s.url(), "bob", "builder");
    try serveUntil(&.{&b}, &b, isKeyShown);
    b.model.trust.finishRecoveryKey();

    try testing.expect(a.model.trust.userTrust(bob) != .verified);
    try a.model.trust.verifyUser(bob, a.model.roomById(chat_id).?.id);
    try serveUntil(&.{ &a, &b }, &a, struct {
        fn f(d: *Device) bool {
            return d.model.trust.openFlow() != null;
        }
    }.f);
    try testing.expectEqualStrings(chat_id, a.model.trust.openFlow().?.room_id.?);
    try walkToEmoji(&a, &b);
    try a.model.trust.confirm(a.model.trust.openFlow().?);
    try b.model.trust.confirm(b.model.trust.openFlow().?);
    try serveUntil(&.{ &a, &b }, Pair{ .a = &a, .b = &b, .state = .done }, areBoth);
    try serveUntil(&.{ &a, &b }, &a, isBobVerified);
    try serveUntil(&.{ &a, &b }, &b, struct {
        fn f(d: *Device) bool {
            return d.model.trust.userTrust(alice) == .verified;
        }
    }.f);
}

fn isSignedOut(d: *Device) bool {
    return d.model.session == null;
}

fn isSignOutAsked(d: *Device) bool {
    return isStep(d, .sign_out);
}

/// Whether `d` lists `count` devices of its account.
fn listsDevices(comptime count: usize) fn (*Device) bool {
    return struct {
        fn f(d: *Device) bool {
            return d.model.trust.devices.len == count;
        }
    }.f;
}

fn isSignedOutOrAsked(d: *Device) bool {
    return isSignedOut(d) or isSignOutAsked(d);
}

test "a device of the account that signs in or out changes the others' list, which a sync names" {
    const s = try Server.start();
    defer s.stop();
    var first: Device = undefined;
    try first.open();
    defer first.close();
    const key = try setUpFirst(&first, s);
    testing.allocator.free(key);
    try testing.expectEqual(1, first.model.trust.devices.len);

    var second: Device = undefined;
    try second.open();
    defer second.close();
    try signIn(&second, s, isUnverifiedAsked);
    // The first device's sync names the account's trust changed, and its
    // list takes the new device, which it has not verified.
    try serveUntil(&.{ &first, &second }, &first, listsDevices(2));
    try testing.expectEqual(Trust.DeviceTrust.unverified, first.model.trust.devices[1].trust);

    second.model.trust.show(.none);
    try second.model.trust.signOut();
    try serveUntil(&.{&second}, &second, isSignedOutOrAsked);
    if (!isSignedOut(&second)) {
        try second.model.trust.signOutAnyway();
        try serveUntil(&.{&second}, &second, isSignedOut);
    }
    try serveUntil(&.{&first}, &first, listsDevices(1));
}

test "a sign-out goes at once when the backup holds every key, and warns when it lacks some" {
    const s = try Server.start();
    defer s.stop();
    var first: Device = undefined;
    try first.open();
    defer first.close();
    const key = try setUpFirst(&first, s);
    testing.allocator.free(key);
    try sendBackedUp(&first, s);

    // A new device that no one verified holds the key of its own message,
    // which no backup has.
    var second: Device = undefined;
    try second.open();
    defer second.close();
    try signIn(&second, s, isUnverifiedAsked);
    second.model.trust.show(.none);
    try second.model.sendText(second.model.roomById(vault_id).?, "from the new device", .{});
    try serveUntil(&.{&second}, &second, struct {
        fn f(d: *Device) bool {
            const newest = d.model.roomById(vault_id).?.latest() orelse return false;
            return newest.send_state == .remote and std.mem.eql(u8, newest.body() orelse "", "from the new device");
        }
    }.f);
    try second.model.trust.signOut();
    try serveUntil(&.{&second}, &second, isSignOutAsked);
    try testing.expect(second.model.trust.unbacked_keys >= 1);
    try testing.expect(second.model.session != null);
    try second.model.trust.signOutAnyway();
    try serveUntil(&.{&second}, &second, isSignedOut);

    // The first device backs every key up, and signs out with no question.
    try first.model.trust.signOut();
    try serveUntil(&.{&first}, &first, isSignedOut);
    try testing.expectEqual(Trust.Step.none, first.model.trust.step);
}

test "a message that decrypts marks the reply that quotes it, and no other" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    model.finishSignIn(.{ .homeserver = "https://example.org", .user_id = "@me:example.org", .device_id = "D", .display_name = "Me" });
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    const says: Model.Room.Content = .{ .text = .{ .body = "Yes." } };
    _ = try r.append(model.arena(), .{ .serial = 0, .event_id = "$sealed", .sender = "@ada:example.org", .ts = 1, .content = .{ .unreadable = .missing_key } });
    _ = try r.append(model.arena(), .{ .serial = 0, .event_id = "$other", .sender = "@ada:example.org", .ts = 2, .content = says });
    _ = try r.append(model.arena(), .{ .serial = 0, .event_id = "$reply", .sender = "@ada:example.org", .ts = 3, .content = says, .reply_to = "$sealed" });
    const items = r.items.items;
    const other = items[1].revision;
    const reply = items[2].revision;
    try applyDecrypted(&model, r.id, &.{.{
        .event_id = "$sealed",
        .sender_trust = null,
        .happening = .{ .message = .{ .serial = 0, .event_id = "$sealed", .sender = "@ada:example.org", .ts = 1, .content = .{ .text = .{ .body = "Tea?" } } } },
    }});
    try testing.expectEqualStrings("Tea?", items[0].body().?);
    try testing.expectEqual(other, items[1].revision);
    try testing.expect(items[2].revision != reply);
}
