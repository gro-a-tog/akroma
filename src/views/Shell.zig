//! The window's root view: the sign-in form while no one is signed in, and
//! then the room list, the room shown and its members, side by side in a
//! wide window and one at a time in a narrow one.
//!
//! The sheet decides what a narrow window shows, by the classes of the
//! root (`has-room`, `no-room`, `has-members`) and a media query of the
//! window's width, so that a resize runs no body. The root takes the
//! actions that concern the whole window, from a key or from a view that
//! dispatches them, since every action passes it: moving between rooms,
//! the members, going back, and the question before leaving a room. Over
//! it all, the viewer shows a picture whole.

const Shell = @This();

const std = @import("std");
const zui = @import("zui");
const Ui = zui.Ui;
const Class = zui.Tape.Class;
const Model = @import("../Model.zig");
const Room = Model.Room;
const State = @import("State.zig");
const keys = @import("keys.zig");
const look = @import("look.zig");
const sign_in = @import("sign_in.zig");
const RoomList = @import("RoomList.zig");
const RoomView = @import("RoomView.zig");
const Members = @import("Members.zig");
const Viewer = @import("Viewer.zig");
const TrustPage = @import("TrustPage.zig");
const security_page = @import("security_page.zig");
const verification = @import("verification.zig");

/// The room the question to leave asks about, by key.
leaving: ?Room.Key = null,

pub const Props = struct { model: *Model, state: *State };

pub fn render(shell: *Shell, ui: *Ui, props: Props) !void {
    const model = props.model;
    const state = props.state;
    const page = ui.open(.{ .width = .fill, .height = .fill, .classes = comptime &.{ .named("wallpaper"), .named("type-ui") } });
    defer ui.close(page);

    if (model.session == null) {
        _ = ui.mount(sign_in, .{ .model = model, .state = state, .revision = model.revision, .state_revision = state.revision }, .{
            .id = .named("sign-in"),
            .width = .fill,
            .height = .fill,
        });
        return;
    }
    // Once the user is signed in, the form's password is zeroed, and a
    // sign-out shows the form empty.
    if (state.password.bytes.items.len != 0) state.forgetPassword();

    // While trust needs the user, its page takes the window, as the
    // sign-in form does, and then the security page while it is open.
    if (model.trust.hasPage()) {
        _ = ui.mount(TrustPage, .{ .model = model, .state = state, .revision = model.trust.revision, .state_revision = state.revision }, .{
            .id = .named("trust"),
            .width = .fill,
            .height = .fill,
        });
        return;
    }
    if (state.secret.bytes.items.len != 0) state.forgetSecret();
    if (state.is_security_shown) {
        _ = ui.mount(security_page, .{ .model = model, .state = state, .revision = model.trust.revision }, .{
            .id = .named("security"),
            .width = .fill,
            .height = .fill,
        });
        return;
    }
    if (model.trust.incoming()) |f| try verification.banner(ui, model, f);

    try shell.takeActions(ui, model, state);
    const shown: ?*Room = if (state.shown) |key| model.room(key) else null;
    // A room left or forgotten is shown no more.
    if (shown == null and state.shown != null) state.showList();

    const classes: []const Class = if (shown == null)
        comptime &.{ .named("shell"), .named("no-room") }
    else if (state.is_members_shown)
        comptime &.{ .named("shell"), .named("has-room"), .named("has-members") }
    else
        comptime &.{ .named("shell"), .named("has-room") };
    // The viewer draws in the top layer. Its slot is as large as the
    // window, whose size it hands the viewer, and out of flow, so that it
    // takes no room from the panes.
    if (state.viewing) |viewing| {
        const viewed = model.room(viewing.room);
        _ = ui.mount(Viewer, .{
            .model = model,
            .state = state,
            .viewing = viewing,
            .revision = if (viewed) |v| v.revision else 0,
        }, .{ .id = .named("viewer"), .position = .absolute, .inset = &.zero, .width = .{ .percent = 1 }, .height = .{ .percent = 1 } });
    }
    {
        const shell_node = ui.open(.{ .id = .named("shell"), .direction = .row, .width = .fill, .height = .fill, .position = .relative, .z_index = 0, .classes = classes });
        defer ui.close(shell_node);
        // The window's glass is a layer behind the panes, as large as the
        // shell, and not an element around them: zui's Vulkan renderer
        // draws no video inside an element with a backdrop filter
        // (.audit/probes/client-media/zui-gaps.md). Its z-index puts it
        // under the panes in the shell's stacking context.
        const glass = ui.open(.{ .position = .absolute, .inset = &.zero, .z_index = -1, .classes = comptime &.{.named("glass")} });
        ui.close(glass);
        try panes(ui, model, state, shown);
    }
}

/// The room list, the room shown or a note that none is, and the members.
fn panes(ui: *Ui, model: *Model, state: *State, shown: ?*Room) !void {
    _ = ui.mount(RoomList, .{
        .model = model,
        .state = state,
        .revision = model.revision,
        .shown = state.shown,
        .is_keys_shown = state.is_keys_shown,
        .wants_focus = state.focus == .filter,
        .now_ms = state.now_ms,
    }, .{ .id = .named("room-list"), .height = .fill, .classes = comptime &.{ .named("sidebar"), .named("glass-utility"), .named("line-end") } });

    if (shown) |r| {
        _ = ui.mount(RoomView, .{
            .model = model,
            .state = state,
            .room = r,
            .revision = r.revision,
            .is_members_shown = state.is_members_shown,
            .reply_to = state.reply_to,
            .editing = state.editing,
            .wants_focus = state.focus == .composer,
            .now_ms = state.now_ms,
            .inviting = model.inviting,
            .key_offers = .of(model.trust.security),
        }, .{ .id = .index(@backingInt(r.key)), .width = .fill, .height = .fill, .classes = comptime &.{.named("room-pane")} });
        if (state.is_members_shown) {
            _ = ui.mount(Members, .{ .model = model, .room = r, .revision = r.revision, .trust_revision = model.trust.revision, .media = model.media }, .{
                .id = .named("members"),
                .height = .fill,
                .classes = comptime &.{ .named("members-pane"), .named("glass-utility"), .named("line-start") },
            });
        }
    } else {
        const empty = ui.open(.{ .width = .fill, .height = .fill, .align_main = .center, .align_cross = .center, .gap = 6, .classes = comptime &.{ .named("room-pane"), .named("paper"), .named("paper-empty") } });
        defer ui.close(empty);
        look.text(ui, "No room is open", look.classes.title, .{});
        look.text(ui, "Choose a room from the list, or press Ctrl+K to find one.", look.classes.secondary, .{});
    }
}

/// Does what the window's actions ask, in an event pass.
fn takeActions(shell: *Shell, ui: *Ui, model: *Model, state: *State) !void {
    const list = model.joined.items;
    const place: ?usize = if (state.shown) |key| for (list, 0..) |r, i| {
        if (r.key == key) break i;
    } else null else null;

    // The room the user made shows, ready for its first message.
    if (model.takeCreated()) |key| if (model.room(key)) |r| {
        state.show(r);
        state.focus = .composer;
        state.touch();
    };
    if (ui.wasAction(keys.actions.find_room)) {
        state.focus = .filter;
        state.touch();
    }
    if (ui.wasAction(keys.actions.next_room) and list.len != 0) {
        state.show(list[if (place) |at| @min(at + 1, list.len - 1) else 0]);
    }
    if (ui.wasAction(keys.actions.previous_room) and list.len != 0) {
        state.show(list[if (place) |at| at -| 1 else 0]);
    }
    if (ui.actionData(keys.JumpToRoom)) |jump| {
        if (jump.key) |key| {
            if (model.room(key)) |r| state.show(r);
        } else if (jump.place < list.len) state.show(list[jump.place]);
    }
    if (ui.wasAction(keys.actions.toggle_members) and state.shown != null) state.toggleMembers();
    if (ui.wasAction(keys.actions.back)) state.showList();
    if (ui.wasAction(keys.actions.show_keys)) {
        state.is_keys_shown = !state.is_keys_shown;
        state.touch();
    }

    if (ui.wasAction(keys.actions.leave_room)) {
        if (state.shown) |key| if (model.room(key)) |r| {
            shell.leaving = key;
            var buffer: [160]u8 = undefined;
            ui.chooseAnswer(.named("leave"), .{
                .level = .destructive,
                .message = std.mem.print(&buffer, "Leave {s}?", .{r.name}) catch "Leave the room?",
                .detail = if (r.is_direct)
                    "The conversation leaves your list. You can be invited back. Forget it too, and its history is out of your reach."
                else
                    "You will stop getting its messages. To come back, you need to be invited or to join it again. Forget it too, and its history is out of your reach.",
                .choices = &.{ .{ .label = "Stay" }, .{ .label = "Leave and forget", .is_destructive = true }, .{ .label = "Leave", .is_destructive = true } },
                .default_choice = 0,
            });
        };
    }
    if (ui.answerChosen(.named("leave"))) |answer| switch (answer) {
        .chosen => |index| if (index != 0) {
            if (shell.leaving) |key| if (model.room(key)) |r| try model.leave(r, .{ .is_forgotten = index == 1 });
        },
        .cancelled => {},
    };
}

/// A window of the shell on zui's testing harness, with the demo source
/// answering on the harness's clock, as `main.zig` lets it answer on the
/// wall clock. Modelled on the harness test of zui's examples/todo.zig.
/// The tests of the trust page take it too.
pub const Proof = struct {
    harness: zui.testing.Harness,
    model: Model,
    source: Source,
    state: State,
    now_ms: i64 = start_ms,
    driver: *zui.testing.Harness.Driver = undefined,

    /// Wednesday 16 December 2026, 14:05 UTC, as the screenshots read.
    const start_ms = 1797429900000;
    const Source = @import("../demo/Source.zig");

    pub fn init(proof: *Proof, gpa: std.mem.Allocator) !void {
        proof.* = .{
            .harness = .init(gpa, std.testing.io, .{ .keymap = &keys.keymap }),
            .model = .init(gpa),
            .source = try .init(gpa, .{ .is_lively = false }),
            .state = try .init(gpa),
        };
        proof.state.now_ms = start_ms;
    }

    pub fn open(proof: *Proof) !void {
        proof.driver = try proof.harness.openWindow(Shell, .{ .model = &proof.model, .state = &proof.state }, .{ .size = .{ .w = 1120, .h = 740 } });
        try proof.driver.window.setSheet(@import("../sheet.zig").source, null);
        try proof.driver.settle();
    }

    pub fn deinit(proof: *Proof) void {
        proof.harness.deinit();
        proof.state.deinit();
        proof.source.deinit();
        proof.model.deinit();
    }

    /// Lets `ms` pass: the source takes what the views asked, the
    /// window's timers run, the source answers what came due, and the
    /// window draws what changed, as a turn of the loop in `main.zig` does.
    pub fn wait(proof: *Proof, ms: i64) !void {
        const seen = proof.model.revision;
        try proof.source.serve(&proof.model, proof.now_ms);
        try proof.harness.advance(.fromMilliseconds(ms));
        proof.now_ms += ms;
        try proof.source.serve(&proof.model, proof.now_ms);
        if (proof.model.revision != seen) proof.driver.window.invalidate();
        try proof.driver.settle();
    }

    /// Where the message `serial` of the room shown is in the window. The
    /// message's slot has the id `.index(serial)`, and so has the room
    /// view's when the room's key is that number, so the two must differ.
    fn messageTop(proof: *Proof, serial: u64) !f32 {
        return (try proof.driver.find(.{ .id = .named("message"), .in = .index(serial) })).rect.y;
    }
};

test "the demo account signs in, a room is chosen by keyboard, and a message sent shows" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.open();
    const w = proof.driver;
    try w.expectText("Sign in to Matrix");

    try w.click(.{ .id = .named("user") });
    try w.typeText("demo");
    try w.click(.{ .id = .named("password") });
    try w.typeText("demo");
    try w.key("enter");
    try w.expectText("Signing in…");
    try proof.wait(Proof.Source.delays.sign_in);
    try std.testing.expect(proof.model.session != null);
    try w.expectText("No room is open");
    // No copy of the password is left, in the form or in the model.
    try std.testing.expectEqualStrings("", proof.state.password.bytes.items);
    try std.testing.expect(std.mem.allEqual(u8, proof.state.password.bytes.allocatedSlice(), 0));
    try std.testing.expectEqual(null, proof.model.password);

    // Alt+Down opens the first room of the list, and again the second.
    try w.key("alt+down");
    try w.key("alt+down");
    const r = proof.model.joined.items[1];
    try std.testing.expectEqual(r.key, proof.state.shown.?);
    try w.expectText(r.name);

    // The composer has the focus from the frame after the room shows.
    try proof.wait(16);
    const before = r.items.items.len;
    try w.typeText("Hello from the harness");
    try w.key("enter");
    try std.testing.expectEqual(before + 1, r.items.items.len);
    try std.testing.expectEqualStrings("", proof.state.draft.bytes.items);
    try w.expectText("Hello from the harness");
    try proof.wait(Proof.Source.delays.echo);
    try std.testing.expectEqual(Room.SendState.remote, r.items.items[before].send_state);
    try proof.wait(Proof.Source.delays.answer);
    try std.testing.expectEqual(before + 2, r.items.items.len);
}

test "a room made from the list shows at once, and someone is invited to it" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.open();
    const w = proof.driver;

    // The form's field has the focus as it opens, and Enter sends it.
    try w.click(.{ .id = .named("new-room") });
    try std.testing.expect(try w.isFocused(.{ .id = .named("field"), .in = .named("new-room-form") }));
    try w.typeText("Picnic");
    try w.key("enter");
    try w.expectText("Creating…");
    try proof.wait(Proof.Source.delays.membership);
    try w.expectNoText("Creating…");
    const picnic = proof.model.room(proof.state.shown.?).?;
    try std.testing.expectEqualStrings("Picnic", picnic.name);
    try proof.wait(16);
    try std.testing.expect(try w.isFocused(.{ .id = .named("draft") }));

    // An address that is no user id fails at once, and a good one goes.
    try w.click(.{ .id = .named("room-menu") });
    try w.click(.{ .id = .named("invite"), .in = .named("menu") });
    try std.testing.expect(try w.isFocused(.{ .id = .named("field"), .in = .named("invite-form") }));
    try w.typeText("ines");
    try w.key("enter");
    try w.expectText("Write the address as @name:example.org.");
    try w.key("ctrl+a");
    try w.typeText("@ines:example.org");
    try w.expectNoText("Write the address as @name:example.org.");
    try w.key("enter");
    try w.expectText("Inviting…");
    try proof.wait(Proof.Source.delays.membership);
    try w.expectNoText("Invite someone");
    try std.testing.expectEqual(Room.Membership.invite, picnic.member("@ines:example.org").?.membership);
}

test "older messages load above the one at the top, which stays where it was" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!zig:example.org").?;
    proof.state.show(r);
    try proof.open();
    const w = proof.driver;

    // Scroll to the top of what the room holds. The message watched is
    // the oldest that is no change of membership, whose serial is not the
    // room's key (`Proof.messageTop`).
    const oldest = for (r.items.items) |item| {
        if (item.content != .membership and item.serial != @backingInt(r.key)) break item.serial;
    } else unreachable;
    var turns: u32 = 0;
    while (!r.is_paginating) : (turns += 1) {
        try std.testing.expect(turns < 200);
        try w.scroll(.{ .id = .named("messages") }, .{ .x = 0, .y = -400 });
        try proof.wait(200);
    }
    try w.expectText("Loading older messages…");
    // On to the very top, where the list's padding shows above the row.
    try w.scroll(.{ .id = .named("messages") }, .{ .x = 0, .y = -100_000 });
    try proof.wait(16);
    try std.testing.expectEqual(0, (try w.scrollOffset(.{ .id = .named("messages") })).y);
    const top = try proof.messageTop(oldest);
    const front = r.front;

    try proof.wait(Proof.Source.delays.page);
    try std.testing.expect(r.front > front);
    try w.expectNoText("Loading older messages…");
    try std.testing.expectEqual(top, try proof.messageTop(oldest));
}

test "a click opens the room's menu, whose last item asks before leaving" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!ines:example.org").?;
    proof.state.show(r);
    try proof.open();
    const w = proof.driver;

    try w.click(.{ .id = .named("account") });
    try w.expectText("Sign out");
    try w.key("escape");
    try w.expectNoText("Sign out");

    try w.click(.{ .id = .named("room-menu") });
    try w.click(.{ .id = .named("leave"), .in = .named("menu") });
    try w.expectText("Leave Ines Duarte?");
    try w.key("escape");
    try w.expectNoText("Leave Ines Duarte?");
    try std.testing.expectEqual(Room.Membership.join, r.membership);

    try w.key("ctrl+shift+l");
    try w.expectText("Leave Ines Duarte?");
    try w.key("tab");
    try w.key("enter");
    try proof.wait(Proof.Source.delays.membership);
    // The model lets go of a room left, and the window shows the list.
    try std.testing.expectEqual(null, proof.model.roomById("!ines:example.org"));
    try std.testing.expectEqual(null, proof.state.shown);
}

test "the room's menu and its composer offer only what the power levels allow" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!ines:example.org").?;
    r.allowed.invite = false;
    r.allowed.send = false;
    proof.state.show(r);
    try proof.open();
    const w = proof.driver;

    try w.click(.{ .id = .named("room-menu") });
    try w.expectText("Leave the room…");
    try w.expectNoText("Invite someone…");
    try w.expectText("Only some members may send messages here.");
    try w.key("escape");

    // The levels change, as a sync brings them.
    r.allowed = .{};
    r.touch();
    proof.model.touch();
    proof.driver.window.invalidate();
    try proof.driver.settle();
    try w.expectNoText("Only some members may send messages here.");
    try w.click(.{ .id = .named("room-menu") });
    try w.expectText("Invite someone…");
}

test "a click on a picture shows it over the whole window, which a click on its edge or Escape closes" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    proof.state.show(proof.model.roomById("!zig:example.org").?);
    try proof.open();
    const w = proof.driver;

    try w.click(.{ .id = .named("picture") });
    try std.testing.expect(proof.state.viewing != null);
    const window: zui.geometry.Rect = .{ .x = 0, .y = 0, .w = 1120, .h = 740 };
    try std.testing.expectEqual(window, (try w.find(.{ .id = .named("backdrop") })).rect);
    // The panes keep their width under it.
    try std.testing.expectEqual(1120, (try w.find(.{ .id = .named("shell") })).rect.w);
    // A click on the dark edge, over the room list, closes it.
    try w.clickAt(.{ .id = .named("shell") }, .{ .x = 5, .y = 300 });
    try std.testing.expectEqual(null, proof.state.viewing);

    // It takes the focus the frame after it opens, so that Escape reaches it.
    try w.click(.{ .id = .named("picture") });
    try proof.wait(16);
    try w.key("escape");
    try std.testing.expectEqual(null, proof.state.viewing);
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("backdrop") }));
}

test "Ctrl+K finds a room by its name, and Enter opens it" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    proof.state.show(proof.model.roomById("!ines:example.org").?);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);

    // As in the window: the room's menu, closed with Escape, before the
    // search.
    try w.click(.{ .id = .named("room-menu") });
    try w.key("escape");
    try proof.wait(16);
    try w.key("ctrl+k");
    try proof.wait(16);
    try w.typeText("zig");
    try w.expectText("Matching rooms");
    try w.key("enter");
    try std.testing.expectEqual(proof.model.roomById("!zig:example.org").?.key, proof.state.shown.?);
}
