//! The Wayland wire protocol, spoken straight to the compositor's socket,
//! with no libwayland: a message is the object's id, then its size and
//! opcode in one word, then its arguments, each padded to four bytes. File
//! descriptors travel beside the bytes, in SCM_RIGHTS.
//!
//! One connection, one thread: the window's event loop. Objects are plain
//! ids; what each one is, and what its events mean, is the caller's (see
//! `client.zig`).
const std = @import("std");
const linux = std.os.linux;

pub const Error = error{ NoDisplay, ConnectFailed, Disconnected, MessageTooBig, ProtocolError, OutOfIds, BadFd };

/// An argument of a request, as the protocol XML types them.
pub const Arg = union(enum) {
    int: i32,
    uint: u32,
    /// Sent as 24.8 fixed point.
    fixed: f64,
    /// Null only where the protocol allows it.
    string: ?[]const u8,
    object: u32,
    new_id: u32,
    array: []const u8,
    fd: linux.fd_t,
};

/// The display is always object 1.
pub const display_id = 1;

const max_fds = 28;

/// NANOUI_WAYLAND_TRACE: every request and event to stderr, by object and
/// opcode (libwayland's WAYLAND_DEBUG, without the names).
var trace: ?bool = null;

fn tracing() bool {
    if (trace == null) trace = std.c.getenv("NANOUI_WAYLAND_TRACE") != null;
    return trace.?;
}

pub const Conn = struct {
    fd: linux.fd_t,
    next_id: u32 = 2,
    /// Ids the compositor has given back (wl_display.delete_id), used again.
    free_ids: [256]u32 = undefined,
    free_len: usize = 0,
    out: [16384]u8 = undefined,
    out_len: usize = 0,
    out_fds: [max_fds]linux.fd_t = undefined,
    out_fd_len: usize = 0,
    in: [32768]u8 = undefined,
    in_start: usize = 0,
    in_end: usize = 0,
    in_fds: [max_fds * 4]linux.fd_t = undefined,
    in_fd_start: usize = 0,
    in_fd_end: usize = 0,

    /// Connects to the compositor named by WAYLAND_DISPLAY (or WAYLAND_SOCKET,
    /// a socket handed over already), under XDG_RUNTIME_DIR.
    pub fn connect(env: anytype) Error!Conn {
        if (env.get("WAYLAND_SOCKET")) |s| {
            const fd = std.fmt.parseInt(linux.fd_t, s, 10) catch return error.NoDisplay;
            return .{ .fd = fd };
        }
        const name = env.get("WAYLAND_DISPLAY") orelse "wayland-0";
        var path: [108]u8 = @splat(0);
        const full = if (name.len > 0 and name[0] == '/')
            std.fmt.bufPrint(&path, "{s}", .{name}) catch return error.NoDisplay
        else blk: {
            const dir = env.get("XDG_RUNTIME_DIR") orelse return error.NoDisplay;
            break :blk std.fmt.bufPrint(&path, "{s}/{s}", .{ dir, name }) catch return error.NoDisplay;
        };
        _ = full;
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return error.ConnectFailed;
        const fd: linux.fd_t = @intCast(rc);
        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = undefined };
        @memcpy(&addr.path, &path);
        if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) {
            _ = linux.close(fd);
            return error.ConnectFailed;
        }
        return .{ .fd = fd };
    }

    pub fn close(c: *Conn) void {
        _ = linux.close(c.fd);
        while (c.in_fd_start < c.in_fd_end) : (c.in_fd_start += 1) _ = linux.close(c.in_fds[c.in_fd_start % c.in_fds.len]);
    }

    /// An id for a new object.
    pub fn newId(c: *Conn) Error!u32 {
        if (c.free_len > 0) {
            c.free_len -= 1;
            return c.free_ids[c.free_len];
        }
        if (c.next_id >= 0xfeffffff) return error.OutOfIds;
        defer c.next_id += 1;
        return c.next_id;
    }

    /// The compositor is done with `id`: it may be given out again.
    pub fn freeId(c: *Conn, id: u32) void {
        if (c.free_len < c.free_ids.len) {
            c.free_ids[c.free_len] = id;
            c.free_len += 1;
        }
    }

    /// Queues a request; `flush` sends it.
    pub fn request(c: *Conn, object: u32, opcode: u16, args: []const Arg) Error!void {
        var size: usize = 8;
        for (args) |a| size += argSize(a);
        if (size > 0xffff or size > c.out.len) return error.MessageTooBig;
        if (c.out_len + size > c.out.len) try c.flush();
        if (tracing()) std.debug.print("wayland -> {d}.{d} ({d} bytes)\n", .{ object, opcode, size });
        const start = c.out_len;
        put(c, u32, object);
        put(c, u32, @as(u32, @intCast(size)) << 16 | opcode);
        for (args) |a| switch (a) {
            .int => |v| put(c, i32, v),
            .uint, .object, .new_id => |v| put(c, u32, v),
            .fixed => |v| put(c, i32, @intFromFloat(@round(v * 256))),
            .string => |s| if (s) |str| {
                put(c, u32, @intCast(str.len + 1));
                bytes(c, str, 1);
            } else put(c, u32, 0),
            .array => |arr| {
                put(c, u32, @intCast(arr.len));
                bytes(c, arr, 0);
            },
            .fd => |fd| {
                if (c.out_fd_len == max_fds) {
                    c.out_len = start;
                    try c.flush();
                    return c.request(object, opcode, args);
                }
                // A copy, kept until it is sent: the caller may close its own
                // first (a buffer made and dropped within one batch).
                const own = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0);
                if (linux.errno(own) != .SUCCESS) {
                    c.out_len = start;
                    return error.BadFd;
                }
                c.out_fds[c.out_fd_len] = @intCast(own);
                c.out_fd_len += 1;
            },
        };
    }

    fn argSize(a: Arg) usize {
        return switch (a) {
            .int, .uint, .fixed, .object, .new_id => 4,
            .string => |s| if (s) |str| 4 + pad(str.len + 1) else 4,
            .array => |arr| 4 + pad(arr.len),
            .fd => 0,
        };
    }

    fn put(c: *Conn, comptime T: type, v: T) void {
        std.mem.writeInt(T, c.out[c.out_len..][0..4], v, .little);
        c.out_len += 4;
    }

    fn bytes(c: *Conn, b: []const u8, nul: usize) void {
        @memcpy(c.out[c.out_len..][0..b.len], b);
        const total = pad(b.len + nul);
        @memset(c.out[c.out_len + b.len ..][0 .. total - b.len], 0);
        c.out_len += total;
    }

    /// Sends what is queued, with its file descriptors.
    pub fn flush(c: *Conn) Error!void {
        var sent: usize = 0;
        while (sent < c.out_len) {
            var iov = [_]std.posix.iovec_const{.{ .base = c.out[sent..].ptr, .len = c.out_len - sent }};
            var cmsg_buf: [cmsgSpace(max_fds * @sizeOf(linux.fd_t))]u8 align(8) = undefined;
            var msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
            if (c.out_fd_len > 0 and sent == 0) {
                const data_len = c.out_fd_len * @sizeOf(linux.fd_t);
                const hdr: *align(8) Cmsghdr = @ptrCast(&cmsg_buf);
                hdr.* = .{ .len = cmsgLen(data_len), .level = linux.SOL.SOCKET, .type = scm_rights };
                @memcpy(cmsg_buf[@sizeOf(Cmsghdr)..][0..data_len], std.mem.sliceAsBytes(c.out_fds[0..c.out_fd_len]));
                msg.control = &cmsg_buf;
                msg.controllen = @intCast(cmsgSpace(data_len));
            }
            const rc = linux.sendmsg(c.fd, &msg, linux.MSG.NOSIGNAL);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => {
                    var p = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.OUT, .revents = 0 }};
                    _ = linux.poll(&p, 1, -1);
                    continue;
                },
                else => return error.Disconnected,
            }
            if (sent == 0) {
                for (c.out_fds[0..c.out_fd_len]) |fd| _ = linux.close(fd);
                c.out_fd_len = 0;
            }
            sent += rc;
        }
        c.out_len = 0;
    }

    /// Reads what the compositor has sent. Blocks only when `wait`.
    pub fn read(c: *Conn, wait: bool) Error!bool {
        if (c.in_start > 0) {
            std.mem.copyForwards(u8, c.in[0 .. c.in_end - c.in_start], c.in[c.in_start..c.in_end]);
            c.in_end -= c.in_start;
            c.in_start = 0;
        }
        if (c.in_end == c.in.len) return error.MessageTooBig;
        var iov = [_]std.posix.iovec{.{ .base = c.in[c.in_end..].ptr, .len = c.in.len - c.in_end }};
        var cmsg_buf: [cmsgSpace(max_fds * @sizeOf(linux.fd_t))]u8 align(8) = undefined;
        var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &cmsg_buf, .controllen = cmsg_buf.len, .flags = 0 };
        while (true) {
            const rc = linux.recvmsg(c.fd, &msg, linux.MSG.CMSG_CLOEXEC | @as(u32, if (wait) 0 else linux.MSG.DONTWAIT));
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.Disconnected;
                    c.in_end += rc;
                    c.takeFds(&msg, &cmsg_buf);
                    return true;
                },
                .INTR => continue,
                .AGAIN => return false,
                else => return error.Disconnected,
            }
        }
    }

    fn takeFds(c: *Conn, msg: *const linux.msghdr, buf: []const u8) void {
        var off: usize = 0;
        while (off + @sizeOf(Cmsghdr) <= msg.controllen) {
            const hdr: *align(1) const Cmsghdr = @ptrCast(buf[off..].ptr);
            if (hdr.len < @sizeOf(Cmsghdr)) break;
            if (hdr.level == linux.SOL.SOCKET and hdr.type == scm_rights) {
                const n = (hdr.len - @sizeOf(Cmsghdr)) / @sizeOf(linux.fd_t);
                for (0..n) |i| {
                    const fd = std.mem.readInt(i32, buf[off + @sizeOf(Cmsghdr) + i * 4 ..][0..4], .little);
                    if (c.in_fd_end - c.in_fd_start < c.in_fds.len) {
                        c.in_fds[c.in_fd_end % c.in_fds.len] = fd;
                        c.in_fd_end += 1;
                    } else _ = linux.close(fd);
                }
            }
            off += cmsgSpace(hdr.len - @sizeOf(Cmsghdr));
        }
    }

    /// The next whole event read, or null until more arrives.
    pub fn next(c: *Conn) ?Event {
        if (c.in_end - c.in_start < 8) return null;
        const object = std.mem.readInt(u32, c.in[c.in_start..][0..4], .little);
        const word = std.mem.readInt(u32, c.in[c.in_start + 4 ..][0..4], .little);
        const size: usize = word >> 16;
        if (size < 8 or c.in_end - c.in_start < size) return null;
        const ev: Event = .{ .object = object, .opcode = @truncate(word), .body = c.in[c.in_start + 8 .. c.in_start + size] };
        c.in_start += size;
        if (tracing()) std.debug.print("wayland <- {d}.{d}\n", .{ object, ev.opcode });
        return ev;
    }

    /// The next file descriptor that arrived (events carry theirs in order).
    pub fn takeFd(c: *Conn) ?linux.fd_t {
        if (c.in_fd_start == c.in_fd_end) return null;
        defer c.in_fd_start += 1;
        return c.in_fds[c.in_fd_start % c.in_fds.len];
    }
};

/// An event as it arrived; read its arguments in order with `Event.reader`.
pub const Event = struct {
    object: u32,
    opcode: u16,
    body: []const u8,

    pub fn reader(e: Event) Reader {
        return .{ .body = e.body };
    }
};

/// Reads an event's arguments in their order. A short or malformed body
/// reads as zeroes rather than failing: the compositor is trusted, and a
/// bad event is dropped by the caller's checks.
pub const Reader = struct {
    body: []const u8,
    pos: usize = 0,

    pub fn uint(r: *Reader) u32 {
        if (r.pos + 4 > r.body.len) return 0;
        defer r.pos += 4;
        return std.mem.readInt(u32, r.body[r.pos..][0..4], .little);
    }

    pub fn int(r: *Reader) i32 {
        return @bitCast(r.uint());
    }

    pub fn fixed(r: *Reader) f64 {
        return @as(f64, @floatFromInt(r.int())) / 256;
    }

    /// The string without its trailing NUL; null when the protocol sent none.
    pub fn string(r: *Reader) ?[]const u8 {
        const len = r.uint();
        if (len == 0) return null;
        if (r.pos + len > r.body.len) return null;
        defer r.pos += pad(len);
        return r.body[r.pos .. r.pos + len - 1];
    }

    pub fn array(r: *Reader) []const u8 {
        const len = r.uint();
        if (r.pos + len > r.body.len) return &.{};
        defer r.pos += pad(len);
        return r.body[r.pos .. r.pos + len];
    }
};

fn pad(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

const scm_rights = 1;
const Cmsghdr = extern struct { len: usize, level: i32, type: i32 };

fn cmsgLen(data: usize) usize {
    return @sizeOf(Cmsghdr) + data;
}

fn cmsgSpace(data: usize) usize {
    return @sizeOf(Cmsghdr) + std.mem.alignForward(usize, data, @sizeOf(usize));
}

fn pairForTest() ![2]Conn {
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS) return error.SkipZigTest;
    return .{ .{ .fd = fds[0] }, .{ .fd = fds[1] } };
}

test "a request reads back as the event it would be, strings and arrays padded" {
    var p = try pairForTest();
    defer p[0].close();
    defer p[1].close();
    try p[0].request(7, 3, &.{ .{ .uint = 42 }, .{ .string = "zmon" }, .{ .fixed = 1.5 }, .{ .array = &.{ 1, 2, 3, 4, 5 } }, .{ .int = -2 }, .{ .string = null } });
    try p[0].flush();
    _ = try p[1].read(true);
    const ev = p[1].next().?;
    try std.testing.expectEqual(@as(u32, 7), ev.object);
    try std.testing.expectEqual(@as(u16, 3), ev.opcode);
    var r = ev.reader();
    try std.testing.expectEqual(@as(u32, 42), r.uint());
    try std.testing.expectEqualStrings("zmon", r.string().?);
    try std.testing.expectEqual(@as(f64, 1.5), r.fixed());
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, r.array());
    try std.testing.expectEqual(@as(i32, -2), r.int());
    try std.testing.expectEqual(@as(?[]const u8, null), r.string());
    try std.testing.expectEqual(@as(?Event, null), p[1].next());
}

test "a file descriptor travels beside its request" {
    var p = try pairForTest();
    defer p[0].close();
    defer p[1].close();
    const rc = linux.memfd_create("wire-test", linux.MFD.CLOEXEC);
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    try p[0].request(4, 0, &.{ .{ .new_id = 9 }, .{ .fd = fd }, .{ .int = 4096 } });
    try p[0].flush();
    _ = try p[1].read(true);
    const ev = p[1].next().?;
    var r = ev.reader();
    try std.testing.expectEqual(@as(u32, 9), r.uint());
    try std.testing.expectEqual(@as(i32, 4096), r.int());
    const got = p[1].takeFd() orelse return error.TestExpectedEqual;
    _ = linux.close(got);
}

test "a file descriptor closed before the flush still travels" {
    var p = try pairForTest();
    defer p[0].close();
    defer p[1].close();
    const fd: i32 = @intCast(linux.memfd_create("wire-test", linux.MFD.CLOEXEC));
    try p[0].request(4, 0, &.{ .{ .new_id = 9 }, .{ .fd = fd }, .{ .int = 4096 } });
    _ = linux.close(fd);
    try p[0].flush();
    _ = try p[1].read(true);
    _ = p[1].next().?;
    const got = p[1].takeFd() orelse return error.TestExpectedEqual;
    _ = linux.close(got);
}

test "an id the compositor deletes is given out again" {
    var c: Conn = .{ .fd = -1 };
    const a = try c.newId();
    _ = try c.newId();
    c.freeId(a);
    try std.testing.expectEqual(a, try c.newId());
}
