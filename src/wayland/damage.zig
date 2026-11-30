//! What a frame changed, as a few rectangles rather than one box around
//! everything: a number changing in a list and a chart moving in the
//! sidebar repaint those two places, not the whole window between them.
//!
//! An instance drawn identically in both frames is unchanged wherever it
//! sits in the list (a row that gained a glyph shifts every instance after
//! it); only those added or gone are painted over. Order is not compared:
//! a frame where identical instances only swapped places in the drawing
//! order (rare in a view that is drawn fresh) keeps the old overlap.
const std = @import("std");
const gpu = @import("../ui/gpu.zig");
const raster = @import("../ui/raster.zig");
const spin_pulse = @import("../ui/spin_pulse.zig");

pub const max_rects = 12;

pub const Rects = struct {
    items: [max_rects][4]usize = undefined,
    len: usize = 0,

    pub fn slice(r: *const Rects) []const [4]usize {
        return r.items[0..r.len];
    }

    /// Adds `b`, merged with what it touches; past `max_rects`, the two
    /// whose union grows least are merged.
    pub fn add(r: *Rects, b: [4]usize) void {
        var cur = b;
        var i: usize = 0;
        while (i < r.len) {
            if (touch(r.items[i], cur)) {
                cur = unite(r.items[i], cur);
                r.items[i] = r.items[r.len - 1];
                r.len -= 1;
                i = 0;
            } else i += 1;
        }
        if (r.len == max_rects) r.mergeCheapest();
        r.items[r.len] = cur;
        r.len += 1;
    }

    fn mergeCheapest(r: *Rects) void {
        var best: [2]usize = .{ 0, 1 };
        var best_growth: usize = std.math.maxInt(usize);
        for (0..r.len) |a| for (a + 1..r.len) |b| {
            const u = unite(r.items[a], r.items[b]);
            const growth = area(u) -| (area(r.items[a]) + area(r.items[b]));
            if (growth < best_growth) {
                best_growth = growth;
                best = .{ a, b };
            }
        };
        r.items[best[0]] = unite(r.items[best[0]], r.items[best[1]]);
        r.items[best[1]] = r.items[r.len - 1];
        r.len -= 1;
    }

    pub fn total(r: *const Rects) usize {
        var n: usize = 0;
        for (r.slice()) |x| n += area(x);
        return n;
    }
};

fn area(a: [4]usize) usize {
    return (a[2] - a[0]) * (a[3] - a[1]);
}

/// Overlapping or a few pixels apart: one rectangle paints them more cheaply.
fn touch(a: [4]usize, b: [4]usize) bool {
    const gap = 8;
    return a[0] <= b[2] + gap and b[0] <= a[2] + gap and a[1] <= b[3] + gap and b[1] <= a[3] + gap;
}

fn unite(a: [4]usize, b: [4]usize) [4]usize {
    return .{ @min(a[0], b[0]), @min(a[1], b[1]), @max(a[2], b[2]), @max(a[3], b[3]) };
}

/// Counts of instances by their bytes, kept between frames.
pub const Seen = std.AutoHashMapUnmanaged(u64, u32);

fn hash(i: *const gpu.Instance) u64 {
    return std.hash.Wyhash.hash(0, std.mem.asBytes(i));
}

/// The rectangles in which `new` differs from `old`; empty when nothing
/// does. Falls back to the whole frame where a glass effect reads what is
/// under it, or memory runs out. `old` was drawn at `old_time` and `new` is at
/// `new_time`: what spins or pulses moved between them, itself unchanged.
pub fn diff(gpa: std.mem.Allocator, seen: *Seen, width: usize, height: usize, old: []const gpu.Instance, new: []const gpu.Instance, scale: f32, old_time: f32, new_time: f32) Rects {
    var out: Rects = .{};
    const whole: [4]usize = .{ 0, 0, width, height };
    for (new) |*i| if (i.kind == gpu.Kind.glass) {
        out.add(whole);
        return out;
    };
    var start: usize = 0;
    while (start < old.len and start < new.len and same(&old[start], &new[start])) start += 1;
    var old_end = old.len;
    var new_end = new.len;
    while (old_end > start and new_end > start and same(&old[old_end - 1], &new[new_end - 1])) {
        old_end -= 1;
        new_end -= 1;
    }
    const before = old[start..old_end];
    const after = new[start..new_end];
    const px: gpu.Pixels = .{ .bytes = &.{}, .width = width, .height = height };
    seen.clearRetainingCapacity();
    for (before) |*a| {
        const got = seen.getOrPut(gpa, hash(a)) catch {
            out.add(whole);
            return out;
        };
        got.value_ptr.* = if (got.found_existing) got.value_ptr.* + 1 else 1;
    }
    for (after) |*b| {
        if (seen.getPtr(hash(b))) |n| if (n.* > 0) {
            n.* -= 1;
            continue;
        };
        if (raster.bounds(px, b, scale)) |r| out.add(r);
    }
    for (before) |*a| if (seen.getPtr(hash(a))) |n| if (n.* > 0) {
        n.* -= 1;
        if (raster.bounds(px, a, scale)) |r| out.add(r);
    };
    if (old_time == new_time) return out;
    const was = raster.time;
    defer raster.time = was;
    raster.time = old_time;
    for (old) |*i| if (spin_pulse.moves(i)) if (raster.bounds(px, i, scale)) |r| out.add(r);
    raster.time = new_time;
    for (new) |*i| if (spin_pulse.moves(i)) if (raster.bounds(px, i, scale)) |r| out.add(r);
    return out;
}

fn same(a: *const gpu.Instance, b: *const gpu.Instance) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

test "two changes far apart are two rectangles, and near ones one" {
    var r: Rects = .{};
    r.add(.{ 0, 0, 10, 10 });
    r.add(.{ 500, 500, 510, 510 });
    try std.testing.expectEqual(@as(usize, 2), r.len);
    r.add(.{ 12, 0, 20, 10 });
    try std.testing.expectEqual(@as(usize, 2), r.len);
    try std.testing.expectEqual(@as(usize, 20 * 10 + 10 * 10), r.total());
}

test "past the limit the cheapest pair is merged, and nothing is lost" {
    var r: Rects = .{};
    for (0..max_rects + 3) |i| r.add(.{ i * 100, 0, i * 100 + 10, 10 });
    try std.testing.expect(r.len <= max_rects);
    var covered: usize = 0;
    for (r.slice()) |x| covered = @max(covered, x[2]);
    try std.testing.expectEqual(@as(usize, (max_rects + 2) * 100 + 10), covered);
}

test "what spins is drawn again as time goes, and what rests is not" {
    const gpa = std.testing.allocator;
    var seen: Seen = .empty;
    defer seen.deinit(gpa);
    const still: gpu.Instance = .{ .rect = .{ 10, 10, 20, 20 }, .color = .{ 1, 1, 1, 1 }, .clip = .{ 0, 0, 400, 400 } };
    var spins = still;
    spins.rect = .{ 200, 200, 20, 20 };
    spins.xf = .{ 0, 2, 210, 210 };
    const frame = [_]gpu.Instance{ still, spins };
    try std.testing.expectEqual(0, diff(gpa, &seen, 400, 400, &frame, &frame, 1, 3, 3).len);
    const moved = diff(gpa, &seen, 400, 400, &frame, &frame, 1, 3, 3.1);
    try std.testing.expectEqual(1, moved.len);
    try std.testing.expect(moved.items[0][0] > 100 and moved.items[0][2] >= 220);
}
