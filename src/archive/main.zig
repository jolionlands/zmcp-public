//! zmcp-archive - inspect zip/tar archives without extracting (pure Zig).
//!
//! Tools: archive_list, archive_read, archive_search (read-only) and
//! archive_extract (additive write, off unless ZMCP_ARCHIVE_ALLOW_WRITE=1).
//!
//! Formats are detected by magic bytes: zip (also .whl/.jar/.crate-as-zip),
//! tar, tar.gz/.tgz, tar.xz, tar.zst. Safety: archive path and extraction
//! dest are confined to ZMCP_ARCHIVE_ROOT (default cwd; symlinks resolved);
//! per-entry / total decompressed size, entry-count and compression-ratio
//! caps; extraction refuses absolute names, `..`, drive letters, backslashes
//! and unsafe link targets (the whole extraction is refused before any byte is
//! written), never overwrites, and never creates symlinks or hardlinks.
//!
//! Env: ZMCP_ARCHIVE_ROOT, ZMCP_ARCHIVE_ALLOW_WRITE, ZMCP_ARCHIVE_MAX_BYTES
//! (file size, default 256 MiB), ZMCP_ARCHIVE_MAX_ENTRY_BYTES (64 MiB),
//! ZMCP_ARCHIVE_MAX_TOTAL_BYTES (256 MiB), ZMCP_ARCHIVE_MAX_ENTRIES (50000),
//! ZMCP_ARCHIVE_MAX_RATIO (200).

const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp");
const arc = @import("archive.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const OUTPUT_CAP: usize = 64 * 1024;
const CONTENT_ENTRY_CAP: usize = 1 << 20;
const CONTENT_TOTAL_CAP: usize = 32 << 20;

pub const Config = struct {
    root: ?[]const u8 = null,
    max_file_bytes: usize = 256 << 20,
    limits: arc.Limits = .{},
    allow_write: bool = false,
};

var g_cfg: Config = .{};

fn envNum(env: *const std.process.Environ.Map, key: []const u8, comptime T: type, dst: *T) void {
    const v = env.get(key) orelse return;
    const n = std.fmt.parseInt(T, std.mem.trim(u8, v, " \t"), 10) catch return;
    if (n > 0) dst.* = n;
}

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    if (env.get("ZMCP_ARCHIVE_ROOT")) |r| {
        if (r.len > 0) g_cfg.root = r;
    }
    if (env.get("ZMCP_ARCHIVE_ALLOW_WRITE")) |v| g_cfg.allow_write = std.mem.eql(u8, std.mem.trim(u8, v, " \t"), "1");
    envNum(env, "ZMCP_ARCHIVE_MAX_BYTES", usize, &g_cfg.max_file_bytes);
    envNum(env, "ZMCP_ARCHIVE_MAX_ENTRY_BYTES", usize, &g_cfg.limits.max_entry_bytes);
    envNum(env, "ZMCP_ARCHIVE_MAX_TOTAL_BYTES", usize, &g_cfg.limits.max_total_bytes);
    envNum(env, "ZMCP_ARCHIVE_MAX_ENTRIES", usize, &g_cfg.limits.max_entries);
    envNum(env, "ZMCP_ARCHIVE_MAX_RATIO", u32, &g_cfg.limits.max_ratio);
    try mcp.run(init.gpa, init.io, .{ .name = "zmcp-archive", .version = "0.1.0" }, &tool_table);
}

pub const tool_table = [_]mcp.ToolDef{
    .{
        .name = "archive_list",
        .description = "List entries of a zip/tar/tar.gz/tar.xz/tar.zst/whl/jar (by magic bytes): type, sizes, totals.",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"limit":{"type":"integer","description":"default 200, max 5000"}},"required":["path"]}
        ,
        .handler = handleList,
        .read_only = true,
    },
    .{
        .name = "archive_read",
        .description = "Read one entry as UTF-8 text, or a size and hex preview if binary. No extraction.",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"entry":{"type":"string"},"max_bytes":{"type":"integer","description":"default 32768, max 65536"}},"required":["path","entry"]}
        ,
        .handler = handleRead,
        .read_only = true,
    },
    .{
        .name = "archive_search",
        .description = "Find entries by name substring; optional `content` substring searched inside text entries.",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"pattern":{"type":"string","description":"name substring, case-insensitive; empty = all"},"content":{"type":"string"},"limit":{"type":"integer","description":"default 50, max 500"}},"required":["path","pattern"]}
        ,
        .handler = handleSearch,
        .read_only = true,
    },
    .{
        .name = "archive_extract",
        .description = "Extract into dest (needs ZMCP_ARCHIVE_ALLOW_WRITE=1). Never overwrites; rejects unsafe names; skips links.",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"dest":{"type":"string"},"entries":{"type":"array","items":{"type":"string"},"description":"names, or dir/ prefixes; default all"}},"required":["path","dest"]}
        ,
        .handler = handleExtract,
    },
};

fn heap() Allocator {
    return if (builtin.is_test) std.testing.allocator else std.heap.smp_allocator;
}

fn fail(a: Allocator, comptime fmt: []const u8, args: anytype) !mcp.ToolResult {
    return .{ .text = try std.fmt.allocPrint(a, fmt, args), .is_error = true };
}

fn strArg(args: Value, key: []const u8) ?[]const u8 {
    if (args != .object) return null;
    const v = args.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn intArg(args: Value, key: []const u8, default: usize, max: usize) usize {
    if (args != .object) return default;
    const v = args.object.get(key) orelse return default;
    const n: i64 = switch (v) {
        .integer => |i| i,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e12) @as(i64, @intFromFloat(f)) else return default,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return default,
        else => return default,
    };
    if (n < 1) return default;
    return @min(@as(usize, @intCast(n)), max);
}

// ---------------------------------------------------------------------------
// confinement
// ---------------------------------------------------------------------------

fn isInside(root: []const u8, p: []const u8) bool {
    if (std.mem.eql(u8, p, root)) return true;
    if (!std.mem.startsWith(u8, p, root)) return false;
    return root[root.len - 1] == std.fs.path.sep or p[root.len] == std.fs.path.sep;
}

const Resolved = union(enum) { ok: []const u8, err: []const u8 };

fn rootReal(a: Allocator, io: std.Io, cfg: Config) ?[]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, cfg.root orelse ".", a) catch null;
}

/// Existing path inside the root (symlinks resolved).
fn confine(a: Allocator, io: std.Io, cfg: Config, path: []const u8) Resolved {
    if (path.len == 0) return .{ .err = "empty path" };
    if (std.mem.indexOfScalar(u8, path, 0) != null) return .{ .err = "invalid path" };
    const cwd = std.Io.Dir.cwd();
    const root = rootReal(a, io, cfg) orelse return .{ .err = "ZMCP_ARCHIVE_ROOT is not accessible" };
    const joined = if (std.fs.path.isAbsolute(path)) path else std.fs.path.join(a, &.{ root, path }) catch
        return .{ .err = "out of memory" };
    const real = cwd.realPathFileAlloc(io, joined, a) catch |e|
        return .{ .err = std.fmt.allocPrint(a, "cannot open {s}: {s}", .{ path, @errorName(e) }) catch "cannot open file" };
    if (!isInside(root, real)) return .{ .err = "path is outside ZMCP_ARCHIVE_ROOT (default: the server's working directory)" };
    return .{ .ok = real };
}

/// Destination directory: may not exist yet. Created (inside the root) and
/// returned as a canonical path.
fn confineDest(a: Allocator, io: std.Io, cfg: Config, dest: []const u8) Resolved {
    if (dest.len == 0) return .{ .err = "empty dest" };
    if (std.mem.indexOfScalar(u8, dest, 0) != null) return .{ .err = "invalid dest" };
    const cwd = std.Io.Dir.cwd();
    const root = rootReal(a, io, cfg) orelse return .{ .err = "ZMCP_ARCHIVE_ROOT is not accessible" };
    var it = std.mem.tokenizeAny(u8, dest, "/\\");
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return .{ .err = "dest must not contain '..'" };
    const abs = if (std.fs.path.isAbsolute(dest)) dest else std.fs.path.join(a, &.{ root, dest }) catch
        return .{ .err = "out of memory" };
    // Deepest existing ancestor must resolve inside the root.
    var p: []const u8 = abs;
    var anc: []const u8 = undefined;
    while (true) {
        if (cwd.realPathFileAlloc(io, p, a)) |r| {
            anc = r;
            break;
        } else |_| {}
        p = std.fs.path.dirname(p) orelse return .{ .err = "dest is not accessible" };
    }
    if (!isInside(root, anc)) return .{ .err = "dest is outside ZMCP_ARCHIVE_ROOT" };
    cwd.createDirPath(io, abs) catch |e|
        return .{ .err = std.fmt.allocPrint(a, "cannot create dest: {s}", .{@errorName(e)}) catch "cannot create dest" };
    const real = cwd.realPathFileAlloc(io, abs, a) catch return .{ .err = "dest is not accessible" };
    if (!isInside(root, real)) return .{ .err = "dest is outside ZMCP_ARCHIVE_ROOT" };
    return .{ .ok = real };
}

const Opened = union(enum) { ok: arc.Archive, err: []const u8 };

/// `w` is the per-call work allocator (everything is freed with it).
fn openArchive(a: Allocator, w: Allocator, io: std.Io, cfg: Config, path: []const u8) !Opened {
    const real = switch (confine(a, io, cfg, path)) {
        .ok => |p| p,
        .err => |m| return .{ .err = m },
    };
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(io, real, .{}) catch |e|
        return .{ .err = try std.fmt.allocPrint(a, "cannot stat {s}: {s}", .{ path, @errorName(e) }) };
    if (st.kind != .file) return .{ .err = "not a regular file" };
    if (st.size > cfg.max_file_bytes) {
        return .{ .err = try std.fmt.allocPrint(a, "file too large: {d} bytes (limit {d}; ZMCP_ARCHIVE_MAX_BYTES)", .{ st.size, cfg.max_file_bytes }) };
    }
    const data = cwd.readFileAlloc(io, real, w, .limited(cfg.max_file_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.StreamTooLong => return .{ .err = "file too large" },
        else => return .{ .err = try std.fmt.allocPrint(a, "cannot read {s}: {s}", .{ path, @errorName(e) }) },
    };
    const ar = arc.open(w, data, cfg.limits) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try std.fmt.allocPrint(a, "{s}", .{arc.errMessage(e)}) },
    };
    return .{ .ok = ar };
}

// ---------------------------------------------------------------------------
// output helpers
// ---------------------------------------------------------------------------

/// Entry names come from the archive and are untrusted: strip control bytes.
fn appendSafe(a: Allocator, out: *std.ArrayList(u8), s: []const u8, max: usize) !void {
    const n = mcp.utf8SafeLen(s, max);
    for (s[0..n]) |c| try out.append(a, if (c < 0x20 or c == 0x7f) '?' else c);
    if (n < s.len) try out.appendSlice(a, "...");
}

fn finish(a: Allocator, out: *std.ArrayList(u8)) !mcp.ToolResult {
    if (out.items.len > OUTPUT_CAP) {
        const keep = mcp.utf8SafeLen(out.items, OUTPUT_CAP);
        const rest = out.items.len - keep;
        out.shrinkRetainingCapacity(keep);
        try out.print(a, "\n[truncated {d} bytes; lower limit or narrow the query]", .{rest});
    }
    return .{ .text = try out.toOwnedSlice(a) };
}

fn kindChar(k: arc.Kind) u8 {
    return switch (k) {
        .file => 'f',
        .dir => 'd',
        .symlink => 'l',
        .hardlink => 'h',
        .other => 'o',
    };
}

fn isText(b: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(b)) return false;
    var ctl: usize = 0;
    for (b) |c| {
        if (c == 0) return false;
        if (c < 0x20 and c != '\n' and c != '\r' and c != '\t' and c != 0x0c and c != 0x1b) ctl += 1;
    }
    return ctl * 20 <= b.len;
}

/// Longest prefix of `b` that is valid UTF-8 when `b` was cut mid-sequence.
fn utf8Prefix(b: []const u8, truncated: bool) []const u8 {
    if (!truncated) return b;
    var n = b.len;
    var back: usize = 0;
    while (n > 0 and back < 4 and (b[n - 1] & 0xC0) == 0x80) : (back += 1) n -= 1;
    if (n > 0 and b[n - 1] >= 0xC0) n -= 1;
    if (std.unicode.utf8ValidateSlice(b[0..n])) return b[0..n];
    return b;
}

// ---------------------------------------------------------------------------
// archive_list
// ---------------------------------------------------------------------------

fn handleList(a: Allocator, io: std.Io, args: Value) anyerror!mcp.ToolResult {
    return listImpl(a, io, g_cfg, args);
}

pub fn listImpl(a: Allocator, io: std.Io, cfg: Config, args: Value) anyerror!mcp.ToolResult {
    const path = strArg(args, "path") orelse return fail(a, "missing `path`", .{});
    const limit = intArg(args, "limit", 200, 5000);
    var work = std.heap.ArenaAllocator.init(heap());
    defer work.deinit();
    const op = try openArchive(a, work.allocator(), io, cfg, path);
    const ar = switch (op) {
        .err => |m| return .{ .text = m, .is_error = true },
        .ok => |x| x,
    };
    var total: u64 = 0;
    var ctotal: u64 = 0;
    var files: usize = 0;
    var unsafe: usize = 0;
    for (ar.entries) |e| {
        total +|= e.size;
        ctotal +|= e.csize orelse 0;
        if (e.kind == .file) files += 1;
        if (arc.unsafeName(e.name) != null) unsafe += 1;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}: {d} entries ({d} files), {d} bytes uncompressed", .{ ar.format.label(), ar.entries.len, files, total });
    if (ar.format == .zip) try out.print(a, ", {d} bytes compressed", .{ctotal});
    try out.print(a, ", archive {d} bytes\n", .{ar.raw.len});
    if (unsafe > 0) try out.print(a, "WARNING: {d} entries have unsafe names (absolute, '..', backslash or drive); marked [unsafe]\n", .{unsafe});
    if (total > cfg.limits.max_total_bytes) try out.print(a, "NOTE: declared total exceeds ZMCP_ARCHIVE_MAX_TOTAL_BYTES ({d}); extraction would be refused\n", .{cfg.limits.max_total_bytes});
    try out.appendSlice(a, "T SIZE CSIZE NAME\n");
    for (ar.entries, 0..) |e, i| {
        if (i >= limit) {
            try out.print(a, "... {d} more entries; raise limit\n", .{ar.entries.len - i});
            break;
        }
        try out.append(a, kindChar(e.kind));
        try out.print(a, " {d} ", .{e.size});
        if (e.csize) |c| try out.print(a, "{d} ", .{c}) else try out.appendSlice(a, "- ");
        try appendSafe(a, &out, e.name, 400);
        if (e.link.len > 0) {
            try out.appendSlice(a, " -> ");
            try appendSafe(a, &out, e.link, 400);
        }
        if (arc.unsafeName(e.name) != null) try out.appendSlice(a, " [unsafe]");
        try out.append(a, '\n');
    }
    return finish(a, &out);
}

// ---------------------------------------------------------------------------
// archive_read
// ---------------------------------------------------------------------------

fn handleRead(a: Allocator, io: std.Io, args: Value) anyerror!mcp.ToolResult {
    return readImpl(a, io, g_cfg, args);
}

pub fn readImpl(a: Allocator, io: std.Io, cfg: Config, args: Value) anyerror!mcp.ToolResult {
    const path = strArg(args, "path") orelse return fail(a, "missing `path`", .{});
    const entry = strArg(args, "entry") orelse return fail(a, "missing `entry`", .{});
    const max = intArg(args, "max_bytes", 32768, OUTPUT_CAP);
    var work = std.heap.ArenaAllocator.init(heap());
    defer work.deinit();
    const w = work.allocator();
    const op = try openArchive(a, w, io, cfg, path);
    const ar = switch (op) {
        .err => |m| return .{ .text = m, .is_error = true },
        .ok => |x| x,
    };
    const e = ar.find(entry) orelse return fail(a, "no such entry (use archive_list / archive_search for names)", .{});
    var out: std.ArrayList(u8) = .empty;
    switch (e.kind) {
        .dir => return .{ .text = "directory" },
        .symlink, .hardlink => {
            try out.print(a, "{s} -> ", .{if (e.kind == .symlink) "symlink" else "hardlink"});
            try appendSafe(a, &out, e.link, 400);
            return .{ .text = try out.toOwnedSlice(a) };
        },
        .other => return .{ .text = "special entry (device/fifo); no content" },
        .file => {},
    }
    const body = ar.read(w, e, max) catch |err| return fail(a, "cannot read entry: {s}", .{arc.errMessage(err)});
    const cut = e.size > body.len;
    const head = body[0..@min(body.len, 8192)];
    if (isText(utf8Prefix(head, body.len > head.len or cut))) {
        const t = utf8Prefix(body, cut);
        if (std.unicode.utf8ValidateSlice(t)) {
            try out.print(a, "{d} bytes", .{e.size});
            if (cut) try out.print(a, ", showing first {d} (raise max_bytes, max 65536)", .{t.len});
            try out.appendSlice(a, "\n");
            try out.appendSlice(a, t);
            return finish(a, &out);
        }
    }
    try out.print(a, "binary entry, {d} bytes; first {d} bytes (hex): ", .{ e.size, @min(body.len, 64) });
    for (body[0..@min(body.len, 64)]) |c| try out.print(a, "{x:0>2}", .{c});
    return .{ .text = try out.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// archive_search
// ---------------------------------------------------------------------------

fn handleSearch(a: Allocator, io: std.Io, args: Value) anyerror!mcp.ToolResult {
    return searchImpl(a, io, g_cfg, args);
}

pub fn searchImpl(a: Allocator, io: std.Io, cfg: Config, args: Value) anyerror!mcp.ToolResult {
    const path = strArg(args, "path") orelse return fail(a, "missing `path`", .{});
    const pattern = strArg(args, "pattern") orelse return fail(a, "missing `pattern`", .{});
    const content = strArg(args, "content");
    if (pattern.len > 256 or (content != null and (content.?.len == 0 or content.?.len > 256)))
        return fail(a, "pattern/content must be 1-256 bytes (pattern may be empty)", .{});
    const limit = intArg(args, "limit", 50, 500);
    var work = std.heap.ArenaAllocator.init(heap());
    defer work.deinit();
    const w = work.allocator();
    const op = try openArchive(a, w, io, cfg, path);
    const ar = switch (op) {
        .err => |m| return .{ .text = m, .is_error = true },
        .ok => |x| x,
    };
    var out: std.ArrayList(u8) = .empty;
    var hits: usize = 0;
    var names: usize = 0;
    var scanned: usize = 0;
    var skipped: usize = 0;
    var budget: usize = CONTENT_TOTAL_CAP;
    var more = false;
    for (ar.entries) |e| {
        if (pattern.len > 0 and std.ascii.indexOfIgnoreCase(e.name, pattern) == null) continue;
        names += 1;
        const needle = content orelse {
            if (hits >= limit) {
                more = true;
                continue;
            }
            hits += 1;
            try out.append(a, kindChar(e.kind));
            try out.print(a, " {d} ", .{e.size});
            try appendSafe(a, &out, e.name, 400);
            try out.append(a, '\n');
            continue;
        };
        if (e.kind != .file) continue;
        if (e.size > CONTENT_ENTRY_CAP or e.size > budget) {
            skipped += 1;
            continue;
        }
        var scratch = std.heap.ArenaAllocator.init(w);
        defer scratch.deinit();
        const body = ar.read(scratch.allocator(), &e, CONTENT_ENTRY_CAP) catch {
            skipped += 1;
            continue;
        };
        budget -= body.len;
        if (!isText(utf8Prefix(body[0..@min(body.len, 8192)], body.len > 8192))) {
            skipped += 1;
            continue;
        }
        scanned += 1;
        var line_no: usize = 1;
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |line| : (line_no += 1) {
            if (std.ascii.indexOfIgnoreCase(line, needle) == null) continue;
            if (hits >= limit) {
                more = true;
                break;
            }
            hits += 1;
            try appendSafe(a, &out, e.name, 300);
            try out.print(a, ":{d}: ", .{line_no});
            try appendSafe(a, &out, std.mem.trim(u8, line, " \t\r"), 200);
            try out.append(a, '\n');
        }
    }
    if (hits == 0) {
        if (content != null) return .{ .text = try std.fmt.allocPrint(a, "no matches ({d} name matches; {d} text entries scanned, {d} skipped as binary/large/unreadable)", .{ names, scanned, skipped }) };
        return .{ .text = "no entries match" };
    }
    if (more) try out.appendSlice(a, "... more matches; raise limit or narrow the query\n");
    if (content != null) try out.print(a, "[{d} text entries scanned, {d} skipped as binary/large/unreadable]\n", .{ scanned, skipped });
    return finish(a, &out);
}

// ---------------------------------------------------------------------------
// archive_extract
// ---------------------------------------------------------------------------

fn handleExtract(a: Allocator, io: std.Io, args: Value) anyerror!mcp.ToolResult {
    return extractImpl(a, io, g_cfg, args);
}

fn selected(names: []const []const u8, entry: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, entry)) return true;
        if (n.len > 0 and n[n.len - 1] == '/' and std.mem.startsWith(u8, entry, n)) return true;
    }
    return false;
}

pub fn extractImpl(a: Allocator, io: std.Io, cfg: Config, args: Value) anyerror!mcp.ToolResult {
    // Gate first: nothing below runs (not even path resolution) without opt-in.
    if (!cfg.allow_write) return fail(a, "archive_extract is disabled: set ZMCP_ARCHIVE_ALLOW_WRITE=1 to allow writing files", .{});
    const path = strArg(args, "path") orelse return fail(a, "missing `path`", .{});
    const dest = strArg(args, "dest") orelse return fail(a, "missing `dest`", .{});
    var wanted: std.ArrayList([]const u8) = .empty;
    if (args == .object) if (args.object.get("entries")) |ev| {
        if (ev != .array) return fail(a, "`entries` must be an array of strings", .{});
        if (ev.array.items.len > 1000) return fail(a, "too many `entries` (max 1000)", .{});
        for (ev.array.items) |it| {
            if (it != .string) return fail(a, "`entries` must be an array of strings", .{});
            try wanted.append(a, it.string);
        }
    };
    var work = std.heap.ArenaAllocator.init(heap());
    defer work.deinit();
    const w = work.allocator();
    const op = try openArchive(a, w, io, cfg, path);
    const ar = switch (op) {
        .err => |m| return .{ .text = m, .is_error = true },
        .ok => |x| x,
    };
    // Resolve the selection.
    var sel: std.ArrayList(*const arc.Entry) = .empty;
    for (ar.entries) |*e| {
        if (wanted.items.len == 0 or selected(wanted.items, e.name)) try sel.append(w, e);
    }
    for (wanted.items) |n| {
        var hit = false;
        for (ar.entries) |e| {
            if (std.mem.eql(u8, n, e.name) or (n.len > 0 and n[n.len - 1] == '/' and std.mem.startsWith(u8, e.name, n))) {
                hit = true;
                break;
            }
        }
        if (!hit) return fail(a, "entry not found: {s}", .{try safeStr(a, n)});
    }
    // Preflight: validate everything before touching the filesystem.
    var total: u64 = 0;
    var seen = std.StringHashMap(void).init(w);
    for (sel.items) |e| {
        if (arc.unsafeName(e.name)) |why| {
            return fail(a, "refusing to extract: unsafe entry name ({s}): {s}", .{ @tagName(why), try safeStr(a, e.name) });
        }
        if (e.kind == .symlink or e.kind == .hardlink) {
            if (arc.unsafeName(e.link)) |why| {
                return fail(a, "refusing to extract: link {s} points outside ({s}): {s}", .{ try safeStr(a, e.name), @tagName(why), try safeStr(a, e.link) });
            }
            if (e.link.len > 0) {
                // Relative symlinks may still climb out via their own directory depth.
                if (e.kind == .symlink and linkEscapes(e.name, e.link)) return fail(a, "refusing to extract: link {s} escapes the destination", .{try safeStr(a, e.name)});
            }
            continue;
        }
        if (e.kind == .other) continue;
        const key = std.mem.trimEnd(u8, e.name, "/");
        const gop = try seen.getOrPut(key);
        if (gop.found_existing and e.kind == .file) return fail(a, "refusing to extract: duplicate entry name {s}", .{try safeStr(a, e.name)});
        gop.value_ptr.* = {};
        if (e.kind == .file) {
            if (e.size > cfg.limits.max_entry_bytes) return fail(a, "refusing to extract: {s} exceeds ZMCP_ARCHIVE_MAX_ENTRY_BYTES", .{try safeStr(a, e.name)});
            total +|= e.size;
        }
    }
    if (total > cfg.limits.max_total_bytes) return fail(a, "refusing to extract: {d} bytes exceeds ZMCP_ARCHIVE_MAX_TOTAL_BYTES ({d})", .{ total, cfg.limits.max_total_bytes });

    const dest_real = switch (confineDest(a, io, cfg, dest)) {
        .ok => |p| p,
        .err => |m| return .{ .text = m, .is_error = true },
    };
    const cwd = std.Io.Dir.cwd();
    var ddir = cwd.openDir(io, dest_real, .{}) catch |e| return fail(a, "cannot open dest: {s}", .{@errorName(e)});
    defer ddir.close(io);
    // Never overwrite: refuse up front if any target exists.
    for (sel.items) |e| {
        if (e.kind != .file) continue;
        if (ddir.statFile(io, e.name, .{})) |_| {
            return fail(a, "refusing to overwrite existing file: {s}", .{try safeStr(a, e.name)});
        } else |_| {}
    }

    var nfiles: usize = 0;
    var ndirs: usize = 0;
    var nbytes: u64 = 0;
    var skipped: std.ArrayList(u8) = .empty;
    var nskipped: usize = 0;
    for (sel.items) |e| {
        switch (e.kind) {
            .dir => {
                ddir.createDirPath(io, std.mem.trimEnd(u8, e.name, "/")) catch |err|
                    return fail(a, "extracted {d} files before error creating dir {s}: {s}", .{ nfiles, try safeStr(a, e.name), @errorName(err) });
                ndirs += 1;
            },
            .symlink, .hardlink, .other => {
                nskipped += 1;
                if (nskipped <= 10) {
                    try skipped.append(a, ' ');
                    try appendSafe(a, &skipped, e.name, 100);
                }
            },
            .file => {
                var scratch = std.heap.ArenaAllocator.init(w);
                defer scratch.deinit();
                const body = ar.read(scratch.allocator(), e, std.math.maxInt(usize)) catch |err|
                    return fail(a, "extracted {d} files before error reading {s}: {s}", .{ nfiles, try safeStr(a, e.name), arc.errMessage(err) });
                if (std.fs.path.dirname(e.name)) |parent| {
                    ddir.createDirPath(io, parent) catch |err|
                        return fail(a, "extracted {d} files before error creating {s}: {s}", .{ nfiles, try safeStr(a, parent), @errorName(err) });
                    // A pre-existing symlinked directory must not lead out of dest.
                    const pr = ddir.realPathFileAlloc(io, parent, scratch.allocator()) catch
                        return fail(a, "cannot resolve parent of {s}", .{try safeStr(a, e.name)});
                    if (!isInside(dest_real, pr)) return fail(a, "refusing to write through a link outside dest: {s}", .{try safeStr(a, e.name)});
                }
                var f = ddir.createFile(io, e.name, .{ .exclusive = true, .truncate = false, .resolve_beneath = true }) catch |err|
                    return fail(a, "extracted {d} files before error creating {s}: {s}", .{ nfiles, try safeStr(a, e.name), @errorName(err) });
                defer f.close(io);
                f.writeStreamingAll(io, body) catch |err|
                    return fail(a, "write failed for {s}: {s}", .{ try safeStr(a, e.name), @errorName(err) });
                nfiles += 1;
                nbytes += body.len;
            },
        }
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "extracted {d} files ({d} bytes) and {d} dirs into {s}", .{ nfiles, nbytes, ndirs, dest_real });
    if (nskipped > 0) try out.print(a, "; skipped {d} link/special entries (never created):{s}", .{ nskipped, skipped.items });
    return .{ .text = try out.toOwnedSlice(a) };
}

fn safeStr(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    try appendSafe(a, &o, s, 200);
    return o.toOwnedSlice(a);
}

/// True if a relative symlink target, resolved from the link's directory,
/// climbs above the archive root. (Targets with `..` are already rejected by
/// unsafeName; kept as defence in depth for future relaxation.)
fn linkEscapes(name: []const u8, target: []const u8) bool {
    var depth: i32 = 0;
    var it = std.mem.splitScalar(u8, std.fs.path.dirname(name) orelse "", '/');
    while (it.next()) |c| if (c.len > 0 and !std.mem.eql(u8, c, ".")) {
        depth += 1;
    };
    var t = std.mem.splitScalar(u8, target, '/');
    while (t.next()) |c| {
        if (std.mem.eql(u8, c, "..")) {
            depth -= 1;
            if (depth < 0) return true;
        } else if (c.len > 0 and !std.mem.eql(u8, c, ".")) depth += 1;
    }
    return false;
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,

    fn init(io: std.Io) !Fixture {
        var tmp = testing.tmpDir(.{});
        const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        return .{ .tmp = tmp, .root = root };
    }
    fn deinit(self: *Fixture) void {
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
    fn cfg(self: *Fixture, write: bool) Config {
        return .{ .root = self.root, .allow_write = write };
    }
};

fn parseArgs(a: Allocator, json: []const u8) !Value {
    return (try std.json.parseFromSliceLeaky(Value, a, json, .{}));
}

test "tools: schemas valid, marks right" {
    for (tool_table) |t| {
        const p = try std.json.parseFromSlice(Value, testing.allocator, t.input_schema_json, .{});
        p.deinit();
        try testing.expectEqual(!std.mem.eql(u8, t.name, "archive_extract"), t.read_only);
        try testing.expect(!t.destructive);
    }
}

test "list/read/search over zip and tar.gz" {
    const io = testing.io;
    var fx = try Fixture.init(io);
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const z = try arc.buildZip(testing.allocator, &.{
        .{ .name = "pkg/METADATA", .data = "Name: demo\nVersion: 1.0\n" },
        .{ .name = "pkg/bin.dat", .data = "\x00\x01\x02\x03binary" },
        .{ .name = "evil/../../x", .data = "pwn" },
    });
    defer testing.allocator.free(z);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "demo.whl", .data = z });
    const cfg = fx.cfg(false);

    const l = try listImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"demo.whl\"}"));
    try testing.expect(!l.is_error);
    try testing.expect(std.mem.indexOf(u8, l.text, "zip: 3 entries") != null);
    try testing.expect(std.mem.indexOf(u8, l.text, "pkg/METADATA") != null);
    try testing.expect(std.mem.indexOf(u8, l.text, "[unsafe]") != null);

    const r = try readImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"demo.whl\",\"entry\":\"pkg/METADATA\"}"));
    try testing.expect(std.mem.indexOf(u8, r.text, "Version: 1.0") != null);
    const r2 = try readImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"demo.whl\",\"entry\":\"pkg/bin.dat\"}"));
    try testing.expect(std.mem.startsWith(u8, r2.text, "binary entry, 10 bytes"));
    try testing.expect(std.mem.indexOf(u8, r2.text, "00010203") != null);
    const r3 = try readImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"demo.whl\",\"entry\":\"nope\"}"));
    try testing.expect(r3.is_error);
    const r4 = try readImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"demo.whl\",\"entry\":\"pkg/METADATA\",\"max_bytes\":6}"));
    try testing.expect(std.mem.indexOf(u8, r4.text, "showing first 6") != null);

    const s = try searchImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"demo.whl\",\"pattern\":\"meta\"}"));
    try testing.expect(std.mem.indexOf(u8, s.text, "pkg/METADATA") != null);
    try testing.expect(std.mem.indexOf(u8, s.text, "bin.dat") == null);
    const s2 = try searchImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"demo.whl\",\"pattern\":\"\",\"content\":\"version\"}"));
    try testing.expect(std.mem.indexOf(u8, s2.text, "pkg/METADATA:2: Version: 1.0") != null);

    const tr = try arc.buildTar(testing.allocator, &.{.{ .name = "package/package.json", .data = "{\"name\":\"x\"}" }});
    defer testing.allocator.free(tr);
    const gz = try arc.gzipBytes(testing.allocator, tr);
    defer testing.allocator.free(gz);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "noext", .data = gz });
    const l2 = try listImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"noext\"}"));
    try testing.expect(std.mem.startsWith(u8, l2.text, "tar.gz: 1 entries"));
}

test "confinement of archive path" {
    const io = testing.io;
    var fx = try Fixture.init(io);
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try listImpl(a, io, fx.cfg(false), try parseArgs(a, "{\"path\":\"/etc/passwd\"}"));
    try testing.expect(r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.text, "outside") != null);
    const r2 = try listImpl(a, io, fx.cfg(false), try parseArgs(a, "{\"path\":\"../../etc/passwd\"}"));
    try testing.expect(r2.is_error);
}

test "extract: gated, additive, confined" {
    const io = testing.io;
    var fx = try Fixture.init(io);
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const z = try arc.buildZip(testing.allocator, &.{
        .{ .name = "d/" },
        .{ .name = "d/a.txt", .data = "AAA" },
        .{ .name = "b.txt", .data = "BBB" },
        .{ .name = "ln", .data = "a.txt", .deflate = false, .symlink = true },
    });
    defer testing.allocator.free(z);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "ok.zip", .data = z });

    // gated
    const g = try extractImpl(a, io, fx.cfg(false), try parseArgs(a, "{\"path\":\"ok.zip\",\"dest\":\"out\"}"));
    try testing.expect(g.is_error);
    try testing.expect(std.mem.indexOf(u8, g.text, "ALLOW_WRITE") != null);
    try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "out", .{}));

    const cfg = fx.cfg(true);
    const r = try extractImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"ok.zip\",\"dest\":\"out/sub\",\"entries\":[\"d/\",\"b.txt\"]}"));
    try testing.expect(!r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.text, "extracted 2 files") != null);
    var buf: [16]u8 = undefined;
    const got = try fx.tmp.dir.readFile(io, "out/sub/d/a.txt", &buf);
    try testing.expectEqualStrings("AAA", got);

    // no overwrite
    const r2 = try extractImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"ok.zip\",\"dest\":\"out/sub\"}"));
    try testing.expect(r2.is_error);
    try testing.expect(std.mem.indexOf(u8, r2.text, "overwrite") != null);

    // links are skipped, not created
    const r3 = try extractImpl(a, io, cfg, try parseArgs(a, "{\"path\":\"ok.zip\",\"dest\":\"out2\"}"));
    try testing.expect(!r3.is_error);
    try testing.expect(std.mem.indexOf(u8, r3.text, "skipped 1 link") != null);
    try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "out2/ln", .{}));

    // dest escapes
    for ([_][]const u8{ "{\"path\":\"ok.zip\",\"dest\":\"../escape\"}", "{\"path\":\"ok.zip\",\"dest\":\"/tmp/zz-archive-escape\"}" }) |j| {
        const e = try extractImpl(a, io, cfg, try parseArgs(a, j));
        try testing.expect(e.is_error);
    }
}

test "extract: zip slip names refuse the whole archive before writing" {
    const io = testing.io;
    var fx = try Fixture.init(io);
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = [_][]const u8{ "../evil.txt", "/abs.txt", "a/../../evil", "C:/win.txt", "back\\slash.txt", "ok/../../../x" };
    for (bad) |nm| {
        const z = try arc.buildZip(testing.allocator, &.{ .{ .name = "good.txt", .data = "g" }, .{ .name = nm, .data = "x" } });
        defer testing.allocator.free(z);
        try fx.tmp.dir.writeFile(io, .{ .sub_path = "bad.zip", .data = z });
        const r = try extractImpl(a, io, fx.cfg(true), try parseArgs(a, "{\"path\":\"bad.zip\",\"dest\":\"o\"}"));
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.text, "unsafe entry name") != null);
        try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "o/good.txt", .{}));
    }
    // tar link pointing outside
    const tr = try arc.buildTar(testing.allocator, &.{
        .{ .name = "ln", .typ = '2', .link = "../../etc/passwd" },
    });
    defer testing.allocator.free(tr);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "l.tar", .data = tr });
    const r = try extractImpl(a, io, fx.cfg(true), try parseArgs(a, "{\"path\":\"l.tar\",\"dest\":\"o2\"}"));
    try testing.expect(r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.text, "points outside") != null);
    const tr2 = try arc.buildTar(testing.allocator, &.{.{ .name = "hl", .typ = '1', .link = "/etc/passwd" }});
    defer testing.allocator.free(tr2);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "h.tar", .data = tr2 });
    const r2 = try extractImpl(a, io, fx.cfg(true), try parseArgs(a, "{\"path\":\"h.tar\",\"dest\":\"o3\"}"));
    try testing.expect(r2.is_error);
}

test "extract: caps on declared size and ratio bomb" {
    const io = testing.io;
    var fx = try Fixture.init(io);
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const z = try arc.buildZip(testing.allocator, &.{.{ .name = "big", .data = "x", .declared = 0xFFFFFFF0 }});
    defer testing.allocator.free(z);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "big.zip", .data = z });
    const r = try extractImpl(a, io, fx.cfg(true), try parseArgs(a, "{\"path\":\"big.zip\",\"dest\":\"o\"}"));
    try testing.expect(r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.text, "MAX_ENTRY_BYTES") != null);

    const zeros = try testing.allocator.alloc(u8, 4 << 20);
    defer testing.allocator.free(zeros);
    @memset(zeros, 0);
    const bz = try arc.buildZip(testing.allocator, &.{.{ .name = "zeros", .data = zeros }});
    defer testing.allocator.free(bz);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "bomb.zip", .data = bz });
    const r2 = try extractImpl(a, io, fx.cfg(true), try parseArgs(a, "{\"path\":\"bomb.zip\",\"dest\":\"o2\"}"));
    try testing.expect(r2.is_error);
    try testing.expect(std.mem.indexOf(u8, r2.text, "ratio") != null);
    try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "o2/zeros", .{}));
}

test "linkEscapes" {
    try testing.expect(!linkEscapes("a/b/ln", "x/y"));
    try testing.expect(linkEscapes("ln", "../x"));
    try testing.expect(!linkEscapes("a/ln", "../x"));
}

test {
    _ = arc;
}
