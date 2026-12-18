//! Ask GitHub about a branch and commit observed in a particular local worktree.
const std = @import("std");
const proc = @import("../util/proc.zig");
const gpa = std.heap.c_allocator;

pub const Target = struct {
    branch: []const u8,
    oid: []const u8,

    fn valid(t: Target) bool {
        return t.branch.len > 0 and t.branch[0] != '-' and std.mem.indexOfAny(u8, t.branch, "\x00\r\n\t :") == null and validOid(t.oid);
    }
};

pub const Pull = struct {
    number: u64,
    url: [:0]const u8,
    title: []const u8,
    state: enum { OPEN, MERGED, CLOSED },
    isDraft: bool,
    headRefName: []const u8,
    headRefOid: []const u8,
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

    fn validUrl(p: Pull) bool {
        const prefix = "https://github.com/";
        if (p.number == 0 or !std.mem.startsWith(u8, p.url, prefix)) return false;
        var parts = std.mem.splitScalar(u8, p.url[prefix.len..], '/');
        for (0..2) |_| {
            const name = parts.next() orelse return false;
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
            for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
        }
        var buf: [25]u8 = undefined;
        const tail = std.mem.print(&buf, "pull/{d}", .{p.number}) catch unreachable;
        return std.mem.eql(u8, parts.rest(), tail);
    }
};

fn validOid(oid: []const u8) bool {
    return (oid.len == 40 or oid.len == 64) and std.mem.indexOfNone(u8, oid, "0123456789abcdef") == null;
}

fn parse(text: []const u8, target: Target, known: ?u64) ?std.json.Parsed(Pull) {
    if (text.len > 64 * 1024) return null;
    const opts: std.json.ParseOptions = .{ .allocate = .alloc_always };
    // A list of exactly one: never pick between competing PRs for the same branch.
    const parsed: std.json.Parsed(Pull) = if (known != null)
        std.json.parseFromSlice(Pull, gpa, text, opts) catch return null
    else blk: {
        const list = std.json.parseFromSlice([1]Pull, gpa, text, opts) catch return null;
        break :blk .{ .arena = list.arena, .value = list.value[0] };
    };
    const p = parsed.value;
    // A verified PR may gain commits or close. A reused branch alone proves nothing.
    const matches = if (known) |number|
        p.number == number
    else
        p.state == .OPEN and std.mem.eql(u8, p.headRefOid, target.oid);
    if (matches and std.mem.eql(u8, p.headRefName, target.branch) and validOid(p.headRefOid) and
        p.validUrl() and std.mem.indexOfAny(u8, p.title, "\x00\r\n") == null) return parsed;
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
pub fn lookup(path: [:0]const u8, target: Target, known: ?u64, ctx: *anyopaque, done: Done) bool {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null or !target.valid() or known == 0) return false;
    var buf: [4096]u8 = undefined;
    const arg = if (known) |n|
        std.mem.printSentinel(&buf, "{d}", .{n}, 0) catch unreachable
    else
        std.mem.printSentinel(&buf, "--head={s}", .{target.branch}, 0) catch return false;
    const fields = "number,url,title,state,isDraft,headRefName,headRefOid,reviewDecision";
    const argv: []const [:0]const u8 = if (known != null)
        &.{ "gh", "pr", "view", arg, "--json", fields }
    else
        &.{ "gh", "pr", "list", "--state", "open", arg, "--limit", "2", "--json", fields };
    const req = gpa.create(Request) catch return false;
    req.* = .{ .target = target, .known = known, .ctx = ctx, .done = done };
    if (proc.runInRepo(path, argv, req, Request.answered)) return true;
    gpa.destroy(req);
    return false;
}

test "reject option-like or truncated targets before invoking gh" {
    for ([_][]const u8{ "", "--repo=another/repo", "a\x00b", "owner:branch" }) |branch| {
        const target: Target = .{ .branch = branch, .oid = "0123456789012345678901234567890123456789" };
        try std.testing.expect(!target.valid());
    }
    try std.testing.expect(!validOid("0123456"));
}

test "discover one open PR at the observed tip, then follow its number across new commits and closure" {
    const target: Target = .{ .branch = "fix/retry", .oid = "0123456789012345678901234567890123456789" };
    const fields =
        \\{"number":184,"url":"https://github.com/example/repo/pull/184","title":"Retry","isDraft":true,"headRefName":"fix/retry",
    ;
    const open = fields ++ "\"state\":\"OPEN\",\"headRefOid\":\"" ++ target.oid ++ "\"}";
    const list = "[" ++ open ++ "]";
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
        const closed = fields ++ "\"state\":\"" ++ state ++ "\",\"headRefOid\":\"" ++ advanced.oid ++ "\"}";
        try std.testing.expect(parse("[" ++ closed ++ "]", advanced, null) == null);
        try std.testing.expect(parse(closed, target, 185) == null);
        try std.testing.expect(parse(closed, .{ .branch = "other", .oid = target.oid }, 184) == null);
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
        const text = "{\"url\":\"" ++ url ++ "\",\"headRefOid\":\"" ++ target.oid ++ "\"," ++
            \\"number":1,"title":"Fix","isDraft":false,"headRefName":"fix","state":"OPEN"}
        ;
        try std.testing.expect(parse(text, target, 1) == null);
    }
}
