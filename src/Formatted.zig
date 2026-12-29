//! A message's formatting, as the `formatted_body` of an `m.room.message`
//! gives it (`org.matrix.custom.html`): blocks holding runs of styled text
//! and links. The nodes lie in one list in the order they open, each with
//! the index past its last descendant, and none deeper than `max_depth`.

const Formatted = @This();

const std = @import("std");
const assert = std.safety.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const html = @import("Formatted/html.zig");
pub const markdown = @import("Formatted/markdown.zig");

nodes: []const Node,
/// The pictures of the `image` nodes, each of which names its own by
/// `number`.
images: []const Image = &.{},

/// The most nodes that nest. A node opened deeper is not kept, and what it
/// holds goes to the node around it.
pub const max_depth = 32;

pub const Node = struct {
    kind: Kind,
    /// The index past the node's last descendant: its children run from the
    /// index after it to here.
    end: u32,
    /// The text of a `text`, the address of a `link`, or the language of a
    /// `code_block`, which is empty when the sender named none.
    text: []const u8 = "",
    /// The level of a `heading`, from 1 to 6, the number of the first item of
    /// an `ordered_list`, or the place of an `image` in `images`.
    number: u32 = 0,
    /// The color of the text of a `span` or a `spoiler`, as `0xRRGGBB`, or
    /// null where the sender chose none (`data-mx-color`).
    color: ?u24 = null,
    /// The color behind it (`data-mx-bg-color`).
    background: ?u24 = null,
};

/// A picture in a line of text.
pub const Image = struct {
    /// Its `mxc://` URI, which `html.isAllowedPicture` accepts.
    source: []const u8,
    /// What it shows, in words (`alt`).
    alt: []const u8 = "",
    /// Its name (`title`), which for an emoticon is its shortcode.
    title: []const u8 = "",
    /// The size the sender asks for, in CSS pixels, or null for a side with
    /// none.
    width: ?u32 = null,
    height: ?u32 = null,
    /// Whether it is a custom emoticon (`data-mx-emoticon`), which shows as
    /// tall as the text around it, whatever its size says.
    is_emoticon: bool = false,

    /// The words that stand for the picture where it does not show.
    pub fn words(image: Image) []const u8 {
        if (image.alt.len != 0) return image.alt;
        if (image.title.len != 0) return image.title;
        return "(picture)";
    }
};

pub const Kind = enum(u8) {
    paragraph,
    heading,
    /// Preformatted text, which keeps its spaces and lines. It holds one
    /// `text`.
    code_block,
    quote,
    list,
    ordered_list,
    list_item,
    rule,
    /// A block that only holds others, such as a `div`.
    division,
    table,
    row,
    cell,
    header_cell,

    text,
    line_break,
    bold,
    italic,
    underline,
    strike,
    /// Code in a line, which holds one `text`.
    code,
    link,
    superscript,
    subscript,
    /// Text hidden until the reader asks for it (`data-mx-spoiler`).
    spoiler,
    /// A run that only holds others, such as a `span` or a `font`.
    span,
    /// A picture, which `images` describes.
    image,

    /// Whether a node of the kind lays out as a block, where the others
    /// lay out in a line of text.
    pub fn isBlock(kind: Kind) bool {
        return @backingInt(kind) <= @backingInt(Kind.header_cell);
    }
};

/// The nodes that are children of the node at `parent`, or of none for
/// null: those at the top of the tree.
pub fn children(formatted: Formatted, parent: ?u32) Children {
    const nodes = formatted.nodes;
    if (parent) |at| return .{ .nodes = nodes, .index = at + 1, .end = nodes[at].end };
    return .{ .nodes = nodes, .index = 0, .end = @intCast(nodes.len) };
}

/// Iterates over the children of a node, by index.
pub const Children = struct {
    nodes: []const Node,
    index: u32,
    end: u32,

    pub fn next(it: *Children) ?u32 {
        if (it.index >= it.end) return null;
        const at = it.index;
        it.index = it.nodes[at].end;
        return at;
    }

    /// How many are left.
    pub fn count(it: Children) u32 {
        var rest = it;
        var total: u32 = 0;
        while (rest.next()) |_| total += 1;
        return total;
    }
};

/// How many cells the longest row of the table at `table` has. The rows of
/// a table in one of its cells do not count.
pub fn countColumns(formatted: Formatted, table: u32) u32 {
    const nodes = formatted.nodes;
    var columns: u32 = 0;
    var at = table + 1;
    while (at < nodes[table].end) switch (nodes[at].kind) {
        .row => {
            columns = @max(columns, formatted.children(at).count());
            at = nodes[at].end;
        },
        // A `thead` or a `tbody` may hold the rows.
        .division => at += 1,
        else => at = nodes[at].end,
    };
    return columns;
}

/// A copy whose nodes, texts and images `allocator` holds.
pub fn clone(formatted: Formatted, allocator: Allocator) Allocator.Error!Formatted {
    const nodes = try allocator.dupe(Node, formatted.nodes);
    for (nodes) |*node| {
        if (node.text.len != 0) node.text = try allocator.dupe(u8, node.text);
    }
    const images = try allocator.dupe(Image, formatted.images);
    for (images) |*image| {
        image.source = try allocator.dupe(u8, image.source);
        image.alt = try allocator.dupe(u8, image.alt);
        image.title = try allocator.dupe(u8, image.title);
    }
    return .{ .nodes = nodes, .images = images };
}

/// Writes the HTML of the tree, as a `formatted_body` sends it, in the
/// tags `html.parse` reads back as the same tree.
pub fn format(formatted: Formatted, w: *Writer) Writer.Error!void {
    const nodes = formatted.nodes;
    var open: [max_depth]u32 = undefined;
    var depth: usize = 0;
    for (nodes, 0..) |node, i| {
        while (depth > 0 and nodes[open[depth - 1]].end <= i) {
            depth -= 1;
            try writeClose(w, nodes[open[depth]]);
        }
        if (node.kind == .image) try writeImage(w, formatted.images[node.number]) else try writeOpen(w, node);
        if (node.end > i + 1) {
            assert(depth < max_depth);
            open[depth] = @intCast(i);
            depth += 1;
        } else try writeClose(w, node);
    }
    while (depth > 0) {
        depth -= 1;
        try writeClose(w, nodes[open[depth]]);
    }
}

fn writeOpen(w: *Writer, node: Node) Writer.Error!void {
    switch (node.kind) {
        .text => try writeEscaped(w, node.text),
        .heading => try w.print("<h{d}>", .{node.number}),
        .code_block => if (node.text.len != 0) {
            try w.writeAll("<pre><code class=\"language-");
            try writeEscaped(w, node.text);
            try w.writeAll("\">");
        } else try w.writeAll("<pre><code>"),
        .ordered_list => if (node.number != 1) try w.print("<ol start=\"{d}\">", .{node.number}) else try w.writeAll("<ol>"),
        .link => {
            try w.writeAll("<a href=\"");
            try writeEscaped(w, node.text);
            try w.writeAll("\">");
        },
        .span, .spoiler => {
            try w.writeAll(if (node.kind == .spoiler) "<span data-mx-spoiler" else "<span");
            if (node.color) |color| try w.print(" data-mx-color=\"#{x:0>6}\"", .{color});
            if (node.background) |color| try w.print(" data-mx-bg-color=\"#{x:0>6}\"", .{color});
            try w.writeByte('>');
        },
        else => try w.print("<{s}>", .{tagOf(node.kind)}),
    }
}

fn writeImage(w: *Writer, image: Image) Writer.Error!void {
    try w.writeAll(if (image.is_emoticon) "<img data-mx-emoticon src=\"" else "<img src=\"");
    try writeEscaped(w, image.source);
    try w.writeByte('"');
    const names = [_]struct { []const u8, []const u8 }{ .{ "alt", image.alt }, .{ "title", image.title } };
    for (names) |name| if (name[1].len != 0) {
        try w.print(" {s}=\"", .{name[0]});
        try writeEscaped(w, name[1]);
        try w.writeByte('"');
    };
    if (image.width) |width| try w.print(" width=\"{d}\"", .{width});
    if (image.height) |height| try w.print(" height=\"{d}\"", .{height});
    try w.writeAll(" />");
}

fn writeClose(w: *Writer, node: Node) Writer.Error!void {
    switch (node.kind) {
        .text => {},
        .rule, .line_break, .image => {},
        .heading => try w.print("</h{d}>", .{node.number}),
        .code_block => try w.writeAll("</code></pre>"),
        .link => try w.writeAll("</a>"),
        .span, .spoiler => try w.writeAll("</span>"),
        else => try w.print("</{s}>", .{tagOf(node.kind)}),
    }
}

/// The tag that writes a node of `kind`, for a kind that writes one with
/// no attributes.
fn tagOf(kind: Kind) []const u8 {
    return switch (kind) {
        .paragraph => "p",
        .quote => "blockquote",
        .list => "ul",
        .ordered_list => "ol",
        .list_item => "li",
        .rule => "hr /",
        .division => "div",
        .table => "table",
        .row => "tr",
        .cell => "td",
        .header_cell => "th",
        .line_break => "br /",
        .bold => "strong",
        .italic => "em",
        .underline => "u",
        .strike => "del",
        .code => "code",
        .superscript => "sup",
        .subscript => "sub",
        .heading, .code_block, .text, .link, .spoiler, .span, .image => unreachable,
    };
}

/// Writes the tree's text with no formatting, each block and each row of a
/// table on a line of its own, a picture as its words and a spoiler as
/// `spoiler_text`, unless `options` shows it. A writer of a fixed buffer that
/// fills ends it with `error.WriteFailed`, and keeps what fit.
pub fn writePlain(formatted: Formatted, w: *Writer, options: PlainOptions) Writer.Error!void {
    var is_line_start = true;
    try formatted.writePlainNodes(w, options, 0, formatted.nodes.len, &is_line_start);
}

/// Writes the nodes from `start` to before `end`. `is_line_start` says whether
/// a block goes on where the text stands.
fn writePlainNodes(formatted: Formatted, w: *Writer, options: PlainOptions, start: usize, end: usize, is_line_start: *bool) Writer.Error!void {
    var i = start;
    while (i < end) {
        const node = formatted.nodes[i];
        if (node.kind.isBlock() and !is_line_start.*) {
            try w.writeByte('\n');
            is_line_start.* = true;
        }
        switch (node.kind) {
            .text => if (node.text.len != 0) {
                try w.writeAll(node.text);
                is_line_start.* = node.text[node.text.len - 1] == '\n';
            },
            .line_break => {
                try w.writeByte('\n');
                is_line_start.* = true;
            },
            .spoiler => if (!options.shows_spoilers) {
                try w.writeAll(spoiler_text);
                is_line_start.* = false;
                i = node.end;
                continue;
            },
            .image => {
                try w.writeAll(formatted.images[node.number].words());
                is_line_start.* = false;
            },
            .row => {
                var cells = formatted.children(@intCast(i));
                const is_parted = cells.count() > 1;
                var is_first = true;
                while (cells.next()) |cell| : (is_first = false) {
                    if (!is_first) try w.writeByte(options.cell_separator);
                    is_line_start.* = true;
                    try formatted.writePlainNodes(w, options, cell + 1, formatted.nodes[cell].end, is_line_start);
                }
                // A separator stands on the line where the last cell is empty.
                if (is_parted) is_line_start.* = false;
                i = node.end;
                continue;
            },
            else => {},
        }
        i += 1;
    }
}

pub const PlainOptions = struct {
    shows_spoilers: bool = false,
    /// What stands between two cells of a row.
    cell_separator: u8 = ' ',
};

/// What plain text shows of a spoiler, which it must not give away.
pub const spoiler_text = "(spoiler)";

/// Writes `text` with the characters that HTML reads as markup written as
/// references.
pub fn writeEscaped(w: *Writer, text: []const u8) Writer.Error!void {
    var start: usize = 0;
    for (text, 0..) |c, i| {
        const reference = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        try w.writeAll(text[start..i]);
        try w.writeAll(reference);
        start = i + 1;
    }
    try w.writeAll(text[start..]);
}

/// Builds a tree in the order it reads: `open` a node, add what it holds,
/// and `close` it.
pub const Builder = struct {
    allocator: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    images: std.ArrayList(Image) = .empty,
    /// The open nodes by index, outermost first.
    stack: [max_depth]u32 = undefined,
    depth: u8 = 0,

    pub fn init(allocator: Allocator) Builder {
        return .{ .allocator = allocator };
    }

    /// Opens a node of `kind`, or keeps none and returns false where it
    /// would lie deeper than `max_depth`, so that what follows goes to the
    /// node around it.
    pub fn open(b: *Builder, kind: Kind, text: []const u8, number: u32) Allocator.Error!bool {
        if (b.depth == max_depth) return false;
        const at: u32 = @intCast(b.nodes.items.len);
        try b.nodes.append(b.allocator, .{ .kind = kind, .end = at + 1, .text = text, .number = number });
        b.stack[b.depth] = at;
        b.depth += 1;
        return true;
    }

    /// Closes the innermost open node.
    pub fn close(b: *Builder) void {
        assert(b.depth > 0);
        b.depth -= 1;
        b.nodes.items[b.stack[b.depth]].end = @intCast(b.nodes.items.len);
    }

    /// Adds a node that holds nothing: a text, a line break or a rule.
    pub fn leaf(b: *Builder, kind: Kind, text: []const u8) Allocator.Error!void {
        const at: u32 = @intCast(b.nodes.items.len);
        try b.nodes.append(b.allocator, .{ .kind = kind, .end = at + 1, .text = text });
    }

    /// Adds a picture, whose strings the caller keeps as long as the tree.
    pub fn addImage(b: *Builder, image: Image) Allocator.Error!void {
        const at: u32 = @intCast(b.nodes.items.len);
        try b.images.append(b.allocator, image);
        try b.nodes.append(b.allocator, .{ .kind = .image, .end = at + 1, .number = @intCast(b.images.items.len - 1) });
    }

    /// The kind of the innermost open node, or null at the top.
    pub fn innermost(b: *const Builder) ?Kind {
        if (b.depth == 0) return null;
        return b.nodes.items[b.stack[b.depth - 1]].kind;
    }

    /// Replaces the paragraph that is the only child of the innermost open
    /// node, or of the top when none is open, with what it holds, so that a
    /// list item of one paragraph shows its text alone.
    pub fn unwrapParagraph(b: *Builder) void {
        const first: u32 = if (b.depth == 0) 0 else b.stack[b.depth - 1] + 1;
        const nodes = b.nodes.items;
        if (first >= nodes.len or nodes[first].kind != .paragraph or nodes[first].end != nodes.len) return;
        _ = b.nodes.orderedRemove(first);
        for (b.nodes.items[first..]) |*node| node.end -= 1;
    }

    /// Takes away every paragraph that is a child of the innermost open
    /// node, and keeps what each holds in its place, as the items of a
    /// tight list show their text with no paragraph.
    pub fn unwrapParagraphs(b: *Builder) void {
        var at: u32 = if (b.depth == 0) 0 else b.stack[b.depth - 1] + 1;
        while (at < b.nodes.items.len) {
            const node = b.nodes.items[at];
            if (node.kind != .paragraph) {
                at = node.end;
                continue;
            }
            _ = b.nodes.orderedRemove(at);
            for (b.nodes.items[at..]) |*after| after.end -= 1;
            // What it held now lies from `at` to its end, one sooner.
            at = node.end - 1;
        }
    }

    /// Closes every open node and returns the tree, whose nodes and images
    /// the allocator holds.
    pub fn finish(b: *Builder) Allocator.Error!Formatted {
        while (b.depth > 0) b.close();
        return .{ .nodes = try b.nodes.toOwnedSlice(b.allocator), .images = try b.images.toOwnedSlice(b.allocator) };
    }
};

const testing = std.testing;

test "a tree writes the HTML that reads back as it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "<p>Run <code>zig build</code> &amp; <strong>then</strong>:</p><pre><code class=\"language-sh\">ls -l\n</code></pre><ol start=\"3\"><li>three</li><li><a href=\"https://ziglang.org/\">four</a></li></ol><hr /><p>a<br />b <span data-mx-spoiler data-mx-color=\"#00ff7f\">hid</span> <span data-mx-color=\"#0a0B0c\" data-mx-bg-color=\"#ffffff\">ink</span></p><p><img height=\"32\" title=\"cat_wave\" alt=\"a &quot;cat&quot;\" src=\"mxc://example.org/abc123\" data-mx-emoticon=\"\"><img src=\"mxc://example.org/d-4\" width=\"120\"></p>";
    const tree = try html.parse(arena, source);
    var written: Writer.Allocating = .init(arena);
    try tree.format(&written.writer);
    try testing.expectEqualStrings(
        "<p>Run <code>zig build</code> &amp; <strong>then</strong>:</p><pre><code class=\"language-sh\">ls -l</code></pre><ol start=\"3\"><li>three</li><li><a href=\"https://ziglang.org/\">four</a></li></ol><hr /><p>a<br />b <span data-mx-spoiler data-mx-color=\"#00ff7f\">hid</span> <span data-mx-color=\"#0a0b0c\" data-mx-bg-color=\"#ffffff\">ink</span></p><p><img data-mx-emoticon src=\"mxc://example.org/abc123\" alt=\"a &quot;cat&quot;\" title=\"cat_wave\" height=\"32\" /><img src=\"mxc://example.org/d-4\" width=\"120\" /></p>",
        written.written(),
    );
    const again = try html.parse(arena, written.written());
    try testing.expectEqual(tree.nodes.len, again.nodes.len);
    for (tree.nodes, again.nodes) |a, b| {
        try testing.expectEqual(a.kind, b.kind);
        try testing.expectEqual(a.end, b.end);
        try testing.expectEqualStrings(a.text, b.text);
        try testing.expectEqual(a.color, b.color);
        try testing.expectEqual(a.background, b.background);
        try testing.expectEqual(a.number, b.number);
    }
    try testing.expectEqualDeep(tree.images, again.images);
}

test countColumns {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, u32 }{
        .{ "<table></table>", 0 },
        .{ "<table><tr><td>a</td></tr><tr><td>b</td><td>c</td></tr></table>", 2 },
        .{ "<table><caption>a</caption><thead><tr><th>b</th><th>c</th></tr></thead><tbody><tr><td>d</td></tr></tbody></table>", 2 },
        .{ "<table><tr><td><table><tr><td>a</td><td>b</td></tr></table></td></tr></table>", 1 },
    }) |case| {
        const source, const expected = case;
        const tree = try html.parse(arena, source);
        try testing.expectEqual(.table, tree.nodes[0].kind);
        try testing.expectEqual(expected, tree.countColumns(0));
    }
}

test "a clone keeps its pictures when what it copied goes" {
    var source_state: std.heap.ArenaAllocator = .init(testing.allocator);
    const tree = html.parse(source_state.allocator(), "<img data-mx-emoticon src=\"mxc://x/y\" alt=\"a cat\" title=\"cat\">") catch |err| {
        source_state.deinit();
        return err;
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const copy = tree.clone(arena_state.allocator());
    source_state.deinit();
    try testing.expectEqualDeep(&[_]Image{.{ .source = "mxc://x/y", .alt = "a cat", .title = "cat", .is_emoticon = true }}, (try copy).images);
}

test writePlain {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const tree = try html.parse(arena_state.allocator(), "<p>Try <strong>this</strong>:</p><pre><code>ls\n-l</code></pre><ul><li>one</li><li>two<br>three</li></ul>");
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try tree.writePlain(&w, .{});
    try testing.expectEqualStrings("Try this:\nls\n-l\none\ntwo\nthree", w.buffered());

    const hidden = try html.parse(arena_state.allocator(), "It was <span data-mx-spoiler>the <em>butler</em></span>!");
    w = .fixed(&buffer);
    try hidden.writePlain(&w, .{});
    try testing.expectEqualStrings("It was (spoiler)!", w.buffered());

    const pictured = try html.parse(arena_state.allocator(), "Hi <img data-mx-emoticon src=\"mxc://x/y\" title=\":wave:\"> <img src=\"mxc://x/z\">");
    w = .fixed(&buffer);
    try pictured.writePlain(&w, .{});
    try testing.expectEqualStrings("Hi :wave: (picture)", w.buffered());

    const table = try html.parse(arena_state.allocator(), "<p>Plan</p><table><tr><th>a</th><th>b</th></tr><tr><td></td><td><p>c</p><p>d</p></td></tr><tr><td>e</td><td></td></tr><tr><td></td></tr></table>f");
    w = .fixed(&buffer);
    try table.writePlain(&w, .{ .cell_separator = '\t' });
    try testing.expectEqualStrings("Plan\na\tb\n\tc\nd\ne\t\nf", w.buffered());
    w = .fixed(&buffer);
    try table.writePlain(&w, .{});
    try testing.expectStringStartsWith(w.buffered(), "Plan\na b\n");
}

test "a builder keeps nothing deeper than max_depth" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var b: Builder = .init(arena_state.allocator());
    var kept: usize = 0;
    for (0..max_depth + 5) |_| {
        if (try b.open(.bold, "", 0)) kept += 1;
    }
    try b.leaf(.text, "deep");
    const tree = try b.finish();
    try testing.expectEqual(max_depth, kept);
    try testing.expectEqual(max_depth + 1, tree.nodes.len);
    try testing.expectEqual(tree.nodes.len, tree.nodes[0].end);
}

test "a lone paragraph unwraps to what it holds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var b: Builder = .init(arena_state.allocator());
    _ = try b.open(.list_item, "", 0);
    _ = try b.open(.paragraph, "", 0);
    try b.leaf(.text, "one");
    _ = try b.open(.bold, "", 0);
    try b.leaf(.text, "two");
    b.close();
    b.close();
    b.unwrapParagraph();
    b.close();
    const tree = try b.finish();
    try testing.expectEqual(4, tree.nodes.len);
    try testing.expectEqual(Kind.text, tree.nodes[1].kind);
    try testing.expectEqual(4, tree.nodes[0].end);
    try testing.expectEqual(4, tree.nodes[2].end);
}
