//! Shows a message's formatting (`Formatted`) in the classes `app.css`
//! styles under "Formatted messages". A block that holds runs and blocks
//! shows each stretch of runs as a paragraph, as CSS makes an anonymous
//! block box (css-display-3 §2.5).

const std = @import("std");
const zui = @import("zui");
const Ui = zui.Ui;
const Class = zui.Tape.Class;
const Formatted = @import("../Formatted.zig");
const Message = @import("Message.zig");

/// Writes `formatted` as the body of a message, slanted for an emote.
pub fn write(ui: *Ui, formatted: Formatted, is_emote: bool) void {
    const classes: []const Class = if (is_emote)
        comptime &.{ .named("body"), .named("formatted"), .named("emote") }
    else
        comptime &.{ .named("body"), .named("formatted") };
    const node = ui.open(.{ .id = .named("formatted"), .width = .fill, .gap = block_gap, .classes = classes });
    defer ui.close(node);
    var writer: Writer = .{ .ui = ui, .formatted = formatted };
    writer.blocks(formatted.children(null));
}

/// The room between two blocks.
const block_gap = 6;

const heading_classes = [6][]const Class{
    &.{.named("heading-1")}, &.{.named("heading-2")}, &.{.named("heading-3")},
    &.{.named("heading-4")}, &.{.named("heading-5")}, &.{.named("heading-6")},
};

/// The bullet of an item of a list inside as many lists, less one.
const bullets = [_][]const u8{ "•", "◦", "▪" };

const Writer = struct {
    ui: *Ui,
    formatted: Formatted,
    /// How many web addresses in texts became links, whose ids count on
    /// from the nodes'.
    found_links: u32 = 0,
    /// How many lists hold what is being written.
    list_depth: u8 = 0,
    /// How many links hold it, inside which an address is no link.
    link_depth: u8 = 0,

    fn blocks(w: *Writer, children: Formatted.Children) void {
        const nodes = w.formatted.nodes;
        var it = children;
        while (it.next()) |at| {
            if (nodes[at].kind.isBlock()) {
                w.block(at);
                continue;
            }
            // The runs up to the next block make a paragraph.
            var end = nodes[at].end;
            while (end < it.end and !nodes[end].kind.isBlock()) end = nodes[end].end;
            it.index = end;
            if (w.isBlank(at, end)) continue;
            const anonymous = w.ui.openParagraph(.{ .id = .index(at), .width = .fill }, .{});
            defer w.ui.closeParagraph(anonymous);
            w.runs(at, end);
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

    fn block(w: *Writer, at: u32) void {
        const ui = w.ui;
        const node = w.formatted.nodes[at];
        const children = w.formatted.children(at);
        switch (node.kind) {
            .paragraph => w.paragraph(at, &.{}),
            .heading => w.paragraph(at, heading_classes[std.math.clamp(node.number, 1, 6) - 1]),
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
                    .padding = .{ .left = 12, .top = 2, .bottom = 2 },
                    .classes = comptime &.{.named("formatted-quote")},
                });
                defer ui.close(box);
                w.blocks(children);
            },
            .list, .ordered_list => w.list(at),
            .table => {
                const box = ui.open(.{ .id = .index(at), .width = .fill, .gap = 4, .classes = comptime &.{.named("formatted-table")} });
                defer ui.close(box);
                w.blocks(children);
            },
            .row => {
                const box = ui.open(.{ .id = .index(at), .direction = .row, .width = .fill, .gap = 16 });
                defer ui.close(box);
                var it = children;
                while (it.next()) |cell| {
                    const is_header = w.formatted.nodes[cell].kind == .header_cell;
                    const cell_box = ui.open(.{
                        .id = .index(cell),
                        .width = .{ .grow = 1 },
                        .gap = block_gap,
                        .classes = if (is_header) comptime &.{.named("bold")} else &.{},
                    });
                    defer ui.close(cell_box);
                    w.blocks(.{ .nodes = w.formatted.nodes, .index = cell, .end = w.formatted.nodes[cell].end });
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
                w.blocks(children);
            },
            .text, .line_break, .bold, .italic, .underline, .strike, .code, .link, .superscript, .subscript, .spoiler, .span => unreachable,
        }
    }

    fn paragraph(w: *Writer, at: u32, classes: []const Class) void {
        const node = w.formatted.nodes[at];
        const paragraph_node = w.ui.openParagraph(.{ .id = .index(at), .width = .fill, .classes = classes }, .{});
        defer w.ui.closeParagraph(paragraph_node);
        w.runs(at + 1, node.end);
    }

    fn list(w: *Writer, at: u32) void {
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
        while (it.next()) |child| {
            const row = ui.open(.{ .id = .index(child), .direction = .row, .width = .fill, .gap = 6 });
            defer ui.close(row);
            const marker = ui.openParagraph(.{
                .width = .{ .fixed = if (is_ordered) 22 else 12 },
                .classes = comptime &.{.named("list-marker")},
            }, .{ .text_align = .end });
            if (is_ordered) {
                ui.print("{d}.", .{number}, .{});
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
            w.blocks(holds);
        }
    }

    fn runs(w: *Writer, first: u32, end: u32) void {
        var at = first;
        while (at < end) : (at = w.formatted.nodes[at].end) w.run(at);
    }

    fn run(w: *Writer, at: u32) void {
        const ui = w.ui;
        const node = w.formatted.nodes[at];
        switch (node.kind) {
            .text => w.text(node.text),
            .line_break => ui.write("\n", .{}),
            .bold => w.span(at, comptime &.{.named("bold")}),
            .italic => w.span(at, comptime &.{.named("italic")}),
            .underline => w.span(at, comptime &.{.named("underline")}),
            .strike => w.span(at, comptime &.{.named("strike")}),
            .superscript => w.span(at, comptime &.{.named("superscript")}),
            .subscript => w.span(at, comptime &.{.named("subscript")}),
            .span => w.colored(at),
            .spoiler => {
                // It shows while the pointer is on it, as the sheet's
                // `:hover` gives it.
                const box = ui.open(.{ .id = .index(at), .cursor = .pointer, .classes = comptime &.{.named("spoiler")} });
                defer ui.close(box);
                w.colored(at);
            },
            .code => {
                const box = ui.open(.{ .id = .index(at), .classes = comptime &.{ .named("code"), .named("type-code") } });
                defer ui.close(box);
                w.link_depth += 1;
                defer w.link_depth -= 1;
                w.runs(at + 1, node.end);
            },
            .link => {
                const link = ui.open(.{ .id = .index(at), .clickable = true, .cursor = .pointer, .classes = comptime &.{.named("link")} });
                ui.decorateText(.underline);
                w.link_depth += 1;
                w.runs(at + 1, node.end);
                w.link_depth -= 1;
                ui.describe(link, .{ .role = .link, .name = node.text });
                ui.close(link);
                if (ui.wasClicked(link)) ui.openLink(node.text);
            },
            // A block inside a run, as a paragraph in a `b`, shows its runs.
            .code_block, .paragraph, .heading, .quote, .list, .ordered_list, .list_item, .division, .table, .row, .cell, .header_cell => w.runs(at + 1, node.end),
            .rule => {},
        }
    }

    /// Writes what the node at `at` holds in the colors its sender gave it,
    /// which the sheet reads from custom properties.
    fn colored(w: *Writer, at: u32) void {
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
        w.runs(at + 1, node.end);
    }

    fn span(w: *Writer, at: u32, classes: []const Class) void {
        const box = w.ui.open(.{ .id = .index(at), .classes = classes });
        defer w.ui.close(box);
        w.runs(at + 1, w.formatted.nodes[at].end);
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
            const link = ui.open(.{ .id = .index(id), .clickable = true, .cursor = .pointer, .classes = comptime &.{.named("link")} });
            ui.decorateText(.underline);
            ui.write(uri, .{ .wrap = .words });
            ui.describe(link, .{ .role = .link, .name = uri });
            ui.close(link);
            if (ui.wasClicked(link)) ui.openLink(uri);
            rest = rest[found.end..];
        }
    }
};
