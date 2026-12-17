//! What the app knows of trust, which the views read: where the account's
//! security stands, the step of setting it up or of recovering it that a
//! page shows, the recovery key while it shows its once, the verifications
//! by emoji that run, and how far each user the app met is trusted.
//!
//! It is a part of the model, `Model.trust`, and follows the model's rules:
//! a view changes it only through the calls under "What the views ask",
//! each of which queues a `Request` in the model's queue, and a source
//! writes what the server answered through the calls under "What the
//! source writes". Each change moves `revision` and the model's, so that
//! the views that read trust run again. Every string it keeps lives in the
//! model's arena, apart from the secrets, which live in `gpa` so that they
//! are zeroed and freed as soon as they are done with.
//!
//! The shapes follow matrix-sdk's `crypto/Trust.zig` and
//! `crypto/Verification.zig`, so that the homeserver source fills them
//! from the client, and the methods find the model around them with
//! `@fieldParentPtr`, as std's `Io/Threaded.zig` finds a task around its
//! runnable.

const Trust = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Model = @import("Model.zig");

/// Where the account's security stands, as the source last read it, or
/// null until it read it.
security: ?Security = null,
/// The step that the trust page shows, or `.none` for no page.
step: Step = .none,
/// Whether the source works on the step's request.
is_pending: bool = false,
/// Why the step's last request failed.
failure: ?Failure = null,
/// The recovery key, from the moment the source made it until the user
/// says it is saved. It lives in `gpa` and is zeroed when it goes.
recovery_key: ?*RecoveryKey = null,
/// The password or the recovery key that the request waiting for the
/// source names, which is zeroed and freed when the source answers.
secret: ?[]u8 = null,
/// The verifications by emoji, oldest first, as the source last saw them.
flows: std.ArrayList(Flow) = .empty,
/// How far each user is trusted, by user id, for the users the source
/// has told of.
users: std.hash_map.String(UserTrust) = .empty,
/// The account's devices, as its own identity trusts them.
devices: []const Device = &.{},
/// How many room keys this device holds that the key backup lacks, as the
/// source counted them when the user asked to sign out, which the sign-out
/// step names.
unbacked_keys: usize = 0,
/// Moves with every change of trust.
revision: u64 = 0,

/// What `Security` says of the account and this device.
pub const Security = struct {
    /// The account has cross-signing keys on the server.
    has_identity: bool = false,
    /// This device is verified: the account's self-signing key signed it,
    /// and this device trusts the account's identity.
    is_verified: bool = false,
    /// This device holds the private cross-signing keys, and so can
    /// verify others and keep them in a new secret storage.
    holds_keys: bool = false,
    /// The account keeps its room keys in a key backup, and this device
    /// holds the backup's key, so it reads what the backup keeps.
    has_backup: bool = false,
    /// This device adds the room keys it makes to the backup. A device
    /// that only restored one does not (`.audit/probes/client-trust/
    /// sdk-gaps.md`, entry 3).
    is_backing_up: bool = false,
    /// The account keeps its secrets in secret storage, behind a recovery
    /// key.
    has_storage: bool = false,
};

/// A step that the trust page shows.
pub const Step = enum {
    none,
    /// The source makes the cross-signing keys, the backup and secret
    /// storage, at the account's first sign-in.
    setting_up,
    /// The server asks for the password again before it takes new
    /// cross-signing keys.
    password,
    /// The recovery key shows, the one time it does.
    recovery_key,
    /// A new device of an account that has an identity: the user verifies
    /// it from another device, or with the recovery key.
    unverified,
    /// The user types the recovery key or the passphrase.
    recovery,
    /// The user asked to sign out, and this device holds room keys that
    /// the key backup lacks, which a sign-out deletes for good.
    sign_out,
};

/// Why a step's request failed.
pub const Failure = enum {
    /// The password was not the account's.
    refused,
    /// The recovery key or passphrase does not open secret storage.
    wrong_key,
    /// The account keeps no secret storage, or none that this client
    /// reads.
    no_storage,
    /// The key backup is not one that the account's keys vouch for.
    untrusted_backup,
    /// The homeserver failed or did not answer.
    unavailable,

    pub fn message(failure: Failure) []const u8 {
        return switch (failure) {
            .refused => "That is not the account's password.",
            .wrong_key => "This key does not open your secret storage. Check it and try again.",
            .no_storage => "Your account keeps no recovery key yet. Verify this device from another one.",
            .untrusted_backup => "The key backup on the server is not one your keys vouch for, so it stays closed.",
            .unavailable => "The homeserver cannot do this now. Try again later.",
        };
    }
};

/// What `secret` holds, for a request that names one.
pub const SecretKind = enum { password, recovery_key, passphrase };

/// The recovery key as matrix-sdk prints it: base58 in groups of four.
pub const RecoveryKey = struct {
    buffer: [64]u8 = undefined,
    len: usize = 0,

    pub fn text(key: *const RecoveryKey) []const u8 {
        return key.buffer[0..key.len];
    }

    /// Zeroes the key and frees it.
    pub fn destroy(key: *RecoveryKey, gpa: Allocator) void {
        std.crypto.secureZero(u8, &key.buffer);
        gpa.destroy(key);
    }
};

/// How far a user is trusted, as matrix-sdk's `Trust.UserTrust` says.
pub const UserTrust = enum {
    /// The user has no cross-signing identity that the client knows.
    unknown,
    unverified,
    verified,
    /// The user's identity changed since the client first saw it.
    changed,
};

/// How far a device is trusted, as matrix-sdk's `Trust.DeviceTrust` says.
pub const DeviceTrust = enum {
    /// No one verified it: neither its owner nor this account.
    unverified,
    /// Its owner signed it, and this account has not verified the owner.
    cross_signed,
    verified,
    /// It is not among its owner's devices that the client knows: one that
    /// signed out since, or one the client never saw.
    unknown,
};

/// How far the sender of a decrypted message is known: the trust of the
/// device that sent it, or that this device cannot tell which device that
/// was.
pub const SenderTrust = enum {
    /// Its key came from the key backup or was forwarded by another
    /// device, and so names no device that sent it: matrix-sdk gives no
    /// `sender_device` for such a session (its `crypto/Machine.zig`,
    /// `senderDevice`).
    unknown_device,
    unverified,
    cross_signed,
    verified,
    /// It names a device that is not among its sender's devices that the
    /// client knows: one that signed out since, or one it never saw.
    unknown,
};

/// One of the account's devices.
pub const Device = struct {
    id: []const u8,
    trust: DeviceTrust,
    is_this: bool = false,
};

/// One verification by emoji, as the source last saw it.
pub const Flow = struct {
    /// The transaction id, or the id of the request event in a room.
    id: []const u8,
    other_user: []const u8,
    other_device: ?[]const u8 = null,
    /// The room it runs in, for a verification of another user.
    room_id: ?[]const u8 = null,
    /// Whether this device asked.
    is_ours: bool,
    state: State,
    /// The seven emoji, once both keys are known. The strings are static.
    emoji: ?[7]Emoji = null,
    decimals: ?[3]u16 = null,
    /// Why it ended early, and whether this side ended it.
    cancel_reason: ?[]const u8 = null,
    is_cancelled_by_us: bool = false,
    /// What the user did with it, which the source does not know: the
    /// page shows it while it is open, and a dismissed one waits for the
    /// source to forget it.
    is_open: bool = false,
    is_dismissed: bool = false,
    /// Whether a step the user asked for waits for the source.
    is_pending: bool = false,

    pub const State = enum {
        /// A request went or came, and waits for its ready.
        requested,
        /// Both sides are ready, and the emoji are about to come.
        ready,
        /// The keys go back and forth.
        exchanging,
        /// The emoji show, and wait for the user.
        comparing,
        /// The user said they match, and the other side has not.
        confirmed,
        done,
        cancelled,

        pub fn isFinished(state: State) bool {
            return state == .done or state == .cancelled;
        }
    };

    /// Whether the other side is another device of the account.
    pub fn isOwn(flow: *const Flow, user_id: []const u8) bool {
        return std.mem.eql(u8, flow.other_user, user_id);
    }

    /// Whether it came from the other side and waits for the user's
    /// answer.
    pub fn isIncoming(flow: *const Flow) bool {
        return !flow.is_ours and flow.state == .requested and !flow.is_dismissed;
    }
};

pub const Emoji = struct { symbol: []const u8, description: []const u8 };

/// What a view asked of the source about trust.
pub const Request = union(enum) {
    /// Makes the cross-signing keys, turns key backup on, and keeps both in
    /// a new secret storage, whose recovery key comes back. `password` is
    /// the account's, for a server that asks who the user is; it is
    /// `Trust.secret`, which the model zeroes once the source answers, so
    /// the source reads it before then and keeps no copy.
    set_up: struct { password: ?[]const u8 },
    /// Makes a new secret storage, whose recovery key comes back.
    new_recovery_key,
    /// Opens secret storage with `secret`, a recovery key or a passphrase
    /// as `kind` says, and restores the key backup. `secret` is
    /// `Trust.secret`, as the password of `set_up` is.
    recover: struct { kind: SecretKind, secret: []const u8 },
    /// Asks the account's other devices to verify this one.
    verify_this_device,
    /// Asks `user_id` to verify, in the room `room_id`.
    verify_user: struct { user_id: []const u8, room_id: []const u8 },
    /// Sends the key backup what it lacks, and counts the room keys it
    /// still lacks, before a sign-out.
    check_sign_out,
    /// Steps of the flow `id`.
    accept: []const u8,
    confirm: []const u8,
    mismatch: []const u8,
    cancel: []const u8,
    dismiss: []const u8,
};

/// The model around `trust`.
fn modelOf(trust: *Trust) *Model {
    return @fieldParentPtr("trust", trust);
}

pub fn deinit(trust: *Trust, gpa: Allocator) void {
    trust.forgetSecret(gpa);
    trust.forgetRecoveryKey(gpa);
    trust.flows.deinit(gpa);
    trust.users.deinit(gpa);
    trust.* = undefined;
}

/// Forgets all of trust, as a sign-out does.
pub fn reset(trust: *Trust, gpa: Allocator) void {
    trust.forgetSecret(gpa);
    trust.forgetRecoveryKey(gpa);
    trust.flows.clearRetainingCapacity();
    trust.users.clearRetainingCapacity();
    trust.security = null;
    trust.step = .none;
    trust.is_pending = false;
    trust.failure = null;
    trust.devices = &.{};
    trust.unbacked_keys = 0;
    trust.touch();
}

/// Marks trust changed, and the model with it.
pub fn touch(trust: *Trust) void {
    trust.revision +%= 1;
    modelOf(trust).touch();
}

/// How far `user_id` is trusted, as far as the app knows.
pub fn userTrust(trust: *const Trust, user_id: []const u8) UserTrust {
    return trust.users.get(user_id) orelse .unknown;
}

/// The flow with `id`, or null.
pub fn findFlow(trust: *Trust, id: []const u8) ?*Flow {
    for (trust.flows.items) |*f| {
        if (std.mem.eql(u8, f.id, id)) return f;
    }
    return null;
}

/// The flow the trust page shows: the newest that the user opened and has
/// not dismissed.
pub fn openFlow(trust: *Trust) ?*Flow {
    var i = trust.flows.items.len;
    while (i > 0) {
        i -= 1;
        const f = &trust.flows.items[i];
        if (f.is_open and !f.is_dismissed) return f;
    }
    return null;
}

/// The newest request from another side that waits for the user.
pub fn incoming(trust: *Trust) ?*Flow {
    var i = trust.flows.items.len;
    while (i > 0) {
        i -= 1;
        const f = &trust.flows.items[i];
        if (f.isIncoming() and !f.is_open) return f;
    }
    return null;
}

/// Whether the trust page has something to show over the window.
pub fn hasPage(trust: *Trust) bool {
    return trust.step != .none or trust.openFlow() != null;
}

// What the views ask.

/// Sets the account up again with the password the server asked for. An
/// empty password asks nothing.
pub fn setUpWithPassword(trust: *Trust, password: []const u8) Allocator.Error!void {
    if (trust.is_pending or password.len == 0) return;
    const kept = try trust.keepSecret(password);
    try trust.queueWithSecret(.{ .set_up = .{ .password = kept } });
}

/// Opens secret storage with what the user typed, a recovery key or a
/// passphrase, and restores the key backup. Spaces around it go, and an
/// empty one asks nothing.
pub fn recover(trust: *Trust, typed: []const u8, kind: SecretKind) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, typed, " \n");
    if (trust.is_pending or trimmed.len == 0) return;
    const kept = try trust.keepSecret(trimmed);
    try trust.queueWithSecret(.{ .recover = .{ .kind = kind, .secret = kept } });
}

/// Makes a new recovery key, which the page shows once.
pub fn makeRecoveryKey(trust: *Trust) Allocator.Error!void {
    if (trust.is_pending) return;
    try trust.queue(.new_recovery_key);
    trust.is_pending = true;
    trust.failure = null;
    trust.touch();
}

/// Says that the user saved the recovery key: it is zeroed, and the page
/// goes.
pub fn finishRecoveryKey(trust: *Trust) void {
    trust.forgetRecoveryKey(modelOf(trust).gpa);
    if (trust.step == .recovery_key) trust.step = .none;
    trust.touch();
}

/// Shows `step`, from a button of the trust page or the security page.
pub fn show(trust: *Trust, step: Step) void {
    trust.step = step;
    trust.failure = null;
    trust.touch();
}

/// Signs out once the source said that the key backup holds every room key
/// of this device, or shows the step that warns of the keys a sign-out
/// would lose. A device that encrypts nothing, which no source told of its
/// security, loses nothing and signs out at once.
pub fn signOut(trust: *Trust) Allocator.Error!void {
    if (trust.security == null) return modelOf(trust).signOut();
    if (trust.is_pending) return;
    try trust.queue(.check_sign_out);
    trust.is_pending = true;
    trust.failure = null;
    trust.touch();
}

/// Signs out though the backup lacks keys, from the sign-out step.
pub fn signOutAnyway(trust: *Trust) Allocator.Error!void {
    trust.step = .none;
    trust.touch();
    try modelOf(trust).signOut();
}

/// Asks the account's other devices to verify this one, and opens the
/// flow's page once the source made it.
pub fn verifyThisDevice(trust: *Trust) Allocator.Error!void {
    if (trust.is_pending) return;
    try trust.queue(.verify_this_device);
    trust.is_pending = true;
    trust.failure = null;
    trust.touch();
}

/// Asks `user_id` to verify, in `room_id`, and opens the flow's page once
/// the source made it.
pub fn verifyUser(trust: *Trust, user_id: []const u8, room_id: []const u8) Allocator.Error!void {
    const model = modelOf(trust);
    try trust.queue(.{ .verify_user = .{ .user_id = try model.keep(user_id), .room_id = room_id } });
    trust.is_pending = true;
    trust.touch();
}

/// Accepts the request `f`, and opens its page.
pub fn accept(trust: *Trust, f: *Flow) Allocator.Error!void {
    f.is_open = true;
    try trust.askFlow(f, .accept);
}

/// Says that the emoji match.
pub fn confirm(trust: *Trust, f: *Flow) Allocator.Error!void {
    try trust.askFlow(f, .confirm);
}

/// Says that the emoji differ: the flow ends with `m.mismatched_sas`.
pub fn mismatch(trust: *Trust, f: *Flow) Allocator.Error!void {
    try trust.askFlow(f, .mismatch);
}

/// Ends the flow with `m.user`.
pub fn cancel(trust: *Trust, f: *Flow) Allocator.Error!void {
    try trust.askFlow(f, .cancel);
}

/// Closes the flow's page and lets the source forget it. A flow that
/// still runs is cancelled first.
pub fn dismiss(trust: *Trust, f: *Flow) Allocator.Error!void {
    if (!f.state.isFinished()) try trust.queue(.{ .cancel = f.id });
    f.is_dismissed = true;
    f.is_open = false;
    try trust.queue(.{ .dismiss = f.id });
    trust.touch();
}

fn askFlow(trust: *Trust, f: *Flow, comptime tag: std.meta.Tag(Request)) Allocator.Error!void {
    if (f.is_pending) return;
    try trust.queue(@unionInit(Request, @tagName(tag), f.id));
    f.is_pending = true;
    trust.touch();
}

fn queue(trust: *Trust, request: Request) Allocator.Error!void {
    const model = modelOf(trust);
    try model.requests.append(model.gpa, .{ .trust = request });
}

/// Keeps a copy of `secret` in `gpa` as the secret of the next request,
/// which the model zeroes once the source answers.
fn keepSecret(trust: *Trust, secret: []const u8) Allocator.Error![]const u8 {
    const gpa = modelOf(trust).gpa;
    trust.forgetSecret(gpa);
    const kept = try gpa.dupe(u8, secret);
    trust.secret = kept;
    return kept;
}

/// Queues `request`, which names the secret `keepSecret` kept, and zeroes
/// that secret if it cannot.
fn queueWithSecret(trust: *Trust, request: Request) Allocator.Error!void {
    trust.queue(request) catch |err| {
        trust.forgetSecret(modelOf(trust).gpa);
        return err;
    };
    trust.is_pending = true;
    trust.failure = null;
    trust.touch();
}

/// Zeroes the secret of the request and frees it, which the source must
/// no longer read.
fn forgetSecret(trust: *Trust, gpa: Allocator) void {
    const secret = trust.secret orelse return;
    std.crypto.secureZero(u8, secret);
    gpa.free(secret);
    trust.secret = null;
}

fn forgetRecoveryKey(trust: *Trust, gpa: Allocator) void {
    const key = trust.recovery_key orelse return;
    key.destroy(gpa);
    trust.recovery_key = null;
}

// What the source writes.

/// Says where the account's security stands, and the devices it has.
/// `devices` must outlive the model.
pub fn setSecurity(trust: *Trust, security: Security, devices: []const Device) void {
    trust.security = security;
    trust.devices = devices;
    trust.touch();
}

/// Shows `step`, as the source decided, and zeroes the secret of the
/// request it answers.
pub fn setStep(trust: *Trust, step: Step, failure: ?Failure) void {
    trust.forgetSecret(modelOf(trust).gpa);
    trust.step = step;
    trust.failure = failure;
    trust.is_pending = false;
    trust.touch();
}

/// Says that the request of the step was answered, and failed with
/// `failure` or not, leaving the step as it is.
pub fn finishRequest(trust: *Trust, failure: ?Failure) void {
    trust.forgetSecret(modelOf(trust).gpa);
    trust.failure = failure;
    trust.is_pending = false;
    trust.touch();
}

/// Shows `key`, which the model owns from now on and zeroes when the user
/// saved it.
pub fn showRecoveryKey(trust: *Trust, key: *RecoveryKey) void {
    const gpa = modelOf(trust).gpa;
    trust.forgetSecret(gpa);
    trust.forgetRecoveryKey(gpa);
    trust.recovery_key = key;
    trust.step = .recovery_key;
    trust.failure = null;
    trust.is_pending = false;
    trust.touch();
}

/// Takes the count of the room keys that the backup lacks, which the
/// source made after the user asked to sign out: with none, the sign-out
/// goes on, and with some, the step warns of them.
pub fn finishSignOutCheck(trust: *Trust, unbacked_keys: usize) Allocator.Error!void {
    trust.is_pending = false;
    trust.unbacked_keys = unbacked_keys;
    if (unbacked_keys == 0) {
        trust.touch();
        return modelOf(trust).signOut();
    }
    trust.step = .sign_out;
    trust.failure = null;
    trust.touch();
}

/// Says how far `user_id` is trusted.
pub fn setUserTrust(trust: *Trust, user_id: []const u8, user_trust: UserTrust) Allocator.Error!void {
    const model = modelOf(trust);
    const entry = try trust.users.getOrPut(model.gpa, user_id);
    if (entry.found_existing and entry.value_ptr.* == user_trust) return;
    if (!entry.found_existing) entry.key_ptr.* = try model.keep(user_id);
    entry.value_ptr.* = user_trust;
    trust.touch();
}

/// Takes the flows the source knows, oldest first, in place of those the
/// model held. A flow keeps what the user did with it, and one the user
/// asked for opens. A dismissed flow stays until the source forgot it.
/// The strings of `fresh` are the caller's, and are copied.
pub fn setFlows(trust: *Trust, fresh: []const Flow, user_opened: ?[]const u8) Allocator.Error!void {
    const model = modelOf(trust);
    var kept: std.ArrayList(Flow) = .empty;
    errdefer kept.deinit(model.gpa);
    try kept.ensureTotalCapacity(model.gpa, fresh.len);
    for (fresh) |new| {
        var f = new;
        if (trust.findFlow(new.id)) |old| {
            f.id = old.id;
            f.other_user = old.other_user;
            f.other_device = if (new.other_device) |d| if (old.other_device) |had| if (std.mem.eql(u8, had, d)) had else try model.keep(d) else try model.keep(d) else null;
            f.room_id = old.room_id;
            f.is_open = old.is_open;
            f.is_dismissed = old.is_dismissed;
            // A step the user asked for is answered once the state moves.
            f.is_pending = old.is_pending and old.state == new.state;
        } else {
            f.id = try model.keep(new.id);
            f.other_user = try model.keep(new.other_user);
            f.other_device = if (new.other_device) |d| try model.keep(d) else null;
            f.room_id = if (new.room_id) |r| try model.keep(r) else null;
            f.is_open = false;
            f.is_dismissed = false;
            f.is_pending = false;
        }
        if (user_opened) |id| if (std.mem.eql(u8, id, new.id)) {
            f.is_open = true;
        };
        kept.appendAssumeCapacity(f);
    }
    trust.flows.deinit(model.gpa);
    trust.flows = kept;
    if (user_opened != null) {
        trust.is_pending = false;
        // A verification of this device from another takes the place of
        // the step that offered it.
        if (trust.step == .unverified) trust.step = .none;
    }
    trust.touch();
}

const testing = std.testing;

fn signedIn(model: *Model) void {
    model.finishSignIn(.{ .homeserver = "https://example.org", .user_id = "@me:example.org", .device_id = "D", .display_name = "Me" });
}

test "a recovery key typed is copied for the source and zeroed once it answers" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    signedIn(&model);
    try model.trust.recover("  EsTc LW2K  ", .recovery_key);
    try testing.expectEqualStrings("EsTc LW2K", model.trust.secret.?);
    // A second request waits for the answer to the first.
    try model.trust.recover("other", .recovery_key);
    try testing.expectEqual(1, model.requests.items.len);
    try testing.expectEqual(SecretKind.recovery_key, model.requests.items[0].trust.recover.kind);
    try testing.expectEqualStrings("EsTc LW2K", model.requests.items[0].trust.recover.secret);
    model.trust.finishRequest(.wrong_key);
    try testing.expectEqual(null, model.trust.secret);
    try testing.expect(!model.trust.is_pending);
    try testing.expectEqual(Failure.wrong_key, model.trust.failure.?);
}

test "the recovery key shows once and is zeroed when the user saved it" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    signedIn(&model);
    const key = try testing.allocator.create(RecoveryKey);
    key.* = .{};
    @memcpy(key.buffer[0..9], "EsTc LW2K");
    key.len = 9;
    model.trust.showRecoveryKey(key);
    try testing.expectEqual(Step.recovery_key, model.trust.step);
    try testing.expectEqualStrings("EsTc LW2K", model.trust.recovery_key.?.text());
    model.trust.finishRecoveryKey();
    try testing.expectEqual(null, model.trust.recovery_key);
    try testing.expectEqual(Step.none, model.trust.step);
}

test "a flow keeps what the user did with it as the source moves it on" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    signedIn(&model);
    var flows = [_]Flow{.{ .id = "txn1", .other_user = "@me:example.org", .other_device = "OTHER", .is_ours = false, .state = .requested }};
    try model.trust.setFlows(&flows, null);
    const f = model.trust.incoming().?;
    try testing.expect(f.isOwn("@me:example.org"));
    try model.trust.accept(f);
    try testing.expectEqualStrings("txn1", model.requests.items[0].trust.accept);
    try testing.expectEqual(f, model.trust.openFlow().?);
    try testing.expectEqual(null, model.trust.incoming());

    flows[0].state = .comparing;
    try model.trust.setFlows(&flows, null);
    const shown = model.trust.openFlow().?;
    try testing.expect(!shown.is_pending);
    try testing.expectEqual(Flow.State.comparing, shown.state);

    // Dismissed, it stays hidden while the source still names it.
    try model.trust.dismiss(shown);
    try model.trust.setFlows(&flows, null);
    try testing.expectEqual(null, model.trust.openFlow());
    try testing.expectEqual(null, model.trust.incoming());
    try model.trust.setFlows(&.{}, null);
    try testing.expectEqual(0, model.trust.flows.items.len);
}

test "a user's trust is kept once and changes" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    try testing.expectEqual(UserTrust.unknown, model.trust.userTrust("@bob:example.org"));
    try model.trust.setUserTrust("@bob:example.org", .unverified);
    const revision = model.trust.revision;
    try model.trust.setUserTrust("@bob:example.org", .unverified);
    try testing.expectEqual(revision, model.trust.revision);
    try model.trust.setUserTrust("@bob:example.org", .verified);
    try testing.expectEqual(UserTrust.verified, model.trust.userTrust("@bob:example.org"));
}

test "a sign-out asks the source first, and warns of keys the backup lacks" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    signedIn(&model);
    // A device that encrypts nothing signs out at once.
    try model.trust.signOut();
    try testing.expectEqual(.sign_out, std.meta.activeTag(model.requests.items[0]));
    model.requests.clearRetainingCapacity();

    model.trust.setSecurity(.{ .has_identity = true, .is_verified = true, .holds_keys = true }, &.{});
    try model.trust.signOut();
    try testing.expectEqual(.check_sign_out, std.meta.activeTag(model.requests.items[0].trust));
    try model.trust.finishSignOutCheck(3);
    try testing.expectEqual(Step.sign_out, model.trust.step);
    try testing.expectEqual(3, model.trust.unbacked_keys);
    try testing.expectEqual(1, model.requests.items.len);
    try model.trust.signOutAnyway();
    try testing.expectEqual(Step.none, model.trust.step);
    try testing.expectEqual(.sign_out, std.meta.activeTag(model.requests.items[1]));

    // With every key in the backup, the sign-out goes on.
    model.requests.clearRetainingCapacity();
    try model.trust.signOut();
    try model.trust.finishSignOutCheck(0);
    try testing.expectEqual(Step.none, model.trust.step);
    try testing.expectEqual(.sign_out, std.meta.activeTag(model.requests.items[1]));
}
