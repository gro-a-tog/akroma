//! The sign-in form: the homeserver, the user and the password, the button
//! that sends them, and why the last try failed. The password is a field
//! that hides what it holds, as HTML's `<input type=password>` does.

const zui = @import("zui");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const State = @import("State.zig");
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
    // The page is never taller than the window, so the card scrolls what does
    // not fit instead of making the page grow.
    const page = ui.open(.{ .width = .fill, .height = .fill, .min_height = .zero, .align_main = .center, .align_cross = .center, .padding = .all(24) });
    defer ui.close(page);
    const card = ui.open(.{
        .id = .named("card"),
        .width = .{ .fixed = 380 },
        .gap = 14,
        .classes = comptime &.{ .named("sign-in"), .named("glass") },
    });
    defer ui.close(card);

    if (model.sign_in.is_in_use) {
        look.text(ui, "Akroma is already open", look.classes.page_title, .{});
        const note = ui.open(.{ .id = .named("in-use"), .width = .fill, .classes = look.classes.secondary });
        ui.write("One Akroma at a time can use your account. It opens here as soon as the other one closes.", .{ .width = .fill, .wrap = .words });
        ui.describe(note, .{ .role = .status });
        ui.close(note);
        return;
    }

    if (model.sign_in.is_restoring) {
        // The account of the last run opens from its store, which takes a
        // moment, and asks for nothing.
        look.text(ui, "Opening your account…", look.classes.page_title, .{});
        const note = ui.open(.{ .id = .named("restoring"), .width = .fill, .classes = look.classes.secondary });
        ui.write(if (model.sign_in.is_encrypting)
            "Akroma encrypts the messages it saved on this computer. This happens once, and takes longer the more there are."
        else
            "Your rooms show as soon as they are read from this computer.", .{ .width = .fill, .wrap = .words });
        ui.describe(note, .{ .role = .status });
        ui.close(note);
        return;
    }

    look.text(ui, "Sign in to Matrix", look.classes.page_title, .{});
    look.text(ui, "Your homeserver keeps your account and your rooms.", look.classes.secondary, .{ .width = .fill, .wrap = .words });
    if (model.sign_in.unopened) |unopened| {
        const note = ui.open(.{ .id = .named("kept"), .width = .fill, .classes = comptime &.{ .named("type-danger"), .named("type-small") } });
        ui.write(unopened.message(), .{ .width = .fill, .wrap = .words });
        ui.write("It is still here: close Akroma and open it again to try once more. Signing in here replaces it and its encryption keys.", .{ .width = .fill, .wrap = .words });
        ui.describe(note, .{ .role = .alert });
        ui.close(note);
    }

    var is_sent = false;
    const is_refused = model.sign_in.failure == .refused;
    label(ui, "Homeserver");
    const homeserver = ui.textField(.named("homeserver"), &state.homeserver.field, .{
        .text = &state.homeserver.bytes,
        .gpa = state.gpa,
        .placeholder = "example.org",
        .classes = look.classes.field,
    });
    if (homeserver.submitted) is_sent = true;
    label(ui, "User");
    const user = ui.textField(.named("user"), &state.user.field, .{
        .text = &state.user.bytes,
        .gpa = state.gpa,
        .placeholder = "@you:example.org",
        .classes = look.classes.field,
        .invalid = is_refused,
    });
    if (user.submitted) is_sent = true;
    label(ui, "Password");
    const password = ui.textField(.named("password"), &state.password.field, .{
        .text = &state.password.bytes,
        .gpa = state.gpa,
        .placeholder = "Password",
        .classes = look.classes.field,
        .invalid = is_refused,
        .is_secret = true,
    });
    if (password.submitted) is_sent = true;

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

    if (model.sign_in.hint) |hint| look.text(ui, hint, look.classes.caption, .{ .width = .fill, .wrap = .words });

    if (is_sent and !is_pending) try state.signIn(model);
}

fn label(ui: *Ui, words: []const u8) void {
    look.text(ui, words, comptime &.{ .named("type-small"), .named("type-strong") }, .{});
}
