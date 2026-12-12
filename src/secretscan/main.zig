//! zmcp-secretscan - pure-Zig secret scanner for pre-commit / pre-share checks.
//!
//! Tools (all read-only): secrets_scan_path, secrets_scan_text, secrets_rules.
//!
//! Findings print as `file:line rule_id  ghp_***[len=40]`: at most the first
//! 4 characters (and never more than a third of the secret) plus the length.
//! The secret itself never appears in results, errors or logs.
//!
//! Safety: scans are confined to ZMCP_SECRETSCAN_ROOT (default: cwd; symlinks
//! resolved, symlinks inside the tree are not followed). Nothing is written or
//! executed. Skipped: .git, node_modules, zig-cache/.zig-cache, zig-out,
//! hidden entries (unless include_hidden), binaries (NUL in the first 8 KiB),
//! files over 2 MiB. Optional `.gitignore` subset (use_gitignore): comments,
//! `!` negation, trailing `/` (dirs), leading `/` (anchored), `*` `?` `**`;
//! only .gitignore files at or below the scan path are read.
//!
//! Rule provenance: the rule shapes (AWS AKIA/ASIA + 16 [A-Z2-7], ghp_ 36,
//! github_pat_, glpat- 20, xox*, sk_live_, AIza + 35, JWT, PEM headers) follow
//! gitleaks' default gitleaks.toml as RECALLED from memory; the config was not
//! fetched in this sandbox. Anthropic/OpenAI shapes and the generic entropy
//! rule are hand-tuned approximations (not exact gitleaks regexes).
//! Suppress a line with `zmcp-secretscan:allow` in a comment.

const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp");
const rules = @import("rules.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const OUTPUT_CAP: usize = 64 * 1024;
const MAX_FILE_BYTES: usize = 2 * 1024 * 1024;
const MAX_TEXT_BYTES: usize = 1024 * 1024;
const SNIFF_BYTES: usize = 8192;
const DEFAULT_MAX_FILES: usize = 2000;
const HARD_MAX_FILES: usize = 20000;
const DEFAULT_MAX_FINDINGS: usize = 200;
const HARD_MAX_FINDINGS: usize = 1000;
const MAX_DEPTH: usize = 48;

pub const Config = struct {
    root: ?[]const u8 = null,
};
var g_cfg: Config = .{};

pub fn main(init: std.process.Init) !void {
    if (init.environ_map.get("ZMCP_SECRETSCAN_ROOT")) |r| {
        if (r.len > 0) g_cfg.root = r;
    }
    try mcp.run(init.gpa, init.io, .{ .name = "zmcp-secretscan", .version = "0.1.0" }, &tool_table);
}

pub const tool_table = [_]mcp.ToolDef{
    .{
        .name = "secrets_scan_path",
        .description = "Scan files under a path for secrets; findings are redacted (4 chars + length).",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string","description":"file or dir under the root (default .)"},"max_files":{"type":"integer","description":"default 2000, max 20000"},"max_findings":{"type":"integer","description":"default 200, max 1000"},"include_hidden":{"type":"boolean"},"use_gitignore":{"type":"boolean"}}}
        ,
        .handler = handleScanPath,
        .read_only = true,
    },
    .{
        .name = "secrets_scan_text",
        .description = "Scan a text snippet for secrets; findings are redacted.",
        .input_schema_json =
        \\{"type":"object","properties":{"text":{"type":"string","description":"max 1 MiB"}},"required":["text"]}
        ,
        .handler = handleScanText,
        .read_only = true,
    },
    .{
        .name = "secrets_rules",
        .description = "List rule ids and descriptions.",
        .input_schema_json =
        \\{"type":"object","properties":{}}
        ,
        .handler = handleRules,
        .read_only = true,
    },
};

// ---------------------------------------------------------------------------
// arg helpers
// ---------------------------------------------------------------------------

fn strArg(args: Value, key: []const u8) ?[]const u8 {
    if (args != .object) return null;
    const v = args.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn boolArg(args: Value, key: []const u8) bool {
    if (args != .object) return false;
    const v = args.object.get(key) orelse return false;
    return v == .bool and v.bool;
}

fn intArg(args: Value, key: []const u8, default: usize, hard: usize) usize {
    if (args != .object) return default;
    const v = args.object.get(key) orelse return default;
    const n: i64 = switch (v) {
        .integer => |i| i,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e12) @as(i64, @intFromFloat(f)) else return default,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return default,
        else => return default,
    };
    if (n < 1) return 1;
    return @min(@as(usize, @intCast(n)), hard);
}

fn fail(a: Allocator, comptime fmt: []const u8, args: anytype) !mcp.ToolResult {
    return .{ .text = try std.fmt.allocPrint(a, fmt, args), .is_error = true };
}

// ---------------------------------------------------------------------------
// output accumulator + buffer scanning
// ---------------------------------------------------------------------------

const Out = struct {
    a: Allocator,
    list: std.ArrayList(u8) = .empty,
    findings: usize = 0,
    max_findings: usize,
    truncated: bool = false,

    fn full(self: *Out) bool {
        return self.findings >= self.max_findings or self.list.items.len >= OUTPUT_CAP;
    }

    /// Append `label:line rule  preview`. Label is sanitized (no control bytes).
    fn add(self: *Out, label: []const u8, line_no: usize, rule: []const u8, secret: []const u8) !void {
        if (self.full()) {
            self.truncated = true;
            return;
        }
        for (label) |c| try self.list.append(self.a, if (c < 0x20 or c == 0x7f) '?' else c);
        try self.list.print(self.a, ":{d} {s}  ", .{ line_no, rule });
        var tmp: [64]u8 = undefined;
        var fw = std.Io.Writer.fixed(&tmp);
        try rules.writePreview(&fw, secret);
        try self.list.appendSlice(self.a, fw.buffered());
        try self.list.append(self.a, '\n');
        self.findings += 1;
    }
};

fn scanBuffer(out: *Out, label: []const u8, data: []const u8) !void {
    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, data, '\n');
    var hits: [16]rules.LineHit = undefined;
    while (it.next()) |raw| {
        line_no += 1;
        if (out.full()) {
            // keep counting nothing: stop early, caller reports truncation
            out.truncated = true;
            return;
        }
        var line = raw;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        const n = rules.scanLine(line, &hits);
        for (hits[0..n]) |h| {
            try out.add(label, line_no, rules.rules[h.rule].id, line[h.start..h.end]);
        }
    }
}

// ---------------------------------------------------------------------------
// gitignore subset
// ---------------------------------------------------------------------------

const IgnoreRule = struct {
    pat: []const u8,
    base: []const u8, // rel dir of the .gitignore ("" or "a/b/")
    negate: bool,
    dir_only: bool,
    anchored: bool,
};

fn globMatch(p: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;
    var star_cross = false;
    while (si < s.len) {
        if (pi < p.len and p[pi] == '*') {
            var cnt: usize = 0;
            while (pi < p.len and p[pi] == '*') : (pi += 1) cnt += 1;
            star_pi = pi;
            star_si = si;
            star_cross = cnt >= 2;
            continue;
        }
        if (pi < p.len and ((p[pi] == '?' and s[si] != '/') or p[pi] == s[si])) {
            pi += 1;
            si += 1;
            continue;
        }
        if (star_pi) |sp| {
            if (!star_cross and s[star_si] == '/') return false;
            star_si += 1;
            si = star_si;
            pi = sp;
            continue;
        }
        return false;
    }
    while (pi < p.len and p[pi] == '*') pi += 1;
    return pi == p.len;
}

fn parseIgnore(a: Allocator, list: *std.ArrayList(IgnoreRule), content: []const u8, base: []const u8) !void {
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| {
        var l = std.mem.trimEnd(u8, raw, " \t\r");
        if (l.len == 0 or l[0] == '#') continue;
        var negate = false;
        if (l[0] == '!') {
            negate = true;
            l = l[1..];
        }
        var dir_only = false;
        if (l.len > 0 and l[l.len - 1] == '/') {
            dir_only = true;
            l = l[0 .. l.len - 1];
        }
        var anchored = false;
        if (l.len > 0 and l[0] == '/') {
            anchored = true;
            l = l[1..];
        }
        if (l.len == 0) continue;
        if (std.mem.indexOfScalar(u8, l, '/') != null) anchored = true;
        if (list.items.len >= 4096) return;
        try list.append(a, .{ .pat = l, .base = base, .negate = negate, .dir_only = dir_only, .anchored = anchored });
    }
}

fn ignored(list: []const IgnoreRule, rel: []const u8, is_dir: bool) bool {
    var res = false;
    for (list) |r| {
        if (r.dir_only and !is_dir) continue;
        if (!std.mem.startsWith(u8, rel, r.base)) continue;
        const sub = rel[r.base.len..];
        const m = if (r.anchored) globMatch(r.pat, sub) else globMatch(r.pat, std.fs.path.basename(sub));
        if (m) res = !r.negate;
    }
    return res;
}

// ---------------------------------------------------------------------------
// walker
// ---------------------------------------------------------------------------

const Walk = struct {
    a: Allocator,
    io: std.Io,
    out: Out,
    max_files: usize,
    include_hidden: bool,
    use_gitignore: bool,
    files: usize = 0,
    skipped_binary: usize = 0,
    skipped_large: usize = 0,
    skipped_ignored: usize = 0,
    skipped_unreadable: usize = 0,
    stop: bool = false,
    ignore: std.ArrayList(IgnoreRule) = .empty,
};

const Entry = struct { name: []const u8, kind: std.Io.File.Kind };

fn skipDirName(name: []const u8) bool {
    const skip = [_][]const u8{ ".git", "node_modules", "zig-cache", ".zig-cache", "zig-out" };
    for (skip) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

fn scanFile(w: *Walk, dir: std.Io.Dir, name: []const u8, rel: []const u8) !void {
    const st = dir.statFile(w.io, name, .{}) catch {
        w.skipped_unreadable += 1;
        return;
    };
    if (st.kind != .file) return;
    if (st.size > MAX_FILE_BYTES) {
        w.skipped_large += 1;
        return;
    }
    const data = dir.readFileAlloc(w.io, name, w.a, .limited(MAX_FILE_BYTES)) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.StreamTooLong => {
            w.skipped_large += 1;
            return;
        },
        else => {
            w.skipped_unreadable += 1;
            return;
        },
    };
    defer w.a.free(data);
    if (std.mem.indexOfScalar(u8, data[0..@min(data.len, SNIFF_BYTES)], 0) != null) {
        w.skipped_binary += 1;
        return;
    }
    w.files += 1;
    try scanBuffer(&w.out, rel, data);
}

fn lessEntry(_: void, x: Entry, y: Entry) bool {
    return std.mem.lessThan(u8, x.name, y.name);
}

fn walkDir(w: *Walk, dir: std.Io.Dir, rel_prefix: []const u8, depth: usize) !void {
    if (w.stop or depth > MAX_DEPTH) return;
    const ignore_mark = w.ignore.items.len;
    defer w.ignore.shrinkRetainingCapacity(ignore_mark);

    if (w.use_gitignore) {
        if (dir.readFileAlloc(w.io, ".gitignore", w.a, .limited(256 * 1024))) |content| {
            // content is intentionally kept alive for the rest of the (arena) call
            try parseIgnore(w.a, &w.ignore, content, rel_prefix);
        } else |_| {}
    }

    var entries: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (try it.next(w.io)) |e| {
        if (entries.items.len >= 50_000) break;
        try entries.append(w.a, .{ .name = try w.a.dupe(u8, e.name), .kind = e.kind });
    }
    std.mem.sort(Entry, entries.items, {}, lessEntry);

    for (entries.items) |e| {
        if (w.stop or w.out.full()) {
            w.stop = true;
            w.out.truncated = true;
            return;
        }
        if (e.kind != .file and e.kind != .directory) continue; // skips symlinks etc.
        if (skipDirName(e.name)) continue;
        if (!w.include_hidden and e.name[0] == '.') continue;
        const rel = try std.fmt.allocPrint(w.a, "{s}{s}", .{ rel_prefix, e.name });
        defer w.a.free(rel);
        if (w.use_gitignore and ignored(w.ignore.items, rel, e.kind == .directory)) {
            w.skipped_ignored += 1;
            continue;
        }
        if (e.kind == .directory) {
            var sub = dir.openDir(w.io, e.name, .{ .iterate = true }) catch continue;
            defer sub.close(w.io);
            const child_prefix = try std.fmt.allocPrint(w.a, "{s}/", .{rel});
            try walkDir(w, sub, child_prefix, depth + 1);
        } else {
            if (w.files >= w.max_files) {
                w.stop = true;
                w.out.truncated = true;
                return;
            }
            try scanFile(w, dir, e.name, rel);
        }
    }
}

// ---------------------------------------------------------------------------
// root confinement (same scheme as zmcp-pdf)
// ---------------------------------------------------------------------------

const Confined = union(enum) { ok: struct { root: []const u8, real: []const u8 }, err: []const u8 };

fn confine(a: Allocator, io: std.Io, path: []const u8) Confined {
    if (path.len == 0) return .{ .err = "empty path" };
    if (std.mem.indexOfScalar(u8, path, 0) != null) return .{ .err = "invalid path" };
    const cwd = std.Io.Dir.cwd();
    const root = cwd.realPathFileAlloc(io, g_cfg.root orelse ".", a) catch
        return .{ .err = "ZMCP_SECRETSCAN_ROOT is not accessible" };
    const joined = if (std.fs.path.isAbsolute(path)) path else std.fs.path.join(a, &.{ root, path }) catch
        return .{ .err = "out of memory" };
    const real = cwd.realPathFileAlloc(io, joined, a) catch |e|
        return .{ .err = std.fmt.allocPrint(a, "cannot open {s}: {s}", .{ path, @errorName(e) }) catch "cannot open path" };
    const inside = std.mem.eql(u8, real, root) or
        (std.mem.startsWith(u8, real, root) and (root[root.len - 1] == std.fs.path.sep or real[root.len] == std.fs.path.sep));
    if (!inside) return .{ .err = "path is outside ZMCP_SECRETSCAN_ROOT (default: the server's working directory)" };
    return .{ .ok = .{ .root = root, .real = real } };
}

// ---------------------------------------------------------------------------
// handlers
// ---------------------------------------------------------------------------

fn finish(a: Allocator, out: *Out, summary: []const u8) !mcp.ToolResult {
    var list = &out.list;
    if (list.items.len > OUTPUT_CAP) {
        list.shrinkRetainingCapacity(mcp.utf8SafeLen(list.items, OUTPUT_CAP));
        out.truncated = true;
    }
    try list.appendSlice(a, summary);
    return .{ .text = try list.toOwnedSlice(a) };
}

fn handleScanPath(a: Allocator, io: std.Io, args: Value) !mcp.ToolResult {
    const path = strArg(args, "path") orelse ".";
    const c = switch (confine(a, io, path)) {
        .ok => |v| v,
        .err => |m| return .{ .text = m, .is_error = true },
    };
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(io, c.real, .{}) catch |e|
        return fail(a, "cannot stat {s}: {s}", .{ path, @errorName(e) });

    var w: Walk = .{
        .a = a,
        .io = io,
        .out = .{ .a = a, .max_findings = intArg(args, "max_findings", DEFAULT_MAX_FINDINGS, HARD_MAX_FINDINGS) },
        .max_files = intArg(args, "max_files", DEFAULT_MAX_FILES, HARD_MAX_FILES),
        .include_hidden = boolArg(args, "include_hidden"),
        .use_gitignore = boolArg(args, "use_gitignore"),
    };

    // display paths relative to the root
    const rel_base = relFromRoot(c.root, c.real);
    if (st.kind == .directory) {
        var dir = cwd.openDir(io, c.real, .{ .iterate = true }) catch |e|
            return fail(a, "cannot open {s}: {s}", .{ path, @errorName(e) });
        defer dir.close(io);
        const prefix = if (rel_base.len == 0) "" else try std.fmt.allocPrint(a, "{s}/", .{rel_base});
        try walkDir(&w, dir, prefix, 0);
    } else if (st.kind == .file) {
        const dirname = std.fs.path.dirname(c.real) orelse ".";
        var dir = cwd.openDir(io, dirname, .{}) catch |e|
            return fail(a, "cannot open {s}: {s}", .{ path, @errorName(e) });
        defer dir.close(io);
        try scanFile(&w, dir, std.fs.path.basename(c.real), rel_base);
    } else return fail(a, "not a regular file or directory: {s}", .{path});

    const summary = try std.fmt.allocPrint(
        a,
        "-- scanned {d} files, {d} findings (skipped: {d} binary, {d} >2MiB, {d} gitignored, {d} unreadable){s}\n",
        .{
            w.files,                                                                                 w.out.findings,
            w.skipped_binary,                                                                        w.skipped_large,
            w.skipped_ignored,                                                                       w.skipped_unreadable,
            if (w.out.truncated) "; TRUNCATED: raise max_files/max_findings or narrow path" else "",
        },
    );
    return finish(a, &w.out, summary);
}

fn relFromRoot(root: []const u8, real: []const u8) []const u8 {
    if (real.len <= root.len) return "";
    var r = real[root.len..];
    while (r.len > 0 and r[0] == std.fs.path.sep) r = r[1..];
    return r;
}

fn handleScanText(a: Allocator, io: std.Io, args: Value) !mcp.ToolResult {
    _ = io;
    const text = strArg(args, "text") orelse return fail(a, "missing 'text'", .{});
    if (text.len > MAX_TEXT_BYTES) return fail(a, "text too large: {d} bytes (max {d})", .{ text.len, MAX_TEXT_BYTES });
    var out: Out = .{ .a = a, .max_findings = DEFAULT_MAX_FINDINGS };
    try scanBuffer(&out, "text", text);
    const summary = try std.fmt.allocPrint(a, "-- {d} findings{s}\n", .{ out.findings, if (out.truncated) "; TRUNCATED" else "" });
    return finish(a, &out, summary);
}

fn handleRules(a: Allocator, io: std.Io, args: Value) !mcp.ToolResult {
    _ = io;
    _ = args;
    var list: std.ArrayList(u8) = .empty;
    for (rules.rules) |r| try list.print(a, "{s}  {s}\n", .{ r.id, r.desc });
    try list.print(a, "suppress a line with `{s}`; placeholders (EXAMPLE, xxxx, your_*_here, ...) are ignored\n", .{rules.ALLOW_MARKER});
    return .{ .text = try list.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const t = std.testing;
const fx = rules.fx;

fn argsOf(arena: Allocator, kv: []const struct { []const u8, Value }) !Value {
    var m: std.json.ObjectMap = .empty;
    for (kv) |e| try m.put(arena, e[0], e[1]);
    return .{ .object = m };
}

fn tmpRoot(arena: Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(t.io, &buf);
    return try arena.dupe(u8, buf[0..n]);
}

test "scan_text: redaction never leaks the secret" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const secrets = [_][]const u8{
        fx.aws_id,      fx.gh,            fx.gh_pat,    fx.gl,     fx.slack, fx.stripe,
        fx.openai_proj, fx.openai_legacy, fx.anthropic, fx.google, fx.jwt,   fx.aws_secret,
    };
    for (secrets) |s| {
        const text = try std.fmt.allocPrint(a, "line one\nvalue = \"{s}\" aws_secret = {s}\n", .{ s, s });
        const r = try handleScanText(a, t.io, try argsOf(a, &.{.{ "text", .{ .string = text } }}));
        try t.expect(!r.is_error);
        try t.expect(std.mem.indexOf(u8, r.text, "text:2 ") != null);
        // no 5-char window of the secret may appear in the output beyond the prefix preview
        try t.expect(std.mem.indexOf(u8, r.text, s) == null);
        try t.expect(std.mem.indexOf(u8, r.text, s[4..10]) == null);
        try t.expect(std.mem.indexOf(u8, r.text, "***[len=") != null);
    }
    // password inside a URL
    const ur = try handleScanText(a, t.io, try argsOf(a, &.{.{ "text", .{ .string = "u = postgres://bob:" ++ fx.url_pw ++ "@h/db" } }}));
    try t.expect(std.mem.indexOf(u8, ur.text, "url-credentials  pSH4***[len=14]") != null);
    try t.expect(std.mem.indexOf(u8, ur.text, fx.url_pw[4..]) == null);
    // generic secret value too
    const r = try handleScanText(a, t.io, try argsOf(a, &.{.{ "text", .{ .string = "password = \"" ++ fx.generic ++ "\"" } }}));
    try t.expect(std.mem.indexOf(u8, r.text, "generic-secret") != null);
    try t.expect(std.mem.indexOf(u8, r.text, fx.generic[4..]) == null);
    try t.expect(std.mem.indexOf(u8, r.text, "GCJb***[len=24]") != null);
}

test "scan_text: format and placeholders" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "ok\nk = AKIAIOSFODNN7EXAMPLE\nreal = " ++ fx.aws_id ++ "\nk2 = " ++ fx.aws_id ++ " # zmcp-secretscan:allow\n";
    const r = try handleScanText(a, t.io, try argsOf(a, &.{.{ "text", .{ .string = text } }}));
    try t.expectEqualStrings("text:3 aws-access-key-id  AKIA***[len=20]\n-- 1 findings\n", r.text);
}

test "scan_path: walk, skips, binary, hidden, gitignore, caps" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = t.io;
    const body = "key = " ++ fx.aws_id ++ "\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = body });
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.env", .data = "\n\n" ++ "x " ++ fx.gh ++ "\n" });
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = body });
    try tmp.dir.createDir(io, "node_modules", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/x.js", .data = body });
    try tmp.dir.writeFile(io, .{ .sub_path = ".hidden", .data = body });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin.dat", .data = "\x00\x01\x02 " ++ body });
    try tmp.dir.writeFile(io, .{ .sub_path = "ign.txt", .data = body });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "# c\nign.txt\n" });
    const big = try a.alloc(u8, MAX_FILE_BYTES + 1);
    @memset(big, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = big });

    g_cfg.root = try tmpRoot(a, &tmp);
    defer g_cfg.root = null;

    const r = try handleScanPath(a, io, try argsOf(a, &.{}));
    try t.expect(!r.is_error);
    try t.expect(std.mem.indexOf(u8, r.text, "a.txt:1 aws-access-key-id  AKIA***[len=20]\n") != null);
    try t.expect(std.mem.indexOf(u8, r.text, "sub/b.env:3 github-token  ghp_***[len=40]\n") != null);
    try t.expect(std.mem.indexOf(u8, r.text, "ign.txt:1") != null); // gitignore off by default
    try t.expect(std.mem.indexOf(u8, r.text, ".git/") == null);
    try t.expect(std.mem.indexOf(u8, r.text, "node_modules") == null);
    try t.expect(std.mem.indexOf(u8, r.text, ".hidden") == null);
    try t.expect(std.mem.indexOf(u8, r.text, "bin.dat") == null);
    try t.expect(std.mem.indexOf(u8, r.text, "1 binary, 1 >2MiB") != null);
    try t.expect(std.mem.indexOf(u8, r.text, fx.aws_id) == null);

    const r2 = try handleScanPath(a, io, try argsOf(a, &.{ .{ "include_hidden", .{ .bool = true } }, .{ "use_gitignore", .{ .bool = true } } }));
    try t.expect(std.mem.indexOf(u8, r2.text, ".hidden:1") != null);
    try t.expect(std.mem.indexOf(u8, r2.text, "ign.txt") == null);
    try t.expect(std.mem.indexOf(u8, r2.text, "1 gitignored") != null);
    try t.expect(std.mem.indexOf(u8, r2.text, ".git/config") == null);

    // single file + subdir
    const r3 = try handleScanPath(a, io, try argsOf(a, &.{.{ "path", .{ .string = "sub" } }}));
    try t.expect(std.mem.indexOf(u8, r3.text, "sub/b.env:3 github-token") != null);
    const r4 = try handleScanPath(a, io, try argsOf(a, &.{.{ "path", .{ .string = "a.txt" } }}));
    try t.expect(std.mem.indexOf(u8, r4.text, "a.txt:1 aws-access-key-id") != null);

    // caps
    const r5 = try handleScanPath(a, io, try argsOf(a, &.{.{ "max_findings", .{ .integer = 1 } }}));
    try t.expect(std.mem.indexOf(u8, r5.text, "1 findings") != null);
    try t.expect(std.mem.indexOf(u8, r5.text, "TRUNCATED") != null);
    const r6 = try handleScanPath(a, io, try argsOf(a, &.{.{ "max_files", .{ .integer = 1 } }}));
    try t.expect(std.mem.indexOf(u8, r6.text, "scanned 1 files") != null);
    try t.expect(std.mem.indexOf(u8, r6.text, "TRUNCATED") != null);
}

test "scan_path: root confinement" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var outside = std.testing.tmpDir(.{ .iterate = true });
    defer outside.cleanup();
    const io = t.io;
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "rootevil", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/ok.txt", .data = "k = " ++ fx.aws_id ++ "\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "rootevil/x.txt", .data = "k = " ++ fx.aws_id ++ "\n" });
    try outside.dir.writeFile(io, .{ .sub_path = "o.txt", .data = "k = " ++ fx.aws_id ++ "\n" });
    const base = try tmpRoot(a, &tmp);
    const out_base = try tmpRoot(a, &outside);
    g_cfg.root = try std.fs.path.join(a, &.{ base, "root" });
    defer g_cfg.root = null;

    // dotdot, sibling with common prefix, absolute outside
    for ([_][]const u8{ "..", "../rootevil", "../rootevil/x.txt" }) |p| {
        const r = try handleScanPath(a, io, try argsOf(a, &.{.{ "path", .{ .string = p } }}));
        try t.expect(r.is_error);
        try t.expect(std.mem.indexOf(u8, r.text, "outside") != null);
    }
    const abs = try std.fs.path.join(a, &.{ out_base, "o.txt" });
    const r = try handleScanPath(a, io, try argsOf(a, &.{.{ "path", .{ .string = abs } }}));
    try t.expect(r.is_error);

    // symlinks: escaping link as the path is rejected; inside the tree it is never followed
    if (tmp.dir.symLink(io, out_base, "root/link", .{ .is_directory = true })) |_| {
        const r2 = try handleScanPath(a, io, try argsOf(a, &.{.{ "path", .{ .string = "link" } }}));
        try t.expect(r2.is_error);
        const r3 = try handleScanPath(a, io, try argsOf(a, &.{}));
        try t.expect(!r3.is_error);
        try t.expect(std.mem.indexOf(u8, r3.text, "ok.txt:1") != null);
        try t.expect(std.mem.indexOf(u8, r3.text, "o.txt") == null);
        try t.expect(std.mem.indexOf(u8, r3.text, "link") == null);
    } else |_| {}

    // inside root works
    const r4 = try handleScanPath(a, io, try argsOf(a, &.{}));
    try t.expect(!r4.is_error);
    try t.expect(std.mem.indexOf(u8, r4.text, "ok.txt:1") != null);
}

test "gitignore subset" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var list: std.ArrayList(IgnoreRule) = .empty;
    try parseIgnore(a, &list, "*.log\n/build\ndocs/\n!keep.log\nsrc/**/gen.zig\n", "");
    try t.expect(ignored(list.items, "x.log", false));
    try t.expect(ignored(list.items, "a/b/x.log", false));
    try t.expect(!ignored(list.items, "keep.log", false));
    try t.expect(ignored(list.items, "build", true));
    try t.expect(!ignored(list.items, "a/build", true));
    try t.expect(ignored(list.items, "docs", true));
    try t.expect(!ignored(list.items, "docs", false));
    try t.expect(ignored(list.items, "src/a/b/gen.zig", false));
    try t.expect(!ignored(list.items, "src/gen.txt", false));
}

test "rules listing and bad args" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try handleRules(a, t.io, .null);
    try t.expect(std.mem.indexOf(u8, r.text, "github-token") != null);
    try t.expect(std.mem.indexOf(u8, r.text, "private-key") != null);
    const e = try handleScanText(a, t.io, try argsOf(a, &.{}));
    try t.expect(e.is_error);
    try t.expectEqual(@as(usize, 7), intArg(try argsOf(a, &.{.{ "x", .{ .float = std.math.inf(f64) } }}), "x", 7, 10));
    try t.expectEqual(@as(usize, 10), intArg(try argsOf(a, &.{.{ "x", .{ .integer = 99 } }}), "x", 7, 10));
}
