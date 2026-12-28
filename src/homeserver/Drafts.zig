//! Keeps what the user left unsent in each room of an account between runs,
//! in a file for each room beside the account's store. A file is encrypted
//! with a key derived from the account's pickle key, and opens as the draft
//! of its own room alone. `put` hands a change to a task that writes it, so
//! neither the window's thread nor the worker's sync waits for the disk.

const Drafts = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Draft = @import("../Draft.zig");

const log = std.log.scoped(.drafts);

gpa: Allocator,
io: Io,
/// Held while files change, and taken before `mutex`.
writing: Io.Mutex = .init,
/// Guards the fields below, and is never held while the disk works.
mutex: Io.Mutex = .init,
/// The account whose drafts these are, or null while none is open.
account: ?Account = null,
/// The changes that no flush has taken: the encrypted draft of a room, or
/// null for one to delete.
waiting: std.array_hash_map.Auto(Name, ?[]u8) = .empty,
/// The rooms that may have a file once `waiting` is written, so that a
/// message sent before it was ever kept costs no write.
kept: std.array_hash_map.Auto(Name, void) = .empty,
tasks: Io.Group = .init,

const Account = struct {
    dir: Io.Dir,
    keys: Keys,
};

/// The name of a room's file: a keyed hash of the room's id in hex, so that
/// a name on the disk tells no one which room the account is in.
const Name = [2 * HmacSha256.mac_length]u8;

/// What the pickle key gives, each key for one use.
const Keys = struct {
    draft: [Aead.key_length]u8,
    name: [HmacSha256.key_length]u8,

    /// Zero the keys when done.
    fn derive(keys: *Keys, pickle_key: []const u8) void {
        var secret = HkdfSha256.extract("", pickle_key);
        defer std.crypto.secureZero(u8, &secret);
        HkdfSha256.expand(&keys.draft, "AKROMA_DRAFTS", secret);
        HkdfSha256.expand(&keys.name, "AKROMA_DRAFT_NAMES", secret);
    }

    fn nameOf(keys: *const Keys, room_id: []const u8) Name {
        var mac: [HmacSha256.mac_length]u8 = undefined;
        HmacSha256.create(&mac, room_id, &keys.name);
        return std.fmt.bytesToHex(mac, .lower);
    }
};

/// The directory beside the store.
const dir_name = "drafts";
const dir_permissions: Io.File.Permissions = .fromMode(0o700);
const file_permissions: Io.File.Permissions = .fromMode(0o600);

/// A file holds the nonce, the tag and the ciphertext.
const overhead = Aead.nonce_length + Aead.tag_length;

pub fn init(gpa: Allocator, io: Io) Drafts {
    return .{ .gpa = gpa, .io = io };
}

/// Writes what waits.
pub fn deinit(drafts: *Drafts) void {
    // `flush` lets no cancel in, so each task still writes what it took.
    drafts.tasks.cancel(drafts.io);
    drafts.flush();
    drafts.close();
    drafts.waiting.deinit(drafts.gpa);
    drafts.kept.deinit(drafts.gpa);
    drafts.* = undefined;
}

pub const OpenError = Io.Dir.CreateDirPathOpenError || Allocator.Error;

/// Opens the drafts of the account with the store at `store_path` and with
/// `pickle_key`, in place of those of another.
pub fn open(drafts: *Drafts, store_path: []const u8, pickle_key: []const u8) OpenError!void {
    drafts.close();
    const io = drafts.io;
    const path = try Io.Dir.path.join(drafts.gpa, &.{ Io.Dir.path.dirname(store_path) orelse ".", dir_name });
    defer drafts.gpa.free(path);
    // One that iterates, since the system syncs no other.
    const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = dir_permissions, .open_options = .{ .iterate = true } });
    drafts.mutex.lockUncancelable(io);
    defer drafts.mutex.unlock(io);
    drafts.account = .{ .dir = dir, .keys = undefined };
    drafts.account.?.keys.derive(pickle_key);
}

/// Forgets the account with every change that waits, and zeroes its keys.
/// No file changes after this returns.
pub fn close(drafts: *Drafts) void {
    const io = drafts.io;
    drafts.writing.lockUncancelable(io);
    defer drafts.writing.unlock(io);
    drafts.mutex.lockUncancelable(io);
    defer drafts.mutex.unlock(io);
    for (drafts.waiting.values()) |sealed| if (sealed) |bytes| drafts.gpa.free(bytes);
    drafts.waiting.clearRetainingCapacity();
    drafts.kept.clearRetainingCapacity();
    const account = if (drafts.account) |*account| account else return;
    account.dir.close(io);
    std.crypto.secureZero(u8, std.mem.asBytes(&account.keys));
    drafts.account = null;
}

/// Keeps `json`, the JSON of a `Draft`, as the draft of the room with
/// `room_id`, or deletes the draft of that room for null. The change is on
/// the disk once a `flush` after this call returns. With no account open,
/// or one without a key, nothing is kept.
pub fn put(drafts: *Drafts, room_id: []const u8, json: ?[]const u8) Allocator.Error!void {
    const gpa = drafts.gpa;
    const io = drafts.io;
    {
        drafts.mutex.lockUncancelable(io);
        defer drafts.mutex.unlock(io);
        const account = if (drafts.account) |*account| account else return;
        const name = account.keys.nameOf(room_id);
        if (json == null and !drafts.kept.contains(name)) return;
        const sealed = if (json) |bytes| try seal(gpa, io, &account.keys.draft, room_id, bytes) else null;
        errdefer if (sealed) |bytes| gpa.free(bytes);
        try drafts.waiting.ensureUnusedCapacity(gpa, 1);
        if (sealed != null) try drafts.kept.put(gpa, name, {}) else _ = drafts.kept.swapRemove(name);
        if (drafts.waiting.fetchPutAssumeCapacity(name, sealed)) |old| if (old.value) |bytes| gpa.free(bytes);
    }
    drafts.tasks.concurrent(io, flush, .{drafts}) catch |err| {
        log.warn("a draft waits for the next change to be kept: {t}", .{err});
    };
}

/// Writes every change that `put` took before this call, and returns once
/// the disk has them.
pub fn flush(drafts: *Drafts) void {
    const io = drafts.io;
    // A task that is canceled still writes what it took from `waiting`.
    const old_protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old_protection);
    drafts.writing.lockUncancelable(io);
    defer drafts.writing.unlock(io);
    while (drafts.takeWaiting()) |change| {
        defer if (change.value) |bytes| drafts.gpa.free(bytes);
        // `close` takes `writing` too, so the directory stays open.
        writeFile(io, drafts.account.?.dir, &change.key, change.value) catch |err| {
            log.warn("could not {s} a draft: {t}", .{ if (change.value != null) "keep" else "delete", err });
        };
    }
}

fn takeWaiting(drafts: *Drafts) ?@FieldType(Drafts, "waiting").KV {
    drafts.mutex.lockUncancelable(drafts.io);
    defer drafts.mutex.unlock(drafts.io);
    return drafts.waiting.pop();
}

/// Puts `sealed` in the place of the file `name` at once, or deletes the
/// file for null, and has the disk take both the file and its name.
fn writeFile(io: Io, dir: Io.Dir, name: *const Name, sealed: ?[]const u8) !void {
    if (sealed) |bytes| {
        var atomic_file = try dir.createFileAtomic(io, name, .{ .permissions = file_permissions, .replace = true });
        defer atomic_file.deinit(io);
        try atomic_file.file.writeStreamingAll(io, bytes);
        try atomic_file.file.sync(io);
        try atomic_file.replace(io);
    } else dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    const entries: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try entries.sync(io);
}

/// The drafts of the account's rooms `room_ids`, by room id, with every
/// string in `arena`. Deletes each other file: the draft of a room that the
/// account left, one that does not decrypt, and one half written.
pub fn read(drafts: *Drafts, arena: Allocator, room_ids: []const []const u8) !std.hash_map.String(Draft) {
    const io = drafts.io;
    var found: std.hash_map.String(Draft) = .empty;
    drafts.writing.lockUncancelable(io);
    defer drafts.writing.unlock(io);
    const account = if (drafts.account) |*account| account else return found;
    var rooms: std.hash_map.Auto(Name, []const u8) = .empty;
    try rooms.ensureTotalCapacity(arena, @intCast(room_ids.len));
    for (room_ids) |room_id| rooms.putAssumeCapacity(account.keys.nameOf(room_id), room_id);
    var strangers: usize = 0;
    var it = account.dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        if (entry.name.len == @sizeOf(Name)) if (rooms.get(entry.name[0..@sizeOf(Name)].*)) |room_id| {
            // The room's next draft takes its place, or its deletion.
            {
                drafts.mutex.lockUncancelable(io);
                defer drafts.mutex.unlock(io);
                try drafts.kept.put(drafts.gpa, account.keys.nameOf(room_id), {});
            }
            const sealed = account.dir.readFileAlloc(io, entry.name, arena, .unlimited) catch |err| {
                log.warn("cannot read the draft of {s}: {t}", .{ room_id, err });
                continue;
            };
            if (unseal(arena, &account.keys.draft, room_id, sealed)) |draft| {
                try found.put(arena, room_id, draft);
                continue;
            } else |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => log.warn("dropping the draft of {s}, which does not decrypt", .{room_id}),
            }
        } else {
            strangers += 1;
        };
        account.dir.deleteFile(io, entry.name) catch |err| log.warn("cannot delete a draft: {t}", .{err});
    }
    if (strangers != 0) log.warn("dropping {d} drafts, which are of no room of the account or of another key", .{strangers});
    return found;
}

/// Caller owns the returned bytes.
fn seal(gpa: Allocator, io: Io, key: *const [Aead.key_length]u8, room_id: []const u8, json: []const u8) Allocator.Error![]u8 {
    const sealed = try gpa.alloc(u8, overhead + json.len);
    const nonce = sealed[0..Aead.nonce_length];
    io.random(nonce);
    Aead.encrypt(sealed[overhead..], sealed[Aead.nonce_length..][0..Aead.tag_length], json, room_id, nonce.*, key.*);
    return sealed;
}

/// Reads what `seal` made with the same key and for the same room.
fn unseal(arena: Allocator, key: *const [Aead.key_length]u8, room_id: []const u8, sealed: []const u8) !Draft {
    if (sealed.len < overhead) return error.AuthenticationFailed;
    const json = try arena.alloc(u8, sealed.len - overhead);
    try Aead.decrypt(json, sealed[overhead..], sealed[Aead.nonce_length..][0..Aead.tag_length].*, room_id, sealed[0..Aead.nonce_length].*, key.*);
    return Draft.fromJson(arena, json);
}

const testing = std.testing;

/// An account's directory, with its drafts open.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    store_path: []const u8,
    drafts: Drafts,

    const pickle_key: [64]u8 = @splat('7');
    const garden = "!garden:example.org";
    const vault = "!vault:example.org";

    fn init(f: *Fixture) !void {
        f.* = .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator), .store_path = undefined, .drafts = .init(testing.allocator, testing.io) };
        const arena = f.arena_state.allocator();
        f.store_path = try Io.Dir.path.join(arena, &.{ try f.tmp.dir.realPathFileAlloc(testing.io, ".", arena), "store.db" });
        try f.drafts.open(f.store_path, &pickle_key);
    }

    fn deinit(f: *Fixture) void {
        f.drafts.deinit();
        f.arena_state.deinit();
        f.tmp.cleanup();
    }

    /// The text that the next run finds for `room_id`, or null.
    fn reopened(f: *Fixture, key: []const u8, room_id: []const u8) !?[]const u8 {
        f.drafts.flush();
        try f.drafts.open(f.store_path, key);
        const found = try f.drafts.read(f.arena_state.allocator(), &.{ garden, vault });
        return if (found.get(room_id)) |draft| draft.text else null;
    }

    fn pathOf(f: *Fixture, room_id: []const u8) ![]const u8 {
        return Io.Dir.path.join(f.arena_state.allocator(), &.{ dir_name, &f.drafts.account.?.keys.nameOf(room_id) });
    }

    fn hasFile(f: *Fixture, room_id: []const u8) !bool {
        f.tmp.dir.access(testing.io, try f.pathOf(room_id), .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return true;
    }
};

test "each room's draft is there at the next run, the last one put, and no file holds its words" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.drafts.put(Fixture.garden, "{\"text\":\"roses\"}");
    try f.drafts.put(Fixture.vault, "{\"text\":\"the combination\"}");
    try f.drafts.put(Fixture.garden, "{\"text\":\"red roses\"}");
    f.drafts.flush();
    const file = try f.tmp.dir.readFileAlloc(testing.io, try f.pathOf(Fixture.vault), f.arena_state.allocator(), .unlimited);
    try testing.expectEqual(null, std.mem.find(u8, file, "combination"));
    const stat = try f.tmp.dir.statFile(testing.io, try f.pathOf(Fixture.vault), .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    try testing.expectEqualStrings("red roses", (try f.reopened(&Fixture.pickle_key, Fixture.garden)).?);
    try testing.expectEqualStrings("the combination", (try f.reopened(&Fixture.pickle_key, Fixture.vault)).?);
}

test "the same draft kept twice is two ciphertexts" {
    const key: [Aead.key_length]u8 = @splat(1);
    const first = try seal(testing.allocator, testing.io, &key, Fixture.garden, "{}");
    defer testing.allocator.free(first);
    const second = try seal(testing.allocator, testing.io, &key, Fixture.garden, "{}");
    defer testing.allocator.free(second);
    try testing.expect(!std.mem.eql(u8, first, second));
}

test "a deleted draft is gone from the disk once a flush returns, and deleting none writes nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.drafts.put(Fixture.garden, null);
    try testing.expectEqual(0, f.drafts.waiting.count());
    try f.drafts.put(Fixture.garden, "{\"text\":\"roses\"}");
    f.drafts.flush();
    try testing.expect(try f.hasFile(Fixture.garden));
    try f.drafts.put(Fixture.garden, null);
    f.drafts.flush();
    try testing.expect(!try f.hasFile(Fixture.garden));

    // One that the last run kept, too.
    try f.drafts.put(Fixture.vault, "{\"text\":\"gold\"}");
    try testing.expectEqualStrings("gold", (try f.reopened(&Fixture.pickle_key, Fixture.vault)).?);
    try f.drafts.put(Fixture.vault, null);
    f.drafts.flush();
    try testing.expect(!try f.hasFile(Fixture.vault));
}

test "a wrong key, a damaged file and a draft in another room's place are dropped" {
    testing.log_level = .err;
    defer testing.log_level = .warn;
    const io = testing.io;
    const other_key: [64]u8 = @splat('8');
    const Damage = enum { key, byte, end, room, json };
    for (std.enums.values(Damage)) |damage| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.drafts.put(Fixture.garden, if (damage == .json) "{\"text\":7}" else "{\"text\":\"roses\"}");
        f.drafts.flush();
        const arena = f.arena_state.allocator();
        const path = try f.pathOf(Fixture.garden);
        const sealed = try f.tmp.dir.readFileAlloc(io, path, arena, .unlimited);
        switch (damage) {
            .key, .json => {},
            .byte => {
                sealed[sealed.len - 1] ^= 1;
                try f.tmp.dir.writeFile(io, .{ .sub_path = path, .data = sealed });
            },
            .end => try f.tmp.dir.writeFile(io, .{ .sub_path = path, .data = sealed[0 .. overhead - 1] }),
            .room => try f.tmp.dir.rename(path, f.tmp.dir, try f.pathOf(Fixture.vault), io),
        }
        const room_id = if (damage == .room) Fixture.vault else Fixture.garden;
        const key = if (damage == .key) &other_key else &Fixture.pickle_key;
        const damaged = try f.pathOf(room_id);
        try testing.expectEqual(null, try f.reopened(key, room_id));
        try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, damaged, .{}));
    }
}

test "a draft opens with its own key and for its own room alone, and two accounts name one room's file differently" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mine: Keys = undefined;
    mine.derive(&@as([64]u8, @splat('7')));
    var other: Keys = undefined;
    other.derive(&@as([64]u8, @splat('8')));
    const sealed = try seal(arena, testing.io, &mine.draft, Fixture.garden, "{\"text\":\"roses\"}");
    try testing.expectEqualStrings("roses", (try unseal(arena, &mine.draft, Fixture.garden, sealed)).text);
    try testing.expectError(error.AuthenticationFailed, unseal(arena, &other.draft, Fixture.garden, sealed));
    try testing.expectError(error.AuthenticationFailed, unseal(arena, &mine.draft, Fixture.vault, sealed));
    try testing.expect(!std.mem.eql(u8, &mine.nameOf(Fixture.garden), &other.nameOf(Fixture.garden)));
    try testing.expect(!std.mem.eql(u8, &mine.nameOf(Fixture.garden), &mine.nameOf(Fixture.vault)));
}

test "without an account nothing is kept, and a closed one keeps nothing more" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const path = try f.pathOf(Fixture.garden);
    f.drafts.close();
    try f.drafts.put(Fixture.garden, "{\"text\":\"roses\"}");
    f.drafts.flush();
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, path, .{}));
    try testing.expectEqual(0, (try f.drafts.read(f.arena_state.allocator(), &.{Fixture.garden})).count());
}

test "the drafts of rooms the account left go, and so does a file half written" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.drafts.put("!left:example.org", "{\"text\":\"bye\"}");
    try f.drafts.put(Fixture.garden, "{\"text\":\"roses\"}");
    f.drafts.flush();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = dir_name ++ "/0123456789abcdef", .data = "half" });
    try testing.expectEqualStrings("roses", (try f.reopened(&Fixture.pickle_key, Fixture.garden)).?);
    try testing.expect(!try f.hasFile("!left:example.org"));
    try testing.expect(try f.hasFile(Fixture.garden));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, dir_name ++ "/0123456789abcdef", .{}));
}
