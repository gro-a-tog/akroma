//! The files that messages carry and the avatars of rooms and people: where
//! each is on the server, what its message says of it, and the cache of
//! what the views fetched. An encrypted file's key travels in its message
//! ("Sending encrypted attachments" in the specification).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Cache = @import("media/Cache.zig");
pub const Directory = @import("media/Directory.zig");
pub const sniff = @import("media/sniff.zig");
pub const Outgoing = @import("media/Outgoing.zig");

/// Where a file is on the server.
pub const Source = union(enum) {
    /// The `mxc://` URI of a file in the clear.
    url: []const u8,
    /// The JSON of an `EncryptedFile`, as a message carries it in `file` or
    /// `thumbnail_file`, with the key that decrypts the file.
    encrypted: []const u8,
    /// The path of a file on this machine, which the account is sending
    /// and the server does not hold yet.
    local: []const u8,

    /// The string that names the file, which the cache keys it by.
    pub fn name(source: Source) []const u8 {
        return switch (source) {
            inline else => |named| named,
        };
    }

    pub fn eql(a: Source, b: Source) bool {
        return std.meta.activeTag(a) == std.meta.activeTag(b) and std.mem.eql(u8, a.name(), b.name());
    }

    /// A copy whose string lives in `allocator`.
    pub fn clone(source: Source, allocator: Allocator) Allocator.Error!Source {
        return switch (source) {
            inline else => |named, tag| @unionInit(Source, @tagName(tag), try allocator.dupe(u8, named)),
        };
    }
};

/// The file a message carries, as its content and its `info` say: the
/// content of `m.file`, `m.image`, `m.video` and `m.audio`.
pub const Attachment = struct {
    source: Source,
    /// The file's name: its `filename`, or its `body` when it has none.
    name: []const u8,
    /// The `body` when the message has a `filename` too, which makes the
    /// body a caption (the specification's media captions, v1.10).
    caption: ?[]const u8 = null,
    /// `info.mimetype`
    content_type: ?[]const u8 = null,
    /// `info.size`, in bytes.
    size: ?u64 = null,
    /// `info.w` and `info.h`, in pixels, of a picture or a video.
    width: ?u32 = null,
    height: ?u32 = null,
    /// `info.duration`, in milliseconds, of a video or a sound.
    duration_ms: ?u64 = null,
    /// A picture of the file that the message names beside it.
    thumbnail: ?Thumbnail = null,

    /// The size the file shows at, as wide as `max_width` at most, with
    /// its proportions, or null when the message gives no size.
    pub fn shownSize(attachment: Attachment, max_width: f32) ?[2]f32 {
        const width = attachment.width orelse return null;
        const height = attachment.height orelse return null;
        if (width == 0 or height == 0) return null;
        return fitWidth(width, height, max_width);
    }

    /// A copy whose strings live in `allocator`.
    pub fn clone(attachment: Attachment, allocator: Allocator) Allocator.Error!Attachment {
        var copy = attachment;
        copy.source = try attachment.source.clone(allocator);
        copy.name = try allocator.dupe(u8, attachment.name);
        copy.caption = try dupeOptional(allocator, attachment.caption);
        copy.content_type = try dupeOptional(allocator, attachment.content_type);
        if (attachment.thumbnail) |thumbnail| copy.thumbnail = .{
            .bytes = try allocator.dupe(u8, thumbnail.bytes),
            .source = try thumbnail.source.clone(allocator),
            .width = thumbnail.width,
            .height = thumbnail.height,
            .content_type = try dupeOptional(allocator, thumbnail.content_type),
        };
        return copy;
    }

    /// The picture of the file a timeline shows small: its thumbnail, or
    /// the file itself.
    pub fn preview(attachment: Attachment) Source {
        if (attachment.thumbnail) |thumbnail| return thumbnail.source;
        return attachment.source;
    }
};

fn dupeOptional(allocator: Allocator, string: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (string) |s| try allocator.dupe(u8, s) else null;
}

/// A picture of a file, which a message names in `thumbnail_url` or
/// `thumbnail_file`, with `thumbnail_info`.
pub const Thumbnail = struct {
    /// The picture itself, when this client made it for a file the account
    /// sends, as `Room.Picture.bytes` holds one; `source` is then the file.
    bytes: []const u8 = "",
    source: Source,
    width: ?u32 = null,
    height: ?u32 = null,
    content_type: ?[]const u8 = null,
};

/// A hasher for `std.Io.Reader.Hashed` and `std.Io.Writer.Hashed` that
/// counts the bytes that pass and reports the count to
/// `context.progress(count)`, so that a transfer can show its progress.
pub fn Counter(comptime Context: type) type {
    return struct {
        count: u64 = 0,
        context: Context,

        pub fn update(counter: *@This(), bytes: []const u8) void {
            if (bytes.len == 0) return;
            counter.count += bytes.len;
            counter.context.progress(counter.count);
        }
    };
}

test Counter {
    const Last = struct {
        seen: *u64,
        fn progress(last: @This(), count: u64) void {
            last.seen.* = count;
        }
    };
    var seen: u64 = 0;
    var input: std.Io.Reader = .fixed("twelve bytes");
    var buffer: [4]u8 = undefined;
    var counted: std.Io.Reader.Hashed(Counter(Last)) = .init(&input, .{ .context = .{ .seen = &seen } }, &buffer);
    var out: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    _ = try counted.reader.streamRemaining(&w);
    try std.testing.expectEqual(12, seen);
}

/// The number of pixels that `name` of `info`, an event's `info`, gives, or
/// zero when it gives none.
pub fn lengthOf(info: std.json.Value, name: []const u8) u32 {
    const object = switch (info) {
        .object => |object| object,
        else => return 0,
    };
    return switch (object.get(name) orelse .null) {
        .integer => |length| std.math.cast(u32, length) orelse 0,
        else => 0,
    };
}

/// `width` by `height` made as wide as `max_width` at most, with its
/// proportions.
pub fn fitWidth(width: u32, height: u32, max_width: f32) [2]f32 {
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const shown = @min(w, max_width);
    return .{ shown, @round(shown * h / w) };
}

test fitWidth {
    try std.testing.expectEqual([2]f32{ 320, 240 }, fitWidth(1600, 1200, 320));
    try std.testing.expectEqual([2]f32{ 100, 50 }, fitWidth(100, 50, 320));
}

/// `width` by `height` made as large as fits within `bounds`, its width
/// and its height, with its proportions, and never larger than it is.
pub fn fitWithin(width: u32, height: u32, bounds: [2]f32) [2]f32 {
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const scale = @min(1, bounds[0] / w, bounds[1] / h);
    return .{ @round(w * scale), @round(h * scale) };
}

test fitWithin {
    try std.testing.expectEqual([2]f32{ 480, 270 }, fitWithin(1920, 1080, .{ 480, 360 }));
    try std.testing.expectEqual([2]f32{ 203, 360 }, fitWithin(1080, 1920, .{ 480, 360 }));
    try std.testing.expectEqual([2]f32{ 320, 240 }, fitWithin(320, 240, .{ 480, 360 }));
}

test {
    _ = Cache;
    _ = Directory;
    _ = sniff;
    _ = Outgoing;
}
