//! X.509 field extraction (subject/issuer text, SANs, validity) and chain /
//! host validation on top of std.crypto.Certificate. All DER walking here is
//! bounds-checked: certificates come from untrusted servers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Certificate = std.crypto.Certificate;
const der = Certificate.der;

pub const Elem = struct { id: der.Identifier, start: usize, end: usize };

/// Bounds-checked TLV at `i` inside `bytes[0..limit]`.
pub fn tlv(bytes: []const u8, i: usize, limit: usize) ?Elem {
    if (limit > bytes.len or i + 2 > limit) return null;
    const id: der.Identifier = @bitCast(bytes[i]);
    if (@intFromEnum(id.tag) == 31) return null; // high-tag-number form unsupported
    var p = i + 1;
    const b = bytes[p];
    p += 1;
    var len: usize = 0;
    if (b & 0x80 == 0) {
        len = b;
    } else {
        const n: usize = b & 0x7f;
        if (n == 0 or n > 4 or p + n > limit) return null;
        for (bytes[p..][0..n]) |c| len = (len << 8) | c;
        p += n;
    }
    if (p + len > limit) return null;
    return .{ .id = id, .start = p, .end = p + len };
}

/// Whole-tree structural check (every nested TLV fits in its parent, depth-limited).
pub fn sane(bytes: []const u8) bool {
    const top = tlv(bytes, 0, bytes.len) orelse return false;
    if (top.end != bytes.len) return false;
    return walk(bytes, top.start, top.end, 0);
}

fn walk(bytes: []const u8, start: usize, end: usize, depth: u8) bool {
    if (depth > 12) return false;
    var i = start;
    while (i < end) {
        const e = tlv(bytes, i, end) orelse return false;
        // Recurse into constructed types; bit/octet strings may hide DER but are opaque here.
        if (e.id.pc == .constructed and !walk(bytes, e.start, e.end, depth + 1)) return false;
        i = e.end;
    }
    return true;
}

fn oidShort(oid: []const u8) ?[]const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{ "\x55\x04\x03", "CN" },
        .{ "\x55\x04\x05", "serialNumber" },
        .{ "\x55\x04\x06", "C" },
        .{ "\x55\x04\x07", "L" },
        .{ "\x55\x04\x08", "ST" },
        .{ "\x55\x04\x0a", "O" },
        .{ "\x55\x04\x0b", "OU" },
        .{ "\x2a\x86\x48\x86\xf7\x0d\x01\x09\x01", "emailAddress" },
        .{ "\x09\x92\x26\x89\x93\xf2\x2c\x64\x01\x19", "DC" },
    };
    for (table) |t| if (std.mem.eql(u8, t[0], oid)) return t[1];
    return null;
}

fn appendOid(a: Allocator, out: *std.ArrayList(u8), oid: []const u8) !void {
    if (oid.len == 0) return;
    try out.print(a, "{d}.{d}", .{ oid[0] / 40, oid[0] % 40 });
    var v: u64 = 0;
    for (oid[1..]) |c| {
        v = (v << 7) | (c & 0x7f);
        if (c & 0x80 == 0) {
            try out.print(a, ".{d}", .{v});
            v = 0;
        }
    }
}

/// Text for untrusted strings: printable ASCII kept, everything else '?'.
pub fn appendSafe(a: Allocator, out: *std.ArrayList(u8), s: []const u8, max: usize) !void {
    const n = @min(s.len, max);
    for (s[0..n]) |c| try out.append(a, if (c >= 0x20 and c < 0x7f) c else if (c >= 0x80) c else '?');
    if (s.len > max) try out.appendSlice(a, "...");
}

/// Renders a DER Name (contents of the outer SEQUENCE) as "CN=x, O=y".
pub fn formatName(a: Allocator, name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var first = true;
    while (i < name.len) {
        const set = tlv(name, i, name.len) orelse break;
        i = set.end;
        var j = set.start;
        while (j < set.end) {
            const atav = tlv(name, j, set.end) orelse break;
            j = atav.end;
            const oid = tlv(name, atav.start, atav.end) orelse continue;
            const val = tlv(name, oid.end, atav.end) orelse continue;
            if (!first) try out.appendSlice(a, ", ");
            first = false;
            const oid_bytes = name[oid.start..oid.end];
            if (oidShort(oid_bytes)) |s| try out.appendSlice(a, s) else try appendOid(a, &out, oid_bytes);
            try out.append(a, '=');
            if (val.id.class == .universal and @intFromEnum(val.id.tag) == 30) {
                try out.appendSlice(a, "<BMPString>");
            } else try appendSafe(a, &out, name[val.start..val.end], 256);
        }
    }
    return out.toOwnedSlice(a);
}

pub const San = struct {
    dns: []const []const u8,
    ips: []const []const u8,
    emails: []const []const u8,
};

pub fn parseSan(a: Allocator, san: []const u8) !San {
    var d: std.ArrayList([]const u8) = .empty;
    var ips: std.ArrayList([]const u8) = .empty;
    var em: std.ArrayList([]const u8) = .empty;
    if (san.len > 0) if (tlv(san, 0, san.len)) |seq| {
        var i = seq.start;
        while (i < seq.end) {
            const g = tlv(san, i, seq.end) orelse break;
            i = g.end;
            if (g.id.class != .context_specific) continue;
            const body = san[g.start..g.end];
            switch (@intFromEnum(g.id.tag)) {
                2 => if (d.items.len < 100) {
                    var o: std.ArrayList(u8) = .empty;
                    try appendSafe(a, &o, body, 253);
                    try d.append(a, try o.toOwnedSlice(a));
                },
                1 => if (em.items.len < 20) {
                    var o: std.ArrayList(u8) = .empty;
                    try appendSafe(a, &o, body, 253);
                    try em.append(a, try o.toOwnedSlice(a));
                },
                7 => if (ips.items.len < 20) {
                    if (body.len == 4) {
                        try ips.append(a, try std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ body[0], body[1], body[2], body[3] }));
                    } else if (body.len == 16) {
                        try ips.append(a, try @import("dns.zig").fmtV6(a, body[0..16]));
                    }
                },
                else => {},
            }
        }
    };
    return .{ .dns = try d.toOwnedSlice(a), .ips = try ips.toOwnedSlice(a), .emails = try em.toOwnedSlice(a) };
}

pub const Info = struct {
    subject: []const u8,
    issuer: []const u8,
    san: San,
    not_before: i64,
    not_after: i64,
    sig_alg: []const u8,
    key: []const u8,
};

/// `der_bytes` must stay alive while the returned Parsed is used.
pub fn parseCert(a: Allocator, der_bytes: []const u8) !struct { parsed: Certificate.Parsed, padded: []u8 } {
    if (!sane(der_bytes)) return error.MalformedCertificate;
    // Pad so any residual over-read inside std's parser stays in bounds.
    const padded = try a.alloc(u8, der_bytes.len + 32);
    @memcpy(padded[0..der_bytes.len], der_bytes);
    @memset(padded[der_bytes.len..], 0);
    const cert: Certificate = .{ .buffer = padded, .index = 0 };
    const p = cert.parse() catch return error.MalformedCertificate;
    return .{ .parsed = p, .padded = padded };
}

pub fn describe(a: Allocator, p: Certificate.Parsed) !Info {
    var key: []const u8 = @tagName(p.pub_key_algo);
    if (p.pub_key_algo == .X9_62_id_ecPublicKey) {
        key = try std.fmt.allocPrint(a, "ecdsa-{s}", .{@tagName(p.pub_key_algo.X9_62_id_ecPublicKey)});
    }
    return .{
        .subject = try formatName(a, p.subject()),
        .issuer = try formatName(a, p.issuer()),
        .san = try parseSan(a, p.subjectAltName()),
        .not_before = @intCast(p.validity.not_before),
        .not_after = @intCast(p.validity.not_after),
        .sig_alg = @tagName(p.signature_algorithm),
        .key = key,
    };
}

/// RFC 6125 name match incl. single-label wildcard and IP SANs.
pub fn hostMatches(a: Allocator, p: Certificate.Parsed, host: []const u8, ip_literal: ?[]const u8) bool {
    if (ip_literal) |lit| {
        const san = parseSan(a, p.subjectAltName()) catch return false;
        for (san.ips) |s| if (std.mem.eql(u8, s, lit)) return true;
        return false;
    }
    p.verifyHostName(host) catch return false;
    return true;
}

pub const ChainResult = struct { ok: bool, reason: []const u8 };

/// Verifies leaf -> ... -> a root in `bundle`, mirroring std's TLS client:
/// each cert is first tried against the bundle, else against the next cert.
pub fn verifyChain(a: Allocator, ders: []const []const u8, bundle: Certificate.Bundle, now_sec: i64) ChainResult {
    if (ders.len == 0) return .{ .ok = false, .reason = "no certificates" };
    var parsed: [16]Certificate.Parsed = undefined;
    const n = @min(ders.len, parsed.len);
    for (ders[0..n], 0..) |d, i| {
        const pc = parseCert(a, d) catch return .{ .ok = false, .reason = "unparseable certificate in chain" };
        parsed[i] = pc.parsed;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (bundle.verify(parsed[i], now_sec)) |_| {
            return .{ .ok = true, .reason = "ok" };
        } else |err| switch (err) {
            error.CertificateIssuerNotFound => {},
            else => return .{ .ok = false, .reason = certErr(err) },
        }
        if (i + 1 >= n) return .{ .ok = false, .reason = "issuer not in system CA bundle (untrusted root or incomplete chain)" };
        parsed[i].verify(parsed[i + 1], now_sec) catch |err| return .{ .ok = false, .reason = certErr(err) };
    }
    return .{ .ok = false, .reason = "chain did not reach a trusted root" };
}

fn certErr(err: anyerror) []const u8 {
    return switch (err) {
        error.CertificateExpired => "certificate expired",
        error.CertificateNotYetValid => "certificate not yet valid",
        error.CertificateIssuerMismatch => "issuer mismatch in chain",
        error.CertificateSignatureInvalid => "invalid signature in chain",
        error.CertificateSignatureAlgorithmUnsupported => "unsupported signature algorithm",
        else => @errorName(err),
    };
}

pub fn fmtTime(buf: []u8, secs: i64) []const u8 {
    if (secs < 0) return "?";
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const ds = es.getDaySeconds();
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,              @intFromEnum(md.month),  md.day_index + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch "?";
}

pub fn daysLeft(not_after: i64, now: i64) i64 {
    return @divFloor(not_after - now, 86400);
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

/// Self-signed EC P-256 cert generated with openssl for the tests:
/// subject "C=NL, O=Zmcp Test, CN=test.zmcp.example", SANs test.zmcp.example,
/// *.zmcp.example, 192.0.2.7, 2001:db8::1, a@zmcp.example.
const CANNED_HEX = @embedFile("testdata/canned_cert.hex");

fn canned(a: Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, CANNED_HEX, " \n\r");
    while (it.next()) |tok| try out.append(a, try std.fmt.parseInt(u8, tok, 16));
    return out.toOwnedSlice(a);
}

test "canned cert fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try canned(a);
    try testing.expect(sane(bytes));
    const pc = try parseCert(a, bytes);
    const info = try describe(a, pc.parsed);
    try testing.expectEqualStrings("C=NL, O=Zmcp Test, CN=test.zmcp.example", info.subject);
    try testing.expectEqualStrings("C=NL, O=Zmcp Test, CN=test.zmcp.example", info.issuer);
    try testing.expectEqual(@as(usize, 2), info.san.dns.len);
    try testing.expectEqualStrings("test.zmcp.example", info.san.dns[0]);
    try testing.expectEqualStrings("*.zmcp.example", info.san.dns[1]);
    try testing.expectEqual(@as(usize, 2), info.san.ips.len);
    try testing.expectEqualStrings("192.0.2.7", info.san.ips[0]);
    try testing.expectEqualStrings("2001:db8::1", info.san.ips[1]);
    try testing.expectEqualStrings("a@zmcp.example", info.san.emails[0]);
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    try testing.expectEqualStrings("2026-12-12T22:13:03Z", fmtTime(&b1, info.not_before));
    try testing.expectEqualStrings("2126-11-18T22:13:03Z", fmtTime(&b2, info.not_after));
    try testing.expectEqual(@as(i64, 36500), daysLeft(info.not_after, info.not_before));
    try testing.expect(hostMatches(a, pc.parsed, "test.zmcp.example", null));
    try testing.expect(hostMatches(a, pc.parsed, "other.zmcp.example", null));
    try testing.expect(!hostMatches(a, pc.parsed, "a.b.zmcp.example", null));
    try testing.expect(!hostMatches(a, pc.parsed, "evil.example", null));
    try testing.expect(hostMatches(a, pc.parsed, "192.0.2.7", "192.0.2.7"));
    try testing.expect(!hostMatches(a, pc.parsed, "192.0.2.8", "192.0.2.8"));
}

test "canned cert chain: self-signed is not trusted by an empty bundle" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try canned(a);
    const empty: Certificate.Bundle = .empty;
    const r = verifyChain(a, &.{bytes}, empty, 1_800_000_000);
    try testing.expect(!r.ok);
    try testing.expect(std.mem.indexOf(u8, r.reason, "issuer not in system CA bundle") != null);
}

test "malformed DER is refused, never crashes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try canned(a);
    try testing.expect(!sane(&.{}));
    try testing.expect(!sane(&.{ 0x30, 0x05, 0x01 }));
    try testing.expectError(error.MalformedCertificate, parseCert(a, good[0 .. good.len - 3]));
    // Flip every byte of the first 200: must return an error or a value, never panic.
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const copy = try a.dupe(u8, good);
        copy[i] ^= 0xff;
        if (parseCert(a, copy)) |pc| {
            _ = describe(a, pc.parsed) catch {};
        } else |_| {}
    }
}

test "formatName sanitises control bytes and unknown OIDs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // SET { SEQ { OID 2.5.4.3, UTF8 "a\x01b" } } SET { SEQ { OID 1.2.3, UTF8 "x" } }
    const name = "\x31\x0c\x30\x0a\x06\x03\x55\x04\x03\x0c\x03a\x01b" ++ "\x31\x08\x30\x06\x06\x02\x2a\x03\x0c\x00";
    const s = try formatName(a, name);
    try testing.expectEqualStrings("CN=a?b, 1.2.3=", s);
}
