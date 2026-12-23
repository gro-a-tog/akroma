//! Where the views find the bytes of a picture: in the model, or in the
//! media cache, asked while a view renders with its own `Ui.invalidator`,
//! so that only its body runs again once the picture came. Each kind of
//! picture asks one size, so that views of one picture share a download.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zui = @import("zui");
const Ui = zui.Ui;
const Room = @import("../Room.zig");
const media = @import("../media.zig");
const Cache = media.Cache;

/// The size of every avatar's thumbnail, twice the largest avatar, for a
/// screen of two pixels to a point. Synapse makes it of its own sizes.
pub const avatar: Cache.Want = .{ .thumbnail = .{ .width = 96, .height = 96, .is_cropped = true } };

/// The size of a picture's thumbnail in the timeline, which shows it 320
/// points wide at most.
pub const timeline: Cache.Want = .{ .thumbnail = .{ .width = 640, .height = 480 } };

/// The size of a custom emoticon's thumbnail, twice the tallest it shows,
/// among emoji alone.
pub const emoticon: Cache.Want = .{ .thumbnail = .{ .width = 96, .height = 96, .is_animated = true } };

/// The size of a sticker's thumbnail in the timeline, twice
/// `Message.sticker_size`.
pub const sticker: Cache.Want = .{ .thumbnail = .{ .width = 384, .height = 384, .is_animated = true } };

/// The size of a sticker's thumbnail in the picker, twice as large as it
/// shows there. It stands still, since many show at once.
pub const sticker_offer: Cache.Want = .{ .thumbnail = .{ .width = 136, .height = 136 } };

/// A box `width` by `height`, or as wide as its parent where that is
/// narrower, with the same proportions.
pub fn boxWithin(width: f32, height: f32) zui.style.Box {
    return .{ .width = .{ .fixed = width }, .max_width = .{ .percent = 1 }, .aspect_ratio = width / height };
}

/// What `image` declared.
pub const Drawn = enum {
    /// The picture, in its box.
    shown,
    /// Nothing: the picture is on its way, and the view's body runs again
    /// once it came.
    loading,
    /// Nothing: the server could not give it, nothing fetches it, or zui
    /// could not read it.
    failed,
};

/// Declares `picture` at the size `want` asks, in `box`, as `Ui.image`
/// does, once its bytes came. When zui let go of a picture whose bytes the
/// cache let go too, asks the cache for them again.
pub fn image(ui: *Ui, cache: ?*Cache, picture: Room.Picture, want: Cache.Want, box: zui.style.Box, look: zui.image.Look) Allocator.Error!Drawn {
    const source = switch (try find(ui, cache, picture, want)) {
        .source => |source| source,
        .loading => return .loading,
        .failed => return .failed,
    };
    return switch (ui.image(source, box, look)) {
        .shown => .shown,
        .loading => .loading,
        .failed => .failed,
        // Only a picture of the cache is named by its key alone.
        .missing => {
            try cache.?.retry(.{ .source = picture.source.?, .want = want }, ui.invalidator());
            return .loading;
        },
    };
}

/// What there is to hand to `Ui.image` of a picture.
const Found = union(enum) {
    source: zui.image.Source,
    /// On its way, and the view's body runs again once it came.
    loading,
    /// The server could not give it, or nothing fetches it.
    failed,
};

/// What there is to show of `picture` at the size `want` asks.
fn find(ui: *const Ui, cache: ?*Cache, picture: Room.Picture, want: Cache.Want) Allocator.Error!Found {
    if (picture.bytes.len != 0) return .{ .source = .{ .bytes = picture.bytes } };
    const source = picture.source orelse return .failed;
    const found = cache orelse return .failed;
    const lookup = try found.get(.{ .source = source, .want = want }, ui.invalidator());
    switch (lookup.state) {
        .ready => {
            const entry = lookup.entry.?;
            // An event pass hands nothing to zui: the render after it does.
            if (ui.mode == .render) try found.hand(entry);
            return .{ .source = .{ .keyed = .{ .key = .fromName(entry.key), .bytes = lookup.bytes } } };
        },
        .handed => return .{ .source = .{ .keyed = .{ .key = .fromName(lookup.entry.?.key) } } },
        .wanted, .fetching => return .loading,
        .failed => return .failed,
    }
}

const testing = std.testing;

/// A view of one avatar of the cache, which counts what each of its runs
/// drew.
const Avatar = struct {
    pub const Props = struct {
        cache: *Cache,
        runs: *std.EnumArray(Drawn, u32),
    };

    pub fn render(_: *Avatar, ui: *Ui, props: Props) !void {
        const picture: Room.Picture = .{ .source = .{ .url = "mxc://example.org/ada" }, .width = 0, .height = 0 };
        const drawn = try image(ui, props.cache, picture, avatar, .{ .width = .{ .fixed = 48 }, .height = .{ .fixed = 48 } }, .{});
        props.runs.getPtr(drawn).* += 1;
    }
};

/// A window's wake queue, which a test waits on.
const Inbox = struct {
    wake: zui.input.Wake = .init(notify),
    woken: std.Io.Event = .unset,

    fn notify(wake: *zui.input.Wake, io: std.Io) void {
        const inbox: *Inbox = @fieldParentPtr("wake", wake);
        inbox.woken.set(io);
    }

    /// Waits for a post, hands what was posted to the window of `driver`,
    /// and runs its frames.
    fn deliver(inbox: *Inbox, driver: anytype) !void {
        try inbox.woken.wait(testing.io);
        inbox.woken.reset();
        var buffer: [zui.input.Wake.capacity]zui.input.Wake.Token = undefined;
        try driver.window.wake(inbox.wake.drain(testing.io, &buffer));
        try driver.settle();
    }
};

test "a picture whose bytes the cache let go shows while zui holds it, and comes again once zui does not" {
    const gpa = testing.allocator;
    var cache: Cache = .init(gpa, testing.io, .{});
    defer cache.deinit();
    const request: Cache.Request = .{ .source = .{ .url = "mxc://example.org/ada" }, .want = avatar };
    _ = try cache.get(request, null);
    const pixels: [4][4]u8 = @splat(.{ 0x20, 0x60, 0xa0, 0xff });
    cache.finish((try cache.next()).?, .{ .bytes = try zui.image.encodePng(gpa, 2, 2, std.mem.sliceAsBytes(&pixels)) });

    var inbox: Inbox = .{};
    var runs: std.EnumArray(Drawn, u32) = .initFill(0);
    var harness: zui.testing.Harness = .init(gpa, testing.io, .{});
    defer harness.deinit();
    const w = try harness.openWindow(Avatar, .{ .cache = &cache, .runs = &runs }, .{ .wake = &inbox.wake });
    // zui decodes its copy of the bytes off the frame, and the body runs
    // again once they are a picture.
    try inbox.deliver(w);
    try testing.expectEqual(1, runs.get(.shown));
    cache.trim();
    try testing.expectEqual(Cache.State.handed, (try cache.get(request, null)).state);

    // The body runs again, as when a reaction comes to the message: zui
    // holds the picture, and nothing stands in for it.
    runs = .initFill(0);
    w.window.invalidate();
    try w.settle();
    try testing.expectEqual(1, runs.get(.shown));
    try testing.expectEqual(0, runs.get(.loading));
    try testing.expectEqual(0, cache.queue.items.len);

    // A window that holds no picture under the key asks for the bytes.
    var other: Inbox = .{};
    runs = .initFill(0);
    _ = try harness.openWindow(Avatar, .{ .cache = &cache, .runs = &runs }, .{ .wake = &other.wake });
    try testing.expectEqual(0, runs.get(.shown));
    try testing.expect(runs.get(.loading) != 0);
    const again = (try cache.next()).?;
    try testing.expectEqualStrings("mxc://example.org/ada", again.request.source.url);
    cache.finish(again, .failed);
}
