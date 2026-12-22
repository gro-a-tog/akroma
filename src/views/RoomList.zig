//! The room list: the account at its head, a field that filters the rooms
//! by name, the invites apart, and the joined rooms, the newest activity
//! first, each with its avatar, its name, its last message and when it
//! came, and its unread and highlight counts.
//!
//! The joined rooms are a virtual list of rows of one height, zui's
//! `scrollList`, so a frame declares only the rows that show, however many
//! rooms there are. Each row is a view whose props carry its room's
//! revision, so a message in one room runs that room's row alone. Only a
//! filter that is typed walks every room, in `State.filterRooms`.

const RoomList = @This();

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Class = zui.Tape.Class;
const Model = @import("../Model.zig");
const Room = Model.Room;
const State = @import("State.zig");
const keys = @import("keys.zig");
const look = @import("look.zig");
const room_row = @import("room_row.zig");
const invite_row = @import("invite_row.zig");
const popover_form = @import("popover_form.zig");

/// Whether the account's menu is open.
is_account_open: bool = false,
/// Whether the form that makes a room is open, and whether it asked the
/// source, so that it closes once the source made the room.
is_new_room_open: bool = false,
is_new_room_sent: bool = false,

/// The props carry what the list reads of the state, so that it runs
/// again when that changes and not for the rest.
pub const Props = struct {
    model: *Model,
    state: *State,
    revision: u64,
    shown: ?Room.Key,
    is_keys_shown: bool,
    wants_focus: bool,
    now_ms: i64,
};

/// The height of a room's row, in logical pixels.
pub const row_height = 62;

pub fn render(list: *RoomList, ui: *Ui, props: Props) !void {
    const model = props.model;
    const state = props.state;
    const column = ui.open(.{ .width = .fill, .height = .fill, .gap = 10, .padding = .{ .left = 10, .right = 10, .top = 12, .bottom = 6 } });
    defer ui.close(column);

    try list.head(ui, model, state);
    try filterField(ui, model, state);

    const is_filtering = state.isFiltering();
    if (is_filtering) try state.filterRooms(model);
    const rooms = if (is_filtering) state.matches.items else model.joined.items;

    if (!is_filtering and model.invites.items.len != 0) {
        const invites = ui.open(.{ .id = .named("invites"), .width = .fill, .gap = 4 });
        defer ui.close(invites);
        look.text(ui, "Invites", look.classes.section, .{});
        for (model.invites.items) |r| {
            _ = ui.mount(invite_row, .{ .model = model, .room = r, .revision = r.revision }, .{ .id = .index(@backingInt(r.key)), .width = .fill });
        }
    }

    look.text(ui, if (is_filtering) "Matching rooms" else "Rooms", look.classes.section, .{});
    if (rooms.len == 0) {
        look.text(ui, if (is_filtering) "No room's name holds that." else "You are in no room yet.", look.classes.tertiary, .{ .width = .fill, .wrap = .words });
    }
    const rows = ui.scrollList(.named("rooms"), .{
        .count = rooms.len,
        .row_height = row_height,
        .box = .{ .width = .fill, .height = .fill, .key_context = .named("rooms"), .classes = comptime &.{.named("room-rows")} },
    });
    for (rooms[rows.first..rows.end], rows.first..) |r, place| {
        _ = ui.mount(room_row, .{
            .room = r,
            .revision = r.revision,
            .is_selected = state.shown == r.key,
            .now_ms = props.now_ms,
            .zone = state.zone,
            .place = @intCast(place),
            .user_id = model.userId(),
            .media = model.media,
        }, .{ .id = .index(@backingInt(r.key)), .width = .fill, .height = .{ .fixed = row_height }, .padding = .symmetric(0, 1) });
    }
    ui.close(rows.node);
}

/// The account, the keys and the account's menu.
fn head(list: *RoomList, ui: *Ui, model: *Model, state: *State) !void {
    const session = model.session.?;
    const row = ui.open(.{ .id = .named("head"), .direction = .row, .width = .fill, .align_cross = .center, .gap = 8, .padding = .symmetric(4, 0) });
    defer ui.close(row);
    try look.avatar(ui, model.media, .named("me"), session.display_name, session.user_id, session.avatar, 30);
    {
        const names = ui.open(.{ .width = .fill, .gap = 0 });
        defer ui.close(names);
        look.text(ui, session.display_name, look.classes.strong, .{ .overflow = .ellipsis, .max_lines = 1, .width = .fill });
        look.text(ui, session.user_id, look.classes.caption, .{ .overflow = .ellipsis, .max_lines = 1, .width = .fill });
    }

    try list.newRoom(ui, model, state);

    const keys_tool = look.tool(ui, .named("keys-tool"), icons.keyboard, "Keys (Ctrl+/)", .icon, if (state.is_keys_shown) look.classes.tool_icon_on else look.classes.tool_icon);
    if (ui.wasClicked(keys_tool)) {
        state.is_keys_shown = !state.is_keys_shown;
        state.touch();
    }
    if (state.is_keys_shown) {
        const sheet = ui.open(.{
            .id = .named("keys"),
            .position = .{ .anchored = .{ .to = keys_tool, .side = .bottom, .alignment = .start, .gap = 6 } },
            .dismiss = .outside_press,
            .key_context = .named("menu"),
            .autofocus = true,
            .width = .{ .fixed = 330 },
            .padding = .all(14),
            .gap = 6,
            .classes = comptime &.{.named("frost")},
        });
        defer ui.close(sheet);
        ui.describe(sheet, .{ .role = .dialog, .name = "Keys" });
        look.text(ui, "Keys", look.classes.title, .{});
        for (keys.help, 0..) |binding, i| {
            const line = ui.open(.{ .id = .index(i), .direction = .row, .width = .fill, .gap = 12 });
            defer ui.close(line);
            look.text(ui, binding[1], &.{}, .{ .width = .fill });
            look.text(ui, binding[0], look.classes.secondary, .{});
        }
        const close = look.tool(ui, .named("close-keys"), icons.x, "Close", .icon_and_name, comptime &.{ .named("tool"), .named("edged") });
        if (ui.wasClicked(close) or ui.wasDismissed(sheet) or ui.takeAction(sheet) == zui.input.actions.dismiss) {
            state.is_keys_shown = false;
            state.touch();
        }
    }

    const account = look.tool(ui, .named("account"), icons.settings, "Account", .icon, look.classes.tool_icon);
    if (ui.wasClicked(account)) list.is_account_open = !list.is_account_open;
    if (list.is_account_open) {
        const menu = ui.open(.{
            .id = .named("account-menu"),
            .position = .{ .anchored = .{ .to = account, .side = .bottom, .alignment = .end, .gap = 6 } },
            .dismiss = .outside_press,
            .key_context = .named("menu"),
            .autofocus = true,
            .width = .{ .fixed = 200 },
            .padding = .all(5),
            .classes = comptime &.{.named("frost")},
        });
        defer ui.close(menu);
        ui.describe(menu, .{ .role = .menu, .name = "Account" });
        if (ui.wasDismissed(menu) or ui.takeAction(menu) == zui.input.actions.dismiss) list.is_account_open = false;
        if (menuItem(ui, .named("security"), icons.shield_check, "Security…", false)) {
            list.is_account_open = false;
            state.showSecurity(true);
        }
        if (menuItem(ui, .named("sign-out"), icons.log_out, "Sign out", true)) {
            list.is_account_open = false;
            try model.trust.signOut();
        }
    }
}

/// The tool that makes a room, and its form. The shell shows the room
/// once the source made it.
fn newRoom(list: *RoomList, ui: *Ui, model: *Model, state: *State) !void {
    const tool = look.tool(ui, .named("new-room"), icons.plus, "New room", .icon, if (list.is_new_room_open) look.classes.tool_icon_on else look.classes.tool_icon);
    if (ui.wasClicked(tool)) {
        list.is_new_room_open = !list.is_new_room_open;
        list.is_new_room_sent = false;
        model.clearFailure(&model.creating);
    }
    // The form closes before it is drawn once the source made the room,
    // since the list need not run again after this render.
    if (list.is_new_room_sent and !model.creating.is_pending and model.creating.failure == null) {
        list.is_new_room_open = false;
        list.is_new_room_sent = false;
        state.room_name.clear();
    }
    if (!list.is_new_room_open) return;
    const form = popover_form.render(ui, &state.room_name, state.gpa, .{
        .id = .named("new-room-form"),
        .anchor = tool,
        .title = "New room",
        .placeholder = "Name",
        .action = "Create",
        .pending_action = "Creating…",
        .form = model.creating,
    });
    if (form.is_edited) {
        model.clearFailure(&model.creating);
        list.is_new_room_sent = false;
    }
    if (form.is_sent) {
        try model.createRoom(state.room_name.bytes.items);
        list.is_new_room_sent = model.creating.is_pending;
    }
    if (form.is_closed) {
        list.is_new_room_open = false;
        model.clearFailure(&model.creating);
    }
}

/// The field that filters the rooms. Enter shows the first that matches.
fn filterField(ui: *Ui, model: *Model, state: *State) !void {
    const row = ui.open(.{ .id = .named("filter-row"), .direction = .row, .width = .fill, .align_cross = .center, .gap = 4 });
    defer ui.close(row);
    const result = ui.textField(.named("filter"), &state.filter.field, .{
        .text = &state.filter.bytes,
        .gpa = state.gpa,
        .placeholder = "Find a room  (Ctrl+K)",
        .classes = look.classes.field,
    });
    if (result.changed) state.touch();
    if (result.submitted) {
        try state.filterRooms(model);
        const rooms = if (state.isFiltering()) state.matches.items else model.joined.items;
        if (rooms.len != 0) ui.dispatchAction(keys.JumpToRoom{ .key = rooms[0].key });
    }
    if (state.focus == .filter) ui.runNextFrame(.named("focus-filter"));
    if (ui.isDue(.named("focus-filter"))) {
        ui.focus(result.node);
        state.focus = .none;
    }
    if (state.filter.bytes.items.len != 0) {
        const clear = look.tool(ui, .named("clear-filter"), icons.x, "Clear the filter", .icon, look.classes.tool_icon);
        if (ui.wasClicked(clear)) {
            state.filter.clear();
            state.touch();
        }
    }
}

/// An item of a menu, with `icon` before its label when it has one.
/// Returns whether it was chosen.
pub fn menuItem(ui: *Ui, id: zui.Tape.Id, icon: ?zui.icon.Icon, label: []const u8, is_destructive: bool) bool {
    const classes: []const Class = if (is_destructive) comptime &.{ .named("menu-item"), .named("destructive") } else comptime &.{.named("menu-item")};
    const item = ui.open(.{ .id = id, .width = .fill, .clickable = true, .focusable = true, .classes = classes });
    defer ui.close(item);
    if (icon) |drawn| ui.icon(drawn, .{ .size = 16 });
    ui.write(label, .{});
    ui.describe(item, .{ .role = .menu_item, .name = label });
    return ui.wasClicked(item);
}

/// What the list shows of a room's last message: who sent it, "You" for
/// the account `user_id`, unless the room is a direct chat with them, and
/// the first line of what it says. A change of the members reads as the
/// timeline says it.
pub fn preview(buffer: []u8, r: *const Room, user_id: []const u8) []const u8 {
    const newest = r.latest() orelse return "No messages yet";
    if (newest.content == .membership) {
        const change = newest.content.membership;
        if (!std.mem.eql(u8, change.target orelse newest.sender, user_id))
            return std.mem.print(buffer, "{s} {s}", .{ r.changedName(newest.sender, change), change.phrase() }) catch change.phrase();
        return switch (change.change) {
            .joined => "You joined the room",
            .left => "You left the room",
            .invited => "You were invited",
        };
    }
    var plain: [256]u8 = undefined;
    const what = newest.summary(&plain);
    const is_own = std.mem.eql(u8, newest.sender, user_id);
    var w: std.Io.Writer = .fixed(buffer);
    if (!r.is_direct or is_own or newest.hasFile()) {
        const who = if (is_own) "You" else firstName(r.displayName(newest.sender));
        w.print("{s}: ", .{who}) catch {};
    }
    w.writeAll(what) catch {};
    return Room.wholeCharacters(w.buffered());
}

/// The first word of a display name, as a preview shows its sender.
fn firstName(name: []const u8) []const u8 {
    return name[0 .. std.mem.findScalar(u8, name, ' ') orelse name.len];
}

pub fn badge(ui: *Ui, count: u32, is_highlight: bool) void {
    const node = ui.open(.{ .classes = if (is_highlight) comptime &.{ .named("badge"), .named("highlight") } else comptime &.{.named("badge")} });
    defer ui.close(node);
    if (count > 99) ui.write("99+", .{}) else ui.print("{d}", .{count}, .{});
}

test "a room's preview names who sent its last message" {
    var model: Model = .init(std.testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    try r.members.append(model.arena(), .{ .user_id = "@me:example.org", .display_name = "Me" });
    try r.members.append(model.arena(), .{ .user_id = "@ada:example.org", .display_name = "Ada Lovelace" });
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("No messages yet", preview(&buffer, r, "@me:example.org"));
    _ = try r.append(model.arena(), .{ .serial = 0, .event_id = "$1", .sender = "@ada:example.org", .ts = 1, .content = .{ .text = .{ .body = "Hello\nthere" } } });
    try std.testing.expectEqualStrings("Ada: Hello", preview(&buffer, r, "@me:example.org"));
}

test "a room's preview shows a formatted message without its markup, and cuts at a character" {
    var model: Model = .init(std.testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A", .is_direct = true });
    const markdown = "**Look** at `zig build` and ||not this||\nsecond line";
    const tree = try Model.Formatted.html.parse(model.arena(), "<strong>Look</strong> at <code>zig build</code> and <span data-mx-spoiler>not this</span><br>second line");
    _ = try r.append(model.arena(), .{ .serial = 0, .event_id = "$1", .sender = "@ada:example.org", .ts = 1, .content = .{ .text = .{ .body = markdown, .formatted = tree } } });
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Look at zig build and (spoiler)", preview(&buffer, r, "@me:example.org"));

    _ = try r.append(model.arena(), .{ .serial = 1, .event_id = "$2", .sender = "@me:example.org", .ts = 2, .content = .{ .text = .{ .body = "ééééé" } } });
    var small: [10]u8 = undefined;
    try std.testing.expectEqualStrings("You: éé", preview(&small, r, "@me:example.org"));
}

test "a room's preview says who joined or left, by the name they had" {
    var model: Model = .init(std.testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "A" });
    try r.members.append(model.arena(), .{ .user_id = "@me:example.org", .display_name = "Me" });
    var buffer: [64]u8 = undefined;
    _ = try r.append(model.arena(), .{ .serial = 0, .event_id = "$1", .sender = "@ada:example.org", .ts = 1, .content = .{ .membership = .{ .change = .left, .name = "Ada Lovelace" } } });
    try std.testing.expectEqualStrings("Ada Lovelace left the room", preview(&buffer, r, "@me:example.org"));
    _ = try r.append(model.arena(), .{ .serial = 1, .event_id = "$2", .sender = "@ada:example.org", .ts = 2, .content = .{ .membership = .{ .change = .invited, .target = "@me:example.org" } } });
    try std.testing.expectEqualStrings("You were invited", preview(&buffer, r, "@me:example.org"));
}
