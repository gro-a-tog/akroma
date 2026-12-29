//! What several views draw the same way: avatars, the language a text is
//! shaped in, tool buttons and text. Colors, materials and type come from
//! the sheet, by class.

const std = @import("std");
const zui = @import("zui");
const Ui = zui.Ui;
const Class = zui.Tape.Class;
const Room = @import("../Room.zig");
const Cache = @import("../media.zig").Cache;
const pictures = @import("pictures.zig");

/// The classes of an avatar of each tint, which `avatar` picks by a hash
/// of the id, so that a person keeps one tint everywhere.
const tints = [_][]const Class{
    &.{ .named("avatar"), .named("tint-0") },
    &.{ .named("avatar"), .named("tint-1") },
    &.{ .named("avatar"), .named("tint-2") },
    &.{ .named("avatar"), .named("tint-3") },
    &.{ .named("avatar"), .named("tint-4") },
    &.{ .named("avatar"), .named("tint-5") },
    &.{ .named("avatar"), .named("tint-6") },
    &.{ .named("avatar"), .named("tint-7") },
};

/// The classes of the name of `sender`, in its avatar's tint.
pub fn senderClasses(sender: []const u8) []const Class {
    return senders[tintOf(sender)];
}

fn tintOf(seed: []const u8) usize {
    return std.hash.Wyhash.hash(0, seed) % tints.len;
}

const senders = [_][]const Class{
    &.{ .named("sender"), .named("tint-0") },
    &.{ .named("sender"), .named("tint-1") },
    &.{ .named("sender"), .named("tint-2") },
    &.{ .named("sender"), .named("tint-3") },
    &.{ .named("sender"), .named("tint-4") },
    &.{ .named("sender"), .named("tint-5") },
    &.{ .named("sender"), .named("tint-6") },
    &.{ .named("sender"), .named("tint-7") },
};

/// Declares the avatar of `name`, with `id` as its element's id: its
/// picture, from `cache` when the server holds it, or its first letter on a
/// tint that `seed`, a user or room id, picks, until the picture came.
pub fn avatar(ui: *Ui, cache: ?*Cache, id: zui.Tape.Id, name: []const u8, seed: []const u8, picture: ?Room.Picture, size: f32) std.mem.Allocator.Error!void {
    const node = ui.open(.{
        .id = id,
        .width = .{ .fixed = size },
        .height = .{ .fixed = size },
        .classes = tints[tintOf(seed)],
    });
    defer ui.close(node);
    if (picture) |shown| {
        const box: zui.style.Box = .{ .width = .{ .fixed = size }, .height = .{ .fixed = size }, .radius = .all(size / 2) };
        switch (try pictures.image(ui, cache, shown, pictures.avatar, box, .{ .fit = .cover })) {
            .shown => return,
            .loading, .failed => {},
        }
    }
    ui.write(initial(name), .{ .size = @round(size * 0.42) });
}

/// The first letter of `name` that is not a sigil, as an avatar shows it:
/// `@ada:example.org` gives "A".
pub fn initial(name: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, name, "@#!+ ");
    if (trimmed.len == 0) return "?";
    const len = std.unicode.utf8ByteSequenceLength(trimmed[0]) catch return "?";
    if (len > trimmed.len) return "?";
    if (len == 1 and std.ascii.isLower(trimmed[0])) return upper[trimmed[0] - 'a' ..][0..1];
    return trimmed[0..len];
}

const upper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";

/// The text spacing that shapes a text in its language, for the tags the
/// demo gives, so that Han takes the forms of Japanese or of Chinese. Null
/// leaves it to zui, which takes the window's languages.
pub fn spacingOf(language: ?[]const u8) ?*const zui.style.TextSpacing {
    const tag = language orelse return null;
    inline for (languages) |known| {
        if (std.mem.eql(u8, tag, known)) return comptime &.{ .variant = .{ .language = .of(known) } };
    }
    return null;
}

const languages = [_][]const u8{ "ja", "zh-Hans", "zh-Hant", "ko" };

/// The direction of the first strong letter of `words` (UAX #9, rule P2),
/// which HTML's `dir="auto"` takes, or null when it has none or is no valid
/// UTF-8.
pub fn directionOf(words: []const u8) ?zui.text.Direction {
    const view = std.unicode.Utf8View.init(words) catch return null;
    var it = view.iterator();
    while (it.nextCodepoint()) |code_point| switch (zui.text.bidi.classOf(code_point)) {
        .left_to_right => return .left_to_right,
        .right_to_left, .right_to_left_arabic => return .right_to_left,
        else => {},
    };
    return null;
}

/// Declares the first `max_lines` lines of `words`, which another message
/// says, from the side their first letter sets.
pub fn quoted(ui: *Ui, words: []const u8, max_lines: u32) void {
    const direction = directionOf(words) orelse .left_to_right;
    const node = ui.open(.{ .direction = .row, .width = .fill, .classes = &.{ directionClass(direction), .named("type-secondary") } });
    defer ui.close(node);
    ui.write(words, .{ .overflow = .ellipsis, .max_lines = max_lines, .wrap = .words });
}

/// The class that has an element, and what it holds, read in `direction`.
pub fn directionClass(direction: zui.text.Direction) Class {
    return switch (direction) {
        .left_to_right => .named("ltr"),
        .right_to_left => .named("rtl"),
    };
}

/// A tool: a button with no face until the pointer is on it, holding an
/// icon, its name, or both, as `shows` says. One that shows only its icon
/// tells its name in a tooltip. Its key context, `button`, has Enter press
/// it inside a message too, whose own Enter opens its menu. Returns its
/// node, which the caller asks `wasClicked`.
pub fn tool(ui: *Ui, id: zui.Tape.Id, icon: ?zui.icon.Icon, name: []const u8, shows: Shows, box_classes: []const Class) Ui.Node {
    const node = ui.open(.{ .id = id, .clickable = true, .focusable = true, .key_context = button_context, .classes = box_classes });
    defer ui.close(node);
    if (icon) |drawn| ui.icon(drawn, .{ .size = 16 });
    if (shows == .icon_and_name) text(ui, name, comptime &.{.named("tool-name")}, .{});
    ui.describe(node, .{ .role = .button, .name = name });
    if (shows == .icon) ui.tooltip(node, name, .{});
    return node;
}

pub const Shows = enum { icon, icon_and_name };

/// Declares a tooltip for `trigger` of `words` that someone else wrote, of
/// any length: over a few lines, and cut where they end.
pub fn tip(ui: *Ui, trigger: Ui.Node, words: []const u8) void {
    const tooltip = ui.openTooltip(trigger, .{}) orelse return;
    defer ui.close(tooltip);
    const lines = ui.open(.{ .max_width = .{ .fixed = 280 } });
    defer ui.close(lines);
    ui.write(words, .{ .wrap = .words, .overflow = .ellipsis, .max_lines = 5 });
}

/// The key context of a button, in which Enter presses it.
pub const button_context: zui.Tape.Id = .named("button");

/// Declares `words` in an element of `text_classes`, which the sheet
/// gives its font, size and ink, since a text takes no class of its own.
pub fn text(ui: *Ui, words: []const u8, text_classes: []const Class, look: zui.style.Text) void {
    const node = ui.open(.{ .classes = text_classes, .width = look.width });
    defer ui.close(node);
    ui.write(words, look);
}

/// As `text`, formatted as `std.mem.print` formats.
pub fn print(ui: *Ui, comptime format: []const u8, args: anytype, text_classes: []const Class, look: zui.style.Text) void {
    const node = ui.open(.{ .classes = text_classes, .width = look.width });
    defer ui.close(node);
    ui.print(format, args, look);
}

pub const classes = struct {
    pub const title: []const Class = &.{.named("type-title")};
    pub const page_title: []const Class = &.{.named("type-page-title")};
    pub const secondary: []const Class = &.{.named("type-secondary")};
    pub const tertiary: []const Class = &.{.named("type-tertiary")};
    pub const caption: []const Class = &.{ .named("type-caption"), .named("type-secondary") };
    pub const caption_numeric: []const Class = &.{ .named("type-caption"), .named("type-secondary"), .named("type-numeric") };
    pub const micro: []const Class = &.{ .named("type-micro"), .named("type-tertiary") };
    pub const micro_numeric: []const Class = &.{ .named("type-micro"), .named("type-tertiary"), .named("type-numeric") };
    pub const section: []const Class = &.{.named("type-section")};
    pub const danger: []const Class = &.{.named("type-danger")};
    pub const strong: []const Class = &.{.named("type-strong")};
    pub const tool: []const Class = &.{.named("tool")};
    pub const tool_icon: []const Class = &.{ .named("tool"), .named("icon") };
    pub const tool_icon_on: []const Class = &.{ .named("tool"), .named("icon"), .named("on") };
    pub const droplet: []const Class = &.{.named("droplet")};
    pub const field: []const Class = &.{.named("field")};
    /// A popover whose left end stands under the tool that opened it, with
    /// a nub that points at the tool.
    pub const popover_start: []const Class = &.{ .named("frost"), .named("nub"), .named("at-start") };
    /// As `popover_start`, by its right end.
    pub const popover_end: []const Class = &.{ .named("frost"), .named("nub"), .named("at-end") };
    /// As `popover_end`, over the tool.
    pub const popover_end_above: []const Class = &.{ .named("frost"), .named("nub"), .named("below"), .named("at-end") };
};

/// The space between a tool and the popover that points at it, which holds
/// the nub.
pub const nub_gap = 11;

test directionOf {
    try std.testing.expectEqual(.left_to_right, directionOf("(3) Shalom: שלום").?);
    try std.testing.expectEqual(.right_to_left, directionOf("(3) שלום, Ines").?);
    try std.testing.expectEqual(.right_to_left, directionOf("👋 مرحبا").?);
    try std.testing.expectEqual(null, directionOf("12:30 👋"));
    try std.testing.expectEqual(null, directionOf("\xd7"));
}

test "an avatar's letter skips the sigil and is upper case" {
    try std.testing.expectEqualStrings("A", initial("@ada:example.org"));
    try std.testing.expectEqualStrings("林", initial("林伟"));
    try std.testing.expectEqualStrings("Z", initial("Zig Club"));
    try std.testing.expectEqualStrings("?", initial("@"));
}
