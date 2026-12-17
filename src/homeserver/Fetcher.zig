//! Fetches what the views asked of the media cache from the homeserver, on
//! a task of its own, with a matrix-sdk `Client` of its own: the client
//! makes one request at a time, so a download on the worker's client would
//! wait for the long-poll sync, and the sync for a large video.
//!
//! The worker hands it the session once it signed in, with `setSession`,
//! and takes it back when the account signs out. The fetcher's task copies
//! a new session into its client before the next download, as only that
//! task touches the client.
//!
//! A thumbnail and a picture whole come into memory, and a file the user
//! saves goes where the user chose. A video to play goes into a file of
//! mode 0600 in the cache's directory, which `media.Directory` keeps in
//! memory, so that an encrypted video's clear bytes may go there. An
//! encrypted file waits for the check of its hash in matrix-sdk's media
//! cache, as ciphertext, in the cache's directory too
//! (`Client.downloadEncrypted`), so that nothing lands in the working
//! directory.
//!
//! Modelled on `Worker`, a task with its own client that the window's
//! thread hands work to behind an `Io.Mutex`.

const Fetcher = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const matrix = @import("matrix");
const media = @import("../media.zig");
const Cache = media.Cache;

const log = std.log.scoped(.media);

gpa: Allocator,
io: Io,
cache: *Cache,
options: Options,
client: matrix.Client,
/// Guards `session` and `has_new_session`.
mutex: Io.Mutex = .init,
/// The session the client should have, in `session_arena`, or null when
/// the account signed out.
session: ?Session = null,
session_arena: std.heap.ArenaAllocator,
/// Whether `session` changed since the task last read it.
has_new_session: bool = false,

pub const Options = struct {
    /// The directory of matrix-sdk's media cache, where an encrypted file
    /// waits for the check of its hash, or null for the working directory.
    sdk_cache_path: ?[]const u8 = null,
    /// How many bytes matrix-sdk's media cache may keep.
    sdk_cache_max_bytes: u64 = 256 * 1024 * 1024,
};

/// The session of a signed-in account, as matrix-sdk's `Client.setSession`
/// takes it, and the homeserver it is at.
pub const Session = struct {
    homeserver: []const u8,
    user_id: []const u8,
    device_id: []const u8,
    access_token: []const u8,
};

/// Opens a client of its own, with a store in memory, which keeps nothing
/// but the session. The fetcher does not move, since the client must not
/// once it has made a request.
pub fn create(gpa: Allocator, io: Io, cache: *Cache, options: Options) !*Fetcher {
    const f = try gpa.create(Fetcher);
    errdefer gpa.destroy(f);
    f.* = .{
        .gpa = gpa,
        .io = io,
        .cache = cache,
        .options = options,
        .client = try openClient(gpa, io, options, null),
        .session_arena = .init(gpa),
    };
    return f;
}

fn openClient(gpa: Allocator, io: Io, options: Options, homeserver: ?[]const u8) !matrix.Client {
    return matrix.Client.init(gpa, io, .{
        .store_path = ":memory:",
        .homeserver = homeserver,
        .media_cache_path = options.sdk_cache_path,
        .media_cache_max_bytes = options.sdk_cache_max_bytes,
    });
}

/// Frees the fetcher, after its task ended.
pub fn destroy(f: *Fetcher) void {
    f.client.deinit();
    f.session_arena.deinit();
    f.gpa.destroy(f);
}

// What the worker calls.

/// Gives the fetcher the session of the account that signed in, which it
/// copies.
pub fn setSession(f: *Fetcher, new: Session) Allocator.Error!void {
    f.mutex.lockUncancelable(f.io);
    defer f.mutex.unlock(f.io);
    _ = f.session_arena.reset(.retain_capacity);
    f.session = null;
    f.has_new_session = true;
    const arena = f.session_arena.allocator();
    f.session = .{
        .homeserver = try arena.dupe(u8, new.homeserver),
        .user_id = try arena.dupe(u8, new.user_id),
        .device_id = try arena.dupe(u8, new.device_id),
        .access_token = try arena.dupe(u8, new.access_token),
    };
}

/// Takes the session back, as the account signed out.
pub fn clearSession(f: *Fetcher) void {
    f.mutex.lockUncancelable(f.io);
    defer f.mutex.unlock(f.io);
    f.session = null;
    f.has_new_session = true;
}

// The fetcher's task.

/// Fetches what the cache asks until the task is canceled or the cache
/// closes.
pub fn run(f: *Fetcher) void {
    while (true) {
        const entry = (f.cache.next() catch return) orelse return;
        if (entry.state == .failed) {
            f.cache.finish(entry, .failed);
            continue;
        }
        const result = f.fetch(entry) catch |err| switch (err) {
            error.Canceled => return,
            else => failed: {
                log.info("cannot fetch {s}: {t}", .{ entry.request.source.name(), err });
                break :failed Cache.Result.failed;
            },
        };
        f.cache.finish(entry, result);
    }
}

/// Opens a client for a session the worker gave, at its homeserver, as
/// `Worker.restart` opens a fresh one, and says whether the client has a
/// session.
fn takeSession(f: *Fetcher) !bool {
    f.mutex.lockUncancelable(f.io);
    defer f.mutex.unlock(f.io);
    if (f.has_new_session) {
        f.has_new_session = false;
        const session = f.session orelse return false;
        var fresh = try openClient(f.gpa, f.io, f.options, session.homeserver);
        errdefer fresh.deinit();
        try fresh.setSession(session.user_id, session.device_id, session.access_token);
        f.client.deinit();
        f.client = fresh;
    }
    return f.session != null;
}

fn fetch(f: *Fetcher, entry: *Cache.Entry) !Cache.Result {
    const request = entry.request;
    if (request.source == .local) return f.fetchLocal(entry);
    if (!try f.takeSession()) return error.NotLoggedIn;
    return switch (request.want) {
        .thumbnail, .whole => {
            var out: Io.Writer.Allocating = .init(f.cache.gpa);
            defer out.deinit();
            try f.download(entry, &out.writer);
            return .{ .bytes = try out.toOwnedSlice() };
        },
        .file, .save => {
            // A file to play is the client's alone, and none but the user
            // reads it. One the user saves takes the system's mode.
            const permissions: Io.File.Permissions = if (request.want == .file) .fromMode(0o600) else .default_file;
            const file = try Io.Dir.cwd().createFile(f.io, entry.path, .{ .permissions = permissions });
            defer file.close(f.io);
            var buffer: [64 * 1024]u8 = undefined;
            var writer = file.writer(f.io, &buffer);
            try f.download(entry, &writer.interface);
            try writer.interface.flush();
            return .written;
        },
    };
}

/// Downloads the file of `entry` into `w`, and tells the cache how much
/// came as it comes.
fn download(f: *Fetcher, entry: *Cache.Entry, w: *Io.Writer) !void {
    const Progress = struct {
        f: *Fetcher,
        entry: *Cache.Entry,

        pub fn progress(p: @This(), count: u64) void {
            p.f.cache.report(p.entry, count, p.entry.request.size);
        }
    };
    var buffer: [16 * 1024]u8 = undefined;
    var counted: Io.Writer.Hashed(media.Counter(Progress)) = .initHasher(w, .{ .context = .{ .f = f, .entry = entry } }, &buffer);
    const request = entry.request;
    switch (request.source) {
        .url => |uri| _ = switch (request.want) {
            .thumbnail => |size| try f.client.downloadThumbnail(uri, .{
                .width = size.width,
                .height = size.height,
                .method = if (size.is_cropped) .crop else .scale,
            }, &counted.writer),
            .whole, .file, .save => try f.client.download(uri, &counted.writer),
        },
        .encrypted => |json| {
            var arena_state: std.heap.ArenaAllocator = .init(f.gpa);
            defer arena_state.deinit();
            var nesting: matrix.json.Nesting = .{};
            var r = nesting.reader(json, arena_state.allocator());
            const file = try matrix.media.EncryptedFile.read(&r);
            _ = try f.client.downloadEncrypted(&file, &counted.writer);
        },
        .local => unreachable,
    }
    try counted.writer.flush();
}

/// A file on this machine, which the account sends: read, or copied where
/// the user saves it. A video plays from where it is.
fn fetchLocal(f: *Fetcher, entry: *Cache.Entry) !Cache.Result {
    const path = entry.request.source.local;
    return switch (entry.request.want) {
        .thumbnail, .whole => .{ .bytes = try Io.Dir.cwd().readFileAlloc(f.io, path, f.cache.gpa, .limited(media.Outgoing.picture_max)) },
        .file => .written,
        .save => |to| {
            try Io.Dir.cwd().copyFile(path, .cwd(), to, f.io, .{});
            return .written;
        },
    };
}
