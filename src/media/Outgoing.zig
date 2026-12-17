//! A file the user sends, read before it uploads for what its message says
//! of it, as the specification's `info` and `thumbnail_info` hold it: its
//! type and size, the size of a picture or a video, how long a video or a
//! sound lasts, and a picture of it, as Element and Fractal send one.
//!
//! A picture larger than `thumbnail_max` gets a thumbnail of that size, and
//! a smaller one needs none, since it shows whole. A video gets its first
//! picture, which zui's video file decodes, made as small. The thumbnail is
//! a PNG, which `zui.image.encodePng` writes, since zui encodes no other
//! format.
//!
//! Its shape follows std/Io/File.zig's `Stat`: a value that a function of
//! the file fills, here with `read`, and `deinit` for what it owns.

const Outgoing = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const zui = @import("zui");
const sniff = @import("sniff.zig");

/// The file's name, the last part of its path.
name: []const u8,
type: sniff.Type,
size: u64,
width: ?u32 = null,
height: ?u32 = null,
duration_ms: ?u64 = null,
/// A PNG of the file, which the caller frees with `deinit`.
thumbnail: ?Thumbnail = null,

pub const Thumbnail = struct {
    bytes: []u8,
    width: u32,
    height: u32,
};

/// The largest thumbnail, as Element makes it.
pub const thumbnail_max: [2]u32 = .{ 800, 600 };

/// The largest picture `read` decodes for its size and thumbnail: a
/// larger file goes with its type and size alone.
pub const picture_max = 64 * 1024 * 1024;

/// Reads what a message says of the file at `path`. The name is a slice of
/// `path`. A picture or a video that does not decode goes as a file.
pub fn read(gpa: Allocator, io: Io, path: []const u8) !Outgoing {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    var buffer: [64]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const head = reader.interface.peek(@min(buffer.len, size)) catch &.{};
    const name = Io.Dir.path.basename(path);
    var outgoing: Outgoing = .{ .name = name, .type = sniff.typeOf(head, name), .size = size };
    switch (outgoing.type.kind) {
        .image => readPicture(gpa, io, path, size, &outgoing) catch |err| {
            std.log.scoped(.media).info("{s} does not decode, and goes as a file: {t}", .{ name, err });
            outgoing.type.kind = .file;
        },
        .video, .audio => if (comptime zui.video.has_files) readVideo(gpa, io, path, &outgoing) catch |err| {
            std.log.scoped(.media).info("{s} does not open, and goes as a file: {t}", .{ name, err });
            outgoing.type.kind = .file;
        },
        .file => {},
    }
    return outgoing;
}

pub fn deinit(outgoing: *Outgoing, gpa: Allocator) void {
    if (outgoing.thumbnail) |thumbnail| gpa.free(thumbnail.bytes);
    outgoing.* = undefined;
}

fn readPicture(gpa: Allocator, io: Io, path: []const u8, size: u64, outgoing: *Outgoing) !void {
    if (size > picture_max) return error.FileTooBig;
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(picture_max));
    defer gpa.free(bytes);
    var picture = try zui.image.decode(gpa, bytes);
    defer picture.deinit(gpa);
    outgoing.width = picture.width;
    outgoing.height = picture.height;
    if (picture.width <= thumbnail_max[0] and picture.height <= thumbnail_max[1]) return;
    outgoing.thumbnail = try thumbnailOf(gpa, picture.pixels, picture.width, picture.height);
}

fn readVideo(gpa: Allocator, io: Io, path: []const u8, outgoing: *Outgoing) !void {
    const Player = zui.video.Player;
    // With a format of sound, a file with only sound opens too.
    var file = try Player.File.openPath(gpa, io, .cwd(), path, .{ .decodes_on_gpu = false, .sound = .{} });
    defer file.deinit(gpa);
    const info = file.info();
    if (info.duration) |duration| outgoing.duration_ms = @intCast(@max(0, duration.toMilliseconds()));
    if (info.width == 0 or info.height == 0) {
        outgoing.type.kind = .audio;
        return;
    }
    const shown = info.shownSize();
    const is_turned = info.turns % 2 == 1;
    outgoing.width = if (is_turned) shown[1] else shown[0];
    outgoing.height = if (is_turned) shown[0] else shown[1];
    const target: Player.Target = .{ .format = .rgba };
    try file.begin(gpa, target);
    var picture: Player.Picture = .{};
    defer picture.deinit(gpa);
    if (!try file.next(gpa, &picture, target)) return;
    if (picture.format != .rgba) return;
    outgoing.thumbnail = try thumbnailOf(gpa, picture.bytes, picture.width, picture.height);
}

/// A PNG of `rgba`, made as small as `thumbnail_max` holds with its
/// proportions.
fn thumbnailOf(gpa: Allocator, rgba: []const u8, width: u32, height: u32) !Thumbnail {
    const scale = @min(1, @min(
        @as(f32, @floatFromInt(thumbnail_max[0])) / @as(f32, @floatFromInt(width)),
        @as(f32, @floatFromInt(thumbnail_max[1])) / @as(f32, @floatFromInt(height)),
    ));
    const small_width: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(width)) * scale))));
    const small_height: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(height)) * scale))));
    const small = try shrink(gpa, rgba, width, height, small_width, small_height);
    defer gpa.free(small);
    return .{ .bytes = try zui.image.encodePng(gpa, small_width, small_height, small), .width = small_width, .height = small_height };
}

/// `rgba`, `width` by `height`, made `to_width` by `to_height`, no larger,
/// each texel the mean of those it covers.
fn shrink(gpa: Allocator, rgba: []const u8, width: u32, height: u32, to_width: u32, to_height: u32) Allocator.Error![]u8 {
    const out = try gpa.alloc(u8, @as(usize, to_width) * to_height * 4);
    for (0..to_height) |y| {
        const y0 = y * height / to_height;
        const y1 = @max(y0 + 1, (y + 1) * height / to_height);
        for (0..to_width) |x| {
            const x0 = x * width / to_width;
            const x1 = @max(x0 + 1, (x + 1) * width / to_width);
            var sum: [4]u64 = @splat(0);
            for (y0..y1) |sy| {
                const row = rgba[sy * width * 4 ..];
                for (x0..x1) |sx| {
                    for (&sum, row[sx * 4 ..][0..4]) |*channel, value| channel.* += value;
                }
            }
            const count = (y1 - y0) * (x1 - x0);
            const texel = out[(y * to_width + x) * 4 ..][0..4];
            for (texel, sum) |*channel, total| channel.* = @intCast(total / count);
        }
    }
    return out;
}

test shrink {
    // Two texels, black and white, make one grey.
    const small = try shrink(std.testing.allocator, &.{ 0, 0, 0, 255, 255, 255, 255, 255 }, 2, 1, 1, 1);
    defer std.testing.allocator.free(small);
    try std.testing.expectEqualSlices(u8, &.{ 127, 127, 127, 255 }, small);
}

test "a large picture gets a thumbnail of the largest size, and a text file goes as a file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pixels = try gpa.alloc(u8, 1600 * 900 * 4);
    defer gpa.free(pixels);
    @memset(pixels, 200);
    const png = try zui.image.encodePng(gpa, 1600, 900, pixels);
    defer gpa.free(png);
    try tmp.dir.writeFile(io, .{ .sub_path = "wide.png", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "hello" });
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];

    const wide_path = try Io.Dir.path.join(gpa, &.{ dir_path, "wide.png" });
    defer gpa.free(wide_path);
    var wide = try read(gpa, io, wide_path);
    defer wide.deinit(gpa);
    try std.testing.expectEqual(sniff.Kind.image, wide.type.kind);
    try std.testing.expectEqual(1600, wide.width.?);
    try std.testing.expectEqualStrings("wide.png", wide.name);
    try std.testing.expectEqual(800, wide.thumbnail.?.width);
    try std.testing.expectEqual(450, wide.thumbnail.?.height);

    const notes_path = try Io.Dir.path.join(gpa, &.{ dir_path, "notes.txt" });
    defer gpa.free(notes_path);
    var notes = try read(gpa, io, notes_path);
    defer notes.deinit(gpa);
    try std.testing.expectEqualStrings("text/plain", notes.type.content_type);
    try std.testing.expectEqual(5, notes.size);
    try std.testing.expectEqual(null, notes.thumbnail);
}
