//! A window drawn by the GPU (`Window.drawOnGpu`): the app may paint first,
//! the view is drawn over that, and the compositor shows the buffer as it
//! is. A frame that comes while the last is still to be shown waits.
//!
//! Buffers: as many as the compositor holds on to, three at most; after two
//! quiet seconds only the one on screen is kept.
const std = @import("std");
const gl = @import("../ui/gl.zig");
const opengl = @import("../ui/opengl.zig");
const clock = @import("../ui/clock.zig");
const damage = @import("damage.zig");
const wire = @import("wire.zig");
const loop = @import("loop.zig");
const gpu_mod = @import("gpu.zig");
const Display = @import("display.zig").Display;
const Surface = @import("surface.zig").Surface;
const Window = @import("window.zig").Window;
const Gpu = gpu_mod.Gpu;

/// The buffer a frame is drawn into, bound: row 0 is the window's top.
pub const Canvas = struct { fbo: u32, width: u32, height: u32, scale: f32 };

/// What the app paints with OpenGL under the view, each frame. The window's
/// context is current; `paint` leaves its pixel store as it found it.
pub const Under = struct {
    ctx: *anyopaque,
    paint: *const fn (ctx: *anyopaque, canvas: Canvas) void,
};

const Slot = struct {
    buffer: ?gpu_mod.Buffer = null,
    /// The compositor holds it.
    busy: bool = false,
};

pub const Frames = struct {
    gpu: *Gpu,
    under: ?Under,
    renderer: opengl.Renderer,
    slots: [3]Slot = @splat(.{}),
    /// The one last shown.
    front: usize = 0,
    last_shown: f64 = 0,
    timer: bool = false,

    fn deinit(f: *Frames) void {
        for (&f.slots) |*s| if (s.buffer) |*b| f.gpu.freeBuffer(b);
        f.renderer.deinit();
    }

    /// A buffer the compositor doesn't hold: one that fits before one to be made.
    fn free(f: *Frames, window: *Window, w: u32, h: u32) !?usize {
        var other: ?usize = null;
        for (&f.slots, 0..) |*s, i| {
            if (s.busy) continue;
            if (s.buffer) |b| if (b.width == w and b.height == h) return i;
            if (other == null or s.buffer != null) other = i;
        }
        const i = other orelse return null;
        const s = &f.slots[i];
        if (s.buffer) |*old| f.gpu.freeBuffer(old);
        s.buffer = null;
        s.buffer = try f.gpu.makeBuffer(w, h, .{ .ctx = window, .event = bufferEvent });
        return i;
    }
};

/// Has the GPU draw `window` from here on, over what `under` paints. Where
/// it can't, the CPU goes on drawing it. The window is as see-through as its
/// theme's background, and one that draws its own title bar has square corners.
pub fn drawOnGpu(window: *Window, gpu: *Gpu, under: ?Under) !void {
    if (window.frames != null) return error.AlreadyOnGpu;
    try gpu.enter(gpu.context);
    window.frames = .{ .gpu = gpu, .under = under, .renderer = try .init() };
    if (window.surface) |s| {
        s.stale = true;
        s.requestFrame();
    }
}

pub fn close(window: *Window) void {
    loop.cancel(window, dropIdle);
    if (window.frames) |*f| f.deinit();
    window.frames = null;
}

/// Draws the frame the surface just built, and shows it.
pub fn present(s: *Surface, f: *Frames) void {
    const window = s.window;
    const d = window.app.display_conn orelse return;
    // A key's frame may come between two of the compositor's.
    if (window.callback != 0) {
        s.wanted = true;
        return;
    }
    const w: u32 = @intFromFloat(@max(1, @round(s.size.w * s.scale)));
    const h: u32 = @intFromFloat(@max(1, @round(s.size.h * s.scale)));
    if (f.under == null and !changed(s, w, h)) return;
    const free = f.free(window, w, h) catch |e| {
        std.log.err("nanoui: no {d} x {d} buffer to draw into: {t}: drawing on the CPU", .{ w, h, e });
        close(window);
        s.stale = true;
        return s.present();
    };
    const i = free orelse {
        // Taken again when the compositor gives one back.
        s.wanted = true;
        return;
    };
    const b = &f.slots[i].buffer.?;
    const g = &gl.api;
    g.glBindFramebuffer(gl.FRAMEBUFFER, b.fbo);
    g.glViewport(0, 0, @intCast(w), @intCast(h));
    g.glDisable(gl.SCISSOR_TEST);
    const clear = s.ctx.theme.background;
    g.glClearColor(clear.r, clear.g, clear.b, if (clear.a == 0) 0 else 1);
    g.glClear(gl.COLOR_BUFFER_BIT);
    if (f.under) |u| u.paint(u.ctx, .{ .fbo = b.fbo, .width = w, .height = h, .scale = s.scale });
    f.renderer.sync(s.text.atlas.mask(), s.text.atlas.generation, s.text.images.pictures(), s.text.images.generation);
    f.renderer.drawInto(.{ .texture = b.texture, .fbo = b.fbo, .w = w, .h = h }, s.instances.items, s.size, s.scale, s.ctx.time);
    g.glFlush();
    remember(s);
    f.slots[i].busy = true;
    f.front = i;
    f.last_shown = clock.now();
    window.showBuffer(d, b.id, &.{.{ 0, 0, w, h }});
    dropIdleSoon(window, f);
}

fn changed(s: *Surface, w: usize, h: usize) bool {
    if (s.stale or !std.meta.eql(s.ctx.theme.background, s.drawn_clear) or s.drawn_glyph_resets != s.text.atlas.resets or s.drawn_picture_resets != s.text.images.resets) return true;
    return damage.diff(s.gpa, &s.seen, w, h, s.drawn.items, s.instances.items, s.scale, s.drawn_time, @floatCast(s.ctx.time)).len > 0;
}

/// What the frame shows, for `changed` to compare the next with.
fn remember(s: *Surface) void {
    s.stale = false;
    s.drawn_time = @floatCast(s.ctx.time);
    s.drawn_clear = s.ctx.theme.background;
    s.drawn_glyph_resets = s.text.atlas.resets;
    s.drawn_picture_resets = s.text.images.resets;
    s.drawn.clearRetainingCapacity();
    s.drawn.appendSlice(s.gpa, s.instances.items) catch {
        s.stale = true;
    };
}

fn bufferEvent(ctx: *anyopaque, _: *Display, e: wire.Event) void {
    const window: *Window = @ptrCast(@alignCast(ctx));
    if (e.opcode != 0) return; // release
    const f = if (window.frames) |*f| f else return;
    for (&f.slots) |*s| if (s.buffer) |b| if (b.id == e.object) {
        s.busy = false;
    };
    window.takeFrame();
}

/// One timer at a time asks again, two seconds on.
fn dropIdleSoon(window: *Window, f: *Frames) void {
    if (!f.timer) f.timer = loop.later(2100, window, dropIdle);
}

fn dropIdle(ctx: ?*anyopaque) callconv(.c) void {
    const window: *Window = @ptrCast(@alignCast(ctx));
    const f = if (window.frames) |*f| f else return;
    f.timer = false;
    if (clock.now() - f.last_shown < 2) return dropIdleSoon(window, f);
    for (&f.slots, 0..) |*s, i| if (i != f.front and !s.busy) if (s.buffer) |*b| {
        f.gpu.freeBuffer(b);
        s.buffer = null;
    };
    f.gpu.display.flush();
}
