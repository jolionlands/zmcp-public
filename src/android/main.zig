//! zmcp-android - Android half of mobile-next/mobile-mcp, wrapping `adb`.
//! (Upstream names are mobile_list_available_devices, mobile_take_screenshot,
//! mobile_list_elements_on_screen, mobile_click_on_screen_at_coordinates,
//! mobile_swipe_on_screen, mobile_type_keys, mobile_press_button,
//! mobile_launch_app, mobile_list_apps, mobile_get_foreground_app,
//! mobile_get_device_logs; this server uses an android_ prefix.)
//!
//! Safety model:
//!   * adb is spawned with an argv array only (ADB_BIN overrides the binary).
//!   * Device serial is passed via `-s`, validated [A-Za-z0-9._:-], no leading '-'.
//!   * `adb shell` / `exec-out` join their args into ONE remote `sh -c`
//!     string, so every remote command is built here as a single argv element
//!     from validated pieces; free text (android_type) is single-quoted with
//!     the `'\''` idiom after control/non-ASCII/"%s" rejection.
//!   * No install/uninstall/push/pull/shell tools exist.
//!   * Input tools need ZMCP_ANDROID_ALLOW_INPUT=1, checked before any spawn.

const std = @import("std");
const mcp = @import("mcp");
const ui = @import("ui.zig");

var g_env_io: ?std.Io = null;
const Io = std.Io;

const MAX_OUTPUT_BYTES: usize = 64 * 1024;
const MAX_CAPTURE_BYTES: usize = 16 * 1024 * 1024;
const MAX_STDERR_BYTES: usize = 64 * 1024;
const MAX_PNG_BYTES: usize = 4 * 1024 * 1024;
const MAX_UI_NODES: usize = 300;
const MAX_TYPE_LEN: usize = 500;
const UI_DUMP_PATH = "/sdcard/zmcp_ui_dump.xml";

pub fn main(init: std.process.Init) !void {
    g_env_io = init.io;
    try mcp.run(init.gpa, init.io, .{ .name = "zmcp-android", .version = "0.1.0" }, &tool_table);
}

const SERIAL_PROP =
    \\"serial": { "type": "string", "description": "Device serial (see android_list_devices); optional if one device." }
;

const tool_table = [_]mcp.ToolDef{
    .{
        .name = "android_list_devices",
        .description = "List adb-attached Android devices and emulators.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{}}",
        .handler = handleListDevices,
        .read_only = true,
    },
    .{
        .name = "android_screenshot",
        .description = "Screenshot as PNG image; reports dimensions. max_width refuses wider screens.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{" ++ SERIAL_PROP ++ ",\"max_width\":{\"type\":\"integer\",\"description\":\"Refuse if the screen is wider (px).\"}}}",
        .handler = handleScreenshot,
        .read_only = true,
    },
    .{
        .name = "android_ui_tree",
        .description = "Compact list of on-screen elements (index, class, text, desc, id, center, clickable). Indices feed android_tap.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{" ++ SERIAL_PROP ++ "}}",
        .handler = handleUiTree,
        .read_only = true,
    },
    .{
        .name = "android_list_apps",
        .description = "List installed package names.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{" ++ SERIAL_PROP ++ ",\"third_party_only\":{\"type\":\"boolean\",\"description\":\"Only user-installed apps.\"}}}",
        .handler = handleListApps,
        .read_only = true,
    },
    .{
        .name = "android_current_app",
        .description = "Foreground app package/activity.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{" ++ SERIAL_PROP ++ "}}",
        .handler = handleCurrentApp,
        .read_only = true,
    },
    .{
        .name = "android_logcat",
        .description = "Last N logcat lines (default 100, max 2000), secrets redacted; filter is a case-insensitive substring.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{" ++ SERIAL_PROP ++ ",\"lines\":{\"type\":\"integer\"},\"filter\":{\"type\":\"string\"}}}",
        .handler = handleLogcat,
        .read_only = true,
    },
    .{
        .name = "android_tap",
        .description = "Tap at x,y or at element_index from the last android_ui_tree. Needs ZMCP_ANDROID_ALLOW_INPUT=1.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{" ++ SERIAL_PROP ++ ",\"x\":{\"type\":\"integer\"},\"y\":{\"type\":\"integer\"},\"element_index\":{\"type\":\"integer\"}}}",
        .handler = handleTap,
    },
    .{
        .name = "android_swipe",
        .description = "Swipe from (x1,y1) to (x2,y2). Needs ZMCP_ANDROID_ALLOW_INPUT=1.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{" ++ SERIAL_PROP ++ ",\"x1\":{\"type\":\"integer\"},\"y1\":{\"type\":\"integer\"},\"x2\":{\"type\":\"integer\"},\"y2\":{\"type\":\"integer\"},\"duration_ms\":{\"type\":\"integer\"}},\"required\":[\"x1\",\"y1\",\"x2\",\"y2\"]}",
        .handler = handleSwipe,
    },
    .{
        .name = "android_type",
        .description = "Type ASCII text into the focused field (max 500 chars). Needs ZMCP_ANDROID_ALLOW_INPUT=1.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{" ++ SERIAL_PROP ++ ",\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}",
        .handler = handleType,
    },
    .{
        .name = "android_key",
        .description = "Press a key: home, back, enter, menu, recents, tab, delete, escape, volume_up, volume_down, dpad_up/down/left/right/center. Needs ZMCP_ANDROID_ALLOW_INPUT=1.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{" ++ SERIAL_PROP ++ ",\"key\":{\"type\":\"string\"}},\"required\":[\"key\"]}",
        .handler = handleKey,
    },
    .{
        .name = "android_launch_app",
        .description = "Launch an app by package name. Needs ZMCP_ANDROID_ALLOW_INPUT=1.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{" ++ SERIAL_PROP ++ ",\"package\":{\"type\":\"string\"}},\"required\":[\"package\"]}",
        .handler = handleLaunch,
    },
};

// ---------------------------------------------------------------------------
// Exec seam
// ---------------------------------------------------------------------------

pub const ExecResult = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
};

pub const ExecFn = *const fn (alloc: std.mem.Allocator, io: Io, argv: []const []const u8) anyerror!ExecResult;

var exec_fn: ExecFn = execReal;
/// Test override for ZMCP_ANDROID_ALLOW_INPUT.
var allow_input_override: ?bool = null;

fn envOwned(alloc: std.mem.Allocator, key: []const u8) ?[]u8 {
    const io = g_env_io orelse return null;
    return mcp.envAlloc(alloc, io, key);
}

fn execReal(alloc: std.mem.Allocator, io: Io, argv: []const []const u8) !ExecResult {
    const bin = envOwned(alloc, "ADB_BIN") orelse try alloc.dupe(u8, "adb");
    var resolved: std.ArrayList([]const u8) = .empty;
    try resolved.append(alloc, bin);
    try resolved.appendSlice(alloc, argv[1..]);
    const result = std.process.run(alloc, io, .{
        .argv = resolved.items,
        .stdout_limit = .limited(MAX_CAPTURE_BYTES),
        .stderr_limit = .limited(MAX_STDERR_BYTES),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.ExecutableNotFound,
        else => return err,
    };
    return .{ .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
}

// ---------------------------------------------------------------------------
// Validation / quoting helpers
// ---------------------------------------------------------------------------

fn toolErr(alloc: std.mem.Allocator, comptime fmt: []const u8, a: anytype) !mcp.ToolResult {
    return .{ .text = try std.fmt.allocPrint(alloc, fmt, a), .is_error = true };
}

fn validSerial(s: []const u8) bool {
    if (s.len == 0 or s.len > 128 or s[0] == '-') return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == ':' or c == '-')) return false;
    }
    return true;
}

/// Android package name: dot-separated segments of [A-Za-z][A-Za-z0-9_]*.
fn validPackage(s: []const u8) bool {
    if (s.len == 0 or s.len > 255) return false;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |seg| {
        if (seg.len == 0 or !std.ascii.isAlphabetic(seg[0])) return false;
        for (seg) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

/// Wraps `s` in single quotes for the remote POSIX shell: ' becomes '\''.
fn shQuote(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '\'');
    for (s) |c| {
        if (c == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, c);
    }
    try out.append(alloc, '\'');
    return out.items;
}

/// Returns an error message if `text` cannot be typed safely with `input text`.
fn checkTypeText(text: []const u8) ?[]const u8 {
    if (text.len == 0) return "text must not be empty";
    if (text.len > MAX_TYPE_LEN) return "text too long (max 500 chars)";
    for (text, 0..) |c, i| {
        if (c < 0x20 or c == 0x7f) return "text must not contain control characters (incl. newline/tab); use android_key enter";
        if (c >= 0x80) return "only ASCII text is supported by `input text`";
        if (c == '%' and i + 1 < text.len and text[i + 1] == 's') return "text must not contain '%s' (input text treats it as a space)";
    }
    return null;
}

/// Builds the remote command for `input text`: spaces become %s, the whole
/// argument is single-quoted for the remote shell.
fn buildTypeCommand(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var enc: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (c == ' ') try enc.appendSlice(alloc, "%s") else try enc.append(alloc, c);
    }
    const q = try shQuote(alloc, enc.items);
    return std.fmt.allocPrint(alloc, "input text {s}", .{q});
}

fn keyCode(name: []const u8) ?[]const u8 {
    const map = [_][2][]const u8{
        .{ "home", "KEYCODE_HOME" },               .{ "back", "KEYCODE_BACK" },
        .{ "enter", "KEYCODE_ENTER" },             .{ "menu", "KEYCODE_MENU" },
        .{ "recents", "KEYCODE_APP_SWITCH" },      .{ "tab", "KEYCODE_TAB" },
        .{ "delete", "KEYCODE_DEL" },              .{ "escape", "KEYCODE_ESCAPE" },
        .{ "volume_up", "KEYCODE_VOLUME_UP" },     .{ "volume_down", "KEYCODE_VOLUME_DOWN" },
        .{ "dpad_up", "KEYCODE_DPAD_UP" },         .{ "dpad_down", "KEYCODE_DPAD_DOWN" },
        .{ "dpad_left", "KEYCODE_DPAD_LEFT" },     .{ "dpad_right", "KEYCODE_DPAD_RIGHT" },
        .{ "dpad_center", "KEYCODE_DPAD_CENTER" },
    };
    for (map) |m| if (std.mem.eql(u8, m[0], name)) return m[1];
    return null;
}

fn getStr(args: std.json.Value, key: []const u8) ?[]const u8 {
    if (args != .object) return null;
    const v = args.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getBool(args: std.json.Value, key: []const u8) bool {
    if (args != .object) return false;
    const v = args.object.get(key) orelse return false;
    return v == .bool and v.bool;
}

/// Integer argument; null if absent or not a finite number in +-1e9.
fn getInt(args: std.json.Value, key: []const u8) ?i64 {
    if (args != .object) return null;
    const v = args.object.get(key) orelse return null;
    return switch (v) {
        .integer => |i| if (i > -1_000_000_000 and i < 1_000_000_000) i else null,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e9) @as(i64, @intFromFloat(f)) else null,
        else => null,
    };
}

const Target = struct { serial: ?[]const u8 };

fn parseSerial(alloc: std.mem.Allocator, args: std.json.Value) !union(enum) { ok: Target, err: mcp.ToolResult } {
    if (getStr(args, "serial")) |s| {
        if (!validSerial(s)) return .{ .err = try toolErr(alloc, "error: invalid serial (allowed [A-Za-z0-9._:-], no leading '-')", .{}) };
        return .{ .ok = .{ .serial = s } };
    }
    return .{ .ok = .{ .serial = null } };
}

fn inputAllowed(alloc: std.mem.Allocator) bool {
    if (allow_input_override) |o| return o;
    const v = envOwned(alloc, "ZMCP_ANDROID_ALLOW_INPUT") orelse return false;
    return std.mem.eql(u8, v, "1");
}

fn inputDenied(alloc: std.mem.Allocator) !?mcp.ToolResult {
    if (inputAllowed(alloc)) return null;
    return try toolErr(alloc, "error: input actions are disabled; set ZMCP_ANDROID_ALLOW_INPUT=1 to enable", .{});
}

/// argv: adb [-s serial] <rest...>
fn buildArgv(alloc: std.mem.Allocator, t: Target, rest: []const []const u8) ![]const []const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    try l.append(alloc, "adb");
    if (t.serial) |s| {
        try l.append(alloc, "-s");
        try l.append(alloc, s);
    }
    try l.appendSlice(alloc, rest);
    return l.items;
}

fn exitedOk(term: std.process.Child.Term) bool {
    return term == .exited and term.exited == 0;
}

const Run = union(enum) { ok: ExecResult, err: mcp.ToolResult };

fn runAdb(alloc: std.mem.Allocator, io: Io, t: Target, rest: []const []const u8) !Run {
    const argv = try buildArgv(alloc, t, rest);
    const res = exec_fn(alloc, io, argv) catch |e| switch (e) {
        error.ExecutableNotFound => return .{ .err = try toolErr(alloc, "error: adb not found; install Android platform-tools or set ADB_BIN", .{}) },
        else => return .{ .err = try toolErr(alloc, "error: failed to run adb: {s}", .{@errorName(e)}) },
    };
    if (!exitedOk(res.term)) {
        const red = try ui.redact(alloc, clipText(res.stderr, 2000));
        const out = try ui.redact(alloc, clipText(res.stdout, 500));
        return .{ .err = try toolErr(alloc, "error: adb failed: {s}{s}", .{ std.mem.trim(u8, red, " \r\n"), if (red.len == 0) std.mem.trim(u8, out, " \r\n") else "" }) };
    }
    return .{ .ok = res };
}

fn clipText(s: []const u8, n: usize) []const u8 {
    return s[0..mcp.utf8SafeLen(s, @min(n, s.len))];
}

fn okText(alloc: std.mem.Allocator, text: []const u8) !mcp.ToolResult {
    if (text.len <= MAX_OUTPUT_BYTES) return .{ .text = text };
    const n = mcp.utf8SafeLen(text, MAX_OUTPUT_BYTES);
    return .{ .text = try std.fmt.allocPrint(alloc, "{s}\n[truncated: {d} of {d} bytes shown]", .{ text[0..n], n, text.len }) };
}

/// Runs one remote command via `adb shell <cmd>` (cmd is a single argv element).
fn shell(alloc: std.mem.Allocator, io: Io, t: Target, cmd: []const u8) !Run {
    return runAdb(alloc, io, t, &.{ "shell", cmd });
}

// ---------------------------------------------------------------------------
// Read-only tools
// ---------------------------------------------------------------------------

pub fn parseDevices(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0 or line[0] == '*' or std.mem.startsWith(u8, line, "List of devices")) continue;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const serial = it.next() orelse continue;
        const state = it.next() orelse continue;
        try out.print(alloc, "{s}\t{s}", .{ serial, state });
        while (it.next()) |kv| {
            if (std.mem.startsWith(u8, kv, "model:") or std.mem.startsWith(u8, kv, "product:") or std.mem.startsWith(u8, kv, "device:") or std.mem.startsWith(u8, kv, "transport_id:"))
                try out.print(alloc, "\t{s}", .{kv});
        }
        try out.append(alloc, '\n');
        n += 1;
    }
    if (n == 0) return "no devices attached";
    return out.items;
}

fn handleListDevices(alloc: std.mem.Allocator, io: Io, _: std.json.Value) !mcp.ToolResult {
    const r = try runAdb(alloc, io, .{ .serial = null }, &.{ "devices", "-l" });
    return switch (r) {
        .err => |e| e,
        .ok => |x| okText(alloc, try parseDevices(alloc, x.stdout)),
    };
}

fn pngDims(png: []const u8) ?[2]u32 {
    const sig = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };
    if (png.len < 24 or !std.mem.eql(u8, png[0..8], &sig) or !std.mem.eql(u8, png[12..16], "IHDR")) return null;
    return .{ std.mem.readInt(u32, png[16..20], .big), std.mem.readInt(u32, png[20..24], .big) };
}

fn handleScreenshot(alloc: std.mem.Allocator, io: Io, args: std.json.Value) !mcp.ToolResult {
    const t = switch (try parseSerial(alloc, args)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const r = try runAdb(alloc, io, t, &.{ "exec-out", "screencap -p" });
    const res = switch (r) {
        .err => |e| return e,
        .ok => |x| x,
    };
    const dims = pngDims(res.stdout) orelse return toolErr(alloc, "error: device did not return a PNG", .{});
    if (getInt(args, "max_width")) |mw| {
        if (mw > 0 and dims[0] > mw) return toolErr(alloc, "error: screen is {d}x{d}, wider than max_width {d}", .{ dims[0], dims[1], mw });
    }
    if (res.stdout.len > MAX_PNG_BYTES) return toolErr(alloc, "error: screenshot is {d}x{d} and {d} bytes, over the {d} byte cap", .{ dims[0], dims[1], res.stdout.len, MAX_PNG_BYTES });
    const enc = std.base64.standard.Encoder;
    const b64 = try alloc.alloc(u8, enc.calcSize(res.stdout.len));
    _ = enc.encode(b64, res.stdout);
    return .{
        .text = try std.fmt.allocPrint(alloc, "screenshot {d}x{d} png, {d} bytes", .{ dims[0], dims[1], res.stdout.len }),
        .image = .{ .data_base64 = b64, .mime_type = "image/png" },
    };
}

// Last element centers, for android_tap element_index.
var g_centers: []const [2]i64 = &.{};

fn handleUiTree(alloc: std.mem.Allocator, io: Io, args: std.json.Value) !mcp.ToolResult {
    const t = switch (try parseSerial(alloc, args)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const d = try runAdb(alloc, io, t, &.{ "shell", "uiautomator dump " ++ UI_DUMP_PATH });
    switch (d) {
        .err => |e| return e,
        .ok => {},
    }
    const r = try runAdb(alloc, io, t, &.{ "exec-out", "cat " ++ UI_DUMP_PATH });
    const res = switch (r) {
        .err => |e| return e,
        .ok => |x| x,
    };
    var trunc: bool = false;
    const els = try ui.parseDump(alloc, res.stdout, MAX_UI_NODES, &trunc);
    if (els.len == 0) return .{ .text = "no UI elements found (screen may be locked or secure)" };
    // remember centers (persistent allocator; arena is per call)
    const pa = std.heap.page_allocator;
    const centers = try pa.alloc([2]i64, els.len);
    for (els, 0..) |e, i| centers[i] = .{ e.cx, e.cy };
    if (g_centers.len > 0) pa.free(@constCast(g_centers));
    g_centers = centers;
    var text = try ui.formatElements(alloc, els);
    if (trunc) text = try std.fmt.allocPrint(alloc, "{s}[truncated at {d} elements]\n", .{ text, MAX_UI_NODES });
    return okText(alloc, text);
}

fn handleListApps(alloc: std.mem.Allocator, io: Io, args: std.json.Value) !mcp.ToolResult {
    const t = switch (try parseSerial(alloc, args)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const cmd = if (getBool(args, "third_party_only")) "pm list packages -3" else "pm list packages";
    const r = try shell(alloc, io, t, cmd);
    const res = switch (r) {
        .err => |e| return e,
        .ok => |x| x,
    };
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (std.mem.startsWith(u8, line, "package:")) {
            try out.appendSlice(alloc, line[8..]);
            try out.append(alloc, '\n');
        }
    }
    if (out.items.len == 0) return .{ .text = "no packages" };
    return okText(alloc, out.items);
}

/// Extracts "pkg/activity" from the resumed-activity line of
/// `dumpsys activity activities`, or null.
pub fn parseCurrentApp(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "ResumedActivity") == null) continue;
        // ... ActivityRecord{abc u0 com.pkg/.Main t12}
        const brace = std.mem.indexOfScalar(u8, line, '{') orelse continue;
        var it = std.mem.tokenizeAny(u8, line[brace + 1 ..], " }");
        while (it.next()) |tok| {
            if (std.mem.indexOfScalar(u8, tok, '/') != null) return tok;
        }
    }
    return null;
}

fn handleCurrentApp(alloc: std.mem.Allocator, io: Io, args: std.json.Value) !mcp.ToolResult {
    const t = switch (try parseSerial(alloc, args)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const r = try shell(alloc, io, t, "dumpsys activity activities");
    const res = switch (r) {
        .err => |e| return e,
        .ok => |x| x,
    };
    const cur = parseCurrentApp(res.stdout) orelse return .{ .text = "foreground app not found" };
    return .{ .text = try alloc.dupe(u8, cur) };
}

fn handleLogcat(alloc: std.mem.Allocator, io: Io, args: std.json.Value) !mcp.ToolResult {
    const t = switch (try parseSerial(alloc, args)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const n = std.math.clamp(getInt(args, "lines") orelse 100, 1, 2000);
    const nstr = try std.fmt.allocPrint(alloc, "{d}", .{n});
    const r = try runAdb(alloc, io, t, &.{ "logcat", "-d", "-t", nstr });
    const res = switch (r) {
        .err => |e| return e,
        .ok => |x| x,
    };
    var text: []const u8 = res.stdout;
    if (getStr(args, "filter")) |f| {
        if (f.len > 0) {
            var out: std.ArrayList(u8) = .empty;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |l| {
                if (std.ascii.indexOfIgnoreCase(l, f) != null) {
                    try out.appendSlice(alloc, l);
                    try out.append(alloc, '\n');
                }
            }
            text = out.items;
        }
    }
    // keep the tail when over the cap (newest lines matter most)
    if (text.len > MAX_OUTPUT_BYTES) text = text[text.len - MAX_OUTPUT_BYTES ..];
    const red = try ui.redact(alloc, text);
    if (red.len == 0) return .{ .text = "no log lines" };
    return okText(alloc, red);
}

// ---------------------------------------------------------------------------
// Input tools
// ---------------------------------------------------------------------------

fn coord(args: std.json.Value, key: []const u8) ?i64 {
    const v = getInt(args, key) orelse return null;
    return if (v >= 0 and v <= 20000) v else null;
}

fn handleTap(alloc: std.mem.Allocator, io: Io, args: std.json.Value) !mcp.ToolResult {
    if (try inputDenied(alloc)) |d| return d;
    const t = switch (try parseSerial(alloc, args)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    var x: i64 = undefined;
    var y: i64 = undefined;
    if (getInt(args, "element_index")) |idx| {
        if (idx < 0 or idx >= g_centers.len) return toolErr(alloc, "error: element_index out of range; run android_ui_tree first", .{});
        x = g_centers[@intCast(idx)][0];
        y = g_centers[@intCast(idx)][1];
    } else {
        x = coord(args, "x") orelse return toolErr(alloc, "error: give x,y (0-20000) or element_index", .{});
        y = coord(args, "y") orelse return toolErr(alloc, "error: give x,y (0-20000) or element_index", .{});
    }
    const cmd = try std.fmt.allocPrint(alloc, "input tap {d} {d}", .{ x, y });
    return simple(alloc, io, t, cmd, try std.fmt.allocPrint(alloc, "tapped ({d},{d})", .{ x, y }));
}

fn simple(alloc: std.mem.Allocator, io: Io, t: Target, cmd: []const u8, msg: []const u8) !mcp.ToolResult {
    return switch (try shell(alloc, io, t, cmd)) {
        .err => |e| e,
        .ok => .{ .text = msg },
    };
}

fn handleSwipe(alloc: std.mem.Allocator, io: Io, args: std.json.Value) !mcp.ToolResult {
    if (try inputDenied(alloc)) |d| return d;
    const t = switch (try parseSerial(alloc, args)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const x1 = coord(args, "x1");
    const y1 = coord(args, "y1");
    const x2 = coord(args, "x2");
    const y2 = coord(args, "y2");
    if (x1 == null or y1 == null or x2 == null or y2 == null) return toolErr(alloc, "error: x1,y1,x2,y2 required (0-20000)", .{});
    const dur = std.math.clamp(getInt(args, "duration_ms") orelse 300, 50, 5000);
    const cmd = try std.fmt.allocPrint(alloc, "input swipe {d} {d} {d} {d} {d}", .{ x1.?, y1.?, x2.?, y2.?, dur });
    return simple(alloc, io, t, cmd, "swiped");
}

fn handleType(alloc: std.mem.Allocator, io: Io, args: std.json.Value) !mcp.ToolResult {
    if (try inputDenied(alloc)) |d| return d;
    const t = switch (try parseSerial(alloc, args)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const text = getStr(args, "text") orelse return toolErr(alloc, "error: text required", .{});
    if (checkTypeText(text)) |m| return toolErr(alloc, "error: {s}", .{m});
    const cmd = try buildTypeCommand(alloc, text);
    return simple(alloc, io, t, cmd, try std.fmt.allocPrint(alloc, "typed {d} chars", .{text.len}));
}

fn handleKey(alloc: std.mem.Allocator, io: Io, args: std.json.Value) !mcp.ToolResult {
    if (try inputDenied(alloc)) |d| return d;
    const t = switch (try parseSerial(alloc, args)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const k = getStr(args, "key") orelse return toolErr(alloc, "error: key required", .{});
    const code = keyCode(k) orelse return toolErr(alloc, "error: unknown key (allowed: home back enter menu recents tab delete escape volume_up volume_down dpad_up dpad_down dpad_left dpad_right dpad_center)", .{});
    const cmd = try std.fmt.allocPrint(alloc, "input keyevent {s}", .{code});
    return simple(alloc, io, t, cmd, "ok");
}

fn handleLaunch(alloc: std.mem.Allocator, io: Io, args: std.json.Value) !mcp.ToolResult {
    if (try inputDenied(alloc)) |d| return d;
    const t = switch (try parseSerial(alloc, args)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const pkg = getStr(args, "package") orelse return toolErr(alloc, "error: package required", .{});
    if (!validPackage(pkg)) return toolErr(alloc, "error: invalid package name", .{});
    const cmd = try std.fmt.allocPrint(alloc, "monkey -p {s} -c android.intent.category.LAUNCHER 1", .{pkg});
    const r = try shell(alloc, io, t, cmd);
    switch (r) {
        .err => |e| return e,
        .ok => |x| {
            // monkey exits 0 even when the package is missing
            if (std.mem.indexOf(u8, x.stdout, "No activities found") != null)
                return toolErr(alloc, "error: no launchable activity for {s}", .{pkg});
        },
    }
    return .{ .text = try std.fmt.allocPrint(alloc, "launched {s}", .{pkg}) };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test {
    _ = ui;
}

var fake_calls: usize = 0;
var fake_argv: []const []const u8 = &.{};
var fake_stdout: []const u8 = "";
var fake_exit: u8 = 0;
var fake_missing = false;
var fake_argv_log: [8][]const []const u8 = undefined;

fn fakeExec(alloc: std.mem.Allocator, _: Io, argv: []const []const u8) anyerror!ExecResult {
    if (fake_missing) return error.ExecutableNotFound;
    // copy argv (arena of caller is fine for test lifetime)
    const copy = try std.heap.page_allocator.alloc([]const u8, argv.len);
    for (argv, 0..) |a, i| copy[i] = try std.heap.page_allocator.dupe(u8, a);
    fake_argv = copy;
    if (fake_calls < fake_argv_log.len) fake_argv_log[fake_calls] = copy;
    fake_calls += 1;
    return .{
        .term = .{ .exited = fake_exit },
        .stdout = try alloc.dupe(u8, fake_stdout),
        .stderr = try alloc.dupe(u8, if (fake_exit != 0) "error: device 'x' not found token=abc" else ""),
    };
}

const TestCtx = struct {
    arena_state: std.heap.ArenaAllocator,
    arena: std.mem.Allocator,
    fn init(ctx: *TestCtx) void {
        ctx.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        ctx.arena = ctx.arena_state.allocator();
        exec_fn = fakeExec;
        allow_input_override = true;
        fake_calls = 0;
        fake_stdout = "";
        fake_exit = 0;
        fake_missing = false;
    }
    fn deinit(ctx: *TestCtx) void {
        exec_fn = execReal;
        allow_input_override = null;
        ctx.arena_state.deinit();
    }
};

fn testArgs(a: std.mem.Allocator, json: []const u8) !std.json.Value {
    return try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
}

fn expectArgv(want: []const []const u8) !void {
    try std.testing.expectEqual(want.len, fake_argv.len);
    for (want, fake_argv) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "device list parsing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try parseDevices(arena.allocator(), "* daemon started successfully\nList of devices attached\nemulator-5554\tdevice product:sdk model:Pixel_6 device:emu transport_id:1\nR58M123ABC\tunauthorized transport_id:2\n\n");
    try std.testing.expectEqualStrings("emulator-5554\tdevice\tproduct:sdk\tmodel:Pixel_6\tdevice:emu\ttransport_id:1\nR58M123ABC\tunauthorized\ttransport_id:2\n", out);
    try std.testing.expectEqualStrings("no devices attached", try parseDevices(arena.allocator(), "List of devices attached\n\n"));
}

test "serial and package validation" {
    try std.testing.expect(validSerial("emulator-5554"));
    try std.testing.expect(validSerial("192.168.1.5:5555"));
    try std.testing.expect(!validSerial("-e"));
    try std.testing.expect(!validSerial(""));
    try std.testing.expect(!validSerial("a b"));
    try std.testing.expect(!validSerial("a;b"));
    try std.testing.expect(validPackage("com.example.app_1"));
    try std.testing.expect(!validPackage("com.example;rm"));
    try std.testing.expect(!validPackage("com..x"));
    try std.testing.expect(!validPackage("1com.x"));
    try std.testing.expect(!validPackage("-p"));
}

test "type quoting for hostile text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("input text 'hello%sworld'", try buildTypeCommand(a, "hello world"));
    try std.testing.expectEqualStrings("input text ''\\''%s;%srm%s-rf%s/%s;%s'\\'''", try buildTypeCommand(a, "' ; rm -rf / ; '"));
    try std.testing.expectEqualStrings("input text '$(id)%s`id`%s\"q\"%s\\n'", try buildTypeCommand(a, "$(id) `id` \"q\" \\n"));
    try std.testing.expect(checkTypeText("héllo") != null);
    try std.testing.expect(checkTypeText("a\nb") != null);
    try std.testing.expect(checkTypeText("a\x00b") != null);
    try std.testing.expect(checkTypeText("100%s") != null);
    try std.testing.expect(checkTypeText("100%") == null);
    try std.testing.expect(checkTypeText("") != null);
    try std.testing.expect(checkTypeText("'; rm -rf / ;'") == null);
}

test "handlers: argv shapes and remote quoting" {
    var ctx: TestCtx = undefined;
    ctx.init();
    defer ctx.deinit();
    const a = ctx.arena;
    const io = std.testing.io;

    const r = try handleType(a, io, try testArgs(a, "{\"serial\":\"emu-1\",\"text\":\"'; rm -rf / ;'$(x)`y`\"}"));
    try std.testing.expect(!r.is_error);
    try expectArgv(&.{ "adb", "-s", "emu-1", "shell", "input text ''\\'';%srm%s-rf%s/%s;'\\''$(x)`y`'" });
    // a lone quoted token: remote sh sees exactly one word starting with the input text args
    _ = try handleKey(a, io, try testArgs(a, "{\"key\":\"home\"}"));
    try expectArgv(&.{ "adb", "shell", "input keyevent KEYCODE_HOME" });
    _ = try handleTap(a, io, try testArgs(a, "{\"x\":10,\"y\":20.0}"));
    try expectArgv(&.{ "adb", "shell", "input tap 10 20" });
    _ = try handleSwipe(a, io, try testArgs(a, "{\"x1\":1,\"y1\":2,\"x2\":3,\"y2\":4,\"duration_ms\":99999}"));
    try expectArgv(&.{ "adb", "shell", "input swipe 1 2 3 4 5000" });
    fake_stdout = "Events injected: 1\n";
    _ = try handleLaunch(a, io, try testArgs(a, "{\"package\":\"com.example.app\"}"));
    try expectArgv(&.{ "adb", "shell", "monkey -p com.example.app -c android.intent.category.LAUNCHER 1" });
    fake_stdout = "** No activities found to run, monkey aborted.\n";
    const bad = try handleLaunch(a, io, try testArgs(a, "{\"package\":\"com.example.app\"}"));
    try std.testing.expect(bad.is_error);
}

test "rejections spawn nothing" {
    var ctx: TestCtx = undefined;
    ctx.init();
    defer ctx.deinit();
    const a = ctx.arena;
    const io = std.testing.io;
    const cases = [_]struct { h: mcp.ToolHandler, j: []const u8 }{
        .{ .h = handleType, .j = "{\"text\":\"a\\nb\"}" },
        .{ .h = handleType, .j = "{\"text\":\"caf\\u00e9\"}" },
        .{ .h = handleType, .j = "{\"serial\":\"-e\",\"text\":\"a\"}" },
        .{ .h = handleType, .j = "{\"serial\":\"a;b\",\"text\":\"a\"}" },
        .{ .h = handleKey, .j = "{\"key\":\"power\"}" },
        .{ .h = handleKey, .j = "{\"key\":\"KEYCODE_HOME; reboot\"}" },
        .{ .h = handleLaunch, .j = "{\"package\":\"x; reboot\"}" },
        .{ .h = handleLaunch, .j = "{\"package\":\"-p\"}" },
        .{ .h = handleTap, .j = "{\"x\":-1,\"y\":5}" },
        .{ .h = handleTap, .j = "{\"x\":1e30,\"y\":5}" },
        .{ .h = handleTap, .j = "{\"element_index\":99999}" },
        .{ .h = handleSwipe, .j = "{\"x1\":1,\"y1\":2,\"x2\":3}" },
        .{ .h = handleScreenshot, .j = "{\"serial\":\"--help\"}" },
        .{ .h = handleLogcat, .j = "{\"serial\":\"-x\"}" },
    };
    for (cases) |c| {
        const res = try c.h(a, io, try testArgs(a, c.j));
        if (!res.is_error) std.debug.print("not rejected: {s}\n", .{c.j});
        try std.testing.expect(res.is_error);
    }
    try std.testing.expectEqual(@as(usize, 0), fake_calls);
}

test "input gate" {
    var ctx: TestCtx = undefined;
    ctx.init();
    defer ctx.deinit();
    allow_input_override = false;
    const a = ctx.arena;
    const res = try handleKey(a, std.testing.io, try testArgs(a, "{\"key\":\"home\"}"));
    try std.testing.expect(res.is_error);
    try std.testing.expectEqual(@as(usize, 0), fake_calls);
}

test "ui tree + tap by index, screenshot, current app, logcat, apps" {
    var ctx: TestCtx = undefined;
    ctx.init();
    defer ctx.deinit();
    const a = ctx.arena;
    const io = std.testing.io;

    fake_stdout =
        \\<hierarchy><node text="OK" resource-id="id/ok" class="android.widget.Button" content-desc="" clickable="true" bounds="[0,0][100,50]" /></hierarchy>
    ;
    const t = try handleUiTree(a, io, try testArgs(a, "{}"));
    try std.testing.expect(!t.is_error);
    try std.testing.expect(std.mem.indexOf(u8, t.text, "[0] Button text=\"OK\"") != null);
    try expectArgv(&.{ "adb", "exec-out", "cat " ++ UI_DUMP_PATH });
    _ = try handleTap(a, io, try testArgs(a, "{\"element_index\":0}"));
    try expectArgv(&.{ "adb", "shell", "input tap 50 25" });

    // screenshot: minimal PNG header 1080x2400
    var png: [32]u8 = [_]u8{0} ** 32;
    @memcpy(png[0..8], &[_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a });
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 1080, .big);
    std.mem.writeInt(u32, png[20..24], 2400, .big);
    fake_stdout = &png;
    const s = try handleScreenshot(a, io, try testArgs(a, "{}"));
    try std.testing.expect(!s.is_error);
    try std.testing.expect(s.image != null);
    try std.testing.expect(std.mem.indexOf(u8, s.text, "1080x2400") != null);
    try expectArgv(&.{ "adb", "exec-out", "screencap -p" });
    const s2 = try handleScreenshot(a, io, try testArgs(a, "{\"max_width\":500}"));
    try std.testing.expect(s2.is_error);
    fake_stdout = "not png";
    try std.testing.expect((try handleScreenshot(a, io, try testArgs(a, "{}"))).is_error);

    fake_stdout = "  mResumedActivity: ActivityRecord{1a2b u0 com.android.settings/.Settings t5}\n";
    const c = try handleCurrentApp(a, io, try testArgs(a, "{}"));
    try std.testing.expectEqualStrings("com.android.settings/.Settings", c.text);

    fake_stdout = "package:com.a\npackage:com.b\n";
    const ap = try handleListApps(a, io, try testArgs(a, "{\"third_party_only\":true}"));
    try std.testing.expectEqualStrings("com.a\ncom.b\n", ap.text);
    try expectArgv(&.{ "adb", "shell", "pm list packages -3" });

    fake_stdout = "01-01 I/App: password=hunter2\n01-01 I/Other: hello\n";
    const lg = try handleLogcat(a, io, try testArgs(a, "{\"lines\":99999,\"filter\":\"APP\"}"));
    try expectArgv(&.{ "adb", "logcat", "-d", "-t", "2000" });
    try std.testing.expect(std.mem.indexOf(u8, lg.text, "hunter2") == null);
    try std.testing.expect(std.mem.indexOf(u8, lg.text, "Other") == null);
}

test "adb failures are redacted; missing adb" {
    var ctx: TestCtx = undefined;
    ctx.init();
    defer ctx.deinit();
    const a = ctx.arena;
    fake_exit = 1;
    const r = try handleListApps(a, std.testing.io, try testArgs(a, "{}"));
    try std.testing.expect(r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "abc") == null);
    fake_exit = 0;
    fake_missing = true;
    const m = try handleListDevices(a, std.testing.io, try testArgs(a, "{}"));
    try std.testing.expect(m.is_error);
    try std.testing.expect(std.mem.indexOf(u8, m.text, "ADB_BIN") != null);
}

test "integration: real adb if present" {
    // Skipped unless a real adb answers; never requires a device.
    const alloc = std.testing.allocator;
    const res = std.process.run(alloc, std.testing.io, .{ .argv = &.{ "adb", "version" } }) catch return error.SkipZigTest;
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
}
