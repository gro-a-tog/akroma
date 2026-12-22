//! Reads the Markdown a user writes into a `Formatted` tree, as Element
//! reads a message with CommonMark before it sends it, with GitHub's
//! strikethrough. A line break in a paragraph breaks the line, as Element
//! sends it, where CommonMark joins the lines. HTML is text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Formatted = @import("../Formatted.zig");
const Builder = Formatted.Builder;
const Kind = Formatted.Kind;
const isAllowedLink = Formatted.html.isAllowedLink;

/// A picture that goes into the text wherever its key stands between two
/// colons, as `:cat_wave:`.
pub const Emoticon = struct {
    key: []const u8,
    image: Formatted.Image,
};

/// Reads `source`, with a picture for each of `emoticons` it names, or
/// returns null when it has no formatting. `allocator` holds the nodes and
/// texts of the tree, and the strings of a picture stay the caller's.
pub fn parse(allocator: Allocator, source: []const u8, emoticons: []const Emoticon) Allocator.Error!?Formatted {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line| try lines.append(allocator, std.mem.cutSuffix(u8, line, "\r") orelse line);
    var parser: Parser = .{ .b = .init(allocator), .emoticons = emoticons };
    try parser.blocks(lines.items);
    if (!parser.is_formatted) return null;
    // A message of one paragraph sends it as its text alone, as Element
    // sends one.
    parser.b.unwrapParagraph();
    return try parser.b.finish();
}

/// The columns of the white space a line begins with, a tab reaching the
/// next multiple of four.
fn indentOf(line: []const u8) usize {
    var column: usize = 0;
    for (line) |c| switch (c) {
        ' ' => column += 1,
        '\t' => column += 4 - column % 4,
        else => break,
    };
    return column;
}

/// `line` less the white space of its first `columns` columns.
fn dropIndent(line: []const u8, columns: usize) []const u8 {
    var column: usize = 0;
    var i: usize = 0;
    while (i < line.len and column < columns) : (i += 1) switch (line[i]) {
        ' ' => column += 1,
        '\t' => column += 4 - column % 4,
        else => break,
    };
    return line[i..];
}

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

const Fence = struct {
    char: u8,
    length: usize,
    indent: usize,
    /// The first word after the fence, which names the language.
    language: []const u8,
};

/// The fence `line` opens code with: three or more backticks or tildes.
fn fenceOf(line: []const u8) ?Fence {
    const indent = indentOf(line);
    if (indent > 3) return null;
    const rest = dropIndent(line, indent);
    if (rest.len < 3 or (rest[0] != '`' and rest[0] != '~')) return null;
    const char = rest[0];
    const length = std.mem.findNone(u8, rest, &.{char}) orelse rest.len;
    if (length < 3) return null;
    const info = std.mem.trim(u8, rest[length..], " \t");
    // A backtick in the words after a fence of backticks makes the line
    // a code span.
    if (char == '`' and std.mem.findScalar(u8, info, '`') != null) return null;
    const word_end = std.mem.findAny(u8, info, " \t{") orelse info.len;
    return .{ .char = char, .length = length, .indent = indent, .language = info[0..word_end] };
}

/// Whether `line` closes code that `fence` opened.
fn closesFence(line: []const u8, fence: Fence) bool {
    const indent = indentOf(line);
    if (indent > 3) return false;
    const rest = std.mem.trimEnd(u8, dropIndent(line, indent), " \t");
    return rest.len >= fence.length and std.mem.allEqual(u8, rest, fence.char);
}

const Heading = struct { level: u32, text: []const u8 };

/// The heading `line` is: one to six `#` and a space.
fn headingOf(line: []const u8) ?Heading {
    const indent = indentOf(line);
    if (indent > 3) return null;
    const rest = dropIndent(line, indent);
    const level = std.mem.findNone(u8, rest, "#") orelse rest.len;
    if (level == 0 or level > 6) return null;
    if (level < rest.len and rest[level] != ' ' and rest[level] != '\t') return null;
    var text = std.mem.trim(u8, rest[level..], " \t");
    // A closing run of `#` after a space is no part of the heading.
    const closing = std.mem.trimEnd(u8, text, "#");
    if (closing.len == 0) {
        text = closing;
    } else if (closing.len != text.len and (closing[closing.len - 1] == ' ' or closing[closing.len - 1] == '\t')) {
        text = std.mem.trimEnd(u8, closing, " \t");
    }
    return .{ .level = @intCast(level), .text = text };
}

/// Whether `line` is a rule: three or more of one of `-`, `*` and `_`,
/// with spaces between at will.
fn isRule(line: []const u8) bool {
    const indent = indentOf(line);
    if (indent > 3) return false;
    const rest = dropIndent(line, indent);
    if (rest.len == 0 or std.mem.findScalar(u8, "-*_", rest[0]) == null) return false;
    var count: usize = 0;
    for (rest) |c| {
        if (c == rest[0]) {
            count += 1;
        } else if (c != ' ' and c != '\t') return false;
    }
    return count >= 3;
}

/// What a line of a quote holds after its `>`, or null for a line that is
/// no quote's.
fn quoted(line: []const u8) ?[]const u8 {
    const indent = indentOf(line);
    if (indent > 3) return null;
    const rest = std.mem.cutPrefix(u8, dropIndent(line, indent), ">") orelse return null;
    return std.mem.cutPrefix(u8, rest, " ") orelse rest;
}

const Marker = struct {
    /// The bullet, or the `.` or `)` after the number of an ordered item.
    char: u8,
    is_ordered: bool,
    number: u32 = 0,
    /// The column the item's text starts at, where the lines that go on
    /// with it are indented to.
    offset: usize,
    text: []const u8,
};

/// The marker of a list item `line` begins with: `-`, `*` or `+`, or a
/// number and `.` or `)`, then a space or the end of the line.
fn markerOf(line: []const u8) ?Marker {
    const indent = indentOf(line);
    if (indent > 3) return null;
    const rest = dropIndent(line, indent);
    if (rest.len == 0) return null;
    var marker: Marker = .{ .char = rest[0], .is_ordered = false, .offset = 0, .text = "" };
    var width: usize = 1;
    if (std.ascii.isDigit(rest[0])) {
        const digits = std.mem.findNone(u8, rest, "0123456789") orelse return null;
        if (digits > 9 or (rest[digits] != '.' and rest[digits] != ')')) return null;
        marker = .{
            .char = rest[digits],
            .is_ordered = true,
            .number = std.fmt.parseInt(u32, rest[0..digits], 10) catch return null,
            .offset = 0,
            .text = "",
        };
        width = digits + 1;
    } else if (std.mem.findScalar(u8, "-*+", rest[0]) == null) return null;
    const after = rest[width..];
    if (after.len != 0 and after[0] != ' ' and after[0] != '\t') return null;
    const spaces = indentOf(after);
    // Five spaces or more after the marker are one, and the rest indent
    // the text.
    const gap = if (spaces == 0 or spaces > 4 or isBlank(after)) 1 else spaces;
    marker.offset = indent + width + gap;
    marker.text = if (isBlank(after)) "" else dropIndent(after, gap);
    return marker;
}

/// Whether `line` begins a block that ends a paragraph before it.
fn interrupts(line: []const u8) bool {
    if (fenceOf(line) != null or headingOf(line) != null or isRule(line) or quoted(line) != null) return true;
    const marker = markerOf(line) orelse return false;
    // An ordered list interrupts a paragraph only from 1, and no list
    // from an empty item.
    return marker.text.len != 0 and (!marker.is_ordered or marker.number == 1);
}

const Parser = struct {
    b: Builder,
    emoticons: []const Emoticon,
    /// Whether anything but paragraphs came.
    is_formatted: bool = false,
    /// For each delimiter, whether no closer was found after an opener, so
    /// that no later opener of it looks again, which would take time that
    /// grows with the square of the line.
    unclosed: std.EnumSet(Delimiter) = .empty,

    const Delimiter = enum { star, star2, star3, underscore, underscore2, underscore3, tilde2, backtick, bracket };

    /// Whether a quote or a list may open here, with room under it for
    /// an item and a paragraph.
    fn canNest(p: *const Parser) bool {
        return p.b.depth + 3 <= Formatted.max_depth;
    }

    fn blocks(p: *Parser, lines: []const []const u8) Allocator.Error!void {
        var i: usize = 0;
        while (i < lines.len) {
            const line = lines[i];
            if (isBlank(line)) {
                i += 1;
            } else if (fenceOf(line)) |fence| {
                i = try p.code(lines, i, fence);
            } else if (headingOf(line)) |heading| {
                p.is_formatted = true;
                if (try p.b.open(.heading, "", heading.level)) {
                    try p.runs(heading.text);
                    p.b.close();
                } else try p.runs(heading.text);
                i += 1;
            } else if (isRule(line)) {
                p.is_formatted = true;
                try p.b.leaf(.rule, "");
                i += 1;
            } else if (p.canNest() and quoted(line) != null) {
                i = try p.quote(lines, i);
            } else if (p.canNest() and markerOf(line) != null) {
                i = try p.list(lines, i);
            } else {
                i = try p.paragraph(lines, i);
            }
        }
    }

    fn code(p: *Parser, lines: []const []const u8, first: usize, fence: Fence) Allocator.Error!usize {
        p.is_formatted = true;
        const allocator = p.b.allocator;
        var text: std.ArrayList(u8) = .empty;
        var i = first + 1;
        while (i < lines.len and !closesFence(lines[i], fence)) : (i += 1) {
            if (i > first + 1) try text.append(allocator, '\n');
            try text.appendSlice(allocator, dropIndent(lines[i], fence.indent));
        }
        const is_open = try p.b.open(.code_block, fence.language, 0);
        if (text.items.len != 0) try p.b.leaf(.text, text.items);
        if (is_open) p.b.close();
        return @min(i + 1, lines.len);
    }

    fn quote(p: *Parser, lines: []const []const u8, first: usize) Allocator.Error!usize {
        p.is_formatted = true;
        var inside: std.ArrayList([]const u8) = .empty;
        var i = first;
        while (i < lines.len) : (i += 1) {
            if (quoted(lines[i])) |text| {
                try inside.append(p.b.allocator, text);
            } else if (!isBlank(lines[i]) and !interrupts(lines[i]) and !isBlank(inside.getLast())) {
                // A line that goes on with the quote's paragraph.
                try inside.append(p.b.allocator, lines[i]);
            } else break;
        }
        _ = try p.b.open(.quote, "", 0);
        try p.blocks(inside.items);
        p.b.close();
        return i;
    }

    fn list(p: *Parser, lines: []const []const u8, first: usize) Allocator.Error!usize {
        p.is_formatted = true;
        const allocator = p.b.allocator;
        const opener = markerOf(lines[first]).?;
        var items: std.ArrayList([]const []const u8) = .empty;
        // A blank line between items, or between blocks of one, makes the
        // list loose, whose items keep their paragraphs.
        var is_loose = false;
        var i = first;
        while (i < lines.len) {
            const marker = markerOf(lines[i]) orelse break;
            if (marker.char != opener.char or marker.is_ordered != opener.is_ordered) break;
            var item: std.ArrayList([]const u8) = .empty;
            try item.append(allocator, marker.text);
            i += 1;
            while (i < lines.len) {
                const line = lines[i];
                if (isBlank(line)) {
                    var next = i + 1;
                    while (next < lines.len and isBlank(lines[next])) next += 1;
                    if (next == lines.len) break;
                    if (indentOf(lines[next]) >= marker.offset) {
                        // A blank line inside the item.
                        try item.appendNTimes(allocator, "", next - i);
                        is_loose = true;
                        i = next;
                        continue;
                    }
                    const after = markerOf(lines[next]) orelse break;
                    if (after.char != opener.char or after.is_ordered != opener.is_ordered) break;
                    // A blank line between two items.
                    is_loose = true;
                    i = next;
                    break;
                }
                if (indentOf(line) >= marker.offset) {
                    try item.append(allocator, dropIndent(line, marker.offset));
                } else if (!interrupts(line) and markerOf(line) == null and !isBlank(item.getLast())) {
                    // A line that goes on with the item's paragraph.
                    try item.append(allocator, line);
                } else break;
                i += 1;
            }
            try items.append(allocator, item.items);
        }
        _ = try p.b.open(if (opener.is_ordered) .ordered_list else .list, "", opener.number);
        for (items.items) |item| {
            _ = try p.b.open(.list_item, "", 0);
            try p.blocks(item);
            if (!is_loose) p.b.unwrapParagraphs();
            p.b.close();
        }
        p.b.close();
        return i;
    }

    fn paragraph(p: *Parser, lines: []const []const u8, first: usize) Allocator.Error!usize {
        const is_open = try p.b.open(.paragraph, "", 0);
        var i = first;
        while (i < lines.len and !isBlank(lines[i]) and (i == first or !interrupts(lines[i]))) : (i += 1) {
            if (i != first) try p.b.leaf(.line_break, "");
            try p.runs(std.mem.trim(u8, lines[i], " \t"));
        }
        if (is_open) p.b.close();
        return i;
    }

    /// Reads the runs of one line, or of a part of one inside emphasis or
    /// a link.
    fn runs(p: *Parser, text: []const u8) Allocator.Error!void {
        const allocator = p.b.allocator;
        var plain: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            const found: ?Span = switch (c) {
                '\\' => if (i + 1 < text.len and std.ascii.isPunctuation(text[i + 1])) {
                    p.is_formatted = true;
                    try plain.append(allocator, text[i + 1]);
                    i += 2;
                    continue;
                } else null,
                '`' => p.codeSpan(text, i),
                '*', '_' => p.emphasis(text, i),
                '~' => p.strike(text, i),
                '[' => p.link(text, i),
                '<' => autolink(text, i),
                ':' => if (p.emoticonAt(text, i)) |emoticon| {
                    p.is_formatted = true;
                    if (plain.items.len != 0) try p.b.leaf(.text, try plain.toOwnedSlice(allocator));
                    try p.b.addImage(emoticon.image);
                    i += emoticon.key.len + 2;
                    continue;
                } else null,
                'h' => if (bareLinkEnd(text, i)) |end| {
                    // An address keeps its stars and lines as they are.
                    try plain.appendSlice(allocator, text[i..end]);
                    i = end;
                    continue;
                } else null,
                else => null,
            };
            const span = found orelse {
                // A run of delimiters that opens nothing is text, whole, so
                // that no part of it opens later.
                const run = if (c == '`' or c == '*' or c == '_' or c == '~') (std.mem.findNone(u8, text[i..], &.{c}) orelse (text.len - i)) else 1;
                try plain.appendSlice(allocator, text[i .. i + run]);
                i += run;
                continue;
            };
            p.is_formatted = true;
            if (plain.items.len != 0) {
                try p.b.leaf(.text, try plain.toOwnedSlice(allocator));
            }
            try p.write(span);
            i = span.end;
        }
        if (plain.items.len != 0) try p.b.leaf(.text, plain.items);
    }

    /// The emoticon whose key stands between the colon at `start` and
    /// another.
    fn emoticonAt(p: *const Parser, text: []const u8, start: usize) ?Emoticon {
        const rest = text[start + 1 ..];
        for (p.emoticons) |emoticon| {
            const after = std.mem.cutPrefix(u8, rest, emoticon.key) orelse continue;
            if (std.mem.startsWith(u8, after, ":")) return emoticon;
        }
        return null;
    }

    /// A construct found in a line: the nodes that open around its inside,
    /// outermost first, and where it ends.
    const Span = struct {
        kinds: [2]?Kind = .{ null, null },
        /// The address of a link.
        address: []const u8 = "",
        inside: []const u8,
        /// Whether the inside is text as it is, as code's, and not runs to
        /// read.
        is_literal: bool = false,
        end: usize,
    };

    fn write(p: *Parser, span: Span) Allocator.Error!void {
        var opened: usize = 0;
        for (span.kinds) |maybe| {
            const kind = maybe orelse break;
            if (!try p.b.open(kind, if (kind == .link) span.address else "", 0)) break;
            opened += 1;
        }
        // Past the depth a tree keeps, the inside shows as text, so that
        // reading it nests no further.
        if (span.is_literal or (opened == 0 and span.kinds[0] != null)) {
            if (span.inside.len != 0) try p.b.leaf(.text, span.inside);
        } else try p.runs(span.inside);
        for (0..opened) |_| p.b.close();
    }

    /// Code from a run of backticks to the next run as long.
    fn codeSpan(p: *Parser, text: []const u8, start: usize) ?Span {
        if (p.unclosed.contains(.backtick)) return null;
        const length = std.mem.findNone(u8, text[start..], "`") orelse (text.len - start);
        var i = start + length;
        while (std.mem.findScalarPos(u8, text, i, '`')) |at| {
            const run = std.mem.findNone(u8, text[at..], "`") orelse (text.len - at);
            if (run == length) {
                var inside = text[start + length .. at];
                // One space at each end goes, so that code may begin or
                // end with a backtick.
                if (inside.len >= 2 and inside[0] == ' ' and inside[inside.len - 1] == ' ' and !std.mem.allEqual(u8, inside, ' ')) {
                    inside = inside[1 .. inside.len - 1];
                }
                return .{ .kinds = .{ .code, null }, .inside = inside, .is_literal = true, .end = at + run };
            }
            i = at + run;
        }
        // Only a run as long closes it, so a later run may still find one.
        return null;
    }

    /// Emphasis from a run of one, two or three `*` or `_` to a run as
    /// long that closes it.
    fn emphasis(p: *Parser, text: []const u8, start: usize) ?Span {
        const char = text[start];
        const length = std.mem.findNone(u8, text[start..], &.{char}) orelse (text.len - start);
        if (length > 3) return null;
        const delimiter: Delimiter = switch (char) {
            '*' => @fromBackingInt(@intCast(@backingInt(Delimiter.star) + length - 1)),
            else => @fromBackingInt(@intCast(@backingInt(Delimiter.underscore) + length - 1)),
        };
        if (p.unclosed.contains(delimiter)) return null;
        if (!opens(text, start, length)) return null;
        const close = p.findCloser(text, start + length, char, length) orelse {
            p.unclosed.insert(delimiter);
            return null;
        };
        const kinds: [2]?Kind = switch (length) {
            1 => .{ .italic, null },
            2 => .{ .bold, null },
            else => .{ .bold, .italic },
        };
        return .{ .kinds = kinds, .inside = text[start + length .. close], .end = close + length };
    }

    /// Strikethrough from `~~` to `~~`.
    fn strike(p: *Parser, text: []const u8, start: usize) ?Span {
        const length = std.mem.findNone(u8, text[start..], "~") orelse (text.len - start);
        if (length != 2 or p.unclosed.contains(.tilde2)) return null;
        if (!opens(text, start, length)) return null;
        const close = p.findCloser(text, start + length, '~', length) orelse {
            p.unclosed.insert(.tilde2);
            return null;
        };
        return .{ .kinds = .{ .strike, null }, .inside = text[start + length .. close], .end = close + length };
    }

    /// A link: `[words](address)`, of an address of a scheme a link may
    /// have. Another shows as it is written.
    fn link(p: *Parser, text: []const u8, start: usize) ?Span {
        if (p.unclosed.contains(.bracket)) return null;
        var depth: usize = 0;
        var i = start;
        const label_end = while (i < text.len) : (i += 1) switch (text[i]) {
            '\\' => i += 1,
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) break i;
            },
            else => {},
        } else {
            p.unclosed.insert(.bracket);
            return null;
        };
        if (label_end + 1 >= text.len or text[label_end + 1] != '(') return null;
        const close = std.mem.findScalarPos(u8, text, label_end + 2, ')') orelse return null;
        var target = std.mem.trim(u8, text[label_end + 2 .. close], " \t");
        // A title after the address, in quotes, does not show.
        if (std.mem.findAny(u8, target, " \t")) |space| target = target[0..space];
        if (std.mem.cutPrefix(u8, target, "<")) |inner| target = std.mem.cutSuffix(u8, inner, ">") orelse return null;
        if (!isAllowedLink(target) or label_end == start + 1) return null;
        return .{ .kinds = .{ .link, null }, .address = target, .inside = text[start + 1 .. label_end], .end = close + 1 };
    }

    /// The start of the first run of exactly `length` of `char` from `from`
    /// that may close: it follows text that is no space, and an `_` comes
    /// before no letter or digit. Code spans and emoticons between are skipped,
    /// as their text is no emphasis.
    fn findCloser(p: *const Parser, text: []const u8, from: usize, char: u8, length: usize) ?usize {
        var i = from;
        while (i < text.len) {
            const c = text[i];
            if (c == '\\') {
                i += 2;
                continue;
            }
            if (c == '`') {
                const run = std.mem.findNone(u8, text[i..], "`") orelse (text.len - i);
                i += run;
                var j = i;
                while (std.mem.findScalarPos(u8, text, j, '`')) |at| {
                    const closing = std.mem.findNone(u8, text[at..], "`") orelse (text.len - at);
                    j = at + closing;
                    if (closing == run) {
                        i = j;
                        break;
                    }
                }
                continue;
            }
            if (c == ':') if (p.emoticonAt(text, i)) |emoticon| {
                i += emoticon.key.len + 2;
                continue;
            };
            if (c != char) {
                i += 1;
                continue;
            }
            const run = std.mem.findNone(u8, text[i..], &.{char}) orelse (text.len - i);
            const after = i + run;
            if (run == length and i > from and !std.ascii.isWhitespace(text[i - 1]) and
                !(char == '_' and after < text.len and std.ascii.isAlphanumeric(text[after])))
            {
                return i;
            }
            i = after;
        }
        return null;
    }
};

/// A link between `<` and `>`: an address that shows as itself.
fn autolink(text: []const u8, start: usize) ?Parser.Span {
    const close = std.mem.findScalarPos(u8, text, start + 1, '>') orelse return null;
    const address = text[start + 1 .. close];
    if (std.mem.findAny(u8, address, " \t<") != null or !isAllowedLink(address)) return null;
    return .{ .kinds = .{ .link, null }, .address = address, .inside = address, .is_literal = true, .end = close + 1 };
}

/// The end of a web address that starts at `start`, after no letter or
/// digit: up to the next space.
fn bareLinkEnd(text: []const u8, start: usize) ?usize {
    if (start > 0 and std.ascii.isAlphanumeric(text[start - 1])) return null;
    const rest = text[start..];
    if (!std.mem.startsWith(u8, rest, "https://") and !std.mem.startsWith(u8, rest, "http://")) return null;
    return start + (std.mem.findAny(u8, rest, " \t") orelse rest.len);
}

/// Whether the run of `length` delimiters at `start` may open: text that
/// is no space follows it, and an `_` follows no letter or digit, as a
/// name with underscores holds them.
fn opens(text: []const u8, start: usize, length: usize) bool {
    const after = start + length;
    if (after >= text.len or std.ascii.isWhitespace(text[after])) return false;
    if (text[start] == '_' and start > 0 and std.ascii.isAlphanumeric(text[start - 1])) return false;
    return true;
}

const testing = std.testing;

/// Expects `source` to read as the HTML `expected`, or as no formatting
/// for null.
fn expectHtml(source: []const u8, expected: ?[]const u8) !void {
    return expectHtmlWith(&.{}, source, expected);
}

/// As `expectHtml`, where the text may name `emoticons`.
fn expectHtmlWith(emoticons: []const Emoticon, source: []const u8, expected: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try parse(arena, source, emoticons) orelse {
        if (expected) |html| {
            std.debug.print("expected {s}, got no formatting\n", .{html});
            return error.TestExpectedEqual;
        }
        return;
    };
    var written: std.Io.Writer.Allocating = .init(arena);
    try tree.format(&written.writer);
    try testing.expectEqualStrings(expected orelse "(no formatting)", written.written());
}

test "text with no formatting sends its body alone" {
    try expectHtml("hello there\nsecond line", null);
    try expectHtml("one\n\ntwo", null);
    try expectHtml("a snake_case_name and 2 * 3 * 4", null);
    try expectHtml("see https://example.org/a_b_c*d*", null);
    try expectHtml("<b>not html</b>", null);
}

test "fenced code keeps its lines and names its language" {
    try expectHtml("run this\n```sh\nlspci | grep -iE 'vga|3d'\n  hyprctl monitors\n```", "<p>run this</p><pre><code class=\"language-sh\">lspci | grep -iE &#39;vga|3d&#39;\n  hyprctl monitors</code></pre>");
    try expectHtml("~~~\nno end", "<pre><code>no end</code></pre>");
}

test "a line's runs" {
    try expectHtml("**bold** and *it* and `a * b` and ~~gone~~", "<strong>bold</strong> and <em>it</em> and <code>a * b</code> and <del>gone</del>");
    try expectHtml("***both*** and __strong__ and _em_", "<strong><em>both</em></strong> and <strong>strong</strong> and <em>em</em>");
    try expectHtml("[Zig](https://ziglang.org/) and <https://example.org>", "<a href=\"https://ziglang.org/\">Zig</a> and <a href=\"https://example.org\">https://example.org</a>");
    try expectHtml("[bad](javascript:alert(1)) *x*", "[bad](javascript:alert(1)) <em>x</em>");
    try expectHtml("\\*not em\\*", "*not em*");
    try expectHtml("`` a`b ``", "<code>a`b</code>");
}

test "an emoticon stands where its key does, and only there" {
    const emoticons = [_]Emoticon{
        .{ .key = "cat", .image = .{ .source = "mxc://a/1", .alt = "a cat", .title = "cat", .height = 32, .is_emoticon = true } },
        .{ .key = "_nap_", .image = .{ .source = "mxc://a/2", .is_emoticon = true } },
        .{ .key = "cat/my_pack", .image = .{ .source = "mxc://a/3", .is_emoticon = true } },
    };
    const cat = "<img data-mx-emoticon src=\"mxc://a/1\" alt=\"a cat\" title=\"cat\" height=\"32\" />";
    const nap = "<img data-mx-emoticon src=\"mxc://a/2\" />";
    try expectHtmlWith(&emoticons, "hi :cat: there", "hi " ++ cat ++ " there");
    try expectHtmlWith(&emoticons, ":cat::cat:", cat ++ cat);
    try expectHtmlWith(&emoticons, ":cat/my_pack:", "<img data-mx-emoticon src=\"mxc://a/3\" />");
    try expectHtmlWith(&emoticons, "**so :cat:** _and :_nap_: too_", "<strong>so " ++ cat ++ "</strong> <em>and " ++ nap ++ " too</em>");
    try expectHtmlWith(&emoticons, "- :cat:\n- `:cat:`", "<ul><li>" ++ cat ++ "</li><li><code>:cat:</code></li></ul>");
    // Neither a name that nothing stands for, nor one without both its
    // colons, nor a part of an address or of code is an emoticon.
    try expectHtmlWith(&emoticons, ":dog: :cat cat: :Cat: \\:cat: https://example.org/:cat:", ":dog: :cat cat: :Cat: :cat: https://example.org/:cat:");
    try expectHtmlWith(&emoticons, ":dog: :cat cat: :Cat: https://example.org/:cat:", null);
}

test "lines in a formatted paragraph break" {
    try expectHtml("*one*\ntwo", "<em>one</em><br />two");
}

test "headings, quotes and rules" {
    try expectHtml("# Title\n> quoted\ngoes on\n\n---\nafter", "<h1>Title</h1><blockquote><p>quoted<br />goes on</p></blockquote><hr /><p>after</p>");
    try expectHtml(">> deep", "<blockquote><blockquote><p>deep</p></blockquote></blockquote>");
}

test "lists, tight and loose, nested and numbered" {
    try expectHtml("- one\n- two\n  - inner\n- three", "<ul><li>one</li><li>two<ul><li>inner</li></ul></li><li>three</li></ul>");
    try expectHtml("3. three\n4. four", "<ol start=\"3\"><li>three</li><li>four</li></ol>");
    try expectHtml("- a\n\n- b", "<ul><li><p>a</p></li><li><p>b</p></li></ul>");
    try expectHtml("intro\n- item", "<p>intro</p><ul><li>item</li></ul>");
}

test "a run that never closes reads in time that grows with the line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line = try arena.alloc(u8, 3 * 20_000);
    for (0..20_000) |n| @memcpy(line[n * 3 ..][0..3], "*a ");
    try testing.expectEqual(null, try parse(arena, line, &.{}));
}

test "nesting past the tree's depth shows as text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try std.mem.concat(arena, u8, &.{ &@as([100]u8, @splat('>')), " deep" });
    const tree = (try parse(arena, source, &.{})).?;
    try testing.expect(tree.nodes.len <= Formatted.max_depth + 2);
}
