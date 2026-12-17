//! Where the views find the bytes of a picture: in the model, for one the
//! demo drew or the account just sent, or in the media cache, which a
//! fetcher fills from the server. A view asks while it renders, with its
//! own `Ui.invalidator`, so that its body, and no other, runs again once
//! the picture came.
//!
//! Each kind of picture asks one size, so that every view that shows the
//! same avatar or the same message shares one download.
//!
//! A picture from the cache goes to zui under the key of its request, which
//! names its source and its size (`zui.image.Source.keyed`), so that zui
//! lets it go once no view draws it and its budget is spent, and the cache
//! may forget the bytes. A picture the model holds goes by its bytes, which
//! live as long as the model.

const zui = @import("zui");
const Ui = zui.Ui;
const Allocator = @import("std").mem.Allocator;
const Room = @import("../Room.zig");
const media = @import("../media.zig");
const Cache = media.Cache;

/// The size of every avatar's thumbnail, twice the largest avatar, for a
/// screen of two pixels to a point. Synapse makes it of its own sizes.
pub const avatar: Cache.Want = .{ .thumbnail = .{ .width = 96, .height = 96, .is_cropped = true } };

/// The size of a picture's thumbnail in the timeline, which shows it 320
/// points wide at most.
pub const timeline: Cache.Want = .{ .thumbnail = .{ .width = 640, .height = 480 } };

/// What a view shows of a picture: what it hands to `Ui.image`, once the
/// bytes came.
pub const Found = union(enum) {
    source: zui.image.Source,
    /// On its way, and the view's body runs again once it came.
    loading,
    /// The server could not give it, or nothing fetches it.
    failed,
};

/// What there is to show of `picture` at the size `want` asks.
pub fn find(ui: *const Ui, cache: ?*Cache, picture: Room.Picture, want: Cache.Want) Allocator.Error!Found {
    if (picture.bytes.len != 0) return .{ .source = .{ .bytes = picture.bytes } };
    const source = picture.source orelse return .failed;
    const found = cache orelse return .failed;
    const lookup = try found.get(.{ .source = source, .want = want }, ui.invalidator());
    return switch (lookup.state) {
        .ready => .{ .source = .{ .keyed = .{ .key = .fromName(lookup.entry.?.key), .bytes = lookup.bytes } } },
        .wanted, .fetching => .loading,
        .failed => .failed,
    };
}
