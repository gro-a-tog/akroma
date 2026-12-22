//! An image pack of a room or of the account: a name for custom emoticons,
//! which go into the text of a message, and for stickers, each of which is
//! a message of its own. A pack's strings belong to whoever made it.

const Pack = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Formatted = @import("Formatted.zig");
const Room = @import("Room.zig");
const media = @import("media.zig");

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
    usages: Usages = .full,
    /// The JSON of its `info`, an object, which a sticker's event carries.
    info: []const u8 = "{}",
    /// The size that `info` has it show at, or zero where it says none.
    width: u32 = 0,
    height: u32 = 0,

    /// The picture as a message of its own.
    pub fn sticker(image: Image) Room.Content.Sticker {
        return .{
            .body = image.body orelse image.shortcode,
            .picture = .{ .source = .{ .url = image.source }, .width = image.width, .height = image.height },
            .info = image.info,
        };
    }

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

/// What a message may use an image as.
pub const Usage = enum { emoticon, sticker };
pub const Usages = std.EnumSet(Usage);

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
/// pack has no image. An image with no usable address or usage is left out.
/// The pack holds the strings of `content` and `origin`, and `arena` the
/// rest.
pub fn parse(arena: Allocator, content: std.json.Value, origin: Origin) Allocator.Error!?Pack {
    const about = fieldOf(content, "pack");
    const by_shortcode = switch (fieldOf(content, "images")) {
        .object => |object| object,
        else => return null,
    };
    const usages = usagesOf(about) orelse Usages.full;
    var images: std.ArrayList(Image) = .empty;
    for (by_shortcode.keys(), by_shortcode.values()) |shortcode, image| {
        const source = stringOf(image, "url") orelse continue;
        if (!isUsable(shortcode) or !Formatted.html.isAllowedPicture(source)) continue;
        // Packs from before the specification may give an image a usage,
        // which goes before its pack's.
        const own_usages = usagesOf(image) orelse usages;
        if (own_usages.count() == 0) continue;
        const info = fieldOf(image, "info");
        try images.append(arena, .{
            .shortcode = shortcode,
            .source = source,
            .body = stringOf(image, "body"),
            .usages = own_usages,
            .info = if (info == .object) try std.json.Stringify.valueAlloc(arena, info, .{}) else "{}",
            .width = media.lengthOf(info, "w"),
            .height = media.lengthOf(info, "h"),
        });
    }
    if (images.items.len == 0) return null;
    return .{
        .room_id = origin.room_id,
        .state_key = origin.state_key,
        .name = stringOf(about, "display_name") orelse origin.name,
        .images = try images.toOwnedSlice(arena),
    };
}

/// The usages that `about` names, or null where it names none, which
/// allows every one.
fn usagesOf(about: std.json.Value) ?Usages {
    const names = switch (fieldOf(about, "usage")) {
        .array => |array| array.items,
        else => return null,
    };
    if (names.len == 0) return null;
    var usages: Usages = .empty;
    for (names) |name| {
        if (name != .string) continue;
        if (std.meta.stringToEnum(Usage, name.string)) |usage| usages.insert(usage);
    }
    return usages;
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

/// Whether the pack holds an image for `usage`.
pub fn has(pack: Pack, usage: Usage) bool {
    return for (pack.images) |image| {
        if (image.usages.contains(usage)) break true;
    } else false;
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
        if (!x.usages.eql(y.usages) or !std.mem.eql(u8, x.info, y.info)) break false;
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
        image.info = try allocator.dupe(u8, image.info);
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

test "a pack reads its images, and leaves out what it cannot show" {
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
    try testing.expectEqual(3, cats.images.len);
    try testing.expect(cats.has(.emoticon) and cats.has(.sticker));
    try testing.expectEqualStrings("a sleeping cat", cats.images[0].emoticon().alt);
    try testing.expectEqualStrings("cat_nap", cats.images[0].emoticon().title);
    // An image that says nothing of itself goes by its shortcode.
    try testing.expectEqualStrings("cat wave", cats.images[1].emoticon().alt);

    const copy = try cats.clone(arena);
    try testing.expect(copy.eql(cats));
    try testing.expect(copy.isIn(&.{ .{ .name = "Mine", .images = &.{} }, cats }));
    try testing.expect(!copy.isIn(&.{.{ .name = "Mine", .images = &.{} }}));
}

test "an image is for what it says, or for what its pack says, and a sticker carries its info" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cats = (try parseText(arena,
        \\{"images":{"nap":{"url":"mxc://example.org/nap","body":"a sleeping cat",
        \\"info":{"w":256,"h":192,"mimetype":"image/webp","size":70000}},
        \\"odd":{"url":"mxc://example.org/odd","info":{"w":-5,"h":"tall"}},"bare":{"url":"mxc://example.org/bare","info":5},
        \\"tiny":{"url":"mxc://example.org/tiny","usage":["emoticon","custom"]},"none":{"url":"mxc://example.org/none","usage":["custom"]}},
        \\"pack":{"usage":["sticker"]}}
    )).?;
    try testing.expectEqual(4, cats.images.len);
    for (cats.images[0..3]) |image| try testing.expect(image.usages.eql(.initOne(.sticker)));
    try testing.expect(cats.images[3].usages.eql(.initOne(.emoticon)));

    const nap = cats.images[0].sticker();
    try testing.expectEqualStrings("a sleeping cat", nap.body);
    try testing.expectEqualStrings("mxc://example.org/nap", nap.picture.source.?.url);
    try testing.expectEqualStrings("{\"w\":256,\"h\":192,\"mimetype\":\"image/webp\",\"size\":70000}", nap.info);
    try testing.expectEqual([2]u32{ 256, 192 }, .{ nap.picture.width, nap.picture.height });
    // One that says nothing of itself goes by its shortcode.
    const bare = cats.images[2].sticker();
    try testing.expectEqualStrings("bare", bare.body);
    try testing.expectEqualStrings("{}", bare.info);
    try testing.expectEqual([2]u32{ 0, 0 }, .{ cats.images[1].width, cats.images[1].height });

    const copy = try cats.clone(arena);
    try testing.expect(copy.eql(cats));
    var changed = cats.images[0..1].*;
    changed[0].info = "{}";
    try testing.expect(!eql(.{ .name = "", .images = cats.images[0..1] }, .{ .name = "", .images = &changed }));
}

test "a pack with no name goes by its room's, and one of nothing or of no known usage is none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const image = "\"images\":{\"a\":{\"url\":\"mxc://a/b\"}}";
    try testing.expectEqualStrings("The room", (try parseText(arena, "{" ++ image ++ ",\"pack\":{\"usage\":[]}}")).?.name);
    try testing.expectEqualStrings("The room", (try parseText(arena, "{" ++ image ++ "}")).?.name);
    const none = [_][]const u8{ "{" ++ image ++ ",\"pack\":{\"usage\":[\"custom\"]}}", "{}", "{\"images\":[]}", "{\"images\":{}}", "[]", "null" };
    for (none) |text| try testing.expectEqual(null, try parseText(arena, text));
}
