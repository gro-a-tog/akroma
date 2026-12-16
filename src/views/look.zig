//! What several views draw the same way: avatars, the looks of the text
//! fields, the language a text is shaped in, and tool buttons.
//!
//! Colors, materials and type come from the sheet, `src/app.css` over the
//! Meniscus sheets, by class. Zig sets only what a sheet cannot reach: the
//! text color and the size of a field's own text, which zui takes from its
//! `field.Look` (`.audit/probes/app-frontend/zui-gaps.md`).

const std = @import("std");
const zui = @import("zui");
const Ui = zui.Ui;
const Class = zui.Tape.Class;
const Room = @import("../Room.zig");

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
/// picture, or its first letter on a tint that `seed`, a user or room id,
/// picks.
pub fn avatar(ui: *Ui, id: zui.Tape.Id, name: []const u8, seed: []const u8, picture: ?Room.Picture, size: f32) void {
    const node = ui.open(.{
        .id = id,
        .width = .{ .fixed = size },
        .height = .{ .fixed = size },
        .classes = tints[tintOf(seed)],
    });
    defer ui.close(node);
    if (picture) |shown| {
        const box: zui.style.Box = .{ .width = .{ .fixed = size }, .height = .{ .fixed = size }, .radius = .all(size / 2) };
        switch (ui.image(.{ .bytes = shown.bytes }, box, .{ .fit = .cover })) {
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

/// The look of a text field whose box the sheet paints with `.field`: zui
/// paints no box of its own, and the text takes the ink of the scheme.
pub fn fieldLook(ui: *Ui) zui.field.Look {
    const is_dark = ui.preferences().color_scheme == .dark;
    const ink: zui.geometry.Color = if (is_dark) .rgb(0xe8edf2) else .rgb(0x2e3436);
    return .{
        .size = 14,
        .color = ink,
        .placeholder = if (is_dark) .rgb(0x8a96a3) else .rgb(0x84898b),
        .background = .transparent,
        .border = .transparent,
        .focus_border = .transparent,
        .radius = 11,
        .padding = .symmetric(10, 7),
        .selection = if (is_dark) .rgb(0x2b4a70) else .rgb(0xcfe0f5),
        .caret = ink,
    };
}

/// A tool: a button with no face until the pointer is on it, holding an
/// icon, its name, or both, as `shows` says. A tool reads its name to a
/// screen reader, and one that shows only its icon tells it in a tooltip.
/// Returns its node, which the caller asks `wasClicked`.
pub fn tool(ui: *Ui, id: zui.Tape.Id, icon: ?zui.icon.Icon, name: []const u8, shows: Shows, box_classes: []const Class) Ui.Node {
    const node = ui.open(.{ .id = id, .clickable = true, .focusable = true, .classes = box_classes });
    defer ui.close(node);
    if (icon) |drawn| ui.icon(drawn, .{ .size = 16 });
    if (shows == .icon_and_name) ui.write(name, .{});
    ui.describe(node, .{ .role = .button, .name = name });
    if (shows == .icon) ui.tooltip(node, name, .{});
    return node;
}

pub const Shows = enum { icon, icon_and_name };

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

/// The element declared first inside `node`. A text field's box is the
/// first element the field declares, and zui hands back no node of it, so
/// a view that wraps the field in `node` takes its box from here to give it
/// the focus (`.audit/probes/app-frontend/zui-gaps.md`).
pub fn firstInside(node: Ui.Node) Ui.Node {
    return @fromBackingInt(@backingInt(node) + 1);
}

pub const classes = struct {
    pub const title: []const Class = &.{.named("type-title")};
    pub const page_title: []const Class = &.{.named("type-page-title")};
    pub const secondary: []const Class = &.{.named("type-secondary")};
    pub const tertiary: []const Class = &.{.named("type-tertiary")};
    pub const caption: []const Class = &.{ .named("type-caption"), .named("type-secondary") };
    pub const micro: []const Class = &.{ .named("type-micro"), .named("type-tertiary") };
    pub const section: []const Class = &.{.named("type-section")};
    pub const danger: []const Class = &.{.named("type-danger")};
    pub const strong: []const Class = &.{.named("type-strong")};
    pub const tool: []const Class = &.{.named("tool")};
    pub const tool_icon: []const Class = &.{ .named("tool"), .named("icon") };
    pub const tool_icon_on: []const Class = &.{ .named("tool"), .named("icon"), .named("on") };
    pub const droplet: []const Class = &.{.named("droplet")};
    pub const field: []const Class = &.{.named("field")};
};

test "an avatar's letter skips the sigil and is upper case" {
    try std.testing.expectEqualStrings("A", initial("@ada:example.org"));
    try std.testing.expectEqualStrings("林", initial("林伟"));
    try std.testing.expectEqualStrings("Z", initial("Zig Club"));
    try std.testing.expectEqualStrings("?", initial("@"));
}
