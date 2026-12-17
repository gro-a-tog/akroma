//! The content of a message that carries a file, `m.image`, `m.file`,
//! `m.video` and `m.audio`, read into what the model shows, and the same
//! content written from an upload's answer for the client's own message.
//!
//! A file in the clear is named by `url`, and one in an encrypted room by
//! `file`, an `EncryptedFile` whose JSON the model keeps whole, so that the
//! fetcher reads its key when a view asks for the file. Its thumbnail is
//! named the same way by `info.thumbnail_url` and `info.thumbnail_file`.
//! The specification's "m.image" and its kin say what each field holds.
//!
//! The JSON is read with std.json into a struct of the fields the client
//! reads, as the worker reads every other content (`Worker.readJson`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const media = @import("../media.zig");
const Room = @import("../Room.zig");

/// The fields of a file's message that the client reads.
const Content = struct {
    body: ?[]const u8 = null,
    filename: ?[]const u8 = null,
    url: ?[]const u8 = null,
    file: ?std.json.Value = null,
    info: ?Info = null,

    const Info = struct {
        mimetype: ?[]const u8 = null,
        size: ?u64 = null,
        w: ?u32 = null,
        h: ?u32 = null,
        duration: ?u64 = null,
        thumbnail_url: ?[]const u8 = null,
        thumbnail_file: ?std.json.Value = null,
        thumbnail_info: ?ThumbnailInfo = null,
    };

    const ThumbnailInfo = struct {
        mimetype: ?[]const u8 = null,
        w: ?u32 = null,
        h: ?u32 = null,
    };
};

/// What the model shows of `json`, the content of a message of `msgtype`,
/// with its strings in `arena`, or null when it is no file the client
/// shows, or names no file.
pub fn read(arena: Allocator, msgtype: []const u8, json: []const u8) Allocator.Error!?Room.Content {
    const kind: enum { image, file, video, audio } = if (std.mem.eql(u8, msgtype, "m.image"))
        .image
    else if (std.mem.eql(u8, msgtype, "m.file"))
        .file
    else if (std.mem.eql(u8, msgtype, "m.video"))
        .video
    else if (std.mem.eql(u8, msgtype, "m.audio"))
        .audio
    else
        return null;
    const content = std.json.parseFromSliceLeaky(Content, arena, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const source = try sourceOf(arena, content.url, content.file) orelse return null;
    const body = content.body orelse "";
    const info = content.info orelse Content.Info{};
    var attachment: media.Attachment = .{
        .source = source,
        // A message with a `filename` has a caption in its `body`, unless
        // the body is the name again.
        .name = content.filename orelse body,
        .caption = if (content.filename) |name| (if (body.len != 0 and !std.mem.eql(u8, body, name)) body else null) else null,
        .content_type = info.mimetype,
        .size = info.size,
        .width = info.w,
        .height = info.h,
        .duration_ms = info.duration,
    };
    if (try sourceOf(arena, info.thumbnail_url, info.thumbnail_file)) |thumbnail| {
        const thumbnail_info = info.thumbnail_info orelse Content.ThumbnailInfo{};
        attachment.thumbnail = .{
            .source = thumbnail,
            .width = thumbnail_info.w,
            .height = thumbnail_info.h,
            .content_type = thumbnail_info.mimetype,
        };
    }
    return switch (kind) {
        .image => .{ .image = .{
            .caption = attachment.caption,
            .picture = pictureOf(attachment),
            .file = attachment,
        } },
        .file => .{ .file = attachment },
        .video => .{ .video = attachment },
        .audio => .{ .audio = attachment },
    };
}

/// The picture of an image's message that the timeline shows: its
/// thumbnail, at the thumbnail's size, or the file, at its own.
pub fn pictureOf(attachment: media.Attachment) Room.Picture {
    return .{
        .source = attachment.preview(),
        .width = attachment.width orelse 0,
        .height = attachment.height orelse 0,
    };
}

/// The source that `url` or `file` names, `file` first, as matrix-sdk's
/// `readEventMedia` takes an encrypted file over a URL beside it, which a
/// server could have added.
fn sourceOf(arena: Allocator, url: ?[]const u8, file: ?std.json.Value) Allocator.Error!?media.Source {
    if (file) |value| if (value == .object) {
        return .{ .encrypted = try std.json.Stringify.valueAlloc(arena, value, .{}) };
    };
    const named = url orelse return null;
    if (!std.mem.startsWith(u8, named, "mxc://")) return null;
    return .{ .url = named };
}

const testing = std.testing;

test "a picture in the clear names its thumbnail, and a caption beside its name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const content = (try read(arena_state.allocator(), "m.image",
        \\{"msgtype":"m.image","body":"The lake at dawn","filename":"lake.jpg","url":"mxc://example.org/lake",
        \\"info":{"mimetype":"image/jpeg","size":123456,"w":1600,"h":1200,
        \\"thumbnail_url":"mxc://example.org/lake-small","thumbnail_info":{"mimetype":"image/png","w":800,"h":600}}}
    )).?;
    const image = content.image;
    try testing.expectEqualStrings("The lake at dawn", image.caption.?);
    try testing.expectEqualStrings("lake.jpg", image.file.?.name);
    try testing.expectEqualStrings("mxc://example.org/lake-small", image.picture.source.?.url);
    try testing.expectEqual(1600, image.picture.width);
    try testing.expectEqual(123456, image.file.?.size.?);
}

test "an encrypted video keeps the JSON of its file, and a message with no file is no file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = (try read(arena, "m.video",
        \\{"msgtype":"m.video","body":"clip.webm","file":{"v":"v2","url":"mxc://example.org/clip","iv":"AAAAAAAAAAAAAAAAAAAAAA"},
        \\"info":{"duration":5000}}
    )).?;
    const video = content.video;
    try testing.expectEqualStrings("clip.webm", video.name);
    try testing.expectEqual(null, video.caption);
    try testing.expectEqual(5000, video.duration_ms.?);
    try testing.expect(std.mem.find(u8, video.source.encrypted, "\"url\":\"mxc://example.org/clip\"") != null);
    try testing.expectEqual(null, try read(arena, "m.file", "{\"msgtype\":\"m.file\",\"body\":\"lost.txt\"}"));
    try testing.expectEqual(null, try read(arena, "m.text", "{\"msgtype\":\"m.text\",\"body\":\"hi\"}"));
}
