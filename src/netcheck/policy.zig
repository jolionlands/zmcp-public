//! Destination policy for zmcp-netcheck. Adapted from src/browser/policy.zig
//! (same loopback / private / link-local / metadata ranges and WHATWG IPv4
//! parsing), but applied to hostnames AND to the addresses they RESOLVE to,
//! so a public name pointing at a private address (DNS rebinding) is refused
//! before any connection is made. ZMCP_NETCHECK_ALLOW_PRIVATE=1 lifts it.

const std = @import("std");
const Io = std.Io;

pub const BLOCKED = "blocked: loopback/private/link-local/metadata destination (set ZMCP_NETCHECK_ALLOW_PRIVATE=1 to allow)";

/// Name-level check for a host that is not an IP literal. Null = ok.
pub fn hostReason(host_in: []const u8) ?[]const u8 {
    var h = host_in;
    if (h.len == 0) return "empty host";
    if (h.len > 253) return "host too long";
    for (h) |c| {
        if (c <= 0x20 or c >= 0x7f) return "host must be plain ASCII without spaces (use the punycode form)";
        if (c == '%' or c == '/' or c == '@' or c == '\\' or c == '?' or c == '#') return "invalid character in host";
    }
    if (h[h.len - 1] == '.') h = h[0 .. h.len - 1];
    if (h.len == 0) return "empty host";
    if (h[0] == '-') return "host must not start with '-'";
    if (std.mem.indexOfScalar(u8, h, ':') != null) {
        const a = Io.net.Ip6Address.parse(h, 0) catch return "invalid IPv6 host";
        return if (isLocalV6(a.bytes)) BLOCKED else null;
    }
    const dot = std.mem.lastIndexOfScalar(u8, h, '.');
    const last = if (dot) |d| h[d + 1 ..] else h;
    if (endsInNumber(last)) {
        const v4 = parseIpv4(h) orelse return "invalid IPv4 host";
        return if (isLocalV4(v4)) BLOCKED else null;
    }
    if (dot == null) return BLOCKED; // single-label: intranet name
    var buf: [256]u8 = undefined;
    const lower = std.ascii.lowerString(&buf, h);
    const suffixes = [_][]const u8{ ".localhost", ".local", ".internal", ".localdomain", ".lan", ".home.arpa", ".intranet", ".corp", ".private" };
    for (suffixes) |s| if (std.mem.endsWith(u8, lower, s)) return BLOCKED;
    return null;
}

/// Address-level check for a RESOLVED address. Null = ok.
pub fn addrReason(a: Io.net.IpAddress) ?[]const u8 {
    return switch (a) {
        .ip4 => |x| if (isLocalV4(std.mem.readInt(u32, &x.bytes, .big))) BLOCKED else null,
        .ip6 => |x| if (isLocalV6(x.bytes)) BLOCKED else null,
    };
}

/// Checks every address; the first blocked one refuses the whole set.
pub fn addrsReason(addrs: []const Io.net.IpAddress) ?[]const u8 {
    for (addrs) |a| if (addrReason(a)) |r| return r;
    return null;
}

fn endsInNumber(label: []const u8) bool {
    if (label.len == 0) return false;
    if (label.len >= 2 and label[0] == '0' and (label[1] == 'x' or label[1] == 'X')) {
        for (label[2..]) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
    for (label) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn parsePart(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    var base: u8 = 10;
    var t = s;
    if (t.len >= 2 and t[0] == '0' and (t[1] == 'x' or t[1] == 'X')) {
        base = 16;
        t = t[2..];
    } else if (t.len >= 2 and t[0] == '0') {
        base = 8;
        t = t[1..];
    }
    if (t.len == 0) return 0;
    return std.fmt.parseInt(u64, t, base) catch null;
}

/// WHATWG IPv4 parser (1-4 parts, each decimal / 0x hex / 0 octal).
pub fn parseIpv4(h: []const u8) ?u32 {
    var parts: [4][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, h, '.');
    while (it.next()) |p| {
        if (n == 4) return null;
        parts[n] = p;
        n += 1;
    }
    if (n == 0) return null;
    var nums: [4]u64 = undefined;
    for (parts[0..n], 0..) |p, i| nums[i] = parsePart(p) orelse return null;
    for (nums[0 .. n - 1]) |v| if (v > 255) return null;
    const last = nums[n - 1];
    const limit = std.math.pow(u64, 256, 5 - n);
    if (last >= limit) return null;
    var ip: u64 = last;
    for (nums[0 .. n - 1], 0..) |v, i| ip += v * std.math.pow(u64, 256, 3 - i);
    return @intCast(ip);
}

pub fn isLocalV4(ip: u32) bool {
    const a: u8 = @intCast(ip >> 24);
    const b: u8 = @intCast((ip >> 16) & 0xff);
    const c: u8 = @intCast((ip >> 8) & 0xff);
    if (a == 0 or a == 10 or a == 127) return true;
    if (a == 100 and b >= 64 and b <= 127) return true; // CGNAT
    if (a == 169 and b == 254) return true; // link-local + cloud metadata
    if (a == 172 and b >= 16 and b <= 31) return true;
    if (a == 192 and b == 0 and c == 0) return true;
    if (a == 192 and b == 168) return true;
    if (a == 198 and (b == 18 or b == 19)) return true;
    if (a >= 224) return true; // multicast, reserved, broadcast
    return false;
}

pub fn isLocalV6(b: [16]u8) bool {
    var all_zero_prefix: bool = true;
    for (b[0..10]) |x| {
        if (x != 0) all_zero_prefix = false;
    }
    if (all_zero_prefix and ((b[10] == 0 and b[11] == 0) or (b[10] == 0xff and b[11] == 0xff))) {
        if (b[10] == 0xff) return isLocalV4(std.mem.readInt(u32, b[12..16], .big));
        return true;
    }
    if (b[0] == 0x00 and b[1] == 0x64 and b[2] == 0xff and b[3] == 0x9b) {
        var z: bool = true;
        for (b[4..12]) |x| {
            if (x != 0) z = false;
        }
        if (z) return isLocalV4(std.mem.readInt(u32, b[12..16], .big));
    }
    if (b[0] & 0xfe == 0xfc) return true; // fc00::/7 unique local (incl. fd00:ec2::254 metadata)
    if (b[0] == 0xfe and b[1] & 0xc0 == 0x80) return true; // fe80::/10
    if (b[0] == 0xff) return true; // multicast
    if (b[0] == 0x20 and b[1] == 0x02) return true; // 6to4 can embed anything
    return false;
}

const testing = std.testing;

test "hostReason blocks local names and literals" {
    for ([_][]const u8{ "localhost", "foo.localhost", "127.0.0.1", "127.1", "2130706433", "0x7f.0.0.1", "10.1.2.3", "169.254.169.254", "metadata.google.internal", "router", "printer.local", "::1", "fd00::1", "::ffff:10.0.0.1", "0", "-evil.example.com", "a b.com", "1.2.3.4.5" }) |h| {
        try testing.expect(hostReason(h) != null);
    }
}

test "hostReason allows public names and literals" {
    for ([_][]const u8{ "example.com", "a.b.example.org.", "93.184.216.34", "8.8.8.8", "2606:4700:4700::1111", "172.32.0.1" }) |h| {
        if (hostReason(h)) |r| {
            std.debug.print("unexpected block {s}: {s}\n", .{ h, r });
            return error.TestUnexpectedResult;
        }
    }
}

test "resolved-address policy refuses a rebinding mix" {
    const pub1 = try Io.net.IpAddress.parse("93.184.216.34", 443);
    const priv = try Io.net.IpAddress.parse("10.0.0.5", 443);
    const meta = try Io.net.IpAddress.parse("169.254.169.254", 80);
    const lo6 = try Io.net.IpAddress.parse("::1", 80);
    const mapped = try Io.net.IpAddress.parse("::ffff:127.0.0.1", 80);
    try testing.expect(addrReason(pub1) == null);
    try testing.expect(addrReason(priv) != null);
    try testing.expect(addrReason(meta) != null);
    try testing.expect(addrReason(lo6) != null);
    try testing.expect(addrReason(mapped) != null);
    try testing.expect(addrsReason(&.{ pub1, pub1 }) == null);
    try testing.expect(addrsReason(&.{ pub1, priv }) != null);
}
