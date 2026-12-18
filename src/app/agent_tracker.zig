//! Links outlive the board's cards. Use observed commands or an explicitly supplied
//! PR URL, never the pane's screen or its launch directory.
const std = @import("std");
const glib = @import("glib");
const App = @import("app.zig").App;
const settings = @import("../settings/settings.zig");
const programs = @import("../icons/programs.zig");
const watch = @import("../rex/agent_watch.zig");
const github = @import("../rex/agent_pull.zig");
const proc = @import("../util/proc.zig");
const gpa = std.heap.c_allocator;

const Agent = struct {
    host: usize,
    block: []u8,
    root: watch.Root,
    seen: bool = true,
    work: ?*Work = null,
    // A new explicit target must verify before it replaces a good link.
    pending: ?*Work = null,

    fn release(a: Agent) void {
        if (a.pending) |w| w.retire();
        if (a.work) |w| w.retire();
        gpa.free(a.block);
    }
};

pub const Match = struct { path: ?[:0]const u8, pull: github.Pull };

pub const Tracker = struct {
    agents: std.ArrayList(Agent) = .empty,
    watcher: ?*watch.Watch = null,
    last_token: u64 = 0,
    clock: c_uint = 0,
    running: usize = 0,

    pub fn stop(t: *Tracker) void {
        if (t.watcher) |w| w.destroy();
        t.watcher = null;
        if (t.clock != 0) _ = glib.Source.remove(t.clock);
        t.clock = 0;
        for (t.agents.items) |a| a.release();
        t.agents.deinit(gpa);
        t.agents = .empty;
    }

    pub fn sync(t: *Tracker, app: *App) void {
        if (!settings.trackAgentPulls()) {
            if (t.watcher != null) t.stop();
            return;
        }
        if (!t.collect(app)) return;
        app.board.changed();
        if (t.agents.items.len == 0) return t.stop();
        var roots: std.ArrayList(watch.Root) = .empty;
        defer roots.deinit(gpa);
        for (t.agents.items) |a| roots.append(gpa, a.root) catch return t.stop();
        if (t.watcher == null) t.watcher = watch.Watch.create(t, activity) orelse return t.stop();
        t.watcher.?.setRoots(roots.items);
    }

    /// Use live views rather than the server's longer-lived cache of block details. A new
    /// foreground process in the same pane must not inherit a previous agent's results.
    fn collect(t: *Tracker, app: *App) bool {
        var roots_changed = false;
        for (t.agents.items) |*a| a.seen = false;
        for (app.hosts.items) |host| {
            const server = host.server;
            if (host.remote() or server.state != .online) continue;
            var views = server.views.valueIterator();
            while (views.next()) |v| for (v.*.windows) |window| for (window.layers) |layer| for (layer.blocks) |block| {
                if (!block.isTerminal()) continue;
                const info = server.blockInfo(block.id) orelse continue;
                const pid = info.foreground_pid orelse continue;
                // A status record can outlive its agent. Never follow a shell or editor just
                // because it inherited a pane that still has a status on the board.
                if (!programs.isAgent(info.program)) continue;
                for (t.agents.items) |*a| {
                    if (a.root.pid != pid) continue;
                    if (a.host == host.serial and std.mem.eql(u8, a.block, block.id)) a.seen = true;
                    break;
                } else {
                    t.agents.ensureUnusedCapacity(gpa, 1) catch continue;
                    const id = gpa.dupe(u8, block.id) catch continue;
                    t.last_token += 1;
                    t.agents.appendAssumeCapacity(.{ .host = host.serial, .block = id, .root = .{ .pid = pid, .token = t.last_token } });
                    roots_changed = true;
                }
            };
        }
        var i: usize = 0;
        while (i < t.agents.items.len) {
            if (t.agents.items[i].seen) {
                i += 1;
            } else {
                t.agents.swapRemove(i).release();
                roots_changed = true;
            }
        }
        return roots_changed;
    }

    /// Borrowed until the next main-loop callback. Cards copy the link, never keep this.
    pub fn match(t: *const Tracker, host: usize, block: []const u8) ?Match {
        for (t.agents.items) |a| {
            if (a.host != host or !std.mem.eql(u8, a.block, block)) continue;
            const w = a.work orelse return null;
            // An explicit --head or pasted link need not belong to the local checkout.
            return .{ .path = if (w.named == null) w.path else null, .pull = (w.pull orelse return null).value };
        }
        return null;
    }

    pub fn tokenFor(t: *const Tracker, host: usize, block: []const u8) ?u64 {
        for (t.agents.items) |a| {
            if (a.host == host and std.mem.eql(u8, a.block, block)) return a.root.token;
        }
        return null;
    }

    pub fn paste(t: *Tracker, token: u64, text: []const u8) void {
        for (t.agents.items) |*a| {
            if (a.root.token != token) continue;
            const url = github.parseUrl(text) orelse return t.owner().toast("Copy a GitHub pull request URL, then press Shift+P");
            return t.checkNamed(a, "", .{ .repo = url.repo }, url.number);
        }
    }

    fn checkNamed(t: *Tracker, a: *Agent, path: []const u8, target: github.Target, number: ?u64) void {
        const w = Work.create(t, path) orelse return;
        const mem = w.arena.allocator();
        const repo = if (target.repo) |r| mem.dupe(u8, r) catch return w.retire() else null;
        w.named = .{
            .repo = repo,
            .branch = mem.dupe(u8, target.branch) catch return w.retire(),
            .base = if (target.base) |base| mem.dupe(u8, base) catch return w.retire() else null,
            .edit_number = target.edit_number,
        };
        w.number = number;
        if (a.pending) |old| old.retire();
        a.pending = w;
        t.pump();
    }

    fn activity(ctx: *anyopaque, token: u64, path: []const u8, kind: watch.Kind, explicit: ?watch.Explicit) void {
        const t: *Tracker = @ptrCast(@alignCast(ctx));
        if (!validPath(path)) return;
        for (t.agents.items) |*a| {
            if (a.root.token != token) continue;
            if (explicit) |e| {
                if (e.branch.len != 0) return t.checkNamed(a, path, .{
                    .repo = e.repo,
                    .branch = e.branch,
                    .base = if (e.base.len != 0) e.base else null,
                    .edit_number = e.number,
                }, null);
            }
            if (kind == .refresh) {
                const w = a.work orelse return;
                if (w.head == null or !std.mem.eql(u8, w.path, path)) return;
                w.due = 0;
                w.tries = 0;
                return t.pump();
            }
            const w = Work.create(t, path) orelse return;
            if (explicit) |e| w.base = w.arena.allocator().dupe(u8, e.base) catch return w.retire();
            if (a.pending) |old| old.retire();
            a.pending = null;
            if (a.work) |old| {
                // An explicit base can target a different PR from the same checkout.
                if (w.base == null and old.named == null and std.mem.eql(u8, old.path, path)) {
                    w.pull = old.pull;
                    old.pull = null;
                }
                old.retire();
            }
            a.work = w;
            t.changed();
            t.pump();
            return;
        }
    }

    fn owner(t: *Tracker) *App {
        return @fieldParentPtr("agent_tracker", t);
    }

    fn changed(t: *Tracker) void {
        t.owner().board.changed();
    }

    /// Sleep until the next retry. In-flight commands wake the queue on completion.
    fn pump(t: *Tracker) void {
        if (t.clock != 0) _ = glib.Source.remove(t.clock);
        t.clock = 0;
        const now = glib.getMonotonicTime();
        var next: i64 = std.math.maxInt(i64);
        queue: for (t.agents.items) |a| {
            for ([_]?*Work{ a.pending, a.work }) |job| {
                if (t.running >= 4) break :queue;
                const w = job orelse continue;
                if (w.busy) continue;
                if (now >= w.due and w.start(now)) {
                    w.busy = true;
                    t.running += 1;
                } else next = @min(next, w.due);
            }
        }
        if (next != std.math.maxInt(i64)) {
            const ms = @max(1, @divTrunc(next - now, std.time.us_per_ms));
            t.clock = glib.timeoutAdd(@intCast(ms), &tick, t);
        }
    }

    fn tick(ctx: ?*anyopaque) callconv(.c) c_int {
        const t: *Tracker = @ptrCast(@alignCast(ctx.?));
        t.clock = 0;
        t.pump();
        return 0;
    }
};

fn validPath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "/") and path.len < 4096 and std.mem.indexOfAny(u8, path, "\x00\r\n") == null and std.unicode.utf8ValidateSlice(path);
}

fn parseHead(text: []const u8) ?github.Target {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    const oid = lines.first();
    if ((oid.len != 40 and oid.len != 64) or std.mem.indexOfNone(u8, oid, "0123456789abcdef") != null) return null;
    const ref = lines.next() orelse return null;
    const prefix = "refs/heads/";
    if (lines.next() != null or !std.mem.startsWith(u8, ref, prefix) or ref.len == prefix.len) return null;
    return .{ .oid = oid, .branch = ref[prefix.len..] };
}

/// A job owns its inputs through the last callback, even if the agent exits, another
/// checkout supersedes it, or tracking is turned off while gh is still answering.
const Work = struct {
    tracker: *Tracker,
    arena: std.heap.ArenaAllocator = .init(gpa),
    path: [:0]const u8,
    head: ?[]const u8 = null,
    base: ?[]const u8 = null,
    named: ?github.Target = null,
    number: ?u64 = null,
    pull: ?std.json.Parsed(github.Pull) = null,
    busy: bool = false,
    retired: bool = false,
    due: i64 = 0,
    tries: u8 = 0,

    fn create(t: *Tracker, path: []const u8) ?*Work {
        const w = gpa.create(Work) catch return null;
        w.* = .{ .tracker = t, .path = "" };
        w.path = w.arena.allocator().dupeSentinel(u8, path, 0) catch {
            w.retire();
            return null;
        };
        return w;
    }

    fn retire(w: *Work) void {
        w.retired = true;
        if (w.busy) return;
        if (w.pull) |p| p.deinit();
        w.arena.deinit();
        gpa.destroy(w);
    }

    fn start(w: *Work, now: i64) bool {
        if (w.path.len != 0 and w.head == null) {
            w.due = std.math.maxInt(i64);
            if (w.named != null) return proc.runInRepo(w.path, &.{ "git", "remote", "get-url", "origin" }, w, originDone);
            return proc.runInRepo(w.path, &.{ "git", "rev-parse", "HEAD", "--symbolic-full-name", "HEAD" }, w, gitDone);
        }
        // A push can precede PR creation. Retry quickly at first, then back off.
        const delays = [_]i64{ 5, 20, 60, 300 };
        const wait = if (w.pull != null) 120 else delays[@min(w.tries, delays.len - 1)];
        w.due = now + wait * std.time.us_per_s;
        w.tries +|= 1;
        var target = w.named orelse parseHead(w.head.?).?;
        if (w.base) |base| target.base = base;
        // Explicit repo lookups must not depend on a temporary worktree surviving.
        const path = if (target.repo == null) w.path else null;
        const number = if (w.pull) |p| p.value.number else w.number;
        if (github.lookup(path, target, number, w, pullDone)) return true;
        w.failed();
        return false;
    }

    fn failed(w: *Work) void {
        if (w.retired or w.pull != null or w.named == null) return;
        if (w.number != null or w.tries >= 4) w.due = std.math.maxInt(i64);
        if (w.number != null) w.tracker.owner().toast("Couldn’t verify that PR. Check the URL and gh sign-in.");
    }

    fn originDone(ctx: ?*anyopaque, output: ?[]const u8) void {
        const w: *Work = @ptrCast(@alignCast(ctx.?));
        defer w.finish();
        if (w.retired) return;
        const repo = github.originRepo(output orelse return, w.named.?.repo) orelse return;
        w.named.?.repo = w.arena.allocator().dupe(u8, repo) catch return;
        w.path = "";
        w.due = 0;
    }

    fn gitDone(ctx: ?*anyopaque, output: ?[]const u8) void {
        const w: *Work = @ptrCast(@alignCast(ctx.?));
        defer w.finish();
        if (w.retired) return;
        const target = parseHead(output orelse "");
        if (w.pull) |p| {
            // A local commit may not have been pushed yet. Keep an open PR on the same
            // branch, but don't let a reused branch inherit an old closed PR.
            if (target == null or !std.mem.eql(u8, p.value.headRefName, target.?.branch) or
                (p.value.state != .OPEN and !std.mem.eql(u8, p.value.headRefOid, target.?.oid.?)))
            {
                p.deinit();
                w.pull = null;
                w.tracker.changed();
            }
        }
        if (target == null) return;
        w.head = w.arena.allocator().dupe(u8, output.?) catch return;
        w.due = 0;
    }

    fn pullDone(ctx: *anyopaque, result: ?std.json.Parsed(github.Pull)) void {
        const w: *Work = @ptrCast(@alignCast(ctx));
        defer w.finish();
        const p = result orelse return w.failed();
        if (w.retired or (w.pull != null and !std.ascii.eqlIgnoreCase(w.pull.?.value.url, p.value.url))) return p.deinit();
        if (w.named != null and w.pull == null) {
            for (w.tracker.agents.items) |*a| {
                if (a.pending != w) continue;
                if (a.work) |old| old.retire();
                a.pending = null;
                a.work = w;
                if (w.number != null) w.tracker.owner().toast("Pull request linked");
                break;
            } else return p.deinit();
        }
        if (w.pull) |old| old.deinit();
        w.pull = p;
        w.due = if (p.value.state == .OPEN) glib.getMonotonicTime() + 120 * std.time.us_per_s else std.math.maxInt(i64);
        w.tracker.changed();
    }

    fn finish(w: *Work) void {
        const t = w.tracker;
        t.running -= 1;
        w.busy = false;
        if (w.retired) w.retire();
        t.pump();
    }
};

test "only a named branch and a complete commit identify the observed work" {
    const oid = "0123456789012345678901234567890123456789";
    const target = parseHead(oid ++ "\nrefs/heads/feat/feed\n").?;
    try std.testing.expectEqualStrings("feat/feed", target.branch);
    try std.testing.expectEqualStrings(oid, target.oid.?);
    try std.testing.expect(parseHead(oid ++ "\nHEAD\n") == null);
    try std.testing.expect(parseHead(oid ++ "\nrefs/heads/a\nextra\n") == null);
    try std.testing.expect(parseHead("123\nrefs/heads/main\n") == null);
    try std.testing.expect(!validPath("relative") and !validPath("/tmp/bad\x00path"));
}

test "only live local agents are followed, independently of status and board visibility" {
    const allocator = std.testing.allocator;
    const view = @import("../rex/view.zig");
    const Server = @import("../rex/server.zig").Server;
    const Host = @import("app.zig").Host;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"session_id":"s","windows":[{"window_id":"w","layers":[{"layer_id":"l","kind":"tiled","blocks":[{"block_id":"b","creator_name":"com.superlogical.terminal"}]}]}]}
    , .{});
    defer parsed.deinit();
    const v = (try view.parse(parsed.value)).?;
    defer v.destroy();
    var url = "unix:///test".*;
    var server: Server = .{ .url = &url, .client_label = &.{}, .state = .online };
    defer server.views.deinit(allocator);
    defer server.blocks.deinit(allocator);
    try server.views.put(allocator, "s", v);
    var program = "node/pi".*;
    try server.blocks.put(allocator, "b", .{ .foreground_pid = 123, .program = &program, .has_status = true, .status = .working });
    var app: App = .{ .app = undefined };
    defer app.hosts.deinit(allocator);
    var host: Host = .{ .app = &app, .label = &.{}, .server = &server, .workspace = undefined, .page = undefined, .shot = undefined };
    try app.hosts.append(allocator, &host);
    const t = &app.agent_tracker;
    defer t.stop();
    try std.testing.expect(t.collect(&app));
    const token = t.agents.items[0].root.token;
    Tracker.activity(t, token, "/repo", .refresh, null);
    try std.testing.expect(t.agents.items[0].work == null and t.running == 0);
    const info = server.blockInfo("b").?;
    info.status = .done;
    try std.testing.expect(!t.collect(&app));
    try std.testing.expectEqual(token, t.agents.items[0].root.token);
    info.foreground_pid = 456;
    try std.testing.expect(t.collect(&app));
    try std.testing.expect(t.agents.items[0].root.token != token);
    var shell = "bash".*;
    info.program = &shell;
    try std.testing.expect(t.collect(&app) and t.agents.items.len == 0);
    info.program = &program;
    server.state = .offline;
    try std.testing.expect(!t.collect(&app));
    server.state = .online;
    var remote = "ssh://elsewhere".*;
    server.url = &remote;
    try std.testing.expect(!t.collect(&app));
    server.url = &url;
    try std.testing.expect(t.collect(&app));
    server.views.clearRetainingCapacity();
    try std.testing.expect(t.collect(&app) and t.agents.items.len == 0);
}

test "stopping drops the agent and disconnects a pending discovery" {
    var t: Tracker = .{ .running = 1 };
    const w = Work.create(&t, "/test") orelse return error.OutOfMemory;
    w.busy = true;
    try t.agents.append(gpa, .{ .host = 1, .block = try gpa.dupe(u8, "block"), .root = .{ .pid = 2, .token = 1 }, .work = w });
    t.stop();
    try std.testing.expect(w.retired and t.match(1, "block") == null);
    Work.gitDone(w, "0123456789012345678901234567890123456789\nrefs/heads/test\n");
    try std.testing.expect(t.running == 0 and t.clock == 0);
}
