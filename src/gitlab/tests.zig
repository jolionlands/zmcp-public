//! Offline tests for zmcp-gitlab: fake transport, no network, no token.

const std = @import("std");
const mcp = @import("mcp");
const core = @import("core.zig");
const genv = @import("env.zig");
const main = @import("main.zig");
const ts = core.testing_support;
const Resp = core.Resp;

const RO_ENV = [_][2][]const u8{.{ "GITLAB_TOKEN", "glpat-secret-123" }};
const RW_ENV = RO_ENV ++ [_][2][]const u8{.{ "ZMCP_GITLAB_ALLOW_WRITE", "1" }};
const DES_ENV = RW_ENV ++ [_][2][]const u8{.{ "ZMCP_GITLAB_ALLOW_DESTRUCTIVE", "1" }};
const API = "https://gitlab.com/api/v4";

const Rig = struct {
    arena: std.heap.ArenaAllocator,

    fn init(env: []const [2][]const u8, queue: []const Resp) Rig {
        ts.setup(env, queue);
        return .{ .arena = .init(std.testing.allocator) };
    }
    fn deinit(self: *Rig) void {
        self.arena.deinit();
        ts.restore();
    }
    fn call(self: *Rig, name: []const u8, args: []const u8) !mcp.ToolResult {
        const a = self.arena.allocator();
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, args, .{});
        for (main.tools) |t| if (std.mem.eql(u8, t.name, name)) return t.handler(a, std.testing.io, v);
        return error.NoSuchTool;
    }
    fn url(_: *Rig, i: usize) []const u8 {
        return ts.calls.items[i].url;
    }
};

fn ok(body: []const u8) Resp {
    return .{ .status = 200, .body = body };
}
fn has(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("\nexpected to find: {s}\nin: {s}\n", .{ needle, hay });
        return error.TestExpectedContains;
    }
}
fn hasNot(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) != null) {
        std.debug.print("\nexpected NOT to find: {s}\nin: {s}\n", .{ needle, hay });
        return error.TestUnexpectedContains;
    }
}

test "tool marks: reads read_only, writes additive, merge destructive" {
    const reads = [_][]const u8{ "gitlab_get_project", "gitlab_list_issues", "gitlab_get_issue", "gitlab_list_merge_requests", "gitlab_get_merge_request", "gitlab_get_mr_diffs", "gitlab_list_pipelines", "gitlab_get_pipeline_jobs", "gitlab_get_job_log", "gitlab_get_file", "gitlab_search" };
    var ro: usize = 0;
    for (main.tools) |t| {
        var is_read = false;
        for (reads) |r| if (std.mem.eql(u8, r, t.name)) {
            is_read = true;
        };
        try std.testing.expectEqual(is_read, t.read_only);
        try std.testing.expectEqual(std.mem.eql(u8, t.name, "gitlab_merge_mr"), t.destructive);
        if (t.read_only) ro += 1;
        // every schema must be valid JSON
        var p = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, t.input_schema_json, .{});
        p.deinit();
    }
    try std.testing.expectEqual(reads.len, ro);
    try std.testing.expectEqual(@as(usize, 15), main.tools.len);
}

test "api base: default, self-hosted, loopback http, junk refused" {
    defer genv.test_env = null;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    genv.test_env = &.{};
    try std.testing.expectEqualStrings("https://gitlab.com/api/v4", try genv.apiBase(a));
    genv.test_env = &.{.{ "GITLAB_URL", "https://git.example.com/gitlab//" }};
    try std.testing.expectEqualStrings("https://git.example.com/gitlab/api/v4", try genv.apiBase(a));
    genv.test_env = &.{.{ "GITLAB_URL", "https://git.example.com/api/v4" }};
    try std.testing.expectEqualStrings("https://git.example.com/api/v4", try genv.apiBase(a));
    genv.test_env = &.{.{ "GITLAB_URL", "http://localhost:8080" }};
    try std.testing.expectEqualStrings("http://localhost:8080/api/v4", try genv.apiBase(a));
    for ([_][]const u8{ "http://git.example.com", "ftp://x.com", "https://", "https://a b.com", "https://u:p@x.com", "https://x.com/?a=b" }) |bad| {
        genv.test_env = &.{.{ "GITLAB_URL", bad }};
        try std.testing.expectError(error.InvalidUrl, genv.apiBase(a));
    }
}

test "token order and personal access token fallback" {
    defer genv.test_env = null;
    genv.test_env = &.{.{ "GITLAB_PERSONAL_ACCESS_TOKEN", "b" }};
    try std.testing.expectEqualStrings("b", genv.token().?);
    genv.test_env = &.{ .{ "GITLAB_PERSONAL_ACCESS_TOKEN", "b" }, .{ "GITLAB_TOKEN", "a" } };
    try std.testing.expectEqualStrings("a", genv.token().?);
}

test "project id validation and encoding" {
    try std.testing.expect(core.validProject("123"));
    try std.testing.expect(core.validProject("group/sub/proj.name"));
    for ([_][]const u8{ "", "-x", "a//b", "a/../b", "a/b c", "a?b", "a/-b", "../x", "a%2Fb" }) |bad| try std.testing.expect(!core.validProject(bad));
    var r = Rig.init(&RO_ENV, &.{ok("{\"id\":7,\"path_with_namespace\":\"g/s/p\",\"default_branch\":\"main\"}")});
    defer r.deinit();
    const res = try r.call("gitlab_get_project", "{\"project\":\"g/s/p\"}");
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings(API ++ "/projects/g%2Fs%2Fp", r.url(0));
    try std.testing.expectEqualStrings("glpat-secret-123", ts.calls.items[0].token);
    const bad = try r.call("gitlab_get_project", "{\"project\":\"../etc\"}");
    try std.testing.expect(bad.is_error);
    const num = try r.call("gitlab_get_project", "{\"project\":42}");
    try std.testing.expect(!num.is_error);
    try std.testing.expectEqualStrings(API ++ "/projects/42", r.url(1));
}

test "missing token fails before any request" {
    var r = Rig.init(&.{}, &.{});
    defer r.deinit();
    const res = try r.call("gitlab_get_project", "{\"project\":\"1\"}");
    try std.testing.expect(res.is_error);
    try has(res.text, "GITLAB_TOKEN");
    try std.testing.expectEqual(@as(usize, 0), ts.calls.items.len);
}

test "writes refused without flag, merge needs destructive flag, no request sent" {
    {
        var r = Rig.init(&RO_ENV, &.{});
        defer r.deinit();
        for ([_][]const u8{
            "gitlab_create_issue:{\"project\":\"1\",\"title\":\"t\"}",
            "gitlab_add_note:{\"project\":\"1\",\"target\":\"issue\",\"iid\":1,\"body\":\"b\"}",
            "gitlab_create_merge_request:{\"project\":\"1\",\"source_branch\":\"a\",\"target_branch\":\"b\",\"title\":\"t\"}",
            "gitlab_merge_mr:{\"project\":\"1\",\"iid\":1}",
        }) |spec| {
            const i = std.mem.indexOfScalar(u8, spec, ':').?;
            const res = try r.call(spec[0..i], spec[i + 1 ..]);
            try std.testing.expect(res.is_error);
            try has(res.text, "ZMCP_GITLAB_ALLOW_WRITE");
        }
        try std.testing.expectEqual(@as(usize, 0), ts.calls.items.len);
    }
    {
        var r = Rig.init(&RW_ENV, &.{ok("{}")});
        defer r.deinit();
        const res = try r.call("gitlab_merge_mr", "{\"project\":\"1\",\"iid\":1}");
        try std.testing.expect(res.is_error);
        try has(res.text, "ZMCP_GITLAB_ALLOW_DESTRUCTIVE");
        try std.testing.expectEqual(@as(usize, 0), ts.calls.items.len);
    }
}

test "create_issue, add_note, merge send JSON bodies" {
    var r = Rig.init(&DES_ENV, &.{
        ok("{\"iid\":5,\"id\":99,\"title\":\"T\",\"state\":\"opened\",\"web_url\":\"https://gitlab.com/g/p/-/issues/5\"}"),
        ok("{\"id\":11,\"author\":{\"username\":\"bot\"}}"),
        ok("{\"iid\":3,\"state\":\"merged\",\"web_url\":\"u\"}"),
    });
    defer r.deinit();
    var res = try r.call("gitlab_create_issue", "{\"project\":\"g/p\",\"title\":\"T \\\"q\\\"\",\"labels\":\"a,b\"}");
    try std.testing.expect(!res.is_error);
    try has(res.text, "\"iid\":5");
    try std.testing.expectEqual(std.http.Method.POST, ts.calls.items[0].method);
    try has(ts.calls.items[0].body.?, "\"labels\":\"a,b\"");
    try has(ts.calls.items[0].body.?, "T \\\"q\\\"");
    res = try r.call("gitlab_add_note", "{\"project\":\"g/p\",\"target\":\"merge_request\",\"iid\":3,\"body\":\"hi\"}");
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings(API ++ "/projects/g%2Fp/merge_requests/3/notes", r.url(1));
    res = try r.call("gitlab_merge_mr", "{\"project\":\"g/p\",\"iid\":3,\"squash\":true,\"remove_source_branch\":true,\"sha\":\"abc1234\"}");
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqual(std.http.Method.PUT, ts.calls.items[2].method);
    try has(ts.calls.items[2].body.?, "\"should_remove_source_branch\":true");
    try has(ts.calls.items[2].body.?, "\"sha\":\"abc1234\"");
    // bad sha / target are rejected locally
    res = try r.call("gitlab_merge_mr", "{\"project\":\"g/p\",\"iid\":3,\"sha\":\"zz\\\"x\"}");
    try std.testing.expect(res.is_error);
    res = try r.call("gitlab_add_note", "{\"project\":\"g/p\",\"target\":\"epic\",\"iid\":3,\"body\":\"hi\"}");
    try std.testing.expect(res.is_error);
    try std.testing.expectEqual(@as(usize, 3), ts.calls.items.len);
}

test "list issues: filters encoded, pagination hint" {
    var r = Rig.init(&RO_ENV, &.{.{ .status = 200, .body = "[{\"iid\":1,\"title\":\"A\",\"state\":\"opened\",\"author\":{\"username\":\"al\"},\"assignees\":[{\"username\":\"x\"}],\"labels\":[\"bug\"]}]", .next_page = "3" }});
    defer r.deinit();
    const res = try r.call("gitlab_list_issues", "{\"project\":\"g/p\",\"state\":\"opened\",\"labels\":\"a b,c\",\"page\":2,\"per_page\":5}");
    try std.testing.expect(!res.is_error);
    try has(r.url(0), "per_page=5&page=2&state=opened&labels=a%20b%2Cc");
    try has(res.text, "\"author\":\"al\"");
    try has(res.text, "\"assignees\":[\"x\"]");
    try has(res.text, "[more results: next page=3]");
    const bad = try r.call("gitlab_list_issues", "{\"project\":\"g/p\",\"state\":\"bogus\"}");
    try std.testing.expect(bad.is_error);
}

test "get_issue includes notes without system notes" {
    var r = Rig.init(&RO_ENV, &.{
        ok("{\"iid\":4,\"title\":\"T\",\"description\":\"body text\",\"state\":\"opened\"}"),
        ok("[{\"id\":1,\"body\":\"hello\",\"system\":false,\"author\":{\"username\":\"u\"}},{\"id\":2,\"body\":\"assigned\",\"system\":true}]"),
    });
    defer r.deinit();
    const res = try r.call("gitlab_get_issue", "{\"project\":\"1\",\"iid\":4}");
    try has(res.text, "body text");
    try has(res.text, "hello");
    try hasNot(res.text, "assigned");
    try has(r.url(1), "/projects/1/issues/4/notes?per_page=20&sort=asc");
}

test "get_merge_request computes diff stat" {
    var r = Rig.init(&RO_ENV, &.{
        ok("{\"iid\":9,\"title\":\"M\",\"state\":\"opened\",\"changes_count\":\"2\",\"head_pipeline\":{\"status\":\"success\",\"id\":5}}"),
        ok("[{\"new_path\":\"a.zig\",\"diff\":\"@@ -1 +1,2 @@\\n-old\\n+new\\n+more\\n ctx\\n\"},{\"new_path\":\"b.md\",\"diff\":\"\"}]"),
    });
    defer r.deinit();
    const res = try r.call("gitlab_get_merge_request", "{\"project\":\"1\",\"iid\":9}");
    try std.testing.expect(!res.is_error);
    try has(res.text, "\"a.zig +2 -1\"");
    try has(res.text, "\"b.md +0 -0\"");
    try has(res.text, "\"additions\":2");
    try has(res.text, "\"pipeline_status\":\"success\"");
}

test "get_mr_diffs renders and caps per file" {
    var big: [9000]u8 = undefined;
    @memset(&big, 'x');
    const body = try std.fmt.allocPrint(std.testing.allocator, "[{{\"old_path\":\"a\",\"new_path\":\"a\",\"diff\":\"@@\\n+{s}\\n\"}},{{\"old_path\":\"o\",\"new_path\":\"n\",\"renamed_file\":true,\"diff\":\"\"}}]", .{big[0..]});
    defer std.testing.allocator.free(body);
    var r = Rig.init(&RO_ENV, &.{.{ .status = 200, .body = body, .next_page = "2" }});
    defer r.deinit();
    const res = try r.call("gitlab_get_mr_diffs", "{\"project\":\"1\",\"iid\":2}");
    try std.testing.expect(!res.is_error);
    try has(res.text, "## a [modified]");
    try has(res.text, "bytes truncated]");
    try has(res.text, "## n [renamed] from o");
    try has(res.text, "[more results: next page=2]");
    try std.testing.expect(res.text.len < 12000);
}

test "job log: tail, ANSI and section markers stripped" {
    const log = "section_start:1:prep\r\x1b[0K\x1b[36;1mPreparing\x1b[0;m\nline2\r\nline3\nline4\nsection_end:2:prep\r\x1b[0K\n";
    var r = Rig.init(&RO_ENV, &.{ok(log)});
    defer r.deinit();
    const res = try r.call("gitlab_get_job_log", "{\"project\":\"1\",\"job_id\":77,\"tail\":2}");
    try std.testing.expect(!res.is_error);
    try has(res.text, "line3\nline4");
    try hasNot(res.text, "line2");
    try hasNot(res.text, "\x1b");
    try hasNot(res.text, "section_");
    try has(res.text, "last 2 of");
    try std.testing.expectEqualStrings(API ++ "/projects/1/jobs/77/trace", r.url(0));
    const all = try main.cleanLog(r.arena.allocator(), log);
    try has(all, "Preparing");
}

test "tailLines caps bytes" {
    const s = "aaaa\nbbbb\ncccc";
    const t = main.tailLines(s, 10, 6);
    try std.testing.expectEqualStrings("cccc", t.text);
    try std.testing.expectEqual(@as(usize, 3), t.total);
}

test "get_file decodes base64, resolves default branch, truncates, detects binary" {
    var r = Rig.init(&RO_ENV, &.{
        ok("{\"default_branch\":\"main\"}"),
        ok("{\"encoding\":\"base64\",\"content\":\"aGVsbG8gd29ybGQK\"}"),
        ok("{\"encoding\":\"base64\",\"content\":\"aGVsbG8gd29ybGQK\"}"),
        ok("{\"encoding\":\"base64\",\"content\":\"AAEC\"}"),
    });
    defer r.deinit();
    var res = try r.call("gitlab_get_file", "{\"project\":\"g/p\",\"path\":\"src/a b.zig\"}");
    try std.testing.expect(!res.is_error);
    try has(res.text, "hello world");
    try has(res.text, "@ main");
    try std.testing.expectEqualStrings(API ++ "/projects/g%2Fp/repository/files/src%2Fa%20b.zig?ref=main", r.url(1));
    res = try r.call("gitlab_get_file", "{\"project\":\"g/p\",\"path\":\"x\",\"ref\":\"v1\",\"max_bytes\":5}");
    try has(res.text, "hello");
    try hasNot(res.text, "world");
    try has(res.text, "truncated");
    res = try r.call("gitlab_get_file", "{\"project\":\"g/p\",\"path\":\"x\",\"ref\":\"v1\"}");
    try has(res.text, "binary file");
    res = try r.call("gitlab_get_file", "{\"project\":\"g/p\",\"path\":\"../x\"}");
    try std.testing.expect(res.is_error);
}

test "search scopes and project-scoped route" {
    var r = Rig.init(&RO_ENV, &.{ ok("[{\"id\":1,\"path_with_namespace\":\"a/b\"}]"), ok("[{\"path\":\"f.zig\",\"startline\":3,\"data\":\"match\"}]") });
    defer r.deinit();
    var res = try r.call("gitlab_search", "{\"scope\":\"projects\",\"search\":\"zig mcp\"}");
    try std.testing.expect(!res.is_error);
    try has(r.url(0), "/search?per_page=20&page=1&scope=projects&search=zig%20mcp");
    res = try r.call("gitlab_search", "{\"scope\":\"blobs\",\"search\":\"x\",\"project\":\"a/b\"}");
    try has(r.url(1), "/projects/a%2Fb/search?");
    try has(res.text, "f.zig");
    res = try r.call("gitlab_search", "{\"scope\":\"users\",\"search\":\"x\"}");
    try std.testing.expect(res.is_error);
}

test "errors: mapped, token redacted, redirect refused" {
    var r = Rig.init(&RO_ENV, &.{
        .{ .status = 404, .body = "{\"message\":\"404 Project Not Found\"}" },
        .{ .status = 401, .body = "{\"message\":\"bad token glpat-secret-123 rejected\"}" },
        .{ .status = 302, .body = "" },
        .{ .status = 429, .body = "{}", .retry_after = "30" },
        .{ .status = 400, .body = "{\"message\":{\"title\":[\"is too long\"]}}" },
    });
    defer r.deinit();
    var res = try r.call("gitlab_get_project", "{\"project\":\"1\"}");
    try has(res.text, "404");
    res = try r.call("gitlab_get_project", "{\"project\":\"1\"}");
    try hasNot(res.text, "glpat-secret-123");
    try has(res.text, "[redacted]");
    res = try r.call("gitlab_get_project", "{\"project\":\"1\"}");
    try has(res.text, "redirect not followed");
    res = try r.call("gitlab_get_project", "{\"project\":\"1\"}");
    try has(res.text, "retry after 30s");
    res = try r.call("gitlab_get_project", "{\"project\":\"1\"}");
    try has(res.text, "is too long");
}

test "output is capped at 64 KiB" {
    var big: [100 * 1024]u8 = undefined;
    @memset(&big, 'z');
    const capped = core.capText(std.testing.allocator, &big);
    defer std.testing.allocator.free(capped);
    try std.testing.expect(capped.len < 66 * 1024);
    try has(capped, "truncated at 64 KiB");
}

test "clamped numeric args never overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"per_page\":1e300,\"page\":-5,\"tail\":99999999999}", .{});
    var c: core.Call = .{ .alloc = arena.allocator(), .io = std.testing.io, .args = v };
    const p = c.paging();
    try std.testing.expectEqual(@as(u32, 1), p.page);
    try std.testing.expectEqual(@as(u32, 20), p.per);
    try std.testing.expectEqual(@as(i64, 2000), c.clamped("tail", 200, 1, 2000));
}
