//! The directory of matrix-sdk's media cache for as long as the client
//! runs, where an encrypted file waits as ciphertext for the check of its
//! hash (`Client.downloadEncrypted`). It lies in the user's runtime
//! directory, `$XDG_RUNTIME_DIR`, which is in memory and the user's alone.
//! Each client that runs makes a directory of its own, of mode 0700, in
//! `$XDG_RUNTIME_DIR/akroma`, and deletes it in `cleanup`. A client that ended without deleting its
//! directory, as one that crashed did, left it behind, and the next client
//! that starts while no other runs deletes it.
//!
//! The clients that run hold a shared lock on `akroma/lock`. One that
//! starts takes the lock exclusive if it can, which it can only while no
//! other client runs, deletes what was left behind, and turns its lock
//! shared with `File.downgradeLock`, as std/Build/Cache.zig locks a
//! manifest. One that starts while another runs leaves what was left
//! behind to a later one.
//!
//! Without `$XDG_RUNTIME_DIR` the directory is a new one in `/tmp`, which
//! may lie on a disk.
//!
//! Modelled on std.testing's `TmpDir`, a directory that exists until its
//! `cleanup`.

const Directory = @This();

const std = @import("std");
const Io = std.Io;

const log = std.log.scoped(.media);

/// The directory's path, in the buffer that `create` was given.
path: []const u8,
/// The shared lock on `akroma/lock`, held while the client runs.
lock: ?Io.File,

/// The directory in `$XDG_RUNTIME_DIR` that holds each client's own.
const parent_name = "akroma";
const lock_name = "lock";

/// Makes the client's directory, after it deletes what clients that ended
/// left behind, and writes its path into `buffer`.
pub fn create(io: Io, environ: *const std.process.Environ.Map, buffer: []u8) !Directory {
    var name: [8]u8 = undefined;
    io.random(&name);
    const cwd = Io.Dir.cwd();
    const runtime = environ.get("XDG_RUNTIME_DIR") orelse {
        const path = try std.mem.print(buffer, "/tmp/{s}-{x}", .{ parent_name, name });
        try cwd.createDir(io, path, .fromMode(0o700));
        return .{ .path = path, .lock = null };
    };
    const parent_path = try std.mem.print(buffer, "{s}/{s}", .{ runtime, parent_name });
    cwd.createDir(io, parent_path, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
    var parent = try cwd.openDir(io, parent_path, .{ .iterate = true });
    defer parent.close(io);
    const options: Io.Dir.CreateFileOptions = .{ .truncate = false, .permissions = .fromMode(0o600) };
    var exclusive = options;
    exclusive.lock = .exclusive;
    exclusive.lock_nonblocking = true;
    const lock = if (parent.createFile(io, lock_name, exclusive)) |lock| locked: {
        errdefer lock.close(io);
        deleteLeftBehind(io, parent) catch |err| log.warn("cannot delete what an earlier run left in {s}: {t}", .{ parent_path, err });
        try lock.downgradeLock(io);
        break :locked lock;
    } else |err| switch (err) {
        error.WouldBlock => shared: {
            var shared = options;
            shared.lock = .shared;
            break :shared try parent.createFile(io, lock_name, shared);
        },
        else => |e| return e,
    };
    errdefer lock.close(io);
    const path = try std.mem.print(buffer, "{s}/{s}/{x}", .{ runtime, parent_name, name });
    try cwd.createDir(io, path, .fromMode(0o700));
    return .{ .path = path, .lock = lock };
}

/// Deletes every entry of `parent` but the lock, one at a time, since a
/// directory that changes while it is read may skip or repeat entries.
fn deleteLeftBehind(io: Io, parent: Io.Dir) !void {
    while (true) {
        var it = parent.iterate();
        const name = while (try it.next(io)) |entry| {
            if (!std.mem.eql(u8, entry.name, lock_name)) break entry.name;
        } else return;
        try parent.deleteTree(io, name);
    }
}

/// Deletes the directory and what is in it, and lets go of the lock.
/// Writes `bytes` to a file named `name` in the `index`th directory of
/// `pasted` here, and returns its path, which `buffer` holds. A pasted
/// picture goes to the server from such a file, which lasts until
/// `cleanup`, so that it can be sent again after a failure. Each file has
/// a directory of its own, so that its name is the one the room reads.
pub fn write(directory: *const Directory, io: Io, index: u32, name: []const u8, bytes: []const u8, buffer: []u8) ![]const u8 {
    const path = try std.mem.print(buffer, "{s}/pasted/{d}/{s}", .{ directory.path, index, name });
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, Io.Dir.path.dirname(path).?);
    try cwd.writeFile(io, .{ .sub_path = path, .data = bytes });
    return path;
}

pub fn cleanup(directory: *Directory, io: Io) void {
    Io.Dir.cwd().deleteTree(io, directory.path) catch |err| log.warn("cannot delete {s}: {t}", .{ directory.path, err });
    if (directory.lock) |lock| lock.close(io);
    directory.* = undefined;
}

const testing = std.testing;

test "a client deletes what an ended one left in the runtime directory, unless another runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const runtime = ".zig-cache/tmp/" ++ tmp.sub_path;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("XDG_RUNTIME_DIR", runtime);
    try tmp.dir.createDirPath(testing.io, parent_name ++ "/crashed/sdk");

    var first_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var first: Directory = try .create(testing.io, &environ, &first_buffer);
    try testing.expect(std.mem.startsWith(u8, first.path, runtime));
    try testing.expect(std.mem.startsWith(u8, first.path[runtime.len..], "/" ++ parent_name ++ "/"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, parent_name ++ "/crashed", .{}));
    try tmp.dir.access(testing.io, first.path[runtime.len + 1 ..], .{});

    // While the first runs, a second leaves what a third left behind.
    try tmp.dir.createDirPath(testing.io, parent_name ++ "/crashed");
    var second_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var second: Directory = try .create(testing.io, &environ, &second_buffer);
    try tmp.dir.access(testing.io, parent_name ++ "/crashed", .{});
    try testing.expect(!std.mem.eql(u8, first.path, second.path));

    const first_name = try testing.allocator.dupe(u8, first.path[runtime.len + 1 ..]);
    defer testing.allocator.free(first_name);
    first.cleanup(testing.io);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, first_name, .{}));
    second.cleanup(testing.io);

    // Once none runs, the next deletes it.
    var third_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var third: Directory = try .create(testing.io, &environ, &third_buffer);
    defer third.cleanup(testing.io);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, parent_name ++ "/crashed", .{}));
}

test "without a runtime directory the directory is a new one in /tmp" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var directory: Directory = try .create(testing.io, &environ, &buffer);
    defer directory.cleanup(testing.io);
    try testing.expect(std.mem.startsWith(u8, directory.path, "/tmp/" ++ parent_name ++ "-"));
}

test "a pasted picture is written to a directory of its own, under its name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("XDG_RUNTIME_DIR", ".zig-cache/tmp/" ++ tmp.sub_path);
    var directory_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var directory: Directory = try .create(testing.io, &environ, &directory_buffer);
    defer directory.cleanup(testing.io);

    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const first = try directory.write(testing.io, 0, "Pasted picture.png", "png", &buffer);
    try testing.expect(std.mem.endsWith(u8, first, "/pasted/0/Pasted picture.png"));
    var second_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const second = try directory.write(testing.io, 1, "Pasted picture.png", "another", &second_buffer);
    const read = try Io.Dir.cwd().readFileAlloc(testing.io, first, testing.allocator, .limited(64));
    defer testing.allocator.free(read);
    try testing.expectEqualStrings("png", read);
    try testing.expect(!std.mem.eql(u8, first, second));
}
