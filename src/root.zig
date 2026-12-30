//! Akroma without a window system: the model, the sources that fill
//! it, and the views that show it.

pub const Model = @import("Model.zig");
pub const Room = @import("Room.zig");
pub const Draft = @import("Draft.zig");
pub const Formatted = @import("Formatted.zig");
pub const Pack = @import("Pack.zig");
pub const media = @import("media.zig");
pub const Notifier = @import("Notifier.zig");
pub const Trust = @import("Trust.zig");
pub const sheet = @import("sheet.zig");
pub const views = struct {
    pub const Shell = @import("views/Shell.zig");
    pub const State = @import("views/State.zig");
    pub const Zone = @import("views/Zone.zig");
    pub const keys = @import("views/keys.zig");
};
pub const homeserver = struct {
    pub const Source = @import("homeserver/Source.zig");
    pub const Accounts = @import("homeserver/Accounts.zig");
};
pub const demo = struct {
    pub const Source = @import("demo/Source.zig");
    pub const content = @import("demo/content.zig");
    pub const pictures = @import("demo/pictures.zig");
};

test {
    _ = Model;
    _ = Room;
    _ = Draft;
    _ = Formatted;
    _ = Formatted.html;
    _ = Formatted.markdown;
    _ = Pack;
    _ = media;
    _ = Notifier;
    _ = Trust;
    _ = @import("homeserver/trust.zig");
    _ = @import("homeserver/Drafts.zig");
    _ = demo.Source;
    _ = homeserver.Source;
    _ = homeserver.Accounts;
    _ = @import("homeserver/Worker.zig");
    _ = @import("homeserver/packs.zig");
    _ = @import("homeserver/media_content.zig");
    _ = @import("homeserver/media_test.zig");
    _ = demo.pictures;
    _ = @import("views/time.zig");
    _ = views.Zone;
    _ = @import("views/look.zig");
    _ = @import("views/State.zig");
    _ = @import("views/Completion.zig");
    _ = @import("views/PackEditor.zig");
    _ = @import("views/PackPage.zig");
    _ = @import("views/sign_in.zig");
    _ = @import("views/RoomList.zig");
    _ = @import("views/Timeline.zig");
    _ = @import("views/Message.zig");
    _ = @import("views/formatting.zig");
    _ = @import("views/StickerPicker.zig");
    _ = @import("views/Sound.zig");
    _ = @import("views/pictures.zig");
    _ = @import("views/Shell.zig");
    _ = @import("views/TrustPage.zig");
}
