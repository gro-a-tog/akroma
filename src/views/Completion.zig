//! The custom emoticons of a draft: those its text names, each picked by
//! the user, and those the composer offers while the user types a name. A
//! shortcode is no picture until the user picks one for it, since the
//! packs of two rooms may use it for two.

const Completion = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const zui = @import("zui");
const Model = @import("../Model.zig");
const Pack = Model.Pack;
const Room = Model.Room;
const Formatted = Model.Formatted;
const Emoticon = Formatted.markdown.Emoticon;
const State = @import("State.zig");

gpa: Allocator,
/// Holds the strings of `picks`.
arena_state: std.heap.ArenaAllocator,
/// What the names in the draft stand for.
picks: std.ArrayList(Emoticon) = .empty,
/// What the list offers for the name at the caret, best first. The list
/// shows while there is any.
offers: std.ArrayList(Offer) = .empty,
/// The offer that a pick takes.
selected: usize = 0,
/// The part of the draft that a pick replaces.
name: ?zui.edit.Field.Range = null,
/// Where the draft's caret stood when the user asked for every emoticon,
/// so that what is typed from there on is a name with no colon.
asked_at: ?usize = null,
/// Where the name starts whose list the user closed, which keeps it closed
/// until the caret leaves that name.
closed_at: ?usize = null,

/// An emoticon of a pack that the model holds.
pub const Offer = struct {
    pack: *const Pack,
    image: *const Pack.Image,
};

/// The fewest letters after a colon that open the list, so that a `:D` or
/// a `:p` opens none.
const least_typed = 2;

pub fn init(gpa: Allocator) Completion {
    return .{ .gpa = gpa, .arena_state = .init(gpa) };
}

pub fn deinit(completion: *Completion) void {
    completion.picks.deinit(completion.gpa);
    completion.offers.deinit(completion.gpa);
    completion.arena_state.deinit();
    completion.* = undefined;
}

/// Forgets what the draft named, and closes the list.
pub fn clear(completion: *Completion) void {
    completion.picks.clearRetainingCapacity();
    _ = completion.arena_state.reset(.retain_capacity);
    completion.offers.clearRetainingCapacity();
    completion.selected = 0;
    completion.name = null;
    completion.asked_at = null;
    completion.closed_at = null;
}

pub fn isOpen(completion: *const Completion) bool {
    return completion.offers.items.len != 0;
}

/// Fills `offers` for the name at the caret of `draft`, from the packs a
/// message to `r` may use. Its cost grows with the emoticons, and only
/// while there is a name.
pub fn update(completion: *Completion, model: *const Model, r: *const Room, draft: *const State.Text) Allocator.Error!void {
    completion.offers.clearRetainingCapacity();
    const text = draft.bytes.items;
    const name = completion.find(text, draft.field) orelse {
        completion.name = null;
        completion.closed_at = null;
        return;
    };
    completion.name = name;
    if (completion.closed_at) |closed| {
        if (closed == name.start) return;
        completion.closed_at = null;
    }
    const typed = std.mem.trimStart(u8, text[name.start..name.end], ":");
    // A name with its second colon asks for the emoticons of just that name.
    const whole = std.mem.cutSuffix(u8, typed, ":");
    for ([_]bool{ true, false }) |is_prefix| {
        var packs = model.packsFor(r);
        while (packs.next()) |pack| for (pack.images) |*image| {
            if (!image.usages.contains(.emoticon)) continue;
            const is_offered = if (whole) |shortcode|
                is_prefix and std.mem.eql(u8, image.shortcode, shortcode)
            else if (std.ascii.findIgnoreCase(image.shortcode, typed)) |at|
                (at == 0) == is_prefix
            else
                false;
            if (is_offered) try completion.offers.append(completion.gpa, .{ .pack = pack, .image = image });
        };
    }
    completion.selected = @min(completion.selected, completion.offers.items.len -| 1);
}

/// The part of `text` that names an emoticon and ends at the caret: a colon
/// that follows no letter, with the letters after it, or what was typed
/// since `ask`.
fn find(completion: *Completion, text: []const u8, field: zui.edit.Field) ?zui.edit.Field.Range {
    const selection = field.selection(text);
    if (selection.len() != 0 or field.preedit != null) return null;
    const caret = selection.start;
    if (completion.asked_at) |start| {
        if (start <= caret and std.mem.findAny(u8, text[start..caret], " \n") == null) return .{ .start = start, .end = caret };
        completion.asked_at = null;
    }
    // The caret stands at the end of a word.
    if (caret < text.len and isShortcodeLetter(text[caret])) return null;
    const is_whole = caret > 0 and text[caret - 1] == ':';
    const letters_end = caret - @intFromBool(is_whole);
    var start = letters_end;
    while (start > 0 and isShortcodeLetter(text[start - 1])) start -= 1;
    if (letters_end - start < least_typed or !isWordLetter(text[start])) return null;
    if (start == 0 or text[start - 1] != ':') return null;
    start -= 1;
    if (start > 0 and (text[start - 1] == ':' or std.ascii.isAlphanumeric(text[start - 1]))) return null;
    // A name the user picked an emoticon for is done.
    if (is_whole and completion.findKey(text[start + 1 .. letters_end]) != null) return null;
    return .{ .start = start, .end = caret };
}

fn isShortcodeLetter(c: u8) bool {
    return isWordLetter(c) or c == '-';
}

/// A letter outside ASCII counts too, since a shortcode may not keep to its
/// grammar.
fn isWordLetter(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or !std.ascii.isAscii(c);
}

/// Opens the list with every emoticon, or with those of the name that is
/// typed after this.
pub fn ask(completion: *Completion, draft: *State.Text) void {
    const text = draft.bytes.items;
    const caret = draft.field.selection(text).end;
    draft.field.moveTo(text, caret, .collapse);
    completion.asked_at = caret;
    completion.closed_at = null;
    completion.selected = 0;
}

/// Closes the list, until the user types another name or asks for it.
pub fn close(completion: *Completion) void {
    if (completion.asked_at == null) completion.closed_at = if (completion.name) |name| name.start else null;
    completion.asked_at = null;
    completion.offers.clearRetainingCapacity();
}

/// Moves the selection by one offer, from an end of the list to the other.
pub fn move(completion: *Completion, direction: enum { next, previous }) void {
    const count = completion.offers.items.len;
    if (count == 0) return;
    completion.selected = switch (direction) {
        .next => (completion.selected + 1) % count,
        .previous => (completion.selected + count - 1) % count,
    };
}

/// Puts the offer at `index` in `draft`, in place of the name at the caret
/// and with a space after it, and closes the list.
pub fn pick(completion: *Completion, draft: *State.Text, index: usize) Allocator.Error!void {
    const offer = completion.offers.items[index];
    const name = completion.name.?;
    const key = try completion.keyOf(offer);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(completion.gpa);
    try scratch.print(completion.gpa, ":{s}:", .{key});
    const rest = draft.bytes.items[name.end..];
    if (rest.len == 0 or !std.ascii.isWhitespace(rest[0])) try scratch.append(completion.gpa, ' ');
    draft.field.moveTo(draft.bytes.items, name.start, .collapse);
    draft.field.moveTo(draft.bytes.items, name.end, .extend);
    try draft.field.insert(completion.gpa, &draft.bytes, scratch.items);
    completion.asked_at = null;
    completion.closed_at = null;
    completion.selected = 0;
    completion.offers.clearRetainingCapacity();
}

/// The name that stands for `offer` in the draft: its shortcode, or, where
/// that stands for another picture, the shortcode and its pack's name.
fn keyOf(completion: *Completion, offer: Offer) Allocator.Error![]const u8 {
    for (completion.picks.items) |known| {
        if (std.mem.eql(u8, known.image.source, offer.image.source) and std.mem.eql(u8, known.image.title, offer.image.shortcode)) return known.key;
    }
    const arena = completion.arena_state.allocator();
    var key = try arena.dupe(u8, offer.image.shortcode);
    var count: usize = 1;
    while (completion.findKey(key) != null) : (count += 1) {
        const slug = try slugOf(arena, offer.pack.name);
        key = if (count == 1)
            try arena.print("{s}/{s}", .{ offer.image.shortcode, slug })
        else
            try arena.print("{s}/{s}-{d}", .{ offer.image.shortcode, slug, count });
    }
    const image = offer.image.emoticon();
    try completion.add(key, image);
    return key;
}

/// Has the names in the draft stand for `picks` again, as they did when the
/// program last ran.
pub fn restore(completion: *Completion, picks: []const Emoticon) Allocator.Error!void {
    for (picks) |each| try completion.add(try completion.arena_state.allocator().dupe(u8, each.key), each.image);
}

fn add(completion: *Completion, key: []const u8, image: Formatted.Image) Allocator.Error!void {
    const arena = completion.arena_state.allocator();
    var kept = image;
    kept.source = try arena.dupe(u8, image.source);
    kept.alt = try arena.dupe(u8, image.alt);
    kept.title = try arena.dupe(u8, image.title);
    try completion.picks.append(completion.gpa, .{ .key = key, .image = kept });
}

fn findKey(completion: *const Completion, key: []const u8) ?usize {
    for (completion.picks.items, 0..) |known, i| {
        if (std.mem.eql(u8, known.key, key)) return i;
    }
    return null;
}

/// `name` in small letters, with a `_` for each run of what no shortcode
/// holds.
fn slugOf(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var slug: std.ArrayList(u8) = .empty;
    for (name) |c| {
        if (std.ascii.isAlphanumeric(c) or !std.ascii.isAscii(c)) {
            try slug.append(arena, std.ascii.toLower(c));
        } else if (slug.items.len != 0 and slug.getLast() != '_') try slug.append(arena, '_');
    }
    const trimmed = std.mem.trimEnd(u8, slug.items, "_");
    return if (trimmed.len != 0) trimmed else "pack";
}

/// Has the names in `body` stand for the emoticons of `formatted` again,
/// which are the same message. They come in one order in both, so each
/// emoticon takes the next name that begins as its title does.
pub fn recall(completion: *Completion, body: []const u8, formatted: Formatted) Allocator.Error!void {
    var rest = body;
    for (formatted.nodes) |node| {
        if (node.kind != .image) continue;
        const image = formatted.images[node.number];
        if (!image.is_emoticon) continue;
        // Some clients write the colons in the title.
        const shortcode = std.mem.trim(u8, if (image.title.len != 0) image.title else image.alt, ":");
        if (shortcode.len == 0) continue;
        const key = nextKey(rest, shortcode) orelse continue;
        rest = rest[key.ptr - rest.ptr + key.len + 1 ..];
        if (completion.findKey(key) != null) continue;
        var kept = image;
        kept.title = shortcode;
        kept.height = Pack.emoticon_height;
        kept.width = null;
        try completion.add(try completion.arena_state.allocator().dupe(u8, key), kept);
    }
}

/// The first name between two colons in `text` that is `shortcode`, alone
/// or with the name of a pack after it. The result is a slice of `text`.
fn nextKey(text: []const u8, shortcode: []const u8) ?[]const u8 {
    var rest = text;
    while (std.mem.findScalar(u8, rest, ':')) |colon| {
        rest = rest[colon + 1 ..];
        const after = std.mem.cutPrefix(u8, rest, shortcode) orelse continue;
        const end = std.mem.findScalar(u8, after, ':') orelse continue;
        if (end != 0 and (after[0] != '/' or std.mem.findAny(u8, after[0..end], " \n") != null)) continue;
        return rest[0 .. shortcode.len + end];
    }
    return null;
}

const testing = std.testing;

const cats: Pack = .{ .place = .{ .room_id = "!a:x", .state_key = "cats" }, .name = "Cats", .images = &.{
    .{ .shortcode = "cat_wave", .source = "mxc://x/1", .body = "a waving cat" },
    .{ .shortcode = "big_cat", .source = "mxc://x/2" },
    .{ .shortcode = "party", .source = "mxc://x/3" },
    .{ .shortcode = "party_cat", .source = "mxc://x/6", .usages = .initOne(.sticker) },
} };
const club: Pack = .{ .place = .{ .room_id = "!a:x" }, .name = "The Zig Club!", .images = &.{
    .{ .shortcode = "party", .source = "mxc://x/4" },
    .{ .shortcode = "Zig", .source = "mxc://x/5" },
} };

/// A draft in a room of the packs `cats` and `club`.
const Fixture = struct {
    model: Model,
    room: *Room,
    completion: Completion,
    draft: State.Text = .{},

    fn init(f: *Fixture) !void {
        f.* = .{ .model = .init(testing.allocator), .room = undefined, .completion = .init(testing.allocator) };
        f.room = try f.model.addRoom(.{ .id = "!a:x", .name = "A" });
        try f.model.setPacks(&.{cats});
        try f.model.setRoomPacks(f.room, &.{club});
    }

    fn deinit(f: *Fixture) void {
        f.draft.bytes.deinit(testing.allocator);
        f.completion.deinit();
        f.model.deinit();
    }

    fn update(f: *Fixture) !void {
        try f.completion.update(&f.model, f.room, &f.draft);
    }

    /// Types `text` at the caret.
    fn typeText(f: *Fixture, text: []const u8) !void {
        try f.draft.field.insert(testing.allocator, &f.draft.bytes, text);
        try f.update();
    }

    fn expectOffers(f: *const Fixture, sources: []const []const u8) !void {
        try testing.expectEqual(sources.len, f.completion.offers.items.len);
        for (sources, f.completion.offers.items) |source, offer| try testing.expectEqualStrings(source, offer.image.source);
    }
};

test "a colon and two letters offer the emoticons that hold them, those that begin so first" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.typeText("so :C");
    try testing.expect(!f.completion.isOpen());
    try f.typeText("a");
    try f.expectOffers(&.{ "mxc://x/1", "mxc://x/2" });
    try f.typeText("t_");
    try f.expectOffers(&.{"mxc://x/1"});
    try f.completion.pick(&f.draft, 0);
    try testing.expectEqualStrings("so :cat_wave: ", f.draft.bytes.items);
    try f.update();
    try testing.expect(!f.completion.isOpen());

    // A name picked before stays shut, and one only typed offers what has
    // just that name.
    try testing.expect(f.draft.field.delete(&f.draft.bytes, .backward));
    try f.update();
    try testing.expect(!f.completion.isOpen());
    try f.typeText(" :party:");
    try f.expectOffers(&.{ "mxc://x/3", "mxc://x/4" });
    try f.typeText(" :PARTY:");
    try testing.expect(!f.completion.isOpen());
}

test "no list opens inside a word, a time or a path, nor while text is selected" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_][]const u8{ "12:30zig", "std::zig", "a:zig", ":-zig", "https://zig", ":zi g", "zig" }) |text| {
        try f.draft.set(testing.allocator, text);
        try f.update();
        try testing.expect(!f.completion.isOpen());
    }
    for ([_][]const u8{ ":zig", "(:zig", "今天:zig", "*:zig", "\n:zig" }) |text| {
        try f.draft.set(testing.allocator, text);
        try f.update();
        try testing.expect(f.completion.isOpen());
    }
    f.draft.field.selectAll(f.draft.bytes.items);
    try f.update();
    try testing.expect(!f.completion.isOpen());
}

test "a closed list stays closed for its name, and opens for the next" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.typeText(":ca");
    f.completion.close();
    try f.typeText("t");
    try testing.expect(!f.completion.isOpen());
    try f.typeText(" :zi");
    try testing.expect(f.completion.isOpen());
    try testing.expectEqual(null, f.completion.closed_at);
}

test "asked for, the list holds every emoticon, and what is typed after narrows it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.typeText("hello world");
    f.draft.field.moveTo(f.draft.bytes.items, 5, .collapse);
    f.completion.ask(&f.draft);
    try f.update();
    try f.expectOffers(&.{ "mxc://x/1", "mxc://x/2", "mxc://x/3", "mxc://x/4", "mxc://x/5" });
    f.completion.move(.previous);
    try testing.expectEqual(4, f.completion.selected);
    f.completion.move(.next);
    try testing.expectEqual(0, f.completion.selected);
    try f.typeText("zi");
    try f.expectOffers(&.{"mxc://x/5"});
    try f.completion.pick(&f.draft, 0);
    try testing.expectEqualStrings("hello:Zig: world", f.draft.bytes.items);
    try testing.expectEqual(null, f.completion.asked_at);
}

test "a shortcode of two packs stands for one picture, and the other names its pack" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_]usize{ 0, 1, 0, 1 }) |index| {
        try f.typeText(":party");
        try f.completion.pick(&f.draft, index);
    }
    try testing.expectEqualStrings(":party: :party/the_zig_club: :party: :party/the_zig_club: ", f.draft.bytes.items);
    try testing.expectEqual(2, f.completion.picks.items.len);
    try testing.expectEqualStrings("mxc://x/4", f.completion.picks.items[1].image.source);
    try testing.expectEqualStrings("party", f.completion.picks.items[1].image.title);

    // The message says which was which when it is edited.
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const tree = (try Formatted.markdown.parse(scratch.allocator(), f.draft.bytes.items, f.completion.picks.items)).?;
    var again: Completion = .init(testing.allocator);
    defer again.deinit();
    try again.recall(f.draft.bytes.items, tree);
    try testing.expectEqual(2, again.picks.items.len);
    for (f.completion.picks.items, again.picks.items) |a, b| {
        try testing.expectEqualStrings(a.key, b.key);
        try testing.expectEqualStrings(a.image.source, b.image.source);
    }
}

test "an emoticon that another client sent is recalled by its title, and one its body does not name is not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const tree = try Formatted.html.parse(arena_state.allocator(),
        \\<img data-mx-emoticon src="mxc://x/8" title="gone"> <img data-mx-emoticon src="mxc://x/9" alt=":other:" title=":other:" width="20" height="20">
    );
    var completion: Completion = .init(testing.allocator);
    defer completion.deinit();
    try completion.recall("a: b :other: then", tree);
    try testing.expectEqual(1, completion.picks.items.len);
    try testing.expectEqualStrings("other", completion.picks.items[0].key);
    try testing.expectEqualStrings("other", completion.picks.items[0].image.title);
    try testing.expectEqual(32, completion.picks.items[0].image.height.?);
}
