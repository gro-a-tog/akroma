//! The members of the room shown: the admins, then the moderators, then
//! everyone else, each with their avatar, name, user id and role, in a
//! virtual list of rows of one height. In an encrypted room each shows
//! whether the account verified them, and a tool asks one to verify.

const Members = @This();

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const Room = Model.Room;
const Cache = @import("../media.zig").Cache;
const keys = @import("keys.zig");
const look = @import("look.zig");

/// The members in the order they show, by their places in the room's
/// list, which the body sorts when the room changes.
order: [max_sorted]u16 = undefined,

pub const Props = struct {
    model: *Model,
    room: *Room,
    revision: u64,
    /// The revision of the model's trust, whose marks the rows show.
    trust_revision: u64,
    /// Where the avatars come from.
    media: ?*Cache = null,
};

/// How many members the panel sorts. Past them, members show in the
/// order the room keeps them.
const max_sorted = 1024;
const row_height = 48;

pub fn render(members: *Members, ui: *Ui, props: Props) !void {
    const r = props.room;
    const trust = &props.model.trust;
    const me = props.model.userId();
    const is_encrypted = r.encryption != null;
    const all = r.members.items;
    const column = ui.open(.{ .width = .fill, .height = .fill, .gap = 8, .padding = .{ .left = 10, .right = 10, .top = 12, .bottom = 6 } });
    defer ui.close(column);
    {
        const head = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 8, .padding = .symmetric(4, 0) });
        defer ui.close(head);
        const words = ui.open(.{ .width = .fill });
        look.text(ui, "Members", look.classes.title, .{});
        look.print(ui, "{d} joined, {d} invited", .{ r.joined_member_count, r.invited_member_count }, look.classes.caption, .{});
        ui.close(words);
        const close = look.tool(ui, .named("close"), icons.x, "Hide the members (Ctrl+I)", .icon, look.classes.tool_icon);
        if (ui.wasClicked(close)) ui.dispatchAction(keys.actions.toggle_members);
    }

    const sorted = @min(all.len, max_sorted);
    var count: usize = 0;
    // Three passes over the members, one for each rank, keep each rank in
    // the room's order with no sort and no allocation.
    for ([_]i32{ 100, 50, 0 }, 0..) |least, rank| {
        for (all[0..sorted], 0..) |member, i| {
            const level = member.power_level;
            const is_rank = switch (rank) {
                0 => level >= least,
                1 => level >= least and level < 100,
                else => level < 50,
            };
            if (!is_rank) continue;
            members.order[count] = @intCast(i);
            count += 1;
        }
    }

    const rows = ui.scrollList(.named("rows"), .{ .count = all.len, .row_height = row_height, .box = .{ .width = .fill, .height = .fill, .key_context = .named("rooms") } });
    for (rows.first..rows.end) |row| {
        const member = all[if (row < sorted) members.order[row] else row];
        const line = ui.open(.{ .id = .index(row), .direction = .row, .width = .fill, .height = .{ .fixed = row_height }, .align_cross = .center, .gap = 10, .focusable = true, .classes = comptime &.{ .named("row"), .named("member") } });
        defer ui.close(line);
        try look.avatar(ui, props.media, .named("avatar"), member.display_name, member.user_id, member.avatar, 32);
        const names = ui.open(.{ .width = .fill, .gap = 0 });
        look.text(ui, member.display_name, &.{}, .{ .overflow = .ellipsis, .max_lines = 1, .width = .fill });
        look.text(ui, member.user_id, look.classes.caption, .{ .overflow = .ellipsis, .max_lines = 1, .width = .fill });
        ui.close(names);
        if (member.membership == .invite) {
            look.text(ui, "Invited", comptime &.{ .named("chip"), .named("role") }, .{});
        } else if (member.role()) |role| {
            look.text(ui, role, comptime &.{ .named("chip"), .named("role") }, .{});
        }
        if (is_encrypted) {
            const user_trust = trust.userTrust(member.user_id);
            switch (user_trust) {
                .verified => mark(ui, icons.shield_check, "Verified", comptime &.{ .named("trust-mark"), .named("verified") }),
                .changed => mark(ui, icons.shield_alert, "Their keys changed", comptime &.{ .named("trust-mark"), .named("warning") }),
                .unknown, .unverified => {},
            }
            const can_verify = user_trust != .verified and member.membership == .join and !std.mem.eql(u8, member.user_id, me);
            if (can_verify) {
                var buffer: [160]u8 = undefined;
                const name = std.mem.print(&buffer, "Verify {s}", .{member.display_name}) catch "Verify";
                const verify = look.tool(ui, .named("verify"), icons.shield_check, name, .icon, comptime &.{ .named("tool"), .named("icon"), .named("verify") });
                if (ui.wasClicked(verify)) try trust.verifyUser(member.user_id, r.id);
            }
        }
        ui.describe(line, .{ .role = .list_item, .name = member.display_name });
    }
    ui.close(rows.node);
}

/// A mark of how far the account trusts a member, which names itself in a
/// tooltip. Its shape of help makes it take the pointer, which a tooltip's
/// element must (`Ui.tooltip`).
fn mark(ui: *Ui, icon: zui.icon.Icon, name: []const u8, classes: []const zui.Tape.Class) void {
    const node = ui.open(.{ .cursor = .help, .classes = classes });
    defer ui.close(node);
    ui.icon(icon, .{ .size = 16 });
    ui.describe(node, .{ .role = .image, .name = name });
    ui.tooltip(node, name, .{});
}
