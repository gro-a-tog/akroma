//! The account's security, a modal from the account's menu: whether this
//! device is verified, the cross-signing keys, key backup, the recovery key,
//! and the account's devices with how far each is trusted. The trust dialog
//! opens over it and closes back to it.

const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Class = zui.Tape.Class;
const Model = @import("../Model.zig");
const Trust = Model.Trust;
const State = @import("State.zig");
const look = @import("look.zig");
const TrustPage = @import("TrustPage.zig");

pub const Props = struct {
    model: *Model,
    state: *State,
    revision: u64,
};

const wrap: zui.style.Text = .{ .width = .fill, .wrap = .words };

pub fn render(_: *@This(), ui: *Ui, props: Props) !void {
    const model = props.model;
    const trust = &model.trust;
    // A body declares one root, and a dialog is two elements of the top
    // layer, its backdrop and itself, so they stand inside an empty root.
    const root = ui.open(.{});
    defer ui.close(root);
    const dialog = ui.openModal(.{
        .id = .named("card"),
        .width = .{ .fixed = 540 },
        .gap = 16,
        .classes = comptime &.{.named("trust-card")},
    }, .{ .name = "Security" });
    defer ui.close(dialog.node);
    {
        const head = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 10 });
        defer ui.close(head);
        look.text(ui, "Security", look.classes.page_title, .{ .width = .fill });
        const close = look.tool(ui, .named("close"), icons.x, "Close", .icon, look.classes.tool_icon);
        if (ui.wasClicked(close) or dialog.was_cancelled) props.state.showSecurity(false);
    }

    if (model.session) |session| if (session.plain_store) |reason| {
        section(ui, "Messages on this computer");
        status(ui, .named("plain-store"), icons.shield_alert, .warning, "Not encrypted", switch (reason) {
            .damaged => "Their file is damaged, so Akroma could not encrypt it, and tries again at each start. Whoever can read your files can read them. Signing out and in again makes a new, encrypted file. Before you do, see that your key backup is on: without it you lose the keys of your older messages.",
            .no_space => "The disk is too full, so Akroma could not encrypt them, and tries again at each start. Whoever can read your files can read them. Encrypting takes as much free space as the messages do. Free some space, then start Akroma again.",
        });
    };

    const security = trust.security orelse {
        look.text(ui, "Reading your account's keys…", look.classes.secondary, wrap);
        return;
    };

    if (!security.has_identity) {
        section(ui, "Encryption");
        status(ui, .named("identity"), icons.shield_alert, .warning, "Not set up", "Your account has no keys that prove your devices are yours. Set them up, and a recovery key keeps them for your next device.");
        TrustPage.failure(ui, trust);
        const row = TrustPage.actions(ui);
        const set_up = TrustPage.button(ui, .named("set-up"), if (trust.is_pending) "Setting up…" else "Set up encryption", .droplet, trust.is_pending);
        ui.close(row);
        if (set_up) try trust.makeRecoveryKey();
        return;
    }

    section(ui, "This device");
    if (security.is_verified) {
        status(ui, .named("this-device"), icons.shield_check, .good, "Verified", "This device reads your encrypted messages, and others see that it is yours.");
    } else {
        status(ui, .named("this-device"), icons.shield_alert, .warning, "Not verified", "Verify it from another device or with the recovery key, and it reads your messages from before.");
        const row = TrustPage.actions(ui);
        const verify = TrustPage.button(ui, .named("verify-this"), "Verify this device", .droplet, false);
        ui.close(row);
        if (verify) trust.show(.unverified);
    }

    section(ui, "Key backup");
    if (security.has_backup and security.is_backing_up) {
        status(ui, .named("backup"), icons.shield_check, .good, "On", "The server keeps the keys of your messages, sealed with a key that only your devices and your recovery key open.");
    } else if (security.has_backup) {
        status(ui, .named("backup"), icons.shield_check, .good, "On", "This device reads the backup but does not add to it. Your devices that back up add the keys they receive from it.");
    } else {
        status(ui, .named("backup"), icons.shield_alert, .warning, "Not on this device", "This device does not hold the key of your backup. Verify it, or make a new recovery key on a device that is verified.");
    }

    section(ui, "Recovery key");
    status(ui, .named("storage"), icons.key_round, if (security.has_storage) .good else .warning, if (security.has_storage) "Saved" else "None", if (security.has_storage)
        "Your recovery key opens your keys on a new device. If you lost it, make a new one; the old one stops working."
    else
        "Make a recovery key, and a new device can read your messages without another device.");
    TrustPage.failure(ui, trust);
    {
        const row = TrustPage.actions(ui);
        const can_make = security.holds_keys and !trust.is_pending;
        const make = TrustPage.button(ui, .named("new-recovery-key"), if (trust.is_pending) "Making…" else "Make a new recovery key", .tool, !can_make);
        ui.close(row);
        if (make) try trust.makeRecoveryKey();
        if (!security.holds_keys) look.text(ui, "Only a verified device that holds your keys can make one.", look.classes.caption, wrap);
    }

    section(ui, "Devices");
    const list = ui.open(.{ .id = .named("devices"), .width = .fill, .gap = 2 });
    defer ui.close(list);
    ui.describe(list, .{ .role = .list, .name = "Devices" });
    for (trust.devices, 0..) |device, i| {
        const line = ui.open(.{ .id = .index(i), .direction = .row, .width = .fill, .align_cross = .center, .gap = 10, .padding = .symmetric(8, 6), .classes = comptime &.{.named("device")} });
        defer ui.close(line);
        ui.icon(icons.smartphone, .{ .size = 16 });
        look.text(ui, device.id, comptime &.{.named("type-code")}, .{ .width = .fill, .max_lines = 1, .overflow = .ellipsis });
        if (device.is_this) look.text(ui, "This device", comptime &.{ .named("chip"), .named("role") }, .{});
        trustMark(ui, device.trust);
        ui.describe(line, .{ .role = .list_item, .name = device.id });
    }
}

/// The banner that says that the messages saved on this computer are in plain
/// text. Details opens this page, and Dismiss closes the banner for this run.
pub fn plainStoreBanner(ui: *Ui, state: *State, reason: Model.Session.PlainStore) void {
    const node = ui.open(.{ .id = .named("plain-store-banner"), .direction = .row, .width = .fill, .align_cross = .center, .gap = 10, .padding = .symmetric(16, 8), .classes = comptime &.{.named("request-banner")} });
    defer ui.close(node);
    const mark = ui.open(.{ .classes = comptime &.{ .named("trust-icon"), .named("warning") } });
    ui.icon(icons.shield_alert, .{ .size = 18 });
    ui.close(mark);
    const words = switch (reason) {
        .damaged => "The messages saved on this computer are not encrypted, because their file is damaged.",
        .no_space => "The messages saved on this computer are not encrypted, because the disk is too full.",
    };
    look.text(ui, words, &.{}, wrap);
    ui.describe(node, .{ .role = .alert, .name = words });
    const dismiss = TrustPage.button(ui, .named("dismiss"), "Dismiss", .tool, false);
    const details = TrustPage.button(ui, .named("details"), "Details", .droplet, false);
    if (dismiss or details) {
        state.is_plain_store_dismissed = true;
        state.touch();
    }
    if (details) state.showSecurity(true);
}

const Tone = enum { good, warning };

fn section(ui: *Ui, title: []const u8) void {
    look.text(ui, title, look.classes.section, .{});
}

fn status(ui: *Ui, id: zui.Tape.Id, icon: zui.icon.Icon, tone: Tone, name: []const u8, detail: []const u8) void {
    const row = ui.open(.{ .id = id, .direction = .row, .width = .fill, .gap = 12, .padding = .symmetric(12, 10), .classes = comptime &.{.named("status")} });
    defer ui.close(row);
    const mark = ui.open(.{ .classes = switch (tone) {
        .good => comptime &.{ .named("trust-icon"), .named("verified") },
        .warning => comptime &.{ .named("trust-icon"), .named("warning") },
    } });
    ui.icon(icon, .{ .size = 20 });
    ui.close(mark);
    const words = ui.open(.{ .width = .fill, .gap = 2 });
    look.text(ui, name, look.classes.strong, wrap);
    look.text(ui, detail, look.classes.caption, wrap);
    ui.close(words);
    ui.describe(row, .{ .role = .group, .name = name });
}

/// The mark of a device's trust: verified, signed by its owner, or not.
pub fn trustMark(ui: *Ui, trust: Trust.DeviceTrust) void {
    const classes: []const Class, const icon, const words = switch (trust) {
        .verified => .{ comptime &.{ .named("trust-mark"), .named("verified") }, icons.shield_check, "Verified" },
        .cross_signed => .{ comptime &.{.named("trust-mark")}, icons.shield_check, "Signed by its owner" },
        .unverified => .{ comptime &.{ .named("trust-mark"), .named("warning") }, icons.shield_alert, "Not verified" },
        .unknown => .{ comptime &.{ .named("trust-mark"), .named("warning") }, icons.shield_alert, "Unknown" },
    };
    const node = ui.open(.{ .direction = .row, .align_cross = .center, .gap = 4, .classes = classes });
    defer ui.close(node);
    ui.icon(icon, .{ .size = 14 });
    ui.write(words, .{});
}
