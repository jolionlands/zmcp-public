//! zmcp-atlassian: Jira and Confluence in one small pure-Zig MCP server.
//!
//! Jira (Cloud REST v3, Server/Data Center REST v2), enabled by JIRA_URL plus
//!   JIRA_USERNAME + JIRA_API_TOKEN (Basic, Cloud) or JIRA_PERSONAL_TOKEN (Bearer, Server/DC).
//! Confluence (REST v1 content API), enabled by CONFLUENCE_URL plus
//!   CONFLUENCE_USERNAME + CONFLUENCE_API_TOKEN or CONFLUENCE_PERSONAL_TOKEN.
//! URLs must be https (http for loopback only). A product's tools are listed
//! only when it is configured. <PRODUCT>_DEPLOYMENT=cloud|server overrides the
//! host-based Cloud detection (*.atlassian.net).
//! Safety: write tools need ZMCP_ATLASSIAN_ALLOW_WRITE=1. No delete tools.
//! Redirects are never followed; secrets are redacted from every result.
//!
//! Tool names follow sooperset/mcp-atlassian (verified against its source):
//!   jira_search, jira_get_issue, jira_get_all_projects, jira_get_transitions,
//!   jira_create_issue, jira_add_comment, jira_transition_issue, jira_update_issue,
//!   confluence_search, confluence_get_page, confluence_get_page_children,
//!   confluence_create_page, confluence_update_page.

const std = @import("std");
const mcp = @import("mcp");
const core = @import("core.zig");
const adf = @import("adf.zig");

const Call = core.Call;
const T = core.T;
const S = core.S;
const Value = std.json.Value;

pub const server_name = "zmcp-atlassian";
pub const server_version = "0.1.0";

// ---------------------------------------------------------------------------
// Output / body helpers
// ---------------------------------------------------------------------------

const J = struct {
    sw: std.Io.Writer.Allocating,
    js: std.json.Stringify,

    fn init(alloc: std.mem.Allocator) !*J {
        const o = try alloc.create(J);
        o.sw = .init(alloc);
        o.js = .{ .writer = &o.sw.writer, .options = .{} };
        return o;
    }
    fn text(self: *J) []const u8 {
        return self.sw.written();
    }
};

fn line(a: std.mem.Allocator, out: *std.ArrayList(u8), comptime f: []const u8, args: anytype) !void {
    try out.print(a, f ++ "\n", args);
}

/// One-line rendering of an arbitrary Jira field value.
pub fn renderValue(a: std.mem.Allocator, v: Value) []const u8 {
    switch (v) {
        .string => |s| return core.clip(s, 300),
        .integer => |n| return std.fmt.allocPrint(a, "{d}", .{n}) catch "",
        .float => |f| return std.fmt.allocPrint(a, "{d}", .{f}) catch "",
        .bool => |b| return if (b) "true" else "false",
        .null => return "",
        .array => |items| {
            var out: std.ArrayList(u8) = .empty;
            for (items.items, 0..) |it, i| {
                if (i > 0) out.appendSlice(a, ", ") catch return "";
                out.appendSlice(a, renderValue(a, it)) catch return "";
            }
            return core.clip(out.items, 300);
        },
        .object => |o| {
            if (o.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "doc")) {
                const txt = adf.adfToText(a, v) catch return "";
                return core.clip(txt, 300);
            };
            for ([_][]const u8{ "displayName", "name", "value", "key", "summary" }) |k| {
                if (o.get(k)) |x| if (x == .string) return core.clip(x.string, 300);
            }
            const t = std.json.Stringify.valueAlloc(a, v, .{}) catch return "";
            return core.clip(t, 300);
        },
        .number_string => |s| return s,
    }
}

/// Plain text for a rich-text field: ADF object (Cloud) or string (Server).
fn richText(a: std.mem.Allocator, v: Value) []const u8 {
    return adf.adfToText(a, v) catch "";
}

/// Write `text` as the body of a rich field: ADF on Cloud, wiki text on Server.
fn writeRich(c: *Call, js: *std.json.Stringify, cloud: bool, text: []const u8) !void {
    if (cloud) {
        const doc = try adf.textToAdf(c.alloc, text);
        const v = std.json.parseFromSliceLeaky(Value, c.alloc, doc, .{}) catch return core.fail(c.alloc, "internal error building ADF", .{});
        try js.write(v);
    } else try js.write(text);
}

fn splitList(c: *Call, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, ",");
    while (it.next()) |tok| {
        const t = std.mem.trim(u8, tok, " \t");
        if (t.len == 0) continue;
        if (t.len > 255 or std.mem.indexOfAny(u8, t, " \t\r\n") != null) return core.fail(c.alloc, "invalid label '{s}': labels cannot contain spaces", .{core.clip(t, 40)});
        try out.append(c.alloc, t);
    }
    return out.items;
}

/// Labels from a comma string or a JSON array of strings.
fn labelsArg(c: *Call) !?[]const []const u8 {
    if (c.args != .object) return null;
    const v = c.args.object.get("labels") orelse return null;
    switch (v) {
        .string => |s| return try splitList(c, s),
        .array => |items| {
            var joined: std.ArrayList(u8) = .empty;
            for (items.items) |x| if (x == .string) {
                if (joined.items.len > 0) try joined.append(c.alloc, ',');
                try joined.appendSlice(c.alloc, x.string);
            };
            return try splitList(c, joined.items);
        },
        else => return null,
    }
}

fn maxChars(c: *Call, def: i64) usize {
    return @intCast(c.clamped("max_chars", def, 500, 60000));
}

fn clipNote(a: std.mem.Allocator, s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    const cut = core.clip(s, n);
    return std.fmt.allocPrint(a, "{s}\n...[truncated {d} bytes; raise max_chars]", .{ cut, s.len - cut.len }) catch cut;
}

// ---------------------------------------------------------------------------
// Jira reads
// ---------------------------------------------------------------------------

const default_fields = "summary,status,assignee,priority,issuetype,updated";

fn issueLine(a: std.mem.Allocator, out: *std.ArrayList(u8), issue: Value, extras: []const []const u8) !void {
    const f = core.field(issue, "fields");
    const assignee = core.spath(f, "assignee.displayName");
    try out.print(a, "{s} [{s}] {s}/{s} {s} | {s} | upd {s}", .{
        core.sfield(issue, "key"),
        core.spath(f, "status.name"),
        core.spath(f, "issuetype.name"),
        core.spath(f, "priority.name"),
        core.clip(core.sfield(f, "summary"), 200),
        if (assignee.len > 0) assignee else "unassigned",
        core.clip(core.sfield(f, "updated"), 10),
    });
    for (extras) |e| {
        const rv = renderValue(a, core.field(f, e));
        if (rv.len > 0) try out.print(a, " | {s}={s}", .{ e, rv });
    }
    try out.append(a, '\n');
}

fn jiraSearch(c: *Call) ![]const u8 {
    const jql = try c.req("jql");
    if (jql.len > 4000) return core.fail(c.alloc, "'jql' is too long (max 4000 chars)", .{});
    const limit = c.clamped("limit", 10, 1, 50);
    var extras: []const []const u8 = &.{};
    if (c.opt("fields")) |ef| {
        if (!core.validFieldList(ef)) return core.fail(c.alloc, "invalid 'fields': comma separated field ids (letters, digits, _ - . *)", .{});
        var l: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, ef, ',');
        while (it.next()) |t| try l.append(c.alloc, t);
        extras = l.items;
    }
    const cfg = try c.conf();
    const fields = if (extras.len > 0) c.fmt("{s},{s}", .{ default_fields, c.opt("fields").? }) else default_fields;
    var body: []const u8 = undefined;
    if (cfg.cloud) {
        const o = try J.init(c.alloc);
        try o.js.beginObject();
        try o.js.objectField("jql");
        try o.js.write(jql);
        try o.js.objectField("maxResults");
        try o.js.write(limit);
        try o.js.objectField("fields");
        try o.js.beginArray();
        var it = std.mem.tokenizeScalar(u8, fields, ',');
        while (it.next()) |t| try o.js.write(t);
        try o.js.endArray();
        if (c.opt("next_page_token")) |tok| {
            if (tok.len > 2000) return core.fail(c.alloc, "invalid 'next_page_token'", .{});
            try o.js.objectField("nextPageToken");
            try o.js.write(tok);
        }
        try o.js.endObject();
        body = try c.ok(.POST, "/search/jql", o.text());
    } else {
        const start = c.clamped("start_at", 0, 0, 1000000);
        body = try c.ok(.GET, c.fmt("/search?jql={s}&startAt={d}&maxResults={d}&fields={s}", .{ core.enc(c.alloc, jql), start, limit, core.enc(c.alloc, fields) }), null);
    }
    const v = try c.parse(body);
    var out: std.ArrayList(u8) = .empty;
    const issues = core.arr(core.field(v, "issues"));
    if (issues.len == 0) try out.appendSlice(c.alloc, "no issues found\n");
    for (issues) |is| try issueLine(c.alloc, &out, is, extras);
    if (cfg.cloud) {
        const tok = core.sfield(v, "nextPageToken");
        if (tok.len > 0) try line(c.alloc, &out, "[more results: next_page_token={s}]", .{tok});
    } else {
        const total = core.field(v, "total");
        const start = c.clamped("start_at", 0, 0, 1000000);
        if (total == .integer and start + @as(i64, @intCast(issues.len)) < total.integer)
            try line(c.alloc, &out, "[more results: start_at={d} of {d}]", .{ start + @as(i64, @intCast(issues.len)), total.integer });
    }
    try out.appendSlice(c.alloc, core.UNTRUSTED);
    return out.items;
}

fn jiraGetIssue(c: *Call) ![]const u8 {
    const key = try c.issueKey();
    const a = c.alloc;
    const want_comments = c.clamped("max_comments", 5, 0, 20);
    const cap = maxChars(c, 8000);
    const fields = "summary,status,assignee,reporter,priority,issuetype,labels,description,comment,issuelinks,subtasks,parent,created,updated,duedate,resolution";
    const v = try c.getJson(c.fmt("/issue/{s}?fields={s}", .{ core.enc(a, key), fields }));
    const f = core.field(v, "fields");
    var out: std.ArrayList(u8) = .empty;
    try line(a, &out, "{s}: {s}", .{ core.sfield(v, "key"), core.sfield(f, "summary") });
    try line(a, &out, "Status: {s} | Type: {s} | Priority: {s} | Resolution: {s}", .{ core.spath(f, "status.name"), core.spath(f, "issuetype.name"), core.spath(f, "priority.name"), core.spath(f, "resolution.name") });
    const asg = core.spath(f, "assignee.displayName");
    const rep = core.spath(f, "reporter.displayName");
    try line(a, &out, "Assignee: {s} | Reporter: {s}", .{ if (asg.len > 0) asg else "unassigned", rep });
    try line(a, &out, "Created: {s} | Updated: {s} | Due: {s}", .{ core.clip(core.sfield(f, "created"), 16), core.clip(core.sfield(f, "updated"), 16), core.sfield(f, "duedate") });
    const labels = renderValue(a, core.field(f, "labels"));
    if (labels.len > 0) try line(a, &out, "Labels: {s}", .{labels});
    const parent = core.field(f, "parent");
    if (parent != .null) try line(a, &out, "Parent: {s} {s}", .{ core.sfield(parent, "key"), core.spath(parent, "fields.summary") });
    const desc = richText(a, core.field(f, "description"));
    try out.appendSlice(a, "\nDescription:\n");
    try out.appendSlice(a, if (desc.len > 0) clipNote(a, desc, cap) else "(none)");
    try out.append(a, '\n');
    const subs = core.arr(core.field(f, "subtasks"));
    if (subs.len > 0) {
        try out.appendSlice(a, "\nSubtasks:\n");
        for (subs) |s| try line(a, &out, "- {s} [{s}] {s}", .{ core.sfield(s, "key"), core.spath(s, "fields.status.name"), core.clip(core.spath(s, "fields.summary"), 150) });
    }
    const links = core.arr(core.field(f, "issuelinks"));
    if (links.len > 0) {
        try out.appendSlice(a, "\nLinks:\n");
        for (links) |l| {
            const t = core.field(l, "type");
            const out_i = core.field(l, "outwardIssue");
            const in_i = core.field(l, "inwardIssue");
            const other = if (out_i != .null) out_i else in_i;
            const rel = if (out_i != .null) core.sfield(t, "outward") else core.sfield(t, "inward");
            try line(a, &out, "- {s} {s} [{s}] {s}", .{ rel, core.sfield(other, "key"), core.spath(other, "fields.status.name"), core.clip(core.spath(other, "fields.summary"), 150) });
        }
    }
    const cm = core.field(f, "comment");
    const comments = core.arr(core.field(cm, "comments"));
    if (want_comments > 0 and comments.len > 0) {
        const n: usize = @intCast(want_comments);
        const from = if (comments.len > n) comments.len - n else 0;
        try line(a, &out, "\nComments (last {d} of {d}):", .{ comments.len - from, comments.len });
        for (comments[from..]) |cmt| {
            const body = richText(a, core.field(cmt, "body"));
            try line(a, &out, "- {s} ({s}): {s}", .{ core.spath(cmt, "author.displayName"), core.clip(core.sfield(cmt, "created"), 16), core.clip(body, 1000) });
        }
    }
    try out.appendSlice(a, core.UNTRUSTED);
    return out.items;
}

fn jiraProjects(c: *Call) ![]const u8 {
    const a = c.alloc;
    const cfg = try c.conf();
    const limit = c.clamped("limit", 50, 1, 100);
    const start = c.clamped("start_at", 0, 0, 100000);
    var out: std.ArrayList(u8) = .empty;
    var items: []const Value = &.{};
    var more = false;
    if (cfg.cloud) {
        const q = if (c.opt("query")) |qq| c.fmt("&query={s}", .{core.enc(a, qq)}) else "";
        const v = try c.getJson(c.fmt("/project/search?maxResults={d}&startAt={d}{s}", .{ limit, start, q }));
        items = core.arr(core.field(v, "values"));
        const last = core.field(v, "isLast");
        more = last == .bool and !last.bool;
    } else {
        const v = try c.getJson("/project");
        const all = core.arr(v);
        var kept: std.ArrayList(Value) = .empty;
        for (all) |p| {
            if (c.opt("query")) |qq| {
                if (std.ascii.indexOfIgnoreCase(core.sfield(p, "key"), qq) == null and std.ascii.indexOfIgnoreCase(core.sfield(p, "name"), qq) == null) continue;
            }
            try kept.append(a, p);
        }
        const s: usize = @intCast(start);
        const e = @min(kept.items.len, s + @as(usize, @intCast(limit)));
        items = if (s < kept.items.len) kept.items[s..e] else &.{};
        more = e < kept.items.len;
    }
    for (items) |p| try line(a, &out, "{s}  {s} ({s})", .{ core.sfield(p, "key"), core.sfield(p, "name"), core.sfield(p, "projectTypeKey") });
    if (items.len == 0) try out.appendSlice(a, "no projects found\n");
    if (more) try line(a, &out, "[more results: start_at={d}]", .{start + @as(i64, @intCast(items.len))});
    return out.items;
}

fn jiraTransitions(c: *Call) ![]const u8 {
    const key = try c.issueKey();
    const v = try c.getJson(c.fmt("/issue/{s}/transitions", .{core.enc(c.alloc, key)}));
    var out: std.ArrayList(u8) = .empty;
    for (core.arr(core.field(v, "transitions"))) |t| try line(c.alloc, &out, "{s}: {s} -> {s}", .{ core.sfield(t, "id"), core.sfield(t, "name"), core.spath(t, "to.name") });
    if (out.items.len == 0) try out.appendSlice(c.alloc, "no transitions available\n");
    return out.items;
}

// ---------------------------------------------------------------------------
// Jira writes
// ---------------------------------------------------------------------------

fn assigneeField(c: *Call, js: *std.json.Stringify, cloud: bool, who: []const u8) !void {
    try js.objectField("assignee");
    if (who.len == 0) return js.write(null);
    if (who.len > 128) return core.fail(c.alloc, "invalid 'assignee'", .{});
    try js.beginObject();
    try js.objectField(if (cloud) "accountId" else "name");
    try js.write(who);
    try js.endObject();
}

fn createdResult(c: *Call, body: []const u8) ![]const u8 {
    const v = try c.parse(body);
    return c.fmt("Created {s} (id {s})", .{ core.sfield(v, "key"), core.sfield(v, "id") });
}

fn jiraCreate(c: *Call) ![]const u8 {
    try c.gate("jira_create_issue");
    const project = try c.req("project_key");
    if (!core.validProjectKey(project)) return core.fail(c.alloc, "invalid 'project_key'", .{});
    const summary = try c.req("summary");
    if (summary.len > 255) return core.fail(c.alloc, "'summary' is too long (max 255 chars)", .{});
    const itype = c.opt("issue_type") orelse "Task";
    const cfg = try c.conf();
    const o = try J.init(c.alloc);
    try o.js.beginObject();
    try o.js.objectField("fields");
    try o.js.beginObject();
    try o.js.objectField("project");
    try o.js.beginObject();
    try o.js.objectField("key");
    try o.js.write(project);
    try o.js.endObject();
    try o.js.objectField("issuetype");
    try o.js.beginObject();
    try o.js.objectField("name");
    try o.js.write(itype);
    try o.js.endObject();
    try o.js.objectField("summary");
    try o.js.write(summary);
    if (c.raw("description")) |d| if (d.len > 0) {
        try o.js.objectField("description");
        try writeRich(c, &o.js, cfg.cloud, d);
    };
    if (try labelsArg(c)) |l| {
        try o.js.objectField("labels");
        try o.js.write(l);
    }
    if (c.opt("assignee")) |who| try assigneeField(c, &o.js, cfg.cloud, who);
    try o.js.endObject();
    try o.js.endObject();
    return createdResult(c, try c.ok(.POST, "/issue", o.text()));
}

fn jiraComment(c: *Call) ![]const u8 {
    try c.gate("jira_add_comment");
    const key = try c.issueKey();
    const text = try c.req("body");
    const cfg = try c.conf();
    const o = try J.init(c.alloc);
    try o.js.beginObject();
    try o.js.objectField("body");
    try writeRich(c, &o.js, cfg.cloud, text);
    try o.js.endObject();
    const v = try c.parse(try c.ok(.POST, c.fmt("/issue/{s}/comment", .{core.enc(c.alloc, key)}), o.text()));
    return c.fmt("Comment added to {s} (id {s})", .{ key, core.sfield(v, "id") });
}

fn jiraTransition(c: *Call) ![]const u8 {
    try c.gate("jira_transition_issue");
    const key = try c.issueKey();
    const want = try c.req("transition");
    const cfg = try c.conf();
    var id = want;
    if (!core.allDigits(want, 10)) {
        // resolve a transition name through the available transitions
        const v = try c.getJson(c.fmt("/issue/{s}/transitions", .{core.enc(c.alloc, key)}));
        var found: ?[]const u8 = null;
        for (core.arr(core.field(v, "transitions"))) |t| {
            if (std.ascii.eqlIgnoreCase(core.sfield(t, "name"), want) or std.ascii.eqlIgnoreCase(core.spath(t, "to.name"), want)) {
                found = core.sfield(t, "id");
                break;
            }
        }
        id = found orelse return core.fail(c.alloc, "no available transition named '{s}'; list them with jira_get_transitions", .{core.clip(want, 60)});
    }
    const o = try J.init(c.alloc);
    try o.js.beginObject();
    try o.js.objectField("transition");
    try o.js.beginObject();
    try o.js.objectField("id");
    try o.js.write(id);
    try o.js.endObject();
    if (c.raw("comment")) |cm| if (cm.len > 0) {
        try o.js.objectField("update");
        try o.js.beginObject();
        try o.js.objectField("comment");
        try o.js.beginArray();
        try o.js.beginObject();
        try o.js.objectField("add");
        try o.js.beginObject();
        try o.js.objectField("body");
        try writeRich(c, &o.js, cfg.cloud, cm);
        try o.js.endObject();
        try o.js.endObject();
        try o.js.endArray();
        try o.js.endObject();
    };
    try o.js.endObject();
    _ = try c.ok(.POST, c.fmt("/issue/{s}/transitions", .{core.enc(c.alloc, key)}), o.text());
    return c.fmt("Transitioned {s} with transition {s}", .{ key, id });
}

fn jiraUpdate(c: *Call) ![]const u8 {
    try c.gate("jira_update_issue");
    const key = try c.issueKey();
    const cfg = try c.conf();
    const o = try J.init(c.alloc);
    var n: usize = 0;
    try o.js.beginObject();
    try o.js.objectField("fields");
    try o.js.beginObject();
    if (c.opt("summary")) |s| {
        if (s.len > 255) return core.fail(c.alloc, "'summary' is too long (max 255 chars)", .{});
        try o.js.objectField("summary");
        try o.js.write(s);
        n += 1;
    }
    if (c.raw("description")) |d| {
        try o.js.objectField("description");
        if (std.mem.trim(u8, d, " \t\r\n").len == 0) try o.js.write(null) else try writeRich(c, &o.js, cfg.cloud, d);
        n += 1;
    }
    if (try labelsArg(c)) |l| {
        try o.js.objectField("labels");
        try o.js.write(l);
        n += 1;
    }
    if (c.raw("assignee")) |who| {
        try assigneeField(c, &o.js, cfg.cloud, std.mem.trim(u8, who, " \t"));
        n += 1;
    }
    try o.js.endObject();
    try o.js.endObject();
    if (n == 0) return core.fail(c.alloc, "nothing to update: give at least one of summary, description, labels, assignee", .{});
    _ = try c.ok(.PUT, c.fmt("/issue/{s}", .{core.enc(c.alloc, key)}), o.text());
    return c.fmt("Updated {s} ({d} field(s))", .{ key, n });
}

// ---------------------------------------------------------------------------
// Confluence
// ---------------------------------------------------------------------------

fn pageLine(a: std.mem.Allocator, out: *std.ArrayList(u8), p: Value) !void {
    const when = core.spath(p, "version.when");
    try line(a, out, "{s} [{s}] {s}: {s} (v{d}, {s})", .{
        core.sfield(p, "id"),
        core.sfield(p, "type"),
        core.spath(p, "space.key"),
        core.clip(core.sfield(p, "title"), 200),
        verNum(p),
        core.clip(when, 10),
    });
}

fn verNum(p: Value) i64 {
    const n = core.field(core.field(p, "version"), "number");
    return if (n == .integer) n.integer else 0;
}

fn nextHint(c: *Call, out: *std.ArrayList(u8), v: Value, start: i64, count: usize) !void {
    const nx = core.field(core.field(v, "_links"), "next");
    if (nx == .string) try line(c.alloc, out, "[more results: start={d}]", .{start + @as(i64, @intCast(count))});
}

fn confSearch(c: *Call) ![]const u8 {
    const cql = try c.req("cql");
    if (cql.len > 4000) return core.fail(c.alloc, "'cql' is too long (max 4000 chars)", .{});
    const limit = c.clamped("limit", 10, 1, 50);
    const start = c.clamped("start", 0, 0, 1000000);
    const v = try c.getJson(c.fmt("/content/search?cql={s}&limit={d}&start={d}&expand=space,version", .{ core.enc(c.alloc, cql), limit, start }));
    var out: std.ArrayList(u8) = .empty;
    const res = core.arr(core.field(v, "results"));
    if (res.len == 0) try out.appendSlice(c.alloc, "no results\n");
    for (res) |p| try pageLine(c.alloc, &out, p);
    try nextHint(c, &out, v, start, res.len);
    try out.appendSlice(c.alloc, core.UNTRUSTED);
    return out.items;
}

fn confGetPage(c: *Call) ![]const u8 {
    const id = try c.pageId();
    const cap = maxChars(c, 30000);
    const v = try c.getJson(c.fmt("/content/{s}?expand=body.storage,version,space", .{id}));
    const a = c.alloc;
    var out: std.ArrayList(u8) = .empty;
    try line(a, &out, "{s}  (id {s}, space {s})", .{ core.sfield(v, "title"), core.sfield(v, "id"), core.spath(v, "space.key") });
    try line(a, &out, "Version: {d} (pass as 'version' to confluence_update_page) | Updated: {s} by {s}", .{ verNum(v), core.clip(core.spath(v, "version.when"), 16), core.spath(v, "version.by.displayName") });
    const storage = core.spath(v, "body.storage.value");
    const txt = try adf.storageToText(a, storage);
    try out.appendSlice(a, "\n");
    try out.appendSlice(a, if (txt.len > 0) clipNote(a, txt, cap) else "(empty page)");
    try out.appendSlice(a, core.UNTRUSTED);
    return out.items;
}

fn confChildren(c: *Call) ![]const u8 {
    const id = try c.pageId();
    const limit = c.clamped("limit", 25, 1, 100);
    const start = c.clamped("start", 0, 0, 1000000);
    const v = try c.getJson(c.fmt("/content/{s}/child/page?limit={d}&start={d}&expand=version,space", .{ id, limit, start }));
    var out: std.ArrayList(u8) = .empty;
    const res = core.arr(core.field(v, "results"));
    if (res.len == 0) try out.appendSlice(c.alloc, "no child pages\n");
    for (res) |p| try pageLine(c.alloc, &out, p);
    try nextHint(c, &out, v, start, res.len);
    return out.items;
}

/// Storage XHTML for a write body: plain text converted, or raw when format=storage.
fn storageBody(c: *Call) ![]const u8 {
    const text = c.raw("body") orelse return core.fail(c.alloc, "missing required parameter 'body'", .{});
    if (text.len > 400 * 1024) return core.fail(c.alloc, "'body' is too large (max 400 KiB)", .{});
    if (c.opt("format")) |f| {
        if (std.mem.eql(u8, f, "storage")) return text;
        if (!std.mem.eql(u8, f, "text")) return core.fail(c.alloc, "invalid 'format': text or storage", .{});
    }
    return adf.textToStorage(c.alloc, text);
}

fn writeStorage(o: *J, html: []const u8) !void {
    try o.js.objectField("body");
    try o.js.beginObject();
    try o.js.objectField("storage");
    try o.js.beginObject();
    try o.js.objectField("value");
    try o.js.write(html);
    try o.js.objectField("representation");
    try o.js.write("storage");
    try o.js.endObject();
    try o.js.endObject();
}

fn pageResult(c: *Call, verb: []const u8, body: []const u8) ![]const u8 {
    const v = try c.parse(body);
    const links = core.field(v, "_links");
    return c.fmt("{s} page {s} \"{s}\" (version {d}) {s}{s}", .{ verb, core.sfield(v, "id"), core.clip(core.sfield(v, "title"), 200), verNum(v), core.sfield(links, "base"), core.sfield(links, "webui") });
}

fn confCreate(c: *Call) ![]const u8 {
    try c.gate("confluence_create_page");
    const space = try c.req("space_key");
    if (!core.validSpaceKey(space)) return core.fail(c.alloc, "invalid 'space_key'", .{});
    const title = try c.req("title");
    if (title.len > 255) return core.fail(c.alloc, "'title' is too long (max 255 chars)", .{});
    const html = try storageBody(c);
    const o = try J.init(c.alloc);
    try o.js.beginObject();
    try o.js.objectField("type");
    try o.js.write("page");
    try o.js.objectField("title");
    try o.js.write(title);
    try o.js.objectField("space");
    try o.js.beginObject();
    try o.js.objectField("key");
    try o.js.write(space);
    try o.js.endObject();
    if (c.opt("parent_id")) |p| {
        if (!core.allDigits(p, 20)) return core.fail(c.alloc, "invalid 'parent_id': expected the numeric page id", .{});
        try o.js.objectField("ancestors");
        try o.js.beginArray();
        try o.js.beginObject();
        try o.js.objectField("id");
        try o.js.write(p);
        try o.js.endObject();
        try o.js.endArray();
    }
    try writeStorage(o, html);
    try o.js.endObject();
    return pageResult(c, "Created", try c.ok(.POST, "/content", o.text()));
}

fn confUpdate(c: *Call) ![]const u8 {
    try c.gate("confluence_update_page");
    const id = try c.pageId();
    const title = try c.req("title");
    if (title.len > 255) return core.fail(c.alloc, "'title' is too long (max 255 chars)", .{});
    const cur = c.int("version") orelse return core.fail(c.alloc, "missing required parameter 'version' (the current version from confluence_get_page)", .{});
    if (cur < 1 or cur > 1000000) return core.fail(c.alloc, "invalid 'version'", .{});
    const html = try storageBody(c);
    const o = try J.init(c.alloc);
    try o.js.beginObject();
    try o.js.objectField("id");
    try o.js.write(id);
    try o.js.objectField("type");
    try o.js.write("page");
    try o.js.objectField("title");
    try o.js.write(title);
    try o.js.objectField("version");
    try o.js.beginObject();
    try o.js.objectField("number");
    try o.js.write(cur + 1);
    if (c.opt("message")) |m| {
        try o.js.objectField("message");
        try o.js.write(core.clip(m, 500));
    }
    try o.js.endObject();
    try writeStorage(o, html);
    try o.js.endObject();
    return pageResult(c, "Updated", try c.ok(.PUT, c.fmt("/content/{s}", .{id}), o.text()));
}

// ---------------------------------------------------------------------------
// Tool tables
// ---------------------------------------------------------------------------

const KEY = "\"issue_key\":{\"type\":\"string\",\"description\":\"e.g. PROJ-123\"}";
const PAGE = "\"page_id\":{\"type\":\"string\",\"description\":\"numeric page id\"}";
const MC = "\"max_chars\":{\"type\":\"number\"}";
const JL = "\"labels\":{\"type\":\"string\",\"description\":\"comma list\"}";

pub const jira_tools = [_]mcp.ToolDef{
    T("jira_search", "Search issues by JQL. Cloud pages with next_page_token, Server/DC with start_at; fields adds extra field ids.", S("\"jql\":{\"type\":\"string\"},\"fields\":{\"type\":\"string\",\"description\":\"extra field ids, comma list\"},\"limit\":{\"type\":\"number\",\"description\":\"1-50, default 10\"},\"next_page_token\":{\"type\":\"string\"},\"start_at\":{\"type\":\"number\"}", "\"jql\""), jiraSearch, .jira, .ro),
    T("jira_get_issue", "Get an issue: status, people, description as text, links, subtasks, recent comments.", S(KEY ++ ",\"max_comments\":{\"type\":\"number\"}," ++ MC, "\"issue_key\""), jiraGetIssue, .jira, .ro),
    T("jira_get_all_projects", "List visible projects.", S("\"query\":{\"type\":\"string\"},\"limit\":{\"type\":\"number\"},\"start_at\":{\"type\":\"number\"}", ""), jiraProjects, .jira, .ro),
    T("jira_get_transitions", "List the transitions available for an issue.", S(KEY, "\"issue_key\""), jiraTransitions, .jira, .ro),
    T("jira_create_issue", "Create an issue. Needs ZMCP_ATLASSIAN_ALLOW_WRITE=1.", S("\"project_key\":{\"type\":\"string\"},\"summary\":{\"type\":\"string\"},\"issue_type\":{\"type\":\"string\",\"description\":\"default Task\"},\"description\":{\"type\":\"string\",\"description\":\"plain text; # headings, - bullets, ``` code\"}," ++ JL ++ ",\"assignee\":{\"type\":\"string\",\"description\":\"accountId (Cloud) or username\"}", "\"project_key\",\"summary\""), jiraCreate, .jira, .add),
    T("jira_add_comment", "Comment on an issue. Needs ZMCP_ATLASSIAN_ALLOW_WRITE=1.", S(KEY ++ ",\"body\":{\"type\":\"string\"}", "\"issue_key\",\"body\""), jiraComment, .jira, .add),
    T("jira_transition_issue", "Move an issue through a transition (id or name). Needs ZMCP_ATLASSIAN_ALLOW_WRITE=1.", S(KEY ++ ",\"transition\":{\"type\":\"string\",\"description\":\"id or name\"},\"comment\":{\"type\":\"string\"}", "\"issue_key\",\"transition\""), jiraTransition, .jira, .add),
    T("jira_update_issue", "Overwrite summary, description, labels or assignee (empty assignee unassigns). Needs ZMCP_ATLASSIAN_ALLOW_WRITE=1.", S(KEY ++ ",\"summary\":{\"type\":\"string\"},\"description\":{\"type\":\"string\"}," ++ JL ++ ",\"assignee\":{\"type\":\"string\"}", "\"issue_key\""), jiraUpdate, .jira, .destructive),
};

pub const confluence_tools = [_]mcp.ToolDef{
    T("confluence_search", "Search content by CQL.", S("\"cql\":{\"type\":\"string\"},\"limit\":{\"type\":\"number\",\"description\":\"1-50, default 10\"},\"start\":{\"type\":\"number\"}", "\"cql\""), confSearch, .confluence, .ro),
    T("confluence_get_page", "Get a page body as compact markdown-like text, with its version number.", S(PAGE ++ "," ++ MC, "\"page_id\""), confGetPage, .confluence, .ro),
    T("confluence_get_page_children", "List the child pages of a page.", S(PAGE ++ ",\"limit\":{\"type\":\"number\"},\"start\":{\"type\":\"number\"}", "\"page_id\""), confChildren, .confluence, .ro),
    T("confluence_create_page", "Create a page (body plain text; # headings, - bullets, ``` code; or format=storage). Needs ZMCP_ATLASSIAN_ALLOW_WRITE=1.", S("\"space_key\":{\"type\":\"string\"},\"title\":{\"type\":\"string\"},\"body\":{\"type\":\"string\"},\"parent_id\":{\"type\":\"string\"},\"format\":{\"type\":\"string\",\"description\":\"text (default) or storage\"}", "\"space_key\",\"title\",\"body\""), confCreate, .confluence, .add),
    T("confluence_update_page", "Replace a page's title and body. version is the current version from confluence_get_page. Needs ZMCP_ATLASSIAN_ALLOW_WRITE=1.", S(PAGE ++ ",\"title\":{\"type\":\"string\"},\"body\":{\"type\":\"string\"},\"version\":{\"type\":\"number\",\"description\":\"current version\"},\"message\":{\"type\":\"string\"},\"format\":{\"type\":\"string\",\"description\":\"text (default) or storage\"}", "\"page_id\",\"title\",\"body\",\"version\""), confUpdate, .confluence, .destructive),
};

pub const all_tools = jira_tools ++ confluence_tools;

/// The tools to expose given the current environment: a product's tools are
/// listed only when it is configured.
pub fn activeTools(alloc: std.mem.Allocator) ![]const mcp.ToolDef {
    var out: std.ArrayList(mcp.ToolDef) = .empty;
    if (core.configured(.jira)) try out.appendSlice(alloc, &jira_tools);
    if (core.configured(.confluence)) try out.appendSlice(alloc, &confluence_tools);
    return out.toOwnedSlice(alloc);
}

pub fn main(init: std.process.Init) !void {
    core.initEnv(init.environ_map);
    const tools = try activeTools(init.gpa);
    defer init.gpa.free(tools);
    if (tools.len == 0) std.debug.print("{s}: no product configured; set JIRA_URL and/or CONFLUENCE_URL with credentials\n", .{server_name});
    try mcp.run(init.gpa, init.io, .{ .name = server_name, .version = server_version }, tools);
}

test {
    _ = adf;
    _ = @import("tests.zig");
}
