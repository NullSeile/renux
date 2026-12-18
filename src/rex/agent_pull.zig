//! Verify a worktree commit, an explicit PR head, or a pasted GitHub PR link.
const std = @import("std");
const proc = @import("../util/proc.zig");
const gpa = std.heap.c_allocator;

pub const Target = struct {
    branch: []const u8 = "",
    oid: ?[]const u8 = null,
    repo: ?[]const u8 = null,
    base: ?[]const u8 = null,
    // An observed edit is a local filter, not a verified number to send to GitHub.
    edit_number: ?u64 = null,

    fn valid(t: Target, known: ?u64) bool {
        if (known == 0 or t.edit_number == 0) return false;
        if (t.edit_number != null and (t.branch.len == 0 or t.oid != null or t.repo == null)) return false;
        if (t.repo) |repo| if (!validRepo(repo)) return false;
        if (t.branch.len == 0) return t.repo != null and t.oid == null and known != null;
        if (t.oid) |oid| {
            if (!validOid(oid)) return false;
        } else if (t.repo == null or (t.base == null and t.edit_number == null)) return false;
        return t.branch[0] != '-' and std.mem.indexOfAny(u8, t.branch, "\x00\r\n\t :") == null;
    }
};

fn validRepo(repo: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, repo, '/') orelse return false;
    const owner = repo[0..slash];
    const name = repo[slash + 1 ..];
    if (owner.len == 0 or owner.len > 39 or !std.ascii.isAlphanumeric(owner[0])) return false;
    if (name.len == 0 or name.len > 100 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (owner) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

/// Only the observed checkout can establish the host. A bare --repo slug could
/// refer to a different forge. Do not forward any command arguments to GitHub.
pub fn originRepo(output: []const u8, requested: ?[]const u8) ?[]const u8 {
    const remote = std.mem.trimEnd(u8, output, "\r\n");
    for ([_][]const u8{ "https://github.com/", "git@github.com:", "ssh://git@github.com/" }) |prefix| {
        if (!std.mem.startsWith(u8, remote, prefix)) continue;
        const end = if (std.mem.endsWith(u8, remote, ".git")) remote.len - 4 else remote.len;
        const slug = remote[prefix.len..end];
        if (!validRepo(slug)) return null;
        if (requested) |r| if (!std.ascii.eqlIgnoreCase(slug, r)) return null;
        return slug;
    }
    return null;
}

/// The returned owner/name borrows the caller's text.
pub fn parseUrl(text: []const u8) ?struct { repo: []const u8, number: u64 } {
    const url = std.mem.trim(u8, text, " \t\r\n");
    const prefix = "https://github.com/";
    if (!std.mem.startsWith(u8, url, prefix)) return null;
    const path = url[prefix.len..];
    const sep = std.mem.lastIndexOf(u8, path, "/pull/") orelse return null;
    const repo = path[0..sep];
    const digits = path[sep + "/pull/".len ..];
    if (!validRepo(repo) or digits.len == 0 or digits.len > 20 or digits[0] == '0') return null;
    if (std.mem.indexOfNone(u8, digits, "0123456789") != null) return null;
    return .{ .repo = repo, .number = std.fmt.parseInt(u64, digits, 10) catch return null };
}

pub const Pull = struct {
    number: u64,
    url: [:0]const u8,
    title: []const u8,
    state: enum { OPEN, MERGED, CLOSED },
    isDraft: bool,
    headRefName: []const u8,
    headRefOid: []const u8,
    baseRefName: ?[]const u8 = null,
    isCrossRepository: ?bool = null,
    reviewDecision: ?[]const u8 = null,

    pub fn status(p: Pull) []const u8 {
        if (p.state == .MERGED) return "Merged";
        if (p.state == .CLOSED) return "Closed";
        if (p.isDraft) return "Draft";
        const review = p.reviewDecision orelse return "Open";
        if (std.mem.eql(u8, review, "CHANGES_REQUESTED")) return "Changes requested";
        if (std.mem.eql(u8, review, "APPROVED")) return "Approved";
        if (std.mem.eql(u8, review, "REVIEW_REQUIRED")) return "Needs review";
        return "Open";
    }

    fn matches(p: Pull, target: Target, known: ?u64) bool {
        if (std.mem.indexOfAny(u8, p.url, " \t\r\n") != null or std.mem.indexOfAny(u8, p.title, "\x00\r\n") != null) return false;
        const link = parseUrl(p.url) orelse return false;
        if (link.number != p.number or !validOid(p.headRefOid) or std.mem.indexOfAny(u8, p.headRefName, "\x00\r\n") != null) return false;
        if (target.repo) |repo| if (!std.ascii.eqlIgnoreCase(repo, link.repo)) return false;
        if (target.edit_number) |n| if (n != p.number) return false;
        if (target.branch.len == 0) return target.repo != null and known == p.number;
        if (!std.mem.eql(u8, p.headRefName, target.branch)) return false;
        // Without a commit, the same branch name on a fork is not enough.
        if (target.oid == null and p.isCrossRepository != false) return false;
        if (known) |number| return p.number == number;
        if (target.base) |base| if (!std.mem.eql(u8, p.baseRefName orelse return false, base)) return false;
        return p.state == .OPEN and (target.oid == null or std.mem.eql(u8, p.headRefOid, target.oid.?));
    }
};

fn validOid(oid: []const u8) bool {
    return (oid.len == 40 or oid.len == 64) and std.mem.indexOfNone(u8, oid, "0123456789abcdef") == null;
}

fn parse(text: []const u8, target: Target, known: ?u64) ?std.json.Parsed(Pull) {
    if (text.len > 64 * 1024) return null;
    const opts: std.json.ParseOptions = .{ .allocate = .alloc_always };
    // A bare owner/repo may refer to another host. Match observed branches and PR
    // numbers locally rather than sending them. Abstain if the list could be truncated.
    if (known == null and target.oid == null) {
        const list = std.json.parseFromSlice([]Pull, gpa, text, opts) catch return null;
        var match: ?Pull = null;
        if (list.value.len < 31) {
            for (list.value) |p| {
                if (!p.matches(target, null)) continue;
                if (match != null) {
                    list.deinit();
                    return null;
                }
                match = p;
            }
        }
        if (match) |p| return .{ .arena = list.arena, .value = p };
        list.deinit();
        return null;
    }
    // For commit-based discovery the server has already filtered by branch.
    const parsed: std.json.Parsed(Pull) = if (known != null)
        std.json.parseFromSlice(Pull, gpa, text, opts) catch return null
    else blk: {
        const list = std.json.parseFromSlice([1]Pull, gpa, text, opts) catch return null;
        break :blk .{ .arena = list.arena, .value = list.value[0] };
    };
    if (parsed.value.matches(target, known)) return parsed;
    parsed.deinit();
    return null;
}

const Done = *const fn (*anyopaque, ?std.json.Parsed(Pull)) void;
const Request = struct {
    target: Target,
    known: ?u64,
    ctx: *anyopaque,
    done: Done,

    fn answered(data: ?*anyopaque, output: ?[]const u8) void {
        const req: *Request = @ptrCast(@alignCast(data.?));
        defer gpa.destroy(req);
        req.done(req.ctx, if (output) |text| parse(text, req.target, req.known) else null);
    }
};

/// Keep target alive through done, which owns the result. False means no callback.
/// Only pass a known number for this target and compare the previous URL on return.
pub fn lookup(path: ?[:0]const u8, target: Target, known: ?u64, ctx: *anyopaque, done: Done) bool {
    if (!target.valid(known) or (path == null and target.repo == null)) return false;
    // Use a neutral cwd for explicit links, still clearing inherited Git and gh settings.
    const cwd = path orelse "/";
    if (!std.fs.path.isAbsolute(cwd) or std.mem.indexOfScalar(u8, cwd, 0) != null) return false;
    var buf: [4096]u8 = undefined;
    const arg = if (known) |n|
        std.mem.printSentinel(&buf, "{d}", .{n}, 0) catch unreachable
    else
        std.mem.printSentinel(&buf, "--head={s}", .{target.branch}, 0) catch return false;
    const fields = "number,url,title,state,isDraft,headRefName,headRefOid,reviewDecision,isCrossRepository,baseRefName";
    var repo_buf: [160]u8 = undefined;
    const repo = if (target.repo) |name| std.mem.printSentinel(&repo_buf, "github.com/{s}", .{name}, 0) catch return false else "";
    const argv: []const [:0]const u8 = if (known != null)
        &.{ "gh", "pr", "view", arg, "--json", fields, "--repo", repo }
    else if (target.oid == null)
        &.{ "gh", "pr", "list", "--state", "open", "--limit", "31", "--json", fields, "--repo", repo }
    else
        &.{ "gh", "pr", "list", "--state", "open", arg, "--limit", "2", "--json", fields, "--repo", repo };
    const req = gpa.create(Request) catch return false;
    req.* = .{ .target = target, .known = known, .ctx = ctx, .done = done };
    const count = if (target.repo == null) argv.len - 2 else argv.len;
    if (proc.runInRepo(cwd, argv[0..count], req, Request.answered)) return true;
    gpa.destroy(req);
    return false;
}

test "an explicit repo must agree with a canonical GitHub.com origin" {
    try std.testing.expectEqualStrings("o/r", originRepo("git@github.com:o/r.git\n", "O/r").?);
    try std.testing.expectEqualStrings("o/r", originRepo("https://github.com/o/r", null).?);
    try std.testing.expect(originRepo("https://github.com/o/r", "elsewhere/r") == null);
    for ([_][]const u8{ "https://enterprise.test/o/r", "https://github.com.invalid/o/r", "https://github.com/o/r/extra", "not a URL" }) |remote| {
        try std.testing.expect(originRepo(remote, "o/r") == null);
    }
}

test "manual links only accept a public GitHub PR URL with optional outer whitespace" {
    const parsed = parseUrl(" \thttps://github.com/Example/re.po/pull/184\r\n").?;
    try std.testing.expectEqualStrings("Example/re.po", parsed.repo);
    try std.testing.expectEqual(184, parsed.number);
    for ([_][]const u8{
        "http://github.com/a/b/pull/1",
        "https://other.example/a/b/pull/1",
        "https://github.com/a/b/pull/01",
        "https://github.com/a/b/pull/1/files",
        "https://github.com/a/b/pull/+2",
        "https://github.com/a/b/pull/18446744073709551616",
    }) |text| {
        try std.testing.expect(parseUrl(text) == null);
    }
    for ([_][]const u8{ "--web/r", "a/b/x", "a/..", "x/y\x00", "evil.com/owner/repo" }) |repo| {
        try std.testing.expect(!validRepo(repo));
    }
}

test "reject option-like or truncated targets before invoking gh" {
    for ([_][]const u8{ "", "--repo=another/repo", "a\x00b", "owner:branch" }) |branch| {
        const target: Target = .{ .branch = branch, .oid = "0123456789012345678901234567890123456789" };
        try std.testing.expect(!target.valid(null));
    }
    try std.testing.expect(!validOid("0123456"));
}

test "discover one open PR at the observed tip, then follow its number across new commits and closure" {
    const target: Target = .{ .branch = "fix/retry", .oid = "0123456789012345678901234567890123456789" };
    const fields =
        \\{"number":184,"url":"https://github.com/example/repo/pull/184","title":"Retry","isDraft":true,"headRefName":"fix/retry",
    ;
    const open = fields ++ "\"state\":\"OPEN\",\"headRefOid\":\"" ++ target.oid.? ++ "\"}";
    const list = "[" ++ open ++ "]";
    const named: Target = .{ .repo = "Example/repo", .branch = target.branch, .base = "main" };
    const same = "[{\"baseRefName\":\"main\",\"isCrossRepository\":false," ++ open[1..] ++ "]";
    var different_base = named;
    different_base.base = "release";
    try std.testing.expect(parse(same, different_base, null) == null);
    try std.testing.expect(parse(same[0 .. same.len - 1] ++ "," ++ same[1..], named, null) == null);
    const fork = "[{\"isCrossRepository\":true," ++ open[1..] ++ "]";
    const edit: Target = .{ .branch = target.branch, .repo = "example/repo", .edit_number = 184 };
    try std.testing.expect(edit.valid(null));
    const edited = parse(same, edit, null).?;
    defer edited.deinit();
    try std.testing.expect(parse(same, .{ .branch = target.branch, .repo = edit.repo, .edit_number = 185 }, null) == null);
    try std.testing.expect(parse(same, .{ .branch = "main", .repo = edit.repo, .edit_number = 184 }, null) == null);
    try std.testing.expect(parse(same, .{ .branch = target.branch, .repo = "other/repo", .edit_number = 184 }, null) == null);
    try std.testing.expect(parse(fork, edit, null) == null);
    const requested = parse(same, named, null).?;
    defer requested.deinit();
    try std.testing.expect(parse(fork, named, null) == null);
    try std.testing.expect(parse(list, named, null) == null);
    try std.testing.expect(parse(same, .{ .repo = "other/repo", .branch = target.branch }, null) == null);
    try std.testing.expect(parse(same, .{ .branch = "other" }, null) == null);
    const parsed = parse(list, target, null).?;
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Draft", parsed.value.status());
    var reviewed = parsed.value;
    reviewed.isDraft = false;
    reviewed.reviewDecision = "APPROVED";
    try std.testing.expectEqualStrings("Approved", reviewed.status());
    reviewed.state = .MERGED;
    try std.testing.expectEqualStrings("Merged", reviewed.status());
    try std.testing.expect(parse("[]", target, null) == null);
    try std.testing.expect(parse("[{}]", target, null) == null);
    try std.testing.expect(parse("[" ++ open ++ "," ++ open ++ "]", target, null) == null);
    try std.testing.expect(parse(list, .{ .branch = "other", .oid = target.oid }, null) == null);
    const advanced: Target = .{ .branch = target.branch, .oid = "012345678901234567890123456789012345678a" };
    try std.testing.expect(parse(list, advanced, null) == null);
    inline for (.{ "MERGED", "CLOSED" }) |state| {
        const closed = fields ++ "\"state\":\"" ++ state ++ "\",\"headRefOid\":\"" ++ advanced.oid.? ++ "\"}";
        try std.testing.expect(parse("[" ++ closed ++ "]", advanced, null) == null);
        try std.testing.expect(parse(closed, target, 185) == null);
        try std.testing.expect(parse(closed, .{ .branch = "other", .oid = target.oid }, 184) == null);
        const manual = parse(closed, .{ .repo = "example/repo" }, 184).?;
        defer manual.deinit();
        try std.testing.expect(parse(closed, .{ .repo = "other/repo" }, 184) == null);
        try std.testing.expect(parse(closed, .{ .repo = "example/repo" }, 185) == null);
        const updated = parse(closed, target, 184).?;
        defer updated.deinit();
        try std.testing.expectEqualStrings(state, @tagName(updated.value.state));
    }
}

test "reject malformed PR URLs and links to other numbers or hosts" {
    const target: Target = .{ .branch = "fix", .oid = "0123456789012345678901234567890123456789" };
    inline for (.{
        "file:///tmp/test",              "https://github.com.evil/a/b/pull/1", "https://github.com/a/../pull/1",
        "https://github.com/a/b/pull/2", "https://github.com/a/b/pull/1?x",    "https://github.com/a/b/pull/1\\u0000",
    }) |url| {
        const text = "{\"url\":\"" ++ url ++ "\",\"headRefOid\":\"" ++ target.oid.? ++ "\"," ++
            \\"number":1,"title":"Fix","isDraft":false,"headRefName":"fix","state":"OPEN"}
        ;
        try std.testing.expect(parse(text, target, 1) == null);
    }
}
