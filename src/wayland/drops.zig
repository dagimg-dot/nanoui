//! Files dragged onto a window from other apps: the drag half of
//! wl_data_device, beside the clipboard's. Only a copy is asked for, never a
//! move or a delete, and only over a box that takes drops.
const std = @import("std");
const linux = std.os.linux;
const loop = @import("loop.zig");
const Display = @import("display.zig").Display;
const Point = @import("../ui/types.zig").Point;
const wire = @import("wire.zig");

/// Links, one to a line (RFC 2483).
pub const mime = "text/uri-list";
/// More than any list of files, and an end to one that never stops.
const max_bytes = 16 << 20;
/// wl_data_device_manager's action.
const copy = 1;

pub const Drops = struct {
    over: ?Drag = null,
    reading: ?*Reading = null,

    /// Over one of the app's windows.
    const Drag = struct {
        offer: u32,
        serial: u32,
        surface: u32,
        files: bool,
        at: Point = .{ .x = 0, .y = 0 },
        /// What the other app was told last: whether they can be dropped here.
        taken: bool = false,
    };

    pub fn deinit(s: *Drops) void {
        if (s.reading) |r| r.free();
    }

    pub fn event(s: *Drops, d: *Display, e: wire.Event) void {
        var r = e.reader();
        switch (e.opcode) {
            1 => { // enter(serial, surface, x, y, offer or null)
                const serial = r.uint();
                const surface = r.uint();
                const at = point(&r);
                const offer = r.uint();
                if (offer == 0) return;
                s.over = .{ .offer = offer, .serial = serial, .surface = surface, .files = offer == d.clipboard.pending_offer and d.clipboard.pending_files };
                s.move(d, at);
            },
            2 => if (s.gone(d)) |drag| release(d, drag.offer), // leave
            3 => { // motion(time, x, y)
                _ = r.uint();
                s.move(d, point(&r));
            },
            4 => { // drop
                const drag = s.gone(d) orelse return;
                if (!drag.taken) return release(d, drag.offer);
                // One at a time: the last one counts.
                if (s.reading) |old| old.end(false);
                Reading.start(d, drag) catch |err| {
                    std.log.warn("wayland: dropped files can't be read: {t}", .{err});
                    release(d, drag.offer);
                };
            },
            else => {},
        }
    }

    /// The window of `surface` is closing: nothing is dropped on it any more.
    pub fn forget(s: *Drops, d: *Display, surface: u32) void {
        if (s.over) |drag| if (drag.surface == surface) {
            s.over = null;
            release(d, drag.offer);
        };
        if (s.reading) |r| if (r.drag.surface == surface) r.end(false);
    }

    fn move(s: *Drops, d: *Display, at: Point) void {
        const drag = s.over orelse return;
        const cb = d.seat_cb orelse return;
        if (!drag.files) return;
        const taken = cb.drag(cb.ctx, drag.surface, at);
        // The window may have closed as it drew the drag.
        const over = if (s.over) |*o| o else return;
        over.at = at;
        if (taken == over.taken) return;
        over.taken = taken;
        d.request(over.offer, 0, &.{ .{ .uint = over.serial }, .{ .string = if (taken) mime else null } }); // accept
        if (d.data_devices_version < 3) return;
        const action: u32 = if (taken) copy else 0;
        d.request(over.offer, 4, &.{ .{ .uint = action }, .{ .uint = action } }); // set_actions
    }

    /// Takes the drag from its window.
    fn gone(s: *Drops, d: *Display) ?Drag {
        const drag = s.over orelse return null;
        s.over = null;
        if (drag.files) if (d.seat_cb) |cb| {
            _ = cb.drag(cb.ctx, drag.surface, null);
        };
        return drag;
    }
};

/// Dropped files on their way through a pipe: the other app writes in its own
/// time, and the window doesn't wait.
const Reading = struct {
    d: *Display,
    drag: Drops.Drag,
    source: loop.Source,
    text: std.ArrayList(u8) = .empty,

    fn start(d: *Display, drag: Drops.Drag) !void {
        const fds = try pipe();
        errdefer _ = linux.close(fds[0]);
        defer _ = linux.close(fds[1]);
        const r = try d.gpa.create(Reading);
        errdefer d.gpa.destroy(r);
        r.* = .{ .d = d, .drag = drag, .source = .{ .fd = fds[0], .fire = readable } };
        if (!loop.watch(&r.source)) return error.TooManyWatches;
        d.request(drag.offer, 1, &.{ .{ .string = mime }, .{ .fd = fds[1] } }); // receive
        d.drops.reading = r;
    }

    fn readable(source: *loop.Source, _: i16) void {
        const r: *Reading = @fieldParentPtr("source", source);
        var buf: [4096]u8 = undefined;
        while (true) {
            const rc = linux.read(source.fd, &buf, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => return,
                else => return r.end(false),
            }
            if (rc == 0) return r.end(true);
            if (r.text.items.len + rc > max_bytes) return r.end(false);
            r.text.appendSlice(r.d.gpa, buf[0..rc]) catch return r.end(false);
        }
    }

    /// Gives the window the files, when all of the list came.
    fn end(r: *Reading, whole: bool) void {
        const d = r.d;
        defer r.free();
        d.drops.reading = null;
        if (whole and d.data_devices_version >= 3) d.request(r.drag.offer, 3, &.{}); // finish
        release(d, r.drag.offer);
        if (!whole) return;
        var urls: std.ArrayList([]const u8) = .empty;
        defer urls.deinit(d.gpa);
        var lines = std.mem.splitScalar(u8, r.text.items, '\n');
        while (lines.next()) |line| if (link(line)) |url| urls.append(d.gpa, url) catch return;
        if (urls.items.len > 0) if (d.seat_cb) |cb| cb.drop(cb.ctx, r.drag.surface, r.drag.at, urls.items);
    }

    fn free(r: *Reading) void {
        loop.unwatch(&r.source);
        _ = linux.close(r.source.fd);
        r.text.deinit(r.d.gpa);
        r.d.gpa.destroy(r);
    }
};

/// The link in a line, none in a comment. A link escapes tabs and the like: a
/// source that sends them raw is not believed.
fn link(line: []const u8) ?[]const u8 {
    const url = std.mem.trim(u8, line, " \t\r\x00");
    if (url.len == 0 or url[0] == '#') return null;
    for (url) |ch| if (std.ascii.isControl(ch)) return null;
    return url;
}

fn point(r: *wire.Reader) Point {
    return .{ .x = @floatCast(r.fixed()), .y = @floatCast(r.fixed()) };
}

fn release(d: *Display, offer: u32) void {
    _ = d.handlers.remove(offer);
    d.request(offer, 2, &.{}); // destroy
}

/// Only the first end, the one read here, doesn't wait. The other app writes
/// to the second as to any other, and may give up on one that is full.
fn pipe() ![2]linux.fd_t {
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.SystemResources;
    const flags: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    if (linux.errno(linux.fcntl(fds[0], linux.F.SETFL, flags)) != .SUCCESS) {
        for (fds) |fd| _ = linux.close(fd);
        return error.SystemResources;
    }
    return fds;
}

/// A connection whose other end is the test.
const Tried = struct {
    const testing = std.testing;
    const device = 7;
    const offer = 0xff000001;
    const window = 9;

    d: *Display,
    compositor: wire.Conn,
    /// Whether there is a box under the drag that takes drops.
    takes: bool = true,
    hovered: ?Point = null,
    dropped_at: ?Point = null,
    dropped: std.ArrayList(u8) = .empty,

    fn init(x: *Tried, version: u32) !void {
        try loop.start();
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS) return error.SkipZigTest;
        x.* = .{ .d = try testing.allocator.create(Display), .compositor = .{ .fd = fds[1] } };
        x.d.* = .{ .gpa = testing.allocator, .conn = .{ .fd = fds[0] }, .source = undefined, .data_device = device, .data_devices_version = version, .seat_cb = @as(@import("display.zig").Seat, undefined) };
        x.d.seat_cb.?.ctx = x;
        x.d.seat_cb.?.drag = drag;
        x.d.seat_cb.?.drop = drop;
    }

    fn deinit(x: *Tried) void {
        x.d.deinit();
        x.compositor.close();
        x.dropped.deinit(testing.allocator);
    }

    fn of(ctx: *anyopaque) *Tried {
        return @ptrCast(@alignCast(ctx));
    }

    fn drag(ctx: *anyopaque, surface: u32, at: ?Point) bool {
        testing.expectEqual(window, surface) catch unreachable;
        of(ctx).hovered = at;
        return at != null and of(ctx).takes;
    }

    fn drop(ctx: *anyopaque, _: u32, at: Point, urls: []const []const u8) void {
        of(ctx).dropped_at = at;
        for (urls) |url| of(ctx).dropped.print(testing.allocator, "{s}\n", .{url}) catch unreachable;
    }

    /// The device's event, heard before this returns.
    fn send(x: *Tried, opcode: u16, args: []const wire.Arg) !void {
        try x.sendTo(device, opcode, args);
    }

    fn sendTo(x: *Tried, object: u32, opcode: u16, args: []const wire.Arg) !void {
        try x.compositor.request(object, opcode, args);
        try x.compositor.flush();
        _ = try x.d.conn.read(false);
        x.d.dispatch();
    }

    fn enter(x: *Tried, types: []const []const u8) !void {
        try x.send(0, &.{.{ .new_id = offer }});
        for (types) |t| try x.sendTo(offer, 0, &.{.{ .string = t }});
        try x.send(1, &.{ .{ .uint = 5 }, .{ .object = window }, .{ .fixed = 10 }, .{ .fixed = 20.5 }, .{ .object = offer } });
    }

    fn motion(x: *Tried, at: Point) !void {
        try x.send(3, &.{ .{ .uint = 0 }, .{ .fixed = at.x }, .{ .fixed = at.y } });
    }

    /// The next request, which is one of the offer's.
    fn expectAsked(x: *Tried, opcode: u16, args: []const u32) !void {
        x.d.flush();
        _ = x.compositor.read(false) catch {};
        const e = x.compositor.next() orelse return error.NothingAsked;
        try testing.expectEqual(offer, e.object);
        try testing.expectEqual(opcode, e.opcode);
        var r = e.reader();
        for (args) |arg| try testing.expectEqual(arg, r.uint());
    }

    fn expectQuiet(x: *Tried) !void {
        x.d.flush();
        _ = x.compositor.read(false) catch {};
        try testing.expectEqual(null, x.compositor.next());
    }

    /// The end the files are written to, once they were dropped.
    fn receive(x: *Tried) !linux.fd_t {
        try x.send(4, &.{});
        try x.expectAsked(1, &.{mime.len + 1});
        const fd = x.compositor.takeFd() orelse return error.NoPipe;
        try testing.expect(waitsNot(x.d.drops.reading.?.source.fd));
        try testing.expect(!waitsNot(fd));
        return fd;
    }

    fn waitsNot(fd: linux.fd_t) bool {
        const flags: linux.O = @bitCast(@as(u32, @intCast(linux.fcntl(fd, linux.F.GETFL, 0))));
        return flags.NONBLOCK;
    }
};

test "files dropped where a box takes them reach the view, however they arrive" {
    for ([_]u32{ 1, 3 }) |version| {
        var x: Tried = undefined;
        try x.init(version);
        defer x.deinit();
        try x.enter(&.{ "text/plain", mime });
        try x.expectAsked(0, &.{ 5, mime.len + 1 });
        if (version >= 3) try x.expectAsked(4, &.{ copy, copy });
        try std.testing.expectEqual(Point{ .x = 10, .y = 20.5 }, x.hovered.?);
        try x.motion(.{ .x = 30, .y = 40 });
        try x.expectQuiet();

        const fd = try x.receive();
        try std.testing.expectEqual(null, x.hovered);
        const parts = [_][]const u8{ "# from a test\r\nfile:///v/Ep%201", ".mkv\r\nfile:///v/raw\x01byte\r\n\r\nhttps://example.com/film\r\n\x00" };
        for (parts) |part| {
            _ = linux.write(fd, part.ptr, part.len);
            loop.runOnce(null, 1000);
            try std.testing.expectEqual(null, x.dropped_at);
        }
        try x.expectQuiet();
        _ = linux.close(fd);
        loop.runOnce(null, 1000);
        if (version >= 3) try x.expectAsked(3, &.{});
        try x.expectAsked(2, &.{});
        try std.testing.expectEqual(Point{ .x = 30, .y = 40 }, x.dropped_at.?);
        try std.testing.expectEqualStrings("file:///v/Ep%201.mkv\nhttps://example.com/film\n", x.dropped.items);
        // What some compositors send after a drop too.
        try x.send(2, &.{});
        try x.expectQuiet();
    }
}

test "the other app is told where its files can be dropped, and where not" {
    var x: Tried = undefined;
    try x.init(3);
    defer x.deinit();
    x.takes = false;
    try x.enter(&.{mime});
    try x.expectQuiet();
    x.takes = true;
    try x.motion(.{ .x = 30, .y = 40 });
    try x.expectAsked(0, &.{ 5, mime.len + 1 });
    try x.expectAsked(4, &.{ copy, copy });
    x.takes = false;
    try x.motion(.{ .x = 10, .y = 20 });
    try x.expectAsked(0, &.{ 5, 0 });
    try x.expectAsked(4, &.{ 0, 0 });
    // Dropped before the other app heard.
    try x.send(4, &.{});
    try x.expectAsked(2, &.{});
    try std.testing.expectEqual(null, x.hovered);
    try std.testing.expectEqual(null, x.d.drops.reading);
}

test "a drag without files is not for the window" {
    var x: Tried = undefined;
    try x.init(3);
    defer x.deinit();
    try x.enter(&.{"text/plain"});
    try x.motion(.{ .x = 30, .y = 40 });
    try x.expectQuiet();
    try std.testing.expectEqual(null, x.hovered);
    try x.send(2, &.{});
    try x.expectAsked(2, &.{});
}

test "a window that closes takes the drag over it, and files on their way, with it" {
    var x: Tried = undefined;
    try x.init(3);
    defer x.deinit();
    try x.enter(&.{mime});
    try x.expectAsked(0, &.{5});
    try x.expectAsked(4, &.{copy});
    x.d.drops.forget(x.d, Tried.window + 1);
    try x.expectQuiet();
    x.d.drops.forget(x.d, Tried.window);
    try x.expectAsked(2, &.{});
    try x.motion(.{ .x = 30, .y = 40 });
    try x.expectQuiet();

    try x.enter(&.{mime});
    try x.expectAsked(0, &.{5});
    try x.expectAsked(4, &.{copy});
    const fd = try x.receive();
    x.d.drops.forget(x.d, Tried.window);
    try x.expectAsked(2, &.{});
    _ = linux.close(fd);
    loop.runOnce(null, 0);
    try x.expectQuiet();
    try std.testing.expectEqual(null, x.dropped_at);
}

test "a second drop ends the first one, which never came to an end" {
    var x: Tried = undefined;
    try x.init(3);
    defer x.deinit();
    var ends: [2]linux.fd_t = undefined;
    for (&ends, 0..) |*fd, i| {
        try x.enter(&.{mime});
        try x.expectAsked(0, &.{5});
        try x.expectAsked(4, &.{copy});
        if (i == 0) {
            fd.* = try x.receive();
            continue;
        }
        try x.send(4, &.{});
        try x.expectAsked(2, &.{});
        try x.expectAsked(1, &.{mime.len + 1});
        fd.* = x.compositor.takeFd() orelse return error.NoPipe;
    }
    const url = "file:///v/second.mkv";
    _ = linux.write(ends[1], url, url.len);
    for (ends) |fd| _ = linux.close(fd);
    loop.runOnce(null, 1000);
    try std.testing.expectEqualStrings(url ++ "\n", x.dropped.items);
}
