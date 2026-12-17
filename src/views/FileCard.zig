//! A file a message carries, `m.file`: its name, its size, and a button
//! that saves it where the user chooses through the desktop's file chooser,
//! with how far the saving went, and a way to try again when it failed.
//!
//! The path the user chose stays in the view, in a buffer of its own, so
//! that the body asks the media cache how the saving goes. The cache
//! writes the file and wakes this body each tenth of the way.

const FileCard = @This();

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const media = @import("../media.zig");
const Cache = media.Cache;
const look = @import("look.zig");

/// Where the user chose to save the file, in `path_buffer`, once chosen.
path_len: ?usize = null,
path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,

pub const Props = struct {
    attachment: media.Attachment,
    media: ?*Cache,
};

pub fn render(card: *FileCard, ui: *Ui, props: Props) !void {
    const attachment = props.attachment;
    const box = ui.open(.{ .id = .named("file"), .direction = .row, .align_cross = .center, .gap = 10, .padding = .symmetric(12, 8), .classes = comptime &.{.named("file-card")} });
    defer ui.close(box);
    ui.icon(icons.file, .{ .size = 22 });
    {
        const words = ui.open(.{ .gap = 1, .width = .{ .fit = .{ .max = 280 } } });
        defer ui.close(words);
        look.text(ui, attachment.name, look.classes.strong, .{ .wrap = .none, .overflow = .ellipsis_middle });
        try card.describeState(ui, props);
    }

    // A file the account is sending is on this machine already.
    if (attachment.source == .local) return;
    const save = look.tool(ui, .named("save"), icons.download, "Save", .icon, look.classes.tool_icon);
    if (ui.wasClicked(save)) ui.chooseFile(.named("chooser"), .{
        .kind = .save,
        .title = "Save the file",
        .suggested_name = attachment.name,
    });
    if (ui.fileChosen(.named("chooser"))) |answer| switch (answer) {
        .chosen => |paths| {
            const path = paths.first();
            if (path.len <= card.path_buffer.len) {
                @memcpy(card.path_buffer[0..path.len], path);
                card.path_len = path.len;
                if (props.media) |cache| _ = try cache.get(card.request(props), ui.invalidator());
            }
        },
        .cancelled, .failed => {},
    };
}

fn request(card: *const FileCard, props: Props) Cache.Request {
    return .{ .source = props.attachment.source, .want = .{ .save = card.path_buffer[0..card.path_len.?] }, .size = props.attachment.size };
}

/// The line under the name: the size, or how the saving goes.
fn describeState(card: *const FileCard, ui: *Ui, props: Props) !void {
    const size = props.attachment.size;
    const small = look.classes.caption;
    const cache = props.media orelse return sizeLine(ui, size);
    if (card.path_len == null) return sizeLine(ui, size);
    const lookup = try cache.get(card.request(props), ui.invalidator());
    switch (lookup.state) {
        .wanted, .fetching => if (lookup.size) |total| {
            look.print(ui, "Saving… {d}%", .{lookup.received * 100 / @max(total, 1)}, small, .{});
        } else look.text(ui, "Saving…", small, .{}),
        .ready => look.print(ui, "Saved to {s}", .{std.Io.Dir.path.basename(lookup.path)}, small, .{ .wrap = .none, .overflow = .ellipsis_middle }),
        .failed => {
            const row = ui.open(.{ .direction = .row, .gap = 6, .align_cross = .center });
            defer ui.close(row);
            look.text(ui, "Not saved", comptime &.{ .named("type-caption"), .named("type-danger") }, .{});
            const again = look.tool(ui, .named("again"), null, "Try again", .icon_and_name, look.classes.tool);
            if (ui.wasClicked(again)) try cache.retry(card.request(props), ui.invalidator());
        },
        // Only a picture's bytes go to zui.
        .handed => unreachable,
    }
}

fn sizeLine(ui: *Ui, size: ?u64) void {
    if (size) |bytes| {
        look.print(ui, "{B:.1}", .{bytes}, look.classes.caption, .{});
    } else look.text(ui, "A file", look.classes.caption, .{});
}
