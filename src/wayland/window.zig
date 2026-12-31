//! A window on Wayland: an xdg toplevel showing a native view. Its size is
//! in points (the compositor's logical pixels); its buffer is that times the
//! preferred scale, fractional where the compositor says one
//! (fractional-scale-v1, shown through a viewport), else the output's whole
//! scale. Decorations are the compositor's where it draws them
//! (xdg-decoration).
//!
//! Buffers: one, drawn in place, while the compositor gives each back
//! before the next frame. When it still holds it, a second is made from a
//! copy of the first (so a frame still draws only what it changed), and is
//! dropped after two quiet seconds.
const std = @import("std");
const linux = std.os.linux;
const ui = @import("../ui/ui.zig");
const types = @import("../ui/types.zig");
const ctx_mod = @import("../ui/context.zig");
const clock = @import("../ui/clock.zig");
const window_types = @import("../window_types.zig");
const wire = @import("wire.zig");
const loop = @import("loop.zig");
const disp = @import("display.zig");
const Display = disp.Display;
const App = @import("app.zig").App;
const Surface = @import("surface.zig").Surface;
const gnome = @import("gnome");
const chrome = @import("chrome.zig");
const Shadow = @import("shadow.zig").Shadow;
const damage = @import("damage.zig");
const gpu_frames = @import("gpu_frames.zig");

pub const Asset = window_types.Asset;
pub const PageOptions = window_types.PageOptions;
pub const Content = window_types.Content;
pub const TitleBar = window_types.TitleBar;
pub const Callback = window_types.Callback(Window);
pub const ShouldClose = window_types.ShouldClose(Window);
pub const Options = window_types.Options(Window);
pub const NativeView = window_types.NativeView;
pub const Frame = struct { x: f64, y: f64, width: f64, height: f64 };

const Buffer = struct {
    id: u32 = 0,
    pool: u32 = 0,
    fd: linux.fd_t = -1,
    bytes: []u8 = &.{},
    width: usize = 0,
    height: usize = 0,
    /// XRGB: the compositor need not blend it with what's under the window.
    xrgb: bool = false,
    /// The compositor holds it (attached, not yet released).
    busy: bool = false,
    /// Its pixels hold no frame (new).
    fresh: bool = true,
    /// Where its frame differs from the newest shown, when it isn't that one.
    missing: damage.Rects = .{},
    last_used: f64 = 0,
};

pub const Window = struct {
    app: *App,
    surface: ?*Surface = null,
    view: ?ui.View = null,
    width: f64 = 0,
    height: f64 = 0,
    min_width: f64 = 0,
    min_height: f64 = 0,
    theme: ?ui.Theme = null,
    title_bar: TitleBar = .default,
    on_close: ?Callback = null,
    should_close: ?ShouldClose = null,
    on_resize: ?Callback = null,
    closed: bool = false,
    title: [256:0]u8 = @splat(0),

    wl_surface: u32 = 0,
    xdg_surface: u32 = 0,
    toplevel: u32 = 0,
    decoration: u32 = 0,
    fractional: u32 = 0,
    viewport: u32 = 0,
    /// A frame callback is out: the compositor will say when to draw next.
    callback: u32 = 0,
    configured: bool = false,
    pending_w: i32 = 0,
    pending_h: i32 = 0,
    pending_active: bool = false,
    active: bool = false,
    full_screen: bool = false,
    maximized: bool = false,
    /// Against an edge of the screen or another window.
    tiled: bool = false,
    /// The edges the compositor lets the person move (xdg_wm_base 7 says).
    edges: chrome.Edges = .all,
    /// What it can do with a window: it need not have either.
    can_minimize: bool = true,
    can_maximize: bool = true,
    gtk_surface: u32 = 0,
    /// Its size when it last floated, to go back to.
    free: ?struct { w: f64, h: f64 } = null,
    /// From fractional-scale (in 120ths) or wl_surface's preferred scale.
    scale120: u32 = 120,
    buffers: [2]Buffer = .{ .{}, .{} },
    /// The buffer last shown.
    front: ?usize = null,
    /// Frames that had to copy the last one into a second buffer.
    copies: u32 = 0,
    /// A timer will look whether the second buffer can go.
    spare_timer: bool = false,
    /// The view asked to close: the app closes it after the round of events.
    close_pending: bool = false,
    /// The window draws its own title bar (`chrome.zig`): the compositor
    /// has no xdg-decoration (GNOME) or asked the client to decorate.
    csd: bool = false,
    resizable: bool = true,
    shadow: Shadow = .{},
    /// The GPU draws it, not the CPU.
    frames: ?gpu_frames.Frames = null,
    /// What the compositor was last told of the window's shape.
    shape: ?Shape = null,

    pub const drawOnGpu = gpu_frames.drawOnGpu;

    const Shape = struct { w: i32, h: i32, round: bool, see_through: bool };

    pub fn create(app: *App, options: Options) !*Window {
        const self = try app.gpa.create(Window);
        errdefer app.gpa.destroy(self);
        self.* = .{
            .app = app,
            .width = options.width,
            .height = options.height,
            .min_width = options.min_width,
            .min_height = options.min_height,
            .theme = options.theme,
            .title_bar = options.title_bar,
            .on_close = options.on_close,
            .should_close = options.should_close,
            .on_resize = options.on_resize,
            .resizable = options.resizable,
        };
        switch (options.content) {
            .page => return error.PagesNeedGtk,
            .view => |v| self.view = v,
        }
        const n = @min(options.title.len, self.title.len);
        @memcpy(self.title[0..n], options.title[0..n]);
        if (app.headless) return self;
        const d = try app.display();
        self.surface = try Surface.create(self, self.view.?, options.theme);
        try self.open(d, options);
        return self;
    }

    fn handler(self: *Window, f: *const fn (*anyopaque, *Display, wire.Event) void) disp.Handler {
        return .{ .ctx = self, .event = f };
    }

    fn open(self: *Window, d: *Display, options: Options) !void {
        self.wl_surface = try d.make(self.handler(surfaceEvent));
        d.request(d.compositor, 0, &.{.{ .new_id = self.wl_surface }});
        if (d.fractional != 0 and d.viewporter != 0) {
            self.fractional = try d.make(self.handler(fractionalEvent));
            d.request(d.fractional, 1, &.{ .{ .new_id = self.fractional }, .{ .object = self.wl_surface } });
            self.viewport = try d.make(null);
            d.request(d.viewporter, 1, &.{ .{ .new_id = self.viewport }, .{ .object = self.wl_surface } });
        }
        self.xdg_surface = try d.make(self.handler(xdgSurfaceEvent));
        d.request(d.wm_base, 2, &.{ .{ .new_id = self.xdg_surface }, .{ .object = self.wl_surface } });
        self.toplevel = try d.make(self.handler(toplevelEvent));
        d.request(self.xdg_surface, 1, &.{.{ .new_id = self.toplevel }});
        d.request(self.toplevel, 2, &.{.{ .string = std.mem.sliceTo(&self.title, 0) }});
        d.request(self.toplevel, 3, &.{.{ .string = self.app.options.name }}); // app id: the .desktop file's name
        self.sendLimits();
        if (d.gtk_shell != 0) {
            self.gtk_surface = try d.make(null);
            d.request(d.gtk_shell, gnome.gtk_shell.get_gtk_surface, &.{ .{ .new_id = self.gtk_surface }, .{ .object = self.wl_surface } });
        }
        const forced = std.c.getenv("NANOUI_WAYLAND_CSD") != null;
        if (d.decorations != 0 and options.decorations and !forced) {
            self.decoration = try d.make(self.handler(decorationEvent));
            d.request(d.decorations, 1, &.{ .{ .new_id = self.decoration }, .{ .object = self.toplevel } });
            d.request(self.decoration, 1, &.{.{ .uint = 2 }}); // server side
        } else if (options.decorations) self.useChrome(true);
        // The first commit carries no buffer: the compositor answers with a size.
        d.request(self.wl_surface, 6, &.{});
        d.flush();
    }

    /// configure(mode): 1 is client side, 2 server side.
    fn decorationEvent(ctx: *anyopaque, _: *Display, e: wire.Event) void {
        const self = of(ctx);
        if (e.opcode != 0) return;
        var r = e.reader();
        self.useChrome(r.uint() == 1);
    }

    fn useChrome(self: *Window, on: bool) void {
        if (self.csd == on) return;
        self.csd = on;
        // The view gets the size it asked for, under the bar.
        if (!self.configured) self.height += if (on) chrome.height else -chrome.height;
        if (self.surface) |s| s.useChrome(on);
        self.sendLimits();
    }

    /// The window draws round corners and a shadow around itself.
    pub fn floating(self: *const Window) bool {
        return self.csd and self.frames == null and !self.maximized and !self.full_screen and !self.tiled and self.edges.number() == chrome.Edges.all.number();
    }

    /// Tells the compositor the window's shape, and gives it its shadow:
    /// shown with the commit that follows.
    fn dress(self: *Window, d: *Display, s: *Surface) void {
        if (!self.csd and self.shape == null) return;
        const now: Shape = .{
            .w = @intFromFloat(self.width),
            .h = @intFromFloat(self.height),
            .round = self.floating(),
            .see_through = s.ctx.theme.background.a < 1,
        };
        self.shadow.set(d, self.wl_surface, if (now.round) .{ .w = @intCast(@max(1, now.w)), .h = @intCast(@max(1, now.h)), .active = self.active } else null);
        if (self.shape) |was| if (std.meta.eql(now, was)) return;
        self.shape = now;
        // The shadow is not part of the window: it isn't snapped or measured.
        d.request(self.xdg_surface, 3, &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = now.w }, .{ .int = now.h } });
        const r: i32 = @intFromFloat(gnome.corners.radius);
        d.setRegion(self.wl_surface, 4, if (now.see_through or !now.round) null else &.{
            .{ 0, r, now.w, now.h - 2 * r },
            .{ r, 0, now.w - 2 * r, now.h },
        });
    }

    /// The compositor moves the window while the button is held.
    pub fn startMove(self: *Window) void {
        const d = self.app.display_conn orelse return;
        d.request(self.toplevel, 5, &.{ .{ .object = d.seat }, .{ .uint = d.input_serial } });
        d.flush();
    }

    /// The compositor resizes the window from `edges` (xdg_toplevel's
    /// resize_edge bits) while the button is held.
    pub fn startResize(self: *Window, edges: u32) void {
        const d = self.app.display_conn orelse return;
        d.request(self.toplevel, 6, &.{ .{ .object = d.seat }, .{ .uint = d.input_serial }, .{ .uint = edges } });
        d.flush();
    }

    /// The compositor's own menu for the window, at `x, y` in the window.
    pub fn windowMenu(self: *Window, x: f32, y: f32) void {
        const d = self.app.display_conn orelse return;
        d.request(self.toplevel, 4, &.{ .{ .object = d.seat }, .{ .uint = d.input_serial }, .{ .int = @intFromFloat(x) }, .{ .int = @intFromFloat(y) } });
        d.flush();
    }

    /// A click on the title bar, for Mutter to do what the person set it to;
    /// false where the compositor doesn't take them.
    pub fn titleGesture(self: *Window, gesture: gnome.gtk_shell.Gesture) bool {
        const d = self.app.display_conn orelse return false;
        if (self.gtk_surface == 0) return false;
        d.request(self.gtk_surface, gnome.gtk_shell.titlebar_gesture, &.{ .{ .uint = d.input_serial }, .{ .object = d.seat }, .{ .uint = @backingInt(gesture) } });
        d.flush();
        return true;
    }

    fn of(ctx: *anyopaque) *Window {
        return @ptrCast(@alignCast(ctx));
    }

    fn surfaceEvent(ctx: *anyopaque, _: *Display, e: wire.Event) void {
        const self = of(ctx);
        // preferred_buffer_scale (wl_compositor 6), where no fractional scale is offered.
        if (e.opcode == 2 and self.fractional == 0) {
            var r = e.reader();
            self.scale120 = @intCast(@max(1, r.int()) * 120);
            self.applySize();
        }
    }

    fn fractionalEvent(ctx: *anyopaque, _: *Display, e: wire.Event) void {
        const self = of(ctx);
        if (e.opcode != 0) return;
        var r = e.reader();
        self.scale120 = @max(1, r.uint());
        self.applySize();
    }

    fn toplevelEvent(ctx: *anyopaque, _: *Display, e: wire.Event) void {
        const self = of(ctx);
        var r = e.reader();
        switch (e.opcode) {
            0 => { // configure(w, h, states)
                self.pending_w = r.int();
                self.pending_h = r.int();
                const states = r.array();
                self.pending_active = false;
                self.maximized = false;
                self.full_screen = false;
                self.tiled = false;
                self.edges = .all;
                var i: usize = 0;
                while (i + 4 <= states.len) : (i += 4) switch (std.mem.readInt(u32, states[i..][0..4], .little)) {
                    1 => self.maximized = true,
                    2 => self.full_screen = true,
                    4 => self.pending_active = true,
                    5...8 => self.tiled = true,
                    10 => self.edges.left = false,
                    11 => self.edges.right = false,
                    12 => self.edges.top = false,
                    13 => self.edges.bottom = false,
                    else => {},
                };
            },
            1 => self.requestClose(), // close
            3 => { // wm_capabilities
                const can = r.array();
                self.can_minimize = false;
                self.can_maximize = false;
                var i: usize = 0;
                while (i + 4 <= can.len) : (i += 4) switch (std.mem.readInt(u32, can[i..][0..4], .little)) {
                    2 => self.can_maximize = true,
                    4 => self.can_minimize = true,
                    else => {},
                };
            },
            else => {},
        }
    }

    fn xdgSurfaceEvent(ctx: *anyopaque, d: *Display, e: wire.Event) void {
        const self = of(ctx);
        if (e.opcode != 0) return;
        var r = e.reader();
        d.request(self.xdg_surface, 4, &.{.{ .uint = r.uint() }}); // ack_configure
        const floats = !self.maximized and !self.full_screen and !self.tiled and self.edges.number() == chrome.Edges.all.number();
        // A compositor that sends no size leaves it to the window, as Mutter
        // does for one that stops being tiled.
        if (floats) if (self.free) |f| {
            self.width = f.w;
            self.height = f.h;
        };
        if (self.free == null) self.free = .{ .w = self.width, .h = self.height };
        if (self.pending_w > 0) self.width = @floatFromInt(self.pending_w);
        if (self.pending_h > 0) self.height = @floatFromInt(self.pending_h);
        if (floats) self.free = .{ .w = self.width, .h = self.height };
        self.configured = true;
        if (self.pending_active != self.active) {
            self.active = self.pending_active;
            if (self.surface) |s| s.setActive(self.active);
        }
        self.applySize();
        // The corners change even where the size doesn't, and the compositor
        // waits for the frame.
        if (self.surface) |s| if (s.round != self.floating()) s.requestFrame();
        if (self.on_resize) |cb| cb.func(cb.ctx, self);
    }

    fn scale(self: *const Window) f32 {
        return @as(f32, @floatFromInt(self.scale120)) / 120;
    }

    fn applySize(self: *Window) void {
        const s = self.surface orelse return;
        if (!self.configured) return;
        const d = self.app.display_conn orelse return;
        if (self.viewport != 0) {
            d.request(self.viewport, 2, &.{ .{ .int = @intFromFloat(self.width) }, .{ .int = @intFromFloat(self.height) } });
        } else {
            d.request(self.wl_surface, 8, &.{.{ .int = @intCast(@max(1, self.scale120 / 120)) }});
        }
        // Without a viewport the buffer can only be a whole multiple.
        const sc: f32 = if (self.viewport != 0) self.scale() else @floatFromInt(@max(1, self.scale120 / 120));
        s.resized(.{ .w = @floatCast(self.width), .h = @floatCast(self.height) }, sc);
    }

    // --- frames and buffers ----------------------------------------------

    /// The surface wants a frame: it runs once the batch of events in hand
    /// is read, and only when the compositor isn't still drawing the last.
    pub fn frameWanted(self: *Window) void {
        self.app.framesDue();
    }

    /// Runs the frame its surface wants, if the compositor is ready for one.
    pub fn takeFrame(self: *Window) void {
        const s = self.surface orelse return;
        if (!s.wanted or !self.configured or self.closed) return;
        if (self.callback != 0 and !(if (self.frames) |*f| f.aheadFor(s) else false)) return;
        s.frame();
    }

    fn callbackEvent(ctx: *anyopaque, d: *Display, e: wire.Event) void {
        const self = of(ctx);
        if (e.opcode != 0) return;
        self.callback = 0;
        if (self.frames) |*f| f.showReady(self);
        self.takeFrame();
        self.dropSpare();
        d.flush();
    }

    fn bufferEvent(ctx: *anyopaque, _: *Display, e: wire.Event) void {
        const self = of(ctx);
        if (e.opcode != 0) return; // release
        for (&self.buffers) |*b| if (b.id == e.object) {
            b.busy = false;
        };
        self.takeFrame();
    }

    pub const Target = struct { bytes: []u8, fresh: bool, index: usize };

    /// A buffer of `w` × `h` pixels to draw the next frame into, holding the
    /// last frame shown when one of that size was. Null when none is free.
    /// An `xrgb` one has no alpha, which the compositor shows without blending.
    pub fn buffer(self: *Window, w: usize, h: usize, xrgb: bool) ?Target {
        const d = self.app.display_conn orelse return null;
        // The front buffer, if the compositor gave it back and it fits.
        if (self.front) |f| {
            const b = &self.buffers[f];
            if (!b.busy and b.width == w and b.height == h and b.xrgb == xrgb) return .{ .bytes = b.bytes, .fresh = b.fresh, .index = f };
        }
        // Another one, free (or made), with the front one's pixels copied in.
        const other: usize = if (self.front) |f| 1 - f else 0;
        const b = &self.buffers[other];
        if (b.busy) return null;
        if (b.width != w or b.height != h or b.xrgb != xrgb) {
            self.freeBuffer(d, b);
            self.makeBuffer(d, b, w, h, xrgb) catch return null;
        }
        // Brought up to the front's frame: only where the two differ when
        // it holds an older one (the compositor kept the front, as Smithay
        // does until the next commit), else all of it.
        if (self.front) |f| {
            const fb = &self.buffers[f];
            if (fb.width != w or fb.height != h or fb.xrgb != xrgb or fb.fresh) {
                b.fresh = true;
            } else if (b.fresh) {
                self.copies += 1;
                @memcpy(b.bytes, fb.bytes);
                b.fresh = false;
            } else for (b.missing.slice()) |r| {
                const stride = w * 4;
                for (r[1]..r[3]) |y| @memcpy(b.bytes[y * stride + r[0] * 4 .. y * stride + r[2] * 4], fb.bytes[y * stride + r[0] * 4 .. y * stride + r[2] * 4]);
            }
        } else b.fresh = true;
        b.missing = .{};
        return .{ .bytes = b.bytes, .fresh = b.fresh, .index = other };
    }

    /// Nothing was drawn into `t`: it stays as it was.
    pub fn release(self: *Window, t: Target) void {
        _ = self;
        _ = t;
    }

    /// Shows `t`, whose pixels changed in `regions` (x0, y0, x1, y1 each).
    pub fn present(self: *Window, t: Target, regions: []const [4]usize) void {
        const d = self.app.display_conn orelse return;
        const b = &self.buffers[t.index];
        b.fresh = false;
        b.busy = true;
        b.last_used = clock.now();
        // The other buffer now lacks what this frame changed.
        const o = &self.buffers[1 - t.index];
        if (o.id != 0 and !o.fresh) for (regions) |r| o.missing.add(r);
        self.front = t.index;
        self.showBuffer(d, b.id, regions);
    }

    /// Shows buffer `id`, changed in `regions`, and asks when to draw next.
    pub fn showBuffer(self: *Window, d: *Display, id: u32, regions: []const [4]usize) void {
        if (self.surface) |s| self.dress(d, s);
        d.request(self.wl_surface, 1, &.{ .{ .object = id }, .{ .int = 0 }, .{ .int = 0 } });
        for (regions) |region| d.request(self.wl_surface, 9, &.{
            .{ .int = @intCast(region[0]) },             .{ .int = @intCast(region[1]) },
            .{ .int = @intCast(region[2] - region[0]) }, .{ .int = @intCast(region[3] - region[1]) },
        });
        if (self.callback == 0) {
            self.callback = d.make(self.handler(callbackEvent)) catch 0;
            if (self.callback != 0) d.request(self.wl_surface, 3, &.{.{ .new_id = self.callback }});
        }
        d.request(self.wl_surface, 6, &.{});
        d.flush();
    }

    /// The second buffer goes once two seconds pass without needing it.
    fn dropSpare(self: *Window) void {
        const d = self.app.display_conn orelse return;
        const f = self.front orelse return;
        const b = &self.buffers[1 - f];
        if (b.id == 0 or b.busy) return;
        if (clock.now() - b.last_used < 2) {
            // One timer at a time asks again, two seconds on.
            if (!self.spare_timer) self.spare_timer = loop.later(2100, self, dropSpareLater);
            return;
        }
        self.freeBuffer(d, b);
    }

    fn dropSpareLater(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(ctx));
        self.spare_timer = false;
        if (self.closed) return;
        const f = self.front orelse return;
        const b = &self.buffers[1 - f];
        if (b.id == 0 or b.busy or clock.now() - b.last_used < 2) return;
        if (self.app.display_conn) |d| {
            self.freeBuffer(d, b);
            d.flush();
        }
    }

    fn makeBuffer(self: *Window, d: *Display, b: *Buffer, w: usize, h: usize, xrgb: bool) !void {
        const size = w * h * 4;
        const rc = linux.memfd_create("nanoui-frame", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
        if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);
        if (linux.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.SystemResources;
        const map = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (linux.errno(map) != .SUCCESS) return error.SystemResources;
        const bytes: [*]u8 = @ptrFromInt(map);
        b.* = .{ .fd = fd, .bytes = bytes[0..size], .width = w, .height = h, .xrgb = xrgb };
        b.pool = try d.make(null);
        d.request(d.shm, 0, &.{ .{ .new_id = b.pool }, .{ .fd = fd }, .{ .int = @intCast(size) } });
        b.id = try d.make(self.handler(bufferEvent));
        // ARGB8888 (0): premultiplied, B G R A in memory, which is what the
        // renderer writes. XRGB8888 (1): the same, its alpha ignored.
        d.request(b.pool, 0, &.{ .{ .new_id = b.id }, .{ .int = 0 }, .{ .int = @intCast(w) }, .{ .int = @intCast(h) }, .{ .int = @intCast(w * 4) }, .{ .uint = if (xrgb) 1 else 0 } });
    }

    fn freeBuffer(self: *Window, d: *Display, b: *Buffer) void {
        _ = self;
        if (b.id != 0) d.request(b.id, 0, &.{});
        if (b.pool != 0) d.request(b.pool, 1, &.{});
        if (b.bytes.len > 0) _ = linux.munmap(b.bytes.ptr, b.bytes.len);
        if (b.fd >= 0) _ = linux.close(b.fd);
        b.* = .{};
    }

    pub fn setCursor(self: *Window, c: ctx_mod.Cursor) void {
        self.setShape(shapeOf(c));
    }

    /// A cursor-shape-v1 shape.
    pub fn setShape(self: *Window, shape: u32) void {
        const d = self.app.display_conn orelse return;
        d.setCursor(shape);
    }

    pub fn shapeOf(c: ctx_mod.Cursor) u32 {
        return switch (c) {
            .arrow, .custom => 1,
            .hand => 4,
            .text => 9,
            .resize_left_right => 30,
            .resize_up_down => 31,
            .open_hand => 16,
            .closed_hand => 17,
            .not_allowed => 15,
            .crosshair => 8,
        };
    }

    // --- closing ---------------------------------------------------------

    pub fn requestClose(self: *Window) void {
        if (self.should_close) |sc| if (!sc.func(sc.ctx, self)) return;
        self.close();
    }

    pub fn close(self: *Window) void {
        if (self.closed) return;
        self.closed = true;
        if (self.on_close) |cb| cb.func(cb.ctx, self);
        if (self.app.display_conn) |d| {
            gpu_frames.close(self);
            for (&self.buffers) |*b| self.freeBuffer(d, b);
            self.shadow.close(d);
            if (self.gtk_surface != 0) d.request(self.gtk_surface, gnome.gtk_shell.release, &.{});
            if (self.decoration != 0) d.request(self.decoration, 0, &.{});
            if (self.viewport != 0) d.request(self.viewport, 0, &.{});
            if (self.fractional != 0) d.request(self.fractional, 0, &.{});
            if (self.toplevel != 0) d.request(self.toplevel, 0, &.{});
            if (self.xdg_surface != 0) d.request(self.xdg_surface, 0, &.{});
            if (self.wl_surface != 0) d.request(self.wl_surface, 0, &.{});
            d.flush();
        }
        self.app.removeWindow(self);
    }

    pub fn destroyNow(self: *Window) void {
        self.close();
    }

    // --- what the rest of nanoui asks of a window -------------------------

    pub fn minimize(self: *Window) void {
        const d = self.app.display_conn orelse return;
        d.request(self.toplevel, 13, &.{});
        d.flush();
    }

    pub fn isMaximized(self: *Window) bool {
        return self.maximized;
    }

    /// The theme the view starts from, changed while the window is open.
    pub fn setTheme(self: *Window, theme: ?ui.Theme) void {
        if (@import("../ui/theme.zig").sameChoice(self.theme, theme)) return;
        self.theme = theme;
        if (self.surface) |s| s.theme_override = theme;
        self.redraw();
    }

    /// Nothing behind the window is blurred here: the CPU renderer draws only
    /// the window, and the blur protocols are not spoken.
    pub fn supportsBackdrop(_: *const Window, b: window_types.Backdrop) bool {
        return b == .none;
    }
    pub fn effectiveBackdrop(_: *const Window) window_types.Backdrop {
        return .none;
    }
    pub fn setBackdrop(_: *Window, _: window_types.Backdrop, _: window_types.BackdropTint) void {}

    pub fn zoom(self: *Window) void {
        const d = self.app.display_conn orelse return;
        d.request(self.toplevel, if (self.maximized) 10 else 9, &.{});
        d.flush();
    }

    /// Wayland doesn't tell a window where it is: only its size.
    pub fn frame(self: *Window) Frame {
        return .{ .x = 0, .y = 0, .width = self.width, .height = self.height };
    }

    pub fn contentSize(self: *Window) [2]f64 {
        return .{ self.width, self.height };
    }

    /// The compositor decides a toplevel's size; this is only a wish, kept
    /// for the next configure that leaves the size to the window.
    pub fn setSize(self: *Window, width: f64, height: f64) void {
        self.width = width;
        self.height = height;
        self.free = .{ .w = width, .h = height };
        self.applySize();
    }

    pub fn setPosition(_: *Window, _: f64, _: f64) void {}
    pub fn center(_: *Window) void {}

    pub fn setMinSize(self: *Window, width: f64, height: f64) void {
        self.min_width = width;
        self.min_height = height;
        self.sendLimits();
    }

    /// The least size, and the most of a window that keeps its own, with
    /// the title bar where the window draws it.
    fn sendLimits(self: *Window) void {
        const d = self.app.display_conn orelse return;
        if (self.toplevel == 0) return;
        const bar: f64 = if (self.csd) chrome.height else 0;
        const w: i32 = @intFromFloat(if (self.resizable) self.min_width else self.width);
        const h: i32 = @intFromFloat(if (!self.resizable) self.height else if (self.min_height > 0) self.min_height + bar else 0);
        d.request(self.toplevel, 8, &.{ .{ .int = w }, .{ .int = h } });
        if (!self.resizable) d.request(self.toplevel, 7, &.{ .{ .int = w }, .{ .int = h } });
        d.flush();
    }

    pub fn setResizable(_: *Window, _: bool) void {}
    pub fn setAlwaysOnTop(_: *Window, _: bool) void {}
    pub fn setOpacity(_: *Window, _: f64) void {}

    pub fn monitorSize(self: *Window) [2]f64 {
        return .{ self.width, self.height };
    }

    pub fn isFullScreen(self: *Window) bool {
        return self.full_screen;
    }

    pub fn setFullScreen(self: *Window, on: bool) void {
        const d = self.app.display_conn orelse return;
        if (on) d.request(self.toplevel, 11, &.{.{ .object = 0 }}) else d.request(self.toplevel, 12, &.{});
        d.flush();
    }

    pub fn show(_: *Window) void {}
    pub fn hide(_: *Window) void {}
    pub fn justHidden(_: *Window) bool {
        return false;
    }
    pub fn isVisible(self: *Window) bool {
        return !self.closed;
    }
    pub fn focus(_: *Window) void {}
    pub fn isFocused(self: *Window) bool {
        return self.active;
    }

    pub fn redraw(self: *Window) void {
        if (self.surface) |s| s.requestFrame();
    }

    pub fn setTitle(self: *Window, title: []const u8) void {
        const n = @min(title.len, self.title.len);
        @memset(&self.title, 0);
        @memcpy(self.title[0..n], title[0..n]);
        const d = self.app.display_conn orelse return;
        if (self.toplevel == 0) return;
        d.request(self.toplevel, 2, &.{.{ .string = std.mem.sliceTo(&self.title, 0) }});
        d.flush();
    }

    pub fn setPageUrl(_: *Window, _: []const u8) void {}
    pub fn showPage(_: *Window, _: usize) void {}
    pub fn sendOwned(self: *Window, msg: []u8) void {
        self.app.gpa.free(msg);
    }

    /// What `--nanoui-snapshot` draws of this window.
    pub fn nativeView(self: *Window) ?NativeView {
        const v = self.view orelse return null;
        if (self.surface) |s| if (s.size.w > 0) return .{ .view = v, .width = s.size.w, .height = s.size.h, .scale = @max(2, s.scale), .theme = self.theme };
        return .{ .view = v, .width = @floatCast(self.width), .height = @floatCast(self.height), .scale = 2, .theme = self.theme };
    }

    pub fn logFrame(self: *Window) void {
        std.debug.print("nanoui: window {x} size {d} {d} scale {d}\n", .{ @intFromPtr(self), self.width, self.height, self.scale() });
    }
};
