//! Static map from upstream MCP servers (registry names or npm/pypi/oci
//! identifiers) to the zmcp server that natively replaces them.
//! Matching is case-insensitive substring on the normalized input.

const std = @import("std");

pub const Entry = struct {
    zmcp: []const u8,
    note: []const u8,
    /// Lowercase substrings; any one matching selects this entry.
    needles: []const []const u8,
};

pub const table = [_]Entry{
    .{ .zmcp = "zmcp-memory", .note = "knowledge-graph memory", .needles = &.{ "server-memory", "mcp-memory" } },
    .{ .zmcp = "zmcp-git", .note = "local git (read-only by default)", .needles = &.{ "mcp-server-git", "server-git/", "modelcontextprotocol/git" } },
    .{ .zmcp = "zmcp-github", .note = "GitHub API", .needles = &.{ "github/github-mcp-server", "github-mcp-server" } },
    .{ .zmcp = "zmcp-browser", .note = "browser automation / devtools", .needles = &.{ "@playwright/mcp", "playwright-mcp", "chrome-devtools-mcp", "server-puppeteer", "puppeteer-mcp" } },
    .{ .zmcp = "zmcp-notion", .note = "Notion API", .needles = &.{ "notion-mcp-server", "makenotion" } },
    .{ .zmcp = "zmcp-figma", .note = "Figma design context", .needles = &.{ "figma-developer-mcp", "figma-context-mcp", "glips" } },
    .{ .zmcp = "zmcp-kubernetes", .note = "kubectl-style cluster access", .needles = &.{ "mcp-server-kubernetes", "flux159", "kubernetes-mcp" } },
    .{ .zmcp = "zmcp-context7", .note = "library docs lookup", .needles = &.{ "context7" } },
    .{ .zmcp = "zmcp-sequentialthinking", .note = "sequential thinking scratchpad", .needles = &.{ "sequential-thinking", "sequentialthinking" } },
    .{ .zmcp = "zmcp-terraform", .note = "Terraform registry/workspaces", .needles = &.{ "terraform-mcp-server" } },
    .{ .zmcp = "zmcp-gitlab", .note = "GitLab API", .needles = &.{ "gitlab-mcp", "mcp-gitlab", "server-gitlab" } },
    .{ .zmcp = "zmcp-observability", .note = "Grafana / Sentry / Prometheus", .needles = &.{ "mcp-grafana", "grafana/", "sentry-mcp", "mcp-server-sentry", "getsentry", "prometheus-mcp", "mcp-prometheus" } },
    .{ .zmcp = "zmcp-redis", .note = "Redis", .needles = &.{ "redis" } },
    .{ .zmcp = "zmcp-postgres", .note = "PostgreSQL", .needles = &.{ "server-postgres", "postgres-mcp", "dbhub", "mcp-postgres" } },
    .{ .zmcp = "zmcp-sqlite", .note = "SQLite", .needles = &.{ "mcp-server-sqlite", "server-sqlite", "sqlite-mcp" } },
    .{ .zmcp = "zmcp-fetch", .note = "URL fetch to markdown/text", .needles = &.{ "mcp-server-fetch", "server-fetch" } },
    .{ .zmcp = "zmcp-fs", .note = "sandboxed filesystem", .needles = &.{ "server-filesystem", "mcp-server-filesystem" } },
    .{ .zmcp = "zmcp-time", .note = "time and timezones", .needles = &.{ "mcp-server-time", "server-time" } },
    .{ .zmcp = "zmcp-websearch-apis", .note = "Exa / Tavily / Firecrawl search APIs", .needles = &.{ "exa-mcp", "exa-labs", "tavily-mcp", "tavily", "firecrawl-mcp", "mendableai/firecrawl" } },
    .{ .zmcp = "zmcp-blender", .note = "Blender", .needles = &.{ "blender-mcp", "blender" } },
    .{ .zmcp = "zmcp-godot", .note = "Godot engine", .needles = &.{ "godot-mcp", "godot" } },
    .{ .zmcp = "zmcp-mslearn", .note = "Microsoft Learn docs", .needles = &.{ "mslearn", "microsoftdocs/mcp", "microsoft-learn" } },
    .{ .zmcp = "zmcp-aws", .note = "AWS API", .needles = &.{ "aws-api-mcp-server", "awslabs.aws-api" } },
};

/// Lowercase `name` into `buf` (truncated to buf.len).
fn lower(buf: []u8, name: []const u8) []const u8 {
    const n = @min(buf.len, name.len);
    for (name[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..n];
}

/// All entries matching `name` (in table order), written into `out`.
pub fn lookup(name: []const u8, out: []*const Entry) usize {
    var buf: [256]u8 = undefined;
    const l = lower(&buf, std.mem.trim(u8, name, " \t\r\n"));
    if (l.len == 0) return 0;
    var n: usize = 0;
    for (&table) |*e| {
        for (e.needles) |nd| {
            if (std.mem.indexOf(u8, l, nd) != null) {
                if (n < out.len) {
                    out[n] = e;
                    n += 1;
                }
                break;
            }
        }
    }
    return n;
}

test "lookup maps known upstreams" {
    var out: [8]*const Entry = undefined;
    var n = lookup("@modelcontextprotocol/server-memory", &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("zmcp-memory", out[0].zmcp);
    n = lookup("io.github.github/github-mcp-server", &out);
    try std.testing.expectEqualStrings("zmcp-github", out[0].zmcp);
    n = lookup("@Playwright/MCP", &out);
    try std.testing.expectEqualStrings("zmcp-browser", out[0].zmcp);
    n = lookup("mcp-server-git", &out);
    try std.testing.expectEqualStrings("zmcp-git", out[0].zmcp);
    n = lookup("ai.example/unrelated", &out);
    try std.testing.expectEqual(@as(usize, 0), n);
    n = lookup("", &out);
    try std.testing.expectEqual(@as(usize, 0), n);
}
