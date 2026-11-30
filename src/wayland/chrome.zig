//! A title bar the window draws itself, where the compositor draws none:
//! GNOME's Mutter has no xdg-decoration, and a compositor may also answer
//! it with client-side decorations. A header row over the view, with the
//! title and buttons to minimize, maximize and close; dragging it moves the
//! window, a double click maximizes it, a right click opens the
//! compositor's window menu, and the edges resize it. Everything the
//! compositor can do is still asked of it (`xdg_toplevel.move`, `resize`,
//! `show_window_menu`): the window only says where.
const std = @import("std");
const ui = @import("../ui/ui.zig");
const types = @import("../ui/types.zig");

pub const height: f32 = 38;
/// How far in from the window's edge a press resizes rather than clicks.
pub const edge: f32 = 6;

pub const Button = enum { minimize, maximize, close };

const button_w: f32 = 30;
const button_h: f32 = 26;
const button_gap: f32 = 4;
const pad: f32 = 8;

pub const Chrome = struct {
    inner: ui.View,
    title: []const u8 = "",
    hover: ?Button = null,
    maximized: bool = false,
    active: bool = true,
    size: types.Size = .{},

    pub fn view(self: *Chrome) ui.View {
        return .init(self, build);
    }

    fn build(self: *Chrome, c: *ui.Context) void {
        const t = c.theme;
        const root = ui.div(c).column().wFull().hFull().bg(t.background);
        defer root.end();
        {
            const header = ui.div(c).row().wFull().h(height).itemsCenter().px(pad).gap(button_gap).bg(t.surface);
            defer header.end();
            {
                const words = ui.div(c).row().grow().minW(0).itemsCenter().px(6).clip();
                defer words.end();
                ui.text(c, self.title, .{ .size = 13, .weight = .semibold, .color = if (self.active) t.text else t.muted, .truncate = .ellipsis });
            }
            inline for (.{ Button.minimize, Button.maximize, Button.close }) |b| {
                const on = self.hover == b;
                const fill = if (!on) types.Color.transparent else if (b == .close) t.danger else t.surface_hover;
                const ink = if (on and b == .close) t.accent_text else t.muted;
                const box = ui.div(c).size(button_w, button_h).rounded(6).itemsCenter().justifyCenter().bg(fill);
                defer box.end();
                if (b == .maximize and !self.maximized) {
                    // nanoui's icons have no plain square.
                    const sq = ui.div(c).size(9, 9).rounded(1.5).border(ink).borderW(1.2);
                    sq.end();
                } else {
                    const name = switch (b) {
                        .minimize => "minus",
                        .maximize => "rectangle.on.rectangle",
                        .close => "xmark",
                    };
                    ui.icon(c, name, .{ .size = 11, .frame = 14, .color = ink });
                }
            }
        }
        _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = t.border }, .none, null);
        {
            const body = ui.div(c).column().wFull().grow().h(0);
            defer body.end();
            self.inner.build(self.inner.ptr, c);
        }
    }

    /// The button under `p` (window points), if any.
    pub fn buttonAt(self: *const Chrome, p: types.Point) ?Button {
        if (p.y < (height - button_h) / 2 or p.y > (height + button_h) / 2) return null;
        var right = self.size.w - pad;
        inline for (.{ Button.close, Button.maximize, Button.minimize }) |b| {
            if (p.x <= right and p.x >= right - button_w) return b;
            right -= button_w + button_gap;
        }
        return null;
    }

    pub fn inHeader(_: *const Chrome, p: types.Point) bool {
        return p.y >= 0 and p.y < height;
    }

    /// The xdg_toplevel resize edges a press at `p` starts (0: none):
    /// top 1, bottom 2, left 4, right 8, corners their sums.
    pub fn edgesAt(self: *const Chrome, p: types.Point) u32 {
        if (self.maximized) return 0;
        var e: u32 = 0;
        if (p.y < edge) e |= 1;
        if (p.y > self.size.h - edge) e |= 2;
        if (p.x < edge) e |= 4;
        if (p.x > self.size.w - edge) e |= 8;
        return e;
    }
};

/// The cursor-shape-v1 shape for resizing from `edges`.
pub fn edgeShape(edges: u32) u32 {
    return switch (edges) {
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

test "a press finds the button under it, from the right edge in" {
    var dummy: u8 = 0;
    const V = struct {
        fn view(_: *u8, _: *ui.Context) void {}
    };
    var ch: Chrome = .{ .inner = .init(&dummy, V.view), .size = .{ .w = 800, .h = 600 } };
    try std.testing.expectEqual(Button.close, ch.buttonAt(.{ .x = 800 - pad - 5, .y = height / 2 }).?);
    try std.testing.expectEqual(Button.maximize, ch.buttonAt(.{ .x = 800 - pad - button_w - button_gap - 5, .y = height / 2 }).?);
    try std.testing.expectEqual(@as(?Button, null), ch.buttonAt(.{ .x = 400, .y = height / 2 }));
    try std.testing.expectEqual(@as(u32, 1 | 4), ch.edgesAt(.{ .x = 2, .y = 2 }));
    try std.testing.expectEqual(@as(u32, 0), ch.edgesAt(.{ .x = 400, .y = 300 }));
    ch.maximized = true;
    try std.testing.expectEqual(@as(u32, 0), ch.edgesAt(.{ .x = 2, .y = 2 }));
}
