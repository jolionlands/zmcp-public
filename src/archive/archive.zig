//! Archive parsing: zip (incl. zip64, jar/whl), tar (ustar, GNU long names,
//! pax path/linkpath/size), and gzip/xz/zstd wrapped tars. Everything works
//! on an in-memory byte slice; nothing touches the filesystem. Formats are
//! detected by magic bytes, never by extension.

const std = @import("std");
const Allocator = std.mem.Allocator;
const inflate = @import("inflate.zig");

pub const Kind = enum { file, dir, symlink, hardlink, other };
pub const Format = enum {
    zip,
    tar,
    tar_gz,
    tar_xz,
    tar_zst,

    pub fn label(f: Format) []const u8 {
        return switch (f) {
            .zip => "zip",
            .tar => "tar",
            .tar_gz => "tar.gz",
            .tar_xz => "tar.xz",
            .tar_zst => "tar.zst",
        };
    }
};

pub const Limits = struct {
    /// Largest single entry that is decompressed in full.
    max_entry_bytes: usize = 64 << 20,
    /// Cap on decompressed tar streams and on the sum of extracted bytes.
    max_total_bytes: usize = 256 << 20,
    max_entries: usize = 50_000,
    /// Max uncompressed/compressed ratio once output exceeds `ratio_min_bytes`.
    max_ratio: u32 = 200,
    ratio_min_bytes: u64 = 1 << 20,
};

pub const Error = error{
    NotArchive,
    Unsupported,
    Malformed,
    TooLarge,
    TooManyEntries,
    RatioBomb,
    Encrypted,
    NoSuchEntry,
    OutOfMemory,
};

pub fn errMessage(e: anyerror) []const u8 {
    return switch (e) {
        error.NotArchive => "not a recognised archive (expected zip, tar, tar.gz, tar.xz or tar.zst by magic bytes)",
        error.Unsupported => "unsupported archive feature (compression method, encrypted data or oversized zstd window)",
        error.Malformed => "malformed or truncated archive",
        error.TooLarge => "decompressed size exceeds the configured cap (ZMCP_ARCHIVE_MAX_ENTRY_BYTES / ZMCP_ARCHIVE_MAX_TOTAL_BYTES)",
        error.TooManyEntries => "too many entries (ZMCP_ARCHIVE_MAX_ENTRIES)",
        error.RatioBomb => "compression ratio exceeds the cap (possible zip bomb; ZMCP_ARCHIVE_MAX_RATIO)",
        error.Encrypted => "entry is encrypted",
        error.NoSuchEntry => "no such entry",
        error.OutOfMemory => "out of memory",
        else => "cannot read archive",
    };
}

pub const Entry = struct {
    name: []const u8,
    kind: Kind,
    size: u64,
    /// Compressed size (zip only).
    csize: ?u64 = null,
    link: []const u8 = "",
    method: u16 = 0,
    crc: u32 = 0,
    flags: u16 = 0,
    /// zip: local header offset; tar: data offset into `Archive.tar`.
    off: u64 = 0,
};

pub const Archive = struct {
    arena: std.heap.ArenaAllocator,
    format: Format,
    /// Raw file bytes (borrowed; zip entries decompress straight from it).
    raw: []const u8,
    /// Decompressed tar bytes (tar formats).
    tar: []const u8 = "",
    entries: []Entry = &.{},
    limits: Limits,

    pub fn deinit(self: *Archive) void {
        self.arena.deinit();
    }

    pub fn find(self: *const Archive, name: []const u8) ?*const Entry {
        for (self.entries) |*e| if (std.mem.eql(u8, e.name, name)) return e;
        return null;
    }

    /// Read up to `cap` bytes of an entry. When the whole entry is requested
    /// (cap >= size) sizes and CRC are verified. Result is owned by `a`.
    pub fn read(self: *const Archive, a: Allocator, e: *const Entry, cap: usize) Error![]u8 {
        switch (e.kind) {
            .dir => return a.alloc(u8, 0),
            .symlink, .hardlink => return a.dupe(u8, e.link),
            .other => return a.alloc(u8, 0),
            .file => {},
        }
        return switch (self.format) {
            .zip => self.readZip(a, e, cap),
            else => blk: {
                const end = std.math.add(u64, e.off, e.size) catch return error.Malformed;
                if (end > self.tar.len) return error.Malformed;
                const n: usize = @intCast(@min(e.size, cap));
                break :blk a.dupe(u8, self.tar[@intCast(e.off)..][0..n]);
            },
        };
    }

    fn readZip(self: *const Archive, a: Allocator, e: *const Entry, cap: usize) Error![]u8 {
        const d = self.raw;
        if (e.flags & 1 != 0) return error.Encrypted;
        const csize = e.csize orelse 0;
        const full = e.size <= cap;
        if (full) {
            if (e.size > self.limits.max_entry_bytes) return error.TooLarge;
            if (e.size > self.limits.ratio_min_bytes and e.size / @max(csize, 1) > self.limits.max_ratio) return error.RatioBomb;
        }
        if (e.off > d.len or d.len - e.off < 30) return error.Malformed;
        const lh: usize = @intCast(e.off);
        if (le32(d[lh..]) != 0x04034b50) return error.Malformed;
        const start = @as(u64, lh) + 30 + le16(d[lh + 26 ..]) + le16(d[lh + 28 ..]);
        const end = start + csize;
        if (end > d.len) return error.Malformed;
        const comp = d[@intCast(start)..@intCast(end)];
        const want: usize = @intCast(@min(e.size, cap));
        switch (e.method) {
            0 => {
                if (csize != e.size) return error.Malformed;
                const out = try a.dupe(u8, comp[0..want]);
                if (full and std.hash.Crc32.hash(out) != e.crc) {
                    a.free(out);
                    return error.Malformed;
                }
                return out;
            },
            8 => {
                const out = inflate.inflateRaw(a, comp, want) catch return error.OutOfMemory;
                if (full) {
                    if (out.len != want or std.hash.Crc32.hash(out) != e.crc) {
                        a.free(out);
                        return error.Malformed;
                    }
                }
                return out;
            },
            else => return error.Unsupported,
        }
    }
};

fn le16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}
fn le32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}
fn le64(b: []const u8) u64 {
    return std.mem.readInt(u64, b[0..8], .little);
}

pub const Container = enum { zip, gzip, xz, zstd, tar };

pub fn detect(d: []const u8) ?Container {
    if (d.len >= 4 and std.mem.eql(u8, d[0..2], "PK") and (d[2] == 3 and d[3] == 4 or d[2] == 5 and d[3] == 6)) return .zip;
    if (d.len >= 3 and d[0] == 0x1f and d[1] == 0x8b and d[2] == 8) return .gzip;
    if (d.len >= 6 and std.mem.eql(u8, d[0..6], &.{ 0xFD, '7', 'z', 'X', 'Z', 0x00 })) return .xz;
    if (d.len >= 4 and std.mem.eql(u8, d[0..4], &.{ 0x28, 0xB5, 0x2F, 0xFD })) return .zstd;
    if (looksLikeTar(d)) return .tar;
    return null;
}

fn looksLikeTar(d: []const u8) bool {
    if (d.len < 512) return false;
    if (std.mem.eql(u8, d[257..262], "ustar")) return true;
    // v7 tar: valid header checksum and a non-empty name.
    return d[0] != 0 and headerChecksumOk(d[0..512]);
}

/// Open an archive. `data` must outlive the result.
pub fn open(gpa: Allocator, data: []const u8, limits: Limits) Error!Archive {
    const c = detect(data) orelse return error.NotArchive;
    var ar: Archive = .{ .arena = std.heap.ArenaAllocator.init(gpa), .format = undefined, .raw = data, .limits = limits };
    errdefer ar.arena.deinit();
    const a = ar.arena.allocator();
    switch (c) {
        .zip => {
            ar.format = .zip;
            ar.entries = try parseZip(a, data, limits);
        },
        .tar => {
            ar.format = .tar;
            ar.tar = data;
            ar.entries = try parseTar(a, data, limits);
        },
        .gzip, .xz, .zstd => {
            ar.format = switch (c) {
                .gzip => .tar_gz,
                .xz => .tar_xz,
                else => .tar_zst,
            };
            ar.tar = try decompressStream(a, c, data, limits);
            if (!looksLikeTar(ar.tar)) return error.NotArchive;
            ar.entries = try parseTar(a, ar.tar, limits);
        },
    }
    return ar;
}

// ---------------------------------------------------------------------------
// compressed streams
// ---------------------------------------------------------------------------

fn decompressStream(a: Allocator, c: Container, data: []const u8, limits: Limits) Error![]const u8 {
    // The ratio cap bounds how much a stream may legitimately expand.
    const by_ratio = (@as(u64, data.len) * limits.max_ratio) +| limits.ratio_min_bytes;
    const cap: usize = @intCast(@min(@as(u64, limits.max_total_bytes), by_ratio));
    switch (c) {
        .gzip => {
            const body = gzipBody(data) orelse return error.Malformed;
            const out = inflate.inflateRaw(a, body, cap + 1) catch return error.OutOfMemory;
            if (out.len > cap) return if (cap < limits.max_total_bytes) error.RatioBomb else error.TooLarge;
            if (data.len < 18) return error.Malformed;
            const isz = le32(data[data.len - 4 ..]);
            if (isz != @as(u32, @truncate(out.len))) return error.Malformed;
            return out;
        },
        .xz => {
            var r = std.Io.Reader.fixed(data);
            const buf = a.alloc(u8, 8192) catch return error.OutOfMemory;
            var d = std.compress.xz.Decompress.init(&r, a, buf) catch return error.Malformed;
            return drain(a, &d.reader, cap, limits);
        },
        .zstd => {
            const window: u32 = 16 << 20;
            var r = std.Io.Reader.fixed(data);
            const buf = a.alloc(u8, window + std.compress.zstd.block_size_max) catch return error.OutOfMemory;
            var d = std.compress.zstd.Decompress.init(&r, buf, .{ .window_len = window });
            return drain(a, &d.reader, cap, limits);
        },
        else => unreachable,
    }
}

fn drain(a: Allocator, r: *std.Io.Reader, cap: usize, limits: Limits) Error![]const u8 {
    const out = r.allocRemaining(a, .limited(cap)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return if (cap < limits.max_total_bytes) error.RatioBomb else error.TooLarge,
        error.ReadFailed => return error.Malformed,
    };
    return out;
}

fn gzipBody(d: []const u8) ?[]const u8 {
    if (d.len < 18) return null;
    const flg = d[3];
    var p: usize = 10;
    if (flg & 4 != 0) {
        if (p + 2 > d.len) return null;
        p += 2 + le16(d[p..]);
    }
    inline for (.{ 8, 16 }) |bit| {
        if (flg & bit != 0) {
            const z = std.mem.indexOfScalarPos(u8, d, p, 0) orelse return null;
            p = z + 1;
        }
    }
    if (flg & 2 != 0) p += 2;
    if (p >= d.len -| 8) return null;
    return d[p .. d.len - 8];
}

// ---------------------------------------------------------------------------
// zip
// ---------------------------------------------------------------------------

fn parseZip(a: Allocator, d: []const u8, limits: Limits) Error![]Entry {
    if (d.len < 22) return error.Malformed;
    var eocd: usize = d.len - 22;
    const lowest = d.len -| (22 + 65535);
    while (le32(d[eocd..]) != 0x06054b50) {
        if (eocd == lowest) return error.Malformed;
        eocd -= 1;
    }
    var count: u64 = le16(d[eocd + 10 ..]);
    var cd_size: u64 = le32(d[eocd + 12 ..]);
    var cd_off: u64 = le32(d[eocd + 16 ..]);
    var anchor: usize = eocd; // where the central directory is expected to end
    if ((count == 0xFFFF or cd_size == 0xFFFFFFFF or cd_off == 0xFFFFFFFF) and eocd >= 20 and le32(d[eocd - 20 ..]) == 0x07064b50) {
        const z64 = le64(d[eocd - 12 ..]);
        // Locator offset may itself be shifted; try it directly, then search back.
        var p: ?usize = if (z64 < d.len -| 56) @intCast(z64) else null;
        if (p == null or le32(d[p.?..]) != 0x06064b50) {
            p = null;
            var q: usize = eocd - 20;
            while (q >= 4 and eocd - q < 4096) : (q -= 1) {
                if (q + 56 <= d.len and le32(d[q..]) == 0x06064b50) {
                    p = q;
                    break;
                }
            }
        }
        const pp = p orelse return error.Malformed;
        if (pp + 56 > d.len) return error.Malformed;
        count = le64(d[pp + 32 ..]);
        cd_size = le64(d[pp + 40 ..]);
        cd_off = le64(d[pp + 48 ..]);
        anchor = pp;
    }
    if (count > limits.max_entries) return error.TooManyEntries;
    if (cd_size > anchor) return error.Malformed;
    // Self-extracting archives / prepended data shift every offset.
    const base: u64 = if (cd_off + cd_size <= anchor) anchor - cd_size - cd_off else return error.Malformed;
    var pos: u64 = base + cd_off;
    var list: std.ArrayList(Entry) = .empty;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        if (pos + 46 > d.len) return error.Malformed;
        const h = d[@intCast(pos)..];
        if (le32(h) != 0x02014b50) return error.Malformed;
        const made = le16(h[4..]);
        const flags = le16(h[8..]);
        const method = le16(h[10..]);
        const crc = le32(h[16..]);
        var csize: u64 = le32(h[20..]);
        var usize_: u64 = le32(h[24..]);
        const nlen = le16(h[28..]);
        const elen = le16(h[30..]);
        const clen = le16(h[32..]);
        const eattr = le32(h[38..]);
        var lho: u64 = le32(h[42..]);
        if (pos + 46 + nlen + elen + clen > d.len) return error.Malformed;
        const name = h[46..][0..nlen];
        var ex = h[46 + nlen ..][0..elen];
        while (ex.len >= 4) {
            const id = le16(ex);
            const sz = le16(ex[2..]);
            if (4 + sz > ex.len) break;
            if (id == 1) {
                var f = ex[4..][0..sz];
                if (usize_ == 0xFFFFFFFF and f.len >= 8) {
                    usize_ = le64(f);
                    f = f[8..];
                }
                if (csize == 0xFFFFFFFF and f.len >= 8) {
                    csize = le64(f);
                    f = f[8..];
                }
                if (lho == 0xFFFFFFFF and f.len >= 8) lho = le64(f);
            }
            ex = ex[4 + sz ..];
        }
        var kind: Kind = if (nlen > 0 and name[nlen - 1] == '/') .dir else .file;
        if (made >> 8 == 3) {
            const mode = eattr >> 16;
            if (mode & 0o170000 == 0o120000) kind = .symlink else if (mode & 0o170000 == 0o040000) kind = .dir;
        }
        try list.append(a, .{
            .name = try a.dupe(u8, name),
            .kind = kind,
            .size = usize_,
            .csize = csize,
            .method = method,
            .crc = crc,
            .flags = flags,
            .off = lho + base,
        });
        pos += 46 + @as(u64, nlen) + elen + clen;
    }
    // Symlink targets are the entry content (small); resolve them eagerly.
    var tmp: Archive = .{ .arena = undefined, .format = .zip, .raw = d, .limits = limits };
    for (list.items) |*e| {
        if (e.kind != .symlink) continue;
        if (e.size > 4096) {
            e.kind = .other;
            continue;
        }
        const t = tmp.readZip(a, e, 4096) catch {
            e.kind = .other;
            continue;
        };
        e.link = t;
    }
    return list.toOwnedSlice(a);
}

// ---------------------------------------------------------------------------
// tar
// ---------------------------------------------------------------------------

fn headerChecksumOk(h: []const u8) bool {
    const stored = parseOctal(h[148..156]) orelse return false;
    var sum: u64 = 0;
    for (h[0..512], 0..) |c, i| sum += if (i >= 148 and i < 156) ' ' else c;
    return sum == stored;
}

fn parseOctal(f: []const u8) ?u64 {
    if (f.len > 0 and f[0] & 0x80 != 0) {
        // GNU base-256.
        var v: u64 = f[0] & 0x7f;
        for (f[1..]) |c| {
            if (v >> 55 != 0) return null;
            v = (v << 8) | c;
        }
        return v;
    }
    const t = std.mem.trim(u8, f, " \x00");
    if (t.len == 0) return 0;
    return std.fmt.parseInt(u64, t, 8) catch null;
}

fn cstr(f: []const u8) []const u8 {
    return f[0 .. std.mem.indexOfScalar(u8, f, 0) orelse f.len];
}

const Pax = struct { path: ?[]const u8 = null, linkpath: ?[]const u8 = null, size: ?u64 = null };

fn parsePax(a: Allocator, data: []const u8, px: *Pax) !void {
    var p: usize = 0;
    while (p < data.len) {
        const sp = std.mem.indexOfScalarPos(u8, data, p, ' ') orelse return;
        const len = std.fmt.parseInt(usize, data[p..sp], 10) catch return;
        if (len < sp - p + 2 or p + len > data.len) return;
        const rec = data[sp + 1 .. p + len];
        p += len;
        const rec2 = std.mem.trimEnd(u8, rec, "\n");
        const eq = std.mem.indexOfScalar(u8, rec2, '=') orelse continue;
        const k = rec2[0..eq];
        const v = rec2[eq + 1 ..];
        if (std.mem.eql(u8, k, "path")) px.path = try a.dupe(u8, v);
        if (std.mem.eql(u8, k, "linkpath")) px.linkpath = try a.dupe(u8, v);
        if (std.mem.eql(u8, k, "size")) px.size = std.fmt.parseInt(u64, v, 10) catch null;
    }
}

fn parseTar(a: Allocator, d: []const u8, limits: Limits) Error![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    var pos: usize = 0;
    var long_name: ?[]const u8 = null;
    var long_link: ?[]const u8 = null;
    var pax: Pax = .{};
    while (pos + 512 <= d.len) {
        const h = d[pos .. pos + 512];
        if (std.mem.allEqual(u8, h, 0)) break;
        if (!headerChecksumOk(h)) return error.Malformed;
        var size = parseOctal(h[124..136]) orelse return error.Malformed;
        const typ = h[156];
        const data_off = pos + 512;
        const left: u64 = d.len - data_off;
        if (typ == 'x' or typ == 'g' or typ == 'L' or typ == 'K') {
            if (size > left or size > 1 << 20) return error.Malformed;
            const body = d[data_off..][0..@intCast(size)];
            switch (typ) {
                'x' => parsePax(a, body, &pax) catch return error.OutOfMemory,
                'L' => long_name = try a.dupe(u8, cstr(body)),
                'K' => long_link = try a.dupe(u8, cstr(body)),
                else => {},
            }
            pos = data_off + @as(usize, @intCast((size + 511) & ~@as(u64, 511)));
            continue;
        }
        if (pax.size) |s| size = s;
        const kind: Kind = switch (typ) {
            0, '0', '7' => .file,
            '5' => .dir,
            '1' => .hardlink,
            '2' => .symlink,
            else => .other,
        };
        const stored: u64 = if (kind == .file or kind == .other) size else 0;
        if (stored > left) return error.Malformed;
        var name: []const u8 = pax.path orelse long_name orelse blk: {
            const base = cstr(h[0..100]);
            const is_posix = std.mem.eql(u8, h[257..263], "ustar\x00");
            const pre = if (is_posix) cstr(h[345..500]) else "";
            if (pre.len == 0) break :blk try a.dupe(u8, base);
            break :blk try std.fmt.allocPrint(a, "{s}/{s}", .{ pre, base });
        };
        if (kind == .dir and name.len > 0 and name[name.len - 1] != '/') name = try std.fmt.allocPrint(a, "{s}/", .{name});
        const link: []const u8 = pax.linkpath orelse long_link orelse try a.dupe(u8, cstr(h[157..257]));
        if (list.items.len >= limits.max_entries) return error.TooManyEntries;
        try list.append(a, .{
            .name = name,
            .kind = kind,
            .size = stored,
            .link = if (kind == .symlink or kind == .hardlink) link else "",
            .off = data_off,
        });
        long_name = null;
        long_link = null;
        pax = .{};
        pos = data_off + @as(usize, @intCast((stored + 511) & ~@as(u64, 511)));
    }
    return list.toOwnedSlice(a);
}

// ---------------------------------------------------------------------------
// path safety
// ---------------------------------------------------------------------------

pub const NameError = enum { empty, absolute, backslash, drive, dotdot, nul };

/// Zip Slip defence for an entry name (or a link target). Returns null if
/// the name is a safe, relative, forward-slash path with no `..` component.
pub fn unsafeName(name: []const u8) ?NameError {
    if (name.len == 0) return .empty;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return .nul;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return .backslash;
    if (name[0] == '/') return .absolute;
    if (name.len >= 2 and name[1] == ':' and std.ascii.isAlphabetic(name[0])) return .drive;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, "..")) return .dotdot;
        // Windows alternate data streams / drive-relative components.
        if (std.mem.indexOfScalar(u8, comp, ':') != null) return .drive;
    }
    return null;
}

// ---------------------------------------------------------------------------
// tests (helpers build archives in memory)
// ---------------------------------------------------------------------------

const tt = std.testing;

pub const TestEntry = struct { name: []const u8, data: []const u8 = "", typ: u8 = '0', link: []const u8 = "" };

pub fn buildTar(a: Allocator, ents: []const TestEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (ents) |e| {
        var h = [_]u8{0} ** 512;
        @memcpy(h[0..e.name.len], e.name);
        _ = std.fmt.bufPrint(h[100..108], "{o:0>7}", .{@as(u32, 0o644)}) catch unreachable;
        _ = std.fmt.bufPrint(h[124..136], "{o:0>11}", .{e.data.len}) catch unreachable;
        h[156] = e.typ;
        @memcpy(h[157..][0..e.link.len], e.link);
        @memcpy(h[257..263], "ustar\x00");
        @memcpy(h[263..265], "00");
        @memset(h[148..156], ' ');
        var sum: u32 = 0;
        for (h) |c| sum += c;
        _ = std.fmt.bufPrint(h[148..155], "{o:0>6}", .{sum}) catch unreachable;
        h[154] = 0;
        h[155] = ' ';
        try out.appendSlice(a, &h);
        try out.appendSlice(a, e.data);
        try out.appendNTimes(a, 0, (512 - e.data.len % 512) % 512);
    }
    try out.appendNTimes(a, 0, 1024);
    return out.toOwnedSlice(a);
}

fn rawDeflate(a: Allocator, data: []const u8, container: std.compress.flate.Container) ![]u8 {
    const flate = std.compress.flate;
    var z: std.Io.Writer.Allocating = .init(a);
    defer z.deinit();
    try z.ensureUnusedCapacity(64 * 1024);
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    const comp = try a.create(flate.Compress);
    defer a.destroy(comp);
    comp.* = try flate.Compress.init(&z.writer, window, container, .level_4);
    try comp.writer.writeAll(data);
    try comp.finish();
    return a.dupe(u8, z.written());
}

pub fn gzipBytes(a: Allocator, data: []const u8) ![]u8 {
    return rawDeflate(a, data, .gzip);
}

pub const ZipTest = struct {
    name: []const u8,
    data: []const u8 = "",
    deflate: bool = true,
    /// Override the declared uncompressed size (lying header).
    declared: ?u32 = null,
    symlink: bool = false,
};

pub fn buildZip(a: Allocator, ents: []const ZipTest) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var cd: std.ArrayList(u8) = .empty;
    defer cd.deinit(a);
    for (ents) |e| {
        const comp: []u8 = if (e.deflate) try rawDeflate(a, e.data, .raw) else try a.dupe(u8, e.data);
        defer a.free(comp);
        const crc = std.hash.Crc32.hash(e.data);
        const lho: u32 = @intCast(out.items.len);
        const usz: u32 = e.declared orelse @intCast(e.data.len);
        const method: u16 = if (e.deflate) 8 else 0;
        const w = struct {
            fn n(l: *std.ArrayList(u8), al: Allocator, comptime T: type, v: T) !void {
                var b: [@sizeOf(T)]u8 = undefined;
                std.mem.writeInt(T, &b, v, .little);
                try l.appendSlice(al, &b);
            }
        };
        try w.n(&out, a, u32, 0x04034b50);
        try w.n(&out, a, u16, 20);
        try w.n(&out, a, u16, 0);
        try w.n(&out, a, u16, method);
        try w.n(&out, a, u32, 0);
        try w.n(&out, a, u32, crc);
        try w.n(&out, a, u32, @intCast(comp.len));
        try w.n(&out, a, u32, usz);
        try w.n(&out, a, u16, @intCast(e.name.len));
        try w.n(&out, a, u16, 0);
        try out.appendSlice(a, e.name);
        try out.appendSlice(a, comp);
        try w.n(&cd, a, u32, 0x02014b50);
        try w.n(&cd, a, u16, if (e.symlink) (3 << 8) | 20 else 20);
        try w.n(&cd, a, u16, 20);
        try w.n(&cd, a, u16, 0);
        try w.n(&cd, a, u16, method);
        try w.n(&cd, a, u32, 0);
        try w.n(&cd, a, u32, crc);
        try w.n(&cd, a, u32, @intCast(comp.len));
        try w.n(&cd, a, u32, usz);
        try w.n(&cd, a, u16, @intCast(e.name.len));
        try w.n(&cd, a, u16, 0);
        try w.n(&cd, a, u16, 0);
        try w.n(&cd, a, u16, 0);
        try w.n(&cd, a, u16, 0);
        try w.n(&cd, a, u32, if (e.symlink) @as(u32, 0o120777) << 16 else 0);
        try w.n(&cd, a, u32, lho);
        try cd.appendSlice(a, e.name);
    }
    const cd_off: u32 = @intCast(out.items.len);
    try out.appendSlice(a, cd.items);
    const w2 = struct {
        fn n(l: *std.ArrayList(u8), al: Allocator, comptime T: type, v: T) !void {
            var b: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &b, v, .little);
            try l.appendSlice(al, &b);
        }
    };
    try w2.n(&out, a, u32, 0x06054b50);
    try w2.n(&out, a, u16, 0);
    try w2.n(&out, a, u16, 0);
    try w2.n(&out, a, u16, @intCast(ents.len));
    try w2.n(&out, a, u16, @intCast(ents.len));
    try w2.n(&out, a, u32, @intCast(cd.items.len));
    try w2.n(&out, a, u32, cd_off);
    try w2.n(&out, a, u16, 0);
    return out.toOwnedSlice(a);
}

test "unsafeName" {
    try tt.expect(unsafeName("a/b.txt") == null);
    try tt.expect(unsafeName("./a/b") == null);
    try tt.expect(unsafeName("../x").? == .dotdot);
    try tt.expect(unsafeName("a/../../x").? == .dotdot);
    try tt.expect(unsafeName("/etc/passwd").? == .absolute);
    try tt.expect(unsafeName("C:/x").? == .drive);
    try tt.expect(unsafeName("a\\b").? == .backslash);
    try tt.expect(unsafeName("").? == .empty);
    try tt.expect(unsafeName("a..b/..c") == null);
}

test "zip: list, read stored and deflated, crc" {
    const a = tt.allocator;
    const z = try buildZip(a, &.{
        .{ .name = "dir/" },
        .{ .name = "dir/hello.txt", .data = "hello hello hello hello world" },
        .{ .name = "raw.bin", .data = "\x00\x01\x02", .deflate = false },
    });
    defer a.free(z);
    var ar = try open(a, z, .{});
    defer ar.deinit();
    try tt.expectEqual(Format.zip, ar.format);
    try tt.expectEqual(@as(usize, 3), ar.entries.len);
    try tt.expectEqual(Kind.dir, ar.entries[0].kind);
    const e = ar.find("dir/hello.txt").?;
    const body = try ar.read(a, e, 1000);
    defer a.free(body);
    try tt.expectEqualStrings("hello hello hello hello world", body);
    const part = try ar.read(a, e, 5);
    defer a.free(part);
    try tt.expectEqualStrings("hello", part);
    const b = try ar.read(a, ar.find("raw.bin").?, 100);
    defer a.free(b);
    try tt.expectEqualSlices(u8, "\x00\x01\x02", b);
}

test "zip: lying declared size, ratio bomb, corrupt crc" {
    const a = tt.allocator;
    const z = try buildZip(a, &.{.{ .name = "lie.txt", .data = "abcdefgh", .declared = 3 }});
    defer a.free(z);
    var ar = try open(a, z, .{});
    defer ar.deinit();
    try tt.expectError(error.Malformed, ar.read(a, &ar.entries[0], 100));

    const zeros = try a.alloc(u8, 8 << 20);
    defer a.free(zeros);
    @memset(zeros, 0);
    const bomb = try buildZip(a, &.{.{ .name = "zeros", .data = zeros }});
    defer a.free(bomb);
    var ab = try open(a, bomb, .{});
    defer ab.deinit();
    try tt.expectEqual(@as(u64, 8 << 20), ab.entries[0].size);
    try tt.expectError(error.RatioBomb, ab.read(a, &ab.entries[0], 9 << 20));
    // a bounded preview of the same entry is still allowed
    const prev = try ab.read(a, &ab.entries[0], 16);
    defer a.free(prev);
    try tt.expectEqual(@as(usize, 16), prev.len);
    var small = try open(a, bomb, .{ .max_entry_bytes = 1 << 20, .max_ratio = 1_000_000 });
    defer small.deinit();
    try tt.expectError(error.TooLarge, small.read(a, &small.entries[0], 9 << 20));
}

test "zip: huge declared size is refused without allocating it" {
    const a = tt.allocator;
    const z = try buildZip(a, &.{.{ .name = "big", .data = "x", .declared = 0xFFFFFFF0 }});
    defer a.free(z);
    var ar = try open(a, z, .{});
    defer ar.deinit();
    try tt.expectError(error.TooLarge, ar.read(a, &ar.entries[0], std.math.maxInt(usize)));
}

test "zip: entry count cap, garbage and truncation" {
    const a = tt.allocator;
    const z = try buildZip(a, &.{ .{ .name = "a" }, .{ .name = "b" }, .{ .name = "c" } });
    defer a.free(z);
    try tt.expectError(error.TooManyEntries, open(a, z, .{ .max_entries = 2 }));
    try tt.expectError(error.Malformed, open(a, z[0 .. z.len - 5], .{}));
    var prng = std.Random.DefaultPrng.init(1);
    var buf: [300]u8 = undefined;
    var k: usize = 0;
    while (k < 300) : (k += 1) {
        prng.random().bytes(&buf);
        @memcpy(buf[0..4], "PK\x03\x04");
        if (open(a, &buf, .{})) |*x| {
            var y = x.*;
            y.deinit();
        } else |_| {}
    }
}

test "zip: symlink entry carries its target" {
    const a = tt.allocator;
    const z = try buildZip(a, &.{.{ .name = "ln", .data = "../../etc/passwd", .deflate = false, .symlink = true }});
    defer a.free(z);
    var ar = try open(a, z, .{});
    defer ar.deinit();
    try tt.expectEqual(Kind.symlink, ar.entries[0].kind);
    try tt.expectEqualStrings("../../etc/passwd", ar.entries[0].link);
}

test "tar and tar.gz: entries, links, prefix" {
    const a = tt.allocator;
    const tr = try buildTar(a, &.{
        .{ .name = "pkg/", .typ = '5' },
        .{ .name = "pkg/a.txt", .data = "alpha" },
        .{ .name = "pkg/l", .typ = '2', .link = "a.txt" },
        .{ .name = "pkg/h", .typ = '1', .link = "pkg/a.txt" },
    });
    defer a.free(tr);
    var ar = try open(a, tr, .{});
    defer ar.deinit();
    try tt.expectEqual(Format.tar, ar.format);
    try tt.expectEqual(@as(usize, 4), ar.entries.len);
    try tt.expectEqual(Kind.symlink, ar.entries[2].kind);
    try tt.expectEqualStrings("a.txt", ar.entries[2].link);
    try tt.expectEqual(Kind.hardlink, ar.entries[3].kind);
    const body = try ar.read(a, ar.find("pkg/a.txt").?, 100);
    defer a.free(body);
    try tt.expectEqualStrings("alpha", body);

    const gz = try gzipBytes(a, tr);
    defer a.free(gz);
    var ag = try open(a, gz, .{});
    defer ag.deinit();
    try tt.expectEqual(Format.tar_gz, ag.format);
    try tt.expectEqual(@as(usize, 4), ag.entries.len);
    // truncated gzip is rejected, not silently partial
    try tt.expectError(error.Malformed, open(a, gz[0 .. gz.len - 20], .{}));
}

test "tar.gz ratio bomb" {
    const a = tt.allocator;
    const big = try a.alloc(u8, 16 << 20);
    defer a.free(big);
    @memset(big, 0);
    const tr = try buildTar(a, &.{.{ .name = "z", .data = big }});
    defer a.free(tr);
    const gz = try gzipBytes(a, tr);
    defer a.free(gz);
    try tt.expectError(error.RatioBomb, open(a, gz, .{}));
    try tt.expectError(error.TooLarge, open(a, gz, .{ .max_ratio = 1_000_000, .max_total_bytes = 1 << 20 }));
}

test "tar: bad checksum, truncated data, gnu long name, pax path" {
    const a = tt.allocator;
    const tr = try buildTar(a, &.{.{ .name = "a", .data = "hello" }});
    defer a.free(tr);
    var bad = try a.dupe(u8, tr);
    defer a.free(bad);
    bad[0] = 'b';
    try tt.expectError(error.Malformed, open(a, bad, .{}));
    try tt.expectError(error.Malformed, open(a, tr[0..514], .{}));

    const long = "some/very/long/path/" ** 8 ++ "file.txt";
    const lt = try buildTar(a, &.{
        .{ .name = "././@LongLink", .typ = 'L', .data = long ++ "\x00" },
        .{ .name = "truncated-name", .data = "x" },
    });
    defer a.free(lt);
    var al = try open(a, lt, .{});
    defer al.deinit();
    try tt.expectEqualStrings(long, al.entries[0].name);

    const rec = "30 path=pax/dir/real-name.txt\n";
    try tt.expectEqual(@as(usize, 30), rec.len);
    const pt = try buildTar(a, &.{
        .{ .name = "PaxHeader", .typ = 'x', .data = rec },
        .{ .name = "short", .data = "x" },
    });
    defer a.free(pt);
    var ap = try open(a, pt, .{});
    defer ap.deinit();
    try tt.expectEqualStrings("pax/dir/real-name.txt", ap.entries[0].name);
}

test "zstd raw-block frame and not-an-archive" {
    const a = tt.allocator;
    const tr = try buildTar(a, &.{.{ .name = "z.txt", .data = "zstd!" }});
    defer a.free(tr);
    // Frame: magic, descriptor (single segment, 4-byte content size), size, raw blocks of <=128KiB.
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(a);
    try f.appendSlice(a, &.{ 0x28, 0xB5, 0x2F, 0xFD, 0xA0 });
    var sz: [4]u8 = undefined;
    std.mem.writeInt(u32, &sz, @intCast(tr.len), .little);
    try f.appendSlice(a, &sz);
    var p: usize = 0;
    while (p < tr.len) {
        const n = @min(tr.len - p, 1 << 16);
        const last: u32 = if (p + n == tr.len) 1 else 0;
        const hdr: u32 = last | (0 << 1) | (@as(u32, @intCast(n)) << 3);
        try f.appendSlice(a, &.{ @truncate(hdr), @truncate(hdr >> 8), @truncate(hdr >> 16) });
        try f.appendSlice(a, tr[p..][0..n]);
        p += n;
    }
    var ar = try open(a, f.items, .{});
    defer ar.deinit();
    try tt.expectEqual(Format.tar_zst, ar.format);
    try tt.expectEqualStrings("z.txt", ar.entries[0].name);
    try tt.expectError(error.NotArchive, open(a, "just some text, definitely not an archive", .{}));
}

// tar.xz of a tar holding "x.txt" = "xz works\n" (made with `tar | xz`).
const xz_fixture = @embedFile("fixture.tar.xz");

test "tar.xz fixture" {
    const a = tt.allocator;
    var ar = try open(a, xz_fixture, .{});
    defer ar.deinit();
    try tt.expectEqual(Format.tar_xz, ar.format);
    const e = ar.find("x.txt").?;
    const body = try ar.read(a, e, 100);
    defer a.free(body);
    try tt.expectEqualStrings("xz works\n", body);
}
