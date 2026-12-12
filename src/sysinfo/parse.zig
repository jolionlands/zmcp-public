//! Pure parsers/formatters for /proc text and argv redaction. No I/O.

const std = @import("std");

pub const Meminfo = struct { total_kb: u64 = 0, avail_kb: u64 = 0, swap_total_kb: u64 = 0, swap_free_kb: u64 = 0 };

fn kbField(line: []const u8, key: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, line, key)) return null;
    var it = std.mem.tokenizeAny(u8, line[key.len..], " \t");
    const n = it.next() orelse return null;
    return std.fmt.parseInt(u64, n, 10) catch null;
}

pub fn parseMeminfo(text: []const u8) Meminfo {
    var m: Meminfo = .{};
    var free_kb: u64 = 0;
    var have_avail = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (kbField(l, "MemTotal:")) |v| m.total_kb = v;
        if (kbField(l, "MemAvailable:")) |v| {
            m.avail_kb = v;
            have_avail = true;
        }
        if (kbField(l, "MemFree:")) |v| free_kb = v;
        if (kbField(l, "SwapTotal:")) |v| m.swap_total_kb = v;
        if (kbField(l, "SwapFree:")) |v| m.swap_free_kb = v;
    }
    if (!have_avail) m.avail_kb = free_kb;
    return m;
}

pub fn parseUptime(text: []const u8) ?f64 {
    var it = std.mem.tokenizeAny(u8, text, " \t\n");
    const a = it.next() orelse return null;
    const v = std.fmt.parseFloat(f64, a) catch return null;
    if (!std.math.isFinite(v) or v < 0) return null;
    return v;
}

/// First three whitespace-separated fields of /proc/loadavg (verbatim text).
pub fn parseLoad(text: []const u8) ?[3][]const u8 {
    var it = std.mem.tokenizeAny(u8, text, " \t\n");
    const a = it.next() orelse return null;
    const b = it.next() orelse return null;
    const c = it.next() orelse return null;
    return .{ a, b, c };
}

/// Count "cpuN" lines of /proc/stat.
pub fn countCpus(text: []const u8) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (l.len > 3 and std.mem.startsWith(u8, l, "cpu") and std.ascii.isDigit(l[3])) n += 1;
    }
    return n;
}

pub const ProcStat = struct { name: []const u8, ppid: u32, ticks: u64, rss_pages: u64 };

/// Parse /proc/<pid>/stat. The comm field may contain spaces and parens, so
/// split on the FIRST '(' and LAST ')'.
pub fn parseStat(text: []const u8) ?ProcStat {
    const open = std.mem.indexOfScalar(u8, text, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    if (close <= open) return null;
    var it = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    var idx: usize = 0;
    var ppid: u32 = 0;
    var utime: u64 = 0;
    var stime: u64 = 0;
    var rss: u64 = 0;
    while (it.next()) |tok| : (idx += 1) {
        switch (idx) {
            1 => ppid = std.fmt.parseInt(u32, tok, 10) catch return null,
            11 => utime = std.fmt.parseInt(u64, tok, 10) catch return null,
            12 => stime = std.fmt.parseInt(u64, tok, 10) catch return null,
            21 => {
                rss = @intCast(@max(0, std.fmt.parseInt(i64, tok, 10) catch return null));
                break;
            },
            else => {},
        }
    }
    if (idx < 21) return null;
    return .{ .name = text[open + 1 .. close], .ppid = ppid, .ticks = utime +| stime, .rss_pages = rss };
}

pub fn parseUid(status: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, "Uid:")) {
            var it = std.mem.tokenizeAny(u8, l[4..], " \t");
            const t = it.next() orelse return null;
            return std.fmt.parseInt(u32, t, 10) catch null;
        }
    }
    return null;
}

/// cpu% (100 = one full core) from tick delta over an elapsed wall time, 100 Hz ticks.
pub fn cpuPct(dticks: u64, elapsed_ms: u64) f64 {
    if (elapsed_ms == 0) return 0;
    return @as(f64, @floatFromInt(dticks)) * 1000.0 / @as(f64, @floatFromInt(elapsed_ms));
}

// ---------------------------------------------------------------- network

pub const NetEntry = struct {
    addr: [16]u8 = [_]u8{0} ** 16,
    v6: bool,
    port: u16,
    state: u8,
    inode: u64,
};

fn wordBytes(hex: []const u8) ?[4]u8 {
    const v = std.fmt.parseInt(u32, hex, 16) catch return null;
    // /proc prints each 32-bit word in host order; little-endian assumed.
    return .{ @truncate(v), @truncate(v >> 8), @truncate(v >> 16), @truncate(v >> 24) };
}

/// One data line of /proc/net/{tcp,tcp6,udp,udp6}; null for header/garbage.
pub fn parseNetLine(line: []const u8, v6: bool) ?NetEntry {
    var it = std.mem.tokenizeAny(u8, line, " \t");
    const sl = it.next() orelse return null;
    if (sl.len == 0 or sl[sl.len - 1] != ':') return null;
    const local = it.next() orelse return null;
    _ = it.next() orelse return null; // remote
    const st = it.next() orelse return null;
    var i: usize = 0;
    while (i < 4) : (i += 1) _ = it.next() orelse return null; // tx:rx tr:when retrnsmt uid
    _ = it.next() orelse return null; // timeout
    const inode_s = it.next() orelse return null;
    const colon = std.mem.lastIndexOfScalar(u8, local, ':') orelse return null;
    var e: NetEntry = .{ .v6 = v6, .port = 0, .state = 0, .inode = 0 };
    e.port = std.fmt.parseInt(u16, local[colon + 1 ..], 16) catch return null;
    e.state = std.fmt.parseInt(u8, st, 16) catch return null;
    e.inode = std.fmt.parseInt(u64, inode_s, 10) catch return null;
    const ah = local[0..colon];
    if (!v6) {
        if (ah.len != 8) return null;
        const b = wordBytes(ah) orelse return null;
        @memcpy(e.addr[0..4], &b);
    } else {
        if (ah.len != 32) return null;
        var w: usize = 0;
        while (w < 4) : (w += 1) {
            const b = wordBytes(ah[w * 8 .. w * 8 + 8]) orelse return null;
            @memcpy(e.addr[w * 4 .. w * 4 + 4], &b);
        }
    }
    return e;
}

pub fn formatAddr(a: std.mem.Allocator, e: NetEntry) ![]u8 {
    if (!e.v6) return std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}:{d}", .{ e.addr[0], e.addr[1], e.addr[2], e.addr[3], e.port });
    const b = e.addr;
    var mapped = true;
    for (b[0..10]) |x| if (x != 0) {
        mapped = false;
    };
    if (mapped and b[10] == 0xff and b[11] == 0xff)
        return std.fmt.allocPrint(a, "[::ffff:{d}.{d}.{d}.{d}]:{d}", .{ b[12], b[13], b[14], b[15], e.port });
    var g: [8]u16 = undefined;
    for (&g, 0..) |*x, i| x.* = (@as(u16, b[i * 2]) << 8) | b[i * 2 + 1];
    // longest zero run (>=2) gets compressed
    var best_s: usize = 0;
    var best_l: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        if (g[i] != 0) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < 8 and g[j] == 0) j += 1;
        if (j - i > best_l) {
            best_s = i;
            best_l = j - i;
        }
        i = j;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    i = 0;
    while (i < 8) {
        if (best_l >= 2 and i == best_s) {
            try out.appendSlice(a, "::");
            i += best_l;
            continue;
        }
        if (i > 0 and !(best_l >= 2 and i == best_s + best_l)) try out.append(a, ':');
        try out.print(a, "{x}", .{g[i]});
        i += 1;
    }
    try out.print(a, "]:{d}", .{e.port});
    return out.toOwnedSlice(a);
}

/// socket inode from a readlink target such as "socket:[12345]".
pub fn parseSocketLink(target: []const u8) ?u64 {
    const pre = "socket:[";
    if (!std.mem.startsWith(u8, target, pre) or target.len < pre.len + 2 or target[target.len - 1] != ']') return null;
    return std.fmt.parseInt(u64, target[pre.len .. target.len - 1], 10) catch null;
}

// ----------------------------------------------------------------- mounts

pub const Mount = struct { dev: []const u8, point: []const u8, fstype: []const u8 };

/// Decode \040-style octal escapes in a /proc/self/mounts field.
pub fn unescapeMount(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 4 <= s.len) {
            const v = std.fmt.parseInt(u8, s[i + 1 .. i + 4], 8) catch {
                try out.append(a, s[i]);
                continue;
            };
            try out.append(a, v);
            i += 3;
        } else try out.append(a, s[i]);
    }
    return out.items;
}

pub fn parseMountLine(a: std.mem.Allocator, line: []const u8) !?Mount {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const dev = it.next() orelse return null;
    const pt = it.next() orelse return null;
    const ft = it.next() orelse return null;
    return .{ .dev = try unescapeMount(a, dev), .point = try unescapeMount(a, pt), .fstype = ft };
}

const pseudo_fs = [_][]const u8{
    "proc",     "sysfs",    "devpts",     "devtmpfs",   "cgroup",   "cgroup2",   "securityfs", "debugfs",
    "tracefs",  "configfs", "fusectl",    "pstore",     "bpf",      "mqueue",    "hugetlbfs",  "autofs",
    "binfmt_misc", "nsfs",  "rpc_pipefs", "efivarfs",   "selinuxfs", "squashfs", "fuse.gvfsd-fuse", "fuse.portal",
};

pub fn isPseudoFs(fstype: []const u8) bool {
    for (pseudo_fs) |p| if (std.mem.eql(u8, p, fstype)) return true;
    return false;
}

/// True when `path` is `root` or lies under it (component-wise).
pub fn isUnder(root: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, root, "/")) return path.len > 0 and path[0] == '/';
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or path[root.len] == '/';
}

pub fn human(buf: []u8, bytes: u64) []const u8 {
    const units = [_][]const u8{ "B", "K", "M", "G", "T", "P" };
    var v: f64 = @floatFromInt(bytes);
    var u: usize = 0;
    while (v >= 1024.0 and u + 1 < units.len) : (u += 1) v /= 1024.0;
    if (u == 0) return std.fmt.bufPrint(buf, "{d}B", .{bytes}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.1}{s}", .{ v, units[u] }) catch "?";
}

// -------------------------------------------------------------- redaction

pub const REDACTED = "<redacted>";

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(hay, needle) != null;
}

const secret_words = [_][]const u8{ "pass", "pwd", "secret", "token", "key", "auth", "cred", "bearer", "cookie", "signature" };

pub fn isSecretName(name: []const u8) bool {
    for (secret_words) |w| if (containsIgnoreCase(name, w)) return true;
    return false;
}

const token_prefixes = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "github_pat_", "sk-", "xoxb-", "xoxp-", "xoxa-", "AKIA", "ASIA", "eyJ", "glpat-", "npm_" };

fn looksLikeToken(s: []const u8) bool {
    if (s.len < 12) return false;
    for (token_prefixes) |p| if (std.mem.startsWith(u8, s, p)) return true;
    return false;
}

/// Replace the password of scheme://user:pass@host with <redacted>.
fn redactUrlPassword(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const sch = std.mem.indexOf(u8, s, "://") orelse return s;
    const auth_start = sch + 3;
    var auth_end = auth_start;
    while (auth_end < s.len and s[auth_end] != '/' and s[auth_end] != '?' and s[auth_end] != '#' and s[auth_end] != ' ') auth_end += 1;
    const at = std.mem.lastIndexOfScalar(u8, s[auth_start..auth_end], '@') orelse return s;
    const userinfo = s[auth_start .. auth_start + at];
    const colon = std.mem.indexOfScalar(u8, userinfo, ':') orelse {
        // user-only userinfo is often itself a token (https://TOKEN@host)
        if (userinfo.len >= 20) return std.fmt.allocPrint(a, "{s}{s}{s}", .{ s[0..auth_start], REDACTED, s[auth_start + at ..] });
        return s;
    };
    return std.fmt.allocPrint(a, "{s}{s}:{s}{s}", .{ s[0..auth_start], userinfo[0..colon], REDACTED, s[auth_start + at ..] });
}

/// Redact one whitespace-free token. `pending` is set when a secret-named
/// flag had no inline value, so the NEXT argv entry is the secret.
fn redactToken(a: std.mem.Allocator, tok_in: []const u8, pending: *bool) ![]const u8 {
    if (pending.*) {
        pending.* = false;
        return REDACTED;
    }
    const tok = try redactUrlPassword(a, tok_in);
    if (looksLikeToken(tok)) return REDACTED;
    if (std.mem.indexOfScalar(u8, tok, '=')) |eq| {
        var name = tok[0..eq];
        name = std.mem.trimStart(u8, name, "-");
        if (name.len > 0 and isSecretName(name) and eq + 1 < tok.len)
            return std.fmt.allocPrint(a, "{s}={s}", .{ tok[0..eq], REDACTED });
        return tok;
    }
    if (tok.len > 1 and tok[0] == '-') {
        const name = std.mem.trimStart(u8, tok, "-");
        if (isSecretName(name)) pending.* = true;
    }
    return tok;
}

/// Redact one argv entry (see `redactToken`); entries holding spaces (e.g.
/// `sh -c "..."` bodies) are processed token by token.
pub fn redactArg(a: std.mem.Allocator, arg: []const u8, pending: *bool) ![]const u8 {
    if (containsIgnoreCase(arg, "authorization:") or containsIgnoreCase(arg, "bearer ") or containsIgnoreCase(arg, "x-api-key"))
        return "<redacted: auth header>";
    if (std.mem.indexOfAny(u8, arg, " \t\n") == null) return redactToken(a, arg, pending);
    var out: std.ArrayList(u8) = .empty;
    var local_pending = false;
    var it = std.mem.splitScalar(u8, arg, ' ');
    var first = true;
    while (it.next()) |t| {
        if (!first) try out.append(a, ' ');
        first = false;
        try out.appendSlice(a, if (t.len == 0) t else try redactToken(a, t, &local_pending));
    }
    return out.items;
}

/// Turn raw /proc/<pid>/cmdline (NUL-separated) into one redacted, capped line.
pub fn redactCmdline(a: std.mem.Allocator, raw: []const u8, cap: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending = false;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\x00"), 0);
    var first = true;
    while (it.next()) |arg| {
        if (!first) try out.append(a, ' ');
        first = false;
        try out.appendSlice(a, try redactArg(a, arg, &pending));
        if (out.items.len > cap) break;
    }
    if (out.items.len > cap) {
        var k = cap;
        while (k > 0 and (out.items[k] & 0xC0) == 0x80) k -= 1;
        out.shrinkRetainingCapacity(k);
        try out.appendSlice(a, "...");
    }
    return out.items;
}

// ------------------------------------------------------------------ tests

const T = std.testing;

test "parseStat handles tricky comm" {
    const s = "42 (my (weird) app) S 7 42 42 0 -1 4194560 100 0 0 0 150 50 0 0 20 0 3 0 1000 1000000 250 18446744073709551615 0 0";
    const p = parseStat(s).?;
    try T.expectEqualStrings("my (weird) app", p.name);
    try T.expectEqual(@as(u32, 7), p.ppid);
    try T.expectEqual(@as(u64, 200), p.ticks);
    try T.expectEqual(@as(u64, 250), p.rss_pages);
    try T.expect(parseStat("garbage") == null);
}

test "meminfo, uptime, load, cpus" {
    const m = parseMeminfo("MemTotal:       8000 kB\nMemFree: 100 kB\nMemAvailable:   4000 kB\nSwapTotal: 2000 kB\nSwapFree: 500 kB\n");
    try T.expectEqual(@as(u64, 8000), m.total_kb);
    try T.expectEqual(@as(u64, 4000), m.avail_kb);
    try T.expectEqual(@as(u64, 1500), m.swap_total_kb - m.swap_free_kb);
    try T.expectEqual(@as(u64, 100), parseMeminfo("MemTotal: 1 kB\nMemFree: 100 kB\n").avail_kb);
    try T.expectApproxEqAbs(@as(f64, 12.5), parseUptime("12.50 99.0\n").?, 0.001);
    try T.expect(parseUptime("x") == null);
    try T.expectEqualStrings("0.1", parseLoad("0.1 0.2 0.3 1/2 3\n").?[0]);
    try T.expectEqual(@as(usize, 2), countCpus("cpu  1 2\ncpu0 1\ncpu1 2\nintr 5\n"));
    try T.expectEqual(@as(u32, 1000), parseUid("Name:\tx\nUid:\t1000\t1000\t1000\t1000\n").?);
    try T.expectApproxEqAbs(@as(f64, 50.0), cpuPct(10, 200), 0.001);
    try T.expectEqual(@as(f64, 0), cpuPct(10, 0));
}

test "net lines v4 and v6" {
    const a = T.allocator;
    const l4 = "   0: 00000000:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 54321 1 0000000000000000 100 0 0 10 0";
    const e = parseNetLine(l4, false).?;
    try T.expectEqual(@as(u16, 3000), e.port);
    try T.expectEqual(@as(u8, 0x0A), e.state);
    try T.expectEqual(@as(u64, 54321), e.inode);
    const s = try formatAddr(a, e);
    defer a.free(s);
    try T.expectEqualStrings("0.0.0.0:3000", s);
    const loop = parseNetLine("   1: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 99 1 0", false).?;
    const s2 = try formatAddr(a, loop);
    defer a.free(s2);
    try T.expectEqualStrings("127.0.0.1:8080", s2);
    const l6 = "   2: 00000000000000000000000001000000:0016 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 77 1 0";
    const e6 = parseNetLine(l6, true).?;
    const s6 = try formatAddr(a, e6);
    defer a.free(s6);
    try T.expectEqualStrings("[::1]:22", s6);
    const l6b = "   3: 00000000000000000000000000000000:0050 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 78 1 0";
    const s7 = try formatAddr(a, parseNetLine(l6b, true).?);
    defer a.free(s7);
    try T.expectEqualStrings("[::]:80", s7);
    try T.expect(parseNetLine("  sl  local_address rem_address   st", false) == null);
    try T.expectEqual(@as(u64, 123), parseSocketLink("socket:[123]").?);
    try T.expect(parseSocketLink("pipe:[123]") == null);
}

test "mounts" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const m = (try parseMountLine(arena.allocator(), "/dev/sda1 /mnt/my\\040disk ext4 rw,relatime 0 0")).?;
    try T.expectEqualStrings("/mnt/my disk", m.point);
    try T.expectEqualStrings("ext4", m.fstype);
    try T.expect(isPseudoFs("proc") and !isPseudoFs("ext4"));
    try T.expect(isUnder("/", "/a") and isUnder("/a", "/a/b") and !isUnder("/a", "/ab") and isUnder("/a", "/a"));
}

test "human sizes" {
    var b: [32]u8 = undefined;
    try T.expectEqualStrings("512B", human(&b, 512));
    try T.expectEqualStrings("1.5K", human(&b, 1536));
    try T.expectEqualStrings("2.0G", human(&b, 2 * 1024 * 1024 * 1024));
}

test "redaction" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try redactCmdline(a, "mysql\x00--password=hunter2\x00-u\x00root\x00--token\x00abc123\x00API_KEY=zzz\x00https://bob:s3cret@host/x\x00ok=1\x00ghp_abcdefghijklmnop", 4096);
    try T.expectEqualStrings("mysql --password=<redacted> -u root --token <redacted> API_KEY=<redacted> https://bob:<redacted>@host/x ok=1 <redacted>", r);
    const r2 = try redactCmdline(a, "sh\x00-c\x00curl -H 'Authorization: Bearer abc' x", 4096);
    try T.expectEqualStrings("sh -c <redacted: auth header>", r2);
    const r3 = try redactCmdline(a, "sh\x00-c\x00run --secret=abc tool password=xyz", 4096);
    try T.expectEqualStrings("sh -c run --secret=<redacted> tool password=<redacted>", r3);
    const r4 = try redactCmdline(a, "node\x00server.js\x00--port=3000", 4096);
    try T.expectEqualStrings("node server.js --port=3000", r4);
    const r5 = try redactCmdline(a, "x" ** 100, 10);
    try T.expectEqualStrings("xxxxxxxxxx...", r5);
}
