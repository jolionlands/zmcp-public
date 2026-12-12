//! OSV.dev client logic for zmcp-osv: request bodies, response parsing,
//! CVSS v3 scoring, batching and report rendering. The HTTP layer is a
//! `Transport` seam so tests run on canned JSON. All allocations come from
//! the caller's (per-call) arena.
//!
//! API (https://google.github.io/osv.dev/api/): POST /v1/query,
//! POST /v1/querybatch (max 1000 queries), GET /v1/vulns/{id}.

const std = @import("std");
const lockfile = @import("lockfile.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Dep = lockfile.Dep;

pub const BASE = "https://api.osv.dev";
pub const BATCH_LIMIT: usize = 1000;
pub const MAX_BATCH_RESPONSE: usize = 8 << 20;
pub const MAX_VULN_RESPONSE: usize = 2 << 20;
pub const MAX_IDS_PER_PACKAGE: usize = 200;
pub const DEFAULT_MAX_DETAILS: usize = 100;
const MAX_FIXED: usize = 6;

pub const Method = enum { GET, POST };
pub const Response = struct { status: u16, body: []u8 };

pub const Transport = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, a: Allocator, io: std.Io, method: Method, url: []const u8, body: ?[]const u8, max_bytes: usize) anyerror!Response,
};

// ---------------------------------------------------------------- request bodies

const PkgRef = struct { name: []const u8, ecosystem: []const u8 };
const QueryItem = struct { package: PkgRef, version: []const u8 };
const QueryPaged = struct { package: PkgRef, version: []const u8, page_token: ?[]const u8 = null };

pub fn queryBody(a: Allocator, eco: []const u8, name: []const u8, version: []const u8, page_token: ?[]const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(a, QueryPaged{
        .package = .{ .name = name, .ecosystem = eco },
        .version = version,
        .page_token = page_token,
    }, .{ .emit_null_optional_fields = false });
}

pub fn batchBody(a: Allocator, deps: []const Dep) ![]u8 {
    const items = try a.alloc(QueryItem, deps.len);
    for (deps, 0..) |d, i| items[i] = .{ .package = .{ .name = d.name, .ecosystem = d.eco }, .version = d.version };
    return std.json.Stringify.valueAlloc(a, .{ .queries = items }, .{});
}

fn pctEncode(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(a, c);
        } else try out.print(a, "%{X:0>2}", .{c});
    }
    return out.items;
}

pub fn vulnUrl(a: Allocator, id: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, BASE ++ "/v1/vulns/{s}", .{try pctEncode(a, id)});
}

// ---------------------------------------------------------------- response parsing

pub const BatchHit = struct { ids: []const []const u8 = &.{}, more: bool = false, failed: bool = false };

pub fn parseBatch(a: Allocator, body: []const u8, n: usize) ![]BatchHit {
    const root = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch return error.BadResponse;
    if (root != .object) return error.BadResponse;
    const results = root.object.get("results") orelse return error.BadResponse;
    if (results != .array or results.array.items.len != n) return error.BadResponse;
    const out = try a.alloc(BatchHit, n);
    for (results.array.items, 0..) |r, i| {
        out[i] = .{};
        if (r != .object) continue;
        if (r.object.get("next_page_token")) |t| if (t == .string and t.string.len > 0) {
            out[i].more = true;
        };
        const vs = r.object.get("vulns") orelse continue;
        if (vs != .array) continue;
        var ids: std.ArrayList([]const u8) = .empty;
        for (vs.array.items) |v| {
            if (v != .object) continue;
            const id = v.object.get("id") orelse continue;
            if (id != .string or id.string.len == 0 or id.string.len > 128) continue;
            if (ids.items.len >= MAX_IDS_PER_PACKAGE) {
                out[i].more = true;
                break;
            }
            try ids.append(a, id.string);
        }
        out[i].ids = ids.items;
    }
    return out;
}

pub const VulnInfo = struct {
    id: []const u8,
    cve: ?[]const u8 = null,
    summary: []const u8 = "",
    severity: []const u8 = "-",
    score: ?f64 = null,
    fixed: []const []const u8 = &.{},
    withdrawn: bool = false,
};

fn str(v: Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return if (f == .string) f.string else null;
}

fn normName(a: Allocator, eco: []const u8, s: []const u8) ![]u8 {
    const out = try a.alloc(u8, s.len);
    for (s, 0..) |c, i| {
        out[i] = if (std.mem.eql(u8, eco, "PyPI") and (c == '_' or c == '.')) '-' else std.ascii.toLower(c);
    }
    return out;
}

fn ecoMatches(want: []const u8, got: []const u8) bool {
    const g = if (std.mem.indexOfScalar(u8, got, ':')) |i| got[0..i] else got;
    return std.ascii.eqlIgnoreCase(want, g);
}

/// Summarise one OSV vulnerability document. When `pkg` is set, fixed
/// versions come only from `affected` entries for that package.
pub fn summarize(a: Allocator, v: Value, pkg: ?struct { eco: []const u8, name: []const u8 }) !VulnInfo {
    var info: VulnInfo = .{ .id = str(v, "id") orelse "?" };
    info.summary = str(v, "summary") orelse "";
    if (v == .object) {
        if (v.object.get("withdrawn")) |w| if (w == .string) {
            info.withdrawn = true;
        };
        if (std.mem.startsWith(u8, info.id, "CVE-")) {
            // id itself is the CVE
        } else if (v.object.get("aliases")) |al| if (al == .array) {
            for (al.array.items) |x| if (x == .string and std.mem.startsWith(u8, x.string, "CVE-")) {
                info.cve = x.string;
                break;
            };
        };
    }
    // severity
    var vec_kind: ?[]const u8 = null;
    if (v == .object) if (v.object.get("severity")) |sv| if (sv == .array) {
        for (sv.array.items) |s| {
            const ty = str(s, "type") orelse continue;
            const sc = str(s, "score") orelse continue;
            if (std.mem.startsWith(u8, sc, "CVSS:3")) {
                if (cvss3(sc)) |x| {
                    if (info.score == null) info.score = x;
                }
            } else if (std.fmt.parseFloat(f64, sc) catch null) |x| {
                if (std.math.isFinite(x) and x >= 0 and x <= 10 and info.score == null) info.score = x;
            } else if (vec_kind == null) vec_kind = ty;
        }
    };
    if (info.score) |sc| {
        info.severity = try std.fmt.allocPrint(a, "{d:.1} {s}", .{ sc, scoreLabel(sc) });
    } else if (v == .object) {
        var lab: ?[]const u8 = null;
        if (v.object.get("database_specific")) |ds| lab = str(ds, "severity");
        if (lab) |l| {
            const up = try std.ascii.allocUpperString(a, l[0..@min(l.len, 16)]);
            info.severity = if (std.mem.eql(u8, up, "MODERATE")) "MEDIUM" else up;
        } else if (vec_kind) |k| info.severity = k[0..@min(k.len, 16)];
    }
    // fixed versions
    var fixed: std.ArrayList([]const u8) = .empty;
    if (v == .object) if (v.object.get("affected")) |af| if (af == .array) {
        const want_name: ?[]u8 = if (pkg) |p| try normName(a, p.eco, p.name) else null;
        for (af.array.items) |ent| {
            if (ent != .object) continue;
            if (pkg) |p| {
                const po = ent.object.get("package") orelse continue;
                const pe = str(po, "ecosystem") orelse continue;
                const pn = str(po, "name") orelse continue;
                if (!ecoMatches(p.eco, pe)) continue;
                if (!std.mem.eql(u8, try normName(a, p.eco, pn), want_name.?)) continue;
            }
            const rs = ent.object.get("ranges") orelse continue;
            if (rs != .array) continue;
            for (rs.array.items) |r| {
                const evs = if (r == .object) r.object.get("events") orelse continue else continue;
                if (evs != .array) continue;
                for (evs.array.items) |e| {
                    const f = str(e, "fixed") orelse continue;
                    if (f.len == 0 or f.len > 64) continue;
                    var dup = false;
                    for (fixed.items) |x| if (std.mem.eql(u8, x, f)) {
                        dup = true;
                    };
                    if (!dup and fixed.items.len < MAX_FIXED) try fixed.append(a, f);
                }
            }
        }
    };
    info.fixed = fixed.items;
    return info;
}

pub fn scoreLabel(s: f64) []const u8 {
    if (s <= 0) return "NONE";
    if (s < 4.0) return "LOW";
    if (s < 7.0) return "MEDIUM";
    if (s < 9.0) return "HIGH";
    return "CRITICAL";
}

fn roundUp1(x: f64) f64 {
    const i: i64 = @intFromFloat(@round(x * 100000.0));
    if (@rem(i, 10000) == 0) return @as(f64, @floatFromInt(i)) / 100000.0;
    return (@floor(@as(f64, @floatFromInt(i)) / 10000.0) + 1.0) / 10.0;
}

/// CVSS v3.x base score from a vector string, or null when malformed.
pub fn cvss3(vec: []const u8) ?f64 {
    var av: ?f64 = null;
    var ac: ?f64 = null;
    var pr_c: ?u8 = null;
    var ui: ?f64 = null;
    var scope_changed: ?bool = null;
    var c: ?f64 = null;
    var i_: ?f64 = null;
    var a_: ?f64 = null;
    var it = std.mem.splitScalar(u8, vec, '/');
    _ = it.next(); // CVSS:3.x
    while (it.next()) |part| {
        const colon = std.mem.indexOfScalar(u8, part, ':') orelse return null;
        const k = part[0..colon];
        const val = part[colon + 1 ..];
        if (val.len != 1) return null;
        const ch = val[0];
        if (std.mem.eql(u8, k, "AV")) {
            av = switch (ch) {
                'N' => 0.85,
                'A' => 0.62,
                'L' => 0.55,
                'P' => 0.2,
                else => return null,
            };
        } else if (std.mem.eql(u8, k, "AC")) {
            ac = switch (ch) {
                'L' => 0.77,
                'H' => 0.44,
                else => return null,
            };
        } else if (std.mem.eql(u8, k, "PR")) {
            pr_c = switch (ch) {
                'N', 'L', 'H' => ch,
                else => return null,
            };
        } else if (std.mem.eql(u8, k, "UI")) {
            ui = switch (ch) {
                'N' => 0.85,
                'R' => 0.62,
                else => return null,
            };
        } else if (std.mem.eql(u8, k, "S")) {
            scope_changed = switch (ch) {
                'U' => false,
                'C' => true,
                else => return null,
            };
        } else if (std.mem.eql(u8, k, "C") or std.mem.eql(u8, k, "I") or std.mem.eql(u8, k, "A")) {
            const w: f64 = switch (ch) {
                'H' => 0.56,
                'L' => 0.22,
                'N' => 0.0,
                else => return null,
            };
            if (k[0] == 'C') c = w else if (k[0] == 'I') i_ = w else a_ = w;
        }
    }
    const sc = scope_changed orelse return null;
    const pr: f64 = switch (pr_c orelse return null) {
        'N' => 0.85,
        'L' => if (sc) 0.68 else 0.62,
        else => if (sc) 0.5 else 0.27,
    };
    const iss = 1.0 - (1.0 - (c orelse return null)) * (1.0 - (i_ orelse return null)) * (1.0 - (a_ orelse return null));
    const impact = if (sc) 7.52 * (iss - 0.029) - 3.25 * std.math.pow(f64, iss - 0.02, 15) else 6.42 * iss;
    const expl = 8.22 * (av orelse return null) * (ac orelse return null) * pr * (ui orelse return null);
    if (impact <= 0) return 0;
    const raw = if (sc) @min(1.08 * (impact + expl), 10.0) else @min(impact + expl, 10.0);
    return roundUp1(raw);
}

// ---------------------------------------------------------------- audit

pub const AuditResult = struct {
    hits: []BatchHit,
    /// vuln id -> full document (only the fetched ones)
    docs: std.StringHashMapUnmanaged(Value) = .empty,
    chunks_failed: usize = 0,
    details_failed: usize = 0,
    details_skipped: usize = 0,
    last_error: []const u8 = "",
};

/// Batch-query all deps (chunked to BATCH_LIMIT), then fetch details only
/// for distinct vuln ids, capped at `max_details`.
pub fn audit(a: Allocator, io: std.Io, tr: Transport, deps: []const Dep, max_details: usize) !AuditResult {
    const hits = try a.alloc(BatchHit, deps.len);
    @memset(hits, .{});
    var res: AuditResult = .{ .hits = hits };
    var start: usize = 0;
    while (start < deps.len) : (start += BATCH_LIMIT) {
        const end = @min(start + BATCH_LIMIT, deps.len);
        const chunk = deps[start..end];
        const body = try batchBody(a, chunk);
        const r = tr.call(tr.ctx, a, io, .POST, BASE ++ "/v1/querybatch", body, MAX_BATCH_RESPONSE) catch |e| {
            res.chunks_failed += 1;
            res.last_error = @errorName(e);
            for (hits[start..end]) |*h| h.failed = true;
            continue;
        };
        if (r.status != 200) {
            res.chunks_failed += 1;
            res.last_error = try std.fmt.allocPrint(a, "HTTP {d}", .{r.status});
            for (hits[start..end]) |*h| h.failed = true;
            continue;
        }
        const parsed = parseBatch(a, r.body, chunk.len) catch |e| {
            res.chunks_failed += 1;
            res.last_error = @errorName(e);
            for (hits[start..end]) |*h| h.failed = true;
            continue;
        };
        @memcpy(hits[start..end], parsed);
    }
    var fetched: usize = 0;
    var tried: std.StringHashMapUnmanaged(void) = .empty;
    for (hits) |h| for (h.ids) |id| {
        if ((try tried.getOrPut(a, id)).found_existing) continue;
        if (fetched >= max_details) {
            res.details_skipped += 1;
            continue;
        }
        fetched += 1;
        const url = try vulnUrl(a, id);
        const r = tr.call(tr.ctx, a, io, .GET, url, null, MAX_VULN_RESPONSE) catch {
            res.details_failed += 1;
            continue;
        };
        if (r.status != 200) {
            res.details_failed += 1;
            continue;
        }
        const doc = std.json.parseFromSliceLeaky(Value, a, r.body, .{}) catch {
            res.details_failed += 1;
            continue;
        };
        try res.docs.put(a, id, doc);
    };
    return res;
}

/// Control characters and newlines in upstream text become spaces.
pub fn clean(a: Allocator, s: []const u8, max: usize) ![]u8 {
    const n = @min(s.len, max);
    const out = try a.dupe(u8, s[0..n]);
    for (out) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = ' ';
    };
    return out;
}

pub const Meta = struct {
    file: []const u8,
    format: []const u8,
    skipped: []const []const u8,
    skipped_total: usize,
    dropped: usize,
};

pub fn render(a: Allocator, deps: []const Dep, res: AuditResult, meta: Meta) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    var vuln_pkgs: usize = 0;
    var vuln_total: usize = 0;
    var withdrawn: usize = 0;
    for (deps, res.hits) |d, h| {
        if (h.ids.len == 0) continue;
        var shown: usize = 0;
        for (h.ids) |id| {
            var line: std.ArrayList(u8) = .empty;
            const name = try clean(a, d.name, 100);
            const ver = try clean(a, d.version, 60);
            if (res.docs.get(id)) |doc| {
                const info = try summarize(a, doc, .{ .eco = d.eco, .name = d.name });
                if (info.withdrawn) {
                    withdrawn += 1;
                    continue;
                }
                try line.print(a, "{s}@{s}  {s}", .{ name, ver, try clean(a, info.id, 64) });
                if (info.cve) |c| try line.print(a, " ({s})", .{try clean(a, c, 32)});
                try line.print(a, "  {s}  fixed: ", .{info.severity});
                if (info.fixed.len == 0) try line.appendSlice(a, "-");
                for (info.fixed, 0..) |f, i| {
                    if (i > 0) try line.appendSlice(a, ", ");
                    try line.appendSlice(a, try clean(a, f, 64));
                }
            } else {
                try line.print(a, "{s}@{s}  {s}  (details not fetched)", .{ name, ver, try clean(a, id, 64) });
            }
            try body.appendSlice(a, line.items);
            try body.append(a, '\n');
            shown += 1;
            vuln_total += 1;
        }
        if (shown > 0) vuln_pkgs += 1;
        if (h.more) try body.print(a, "  (more vulnerabilities exist for {s}; list truncated)\n", .{try clean(a, d.name, 100)});
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s} ({s}): {d} packages queried, {d} vulnerable, {d} vulnerabilities, {d} skipped\n", .{
        try clean(a, meta.file, 120), meta.format, deps.len, vuln_pkgs, vuln_total, meta.skipped_total + meta.dropped,
    });
    if (vuln_total == 0 and res.chunks_failed == 0) try out.appendSlice(a, "no known vulnerabilities found\n");
    if (res.chunks_failed > 0) try out.print(a, "WARNING: {d} batch request(s) failed ({s}); those packages were not checked\n", .{ res.chunks_failed, res.last_error });
    if (res.details_skipped > 0) try out.print(a, "note: details fetched for the first {d} ids; {d} more not fetched (IDs only)\n", .{ DEFAULT_MAX_DETAILS, res.details_skipped });
    if (res.details_failed > 0) try out.print(a, "note: {d} detail lookups failed\n", .{res.details_failed});
    if (withdrawn > 0) try out.print(a, "note: {d} withdrawn advisories omitted\n", .{withdrawn});
    if (meta.dropped > 0) try out.print(a, "note: {d} packages beyond the {d}-package cap were not checked\n", .{ meta.dropped, lockfile.MAX_PACKAGES });
    try out.appendSlice(a, body.items);
    if (meta.skipped.len > 0) {
        try out.appendSlice(a, "skipped/unparsed:\n");
        const cap = @min(meta.skipped.len, 50);
        for (meta.skipped[0..cap]) |s| try out.print(a, "  {s}\n", .{try clean(a, s, 200)});
        if (meta.skipped_total > cap) try out.print(a, "  ... {d} more\n", .{meta.skipped_total - cap});
    }
    return out.items;
}

// ---------------------------------------------------------------- real HTTP transport

pub fn httpCall(ctx: ?*anyopaque, a: Allocator, io: std.Io, method: Method, url: []const u8, body: ?[]const u8, max_bytes: usize) anyerror!Response {
    const ua: []const u8 = if (ctx) |p| @as(*const []const u8, @ptrCast(@alignCast(p))).* else "zmcp-osv";
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    const buf = try a.alloc(u8, max_bytes);
    var w: std.Io.Writer = .fixed(buf);
    var decompress_buf: [64 * 1024]u8 = undefined;
    const res = client.fetch(.{
        .location = .{ .url = url },
        .method = if (method == .POST) .POST else .GET,
        .payload = body,
        .response_writer = &w,
        .redirect_behavior = .unhandled,
        .headers = .{ .user_agent = .{ .override = ua }, .content_type = if (body != null) .{ .override = "application/json" } else .default },
        .extra_headers = &.{.{ .name = "Accept", .value = "application/json" }},
        .decompress_buffer = &decompress_buf,
    }) catch |e| switch (e) {
        error.WriteFailed => return error.ResponseTooLarge,
        else => return e,
    };
    const status: u16 = @intFromEnum(res.status);
    if (status >= 300 and status < 400) return error.UnexpectedRedirect;
    return .{ .status = status, .body = w.buffered() };
}

// ============================================================ tests

const testing = std.testing;

const Fake = struct {
    batch_sizes: std.ArrayList(usize) = .empty,
    detail_urls: std.ArrayList([]const u8) = .empty,
    fail_batch_at: ?usize = null,
    calls: usize = 0,

    fn call(ctx: ?*anyopaque, a: Allocator, io: std.Io, method: Method, url: []const u8, body: ?[]const u8, max: usize) anyerror!Response {
        _ = io;
        _ = max;
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        if (method == .POST) {
            const idx = self.batch_sizes.items.len;
            const root = try std.json.parseFromSliceLeaky(Value, a, body.?, .{});
            const qs = root.object.get("queries").?.array.items;
            try self.batch_sizes.append(a, qs.len);
            if (self.fail_batch_at == idx) return .{ .status = 500, .body = try a.dupe(u8, "oops") };
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(a, "{\"results\":[");
            for (qs, 0..) |q, i| {
                if (i > 0) try out.append(a, ',');
                const nm = q.object.get("package").?.object.get("name").?.string;
                if (std.mem.eql(u8, nm, "lodash")) {
                    try out.appendSlice(a, "{\"vulns\":[{\"id\":\"GHSA-p6mc-m468-83gw\",\"modified\":\"x\"},{\"id\":\"GHSA-29mw-wpgm-hmr9\"}]}");
                } else try out.appendSlice(a, "{}");
            }
            try out.appendSlice(a, "]}");
            return .{ .status = 200, .body = out.items };
        }
        try self.detail_urls.append(a, url);
        if (std.mem.endsWith(u8, url, "GHSA-p6mc-m468-83gw")) return .{ .status = 200, .body = try a.dupe(u8, canned_vuln) };
        return .{ .status = 404, .body = try a.dupe(u8, "{}") };
    }
    fn transport(self: *Fake) Transport {
        return .{ .ctx = self, .call = call };
    }
};

const canned_vuln =
    \\{"id":"GHSA-p6mc-m468-83gw","aliases":["CVE-2020-8203"],"summary":"Prototype Pollution in lodash",
    \\ "severity":[{"type":"CVSS_V3","score":"CVSS:3.1/AV:N/AC:H/PR:N/UI:N/S:U/C:N/I:H/A:H"}],
    \\ "affected":[{"package":{"name":"lodash","ecosystem":"npm"},
    \\   "ranges":[{"type":"SEMVER","events":[{"introduced":"0"},{"fixed":"4.17.19"}]}]},
    \\  {"package":{"name":"other","ecosystem":"npm"},"ranges":[{"type":"SEMVER","events":[{"fixed":"9.9.9"}]}]}],
    \\ "database_specific":{"severity":"HIGH"}}
;

test "cvss3 known scores" {
    try testing.expectEqual(@as(f64, 9.8), cvss3("CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H").?);
    try testing.expectEqual(@as(f64, 7.4), cvss3("CVSS:3.1/AV:N/AC:H/PR:N/UI:N/S:U/C:N/I:H/A:H").?);
    try testing.expectEqual(@as(f64, 6.1), cvss3("CVSS:3.1/AV:N/AC:L/PR:N/UI:R/S:C/C:L/I:L/A:N").?);
    try testing.expectEqual(@as(f64, 10.0), cvss3("CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:C/C:H/I:H/A:H").?);
    try testing.expectEqual(@as(f64, 0.0), cvss3("CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:N/I:N/A:N").?);
    try testing.expect(cvss3("CVSS:3.1/AV:N") == null);
    try testing.expect(cvss3("garbage") == null);
}

test "summarize picks CVE, score, fixed for the matching package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSliceLeaky(Value, a, canned_vuln, .{});
    const info = try summarize(a, doc, .{ .eco = "npm", .name = "lodash" });
    try testing.expectEqualStrings("CVE-2020-8203", info.cve.?);
    try testing.expectEqualStrings("7.4 HIGH", info.severity);
    try testing.expectEqual(@as(usize, 1), info.fixed.len);
    try testing.expectEqualStrings("4.17.19", info.fixed[0]);
    const all = try summarize(a, doc, null);
    try testing.expectEqual(@as(usize, 2), all.fixed.len);
}

test "summarize falls back to label and v4 kind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d1 = try std.json.parseFromSliceLeaky(Value, a, "{\"id\":\"X\",\"database_specific\":{\"severity\":\"MODERATE\"}}", .{});
    try testing.expectEqualStrings("MEDIUM", (try summarize(a, d1, null)).severity);
    const d2 = try std.json.parseFromSliceLeaky(Value, a, "{\"id\":\"CVE-1\",\"aliases\":[\"CVE-2\"],\"severity\":[{\"type\":\"CVSS_V4\",\"score\":\"CVSS:4.0/AV:N\"}],\"withdrawn\":\"2020\"}", .{});
    const info2 = try summarize(a, d2, null);
    try testing.expectEqualStrings("CVSS_V4", info2.severity);
    try testing.expect(info2.cve == null and info2.withdrawn);
}

test "request bodies are JSON-escaped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try queryBody(a, "npm", "ev\"il\\name", "1.0\n", null);
    try testing.expectEqualStrings("{\"package\":{\"name\":\"ev\\\"il\\\\name\",\"ecosystem\":\"npm\"},\"version\":\"1.0\\n\"}", b);
    const b2 = try queryBody(a, "npm", "x", "1", "tok");
    try testing.expect(std.mem.indexOf(u8, b2, "\"page_token\":\"tok\"") != null);
    try testing.expectEqualStrings(BASE ++ "/v1/vulns/a%2Fb%3F", try vulnUrl(a, "a/b?"));
}

test "parseBatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try parseBatch(a, "{\"results\":[{\"vulns\":[{\"id\":\"A\"},{\"id\":\"B\"}],\"next_page_token\":\"t\"},{}]}", 2);
    try testing.expectEqual(@as(usize, 2), h[0].ids.len);
    try testing.expect(h[0].more and h[1].ids.len == 0);
    try testing.expectError(error.BadResponse, parseBatch(a, "{\"results\":[{}]}", 2));
    try testing.expectError(error.BadResponse, parseBatch(a, "nope", 1));
}

test "audit chunks at 1000, fetches details only for hits and caps them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var deps: std.ArrayList(Dep) = .empty;
    var i: usize = 0;
    while (i < 2500) : (i += 1) {
        try deps.append(a, .{ .eco = "npm", .name = if (i == 7 or i == 1200) "lodash" else try std.fmt.allocPrint(a, "p{d}", .{i}), .version = "1.0.0" });
    }
    var fake: Fake = .{};
    const res = try audit(a, testing.io, fake.transport(), deps.items, 100);
    try testing.expectEqual(@as(usize, 3), fake.batch_sizes.items.len);
    try testing.expectEqual(@as(usize, 1000), fake.batch_sizes.items[0]);
    try testing.expectEqual(@as(usize, 500), fake.batch_sizes.items[2]);
    // two distinct ids, fetched once each despite two vulnerable packages
    try testing.expectEqual(@as(usize, 2), fake.detail_urls.items.len);
    try testing.expectEqual(@as(usize, 1), res.docs.count());
    try testing.expectEqual(@as(usize, 1), res.details_failed);

    const meta: Meta = .{ .file = "package-lock.json", .format = "npm", .skipped = &.{"x (unpinned)"}, .skipped_total = 1, .dropped = 0 };
    const text = try render(a, deps.items, res, meta);
    try testing.expect(std.mem.indexOf(u8, text, "lodash@1.0.0  GHSA-p6mc-m468-83gw (CVE-2020-8203)  7.4 HIGH  fixed: 4.17.19") != null);
    try testing.expect(std.mem.indexOf(u8, text, "2500 packages queried, 2 vulnerable, 4 vulnerabilities") != null);
    try testing.expect(std.mem.indexOf(u8, text, "skipped/unparsed:\n  x (unpinned)") != null);
}

test "audit detail cap and failed chunk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deps = [_]Dep{ .{ .eco = "npm", .name = "lodash", .version = "1" }, .{ .eco = "npm", .name = "z", .version = "1" } };
    var fake: Fake = .{};
    const res = try audit(a, testing.io, fake.transport(), &deps, 1);
    try testing.expectEqual(@as(usize, 1), fake.detail_urls.items.len);
    try testing.expectEqual(@as(usize, 1), res.details_skipped);
    var bad: Fake = .{ .fail_batch_at = 0 };
    const r2 = try audit(a, testing.io, bad.transport(), &deps, 5);
    try testing.expectEqual(@as(usize, 1), r2.chunks_failed);
    const text = try render(a, &deps, r2, .{ .file = "f", .format = "npm", .skipped = &.{}, .skipped_total = 0, .dropped = 0 });
    try testing.expect(std.mem.indexOf(u8, text, "WARNING: 1 batch") != null);
}
