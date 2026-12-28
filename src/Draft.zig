//! What the user left unsent in a room: a message, a reply or an edit. Its
//! JSON is what the disk keeps between runs, so a field that is renamed is
//! one that the drafts of the last run lose.

const Draft = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Emoticon = @import("Formatted.zig").markdown.Emoticon;

text: []const u8 = "",
/// Where the caret stands in `text`, and the end of the selection that
/// stays, as in `zui.edit.Field`.
caret: usize = 0,
anchor: usize = 0,
/// The custom emoticons that `text` names.
emoticons: []const Emoticon = &.{},
/// The message it replies to or edits, by event id. At most one of the two
/// is set.
reply_to: ?[]const u8 = null,
editing: ?[]const u8 = null,

pub fn isEmpty(draft: Draft) bool {
    return draft.text.len == 0 and draft.reply_to == null and draft.editing == null;
}

/// Caller owns the returned bytes.
pub fn toJson(draft: Draft, gpa: Allocator) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, draft, .{ .emit_null_optional_fields = false });
}

/// Reads what `toJson` wrote. The strings of the draft live in `arena`.
pub fn fromJson(arena: Allocator, json: []const u8) std.json.ParseError(std.json.Scanner)!Draft {
    return std.json.parseFromSliceLeaky(Draft, arena, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

/// A copy whose strings live in `arena`.
pub fn clone(draft: Draft, arena: Allocator) Allocator.Error!Draft {
    var kept = draft;
    kept.text = try arena.dupe(u8, draft.text);
    if (draft.reply_to) |id| kept.reply_to = try arena.dupe(u8, id);
    if (draft.editing) |id| kept.editing = try arena.dupe(u8, id);
    const emoticons = try arena.dupe(Emoticon, draft.emoticons);
    for (emoticons) |*emoticon| {
        emoticon.key = try arena.dupe(u8, emoticon.key);
        emoticon.image.source = try arena.dupe(u8, emoticon.image.source);
        emoticon.image.alt = try arena.dupe(u8, emoticon.image.alt);
        emoticon.image.title = try arena.dupe(u8, emoticon.image.title);
    }
    kept.emoticons = emoticons;
    return kept;
}

const testing = std.testing;

test "a draft reads from its JSON as it was, and one of a later version reads as far as it is known" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const draft: Draft = .{
        .text = "so :cat: \"日本\"\n",
        .caret = 9,
        .anchor = 3,
        .emoticons = &.{.{ .key = "cat", .image = .{ .source = "mxc://x/1", .alt = "a cat", .title = "cat", .height = 32, .is_emoticon = true } }},
        .editing = "$1",
    };
    try testing.expectEqualDeep(draft, try fromJson(arena, try draft.toJson(arena)));
    try testing.expectEqualDeep(draft, try draft.clone(arena));
    try testing.expectEqualDeep(Draft{ .text = "hi" }, try fromJson(arena, "{\"text\":\"hi\",\"thread\":\"$2\"}"));
    try testing.expectError(error.SyntaxError, fromJson(arena, "{\"text\":}"));
}
