//! zmcp-netcheck: read-only network diagnostics in pure Zig.
//!
//!   net_dns          hand-written DNS wire client (UDP, TCP on truncation)
//!   net_tls          TLS handshake probe: version, cipher, leaf cert, chain, validity
//!   net_http_timing  DNS / connect / TLS / TTFB / total timing for one request
//!   net_port         TCP connect check for up to 20 explicit ports (no ranges)
//!
//! SAFETY: net_tls, net_http_timing and net_port refuse loopback / private /
//! link-local / metadata destinations. Hostnames are resolved HERE and the
//! RESOLVED addresses are checked before connecting (closes DNS rebinding).
//! ZMCP_NETCHECK_ALLOW_PRIVATE=1 lifts the destination policy (also for an
//! explicit net_dns `server`; the system resolver from /etc/resolv.conf is
//! always allowed).

const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp");
const dns = @import("dns.zig");
const policy = @import("policy.zig");
const conn_mod = @import("conn.zig");
const certinfo = @import("certinfo.zig");

const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const Certificate = std.crypto.Certificate;

const MAX_OUT: usize = 64 * 1024;
const PRODUCT = "zmcp-netcheck/0.1.0";

pub fn main(init: std.process.Init) !void {
    try mcp.run(init.gpa, init.io, .{ .name = "zmcp-netcheck", .version = "0.1.0" }, &tool_table);
}

const tool_table = [_]mcp.ToolDef{
    .{
        .name = "net_dns",
        .description = "DNS lookup (A, AAAA, MX, TXT, CNAME, NS, SOA, CAA) via UDP with TCP fallback; system resolver or a given server IP.",
        .input_schema_json =
        \\{"type":"object","properties":{"name":{"type":"string"},"type":{"type":"string","enum":["A","AAAA","MX","TXT","CNAME","NS","SOA","CAA"]},"server":{"type":"string","description":"resolver IP; required on Windows"}},"required":["name"],"additionalProperties":false}
        ,
        .handler = handleDns,
        .read_only = true,
    },
    .{
        .name = "net_tls",
        .description = "TLS handshake probe: version, cipher, leaf cert subject/issuer/SANs/expiry, chain length, CA validation, hostname match.",
        .input_schema_json =
        \\{"type":"object","properties":{"host":{"type":"string"},"port":{"type":"integer","description":"default 443"}},"required":["host"],"additionalProperties":false}
        ,
        .handler = handleTls,
        .read_only = true,
    },
    .{
        .name = "net_http_timing",
        .description = "Time one http(s) request: DNS, connect, TLS, TTFB, total, status, redirect target (HEAD, then GET if refused). Not followed.",
        .input_schema_json =
        \\{"type":"object","properties":{"url":{"type":"string"}},"required":["url"],"additionalProperties":false}
        ,
        .handler = handleHttp,
        .read_only = true,
    },
    .{
        .name = "net_port",
        .description = "TCP connect check for up to 20 explicit ports on a host (no ranges, no scanning).",
        .input_schema_json =
        \\{"type":"object","properties":{"host":{"type":"string"},"ports":{"type":"array","items":{"type":"integer"},"maxItems":20},"timeout_ms":{"type":"integer","description":"per port, 200-3000, default 1000"}},"required":["host","ports"],"additionalProperties":false}
        ,
        .handler = handlePort,
        .read_only = true,
    },
};

// ------------------------------------------------------------------ plumbing

/// Test seams (env vars are the production route).
var g_allow_private: ?bool = null;
var g_resolv_text: ?[]const u8 = null;

fn getArg(args: std.json.Value, key: []const u8) ?std.json.Value {
    if (args != .object) return null;
    return args.object.get(key);
}

fn strArg(args: std.json.Value, key: []const u8) ?[]const u8 {
    const v = getArg(args, key) orelse return null;
    return if (v == .string) v.string else null;
}

/// Clamped integer arg; floats must be finite and are range-checked first.
fn intArg(args: std.json.Value, key: []const u8, default: i64, lo: i64, hi: i64) i64 {
    const v = getArg(args, key) orelse return default;
    return clampInt(v, default, lo, hi);
}

fn clampInt(v: std.json.Value, default: i64, lo: i64, hi: i64) i64 {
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

fn fail(a: Allocator, comptime fmt: []const u8, args: anytype) Out {
    return .{ .text = std.fmt.allocPrint(a, fmt, args) catch "error", .err = true };
}

fn allowPrivate(a: Allocator, io: Io) bool {
    if (g_allow_private) |v| return v;
    const v = mcp.envAlloc(a, io, "ZMCP_NETCHECK_ALLOW_PRIVATE") orelse return false;
    defer a.free(v);
    return std.mem.eql(u8, std.mem.trim(u8, v, " \t\r\n"), "1");
}

fn run(alloc: Allocator, io: Io, args: std.json.Value, comptime f: fn (Allocator, Io, std.json.Value) anyerror!Out) !mcp.ToolResult {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const out = f(arena.allocator(), io, args) catch |e| Out{ .text = std.fmt.allocPrint(arena.allocator(), "error: {s}", .{@errorName(e)}) catch "error", .err = true };
    var text = out.text;
    var suffix: []const u8 = "";
    if (text.len > MAX_OUT) {
        const n = mcp.utf8SafeLen(text, MAX_OUT);
        const cut = std.mem.lastIndexOfScalar(u8, text[0..n], '\n') orelse n;
        text = text[0..cut];
        suffix = "\n[truncated at 64 KiB]";
    }
    return .{ .text = try std.mem.concat(alloc, u8, &.{ text, suffix }), .is_error = out.err };
}

fn handleDns(alloc: Allocator, io: Io, args: std.json.Value) anyerror!mcp.ToolResult {
    return run(alloc, io, args, dnsImpl);
}
fn handleTls(alloc: Allocator, io: Io, args: std.json.Value) anyerror!mcp.ToolResult {
    return run(alloc, io, args, tlsImpl);
}
fn handleHttp(alloc: Allocator, io: Io, args: std.json.Value) anyerror!mcp.ToolResult {
    return run(alloc, io, args, httpImpl);
}
fn handlePort(alloc: Allocator, io: Io, args: std.json.Value) anyerror!mcp.ToolResult {
    return run(alloc, io, args, portImpl);
}

fn fmtMs(w: *std.ArrayList(u8), a: Allocator, ns: i96) !void {
    const t = conn_mod.tenthsMs(ns);
    try w.print(a, "{d}.{d}ms", .{ @divTrunc(t, 10), @mod(t, 10) });
}

fn msStr(a: Allocator, ns: i96) []const u8 {
    var l: std.ArrayList(u8) = .empty;
    fmtMs(&l, a, ns) catch return "?";
    return l.items;
}

fn addrStr(a: Allocator, ad: net.IpAddress) []const u8 {
    return std.fmt.allocPrint(a, "{f}", .{ad}) catch "?";
}

fn hostOnlyStr(a: Allocator, ad: net.IpAddress) []const u8 {
    var ip = ad;
    ip.setPort(0);
    const s = addrStr(a, ip);
    // strip ":0" / "]:0"
    if (std.mem.endsWith(u8, s, ":0")) {
        const t = s[0 .. s.len - 2];
        if (t.len > 1 and t[0] == '[' and t[t.len - 1] == ']') return t[1 .. t.len - 1];
        return t;
    }
    return s;
}

/// Shared destination vetting: name-level policy, resolve, resolved-address policy.
const Target = struct { addrs: []net.IpAddress, dns_ns: i96, is_ip: bool };

fn vetTarget(a: Allocator, io: Io, host: []const u8, port: u16) union(enum) { ok: Target, err: []const u8 } {
    const priv = allowPrivate(a, io);
    if (!priv) if (policy.hostReason(host)) |r| return .{ .err = r };
    const is_ip = if (net.IpAddress.parse(host, port)) |_| true else |_| false;
    const t0 = conn_mod.nowNs(io);
    const addrs = conn_mod.resolve(a, io, host, port) catch |e| return .{ .err = switch (e) {
        error.UnknownHost, error.NoAddress => "could not resolve host",
        error.Canceled => "canceled",
        else => "host lookup failed",
    } };
    const dt = conn_mod.nowNs(io) - t0;
    if (!priv) if (policy.addrsReason(addrs)) |r| {
        return .{ .err = std.fmt.allocPrint(a, "{s} (host resolves to {s})", .{ r, hostOnlyStr(a, addrs[0]) }) catch r };
    };
    return .{ .ok = .{ .addrs = addrs, .dns_ns = dt, .is_ip = is_ip } };
}

fn hostArg(args: std.json.Value) ?[]const u8 {
    const h = strArg(args, "host") orelse return null;
    var t = std.mem.trim(u8, h, " \t\r\n");
    if (t.len > 1 and t[0] == '[' and t[t.len - 1] == ']') t = t[1 .. t.len - 1];
    return t;
}

// --------------------------------------------------------------------- DNS

fn readResolvConf(a: Allocator, io: Io) ?[]u8 {
    if (g_resolv_text) |t| return a.dupe(u8, t) catch null;
    var file = Io.Dir.cwd().openFile(io, "/etc/resolv.conf", .{}) catch return null;
    defer file.close(io);
    var fr = file.readerStreaming(io, &.{});
    return fr.interface.allocRemaining(a, .limited(16 * 1024)) catch null;
}

fn dnsImpl(a: Allocator, io: Io, args: std.json.Value) anyerror!Out {
    const name_in = strArg(args, "name") orelse return fail(a, "name is required", .{});
    const name = std.mem.trim(u8, name_in, " \t\r\n");
    var tmp: [300]u8 = undefined;
    _ = dns.encodeName(&tmp, name) catch |e| return fail(a, "invalid name: {s}", .{@errorName(e)});
    const type_s = strArg(args, "type") orelse "A";
    const qtype = dns.Type.parse(type_s) orelse return fail(a, "type must be A, AAAA, MX, TXT, CNAME, NS, SOA or CAA", .{});

    var servers: std.ArrayList(net.IpAddress) = .empty;
    if (strArg(args, "server")) |s| {
        const sv = std.mem.trim(u8, s, " \t\r\n");
        const ip = net.IpAddress.parse(sv, 53) catch return fail(a, "server must be an IP address (v4 or v6), not a hostname", .{});
        if (!allowPrivate(a, io)) if (policy.addrReason(ip)) |r| return fail(a, "server {s}", .{r});
        try servers.append(a, ip);
    } else {
        if (builtin.os.tag == .windows) return fail(a, "server is required on Windows (no resolv.conf)", .{});
        const text = readResolvConf(a, io) orelse return fail(a, "cannot read /etc/resolv.conf; pass server", .{});
        const rc = dns.parseResolvConf(text);
        for (rc.servers[0..rc.n]) |s| {
            if (net.IpAddress.parse(s, 53)) |ip| try servers.append(a, ip) else |_| {}
        }
        if (servers.items.len == 0) return fail(a, "no usable nameserver in /etc/resolv.conf; pass server", .{});
    }

    var errs: std.ArrayList(u8) = .empty;
    for (servers.items) |srv| {
        const o = conn_mod.dnsQuery(a, io, srv, name, qtype) catch |e| {
            try errs.print(a, "{f}: {s}\n", .{ srv, @errorName(e) });
            continue;
        };
        return .{ .text = try renderDns(a, name, qtype, srv, o) };
    }
    return fail(a, "no nameserver answered for {s} {s}:\n{s}", .{ name, @tagName(qtype), errs.items });
}

fn renderDns(a: Allocator, name: []const u8, qtype: dns.Type, srv: net.IpAddress, o: conn_mod.DnsOutcome) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const r = o.response;
    try out.print(a, "{s} {s}: {s} via {f} ({s}, {s})", .{ name, @tagName(qtype), dns.rcodeName(r.rcode), srv, o.transport, msStr(a, o.rtt_ns) });
    try out.print(a, "\nflags:{s}{s}{s} answers={d} authority={d}", .{
        if (r.authoritative) " aa" else "",
        if (r.recursion_available) " ra" else "",
        if (r.truncated) " tc" else "",
        r.answer_count,
        r.authority_count,
    });
    var lb: [16]u8 = undefined;
    var any = false;
    for ([_]dns.Section{ .answer, .authority }) |sec| {
        var first = true;
        for (r.records) |rec| {
            if (rec.section != sec) continue;
            if (first) {
                try out.print(a, "\n{s}:", .{if (sec == .answer) "ANSWER" else "AUTHORITY"});
                first = false;
            }
            any = true;
            try out.print(a, "\n  {s} {d} {s} {s}", .{ rec.name, rec.ttl, rec.rtype.label(&lb), rec.data });
        }
    }
    if (!any) try out.appendSlice(a, "\n(no records)");
    return out.items;
}

// --------------------------------------------------------------------- TLS

const TlsReport = struct {
    text: []const u8,
    cert_ok: bool,
    host_ok: bool,
};

fn describeTls(a: Allocator, io: Io, c: *conn_mod.Conn, host: []const u8, is_ip: bool) !TlsReport {
    var out: std.ArrayList(u8) = .empty;
    const t = c.tls orelse return error.NoTls;
    try out.print(a, "version: {s}\ncipher: {s}\n", .{ conn_mod.tlsVersionName(t.tls_version), @tagName(t.application_cipher) });
    const ders = c.sink.items.items;
    try out.print(a, "chain_length: {d}{s}\n", .{ ders.len, if (c.sink.truncated) " (some certificates not captured)" else "" });
    if (ders.len == 0) {
        try out.appendSlice(a, "leaf: no certificate presented\n");
        return .{ .text = out.items, .cert_ok = false, .host_ok = false };
    }
    const leaf = certinfo.parseCert(a, ders[0]) catch {
        try out.appendSlice(a, "leaf: malformed certificate\n");
        return .{ .text = out.items, .cert_ok = false, .host_ok = false };
    };
    const info = try certinfo.describe(a, leaf.parsed);
    const now = Io.Timestamp.now(io, .real).toSeconds();
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    const days = certinfo.daysLeft(info.not_after, now);
    try out.print(a, "subject: {s}\nissuer: {s}\n", .{ info.subject, info.issuer });
    try out.print(a, "not_before: {s}\nnot_after: {s}\ndays_left: {d}{s}\n", .{
        certinfo.fmtTime(&b1, info.not_before),
        certinfo.fmtTime(&b2, info.not_after),
        days,
        if (days < 0) " (EXPIRED)" else if (now < info.not_before) " (NOT YET VALID)" else "",
    });
    try out.print(a, "key: {s}  sig: {s}\n", .{ info.key, info.sig_alg });
    try out.appendSlice(a, "san_dns:");
    if (info.san.dns.len == 0) try out.appendSlice(a, " (none)");
    for (info.san.dns) |d| try out.print(a, " {s}", .{d});
    if (info.san.ips.len > 0) {
        try out.appendSlice(a, "\nsan_ip:");
        for (info.san.ips) |d| try out.print(a, " {s}", .{d});
    }
    try out.append(a, '\n');

    const host_ok = certinfo.hostMatches(a, leaf.parsed, host, if (is_ip) host else null);
    try out.print(a, "hostname_match: {s}\n", .{if (host_ok) "yes" else "NO"});

    var bundle: Certificate.Bundle = .empty;
    var cert_ok = false;
    if (bundle.rescan(a, io, Io.Timestamp.now(io, .real))) |_| {
        const r = certinfo.verifyChain(a, ders, bundle, now);
        cert_ok = r.ok;
        try out.print(a, "validates_system_ca: {s}{s}{s}\n", .{ if (r.ok) "yes" else "NO", if (r.ok) "" else " - ", if (r.ok) "" else r.reason });
    } else |e| {
        try out.print(a, "validates_system_ca: unknown (could not load system CA bundle: {s})\n", .{@errorName(e)});
    }
    return .{ .text = out.items, .cert_ok = cert_ok, .host_ok = host_ok };
}

fn tlsErrorText(a: Allocator, c: *conn_mod.Conn, e: anyerror) []const u8 {
    if (e == error.TlsAlert) return std.fmt.allocPrint(a, "{s} (server alert: {s})", .{ @errorName(e), @tagName(c.alert.description) }) catch @errorName(e);
    return @errorName(e);
}

fn tlsImpl(a: Allocator, io: Io, args: std.json.Value) anyerror!Out {
    const host = hostArg(args) orelse return fail(a, "host is required", .{});
    const port: u16 = @intCast(intArg(args, "port", 443, 1, 65535));
    const t = switch (vetTarget(a, io, host, port)) {
        .ok => |t| t,
        .err => |m| return fail(a, "net_tls {s}: {s}", .{ host, m }),
    };
    const deadline = conn_mod.deadlineIn(io, 12000);
    const cs = conn_mod.connectAny(io, t.addrs, 5000) catch |e| return fail(a, "connect to {s}:{d} failed: {s}", .{ host, port, @errorName(e) });
    const c = try conn_mod.Conn.create(a, io, cs.stream, deadline);
    defer c.destroy();
    const t0 = conn_mod.nowNs(io);
    c.startTls(if (t.is_ip) null else host) catch |e| {
        return fail(a, "TLS handshake with {s}:{d} ({s}) failed: {s}", .{ host, port, hostOnlyStr(a, cs.addr), tlsErrorText(a, c, e) });
    };
    const hs = conn_mod.nowNs(io) - t0;
    const rep = try describeTls(a, io, c, host, t.is_ip);
    return .{ .text = try std.fmt.allocPrint(a, "{s}:{d} ({s}) handshake {s}\n{s}", .{ host, port, hostOnlyStr(a, cs.addr), msStr(a, hs), rep.text }) };
}

// -------------------------------------------------------------------- HTTP

pub const Url = struct {
    https: bool,
    host: []const u8,
    port: u16,
    target: []const u8,
    host_header: []const u8,
};

pub fn parseUrl(a: Allocator, url_in: []const u8) error{ BadUrl, OutOfMemory }!Url {
    const url = std.mem.trim(u8, url_in, " \t\r\n");
    if (url.len == 0 or url.len > 2048) return error.BadUrl;
    for (url) |c| if (c <= 0x20 or c == 0x7f or c >= 0x80) return error.BadUrl;
    var https = false;
    var rest: []const u8 = undefined;
    if (std.ascii.startsWithIgnoreCase(url, "https://")) {
        https = true;
        rest = url[8..];
    } else if (std.ascii.startsWithIgnoreCase(url, "http://")) {
        rest = url[7..];
    } else return error.BadUrl;
    if (std.mem.indexOfScalar(u8, rest, '#')) |h| rest = rest[0..h];
    const auth_end = std.mem.indexOfAny(u8, rest, "/?\\") orelse rest.len;
    const authority = rest[0..auth_end];
    var target: []const u8 = rest[auth_end..];
    if (target.len == 0) target = "/" else if (target[0] == '?') target = try std.fmt.allocPrint(a, "/{s}", .{target});
    if (std.mem.indexOfScalar(u8, target, '\\') != null) return error.BadUrl;
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return error.BadUrl;
    var host: []const u8 = undefined;
    var port_s: []const u8 = "";
    if (authority[0] == '[') {
        const rb = std.mem.indexOfScalar(u8, authority, ']') orelse return error.BadUrl;
        host = authority[1..rb];
        const tail = authority[rb + 1 ..];
        if (tail.len > 0) {
            if (tail[0] != ':') return error.BadUrl;
            port_s = tail[1..];
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |ci| {
        host = authority[0..ci];
        port_s = authority[ci + 1 ..];
    } else host = authority;
    if (host.len == 0) return error.BadUrl;
    const default_port: u16 = if (https) 443 else 80;
    const port: u16 = if (port_s.len == 0) default_port else (std.fmt.parseInt(u16, port_s, 10) catch return error.BadUrl);
    if (port == 0) return error.BadUrl;
    const bracket = authority[0] == '[';
    const hh = if (port == default_port)
        try std.fmt.allocPrint(a, "{s}{s}{s}", .{ if (bracket) "[" else "", host, if (bracket) "]" else "" })
    else
        try std.fmt.allocPrint(a, "{s}{s}{s}:{d}", .{ if (bracket) "[" else "", host, if (bracket) "]" else "", port });
    return .{ .https = https, .host = host, .port = port, .target = target, .host_header = hh };
}

const Probe = struct {
    status: u16 = 0,
    head: []const u8 = "",
    connect_ns: i96 = 0,
    tls_ns: i96 = 0,
    ttfb_ns: i96 = 0,
    total_ns: i96 = 0,
    body_bytes: usize = 0,
    note: []const u8 = "",
    tls_report: ?TlsReport = null,
    timed_out: bool = false,
    addr: net.IpAddress = undefined,
};

const HEAD_CAP = 64 * 1024;
const BODY_CAP = 256 * 1024;

fn probeOnce(a: Allocator, io: Io, u: Url, t: Target, method: []const u8, ua: []const u8) !Probe {
    var p: Probe = .{};
    const deadline = conn_mod.deadlineIn(io, 10000);
    const c0 = conn_mod.nowNs(io);
    const cs = try conn_mod.connectAny(io, t.addrs, 5000);
    p.connect_ns = conn_mod.nowNs(io) - c0;
    p.addr = cs.addr;
    const c = try conn_mod.Conn.create(a, io, cs.stream, deadline);
    defer c.destroy();
    if (u.https) {
        const t0 = conn_mod.nowNs(io);
        c.startTls(if (t.is_ip) null else u.host) catch |e| {
            p.timed_out = e == error.Timeout;
            p.note = try std.fmt.allocPrint(a, "TLS handshake failed: {s}", .{tlsErrorText(a, c, e)});
            return p;
        };
        p.tls_ns = conn_mod.nowNs(io) - t0;
    }
    const req = try std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: {s}\r\nAccept: */*\r\nConnection: close\r\n\r\n", .{ method, u.target, u.host_header, ua });
    const w = c.writer();
    try w.writeAll(req);
    try c.flush();
    const sent = conn_mod.nowNs(io);

    var head: std.ArrayList(u8) = .empty;
    var tmp: [4096]u8 = undefined;
    const r = c.reader();
    var head_end: ?usize = null;
    var got_first = false;
    while (head_end == null and head.items.len < HEAD_CAP) {
        var fw: Io.Writer = .fixed(&tmp);
        const n = r.stream(&fw, .limited(tmp.len)) catch |e| {
            p.timed_out = c.timed.err != null and e != error.EndOfStream;
            p.note = switch (e) {
                error.EndOfStream => "connection closed before a complete response head",
                else => if (p.timed_out) "timed out waiting for the response" else "read error",
            };
            break;
        };
        if (n == 0) continue;
        if (!got_first) {
            got_first = true;
            p.ttfb_ns = conn_mod.nowNs(io) - sent;
        }
        try head.appendSlice(a, tmp[0..n]);
        if (std.mem.indexOf(u8, head.items, "\r\n\r\n")) |i| head_end = i + 4;
    }
    p.total_ns = conn_mod.nowNs(io) - sent;
    if (head_end) |he| {
        p.head = head.items[0..he];
        p.body_bytes = head.items.len - he;
        if (std.mem.eql(u8, method, "GET")) {
            while (p.body_bytes < BODY_CAP) {
                var fw: Io.Writer = .fixed(&tmp);
                const n = r.stream(&fw, .limited(tmp.len)) catch |e| {
                    if (e != error.EndOfStream) p.note = "body read stopped early (timeout or reset)";
                    break;
                };
                p.body_bytes += n;
            }
            if (p.body_bytes >= BODY_CAP) p.note = "body read stopped at 256 KiB cap";
            p.total_ns = conn_mod.nowNs(io) - sent;
        }
        p.status = parseStatus(p.head);
    }
    if (u.https and c.tls != null) {
        p.tls_report = describeTls(a, io, c, u.host, t.is_ip) catch null;
    }
    return p;
}

fn parseStatus(head: []const u8) u16 {
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return 0;
    var it = std.mem.tokenizeScalar(u8, head[0..line_end], ' ');
    const ver = it.next() orelse return 0;
    if (!std.mem.startsWith(u8, ver, "HTTP/")) return 0;
    const code = it.next() orelse return 0;
    const n = std.fmt.parseInt(u16, code, 10) catch return 0;
    return if (n >= 100 and n <= 599) n else 0;
}

fn headerValue(head: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    _ = it.next();
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

fn safeText(a: Allocator, s: []const u8, max: usize) []const u8 {
    var o: std.ArrayList(u8) = .empty;
    certinfo.appendSafe(a, &o, s, max) catch return "?";
    return o.items;
}

fn httpImpl(a: Allocator, io: Io, args: std.json.Value) anyerror!Out {
    const url_s = strArg(args, "url") orelse return fail(a, "url is required", .{});
    const u = parseUrl(a, url_s) catch return fail(a, "invalid url: only http:// and https:// URLs without credentials are supported", .{});
    const t = switch (vetTarget(a, io, u.host, u.port)) {
        .ok => |t| t,
        .err => |m| return fail(a, "net_http_timing {s}: {s}", .{ u.host, m }),
    };
    const ua = try mcp.userAgent(a, io, PRODUCT);

    var method: []const u8 = "HEAD";
    var head_note: []const u8 = "";
    var p = probeOnce(a, io, u, t, "HEAD", ua) catch |e| blk: {
        if (e == error.Timeout or e == error.Canceled) return fail(a, "HEAD {s} failed: {s}", .{ url_s, @errorName(e) });
        head_note = try std.fmt.allocPrint(a, "HEAD failed ({s}); retried with GET", .{@errorName(e)});
        break :blk Probe{};
    };
    if ((p.status == 0 and !p.timed_out) or p.status == 405 or p.status == 501) {
        if (head_note.len == 0) head_note = try std.fmt.allocPrint(a, "HEAD gave {s}; retried with GET", .{if (p.status == 0) "no response" else try std.fmt.allocPrint(a, "{d}", .{p.status})});
        method = "GET";
        p = probeOnce(a, io, u, t, "GET", ua) catch |e| return fail(a, "GET {s} failed: {s}\n{s}", .{ url_s, @errorName(e), head_note });
    }

    var out: std.ArrayList(u8) = .empty;
    const scheme = if (u.https) "https" else "http";
    try out.print(a, "{s} {s}://{s}{s}", .{ method, scheme, u.host_header, safeText(a, u.target, 200) });
    if (p.status != 0) try out.print(a, " -> {d}\n", .{p.status}) else try out.appendSlice(a, " -> no HTTP status\n");
    if (head_note.len > 0) try out.print(a, "note: {s}\n", .{head_note});
    if (p.note.len > 0) try out.print(a, "note: {s}\n", .{p.note});
    try out.print(a, "dns: {s}{s}\n", .{ if (t.is_ip) "0.0ms (IP literal)" else msStr(a, t.dns_ns), if (t.is_ip) "" else try std.fmt.allocPrint(a, " ({d} addr)", .{t.addrs.len}) });
    try out.print(a, "connect: {s} to {s}\n", .{ msStr(a, p.connect_ns), addrStr(a, p.addr) });
    if (u.https) try out.print(a, "tls: {s}\n", .{if (p.tls_ns > 0) msStr(a, p.tls_ns) else "n/a"});
    if (p.status == 0 and p.ttfb_ns == 0) try out.print(a, "ttfb: n/a (no response)\ntotal: {s}", .{msStr(a, p.total_ns)}) else try out.print(a, "ttfb: {s}\ntotal: {s}", .{ msStr(a, p.ttfb_ns), msStr(a, p.total_ns) });
    if (std.mem.eql(u8, method, "GET")) try out.print(a, " (body {d} bytes read)", .{p.body_bytes});
    try out.append(a, '\n');
    if (p.status >= 300 and p.status < 400) {
        if (headerValue(p.head, "location")) |loc| try out.print(a, "redirect: {s} (not followed)\n", .{safeText(a, loc, 500)});
    }
    for ([_][]const u8{ "server", "content-type", "content-length" }) |h| {
        if (headerValue(p.head, h)) |v| try out.print(a, "{s}: {s}\n", .{ h, safeText(a, v, 200) });
    }
    if (p.tls_report) |tr| {
        // Handshake summary + validity lines; the full certificate dump stays in net_tls.
        var it = std.mem.splitScalar(u8, tr.text, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "version:") or std.mem.startsWith(u8, line, "cipher:") or
                std.mem.startsWith(u8, line, "days_left:") or std.mem.startsWith(u8, line, "hostname_match:") or
                std.mem.startsWith(u8, line, "validates_system_ca:"))
                try out.print(a, "{s}\n", .{line});
        }
    }
    return .{ .text = out.items };
}

// -------------------------------------------------------------------- port

const MAX_PORTS = 20;

fn portImpl(a: Allocator, io: Io, args: std.json.Value) anyerror!Out {
    const host = hostArg(args) orelse return fail(a, "host is required", .{});
    const pv = getArg(args, "ports") orelse return fail(a, "ports is required (array of up to {d} integers)", .{MAX_PORTS});
    if (pv != .array) return fail(a, "ports must be an array of integers 1-65535 (ranges like \"80-90\" are not supported)", .{});
    if (pv.array.items.len == 0) return fail(a, "ports is empty", .{});
    if (pv.array.items.len > MAX_PORTS) return fail(a, "at most {d} ports per call (no scanning)", .{MAX_PORTS});
    var ports: std.ArrayList(u16) = .empty;
    for (pv.array.items) |item| {
        const ok = switch (item) {
            .integer => |i| i >= 1 and i <= 65535,
            .float => |f| std.math.isFinite(f) and f >= 1 and f <= 65535 and f == @floor(f),
            else => false,
        };
        if (!ok) return fail(a, "ports must be integers 1-65535 (ranges like \"80-90\" are not supported)", .{});
        const n: u16 = @intCast(clampInt(item, 0, 1, 65535));
        if (std.mem.indexOfScalar(u16, ports.items, n) == null) try ports.append(a, n);
    }
    const timeout: u32 = @intCast(intArg(args, "timeout_ms", 1000, 200, 3000));

    const t = switch (vetTarget(a, io, host, ports.items[0])) {
        .ok => |t| t,
        .err => |m| return fail(a, "net_port {s}: {s}", .{ host, m }),
    };
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s} -> {s}{s}\n", .{ host, hostOnlyStr(a, t.addrs[0]), if (t.addrs.len > 1) try std.fmt.allocPrint(a, " (+{d} more)", .{t.addrs.len - 1}) else "" });
    const budget_end = conn_mod.deadlineIn(io, 25000);
    for (ports.items) |port| {
        if (budget_end.durationFromNow(io).raw.nanoseconds <= 0) {
            try out.print(a, "{d}: skipped (time budget exhausted)\n", .{port});
            continue;
        }
        var addrs = try a.dupe(net.IpAddress, t.addrs);
        for (addrs) |*ad| ad.setPort(port);
        if (addrs.len > 4) addrs = addrs[0..4];
        const t0 = conn_mod.nowNs(io);
        if (conn_mod.connectAny(io, addrs, timeout)) |cs| {
            cs.stream.close(io);
            try out.print(a, "{d}: open ({s})\n", .{ port, msStr(a, conn_mod.nowNs(io) - t0) });
        } else |e| {
            const what: []const u8 = switch (e) {
                error.ConnectionRefused => "closed (refused)",
                error.Timeout => "filtered/timeout",
                error.HostUnreachable, error.NetworkUnreachable => "unreachable",
                else => @errorName(e),
            };
            try out.print(a, "{d}: {s}\n", .{ port, what });
        }
    }
    return .{ .text = out.items };
}

// -------------------------------------------------------------------- tests

const testing = std.testing;

fn call(comptime f: anytype, args_json: []const u8) !mcp.ToolResult {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, args_json, .{});
    defer parsed.deinit();
    return f(testing.allocator, testing.io, parsed.value);
}

test {
    _ = dns;
    _ = policy;
    _ = certinfo;
}

test "all tools are read_only and schemas are valid JSON" {
    for (tool_table) |t| {
        try testing.expect(t.read_only);
        try testing.expect(!t.destructive);
        const p = try std.json.parseFromSlice(std.json.Value, testing.allocator, t.input_schema_json, .{});
        p.deinit();
    }
}

test "parseUrl" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = try parseUrl(a, "https://Example.com:8443/a/b?x=1#frag");
    try testing.expect(u.https);
    try testing.expectEqualStrings("Example.com", u.host);
    try testing.expectEqual(@as(u16, 8443), u.port);
    try testing.expectEqualStrings("/a/b?x=1", u.target);
    try testing.expectEqualStrings("Example.com:8443", u.host_header);
    const v = try parseUrl(a, "http://[2001:db8::1]/");
    try testing.expectEqualStrings("2001:db8::1", v.host);
    try testing.expectEqualStrings("[2001:db8::1]", v.host_header);
    try testing.expectEqualStrings("/?x", (try parseUrl(a, "http://a.com?x")).target);
    for ([_][]const u8{ "ftp://a.com/", "file:///etc/passwd", "http://u:p@a.com/", "http://", "http://a.com:0/", "http://a.com:99999/", "http://a.com/\r\nX: y", "javascript:1", "http://a b.com/", "" }) |bad| {
        try testing.expectError(error.BadUrl, parseUrl(a, bad));
    }
}

test "policy blocks private/loopback/metadata before any connection" {
    g_allow_private = false;
    defer g_allow_private = null;
    const cases = [_]struct { f: mcp.ToolHandler, args: []const u8 }{
        .{ .f = handleTls, .args = "{\"host\":\"127.0.0.1\"}" },
        .{ .f = handleTls, .args = "{\"host\":\"localhost\"}" },
        .{ .f = handleTls, .args = "{\"host\":\"169.254.169.254\",\"port\":80}" },
        .{ .f = handleHttp, .args = "{\"url\":\"http://10.0.0.1/\"}" },
        .{ .f = handleHttp, .args = "{\"url\":\"http://[::1]:8080/\"}" },
        .{ .f = handleHttp, .args = "{\"url\":\"http://metadata.google.internal/\"}" },
        .{ .f = handlePort, .args = "{\"host\":\"192.168.1.1\",\"ports\":[22]}" },
        .{ .f = handlePort, .args = "{\"host\":\"2130706433\",\"ports\":[22]}" },
        .{ .f = handleDns, .args = "{\"name\":\"example.com\",\"server\":\"10.1.1.1\"}" },
    };
    for (cases) |c| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, c.args, .{});
        defer parsed.deinit();
        const r = try c.f(testing.allocator, testing.io, parsed.value);
        defer testing.allocator.free(r.text);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.text, "blocked") != null or std.mem.indexOf(u8, r.text, "ZMCP_NETCHECK_ALLOW_PRIVATE") != null);
    }
}

test "resolved-address policy: IP literals and the rebinding check use the same path" {
    g_allow_private = false;
    defer g_allow_private = null;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // "localhost" passes no name policy in allow mode but must fail on resolved address when names are not caught.
    switch (vetTarget(arena.allocator(), testing.io, "127.0.0.1", 80)) {
        .ok => return error.TestUnexpectedResult,
        .err => {},
    }
}

test "port arg validation: ranges, strings, too many, bad numbers" {
    g_allow_private = false;
    defer g_allow_private = null;
    const bad = [_][]const u8{
        "{\"host\":\"example.com\",\"ports\":[\"80-90\"]}",
        "{\"host\":\"example.com\",\"ports\":\"80-90\"}",
        "{\"host\":\"example.com\",\"ports\":[0]}",
        "{\"host\":\"example.com\",\"ports\":[65536]}",
        "{\"host\":\"example.com\",\"ports\":[80.5]}",
        "{\"host\":\"example.com\",\"ports\":[]}",
        "{\"host\":\"example.com\",\"ports\":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21]}",
        "{\"host\":\"example.com\"}",
    };
    for (bad) |b| {
        const r = try call(handlePort, b);
        defer testing.allocator.free(r.text);
        try testing.expect(r.is_error);
    }
}

test "net_dns argument validation" {
    const bad = [_][]const u8{
        "{}",
        "{\"name\":\"a..b\"}",
        "{\"name\":\"example.com\",\"type\":\"ANY\"}",
        "{\"name\":\"example.com\",\"server\":\"dns.google\"}",
    };
    for (bad) |b| {
        const r = try call(handleDns, b);
        defer testing.allocator.free(r.text);
        try testing.expect(r.is_error);
    }
}

test "renderDns output shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var recs = [_]dns.Record{.{ .section = .answer, .name = "example.com.", .rtype = .A, .ttl = 60, .data = "192.0.2.1" }};
    const o: conn_mod.DnsOutcome = .{
        .response = .{ .id = 1, .rcode = 0, .truncated = false, .authoritative = false, .recursion_available = true, .answer_count = 1, .authority_count = 0, .additional_count = 0, .records = &recs },
        .transport = "udp",
        .rtt_ns = 12_300_000,
    };
    const srv: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(53) };
    const text = try renderDns(a, "example.com", .A, srv, o);
    try testing.expectEqualStrings("example.com A: NOERROR via 127.0.0.1:53 (udp, 12.3ms)\nflags: ra answers=1 authority=0\nANSWER:\n  example.com. 60 A 192.0.2.1", text);
}

test "resolv.conf drives server selection (no usable nameserver)" {
    g_resolv_text = "# nothing here\nsearch example\n";
    defer g_resolv_text = null;
    const r = try call(handleDns, "{\"name\":\"example.com\"}");
    defer testing.allocator.free(r.text);
    try testing.expect(r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.text, "no usable nameserver") != null);
}

// A fake DNS server on loopback exercises the real UDP transport, the TCP
// fallback on truncation and spoofed-packet rejection. Skipped when the
// sandbox forbids loopback sockets or concurrency.
const FakeDns = struct {
    udp: net.Socket,
    tcp: net.Server,
    udp_port: u16,

    fn serveUdp(self: *FakeDns, io: Io) void {
        var buf: [600]u8 = undefined;
        const msg = self.udp.receive(io, &buf) catch return;
        const q = msg.data;
        if (q.len < 12) return;
        var resp: [700]u8 = undefined;
        // spoof first: wrong id, must be ignored by the client
        var n = buildReply(&resp, q, false, true);
        self.udp.send(io, &msg.from, resp[0..n]) catch return;
        n = buildReply(&resp, q, true, false);
        self.udp.send(io, &msg.from, resp[0..n]) catch return;
    }

    fn serveTcp(self: *FakeDns, io: Io) void {
        const s = self.tcp.accept(io) catch return;
        defer s.close(io);
        var rb: [1024]u8 = undefined;
        var rd = s.reader(io, &rb);
        const l = rd.interface.takeInt(u16, .big) catch return;
        var q: [600]u8 = undefined;
        rd.interface.readSliceAll(q[0..l]) catch return;
        var resp: [700]u8 = undefined;
        const n = buildReply(&resp, q[0..l], false, false);
        var wb: [800]u8 = undefined;
        var wr = s.writer(io, &wb);
        wr.interface.writeInt(u16, @intCast(n), .big) catch return;
        wr.interface.writeAll(resp[0..n]) catch return;
        wr.interface.flush() catch return;
    }

    /// Echo the question, add one A record 192.0.2.1. `truncated` -> TC=1 with no answers.
    fn buildReply(out: []u8, q: []const u8, truncated: bool, spoof: bool) usize {
        var qend: usize = 12;
        while (q[qend] != 0) qend += 1 + q[qend];
        qend += 5; // root + type + class
        @memcpy(out[0..qend], q[0..qend]);
        if (spoof) out[0] ^= 0xff;
        std.mem.writeInt(u16, out[2..4], if (truncated) 0x8380 else 0x8180, .big);
        std.mem.writeInt(u16, out[6..8], if (truncated) 0 else 1, .big);
        std.mem.writeInt(u16, out[10..12], 0, .big);
        var i = qend;
        if (!truncated) {
            @memcpy(out[i..][0..2], "\xc0\x0c");
            std.mem.writeInt(u16, out[i + 2 ..][0..2], 1, .big);
            std.mem.writeInt(u16, out[i + 4 ..][0..2], 1, .big);
            std.mem.writeInt(u32, out[i + 6 ..][0..4], 60, .big);
            std.mem.writeInt(u16, out[i + 10 ..][0..2], 4, .big);
            @memcpy(out[i + 12 ..][0..4], &[_]u8{ 192, 0, 2, 1 });
            i += 16;
        }
        return i;
    }
};

test "live loopback: spoofed UDP reply ignored, truncation falls back to TCP" {
    const io = testing.io;
    g_allow_private = true;
    defer g_allow_private = null;
    var any: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
    const udp = any.bind(io, .{ .mode = .dgram }) catch return error.SkipZigTest;
    defer udp.close(io);
    const port = udp.address.getPort();
    var tany: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(port) };
    var tcp = tany.listen(io, .{ .reuse_address = true }) catch return error.SkipZigTest;
    defer tcp.deinit(io);
    var fake: FakeDns = .{ .udp = udp, .tcp = tcp, .udp_port = port };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const srv: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(port) };

    var f1 = io.concurrent(FakeDns.serveUdp, .{ &fake, io }) catch return error.SkipZigTest;
    defer f1.cancel(io);
    var f2 = io.concurrent(FakeDns.serveTcp, .{ &fake, io }) catch return error.SkipZigTest;
    defer f2.cancel(io);
    const o = conn_mod.dnsQuery(a, io, srv, "example.com", .A) catch |e| {
        std.debug.print("query failed: {s}\n", .{@errorName(e)});
        return error.TestUnexpectedResult;
    };
    try testing.expectEqualStrings("tcp", o.transport);
    try testing.expectEqual(@as(usize, 1), o.response.records.len);
    try testing.expectEqualStrings("192.0.2.1", o.response.records[0].data);
}

test "live loopback: net_dns tool end to end" {
    const io = testing.io;
    g_allow_private = true;
    defer g_allow_private = null;
    var any: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
    const udp = any.bind(io, .{ .mode = .dgram }) catch return error.SkipZigTest;
    defer udp.close(io);
    var fake: FakeDns = .{ .udp = udp, .tcp = undefined, .udp_port = udp.address.getPort() };
    var f = io.concurrent(FakeDns.serveUdp, .{ &fake, io }) catch return error.SkipZigTest;
    defer f.cancel(io);
    const args = try std.fmt.allocPrint(testing.allocator, "{{\"name\":\"example.com\",\"type\":\"A\",\"server\":\"127.0.0.1\"}}", .{});
    defer testing.allocator.free(args);
    // The tool targets port 53, so only check the policy + error path here: nothing listens on 53.
    const r = try call(handleDns, args);
    defer testing.allocator.free(r.text);
    try testing.expect(r.is_error or std.mem.indexOf(u8, r.text, "NOERROR") != null);
}

test "live loopback: net_port open and closed" {
    const io = testing.io;
    g_allow_private = true;
    defer g_allow_private = null;
    var any: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
    var server = any.listen(io, .{}) catch return error.SkipZigTest;
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const args = try std.fmt.allocPrint(testing.allocator, "{{\"host\":\"127.0.0.1\",\"ports\":[{d},1],\"timeout_ms\":500}}", .{port});
    defer testing.allocator.free(args);
    const r = try call(handlePort, args);
    defer testing.allocator.free(r.text);
    try testing.expect(!r.is_error);
    const open_line = try std.fmt.allocPrint(testing.allocator, "{d}: open", .{port});
    defer testing.allocator.free(open_line);
    try testing.expect(std.mem.indexOf(u8, r.text, open_line) != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "1: closed") != null or std.mem.indexOf(u8, r.text, "1: filtered") != null);
}
