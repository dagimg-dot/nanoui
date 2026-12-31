//! OpenGL without a window system's own surfaces: a context on a render
//! node (EGL on GBM), and buffers the compositor shows as they are
//! (linux-dmabuf). libEGL and libgbm are loaded when an app first asks, so
//! a window drawn by the CPU needs neither. Main thread only, but for what
//! `enter` allows.
const std = @import("std");
const linux = std.os.linux;
const gl = @import("../ui/gl.zig");
const wire = @import("wire.zig");
const Display = @import("display.zig").Display;
const Handler = @import("display.zig").Handler;
const App = @import("app.zig").App;

/// ARGB8888: premultiplied, so the desktop shows through a window's.
pub const format: u32 = 0x34325241;

const Egl = struct {
    eglGetPlatformDisplay: *const fn (platform: u32, native: ?*anyopaque, attribs: ?[*]const isize) callconv(.c) ?*anyopaque,
    eglInitialize: *const fn (display: *anyopaque, major: ?*i32, minor: ?*i32) callconv(.c) u32,
    eglTerminate: *const fn (display: *anyopaque) callconv(.c) u32,
    eglBindAPI: *const fn (api: u32) callconv(.c) u32,
    eglCreateContext: *const fn (display: *anyopaque, config: ?*anyopaque, shared: ?*anyopaque, attribs: [*]const i32) callconv(.c) ?*anyopaque,
    eglDestroyContext: *const fn (display: *anyopaque, context: *anyopaque) callconv(.c) u32,
    eglMakeCurrent: *const fn (display: *anyopaque, draw: ?*anyopaque, read: ?*anyopaque, context: ?*anyopaque) callconv(.c) u32,
    eglCreateImage: *const fn (display: *anyopaque, context: ?*anyopaque, target: u32, buffer: ?*anyopaque, attribs: ?[*]const isize) callconv(.c) ?*anyopaque,
    eglDestroyImage: *const fn (display: *anyopaque, image: *anyopaque) callconv(.c) u32,
    eglGetProcAddress: *const fn (name: [*:0]const u8) callconv(.c) ?*const anyopaque,
};

const Gbm = struct {
    gbm_create_device: *const fn (fd: i32) callconv(.c) ?*anyopaque,
    gbm_device_destroy: *const fn (device: *anyopaque) callconv(.c) void,
    gbm_bo_create: *const fn (device: *anyopaque, w: u32, h: u32, format: u32, flags: u32) callconv(.c) ?*anyopaque,
    gbm_bo_create_with_modifiers2: *const fn (device: *anyopaque, w: u32, h: u32, format: u32, modifiers: [*]const u64, count: c_uint, flags: u32) callconv(.c) ?*anyopaque,
    gbm_bo_destroy: *const fn (bo: *anyopaque) callconv(.c) void,
    gbm_bo_get_modifier: *const fn (bo: *anyopaque) callconv(.c) u64,
    gbm_bo_get_plane_count: *const fn (bo: *anyopaque) callconv(.c) i32,
    gbm_bo_get_fd_for_plane: *const fn (bo: *anyopaque, plane: i32) callconv(.c) i32,
    gbm_bo_get_offset: *const fn (bo: *anyopaque, plane: i32) callconv(.c) u32,
    gbm_bo_get_stride_for_plane: *const fn (bo: *anyopaque, plane: i32) callconv(.c) u32,
};

var egl: Egl = undefined;
var gbm: Gbm = undefined;

const platform_gbm = 0x31D7;
const opengl_api = 0x30A2;
const native_pixmap = 0x30B0;
const use_rendering = 1 << 2;
const use_linear = 1 << 4;

/// A context made by `Gpu.share`, for one thread.
pub const Context = *anyopaque;

pub const Buffer = struct {
    /// The compositor's name for it.
    id: u32 = 0,
    width: u32,
    height: u32,
    texture: u32 = 0,
    fbo: u32 = 0,
    image: *anyopaque,
    bo: *anyopaque,
};

pub const Gpu = struct {
    gpa: std.mem.Allocator,
    /// The compositor's connection; none for `offscreen`.
    display: ?*Display,
    fd: linux.fd_t = -1,
    device: *anyopaque = undefined,
    egl_display: *anyopaque = undefined,
    context: Context = undefined,
    imageToTexture: *const fn (target: u32, image: *anyopaque) callconv(.c) void = undefined,
    registry: u32 = 0,
    dmabuf: u32 = 0,
    /// How the compositor takes a buffer's pixels to be laid out, then only
    /// those of them the GPU can draw into.
    modifiers: [64]u64 = undefined,
    modifier_count: usize = 0,

    /// The GPU for `app`'s windows (`Window.drawOnGpu`), to close after them.
    pub fn open(app: *App) !*Gpu {
        const g = try app.gpa.create(Gpu);
        errdefer app.gpa.destroy(g);
        const d = try app.display();
        g.* = .{ .gpa = app.gpa, .display = d };
        try g.bindDmabuf(d);
        try g.startAny();
        g.chooseModifiers();
        return g;
    }

    /// The GPU without a compositor, for tests: it draws no windows
    /// (`gpu.snapshot`).
    pub fn offscreen(gpa: std.mem.Allocator) !*Gpu {
        const g = try gpa.create(Gpu);
        errdefer gpa.destroy(g);
        g.* = .{ .gpa = gpa, .display = null };
        try g.startAny();
        return g;
    }

    /// Takes the first render node that works.
    fn startAny(g: *Gpu) !void {
        try load(Egl, &egl, "libEGL.so.1");
        try load(Gbm, &gbm, "libgbm.so.1");
        var why: anyerror = error.NoRenderNode;
        for (128..136) |n| {
            g.start(n) catch |e| {
                if (e != error.NoRenderNode) why = e;
                continue;
            };
            return;
        }
        return why;
    }

    pub fn close(g: *Gpu) void {
        _ = egl.eglMakeCurrent(g.egl_display, null, null, null);
        _ = egl.eglDestroyContext(g.egl_display, g.context);
        _ = egl.eglTerminate(g.egl_display);
        gbm.gbm_device_destroy(g.device);
        _ = linux.close(g.fd);
        g.gpa.destroy(g);
    }

    /// A context that sees the windows' textures, for another thread to `enter`.
    pub fn share(g: *const Gpu) !Context {
        return makeContext(g.egl_display, g.context);
    }

    /// Makes `context` the calling thread's, which may then make textures
    /// for the windows to show (complete once it calls glFinish).
    pub fn enter(g: *const Gpu, context: Context) !void {
        if (egl.eglBindAPI(opengl_api) == 0) return error.NoOpenGl;
        if (egl.eglMakeCurrent(g.egl_display, null, null, context) == 0) return error.NoGlContext;
    }

    /// Lets go of the calling thread's context, for another thread to `enter`.
    pub fn release(g: *const Gpu) void {
        _ = egl.eglMakeCurrent(g.egl_display, null, null, null);
    }

    /// Ends what `enter` began, on the same thread.
    pub fn leave(g: *const Gpu, context: Context) void {
        g.release();
        _ = egl.eglDestroyContext(g.egl_display, context);
    }

    /// An OpenGL function by its name.
    pub fn proc(_: *const Gpu, name: [*:0]const u8) ?*const anyopaque {
        return egl.eglGetProcAddress(name);
    }

    fn start(g: *Gpu, node: usize) !void {
        var path: [32]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&path, "/dev/dri/renderD{d}", .{node}, 0) catch unreachable;
        const rc = linux.open(name, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.NoRenderNode;
        g.fd = @intCast(rc);
        errdefer _ = linux.close(g.fd);
        g.device = gbm.gbm_create_device(g.fd) orelse return error.NoGbmDevice;
        errdefer gbm.gbm_device_destroy(g.device);
        g.egl_display = egl.eglGetPlatformDisplay(platform_gbm, g.device, null) orelse return error.NoEglDisplay;
        if (egl.eglInitialize(g.egl_display, null, null) == 0) return error.NoEglDisplay;
        errdefer _ = egl.eglTerminate(g.egl_display);
        if (egl.eglBindAPI(opengl_api) == 0) return error.NoOpenGl;
        g.context = try makeContext(g.egl_display, null);
        errdefer _ = egl.eglDestroyContext(g.egl_display, g.context);
        try g.enter(g.context);
        if (!gl.load()) return error.NoOpenGl;
        g.imageToTexture = @ptrCast(@alignCast(egl.eglGetProcAddress("glEGLImageTargetTexture2DOES") orelse return error.NoOpenGl));
    }

    fn makeContext(display: *anyopaque, shared: ?Context) !Context {
        // Version 3.3, the core profile, EGL_NONE.
        const attribs = [_]i32{ 0x3098, 3, 0x30FB, 3, 0x30FD, 0x1, 0x3038 };
        return egl.eglCreateContext(display, null, shared, &attribs) orelse error.NoGlContext;
    }

    // --- what the compositor takes ----------------------------------------

    fn bindDmabuf(g: *Gpu, d: *Display) !void {
        g.registry = try d.make(.{ .ctx = g, .event = registryEvent });
        d.request(wire.display_id, 1, &.{.{ .new_id = g.registry }});
        // One round for the names, one for the modifiers.
        try d.roundtrip();
        if (g.dmabuf == 0) return error.CompositorTakesNoDmabuf;
        try d.roundtrip();
        // Neither may call on a `Gpu` that isn't there any more.
        _ = d.handlers.remove(g.registry);
        _ = d.handlers.remove(g.dmabuf);
    }

    fn registryEvent(ctx: *anyopaque, d: *Display, e: wire.Event) void {
        const g: *Gpu = @ptrCast(@alignCast(ctx));
        if (e.opcode != 0) return;
        var r = e.reader();
        const name = r.uint();
        const iface = r.string() orelse return;
        // From version 4 the modifiers come in a table instead.
        if (!std.mem.eql(u8, iface, "zwp_linux_dmabuf_v1") or r.uint() < 3) return;
        g.dmabuf = d.make(.{ .ctx = g, .event = dmabufEvent }) catch return;
        d.request(g.registry, 0, &.{ .{ .uint = name }, .{ .string = iface }, .{ .uint = 3 }, .{ .new_id = g.dmabuf } });
    }

    fn dmabufEvent(ctx: *anyopaque, _: *Display, e: wire.Event) void {
        const g: *Gpu = @ptrCast(@alignCast(ctx));
        if (e.opcode != 1) return; // modifier
        var r = e.reader();
        if (r.uint() != format or g.modifier_count == g.modifiers.len) return;
        const high: u64 = r.uint();
        g.modifiers[g.modifier_count] = high << 32 | r.uint();
        g.modifier_count += 1;
    }

    fn chooseModifiers(g: *Gpu) void {
        const offered = g.modifiers;
        const count = g.modifier_count;
        g.modifier_count = 0;
        const query: *const fn (*anyopaque, i32, i32, [*]u64, [*]u32, *i32) callconv(.c) u32 =
            @ptrCast(@alignCast(egl.eglGetProcAddress("eglQueryDmaBufModifiersEXT") orelse return));
        var mine: [64]u64 = undefined;
        var external: [64]u32 = undefined;
        var n: i32 = 0;
        if (query(g.egl_display, @bitCast(format), mine.len, &mine, &external, &n) == 0) return;
        for (mine[0..@intCast(n)], external[0..@intCast(n)]) |m, ext| {
            if (ext != 0 or std.mem.indexOfScalar(u64, offered[0..count], m) == null) continue;
            g.modifiers[g.modifier_count] = m;
            g.modifier_count += 1;
        }
    }

    // --- buffers ----------------------------------------------------------

    /// A buffer to draw into through `fbo`, its first row the window's top.
    /// The compositor gives it back to `released`.
    pub fn makeBuffer(g: *Gpu, width: u32, height: u32, released: Handler) !Buffer {
        const bo = (if (g.modifier_count > 0)
            gbm.gbm_bo_create_with_modifiers2(g.device, width, height, format, &g.modifiers, @intCast(g.modifier_count), use_rendering)
        else
            gbm.gbm_bo_create(g.device, width, height, format, use_rendering | use_linear)) orelse return error.NoBuffer;
        errdefer gbm.gbm_bo_destroy(bo);
        const image = egl.eglCreateImage(g.egl_display, null, native_pixmap, bo, null) orelse return error.NoImage;
        errdefer _ = egl.eglDestroyImage(g.egl_display, image);
        var b: Buffer = .{ .width = width, .height = height, .image = image, .bo = bo };
        errdefer {
            gl.api.glDeleteFramebuffers(1, &b.fbo);
            gl.api.glDeleteTextures(1, &b.texture);
        }
        gl.api.glGenTextures(1, &b.texture);
        gl.api.glBindTexture(gl.TEXTURE_2D, b.texture);
        g.imageToTexture(gl.TEXTURE_2D, image);
        gl.api.glGenFramebuffers(1, &b.fbo);
        gl.api.glBindFramebuffer(gl.FRAMEBUFFER, b.fbo);
        gl.api.glFramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, b.texture, 0);
        if (gl.api.glCheckFramebufferStatus(gl.FRAMEBUFFER) != gl.FRAMEBUFFER_COMPLETE) return error.CannotDrawIntoBuffer;
        b.id = try g.import(bo, width, height, released);
        return b;
    }

    /// Hands the buffer's planes to the compositor.
    fn import(g: *Gpu, bo: *anyopaque, width: u32, height: u32, released: Handler) !u32 {
        const d = g.display orelse return error.NoCompositor;
        const planes = gbm.gbm_bo_get_plane_count(bo);
        if (planes < 1 or planes > 4) return error.NoBuffer;
        const modifier = gbm.gbm_bo_get_modifier(bo);
        var fds: [4]linux.fd_t = undefined;
        for (0..@intCast(planes)) |i| {
            fds[i] = gbm.gbm_bo_get_fd_for_plane(bo, @intCast(i));
            if (fds[i] >= 0) continue;
            for (fds[0..i]) |fd| _ = linux.close(fd);
            return error.NoBuffer;
        }
        const params = d.make(null) catch |e| {
            for (fds[0..@intCast(planes)]) |fd| _ = linux.close(fd);
            return e;
        };
        d.request(g.dmabuf, 1, &.{.{ .new_id = params }});
        for (fds[0..@intCast(planes)], 0..) |fd, i| {
            d.request(params, 1, &.{
                .{ .fd = fd },
                .{ .uint = @intCast(i) },
                .{ .uint = gbm.gbm_bo_get_offset(bo, @intCast(i)) },
                .{ .uint = gbm.gbm_bo_get_stride_for_plane(bo, @intCast(i)) },
                .{ .uint = @truncate(modifier >> 32) },
                .{ .uint = @truncate(modifier) },
            });
            // The connection sends a copy of its own.
            _ = linux.close(fd);
        }
        const id = try d.make(released);
        d.request(params, 3, &.{ .{ .new_id = id }, .{ .int = @intCast(width) }, .{ .int = @intCast(height) }, .{ .uint = format }, .{ .uint = 0 } }); // create_immed
        d.request(params, 0, &.{});
        return id;
    }

    pub fn freeBuffer(g: *Gpu, b: *Buffer) void {
        gl.api.glDeleteFramebuffers(1, &b.fbo);
        gl.api.glDeleteTextures(1, &b.texture);
        _ = egl.eglDestroyImage(g.egl_display, b.image);
        gbm.gbm_bo_destroy(b.bo);
        if (g.display) |d| d.request(b.id, 0, &.{});
    }
};

fn load(comptime Api: type, api: *Api, library: [*:0]const u8) !void {
    const lib = std.c.dlopen(library, .{ .LAZY = true }) orelse return error.NoGpuLibraries;
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        const sym = std.c.dlsym(lib, name) orelse return error.NoGpuLibraries;
        @field(api, name) = @ptrCast(@alignCast(sym));
    }
}
