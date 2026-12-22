//! An image pack of a room or of the account: a name for custom emoticons,
//! which go into the text of a message, and for stickers, each of which is
//! a message of its own. A pack's strings belong to whoever made it.

const Pack = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Formatted = @import("Formatted.zig");
const Room = @import("Room.zig");
const media = @import("media.zig");

place: Place = .{},
name: []const u8,
/// Whether the pack gives itself its name. One that does not goes by its
/// room's.
is_named: bool = true,
/// What the pack says its images are for, which an image may overrule.
usages: Usages = .full,
images: []const Image,

/// Where a pack is, which tells it from every other.
pub const Place = struct {
    /// The room whose state holds it, or empty for the account's own.
    room_id: []const u8 = "",
    /// The state key of its event, which tells the packs of one room apart.
    state_key: []const u8 = "",
    event: Event = .image_pack,

    /// Whether `a` and `b` are one pack. The account data that names packs
    /// says nothing of their events, so neither does this.
    pub fn isSame(a: Place, b: Place) bool {
        return std.mem.eql(u8, a.room_id, b.room_id) and std.mem.eql(u8, a.state_key, b.state_key);
    }

    /// A copy whose strings `allocator` holds.
    pub fn clone(place: Place, allocator: Allocator) Allocator.Error!Place {
        return .{
            .room_id = try allocator.dupe(u8, place.room_id),
            .state_key = try allocator.dupe(u8, place.state_key),
            .event = place.event,
        };
    }
};

/// The event that holds a pack: the specification's, or one of those that
/// its proposal gave clients before, in a room and in the account data.
pub const Event = enum {
    image_pack,
    room_emotes,
    user_emotes,

    /// The event's type.
    pub fn name(event: Event) []const u8 {
        return switch (event) {
            .image_pack => "m.room.image_pack",
            .room_emotes => "im.ponies.room_emotes",
            .user_emotes => "im.ponies.user_emotes",
        };
    }
};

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

/// What the content of a pack does not say of it.
pub const Origin = struct {
    place: Place = .{},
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
    const own_name = stringOf(about, "display_name");
    return .{
        .place = origin.place,
        .name = own_name orelse origin.name,
        .is_named = own_name != null,
        .usages = usages,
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

/// Whether `packs` holds the pack that `pack` is, whatever it holds.
pub fn isIn(pack: Pack, packs: []const Pack) bool {
    return find(packs, pack.place) != null;
}

/// The pack of `packs` at `place`, or null for none.
pub fn find(packs: []const Pack, place: Place) ?*const Pack {
    return for (packs) |*pack| {
        if (pack.place.isSame(place)) break pack;
    } else null;
}

pub fn eql(a: Pack, b: Pack) bool {
    if (!a.place.isSame(b.place) or !std.mem.eql(u8, a.name, b.name) or a.images.len != b.images.len) return false;
    if (a.place.event != b.place.event or a.is_named != b.is_named or !a.usages.eql(b.usages)) return false;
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
        .place = try pack.place.clone(allocator),
        .name = try allocator.dupe(u8, pack.name),
        .is_named = pack.is_named,
        .usages = pack.usages,
        .images = images,
    };
}

/// The most bytes the specification lets a shortcode have.
pub const shortcode_max = 100;

/// Whether `text` follows the specification's grammar of shortcodes, which
/// a client holds the packs it makes to.
pub fn isShortcode(text: []const u8) bool {
    if (text.len == 0 or text.len > shortcode_max) return false;
    return for (text) |c| {
        if (!isShortcodeByte(c)) break false;
    } else true;
}

fn isShortcodeByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

/// Writes a shortcode for the file `name` into `buffer`: its name without
/// the extension, with an underscore for each run of other bytes.
pub fn shortcodeOf(buffer: *[shortcode_max]u8, name: []const u8) []const u8 {
    var len: usize = 0;
    for (std.Io.Dir.path.stem(name)) |c| {
        if (len == buffer.len) break;
        const is_kept = isShortcodeByte(c);
        if (!is_kept and (len == 0 or buffer[len - 1] == '_')) continue;
        buffer[len] = if (is_kept) c else '_';
        len += 1;
    }
    const code = std.mem.trim(u8, buffer[0..len], "_");
    return if (code.len != 0) code else "picture";
}

/// What the user changes of a pack. The rest stays: what this client does
/// not know of, and what another device wrote since.
pub const Edit = struct {
    /// The pack's name, empty for that of its room, or null for the one it
    /// has.
    name: ?[]const u8 = null,
    /// What its images are for, or null for what it says now.
    usages: ?Usages = null,
    changes: []const Change = &.{},

    pub const Change = union(enum) {
        add: Added,
        edit: struct { was: []const u8, shortcode: []const u8, body: ?[]const u8 },
        /// Takes the image of this shortcode away.
        remove: []const u8,
    };

    pub const Added = struct {
        /// The number the editor gave the picture, which tells it apart from
        /// others while its shortcode changes.
        serial: u32,
        shortcode: []const u8,
        body: ?[]const u8 = null,
        picture: union(enum) {
            /// The path of a file that the server does not hold yet.
            local: []const u8,
            uploaded: Uploaded,
        },
    };

    /// A picture that the server holds: its `mxc://` URI, and the JSON of
    /// its `info`.
    pub const Uploaded = struct { url: []const u8, info: []const u8 };

    pub const ApplyError = Allocator.Error || error{
        /// The pack has another image of a shortcode the edit gives.
        ShortcodeTaken,
    };

    /// The content of the pack `content`, or of a new one where that is no
    /// object, once the edit changed it. Every picture it adds must be
    /// uploaded. `arena` holds what is new, and the result keeps the strings
    /// of `content` and of the edit.
    pub fn apply(edit: Edit, arena: Allocator, content: std.json.Value) ApplyError!std.json.Value {
        var pack = objectOf(fieldOf(content, "pack"));
        pack = try pack.clone(arena);
        if (edit.name) |name| {
            if (name.len != 0) try pack.put(arena, "display_name", .{ .string = name }) else _ = pack.orderedRemove("display_name");
        }
        if (edit.usages) |usages| {
            if (usages.eql(.full)) {
                _ = pack.orderedRemove("usage");
            } else {
                var names: std.json.Array = .empty;
                var it = usages.iterator();
                while (it.next()) |usage| try names.append(arena, .{ .string = @tagName(usage) });
                try pack.put(arena, "usage", .{ .array = names });
            }
        }

        const old = objectOf(fieldOf(content, "images"));
        var images: std.json.ObjectMap = .empty;
        try images.ensureTotalCapacity(arena, old.count() + edit.changes.len);
        for (old.keys(), old.values()) |shortcode, image| {
            const change = edit.find(shortcode);
            if (change) |found| if (found == .remove) continue;
            var fields = image;
            if (fields == .object) {
                fields.object = try fields.object.clone(arena);
                // The user chose for the whole pack, so what an image said
                // of itself goes.
                if (edit.usages != null) _ = fields.object.orderedRemove("usage");
                if (change) |found| try setBody(arena, &fields.object, found.edit.body);
            }
            const kept = if (change) |found| found.edit.shortcode else shortcode;
            const slot = images.getOrPutAssumeCapacity(kept);
            if (slot.found_existing) return error.ShortcodeTaken;
            slot.value_ptr.* = fields;
        }
        for (edit.changes) |change| {
            const added = if (change == .add) change.add else continue;
            const picture = added.picture.uploaded;
            const slot = images.getOrPutAssumeCapacity(added.shortcode);
            if (slot.found_existing) {
                // One that is there already came with a try whose answer
                // was lost.
                const url = stringOf(slot.value_ptr.*, "url") orelse return error.ShortcodeTaken;
                if (!std.mem.eql(u8, url, picture.url)) return error.ShortcodeTaken;
            }
            var fields: std.json.ObjectMap = .empty;
            try fields.put(arena, "url", .{ .string = picture.url });
            try setBody(arena, &fields, added.body);
            const info = std.json.parseFromSliceLeaky(std.json.Value, arena, picture.info, .{}) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => .null,
            };
            if (info == .object) try fields.put(arena, "info", info);
            slot.value_ptr.* = .{ .object = fields };
        }

        var changed = try objectOf(content).clone(arena);
        try changed.put(arena, "images", .{ .object = images });
        if (pack.count() != 0) try changed.put(arena, "pack", .{ .object = pack }) else _ = changed.orderedRemove("pack");
        return .{ .object = changed };
    }

    /// The change to the image that has `shortcode`, or null for none.
    fn find(edit: Edit, shortcode: []const u8) ?Change {
        return for (edit.changes) |change| {
            const was = switch (change) {
                .add => continue,
                .edit => |changed| changed.was,
                .remove => |removed| removed,
            };
            if (std.mem.eql(u8, was, shortcode)) break change;
        } else null;
    }

    fn setBody(arena: Allocator, fields: *std.json.ObjectMap, body: ?[]const u8) Allocator.Error!void {
        if (body) |words| try fields.put(arena, "body", .{ .string = words }) else _ = fields.orderedRemove("body");
    }

    /// A copy whose strings and list `allocator` holds.
    pub fn clone(edit: Edit, allocator: Allocator) Allocator.Error!Edit {
        const changes = try allocator.dupe(Change, edit.changes);
        for (changes) |*change| switch (change.*) {
            .add => |*added| {
                added.shortcode = try allocator.dupe(u8, added.shortcode);
                if (added.body) |body| added.body = try allocator.dupe(u8, body);
                switch (added.picture) {
                    .local => |*path| path.* = try allocator.dupe(u8, path.*),
                    .uploaded => |*picture| picture.* = .{ .url = try allocator.dupe(u8, picture.url), .info = try allocator.dupe(u8, picture.info) },
                }
            },
            .edit => |*changed| {
                changed.was = try allocator.dupe(u8, changed.was);
                changed.shortcode = try allocator.dupe(u8, changed.shortcode);
                if (changed.body) |body| changed.body = try allocator.dupe(u8, body);
            },
            .remove => |*shortcode| shortcode.* = try allocator.dupe(u8, shortcode.*),
        };
        return .{
            .name = if (edit.name) |name| try allocator.dupe(u8, name) else null,
            .usages = edit.usages,
            .changes = changes,
        };
    }
};

/// Why a pack was not changed.
pub const Failure = enum {
    /// The homeserver refused, as `M_FORBIDDEN`: the account's power level
    /// in the room is too low.
    refused,
    /// The pack no longer fits in one event.
    too_large,
    /// Another device gave the pack an image of the same name.
    shortcode_taken,
    /// The picture is gone from this machine, or does not decode.
    picture_unreadable,
    /// The homeserver takes no file as large as the picture.
    picture_too_large,
    /// The homeserver failed, asked the client to wait, or did not answer.
    unavailable,

    /// What the editor says.
    pub fn message(failure: Failure) []const u8 {
        return switch (failure) {
            .refused => "You may no longer change the packs of this room.",
            .too_large => "The homeserver takes no pack this large. Put some of the pictures in another one.",
            .shortcode_taken => "Another device just added a picture with one of these names. Give yours another.",
            .picture_unreadable => "One of the pictures does not open. Take it away, or choose it again.",
            .picture_too_large => "The homeserver takes no picture this large. Take it away, or choose a smaller one.",
            .unavailable => "The homeserver cannot do this now. Try again later.",
        };
    }
};

fn objectOf(value: std.json.Value) std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => .empty,
    };
}

const testing = std.testing;

fn parseText(arena: Allocator, text: []const u8) !?Pack {
    return parse(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}), .{ .place = .{ .room_id = "!a:b", .state_key = "key" }, .name = "The room" });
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
    try testing.expectEqualStrings("!a:b", cats.place.room_id);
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

test "a shortcode follows the grammar, and one is made of a file's name" {
    for ([_][]const u8{ "a", "cat_wave", "Cat-2" }) |good| try testing.expect(isShortcode(good));
    for ([_][]const u8{ "", "cat wave", "cat:", "a/b", "chat·", &@as([101]u8, @splat('a')) }) |bad| try testing.expect(!isShortcode(bad));
    var buffer: [shortcode_max]u8 = undefined;
    for ([_][2][]const u8{
        .{ "cat wave.png", "cat_wave" },
        .{ "Screenshot 2026-12-22 (1).png", "Screenshot_2026-12-22_1" },
        .{ "猫.webp", "picture" },
        .{ " __cat.final.gif", "cat_final" },
        .{ &@as([140]u8, @splat('b')), &@as([100]u8, @splat('b')) },
    }) |case| {
        const code = shortcodeOf(&buffer, case[0]);
        try testing.expectEqualStrings(case[1], code);
        try testing.expect(isShortcode(code));
    }
}

fn expectApplied(arena: Allocator, expected: []const u8, edit: Edit, before: []const u8) !void {
    const content = try std.json.parseFromSliceLeaky(std.json.Value, arena, before, .{});
    const after = try edit.apply(arena, content);
    try testing.expectEqualStrings(expected, try std.json.Stringify.valueAlloc(arena, after, .{}));
}

test "an edit changes what it names, and keeps the rest of the pack" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cats =
        \\{"images":{"nap":{"url":"mxc://x/nap","body":"a sleeping cat","custom":1},"wave":{"url":"mxc://x/wave","usage":["sticker"]},"sit":{"url":"mxc://x/sit"}},"pack":{"display_name":"Cats","attribution":"Ada","avatar_url":"mxc://x/nap"},"other":true}
    ;
    // Images keep their order, and two may swap their names.
    try expectApplied(arena,
        \\{"images":{"wave":{"url":"mxc://x/nap","body":"a cat","custom":1},"nap":{"url":"mxc://x/wave","usage":["sticker"]},"new":{"url":"mxc://x/new","body":"a new cat","info":{"w":8,"h":9}}},"pack":{"display_name":"My cats","attribution":"Ada","avatar_url":"mxc://x/nap"},"other":true}
    , .{ .name = "My cats", .changes = &.{
        .{ .edit = .{ .was = "nap", .shortcode = "wave", .body = "a cat" } },
        .{ .edit = .{ .was = "wave", .shortcode = "nap", .body = null } },
        .{ .remove = "sit" },
        .{ .remove = "gone already" },
        .{ .add = .{ .serial = 1, .shortcode = "new", .body = "a new cat", .picture = .{ .uploaded = .{ .url = "mxc://x/new", .info = "{\"w\":8,\"h\":9}" } } } },
    } }, cats);
    // What the whole pack is for goes before what an image said.
    try expectApplied(arena,
        \\{"images":{"wave":{"url":"mxc://x/wave"}},"pack":{"display_name":"Cats","usage":["emoticon"]}}
    , .{ .usages = .initOne(.emoticon) },
        \\{"images":{"wave":{"url":"mxc://x/wave","usage":["sticker"]}},"pack":{"display_name":"Cats"}}
    );
    try expectApplied(arena, "{\"images\":{}}", .{ .name = "", .usages = .full },
        \\{"images":{},"pack":{"display_name":"Cats","usage":["emoticon"]}}
    );
    // A new pack, whose state event is not there or was emptied.
    const first: Edit = .{ .name = "Mine", .usages = .initOne(.sticker), .changes = &.{
        .{ .add = .{ .serial = 0, .shortcode = "a", .picture = .{ .uploaded = .{ .url = "mxc://x/a", .info = "{}" } } } },
    } };
    const mine = "{\"images\":{\"a\":{\"url\":\"mxc://x/a\",\"info\":{}}},\"pack\":{\"display_name\":\"Mine\",\"usage\":[\"sticker\"]}}";
    try expectApplied(arena, mine, first, "null");
    try expectApplied(arena, mine, first, "{}");
    // The same again, after an answer that was lost.
    try expectApplied(arena, mine, first, mine);
}

test "an edit that gives an image the name of another one fails" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"images\":{\"a\":{\"url\":\"mxc://x/a\"},\"b\":{\"url\":\"mxc://x/b\"}}}", .{});
    for ([_]Edit.Change{
        .{ .edit = .{ .was = "a", .shortcode = "b", .body = null } },
        .{ .edit = .{ .was = "b", .shortcode = "a", .body = null } },
        .{ .add = .{ .serial = 0, .shortcode = "a", .picture = .{ .uploaded = .{ .url = "mxc://x/c", .info = "{}" } } } },
    }) |change| {
        const edit: Edit = .{ .changes = &.{change} };
        try testing.expectError(error.ShortcodeTaken, edit.apply(arena, content));
        const copy = try edit.clone(arena);
        try testing.expectError(error.ShortcodeTaken, copy.apply(arena, content));
    }
}
