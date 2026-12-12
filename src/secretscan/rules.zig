//! Hand-written secret matchers (no regex engine). Pure functions over a single
//! line of text; no allocation, no I/O. Rule shapes follow the gitleaks default
//! config (recalled, not fetched; see main.zig header).

const std = @import("std");

pub const ALLOW_MARKER = "zmcp-secretscan:allow";
/// Longer lines are scanned only up to this many bytes (minified bundles).
pub const MAX_LINE: usize = 64 * 1024;

/// Byte range of the *secret* inside the line (what gets redacted).
pub const Hit = struct { start: usize, end: usize };

pub const Rule = struct {
    id: []const u8,
    desc: []const u8,
    find: *const fn (line: []const u8, from: usize) ?Hit,
    /// Skip the placeholder suppression (e.g. PEM headers are never placeholders).
    no_placeholder: bool = false,
};

/// Order matters: specific rules first, generic ones last. A later rule never
/// reports a span that overlaps an earlier finding on the same line.
pub const rules = [_]Rule{
    .{ .id = "private-key", .desc = "PEM private key header (RSA/EC/DSA/OPENSSH/PGP/PKCS8)", .find = findPrivateKey, .no_placeholder = true },
    .{ .id = "aws-access-key-id", .desc = "AWS access key id (AKIA/ASIA/ABIA/ACCA/A3T + 16)", .find = findAwsId },
    .{ .id = "github-token", .desc = "GitHub token (ghp_/gho_/ghu_/ghs_/ghr_/github_pat_)", .find = findGithub },
    .{ .id = "gitlab-pat", .desc = "GitLab personal access token (glpat-)", .find = findGitlab },
    .{ .id = "slack-token", .desc = "Slack token (xoxa-/xoxb-/xoxp-/xoxr-/xoxs-)", .find = findSlack },
    .{ .id = "stripe-key", .desc = "Stripe live secret/restricted key (sk_live_/rk_live_)", .find = findStripe },
    .{ .id = "anthropic-api-key", .desc = "Anthropic API key (sk-ant-)", .find = findAnthropic },
    .{ .id = "openai-api-key", .desc = "OpenAI API key (sk-proj-/sk-svcacct-/sk-)", .find = findOpenai },
    .{ .id = "google-api-key", .desc = "Google API key (AIza + 35)", .find = findGoogle },
    .{ .id = "jwt", .desc = "JSON Web Token (eyJ...header.payload.signature)", .find = findJwt },
    .{ .id = "url-credentials", .desc = "Password embedded in a URL (scheme://user:pass@host)", .find = findUrlCreds },
    .{ .id = "aws-secret-key", .desc = "40-char AWS secret access key next to an aws/secret label", .find = findAwsSecret },
    .{ .id = "generic-secret", .desc = "password/secret/token/api_key assigned a high-entropy literal", .find = findGeneric },
};

// ---------------------------------------------------------------------------
// character helpers
// ---------------------------------------------------------------------------

fn isAlnum(c: u8) bool {
    return std.ascii.isAlphanumeric(c);
}
fn isWord(c: u8) bool {
    return isAlnum(c) or c == '_';
}
fn isWordDash(c: u8) bool {
    return isWord(c) or c == '-';
}
fn isB64Url(c: u8) bool {
    return isWordDash(c);
}
fn isB64Std(c: u8) bool {
    return isAlnum(c) or c == '/' or c == '+' or c == '=';
}
fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn runLen(s: []const u8, start: usize, comptime pred: fn (u8) bool) usize {
    var i = start;
    while (i < s.len and pred(s[i])) i += 1;
    return i - start;
}

fn boundaryBefore(line: []const u8, i: usize) bool {
    return i == 0 or !isAlnum(line[i - 1]);
}

pub fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    return indexOfIgnoreCase(hay, needle, 0) != null;
}

pub fn indexOfIgnoreCase(hay: []const u8, needle: []const u8, from: usize) ?usize {
    if (needle.len == 0) return from;
    if (hay.len < needle.len) return null;
    var i = from;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Shannon entropy in bits per byte.
pub fn entropy(s: []const u8) f64 {
    if (s.len == 0) return 0;
    var counts = [_]u32{0} ** 256;
    for (s) |c| counts[c] += 1;
    const n: f64 = @floatFromInt(s.len);
    var h: f64 = 0;
    for (counts) |cnt| {
        if (cnt == 0) continue;
        const p = @as(f64, @floatFromInt(cnt)) / n;
        h -= p * std.math.log2(p);
    }
    return h;
}

// ---------------------------------------------------------------------------
// prefixed-token scanner
// ---------------------------------------------------------------------------

fn scanPrefixes(
    line: []const u8,
    from: usize,
    prefixes: []const []const u8,
    comptime pred: fn (u8) bool,
    min_tail: usize,
    max_tail: usize, // 0 = unbounded
) ?Hit {
    var i = from;
    while (i < line.len) : (i += 1) {
        if (!boundaryBefore(line, i)) continue;
        for (prefixes) |p| {
            if (!std.mem.startsWith(u8, line[i..], p)) continue;
            var n = runLen(line, i + p.len, pred);
            if (n < min_tail) continue;
            if (max_tail != 0 and n > max_tail) n = max_tail;
            return .{ .start = i, .end = i + p.len + n };
        }
    }
    return null;
}

fn earliest(a: ?Hit, b: ?Hit) ?Hit {
    if (a == null) return b;
    if (b == null) return a;
    return if (a.?.start <= b.?.start) a else b;
}

fn findAwsId(line: []const u8, from: usize) ?Hit {
    var i = from;
    while (i + 20 <= line.len) : (i += 1) {
        if (line[i] != 'A') continue;
        const p = line[i..];
        const ok = std.mem.startsWith(u8, p, "AKIA") or std.mem.startsWith(u8, p, "ASIA") or
            std.mem.startsWith(u8, p, "ABIA") or std.mem.startsWith(u8, p, "ACCA") or
            (std.mem.startsWith(u8, p, "A3T") and (std.ascii.isUpper(p[3]) or std.ascii.isDigit(p[3])));
        if (!ok or !boundaryBefore(line, i)) continue;
        var good = true;
        for (p[4..20]) |c| {
            if (!((c >= 'A' and c <= 'Z') or (c >= '2' and c <= '7'))) {
                good = false;
                break;
            }
        }
        if (!good) continue;
        if (i + 20 < line.len and isAlnum(line[i + 20])) continue;
        return .{ .start = i, .end = i + 20 };
    }
    return null;
}

fn findGithub(line: []const u8, from: usize) ?Hit {
    const a = scanPrefixes(line, from, &.{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_" }, isAlnum, 36, 255);
    const b = scanPrefixes(line, from, &.{"github_pat_"}, isWord, 22, 255);
    return earliest(a, b);
}

fn findGitlab(line: []const u8, from: usize) ?Hit {
    return scanPrefixes(line, from, &.{"glpat-"}, isWordDash, 20, 0);
}

fn findSlack(line: []const u8, from: usize) ?Hit {
    var f = from;
    while (scanPrefixes(line, f, &.{ "xoxa-", "xoxb-", "xoxp-", "xoxr-", "xoxs-" }, isWordDash, 10, 0)) |h| {
        for (line[h.start + 5 .. h.end]) |c| if (std.ascii.isDigit(c)) return h;
        f = h.end;
    }
    return null;
}

fn findStripe(line: []const u8, from: usize) ?Hit {
    return scanPrefixes(line, from, &.{ "sk_live_", "rk_live_", "sk_prod_", "rk_prod_" }, isAlnum, 10, 99);
}

fn findAnthropic(line: []const u8, from: usize) ?Hit {
    return scanPrefixes(line, from, &.{"sk-ant-"}, isWordDash, 32, 0);
}

fn findOpenai(line: []const u8, from: usize) ?Hit {
    const a = scanPrefixes(line, from, &.{ "sk-proj-", "sk-svcacct-", "sk-admin-" }, isWordDash, 20, 0);
    const b = scanPrefixes(line, from, &.{"sk-"}, isAlnum, 40, 0);
    return earliest(a, b);
}

fn findGoogle(line: []const u8, from: usize) ?Hit {
    return scanPrefixes(line, from, &.{"AIza"}, isWordDash, 35, 35);
}

fn findJwt(line: []const u8, from: usize) ?Hit {
    var i = from;
    while (i + 3 <= line.len) : (i += 1) {
        if (!std.mem.startsWith(u8, line[i..], "eyJ") or !boundaryBefore(line, i)) continue;
        const n1 = runLen(line, i, isB64Url);
        if (n1 < 10) continue;
        var j = i + n1;
        if (j >= line.len or line[j] != '.') continue;
        j += 1;
        const n2 = runLen(line, j, isB64Url);
        if (n2 < 10) continue;
        j += n2;
        if (j >= line.len or line[j] != '.') continue;
        j += 1;
        const n3 = runLen(line, j, isB64Url);
        if (n3 < 10) continue;
        return .{ .start = i, .end = j + n3 };
    }
    return null;
}

fn isLetterOrSpace(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == ' ';
}

fn findPrivateKey(line: []const u8, from: usize) ?Hit {
    var f = from;
    while (indexOfIgnoreCase(line, "-----begin ", f)) |s| {
        f = s + 1;
        const body = s + "-----begin ".len;
        const q = indexOfIgnoreCase(line, "private key", body) orelse continue;
        if (q - body > 24) continue;
        if (runLen(line, body, isLetterOrSpace) < q - body) continue;
        var j = q + "private key".len;
        const extra = runLen(line, j, isLetterOrSpace);
        if (extra > 8) continue;
        j += extra;
        if (!std.mem.startsWith(u8, line[j..], "-----")) continue;
        return .{ .start = s, .end = j + 5 };
    }
    return null;
}

// ---------------------------------------------------------------------------
// URL credentials
// ---------------------------------------------------------------------------

fn isUserinfoChar(c: u8) bool {
    return switch (c) {
        '/', '?', '#', '@', ' ', '\t', '"', '\'', '<', '>', '`', '\\' => false,
        else => c > 0x20 and c < 0x7f,
    };
}

fn findUrlCreds(line: []const u8, from: usize) ?Hit {
    var f = from;
    while (std.mem.indexOfPos(u8, line, f, "://")) |p| {
        f = p + 3;
        // scheme: at least one letter immediately before
        if (p == 0 or !std.ascii.isAlphabetic(line[p - 1])) continue;
        const ui = runLen(line, p + 3, isUserinfoChar);
        const at = p + 3 + ui;
        if (at >= line.len or line[at] != '@') continue;
        if (at + 1 >= line.len or !isHostStart(line[at + 1])) continue;
        const userinfo = line[p + 3 .. at];
        const colon = std.mem.indexOfScalar(u8, userinfo, ':') orelse continue;
        if (colon == 0) continue;
        const pw = userinfo[colon + 1 ..];
        if (pw.len < 3) continue;
        if (urlPwPlaceholder(pw)) continue;
        return .{ .start = p + 3 + colon + 1, .end = at };
    }
    return null;
}

fn isHostStart(c: u8) bool {
    return isAlnum(c) or c == '[';
}

fn urlPwPlaceholder(pw: []const u8) bool {
    switch (pw[0]) {
        '$', '{', '<', '%', '*', '[', '@', ':' => return true,
        else => {},
    }
    const names = [_][]const u8{ "password", "pass", "passwd", "pwd", "secret", "user", "username", "token", "changeme" };
    for (names) |n| if (std.ascii.eqlIgnoreCase(pw, n)) return true;
    return false;
}

// ---------------------------------------------------------------------------
// AWS secret near label
// ---------------------------------------------------------------------------

fn findAwsSecret(line: []const u8, from: usize) ?Hit {
    var i = from;
    while (i + 40 <= line.len) : (i += 1) {
        if (!isB64Std(line[i])) continue;
        if (i > 0 and isB64Std(line[i - 1])) continue;
        const n = runLen(line, i, isB64Std);
        if (n != 40) {
            i += n - 1;
            continue;
        }
        i += n - 1;
        const tok = line[i + 1 - n .. i + 1];
        const start = i + 1 - n;
        // label must appear before the token on the same line
        const before = line[0..start];
        if (!(containsIgnoreCase(before, "aws") and containsIgnoreCase(before, "secret"))) continue;
        // must follow an assignment-ish delimiter
        var k = start;
        while (k > 0 and (line[k - 1] == '"' or line[k - 1] == '\'' or isSpace(line[k - 1]))) k -= 1;
        if (k == 0 or (line[k - 1] != '=' and line[k - 1] != ':')) continue;
        if (isAllHex(tok)) continue;
        if (entropy(tok) < 4.0) continue;
        return .{ .start = start, .end = start + 40 };
    }
    return null;
}

fn isAllHex(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

// ---------------------------------------------------------------------------
// generic assignment
// ---------------------------------------------------------------------------

const keywords = [_][]const u8{ "password", "passwd", "secret", "token", "api_key", "apikey", "api-key", "access_key", "private_key" };

fn isKeyChar(c: u8) bool {
    return isWordDash(c) or c == '.';
}

fn keyHasKeyword(key: []const u8) bool {
    for (keywords) |k| if (containsIgnoreCase(key, k)) return true;
    return false;
}

fn isUnquotedChar(c: u8) bool {
    return isAlnum(c) or c == '+' or c == '/' or c == '=' or c == '_' or c == '.' or c == '-';
}

fn findGeneric(line: []const u8, from: usize) ?Hit {
    var i = from;
    while (i < line.len) : (i += 1) {
        const op = line[i];
        if (op != '=' and op != ':') continue;
        // skip comparisons (==, !=, <=, >=, ===) and `::` paths
        if (op == '=' and i + 1 < line.len and line[i + 1] == '=') {
            i += 1;
            continue;
        }
        if (i > 0 and (line[i - 1] == '!' or line[i - 1] == '=' or line[i - 1] == '<' or line[i - 1] == '>' or (op == ':' and line[i - 1] == ':'))) continue;
        if (op == ':' and i + 1 < line.len and (line[i + 1] == ':' or line[i + 1] == '/')) continue;
        // key before the operator
        var k = i;
        while (k > 0 and isSpace(line[k - 1])) k -= 1;
        if (k > 0 and (line[k - 1] == '"' or line[k - 1] == '\'')) k -= 1;
        const kend = k;
        while (k > 0 and isKeyChar(line[k - 1])) k -= 1;
        if (kend == k or !keyHasKeyword(line[k..kend])) continue;
        // value after the operator
        var v = i + 1;
        if (op == '=' and v < line.len and line[v] == '>') v += 1; // =>
        while (v < line.len and isSpace(line[v])) v += 1;
        if (v >= line.len) continue;
        const q = line[v];
        if (q == '"' or q == '\'' or q == '`') {
            const close = std.mem.indexOfScalarPos(u8, line, v + 1, q) orelse continue;
            const val = line[v + 1 .. close];
            if (genericQuotedOk(val)) return .{ .start = v + 1, .end = close };
            i = close;
        } else {
            const n = runLen(line, v, isUnquotedChar);
            const val = line[v .. v + n];
            if (n >= 20 and genericUnquotedOk(val)) return .{ .start = v, .end = v + n };
            i = v + n;
        }
    }
    return null;
}

fn charClasses(s: []const u8) u8 {
    var lo = false;
    var up = false;
    var dg = false;
    var sy = false;
    for (s) |c| {
        if (std.ascii.isLower(c)) lo = true else if (std.ascii.isUpper(c)) up = true else if (std.ascii.isDigit(c)) dg = true else sy = true;
    }
    return @as(u8, @intFromBool(lo)) + @intFromBool(up) + @intFromBool(dg) + @intFromBool(sy);
}

fn genericQuotedOk(val: []const u8) bool {
    if (val.len < 8 or val.len > 256) return false;
    for (val) |c| if (c <= 0x20 or c >= 0x7f) return false;
    switch (val[0]) {
        '$', '{', '<', '%', '@' => return false,
        else => {},
    }
    if (std.mem.indexOf(u8, val, "${") != null or std.mem.indexOf(u8, val, "{{") != null) return false;
    if (std.mem.indexOfScalar(u8, val, '(') != null or std.mem.indexOf(u8, val, "://") != null) return false;
    if (charClasses(val) < 2) return false;
    if (isEnvVarName(val)) return false;
    return entropy(val) >= 3.0;
}

/// FOO_API_KEY style names are references to a secret, not the secret.
fn isEnvVarName(v: []const u8) bool {
    var us = false;
    for (v) |c| {
        if (c == '_') us = true else if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c))) return false;
    }
    return us;
}

fn genericUnquotedOk(val: []const u8) bool {
    var dg = false;
    var al = false;
    for (val) |c| {
        if (std.ascii.isDigit(c)) dg = true;
        if (std.ascii.isAlphabetic(c)) al = true;
    }
    if (!dg or !al) return false;
    return entropy(val) >= 3.5;
}

// ---------------------------------------------------------------------------
// placeholders
// ---------------------------------------------------------------------------

pub fn isPlaceholder(s: []const u8) bool {
    if (s.len == 0) return true;
    const subs = [_][]const u8{ "example", "dummy", "placeholder", "changeme", "redacted", "replace_me", "replace-me", "<your", "${", "{{" };
    for (subs) |p| if (containsIgnoreCase(s, p)) return true;
    // xxxx runs (any case), or one repeated character
    var run: usize = 0;
    for (s) |c| {
        if (c == 'x' or c == 'X') {
            run += 1;
            if (run >= 4) return true;
        } else run = 0;
    }
    if (s.len >= 6) {
        var same = true;
        for (s[1..]) |c| if (c != s[0]) {
            same = false;
            break;
        };
        if (same) return true;
    }
    // your_..._here
    if (s.len >= 8 and std.ascii.startsWithIgnoreCase(s, "your") and std.ascii.endsWithIgnoreCase(s, "here")) return true;
    return false;
}

// ---------------------------------------------------------------------------
// per-line driver
// ---------------------------------------------------------------------------

pub const LineHit = struct { rule: u8, start: u32, end: u32 };

/// Scan one line (no newline). Writes up to buf.len hits, returns the count.
pub fn scanLine(line_in: []const u8, buf: []LineHit) usize {
    const line = if (line_in.len > MAX_LINE) line_in[0..MAX_LINE] else line_in;
    if (line.len < 8) return 0;
    if (std.mem.indexOf(u8, line, ALLOW_MARKER) != null) return 0;
    var n: usize = 0;
    for (rules, 0..) |r, ri| {
        var from: usize = 0;
        while (from < line.len) {
            const h = r.find(line, from) orelse break;
            from = if (h.end > from) h.end else from + 1;
            if (n >= buf.len) return n;
            var overlap = false;
            for (buf[0..n]) |e| {
                if (h.start < e.end and e.start < h.end) overlap = true;
            }
            if (overlap) continue;
            if (!r.no_placeholder and isPlaceholder(line[h.start..h.end])) continue;
            buf[n] = .{ .rule = @intCast(ri), .start = @intCast(h.start), .end = @intCast(h.end) };
            n += 1;
        }
    }
    std.mem.sort(LineHit, buf[0..n], {}, struct {
        fn lt(_: void, a: LineHit, b: LineHit) bool {
            return a.start < b.start;
        }
    }.lt);
    return n;
}

/// Redacted preview: a few leading characters (at most 4, and at most a third
/// of the secret) plus the length. Never more.
pub fn writePreview(w: *std.Io.Writer, secret: []const u8) !void {
    const show = @min(4, secret.len / 3);
    var tmp: [4]u8 = undefined;
    for (secret[0..show], 0..) |c, i| tmp[i] = if (c > 0x20 and c < 0x7f) c else '?';
    try w.print("{s}***[len={d}]", .{ tmp[0..show], secret.len });
}

// ---------------------------------------------------------------------------
// tests (fixtures are assembled from fragments so this file holds no
// contiguous token that scanners or push protection would flag)
// ---------------------------------------------------------------------------

const t = std.testing;

pub const fx = struct {
    pub const aws_id = "AK" ++ "IA" ++ "Z5ZFKKIBJ5J6WJIB";
    pub const gh = "gh" ++ "p_" ++ "u8jzPde0IgxLd6GncfBAepfJBd0Kh8oOOL8d";
    pub const gh_pat = "github" ++ "_pat_" ++ "KLzdocJ2isAjIhKtJ0RlgLKOmxgJTeKdNnFRIBXuDL7DxtpYlSXpfKtHF4vUCsMehGAkWvj7FAc9QeWJKY";
    pub const gl = "gl" ++ "pat-" ++ "40uvSwMFLZDe1f8rESQe";
    pub const slack = "xo" ++ "xb-" ++ "dUStPKR0CsT-y4Qwb8DwkNhF";
    pub const stripe = "sk" ++ "_live_" ++ "dnXsiVpzz63FfkCzJr4i0B3J";
    pub const openai_proj = "sk" ++ "-proj-" ++ "rTAwR4y9ojfljoQoaF1LlqsajAIxNKu8iS2G8NPRVdD53X83";
    pub const openai_legacy = "sk" ++ "-" ++ "RZJzzzzgEOzdmenCkhvMdgaKjIg8xNbe3nNyjOq9wMxEhh2F";
    pub const anthropic = "sk" ++ "-ant-" ++ "api03-DEEtfjgVvVqE1SkHbn88HxjSI6bWHtP3fS2qHx6kwXoIIXGvOoNZYW2mZp0z-VZomHFwUbbYrEqmSM9wCZ7Uw9xfogo";
    pub const google = "AI" ++ "za" ++ "EmvnEN5N1aE6PwZPf1Qh6yYTWmE4lBYOvfZ";
    pub const pem = "-----BEG" ++ "IN RSA PRIVATE KEY-----";
    pub const jwt = "ey" ++ "JhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c";
    pub const aws_secret = "bnr3yBdGBLEPH1qhT61qtc4xatws8phP9nhFyJfm"; // zmcp-secretscan:allow
    pub const generic = "GCJbW56eCuNGMGmSrCGIZEG8";
    pub const url_pw = "pSH4487q7J58m1";
};

fn expectRule(line: []const u8, id: []const u8) !void {
    var buf: [8]LineHit = undefined;
    const n = scanLine(line, &buf);
    for (buf[0..n]) |h| if (std.mem.eql(u8, rules[h.rule].id, id)) return;
    std.debug.print("expected rule {s} on: {s}\n", .{ id, line });
    return error.TestExpectedRule;
}

fn expectNone(line: []const u8) !void {
    var buf: [8]LineHit = undefined;
    try t.expectEqual(@as(usize, 0), scanLine(line, &buf));
}

test "positive: every rule" {
    try expectRule("key = " ++ fx.aws_id, "aws-access-key-id");
    try expectRule("aws_secret_access_key = \"" ++ fx.aws_secret ++ "\"", "aws-secret-key");
    try expectRule("export GITHUB=" ++ fx.gh, "github-token");
    try expectRule("x " ++ fx.gh_pat, "github-token");
    try expectRule("x " ++ fx.gl, "gitlab-pat");
    try expectRule("x " ++ fx.slack, "slack-token");
    try expectRule("x " ++ fx.stripe, "stripe-key");
    try expectRule("x " ++ fx.openai_proj, "openai-api-key");
    try expectRule("x " ++ fx.openai_legacy, "openai-api-key");
    try expectRule("x " ++ fx.anthropic, "anthropic-api-key");
    try expectRule("x " ++ fx.google, "google-api-key");
    try expectRule(fx.pem, "private-key");
    try expectRule("-----begin openssh private key-----", "private-key"); // zmcp-secretscan:allow
    try expectRule("-----BEGIN PGP PRIVATE KEY BLOCK-----", "private-key"); // zmcp-secretscan:allow
    try expectRule("-----BEGIN PRIVATE KEY-----", "private-key"); // zmcp-secretscan:allow
    try expectRule("Authorization: " ++ fx.jwt, "jwt");
    try expectRule("password = \"" ++ fx.generic ++ "\"", "generic-secret");
    try expectRule("\"api_key\": \"" ++ fx.generic ++ "\"", "generic-secret");
    try expectRule("TOKEN=" ++ fx.generic, "generic-secret");
    try expectRule("db = postgres://admin:" ++ fx.url_pw ++ "@db.internal:5432/app", "url-credentials");
}

test "negative: lookalikes" {
    try expectNone("AKIA short");
    try expectNone("AKIAabcdefghijklmnop"); // lowercase tail
    try expectNone("task-" ++ "RZJzzzzgEOzdmenCkhvMdgaKjIg8xNbe3nNyjOq9wMxEhh2F"); // sk- not at boundary
    try expectNone("ghp_tooshort");
    try expectNone("sk_live_abc"); // too short
    try expectNone("-----BEGIN CERTIFICATE-----");
    try expectNone("-----BEGIN PUBLIC KEY-----");
    try expectNone("eyJhbGci.short.x");
    try expectNone("password = \"short\"");
    try expectNone("password = \"alllowercaseletters\""); // one char class
    try expectNone("password = \"${DB_PASSWORD_VALUE}\"");
    try expectNone("password = getPasswordFromVault(ctx)");
    try expectNone("if password == \"" ++ fx.generic ++ "\" {}"); // comparison
    try expectNone("max_tokens: 4096,");
    try expectNone("key_env = \"GROQ_API_KEY\" // token");
    try expectNone("token_env: \"OPENAI_API_KEY_1\"");
    try expectNone("url = https://example.org/path:with@odd");
    try expectNone("db = postgres://admin:pass@localhost/app"); // placeholder password
    try expectNone("db = postgres://user:${PW}@localhost/app");
}

test "placeholders suppressed" {
    try expectNone("k = AKIAIOSFODNN7EXAMPLE");
    try expectNone("k = AKIAXXXXXXXXXXXXXXXX");
    try expectNone("x " ++ "gh" ++ "p_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx");
    try expectNone("api_key = \"your_api_key_here\"");
    try expectNone("secret = \"EXAMPLE_secret_Value1\"");
    try expectNone("token: \"changeme123\"");
    try t.expect(isPlaceholder("aaaaaaaaaa"));
    try t.expect(!isPlaceholder(fx.generic));
}

test "allow comment suppresses line" {
    try expectNone("k = " ++ fx.aws_id ++ " // zmcp-secretscan:allow");
    try expectNone("# zmcp-secretscan:allow\tpassword = \"" ++ fx.generic ++ "\"");
}

test "generic does not duplicate a specific finding" {
    var buf: [8]LineHit = undefined;
    const n = scanLine("token = \"" ++ fx.gh ++ "\"", &buf);
    try t.expectEqual(@as(usize, 1), n);
    try t.expectEqualStrings("github-token", rules[buf[0].rule].id);
}

test "preview never leaks more than 4 chars" {
    var out: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try writePreview(&w, fx.gh);
    try t.expectEqualStrings("ghp_***[len=40]", w.buffered());
    var w2 = std.Io.Writer.fixed(&out);
    try writePreview(&w2, "abcdef");
    try t.expectEqualStrings("ab***[len=6]", w2.buffered());
    var w3 = std.Io.Writer.fixed(&out);
    try writePreview(&w3, "ab");
    try t.expectEqualStrings("***[len=2]", w3.buffered());
}

test "entropy sanity" {
    try t.expect(entropy("aaaaaaaa") < 0.01);
    try t.expect(entropy(fx.generic) > 3.5);
}
