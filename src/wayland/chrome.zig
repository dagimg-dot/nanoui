//! A title bar the window draws itself, where the compositor draws none:
//! GNOME's Mutter has no xdg-decoration, and a compositor may also answer
//! it with client-side decorations. It is GNOME's own (its sizes, rules and
//! settings are the `gnome` package's; the shadow is in `shadow.zig`) in the
//! colors of the view's theme. Everything the compositor can do is still
//! asked of it (`xdg_toplevel.move`, `resize`, `gtk_surface1.titlebar_gesture`):
//! the window only says where.
const std = @import("std");
const gnome = @import("gnome");
const ui = @import("../ui/ui.zig");
const types = @import("../ui/types.zig");
const gpu = @import("../ui/gpu.zig");

const bar = gnome.titlebar;
pub const height = bar.height;
pub const Button = gnome.Button;
pub const Edges = bar.Edges;

pub const Chrome = struct {
    inner: ui.View,
    title: []const u8 = "",
    layout: gnome.Layout = .usual,
    hover: ?Button = null,
    /// The button a press began on.
    pressed: ?Button = null,
    maximized: bool = false,
    /// The edges that move.
    edges: Edges = .all,
    /// The shadow takes the presses that resize, outside the window.
    outside: bool = false,
    active: bool = true,
    size: types.Size = .{},
    /// The view's colors, which it may choose as it builds, after the bar.
    theme: ?ui.Theme = null,

    pub fn view(self: *Chrome) ui.View {
        return .init(self, build);
    }

    fn build(self: *Chrome, c: *ui.Context) void {
        const t = self.theme orelse c.theme;
        const root = ui.div(c).column().wFull().hFull().bg(t.background);
        defer root.end();

        {
            const header = ui.div(c).row().wFull().h(height - 1).itemsCenter().px(bar.pad).bg(t.surface);
            defer header.end();
            // As wide as each other, so the title is in the window's middle.
            const side = @max(self.layout.left.width(), self.layout.right.width());
            const color = if (self.active) t.text else t.text.alpha(bar.backdrop_opacity);

            self.buttons(c, color, &self.layout.left, side, false);
            {
                const words = ui.div(c).row().grow().minW(0).itemsCenter().justifyCenter().px(12).clip();
                defer words.end();
                ui.text(c, self.title, .{ .size = 14, .weight = .bold, .color = color, .truncate = .ellipsis });
            }
            self.buttons(c, color, &self.layout.right, side, true);
        }

        _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = t.border }, .none, null);
        {
            const body = ui.div(c).column().wFull().grow().h(0);
            defer body.end();
            self.inner.build(self.inner.ptr, c);
        }

        // It chose others: the bar is built again in them, in this frame.
        if (std.meta.eql(c.theme, t)) return;
        self.theme = c.theme;
        c.changed = true;
    }

    fn buttons(self: *Chrome, c: *ui.Context, color: types.Color, side: *const gnome.Layout.Side, width: f32, end: bool) void {
        const empty = ui.div(c).row().w(width).itemsCenter().gap(bar.button_gap);
        const row = if (end) empty.justifyEnd() else empty;
        defer row.end();

        for (side.slice()) |b| {
            const box = ui.div(c).size(bar.button_size, bar.button_size).itemsCenter().justifyCenter();
            defer box.end();
            const fill = bar.buttonFill(self.hover == b, self.pressed == b);
            const disc = ui.div(c).size(bar.circle, bar.circle).roundedFull().itemsCenter().justifyCenter().bg(color.alpha(fill));
            defer disc.end();

            const name = switch (b) {
                .minimize => "minus",
                .maximize => if (self.maximized) "rectangle.on.rectangle" else "square",
                .close => "xmark",
            };
            ui.icon(c, name, .{ .size = 12, .frame = 14, .color = color });
        }
    }

    fn at(self: *const Chrome) bar.Bar {
        return .{ .window = .{ .w = self.size.w, .h = self.size.h }, .layout = self.layout, .edges = self.edges, .outside = self.outside };
    }

    /// The button under `p` (window points), if any.
    pub fn buttonAt(self: *const Chrome, p: types.Point) ?Button {
        return self.at().buttonAt(p.x, p.y);
    }

    pub fn inHeader(self: *const Chrome, p: types.Point) bool {
        return self.at().contains(p.x, p.y);
    }

    /// The edges a press at `p` resizes from.
    pub fn edgesAt(self: *const Chrome, p: types.Point) Edges {
        return self.at().edgesAt(p.x, p.y);
    }

    /// The thin light line just inside a floating window.
    pub fn outline(self: *const Chrome) gpu.Instance {
        return .{
            .rect = .{ 0, 0, self.size.w, self.size.h },
            .color = .{ 0, 0, 0, 0 },
            .border_color = .{ 1, 1, 1, gnome.corners.outline },
            .border_width = 1,
            .radius = -gnome.corners.radius, // circular, as `round` cuts
        };
    }
};

/// Cuts a floating window's corners from what was just drawn in `region`.
pub fn round(out: gpu.Pixels, scale: f32, region: [4]usize) void {
    gnome.corners.cut(@ptrCast(out.bytes[0 .. out.width * out.height * 4]), out.width, gnome.corners.radius * scale, region);
}

/// The cursor-shape-v1 shape for resizing from `edges`.
pub fn edgeShape(edges: Edges) u32 {
    return switch (edges.number()) {
        1 => 19, // n
        2 => 22, // s
        4 => 25, // w
        8 => 18, // e
        5 => 21, // nw
        9 => 20, // ne
        6 => 24, // sw
        10 => 23, // se
        else => 1,
    };
}

const testing = std.testing;

test "the bar wears the colors the view chooses, in the same frame" {
    const View = struct {
        fn draw(_: *u8, c: *ui.Context) void {
            c.theme = .light;
        }
    };
    var dummy: u8 = 0;
    var ch: Chrome = .{ .inner = .init(&dummy, View.draw), .size = .{ .w = 300, .h = 200 } };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, ch.view(), .{ .width = 300, .height = 200, .theme = .dark_theme });
    defer t.deinit();
    t.frame();
    const drawn = for (t.instances.items) |i| {
        if (i.kind == gpu.Kind.quad and i.rect[2] == 300 and i.rect[3] == height - 1) break i;
    } else return error.NoBar;
    try testing.expectEqual(ui.Theme.light.surface.r, drawn.color[0]);
}

test "the buttons are drawn where a press finds them" {
    const View = struct {
        fn draw(_: *u8, _: *ui.Context) void {}
    };
    var dummy: u8 = 0;
    for ([_][]const u8{ "appmenu:close", ":minimize,maximize,close", "close,minimize,maximize:", "close:minimize,maximize", "close", ":" }) |setting| {
        var ch: Chrome = .{ .inner = .init(&dummy, View.draw), .size = .{ .w = 500, .h = 200 }, .layout = .parse(setting) };
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, ch.view(), .{ .width = 500, .height = 200 });
        defer t.deinit();
        t.frame();
        var circles: usize = 0;
        for (t.instances.items) |i| if (i.kind == gpu.Kind.quad and i.rect[2] == bar.circle and i.rect[3] == bar.circle) {
            circles += 1;
            const x = i.rect[0] + bar.circle / 2;
            const y = i.rect[1] + bar.circle / 2;
            const b = ch.buttonAt(.{ .x = x, .y = y }) orelse return error.NotAtAButton;
            // In the middle of what a press lands on.
            for ([_]f32{ -bar.button_size / 2 + 1, bar.button_size / 2 - 1 }) |off| {
                try testing.expectEqual(b, ch.buttonAt(.{ .x = x + off, .y = y }).?);
                try testing.expectEqual(b, ch.buttonAt(.{ .x = x, .y = y + off }).?);
            }
        };
        try testing.expectEqual(ch.layout.left.len + ch.layout.right.len, circles);
    }
}
