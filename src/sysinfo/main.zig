//! zmcp-sysinfo — "what holds port 3000", "why is the disk full", "what's running".
//!
//! Linux: pure Zig over /proc and statfs (no CLI, no shell). macOS/Windows
//! compile and answer "not supported on this OS yet" (sys_largest is portable).
//!
//! Tools:
//!   sys_overview  os, kernel, uptime, load, cpus, memory, swap     (read-only)
//!   sys_processes pid/ppid/uid/rss/cpu%/name; opt. redacted cmdline (read-only)
//!   sys_ports     listening TCP/UDP sockets -> owning pid          (read-only)
//!   sys_disk      mounts with size/used/avail                       (read-only)
//!   sys_largest   largest files/dirs under a path, root-confined    (read-only)
//!   sys_kill      SIGTERM/SIGKILL a pid, needs ZMCP_SYSINFO_ALLOW_KILL=1 (destructive)
//!
//! Env: ZMCP_SYSINFO_ROOT (sys_largest confinement, default cwd),
//!      ZMCP_SYSINFO_ALLOW_KILL=1, ZMCP_SYSINFO_PROC_ROOT (test-only /proc
//!      replacement). Environment variable VALUES of other processes are never read.

const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp");
const parse = @import("parse.zig");

const is_linux = builtin.os.tag == .linux;
const MAX_OUT: usize = 64 * 1024;

pub fn main(init: std.process.Init) !void {
    try mcp.run(init.gpa, init.io, .{ .name = "zmcp-sysinfo", .version = "0.1.0" }, &tool_table);
}

const tool_table = [_]mcp.ToolDef{
    .{
        .name = "sys_overview",
        .description = "OS, kernel, uptime, load, CPU count, memory and swap.",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}",
        .handler = handleOverview,
        .read_only = true,
    },
    .{
        .name = "sys_processes",
        .description = "Top processes by cpu or mem (pid, ppid, uid, rss, cpu% over 200ms). full=true adds a secret-redacted cmdline.",
        .input_schema_json =
        \\{"type":"object","properties":{"sort":{"type":"string","enum":["cpu","mem"]},"limit":{"type":"integer","description":"1-200, default 20"},"filter":{"type":"string","description":"name substring"},"full":{"type":"boolean"}},"additionalProperties":false}
        ,
        .handler = handleProcesses,
        .read_only = true,
    },
    .{
        .name = "sys_ports",
        .description = "Listening TCP/UDP ports with owning pid/process (owner needs /proc access).",
        .input_schema_json =
        \\{"type":"object","properties":{"port":{"type":"integer","description":"only this port"}},"additionalProperties":false}
        ,
        .handler = handlePorts,
        .read_only = true,
    },
    .{
        .name = "sys_disk",
        .description = "Mounted filesystems with size/used/avail; path= picks its mount. Pseudo fs hidden unless all=true.",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"all":{"type":"boolean"}},"additionalProperties":false}
        ,
        .handler = handleDisk,
        .read_only = true,
    },
    .{
        .name = "sys_largest",
        .description = "Largest files/dirs under path (inside ZMCP_SYSINFO_ROOT, default cwd); node and time capped.",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"limit":{"type":"integer","description":"1-100, default 20"},"depth":{"type":"integer","description":"dir depth to list, 1-6, default 2"}},"required":["path"],"additionalProperties":false}
        ,
        .handler = handleLargest,
        .read_only = true,
    },
    .{
        .name = "sys_kill",
        .description = "Send SIGTERM or SIGKILL to a pid. Needs ZMCP_SYSINFO_ALLOW_KILL=1; refuses pid 1, self and parent.",
        .input_schema_json =
        \\{"type":"object","properties":{"pid":{"type":"integer"},"signal":{"type":"string","enum":["term","kill"]}},"required":["pid","signal"],"additionalProperties":false}
        ,
        .handler = handleKill,
        .destructive = true,
    },
};

// ------------------------------------------------------------------ plumbing

/// Test seams (the env vars are the production route).
var g_proc_root: ?[]const u8 = null;
var g_sample_ms: u64 = 200;
var g_allow_kill: ?bool = null;
var g_root: ?[]const u8 = null;
var g_statfs: *const fn (std.mem.Allocator, []const u8) ?Statfs = realStatfs;

fn getArg(args: std.json.Value, key: []const u8) ?std.json.Value {
    if (args != .object) return null;
    return args.object.get(key);
}

fn strArg(args: std.json.Value, key: []const u8) ?[]const u8 {
    const v = getArg(args, key) orelse return null;
    return if (v == .string) v.string else null;
}

fn boolArg(args: std.json.Value, key: []const u8) bool {
    const v = getArg(args, key) orelse return false;
    return v == .bool and v.bool;
}

/// Clamped integer arg; floats must be finite and are range-checked first.
fn intArg(args: std.json.Value, key: []const u8, default: i64, lo: i64, hi: i64) i64 {
    const v = getArg(args, key) orelse return default;
    const n: i64 = switch (v) {
        .integer => |i| i,
        .float => |f| blk: {
            if (!std.math.isFinite(f)) return default;
            if (f < @as(f64, @floatFromInt(lo))) break :blk lo;
            if (f > @as(f64, @floatFromInt(hi))) break :blk hi;
            break :blk @intFromFloat(f);
        },
        else => return default,
    };
    return std.math.clamp(n, lo, hi);
}

const Out = struct { text: []const u8, err: bool = false };

fn fail(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Out {
    return .{ .text = std.fmt.allocPrint(a, fmt, args) catch "error", .err = true };
}

fn unsupported(a: std.mem.Allocator, what: []const u8) Out {
    return fail(a, "{s}: not supported on this OS yet (Linux only)", .{what});
}

/// Run `f` in an arena and hand its text back on the caller's allocator,
/// capped at 64 KiB with a hint.
fn run(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value, comptime f: fn (std.mem.Allocator, std.Io, std.json.Value) anyerror!Out) !mcp.ToolResult {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const out = f(arena.allocator(), io, args) catch |e| Out{ .text = std.fmt.allocPrint(arena.allocator(), "error: {s}", .{@errorName(e)}) catch "error", .err = true };
    var text = out.text;
    var suffix: []const u8 = "";
    if (text.len > MAX_OUT) {
        const n = mcp.utf8SafeLen(text, MAX_OUT);
        const cut = std.mem.lastIndexOfScalar(u8, text[0..n], '\n') orelse n;
        text = text[0..cut];
        suffix = "\n[truncated at 64 KiB: narrow with limit/filter/port/path]";
    }
    return .{ .text = try std.mem.concat(alloc, u8, &.{ text, suffix }), .is_error = out.err };
}

fn procRoot(a: std.mem.Allocator, io: std.Io) []const u8 {
    if (g_proc_root) |r| return r;
    if (mcp.envAlloc(a, io, "ZMCP_SYSINFO_PROC_ROOT")) |v| if (v.len > 0) return v;
    return "/proc";
}

fn readProc(a: std.mem.Allocator, io: std.Io, rel: []const u8, limit: usize) ?[]u8 {
    const root = procRoot(a, io);
    const path = std.fmt.allocPrint(a, "{s}/{s}", .{ root, rel }) catch return null;
    // /proc files report size 0, so read them as a stream rather than by stat size.
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var fr = file.readerStreaming(io, &.{});
    return fr.interface.allocRemaining(a, .limited(limit)) catch null;
}

fn nowMs(io: std.Io) i64 {
    const ns: i96 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

fn kb(buf: []u8, v: u64) []const u8 {
    return parse.human(buf, v *| 1024);
}

// ------------------------------------------------------------------ overview

fn handleOverview(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) !mcp.ToolResult {
    return run(alloc, io, args, overview);
}

fn overview(a: std.mem.Allocator, io: std.Io, _: std.json.Value) !Out {
    if (!is_linux) return unsupported(a, "sys_overview");
    var b: std.ArrayList(u8) = .empty;
    const ostype = std.mem.trim(u8, readProc(a, io, "sys/kernel/ostype", 256) orelse "Linux", " \n");
    const rel = std.mem.trim(u8, readProc(a, io, "sys/kernel/osrelease", 256) orelse "?", " \n");
    try b.print(a, "os: {s}\nkernel: {s}\n", .{ ostype, rel });
    if (readProc(a, io, "uptime", 256)) |t| if (parse.parseUptime(t)) |up| {
        const s: u64 = @intFromFloat(@min(up, 1e12));
        try b.print(a, "uptime: {d}d {d}h {d}m ({d}s)\n", .{ s / 86400, (s % 86400) / 3600, (s % 3600) / 60, s });
    };
    if (readProc(a, io, "loadavg", 256)) |t| if (parse.parseLoad(t)) |l| try b.print(a, "load: {s} {s} {s}\n", .{ l[0], l[1], l[2] });
    if (readProc(a, io, "stat", 1 << 20)) |t| try b.print(a, "cpus: {d}\n", .{parse.countCpus(t)});
    if (readProc(a, io, "meminfo", 1 << 16)) |t| {
        const m = parse.parseMeminfo(t);
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        var b3: [32]u8 = undefined;
        try b.print(a, "mem: total {s} available {s} used {s}\n", .{ kb(&b1, m.total_kb), kb(&b2, m.avail_kb), kb(&b3, m.total_kb -| m.avail_kb) });
        var s1: [32]u8 = undefined;
        var s2: [32]u8 = undefined;
        try b.print(a, "swap: total {s} used {s}\n", .{ kb(&s1, m.swap_total_kb), kb(&s2, m.swap_total_kb -| m.swap_free_kb) });
    }
    return .{ .text = b.items };
}

// ----------------------------------------------------------------- processes

const Proc = struct { pid: u32, ppid: u32, uid: ?u32, rss: u64, name: []const u8, ticks1: u64, pct: f64 = 0, cmd: []const u8 = "" };

fn pidFromName(name: []const u8) ?u32 {
    if (name.len == 0 or name.len > 10) return null;
    for (name) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, name, 10) catch null;
}

fn handleProcesses(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) !mcp.ToolResult {
    return run(alloc, io, args, processes);
}

fn processes(a: std.mem.Allocator, io: std.Io, args: std.json.Value) !Out {
    if (!is_linux) return unsupported(a, "sys_processes");
    const sort = strArg(args, "sort") orelse "cpu";
    const by_cpu = std.mem.eql(u8, sort, "cpu");
    if (!by_cpu and !std.mem.eql(u8, sort, "mem")) return fail(a, "sort must be cpu or mem", .{});
    const limit: usize = @intCast(intArg(args, "limit", 20, 1, 200));
    const filter = strArg(args, "filter");
    const full = boolArg(args, "full");

    const root = procRoot(a, io);
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return fail(a, "cannot open {s}", .{root});
    defer dir.close(io);
    var list: std.ArrayList(Proc) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        const pid = pidFromName(ent.name) orelse continue;
        const stat_rel = try std.fmt.allocPrint(a, "{d}/stat", .{pid});
        const st_txt = readProc(a, io, stat_rel, 1 << 14) orelse continue;
        const ps = parse.parseStat(st_txt) orelse continue;
        if (filter) |f| if (f.len > 0 and std.ascii.findIgnoreCase(ps.name, f) == null) continue;
        const uid = if (readProc(a, io, try std.fmt.allocPrint(a, "{d}/status", .{pid}), 1 << 14)) |s| parse.parseUid(s) else null;
        try list.append(a, .{ .pid = pid, .ppid = ps.ppid, .uid = uid, .rss = ps.rss_pages * 4096, .name = ps.name, .ticks1 = ps.ticks });
    }

    // second sample for cpu%
    const t0 = nowMs(io);
    if (g_sample_ms > 0) io.sleep(.fromMilliseconds(@intCast(g_sample_ms)), .awake) catch {};
    const elapsed: u64 = @intCast(@max(1, nowMs(io) - t0));
    for (list.items) |*p| {
        const txt = readProc(a, io, try std.fmt.allocPrint(a, "{d}/stat", .{p.pid}), 1 << 14) orelse continue;
        const ps = parse.parseStat(txt) orelse continue;
        p.pct = parse.cpuPct(ps.ticks -| p.ticks1, elapsed);
    }

    const Cmp = struct {
        by_cpu: bool,
        fn less(c: @This(), x: Proc, y: Proc) bool {
            if (c.by_cpu) {
                if (x.pct != y.pct) return x.pct > y.pct;
                return x.rss > y.rss;
            }
            if (x.rss != y.rss) return x.rss > y.rss;
            return x.pid < y.pid;
        }
    };
    std.mem.sort(Proc, list.items, Cmp{ .by_cpu = by_cpu }, Cmp.less);

    const shown = @min(limit, list.items.len);
    var b: std.ArrayList(u8) = .empty;
    try b.print(a, "{d} of {d} processes (sort={s}); cpu% 100=one core\npid ppid uid rss cpu% name\n", .{ shown, list.items.len, sort });
    for (list.items[0..shown]) |*p| {
        var hb: [32]u8 = undefined;
        try b.print(a, "{d} {d} ", .{ p.pid, p.ppid });
        if (p.uid) |u| try b.print(a, "{d}", .{u}) else try b.appendSlice(a, "?");
        try b.print(a, " {s} {d:.1} {s}", .{ parse.human(&hb, p.rss), p.pct, p.name });
        if (full) {
            if (readProc(a, io, try std.fmt.allocPrint(a, "{d}/cmdline", .{p.pid}), 1 << 16)) |raw| {
                if (raw.len > 0) try b.print(a, " | {s}", .{try parse.redactCmdline(a, raw, 512)});
            }
        }
        try b.append(a, '\n');
    }
    return .{ .text = b.items };
}

// --------------------------------------------------------------------- ports

const Listener = struct { proto: []const u8, e: parse.NetEntry };

fn handlePorts(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) !mcp.ToolResult {
    return run(alloc, io, args, ports);
}

fn ports(a: std.mem.Allocator, io: std.Io, args: std.json.Value) !Out {
    if (!is_linux) return unsupported(a, "sys_ports");
    const want: ?u16 = if (getArg(args, "port") != null) @intCast(intArg(args, "port", 0, 0, 65535)) else null;
    const files = [_]struct { rel: []const u8, proto: []const u8, v6: bool, state: u8 }{
        .{ .rel = "net/tcp", .proto = "tcp", .v6 = false, .state = 0x0A },
        .{ .rel = "net/tcp6", .proto = "tcp6", .v6 = true, .state = 0x0A },
        .{ .rel = "net/udp", .proto = "udp", .v6 = false, .state = 0x07 },
        .{ .rel = "net/udp6", .proto = "udp6", .v6 = true, .state = 0x07 },
    };
    var ls: std.ArrayList(Listener) = .empty;
    var any_file = false;
    for (files) |f| {
        const txt = readProc(a, io, f.rel, 4 << 20) orelse continue;
        any_file = true;
        var lines = std.mem.splitScalar(u8, txt, '\n');
        while (lines.next()) |l| {
            const e = parse.parseNetLine(l, f.v6) orelse continue;
            if (e.state != f.state) continue;
            if (want) |w| if (e.port != w) continue;
            try ls.append(a, .{ .proto = f.proto, .e = e });
        }
    }
    if (!any_file) return fail(a, "cannot read {s}/net/tcp", .{procRoot(a, io)});

    // inode -> pid via /proc/*/fd (only unreadable fds are skipped)
    var owners = std.AutoHashMap(u64, u32).init(a);
    var needed = std.AutoHashMap(u64, void).init(a);
    for (ls.items) |l| if (l.e.inode != 0) try needed.put(l.e.inode, {});
    var denied: usize = 0;
    if (needed.count() > 0) {
        const root = procRoot(a, io);
        if (std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true })) |d0| {
            var d = d0;
            defer d.close(io);
            var it = d.iterate();
            var budget: usize = 200_000;
            while (it.next(io) catch null) |ent| {
                if (owners.count() >= needed.count() or budget == 0) break;
                const pid = pidFromName(ent.name) orelse continue;
                const fdp = try std.fmt.allocPrint(a, "{s}/{d}/fd", .{ root, pid });
                var fdd = std.Io.Dir.cwd().openDir(io, fdp, .{ .iterate = true }) catch {
                    denied += 1;
                    continue;
                };
                defer fdd.close(io);
                var fit = fdd.iterate();
                while (fit.next(io) catch null) |fe| {
                    if (budget == 0) break;
                    budget -= 1;
                    var lb: [128]u8 = undefined;
                    const n = fdd.readLink(io, fe.name, &lb) catch continue;
                    const ino = parse.parseSocketLink(lb[0..n]) orelse continue;
                    if (needed.contains(ino) and !owners.contains(ino)) try owners.put(ino, pid);
                }
            }
        } else |_| {}
    }

    var b: std.ArrayList(u8) = .empty;
    if (ls.items.len == 0) {
        try b.print(a, "no listeners{s}\n", .{if (want != null) " on that port" else ""});
        return .{ .text = b.items };
    }
    try b.print(a, "{d} listener(s)\nproto local pid process uid\n", .{ls.items.len});
    var unowned: usize = 0;
    for (ls.items) |l| {
        try b.print(a, "{s} {s} ", .{ l.proto, try parse.formatAddr(a, l.e) });
        if (owners.get(l.e.inode)) |pid| {
            const nm = if (readProc(a, io, try std.fmt.allocPrint(a, "{d}/comm", .{pid}), 256)) |c| std.mem.trim(u8, c, " \n") else "?";
            const uid = if (readProc(a, io, try std.fmt.allocPrint(a, "{d}/status", .{pid}), 1 << 14)) |s| parse.parseUid(s) else null;
            try b.print(a, "{d} {s} ", .{ pid, nm });
            if (uid) |u| try b.print(a, "{d}\n", .{u}) else try b.appendSlice(a, "?\n");
        } else {
            unowned += 1;
            try b.appendSlice(a, "? ? ?\n");
        }
    }
    if (unowned > 0) try b.print(a, "note: {d} owner(s) unknown (socket in another user's process or namespace; {d} pid fd dirs unreadable)\n", .{ unowned, denied });
    return .{ .text = b.items };
}

// ---------------------------------------------------------------------- disk

const Statfs = struct { bsize: u64, blocks: u64, bfree: u64, bavail: u64 };

const RawStatfs = extern struct {
    type: i64,
    bsize: i64,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    namelen: i64,
    frsize: i64,
    flags: i64,
    spare: [4]i64,
};

fn realStatfs(a: std.mem.Allocator, path: []const u8) ?Statfs {
    if (comptime !(is_linux and @sizeOf(usize) == 8)) return null;
    const z = a.dupeZ(u8, path) catch return null;
    var raw: RawStatfs = undefined;
    const rc = std.os.linux.syscall2(.statfs, @intFromPtr(z.ptr), @intFromPtr(&raw));
    if (rc > std.math.maxInt(usize) - 4096) return null;
    const bs: u64 = @intCast(if (raw.frsize > 0) raw.frsize else raw.bsize);
    return .{ .bsize = bs, .blocks = raw.blocks, .bfree = raw.bfree, .bavail = raw.bavail };
}

fn handleDisk(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) !mcp.ToolResult {
    return run(alloc, io, args, disk);
}

fn disk(a: std.mem.Allocator, io: std.Io, args: std.json.Value) !Out {
    if (!is_linux) return unsupported(a, "sys_disk");
    const all = boolArg(args, "all");
    const path = strArg(args, "path");
    if (path) |p| if (p.len == 0 or p[0] != '/' or std.mem.indexOfScalar(u8, p, 0) != null) return fail(a, "path must be absolute", .{});
    const txt = readProc(a, io, "self/mounts", 1 << 20) orelse return fail(a, "cannot read {s}/self/mounts", .{procRoot(a, io)});

    var mounts: std.ArrayList(parse.Mount) = .empty;
    var lines = std.mem.splitScalar(u8, txt, '\n');
    while (lines.next()) |l| {
        const m = (try parse.parseMountLine(a, l)) orelse continue;
        if (!all and path == null and parse.isPseudoFs(m.fstype)) continue;
        try mounts.append(a, m);
    }

    var pick: ?parse.Mount = null;
    if (path) |p| {
        // later mounts shadow earlier ones; prefer the longest mount point
        for (mounts.items) |m| if (parse.isUnder(m.point, p) and (pick == null or m.point.len >= pick.?.point.len)) {
            pick = m;
        };
        if (pick == null) return fail(a, "no mount contains {s}", .{p});
    }

    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "mount fstype size used avail use% device\n");
    var seen = std.StringHashMap(void).init(a);
    for (mounts.items) |m| {
        if (pick) |pk| if (!std.mem.eql(u8, pk.point, m.point) or !std.mem.eql(u8, pk.dev, m.dev)) continue;
        if (!all and pick == null) {
            if (seen.contains(m.point)) continue;
            try seen.put(m.point, {});
        }
        const sf = g_statfs(a, m.point) orelse continue;
        if (sf.blocks == 0 and !all and pick == null) continue;
        const size = sf.blocks *| sf.bsize;
        const used = (sf.blocks -| sf.bfree) *| sf.bsize;
        const avail = sf.bavail *| sf.bsize;
        const denom = used +| avail;
        const pct: u64 = if (denom == 0) 0 else (used *| 100 + denom - 1) / denom;
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        var b3: [32]u8 = undefined;
        try b.print(a, "{s} {s} {s} {s} {s} {d}% {s}\n", .{ m.point, m.fstype, parse.human(&b1, size), parse.human(&b2, used), parse.human(&b3, avail), pct, m.dev });
    }
    return .{ .text = b.items };
}

// ------------------------------------------------------------------- largest

const Item = struct { path: []const u8, size: u64, is_dir: bool };

const Walk = struct {
    a: std.mem.Allocator,
    io: std.Io,
    limit: usize,
    max_depth: usize,
    deadline: i64,
    nodes: usize = 0,
    errors: usize = 0,
    capped: bool = false,
    top: std.ArrayList(Item) = .empty,

    const MAX_NODES: usize = 200_000;
    const MAX_RECURSION: usize = 64;

    fn offer(w: *Walk, path: []const u8, size: u64, is_dir: bool) !void {
        if (w.top.items.len >= w.limit and size <= w.top.items[w.top.items.len - 1].size) return;
        var i: usize = 0;
        while (i < w.top.items.len and w.top.items[i].size >= size) i += 1;
        try w.top.insert(w.a, i, .{ .path = try w.a.dupe(u8, path), .size = size, .is_dir = is_dir });
        if (w.top.items.len > w.limit) _ = w.top.pop();
    }

    fn walk(w: *Walk, dir: std.Io.Dir, rel: []const u8, depth: usize) u64 {
        var total: u64 = 0;
        var it = dir.iterate();
        while (true) {
            const ent = (it.next(w.io) catch {
                w.errors += 1;
                break;
            }) orelse break;
            w.nodes += 1;
            if (w.nodes > MAX_NODES or nowMs(w.io) > w.deadline) {
                w.capped = true;
                break;
            }
            const child = if (rel.len == 0) w.a.dupe(u8, ent.name) catch continue else std.fmt.allocPrint(w.a, "{s}/{s}", .{ rel, ent.name }) catch continue;
            switch (ent.kind) {
                .file => {
                    const st = dir.statFile(w.io, ent.name, .{ .follow_symlinks = false }) catch {
                        w.errors += 1;
                        continue;
                    };
                    total +|= st.size;
                    w.offer(child, st.size, false) catch {};
                },
                .directory => {
                    if (depth >= MAX_RECURSION) {
                        w.capped = true;
                        continue;
                    }
                    var sub = dir.openDir(w.io, ent.name, .{ .iterate = true, .follow_symlinks = false }) catch {
                        w.errors += 1;
                        continue;
                    };
                    defer sub.close(w.io);
                    const sz = w.walk(sub, child, depth + 1);
                    total +|= sz;
                    if (depth + 1 <= w.max_depth) w.offer(child, sz, true) catch {};
                    if (w.capped) break;
                },
                else => {},
            }
        }
        return total;
    }
};

fn handleLargest(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) !mcp.ToolResult {
    return run(alloc, io, args, largest);
}

fn largest(a: std.mem.Allocator, io: std.Io, args: std.json.Value) !Out {
    const path = strArg(args, "path") orelse return fail(a, "path required", .{});
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return fail(a, "invalid path", .{});
    const cwd = std.Io.Dir.cwd();
    const root_arg: []const u8 = g_root orelse blk: {
        if (mcp.envAlloc(a, io, "ZMCP_SYSINFO_ROOT")) |v| if (v.len > 0) break :blk v;
        break :blk ".";
    };
    const root = cwd.realPathFileAlloc(io, root_arg, a) catch return fail(a, "root not accessible", .{});
    const joined = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(a, &.{ root, path });
    const real = cwd.realPathFileAlloc(io, joined, a) catch return fail(a, "path not found: {s}", .{path});
    if (!parse.isUnder(root, real)) return fail(a, "path is outside ZMCP_SYSINFO_ROOT", .{});
    var base = cwd.openDir(io, real, .{ .iterate = true }) catch return fail(a, "not a readable directory: {s}", .{path});
    defer base.close(io);

    var w: Walk = .{
        .a = a,
        .io = io,
        .limit = @intCast(intArg(args, "limit", 20, 1, 100)),
        .max_depth = @intCast(intArg(args, "depth", 2, 1, 6)),
        .deadline = nowMs(io) + 5000,
    };
    const total = w.walk(base, "", 0);
    var b: std.ArrayList(u8) = .empty;
    var hb: [32]u8 = undefined;
    try b.print(a, "{s}: {s} total, {d} nodes scanned", .{ real, parse.human(&hb, total), w.nodes });
    if (w.errors > 0) try b.print(a, ", {d} unreadable", .{w.errors});
    if (w.capped) try b.appendSlice(a, " [PARTIAL: node/time cap hit, sizes are lower bounds]");
    try b.append(a, '\n');
    for (w.top.items) |it| {
        var sb: [32]u8 = undefined;
        try b.print(a, "{s} {s} {s}{s}\n", .{ parse.human(&sb, it.size), if (it.is_dir) "dir " else "file", it.path, if (it.is_dir) "/" else "" });
    }
    return .{ .text = b.items };
}

// ---------------------------------------------------------------------- kill

fn killAllowed(a: std.mem.Allocator, io: std.Io) bool {
    if (g_allow_kill) |v| return v;
    const v = mcp.envAlloc(a, io, "ZMCP_SYSINFO_ALLOW_KILL") orelse return false;
    return std.mem.eql(u8, std.mem.trim(u8, v, " \n"), "1");
}

fn handleKill(alloc: std.mem.Allocator, io: std.Io, args: std.json.Value) !mcp.ToolResult {
    return run(alloc, io, args, kill);
}

fn kill(a: std.mem.Allocator, io: std.Io, args: std.json.Value) !Out {
    if (!killAllowed(a, io)) return fail(a, "sys_kill refused: set ZMCP_SYSINFO_ALLOW_KILL=1 to enable", .{});
    if (!is_linux) return unsupported(a, "sys_kill");
    const pidv = getArg(args, "pid") orelse return fail(a, "pid required", .{});
    if (pidv != .integer) return fail(a, "pid must be an integer", .{});
    const pid = pidv.integer;
    if (pid <= 1 or pid > std.math.maxInt(i32)) return fail(a, "refused: pid {d} (pid 1, 0 and negative/group pids are never signalled)", .{pid});
    const sig_s = strArg(args, "signal") orelse return fail(a, "signal must be term or kill", .{});
    const sig: std.os.linux.SIG = if (std.mem.eql(u8, sig_s, "term")) .TERM else if (std.mem.eql(u8, sig_s, "kill")) .KILL else return fail(a, "signal must be term or kill", .{});
    const self_pid: i64 = std.os.linux.getpid();
    const parent: i64 = std.os.linux.getppid();
    if (pid == self_pid) return fail(a, "refused: that is this server's own pid", .{});
    if (pid == parent) return fail(a, "refused: that is this server's parent process", .{});
    const rc = std.os.linux.kill(@intCast(pid), sig);
    const err = std.os.linux.errno(rc);
    if (err != .SUCCESS) return fail(a, "kill {d} failed: {s}", .{ pid, @tagName(err) });
    return .{ .text = try std.fmt.allocPrint(a, "sent SIG{s} to pid {d}", .{ if (sig == .TERM) "TERM" else "KILL", pid }) };
}

// --------------------------------------------------------------------- tests

const testing = std.testing;

fn call(comptime f: anytype, args_json: []const u8) !mcp.ToolResult {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, args_json, .{});
    defer parsed.deinit();
    return f(testing.allocator, testing.io, parsed.value);
}

fn writeFile(dir: std.Io.Dir, sub: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(sub)) |d| try dir.createDirPath(testing.io, d);
    try dir.writeFile(testing.io, .{ .sub_path = sub, .data = data });
}

fn fixtureRoot(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(testing.io, buf);
    return buf[0..n];
}

fn buildProcFixture(d: std.Io.Dir) !void {
    try writeFile(d, "sys/kernel/ostype", "Linux\n");
    try writeFile(d, "sys/kernel/osrelease", "6.1.0-fake\n");
    try writeFile(d, "uptime", "93784.50 1000.00\n");
    try writeFile(d, "loadavg", "0.52 0.40 0.30 1/200 999\n");
    try writeFile(d, "stat", "cpu  1 1 1 1\ncpu0 1 1 1 1\ncpu1 1 1 1 1\nintr 0\n");
    try writeFile(d, "meminfo", "MemTotal: 8388608 kB\nMemFree: 1000 kB\nMemAvailable: 4194304 kB\nSwapTotal: 1048576 kB\nSwapFree: 524288 kB\n");
    try writeFile(d, "10/stat", "10 (node) S 1 10 10 0 -1 0 0 0 0 0 100 50 0 0 20 0 1 0 5 1000 2560 0 0\n");
    try writeFile(d, "10/status", "Name:\tnode\nUid:\t1000\t1000\t1000\t1000\n");
    try writeFile(d, "10/comm", "node\n");
    try writeFile(d, "10/cmdline", "node\x00server.js\x00--password=hunter2\x00--port=3000\x00");
    try writeFile(d, "20/stat", "20 (big proc) S 1 20 20 0 -1 0 0 0 0 0 1 1 0 0 20 0 1 0 5 1000 25600 0 0\n");
    try writeFile(d, "20/status", "Uid:\t0\t0\t0\t0\n");
    try writeFile(d, "self/mounts", "overlay / overlay rw 0 0\nproc /proc proc rw 0 0\n/dev/sdb1 /data ext4 rw 0 0\n");
    try writeFile(d, "net/tcp", "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n   0: 00000000:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 54321 1 0\n   1: 0100007F:0050 0100007F:9999 01 00000000:00000000 00:00000000 00000000  1000        0 11 1 0\n");
    try writeFile(d, "net/tcp6", "  sl  local_address\n   0: 00000000000000000000000001000000:0016 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 777 1 0\n");
    try writeFile(d, "net/udp", "  sl  local_address\n   0: 00000000:0035 00000000:0000 07 00000000:00000000 00:00000000 00000000     0        0 888 2 0\n");
    try writeFile(d, "net/udp6", "  sl  local_address\n");
    try d.createDirPath(testing.io, "10/fd");
    try d.symLink(testing.io, "socket:[54321]", "10/fd/3", .{});
}

fn fakeStatfs(_: std.mem.Allocator, path: []const u8) ?Statfs {
    if (std.mem.eql(u8, path, "/")) return .{ .bsize = 1024, .blocks = 1000, .bfree = 400, .bavail = 300 };
    if (std.mem.eql(u8, path, "/data")) return .{ .bsize = 4096, .blocks = 2560, .bfree = 2560, .bavail = 2560 };
    return null;
}

test "tool table marks" {
    var ro: usize = 0;
    for (tool_table) |t| {
        if (t.read_only) ro += 1;
        if (std.mem.eql(u8, t.name, "sys_kill")) try testing.expect(t.destructive and !t.read_only);
    }
    try testing.expectEqual(@as(usize, 5), ro);
}

test "fixture: overview, processes, ports, disk" {
    if (!is_linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try buildProcFixture(tmp.dir);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    g_proc_root = try fixtureRoot(&tmp, &pb);
    g_sample_ms = 0;
    g_statfs = fakeStatfs;
    defer {
        g_proc_root = null;
        g_sample_ms = 200;
        g_statfs = realStatfs;
    }

    const ov = try call(handleOverview, "{}");
    defer testing.allocator.free(ov.text);
    try testing.expect(std.mem.indexOf(u8, ov.text, "kernel: 6.1.0-fake") != null);
    try testing.expect(std.mem.indexOf(u8, ov.text, "uptime: 1d 2h 3m (93784s)") != null);
    try testing.expect(std.mem.indexOf(u8, ov.text, "cpus: 2") != null);
    try testing.expect(std.mem.indexOf(u8, ov.text, "total 8.0G available 4.0G used 4.0G") != null);
    try testing.expect(std.mem.indexOf(u8, ov.text, "swap: total 1.0G used 512.0M") != null);

    const pr = try call(handleProcesses, "{\"sort\":\"mem\"}");
    defer testing.allocator.free(pr.text);
    try testing.expect(std.mem.indexOf(u8, pr.text, "big proc") != null);
    try testing.expect(std.mem.indexOf(u8, pr.text, "100.0M") != null);
    try testing.expect(std.mem.indexOf(u8, pr.text, "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, pr.text, "--password") == null); // not full

    const pf = try call(handleProcesses, "{\"sort\":\"cpu\",\"filter\":\"NODE\",\"full\":true,\"limit\":5.0}");
    defer testing.allocator.free(pf.text);
    try testing.expect(std.mem.indexOf(u8, pf.text, "1 of 1 processes") != null);
    try testing.expect(std.mem.indexOf(u8, pf.text, "--password=<redacted>") != null);
    try testing.expect(std.mem.indexOf(u8, pf.text, "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, pf.text, "big proc") == null);

    const po = try call(handlePorts, "{}");
    defer testing.allocator.free(po.text);
    try testing.expect(std.mem.indexOf(u8, po.text, "tcp 0.0.0.0:3000 10 node 1000\n") != null);
    try testing.expect(std.mem.indexOf(u8, po.text, "tcp6 [::1]:22 ? ? ?") != null);
    try testing.expect(std.mem.indexOf(u8, po.text, "tcp6 [::1]:22") != null);
    try testing.expect(std.mem.indexOf(u8, po.text, "udp 0.0.0.0:53") != null);
    try testing.expect(std.mem.indexOf(u8, po.text, ":80 ") == null); // ESTABLISHED excluded
    const p1 = try call(handlePorts, "{\"port\":3000}");
    defer testing.allocator.free(p1.text);
    try testing.expect(std.mem.indexOf(u8, p1.text, "1 listener(s)") != null);
    const p2 = try call(handlePorts, "{\"port\":9}");
    defer testing.allocator.free(p2.text);
    try testing.expect(std.mem.indexOf(u8, p2.text, "no listeners") != null);

    const dk = try call(handleDisk, "{}");
    defer testing.allocator.free(dk.text);
    try testing.expect(std.mem.indexOf(u8, dk.text, "/ overlay 1000.0K 600.0K 300.0K 67% overlay") != null);
    try testing.expect(std.mem.indexOf(u8, dk.text, "/data ext4 10.0M 0B 10.0M 0%") != null);
    try testing.expect(std.mem.indexOf(u8, dk.text, "proc") == null);
    const d2 = try call(handleDisk, "{\"path\":\"/data/x/y\"}");
    defer testing.allocator.free(d2.text);
    try testing.expect(std.mem.indexOf(u8, d2.text, "/data ext4") != null and std.mem.indexOf(u8, d2.text, "overlay") == null);
    const d3 = try call(handleDisk, "{\"path\":\"rel\"}");
    defer testing.allocator.free(d3.text);
    try testing.expect(d3.is_error);
}

test "sys_largest confinement and ordering" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "root/a/big.bin", "x" ** 5000);
    try writeFile(tmp.dir, "root/a/deep/mid.bin", "x" ** 300);
    try writeFile(tmp.dir, "root/small.txt", "hi");
    try writeFile(tmp.dir, "outside/secret.txt", "nope");
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = try fixtureRoot(&tmp, &pb);
    const root = try std.fs.path.join(testing.allocator, &.{ base, "root" });
    defer testing.allocator.free(root);
    g_root = root;
    defer g_root = null;

    const r = try call(handleLargest, "{\"path\":\".\",\"limit\":3}");
    defer testing.allocator.free(r.text);
    try testing.expect(!r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.text, "5.2K") != null); // total 5302
    const first = std.mem.indexOf(u8, r.text, "a/big.bin").?;
    try testing.expect(std.mem.indexOf(u8, r.text, "dir  a/") != null);
    try testing.expect(first > 0);

    const esc = try call(handleLargest, "{\"path\":\"../outside\"}");
    defer testing.allocator.free(esc.text);
    try testing.expect(esc.is_error);
    try testing.expect(std.mem.indexOf(u8, esc.text, "outside") != null);
    const outside_abs = try std.fs.path.join(testing.allocator, &.{ base, "outside" });
    defer testing.allocator.free(outside_abs);
    const args2 = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}\"}}", .{outside_abs});
    defer testing.allocator.free(args2);
    const esc2 = try call(handleLargest, args2);
    defer testing.allocator.free(esc2.text);
    try testing.expect(esc2.is_error);
}

test "sys_kill gate and pid refusals" {
    defer g_allow_kill = null;
    g_allow_kill = false;
    const r0 = try call(handleKill, "{\"pid\":99999,\"signal\":\"term\"}");
    defer testing.allocator.free(r0.text);
    try testing.expect(r0.is_error and std.mem.indexOf(u8, r0.text, "ALLOW_KILL") != null);
    if (!is_linux) return;
    g_allow_kill = true;
    for ([_][]const u8{ "{\"pid\":1,\"signal\":\"kill\"}", "{\"pid\":0,\"signal\":\"term\"}", "{\"pid\":-5,\"signal\":\"term\"}", "{\"pid\":4,\"signal\":\"hup\"}" }) |a| {
        const r = try call(handleKill, a);
        defer testing.allocator.free(r.text);
        try testing.expect(r.is_error);
    }
    const own = try std.fmt.allocPrint(testing.allocator, "{{\"pid\":{d},\"signal\":\"term\"}}", .{std.os.linux.getpid()});
    defer testing.allocator.free(own);
    const r1 = try call(handleKill, own);
    defer testing.allocator.free(r1.text);
    try testing.expect(r1.is_error and std.mem.indexOf(u8, r1.text, "own pid") != null);
    const par = try std.fmt.allocPrint(testing.allocator, "{{\"pid\":{d},\"signal\":\"term\"}}", .{std.os.linux.getppid()});
    defer testing.allocator.free(par);
    const r2 = try call(handleKill, par);
    defer testing.allocator.free(r2.text);
    try testing.expect(r2.is_error);
}

test "real linux smoke" {
    if (!is_linux) return error.SkipZigTest;
    g_sample_ms = 50;
    defer g_sample_ms = 200;
    const ov = try call(handleOverview, "{}");
    defer testing.allocator.free(ov.text);
    try testing.expect(!ov.is_error);
    try testing.expect(std.mem.indexOf(u8, ov.text, "kernel: ") != null and std.mem.indexOf(u8, ov.text, "kernel: ?") == null);
    try testing.expect(std.mem.indexOf(u8, ov.text, "cpus: 0") == null and std.mem.indexOf(u8, ov.text, "mem: total 0B") == null);
    const pr = try call(handleProcesses, "{\"limit\":5}");
    defer testing.allocator.free(pr.text);
    try testing.expect(!pr.is_error and std.mem.indexOf(u8, pr.text, "pid ppid") != null and std.mem.indexOf(u8, pr.text, "5 of ") != null);
    const po = try call(handlePorts, "{}");
    defer testing.allocator.free(po.text);
    try testing.expect(!po.is_error);
    const dk = try call(handleDisk, "{}");
    defer testing.allocator.free(dk.text);
    try testing.expect(!dk.is_error and std.mem.indexOf(u8, dk.text, "mount fstype") != null and std.mem.count(u8, dk.text, "\n") >= 2);
}

test {
    _ = parse;
}
