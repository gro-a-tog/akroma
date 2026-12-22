//! An image pack of a room or of the account: a name for custom emoticons,
//! each of which goes into a message by its shortcode. A pack's strings
//! belong to whoever made it.

const Pack = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Formatted = @import("Formatted.zig");

/// The room whose state holds the pack, or empty for the account's own.
room_id: []const u8 = "",
/// The state key of its event, which tells the packs of one room apart.
state_key: []const u8 = "",
name: []const u8,
images: []const Image,

pub const Image = struct {
    shortcode: []const u8,
    /// Its `mxc://` URI, which `Formatted.html.isAllowedPicture` accepts.
    source: []const u8,
    /// What it shows, in words, or null where the pack says nothing.
    body: ?[]const u8 = null,

    /// The picture as a line of a message holds it.
    pub fn emoticon(image: Image) Formatted.Image {
        return .{
            .source = image.source,
            .alt = image.body orelse image.shortcode,
            .title = image.shortcode,
            .height = emoticon_height,
            .is_emoticon = true,
        };
    }
};

/// The height that a client which knows no custom emoticons shows one at,
/// as the specification asks a sender to give.
pub const emoticon_height = 32;

/// Where a pack comes from, which its content does not say.
pub const Origin = struct {
    room_id: []const u8 = "",
    state_key: []const u8 = "",
    /// The name of a pack that gives itself none.
    name: []const u8,
};

/// Reads the content of an `m.room.image_pack`, or returns null when the
/// pack has no emoticon. An image with no usable address is left out. The
/// pack holds the strings of `content` and `origin`, and `arena` its list.
pub fn parse(arena: Allocator, content: std.json.Value, origin: Origin) Allocator.Error!?Pack {
    const about = fieldOf(content, "pack");
    if (!isForEmoticons(about)) return null;
    const by_shortcode = switch (fieldOf(content, "images")) {
        .object => |object| object,
        else => return null,
    };
    var images: std.ArrayList(Image) = .empty;
    for (by_shortcode.keys(), by_shortcode.values()) |shortcode, image| {
        const source = stringOf(image, "url") orelse continue;
        if (!isUsable(shortcode) or !Formatted.html.isAllowedPicture(source)) continue;
        // Packs from before the specification may give each image a usage.
        if (!isForEmoticons(image)) continue;
        try images.append(arena, .{ .shortcode = shortcode, .source = source, .body = stringOf(image, "body") });
    }
    if (images.items.len == 0) return null;
    return .{
        .room_id = origin.room_id,
        .state_key = origin.state_key,
        .name = stringOf(about, "display_name") orelse origin.name,
        .images = try images.toOwnedSlice(arena),
    };
}

/// Whether the `usage` of `about` leaves room for emoticons, which one that
/// is absent or empty does.
fn isForEmoticons(about: std.json.Value) bool {
    const usages = switch (fieldOf(about, "usage")) {
        .array => |array| array.items,
        else => return true,
    };
    for (usages) |usage| {
        if (usage == .string and std.mem.eql(u8, usage.string, "emoticon")) return true;
    }
    return usages.len == 0;
}

/// Whether a draft can hold `shortcode` in a line. The grammar allows less,
/// but the specification asks clients to show the malformed ones too.
fn isUsable(shortcode: []const u8) bool {
    if (shortcode.len == 0) return false;
    for (shortcode) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

fn fieldOf(value: std.json.Value, name: []const u8) std.json.Value {
    return switch (value) {
        .object => |object| object.get(name) orelse .null,
        else => .null,
    };
}

/// The string `name` of `value`, or null for none and for an empty one.
fn stringOf(value: std.json.Value, name: []const u8) ?[]const u8 {
    return switch (fieldOf(value, name)) {
        .string => |string| if (string.len != 0) string else null,
        else => null,
    };
}

/// Whether `a` and `b` are one pack, whatever they hold.
pub fn isSame(a: Pack, b: Pack) bool {
    return std.mem.eql(u8, a.room_id, b.room_id) and std.mem.eql(u8, a.state_key, b.state_key);
}

/// Whether `packs` holds the pack that `pack` is.
pub fn isIn(pack: Pack, packs: []const Pack) bool {
    for (packs) |other| if (pack.isSame(other)) return true;
    return false;
}

pub fn eql(a: Pack, b: Pack) bool {
    if (!a.isSame(b) or !std.mem.eql(u8, a.name, b.name) or a.images.len != b.images.len) return false;
    return for (a.images, b.images) |x, y| {
        if (!std.mem.eql(u8, x.shortcode, y.shortcode) or !std.mem.eql(u8, x.source, y.source)) break false;
        if ((x.body == null) != (y.body == null)) break false;
        if (x.body) |body| if (!std.mem.eql(u8, body, y.body.?)) break false;
    } else true;
}

/// A copy whose strings and list `allocator` holds.
pub fn clone(pack: Pack, allocator: Allocator) Allocator.Error!Pack {
    const images = try allocator.dupe(Image, pack.images);
    for (images) |*image| {
        image.shortcode = try allocator.dupe(u8, image.shortcode);
        image.source = try allocator.dupe(u8, image.source);
        if (image.body) |body| image.body = try allocator.dupe(u8, body);
    }
    return .{
        .room_id = try allocator.dupe(u8, pack.room_id),
        .state_key = try allocator.dupe(u8, pack.state_key),
        .name = try allocator.dupe(u8, pack.name),
        .images = images,
    };
}

const testing = std.testing;

fn parseText(arena: Allocator, text: []const u8) !?Pack {
    return parse(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}), .{ .room_id = "!a:b", .state_key = "key", .name = "The room" });
}

test "a pack reads its emoticons, and leaves out what it cannot show" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cats = (try parseText(arena,
        \\{"images":{"cat_nap":{"url":"mxc://example.org/def456","body":"a sleeping cat"},
        \\"cat wave":{"url":"mxc://example.org/abc123","body":"","info":{"w":"no number"}},
        \\"web":{"url":"https://example.org/cat.png"},"none":{},"odd":5,"":{"url":"mxc://example.org/abc"},
        \\"two\nlines":{"url":"mxc://example.org/abc"},"big":{"url":"mxc://example.org/big","usage":["sticker"]}},
        \\"pack":{"display_name":"Cats","usage":["sticker","emoticon"]}}
    )).?;
    try testing.expectEqualStrings("Cats", cats.name);
    try testing.expectEqualStrings("!a:b", cats.room_id);
    try testing.expectEqual(2, cats.images.len);
    try testing.expectEqualStrings("a sleeping cat", cats.images[0].emoticon().alt);
    try testing.expectEqualStrings("cat_nap", cats.images[0].emoticon().title);
    // An image that says nothing of itself goes by its shortcode.
    try testing.expectEqualStrings("cat wave", cats.images[1].emoticon().alt);

    const copy = try cats.clone(arena);
    try testing.expect(copy.eql(cats));
    try testing.expect(copy.isIn(&.{ .{ .name = "Mine", .images = &.{} }, cats }));
    try testing.expect(!copy.isIn(&.{.{ .name = "Mine", .images = &.{} }}));
}

test "a pack with no name goes by its room's, and one of stickers or of nothing is none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const image = "\"images\":{\"a\":{\"url\":\"mxc://a/b\"}}";
    try testing.expectEqualStrings("The room", (try parseText(arena, "{" ++ image ++ ",\"pack\":{\"usage\":[]}}")).?.name);
    try testing.expectEqualStrings("The room", (try parseText(arena, "{" ++ image ++ "}")).?.name);
    const none = [_][]const u8{ "{" ++ image ++ ",\"pack\":{\"usage\":[\"sticker\"]}}", "{}", "{\"images\":[]}", "{\"images\":{}}", "[]", "null" };
    for (none) |text| try testing.expectEqual(null, try parseText(arena, text));
}
