//! zmcp-gitlab: small pure-Zig GitLab MCP server (REST v4).
//!
//! Auth: GITLAB_TOKEN (or GITLAB_PERSONAL_ACCESS_TOKEN), sent as the
//!   PRIVATE-TOKEN header. Host: GITLAB_URL (default https://gitlab.com;
//!   https, or http for loopback only); the API base is <url>/api/v4.
//! Safety: write tools need ZMCP_GITLAB_ALLOW_WRITE=1; gitlab_merge_mr also
//!   needs ZMCP_GITLAB_ALLOW_DESTRUCTIVE=1. Redirects are never followed.
//!
//! Tools (names are this server's own; zereight/gitlab-mcp uses unprefixed
//! equivalents such as get_issue, list_merge_requests, get_pipeline_job_output):
//!   read-only: gitlab_get_project, gitlab_list_issues, gitlab_get_issue,
//!     gitlab_list_merge_requests, gitlab_get_merge_request, gitlab_get_mr_diffs,
//!     gitlab_list_pipelines, gitlab_get_pipeline_jobs, gitlab_get_job_log,
//!     gitlab_get_file, gitlab_search
//!   write: gitlab_create_issue, gitlab_add_note, gitlab_create_merge_request
//!   destructive: gitlab_merge_mr

const std = @import("std");
const mcp = @import("mcp");
const core = @import("core.zig");
const genv = @import("env.zig");

const Call = core.Call;
const T = core.T;
const S = core.S;

pub const server_name = "zmcp-gitlab";
pub const server_version = "0.1.0";

const issue_spec = "iid,title~200,state,labels,author.username>author,assignees[].username>assignees,milestone.title>milestone,created_at,updated_at,web_url";
const mr_spec = "iid,title~200,state,draft,source_branch,target_branch,author.username>author,labels,detailed_merge_status>merge_status,created_at,updated_at,web_url";
const state_issue = [_][]const u8{ "opened", "closed", "all" };
const state_mr = [_][]const u8{ "opened", "closed", "merged", "locked", "all" };

fn getProject(c: *Call) ![]const u8 {
    const p = try c.project();
    const v = try c.get(c.path("/projects/{s}", .{p}));
    return c.obj(v, "id,path_with_namespace,name,description~500,visibility,default_branch,archived,star_count,forks_count,open_issues_count,created_at,last_activity_at,namespace.full_path>namespace,topics,web_url");
}

fn listFilters(c: *Call, qq: *core.Q, state_allowed: []const []const u8) !void {
    qq.s("state", try c.oneOf("state", state_allowed));
    qq.s("labels", try c.text("labels", 500));
    qq.s("search", try c.text("search", 500));
    qq.s("author_username", try c.text("author_username", 100));
    qq.s("assignee_username", try c.text("assignee_username", 100));
}

fn listIssues(c: *Call) ![]const u8 {
    const p = try c.project();
    var qq = c.pq();
    try listFilters(c, &qq, &state_issue);
    const v = try c.get(c.path("/projects/{s}/issues{s}", .{ p, qq.done() }));
    return c.list(v, issue_spec);
}

/// Append non-system notes of `v` (a notes array) as a "notes" field.
fn writeNotes(c: *Call, o: *core.Out, v: std.json.Value) !void {
    if (v != .array) return;
    try o.js.objectField("notes");
    try o.js.beginArray();
    for (v.array.items) |n| {
        if (n == .object) if (n.object.get("system")) |sy| if (sy == .bool and sy.bool) continue;
        try core.writeSpec(c, &o.js, n, "id,author.username>author,body~B,created_at");
    }
    try o.js.endArray();
}

fn withNotes(c: *Call, target: []const u8, base: std.json.Value, spec: []const u8) ![]const u8 {
    const want = c.boolean("notes") orelse true;
    const o = try core.Out.init(c.alloc);
    try o.js.beginObject();
    try core.writeFields(c, &o.js, base, spec);
    if (want) {
        const n = c.clamped("notes_limit", 20, 1, 100);
        var qq = c.q();
        qq.i("per_page", n);
        qq.s("sort", "asc");
        qq.s("order_by", "created_at");
        const nv = try c.get(c.path("{s}/notes{s}", .{ target, qq.done() }));
        try writeNotes(c, o, nv);
        if (c.last.next_page.len > 0) {
            try o.js.objectField("more_notes");
            try o.js.write(true);
        }
    }
    try o.js.endObject();
    return o.text();
}

fn getIssue(c: *Call) ![]const u8 {
    const p = try c.project();
    const iid = try c.reqId("iid");
    _ = c.paging();
    const target = c.path("/projects/{s}/issues/{d}", .{ p, iid });
    const v = try c.get(target);
    return withNotes(c, target, v, issue_spec ++ ",description~B,confidential,due_date,time_stats.human_time_estimate>estimate,closed_at");
}

fn listMrs(c: *Call) ![]const u8 {
    const p = try c.project();
    var qq = c.pq();
    try listFilters(c, &qq, &state_mr);
    qq.s("source_branch", try c.refArg("source_branch"));
    qq.s("target_branch", try c.refArg("target_branch"));
    const v = try c.get(c.path("/projects/{s}/merge_requests{s}", .{ p, qq.done() }));
    return c.list(v, mr_spec);
}

/// Count '+'/'-' lines of a unified diff hunk text.
pub fn countLines(diff: []const u8) struct { add: usize, del: usize } {
    var add: usize = 0;
    var del: usize = 0;
    var it = std.mem.splitScalar(u8, diff, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        if (l[0] == '+') add += 1 else if (l[0] == '-') del += 1;
    }
    return .{ .add = add, .del = del };
}

fn getMr(c: *Call) ![]const u8 {
    const p = try c.project();
    const iid = try c.reqId("iid");
    _ = c.paging();
    const target = c.path("/projects/{s}/merge_requests/{d}", .{ p, iid });
    const mr = try c.get(target);
    const o = try core.Out.init(c.alloc);
    try o.js.beginObject();
    try core.writeFields(c, &o.js, mr, mr_spec ++ ",description~B,sha,changes_count,has_conflicts,head_pipeline.status>pipeline_status,head_pipeline.id>pipeline_id,merged_at,closed_at,merge_commit_sha");

    if (c.boolean("stat") orelse true) stat: {
        // Best effort: first 100 files of the diff list. Failure just skips the stat.
        const dv = c.get(c.path("{s}/diffs?per_page=100", .{target})) catch break :stat;
        if (dv != .array) break :stat;
        const partial = c.last.next_page.len > 0;
        var adds: usize = 0;
        var dels: usize = 0;
        try o.js.objectField("files");
        try o.js.beginArray();
        for (dv.array.items) |f| {
            if (f != .object) continue;
            const np = f.object.get("new_path") orelse continue;
            if (np != .string) continue;
            var a: usize = 0;
            var d: usize = 0;
            if (f.object.get("diff")) |df| if (df == .string) {
                const cl = countLines(df.string);
                a = cl.add;
                d = cl.del;
            };
            adds += a;
            dels += d;
            try o.js.write(try std.fmt.allocPrint(c.alloc, "{s} +{d} -{d}", .{ np.string, a, d }));
        }
        try o.js.endArray();
        try o.js.objectField("additions");
        try o.js.write(adds);
        try o.js.objectField("deletions");
        try o.js.write(dels);
        if (partial) {
            try o.js.objectField("stat_partial");
            try o.js.write(true);
        }
    }
    if (c.boolean("notes") orelse false) {
        const n = c.clamped("notes_limit", 20, 1, 100);
        var qq = c.q();
        qq.i("per_page", n);
        qq.s("sort", "asc");
        qq.s("order_by", "created_at");
        const nv = try c.get(c.path("{s}/notes{s}", .{ target, qq.done() }));
        try writeNotes(c, o, nv);
    }
    try o.js.endObject();
    return o.text();
}

fn getMrDiffs(c: *Call) ![]const u8 {
    const p = try c.project();
    const iid = try c.reqId("iid");
    var qq = c.q();
    qq.i("per_page", c.clamped("per_page", 10, 1, 50));
    qq.i("page", c.clamped("page", 1, 1, 100000));
    const filter = try c.text("path", 1024);
    _ = c.paging();
    const per_file: usize = @intCast(c.clamped("max_chars", 6000, 0, 60000));
    const v = try c.get(c.path("/projects/{s}/merge_requests/{d}/diffs{s}", .{ p, iid, qq.done() }));
    var out: std.ArrayList(u8) = .empty;
    var shown: usize = 0;
    if (v == .array) for (v.array.items) |f| {
        if (f != .object) continue;
        const np = strField(f, "new_path");
        const op = strField(f, "old_path");
        if (filter) |fl| if (!std.mem.eql(u8, fl, np) and !std.mem.eql(u8, fl, op)) continue;
        shown += 1;
        const status: []const u8 = if (boolField(f, "new_file")) "added" else if (boolField(f, "deleted_file")) "deleted" else if (boolField(f, "renamed_file")) "renamed" else "modified";
        try out.print(c.alloc, "## {s} [{s}]", .{ np, status });
        if (boolField(f, "renamed_file")) try out.print(c.alloc, " from {s}", .{op});
        try out.append(c.alloc, '\n');
        const d = strField(f, "diff");
        if (d.len == 0) {
            try out.appendSlice(c.alloc, "(no textual diff: binary, too large or collapsed)\n");
        } else {
            try out.appendSlice(c.alloc, core.trunc(c.alloc, d, per_file));
            if (d[d.len - 1] != '\n') try out.append(c.alloc, '\n');
        }
    };
    if (shown == 0) try out.appendSlice(c.alloc, "(no files on this page)");
    const body = c.withHint(out.items);
    return std.mem.concat(c.alloc, u8, &.{ body, core.UNTRUSTED });
}

fn strField(v: std.json.Value, k: []const u8) []const u8 {
    if (v != .object) return "";
    const x = v.object.get(k) orelse return "";
    return if (x == .string) x.string else "";
}
fn boolField(v: std.json.Value, k: []const u8) bool {
    if (v != .object) return false;
    const x = v.object.get(k) orelse return false;
    return x == .bool and x.bool;
}

fn listPipelines(c: *Call) ![]const u8 {
    const p = try c.project();
    var qq = c.pq();
    qq.s("ref", try c.refArg("ref"));
    qq.s("status", try c.oneOf("status", &.{ "created", "waiting_for_resource", "preparing", "pending", "running", "success", "failed", "canceled", "skipped", "manual", "scheduled" }));
    qq.s("source", try c.text("source", 50));
    const v = try c.get(c.path("/projects/{s}/pipelines{s}", .{ p, qq.done() }));
    return c.list(v, "id,iid,status,source,ref,sha,created_at,updated_at,web_url");
}

fn getPipelineJobs(c: *Call) ![]const u8 {
    const p = try c.project();
    const pid = try c.reqId("pipeline_id");
    var qq = c.pq();
    qq.s("scope%5B%5D", try c.oneOf("scope", &.{ "created", "pending", "running", "failed", "success", "canceled", "skipped", "manual" }));
    const v = try c.get(c.path("/projects/{s}/pipelines/{d}/jobs{s}", .{ p, pid, qq.done() }));
    return c.list(v, "id,name,stage,status,allow_failure,failure_reason,duration,ref,runner.description>runner,web_url");
}

/// Remove ANSI escapes, turn CR into newlines and drop CI section markers.
pub fn cleanLog(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const ch = raw[i];
        if (ch == 0x1b and i + 1 < raw.len and raw[i + 1] == '[') {
            i += 2;
            while (i < raw.len and !(raw[i] >= 0x40 and raw[i] <= 0x7e)) i += 1;
            i += 1;
            continue;
        }
        if (ch == '\r') {
            if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
            try out.append(alloc, '\n');
            i += 1;
            continue;
        }
        try out.append(alloc, ch);
        i += 1;
    }
    var res: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, out.items, '\n');
    var first = true;
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, "section_start:") or std.mem.startsWith(u8, l, "section_end:")) continue;
        if (l.len == 0 and it.peek() == null) break;
        if (!first) try res.append(alloc, '\n');
        first = false;
        try res.appendSlice(alloc, l);
    }
    return std.mem.trimEnd(u8, res.items, "\n");
}

/// Last `n` lines of `s`, then at most `cap` trailing bytes (on a line start when possible).
pub fn tailLines(s_in: []const u8, n: usize, cap: usize) struct { text: []const u8, total: usize } {
    const s = std.mem.trimEnd(u8, s_in, "\n");
    var total: usize = 0;
    for (s) |ch| if (ch == '\n') {
        total += 1;
    };
    if (s.len > 0) total += 1;
    var start: usize = s.len;
    var seen: usize = 0;
    while (start > 0) {
        if (s[start - 1] == '\n') {
            seen += 1;
            if (seen == n) break;
        }
        start -= 1;
    }
    var t = s[start..];
    if (t.len > cap) {
        t = t[t.len - cap ..];
        if (std.mem.indexOfScalar(u8, t, '\n')) |nl| if (nl + 1 < t.len) {
            t = t[nl + 1 ..];
        };
    }
    return .{ .text = t, .total = total };
}

fn getJobLog(c: *Call) ![]const u8 {
    const p = try c.project();
    const jid = try c.reqId("job_id");
    const n: usize = @intCast(c.clamped("tail", 200, 1, 2000));
    const raw = try c.ok(.GET, c.path("/projects/{s}/jobs/{d}/trace", .{ p, jid }), null);
    const clean = try cleanLog(c.alloc, raw);
    const t = tailLines(clean, n, core.MAX_OUT - 1024);
    const shown_lines = std.mem.count(u8, t.text, "\n") + 1;
    const head = try std.fmt.allocPrint(c.alloc, "[job {d} log: last {d} of {d} lines{s}]\n", .{ jid, @min(shown_lines, t.total), t.total, if (t.text.len < clean.len) "; earlier output omitted, raise tail to see more" else "" });
    return std.mem.concat(c.alloc, u8, &.{ head, t.text, core.UNTRUSTED });
}

fn getFile(c: *Call) ![]const u8 {
    const p = try c.project();
    const fp = try c.req("path");
    if (!core.validPath(fp)) return core.fail(c.alloc, "invalid 'path': repository-relative path without '..' or leading '/'", .{});
    const max: usize = @intCast(c.clamped("max_bytes", 48 * 1024, 1, 56 * 1024));
    var ref = try c.refArg("ref");
    if (ref == null) {
        const pv = try c.get(c.path("/projects/{s}", .{p}));
        const d = strField(pv, "default_branch");
        if (d.len == 0 or !core.validRef(d)) return core.fail(c.alloc, "project has no default branch; pass 'ref'", .{});
        ref = d;
    }
    const v = try c.get(c.path("/projects/{s}/repository/files/{s}?ref={s}", .{ p, core.enc(c.alloc, fp), core.enc(c.alloc, ref.?) }));
    const enc_name = strField(v, "encoding");
    if (!std.mem.eql(u8, enc_name, "base64")) return core.fail(c.alloc, "unexpected file encoding '{s}'", .{enc_name});
    var clean: std.ArrayList(u8) = .empty;
    for (strField(v, "content")) |ch| if (ch != '\n' and ch != '\r' and ch != ' ') try clean.append(c.alloc, ch);
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(clean.items) catch return core.fail(c.alloc, "file content is not valid base64", .{});
    const buf = try c.alloc.alloc(u8, n);
    dec.decode(buf, clean.items) catch return core.fail(c.alloc, "file content is not valid base64", .{});
    const probe = buf[0..@min(buf.len, 8000)];
    const header = try std.fmt.allocPrint(c.alloc, "{s} @ {s} ({d} bytes)\n", .{ fp, ref.?, buf.len });
    if (std.mem.indexOfScalar(u8, probe, 0) != null) return std.mem.concat(c.alloc, u8, &.{ header, "(binary file; content not shown)" });
    var t = buf;
    var note: []const u8 = "";
    if (t.len > max) {
        var cut = max;
        while (cut > 0 and (t[cut] & 0xC0) == 0x80) cut -= 1;
        note = try std.fmt.allocPrint(c.alloc, "\n...[truncated: showing {d} of {d} bytes; raise max_bytes (max 57344)]", .{ cut, t.len });
        t = t[0..cut];
    }
    return std.mem.concat(c.alloc, u8, &.{ header, t, note, core.UNTRUSTED });
}

fn search(c: *Call) ![]const u8 {
    const scope = (try c.oneOf("scope", &.{ "projects", "issues", "merge_requests", "blobs" })) orelse return core.fail(c.alloc, "missing required parameter 'scope' (projects|issues|merge_requests|blobs)", .{});
    const term = try c.reqText("search", 500);
    var qq = c.pq();
    qq.s("scope", scope);
    qq.s("search", term);
    const target = if (c.args == .object and c.args.object.contains("project"))
        c.path("/projects/{s}/search{s}", .{ try c.project(), qq.done() })
    else
        c.path("/search{s}", .{qq.done()});
    const v = try c.get(target);
    const spec = if (std.mem.eql(u8, scope, "projects"))
        "id,path_with_namespace,description~200,web_url"
    else if (std.mem.eql(u8, scope, "blobs"))
        "project_id,path,ref,startline,data~B"
    else
        "iid,project_id,title~200,state,web_url";
    return c.list(v, spec);
}

// --- writes ----------------------------------------------------------------

fn createIssue(c: *Call) ![]const u8 {
    try c.gate(.write, "gitlab_create_issue");
    const p = try c.project();
    const title = try c.reqText("title", 1024);
    const o = try core.Out.init(c.alloc);
    try o.js.beginObject();
    try o.js.objectField("title");
    try o.js.write(title);
    if (try c.text("description", 60000)) |d| {
        try o.js.objectField("description");
        try o.js.write(d);
    }
    if (try c.text("labels", 500)) |l| {
        try o.js.objectField("labels");
        try o.js.write(l);
    }
    if (c.boolean("confidential")) |b| {
        try o.js.objectField("confidential");
        try o.js.write(b);
    }
    try o.js.endObject();
    const v = c.parse(try c.ok(.POST, c.path("/projects/{s}/issues", .{p}), o.text())) catch return core.fail(c.alloc, "unexpected response", .{});
    return c.obj(v, "iid,id,title~200,state,web_url");
}

fn addNote(c: *Call) ![]const u8 {
    try c.gate(.write, "gitlab_add_note");
    const p = try c.project();
    const target = (try c.oneOf("target", &.{ "issue", "merge_request" })) orelse return core.fail(c.alloc, "missing required parameter 'target' (issue|merge_request)", .{});
    const iid = try c.reqId("iid");
    const body = try c.reqText("body", 60000);
    const o = try core.Out.init(c.alloc);
    try o.js.beginObject();
    try o.js.objectField("body");
    try o.js.write(body);
    try o.js.endObject();
    const seg = if (std.mem.eql(u8, target, "issue")) "issues" else "merge_requests";
    const v = try c.parse(try c.ok(.POST, c.path("/projects/{s}/{s}/{d}/notes", .{ p, seg, iid }), o.text()));
    return c.obj(v, "id,author.username>author,created_at,noteable_type");
}

fn createMr(c: *Call) ![]const u8 {
    try c.gate(.write, "gitlab_create_merge_request");
    const p = try c.project();
    const src = try c.reqRef("source_branch");
    const dst = try c.reqRef("target_branch");
    const title = try c.reqText("title", 1024);
    const o = try core.Out.init(c.alloc);
    try o.js.beginObject();
    try o.js.objectField("source_branch");
    try o.js.write(src);
    try o.js.objectField("target_branch");
    try o.js.write(dst);
    try o.js.objectField("title");
    try o.js.write(title);
    if (try c.text("description", 60000)) |d| {
        try o.js.objectField("description");
        try o.js.write(d);
    }
    if (try c.text("labels", 500)) |l| {
        try o.js.objectField("labels");
        try o.js.write(l);
    }
    if (c.boolean("remove_source_branch")) |b| {
        try o.js.objectField("remove_source_branch");
        try o.js.write(b);
    }
    if (c.boolean("squash")) |b| {
        try o.js.objectField("squash");
        try o.js.write(b);
    }
    try o.js.endObject();
    const v = try c.parse(try c.ok(.POST, c.path("/projects/{s}/merge_requests", .{p}), o.text()));
    return c.obj(v, "iid,id,title~200,state,source_branch,target_branch,detailed_merge_status>merge_status,web_url");
}

fn mergeMr(c: *Call) ![]const u8 {
    try c.gate(.destructive, "gitlab_merge_mr");
    const p = try c.project();
    const iid = try c.reqId("iid");
    const o = try core.Out.init(c.alloc);
    try o.js.beginObject();
    if (c.opt("sha")) |s| {
        if (s.len < 4 or s.len > 64) return core.fail(c.alloc, "invalid 'sha': expected a hex commit SHA", .{});
        for (s) |ch| if (!std.ascii.isHex(ch)) return core.fail(c.alloc, "invalid 'sha': expected a hex commit SHA", .{});
        try o.js.objectField("sha");
        try o.js.write(s);
    }
    if (c.boolean("squash")) |b| {
        try o.js.objectField("squash");
        try o.js.write(b);
    }
    if (c.boolean("remove_source_branch")) |b| {
        try o.js.objectField("should_remove_source_branch");
        try o.js.write(b);
    }
    if (c.boolean("when_pipeline_succeeds")) |b| {
        try o.js.objectField("merge_when_pipeline_succeeds");
        try o.js.write(b);
    }
    try o.js.endObject();
    const v = try c.parse(try c.ok(.PUT, c.path("/projects/{s}/merge_requests/{d}/merge", .{ p, iid }), o.text()));
    return c.obj(v, "iid,state,merged_at,merge_commit_sha,merge_when_pipeline_succeeds>auto_merge,web_url");
}

// ---------------------------------------------------------------------------
// Tool table
// ---------------------------------------------------------------------------

const P = core.PROJ;
const PG = core.PG;
const FILT = "\"state\":{\"type\":\"string\"},\"labels\":{\"type\":\"string\",\"description\":\"comma list\"},\"search\":{\"type\":\"string\"},\"author_username\":{\"type\":\"string\"},\"assignee_username\":{\"type\":\"string\"}";
const IID = "\"iid\":{\"type\":\"number\"}";
const NOTES = "\"notes\":{\"type\":\"boolean\",\"description\":\"include comments\"},\"notes_limit\":{\"type\":\"number\"},\"max_chars\":{\"type\":\"number\"}";

pub const tools = [_]mcp.ToolDef{
    T("gitlab_get_project", "Get a project's metadata.", S(P, "\"project\""), getProject, .ro),
    T("gitlab_list_issues", "List project issues (state opened|closed|all).", S(P ++ "," ++ FILT ++ "," ++ PG ++ ",\"max_chars\":{\"type\":\"number\"}", "\"project\""), listIssues, .ro),
    T("gitlab_get_issue", "Get an issue with its comments.", S(P ++ "," ++ IID ++ "," ++ NOTES, "\"project\",\"iid\""), getIssue, .ro),
    T("gitlab_list_merge_requests", "List merge requests (state opened|closed|merged|all).", S(P ++ "," ++ FILT ++ ",\"source_branch\":{\"type\":\"string\"},\"target_branch\":{\"type\":\"string\"}," ++ PG, "\"project\""), listMrs, .ro),
    T("gitlab_get_merge_request", "Get a merge request with per-file diff stat (diffs via gitlab_get_mr_diffs).", S(P ++ "," ++ IID ++ ",\"stat\":{\"type\":\"boolean\"}," ++ NOTES, "\"project\",\"iid\""), getMr, .ro),
    T("gitlab_get_mr_diffs", "Get merge request diffs, paged and size-capped.", S(P ++ "," ++ IID ++ ",\"path\":{\"type\":\"string\",\"description\":\"only this file\"}," ++ PG ++ ",\"max_chars\":{\"type\":\"number\",\"description\":\"per file, default 6000\"}", "\"project\",\"iid\""), getMrDiffs, .ro),
    T("gitlab_list_pipelines", "List pipelines, newest first.", S(P ++ ",\"ref\":{\"type\":\"string\"},\"status\":{\"type\":\"string\"},\"source\":{\"type\":\"string\"}," ++ PG, "\"project\""), listPipelines, .ro),
    T("gitlab_get_pipeline_jobs", "List the jobs of a pipeline.", S(P ++ ",\"pipeline_id\":{\"type\":\"number\"},\"scope\":{\"type\":\"string\",\"description\":\"job status filter\"}," ++ PG, "\"project\",\"pipeline_id\""), getPipelineJobs, .ro),
    T("gitlab_get_job_log", "Tail of a job log (ANSI stripped, capped).", S(P ++ ",\"job_id\":{\"type\":\"number\"},\"tail\":{\"type\":\"number\",\"description\":\"lines, default 200, max 2000\"}", "\"project\",\"job_id\""), getJobLog, .ro),
    T("gitlab_get_file", "Read a repository file at a ref (default branch if omitted).", S(P ++ ",\"path\":{\"type\":\"string\"},\"ref\":{\"type\":\"string\"},\"max_bytes\":{\"type\":\"number\"}", "\"project\",\"path\""), getFile, .ro),
    T("gitlab_search", "Search projects, issues, merge requests or code (blobs); optionally within one project.", S("\"scope\":{\"type\":\"string\",\"description\":\"projects|issues|merge_requests|blobs\"},\"search\":{\"type\":\"string\"}," ++ P ++ "," ++ PG ++ ",\"max_chars\":{\"type\":\"number\"}", "\"scope\",\"search\""), search, .ro),
    T("gitlab_create_issue", "Create an issue. Needs ZMCP_GITLAB_ALLOW_WRITE=1.", S(P ++ ",\"title\":{\"type\":\"string\"},\"description\":{\"type\":\"string\"},\"labels\":{\"type\":\"string\",\"description\":\"comma list\"},\"confidential\":{\"type\":\"boolean\"}", "\"project\",\"title\""), createIssue, .add),
    T("gitlab_add_note", "Comment on an issue or merge request. Needs ZMCP_GITLAB_ALLOW_WRITE=1.", S(P ++ ",\"target\":{\"type\":\"string\",\"description\":\"issue|merge_request\"}," ++ IID ++ ",\"body\":{\"type\":\"string\"}", "\"project\",\"target\",\"iid\",\"body\""), addNote, .add),
    T("gitlab_create_merge_request", "Open a merge request. Needs ZMCP_GITLAB_ALLOW_WRITE=1.", S(P ++ ",\"source_branch\":{\"type\":\"string\"},\"target_branch\":{\"type\":\"string\"},\"title\":{\"type\":\"string\"},\"description\":{\"type\":\"string\"},\"labels\":{\"type\":\"string\"},\"remove_source_branch\":{\"type\":\"boolean\"},\"squash\":{\"type\":\"boolean\"}", "\"project\",\"source_branch\",\"target_branch\",\"title\""), createMr, .add),
    T("gitlab_merge_mr", "Merge a merge request (irreversible). Needs ZMCP_GITLAB_ALLOW_WRITE=1 and ZMCP_GITLAB_ALLOW_DESTRUCTIVE=1.", S(P ++ "," ++ IID ++ ",\"sha\":{\"type\":\"string\",\"description\":\"merge only if head matches\"},\"squash\":{\"type\":\"boolean\"},\"remove_source_branch\":{\"type\":\"boolean\"},\"when_pipeline_succeeds\":{\"type\":\"boolean\"}", "\"project\",\"iid\""), mergeMr, .destructive),
};

pub fn main(init: std.process.Init) !void {
    genv.init(init.environ_map);
    try mcp.run(init.gpa, init.io, .{ .name = server_name, .version = server_version }, &tools);
}

test {
    _ = genv;
    _ = @import("tests.zig");
}
