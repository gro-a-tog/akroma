//! The worker's job that sends a file the user chose: it reads what the
//! message says of the file (`media.Outgoing`), uploads the file and its
//! thumbnail through matrix-sdk's `Client.sendMedia`, encrypted in an
//! encrypted room, and tells its caller how far the upload went.
//!
//! The progress comes from the file's reader, through a counter
//! (`media.Counter`) in a `std.Io.Reader.Hashed`: matrix-sdk reports none
//! (`.audit/probes/client-media/sdk-gaps.md`). A context with a method,
//! taken as `anytype`, hears of it, as std/sort.zig's `insertionContext`
//! takes its context.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const matrix = @import("matrix");
const media = @import("../media.zig");
const Room = @import("../Room.zig");

/// What the server took.
pub const Sent = struct {
    /// The event's id, valid until the client's next request.
    event_id: []const u8,
    /// The message as the model shows it to the account that sent it,
    /// with its strings in the caller's arena. It names the file by its
    /// path, where the account has it.
    content: Room.Content,
};

/// Sends the file at `path` to `r` as a message of the kind it is, and
/// calls `context.progress(sent, size)` each time another tenth of it went
/// up.
pub fn send(gpa: Allocator, io: Io, client: *matrix.Client, r: *matrix.Room, path: []const u8, arena: Allocator, context: anytype) !Sent {
    var outgoing = try media.Outgoing.read(gpa, io, path);
    defer outgoing.deinit(gpa);

    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var file_buffer: [64 * 1024]u8 = undefined;
    var file_reader = file.reader(io, &file_buffer);
    const Progress = struct {
        inner: @TypeOf(context),
        size: u64,
        tenths: u64 = 0,

        pub fn progress(p: *@This(), count: u64) void {
            const tenths = if (p.size == 0) 10 else count * 10 / p.size;
            if (tenths == p.tenths) return;
            p.tenths = tenths;
            p.inner.progress(count, p.size);
        }
    };
    var progress: Progress = .{ .inner = context, .size = outgoing.size };
    var counted_buffer: [64 * 1024]u8 = undefined;
    var counted: Io.Reader.Hashed(media.Counter(*Progress)) = .init(&file_reader.interface, .{ .context = &progress }, &counted_buffer);

    var attachment: matrix.Client.Attachment = .{
        .kind = switch (outgoing.type.kind) {
            .image => .image,
            .video => .video,
            .audio => .audio,
            .file => .file,
        },
        .body = outgoing.name,
        .content_type = outgoing.type.content_type,
        .reader = &counted.reader,
        .size = outgoing.size,
        .width = outgoing.width,
        .height = outgoing.height,
        .duration_ms = outgoing.duration_ms,
    };
    var thumbnail_reader: Io.Reader = undefined;
    if (outgoing.thumbnail) |thumbnail| {
        thumbnail_reader = .fixed(thumbnail.bytes);
        attachment.thumbnail = .{
            .reader = &thumbnail_reader,
            .size = thumbnail.bytes.len,
            .content_type = "image/png",
            .width = thumbnail.width,
            .height = thumbnail.height,
        };
    }
    const event_id = try client.sendMedia(r, attachment, .{});
    return .{ .event_id = event_id, .content = try contentOf(arena, path, outgoing) };
}

/// The message the account sent, as the model shows it to the account: the
/// file where it is, and the thumbnail of a picture or a video in memory,
/// which the timeline shows in place of the picture whole or before the
/// video plays.
fn contentOf(arena: Allocator, path: []const u8, outgoing: media.Outgoing) Allocator.Error!Room.Content {
    var attachment: media.Attachment = .{
        .source = .{ .local = try arena.dupe(u8, path) },
        .name = try arena.dupe(u8, outgoing.name),
        .content_type = outgoing.type.content_type,
        .size = outgoing.size,
        .width = outgoing.width,
        .height = outgoing.height,
        .duration_ms = outgoing.duration_ms,
    };
    if (outgoing.type.kind == .video) if (outgoing.thumbnail) |thumbnail| {
        attachment.thumbnail = .{
            .bytes = try arena.dupe(u8, thumbnail.bytes),
            .source = attachment.source,
            .width = thumbnail.width,
            .height = thumbnail.height,
            .content_type = "image/png",
        };
    };
    return switch (outgoing.type.kind) {
        .image => .{ .image = .{
            .picture = if (outgoing.thumbnail) |thumbnail| .{
                .bytes = try arena.dupe(u8, thumbnail.bytes),
                .width = thumbnail.width,
                .height = thumbnail.height,
            } else .{
                .source = attachment.source,
                .width = outgoing.width orelse 0,
                .height = outgoing.height orelse 0,
            },
            .file = attachment,
        } },
        .video => .{ .video = attachment },
        .audio => .{ .audio = attachment },
        .file => .{ .file = attachment },
    };
}
