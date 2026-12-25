//! The app's one event loop on Wayland: `poll` over the compositor's socket,
//! an eventfd other threads write to hand the main thread a call (or just
//! wake it for a frame), a timerfd for timers, and whatever file a watch
//! adds. Nothing runs while nothing happens.
const std = @import("std");
const linux = std.os.linux;

pub const Call = *const fn (?*anyopaque) callconv(.c) void;

/// A file the loop watches; `fire` runs on the main thread when it is ready.
pub const Source = struct {
    fd: linux.fd_t,
    events: i16 = linux.POLL.IN,
    fire: *const fn (s: *Source, revents: i16) void,
};

const max_sources = 64;

const Timer = struct { due: i128, ctx: ?*anyopaque, call: Call };
const Queued = struct { delay_ms: u64, ctx: ?*anyopaque, call: Call };

var sources: [max_sources]?*Source = @splat(null);
var wake_fd: linux.fd_t = -1;
var timer_fd: linux.fd_t = -1;
var mutex: std.c.pthread_mutex_t = .{};
var queued: std.ArrayList(Queued) = .empty;
var timers: std.ArrayList(Timer) = .empty;
var started = false;
pub var stopping = false;
pub var debug = false;
var wakes: struct { since: i128 = 0, rounds: u32 = 0, wake: u32 = 0, timer: u32 = 0, source: u32 = 0 } = .{};

const gpa = std.heap.c_allocator;

pub fn start() !void {
    if (started) return;
    const e = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(e) != .SUCCESS) return error.SystemResources;
    wake_fd = @intCast(e);
    const t = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (linux.errno(t) != .SUCCESS) return error.SystemResources;
    timer_fd = @intCast(t);
    started = true;
    debug = std.c.getenv("NANOUI_WAYLAND_DEBUG") != null;
    // Calls queued before there was a loop to wake (a fetch answered early).
    wake();
}

pub fn watch(s: *Source) bool {
    for (&sources) |*slot| if (slot.* == null) {
        slot.* = s;
        return true;
    };
    return false;
}

pub fn unwatch(s: *Source) void {
    for (&sources) |*slot| if (slot.* == s) {
        slot.* = null;
    };
}

/// Runs `call` on the main thread, from any thread; false when it can't be queued.
pub fn onMain(ctx: ?*anyopaque, call: Call) bool {
    return later(0, ctx, call);
}

/// Runs `call` on the main thread after `ms`, from any thread.
pub fn later(ms: u64, ctx: ?*anyopaque, call: Call) bool {
    {
        _ = std.c.pthread_mutex_lock(&mutex);
        defer _ = std.c.pthread_mutex_unlock(&mutex);
        queued.append(gpa, .{ .delay_ms = ms, .ctx = ctx, .call = call }) catch return false;
    }
    wake();
    return true;
}

/// Forgets what `later` was to call with `ctx`, for a `ctx` about to go. Main
/// thread only.
pub fn cancel(ctx: ?*anyopaque, call: Call) void {
    {
        _ = std.c.pthread_mutex_lock(&mutex);
        defer _ = std.c.pthread_mutex_unlock(&mutex);
        drop(Queued, &queued, ctx, call);
    }
    drop(Timer, &timers, ctx, call);
}

fn drop(comptime T: type, list: *std.ArrayList(T), ctx: ?*anyopaque, call: Call) void {
    var i = list.items.len;
    while (i > 0) {
        i -= 1;
        if (list.items[i].ctx == ctx and list.items[i].call == call) _ = list.orderedRemove(i);
    }
}

/// Wakes the loop from any thread.
pub fn wake() void {
    if (wake_fd < 0) return;
    const one: u64 = 1;
    _ = linux.write(wake_fd, std.mem.asBytes(&one), 8);
}

fn now() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// Waits for what comes first: a source, a timer, a wake, or `timeout_ms`
/// (-1: no limit). `on_wake` runs after every wake.
pub fn runOnce(on_wake: ?*const fn () void, timeout_ms: i32) void {
    var fds: [max_sources + 2]linux.pollfd = undefined;
    var owners: [max_sources + 2]?*Source = undefined;
    var n: usize = 0;
    fds[n] = .{ .fd = wake_fd, .events = linux.POLL.IN, .revents = 0 };
    owners[n] = null;
    n += 1;
    fds[n] = .{ .fd = timer_fd, .events = linux.POLL.IN, .revents = 0 };
    owners[n] = null;
    n += 1;
    for (sources) |slot| if (slot) |s| {
        fds[n] = .{ .fd = s.fd, .events = s.events, .revents = 0 };
        owners[n] = s;
        n += 1;
    };
    const rc = linux.poll(&fds, n, timeout_ms);
    if (linux.errno(rc) != .SUCCESS) return;
    if (debug) {
        wakes.rounds += 1;
        if (fds[0].revents != 0) wakes.wake += 1;
        if (fds[1].revents != 0) wakes.timer += 1;
        for (fds[2..n]) |p| if (p.revents != 0) {
            wakes.source += 1;
        };
        const t = now();
        if (t - wakes.since > 5 * std.time.ns_per_s) {
            std.debug.print("loop: {d} rounds in 5 s: {d} wakes, {d} timers, {d} sources; {d} timers pending\n", .{ wakes.rounds, wakes.wake, wakes.timer, wakes.source, timers.items.len });
            wakes = .{ .since = t };
        }
    }
    if (fds[0].revents != 0) {
        var v: u64 = 0;
        _ = linux.read(wake_fd, std.mem.asBytes(&v), 8);
        takeQueued();
        if (on_wake) |f| f();
    }
    if (fds[1].revents != 0) {
        var v: u64 = 0;
        _ = linux.read(timer_fd, std.mem.asBytes(&v), 8);
    }
    runDue();
    for (fds[2..n], owners[2..n]) |p, o| if (p.revents != 0) if (o) |s| {
        // A watch may have been removed by an earlier one this round.
        for (sources) |slot| if (slot == s) {
            s.fire(s, p.revents);
            break;
        };
    };
}

fn takeQueued() void {
    _ = std.c.pthread_mutex_lock(&mutex);
    const items = gpa.dupe(Queued, queued.items) catch {
        _ = std.c.pthread_mutex_unlock(&mutex);
        return;
    };
    queued.clearRetainingCapacity();
    _ = std.c.pthread_mutex_unlock(&mutex);
    defer gpa.free(items);
    const t = now();
    // The timers first: a call may cancel one that came with it.
    for (items) |q| if (q.delay_ms > 0) {
        timers.append(gpa, .{ .due = t + @as(i128, q.delay_ms) * std.time.ns_per_ms, .ctx = q.ctx, .call = q.call }) catch continue;
    };
    for (items) |q| if (q.delay_ms == 0) q.call(q.ctx);
    arm();
}

fn runDue() void {
    const t = now();
    var i: usize = 0;
    while (i < timers.items.len) {
        if (timers.items[i].due <= t) {
            const tm = timers.swapRemove(i);
            tm.call(tm.ctx);
        } else i += 1;
    }
    arm();
}

/// Sets the timerfd to the soonest timer, or disarms it.
fn arm() void {
    var soonest: ?i128 = null;
    for (timers.items) |tm| soonest = if (soonest) |s| @min(s, tm.due) else tm.due;
    var spec: linux.itimerspec = .{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = .{ .sec = 0, .nsec = 0 } };
    if (soonest) |s| {
        const at = @max(s, 1);
        spec.it_value = .{ .sec = @intCast(@divFloor(at, std.time.ns_per_s)), .nsec = @intCast(@mod(at, std.time.ns_per_s)) };
    }
    _ = linux.timerfd_settime(timer_fd, .{ .ABSTIME = true }, &spec, null);
}

test "a call queued from another thread runs on the loop's thread, and a timer after it" {
    try start();
    const T = struct {
        var hits: u32 = 0;
        fn hit(_: ?*anyopaque) callconv(.c) void {
            hits += 1;
        }
    };
    const th = try std.Thread.spawn(.{}, struct {
        fn run() void {
            _ = onMain(null, T.hit);
            _ = later(20, null, T.hit);
        }
    }.run, .{});
    th.join();
    runOnce(null, -1);
    try std.testing.expectEqual(@as(u32, 1), T.hits);
    runOnce(null, -1);
    try std.testing.expectEqual(@as(u32, 2), T.hits);
}

test "a canceled timer never fires, whether the loop has seen it or not" {
    try start();
    const T = struct {
        var hits: [3]u32 = @splat(0);
        fn hit(ctx: ?*anyopaque) callconv(.c) void {
            const n: *u32 = @ptrCast(@alignCast(ctx));
            n.* += 1;
        }
        fn cancelSecond(_: ?*anyopaque) callconv(.c) void {
            cancel(&hits[1], hit);
        }
    };
    // Not seen yet; then seen in the same round as the call that cancels it.
    _ = later(1, &T.hits[0], T.hit);
    cancel(&T.hits[0], T.hit);
    _ = onMain(null, T.cancelSecond);
    _ = later(1, &T.hits[1], T.hit);
    _ = later(1, &T.hits[2], T.hit);
    runFor(0.05);
    try std.testing.expectEqual([3]u32{ 0, 0, 1 }, T.hits);
    // Seen in a round before.
    _ = later(20, &T.hits[2], T.hit);
    runOnce(null, -1);
    cancel(&T.hits[2], T.hit);
    runFor(0.05);
    try std.testing.expectEqual([3]u32{ 0, 0, 1 }, T.hits);
}

/// Runs the loop for `seconds` (headless frames between snapshots use it).
pub fn runFor(seconds: f64) void {
    start() catch return;
    const end = now() + @as(i128, @intFromFloat(seconds * 1e9));
    while (true) {
        const left = end - now();
        if (left <= 0) return;
        runOnce(null, @intCast(@max(1, @divFloor(left, std.time.ns_per_ms))));
    }
}
