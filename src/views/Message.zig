//! One row of the timeline: the day it begins, when it does, and the
//! message with its sender, the message it replies to, its content, its
//! reactions and its readers. What can be done to it shows as a bar of tools
//! on its corner while the pointer is on it, and as a menu that a right click
//! or `keys.actions.message_menu` opens.

const Message = @This();

const std = @import("std");
const zui = @import("zui");
const icons = @import("icons");
const Ui = zui.Ui;
const Point = zui.geometry.Point;
const Class = zui.Tape.Class;
const Model = @import("../Model.zig");
const Room = Model.Room;
const State = @import("State.zig");
const keys = @import("keys.zig");
const look = @import("look.zig");
const time = @import("time.zig");
const RoomList = @import("RoomList.zig");
const media = @import("../media.zig");
const FileCard = @import("FileCard.zig");
const formatting = @import("formatting.zig");
const Sound = @import("Sound.zig");
const Video = @import("Video.zig");
const pictures = @import("pictures.zig");

opened: Opened = .none,
/// Where the press went down that last dragged a link of the message.
link_grab: Point = .{},

/// What the message has open: its menu, at the point of the window where a
/// press of the right button asked for it, or at its bar when a key did, or
/// the reactions its bar offers.
const Opened = union(enum) { none, menu: ?Point, reactions };

pub const Props = struct {
    model: *Model,
    state: *State,
    room: *Room,
    index: u32,
    revision: u64,
    layout: Layout,
    /// The ways to get a missing key that show below the message: none
    /// but on the last of a run of messages that a key may open.
    key_offers: KeyOffers,
    user_id: []const u8,
    now_ms: i64,
    /// Whether its video plays in the theater, over the window.
    is_watched: bool = false,
    mark: Mark,
};

/// How a message stands among its neighbours, which `Timeline.layoutOf`
/// finds. A row changes for what comes after it and never for what comes
/// before it in a page of older messages, since the list keeps the top of
/// the row at the top in place while the page comes in front of it.
pub const Layout = struct {
    /// It goes on from its sender's message just before.
    is_continuation: bool,
    /// It is the first message of the room's whole history, and the
    /// beginning of the room and its day show above it.
    is_start: bool,
    /// When the message after it begins a new day, that message's time,
    /// whose day a separator below names.
    day_below: ?i64,
    /// It is the last of a run of messages that a key may still open, and
    /// the ways to get the key show below it, once for the run.
    has_key_offers: bool,
};

/// Whether the composer replies to the message or edits it.
pub const Mark = enum { none, replying, editing };

/// The ways this device has to get the key of a message it cannot read.
pub const KeyOffers = struct {
    /// The account has an identity that has not verified this device.
    is_verifiable: bool = false,
    /// The account keeps a key backup behind a recovery key, and this
    /// device does not hold the backup's key.
    is_recoverable: bool = false,

    pub fn of(security: ?Model.Trust.Security) KeyOffers {
        const s = security orelse return .{};
        return .{
            .is_verifiable = s.has_identity and !s.is_verified,
            .is_recoverable = s.has_storage and !s.has_backup,
        };
    }
};

/// What can be done to a message, in the order its bar shows it.
pub const Action = enum {
    copy,
    reply,
    react,
    edit,
    delete,

    /// The id of the action's tool in the bar.
    pub fn id(action: Action) zui.Tape.Id {
        return switch (action) {
            inline else => |known| .named(@tagName(known)),
        };
    }

    fn name(action: Action) []const u8 {
        return switch (action) {
            .copy => "Copy the text",
            .reply => "Reply",
            .react => "React",
            .edit => "Edit",
            .delete => "Delete…",
        };
    }

    fn icon(action: Action) zui.icon.Icon {
        return switch (action) {
            .copy => icons.copy,
            .reply => icons.reply,
            .react => icons.smile,
            .edit => icons.pencil,
            .delete => icons.trash_2,
        };
    }
};

/// The actions that `item` of `r` takes from the account `user_id`: those
/// that its content has and that the room's power levels allow.
fn actionsOf(r: *const Room, item: *const Room.Item, user_id: []const u8) std.EnumSet(Action) {
    const is_own = std.mem.eql(u8, item.sender, user_id);
    const is_sent = item.send_state == .remote;
    const has_body = item.body() != null;
    return .init(.{
        .copy = has_body,
        .reply = is_sent and r.allowed.send and item.isMessage(),
        .react = is_sent and r.allowed.react and item.content != .redacted,
        .edit = is_sent and r.allowed.send and is_own and has_body and item.isText(),
        .delete = is_sent and (if (is_own) r.allowed.redact_own else r.allowed.redact_other) and item.isMessage(),
    });
}

/// The reactions the menu and the bar offer.
pub const quick_reactions = [_][]const u8{ "👍", "❤️", "😂", "🎉", "😮", "🙏" };

/// The width of the column of avatars.
pub const gutter = 44;

/// The width of the gutter at the end of a message, which holds the count
/// and three avatars of its readers.
const receipts_width = 64;

/// How far the bar stands above the top of a message with a head: as far as
/// the readers of the message above.
const bar_rise = 10;
/// The same of a message of one line and no head, which has its own readers
/// under the bar.
const bar_rise_continued = 24;

pub fn render(message: *Message, ui: *Ui, props: Props) !void {
    const r = props.room;
    const item = &r.items.items[props.index];
    const layout = props.layout;
    const outer = ui.open(.{ .width = .fill, .gap = 4, .padding = .{ .top = if (layout.is_continuation) 1 else 8 } });
    defer ui.close(outer);

    if (layout.is_start) {
        const start = ui.open(.{ .width = .fill, .align_cross = .center, .padding = .symmetric(0, 16), .gap = 4, .classes = comptime &.{.named("beginning")} });
        // A paragraph, whose lines the sheet can center.
        const name = ui.openParagraph(.{ .classes = look.classes.title }, .{});
        ui.write(r.name, .{});
        ui.closeParagraph(name);
        look.text(ui, beginning, look.classes.secondary, .{});
        ui.close(start);
        daySeparator(ui, item.ts, props.now_ms, props.state.zone);
    }
    // The separator of the next day closes the row, after whatever the
    // rest of the body declares and closes.
    defer if (layout.day_below) |ts| daySeparator(ui, ts, props.now_ms, props.state.zone);

    if (item.content == .membership) return membershipLine(ui, r, item);

    const classes: []const Class = switch (props.mark) {
        .none => if (message.opened == .none) comptime &.{.named("message")} else comptime &.{ .named("message"), .named("open") },
        .replying => comptime &.{ .named("message"), .named("replying") },
        .editing => comptime &.{ .named("message"), .named("editing") },
    };
    const box = ui.open(.{
        .id = .named("message"),
        .direction = .row,
        .width = .fill,
        .gap = 8,
        .padding = .symmetric(6, 3),
        .position = .relative,
        // Not `clickable`, since a press on what it says may start a
        // selection of its text.
        .focusable = true,
        .key_context = .named("message"),
        .classes = classes,
    });
    defer ui.close(box);
    try typeOn(ui, props.state, r, box);
    if (ui.askedForMenu(box)) |at| message.opened = .{ .menu = at };
    if (ui.takeAction(box) == keys.actions.message_menu) message.opened = .{ .menu = null };

    {
        const side = ui.open(.{ .width = .{ .fixed = gutter }, .align_cross = .center });
        defer ui.close(side);
        if (!layout.is_continuation) {
            const member = r.member(item.sender);
            try look.avatar(ui, props.model.media, .named("avatar"), r.displayName(item.sender), item.sender, if (member) |m| m.avatar else null, 36);
        } else if (item.sender_trust == .unknown_device) {
            // A message that goes on from the one before has no head, so
            // its mark stands in the gutter, by its first line.
            const by_line = ui.open(.{ .padding = .{ .top = 4 } });
            defer ui.close(by_line);
            unknownMark(ui);
        }
    }

    // What the message holds never pushes its readers out of the pane.
    const column = ui.open(.{ .width = .fill, .min_width = .zero, .gap = 4 });
    if (!layout.is_continuation) {
        const head = ui.open(.{ .direction = .row, .gap = 8, .align_cross = .end, .width = .fill });
        look.text(ui, r.displayName(item.sender), look.senderClasses(item.sender), .{ .overflow = .ellipsis, .max_lines = 1 });
        var buffer: [8]u8 = undefined;
        look.text(ui, time.clock(&buffer, item.ts, props.state.zone), comptime &.{ .named("type-micro"), .named("type-tertiary"), .named("type-numeric"), .named("message-time") }, .{});
        if (item.sender_trust == .unknown_device) unknownMark(ui);
        ui.close(head);
    }
    if (item.reply_to) |quoted| quote(ui, r, quoted);
    try message.content(ui, props, item);
    {
        const notes = ui.open(.{ .direction = .row, .gap = 8, .align_cross = .center, .classes = comptime &.{.named("message-notes")} });
        if (item.is_edited) look.text(ui, "(edited)", look.classes.micro, .{});
        if (item.sender_trust) |sender_trust| switch (sender_trust) {
            .unverified => unverifiedMark(ui),
            // Beside the time, or in the gutter: a quiet mark on every
            // message that a new device read from the backup.
            .unknown_device => {},
            .unknown => goneMark(ui),
            .cross_signed, .verified => {},
        };
        switch (item.send_state) {
            .remote => {},
            .sending, .sent => if (props.model.upload(item.event_id)) |sending| if (sending.size != 0) {
                look.print(ui, "Sending… {d}%", .{sending.sent * 100 / sending.size}, look.classes.micro_numeric, .{});
            } else look.text(ui, "Sending…", look.classes.micro, .{}) else look.text(ui, "Sending…", look.classes.micro, .{}),
            .failed => {
                look.text(ui, "Not sent", comptime &.{ .named("type-micro"), .named("type-danger") }, .{});
                const again = look.tool(ui, .named("again"), null, "Try again", .icon_and_name, comptime &.{ .named("tool"), .named("small") });
                if (ui.wasClicked(again)) try props.model.retrySend(r, props.index);
            },
        }
        ui.close(notes);
    }
    if (item.reactions.items.len != 0) try reactions(ui, props, item);
    ui.close(column);

    {
        // Who has read up to here, in a row along the foot of a gutter
        // that every message keeps, as Element shows them, so that they
        // never make a message taller.
        const end = ui.open(.{ .direction = .row, .width = .{ .fixed = receipts_width }, .height = .fill, .align_main = .end, .align_cross = .end, .id = .named("readers"), .classes = comptime &.{.named("readers")} });
        defer ui.close(end);
        try readers(ui, props, item);
    }
    // Declared last, so that it draws over the message.
    try message.bar(ui, props, item);

    if (ui.answerChosen(.named("delete"))) |answer| switch (answer) {
        .chosen => |index| if (index == 1) {
            if (r.findItem(item.event_id)) |at| try props.model.redact(r, at);
        },
        .cancelled => {},
    };
}

/// The bar of tools on the corner of the message, one for each action it
/// takes, with what a tool or `keys.actions.message_menu` opened. The sheet
/// shows it while the pointer is on the message, which runs no body.
fn bar(message: *Message, ui: *Ui, props: Props, item: *const Room.Item) !void {
    const actions = actionsOf(props.room, item, props.user_id);
    if (actions.count() == 0) {
        message.opened = .none;
        return;
    }
    const node = ui.open(.{
        .id = .named("message-bar"),
        .direction = .row,
        .position = .absolute,
        .inset = &.{ .top = .{ .fixed = if (props.layout.is_continuation) -bar_rise_continued else -bar_rise }, .right = .{ .fixed = 6 } },
        .classes = comptime &.{.named("message-bar")},
    });
    ui.describe(node, .{ .role = .toolbar, .name = "Message actions" });
    var pressed: ?Action = null;
    var react: Ui.Node = undefined;
    var shown = actions.iterator();
    while (shown.next()) |action| {
        // It takes no focus, since it hides when the pointer leaves the
        // message, and the menu has the same actions for the keyboard.
        const tool = ui.open(.{ .id = action.id(), .clickable = true, .classes = if (action == .delete)
            comptime &.{ .named("tool"), .named("icon"), .named("destructive") }
        else if (action == .react and message.opened == .reactions)
            comptime &.{ .named("tool"), .named("icon"), .named("on") }
        else
            comptime &.{ .named("tool"), .named("icon") } });
        ui.icon(action.icon(), .{ .size = 16 });
        ui.describe(tool, .{ .role = .button, .name = action.name() });
        ui.tooltip(tool, action.name(), .{});
        ui.close(tool);
        if (ui.wasClicked(tool)) pressed = action;
        if (action == .react) react = tool;
    }
    ui.close(node);
    // Beside the bar and not in it, so that they show without it.
    switch (message.opened) {
        .none => {},
        .menu => |at| try message.menu(ui, props, item, actions, if (at) |point|
            .{ .to = spotAt(ui, point) }
        else
            .{ .to = node, .alignment = .end, .gap = 4 }),
        .reactions => if (actions.contains(.react)) try message.reactionPicker(ui, props, react) else {
            message.opened = .none;
        },
    }
    if (pressed) |action| try message.perform(ui, props, item, action);
}

/// Does `action` to the message, as its tool in the bar and its item in the
/// menu do.
fn perform(message: *Message, ui: *Ui, props: Props, item: *const Room.Item, action: Action) !void {
    message.opened = .none;
    switch (action) {
        .copy => ui.copy(.clipboard, item.body().?),
        .reply => try props.state.replyTo(item.event_id),
        .react => message.opened = .reactions,
        .edit => try props.state.startEdit(item.event_id, switch (item.content) {
            .text, .emote, .notice => |text| text,
            else => unreachable,
        }),
        .delete => ui.chooseAnswer(.named("delete"), .{
            .level = .destructive,
            .message = "Delete this message?",
            .detail = "Everyone in the room sees that a message was deleted.",
            .choices = &.{ .{ .label = "Keep" }, .{ .label = "Delete", .is_destructive = true } },
            .default_choice = 0,
        }),
    }
}

/// The reactions to pick from, beside the bar's tool `anchor`.
fn reactionPicker(message: *Message, ui: *Ui, props: Props, anchor: Ui.Node) !void {
    const node = ui.open(.{
        .id = .named("reaction-picker"),
        .position = .{ .anchored = .{ .to = anchor, .side = .bottom, .alignment = .end, .gap = 6 } },
        .dismiss = .outside_press,
        .key_context = .named("menu"),
        .autofocus = true,
        .padding = .all(4),
        .classes = comptime &.{ .named("frost"), .named("message-menu") },
    });
    defer ui.close(node);
    ui.describe(node, .{ .role = .menu, .name = "Reactions" });
    const is_picked = try pickReaction(ui, props);
    if (is_picked or ui.wasDismissed(node) or ui.takeAction(node) == zui.input.actions.dismiss) message.opened = .none;
}

/// A row of the quick reactions, lit where the account gave one. Returns
/// whether one was picked, which gives it or takes it back.
fn pickReaction(ui: *Ui, props: Props) !bool {
    var is_picked = false;
    const row = ui.open(.{ .id = .named("quick-reactions"), .direction = .row, .width = .fill, .gap = 2, .align_main = .space_between });
    defer ui.close(row);
    for (quick_reactions, 0..) |key, i| {
        const is_on = props.room.hasReaction(props.index, key, props.user_id);
        const chip = ui.open(.{ .id = .index(i), .clickable = true, .focusable = true, .classes = if (is_on) comptime &.{ .named("tool"), .named("icon"), .named("on"), .named("reaction-pick") } else comptime &.{ .named("tool"), .named("icon"), .named("reaction-pick") } });
        ui.write(key, .{ .size = 18 });
        ui.describe(chip, .{ .role = .menu_item, .name = key });
        ui.close(chip);
        if (ui.wasClicked(chip)) {
            try props.model.toggleReaction(props.room, props.index, key);
            is_picked = true;
        }
    }
    return is_picked;
}

/// An element of no size at the point `at` of the window, for a menu or a
/// label to stand at.
fn spotAt(ui: *Ui, at: Point) Ui.Node {
    const spot = ui.open(.{ .id = .named("menu-spot"), .position = .fixed, .inset = &.{ .left = .{ .fixed = at.x }, .top = .{ .fixed = at.y } } });
    ui.close(spot);
    return spot;
}

/// The menu of the message, at `anchor`: the reactions, a copy of the text
/// that is selected in the window, if any is, then those of `actions` that
/// it names.
fn menu(message: *Message, ui: *Ui, props: Props, item: *const Room.Item, actions: std.EnumSet(Action), anchor: zui.style.Anchor) !void {
    const node = ui.open(.{
        .id = .named("menu"),
        .position = .{ .anchored = anchor },
        .dismiss = .outside_press,
        .key_context = .named("menu"),
        .autofocus = true,
        .width = .{ .fixed = 236 },
        .padding = .all(5),
        .classes = comptime &.{ .named("frost"), .named("message-menu") },
    });
    defer ui.close(node);
    ui.describe(node, .{ .role = .menu, .name = "Message" });
    var is_done = ui.wasDismissed(node) or ui.takeAction(node) == zui.input.actions.dismiss;
    if (actions.contains(.react)) {
        const row = ui.open(.{ .width = .fill, .padding = .symmetric(2, 4) });
        defer ui.close(row);
        if (try pickReaction(ui, props)) is_done = true;
    }
    if (is_done) message.opened = .none;
    if (ui.selectedText().len != 0) {
        if (RoomList.menuItem(ui, .named("copy-selection"), icons.copy, "Copy", false)) {
            ui.copy(.clipboard, ui.selectedText());
            message.opened = .none;
        }
    }
    inline for (.{ Action.reply, Action.edit, Action.copy, Action.delete }) |action| if (actions.contains(action)) {
        if (action == .delete) ui.close(ui.open(.{ .width = .fill, .classes = comptime &.{.named("menu-separator")} }));
        if (RoomList.menuItem(ui, .named(@tagName(action)), action.icon(), action.name(), action == .delete)) try message.perform(ui, props, item, action);
    };
}

/// The widest a picture shows in the timeline. A video has its own bounds
/// (`Video.bounds`).
pub const media_width = 320;

/// The widest and the highest a sticker shows.
pub const sticker_size = 192;

/// What the message holds: text with its links, formatted as the sender
/// formatted it, a picture, a sticker, a video, a sound or another file,
/// or a note that it was deleted.
fn content(message: *Message, ui: *Ui, props: Props, item: *const Room.Item) !void {
    const cache = props.model.media;
    switch (item.content) {
        .text, .notice => |text| if (text.formatted) |tree|
            try formatting.write(ui, cache, &message.link_grab, tree, false)
        else
            writeBody(ui, &message.link_grab, text.body, text.language, false),
        .emote => |text| if (text.formatted) |tree|
            try formatting.write(ui, cache, &message.link_grab, tree, true)
        else
            writeBody(ui, &message.link_grab, text.body, text.language, true),
        .image => |image| {
            try picture(ui, props, item, image);
            if (image.caption) |caption| writeBody(ui, &message.link_grab, caption, null, false);
        },
        .sticker => |sticker| try stickerPicture(ui, cache, sticker),
        .file => |attachment| {
            _ = ui.mount(FileCard, .{ .attachment = attachment, .media = cache }, .{ .id = .named("file"), .width = .fill });
            if (attachment.caption) |caption| writeBody(ui, &message.link_grab, caption, null, false);
        },
        .audio => |attachment| {
            _ = ui.mount(Sound, .{ .attachment = attachment, .media = cache }, .{ .id = .named("sound"), .width = .fill });
            if (attachment.caption) |caption| writeBody(ui, &message.link_grab, caption, null, false);
        },
        .video => |attachment| {
            _ = ui.mount(Video, .{
                .attachment = attachment,
                .media = cache,
                .state = props.state,
                .room = props.room.key,
                .event_id = item.event_id,
                .is_watched = props.is_watched,
            }, .{ .id = .named("video"), .width = .fill });
            if (attachment.caption) |caption| writeBody(ui, &message.link_grab, caption, null, false);
        },
        .redacted => look.text(ui, deleted, comptime &.{ .named("type-tertiary"), .named("deleted") }, .{}),
        .unreadable => |why| unreadable(ui, props.model, why, props.key_offers),
        .membership => {},
    }
}

/// Why this device cannot read an encrypted message, and `offers`, what
/// gets the key: verifying this device, and the recovery key that opens
/// the key backup. Each opens its trust page, and when the key comes the
/// message redraws readable.
fn unreadable(ui: *Ui, model: *Model, why: Room.Content.Unreadable, offers: KeyOffers) void {
    const column = ui.open(.{ .id = .named("unreadable"), .direction = .column, .gap = 6, .width = .fill });
    defer ui.close(column);
    const line = ui.open(.{ .direction = .row, .gap = 6, .align_cross = .center, .width = .fill, .classes = look.classes.tertiary });
    ui.icon(icons.lock, .{ .size = 14 });
    look.text(ui, reason(why), look.classes.tertiary, .{ .width = .fill, .wrap = .words });
    ui.describe(line, .{ .role = .status, .name = reason(why) });
    ui.close(line);

    if (!offers.is_verifiable and !offers.is_recoverable) return;
    const trust = &model.trust;
    const row = ui.open(.{ .direction = .row, .width = .{ .percent = 1 }, .gap = 6, .wrap = .wrap, .line_gap = 6 });
    defer ui.close(row);
    const edged: []const Class = comptime &.{ .named("tool"), .named("edged") };
    if (offers.is_verifiable) {
        const verify = look.tool(ui, .named("verify-this"), icons.shield_alert, "Verify this device", .icon_and_name, edged);
        if (ui.wasClicked(verify)) trust.show(.unverified);
    }
    if (offers.is_recoverable) {
        const recover = look.tool(ui, .named("recovery-key"), icons.key_round, "Enter recovery key", .icon_and_name, edged);
        if (ui.wasClicked(recover)) trust.show(.recovery);
    }
}

/// The words that say why this device cannot read a message.
fn reason(why: Room.Content.Unreadable) []const u8 {
    return switch (why) {
        .before_device => "Sent before this device signed in, so this device does not have its key.",
        .missing_key => "The key of this message has not reached this device yet.",
        .later_key => "This device has the key of later messages only, which does not open this one.",
        .withheld => |code| switch (code) {
            .blacklisted => "The sender's device did not share the key of this message: it has blocked this device.",
            .unverified => "The sender's device did not share the key of this message: it shares keys only with verified devices.",
            .unauthorised => "The sender's device did not share the key of this message: this device may not have it.",
            .unavailable => "The sender's device did not share the key of this message: it does not have the key.",
            .no_olm => "The sender's device did not share the key of this message: it could not reach this device securely.",
            .other => "The sender's device did not share the key of this message.",
        },
        .unknown_algorithm => "This message is encrypted in a way this app cannot read.",
        .bad => "This message is damaged, and this device cannot read it.",
    };
}

/// A picture as large as the message says, 320 points wide at most, and a
/// placeholder of its size until it came. Only the placeholder has a face,
/// since a picture shows what lies behind its transparent parts. A click,
/// or Enter while it has the focus, shows it whole, and the focus comes
/// back to it when the viewer closes.
fn picture(ui: *Ui, props: Props, item: *const Room.Item, image: Room.Content.Image) !void {
    const placeholder_classes: []const zui.Tape.Class = comptime &.{ .named("type-tertiary"), .named("placeholder") };
    const shown = image.picture;
    const width: f32, const height: f32 = if (shown.width != 0 and shown.height != 0)
        media.fitWidth(shown.width, shown.height, media_width)
    else
        .{ media_width, 240 };
    var box = pictures.boxWithin(width, height);
    box.radius = .all(12);
    var frame_box = box;
    frame_box.id = .named("picture");
    frame_box.align_main = .center;
    frame_box.align_cross = .center;
    frame_box.clickable = true;
    frame_box.focusable = true;
    frame_box.key_context = look.button_context;
    frame_box.cursor = .pointer;
    frame_box.classes = comptime &.{.named("picture")};
    const frame = ui.open(frame_box);
    {
        // A copy takes the name of an element that is a picture, and the
        // frame is a button.
        var inner_box = box;
        inner_box.align_main = .center;
        inner_box.align_cross = .center;
        const inner = ui.open(inner_box);
        defer ui.close(inner);
        ui.describe(inner, .{ .role = .image, .name = image.name() });
        switch (try pictures.image(ui, props.model.media, shown, pictures.timeline, box, .{ .fit = .cover })) {
            .shown => {},
            .loading => look.text(ui, "Loading the picture…", placeholder_classes, .{}),
            .failed => look.text(ui, "The picture cannot be shown.", placeholder_classes, .{}),
        }
    }
    ui.describe(frame, .{ .role = .button, .name = image.caption orelse image.name() });
    ui.close(frame);
    if (ui.wasClicked(frame)) props.state.view(props.room, item.event_id);
}

/// A sticker at the size its message gives, `sticker_size` at most, with
/// what it says in a tooltip. The words stand in its place until it came,
/// and where it cannot show.
fn stickerPicture(ui: *Ui, cache: ?*media.Cache, sticker: Room.Content.Sticker) !void {
    const shown = sticker.picture;
    const most: [2]f32 = @splat(sticker_size);
    const size = if (shown.width != 0 and shown.height != 0) media.fitWithin(shown.width, shown.height, most) else most;
    const box = pictures.boxWithin(@max(size[0], 1), @max(size[1], 1));
    var frame_box = box;
    frame_box.id = .named("sticker");
    frame_box.align_main = .center;
    frame_box.align_cross = .center;
    // A tooltip's element must take the pointer.
    frame_box.cursor = .help;
    frame_box.classes = comptime &.{.named("sticker")};
    const frame = ui.open(frame_box);
    defer ui.close(frame);
    ui.describe(frame, .{ .role = .image, .name = sticker.body });
    switch (try pictures.image(ui, cache, shown, pictures.sticker, box, .{ .fit = .contain })) {
        .shown => look.tip(ui, frame, sticker.body),
        .loading, .failed => look.text(ui, sticker.body, comptime &.{ .named("type-tertiary"), .named("placeholder") }, .{ .wrap = .words, .overflow = .ellipsis, .max_lines = 4 }),
    }
}

/// Writes `body` as one paragraph, its links underlined and opened with a
/// click, in the forms of `language`, and large when it is a few emoji.
fn writeBody(ui: *Ui, link_grab: *Point, body: []const u8, language: ?[]const u8, is_emote: bool) void {
    const paragraph = ui.openParagraph(.{ .width = .fill, .classes = if (is_emote) comptime &.{ .named("body"), .named("emote") } else comptime &.{.named("body")} }, .{});
    defer ui.closeParagraph(paragraph);
    if (look.spacingOf(language)) |spacing| ui.styleText(.{ .spacing = spacing });
    if (isOnlyEmoji(body)) ui.styleText(.{ .size = 30 });
    var rest = body;
    var link_index: usize = 0;
    while (rest.len != 0) {
        const at = findLink(rest) orelse {
            ui.write(rest, .{ .wrap = .words });
            break;
        };
        if (at.start != 0) ui.write(rest[0..at.start], .{ .wrap = .words });
        const uri = rest[at.start..at.end];
        const link = openLink(ui, link_grab, .index(link_index), uri);
        ui.write(uri, .{ .wrap = .words });
        ui.close(link);
        link_index += 1;
        rest = rest[at.end..];
    }
}

/// Opens a link to `uri` in a line, which the caller writes and closes. A
/// click opens it, and a drag carries `uri` to where it is dropped, on a
/// label under the pointer. `grab` keeps where the drag began.
pub fn openLink(ui: *Ui, grab: *Point, id: zui.Tape.Id, uri: []const u8) Ui.Node {
    const link = ui.open(.{ .id = id, .clickable = true, .draggable = true, .cursor = .pointer, .classes = comptime &.{.named("link")} });
    ui.decorateText(.underline);
    ui.describe(link, .{ .role = .link, .name = uri });
    if (ui.wasClicked(link)) ui.openLink(uri);
    if (ui.dragged(link)) |drag| if (drag.phase == .start) {
        grab.* = drag.start;
        ui.carry(link, uri);
    };
    if (ui.isDragging(link)) dragLabel(ui, grab.*, uri);
    return link;
}

/// The address `uri` that a drag from `grab` carries, on a slip of paper
/// under the pointer.
fn dragLabel(ui: *Ui, grab: Point, uri: []const u8) void {
    const label = ui.open(.{
        .id = .named("drag-label"),
        .position = .{ .anchored = .{ .to = spotAt(ui, grab), .side = .bottom, .alignment = .start, .gap = 20 } },
        .max_width = .{ .fixed = 280 },
        .padding = .symmetric(8, 4),
        .classes = comptime &.{ .named("drag-label"), .named("type-caption") },
    });
    defer ui.close(label);
    ui.write(uri, .{ .wrap = .none, .overflow = .ellipsis, .max_lines = 1 });
    ui.dragPreview(label);
}

/// Puts what the user types while `node`, a part of the timeline, has the
/// focus into the draft of `r`, as Element does.
pub fn typeOn(ui: *Ui, state: *State, r: *const Room, node: Ui.Node) !void {
    const text = ui.typedText(node) orelse return;
    if (!r.allowed.send) return;
    ui.clearSelection();
    try state.typeOn(text);
}

const Span = struct { start: usize, end: usize };

/// The first web address in `text`: from `https://` or `http://` up to the
/// next space, less a stop or a bracket that ends a sentence.
pub fn findLink(text: []const u8) ?Span {
    const https = std.mem.find(u8, text, "https://");
    const http = std.mem.find(u8, text, "http://");
    const start = if (https) |a| (if (http) |b| @min(a, b) else a) else (http orelse return null);
    var end = start;
    while (end < text.len and !std.ascii.isWhitespace(text[end])) end += 1;
    while (end > start and std.mem.findScalar(u8, ".,;:!?)]}'\"", text[end - 1]) != null) end -= 1;
    return .{ .start = start, .end = end };
}

/// Whether `text` is a few emoji and nothing else, which shows large.
pub fn isOnlyEmoji(text: []const u8) bool {
    if (text.len == 0 or text.len > 96) return false;
    const view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    var count: usize = 0;
    while (it.nextCodepoint()) |code_point| {
        switch (code_point) {
            // Joiners, variation selectors, keycaps and the tags of flags
            // only shape the emoji around them.
            ' ', 0x200d, 0xfe0f, 0x20e3, 0xe0020...0xe007f => {},
            0x2600...0x27bf, 0x2b00...0x2bff, 0x1f000...0x1faff => count += 1,
            else => return false,
        }
    }
    return count != 0 and count <= 12;
}

/// The message `event_id` names, quoted above the reply: its sender and its
/// first line.
fn quote(ui: *Ui, r: *const Room, event_id: []const u8) void {
    const node = ui.open(.{ .id = .named("quote"), .width = .fill, .padding = .{ .left = 10, .right = 8, .top = 4, .bottom = 4 }, .gap = 1, .classes = comptime &.{.named("quote")} });
    defer ui.close(node);
    const index = r.findItem(event_id) orelse {
        look.text(ui, not_loaded, look.classes.tertiary, .{});
        return;
    };
    const quoted = r.items.items[index];
    look.text(ui, r.displayName(quoted.sender), look.senderClasses(quoted.sender), .{ .overflow = .ellipsis, .max_lines = 1 });
    var buffer: [quoted_len]u8 = undefined;
    look.quoted(ui, quotedText(quoted, &buffer), 2);
}

/// Two lines of text fit in as many bytes.
const quoted_len = 512;

fn quotedText(quoted: Room.Item, buffer: *[quoted_len]u8) []const u8 {
    return switch (quoted.content) {
        .redacted => deleted,
        else => quoted.plainText(buffer) orelse quoted.summary(buffer),
    };
}

const beginning = "This is the beginning of the room.";
const deleted = "This message was deleted.";
const not_loaded = "In reply to a message not loaded";

/// Writes what a selection over the whole row of the message at `index` of
/// `r` holds, each text on a line of its own, for a copy of rows that the
/// list no longer declares.
pub fn writeSelected(w: *std.Io.Writer, r: *const Room, index: usize, layout: Layout, now_ms: i64, zone: *const time.Zone) std.Io.Writer.Error!void {
    const item = &r.items.items[index];
    var lines: Lines = .{ .w = w };
    var day_buffer: [48]u8 = undefined;
    if (layout.is_start) {
        try lines.add(r.name);
        try lines.add(beginning);
        try lines.add(time.day(&day_buffer, item.ts, now_ms, zone));
    }
    if (item.content == .membership) {
        const change = item.content.membership;
        try lines.start();
        try w.print("{s} {s}", .{ r.changedName(item.sender, change), change.phrase() });
    } else {
        if (!layout.is_continuation) try lines.add(r.displayName(item.sender));
        if (item.reply_to) |event_id| {
            if (r.findItem(event_id)) |at| {
                const quoted = r.items.items[at];
                var buffer: [quoted_len]u8 = undefined;
                try lines.add(r.displayName(quoted.sender));
                try lines.add(quotedText(quoted, &buffer));
            } else try lines.add(not_loaded);
        }
        switch (item.content) {
            .text, .emote, .notice => |text| if (text.formatted) |tree| {
                try lines.start();
                try tree.writePlain(w, .{ .shows_spoilers = true, .cell_separator = '\t' });
            } else try lines.add(text.body),
            .file, .audio => |attachment| {
                try lines.add(attachment.name);
                try lines.add(attachment.caption orelse "");
            },
            .image => |image| {
                try lines.add(image.name());
                try lines.add(image.caption orelse "");
            },
            .video => |attachment| try lines.add(attachment.caption orelse ""),
            .redacted => try lines.add(deleted),
            .unreadable => |why| try lines.add(reason(why)),
            .sticker => |sticker| try lines.add(sticker.body),
            .membership => unreachable,
        }
    }
    if (layout.day_below) |ts| try lines.add(time.day(&day_buffer, ts, now_ms, zone));
}

const Lines = struct {
    w: *std.Io.Writer,
    is_first: bool = true,

    fn start(lines: *Lines) std.Io.Writer.Error!void {
        if (!lines.is_first) try lines.w.writeByte('\n');
        lines.is_first = false;
    }

    fn add(lines: *Lines, text: []const u8) std.Io.Writer.Error!void {
        if (text.len == 0) return;
        try lines.start();
        try lines.w.writeAll(text);
    }
};

/// The reactions under the message: each key and how many gave it, lit
/// where the account did. A click gives or takes back the account's.
fn reactions(ui: *Ui, props: Props, item: *const Room.Item) !void {
    const row = ui.open(.{ .id = .named("reactions"), .direction = .row, .width = .{ .percent = 1 }, .wrap = .wrap, .gap = 4, .line_gap = 4 });
    defer ui.close(row);
    for (item.reactions.items, 0..) |reaction, i| {
        const is_on = props.room.hasReaction(props.index, reaction.key, props.user_id);
        // Giving a reaction sends one, and taking it back deletes it, as the
        // room's power levels allow.
        const is_allowed = if (is_on) props.room.allowed.redact_own else props.room.allowed.react;
        const chip = ui.open(.{ .id = .index(i), .clickable = is_allowed, .focusable = is_allowed, .key_context = look.button_context, .classes = if (is_on) comptime &.{ .named("chip"), .named("on"), .named("reaction") } else comptime &.{ .named("chip"), .named("reaction") } });
        ui.write(reaction.key, .{ .size = 15 });
        ui.print("{d}", .{reaction.senders.items.len}, .{});
        var buffer: [96]u8 = undefined;
        ui.describe(chip, .{ .role = .toggle_button, .name = std.mem.print(&buffer, "{s}, {d}", .{ reaction.key, reaction.senders.items.len }) catch reaction.key });
        ui.close(chip);
        if (ui.wasClicked(chip)) try props.model.toggleReaction(props.room, props.index, reaction.key);
    }
}

/// Who has read up to this message, besides the account: how many more
/// than three, then up to three small avatars, which the sheet overlaps.
fn readers(ui: *Ui, props: Props, item: *const Room.Item) !void {
    const r = props.room;
    const user_id = props.user_id;
    const shown_max = 3;
    var others: usize = 0;
    for (item.readers.items) |reader| {
        if (!std.mem.eql(u8, reader, user_id)) others += 1;
    }
    if (others > shown_max) look.print(ui, "+{d}", .{others - shown_max}, comptime &.{ .named("type-micro"), .named("type-tertiary"), .named("type-numeric"), .named("readers-more") }, .{});
    var shown: usize = 0;
    for (item.readers.items) |reader| {
        if (shown == shown_max) break;
        if (std.mem.eql(u8, reader, user_id)) continue;
        const member = r.member(reader);
        try look.avatar(ui, props.model.media, .index(shown), r.displayName(reader), reader, if (member) |m| m.avatar else null, 16);
        shown += 1;
    }
}

/// The mark of a message whose device its sender has not verified.
fn unverifiedMark(ui: *Ui) void {
    const node = ui.open(.{ .id = .named("unverified"), .cursor = .help, .direction = .row, .align_cross = .center, .gap = 3, .classes = comptime &.{ .named("trust-mark"), .named("warning"), .named("type-micro") } });
    defer ui.close(node);
    ui.icon(icons.shield_alert, .{ .size = 12 });
    ui.write("Unverified device", .{});
    ui.describe(node, .{ .role = .status, .name = "Sent from a device that its owner has not verified" });
    ui.tooltip(node, "Its sender has not verified the device that sent it", .{});
}

/// The mark of a message whose key came from the key backup or another
/// device, which names no device that sent it: a small grey shield, as
/// Element marks such a message, since a device that signed in anew reads
/// its whole history this way. A tooltip's element must take the help
/// cursor.
fn unknownMark(ui: *Ui) void {
    const node = ui.open(.{ .id = .named("unknown-device"), .cursor = .help, .classes = comptime &.{ .named("trust-mark"), .named("quiet") } });
    defer ui.close(node);
    ui.icon(icons.shield_alert, .{ .size = 12 });
    ui.describe(node, .{ .role = .status, .name = "Sender not confirmed: this device cannot confirm which device sent it" });
    ui.tooltip(node, "Sender not confirmed. Its key came from your backup or another device, so this device cannot confirm which device sent it.", .{});
}

/// The mark of a message whose sending device is not among its sender's
/// devices that this device knows: one that signed out since, or one it
/// never saw.
fn goneMark(ui: *Ui) void {
    const node = ui.open(.{ .id = .named("gone-device"), .cursor = .help, .direction = .row, .align_cross = .center, .gap = 3, .classes = comptime &.{ .named("trust-mark"), .named("warning"), .named("type-micro") } });
    defer ui.close(node);
    ui.icon(icons.shield_alert, .{ .size = 12 });
    ui.write("Unknown device", .{});
    ui.describe(node, .{ .role = .status, .name = "Encrypted by a deleted or unknown device" });
    ui.tooltip(node, "Encrypted by a deleted or unknown device", .{});
}

/// A line across the timeline that names the day of `ts`.
fn daySeparator(ui: *Ui, ts: i64, now_ms: i64, zone: *const time.Zone) void {
    var buffer: [48]u8 = undefined;
    const separator = ui.open(.{ .direction = .row, .width = .fill, .align_cross = .center, .gap = 10, .padding = .symmetric(0, 8), .classes = comptime &.{.named("day")} });
    defer ui.close(separator);
    ui.close(ui.open(.{ .width = .fill, .height = .{ .fixed = 1 }, .classes = comptime &.{.named("day-line")} }));
    look.text(ui, time.day(&buffer, ts, now_ms, zone), look.classes.caption, .{});
    ui.close(ui.open(.{ .width = .fill, .height = .{ .fixed = 1 }, .classes = comptime &.{.named("day-line")} }));
    ui.describe(separator, .{ .role = .separator });
}

/// A line that says who joined or left.
fn membershipLine(ui: *Ui, r: *const Room, item: *const Room.Item) void {
    const change = item.content.membership;
    const line = ui.open(.{ .width = .fill, .align_cross = .center, .padding = .symmetric(0, 4) });
    defer ui.close(line);
    look.print(ui, "{s} {s}", .{ r.changedName(item.sender, change), change.phrase() }, look.classes.caption, .{});
}

test "a message this device cannot read says why, and offers the key once for a run" {
    const Shell = @import("Shell.zig");
    var proof: Shell.Proof = undefined;
    try proof.init(std.testing.allocator);
    defer proof.deinit();
    try proof.source.signInNow(&proof.model, proof.now_ms);
    try proof.state.show(proof.model.roomById("!security:example.org").?);
    // A device that is not verified, of an account with a backup.
    proof.model.trust.setSecurity(.{ .has_identity = true, .has_storage = true }, &.{});
    try proof.open();
    const w = proof.driver;
    try w.expectText(reason(.before_device));
    try w.expectText(reason(.missing_key));
    try w.expectText(reason(.later_key));
    try w.expectText(reason(.{ .withheld = .unverified }));
    try w.expectText(reason(.bad));
    // Both messages that a key may open share one row of offers, and a
    // second would make the target ambiguous.
    _ = try w.find(.{ .id = .named("verify-this") });
    try w.click(.{ .id = .named("recovery-key") });
    try std.testing.expectEqual(Model.Trust.Step.recovery, proof.model.trust.step);
    proof.model.trust.show(.none);

    // Once the device is verified and holds the backup's key, nothing is
    // left to offer, and the row redraws without the offers.
    proof.model.trust.setSecurity(.{ .has_identity = true, .is_verified = true, .has_storage = true, .has_backup = true }, &.{});
    try proof.wait(0);
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("recovery-key") }));
    try std.testing.expectError(error.TargetNotFound, w.find(.{ .id = .named("verify-this") }));
}

test "a link is found up to its end, without the stop after it" {
    const text = "Read https://ziglang.org/documentation/master/. Then build.";
    const span = findLink(text).?;
    try std.testing.expectEqualStrings("https://ziglang.org/documentation/master/", text[span.start..span.end]);
    try std.testing.expectEqual(null, findLink("no links here"));
}

test "a few emoji show large, and words with emoji do not" {
    try std.testing.expect(isOnlyEmoji("🎉🎉🎉"));
    try std.testing.expect(isOnlyEmoji("🥳 🎂 🍰 🎈"));
    try std.testing.expect(isOnlyEmoji("👩‍💻👨‍💻 🧑🏽‍🚀 🏳️‍🌈 ❤️‍🔥"));
    try std.testing.expect(!isOnlyEmoji("Sorry, wrong room 😅"));
    try std.testing.expect(!isOnlyEmoji(""));
}
