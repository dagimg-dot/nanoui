//! Native UI on Wayland: the view drawn by the CPU renderer straight into
//! the window's shared-memory buffer, only where the frame changed. Frames
//! run on input, when a thread asks (the waker), and while something
//! animates (paced by the compositor's frame callbacks); idle, nothing runs.
const std = @import("std");
const ui = @import("../ui/ui.zig");
const types = @import("../ui/types.zig");
const gpu = @import("../ui/gpu.zig");
const raster = @import("../ui/raster.zig");
const text = @import("../ui/text.zig");
const frame_mod = @import("../ui/frame.zig");
const ctx_mod = @import("../ui/context.zig");
const clock = @import("../ui/clock.zig");
const next_frame = @import("../ui/next_frame.zig");
const themes = @import("../ui/theme.zig");
const Theme = themes.Theme;
const Context = ctx_mod.Context;
const Window = @import("window.zig").Window;
const xkb = @import("xkb.zig");
const loop = @import("loop.zig");
const damage = @import("damage.zig");
const gnome = @import("gnome");
const chrome_mod = @import("chrome.zig");
const portal = @import("portal.zig");
const gpu_frames = @import("gpu_frames.zig");

/// `NANOUI_WAYLAND_DEBUG=1`: frames a second and why, every five seconds.
var debug_checked = false;
var debug = false;
var stats: struct { since: f64 = 0, frames: u32 = 0, animating: u32 = 0, hot: u32 = 0, frame_in: u32 = 0, build_ms: f64 = 0, raster_ms: f64 = 0, damaged: f64 = 0, buffer_ms: f64 = 0, copies: u32 = 0, rects: u32 = 0 } = .{};

pub const Surface = struct {
    gpa: std.mem.Allocator,
    window: *Window,
    text: text.TextSystem,
    ctx: Context,
    view: ui.View,
    instances: std.ArrayList(gpu.Instance) = .empty,
    /// What the buffer shows, to draw only what a frame changes.
    drawn: std.ArrayList(gpu.Instance) = .empty,
    /// The time spins and pulses were drawn at.
    drawn_time: f32 = 0,
    drawn_clear: types.Color = .{},
    drawn_glyph_resets: u64 = 0,
    drawn_picture_resets: u64 = 0,
    /// Kept between frames for `damage.diff`.
    seen: damage.Seen = .empty,
    /// The instances one damaged rectangle needs, and every instance's bounds.
    subset: std.ArrayList(gpu.Instance) = .empty,
    boxes: std.ArrayList(?[4]usize) = .empty,
    /// The buffer's pixels hold nothing worth keeping (new, or another's).
    stale: bool = true,
    size: types.Size = .{},
    scale: f32 = 1,
    last_frame_time: f64 = 0,
    start_time: f64,
    theme_override: ?Theme = null,
    theme_chosen: ?Theme = null,
    cursor: ctx_mod.Cursor = .arrow,
    /// The cursor-shape-v1 shape last set; 0 when it must be set again.
    shape: u32 = 0,
    /// The title bar drawn around the view, when the window decorates itself.
    chrome: chrome_mod.Chrome = undefined,
    csd: bool = false,
    /// The window was drawn with round corners.
    round: bool = false,
    /// The resize edges under the pointer.
    edges: chrome_mod.Edges = .{},
    in_frame: bool = false,
    /// A frame is wanted: it runs when the compositor is ready for one.
    wanted: bool = false,
    /// Another thread asked for a frame (the waker).
    woken: std.atomic.Value(bool) = .init(false),
    /// The input method shows a composition in the focused field.
    composing: bool = false,
    /// Where the caret was last told to the input method.
    ime_rect: ?[4]i32 = null,
    /// The last press, for double and triple clicks.
    last_press: f64 = 0,
    last_press_at: types.Point = .{},
    clicks: u32 = 0,

    pub fn create(window: *Window, view: ui.View, theme_override: ?Theme) !*Surface {
        const gpa = window.app.gpa;
        const self = try gpa.create(Surface);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .window = window,
            .text = .init(gpa),
            .ctx = undefined,
            .view = view,
            .theme_override = theme_override,
            .start_time = clock.now(),
        };
        self.chrome = .{ .inner = view };
        if (!window.app.flags.hidden) self.text.enablePersistence(window.app.options.name);
        self.ctx = .init(gpa, &self.text);
        // Threads (a sampler, a download) wake the window for a frame.
        self.ctx.waker = .{ .ctx = self, .wake = wakeFromThread };
        if (!debug_checked) {
            debug_checked = true;
            debug = std.c.getenv("NANOUI_WAYLAND_DEBUG") != null;
        }
        return self;
    }

    pub fn destroy(self: *Surface) void {
        self.forgetLater();
        self.instances.deinit(self.gpa);
        self.drawn.deinit(self.gpa);
        self.seen.deinit(self.gpa);
        self.subset.deinit(self.gpa);
        self.boxes.deinit(self.gpa);
        self.ctx.deinit();
        self.text.deinit();
        self.gpa.destroy(self);
    }

    fn wakeFromThread(ctx: *anyopaque) void {
        const self: *Surface = @ptrCast(@alignCast(ctx));
        self.woken.store(true, .release);
        loop.wake();
    }

    fn theme(self: *Surface) Theme {
        if (self.theme_override orelse self.theme_chosen) |t| return t;
        return if (@import("desktop.zig").isDark()) Theme.dark_theme else Theme.light;
    }

    /// A frame soon: now if the compositor is ready, else when it is.
    pub fn requestFrame(self: *Surface) void {
        self.wanted = true;
        self.window.frameWanted();
    }

    /// Builds, lays out and paints a frame into the window's buffer.
    pub fn frame(self: *Surface) void {
        if (self.in_frame or self.size.w <= 0 or self.size.h <= 0) return;
        self.wanted = false;
        const c = &self.ctx;
        const now = clock.now();
        const dt: f32 = if (self.last_frame_time > 0) @floatCast(@min(now - self.last_frame_time, 0.1)) else 1.0 / 60.0;
        self.last_frame_time = now;
        self.in_frame = true;
        c.reduced_motion = portal.settings().reduced_motion;
        const view = self.drawnView();
        var r = frame_mod.run(c, view, &self.text, &self.instances, self.size, self.scale, self.theme(), dt, now - self.start_time);
        if (!themes.sameChoice(self.theme_chosen, c.theme_chosen)) {
            self.theme_chosen = c.theme_chosen;
            r = frame_mod.run(c, view, &self.text, &self.instances, self.size, self.scale, self.theme(), dt, now - self.start_time);
        }
        self.in_frame = false;
        if (self.round) self.instances.append(self.gpa, self.chrome.outline()) catch {};
        const built = clock.now();
        if (self.window.frames) |*f| gpu_frames.present(self, f) else self.present();
        if (debug) {
            stats.build_ms += (built - now) * 1000;
            stats.raster_ms += (clock.now() - built) * 1000;
        }
        self.updateCursor();
        self.syncInputMethod();
        if (debug) {
            stats.frames += 1;
            if (c.animating) stats.animating += 1;
            if (r.hot_changed) stats.hot += 1;
            if (c.frame_in != null) stats.frame_in += 1;
            if (now - stats.since >= 5) {
                const f: f64 = @floatFromInt(@max(1, stats.frames));
                std.debug.print("wayland: {d} frames in 5 s ({d} animating, {d} hover, {d} timed); a frame: build {d:.1} ms, buffer {d:.1} ms, raster {d:.1} ms, {d:.0}% of the window in {d:.1} rects; {d} copies\n", .{ stats.frames, stats.animating, stats.hot, stats.frame_in, stats.build_ms / f, stats.buffer_ms / f, stats.raster_ms / f - stats.buffer_ms / f, stats.damaged / f * 100, @as(f64, @floatFromInt(stats.rects)) / f, stats.copies });
                stats = .{ .since = now };
            }
        }
        self.forgetLater();
        // A hidden window's next frame waits for the compositor to ask for it.
        switch (next_frame.after(c.animating or r.hot_changed, c.frame_in, c.time_driven, true)) {
            .beat => self.wanted = true,
            .later => |s| self.frameLater(s),
            .none => {},
        }
        if (!c.animating) self.last_frame_time = 0;
        // The view asked to close (Ctrl+Q): done once this round of events
        // is over, as the surface is still in use until then.
        if (c.close_request) {
            c.close_request = false;
            self.window.close_pending = true;
        }
    }

    /// The view asked for a frame in so long (`frameIn`).
    fn frameLater(self: *Surface, seconds: f32) void {
        _ = loop.later(@intFromFloat(@max(1, seconds * 1000)), self, laterCame);
    }

    /// A frame before then is in its place, or the window is gone.
    pub fn forgetLater(self: *Surface) void {
        loop.cancel(self, laterCame);
    }

    fn laterCame(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Surface = @ptrCast(@alignCast(ctx));
        self.requestFrame();
    }

    /// Draws what the frame changed into the window's buffer, and shows it.
    pub fn present(self: *Surface) void {
        const w: usize = @intFromFloat(@max(1, @round(self.size.w * self.scale)));
        const h: usize = @intFromFloat(@max(1, @round(self.size.h * self.scale)));
        const t_buf = clock.now();
        const copies_before = self.window.copies;
        const buf = self.window.buffer(w, h, self.ctx.theme.background.a >= 1 and !self.round) orelse return;
        if (debug) {
            stats.buffer_ms += (clock.now() - t_buf) * 1000;
            stats.copies += self.window.copies - copies_before;
        }
        if (buf.fresh) self.stale = true;
        const clear = self.ctx.theme.background;
        const time: f32 = @floatCast(self.ctx.time);
        raster.time = time;
        const pictures_reset = self.text.images.resets;
        const textures = self.ctx.textures.items;
        const gradients = self.ctx.gradients.items;
        const whole = self.stale or !std.meta.eql(clear, self.drawn_clear) or
            self.drawn_glyph_resets != self.text.atlas.resets or
            self.drawn_picture_resets != pictures_reset or
            textures.len > 0 or gradients.len > 0;
        self.boxes.clearRetainingCapacity();
        var rects: damage.Rects = .{};
        if (whole) rects.add(.{ 0, 0, w, h }) else rects = damage.diff(self.gpa, &self.seen, w, h, self.drawn.items, self.instances.items, self.scale, self.drawn_time, time);
        if (rects.len == 0) {
            self.window.release(buf);
            return;
        }
        // Most of the frame: one pass over it is cheaper than several.
        if (rects.total() * 10 > w * h * 7) {
            rects = .{};
            rects.add(.{ 0, 0, w, h });
        }
        var pictures = self.text.images.pictures();
        pictures.textures = textures;
        pictures.gradients = gradients;
        const out: gpu.Pixels = .{ .bytes = buf.bytes, .width = w, .height = h };
        if (rects.len == 1) {
            raster.drawRegion(out, self.instances.items, self.text.atlas.mask(), pictures, self.scale, clear, rects.items[0]);
            if (self.round) chrome_mod.round(out, self.scale, rects.items[0]);
        } else {
            // Small rectangles, each from only the instances over it, on this
            // thread: starting threads for them costs more than they save.
            const threads = raster.threads;
            raster.threads = 1;
            defer raster.threads = threads;
            for (rects.slice()) |d| {
                raster.drawRegion(out, self.over(out, d), self.text.atlas.mask(), pictures, self.scale, clear, d);
                if (self.round) chrome_mod.round(out, self.scale, d);
            }
        }
        if (debug) {
            stats.damaged += @as(f64, @floatFromInt(rects.total())) / @as(f64, @floatFromInt(w * h));
            stats.rects += @intCast(rects.len);
        }
        self.stale = false;
        self.drawn_time = time;
        self.drawn_clear = clear;
        self.drawn_glyph_resets = self.text.atlas.resets;
        self.drawn_picture_resets = pictures_reset;
        self.drawn.clearRetainingCapacity();
        self.drawn.appendSlice(self.gpa, self.instances.items) catch {
            self.stale = true;
        };
        self.window.present(buf, rects.slice());
    }

    /// The instances whose bounds meet `r`, in drawing order; all of them
    /// when the frame has layers (a group must keep its begin and end).
    fn over(self: *Surface, out: gpu.Pixels, r: [4]usize) []const gpu.Instance {
        const all = self.instances.items;
        if (self.boxes.items.len != all.len) {
            self.boxes.clearRetainingCapacity();
            self.boxes.ensureTotalCapacity(self.gpa, all.len) catch return all;
            for (all) |*i| {
                if (i.kind == gpu.Kind.layer_begin or i.kind == gpu.Kind.layer_end or i.kind == gpu.Kind.layer_composite) {
                    self.boxes.clearRetainingCapacity();
                    return all;
                }
                self.boxes.appendAssumeCapacity(raster.bounds(out, i, self.scale));
            }
        }
        self.subset.clearRetainingCapacity();
        for (all, self.boxes.items) |i, b| {
            const box = b orelse continue;
            if (box[0] < r[2] and r[0] < box[2] and box[1] < r[3] and r[1] < box[3]) self.subset.append(self.gpa, i) catch return all;
        }
        return self.subset.items;
    }

    /// The input method on while a field has the keys, told where its caret is.
    fn syncInputMethod(self: *Surface) void {
        const d = self.window.app.display_conn orelse return;
        const rect: ?[4]i32 = if (self.ctx.focused_text) |f| .{
            @intFromFloat(f.caret_rect.x),        @intFromFloat(f.caret_rect.y),
            @intFromFloat(@ceil(f.caret_rect.w)), @intFromFloat(@ceil(f.caret_rect.h)),
        } else null;
        if (std.meta.eql(rect, self.ime_rect) and (rect != null) == d.text_input_on) return;
        self.ime_rect = rect;
        d.textInputFor(self.window.wl_surface, rect);
    }

    /// What the input method sent: text to insert, and the composition now shown.
    pub fn composed(self: *Surface, commit: ?[]const u8, preedit: ?[]const u8, begin: i32, end: i32) void {
        var ops: [2]ctx_mod.TextOp = undefined;
        var n: usize = 0;
        if (commit) |t| if (t.len > 0) {
            ops[n] = .{ .insert = t };
            n += 1;
        };
        if (preedit) |t| {
            const len: i32 = @intCast(t.len);
            const b: usize = @intCast(std.math.clamp(begin, 0, len));
            const e: usize = @intCast(std.math.clamp(end, @as(i32, @intCast(b)), len));
            ops[n] = .{ .set_marked = .{ .text = t, .sel_start = b, .sel_len = e - b } };
            n += 1;
            self.composing = true;
        } else if (self.composing) {
            ops[n] = .unmark;
            n += 1;
            self.composing = false;
        }
        if (n == 0) return;
        self.ctx.input.ops = ops[0..n];
        self.frameNow();
        self.ctx.input.ops = &.{};
    }

    pub fn updateCursor(self: *Surface) void {
        const want: ctx_mod.Cursor = self.ctx.cursor orelse if (self.ctx.cursor_text) .text else if (self.ctx.cursor_hand) .hand else .arrow;
        self.cursor = want;
        const shape = if (self.edges.any()) chrome_mod.edgeShape(self.edges) else Window.shapeOf(want);
        if (shape == self.shape) return;
        self.shape = shape;
        self.window.setShape(shape);
    }

    fn drawnView(self: *Surface) ui.View {
        const w = self.window;
        if (self.round != w.floating()) {
            self.round = !self.round;
            self.stale = true;
        }
        if (!self.csd or w.full_screen) return self.view;
        var layout: gnome.Layout = portal.settings().buttons orelse .usual;
        if (!w.can_minimize) layout = layout.without(.minimize);
        if (!w.can_maximize or !w.resizable) layout = layout.without(.maximize);
        self.chrome.layout = layout;
        self.chrome.title = std.mem.sliceTo(&w.title, 0);
        self.chrome.size = self.size;
        self.chrome.maximized = w.maximized;
        self.chrome.active = w.active;
        return self.chrome.view();
    }

    fn chromeShown(self: *const Surface) bool {
        return self.csd and !self.window.full_screen;
    }

    pub fn useChrome(self: *Surface, on: bool) void {
        self.csd = on;
        self.stale = true;
        self.requestFrame();
    }

    /// The size or scale changed (a configure, a new preferred scale).
    pub fn resized(self: *Surface, size: types.Size, scale: f32) void {
        if (size.w == self.size.w and size.h == self.size.h and scale == self.scale) return;
        if (scale != self.scale) self.text.setScale(scale);
        self.size = size;
        self.scale = scale;
        self.stale = true;
        self.requestFrame();
    }

    pub fn setActive(self: *Surface, active: bool) void {
        self.ctx.input.window_active = active;
        self.requestFrame();
    }

    // --- pointer --------------------------------------------------------

    pub fn pointerAt(self: *Surface, x: f64, y: f64) void {
        self.ctx.input.mouse = .{ .x = @floatCast(x), .y = @floatCast(y) };
        if (self.chromeShown()) {
            const p = self.ctx.input.mouse;
            const w = self.window;
            self.chrome.outside = w.shadow.shown != null;
            self.chrome.edges = if (w.maximized or !w.resizable) .{} else w.edges;
            const edges: chrome_mod.Edges = if (self.ctx.input.down) .{} else self.chrome.edgesAt(p);
            const hover = if (!edges.any()) self.chrome.buttonAt(p) else null;
            if (edges.number() != self.edges.number()) {
                self.edges = edges;
                self.updateCursor();
            }
            if (hover != self.chrome.hover) {
                self.chrome.hover = hover;
                self.requestFrame();
            }
        }
        const before = self.ctx.hot;
        self.ctx.updateHot();
        if (self.ctx.input.down or self.ctx.hot != before or self.ctx.wants_moves) {
            self.requestFrame();
        } else if (self.ctx.pointerOverText() != self.ctx.cursor_text) {
            self.ctx.cursor_text = !self.ctx.cursor_text;
            self.updateCursor();
        }
    }

    pub fn pointerLeft(self: *Surface) void {
        self.ctx.input.mouse = .{ .x = -1e6, .y = -1e6 };
        self.edges = .{};
        self.chrome.pressed = null;
        if (self.chrome.hover != null) {
            self.chrome.hover = null;
            self.requestFrame();
        }
        if (self.ctx.hot != 0) {
            self.ctx.updateHot();
            self.requestFrame();
        }
    }

    pub fn button(self: *Surface, which: u32, pressed: bool, mods: xkb.Mods) void {
        const btn_left = 0x110;
        const btn_right = 0x111;
        self.setMods(mods);
        if (self.chromeShown() and self.chromeButton(which, pressed)) return;
        if (which == btn_right) {
            if (!pressed) return;
            self.ctx.updateHot();
            self.ctx.secondaryDown();
            self.requestFrame();
            return;
        }
        if (which != btn_left) return;
        if (!pressed) {
            self.ctx.updateHot();
            self.ctx.pointerUp();
            self.requestFrame();
            return;
        }
        const now = clock.now();
        const m = self.ctx.input.mouse;
        const near = @abs(m.x - self.last_press_at.x) < 5 and @abs(m.y - self.last_press_at.y) < 5;
        self.clicks = if (now - self.last_press < 0.4 and near) @min(self.clicks + 1, 3) else 1;
        self.last_press = now;
        self.last_press_at = m;
        self.ctx.input.click_count = self.clicks;
        self.ctx.updateHot();
        self.ctx.pointerDown();
        self.requestFrame();
    }

    /// A press or release the title bar or the window's edges take:
    /// true when the view is not to see it.
    fn chromeButton(self: *Surface, which: u32, pressed: bool) bool {
        const p = self.ctx.input.mouse;
        const w = self.window;
        if (which != 0x110) {
            if (!pressed or !self.chrome.inHeader(p) or self.chrome.buttonAt(p) != null) return false;
            switch (which) {
                0x111 => self.titleClick(.right_click),
                0x112 => self.titleClick(.middle_click),
                else => return false,
            }
            return true;
        }
        if (!pressed) {
            const b = self.chrome.pressed orelse return false;
            self.chrome.pressed = null;
            self.requestFrame();
            if (self.chrome.buttonAt(p) == b) switch (b) {
                .minimize => w.minimize(),
                .maximize => w.zoom(),
                .close => w.requestClose(),
            };
            return true;
        }
        if (self.edges.any()) {
            w.startResize(self.edges.number());
            return true;
        }
        if (!self.chrome.inHeader(p)) return false;
        if (self.chrome.buttonAt(p)) |b| {
            self.chrome.pressed = b;
            self.requestFrame();
            return true;
        }
        const now = clock.now();
        const twice = now - self.last_press < 0.4 and @abs(p.x - self.last_press_at.x) < 5 and @abs(p.y - self.last_press_at.y) < 5;
        self.last_press = if (twice) 0 else now;
        self.last_press_at = p;
        if (twice) self.titleClick(.double_click) else w.startMove();
        return true;
    }

    /// What the person set GNOME to do for a click on a title bar: Mutter
    /// does it, or as much of it as another compositor can be asked for.
    fn titleClick(self: *Surface, gesture: gnome.gtk_shell.Gesture) void {
        const w = self.window;
        if (w.titleGesture(gesture)) return;
        const s = portal.settings();
        const action = switch (gesture) {
            .double_click => s.double_click,
            .right_click => s.right_click,
            .middle_click => s.middle_click,
        };
        switch (action.simplest()) {
            .none => {},
            .maximize => if (w.resizable) w.zoom(),
            .minimize => w.minimize(),
            .menu => w.windowMenu(self.ctx.input.mouse.x, self.ctx.input.mouse.y),
        }
    }

    pub fn scroll(self: *Surface, s: @import("scroll.zig").Scroll) void {
        if (s.apply(&self.ctx)) self.requestFrame();
    }

    fn setMods(self: *Surface, mods: xkb.Mods) void {
        self.ctx.input.shift = mods.shift;
        self.ctx.input.ctrl = mods.ctrl;
        self.ctx.input.alt = mods.alt;
        self.ctx.input.cmd = false;
    }

    // --- keys -----------------------------------------------------------

    /// A key pressed (or repeating): shortcuts to the app's accelerators,
    /// then edits in a focused field, then the view; text to the view.
    /// Frames run at once: each key is its own input.
    pub fn key(self: *Surface, p: xkb.Press, mods: xkb.Mods) void {
        const in = &self.ctx.input;
        self.setMods(mods);
        const k = keyOf(p.sym);
        const special: ?u21 = if (k) |kk| switch (kk) {
            .up => ui.Shortcut.up,
            .down => ui.Shortcut.down,
            .left => ui.Shortcut.left,
            .right => ui.Shortcut.right,
            .tab => ui.Shortcut.tab,
            .escape => ui.Shortcut.escape,
            .enter => ui.Shortcut.enter,
            else => null,
        } else null;
        const cp: u21 = keysymChar(p.sym);
        const base: u21 = special orelse if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
        if (base != 0 and (mods.ctrl or mods.alt or (special != null and (base == ui.Shortcut.up or base == ui.Shortcut.down or base == ui.Shortcut.tab or base == ui.Shortcut.escape)))) {
            const sc: ui.Shortcut = .{ .key = base, .ctrl = mods.ctrl, .alt = mods.alt, .shift = mods.shift };
            if (self.window.app.accelerator(sc)) return;
            if (mods.ctrl and self.ctx.focused_text != null and self.editShortcut(base)) return;
            self.ctx.shortcut_taken = false;
            in.shortcut = sc;
            self.frameNow();
            in.shortcut = null;
            if (self.ctx.shortcut_taken) return;
        }
        if (k) |kk| {
            in.key = kk;
            self.frameNow();
            return;
        }
        if (mods.ctrl or p.text.len == 0) return;
        in.chars = p.text;
        self.frameNow();
    }

    /// Runs a frame for an input that lasts one frame (a key, a shortcut).
    fn frameNow(self: *Surface) void {
        self.frame();
    }

    /// Ctrl+C, X, V and A in a text field.
    fn editShortcut(self: *Surface, k: u21) bool {
        const op: ctx_mod.TextOp = switch (k) {
            'c' => .{ .command = .copy },
            'x' => .{ .command = .cut },
            'a' => .{ .command = .select_all },
            'v' => {
                const pasted = @import("desktop.zig").clipboard.readText(self.gpa) catch return true;
                const t = pasted orelse return false;
                defer self.gpa.free(t);
                for (t) |*ch| if (ch.* == '\n' or ch.* == '\r') {
                    ch.* = ' ';
                };
                var ops = [1]ctx_mod.TextOp{.{ .insert = t }};
                self.ctx.input.ops = &ops;
                self.frameNow();
                self.ctx.input.ops = &.{};
                return true;
            },
            else => return false,
        };
        var ops = [1]ctx_mod.TextOp{op};
        self.ctx.input.ops = &ops;
        self.frameNow();
        self.ctx.input.ops = &.{};
        return true;
    }
};

/// Keysyms of the keys that are not text (XKB's values, which GDK's are).
pub fn keyOf(sym: u32) ?ctx_mod.Key {
    return switch (sym) {
        0xff08 => .backspace,
        0xffff => .delete,
        0xff51 => .left,
        0xff52 => .up,
        0xff53 => .right,
        0xff54 => .down,
        0xff50 => .home,
        0xff57 => .end,
        0xff0d, 0xff8d => .enter,
        0xff09, 0xfe20 => .tab,
        0xff1b => .escape,
        0xff55 => .page_up,
        0xff56 => .page_down,
        0xffbe...0xffc9 => @fromBackingInt(@intCast(@backingInt(ctx_mod.Key.f1) + (sym - 0xffbe))),
        else => null,
    };
}

/// The character a keysym stands for: Latin-1 keysyms are their code
/// points, and keysyms from 0x1000000 are Unicode code points plus that.
fn keysymChar(sym: u32) u21 {
    if (sym >= 0x20 and sym <= 0xff) return @intCast(sym);
    if (sym >= 0x1000100 and sym <= 0x110ffff) return @intCast(sym - 0x1000000);
    return 0;
}

test "keysyms name the keys that aren't text, and letters stay letters" {
    try std.testing.expectEqual(ctx_mod.Key.enter, keyOf(0xff0d).?);
    try std.testing.expectEqual(ctx_mod.Key.f1, keyOf(0xffbe).?);
    try std.testing.expectEqual(@as(?ctx_mod.Key, null), keyOf('a'));
    try std.testing.expectEqual(@as(u21, 'q'), keysymChar('q'));
    try std.testing.expectEqual(@as(u21, 0x20ac), keysymChar(0x10020ac)); // €
}
