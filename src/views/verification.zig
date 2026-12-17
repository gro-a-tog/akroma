//! A verification by emoji as the user sees it: in the trust dialog, who it
//! is with, where it stands, the seven emoji to compare and the answers to
//! give; and above the rooms, the banner of a request from another side.
//!
//! It keeps nothing, so it is a namespace of functions that declare
//! elements, as `sign_in.zig` is, which the trust page and the shell call
//! with the flow they show.

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const Trust = Model.Trust;
const look = @import("look.zig");
const TrustPage = @import("TrustPage.zig");

const wrap: zui.style.Text = .{ .width = .fill, .wrap = .words };

/// Declares the flow `f` in the trust page's card.
pub fn render(ui: *Ui, model: *Model, f: *Trust.Flow, is_cancelled: bool) !void {
    // Escape or a press outside the dialog closes it, and cancels a
    // verification that still runs, as its Cancel does.
    if (is_cancelled) return model.trust.dismiss(f);
    const trust = &model.trust;
    const is_own = f.isOwn(model.userId());
    const name = otherName(model, f);
    var buffer: [256]u8 = undefined;
    var title_buffer: [160]u8 = undefined;
    const title = if (is_own) "Verify your device" else std.mem.print(&title_buffer, "Verify {s}", .{name}) catch "Verify";

    switch (f.state) {
        .requested, .ready, .exchanging => {
            heading(ui, icons.shield_check, title, .waiting);
            const words = if (f.state != .requested)
                "Getting the emoji ready…"
            else if (!f.is_ours)
                "Accepting…"
            else if (is_own)
                "Accept the request on one of your other devices. It is waiting there now."
            else
                std.mem.print(&buffer, "Waiting for {s} to accept the request.", .{name}) catch "Waiting for an answer.";
            look.text(ui, words, look.classes.secondary, wrap);
            const row = TrustPage.actions(ui);
            const cancel = TrustPage.button(ui, .named("cancel"), "Cancel", .tool, false);
            ui.close(row);
            if (cancel) try trust.dismiss(f);
        },
        .comparing, .confirmed => {
            heading(ui, icons.shield_check, title, .waiting);
            const words = if (is_own)
                "Compare these emoji with the ones on your other device. They should be the same, in the same order."
            else
                std.mem.print(&buffer, "Compare these emoji with the ones on {s}'s screen. They should be the same, in the same order.", .{name}) catch "Compare these emoji with the other screen.";
            look.text(ui, words, look.classes.secondary, wrap);
            if (f.emoji) |shown| emojiTiles(ui, &shown);
            if (f.state == .confirmed) {
                look.text(ui, std.mem.print(&buffer, "Waiting for {s} to confirm…", .{if (is_own) "your other device" else name}) catch "Waiting…", look.classes.secondary, wrap);
                const row = TrustPage.actions(ui);
                const cancel = TrustPage.button(ui, .named("cancel"), "Cancel", .tool, false);
                ui.close(row);
                if (cancel) try trust.dismiss(f);
            } else {
                const row = TrustPage.actions(ui);
                const differ = TrustPage.button(ui, .named("mismatch"), "They don't match", .destructive, f.is_pending);
                const match = TrustPage.button(ui, .named("match"), if (f.is_pending) "Confirming…" else "They match", .droplet, f.is_pending);
                ui.close(row);
                if (differ) try trust.mismatch(f);
                if (match) try trust.confirm(f);
            }
        },
        .done => {
            // Of the account's own devices, the one that asked is the new
            // one, which the other verified.
            const title_done = if (is_own and f.is_ours)
                "This device is verified"
            else if (is_own)
                std.mem.print(&title_buffer, "Your device {s} is verified", .{f.other_device orelse ""}) catch "Your device is verified"
            else
                std.mem.print(&title_buffer, "{s} is verified", .{name}) catch "Verified";
            heading(ui, icons.shield_check, title_done, .verified);
            look.text(ui, if (is_own and f.is_ours)
                "Your devices trust each other. This one reads your encrypted messages, and others see that it is yours."
            else if (is_own)
                "Your devices trust each other. It reads your encrypted messages, and others see that it is yours."
            else
                "Messages from their verified devices show no warning, and you will know if their keys change.", look.classes.secondary, wrap);
            const row = TrustPage.actions(ui);
            const done = TrustPage.button(ui, .named("done"), "Done", .droplet, false);
            ui.close(row);
            if (done) try trust.dismiss(f);
        },
        .cancelled => {
            heading(ui, icons.shield_alert, "Verification cancelled", .cancelled);
            const reason = if (f.is_cancelled_by_us and std.mem.eql(u8, f.cancel_reason orelse "", "The verification was cancelled."))
                "You cancelled it."
            else
                f.cancel_reason orelse "The verification ended before it finished.";
            const why = ui.open(.{ .id = .named("reason"), .width = .fill, .classes = look.classes.secondary });
            ui.write(reason, wrap);
            ui.describe(why, .{ .role = .alert });
            ui.close(why);
            const row = TrustPage.actions(ui);
            const close = TrustPage.button(ui, .named("close"), "Close", .droplet, false);
            ui.close(row);
            if (close) try trust.dismiss(f);
        },
    }
}

const Tone = enum { waiting, verified, cancelled };

fn heading(ui: *Ui, icon: zui.icon.Icon, title: []const u8, tone: Tone) void {
    const row = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 10 });
    defer ui.close(row);
    const mark = ui.open(.{ .classes = switch (tone) {
        .waiting => comptime &.{.named("trust-icon")},
        .verified => comptime &.{ .named("trust-icon"), .named("verified") },
        .cancelled => comptime &.{ .named("trust-icon"), .named("cancelled") },
    } });
    ui.icon(icon, .{ .size = 22 });
    ui.close(mark);
    look.text(ui, title, look.classes.page_title, .{ .width = .fill, .wrap = .words });
}

/// The seven emoji, each over its name, in a row of tiles.
fn emojiTiles(ui: *Ui, shown: *const [7]Trust.Emoji) void {
    const row = ui.open(.{ .id = .named("emoji"), .direction = .row, .width = .fill, .gap = 6, .padding = .symmetric(0, 6) });
    defer ui.close(row);
    ui.describe(row, .{ .role = .list, .name = "Emoji to compare" });
    for (shown, 0..) |e, i| {
        const tile = ui.open(.{ .id = .index(i), .width = .fill, .align_cross = .center, .gap = 6, .padding = .symmetric(4, 10), .classes = comptime &.{.named("emoji-tile")} });
        defer ui.close(tile);
        ui.write(e.symbol, .{ .size = 34 });
        look.text(ui, e.description, comptime &.{ .named("type-caption"), .named("emoji-name") }, .{ .max_lines = 1, .overflow = .ellipsis });
        ui.describe(tile, .{ .role = .list_item, .name = e.description });
    }
}

/// The banner of the request `f`, which came from another side, with its
/// answers: Accept opens the trust page, and Decline cancels it.
pub fn banner(ui: *Ui, model: *Model, f: *Trust.Flow) !void {
    const node = ui.open(.{ .id = .named("verification-request"), .direction = .row, .width = .fill, .align_cross = .center, .gap = 10, .padding = .symmetric(16, 8), .classes = comptime &.{.named("request-banner")} });
    defer ui.close(node);
    const mark = ui.open(.{ .classes = comptime &.{.named("trust-icon")} });
    ui.icon(icons.shield_check, .{ .size = 18 });
    ui.close(mark);
    var buffer: [256]u8 = undefined;
    const words = if (f.isOwn(model.userId()))
        std.mem.print(&buffer, "Your other device {s} asks to verify this one.", .{f.other_device orelse ""}) catch "Your other device asks to verify this one."
    else
        std.mem.print(&buffer, "{s} asks to verify you.", .{otherName(model, f)}) catch "Someone asks to verify you.";
    look.text(ui, words, &.{}, .{ .width = .fill, .wrap = .words });
    ui.describe(node, .{ .role = .alert, .name = words });
    const decline = TrustPage.button(ui, .named("decline"), "Decline", .tool, f.is_pending);
    const accept = TrustPage.button(ui, .named("accept"), "Accept", .droplet, f.is_pending);
    if (decline) try model.trust.dismiss(f);
    if (accept) try model.trust.accept(f);
}

/// The name of the other side: its name in the room the flow runs in, or
/// its user id.
fn otherName(model: *const Model, f: *const Trust.Flow) []const u8 {
    if (f.room_id) |id| if (model.roomById(id)) |r| return r.displayName(f.other_user);
    return f.other_user;
}
