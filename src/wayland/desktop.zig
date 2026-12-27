//! The desktop around the app on Wayland without GTK: the clipboard (the
//! seat's data device), opening URLs and files with `xdg-open`, the XDG
//! directories, and whether the desktop wants dark colors (the portal's
//! color-scheme, by `portal.zig`).
const std = @import("std");
const app_mod = @import("app.zig");
const linux_desktop = @import("../linux/desktop.zig");

pub const clipboard = struct {
    pub fn readText(gpa: std.mem.Allocator) !?[]u8 {
        const a = app_mod.current orelse return null;
        const d = a.display_conn orelse return null;
        return d.clipboard.read(d, gpa);
    }

    pub fn writeText(text: []const u8) void {
        const a = app_mod.current orelse return;
        const d = a.display_conn orelse return;
        d.clipboard.write(d, text);
    }

    pub fn changeCount() isize {
        return 0;
    }

    pub fn readImage(_: std.mem.Allocator) !?[]u8 {
        return null;
    }

    pub fn readFiles(_: std.mem.Allocator) !?[][]u8 {
        return null;
    }
};

/// `xdg-open` and the XDG directories need no toolkit: GTK's module's own.
pub const shell = linux_desktop.shell;
pub const Directory = linux_desktop.Directory;
pub const path = linux_desktop.path;

/// Whether the desktop asks for dark colors: `GTK_THEME` where it is set
/// (it names the theme every toolkit app follows), else the portal's
/// color-scheme, read once and then followed.
pub fn isDark() bool {
    if (std.c.getenv("GTK_THEME")) |t| return std.mem.endsWith(u8, std.mem.span(t), ":dark");
    return @import("portal.zig").settings().color_scheme == .dark;
}

pub fn accentColor() [3]f32 {
    return @import("portal.zig").settings().accent orelse .{ 0.21, 0.52, 0.89 };
}
