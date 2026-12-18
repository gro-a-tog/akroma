//! The homeserver source with media, against matrix-sdk's fake homeserver:
//! avatars reach the model and the fetcher brings their thumbnails, a file
//! sent goes up and another member's comes down byte for byte, a picture
//! in an encrypted room goes up encrypted and comes back whole, and a send
//! that failed goes again when the user asks.
//!
//! A file that another member sent comes into the fake world as an event
//! of bob's that carries the content alice's client wrote, so that the
//! test reads back the very content matrix-sdk sent, its keys included.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const fake = @import("fake");
const matrix = @import("matrix");
const zui = @import("zui");
const Model = @import("../Model.zig");
const Room = Model.Room;
const media = @import("../media.zig");
const Cache = media.Cache;
const Source = @import("Source.zig");

const garden_id = "!garden:fake.local";
const vault_id = "!vault:fake.local";
const alice = "@alice:fake.local";
const bob = "@bob:fake.local";

/// A fake homeserver, a media cache in a directory of its own, and the
/// source that fills a model from both.
const Harness = struct {
    world: fake.World,
    hs: *fake.Homeserver,
    url_buffer: [64]u8 = undefined,
    tmp: testing.TmpDir,
    dir_buffer: [Io.Dir.max_path_bytes]u8 = undefined,
    dir: []const u8 = "",
    sdk_dir: []const u8 = "",
    cache: Cache = undefined,
    model: Model,
    source: ?Source = null,

    fn create() !*Harness {
        const h = try testing.allocator.create(Harness);
        errdefer testing.allocator.destroy(h);
        h.* = .{ .world = try fake.World.initSmall(testing.allocator), .hs = undefined, .tmp = testing.tmpDir(.{}), .model = .init(testing.allocator) };
        h.hs = try fake.Homeserver.start(testing.allocator, testing.io, &h.world, 0);
        h.dir = h.dir_buffer[0..try h.tmp.dir.realPath(testing.io, &h.dir_buffer)];
        h.sdk_dir = try std.mem.concat(testing.allocator, u8, &.{ h.dir, "/sdk" });
        h.cache = .init(testing.allocator, testing.io, .{});
        h.model.media = &h.cache;
        return h;
    }

    /// Starts the source, with end-to-end encryption on, and signs alice in.
    fn signIn(h: *Harness) !void {
        h.source = try Source.init(testing.allocator, testing.io, .{
            .timeout_ms = 60_000,
            .pickle_key = "alice",
            .media = &h.cache,
            .media_cache_path = h.sdk_dir,
        });
        try h.model.requestSignIn(h.hs.url(&h.url_buffer), "alice", "wonderland");
        try h.serveUntil({}, isSignedIn);
    }

    fn destroy(h: *Harness) void {
        if (h.source) |*source| source.deinit();
        h.cache.deinit();
        h.model.deinit();
        h.hs.stop();
        h.world.deinit();
        testing.allocator.free(h.sdk_dir);
        h.tmp.cleanup();
        testing.allocator.destroy(h);
    }

    /// Serves the model until `isDone` says so, or fails after twenty
    /// seconds.
    fn serveUntil(h: *Harness, context: anytype, comptime isDone: fn (@TypeOf(context), *Harness) bool) !void {
        for (0..4000) |_| {
            try h.source.?.serve(&h.model, 0);
            if (isDone(context, h)) return;
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.Timeout;
    }

    /// Writes `data` to `name` in the test's directory, and returns its
    /// whole path, which the caller frees.
    fn writeFile(h: *Harness, name: []const u8, data: []const u8) ![]const u8 {
        try h.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        return h.path(name);
    }

    fn path(h: *Harness, name: []const u8) ![]const u8 {
        return Io.Dir.path.join(testing.allocator, &.{ h.dir, name });
    }

    /// The content of the newest message in the world's room, as JSON in
    /// `arena`.
    fn newestContent(h: *Harness, arena: Allocator, room_id: []const u8) ![]const u8 {
        const world = h.hs.lock();
        defer h.hs.unlock();
        const events = world.findRoom(room_id).?.events.items;
        var at = events.len;
        while (at > 0) {
            at -= 1;
            const event = events[at];
            if (!std.mem.eql(u8, event.type, "m.room.message") and !std.mem.eql(u8, event.type, "m.room.encrypted")) continue;
            const json = try std.mem.concat(arena, u8, &.{ event.head, "}" });
            const parsed = try std.json.parseFromSliceLeaky(struct { content: std.json.Value }, arena, json, .{ .ignore_unknown_fields = true });
            return std.json.Stringify.valueAlloc(arena, parsed.content, .{});
        }
        return error.NotFound;
    }

    /// Puts a message of bob's with `content` in the world's room.
    fn bobSends(h: *Harness, room_id: []const u8, content: []const u8) !void {
        const world = h.hs.lock();
        defer h.hs.unlock();
        _ = try world.addEvent(world.findRoom(room_id).?, .{ .type = "m.room.message", .sender = bob, .content = content });
    }

    /// Asks the cache for `request` and serves until it came or failed.
    fn fetch(h: *Harness, request: Cache.Request) !Cache.Lookup {
        for (0..4000) |_| {
            const lookup = try h.cache.get(request, null);
            switch (lookup.state) {
                .ready, .handed, .failed => return lookup,
                .wanted, .fetching => {},
            }
            try h.source.?.serve(&h.model, 0);
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.Timeout;
    }
};

fn isSignedIn(_: void, h: *Harness) bool {
    return h.model.session != null and h.model.rooms.items.len >= 4;
}

/// A PNG of `width` by `height` of one color.
fn png(width: u32, height: u32) ![]u8 {
    const pixels = try testing.allocator.alloc(u8, @as(usize, width) * height * 4);
    defer testing.allocator.free(pixels);
    @memset(pixels, 0x7f);
    return zui.image.encodePng(testing.allocator, width, height, pixels);
}

fn hasRoomAvatar(_: void, h: *Harness) bool {
    const garden = h.model.roomById(garden_id) orelse return false;
    return garden.avatar != null;
}

test "avatars of the account, a room and a member reach the model, and their thumbnails come" {
    const h = try Harness.create();
    defer h.destroy();
    const face = try png(8, 8);
    defer testing.allocator.free(face);
    {
        const world = h.hs.lock();
        defer h.hs.unlock();
        try world.addMedia("face", "image/png", face);
        try world.setProfile(alice, "Alice", "mxc://fake.local/face");
        _ = try world.addEvent(world.findRoom(garden_id).?, .{ .type = "m.room.avatar", .sender = alice, .state_key = "", .content = "{\"url\":\"mxc://fake.local/face\"}" });
    }
    try h.signIn();
    try h.serveUntil({}, hasRoomAvatar);

    try testing.expectEqualStrings("mxc://fake.local/face", h.model.session.?.avatar.?.source.?.url);
    const garden = h.model.roomById(garden_id).?;
    try testing.expectEqualStrings("mxc://fake.local/face", garden.avatar.?.source.?.url);
    try testing.expectEqualStrings("mxc://fake.local/face", garden.member(alice).?.avatar.?.source.?.url);

    // The fake server serves the file itself as its thumbnail.
    const lookup = try h.fetch(.{ .source = garden.avatar.?.source.?, .want = .{ .thumbnail = .{ .width = 96, .height = 96, .is_cropped = true } } });
    try testing.expectEqual(Cache.State.ready, lookup.state);
    try testing.expectEqualSlices(u8, face, lookup.bytes);
}

fn isSentAt(index: usize, h: *Harness) bool {
    const r = h.model.roomById(garden_id).?;
    return index < r.items.items.len and r.items.items[index].send_state == .remote;
}

fn hasBobsFile(_: void, h: *Harness) bool {
    const newest = h.model.roomById(garden_id).?.latest() orelse return false;
    return std.mem.eql(u8, newest.sender, bob) and newest.content == .file;
}

test "a file sent goes up, and the same file from bob saves byte for byte" {
    const h = try Harness.create();
    defer h.destroy();
    try h.signIn();
    const garden = h.model.roomById(garden_id).?;
    const line = "Plant the tulips in October.\n";
    var data_buffer: [line.len * 1000]u8 = undefined;
    for (0..1000) |i| @memcpy(data_buffer[i * line.len ..][0..line.len], line);
    const data: []const u8 = &data_buffer;
    const path = try h.writeFile("notes.txt", data);
    defer testing.allocator.free(path);

    const index = garden.items.items.len;
    try h.model.sendFile(garden, path);
    // The message shows at once, as a file, while it goes up.
    try testing.expectEqualStrings("notes.txt", garden.items.items[index].content.file.name);
    try testing.expect(h.model.upload(garden.items.items[index].event_id) != null);
    try h.serveUntil(index, isSentAt);
    const sent = garden.items.items[index];
    try testing.expectEqual(data.len, sent.content.file.size.?);
    try testing.expectEqualStrings("text/plain", sent.content.file.content_type.?);
    try testing.expectEqual(0, h.model.uploads.items.len);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const content = try h.newestContent(arena_state.allocator(), garden_id);
    try testing.expect(std.mem.find(u8, content, "\"msgtype\":\"m.file\"") != null);
    try h.bobSends(garden_id, content);
    try h.serveUntil({}, hasBobsFile);
    const file = garden.latest().?.content.file;
    try testing.expectEqualStrings("notes.txt", file.name);
    try testing.expect(file.source == .url);

    const saved = try h.path("saved.txt");
    defer testing.allocator.free(saved);
    const lookup = try h.fetch(.{ .source = file.source, .want = .{ .save = saved }, .size = file.size });
    try testing.expectEqual(Cache.State.ready, lookup.state);
    const read = try Io.Dir.cwd().readFileAlloc(testing.io, saved, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(read);
    try testing.expectEqualStrings(data, read);
}

fn isVaultSentAt(index: usize, h: *Harness) bool {
    const r = h.model.roomById(vault_id).?;
    return index < r.items.items.len and r.items.items[index].send_state != .sending;
}

fn hasBobsPicture(_: void, h: *Harness) bool {
    const newest = h.model.roomById(vault_id).?.latest() orelse return false;
    return std.mem.eql(u8, newest.sender, bob) and newest.content == .image;
}

test "a picture in the encrypted vault goes up encrypted, and one from bob comes back whole, also to play" {
    const h = try Harness.create();
    defer h.destroy();
    try h.signIn();
    const vault = h.model.roomById(vault_id).?;
    const picture = try png(1200, 900);
    defer testing.allocator.free(picture);
    const path = try h.writeFile("lake.png", picture);
    defer testing.allocator.free(path);

    const index = vault.items.items.len;
    try h.model.sendFile(vault, path);
    try h.serveUntil(index, isVaultSentAt);
    try testing.expectEqual(Room.SendState.remote, vault.items.items[index].send_state);
    // The account shows its own picture by its thumbnail, made before it
    // went up.
    const own = vault.items.items[index].content.image;
    try testing.expectEqual(800, own.picture.width);
    try testing.expectEqual(1200, own.file.?.width.?);
    // The server holds only ciphertext: the message is encrypted, and no
    // upload is the picture or its thumbnail.
    {
        const world = h.hs.lock();
        defer h.hs.unlock();
        const events = world.findRoom(vault_id).?.events.items;
        try testing.expectEqualStrings("m.room.encrypted", events[events.len - 1].type);
        try testing.expect(world.media.items.len >= 2);
        for (world.media.items) |m| try testing.expect(!std.mem.eql(u8, m.bytes, picture));
    }

    // Bob's client uploads the same picture encrypted, and his message
    // carries its key.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bobs: matrix.Client = try .init(testing.allocator, testing.io, .{ .homeserver = h.hs.url(&h.url_buffer) });
    defer bobs.deinit();
    try bobs.login(.{ .user = "bob", .password = "builder" });
    var reader: Io.Reader = .fixed(picture);
    const file = try bobs.uploadEncrypted(&reader, picture.len);
    var file_json: Io.Writer.Allocating = .init(arena);
    try file.write(&file_json.writer);
    try h.bobSends(vault_id, try std.mem.concat(arena, u8, &.{
        "{\"msgtype\":\"m.image\",\"body\":\"lake.png\",\"info\":{\"mimetype\":\"image/png\",\"w\":1200,\"h\":900},\"file\":",
        file_json.written(),
        "}",
    }));
    try h.serveUntil({}, hasBobsPicture);
    const image = vault.latest().?.content.image;
    try testing.expect(image.file.?.source == .encrypted);
    try testing.expectEqual(1200, image.picture.width);

    const whole = try h.fetch(.{ .source = image.file.?.source, .want = .whole });
    try testing.expectEqual(Cache.State.ready, whole.state);
    try testing.expectEqualSlices(u8, picture, whole.bytes);
    // The server cannot make a thumbnail of what it cannot read, so the
    // timeline's thumbnail is the same file, fetched once.
    const count = h.cache.entries.count();
    const small = try h.fetch(.{ .source = image.picture.source.?, .want = .{ .thumbnail = .{ .width = 640, .height = 480 } } });
    try testing.expectEqualSlices(u8, picture, small.bytes);
    try testing.expectEqual(count, h.cache.entries.count());
    // A player reads the same clear bytes, in memory, which the cache
    // keeps while its view holds them.
    const play: Cache.Request = .{ .source = image.file.?.source, .want = .play };
    const held = (try h.cache.hold(play, null)).?;
    defer h.cache.release(held);
    const played = try h.fetch(play);
    try testing.expectEqual(Cache.State.ready, played.state);
    try testing.expectEqualSlices(u8, picture, played.bytes);
    try testing.expectEqualStrings("", played.path);
}

fn isFailedAt(index: usize, h: *Harness) bool {
    const r = h.model.roomById(garden_id).?;
    return r.items.items[index].send_state == .failed;
}

test "a file that could not be sent goes again when the user asks" {
    const h = try Harness.create();
    defer h.destroy();
    try h.signIn();
    const garden = h.model.roomById(garden_id).?;
    // The file is not there yet, so the send fails.
    const path = try h.path("late.txt");
    defer testing.allocator.free(path);
    const index = garden.items.items.len;
    try h.model.sendFile(garden, path);
    try h.serveUntil(index, isFailedAt);
    try testing.expect(h.model.upload(garden.items.items[index].event_id) != null);

    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "late.txt", .data = "here now" });
    try h.model.retrySend(garden, index);
    try testing.expectEqual(Room.SendState.sending, garden.items.items[index].send_state);
    try h.serveUntil(index, isSentAt);
    try testing.expectEqual(8, garden.items.items[index].content.file.size.?);
}
