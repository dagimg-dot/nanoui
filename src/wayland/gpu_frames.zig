//! A window drawn by the GPU (`Window.drawOnGpu`): the app may paint first,
//! the view is drawn over that, and the compositor shows the buffer as it
//! is. A frame that comes while the last is still to be shown waits, but one
//! of an animation is drawn ahead and shown the moment the compositor asks:
//! the GPU's work for it and the compositor's own then needn't fit in one
//! refresh together.
//!
//! Buffers: as many as the compositor holds on to, three at most; after two
//! quiet seconds only the one on screen is kept.
const std = @import("std");
const gl = @import("../ui/gl.zig");
const opengl = @import("../ui/opengl.zig");
const clock = @import("../ui/clock.zig");
const damage = @import("damage.zig");
const instance = @import("../ui/gpu.zig");
const types = @import("../ui/types.zig");
const TextSystem = @import("../ui/text.zig").TextSystem;
const Tester = @import("../ui/tester.zig").Tester;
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
    /// Drawn ahead, for when the compositor asks.
    ready: ?usize = null,
    last_shown: f64 = 0,
    timer: bool = false,

    fn deinit(f: *Frames) void {
        for (&f.slots) |*s| if (s.buffer) |*b| f.gpu.freeBuffer(b);
        f.renderer.deinit();
    }

    /// Whether a frame can be drawn before the compositor asks for it.
    pub fn aheadFor(f: *const Frames, s: *const Surface) bool {
        return f.ready == null and s.ctx.animating;
    }

    /// Shows the frame drawn ahead, unless the window's size has changed since.
    pub fn showReady(f: *Frames, window: *Window) void {
        const i = f.ready orelse return;
        const s = window.surface orelse return;
        f.ready = null;
        const b = f.slots[i].buffer.?;
        const w, const h = pixelSize(s);
        if (b.width == w and b.height == h) return f.show(window, i);
        f.slots[i].busy = false;
        s.stale = true;
        s.wanted = true;
    }

    fn show(f: *Frames, window: *Window, i: usize) void {
        const b = f.slots[i].buffer.?;
        f.front = i;
        f.last_shown = clock.now();
        window.showBuffer(f.gpu.display orelse return, b.id, &.{.{ 0, 0, b.width, b.height }});
        dropIdleSoon(window, f);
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

fn pixelSize(s: *const Surface) [2]u32 {
    return .{ @intFromFloat(@max(1, @round(s.size.w * s.scale))), @intFromFloat(@max(1, @round(s.size.h * s.scale))) };
}

/// Draws the frame the surface just built, and shows it when it is due.
pub fn present(s: *Surface, f: *Frames) void {
    const window = s.window;
    const early = window.callback != 0;
    // A key's frame may come between two of the compositor's.
    if (early and !f.aheadFor(s)) {
        s.wanted = true;
        return;
    }
    const w, const h = pixelSize(s);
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
    draw(&f.renderer, f.under, .{ .texture = b.texture, .fbo = b.fbo, .w = w, .h = h }, .{
        .text = &s.text,
        .instances = s.instances.items,
        .size = s.size,
        .scale = s.scale,
        .time = s.ctx.time,
        .clear = s.ctx.theme.background,
    });
    gl.api.glFlush();
    remember(s);
    f.slots[i].busy = true;
    if (early) f.ready = i else f.show(window, i);
}

const Frame = struct {
    text: *TextSystem,
    instances: []const instance.Instance,
    size: types.Size,
    scale: f32,
    time: f64,
    clear: types.Color,
};

/// What `under` paints, then the view, into `target`.
fn draw(r: *opengl.Renderer, under: ?Under, target: opengl.Target, f: Frame) void {
    const g = &gl.api;
    g.glBindFramebuffer(gl.FRAMEBUFFER, target.fbo);
    g.glViewport(0, 0, @intCast(target.w), @intCast(target.h));
    g.glDisable(gl.SCISSOR_TEST);
    g.glClearColor(f.clear.r, f.clear.g, f.clear.b, if (f.clear.a == 0) 0 else 1);
    g.glClear(gl.COLOR_BUFFER_BIT);
    if (under) |u| u.paint(u.ctx, .{ .fbo = target.fbo, .width = @intCast(target.w), .height = @intCast(target.h), .scale = f.scale });
    r.sync(f.text.atlas.mask(), f.text.atlas.generation, f.text.images.pictures(), f.text.images.generation);
    r.drawInto(target, f.instances, f.size, f.scale, f.time);
}

/// The last frame of `t` as the GPU draws it in a window over `under`
/// (BGRA, premultiplied), without a window: for tests, on `Gpu.offscreen`.
pub fn snapshot(gpu: *Gpu, t: *Tester, under: ?Under, gpa: std.mem.Allocator) !instance.Pixels {
    try gpu.enter(gpu.context);
    var r: opengl.Renderer = try .init();
    defer r.deinit();
    const w: usize = @intFromFloat(@max(1, @round(t.size.w * t.scale)));
    const h: usize = @intFromFloat(@max(1, @round(t.size.h * t.scale)));
    var target: opengl.Target = .{};
    defer target.deinit();
    target.reserve(w, h, true, gl.BGRA);
    draw(&r, under, target, .{
        .text = t.text,
        .instances = t.instances.items,
        .size = t.size,
        .scale = t.scale,
        .time = t.ctx.time,
        .clear = t.ctx.theme.background,
    });
    const bytes = try gpa.alloc(u8, w * h * 4);
    gl.api.glBindFramebuffer(gl.READ_FRAMEBUFFER, target.fbo);
    gl.api.glPixelStorei(gl.PACK_ALIGNMENT, 1);
    gl.api.glReadPixels(0, 0, @intCast(w), @intCast(h), gl.BGRA, gl.UNSIGNED_BYTE, bytes.ptr);
    return .{ .bytes = bytes, .width = w, .height = h };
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
    if (f.gpu.display) |d| d.flush();
}
