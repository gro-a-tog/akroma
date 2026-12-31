//! The window's root view: the sign-in form, then the room list, the room
//! shown and its members, side by side in a wide window and one at a time
//! in a narrow one, as the sheet's media query decides, so that a resize
//! runs no body. It takes the window's actions and mounts its dialogs.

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
const Timeline = @import("Timeline.zig");
const sign_in = @import("sign_in.zig");
const RoomList = @import("RoomList.zig");
const RoomView = @import("RoomView.zig");
const Composer = @import("Composer.zig");
const Members = @import("Members.zig");
const Message = @import("Message.zig");
const viewer = @import("viewer.zig");
const Theater = @import("Theater.zig");
const PasteDialog = @import("PasteDialog.zig");
const PackPage = @import("PackPage.zig");
const TrustPage = @import("TrustPage.zig");
const security_page = @import("security_page.zig");
const verification = @import("verification.zig");

/// The room the question to leave asks about, by key.
leaving: ?Room.Key = null,

pub const Props = struct { model: *Model, state: *State };

/// The least size of the window, which every dialog fits.
pub const min_size: zui.geometry.Size = .{ .w = 360, .h = 480 };

pub fn render(shell: *Shell, ui: *Ui, props: Props) !void {
    const model = props.model;
    const state = props.state;
    const page = ui.open(.{ .width = .fill, .height = .fill, .classes = comptime &.{ .named("wallpaper"), .named("type-ui") } });
    defer ui.close(page);

    if (model.session == null) {
        state.dropPacks();
        state.dropDrafts();
        _ = ui.mount(sign_in, .{ .model = model, .state = state, .revision = model.revision, .state_revision = state.revision }, .{
            .id = .named("sign-in"),
            .width = .fill,
            .height = .fill,
            .min_height = .zero,
        });
        return;
    }
    // Once the user is signed in, the form's password is zeroed, and a
    // sign-out shows the form empty.
    if (state.password.bytes.items.len != 0) state.forgetPassword();

    // The secret's field lives only while the trust dialog shows it.
    if (!model.trust.hasPage() and state.secret.bytes.items.len != 0) state.forgetSecret();
    if (model.trust.incoming()) |f| try verification.banner(ui, model, f);
    if (model.session.?.plain_store) |reason| if (!state.is_plain_store_dismissed) security_page.plainStoreBanner(ui, state, reason);

    try shell.takeActions(ui, model, state);
    const shown: ?*Room = if (state.shown) |key| model.room(key) else null;
    // A room left or forgotten is shown no more.
    if (shown == null) if (state.shown) |gone| {
        state.dropDraft(gone);
        state.showList();
    };

    // The window's glass is the shell around the panes, so a video in the
    // timeline plays inside its backdrop filter.
    const classes: []const Class = if (shown == null)
        comptime &.{ .named("shell"), .named("glass"), .named("no-room") }
    else if (state.is_finding)
        comptime &.{ .named("shell"), .named("glass"), .named("finding") }
    else if (state.is_members_shown)
        comptime &.{ .named("shell"), .named("glass"), .named("has-room"), .named("has-members") }
    else
        comptime &.{ .named("shell"), .named("glass"), .named("has-room") };
    {
        const shell_node = ui.open(.{ .id = .named("shell"), .direction = .row, .width = .fill, .height = .fill, .classes = classes });
        defer ui.close(shell_node);
        try panes(ui, model, state, shown);
    }
    try dialogs(ui, model, state);
    takeFocus(ui, state);
}

/// Gives the focus to the element that `state.focus` names, and clears it.
/// The bodies of the panes and the dialogs run first, since they ask too. The
/// focus moves only in an event pass, so a render asks for one at the next
/// frame.
fn takeFocus(ui: *Ui, state: *State) void {
    if (state.focus == .none) return;
    if (ui.mode == .render) return ui.runNextFrame(.named("take-focus"));
    switch (state.focus) {
        .none => unreachable,
        .filter => ui.focusId(.named("filter")),
        .composer => if (state.shown) |key| ui.focusId(Composer.fieldId(key)),
    }
    state.focus = .none;
}

/// The modal dialogs over the shell, each mounted in a slot out of flow,
/// since a dialog stands in the top layer against the window. One declared
/// later opens over one before it, so that a step of trust opens over the
/// security page and closes back to it.
fn dialogs(ui: *Ui, model: *Model, state: *State) !void {
    const slot: zui.style.Box = .{ .position = .absolute };
    if (state.viewing) |viewing| {
        const viewed = model.room(viewing.room);
        var box = slot;
        box.id = .named("viewer");
        _ = ui.mount(viewer, .{
            .model = model,
            .state = state,
            .viewing = viewing,
            .revision = if (viewed) |v| v.revision else 0,
        }, box);
    }
    if (state.watching) |watching| if (watching.is_shown) {
        var box = slot;
        box.id = .named("theater");
        _ = ui.mount(Theater, .{ .model = model, .state = state, .watching = watching }, box);
    };
    if (state.pasted) |pasted| if (!pasted.is_confirmed) {
        var box = slot;
        box.id = .named("paste");
        const name = if (model.room(pasted.room)) |r| r.name else "the room";
        _ = ui.mount(PasteDialog, .{ .state = state, .pasted = pasted, .room_name = name }, box);
    };
    if (state.packs_room) |key| if (model.room(key)) |r| {
        var box = slot;
        box.id = .named("packs");
        _ = ui.mount(PackPage, .{
            .model = model,
            .state = state,
            .room = r,
            .packs_revision = model.packs_revision,
            .state_revision = state.revision,
            .saving = .of(&model.saving),
        }, box);
    };
    if (state.is_security_shown) {
        var box = slot;
        box.id = .named("security");
        _ = ui.mount(security_page, .{ .model = model, .state = state, .revision = model.trust.revision }, box);
    }
    if (model.trust.hasPage()) {
        var box = slot;
        box.id = .named("trust");
        _ = ui.mount(TrustPage, .{ .model = model, .state = state, .revision = model.trust.revision, .state_revision = state.revision }, box);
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
        .now_ms = state.now_ms,
    }, .{ .id = .named("room-list"), .height = .fill, .classes = comptime &.{ .named("sidebar"), .named("glass-utility"), .named("line-end") } });

    if (shown) |r| {
        _ = ui.mount(RoomView, .{
            .model = model,
            .state = state,
            .room = r,
            .revision = r.revision,
            .packs_revision = model.packs_revision,
            .is_members_shown = state.is_members_shown,
            .reply_to = state.draft.reply_to,
            .editing = state.draft.editing,
            .watching = state.shownVideo(),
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
    if (model.takeCreated()) |key| if (model.room(key)) |r| try state.show(r);
    if (ui.wasAction(keys.actions.find_room)) {
        state.find();
    }
    if (ui.wasAction(keys.actions.next_room) and list.len != 0) {
        try state.show(list[if (place) |at| @min(at + 1, list.len - 1) else 0]);
    }
    if (ui.wasAction(keys.actions.previous_room) and list.len != 0) {
        try state.show(list[if (place) |at| at -| 1 else 0]);
    }
    if (ui.actionData(keys.JumpToRoom)) |jump| {
        if (jump.key) |key| {
            if (model.room(key)) |r| try state.show(r);
        } else if (jump.place < list.len) try state.show(list[jump.place]);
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
/// answering on the harness's clock. The tests of the trust page use it too.
pub const Proof = struct {
    harness: zui.testing.Harness,
    model: Model,
    source: Source,
    state: State,
    now_ms: i64 = start_ms,
    /// What the media cache posts to, when the test gives the model one.
    wake: ?*zui.input.Wake = null,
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
        try proof.openSized(.{ .w = 1120, .h = 740 });
    }

    pub fn openSized(proof: *Proof, size: zui.geometry.Size) !void {
        proof.driver = try proof.harness.openWindow(Shell, .{ .model = &proof.model, .state = &proof.state }, .{ .size = size, .wake = proof.wake });
        try proof.driver.window.setSheet(@import("../sheet.zig").source, null);
        try proof.driver.settle();
    }

    pub fn deinit(proof: *Proof) void {
        proof.harness.deinit();
        proof.state.deinit();
        proof.source.deinit();
        proof.model.deinit();
    }

    /// Lets `ms` pass: the source takes what the views asked, the window's
    /// timers run, the source answers what came due, and the window draws
    /// what changed.
    pub fn wait(proof: *Proof, ms: i64) !void {
        const seen = proof.model.revision;
        try proof.state.keepDrafts(&proof.model, proof.now_ms);
        try proof.source.serve(&proof.model, proof.now_ms);
        try proof.harness.advance(.fromMilliseconds(ms));
        proof.now_ms += ms;
        try proof.state.keepDrafts(&proof.model, proof.now_ms);
        try proof.source.serve(&proof.model, proof.now_ms);
        if (proof.model.revision != seen) proof.driver.window.invalidate();
        try proof.driver.settle();
    }

    /// Runs the views that the media cache posted to `wake`, as the app's
    /// loop does, and the next frame.
    fn deliver(proof: *Proof) !void {
        var buffer: [zui.input.Wake.capacity]zui.input.Wake.Token = undefined;
        try proof.driver.window.wake(proof.wake.?.drain(std.testing.io, &buffer));
        try proof.driver.settle();
        try proof.wait(16);
    }

    /// Scrolls the card that shows as far as it goes, and fails unless it
    /// stands inside the window and nothing in it runs past its sides.
    pub fn expectCardFits(proof: *Proof) !void {
        const w = proof.driver;
        const window = w.window.core.scene.viewport;
        const card = (try w.find(.{ .id = .named("card") })).rect;
        try std.testing.expect(card.x >= 16 and card.x + card.w <= window.w - 16);
        try std.testing.expect(card.y >= 16 and card.y + card.h <= window.h - 16);
        // Its padding is under the pointer, so that no list in it scrolls.
        try w.act(&.{.{ .scroll = .{
            .position = .{ .x = card.x + 6, .y = card.y + card.h / 2 },
            .delta = .{ .x = 1000, .y = 1000 },
        } }});
        try std.testing.expectEqual(0, (try w.scrollOffset(.{ .id = .named("card") })).x);
    }

    /// The field that writes to the room shown.
    fn draft(proof: *const Proof) zui.testing.Harness.Target {
        return .{ .id = Composer.fieldId(proof.state.shown.?) };
    }

    /// Fails unless the newest message of `r`, the room shown, stands whole
    /// in the timeline's list.
    fn expectNewestShown(proof: *Proof, r: *const Room) !void {
        const newest = for (0..r.items.items.len) |back| {
            const item = r.items.items[r.items.items.len - 1 - back];
            if (item.serial != @backingInt(r.key)) break item.serial;
        } else unreachable;
        const list = (try proof.driver.find(.{ .id = .named("messages") })).rect;
        const row = (try proof.driver.find(.{ .id = .named("message"), .in = .index(newest) })).rect;
        try std.testing.expect(row.y >= list.y and row.y + row.h <= list.y + list.h);
    }

    /// Fails unless the timeline stands at its end: the newest message of
    /// `r`, the room shown, with the padding of the list below it.
    fn expectAtEnd(proof: *Proof, r: *const Room) !void {
        const list = (try proof.driver.find(.{ .id = .named("messages") })).rect;
        const row = (try proof.driver.find(.{ .id = .named("message"), .in = .index(r.latest().?.serial) })).rect;
        try std.testing.expectApproxEqAbs(list.y + list.h - 12, row.y + row.h, 0.5);
    }

    /// Where the message `serial` of the room shown is in the window. The
    /// message's slot has the id `.index(serial)`, and so has the room
    /// view's when the room's key is that number, so the two must differ.
    fn messageTop(proof: *Proof, serial: u64) !f32 {
        return (try proof.driver.find(.{ .id = .named("message"), .in = .index(serial) })).rect.y;
    }

    /// A message that shows, and where.
    const Shown = struct { serial: u64, top: f32 };

    /// The highest message of `r`, the room shown, whose top stands inside
    /// the timeline's list.
    fn topShown(proof: *Proof, r: *const Room) !Shown {
        const list = (try proof.driver.find(.{ .id = .named("messages") })).rect;
        for (r.items.items) |item| {
            if (item.serial == @backingInt(r.key)) continue;
            const top = proof.messageTop(item.serial) catch |err| switch (err) {
                error.TargetNotFound => continue,
                else => |e| return e,
            };
            if (top >= list.y) return .{ .serial = item.serial, .top = top };
        }
        return error.TestUnexpectedResult;
    }

    /// Shows `r`, as a pick in the room list does, and lets one frame pass.
    fn switchTo(proof: *Proof, r: *Room) !void {
        try proof.state.show(r);
        proof.driver.window.invalidate();
        try proof.wait(1);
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
    try std.testing.expectEqualStrings("", proof.state.draft.text.bytes.items);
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
    try std.testing.expect(try w.isFocused(proof.draft()));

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
    try proof.state.show(r);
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

test "a room shown again stands where it was left, and at its end with what came if it was left there" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const zig = proof.model.roomById("!zig:example.org").?;
    const ines = proof.model.roomById("!ines:example.org").?;
    try proof.state.show(zig);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);
    // A room never shown opens at its newest message.
    try proof.expectNewestShown(zig);

    // Left scrolled up into its history, it shows the same message at the
    // same place in the first frame that shows it again.
    try w.scroll(.{ .id = .named("messages") }, .{ .x = 0, .y = -300 });
    try proof.wait(500);
    const left = try proof.topShown(zig);
    try proof.switchTo(ines);
    try proof.expectNewestShown(ines);
    try proof.switchTo(zig);
    try std.testing.expectEqual(left.top, try proof.messageTop(left.serial));

    // Left while a page of older messages loads, which lands in front of
    // its rows while no view shows them, it shows the same message too.
    var turns: u32 = 0;
    while (!zig.is_paginating) : (turns += 1) {
        try std.testing.expect(turns < 200);
        try w.scroll(.{ .id = .named("messages") }, .{ .x = 0, .y = -400 });
        try proof.wait(200);
    }
    try proof.wait(200);
    try std.testing.expect(zig.is_paginating);
    const loading = try proof.topShown(zig);
    const front = zig.front;
    try proof.switchTo(ines);
    try proof.wait(Proof.Source.delays.page);
    try std.testing.expect(zig.front > front);
    try proof.switchTo(zig);
    try std.testing.expectEqual(loading.top, try proof.messageTop(loading.serial));

    // Left at its end, it comes back at its end, with the answer that came
    // while it was gone.
    try proof.switchTo(ines);
    try proof.wait(16);
    try w.typeText("Back in a moment");
    try w.key("enter");
    try proof.wait(Proof.Source.delays.echo);
    const sent = ines.items.items.len;
    try proof.switchTo(zig);
    try proof.wait(Proof.Source.delays.answer);
    try std.testing.expectEqual(sent + 1, ines.items.items.len);
    try proof.switchTo(ines);
    try proof.expectNewestShown(ines);
}

test "a message the user sends brings the timeline to its end, which another member's does not" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const zig = proof.model.roomById("!zig:example.org").?;
    try proof.state.show(zig);
    try proof.open();
    const w = proof.driver;
    const far: zui.geometry.Point = .{ .x = 0, .y = -1500 };

    try w.scroll(.{ .id = .named("messages") }, far);
    try proof.wait(500);
    try w.typeText("One more thing");
    const before = try proof.topShown(zig);
    try w.key("enter");
    try proof.wait(16);
    try proof.expectAtEnd(zig);

    // The end holds on to what comes next.
    try proof.wait(Proof.Source.delays.echo);
    try proof.wait(Proof.Source.delays.answer);
    try proof.expectNewestShown(zig);

    // A user who reads the history stays there when others write.
    try w.scroll(.{ .id = .named("messages") }, far);
    try proof.wait(500);
    const reading = try proof.topShown(zig);
    try std.testing.expect(before.serial <= reading.serial);
    _ = try zig.append(proof.model.arena(), .{ .serial = 0, .event_id = "$other", .sender = "@ines:example.org", .ts = zig.latest_ts + 1, .content = .{ .text = .{ .body = "Meanwhile" } } });
    w.window.invalidate();
    try proof.wait(16);
    try std.testing.expectEqual(reading.top, try proof.messageTop(reading.serial));

    const cat = proof.model.packs[0].images[0];
    try proof.state.sendSticker(&proof.model, zig, cat);
    w.window.invalidate();
    try proof.wait(16);
    try proof.expectNewestShown(zig);
}

test "a message taller than the timeline shows its end once the user sent it, and the timeline follows from there" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const zig = proof.model.roomById("!zig:example.org").?;
    try proof.state.show(zig);
    try proof.open();
    const w = proof.driver;
    const list: zui.testing.Harness.Target = .{ .id = .named("messages") };

    try w.scroll(list, .{ .y = -1500 });
    try proof.wait(500);
    const lines: [80][4]u8 = @splat("one\n".*);
    try proof.model.sendText(zig, std.mem.asBytes(&lines), .{});
    w.window.invalidate();
    try proof.wait(16);
    try proof.expectAtEnd(zig);
    const row = (try w.find(.{ .id = .named("message"), .in = .index(zig.latest().?.serial) })).rect;
    try std.testing.expect(row.h > (try w.find(list)).rect.h);

    _ = try zig.append(proof.model.arena(), .{ .serial = 0, .event_id = "$other", .sender = "@ines:example.org", .ts = zig.latest_ts + 1, .content = .{ .text = .{ .body = "That is long" } } });
    w.window.invalidate();
    try proof.wait(16);
    try proof.expectAtEnd(zig);
}

test "a room left after a scroll that needs no other rows stands where that scroll left it" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const zig = proof.model.roomById("!zig:example.org").?;
    const ines = proof.model.roomById("!ines:example.org").?;
    try proof.state.show(zig);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);

    // A page of older messages comes in front while the room shows, and
    // then a scroll moves the list within the rows its last render
    // declared, which runs no body.
    var turns: u32 = 0;
    while (zig.front == 0) : (turns += 1) {
        try std.testing.expect(turns < 200);
        try w.scroll(.{ .id = .named("messages") }, .{ .x = 0, .y = -400 });
        try proof.wait(400);
    }
    try proof.wait(1000);
    try w.scroll(.{ .id = .named("messages") }, .{ .x = 0, .y = 300 });
    try proof.wait(500);
    const left = try proof.topShown(zig);
    try proof.switchTo(ines);
    try proof.switchTo(zig);
    try std.testing.expectEqual(left.top, try proof.messageTop(left.serial));
}

/// Answers the paste that the window last asked for as a platform whose
/// clipboard holds `offered` would: with the kind the paste accepts first,
/// by `zui.desktop.bestContent`, or with empty text where it takes none.
fn pasteFromClipboard(w: *zui.testing.Harness.Driver, offered: zui.desktop.Contents, picture: []const u8, words: []const u8) !void {
    const asked = &w.window.core.text_input;
    const content = zui.desktop.bestContent(asked.accepted.get(.clipboard), offered, asked.orders.get(.clipboard)) orelse
        return w.act(&.{.{ .paste = .{ .selection = .clipboard, .text = "" } }});
    try w.act(&.{.{ .paste = .{ .selection = .clipboard, .text = if (content == .text) words else picture, .content = content } }});
}

/// Answers the file dialog that the window asked for with `paths`, each of
/// which ends in a zero.
fn chooseFiles(w: *zui.testing.Harness.Driver, paths: []const u8) !void {
    const exchange = &w.window.core.exchange;
    const asked = exchange.asked.items[exchange.asked.items.len - 1];
    try std.testing.expect(asked.request == .file);
    try w.window.answer(&.{ .view = asked.view, .id = asked.id, .answer = .{ .chosen = .{ .bytes = paths } } });
    try w.settle();
}

test "the list of packs shows the one just made, however far down it was" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const model = &proof.model;
    const r = model.roomById("!random:example.org").?;
    var packs: [12]Model.Pack = @splat(r.packs[0]);
    var state_keys: [packs.len][2]u8 = undefined;
    for (&packs, &state_keys, 'a'..) |*pack, *key, letter| {
        key.* = .{ 'k', @intCast(letter) };
        pack.place = .{ .room_id = "!ines:example.org", .state_key = key };
    }
    try model.setRoomPacks(model.roomById("!ines:example.org").?, &packs);
    try proof.state.show(r);
    try proof.open();
    const w = proof.driver;
    const delays = Proof.Source.delays;
    const list: zui.testing.Harness.Target = .{ .id = .named("packs"), .in = .named("card") };

    try w.click(.{ .id = .named("room-menu") });
    try w.click(.{ .id = .named("packs"), .in = .named("menu") });
    try w.scroll(list, .{ .y = 400 });
    const far = try w.scrollOffset(list);
    try std.testing.expect(far.y > 300);
    try w.click(.{ .id = .named("new-pack") });
    try proof.wait(16);
    try w.typeText("Birds");
    try w.click(.{ .id = .named("add") });
    try chooseFiles(w, "/tmp/crow.webp\x00");
    try w.click(.{ .id = .named("save"), .in = .named("card") });
    try proof.wait(delays.file);
    // The server's answer comes, and then the sync that brings the pack.
    try model.finishPack(.{ .room_id = r.id, .state_key = "new1" });
    w.window.invalidate();
    try proof.wait(16);
    try std.testing.expectEqual(far, try w.scrollOffset(list));
    try w.expectNoText("Birds");
    try proof.wait(delays.echo);
    try w.expectText("Birds");
    // The heading and the two packs of the room stand above it.
    try std.testing.expectEqual(30 + (2 * 56), (try w.scrollOffset(list)).y);

    // It moves the list once.
    try w.scroll(list, .{ .y = 400 });
    try proof.wait(16);
    try std.testing.expect((try w.scrollOffset(list)).y > 300);
}

test "the smallest window holds the sign-in card, the packs and their editor" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.openSized(min_size);
    const w = proof.driver;
    try proof.expectCardFits();
    proof.model.setInUse(true);
    w.window.invalidate();
    try proof.wait(16);
    _ = try w.find(.{ .id = .named("in-use") });
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("send") }));
    try proof.expectCardFits();
    proof.model.setInUse(false);
    for (std.enums.values(Model.SignIn.Unopened)) |unopened| {
        proof.model.beginRestore();
        proof.model.beginEncrypting();
        w.window.invalidate();
        try proof.wait(16);
        try proof.expectCardFits();
        proof.model.failRestore(unopened);
        w.window.invalidate();
        try proof.wait(16);
        _ = try w.find(.{ .id = .named("kept") });
        try proof.expectCardFits();
    }

    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.state.show(proof.model.roomById("!random:example.org").?);
    w.window.invalidate();
    try proof.wait(16);

    // The banner of a store in plain text stands over the panes, and leads to
    // the page that says more.
    const banner: zui.Tape.Id = .named("plain-store-banner");
    const below = (try w.find(.{ .id = .named("shell") })).rect;
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = banner }));
    proof.model.session.?.plain_store = .no_space;
    w.window.invalidate();
    try proof.wait(16);
    const above = (try w.find(.{ .id = banner })).rect;
    try std.testing.expectEqual(above.y + above.h, (try w.find(.{ .id = .named("shell") })).rect.y);
    try w.click(.{ .id = .named("details"), .in = banner });
    try proof.wait(16);
    for (std.enums.values(Model.Session.PlainStore)) |reason| {
        proof.model.session.?.plain_store = reason;
        w.window.invalidate();
        try proof.wait(16);
        _ = try w.find(.{ .id = .named("plain-store") });
        try proof.expectCardFits();
    }
    proof.state.showSecurity(false);
    w.window.invalidate();
    try proof.wait(16);
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = banner }));
    try std.testing.expectEqual(below, (try w.find(.{ .id = .named("shell") })).rect);

    try w.click(.{ .id = .named("room-menu") });
    try w.click(.{ .id = .named("packs"), .in = .named("menu") });
    try proof.expectCardFits();
    try w.click(.{ .id = .named("edit"), .in = .index(2) });
    try proof.wait(16);
    try w.expectText("Edit the pack");
    try proof.expectCardFits();
    try w.click(.{ .id = .named("cancel"), .in = .named("card") });
    try w.expectNoText("Edit the pack");
}

test "reactions that fill a line go on to the next" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!party:example.org").?;
    const newest = r.items.items.len - 1;
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l" }) |key| {
        try proof.model.toggleReaction(r, newest, key);
    }
    try proof.state.show(r);
    try proof.openSized(min_size);
    try proof.wait(16);

    const list = (try proof.driver.find(.{ .id = .named("messages") })).rect;
    const row = (try proof.driver.find(.{ .id = .named("reactions"), .in = .index(r.items.items[newest].serial) })).rect;
    try std.testing.expect(row.x + row.w <= list.x + list.w);
    try std.testing.expect(row.h > 2 * 26);
}

test "a pack is made in a room, changed, used in every room, and deleted" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const model = &proof.model;
    const r = model.roomById("!random:example.org").?;
    const other = model.roomById("!ines:example.org").?;
    try proof.state.show(r);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);
    const delays = Proof.Source.delays;
    const dialog: zui.Tape.Id = .named("card");

    try w.click(.{ .id = .named("room-menu") });
    try w.click(.{ .id = .named("packs"), .in = .named("menu") });
    try w.expectText("In this room");
    try w.expectText("In your other rooms");
    // Only a moderator may change the pack of the other room.
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("edit"), .in = .index(4) }));

    // A new pack takes two files, and the name that one of them gives.
    try w.click(.{ .id = .named("new-pack") });
    try proof.wait(16);
    try w.typeText("Birds");
    try w.click(.{ .id = .named("save"), .in = dialog });
    try std.testing.expect(!model.saving.is_pending);
    try w.click(.{ .id = .named("add") });
    try chooseFiles(w, "/tmp/blue tit.png\x00/tmp/crow.webp\x00");
    const editor = &proof.state.pack_editor.?;
    try std.testing.expectEqualStrings("blue_tit", editor.entries.items[0].shortcode.bytes.items);
    const crow: zui.Tape.Id = .index(editor.entries.items[1].serial);
    try w.click(.{ .id = .named("body"), .in = crow });
    try w.typeText("a crow");
    try w.click(.{ .id = .named("shortcode"), .in = crow });
    try w.key("end");
    try w.typeText(" 2");
    try w.expectText("A name has only the letters A to Z, digits, hyphens and underscores.");
    try w.key("backspace");
    try w.key("backspace");
    try w.click(.{ .id = .named("stickers"), .in = dialog });
    try w.click(.{ .id = .named("save"), .in = dialog });
    try w.expectText("0 of 2 new pictures are on the server.");
    try proof.wait(delays.file);
    try w.expectText("1 of 2 new pictures are on the server.");
    try std.testing.expect(try w.isFocused(.{ .id = .named("close"), .in = dialog }));
    // The dialog may close, and the save goes on.
    try w.key("escape");
    try std.testing.expectEqual(null, proof.state.packs_room);
    try proof.wait(delays.file);
    try proof.wait(delays.echo);
    try std.testing.expectEqual(3, r.packs.len);
    const birds = r.packs[2];
    try std.testing.expectEqualStrings("Birds", birds.name);
    try std.testing.expectEqualStrings("a crow", birds.images[1].body.?);
    try std.testing.expect(birds.usages.eql(.initOne(.sticker)));
    try std.testing.expect(birds.isIn(model.packs));

    // It opens again from the picker, with the list, and leaves the other
    // rooms at a click.
    try w.click(.{ .id = .named("stickers-tool") });
    try w.click(.{ .id = .named("packs"), .in = .named("stickers") });
    try std.testing.expectEqual(null, proof.state.pack_editor);
    try w.click(.{ .id = .named("everywhere"), .in = .index(3) });
    try std.testing.expect(!birds.isIn(model.packs));

    // Escape asks before it drops a change.
    const questions = zui.dialog.ids;
    try w.click(.{ .id = .named("edit"), .in = .index(3) });
    try proof.wait(16);
    try w.key("escape");
    try std.testing.expectEqual(null, proof.state.pack_editor);
    try w.click(.{ .id = .named("edit"), .in = .index(3) });
    try proof.wait(16);
    try w.key("end");
    try w.typeText(" of town");
    try w.key("escape");
    try w.expectText("Discard your changes?");
    try w.click(.{ .id = .index(0), .in = questions.answers });
    try std.testing.expectEqualStrings("Birds of town", proof.state.pack_editor.?.name.bytes.items);
    try w.click(.{ .id = .named("remove"), .in = .index(proof.state.pack_editor.?.entries.items[0].serial) });
    try w.click(.{ .id = .named("save"), .in = dialog });
    try proof.wait(delays.echo);
    try std.testing.expectEqual(null, proof.state.pack_editor);
    try w.expectText("Birds of town");
    try w.expectText("1 sticker");
    try std.testing.expectEqual(1, r.packs[2].images.len);

    try w.click(.{ .id = .named("edit"), .in = .index(3) });
    try w.click(.{ .id = .named("delete"), .in = dialog });
    try w.click(.{ .id = .index(1), .in = questions.answers });
    try w.expectText("Deleting the pack…");
    try proof.wait(delays.echo);
    try std.testing.expectEqual(2, r.packs.len);
    try w.expectNoText("Birds of town");
    try proof.wait(16);
    try w.key("escape");
    try std.testing.expectEqual(null, proof.state.packs_room);

    // A room with no sticker offers the packs, and one whose settings the
    // user may not change makes no pack.
    try model.setPacks(&.{});
    try proof.switchTo(other);
    try proof.wait(16);
    try w.click(.{ .id = .named("stickers-tool") });
    try w.expectText("No stickers yet");
    try w.click(.{ .id = .named("packs"), .in = .named("stickers") });
    try w.expectText("In your other rooms");
    try w.click(.{ .id = .named("new-pack") });
    try std.testing.expectEqual(null, proof.state.pack_editor);
}

test "Escape closes a popover also after a click on its plain text, which leaves the focus nowhere" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.state.show(proof.model.roomById("!zig:example.org").?);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);
    for ([_][2]zui.Tape.Id{
        .{ .named("keys-tool"), .named("keys") },
        .{ .named("new-room"), .named("new-room-form") },
        .{ .named("stickers-tool"), .named("stickers") },
    }) |each| {
        const popover: zui.testing.Harness.Target = .{ .id = each[1] };
        try w.click(.{ .id = each[0] });
        try proof.wait(16);
        const card = (try w.find(popover)).rect;
        const title: zui.geometry.Point = .{ .x = card.x + 20, .y = card.y + 18 };
        for ([_]bool{ true, false }) |is_down| try w.act(&.{.{ .pointer_button = .{ .position = title, .button = .left, .pressed = is_down } }});
        _ = try w.find(popover);
        try w.key("escape");
        try std.testing.expectError(error.TargetNotFound, w.find(popover));
    }
}

test "text and a link dropped on the composer go into the draft, and files ask before they go" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!ines:example.org").?;
    try proof.state.show(r);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);
    const draft = &proof.state.draft.text;
    const box = (try w.find(.{ .id = .named("box") })).rect;
    const at: zui.geometry.Point = .{ .x = box.x + box.w / 2, .y = box.y + box.h / 2 };
    const timeline: zui.geometry.Point = .{ .x = at.x, .y = box.y - 60 };

    // Text goes in at the pointer, and the field has the focus after.
    try w.act(&.{.{ .drag_over = .{ .position = at, .offer = .text } }});
    try w.act(&.{.{ .drop = .{ .position = at, .offer = .text, .bytes = "see " } }});
    try std.testing.expectEqualStrings("see ", draft.bytes.items);
    try w.act(&.{.{ .drop = .{ .position = at, .offer = .text, .bytes = "https://example.org/" } }});
    try std.testing.expectEqualStrings("see https://example.org/", draft.bytes.items);
    try w.typeText("!");
    try std.testing.expectEqualStrings("see https://example.org/!", draft.bytes.items);
    const field = (try w.find(proof.draft())).rect;
    try w.act(&.{.{ .drop = .{ .position = .{ .x = field.x + 2, .y = at.y }, .offer = .text, .bytes = "now " } }});
    try std.testing.expectEqualStrings("now see https://example.org/!", draft.bytes.items);
    // The timeline takes no drop.
    try w.act(&.{.{ .drop = .{ .position = timeline, .offer = .text, .bytes = "lost" } }});
    try std.testing.expectEqualStrings("now see https://example.org/!", draft.bytes.items);

    // Files wait for the dialog, which names them. Escape drops them.
    const paths = "/tmp/a note.txt\x00/tmp/2.png\x00/tmp/3\x00/tmp/4\x00/tmp/5\x00/tmp/6\x00/tmp/7\x00/tmp/8\x00";
    try w.act(&.{.{ .drag_over = .{ .position = at, .offer = .files } }});
    try w.act(&.{.{ .drop = .{ .position = at, .offer = .files, .bytes = paths } }});
    try std.testing.expectEqual(0, proof.model.uploads.items.len);
    for ([_][]const u8{ "Send 8 files", "To Ines Duarte", "a note.txt", "2.png", "and 2 more" }) |words| try w.expectText(words);
    try proof.expectCardFits();
    try w.key("escape");
    try std.testing.expectEqual(null, proof.state.pasted);

    // Send has the focus, so Enter sends, and the program takes the paths.
    try w.act(&.{.{ .drop = .{ .position = at, .offer = .files, .bytes = "/tmp/a note.txt\x00" } }});
    try w.expectText("Send a file");
    try proof.wait(16);
    try w.key("enter");
    const taken = proof.state.takeConfirmedPaste().?;
    defer std.testing.allocator.free(taken.bytes);
    try std.testing.expectEqual(r.key, taken.room);
    try std.testing.expectEqualStrings("/tmp/a note.txt", taken.files().?.first());
    try std.testing.expectEqualStrings("now see https://example.org/!", draft.bytes.items);
}

test "a picture pasted into the composer asks before it goes, and Ctrl+Shift+V pastes text where the clipboard has it" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!ines:example.org").?;
    try proof.state.show(r);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);
    const png = try zui.image.encodePng(std.testing.allocator, 1, 1, &.{ 200, 40, 40, 255 });
    defer std.testing.allocator.free(png);

    // Ctrl+V takes a picture, which waits for the dialog. Escape drops it.
    try w.key("ctrl+v");
    try w.act(&.{.{ .paste = .{ .selection = .clipboard, .text = png, .content = .png } }});
    try std.testing.expectEqualSlices(u8, png, proof.state.pasted.?.bytes);
    try w.expectText("Send a picture");
    try w.expectText("To Ines Duarte");
    try proof.expectCardFits();
    try w.key("escape");
    try std.testing.expectEqual(null, proof.state.pasted);

    // Send has the focus, so Enter sends, and the program takes it.
    try w.key("ctrl+v");
    try w.act(&.{.{ .paste = .{ .selection = .clipboard, .text = png, .content = .png } }});
    try proof.wait(16);
    try w.key("enter");
    const taken = proof.state.takeConfirmedPaste().?;
    defer std.testing.allocator.free(taken.bytes);
    try std.testing.expectEqual(r.key, taken.room);
    try std.testing.expectEqualStrings("Pasted picture.png", taken.name());
    try proof.wait(16);

    // Ctrl+Shift+V takes a picture copied with no text, as Ctrl+V does.
    try w.key("ctrl+shift+v");
    try pasteFromClipboard(w, .initOne(.png), png, "");
    try std.testing.expectEqualSlices(u8, png, proof.state.pasted.?.bytes);
    try w.key("escape");
    try std.testing.expectEqual(null, proof.state.pasted);

    // Where the clipboard has text beside a picture, it takes the text
    // alone into the draft.
    try w.key("ctrl+shift+v");
    try pasteFromClipboard(w, .init(.{ .png = true, .text = true }), png, "plain words");
    try std.testing.expectEqual(null, proof.state.pasted);
    try std.testing.expectEqualStrings("plain words", proof.state.draft.text.bytes.items);
}

test "a colon and a name offer custom emoticons, which the keys pick, and the message shows the picture" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.open();
    const w = proof.driver;
    const r = proof.model.roomById("!wayland:example.org").?;
    try proof.switchTo(r);
    try proof.wait(16);
    const draft = &proof.state.draft.text;
    const before = r.items.items.len;

    // Down goes past the account's cat to the room's, and the list says
    // which pack each is of.
    try w.typeText("so :ca");
    try w.expectText(":cat_black:");
    const list = (try w.find(.{ .id = .named("emoticons") })).rect;
    try std.testing.expect(list.y + list.h <= (try w.find(proof.draft())).rect.y);
    try w.key("down");
    try w.key("down");
    try w.key("down");
    try w.key("enter");
    try std.testing.expectEqualStrings("so :cat: ", draft.bytes.items);
    try w.expectNoText(":cat_black:");
    try std.testing.expect(try w.isFocused(proof.draft()));

    // The account's cat has the same shortcode, so the draft names its
    // pack. Up from the first goes to the last, and Tab picks as Enter does.
    try w.typeText(":cat");
    try w.key("down");
    try w.key("up");
    try w.key("tab");
    try std.testing.expectEqualStrings("so :cat: :cat/cats: ", draft.bytes.items);

    // Escape closes the list and leaves the reply, which the next drops.
    proof.state.draft.reply_to = r.items.items[0].event_id;
    try w.typeText(":mo");
    try w.expectText(":mountains:");
    try w.key("escape");
    try w.expectNoText(":mountains:");
    try std.testing.expect(proof.state.draft.reply_to != null);
    try w.key("escape");
    try std.testing.expectEqual(null, proof.state.draft.reply_to);

    // Enter sends again, with a picture for each name picked and none for
    // the one that was only typed.
    try w.key("enter");
    try std.testing.expectEqual(before + 1, r.items.items.len);
    const sent = r.items.items[before].content.text;
    try std.testing.expectEqualStrings("so :cat: :cat/cats: :mo", sent.body);
    try std.testing.expectEqual(2, sent.formatted.?.images.len);
    try std.testing.expectEqualStrings("mxc://example.org/gray_cat", sent.formatted.?.images[0].source);
    try std.testing.expectEqualStrings("mxc://example.org/cat", sent.formatted.?.images[1].source);

    // An edit finds both again.
    try proof.state.startEdit(r.items.items[before].event_id, sent);
    w.window.invalidate();
    try w.settle();
    try w.typeText("!");
    try w.key("enter");
    const edited = r.items.items[before].content.text;
    try std.testing.expectEqualStrings("so :cat: :cat/cats: :mo!", edited.body);
    try std.testing.expectEqual(2, edited.formatted.?.images.len);
}

test "the emoticon tool opens every emoticon, a click picks one, and a press outside closes the list" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.open();
    const w = proof.driver;
    const r = proof.model.roomById("!wayland:example.org").?;
    var images: [40]Model.Pack.Image = undefined;
    var names: [images.len][8]u8 = undefined;
    for (&images, &names, 0..) |*image, *name, i| image.* = .{ .shortcode = try std.mem.print(name, "many_{d:0>2}", .{i}), .source = "mxc://example.org/cat" };
    try proof.model.setRoomPacks(r, &.{.{ .place = .{ .room_id = r.id }, .name = "Many", .images = &images }});
    try proof.switchTo(r);
    try proof.wait(16);

    const tool: zui.testing.Harness.Target = .{ .id = .named("emoticons-tool") };
    try w.click(tool);
    try std.testing.expect(try w.isFocused(proof.draft()));
    try w.expectText(":cat_gray:");
    // Only the rows near those that show are declared.
    try w.expectNoText(":many_39:");
    try w.key("up");
    try w.expectText(":many_39:");
    const last = (try w.find(.{ .id = .index(42), .in = .named("rows") })).rect;
    const rows = (try w.find(.{ .id = .named("rows"), .in = .named("emoticons") })).rect;
    try std.testing.expect(last.y >= rows.y and last.y + last.h <= rows.y + rows.h);

    // What is typed narrows the list, from its top.
    try w.typeText("many_1");
    try w.expectNoText(":cat_gray:");
    try w.click(.{ .id = .index(2), .in = .named("rows") });
    try std.testing.expectEqualStrings(":many_12: ", proof.state.draft.text.bytes.items);
    try std.testing.expect(try w.isFocused(proof.draft()));
    try w.expectNoText(":many_13:");

    // The tool closes the list it opened, and so does a press elsewhere.
    try w.click(tool);
    try w.expectText(":cat_gray:");
    try w.click(tool);
    try w.expectNoText(":cat_gray:");
    try w.click(tool);
    try w.click(.{ .id = .named("header") });
    try w.expectNoText(":cat_gray:");

    // A room with no pack, for an account with none, has no tool.
    try proof.model.setPacks(&.{});
    try proof.model.setRoomPacks(r, &.{});
    w.window.invalidate();
    try w.settle();
    try std.testing.expectError(error.TargetNotFound, w.find(tool));
}

test "the sticker tool opens the stickers, which a click or the keys send, as a reply where there is one" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.open();
    const w = proof.driver;
    const r = proof.model.roomById("!wayland:example.org").?;
    try proof.switchTo(r);
    try proof.wait(16);
    const before = r.items.items.len;
    const tool: zui.testing.Harness.Target = .{ .id = .named("stickers-tool") };
    const picker: zui.testing.Harness.Target = .{ .id = .named("stickers") };
    const draft = proof.draft();

    // Enter sends nothing before a sticker is chosen, and Escape goes back
    // to the draft, whose words and reply stay.
    try w.typeText("wait");
    proof.state.draft.reply_to = r.items.items[0].event_id;
    try w.click(tool);
    try std.testing.expect(try w.isFocused(.{ .id = .named("find") }));
    try w.expectText("Cats");
    const box = (try w.find(picker)).rect;
    try std.testing.expect(box.y + box.h <= (try w.find(tool)).rect.y);
    try w.key("enter");
    try std.testing.expectEqual(before, r.items.items.len);
    try w.key("escape");
    try proof.wait(16);
    try std.testing.expectError(error.TargetNotFound, w.find(picker));
    try std.testing.expect(try w.isFocused(draft));
    try std.testing.expect(proof.state.draft.reply_to != null);

    // A click sends the last of the big cats at once, and the draft waits.
    try w.click(tool);
    try w.click(.{ .id = .index(7), .in = picker.id });
    try proof.wait(16);
    try std.testing.expectEqual(before + 1, r.items.items.len);
    const first = r.items.items[before];
    try std.testing.expectEqualStrings("a big cat at midnight", first.content.sticker.body);
    try std.testing.expectEqualStrings(r.items.items[0].event_id, first.reply_to.?);
    try std.testing.expectEqual(null, proof.state.draft.reply_to);
    try std.testing.expectEqualStrings("wait", proof.state.draft.text.bytes.items);
    try std.testing.expectError(error.TargetNotFound, w.find(picker));
    try std.testing.expect(try w.isFocused(draft));

    // A name finds one of the big cats, and the keys go on from it.
    try w.click(tool);
    try w.typeText("big");
    try w.expectText("Big cats");
    try w.expectNoText("Cats");
    try w.key("down");
    try w.key("up");
    try w.key("right");
    try w.key("enter");
    try proof.wait(16);
    try std.testing.expectEqualStrings("a big white cat", r.items.items[before + 1].content.sticker.body);
    try std.testing.expectEqual(null, r.items.items[before + 1].reply_to);

    // However long their names, a pack and a sticker whose picture does not
    // come stay inside the picker, four to a row. Nothing fetches here, so
    // no picture comes.
    const wordy: Model.Pack.Image = .{ .shortcode = "wordy", .source = "", .body = "a description that is much longer than the sticker is wide" };
    try proof.model.setRoomPacks(r, &.{.{ .place = .{ .room_id = r.id }, .name = "A pack whose name is a good deal longer than the picker is wide", .images = &@as([9]Model.Pack.Image, @splat(wordy)) }});
    w.window.invalidate();
    try w.settle();
    try w.click(tool);
    try w.typeText("wordy");
    const outer = (try w.find(picker)).rect;
    const cell = (try w.find(.{ .id = .index(7), .in = picker.id })).rect;
    try std.testing.expect(cell.x + cell.w <= outer.x + outer.w);
    try std.testing.expectApproxEqAbs((try w.find(.{ .id = .index(8), .in = picker.id })).rect.w, cell.w, 1);
    try w.key("escape");
    try proof.wait(16);

    // No name matches, and a press outside closes it.
    try w.click(tool);
    try w.typeText("zebra");
    try w.expectText("No sticker has that name.");
    try w.key("enter");
    try w.click(.{ .id = .named("header") });
    try std.testing.expectError(error.TargetNotFound, w.find(picker));
    try std.testing.expectEqual(before + 2, r.items.items.len);

    // An edit sends no sticker, nor may one who lacks the power level.
    try proof.state.startEdit(r.items.items[0].event_id, r.items.items[0].content.text);
    w.window.invalidate();
    try w.settle();
    try std.testing.expectError(error.TargetNotFound, w.find(tool));
    try proof.state.cancelDraft(r);
    r.allowed.send_sticker = false;
    r.touch();
    w.window.invalidate();
    try w.settle();
    try std.testing.expectError(error.TargetNotFound, w.find(tool));
    _ = try w.find(.{ .id = .named("emoticons-tool") });
}

test "a video goes over the whole window in fullscreen and back to its message, the same player throughout" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!ines:example.org").?;
    _ = try r.append(proof.model.arena(), .{
        .serial = 0,
        .event_id = "$film",
        .sender = "@ines:example.org",
        .ts = proof.now_ms,
        .content = .{ .video = .{ .source = .{ .url = "mxc://example.org/film" }, .name = "film.mp4", .width = 1280, .height = 720, .duration_ms = 16_400 } },
    });
    try proof.state.show(r);
    try proof.open();
    const w = proof.driver;
    const asked = &w.window.core.shell.asked;

    // Before it plays: as large as its bounds let it be, at its own
    // proportions, with its length in a corner.
    const poster = (try w.find(.{ .id = .named("poster") })).rect;
    try std.testing.expectEqual([2]f32{ 480, 270 }, [2]f32{ poster.w, poster.h });
    try w.expectText("0:16");

    // A player that its message's view handed over, which a made one
    // stands in for, since the demo has no file to play.
    const player = try zui.video.Player.createMade(std.testing.allocator, std.testing.io, .{ .width = 1280, .height = 720, .count = 400 });
    proof.state.watch(.{ .room = r.key, .event_id = "$film", .player = player, .held = null });
    w.window.invalidate();
    try proof.wait(16);
    try std.testing.expectEqual(true, asked.fullscreen);
    _ = try w.find(.{ .id = zui.video.controls.ids.fullscreen, .in = .named("stage") });
    try w.expectText("Playing in fullscreen");

    // Escape leaves, and the message's view takes the player back and
    // shows it with its controls.
    try w.key("escape");
    try proof.wait(16);
    try std.testing.expectEqual(false, asked.fullscreen);
    try std.testing.expectEqual(null, proof.state.watching);
    try w.expectNoText("Playing in fullscreen");
    const frame = (try w.find(.{ .id = .named("frame") })).rect;
    try std.testing.expectEqual([2]f32{ 480, 270 }, [2]f32{ frame.w, frame.h });

    // The fullscreen part of its controls hands the same player to the
    // theater again, and the theater's brings it back.
    try w.click(.{ .id = zui.video.controls.ids.fullscreen, .in = .named("frame") });
    try proof.wait(16);
    try std.testing.expectEqual(player, proof.state.watching.?.player);
    try std.testing.expectEqual(true, asked.fullscreen);
    try w.click(.{ .id = zui.video.controls.ids.fullscreen, .in = .named("stage") });
    try proof.wait(16);
    try std.testing.expectEqual(false, asked.fullscreen);
    try std.testing.expectEqual(null, proof.state.watching);
    _ = try w.find(.{ .id = .named("frame") });

    // F does the same from a part that has the focus, and from the theater,
    // whose player takes the focus as it opens. The part has the focus again
    // once it closed.
    const part: zui.testing.Harness.Target = .{ .id = zui.video.controls.ids.play, .in = .named("frame") };
    try w.click(part);
    try w.key("f");
    try proof.wait(16);
    try std.testing.expectEqual(player, proof.state.watching.?.player);
    try std.testing.expectEqual(true, asked.fullscreen);
    try w.key("f");
    try proof.wait(16);
    try std.testing.expectEqual(false, asked.fullscreen);
    try std.testing.expectEqual(null, proof.state.watching);
    try std.testing.expect(try w.isFocused(part));
}

test "a video and a sound take the keys from the button that played them, and leave the focus where the user took it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Cache = @import("../media.zig").Cache;
    const Target = zui.testing.Harness.Target;
    const ids = zui.video.controls.ids;
    const play: Target = .{ .id = .named("play") };
    const again: Target = .{ .id = .named("again") };
    const Course = enum { clicked, entered, retried, clicked_beside, moved_on };

    for ([_]std.meta.Tag(Room.Content){ .video, .audio }) |kind| for (std.enums.values(Course)) |course| {
        // A sound has nothing beside its button that plays it.
        if (kind == .audio and course == .clicked_beside) continue;
        errdefer std.debug.print("{t}, {t}\n", .{ kind, course });
        var cache: Cache = .init(gpa, io, .{});
        defer cache.deinit();
        var wake: zui.input.Wake = .init(ignore);
        var proof: Proof = undefined;
        try proof.init(gpa);
        defer proof.deinit();
        try proof.source.signInNow(&proof.model, proof.now_ms);
        proof.model.media = &cache;
        proof.wake = &wake;
        const r = proof.model.roomById("!ines:example.org").?;
        _ = try r.append(proof.model.arena(), .{
            .serial = 0,
            .event_id = "$file",
            .sender = "@ines:example.org",
            .ts = proof.now_ms,
            .content = switch (kind) {
                .video => .{ .video = .{ .source = .{ .url = "mxc://example.org/file" }, .name = "file", .width = 640, .height = 360 } },
                .audio => .{ .audio = .{ .source = .{ .url = "mxc://example.org/file" }, .name = "file" } },
                else => unreachable,
            },
        });
        try proof.state.show(r);
        try proof.open();
        // The message field takes the focus as the room opens.
        try proof.wait(16);
        const w = proof.driver;
        const draft = proof.draft();

        switch (course) {
            .clicked, .retried, .moved_on => try w.click(play),
            .clicked_beside => {
                const poster = (try w.find(.{ .id = .named("poster") })).rect;
                try w.clickAt(.{ .id = .named("poster") }, .{ .x = poster.w - 12, .y = poster.h - 12 });
            },
            // A second Enter while the file comes opens no menu.
            .entered => {
                try w.focus(play);
                try w.key("enter");
                try w.key("enter");
                try w.expectNoText("Copy the text");
            },
        }
        var entry = try playOf(&cache);
        if (course == .retried) {
            cache.finish(entry, .failed);
            try proof.deliver();
            try w.click(again);
            entry = try playOf(&cache);
        }
        if (course == .moved_on) {
            try w.click(draft);
            try w.typeText("one");
        }
        cache.finish(entry, .{ .bytes = try silence(gpa, 10) });
        try proof.deliver();

        const player: Target = switch (kind) {
            .video => .{ .id = ids.player, .in = .named("frame") },
            .audio => .{ .id = ids.play, .in = .named("file-card") },
            else => unreachable,
        };
        try w.enableAccessibility();
        const pause: zui.testing.Harness.Accessible = .{ .role = .button, .name = "Pause" };
        _ = try w.findAccessible(pause);
        // Only a video goes to the theater.
        if (kind == .audio) try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = ids.fullscreen }));
        if (course == .moved_on) {
            try std.testing.expect(try w.isFocused(draft));
            try w.key("space");
            _ = try w.findAccessible(pause);
            try std.testing.expectEqualStrings("one ", proof.state.draft.text.bytes.items);
        } else {
            try std.testing.expect(try w.isFocused(player));
            try w.key("space");
            try std.testing.expectError(error.TargetNotFound, w.findAccessible(pause));
        }
    };
}

/// Takes the next file to play that a view asked `cache` for. Every other
/// request before it fails.
fn playOf(cache: *@import("../media.zig").Cache) !*@import("../media.zig").Cache.Entry {
    while (true) {
        const entry = (try cache.next()).?;
        if (entry.request.want == .play) return entry;
        cache.finish(entry, .failed);
    }
}

/// A WAV file of `seconds` of silence, which the caller owns.
fn silence(gpa: std.mem.Allocator, seconds: u32) ![]u8 {
    const rate = 8000;
    const len = seconds * rate * 2;
    const bytes = try gpa.alloc(u8, 44 + len);
    @memset(bytes, 0);
    var header: std.Io.Writer = .fixed(bytes);
    header.writeAll("RIFF") catch unreachable;
    header.writeInt(u32, 36 + len, .little) catch unreachable;
    header.writeAll("WAVEfmt ") catch unreachable;
    header.writeInt(u32, 16, .little) catch unreachable;
    // PCM of one channel, 16 bits a sample.
    for ([_]u16{ 1, 1 }) |field| header.writeInt(u16, field, .little) catch unreachable;
    for ([_]u32{ rate, rate * 2 }) |field| header.writeInt(u32, field, .little) catch unreachable;
    for ([_]u16{ 2, 16 }) |field| header.writeInt(u16, field, .little) catch unreachable;
    header.writeAll("data") catch unreachable;
    header.writeInt(u32, len, .little) catch unreachable;
    return bytes;
}

fn ignore(_: *zui.input.Wake, _: std.Io) void {}

test "a portrait video shows whole in the timeline, with every corner of its box round" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!ines:example.org").?;
    _ = try r.append(proof.model.arena(), .{
        .serial = 0,
        .event_id = "$film",
        .sender = "@ines:example.org",
        .ts = proof.now_ms,
        .content = .{ .video = .{ .source = .{ .url = "mxc://example.org/film" }, .name = "film.mp4", .width = 1080, .height = 1920 } },
    });
    try proof.state.show(r);
    // The theater closed, so the message's view takes the player.
    const player = try zui.video.Player.createMade(std.testing.allocator, std.testing.io, .{ .width = 1080, .height = 1920, .count = 4 });
    proof.state.watch(.{ .room = r.key, .event_id = "$film", .player = player, .held = null });
    proof.state.closeTheater();
    try proof.open();
    const w = proof.driver;

    const frame = (try w.find(.{ .id = .named("frame") })).rect;
    const records = try w.records(std.testing.allocator);
    defer std.testing.allocator.free(records);
    const drawn = for (records) |record| {
        if (record.videoIndex() != null) break record;
    } else return error.TestExpectedVideo;
    // The box ends on whole pixels, and the video leaves a part of one.
    const cut = drawn.videoCut();
    try std.testing.expectEqual(frame, cut.box);
    try std.testing.expectEqual([4]f32{ 0, 0, 1, 1 }, cut.part);
    try std.testing.expectEqual(@as([4]u16, @splat(zui.scene.Record.fixed(12))), drawn.a);
}

test "a click opens the room's menu, whose last item asks before leaving" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!ines:example.org").?;
    try proof.state.show(r);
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
    try proof.state.show(r);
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
    try proof.state.show(proof.model.roomById("!zig:example.org").?);
    try proof.open();
    const w = proof.driver;

    // The picture stands partly above the top of the list at first. The
    // wheel brings it whole into view, where a click at its middle lands.
    try w.scroll(.{ .id = .named("messages") }, .{ .x = 0, .y = -200 });
    try proof.wait(500);
    const list = (try w.find(.{ .id = .named("messages") })).rect;
    try std.testing.expect((try w.find(.{ .id = .named("picture") })).rect.y >= list.y);

    try w.click(.{ .id = .named("picture") });
    try std.testing.expect(proof.state.viewing != null);
    const window: zui.geometry.Rect = .{ .x = 0, .y = 0, .w = 1120, .h = 740 };
    try std.testing.expectEqual(window, (try w.find(.{ .id = .named("backdrop") })).rect);
    // The panes keep their width under it.
    try std.testing.expectEqual(1120, (try w.find(.{ .id = .named("shell") })).rect.w);
    // A click on the dark edge, over the room list, closes it.
    try w.clickAt(.{ .id = .named("shell") }, .{ .x = 5, .y = 300 });
    try std.testing.expectEqual(null, proof.state.viewing);

    // It takes the focus the frame after it opens, so that Escape reaches
    // it, and gives it back to the picture, which Enter opens again.
    const picture: zui.testing.Harness.Target = .{ .id = .named("picture") };
    try w.click(picture);
    try proof.wait(16);
    try w.key("escape");
    try std.testing.expectEqual(null, proof.state.viewing);
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("backdrop") }));
    try std.testing.expect(try w.isFocused(picture));
    try w.key("enter");
    try std.testing.expect(proof.state.viewing != null);
}

test "Ctrl+K finds a room by its name, and Enter opens it" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.state.show(proof.model.roomById("!ines:example.org").?);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);

    // As in the window: the room's menu, closed with Escape, before the
    // search.
    try w.click(.{ .id = .named("room-menu") });
    try w.key("escape");
    try proof.wait(16);
    try w.key("ctrl+k");
    try w.typeText("zig");
    try w.expectText("Matching rooms");
    try w.key("enter");
    try std.testing.expectEqual(proof.model.roomById("!zig:example.org").?.key, proof.state.shown.?);
}

/// The change of a draft that the model has for the source, read from its
/// JSON into `arena`, or null for none.
fn takeDraft(proof: *Proof, arena: std.mem.Allocator) !?Model.Draft {
    const change = proof.model.takeDraft() orelse return null;
    const json = change.json orelse return .{};
    defer proof.model.gpa.free(json);
    return try .fromJson(arena, json);
}

test "typing asks for one save once it pauses, a move of the caret for another, and a message sent for none" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!zig:example.org").?;
    try proof.state.show(r);
    try proof.open();
    try proof.wait(16);
    const w = proof.driver;

    for ("tulips") |letter| {
        try w.typeText(&.{letter});
        try proof.wait(State.draft_rest_ms / 2);
        try std.testing.expectEqual(null, try takeDraft(&proof, arena));
    }
    try proof.wait(State.draft_rest_ms);
    try std.testing.expectEqualDeep(Model.Draft{ .text = "tulips", .caret = 6, .anchor = 6 }, (try takeDraft(&proof, arena)).?);
    try std.testing.expectEqual(null, proof.state.draft_due_ms);

    try w.key("shift+left");
    try proof.wait(0);
    try proof.wait(State.draft_rest_ms);
    try std.testing.expectEqualDeep(Model.Draft{ .text = "tulips", .caret = 5, .anchor = 6 }, (try takeDraft(&proof, arena)).?);

    // The message takes its draft along, whatever comes in the same frame.
    try w.key("end");
    try w.key("enter");
    try w.typeText("n");
    try proof.wait(0);
    try std.testing.expectEqualStrings("n", (try takeDraft(&proof, arena)).?.text);
    try w.key("backspace");
    try proof.wait(0);
    try proof.wait(State.draft_rest_ms);
    try std.testing.expect((try takeDraft(&proof, arena)).?.isEmpty());
}

test "the composer shows what the last run left, and says what became of the message it edits" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const zig = proof.model.roomById("!zig:example.org").?;
    const ines = proof.model.roomById("!ines:example.org").?;
    const mine = for (zig.items.items) |item| {
        if (item.isText() and std.mem.eql(u8, item.sender, proof.model.userId())) break item.event_id;
    } else unreachable;
    zig.draft = .{ .text = "mended", .caret = 3, .anchor = 3, .editing = mine };
    ines.draft = .{ .text = "so late", .caret = 7, .anchor = 7, .reply_to = "$long-ago" };
    try proof.state.show(zig);
    try proof.open();
    try proof.wait(16);
    const w = proof.driver;
    try w.expectText("Editing your message");
    try w.typeText("!");
    try std.testing.expectEqualStrings("men!ded", proof.state.draft.text.bytes.items);

    // The message goes, and the words stay an edit until the user says so.
    zig.redact(zig.findItem(mine).?);
    proof.model.touch();
    w.window.invalidate();
    try proof.wait(16);
    try w.expectText("The message you were editing was deleted");
    try w.key("enter");
    try std.testing.expectEqualStrings("men!ded", proof.state.draft.text.bytes.items);
    try std.testing.expectEqual(0, proof.model.requests.items.len);
    try w.key("escape");
    try std.testing.expectEqualStrings("men!ded", proof.state.draft.text.bytes.items);
    try std.testing.expectEqual(null, proof.state.draft.editing);

    try proof.switchTo(ines);
    try w.expectText("Replying to a message not loaded");
    try std.testing.expectEqualStrings("so late", proof.state.draft.text.bytes.items);
    try proof.wait(16);
    try std.testing.expect(try w.isFocused(proof.draft()));
    try w.key("enter");
    try std.testing.expectEqualStrings("$long-ago", ines.latest().?.reply_to.?);
    try std.testing.expectEqual(null, ines.draft);
}

test "what is typed right after a key or a click that moves the focus goes where the focus goes" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!zig:example.org").?;
    try proof.state.show(r);
    try proof.open();
    try proof.wait(16);
    const w = proof.driver;
    try std.testing.expect(try w.isFocused(proof.draft()));

    // The letter comes before the window draws another frame.
    const pressed = zui.input.keymap(.{ .{ "ctrl+k", keys.actions.find_room }, .{ "i", keys.actions.find_room } });
    try w.act(&.{
        .{ .key = .{ .keystroke = pressed[0].keystroke, .pressed = true, .repeat = false } },
        .{ .key = .{ .keystroke = pressed[1].keystroke, .pressed = true, .repeat = false } },
        .{ .text = .init("i") },
    });
    try std.testing.expectEqualStrings("i", proof.state.filter.bytes.items);
    try std.testing.expectEqualStrings("", proof.state.draft.text.bytes.items);
    try w.typeText("nes");

    // The field of the room that Enter shows comes with the next frame.
    try w.key("enter");
    try std.testing.expectEqualStrings("!ines:example.org", proof.model.room(proof.state.shown.?).?.id);
    try std.testing.expect(try w.isFocused(proof.draft()));

    // Enter on the room that shows already goes back to its field.
    try w.key("ctrl+k");
    try std.testing.expect(!try w.isFocused(proof.draft()));
    try w.key("enter");
    try std.testing.expect(try w.isFocused(proof.draft()));

    try w.click(.{ .id = .named("stickers-tool") });
    try std.testing.expect(!try w.isFocused(proof.draft()));
    try w.key("escape");
    try w.typeText("hello");
    try std.testing.expectEqualStrings("hello", proof.state.draft.text.bytes.items);
}

test "a dialog over a scrolled timeline takes the wheel and Tab, and Escape or a press outside closes it" {
    const Target = zui.testing.Harness.Target;
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.state.show(proof.model.roomById("!zig:example.org").?);
    proof.model.trust.setSecurity(.{ .has_identity = true, .is_verified = true, .holds_keys = true, .has_backup = true, .is_backing_up = true, .has_storage = true }, &.{});
    try proof.open();
    const w = proof.driver;
    const list: Target = .{ .id = .named("messages") };
    const start = try w.scrollOffset(list);
    try w.scroll(list, .{ .x = 0, .y = -400 });
    const scrolled = try w.scrollOffset(list);
    try std.testing.expect(scrolled.y != start.y);

    // The security page opens over the timeline, which a wheel no longer
    // reaches.
    const close: Target = .{ .id = .named("close"), .in = .named("card") };
    try w.click(.{ .id = .named("account") });
    try w.click(.{ .id = .named("security"), .in = .named("account-menu") });
    try w.expectText("Key backup");
    try w.scroll(list, .{ .x = 0, .y = -400 });
    try std.testing.expectEqual(scrolled, try w.scrollOffset(list));
    // Tab goes round the dialog's own elements, and never out of it.
    var is_round = false;
    for (0..12) |_| {
        try w.key("tab");
        try std.testing.expect(!try w.isFocused(.{ .id = .named("account") }));
        try std.testing.expect(!try w.isFocused(proof.draft()));
        if (try w.isFocused(close)) is_round = true;
    }
    try std.testing.expect(is_round);
    try w.key("escape");
    try std.testing.expectError(error.TargetNotFound, w.find(close));
    try std.testing.expectEqual(scrolled, try w.scrollOffset(list));

    // A press outside closes it, and reaches nothing under it.
    try w.click(.{ .id = .named("account") });
    try w.click(.{ .id = .named("security"), .in = .named("account-menu") });
    try w.click(.{ .id = .named("new-room") });
    try std.testing.expectError(error.TargetNotFound, w.find(close));
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("new-room-form") }));
    try std.testing.expectEqual(scrolled, try w.scrollOffset(list));
}

test "a dialog that an offer opens gives the focus back to the offer when it closes" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.state.show(proof.model.roomById("!security:example.org").?);
    proof.model.trust.setSecurity(.{ .has_identity = true, .has_storage = true }, &.{});
    try proof.open();
    // The message field takes the focus as the room opens.
    try proof.wait(16);
    const w = proof.driver;
    const offer: zui.testing.Harness.Target = .{ .id = .named("recovery-key") };
    try w.click(offer);
    try w.expectText("Enter your recovery key");
    try std.testing.expect(!try w.isFocused(offer));
    // The field takes the focus the frame after the step shows.
    const secret: zui.testing.Harness.Target = .{ .id = .named("secret"), .in = .named("card") };
    try proof.wait(16);
    try std.testing.expect(try w.isFocused(secret));
    // A step that the dialog moves to gives its field the focus too.
    try w.click(.{ .id = .named("back"), .in = .named("card") });
    try w.click(.{ .id = .named("use-recovery-key"), .in = .named("card") });
    try proof.wait(16);
    try std.testing.expect(try w.isFocused(secret));
    try w.key("escape");
    try std.testing.expectEqual(Model.Trust.Step.none, proof.model.trust.step);
    try w.expectNoText("Enter your recovery key");
    try std.testing.expect(try w.isFocused(offer));
    // Enter on the offer, under its message, opens the dialog again.
    try w.key("enter");
    try std.testing.expectEqual(Model.Trust.Step.recovery, proof.model.trust.step);
}

/// Meniscus's `--scrim` of the light scheme, rgb(36 49 64 / 30%), as the
/// renderer draws it.
const scrim: zui.geometry.Color = .{ .r = 36, .g = 49, .b = 64, .a = 77 };

/// Whether the last frame drew the scrim over the whole window, as a
/// dialog's `::backdrop` draws it.
fn isDimmed(w: *const zui.testing.Harness.Driver) !bool {
    const records = try w.records(std.testing.allocator);
    defer std.testing.allocator.free(records);
    const window: zui.geometry.Rect = .{ .w = 1120, .h = 740 };
    for (records) |record| {
        if (record.kind == .quad and std.meta.eql(record.rect, window) and std.meta.eql(record.color, scrim)) return true;
    }
    return false;
}

test "a dialog dims the whole window under it, whichever view declares it" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.state.show(proof.model.roomById("!security:example.org").?);
    proof.model.trust.setSecurity(.{ .has_identity = true, .has_storage = true }, &.{});
    try proof.open();
    const w = proof.driver;
    try std.testing.expect(!try isDimmed(w));

    try w.click(.{ .id = .named("recovery-key") });
    try w.expectText("Enter your recovery key");
    try std.testing.expect(try isDimmed(w));
    try w.key("escape");
    try std.testing.expect(!try isDimmed(w));

    try w.click(.{ .id = .named("account") });
    try w.click(.{ .id = .named("security"), .in = .named("account-menu") });
    try w.expectText("Key backup");
    try std.testing.expect(try isDimmed(w));
    try w.key("escape");
    try std.testing.expect(!try isDimmed(w));
}

test "Enter opens a message's menu, and presses the item that has the focus" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!zig:example.org").?;
    try proof.state.show(r);
    try proof.open();
    const w = proof.driver;

    // The newest message that is no change of membership, whose serial is
    // not the room's key (`Proof.messageTop`).
    var newest: u64 = 0;
    var i = r.items.items.len;
    while (i != 0) {
        i -= 1;
        const item = r.items.items[i];
        if (item.content != .membership and item.serial != @backingInt(r.key)) {
            newest = item.serial;
            break;
        }
    }
    try w.focus(.{ .id = .named("message"), .in = .index(newest) });
    try w.key("enter");
    const reply: zui.testing.Harness.Target = .{ .id = .named("reply"), .in = .named("menu") };
    _ = try w.find(reply);
    try w.focus(reply);
    try w.key("enter");
    try std.testing.expect(proof.state.draft.reply_to != null);
    try std.testing.expectError(error.TargetNotFound, w.find(reply));
    try std.testing.expect(try w.isFocused(proof.draft()));
}

test "a press of the right button on a picture or a reaction opens the menu of its message, and is no click on it" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!zig:example.org").?;
    try proof.state.show(r);
    try proof.open();
    const w = proof.driver;
    const reply: zui.testing.Harness.Target = .{ .id = .named("reply"), .in = .named("menu") };

    // The wheel brings the picture whole into view, as for a click on it.
    try w.scroll(.{ .id = .named("messages") }, .{ .x = 0, .y = -200 });
    try proof.wait(500);
    try w.clickWith(.{ .id = .named("picture") }, .right);
    _ = try w.find(reply);
    try std.testing.expectEqual(null, proof.state.viewing);
    try w.key("escape");
    try std.testing.expectError(error.TargetNotFound, w.find(reply));

    const at = for (r.items.items, 0..) |*item, i| {
        if (item.reactions.items.len == 2) break i;
    } else return error.TestUnexpectedResult;
    const given = r.items.items[at].reactions.items[0].senders.items.len;
    try w.clickWith(.{ .id = .index(0), .in = .index(r.items.items[at].serial) }, .right);
    _ = try w.find(reply);
    try std.testing.expectEqual(given, r.items.items[at].reactions.items[0].senders.items.len);
}

test "the menu of a message opens at the pointer inside the window, and at the message's bar from the keyboard" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!zig:example.org").?;
    try proof.state.show(r);
    const arena = proof.model.arena();
    var serials: [2]u64 = undefined;
    for (&serials, [_][]const u8{ "$above", "$below" }) |*serial, event_id| {
        const at = try r.append(arena, .{ .serial = 0, .event_id = event_id, .sender = "@ines:example.org", .ts = proof.now_ms, .content = .{ .text = .{ .body = "one\ntwo\nthree\nfour\nfive\nsix\nseven" } } });
        serial.* = r.items.items[at].serial;
    }
    try proof.open();
    const w = proof.driver;
    const view = w.window.core.scene.viewport;
    const above = (try w.find(.{ .id = .named("message"), .in = .index(serials[0]) })).rect;
    const below = (try w.find(.{ .id = .named("message"), .in = .index(serials[1]) })).rect;

    // On the message above, elsewhere on it, and on the one below, beside
    // the menu that is open, each press moves the menu to its point.
    try expectMenuAt(&proof, serials[0], .{ .x = above.x + 60, .y = above.y + 20 }, .right_and_down);
    try expectMenuAt(&proof, serials[0], .{ .x = above.x + 360, .y = above.y + 40 }, .right_and_down);
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("menu"), .in = .index(serials[1]) }));
    // Where it does not fit on one side of the pointer it takes the other.
    try expectMenuAt(&proof, serials[1], .{ .x = below.x + 60, .y = below.y + below.h - 6 }, .right_and_up);
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("menu"), .in = .index(serials[0]) }));
    try std.testing.expect(below.x + below.w > view.w - 100);
    try expectMenuAt(&proof, serials[1], .{ .x = below.x + below.w - 4, .y = below.y + below.h - 6 }, .left_and_up);
    try w.key("escape");
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("menu") }));

    // The keyboard has no pointer to follow.
    try w.focus(.{ .id = .named("message"), .in = .index(serials[0]) });
    try w.key("enter");
    const bar = (try w.find(.{ .id = .named("message-bar"), .in = .index(serials[0]) })).rect;
    const menu = (try w.find(.{ .id = .named("menu"), .in = .index(serials[0]) })).rect;
    try std.testing.expectEqual(bar.x + bar.w, menu.x + menu.w);
    try std.testing.expectEqual(bar.y + bar.h + 4, menu.y);
}

/// Presses the right button at `at` on the message `serial` and expects its
/// menu to start there, run to the sides that `runs` names, and have the
/// focus.
fn expectMenuAt(proof: *Proof, serial: u64, at: zui.geometry.Point, runs: enum { right_and_down, right_and_up, left_and_up }) !void {
    const w = proof.driver;
    try w.act(&.{
        .{ .pointer_move = at },
        .{ .pointer_button = .{ .position = at, .button = .right, .pressed = true } },
        .{ .pointer_button = .{ .position = at, .button = .right, .pressed = false } },
    });
    const menu = (try w.find(.{ .id = .named("menu"), .in = .index(serial) })).rect;
    try std.testing.expectApproxEqAbs(at.x, if (runs == .left_and_up) menu.x + menu.w else menu.x, 0.01);
    try std.testing.expectApproxEqAbs(at.y, if (runs == .right_and_down) menu.y else menu.y + menu.h, 0.01);
    try std.testing.expect(try w.isFocused(.{ .id = .index(0), .in = .named("quick-reactions") }));
}

test "what is left unsent in a room waits there, with its caret and the message it answers, until it is sent" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const zig = proof.model.roomById("!zig:example.org").?;
    const ines = proof.model.roomById("!ines:example.org").?;
    try proof.state.show(zig);
    try proof.open();
    const w = proof.driver;
    const draft = &proof.state.draft;
    const field = &draft.text.field;
    try proof.wait(16);
    try proof.state.replyTo(zig.items.items[0].event_id);
    try w.typeText("Hello there");
    for (0..5) |_| try w.key("left");
    try proof.source.serve(&proof.model, proof.now_ms);

    // The other room starts empty, and what is sent there leaves this one's.
    try proof.switchTo(ines);
    try proof.wait(16);
    try std.testing.expectEqualStrings("", draft.text.bytes.items);
    try std.testing.expectEqual(null, draft.reply_to);
    try w.typeText("Hi");
    try w.key("enter");
    try std.testing.expectEqualStrings("Hi", ines.latest().?.body().?);
    try std.testing.expectEqual(null, ines.latest().?.reply_to);
    try proof.source.serve(&proof.model, proof.now_ms);

    // Back in its room it goes on where the caret was, and coming back is
    // no typing.
    proof.state.showList();
    try proof.switchTo(zig);
    try proof.wait(16);
    for (proof.model.requests.items) |request| try std.testing.expect(request != .typing);
    try std.testing.expectEqualStrings("Hello there", draft.text.bytes.items);
    try std.testing.expectEqual(6, field.caret);
    try std.testing.expectEqualStrings(zig.items.items[0].event_id, draft.reply_to.?);
    try w.typeText("over ");
    try w.key("enter");
    try std.testing.expectEqualStrings("Hello over there", zig.latest().?.body().?);
    try std.testing.expectEqualStrings(zig.items.items[0].event_id, zig.latest().?.reply_to.?);

    // Sent, it is forgotten, and so is one that the user cleared.
    try proof.switchTo(ines);
    try proof.switchTo(zig);
    try proof.wait(16);
    try std.testing.expect(draft.reply_to == null and draft.text.bytes.items.len == 0);
    try w.typeText("Never mind");
    try w.key("ctrl+a");
    try w.key("delete");
    try proof.switchTo(ines);
    try std.testing.expectEqual(0, proof.state.drafts.count());
}

test "the message under the pointer shows its tools, and each does what it says" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!zig:example.org").?;
    try proof.state.show(r);
    const arena = proof.model.arena();
    var serials: [3]u64 = undefined;
    for (&serials, [_][]const u8{ "@ines:example.org", proof.model.userId(), proof.model.userId() }, [_][]const u8{ "$theirs", "$mine", "$continued" }) |*serial, sender, event_id| {
        const at = try r.append(arena, .{ .serial = 0, .event_id = event_id, .sender = sender, .ts = proof.now_ms, .content = .{ .text = .{ .body = "Words to copy" } } });
        serial.* = r.items.items[at].serial;
    }
    r.allowed = .{ .send = true, .react = true, .redact_own = true, .redact_other = false };
    try proof.open();
    const w = proof.driver;
    const theirs: zui.Tape.Id = .index(serials[0]);
    const mine: zui.Tape.Id = .index(serials[1]);
    const continued: zui.Tape.Id = .index(serials[2]);

    // The bar shows on the message under the pointer alone, and the pointer
    // can go to it over the message above, which it hides from there. The
    // bar of a message with a head stays clear of the one above.
    const tool: zui.testing.Harness.Target = .{ .id = Message.Action.copy.id(), .in = continued };
    const at = (try w.find(tool)).rect;
    const above = (try w.find(.{ .id = .named("message"), .in = mine })).rect;
    const corner: zui.geometry.Point = .{ .x = at.x + 4, .y = at.y + 2 };
    try std.testing.expect(corner.y < above.y + above.h);
    try w.moveTo(corner);
    try std.testing.expect(w.window.core.pointer.isOver((try w.find(.{ .id = .named("message"), .in = mine })).key));
    try w.hover(.{ .id = .named("message"), .in = continued });
    try w.moveTo(corner);
    try std.testing.expect(w.window.core.pointer.isOver((try w.find(tool)).key));

    const click = struct {
        fn click(driver: *zui.testing.Harness.Driver, message: zui.Tape.Id, action: Message.Action) !void {
            try driver.hover(.{ .id = .named("message"), .in = message });
            try driver.click(.{ .id = action.id(), .in = message });
        }
    }.click;

    try click(w, mine, .copy);
    try std.testing.expectEqualStrings("Words to copy", w.takeCopy(.clipboard) orelse "");

    try click(w, theirs, .reply);
    try std.testing.expectEqualStrings("$theirs", proof.state.draft.reply_to.?);

    // Someone else's message has no tool to edit it, nor one to delete it
    // where the room's power levels do not allow that.
    try w.hover(.{ .id = .named("message"), .in = theirs });
    for ([_]Message.Action{ .edit, .delete }) |action| {
        try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = action.id(), .in = theirs }));
    }

    try click(w, theirs, .react);
    const thumb: zui.testing.Harness.Target = .{ .id = .index(0), .in = .named("quick-reactions") };
    try w.click(thumb);
    try std.testing.expect(r.hasReaction(r.findItem("$theirs").?, Message.quick_reactions[0], proof.model.userId()));
    try std.testing.expectError(error.TargetNotFound, w.find(thumb));

    try click(w, mine, .edit);
    try std.testing.expectEqualStrings("$mine", proof.state.draft.editing.?);
    try click(w, mine, .delete);
    try w.expectText("Delete this message?");
}

test "the smallest window holds a message of any kind and its bar" {
    const Formatted = @import("../Formatted.zig");
    const long = "Donaudampfschifffahrtselektrizitaetenhauptbetriebswerkbauunterbeamtengesellschaft";
    const table = "<table><tr><th>Name</th><th>Second column</th><th>Third column</th></tr><tr><td>" ++ long ++ "</td><td>two</td><td>three</td></tr></table>";
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const arena = proof.model.arena();
    const r = proof.model.roomById("!hiking:example.org").?;
    const picture = r.items.items[r.items.items.len - 1].content;
    try proof.state.show(r);
    try proof.openSized(min_size);
    const w = proof.driver;
    const list = (try w.find(.{ .id = .named("messages") })).rect;

    for ([_]struct { zui.Tape.Id, Model.Room.Content }{
        .{ .named("picture"), picture },
        .{ .named("poster"), .{ .video = .{ .source = .{ .url = "mxc://example.org/a" }, .name = "wide.mp4", .size = 2048, .width = 1920, .height = 1080, .duration_ms = 65000 } } },
        .{ .named("file-card"), .{ .audio = .{ .source = .{ .url = "mxc://example.org/b" }, .name = long ++ ".opus", .size = 2048, .duration_ms = 65000 } } },
        .{ .named("file-card"), .{ .file = .{ .source = .{ .url = "mxc://example.org/c" }, .name = long ++ ".zip", .size = 2048 } } },
        .{ .index(0), .{ .text = .{ .body = long, .formatted = try Formatted.html.parse(arena, table) } } },
    }) |case| {
        const id, const content = case;
        const at = try r.append(arena, .{ .serial = 0, .event_id = "$held", .sender = "@ines:example.org", .ts = proof.now_ms, .content = content });
        w.window.invalidate();
        try proof.wait(16);
        const target: zui.testing.Harness.Target = .{ .id = id, .in = .index(r.items.items[at].serial) };
        try w.hover(.{ .id = .named("message"), .in = target.in });
        const bar = (try w.find(.{ .id = .named("message-bar"), .in = target.in })).rect;
        try std.testing.expect(bar.x >= list.x and bar.x + bar.w <= list.x + list.w);
        const held = (try w.find(target)).rect;
        try std.testing.expect(held.x + held.w <= list.x + list.w);
        try std.testing.expect(held.w > 0 and held.h > 0);
        if (content == .text) {
            try w.scroll(target, .{ .x = 5000 });
            try std.testing.expect((try w.scrollOffset(target)).x > 0);
        }
        // A picture and a video keep their proportions.
        const proportions: ?f32 = switch (content) {
            .image => |image| @as(f32, @floatFromInt(image.picture.width)) / @as(f32, @floatFromInt(image.picture.height)),
            .video => |video| @as(f32, @floatFromInt(video.width.?)) / @as(f32, @floatFromInt(video.height.?)),
            else => null,
        };
        if (proportions) |ratio| try std.testing.expectApproxEqRel(ratio, held.w / held.h, 0.02);
    }
}

test "the cells of a short row keep to the columns of their table" {
    const Formatted = @import("../Formatted.zig");
    const source =
        \\<table>
        \\<caption>Plan</caption>
        \\<thead>
        \\<tr><th>Part</th><th>Now</th><th>Next</th><th>Notes</th></tr>
        \\</thead>
        \\<tbody>
        \\<tr>
        \\<td>zui</td>
        \\<td>tables</td>
        \\</tr>
        \\<tr><td>Akroma</td></tr>
        \\</tbody>
        \\</table>
    ;
    for ([_]zui.geometry.Size{ .{ .w = 1120, .h = 740 }, min_size }) |size| {
        var proof: Proof = undefined;
        try proof.init(std.testing.allocator);
        defer proof.deinit();
        try proof.source.signInNow(&proof.model, proof.now_ms);
        const r = proof.model.roomById("!random:example.org").?;
        try proof.state.show(r);
        try proof.openSized(size);
        const formatted = try Formatted.html.parse(proof.model.arena(), source);
        _ = try r.append(proof.model.arena(), .{ .serial = 0, .event_id = "$table", .sender = "@ines:example.org", .ts = proof.now_ms, .content = .{ .text = .{ .body = source, .formatted = formatted } } });
        proof.driver.window.invalidate();
        try proof.wait(16);

        var columns: [4]zui.geometry.Rect = undefined;
        var column: usize = 0;
        var count: usize = 0;
        for (formatted.nodes, 0..) |node, index| switch (node.kind) {
            .row => column = 0,
            .cell, .header_cell => {
                const cell = (try proof.driver.find(.{ .id = .index(index), .in = .named("formatted") })).rect;
                if (count < columns.len) columns[column] = cell;
                try std.testing.expectApproxEqAbs(columns[column].x, cell.x, 0.01);
                try std.testing.expectApproxEqAbs(columns[column].w, cell.w, 0.01);
                column += 1;
                count += 1;
            },
            else => {},
        };
        try std.testing.expectEqual(7, count);
    }
}

test "a message runs from the side its first letter sets, with its markers, bars and columns" {
    const Formatted = @import("../Formatted.zig");
    for ([_]struct { []const u8, ?[]const u8, bool }{
        .{ "Shalom: שלום.", null, false },
        .{ "שלום, Ines.", null, true },
        .{ "Shalom.", "<ul><li>Shalom.</li></ul>", false },
        .{ "שלום.", "<ul><li>שלום.</li></ul>", true },
        .{ "שלום.", "<ol><li><p>שלום.</p><ul><li>שלום.</li></ul></li></ol>", true },
        .{ "Shalom.", "<ul><li>Shalom.<ul><li>Shalom.</li></ul></li></ul>", false },
        .{ "שלום.", "<h3><b>שלום</b>.</h3>", true },
        .{ "שלום.", "<blockquote>שלום.</blockquote>", true },
        .{ "שלום.", "<table><tr><td>שלום.</td><td></td><td></td><td></td></tr></table>", true },
    }) |case| {
        const source, const html, const is_right_to_left = case;
        var proof: Proof = undefined;
        try proof.init(std.testing.allocator);
        defer proof.deinit();
        try proof.source.signInNow(&proof.model, proof.now_ms);
        const r = proof.model.roomById("!random:example.org").?;
        try proof.state.show(r);
        try proof.open();
        const formatted: ?Formatted = if (html) |tree| try Formatted.html.parse(proof.model.arena(), tree) else null;
        // The second message goes on from the first, so it has no head and
        // shows its words alone.
        _ = try r.append(proof.model.arena(), .{ .serial = 0, .event_id = "$first", .sender = "@ines:example.org", .ts = proof.now_ms, .content = .{ .text = .{ .body = "First." } } });
        _ = try r.append(proof.model.arena(), .{ .serial = 0, .event_id = "$words", .sender = "@ines:example.org", .ts = proof.now_ms, .content = .{ .text = .{ .body = source, .formatted = formatted } } });
        proof.driver.window.invalidate();
        try proof.wait(16);

        const message = (try proof.driver.find(.{ .id = .named("message"), .in = .index(r.items.items[r.items.items.len - 1].serial) })).rect;
        try expectSide(&proof, message, is_right_to_left);
    }
}

test "a message quoted over a reply and over its draft runs from the side its first letter sets" {
    for ([_]struct { []const u8, bool }{ .{ "Shalom: שלום.", false }, .{ "שלום, Ines.", true } }) |case| {
        const words, const is_right_to_left = case;
        var proof: Proof = undefined;
        try proof.init(std.testing.allocator);
        defer proof.deinit();
        try proof.source.signInNow(&proof.model, proof.now_ms);
        const r = proof.model.roomById("!random:example.org").?;
        try proof.state.show(r);
        try proof.open();
        _ = try r.append(proof.model.arena(), .{ .serial = 0, .event_id = "$first", .sender = "@ines:example.org", .ts = proof.now_ms, .content = .{ .text = .{ .body = words } } });
        _ = try r.append(proof.model.arena(), .{ .serial = 0, .event_id = "$reply", .sender = "@sam:example.org", .ts = proof.now_ms, .reply_to = "$first", .content = .{ .text = .{ .body = "Yes." } } });
        try proof.state.replyTo("$first");
        proof.driver.window.invalidate();
        try proof.wait(16);

        // The quoted words are under the name of who wrote them.
        var quoted = (try proof.driver.find(.{ .id = .named("quote"), .in = .index(r.items.items[r.items.items.len - 1].serial) })).rect;
        quoted.y += quoted.h / 2;
        quoted.h /= 2;
        try expectSide(&proof, quoted, is_right_to_left);
        // Over the draft, under what the draft does and the name.
        var banner = (try proof.driver.find(.{ .id = .named("banner") })).rect;
        banner.y += banner.h * 2 / 3;
        banner.h /= 3;
        try expectSide(&proof, banner, is_right_to_left);
    }
}

test "a reply quotes what the message says after an edit and after a deletion" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!random:example.org").?;
    try proof.state.show(r);
    try proof.open();
    const first = try r.append(proof.model.arena(), .{ .serial = 0, .event_id = "$first", .sender = "@ines:example.org", .ts = proof.now_ms, .content = .{ .text = .{ .body = "Tea at four?" } } });
    _ = try r.append(proof.model.arena(), .{ .serial = 0, .event_id = "$reply", .sender = "@sam:example.org", .ts = proof.now_ms, .reply_to = "$first", .content = .{ .text = .{ .body = "Yes." } } });
    proof.driver.window.invalidate();
    try proof.wait(16);
    const w = proof.driver;
    try w.expectText("Tea at four?");

    r.edit(first, "Tea at five?", null);
    proof.model.touch();
    w.window.invalidate();
    try proof.wait(16);
    try w.expectText("Tea at five?");
    try w.expectNoText("Tea at four?");

    r.redact(first);
    proof.model.touch();
    w.window.invalidate();
    try proof.wait(16);
    try w.expectNoText("Tea at five?");
}

test "the draft runs from the side its first letter sets" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.state.show(proof.model.roomById("!random:example.org").?);
    try proof.open();
    const w = proof.driver;
    const draft = proof.draft();
    try w.click(draft);

    try w.typeText("(3) ");
    try expectSide(&proof, (try w.find(draft)).rect, false);
    try w.typeText("שלום");
    try expectSide(&proof, (try w.find(draft)).rect, true);
    try w.key("shift+enter");
    try w.typeText("hi");
    try expectSide(&proof, (try w.find(draft)).rect, true);
    try w.key("ctrl+a");
    try w.typeText("Shalom: שלום");
    try expectSide(&proof, (try w.find(draft)).rect, false);
}

/// Expects glyphs in `area`, and all of them in its right half, or all in
/// its left half.
fn expectSide(proof: *Proof, area: zui.geometry.Rect, is_right: bool) !void {
    const records = try proof.driver.records(std.testing.allocator);
    defer std.testing.allocator.free(records);
    var count: usize = 0;
    for (records) |record| {
        const middle = record.rect.y + record.rect.h / 2;
        if (record.kind != .glyph or middle < area.y or middle >= area.y + area.h) continue;
        if (record.rect.x < area.x or record.rect.x >= area.x + area.w) continue;
        count += 1;
        try std.testing.expectEqual(is_right, record.rect.x > area.x + area.w / 2);
    }
    try std.testing.expect(count != 0);
}

test "the bar stands at the end of its message, clear of who read it and, over a head, of who read the one above" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const arena = proof.model.arena();
    const r = proof.model.roomById("!hiking:example.org").?;
    // A message with a head, and one that goes on from it.
    const first = try r.append(arena, .{ .serial = 0, .event_id = "$first", .sender = "@ines:example.org", .ts = proof.now_ms, .content = .{ .text = .{ .body = "First" } } });
    const second = try r.append(arena, .{ .serial = 0, .event_id = "$second", .sender = "@ines:example.org", .ts = proof.now_ms, .content = .{ .text = .{ .body = "Second" } } });
    try proof.state.show(r);
    try proof.open();
    const w = proof.driver;

    // The message under the pointer, and the one whose readers show.
    for ([_][2]usize{ .{ first, first - 1 }, .{ first, first }, .{ second, second } }) |case| {
        const under, const read = case;
        for (r.items.items) |*item| item.readers.clearRetainingCapacity();
        try r.items.items[read].readers.append(arena, "@sam:example.org");
        w.window.invalidate();
        try proof.wait(16);
        const row: zui.Tape.Id = .index(r.items.items[under].serial);
        try w.hover(.{ .id = .named("message"), .in = row });
        const message = (try w.find(.{ .id = .named("message"), .in = row })).rect;
        const bar = (try w.find(.{ .id = .named("message-bar"), .in = row })).rect;
        try std.testing.expectEqual(message.x + message.w - 6, bar.x + bar.w);
        const reader = (try w.find(.{ .id = .index(0), .in = .named("readers") })).rect;
        try std.testing.expect(bar.y >= reader.y + reader.h or bar.y + bar.h <= reader.y);
    }
}

test "no field grows with the text typed into it" {
    const expectHeld = struct {
        fn expectHeld(w: *zui.testing.Harness.Driver, field: zui.testing.Harness.Target) !void {
            try w.click(field);
            // The first letter brings the button that clears the filter.
            try w.typeText("w");
            const short = (try w.find(field)).rect;
            for (0..30) |_| try w.typeText("ide words w");
            const long = (try w.find(field)).rect;
            try std.testing.expectEqual(short.x, long.x);
            try std.testing.expectEqual(short.w, long.w);
        }
    }.expectHeld;

    for ([_]zui.geometry.Size{ .{ .w = 1120, .h = 740 }, .{ .w = 500, .h = 740 } }) |size| {
        var proof: Proof = undefined;
        try proof.init(std.testing.allocator);
        defer proof.deinit();
        try proof.openSized(size);
        const w = proof.driver;
        for ([_]zui.Tape.Id{ .named("homeserver"), .named("user"), .named("password") }) |id| try expectHeld(w, .{ .id = id });

        try proof.source.signInNow(&proof.model, proof.now_ms);
        w.window.invalidate();
        try proof.wait(16);
        try expectHeld(w, .{ .id = .named("filter") });
        try w.click(.{ .id = .named("new-room") });
        try proof.wait(16);
        try expectHeld(w, .{ .id = .named("field") });
        try w.key("escape");

        try proof.state.show(proof.model.roomById("!random:example.org").?);
        w.window.invalidate();
        try proof.wait(16);
        try expectHeld(w, proof.draft());
        try w.click(.{ .id = .named("stickers-tool") });
        try proof.wait(16);
        try expectHeld(w, .{ .id = .named("find") });
        try w.click(.{ .id = .named("packs"), .in = .named("stickers") });
        try w.click(.{ .id = .named("new-pack") });
        try proof.wait(16);
        try expectHeld(w, .{ .id = .named("name") });
        try w.click(.{ .id = .named("add") });
        try chooseFiles(w, "/tmp/crow.webp\x00");
        const crow: zui.Tape.Id = .index(proof.state.pack_editor.?.entries.items[0].serial);
        try expectHeld(w, .{ .id = .named("shortcode"), .in = crow });
        try expectHeld(w, .{ .id = .named("body"), .in = crow });
    }
}

test "the fields draw in the face of the text around them" {
    const expectOneFace = struct {
        fn expectOneFace(w: *const zui.testing.Harness.Driver) !void {
            const core = &w.window.core;
            const views = core.views.slice();
            var face: ?zui.text.Family = null;
            var count: usize = 0;
            for (views.items(.tape), views.items(.key), 0..) |*tape, key, index| {
                // A row whose view is gone waits on the free list.
                if (core.by_key.get(key) != @as(u32, @intCast(index))) continue;
                for (tape.texts.items) |shaped| {
                    try std.testing.expectEqual(face orelse shaped.font.family, shaped.font.family);
                    face = shaped.font.family;
                    count += 1;
                }
            }
            try std.testing.expect(count > 1);
        }
    }.expectOneFace;

    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.open();
    try expectOneFace(proof.driver);

    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.state.show(proof.model.roomById("!random:example.org").?);
    proof.driver.window.invalidate();
    try proof.wait(16);
    try expectOneFace(proof.driver);
}

test "the smallest window holds the tools of every room" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.openSized(min_size);
    const w = proof.driver;
    for (proof.model.rooms.items) |r| {
        if (r.membership == .invite) continue;
        try proof.state.show(r);
        w.window.invalidate();
        try proof.wait(16);
        const header = (try w.find(.{ .id = .named("header") })).rect;
        const tool = (try w.find(.{ .id = .named("room-menu"), .in = .named("header") })).rect;
        try std.testing.expect(tool.x + tool.w <= header.x + header.w - 23);
    }
}

test "the members take the place of the rooms where the window cannot hold all three" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!zig:example.org").?;
    try proof.state.show(r);
    try proof.openSized(.{ .w = 780, .h = 480 });
    const w = proof.driver;
    try std.testing.expect((try w.find(.{ .id = .named("room-list") })).rect.w == 320);

    try w.key("ctrl+i");
    try proof.wait(16);
    try std.testing.expect((try w.find(.{ .id = .named("room-list") })).rect.w == 0);
    const room = (try w.find(.{ .id = .named("header") })).rect;
    try std.testing.expect(room.w >= 480);
    try std.testing.expect((try w.find(.{ .id = .named("close") })).rect.x >= room.x + room.w);
    const tool = (try w.find(.{ .id = .named("room-menu"), .in = .named("header") })).rect;
    try std.testing.expect(tool.x + tool.w <= room.x + room.w);

    // The key that finds a room brings the list back, beside the room.
    try w.key("ctrl+k");
    try std.testing.expect((try w.find(.{ .id = .named("room-list") })).rect.w == 320);
    try std.testing.expectEqual(780 - 320, (try w.find(.{ .id = .named("header") })).rect.w);
    try std.testing.expect(try w.isFocused(.{ .id = .named("filter") }));
}

test "the key that finds a room shows the list in a narrow window" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.state.show(proof.model.roomById("!zig:example.org").?);
    proof.state.is_members_shown = true;
    try proof.openSized(min_size);
    const w = proof.driver;
    try w.key("ctrl+k");
    try std.testing.expect(try w.isFocused(.{ .id = .named("filter") }));
    try std.testing.expect((try w.find(.{ .id = .named("room-list") })).rect.w == min_size.w);

    // The room that shows already comes back too.
    try w.typeText("Zig Club");
    try w.key("enter");
    try proof.wait(16);
    try w.click(.{ .id = .named("close") });
    try std.testing.expect((try w.find(.{ .id = .named("header") })).rect.w == min_size.w);
    try w.key("ctrl+k");
    try w.key("ctrl+a");

    // The room that Enter picks takes the list's place.
    try w.typeText("Meniscus");
    try w.key("enter");
    try std.testing.expectEqualStrings("!meniscus:example.org", proof.model.room(proof.state.shown.?).?.id);
    try std.testing.expect(try w.isFocused(proof.draft()));
}

/// The room of the tests of a selection, `count` rows of all that a message
/// says, from two people in turns.
fn addTalk(proof: *Proof, count: usize) !*Room {
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = try proof.model.addRoom(.{ .id = "!talk:example.org", .name = "Talk" });
    const arena = proof.model.arena();
    const day = std.time.ms_per_day;
    const tree = try @import("../Formatted.zig").html.parse(arena, "<p>a <b>bold</b> <span data-mx-spoiler>secret</span></p><ol><li>first</li><li>second <a href=\"https://ziglang.org\">Zig</a></li></ol><pre><code>one\ntwo</code></pre>");
    for (0..count) |i| {
        const event_id = try std.mem.concat(arena, u8, &.{ "$talk", &std.fmt.hex(@as(u16, @intCast(i))) });
        const words = try std.mem.concat(arena, u8, &.{ "words ", &std.fmt.hex(@as(u16, @intCast(i))), " see https://example.org/a now" });
        const at = try r.append(arena, .{
            .serial = 0,
            .event_id = event_id,
            .sender = if ((i / 3) % 2 == 0) "@ines:example.org" else "@omar:example.org",
            .ts = proof.now_ms - (if (i < count / 2) @as(i64, day) else 0) + @as(i64, @intCast(i)),
            .reply_to = if (i % 7 == 5) "$talk0100" else null,
            .content = switch (i % 5) {
                0, 1, 3 => .{ .text = .{ .body = words } },
                2 => .{ .text = .{ .body = "a bold secret", .formatted = tree } },
                else => .{ .file = .{ .name = "notes.txt", .source = .{ .url = "mxc://example.org/notes" }, .size = 1200, .caption = "read this" } },
            },
        });
        r.items.items[at].is_edited = i % 4 == 1;
        if (i % 3 == 0) try r.items.items[at].reactions.append(arena, .{ .key = "+1", .senders = .empty });
    }
    try proof.state.show(r);
    return r;
}

/// The box of what `Message` declares as `id` in the message at `index` of `r`.
fn partOf(w: *zui.testing.Harness.Driver, r: *const Room, index: usize, id: zui.Tape.Id) !zui.geometry.Rect {
    return (try w.find(.{ .id = id, .in = .index(r.items.items[index].serial) })).rect;
}

/// Presses the left button at `from`, moves it to `to` in two steps, and
/// lets it go.
fn dragBetween(w: *zui.testing.Harness.Driver, from: zui.geometry.Point, to: zui.geometry.Point) !void {
    try w.act(&.{
        .{ .pointer_move = from },
        .{ .pointer_button = .{ .position = from, .button = .left, .pressed = true } },
        .{ .pointer_move = .{ .x = (from.x + to.x) / 2, .y = (from.y + to.y) / 2 } },
        .{ .pointer_move = to },
        .{ .pointer_button = .{ .position = to, .button = .left, .pressed = false } },
    });
}

/// What the last copy put on the clipboard.
fn copied(w: *zui.testing.Harness.Driver) ![]const u8 {
    return w.takeCopy(.clipboard) orelse error.TestExpectedCopy;
}

/// What the rows of `r` from `first` to before `end` say in a selection.
fn wordsOf(proof: *Proof, w: *std.Io.Writer, r: *const Room, first: usize, end: usize) !void {
    for (first..end) |i| {
        if (i != first) try w.writeByte('\n');
        try Message.writeSelected(w, r, i, Timeline.layoutOf(r, i, proof.state.zone), proof.state.now_ms, proof.state.zone);
    }
}

test "a drag across messages selects who says what and what they say, and the copy key copies it" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    const r = try addTalk(&proof, 12);
    // Tall enough for every row, so that zui copies each as it shows.
    try proof.openSized(.{ .w = 1120, .h = 2400 });
    const w = proof.driver;
    const first = try partOf(w, r, 0, .named("message"));
    const last = try partOf(w, r, 11, .named("message"));
    try dragBetween(w, .{ .x = first.x + 1, .y = first.y + 1 }, .{ .x = last.x + last.w - 1, .y = last.y + last.h - 1 });
    try w.key("ctrl+c");
    var wanted: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer wanted.deinit();
    try wordsOf(&proof, &wanted.writer, r, 0, 12);
    // The day before the first message stands above its row.
    const above = std.mem.find(u8, wanted.written(), r.displayName(r.items.items[0].sender)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(wanted.written()[above..], try copied(w));
}

test "a copy has a tab between the cells of a row and the words of a picture in a line, drawn or not" {
    const Formatted = @import("../Formatted.zig");
    const source = "<p>Hi <img data-mx-emoticon src=\"mxc://x/y\" alt=\":wave:\" title=\":wave:\"> all</p><table><tr><th>Part</th><th>Now</th></tr><tr><td>zui</td><td>tables</td></tr></table>";
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    const r = try addTalk(&proof, 2);
    const formatted = try Formatted.html.parse(proof.model.arena(), source);
    _ = try r.append(proof.model.arena(), .{ .serial = 0, .event_id = "$table", .sender = "@ines:example.org", .ts = proof.now_ms, .content = .{ .text = .{ .body = source, .formatted = formatted } } });
    try proof.openSized(.{ .w = 1120, .h = 2400 });
    const w = proof.driver;
    const table = try partOf(w, r, 2, .named("message"));
    try dragBetween(w, .{ .x = table.x + 1, .y = table.y + 1 }, .{ .x = table.x + table.w - 1, .y = table.y + table.h - 1 });
    try w.key("ctrl+c");
    var wanted: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer wanted.deinit();
    try wordsOf(&proof, &wanted.writer, r, 2, 3);
    const drawn = try copied(w);
    try std.testing.expectStringEndsWith(drawn, "Hi :wave: all\nPart\tNow\nzui\ttables");
    try std.testing.expectStringEndsWith(wanted.written(), drawn);
}

test "a copy names the photos and stickers between messages, drawn or not, and no words that stand for a missing one" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    const r = try addTalk(&proof, 2);
    const arena = proof.model.arena();
    const shown: Room.Picture = .{ .bytes = try zui.image.encodePng(arena, 1, 1, &.{ 200, 40, 40, 255 }), .width = 60, .height = 40 };
    const missing: Room.Picture = .{ .width = 60, .height = 40 };
    const source: @import("../media.zig").Source = .{ .url = "mxc://example.org/a" };
    for ([_]Room.Content{
        .{ .image = .{ .caption = "at noon", .picture = shown, .file = .{ .name = "ridge.png", .source = source } } },
        .{ .image = .{ .picture = shown, .file = .{ .name = "crow.webp", .source = source } } },
        .{ .sticker = .{ .body = "a big cat", .picture = shown } },
        .{ .text = .{ .body = "after them" } },
        .{ .image = .{ .picture = missing, .file = .{ .name = "gone.png", .source = source } } },
        .{ .text = .{ .body = "the last" } },
    }, 0..) |content, i| {
        _ = try r.append(arena, .{ .serial = 0, .event_id = try arena.print("$photo{d}", .{i}), .sender = "@ines:example.org", .ts = proof.now_ms + @as(i64, @intCast(i)), .content = content });
    }
    try proof.openSized(.{ .w = 1120, .h = 2400 });
    const w = proof.driver;
    // The pictures are decoded on another thread.
    try proof.wait(500);
    // A selection starts in a text, as in Chrome, and runs over the photos.
    const first = try partOf(w, r, 1, .named("message"));
    const last = try partOf(w, r, 5, .named("message"));
    try dragBetween(w, .{ .x = first.x + 1, .y = first.y + 1 }, .{ .x = last.x + last.w - 1, .y = last.y + last.h - 1 });
    try w.key("ctrl+c");
    var wanted: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer wanted.deinit();
    try wordsOf(&proof, &wanted.writer, r, 1, 6);
    const drawn = try copied(w);
    try std.testing.expectStringEndsWith(drawn, "now\nridge.png\nat noon\ncrow.webp\na big cat\nafter them");
    try std.testing.expectStringEndsWith(wanted.written(), drawn);

    // A drag that ends on a photo selects it and opens nothing.
    const photo = try partOf(w, r, 3, .named("picture"));
    try dragBetween(w, .{ .x = last.x + last.w - 1, .y = last.y + last.h - 1 }, .{ .x = photo.x + 2, .y = photo.y + 20 });
    try w.key("ctrl+c");
    try std.testing.expectEqualStrings("crow.webp\na big cat\nafter them", try copied(w));
    try std.testing.expectEqual(null, proof.state.viewing);

    const end = try partOf(w, r, 7, .named("message"));
    try dragBetween(w, .{ .x = last.x + 1, .y = last.y + 1 }, .{ .x = end.x + end.w - 1, .y = end.y + end.h - 1 });
    try w.key("ctrl+c");
    try std.testing.expectEqualStrings("after them\nthe last", try copied(w));
}

test "a selection across more messages than the list declares copies them all" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    const r = try addTalk(&proof, 80);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);
    const last = try partOf(w, r, 79, .named("message"));
    const end: zui.geometry.Point = .{ .x = last.x + last.w - 1, .y = last.y + last.h - 1 };
    try dragBetween(w, .{ .x = end.x - 4, .y = end.y }, end);
    for (0..40) |_| try w.scroll(.{ .id = .named("messages") }, .{ .x = 0, .y = -400 });
    const first = try partOf(w, r, 0, .named("message"));
    const start: zui.geometry.Point = .{ .x = first.x + 1, .y = first.y + 1 };
    try w.setModifiers(.{ .shift = true });
    try w.act(&.{
        .{ .pointer_move = start },
        .{ .pointer_button = .{ .position = start, .button = .left, .pressed = true } },
        .{ .pointer_button = .{ .position = start, .button = .left, .pressed = false } },
    });
    try w.setModifiers(.{});
    try w.key("ctrl+c");
    var wanted: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer wanted.deinit();
    try wordsOf(&proof, &wanted.writer, r, 0, 80);
    const above = std.mem.find(u8, wanted.written(), r.displayName(r.items.items[0].sender)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(wanted.written()[above..], try copied(w));
}

test "a click on a message focuses it, and what the user types then goes into the draft" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    const r = try addTalk(&proof, 12);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);
    const at = try partOf(w, r, 11, .named("message"));
    const message: zui.testing.Harness.Target = .{ .id = .named("message"), .in = .index(r.items.items[11].serial) };
    try w.click(message);
    try std.testing.expect(try w.isFocused(message));
    try w.act(&.{.{ .pointer_move = .{ .x = at.x + 60, .y = at.y + 8 } }});
    try dragBetween(w, .{ .x = at.x + 60, .y = at.y + 8 }, .{ .x = at.x + 200, .y = at.y + 8 });
    try w.key("ctrl+c");
    try std.testing.expect((try copied(w)).len != 0);
    try w.typeText("h");
    try proof.wait(16);
    try std.testing.expect(try w.isFocused(proof.draft()));
    try w.typeText("i");
    try std.testing.expectEqualStrings("hi", proof.state.draft.text.bytes.items);

    // A paste goes there as well, and the one without formatting takes the
    // text where the clipboard holds a picture too.
    const offered: zui.desktop.Contents = .initMany(&.{ .png, .text });
    inline for ([_][]const u8{ "ctrl+v", "ctrl+shift+v" }, [_][]const u8{ " all", " of you" }, [_]zui.desktop.Contents{ .initOne(.text), offered }) |key, words, holds| {
        try w.click(message);
        try w.key(key);
        try std.testing.expect(try w.isFocused(proof.draft()));
        try pasteFromClipboard(w, holds, "", words);
    }
    try std.testing.expectEqualStrings("hi all of you", proof.state.draft.text.bytes.items);
}

test "a drag that begins on a link carries it and opens nothing, and a click opens it" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    const r = try addTalk(&proof, 4);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);
    // The first point along its first line where the pointer is over a link.
    const row = try partOf(w, r, 1, .named("message"));
    var at: zui.geometry.Point = .{ .x = row.x + 50, .y = row.y + 12 };
    while (at.x < row.x + 300) : (at.x += 4) {
        try w.moveTo(at);
        if (w.cursor() == .pointer) break;
    }
    at.x += 4;
    try dragBetween(w, at, .{ .x = at.x + 40, .y = at.y });
    try std.testing.expectEqual(0, w.window.core.exchange.asked.items.len);
    // A label with the address goes with the pointer until the drag ends.
    const label: zui.testing.Harness.Target = .{ .id = .named("drag-label") };
    try std.testing.expectError(error.TargetNotFound, w.find(label));
    try w.act(&.{
        .{ .pointer_button = .{ .position = at, .button = .left, .pressed = true } },
        .{ .pointer_move = .{ .x = at.x + 40, .y = at.y } },
    });
    const placed = (try w.find(label)).rect;
    try std.testing.expectEqual(at.x, placed.x);
    try std.testing.expect(placed.y > at.y);
    try w.act(&.{.{ .pointer_button = .{ .position = .{ .x = at.x + 40, .y = at.y }, .button = .left, .pressed = false } }});
    try std.testing.expectError(error.TargetNotFound, w.find(label));
    // On the composer it goes into the draft.
    const box = (try w.find(.{ .id = .named("box") })).rect;
    try dragBetween(w, at, .{ .x = box.x + 80, .y = box.y + box.h / 2 });
    try std.testing.expectEqualStrings("https://example.org/a", proof.state.draft.text.bytes.items);
    try w.act(&.{
        .{ .pointer_button = .{ .position = at, .button = .left, .pressed = true } },
        .{ .pointer_button = .{ .position = at, .button = .left, .pressed = false } },
    });
    try std.testing.expectEqualStrings("https://example.org/a", w.window.core.exchange.asked.items[0].request.link);
}

test "the menu of a message copies what is selected, which stays selected" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    const r = try addTalk(&proof, 12);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);
    const serial = r.items.items[8].serial;
    const rect = try partOf(w, r, 8, .named("message"));
    const at: zui.geometry.Point = .{ .x = rect.x + 60, .y = rect.y + 8 };
    try w.click(.{ .id = .named("message"), .in = .index(serial) });
    try expectMenuAt(&proof, serial, at, .right_and_down);
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("copy-selection") }));
    try w.key("escape");
    try dragBetween(w, at, .{ .x = at.x + 140, .y = at.y });
    try w.key("ctrl+c");
    const selected = try std.testing.allocator.dupe(u8, try copied(w));
    defer std.testing.allocator.free(selected);
    try expectMenuAt(&proof, serial, at, .right_and_down);
    try w.click(.{ .id = .named("copy-selection") });
    try std.testing.expectEqualStrings(selected, try copied(w));
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("menu") }));
    try w.key("ctrl+c");
    try std.testing.expectEqualStrings(selected, try copied(w));
}

test "a selection that is dragged up past the first message that shows stays in the timeline" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    const r = try addTalk(&proof, 80);
    try proof.open();
    const w = proof.driver;
    try proof.wait(16);
    const last = try partOf(w, r, 79, .named("message"));
    const list = (try w.find(.{ .id = .named("messages") })).rect;
    const from: zui.geometry.Point = .{ .x = last.x + last.w - 1, .y = last.y + last.h - 1 };
    const above: zui.geometry.Point = .{ .x = list.x + 90, .y = list.y - 30 };
    try w.act(&.{
        .{ .pointer_move = from },
        .{ .pointer_button = .{ .position = from, .button = .left, .pressed = true } },
        .{ .pointer_move = above },
    });
    // It scrolls while the pointer is held above the list.
    for (0..60) |_| try proof.wait(16);
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("message"), .in = .index(r.items.items[79].serial) }));
    try w.act(&.{.{ .pointer_button = .{ .position = above, .button = .left, .pressed = false } }});
    try w.key("ctrl+c");
    const text = try copied(w);
    var wanted: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer wanted.deinit();
    try wordsOf(&proof, &wanted.writer, r, 0, 80);
    // A run of rows that ends with the last, and not the name of the room
    // in the header above the list.
    try std.testing.expect(std.mem.endsWith(u8, wanted.written(), text[text.len - 200 ..]));
    try std.testing.expect(text.len < wanted.written().len);
    try std.testing.expect(std.mem.find(u8, text, "Talk") == null);
}

test "a selection stays on its messages when older ones come in front" {
    var proof: Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!zig:example.org").?;
    try proof.state.show(r);
    try proof.openSized(.{ .w = 1120, .h = 2400 });
    const w = proof.driver;
    try proof.wait(16);
    const count = r.items.items.len;
    const a = r.items.items[count - 9].serial;
    const b = r.items.items[count - 2].serial;
    const from = (try w.find(.{ .id = .named("message"), .in = .index(a) })).rect;
    const to = (try w.find(.{ .id = .named("message"), .in = .index(b) })).rect;
    try dragBetween(w, .{ .x = from.x + 1, .y = from.y + 1 }, .{ .x = to.x + to.w - 1, .y = to.y + to.h - 1 });
    try w.key("ctrl+c");
    const before = try std.testing.allocator.dupe(u8, try copied(w));
    defer std.testing.allocator.free(before);
    try w.scroll(.{ .id = .named("messages") }, .{ .x = 0, .y = -4000 });
    for (0..40) |_| try proof.wait(100);
    try std.testing.expect(r.items.items.len > count);
    try w.key("ctrl+c");
    try std.testing.expectEqualStrings(before, try copied(w));
}
