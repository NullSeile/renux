//! Which window opened which: an orchestrator running `rex window new` in one of its panes
//! opens windows that belong under its own in the sidebar (Settings > Developer > Group
//! spawned windows).
//!
//! Rex doesn't record who asked for a window, so this works it out from its events. A program
//! that connects to the server is a client, and the server says so with the client's process
//! id. A program run in a pane has `REX_BLOCK`, that pane's id, in its environment, which is
//! read from /proc while the program runs. The server then says which client a new block
//! belongs to, and the session's next layout shows which window the block is in. The window
//! holding the pane that asked is the new window's parent.
//!
//! Only for a server on this computer, whose process ids are this computer's. What is learned
//! is kept in ~/.local/state/renux/windows, so the sidebar keeps its shape when Renux starts
//! again while the server keeps the windows.
const std = @import("std");
const glib = @import("glib");
const settings = @import("../settings/settings.zig");
const view = @import("view.zig");

const gpa = std.heap.c_allocator;

/// A window's parent, and the session they were both in, so links are dropped once that
/// session's layout no longer has the window.
const Link = struct { parent: []u8, session: []u8 };

/// Each window opened from another, by its id.
var parents: std.StringHashMapUnmanaged(Link) = .empty;
/// Only manual choices override the default. Opening a group in one view leaves the other alone.
const Surface = enum { sidebar, board };
const Folds = struct { session: []u8, sidebar: ?bool = null, board: ?bool = null };
var folds: std.StringHashMapUnmanaged(Folds) = .empty;
/// Clients run in a pane: the pane each one was run in, by client id.
var callers: std.StringHashMapUnmanaged([]u8) = .empty;
/// Blocks such a client made, waiting for a layout that shows their window: the pane that
/// asked for each, by block id.
var made: std.StringHashMapUnmanaged([]u8) = .empty;
var loaded = false;

/// Blocks waiting for their window, at most. One that never shows in a layout, such as one
/// opened as a split, would otherwise stay forever.
const max_made = 64;

/// Whether connecting programs are looked at, as the person's settings say: set on the main
/// thread, read on the connection's reader thread.
pub var enabled: std.atomic.Value(bool) = .init(false);

/// Panes read on the reader thread, by client id, for the main thread to take. A program such
/// as `rex window new` lives a few milliseconds; by the time the main loop, busy drawing, gets
/// to the news that it connected, it may be gone, and its environment with it.
var early: std.StringHashMapUnmanaged([]u8) = .empty;
var early_lock: glib.Mutex = std.mem.zeroes(glib.Mutex);
const max_early = 256;

/// Called on the control connection's reader thread with each message: when one says a client
/// connected, its pane is read from its environment there and then.
pub fn peekMessage(data: []const u8) void {
    if (!enabled.load(.monotonic)) return;
    if (std.mem.indexOf(u8, data, "\"client_joined\"") == null and std.mem.indexOf(u8, data, "\"client_connected\"") == null) return;
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, data, .{}) catch return;
    defer parsed.deinit();
    const found = findClient(parsed.value, 0) orelse return;
    var buf: [256]u8 = undefined;
    const block = paneOf(found.pid, &buf) orelse return;
    early_lock.lock();
    defer early_lock.unlock();
    if (early.contains(found.id)) return;
    if (early.count() >= max_early) clearEarly();
    const key = gpa.dupe(u8, found.id) catch return;
    const value = gpa.dupe(u8, block) catch return gpa.free(key);
    early.put(gpa, key, value) catch {
        gpa.free(key);
        gpa.free(value);
    };
}

fn clearEarly() void {
    var it = early.iterator();
    while (it.next()) |e| {
        gpa.free(e.key_ptr.*);
        gpa.free(e.value_ptr.*);
    }
    early.clearRetainingCapacity();
}

/// The client in a message: the first object with a `client_id` and a `principal` that is a
/// program on this computer, with its process id.
fn findClient(v: std.json.Value, depth: u8) ?struct { id: []const u8, pid: i64 } {
    if (depth > 6) return null;
    switch (v) {
        .object => |o| {
            if (o.get("client_id")) |id| if (id == .string) if (o.get("principal")) |p| if (p == .object) {
                const transport = p.object.get("transport") orelse return null;
                if (transport != .string or !std.mem.eql(u8, transport.string, "unix")) return null;
                const pid = p.object.get("pid") orelse return null;
                if (pid != .integer) return null;
                return .{ .id = id.string, .pid = pid.integer };
            };
            var it = o.iterator();
            while (it.next()) |e| if (findClient(e.value_ptr.*, depth + 1)) |c| return c;
        },
        else => {},
    }
    return null;
}

/// The pane a program runs in, from `REX_BLOCK` in its environment, copied into `buf`.
fn paneOf(pid: i64, buf: []u8) ?[]const u8 {
    if (pid <= 0) return null;
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/environ", .{pid}, 0) catch return null;
    var contents: [*]u8 = undefined;
    var len: usize = 0;
    if (glib.fileGetContents(path.ptr, &contents, &len, null) == 0) return null;
    defer glib.free(contents);
    const block = envValue(contents[0..len], "REX_BLOCK") orelse return null;
    if (block.len > buf.len) return null;
    @memcpy(buf[0..block.len], block);
    return buf[0..block.len];
}

/// A client connected. If it runs in a pane of this computer's server, the pane is noted, so
/// what it makes can be traced to that pane's window: read already on the reader thread, or
/// failing that, now.
pub fn clientConnected(client_id: []const u8, pid: i64) void {
    if (callers.contains(client_id)) return;
    var buf: [256]u8 = undefined;
    const read_early: ?[]const u8 = blk: {
        early_lock.lock();
        defer early_lock.unlock();
        const e = early.fetchRemove(client_id) orelse break :blk null;
        defer {
            gpa.free(e.key);
            gpa.free(e.value);
        }
        if (e.value.len > buf.len) break :blk null;
        @memcpy(buf[0..e.value.len], e.value);
        break :blk buf[0..e.value.len];
    };
    const block = read_early orelse paneOf(pid, &buf) orelse return;
    const key = gpa.dupe(u8, client_id) catch return;
    const value = gpa.dupe(u8, block) catch return gpa.free(key);
    callers.put(gpa, key, value) catch {
        gpa.free(key);
        gpa.free(value);
    };
}

pub fn clientDisconnected(client_id: []const u8) void {
    if (callers.fetchRemove(client_id)) |e| {
        gpa.free(e.key);
        gpa.free(e.value);
    }
}

/// A block was made and given to `owner`, a client. If that client runs in a pane, the block
/// waits for a layout to show which window it went in.
pub fn blockCreated(block_id: []const u8, owner: []const u8) void {
    const from = callers.get(owner) orelse return;
    if (made.count() >= max_made) clearMade();
    const key = gpa.dupe(u8, block_id) catch return;
    const value = gpa.dupe(u8, from) catch return gpa.free(key);
    const entry = made.getOrPut(gpa, key) catch {
        gpa.free(key);
        gpa.free(value);
        return;
    };
    if (entry.found_existing) {
        gpa.free(key);
        gpa.free(entry.value_ptr.*);
    }
    entry.value_ptr.* = value;
}

fn clearMade() void {
    var it = made.iterator();
    while (it.next()) |e| {
        gpa.free(e.key_ptr.*);
        gpa.free(e.value_ptr.*);
    }
    made.clearRetainingCapacity();
}

/// A session's new layout: links new windows to the windows that asked for them, and forgets
/// windows the session no longer has. True when anything changed.
pub fn viewChanged(v: *const view.SessionView) bool {
    load();
    var changed = false;
    for (v.windows) |*w| for (w.layers) |l| for (l.blocks) |b| {
        const e = made.fetchRemove(b.id) orelse continue;
        defer {
            gpa.free(e.key);
            gpa.free(e.value);
        }
        // A pane split off inside the asking window stays in it: nothing to link.
        const from = v.windowOf(e.value) orelse continue;
        if (std.mem.eql(u8, from.id, w.id) or parents.contains(w.id)) continue;
        if (link(w.id, from.id, v.session_id)) changed = true;
    };
    // Windows that closed are let go, and so are links to a parent that closed: its children
    // come up to the top of the session.
    var gone: std.ArrayList([]const u8) = .empty;
    defer gone.deinit(gpa);
    var it = parents.iterator();
    while (it.next()) |e| {
        if (!std.mem.eql(u8, e.value_ptr.session, v.session_id)) continue;
        if (v.window(e.key_ptr.*) == null or v.window(e.value_ptr.parent) == null) gone.append(gpa, e.key_ptr.*) catch {};
    }
    for (gone.items) |id| unlink(id);
    changed = changed or gone.items.len > 0;
    gone.clearRetainingCapacity();
    var fit = folds.iterator();
    while (fit.next()) |e| {
        if (std.mem.eql(u8, e.value_ptr.session, v.session_id) and v.window(e.key_ptr.*) == null) gone.append(gpa, e.key_ptr.*) catch {};
    }
    for (gone.items) |id| forgetFolds(id);
    if (gone.items.len > 0) changed = true;
    if (changed) save();
    return changed;
}

/// A session was deleted: its windows' links go with it.
pub fn sessionGone(session_id: []const u8) void {
    load();
    var gone: std.ArrayList([]const u8) = .empty;
    defer gone.deinit(gpa);
    var it = parents.iterator();
    while (it.next()) |e| if (std.mem.eql(u8, e.value_ptr.session, session_id)) gone.append(gpa, e.key_ptr.*) catch {};
    for (gone.items) |id| unlink(id);
    const links = gone.items.len;
    gone.clearRetainingCapacity();
    var fit = folds.iterator();
    while (fit.next()) |e| if (std.mem.eql(u8, e.value_ptr.session, session_id)) gone.append(gpa, e.key_ptr.*) catch {};
    for (gone.items) |id| forgetFolds(id);
    if (links + gone.items.len > 0) save();
}

/// The window `window_id` was opened from, if it is known.
pub fn parentOf(window_id: []const u8) ?[]const u8 {
    load();
    return if (parents.get(window_id)) |l| l.parent else null;
}

/// The window `id` was opened from, while that window is in the same session. Windows whose
/// parents lead round in a circle, which a muddled record could make, have none.
pub fn shownParent(v: *const view.SessionView, id: []const u8) ?[]const u8 {
    const p = parentOf(id) orelse return null;
    if (v.window(p) == null) return null;
    var at = p;
    var steps: usize = 0;
    while (parentOf(at)) |up| : (steps += 1) {
        if (steps > 32 or std.mem.eql(u8, up, id)) return null;
        if (v.window(up) == null) break;
        at = up;
    }
    return p;
}

/// Whether window `id` was opened from another window of its session, at any depth.
pub fn isSpawned(v: *const view.SessionView, id: []const u8) bool {
    return shownParent(v, id) != null;
}

/// Whether window `id` was opened from window `ancestor`, or from a window opened from it.
pub fn descendsFrom(v: *const view.SessionView, id: []const u8, ancestor: []const u8) bool {
    var at = shownParent(v, id);
    var steps: usize = 0;
    while (at) |up| : (steps += 1) {
        if (steps > 32) return false;
        if (std.mem.eql(u8, up, ancestor)) return true;
        at = shownParent(v, up);
    }
    return false;
}

pub fn isFolded(window_id: []const u8, surface: Surface) bool {
    load();
    const default = settings.current.collapse_spawned_windows;
    const f = folds.get(window_id) orelse return default;
    return (if (surface == .sidebar) f.sidebar else f.board) orelse default;
}

/// Folds a window's children away under it, or brings them back.
pub fn setFolded(window_id: []const u8, session_id: []const u8, surface: Surface, fold: bool) void {
    load();
    const f = foldEntry(window_id, session_id) orelse return;
    if (surface == .sidebar) f.sidebar = fold else f.board = fold;
    save();
}

fn foldEntry(window_id: []const u8, session_id: []const u8) ?*Folds {
    if (folds.getPtr(window_id)) |f| return f;
    const key = gpa.dupe(u8, window_id) catch return null;
    const session = gpa.dupe(u8, session_id) catch {
        gpa.free(key);
        return null;
    };
    folds.put(gpa, key, .{ .session = session }) catch {
        gpa.free(key);
        gpa.free(session);
        return null;
    };
    return folds.getPtr(key);
}

fn link(child: []const u8, parent: []const u8, session: []const u8) bool {
    const key = gpa.dupe(u8, child) catch return false;
    const p = gpa.dupe(u8, parent) catch {
        gpa.free(key);
        return false;
    };
    const s = gpa.dupe(u8, session) catch {
        gpa.free(key);
        gpa.free(p);
        return false;
    };
    parents.put(gpa, key, .{ .parent = p, .session = s }) catch {
        gpa.free(key);
        gpa.free(p);
        gpa.free(s);
        return false;
    };
    return true;
}

fn unlink(child: []const u8) void {
    if (parents.fetchRemove(child)) |e| {
        gpa.free(e.key);
        gpa.free(e.value.parent);
        gpa.free(e.value.session);
    }
}

fn forgetFolds(window_id: []const u8) void {
    if (folds.fetchRemove(window_id)) |e| {
        gpa.free(e.key);
        gpa.free(e.value.session);
    }
}

/// One variable's value in a process's environment, as /proc gives it: NAME=value entries,
/// each ended by a zero byte.
fn envValue(environ: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, environ, 0);
    while (it.next()) |entry| {
        if (entry.len > name.len and entry[name.len] == '=' and std.mem.startsWith(u8, entry, name)) {
            const value = entry[name.len + 1 ..];
            return if (value.len > 0) value else null;
        }
    }
    return null;
}

// `p CHILD PARENT SESSION` links windows. `f WINDOW SESSION` and `e WINDOW SESSION` mean
// folded and expanded in the sidebar; `bf` and `be` do the same for the board.

/// Tests keep the file here instead of in the person's own state folder.
pub var test_dir: ?[]const u8 = null;

fn file() ?[:0]u8 {
    const root = test_dir orelse std.mem.span(glib.getUserStateDir());
    return std.fmt.allocPrintSentinel(gpa, "{s}/renux/windows", .{root}, 0) catch null;
}

fn load() void {
    if (loaded) return;
    loaded = true;
    const f = file() orelse return;
    defer gpa.free(f);
    var contents: [*]u8 = undefined;
    var len: usize = 0;
    if (glib.fileGetContents(f.ptr, &contents, &len, null) == 0) return;
    defer glib.free(contents);
    parse(contents[0..len]);
}

fn parse(text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = words.next() orelse continue;
        if (std.mem.eql(u8, kind, "p")) {
            const child = words.next() orelse continue;
            const parent = words.next() orelse continue;
            const session = words.next() orelse continue;
            if (!parents.contains(child)) _ = link(child, parent, session);
        } else {
            const board = kind[0] == 'b';
            const state = if (board) kind[1..] else kind;
            if (!std.mem.eql(u8, state, "f") and !std.mem.eql(u8, state, "e")) continue;
            const window = words.next() orelse continue;
            const session = words.next() orelse continue;
            const f = foldEntry(window, session) orelse continue;
            if (board) f.board = state[0] == 'f' else f.sidebar = state[0] == 'f';
        }
    }
}

fn format(out: *std.ArrayList(u8)) !void {
    var it = parents.iterator();
    while (it.next()) |e| try out.print(gpa, "p {s} {s} {s}\n", .{ e.key_ptr.*, e.value_ptr.parent, e.value_ptr.session });
    var fit = folds.iterator();
    while (fit.next()) |e| {
        const f = e.value_ptr;
        if (f.sidebar) |fold| try out.print(gpa, "{s} {s} {s}\n", .{ if (fold) "f" else "e", e.key_ptr.*, f.session });
        if (f.board) |fold| try out.print(gpa, "b{s} {s} {s}\n", .{ if (fold) "f" else "e", e.key_ptr.*, f.session });
    }
}

fn save() void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    format(&out) catch return;
    const root = test_dir orelse std.mem.span(glib.getUserStateDir());
    const d = std.fmt.allocPrintSentinel(gpa, "{s}/renux", .{root}, 0) catch return;
    defer gpa.free(d);
    _ = glib.mkdirWithParents(d.ptr, 0o700);
    const f = file() orelse return;
    defer gpa.free(f);
    _ = glib.fileSetContents(f.ptr, @ptrCast(out.items.ptr), @intCast(out.items.len), null);
}

fn reset() void {
    var it = parents.iterator();
    while (it.next()) |e| {
        gpa.free(e.key_ptr.*);
        gpa.free(e.value_ptr.parent);
        gpa.free(e.value_ptr.session);
    }
    parents.clearRetainingCapacity();
    var fit = folds.iterator();
    while (fit.next()) |e| {
        gpa.free(e.key_ptr.*);
        gpa.free(e.value_ptr.session);
    }
    folds.clearRetainingCapacity();
    var cit = callers.iterator();
    while (cit.next()) |e| {
        gpa.free(e.key_ptr.*);
        gpa.free(e.value_ptr.*);
    }
    callers.clearRetainingCapacity();
    clearMade();
}

test "findClient finds a joined client's process id in an event" {
    const msg =
        \\{"type":"event","payload":{"type":"client_joined","payload":{"client":{"client_id":"client:1","info":{"kind":"cli"},"principal":{"kind":"peer","transport":"unix","pid":42}}}}}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, msg, .{});
    defer parsed.deinit();
    const c = findClient(parsed.value, 0).?;
    try std.testing.expectEqualStrings("client:1", c.id);
    try std.testing.expectEqual(@as(i64, 42), c.pid);
}

test "envValue finds a variable among zero-ended entries" {
    const env = "HOME=/home/x\x00REX_BLOCK=block:abc\x00REX_BLOCKS=no\x00";
    try std.testing.expectEqualStrings("block:abc", envValue(env, "REX_BLOCK").?);
    try std.testing.expect(envValue(env, "REX") == null);
    try std.testing.expect(envValue("REX_BLOCK=\x00", "REX_BLOCK") == null);
}

test "a block made by a pane's client links its window to the pane's window" {
    reset();
    defer reset();
    loaded = true;
    const k = try gpa.dupe(u8, "client:1");
    try callers.put(gpa, k, try gpa.dupe(u8, "block:orch"));
    blockCreated("block:new", "client:1");
    blockCreated("block:other", "client:unknown");
    try std.testing.expectEqual(@as(usize, 1), made.count());
}

test "manual folds override the default independently across new children and reloads" {
    reset();
    defer reset();
    loaded = true;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(dir);
    test_dir = dir;
    defer test_dir = null;
    const saved = settings.current;
    defer settings.current = saved;
    settings.current.collapse_spawned_windows = false;
    parse("p window:b window:a session:1\nf window:b session:1\n");
    try std.testing.expect(!isFolded("window:a", .sidebar));
    try std.testing.expect(isFolded("window:b", .sidebar));
    settings.current.collapse_spawned_windows = true;
    try std.testing.expect(isFolded("window:a", .sidebar) and isFolded("window:a", .board));
    setFolded("window:a", "session:1", .sidebar, false);
    try std.testing.expect(link("window:c", "window:a", "session:1"));
    try std.testing.expect(!isFolded("window:a", .sidebar));
    setFolded("window:b", "session:1", .board, false);
    reset();
    loaded = false;
    try std.testing.expectEqualStrings("window:a", parentOf("window:b").?);
    try std.testing.expect(!isFolded("window:a", .sidebar) and isFolded("window:a", .board));
    try std.testing.expect(isFolded("window:b", .sidebar) and !isFolded("window:b", .board));
    try std.testing.expect(parentOf("window:a") == null);
    sessionGone("session:1");
    try std.testing.expect(folds.count() == 0 and parents.count() == 0);
}
