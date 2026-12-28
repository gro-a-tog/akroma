//! The trust dialog, a modal over the window while trust needs the user:
//! setting the account's security up, recovering it on a new device, and
//! the verification by emoji the user opened. Escape takes the step's way
//! out; the recovery key, which shows only once, has none.

const TrustPage = @This();

const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Class = zui.Tape.Class;
const Model = @import("../Model.zig");
const Trust = Model.Trust;
const State = @import("State.zig");
const look = @import("look.zig");
const verification = @import("verification.zig");

/// Whether the recovery key that shows went to the clipboard.
is_copied: bool = false,
/// The step the dialog showed last, so that a step that asks for a secret
/// gives its field the focus once, when it shows.
shown_step: ?Trust.Step = null,

pub const Props = struct {
    model: *Model,
    state: *State,
    revision: u64,
    state_revision: u64,
};

pub fn render(page_view: *TrustPage, ui: *Ui, props: Props) !void {
    const model = props.model;
    const state = props.state;
    const trust = &model.trust;
    const flow = trust.openFlow();
    // A body declares one root, and a dialog is two elements of the top
    // layer, its backdrop and itself, so they stand inside an empty root.
    const root = ui.open(.{});
    defer ui.close(root);
    const dialog = ui.openModal(.{
        .id = .named("card"),
        .width = .{ .fixed = 540 },
        .gap = 14,
        .classes = comptime &.{.named("trust-card")},
    }, .{
        .name = if (flow != null) "Verification" else titleOf(trust.step, state.is_passphrase),
        .is_alert = flow == null and trust.step == .sign_out,
    });
    defer ui.close(dialog.node);
    const is_cancelled = dialog.was_cancelled;

    if (flow) |f| return verification.render(ui, model, f, is_cancelled);
    if (trust.step != .recovery_key) page_view.is_copied = false;
    // The focus moves only in an event pass, which declares the step the
    // pass began with, so a step's field takes it the frame after the step
    // shows.
    if (ui.mode == .render and page_view.shown_step != trust.step) {
        page_view.shown_step = trust.step;
        if (trust.step == .password or trust.step == .recovery) ui.runNextFrame(focus_secret);
    }
    switch (trust.step) {
        .none, .setting_up => {
            look.text(ui, titleOf(.setting_up, false), look.classes.page_title, .{});
            look.text(ui, "Making the keys that keep your messages safe…", look.classes.secondary, wrap);
        },
        .password => try password(ui, trust, state, is_cancelled),
        .recovery_key => page_view.recoveryKey(ui, trust),
        .unverified => try unverified(ui, trust, is_cancelled),
        .recovery => try recovery(ui, trust, state, is_cancelled),
        .sign_out => try signOut(ui, trust, is_cancelled),
    }
}

/// The title of `step`, which its heading shows and a screen reader names
/// the dialog by.
fn titleOf(step: Trust.Step, is_passphrase: bool) []const u8 {
    return switch (step) {
        .none, .setting_up => "Setting up encryption",
        .password => "Confirm it is you",
        .recovery_key => "Save your recovery key",
        .unverified => "Verify this device",
        .recovery => if (is_passphrase) "Enter your passphrase" else "Enter your recovery key",
        .sign_out => "Keep your keys before you sign out",
    };
}

const wrap: zui.style.Text = .{ .width = .fill, .wrap = .words };

/// The timer that gives the field of a secret the focus.
const focus_secret: zui.Tape.Id = .named("focus-secret");

/// The server asks for the password before it takes the account's new
/// cross-signing keys.
fn password(ui: *Ui, trust: *Trust, state: *State, is_cancelled: bool) !void {
    heading(ui, icons.key_round, titleOf(.password, false));
    look.text(ui, "Your homeserver asks for your password once more before it keeps the keys that prove your devices are yours.", look.classes.secondary, wrap);
    const field = secretField(ui, state, "Password", trust.failure == .refused);
    if (ui.isDue(focus_secret)) ui.focus(field.node);
    failure(ui, trust);
    const row = actions(ui);
    const later = button(ui, .named("later"), "Not now", .tool, trust.is_pending);
    const is_sent = button(ui, .named("send"), if (trust.is_pending) "Checking…" else "Continue", .droplet, trust.is_pending);
    ui.close(row);
    if (later or (is_cancelled and !trust.is_pending)) trust.show(.none);
    if ((is_sent or field.submitted) and !trust.is_pending) {
        try trust.setUpWithPassword(state.secret.bytes.items);
        state.forgetSecret();
    }
}

/// The recovery key, the one time it shows.
fn recoveryKey(page_view: *TrustPage, ui: *Ui, trust: *Trust) void {
    heading(ui, icons.key_round, titleOf(.recovery_key, false));
    const key = trust.recovery_key orelse {
        look.text(ui, "Making your recovery key…", look.classes.secondary, wrap);
        return;
    };
    look.text(ui, "If you lose your devices, this key opens your encrypted messages on a new one. Keep it somewhere safe, such as a password manager. It shows only this once.", look.classes.secondary, wrap);
    const well = ui.open(.{ .id = .named("recovery-key"), .width = .fill, .padding = .all(16), .classes = comptime &.{ .named("well"), .named("type-code"), .named("recovery-key") } });
    ui.write(key.text(), wrap);
    ui.describe(well, .{ .role = .paragraph, .name = "Recovery key" });
    ui.close(well);
    const row = actions(ui);
    const copy = look.tool(ui, .named("copy"), icons.copy, if (page_view.is_copied) "Copied" else "Copy", .icon_and_name, comptime &.{ .named("tool"), .named("edged") });
    const is_saved = button(ui, .named("saved"), "I saved it", .droplet, false);
    ui.close(row);
    if (ui.wasClicked(copy)) {
        ui.copy(.clipboard, key.text());
        page_view.is_copied = true;
    }
    if (is_saved) trust.finishRecoveryKey();
}

/// A new device of an account that has an identity: the ways to prove it
/// is the user's.
fn unverified(ui: *Ui, trust: *Trust, is_cancelled: bool) !void {
    heading(ui, icons.shield_alert, titleOf(.unverified, false));
    look.text(ui, "Your account is set up on other devices. Prove that this one is yours, and it reads your encrypted messages and others trust it.", look.classes.secondary, wrap);
    const asking = trust.is_pending;
    if (choice(ui, .named("other-device"), icons.smartphone, if (asking) "Asking your other devices…" else "Use another device", "Compare emoji with a device you are signed in on.", asking)) {
        try trust.verifyThisDevice();
    }
    if (choice(ui, .named("use-recovery-key"), icons.key_round, "Use the recovery key", "Type the key or the passphrase you saved when you set up.", asking)) {
        trust.show(.recovery);
    }
    failure(ui, trust);
    const row = actions(ui);
    const later = button(ui, .named("later"), "Not now", .tool, false);
    ui.close(row);
    if (later or is_cancelled) trust.show(.none);
}

/// The recovery key or the passphrase, which opens secret storage.
fn recovery(ui: *Ui, trust: *Trust, state: *State, is_cancelled: bool) !void {
    const is_passphrase = state.is_passphrase;
    heading(ui, icons.key_round, titleOf(.recovery, is_passphrase));
    look.text(ui, "It opens the keys that you kept on the server, and this device reads your messages from before.", look.classes.secondary, wrap);
    {
        const segments = ui.open(.{ .id = .named("kind"), .direction = .row, .width = .fill, .classes = comptime &.{.named("segments")} });
        defer ui.close(segments);
        ui.describe(segments, .{ .role = .tab_list, .name = "What you type" });
        const key_tab = segment(ui, .named("key"), "Recovery key", !is_passphrase);
        const phrase_tab = segment(ui, .named("passphrase"), "Passphrase", is_passphrase);
        if ((key_tab and is_passphrase) or (phrase_tab and !is_passphrase)) {
            state.forgetSecret();
            state.is_passphrase = !is_passphrase;
            state.touch();
        }
    }
    const field = secretField(ui, state, if (is_passphrase) "Passphrase" else "Recovery key", trust.failure == .wrong_key);
    if (ui.isDue(focus_secret)) ui.focus(field.node);
    failure(ui, trust);
    const row = actions(ui);
    const back = button(ui, .named("back"), "Back", .tool, trust.is_pending);
    const is_sent = button(ui, .named("send"), if (trust.is_pending) "Unlocking…" else "Unlock", .droplet, trust.is_pending);
    ui.close(row);
    // Escape closes the dialog, wherever it was opened from, and Back goes
    // to the step before.
    if (is_cancelled and !trust.is_pending) trust.show(.none);
    if (back) {
        const security = trust.security orelse Trust.Security{};
        trust.show(if (security.has_identity and !security.is_verified) .unverified else .none);
    }
    if ((is_sent or field.submitted) and !trust.is_pending) {
        try trust.recover(state.secret.bytes.items, if (is_passphrase) .passphrase else .recovery_key);
        state.forgetSecret();
    }
}

/// The room keys that a sign-out would lose, and the ways on: turn key
/// backup on first where this device can, sign out anyway, or stay.
fn signOut(ui: *Ui, trust: *Trust, is_cancelled: bool) !void {
    heading(ui, icons.shield_alert, titleOf(.sign_out, false));
    const security = trust.security orelse Trust.Security{};
    const count = trust.unbacked_keys;
    const is_one = count == 1;
    var buffer: [320]u8 = undefined;
    const words = std.mem.print(&buffer, "{d} {s} on this device and not in your key backup. Sign out now, and the messages {s} stay locked for good, here and on any device you sign in on later.", .{
        count,
        if (is_one) "key of your encrypted messages is" else "keys of your encrypted messages are",
        if (is_one) "it opens" else "they open",
    }) catch "Some keys of your encrypted messages are on this device and not in your key backup.";
    look.text(ui, words, look.classes.secondary, wrap);
    if (security.has_backup and !security.is_backing_up) {
        look.text(ui, if (is_one)
            "This device reads your key backup but does not add to it, so the key is there only if another of your devices that backs up received it."
        else
            "This device reads your key backup but does not add to it, so they are there only if another of your devices that backs up received them.", look.classes.caption, wrap);
    }
    // A device can turn backup on when the account has no keys yet, or
    // when it holds the keys that sign the backup.
    const can_back_up = !security.has_identity or (security.holds_keys and !security.has_backup);
    if (can_back_up) look.text(ui, "Turn key backup on first, and save the recovery key it shows.", look.classes.caption, wrap);
    failure(ui, trust);
    const row = actions(ui);
    const stay = button(ui, .named("cancel"), "Cancel", .tool, trust.is_pending);
    const anyway = button(ui, .named("sign-out-anyway"), "Sign out anyway", .destructive, trust.is_pending);
    const back_up = can_back_up and button(ui, .named("back-up"), if (trust.is_pending) "Turning backup on…" else "Turn on key backup", .droplet, trust.is_pending);
    ui.close(row);
    if (stay or (is_cancelled and !trust.is_pending)) trust.show(.none);
    if (anyway) try trust.signOutAnyway();
    if (back_up) try trust.makeRecoveryKey();
}

fn heading(ui: *Ui, icon: zui.icon.Icon, title: []const u8) void {
    const row = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 10 });
    defer ui.close(row);
    const mark = ui.open(.{ .classes = comptime &.{.named("trust-icon")} });
    ui.icon(icon, .{ .size = 22 });
    ui.close(mark);
    look.text(ui, title, look.classes.page_title, .{ .width = .fill, .wrap = .words });
}

/// The field of a secret, which hides what it holds.
fn secretField(ui: *Ui, state: *State, name: []const u8, is_invalid: bool) zui.field.Result {
    look.text(ui, name, comptime &.{ .named("type-small"), .named("type-strong") }, .{});
    return ui.textField(.named("secret"), &state.secret.field, .{
        .text = &state.secret.bytes,
        .gpa = state.gpa,
        .placeholder = name,
        .classes = look.classes.field,
        .invalid = is_invalid,
        .is_secret = true,
    });
}

/// Why the step's last request failed, read out as an alert.
pub fn failure(ui: *Ui, trust: *const Trust) void {
    const why_failed = trust.failure orelse return;
    const why = ui.open(.{ .id = .named("failure"), .width = .fill, .classes = comptime &.{ .named("type-danger"), .named("type-small") } });
    ui.write(why_failed.message(), wrap);
    ui.describe(why, .{ .role = .alert });
    ui.close(why);
}

/// Opens the row of a step's buttons, at the card's end, which the caller
/// closes.
pub fn actions(ui: *Ui) Ui.Node {
    return ui.open(.{ .direction = .row, .width = .{ .percent = 1 }, .wrap = .wrap, .align_main = .end, .align_cross = .center, .gap = 8, .line_gap = 8, .padding = .{ .top = 6 } });
}

pub const Kind = enum {
    /// The one thing to do.
    droplet,
    /// Another way, on paper with an edge.
    tool,
    /// A way that ends something.
    destructive,

    fn classes(kind: Kind) []const Class {
        return switch (kind) {
            .droplet => comptime &.{.named("droplet")},
            .tool => comptime &.{ .named("tool"), .named("edged") },
            .destructive => comptime &.{ .named("tool"), .named("edged"), .named("destructive") },
        };
    }
};

/// A button of the page, which takes no click and no focus while
/// `is_disabled`. Returns whether it was clicked.
pub fn button(ui: *Ui, id: zui.Tape.Id, label: []const u8, kind: Kind, is_disabled: bool) bool {
    const node = ui.open(.{
        .id = id,
        .clickable = !is_disabled,
        .focusable = !is_disabled,
        .classes = kind.classes(),
        .states = if (is_disabled) .initOne(.disabled) else .empty,
    });
    ui.write(label, .{});
    ui.describe(node, .{ .role = .button, .disabled = is_disabled });
    ui.close(node);
    return !is_disabled and ui.wasClicked(node);
}

/// One of the ways a step offers, as a row with its icon, its name and
/// what it does. Returns whether it was chosen.
fn choice(ui: *Ui, id: zui.Tape.Id, icon: zui.icon.Icon, name: []const u8, detail: []const u8, is_disabled: bool) bool {
    const node = ui.open(.{
        .id = id,
        .direction = .row,
        .width = .fill,
        .align_cross = .center,
        .gap = 12,
        .padding = .symmetric(14, 12),
        .clickable = !is_disabled,
        .focusable = !is_disabled,
        .classes = comptime &.{ .named("row"), .named("choice") },
        .states = if (is_disabled) .initOne(.disabled) else .empty,
    });
    defer ui.close(node);
    ui.icon(icon, .{ .size = 20 });
    const words = ui.open(.{ .width = .fill, .gap = 2 });
    look.text(ui, name, look.classes.strong, wrap);
    look.text(ui, detail, look.classes.caption, wrap);
    ui.close(words);
    ui.icon(icons.chevron_right, .{ .size = 16 });
    ui.describe(node, .{ .role = .button, .name = name, .disabled = is_disabled });
    return !is_disabled and ui.wasClicked(node);
}

fn segment(ui: *Ui, id: zui.Tape.Id, label: []const u8, is_on: bool) bool {
    const node = ui.open(.{
        .id = id,
        .clickable = true,
        .focusable = true,
        .classes = if (is_on) comptime &.{ .named("segment"), .named("on") } else comptime &.{.named("segment")},
    });
    ui.write(label, .{});
    ui.describe(node, .{ .role = .tab, .name = label, .selected = is_on });
    ui.close(node);
    return ui.wasClicked(node);
}

const std = @import("std");
const testing = std.testing;
const Shell = @import("Shell.zig");
const Message = @import("Message.zig");

/// The trust request the views queued last, which the demo source would
/// drop at its next turn.
fn lastRequest(model: *const Model) ?Trust.Request {
    const queued = model.requests.items;
    if (queued.len == 0) return null;
    return switch (queued[queued.len - 1]) {
        .trust => |request| request,
        else => null,
    };
}

/// Draws what the test changed in the model, as a sync's answer does.
fn redraw(proof: *Shell.Proof) !void {
    proof.driver.window.invalidate();
    try proof.driver.settle();
}

test "the recovery key shows once, goes to the clipboard, and goes when it is saved" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const words = "EsTj 3yST y93F SLpB jJsz eAXc 2XzA ygD3 w69H fGaN TKBj jXEd";
    const key = try testing.allocator.create(Trust.RecoveryKey);
    key.* = .{};
    @memcpy(key.buffer[0..words.len], words);
    key.len = words.len;
    proof.model.trust.showRecoveryKey(key);
    try proof.open();
    const w = proof.driver;
    try w.expectText("Save your recovery key");
    try w.expectText(words);

    try w.click(.{ .id = .named("copy") });
    try testing.expectEqualStrings(words, w.takeCopy(.clipboard).?);
    try w.expectText("Copied");
    try w.click(.{ .id = .named("saved") });
    try testing.expectEqual(null, proof.model.trust.recovery_key);
    try w.expectNoText(words);
    try w.expectText("No room is open");
}

test "the password goes to the model, and the field keeps no copy" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    proof.model.trust.setStep(.password, null);
    try proof.open();
    const w = proof.driver;
    try w.expectText("Confirm it is you");

    try w.click(.{ .id = .named("secret") });
    try w.typeText("wonderland");
    try w.key("enter");
    try testing.expectEqualStrings("wonderland", lastRequest(&proof.model).?.set_up.password.?);
    try testing.expectEqualStrings("wonderland", proof.model.trust.secret.?);
    try testing.expectEqualStrings("", proof.state.secret.bytes.items);
    try testing.expect(std.mem.allEqual(u8, proof.state.secret.bytes.allocatedSlice(), 0));
    try w.expectText("Checking…");

    // The server refused it: the model zeroed its copy, and the page asks
    // again.
    proof.model.trust.setStep(.password, .refused);
    try redraw(&proof);
    try testing.expectEqual(null, proof.model.trust.secret);
    try w.expectText(Trust.Failure.refused.message());
    try w.click(.{ .id = .named("later") });
    try w.expectText("No room is open");
}

test "a new device offers another device or the recovery key, and the passphrase" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    proof.model.trust.setSecurity(.{ .has_identity = true }, &.{});
    proof.model.trust.setStep(.unverified, null);
    try proof.open();
    const w = proof.driver;
    try w.expectText("Verify this device");

    try w.click(.{ .id = .named("use-recovery-key") });
    try w.expectText("Enter your recovery key");
    try w.click(.{ .id = .named("passphrase") });
    try w.expectText("Enter your passphrase");
    try w.click(.{ .id = .named("secret") });
    try w.typeText("  correct horse ");
    try w.click(.{ .id = .named("send") });
    const recover = lastRequest(&proof.model).?.recover;
    try testing.expectEqual(Trust.SecretKind.passphrase, recover.kind);
    try testing.expectEqualStrings("correct horse", recover.secret);
    try testing.expect(std.mem.allEqual(u8, proof.state.secret.bytes.allocatedSlice(), 0));

    proof.model.trust.finishRequest(.wrong_key);
    try redraw(&proof);
    try w.expectText(Trust.Failure.wrong_key.message());
    try w.click(.{ .id = .named("back") });
    try w.click(.{ .id = .named("other-device") });
    try testing.expectEqual(.verify_this_device, std.meta.activeTag(lastRequest(&proof.model).?));
    try w.expectText("Asking your other devices…");
}

test "the keyboard still drives the page that took the place of the button the user pressed" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    proof.model.trust.setSecurity(.{ .has_identity = true }, &.{});
    proof.model.trust.setStep(.unverified, null);
    try proof.open();
    const w = proof.driver;
    const card: zui.Tape.Id = .named("card");
    const flow: Trust.Flow = .{ .id = "tx", .other_user = proof.model.userId(), .is_ours = true, .state = .requested };

    try w.click(.{ .id = .named("other-device") });
    try proof.model.trust.setFlows(&.{flow}, "tx");
    try redraw(&proof);
    try w.expectText("Verify your device");
    try testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("other-device") }));
    try w.key("tab");
    try testing.expect(try w.isFocused(.{ .id = .named("cancel"), .in = card }));

    // The page changes again, under Cancel this time.
    var next = flow;
    next.state = .comparing;
    next.emoji = emoji;
    try proof.model.trust.setFlows(&.{next}, null);
    try redraw(&proof);
    try testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("cancel"), .in = card }));
    try w.key("escape");
    try testing.expectEqualStrings("tx", lastRequest(&proof.model).?.dismiss);
    try w.expectNoText("Verify your device");
}

const emoji: [7]Trust.Emoji = .{
    .{ .symbol = "🐶", .description = "Dog" },
    .{ .symbol = "🔑", .description = "Key" },
    .{ .symbol = "🎸", .description = "Guitar" },
    .{ .symbol = "🌵", .description = "Cactus" },
    .{ .symbol = "🚀", .description = "Rocket" },
    .{ .symbol = "📕", .description = "Book" },
    .{ .symbol = "☂️", .description = "Umbrella" },
};

test "the smallest window holds every page of trust and the security page" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const trust = &proof.model.trust;
    try proof.openSized(Shell.min_size);

    const words = "EsTj 3yST y93F SLpB jJsz eAXc 2XzA ygD3 w69H fGaN TKBj jXEd";
    const key = try testing.allocator.create(Trust.RecoveryKey);
    key.* = .{};
    @memcpy(key.buffer[0..words.len], words);
    key.len = words.len;
    trust.showRecoveryKey(key);
    try redraw(&proof);
    try proof.driver.expectText("Save your recovery key");
    try proof.expectCardFits();
    try proof.driver.click(.{ .id = .named("saved") });
    try testing.expectEqual(null, trust.recovery_key);

    trust.setSecurity(.{ .has_identity = true, .is_verified = true, .holds_keys = true }, &.{
        .{ .id = "THISDEVICE", .trust = .verified, .is_this = true },
        .{ .id = "OTHERDEVICE", .trust = .unverified },
    });
    for ([_]Trust.Step{ .setting_up, .password, .unverified, .recovery }) |step| {
        trust.setStep(step, if (step == .setting_up) null else .refused);
        try redraw(&proof);
        try proof.expectCardFits();
    }
    try trust.finishSignOutCheck(12);
    try redraw(&proof);
    try proof.driver.expectText("Keep your keys before you sign out");
    try proof.expectCardFits();
    trust.setStep(.none, null);

    proof.state.showSecurity(true);
    try redraw(&proof);
    try proof.driver.expectText("OTHERDEVICE");
    try proof.expectCardFits();
    proof.state.showSecurity(false);

    var flow: Trust.Flow = .{ .id = "tx", .other_user = "@ines:example.org", .is_ours = true, .state = .requested, .emoji = emoji };
    for ([_]Trust.Flow.State{ .requested, .comparing, .confirmed, .done, .cancelled }) |flow_state| {
        flow.state = flow_state;
        try trust.setFlows(&.{flow}, "tx");
        try redraw(&proof);
        try proof.expectCardFits();
    }
}

test "a request from another side shows a banner, and its page compares emoji" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const ines = "@ines:example.org";
    var flow: Trust.Flow = .{ .id = "$request", .other_user = ines, .room_id = "!ines:example.org", .is_ours = false, .state = .requested };
    try proof.model.trust.setFlows(&.{flow}, null);
    try proof.open();
    const w = proof.driver;
    try w.expectText("Ines Duarte asks to verify you.");

    try w.click(.{ .id = .named("accept"), .in = .named("verification-request") });
    try testing.expectEqualStrings("$request", lastRequest(&proof.model).?.accept);
    try w.expectText("Verify Ines Duarte");
    try w.expectText("Accepting…");

    flow.state = .comparing;
    flow.emoji = emoji;
    try proof.model.trust.setFlows(&.{flow}, null);
    try redraw(&proof);
    for (emoji) |e| try w.expectText(e.description);
    try w.click(.{ .id = .named("match") });
    try testing.expectEqualStrings("$request", lastRequest(&proof.model).?.confirm);
    try w.expectText("Confirming…");

    flow.state = .done;
    try proof.model.trust.setFlows(&.{flow}, null);
    try redraw(&proof);
    try w.expectText("Ines Duarte is verified");
    try w.click(.{ .id = .named("done") });
    try testing.expectEqualStrings("$request", lastRequest(&proof.model).?.dismiss);
    try w.expectNoText("Ines Duarte is verified");
}

test "the banner of a request is light on a dark window" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const flow: Trust.Flow = .{ .id = "$request", .other_user = "@ines:example.org", .room_id = "!ines:example.org", .is_ours = false, .state = .requested };
    try proof.model.trust.setFlows(&.{flow}, null);
    try proof.open();
    const w = proof.driver;
    w.window.setPreferences(.{ .color_scheme = .dark });
    try redraw(&proof);

    const banner = (try w.find(.{ .id = .named("verification-request") })).rect;
    const records = try w.records(testing.allocator);
    defer testing.allocator.free(records);
    var letter_count: usize = 0;
    for (records) |record| {
        if (record.kind != .glyph or record.rect.y >= banner.y + banner.h) continue;
        letter_count += 1;
        try testing.expect(record.color.g > 128);
    }
    try testing.expect(letter_count > "Ines Duarte asks to verify you.".len / 2);
}

test "emoji that differ end the verification, which says why" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    var flow: Trust.Flow = .{ .id = "tx", .other_user = proof.model.userId(), .other_device = "PHONE", .is_ours = true, .state = .comparing, .emoji = emoji };
    try proof.model.trust.setFlows(&.{flow}, "tx");
    try proof.open();
    const w = proof.driver;
    try w.expectText("Verify your device");
    // The device that accepted names the other one once it is done.
    flow.is_ours = false;
    flow.state = .done;
    try proof.model.trust.setFlows(&.{flow}, null);
    try redraw(&proof);
    try w.expectText("Your device PHONE is verified");
    flow.is_ours = true;
    flow.state = .comparing;
    try proof.model.trust.setFlows(&.{flow}, null);
    try redraw(&proof);
    try w.click(.{ .id = .named("mismatch") });
    try testing.expectEqualStrings("tx", lastRequest(&proof.model).?.mismatch);

    flow.state = .cancelled;
    flow.is_cancelled_by_us = true;
    flow.cancel_reason = "The emoji did not match, so the devices do not trust each other.";
    try proof.model.trust.setFlows(&.{flow}, null);
    try redraw(&proof);
    try w.expectText("Verification cancelled");
    try w.expectText(flow.cancel_reason.?);
    try w.click(.{ .id = .named("close") });
    try w.expectText("No room is open");
}

test "the security page opens from the account's menu, and members and messages show their trust" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    const r = proof.model.roomById("!ines:example.org").?;
    try proof.state.show(r);
    proof.state.is_members_shown = true;
    const devices: []const Trust.Device = &.{
        .{ .id = "THISONE", .trust = .verified, .is_this = true },
        .{ .id = "PHONE", .trust = .unverified },
    };
    proof.model.trust.setSecurity(.{ .has_identity = true, .is_verified = true, .holds_keys = true, .has_backup = true, .is_backing_up = true, .has_storage = true }, devices);
    try proof.open();
    const w = proof.driver;

    try w.click(.{ .id = .named("account") });
    try w.click(.{ .id = .named("security"), .in = .named("account-menu") });
    try w.expectText("Security");
    try w.expectText("PHONE");
    try w.expectText("Not verified");
    try w.click(.{ .id = .named("new-recovery-key") });
    try testing.expectEqual(.new_recovery_key, std.meta.activeTag(lastRequest(&proof.model).?));
    // The members' pane stays under the dialog, with a close of its own.
    try w.click(.{ .id = .named("close"), .in = .named("card") });
    try w.expectNoText("PHONE");

    // Ines is not verified: her row offers to verify her.
    try w.hover(.{ .id = .named("verify") });
    try w.click(.{ .id = .named("verify") });
    const asked = lastRequest(&proof.model).?.verify_user;
    try testing.expectEqualStrings("@ines:example.org", asked.user_id);
    try testing.expectEqualStrings(r.id, asked.room_id);
    // The source opens the flow; once she is verified, the tool goes.
    proof.model.trust.finishRequest(null);
    try proof.model.trust.setUserTrust("@ines:example.org", .verified);
    try redraw(&proof);
    try testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("verify") }));

    // A message from a device that no one verified says so.
    try w.expectNoText("Unverified device");
    const newest = r.items.items.len - 1;
    r.items.items[newest].sender_trust = .unverified;
    r.touchItem(newest);
    proof.model.touch();
    try redraw(&proof);
    try w.expectText("Unverified device");
    // A key from the backup names no device that sent the message, which
    // a quiet shield says without a line of text.
    r.items.items[newest].sender_trust = .unknown_device;
    r.touchItem(newest);
    proof.model.touch();
    try redraw(&proof);
    try w.expectNoText("Unverified device");
    try w.expectNoText("Sender not confirmed");
    // The newest goes on from Ines's message before, so its shield stands
    // in the gutter, left of its text, where the one before has its avatar.
    const serial = r.items.items[newest].serial;
    const shield = try w.find(.{ .id = .named("unknown-device"), .in = .index(serial) });
    const box = try w.find(.{ .id = .named("message"), .in = .index(serial) });
    try testing.expect(shield.rect.x + shield.rect.w <= box.rect.x + Message.gutter);
}

test "a sign-out that would lose keys says how many, and offers backup first" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    proof.model.trust.setSecurity(.{ .has_identity = true, .is_verified = true, .holds_keys = true }, &.{});
    try proof.open();
    const w = proof.driver;

    try w.click(.{ .id = .named("account") });
    try w.click(.{ .id = .named("sign-out"), .in = .named("account-menu") });
    try testing.expectEqual(.check_sign_out, std.meta.activeTag(lastRequest(&proof.model).?));
    proof.model.requests.clearRetainingCapacity();
    try proof.model.trust.finishSignOutCheck(12);
    try redraw(&proof);
    try w.expectText("Keep your keys before you sign out");
    try w.expectText("12 keys of your encrypted messages are on this device and not in your key backup. Sign out now, and the messages they open stay locked for good, here and on any device you sign in on later.");
    try w.click(.{ .id = .named("back-up") });
    try testing.expectEqual(.new_recovery_key, std.meta.activeTag(lastRequest(&proof.model).?));
    try w.expectText("Turning backup on…");

    proof.model.trust.finishRequest(null);
    try redraw(&proof);
    try w.click(.{ .id = .named("sign-out-anyway") });
    try testing.expectEqual(.sign_out, std.meta.activeTag(proof.model.requests.items[proof.model.requests.items.len - 1]));
}

test "a device that only reads the backup warns of one key in the singular, and offers no backup" {
    var proof: Shell.Proof = undefined;
    try proof.init(testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    proof.model.trust.setSecurity(.{ .has_identity = true, .is_verified = true, .holds_keys = true, .has_backup = true }, &.{});
    try proof.open();
    const w = proof.driver;

    try w.click(.{ .id = .named("account") });
    try w.click(.{ .id = .named("sign-out"), .in = .named("account-menu") });
    try proof.model.trust.finishSignOutCheck(1);
    try redraw(&proof);
    try w.expectText("1 key of your encrypted messages is on this device and not in your key backup. Sign out now, and the messages it opens stay locked for good, here and on any device you sign in on later.");
    try w.expectText("This device reads your key backup but does not add to it, so the key is there only if another of your devices that backs up received it.");
    try testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("back-up") }));
    try w.click(.{ .id = .named("cancel") });
    try testing.expectEqual(.none, proof.model.trust.step);
}
