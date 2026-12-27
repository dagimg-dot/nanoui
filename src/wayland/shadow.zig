//! The shadow around a window that draws its own title bar, on a surface of
//! its own under the window's: the window keeps its size, its pixels and
//! its pointer positions. Drawn small and scaled up by the compositor
//! (`gnome.shadow`). The band of it nearest the window is where the pointer
//! resizes.
const std = @import("std");
const gnome = @import("gnome");
const linux = std.os.linux;
const disp = @import("display.zig");
const Display = disp.Display;
const wire = @import("wire.zig");

pub const margin = gnome.shadow.margin;

const Look = struct { w: u31, h: u31, active: bool };

pub const Shadow = struct {
    surface: u32 = 0,
    sub: u32 = 0,
    viewport: u32 = 0,
    shown: ?Look = null,

    /// The shadow of a window `w` × `h` points, or none (null). It shows
    /// with the window's next commit, so the two never part.
    pub fn set(s: *Shadow, d: *Display, window: u32, look: ?Look) void {
        if (std.meta.eql(look, s.shown)) return;
        const l = look orelse {
            s.shown = null;
            d.request(s.surface, 1, &.{ .{ .object = 0 }, .{ .int = 0 }, .{ .int = 0 } });
            d.request(s.surface, 6, &.{});
            return;
        };
        if (s.surface == 0) s.open(d, window) catch return;
        const w = gnome.shadow.across(l.w);
        const h = gnome.shadow.across(l.h);
        const buffer = make(d, l, w, h) catch return;
        s.shown = l;
        d.request(s.surface, 1, &.{ .{ .object = buffer }, .{ .int = 0 }, .{ .int = 0 } });
        d.request(s.surface, 9, &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = w }, .{ .int = h } });
        d.request(s.viewport, 2, &.{ .{ .int = @as(i32, w) * gnome.shadow.coarse }, .{ .int = @as(i32, h) * gnome.shadow.coarse } });
        const reach: i32 = gnome.titlebar.reach;
        d.setRegion(s.surface, 5, &.{.{ margin - reach, margin - reach, l.w + 2 * reach, l.h + 2 * reach }});
        d.request(s.surface, 6, &.{});
    }

    fn open(s: *Shadow, d: *Display, window: u32) !void {
        if (d.subcompositor == 0 or d.viewporter == 0) return error.Unsupported;
        s.surface = try d.make(null);
        d.request(d.compositor, 0, &.{.{ .new_id = s.surface }});
        s.sub = try d.make(null);
        d.request(d.subcompositor, 1, &.{ .{ .new_id = s.sub }, .{ .object = s.surface }, .{ .object = window } });
        d.request(s.sub, 1, &.{ .{ .int = -margin }, .{ .int = -margin } });
        d.request(s.sub, 3, &.{.{ .object = window }}); // below the window
        s.viewport = try d.make(null);
        d.request(d.viewporter, 1, &.{ .{ .new_id = s.viewport }, .{ .object = s.surface } });
    }

    pub fn close(s: *Shadow, d: *Display) void {
        if (s.surface == 0) return;
        d.request(s.viewport, 0, &.{});
        d.request(s.sub, 0, &.{});
        d.request(s.surface, 0, &.{});
        s.* = .{};
    }
};

/// A buffer holding the shadow. The compositor keeps what it needs of it,
/// and it goes as soon as it is given back.
fn make(d: *Display, l: Look, w: i32, h: i32) !u32 {
    const size: usize = @intCast(w * h * 4);
    const rc = linux.memfd_create("nanoui-shadow", linux.MFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    if (linux.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.SystemResources;
    const map = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (linux.errno(map) != .SUCCESS) return error.SystemResources;
    defer _ = linux.munmap(@ptrFromInt(map), size);
    const px: [*]u32 = @ptrFromInt(map);
    gnome.shadow.draw(px[0 .. size / 4], l.w, l.h, l.active);

    const pool = try d.make(null);
    d.request(d.shm, 0, &.{ .{ .new_id = pool }, .{ .fd = fd }, .{ .int = @intCast(size) } });
    const id = try d.make(.{ .ctx = d, .event = released });
    d.request(pool, 0, &.{ .{ .new_id = id }, .{ .int = 0 }, .{ .int = w }, .{ .int = h }, .{ .int = w * 4 }, .{ .uint = 0 } });
    d.request(pool, 1, &.{});
    d.flush(); // the file is sent before it is closed here
    return id;
}

fn released(_: *anyopaque, d: *Display, e: wire.Event) void {
    if (e.opcode == 0) d.request(e.object, 0, &.{});
}
