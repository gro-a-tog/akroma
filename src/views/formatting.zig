//! Shows a message's formatting (`Formatted`) in the classes `app.css`
//! styles under "Formatted messages". A block that holds runs and blocks
//! shows each stretch of runs as a paragraph, as CSS makes an anonymous
//! block box (css-display-3 §2.5).

const std = @import("std");
const Allocator = std.mem.Allocator;
const zui = @import("zui");
const Ui = zui.Ui;
const Point = zui.geometry.Point;
const Class = zui.Tape.Class;
const Formatted = @import("../Formatted.zig");
const look = @import("look.zig");
const Message = @import("Message.zig");
const Room = @import("../Room.zig");
const media = @import("../media.zig");
const pictures = @import("pictures.zig");

/// Writes `formatted` as the body of a message, slanted for an emote, and
/// large when it is a few emoji. Its pictures come from `cache`, and show
/// as their words when there is none. `link_grab` is the `grab` of its
/// links (`Message.openLink`).
pub fn write(ui: *Ui, cache: ?*media.Cache, link_grab: *Point, formatted: Formatted, is_emote: bool) Allocator.Error!void {
    const classes: []const Class = if (is_emote)
        comptime &.{ .named("body"), .named("formatted"), .named("emote") }
    else
        comptime &.{ .named("body"), .named("formatted") };
    const node = ui.open(.{ .id = .named("formatted"), .width = .fill, .gap = block_gap, .classes = classes });
    defer ui.close(node);
    if (isOnlyEmoji(formatted)) ui.styleText(.{ .size = 30 });
    var writer: Writer = .{ .ui = ui, .cache = cache, .link_grab = link_grab, .formatted = formatted };
    try writer.blocks(formatted.children(null));
}

/// Whether `formatted` is a few emoji and custom emoticons and nothing
/// else, as `Message.isOnlyEmoji` finds in a text.
fn isOnlyEmoji(formatted: Formatted) bool {
    var count: usize = 0;
    for (formatted.nodes) |node| switch (node.kind) {
        .paragraph, .division, .span => {},
        .text => {
            const text = std.mem.trim(u8, node.text, " ");
            if (text.len == 0) continue;
            if (!Message.isOnlyEmoji(text)) return false;
            count += 1;
        },
        .image => {
            if (!formatted.images[node.number].is_emoticon) return false;
            count += 1;
        },
        else => return false,
    };
    return count != 0 and count <= 12;
}

/// The room between two blocks.
const block_gap = 6;

/// The narrowest a cell of a table gets. A table whose cells need more than
/// its message has scrolls.
const min_cell_width = 96;

/// The room between two cells of a row.
const cell_gap = 16;

/// The largest a picture in a line shows, the size of its thumbnail at two
/// pixels to a point. `.inline-picture` of the sheet has the same bounds,
/// for a picture whose size the sender does not say.
const inline_bounds = [2]f32{ Message.media_width, 240 };

const heading_classes = [6][]const Class{
    &.{ .named("paragraph"), .named("heading-1") }, &.{ .named("paragraph"), .named("heading-2") }, &.{ .named("paragraph"), .named("heading-3") },
    &.{ .named("paragraph"), .named("heading-4") }, &.{ .named("paragraph"), .named("heading-5") }, &.{ .named("paragraph"), .named("heading-6") },
};

/// The bullet of an item of a list inside as many lists, less one.
const bullets = [_][]const u8{ "•", "◦", "▪" };

const Writer = struct {
    ui: *Ui,
    cache: ?*media.Cache,
    link_grab: *Point,
    formatted: Formatted,
    /// How many web addresses in texts became links, whose ids count on
    /// from the nodes'.
    found_links: u32 = 0,
    /// How many lists hold what is being written.
    list_depth: u8 = 0,
    /// How many links hold it, inside which an address is no link.
    link_depth: u8 = 0,
    /// How many cells the longest row of the table around it has.
    columns: u32 = 0,

    fn blocks(w: *Writer, children: Formatted.Children) Allocator.Error!void {
        const nodes = w.formatted.nodes;
        var it = children;
        while (it.next()) |at| {
            if (nodes[at].kind.isBlock()) {
                try w.block(at);
                continue;
            }
            // The runs up to the next block make a paragraph.
            var end = nodes[at].end;
            while (end < it.end and !nodes[end].kind.isBlock()) end = nodes[end].end;
            it.index = end;
            if (w.isBlank(at, end)) continue;
            const anonymous = w.ui.openParagraph(.{ .id = .index(at), .width = .fill, .classes = comptime &.{.named("paragraph")} }, .{});
            defer w.ui.closeParagraph(anonymous);
            try w.runs(at, end);
        }
    }

    /// Whether the nodes from `first` to `end` show nothing: texts of
    /// spaces alone.
    fn isBlank(w: *const Writer, first: u32, end: u32) bool {
        for (w.formatted.nodes[first..end]) |node| {
            if (node.kind != .text) return false;
            if (std.mem.trim(u8, node.text, " ").len != 0) return false;
        }
        return true;
    }

    /// The class that has what the node at `at` holds run from the side its
    /// first strong letter sets.
    fn directionClass(w: *const Writer, at: u32) Class {
        const nodes = w.formatted.nodes;
        for (nodes[at..nodes[at].end]) |node| {
            if (node.kind != .text) continue;
            if (look.directionOf(node.text)) |direction| return look.directionClass(direction);
        }
        return look.directionClass(.left_to_right);
    }

    fn block(w: *Writer, at: u32) Allocator.Error!void {
        const ui = w.ui;
        const node = w.formatted.nodes[at];
        const children = w.formatted.children(at);
        switch (node.kind) {
            .paragraph => try w.paragraph(at, comptime &.{.named("paragraph")}),
            .heading => try w.paragraph(at, heading_classes[std.math.clamp(node.number, 1, 6) - 1]),
            .code_block => {
                const box = ui.open(.{
                    .id = .index(at),
                    .width = .fill,
                    .padding = .{ .left = 10, .right = 10, .top = 8, .bottom = 8 },
                    .classes = comptime &.{ .named("code-block"), .named("type-code") },
                });
                defer ui.close(box);
                const lines = ui.openParagraph(.{ .width = .fill }, .{});
                defer ui.closeParagraph(lines);
                var it = children;
                while (it.next()) |child| ui.write(w.formatted.nodes[child].text, .{ .wrap = .words });
            },
            .quote => {
                const box = ui.open(.{
                    .id = .index(at),
                    .width = .fill,
                    .gap = block_gap,
                    .padding = .{ .top = 2, .bottom = 2 },
                    .classes = &.{ .named("formatted-quote"), w.directionClass(at) },
                });
                defer ui.close(box);
                try w.blocks(children);
            },
            .list, .ordered_list => try w.list(at),
            .table => {
                const box = ui.open(.{ .id = .index(at), .width = .fill, .gap = 4, .classes = &.{ .named("formatted-table"), w.directionClass(at) } });
                defer ui.close(box);
                ui.describe(box, .{ .role = .table });
                const around = w.columns;
                defer w.columns = around;
                w.columns = w.formatted.countColumns(at);
                try w.blocks(children);
            },
            .row => {
                const box = ui.open(.{ .id = .index(at), .direction = .row, .width = .fill, .gap = cell_gap });
                defer ui.close(box);
                ui.describe(box, .{ .role = .row });
                var it = children;
                while (it.next()) |cell| {
                    const is_header = w.formatted.nodes[cell].kind == .header_cell;
                    const cell_box = ui.open(.{
                        .id = .index(cell),
                        .width = .{ .grow = 1 },
                        .min_width = .{ .fixed = min_cell_width },
                        .gap = block_gap,
                        .classes = if (is_header) comptime &.{.named("bold")} else &.{},
                    });
                    defer ui.close(cell_box);
                    // A copy puts a tab between the cells of a row.
                    ui.describe(cell_box, .{ .role = .cell });
                    try w.blocks(w.formatted.children(cell));
                }
                // One box takes the room of all the cells that the row
                // lacks, so that its own keep to their columns.
                const missing: f32 = @floatFromInt(w.columns -| children.count());
                if (missing != 0) {
                    const room = ui.open(.{
                        .width = .{ .grow = missing },
                        .min_width = .{ .fixed = missing * min_cell_width },
                        .margin = .{ .left = .{ .fixed = (missing - 1) * cell_gap } },
                    });
                    ui.close(room);
                }
            },
            .rule => {
                const line = ui.open(.{ .id = .index(at), .width = .fill, .height = .{ .fixed = 1 }, .classes = comptime &.{.named("formatted-rule")} });
                ui.close(line);
            },
            // A cell or an item outside a row or a list shows what it
            // holds, as a division does.
            .division, .list_item, .cell, .header_cell => {
                const box = ui.open(.{ .id = .index(at), .width = .fill, .gap = block_gap });
                defer ui.close(box);
                try w.blocks(children);
            },
            .text, .line_break, .bold, .italic, .underline, .strike, .code, .link, .superscript, .subscript, .spoiler, .span, .image => unreachable,
        }
    }

    fn paragraph(w: *Writer, at: u32, classes: []const Class) Allocator.Error!void {
        const node = w.formatted.nodes[at];
        const paragraph_node = w.ui.openParagraph(.{ .id = .index(at), .width = .fill, .classes = classes }, .{});
        defer w.ui.closeParagraph(paragraph_node);
        try w.runs(at + 1, node.end);
    }

    fn list(w: *Writer, at: u32) Allocator.Error!void {
        const ui = w.ui;
        const nodes = w.formatted.nodes;
        const node = nodes[at];
        const is_ordered = node.kind == .ordered_list;
        const box = ui.open(.{ .id = .index(at), .width = .fill, .gap = 3 });
        defer ui.close(box);
        w.list_depth += 1;
        defer w.list_depth -= 1;
        var number = node.number;
        var it = w.formatted.children(at);
        const marker_width: f32 = if (is_ordered) numberWidth(number +| it.count()) else 12;
        while (it.next()) |child| {
            const row = ui.open(.{ .id = .index(child), .direction = .row, .width = .fill, .align_cross = .baseline, .gap = 6, .classes = &.{w.directionClass(child)} });
            defer ui.close(row);
            const marker = ui.openParagraph(.{
                .width = .{ .fixed = marker_width },
                .classes = comptime &.{.named("list-marker")},
            }, .{ .text_align = .end });
            if (is_ordered) {
                ui.print("{d}.", .{number}, .{ .wrap = .none });
                number +%= 1;
            } else ui.write(bullets[@min(w.list_depth, bullets.len) - 1], .{});
            ui.closeParagraph(marker);
            const content = ui.open(.{ .width = .fill, .gap = block_gap });
            defer ui.close(content);
            // What a list holds besides its items shows as an item does.
            const holds: Formatted.Children = if (nodes[child].kind == .list_item)
                w.formatted.children(child)
            else
                .{ .nodes = nodes, .index = child, .end = nodes[child].end };
            try w.blocks(holds);
        }
    }

    /// The width that holds each number of a list before `end` and its dot. One
    /// width for all of them lines up what the items hold.
    fn numberWidth(end: u32) f32 {
        const digits: f32 = @floatFromInt(@as(u32, std.math.log10_int(@max(end -| 1, 10))) + 1);
        return 4 + 9 * digits;
    }

    fn runs(w: *Writer, first: u32, end: u32) Allocator.Error!void {
        var at = first;
        while (at < end) : (at = w.formatted.nodes[at].end) try w.run(at);
    }

    fn run(w: *Writer, at: u32) Allocator.Error!void {
        const ui = w.ui;
        const node = w.formatted.nodes[at];
        switch (node.kind) {
            .text => w.text(node.text),
            .line_break => ui.write("\n", .{}),
            .bold => try w.span(at, comptime &.{.named("bold")}),
            .italic => try w.span(at, comptime &.{.named("italic")}),
            .underline => try w.span(at, comptime &.{.named("underline")}),
            .strike => try w.span(at, comptime &.{.named("strike")}),
            .superscript => try w.span(at, comptime &.{.named("superscript")}),
            .subscript => try w.span(at, comptime &.{.named("subscript")}),
            .span => try w.colored(at),
            .spoiler => {
                // It shows while the pointer is on it, as the sheet's
                // `:hover` gives it.
                const box = ui.open(.{ .id = .index(at), .cursor = .pointer, .classes = comptime &.{.named("spoiler")} });
                defer ui.close(box);
                try w.colored(at);
            },
            .code => {
                const box = ui.open(.{ .id = .index(at), .classes = comptime &.{ .named("code"), .named("type-code") } });
                defer ui.close(box);
                w.link_depth += 1;
                defer w.link_depth -= 1;
                try w.runs(at + 1, node.end);
            },
            .link => {
                const link = Message.openLink(ui, w.link_grab, .index(at), node.text);
                defer ui.close(link);
                w.link_depth += 1;
                defer w.link_depth -= 1;
                try w.runs(at + 1, node.end);
            },
            // A block inside a run, as a paragraph in a `b`, shows its runs.
            .code_block, .paragraph, .heading, .quote, .list, .ordered_list, .list_item, .division, .table, .row, .cell, .header_cell => try w.runs(at + 1, node.end),
            .rule => {},
            .image => try w.image(at),
        }
    }

    /// Shows the picture of the `image` at `at` in the line. A well as
    /// large stands for one whose size is known while it comes, and its
    /// words for any other and for one that cannot show.
    fn image(w: *Writer, at: u32) Allocator.Error!void {
        const ui = w.ui;
        const shown = w.formatted.images[w.formatted.nodes[at].number];
        const words = shown.words();
        // A name to read under the pointer, except where the pointer opens
        // a link.
        const has_name = shown.is_emoticon and shown.title.len != 0 and w.link_depth == 0;
        const outer = ui.open(.{ .id = .index(at), .cursor = if (has_name) .help else .auto });
        defer {
            ui.describe(outer, .{ .role = .image, .name = words });
            ui.close(outer);
        }
        const box = boxOf(shown);
        const picture: Room.Picture = .{ .source = .{ .url = shown.source }, .width = 0, .height = 0 };
        const want = if (shown.is_emoticon) pictures.emoticon else pictures.timeline;
        switch (try pictures.image(ui, w.cache, picture, want, box, .{})) {
            .shown => {},
            .loading => if (shown.is_emoticon or box.aspect_ratio != 0) {
                var well = box;
                well.classes = if (shown.is_emoticon)
                    comptime &.{ .named("emoticon"), .named("coming") }
                else
                    comptime &.{ .named("inline-picture"), .named("coming") };
                ui.close(ui.open(well));
            } else ui.write(words, .{ .wrap = .words }),
            .failed => ui.write(words, .{ .wrap = .words }),
        }
        if (has_name) ui.tooltip(outer, shown.title, .{});
    }

    /// The box of `shown`, which the sheet bounds, and sizes for an
    /// emoticon. A size the sender gives keeps its proportions.
    fn boxOf(shown: Formatted.Image) zui.style.Box {
        var box: zui.style.Box = .{
            .display = .inline_block,
            .classes = if (shown.is_emoticon) comptime &.{.named("emoticon")} else comptime &.{.named("inline-picture")},
        };
        if (shown.is_emoticon) return box;
        if (shown.width) |width| if (shown.height) |height| {
            const size = media.fitWithin(width, height, inline_bounds);
            box.width = .{ .fixed = @max(size[0], 1) };
            box.aspect_ratio = @max(size[0], 1) / @max(size[1], 1);
            return box;
        };
        if (shown.width) |width| box.width = .{ .fixed = @min(@as(f32, @floatFromInt(width)), inline_bounds[0]) };
        if (shown.height) |height| box.height = .{ .fixed = @min(@as(f32, @floatFromInt(height)), inline_bounds[1]) };
        return box;
    }

    /// Writes what the node at `at` holds in the colors its sender gave it,
    /// which the sheet reads from custom properties.
    fn colored(w: *Writer, at: u32) Allocator.Error!void {
        const ui = w.ui;
        const node = w.formatted.nodes[at];
        const classes: []const Class = if (node.color != null and node.background != null)
            comptime &.{ .named("colored"), .named("marked") }
        else if (node.color != null)
            comptime &.{.named("colored")}
        else if (node.background != null)
            comptime &.{.named("marked")}
        else
            return w.runs(at + 1, node.end);
        const box = ui.open(.{ .id = .index(at), .classes = classes });
        defer ui.close(box);
        if (node.color) |color| ui.printCustom(box, "--sender-color", "#{x:0>6}", .{color});
        if (node.background) |color| ui.printCustom(box, "--sender-background", "#{x:0>6}", .{color});
        try w.runs(at + 1, node.end);
    }

    fn span(w: *Writer, at: u32, classes: []const Class) Allocator.Error!void {
        const box = w.ui.open(.{ .id = .index(at), .classes = classes });
        defer w.ui.close(box);
        try w.runs(at + 1, w.formatted.nodes[at].end);
    }

    /// Writes `text`, its web addresses as links unless a link or code
    /// holds it.
    fn text(w: *Writer, bytes: []const u8) void {
        const ui = w.ui;
        if (bytes.len == 0) return;
        if (w.link_depth != 0) return ui.write(bytes, .{ .wrap = .words });
        var rest = bytes;
        while (rest.len != 0) {
            const found = Message.findLink(rest) orelse {
                ui.write(rest, .{ .wrap = .words });
                break;
            };
            if (found.start != 0) ui.write(rest[0..found.start], .{ .wrap = .words });
            const uri = rest[found.start..found.end];
            const id: u64 = w.formatted.nodes.len + w.found_links;
            w.found_links += 1;
            const link = Message.openLink(ui, w.link_grab, .index(id), uri);
            ui.write(uri, .{ .wrap = .words });
            ui.close(link);
            rest = rest[found.end..];
        }
    }
};

const testing = std.testing;

/// A message's body alone in a window.
const Body = struct {
    link_grab: Point = .{},

    pub const Props = struct {
        cache: ?*media.Cache,
        formatted: Formatted,
    };

    pub fn render(body: *Body, ui: *Ui, props: Props) !void {
        try write(ui, props.cache, &body.link_grab, props.formatted, false);
    }
};

/// The rectangles of the pictures that `driver` draws, which the caller
/// frees.
fn drawnPictures(driver: *const zui.testing.Harness.Driver) ![]zui.geometry.Rect {
    const records = try driver.records(testing.allocator);
    defer testing.allocator.free(records);
    var rects: std.ArrayList(zui.geometry.Rect) = .empty;
    errdefer rects.deinit(testing.allocator);
    for (records) |record| if (record.kind == .image) try rects.append(testing.allocator, record.rect);
    return rects.toOwnedSlice(testing.allocator);
}

fn ignore(_: *zui.input.Wake, _: std.Io) void {}

test "a picture in a line shows once it came, and its words where it does not" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const tree = try Formatted.html.parse(arena_state.allocator(), "one <img data-mx-emoticon src=\"mxc://x/cat\" title=\":cat:\"> <img src=\"mxc://x/hill\" alt=\"a hill\" width=\"640\" height=\"320\"> <img src=\"mxc://x/gone\" alt=\"a far one\">");
    var cache: media.Cache = .init(gpa, testing.io, .{});
    defer cache.deinit();
    var wake: zui.input.Wake = .init(ignore);
    var harness: zui.testing.Harness = .init(gpa, testing.io, .{});
    defer harness.deinit();
    const w = try harness.openWindow(Body, .{ .cache = &cache, .formatted = tree }, .{ .wake = &wake, .size = .{ .w = 800, .h = 600 } });
    try w.window.setSheet(@import("../sheet.zig").source, null);
    try w.settle();
    // A well as large stands for one whose size is known.
    try w.expectNoText(":cat:");
    try w.expectNoText("a hill");
    try w.expectText("a far one");

    const pixels: [4][4]u8 = @splat(.{ 0x20, 0x60, 0xa0, 0xff });
    const gone = (try cache.next()).?;
    try testing.expectEqualStrings("mxc://x/gone", gone.request.source.url);
    try testing.expectEqual(pictures.timeline, gone.request.want);
    cache.finish(gone, .failed);
    cache.finish((try cache.next()).?, .{ .bytes = try zui.image.encodePng(gpa, 2, 1, std.mem.sliceAsBytes(pixels[0..2])) });
    const cat = (try cache.next()).?;
    try testing.expectEqual(pictures.emoticon, cat.request.want);
    cache.finish(cat, .{ .bytes = try zui.image.encodePng(gpa, 2, 2, std.mem.sliceAsBytes(&pixels)) });
    // zui decodes each off the frame, and wakes the window once it has.
    var drawn: []zui.geometry.Rect = &.{};
    defer gpa.free(drawn);
    var tokens: [zui.input.Wake.capacity]zui.input.Wake.Token = undefined;
    for (0..500) |_| {
        try w.window.wake(wake.drain(testing.io, &tokens));
        try w.settle();
        gpa.free(drawn);
        drawn = &.{};
        drawn = try drawnPictures(w);
        if (drawn.len == 2) break;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expectEqual(2, drawn.len);
    try testing.expectEqual([2]f32{ 21, 21 }, .{ drawn[0].w, drawn[0].h });
    try testing.expectEqual([2]f32{ 320, 160 }, .{ drawn[1].w, drawn[1].h });
    try w.expectText("a far one");
}

test "the bullet of an item stands on its first line, however tall" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const tree = try Formatted.html.parse(arena_state.allocator(), "<ul><li>a <img src=\"mxc://x/hill\" width=\"30\" height=\"44\"></li></ul>");
    var cache: media.Cache = .init(gpa, testing.io, .{});
    defer cache.deinit();
    var wake: zui.input.Wake = .init(ignore);
    var harness: zui.testing.Harness = .init(gpa, testing.io, .{});
    defer harness.deinit();
    const w = try harness.openWindow(Body, .{ .cache = &cache, .formatted = tree }, .{ .wake = &wake, .size = .{ .w = 800, .h = 600 } });
    try w.window.setSheet(@import("../sheet.zig").source, null);
    try w.settle();
    const records = try w.records(gpa);
    defer gpa.free(records);
    var glyphs: [2]zui.geometry.Rect = undefined;
    var len: usize = 0;
    for (records) |record| {
        if (record.kind != .glyph or len == glyphs.len) continue;
        glyphs[len] = record.rect;
        len += 1;
    }
    try testing.expectEqual(glyphs.len, len);
    try testing.expectEqual(glyphs[1].y + glyphs[1].h, glyphs[0].y + glyphs[0].h);
}

test "the number of an item keeps its dot, and what the items of a list hold lines up" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const tree = try Formatted.html.parse(arena_state.allocator(), "<ol start=\"998\"><li>n</li><li>n</li><li>n</li></ol><ol start=\"4294967294\"><li>n</li><li>n</li></ol>");
    var wake: zui.input.Wake = .init(ignore);
    var harness: zui.testing.Harness = .init(gpa, testing.io, .{});
    defer harness.deinit();
    const w = try harness.openWindow(Body, .{ .cache = null, .formatted = tree }, .{ .wake = &wake, .size = .{ .w = 800, .h = 600 } });
    try w.window.setSheet(@import("../sheet.zig").source, null);
    try w.settle();
    const records = try w.records(gpa);
    defer gpa.free(records);
    var rects: std.ArrayList(zui.geometry.Rect) = .empty;
    defer rects.deinit(gpa);
    for (records) |record| if (record.kind == .glyph) try rects.append(gpa, record.rect);
    // The digits, the dot and the letter of each item.
    const lens = [_]usize{ 5, 5, 6, 12, 12 };
    var first: usize = 0;
    var edges: [lens.len]f32 = undefined;
    for (lens, &edges) |len, *edge| {
        try testing.expect(first + len <= rects.items.len);
        const item = rects.items[first..][0..len];
        first += len;
        for (item[1..], item[0 .. len - 1]) |glyph, before| {
            try testing.expect(glyph.x > before.x);
            try testing.expectEqual(before.y + before.h, glyph.y + glyph.h);
        }
        edge.* = item[len - 1].x;
    }
    try testing.expectEqual(rects.items.len, first);
    try testing.expectEqual(edges[0], edges[1]);
    try testing.expectEqual(edges[0], edges[2]);
    try testing.expectEqual(edges[3], edges[4]);
}

test "a click on a picture in a link opens the link" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const tree = try Formatted.html.parse(arena_state.allocator(), "<a href=\"https://example.org/\"><img data-mx-emoticon src=\"mxc://x/cat\" title=\":cat:\"></a>");
    var harness: zui.testing.Harness = .init(gpa, testing.io, .{});
    defer harness.deinit();
    const w = try harness.openWindow(Body, .{ .cache = null, .formatted = tree }, .{});
    try w.expectText(":cat:");
    try w.click(.{ .id = .index(1) });
    const asked = w.window.core.exchange.asked.items;
    try testing.expectEqual(1, asked.len);
    try testing.expectEqualStrings("https://example.org/", asked[0].request.link);
}

test "a few emoticons and emoji show large, and with words they do not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const cat = "<img data-mx-emoticon src=\"mxc://x/cat\">";
    const cases = [_]struct { []const u8, bool }{
        .{ cat, true },
        .{ "<p>" ++ cat ++ " 🎉 " ++ cat ++ "</p>", true },
        .{ cat ++ " hi", false },
        .{ cat ++ "<img src=\"mxc://x/hill\">", false },
        .{ "<ul><li>" ++ cat ++ "</li></ul>", false },
        .{ comptime thirteen: {
            var many: []const u8 = "";
            for (0..13) |_| many = many ++ cat;
            break :thirteen many;
        }, false },
        .{ " ", false },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectEqual(case[1], isOnlyEmoji(try Formatted.html.parse(arena_state.allocator(), case[0])));
    }
}
