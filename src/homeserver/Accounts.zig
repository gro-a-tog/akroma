//! Where the client keeps each account between runs: a directory of its
//! own under `$XDG_DATA_HOME/akroma/`, named at random when the user
//! signs in, which holds matrix-sdk's store, and the file `last`, which
//! names the account the client opens at launch. The directories are 0700
//! and the files 0600, since a store holds the access token, and the
//! device's keys under the pickle key.
//!
//! The pickle key lives in the desktop's Secret Service, which the
//! window's thread asks through zui under `attributes`. A desktop with
//! none keeps it in the file `pickle-key` of the account's directory,
//! which `writeKey` writes and `readKey` reads.
//!
//! Modelled on `std.Build.Cache.Directory` (std/Build/Cache/Directory.zig)
//! for an open directory kept with its path, which every store's path
//! starts with, since matrix-sdk opens its store by path.

const Accounts = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const zui = @import("zui");

const log = std.log.scoped(.accounts);

io: Io,
/// The directory's absolute path.
path: []const u8,
handle: Io.Dir,

/// An account's directory: 16 hex digits.
pub const Name = [16]u8;
/// A pickle key: the 64 hex digits of 32 random bytes, so that a Secret
/// Service keeps it as text.
pub const Key = [64]u8;

/// What the Secret Service keeps the pickle key under, beside the
/// account's name.
pub const application = "io.github.gro_a_tog.Akroma";

const dir_permissions: Io.File.Permissions = .fromMode(0o700);
const file_permissions: Io.File.Permissions = .fromMode(0o600);
const store_file = "store.db";
const key_file = "pickle-key";
const last_file = "last";
const since_file = "since";

/// The variables of the XDG Base Directory Specification that place the
/// directory.
pub const Environment = struct {
    /// `$XDG_DATA_HOME`
    data_home: ?[]const u8 = null,
    /// `$HOME`, whose `.local/share` stands in for an unset, empty or
    /// relative `$XDG_DATA_HOME`.
    home: ?[]const u8 = null,
};

pub const OpenError = Io.Dir.CreateDirPathOpenError || Io.Dir.SetFilePermissionsError || Allocator.Error || error{NoDataHome};

/// Opens the directory of the accounts, which it makes when it is missing,
/// and takes from everyone else what they may do in it.
pub fn open(gpa: Allocator, io: Io, environment: Environment) OpenError!Accounts {
    const data_home = environment.data_home orelse "";
    const path = if (Io.Dir.path.isAbsolute(data_home))
        try Io.Dir.path.join(gpa, &.{ data_home, "akroma" })
    else if (environment.home) |home|
        try Io.Dir.path.join(gpa, &.{ home, ".local", "share", "akroma" })
    else
        return error.NoDataHome;
    errdefer gpa.free(path);
    const handle = try Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = dir_permissions });
    errdefer handle.close(io);
    // By its path, since the handle is one that names the directory and
    // cannot change it.
    try Io.Dir.cwd().setFilePermissions(io, path, dir_permissions, .{});
    return .{ .io = io, .path = path, .handle = handle };
}

pub fn close(accounts: *Accounts, gpa: Allocator) void {
    accounts.handle.close(accounts.io);
    gpa.free(accounts.path);
    accounts.* = undefined;
}

/// Makes the directory of a new account, with the empty file of its
/// store. SQLite gives its journal the mode of the database, so every file
/// of the store is 0600.
pub fn create(accounts: *Accounts) !Name {
    const io = accounts.io;
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    const name = std.fmt.bytesToHex(bytes, .lower);
    try accounts.handle.createDir(io, &name, dir_permissions);
    errdefer accounts.remove(name);
    var dir = try accounts.handle.openDir(io, &name, .{});
    defer dir.close(io);
    const file = try dir.createFile(io, store_file, .{ .permissions = file_permissions, .exclusive = true });
    file.close(io);
    return name;
}

/// The path of the store of `name`, which the caller frees.
pub fn storePath(accounts: *const Accounts, gpa: Allocator, name: Name) Allocator.Error![:0]u8 {
    return Io.Dir.path.joinZ(gpa, &.{ accounts.path, &name, store_file });
}

/// Deletes the directory of `name`: its store, the store's media and the
/// key's file.
pub fn remove(accounts: *Accounts, name: Name) void {
    accounts.handle.deleteTree(accounts.io, &name) catch |err| {
        log.warn("cannot delete the account {s}: {t}", .{ &name, err });
    };
}

/// Deletes every account's directory but that of `kept`: one that a
/// sign-in made and never finished, as when the program ended while the
/// server did not answer. The client keeps one account at a time, and
/// `last` names it.
pub fn removeOthers(accounts: *Accounts, kept: ?Name) void {
    const io = accounts.io;
    var dir = accounts.handle.openDir(io, ".", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory or entry.name.len != @sizeOf(Name) or !isHex(entry.name)) continue;
        if (kept) |name| if (std.mem.eql(u8, entry.name, &name)) continue;
        log.info("deleting the account {s}, whose sign-in never finished", .{entry.name});
        dir.deleteTree(io, entry.name) catch |err| log.warn("cannot delete the account {s}: {t}", .{ entry.name, err });
    }
}

/// The account the client had open when it last ran, or null.
pub fn readLast(accounts: *Accounts) ?Name {
    var name: Name = undefined;
    const read = accounts.handle.readFile(accounts.io, last_file, &name) catch return null;
    if (read.len != name.len or !isHex(&name)) return null;
    return name;
}

/// Names `name` as the account to open at launch, or none.
pub fn setLast(accounts: *Accounts, name: ?Name) !void {
    const io = accounts.io;
    if (name) |n| return accounts.handle.writeFile(io, .{ .sub_path = last_file, .data = &n, .flags = .{ .permissions = file_permissions } });
    accounts.handle.deleteFile(io, last_file) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Fills `key` with a new pickle key, from entropy the system gives.
pub fn makeKey(io: Io, key: *Key) Io.RandomSecureError!void {
    var bytes: [key.len / 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    try io.randomSecure(&bytes);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        key[2 * i] = digits[byte >> 4];
        key[2 * i + 1] = digits[byte & 0xf];
    }
}

/// Whether `bytes`, as the Secret Service or a file gave them, are a key.
pub fn isKey(bytes: []const u8) bool {
    return bytes.len == @sizeOf(Key) and isHex(bytes);
}

/// What the Secret Service finds the pickle key of `name` by. The values
/// point into `name`.
pub fn attributes(name: *const Name) [2]zui.desktop.Secret.Attribute {
    return .{ .{ .name = "application", .value = application }, .{ .name = "account", .value = name } };
}

/// Keeps the pickle key of `name` in a 0600 file of its directory, for a
/// desktop with no Secret Service.
pub fn writeKey(accounts: *Accounts, name: Name, key: *const Key) !void {
    const io = accounts.io;
    var dir = try accounts.handle.openDir(io, &name, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = key_file, .data = key, .flags = .{ .permissions = file_permissions } });
}

/// Reads the pickle key of `name` from its file into `key`, and says
/// whether it had one.
pub fn readKey(accounts: *Accounts, name: Name, key: *Key) bool {
    const io = accounts.io;
    var dir = accounts.handle.openDir(io, &name, .{}) catch return false;
    defer dir.close(io);
    const read = dir.readFile(io, key_file, key) catch return false;
    return isKey(read);
}

/// Keeps when the device of `name` signed in, in milliseconds since the
/// epoch, which tells a message sent before the device from one whose key
/// is only late.
pub fn writeSince(accounts: *Accounts, name: Name, since_ms: i64) !void {
    const io = accounts.io;
    var buffer: [20]u8 = undefined;
    const text = std.mem.print(&buffer, "{d}", .{since_ms}) catch unreachable;
    var dir = try accounts.handle.openDir(io, &name, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = since_file, .data = text, .flags = .{ .permissions = file_permissions } });
}

/// When the device of `name` signed in, or null for an account that kept
/// no time.
pub fn readSince(accounts: *Accounts, name: Name) ?i64 {
    const io = accounts.io;
    var dir = accounts.handle.openDir(io, &name, .{}) catch return null;
    defer dir.close(io);
    var buffer: [20]u8 = undefined;
    const read = dir.readFile(io, since_file, &buffer) catch return null;
    return std.fmt.parseInt(i64, read, 10) catch null;
}

fn isHex(bytes: []const u8) bool {
    for (bytes) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

const testing = std.testing;

test "an account's directory and its files are its user's alone, and go with it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    var accounts: Accounts = try .open(testing.allocator, testing.io, .{ .data_home = data_home });
    defer accounts.close(testing.allocator);

    try testing.expectEqual(null, accounts.readLast());
    const name = try accounts.create();
    try accounts.setLast(name);
    try testing.expectEqualSlices(u8, &name, &accounts.readLast().?);
    var key: Key = undefined;
    try makeKey(testing.io, &key);
    try testing.expect(isKey(&key));
    try accounts.writeKey(name, &key);
    var read: Key = undefined;
    try testing.expect(accounts.readKey(name, &read));
    try testing.expectEqualSlices(u8, &key, &read);
    try testing.expectEqual(null, accounts.readSince(name));
    try accounts.writeSince(name, 1_797_525_297_275);
    try testing.expectEqual(1_797_525_297_275, accounts.readSince(name).?);

    const store_path = try accounts.storePath(testing.allocator, name);
    defer testing.allocator.free(store_path);
    for ([_][]const u8{ accounts.path, Io.Dir.path.dirname(store_path).? }) |path| {
        const stat = try Io.Dir.cwd().statFile(testing.io, path, .{});
        try testing.expectEqual(0o700, stat.permissions.toMode() & 0o777);
    }
    var dir = try accounts.handle.openDir(testing.io, &name, .{});
    defer dir.close(testing.io);
    for ([_][]const u8{ store_file, key_file, since_file }) |file| {
        const stat = try dir.statFile(testing.io, file, .{});
        try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    }

    accounts.remove(name);
    try accounts.setLast(null);
    try testing.expectEqual(null, accounts.readLast());
    try testing.expect(!accounts.readKey(name, &read));

    // A sign-in that never finished leaves a directory that `last` does
    // not name.
    const kept = try accounts.create();
    const left = try accounts.create();
    accounts.removeOthers(kept);
    _ = try accounts.handle.statFile(testing.io, &kept, .{});
    try testing.expectError(error.FileNotFound, accounts.handle.statFile(testing.io, &left, .{}));
}
