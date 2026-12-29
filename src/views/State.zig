//! What the views keep between frames that is not the model's: the forms'
//! text, the room shown, the room filter, the draft, and the video in the
//! theater. The program owns it beside the model. A view changes it in an
//! event pass through the calls below, each of which moves `revision`.

const State = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const zui = @import("zui");
const Model = @import("../Model.zig");
const Room = Model.Room;
const playing = @import("playing.zig");
const Zone = @import("Zone.zig");
const Completion = @import("Completion.zig");
const StickerPicker = @import("StickerPicker.zig");
const PackEditor = @import("PackEditor.zig");
const PackPage = @import("PackPage.zig");

gpa: Allocator,
revision: u64 = 0,
/// The wall clock, in milliseconds since the epoch, to the minute, which
/// the program sets so that the times of today read "Today".
now_ms: i64 = 0,
/// The zone whose clocks the times show, which the program loads and
/// which outlives the state.
zone: *const Zone = &Zone.utc,
/// The room shown, or null for none.
shown: ?Room.Key = null,
/// Whether the members of the room shown show beside it.
is_members_shown: bool = false,
/// Whether the user looks for a room, for which a narrow window shows the
/// list over what stands in its place.
is_finding: bool = false,
/// Whether the list of keys shows.
is_keys_shown: bool = false,
is_security_shown: bool = false,
/// Whether the user closed the `security_page.plainStoreBanner` of this run,
/// which the next launch shows again.
is_plain_store_dismissed: bool = false,
/// The sign-in form.
homeserver: Text = .{},
user: Text = .{},
/// The password, whose bytes the field zeroes as an edit lets them go.
/// `forgetPassword` zeroes the rest once the user is signed in, and
/// `deinit` before it frees them.
password: Text = .{},
/// The password, recovery key or passphrase that the trust page asks
/// for, which `forgetSecret` zeroes as soon as the model took its copy,
/// and whether the recovery step takes a passphrase rather than the key.
secret: Text = .{},
is_passphrase: bool = false,
/// The name of the room the user makes, and whom the user invites.
room_name: Text = .{},
invitee: Text = .{},
/// The text of the room list's filter, and the joined rooms whose names
/// hold it, which the list fills as it renders.
filter: Text = .{},
matches: std.ArrayList(*Room) = .empty,
/// What the composer shows, and the room it is for: the one shown last.
draft: Draft,
draft_room: ?Room.Key = null,
/// What the user left unsent in the other rooms, none of it empty. A
/// sign-out forgets it.
drafts: std.array_hash_map.Auto(Room.Key, Draft) = .empty,
/// The rooms whose drafts changed since `keepDrafts` handed them over.
unkept: std.array_hash_map.Auto(Room.Key, void) = .empty,
/// When the draft shown has rested, or null until `keepDrafts` saw its last
/// change.
draft_due_ms: ?i64 = null,
/// Whether the draft shown gave up what it held to a message, so that it
/// goes to the source before that message does.
is_draft_sent: bool = false,
stickers: StickerPicker,
/// The element that `Shell` gives the focus to, once the panes and the
/// dialogs have run.
focus: Focus = .none,
/// The message whose picture the viewer shows whole, over the window.
viewing: ?Viewing = null,
/// A picture pasted into the composer or files dropped on it, which a
/// dialog asks about before they are sent, and how many there were, which
/// names each picture to zui.
pasted: ?Pasted = null,
pastes: u32 = 0,
/// The room whose packs the dialog of packs shows, the pack it edits, and
/// the rows of its list, which it fills as it renders. The editor stays
/// after the dialog closed while the server takes its pack.
packs_room: ?Room.Key = null,
pack_editor: ?PackEditor = null,
pack_rows: std.ArrayList(PackPage.Row) = .empty,
/// How many pictures the editors had, which numbers each.
pack_pictures: u32 = 0,
/// The video that the theater shows over the whole window, with the player
/// that its message's view handed over, until that view takes it back.
watching: ?Watching = null,

/// A field's text and its caret, as `zui.Ui.textField` takes them.
pub const Text = struct {
    bytes: std.ArrayList(u8) = .empty,
    field: zui.edit.Field = .{},

    /// Empties the text and puts the caret at its start.
    pub fn clear(text: *Text) void {
        text.bytes.clearRetainingCapacity();
        text.field = .{};
    }

    /// Replaces the text with `bytes`, with the caret at its end.
    pub fn set(text: *Text, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        text.bytes.clearRetainingCapacity();
        try text.bytes.appendSlice(gpa, bytes);
        text.field = .{ .caret = bytes.len, .anchor = bytes.len };
    }

    pub fn deinit(text: *Text, gpa: Allocator) void {
        text.bytes.deinit(gpa);
    }
};

/// What the composer holds for one room.
pub const Draft = struct {
    text: Text = .{},
    /// The emoticons that the text names, and those the composer offers.
    emoticons: Completion,
    /// The message it replies to or edits, by event id, which the model
    /// keeps. At most one of the two is set.
    reply_to: ?[]const u8 = null,
    editing: ?[]const u8 = null,

    fn init(gpa: Allocator) Draft {
        return .{ .emoticons = .init(gpa) };
    }

    fn deinit(draft: *Draft, gpa: Allocator) void {
        draft.text.deinit(gpa);
        draft.emoticons.deinit();
        draft.* = undefined;
    }

    fn isEmpty(draft: *const Draft) bool {
        return draft.unsent().isEmpty();
    }

    /// What of it the source keeps, in slices of the draft's memory.
    fn unsent(draft: *const Draft) Model.Draft {
        return .{
            .text = draft.text.bytes.items,
            .caret = draft.text.field.caret,
            .anchor = draft.text.field.anchor,
            .emoticons = draft.emoticons.picks.items,
            .reply_to = draft.reply_to,
            .editing = draft.editing,
        };
    }

    /// Makes an empty draft what `kept` was.
    fn restore(draft: *Draft, gpa: Allocator, kept: Model.Draft) Allocator.Error!void {
        try draft.text.set(gpa, kept.text);
        draft.text.field = .{ .caret = kept.caret, .anchor = kept.anchor };
        try draft.emoticons.restore(kept.emoticons);
        draft.reply_to = kept.reply_to;
        draft.editing = kept.editing;
    }

    fn clear(draft: *Draft) void {
        draft.text.clear();
        draft.emoticons.clear();
        draft.reply_to = null;
        draft.editing = null;
    }
};

/// How long a draft rests before `keepDrafts` hands it over.
pub const draft_rest_ms = 1000;

pub const Focus = enum { none, filter, composer };

/// A picture pasted into the composer of `room`, or files dropped on it,
/// whose bytes the state owns. Once the person chose to send it, the program
/// takes it with `takeConfirmedPaste` and sends a picture from a file, since
/// a body has no `Io`.
pub const Pasted = struct {
    room: Room.Key,
    /// Which format the bytes are in: one of `zui.desktop.pictures`, or
    /// `.files` where they are paths, as `files` reads them.
    format: zui.desktop.Content,
    bytes: []u8,
    /// Which paste it was, from 0, so that the dialog hands zui each
    /// picture under a key of its own.
    serial: u32,
    is_confirmed: bool = false,

    /// The paths, or null for a picture.
    pub fn files(pasted: Pasted) ?zui.desktop.Paths {
        return if (pasted.format == .files) .{ .bytes = pasted.bytes } else null;
    }

    /// The name a picture goes under, which the room reads as the
    /// message's.
    pub fn name(pasted: Pasted) []const u8 {
        return switch (pasted.format) {
            .jpeg => "Pasted picture.jpg",
            .webp => "Pasted picture.webp",
            .gif => "Pasted picture.gif",
            .png, .text, .files => "Pasted picture.png",
        };
    }
};

/// A message whose picture the viewer shows, by its room and event id,
/// which the model keeps.
pub const Viewing = struct {
    room: Room.Key,
    event_id: []const u8,
};

/// A video that its message's view handed to the theater, by its room and
/// event id, which the model keeps, with its player and the hold on its
/// bytes. The theater shows it while `is_shown`, and then the view of its
/// message takes it back (`takeWatching`), whether the view that handed it
/// over or one mounted for the message since.
pub const Watching = struct {
    room: Room.Key,
    event_id: []const u8,
    player: *zui.video.Player,
    held: ?playing.Held,
    is_shown: bool = true,

    /// Destroys the player and then lets the cache free its bytes, as a
    /// video's view does as it goes.
    fn deinit(watching: Watching) void {
        watching.player.destroy();
        if (watching.held) |held| held.release();
    }
};

pub fn init(gpa: Allocator) Allocator.Error!State {
    var state: State = .{ .gpa = gpa, .draft = .init(gpa), .stickers = .init(gpa) };
    errdefer state.deinit();
    try state.homeserver.set(gpa, "example.org");
    return state;
}

pub fn deinit(state: *State) void {
    state.homeserver.deinit(state.gpa);
    state.user.deinit(state.gpa);
    state.forgetPassword();
    state.password.deinit(state.gpa);
    state.forgetSecret();
    state.secret.deinit(state.gpa);
    state.room_name.deinit(state.gpa);
    state.invitee.deinit(state.gpa);
    state.filter.deinit(state.gpa);
    state.matches.deinit(state.gpa);
    state.draft.deinit(state.gpa);
    for (state.drafts.values()) |*draft| draft.deinit(state.gpa);
    state.drafts.deinit(state.gpa);
    state.unkept.deinit(state.gpa);
    state.stickers.deinit();
    if (state.pack_editor) |*editor| editor.deinit();
    state.pack_rows.deinit(state.gpa);
    // A video that no view took back. The window that showed it is gone.
    if (state.watching) |watching| watching.deinit();
    state.dropPaste();
    state.* = undefined;
}

/// Marks the state changed, so that the views that read it run again.
pub fn touch(state: *State) void {
    state.revision +%= 1;
}

/// Shows `r` with what the user left unsent in it.
pub fn show(state: *State, r: *Room) Allocator.Error!void {
    if (state.is_finding) {
        state.is_finding = false;
        state.touch();
    }
    state.focus = .composer;
    if (state.shown == r.key) return;
    try state.openDraft(r);
    state.shown = r.key;
    state.stickers.close();
    state.touch();
}

/// Puts the draft of `r` in the composer, from this run or the last, and
/// keeps the one it takes the place of for its own room.
fn openDraft(state: *State, r: *Room) Allocator.Error!void {
    const key = r.key;
    if (state.draft_room == key) return;
    if (state.draft_room) |other| if (!state.draft.isEmpty()) {
        // What it offers points into packs that may go before it shows again.
        state.draft.emoticons.close();
        try state.drafts.putNoClobber(state.gpa, other, state.draft);
        state.draft = .init(state.gpa);
    };
    if (state.drafts.fetchSwapRemove(key)) |kept| {
        state.draft.deinit(state.gpa);
        state.draft = kept.value;
    } else {
        state.draft.clear();
        if (r.draft) |kept| {
            r.draft = null;
            try state.draft.restore(state.gpa, kept);
        }
    }
    state.draft_room = key;
    state.draft_due_ms = null;
    state.is_draft_sent = false;
}

/// Marks the draft shown changed, in its text, its caret or its message,
/// which `keepDrafts` hands over once it rests.
pub fn touchDraft(state: *State) Allocator.Error!void {
    const key = state.draft_room orelse return;
    try state.unkept.put(state.gpa, key, {});
    state.draft_due_ms = null;
}

/// Has the model keep each draft that changed: the one shown when it has
/// rested or was sent, and that of another room at once. Without `now_ms`
/// all go at once, as when the window closes. The program calls it after
/// each poll, before the source takes the model's requests, and again at
/// `draft_due_ms`.
pub fn keepDrafts(state: *State, model: *Model, now_ms: ?i64) Allocator.Error!void {
    var i = state.unkept.count();
    while (i > 0) {
        i -= 1;
        const key = state.unkept.keys()[i];
        const is_shown = key == state.draft_room;
        if (is_shown) if (now_ms) |now| if (!state.hasDraftRested(now)) continue;
        const draft = if (is_shown) &state.draft else state.drafts.getPtr(key);
        if (model.room(key)) |r| try model.keepDraft(r, if (draft) |changed| changed.unsent() else .{});
        state.unkept.swapRemoveAt(i);
        if (is_shown) {
            state.draft_due_ms = null;
            state.is_draft_sent = false;
        }
    }
}

fn hasDraftRested(state: *State, now_ms: i64) bool {
    if (state.is_draft_sent) return true;
    const due_ms = state.draft_due_ms orelse (now_ms + draft_rest_ms);
    state.draft_due_ms = due_ms;
    // A clock that was set back makes no draft wait for the old time.
    return now_ms >= due_ms or due_ms - now_ms > draft_rest_ms;
}

/// Forgets the draft of the room with `key`, which the user left.
pub fn dropDraft(state: *State, key: Room.Key) void {
    _ = state.unkept.swapRemove(key);
    if (state.draft_room == key) {
        state.draft.clear();
        state.draft_room = null;
    }
    if (state.drafts.fetchSwapRemove(key)) |kept| {
        var draft = kept.value;
        draft.deinit(state.gpa);
    }
}

/// Forgets the draft of every room, as a sign-out does.
pub fn dropDrafts(state: *State) void {
    state.unkept.clearRetainingCapacity();
    state.draft.clear();
    state.draft_room = null;
    for (state.drafts.values()) |*draft| draft.deinit(state.gpa);
    state.drafts.clearAndFree(state.gpa);
}

/// Shows no room: the narrow window goes back to the list.
pub fn showList(state: *State) void {
    state.shown = null;
    state.is_members_shown = false;
    state.is_finding = false;
    state.touch();
}

/// Shows the picture of the message `event_id` of `r` whole, over the
/// window.
pub fn view(state: *State, r: *const Room, event_id: []const u8) void {
    state.viewing = .{ .room = r.key, .event_id = event_id };
    state.touch();
}

pub fn closeViewer(state: *State) void {
    state.viewing = null;
    state.touch();
}

/// Shows the video of `watching` over the whole window. State owns its
/// player and the hold on its bytes until its message's view takes them
/// back with `takeWatching`. A video that the theater showed before and
/// that no view took back goes: no frame draws it any more.
pub fn watch(state: *State, watching: Watching) void {
    if (state.watching) |old| old.deinit();
    state.watching = watching;
    state.touch();
}

/// Closes the theater. The view of the video's message takes it back as
/// it hears that the theater no longer shows it (`shownVideo`).
pub fn closeTheater(state: *State) void {
    if (state.watching) |*watching| watching.is_shown = false;
    state.touch();
}

/// The event id of the video that the theater shows, or null.
pub fn shownVideo(state: *const State) ?[]const u8 {
    const watching = state.watching orelse return null;
    return if (watching.is_shown) watching.event_id else null;
}

/// The video of the message `event_id`, which the theater showed and
/// closed, or null when there is none. The caller owns the player and the
/// hold on its bytes. Empties `watching`.
pub fn takeWatching(state: *State, event_id: []const u8) ?Watching {
    const watching = state.watching orelse return null;
    if (watching.is_shown or !std.mem.eql(u8, watching.event_id, event_id)) return null;
    state.watching = null;
    return watching;
}

pub fn toggleMembers(state: *State) void {
    state.is_members_shown = !state.is_members_shown;
    state.is_finding = false;
    state.touch();
}

/// Gives the focus to the field that finds a room.
pub fn find(state: *State) void {
    state.focus = .filter;
    state.is_finding = true;
    state.touch();
}

/// Puts `text`, which the user typed with the focus on no field, at the
/// caret of the draft, and gives the composer the focus.
pub fn typeOn(state: *State, text: []const u8) Allocator.Error!void {
    try state.draft.text.field.insert(state.gpa, &state.draft.text.bytes, text);
    try state.touchDraft();
    state.focus = .composer;
    state.touch();
}

/// Makes the draft a reply to the message with `event_id`.
pub fn replyTo(state: *State, event_id: []const u8) Allocator.Error!void {
    if (state.draft.editing != null) state.draft.clear();
    state.draft.reply_to = event_id;
    try state.touchDraft();
    state.focus = .composer;
    state.touch();
}

/// Puts the text of the message with `event_id` in the draft to edit it,
/// where the names of its emoticons stand for them again.
pub fn startEdit(state: *State, event_id: []const u8, text: Room.Content.Text) Allocator.Error!void {
    state.draft.clear();
    state.draft.editing = event_id;
    try state.draft.text.set(state.gpa, text.body);
    if (text.formatted) |formatted| try state.draft.emoticons.recall(text.body, formatted);
    try state.touchDraft();
    state.focus = .composer;
    state.touch();
}

/// Drops the reply, whose text stays, or the edit with its text. The text
/// of an edit whose message was deleted in `r` stays, as a new message.
pub fn cancelDraft(state: *State, r: *const Room) Allocator.Error!void {
    if (state.draft.editing) |event_id| if (!isDeleted(r, event_id)) state.draft.clear();
    state.draft.editing = null;
    state.draft.reply_to = null;
    try state.touchDraft();
    state.touch();
}

/// Whether `r` shows the message `event_id` as deleted, which no edit
/// brings back.
pub fn isDeleted(r: *const Room, event_id: []const u8) bool {
    const index = r.findItem(event_id) orelse return false;
    return r.items.items[index].content == .redacted;
}

/// Sends the draft to `r`, or puts it in place of the message it edits,
/// and empties the composer. A draft of nothing sends nothing, and one that
/// edits a deleted message stays as it is.
pub fn sendDraft(state: *State, model: *Model, r: *Room) Allocator.Error!void {
    const draft = &state.draft;
    if (draft.editing) |event_id| {
        if (isDeleted(r, event_id)) return;
        try model.editText(r, event_id, draft.text.bytes.items, draft.emoticons.picks.items);
    } else {
        try model.sendText(r, draft.text.bytes.items, .{ .reply_to = draft.reply_to, .emoticons = draft.emoticons.picks.items });
    }
    draft.clear();
    state.is_draft_sent = true;
    try state.touchDraft();
    state.touch();
}

/// Sends the sticker of `image` to `r`, as the reply that the composer
/// holds if it holds one, and closes the picker. The draft's text stays.
pub fn sendSticker(state: *State, model: *Model, r: *Room, image: Model.Pack.Image) Allocator.Error!void {
    try model.sendSticker(r, image, state.draft.reply_to);
    if (state.draft.reply_to != null) {
        state.draft.reply_to = null;
        state.is_draft_sent = true;
        try state.touchDraft();
    }
    state.closeStickers();
}

/// Closes the sticker picker, and gives the focus back to the composer.
pub fn closeStickers(state: *State) void {
    state.stickers.close();
    state.focus = .composer;
    state.touch();
}

/// Zeroes the password the form holds and empties its field, so that no
/// copy of it outlives the sign-in.
pub fn forgetPassword(state: *State) void {
    // `clear` marks the bytes undefined, which a safe build writes over
    // them, so the zeroing comes after it.
    state.password.clear();
    std.crypto.secureZero(u8, state.password.bytes.allocatedSlice());
}

/// Zeroes the secret the trust page's field holds and empties the field.
pub fn forgetSecret(state: *State) void {
    // As in `forgetPassword`, the zeroing comes after `clear`.
    state.secret.clear();
    std.crypto.secureZero(u8, state.secret.bytes.allocatedSlice());
}

/// Shows the account's security page, or hides it.
pub fn showSecurity(state: *State, is_shown: bool) void {
    state.is_security_shown = is_shown;
    state.touch();
}

/// Shows the packs of `r`, and those of the user's other rooms.
pub fn showPacks(state: *State, r: *const Room) void {
    state.packs_room = r.key;
    state.touch();
}

pub fn closePacks(state: *State) void {
    state.packs_room = null;
    state.touch();
}

/// Closes the dialog of packs and drops what the editor holds, as a
/// sign-out does.
pub fn dropPacks(state: *State) void {
    if (state.packs_room == null and state.pack_editor == null) return;
    state.closePackEditor();
    state.closePacks();
}

/// The rows of the dialog of packs: the account's own, those of `r`, and
/// those of its other rooms. They hold until the next call.
pub fn listPacks(state: *State, model: *const Model, r: *const Room) Allocator.Error![]const PackPage.Row {
    state.pack_rows.clearRetainingCapacity();
    // Only the account's own has no room.
    for (model.packs) |*pack| if (pack.place.room_id.len == 0) try state.pack_rows.append(state.gpa, .{ .pack = .{ .pack = pack } });
    if (r.packs.len != 0) try state.pack_rows.append(state.gpa, .{ .heading = "In this room" });
    for (r.packs) |*pack| try state.pack_rows.append(state.gpa, .{ .pack = .{ .pack = pack } });
    var has_heading = false;
    for (model.joined.items) |other| {
        if (other == r or other.packs.len == 0) continue;
        if (!has_heading) try state.pack_rows.append(state.gpa, .{ .heading = "In your other rooms" });
        has_heading = true;
        for (other.packs) |*pack| try state.pack_rows.append(state.gpa, .{ .pack = .{ .pack = pack, .room_name = other.name } });
    }
    return state.pack_rows.items;
}

/// Opens the editor of a new pack for `r`.
pub fn startPack(state: *State, model: *Model, r: *const Room) Allocator.Error!void {
    state.openPackEditor(model, try .initNew(state.gpa, r.id));
}

/// Opens the editor of `pack`.
pub fn editPack(state: *State, model: *Model, pack: *const Model.Pack) Allocator.Error!void {
    state.openPackEditor(model, try .init(state.gpa, pack, &state.pack_pictures));
}

fn openPackEditor(state: *State, model: *Model, editor: PackEditor) void {
    model.clearPackFailure();
    state.closePackEditor();
    state.pack_editor = editor;
}

/// Closes the editor, and forgets why its last save failed.
pub fn leavePackEditor(state: *State, model: *Model) void {
    model.clearPackFailure();
    state.closePackEditor();
}

pub fn closePackEditor(state: *State) void {
    if (state.pack_editor) |*editor| editor.deinit();
    state.pack_editor = null;
    state.touch();
}

/// Adds the picture at `path` to the pack being edited.
pub fn addPicture(state: *State, path: []const u8) Allocator.Error!void {
    const editor = if (state.pack_editor) |*editor| editor else return;
    try editor.addFile(path, state.pack_pictures);
    state.pack_pictures +%= 1;
    state.touch();
}

/// Asks the model to save the pack being edited.
pub fn savePack(state: *State, model: *Model) Allocator.Error!void {
    const editor = if (state.pack_editor) |*editor| editor else return;
    var scratch: std.heap.ArenaAllocator = .init(state.gpa);
    defer scratch.deinit();
    editor.asked = model.saving.done;
    editor.is_deleting = false;
    try model.savePack(.{
        .place = editor.place,
        .is_new = editor.is_new,
        .edit = try editor.edit(scratch.allocator()),
        .is_everywhere = editor.is_everywhere,
    });
    state.touch();
}

/// Asks the model to delete the pack being edited.
pub fn deletePack(state: *State, model: *Model) Allocator.Error!void {
    const editor = if (state.pack_editor) |*editor| editor else return;
    editor.asked = model.saving.done;
    editor.is_deleting = true;
    try model.deletePack(editor.place);
    state.touch();
}

/// Asks the model to sign in with the form's fields.
pub fn signIn(state: *State, model: *Model) Allocator.Error!void {
    const homeserver = std.mem.trim(u8, state.homeserver.bytes.items, " ");
    const user = std.mem.trim(u8, state.user.bytes.items, " ");
    try model.requestSignIn(homeserver, user, state.password.bytes.items);
    state.touch();
}

/// Fills `matches` with the joined rooms of `model` whose names hold the
/// filter, ignoring the case of ASCII letters, in the list's order. Its
/// cost grows with the rooms, so the list calls it only while a filter is
/// typed.
pub fn filterRooms(state: *State, model: *const Model) Allocator.Error!void {
    state.matches.clearRetainingCapacity();
    const needle = std.mem.trim(u8, state.filter.bytes.items, " ");
    for (model.joined.items) |r| {
        if (std.ascii.findIgnoreCase(r.name, needle) != null) try state.matches.append(state.gpa, r);
    }
}

/// Whether the room list shows only the rooms that match a filter.
pub fn isFiltering(state: *const State) bool {
    return std.mem.trim(u8, state.filter.bytes.items, " ").len != 0;
}

/// Keeps a copy of `picture`, pasted into the composer of `room`, for the
/// dialog that asks whether to send it, in place of one it kept.
pub fn holdPaste(state: *State, room: Room.Key, picture: zui.desktop.Picture) Allocator.Error!void {
    return state.hold(room, picture.format, picture.bytes);
}

/// Keeps a copy of the paths `files`, dropped on the composer of `room`, for
/// the same dialog.
pub fn holdFiles(state: *State, room: Room.Key, files: zui.desktop.Paths) Allocator.Error!void {
    return state.hold(room, .files, files.bytes);
}

fn hold(state: *State, room: Room.Key, format: zui.desktop.Content, held: []const u8) Allocator.Error!void {
    const bytes = try state.gpa.dupe(u8, held);
    state.dropPaste();
    state.pasted = .{ .room = room, .format = format, .bytes = bytes, .serial = state.pastes };
    state.pastes +%= 1;
    state.touch();
}

/// Forgets the pasted picture or the dropped files, as the dialog's Cancel
/// does.
pub fn dropPaste(state: *State) void {
    const pasted = state.pasted orelse return;
    state.gpa.free(pasted.bytes);
    state.pasted = null;
    state.touch();
}

/// Says that the person chose to send what the dialog asks about. The dialog
/// goes, and the program takes it.
pub fn confirmPaste(state: *State) void {
    if (state.pasted) |*pasted| pasted.is_confirmed = true;
    state.touch();
}

/// The pasted picture or the dropped files that the person chose to send,
/// which the state no longer holds, or null.
///
/// Caller owns the returned bytes and frees them with the state's
/// allocator.
pub fn takeConfirmedPaste(state: *State) ?Pasted {
    const pasted = state.pasted orelse return null;
    if (!pasted.is_confirmed) return null;
    state.pasted = null;
    return pasted;
}

const testing = std.testing;

test "the filter keeps the rooms whose names hold it, whatever the case" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var state: State = try .init(testing.allocator);
    defer state.deinit();
    _ = try model.addRoom(.{ .id = "!a:example.org", .name = "Zig Club" });
    _ = try model.addRoom(.{ .id = "!b:example.org", .name = "Coffee" });
    _ = try model.addRoom(.{ .id = "!c:example.org", .name = "東京 Meetup" });
    try state.filter.set(testing.allocator, "zig");
    try state.filterRooms(&model);
    try testing.expectEqual(1, state.matches.items.len);
    try testing.expectEqualStrings("Zig Club", state.matches.items[0].name);
    try state.filter.set(testing.allocator, "東京");
    try state.filterRooms(&model);
    try testing.expectEqualStrings("東京 Meetup", state.matches.items[0].name);
}

test "an edit takes the message's text into the draft, and a cancel empties it" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    const r = try model.addRoom(.{ .id = "!a:example.org", .name = "Zig Club" });
    var state: State = try .init(testing.allocator);
    defer state.deinit();
    try state.startEdit("$1", .{ .body = "hello" });
    try testing.expectEqualStrings("hello", state.draft.text.bytes.items);
    try state.replyTo("$2");
    try testing.expectEqual(0, state.draft.text.bytes.items.len);
    try testing.expectEqualStrings("$2", state.draft.reply_to.?);
    try state.cancelDraft(r);
    try testing.expectEqual(null, state.draft.reply_to);
}

test "each room keeps what it edits and its emoticons, until the user leaves the room or signs out" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var state: State = try .init(testing.allocator);
    defer state.deinit();
    const a = try model.addRoom(.{ .id = "!a:example.org", .name = "Zig Club" });
    const b = try model.addRoom(.{ .id = "!b:example.org", .name = "Coffee" });
    const c = try model.addRoom(.{ .id = "!c:example.org", .name = "Lunch" });

    try state.show(a);
    try state.startEdit("$1", .{ .body = "hello" });
    try state.draft.emoticons.picks.append(testing.allocator, .{ .key = "cat", .image = .{ .source = "mxc://a/1", .alt = "cat", .title = "cat" } });
    try state.show(b);
    try testing.expect(state.draft.isEmpty());
    try testing.expectEqual(0, state.draft.emoticons.picks.items.len);
    try state.draft.text.set(testing.allocator, "tea");
    try state.show(a);
    try testing.expectEqualStrings("$1", state.draft.editing.?);
    try testing.expectEqualStrings("hello", state.draft.text.bytes.items);
    try testing.expectEqualStrings("cat", state.draft.emoticons.picks.items[0].key);

    // The room shown and one that is not, each left.
    state.dropDraft(a.key);
    state.showList();
    state.dropDraft(b.key);
    try state.show(a);
    try testing.expect(state.draft.isEmpty());
    try state.show(b);
    try testing.expect(state.draft.isEmpty());

    try state.draft.text.set(testing.allocator, "coffee");
    try state.show(c);
    try state.draft.text.set(testing.allocator, "soup");
    state.dropDrafts();
    try testing.expect(state.draft.isEmpty());
    try state.show(b);
    try testing.expect(state.draft.isEmpty());
}

/// Takes the one change of a draft that `model` has, and fails unless it
/// keeps `text` for `r`, or deletes the draft for null.
fn expectChange(model: *Model, r: *const Room, text: ?[]const u8) !void {
    const change = model.takeDraft() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(r.key, change.room);
    try testing.expectEqual(text == null, change.json == null);
    if (change.json) |json| {
        defer testing.allocator.free(json);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        try testing.expectEqualStrings(text.?, (try Model.Draft.fromJson(arena_state.allocator(), json)).text);
    }
    try testing.expectEqual(null, model.takeDraft());
}

test "the model keeps a draft once it rests, at once when its room is left or it is sent, and all as the window closes" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var state: State = try .init(testing.allocator);
    defer state.deinit();
    const a = try model.addRoom(.{ .id = "!a:example.org", .name = "Zig Club" });
    const b = try model.addRoom(.{ .id = "!b:example.org", .name = "Coffee" });

    try state.show(a);
    try state.draft.text.set(testing.allocator, "one");
    try state.touchDraft();
    try state.keepDrafts(&model, 5000);
    try state.keepDrafts(&model, 5000 + draft_rest_ms - 1);
    try testing.expectEqual(null, model.takeDraft());
    try state.keepDrafts(&model, 5000 + draft_rest_ms);
    try expectChange(&model, a, "one");
    try state.keepDrafts(&model, 9000);
    try testing.expectEqual(null, model.takeDraft());

    // The clock goes back an hour.
    try state.touchDraft();
    try state.keepDrafts(&model, 9_000_000);
    try state.keepDrafts(&model, 5_400_000);
    try expectChange(&model, a, "one");

    try state.touchDraft();
    try state.show(b);
    try state.keepDrafts(&model, 10_000_000);
    try expectChange(&model, a, "one");
    try state.show(a);
    state.draft.text.clear();
    try state.touchDraft();
    try state.show(b);
    try state.keepDrafts(&model, 10_000_000);
    try expectChange(&model, a, null);

    try state.draft.text.set(testing.allocator, "two");
    try state.sendDraft(&model, b);
    try state.touchDraft();
    try state.keepDrafts(&model, 10_000_000);
    try expectChange(&model, b, null);

    try state.draft.text.set(testing.allocator, "three");
    try state.touchDraft();
    try state.keepDrafts(&model, null);
    try expectChange(&model, b, "three");

    // A room that the user left has none to keep.
    try state.touchDraft();
    state.dropDraft(b.key);
    try state.keepDrafts(&model, null);
    try testing.expectEqual(null, model.takeDraft());
}

test "a room shows what the last run left in it once" {
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    var state: State = try .init(testing.allocator);
    defer state.deinit();
    const a = try model.addRoom(.{ .id = "!a:example.org", .name = "Zig Club" });
    const b = try model.addRoom(.{ .id = "!b:example.org", .name = "Coffee" });
    const kept: Model.Draft = .{
        .text = "so :cat:",
        .caret = 3,
        .anchor = 1,
        .emoticons = &.{.{ .key = "cat", .image = .{ .source = "mxc://a/1", .title = "cat", .is_emoticon = true } }},
        .reply_to = "$1",
    };
    a.draft = kept;
    try state.show(a);
    try testing.expectEqualDeep(kept, state.draft.unsent());
    // It is what the disk holds, so nothing is kept again.
    try state.keepDrafts(&model, null);
    try testing.expectEqual(null, model.takeDraft());
    try state.show(b);
    try testing.expect(state.draft.isEmpty());
    try state.show(a);
    try testing.expectEqualDeep(kept, state.draft.unsent());
    try state.sendDraft(&model, a);
    try state.show(b);
    try state.show(a);
    try testing.expect(state.draft.isEmpty());
}

test "a pasted picture waits for the dialog, and goes to the program once confirmed" {
    var state: State = try .init(testing.allocator);
    defer state.deinit();
    const room: Room.Key = @fromBackingInt(3);
    try state.holdPaste(room, .{ .format = .png, .bytes = "first" });
    try state.holdPaste(room, .{ .format = .jpeg, .bytes = "second" });
    try testing.expectEqualStrings("second", state.pasted.?.bytes);
    try testing.expectEqualStrings("Pasted picture.jpg", state.pasted.?.name());
    try testing.expectEqual(null, state.takeConfirmedPaste());

    state.confirmPaste();
    const taken = state.takeConfirmedPaste().?;
    defer testing.allocator.free(taken.bytes);
    try testing.expectEqual(room, taken.room);
    try testing.expectEqual(null, state.pasted);

    // A paste that was cancelled goes with the state's allocator.
    try state.holdPaste(room, .{ .format = .png, .bytes = "third" });
    state.dropPaste();
    try testing.expectEqual(null, state.pasted);
}
