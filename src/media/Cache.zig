//! The files of the media repository that the views asked for, which a
//! fetcher fills from a task of its own: the thumbnails of avatars and
//! pictures, pictures whole for the viewer, videos and sounds in memory for
//! a player, and files saved where the user chose.
//!
//! A view asks in its body with `get`, and names its own `Invalidator`, so
//! that its body runs again once the file came and no other body does. It
//! asks while it renders, which is when it learns that a picture shows, as
//! `zui.Ui.image` starts a decode in a render. A request that is new goes
//! into the queue that the fetcher takes from with `next`, newest first, so
//! that what shows now comes before what a fling scrolled past.
//!
//! A picture's bytes stay until a body hands them to zui under their key
//! (`zui.image.Source.keyed`), which copies them, and says so with `hand`.
//! After the frame `trim` lets them go, and the entry is `handed`: a body
//! names the key alone, and zui shows the picture while it holds it. Once
//! zui let it go, as it does with a picture no view draws when its budget
//! is spent, `retry` fetches the bytes anew, which matrix-sdk serves from
//! its cache on disk.
//!
//! The bytes of a picture that no body handed over, as one whose view
//! scrolled away before it came, stay while the views asked for them
//! lately. Once they take more than `Options.budget`, `trim` forgets those
//! asked for longest ago, and a view that asks again has them fetched anew.
//! Their order is an intrusive `std.DoublyLinkedList`, as
//! std/DoublyLinkedList.zig embeds its node in the element, so that an
//! asked picture moves to the end in constant time.
//!
//! The bytes of a video or a sound that a player reads stay while a view
//! holds them, from the user's ask to play until the view destroyed its
//! player (`hold`, `release`), as zui's `video.Player` keeps a picture that
//! a frame holds. Two views of one file share its bytes, and the last to
//! let go frees them.
//!
//! The views and the fetcher lock `mutex`. The fetcher waits on `queued` as
//! the decoding task of zui's `video.Player` waits for room, with an
//! `Io.Condition` beside the mutex (std/Io.zig). The map follows
//! std/hash_map.zig, and an entry is allocated on its own, so that the
//! fetcher holds it while the map grows.

const Cache = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.lang.assert;
const Io = std.Io;
const zui = @import("zui");
const Invalidator = zui.input.Invalidator;
const media = @import("../media.zig");

/// Threadsafe, since the fetcher allocates the bytes it hands over.
gpa: Allocator,
io: Io,
options: Options,
mutex: Io.Mutex = .init,
/// Signaled when a request joins `queue`, and when the cache closes.
queued: Io.Condition = .init,
/// Every request, by its key, which the entry owns.
entries: std.hash_map.String(*Entry) = .empty,
/// The requests no fetcher has taken, oldest first.
queue: std.ArrayList(*Entry) = .empty,
is_closed: bool = false,
/// The entries that hold a picture's bytes, the one a view asked for
/// longest ago first.
kept: std.DoublyLinkedList = .{},
/// How many bytes the entries of `kept` hold.
held: usize = 0,
/// The entries whose bytes a body handed to zui since the last `trim`,
/// some perhaps twice, as two views show one avatar.
handed: std.ArrayList(*Entry) = .empty,

/// How many bytes of pictures that no body handed over a cache keeps
/// unless `Options.budget` says: those that came between two frames are a
/// few thumbnails, and the rest are of views that went before their
/// picture came.
pub const default_budget = 2 << 20;

pub const Options = struct {
    /// How many bytes of the pictures that came and that no body handed
    /// over, thumbnails and pictures whole, `trim` leaves. It never forgets
    /// the one asked for last, which a body may not have handed over yet,
    /// however large.
    budget: usize = default_budget,
};

/// What a view asks of a file.
pub const Request = struct {
    source: media.Source,
    want: Want,
    /// How large the message says the file is, which a download's progress
    /// counts against. It plays no part in which file is asked for.
    size: ?u64 = null,
};

pub const Want = union(enum) {
    /// A picture of the file as large as this, which the server makes of a
    /// file in the clear. The server cannot read an encrypted file, so for
    /// one this is `whole`.
    thumbnail: Size,
    /// The whole file in memory, as the viewer shows a picture.
    whole,
    /// The whole file in memory, which a player of a video or a sound
    /// reads and seeks in (`zui.video.Player.openBytes`), so that the
    /// clear bytes of an encrypted file go to no file. A file on this
    /// machine is not read: it plays from its path, `Lookup.path`.
    ///
    /// A view asks with `hold`, and the bytes stay past `Options.budget`
    /// until the last view that holds them lets go with `release`, which
    /// it does once it destroyed its player.
    play,
    /// The whole file written to this path, which the user chose.
    save: []const u8,
};

/// The size of a thumbnail, as the media repository's `/thumbnail` takes
/// it: cropped to fill it, or scaled to fit inside.
pub const Size = struct {
    width: u32,
    height: u32,
    is_cropped: bool = false,
};

pub const State = enum {
    /// No fetcher has taken it yet.
    wanted,
    fetching,
    ready,
    /// A picture whose bytes a body handed to zui, and that the cache let
    /// go. zui holds the picture under the entry's key until it lets it go
    /// too, and then `retry` fetches the bytes anew.
    handed,
    failed,
};

/// What a view reads of a request.
pub const Lookup = struct {
    state: State,
    /// The file, once it came, for `thumbnail`, `whole` and `play`.
    bytes: []const u8 = "",
    /// Where the file is, for `save` once it was written, and for `play` of
    /// a file on this machine.
    path: []const u8 = "",
    /// How many bytes came, and of how many, while it downloads.
    received: u64 = 0,
    size: ?u64 = null,
    /// The request's entry, whose `key` names its picture when a view hands
    /// it to zui (`zui.image.Source.keyed`), and which `hand` takes. Null
    /// for a request that has no entry.
    entry: ?*Entry = null,
};

/// One request, and what came of it. The fetcher reads `request` and
/// `path` without the lock, since nothing changes them once `next` has
/// handed the entry out.
pub const Entry = struct {
    key: []const u8,
    request: Request,
    state: State = .wanted,
    /// The bytes of a `thumbnail`, a `whole` or a `play`, which the cache
    /// owns.
    bytes: []const u8 = "",
    /// The path of a `save`, or of a `play` of a file on this machine.
    path: []const u8 = "",
    received: u64 = 0,
    size: ?u64 = null,
    /// The views to run once the file came or failed.
    waiters: std.ArrayList(Invalidator) = .empty,
    /// Holds the key, the strings of the request and the path.
    arena: std.heap.ArenaAllocator,
    /// Its place in `kept`, while it holds the bytes of a picture.
    node: std.DoublyLinkedList.Node = .{},
    /// How many views hold a `play`, which stays while one does.
    holds: u32 = 0,

    fn lookup(entry: *Entry) Lookup {
        return .{ .state = entry.state, .bytes = entry.bytes, .path = entry.path, .received = entry.received, .size = entry.size, .entry = entry };
    }

    /// Whether its bytes are a picture's, which `trim` may forget.
    fn isKept(entry: *const Entry) bool {
        return entry.bytes.len != 0 and entry.request.want != .play;
    }
};

/// What became of a request that the fetcher took.
pub const Result = union(enum) {
    /// The bytes of a `thumbnail`, a `whole` or a `play`, allocated with
    /// the cache's allocator, which the cache takes.
    bytes: []const u8,
    /// The file of a `save` was written to the entry's path, or the file on
    /// this machine of a `play` is there.
    written,
    failed,
};

/// The longest key: the kind, a size and the source, which for an
/// encrypted file is its JSON, or the path of a file saved.
const key_max = 8 * 1024;

pub fn init(gpa: Allocator, io: Io, options: Options) Cache {
    return .{ .gpa = gpa, .io = io, .options = options };
}

/// Frees every entry. The fetcher must have stopped, and every player of
/// the bytes of a `play` must have gone.
pub fn deinit(cache: *Cache) void {
    var it = cache.entries.valueIterator();
    while (it.next()) |found| {
        const entry = found.*;
        cache.gpa.free(entry.bytes);
        entry.waiters.deinit(cache.gpa);
        entry.arena.deinit();
        cache.gpa.destroy(entry);
    }
    cache.entries.deinit(cache.gpa);
    cache.queue.deinit(cache.gpa);
    cache.handed.deinit(cache.gpa);
    cache.* = undefined;
}

// The views' side.

/// What came of `request`, which is asked for when it is new. While it has
/// not come, `waiter` runs once it comes or fails. A view first holds a
/// `play` with `hold`, since the cache keeps none that no view holds.
pub fn get(cache: *Cache, request: Request, waiter: ?Invalidator) Allocator.Error!Lookup {
    cache.mutex.lockUncancelable(cache.io);
    defer cache.mutex.unlock(cache.io);
    const entry = try cache.find(request, waiter) orelse return .{ .state = .failed };
    return entry.lookup();
}

/// Asks for the `play` of `request` as `get` does, and keeps its bytes
/// until `release` takes the entry this returns. Null when the request has
/// no entry, which `get` says failed.
pub fn hold(cache: *Cache, request: Request, waiter: ?Invalidator) Allocator.Error!?*Entry {
    assert(request.want == .play);
    cache.mutex.lockUncancelable(cache.io);
    defer cache.mutex.unlock(cache.io);
    const entry = try cache.find(request, waiter) orelse return null;
    entry.holds += 1;
    return entry;
}

/// Gives back what `hold` returned, once no player reads the bytes. The
/// release of the last hold forgets the entry and frees its bytes, or has
/// `finish` do so while the fetcher fetches it, and a view that asks again
/// has the file fetched anew.
pub fn release(cache: *Cache, entry: *Entry) void {
    cache.mutex.lockUncancelable(cache.io);
    defer cache.mutex.unlock(cache.io);
    entry.holds -= 1;
    if (entry.holds != 0) return;
    switch (entry.state) {
        .ready, .failed => {},
        .wanted => {
            const index = std.mem.findScalar(*Entry, cache.queue.items, entry).?;
            _ = cache.queue.orderedRemove(index);
        },
        // The fetcher holds the entry until `finish`.
        .fetching => return,
        // Only a picture's bytes go to zui.
        .handed => unreachable,
    }
    cache.forget(entry);
}

/// The entry of `request`, which is asked for when it is new, and which
/// `waiter` waits for while it has not come. The caller holds the lock.
fn find(cache: *Cache, request: Request, waiter: ?Invalidator) Allocator.Error!?*Entry {
    var buffer: [key_max]u8 = undefined;
    const normal = normalize(request);
    const key = keyOf(&buffer, normal) orelse return null;
    if (cache.entries.get(key)) |entry| {
        if (entry.state == .wanted or entry.state == .fetching) try addWaiter(cache.gpa, entry, waiter);
        if (entry.isKept()) {
            cache.kept.remove(&entry.node);
            cache.kept.append(&entry.node);
        }
        return entry;
    }
    try cache.entries.ensureUnusedCapacity(cache.gpa, 1);
    try cache.queue.ensureUnusedCapacity(cache.gpa, 1);
    const entry = try cache.gpa.create(Entry);
    errdefer cache.gpa.destroy(entry);
    entry.* = .{ .key = undefined, .request = undefined, .arena = .init(cache.gpa) };
    errdefer entry.arena.deinit();
    const arena = entry.arena.allocator();
    entry.key = try arena.dupe(u8, key);
    entry.request = try copyRequest(arena, normal);
    try addWaiter(cache.gpa, entry, waiter);
    switch (normal.want) {
        .save => |path| entry.path = path,
        .play => if (normal.source == .local) {
            entry.path = entry.request.source.local;
        },
        .thumbnail, .whole => {},
    }
    cache.entries.putAssumeCapacityNoClobber(entry.key, entry);
    cache.queue.appendAssumeCapacity(entry);
    cache.queued.signal(cache.io);
    return entry;
}

/// The request as the fetcher takes it: a thumbnail of an encrypted file
/// is the whole file, which is all the server can give, and so is one of a
/// file on this machine, which no server made smaller.
fn normalize(request: Request) Request {
    var normal = request;
    if (request.source != .url and request.want == .thumbnail) normal.want = .whole;
    return normal;
}

/// The key of `request`, written into `buffer`, or null when it does not
/// fit, as a path longer than any system takes.
fn keyOf(buffer: []u8, request: Request) ?[]const u8 {
    const source = request.source;
    return switch (request.want) {
        .thumbnail => |size| std.mem.print(buffer, "thumbnail {d}x{d}{s} {t} {s}", .{ size.width, size.height, if (size.is_cropped) " crop" else "", source, source.name() }),
        .whole, .play => std.mem.print(buffer, "{t} {t} {s}", .{ request.want, source, source.name() }),
        .save => |path| std.mem.print(buffer, "save {s} {t} {s}", .{ path, source, source.name() }),
    } catch null;
}

fn copyRequest(arena: Allocator, request: Request) Allocator.Error!Request {
    var copy = request;
    copy.source = try request.source.clone(arena);
    if (request.want == .save) copy.want = .{ .save = try arena.dupe(u8, request.want.save) };
    return copy;
}

fn addWaiter(gpa: Allocator, entry: *Entry, waiter: ?Invalidator) Allocator.Error!void {
    const added = waiter orelse return;
    for (entry.waiters.items) |each| {
        if (each.wake == added.wake and each.token == added.token) return;
    }
    try entry.waiters.append(gpa, added);
}

/// Asks for `request` again after it failed, as the user asks to try again,
/// or after it was `handed` and zui let the picture go, and runs `waiter`
/// once it comes.
pub fn retry(cache: *Cache, request: Request, waiter: ?Invalidator) Allocator.Error!void {
    var buffer: [key_max]u8 = undefined;
    const key = keyOf(&buffer, normalize(request)) orelse return;
    cache.mutex.lockUncancelable(cache.io);
    defer cache.mutex.unlock(cache.io);
    const entry = cache.entries.get(key) orelse return;
    switch (entry.state) {
        .failed, .handed => {},
        .wanted, .fetching, .ready => return,
    }
    try cache.queue.ensureUnusedCapacity(cache.gpa, 1);
    try addWaiter(cache.gpa, entry, waiter);
    entry.state = .wanted;
    entry.received = 0;
    cache.queue.appendAssumeCapacity(entry);
    cache.queued.signal(cache.io);
}

/// Says that a body that renders handed the bytes of `entry`, a picture
/// that is `ready`, to zui, which copied them, so that `trim` lets them go.
pub fn hand(cache: *Cache, entry: *Entry) Allocator.Error!void {
    cache.mutex.lockUncancelable(cache.io);
    defer cache.mutex.unlock(cache.io);
    try cache.handed.append(cache.gpa, entry);
}

/// Lets go of the bytes that bodies handed to zui, and forgets the pictures
/// no body handed over that the views asked for longest ago, until those
/// left hold no more than `Options.budget`. A view that asks for one of
/// those again has it fetched anew. The window's thread calls it between
/// frames, since a body hands the bytes that `get` returned to zui before
/// it returns, and no body holds them after.
pub fn trim(cache: *Cache) void {
    cache.mutex.lockUncancelable(cache.io);
    defer cache.mutex.unlock(cache.io);
    for (cache.handed.items) |entry| {
        // An entry handed twice let its bytes go the first time.
        if (entry.state != .ready) continue;
        cache.forgetBytes(entry);
        entry.state = .handed;
    }
    cache.handed.clearRetainingCapacity();
    while (cache.held > cache.options.budget) {
        const node = cache.kept.first orelse break;
        if (node == cache.kept.last) break;
        // Nothing else holds the entry of a picture that came: the fetcher
        // holds only those it fetches.
        cache.forget(@fieldParentPtr("node", node));
    }
}

// The fetcher's side.

/// Waits for a request and returns it, marked as being fetched, the newest
/// first, or null once the cache is closed.
pub fn next(cache: *Cache) Io.Cancelable!?*Entry {
    cache.mutex.lockUncancelable(cache.io);
    defer cache.mutex.unlock(cache.io);
    while (cache.queue.items.len == 0 and !cache.is_closed) try cache.queued.wait(cache.io, &cache.mutex);
    if (cache.is_closed) return null;
    const entry = cache.queue.pop().?;
    entry.state = .fetching;
    return entry;
}

/// Says how much of `entry` came, and runs its waiters each time another
/// tenth of it did, so that a view shows the progress of a large file.
pub fn report(cache: *Cache, entry: *Entry, received: u64, size: ?u64) void {
    var waiters: [16]Invalidator = undefined;
    var count: usize = 0;
    {
        cache.mutex.lockUncancelable(cache.io);
        defer cache.mutex.unlock(cache.io);
        const total = size orelse 0;
        const before = if (total == 0) 0 else entry.received * 10 / total;
        const after = if (total == 0) 0 else received * 10 / total;
        entry.received = received;
        entry.size = size;
        if (after == before) return;
        count = @min(entry.waiters.items.len, waiters.len);
        @memcpy(waiters[0..count], entry.waiters.items[0..count]);
    }
    for (waiters[0..count]) |waiter| waiter.post(cache.io);
}

/// Says what became of `entry`, which `next` handed out, and runs its
/// waiters. A `play` that no view holds any longer, as one whose view went
/// while it came, is forgotten with what came.
pub fn finish(cache: *Cache, entry: *Entry, result: Result) void {
    var waiters: std.ArrayList(Invalidator) = .empty;
    {
        cache.mutex.lockUncancelable(cache.io);
        defer cache.mutex.unlock(cache.io);
        if (entry.request.want == .play and entry.holds == 0) {
            if (result == .bytes) cache.gpa.free(result.bytes);
            return cache.forget(entry);
        }
        switch (result) {
            .bytes => |bytes| {
                cache.forgetBytes(entry);
                entry.bytes = bytes;
                entry.state = .ready;
                if (entry.isKept()) {
                    cache.kept.append(&entry.node);
                    cache.held += bytes.len;
                }
            },
            .written => entry.state = .ready,
            .failed => entry.state = .failed,
        }
        std.mem.swap(std.ArrayList(Invalidator), &waiters, &entry.waiters);
    }
    defer waiters.deinit(cache.gpa);
    for (waiters.items) |waiter| waiter.post(cache.io);
}

/// Frees the bytes of `entry` and takes it out of `kept`. The caller holds
/// the lock.
fn forgetBytes(cache: *Cache, entry: *Entry) void {
    if (entry.isKept()) {
        cache.kept.remove(&entry.node);
        cache.held -= entry.bytes.len;
    }
    cache.gpa.free(entry.bytes);
    entry.bytes = "";
}

/// Takes `entry`, which nothing else holds, out of the map and frees it.
/// The caller holds the lock.
fn forget(cache: *Cache, entry: *Entry) void {
    cache.forgetBytes(entry);
    _ = cache.entries.remove(entry.key);
    entry.waiters.deinit(cache.gpa);
    entry.arena.deinit();
    cache.gpa.destroy(entry);
}

/// Ends `next`, which returns null from then on.
pub fn close(cache: *Cache) void {
    cache.mutex.lockUncancelable(cache.io);
    defer cache.mutex.unlock(cache.io);
    cache.is_closed = true;
    cache.queued.broadcast(cache.io);
}

const testing = std.testing;

const Counter = struct {
    wake: zui.input.Wake = .init(notify),
    count: std.atomic.Value(u32) = .init(0),

    fn notify(wake: *zui.input.Wake, _: Io) void {
        const counter: *Counter = @fieldParentPtr("wake", wake);
        _ = counter.count.fetchAdd(1, .monotonic);
    }

    fn invalidator(counter: *Counter, token: u64) Invalidator {
        return .{ .wake = &counter.wake, .token = @fromBackingInt(token) };
    }
};

test "a request is fetched once, the newest first, and wakes each view that asked" {
    var cache: Cache = .init(testing.allocator, testing.io, .{});
    defer cache.deinit();
    var counter: Counter = .{};
    const avatar: Request = .{ .source = .{ .url = "mxc://example.org/ada" }, .want = .{ .thumbnail = .{ .width = 96, .height = 96, .is_cropped = true } } };
    const picture: Request = .{ .source = .{ .url = "mxc://example.org/view" }, .want = .whole };

    try testing.expectEqual(State.wanted, (try cache.get(avatar, counter.invalidator(1))).state);
    // A second view, and the first again, ask for the same avatar.
    _ = try cache.get(avatar, counter.invalidator(2));
    _ = try cache.get(avatar, counter.invalidator(1));
    _ = try cache.get(picture, counter.invalidator(3));

    const first = (try cache.next()).?;
    try testing.expectEqualStrings("mxc://example.org/view", first.request.source.url);
    const second = (try cache.next()).?;
    try testing.expectEqual(Want.thumbnail, std.meta.activeTag(second.request.want));
    try testing.expectEqual(0, cache.queue.items.len);

    cache.finish(second, .{ .bytes = try testing.allocator.dupe(u8, "picture") });
    // Two views waited, each woken once.
    try testing.expectEqual(2, counter.wake.len);
    const lookup = try cache.get(avatar, counter.invalidator(4));
    try testing.expectEqual(State.ready, lookup.state);
    try testing.expectEqualStrings("picture", lookup.bytes);
    cache.finish(first, .failed);
    try testing.expectEqual(State.failed, (try cache.get(picture, null)).state);

    cache.close();
    try testing.expectEqual(null, try cache.next());
}

test "a thumbnail of an encrypted file is the whole file, and a failure can be tried again" {
    var cache: Cache = .init(testing.allocator, testing.io, .{});
    defer cache.deinit();
    const encrypted: media.Source = .{ .encrypted = "{\"url\":\"mxc://example.org/secret\"}" };
    _ = try cache.get(.{ .source = encrypted, .want = .{ .thumbnail = .{ .width = 320, .height = 240 } } }, null);
    _ = try cache.get(.{ .source = encrypted, .want = .whole }, null);
    try testing.expectEqual(1, cache.entries.count());
    const entry = (try cache.next()).?;
    try testing.expectEqual(Want.whole, std.meta.activeTag(entry.request.want));
    cache.finish(entry, .failed);
    try cache.retry(.{ .source = encrypted, .want = .whole }, null);
    try testing.expectEqual(entry, (try cache.next()).?);
    cache.finish(entry, .{ .bytes = try testing.allocator.dupe(u8, "clear") });
}

test "the pictures asked for longest ago go past the budget, and come again when asked" {
    var cache: Cache = .init(testing.allocator, testing.io, .{ .budget = 10 });
    defer cache.deinit();
    const size: Want = .{ .thumbnail = .{ .width = 96, .height = 96 } };
    const names = [_][]const u8{ "mxc://example.org/a", "mxc://example.org/b", "mxc://example.org/c" };
    for (names) |name| {
        _ = try cache.get(.{ .source = .{ .url = name }, .want = size }, null);
        cache.finish((try cache.next()).?, .{ .bytes = try testing.allocator.dupe(u8, "sixsix") });
    }
    try testing.expectEqual(18, cache.held);
    // A view asks for the first again, which makes it the newest.
    const first: Request = .{ .source = .{ .url = names[0] }, .want = size };
    try testing.expectEqual(State.ready, (try cache.get(first, null)).state);

    cache.trim();
    try testing.expectEqual(6, cache.held);
    try testing.expectEqual(1, cache.entries.count());
    try testing.expectEqualStrings("sixsix", (try cache.get(first, null)).bytes);
    // A picture that went is fetched anew.
    var counter: Counter = .{};
    const second: Request = .{ .source = .{ .url = names[1] }, .want = size };
    try testing.expectEqual(State.wanted, (try cache.get(second, counter.invalidator(1))).state);
    const again = (try cache.next()).?;
    try testing.expectEqualStrings(names[1], again.request.source.url);
    cache.finish(again, .{ .bytes = try testing.allocator.dupe(u8, "sixsix") });
    try testing.expectEqual(1, counter.wake.len);
    try testing.expectEqual(12, cache.held);
    // A video to play keeps its bytes past the budget while a view holds
    // them.
    const film: Request = .{ .source = .{ .url = "mxc://example.org/film" }, .want = .play };
    const held = (try cache.hold(film, null)).?;
    defer cache.release(held);
    cache.finish((try cache.next()).?, .{ .bytes = try testing.allocator.dupe(u8, "longer than the budget") });
    cache.trim();
    try testing.expectEqual(6, cache.held);
    try testing.expectEqual(2, cache.entries.count());
    try testing.expectEqualStrings("longer than the budget", (try cache.get(film, null)).bytes);
}

test "the bytes a body handed to zui go after the frame, and come again once zui let the picture go" {
    var cache: Cache = .init(testing.allocator, testing.io, .{});
    defer cache.deinit();
    var counter: Counter = .{};
    const avatar: Request = .{ .source = .{ .url = "mxc://example.org/ada" }, .want = .{ .thumbnail = .{ .width = 96, .height = 96, .is_cropped = true } } };
    _ = try cache.get(avatar, null);
    cache.finish((try cache.next()).?, .{ .bytes = try testing.allocator.dupe(u8, "picture") });

    // Two views show the avatar, and each hands it over.
    const lookup = try cache.get(avatar, null);
    try testing.expectEqualStrings("picture", lookup.bytes);
    try cache.hand(lookup.entry.?);
    try cache.hand((try cache.get(avatar, null)).entry.?);
    cache.trim();
    try testing.expectEqual(0, cache.held);
    const handed = try cache.get(avatar, counter.invalidator(1));
    try testing.expectEqual(State.handed, handed.state);
    try testing.expectEqualStrings("", handed.bytes);
    // A view that names the key alone fetches nothing.
    try testing.expectEqual(0, cache.queue.items.len);

    // zui let the picture go, and the view asks for it again.
    try cache.retry(avatar, counter.invalidator(1));
    const again = (try cache.next()).?;
    try testing.expectEqual(lookup.entry.?, again);
    cache.finish(again, .{ .bytes = try testing.allocator.dupe(u8, "picture") });
    try testing.expectEqual(1, counter.wake.len);
    try testing.expectEqualStrings("picture", (try cache.get(avatar, null)).bytes);
}

test "a picture larger than the budget stays until a body hands it over" {
    var cache: Cache = .init(testing.allocator, testing.io, .{ .budget = 4 });
    defer cache.deinit();
    const photo: Request = .{ .source = .{ .url = "mxc://example.org/photo" }, .want = .whole };
    _ = try cache.get(photo, null);
    cache.finish((try cache.next()).?, .{ .bytes = try testing.allocator.dupe(u8, "a large photo") });
    // A frame ends before the view that asked renders.
    cache.trim();
    try testing.expectEqualStrings("a large photo", (try cache.get(photo, null)).bytes);
}

test "a video or a sound plays from memory while a view holds it, and one on this machine from its path" {
    var cache: Cache = .init(testing.allocator, testing.io, .{});
    defer cache.deinit();
    const film: Request = .{ .source = .{ .encrypted = "{\"url\":\"mxc://example.org/secret\"}" }, .want = .play };
    const held = (try cache.hold(film, null)).?;
    try testing.expectEqual(State.wanted, (try cache.get(film, null)).state);
    const entry = (try cache.next()).?;
    try testing.expectEqual(held, entry);
    try testing.expectEqualStrings("", entry.path);
    cache.finish(entry, .{ .bytes = try testing.allocator.dupe(u8, "clear") });
    const lookup = try cache.get(film, null);
    try testing.expectEqual(State.ready, lookup.state);
    try testing.expectEqualStrings("clear", lookup.bytes);
    // A second view plays the same bytes, which are not fetched again,
    // and which stay until both let go.
    const again = (try cache.hold(film, null)).?;
    try testing.expectEqual(held, again);
    try testing.expectEqual(0, cache.queue.items.len);
    cache.release(held);
    try testing.expectEqualStrings("clear", (try cache.get(film, null)).bytes);
    cache.release(again);
    try testing.expectEqual(0, cache.entries.count());

    const sending: Request = .{ .source = .{ .local = "/home/ada/talk.ogg" }, .want = .play };
    const local = (try cache.hold(sending, null)).?;
    try testing.expectEqualStrings("/home/ada/talk.ogg", local.path);
    cache.finish((try cache.next()).?, .written);
    const sent = try cache.get(sending, null);
    try testing.expectEqual(State.ready, sent.state);
    try testing.expectEqualStrings("", sent.bytes);
    cache.release(local);
    try testing.expectEqual(0, cache.entries.count());
}

test "a video whose view went before it came is not fetched, or not kept once it comes" {
    var cache: Cache = .init(testing.allocator, testing.io, .{});
    defer cache.deinit();
    const film: Request = .{ .source = .{ .url = "mxc://example.org/film" }, .want = .play };
    // The view goes before the fetcher took the request.
    cache.release((try cache.hold(film, null)).?);
    try testing.expectEqual(0, cache.queue.items.len);
    try testing.expectEqual(0, cache.entries.count());

    // The view goes while the file comes.
    const held = (try cache.hold(film, null)).?;
    const entry = (try cache.next()).?;
    cache.release(held);
    try testing.expectEqual(1, cache.entries.count());
    cache.finish(entry, .{ .bytes = try testing.allocator.dupe(u8, "clear") });
    try testing.expectEqual(0, cache.entries.count());
}
