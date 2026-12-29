//! A short form in a popover that hangs from the tool that opens it: a
//! title, one field, the send button, and why the last one failed. It keeps
//! nothing: the caller keeps whether it is open and the field's text, and
//! acts on the `Result`.

const std = @import("std");
const zui = @import("zui");
const Ui = zui.Ui;
const Model = @import("../Model.zig");
const State = @import("State.zig");
const look = @import("look.zig");

pub const Options = struct {
    /// The popover's id among the caller's elements.
    id: zui.Tape.Id,
    /// The tool it hangs from.
    anchor: zui.Tape.Node,
    /// The end of the tool that the form keeps to.
    alignment: zui.style.Anchor.Alignment = .start,
    title: []const u8,
    placeholder: []const u8,
    /// The button's label, and what it says while the source answers.
    action: []const u8,
    pending_action: []const u8,
    /// The model's state of the form.
    form: Model.Form,
};

pub const Result = struct {
    /// The user sent the form, with Enter or the button, while the source
    /// was not answering the last one.
    is_sent: bool = false,
    /// The user changed the text.
    is_edited: bool = false,
    /// The user closed the form, with Escape or a press outside it.
    is_closed: bool = false,
};

/// Declares the form over the window. `text` holds the field's text.
pub fn render(ui: *Ui, text: *State.Text, gpa: std.mem.Allocator, options: Options) Result {
    const popover = ui.open(.{
        .id = options.id,
        .position = .{ .anchored = .{ .to = options.anchor, .side = .bottom, .alignment = options.alignment, .gap = look.nub_gap } },
        .dismiss = .outside_press,
        .key_context = .named("popover"),
        .autofocus = true,
        .width = .{ .fixed = 300 },
        .padding = .all(14),
        .gap = 10,
        .classes = if (options.alignment == .end) look.classes.popover_end else look.classes.popover_start,
    });
    defer ui.close(popover);
    ui.describe(popover, .{ .role = .dialog, .name = options.title });
    var result: Result = .{ .is_closed = ui.wasDismissed(popover) or ui.takeAction(popover) == zui.input.actions.dismiss };

    look.text(ui, options.title, look.classes.title, .{});
    const field = ui.textField(.named("field"), &text.field, .{
        .text = &text.bytes,
        .gpa = gpa,
        .placeholder = options.placeholder,
        .classes = look.classes.field,
        .invalid = options.form.failure != null,
    });
    ui.describe(field.node, .{ .role = .text_input, .name = options.title });
    result.is_edited = field.changed;

    if (options.form.failure) |failure| {
        const why = ui.open(.{ .id = .named("failure"), .width = .fill, .classes = comptime &.{ .named("type-danger"), .named("type-small") } });
        ui.write(failure.message(), .{ .width = .fill, .wrap = .words });
        ui.describe(why, .{ .role = .alert });
        ui.close(why);
    }

    const is_pending = options.form.is_pending;
    const is_empty = std.mem.trim(u8, text.bytes.items, " ").len == 0;
    const is_disabled = is_pending or is_empty;
    const button = ui.open(.{
        .id = .named("send"),
        .width = .fill,
        .clickable = !is_disabled,
        .focusable = !is_disabled,
        .classes = look.classes.droplet,
        .states = if (is_disabled) .initOne(.disabled) else .empty,
    });
    ui.write(if (is_pending) options.pending_action else options.action, .{});
    ui.describe(button, .{ .role = .button, .disabled = is_disabled });
    ui.close(button);

    result.is_sent = !is_disabled and (field.submitted or ui.wasClicked(button));
    return result;
}
