//! Environment access for zmcp-gitlab: token lookup and API base derivation.
//! The environment comes from `init.environ_map` (stored by main via `init`);
//! tests replace it with `test_env`. The token is never logged or echoed.

const std = @import("std");

var g_environ: ?*const std.process.Environ.Map = null;

/// Test hook replacing the process environment.
pub var test_env: ?[]const [2][]const u8 = null;

pub fn init(map: *const std.process.Environ.Map) void {
    g_environ = map;
}

/// Non-empty value of an environment variable, or null.
pub fn get(name: []const u8) ?[]const u8 {
    if (test_env) |te| {
        for (te) |kv| if (std.mem.eql(u8, kv[0], name) and kv[1].len > 0) return kv[1];
        return null;
    }
    const m = g_environ orelse return null;
    const v = m.get(name) orelse return null;
    return if (v.len == 0) null else v;
}

/// True when the variable is set to 1/true/yes/on (case-insensitive).
pub fn flag(name: []const u8) bool {
    const v = get(name) orelse return false;
    const t = std.mem.trim(u8, v, " \t");
    inline for (.{ "1", "true", "yes", "on" }) |s| if (std.ascii.eqlIgnoreCase(t, s)) return true;
    return false;
}

pub const token_vars = [_][]const u8{ "GITLAB_TOKEN", "GITLAB_PERSONAL_ACCESS_TOKEN" };

/// First set of GITLAB_TOKEN, GITLAB_PERSONAL_ACCESS_TOKEN.
pub fn token() ?[]const u8 {
    for (token_vars) |n| if (get(n)) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) return t;
    };
    return null;
}

pub const BaseError = error{InvalidUrl};

fn isLoopback(host: []const u8) bool {
    return std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "[::1]");
}

fn hostOf(rest: []const u8) []const u8 {
    if (rest.len > 0 and rest[0] == '[') {
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse return rest;
        return rest[0 .. close + 1];
    }
    const end = std.mem.indexOfAny(u8, rest, "/:") orelse rest.len;
    return rest[0..end];
}

/// Normalise GITLAB_URL (default https://gitlab.com) and append /api/v4.
/// Only https is allowed, plus http for loopback; no credentials, query or
/// fragment, so the token can never travel in cleartext or to a surprise host.
pub fn apiBase(alloc: std.mem.Allocator) BaseError![]const u8 {
    const raw = get("GITLAB_URL") orelse return "https://gitlab.com/api/v4";
    var s = std.mem.trim(u8, raw, " \t\r\n");
    const floor: usize = if (std.mem.indexOf(u8, s, "://")) |i| i + 3 else 0;
    while (s.len > floor and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (std.mem.endsWith(u8, s, "/api/v4")) s = s[0 .. s.len - "/api/v4".len];
    if (s.len == 0) return error.InvalidUrl;
    for (s) |c| if (c <= ' ' or c == '?' or c == '#' or c == '@' or c == '\\' or c > 126) return error.InvalidUrl;
    var scheme: []const u8 = "https";
    var rest = s;
    if (std.mem.indexOf(u8, s, "://")) |i| {
        scheme = s[0..i];
        rest = s[i + 3 ..];
    }
    const is_https = std.ascii.eqlIgnoreCase(scheme, "https");
    const is_http = std.ascii.eqlIgnoreCase(scheme, "http");
    if (!is_https and !is_http) return error.InvalidUrl;
    const host = hostOf(rest);
    if (host.len == 0) return error.InvalidUrl;
    if (is_http and !isLoopback(host)) return error.InvalidUrl;
    return std.fmt.allocPrint(alloc, "{s}://{s}/api/v4", .{ if (is_http) "http" else "https", rest }) catch error.InvalidUrl;
}
