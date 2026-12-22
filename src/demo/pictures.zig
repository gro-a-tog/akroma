//! The demo's pictures, drawn when the source starts: landscapes of a sky, a
//! sun and hills, and abstract patterns for avatars, each a binary PPM
//! (netpbm `P6`), and a cat for a custom emoticon, a PNG with transparent
//! parts. zui's image decoder reads both.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zui = @import("zui");
const Picture = @import("../Room.zig").Picture;

const Rgb = [3]f32;

/// A landscape `width` by `height`: a sky from `top` to `horizon`, a sun,
/// and three ranges of hills that fade into the haze.
pub const Landscape = struct {
    top: Rgb,
    horizon: Rgb,
    sun: Rgb,
    hills: Rgb,
    /// Where the sun stands, as fractions of the width and the height.
    sun_at: [2]f32 = .{ 0.7, 0.3 },
    seed: u32,
};

/// Draws `landscape` into a new PPM file.
pub fn drawLandscape(gpa: Allocator, width: u32, height: u32, landscape: Landscape) Allocator.Error!Picture {
    var file: Ppm = try .init(gpa, width, height);
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    for (0..height) |row| {
        const y: f32 = @floatFromInt(row);
        for (0..width) |column| {
            const x: f32 = @floatFromInt(column);
            var color = mix(landscape.top, landscape.horizon, y / h);
            const dx = (x / w) - landscape.sun_at[0];
            const dy = ((y / h) - landscape.sun_at[1]) * (h / w);
            const from_sun = @sqrt((dx * dx) + (dy * dy));
            color = mix(color, landscape.sun, std.math.clamp(1.0 - ((from_sun - 0.04) * 12.0), 0, 1));
            color = mix(color, landscape.sun, std.math.clamp(0.25 - from_sun, 0, 0.25));
            for (0..3) |range| {
                const r: f32 = @floatFromInt(range);
                const phase: f32 = @floatFromInt(landscape.seed +% @as(u32, @intCast(range * 7)));
                const crest = h * (0.55 + (r * 0.13)) + (@sin((x / w) * (3.0 + r) + phase) * h * 0.06) + (@sin((x / w) * (11.0 + (r * 3.0)) + (phase * 2.0)) * h * 0.015);
                if (y >= crest) color = mix(landscape.hills, landscape.horizon, 0.55 - (r * 0.25));
            }
            file.set(@intCast(column), @intCast(row), color);
        }
    }
    return file.finish(width, height);
}

/// An avatar `size` square: two soft blobs of `a` and `b` over `ground`.
pub fn drawAvatar(gpa: Allocator, size: u32, ground: Rgb, a: Rgb, b: Rgb) Allocator.Error!Picture {
    var file: Ppm = try .init(gpa, size, size);
    const s: f32 = @floatFromInt(size);
    for (0..size) |row| {
        const y = @as(f32, @floatFromInt(row)) / s;
        for (0..size) |column| {
            const x = @as(f32, @floatFromInt(column)) / s;
            var color = ground;
            color = mix(color, a, std.math.clamp(1.0 - (distance(x, y, 0.3, 0.35) * 2.4), 0, 1));
            color = mix(color, b, std.math.clamp(1.0 - (distance(x, y, 0.72, 0.7) * 2.2), 0, 1));
            file.set(@intCast(column), @intCast(row), color);
        }
    }
    return file.finish(size, size);
}

fn distance(x: f32, y: f32, cx: f32, cy: f32) f32 {
    return @sqrt(((x - cx) * (x - cx)) + ((y - cy) * (y - cy)));
}

fn mix(a: Rgb, b: Rgb, t: f32) Rgb {
    return .{ a[0] + ((b[0] - a[0]) * t), a[1] + ((b[1] - a[1]) * t), a[2] + ((b[2] - a[2]) * t) };
}

/// A color from `0xrrggbb`.
pub fn rgb(hex: u24) Rgb {
    return .{
        @as(f32, @floatFromInt((hex >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((hex >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(hex & 0xff)) / 255.0,
    };
}

/// The face of a cat of color `fur`, `size` square, in a new PNG file whose
/// bytes the caller owns.
pub fn drawCat(gpa: Allocator, size: u32, fur: Rgb) Allocator.Error![]u8 {
    const pixels = try gpa.alloc([4]u8, @as(usize, size) * size);
    defer gpa.free(pixels);
    const s: f32 = @floatFromInt(size);
    // Dark fur has light eyes.
    const ink = if (fur[0] < 0.4) rgb(0xf2d15c) else rgb(0x3b2a20);
    for (pixels, 0..) |*pixel, i| {
        const x = (@as(f32, @floatFromInt(i % size)) + 0.5) / s;
        const y = (@as(f32, @floatFromInt(i / size)) + 0.5) / s;
        // The face is even about its middle, but for where it looks.
        const side = @abs(x - 0.5);
        const head = 0.4 - distance(x, y, 0.5, 0.58);
        const ear = @min(y - 0.06, 0.4 - side - ((0.62 - y) * 0.25), side - 0.36 + ((y - 0.06) * 1.2));
        const eye = 0.065 - distance(side, y, 0.15, 0.52);
        const nose = 0.04 - distance(x, y, 0.5, 0.67);
        const color = mix(fur, ink, coverage(@max(eye, nose), s));
        for (color, pixel[0..3]) |channel, *byte| byte.* = @intFromFloat(channel * 255.0);
        pixel[3] = @intFromFloat(coverage(@max(head, @min(ear, 0.62 - y)), s) * 255.0);
    }
    return zui.image.encodePng(gpa, size, size, std.mem.sliceAsBytes(pixels));
}

/// How much of a pixel a shape covers whose edge is `inside` away, as a
/// share of a picture `size` pixels wide.
fn coverage(inside: f32, size: f32) f32 {
    return std.math.clamp((inside * size) + 0.5, 0, 1);
}

/// A PPM file being drawn: its header, then room for its pixels.
const Ppm = struct {
    bytes: []u8,
    header_len: usize,
    width: u32,

    fn init(gpa: Allocator, width: u32, height: u32) Allocator.Error!Ppm {
        var header: [32]u8 = undefined;
        const text = std.mem.print(&header, "P6\n{d} {d}\n255\n", .{ width, height }) catch unreachable;
        const bytes = try gpa.alloc(u8, text.len + (@as(usize, width) * height * 3));
        @memcpy(bytes[0..text.len], text);
        return .{ .bytes = bytes, .header_len = text.len, .width = width };
    }

    fn set(ppm: *Ppm, x: u32, y: u32, color: Rgb) void {
        const at = ppm.header_len + ((@as(usize, y) * ppm.width) + x) * 3;
        for (color, 0..) |channel, i| ppm.bytes[at + i] = @intFromFloat(std.math.clamp(channel, 0, 1) * 255.0);
    }

    fn finish(ppm: Ppm, width: u32, height: u32) Picture {
        return .{ .bytes = ppm.bytes, .width = width, .height = height };
    }
};

test "a landscape is a PPM file of its size" {
    const picture = try drawLandscape(std.testing.allocator, 8, 4, .{ .top = rgb(0x3a6ea5), .horizon = rgb(0xf3c98b), .sun = rgb(0xfff4d6), .hills = rgb(0x2d4739), .seed = 1 });
    defer std.testing.allocator.free(picture.bytes);
    try std.testing.expect(std.mem.startsWith(u8, picture.bytes, "P6\n8 4\n255\n"));
    try std.testing.expectEqual(("P6\n8 4\n255\n".len) + (8 * 4 * 3), picture.bytes.len);
}
