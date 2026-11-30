//! Watching file descriptors and processes on the main thread, with the
//! Wayland backend's own loop: a handler runs when a pipe has bytes to read,
//! or once when a child process exits (its pidfd becomes readable). Nothing
//! polls.
const std = @import("std");
const linux = std.os.linux;
const loop = @import("loop.zig");

pub const Handler = *const fn (ctx: ?*anyopaque) callconv(.c) void;

const Source = struct {
    base: loop.Source,
    ctx: ?*anyopaque,
    handler: Handler,
    /// A process's pidfd: nanoui's, closed with the watch; fires once.
    pidfd: bool = false,
    watched: bool = true,

    fn fire(b: *loop.Source, _: i16) void {
        const s: *Source = @fieldParentPtr("base", b);
        if (s.pidfd) {
            loop.unwatch(&s.base);
            s.watched = false;
        }
        s.handler(s.ctx);
    }
};

/// A source that calls its handler on the main thread until canceled.
pub const Watch = struct {
    source: *Source,

    pub fn cancel(w: Watch) void {
        const s = w.source;
        if (s.watched) loop.unwatch(&s.base);
        if (s.pidfd) _ = linux.close(s.base.fd);
        std.heap.c_allocator.destroy(s);
    }
};

fn make(fd: linux.fd_t, pidfd: bool, ctx: ?*anyopaque, handler: Handler) !Watch {
    try loop.start();
    const s = try std.heap.c_allocator.create(Source);
    errdefer std.heap.c_allocator.destroy(s);
    s.* = .{ .base = .{ .fd = fd, .fire = Source.fire }, .ctx = ctx, .handler = handler, .pidfd = pidfd };
    if (!loop.watch(&s.base)) return error.TooManyWatches;
    return .{ .source = s };
}

/// Calls `handler(ctx)` on the main thread whenever `fd` can be read
/// (and at end of file). The handler reads what is there.
pub fn readable(fd: std.posix.fd_t, ctx: ?*anyopaque, handler: Handler) !Watch {
    return make(fd, false, ctx, handler);
}

/// Calls `handler(ctx)` on the main thread when process `pid` exits.
pub fn exited(pid: std.posix.pid_t, ctx: ?*anyopaque, handler: Handler) !Watch {
    const r = linux.pidfd_open(pid, 0);
    if (linux.errno(r) != .SUCCESS) return error.ProcessWatchUnsupported;
    const fd: linux.fd_t = @intCast(r);
    errdefer _ = linux.close(fd);
    return make(fd, true, ctx, handler);
}
