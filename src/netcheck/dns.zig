//! Hand-written DNS wire codec (RFC 1035 + EDNS0 OPT, RFC 6891) and
//! resolv.conf parsing. Pure functions: no I/O, fully unit-testable.
//!
//! Hardening: every offset is bounds-checked; name compression pointers must
//! point strictly backwards and are hop-limited (no loops); responses are only
//! accepted when id, QR bit, question name/type/class all match the query.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Type = enum(u16) {
    A = 1,
    NS = 2,
    CNAME = 5,
    SOA = 6,
    MX = 15,
    TXT = 16,
    AAAA = 28,
    CAA = 257,
    OPT = 41,
    _,

    pub fn parse(s: []const u8) ?Type {
        const names = [_]struct { []const u8, Type }{
            .{ "A", .A },         .{ "AAAA", .AAAA }, .{ "MX", .MX },   .{ "TXT", .TXT },
            .{ "CNAME", .CNAME }, .{ "NS", .NS },     .{ "SOA", .SOA }, .{ "CAA", .CAA },
        };
        for (names) |n| if (std.ascii.eqlIgnoreCase(n[0], s)) return n[1];
        return null;
    }

    pub fn label(t: Type, buf: *[16]u8) []const u8 {
        return switch (t) {
            .A, .NS, .CNAME, .SOA, .MX, .TXT, .AAAA, .CAA, .OPT => @tagName(t),
            _ => std.fmt.bufPrint(buf, "TYPE{d}", .{@intFromEnum(t)}) catch "TYPE?",
        };
    }
};

pub const MAX_NAME = 255;
pub const EDNS_UDP_SIZE: u16 = 1232;
pub const MAX_RECORDS = 128;

pub const EncodeError = error{ NameTooLong, LabelTooLong, EmptyLabel, BadNameChar, BufferTooSmall };

/// Encodes `name` (dotted, optional trailing dot) as wire labels. Returns bytes written.
pub fn encodeName(out: []u8, name_in: []const u8) EncodeError!usize {
    var name = name_in;
    if (name.len > 1 and name[name.len - 1] == '.') name = name[0 .. name.len - 1];
    if (std.mem.eql(u8, name, ".")) name = "";
    if (name.len > 253) return error.NameTooLong;
    var i: usize = 0;
    if (name.len > 0) {
        var it = std.mem.splitScalar(u8, name, '.');
        while (it.next()) |label| {
            if (label.len == 0) return error.EmptyLabel;
            if (label.len > 63) return error.LabelTooLong;
            for (label) |c| if (c <= 0x20 or c >= 0x7f) return error.BadNameChar;
            if (i + 1 + label.len > out.len) return error.BufferTooSmall;
            out[i] = @intCast(label.len);
            @memcpy(out[i + 1 ..][0..label.len], label);
            i += 1 + label.len;
        }
    }
    if (i + 1 > out.len) return error.BufferTooSmall;
    out[i] = 0;
    return i + 1;
}

/// Builds a recursive query with an EDNS0 OPT record. Returns the packet slice of `buf`.
pub fn encodeQuery(buf: []u8, id: u16, name: []const u8, qtype: Type) EncodeError![]u8 {
    if (buf.len < 12) return error.BufferTooSmall;
    std.mem.writeInt(u16, buf[0..2], id, .big);
    std.mem.writeInt(u16, buf[2..4], 0x0100, .big); // RD
    std.mem.writeInt(u16, buf[4..6], 1, .big); // QDCOUNT
    std.mem.writeInt(u16, buf[6..8], 0, .big);
    std.mem.writeInt(u16, buf[8..10], 0, .big);
    std.mem.writeInt(u16, buf[10..12], 1, .big); // ARCOUNT (OPT)
    var i: usize = 12;
    i += try encodeName(buf[i..], name);
    if (i + 4 + 11 > buf.len) return error.BufferTooSmall;
    std.mem.writeInt(u16, buf[i..][0..2], @intFromEnum(qtype), .big);
    std.mem.writeInt(u16, buf[i + 2 ..][0..2], 1, .big); // IN
    i += 4;
    buf[i] = 0; // root name
    std.mem.writeInt(u16, buf[i + 1 ..][0..2], @intFromEnum(Type.OPT), .big);
    std.mem.writeInt(u16, buf[i + 3 ..][0..2], EDNS_UDP_SIZE, .big);
    std.mem.writeInt(u32, buf[i + 5 ..][0..4], 0, .big); // ext rcode/version/flags
    std.mem.writeInt(u16, buf[i + 9 ..][0..2], 0, .big); // RDLEN
    return buf[0 .. i + 11];
}

pub const ParseError = error{
    Truncated,
    BadPointer,
    PointerLoop,
    NameTooLong,
    BadLabel,
    NotAResponse,
    IdMismatch,
    QuestionMismatch,
    Malformed,
    OutOfMemory,
};

/// Reads a possibly-compressed name at `start`; writes the dotted text into
/// `out` ("." for root) and returns how many bytes the name occupies at
/// `start` (i.e. up to and including the first pointer or terminating 0).
pub fn readName(packet: []const u8, start: usize, out: *[MAX_NAME]u8) ParseError!struct { consumed: usize, len: usize } {
    var pos = start;
    var consumed: ?usize = null;
    var out_len: usize = 0;
    var hops: usize = 0;
    var wire_len: usize = 0;
    while (true) {
        if (pos >= packet.len) return error.Truncated;
        const c = packet[pos];
        switch (c & 0xc0) {
            0x00 => {
                if (c == 0) {
                    if (consumed == null) consumed = pos + 1 - start;
                    if (out_len == 0) {
                        out[0] = '.';
                        out_len = 1;
                    }
                    return .{ .consumed = consumed.?, .len = out_len };
                }
                const l: usize = c;
                if (pos + 1 + l > packet.len) return error.Truncated;
                wire_len += 1 + l;
                if (wire_len > 254) return error.NameTooLong;
                if (out_len + l + 1 > out.len) return error.NameTooLong;
                for (packet[pos + 1 ..][0..l]) |ch| if (ch == 0) return error.BadLabel;
                @memcpy(out[out_len..][0..l], packet[pos + 1 ..][0..l]);
                out_len += l;
                out[out_len] = '.';
                out_len += 1;
                pos += 1 + l;
            },
            0xc0 => {
                if (pos + 1 >= packet.len) return error.Truncated;
                const target: usize = (@as(usize, c & 0x3f) << 8) | packet[pos + 1];
                // Strictly backwards: a pointer to itself or forward can loop.
                if (target >= pos) return error.BadPointer;
                if (consumed == null) consumed = pos + 2 - start;
                hops += 1;
                if (hops > 64) return error.PointerLoop;
                pos = target;
            },
            else => return error.BadLabel, // 0x40 / 0x80 label types are unsupported
        }
    }
}

pub const Section = enum { answer, authority };

pub const Record = struct {
    section: Section,
    name: []const u8,
    rtype: Type,
    ttl: u32,
    /// Human-readable rdata.
    data: []const u8,
};

pub const Response = struct {
    id: u16,
    rcode: u4,
    truncated: bool,
    authoritative: bool,
    recursion_available: bool,
    answer_count: u16,
    authority_count: u16,
    additional_count: u16,
    records: []Record,
};

pub fn rcodeName(rc: u4) []const u8 {
    return switch (rc) {
        0 => "NOERROR",
        1 => "FORMERR",
        2 => "SERVFAIL",
        3 => "NXDOMAIN",
        4 => "NOTIMP",
        5 => "REFUSED",
        else => "OTHER",
    };
}

fn rd16(p: []const u8, i: usize) ParseError!u16 {
    if (i + 2 > p.len) return error.Truncated;
    return std.mem.readInt(u16, p[i..][0..2], .big);
}
fn rd32(p: []const u8, i: usize) ParseError!u32 {
    if (i + 4 > p.len) return error.Truncated;
    return std.mem.readInt(u32, p[i..][0..4], .big);
}

fn dupName(a: Allocator, packet: []const u8, pos: usize) ParseError!struct { []u8, usize } {
    var nb: [MAX_NAME]u8 = undefined;
    const r = try readName(packet, pos, &nb);
    return .{ try a.dupe(u8, nb[0..r.len]), r.consumed };
}

/// Parses and validates a response to the query (`id`, `qname`, `qtype`). All
/// returned memory is allocated from `a` (use an arena).
pub fn parseResponse(a: Allocator, packet: []const u8, id: u16, qname: []const u8, qtype: Type) ParseError!Response {
    if (packet.len < 12) return error.Truncated;
    const rid = std.mem.readInt(u16, packet[0..2], .big);
    if (rid != id) return error.IdMismatch;
    const flags = std.mem.readInt(u16, packet[2..4], .big);
    if (flags & 0x8000 == 0) return error.NotAResponse;
    if ((flags >> 11) & 0xf != 0) return error.NotAResponse; // opcode must be QUERY
    const qd = std.mem.readInt(u16, packet[4..6], .big);
    const an = std.mem.readInt(u16, packet[6..8], .big);
    const ns = std.mem.readInt(u16, packet[8..10], .big);
    const ar = std.mem.readInt(u16, packet[10..12], .big);
    if (qd != 1) return error.QuestionMismatch;

    var pos: usize = 12;
    var nb: [MAX_NAME]u8 = undefined;
    const qn = try readName(packet, pos, &nb);
    pos += qn.consumed;
    const rq_type = try rd16(packet, pos);
    const rq_class = try rd16(packet, pos + 2);
    pos += 4;
    var want: [MAX_NAME]u8 = undefined;
    const want_len = canonName(&want, qname) orelse return error.QuestionMismatch;
    if (!std.ascii.eqlIgnoreCase(nb[0..qn.len], want[0..want_len]) or rq_type != @intFromEnum(qtype) or rq_class != 1)
        return error.QuestionMismatch;

    var recs: std.ArrayList(Record) = .empty;
    const total: usize = @as(usize, an) + ns + ar;
    var idx: usize = 0;
    while (idx < total) : (idx += 1) {
        const owner = try dupName(a, packet, pos);
        pos += owner.@"1";
        const rtype: Type = @enumFromInt(try rd16(packet, pos));
        const rclass = try rd16(packet, pos + 2);
        const ttl = try rd32(packet, pos + 4);
        const rdlen: usize = try rd16(packet, pos + 8);
        pos += 10;
        if (pos + rdlen > packet.len) return error.Truncated;
        const section_additional = idx >= @as(usize, an) + ns;
        if (section_additional) {
            pos += rdlen; // additional records are skipped (OPT included)
            continue;
        }
        if (recs.items.len >= MAX_RECORDS) {
            pos += rdlen;
            continue;
        }
        const data = if (rclass != 1)
            try std.fmt.allocPrint(a, "<class {d}, {d} bytes>", .{ rclass, rdlen })
        else
            try formatRdata(a, packet, pos, rdlen, rtype);
        try recs.append(a, .{
            .section = if (idx < an) .answer else .authority,
            .name = owner.@"0",
            .rtype = rtype,
            .ttl = ttl,
            .data = data,
        });
        pos += rdlen;
    }
    return .{
        .id = rid,
        .rcode = @truncate(flags & 0xf),
        .truncated = flags & 0x0200 != 0,
        .authoritative = flags & 0x0400 != 0,
        .recursion_available = flags & 0x0080 != 0,
        .answer_count = an,
        .authority_count = ns,
        .additional_count = ar,
        .records = try recs.toOwnedSlice(a),
    };
}

/// Lower-case dotted form with exactly one trailing dot, as readName yields.
fn canonName(out: *[MAX_NAME]u8, name: []const u8) ?usize {
    var n = name;
    if (n.len > 0 and n[n.len - 1] == '.') n = n[0 .. n.len - 1];
    if (n.len == 0) {
        out[0] = '.';
        return 1;
    }
    if (n.len + 1 > MAX_NAME) return null;
    @memcpy(out[0..n.len], n);
    out[n.len] = '.';
    return n.len + 1;
}

fn formatRdata(a: Allocator, p: []const u8, pos: usize, len: usize, t: Type) ParseError![]const u8 {
    const end = pos + len;
    switch (t) {
        .A => {
            if (len != 4) return error.Malformed;
            return std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ p[pos], p[pos + 1], p[pos + 2], p[pos + 3] });
        },
        .AAAA => {
            if (len != 16) return error.Malformed;
            return fmtV6(a, p[pos..][0..16]);
        },
        .NS, .CNAME => {
            const n = try dupName(a, p, pos);
            if (pos + n.@"1" > end) return error.Malformed;
            return n.@"0";
        },
        .MX => {
            if (len < 3) return error.Malformed;
            const pref = try rd16(p, pos);
            const n = try dupName(a, p, pos + 2);
            if (pos + 2 + n.@"1" > end) return error.Malformed;
            return std.fmt.allocPrint(a, "{d} {s}", .{ pref, n.@"0" });
        },
        .SOA => {
            const m = try dupName(a, p, pos);
            var i = pos + m.@"1";
            if (i > end) return error.Malformed;
            const r = try dupName(a, p, i);
            i += r.@"1";
            if (i + 20 > end) return error.Malformed;
            return std.fmt.allocPrint(a, "{s} {s} {d} {d} {d} {d} {d}", .{
                m.@"0",              r.@"0",
                try rd32(p, i),      try rd32(p, i + 4),
                try rd32(p, i + 8),  try rd32(p, i + 12),
                try rd32(p, i + 16),
            });
        },
        .TXT => {
            var out: std.ArrayList(u8) = .empty;
            var i = pos;
            while (i < end) {
                const l: usize = p[i];
                if (i + 1 + l > end) return error.Malformed;
                if (out.items.len > 0) try out.append(a, ' ');
                try out.append(a, '"');
                for (p[i + 1 ..][0..l]) |c| {
                    if (c == '"' or c == '\\') {
                        try out.append(a, '\\');
                        try out.append(a, c);
                    } else if (c < 0x20 or c >= 0x7f) {
                        try out.print(a, "\\{d:0>3}", .{c});
                    } else try out.append(a, c);
                }
                try out.append(a, '"');
                i += 1 + l;
            }
            return out.toOwnedSlice(a);
        },
        .CAA => {
            if (len < 2) return error.Malformed;
            const flags = p[pos];
            const tl: usize = p[pos + 1];
            if (2 + tl > len) return error.Malformed;
            const tag = p[pos + 2 ..][0..tl];
            const value = p[pos + 2 + tl .. end];
            for (tag) |c| if (!std.ascii.isAlphanumeric(c)) return error.Malformed;
            var out: std.ArrayList(u8) = .empty;
            try out.print(a, "{d} {s} \"", .{ flags, tag });
            for (value) |c| {
                if (c == '"' or c == '\\') try out.append(a, '\\');
                if (c < 0x20 or c >= 0x7f) try out.append(a, '?') else try out.append(a, c);
            }
            try out.append(a, '"');
            return out.toOwnedSlice(a);
        },
        else => return std.fmt.allocPrint(a, "<{d} bytes>", .{len}),
    }
}

/// RFC 5952-style IPv6 text (longest zero run compressed).
pub fn fmtV6(a: Allocator, b: *const [16]u8) Allocator.Error![]u8 {
    var g: [8]u16 = undefined;
    for (0..8) |i| g[i] = std.mem.readInt(u16, b[i * 2 ..][0..2], .big);
    var best_start: usize = 8;
    var best_len: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        if (g[i] != 0) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < 8 and g[j] == 0) j += 1;
        if (j - i > best_len and j - i >= 2) {
            best_start = i;
            best_len = j - i;
        }
        i = j;
    }
    var out: std.ArrayList(u8) = .empty;
    i = 0;
    while (i < 8) {
        if (i == best_start) {
            try out.appendSlice(a, "::");
            i += best_len;
            continue;
        }
        if (out.items.len > 0 and out.items[out.items.len - 1] != ':') try out.append(a, ':');
        try out.print(a, "{x}", .{g[i]});
        i += 1;
    }
    return out.toOwnedSlice(a);
}

// ------------------------------------------------------------ resolv.conf

pub const MAX_NS = 3;

pub const ResolvConf = struct {
    /// Nameserver IP literals (borrowed from the input text).
    servers: [MAX_NS][]const u8 = undefined,
    n: usize = 0,
};

/// Extracts up to 3 `nameserver` entries. Comments (# and ;) and other
/// directives are ignored; scoped IPv6 (`fe80::1%eth0`) entries are skipped.
pub fn parseResolvConf(text: []const u8) ResolvConf {
    var rc: ResolvConf = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = raw;
        if (std.mem.indexOfAny(u8, line, "#;")) |c| line = line[0..c];
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        const key = it.next() orelse continue;
        if (!std.mem.eql(u8, key, "nameserver")) continue;
        const val = it.next() orelse continue;
        if (std.mem.indexOfScalar(u8, val, '%') != null) continue;
        if (val.len > 45) continue;
        if (rc.n < MAX_NS) {
            rc.servers[rc.n] = val;
            rc.n += 1;
        }
    }
    return rc;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

/// Builds a canned response: question for `qname`/`qtype`, then caller-appended records.
fn canned(buf: []u8, id: u16, flags: u16, an: u16, ns: u16, ar: u16, qname_wire: []const u8, qtype: u16) usize {
    std.mem.writeInt(u16, buf[0..2], id, .big);
    std.mem.writeInt(u16, buf[2..4], flags, .big);
    std.mem.writeInt(u16, buf[4..6], 1, .big);
    std.mem.writeInt(u16, buf[6..8], an, .big);
    std.mem.writeInt(u16, buf[8..10], ns, .big);
    std.mem.writeInt(u16, buf[10..12], ar, .big);
    @memcpy(buf[12..][0..qname_wire.len], qname_wire);
    var i = 12 + qname_wire.len;
    std.mem.writeInt(u16, buf[i..][0..2], qtype, .big);
    std.mem.writeInt(u16, buf[i + 2 ..][0..2], 1, .big);
    i += 4;
    return i;
}

fn putRr(buf: []u8, i: usize, name_ptr_or_wire: []const u8, t: u16, ttl: u32, rdata: []const u8) usize {
    var j = i;
    @memcpy(buf[j..][0..name_ptr_or_wire.len], name_ptr_or_wire);
    j += name_ptr_or_wire.len;
    std.mem.writeInt(u16, buf[j..][0..2], t, .big);
    std.mem.writeInt(u16, buf[j + 2 ..][0..2], 1, .big);
    std.mem.writeInt(u32, buf[j + 4 ..][0..4], ttl, .big);
    std.mem.writeInt(u16, buf[j + 8 ..][0..2], @intCast(rdata.len), .big);
    @memcpy(buf[j + 10 ..][0..rdata.len], rdata);
    return j + 10 + rdata.len;
}

const WIRE_EXAMPLE = "\x07example\x03com\x00";

test "encodeQuery layout" {
    var buf: [512]u8 = undefined;
    const q = try encodeQuery(&buf, 0xabcd, "Example.com.", .MX);
    try testing.expectEqual(@as(u16, 0xabcd), std.mem.readInt(u16, q[0..2], .big));
    try testing.expectEqual(@as(u16, 0x0100), std.mem.readInt(u16, q[2..4], .big));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, q[4..6], .big));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, q[10..12], .big));
    try testing.expectEqualStrings("\x07Example\x03com\x00", q[12..25]);
    try testing.expectEqual(@as(u16, 15), std.mem.readInt(u16, q[25..27], .big));
    try testing.expectEqual(@as(usize, 12 + 13 + 4 + 11), q.len);
}

test "encodeName rejects bad names" {
    var buf: [300]u8 = undefined;
    try testing.expectError(error.EmptyLabel, encodeName(&buf, "a..b"));
    try testing.expectError(error.LabelTooLong, encodeName(&buf, "a" ** 64 ++ ".com"));
    try testing.expectError(error.NameTooLong, encodeName(&buf, ("abcdefgh." ** 30) ++ "com"));
    try testing.expectError(error.BadNameChar, encodeName(&buf, "a b.com"));
    try testing.expectEqual(@as(usize, 1), try encodeName(&buf, "."));
}

test "parse A response with compression pointer" {
    var buf: [512]u8 = undefined;
    var i = canned(&buf, 0x1234, 0x8180, 2, 0, 0, WIRE_EXAMPLE, 1);
    i = putRr(&buf, i, "\xc0\x0c", 1, 300, &.{ 93, 184, 216, 34 });
    i = putRr(&buf, i, "\xc0\x0c", 1, 60, &.{ 10, 0, 0, 1 });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try parseResponse(arena.allocator(), buf[0..i], 0x1234, "example.com", .A);
    try testing.expectEqual(@as(usize, 2), r.records.len);
    try testing.expectEqualStrings("example.com.", r.records[0].name);
    try testing.expectEqualStrings("93.184.216.34", r.records[0].data);
    try testing.expectEqual(@as(u32, 300), r.records[0].ttl);
    try testing.expectEqual(@as(u4, 0), r.rcode);
    try testing.expect(r.recursion_available);
    try testing.expect(!r.truncated);
}

test "parse MX, TXT, SOA, CNAME, AAAA, CAA rdata" {
    var buf: [1024]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var i = canned(&buf, 1, 0x8180, 1, 0, 0, WIRE_EXAMPLE, 15);
    i = putRr(&buf, i, "\xc0\x0c", 15, 1, "\x00\x0a\x04mail\xc0\x0c");
    var r = try parseResponse(a, buf[0..i], 1, "example.com", .MX);
    try testing.expectEqualStrings("10 mail.example.com.", r.records[0].data);

    i = canned(&buf, 2, 0x8180, 1, 0, 0, WIRE_EXAMPLE, 16);
    i = putRr(&buf, i, "\xc0\x0c", 16, 1, "\x05v=sp\"\x03a\\b");
    r = try parseResponse(a, buf[0..i], 2, "example.com", .TXT);
    try testing.expectEqualStrings("\"v=sp\\\"\" \"a\\\\b\"", r.records[0].data);

    i = canned(&buf, 3, 0x8183, 0, 1, 0, WIRE_EXAMPLE, 1); // NXDOMAIN with SOA authority
    const soa = "\x02ns\xc0\x0c\x05admin\xc0\x0c" ++ "\x00\x00\x00\x07\x00\x00\x0e\x10\x00\x00\x02\x58\x00\x09\x3a\x80\x00\x00\x01\x2c";
    i = putRr(&buf, i, "\xc0\x0c", 6, 30, soa);
    r = try parseResponse(a, buf[0..i], 3, "example.com", .A);
    try testing.expectEqual(@as(u4, 3), r.rcode);
    try testing.expectEqualStrings("NXDOMAIN", rcodeName(r.rcode));
    try testing.expect(r.records[0].section == .authority);
    try testing.expectEqualStrings("ns.example.com. admin.example.com. 7 3600 600 604800 300", r.records[0].data);

    i = canned(&buf, 4, 0x8180, 2, 0, 0, WIRE_EXAMPLE, 28);
    var v6: [16]u8 = .{ 0x26, 0x06, 0x47, 0, 0x47, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x11, 0x11 };
    i = putRr(&buf, i, "\xc0\x0c", 28, 1, &v6);
    i = putRr(&buf, i, "\xc0\x0c", 5, 1, "\x03www\xc0\x0c");
    r = try parseResponse(a, buf[0..i], 4, "example.com", .AAAA);
    try testing.expectEqualStrings("2606:4700:4700::1111", r.records[0].data);
    try testing.expectEqualStrings("www.example.com.", r.records[1].data);

    i = canned(&buf, 5, 0x8180, 1, 0, 0, WIRE_EXAMPLE, 257);
    i = putRr(&buf, i, "\xc0\x0c", 257, 1, "\x00\x05issueletsencrypt.org");
    r = try parseResponse(a, buf[0..i], 5, "example.com", .CAA);
    try testing.expectEqualStrings("0 issue \"letsencrypt.org\"", r.records[0].data);
}

test "response validation: id, QR, question" {
    var buf: [512]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var i = canned(&buf, 7, 0x8180, 1, 0, 0, WIRE_EXAMPLE, 1);
    i = putRr(&buf, i, "\xc0\x0c", 1, 1, &.{ 1, 2, 3, 4 });
    try testing.expectError(error.IdMismatch, parseResponse(a, buf[0..i], 8, "example.com", .A));
    try testing.expectError(error.QuestionMismatch, parseResponse(a, buf[0..i], 7, "example.org", .A));
    try testing.expectError(error.QuestionMismatch, parseResponse(a, buf[0..i], 7, "example.com", .AAAA));
    _ = try parseResponse(a, buf[0..i], 7, "EXAMPLE.com.", .A); // case-insensitive
    buf[2] = 0x01; // QR clear => a query, not a response
    try testing.expectError(error.NotAResponse, parseResponse(a, buf[0..i], 7, "example.com", .A));
}

test "truncated packets fail cleanly at every length" {
    var buf: [512]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var i = canned(&buf, 9, 0x8180, 1, 0, 0, WIRE_EXAMPLE, 15);
    i = putRr(&buf, i, "\xc0\x0c", 15, 1, "\x00\x0a\x04mail\xc0\x0c");
    var n: usize = 0;
    while (n < i) : (n += 1) {
        try testing.expect(std.meta.isError(parseResponse(arena.allocator(), buf[0..n], 9, "example.com", .MX)));
    }
    _ = try parseResponse(arena.allocator(), buf[0..i], 9, "example.com", .MX);
}

test "malicious compression loops are rejected" {
    var buf: [512]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const i = canned(&buf, 9, 0x8180, 1, 0, 0, WIRE_EXAMPLE, 5);
    // owner name: pointer to itself
    const self_off: u16 = @intCast(i);
    var ptr: [2]u8 = undefined;
    std.mem.writeInt(u16, &ptr, 0xc000 | self_off, .big);
    var j = putRr(&buf, i, &ptr, 5, 1, "\x01a\x00");
    try testing.expectError(error.BadPointer, parseResponse(a, buf[0..j], 9, "example.com", .CNAME));
    // forward pointer
    std.mem.writeInt(u16, &ptr, 0xc000 | @as(u16, @intCast(i + 40)), .big);
    j = putRr(&buf, i, &ptr, 5, 1, "\x01a\x00");
    try testing.expectError(error.BadPointer, parseResponse(a, buf[0..j], 9, "example.com", .CNAME));
    // two labels pointing at each other via backwards chain: rdata name -> ptr -> label -> ptr(back to rdata)
    // A -> B (backwards) -> A is impossible with strictly-backwards pointers; check mutual reference is refused.
    var nb: [MAX_NAME]u8 = undefined;
    var pk = [_]u8{ 0, 0, 0xc0, 0x00 }; // at offset 2: pointer to 0; at 0 nothing valid
    pk[0] = 0xc0;
    pk[1] = 0x02; // offset 0 -> 2 (forward) rejected
    try testing.expectError(error.BadPointer, readName(&pk, 0, &nb));
    // very long backwards chain terminates on hop cap or truncation, never hangs
    var chain: [250]u8 = undefined;
    chain[0] = 0xc0;
    chain[1] = 0x00; // self-pointer at 0
    var k: usize = 2;
    while (k + 1 < chain.len) : (k += 2) {
        chain[k] = 0xc0;
        chain[k + 1] = @intCast(k - 2);
    }
    try testing.expectError(error.PointerLoop, readName(&chain, 248, &nb));
}

test "label length / label type / overlong names are rejected" {
    var nb: [MAX_NAME]u8 = undefined;
    try testing.expectError(error.BadLabel, readName("\x40abc\x00", 0, &nb));
    try testing.expectError(error.Truncated, readName("\x05ab", 0, &nb));
    var big: [600]u8 = undefined;
    var p: usize = 0;
    while (p < 290) : (p += 61) {
        big[p] = 60;
        @memset(big[p + 1 ..][0..60], 'a');
    }
    big[p] = 0;
    try testing.expectError(error.NameTooLong, readName(big[0 .. p + 1], 0, &nb));
}

test "rdata length mismatches are malformed" {
    var buf: [512]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var i = canned(&buf, 1, 0x8180, 1, 0, 0, WIRE_EXAMPLE, 1);
    i = putRr(&buf, i, "\xc0\x0c", 1, 1, &.{ 1, 2, 3 }); // A with 3 bytes
    try testing.expectError(error.Malformed, parseResponse(arena.allocator(), buf[0..i], 1, "example.com", .A));
    // rdlen claims more than the packet holds
    i = canned(&buf, 1, 0x8180, 1, 0, 0, WIRE_EXAMPLE, 1);
    i = putRr(&buf, i, "\xc0\x0c", 1, 1, &.{ 1, 2, 3, 4 });
    std.mem.writeInt(u16, buf[i - 6 ..][0..2], 400, .big);
    try testing.expectError(error.Truncated, parseResponse(arena.allocator(), buf[0..i], 1, "example.com", .A));
}

test "truncated flag surfaces; additional section skipped" {
    var buf: [512]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var i = canned(&buf, 1, 0x8380, 0, 0, 1, WIRE_EXAMPLE, 1);
    i = putRr(&buf, i, "\x00", 41, 0, "");
    const r = try parseResponse(arena.allocator(), buf[0..i], 1, "example.com", .A);
    try testing.expect(r.truncated);
    try testing.expectEqual(@as(usize, 0), r.records.len);
    try testing.expectEqual(@as(u16, 1), r.additional_count);
}

test "parseResolvConf" {
    const text =
        \\# generated
        \\search corp.example
        \\nameserver 127.0.0.53   # stub
        \\nameserver fe80::1%eth0
        \\; comment
        \\nameserver 2001:4860:4860::8888
        \\  nameserver 1.1.1.1
        \\nameserver 9.9.9.9
        \\options edns0
        \\nameserver
        \\
    ;
    const rc = parseResolvConf(text);
    try testing.expectEqual(@as(usize, 3), rc.n);
    try testing.expectEqualStrings("127.0.0.53", rc.servers[0]);
    try testing.expectEqualStrings("2001:4860:4860::8888", rc.servers[1]);
    try testing.expectEqualStrings("1.1.1.1", rc.servers[2]);
    try testing.expectEqual(@as(usize, 0), parseResolvConf("").n);
    try testing.expectEqual(@as(usize, 0), parseResolvConf("nameserverx 1.1.1.1\n").n);
}

test "fmtV6" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: [16]u8 = @splat(0);
    try testing.expectEqualStrings("::", try fmtV6(a, &b));
    b[15] = 1;
    try testing.expectEqualStrings("::1", try fmtV6(a, &b));
    b = @splat(0);
    b[1] = 1;
    try testing.expectEqualStrings("1::", try fmtV6(a, &b));
    b = @splat(0);
    b[0] = 0xfe;
    b[1] = 0x80;
    b[15] = 1;
    try testing.expectEqualStrings("fe80::1", try fmtV6(a, &b));
}
