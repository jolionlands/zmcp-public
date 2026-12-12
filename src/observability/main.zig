//! zmcp-observability - one binary, three read-only observability backends:
//! Prometheus (HTTP API), Grafana (HTTP API) and Sentry (REST API). A backend's
//! tools are only listed when its env is set:
//!   Prometheus: PROMETHEUS_URL            (+ optional PROMETHEUS_TOKEN bearer)
//!   Grafana:    GRAFANA_URL + GRAFANA_TOKEN
//!   Sentry:     SENTRY_AUTH_TOKEN + SENTRY_ORG (+ SENTRY_URL, default https://sentry.io)
//! Every tool is read-only (GET only). Base URLs must be https, or http for
//! loopback/private hosts (self-hosted Prometheus is usually internal);
//! credentials in the URL are refused. Tokens are sent only as a Bearer
//! header, redirects are never followed, bodies are capped and tokens are
//! redacted from every error message.

const std = @import("std");
const mcp = @import("mcp");
const policy = @import("url_policy.zig");

const MAX_OUTPUT: usize = 64 * 1024;
const MAX_RESPONSE: usize = 8 * 1024 * 1024;
const UA_PRODUCT = "zmcp-observability/0.1.0";
const MAX_SERIES_SHOWN = 50;
const MAX_LINES = 200;
const PROM_MAX_POINTS = 11000;

const Backend = enum {
    prom,
    grafana,
    sentry,

    fn label(b: Backend) []const u8 {
        return switch (b) {
            .prom => "Prometheus",
            .grafana => "Grafana",
            .sentry => "Sentry",
        };
    }
};

// ---------------------------------------------------------------- globals

var g_environ: ?*const std.process.Environ.Map = null;
/// Test seam: when set, consulted instead of the process environment.
var g_env_override: ?*const fn (name: []const u8) ?[]const u8 = null;
/// Test seam: swappable HTTP transport.
var g_transport: *const fn (std.mem.Allocator, std.Io, Request) anyerror!Response = realTransport;

fn getEnv(name: []const u8) ?[]const u8 {
    if (g_env_override) |f| return f(name);
    const m = g_environ orelse return null;
    const v = m.get(name) orelse return null;
    if (v.len == 0) return null;
    return v;
}

pub fn main(init: std.process.Init) !void {
    g_environ = init.environ_map;
    var list: std.ArrayList(mcp.ToolDef) = .empty;
    defer list.deinit(init.gpa);
    try collectTools(init.gpa, &list);
    if (list.items.len == 0) {
        std.debug.print("zmcp-observability: no backend configured (PROMETHEUS_URL, GRAFANA_URL+GRAFANA_TOKEN, SENTRY_AUTH_TOKEN+SENTRY_ORG); no tools registered\n", .{});
    }
    try mcp.run(init.gpa, init.io, .{ .name = "zmcp-observability", .version = "0.1.0" }, list.items);
}

fn collectTools(alloc: std.mem.Allocator, list: *std.ArrayList(mcp.ToolDef)) !void {
    if (getEnv("PROMETHEUS_URL") != null) try list.appendSlice(alloc, &prom_tools);
    if (getEnv("GRAFANA_URL") != null and getEnv("GRAFANA_TOKEN") != null) try list.appendSlice(alloc, &grafana_tools);
    if (getEnv("SENTRY_AUTH_TOKEN") != null and getEnv("SENTRY_ORG") != null) try list.appendSlice(alloc, &sentry_tools);
}

// ---------------------------------------------------------------- tools

const prom_tools = [_]mcp.ToolDef{
    .{
        .name = "prom_query",
        .description = "Prometheus instant query (PromQL). Compact per-series values.",
        .input_schema_json =
        \\{"type":"object","properties":{"query":{"type":"string"},"time":{"type":"string","description":"RFC3339 or unix seconds, default now"}},"required":["query"]}
        ,
        .handler = handlePromQuery,
        .read_only = true,
    },
    .{
        .name = "prom_query_range",
        .description = "Prometheus range query. Series summarised as n/min/max/last (max 11000 points).",
        .input_schema_json =
        \\{"type":"object","properties":{"query":{"type":"string"},"start":{"type":"string","description":"RFC3339 or unix seconds"},"end":{"type":"string"},"step":{"type":"string","description":"e.g. 60 or 1m"}},"required":["query","start","end","step"]}
        ,
        .handler = handlePromRange,
        .read_only = true,
    },
    .{
        .name = "prom_series",
        .description = "Prometheus: list label sets matching a series selector.",
        .input_schema_json =
        \\{"type":"object","properties":{"match":{"type":"string","description":"selector, e.g. up{job=\"x\"}"},"start":{"type":"string"},"end":{"type":"string"},"limit":{"type":"integer","description":"default 50, max 200"}},"required":["match"]}
        ,
        .handler = handlePromSeries,
        .read_only = true,
    },
    .{
        .name = "prom_label_values",
        .description = "Prometheus: values of a label (e.g. __name__ for metric names).",
        .input_schema_json =
        \\{"type":"object","properties":{"label":{"type":"string"},"match":{"type":"string","description":"optional series selector"},"limit":{"type":"integer","description":"default 100, max 200"}},"required":["label"]}
        ,
        .handler = handlePromLabelValues,
        .read_only = true,
    },
    .{
        .name = "prom_alerts",
        .description = "Prometheus: active alerts (pending/firing).",
        .input_schema_json =
        \\{"type":"object","properties":{}}
        ,
        .handler = handlePromAlerts,
        .read_only = true,
    },
    .{
        .name = "prom_targets",
        .description = "Prometheus: scrape target health summary per job, plus unhealthy targets.",
        .input_schema_json =
        \\{"type":"object","properties":{}}
        ,
        .handler = handlePromTargets,
        .read_only = true,
    },
};

const grafana_tools = [_]mcp.ToolDef{
    .{
        .name = "grafana_search_dashboards",
        .description = "Grafana: search dashboards (uid, title, folder, tags).",
        .input_schema_json =
        \\{"type":"object","properties":{"query":{"type":"string"},"tag":{"type":"string"},"limit":{"type":"integer","description":"default 30, max 100"}}}
        ,
        .handler = handleGrafanaSearch,
        .read_only = true,
    },
    .{
        .name = "grafana_get_dashboard",
        .description = "Grafana: compact dashboard (panels with type, title, query exprs).",
        .input_schema_json =
        \\{"type":"object","properties":{"uid":{"type":"string"}},"required":["uid"]}
        ,
        .handler = handleGrafanaDashboard,
        .read_only = true,
    },
    .{
        .name = "grafana_list_datasources",
        .description = "Grafana: list datasources (uid, name, type).",
        .input_schema_json =
        \\{"type":"object","properties":{}}
        ,
        .handler = handleGrafanaDatasources,
        .read_only = true,
    },
    .{
        .name = "grafana_list_alerts",
        .description = "Grafana unified alerting rules and state (default: firing and pending).",
        .input_schema_json =
        \\{"type":"object","properties":{"state":{"type":"string","enum":["firing","pending","inactive","all"]}}}
        ,
        .handler = handleGrafanaAlerts,
        .read_only = true,
    },
};

const sentry_tools = [_]mcp.ToolDef{
    .{
        .name = "sentry_list_projects",
        .description = "Sentry: list projects in the configured organization.",
        .input_schema_json =
        \\{"type":"object","properties":{}}
        ,
        .handler = handleSentryProjects,
        .read_only = true,
    },
    .{
        .name = "sentry_list_issues",
        .description = "Sentry: list issues of a project (id, title, counts, last seen).",
        .input_schema_json =
        \\{"type":"object","properties":{"project":{"type":"string","description":"project slug"},"query":{"type":"string","description":"Sentry search, e.g. level:error"},"status":{"type":"string","enum":["unresolved","resolved","ignored"]},"limit":{"type":"integer","description":"default 20, max 100"}},"required":["project"]}
        ,
        .handler = handleSentryIssues,
        .read_only = true,
    },
    .{
        .name = "sentry_get_issue",
        .description = "Sentry: issue summary plus latest event stack trace (in-app frames).",
        .input_schema_json =
        \\{"type":"object","properties":{"issue_id":{"type":"string","description":"numeric id from sentry_list_issues"}},"required":["issue_id"]}
        ,
        .handler = handleSentryIssue,
        .read_only = true,
    },
    .{
        .name = "sentry_get_event",
        .description = "Sentry: one event (message, tags, in-app stack frames).",
        .input_schema_json =
        \\{"type":"object","properties":{"project":{"type":"string","description":"project slug"},"event_id":{"type":"string","description":"32-char hex id"}},"required":["project","event_id"]}
        ,
        .handler = handleSentryEvent,
        .read_only = true,
    },
};

// ---------------------------------------------------------------- transport

pub const Request = struct {
    url: []const u8,
    bearer: ?[]const u8 = null,
};

pub const Response = struct {
    status: u16,
    body: []const u8,
};

fn realTransport(alloc: std.mem.Allocator, io: std.Io, req: Request) anyerror!Response {
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    const ua_owned = try mcp.userAgent(alloc, io, UA_PRODUCT);
    defer alloc.free(ua_owned);

    const uri = try std.Uri.parse(req.url);
    var auth_buf: ?[]u8 = null;
    defer if (auth_buf) |b| alloc.free(b);
    var headers: [2]std.http.Header = undefined;
    var n: usize = 0;
    headers[n] = .{ .name = "Accept", .value = "application/json" };
    n += 1;
    if (req.bearer) |t| {
        auth_buf = try std.fmt.allocPrint(alloc, "Bearer {s}", .{t});
        headers[n] = .{ .name = "Authorization", .value = auth_buf.? };
        n += 1;
    }
    var r = try client.request(.GET, uri, .{
        .extra_headers = headers[0..n],
        .headers = .{ .user_agent = .{ .override = ua_owned } },
        .redirect_behavior = .unhandled,
    });
    defer r.deinit();
    try r.sendBodiless();

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try r.receiveHead(&redirect_buf);
    const status: u16 = @intFromEnum(response.head.status);
    if (status >= 300 and status < 400) return .{ .status = status, .body = "" };

    var transfer_buf: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);
    const body = reader.allocRemaining(alloc, .limited(MAX_RESPONSE + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.ResponseTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
    };
    if (body.len > MAX_RESPONSE) return error.ResponseTooLarge;
    return .{ .status = status, .body = body };
}

// ---------------------------------------------------------------- helpers

fn errResult(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) mcp.ToolResult {
    const t = std.fmt.allocPrint(alloc, fmt, args) catch "error";
    return .{ .text = t, .is_error = true };
}

fn getStr(args: std.json.Value, key: []const u8) ?[]const u8 {
    if (args != .object) return null;
    const v = args.object.get(key) orelse return null;
    if (v != .string) return null;
    const t = std.mem.trim(u8, v.string, " \t\r\n");
    return if (t.len > 0) t else null;
}

fn getInt(args: std.json.Value, key: []const u8, default: i64, lo: i64, hi: i64) i64 {
    var out = default;
    if (args == .object) {
        if (args.object.get(key)) |v| switch (v) {
            .integer => |i| out = i,
            .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e12) {
                out = @intFromFloat(f);
            },
            else => {},
        };
    }
    return std.math.clamp(out, lo, hi);
}

fn jGet(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn jStr(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string and x.string.len > 0) x.string else null;
}

fn jArr(v: ?std.json.Value) []const std.json.Value {
    const x = v orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}

/// Scalar JSON value as text (strings verbatim, numbers/bools formatted).
fn jText(alloc: std.mem.Allocator, v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| if (s.len > 0) s else null,
        .integer => |i| std.fmt.allocPrint(alloc, "{d}", .{i}) catch null,
        .float => |f| if (std.math.isFinite(f)) std.fmt.allocPrint(alloc, "{d}", .{f}) catch null else null,
        .bool => |b| if (b) "true" else "false",
        .number_string => |s| s,
        else => null,
    };
}

fn clip(alloc: std.mem.Allocator, s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return std.fmt.allocPrint(alloc, "{s}...", .{s[0..end]}) catch s[0..end];
}

/// Collapse runs of whitespace (incl. newlines) to single spaces.
fn squash(alloc: std.mem.Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var prev_space = true;
    for (s) |c| {
        if (std.ascii.isWhitespace(c)) {
            if (!prev_space) out.append(alloc, ' ') catch return s;
            prev_space = true;
        } else {
            out.append(alloc, c) catch return s;
            prev_space = false;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
    return out.items;
}

fn one(alloc: std.mem.Allocator, s: []const u8, max: usize) []const u8 {
    return clip(alloc, squash(alloc, s), max);
}

fn capOutput(alloc: std.mem.Allocator, s: []const u8) []const u8 {
    if (s.len <= MAX_OUTPUT) return s;
    var end: usize = MAX_OUTPUT;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return std.fmt.allocPrint(alloc, "{s}\n[output truncated at {d} bytes; narrow the query]", .{ s[0..end], MAX_OUTPUT }) catch s[0..end];
}

fn ok(alloc: std.mem.Allocator, out: *std.ArrayList(u8)) mcp.ToolResult {
    return .{ .text = capOutput(alloc, out.items) };
}

fn pctEncode(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(alloc, c);
        } else {
            try out.append(alloc, '%');
            try out.append(alloc, hex[c >> 4]);
            try out.append(alloc, hex[c & 15]);
        }
    }
}

/// Builds "<base><path>?k=v&k=v" with percent-encoded values.
const Url = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    has_q: bool = false,

    fn init(alloc: std.mem.Allocator, base: []const u8, path: []const u8) !Url {
        var u: Url = .{ .alloc = alloc };
        try u.buf.appendSlice(alloc, base);
        try u.buf.appendSlice(alloc, path);
        return u;
    }
    /// Path segment (encoded).
    fn seg(u: *Url, s: []const u8) !void {
        try pctEncode(u.alloc, &u.buf, s);
    }
    fn lit(u: *Url, s: []const u8) !void {
        try u.buf.appendSlice(u.alloc, s);
    }
    fn q(u: *Url, key: []const u8, val: []const u8) !void {
        try u.buf.append(u.alloc, if (u.has_q) '&' else '?');
        u.has_q = true;
        try u.buf.appendSlice(u.alloc, key);
        try u.buf.append(u.alloc, '=');
        try pctEncode(u.alloc, &u.buf, val);
    }
    fn qInt(u: *Url, key: []const u8, val: i64) !void {
        var b: [24]u8 = undefined;
        try u.q(key, std.fmt.bufPrint(&b, "{d}", .{val}) catch unreachable);
    }
    fn done(u: *Url) []const u8 {
        return u.buf.items;
    }
};

fn validSlug(s: []const u8) bool {
    if (s.len == 0 or s.len > 100) return false;
    var all_dots = true;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
        if (c != '.') all_dots = false;
    }
    return !all_dots;
}

fn validTimeArg(s: []const u8) bool {
    if (s.len == 0 or s.len > 40) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == ':' or c == '+' or c == '-')) return false;
    }
    return true;
}

// ---------------------------------------------------------------- config + HTTP

const Cfg = struct {
    base: []const u8,
    token: ?[]const u8 = null,
    org: []const u8 = "",
};

/// Reason a base URL is refused, or null. https any host; http only for
/// loopback/private/intranet hosts; no credentials, query or fragment.
fn checkBaseUrl(url: []const u8) ?[]const u8 {
    if (std.mem.indexOfAny(u8, url, "?#") != null) return "must not contain a query or fragment";
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return policy.check(.{ .allow_local = true }, url);
    if (std.ascii.startsWithIgnoreCase(url, "http://")) {
        const r = policy.check(.{}, url) orelse return "plain http is only allowed for loopback/private hosts; use https";
        if (std.mem.eql(u8, r, policy.LOCAL_MSG)) return null;
        return r;
    }
    return "scheme must be https (or http for loopback/private hosts)";
}

fn baseFromEnv(alloc: std.mem.Allocator, env_name: []const u8, default: ?[]const u8, err_out: *?mcp.ToolResult) ?[]const u8 {
    const raw = getEnv(env_name) orelse default orelse {
        err_out.* = errResult(alloc, "{s} is not set", .{env_name});
        return null;
    };
    var u = std.mem.trim(u8, raw, " \t\r\n");
    while (u.len > 0 and u[u.len - 1] == '/') u = u[0 .. u.len - 1];
    if (checkBaseUrl(u)) |why| {
        err_out.* = errResult(alloc, "{s} refused: {s}", .{ env_name, why });
        return null;
    }
    return u;
}

fn cfgFor(alloc: std.mem.Allocator, be: Backend, err_out: *?mcp.ToolResult) ?Cfg {
    switch (be) {
        .prom => {
            const base = baseFromEnv(alloc, "PROMETHEUS_URL", null, err_out) orelse return null;
            return .{ .base = base, .token = getEnv("PROMETHEUS_TOKEN") };
        },
        .grafana => {
            const base = baseFromEnv(alloc, "GRAFANA_URL", null, err_out) orelse return null;
            const tok = getEnv("GRAFANA_TOKEN") orelse {
                err_out.* = errResult(alloc, "GRAFANA_TOKEN is not set", .{});
                return null;
            };
            return .{ .base = base, .token = tok };
        },
        .sentry => {
            const base = baseFromEnv(alloc, "SENTRY_URL", "https://sentry.io", err_out) orelse return null;
            const tok = getEnv("SENTRY_AUTH_TOKEN") orelse {
                err_out.* = errResult(alloc, "SENTRY_AUTH_TOKEN is not set", .{});
                return null;
            };
            const org = getEnv("SENTRY_ORG") orelse {
                err_out.* = errResult(alloc, "SENTRY_ORG is not set", .{});
                return null;
            };
            if (!validSlug(org)) {
                err_out.* = errResult(alloc, "SENTRY_ORG is not a valid organization slug", .{});
                return null;
            }
            return .{ .base = base, .token = tok, .org = org };
        },
    }
}

/// Remove every occurrence of the token from upstream text.
fn redact(alloc: std.mem.Allocator, s: []const u8, token: ?[]const u8) []const u8 {
    const t = token orelse return s;
    if (t.len == 0) return s;
    const n = std.mem.replacementSize(u8, s, t, "***");
    const out = alloc.alloc(u8, n) catch return "";
    _ = std.mem.replace(u8, s, t, "***", out);
    return out;
}

fn upstreamMessage(alloc: std.mem.Allocator, body: []const u8, token: ?[]const u8) []const u8 {
    var msg: []const u8 = body;
    if (std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{})) |v| {
        if (jStr(jGet(v, "error"))) |e| msg = e else if (jStr(jGet(v, "message"))) |m| msg = m else if (jStr(jGet(v, "detail"))) |d| msg = d;
    } else |_| {}
    return one(alloc, redact(alloc, msg, token), 300);
}

fn mapHttpError(alloc: std.mem.Allocator, be: Backend, cfg: Cfg, status: u16, body: []const u8) mcp.ToolResult {
    const l = be.label();
    return switch (status) {
        401, 403 => errResult(alloc, "{s}: authentication/permission failed (HTTP {d}); check the token and its scopes", .{ l, status }),
        404 => errResult(alloc, "{s}: not found (HTTP 404); check the id/slug or the base URL", .{l}),
        429 => errResult(alloc, "{s}: rate limited (HTTP 429); retry later", .{l}),
        300...399 => errResult(alloc, "{s}: unexpected redirect (HTTP {d}) refused; point the URL at the final host", .{ l, status }),
        else => errResult(alloc, "{s}: HTTP {d}: {s}", .{ l, status, upstreamMessage(alloc, body, cfg.token) }),
    };
}

/// GET `url`, parse JSON. On failure `err_out` holds the (secret-free) result.
fn fetchJson(alloc: std.mem.Allocator, io: std.Io, be: Backend, cfg: Cfg, url: []const u8, err_out: *?mcp.ToolResult) ?std.json.Value {
    const resp = g_transport(alloc, io, .{ .url = url, .bearer = cfg.token }) catch |e| {
        err_out.* = errResult(alloc, "{s}: request failed: {s}", .{ be.label(), @errorName(e) });
        return null;
    };
    if (resp.status < 200 or resp.status >= 300) {
        err_out.* = mapHttpError(alloc, be, cfg, resp.status, resp.body);
        return null;
    }
    return std.json.parseFromSliceLeaky(std.json.Value, alloc, resp.body, .{}) catch {
        err_out.* = errResult(alloc, "{s}: invalid JSON response", .{be.label()});
        return null;
    };
}

// ---------------------------------------------------------------- Prometheus

/// Unwraps the Prometheus envelope, returning `data`.
fn promData(alloc: std.mem.Allocator, cfg: Cfg, root: std.json.Value, err_out: *?mcp.ToolResult) ?std.json.Value {
    const st = jStr(jGet(root, "status")) orelse "";
    if (!std.mem.eql(u8, st, "success")) {
        const e = jStr(jGet(root, "error")) orelse "unknown error";
        err_out.* = errResult(alloc, "Prometheus: {s}", .{one(alloc, redact(alloc, e, cfg.token), 300)});
        return null;
    }
    return jGet(root, "data") orelse .null;
}

fn promCall(alloc: std.mem.Allocator, io: std.Io, url: *Url, cfg: Cfg, err_out: *?mcp.ToolResult) ?std.json.Value {
    const root = fetchJson(alloc, io, .prom, cfg, url.done(), err_out) orelse return null;
    return promData(alloc, cfg, root, err_out);
}

fn writeMetric(alloc: std.mem.Allocator, out: *std.ArrayList(u8), m: std.json.Value) !void {
    if (m != .object) {
        try out.appendSlice(alloc, "{}");
        return;
    }
    const name = jStr(m.object.get("__name__")) orelse "";
    try out.appendSlice(alloc, name);
    try out.append(alloc, '{');
    var first = true;
    for (m.object.keys(), m.object.values()) |k, v| {
        if (std.mem.eql(u8, k, "__name__")) continue;
        if (v != .string) continue;
        if (!first) try out.append(alloc, ',');
        first = false;
        try out.print(alloc, "{s}=\"{s}\"", .{ k, clip(alloc, v.string, 80) });
    }
    try out.append(alloc, '}');
}

/// Value pair [ts, "val"] -> val string.
fn pairVal(p: std.json.Value) ?[]const u8 {
    if (p != .array or p.array.items.len < 2) return null;
    const v = p.array.items[1];
    return if (v == .string) v.string else null;
}

fn writeMatrix(alloc: std.mem.Allocator, out: *std.ArrayList(u8), result: []const std.json.Value) !void {
    try out.print(alloc, "{d} series\n", .{result.len});
    for (result, 0..) |s, i| {
        if (i >= MAX_SERIES_SHOWN) {
            try out.print(alloc, "... {d} more series omitted (narrow the query)\n", .{result.len - i});
            break;
        }
        try writeMetric(alloc, out, jGet(s, "metric") orelse .null);
        const vals = jArr(jGet(s, "values"));
        var minv: ?f64 = null;
        var maxv: ?f64 = null;
        var mins: []const u8 = "";
        var maxs: []const u8 = "";
        var last: []const u8 = "";
        for (vals) |p| {
            const vs = pairVal(p) orelse continue;
            last = vs;
            const f = std.fmt.parseFloat(f64, vs) catch continue;
            if (std.math.isNan(f)) continue;
            if (minv == null or f < minv.?) {
                minv = f;
                mins = vs;
            }
            if (maxv == null or f > maxv.?) {
                maxv = f;
                maxs = vs;
            }
        }
        try out.print(alloc, "  n={d} min={s} max={s} last={s}\n", .{ vals.len, if (mins.len > 0) mins else "-", if (maxs.len > 0) maxs else "-", if (last.len > 0) last else "-" });
    }
}

fn writeVector(alloc: std.mem.Allocator, out: *std.ArrayList(u8), result: []const std.json.Value) !void {
    try out.print(alloc, "{d} series\n", .{result.len});
    for (result, 0..) |s, i| {
        if (i >= 100) {
            try out.print(alloc, "... {d} more series omitted (narrow the query)\n", .{result.len - i});
            break;
        }
        try writeMetric(alloc, out, jGet(s, "metric") orelse .null);
        try out.print(alloc, " {s}\n", .{pairVal(jGet(s, "value") orelse .null) orelse "?"});
    }
}

fn renderPromResult(alloc: std.mem.Allocator, data: std.json.Value) !mcp.ToolResult {
    var out: std.ArrayList(u8) = .empty;
    const rt = jStr(jGet(data, "resultType")) orelse "";
    const result = jGet(data, "result") orelse .null;
    if (std.mem.eql(u8, rt, "vector")) {
        try writeVector(alloc, &out, jArr(result));
    } else if (std.mem.eql(u8, rt, "matrix")) {
        try writeMatrix(alloc, &out, jArr(result));
    } else if (std.mem.eql(u8, rt, "scalar") or std.mem.eql(u8, rt, "string")) {
        try out.print(alloc, "{s}: {s}\n", .{ rt, pairVal(result) orelse "?" });
    } else {
        return errResult(alloc, "Prometheus: unexpected result type '{s}'", .{rt});
    }
    return ok(alloc, &out);
}

fn handlePromQuery(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .prom, &e) orelse return e.?;
    const query = getStr(args, "query") orelse return errResult(alloc, "query: PromQL expression required", .{});
    var u = try Url.init(alloc, cfg.base, "/api/v1/query");
    try u.q("query", query);
    if (getStr(args, "time")) |t| {
        if (!validTimeArg(t)) return errResult(alloc, "time: use RFC3339 or unix seconds", .{});
        try u.q("time", t);
    }
    const data = promCall(alloc, io, &u, cfg, &e) orelse return e.?;
    return renderPromResult(alloc, data);
}

fn parseStepSeconds(s: []const u8) ?f64 {
    if (s.len == 0) return null;
    const unit = s[s.len - 1];
    if (std.ascii.isDigit(unit) or unit == '.') {
        const f = std.fmt.parseFloat(f64, s) catch return null;
        return if (std.math.isFinite(f)) f else null;
    }
    const mult: f64 = switch (unit) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        'w' => 604800,
        else => return null,
    };
    const f = std.fmt.parseFloat(f64, s[0 .. s.len - 1]) catch return null;
    return if (std.math.isFinite(f)) f * mult else null;
}

fn handlePromRange(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .prom, &e) orelse return e.?;
    const query = getStr(args, "query") orelse return errResult(alloc, "query: PromQL expression required", .{});
    const start = getStr(args, "start") orelse return errResult(alloc, "start: required (RFC3339 or unix seconds)", .{});
    const end = getStr(args, "end") orelse return errResult(alloc, "end: required (RFC3339 or unix seconds)", .{});
    const step = getStr(args, "step") orelse return errResult(alloc, "step: required (seconds or duration like 1m)", .{});
    if (!validTimeArg(start) or !validTimeArg(end)) return errResult(alloc, "start/end: use RFC3339 or unix seconds", .{});
    if (!validTimeArg(step)) return errResult(alloc, "step: use seconds or a duration like 30s, 5m", .{});
    const step_s = parseStepSeconds(step) orelse return errResult(alloc, "step: use seconds or a duration like 30s, 5m", .{});
    if (step_s <= 0) return errResult(alloc, "step must be positive", .{});
    const sf = std.fmt.parseFloat(f64, start) catch null;
    const ef = std.fmt.parseFloat(f64, end) catch null;
    if (sf != null and ef != null and std.math.isFinite(sf.?) and std.math.isFinite(ef.?)) {
        if (ef.? < sf.?) return errResult(alloc, "end must not be before start", .{});
        if ((ef.? - sf.?) / step_s > PROM_MAX_POINTS) {
            return errResult(alloc, "range would return more than {d} points per series; increase step or shorten the range", .{PROM_MAX_POINTS});
        }
    }
    var u = try Url.init(alloc, cfg.base, "/api/v1/query_range");
    try u.q("query", query);
    try u.q("start", start);
    try u.q("end", end);
    try u.q("step", step);
    const data = promCall(alloc, io, &u, cfg, &e) orelse return e.?;
    return renderPromResult(alloc, data);
}

fn handlePromSeries(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .prom, &e) orelse return e.?;
    const match = getStr(args, "match") orelse return errResult(alloc, "match: series selector required", .{});
    const limit = getInt(args, "limit", 50, 1, 200);
    var u = try Url.init(alloc, cfg.base, "/api/v1/series");
    try u.q("match%5B%5D", match);
    for ([_][]const u8{ "start", "end" }) |k| {
        if (getStr(args, k)) |t| {
            if (!validTimeArg(t)) return errResult(alloc, "{s}: use RFC3339 or unix seconds", .{k});
            try u.q(k, t);
        }
    }
    try u.qInt("limit", limit + 1);
    const data = promCall(alloc, io, &u, cfg, &e) orelse return e.?;
    const items = jArr(data);
    var out: std.ArrayList(u8) = .empty;
    const shown: usize = @min(items.len, @as(usize, @intCast(limit)));
    try out.print(alloc, "{d}{s} series\n", .{ shown, if (items.len > shown) "+" else "" });
    for (items[0..shown]) |s| {
        try writeMetric(alloc, &out, s);
        try out.append(alloc, '\n');
    }
    if (items.len > shown) try out.appendSlice(alloc, "... more series exist; narrow the selector or raise limit\n");
    return ok(alloc, &out);
}

fn validLabelName(s: []const u8) bool {
    if (s.len == 0 or s.len > 100) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == ':')) return false;
    return true;
}

fn handlePromLabelValues(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .prom, &e) orelse return e.?;
    const label = getStr(args, "label") orelse return errResult(alloc, "label: required", .{});
    if (!validLabelName(label)) return errResult(alloc, "label: invalid label name", .{});
    const limit = getInt(args, "limit", 100, 1, 200);
    var u = try Url.init(alloc, cfg.base, "/api/v1/label/");
    try u.seg(label);
    try u.lit("/values");
    if (getStr(args, "match")) |m| try u.q("match%5B%5D", m);
    const data = promCall(alloc, io, &u, cfg, &e) orelse return e.?;
    const items = jArr(data);
    var out: std.ArrayList(u8) = .empty;
    const shown: usize = @min(items.len, @as(usize, @intCast(limit)));
    try out.print(alloc, "{d} values for {s}\n", .{ items.len, label });
    for (items[0..shown]) |v| {
        if (v == .string) try out.print(alloc, "{s}\n", .{clip(alloc, v.string, 200)});
    }
    if (items.len > shown) try out.print(alloc, "... {d} more (raise limit or add match)\n", .{items.len - shown});
    return ok(alloc, &out);
}

fn writeLabels(alloc: std.mem.Allocator, out: *std.ArrayList(u8), labels: ?std.json.Value, skip: []const u8) !void {
    const l = labels orelse return;
    if (l != .object) return;
    var first = true;
    for (l.object.keys(), l.object.values()) |k, v| {
        if (std.mem.eql(u8, k, skip) or v != .string) continue;
        try out.appendSlice(alloc, if (first) "{" else ",");
        first = false;
        try out.print(alloc, "{s}=\"{s}\"", .{ k, clip(alloc, v.string, 80) });
    }
    if (!first) try out.append(alloc, '}');
}

fn handlePromAlerts(alloc: std.mem.Allocator, io: std.Io, _: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .prom, &e) orelse return e.?;
    var u = try Url.init(alloc, cfg.base, "/api/v1/alerts");
    const data = promCall(alloc, io, &u, cfg, &e) orelse return e.?;
    const alerts = jArr(jGet(data, "alerts"));
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{d} alerts\n", .{alerts.len});
    for (alerts, 0..) |a, i| {
        if (i >= MAX_LINES) {
            try out.print(alloc, "... {d} more omitted\n", .{alerts.len - i});
            break;
        }
        const labels = jGet(a, "labels");
        const name = if (labels) |l| jStr(jGet(l, "alertname")) orelse "(unnamed)" else "(unnamed)";
        try out.print(alloc, "{s} {s}", .{ jStr(jGet(a, "state")) orelse "?", name });
        try writeLabels(alloc, &out, labels, "alertname");
        if (jStr(jGet(a, "activeAt"))) |t| try out.print(alloc, " since {s}", .{t});
        if (jGet(a, "annotations")) |an| {
            if (jStr(jGet(an, "summary")) orelse jStr(jGet(an, "description"))) |s| try out.print(alloc, " - {s}", .{one(alloc, s, 200)});
        }
        try out.append(alloc, '\n');
    }
    return ok(alloc, &out);
}

fn handlePromTargets(alloc: std.mem.Allocator, io: std.Io, _: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .prom, &e) orelse return e.?;
    var u = try Url.init(alloc, cfg.base, "/api/v1/targets");
    try u.q("state", "active");
    const data = promCall(alloc, io, &u, cfg, &e) orelse return e.?;
    const targets = jArr(jGet(data, "activeTargets"));

    const JobCount = struct { up: usize = 0, down: usize = 0, unknown: usize = 0 };
    var jobs: std.StringArrayHashMapUnmanaged(JobCount) = .empty;
    var up_total: usize = 0;
    for (targets) |t| {
        const job = (if (jGet(t, "labels")) |l| jStr(jGet(l, "job")) else null) orelse jStr(jGet(t, "scrapePool")) orelse "(none)";
        const gop = try jobs.getOrPut(alloc, job);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const h = jStr(jGet(t, "health")) orelse "unknown";
        if (std.mem.eql(u8, h, "up")) {
            gop.value_ptr.up += 1;
            up_total += 1;
        } else if (std.mem.eql(u8, h, "down")) {
            gop.value_ptr.down += 1;
        } else gop.value_ptr.unknown += 1;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{d} targets, {d} up\n", .{ targets.len, up_total });
    for (jobs.keys(), jobs.values(), 0..) |k, v, i| {
        if (i >= MAX_LINES) break;
        try out.print(alloc, "job {s}: {d} up, {d} down", .{ k, v.up, v.down });
        if (v.unknown > 0) try out.print(alloc, ", {d} unknown", .{v.unknown});
        try out.append(alloc, '\n');
    }
    var shown: usize = 0;
    var bad: usize = 0;
    for (targets) |t| {
        const h = jStr(jGet(t, "health")) orelse "unknown";
        if (std.mem.eql(u8, h, "up")) continue;
        bad += 1;
        if (shown >= 30) continue;
        if (shown == 0) try out.appendSlice(alloc, "unhealthy:\n");
        shown += 1;
        const labels = jGet(t, "labels");
        const job = (if (labels) |l| jStr(jGet(l, "job")) else null) orelse "?";
        const inst = (if (labels) |l| jStr(jGet(l, "instance")) else null) orelse "?";
        try out.print(alloc, "  {s} {s}/{s}", .{ h, job, inst });
        if (jStr(jGet(t, "lastError"))) |le| try out.print(alloc, ": {s}", .{one(alloc, redact(alloc, le, cfg.token), 160)});
        try out.append(alloc, '\n');
    }
    if (bad > shown) try out.print(alloc, "  ... {d} more unhealthy\n", .{bad - shown});
    return ok(alloc, &out);
}

// ---------------------------------------------------------------- Grafana

fn handleGrafanaSearch(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .grafana, &e) orelse return e.?;
    const limit = getInt(args, "limit", 30, 1, 100);
    var u = try Url.init(alloc, cfg.base, "/api/search");
    try u.q("type", "dash-db");
    if (getStr(args, "query")) |q| try u.q("query", q);
    if (getStr(args, "tag")) |t| try u.q("tag", t);
    try u.qInt("limit", limit);
    const root = fetchJson(alloc, io, .grafana, cfg, u.done(), &e) orelse return e.?;
    const items = jArr(root);
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{d} dashboards\n", .{items.len});
    for (items) |d| {
        try out.print(alloc, "{s} | {s} | {s}", .{ jStr(jGet(d, "uid")) orelse "?", one(alloc, jStr(jGet(d, "title")) orelse "?", 120), jStr(jGet(d, "folderTitle")) orelse "General" });
        const tags = jArr(jGet(d, "tags"));
        if (tags.len > 0) {
            try out.appendSlice(alloc, " | ");
            for (tags, 0..) |t, i| {
                if (t != .string) continue;
                if (i > 0) try out.append(alloc, ',');
                try out.appendSlice(alloc, clip(alloc, t.string, 40));
            }
        }
        try out.append(alloc, '\n');
    }
    return ok(alloc, &out);
}

fn dsName(alloc: std.mem.Allocator, ds: ?std.json.Value) ?[]const u8 {
    const d = ds orelse return null;
    if (d == .string) return if (d.string.len > 0) d.string else null;
    if (d == .object) {
        const uid = jStr(d.object.get("uid")) orelse return null;
        if (jStr(d.object.get("type"))) |t| return std.fmt.allocPrint(alloc, "{s}:{s}", .{ t, uid }) catch uid;
        return uid;
    }
    return null;
}

fn writePanels(alloc: std.mem.Allocator, out: *std.ArrayList(u8), panels: []const std.json.Value, depth: u8, count: *usize) !void {
    for (panels) |p| {
        if (count.* >= 100) return;
        const ty = jStr(jGet(p, "type")) orelse "?";
        const title = jStr(jGet(p, "title")) orelse "(untitled)";
        count.* += 1;
        try out.print(alloc, "- [{s}] {s}", .{ ty, one(alloc, title, 120) });
        if (dsName(alloc, jGet(p, "datasource"))) |ds| try out.print(alloc, " (ds {s})", .{ds});
        try out.append(alloc, '\n');
        for (jArr(jGet(p, "targets"))) |t| {
            const keys = [_][]const u8{ "expr", "expression", "rawSql", "query", "rawQuery", "target", "queryText" };
            for (keys) |k| {
                if (jStr(jGet(t, k))) |q| {
                    try out.print(alloc, "    {s}: {s}\n", .{ jStr(jGet(t, "refId")) orelse "-", one(alloc, q, 300) });
                    break;
                }
            }
        }
        if (depth < 3) {
            try writePanels(alloc, out, jArr(jGet(p, "panels")), depth + 1, count);
        }
    }
}

fn handleGrafanaDashboard(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .grafana, &e) orelse return e.?;
    const uid = getStr(args, "uid") orelse return errResult(alloc, "uid: dashboard uid required", .{});
    if (!validSlug(uid)) return errResult(alloc, "uid: invalid dashboard uid", .{});
    var u = try Url.init(alloc, cfg.base, "/api/dashboards/uid/");
    try u.seg(uid);
    const root = fetchJson(alloc, io, .grafana, cfg, u.done(), &e) orelse return e.?;
    const dash = jGet(root, "dashboard") orelse return errResult(alloc, "Grafana: no dashboard in response", .{});
    const meta = jGet(root, "meta");
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{s} (uid {s})", .{ one(alloc, jStr(jGet(dash, "title")) orelse "?", 160), jStr(jGet(dash, "uid")) orelse uid });
    if (meta) |m| if (jStr(jGet(m, "folderTitle"))) |f| try out.print(alloc, " folder={s}", .{f});
    try out.append(alloc, '\n');
    const tags = jArr(jGet(dash, "tags"));
    if (tags.len > 0) {
        try out.appendSlice(alloc, "tags: ");
        for (tags, 0..) |t, i| {
            if (t != .string) continue;
            if (i > 0) try out.appendSlice(alloc, ", ");
            try out.appendSlice(alloc, clip(alloc, t.string, 40));
        }
        try out.append(alloc, '\n');
    }
    if (jGet(dash, "templating")) |tp| {
        const vars = jArr(jGet(tp, "list"));
        if (vars.len > 0) {
            try out.appendSlice(alloc, "variables: ");
            for (vars, 0..) |v, i| {
                if (i > 0) try out.appendSlice(alloc, ", ");
                try out.appendSlice(alloc, jStr(jGet(v, "name")) orelse "?");
            }
            try out.append(alloc, '\n');
        }
    }
    var count: usize = 0;
    try writePanels(alloc, &out, jArr(jGet(dash, "panels")), 0, &count);
    // legacy row-based layout
    for (jArr(jGet(dash, "rows"))) |r| try writePanels(alloc, &out, jArr(jGet(r, "panels")), 1, &count);
    if (count >= 100) try out.appendSlice(alloc, "... panel list truncated at 100\n");
    return ok(alloc, &out);
}

fn handleGrafanaDatasources(alloc: std.mem.Allocator, io: std.Io, _: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .grafana, &e) orelse return e.?;
    var u = try Url.init(alloc, cfg.base, "/api/datasources");
    const root = fetchJson(alloc, io, .grafana, cfg, u.done(), &e) orelse return e.?;
    const items = jArr(root);
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{d} datasources\n", .{items.len});
    for (items, 0..) |d, i| {
        if (i >= MAX_LINES) break;
        const is_def = if (jGet(d, "isDefault")) |x| x == .bool and x.bool else false;
        try out.print(alloc, "{s} | {s} | {s}{s}\n", .{
            jStr(jGet(d, "uid")) orelse "?",
            one(alloc, jStr(jGet(d, "name")) orelse "?", 100),
            jStr(jGet(d, "type")) orelse "?",
            if (is_def) " | default" else "",
        });
    }
    return ok(alloc, &out);
}

fn handleGrafanaAlerts(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .grafana, &e) orelse return e.?;
    const want = getStr(args, "state") orelse "";
    const known = [_][]const u8{ "firing", "pending", "inactive", "all" };
    if (want.len > 0) {
        var okk = false;
        for (known) |k| if (std.mem.eql(u8, k, want)) {
            okk = true;
        };
        if (!okk) return errResult(alloc, "state: one of firing, pending, inactive, all", .{});
    }
    var u = try Url.init(alloc, cfg.base, "/api/prometheus/grafana/api/v1/rules");
    const root = fetchJson(alloc, io, .grafana, cfg, u.done(), &e) orelse return e.?;
    const data = promData(alloc, cfg, root, &e) orelse return e.?;
    var out: std.ArrayList(u8) = .empty;
    var total: usize = 0;
    var shown: usize = 0;
    for (jArr(jGet(data, "groups"))) |g| {
        for (jArr(jGet(g, "rules"))) |r| {
            total += 1;
            const st = jStr(jGet(r, "state")) orelse "?";
            const pass = if (want.len == 0)
                (std.mem.eql(u8, st, "firing") or std.mem.eql(u8, st, "pending"))
            else
                (std.mem.eql(u8, want, "all") or std.mem.eql(u8, want, st));
            if (!pass) continue;
            if (shown >= MAX_LINES) {
                shown += 1;
                continue;
            }
            shown += 1;
            try out.print(alloc, "{s} | {s}/{s} | {s} | health={s}\n", .{
                st,
                jStr(jGet(g, "file")) orelse "?",
                jStr(jGet(g, "name")) orelse "?",
                one(alloc, jStr(jGet(r, "name")) orelse "?", 120),
                jStr(jGet(r, "health")) orelse "?",
            });
            const al = jArr(jGet(r, "alerts"));
            for (al, 0..) |a, i| {
                if (i >= 5) {
                    try out.print(alloc, "    ... {d} more instances\n", .{al.len - i});
                    break;
                }
                try out.appendSlice(alloc, "    ");
                try out.appendSlice(alloc, jStr(jGet(a, "state")) orelse "?");
                try writeLabels(alloc, &out, jGet(a, "labels"), "alertname");
                if (jStr(jGet(a, "activeAt"))) |t| try out.print(alloc, " since {s}", .{t});
                try out.append(alloc, '\n');
            }
        }
    }
    if (shown > MAX_LINES) try out.print(alloc, "... {d} more rules omitted\n", .{shown - MAX_LINES});
    const head = try std.fmt.allocPrint(alloc, "{d} of {d} rules shown\n", .{ @min(shown, MAX_LINES), total });
    const full = try std.fmt.allocPrint(alloc, "{s}{s}", .{ head, out.items });
    return .{ .text = capOutput(alloc, full) };
}

// ---------------------------------------------------------------- Sentry

fn sentryOrgPath(alloc: std.mem.Allocator, cfg: Cfg, tail_before: []const u8) !Url {
    var u = try Url.init(alloc, cfg.base, "/api/0/organizations/");
    try u.seg(cfg.org);
    try u.lit(tail_before);
    return u;
}

fn handleSentryProjects(alloc: std.mem.Allocator, io: std.Io, _: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .sentry, &e) orelse return e.?;
    var u = try sentryOrgPath(alloc, cfg, "/projects/");
    const root = fetchJson(alloc, io, .sentry, cfg, u.done(), &e) orelse return e.?;
    const items = jArr(root);
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{d} projects\n", .{items.len});
    for (items, 0..) |p, i| {
        if (i >= MAX_LINES) {
            try out.print(alloc, "... {d} more omitted\n", .{items.len - i});
            break;
        }
        try out.print(alloc, "{s} | {s} | {s}\n", .{ jStr(jGet(p, "slug")) orelse "?", one(alloc, jStr(jGet(p, "name")) orelse "?", 100), jStr(jGet(p, "platform")) orelse "-" });
    }
    return ok(alloc, &out);
}

fn handleSentryIssues(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .sentry, &e) orelse return e.?;
    const project = getStr(args, "project") orelse return errResult(alloc, "project: slug required", .{});
    if (!validSlug(project)) return errResult(alloc, "project: invalid slug", .{});
    const limit = getInt(args, "limit", 20, 1, 100);
    var q: std.ArrayList(u8) = .empty;
    if (getStr(args, "status")) |s| {
        const allowed = [_][]const u8{ "unresolved", "resolved", "ignored" };
        var found = false;
        for (allowed) |a| if (std.mem.eql(u8, a, s)) {
            found = true;
        };
        if (!found) return errResult(alloc, "status: one of unresolved, resolved, ignored", .{});
        try q.print(alloc, "is:{s}", .{s});
    }
    if (getStr(args, "query")) |uq| {
        if (q.items.len > 0) try q.append(alloc, ' ');
        try q.appendSlice(alloc, uq);
    }
    var u = try Url.init(alloc, cfg.base, "/api/0/projects/");
    try u.seg(cfg.org);
    try u.lit("/");
    try u.seg(project);
    try u.lit("/issues/");
    if (q.items.len > 0) try u.q("query", q.items);
    try u.qInt("limit", limit);
    const root = fetchJson(alloc, io, .sentry, cfg, u.done(), &e) orelse return e.?;
    const items = jArr(root);
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{d} issues\n", .{items.len});
    for (items) |it| {
        try out.print(alloc, "{s} | {s} | {s} | {s} | events={s} users={s} | {s}", .{
            jText(alloc, jGet(it, "id")) orelse "?",
            jStr(jGet(it, "shortId")) orelse "?",
            jStr(jGet(it, "level")) orelse "?",
            jStr(jGet(it, "status")) orelse "?",
            jText(alloc, jGet(it, "count")) orelse "?",
            jText(alloc, jGet(it, "userCount")) orelse "?",
            one(alloc, jStr(jGet(it, "title")) orelse "?", 160),
        });
        if (jStr(jGet(it, "culprit"))) |c| try out.print(alloc, " | {s}", .{one(alloc, c, 100)});
        if (jStr(jGet(it, "lastSeen"))) |t| try out.print(alloc, " | last {s}", .{t});
        try out.append(alloc, '\n');
    }
    return ok(alloc, &out);
}

fn writeFrame(alloc: std.mem.Allocator, out: *std.ArrayList(u8), f: std.json.Value) !void {
    const file = jStr(jGet(f, "filename")) orelse jStr(jGet(f, "absPath")) orelse jStr(jGet(f, "module")) orelse "?";
    try out.print(alloc, "    {s}", .{clip(alloc, file, 160)});
    if (jText(alloc, jGet(f, "lineNo"))) |ln| try out.print(alloc, ":{s}", .{ln});
    if (jStr(jGet(f, "function"))) |fn_name| try out.print(alloc, " in {s}", .{clip(alloc, fn_name, 100)});
    try out.append(alloc, '\n');
}

/// Exceptions with in-app frames only (innermost first, max 8 per exception).
fn writeExceptions(alloc: std.mem.Allocator, out: *std.ArrayList(u8), event: std.json.Value) !void {
    for (jArr(jGet(event, "entries"))) |en| {
        const ty = jStr(jGet(en, "type")) orelse continue;
        if (!std.mem.eql(u8, ty, "exception")) continue;
        const data = jGet(en, "data") orelse continue;
        const vals = jArr(jGet(data, "values"));
        for (vals, 0..) |ex, xi| {
            if (xi >= 3) {
                try out.print(alloc, "  ... {d} more exceptions\n", .{vals.len - xi});
                break;
            }
            try out.print(alloc, "  {s}: {s}\n", .{ jStr(jGet(ex, "type")) orelse "Exception", one(alloc, jStr(jGet(ex, "value")) orelse "", 300) });
            const frames = jArr(if (jGet(ex, "stacktrace")) |st| jGet(st, "frames") else null);
            var n_in: usize = 0;
            for (frames) |f| {
                if (if (jGet(f, "inApp")) |b| b == .bool and b.bool else false) n_in += 1;
            }
            const in_app_only = n_in > 0;
            var shown: usize = 0;
            var idx = frames.len;
            while (idx > 0 and shown < 8) {
                idx -= 1;
                const f = frames[idx];
                const is_in = if (jGet(f, "inApp")) |b| b == .bool and b.bool else false;
                if (in_app_only and !is_in) continue;
                if (shown == 0) try out.print(alloc, "  {s} frames (innermost first):\n", .{if (in_app_only) "in-app" else "all (none flagged in-app)"});
                try writeFrame(alloc, out, f);
                if (shown == 0) {
                    if (jStr(jGet(f, "context_line"))) |cl| try out.print(alloc, "      > {s}\n", .{one(alloc, cl, 200)});
                }
                shown += 1;
            }
            const total = if (in_app_only) n_in else frames.len;
            if (total > shown) try out.print(alloc, "    ... {d} more frames\n", .{total - shown});
        }
    }
}

fn writeEvent(alloc: std.mem.Allocator, out: *std.ArrayList(u8), ev: std.json.Value) !void {
    try out.print(alloc, "event {s}", .{jStr(jGet(ev, "eventID")) orelse jStr(jGet(ev, "id")) orelse "?"});
    if (jStr(jGet(ev, "dateCreated"))) |d| try out.print(alloc, " at {s}", .{d});
    if (jStr(jGet(ev, "platform"))) |p| try out.print(alloc, " platform={s}", .{p});
    try out.append(alloc, '\n');
    if (jStr(jGet(ev, "title"))) |t| try out.print(alloc, "  title: {s}\n", .{one(alloc, t, 200)});
    if (jStr(jGet(ev, "message"))) |m| try out.print(alloc, "  message: {s}\n", .{one(alloc, m, 300)});
    const tags = jArr(jGet(ev, "tags"));
    if (tags.len > 0) {
        try out.appendSlice(alloc, "  tags:");
        for (tags, 0..) |t, i| {
            if (i >= 12) break;
            const k = jStr(jGet(t, "key")) orelse continue;
            const v = jStr(jGet(t, "value")) orelse "";
            try out.print(alloc, " {s}={s}", .{ k, clip(alloc, v, 60) });
        }
        try out.append(alloc, '\n');
    }
    try writeExceptions(alloc, out, ev);
}

fn handleSentryIssue(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .sentry, &e) orelse return e.?;
    const id = getStr(args, "issue_id") orelse return errResult(alloc, "issue_id: required (numeric id from sentry_list_issues)", .{});
    for (id) |c| if (!std.ascii.isDigit(c)) return errResult(alloc, "issue_id: use the numeric id from sentry_list_issues", .{});
    if (id.len > 20) return errResult(alloc, "issue_id: too long", .{});
    var u = try sentryOrgPath(alloc, cfg, "/issues/");
    try u.seg(id);
    try u.lit("/");
    const root = fetchJson(alloc, io, .sentry, cfg, u.done(), &e) orelse return e.?;
    var out: std.ArrayList(u8) = .empty;
    try out.print(alloc, "{s} {s}\n", .{ jStr(jGet(root, "shortId")) orelse id, one(alloc, jStr(jGet(root, "title")) orelse "?", 200) });
    if (jStr(jGet(root, "culprit"))) |c| try out.print(alloc, "culprit: {s}\n", .{one(alloc, c, 160)});
    try out.print(alloc, "level={s} status={s} events={s} users={s}\n", .{
        jStr(jGet(root, "level")) orelse "?",
        jStr(jGet(root, "status")) orelse "?",
        jText(alloc, jGet(root, "count")) orelse "?",
        jText(alloc, jGet(root, "userCount")) orelse "?",
    });
    try out.print(alloc, "first seen {s}, last seen {s}\n", .{ jStr(jGet(root, "firstSeen")) orelse "?", jStr(jGet(root, "lastSeen")) orelse "?" });
    if (jGet(root, "project")) |p| if (jStr(jGet(p, "slug"))) |s| try out.print(alloc, "project: {s}\n", .{s});
    if (jStr(jGet(root, "permalink"))) |l| try out.print(alloc, "link: {s}\n", .{l});

    var url2 = try sentryOrgPath(alloc, cfg, "/issues/");
    try url2.seg(id);
    try url2.lit("/events/latest/");
    var e2: ?mcp.ToolResult = null;
    if (fetchJson(alloc, io, .sentry, cfg, url2.done(), &e2)) |ev| {
        try writeEvent(alloc, &out, ev);
    } else {
        try out.print(alloc, "(latest event unavailable: {s})\n", .{e2.?.text});
    }
    return ok(alloc, &out);
}

fn handleSentryEvent(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) anyerror!mcp.ToolResult {
    var e: ?mcp.ToolResult = null;
    const cfg = cfgFor(alloc, .sentry, &e) orelse return e.?;
    const project = getStr(args, "project") orelse return errResult(alloc, "project: slug required", .{});
    if (!validSlug(project)) return errResult(alloc, "project: invalid slug", .{});
    const ev_id = getStr(args, "event_id") orelse return errResult(alloc, "event_id: required", .{});
    if (ev_id.len != 32) return errResult(alloc, "event_id: expected 32 hex characters", .{});
    for (ev_id) |c| if (!std.ascii.isHex(c)) return errResult(alloc, "event_id: expected 32 hex characters", .{});
    var u = try Url.init(alloc, cfg.base, "/api/0/projects/");
    try u.seg(cfg.org);
    try u.lit("/");
    try u.seg(project);
    try u.lit("/events/");
    try u.seg(ev_id);
    try u.lit("/");
    const root = fetchJson(alloc, io, .sentry, cfg, u.done(), &e) orelse return e.?;
    var out: std.ArrayList(u8) = .empty;
    try writeEvent(alloc, &out, root);
    return ok(alloc, &out);
}

// ================================================================ tests

const testing = std.testing;

var t_last_url: ?[]const u8 = null;
var t_last_bearer: ?[]const u8 = null;
var t_calls: usize = 0;
var t_status: u16 = 200;
var t_body: []const u8 = "{}";
/// Optional: if set and the URL contains this needle, answer with t_body2.
var t_needle2: ?[]const u8 = null;
var t_body2: []const u8 = "{}";
var t_status2: u16 = 200;

fn fakeTransport(alloc: std.mem.Allocator, _: std.Io, req: Request) anyerror!Response {
    t_last_url = try alloc.dupe(u8, req.url);
    t_last_bearer = if (req.bearer) |b| try alloc.dupe(u8, b) else null;
    t_calls += 1;
    if (t_needle2) |n| if (std.mem.indexOf(u8, req.url, n) != null) return .{ .status = t_status2, .body = t_body2 };
    return .{ .status = t_status, .body = t_body };
}

var t_have: [3]bool = .{ true, true, true };
var t_prom_url: []const u8 = "http://prom.internal:9090";
var t_sentry_url: ?[]const u8 = null;
fn fakeEnv(name: []const u8) ?[]const u8 {
    const eq = std.mem.eql;
    if (eq(u8, name, "PROMETHEUS_URL")) return if (t_have[0]) t_prom_url else null;
    if (eq(u8, name, "PROMETHEUS_TOKEN")) return if (t_have[0]) "prom-secret" else null;
    if (eq(u8, name, "GRAFANA_URL")) return if (t_have[1]) "https://grafana.example.com/" else null;
    if (eq(u8, name, "GRAFANA_TOKEN")) return if (t_have[1]) "graf-secret" else null;
    if (eq(u8, name, "SENTRY_AUTH_TOKEN")) return if (t_have[2]) "sentry-secret" else null;
    if (eq(u8, name, "SENTRY_ORG")) return if (t_have[2]) "acme" else null;
    if (eq(u8, name, "SENTRY_URL")) return t_sentry_url;
    return null;
}

fn setup(status: u16, body: []const u8) void {
    g_transport = fakeTransport;
    g_env_override = fakeEnv;
    t_have = .{ true, true, true };
    t_prom_url = "http://prom.internal:9090";
    t_sentry_url = null;
    t_last_url = null;
    t_last_bearer = null;
    t_calls = 0;
    t_status = status;
    t_body = body;
    t_needle2 = null;
}

fn teardown() void {
    g_transport = realTransport;
    g_env_override = null;
}

fn testIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn call(arena: std.mem.Allocator, h: mcp.ToolHandler, args: []const u8) !mcp.ToolResult {
    return h(arena, testIo(), try std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{}));
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "conditional registration by env and read-only marks" {
    const alloc = testing.allocator;
    defer teardown();
    g_env_override = fakeEnv;
    var list: std.ArrayList(mcp.ToolDef) = .empty;
    defer list.deinit(alloc);

    t_have = .{ false, false, false };
    try collectTools(alloc, &list);
    try testing.expectEqual(@as(usize, 0), list.items.len);

    t_have = .{ true, false, false };
    try collectTools(alloc, &list);
    try testing.expectEqual(@as(usize, 6), list.items.len);

    list.clearRetainingCapacity();
    t_have = .{ false, true, true };
    try collectTools(alloc, &list);
    try testing.expectEqual(@as(usize, 8), list.items.len);
    for (list.items) |t| try testing.expect(!std.mem.startsWith(u8, t.name, "prom_"));

    list.clearRetainingCapacity();
    t_have = .{ true, true, true };
    try collectTools(alloc, &list);
    for (list.items) |t| {
        try testing.expect(t.read_only);
        try testing.expect(!t.destructive);
        var p = try std.json.parseFromSlice(std.json.Value, alloc, t.input_schema_json, .{});
        p.deinit();
    }
}

test "checkBaseUrl policy" {
    try testing.expect(checkBaseUrl("https://grafana.example.com") == null);
    try testing.expect(checkBaseUrl("http://localhost:9090") == null);
    try testing.expect(checkBaseUrl("http://10.0.0.5:9090/prom") == null);
    try testing.expect(checkBaseUrl("http://prom.internal:9090") == null);
    try testing.expect(checkBaseUrl("http://prometheus.example.com") != null);
    try testing.expect(checkBaseUrl("ftp://x.example.com") != null);
    try testing.expect(checkBaseUrl("file:///etc/passwd") != null);
    try testing.expect(checkBaseUrl("https://user:pw@example.com") != null);
    try testing.expect(checkBaseUrl("http://u:p@localhost") != null);
    try testing.expect(checkBaseUrl("https://example.com?x=1") != null);
}

test "prom_query vector, request shape, bearer" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer teardown();
    setup(200,
        \\{"status":"success","data":{"resultType":"vector","result":[{"metric":{"__name__":"up","job":"api","instance":"a:1"},"value":[1700000000,"1"]}]}}
    );
    const r = try call(a, handlePromQuery, "{\"query\":\"up{job=\\\"api\\\"}\",\"time\":\"1700000000\"}");
    try testing.expect(!r.is_error);
    try testing.expect(has(r.text, "up{job=\"api\",instance=\"a:1\"} 1"));
    try testing.expectEqualStrings("http://prom.internal:9090/api/v1/query?query=up%7Bjob%3D%22api%22%7D&time=1700000000", t_last_url.?);
    try testing.expectEqualStrings("prom-secret", t_last_bearer.?);
}

test "prom_query_range summarises series" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer teardown();
    setup(200,
        \\{"status":"success","data":{"resultType":"matrix","result":[{"metric":{"__name__":"cpu","host":"h1"},"values":[[1,"3"],[2,"NaN"],[3,"9.5"],[4,"4"]]}]}}
    );
    const r = try call(a, handlePromRange, "{\"query\":\"cpu\",\"start\":\"0\",\"end\":\"100\",\"step\":\"15s\"}");
    try testing.expect(!r.is_error);
    try testing.expect(has(r.text, "cpu{host=\"h1\"}"));
    try testing.expect(has(r.text, "n=4 min=3 max=9.5 last=4"));
    // point cap
    const r2 = try call(a, handlePromRange, "{\"query\":\"cpu\",\"start\":\"0\",\"end\":\"1000000\",\"step\":\"1\"}");
    try testing.expect(r2.is_error);
    try testing.expect(has(r2.text, "increase step"));
    // bad args
    try testing.expect((try call(a, handlePromRange, "{\"query\":\"x\",\"start\":\"0\",\"end\":\"1\",\"step\":\"0\"}")).is_error);
    try testing.expect((try call(a, handlePromRange, "{\"query\":\"x\",\"start\":\"0&evil=1\",\"end\":\"1\",\"step\":\"1\"}")).is_error);
}

test "prom series cap and label values" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer teardown();
    var big: std.ArrayList(u8) = .empty;
    try big.appendSlice(a, "{\"status\":\"success\",\"data\":[");
    for (0..60) |i| {
        if (i > 0) try big.append(a, ',');
        try big.print(a, "{{\"__name__\":\"m\",\"i\":\"{d}\"}}", .{i});
    }
    try big.appendSlice(a, "]}");
    setup(200, big.items);
    const r = try call(a, handlePromSeries, "{\"match\":\"m\",\"limit\":5}");
    try testing.expect(has(r.text, "5+ series"));
    try testing.expect(has(r.text, "more series exist"));
    try testing.expect(has(t_last_url.?, "match%5B%5D=m"));
    try testing.expect(has(t_last_url.?, "limit=6"));

    setup(200, "{\"status\":\"success\",\"data\":[\"a\",\"b\"]}");
    const l = try call(a, handlePromLabelValues, "{\"label\":\"job\"}");
    try testing.expect(has(l.text, "2 values for job"));
    try testing.expectEqualStrings("http://prom.internal:9090/api/v1/label/job/values", t_last_url.?);
    const bad = try call(a, handlePromLabelValues, "{\"label\":\"../x\"}");
    try testing.expect(bad.is_error);
}

test "prom alerts and targets" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer teardown();
    setup(200,
        \\{"status":"success","data":{"alerts":[{"labels":{"alertname":"HighErr","sev":"page"},"annotations":{"summary":"too many\n errors"},"state":"firing","activeAt":"2026-01-01T00:00:00Z","value":"1"}]}}
    );
    const r = try call(a, handlePromAlerts, "{}");
    try testing.expect(has(r.text, "firing HighErr{sev=\"page\"} since 2026-01-01T00:00:00Z - too many errors"));

    setup(200,
        \\{"status":"success","data":{"activeTargets":[{"labels":{"job":"api","instance":"a:1"},"health":"up","scrapeUrl":"http://a:1/metrics"},{"labels":{"job":"api","instance":"b:1"},"health":"down","lastError":"connect refused tok prom-secret"}]}}
    );
    const t = try call(a, handlePromTargets, "{}");
    try testing.expect(has(t.text, "2 targets, 1 up"));
    try testing.expect(has(t.text, "job api: 1 up, 1 down"));
    try testing.expect(has(t.text, "down api/b:1: connect refused tok ***"));
    try testing.expect(!has(t.text, "prom-secret"));
}

test "errors: mapping, redaction, redirect, api error status, no secrets" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer teardown();
    setup(400, "{\"status\":\"error\",\"error\":\"parse error: token prom-secret bad\"}");
    const r = try call(a, handlePromQuery, "{\"query\":\"x(\"}");
    try testing.expect(r.is_error);
    try testing.expect(has(r.text, "parse error: token *** bad"));
    try testing.expect(!has(r.text, "prom-secret"));

    setup(401, "{}");
    const r2 = try call(a, handleGrafanaDatasources, "{}");
    try testing.expect(has(r2.text, "authentication"));
    try testing.expect(!has(r2.text, "graf-secret"));

    setup(302, "");
    const r3 = try call(a, handleSentryProjects, "{}");
    try testing.expect(r3.is_error and has(r3.text, "redirect"));

    setup(200, "{\"status\":\"error\",\"errorType\":\"bad_data\",\"error\":\"nope\"}");
    const r4 = try call(a, handlePromQuery, "{\"query\":\"x\"}");
    try testing.expect(r4.is_error and has(r4.text, "Prometheus: nope"));

    setup(200, "not json");
    try testing.expect((try call(a, handlePromQuery, "{\"query\":\"x\"}")).is_error);
}

test "unsafe base URL refused before any request" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer teardown();
    setup(200, "{}");
    t_prom_url = "http://prometheus.example.com";
    const r = try call(a, handlePromQuery, "{\"query\":\"up\"}");
    try testing.expect(r.is_error and has(r.text, "PROMETHEUS_URL refused"));
    try testing.expectEqual(@as(usize, 0), t_calls);
    t_prom_url = "https://u:p@prom.example.com";
    try testing.expect((try call(a, handlePromQuery, "{\"query\":\"up\"}")).is_error);
    try testing.expectEqual(@as(usize, 0), t_calls);
}

test "grafana search, dashboard compaction, datasources, alerts" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer teardown();
    setup(200,
        \\[{"uid":"abc","title":"Node Exporter","folderTitle":"Infra","tags":["linux","prom"]}]
    );
    const s = try call(a, handleGrafanaSearch, "{\"query\":\"node\",\"limit\":5}");
    try testing.expect(has(s.text, "abc | Node Exporter | Infra | linux,prom"));
    try testing.expectEqualStrings("https://grafana.example.com/api/search?type=dash-db&query=node&limit=5", t_last_url.?);
    try testing.expectEqualStrings("graf-secret", t_last_bearer.?);

    setup(200,
        \\{"meta":{"folderTitle":"Infra"},"dashboard":{"uid":"abc","title":"Node","tags":["x"],"templating":{"list":[{"name":"job"}]},"panels":[{"type":"row","title":"R","panels":[{"type":"stat","title":"Up","datasource":{"type":"prometheus","uid":"p1"},"targets":[{"refId":"A","expr":"sum(up)"}]}]},{"type":"timeseries","title":"CPU","targets":[{"refId":"A","expr":"rate(cpu[5m])"},{"refId":"B","expr":"x"}],"fieldConfig":{"huge":"ignored"}}]}}
    );
    const d = try call(a, handleGrafanaDashboard, "{\"uid\":\"abc\"}");
    try testing.expect(has(d.text, "Node (uid abc) folder=Infra"));
    try testing.expect(has(d.text, "variables: job"));
    try testing.expect(has(d.text, "- [stat] Up (ds prometheus:p1)\n    A: sum(up)"));
    try testing.expect(has(d.text, "- [timeseries] CPU\n    A: rate(cpu[5m])\n    B: x"));
    try testing.expect(!has(d.text, "ignored"));
    try testing.expect((try call(a, handleGrafanaDashboard, "{\"uid\":\"../x\"}")).is_error);

    setup(200,
        \\[{"uid":"p1","name":"Prom","type":"prometheus","isDefault":true,"url":"http://secret-internal"}]
    );
    const ds = try call(a, handleGrafanaDatasources, "{}");
    try testing.expect(has(ds.text, "p1 | Prom | prometheus | default"));
    try testing.expect(!has(ds.text, "secret-internal"));

    setup(200,
        \\{"status":"success","data":{"groups":[{"name":"g","file":"folder","rules":[{"name":"R1","state":"firing","health":"ok","alerts":[{"state":"Alerting","labels":{"alertname":"R1","host":"h"},"activeAt":"t0"}]},{"name":"R2","state":"inactive","health":"ok","alerts":[]}]}]}}
    );
    const al = try call(a, handleGrafanaAlerts, "{}");
    try testing.expect(has(al.text, "1 of 2 rules shown"));
    try testing.expect(has(al.text, "firing | folder/g | R1"));
    try testing.expect(has(al.text, "{host=\"h\"} since t0"));
    try testing.expect(!has(al.text, "R2"));
    const all = try call(a, handleGrafanaAlerts, "{\"state\":\"all\"}");
    try testing.expect(has(all.text, "R2"));
    try testing.expect((try call(a, handleGrafanaAlerts, "{\"state\":\"x\"}")).is_error);
}

const sentry_event_json =
    \\{"eventID":"0123456789abcdef0123456789abcdef","dateCreated":"2026-01-02T03:04:05Z","platform":"python","title":"ValueError: bad","tags":[{"key":"env","value":"prod"}],"entries":[{"type":"exception","data":{"values":[{"type":"ValueError","value":"bad\nthing","stacktrace":{"frames":[{"filename":"site-packages/lib.py","lineNo":1,"function":"libfn","inApp":false},{"filename":"app/a.py","lineNo":10,"function":"outer","inApp":true},{"filename":"app/b.py","lineNo":20,"function":"inner","inApp":true,"context_line":"  raise ValueError('bad')"}]}}]}}]}
;

test "sentry projects, issues, issue with in-app frames" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer teardown();
    setup(200,
        \\[{"slug":"web","name":"Web","platform":"python"}]
    );
    const p = try call(a, handleSentryProjects, "{}");
    try testing.expect(has(p.text, "web | Web | python"));
    try testing.expectEqualStrings("https://sentry.io/api/0/organizations/acme/projects/", t_last_url.?);
    try testing.expectEqualStrings("sentry-secret", t_last_bearer.?);

    setup(200,
        \\[{"id":"42","shortId":"WEB-1","title":"ValueError: bad","culprit":"app.b in inner","level":"error","status":"unresolved","count":"17","userCount":3,"lastSeen":"2026-01-02T00:00:00Z"}]
    );
    const l = try call(a, handleSentryIssues, "{\"project\":\"web\",\"status\":\"unresolved\",\"query\":\"level:error\",\"limit\":5}");
    try testing.expect(has(l.text, "42 | WEB-1 | error | unresolved | events=17 users=3 | ValueError: bad | app.b in inner | last 2026"));
    try testing.expectEqualStrings("https://sentry.io/api/0/projects/acme/web/issues/?query=is%3Aunresolved%20level%3Aerror&limit=5", t_last_url.?);
    try testing.expect((try call(a, handleSentryIssues, "{\"project\":\"web\",\"status\":\"bogus\"}")).is_error);
    try testing.expect((try call(a, handleSentryIssues, "{\"project\":\"../x\"}")).is_error);

    setup(200,
        \\{"id":"42","shortId":"WEB-1","title":"ValueError: bad","culprit":"app.b in inner","level":"error","status":"unresolved","count":"17","userCount":3,"firstSeen":"f","lastSeen":"l","project":{"slug":"web"}}
    );
    t_needle2 = "/events/latest/";
    t_body2 = sentry_event_json;
    const i = try call(a, handleSentryIssue, "{\"issue_id\":\"42\"}");
    try testing.expect(!i.is_error);
    try testing.expect(has(i.text, "WEB-1 ValueError: bad"));
    try testing.expect(has(i.text, "events=17 users=3"));
    try testing.expect(has(i.text, "ValueError: bad thing"));
    try testing.expect(has(i.text, "app/b.py:20 in inner"));
    try testing.expect(has(i.text, "app/a.py:10 in outer"));
    try testing.expect(!has(i.text, "site-packages"));
    try testing.expect(has(i.text, "> raise ValueError('bad')"));
    try testing.expect(has(i.text, "env=prod"));
    // innermost first
    try testing.expect(std.mem.indexOf(u8, i.text, "app/b.py").? < std.mem.indexOf(u8, i.text, "app/a.py").?);
    try testing.expect((try call(a, handleSentryIssue, "{\"issue_id\":\"4/2\"}")).is_error);

    // latest event failing still returns the issue
    t_status2 = 404;
    const iss2 = try call(a, handleSentryIssue, "{\"issue_id\":\"42\"}");
    try testing.expect(!iss2.is_error and has(iss2.text, "latest event unavailable"));
}

test "sentry_get_event and validation, custom SENTRY_URL" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    defer teardown();
    setup(200, sentry_event_json);
    t_sentry_url = "http://sentry.internal:9000/";
    const r = try call(a, handleSentryEvent, "{\"project\":\"web\",\"event_id\":\"0123456789abcdef0123456789abcdef\"}");
    try testing.expect(!r.is_error);
    try testing.expect(has(r.text, "platform=python"));
    try testing.expectEqualStrings("http://sentry.internal:9000/api/0/projects/acme/web/events/0123456789abcdef0123456789abcdef/", t_last_url.?);
    try testing.expect((try call(a, handleSentryEvent, "{\"project\":\"web\",\"event_id\":\"zz\"}")).is_error);
    t_sentry_url = "http://sentry.example.com";
    try testing.expect((try call(a, handleSentryEvent, "{\"project\":\"web\",\"event_id\":\"0123456789abcdef0123456789abcdef\"}")).is_error);
}

test "output cap on utf8 boundary" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const big = try a.alloc(u8, MAX_OUTPUT + 100);
    @memset(big, 'x');
    const capped = capOutput(a, big);
    try testing.expect(has(capped, "truncated at 65536 bytes"));
    try testing.expectEqualStrings("abc...", clip(a, "abc\xc3\xa9d", 4));
}
