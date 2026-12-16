//! akroma with no window system: the model, the demo source that
//! fills it, and the views that show it. `main.zig` opens a window of them
//! with zui's native backend, and the tests drive them through zui's
//! testing harness.

pub const Model = @import("Model.zig");
pub const Room = @import("Room.zig");
pub const sheet = @import("sheet.zig");
pub const views = struct {
    pub const Shell = @import("views/Shell.zig");
    pub const State = @import("views/State.zig");
    pub const keys = @import("views/keys.zig");
};
pub const demo = struct {
    pub const Source = @import("demo/Source.zig");
    pub const content = @import("demo/content.zig");
    pub const pictures = @import("demo/pictures.zig");
};

test {
    _ = Model;
    _ = Room;
    _ = demo.Source;
    _ = demo.pictures;
    _ = @import("views/time.zig");
    _ = @import("views/look.zig");
    _ = @import("views/State.zig");
    _ = @import("views/sign_in.zig");
    _ = @import("views/RoomList.zig");
    _ = @import("views/Timeline.zig");
    _ = @import("views/Message.zig");
    _ = @import("views/Shell.zig");
}
