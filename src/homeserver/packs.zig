//! The image packs the worker reads and changes: those the account uses in
//! every room, which its account data names, and those of one room, from
//! the state that matrix-sdk's store holds. Each event is read under the
//! specification's type, and then under the one its proposal gave clients
//! before. A change starts from what the server holds, since another device
//! may have changed the pack since the last sync.

const std = @import("std");
const Allocator = std.mem.Allocator;
const matrix = @import("matrix");
const media = @import("../media.zig");
const Model = @import("../Model.zig");
const Pack = Model.Pack;
const Worker = @import("Worker.zig");
const Batch = Worker.Batch;

const log = std.log.scoped(.packs);

/// The state events that hold a pack.
const room_events = [_]Pack.Event{ .image_pack, .room_emotes };
/// The account data that names the packs used in every room.
const rooms_types = [_][]const u8{ "m.image_pack.rooms", "im.ponies.emote_rooms" };

/// The packs the account uses in every room, with its own first. One of a
/// room the user is not in is left out. The batch's arena holds them.
pub fn ofAccount(w: *Worker, batch: *Batch) ![]const Pack {
    const arena = batch.arena();
    var packs: std.ArrayList(Pack) = .empty;
    // Only the proposal has a pack that is the account's own.
    if (w.client.account_data.get(Pack.Event.user_emotes.name())) |json| {
        if (try readJson(arena, json, .{})) |content| {
            if (try Pack.parse(arena, content, .{ .place = .{ .event = .user_emotes }, .name = "Your pack" })) |pack| try packs.append(arena, pack);
        }
    }
    for (rooms_types) |rooms_type| {
        const json = w.client.account_data.get(rooms_type) orelse continue;
        const content = try readJson(arena, json, .{}) orelse continue;
        const by_room = objectOf(content, "rooms") orelse continue;
        for (by_room.keys(), by_room.values()) |room_id, keys| {
            const r = w.client.rooms.get(room_id) orelse continue;
            if (r.membership != .join or keys != .object) continue;
            for (keys.object.keys()) |state_key| {
                const pack = try read(w, batch, r, state_key) orelse continue;
                if (!pack.isIn(packs.items)) try packs.append(arena, pack);
            }
        }
    }
    return packs.items;
}

/// The packs of `r`, in the order of their state keys. The batch's arena
/// holds them.
pub fn ofRoom(w: *Worker, batch: *Batch, r: *const matrix.Room) ![]const Pack {
    var packs: std.ArrayList(Pack) = .empty;
    for (room_events) |event| {
        try w.client.store.loadState(r.store_id, event.name(), Collector{ .batch = batch, .room = r, .event = event, .packs = &packs });
    }
    return packs.items;
}

/// Gathers the packs among the state events that matrix-sdk hands it.
const Collector = struct {
    batch: *Batch,
    room: *const matrix.Room,
    event: Pack.Event,
    packs: *std.ArrayList(Pack),

    pub fn state(collector: Collector, state_key: []const u8, json: []const u8) !void {
        const pack = try readEvent(collector.batch, collector.room, collector.event, state_key, json) orelse return;
        if (!pack.isIn(collector.packs.items)) try collector.packs.append(collector.batch.arena(), pack);
    }
};

/// The id of the space that `r` belongs to first, or null for none. The
/// batch's arena holds it.
pub fn spaceOf(w: *Worker, batch: *Batch, r: *const matrix.Room) !?[]const u8 {
    var space: ?[]const u8 = null;
    try w.client.store.loadState(r.store_id, "m.space.parent", Parent{ .batch = batch, .id = &space });
    return space;
}

/// Finds the canonical one among the parents of a room. Of several, the
/// specification takes the one whose id sorts first, and they come so.
const Parent = struct {
    batch: *Batch,
    id: *?[]const u8,

    pub fn state(parent: Parent, state_key: []const u8, json: []const u8) !void {
        if (parent.id.* != null) return;
        const event = try readJson(parent.batch.arena(), json, .{}) orelse return;
        const content = objectOf(event, "content") orelse return;
        const is_canonical = content.get("canonical") orelse return;
        // A parent that names no server to join by was taken away.
        const via = content.get("via") orelse return;
        if (is_canonical != .bool or !is_canonical.bool or via != .array or via.array.items.len == 0) return;
        parent.id.* = try parent.batch.dupe(state_key);
    }
};

/// The pack of `r` under `state_key`, or null for none.
fn read(w: *Worker, batch: *Batch, r: *const matrix.Room, state_key: []const u8) !?Pack {
    var json: std.ArrayList(u8) = .empty;
    for (room_events) |event| {
        if (!try w.client.store.getState(r.store_id, event.name(), state_key, batch.arena(), &json)) continue;
        if (try readEvent(batch, r, event, state_key, json.items)) |pack| return pack;
    }
    return null;
}

/// The pack that the state event `json` of `r` holds, or null for none.
fn readEvent(batch: *Batch, r: *const matrix.Room, event: Pack.Event, state_key: []const u8, json: []const u8) !?Pack {
    const value = try readJson(batch.arena(), json, .{}) orelse return null;
    const content = objectOf(value, "content") orelse return null;
    return Pack.parse(batch.arena(), .{ .object = content }, .{
        .place = .{ .room_id = try batch.dupe(r.id), .state_key = try batch.dupe(state_key), .event = event },
        .name = try batch.arena().print("{f}", .{r}),
    });
}

/// Which packs of a room `user_id` may change, by its power levels.
pub fn editable(levels: *const matrix.room.PowerLevels, user_id: []const u8) std.EnumSet(Pack.Event) {
    var events: std.EnumSet(Pack.Event) = .empty;
    for (room_events) |event| {
        if (levels.allows(user_id, .{ .send_state = event.name() })) events.insert(event);
    }
    return events;
}

// What the user changes.

/// Why `runJob` tells the model that a change of a pack failed.
pub fn failureOf(w: *const Worker, err: anyerror) Pack.Failure {
    return switch (err) {
        error.Forbidden => .refused,
        error.ShortcodeTaken => .shortcode_taken,
        error.PictureUnreadable => .picture_unreadable,
        error.PictureTooLarge => .picture_too_large,
        else => if (std.mem.eql(u8, w.client.diagnostics.getErrcode(), "M_TOO_LARGE")) .too_large else .unavailable,
    };
}

/// Uploads the picture at `path`, as every member of a room can read it: a
/// pack names its pictures by `mxc://` URIs alone, with no key. The
/// batch's arena holds what it returns.
pub fn upload(w: *Worker, batch: *Batch, path: []const u8) !Pack.Edit.Uploaded {
    var outgoing = media.Outgoing.read(w.gpa, w.io, path) catch return error.PictureUnreadable;
    defer outgoing.deinit(w.gpa);
    if (outgoing.type.kind != .image) return error.PictureUnreadable;
    const config = w.client.mediaConfig() catch |err| switch (err) {
        // A server that does not say how much it takes.
        error.NotFound, error.BadResponse => matrix.Client.MediaConfig{},
        else => |e| return e,
    };
    if (config.upload_size) |most| if (outgoing.size > most) return error.PictureTooLarge;

    const file = std.Io.Dir.cwd().openFile(w.io, path, .{}) catch return error.PictureUnreadable;
    defer file.close(w.io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(w.io, &buffer);
    const url = w.client.upload(&reader.interface, outgoing.size, .{ .content_type = outgoing.type.content_type }) catch |err| {
        return if (std.mem.eql(u8, w.client.diagnostics.getErrcode(), "M_TOO_LARGE")) error.PictureTooLarge else err;
    };
    return .{
        .url = try batch.dupe(url),
        .info = try std.json.Stringify.valueAlloc(batch.arena(), .{
            .w = outgoing.width.?,
            .h = outgoing.height.?,
            .mimetype = outgoing.type.content_type,
            .size = outgoing.size,
        }, .{}),
    };
}

/// Puts the pack of `request` on the server, changed as it says.
pub fn save(w: *Worker, batch: *Batch, request: Model.PackSave.Save) !void {
    const arena = batch.arena();
    var place = request.place;
    if (request.is_new) place.state_key = newStateKey(request.edit);
    const content = try fetch(w, arena, place) orelse std.json.Value.null;
    try put(w, arena, place, try request.edit.apply(arena, content));
    if (request.is_new and request.is_everywhere) try use(w, batch, place, true);
}

/// The state key of a new pack: the media id of its first picture. The
/// server gives each upload an id of its own, and a save that is asked
/// again after its answer was lost comes to the same pack.
fn newStateKey(edit: Pack.Edit) []const u8 {
    const url = for (edit.changes) |change| {
        if (change == .add) break change.add.picture.uploaded.url;
    } else return "";
    const slash = std.mem.findScalarLast(u8, url, '/') orelse return "";
    return url[slash + 1 ..];
}

/// Empties the pack at `place`, and the one that the other event type of
/// its room holds under the same key, which would show in its stead.
pub fn delete(w: *Worker, batch: *Batch, place: Pack.Place) !void {
    const arena = batch.arena();
    const events: []const Pack.Event = if (place.event == .user_emotes) &.{.user_emotes} else &room_events;
    for (events) |event| {
        var each = place;
        each.event = event;
        const content = try fetch(w, arena, each) orelse continue;
        if (content != .object or content.object.count() == 0) continue;
        try put(w, arena, each, .{ .object = .empty });
    }
    if (place.event != .user_emotes) try use(w, batch, place, false);
}

/// Uses the pack at `place` in every room, or in its own alone. The
/// specification's account data takes a pack, and it leaves both.
pub fn use(w: *Worker, batch: *Batch, place: Pack.Place, is_on: bool) !void {
    const arena = batch.arena();
    for (rooms_types[0..if (is_on) 1 else rooms_types.len]) |rooms_type| {
        const held = try fetchAccountData(w, arena, rooms_type) orelse std.json.Value.null;
        var content: std.json.ObjectMap = if (held == .object) held.object else .empty;
        var rooms = objectOf(held, "rooms") orelse std.json.ObjectMap.empty;
        var state_keys = objectOf(.{ .object = rooms }, place.room_id) orelse std.json.ObjectMap.empty;
        if (state_keys.contains(place.state_key) == is_on) continue;
        if (is_on) {
            try state_keys.put(arena, place.state_key, .{ .object = .empty });
        } else {
            _ = state_keys.orderedRemove(place.state_key);
        }
        if (state_keys.count() != 0) {
            try rooms.put(arena, place.room_id, .{ .object = state_keys });
        } else _ = rooms.orderedRemove(place.room_id);
        try content.put(arena, "rooms", .{ .object = rooms });
        try putAccountData(w, arena, rooms_type, .{ .object = content });
    }
}

/// The content that the server holds of the pack at `place`, or null for
/// none.
fn fetch(w: *Worker, arena: Allocator, place: Pack.Place) !?std.json.Value {
    if (place.event == .user_emotes) return fetchAccountData(w, arena, place.event.name());
    try beginStateUrl(w, place);
    return get(w, arena);
}

fn put(w: *Worker, arena: Allocator, place: Pack.Place, content: std.json.Value) !void {
    if (place.event == .user_emotes) return putAccountData(w, arena, place.event.name(), content);
    const json = try std.json.Stringify.valueAlloc(arena, content, .{});
    try beginStateUrl(w, place);
    try w.client.send(.PUT, json, .token);
}

fn fetchAccountData(w: *Worker, arena: Allocator, event_type: []const u8) !?std.json.Value {
    try beginAccountDataUrl(w, event_type);
    return get(w, arena);
}

fn putAccountData(w: *Worker, arena: Allocator, event_type: []const u8, content: std.json.Value) !void {
    const json = try std.json.Stringify.valueAlloc(arena, content, .{});
    try beginAccountDataUrl(w, event_type);
    try w.client.send(.PUT, json, .token);
}

/// Reads the answer of the URL begun, or returns null when nothing is
/// there. Its numbers stay as the server writes them.
fn get(w: *Worker, arena: Allocator) !?std.json.Value {
    w.client.send(.GET, null, .token) catch |err| return if (err == error.NotFound) null else err;
    return readJson(arena, w.client.body.written(), .{ .parse_numbers = false });
}

fn beginStateUrl(w: *Worker, place: Pack.Place) !void {
    const url = try w.client.beginUrl("/_matrix/client/v3/rooms/");
    try matrix.Client.writeSegment(url, place.room_id);
    try url.writeAll("/state/");
    try matrix.Client.writeSegment(url, place.event.name());
    if (place.state_key.len == 0) return;
    try url.writeByte('/');
    try matrix.Client.writeSegment(url, place.state_key);
}

fn beginAccountDataUrl(w: *Worker, event_type: []const u8) !void {
    const url = try w.client.beginUrl("/_matrix/client/v3/user/");
    try matrix.Client.writeSegment(url, w.client.user_id orelse return error.NotLoggedIn);
    try url.writeAll("/account_data/");
    try matrix.Client.writeSegment(url, event_type);
}

const ReadOptions = struct {
    /// Whether a number is read as one, rather than kept as it is written.
    parse_numbers: bool = true,
};

/// Reads `json`, whose strings `arena` copies, or returns null when it is
/// no JSON.
fn readJson(arena: Allocator, json: []const u8, options: ReadOptions) Allocator.Error!?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .use_last,
        .parse_numbers = options.parse_numbers,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            log.warn("an event of image packs does not read: {t}", .{err});
            return null;
        },
    };
}

fn objectOf(value: std.json.Value, name: []const u8) ?std.json.ObjectMap {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .object) field.object else null;
}
