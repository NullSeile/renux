//! An executable opening is only a wakeup, not evidence about a pane. Look down from
//! known local agents, not across /proc. A short Git process can finish between frames.
const std = @import("std");
const glib = @import("glib");
const linux = std.os.linux;
const supported = @import("builtin").os.tag == .linux;
const gpa = std.heap.c_allocator;
const Path = [4096]u8;
const max_roots = 128;
const max_children = 64;

pub const Root = struct { pid: i32, token: u64 };
pub const Kind = enum { commit, push, create, refresh, edit, api };
pub const Explicit = struct { repo: ?[]const u8, branch: []const u8, base: []const u8, number: ?u64 };
pub const Notify = *const fn (*anyopaque, u64, []const u8, Kind, ?Explicit) void;

// Only the repo, branch names and PR number survive the scan. The idle owns its copy, and the
// callback borrows slices into it, even if gh has already exited.
const Selectors = struct {
    repo: [141]u8 = @splat(0),
    head: [256]u8 = @splat(0),
    base: [256]u8 = @splat(0),
    repo_len: usize = 0,
    head_len: usize = 0,
    base_len: usize = 0,
    number: ?u64 = null,

    fn explicit(s: *const Selectors) ?Explicit {
        if (s.base_len == 0 and s.number == null) return null;
        return .{
            .repo = if (s.repo_len == 0) null else s.repo[0..s.repo_len],
            .branch = s.head[0..s.head_len],
            .base = s.base[0..s.base_len],
            .number = s.number,
        };
    }
};

// An open /proc/<pid> directory never follows a recycled PID.
const Pin = struct { root: Root, fd: i32 };

/// Owned by the main thread. The worker holds a reference, as does each queued idle.
pub const Watch = struct {
    ctx: *anyopaque,
    notify: Notify,
    wake: i32,
    refs: std.atomic.Value(u32) = .init(2),
    lock: glib.Mutex = std.mem.zeroes(glib.Mutex),
    closed: bool = false,
    pins: [max_roots]Pin = undefined,
    count: usize = 0,

    pub fn create(ctx: *anyopaque, notify: Notify) ?*Watch {
        if (!supported) return null;
        const w = gpa.create(Watch) catch return null;
        const wake = asFd(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK)) orelse {
            gpa.destroy(w);
            return null;
        };
        w.* = .{ .ctx = ctx, .notify = notify, .wake = wake };
        const thread = std.Thread.spawn(.{}, Worker.run, .{w}) catch {
            _ = linux.close(wake);
            gpa.destroy(w);
            return null;
        };
        thread.detach();
        return w;
    }

    pub fn setRoots(w: *Watch, roots: []const Root) void {
        if (!supported) return;
        if (roots.len > max_roots) return w.setRoots(&.{});
        if (roots.len == w.count) {
            for (roots, w.pins[0..w.count]) |r, p| {
                if (!std.meta.eql(r, p.root)) break;
            } else return;
        }
        var next: [max_roots]Pin = undefined;
        for (roots, 0..) |r, i| {
            const fd = for (w.pins[0..w.count]) |p| {
                if (p.root.pid == r.pid) break duplicate(p.fd);
            } else procDir(r.pid);
            next[i] = .{ .root = r, .fd = fd orelse -1 };
        }
        w.lock.lock();
        defer w.lock.unlock();
        for (w.pins[0..w.count]) |p| if (p.fd >= 0) {
            _ = linux.close(p.fd);
        };
        w.count = roots.len;
        @memcpy(w.pins[0..w.count], next[0..w.count]);
        w.signal();
    }

    pub fn destroy(w: *Watch) void {
        if (!supported) return;
        w.lock.lock();
        w.closed = true;
        w.signal();
        w.lock.unlock();
        w.unref();
    }

    fn signal(w: *Watch) void {
        const one: u64 = 1;
        while (linux.errno(linux.write(w.wake, std.mem.asBytes(&one), 8)) == .INTR) {}
    }

    fn unref(w: *Watch) void {
        if (w.refs.fetchSub(1, .acq_rel) != 1) return;
        for (w.pins[0..w.count]) |p| if (p.fd >= 0) {
            _ = linux.close(p.fd);
        };
        _ = linux.close(w.wake);
        w.lock.clear();
        gpa.destroy(w);
    }

    const Notice = struct { watch: *Watch, root: Root, path: []u8, kind: Kind, selectors: Selectors };

    fn post(w: *Watch, root: Root, path: []const u8, kind: Kind, selectors: Selectors) void {
        if (w.refs.load(.monotonic) >= max_children + 2) return;
        const n = gpa.create(Notice) catch return;
        n.* = .{ .watch = w, .root = root, .path = gpa.dupe(u8, path) catch return gpa.destroy(n), .kind = kind, .selectors = selectors };
        _ = w.refs.fetchAdd(1, .monotonic);
        _ = glib.idleAdd(&deliver, n);
    }

    fn deliver(data: ?*anyopaque) callconv(.c) c_int {
        const n: *Notice = @ptrCast(@alignCast(data.?));
        const w = n.watch;
        defer w.unref();
        defer gpa.destroy(n);
        defer gpa.free(n.path);
        if (!w.closed) for (w.pins[0..w.count]) |p| {
            if (std.meta.eql(p.root, n.root)) {
                w.notify(w.ctx, n.root.token, n.path, n.kind, n.selectors.explicit());
                break;
            }
        };
        return 0;
    }
};

const Child = struct {
    root: Root,
    pid: i32,
    pidfd: i32,
    log: i32,
    path: []u8,
    sent: bool = false,

    fn alive(c: Child) bool {
        var fd = linux.pollfd{ .fd = c.pidfd, .events = linux.POLL.IN };
        return linux.poll(@ptrCast(&fd), 1, 0) == 0;
    }
};

const Worker = struct {
    watch: *Watch,
    events: i32,
    git: []const u8,
    gh: []const u8,
    pins: [max_roots]Pin = undefined,
    count: usize = 0,
    active: std.ArrayList(Child) = .empty,

    fn run(w: *Watch) void {
        defer w.unref();
        const events = asFd(linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK)) orelse return;
        defer _ = linux.close(events);
        var git: Path = undefined;
        var gh: Path = undefined;
        var s = Worker{ .watch = w, .events = events, .git = executable(events, "git", &git), .gh = executable(events, "gh", &gh) };
        defer s.clearPins();
        defer {
            for (s.active.items) |c| {
                _ = linux.close(c.pidfd);
                gpa.free(c.path);
            }
            s.active.deinit(gpa);
        }
        // Exec can wake us before the new image or Git's -C is visible. Never poll at rest.
        const followups = [_]i32{ 240, 420, 1800 };
        var step: usize = followups.len;
        var fds: [2 + max_children]linux.pollfd = undefined;
        fds[0] = .{ .fd = w.wake, .events = linux.POLL.IN };
        fds[1] = .{ .fd = events, .events = linux.POLL.IN };
        while (true) {
            for (s.active.items, 2..) |c, i| fds[i] = .{ .fd = c.pidfd, .events = linux.POLL.IN };
            var delay: linux.timespec = undefined;
            if (step < followups.len) delay = .{ .sec = 0, .nsec = followups[step] * std.time.ns_per_us };
            const n = linux.ppoll(&fds, if (s.count == 0) 1 else @intCast(2 + s.active.items.len), if (step == followups.len) null else &delay, null);
            switch (linux.errno(n)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return,
            }
            if (fds[0].revents != 0) {
                var value: u64 = undefined;
                _ = linux.read(w.wake, std.mem.asBytes(&value), 8);
                if (!s.update()) return;
                s.prune();
                if (s.count == 0) step = followups.len;
                continue;
            }
            if (n == 0) {
                step += 1;
            } else {
                const scan = fds[1].revents != 0 and s.readEvents();
                s.prune();
                if (!scan) continue;
                step = 0;
            }
            for (s.pins[0..s.count]) |p| {
                var budget: usize = 256;
                s.walk(p.root, p.root.pid, p.fd, 0, &budget);
            }
        }
    }

    fn clearPins(s: *Worker) void {
        for (s.pins[0..s.count]) |p| _ = linux.close(p.fd);
        s.count = 0;
    }

    fn update(s: *Worker) bool {
        s.clearPins();
        const w = s.watch;
        w.lock.lock();
        defer w.lock.unlock();
        if (w.closed) return false;
        roots: for (w.pins[0..w.count], 0..) |p, i| {
            for (w.pins[0..w.count], 0..) |other, j| {
                if (i != j and p.root.pid == other.root.pid) continue :roots;
            }
            s.pins[s.count] = .{ .root = p.root, .fd = duplicate(p.fd) orelse continue };
            s.count += 1;
        }
        return true;
    }

    fn prune(s: *Worker) void {
        var i: usize = 0;
        while (i < s.active.items.len) {
            const child = s.active.items[i];
            const current = for (s.pins[0..s.count]) |p| {
                if (std.meta.eql(p.root, child.root)) break true;
            } else false;
            if (current and child.alive()) {
                i += 1;
                continue;
            }
            _ = s.active.swapRemove(i);
            _ = linux.close(child.pidfd);
            gpa.free(child.path);
            if (child.log >= 0) for (s.active.items) |other| {
                if (other.log == child.log) break;
            } else {
                _ = linux.inotify_rm_watch(s.events, child.log);
            };
        }
    }

    fn readEvents(s: *Worker) bool {
        const Event = linux.inotify_event;
        var buf: [4096]u8 align(@alignOf(Event)) = undefined;
        const n = linux.read(s.events, &buf, buf.len);
        if (n > buf.len) return false;
        var scan = false;
        var off: usize = 0;
        while (off < n) {
            const event: *const Event = @ptrCast(@alignCast(&buf[off]));
            off += @sizeOf(Event) + event.len;
            if (event.mask & linux.IN.OPEN != 0) scan = true;
            if (event.mask & linux.IN.MODIFY != 0) s.written(event.wd);
        }
        return scan;
    }

    // A recent failed commit isn't evidence for another program's write to this checkout.
    fn written(s: *Worker, wd: i32) void {
        var hit: ?*Child = null;
        for (s.active.items) |*c| {
            if (c.log != wd or !c.alive()) continue;
            if (hit != null or c.sent) return;
            hit = c;
        }
        const c = hit orelse return;
        const proc = procDir(c.pid) orelse return;
        defer _ = linux.close(proc);
        // We may have armed the reflog before Git changed to its -C destination.
        var cwd: Path = undefined;
        if (!c.alive() or !canWrite(proc, c.pid)) return;
        if (!std.mem.eql(u8, c.path, worktree(proc, &cwd) orelse return)) return;
        c.sent = true;
        s.watch.post(c.root, c.path, .commit, .{});
    }

    // Tools can be launched by a non-main thread, often through an intermediate shell.
    fn walk(s: *Worker, root: Root, parent: i32, proc: i32, depth: usize, budget: *usize) void {
        if (depth == 12 or budget.* == 0) return;
        const task = asFd(linux.openat(proc, "task", .{ .CLOEXEC = true, .DIRECTORY = true }, 0)) orelse return;
        defer _ = linux.close(task);
        var raw: [4096]u8 align(@alignOf(linux.dirent64)) = undefined;
        const n = linux.getdents64(task, &raw, raw.len);
        if (n > raw.len) return;
        var off: usize = 0;
        while (off < n) {
            const entry: *const linux.dirent64 = @ptrCast(@alignCast(&raw[off]));
            off += entry.reclen;
            const tid = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
            if (!std.ascii.isDigit(tid[0])) continue;
            var name_buf: [32]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&name_buf, "{s}/children", .{tid}, 0) catch continue;
            var buf: [2048]u8 = undefined;
            const kids = readAt(task, name, &buf) orelse continue;
            var it = std.mem.tokenizeScalar(u8, kids, ' ');
            children: while (it.next()) |word| {
                if (budget.* == 0) return;
                budget.* -= 1;
                const pid = std.fmt.parseInt(i32, word, 10) catch continue;
                // A nested agent belongs to its own pane, never to the outer one.
                for (s.pins[0..s.count]) |p| if (p.root.pid == pid) continue :children;
                const child = procDir(pid) orelse continue;
                defer _ = linux.close(child);
                var stat: [1024]u8 = undefined;
                if (parentPid(readAt(child, "stat", &stat) orelse continue) != parent) continue;
                var exe_buf: Path = undefined;
                const exe = link(child, "exe", &exe_buf) orelse continue;
                const git = std.mem.eql(u8, exe, s.git);
                if (git or std.mem.eql(u8, exe, s.gh)) {
                    s.inspect(root, proc, pid, child, git);
                } else s.walk(root, pid, child, depth + 1, budget);
            }
        }
    }

    fn inspect(s: *Worker, root: Root, parent: i32, pid: i32, proc: i32, git: bool) void {
        if (s.active.items.len >= max_children) return;
        for (s.active.items) |c| if (c.pid == pid) return;
        const pidfd = asFd(linux.pidfd_open(pid, 0)) orelse return;
        var keep = false;
        defer if (!keep) {
            _ = linux.close(pidfd);
        };
        const fd = asFd(linux.openat(proc, "cmdline", .{ .CLOEXEC = true }, 0)) orelse return;
        defer _ = linux.close(fd);
        // Recheck after opening cmdline in case the child exec'd another program.
        var exe: Path = undefined;
        if (!std.mem.eql(u8, link(proc, "exe", &exe) orelse return, if (git) s.git else s.gh)) return;
        var dir: Path = undefined;
        const cmd = command(fd, git, &dir) orelse return;
        var cwd: Path = undefined;
        var real: Path = undefined;
        const path = if (cmd.dir) |d| blk: {
            // A relative -C must agree with the path relative to the launching process.
            var joined: Path = undefined;
            const dest = if (d[0] == '/') d else std.fmt.bufPrintSentinel(&joined, "/proc/self/fd/{d}/cwd/{s}", .{ parent, d }, 0) catch return;
            const want = checkout(std.mem.span(std.c.realpath(dest.ptr, &real) orelse return)) orelse return;
            if (cmd.kind != .commit and !std.mem.eql(u8, want, worktree(proc, &cwd) orelse return)) return;
            break :blk want;
        } else worktree(proc, &cwd) orelse return;
        var selectors: Selectors = .{};
        const kind = activityKind(fd, cmd.kind, path, &selectors) orelse return;
        // An exiting process also returns EOF. Don't accept a partial flag list as complete.
        if (!git and !std.mem.eql(u8, link(proc, "exe", &exe) orelse return, s.gh)) return;
        s.active.ensureUnusedCapacity(gpa, 1) catch return;
        const copy = gpa.dupe(u8, path) catch return;
        const wd = if (cmd.kind == .commit) watchLog(s.events, path) orelse return gpa.free(copy) else -1;
        keep = true;
        s.active.appendAssumeCapacity(.{ .root = root, .pid = pid, .pidfd = pidfd, .log = wd, .path = copy });
        if (kind != .commit) s.watch.post(root, path, kind, selectors);
    }
};

fn asFd(rc: usize) ?i32 {
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else null;
}

fn duplicate(fd: i32) ?i32 {
    return asFd(linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0));
}

fn procDir(pid: i32) ?i32 {
    if (pid <= 1 or pid == linux.getpid()) return null;
    var buf: [32]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&buf, "/proc/{d}", .{pid}, 0) catch return null;
    return asFd(linux.open(name, .{ .CLOEXEC = true, .DIRECTORY = true, .PATH = true }, 0));
}

fn parentPid(stat: []const u8) ?i32 {
    // The command name in parentheses may itself contain spaces and parentheses.
    const i = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    if (stat.len <= i + 4) return null;
    return std.fmt.parseInt(i32, std.mem.sliceTo(stat[i + 4 ..], ' '), 10) catch null;
}

// Another process can move HEAD while this Git is suspended or waiting for an editor
// or hook. A live PID alone doesn't make such a write the agent's.
fn canWrite(proc: i32, pid: i32) bool {
    var buf: [1024]u8 = undefined;
    const stat = readAt(proc, "stat", &buf) orelse return false;
    const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return false;
    if (!std.mem.startsWith(u8, stat[end..], ") R ")) return false;
    var name: [48]u8 = undefined;
    const kids = std.fmt.bufPrintSentinel(&name, "task/{d}/children", .{pid}, 0) catch return false;
    return (readAt(proc, kids, &buf) orelse return false).len == 0;
}

fn executable(events: i32, name: [*:0]const u8, buf: *Path) []const u8 {
    const file = glib.findProgramInPath(name) orelse return "";
    defer glib.free(file);
    const path = std.c.realpath(file, buf) orelse return "";
    _ = asFd(linux.inotify_add_watch(events, path, linux.IN.OPEN)) orelse return "";
    return std.mem.span(path);
}

fn link(proc: i32, name: [*:0]const u8, buf: *Path) ?[]const u8 {
    const n = linux.readlinkat(proc, name, buf, buf.len);
    return if (n > 0 and n < buf.len and buf[0] == '/') buf[0..n] else null;
}

fn readAt(dir: i32, name: [*:0]const u8, buf: []u8) ?[]const u8 {
    const fd = asFd(linux.openat(dir, name, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0)) orelse return null;
    defer _ = linux.close(fd);
    const n = linux.read(fd, buf.ptr, buf.len);
    return if (n < buf.len) buf[0..n] else null;
}

// No buffered read-ahead into commit messages, PR bodies or remote credentials.
fn arg(fd: i32, buf: []u8) ?[:0]const u8 {
    for (buf, 0..) |*byte, i| {
        if (linux.read(fd, @ptrCast(byte), 1) != 1) return null;
        if (byte.* == 0) return buf[0..i :0];
    }
    return null;
}

const Command = struct { kind: Kind, dir: ?[:0]const u8 = null };

fn command(fd: i32, git: bool, dir: *Path) ?Command {
    var buf: [256]u8 = undefined;
    const name = std.fs.path.basename(arg(fd, &buf) orelse return null);
    if (!std.mem.eql(u8, name, if (git) "git" else "gh")) return null;
    var dest: ?[:0]const u8 = null;
    for (0..8) |_| {
        const word = arg(fd, buf[0..32]) orelse return null;
        if (!git) {
            if (std.mem.eql(u8, word, "api")) return .{ .kind = .api };
            if (!std.mem.eql(u8, word, "pr")) return null;
            const verb = arg(fd, buf[0..8]) orelse return null;
            if (std.mem.eql(u8, verb, "edit")) return .{ .kind = .edit };
            if (std.mem.eql(u8, verb, "create")) return .{ .kind = .create };
            return null;
        }
        if (std.mem.eql(u8, word, "--no-optional-locks") or std.mem.eql(u8, word, "--no-pager")) continue;
        if (std.mem.eql(u8, word, "-C") and dest == null) {
            dest = arg(fd, dir) orelse return null;
            if (dest.?.len == 0) return null;
            continue;
        }
        const kind: Kind = if (std.mem.eql(u8, word, "commit")) .commit else if (std.mem.eql(u8, word, "push")) .push else return null;
        return .{ .kind = kind, .dir = dest };
    }
    return null;
}

// Skip a remote or option value one byte at a time without retaining it. Bound the
// work even for a PR body supplied inline. An incomplete argument is not evidence.
fn skipValue(fd: i32) bool {
    var b: u8 = undefined;
    for (0..4096) |_| {
        if (linux.read(fd, @ptrCast(&b), 1) != 1) return false;
        if (b == 0) return true;
    }
    return false;
}

fn validRepo(repo: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, repo, '/') orelse return false;
    const owner = repo[0..slash];
    const name = repo[slash + 1 ..];
    if (owner.len == 0 or owner.len > 39 or owner[0] == '-' or owner[owner.len - 1] == '-') return false;
    if (name.len == 0 or name.len > 100 or name[0] == '-' or oneOf(name, &.{ ".", ".." })) return false;
    for (owner) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._", c) == null) return false;
    return std.mem.indexOf(u8, owner, "--") == null;
}

fn validHead(head: []const u8) bool {
    if (head.len == 0 or head[0] == '-' or head[head.len - 1] == '.' or std.mem.eql(u8, head, "HEAD")) return false;
    if (std.mem.startsWith(u8, head, "refs/") or std.mem.indexOf(u8, head, "..") != null) return false;
    for (head) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._/+", c) == null) return false;
    var parts = std.mem.splitScalar(u8, head, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.' or std.mem.endsWith(u8, part, ".lock")) return false;
    }
    return true;
}

// Accept only the PR itself, not issues, comments, reviews or an arbitrary API endpoint.
fn editNumber(kind: Kind, operand: []const u8, selectors: *Selectors) ?u64 {
    const api = kind == .api;
    const digits = if (api or std.mem.startsWith(u8, operand, "https://github.com/")) blk: {
        if (selectors.repo_len != 0) return null;
        const path = if (api and std.mem.startsWith(u8, operand, "/")) operand[1..] else operand;
        const prefix = if (api) "repos/" else "https://github.com/";
        const marker = if (api) "/pulls/" else "/pull/";
        if (!std.mem.startsWith(u8, path, prefix)) return null;
        const sep = std.mem.lastIndexOf(u8, path, marker) orelse return null;
        if (sep <= prefix.len) return null;
        const repo = path[prefix.len..sep];
        if (!validRepo(repo)) return null;
        @memcpy(selectors.repo[0..repo.len], repo);
        selectors.repo_len = repo.len;
        break :blk path[sep + marker.len ..];
    } else operand;
    if (digits.len == 0 or digits[0] == '0' or std.mem.indexOfNone(u8, digits, "0123456789") != null) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

// Only a validated gh head can override the observed checkout. Pushing a different
// ref or deleting one is still not a signal for this checkout.
fn activityKind(fd: i32, kind: Kind, root: []const u8, selectors: *Selectors) ?Kind {
    if (kind == .commit) return .commit;
    const editing = kind == .edit or kind == .api;
    var patch = false;
    var has_edit = false;
    var remote = false;
    var pushed = false;
    for (0..24) |_| {
        var word: [256]u8 = undefined;
        const n = linux.read(fd, &word, 1);
        // A bare `git push` can send any branch configured for the remote. It can
        // prompt another check of an observed commit, not establish a new one.
        if (n == 0) {
            if (editing) {
                // gh's default repo can differ from origin, even for a numbered edit.
                if (selectors.repo_len == 0 or selectors.number == null or !has_edit or (kind == .api and !patch)) return null;
                // An edit can be made from a different branch. Verify this one against GitHub.
                var buf: [512]u8 = undefined;
                const head = checkoutBranch(root, &buf) orelse return null;
                if (head.len >= selectors.head.len or !validHead(head)) return null;
                @memcpy(selectors.head[0..head.len], head);
                selectors.head_len = head.len;
                return .edit;
            }
            if (selectors.repo_len != 0 and selectors.head_len == 0) return null;
            // Without a local commit, don't assume which base an existing PR should target.
            if (selectors.head_len != 0 and selectors.base_len == 0) return null;
            return if (kind == .push and !pushed) .refresh else kind;
        }
        if (n != 1 or word[0] == 0) return null;
        if (word[0] == '-') {
            // Stop at '=' before deciding whether we should read an inline value.
            const flag = for (word[1..32], 1..) |*b, i| {
                if (linux.read(fd, @ptrCast(b), 1) != 1) return null;
                if (b.* == 0 or b.* == '=') break word[0..i];
            } else return null;
            if ((kind == .create or kind == .edit) and oneOf(flag, &.{ "-R", "--repo" })) {
                if (selectors.repo_len != 0) return null;
                const repo = arg(fd, &selectors.repo) orelse return null;
                if (!validRepo(repo)) return null;
                selectors.repo_len = repo.len;
                continue;
            }
            if (editing) {
                if (kind == .api and oneOf(flag, &.{ "-X", "--method" })) {
                    var method: [8]u8 = undefined;
                    if (patch or !std.mem.eql(u8, arg(fd, &method) orelse return null, "PATCH")) return null;
                    patch = true;
                    continue;
                }
                const value = if (kind == .api)
                    oneOf(flag, &.{ "--input", "-f", "--raw-field", "-F", "--field" })
                else
                    oneOf(flag, &.{ "-t", "--title", "-b", "--body", "-F", "--body-file" });
                if (!value or !skipValue(fd)) return null;
                has_edit = true;
                continue;
            }
            if (kind == .create and oneOf(flag, &.{ "-H", "--head" })) {
                if (selectors.head_len != 0) return null;
                const head = arg(fd, &selectors.head) orelse return null;
                if (!validHead(head)) return null;
                selectors.head_len = head.len;
                continue;
            }
            if (kind == .create and oneOf(flag, &.{ "-B", "--base" })) {
                if (selectors.base_len != 0) return null;
                const base = arg(fd, &selectors.base) orelse return null;
                if (!validHead(base)) return null;
                selectors.base_len = base.len;
                continue;
            }
            if (word[flag.len] == '=') return null;
            if (kind == .create) {
                if (oneOf(flag, &.{ "-f", "--fill", "--fill-first", "--fill-verbose", "-d", "--draft" })) continue;
                if (!oneOf(flag, &.{ "-t", "--title", "-b", "--body", "-F", "--body-file", "-l", "--label", "-r", "--reviewer", "-a", "--assignee" }) or !skipValue(fd)) return null;
            } else if (!oneOf(flag, &.{ "-u", "--set-upstream", "-q", "--quiet", "-f", "--force", "--force-with-lease", "--no-verify", "--porcelain", "-v", "--verbose" })) return null;
        } else if (editing) {
            if (selectors.number != null) return null;
            const rest = arg(fd, word[1..]) orelse return null;
            selectors.number = editNumber(kind, word[0 .. rest.len + 1], selectors) orelse return null;
        } else if (kind != .push or pushed) {
            return null;
        } else if (!remote) {
            if (!skipValue(fd)) return null;
            remote = true;
        } else {
            const rest = arg(fd, word[1..]) orelse return null;
            const ref = word[0 .. rest.len + 1];
            if (!std.mem.eql(u8, ref, "HEAD") and !currentBranch(root, ref)) return null;
            pushed = true;
        }
    }
    return null;
}

fn oneOf(word: []const u8, options: []const []const u8) bool {
    for (options) |o| if (std.mem.eql(u8, word, o)) return true;
    return false;
}

fn worktree(proc: i32, buf: *Path) ?[]const u8 {
    return checkout(link(proc, "cwd", buf) orelse return null);
}

fn checkout(cwd: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, cwd, "/") or std.mem.indexOfAny(u8, cwd, "\x00\r\n") != null or !std.unicode.utf8ValidateSlice(cwd)) return null;
    var root = cwd;
    var buf: Path = undefined;
    while (root.len > 1) {
        const name = std.fmt.bufPrintSentinel(&buf, "{s}/.git", .{root}, 0) catch return null;
        var st: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
        switch (linux.errno(rc)) {
            .SUCCESS => return if (linux.S.ISDIR(st.mode) or linux.S.ISREG(st.mode)) root else null,
            .NOENT => root = std.fs.path.dirname(root) orelse return null,
            else => return null,
        }
    }
    return null;
}

fn gitFile(root: []const u8, file: []const u8, out: *Path) ?[:0]const u8 {
    var buf: Path = undefined;
    const name = std.fmt.bufPrintSentinel(&buf, "{s}/.git", .{root}, 0) catch return null;
    var info: Path = undefined;
    var joined: Path = undefined;
    const gitdir = if (readAt(linux.AT.FDCWD, name, &info)) |text| blk: {
        const prefix = "gitdir: ";
        if (!std.mem.startsWith(u8, text, prefix)) return null;
        const path = std.mem.trimEnd(u8, text[prefix.len..], "\r\n");
        if (path.len == 0 or std.mem.indexOfAny(u8, path, "\x00\r\n") != null) return null;
        if (path[0] == '/') break :blk path;
        break :blk std.fmt.bufPrint(&joined, "{s}/{s}", .{ root, path }) catch return null;
    } else name;
    return std.fmt.bufPrintSentinel(out, "{s}/{s}", .{ gitdir, file }, 0) catch null;
}

fn checkoutBranch(root: []const u8, contents: []u8) ?[]const u8 {
    var buf: Path = undefined;
    const path = gitFile(root, "HEAD", &buf) orelse return null;
    const head = readAt(linux.AT.FDCWD, path, contents) orelse return null;
    const prefix = "ref: refs/heads/";
    if (!std.mem.startsWith(u8, head, prefix)) return null;
    return std.mem.trimEnd(u8, head[prefix.len..], "\r\n");
}

fn currentBranch(root: []const u8, ref: []const u8) bool {
    var contents: [512]u8 = undefined;
    return std.mem.eql(u8, ref, checkoutBranch(root, &contents) orelse return false);
}

fn watchLog(events: i32, root: []const u8) ?i32 {
    var buf: Path = undefined;
    const path = gitFile(root, "logs/HEAD", &buf) orelse return null;
    return asFd(linux.inotify_add_watch(events, path, linux.IN.MODIFY | linux.IN.DONT_FOLLOW));
}

test "agent watch reads through the verb, never the commit message" {
    if (!supported) return error.SkipZigTest;
    const fd = asFd(linux.memfd_create("agent-watch-test", linux.MFD.CLOEXEC)) orelse return error.SkipZigTest;
    defer _ = linux.close(fd);
    const prefix = "/usr/bin/git\x00--no-optional-locks\x00-C\x00../feature A\x00commit\x00";
    const text = prefix ++ "-m\x00private text\x00";
    try std.testing.expectEqual(text.len, linux.write(fd, text, text.len));
    _ = linux.lseek(fd, 0, 0);
    var dir: Path = undefined;
    const cmd = command(fd, true, &dir).?;
    try std.testing.expectEqual(Kind.commit, cmd.kind);
    try std.testing.expectEqualStrings("../feature A", cmd.dir.?);
    try std.testing.expectEqual(prefix.len, linux.lseek(fd, 0, 1));
}

test "agent watch ignores read-only verbs, overrides, previews and truncated arguments" {
    if (!supported) return error.SkipZigTest;
    const Case = struct { text: []const u8, kind: ?Kind = null };
    for ([_]Case{
        .{ .text = "git\x00push\x00", .kind = .refresh },
        .{ .text = "git\x00push\x00origin\x00", .kind = .refresh },
        .{ .text = "git\x00push\x00origin\x00HEAD\x00", .kind = .push },
        .{ .text = "gh\x00pr\x00create\x00--fill\x00", .kind = .create },
        .{ .text = "git\x00push\x00-u\x00origin\x00HEAD\x00", .kind = .push },
        .{ .text = "git\x00push\x00origin\x00other\x00" },
        .{ .text = "git\x00push\x00origin\x00HEAD:other\x00" },
        .{ .text = "git\x00push\x00origin\x00HEAD\x00other\x00" },
        .{ .text = "git\x00push\x00origin\x00--dry-run\x00" },
        .{ .text = "gh\x00pr\x00create\x00--title\x00Test\x00--body-file\x00-\x00", .kind = .create },
        .{ .text = "gh\x00pr\x00create\x00--fill\x00--repo\x00x/y\x00" },
        .{ .text = "gh\x00pr\x00create\x00--title\x00Test\x00--head\x00owner:other\x00" },
        .{ .text = "git\x00push\x00--dry-run\x00" },
        .{ .text = "git\x00push\x00--dry-r" },
        .{ .text = "gh\x00pr\x00create\x00--head=other\x00--dry-run\x00" },
        .{ .text = "gh\x00pr\x00create\x00-R\x00evil.host/x/y\x00-H\x00other\x00" },
        .{ .text = "gh\x00pr\x00create\x00--head=first\x00-H\x00second\x00" },
        .{ .text = "gh\x00pr\x00create\x00--repo=x/y\x00-R\x00x/y\x00-H\x00other\x00" },
        .{ .text = "gh\x00pr\x00create\x00--head=\x00" },
        .{ .text = "gh\x00pr\x00create\x00--head=../bad\x00" },
        .{ .text = "gh\x00pr\x00create\x00--head=good\x00--unknown\x00" },
        .{ .text = "gh\x00pr\x00create\x00--head=good\x00" },
        .{ .text = "gh\x00pr\x00create\x00--head=good\x00--base=main\x00-B\x00other\x00" },
        .{ .text = "gh\x00pr\x00create\x00--help\x00" },
        .{ .text = "git\x00status\x00commit\x00" },
        .{ .text = "gh\x00pr\x00view\x00" },
        .{ .text = "git\x00--git-dir=elsewhere\x00push\x00" },
        .{ .text = "git\x00-C\x00one\x00-C\x00two\x00push\x00" },
        .{ .text = "git\x00push" },
    }) |case| {
        const fd = asFd(linux.memfd_create("agent-watch-test", linux.MFD.CLOEXEC)) orelse return error.SkipZigTest;
        defer _ = linux.close(fd);
        try std.testing.expectEqual(case.text.len, linux.write(fd, case.text.ptr, case.text.len));
        _ = linux.lseek(fd, 0, 0);
        var dir: Path = undefined;
        const cmd = command(fd, case.text[1] == 'i', &dir);
        var selectors: Selectors = .{};
        try std.testing.expectEqual(case.kind, if (cmd) |c| activityKind(fd, c.kind, "/nonexistent", &selectors) else null);
    }
    try std.testing.expectEqual(@as(?i32, 123), parentPid("452 (agent (tool)) S 123 5 123"));
    try std.testing.expect(parentPid("452 (agent) S") == null);
}

test "agent watch preserves only explicit gh create targets, independent of checkout HEAD" {
    if (!supported) return error.SkipZigTest;
    const Case = struct { args: []const u8, repo: ?[]const u8 = "zenodea/renux" };
    for ([_]Case{
        .{ .args = "--repo\x00zenodea/renux\x00--base\x00main\x00--head\x00feat/task\x00--title\x00private\x00--body-file\x00-\x00" },
        .{ .args = "-H\x00feat/task\x00-R\x00zenodea/renux\x00-B\x00main\x00" },
        .{ .args = "--repo=zenodea/renux\x00--head=feat/task\x00--base=main\x00" },
        .{ .args = "--head\x00feat/task\x00--base=main\x00", .repo = null },
    }) |case| {
        const fd = asFd(linux.memfd_create("agent-watch-test", linux.MFD.CLOEXEC)) orelse return error.SkipZigTest;
        defer _ = linux.close(fd);
        try std.testing.expectEqual(case.args.len, linux.write(fd, case.args.ptr, case.args.len));
        _ = linux.lseek(fd, 0, 0);
        var selectors: Selectors = .{};
        try std.testing.expectEqual(Kind.create, activityKind(fd, .create, "/nonexistent", &selectors).?);
        const target = selectors.explicit().?;
        try std.testing.expectEqualStrings("feat/task", target.branch);
        try std.testing.expectEqualStrings("main", target.base);
        if (case.repo) |repo| try std.testing.expectEqualStrings(repo, target.repo.?) else try std.testing.expect(target.repo == null);
    }
}

test "only numbered PR writes can claim an edit, with the observed checkout branch" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".git");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/feat/board\n" });
    var root_buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/proc/self/fd/{d}", .{tmp.dir.handle});
    const endpoint = "repos/zenodea/renux/pulls/44\x00";
    const patch = "--method\x00PATCH\x00--input\x00-\x00";
    const Case = struct { args: []const u8, accept: bool = false };
    for ([_]Case{
        .{ .args = "api\x00" ++ endpoint ++ patch, .accept = true },
        .{ .args = "api\x00-X\x00PATCH\x00/" ++ endpoint ++ "-f\x00body=private\x00", .accept = true },
        .{ .args = "pr\x00edit\x0044\x00--repo\x00zenodea/renux\x00--body-file\x00-\x00", .accept = true },
        .{ .args = "pr\x00edit\x00https://github.com/zenodea/renux/pull/44\x00--title\x00private\x00", .accept = true },
        .{ .args = "pr\x00edit\x0044\x00--body-file\x00-\x00" },
        .{ .args = "pr\x00edit\x00https://github.com/zenodea/renux/pull/44\x00-R\x00other/repo\x00--body=x\x00" },
        .{ .args = "api\x00" ++ endpoint },
        .{ .args = "api\x00" ++ endpoint ++ "-X\x00GET\x00--input\x00-\x00" },
        .{ .args = "api\x00" ++ endpoint ++ patch ++ "-X\x00GET\x00" },
        .{ .args = "api\x00" ++ endpoint ++ patch ++ "--hostname\x00other.example\x00" },
        .{ .args = "api\x00" ++ endpoint ++ patch ++ endpoint },
        .{ .args = "api\x00repos/zenodea/renux/pulls/44/reviews\x00" ++ patch },
        .{ .args = "api\x00repos/zenodea/renux/pulls/44?x=1\x00" ++ patch },
        .{ .args = "api\x00graphql\x00" ++ patch },
        .{ .args = "pr\x00edit\x0044\x00" },
        .{ .args = "pr\x00edit\x0044\x00--title\x00private\x00--help\x00" },
        .{ .args = "pr\x00view\x0044\x00" },
    }) |case| {
        const fd = asFd(linux.memfd_create("agent-edit-test", linux.MFD.CLOEXEC)) orelse return error.SkipZigTest;
        defer _ = linux.close(fd);
        try std.testing.expectEqual(@as(usize, 3), linux.write(fd, "gh\x00", 3));
        try std.testing.expectEqual(case.args.len, linux.write(fd, case.args.ptr, case.args.len));
        _ = linux.lseek(fd, 0, 0);
        var dir: Path = undefined;
        var selectors: Selectors = .{};
        const kind = if (command(fd, false, &dir)) |c| activityKind(fd, c.kind, root, &selectors) else null;
        try std.testing.expectEqual(@as(?Kind, if (case.accept) .edit else null), kind);
        if (case.accept) {
            const e = selectors.explicit().?;
            try std.testing.expectEqual(@as(?u64, 44), e.number);
            try std.testing.expectEqualStrings("zenodea/renux", e.repo.?);
            try std.testing.expectEqualStrings("feat/board", e.branch);
        }
    }
}

test "agent watch ignores concurrent reflog writes while Git waits on an editor" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "task/17");
    try tmp.dir.writeFile(io, .{ .sub_path = "stat", .data = "17 (git) R 10" });
    try tmp.dir.writeFile(io, .{ .sub_path = "task/17/children", .data = "" });
    try std.testing.expect(canWrite(tmp.dir.handle, 17));
    try tmp.dir.writeFile(io, .{ .sub_path = "task/17/children", .data = "19 " });
    try std.testing.expect(!canWrite(tmp.dir.handle, 17));
    try tmp.dir.writeFile(io, .{ .sub_path = "task/17/children", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stat", .data = "17 (git) S 10" });
    try std.testing.expect(!canWrite(tmp.dir.handle, 17));
}

test "agent watch won't deliver to a replaced root or a destroyed owner" {
    if (!supported) return error.SkipZigTest;
    const Test = struct {
        fn notified(ctx: *anyopaque, _: u64, _: []const u8, _: Kind, _: ?Explicit) void {
            const called: *bool = @ptrCast(ctx);
            called.* = true;
        }
    };
    var called = false;
    const watch = Watch.create(&called, &Test.notified) orelse return error.SkipZigTest;
    const root = Root{ .pid = linux.getpid(), .token = 1 };
    watch.setRoots(&.{root});
    watch.post(root, "/test", .commit, .{});
    watch.setRoots(&.{});
    _ = glib.MainContext.default().iteration(0);
    try std.testing.expect(!called);
    watch.setRoots(&.{root});
    watch.post(root, "/test", .push, .{});
    watch.destroy();
    _ = glib.MainContext.default().iteration(0);
    try std.testing.expect(!called);
}
