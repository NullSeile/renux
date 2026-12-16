//! Git context for the agent board. Only local folders are looked up. Jobs belong to the
//! cache, never a card or a host: either may have gone away by the time a command answers.
const std = @import("std");
const glib = @import("glib");
const Board = @import("board.zig").Board;
const Server = @import("../rex/server.zig").Server;
const proc = @import("../util/proc.zig");
const settings = @import("../settings/settings.zig");
const gpa = std.heap.c_allocator;

pub const Repo = struct {
    common: []const u8,
    project: []const u8,
    branch: ?[]const u8,

    // Linked worktrees have different checkout names, but share the main repo's Git directory.
    fn parse(text: []const u8) ?Repo {
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
        const root = lines.next() orelse return null;
        const common = lines.next() orelse return null;
        const ref = lines.next() orelse return null;
        if (lines.next() != null or !std.mem.startsWith(u8, root, "/") or !std.mem.startsWith(u8, common, "/")) return null;
        const main = if (std.mem.endsWith(u8, common, "/.git")) std.fs.path.dirname(common) orelse root else root;
        const prefix = "refs/heads/";
        const branch = if (std.mem.startsWith(u8, ref, prefix) and ref.len > prefix.len) ref[prefix.len..] else null;
        return .{ .common = common, .project = std.fs.path.basename(main), .branch = branch };
    }

    /// Sort by name, keeping unrelated repositories of the same name apart. Other panes go last.
    pub fn order(a: ?Repo, b: ?Repo) std.math.Order {
        const x = a orelse return if (b == null) .eq else .gt;
        const y = b orelse return .lt;
        const by_name = std.mem.order(u8, x.project, y.project);
        return if (by_name == .eq) std.mem.order(u8, x.common, y.common) else by_name;
    }
};

/// Staged and unstaged changes together, relative to HEAD. Git's --numstat gives
/// tab-separated counts independent of locale, with two dashes for a binary file.
pub const Summary = struct {
    files: usize = 0,
    added: u64 = 0,
    removed: u64 = 0,

    fn parse(text: []const u8) ?Summary {
        var total: Summary = .{};
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.splitScalar(u8, line, '\t');
            const plus = fields.next() orelse return null;
            const minus = fields.next() orelse return null;
            if (fields.rest().len == 0) return null;
            total.files += 1;
            if (std.mem.eql(u8, plus, "-") and std.mem.eql(u8, minus, "-")) continue;
            const added = std.fmt.parseInt(u64, plus, 10) catch return null;
            const removed = std.fmt.parseInt(u64, minus, 10) catch return null;
            total.added = std.math.add(u64, total.added, added) catch return null;
            total.removed = std.math.add(u64, total.removed, removed) catch return null;
        }
        return if (total.files == 0) null else total;
    }
};

test "checkout summary counts binary files and renames but not clean or invalid output" {
    const summary = Summary.parse("12\t4\tsrc/main.zig\n-\t-\timage.png\n0\t0\t{old => new}/name\n2\t8\tfile name\n").?;
    try std.testing.expectEqual(Summary{ .files = 4, .added = 14, .removed = 12 }, summary);
    try std.testing.expect(Summary.parse("") == null);
    try std.testing.expect(Summary.parse("1\t2\ta\ninvalid output\n") == null);
    try std.testing.expect(Summary.parse("1\t-\tb\n") == null);
}

pub const Pull = struct {
    number: u64,
    url: [:0]const u8,
    title: []const u8,
    state: enum { OPEN, MERGED, CLOSED },
    isDraft: bool,
    headRefName: []const u8,

    pub fn status(p: Pull) []const u8 {
        return switch (p.state) {
            .OPEN => if (p.isDraft) "Draft" else "Open",
            .MERGED => "Merged",
            .CLOSED => "Closed",
        };
    }

    fn parse(text: []const u8, branch: []const u8) ?std.json.Parsed(Pull) {
        const parsed = std.json.parseFromSlice(Pull, gpa, text, .{ .allocate = .alloc_always }) catch return null;
        const p = parsed.value;
        // A checkout may have switched branches while gh was asking GitHub.
        if (std.mem.eql(u8, branch, p.headRefName) and p.number > 0 and std.mem.startsWith(u8, p.url, "https://") and
            std.mem.indexOfAny(u8, p.url, "\x00\r\n\t ") == null) return parsed;
        parsed.deinit();
        return null;
    }
};

pub const Cache = struct {
    folders: std.ArrayList(*Folder) = .empty,
    running: usize = 0,

    /// Called once per visible card. The board's existing clock drives retries, including
    /// negative results (not a checkout, no PR, missing tools, offline).
    pub fn lookup(cache: *Cache, board: *Board, pwd: []const u8) ?*Folder {
        const st = &settings.current;
        if (!(st.board_projects or st.board_branches or st.board_pull_requests or st.board_git_summary) or !board.shown()) return null;
        var buf: [4096]u8 = undefined;
        const path = Server.folderPath(&buf, pwd) orelse return null;
        if (std.mem.indexOfAny(u8, path, "\x00\r\n") != null or !std.unicode.utf8ValidateSlice(path)) return null;
        const f = for (cache.folders.items) |f| {
            if (std.mem.eql(u8, f.path, path)) break f;
        } else blk: {
            cache.folders.ensureUnusedCapacity(gpa, 1) catch return null;
            const copy = gpa.dupeSentinel(u8, path, 0) catch return null;
            const f = gpa.create(Folder) catch {
                gpa.free(copy);
                return null;
            };
            f.* = .{ .board = board, .path = copy };
            cache.folders.appendAssumeCapacity(f);
            break :blk f;
        };
        f.used = true;
        // Don't start a process per pane all at once. Each completion schedules another pass.
        if (!f.busy and cache.running < 4 and f.start(glib.getMonotonicTime())) {
            cache.running += 1;
            f.busy = true;
        }
        return f;
    }

    /// Keep only the folders still on the board and those whose command hasn't answered yet.
    pub fn sweep(cache: *Cache) void {
        var i: usize = 0;
        while (i < cache.folders.items.len) {
            const f = cache.folders.items[i];
            if (f.used or f.busy) {
                f.used = false;
                i += 1;
                continue;
            }
            _ = cache.folders.swapRemove(i);
            f.clearPull();
            if (f.text) |t| gpa.free(t);
            gpa.free(f.path);
            gpa.destroy(f);
        }
    }
};

pub const Folder = struct {
    board: *Board,
    path: [:0]u8,
    used: bool = false,
    busy: bool = false,
    next_git: i64 = 0,
    next_pr: i64 = 0,
    next_summary: i64 = 0,
    summary: ?Summary = null,
    text: ?[]u8 = null,
    repo: ?Repo = null,
    pull: ?std.json.Parsed(Pull) = null,

    fn start(f: *Folder, now: i64) bool {
        if (now >= f.next_git) {
            f.next_git = now + 15 * std.time.us_per_s;
            if (proc.runInRepo(f.path, &.{ "git", "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir", "--symbolic-full-name", "HEAD" }, f, gitDone)) return true;
            f.setGit(null);
        } else if (settings.current.board_git_summary and now >= f.next_summary and f.repo != null) {
            f.next_summary = now + 15 * std.time.us_per_s;
            // Ask for the whole checkout even from a subfolder, without external diff tools.
            if (proc.runInRepo(f.path, &.{ "git", "--no-optional-locks", "-c", "core.quotePath=true", "diff", "--numstat", "--no-relative", "--no-ext-diff", "--no-textconv", "--no-color", "HEAD", "--" }, f, summaryDone)) return true;
            f.summary = null;
        } else if (settings.current.board_pull_requests and now >= f.next_pr and f.repo != null and f.repo.?.branch != null) {
            f.next_pr = now + 120 * std.time.us_per_s;
            if (proc.runInRepo(f.path, &.{ "gh", "pr", "view", "--json", "number,url,title,state,isDraft,headRefName" }, f, pullDone)) return true;
            f.clearPull();
        }
        return false;
    }

    fn setGit(f: *Folder, output: ?[]const u8) void {
        if (f.text) |old| {
            if (output != null and std.mem.eql(u8, old, output.?)) return;
            gpa.free(old);
        }
        f.clearPull();
        f.next_pr = 0;
        f.summary = null;
        f.next_summary = 0;
        f.text = if (output) |t| gpa.dupe(u8, t) catch null else null;
        f.repo = Repo.parse(f.text orelse "");
    }

    fn clearPull(f: *Folder) void {
        if (f.pull) |p| p.deinit();
        f.pull = null;
    }

    fn gitDone(ctx: ?*anyopaque, output: ?[]const u8) void {
        const f: *Folder = @ptrCast(@alignCast(ctx.?));
        f.setGit(output);
        f.finished();
    }

    fn summaryDone(ctx: ?*anyopaque, output: ?[]const u8) void {
        const f: *Folder = @ptrCast(@alignCast(ctx.?));
        f.summary = Summary.parse(output orelse "");
        f.finished();
    }

    fn pullDone(ctx: ?*anyopaque, output: ?[]const u8) void {
        const f: *Folder = @ptrCast(@alignCast(ctx.?));
        f.clearPull();
        if (output) |text| f.pull = Pull.parse(text, f.repo.?.branch.?);
        f.finished();
    }

    fn finished(f: *Folder) void {
        f.busy = false;
        f.board.git.running -= 1;
        f.board.changed();
    }
};

test "board groups linked worktrees, not unrelated checkouts, and handles detached HEAD" {
    const a = Repo.parse("/work/renux\n/work/renux/.git\nrefs/heads/fix/retry\n").?;
    const b = Repo.parse("/tmp/another tree\n/work/renux/.git\nHEAD\n").?;
    const c = Repo.parse("/other/renux\n/other/renux/.git\nrefs/heads/main\n").?;
    try std.testing.expectEqualStrings("renux", b.project);
    try std.testing.expectEqualStrings("fix/retry", a.branch.?);
    try std.testing.expect(b.branch == null and Repo.parse("") == null);
    try std.testing.expect(Repo.order(a, b) == .eq and Repo.order(a, c) != .eq);
    try std.testing.expect(Repo.order(a, null) == .lt and Repo.order(null, null) == .eq);
}

test "a PR must match the checkout and link to HTTPS; changing branch drops it" {
    const fields =
        \\"number":184,"title":"Retry","state":"OPEN","isDraft":true,"headRefName":"fix/retry"}
    ;
    const text = "{\"url\":\"https://github.com/example/repo/pull/184\"," ++ fields;
    try std.testing.expect(Pull.parse(text, "main") == null);
    try std.testing.expect(Pull.parse("{\"url\":\"file:///tmp/test\"," ++ fields, "fix/retry") == null);
    var f: Folder = .{ .board = undefined, .path = undefined };
    defer f.setGit(null);
    const git = "/work/repo\n/work/repo/.git\nrefs/heads/fix/retry\n";
    f.setGit(git);
    f.pull = Pull.parse(text, f.repo.?.branch.?);
    f.next_pr = 42;
    f.summary = .{ .files = 2 };
    f.setGit(git);
    try std.testing.expectEqualStrings("Draft", f.pull.?.value.status());
    try std.testing.expect(f.next_pr == 42 and f.summary.?.files == 2);
    f.setGit("/work/repo\n/work/repo/.git\nrefs/heads/main\n");
    try std.testing.expect(f.pull == null and f.next_pr == 0 and f.summary == null);
}
