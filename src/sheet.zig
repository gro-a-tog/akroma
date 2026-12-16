//! The window's sheet, `app.css` with the Meniscus sheets it imports,
//! compiled into the program at build time by zui's `css.imports.embed`,
//! as the README of Meniscus says to take it.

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
