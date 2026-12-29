//! Where the client keeps each account between runs: a directory under
//! `$XDG_DATA_HOME/akroma/`, named at random, which holds matrix-sdk's
//! store and the drafts, and the file `last`, which names the account opened
//! at launch. The account's pickle key encrypts both, and lives in the Secret
//! Service, or else in a file, so directories are 0700 and files 0600.
//! One client at a time has the accounts open, since two on one account
//! would encrypt with the same keys, and the others drop such messages.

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
/// The exclusive lock on `lock` in the directory.
lock: Io.File,

/// An account's directory: 16 hex digits.
pub const Name = [16]u8;
/// A pickle key: the 64 hex digits of 32 random bytes, so that a Secret
/// Service keeps it as text.
pub const Key = [64]u8;

/// What the Secret Service keeps the pickle key under, beside the
/// account's name.
pub const application = "io.github.gro_a_tog.Akroma";

/// The directory in the data home.
const dir_name = "akroma";
/// The directory of the versions before the client was named Akroma.
const former_dir_name = "matrix-chat";

const dir_permissions: Io.File.Permissions = .fromMode(0o700);
const file_permissions: Io.File.Permissions = .fromMode(0o600);
const store_file = "store.db";
const key_file = "pickle-key";
const last_file = "last";
const lock_file = "lock";

/// The variables of the XDG Base Directory Specification that place the
/// directory.
pub const Environment = struct {
    /// `$XDG_DATA_HOME`
    data_home: ?[]const u8 = null,
    /// `$HOME`, whose `.local/share` stands in for an unset, empty or
    /// relative `$XDG_DATA_HOME`.
    home: ?[]const u8 = null,

    /// Whether the accounts are in the user's own data home, which is
    /// `$HOME/.local/share`, and not in one that a run was given.
    pub fn isDefault(environment: Environment) bool {
        const data_home = environment.data_home orelse return true;
        if (!Io.Dir.path.isAbsolute(data_home)) return true;
        const home = std.mem.trimEnd(u8, environment.home orelse return false, "/");
        const rest = std.mem.cutPrefix(u8, data_home, home) orelse return false;
        return std.mem.eql(u8, std.mem.trimEnd(u8, rest, "/"), "/.local/share");
    }
};

pub const OpenError = Io.Dir.CreateDirPathOpenError || Io.Dir.SetFilePermissionsError || Io.File.OpenError || Allocator.Error || error{NoDataHome};

/// Opens the directory of the accounts, which it makes when it is missing,
/// and takes from everyone else what they may do in it. The directory of the
/// former name becomes it, unless it holds something already. Fails with
/// `error.WouldBlock` while another client has the accounts open.
pub fn open(gpa: Allocator, io: Io, environment: Environment) OpenError!Accounts {
    const data_home = environment.data_home orelse "";
    const parent = if (Io.Dir.path.isAbsolute(data_home))
        try gpa.dupe(u8, data_home)
    else if (environment.home) |home|
        try Io.Dir.path.join(gpa, &.{ home, ".local", "share" })
    else
        return error.NoDataHome;
    defer gpa.free(parent);
    const path = try Io.Dir.path.join(gpa, &.{ parent, dir_name });
    errdefer gpa.free(path);
    const former_path = try Io.Dir.path.join(gpa, &.{ parent, former_dir_name });
    defer gpa.free(former_path);
    Io.Dir.renameAbsolute(former_path, path, io) catch |err| switch (err) {
        error.FileNotFound, error.DirNotEmpty => {},
        error.Canceled => |e| return e,
        else => log.warn("the accounts stay in {s}: {t}", .{ former_path, err }),
    };
    const handle = try Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = dir_permissions });
    errdefer handle.close(io);
    // By its path, since the handle is one that names the directory and
    // cannot change it.
    try Io.Dir.cwd().setFilePermissions(io, path, dir_permissions, .{});
    const lock = try handle.createFile(io, lock_file, .{
        .truncate = false,
        .permissions = file_permissions,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    return .{ .io = io, .path = path, .handle = handle, .lock = lock };
}

/// Closes the directory, which another client may open from then on.
pub fn close(accounts: *Accounts, gpa: Allocator) void {
    accounts.lock.close(accounts.io);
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
/// server did not answer, or one that did not open and that a later sign-in
/// replaced. The client keeps one account at a time, and `last` names it.
pub fn removeOthers(accounts: *Accounts, kept: ?Name) void {
    const io = accounts.io;
    var dir = accounts.handle.openDir(io, ".", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory or entry.name.len != @sizeOf(Name) or !isHex(entry.name)) continue;
        if (kept) |name| if (std.mem.eql(u8, entry.name, &name)) continue;
        log.info("deleting the account {s}, which is not the last that signed in", .{entry.name});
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

/// What the Secret Service keeps the pickle key of `name` under. The
/// account is last, and finds the key alone, since its name is random. The
/// values point into `name`.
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

    const store_path = try accounts.storePath(testing.allocator, name);
    defer testing.allocator.free(store_path);
    for ([_][]const u8{ accounts.path, Io.Dir.path.dirname(store_path).? }) |path| {
        const stat = try Io.Dir.cwd().statFile(testing.io, path, .{});
        try testing.expectEqual(0o700, stat.permissions.toMode() & 0o777);
    }
    var dir = try accounts.handle.openDir(testing.io, &name, .{});
    defer dir.close(testing.io);
    for ([_][]const u8{ store_file, key_file }) |file| {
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

test "one client at a time has the accounts open" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    var first: Accounts = try .open(testing.allocator, io, .{ .data_home = data_home });
    const name = try first.create();
    try testing.expectError(error.WouldBlock, open(testing.allocator, io, .{ .data_home = data_home }));
    first.close(testing.allocator);

    var second: Accounts = try .open(testing.allocator, io, .{ .data_home = data_home });
    defer second.close(testing.allocator);
    second.removeOthers(name);
    _ = try second.handle.statFile(io, &name, .{});
}

test "the user's own data home is the default, however the environment names it" {
    const Case = struct { ?[]const u8, ?[]const u8, bool };
    for ([_]Case{
        .{ null, "/home/me", true },
        .{ "", "/home/me", true },
        .{ "relative", "/home/me", true },
        .{ "/home/me/.local/share", "/home/me", true },
        .{ "/home/me/.local/share/", "/home/me/", true },
        .{ "/home/me/.local/share/other", "/home/me", false },
        .{ "/home/me2/.local/share", "/home/me", false },
        .{ "/tmp/data", "/home/me", false },
        .{ "/tmp/data", null, false },
    }) |case| {
        const environment: Environment = .{ .data_home = case[0], .home = case[1] };
        try testing.expectEqual(case[2], environment.isDefault());
    }
}

test "the directory of the former name is taken over, but never in place of accounts" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_home = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(data_home);
    const name: Name = "0123456789abcdef".*;
    var former = try tmp.dir.createDirPathOpen(io, former_dir_name ++ "/" ++ name, .{});
    try former.writeFile(io, .{ .sub_path = store_file, .data = "a store" });
    former.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = former_dir_name ++ "/" ++ last_file, .data = &name });

    // Twice, since the second launch finds what the first moved.
    for (0..2) |_| {
        var accounts: Accounts = try .open(testing.allocator, io, .{ .data_home = data_home });
        defer accounts.close(testing.allocator);
        try testing.expectEqualStrings(dir_name, Io.Dir.path.basename(accounts.path));
        try testing.expectEqualStrings(&name, &accounts.readLast().?);
        var buffer: [16]u8 = undefined;
        try testing.expectEqualStrings("a store", try accounts.handle.readFile(io, name ++ "/" ++ store_file, &buffer));
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, former_dir_name, .{}));
    }

    // An older version that runs again makes its directory again.
    try tmp.dir.createDir(io, former_dir_name, .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = former_dir_name ++ "/" ++ last_file, .data = "fedcba9876543210" });
    var accounts: Accounts = try .open(testing.allocator, io, .{ .data_home = data_home });
    defer accounts.close(testing.allocator);
    try testing.expectEqualStrings(&name, &accounts.readLast().?);
    try tmp.dir.access(io, former_dir_name ++ "/" ++ last_file, .{});
}
