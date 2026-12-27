//! The connection to the compositor and what it offers: the globals bound
//! once, the seat (pointer, keyboard, clipboard), and the routing of each
//! event to the object it is for. One per app, on the main thread.
//!
//! Every protocol beyond the core and xdg-shell is optional: a compositor
//! without fractional scaling gets whole scales, one without cursor-shape
//! keeps its own cursor, one without xdg-decoration (GNOME) gets the
//! window's own title bar.
const std = @import("std");
const linux = std.os.linux;
const gtk_shell = @import("gnome").gtk_shell;
const wire = @import("wire.zig");
const loop = @import("loop.zig");
const drops = @import("drops.zig");
const scroll = @import("scroll.zig");
const types = @import("../ui/types.zig");
const xkb = @import("xkb.zig");

pub const Handler = struct {
    ctx: *anyopaque,
    event: *const fn (ctx: *anyopaque, d: *Display, e: wire.Event) void,
};

/// What the window side is told by the seat.
pub const Seat = struct {
    ctx: *anyopaque,
    /// The surface the pointer or keyboard is on; null when it left.
    pointer_focus: *const fn (ctx: *anyopaque, surface: ?u32, serial: u32, x: f64, y: f64) void,
    pointer_motion: *const fn (ctx: *anyopaque, x: f64, y: f64) void,
    pointer_button: *const fn (ctx: *anyopaque, button: u32, pressed: bool, serial: u32) void,
    pointer_scroll: *const fn (ctx: *anyopaque, s: scroll.Scroll) void,
    keyboard_focus: *const fn (ctx: *anyopaque, surface: ?u32) void,
    key: *const fn (ctx: *anyopaque, p: xkb.Press, mods: xkb.Mods, repeat: bool) void,
    /// An input method's answer (text-input-v3 `done`): text to insert, and
    /// the composition now shown (null: none), with its cursor in bytes.
    composed: *const fn (ctx: *anyopaque, commit: ?[]const u8, preedit: ?[]const u8, begin: i32, end: i32) void,
    /// Files dragged from another app are at `at` over the surface, or gone;
    /// whether they can be dropped there.
    drag: *const fn (ctx: *anyopaque, surface: u32, at: ?types.Point) bool,
    /// Links to what was dropped, for as long as the call takes.
    drop: *const fn (ctx: *anyopaque, surface: u32, at: types.Point, urls: []const []const u8) void,
};

pub const Display = struct {
    gpa: std.mem.Allocator,
    conn: wire.Conn,
    registry: u32 = 0,
    handlers: std.AutoHashMapUnmanaged(u32, Handler) = .empty,
    source: loop.Source,

    compositor: u32 = 0,
    compositor_version: u32 = 0,
    shm: u32 = 0,
    wm_base: u32 = 0,
    seat: u32 = 0,
    seat_version: u32 = 0,
    decorations: u32 = 0,
    fractional: u32 = 0,
    viewporter: u32 = 0,
    subcompositor: u32 = 0,
    /// Mutter's, where it takes clicks on a title bar (`gnome.gtk_shell`).
    gtk_shell: u32 = 0,
    cursor_shapes: u32 = 0,
    data_devices: u32 = 0,
    data_devices_version: u32 = 0,
    text_inputs: u32 = 0,

    pointer: u32 = 0,
    keyboard: u32 = 0,
    cursor_device: u32 = 0,
    data_device: u32 = 0,
    /// text-input-v3: the seat's, whether it is on, and the surface the
    /// compositor says it is for.
    text_input: u32 = 0,
    text_input_on: bool = false,
    text_input_surface: u32 = 0,
    ime: Ime = .{},

    seat_cb: ?Seat = null,
    /// The serial of the last press or key, as a clipboard write needs.
    input_serial: u32 = 0,
    pointer_serial: u32 = 0,
    scrolling: scroll.Gatherer = .{},

    keys: ?xkb.Keyboard = null,
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,
    repeat_key: u32 = 0,
    repeat_token: u32 = 0,

    clipboard: Clipboard = .{},
    drops: drops.Drops = .{},

    pub fn connect(gpa: std.mem.Allocator, env: anytype) !*Display {
        const d = try gpa.create(Display);
        errdefer gpa.destroy(d);
        d.* = .{ .gpa = gpa, .conn = try wire.Conn.connect(env), .source = .{ .fd = -1, .fire = fire } };
        errdefer d.conn.close();
        d.source.fd = d.conn.fd;
        d.registry = try d.conn.newId();
        try d.conn.request(wire.display_id, 1, &.{.{ .new_id = d.registry }});
        try d.roundtrip();
        if (d.compositor == 0 or d.shm == 0 or d.wm_base == 0) return error.CompositorLacksBasics;
        // The seat's devices come with its capabilities, a round trip later.
        try d.roundtrip();
        return d;
    }

    pub fn deinit(d: *Display) void {
        if (d.keys) |*k| k.deinit();
        d.ime.commit.deinit(d.gpa);
        d.ime.preedit.deinit(d.gpa);
        d.clipboard.deinit(d.gpa);
        d.drops.deinit();
        d.handlers.deinit(d.gpa);
        d.conn.close();
        d.gpa.destroy(d);
    }

    pub fn on(d: *Display, id: u32, h: Handler) void {
        d.handlers.put(d.gpa, id, h) catch {};
    }

    /// A new object, routed to `h`.
    pub fn make(d: *Display, h: ?Handler) !u32 {
        const id = try d.conn.newId();
        if (h) |handler| d.on(id, handler);
        return id;
    }

    pub fn request(d: *Display, object: u32, opcode: u16, args: []const wire.Arg) void {
        d.conn.request(object, opcode, args) catch |e| fail(e);
    }

    pub fn flush(d: *Display) void {
        d.conn.flush() catch |e| d.lost(e);
    }

    /// The compositor closed the connection: first the error it sent
    /// before closing, if any, which names the request it refused.
    fn lost(d: *Display, e: anyerror) noreturn {
        _ = d.conn.read(false) catch {};
        d.dispatch();
        fail(e);
    }

    /// Sends what is queued and waits until the compositor has answered all of it.
    pub fn roundtrip(d: *Display) !void {
        const cb = try d.conn.newId();
        var done = false;
        const Done = struct {
            fn event(ctx: *anyopaque, _: *Display, _: wire.Event) void {
                const flag: *bool = @ptrCast(ctx);
                flag.* = true;
            }
        };
        d.on(cb, .{ .ctx = &done, .event = Done.event });
        try d.conn.request(wire.display_id, 0, &.{.{ .new_id = cb }});
        try d.conn.flush();
        while (!done) {
            _ = try d.conn.read(true);
            d.dispatch();
        }
    }

    fn fire(s: *loop.Source, _: i16) void {
        const d: *Display = @fieldParentPtr("source", s);
        const got = d.conn.read(false);
        d.dispatch();
        _ = got catch |e| d.lost(e);
        d.flush();
    }

    /// Routes every whole event read so far.
    pub fn dispatch(d: *Display) void {
        while (d.conn.next()) |e| {
            if (e.object == wire.display_id) {
                d.displayEvent(e);
            } else if (e.object == d.registry) {
                d.global(e);
            } else if (d.handlers.get(e.object)) |h| {
                h.event(h.ctx, d, e);
            } else if (e.object == d.wm_base and e.opcode == 0) {
                var r = e.reader();
                d.request(d.wm_base, 3, &.{.{ .uint = r.uint() }}); // pong
            } else d.seatEvent(e);
        }
    }

    fn displayEvent(d: *Display, e: wire.Event) void {
        var r = e.reader();
        switch (e.opcode) {
            0 => {
                const object = r.uint();
                const code = r.uint();
                std.log.err("wayland: protocol error on object {d}, code {d}: {s}", .{ object, code, r.string() orelse "" });
                fail(error.ProtocolError);
            },
            1 => {
                const id = r.uint();
                _ = d.handlers.remove(id);
                d.conn.freeId(id);
            },
            else => {},
        }
    }

    fn bind(d: *Display, name: u32, iface: []const u8, version: u32) u32 {
        const id = d.conn.newId() catch return 0;
        d.request(d.registry, 0, &.{ .{ .uint = name }, .{ .string = iface }, .{ .uint = version }, .{ .new_id = id } });
        return id;
    }

    fn global(d: *Display, e: wire.Event) void {
        if (e.opcode != 0) return;
        var r = e.reader();
        const name = r.uint();
        const iface = r.string() orelse return;
        const version = r.uint();
        const eql = std.mem.eql;
        if (eql(u8, iface, "wl_compositor")) {
            d.compositor_version = @min(version, 6);
            d.compositor = d.bind(name, iface, d.compositor_version);
        } else if (eql(u8, iface, "wl_shm")) {
            d.shm = d.bind(name, iface, 1);
        } else if (eql(u8, iface, "xdg_wm_base")) {
            d.wm_base = d.bind(name, iface, @min(version, 7));
        } else if (eql(u8, iface, "wl_seat") and d.seat == 0) {
            d.seat_version = @min(version, 9);
            d.seat = d.bind(name, iface, d.seat_version);
        } else if (eql(u8, iface, "zxdg_decoration_manager_v1")) {
            d.decorations = d.bind(name, iface, 1);
        } else if (eql(u8, iface, "wp_fractional_scale_manager_v1")) {
            d.fractional = d.bind(name, iface, 1);
        } else if (eql(u8, iface, "wl_subcompositor")) {
            d.subcompositor = d.bind(name, iface, 1);
        } else if (eql(u8, iface, gtk_shell.interface) and version >= gtk_shell.titlebar_gesture_since) {
            d.gtk_shell = d.bind(name, iface, gtk_shell.titlebar_gesture_since);
        } else if (eql(u8, iface, "wp_viewporter")) {
            d.viewporter = d.bind(name, iface, 1);
        } else if (eql(u8, iface, "wp_cursor_shape_manager_v1")) {
            d.cursor_shapes = d.bind(name, iface, 1);
        } else if (eql(u8, iface, "wl_data_device_manager")) {
            d.data_devices_version = @min(version, 3);
            d.data_devices = d.bind(name, iface, d.data_devices_version);
        } else if (eql(u8, iface, "zwp_text_input_manager_v3")) {
            d.text_inputs = d.bind(name, iface, 1);
        }
    }

    // --- the seat -------------------------------------------------------

    fn seatEvent(d: *Display, e: wire.Event) void {
        if (e.object == d.seat and d.seat != 0) return d.seatCaps(e);
        if (e.object == d.pointer and d.pointer != 0) return d.pointerEvent(e);
        if (e.object == d.keyboard and d.keyboard != 0) return d.keyboardEvent(e);
        if (e.object == d.data_device and d.data_device != 0) {
            d.clipboard.deviceEvent(d, e);
            return d.drops.event(d, e);
        }
        if (e.object == d.text_input and d.text_input != 0) return d.textInputEvent(e);
    }

    fn seatCaps(d: *Display, e: wire.Event) void {
        if (e.opcode != 0) return;
        var r = e.reader();
        const caps = r.uint();
        // The last mouse or keyboard was unplugged: what stood for it hears
        // nothing more, and one plugged in later is asked for anew.
        if (caps & 1 == 0 and d.pointer != 0) {
            if (d.seat_cb) |cb| cb.pointer_focus(cb.ctx, null, 0, 0, 0);
            if (d.cursor_device != 0) d.request(d.cursor_device, 0, &.{});
            if (d.seat_version >= 3) d.request(d.pointer, 1, &.{});
            d.cursor_device = 0;
            d.pointer = 0;
        }
        if (caps & 2 == 0 and d.keyboard != 0) {
            d.repeat_key = 0;
            if (d.seat_cb) |cb| cb.keyboard_focus(cb.ctx, null);
            if (d.seat_version >= 3) d.request(d.keyboard, 0, &.{});
            d.keyboard = 0;
        }
        if (caps & 1 != 0 and d.pointer == 0) {
            d.pointer = d.conn.newId() catch 0;
            d.request(d.seat, 0, &.{.{ .new_id = d.pointer }});
            if (d.cursor_shapes != 0) {
                d.cursor_device = d.conn.newId() catch 0;
                d.request(d.cursor_shapes, 1, &.{ .{ .new_id = d.cursor_device }, .{ .object = d.pointer } });
            }
        }
        if (caps & 2 != 0 and d.keyboard == 0) {
            d.keyboard = d.conn.newId() catch 0;
            d.request(d.seat, 1, &.{.{ .new_id = d.keyboard }});
        }
        if (d.text_inputs != 0 and d.text_input == 0) {
            d.text_input = d.conn.newId() catch 0;
            d.request(d.text_inputs, 1, &.{ .{ .new_id = d.text_input }, .{ .object = d.seat } });
        }
        if (d.data_devices != 0 and d.data_device == 0) {
            d.data_device = d.conn.newId() catch 0;
            d.request(d.data_devices, 1, &.{ .{ .new_id = d.data_device }, .{ .object = d.seat } });
        }
    }

    fn pointerEvent(d: *Display, e: wire.Event) void {
        const cb = d.seat_cb orelse return;
        // Before the pointer has left: it is for where the pointer was.
        if (d.scrolling.event(e, d.seat_version)) |s| cb.pointer_scroll(cb.ctx, s);
        var r = e.reader();
        switch (e.opcode) {
            0 => { // enter
                const serial = r.uint();
                const surface = r.uint();
                const x = r.fixed();
                const y = r.fixed();
                d.pointer_serial = serial;
                cb.pointer_focus(cb.ctx, surface, serial, x, y);
            },
            1 => cb.pointer_focus(cb.ctx, null, r.uint(), 0, 0), // leave
            2 => { // motion
                _ = r.uint();
                const x = r.fixed();
                cb.pointer_motion(cb.ctx, x, r.fixed());
            },
            3 => { // button
                const serial = r.uint();
                _ = r.uint();
                const button = r.uint();
                d.input_serial = serial;
                cb.pointer_button(cb.ctx, button, r.uint() == 1, serial);
            },
            else => {},
        }
    }

    /// The part of `surface` that is opaque (request 4) or takes the pointer
    /// (5): `rects`, each x, y, width and height; null for its default.
    pub fn setRegion(d: *Display, surface: u32, request_code: u16, rects: ?[]const [4]i32) void {
        const all = rects orelse return d.request(surface, request_code, &.{.{ .object = 0 }});
        const region = d.make(null) catch return;
        d.request(d.compositor, 1, &.{.{ .new_id = region }});
        for (all) |r| d.request(region, 1, &.{ .{ .int = r[0] }, .{ .int = r[1] }, .{ .int = r[2] }, .{ .int = r[3] } });
        d.request(surface, request_code, &.{.{ .object = region }});
        d.request(region, 0, &.{});
    }

    /// Sets the pointer's cursor by name (cursor-shape-v1), where it can.
    pub fn setCursor(d: *Display, shape: u32) void {
        if (d.cursor_device == 0) return;
        d.request(d.cursor_device, 1, &.{ .{ .uint = d.pointer_serial }, .{ .uint = shape } });
    }

    fn keyboardEvent(d: *Display, e: wire.Event) void {
        var r = e.reader();
        switch (e.opcode) {
            0 => { // keymap
                const format = r.uint();
                const size = r.uint();
                const fd = d.conn.takeFd() orelse return;
                defer _ = linux.close(fd);
                if (format != 1 or size == 0) return;
                const map = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
                if (linux.errno(map) != .SUCCESS) return;
                defer _ = linux.munmap(@ptrFromInt(map), size);
                const bytes: [*]const u8 = @ptrFromInt(map);
                const text = d.gpa.dupeSentinel(u8, std.mem.sliceTo(bytes[0..size], 0), 0) catch return;
                defer d.gpa.free(text);
                if (d.keys == null) d.keys = xkb.Keyboard.init();
                if (d.keys) |*k| _ = k.setKeymap(text, locale());
            },
            1 => { // enter
                d.input_serial = r.uint();
                const surface = r.uint();
                if (d.seat_cb) |cb| cb.keyboard_focus(cb.ctx, surface);
            },
            2 => { // leave
                d.repeat_key = 0;
                if (d.seat_cb) |cb| cb.keyboard_focus(cb.ctx, null);
            },
            3 => { // key
                const serial = r.uint();
                _ = r.uint();
                const key = r.uint();
                const pressed = r.uint() == 1;
                d.input_serial = serial;
                if (!pressed) {
                    if (key == d.repeat_key) d.repeat_key = 0;
                    return;
                }
                d.keyDown(key, false);
            },
            4 => { // modifiers
                _ = r.uint();
                const depressed = r.uint();
                const latched = r.uint();
                const locked = r.uint();
                if (d.keys) |*k| k.setModifiers(depressed, latched, locked, r.uint());
            },
            5 => { // repeat_info
                d.repeat_rate = r.int();
                d.repeat_delay = r.int();
            },
            else => {},
        }
    }

    fn textInputEvent(d: *Display, e: wire.Event) void {
        var r = e.reader();
        switch (e.opcode) {
            0 => d.text_input_surface = r.uint(), // enter
            1 => { // leave
                d.text_input_surface = 0;
                d.text_input_on = false;
            },
            2 => { // preedit_string
                d.ime.preedit.clearRetainingCapacity();
                if (r.string()) |t| d.ime.preedit.appendSlice(d.gpa, t) catch {};
                d.ime.has_preedit = true;
                d.ime.begin = r.int();
                d.ime.end = r.int();
            },
            3 => { // commit_string
                if (r.string()) |t| d.ime.commit.appendSlice(d.gpa, t) catch {};
                d.ime.has_commit = true;
            },
            5 => { // done: apply what came, as one change
                const cb = d.seat_cb orelse return;
                const commit: ?[]const u8 = if (d.ime.has_commit) d.ime.commit.items else null;
                const preedit: ?[]const u8 = if (d.ime.preedit.items.len > 0) d.ime.preedit.items else null;
                cb.composed(cb.ctx, commit, preedit, d.ime.begin, d.ime.end);
                d.ime.commit.clearRetainingCapacity();
                d.ime.preedit.clearRetainingCapacity();
                d.ime.has_commit = false;
                d.ime.has_preedit = false;
            },
            else => {},
        }
    }

    /// Keeps the input method in step with the focused field: on while a
    /// field has the keys (with its caret's place, for the candidate window),
    /// off when none does.
    pub fn textInputFor(d: *Display, surface: u32, field: ?[4]i32) void {
        if (d.text_input == 0 or d.text_input_surface != surface) return;
        if (field) |rect| {
            if (!d.text_input_on) {
                d.request(d.text_input, 1, &.{}); // enable
                d.request(d.text_input, 5, &.{ .{ .uint = 0 }, .{ .uint = 0 } }); // content type: normal
                d.text_input_on = true;
            }
            d.request(d.text_input, 6, &.{ .{ .int = rect[0] }, .{ .int = rect[1] }, .{ .int = @max(1, rect[2]) }, .{ .int = @max(1, rect[3]) } });
            d.request(d.text_input, 7, &.{}); // commit
        } else if (d.text_input_on) {
            d.request(d.text_input, 2, &.{}); // disable
            d.request(d.text_input, 7, &.{});
            d.text_input_on = false;
        }
    }

    fn keyDown(d: *Display, key: u32, repeat: bool) void {
        const k = if (d.keys) |*kk| kk else return;
        const p = k.press(key) orelse return;
        if (d.seat_cb) |cb| cb.key(cb.ctx, p, k.mods(), repeat);
        if (!repeat and p.repeats and d.repeat_rate > 0) {
            d.repeat_key = key;
            d.repeat_token +%= 1;
            d.armRepeat(@intCast(@max(1, d.repeat_delay)));
        }
    }

    fn armRepeat(d: *Display, ms: u64) void {
        const Tick = struct {
            d: *Display,
            token: u32,
            key: u32,
            fn fire(ctx: ?*anyopaque) callconv(.c) void {
                const t: *@This() = @ptrCast(@alignCast(ctx));
                defer std.heap.c_allocator.destroy(t);
                const disp = t.d;
                if (disp.repeat_key != t.key or disp.repeat_token != t.token) return;
                disp.keyDown(t.key, true);
                disp.flush();
                disp.armRepeat(@intCast(@max(1, @divFloor(1000, disp.repeat_rate))));
            }
        };
        const t = std.heap.c_allocator.create(Tick) catch return;
        t.* = .{ .d = d, .token = d.repeat_token, .key = d.repeat_key };
        if (!loop.later(ms, t, Tick.fire)) std.heap.c_allocator.destroy(t);
    }
};

/// What an input method sent since its last `done`.
const Ime = struct {
    commit: std.ArrayList(u8) = .empty,
    preedit: std.ArrayList(u8) = .empty,
    has_commit: bool = false,
    has_preedit: bool = false,
    begin: i32 = 0,
    end: i32 = 0,
};

/// The locale whose compose sequences xkbcommon uses.
fn locale() [:0]const u8 {
    for ([_][*:0]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        if (std.c.getenv(name)) |v| {
            const s = std.mem.span(v);
            if (s.len > 0) return s;
        }
    }
    return "C";
}

/// The CLIPBOARD selection: what this app offers (its text, sent to whoever
/// asks), and what another app offers (read through a pipe when pasting).
pub const Clipboard = struct {
    source: u32 = 0,
    text: []u8 = &.{},
    /// The offer the compositor last announced, and whether it has text.
    offer: u32 = 0,
    offer_text: ?[]const u8 = null,
    pending_offer: u32 = 0,
    pending_text: ?[]const u8 = null,
    pending_files: bool = false,

    const mimes = [_][]const u8{ "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "TEXT", "STRING" };

    fn deinit(c: *Clipboard, gpa: std.mem.Allocator) void {
        gpa.free(c.text);
    }

    /// Offers `text` as the selection.
    pub fn write(c: *Clipboard, d: *Display, text: []const u8) void {
        if (d.data_devices == 0 or d.data_device == 0) return;
        const owned = d.gpa.dupe(u8, text) catch return;
        d.gpa.free(c.text);
        c.text = owned;
        if (c.source != 0) d.request(c.source, 1, &.{}); // destroy the old source
        c.source = d.make(.{ .ctx = d, .event = sourceEvent }) catch return;
        d.request(d.data_devices, 0, &.{.{ .new_id = c.source }});
        for (mimes) |m| d.request(c.source, 0, &.{.{ .string = m }});
        d.request(d.data_device, 1, &.{ .{ .object = c.source }, .{ .uint = d.input_serial } });
        d.flush();
    }

    fn sourceEvent(ctx: *anyopaque, d: *Display, e: wire.Event) void {
        _ = ctx;
        const c = &d.clipboard;
        switch (e.opcode) {
            1 => { // send(mime, fd)
                const fd = d.conn.takeFd() orelse return;
                defer _ = linux.close(fd);
                var off: usize = 0;
                while (off < c.text.len) {
                    const rc = linux.write(fd, c.text[off..].ptr, c.text.len - off);
                    if (linux.errno(rc) != .SUCCESS) break;
                    off += rc;
                }
            },
            2 => { // cancelled: another app took the selection
                if (e.object == c.source) c.source = 0;
                d.request(e.object, 1, &.{});
            },
            else => {},
        }
    }

    fn deviceEvent(c: *Clipboard, d: *Display, e: wire.Event) void {
        var r = e.reader();
        switch (e.opcode) {
            0 => { // data_offer(new_id): its mime types follow
                c.pending_offer = r.uint();
                c.pending_text = null;
                c.pending_files = false;
                d.on(c.pending_offer, .{ .ctx = d, .event = offerEvent });
            },
            5 => { // selection(offer or null)
                const id = r.uint();
                if (c.offer != 0 and c.offer != id) d.request(c.offer, 2, &.{});
                c.offer = id;
                c.offer_text = if (id == c.pending_offer) c.pending_text else null;
            },
            else => {},
        }
    }

    fn offerEvent(ctx: *anyopaque, d: *Display, e: wire.Event) void {
        _ = ctx;
        const c = &d.clipboard;
        if (e.opcode != 0 or e.object != c.pending_offer) return;
        var r = e.reader();
        const mime = r.string() orelse return;
        if (std.mem.eql(u8, mime, drops.mime)) c.pending_files = true;
        for (mimes) |m| if (std.mem.eql(u8, mime, m)) {
            if (c.pending_text == null) c.pending_text = m;
        };
    }

    /// The selection's text, read now (null when it has none). Text this
    /// app offers is returned without the round trip through a pipe.
    pub fn read(c: *Clipboard, d: *Display, gpa: std.mem.Allocator) ?[]u8 {
        if (c.source != 0) return gpa.dupe(u8, c.text) catch null;
        const mime = c.offer_text orelse return null;
        if (c.offer == 0) return null;
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return null;
        d.request(c.offer, 1, &.{ .{ .string = mime }, .{ .fd = fds[1] } });
        d.flush();
        _ = linux.close(fds[1]);
        defer _ = linux.close(fds[0]);
        var out: std.ArrayList(u8) = .empty;
        var buf: [4096]u8 = undefined;
        // The other app writes and closes; a second at most.
        var waited: usize = 0;
        while (waited < 100) {
            var p = [_]linux.pollfd{.{ .fd = fds[0], .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&p, 1, 10) == 0) {
                waited += 1;
                continue;
            }
            const rc = linux.read(fds[0], &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            out.appendSlice(gpa, buf[0..rc]) catch break;
            if (out.items.len > 16 << 20) break;
        }
        return out.toOwnedSlice(gpa) catch null;
    }
};

fn fail(e: anyerror) noreturn {
    std.log.err("wayland: the connection to the compositor failed: {s}", .{@errorName(e)});
    std.process.exit(1);
}
