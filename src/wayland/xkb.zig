//! Keyboard layouts through libxkbcommon, loaded when the first keymap
//! arrives (as GTK loads it): the compositor sends a keymap, xkbcommon turns
//! each key press into a keysym and the text it types, tracks the modifiers,
//! and composes dead keys (´ then e is é) by the user's locale.
const std = @import("std");

const Context = opaque {};
const Keymap = opaque {};
const State = opaque {};
const ComposeTable = opaque {};
const ComposeState = opaque {};

const Fns = struct {
    context_new: *const fn (c_int) callconv(.c) ?*Context,
    context_unref: *const fn (*Context) callconv(.c) void,
    keymap_new_from_string: *const fn (*Context, [*:0]const u8, c_int, c_int) callconv(.c) ?*Keymap,
    keymap_unref: *const fn (*Keymap) callconv(.c) void,
    keymap_key_repeats: *const fn (*Keymap, u32) callconv(.c) c_int,
    state_new: *const fn (*Keymap) callconv(.c) ?*State,
    state_unref: *const fn (*State) callconv(.c) void,
    state_update_mask: *const fn (*State, u32, u32, u32, u32, u32, u32) callconv(.c) c_int,
    state_key_get_one_sym: *const fn (*State, u32) callconv(.c) u32,
    state_key_get_utf8: *const fn (*State, u32, [*]u8, usize) callconv(.c) c_int,
    state_mod_name_is_active: *const fn (*State, [*:0]const u8, c_int) callconv(.c) c_int,
    keysym_to_utf8: *const fn (u32, [*]u8, usize) callconv(.c) c_int,
    compose_table_new_from_locale: *const fn (*Context, [*:0]const u8, c_int) callconv(.c) ?*ComposeTable,
    compose_table_unref: *const fn (*ComposeTable) callconv(.c) void,
    compose_state_new: *const fn (*ComposeTable, c_int) callconv(.c) ?*ComposeState,
    compose_state_unref: *const fn (*ComposeState) callconv(.c) void,
    compose_state_feed: *const fn (*ComposeState, u32) callconv(.c) c_int,
    compose_state_reset: *const fn (*ComposeState) callconv(.c) void,
    compose_state_get_status: *const fn (*ComposeState) callconv(.c) c_int,
    compose_state_get_utf8: *const fn (*ComposeState, [*]u8, usize) callconv(.c) c_int,
};

var fns: ?Fns = null;

fn load() ?*const Fns {
    if (fns) |*f| return f;
    const lib = std.c.dlopen("libxkbcommon.so.0", .{ .NOW = true }) orelse return null;
    var f: Fns = undefined;
    inline for (comptime std.meta.fieldNames(Fns)) |name| {
        const sym = std.c.dlsym(lib, "xkb_" ++ name) orelse return null;
        @field(f, name) = @ptrCast(@alignCast(sym));
    }
    fns = f;
    return &fns.?;
}

const keymap_format_text_v1 = 1;
const state_mods_effective = 1 << 3;
const compose_status_composing = 1;
const compose_status_composed = 2;
const compose_status_cancelled = 3;
const compose_feed_accepted = 1;

/// Which modifiers are held, as nanoui reads them.
pub const Mods = packed struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
};

/// What a key press means: its keysym and, when it types, its text.
pub const Press = struct {
    sym: u32,
    text: []const u8,
    repeats: bool,
};

pub const Keyboard = struct {
    f: *const Fns,
    ctx: *Context,
    keymap: ?*Keymap = null,
    state: ?*State = null,
    compose_table: ?*ComposeTable = null,
    compose: ?*ComposeState = null,
    text_buf: [64]u8 = undefined,

    /// Null when libxkbcommon isn't there: then keys can't be read at all.
    pub fn init() ?Keyboard {
        const f = load() orelse return null;
        const ctx = f.context_new(0) orelse return null;
        return .{ .f = f, .ctx = ctx };
    }

    pub fn deinit(k: *Keyboard) void {
        k.drop();
        if (k.compose) |s| k.f.compose_state_unref(s);
        if (k.compose_table) |t| k.f.compose_table_unref(t);
        k.f.context_unref(k.ctx);
    }

    fn drop(k: *Keyboard) void {
        if (k.state) |s| k.f.state_unref(s);
        if (k.keymap) |m| k.f.keymap_unref(m);
        k.state = null;
        k.keymap = null;
    }

    /// Takes the keymap the compositor sent (`wl_keyboard.keymap`), and the
    /// compose table of `locale` ("en_US.UTF-8"; from LC_ALL, LC_CTYPE or LANG).
    pub fn setKeymap(k: *Keyboard, text: [:0]const u8, locale: [:0]const u8) bool {
        const map = k.f.keymap_new_from_string(k.ctx, text.ptr, keymap_format_text_v1, 0) orelse return false;
        const state = k.f.state_new(map) orelse {
            k.f.keymap_unref(map);
            return false;
        };
        k.drop();
        k.keymap = map;
        k.state = state;
        if (k.compose_table == null) {
            k.compose_table = k.f.compose_table_new_from_locale(k.ctx, locale.ptr, 0);
            if (k.compose_table) |t| k.compose = k.f.compose_state_new(t, 0);
        }
        return true;
    }

    /// `wl_keyboard.modifiers`.
    pub fn setModifiers(k: *Keyboard, depressed: u32, latched: u32, locked: u32, group: u32) void {
        const s = k.state orelse return;
        _ = k.f.state_update_mask(s, depressed, latched, locked, 0, 0, group);
    }

    pub fn mods(k: *const Keyboard) Mods {
        const s = k.state orelse return .{};
        return .{
            .shift = k.f.state_mod_name_is_active(s, "Shift", state_mods_effective) == 1,
            .ctrl = k.f.state_mod_name_is_active(s, "Control", state_mods_effective) == 1,
            .alt = k.f.state_mod_name_is_active(s, "Mod1", state_mods_effective) == 1,
            .super = k.f.state_mod_name_is_active(s, "Mod4", state_mods_effective) == 1,
        };
    }

    /// A key went down: Wayland sends evdev codes, xkb counts from 8. The
    /// text is empty for keys that type nothing and while composing; it is
    /// valid until the next call.
    pub fn press(k: *Keyboard, evdev: u32) ?Press {
        const s = k.state orelse return null;
        const code = evdev + 8;
        const sym = k.f.state_key_get_one_sym(s, code);
        var text: []const u8 = &.{};
        if (k.compose) |cs| if (k.f.compose_state_feed(cs, sym) == compose_feed_accepted) {
            switch (k.f.compose_state_get_status(cs)) {
                compose_status_composing => return .{ .sym = sym, .text = &.{}, .repeats = false },
                compose_status_composed => {
                    const n = k.f.compose_state_get_utf8(cs, &k.text_buf, k.text_buf.len);
                    k.f.compose_state_reset(cs);
                    return .{ .sym = sym, .text = k.text_buf[0..clampLen(n, k.text_buf.len)], .repeats = false };
                },
                compose_status_cancelled => {
                    k.f.compose_state_reset(cs);
                    return .{ .sym = sym, .text = &.{}, .repeats = false };
                },
                else => {},
            }
        };
        const n = k.f.state_key_get_utf8(s, code, &k.text_buf, k.text_buf.len);
        text = k.text_buf[0..clampLen(n, k.text_buf.len)];
        // Control characters (Tab, Return, Backspace, Escape) are keys, not text.
        if (text.len == 1 and (text[0] < 0x20 or text[0] == 0x7f)) text = &.{};
        return .{ .sym = sym, .text = text, .repeats = k.f.keymap_key_repeats(k.keymap.?, code) == 1 };
    }
};

fn clampLen(n: c_int, cap: usize) usize {
    if (n <= 0) return 0;
    return @min(@as(usize, @intCast(n)), cap - 1);
}

test "a US keymap types letters, and Shift makes them capitals" {
    var k = Keyboard.init() orelse return error.SkipZigTest;
    defer k.deinit();
    // The smallest keymap xkbcommon builds from names: what a compositor sends is the same, compiled.
    const keymap =
        \\xkb_keymap {
        \\  xkb_keycodes { include "evdev" };
        \\  xkb_types { include "complete" };
        \\  xkb_compat { include "complete" };
        \\  xkb_symbols { include "pc+us+inet(evdev)" };
        \\};
    ;
    if (!k.setKeymap(keymap, "C")) return error.SkipZigTest;
    const a = k.press(30).?; // KEY_A
    try std.testing.expectEqualStrings("a", a.text);
    try std.testing.expect(a.repeats);
    k.setModifiers(1, 0, 0, 0); // Shift held
    try std.testing.expect(k.mods().shift);
    try std.testing.expectEqualStrings("A", k.press(30).?.text);
    k.setModifiers(0, 0, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), k.press(28).?.text.len); // Return types no text
}
