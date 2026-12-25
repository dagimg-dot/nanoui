//! What wheels and touchpads scroll: wl_pointer's events, gathered into one
//! scroll for each of its frames, and what a scroll does to a view.
const std = @import("std");
const ui = @import("../ui/ui.zig");
const wire = @import("wire.zig");

/// One pointer frame's scroll. Down and to the right are more.
pub const Scroll = struct {
    /// The vertical axis comes first, as in the protocol.
    points: [2]f64 = .{ 0, 0 },
    /// A wheel's notches, down.
    lines: ?f64 = null,
    /// Where the fingers on a touchpad are; `none` for a wheel.
    phase: ui.ScrollPhase = .none,
    /// The desktop scrolls against the fingers.
    inverted: bool = false,

    /// To the box that scrolls under the pointer, or else to a view that
    /// takes the wheel, which is told of the fingers too. Sideways reaches
    /// the view either way, as on the Mac. Whether there is something to draw.
    pub fn apply(s: Scroll, c: *ui.Context) bool {
        const in = &c.input;
        const down: f32 = @floatCast(if (s.lines) |lines| lines * 48 else s.points[0]);
        // Several may come before a frame is drawn: none is lost.
        in.scroll.x -= @floatCast(s.points[1]);
        if (c.applyScroll(-down)) {
            c.updateHot();
            return true;
        }
        if (!c.wants_wheel and !c.wheelAt()) return s.points[1] != 0;
        in.scroll.y -= down;
        in.scroll_inverted = s.inverted;
        // The view is to see a gesture's start and its end, whatever is between.
        if (in.scroll_phase == .none or s.phase == .ended) in.scroll_phase = s.phase;
        return true;
    }
};

pub const Gatherer = struct {
    next: Scroll = .{},
    /// What scrolls is a touchpad's fingers, or a trackpoint.
    slides: bool = false,
    stopped: [2]bool = .{ false, false },
    /// The axes the fingers have moved on since they touched.
    moving: [2]bool = .{ false, false },

    /// An event of wl_pointer's. What it says to scroll now, if anything.
    pub fn event(g: *Gatherer, e: wire.Event, seat_version: u32) ?Scroll {
        var r = e.reader();
        switch (e.opcode) {
            // leave, and motion: the pointer rests while two fingers scroll,
            // so they lifted, should the compositor not have said it.
            1, 2 => if (g.touching()) {
                g.moving = .{ false, false };
                return .{ .phase = .ended };
            },
            4 => { // axis
                _ = r.uint();
                const axis = r.uint();
                if (axis < 2) g.next.points[axis] += r.fixed();
                // Seats before v5 send no frames: each event is its own.
                if (seat_version < 5) return g.take();
            },
            5 => return g.take(), // frame
            6 => g.slides = switch (r.uint()) { // axis_source: finger, continuous
                1, 2 => true,
                else => false,
            },
            7 => { // axis_stop
                _ = r.uint();
                const axis = r.uint();
                if (axis < 2) g.stopped[axis] = true;
            },
            // axis_discrete, which seats before v8 have in place of the next
            8 => if (r.uint() == 0) g.turn(@floatFromInt(r.int())),
            9 => if (r.uint() == 0) g.turn(@as(f64, @floatFromInt(r.int())) / 120), // axis_value120
            10 => { // axis_relative_direction
                _ = r.uint();
                g.next.inverted = r.uint() == 1;
            },
            else => {},
        }
        return null;
    }

    fn turn(g: *Gatherer, lines: f64) void {
        g.next.lines = (g.next.lines orelse 0) + lines;
    }

    fn touching(g: *const Gatherer) bool {
        return g.moving[0] or g.moving[1];
    }

    fn take(g: *Gatherer) ?Scroll {
        var s = g.next;
        // With notches it is a wheel, whatever a remote desktop says it is.
        if (g.slides and s.lines == null) {
            const touched = g.touching();
            for (&g.moving, s.points, g.stopped) |*moving, points, stopped| moving.* = (moving.* or points != 0) and !stopped;
            s.phase = if (g.touching()) (if (touched) .changed else .began) else if (touched) .ended else .none;
        }
        g.* = .{ .moving = g.moving };
        return if (s.phase != .none or s.lines != null or s.points[0] != 0 or s.points[1] != 0) s else null;
    }
};

/// The top reads the scrolling itself, a list is under it, and then nothing.
const Thirds = struct {
    scrolled: ui.Point = .{},
    phase: ui.ScrollPhase = .none,
    inverted: bool = false,
    list: u64 = 0,

    fn view(h: *Thirds, c: *ui.Context) void {
        h.scrolled = c.input.scroll;
        h.phase = c.input.scroll_phase;
        h.inverted = c.input.scroll_inverted;
        const all = ui.div(c).column().sizeFull();
        defer all.end();
        ui.key(c, "reads");
        ui.div(c).wFull().h(100).wheel().end();
        ui.key(c, "list");
        const list = ui.div(c).column().wFull().h(100).scrollY();
        defer list.end();
        h.list = c.node(list.index).id;
        ui.div(c).wFull().h(1000).end();
    }
};

const Tried = struct {
    view: Thirds = .{},
    draws: bool = false,
    t: ui.Tester = undefined,
    g: Gatherer = .{},
    seat: u32 = 9,

    const vertical = 0;
    const horizontal = 1;
    const wheel = 0;
    const finger = 1;
    const continuous = 2;

    fn init(x: *Tried, y: f32) !void {
        try x.t.init(std.testing.allocator, .init(&x.view, Thirds.view), .{ .width = 200, .height = 300, .scale = 1 });
        x.t.settle(0.1);
        x.t.moveTo(100, y);
        x.t.frame();
    }

    fn send(x: *Tried, opcode: u16, args: anytype) void {
        var body: [args.len]u32 = undefined;
        inline for (args, &body) |arg, *to| to.* = @bitCast(@as(i32, arg));
        if (x.g.event(.{ .object = 0, .opcode = opcode, .body = std.mem.sliceAsBytes(&body) }, x.seat)) |s| x.draws = s.apply(&x.t.ctx);
    }

    /// Fingers go so far on a desktop that scrolls against them, as most do.
    fn slide(x: *Tried, right: i32, down: i32) void {
        x.send(6, .{finger});
        for ([_]i32{ horizontal, vertical }, [_]i32{ right, down }) |axis, points| if (points != 0) {
            x.send(10, .{ axis, 1 });
            x.send(4, .{ 0, axis, -points * 256 });
        };
        x.send(5, .{});
    }

    fn stop(x: *Tried, axis: i32) void {
        x.send(6, .{finger});
        x.send(7, .{ 0, axis });
        x.send(5, .{});
    }

    fn offset(x: *Tried) f32 {
        return x.t.ctx.scroll.get(x.view.list) orelse 0;
    }

    fn expectSeen(x: *Tried, phase: ui.ScrollPhase, right: f32, up: f32) !void {
        x.t.frame();
        try std.testing.expectEqual(phase, x.view.phase);
        try std.testing.expectEqual(ui.Point{ .x = right, .y = up }, x.view.scrolled);
    }
};

test "a view that takes the wheel sees fingers touch, go both ways, and lift" {
    var x: Tried = .{};
    try x.init(50);
    defer x.t.deinit();
    // Two before a frame is drawn: neither is lost.
    x.slide(3, 0);
    x.slide(4, -2);
    try x.expectSeen(.began, 7, -2);
    try std.testing.expect(x.view.inverted);
    x.slide(0, -5);
    try x.expectSeen(.changed, 0, -5);
    // One way stops, and the fingers go on the other.
    x.stop(Tried.horizontal);
    try x.expectSeen(.changed, 0, 0);
    x.slide(0, 6);
    x.stop(Tried.vertical);
    try x.expectSeen(.ended, 0, 6);
    try x.expectSeen(.none, 0, 0);
    try std.testing.expectEqual(0, x.offset());
}

test "the pointer moving or leaving says the fingers lifted" {
    var x: Tried = .{};
    try x.init(50);
    defer x.t.deinit();
    x.slide(9, 0);
    try x.expectSeen(.began, 9, 0);
    x.send(2, .{ 0, 100 * 256, 50 * 256 });
    try x.expectSeen(.ended, 0, 0);
    x.slide(9, 0);
    try x.expectSeen(.began, 9, 0);
    x.send(1, .{ 1, 7 });
    try x.expectSeen(.ended, 0, 0);
    // Said once.
    x.send(2, .{ 0, 100 * 256, 50 * 256 });
    try x.expectSeen(.none, 0, 0);
}

test "a list scrolls under fingers, and the view isn't told of them" {
    var x: Tried = .{};
    try x.init(150);
    defer x.t.deinit();
    x.slide(0, -30);
    try x.expectSeen(.none, 0, 0);
    try std.testing.expectEqual(30, x.offset());
    x.stop(Tried.vertical);
    try x.expectSeen(.none, 0, 0);
}

test "over what doesn't scroll only sideways is worth a frame" {
    var x: Tried = .{};
    try x.init(250);
    defer x.t.deinit();
    x.slide(0, -30);
    try std.testing.expect(!x.draws);
    x.slide(8, 0);
    try std.testing.expect(x.draws);
    try x.expectSeen(.none, 8, 0);
    try std.testing.expectEqual(0, x.offset());
}

test "a wheel turns lines, over a list and over a view that takes it" {
    for ([_]f32{ 50, 150 }, [_]f32{ -96, 0 }, [_]f32{ 0, 96 }) |y, read, scrolled| {
        var x: Tried = .{};
        try x.init(y);
        defer x.t.deinit();
        // Two before a frame is drawn, as when it is spun. The second comes
        // from another computer.
        for ([_]i32{ Tried.wheel, Tried.continuous }) |source| {
            x.send(6, .{source});
            x.send(9, .{ Tried.vertical, 120 });
            x.send(4, .{ 0, Tried.vertical, 15 * 256 });
            x.send(5, .{});
        }
        try x.expectSeen(.none, 0, read);
        try std.testing.expectEqual(scrolled, x.offset());
    }
}

test "a seat without frames scrolls with each event" {
    var x: Tried = .{ .seat = 4 };
    try x.init(150);
    defer x.t.deinit();
    x.send(4, .{ 0, Tried.vertical, 15 * 256 });
    x.send(4, .{ 0, Tried.vertical, 15 * 256 });
    try std.testing.expectEqual(30, x.offset());
}
