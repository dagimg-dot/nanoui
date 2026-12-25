//! nanoui's own text system: shaping, line breaking and what it keeps.
const std = @import("std");
const types = @import("types.zig");
const tt = @import("text_tt.zig");

test "a character cut off at a string's end is shaped, not decoded short" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    // "a→" with the arrow's last byte gone, as a span can end.
    const w = ts.width("a\xe2\x86", .{ .size = 13 });
    try std.testing.expect(w > 0);
}

test "typing in a long paragraph keeps a bounded number of glyphs" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    var buf: [3000]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = "some words "[i % 11];
    for (0..200) |key_press| {
        ts.beginFrame();
        const before = ts.width(buf[0 .. 2000 + key_press], .{ .size = 13 });
        // Cached, and the same when it comes back from the last generation.
        try std.testing.expectEqual(before, ts.width(buf[0 .. 2000 + key_press], .{ .size = 13 }));
        var kept: usize = 0;
        for ([_]*types.IdMap(tt.Layout){ &ts.layouts, &ts.previous }) |map| {
            var it = map.valueIterator();
            while (it.next()) |l| kept += l.glyphs.len;
        }
        try std.testing.expect(kept <= 2 * (tt.max_kept_glyphs + buf.len));
    }
}

test "the pen position at any byte is that of the first glyph from there on" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    const s = "a ሰላም, 中文 and\tthe rest";
    const lay = ts.layout(s, .{ .size = 13 });
    for (1..s.len + 1) |at| {
        const want = for (lay.glyphs) |g| {
            if (g.index >= at) break g.x;
        } else lay.width;
        try std.testing.expectEqual(want, ts.caretX(s, .{ .size = 13 }, at));
    }
}

test "a closing mark takes the character before it to the next line" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    const s = "中文中文中文。";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width(s, style) - ts.width("。", style) / 2);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("文。", s[lines[1].start..lines[1].end]);
}

test "ideographs after a Latin word fill the line instead of breaking at its space" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    const s = "连接 Agent 或 API，然后继续发送中文消息并等待回复完成";
    const first = "连接 Agent 或 API，然后继续";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width(first, style) + 1);
    try std.testing.expect(lines.len >= 2);
    try std.testing.expectEqualStrings(first, s[lines[0].start..lines[0].end]);
}

test "Latin text still wraps only at spaces" {
    var ts = tt.TextSystem.init(std.testing.allocator);
    defer ts.deinit();
    const s = "alpha beta gamma";
    const style: types.TextStyle = .{ .size = 13 };
    const lines = ts.wrap(s, style, ts.width("alpha beta", style) + 1);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("gamma", s[lines[1].start..lines[1].end]);
}
