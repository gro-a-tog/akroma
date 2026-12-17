//! The type of a file the user sends, from its first bytes and then from its
//! name, as WHATWG's MIME Sniffing standard matches a resource's first bytes
//! against the signatures of its "image type pattern matching algorithm"
//! and "audio or video type pattern matching algorithm". It knows the types
//! a Matrix client shows: the pictures zui decodes, the videos and sounds
//! that Element and Fractal send, and a few documents. Any other file is
//! `application/octet-stream` and goes as a file.
//!
//! Its tables follow std/http.zig's `Method`, an enum with what a reader
//! needs of each value.

const std = @import("std");

/// What a message makes of a file: its `msgtype`.
pub const Kind = enum {
    image,
    video,
    audio,
    file,
};

/// A type of file, and the kind of message it goes as.
pub const Type = struct {
    content_type: []const u8,
    kind: Kind,
};

/// The type of a file that starts with `head` and is named `name`.
pub fn typeOf(head: []const u8, name: []const u8) Type {
    if (byBytes(head)) |found| return found;
    if (byName(name)) |found| return found;
    return octet_stream;
}

pub const octet_stream: Type = .{ .content_type = "application/octet-stream", .kind = .file };

const Signature = struct {
    /// The bytes at `offset`, where a `?` in `pattern` is any byte.
    pattern: []const u8,
    offset: usize = 0,
    type: Type,
};

const signatures = [_]Signature{
    .{ .pattern = "\x89PNG\r\n\x1a\n", .type = .{ .content_type = "image/png", .kind = .image } },
    .{ .pattern = "\xff\xd8\xff", .type = .{ .content_type = "image/jpeg", .kind = .image } },
    .{ .pattern = "GIF87a", .type = .{ .content_type = "image/gif", .kind = .image } },
    .{ .pattern = "GIF89a", .type = .{ .content_type = "image/gif", .kind = .image } },
    .{ .pattern = "RIFF????WEBPVP", .type = .{ .content_type = "image/webp", .kind = .image } },
    .{ .pattern = "BM", .type = .{ .content_type = "image/bmp", .kind = .image } },
    .{ .pattern = "\x1a\x45\xdf\xa3", .type = .{ .content_type = "video/webm", .kind = .video } },
    // The `ftyp` box that starts an ISO media file, whose brand says
    // whether it holds sound alone.
    .{ .pattern = "ftypM4A ", .offset = 4, .type = .{ .content_type = "audio/mp4", .kind = .audio } },
    .{ .pattern = "ftypqt  ", .offset = 4, .type = .{ .content_type = "video/quicktime", .kind = .video } },
    .{ .pattern = "ftyp", .offset = 4, .type = .{ .content_type = "video/mp4", .kind = .video } },
    .{ .pattern = "OggS", .type = .{ .content_type = "audio/ogg", .kind = .audio } },
    .{ .pattern = "ID3", .type = .{ .content_type = "audio/mpeg", .kind = .audio } },
    .{ .pattern = "fLaC", .type = .{ .content_type = "audio/flac", .kind = .audio } },
    .{ .pattern = "RIFF????WAVE", .type = .{ .content_type = "audio/wav", .kind = .audio } },
    .{ .pattern = "%PDF-", .type = .{ .content_type = "application/pdf", .kind = .file } },
};

fn byBytes(head: []const u8) ?Type {
    for (signatures) |signature| {
        if (matches(head, signature)) return signature.type;
    }
    return null;
}

fn matches(head: []const u8, signature: Signature) bool {
    if (head.len < signature.offset + signature.pattern.len) return false;
    for (signature.pattern, head[signature.offset..][0..signature.pattern.len]) |want, have| {
        if (want != '?' and want != have) return false;
    }
    return true;
}

const extensions = [_]struct { []const u8, Type }{
    .{ ".png", .{ .content_type = "image/png", .kind = .image } },
    .{ ".jpg", .{ .content_type = "image/jpeg", .kind = .image } },
    .{ ".jpeg", .{ .content_type = "image/jpeg", .kind = .image } },
    .{ ".gif", .{ .content_type = "image/gif", .kind = .image } },
    .{ ".webp", .{ .content_type = "image/webp", .kind = .image } },
    .{ ".mp4", .{ .content_type = "video/mp4", .kind = .video } },
    .{ ".m4v", .{ .content_type = "video/mp4", .kind = .video } },
    .{ ".mov", .{ .content_type = "video/quicktime", .kind = .video } },
    .{ ".webm", .{ .content_type = "video/webm", .kind = .video } },
    .{ ".mkv", .{ .content_type = "video/x-matroska", .kind = .video } },
    .{ ".ogg", .{ .content_type = "audio/ogg", .kind = .audio } },
    .{ ".m4a", .{ .content_type = "audio/mp4", .kind = .audio } },
    .{ ".wav", .{ .content_type = "audio/wav", .kind = .audio } },
    .{ ".flac", .{ .content_type = "audio/flac", .kind = .audio } },
    .{ ".txt", .{ .content_type = "text/plain", .kind = .file } },
    .{ ".md", .{ .content_type = "text/markdown", .kind = .file } },
    .{ ".svg", .{ .content_type = "image/svg+xml", .kind = .file } },
    .{ ".mp3", .{ .content_type = "audio/mpeg", .kind = .audio } },
    .{ ".opus", .{ .content_type = "audio/ogg", .kind = .audio } },
    .{ ".zip", .{ .content_type = "application/zip", .kind = .file } },
};

fn byName(name: []const u8) ?Type {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
    const extension = name[dot..];
    for (extensions) |entry| {
        if (std.ascii.eqlIgnoreCase(extension, entry[0])) return entry[1];
    }
    return null;
}

test typeOf {
    try std.testing.expectEqualStrings("image/png", typeOf("\x89PNG\r\n\x1a\n\x00\x00", "a").content_type);
    try std.testing.expectEqual(Kind.video, typeOf("\x00\x00\x00\x20ftypisom\x00\x00", "clip.mp4").kind);
    try std.testing.expectEqualStrings("video/webm", typeOf("\x1a\x45\xdf\xa3\x01", "clip.webm").content_type);
    try std.testing.expectEqualStrings("image/webp", typeOf("RIFF\x10\x00\x00\x00WEBPVP8 ", "").content_type);
    try std.testing.expectEqualStrings("audio/wav", typeOf("RIFF\x10\x00\x00\x00WAVEfmt ", "").content_type);
    try std.testing.expectEqualStrings("text/plain", typeOf("hello", "notes.TXT").content_type);
    try std.testing.expectEqual(octet_stream, typeOf("\x00\x01", "data.bin"));
}
