//! What the user writes of a pack before it is saved: its name, what its
//! images are for, and each image's shortcode and description. It draws
//! nothing: the state holds it, and `PackPage` declares its fields.

const PackEditor = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Model = @import("../Model.zig");
const Pack = Model.Pack;
const Room = Model.Room;
const Source = @import("../media.zig").Source;
const State = @import("State.zig");

gpa: Allocator,
/// Holds the strings of the pack as it was, and the paths of the pictures
/// added.
arena_state: std.heap.ArenaAllocator,
place: Pack.Place,
is_new: bool,
name: State.Text = .{},
/// The name the pack gave itself, or empty for none.
old_name: []const u8 = "",
usages: Pack.Usages = .full,
old_usages: Pack.Usages = .full,
/// Whether a new pack goes to every room.
is_everywhere: bool = true,
/// The images, those of the pack first. Each stays where it is in memory,
/// since the fields of a frame point into it.
entries: std.ArrayList(*Entry) = .empty,
/// The shortcodes of the images taken away.
removed: std.ArrayList([]const u8) = .empty,
/// `Model.PackSave.done` when the user asked to save or to delete the
/// pack, until it went through or failed.
asked: ?u32 = null,
/// Whether what the user asked is to delete it.
is_deleting: bool = false,

pub const Entry = struct {
    /// A number that no other picture of any editor has.
    serial: u32,
    /// The image as the pack has it, or null for one the user added.
    old: ?Pack.Image = null,
    picture: Room.Picture,
    shortcode: State.Text = .{},
    body: State.Text = .{},
    fault: ?Fault = null,

    fn isChanged(entry: *const Entry) bool {
        const old = entry.old orelse return true;
        return !std.mem.eql(u8, old.shortcode, entry.shortcode.bytes.items) or !std.mem.eql(u8, old.body orelse "", entry.description() orelse "");
    }

    /// What the description says, or null for nothing.
    fn description(entry: *const Entry) ?[]const u8 {
        const words = std.mem.trim(u8, entry.body.bytes.items, " ");
        return if (words.len != 0) words else null;
    }
};

/// What is wrong with an image's shortcode.
pub const Fault = enum {
    /// It has no letter, or one that the specification does not allow.
    malformed,
    /// Another image of the pack has it too.
    taken,

    pub fn message(fault: Fault) []const u8 {
        return switch (fault) {
            .malformed => "A name has only the letters A to Z, digits, hyphens and underscores.",
            .taken => "Two pictures have this name.",
        };
    }
};

/// An editor of a new pack for the room with the id `room_id`.
pub fn initNew(gpa: Allocator, room_id: []const u8) Allocator.Error!PackEditor {
    var editor: PackEditor = .{ .gpa = gpa, .arena_state = .init(gpa), .place = .{}, .is_new = true };
    errdefer editor.deinit();
    editor.place = try (Pack.Place{ .room_id = room_id }).clone(editor.arena_state.allocator());
    return editor;
}

/// An editor of `pack`, whose images take the numbers from `serial` on.
pub fn init(gpa: Allocator, pack: *const Pack, serial: *u32) Allocator.Error!PackEditor {
    var editor: PackEditor = .{ .gpa = gpa, .arena_state = .init(gpa), .place = .{}, .is_new = false };
    errdefer editor.deinit();
    const old = try pack.clone(editor.arena_state.allocator());
    editor.place = old.place;
    editor.old_name = if (old.is_named) old.name else "";
    try editor.name.set(gpa, editor.old_name);
    editor.usages = old.usages;
    editor.old_usages = old.usages;
    for (old.images) |image| {
        const entry = try editor.add(.{
            .serial = serial.*,
            .old = image,
            .picture = .{ .source = .{ .url = image.source }, .width = image.width, .height = image.height },
        });
        serial.* +%= 1;
        try entry.shortcode.set(gpa, image.shortcode);
        if (image.body) |body| try entry.body.set(gpa, body);
        // With the caret at its start, a field too narrow for its text
        // shows how the text begins.
        entry.shortcode.field = .{};
        entry.body.field = .{};
    }
    return editor;
}

pub fn deinit(editor: *PackEditor) void {
    for (editor.entries.items) |entry| editor.free(entry);
    editor.entries.deinit(editor.gpa);
    editor.removed.deinit(editor.gpa);
    editor.name.deinit(editor.gpa);
    editor.arena_state.deinit();
    editor.* = undefined;
}

fn free(editor: *PackEditor, entry: *Entry) void {
    entry.shortcode.deinit(editor.gpa);
    entry.body.deinit(editor.gpa);
    editor.gpa.destroy(entry);
}

fn add(editor: *PackEditor, entry: Entry) Allocator.Error!*Entry {
    try editor.entries.ensureUnusedCapacity(editor.gpa, 1);
    const kept = try editor.gpa.create(Entry);
    kept.* = entry;
    editor.entries.appendAssumeCapacity(kept);
    return kept;
}

/// Adds the picture at `path` as number `serial`, under a shortcode made of
/// its file's name that no other image has.
pub fn addFile(editor: *PackEditor, path: []const u8, serial: u32) Allocator.Error!void {
    var buffer: [Pack.shortcode_max]u8 = undefined;
    const wanted = Pack.shortcodeOf(&buffer, path);
    var numbered: [Pack.shortcode_max]u8 = undefined;
    var shortcode = wanted;
    var number: u32 = 2;
    while (editor.find(shortcode) != null) : (number += 1) {
        var digits: [12]u8 = undefined;
        const suffix = std.mem.print(&digits, "_{d}", .{number}) catch unreachable;
        const kept = wanted[0..@min(wanted.len, numbered.len - suffix.len)];
        shortcode = std.mem.print(&numbered, "{s}{s}", .{ kept, suffix }) catch unreachable;
    }
    const source: Source = .{ .local = try editor.arena_state.allocator().dupe(u8, path) };
    const entry = try editor.add(.{ .serial = serial, .picture = .{ .source = source, .width = 0, .height = 0 } });
    try entry.shortcode.set(editor.gpa, shortcode);
}

fn find(editor: *const PackEditor, shortcode: []const u8) ?*Entry {
    return for (editor.entries.items) |entry| {
        if (std.mem.eql(u8, entry.shortcode.bytes.items, shortcode)) break entry;
    } else null;
}

/// Takes away the image at `index`.
pub fn remove(editor: *PackEditor, index: usize) Allocator.Error!void {
    const entry = editor.entries.items[index];
    if (entry.old) |old| try editor.removed.append(editor.gpa, old.shortcode);
    _ = editor.entries.orderedRemove(index);
    editor.free(entry);
}

/// Whether anything differs from the pack as it was.
pub fn isChanged(editor: *const PackEditor) bool {
    if (editor.is_new) return editor.entries.items.len != 0 or editor.trimmedName().len != 0;
    if (editor.removed.items.len != 0 or !editor.usages.eql(editor.old_usages)) return true;
    if (!std.mem.eql(u8, editor.trimmedName(), editor.old_name)) return true;
    return for (editor.entries.items) |entry| {
        if (entry.isChanged()) break true;
    } else false;
}

fn trimmedName(editor: *const PackEditor) []const u8 {
    return std.mem.trim(u8, editor.name.bytes.items, " ");
}

/// Sets the fault of each image. Returns whether the pack can be saved: it
/// has an image and a change, and no shortcode that the user gave has a
/// fault. One that was malformed already stays as long as the user leaves
/// it, since another client may have made it.
pub fn check(editor: *PackEditor) Allocator.Error!bool {
    var seen: std.hash_map.String(*Entry) = .empty;
    defer seen.deinit(editor.gpa);
    try seen.ensureTotalCapacity(editor.gpa, @intCast(editor.entries.items.len));
    var can_save = editor.entries.items.len != 0;
    for (editor.entries.items) |entry| {
        const shortcode = entry.shortcode.bytes.items;
        entry.fault = if (Pack.isShortcode(shortcode)) null else .malformed;
        const is_kept = if (entry.old) |old| std.mem.eql(u8, old.shortcode, shortcode) else false;
        if (entry.fault != null and !is_kept) can_save = false;
        const slot = seen.getOrPutAssumeCapacity(shortcode);
        if (slot.found_existing) {
            slot.value_ptr.*.fault = .taken;
            entry.fault = .taken;
            can_save = false;
        } else slot.value_ptr.* = entry;
    }
    return can_save and editor.isChanged();
}

/// What the user changed, whose list `arena` holds. The strings are the
/// editor's.
pub fn edit(editor: *const PackEditor, arena: Allocator) Allocator.Error!Pack.Edit {
    var changes: std.ArrayList(Pack.Edit.Change) = .empty;
    try changes.ensureTotalCapacity(arena, editor.removed.items.len + editor.entries.items.len);
    for (editor.removed.items) |shortcode| changes.appendAssumeCapacity(.{ .remove = shortcode });
    for (editor.entries.items) |entry| {
        if (!entry.isChanged()) continue;
        const shortcode = entry.shortcode.bytes.items;
        const body = entry.description();
        changes.appendAssumeCapacity(if (entry.old) |old|
            .{ .edit = .{ .was = old.shortcode, .shortcode = shortcode, .body = body } }
        else
            .{ .add = .{ .serial = entry.serial, .shortcode = shortcode, .body = body, .picture = .{ .local = entry.picture.source.?.local } } });
    }
    const name = editor.trimmedName();
    return .{
        .name = if (std.mem.eql(u8, name, editor.old_name)) null else name,
        .usages = if (editor.usages.eql(editor.old_usages)) null else editor.usages,
        .changes = changes.items,
    };
}

const testing = std.testing;

test "files get shortcodes of their names, each its own" {
    var editor: PackEditor = try .initNew(testing.allocator, "!a:x");
    defer editor.deinit();
    try testing.expect(!editor.isChanged());
    try testing.expect(!try editor.check());
    const long = "/" ++ @as([Pack.shortcode_max]u8, @splat('n')) ++ ".png";
    for ([_][]const u8{ "/one/cat wave.png", "/two/cat-wave.png", "/three/cat wave.webp", long, long }, 0..) |path, i| try editor.addFile(path, @intCast(i));
    const names = [_][]const u8{ "cat_wave", "cat-wave", "cat_wave_2", long[1..][0..Pack.shortcode_max], long[1..][0 .. Pack.shortcode_max - 2] ++ "_2" };
    for (names, editor.entries.items) |name, entry| try testing.expectEqualStrings(name, entry.shortcode.bytes.items);
    try testing.expect(try editor.check());
}

test "an editor gives only what changed, and keeps a malformed name it found" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var serial: u32 = 5;
    const pack: Pack = .{ .place = .{ .room_id = "!a:x", .state_key = "cats" }, .name = "Room", .is_named = false, .images = &.{
        .{ .shortcode = "old name", .source = "mxc://x/1", .body = "one" },
        .{ .shortcode = "two", .source = "mxc://x/2" },
        .{ .shortcode = "three", .source = "mxc://x/3" },
    } };
    var editor: PackEditor = try .init(testing.allocator, &pack, &serial);
    defer editor.deinit();
    try testing.expectEqual(8, serial);
    try testing.expectEqualStrings("", editor.name.bytes.items);
    try testing.expect(!try editor.check());
    try testing.expectEqual(Fault.malformed, editor.entries.items[0].fault.?);

    // A description alone changes, and the malformed name may stay.
    try editor.entries.items[0].body.set(testing.allocator, " first ");
    try testing.expect(try editor.check());
    const one = try editor.edit(arena);
    try testing.expectEqual(1, one.changes.len);
    try testing.expectEqualStrings("first", one.changes[0].edit.body.?);
    try testing.expectEqual(null, one.name);
    try testing.expectEqual(null, one.usages);

    // A malformed name that the user writes may not, nor one twice.
    try editor.entries.items[1].shortcode.set(testing.allocator, "b c");
    try testing.expect(!try editor.check());
    try editor.entries.items[1].shortcode.set(testing.allocator, "three");
    try testing.expect(!try editor.check());
    try testing.expectEqual(Fault.taken, editor.entries.items[1].fault.?);
    try testing.expectEqual(Fault.taken, editor.entries.items[2].fault.?);

    // The name of an image taken away is free.
    try editor.remove(2);
    try editor.addFile("/tmp/new.png", 9);
    editor.usages = .initOne(.sticker);
    try editor.name.set(testing.allocator, "Cats ");
    try testing.expect(try editor.check());
    const all = try editor.edit(arena);
    try testing.expectEqualStrings("Cats", all.name.?);
    try testing.expect(all.usages.?.eql(.initOne(.sticker)));
    try testing.expectEqual(4, all.changes.len);
    try testing.expectEqualStrings("three", all.changes[0].remove);
    try testing.expectEqualStrings("two", all.changes[2].edit.was);
    try testing.expectEqual(9, all.changes[3].add.serial);
    try testing.expectEqualStrings("/tmp/new.png", all.changes[3].add.picture.local);
}
