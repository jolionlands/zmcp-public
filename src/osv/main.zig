//! zmcp-osv - dependency vulnerability audit against OSV.dev (no API key).
//!
//! Tools (all read-only): osv_query, osv_get_vuln, osv_audit_lockfile.
//!
//! Safety: lockfile paths are confined to ZMCP_OSV_ROOT (default: cwd,
//! symlinks resolved), lockfiles above 16 MiB are refused, package counts
//! and response sizes are capped, and package names/versions from lockfiles
//! only ever reach the network as JSON built by std.json. Only
//! https://api.osv.dev is contacted; redirects are errors.

const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp");
const osv = @import("osv.zig");
const lockfile = @import("lockfile.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const UA_PRODUCT = "zmcp-osv/0.1.0";
const MAX_LOCKFILE_BYTES: usize = 16 << 20;
const OUTPUT_CAP: usize = 64 * 1024;

pub const Config = struct {
    /// Unresolved root directory; null means the current directory.
    root: ?[]const u8 = null,
};

var g_cfg: Config = .{};

pub fn main(init: std.process.Init) !void {
    if (init.environ_map.get("ZMCP_OSV_ROOT")) |r| {
        if (r.len > 0) g_cfg.root = r;
    }
    try mcp.run(init.gpa, init.io, .{ .name = "zmcp-osv", .version = "0.1.0" }, &tool_table);
}

pub const tool_table = [_]mcp.ToolDef{
    .{
        .name = "osv_query",
        .description = "Known vulnerabilities of one package version (OSV.dev): id, CVE, severity, fixed versions.",
        .input_schema_json =
        \\{"type":"object","properties":{"ecosystem":{"type":"string","description":"npm, PyPI, crates.io, Go, RubyGems, Maven, ..."},"package":{"type":"string"},"version":{"type":"string"}},"required":["ecosystem","package","version"]}
        ,
        .handler = handleQuery,
        .read_only = true,
    },
    .{
        .name = "osv_get_vuln",
        .description = "Full OSV record by id (GHSA-..., CVE-..., PYSEC-...): summary, severity, affected, fixes, references.",
        .input_schema_json =
        \\{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]}
        ,
        .handler = handleGetVuln,
        .read_only = true,
    },
    .{
        .name = "osv_audit_lockfile",
        .description = "Audit a lockfile (package-lock.json, pnpm-lock.yaml, yarn.lock, requirements.txt, poetry.lock, uv.lock, Cargo.lock, go.sum, Gemfile.lock, build.zig.zon) under ZMCP_OSV_ROOT.",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"max_details":{"type":"integer","description":"max advisories to fetch details for, default 100, max 300"}},"required":["path"]}
        ,
        .handler = handleAudit,
        .read_only = true,
    },
};

fn fail(a: Allocator, comptime fmt: []const u8, args: anytype) !mcp.ToolResult {
    return .{ .text = try std.fmt.allocPrint(a, fmt, args), .is_error = true };
}

fn strArg(args: Value, key: []const u8) ?[]const u8 {
    if (args != .object) return null;
    const v = args.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn intArg(args: Value, key: []const u8) ?i64 {
    if (args != .object) return null;
    const v = args.object.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e12) @as(i64, @intFromFloat(f)) else null,
        else => null,
    };
}

fn capText(a: Allocator, text: []u8) !mcp.ToolResult {
    if (text.len <= OUTPUT_CAP) return .{ .text = text };
    const keep = mcp.utf8SafeLen(text, OUTPUT_CAP);
    return .{ .text = try std.fmt.allocPrint(a, "{s}\n[truncated {d} bytes; audit a smaller lockfile]", .{ text[0..keep], text.len - keep }) };
}

fn validToken(s: []const u8, max: usize) bool {
    if (s.len == 0 or s.len > max) return false;
    for (s) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn validEcosystem(s: []const u8) bool {
    if (!validToken(s, 40)) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == ':' or c == '-' or c == '_' or c == ' ')) return false;
    return true;
}

fn validId(s: []const u8) bool {
    if (!validToken(s, 128)) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == ':' or c == '-' or c == '_')) return false;
    return true;
}

fn transport(a: Allocator, io: std.Io, ua_slot: *[]const u8) !osv.Transport {
    ua_slot.* = try mcp.userAgent(a, io, UA_PRODUCT);
    return .{ .ctx = @ptrCast(ua_slot), .call = osv.httpCall };
}

// ------------------------------------------------------------ osv_query

fn handleQuery(a: Allocator, io: std.Io, args: Value) anyerror!mcp.ToolResult {
    var ua: []const u8 = undefined;
    const tr = try transport(a, io, &ua);
    return queryImpl(a, io, tr, args);
}

pub fn queryImpl(a: Allocator, io: std.Io, tr: osv.Transport, args: Value) anyerror!mcp.ToolResult {
    const eco = strArg(args, "ecosystem") orelse return fail(a, "ecosystem required", .{});
    const pkg = strArg(args, "package") orelse return fail(a, "package required", .{});
    const ver = strArg(args, "version") orelse return fail(a, "version required", .{});
    if (!validEcosystem(eco)) return fail(a, "invalid ecosystem", .{});
    if (!validToken(pkg, 256)) return fail(a, "invalid package", .{});
    if (!validToken(ver, 128)) return fail(a, "invalid version", .{});

    var infos: std.ArrayList(osv.VulnInfo) = .empty;
    var token: ?[]const u8 = null;
    var more = false;
    var page: usize = 0;
    while (page < 5) : (page += 1) {
        const body = try osv.queryBody(a, eco, pkg, ver, token);
        const r = tr.call(tr.ctx, a, io, .POST, osv.BASE ++ "/v1/query", body, osv.MAX_BATCH_RESPONSE) catch |e|
            return fail(a, "OSV request failed: {s}", .{@errorName(e)});
        if (r.status != 200) return fail(a, "OSV HTTP {d}", .{r.status});
        const root = std.json.parseFromSliceLeaky(Value, a, r.body, .{}) catch return fail(a, "OSV returned invalid JSON", .{});
        if (root != .object) return fail(a, "OSV returned unexpected JSON", .{});
        if (root.object.get("vulns")) |vs| if (vs == .array) {
            for (vs.array.items) |v| {
                const info = try osv.summarize(a, v, .{ .eco = eco, .name = pkg });
                if (info.withdrawn) continue;
                try infos.append(a, info);
            }
        };
        token = null;
        if (root.object.get("next_page_token")) |t| if (t == .string and t.string.len > 0 and t.string.len < 512) {
            token = t.string;
        };
        if (token == null) break;
        if (infos.items.len >= 100) {
            more = true;
            break;
        }
    } else more = token != null;

    var out: std.ArrayList(u8) = .empty;
    const cpkg = try osv.clean(a, pkg, 100);
    const cver = try osv.clean(a, ver, 60);
    if (infos.items.len == 0) {
        try out.print(a, "{s}@{s} ({s}): no known vulnerabilities\n", .{ cpkg, cver, try osv.clean(a, eco, 40) });
        return .{ .text = out.items };
    }
    try out.print(a, "{s}@{s} ({s}): {d} vulnerabilities{s}\n", .{ cpkg, cver, try osv.clean(a, eco, 40), infos.items.len, if (more) "+ (list truncated)" else "" });
    for (infos.items) |info| try appendVulnLine(a, &out, info, true);
    return capText(a, out.items);
}

fn appendVulnLine(a: Allocator, out: *std.ArrayList(u8), info: osv.VulnInfo, with_summary: bool) !void {
    try out.print(a, "{s}", .{try osv.clean(a, info.id, 64)});
    if (info.cve) |c| try out.print(a, " ({s})", .{try osv.clean(a, c, 32)});
    try out.print(a, "  {s}  fixed: ", .{info.severity});
    if (info.fixed.len == 0) try out.appendSlice(a, "-");
    for (info.fixed, 0..) |f, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, try osv.clean(a, f, 64));
    }
    try out.append(a, '\n');
    if (with_summary and info.summary.len > 0) try out.print(a, "  {s}\n", .{try osv.clean(a, info.summary, 200)});
}

// ------------------------------------------------------------ osv_get_vuln

fn handleGetVuln(a: Allocator, io: std.Io, args: Value) anyerror!mcp.ToolResult {
    var ua: []const u8 = undefined;
    const tr = try transport(a, io, &ua);
    return getVulnImpl(a, io, tr, args);
}

pub fn getVulnImpl(a: Allocator, io: std.Io, tr: osv.Transport, args: Value) anyerror!mcp.ToolResult {
    const id = strArg(args, "id") orelse return fail(a, "id required", .{});
    if (!validId(id)) return fail(a, "invalid id", .{});
    const r = tr.call(tr.ctx, a, io, .GET, try osv.vulnUrl(a, id), null, osv.MAX_VULN_RESPONSE) catch |e|
        return fail(a, "OSV request failed: {s}", .{@errorName(e)});
    if (r.status == 404) return fail(a, "not found: {s}", .{try osv.clean(a, id, 64)});
    if (r.status != 200) return fail(a, "OSV HTTP {d}", .{r.status});
    const doc = std.json.parseFromSliceLeaky(Value, a, r.body, .{}) catch return fail(a, "OSV returned invalid JSON", .{});
    if (doc != .object) return fail(a, "OSV returned unexpected JSON", .{});
    const info = try osv.summarize(a, doc, null);
    var out: std.ArrayList(u8) = .empty;
    try appendVulnLine(a, &out, info, true);
    if (info.withdrawn) try out.appendSlice(a, "WITHDRAWN\n");
    if (doc.object.get("aliases")) |al| if (al == .array and al.array.items.len > 0) {
        try out.appendSlice(a, "aliases:");
        for (al.array.items[0..@min(al.array.items.len, 10)]) |x| if (x == .string) try out.print(a, " {s}", .{try osv.clean(a, x.string, 40)});
        try out.append(a, '\n');
    };
    if (doc.object.get("published")) |p| if (p == .string) try out.print(a, "published: {s}\n", .{try osv.clean(a, p.string, 40)});
    if (doc.object.get("details")) |d| if (d == .string and d.string.len > 0) {
        try out.print(a, "details: {s}\n", .{try osv.clean(a, d.string, 1200)});
    };
    if (doc.object.get("affected")) |af| if (af == .array) {
        for (af.array.items[0..@min(af.array.items.len, 20)]) |ent| {
            if (ent != .object) continue;
            const po = ent.object.get("package") orelse continue;
            const pe = strArg(po, "ecosystem") orelse continue;
            const pn = strArg(po, "name") orelse continue;
            const one = try osv.summarize(a, doc, .{ .eco = pe, .name = pn });
            try out.print(a, "affected: {s} ({s})  fixed: ", .{ try osv.clean(a, pn, 100), try osv.clean(a, pe, 40) });
            if (one.fixed.len == 0) try out.appendSlice(a, "-");
            for (one.fixed, 0..) |f, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try out.appendSlice(a, try osv.clean(a, f, 64));
            }
            try out.append(a, '\n');
        }
    };
    if (doc.object.get("references")) |refs| if (refs == .array) {
        var n: usize = 0;
        for (refs.array.items) |ref| {
            const u = strArg(ref, "url") orelse continue;
            if (n >= 5) break;
            n += 1;
            try out.print(a, "ref: {s}\n", .{try osv.clean(a, u, 200)});
        }
    };
    return capText(a, out.items);
}

// ------------------------------------------------------------ osv_audit_lockfile

/// Resolve `path` inside the configured root. Returns a canonical path
/// (allocated from `a`) or an error message.
pub fn confine(a: Allocator, io: std.Io, cfg: Config, path: []const u8) union(enum) { ok: []const u8, err: []const u8 } {
    if (path.len == 0) return .{ .err = "empty path" };
    if (std.mem.indexOfScalar(u8, path, 0) != null) return .{ .err = "invalid path" };
    const cwd = std.Io.Dir.cwd();
    const root = cwd.realPathFileAlloc(io, cfg.root orelse ".", a) catch
        return .{ .err = "ZMCP_OSV_ROOT is not accessible" };
    const joined = if (std.fs.path.isAbsolute(path)) path else std.fs.path.join(a, &.{ root, path }) catch
        return .{ .err = "out of memory" };
    const real = cwd.realPathFileAlloc(io, joined, a) catch |e|
        return .{ .err = std.fmt.allocPrint(a, "cannot open {s}: {s}", .{ path, @errorName(e) }) catch "cannot open file" };
    const inside = std.mem.eql(u8, real, root) or
        (std.mem.startsWith(u8, real, root) and (root[root.len - 1] == std.fs.path.sep or real[root.len] == std.fs.path.sep));
    if (!inside) return .{ .err = "path is outside ZMCP_OSV_ROOT (default: the server's working directory)" };
    return .{ .ok = real };
}

fn handleAudit(a: Allocator, io: std.Io, args: Value) anyerror!mcp.ToolResult {
    var ua: []const u8 = undefined;
    const tr = try transport(a, io, &ua);
    return auditImpl(a, io, g_cfg, tr, args);
}

pub fn auditImpl(a: Allocator, io: std.Io, cfg: Config, tr: osv.Transport, args: Value) anyerror!mcp.ToolResult {
    const path = strArg(args, "path") orelse return fail(a, "path required", .{});
    var max_details: usize = osv.DEFAULT_MAX_DETAILS;
    if (intArg(args, "max_details")) |m| max_details = @intCast(std.math.clamp(m, 0, 300));

    const fmt = lockfile.detect(path) orelse
        return fail(a, "unsupported lockfile name (expected package-lock.json, pnpm-lock.yaml, yarn.lock, requirements*.txt, poetry.lock, uv.lock, Cargo.lock, go.sum, Gemfile.lock, build.zig.zon)", .{});
    const real = switch (confine(a, io, cfg, path)) {
        .ok => |p| p,
        .err => |m| return .{ .text = m, .is_error = true },
    };
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(io, real, .{}) catch |e| return fail(a, "cannot stat {s}: {s}", .{ path, @errorName(e) });
    if (st.kind != .file) return fail(a, "not a regular file", .{});
    if (st.size > MAX_LOCKFILE_BYTES) return fail(a, "lockfile too large: {d} bytes (limit {d})", .{ st.size, MAX_LOCKFILE_BYTES });
    const text = cwd.readFileAlloc(io, real, a, .limited(MAX_LOCKFILE_BYTES)) catch |e| switch (e) {
        error.StreamTooLong => return fail(a, "lockfile too large (limit {d} bytes)", .{MAX_LOCKFILE_BYTES}),
        else => return fail(a, "cannot read {s}: {s}", .{ path, @errorName(e) }),
    };
    const parsed = lockfile.parse(a, fmt, text) catch |e| switch (e) {
        error.InvalidLockfile => return fail(a, "cannot parse {s} as {s}", .{ path, fmt.label() }),
        else => return e,
    };
    const meta: osv.Meta = .{
        .file = std.fs.path.basename(path),
        .format = fmt.label(),
        .skipped = parsed.skipped.items,
        .skipped_total = parsed.skipped_total,
        .dropped = parsed.dropped,
    };
    if (parsed.deps.items.len == 0) {
        const res: osv.AuditResult = .{ .hits = &.{} };
        return capText(a, try osv.render(a, &.{}, res, meta));
    }
    const res = try osv.audit(a, io, tr, parsed.deps.items, max_details);
    if (res.chunks_failed > 0 and res.chunks_failed * osv.BATCH_LIMIT >= parsed.deps.items.len) {
        return fail(a, "OSV request failed: {s}", .{res.last_error});
    }
    return capText(a, try osv.render(a, parsed.deps.items, res, meta));
}

// ============================================================ tests

const testing = std.testing;

const Canned = struct {
    fn call(ctx: ?*anyopaque, a: Allocator, io: std.Io, method: osv.Method, url: []const u8, body: ?[]const u8, max: usize) anyerror!osv.Response {
        _ = ctx;
        _ = io;
        _ = max;
        if (method == .POST and std.mem.endsWith(u8, url, "/v1/query")) {
            if (std.mem.indexOf(u8, body.?, "\"page_token\":\"p2\"") != null)
                return .{ .status = 200, .body = try a.dupe(u8, "{\"vulns\":[{\"id\":\"GHSA-2\"}]}") };
            return .{ .status = 200, .body = try a.dupe(u8, "{\"vulns\":[{\"id\":\"GHSA-1\",\"aliases\":[\"CVE-2020-1\"],\"summary\":\"bad\\nthing\",\"affected\":[{\"package\":{\"name\":\"lodash\",\"ecosystem\":\"npm\"},\"ranges\":[{\"events\":[{\"fixed\":\"4.17.21\"}]}]}]}],\"next_page_token\":\"p2\"}") };
        }
        if (method == .POST) {
            return .{ .status = 200, .body = try a.dupe(u8, "{\"results\":[{\"vulns\":[{\"id\":\"GHSA-1\"}]}]}") };
        }
        return .{ .status = 200, .body = try a.dupe(u8, "{\"id\":\"GHSA-1\",\"aliases\":[\"CVE-2020-1\"],\"summary\":\"s\",\"database_specific\":{\"severity\":\"HIGH\"},\"affected\":[{\"package\":{\"name\":\"lodash\",\"ecosystem\":\"crates.io\"},\"ranges\":[{\"events\":[{\"fixed\":\"4.17.21\"}]}]}]}") };
    }
    const tr: osv.Transport = .{ .call = call };
};

fn parseArgs(a: Allocator, s: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, s, .{});
}

test "tools are all read_only and schemas are valid JSON" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (tool_table) |t| {
        try testing.expect(t.read_only and !t.destructive);
        _ = try std.json.parseFromSliceLeaky(Value, arena.allocator(), t.input_schema_json, .{});
    }
}

test "osv_query pages and sanitises" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try queryImpl(a, testing.io, Canned.tr, try parseArgs(a, "{\"ecosystem\":\"npm\",\"package\":\"lodash\",\"version\":\"4.17.15\"}"));
    try testing.expect(!r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.text, "2 vulnerabilities") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "GHSA-1 (CVE-2020-1)  -  fixed: 4.17.21") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "bad thing") != null);
    const bad = try queryImpl(a, testing.io, Canned.tr, try parseArgs(a, "{\"ecosystem\":\"npm\",\"package\":\"\",\"version\":\"1\"}"));
    try testing.expect(bad.is_error);
}

test "osv_get_vuln validates id and formats" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try getVulnImpl(a, testing.io, Canned.tr, try parseArgs(a, "{\"id\":\"GHSA-1\"}"));
    try testing.expect(std.mem.indexOf(u8, r.text, "HIGH") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "affected: lodash (crates.io)  fixed: 4.17.21") != null);
    const bad = try getVulnImpl(a, testing.io, Canned.tr, try parseArgs(a, "{\"id\":\"../x\"}"));
    try testing.expect(bad.is_error);
}

test "audit end to end on a temp lockfile, with path confinement" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "requirements.txt", .data = "lodash==4.17.15\nflask\n" });
    try tmp.dir.createDir(testing.io, "root", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "root/Cargo.lock", .data = "[[package]]\nname = \"lodash\"\nversion = \"1.0.0\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "root/go.sum", .data = "x" ++ "\x00" });
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "root" });
    const cfg: Config = .{ .root = root };

    // inside root
    const ok = try auditImpl(a, testing.io, cfg, Canned.tr, try parseArgs(a, "{\"path\":\"Cargo.lock\"}"));
    try testing.expect(!ok.is_error);
    try testing.expect(std.mem.indexOf(u8, ok.text, "lodash@1.0.0  GHSA-1 (CVE-2020-1)  HIGH  fixed: 4.17.21") != null);

    // parent traversal and absolute escape
    const esc = try auditImpl(a, testing.io, cfg, Canned.tr, try parseArgs(a, "{\"path\":\"../requirements.txt\"}"));
    try testing.expect(esc.is_error);
    try testing.expect(std.mem.indexOf(u8, esc.text, "outside ZMCP_OSV_ROOT") != null);
    const abs = try std.fs.path.join(a, &.{ base, "requirements.txt" });
    const args_abs = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{abs});
    const esc2 = try auditImpl(a, testing.io, cfg, Canned.tr, try parseArgs(a, args_abs));
    try testing.expect(esc2.is_error);

    // unsupported name
    const un = try auditImpl(a, testing.io, cfg, Canned.tr, try parseArgs(a, "{\"path\":\"notes.txt\"}"));
    try testing.expect(un.is_error);
}

test "audit refuses symlink escaping the root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside.lock", .data = "" });
    try tmp.dir.createDir(testing.io, "root", .default_dir);
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const target = try std.fs.path.join(a, &.{ base, "requirements.txt" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "requirements.txt", .data = "a==1\n" });
    var rootdir = try tmp.dir.openDir(testing.io, "root", .{});
    defer rootdir.close(testing.io);
    rootdir.symLink(testing.io, target, "requirements.txt", .{}) catch return error.SkipZigTest;
    const cfg: Config = .{ .root = try std.fs.path.join(a, &.{ base, "root" }) };
    const r = try auditImpl(a, testing.io, cfg, Canned.tr, try parseArgs(a, "{\"path\":\"requirements.txt\"}"));
    try testing.expect(r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.text, "outside") != null);
}

test {
    _ = lockfile;
    _ = osv;
}
