//! uiautomator XML dump parsing and log redaction helpers (pure, offline).

const std = @import("std");

pub const Element = struct {
    cls: []const u8,
    text: []const u8,
    desc: []const u8,
    rid: []const u8,
    cx: i64,
    cy: i64,
    clickable: bool,
};

/// Decodes the XML entities uiautomator emits (&amp; &lt; &gt; &quot; &apos;
/// and numeric &#N; / &#xH;). Unknown entities are kept verbatim.
pub fn decodeEntities(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, s, i, ';')) |semi| {
                if (semi - i <= 10) {
                    const ent = s[i + 1 .. semi];
                    var rep: ?u21 = null;
                    if (std.mem.eql(u8, ent, "amp")) rep = '&' else if (std.mem.eql(u8, ent, "lt")) rep = '<' else if (std.mem.eql(u8, ent, "gt")) rep = '>' else if (std.mem.eql(u8, ent, "quot")) rep = '"' else if (std.mem.eql(u8, ent, "apos")) rep = '\'' else if (ent.len > 1 and ent[0] == '#') {
                        const cp = if (ent[1] == 'x' or ent[1] == 'X')
                            std.fmt.parseInt(u21, ent[2..], 16) catch null
                        else
                            std.fmt.parseInt(u21, ent[1..], 10) catch null;
                        rep = cp;
                    }
                    if (rep) |cp| {
                        var buf: [4]u8 = undefined;
                        if (std.unicode.utf8Encode(cp, &buf)) |n| {
                            try out.appendSlice(alloc, buf[0..n]);
                            i = semi + 1;
                            continue;
                        } else |_| {}
                    }
                }
            }
        }
        try out.append(alloc, s[i]);
        i += 1;
    }
    return out.items;
}

const Attr = struct { name: []const u8, value: []const u8 };

/// Finds attribute `name` inside one tag body (text between `<node` and `>`).
fn attr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < tag.len) {
        // skip whitespace
        while (i < tag.len and (tag[i] == ' ' or tag[i] == '\n' or tag[i] == '\t' or tag[i] == '\r')) i += 1;
        const ns = i;
        while (i < tag.len and tag[i] != '=' and tag[i] != ' ' and tag[i] != '/') i += 1;
        const an = tag[ns..i];
        if (i >= tag.len or tag[i] != '=') {
            if (i < tag.len) i += 1;
            continue;
        }
        i += 1;
        if (i >= tag.len or (tag[i] != '"' and tag[i] != '\'')) continue;
        const q = tag[i];
        i += 1;
        const vs = i;
        while (i < tag.len and tag[i] != q) i += 1;
        const v = tag[vs..@min(i, tag.len)];
        i += 1;
        if (std.mem.eql(u8, an, name)) return v;
    }
    return null;
}

fn parseBounds(b: []const u8) ?[4]i64 {
    // [l,t][r,b]
    var vals: [4]i64 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < b.len and n < 4) {
        if (b[i] == '-' or std.ascii.isDigit(b[i])) {
            const s = i;
            i += 1;
            while (i < b.len and std.ascii.isDigit(b[i])) i += 1;
            vals[n] = std.fmt.parseInt(i64, b[s..i], 10) catch return null;
            n += 1;
        } else i += 1;
    }
    if (n != 4) return null;
    return vals;
}

fn shortClass(c: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, c, '.')) |p| return c[p + 1 ..];
    return c;
}

/// Parses a uiautomator dump into interesting elements (those with text,
/// content-desc, resource-id or clickable). Stops after `max_nodes`.
/// `truncated` is set when more interesting nodes existed.
pub fn parseDump(alloc: std.mem.Allocator, xml: []const u8, max_nodes: usize, truncated: *bool) ![]Element {
    var list: std.ArrayList(Element) = .empty;
    truncated.* = false;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, xml, pos, "<node")) |s| {
        const after = s + 5;
        if (after >= xml.len) break;
        const c = xml[after];
        if (c != ' ' and c != '\n' and c != '\t' and c != '/' and c != '>') {
            pos = after;
            continue;
        }
        // find end of tag, respecting quotes
        var i = after;
        var q: u8 = 0;
        while (i < xml.len) : (i += 1) {
            if (q != 0) {
                if (xml[i] == q) q = 0;
            } else if (xml[i] == '"' or xml[i] == '\'') q = xml[i] else if (xml[i] == '>') break;
        }
        const tag = xml[after..@min(i, xml.len)];
        pos = i + 1;
        const text = try decodeEntities(alloc, attr(tag, "text") orelse "");
        const desc = try decodeEntities(alloc, attr(tag, "content-desc") orelse "");
        const rid = try decodeEntities(alloc, attr(tag, "resource-id") orelse "");
        const clickable = std.mem.eql(u8, attr(tag, "clickable") orelse "", "true");
        if (text.len == 0 and desc.len == 0 and rid.len == 0 and !clickable) continue;
        const b = parseBounds(attr(tag, "bounds") orelse "") orelse continue;
        if (list.items.len >= max_nodes) {
            truncated.* = true;
            break;
        }
        try list.append(alloc, .{
            .cls = shortClass(try decodeEntities(alloc, attr(tag, "class") orelse "")),
            .text = text,
            .desc = desc,
            .rid = rid,
            .cx = @divTrunc(b[0] + b[2], 2),
            .cy = @divTrunc(b[1] + b[3], 2),
            .clickable = clickable,
        });
    }
    return list.items;
}

fn clip(s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    var e = n;
    while (e > 0 and (s[e] & 0xC0) == 0x80) e -= 1;
    return s[0..e];
}

/// One compact line per element.
pub fn formatElements(alloc: std.mem.Allocator, els: []const Element) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (els, 0..) |e, i| {
        try out.print(alloc, "[{d}] {s}", .{ i, e.cls });
        if (e.text.len > 0) try out.print(alloc, " text=\"{s}\"", .{clip(e.text, 80)});
        if (e.desc.len > 0) try out.print(alloc, " desc=\"{s}\"", .{clip(e.desc, 80)});
        if (e.rid.len > 0) try out.print(alloc, " id={s}", .{e.rid});
        try out.print(alloc, " @({d},{d})", .{ e.cx, e.cy });
        if (e.clickable) try out.appendSlice(alloc, " click");
        try out.append(alloc, '\n');
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Redaction
// ---------------------------------------------------------------------------

const keywords = [_][]const u8{
    "password",      "passwd", "pwd",    "token",   "secret",     "api_key",     "apikey", "api-key",
    "authorization", "auth",   "cookie", "session", "credential", "private_key", "bearer", "basic",
};

fn isValueEnd(c: u8) bool {
    return c <= ' ' or c == '"' or c == '\'' or c == ',' or c == ';' or c == '&' or c == '}' or c == ')';
}

fn isTokChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '+' or c == '=';
}

/// Redacts secret-looking values from log text: `key=value` / `key: value`
/// for sensitive key names, `Bearer <x>`, and long opaque tokens (>= 32
/// alnum/-_+= chars, with a digit).
pub fn redact(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < text.len) {
        const c = text[i];
        if (std.ascii.isAlphabetic(c)) {
            for (keywords) |kw| {
                // keyword may be a suffix of a longer name, e.g. access_token:
                // so allow a match after '_' / '-' too (word_start is true after them).
                if (i + kw.len <= text.len and std.ascii.eqlIgnoreCase(text[i .. i + kw.len], kw)) {
                    if (i > 0 and std.ascii.isAlphabetic(text[i - 1])) continue;
                    var j = i + kw.len;
                    // optional closing quote
                    if (j < text.len and (text[j] == '"' or text[j] == '\'')) j += 1;
                    const is_scheme = std.mem.eql(u8, kw, "bearer") or std.mem.eql(u8, kw, "basic");
                    var sep_ok = false;
                    if (is_scheme) {
                        if (j < text.len and text[j] == ' ') {
                            j += 1;
                            sep_ok = true;
                        }
                    } else {
                        while (j < text.len and text[j] == ' ') j += 1;
                        if (j < text.len and (text[j] == '=' or text[j] == ':')) {
                            j += 1;
                            sep_ok = true;
                            while (j < text.len and (text[j] == ' ' or text[j] == '"' or text[j] == '\'')) j += 1;
                        }
                    }
                    if (!sep_ok) continue;
                    var e = j;
                    while (e < text.len and !isValueEnd(text[e])) e += 1;
                    if (e == j) continue;
                    const first = text[j..e];
                    if ((std.ascii.eqlIgnoreCase(first, "bearer") or std.ascii.eqlIgnoreCase(first, "basic")) and e < text.len and text[e] == ' ') {
                        e += 1;
                        while (e < text.len and !isValueEnd(text[e])) e += 1;
                    }
                    try out.appendSlice(alloc, text[i..j]);
                    try out.appendSlice(alloc, "[REDACTED]");
                    i = e;
                    continue :outer;
                }
            }
        }
        if (isTokChar(c) and (i == 0 or !isTokChar(text[i - 1]))) {
            var e = i;
            var digit = false;
            while (e < text.len and isTokChar(text[e])) : (e += 1) {
                if (std.ascii.isDigit(text[e])) digit = true;
            }
            if (e - i >= 32 and digit) {
                try out.appendSlice(alloc, "[REDACTED]");
                i = e;
                continue;
            }
        }
        try out.append(alloc, c);
        i += 1;
    }
    return out.items;
}

test "parseDump on canned dump" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const xml =
        \\<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
        \\<node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.x" content-desc="" clickable="false" bounds="[0,0][1080,2400]">
        \\<node index="0" text="Sign &amp; go &lt;now&gt;" resource-id="com.x:id/btn" class="android.widget.Button" package="com.x" content-desc="" clickable="true" bounds="[100,200][300,400]" />
        \\<node index="1" text="" resource-id="" class="android.widget.ImageView" package="com.x" content-desc="Logo &quot;big&quot;" clickable="false" bounds="[0,0][10,10]" />
        \\<node index="2" text="caf&#233; &#x1F600;" resource-id="" class="android.widget.TextView" package="com.x" content-desc="" clickable="false" bounds="[10,20][30,60]" />
        \\</node></hierarchy>
    ;
    var tr: bool = undefined;
    const els = try parseDump(a, xml, 100, &tr);
    try std.testing.expect(!tr);
    try std.testing.expectEqual(@as(usize, 3), els.len);
    try std.testing.expectEqualStrings("Button", els[0].cls);
    try std.testing.expectEqualStrings("Sign & go <now>", els[0].text);
    try std.testing.expectEqual(@as(i64, 200), els[0].cx);
    try std.testing.expectEqual(@as(i64, 300), els[0].cy);
    try std.testing.expect(els[0].clickable);
    try std.testing.expectEqualStrings("Logo \"big\"", els[1].desc);
    try std.testing.expectEqualStrings("café \u{1F600}", els[2].text);
    const out = try formatElements(a, els);
    try std.testing.expect(std.mem.indexOf(u8, out, "[0] Button text=\"Sign & go <now>\" id=com.x:id/btn @(200,300) click\n") != null);
    const els2 = try parseDump(a, xml, 2, &tr);
    try std.testing.expect(tr);
    try std.testing.expectEqual(@as(usize, 2), els2.len);
}

test "redact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try redact(a, "I/App: login password=hunter2 ok access_token: abc123 Authorization: Bearer eyJhbGciOi.x\nD/Net: {\"api_key\":\"sk-live-1\"} tokenizer=fine id=0123456789abcdef0123456789abcdef01 com.foo.Bar");
    try std.testing.expect(std.mem.indexOf(u8, r, "hunter2") == null);
    try std.testing.expect(std.mem.indexOf(u8, r, "abc123") == null);
    try std.testing.expect(std.mem.indexOf(u8, r, "eyJhbGciOi") == null);
    try std.testing.expect(std.mem.indexOf(u8, r, "sk-live-1") == null);
    try std.testing.expect(std.mem.indexOf(u8, r, "0123456789abcdef0123456789abcdef01") == null);
    try std.testing.expect(std.mem.indexOf(u8, r, "tokenizer=fine") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "com.foo.Bar") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "login") != null);
}
