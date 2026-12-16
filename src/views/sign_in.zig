//! The sign-in form: the homeserver, the user and the password, the button
//! that sends them, and why the last try failed.
//!
//! zui's text field shows its text as it is and has no mode that hides it
//! (`field.Options` in its `src/field.zig`), so the password is an entry
//! of the app's own: a focusable element that takes typed text and
//! Backspace and shows a bullet for each character, with the caret at its
//! end. `.audit/probes/app-frontend/zui-gaps.md` records the gap.

const std = @import("std");
const zui = @import("zui");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const State = @import("State.zig");
const keys = @import("keys.zig");
const look = @import("look.zig");

pub const Props = struct {
    model: *Model,
    state: *State,
    revision: u64,
    state_revision: u64,
};

pub fn render(_: *@This(), ui: *Ui, props: Props) !void {
    const model = props.model;
    const state = props.state;
    const page = ui.open(.{ .width = .fill, .height = .fill, .align_main = .center, .align_cross = .center, .padding = .all(24) });
    defer ui.close(page);
    const card = ui.open(.{
        .id = .named("card"),
        .width = .{ .fixed = 380 },
        .padding = .all(28),
        .gap = 14,
        .classes = comptime &.{ .named("sign-in"), .named("glass") },
    });
    defer ui.close(card);

    look.text(ui, "Sign in to Matrix", look.classes.page_title, .{});
    look.text(ui, "Your homeserver keeps your account and your rooms.", look.classes.secondary, .{ .width = .fill, .wrap = .words });

    var is_sent = false;
    const field_look = look.fieldLook(ui);
    label(ui, "Homeserver");
    const homeserver = ui.textField(.named("homeserver"), &state.homeserver.field, .{
        .text = &state.homeserver.bytes,
        .gpa = state.gpa,
        .placeholder = "example.org",
        .look = field_look,
        .classes = look.classes.field,
    });
    if (homeserver.submitted) is_sent = true;
    label(ui, "User");
    const user = ui.textField(.named("user"), &state.user.field, .{
        .text = &state.user.bytes,
        .gpa = state.gpa,
        .placeholder = "@you:example.org",
        .look = field_look,
        .classes = look.classes.field,
        .invalid = model.sign_in.failure == .refused,
    });
    if (user.submitted) is_sent = true;
    label(ui, "Password");
    if (try passwordEntry(ui, state, model.sign_in.failure == .refused)) is_sent = true;

    if (model.sign_in.failure) |failure| {
        const why = ui.open(.{ .id = .named("failure"), .width = .fill, .classes = comptime &.{ .named("type-danger"), .named("type-small") } });
        ui.write(failure.message(), .{ .width = .fill, .wrap = .words });
        ui.describe(why, .{ .role = .alert });
        ui.close(why);
    }

    const is_pending = model.sign_in.is_pending;
    const button = ui.open(.{
        .id = .named("send"),
        .width = .fill,
        .clickable = !is_pending,
        .focusable = !is_pending,
        .classes = comptime &.{ .named("droplet"), .named("large") },
        .states = if (is_pending) .initOne(.disabled) else .empty,
    });
    ui.write(if (is_pending) "Signing in…" else "Sign in", .{});
    ui.describe(button, .{ .role = .button, .disabled = is_pending });
    ui.close(button);
    if (ui.wasClicked(button)) is_sent = true;

    look.text(ui, "The demo homeserver signs in demo with the password demo.", look.classes.caption, .{ .width = .fill, .wrap = .words });

    if (is_sent and !is_pending) try state.signIn(model);
}

fn label(ui: *Ui, words: []const u8) void {
    look.text(ui, words, comptime &.{ .named("type-small"), .named("type-strong") }, .{});
}

/// The password entry. Returns whether Enter sent the form from it.
fn passwordEntry(ui: *Ui, state: *State, is_invalid: bool) !bool {
    const classes: []const zui.Tape.Class = if (is_invalid)
        comptime &.{ .named("field"), .named("password"), .named("invalid") }
    else
        comptime &.{ .named("field"), .named("password") };
    const node = ui.open(.{
        .id = .named("password"),
        .direction = .row,
        .align_cross = .center,
        .width = .fill,
        .padding = .symmetric(10, 7),
        .focusable = true,
        .cursor = .text,
        .key_context = .named("password"),
        .classes = classes,
    });
    defer ui.close(node);

    var is_sent = false;
    if (ui.typedText(node)) |typed| {
        try state.password.appendSlice(state.gpa, typed);
        state.touch();
    }
    if (ui.pressedKey(node)) |keystroke| if (keystroke.key == .backspace) {
        removeLast(&state.password, keystroke.mods.ctrl);
        state.touch();
    };
    if (ui.takeAction(node) == keys.actions.sign_in) is_sent = true;

    const is_focused = ui.isFocused(node);
    const count = std.unicode.utf8CountCodepoints(state.password.items) catch state.password.items.len;
    if (count == 0 and !is_focused) {
        look.text(ui, "Password", look.classes.tertiary, .{});
    } else {
        var bullets: [64 * "•".len]u8 = undefined;
        const shown = @min(count, 64);
        for (0..shown) |i| @memcpy(bullets[i * "•".len ..][0.."•".len], "•");
        ui.write(bullets[0 .. shown * "•".len], .{ .size = 14 });
    }
    if (is_focused) {
        ui.close(ui.open(.{ .width = .{ .fixed = 1.5 }, .height = .{ .fixed = 18 }, .classes = comptime &.{.named("caret")} }));
        ui.reportCaret(node, .{ .x = 10 + (@as(f32, @floatFromInt(@min(count, 64))) * 8), .y = 7, .w = 1.5, .h = 18 });
    }
    ui.describe(node, .{ .role = .text_input, .name = "Password" });
    return is_sent;
}

/// Takes the last character off `password`, or all of it for Ctrl with
/// Backspace, as a field takes a word, and leaves no copy in the bytes it
/// drops.
fn removeLast(password: *std.ArrayList(u8), is_all: bool) void {
    var end = password.items.len;
    if (is_all) {
        end = 0;
    } else {
        while (end > 0) {
            end -= 1;
            // A byte that continues a character is 0b10xxxxxx.
            if (password.items[end] & 0xc0 != 0x80) break;
        }
    }
    @memset(password.items[end..], 0);
    password.shrinkRetainingCapacity(end);
}

test "Backspace takes off one character of the password, however many bytes it has" {
    var password: std.ArrayList(u8) = .empty;
    defer password.deinit(std.testing.allocator);
    try password.appendSlice(std.testing.allocator, "pé");
    removeLast(&password, false);
    try std.testing.expectEqualStrings("p", password.items);
    removeLast(&password, true);
    try std.testing.expectEqual(0, password.items.len);
}
