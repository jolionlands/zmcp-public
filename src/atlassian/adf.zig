//! Text conversion for zmcp-atlassian: Atlassian Document Format (ADF) to
//! compact markdown-ish text, Confluence storage format (XHTML) to the same,
//! and a small plain-text grammar to ADF (Jira Cloud) or storage (Confluence).
//!
//! Plain-text grammar used for writes (no inline markup, text stays literal):
//!   blank line      paragraph break (single newlines become line breaks)
//!   "# " .. "###### "  heading
//!   "- " or "* "    bullet list item (consecutive lines form one list)
//!   "1. "           ordered list item
//!   ``` [lang]      fenced code block until the closing ```

const std = @import("std");
const Alloc = std.mem.Allocator;
const Value = std.json.Value;

pub const Error = error{OutOfMemory};
const MAX_DEPTH: u8 = 48;

const Buf = struct {
    a: Alloc,
    l: std.ArrayList(u8) = .empty,
    /// Inside a list item: nested lists start on the next line, not after a blank one.
    tight: bool = false,

    fn s(self: *Buf, t: []const u8) Error!void {
        try self.l.appendSlice(self.a, t);
    }
    fn c(self: *Buf, ch: u8) Error!void {
        try self.l.append(self.a, ch);
    }
    /// Make the output end with a blank line (no-op when empty).
    fn blank(self: *Buf) Error!void {
        const it = self.l.items;
        if (it.len == 0) return;
        var n: usize = 0;
        while (n < 2 and n < it.len and it[it.len - 1 - n] == '\n') n += 1;
        while (n < 2) : (n += 1) try self.c('\n');
    }
    /// Make the output end with a newline (no-op when empty).
    fn nl(self: *Buf) Error!void {
        const it = self.l.items;
        if (it.len == 0 or it[it.len - 1] == '\n') return;
        try self.c('\n');
    }
};

fn str(v: Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

fn attrs(v: Value) ?Value {
    if (v != .object) return null;
    const x = v.object.get("attrs") orelse return null;
    return if (x == .object) x else null;
}

fn attrStr(v: Value, key: []const u8) ?[]const u8 {
    return str(attrs(v) orelse return null, key);
}

fn children(v: Value) []const Value {
    if (v != .object) return &.{};
    const x = v.object.get("content") orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}

// ---------------------------------------------------------------------------
// ADF -> text
// ---------------------------------------------------------------------------

/// Render an ADF document (or a plain string, as Jira Server returns) as text.
pub fn adfToText(a: Alloc, v: Value) Error![]const u8 {
    switch (v) {
        .string => |s| return s,
        .object => {},
        else => return "",
    }
    var b: Buf = .{ .a = a };
    try block(&b, v, 0);
    return std.mem.trim(u8, b.l.items, " \n\r\t");
}

fn subRender(b: *Buf, nodes: []const Value, depth: u8, tight: bool) Error![]const u8 {
    var sub: Buf = .{ .a = b.a, .tight = tight };
    for (nodes) |n| try block(&sub, n, depth + 1);
    return std.mem.trim(u8, sub.l.items, "\n");
}

/// Append `text` with `first` before line one and `rest` before later lines.
fn prefixed(b: *Buf, text: []const u8, first: []const u8, rest: []const u8) Error!void {
    var it = std.mem.splitScalar(u8, text, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (i > 0) try b.c('\n');
        try b.s(if (i == 0) first else rest);
        try b.s(line);
    }
}

fn block(b: *Buf, node: Value, depth: u8) Error!void {
    if (depth > MAX_DEPTH or node != .object) return;
    const t = str(node, "type") orelse "";
    const kids = children(node);
    if (std.mem.eql(u8, t, "paragraph")) {
        try b.blank();
        for (kids) |k| try inline_(b, k, depth + 1);
    } else if (std.mem.eql(u8, t, "heading")) {
        try b.blank();
        var level: i64 = 1;
        if (attrs(node)) |at| if (at.object.get("level")) |l| if (l == .integer) {
            level = std.math.clamp(l.integer, 1, 6);
        };
        var i: i64 = 0;
        while (i < level) : (i += 1) try b.c('#');
        try b.c(' ');
        for (kids) |k| try inline_(b, k, depth + 1);
    } else if (std.mem.eql(u8, t, "codeBlock")) {
        try b.blank();
        try b.s("```");
        try b.s(attrStr(node, "language") orelse "");
        try b.c('\n');
        for (kids) |k| if (str(k, "text")) |x| try b.s(x);
        try b.nl();
        try b.s("```");
    } else if (std.mem.eql(u8, t, "blockquote") or std.mem.eql(u8, t, "panel")) {
        try b.blank();
        const inner = try subRender(b, kids, depth, false);
        try prefixed(b, inner, "> ", "> ");
    } else if (std.mem.eql(u8, t, "rule")) {
        try b.blank();
        try b.s("---");
    } else if (std.mem.eql(u8, t, "bulletList") or std.mem.eql(u8, t, "orderedList")) {
        if (b.tight) try b.nl() else try b.blank();
        const ordered = std.mem.eql(u8, t, "orderedList");
        var n: i64 = 1;
        if (attrs(node)) |at| if (at.object.get("order")) |o| if (o == .integer) {
            n = std.math.clamp(o.integer, 0, 100000);
        };
        var first = true;
        for (kids) |item| {
            if (!first) try b.c('\n');
            first = false;
            const inner = try subRender(b, children(item), depth, true);
            const marker = if (ordered) try std.fmt.allocPrint(b.a, "{d}. ", .{n}) else "- ";
            try prefixed(b, inner, marker, "  ");
            n += 1;
        }
    } else if (std.mem.eql(u8, t, "taskList") or std.mem.eql(u8, t, "decisionList")) {
        try b.blank();
        var first = true;
        for (kids) |item| {
            if (!first) try b.c('\n');
            first = false;
            const done = if (attrStr(item, "state")) |st| std.mem.eql(u8, st, "DONE") else false;
            try b.s(if (std.mem.eql(u8, t, "decisionList")) "- " else if (done) "- [x] " else "- [ ] ");
            for (children(item)) |k| try inline_(b, k, depth + 1);
        }
    } else if (std.mem.eql(u8, t, "table")) {
        try b.blank();
        var first_row = true;
        for (kids) |row| {
            var cols: usize = 0;
            var header = false;
            try b.s("|");
            for (children(row)) |cell| {
                cols += 1;
                if (std.mem.eql(u8, str(cell, "type") orelse "", "tableHeader")) header = true;
                const inner = try subRender(b, children(cell), depth, false);
                try b.c(' ');
                for (inner) |ch| try b.c(if (ch == '\n') ' ' else ch);
                try b.s(" |");
            }
            try b.c('\n');
            if (first_row and header) {
                try b.s("|");
                var i: usize = 0;
                while (i < cols) : (i += 1) try b.s(" --- |");
                try b.c('\n');
            }
            first_row = false;
        }
    } else if (std.mem.eql(u8, t, "expand") or std.mem.eql(u8, t, "nestedExpand")) {
        try b.blank();
        try b.s("[");
        try b.s(attrStr(node, "title") orelse "expand");
        try b.s("]");
        for (kids) |k| try block(b, k, depth + 1);
    } else if (std.mem.eql(u8, t, "extension") or std.mem.eql(u8, t, "bodiedExtension") or std.mem.eql(u8, t, "inlineExtension")) {
        try b.blank();
        try b.s("[extension: ");
        try b.s(attrStr(node, "extensionKey") orelse "unknown");
        try b.s("]");
        for (kids) |k| try block(b, k, depth + 1);
    } else if (std.mem.eql(u8, t, "mediaSingle") or std.mem.eql(u8, t, "mediaGroup") or std.mem.eql(u8, t, "media") or std.mem.eql(u8, t, "mediaInline")) {
        try b.blank();
        try inline_(b, node, depth + 1);
    } else if (isInline(t)) {
        try inline_(b, node, depth + 1);
    } else {
        for (kids) |k| try block(b, k, depth + 1);
    }
}

fn isInline(t: []const u8) bool {
    const names = [_][]const u8{ "text", "hardBreak", "mention", "emoji", "inlineCard", "blockCard", "embedCard", "status", "date", "placeholder" };
    for (names) |n| if (std.mem.eql(u8, t, n)) return true;
    return false;
}

fn inline_(b: *Buf, node: Value, depth: u8) Error!void {
    if (depth > MAX_DEPTH or node != .object) return;
    const t = str(node, "type") orelse "";
    if (std.mem.eql(u8, t, "text")) {
        const text = str(node, "text") orelse return;
        var suffix: std.ArrayList([]const u8) = .empty;
        if (node.object.get("marks")) |ms| if (ms == .array) for (ms.array.items) |m| {
            const mt = str(m, "type") orelse continue;
            if (std.mem.eql(u8, mt, "code")) {
                try b.c('`');
                try suffix.append(b.a, "`");
            } else if (std.mem.eql(u8, mt, "strong")) {
                try b.s("**");
                try suffix.append(b.a, "**");
            } else if (std.mem.eql(u8, mt, "em")) {
                try b.c('_');
                try suffix.append(b.a, "_");
            } else if (std.mem.eql(u8, mt, "strike")) {
                try b.s("~~");
                try suffix.append(b.a, "~~");
            } else if (std.mem.eql(u8, mt, "link")) {
                try b.c('[');
                const href = attrStr(m, "href") orelse "";
                try suffix.append(b.a, try std.fmt.allocPrint(b.a, "]({s})", .{href}));
            }
        };
        try b.s(text);
        var i = suffix.items.len;
        while (i > 0) {
            i -= 1;
            try b.s(suffix.items[i]);
        }
    } else if (std.mem.eql(u8, t, "hardBreak")) {
        try b.c('\n');
    } else if (std.mem.eql(u8, t, "mention")) {
        try b.s(attrStr(node, "text") orelse "@user");
    } else if (std.mem.eql(u8, t, "emoji")) {
        try b.s(attrStr(node, "text") orelse attrStr(node, "shortName") orelse "");
    } else if (std.mem.eql(u8, t, "inlineCard") or std.mem.eql(u8, t, "blockCard") or std.mem.eql(u8, t, "embedCard")) {
        try b.s(attrStr(node, "url") orelse "[card]");
    } else if (std.mem.eql(u8, t, "status")) {
        try b.c('[');
        try b.s(attrStr(node, "text") orelse "");
        try b.c(']');
    } else if (std.mem.eql(u8, t, "placeholder")) {
        try b.s(attrStr(node, "text") orelse "");
    } else if (std.mem.eql(u8, t, "date")) {
        const ts = attrStr(node, "timestamp") orelse return;
        const ms = std.fmt.parseInt(i64, ts, 10) catch return;
        if (ms < 0) return;
        const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divTrunc(ms, 1000)) };
        const yd = es.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        try b.s(try std.fmt.allocPrint(b.a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 }));
    } else if (std.mem.eql(u8, t, "media") or std.mem.eql(u8, t, "mediaInline")) {
        try b.s("[media");
        if (attrStr(node, "alt")) |alt| {
            try b.s(": ");
            try b.s(alt);
        }
        try b.c(']');
    } else {
        for (children(node)) |k| try inline_(b, k, depth + 1);
    }
}

// ---------------------------------------------------------------------------
// Confluence storage format -> text
// ---------------------------------------------------------------------------

/// Render a Confluence storage-format (XHTML) body as compact markdown-ish text.
pub fn storageToText(a: Alloc, html: []const u8) Error![]const u8 {
    var b: Buf = .{ .a = a };
    var skip: u32 = 0;
    var in_code_body = false;
    var cap_lang = false;
    var lang: std.ArrayList(u8) = .empty;
    var lists: [16]struct { ordered: bool, n: u32 } = undefined;
    var ldepth: usize = 0;
    var hrefs: std.ArrayList([]const u8) = .empty;
    var macros: std.ArrayList(bool) = .empty; // true = code-like macro
    var cells: usize = 0;
    var row_th = false;
    var header_done = false;
    var i: usize = 0;
    while (i < html.len) {
        const ch = html[i];
        if (ch != '<') {
            // text run up to the next tag
            const end = std.mem.indexOfScalarPos(u8, html, i, '<') orelse html.len;
            const run = html[i..end];
            i = end;
            if (cap_lang) {
                try lang.appendSlice(a, std.mem.trim(u8, try decodeEntities(a, run), " \r\n\t"));
            } else if (skip == 0) {
                const dec = try decodeEntities(a, run);
                if (in_code_body) {
                    try b.s(dec);
                } else for (dec) |c| {
                    if (c == ' ' or c == '\n' or c == '\t' or c == '\r') {
                        const it = b.l.items;
                        if (it.len == 0 or it[it.len - 1] == ' ' or it[it.len - 1] == '\n') continue;
                        try b.c(' ');
                    } else try b.c(c);
                }
            }
            continue;
        }
        if (std.mem.startsWith(u8, html[i..], "<![CDATA[")) {
            const body_start = i + 9;
            const end = std.mem.indexOfPos(u8, html, body_start, "]]>") orelse html.len;
            if (skip == 0 or in_code_body) try b.s(html[body_start..end]);
            i = @min(html.len, end + 3);
            continue;
        }
        if (std.mem.startsWith(u8, html[i..], "<!--")) {
            const end = std.mem.indexOfPos(u8, html, i + 4, "-->") orelse html.len;
            i = @min(html.len, end + 3);
            continue;
        }
        // find end of tag, honouring quotes
        var j = i + 1;
        var q: u8 = 0;
        while (j < html.len) : (j += 1) {
            const c = html[j];
            if (q != 0) {
                if (c == q) q = 0;
            } else if (c == '"' or c == '\'') q = c else if (c == '>') break;
        }
        const tag = html[i + 1 .. @min(j, html.len)];
        i = @min(html.len, j + 1);
        var closing = false;
        var body = tag;
        if (body.len > 0 and body[0] == '/') {
            closing = true;
            body = body[1..];
        }
        const self_close = body.len > 0 and body[body.len - 1] == '/';
        const name_end = std.mem.indexOfAny(u8, body, " \t\r\n/") orelse body.len;
        var lower_buf: [48]u8 = undefined;
        if (name_end == 0 or name_end > lower_buf.len) continue;
        const name = std.ascii.lowerString(&lower_buf, body[0..name_end]);
        const opening = !closing;

        if (eq(name, "script") or eq(name, "style")) {
            if (opening and !self_close) skip += 1 else if (closing and skip > 0) skip -= 1;
        } else if (name.len == 2 and name[0] == 'h' and name[1] >= '1' and name[1] <= '6') {
            if (opening) {
                try b.blank();
                var k: u8 = 0;
                while (k < name[1] - '0') : (k += 1) try b.c('#');
                try b.c(' ');
            } else try b.blank();
        } else if (eq(name, "p") or eq(name, "div") or eq(name, "blockquote")) {
            if (opening and eq(name, "blockquote")) {
                try b.blank();
                try b.s("> ");
            } else if (closing) try b.blank();
        } else if (eq(name, "br")) {
            try b.nl();
        } else if (eq(name, "hr")) {
            try b.blank();
            try b.s("---");
            try b.blank();
        } else if (eq(name, "ul") or eq(name, "ol")) {
            if (opening) {
                if (ldepth == 0) try b.blank() else try b.nl();
                if (ldepth < lists.len) {
                    lists[ldepth] = .{ .ordered = eq(name, "ol"), .n = 0 };
                    ldepth += 1;
                }
            } else {
                if (ldepth > 0) ldepth -= 1;
                if (ldepth == 0) try b.blank();
            }
        } else if (eq(name, "li")) {
            if (opening) {
                try b.nl();
                var k: usize = 1;
                while (k < ldepth) : (k += 1) try b.s("  ");
                if (ldepth > 0 and lists[ldepth - 1].ordered) {
                    lists[ldepth - 1].n += 1;
                    try b.s(try std.fmt.allocPrint(a, "{d}. ", .{lists[ldepth - 1].n}));
                } else try b.s("- ");
            }
        } else if (eq(name, "strong") or eq(name, "b")) {
            try b.s("**");
        } else if (eq(name, "em") or eq(name, "i")) {
            try b.c('_');
        } else if (eq(name, "del") or eq(name, "s")) {
            try b.s("~~");
        } else if (eq(name, "code")) {
            try b.c('`');
        } else if (eq(name, "pre")) {
            if (opening) {
                try b.blank();
                try b.s("```\n");
                in_code_body = true;
            } else {
                in_code_body = false;
                try b.nl();
                try b.s("```");
                try b.blank();
            }
        } else if (eq(name, "a")) {
            if (opening) {
                try b.c('[');
                try hrefs.append(a, try decodeEntities(a, tagAttr(tag, "href") orelse ""));
            } else {
                try b.c(']');
                if (hrefs.pop()) |h| if (h.len > 0) {
                    try b.c('(');
                    try b.s(h);
                    try b.c(')');
                };
            }
        } else if (eq(name, "table")) {
            if (opening) {
                try b.blank();
                header_done = false;
            } else try b.blank();
        } else if (eq(name, "tr")) {
            if (opening) {
                cells = 0;
                row_th = false;
                try b.nl();
            } else {
                try b.s("|\n");
                if (row_th and !header_done) {
                    try b.s("|");
                    var k: usize = 0;
                    while (k < cells) : (k += 1) try b.s(" --- |");
                    try b.c('\n');
                }
                header_done = true;
            }
        } else if (eq(name, "td") or eq(name, "th")) {
            if (opening) {
                cells += 1;
                if (eq(name, "th")) row_th = true;
                try b.s("| ");
            } else try b.c(' ');
        } else if (eq(name, "ac:structured-macro")) {
            if (opening) {
                const mname = tagAttr(tag, "ac:name") orelse "";
                const is_code = eq(mname, "code") or eq(mname, "noformat");
                if (!self_close) try macros.append(a, is_code);
                if (is_code) {
                    lang.clearRetainingCapacity();
                } else if (!eq(mname, "") and !eq(mname, "anchor")) {
                    try b.blank();
                    try b.s(try std.fmt.allocPrint(a, "[{s}]", .{mname}));
                    try b.nl();
                }
            } else _ = macros.pop();
        } else if (eq(name, "ac:parameter")) {
            if (opening and !self_close) {
                const pname = tagAttr(tag, "ac:name") orelse "";
                if (eq(pname, "language") and macros.items.len > 0 and macros.items[macros.items.len - 1]) {
                    cap_lang = true;
                } else skip += 1;
            } else if (closing) {
                if (cap_lang) cap_lang = false else if (skip > 0) skip -= 1;
            }
        } else if (eq(name, "ac:plain-text-body")) {
            if (opening) {
                try b.blank();
                try b.s("```");
                try b.s(lang.items);
                try b.c('\n');
                in_code_body = true;
            } else {
                in_code_body = false;
                try b.nl();
                try b.s("```");
                try b.blank();
            }
        } else if (eq(name, "ac:plain-text-link-body") or eq(name, "ac:link-body") or eq(name, "ac:task-status") or eq(name, "ac:task-id")) {
            if (opening and !self_close) skip += 1 else if (closing and skip > 0) skip -= 1;
        } else if (eq(name, "ac:task")) {
            if (opening) {
                try b.nl();
                try b.s("- [ ] ");
            }
        } else if (eq(name, "ri:page")) {
            if (opening) {
                try b.s("[[");
                try b.s(try decodeEntities(a, tagAttr(tag, "ri:content-title") orelse "page"));
                try b.s("]]");
            }
        } else if (eq(name, "ri:attachment")) {
            if (opening) {
                try b.s("[attachment: ");
                try b.s(try decodeEntities(a, tagAttr(tag, "ri:filename") orelse ""));
                try b.c(']');
            }
        } else if (eq(name, "ri:user")) {
            if (opening) try b.s("@user");
        } else if (eq(name, "ac:image")) {
            if (opening) try b.s("[image]");
        } else if (eq(name, "ac:emoticon")) {
            if (opening) try b.s(try decodeEntities(a, tagAttr(tag, "ac:emoji-fallback") orelse ""));
        }
    }
    // collapse 3+ newlines, trim trailing blanks per line
    var out: std.ArrayList(u8) = .empty;
    var nls: usize = 0;
    for (b.l.items) |c| {
        if (c == '\n') {
            nls += 1;
            while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
            if (nls <= 2) try out.append(a, c);
        } else {
            nls = 0;
            try out.append(a, c);
        }
    }
    return std.mem.trim(u8, out.items, " \n\r\t");
}

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// Value of attribute `name` inside a raw tag body (case-sensitive name).
fn tagAttr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, tag, i, name)) |p| {
        i = p + name.len;
        if (p == 0 or !(tag[p - 1] == ' ' or tag[p - 1] == '\t' or tag[p - 1] == '\n')) continue;
        var k = i;
        while (k < tag.len and tag[k] == ' ') k += 1;
        if (k >= tag.len or tag[k] != '=') continue;
        k += 1;
        while (k < tag.len and tag[k] == ' ') k += 1;
        if (k >= tag.len) return null;
        const quote = tag[k];
        if (quote == '"' or quote == '\'') {
            const end = std.mem.indexOfScalarPos(u8, tag, k + 1, quote) orelse return null;
            return tag[k + 1 .. end];
        }
        const end = std.mem.indexOfAnyPos(u8, tag, k, " \t\r\n/") orelse tag.len;
        return tag[k..end];
    }
    return null;
}

pub fn decodeEntities(a: Alloc, s: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, s, i + 1, ';')) |semi| if (semi - i <= 10) {
                if (entity(s[i + 1 .. semi])) |cp| {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                    if (n > 0) {
                        try out.appendSlice(a, buf[0..n]);
                        i = semi + 1;
                        continue;
                    }
                }
            };
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

fn entity(name: []const u8) ?u21 {
    if (name.len == 0) return null;
    if (name[0] == '#') {
        const hex = name.len > 1 and (name[1] == 'x' or name[1] == 'X');
        const n = std.fmt.parseInt(u21, if (hex) name[2..] else name[1..], if (hex) 16 else 10) catch return null;
        return if (std.unicode.utf8ValidCodepoint(n)) n else null;
    }
    const table = [_]struct { []const u8, u21 }{
        .{ "amp", '&' },       .{ "lt", '<' },       .{ "gt", '>' },       .{ "quot", '"' },
        .{ "apos", '\'' },     .{ "nbsp", ' ' },     .{ "ndash", 0x2013 }, .{ "mdash", 0x2014 },
        .{ "hellip", 0x2026 }, .{ "rsquo", 0x2019 }, .{ "lsquo", 0x2018 }, .{ "rdquo", 0x201D },
        .{ "ldquo", 0x201C },
    };
    for (table) |e| if (eq(e[0], name)) return e[1];
    return null;
}

// ---------------------------------------------------------------------------
// Plain text -> blocks -> ADF / storage
// ---------------------------------------------------------------------------

const Block = union(enum) {
    para: []const u8,
    heading: struct { level: u8, text: []const u8 },
    bullets: []const []const u8,
    ordered: []const []const u8,
    code: struct { lang: []const u8, text: []const u8 },
};

fn listItem(line: []const u8) ?struct { ordered: bool, text: []const u8 } {
    if (line.len >= 2 and (line[0] == '-' or line[0] == '*') and line[1] == ' ') return .{ .ordered = false, .text = std.mem.trim(u8, line[2..], " ") };
    var d: usize = 0;
    while (d < line.len and std.ascii.isDigit(line[d])) d += 1;
    if (d > 0 and d <= 6 and line.len > d + 1 and line[d] == '.' and line[d + 1] == ' ') return .{ .ordered = true, .text = std.mem.trim(u8, line[d + 2 ..], " ") };
    return null;
}

fn parseBlocks(a: Alloc, text: []const u8) Error![]const Block {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, std.mem.trimEnd(u8, l, "\r \t"));
    var out: std.ArrayList(Block) = .empty;
    var i: usize = 0;
    while (i < lines.items.len) {
        const line = lines.items[i];
        const tl = std.mem.trim(u8, line, " \t");
        if (tl.len == 0) {
            i += 1;
        } else if (std.mem.startsWith(u8, tl, "```")) {
            const lang = std.mem.trim(u8, tl[3..], " ");
            var body: std.ArrayList(u8) = .empty;
            i += 1;
            while (i < lines.items.len and !std.mem.startsWith(u8, std.mem.trim(u8, lines.items[i], " \t"), "```")) : (i += 1) {
                if (body.items.len > 0) try body.append(a, '\n');
                try body.appendSlice(a, lines.items[i]);
            }
            i += 1;
            try out.append(a, .{ .code = .{ .lang = lang, .text = body.items } });
        } else if (tl[0] == '#') {
            var n: u8 = 0;
            while (n < tl.len and tl[n] == '#') n += 1;
            if (n <= 6 and n < tl.len and tl[n] == ' ') {
                try out.append(a, .{ .heading = .{ .level = n, .text = std.mem.trim(u8, tl[n + 1 ..], " ") } });
                i += 1;
            } else {
                i = try paragraph(a, &out, lines.items, i);
            }
        } else if (listItem(tl)) |first| {
            var items: std.ArrayList([]const u8) = .empty;
            while (i < lines.items.len) : (i += 1) {
                const li = listItem(std.mem.trim(u8, lines.items[i], " \t")) orelse break;
                if (li.ordered != first.ordered) break;
                try items.append(a, li.text);
            }
            try out.append(a, if (first.ordered) .{ .ordered = items.items } else .{ .bullets = items.items });
        } else {
            i = try paragraph(a, &out, lines.items, i);
        }
    }
    return out.items;
}

fn paragraph(a: Alloc, out: *std.ArrayList(Block), lines: []const []const u8, start: usize) Error!usize {
    var i = start;
    var buf: std.ArrayList(u8) = .empty;
    while (i < lines.len) : (i += 1) {
        const tl = std.mem.trim(u8, lines[i], " \t");
        if (tl.len == 0) break;
        if (i > start and (std.mem.startsWith(u8, tl, "```") or listItem(tl) != null)) break;
        if (buf.items.len > 0) try buf.append(a, '\n');
        try buf.appendSlice(a, tl);
    }
    try out.append(a, .{ .para = buf.items });
    return i;
}

fn jsText(js: *std.json.Stringify, t: []const u8) !void {
    try js.beginObject();
    try js.objectField("type");
    try js.write("text");
    try js.objectField("text");
    try js.write(t);
    try js.endObject();
}

/// Inline content: text with hardBreak between lines (empty lines dropped).
fn jsInline(js: *std.json.Stringify, t: []const u8) !void {
    try js.objectField("content");
    try js.beginArray();
    var first = true;
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |l| {
        if (!first) {
            try js.beginObject();
            try js.objectField("type");
            try js.write("hardBreak");
            try js.endObject();
        }
        first = false;
        if (l.len > 0) try jsText(js, l);
    }
    try js.endArray();
}

fn jsPara(js: *std.json.Stringify, t: []const u8) !void {
    try js.beginObject();
    try js.objectField("type");
    try js.write("paragraph");
    try jsInline(js, t);
    try js.endObject();
}

fn jsList(js: *std.json.Stringify, kind: []const u8, items: []const []const u8) !void {
    try js.beginObject();
    try js.objectField("type");
    try js.write(kind);
    try js.objectField("content");
    try js.beginArray();
    for (items) |t| {
        try js.beginObject();
        try js.objectField("type");
        try js.write("listItem");
        try js.objectField("content");
        try js.beginArray();
        try jsPara(js, t);
        try js.endArray();
        try js.endObject();
    }
    try js.endArray();
    try js.endObject();
}

/// Plain text (grammar above) to an ADF document, as a JSON string.
pub fn textToAdf(a: Alloc, text: []const u8) Error![]const u8 {
    const blocks = try parseBlocks(a, text);
    var sw: std.Io.Writer.Allocating = .init(a);
    var js: std.json.Stringify = .{ .writer = &sw.writer, .options = .{} };
    textToAdfInner(&js, blocks) catch return error.OutOfMemory;
    return sw.written();
}

fn textToAdfInner(js: *std.json.Stringify, blocks: []const Block) !void {
    try js.beginObject();
    try js.objectField("type");
    try js.write("doc");
    try js.objectField("version");
    try js.write(1);
    try js.objectField("content");
    try js.beginArray();
    for (blocks) |bl| switch (bl) {
        .para => |t| try jsPara(js, t),
        .heading => |h| {
            try js.beginObject();
            try js.objectField("type");
            try js.write("heading");
            try js.objectField("attrs");
            try js.beginObject();
            try js.objectField("level");
            try js.write(h.level);
            try js.endObject();
            try jsInline(js, h.text);
            try js.endObject();
        },
        .bullets => |items| try jsList(js, "bulletList", items),
        .ordered => |items| try jsList(js, "orderedList", items),
        .code => |c| {
            try js.beginObject();
            try js.objectField("type");
            try js.write("codeBlock");
            if (c.lang.len > 0) {
                try js.objectField("attrs");
                try js.beginObject();
                try js.objectField("language");
                try js.write(c.lang);
                try js.endObject();
            }
            if (c.text.len > 0) {
                try js.objectField("content");
                try js.beginArray();
                try jsText(js, c.text);
                try js.endArray();
            }
            try js.endObject();
        },
    };
    try js.endArray();
    try js.endObject();
}

fn escapeXml(b: *Buf, s: []const u8) Error!void {
    for (s) |c| switch (c) {
        '&' => try b.s("&amp;"),
        '<' => try b.s("&lt;"),
        '>' => try b.s("&gt;"),
        '"' => try b.s("&quot;"),
        else => try b.c(c),
    };
}

fn xmlLines(b: *Buf, s: []const u8) Error!void {
    var it = std.mem.splitScalar(u8, s, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) try b.s("<br/>");
        first = false;
        try escapeXml(b, l);
    }
}

/// Plain text (grammar above) to Confluence storage-format XHTML.
pub fn textToStorage(a: Alloc, text: []const u8) Error![]const u8 {
    const blocks = try parseBlocks(a, text);
    var b: Buf = .{ .a = a };
    for (blocks) |bl| switch (bl) {
        .para => |t| {
            try b.s("<p>");
            try xmlLines(&b, t);
            try b.s("</p>");
        },
        .heading => |h| {
            try b.s(try std.fmt.allocPrint(a, "<h{d}>", .{h.level}));
            try escapeXml(&b, h.text);
            try b.s(try std.fmt.allocPrint(a, "</h{d}>", .{h.level}));
        },
        .bullets, .ordered => |items| {
            const tag: []const u8 = if (bl == .ordered) "ol" else "ul";
            try b.s(try std.fmt.allocPrint(a, "<{s}>", .{tag}));
            for (items) |t| {
                try b.s("<li>");
                try escapeXml(&b, t);
                try b.s("</li>");
            }
            try b.s(try std.fmt.allocPrint(a, "</{s}>", .{tag}));
        },
        .code => |c| {
            try b.s("<ac:structured-macro ac:name=\"code\">");
            if (c.lang.len > 0) {
                try b.s("<ac:parameter ac:name=\"language\">");
                try escapeXml(&b, c.lang);
                try b.s("</ac:parameter>");
            }
            try b.s("<ac:plain-text-body><![CDATA[");
            var rest = c.text;
            while (std.mem.indexOf(u8, rest, "]]>")) |p| {
                try b.s(rest[0 .. p + 2]);
                try b.s("]]><![CDATA[");
                rest = rest[p + 2 ..];
            }
            try b.s(rest);
            try b.s("]]></ac:plain-text-body></ac:structured-macro>");
        },
    };
    return b.l.items;
}
