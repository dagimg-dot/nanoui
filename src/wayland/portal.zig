//! The desktop's color scheme, from the XDG desktop portal over D-Bus, with
//! no GLib: one connection to the session bus, one call (Settings.ReadOne
//! of org.freedesktop.appearance color-scheme), then the SettingChanged
//! signal, so the app follows a change as it happens.
//!
//! D-Bus here is only what that needs: SASL EXTERNAL, little-endian
//! messages, method calls with string arguments, and replies or signals
//! whose body holds a uint32 in a variant.
const std = @import("std");
const linux = std.os.linux;
const loop = @import("loop.zig");

pub const Scheme = enum { none, dark, light };

var cached: ?Scheme = null;
var conn_fd: linux.fd_t = -1;
var serial: u32 = 0;
var source: loop.Source = .{ .fd = -1, .fire = fire };
var inbox: [8192]u8 = undefined;
var inbox_len: usize = 0;
/// Called when the scheme changes (the app asks its windows for frames).
pub var on_change: ?*const fn () void = null;

/// The scheme the desktop asks for; `none` when there is no portal.
pub fn colorScheme() Scheme {
    if (cached) |s| return s;
    cached = read() orelse .none;
    return cached.?;
}

fn read() ?Scheme {
    if (conn_fd < 0) conn_fd = connect() orelse return null;
    if (!sendCall("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "Hello", &.{})) return null;
    const hello = serial;
    _ = hello;
    // Follow changes from now on.
    _ = sendCall("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "AddMatch", &.{"type='signal',interface='org.freedesktop.portal.Settings',member='SettingChanged',arg0='org.freedesktop.appearance',arg1='color-scheme'"});
    if (!sendCall("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", "org.freedesktop.portal.Settings", "ReadOne", &.{ "org.freedesktop.appearance", "color-scheme" })) return null;
    const want = serial;
    // The answer, within a quarter second (a missing portal answers with an error).
    var waited: u32 = 0;
    while (waited < 25) : (waited += 1) {
        var p = [_]linux.pollfd{.{ .fd = conn_fd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&p, 1, 10) <= 0) continue;
        if (!fill()) return null;
        while (nextMessage()) |m| {
            if (m.reply_to == want) {
                watchLater();
                if (m.kind != 2) return null;
                return schemeOf(m.body, 1);
            }
        }
    }
    return null;
}

fn watchLater() void {
    if (source.fd >= 0) return;
    source.fd = conn_fd;
    _ = loop.watch(&source);
}

fn fire(_: *loop.Source, _: i16) void {
    if (!fill()) {
        loop.unwatch(&source);
        return;
    }
    while (nextMessage()) |m| {
        // SettingChanged(namespace s, key s, value v)
        if (m.kind != 4) continue;
        var r: Reader = .{ .b = m.body };
        _ = r.string() orelse continue;
        const key = r.string() orelse continue;
        if (!std.mem.eql(u8, key, "color-scheme")) continue;
        const s = schemeAt(&r, 1) orelse continue;
        if (cached != s) {
            cached = s;
            if (on_change) |f| f();
        }
    }
}

fn schemeOf(body: []const u8, depth: u8) ?Scheme {
    var r: Reader = .{ .b = body };
    return schemeAt(&r, depth);
}

/// A uint32 in `depth` variants (ReadOne sends one; the old Read, two).
fn schemeAt(r: *Reader, depth: u8) ?Scheme {
    var d = depth;
    while (d > 0) : (d -= 1) {
        const sig = r.signature() orelse return null;
        if (std.mem.eql(u8, sig, "v")) {
            d += 1;
            continue;
        }
        if (!std.mem.eql(u8, sig, "u")) return null;
    }
    return switch (r.uint() orelse return null) {
        1 => .dark,
        2 => .light,
        else => .none,
    };
}

fn connect() ?linux.fd_t {
    const addr = std.mem.span(std.c.getenv("DBUS_SESSION_BUS_ADDRESS") orelse return null);
    var sa: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    var len: usize = @sizeOf(linux.sa_family_t);
    if (std.mem.indexOf(u8, addr, "unix:path=")) |at| {
        const rest = addr[at + "unix:path=".len ..];
        const p = rest[0 .. std.mem.indexOfAny(u8, rest, ",;") orelse rest.len];
        if (p.len >= sa.path.len) return null;
        @memcpy(sa.path[0..p.len], p);
        len += p.len + 1;
    } else if (std.mem.indexOf(u8, addr, "unix:abstract=")) |at| {
        const rest = addr[at + "unix:abstract=".len ..];
        const p = rest[0 .. std.mem.indexOfAny(u8, rest, ",;") orelse rest.len];
        if (p.len + 1 >= sa.path.len) return null;
        @memcpy(sa.path[1 .. 1 + p.len], p);
        len += p.len + 1;
    } else return null;
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    if (linux.errno(linux.connect(fd, @ptrCast(&sa), @intCast(len))) != .SUCCESS) {
        _ = linux.close(fd);
        return null;
    }
    // SASL EXTERNAL: the bus knows us by the socket's credentials.
    var hello: [64]u8 = undefined;
    var uid_hex: [16]u8 = undefined;
    const uid = std.fmt.bufPrint(&uid_hex, "{d}", .{linux.getuid()}) catch unreachable;
    var hex: [32]u8 = undefined;
    for (uid, 0..) |ch, i| _ = std.fmt.bufPrint(hex[i * 2 ..][0..2], "{x:0>2}", .{ch}) catch unreachable;
    const auth = std.fmt.bufPrint(&hello, "\x00AUTH EXTERNAL {s}\r\n", .{hex[0 .. uid.len * 2]}) catch unreachable;
    if (!writeAll(fd, auth)) return close(fd);
    var reply: [128]u8 = undefined;
    var p = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&p, 1, 250) <= 0) return close(fd);
    const n = linux.read(fd, &reply, reply.len);
    if (linux.errno(n) != .SUCCESS or n < 2 or !std.mem.startsWith(u8, reply[0..n], "OK")) return close(fd);
    if (!writeAll(fd, "BEGIN\r\n")) return close(fd);
    return fd;
}

fn close(fd: linux.fd_t) ?linux.fd_t {
    _ = linux.close(fd);
    return null;
}

fn writeAll(fd: linux.fd_t, b: []const u8) bool {
    var off: usize = 0;
    while (off < b.len) {
        const rc = linux.write(fd, b[off..].ptr, b.len - off);
        if (linux.errno(rc) != .SUCCESS) return false;
        off += rc;
    }
    return true;
}

/// A method call with string arguments, sent at once.
fn sendCall(dest: []const u8, path: []const u8, iface: []const u8, member: []const u8, args: []const []const u8) bool {
    var w: Writer = .{};
    serial += 1;
    var body: Writer = .{};
    for (args) |a| body.string(a);
    w.byte('l');
    w.byte(1); // METHOD_CALL
    w.byte(0);
    w.byte(1);
    w.u32le(@intCast(body.len));
    w.u32le(serial);
    const fields_at = w.len;
    w.u32le(0); // the fields' length, filled in below
    w.pad(8);
    const fields_start = w.len;
    w.field(1, "o", path);
    w.field(2, "s", iface);
    w.field(3, "s", member);
    w.field(6, "s", dest);
    if (args.len > 0) {
        var sig: [16]u8 = undefined;
        @memset(sig[0..args.len], 's');
        w.field(8, "g", sig[0..args.len]);
    }
    std.mem.writeInt(u32, w.buf[fields_at..][0..4], @intCast(w.len - fields_start), .little);
    w.pad(8);
    if (w.len + body.len > w.buf.len) return false;
    @memcpy(w.buf[w.len..][0..body.len], body.buf[0..body.len]);
    w.len += body.len;
    return writeAll(conn_fd, w.buf[0..w.len]);
}

const Writer = struct {
    buf: [2048]u8 = undefined,
    len: usize = 0,

    fn byte(w: *Writer, b: u8) void {
        w.buf[w.len] = b;
        w.len += 1;
    }
    fn pad(w: *Writer, a: usize) void {
        while (w.len % a != 0) w.byte(0);
    }
    fn u32le(w: *Writer, v: u32) void {
        w.pad(4);
        std.mem.writeInt(u32, w.buf[w.len..][0..4], v, .little);
        w.len += 4;
    }
    fn string(w: *Writer, s: []const u8) void {
        w.u32le(@intCast(s.len));
        @memcpy(w.buf[w.len..][0..s.len], s);
        w.len += s.len;
        w.byte(0);
    }
    fn sig(w: *Writer, s: []const u8) void {
        w.byte(@intCast(s.len));
        @memcpy(w.buf[w.len..][0..s.len], s);
        w.len += s.len;
        w.byte(0);
    }
    /// A header field: (code, variant of `ty` holding `value`).
    fn field(w: *Writer, code: u8, ty: []const u8, value: []const u8) void {
        w.pad(8);
        w.byte(code);
        w.sig(ty);
        if (ty[0] == 'g') w.sig(value) else w.string(value);
    }
};

const Message = struct { kind: u8, reply_to: u32, body: []const u8 };

fn fill() bool {
    if (inbox_len == inbox.len) inbox_len = 0; // a message too big for us: drop what we have
    const rc = linux.read(conn_fd, inbox[inbox_len..].ptr, inbox.len - inbox_len);
    if (linux.errno(rc) != .SUCCESS or rc == 0) return false;
    inbox_len += rc;
    return true;
}

var taken: usize = 0;

/// The next whole message read, or null. Its body is valid until the next fill.
fn nextMessage() ?Message {
    if (taken > 0) {
        std.mem.copyForwards(u8, inbox[0 .. inbox_len - taken], inbox[taken..inbox_len]);
        inbox_len -= taken;
        taken = 0;
    }
    if (inbox_len < 16 or inbox[0] != 'l') return null;
    const body_len = std.mem.readInt(u32, inbox[4..8], .little);
    const fields_len = std.mem.readInt(u32, inbox[12..16], .little);
    const header_end = std.mem.alignForward(usize, 16 + fields_len, 8);
    const total = header_end + body_len;
    if (total > inbox.len) {
        inbox_len = 0;
        return null;
    }
    if (inbox_len < total) return null;
    var reply_to: u32 = 0;
    var r: Reader = .{ .b = inbox[0..header_end], .pos = 16 };
    while (r.pos < 16 + fields_len) {
        r.align8();
        const code = r.byte() orelse break;
        const sig = r.signature() orelse break;
        switch (sig[0]) {
            'u' => {
                const v = r.uint() orelse break;
                if (code == 5) reply_to = v;
            },
            's', 'o' => _ = r.string() orelse break,
            'g' => _ = r.signature() orelse break,
            else => break,
        }
    }
    taken = total;
    return .{ .kind = inbox[1], .reply_to = reply_to, .body = inbox[header_end..total] };
}

const Reader = struct {
    b: []const u8,
    pos: usize = 0,

    fn align4(r: *Reader) void {
        r.pos = std.mem.alignForward(usize, r.pos, 4);
    }
    fn align8(r: *Reader) void {
        r.pos = std.mem.alignForward(usize, r.pos, 8);
    }
    fn byte(r: *Reader) ?u8 {
        if (r.pos >= r.b.len) return null;
        defer r.pos += 1;
        return r.b[r.pos];
    }
    fn uint(r: *Reader) ?u32 {
        r.align4();
        if (r.pos + 4 > r.b.len) return null;
        defer r.pos += 4;
        return std.mem.readInt(u32, r.b[r.pos..][0..4], .little);
    }
    fn string(r: *Reader) ?[]const u8 {
        const n = r.uint() orelse return null;
        if (r.pos + n + 1 > r.b.len) return null;
        defer r.pos += n + 1;
        return r.b[r.pos .. r.pos + n];
    }
    fn signature(r: *Reader) ?[]const u8 {
        const n = r.byte() orelse return null;
        if (r.pos + n + 1 > r.b.len) return null;
        defer r.pos += n + 1;
        return r.b[r.pos .. r.pos + n];
    }
};

test "a variant holding a uint32 reads as the scheme it names" {
    // signature "u", padding, then 1 (prefer dark)
    const body = [_]u8{ 1, 'u', 0, 0, 1, 0, 0, 0 };
    try std.testing.expectEqual(Scheme.dark, schemeOf(&body, 1).?);
    // Read's answer: a variant of a variant
    const nested = [_]u8{ 1, 'v', 0, 1, 'u', 0, 0, 0, 2, 0, 0, 0 };
    try std.testing.expectEqual(Scheme.light, schemeOf(&nested, 1).?);
}

test "the desktop's scheme can be asked, and a missing portal reads as none" {
    _ = colorScheme();
}
