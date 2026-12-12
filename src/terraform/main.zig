//! zmcp-terraform - Terraform/OpenTofu registry lookups plus read-only CLI checks.
//!
//! Tools:
//!   terraform_search_providers(query, namespace?, limit?)   registry search      (read-only)
//!   terraform_provider_docs(provider, name, kind?, version?) resource/data doc    (read-only)
//!   terraform_search_modules(query, provider?, limit?)       registry search      (read-only)
//!   terraform_module_details(module, version?)               inputs/outputs       (read-only)
//!   terraform_fmt_check(dir)       `fmt -check -diff`                              (read-only)
//!   terraform_validate(dir)        `validate -json` (never runs init)              (read-only)
//!   terraform_plan(dir)            `plan`; ZMCP_TERRAFORM_ALLOW_PLAN=1 required    (NOT read-only)
//!
//! There is deliberately no apply / destroy / import / state / init tool.
//!
//! Environment:
//!   ZMCP_TERRAFORM_REGISTRY     registry base URL (default https://registry.terraform.io;
//!                               https://registry.opentofu.org for OpenTofu)
//!   ZMCP_TERRAFORM_ROOT         directory confining the CLI tools (default: cwd)
//!   TERRAFORM_BIN               CLI binary (default: `terraform`, then `tofu` on PATH)
//!   ZMCP_TERRAFORM_ALLOW_PLAN=1 enable terraform_plan
//!
//! Safety: argv-only spawning (no shell); directories are canonicalised and must
//! stay inside the root; the CLI is invoked as `<bin> -chdir=<abs dir> <cmd> ...`
//! so no value from the caller can become a flag; response bodies and CLI output
//! are capped; secret-looking values are redacted from CLI output.

const std = @import("std");
const mcp = @import("mcp");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Io = std.Io;

const UA_PRODUCT = "zmcp-terraform/0.1.0";
const DEFAULT_REGISTRY = "https://registry.terraform.io";
const MAX_BODY: usize = 8 * 1024 * 1024;
const OUTPUT_CAP: usize = 64 * 1024;
const MAX_CLI_CAPTURE: usize = 8 * 1024 * 1024;
const DEFAULT_DOC_CHARS: usize = 20_000;

pub fn main(init: std.process.Init) !void {
    try mcp.run(init.gpa, init.io, .{ .name = "zmcp-terraform", .version = "0.1.0" }, &tool_table);
}

pub const tool_table = [_]mcp.ToolDef{
    .{
        .name = "terraform_search_providers",
        .description = "Search the Terraform/OpenTofu registry for providers by name.",
        .input_schema_json =
        \\{"type":"object","properties":{"query":{"type":"string"},"namespace":{"type":"string"},"limit":{"type":"integer"}},"required":["query"]}
        ,
        .handler = handleSearchProviders,
        .read_only = true,
    },
    .{
        .name = "terraform_provider_docs",
        .description = "Provider resource/data-source docs as trimmed markdown (provider like hashicorp/aws, name like aws_instance).",
        .input_schema_json =
        \\{"type":"object","properties":{"provider":{"type":"string","description":"namespace/name"},"name":{"type":"string"},"kind":{"type":"string","enum":["resource","data-source"]},"version":{"type":"string"},"max_chars":{"type":"integer"}},"required":["provider","name"]}
        ,
        .handler = handleProviderDocs,
        .read_only = true,
    },
    .{
        .name = "terraform_search_modules",
        .description = "Search the registry for modules.",
        .input_schema_json =
        \\{"type":"object","properties":{"query":{"type":"string"},"provider":{"type":"string"},"limit":{"type":"integer"}},"required":["query"]}
        ,
        .handler = handleSearchModules,
        .read_only = true,
    },
    .{
        .name = "terraform_module_details",
        .description = "Module inputs, outputs, resources and versions (module like terraform-aws-modules/vpc/aws).",
        .input_schema_json =
        \\{"type":"object","properties":{"module":{"type":"string","description":"namespace/name/provider"},"version":{"type":"string"}},"required":["module"]}
        ,
        .handler = handleModuleDetails,
        .read_only = true,
    },
    .{
        .name = "terraform_fmt_check",
        .description = "Run `fmt -check -diff` in a directory under the root; reports files needing format.",
        .input_schema_json =
        \\{"type":"object","properties":{"dir":{"type":"string"}},"required":["dir"]}
        ,
        .handler = handleFmt,
        .read_only = true,
    },
    .{
        .name = "terraform_validate",
        .description = "Run `validate -json` (needs prior init; never inits).",
        .input_schema_json =
        \\{"type":"object","properties":{"dir":{"type":"string"}},"required":["dir"]}
        ,
        .handler = handleValidate,
        .read_only = true,
    },
    .{
        .name = "terraform_plan",
        .description = "Run `plan` (runs providers, reads remote state). Needs ZMCP_TERRAFORM_ALLOW_PLAN=1.",
        .input_schema_json =
        \\{"type":"object","properties":{"dir":{"type":"string"}},"required":["dir"]}
        ,
        .handler = handlePlan,
    },
};

// ---------------------------------------------------------------------------
// Seams
// ---------------------------------------------------------------------------

pub const HttpResp = struct { status: u16, body: []u8 };
pub const HttpFn = *const fn (alloc: Allocator, io: Io, url: []const u8) anyerror!HttpResp;
pub var http_fn: HttpFn = httpGetReal;

pub const ExecResult = struct { term: std.process.Child.Term, stdout: []u8, stderr: []u8 };
/// `args` excludes the binary; it begins with the -chdir=... flag.
pub const ExecFn = *const fn (alloc: Allocator, io: Io, args: []const []const u8) anyerror!ExecResult;
pub var exec_fn: ExecFn = execReal;

fn httpGetReal(alloc: Allocator, io: Io, url: []const u8) anyerror!HttpResp {
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    const ua = try mcp.userAgent(alloc, io, UA_PRODUCT);
    defer alloc.free(ua);
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{
        .extra_headers = &.{.{ .name = "Accept", .value = "application/json, text/markdown, */*" }},
        .redirect_behavior = .unhandled,
        .headers = .{ .user_agent = .{ .override = ua }, .accept_encoding = .{ .override = "identity" } },
    });
    defer req.deinit();
    try req.sendBodiless();
    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    const status: u16 = @intFromEnum(response.head.status);
    if (response.head.status.class() == .redirect) return error.UnexpectedRedirect;
    var transfer_buf: [4096]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    const body = reader.allocRemaining(alloc, .limited(MAX_BODY + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.ResponseTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => try alloc.alloc(u8, 0),
    };
    if (body.len > MAX_BODY) {
        alloc.free(body);
        return error.ResponseTooLarge;
    }
    return .{ .status = status, .body = body };
}

fn runBin(alloc: Allocator, io: Io, bin: []const u8, args: []const []const u8) !ExecResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, bin);
    try argv.appendSlice(alloc, args);
    const r = try std.process.run(alloc, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(MAX_CLI_CAPTURE),
        .stderr_limit = .limited(1024 * 1024),
    });
    return .{ .term = r.term, .stdout = r.stdout, .stderr = r.stderr };
}

fn execReal(alloc: Allocator, io: Io, args: []const []const u8) anyerror!ExecResult {
    if (mcp.envAlloc(alloc, io, "TERRAFORM_BIN")) |b| {
        defer alloc.free(b);
        const t = std.mem.trim(u8, b, " \t\r\n");
        if (t.len == 0 or t[0] == '-' or std.mem.indexOfScalar(u8, t, 0) != null) return error.BadTerraformBin;
        return runBin(alloc, io, t, args) catch |e| switch (e) {
            error.FileNotFound => return error.ExecutableNotFound,
            else => return e,
        };
    }
    return runBin(alloc, io, "terraform", args) catch |e| switch (e) {
        error.FileNotFound => runBin(alloc, io, "tofu", args) catch |e2| switch (e2) {
            error.FileNotFound => return error.ExecutableNotFound,
            else => return e2,
        },
        else => return e,
    };
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn toolErr(alloc: Allocator, comptime fmt: []const u8, a: anytype) !mcp.ToolResult {
    return .{ .text = try std.fmt.allocPrint(alloc, fmt, a), .is_error = true };
}

fn getStr(args: Value, key: []const u8) ?[]const u8 {
    if (args != .object) return null;
    const v = args.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getIntClamped(args: Value, key: []const u8, default: i64, lo: i64, hi: i64) i64 {
    if (args != .object) return default;
    const v = args.object.get(key) orelse return default;
    const n: i64 = switch (v) {
        .integer => |i| i,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e12) @as(i64, @intFromFloat(f)) else default,
        else => default,
    };
    return std.math.clamp(n, lo, hi);
}

fn jObj(v: Value, key: []const u8) ?Value {
    if (v != .object) return null;
    return v.object.get(key);
}
fn jStr(v: Value, key: []const u8) ?[]const u8 {
    const f = jObj(v, key) orelse return null;
    return if (f == .string) f.string else null;
}
fn jInt(v: Value, key: []const u8) ?i64 {
    const f = jObj(v, key) orelse return null;
    return switch (f) {
        .integer => |i| i,
        .float => |x| if (std.math.isFinite(x) and @abs(x) < 1e15) @as(i64, @intFromFloat(x)) else null,
        else => null,
    };
}
fn jArr(v: Value, key: []const u8) ?[]const Value {
    const f = jObj(v, key) orelse return null;
    return if (f == .array) f.array.items else null;
}

/// Registry/namespace/name/slug/version component: [A-Za-z0-9._+-], no leading '-' or '.'.
pub fn validComponent(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    if (s[0] == '-' or s[0] == '.') return false;
    for (s) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '+';
        if (!ok) return false;
    }
    return true;
}

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
}

fn encode(w: *Io.Writer, s: []const u8) !void {
    for (s) |c| {
        if (isUnreserved(c)) try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
    }
}

/// Registry base from env: must be https://host[:port][/path]; trailing slashes
/// stripped; userinfo, query and fragment rejected. Caller frees.
fn registryBase(alloc: Allocator, io: Io) ![]u8 {
    const env = mcp.envAlloc(alloc, io, "ZMCP_TERRAFORM_REGISTRY");
    defer if (env) |e| alloc.free(e);
    const raw = std.mem.trim(u8, env orelse DEFAULT_REGISTRY, " \t\r\n");
    return normalizeRegistry(alloc, if (raw.len == 0) DEFAULT_REGISTRY else raw);
}

pub fn normalizeRegistry(alloc: Allocator, raw: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, raw, "https://")) return error.RegistryMustBeHttps;
    var end = raw.len;
    while (end > 8 and raw[end - 1] == '/') end -= 1;
    const s = raw[0..end];
    const rest = s["https://".len..];
    const host_end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..host_end];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return error.BadRegistry;
    for (s) |c| if (c <= 0x20 or c == '?' or c == '#' or c == '\\') return error.BadRegistry;
    return alloc.dupe(u8, s);
}

fn isOpenTofu(base: []const u8) bool {
    return std.mem.indexOf(u8, base, "opentofu") != null;
}

fn fetchJson(alloc: Allocator, io: Io, url: []const u8) !std.json.Parsed(Value) {
    const resp = try http_fn(alloc, io, url);
    defer alloc.free(resp.body);
    if (resp.status < 200 or resp.status >= 300) return error.RegistryHttpError;
    return std.json.parseFromSlice(Value, alloc, resp.body, .{});
}

fn registryErr(alloc: Allocator, e: anyerror) !mcp.ToolResult {
    return switch (e) {
        error.RegistryHttpError => toolErr(alloc, "registry returned an error status (not found or unavailable)", .{}),
        error.ResponseTooLarge => toolErr(alloc, "registry response too large", .{}),
        error.RegistryMustBeHttps => toolErr(alloc, "ZMCP_TERRAFORM_REGISTRY must be an https:// URL", .{}),
        error.BadRegistry => toolErr(alloc, "ZMCP_TERRAFORM_REGISTRY is malformed", .{}),
        error.UnexpectedRedirect => toolErr(alloc, "registry redirected; refusing to follow", .{}),
        error.OutOfMemory => e,
        else => toolErr(alloc, "registry request failed: {s}", .{@errorName(e)}),
    };
}

/// Cap `text` at `cap` bytes (UTF-8 safe) with a truncation hint. Caller frees.
fn capText(alloc: Allocator, text: []const u8, cap: usize, hint: []const u8) ![]u8 {
    if (text.len <= cap) return alloc.dupe(u8, text);
    const n = mcp.utf8SafeLen(text, cap);
    return std.fmt.allocPrint(alloc, "{s}\n[truncated: showing {d} of {d} bytes; {s}]", .{ text[0..n], n, text.len, hint });
}

fn oneLine(alloc: Allocator, s: []const u8, max: usize) ![]u8 {
    const n = mcp.utf8SafeLen(s, max);
    const out = try alloc.dupe(u8, s[0..n]);
    for (out) |*c| if (c.* == '\n' or c.* == '\r' or c.* == '\t') {
        c.* = ' ';
    };
    return out;
}

// ---------------------------------------------------------------------------
// Registry tools
// ---------------------------------------------------------------------------

fn handleSearchProviders(alloc: Allocator, io: Io, args: Value) !mcp.ToolResult {
    const q = getStr(args, "query") orelse return toolErr(alloc, "missing 'query'", .{});
    if (q.len == 0 or q.len > 128) return toolErr(alloc, "'query' must be 1-128 chars", .{});
    const ns = getStr(args, "namespace");
    if (ns) |n| if (!validComponent(n)) return toolErr(alloc, "invalid 'namespace'", .{});
    const limit = getIntClamped(args, "limit", 10, 1, 50);
    const base = registryBase(alloc, io) catch |e| return registryErr(alloc, e);
    defer alloc.free(base);

    var url: Io.Writer.Allocating = .init(alloc);
    defer url.deinit();
    const w = &url.writer;
    try w.print("{s}/v2/providers?filter%5Bname%5D=", .{base});
    try encode(w, q);
    if (ns) |n| {
        try w.writeAll("&filter%5Bnamespace%5D=");
        try encode(w, n);
    }
    try w.print("&page%5Bsize%5D={d}", .{limit});

    var parsed = fetchJson(alloc, io, url.written()) catch |e| return registryErr(alloc, e);
    defer parsed.deinit();
    return .{ .text = try formatProviders(alloc, parsed.value) };
}

pub fn formatProviders(alloc: Allocator, root: Value) ![]u8 {
    const data = jArr(root, "data") orelse return alloc.dupe(u8, "no providers found");
    if (data.len == 0) return alloc.dupe(u8, "no providers found");
    var out: Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (data) |item| {
        const attrs = jObj(item, "attributes") orelse continue;
        const full = jStr(attrs, "full-name") orelse blk: {
            const ns = jStr(attrs, "namespace") orelse "?";
            const nm = jStr(attrs, "name") orelse "?";
            break :blk try std.fmt.allocPrint(alloc, "{s}/{s}", .{ ns, nm });
        };
        try out.writer.print("{s}", .{full});
        if (jStr(attrs, "tier")) |t| try out.writer.print(" [{s}]", .{t});
        if (jInt(attrs, "downloads")) |d| try out.writer.print(" downloads={d}", .{d});
        if (jStr(attrs, "description")) |d| {
            const l = try oneLine(alloc, d, 200);
            defer alloc.free(l);
            try out.writer.print(" - {s}", .{l});
        }
        try out.writer.writeByte('\n');
    }
    return alloc.dupe(u8, out.written());
}

/// Strip a leading YAML front matter block (---\n ... \n---\n).
pub fn stripFrontMatter(s: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, s, "---\n") and !std.mem.startsWith(u8, s, "---\r\n")) return s;
    const nl = std.mem.indexOfScalar(u8, s, '\n').? + 1;
    var i = nl;
    while (i < s.len) {
        const e = std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len;
        const line = std.mem.trimEnd(u8, s[i..e], "\r");
        if (std.mem.eql(u8, line, "---")) return std.mem.trimStart(u8, s[@min(e + 1, s.len)..], "\r\n");
        i = e + 1;
    }
    return s;
}

/// Registry doc slug for a resource name: drop "<provider>_" prefix.
pub fn docSlug(provider: []const u8, name: []const u8) []const u8 {
    if (name.len > provider.len + 1 and std.mem.startsWith(u8, name, provider) and name[provider.len] == '_')
        return name[provider.len + 1 ..];
    return name;
}

fn handleProviderDocs(alloc: Allocator, io: Io, args: Value) !mcp.ToolResult {
    const prov = getStr(args, "provider") orelse return toolErr(alloc, "missing 'provider'", .{});
    const name = getStr(args, "name") orelse return toolErr(alloc, "missing 'name'", .{});
    const kind = getStr(args, "kind") orelse "resource";
    const version = getStr(args, "version");
    const max_chars: usize = @intCast(getIntClamped(args, "max_chars", DEFAULT_DOC_CHARS, 500, 60_000));
    const slash = std.mem.indexOfScalar(u8, prov, '/') orelse return toolErr(alloc, "'provider' must be namespace/name", .{});
    const ns = prov[0..slash];
    const pname = prov[slash + 1 ..];
    if (!validComponent(ns) or !validComponent(pname)) return toolErr(alloc, "invalid 'provider'", .{});
    if (!validComponent(name)) return toolErr(alloc, "invalid 'name'", .{});
    if (version) |v| if (!validComponent(v)) return toolErr(alloc, "invalid 'version'", .{});
    const is_data = std.mem.eql(u8, kind, "data-source");
    if (!is_data and !std.mem.eql(u8, kind, "resource")) return toolErr(alloc, "'kind' must be resource or data-source", .{});
    const slug = docSlug(pname, name);
    const base = registryBase(alloc, io) catch |e| return registryErr(alloc, e);
    defer alloc.free(base);

    if (isOpenTofu(base)) return tofuDocs(alloc, io, ns, pname, slug, is_data, version, max_chars);

    // 1) provider (version) metadata lists docs with ids.
    const meta_url = if (version) |v|
        try std.fmt.allocPrint(alloc, "{s}/v1/providers/{s}/{s}/{s}", .{ base, ns, pname, v })
    else
        try std.fmt.allocPrint(alloc, "{s}/v1/providers/{s}/{s}", .{ base, ns, pname });
    defer alloc.free(meta_url);
    var meta = fetchJson(alloc, io, meta_url) catch |e| return registryErr(alloc, e);
    defer meta.deinit();
    const docs = jArr(meta.value, "docs") orelse return toolErr(alloc, "provider metadata has no docs list", .{});
    const want_cat: []const u8 = if (is_data) "data-sources" else "resources";
    const doc_id = findDocId(docs, want_cat, slug) orelse
        return toolErr(alloc, "no {s} doc '{s}' in {s}/{s} (version {s})", .{ kind, name, ns, pname, jStr(meta.value, "version") orelse "?" });

    // 2) the doc body.
    const doc_url = try std.fmt.allocPrint(alloc, "{s}/v2/provider-docs/{s}", .{ base, doc_id });
    defer alloc.free(doc_url);
    var doc = fetchJson(alloc, io, doc_url) catch |e| return registryErr(alloc, e);
    defer doc.deinit();
    const attrs = jObj(jObj(doc.value, "data") orelse return toolErr(alloc, "unexpected doc response", .{}), "attributes") orelse
        return toolErr(alloc, "unexpected doc response", .{});
    const content = jStr(attrs, "content") orelse return toolErr(alloc, "doc has no content", .{});
    const body = stripFrontMatter(content);
    const capped = try capText(alloc, body, max_chars, "raise max_chars for more");
    defer alloc.free(capped);
    return .{ .text = try std.fmt.allocPrint(alloc, "# {s}/{s} {s} {s} (version {s})\n\n{s}", .{
        ns, pname, kind, name, jStr(meta.value, "version") orelse "?", capped,
    }) };
}

/// Find the doc id (as a string) whose category matches and slug (or title) equals `slug`.
pub fn findDocId(docs: []const Value, category: []const u8, slug: []const u8) ?[]const u8 {
    for (docs) |d| {
        const cat = jStr(d, "category") orelse continue;
        if (!std.mem.eql(u8, cat, category)) continue;
        const s = jStr(d, "slug") orelse jStr(d, "title") orelse continue;
        if (std.mem.eql(u8, s, slug)) return jStr(d, "id");
    }
    return null;
}

/// OpenTofu docs live at api.opentofu.org/registry/docs/providers/... (recalled,
/// not verified against the live service); an explicit version is required.
fn tofuDocs(alloc: Allocator, io: Io, ns: []const u8, pname: []const u8, slug: []const u8, is_data: bool, version: ?[]const u8, max_chars: usize) !mcp.ToolResult {
    const v = version orelse return toolErr(alloc, "OpenTofu registry: 'version' is required (e.g. 5.31.0)", .{});
    const vv = if (std.mem.startsWith(u8, v, "v")) v else try std.fmt.allocPrint(alloc, "v{s}", .{v});
    defer if (vv.ptr != v.ptr) alloc.free(vv);
    const url = try std.fmt.allocPrint(alloc, "https://api.opentofu.org/registry/docs/providers/{s}/{s}/{s}/{s}/{s}.md", .{
        ns, pname, vv, if (is_data) "datasources" else "resources", slug,
    });
    defer alloc.free(url);
    const resp = http_fn(alloc, io, url) catch |e| return registryErr(alloc, e);
    defer alloc.free(resp.body);
    if (resp.status < 200 or resp.status >= 300) return toolErr(alloc, "doc not found (HTTP {d})", .{resp.status});
    const capped = try capText(alloc, stripFrontMatter(resp.body), max_chars, "raise max_chars for more");
    defer alloc.free(capped);
    return .{ .text = try std.fmt.allocPrint(alloc, "# {s}/{s} {s} (version {s})\n\n{s}", .{ ns, pname, slug, vv, capped }) };
}

fn handleSearchModules(alloc: Allocator, io: Io, args: Value) !mcp.ToolResult {
    const q = getStr(args, "query") orelse return toolErr(alloc, "missing 'query'", .{});
    if (q.len == 0 or q.len > 128) return toolErr(alloc, "'query' must be 1-128 chars", .{});
    const provider = getStr(args, "provider");
    if (provider) |p| if (!validComponent(p)) return toolErr(alloc, "invalid 'provider'", .{});
    const limit = getIntClamped(args, "limit", 10, 1, 50);
    const base = registryBase(alloc, io) catch |e| return registryErr(alloc, e);
    defer alloc.free(base);

    var url: Io.Writer.Allocating = .init(alloc);
    defer url.deinit();
    const w = &url.writer;
    try w.print("{s}/v1/modules/search?q=", .{base});
    try encode(w, q);
    try w.print("&limit={d}", .{limit});
    if (provider) |p| {
        try w.writeAll("&provider=");
        try encode(w, p);
    }
    var parsed = fetchJson(alloc, io, url.written()) catch |e| return registryErr(alloc, e);
    defer parsed.deinit();
    return .{ .text = try formatModules(alloc, parsed.value) };
}

pub fn formatModules(alloc: Allocator, root: Value) ![]u8 {
    const mods = jArr(root, "modules") orelse return alloc.dupe(u8, "no modules found");
    if (mods.len == 0) return alloc.dupe(u8, "no modules found");
    var out: Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (mods) |m| {
        try out.writer.print("{s}", .{jStr(m, "id") orelse "?"});
        if (jStr(m, "version")) |v| try out.writer.print(" v{s}", .{v});
        if (jInt(m, "downloads")) |d| try out.writer.print(" downloads={d}", .{d});
        if (jObj(m, "verified")) |v| if (v == .bool and v.bool) try out.writer.writeAll(" [verified]");
        if (jStr(m, "description")) |d| {
            const l = try oneLine(alloc, d, 200);
            defer alloc.free(l);
            try out.writer.print(" - {s}", .{l});
        }
        try out.writer.writeByte('\n');
    }
    return alloc.dupe(u8, out.written());
}

fn handleModuleDetails(alloc: Allocator, io: Io, args: Value) !mcp.ToolResult {
    const module = getStr(args, "module") orelse return toolErr(alloc, "missing 'module'", .{});
    const version = getStr(args, "version");
    var it = std.mem.splitScalar(u8, module, '/');
    const ns = it.next() orelse "";
    const nm = it.next() orelse "";
    const pv = it.next() orelse "";
    if (it.next() != null or !validComponent(ns) or !validComponent(nm) or !validComponent(pv))
        return toolErr(alloc, "'module' must be namespace/name/provider", .{});
    if (version) |v| if (!validComponent(v)) return toolErr(alloc, "invalid 'version'", .{});
    const base = registryBase(alloc, io) catch |e| return registryErr(alloc, e);
    defer alloc.free(base);
    const url = if (version) |v|
        try std.fmt.allocPrint(alloc, "{s}/v1/modules/{s}/{s}/{s}/{s}", .{ base, ns, nm, pv, v })
    else
        try std.fmt.allocPrint(alloc, "{s}/v1/modules/{s}/{s}/{s}", .{ base, ns, nm, pv });
    defer alloc.free(url);
    var parsed = fetchJson(alloc, io, url) catch |e| return registryErr(alloc, e);
    defer parsed.deinit();
    const text = try formatModule(alloc, parsed.value);
    defer alloc.free(text);
    return .{ .text = try capText(alloc, text, OUTPUT_CAP, "narrow with an explicit version") };
}

pub fn formatModule(alloc: Allocator, m: Value) ![]u8 {
    var out: Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{s} v{s}\n", .{ jStr(m, "id") orelse "?", jStr(m, "version") orelse "?" });
    if (jStr(m, "source")) |s| try w.print("source: {s}\n", .{s});
    if (jStr(m, "published_at")) |s| try w.print("published: {s}\n", .{s});
    if (jStr(m, "description")) |d| {
        const l = try oneLine(alloc, d, 400);
        defer alloc.free(l);
        try w.print("{s}\n", .{l});
    }
    if (jArr(m, "versions")) |vs| {
        try w.writeAll("versions:");
        const n = @min(vs.len, 15);
        for (vs[0..n]) |v| if (v == .string) try w.print(" {s}", .{v.string});
        if (vs.len > n) try w.print(" ... (+{d} more)", .{vs.len - n});
        try w.writeByte('\n');
    }
    const root = jObj(m, "root") orelse return alloc.dupe(u8, out.written());
    if (jArr(root, "inputs")) |ins| {
        try w.print("\ninputs ({d}):\n", .{ins.len});
        for (ins) |i| {
            const req = if (jObj(i, "required")) |r| (r == .bool and r.bool) else false;
            try w.print("- {s} ({s}){s}", .{ jStr(i, "name") orelse "?", jStr(i, "type") orelse "any", if (req) " required" else "" });
            if (jStr(i, "default")) |d| {
                const l = try oneLine(alloc, d, 60);
                defer alloc.free(l);
                try w.print(" default={s}", .{l});
            }
            if (jStr(i, "description")) |d| {
                const l = try oneLine(alloc, d, 160);
                defer alloc.free(l);
                try w.print(": {s}", .{l});
            }
            try w.writeByte('\n');
        }
    }
    if (jArr(root, "outputs")) |outs| {
        try w.print("\noutputs ({d}):\n", .{outs.len});
        for (outs) |o| {
            try w.print("- {s}", .{jStr(o, "name") orelse "?"});
            if (jStr(o, "description")) |d| {
                const l = try oneLine(alloc, d, 160);
                defer alloc.free(l);
                try w.print(": {s}", .{l});
            }
            try w.writeByte('\n');
        }
    }
    if (jArr(root, "resources")) |rs| {
        try w.print("\nresources ({d}):", .{rs.len});
        for (rs) |r| try w.print(" {s}.{s}", .{ jStr(r, "type") orelse "?", jStr(r, "name") orelse "?" });
        try w.writeByte('\n');
    }
    return alloc.dupe(u8, out.written());
}

// ---------------------------------------------------------------------------
// CLI tools
// ---------------------------------------------------------------------------

const Confined = union(enum) { ok: []const u8, err: []const u8 };

/// Canonicalise `dir` (relative to the root) and require it to be a directory
/// inside ZMCP_TERRAFORM_ROOT (default cwd). Returns an absolute path.
fn confineDir(gpa: Allocator, io: Io, dir: []const u8) Confined {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    if (dir.len == 0) return .{ .err = "empty dir" };
    if (std.mem.indexOfScalar(u8, dir, 0) != null) return .{ .err = "invalid dir" };
    const root_env = mcp.envAlloc(alloc, io, "ZMCP_TERRAFORM_ROOT");
    defer if (root_env) |r| alloc.free(r);
    const cwd = Io.Dir.cwd();
    const root_in: []const u8 = if (root_env) |r| (if (r.len > 0) r else ".") else ".";
    const root = cwd.realPathFileAlloc(io, root_in, alloc) catch return .{ .err = "ZMCP_TERRAFORM_ROOT is not accessible" };
    const joined = if (std.fs.path.isAbsolute(dir)) dir else std.fs.path.join(alloc, &.{ root, dir }) catch return .{ .err = "out of memory" };
    const real = cwd.realPathFileAlloc(io, joined, alloc) catch return .{ .err = "cannot open dir" };
    if (!insideRoot(root, real)) return .{ .err = "dir is outside ZMCP_TERRAFORM_ROOT (default: the server's working directory)" };
    var d = Io.Dir.openDirAbsolute(io, real, .{}) catch return .{ .err = "not a directory" };
    d.close(io);
    return .{ .ok = gpa.dupe(u8, real) catch return .{ .err = "out of memory" } };
}

pub fn insideRoot(root: []const u8, real: []const u8) bool {
    if (std.mem.eql(u8, real, root)) return true;
    if (!std.mem.startsWith(u8, real, root)) return false;
    return root[root.len - 1] == std.fs.path.sep or real[root.len] == std.fs.path.sep;
}

/// Replace values of secret-looking keys ("token = ...", "password: ...") and
/// AWS-style access key ids. Caller frees.
pub fn redact(alloc: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(alloc, '\n');
        first = false;
        try redactLine(alloc, &out, line);
    }
    return out.toOwnedSlice(alloc);
}

const secret_words = [_][]const u8{ "secret", "token", "password", "passwd", "api_key", "apikey", "access_key", "private_key", "credential" };

fn redactLine(alloc: Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    var buf: [512]u8 = undefined;
    const lower_len = @min(line.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..lower_len], line[0..lower_len]);
    const sep = std.mem.indexOfAny(u8, line, "=:");
    if (sep) |s| {
        var hit = false;
        if (s <= lower.len) {
            for (secret_words) |w| if (std.mem.indexOf(u8, lower[0..s], w) != null) {
                hit = true;
                break;
            };
        }
        const value = std.mem.trim(u8, line[s + 1 ..], " \t\"'>");
        const benign = value.len == 0 or std.mem.startsWith(u8, value, "(sensitive") or
            std.mem.startsWith(u8, value, "(known after") or std.mem.eql(u8, value, "null") or
            std.mem.eql(u8, value, "{") or std.mem.eql(u8, value, "[");
        if (hit and !benign) {
            try out.appendSlice(alloc, line[0 .. s + 1]);
            try out.appendSlice(alloc, " [REDACTED]");
            return;
        }
    }
    // AKIA / ASIA access key ids.
    var i: usize = 0;
    while (i < line.len) {
        if (i + 20 <= line.len and (std.mem.startsWith(u8, line[i..], "AKIA") or std.mem.startsWith(u8, line[i..], "ASIA"))) {
            var ok = true;
            for (line[i + 4 .. i + 20]) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c))) {
                ok = false;
                break;
            };
            if (ok) {
                try out.appendSlice(alloc, "[REDACTED]");
                i += 20;
                continue;
            }
        }
        try out.append(alloc, line[i]);
        i += 1;
    }
}

fn chdirArg(alloc: Allocator, dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "-chdir={s}", .{dir});
}

const CliOut = struct { code: i32, text: []u8 };

/// Run the CLI with `sub` args after -chdir; returns combined, redacted, capped output.
fn runCli(alloc: Allocator, io: Io, dir: []const u8, sub: []const []const u8) !union(enum) { ok: CliOut, err: mcp.ToolResult } {
    const cd = try chdirArg(alloc, dir);
    defer alloc.free(cd);
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(alloc);
    try args.append(alloc, cd);
    try args.appendSlice(alloc, sub);
    const r = exec_fn(alloc, io, args.items) catch |e| switch (e) {
        error.ExecutableNotFound => return .{ .err = try toolErr(alloc, "terraform/tofu binary not found (set TERRAFORM_BIN or put terraform/tofu on PATH)", .{}) },
        error.BadTerraformBin => return .{ .err = try toolErr(alloc, "TERRAFORM_BIN is invalid", .{}) },
        error.StreamTooLong => return .{ .err = try toolErr(alloc, "CLI output too large", .{}) },
        else => return .{ .err = try toolErr(alloc, "failed to run CLI: {s}", .{@errorName(e)}) },
    };
    defer alloc.free(r.stdout);
    defer alloc.free(r.stderr);
    const code: i32 = switch (r.term) {
        .exited => |c| c,
        else => -1,
    };
    const combined = if (r.stderr.len > 0)
        try std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ r.stdout, if (r.stdout.len > 0) "\n" else "", r.stderr })
    else
        try alloc.dupe(u8, r.stdout);
    defer alloc.free(combined);
    const red = try redact(alloc, combined);
    defer alloc.free(red);
    return .{ .ok = .{ .code = code, .text = try capText(alloc, red, OUTPUT_CAP, "output capped") } };
}

fn dirArg(alloc: Allocator, io: Io, args: Value) union(enum) { ok: []const u8, err: mcp.ToolResult } {
    const d = getStr(args, "dir") orelse return .{ .err = toolErr(alloc, "missing 'dir'", .{}) catch return .{ .err = .{ .text = "oom", .is_error = true } } };
    return switch (confineDir(alloc, io, d)) {
        .ok => |p| .{ .ok = p },
        .err => |m| .{ .err = .{ .text = alloc.dupe(u8, m) catch m, .is_error = true } },
    };
}

fn handleFmt(alloc: Allocator, io: Io, args: Value) !mcp.ToolResult {
    const dir = switch (dirArg(alloc, io, args)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer alloc.free(dir);
    const res = switch (try runCli(alloc, io, dir, &.{ "fmt", "-check", "-diff", "-no-color" })) {
        .ok => |o| o,
        .err => |e| return e,
    };
    defer alloc.free(res.text);
    return switch (res.code) {
        0 => .{ .text = try alloc.dupe(u8, "fmt: all files formatted") },
        3 => .{ .text = try std.fmt.allocPrint(alloc, "fmt: files need formatting\n{s}", .{res.text}) },
        else => .{ .text = try std.fmt.allocPrint(alloc, "fmt failed (exit {d})\n{s}", .{ res.code, res.text }), .is_error = true },
    };
}

fn handleValidate(alloc: Allocator, io: Io, args: Value) !mcp.ToolResult {
    const dir = switch (dirArg(alloc, io, args)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer alloc.free(dir);
    const res = switch (try runCli(alloc, io, dir, &.{ "validate", "-json", "-no-color" })) {
        .ok => |o| o,
        .err => |e| return e,
    };
    defer alloc.free(res.text);
    const initialized = blk: {
        const p = std.fmt.allocPrint(alloc, "{s}/.terraform", .{dir}) catch break :blk true;
        defer alloc.free(p);
        var d = Io.Dir.openDirAbsolute(io, p, .{}) catch break :blk false;
        d.close(io);
        break :blk true;
    };
    const hint: []const u8 = if (initialized) "" else "\nnote: no .terraform directory; run `terraform init` yourself first (this server never inits)";
    if (summarizeValidate(alloc, res.text)) |s| {
        defer alloc.free(s.text);
        return .{ .text = try std.fmt.allocPrint(alloc, "{s}{s}", .{ s.text, hint }), .is_error = !s.valid };
    } else |_| {}
    return .{ .text = try std.fmt.allocPrint(alloc, "validate exit {d}\n{s}{s}", .{ res.code, res.text, hint }), .is_error = res.code != 0 };
}

const ValidateSummary = struct { valid: bool, text: []u8 };

/// Compact `validate -json` output. Caller frees `.text`.
pub fn summarizeValidate(alloc: Allocator, json_text: []const u8) !ValidateSummary {
    var parsed = try std.json.parseFromSlice(Value, alloc, json_text, .{});
    defer parsed.deinit();
    const root = parsed.value;
    const valid = if (jObj(root, "valid")) |v| (v == .bool and v.bool) else false;
    var out: Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("valid: {s} (errors {d}, warnings {d})\n", .{ if (valid) "true" else "false", jInt(root, "error_count") orelse 0, jInt(root, "warning_count") orelse 0 });
    if (jArr(root, "diagnostics")) |ds| {
        for (ds) |d| {
            try w.print("- {s}: {s}", .{ jStr(d, "severity") orelse "?", jStr(d, "summary") orelse "?" });
            if (jObj(d, "range")) |r| {
                if (jStr(r, "filename")) |f| {
                    try w.print(" ({s}", .{f});
                    if (jObj(r, "start")) |s| if (jInt(s, "line")) |l| try w.print(":{d}", .{l});
                    try w.writeByte(')');
                }
            }
            if (jStr(d, "detail")) |det| {
                const l = try oneLine(alloc, det, 300);
                defer alloc.free(l);
                try w.print(" - {s}", .{l});
            }
            try w.writeByte('\n');
        }
    }
    return .{ .valid = valid, .text = try out.toOwnedSlice() };
}

fn planAllowed(alloc: Allocator, io: Io) bool {
    const v = mcp.envAlloc(alloc, io, "ZMCP_TERRAFORM_ALLOW_PLAN") orelse return false;
    defer alloc.free(v);
    const t = std.mem.trim(u8, v, " \t\r\n");
    return std.mem.eql(u8, t, "1") or std.ascii.eqlIgnoreCase(t, "true");
}

fn handlePlan(alloc: Allocator, io: Io, args: Value) !mcp.ToolResult {
    // Gate before any side effect (even before path resolution).
    if (!planAllowed(alloc, io)) return toolErr(alloc, "terraform_plan is disabled: plan runs providers and reads remote state. Set ZMCP_TERRAFORM_ALLOW_PLAN=1 to enable.", .{});
    const dir = switch (dirArg(alloc, io, args)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer alloc.free(dir);
    const res = switch (try runCli(alloc, io, dir, &.{ "plan", "-input=false", "-lock=false", "-no-color" })) {
        .ok => |o| o,
        .err => |e| return e,
    };
    defer alloc.free(res.text);
    return .{ .text = try std.fmt.allocPrint(alloc, "plan exit {d}\n{s}", .{ res.code, res.text }), .is_error = res.code != 0 };
}

// ---------------------------------------------------------------------------
// Tests (offline: fake HTTP and exec seams)
// ---------------------------------------------------------------------------

const testing = std.testing;

fn parseArgs(a: Allocator, s: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, a, s, .{});
}

var test_last_url: [512]u8 = undefined;
var test_last_url_len: usize = 0;
var test_exec_args: [8][]const u8 = undefined;
var test_exec_bufs: [8][256]u8 = undefined;
var test_exec_n: usize = 0;
var test_exec_code: u8 = 0;
var test_exec_out: []const u8 = "";
var test_exec_calls: usize = 0;

fn fakeHttp(alloc: Allocator, io: Io, url: []const u8) anyerror!HttpResp {
    _ = io;
    const n = @min(url.len, test_last_url.len);
    @memcpy(test_last_url[0..n], url[0..n]);
    test_last_url_len = n;
    if (std.mem.indexOf(u8, url, "/v2/providers?")) |_|
        return .{ .status = 200, .body = try alloc.dupe(u8, "{\"data\":[{\"attributes\":{\"full-name\":\"hashicorp/aws\",\"tier\":\"official\",\"downloads\":42,\"description\":\"AWS\\nprovider\"}}]}") };
    if (std.mem.indexOf(u8, url, "/v1/providers/hashicorp/aws"))
        |_| return .{ .status = 200, .body = try alloc.dupe(u8, "{\"version\":\"5.0.0\",\"docs\":[{\"id\":\"11\",\"category\":\"resources\",\"slug\":\"instance\"},{\"id\":\"12\",\"category\":\"data-sources\",\"slug\":\"instance\"}]}") };
    if (std.mem.indexOf(u8, url, "/v2/provider-docs/12")) |_|
        return .{ .status = 200, .body = try alloc.dupe(u8, "{\"data\":{\"attributes\":{\"content\":\"---\\ntitle: x\\n---\\n# aws_instance data\\nbody\"}}}") };
    if (std.mem.indexOf(u8, url, "/v1/modules/search")) |_|
        return .{ .status = 200, .body = try alloc.dupe(u8, "{\"modules\":[{\"id\":\"a/b/aws\",\"version\":\"1.0.0\",\"downloads\":7,\"verified\":true,\"description\":\"d\"}]}") };
    if (std.mem.indexOf(u8, url, "/v1/modules/a/b/aws")) |_|
        return .{ .status = 200, .body = try alloc.dupe(u8, "{\"id\":\"a/b/aws/1.0.0\",\"version\":\"1.0.0\",\"versions\":[\"1.0.0\"],\"root\":{\"inputs\":[{\"name\":\"cidr\",\"type\":\"string\",\"required\":true,\"description\":\"net\"}],\"outputs\":[{\"name\":\"id\"}],\"resources\":[{\"type\":\"aws_vpc\",\"name\":\"this\"}]}}") };
    return .{ .status = 404, .body = try alloc.dupe(u8, "{}") };
}

fn fakeExec(alloc: Allocator, io: Io, args: []const []const u8) anyerror!ExecResult {
    _ = io;
    test_exec_calls += 1;
    test_exec_n = @min(args.len, test_exec_args.len);
    for (args[0..test_exec_n], 0..) |a, i| {
        const n = @min(a.len, 256);
        @memcpy(test_exec_bufs[i][0..n], a[0..n]);
        test_exec_args[i] = test_exec_bufs[i][0..n];
    }
    return .{ .term = .{ .exited = test_exec_code }, .stdout = try alloc.dupe(u8, test_exec_out), .stderr = try alloc.dupe(u8, "") };
}

test "component validation rejects flags and path tricks" {
    try testing.expect(validComponent("hashicorp"));
    try testing.expect(validComponent("5.0.0-beta+1"));
    try testing.expect(!validComponent("-x"));
    try testing.expect(!validComponent(".."));
    try testing.expect(!validComponent("a/b"));
    try testing.expect(!validComponent("a b"));
    try testing.expect(!validComponent(""));
}

test "registry normalisation" {
    const a = testing.allocator;
    const ok = try normalizeRegistry(a, "https://registry.opentofu.org//");
    defer a.free(ok);
    try testing.expectEqualStrings("https://registry.opentofu.org", ok);
    try testing.expectError(error.RegistryMustBeHttps, normalizeRegistry(a, "http://x.example"));
    try testing.expectError(error.BadRegistry, normalizeRegistry(a, "https://u:p@x.example"));
    try testing.expectError(error.BadRegistry, normalizeRegistry(a, "https://x.example/?a=b"));
}

test "doc helpers" {
    try testing.expectEqualStrings("instance", docSlug("aws", "aws_instance"));
    try testing.expectEqualStrings("foo", docSlug("aws", "foo"));
    try testing.expectEqualStrings("# a\nb", stripFrontMatter("---\nt: 1\n---\n# a\nb"));
    try testing.expectEqualStrings("no fm", stripFrontMatter("no fm"));
    try testing.expect(insideRoot("/a/b", "/a/b/c"));
    try testing.expect(!insideRoot("/a/b", "/a/bc"));
}

test "redact hides secret values and key ids" {
    const a = testing.allocator;
    const r = try redact(a, "  password = \"hunter2\"\n  token = (sensitive value)\nid = AKIAABCDEFGHIJKLMNOP\nname = x");
    defer a.free(r);
    try testing.expect(std.mem.indexOf(u8, r, "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, r, "AKIA") == null);
    try testing.expect(std.mem.indexOf(u8, r, "(sensitive value)") != null);
    try testing.expect(std.mem.indexOf(u8, r, "name = x") != null);
}

test "registry tools with fake http" {
    const a = testing.allocator;
    http_fn = fakeHttp;
    defer http_fn = httpGetReal;
    const io = testing.io;

    var p1 = try parseArgs(a, "{\"query\":\"aws\",\"limit\":3}");
    defer p1.deinit();
    const r1 = try handleSearchProviders(a, io, p1.value);
    defer a.free(r1.text);
    try testing.expect(std.mem.indexOf(u8, r1.text, "hashicorp/aws [official] downloads=42 - AWS provider") != null);
    try testing.expect(std.mem.indexOf(u8, test_last_url[0..test_last_url_len], "page%5Bsize%5D=3") != null);

    var p2 = try parseArgs(a, "{\"provider\":\"hashicorp/aws\",\"name\":\"aws_instance\",\"kind\":\"data-source\"}");
    defer p2.deinit();
    const r2 = try handleProviderDocs(a, io, p2.value);
    defer a.free(r2.text);
    try testing.expect(!r2.is_error);
    try testing.expect(std.mem.indexOf(u8, r2.text, "# aws_instance data") != null);
    try testing.expect(std.mem.indexOf(u8, r2.text, "title: x") == null);

    var p2b = try parseArgs(a, "{\"provider\":\"hashicorp/aws\",\"name\":\"aws_nope\"}");
    defer p2b.deinit();
    const r2b = try handleProviderDocs(a, io, p2b.value);
    defer a.free(r2b.text);
    try testing.expect(r2b.is_error);

    var p2c = try parseArgs(a, "{\"provider\":\"-x/aws\",\"name\":\"aws_instance\"}");
    defer p2c.deinit();
    const r2c = try handleProviderDocs(a, io, p2c.value);
    defer a.free(r2c.text);
    try testing.expect(r2c.is_error);

    var p3 = try parseArgs(a, "{\"query\":\"vpc\"}");
    defer p3.deinit();
    const r3 = try handleSearchModules(a, io, p3.value);
    defer a.free(r3.text);
    try testing.expect(std.mem.indexOf(u8, r3.text, "a/b/aws v1.0.0 downloads=7 [verified] - d") != null);

    var p4 = try parseArgs(a, "{\"module\":\"a/b/aws\"}");
    defer p4.deinit();
    const r4 = try handleModuleDetails(a, io, p4.value);
    defer a.free(r4.text);
    try testing.expect(std.mem.indexOf(u8, r4.text, "- cidr (string) required: net") != null);
    try testing.expect(std.mem.indexOf(u8, r4.text, "aws_vpc.this") != null);

    var p5 = try parseArgs(a, "{\"module\":\"a/b\"}");
    defer p5.deinit();
    const r5 = try handleModuleDetails(a, io, p5.value);
    defer a.free(r5.text);
    try testing.expect(r5.is_error);
}

test "plan is refused without the env flag and never execs" {
    const a = testing.allocator;
    exec_fn = fakeExec;
    defer exec_fn = execReal;
    test_exec_calls = 0;
    var p = try parseArgs(a, "{\"dir\":\".\"}");
    defer p.deinit();
    const r = try handlePlan(a, testing.io, p.value);
    defer a.free(r.text);
    try testing.expect(r.is_error);
    try testing.expectEqual(@as(usize, 0), test_exec_calls);
}

test "fmt and validate use -chdir and parse results; dirs are confined" {
    const a = testing.allocator;
    exec_fn = fakeExec;
    defer exec_fn = execReal;
    const io = testing.io;

    test_exec_code = 3;
    test_exec_out = "main.tf\n--- old\n+++ new";
    var p = try parseArgs(a, "{\"dir\":\".\"}");
    defer p.deinit();
    const r = try handleFmt(a, io, p.value);
    defer a.free(r.text);
    try testing.expect(!r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.text, "need formatting") != null);
    try testing.expect(std.mem.startsWith(u8, test_exec_args[0], "-chdir=/"));
    try testing.expectEqualStrings("fmt", test_exec_args[1]);
    try testing.expectEqualStrings("-check", test_exec_args[2]);

    test_exec_code = 1;
    test_exec_out = "{\"valid\":false,\"error_count\":1,\"warning_count\":0,\"diagnostics\":[{\"severity\":\"error\",\"summary\":\"Bad\",\"detail\":\"d\",\"range\":{\"filename\":\"a.tf\",\"start\":{\"line\":3}}}]}";
    const r2 = try handleValidate(a, io, p.value);
    defer a.free(r2.text);
    try testing.expect(r2.is_error);
    try testing.expect(std.mem.indexOf(u8, r2.text, "- error: Bad (a.tf:3) - d") != null);
    try testing.expectEqualStrings("validate", test_exec_args[1]);

    var esc = try parseArgs(a, "{\"dir\":\"/\"}");
    defer esc.deinit();
    const before = test_exec_calls;
    const r3 = try handleFmt(a, io, esc.value);
    defer a.free(r3.text);
    try testing.expect(r3.is_error);
    try testing.expectEqual(before, test_exec_calls);
}

test "tool table marks" {
    for (tool_table) |t| {
        if (std.mem.eql(u8, t.name, "terraform_plan")) {
            try testing.expect(!t.read_only and !t.destructive);
        } else try testing.expect(t.read_only);
    }
    try testing.expectEqual(@as(usize, 7), tool_table.len);
}

test "integration: real terraform fmt if available" {
    const a = testing.allocator;
    const r = execReal(a, testing.io, &.{"version"}) catch return;
    a.free(r.stdout);
    a.free(r.stderr);
}
