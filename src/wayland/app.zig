//! A nanoui app on Wayland without GTK: one connection to the compositor,
//! made when the first window opens (snapshots and other headless runs
//! never make it), and one event loop (`loop.zig`).
const std = @import("std");
const ui = @import("../ui/ui.zig");
const dev = @import("../dev.zig");
const menu_mod = @import("../menu_accel.zig");
const tray_mod = @import("../tray_none.zig");
const loop = @import("loop.zig");
const disp = @import("display.zig");
const Display = disp.Display;
const window_mod = @import("window.zig");
const Window = window_mod.Window;

pub const Options = struct {
    name: []const u8 = "nanoui",
    quit_on_last_window_closed: bool = true,
    ctx: ?*anyopaque = null,
    on_open_urls: ?*const fn (ctx: ?*anyopaque, urls: []const []const u8) void = null,
    on_reopen: ?*const fn (ctx: ?*anyopaque) void = null,
    activation: enum { regular, accessory } = .regular,
    dock_menu: ?[]const menu_mod.MenuItem = null,
    should_terminate: ?*const fn (ctx: ?*anyopaque) bool = null,
    on_terminate: ?*const fn (ctx: ?*anyopaque) void = null,
    on_continue_activity: ?*const fn (ctx: ?*anyopaque, url: []const u8) void = null,
    on_active: ?*const fn (ctx: ?*anyopaque, active: bool) void = null,
    /// A `.settings` item of the menu (`setMenu`) calls it when its
    /// accelerator is pressed.
    on_settings: ?*const fn (ctx: ?*anyopaque) void = null,
};

/// The process's one app, for the desktop module (clipboard, focus).
pub var current: ?*App = null;

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    windows: std.ArrayList(*Window) = .empty,
    main_menu: ?*menu_mod.Menu = null,
    flags: dev.Flags = .{},
    headless: bool = false,
    running: bool = false,
    stopping: bool = false,
    display_conn: ?*Display = null,
    /// Windows closed during a round of events, freed when it is over.
    closed: std.ArrayList(*Window) = .empty,

    pub fn create(init: anytype, options: Options) !*App {
        return createImpl(init, options);
    }

    pub fn createImpl(init: std.process.Init, options: Options) !*App {
        const gpa = init.gpa;
        const self = try gpa.create(App);
        errdefer gpa.destroy(self);
        const flags = try dev.Flags.parse(init);
        self.* = .{
            .gpa = gpa,
            .io = init.io,
            .options = options,
            .flags = flags,
            .headless = flags.snapshot != null or flags.generate_dir != null,
        };
        if (!self.headless and !flags.hidden) if (@import("desktop.zig").path(gpa, .data, options.name)) |dir| {
            defer gpa.free(dir);
            @import("../basics/kv.zig").attach(init.io, dir);
        } else |_| {};
        try loop.start();
        current = self;
        @import("portal.zig").on_change = schemeChanged;
        return self;
    }

    /// The desktop went dark or light: every window that follows it draws again.
    fn schemeChanged() void {
        const self = current orelse return;
        for (self.windows.items) |w| if (w.surface) |s| s.requestFrame();
    }

    pub fn wantLayerShell() void {}

    /// The connection, made the first time a window needs it.
    pub fn display(self: *App) !*Display {
        if (self.display_conn) |d| return d;
        const d = Display.connect(self.gpa, Env{}) catch |e| {
            if (e == error.NoDisplay or e == error.ConnectFailed)
                std.log.err("no Wayland session to open a window in (WAYLAND_DISPLAY). This build draws on Wayland only; one built with -Dwayland=false opens through GTK, on X11 too.", .{});
            return e;
        };
        d.seat_cb = .{
            .ctx = self,
            .pointer_focus = pointerFocus,
            .pointer_motion = pointerMotion,
            .pointer_button = pointerButton,
            .pointer_scroll = pointerScroll,
            .keyboard_focus = keyboardFocus,
            .key = keyEvent,
            .composed = composed,
            .drag = dragged,
            .drop = dropped,
        };
        _ = loop.watch(&d.source);
        self.display_conn = d;
        return d;
    }

    pub fn destroy(self: *App) void {
        for (self.windows.items) |w| {
            if (w.surface) |s| s.destroy();
            self.gpa.destroy(w);
        }
        self.windows.deinit(self.gpa);
        for (self.closed.items) |w| self.gpa.destroy(w);
        self.closed.deinit(self.gpa);
        if (self.main_menu) |m| m.destroy();
        if (self.display_conn) |d| {
            loop.unwatch(&d.source);
            d.deinit();
        }
        if (current == self) current = null;
        self.gpa.destroy(self);
    }

    pub fn newWindow(self: *App, options: window_mod.Options) !*Window {
        return self.newWindowImpl(options);
    }

    pub fn newWindowImpl(self: *App, options: window_mod.Options) !*Window {
        const w = try Window.create(self, options);
        errdefer w.close();
        try self.windows.append(self.gpa, w);
        return w;
    }

    pub fn removeWindow(self: *App, w: *Window) void {
        for (self.windows.items, 0..) |item, i| if (item == w) {
            _ = self.windows.orderedRemove(i);
            if (self.display_conn) |d| d.drops.forget(d, w.wl_surface);
            if (w.surface) |s| s.destroy();
            w.surface = null;
            // Freed by `destroy`'s caller at the end, never mid-event.
            self.closed.append(self.gpa, w) catch {};
            break;
        };
        if (self.windows.items.len == 0 and self.options.quit_on_last_window_closed and self.running) self.quit();
    }

    pub fn run(self: *App) !void {
        return self.runImpl();
    }

    pub fn runImpl(self: *App) !void {
        if (self.flags.snapshot) |path| return dev.snapshot(self, path);
        if (self.stopping) return;
        self.running = true;
        defer self.running = false;
        while (!self.stopping) {
            loop.runOnce(null, -1);
            self.takeFrames();
        }
        for (self.closed.items) |w| self.gpa.destroy(w);
        self.closed.clearRetainingCapacity();
        if (self.options.on_terminate) |f| f(self.options.ctx);
    }

    /// After each round of events: the frames windows asked for, one each.
    fn takeFrames(self: *App) void {
        var i: usize = 0;
        while (i < self.windows.items.len) {
            const w = self.windows.items[i];
            if (w.close_pending) {
                w.close_pending = false;
                w.requestClose();
                if (i < self.windows.items.len and self.windows.items[i] == w) i += 1;
                continue;
            }
            i += 1;
        }
        for (self.windows.items) |w| {
            if (w.surface) |s| if (s.woken.swap(false, .acq_rel)) {
                // A thread's news is drawn now; the frame the view asked for
                // later is this one (the view asks again as it draws).
                s.wanted = true;
                s.forgetLater();
            };
            w.takeFrame();
        }
        if (self.display_conn) |d| d.flush();
    }

    /// A window wants a frame: it is taken once the events in hand are read.
    pub fn framesDue(_: *App) void {}

    // Pages need WebKitGTK, which this backend doesn't load.
    pub fn bind(_: *App, _: anytype) !void {
        return error.PagesUnsupported;
    }

    pub fn registerEvent(_: *App, comptime _: type) !void {
        return error.PagesUnsupported;
    }

    pub fn clientJs(_: *App) ![]const u8 {
        return error.PagesUnsupported;
    }

    pub fn clientDts(_: *App, _: std.mem.Allocator) ![]u8 {
        return error.PagesUnsupported;
    }

    pub const GlobalShortcut = struct { id: u32 };
    pub const GlobalShortcutCallback = @import("../linux/global_shortcuts_model.zig").Callback;

    pub fn registerGlobalShortcut(_: *App, _: ui.Shortcut, _: GlobalShortcutCallback) !GlobalShortcut {
        return error.GlobalShortcutsUnavailable;
    }

    pub fn unregisterGlobalShortcut(_: *App, _: GlobalShortcut) !void {}

    pub fn quit(self: *App) void {
        if (self.stopping) return;
        if (self.options.should_terminate) |f| if (!f(self.options.ctx)) return;
        self.stopping = true;
        loop.wake();
    }

    pub fn onMain(ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) bool {
        return loop.onMain(ctx, func);
    }

    pub fn after(ms: u64, ctx: ?*anyopaque, func: *const fn (?*anyopaque) callconv(.c) void) void {
        _ = loop.later(ms, ctx, func);
    }

    pub fn onNewWindow(_: *App, _: *anyopaque, _: *const fn (ctx: *anyopaque, app: *App) void) void {}
    pub fn onOpenFiles(_: *App, _: *anyopaque, _: *const fn (ctx: *anyopaque, paths: []const []const u8) void) void {}

    pub fn setMenu(self: *App, template: []const menu_mod.MenuItem) !void {
        const m = try menu_mod.Menu.create(self.gpa, template);
        if (self.main_menu) |old| old.destroy();
        self.main_menu = m;
    }

    pub fn menuItem(self: *App, id: []const u8) ?*menu_mod.Item {
        const m = self.main_menu orelse return null;
        return m.item(id);
    }

    pub fn newTray(_: *App, _: tray_mod.Options) !*tray_mod.Tray {
        return error.TrayUnsupported;
    }

    /// A key combination a menu item answers to: it runs, and is taken.
    pub fn accelerator(self: *App, sc: ui.Shortcut) bool {
        const m = self.main_menu orelse return false;
        const it = m.match(sc) orelse return false;
        if (it.role) |role| switch (role) {
            .quit => {
                self.quit();
                return true;
            },
            .close => {
                if (self.windows.items.len > 0) self.windows.items[0].close();
                return true;
            },
            // The app's settings, unless the item has a click of its own.
            .settings => if (it.click == null) {
                const f = self.options.on_settings orelse return false;
                f(self.options.ctx);
                return true;
            },
            .copy, .cut, .paste, .select_all, .undo, .redo, .delete => return false,
            else => {},
        };
        menu_mod.Menu.activate(it);
        return true;
    }

    // --- the seat, routed to the window it is on --------------------------

    fn windowOf(self: *App, surface: u32) ?*Window {
        for (self.windows.items) |w| if (w.wl_surface == surface) return w;
        return null;
    }

    /// The window whose shadow `surface` is.
    fn shadowOf(self: *App, surface: u32) ?*Window {
        for (self.windows.items) |w| if (surface != 0 and w.shadow.surface == surface) return w;
        return null;
    }

    fn of(ctx: *anyopaque) *App {
        return @ptrCast(@alignCast(ctx));
    }

    var pointer_window: ?*Window = null;
    /// How far the surface the pointer is on starts before its window.
    var pointer_off: f64 = 0;
    var keyboard_window: ?*Window = null;

    fn pointerFocus(ctx: *anyopaque, surface: ?u32, _: u32, x: f64, y: f64) void {
        const self = of(ctx);
        if (surface) |id| {
            pointer_window = self.windowOf(id);
            pointer_off = 0;
            if (pointer_window == null) {
                pointer_window = self.shadowOf(id);
                pointer_off = @import("shadow.zig").margin;
            }
            const w = pointer_window orelse return;
            if (w.surface) |s| s.pointerAt(x - pointer_off, y - pointer_off);
            // The cursor is the window's to set again on entering.
            if (w.surface) |s| {
                s.shape = 0;
                s.updateCursor();
            }
        } else {
            if (pointer_window) |w| if (w.surface) |s| s.pointerLeft();
            pointer_window = null;
        }
    }

    fn pointerMotion(_: *anyopaque, x: f64, y: f64) void {
        const w = pointer_window orelse return;
        if (w.surface) |s| s.pointerAt(x - pointer_off, y - pointer_off);
    }

    fn pointerButton(_: *anyopaque, button: u32, pressed: bool, _: u32) void {
        const w = pointer_window orelse return;
        if (w.surface) |s| s.button(button, pressed, mods(w));
    }

    fn pointerScroll(_: *anyopaque, scroll: @import("scroll.zig").Scroll) void {
        const w = pointer_window orelse return;
        if (w.surface) |s| s.scroll(scroll);
    }

    fn keyboardFocus(ctx: *anyopaque, surface: ?u32) void {
        const self = of(ctx);
        keyboard_window = if (surface) |id| self.windowOf(id) else null;
    }

    fn keyEvent(_: *anyopaque, p: @import("xkb.zig").Press, m: @import("xkb.zig").Mods, _: bool) void {
        const w = keyboard_window orelse return;
        if (w.surface) |s| s.key(p, m);
    }

    fn composed(_: *anyopaque, commit: ?[]const u8, preedit: ?[]const u8, begin: i32, end: i32) void {
        const w = keyboard_window orelse return;
        if (w.surface) |s| s.composed(commit, preedit, begin, end);
    }

    fn dragged(ctx: *anyopaque, surface: u32, at: ?ui.Point) bool {
        const w = of(ctx).windowOf(surface) orelse return false;
        const s = w.surface orelse return false;
        const entered = s.ctx.input.drag_over == null;
        s.ctx.input.drag_over = at;
        // The view may show where to drop only once a drag is there.
        if (entered and at != null) s.frame() else s.requestFrame();
        return at != null and !s.in_frame and s.ctx.acceptsDropAt(at.?);
    }

    fn dropped(ctx: *anyopaque, surface: u32, at: ui.Point, urls: []const []const u8) void {
        const w = of(ctx).windowOf(surface) orelse return;
        const s = w.surface orelse return;
        s.ctx.input.drop = .{ .point = at, .urls = urls };
        s.frame();
        s.ctx.input.drop = null;
    }

    fn mods(w: *Window) @import("xkb.zig").Mods {
        const d = w.app.display_conn orelse return .{};
        return if (d.keys) |*k| k.mods() else .{};
    }
};

/// The environment the connection reads (WAYLAND_DISPLAY and the like).
const Env = struct {
    pub fn get(_: Env, name: []const u8) ?[]const u8 {
        var buf: [64]u8 = undefined;
        if (name.len >= buf.len) return null;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        const v = std.c.getenv(@ptrCast(&buf)) orelse return null;
        return std.mem.span(v);
    }
};

/// An app with a window but no display: its frames are built, and shown nowhere.
const Tried = struct {
    app: *App,
    window: *Window,

    const id = 9;

    fn init(view: ui.View) !Tried {
        const gpa = std.testing.allocator;
        const app = try gpa.create(App);
        app.* = .{ .gpa = gpa, .io = std.testing.io, .options = .{}, .flags = .{ .hidden = true }, .headless = true };
        errdefer app.destroy();
        const w = try app.newWindow(.{ .title = "", .width = 100, .height = 100, .content = .{ .view = view } });
        w.wl_surface = id;
        w.surface = try .create(w, view, null);
        w.surface.?.resized(.{ .w = 100, .h = 100 }, 1);
        return .{ .app = app, .window = w };
    }
};

test "a window closed before the frame it asked for is not drawn again" {
    const View = struct {
        frames: u32 = 0,

        fn draw(v: *@This(), c: *ui.Context) void {
            v.frames += 1;
            c.frameIn(0.01);
        }
    };
    try loop.start();
    var view: View = .{};
    const x: Tried = try .init(.init(&view, View.draw));
    defer x.app.destroy();
    x.window.surface.?.frame();
    x.window.close();
    loop.runFor(0.05);
    try std.testing.expectEqual(1, view.frames);
}

test "files reach the box they are dropped on, which may only show once they are dragged there" {
    const View = struct {
        got: usize = 0,

        fn draw(v: *@This(), c: *ui.Context) void {
            if (c.input.drag_over == null and c.input.drop == null) return;
            const box = ui.div(c).size(50, 50);
            defer box.end();
            c.acceptDrop(box.index);
            if (c.dropAt(box.index)) |drop| v.got += drop.urls.len;
        }
    };
    var view: View = .{};
    const x: Tried = try .init(.init(&view, View.draw));
    defer x.app.destroy();
    x.window.surface.?.frame();
    try std.testing.expect(App.dragged(x.app, Tried.id, .{ .x = 20, .y = 20 }));
    try std.testing.expect(!App.dragged(x.app, Tried.id, .{ .x = 80, .y = 80 }));
    try std.testing.expect(!App.dragged(x.app, Tried.id + 1, .{ .x = 20, .y = 20 }));
    try std.testing.expect(!App.dragged(x.app, Tried.id, null));
    try std.testing.expectEqual(null, x.window.surface.?.ctx.input.drag_over);
    App.dropped(x.app, Tried.id, .{ .x = 80, .y = 80 }, &.{"file:///v/1.mkv"});
    try std.testing.expectEqual(0, view.got);
    App.dropped(x.app, Tried.id, .{ .x = 20, .y = 20 }, &.{ "file:///v/1.mkv", "file:///v/2.mkv" });
    try std.testing.expectEqual(2, view.got);
}
