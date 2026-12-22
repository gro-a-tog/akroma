//! The demo source: a homeserver inside the app with one demo account, so
//! that the app runs with no real server and no credentials. It answers the
//! views' requests after a delay, as a server would. Time is the caller's:
//! `serve` takes the time now and `nextDue` says when it next has something
//! to do. A PRNG with a fixed seed makes two runs alike.

const Source = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Model = @import("../Model.zig");
const Formatted = Model.Formatted;
const Room = Model.Room;
const Pack = Model.Pack;
const Cache = @import("../media.zig").Cache;
const content = @import("content.zig");
const pictures = @import("pictures.zig");

gpa: Allocator,
prng: std.Random.DefaultPrng,
is_lively: bool,
/// The pictures of the messages and of the rooms, and of the people who
/// have one, drawn once when the source starts. The model and the window
/// keep them by address, so the source outlives both.
landscapes: [3]Room.Picture,
faces: [content.people.len]?Room.Picture,
/// The files at the addresses of `cat_files`.
cats: [cat_files.len][]const u8,
/// What the source will do, soonest first.
schedule: std.ArrayList(Scheduled) = .empty,
/// The requests of the last `serve`, kept for their capacity.
requests: std.ArrayList(Model.Request) = .empty,
/// How many older messages each room still holds for paging back, by key.
histories: std.ArrayList(History) = .empty,
/// When the next lively change comes, in milliseconds since the epoch.
next_tick_ms: i64 = 0,
/// When the account signed in, which the times of the old messages count
/// back from.
signed_in_ms: i64 = 0,
next_event: u32 = 0,
/// How many rooms the user made, which numbers the next one's id.
next_room: u32 = 0,
/// How many image packs the user made, which numbers the next one's key.
next_pack: u32 = 0,

/// The cats of the media repository, with the color of each and how many
/// pixels wide it is.
const cat_files = [_]struct { []const u8, u24, u32 }{
    .{ content.media.cat, 0xf0a04b, 96 },
    .{ content.media.black_cat, 0x33303a, 96 },
    .{ content.media.gray_cat, 0xa3aab5, 96 },
    .{ content.media.ginger_sticker, 0xf0a04b, 320 },
    .{ content.media.white_sticker, 0xf4efe6, 320 },
    .{ content.media.brown_sticker, 0x9a6b4a, 320 },
    .{ content.media.blue_sticker, 0x7fa8d6, 320 },
    .{ content.media.midnight_sticker, 0x2b3350, 320 },
};

pub const Options = struct {
    /// Whether messages, reactions and typing arrive on their own.
    is_lively: bool = true,
    seed: u64 = 0x6d61747269780a,
};

/// How long the server takes for each kind of answer, in milliseconds.
pub const delays = struct {
    pub const sign_in = 700;
    pub const page = 900;
    pub const echo = 250;
    /// After the echo, until another member starts to type an answer.
    pub const typing = 500;
    /// After the echo, until the answer comes.
    pub const answer = 2000;
    pub const membership = 400;
    pub const file = 300;
    pub const tick_least = 2500;
    pub const tick_most = 6000;
};

/// What the sign-in form says under its button while the demo serves it.
pub const hint = "The demo homeserver signs in demo with the password demo.";

/// How many older messages one page brings.
pub const page_size = 40;

const Scheduled = struct {
    due_ms: i64,
    what: What,
};

const What = union(enum) {
    sign_in: ?Model.SignIn.Failure,
    sign_out,
    page: Room.Key,
    echo: struct { room: Room.Key, transaction_id: []const u8 },
    typing: Room.Key,
    /// Another member answers the message with `event_id`.
    answer: struct { room: Room.Key, event_id: []const u8 },
    membership: struct { room: Room.Key, membership: Room.Membership },
    /// The user's invite of `user_id` reaches the room.
    invited: struct { room: Room.Key, user_id: []const u8 },
    /// The room the user asked for, by its name, is made.
    created: []const u8,
    /// The picture at `path`, which a pack being saved adds, went up.
    picture: @FieldType(Model.Request, "upload_picture"),
    save_pack: Model.PackSave.Save,
    delete_pack: Pack.Place,
};

const History = struct {
    room: Room.Key,
    left: u32,
    spec: *const content.RoomSpec,
};

pub fn init(gpa: Allocator, options: Options) Allocator.Error!Source {
    var source: Source = .{
        .gpa = gpa,
        .prng = .init(options.seed),
        .is_lively = options.is_lively,
        .landscapes = undefined,
        .faces = @splat(null),
        .cats = undefined,
    };
    const rgb = pictures.rgb;
    var cats: usize = 0;
    errdefer for (source.cats[0..cats]) |cat| gpa.free(cat);
    for (cat_files, &source.cats) |cat_file, *cat| {
        cat.* = try pictures.drawCat(gpa, cat_file[2], rgb(cat_file[1]));
        cats += 1;
    }
    var drawn: usize = 0;
    errdefer for (source.landscapes[0..drawn]) |picture| gpa.free(picture.bytes);
    const scenes = [_]pictures.Landscape{
        .{ .top = rgb(0x2f5d8a), .horizon = rgb(0xf2c79a), .sun = rgb(0xfff1d0), .hills = rgb(0x24384a), .seed = 3 },
        .{ .top = rgb(0x6a8fc4), .horizon = rgb(0xdbe7f3), .sun = rgb(0xffffff), .hills = rgb(0x5d7894), .sun_at = .{ 0.25, 0.25 }, .seed = 11 },
        .{ .top = rgb(0x1f4e5f), .horizon = rgb(0xb8d8c2), .sun = rgb(0xfdf6e3), .hills = rgb(0x2e5240), .sun_at = .{ 0.55, 0.4 }, .seed = 29 },
    };
    for (scenes, &source.landscapes) |scene, *landscape| {
        landscape.* = try pictures.drawLandscape(gpa, 360, 240, scene);
        drawn += 1;
    }
    errdefer for (source.faces) |face| if (face) |picture| gpa.free(picture.bytes);
    for (content.people, &source.faces, 0..) |person, *face, i| {
        if (!person.has_picture) continue;
        const tint: u24 = @intCast((i * 0x2f4b37) & 0xffffff);
        face.* = try pictures.drawAvatar(gpa, 64, rgb(0xe9eef6), rgb(tint | 0x404040), rgb(0x357bd4));
    }
    return source;
}

pub fn deinit(source: *Source) void {
    for (source.landscapes) |picture| source.gpa.free(picture.bytes);
    for (source.faces) |face| if (face) |picture| source.gpa.free(picture.bytes);
    for (source.cats) |cat| source.gpa.free(cat);
    source.schedule.deinit(source.gpa);
    source.requests.deinit(source.gpa);
    source.histories.deinit(source.gpa);
    source.* = undefined;
}

/// Answers what the views ask of `cache` with the files of the source's
/// media repository, until the task is canceled or the cache closes.
pub fn fetch(source: *const Source, cache: *Cache) void {
    while (true) {
        const entry = (cache.next() catch return) orelse return;
        cache.io.sleep(.fromMilliseconds(delays.file), .awake) catch return;
        cache.finish(entry, source.file(cache.gpa, cache.io, entry.request) catch .failed);
    }
}

/// The file `request` asks for, whatever its size, in a copy of its own.
fn file(source: *const Source, gpa: Allocator, io: std.Io, request: Cache.Request) !Cache.Result {
    const uri = switch (request.source) {
        .url => |uri| uri,
        .local => |path| return readFile(gpa, io, path),
        .encrypted => return .failed,
    };
    if (std.mem.cutPrefix(u8, uri, uploads)) |name| {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        return readFile(gpa, io, try std.fmt.hexToBytes(&buffer, name));
    }
    const bytes = if (std.mem.eql(u8, uri, content.media.ridge))
        source.landscapes[1].bytes
    else for (cat_files, source.cats) |cat_file, cat| {
        if (std.mem.eql(u8, uri, cat_file[0])) break cat;
    } else return .failed;
    return switch (request.want) {
        .thumbnail, .whole => .{ .bytes = try gpa.dupe(u8, bytes) },
        .play, .save => .failed,
    };
}

fn readFile(gpa: Allocator, io: std.Io, path: []const u8) !Cache.Result {
    return .{ .bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024)) };
}

/// Where the pictures that the user uploads are. Each is named by the
/// digits of its path on this machine, where it stays.
const uploads = "mxc://example.org/upload-";

/// When the source next has something to do, in milliseconds since the
/// epoch, or null when it waits only for the views.
pub fn nextDue(source: *const Source, model: *const Model) ?i64 {
    var due: ?i64 = if (source.schedule.items.len != 0) source.schedule.items[0].due_ms else null;
    if (source.is_lively and model.session != null) due = if (due) |d| @min(d, source.next_tick_ms) else source.next_tick_ms;
    return due;
}

/// Takes what the views asked, and does what has come due by `now_ms`, in
/// milliseconds since the epoch.
pub fn serve(source: *Source, model: *Model, now_ms: i64) Allocator.Error!void {
    try source.takeRequests(model, now_ms);
    while (source.schedule.items.len != 0 and source.schedule.items[0].due_ms <= now_ms) {
        const scheduled = source.schedule.orderedRemove(0);
        try source.run(model, scheduled.what, now_ms);
    }
    if (source.is_lively and model.session != null and now_ms >= source.next_tick_ms) {
        try source.tick(model, now_ms);
        source.next_tick_ms = now_ms + source.random().intRangeAtMost(i64, delays.tick_least, delays.tick_most);
    }
    // The answer for one picture of a pack asks for the next.
    try source.takeRequests(model, now_ms);
}

fn takeRequests(source: *Source, model: *Model, now_ms: i64) Allocator.Error!void {
    try model.takeRequests(&source.requests);
    for (source.requests.items) |request| try source.take(request, now_ms);
}

/// Signs the demo account in at once, as the command line's `--signed-in`
/// asks, and fills the model as the first sync does.
pub fn signInNow(source: *Source, model: *Model, now_ms: i64) Allocator.Error!void {
    try source.run(model, .{ .sign_in = null }, now_ms);
}

fn random(source: *Source) std.Random {
    return source.prng.random();
}

fn later(source: *Source, due_ms: i64, what: What) Allocator.Error!void {
    var at = source.schedule.items.len;
    while (at > 0 and source.schedule.items[at - 1].due_ms > due_ms) at -= 1;
    try source.schedule.insert(source.gpa, at, .{ .due_ms = due_ms, .what = what });
}

fn take(source: *Source, request: Model.Request, now_ms: i64) Allocator.Error!void {
    switch (request) {
        .sign_in => |form| try source.later(now_ms + delays.sign_in, .{ .sign_in = judge(form.homeserver, form.user, form.password) }),
        .sign_out => try source.later(now_ms + delays.membership, .sign_out),
        .send => |send| try source.later(now_ms + delays.echo, .{ .echo = .{ .room = send.room, .transaction_id = send.transaction_id } }),
        .send_sticker => |send| try source.later(now_ms + delays.echo, .{ .echo = .{ .room = send.room, .transaction_id = send.transaction_id } }),
        // The demo server takes a file at once, as it takes a message.
        .send_file => |send| try source.later(now_ms + delays.echo, .{ .echo = .{ .room = send.room, .transaction_id = send.transaction_id } }),
        .paginate => |page| try source.later(now_ms + delays.page, .{ .page = page.room }),
        .leave => |leave| try source.later(now_ms + delays.membership, .{ .membership = .{ .room = leave.room, .membership = .leave } }),
        .join => |join| try source.later(now_ms + delays.membership, .{ .membership = .{ .room = join.room, .membership = .join } }),
        .invite => |invitation| try source.later(now_ms + delays.membership, .{ .invited = .{ .room = invitation.room, .user_id = invitation.user_id } }),
        .create => |create| try source.later(now_ms + delays.membership, .{ .created = create.name }),
        .upload_picture => |upload| try source.later(now_ms + delays.file, .{ .picture = upload }),
        .save_pack => |save| try source.later(now_ms + delays.echo, .{ .save_pack = save }),
        .delete_pack => |deletion| try source.later(now_ms + delays.echo, .{ .delete_pack = deletion.place }),
        // The server takes these as they are, and the model shows them.
        .edit, .react, .redact, .read, .typing, .use_pack => {},
        // The demo encrypts nothing, so it sets no trust up and verifies
        // no one; its model shows no step that asks for a secret.
        .trust => {},
    }
}

/// What the demo server answers a form: the demo account at its server
/// signs in, a wrong password is refused, and any other server is not
/// there.
fn judge(homeserver: []const u8, user: []const u8, password: []const u8) ?Model.SignIn.Failure {
    const server = std.mem.trimEnd(u8, std.mem.cutPrefix(u8, homeserver, "https://") orelse homeserver, "/");
    if (!std.mem.eql(u8, server, content.account.server_name)) return .no_server;
    const is_user = std.mem.eql(u8, user, content.account.user) or std.mem.eql(u8, user, content.account.user_id);
    if (!is_user or !std.mem.eql(u8, password, content.account.password)) return .refused;
    return null;
}

fn run(source: *Source, model: *Model, what: What, now_ms: i64) Allocator.Error!void {
    switch (what) {
        .sign_in => |failure| {
            if (failure) |why| return model.refuseSignIn(why);
            source.signed_in_ms = now_ms;
            source.next_tick_ms = now_ms + delays.tick_most;
            try source.fill(model);
            model.finishSignIn(.{
                .homeserver = content.account.homeserver,
                .user_id = content.account.user_id,
                .device_id = content.account.device_id,
                .display_name = content.account.display_name,
            });
        },
        .sign_out => {
            source.histories.clearRetainingCapacity();
            model.finishSignOut();
        },
        .page => |key| try source.pageBack(model, key),
        .echo => |echo| {
            const room = model.room(echo.room) orelse return;
            const event_id = try source.newEventId(model);
            model.confirmSent(room, echo.transaction_id, event_id, now_ms);
            try source.later(now_ms + delays.typing, .{ .typing = echo.room });
            try source.later(now_ms + delays.answer, .{ .answer = .{ .room = echo.room, .event_id = event_id } });
        },
        .typing => |key| {
            const room = model.room(key) orelse return;
            const who = source.someone(room) orelse return;
            try room.setTyping(model.arena(), &.{who});
            model.touch();
        },
        .answer => |answer| {
            const room = model.room(answer.room) orelse return;
            try room.setTyping(model.arena(), &.{});
            const who = source.someone(room) orelse return;
            // The message may have gone, deleted, in the meantime.
            const quoted: ?[]const u8 = if (room.findItem(answer.event_id)) |index| room.items.items[index].event_id else null;
            if (quoted) |event_id| try room.setReceipt(model.arena(), who, event_id);
            const replies = [_][]const u8{ "Sounds good to me 👍", "Got it, thanks!", "ありがとう！", "Let me check and get back to you.", "😄" };
            const text = replies[source.random().uintLessThan(usize, replies.len)];
            _ = try room.append(model.arena(), .{
                .serial = 0,
                .event_id = try source.newEventId(model),
                .sender = who,
                .ts = now_ms,
                .content = .{ .text = .{ .body = text } },
                .reply_to = quoted,
            });
            model.sortRooms(room);
        },
        .invited => |invitation| {
            const room = model.room(invitation.room) orelse return model.finishInvite(.unavailable);
            if (room.member(invitation.user_id) == null) {
                try room.members.append(model.arena(), .{ .user_id = invitation.user_id, .display_name = invitation.user_id, .membership = .invite });
                room.invited_member_count += 1;
                room.touch();
            }
            model.finishInvite(null);
        },
        .created => |name| {
            source.next_room += 1;
            const room = try model.addRoom(.{
                .id = try model.arena().print("!new{d}:{s}", .{ source.next_room, content.account.server_name }),
                .name = name,
                .encryption = "m.megolm.v1.aes-sha2",
            });
            try room.members.append(model.arena(), .{ .user_id = content.account.user_id, .display_name = content.account.display_name, .power_level = 100 });
            room.allowed.redact_other = true;
            room.allowed.edit_packs = .full;
            room.joined_member_count = 1;
            room.has_more = false;
            room.latest_ts = now_ms;
            model.sortRooms(room);
            model.finishCreate(room);
        },
        .picture => |picture| {
            try model.finishPicture(picture.serial, .{ .url = try model.arena().print(uploads ++ "{x}", .{picture.path}), .info = "{}" });
        },
        .save_pack => |save| {
            var place = save.place;
            if (save.is_new) {
                source.next_pack += 1;
                place.state_key = try model.arena().print("new{d}", .{source.next_pack});
            }
            const room = model.roomById(place.room_id) orelse return model.failPack(.unavailable, null);
            const arena = model.arena();
            const old = if (model.packAt(place)) |pack| try contentOf(arena, pack) else std.json.Value.null;
            const new = save.edit.apply(arena, old) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.ShortcodeTaken => return model.failPack(.shortcode_taken, null),
            };
            const pack = try Pack.parse(arena, new, .{ .place = place, .name = room.name });
            try source.putPack(model, room, place, pack, save.is_new and save.is_everywhere);
            try model.finishPack(place);
        },
        .delete_pack => |place| {
            const room = model.roomById(place.room_id) orelse return model.failPack(.unavailable, null);
            try source.putPack(model, room, place, null, false);
            try model.finishPack(place);
        },
        .membership => |change| {
            const room = model.room(change.room) orelse return;
            try model.setMembership(room, change.membership);
            if (change.membership == .join) {
                for (room.members.items) |*m| {
                    if (std.mem.eql(u8, m.user_id, content.account.user_id)) m.membership = .join;
                }
                room.joined_member_count += 1;
                room.invited_member_count -|= 1;
            }
        },
    }
}

/// Puts `pack` in place of the one at `place`, or takes that one away, in
/// `room` and among the packs used in every room.
fn putPack(source: *Source, model: *Model, room: *Room, place: Pack.Place, pack: ?Pack, is_everywhere: bool) Allocator.Error!void {
    var packs: std.ArrayList(Pack) = .empty;
    defer packs.deinit(source.gpa);
    try source.replacePack(&packs, room.packs, place, pack, true);
    try model.setRoomPacks(room, packs.items);
    try source.replacePack(&packs, model.packs, place, pack, is_everywhere);
    try model.setPacks(packs.items);
}

/// Fills `out` with `packs`, where `pack` stands for the one at `place`, or
/// comes last when there is none and it `is_added`.
fn replacePack(source: *Source, out: *std.ArrayList(Pack), packs: []const Pack, place: Pack.Place, pack: ?Pack, is_added: bool) Allocator.Error!void {
    out.clearRetainingCapacity();
    for (packs) |each| if (!each.place.isSame(place)) {
        try out.append(source.gpa, each);
    } else if (pack) |new| try out.append(source.gpa, new);
    if (is_added and Pack.find(packs, place) == null) if (pack) |new| try out.append(source.gpa, new);
}

/// The content of the event that holds `pack`.
fn contentOf(arena: Allocator, pack: *const Pack) Allocator.Error!std.json.Value {
    var images: std.json.ObjectMap = .empty;
    for (pack.images) |image| {
        var fields: std.json.ObjectMap = .empty;
        try fields.put(arena, "url", .{ .string = image.source });
        if (image.body) |body| try fields.put(arena, "body", .{ .string = body });
        const info = std.json.parseFromSliceLeaky(std.json.Value, arena, image.info, .{}) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => unreachable,
        };
        try fields.put(arena, "info", info);
        try images.put(arena, image.shortcode, .{ .object = fields });
    }
    var about: std.json.ObjectMap = .empty;
    if (pack.is_named) try about.put(arena, "display_name", .{ .string = pack.name });
    if (!pack.usages.eql(.full)) {
        var usage: std.json.Array = .empty;
        var it = pack.usages.iterator();
        while (it.next()) |each| try usage.append(arena, .{ .string = @tagName(each) });
        try about.put(arena, "usage", .{ .array = usage });
    }
    var whole: std.json.ObjectMap = .empty;
    try whole.put(arena, "images", .{ .object = images });
    try whole.put(arena, "pack", .{ .object = about });
    return .{ .object = whole };
}

/// The id of a new event, which lives as long as the model.
fn newEventId(source: *Source, model: *Model) Allocator.Error![]const u8 {
    var buffer: [24]u8 = undefined;
    const id = std.mem.print(&buffer, "$demo{d}", .{source.next_event}) catch unreachable;
    source.next_event += 1;
    return model.keep(id);
}

/// A member of `room` other than the account, by chance.
fn someone(source: *Source, room: *const Room) ?[]const u8 {
    var others: [16][]const u8 = undefined;
    var count: usize = 0;
    for (room.members.items) |m| {
        if (std.mem.eql(u8, m.user_id, content.account.user_id) or count == others.len) continue;
        others[count] = m.user_id;
        count += 1;
    }
    if (count == 0) return null;
    return others[source.random().uintLessThan(usize, count)];
}

/// Adds every room of the account with its recent messages, as the first
/// sync brings them.
fn fill(source: *Source, model: *Model) Allocator.Error!void {
    try model.setPacks(&content.packs);
    for (&content.rooms) |*spec| {
        const room = try model.addRoom(.{
            .id = spec.id,
            .name = spec.name,
            .membership = if (spec.inviter != null) .invite else .join,
            .topic = spec.topic,
            .avatar = if (spec.avatar) |at| source.landscapes[at] else null,
            .is_direct = spec.is_direct,
            .encryption = if (spec.is_encrypted) "m.megolm.v1.aes-sha2" else null,
            .inviter = if (spec.inviter) |who| .{ .user_id = content.people[who].user_id, .display_name = content.people[who].name, .avatar = source.faces[who] } else null,
        });
        try model.setRoomPacks(room, spec.packs);
        for (spec.members) |who| {
            const person = content.people[who];
            const is_account = who == 0;
            try room.members.append(model.arena(), .{
                .user_id = person.user_id,
                .display_name = person.name,
                .avatar = source.faces[who],
                .power_level = if (std.mem.findScalar(u8, spec.admins, who) != null) 100 else if (std.mem.findScalar(u8, spec.moderators, who) != null) 50 else 0,
                .membership = if (is_account and spec.inviter != null) .invite else .join,
            });
        }
        // The account's level reaches the default level of deleting the
        // messages of others when it moderates the room.
        const is_moderator = std.mem.findScalar(u8, spec.admins, 0) != null or std.mem.findScalar(u8, spec.moderators, 0) != null;
        room.allowed.redact_other = is_moderator;
        if (is_moderator) room.allowed.edit_packs = .full;
        room.joined_member_count = @intCast(spec.members.len - @intFromBool(spec.inviter != null));
        room.invited_member_count = @intFromBool(spec.inviter != null);
        for (spec.lines, 0..) |line, i| {
            const index = try room.append(model.arena(), try source.itemOf(model, line, source.signed_in_ms - (@as(i64, line.minutes_ago) * std.time.ms_per_min)));
            if (line.replies_back) |back| room.items.items[index].reply_to = room.items.items[i - back].event_id;
        }
        // Everyone else has read the room but for its last message, and
        // the account up to its unread ones.
        const items = room.items.items;
        if (items.len != 0 and spec.inviter == null) {
            for (spec.members) |who| {
                const read_to = if (who == 0) items.len -| (spec.unread + 1) else items.len -| (1 + (who % 2));
                try room.setReceipt(model.arena(), content.people[who].user_id, items[@min(read_to, items.len - 1)].event_id);
            }
        }
        room.has_more = spec.history != 0;
        room.setUnread(spec.unread, spec.highlights);
        if (room.membership == .join) model.sortRooms(room);
        try source.histories.append(source.gpa, .{ .room = room.key, .left = spec.history, .spec = spec });
    }
}

fn itemOf(source: *Source, model: *Model, line: content.Line, ts: i64) Allocator.Error!Room.Item {
    var item: Room.Item = .{
        .serial = 0,
        .event_id = try source.newEventId(model),
        .sender = content.people[line.who].user_id,
        .ts = ts,
        .content = if (line.unreadable) |why|
            .{ .unreadable = why }
        else if (line.sticker) |image|
            .{ .sticker = image.sticker() }
        else if (line.picture) |at|
            .{ .image = .{ .caption = if (line.text.len != 0) line.text else null, .picture = source.landscapes[at] } }
        else
            .{ .text = .{
                .body = line.text,
                .formatted = if (line.html) |html| try Formatted.html.parse(model.arena(), html) else null,
                .language = line.language,
            } },
        .is_edited = line.is_edited,
        .sender_trust = line.sender_trust,
    };
    for (line.reactions) |reacted| {
        for (item.reactions.items) |*reaction| {
            if (!std.mem.eql(u8, reaction.key, reacted.key)) continue;
            try reaction.senders.append(model.arena(), reacted.who);
            break;
        } else {
            var reaction: Room.Reaction = .{ .key = reacted.key };
            try reaction.senders.append(model.arena(), reacted.who);
            try item.reactions.append(model.arena(), reaction);
        }
    }
    return item;
}

/// Puts a page of older messages in front of the room's first, and says
/// whether more are left.
fn pageBack(source: *Source, model: *Model, key: Room.Key) Allocator.Error!void {
    const room = model.room(key) orelse return;
    defer {
        room.is_paginating = false;
        room.touch();
        model.touch();
    }
    const history = for (source.histories.items) |*h| {
        if (h.room == key) break h;
    } else {
        room.has_more = false;
        return;
    };
    const count = @min(history.left, page_size);
    var older: [page_size]Room.Item = undefined;
    const first_ts = if (room.items.items.len != 0) room.items.items[0].ts else source.signed_in_ms;
    const spec = history.spec;
    const lines: []const []const u8 = switch (spec.history_phrases) {
        .english => &content.phrases.english,
        .japanese => &content.phrases.japanese,
        .chinese => &content.phrases.chinese,
    };
    const language: ?[]const u8 = switch (spec.history_phrases) {
        .english => null,
        .japanese => "ja",
        .chinese => "zh-Hans",
    };
    for (older[0..count], 0..) |*item, i| {
        // The n-th message before the first, counted from 1, with the
        // oldest of the page first.
        const n = history.left - @as(u32, @intCast(i));
        const back: i64 = @intCast(count - i);
        const who = spec.members[1 + (n * 7) % (spec.members.len - 1)];
        item.* = .{
            .serial = 0,
            .event_id = try source.newEventId(model),
            .sender = content.people[who].user_id,
            .ts = first_ts - (back * 7 * std.time.ms_per_min) - @as(i64, (n * 13) % 5) * std.time.ms_per_min,
            .content = if (n % 97 == 0)
                .{ .image = .{ .caption = null, .picture = source.landscapes[n % source.landscapes.len] } }
            else
                .{ .text = .{ .body = lines[(n * 5) % lines.len], .language = language } },
        };
        if (n % 11 == 0) {
            var reaction: Room.Reaction = .{ .key = if (n % 2 == 0) "👍" else "🎉" };
            try reaction.senders.append(model.arena(), content.people[spec.members[1]].user_id);
            try item.reactions.append(model.arena(), reaction);
        }
        if (n % 17 == 0 and i != 0) item.reply_to = older[i - 1].event_id;
        item.is_edited = n % 23 == 0;
    }
    history.left -= count;
    try room.prepend(model.arena(), older[0..count]);
    room.has_more = history.left != 0;
}

/// One lively change: a message, a reaction or a member starting to type,
/// in a room chosen by chance.
fn tick(source: *Source, model: *Model, now_ms: i64) Allocator.Error!void {
    if (model.joined.items.len == 0) return;
    const room = model.joined.items[source.random().uintLessThan(usize, @min(model.joined.items.len, 12))];
    const who = source.someone(room) orelse return;
    switch (source.random().uintLessThan(u8, 10)) {
        0...5 => {
            const is_mention = source.random().uintLessThan(u8, 5) == 0;
            const text = if (is_mention) "@demo, are you around?" else content.phrases.english[source.random().uintLessThan(usize, content.phrases.english.len)];
            const index = try room.append(model.arena(), .{
                .serial = 0,
                .event_id = try source.newEventId(model),
                .sender = who,
                .ts = now_ms,
                .content = .{ .text = .{ .body = text } },
            });
            try room.setTyping(model.arena(), &.{});
            room.setUnread(room.notification_count + 1, room.highlight_count + @intFromBool(is_mention));
            try model.alerts.append(model.gpa, .{ .room = room.key, .serial = room.items.items[index].serial, .is_highlight = is_mention });
            model.sortRooms(room);
        },
        6, 7 => {
            const newest = room.items.items.len;
            if (newest == 0) return;
            const keys = [_][]const u8{ "👍", "❤️", "😂", "🎉" };
            _ = try room.toggleReaction(model.arena(), newest - 1, keys[source.random().uintLessThan(usize, keys.len)], who);
            model.touch();
        },
        else => {
            try room.setTyping(model.arena(), &.{who});
            model.touch();
        },
    }
}

const testing = std.testing;

test "the demo account signs in, and a wrong password is refused" {
    try testing.expectEqual(null, judge("https://example.org", "demo", "demo"));
    try testing.expectEqual(null, judge("example.org/", "@demo:example.org", "demo"));
    try testing.expectEqual(Model.SignIn.Failure.refused, judge("https://example.org", "demo", "wrong").?);
    try testing.expectEqual(Model.SignIn.Failure.no_server, judge("https://matrix.org", "demo", "demo").?);
}

test "a sign-in answers after its delay, and fills the rooms" {
    var source: Source = try .init(testing.allocator, .{ .is_lively = false });
    defer source.deinit();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    try model.requestSignIn("https://example.org", "demo", "demo");
    try source.serve(&model, 1000);
    try testing.expect(model.session == null);
    try testing.expectEqual(1000 + delays.sign_in, source.nextDue(&model).?);
    try source.serve(&model, 1000 + delays.sign_in);
    try testing.expectEqualStrings(content.account.user_id, model.session.?.user_id);
    try testing.expectEqual(content.rooms.len, model.rooms.items.len);
    try testing.expectEqual(2, model.invites.items.len);
    try testing.expect(model.joined.items.len >= 24);
    for (model.joined.items[1..], model.joined.items[0 .. model.joined.items.len - 1]) |r, before| try testing.expect(r.latest_ts <= before.latest_ts);
}

test "paging back puts older messages in front after a delay, until the history ends" {
    var source: Source = try .init(testing.allocator, .{ .is_lively = false });
    defer source.deinit();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    try source.signInNow(&model, 0);
    const room = model.roomById("!chinese:example.org").?;
    const first = room.items.items[0].serial;
    try model.paginate(room);
    try model.paginate(room);
    try source.serve(&model, 0);
    try testing.expect(room.is_paginating);
    try source.serve(&model, delays.page);
    try testing.expect(!room.is_paginating);
    try testing.expectEqual(page_size, room.front);
    try testing.expectEqual(first, room.items.items[page_size].serial);
    try testing.expect(room.items.items[0].ts < room.items.items[page_size].ts);
    try testing.expect(!room.has_more);
}

test "a sent message is echoed, and another member answers it" {
    var source: Source = try .init(testing.allocator, .{ .is_lively = false });
    defer source.deinit();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    try source.signInNow(&model, 0);
    const room = model.roomById("!ines:example.org").?;
    const before = room.items.items.len;
    try model.sendText(room, "See you there", .{});
    try source.serve(&model, 10);
    try source.serve(&model, 10 + delays.echo);
    try testing.expectEqual(Room.SendState.remote, room.items.items[before].send_state);
    try testing.expectEqual(10 + delays.echo, room.items.items[before].ts);
    try source.serve(&model, 10 + delays.echo + delays.answer);
    try testing.expectEqual(before + 2, room.items.items.len);
    try testing.expectEqualStrings(room.items.items[before].event_id, room.items.items[before + 1].reply_to.?);
    try testing.expectEqual(model.joined.items[0], room);
}

test "a lively source moves the unread counts of the rooms" {
    var source: Source = try .init(testing.allocator, .{ .is_lively = true });
    defer source.deinit();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    try source.signInNow(&model, 0);
    var before: u64 = 0;
    for (model.joined.items) |r| before += r.notification_count;
    var now: i64 = 0;
    for (0..40) |_| {
        now = source.nextDue(&model).?;
        try source.serve(&model, now);
    }
    var after: u64 = 0;
    for (model.joined.items) |r| after += r.notification_count;
    try testing.expect(after > before);
}

test "a picture that the user uploads comes back from the demo's server" {
    var source: Source = try .init(testing.allocator, .{ .is_lively = false });
    defer source.deinit();
    var model: Model = .init(testing.allocator);
    defer model.deinit();
    try source.signInNow(&model, 0);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a b.png", .data = "picture" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "a b.png", testing.allocator);
    defer testing.allocator.free(path);
    const room = model.roomById("!random:example.org").?;
    try model.savePack(.{ .place = .{ .room_id = room.id }, .is_new = true, .edit = .{ .changes = &.{
        .{ .add = .{ .serial = 0, .shortcode = "a_b", .picture = .{ .local = path } } },
    } } });
    try source.serve(&model, 0);
    try source.serve(&model, delays.file);
    try source.serve(&model, delays.file + delays.echo);
    try testing.expectEqual(1, model.saving.done);
    const image = room.packs[2].images[0];
    const answer = try source.file(testing.allocator, testing.io, .{ .source = .{ .url = image.source }, .want = .whole });
    defer testing.allocator.free(answer.bytes);
    try testing.expectEqualStrings("picture", answer.bytes);
    // A pack that is not for every room stays in its own, under its name.
    try testing.expectEqual(content.packs.len, model.packs.len);
    try testing.expectEqualStrings("Random", room.packs[2].name);
}
