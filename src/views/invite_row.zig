//! A room the account is invited to: who invited it, and buttons to join
//! or decline.

const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const Room = Model.Room;
const look = @import("look.zig");

pub const Props = struct { model: *Model, room: *Room, revision: u64 };

pub fn render(_: *@This(), ui: *Ui, props: Props) !void {
    const r = props.room;
    const row = ui.open(.{ .id = .named("invite"), .direction = .row, .width = .fill, .align_cross = .center, .gap = 10, .padding = .symmetric(8, 6), .classes = comptime &.{.named("invite-row")} });
    defer ui.close(row);
    try look.avatar(ui, props.model.media, .named("avatar"), r.name, r.id, r.avatar, 36);
    {
        const lines = ui.open(.{ .width = .fill, .gap = 2 });
        defer ui.close(lines);
        look.text(ui, r.name, look.classes.strong, .{ .width = .fill, .overflow = .ellipsis, .max_lines = 1 });
        const inviter = if (r.inviter) |who| who.display_name else "someone";
        // Two lines, since the buttons leave the name little room and the
        // inviter is what decides the answer.
        look.print(ui, "Invited by {s}", .{inviter}, comptime &.{ .named("type-small"), .named("type-secondary") }, .{ .width = .fill, .overflow = .ellipsis, .max_lines = 2 });
    }
    const decline = look.tool(ui, .named("decline"), icons.x, "Decline", .icon, look.classes.tool_icon);
    // An invite declined is forgotten as well, since nothing of it stays
    // to come back to.
    if (ui.wasClicked(decline)) try props.model.leave(r, .{ .is_forgotten = true });
    const accept = look.tool(ui, .named("accept"), icons.check, "Join", .icon_and_name, comptime &.{ .named("droplet"), .named("small") });
    if (ui.wasClicked(accept)) try props.model.join(r);
}
