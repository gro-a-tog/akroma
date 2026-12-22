//! The window's sheet, `app.css` with the Meniscus sheets it imports,
//! embedded at build time by zui's `css.imports.embed`.

const std = @import("std");
const zui = @import("zui");
const meniscus = @import("meniscus");

/// Sends the paths under `meniscus/` to the Meniscus package, and the rest
/// to this directory.
const Files = struct {
    pub fn embed(comptime path: []const u8) [:0]const u8 {
        if (comptime std.mem.cutPrefix(u8, path, "meniscus/")) |rest| return meniscus.embed(rest);
        return @embedFile(path);
    }
};

pub const source = zui.css.imports.embed(Files, "app.css");
