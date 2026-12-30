//! The app's actions and the keys that start them, so that every action a
//! pointer reaches a keyboard reaches too. The window takes `keymap`.

const zui = @import("zui");
const Action = zui.input.Action;
const Room = @import("../Room.zig");

pub const actions = struct {
    /// Puts the focus in the room list's filter.
    pub const find_room: Action = .named("chat.find_room");
    pub const next_room: Action = .named("chat.next_room");
    pub const previous_room: Action = .named("chat.previous_room");
    pub const toggle_members: Action = .named("chat.toggle_members");
    /// Asks whether to leave the room shown.
    pub const leave_room: Action = .named("chat.leave_room");
    /// Goes back from the room to the list, in a narrow window.
    pub const back: Action = .named("chat.back");
    /// Drops the reply or the edit of the composer.
    pub const cancel_draft: Action = .named("chat.cancel_draft");
    /// Move through the emoticons the composer offers, put the one chosen
    /// in the draft, and close the list.
    pub const next_emoticon: Action = .named("chat.next_emoticon");
    pub const previous_emoticon: Action = .named("chat.previous_emoticon");
    pub const pick_emoticon: Action = .named("chat.pick_emoticon");
    pub const close_emoticons: Action = .named("chat.close_emoticons");
    /// Move over the stickers of the picker.
    pub const sticker_left: Action = .named("chat.sticker_left");
    pub const sticker_right: Action = .named("chat.sticker_right");
    pub const sticker_up: Action = .named("chat.sticker_up");
    pub const sticker_down: Action = .named("chat.sticker_down");
    /// Opens the menu of the message that has the focus.
    pub const message_menu: Action = .named("chat.message_menu");
    pub const show_keys: Action = .named("chat.show_keys");
};

/// Shows a room: the one at `place` in the list, from 0, or the one with
/// `key` when it is set.
pub const JumpToRoom = struct {
    pub const action_name = "chat.jump_to_room";
    place: u32 = 0,
    key: ?Room.Key = null,
};

/// The bindings: zui's own, a text field's, a text area's, Enter to send,
/// and the app's. zui's player takes its own keys while it has the focus.
pub const keymap = zui.input.default_keymap ++ zui.field.keymap ++ zui.field.area_keymap ++ zui.field.enter_sends ++ zui.video.controls.keymap ++ zui.slider.keymap ++ zui.input.keymap(.{
    .{ "ctrl+k", actions.find_room },
    .{ "alt+down", actions.next_room },
    .{ "alt+up", actions.previous_room },
    .{ "ctrl+page_down", actions.next_room },
    .{ "ctrl+page_up", actions.previous_room },
    .{ "alt+1", JumpToRoom{ .place = 0 } },
    .{ "alt+2", JumpToRoom{ .place = 1 } },
    .{ "alt+3", JumpToRoom{ .place = 2 } },
    .{ "alt+4", JumpToRoom{ .place = 3 } },
    .{ "alt+5", JumpToRoom{ .place = 4 } },
    .{ "alt+6", JumpToRoom{ .place = 5 } },
    .{ "alt+7", JumpToRoom{ .place = 6 } },
    .{ "alt+8", JumpToRoom{ .place = 7 } },
    .{ "alt+9", JumpToRoom{ .place = 8 } },
    .{ "ctrl+i", actions.toggle_members },
    .{ "ctrl+shift+l", actions.leave_room },
    .{ "alt+left", actions.back },
    .{ "ctrl+/", actions.show_keys },
    .{ "escape", actions.cancel_draft, "composer" },
    // The draft keeps the focus while the composer offers emoticons, so
    // these stand at the text area's own level, where the later wins.
    .{ "down", actions.next_emoticon, "emoticons zui.text_area" },
    .{ "up", actions.previous_emoticon, "emoticons zui.text_area" },
    .{ "enter", actions.pick_emoticon, "emoticons zui.text_area" },
    .{ "tab", actions.pick_emoticon, "emoticons zui.text_area" },
    .{ "escape", actions.close_emoticons, "emoticons zui.text_area" },
    // The picker's field keeps the focus too, and gives up the caret keys
    // that move by one letter.
    .{ "left", actions.sticker_left, "stickers zui.field" },
    .{ "right", actions.sticker_right, "stickers zui.field" },
    .{ "up", actions.sticker_up, "stickers zui.field" },
    .{ "down", actions.sticker_down, "stickers zui.field" },
    .{ "ctrl+shift+v", zui.input.actions.paste_text, "timeline" },
    .{ "shift+f10", actions.message_menu, "message" },
    .{ "enter", actions.message_menu, "message" },
    // A button or a menu inside a message, such as its picture, an offer
    // under it or its own menu, takes Enter before the message around it,
    // since the deepest context wins. `look.tool` names its buttons so.
    .{ "enter", zui.input.actions.activate, "button" },
    .{ "enter", zui.input.actions.activate, "menu" },
    // A click on the plain text of a popover takes the focus out of it, and
    // Escape closes it all the same, as HTML's light dismiss does.
    .{ "escape", zui.input.actions.dismiss },
    .{ "escape", zui.input.actions.dismiss, "menu" },
    .{ "escape", zui.input.actions.dismiss, "popover" },
    .{ "down", zui.input.actions.focus_next, "menu" },
    .{ "up", zui.input.actions.focus_prev, "menu" },
    .{ "down", zui.input.actions.focus_next, "rooms" },
    .{ "up", zui.input.actions.focus_prev, "rooms" },
});

/// What the keys window lists: each binding a person may want, and what it
/// does.
pub const help = [_][2][]const u8{
    .{ "Ctrl+K", "Find a room" },
    .{ "Alt+↑ / Alt+↓", "Previous or next room" },
    .{ "Alt+1 … Alt+9", "The room at that place" },
    .{ "Ctrl+I", "Show or hide the members" },
    .{ "Ctrl+Shift+L", "Leave the room" },
    .{ "Alt+←", "Back to the list (narrow window)" },
    .{ "Enter", "Send, or open a message's menu" },
    .{ "Shift+Enter", "New line" },
    .{ ":name", "Find a custom emoticon" },
    .{ "Escape", "Stop replying or editing" },
    .{ "Ctrl+C", "Copy the selected text" },
    .{ "Ctrl+V", "Paste text, a picture or files" },
    .{ "Ctrl+Shift+V", "Paste without formatting" },
    .{ "F", "A video over the whole window, or back" },
    .{ "Tab", "Next control" },
    .{ "Ctrl+/", "These keys" },
};
