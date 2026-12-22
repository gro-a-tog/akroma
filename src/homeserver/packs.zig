//! The image packs the worker reads: those the account uses in every room,
//! which its account data names, and those of one room, from the state that
//! matrix-sdk's store holds. Each event is read under the specification's
//! type, and then under the one its proposal gave clients before.

const std = @import("std");
const Allocator = std.mem.Allocator;
const matrix = @import("matrix");
const Pack = @import("../Pack.zig");
const Worker = @import("Worker.zig");
const Batch = Worker.Batch;

const log = std.log.scoped(.packs);

/// The state events that hold a pack.
const pack_types = [_][]const u8{ "m.room.image_pack", "im.ponies.room_emotes" };
/// The account data that names the packs used in every room.
const rooms_types = [_][]const u8{ "m.image_pack.rooms", "im.ponies.emote_rooms" };
/// The account data that is a pack of its own, which only the proposal has.
const own_type = "im.ponies.user_emotes";

/// The packs the account uses in every room, with its own first. One of a
/// room the user is not in is left out. The batch's arena holds them.
pub fn ofAccount(w: *Worker, batch: *Batch) ![]const Pack {
    const arena = batch.arena();
    var packs: std.ArrayList(Pack) = .empty;
    if (w.client.account_data.get(own_type)) |json| {
        if (try readJson(arena, json)) |content| {
            if (try Pack.parse(arena, content, .{ .name = "Your emoticons" })) |pack| try packs.append(arena, pack);
        }
    }
    for (rooms_types) |rooms_type| {
        const json = w.client.account_data.get(rooms_type) orelse continue;
        const content = try readJson(arena, json) orelse continue;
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
    for (pack_types) |pack_type| {
        try w.client.store.loadState(r.store_id, pack_type, Collector{ .batch = batch, .room = r, .packs = &packs });
    }
    return packs.items;
}

/// Gathers the packs among the state events that matrix-sdk hands it.
const Collector = struct {
    batch: *Batch,
    room: *const matrix.Room,
    packs: *std.ArrayList(Pack),

    pub fn state(collector: Collector, state_key: []const u8, json: []const u8) !void {
        const pack = try readEvent(collector.batch, collector.room, state_key, json) orelse return;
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
        const event = try readJson(parent.batch.arena(), json) orelse return;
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
    for (pack_types) |pack_type| {
        if (!try w.client.store.getState(r.store_id, pack_type, state_key, batch.arena(), &json)) continue;
        if (try readEvent(batch, r, state_key, json.items)) |pack| return pack;
    }
    return null;
}

/// The pack that the state event `json` of `r` holds, or null for none.
fn readEvent(batch: *Batch, r: *const matrix.Room, state_key: []const u8, json: []const u8) !?Pack {
    const event = try readJson(batch.arena(), json) orelse return null;
    const content = objectOf(event, "content") orelse return null;
    return Pack.parse(batch.arena(), .{ .object = content }, .{
        .room_id = try batch.dupe(r.id),
        .state_key = try batch.dupe(state_key),
        .name = try batch.arena().print("{f}", .{r}),
    });
}

/// Reads `json`, whose strings `arena` copies, or returns null when it is
/// no JSON.
fn readJson(arena: Allocator, json: []const u8) Allocator.Error!?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .use_last,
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
