//! Lockfile parsers for zmcp-osv. Pure functions over text; no I/O.
//!
//! Every name and version found here is untrusted. Parsers only extract
//! substrings; `Builder.add` rejects control characters and absurd lengths,
//! and nothing is ever interpolated into anything but JSON (std.json).
//! All allocations come from the caller's arena.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Dep = struct {
    /// OSV ecosystem name: npm, PyPI, crates.io, Go, RubyGems.
    eco: []const u8,
    name: []const u8,
    version: []const u8,
};

pub const Format = enum {
    package_lock,
    pnpm,
    yarn,
    requirements,
    poetry,
    uv,
    cargo,
    go_sum,
    gemfile,
    zon,

    pub fn label(f: Format) []const u8 {
        return switch (f) {
            .package_lock => "package-lock.json",
            .pnpm => "pnpm-lock.yaml",
            .yarn => "yarn.lock",
            .requirements => "requirements.txt",
            .poetry => "poetry.lock",
            .uv => "uv.lock",
            .cargo => "Cargo.lock",
            .go_sum => "go.sum",
            .gemfile => "Gemfile.lock",
            .zon => "build.zig.zon",
        };
    }
};

pub fn detect(path: []const u8) ?Format {
    const base = std.fs.path.basename(path);
    const eq = std.mem.eql;
    if (eq(u8, base, "package-lock.json") or eq(u8, base, "npm-shrinkwrap.json")) return .package_lock;
    if (eq(u8, base, "pnpm-lock.yaml")) return .pnpm;
    if (eq(u8, base, "yarn.lock")) return .yarn;
    if (std.mem.startsWith(u8, base, "requirements") and std.mem.endsWith(u8, base, ".txt")) return .requirements;
    if (eq(u8, base, "poetry.lock")) return .poetry;
    if (eq(u8, base, "uv.lock")) return .uv;
    if (eq(u8, base, "Cargo.lock")) return .cargo;
    if (eq(u8, base, "go.sum")) return .go_sum;
    if (eq(u8, base, "Gemfile.lock")) return .gemfile;
    if (eq(u8, base, "build.zig.zon")) return .zon;
    return null;
}

pub const MAX_PACKAGES: usize = 5000;
const MAX_SKIPPED_KEPT: usize = 200;
const MAX_FIELD: usize = 256;

pub const Parsed = struct {
    deps: std.ArrayList(Dep) = .empty,
    /// Human-readable "name (reason)" entries, capped at MAX_SKIPPED_KEPT.
    skipped: std.ArrayList([]const u8) = .empty,
    skipped_total: usize = 0,
    /// Distinct packages dropped because of MAX_PACKAGES.
    dropped: usize = 0,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    pub fn skip(self: *Parsed, a: Allocator, name: []const u8, reason: []const u8) !void {
        self.skipped_total += 1;
        if (self.skipped.items.len >= MAX_SKIPPED_KEPT) return;
        const n = name[0..@min(name.len, 80)];
        try self.skipped.append(a, try std.fmt.allocPrint(a, "{s} ({s})", .{ n, reason }));
    }

    pub fn add(self: *Parsed, a: Allocator, eco: []const u8, name: []const u8, version: []const u8) !void {
        if (!okField(name) or !okField(version)) return self.skip(a, if (name.len > 0 and okField(name)) name else "?", "invalid name or version");
        const key = try std.fmt.allocPrint(a, "{s}\x00{s}\x00{s}", .{ eco, name, version });
        const gop = try self.seen.getOrPut(a, key);
        if (gop.found_existing) return;
        if (self.deps.items.len >= MAX_PACKAGES) {
            self.dropped += 1;
            return;
        }
        try self.deps.append(a, .{ .eco = eco, .name = name, .version = version });
    }
};

fn okField(s: []const u8) bool {
    if (s.len == 0 or s.len > MAX_FIELD) return false;
    for (s) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

pub fn parse(a: Allocator, fmt: Format, text: []const u8) !Parsed {
    var p: Parsed = .{};
    switch (fmt) {
        .package_lock => try parsePackageLock(a, text, &p),
        .pnpm => try parsePnpm(a, text, &p),
        .yarn => try parseYarn(a, text, &p),
        .requirements => try parseRequirements(a, text, &p),
        .poetry, .uv => try parseToml(a, text, &p, .pypi),
        .cargo => try parseToml(a, text, &p, .cargo),
        .go_sum => try parseGoSum(a, text, &p),
        .gemfile => try parseGemfile(a, text, &p),
        .zon => try parseZon(a, text, &p),
    }
    return p;
}

fn lineIter(text: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, text, '\n');
}

fn trimLine(l: []const u8) []const u8 {
    return std.mem.trimEnd(u8, l, "\r \t");
}

fn unquote(s: []const u8) []const u8 {
    var t = std.mem.trim(u8, s, " \t");
    if (t.len >= 2 and (t[0] == '"' or t[0] == '\'') and t[t.len - 1] == t[0]) t = t[1 .. t.len - 1];
    return t;
}

fn startsDigit(s: []const u8) bool {
    return s.len > 0 and s[0] >= '0' and s[0] <= '9';
}

// --------------------------------------------------------------- npm

fn parsePackageLock(a: Allocator, text: []const u8, p: *Parsed) !void {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.InvalidLockfile;
    if (root != .object) return error.InvalidLockfile;
    if (root.object.get("packages")) |pk| {
        if (pk != .object) return error.InvalidLockfile;
        var it = pk.object.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            if (key.len == 0) continue; // the root project
            const v = e.value_ptr.*;
            if (v != .object) continue;
            if (v.object.get("link")) |l| if (l == .bool and l.bool) continue;
            const marker = "node_modules/";
            const idx = std.mem.lastIndexOf(u8, key, marker) orelse {
                try p.skip(a, key, "workspace package");
                continue;
            };
            var name = key[idx + marker.len ..];
            if (v.object.get("name")) |n| if (n == .string and n.string.len > 0) {
                name = n.string;
            };
            const ver = v.object.get("version") orelse {
                try p.skip(a, name, "no version");
                continue;
            };
            if (ver != .string) continue;
            try p.add(a, "npm", name, ver.string);
        }
    } else if (root.object.get("dependencies")) |d| {
        try walkNpmV1(a, d, p, 0);
    } else return error.InvalidLockfile;
}

fn walkNpmV1(a: Allocator, deps: std.json.Value, p: *Parsed, depth: usize) !void {
    if (deps != .object or depth > 64) return;
    var it = deps.object.iterator();
    while (it.next()) |e| {
        const v = e.value_ptr.*;
        if (v != .object) continue;
        if (v.object.get("version")) |ver| if (ver == .string) {
            if (startsDigit(ver.string)) {
                try p.add(a, "npm", e.key_ptr.*, ver.string);
            } else try p.skip(a, e.key_ptr.*, "non-registry version");
        };
        if (v.object.get("dependencies")) |sub| try walkNpmV1(a, sub, p, depth + 1);
    }
}

// --------------------------------------------------------------- pnpm

fn parsePnpm(a: Allocator, text: []const u8, p: *Parsed) !void {
    var in_pk = false;
    var it = lineIter(text);
    while (it.next()) |raw| {
        const line = trimLine(raw);
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] != ' ') {
            in_pk = std.mem.eql(u8, line, "packages:");
            continue;
        }
        if (!in_pk) continue;
        if (!(line.len > 3 and line[0] == ' ' and line[1] == ' ' and line[2] != ' ')) continue;
        if (line[line.len - 1] != ':') continue;
        var key = unquote(line[2 .. line.len - 1]);
        if (key.len > 0 and key[0] == '/') key = key[1..];
        if (std.mem.indexOfScalar(u8, key, '(')) |i| key = key[0..i];
        var name: []const u8 = undefined;
        var ver: []const u8 = undefined;
        // pnpm v5 style: name/1.2.3 (optionally with _peer suffix)
        if (std.mem.lastIndexOfScalar(u8, key, '/')) |i| if (i > 0 and startsDigit(key[i + 1 ..])) {
            name = key[0..i];
            ver = key[i + 1 ..];
            if (std.mem.indexOfScalar(u8, ver, '_')) |u| ver = ver[0..u];
            try p.add(a, "npm", name, ver);
            continue;
        };
        if (std.mem.lastIndexOfScalar(u8, key, '@')) |i| if (i > 0) {
            name = key[0..i];
            ver = key[i + 1 ..];
            if (std.mem.indexOfScalar(u8, ver, '_')) |u| ver = ver[0..u];
            if (!startsDigit(ver)) {
                try p.skip(a, name, "non-registry source");
                continue;
            }
            try p.add(a, "npm", name, ver);
            continue;
        };
        try p.skip(a, key, "unparsed key");
    }
}

// --------------------------------------------------------------- yarn

fn parseYarn(a: Allocator, text: []const u8, p: *Parsed) !void {
    var cur: ?[]const u8 = null;
    var skip_reason: ?[]const u8 = null;
    var it = lineIter(text);
    while (it.next()) |raw| {
        const line = trimLine(raw);
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] != ' ') {
            cur = null;
            skip_reason = null;
            if (line[line.len - 1] != ':') continue;
            const header = line[0 .. line.len - 1];
            if (std.mem.startsWith(u8, header, "__metadata")) continue;
            const comma = std.mem.indexOfScalar(u8, header, ',') orelse header.len;
            const spec = unquote(header[0..comma]);
            const at = std.mem.indexOfScalarPos(u8, spec, 1, '@') orelse {
                try p.skip(a, spec, "unparsed key");
                continue;
            };
            const rest = spec[at + 1 ..];
            if (std.mem.indexOfScalar(u8, rest, ':') != null and !std.mem.startsWith(u8, rest, "npm:")) {
                skip_reason = "non-registry source";
            }
            cur = spec[0..at];
            if (skip_reason != null) {
                try p.skip(a, spec[0..at], skip_reason.?);
                cur = null;
            }
            continue;
        }
        const name = cur orelse continue;
        if (line.len > 2 and line[2] == ' ') continue; // nested
        const t = std.mem.trim(u8, line, " \t");
        const val = if (std.mem.startsWith(u8, t, "version:"))
            t["version:".len..]
        else if (std.mem.startsWith(u8, t, "version "))
            t["version ".len..]
        else
            continue;
        try p.add(a, "npm", name, unquote(val));
        cur = null;
    }
}

// --------------------------------------------------------------- requirements.txt

fn parseRequirements(a: Allocator, text: []const u8, p: *Parsed) !void {
    var cont = false;
    var it = lineIter(text);
    while (it.next()) |raw| {
        var line = trimLine(raw);
        const was_cont = cont;
        cont = line.len > 0 and line[line.len - 1] == '\\';
        if (cont) line = trimLine(line[0 .. line.len - 1]);
        if (was_cont) continue;
        if (std.mem.indexOf(u8, line, " #")) |i| line = line[0..i];
        line = std.mem.trim(u8, line, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '-') {
            try p.skip(a, line, "option line");
            continue;
        }
        if (std.mem.indexOfScalar(u8, line, ';')) |i| line = std.mem.trimEnd(u8, line[0..i], " \t");
        if (std.mem.indexOf(u8, line, "://") != null or std.mem.indexOf(u8, line, " @ ") != null) {
            try p.skip(a, line, "url requirement");
            continue;
        }
        var i: usize = 0;
        while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '.' or line[i] == '_' or line[i] == '-')) i += 1;
        const name = line[0..i];
        if (name.len == 0) {
            try p.skip(a, line, "unparsed line");
            continue;
        }
        var rest = std.mem.trimStart(u8, line[i..], " \t");
        if (rest.len > 0 and rest[0] == '[') {
            const close = std.mem.indexOfScalar(u8, rest, ']') orelse {
                try p.skip(a, name, "unparsed line");
                continue;
            };
            rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
        }
        if (std.mem.startsWith(u8, rest, "==") and !std.mem.startsWith(u8, rest, "===")) {
            const ver = std.mem.trim(u8, rest[2..], " \t");
            if (startsDigit(ver) and std.mem.indexOfAny(u8, ver, "*,") == null) {
                try p.add(a, "PyPI", name, ver);
                continue;
            }
        }
        try p.skip(a, name, "unpinned");
    }
}

// --------------------------------------------------------------- TOML [[package]] (poetry, uv, Cargo)

const TomlKind = enum { pypi, cargo };

const TomlPkg = struct {
    name: ?[]const u8 = null,
    version: ?[]const u8 = null,
    source: ?[]const u8 = null,
    sub_source: bool = false,
    active: bool = false,
};

fn tomlString(v: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, v, " \t");
    if (t.len < 2 or t[0] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, t, 1, '"') orelse return null;
    const s = t[1..end];
    if (std.mem.indexOfScalar(u8, s, '\\') != null) return null;
    return s;
}

fn flushToml(a: Allocator, pk: TomlPkg, kind: TomlKind, p: *Parsed) !void {
    if (!pk.active) return;
    const name = pk.name orelse return;
    const ver = pk.version orelse {
        try p.skip(a, name, "no version");
        return;
    };
    switch (kind) {
        .cargo => {
            const src = pk.source orelse {
                try p.skip(a, name, "local crate");
                return;
            };
            if (std.mem.indexOf(u8, src, "crates.io") == null) {
                try p.skip(a, name, "non-crates.io source");
                return;
            }
            try p.add(a, "crates.io", name, ver);
        },
        .pypi => {
            if (pk.sub_source) {
                try p.skip(a, name, "non-PyPI source");
                return;
            }
            if (pk.source) |src| if (std.mem.indexOf(u8, src, "pypi.org") == null) {
                try p.skip(a, name, "non-PyPI source");
                return;
            };
            try p.add(a, "PyPI", name, ver);
        },
    }
}

fn parseToml(a: Allocator, text: []const u8, p: *Parsed, kind: TomlKind) !void {
    var pk: TomlPkg = .{};
    var in_sub = false;
    var it = lineIter(text);
    while (it.next()) |raw| {
        const line = trimLine(raw);
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.eql(u8, line, "[[package]]")) {
            try flushToml(a, pk, kind, p);
            pk = .{ .active = true };
            in_sub = false;
            continue;
        }
        if (line[0] == '[') {
            if (std.mem.eql(u8, line, "[package.source]")) pk.sub_source = true;
            in_sub = true;
            continue;
        }
        if (!pk.active or in_sub) continue;
        if (std.mem.startsWith(u8, line, "name = ")) {
            pk.name = tomlString(line["name = ".len..]);
        } else if (std.mem.startsWith(u8, line, "version = ")) {
            pk.version = tomlString(line["version = ".len..]);
        } else if (std.mem.startsWith(u8, line, "source = ")) {
            pk.source = line["source = ".len..];
        }
    }
    try flushToml(a, pk, kind, p);
}

// --------------------------------------------------------------- go.sum

fn parseGoSum(a: Allocator, text: []const u8, p: *Parsed) !void {
    var it = lineIter(text);
    while (it.next()) |raw| {
        const line = trimLine(raw);
        if (line.len == 0) continue;
        var f = std.mem.tokenizeAny(u8, line, " \t");
        const mod = f.next() orelse continue;
        var ver = f.next() orelse continue;
        if (std.mem.endsWith(u8, ver, "/go.mod")) ver = ver[0 .. ver.len - "/go.mod".len];
        if (ver.len > 1 and ver[0] == 'v') ver = ver[1..];
        try p.add(a, "Go", mod, ver);
    }
}

// --------------------------------------------------------------- Gemfile.lock

fn parseGemfile(a: Allocator, text: []const u8, p: *Parsed) !void {
    var section: []const u8 = "";
    var in_specs = false;
    var it = lineIter(text);
    while (it.next()) |raw| {
        const line = trimLine(raw);
        if (line.len == 0) continue;
        if (line[0] != ' ') {
            section = line;
            in_specs = false;
            continue;
        }
        if (std.mem.eql(u8, line, "  specs:")) {
            in_specs = true;
            continue;
        }
        if (!in_specs) continue;
        // top-level spec lines have exactly 4 spaces of indent
        if (!(line.len > 5 and std.mem.startsWith(u8, line, "    ") and line[4] != ' ')) continue;
        const t = line[4..];
        const open = std.mem.indexOf(u8, t, " (") orelse continue;
        if (t[t.len - 1] != ')') continue;
        const name = t[0..open];
        var ver = t[open + 2 .. t.len - 1];
        if (!std.mem.eql(u8, section, "GEM")) {
            try p.skip(a, name, "non-RubyGems source");
            continue;
        }
        if (std.mem.indexOfScalar(u8, ver, '-')) |d| ver = ver[0..d]; // platform suffix
        try p.add(a, "RubyGems", name, ver);
    }
}

// --------------------------------------------------------------- build.zig.zon

fn parseZon(a: Allocator, text: []const u8, p: *Parsed) !void {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, ".url")) |i| {
        pos = i + 4;
        var j = pos;
        while (j < text.len and (text[j] == ' ' or text[j] == '=')) j += 1;
        if (j >= text.len or text[j] != '"') continue;
        const end = std.mem.indexOfScalarPos(u8, text, j + 1, '"') orelse break;
        const url = text[j + 1 .. end];
        // dependency name: identifier before the nearest preceding "= .{"
        var name: []const u8 = "?";
        if (std.mem.lastIndexOf(u8, text[0..i], "= .{")) |k| {
            var s = std.mem.trimEnd(u8, text[0..k], " \t");
            var b = s.len;
            while (b > 0 and (std.ascii.isAlphanumeric(s[b - 1]) or s[b - 1] == '_' or s[b - 1] == '.' or s[b - 1] == '@' or s[b - 1] == '"')) b -= 1;
            s = s[b..];
            if (s.len > 0) name = s;
        }
        const r = try std.fmt.allocPrint(a, "{s} {s}", .{ name[0..@min(name.len, 40)], url[0..@min(url.len, 80)] });
        try p.skip(a, r, "Zig package, not covered by OSV");
        pos = end + 1;
    }
}

// ============================================================ tests

const testing = std.testing;

fn run(fmt: Format, text: []const u8) !struct { std.heap.ArenaAllocator, Parsed } {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const p = try parse(arena.allocator(), fmt, text);
    return .{ arena, p };
}

fn expectDep(p: Parsed, eco: []const u8, name: []const u8, ver: []const u8) !void {
    for (p.deps.items) |d| {
        if (std.mem.eql(u8, d.eco, eco) and std.mem.eql(u8, d.name, name) and std.mem.eql(u8, d.version, ver)) return;
    }
    std.debug.print("missing {s} {s}@{s}\n", .{ eco, name, ver });
    return error.TestExpectedDep;
}

test "detect" {
    try testing.expectEqual(Format.cargo, detect("a/b/Cargo.lock").?);
    try testing.expectEqual(Format.requirements, detect("requirements-dev.txt").?);
    try testing.expect(detect("foo.txt") == null);
}

test "package-lock v3" {
    var r = try run(.package_lock,
        \\{"lockfileVersion":3,"packages":{
        \\ "":{"name":"app","version":"1.0.0"},
        \\ "node_modules/lodash":{"version":"4.17.15"},
        \\ "node_modules/a/node_modules/@scope/b":{"version":"2.0.0"},
        \\ "node_modules/alias":{"name":"real","version":"3.0.0"},
        \\ "node_modules/ws":{"link":true,"resolved":"packages/ws"},
        \\ "packages/ws":{"version":"0.0.1"}
        \\}}
    );
    defer r[0].deinit();
    const p = r[1];
    try testing.expectEqual(@as(usize, 3), p.deps.items.len);
    try expectDep(p, "npm", "lodash", "4.17.15");
    try expectDep(p, "npm", "@scope/b", "2.0.0");
    try expectDep(p, "npm", "real", "3.0.0");
    try testing.expectEqual(@as(usize, 1), p.skipped_total);
}

test "package-lock v1 and invalid" {
    var r = try run(.package_lock,
        \\{"dependencies":{"x":{"version":"1.0.0","dependencies":{"y":{"version":"2.0.0"}}},"z":{"version":"github:a/b"}}}
    );
    defer r[0].deinit();
    try testing.expectEqual(@as(usize, 2), r[1].deps.items.len);
    try testing.expectEqual(@as(usize, 1), r[1].skipped_total);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.InvalidLockfile, parse(arena.allocator(), .package_lock, "not json"));
}

test "pnpm v6/v9/v5 keys" {
    var r = try run(.pnpm,
        \\lockfileVersion: '6.0'
        \\importers:
        \\  .:
        \\    dependencies:
        \\      foo:
        \\        version: 1.0.0
        \\packages:
        \\  /foo@1.0.0:
        \\    resolution: {integrity: sha512-x}
        \\  /@scope/bar@2.1.0(peer@3.0.0):
        \\    dev: false
        \\  baz@3.0.0:
        \\    x: y
        \\  /old/4.5.6_peer@1:
        \\    x: y
        \\  '@s/t@https://example.com/t.tgz':
        \\    x: y
        \\snapshots:
        \\  nope@9.9.9:
        \\    x: y
    );
    defer r[0].deinit();
    const p = r[1];
    try expectDep(p, "npm", "foo", "1.0.0");
    try expectDep(p, "npm", "@scope/bar", "2.1.0");
    try expectDep(p, "npm", "baz", "3.0.0");
    try expectDep(p, "npm", "old", "4.5.6");
    try testing.expectEqual(@as(usize, 4), p.deps.items.len);
    try testing.expectEqual(@as(usize, 1), p.skipped_total);
}

test "yarn v1 and berry" {
    var r = try run(.yarn,
        \\# yarn lockfile v1
        \\
        \\"@babel/code-frame@^7.0.0", "@babel/code-frame@^7.10.4":
        \\  version "7.12.13"
        \\  resolved "https://x"
        \\  dependencies:
        \\    version "nested"
        \\
        \\lodash@^4.17.15:
        \\  version "4.17.15"
        \\
        \\"mylib@github:a/b":
        \\  version "1.0.0"
    );
    defer r[0].deinit();
    try testing.expectEqual(@as(usize, 2), r[1].deps.items.len);
    try expectDep(r[1], "npm", "@babel/code-frame", "7.12.13");
    try expectDep(r[1], "npm", "lodash", "4.17.15");
    try testing.expectEqual(@as(usize, 1), r[1].skipped_total);

    var b = try run(.yarn,
        \\__metadata:
        \\  version: 6
        \\
        \\"lodash@npm:^4.17.15":
        \\  version: 4.17.21
        \\  resolution: "lodash@npm:4.17.21"
        \\
        \\"app@workspace:.":
        \\  version: 0.0.0-use.local
    );
    defer b[0].deinit();
    try testing.expectEqual(@as(usize, 1), b[1].deps.items.len);
    try expectDep(b[1], "npm", "lodash", "4.17.21");
    try testing.expectEqual(@as(usize, 1), b[1].skipped_total);
}

test "requirements.txt" {
    var r = try run(.requirements,
        \\# comment
        \\-r other.txt
        \\requests==2.25.0  # pinned
        \\Django[argon2]==3.0.1 ; python_version > "3"
        \\flask>=1.0
        \\numpy
        \\pkg==1.*
        \\good==1.0 \
        \\    --hash=sha256:abc
        \\git+https://github.com/a/b.git#egg=b
        \\multi==1.0,<2
    );
    defer r[0].deinit();
    const p = r[1];
    try testing.expectEqual(@as(usize, 3), p.deps.items.len);
    try expectDep(p, "PyPI", "requests", "2.25.0");
    try expectDep(p, "PyPI", "Django", "3.0.1");
    try expectDep(p, "PyPI", "good", "1.0");
    try testing.expectEqual(@as(usize, 6), p.skipped_total);
}

test "poetry and uv" {
    var r = try run(.poetry,
        \\[[package]]
        \\name = "requests"
        \\version = "2.25.0"
        \\description = "x"
        \\
        \\[package.dependencies]
        \\name = "^1"
        \\version = "9.9"
        \\
        \\[[package]]
        \\name = "private"
        \\version = "1.0.0"
        \\
        \\[package.source]
        \\type = "legacy"
        \\
        \\[metadata]
        \\name = "zzz"
    );
    defer r[0].deinit();
    try testing.expectEqual(@as(usize, 1), r[1].deps.items.len);
    try expectDep(r[1], "PyPI", "requests", "2.25.0");
    try testing.expectEqual(@as(usize, 1), r[1].skipped_total);

    var u = try run(.uv,
        \\version = 1
        \\
        \\[[package]]
        \\name = "urllib3"
        \\version = "1.26.0"
        \\source = { registry = "https://pypi.org/simple" }
        \\dependencies = [
        \\    { name = "inner" },
        \\]
        \\
        \\[[package]]
        \\name = "myproj"
        \\version = "0.1.0"
        \\source = { editable = "." }
    );
    defer u[0].deinit();
    try testing.expectEqual(@as(usize, 1), u[1].deps.items.len);
    try expectDep(u[1], "PyPI", "urllib3", "1.26.0");
    try testing.expectEqual(@as(usize, 1), u[1].skipped_total);
}

test "Cargo.lock" {
    var r = try run(.cargo,
        \\version = 3
        \\[[package]]
        \\name = "app"
        \\version = "0.1.0"
        \\dependencies = ["time"]
        \\
        \\[[package]]
        \\name = "time"
        \\version = "0.1.43"
        \\source = "registry+https://github.com/rust-lang/crates.io-index"
        \\checksum = "abc"
        \\
        \\[[package]]
        \\name = "gitdep"
        \\version = "0.2.0"
        \\source = "git+https://github.com/a/b?rev=1#abc"
    );
    defer r[0].deinit();
    try testing.expectEqual(@as(usize, 1), r[1].deps.items.len);
    try expectDep(r[1], "crates.io", "time", "0.1.43");
    try testing.expectEqual(@as(usize, 2), r[1].skipped_total);
}

test "go.sum dedupes go.mod lines" {
    var r = try run(.go_sum,
        \\golang.org/x/text v0.3.0 h1:abc=
        \\golang.org/x/text v0.3.0/go.mod h1:def=
        \\github.com/a/b v1.2.3/go.mod h1:ghi=
        \\golang.org/x/net v0.0.0-20200822124328-c89045814202 h1:x=
    );
    defer r[0].deinit();
    try testing.expectEqual(@as(usize, 3), r[1].deps.items.len);
    try expectDep(r[1], "Go", "golang.org/x/text", "0.3.0");
    try expectDep(r[1], "Go", "github.com/a/b", "1.2.3");
    try expectDep(r[1], "Go", "golang.org/x/net", "0.0.0-20200822124328-c89045814202");
}

test "Gemfile.lock specs" {
    var r = try run(.gemfile,
        \\GIT
        \\  remote: https://github.com/a/b.git
        \\  specs:
        \\    gitgem (1.0.0)
        \\
        \\GEM
        \\  remote: https://rubygems.org/
        \\  specs:
        \\    rack (2.0.8)
        \\    nokogiri (1.10.9-x86_64-linux)
        \\      mini_portile2 (~> 2.4.0)
        \\
        \\PLATFORMS
        \\  ruby
        \\
        \\DEPENDENCIES
        \\  rack
    );
    defer r[0].deinit();
    try testing.expectEqual(@as(usize, 2), r[1].deps.items.len);
    try expectDep(r[1], "RubyGems", "rack", "2.0.8");
    try expectDep(r[1], "RubyGems", "nokogiri", "1.10.9");
    try testing.expectEqual(@as(usize, 1), r[1].skipped_total);
}

test "build.zig.zon reports deps as not covered" {
    var r = try run(.zon,
        \\.{
        \\    .name = .app,
        \\    .dependencies = .{
        \\        .zlib = .{
        \\            .url = "https://example.com/zlib.tar.gz",
        \\            .hash = "1220abc",
        \\        },
        \\        .local = .{ .path = "../local" },
        \\    },
        \\}
    );
    defer r[0].deinit();
    try testing.expectEqual(@as(usize, 0), r[1].deps.items.len);
    try testing.expectEqual(@as(usize, 1), r[1].skipped_total);
    try testing.expect(std.mem.indexOf(u8, r[1].skipped.items[0], "zlib") != null);
}

test "untrusted names with control characters are rejected" {
    var r = try run(.requirements, "evil\x01name==1.0\nok==1.0\n");
    defer r[0].deinit();
    try testing.expectEqual(@as(usize, 1), r[1].deps.items.len);
}

test "package cap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p: Parsed = .{};
    var i: usize = 0;
    while (i < MAX_PACKAGES + 5) : (i += 1) {
        const n = try std.fmt.allocPrint(arena.allocator(), "pkg{d}", .{i});
        try p.add(arena.allocator(), "npm", n, "1.0.0");
    }
    try testing.expectEqual(MAX_PACKAGES, p.deps.items.len);
    try testing.expectEqual(@as(usize, 5), p.dropped);
}
