//! Reads the HTML of a message's `formatted_body` into a `Formatted` tree,
//! keeping only the tags the specification allows (Client-Server API,
//! `m.room.message`). An unknown tag keeps its text; `mx-reply`, `script`
//! and `style` go whole. White space collapses as CSS collapses it outside
//! `pre`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Formatted = @import("../Formatted.zig");
const Builder = Formatted.Builder;
const Kind = Formatted.Kind;

/// Reads `source`, the HTML of a `formatted_body`. Every node and text of
/// the tree `allocator` holds.
pub fn parse(allocator: Allocator, source: []const u8) Allocator.Error!Formatted {
    var reader: Reader = .{ .b = .init(allocator), .source = source };
    try reader.run();
    return reader.b.finish();
}

/// What a tag of the specification's list becomes.
const Element = union(enum) {
    node: Kind,
    heading: u32,
    line_break,
    rule,
    pre,
    image,
    /// A tag whose content does not show.
    skipped,
};

const elements: std.StaticStringMapWithEql(Element, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{ "p", Element{ .node = .paragraph } },
    .{ "div", Element{ .node = .division } },
    .{ "details", Element{ .node = .division } },
    .{ "summary", Element{ .node = .division } },
    .{ "caption", Element{ .node = .division } },
    .{ "thead", Element{ .node = .division } },
    .{ "tbody", Element{ .node = .division } },
    .{ "blockquote", Element{ .node = .quote } },
    .{ "ul", Element{ .node = .list } },
    .{ "ol", Element{ .node = .ordered_list } },
    .{ "li", Element{ .node = .list_item } },
    .{ "table", Element{ .node = .table } },
    .{ "tr", Element{ .node = .row } },
    .{ "td", Element{ .node = .cell } },
    .{ "th", Element{ .node = .header_cell } },
    .{ "h1", Element{ .heading = 1 } },
    .{ "h2", Element{ .heading = 2 } },
    .{ "h3", Element{ .heading = 3 } },
    .{ "h4", Element{ .heading = 4 } },
    .{ "h5", Element{ .heading = 5 } },
    .{ "h6", Element{ .heading = 6 } },
    .{ "b", Element{ .node = .bold } },
    .{ "strong", Element{ .node = .bold } },
    .{ "i", Element{ .node = .italic } },
    .{ "em", Element{ .node = .italic } },
    .{ "u", Element{ .node = .underline } },
    .{ "s", Element{ .node = .strike } },
    .{ "del", Element{ .node = .strike } },
    .{ "strike", Element{ .node = .strike } },
    .{ "code", Element{ .node = .code } },
    .{ "a", Element{ .node = .link } },
    .{ "sup", Element{ .node = .superscript } },
    .{ "sub", Element{ .node = .subscript } },
    .{ "span", Element{ .node = .span } },
    .{ "font", Element{ .node = .span } },
    .{ "br", Element.line_break },
    .{ "hr", Element.rule },
    .{ "pre", Element.pre },
    .{ "img", Element.image },
    .{ "mx-reply", Element.skipped },
    .{ "script", Element.skipped },
    .{ "style", Element.skipped },
    .{ "head", Element.skipped },
    .{ "title", Element.skipped },
    .{ "template", Element.skipped },
    .{ "iframe", Element.skipped },
    .{ "object", Element.skipped },
    .{ "svg", Element.skipped },
    .{ "math", Element.skipped },
    .{ "textarea", Element.skipped },
    .{ "select", Element.skipped },
    .{ "noscript", Element.skipped },
});

/// Whether a link may name `address`: an absolute one of a scheme the
/// specification allows a link (`https`, `http`, `ftp`, `mailto`,
/// `magnet`).
pub fn isAllowedLink(address: []const u8) bool {
    const schemes = [_][]const u8{ "https:", "http:", "ftp:", "mailto:", "magnet:" };
    for (schemes) |scheme| {
        if (std.ascii.startsWithIgnoreCase(address, scheme) and address.len > scheme.len) return true;
    }
    return false;
}

/// Whether a picture may show from `address`: an `mxc://` URI, whose media
/// ID has only the characters the specification allows one, which keeps a
/// path out of the request for it.
pub fn isAllowedPicture(address: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, address, "mxc://") orelse return false;
    const server, const media_id = std.mem.cutScalar(u8, rest, '/') orelse return false;
    if (server.len == 0 or media_id.len == 0) return false;
    for (server) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '-', ':', '[', ']' => {},
        else => return false,
    };
    for (media_id) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => {},
        else => return false,
    };
    return true;
}

test isAllowedPicture {
    try testing.expect(isAllowedPicture("mxc://example.org/abc_1-2"));
    try testing.expect(isAllowedPicture("mxc://[2001:db8::1]:8448/abc"));
    const refused = [_][]const u8{
        "https://example.org/a.png", "mxc://example.org",       "mxc://example.org/", "mxc:///abc",
        "mxc://example.org/../a",    "mxc://example.org/a?b=c", "mxc://a%2fb/c",      "mxc://example.org/a b",
        "data:image/png;base64,AA",  "file:///etc/passwd",      "",
    };
    for (refused) |address| try testing.expect(!isAllowedPicture(address));
}

/// The length in pixels that a `width` or a `height` gives, as HTML reads a
/// dimension: the digits it starts with. Null for none, for nought and for a
/// percentage.
fn parseDimension(value: []const u8) ?u32 {
    const start = std.mem.trimStart(u8, value, &std.ascii.whitespace);
    const end = std.mem.findNone(u8, start, "0123456789") orelse start.len;
    if (std.mem.endsWith(u8, value, "%")) return null;
    const length = std.fmt.parseInt(u32, start[0..end], 10) catch return null;
    return if (length == 0) null else length;
}

test parseDimension {
    try testing.expectEqual(32, parseDimension("32"));
    try testing.expectEqual(32, parseDimension(" 32.5px"));
    for ([_][]const u8{ "", "0", "auto", "-4", "50%", "99999999999" }) |value| try testing.expectEqual(null, parseDimension(value));
}

/// The color `value` names, as `0xRRGGBB`, or null for one not written as
/// the specification has it: a `#` and six hexadecimal digits.
fn parseColor(value: []const u8) ?u24 {
    const digits = std.mem.cutPrefix(u8, value, "#") orelse return null;
    if (digits.len != 6) return null;
    var bytes: [3]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, digits) catch return null;
    return std.mem.readInt(u24, &bytes, .big);
}

const Tag = struct {
    name: []const u8,
    is_end: bool,
    is_self_closing: bool,
    /// What lies between the name and the `>`.
    attributes: []const u8,

    /// The value of the attribute `name`, with its references as they are,
    /// an empty one for an attribute with no value, or null for none.
    fn attribute(tag: Tag, name: []const u8) ?[]const u8 {
        const raw = tag.attributes;
        var i: usize = 0;
        while (i < raw.len) {
            while (i < raw.len and (isSpace(raw[i]) or raw[i] == '/')) i += 1;
            const start = i;
            while (i < raw.len and !isSpace(raw[i]) and raw[i] != '=' and raw[i] != '/') i += 1;
            const key = raw[start..i];
            if (key.len == 0) break;
            while (i < raw.len and isSpace(raw[i])) i += 1;
            var value: []const u8 = "";
            if (i < raw.len and raw[i] == '=') {
                i += 1;
                while (i < raw.len and isSpace(raw[i])) i += 1;
                if (i < raw.len and (raw[i] == '"' or raw[i] == '\'')) {
                    const quote = raw[i];
                    const end = std.mem.findScalarPos(u8, raw, i + 1, quote) orelse raw.len;
                    value = raw[i + 1 .. end];
                    i = @min(end + 1, raw.len);
                } else {
                    const value_start = i;
                    while (i < raw.len and !isSpace(raw[i])) i += 1;
                    value = raw[value_start..i];
                }
            }
            if (std.ascii.eqlIgnoreCase(key, name)) return value;
        }
        return null;
    }
};

/// What a `<` begins.
const Token = union(enum) {
    tag: Tag,
    /// A comment, a doctype or an instruction, which shows nothing.
    skipped,
    /// A `<` that begins no tag, which shows as it is.
    literal,
};

/// HTML's ASCII white space.
fn isSpace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', 0x0c => true,
        else => false,
    };
}

const Reader = struct {
    b: Builder,
    source: []const u8,
    index: usize = 0,
    /// Whether a space that comes now collapses away: at the start of a
    /// line, and after a space.
    is_space_before: bool = true,
    /// The text that ends the line so far, whose space at its end the end
    /// of the line drops.
    last_text: ?u32 = null,
    /// The text of the `pre` that is open, or null outside one.
    pre: ?std.ArrayList(u8) = null,
    /// The `code_block` of the open `pre`, which a tree too deep left out.
    pre_node: ?u32 = null,
    /// Whether nothing of the open `pre` has come yet, so that a line break
    /// that comes drops, as HTML drops the one after `<pre>`.
    is_pre_fresh: bool = false,
    /// The tag whose content is being skipped, and how many of it are open.
    skip: ?struct { name: []const u8, depth: u32 } = null,

    fn run(r: *Reader) Allocator.Error!void {
        const source = r.source;
        // A `<` that begins no tag stays in the text around it.
        var text_start: usize = 0;
        while (r.index < source.len) {
            const at = std.mem.findScalarPos(u8, source, r.index, '<') orelse source.len;
            r.index = at;
            if (at == source.len) break;
            const token = r.next();
            if (token == .literal) {
                r.index += 1;
                continue;
            }
            if (at > text_start) try r.text(source[text_start..at]);
            text_start = r.index;
            switch (token) {
                .tag => |tag| try r.element(tag),
                .skipped, .literal => {},
            }
        }
        if (source.len > text_start) try r.text(source[text_start..]);
        if (r.pre != null) try r.closePre();
        r.endLine();
    }

    /// Reads what the `<` at the index begins, and moves past it unless it
    /// is a literal.
    fn next(r: *Reader) Token {
        const source = r.source;
        const start = r.index;
        const rest = source[start..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            const end = std.mem.findPos(u8, source, start + 4, "-->");
            r.index = if (end) |e| e + 3 else source.len;
            return .skipped;
        }
        if (rest.len < 2) return .literal;
        const is_end = rest[1] == '/';
        if (rest[1] == '!' or rest[1] == '?') {
            const end = std.mem.findScalarPos(u8, source, start, '>') orelse return .literal;
            r.index = end + 1;
            return .skipped;
        }
        var i = start + 1 + @intFromBool(is_end);
        if (i >= source.len or !std.ascii.isAlphabetic(source[i])) return .literal;
        const name_start = i;
        while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '-')) i += 1;
        const name = source[name_start..i];
        const attributes_start = i;
        var quote: ?u8 = null;
        while (i < source.len) : (i += 1) {
            const c = source[i];
            if (quote) |q| {
                if (c == q) quote = null;
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '>') break;
        }
        if (i >= source.len) return .literal;
        r.index = i + 1;
        const attributes = source[attributes_start..i];
        return .{ .tag = .{
            .name = name,
            .is_end = is_end,
            .is_self_closing = std.mem.endsWith(u8, attributes, "/"),
            .attributes = attributes,
        } };
    }

    fn element(r: *Reader, tag: Tag) Allocator.Error!void {
        if (r.skip) |*skip| {
            if (!std.ascii.eqlIgnoreCase(tag.name, skip.name)) return;
            if (tag.is_end) {
                skip.depth -= 1;
                if (skip.depth == 0) r.skip = null;
            } else if (!tag.is_self_closing) skip.depth += 1;
            return;
        }
        if (r.pre != null) return r.preElement(tag);
        // An unknown tag shows its content.
        const known = elements.get(tag.name) orelse return;
        switch (known) {
            .skipped => if (!tag.is_end and !tag.is_self_closing) {
                r.skip = .{ .name = tag.name, .depth = 1 };
            },
            .line_break => if (!tag.is_end) {
                r.endLine();
                try r.b.leaf(.line_break, "");
            },
            .rule => if (!tag.is_end) {
                r.endLine();
                r.closeParagraph();
                try r.b.leaf(.rule, "");
            },
            .image => if (!tag.is_end) try r.image(tag),
            .pre => if (!tag.is_end) {
                r.endLine();
                r.closeParagraph();
                r.pre_node = if (try r.b.open(.code_block, "", 0)) @intCast(r.b.nodes.items.len - 1) else null;
                r.pre = .empty;
                r.is_pre_fresh = true;
            },
            .heading => |level| if (tag.is_end) r.closeKind(&.{.heading}) else try r.openBlock(.heading, "", level),
            .node => |kind| if (tag.is_end) r.closeKind(switch (kind) {
                // What a `span` or an `a` opened, as `open` chose.
                .span => &.{ .span, .spoiler },
                .link => &.{ .link, .span },
                else => &.{kind},
            }) else try r.open(kind, tag),
        }
    }

    fn open(r: *Reader, kind: Kind, tag: Tag) Allocator.Error!void {
        switch (kind) {
            .link => {
                const href = try decode(r.b.allocator, tag.attribute("href") orelse "");
                const trimmed = std.mem.trim(u8, href, &std.ascii.whitespace);
                if (isAllowedLink(trimmed)) {
                    _ = try r.b.open(.link, trimmed, 0);
                } else _ = try r.b.open(.span, "", 0);
            },
            .span => {
                if (!try r.b.open(if (tag.attribute("data-mx-spoiler") != null) .spoiler else .span, "", 0)) return;
                const node = &r.b.nodes.items[r.b.nodes.items.len - 1];
                node.color = parseColor(tag.attribute("data-mx-color") orelse "") orelse
                    if (std.ascii.eqlIgnoreCase(tag.name, "font")) parseColor(tag.attribute("color") orelse "") else null;
                node.background = parseColor(tag.attribute("data-mx-bg-color") orelse "");
            },
            .ordered_list => {
                const start = std.fmt.parseInt(u32, std.mem.trim(u8, tag.attribute("start") orelse "1", " "), 10) catch 1;
                try r.openBlock(.ordered_list, "", start);
            },
            .list_item => {
                // An item ends the item before it in the same list.
                var at = r.b.depth;
                while (at > 0) : (at -= 1) {
                    switch (r.b.nodes.items[r.b.stack[at - 1]].kind) {
                        .list_item => {
                            r.closeTo(at - 1);
                            break;
                        },
                        .list, .ordered_list => break,
                        else => {},
                    }
                }
                try r.openBlock(.list_item, "", 0);
            },
            else => if (kind.isBlock()) try r.openBlock(kind, "", 0) else {
                _ = try r.b.open(kind, "", 0);
            },
        }
    }

    /// Adds the picture of an `img`, or its words alone where the
    /// specification lets none show from its address.
    fn image(r: *Reader, tag: Tag) Allocator.Error!void {
        const allocator = r.b.allocator;
        const source = try decode(allocator, tag.attribute("src") orelse "");
        if (!isAllowedPicture(source)) return r.text(tag.attribute("alt") orelse tag.attribute("title") orelse return);
        try r.b.addImage(.{
            .source = source,
            .alt = try decode(allocator, tag.attribute("alt") orelse ""),
            .title = try decode(allocator, tag.attribute("title") orelse ""),
            .width = parseDimension(tag.attribute("width") orelse ""),
            .height = parseDimension(tag.attribute("height") orelse ""),
            .is_emoticon = tag.attribute("data-mx-emoticon") != null,
        });
        // A space on either side of it shows.
        r.is_space_before = false;
        r.last_text = null;
    }

    fn openBlock(r: *Reader, kind: Kind, text_: []const u8, number: u32) Allocator.Error!void {
        r.endLine();
        r.closeParagraph();
        _ = try r.b.open(kind, text_, number);
    }

    /// Closes a paragraph or a heading that is open innermost, as the
    /// start of a block ends one in HTML.
    fn closeParagraph(r: *Reader) void {
        const innermost = r.b.innermost() orelse return;
        if (innermost == .paragraph or innermost == .heading) r.b.close();
    }

    /// Closes the innermost open node of one of `kinds` and those inside
    /// it, or nothing when none is open.
    fn closeKind(r: *Reader, kinds: []const Kind) void {
        var at = r.b.depth;
        while (at > 0) : (at -= 1) {
            const open_kind = r.b.nodes.items[r.b.stack[at - 1]].kind;
            if (std.mem.findScalar(Kind, kinds, open_kind) != null) return r.closeTo(at - 1);
        }
    }

    /// Closes the open nodes until `depth` are open.
    fn closeTo(r: *Reader, depth: u8) void {
        while (r.b.depth > depth) {
            if (r.b.innermost().?.isBlock()) r.endLine();
            r.b.close();
        }
    }

    fn text(r: *Reader, raw: []const u8) Allocator.Error!void {
        if (r.skip != null) return;
        const allocator = r.b.allocator;
        if (r.pre) |*pre| {
            var decoded = try decode(allocator, raw);
            if (r.is_pre_fresh and decoded.len != 0) {
                r.is_pre_fresh = false;
                decoded = std.mem.cutPrefix(u8, decoded, "\r\n") orelse std.mem.cutPrefix(u8, decoded, "\n") orelse decoded;
            }
            return pre.appendSlice(allocator, decoded);
        }
        const decoded = try decode(allocator, raw);
        var collapsed: std.ArrayList(u8) = try .initCapacity(allocator, decoded.len);
        for (decoded) |c| {
            if (isSpace(c)) {
                if (!r.is_space_before) collapsed.appendAssumeCapacity(' ');
                r.is_space_before = true;
            } else {
                collapsed.appendAssumeCapacity(c);
                r.is_space_before = false;
            }
        }
        if (collapsed.items.len == 0) return;
        r.last_text = @intCast(r.b.nodes.items.len);
        try r.b.leaf(.text, collapsed.items);
    }

    /// Ends the line: drops the space at the end of its last text, and lets
    /// none start the next.
    fn endLine(r: *Reader) void {
        r.is_space_before = true;
        const at = r.last_text orelse return;
        r.last_text = null;
        // A text it empties stays, since the end of a node closed around
        // it counts it, and shows nothing.
        const node = &r.b.nodes.items[at];
        node.text = std.mem.cutSuffix(u8, node.text, " ") orelse return;
    }

    fn preElement(r: *Reader, tag: Tag) Allocator.Error!void {
        if (std.ascii.eqlIgnoreCase(tag.name, "pre")) {
            if (tag.is_end) try r.closePre();
        } else if (std.ascii.eqlIgnoreCase(tag.name, "br")) {
            if (!tag.is_end) try r.pre.?.append(r.b.allocator, '\n');
        } else if (std.ascii.eqlIgnoreCase(tag.name, "code") and !tag.is_end) {
            // The language names itself in the class of the code, as
            // `language-zig`.
            const at = r.pre_node orelse return;
            const node = &r.b.nodes.items[at];
            if (node.text.len != 0) return;
            const class = tag.attribute("class") orelse return;
            var names = std.mem.tokenizeAny(u8, class, " \t\n");
            while (names.next()) |name| {
                const language = std.mem.cutPrefix(u8, name, "language-") orelse continue;
                node.text = try decode(r.b.allocator, language);
                break;
            }
        }
    }

    fn closePre(r: *Reader) Allocator.Error!void {
        const pre = r.pre.?;
        r.pre = null;
        const body = std.mem.cutSuffix(u8, pre.items, "\n") orelse pre.items;
        if (body.len != 0) try r.b.leaf(.text, body);
        if (r.pre_node) |at| {
            r.pre_node = null;
            // The `pre` is innermost: nothing opens inside one.
            std.safety.assert(r.b.stack[r.b.depth - 1] == at);
            r.b.close();
        }
        r.is_space_before = true;
        r.last_text = null;
    }
};

/// `raw` with its character references read: the named ones a message
/// writes, and the numbered ones. A reference it does not know stays as it
/// is.
fn decode(allocator: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, raw, '&') == null) return allocator.dupe(u8, raw);
    var out: std.ArrayList(u8) = try .initCapacity(allocator, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '&') {
            out.appendAssumeCapacity(raw[i]);
            i += 1;
            continue;
        }
        const end = std.mem.findScalarPos(u8, raw, i + 1, ';');
        if (end) |semicolon| if (semicolon - i <= 12) {
            const name = raw[i + 1 .. semicolon];
            var buffer: [4]u8 = undefined;
            if (referenceOf(name, &buffer)) |bytes| {
                // A reference is never shorter than what it stands for.
                out.appendSliceAssumeCapacity(bytes);
                i = semicolon + 1;
                continue;
            }
        };
        out.appendAssumeCapacity('&');
        i += 1;
    }
    return out.items;
}

const named_references: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "amp", "&" },   .{ "lt", "<" },   .{ "gt", ">" },
    .{ "quot", "\"" }, .{ "apos", "'" }, .{ "nbsp", "\u{a0}" },
    .{ "hellip", "…" },
    .{ "mdash", "—" },
    .{ "ndash", "–" },
    .{ "lsquo", "‘" },
    .{ "rsquo", "’" },
    .{ "ldquo", "“" },
    .{ "rdquo", "”" },
    .{ "laquo", "«" },
    .{ "raquo", "»" },
    .{ "bull", "•" },
    .{ "middot", "·" },
    .{ "times", "×" },
    .{ "copy", "©" },
    .{ "reg", "®" },
    .{ "trade", "™" },
    .{ "deg", "°" },
    .{ "euro", "€" },
    .{ "larr", "←" },
    .{ "rarr", "→" },
});

/// The bytes the reference `name`, between `&` and `;`, stands for.
fn referenceOf(name: []const u8, buffer: *[4]u8) ?[]const u8 {
    if (named_references.get(name)) |bytes| return bytes;
    const number = std.mem.cutPrefix(u8, name, "#") orelse return null;
    const code_point = if (number.len > 1 and (number[0] == 'x' or number[0] == 'X'))
        std.fmt.parseInt(u21, number[1..], 16) catch return null
    else
        std.fmt.parseInt(u21, number, 10) catch return null;
    // A NUL and what is no character stand for the replacement character,
    // as HTML reads them.
    const length = std.unicode.utf8Encode(if (code_point == 0) 0xfffd else code_point, buffer) catch
        std.unicode.utf8Encode(0xfffd, buffer) catch unreachable;
    return buffer[0..length];
}

const testing = std.testing;

fn expectNodes(source: []const u8, expected: []const struct { Kind, u32, []const u8 }) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const tree = try parse(arena_state.allocator(), source);
    errdefer for (tree.nodes, 0..) |node, i| std.debug.print("{d}: {t} end {d} \"{s}\"\n", .{ i, node.kind, node.end, node.text });
    try testing.expectEqual(expected.len, tree.nodes.len);
    for (expected, tree.nodes) |want, node| {
        try testing.expectEqual(want[0], node.kind);
        try testing.expectEqual(want[1], node.end);
        try testing.expectEqualStrings(want[2], node.text);
    }
}

test "spaces collapse, and none starts or ends a line" {
    try expectNodes("<p>\n  one   <b> two </b>  three\n</p>\n<p>four</p>", &.{
        .{ .paragraph, 5, "" },
        .{ .text, 2, "one " },
        .{ .bold, 4, "" },
        .{ .text, 4, "two " },
        .{ .text, 5, "three" },
        .{ .paragraph, 7, "" },
        .{ .text, 7, "four" },
    });
}

test "a reply's fallback and what cannot show are dropped" {
    try expectNodes("<mx-reply><blockquote>old <mx-reply>x</mx-reply></blockquote></mx-reply>new<script>alert(1)</script>", &.{
        .{ .text, 1, "new" },
    });
}

test "an unknown tag keeps its text, and a link of another scheme shows as text" {
    try expectNodes("<marquee>hi</marquee> <a href=\"javascript:alert(1)\">there</a>", &.{
        .{ .text, 1, "hi" },
        .{ .text, 2, " " },
        .{ .span, 4, "" },
        .{ .text, 4, "there" },
    });
}

test "a pre keeps its spaces and names its language" {
    try expectNodes("<pre><code class=\"language-zig\">\nconst a = 1;\n  &lt;b&gt;\n</code></pre>after", &.{
        .{ .code_block, 2, "zig" },
        .{ .text, 2, "const a = 1;\n  <b>" },
        .{ .text, 3, "after" },
    });
}

test "references read, and one it does not know stays" {
    try expectNodes("a &amp; b &#x1F600; &#65; &nope; &", &.{
        .{ .text, 1, "a & b 😀 A &nope; &" },
    });
}

test "an item ends the one before it, and a list keeps its start" {
    try expectNodes("<ol start=\"4\"><li>a<li>b</ol>", &.{
        .{ .ordered_list, 5, "" },
        .{ .list_item, 3, "" },
        .{ .text, 3, "a" },
        .{ .list_item, 5, "" },
        .{ .text, 5, "b" },
    });
}

test "a picture shows from the media repository, and as its words from anywhere else" {
    try expectNodes("<span data-mx-spoiler=\"why\">end</span> <img src=\"mxc://x/y\" alt=\":party:\"> <img src=\"https://x/y.png\" alt=\"a chart\"><img src=\"https://x/z.png\">", &.{
        .{ .spoiler, 2, "" },
        .{ .text, 2, "end" },
        .{ .text, 3, " " },
        .{ .image, 4, "" },
        .{ .text, 5, " " },
        .{ .text, 6, "a chart" },
    });
}

test "an image is an emoticon when it has the attribute, whatever its value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const tree = try parse(arena_state.allocator(), "<img data-mx-emoticon src=\"mxc://x/a\" alt=\"a &amp; b\" title=\"cat\" height=\"32\" /><img data-mx-emoticon=\"false\" src=mxc://x/b><img src='mxc://x/c' width=640 height=\"480px\">");
    try testing.expectEqualDeep(&[_]Formatted.Image{
        .{ .source = "mxc://x/a", .alt = "a & b", .title = "cat", .height = 32, .is_emoticon = true },
        .{ .source = "mxc://x/b", .is_emoticon = true },
        .{ .source = "mxc://x/c", .width = 640, .height = 480 },
    }, tree.images);
}

test "a span and a font take the colors the specification writes, and no other" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const cases = [_]struct { []const u8, ?u24, ?u24 }{
        .{ "<span data-mx-color=\"#Ff8000\">a</span>", 0xff8000, null },
        .{ "<span data-mx-bg-color='#000001' data-mx-color=#123456>a</span>", 0x123456, 0x000001 },
        .{ "<span data-mx-spoiler data-mx-color=\"#ff8000\">a</span>", 0xff8000, null },
        .{ "<font color=\"#00ff00\">a</font>", 0x00ff00, null },
        .{ "<font color=\"#00ff00\" data-mx-color=\"#0000ff\">a</font>", 0x0000ff, null },
        .{ "<span color=\"#00ff00\" style=\"color: #00ff00\">a</span>", null, null },
        .{ "<span data-mx-color=\"#fff\" data-mx-bg-color=\"#1_2_3_\">a</span>", null, null },
        .{ "<span data-mx-color=\"red; background: url(x)\" data-mx-bg-color=\"\">a</span>", null, null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const tree = try parse(arena_state.allocator(), case[0]);
        try testing.expectEqual(2, tree.nodes.len);
        try testing.expectEqual(case[1], tree.nodes[0].color);
        try testing.expectEqual(case[2], tree.nodes[0].background);
    }
}

test "a block starts a line, and a lone < stays" {
    try expectNodes("1 < 2<br>three <p>four</p>", &.{
        .{ .text, 1, "1 < 2" },
        .{ .line_break, 2, "" },
        .{ .text, 3, "three" },
        .{ .paragraph, 5, "" },
        .{ .text, 5, "four" },
    });
}
