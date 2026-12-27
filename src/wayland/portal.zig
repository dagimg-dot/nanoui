//! What the desktop is set to (the `gnome` package reads it from the XDG
//! desktop portal), asked for once and then followed on the app's loop.
const std = @import("std");
const gnome = @import("gnome");
const loop = @import("loop.zig");

var now: ?gnome.Settings = null;
var source: loop.Source = .{ .fd = -1, .fire = fire };
/// Called when a setting changes (the app asks its windows for frames).
pub var on_change: ?*const fn () void = null;

/// The first call gives the desktop a quarter second to answer. What comes
/// later, from a portal that was still starting, comes as a change.
pub fn settings() *const gnome.Settings {
    if (now) |*s| return s;
    now = .connect(if (std.c.getenv("DBUS_SESSION_BUS_ADDRESS")) |a| std.mem.span(a) else null);
    const s = &now.?;
    s.wait(250);
    if (s.fd >= 0) {
        source.fd = s.fd;
        _ = loop.watch(&source);
    }
    return s;
}

fn fire(_: *loop.Source, _: i16) void {
    const s = &now.?;
    const changed = s.receive();
    if (s.fd < 0) loop.unwatch(&source);
    if (changed) if (on_change) |f| f();
}

test "the desktop's settings can be asked, whatever there is to answer" {
    _ = settings();
}
