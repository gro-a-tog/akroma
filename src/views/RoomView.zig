//! The room shown: a header with its avatar, name, topic, member count and
//! encryption mark, the timeline, who is typing, and the composer. While it
//! shows and has unread messages, a timer marks it read.

const RoomView = @This();

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const Room = Model.Room;
const State = @import("State.zig");
const keys = @import("keys.zig");
const look = @import("look.zig");
const Timeline = @import("Timeline.zig");
const Composer = @import("Composer.zig");
const RoomList = @import("RoomList.zig");
const popover_form = @import("popover_form.zig");

is_menu_open: bool = false,
/// Whether the form that invites someone is open, and whether it asked
/// the source, so that it closes once the invite went out.
is_invite_open: bool = false,
is_invite_sent: bool = false,

/// The props carry what the view and those under it read of the state.
pub const Props = struct {
    model: *Model,
    state: *State,
    room: *Room,
    revision: u64,
    packs_revision: u64,
    is_members_shown: bool,
    reply_to: ?[]const u8,
    editing: ?[]const u8,
    /// The video that the theater shows over the window, by event id.
    watching: ?[]const u8,
    now_ms: i64,
    /// The model's form that invites someone, which the view reads.
    inviting: Model.Form,
    /// The ways this device has to get a key it lacks.
    key_offers: Timeline.KeyOffers,
};

/// How long a room shows before it counts as read, in milliseconds.
const read_after_ms = 700;

pub fn render(view: *RoomView, ui: *Ui, props: Props) !void {
    const r = props.room;
    const model = props.model;
    const state = props.state;
    // The header lies on the window's glass, and the room's history and
    // composer on a sheet of paper below it.
    const column = ui.open(.{ .width = .fill, .height = .fill });
    defer ui.close(column);

    try view.header(ui, props);
    const sheet = ui.open(.{ .id = .named("sheet"), .width = .fill, .height = .fill, .classes = comptime &.{ .named("paper"), .named("room-sheet") } });
    defer ui.close(sheet);
    _ = ui.mount(Timeline, .{
        .model = model,
        .state = state,
        .room = r,
        .revision = r.revision,
        .reply_to = props.reply_to,
        .editing = props.editing,
        .watching = props.watching,
        .user_id = model.userId(),
        .now_ms = props.now_ms,
        .key_offers = props.key_offers,
    }, .{ .id = .named("timeline"), .width = .fill, .height = .fill });

    {
        const typing = ui.open(.{ .id = .named("typing"), .width = .fill, .height = .{ .fixed = 20 }, .padding = .symmetric(20, 0), .classes = comptime &.{ .named("type-caption"), .named("type-accent") } });
        defer ui.close(typing);
        var buffer: [160]u8 = undefined;
        if (r.typingText(&buffer)) |text| ui.write(text, .{ .overflow = .ellipsis, .max_lines = 1, .width = .fill });
        ui.describe(typing, .{ .role = .status });
    }

    if (r.allowed.send) {
        _ = ui.mount(Composer, .{
            .model = model,
            .state = state,
            .room = r,
            .name = r.name,
            .packs_revision = props.packs_revision,
            .reply_to = props.reply_to,
            .editing = props.editing,
            .target_revision = Composer.targetRevision(r, props.editing orelse props.reply_to),
        }, .{ .id = .named("composer"), .width = .fill });
    } else {
        // The room's power levels keep the account from sending, so the
        // composer gives way to a line that says so.
        const note = ui.open(.{ .id = .named("read-only"), .width = .fill, .padding = .symmetric(20, 14), .classes = comptime &.{ .named("composer"), .named("type-small"), .named("type-secondary") } });
        defer ui.close(note);
        ui.write("Only some members may send messages here.", .{ .width = .fill });
        ui.describe(note, .{ .role = .status });
    }

    const is_read = r.notification_count == 0 and r.highlight_count == 0;
    if (!is_read) ui.runAfter(.named("read"), .fromMilliseconds(read_after_ms));
    if (ui.isDue(.named("read"))) try model.markRead(r);
}

fn header(view: *RoomView, ui: *Ui, props: Props) !void {
    const r = props.room;
    const state = props.state;
    const bar = ui.open(.{
        .id = .named("header"),
        .direction = .row,
        .width = .fill,
        .align_cross = .center,
        .gap = 10,
        // The sheet's margin of 11 and the timeline's padding of 12, so that
        // the room's avatar stands over the senders' avatars.
        .padding = .symmetric(23, 10),
        .classes = comptime &.{.named("room-header")},
    });
    defer ui.close(bar);

    const back = look.tool(ui, .named("back"), icons.chevron_left, "Back to the rooms (Alt+←)", .icon, comptime &.{ .named("tool"), .named("icon"), .named("back") });
    if (ui.wasClicked(back)) ui.dispatchAction(keys.actions.back);

    try look.avatar(ui, props.model.media, .named("avatar"), r.name, r.id, r.avatar, 38);
    {
        const names = ui.open(.{ .width = .fill, .min_width = .zero, .gap = 1 });
        defer ui.close(names);
        const title = ui.open(.{ .direction = .row, .align_cross = .center, .gap = 8, .width = .fill });
        look.text(ui, r.name, look.classes.title, .{ .overflow = .ellipsis, .max_lines = 1 });
        if (r.encryption != null) {
            const mark = ui.open(.{ .id = .named("encrypted"), .cursor = .help, .direction = .row, .align_cross = .center, .gap = 3, .classes = comptime &.{ .named("chip"), .named("encrypted") } });
            ui.icon(icons.lock, .{ .size = 12 });
            look.text(ui, "Encrypted", comptime &.{.named("mark-name")}, .{});
            ui.describe(mark, .{ .role = .status, .name = "Encrypted room" });
            ui.tooltip(mark, "Messages here are end-to-end encrypted", .{});
            ui.close(mark);
        }
        ui.close(title);
        if (r.topic) |topic| look.text(ui, topic, comptime &.{ .named("type-small"), .named("type-secondary") }, .{ .width = .fill, .overflow = .ellipsis, .max_lines = 1 });
    }

    var buffer: [32]u8 = undefined;
    const count = std.mem.print(&buffer, "{d} {s}", .{ r.joined_member_count, if (r.joined_member_count == 1) "member" else "members" }) catch "Members";
    const members = look.tool(ui, .named("members"), icons.users, count, .icon_and_name, if (props.is_members_shown) comptime &.{ .named("tool"), .named("on"), .named("members-tool") } else comptime &.{ .named("tool"), .named("members-tool") });
    ui.tooltip(members, "Show or hide the members (Ctrl+I)", .{});
    if (ui.wasClicked(members)) ui.dispatchAction(keys.actions.toggle_members);

    const more = look.tool(ui, .named("room-menu"), icons.menu, "Room menu", .icon, look.classes.tool_icon);
    if (ui.wasClicked(more)) view.is_menu_open = !view.is_menu_open;
    try view.inviteForm(ui, props, more);
    if (!view.is_menu_open) return;
    const menu = ui.open(.{
        .id = .named("menu"),
        .position = .{ .anchored = .{ .to = more, .side = .bottom, .alignment = .end, .gap = look.nub_gap } },
        .dismiss = .outside_press,
        .key_context = .named("menu"),
        .autofocus = true,
        .width = .{ .fixed = 236 },
        .padding = .all(5),
        .classes = look.classes.popover_end,
    });
    defer ui.close(menu);
    ui.describe(menu, .{ .role = .menu, .name = "Room" });
    var is_done = ui.wasDismissed(menu) or ui.takeAction(menu) == zui.input.actions.dismiss;
    if (RoomList.menuItem(ui, .named("toggle-members"), icons.users, if (props.is_members_shown) "Hide the members" else "Show the members", false)) {
        ui.dispatchAction(keys.actions.toggle_members);
        is_done = true;
    }
    // The room's power levels may keep the account from inviting.
    if (r.allowed.invite and RoomList.menuItem(ui, .named("invite"), icons.user_plus, "Invite someone…", false)) {
        view.is_invite_open = true;
        view.is_invite_sent = false;
        props.model.clearFailure(&props.model.inviting);
        is_done = true;
    }
    if (RoomList.menuItem(ui, .named("packs"), icons.sticker, "Stickers and emoticons…", false)) {
        state.showPacks(r);
        is_done = true;
    }
    ui.close(ui.open(.{ .width = .fill, .classes = comptime &.{.named("menu-separator")} }));
    if (RoomList.menuItem(ui, .named("leave"), icons.log_out, "Leave the room…", true)) {
        ui.dispatchAction(keys.actions.leave_room);
        is_done = true;
    }
    if (is_done) view.is_menu_open = false;
}

/// The form that invites someone to the room, which hangs from the room's
/// menu tool.
fn inviteForm(view: *RoomView, ui: *Ui, props: Props, tool: zui.Tape.Node) !void {
    const model = props.model;
    const state = props.state;
    // The form closes before it is drawn once the source invited them,
    // since the view need not run again after this render.
    if (view.is_invite_sent and !props.inviting.is_pending and props.inviting.failure == null) {
        view.is_invite_open = false;
        view.is_invite_sent = false;
        state.invitee.clear();
    }
    if (!props.room.allowed.invite) view.is_invite_open = false;
    if (!view.is_invite_open) return;
    const form = popover_form.render(ui, &state.invitee, state.gpa, .{
        .id = .named("invite-form"),
        .anchor = tool,
        .alignment = .end,
        .title = "Invite someone",
        .placeholder = "@name:example.org",
        .action = "Invite",
        .pending_action = "Inviting…",
        .form = props.inviting,
    });
    if (form.is_edited) {
        model.clearFailure(&model.inviting);
        view.is_invite_sent = false;
    }
    if (form.is_sent) {
        try model.invite(props.room, state.invitee.bytes.items);
        // An address that is no user id fails at once, and asks nothing.
        view.is_invite_sent = model.inviting.is_pending;
    }
    if (form.is_closed) {
        view.is_invite_open = false;
        model.clearFailure(&model.inviting);
    }
}
