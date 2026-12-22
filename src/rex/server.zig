//! One Rex server: the control connection with its reconnects, the sessions and their views, and
//! the terminal streams of the blocks on screen. Main thread only.
const std = @import("std");
const glib = @import("glib");
const control = @import("control.zig");
const json = @import("../util/json.zig");
const view = @import("view.zig");
const lineage = @import("lineage.zig");
const stream_mod = @import("stream.zig");
const Control = control.Control;
const Result = control.Result;
const Stream = stream_mod.Stream;

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.server);

/// An empty argument object. Zig writes `.{}` as `[]`, which the server refuses.
const no_args = json.Raw{ .text = "{}" };

pub const version = "0.1.0";

pub const State = enum { connecting, online, offline };

pub const Session = struct {
    id: []u8,
    label: []u8,
};

pub const Change = enum { state, sessions, session_created, view, terminal_ready, message, block, alert, keymap, hosts, bell, clipboard };

/// A key bound inside a Rex key mode, such as "resize".
pub const ModeBinding = struct { mode: []const u8, keys: []const u8, action: []const u8, args: ?[]const u8 };

/// A key, or a sequence such as ctrl+a then -, bound in the person's config. Collecting a
/// sequence is the client's job: the server hears only the finished one.
pub const Binding = struct { keys: []const []const u8, action: []const u8, args: ?[]const u8, lua: bool };

pub const ListedHost = struct { label: []const u8, url: []const u8 };

/// An action from the person's Rex config that Renux can run, with the keys bound to it.
/// Every server there is, for `Server.isLive`. Main thread only.
var live: std.ArrayList(*const Server) = .empty;

/// How many off-screen terminals a server keeps live; each holds its scrollback and a connection.
const max_parked = 24;

pub const Action = struct {
    name: []const u8,
    title: []const u8,
    description: []const u8,
    category: []const u8,
    keywords: []const u8,
    keys: []const u8,
    args: ?[]const u8,
    needs_args: bool,
};

pub const AlertKind = enum { blocked, failed, done, notification };

pub const StatusKind = enum { working, blocked, done, failed, other };

/// What a program in a terminal last reported with OSC 7501, and what it runs and where.
pub const BlockInfo = struct {
    status: StatusKind = .other,
    has_status: bool = false,
    status_app: ?[]u8 = null,
    status_kind: ?[]u8 = null,
    message: ?[]u8 = null,
    /// The program's own short name for what it is doing, such as a task's name.
    task: ?[]u8 = null,
    program: ?[]u8 = null,
    /// Present only for a local foreground process running as this user.
    foreground_pid: ?i32 = null,
    folder: ?[]u8 = null,
    title: ?[]u8 = null,
    /// Percent done, -1 for work without a known end, or null.
    progress: ?i32 = null,
    /// Finished, failed, needs you, or rang the bell, and not looked at since.
    attention: bool = false,
    /// When the status last changed, on the monotonic clock, for "blocked for 4 min"; 0 if never.
    since: i64 = 0,
    /// Whether the details were read from the server; events keep them current after that.
    details: enum { unread, reading, read } = .unread,

    fn deinit(b: *BlockInfo) void {
        inline for (.{ "status_app", "status_kind", "message", "task", "program", "folder", "title" }) |f| {
            if (@field(b, f)) |v| gpa.free(v);
            @field(b, f) = null;
        }
    }
};

fn setStr(slot: *?[]u8, value: ?[]const u8) void {
    if (slot.*) |old| gpa.free(old);
    slot.* = if (value) |v| gpa.dupe(u8, v) catch null else null;
}

pub const Observer = struct {
    ctx: *anyopaque,
    changed: *const fn (ctx: *anyopaque, what: Change, session_id: ?[]const u8) void,
};

pub const Performer = struct {
    ctx: *anyopaque,
    perform: *const fn (ctx: *anyopaque, action: []const u8, args: ?json.Value, session_id: ?[]const u8) bool,
};

pub const PromptPresenter = struct {
    ctx: *anyopaque,
    show: *const fn (*anyopaque, []const u8, json.Value) bool,
    dismiss: *const fn (*anyopaque, ?[]const u8) void,
};

pub const Server = struct {
    url: []u8,
    client_label: []u8,
    ssh: ?*@import("ssh.zig").Tunnel = null,
    control: ?*Control = null,
    /// The connection being opened or in use. Only its close counts.
    attempt: ?*Control = null,
    wanted: bool = true,
    state: State = .connecting,
    reason: std.ArrayList(u8) = .empty,
    /// The last error from an action, for showing to the person.
    message: std.ArrayList(u8) = .empty,
    reconnect_token: ?[]u8 = null,
    /// Whether a failed connection to this computer's server, reached by its socket, first
    /// runs `rex server start`, as the rex command does. Only until the first connection is
    /// made, and again when the person asks to retry, so a server they stop stays stopped.
    autostart: bool = true,
    retries: u5 = 0,
    retry_timer: c_uint = 0,
    rex_version: ?[]u8 = null,
    /// What the server was built for, such as `linux_amd64`.
    platform: ?[]u8 = null,
    /// The API revision the server answered with, or 0 before the first welcome.
    api_revision: i64 = 0,
    warned_old: bool = false,
    sessions: std.ArrayList(Session) = .empty,
    views: std.StringHashMapUnmanaged(*view.SessionView) = .empty,
    /// Null for the full app, empty until a standalone client finds its window.
    only_window: ?[]u8 = null,
    skip_initial_views: bool = false,
    /// Sessions whose view is being fetched, and whether to fetch once more afterwards.
    fetching: std.StringHashMapUnmanaged(bool) = .empty,
    attached: std.StringHashMapUnmanaged(void) = .empty,
    /// Sessions being attached to, each with what waits for it, so a session is attached once
    /// however many panes and actions ask at the same moment.
    attaching: std.StringHashMapUnmanaged(std.ArrayList(Waiter)) = .empty,
    streams: std.StringHashMapUnmanaged(*Stream) = .empty,
    blocks: std.StringHashMapUnmanaged(BlockInfo) = .empty,
    /// The last alert, for the window to show as a notification.
    alert_text: std.ArrayList(u8) = .empty,
    alert_session: std.ArrayList(u8) = .empty,
    alert_block: std.ArrayList(u8) = .empty,
    alert_kind: AlertKind = .done,
    /// Text a program put on the clipboard with OSC 52, for the window to place there.
    clipboard_text: std.ArrayList(u8) = .empty,
    host_colors: ?stream_mod.Colors = null,
    observer: ?Observer = null,
    keymap_arena: std.heap.ArenaAllocator = .init(gpa),
    actions: []Action = &.{},
    mode_bindings: []ModeBinding = &.{},
    /// The keys in effect: the config's, with Renux's own shortcuts in place of theirs.
    bindings: []Binding = &.{},
    /// The config's keys as the server sent them.
    config_bindings: []Binding = &.{},
    /// Another server whose keys this one's panes use in place of its own: the server on this
    /// computer, for a remote host, when the person wants the same keys everywhere.
    keys_from: ?*Server = null,
    /// This server's panes, and the window while it shows them, take the host's own colors
    /// over the theme picked in Settings: set for a remote host when the person asks for it.
    own_colors: bool = false,
    overrides_arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.c_allocator),
    hosts_arena: std.heap.ArenaAllocator = .init(gpa),
    /// The other hosts this server knows, from the last hosts.list.
    listed_hosts: []ListedHost = &.{},
    /// Runs the client.* actions a key binding or script asks this client for. True if done.
    performer: ?Performer = null,
    prompt_presenter: ?PromptPresenter = null,
    /// Terminals kept live though their panes are off screen, oldest first. See `parkTerminal`.
    parked: std.ArrayList(*Stream) = .empty,

    pub fn create(url: []const u8, client_label: []const u8) !*Server {
        const s = try gpa.create(Server);
        s.* = .{
            .url = try gpa.dupe(u8, std.mem.trimEnd(u8, url, "/")),
            .client_label = try gpa.dupe(u8, client_label),
        };
        live.append(gpa, s) catch {};
        s.startConnecting();
        return s;
    }

    /// Whether `s` is a server that still exists, for work that outlives the widget that
    /// started it, such as a clipboard read that answers after its host was removed.
    pub fn isLive(s: *const Server) bool {
        return std.mem.indexOfScalar(*const Server, live.items, s) != null;
    }

    pub fn destroy(s: *Server) void {
        if (s.prompt_presenter) |p| p.dismiss(p.ctx, null);
        s.prompt_presenter = null;
        @import("upload.zig").cancelForServer(s);
        @import("download.zig").cancelForServer(s);
        @import("fetch.zig").cancelForServer(s);
        @import("forward.zig").cancelForServer(s);
        if (std.mem.indexOfScalar(*const Server, live.items, s)) |i| _ = live.swapRemove(i);
        s.wanted = false;
        s.observer = null;
        s.performer = null;
        if (s.retry_timer != 0) _ = glib.Source.remove(s.retry_timer);
        // Closing the connection fails every call still waiting, and their handlers use the server.
        // So it closes first, while all of the server is still here, and nothing is torn down
        // until it has. `attempt` is the connection whether it is still opening or in use.
        const c = s.attempt orelse s.control;
        s.attempt = null;
        s.control = null;
        if (c) |open| open.close();
        var it = s.streams.valueIterator();
        while (it.next()) |st| st.*.destroy();
        s.streams.deinit(gpa);
        if (s.ssh) |t| t.stop();
        s.parked.deinit(gpa);
        var vit = s.views.valueIterator();
        while (vit.next()) |v| v.*.destroy();
        s.views.deinit(gpa);
        var bit = s.blocks.iterator();
        while (bit.next()) |e| {
            e.value_ptr.deinit();
            gpa.free(e.key_ptr.*);
        }
        s.blocks.deinit(gpa);
        s.alert_text.deinit(gpa);
        s.alert_session.deinit(gpa);
        s.alert_block.deinit(gpa);
        s.clipboard_text.deinit(gpa);
        s.overrides_arena.deinit();
        freeKeys(&s.fetching);
        freeKeys(&s.attached);
        // Closing the connection above failed every attach, which ran and freed its waiters.
        var ait = s.attaching.iterator();
        while (ait.next()) |e| {
            e.value_ptr.deinit(gpa);
            gpa.free(e.key_ptr.*);
        }
        s.attaching.deinit(gpa);
        s.clearSessions();
        s.sessions.deinit(gpa);
        s.reason.deinit(gpa);
        s.message.deinit(gpa);
        s.keymap_arena.deinit();
        s.hosts_arena.deinit();
        if (s.reconnect_token) |t| gpa.free(t);
        if (s.rex_version) |v| gpa.free(v);
        if (s.platform) |v| gpa.free(v);
        if (s.only_window) |id| gpa.free(id);
        gpa.free(s.url);
        gpa.free(s.client_label);
        gpa.destroy(s);
    }

    pub fn notify(s: *Server, what: Change, session_id: ?[]const u8) void {
        if (s.observer) |o| o.changed(o.ctx, what, session_id);
    }

    fn setState(s: *Server, state: State, reason: []const u8) void {
        s.state = state;
        s.reason.clearRetainingCapacity();
        s.reason.appendSlice(gpa, reason) catch {};
        s.notify(.state, null);
    }

    pub fn notifyMessage(s: *Server, text: []const u8) void {
        s.showMessage(text);
    }

    fn showMessage(s: *Server, text: []const u8) void {
        s.message.clearRetainingCapacity();
        s.message.appendSlice(gpa, text) catch {};
        s.notify(.message, null);
    }

    // Connecting.

    /// All channels share one SSH forward, but the saved URL stays remote for UI and settings.
    pub fn connectionUrl(s: *const Server) []const u8 {
        return if (s.ssh) |t| t.url else s.url;
    }

    fn startConnecting(s: *Server) void {
        s.setState(.connecting, "");
        if (@import("ssh.zig").isSsh(s.url)) {
            if (s.ssh) |t| t.stop();
            s.ssh = null;
            s.ssh = @import("ssh.zig").Tunnel.start(s.url, .{ .ctx = s, .changed = sshChanged }) catch {
                s.scheduleReconnect("Couldn't start SSH: check the address and that ssh is installed");
                return;
            };
            return;
        }
        s.openControl();
    }

    fn sshChanged(ctx: *anyopaque, reason: ?[]const u8) void {
        const s: *Server = @ptrCast(@alignCast(ctx));
        if (reason) |message| {
            if (s.attempt) |c| s.failed(c, message) else s.scheduleReconnect(message);
        } else s.openControl();
    }

    fn openControl(s: *Server) void {
        const c = Control.open(s.connectionUrl(), s.client_label, version, s.reconnect_token, control.api_revision, .{
            .ctx = s,
            .on_welcome = onWelcome,
            .on_event = onEvent,
            .on_closed = onClosed,
        }) catch {
            s.scheduleReconnect("Couldn't start a connection");
            return;
        };
        s.attempt = c;
    }

    fn scheduleReconnect(s: *Server, reason: []const u8) void {
        if (!s.wanted) return;
        if (s.startLocalServer()) return;
        // Rex can limit access to one Tailscale account; say what to do about it.
        const explained = if (std.mem.eql(u8, reason, "This server doesn't allow your account"))
            "This server only allows its owner's Tailscale account. Sign this computer in to Tailscale with that account."
        else
            reason;
        s.setState(.offline, explained);
        const wait = @import("ws.zig").backoffMs(1000, 30_000, &s.retries);
        if (s.retry_timer != 0) _ = glib.Source.remove(s.retry_timer);
        s.retry_timer = glib.timeoutAdd(wait, &retryNow, s);
    }

    /// Runs `rex server start` for this computer's server and connects again once it has
    /// finished; start does nothing to a server that is already running. False if this isn't
    /// the time to, or rex couldn't be run.
    fn startLocalServer(s: *Server) bool {
        if (!s.autostart or @import("ws.zig").unixPath(s.url) == null) return false;
        s.autostart = false;
        const H = struct {
            fn started(ctx: ?*anyopaque, _: ?[]const u8) void {
                const server: *Server = @ptrCast(@alignCast(ctx.?));
                if (!server.isLive() or !server.wanted) return;
                if (server.control == null and server.attempt == null) server.startConnecting();
            }
        };
        if (!@import("../util/proc.zig").run(&.{ "rex", "server", "start" }, s, &H.started)) return false;
        log.info("starting this computer's Rex server", .{});
        return true;
    }

    /// For this computer's server, when Settings has it on the tailnet: a restarted server
    /// starts with its Tailscale node off, so turn it on again. Doing so when it's already on
    /// changes nothing, and its sign-in is kept, so no new one is asked for.
    fn keepOnTailnet(s: *Server) void {
        if (!@import("../settings/settings.zig").current.local_tailscale) return;
        if (@import("ws.zig").unixPath(s.url) == null) return;
        const url = gpa.dupeSentinel(u8, s.url, 0) catch return;
        defer gpa.free(url);
        var buf: [96]u8 = undefined;
        var argv: [9][:0]const u8 = undefined;
        _ = @import("../util/proc.zig").start(tailscaleOnArgv(url, &buf, &argv));
    }

    /// `rex server tailscale on` for the server at `url`, with the access and the device name
    /// Settings keeps. `buf` holds the text of the name; the result points into it and `argv`.
    pub fn tailscaleOnArgv(url: [:0]const u8, buf: *[96]u8, argv: *[9][:0]const u8) []const [:0]const u8 {
        const st = &@import("../settings/settings.zig").current;
        argv[0..7].* = .{ "rex", "--autostart=false", "-S", url, "server", "tailscale", "on" };
        argv[7] = if (st.tailscale_open) "--allow-tailnet-members=true" else "--allow-tailnet-members=false";
        if (st.tailscale_hostname.len == 0) return argv[0..8];
        argv[8] = std.fmt.bufPrintSentinel(buf, "--hostname={s}", .{st.tailscale_hostname}, 0) catch return argv[0..8];
        return argv[0..9];
    }

    fn retryNow(data: ?*anyopaque) callconv(.c) c_int {
        const s: *Server = @ptrCast(@alignCast(data.?));
        s.retry_timer = 0;
        if (s.wanted and s.control == null and s.attempt == null) s.startConnecting();
        return 0;
    }

    /// Connects again right away, such as when the person asks to.
    pub fn retry(s: *Server) void {
        if (s.attempt != null) return;
        if (s.retry_timer != 0) _ = glib.Source.remove(s.retry_timer);
        s.retry_timer = 0;
        s.retries = 0;
        s.autostart = true;
        s.startConnecting();
    }

    /// Only the first report from the current connection counts; older ones closing later, or a
    /// failure reported twice, must not start extra retry loops.
    fn failed(s: *Server, from: *Control, reason: []const u8) void {
        if (from != s.attempt) return;
        s.attempt = null;
        s.control = null;
        if (s.prompt_presenter) |p| p.dismiss(p.ctx, null);
        from.abandon();
        s.scheduleReconnect(reason);
    }

    fn noteRevision(s: *Server, revision: i64) void {
        s.api_revision = revision;
        if (s.only_window != null or revision == control.api_revision) return;
        log.info("server uses API revision {d}; Renux was written for {d}", .{ revision, control.api_revision });
        // Older servers lack calls Renux makes. Warn once in the full app.
        if (revision > 0 and revision < control.min_api_revision and !s.warned_old) {
            s.warned_old = true;
            s.showMessage("This Rex server is older than Renux expects, so some things may not work. Update Rex on that computer.");
        }
    }

    fn onWelcome(ctx: *anyopaque, c: *Control, w: control.Welcome) void {
        const s: *Server = @ptrCast(@alignCast(ctx));
        if (c != s.attempt) return;
        s.autostart = false;
        if (s.reconnect_token) |t| gpa.free(t);
        s.reconnect_token = if (w.reconnect_token) |t| gpa.dupe(u8, t) catch null else null;
        s.noteRevision(w.api_revision);
        if (!w.resumed) {
            freeKeys(&s.attached);
            // Nothing known from before is certain now: the server may have restarted, with its
            // revisions starting over, and programs may have finished while away.
            var vit = s.views.valueIterator();
            while (vit.next()) |v| v.*.revision = -1;
            var bit = s.blocks.valueIterator();
            while (bit.next()) |b| {
                b.details = .unread;
                b.foreground_pid = null;
            }
        }

        var ids: std.ArrayList([]const u8) = .empty;
        defer ids.deinit(gpa);
        var it = s.attached.keyIterator();
        while (it.next()) |k| ids.append(gpa, k.*) catch {};
        c.callTimeout("session.bootstrap", .{ .event_scope = "all", .attach_session_ids = ids.items }, 30_000, control.Callback.of(Server, s, bootstrapped));
    }

    fn bootstrapped(s: *Server, r: Result) void {
        const c = s.attempt orelse return;
        switch (r) {
            .err => |e| return s.failed(c, e.message),
            .ok => |payload| {
                s.control = c;
                if (json.str(json.get(payload, "server_status"), "rex_version")) |v| setStr(&s.rex_version, v);
                s.clearSessions();
                for (json.array(json.get(payload, "attach_all"), "sessions")) |item| s.addSession(item);
                s.dropViewsOfGoneSessions();
                // A fresh standalone session can't be in this list. Its creation event
                // fetches the layout we need, even if other clients create sessions too.
                if (!s.skip_initial_views) for (s.sessions.items) |session| s.refreshView(session.id, -1);
                s.skip_initial_views = false;
                s.retries = 0;
                s.setState(.online, "");
                s.keepOnTailnet();
                s.fetchKeymap();
                if (s.only_window == null) s.call("server.version", no_args, void, {}, gotVersion);
                s.notify(.sessions, null);

                // Streams carry on; any whose session ended while away are dropped.
                var gone: std.ArrayList([]const u8) = .empty;
                defer gone.deinit(gpa);
                var it = s.streams.iterator();
                while (it.next()) |e| {
                    if (s.hasSession(e.value_ptr.*.session_id)) {
                        e.value_ptr.*.reconnect();
                    } else {
                        gone.append(gpa, e.key_ptr.*) catch {};
                    }
                }
                for (gone.items) |k| s.releaseTerminal(k);
            },
        }
    }

    fn onClosed(ctx: *anyopaque, c: *Control, reason: []const u8, _: u16) void {
        const s: *Server = @ptrCast(@alignCast(ctx));
        if (c != s.attempt) {
            c.abandon();
            return;
        }
        s.failed(c, reason);
    }

    // Events.

    fn onEvent(ctx: *anyopaque, c: *Control, kind: []const u8, payload: ?json.Value) void {
        const s: *Server = @ptrCast(@alignCast(ctx));
        if (c != s.control and c != s.attempt) return;
        if (std.c.getenv("RENUX_DEBUG") != null) {
            const text = std.json.Stringify.valueAlloc(gpa, payload, .{}) catch "";
            defer gpa.free(text);
            log.info("event {s}: {s}", .{ kind, text[0..@min(text.len, 300)] });
        }
        if (eql(kind, "session_created")) {
            const session = json.get(payload, "session");
            const id = json.str(session, "session_id") orelse return;
            if (!s.hasSession(id)) {
                s.addSession(session);
                s.notify(.sessions, null);
            }
            s.refreshView(id, -1);
        } else if (eql(kind, "session_destroyed")) {
            const id = json.str(payload, "session_id") orelse return;
            lineage.sessionGone(id);
            s.removeSession(id);
        } else if (eql(kind, "session_moved")) {
            s.call("session.list", no_args, void, {}, listed);
        } else if (eql(kind, "keymap_changed")) {
            // The server read its config again, such as after init.lua was saved: the keys and
            // prefixes it binds may be new.
            s.fetchKeymap();
        } else if (eql(kind, "client_perform_requested")) {
            s.handlePerform(payload orelse return);
        } else if (eql(kind, "client_prompt_requested")) {
            const call_id = json.str(payload, "call_id") orelse return;
            if (@import("../settings/settings.zig").current.remote_control) {
                if (s.prompt_presenter) |p| if (json.get(payload, "prompt")) |spec| {
                    if (p.show(p.ctx, call_id, spec)) return;
                };
            }
            s.reply(call_id, "not_supported", "Renux cannot show this prompt");
        } else if (eql(kind, "client_prompt_ended")) {
            const call_id = json.str(payload, "call_id") orelse return;
            if (s.prompt_presenter) |p| p.dismiss(p.ctx, call_id);
        } else if (eql(kind, "client_call_requested")) {
            // Renux never lists other servers with an action, but the action would wait for an answer.
            s.reply(json.str(payload, "call_id") orelse return, "not_supported", "Renux can't call other servers");
        } else if (eql(kind, "client_joined")) {
            // Every client the server admits, whatever session it then works in.
            const client = json.get(payload, "client");
            s.clientJoined(json.str(client, "client_id") orelse return, json.get(client, "principal"));
        } else if (eql(kind, "client_left")) {
            lineage.clientDisconnected(json.str(payload, "client_id") orelse return);
        } else if (eql(kind, "session_event")) {
            const session_id = json.str(payload, "session_id") orelse return;
            const event = json.get(payload, "event");
            s.handleSessionEvent(session_id, json.str(event, "type") orelse "", json.get(event, "payload"));
        }
    }

    fn handleSessionEvent(s: *Server, session_id: []const u8, kind: []const u8, payload: ?json.Value) void {
        if (eql(kind, "session_view_changed")) {
            s.refreshView(session_id, json.int(payload, "revision") orelse -1);
        } else if (eql(kind, "session_label_changed")) {
            const label = json.str(payload, "label") orelse return;
            for (s.sessions.items) |*session| if (eql(session.id, session_id)) {
                const copy = gpa.dupe(u8, label) catch return;
                gpa.free(session.label);
                session.label = copy;
            };
            s.notify(.sessions, null);
        } else if (eql(kind, "block_closed")) {
            const id = json.str(payload, "block_id") orelse return;
            if (s.blocks.fetchRemove(id)) |e| {
                var info = e.value;
                info.deinit();
                gpa.free(e.key);
            }
            s.releaseTerminal(id);
            s.notify(.block, id);
        } else if (eql(kind, "block_event")) {
            s.handleBlockEvent(session_id, payload orelse return);
        } else if (eql(kind, "client_connected")) {
            s.clientJoined(json.str(payload, "client_id") orelse return, json.get(payload, "principal"));
        } else if (eql(kind, "client_disconnected")) {
            lineage.clientDisconnected(json.str(payload, "client_id") orelse return);
        } else if (eql(kind, "block_owner_changed")) {
            if (!eql(json.str(payload, "reason") orelse "", "create")) return;
            lineage.blockCreated(json.str(payload, "block_id") orelse return, json.str(payload, "owner") orelse return);
        }
    }

    /// A client connected: if it runs in one of this server's panes, what it makes is traced
    /// to that pane's window.
    fn clientJoined(s: *const Server, client_id: []const u8, principal: ?json.Value) void {
        if (!s.tracksSpawns()) return;
        // A process id means something here only for a program on this computer.
        if (!eql(json.str(principal, "transport") orelse "", "unix")) return;
        lineage.clientConnected(client_id, json.int(principal, "pid") orelse return);
    }

    /// Whether windows opened from this server's panes are traced to the window that asked for
    /// them: when the person wants them grouped, and only for the server on this computer,
    /// whose clients' process ids are this computer's.
    fn tracksSpawns(s: *const Server) bool {
        return lineage.enabled.load(.monotonic) and std.mem.startsWith(u8, s.url, "unix://");
    }

    /// The reader needs the setting before the first short-lived Rex client connects.
    pub fn updateSpawnTracking() void {
        const st = &@import("../settings/settings.zig").current;
        const on = st.group_spawned_windows or st.board_subagents == .hidden or (st.agent_board and st.board_subagents == .grouped);
        lineage.enabled.store(on, .monotonic);
    }

    // Block details: status, program, folder and title.

    pub fn blockInfo(s: *Server, block_id: []const u8) ?*BlockInfo {
        return s.blocks.getPtr(block_id);
    }

    fn infoFor(s: *Server, block_id: []const u8) ?*BlockInfo {
        if (s.blocks.getPtr(block_id)) |b| return b;
        const key = gpa.dupe(u8, block_id) catch return null;
        s.blocks.put(gpa, key, .{}) catch {
            gpa.free(key);
            return null;
        };
        return s.blocks.getPtr(block_id);
    }

    /// Marks a block looked at, such as when its pane is shown and focused.
    pub fn clearAttention(s: *Server, block_id: []const u8) void {
        const b = s.blocks.getPtr(block_id) orelse return;
        if (!b.attention) return;
        b.attention = false;
        s.notify(.block, block_id);
    }

    fn handleBlockEvent(s: *Server, session_id: []const u8, payload: json.Value) void {
        const block = json.str(payload, "block_id") orelse return;
        if (s.only_window) |id| {
            const v = s.sessionView(session_id) orelse return;
            const w = v.window(id) orelse return;
            if (w.findBlock(block) == null) return;
        }
        const name = json.str(payload, "name") orelse return;
        const fields = json.get(payload, "payload");
        const b = s.infoFor(block) orelse return;
        if (eql(name, "program_status_changed") or eql(name, "program_status_removed")) {
            // A pane holds several records, a parent's and its children's, and an event tells of
            // one. Which counts now is the server's to say, so its whole list is read again.
            // Nothing has changed locally yet. Notify from the reply, not twice per event.
            return s.readStatus(session_id, block, true);
        } else if (eql(name, "process_changed")) {
            s.setProgram(b, json.get(fields, "foreground"));
        } else if (eql(name, "pwd_changed")) {
            setStr(&b.folder, json.str(fields, "pwd"));
        } else if (eql(name, "title_changed")) {
            setStr(&b.title, json.str(fields, "title"));
        } else if (eql(name, "bell")) {
            b.attention = true;
            s.notify(.bell, block);
        } else if (eql(name, "clipboard_written")) {
            if (json.str(fields, "text")) |text| {
                s.gotClipboard(text);
            } else if ((json.int(fields, "bytes") orelse 0) > 0) {
                // Too large for the event; the server keeps it a while to be read.
                const bytes = json.int(fields, "bytes").?;
                if (bytes > 8 * 1024 * 1024) return s.showMessage("That copy is too large for the clipboard");
                const id = json.int(fields, "id") orelse 0;
                const d: Owned = .{ .text = gpa.dupe(u8, block) catch return };
                s.call("block.method", .{ .session_id = session_id, .block_id = block, .method = "clipboard_read", .args = .{ .id = id, .offset = 0, .max_bytes = bytes } }, Owned, d, gotLargeCopy);
            }
            return;
        } else if (eql(name, "progress_report")) {
            const state = json.str(fields, "state") orelse "";
            const percent = json.int(fields, "progress");
            if (eql(state, "set")) {
                if (percent) |p| b.progress = @intCast(std.math.clamp(p, 0, 100));
            } else if (eql(state, "indeterminate")) {
                b.progress = -1;
            } else if (eql(state, "pause") or eql(state, "error")) {
                if (percent) |p| b.progress = @intCast(std.math.clamp(p, 0, 100));
            } else b.progress = null;
        } else if (eql(name, "desktop_notification")) {
            const title = json.str(fields, "title") orelse "";
            const body = json.str(fields, "body") orelse "";
            var buf: [512]u8 = undefined;
            const text = if (title.len > 0 and body.len > 0) std.fmt.bufPrint(&buf, "{s}: {s}", .{ title, body }) catch title else if (title.len > 0) title else body;
            s.alert_kind = .notification;
            if (text.len > 0) s.raiseAlert(session_id, block, text);
        } else return;
        s.notify(.block, block);
    }

    fn gotClipboard(s: *Server, text: []const u8) void {
        s.clipboard_text.clearRetainingCapacity();
        s.clipboard_text.appendSlice(gpa, text) catch return;
        s.notify(.clipboard, null);
    }

    fn gotLargeCopy(s: *Server, _: *Owned, r: Result) void {
        switch (r) {
            .ok => |p| if (json.str(p, "data")) |d| s.gotClipboard(d),
            .err => s.showMessage("Couldn't copy that text from the server"),
        }
    }

    fn raiseAlert(s: *Server, session_id: []const u8, block_id: []const u8, text: []const u8) void {
        inline for (.{ .{ &s.alert_text, text }, .{ &s.alert_session, session_id }, .{ &s.alert_block, block_id } }) |e| {
            e[0].clearRetainingCapacity();
            e[0].appendSlice(gpa, e[1]) catch {};
        }
        s.notify(.alert, block_id);
    }

    fn setStatus(_: *Server, b: *BlockInfo, r: json.Value) bool {
        const state = json.str(r, "state") orelse return false;
        const was = if (b.has_status) b.status else .other;
        const status: StatusKind = if (eql(state, "working")) .working else if (eql(state, "blocked")) .blocked else if (eql(state, "done")) .done else if (eql(state, "error")) .failed else .other;
        const progress: ?i32 = if (json.int(r, "progress")) |p| @intCast(std.math.clamp(p, 0, 100)) else b.progress;
        var changed = !b.has_status or status != was or progress != b.progress or b.since == 0;
        inline for (.{
            .{ &b.status_app, json.str(r, "effective_app") orelse json.str(r, "app") },
            .{ &b.status_kind, json.str(r, "kind") },
            .{ &b.message, json.str(r, "msg") },
            .{ &b.task, json.str(r, "title") },
        }) |field| {
            const old = field[0].*;
            const new = field[1];
            const same = if (old) |v| new != null and eql(v, new.?) else new == null;
            if (!same) {
                setStr(field[0], new);
                changed = true;
            }
        }
        b.has_status = true;
        b.status = status;
        b.progress = progress;
        if (status != was or b.since == 0) b.since = glib.getMonotonicTime();
        return changed;
    }

    /// What to call a program: the name it was started by when its file is named for its version,
    /// as Claude Code's is (`claude` runs a file called `2.1.322`), and its own name otherwise.
    fn programName(name: []const u8, invoked_path: ?[]const u8) []const u8 {
        if (name.len == 0 or !std.ascii.isDigit(name[0])) return name;
        const path = invoked_path orelse return name;
        const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
        return if (base.len > 0) base else name;
    }

    test programName {
        try std.testing.expectEqualStrings("claude", programName("2.1.322", "/home/someone/.local/bin/claude"));
        try std.testing.expectEqualStrings("2.1.322", programName("2.1.322", null));
        try std.testing.expectEqualStrings("zsh", programName("zsh", "/bin/zsh"));
        try std.testing.expectEqualStrings("codex", programName("codex", "/opt/bin/codex-cli"));
    }

    /// What a program is running, where that says more than its own name: an interpreter's
    /// script, or failing that the name the program has given itself when it differs from its
    /// file's, as pi does (it runs as `node` and calls itself `pi`).
    fn runs(name: []const u8, script: ?[]const u8, argv0: ?[]const u8) ?[]const u8 {
        if (script) |s| return if (std.mem.lastIndexOfScalar(u8, s, '/')) |i| s[i + 1 ..] else s;
        const given = argv0 orelse return null;
        const base = if (std.mem.lastIndexOfScalar(u8, given, '/')) |i| given[i + 1 ..] else given;
        // A login shell's "-zsh" is still zsh.
        const own = std.mem.trimStart(u8, base, "-");
        return if (own.len == 0 or std.mem.eql(u8, own, name)) null else own;
    }

    test runs {
        try std.testing.expectEqualStrings("server.js", runs("node", "/srv/app/server.js", "node").?);
        try std.testing.expectEqualStrings("pi", runs("node", null, "pi").?);
        try std.testing.expect(runs("zsh", null, "-zsh") == null);
        try std.testing.expect(runs("nvim", null, "/usr/bin/nvim") == null);
        try std.testing.expect(runs("htop", null, null) == null);
    }

    fn localPid(s: *const Server, foreground: ?json.Value) ?i32 {
        if (@import("builtin").os.tag != .linux or !std.mem.startsWith(u8, s.url, "unix://")) return null;
        if ((json.int(foreground, "user_id") orelse return null) != std.c.getuid()) return null;
        const pid = json.int(foreground, "pid") orelse return null;
        return if (pid > 1) std.math.cast(i32, pid) else null;
    }

    /// An interpreter's script says more than its name, so node running claude counts as claude.
    fn setProgram(s: *Server, b: *BlockInfo, foreground: ?json.Value) void {
        b.foreground_pid = null;
        const name = programName(json.str(foreground, "name") orelse return, json.str(foreground, "invoked_path"));
        b.foreground_pid = s.localPid(foreground);
        var buf: [256]u8 = undefined;
        const text = if (runs(name, json.str(foreground, "script"), json.str(foreground, "argv0"))) |what|
            std.fmt.bufPrint(&buf, "{s}/{s}", .{ name, what }) catch name
        else
            name;
        setStr(&b.program, text);
    }

    test "a PID needs a matching local user and a fresh program name" {
        if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
        var url = "unix:///test".*;
        var server: Server = .{ .url = &url, .client_label = &.{}, .state = .online };
        var b: BlockInfo = .{};
        defer b.deinit();
        var buf: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "[{{\"name\":\"pi\",\"user_id\":{d},\"pid\":42}},{{\"user_id\":{d},\"pid\":99}}]", .{ std.c.getuid(), std.c.getuid() });
        const fields = try std.json.parseFromSlice(json.Value, std.testing.allocator, text, .{});
        defer fields.deinit();
        server.setProgram(&b, fields.value.array.items[0]);
        try std.testing.expectEqual(@as(?i32, 42), b.foreground_pid);
        server.setProgram(&b, fields.value.array.items[1]);
        try std.testing.expect(b.foreground_pid == null);
        var remote = "ssh://test".*;
        server.url = &remote;
        server.setProgram(&b, fields.value.array.items[0]);
        try std.testing.expect(b.foreground_pid == null);
    }

    const DetailFor = struct {
        session_id: []u8,
        block_id: []u8,
        which: enum { status, title, process, pwd },
        /// Whether a change of status found by this read is news to tell the person.
        announce: bool = false,
        fn deinit(d: *DetailFor) void {
            gpa.free(d.session_id);
            gpa.free(d.block_id);
        }
    };

    fn readStatus(s: *Server, session_id: []const u8, block_id: []const u8, announce: bool) void {
        const d: DetailFor = .{
            .session_id = gpa.dupe(u8, session_id) catch return,
            .block_id = gpa.dupe(u8, block_id) catch return,
            .which = .status,
            .announce = announce,
        };
        s.call("com.superlogical.terminal.program_status", .{ .session_id = session_id, .block_id = block_id }, DetailFor, d, gotDetail);
    }

    /// Takes the most pressing of a pane's records as its status, or none when it has no record
    /// left, and when that is news marks the pane and raises the alert for it.
    fn applyStatus(s: *Server, b: *BlockInfo, session_id: []const u8, block: []const u8, best: ?json.Value, announce: bool) bool {
        const had = b.has_status;
        const was = b.status;
        const rec = best orelse {
            const changed = had or was != .other or b.message != null;
            b.has_status = false;
            b.status = .other;
            setStr(&b.message, null);
            return changed;
        };
        if (!s.setStatus(b, rec)) return false;
        if (!announce or (had and b.status == was)) return true;
        if (b.status == .done or b.status == .blocked or b.status == .failed) b.attention = true;
        var buf: [256]u8 = undefined;
        const who = b.status_app orelse "A program";
        if (b.status == .blocked) {
            const k = b.status_kind orelse "";
            const what = if (eql(k, "permission")) "needs your permission" else if (eql(k, "question")) "has a question" else if (eql(k, "auth")) "needs a password" else "needs you";
            s.alert_kind = .blocked;
            s.raiseAlert(session_id, block, std.fmt.bufPrint(&buf, "{s} {s}", .{ who, what }) catch "A program needs you");
        } else if (b.status == .done or b.status == .failed) {
            s.alert_kind = if (b.status == .done) .done else .failed;
            s.raiseAlert(session_id, block, std.fmt.bufPrint(&buf, "{s} {s}", .{ who, if (b.status == .done) "finished" else "failed" }) catch "A program finished");
        }
        return true;
    }

    /// Reads what a block runs, where, and its status, once per connection that could have
    /// missed a change; events keep them current after. A read that never arrived is tried again.
    fn readDetails(s: *Server, session_id: []const u8, block_id: []const u8) void {
        const info = s.infoFor(block_id) orelse return;
        if (info.details != .unread) return;
        info.details = .reading;
        inline for (.{
            .{ "com.superlogical.terminal.program_status", .status },
            .{ "com.superlogical.terminal.title", .title },
            .{ "com.superlogical.terminal.process", .process },
            .{ "com.superlogical.terminal.pwd", .pwd },
        }) |e| {
            const d: DetailFor = .{
                .session_id = gpa.dupe(u8, session_id) catch return,
                .block_id = gpa.dupe(u8, block_id) catch return,
                .which = e[1],
            };
            s.call(e[0], .{ .session_id = session_id, .block_id = block_id }, DetailFor, d, gotDetail);
        }
    }

    fn gotDetail(s: *Server, d: *DetailFor, r: Result) void {
        const b = s.blocks.getPtr(d.block_id) orelse return;
        const payload = switch (r) {
            .ok => |p| p,
            .err => |e| {
                // Lost on the way rather than refused, so the next view of the block asks again.
                if (eql(e.code, "disconnected") or eql(e.code, "timeout")) b.details = .unread;
                return;
            },
        };
        // The four reads go out together and `pwd` is the last of them.
        if (d.which == .pwd and b.details == .reading) b.details = .read;
        switch (d.which) {
            .status => {
                // The most urgent record counts.
                var best: ?json.Value = null;
                var best_rank: u8 = 0;
                for (json.array(payload, "records")) |rec| {
                    const st = json.str(rec, "state") orelse continue;
                    const rank: u8 = if (eql(st, "blocked")) 4 else if (eql(st, "error")) 3 else if (eql(st, "working")) 2 else if (eql(st, "done")) 1 else 0;
                    if (best == null or rank > best_rank) {
                        best = rec;
                        best_rank = rank;
                    }
                }
                const changed = s.applyStatus(b, d.session_id, d.block_id, best, d.announce);
                if (d.announce and !changed) return;
            },
            .title => setStr(&b.title, json.str(payload, "title")),
            .process => s.setProgram(b, json.get(payload, "foreground")),
            .pwd => setStr(&b.folder, json.str(payload, "pwd")),
        }
        s.notify(.block, d.block_id);
    }

    test "only changed program reports notify, including detail-only changes and removals" {
        const Counts = struct {
            blocks: usize = 0,
            alerts: usize = 0,
            fn changed(ctx: *anyopaque, what: Change, _: ?[]const u8) void {
                const counts: *@This() = @ptrCast(@alignCast(ctx));
                if (what == .block) counts.blocks += 1;
                if (what == .alert) counts.alerts += 1;
            }
        };
        var counts: Counts = .{};
        var s: Server = .{ .url = &.{}, .client_label = &.{}, .observer = .{ .ctx = &counts, .changed = Counts.changed } };
        defer s.alert_text.deinit(gpa);
        defer s.alert_session.deinit(gpa);
        defer s.alert_block.deinit(gpa);
        defer s.blocks.deinit(gpa);
        try s.blocks.put(gpa, "b", .{});
        const b = s.blockInfo("b").?;
        defer b.deinit();
        const event = try std.json.parseFromSlice(json.Value, std.testing.allocator,
            \\{"name":"program_status_changed","block_id":"b"}
        , .{});
        defer event.deinit();
        b.details = .read;
        s.handleBlockEvent("s", event.value); // Disconnected: retry later, no local change yet.
        try std.testing.expect(b.details == .unread and counts.blocks == 0);
        var d: DetailFor = .{ .session_id = @constCast("s"), .block_id = @constCast("b"), .which = .status, .announce = true };
        const replies = try std.json.parseFromSlice(json.Value, std.testing.allocator,
            \\[{"records":[{"state":"working","app":"pi"}]},
            \\ {"records":[{"state":"working","app":"pi","msg":"new"}]},
            \\ {"records":[{"state":"working","app":"pi","msg":"new","progress":12}]},
            \\ {"records":[{"state":"working"},{"state":"blocked","kind":"question"}]},
            \\ {"records":[{"state":"blocked","kind":"permission"}]},
            \\ {"records":[{"state":"blocked","kind":"permission","title":"task"}]},
            \\ {"records":[{"state":"blocked","kind":"permission","title":"task","effective_app":"pi"}]},
            \\ {"records":[]}]
        , .{});
        defer replies.deinit();
        for (replies.value.array.items, 1..) |reply_data, i| {
            for (0..2) |_| s.gotDetail(&d, .{ .ok = reply_data });
            try std.testing.expectEqual(i, counts.blocks);
        }
        try std.testing.expectEqual(1, counts.alerts);
        try std.testing.expect(!b.has_status and b.attention and b.progress == 12);
        d.announce = false; // A full detail read still notifies even when unchanged.
        s.gotDetail(&d, .{ .ok = null });
        try std.testing.expectEqual(replies.value.array.items.len + 1, counts.blocks);
    }

    fn listed(s: *Server, _: *void, r: Result) void {
        const payload = switch (r) {
            .ok => |p| p,
            .err => return,
        };
        const items = json.array(payload, "sessions");
        s.clearSessions();
        for (items) |item| s.addSession(item);
        s.dropViewsOfGoneSessions();
        s.notify(.sessions, null);
    }

    /// Rex actions can ask the client that started them to do something and wait for the answer,
    /// so every request gets one, even if it's only that Renux can't do it.
    fn handlePerform(s: *Server, payload: json.Value) void {
        const call_id = json.str(payload, "call_id") orelse return;
        if (!@import("../settings/settings.zig").current.remote_control) {
            return s.reply(call_id, "not_supported", "Remote control is off in Renux's settings");
        }
        const action = json.str(payload, "action") orelse "";
        const args = json.get(payload, "args");
        const session_id = json.str(args, "session_id") orelse json.str(payload, "session_id");
        if (s.performer) |p| if (p.perform(p.ctx, action, args, session_id)) return s.reply(call_id, null, null);
        s.reply(call_id, "not_supported", "Renux can't do that yet");
    }

    fn reply(s: *Server, call_id: []const u8, code: ?[]const u8, message: ?[]const u8) void {
        const c = s.control orelse return;
        if (code) |k| {
            c.fire("client.reply", .{ .call_id = call_id, .@"error" = .{ .code = k, .message = message orelse "" } });
        } else {
            c.fire("client.reply", .{ .call_id = call_id, .result = null });
        }
    }

    pub const PromptAnswer = union(enum) {
        cancelled,
        text: []const u8,
        ids: []const []const u8,
    };

    pub fn answerPrompt(s: *Server, call_id: []const u8, answer: PromptAnswer) void {
        const c = s.control orelse return;
        switch (answer) {
            .cancelled => c.fire("client.reply", .{ .call_id = call_id, .result = .{ .cancelled = true } }),
            .text => |text| c.fire("client.reply", .{ .call_id = call_id, .result = .{ .text = text } }),
            .ids => |ids| c.fire("client.reply", .{ .call_id = call_id, .result = .{ .ids = ids } }),
        }
    }

    // Sessions and views.

    fn hasSession(s: *Server, id: []const u8) bool {
        for (s.sessions.items) |session| if (eql(session.id, id)) return true;
        return false;
    }

    pub fn refreshSessions(s: *Server) void {
        s.call("session.list", no_args, void, {}, listed);
        for (s.sessions.items) |session| s.refreshView(session.id, -1);
    }

    pub fn sessionView(s: *Server, id: []const u8) ?*view.SessionView {
        return s.views.get(id);
    }

    /// Adds a session as the server describes it: an object with `session_id` and `label`.
    fn addSession(s: *Server, item: ?json.Value) void {
        const id = gpa.dupe(u8, json.str(item, "session_id") orelse return) catch return;
        const label = gpa.dupe(u8, json.str(item, "label") orelse "") catch return gpa.free(id);
        s.sessions.append(gpa, .{ .id = id, .label = label }) catch {
            gpa.free(id);
            gpa.free(label);
        };
    }

    fn clearSessions(s: *Server) void {
        for (s.sessions.items) |session| {
            gpa.free(session.id);
            gpa.free(session.label);
        }
        s.sessions.clearRetainingCapacity();
    }

    fn removeSession(s: *Server, id: []const u8) void {
        var i: usize = 0;
        while (i < s.sessions.items.len) {
            const session = s.sessions.items[i];
            if (eql(session.id, id)) {
                _ = s.sessions.orderedRemove(i);
                s.dropView(id);
                // Its terminals kept off screen go with it.
                var k: usize = 0;
                while (k < s.parked.items.len) {
                    const st = s.parked.items[k];
                    if (!eql(st.session_id, id)) {
                        k += 1;
                        continue;
                    }
                    _ = s.parked.orderedRemove(k);
                    if (s.streams.fetchRemove(st.block_id)) |e| e.value.destroy();
                }
                if (s.attached.fetchRemove(id)) |e| gpa.free(e.key);
                gpa.free(session.id);
                gpa.free(session.label);
            } else i += 1;
        }
        s.notify(.sessions, null);
    }

    fn dropView(s: *Server, id: []const u8) void {
        if (s.views.fetchRemove(id)) |e| e.value.destroy();
    }

    fn dropViewsOfGoneSessions(s: *Server) void {
        var gone: std.ArrayList([]const u8) = .empty;
        defer gone.deinit(gpa);
        var it = s.views.keyIterator();
        while (it.next()) |k| if (!s.hasSession(k.*)) gone.append(gpa, k.*) catch {};
        for (gone.items) |k| s.dropView(k);
    }

    pub fn refreshView(s: *Server, session_id: []const u8, if_newer_than: i64) void {
        if (s.views.get(session_id)) |known| if (if_newer_than >= 0 and if_newer_than <= known.revision) return;
        if (s.fetching.getPtr(session_id)) |again| {
            // A fetch is in flight, but it may predate this change, so fetch again afterwards.
            again.* = true;
            return;
        }
        s.fetchView(session_id, 0);
    }

    const ViewFetch = struct {
        session_id: []u8,
        tries: u8,
        fn deinit(f: *ViewFetch) void {
            gpa.free(f.session_id);
        }
    };

    fn fetchView(s: *Server, session_id: []const u8, tries: u8) void {
        const key = gpa.dupe(u8, session_id) catch return;
        s.fetching.put(gpa, key, false) catch return gpa.free(key);
        const own = gpa.dupe(u8, session_id) catch {
            if (s.fetching.fetchRemove(session_id)) |e| gpa.free(e.key);
            return;
        };
        s.call("session.view", .{ .session_id = session_id }, ViewFetch, .{ .session_id = own, .tries = tries }, fetchedView);
    }

    fn fetchedView(s: *Server, f: *ViewFetch, r: Result) void {
        const again = if (s.fetching.fetchRemove(f.session_id)) |e| blk: {
            gpa.free(e.key);
            break :blk e.value;
        } else false;
        switch (r) {
            .ok => |payload| s.applyView(payload),
            .err => |e| if (eql(e.code, "timeout") and s.control != null and s.hasSession(f.session_id)) {
                // The layout on screen is stale until this arrives, so ask again, then say so.
                if (f.tries < 2) return s.fetchView(f.session_id, f.tries + 1);
                s.showMessage("Couldn't read this session's layout from the server");
            },
        }
        if (again) s.refreshView(f.session_id, -1);
    }

    fn applyView(s: *Server, payload: ?json.Value) void {
        if (std.c.getenv("RENUX_DEBUG") != null) {
            const text = std.json.Stringify.valueAlloc(gpa, payload, .{}) catch "";
            defer gpa.free(text);
            log.info("view: {s}", .{text[0..@min(text.len, 600)]});
        }
        const v = (view.parse(payload) catch return) orelse return;
        if (!s.hasSession(v.session_id)) {
            v.destroy();
            return;
        }
        // An older view lost a race with a newer one, and the same revision is the same view:
        // several answers often carry it, and showing each again would rebuild the panes each time.
        if (s.views.get(v.session_id)) |old| if (old.revision >= v.revision) {
            v.destroy();
            return;
        };
        // A session whose last window just closed has nothing left in it, and goes too.
        const emptied = v.windows.len == 0 and if (s.views.get(v.session_id)) |old|
            (if (s.only_window) |id| old.window(id) != null else old.windows.len > 0)
        else
            false;
        const entry = s.views.getOrPut(gpa, v.session_id) catch return v.destroy();
        if (entry.found_existing) {
            const old = entry.value_ptr.*;
            // Keep local reminders across layout changes, but not after a window closes.
            for (old.windows) |w| if (w.unread) {
                if (v.window(w.id)) |next| next.unread = true;
            };
            old.destroy();
        }
        // The key points into the view, so replace it with the new one's.
        entry.key_ptr.* = v.session_id;
        entry.value_ptr.* = v;
        for (s.sessions.items) |*session| if (eql(session.id, v.session_id) and v.label.len > 0 and !eql(session.label, v.label)) {
            const copy = gpa.dupe(u8, v.label) catch break;
            gpa.free(session.label);
            session.label = copy;
            s.notify(.sessions, null);
        };
        for (v.windows) |*w| {
            if (s.only_window) |id| if (!eql(w.id, id)) continue;
            s.readWindowDetails(v.session_id, w);
        }
        if (s.tracksSpawns()) _ = lineage.viewChanged(v);
        s.notify(.view, v.session_id);
        if (emptied) s.destroySession(v.session_id);
    }

    /// The first view arrived before we knew which window to watch.
    pub fn pinWindow(s: *Server, session_id: []const u8, window_id: []const u8) void {
        setStr(&s.only_window, window_id);
        const v = s.sessionView(session_id) orelse return;
        s.readWindowDetails(session_id, v.window(window_id) orelse return);
    }

    fn readWindowDetails(s: *Server, session_id: []const u8, w: *const view.Window) void {
        for (w.layers) |l| for (l.blocks) |blk| if (blk.isTerminal()) s.readDetails(session_id, blk.id);
    }

    // Terminals.

    /// The live terminal for a block, connecting its stream on first use.
    pub fn terminal(s: *Server, session_id: []const u8, block_id: []const u8) ?*Stream {
        if (s.streams.get(block_id)) |st| {
            s.unpark(st);
            return st;
        }
        const st = Stream.create(s, session_id, block_id) catch return null;
        s.streams.put(gpa, st.block_id, st) catch {
            st.destroy();
            return null;
        };
        return st;
    }

    /// Stops streaming a block for good: it closed, or too many others are kept.
    pub fn releaseTerminal(s: *Server, block_id: []const u8) void {
        const e = s.streams.fetchRemove(block_id) orelse return;
        s.unpark(e.value);
        e.value.destroy();
    }

    /// Keeps a block's terminal live after its pane left the screen, so coming back to its tab
    /// or session shows it at once instead of an empty pane while it connects and reads the
    /// screen again. Only the most recently left are kept; the oldest goes when there are more.
    pub fn parkTerminal(s: *Server, block_id: []const u8) void {
        const st = s.streams.get(block_id) orelse return;
        // Nothing comes back to a session that ended.
        if (!s.hasSession(st.session_id)) return s.releaseTerminal(block_id);
        s.unpark(st);
        s.parked.append(gpa, st) catch return s.releaseTerminal(block_id);
        if (s.parked.items.len > max_parked) {
            const oldest = s.parked.orderedRemove(0);
            if (s.streams.fetchRemove(oldest.block_id)) |e| e.value.destroy();
        }
    }

    /// Connects the terminals of a session's other tabs ahead of time and keeps them, so the
    /// first switch to a tab shows its panes at once too. Warm at most a dozen per pass.
    pub fn readyTerminals(s: *Server, session_id: []const u8, shown_window: ?[]const u8) void {
        const v = s.sessionView(session_id) orelse return;
        // Guessing the next tab must not evict a live terminal. Leave one slot for the
        // pane we are leaving: it can be parked before its replacement is unparked.
        var room = @min(max_parked / 2, (max_parked - 1) -| s.parked.items.len);
        for (v.windows) |w| {
            if (shown_window) |id| if (eql(w.id, id)) continue;
            for (w.layers) |l| for (l.blocks) |b| {
                if (room == 0) return;
                if (!b.hasTerminalUI() or s.streams.contains(b.id)) continue;
                room -= 1;
                if (s.terminal(session_id, b.id) != null) s.parkTerminal(b.id);
            };
        }
    }

    fn unpark(s: *Server, st: *Stream) void {
        if (std.mem.indexOfScalar(*Stream, s.parked.items, st)) |i| _ = s.parked.orderedRemove(i);
    }

    const TicketFor = struct {
        session_id: []u8,
        block_id: []u8,
        gen: u32,
        fn deinit(t: *TicketFor) void {
            gpa.free(t.session_id);
            gpa.free(t.block_id);
        }
    };

    /// Issues a data ticket for a stream, attaching to its session first.
    pub fn requestTicket(s: *Server, st: *Stream, gen: u32) void {
        const t: TicketFor = .{
            .session_id = gpa.dupe(u8, st.session_id) catch return,
            .block_id = gpa.dupe(u8, st.block_id) catch return,
            .gen = gen,
        };
        if (s.control == null) {
            // It asks again when the connection comes back.
            var copy = t;
            copy.deinit();
            return;
        }
        s.whenAttached(st.session_id, TicketFor, t, connectData);
    }

    fn connectData(s: *Server, t: *TicketFor, failure: ?control.Failure) void {
        if (failure != null) {
            if (s.streams.get(t.block_id)) |st| st.ticketFailed(t.gen);
            return;
        }
        const session_id = gpa.dupe(u8, t.session_id) catch return;
        const copy: TicketFor = .{
            .session_id = session_id,
            .block_id = gpa.dupe(u8, t.block_id) catch return gpa.free(session_id),
            .gen = t.gen,
        };
        s.call("data.connect", .{ .session_id = t.session_id, .block_id = t.block_id, .data_ref_id = "terminal", .subprotocol = stream_mod.protocol }, TicketFor, copy, ticketIssued);
    }

    /// Something waiting for a session to be attached.
    const Waiter = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, s: *Server, failure: ?control.Failure) void,
    };

    /// Runs `then` once this client is attached to the session, attaching first if needed, or
    /// with the failure if that can't be done. `then` is always called once; `extra` is freed after.
    fn whenAttached(s: *Server, session_id: []const u8, comptime Extra: type, extra: Extra, comptime then: fn (*Server, *Extra, ?control.Failure) void) void {
        const Box = struct {
            extra: Extra,
            fn run(ctx: *anyopaque, server: *Server, failure: ?control.Failure) void {
                const box: *@This() = @ptrCast(@alignCast(ctx));
                finish(server, &box.extra, failure);
                gpa.destroy(box);
            }
            fn finish(server: *Server, e: *Extra, failure: ?control.Failure) void {
                then(server, e, failure);
                if (comptime hasDeinit(Extra)) e.deinit();
            }
        };
        var mine = extra;
        if (s.attached.contains(session_id)) return Box.finish(s, &mine, null);
        const no_room: control.Failure = .{ .code = "internal", .message = "Out of memory" };
        const box = gpa.create(Box) catch return Box.finish(s, &mine, no_room);
        box.* = .{ .extra = extra };
        const waiter: Waiter = .{ .ctx = box, .run = Box.run };
        if (s.attaching.getPtr(session_id)) |waiters| {
            waiters.append(gpa, waiter) catch Box.run(box, s, no_room);
            return;
        }
        var waiters: std.ArrayList(Waiter) = .empty;
        waiters.append(gpa, waiter) catch return Box.run(box, s, no_room);
        const key = gpa.dupe(u8, session_id) catch {
            waiters.deinit(gpa);
            return Box.run(box, s, no_room);
        };
        s.attaching.put(gpa, key, waiters) catch {
            gpa.free(key);
            waiters.deinit(gpa);
            return Box.run(box, s, no_room);
        };
        const own = gpa.dupe(u8, session_id) catch return s.attachDone(session_id, no_room);
        s.call("session.attach", .{ .session_id = session_id }, Owned, .{ .text = own }, attachAnswered);
    }

    fn attachAnswered(s: *Server, id: *Owned, r: Result) void {
        switch (r) {
            .ok => |payload| {
                s.markAttached(id.text);
                if (json.get(payload, "view")) |v| s.applyView(v);
                s.attachDone(id.text, null);
            },
            .err => |e| s.attachDone(id.text, e),
        }
    }

    fn attachDone(s: *Server, session_id: []const u8, failure: ?control.Failure) void {
        const entry = s.attaching.fetchRemove(session_id) orelse return;
        gpa.free(entry.key);
        var waiters = entry.value;
        defer waiters.deinit(gpa);
        for (waiters.items) |w| w.run(w.ctx, s, failure);
    }

    fn ticketIssued(s: *Server, t: *TicketFor, r: Result) void {
        const st = s.streams.get(t.block_id) orelse return;
        switch (r) {
            .ok => |payload| if (json.str(payload, "ticket")) |ticket| st.gotTicket(t.gen, ticket) else st.ticketFailed(t.gen),
            .err => st.ticketFailed(t.gen),
        }
    }

    fn markAttached(s: *Server, session_id: []const u8) void {
        if (s.attached.contains(session_id)) return;
        const key = gpa.dupe(u8, session_id) catch return;
        s.attached.put(gpa, key, {}) catch gpa.free(key);
    }

    /// Reads the screen as escape sequences, for when a snapshot can't be decoded.
    pub fn readScreen(s: *Server, st: *Stream) void {
        s.call("block.method", .{ .session_id = st.session_id, .block_id = st.block_id, .method = "format", .args = .{ .format = "vt" } }, Owned, .{ .text = gpa.dupe(u8, st.block_id) catch return }, gotScreen);
    }

    fn gotScreen(s: *Server, block: *Owned, r: Result) void {
        const st = s.streams.get(block.text) orelse return;
        switch (r) {
            .ok => |payload| if (json.str(payload, "content")) |content| st.gotScreen(content),
            .err => {},
        }
    }

    /// A terminal reported the host's colors; every other terminal without its own follows them.
    pub fn gotHostColors(s: *Server, colors: stream_mod.Colors) void {
        s.host_colors = colors;
        var it = s.streams.valueIterator();
        while (it.next()) |st| st.*.hostColorsChanged();
        s.notify(.state, null);
    }

    // Input. These go out in order without waiting, so typing stays in order.

    pub fn sendKey(s: *Server, session_id: []const u8, block_id: []const u8, key: anytype) void {
        const c = s.control orelse {
            log.warn("key dropped: not connected", .{});
            return;
        };
        if (std.c.getenv("RENUX_DEBUG") != null) log.info("key to {s}", .{block_id});
        c.fire("client.key", .{ .session_id = session_id, .block_id = block_id, .key = key });
    }

    /// The last key of a sequence bound to a Lua function, with the keys typed before it.
    pub fn sendSequenceKey(s: *Server, session_id: []const u8, block_id: []const u8, key: anytype, prefix: []const []const u8) void {
        const c = s.control orelse {
            log.warn("key dropped: not connected", .{});
            return;
        };
        c.fire("client.key", .{ .session_id = session_id, .block_id = block_id, .key = key, .prefix = prefix });
    }

    const Moving = struct {
        session_id: []u8,
        block_id: []u8,
        fn deinit(m: *Moving) void {
            gpa.free(m.session_id);
            gpa.free(m.block_id);
        }
    };

    /// Moves a pane into a new window of its session. Rex can only place a pane beside another,
    /// so the new window starts with a shell that goes once the pane is in.
    pub fn moveToNewWindow(s: *Server, session_id: []const u8, block_id: []const u8) void {
        s.call("session.new_window", .{ .session_id = session_id, .layout = shell_layout, .focus = true }, Moving, .{
            .session_id = gpa.dupe(u8, session_id) catch return,
            .block_id = gpa.dupe(u8, block_id) catch return,
        }, movedWindowMade);
    }

    fn movedWindowMade(s: *Server, m: *Moving, r: Result) void {
        switch (r) {
            .ok => |payload| {
                const ids = json.array(payload, "block_ids");
                if (ids.len == 0 or ids[0] != .string) return;
                const temp = ids[0].string;
                s.moveBlock(m.session_id, m.block_id, temp, true, false);
                s.closeBlock(m.session_id, temp);
            },
            .err => |e| s.showMessage(e.message),
        }
    }

    /// Blocks that run without a place in any window.
    pub const DetachedList = struct {
        ctx: *anyopaque,
        session_id: []u8,
        done: *const fn (ctx: *anyopaque, session_id: []const u8, ids: []const []const u8, labels: []const []const u8) void,
        fn deinit(d: *DetachedList) void {
            gpa.free(d.session_id);
        }
    };

    pub fn listDetached(s: *Server, session_id: []const u8, ctx: *anyopaque, done: *const fn (ctx: *anyopaque, session_id: []const u8, ids: []const []const u8, labels: []const []const u8) void) void {
        s.call("session.list_blocks", .{ .session_id = session_id }, DetachedList, .{ .ctx = ctx, .session_id = gpa.dupe(u8, session_id) catch return, .done = done }, gotDetached);
    }

    fn gotDetached(_: *Server, d: *DetachedList, r: Result) void {
        var ids: std.ArrayList([]const u8) = .empty;
        defer ids.deinit(gpa);
        var labels: std.ArrayList([]const u8) = .empty;
        defer labels.deinit(gpa);
        switch (r) {
            .ok => |payload| for (json.array(payload, "blocks")) |b| {
                if (!eql(json.str(b, "placement") orelse "", "detached")) continue;
                ids.append(gpa, json.str(b, "block_id") orelse continue) catch break;
                labels.append(gpa, json.str(b, "label") orelse "pane") catch break;
            },
            .err => {},
        }
        d.done(d.ctx, d.session_id, ids.items, labels.items);
    }

    const Running = struct {
        session_id: []u8,
        text: []u8,
        fn deinit(r: *Running) void {
            gpa.free(r.session_id);
            gpa.free(r.text);
        }
    };

    /// Opens a new window in a session and types a command into its shell.
    pub fn newWindowRunning(s: *Server, session_id: []const u8, text: []const u8) void {
        s.call("session.new_window", .{ .session_id = session_id, .layout = shell_layout, .focus = true }, Running, .{
            .session_id = gpa.dupe(u8, session_id) catch return,
            .text = gpa.dupe(u8, text) catch return,
        }, runningWindowMade);
    }

    fn runningWindowMade(s: *Server, r: *Running, res: Result) void {
        switch (res) {
            .ok => |payload| {
                const ids = json.array(payload, "block_ids");
                if (ids.len == 0 or ids[0] != .string) return;
                s.writeText(r.session_id, ids[0].string, r.text);
            },
            .err => |e| s.showMessage(e.message),
        }
    }

    /// Splits the pane showing `anchor_id` and types a command into the new pane's shell. The
    /// new pane goes after the old one: to its right, or below it.
    pub fn newSplitRunning(s: *Server, session_id: []const u8, anchor_id: []const u8, horizontal: bool, text: []const u8) void {
        s.newShell(session_id, .{ .split = .{ .anchor = anchor_id, .horizontal = horizontal, .before = false } }, text);
    }

    /// Folders (and files, if asked) in a directory as the terminal's shell sees it. `readable`
    /// is whether there is a folder there that Rex could read.
    pub const DirList = struct {
        ctx: *anyopaque,
        done: *const fn (ctx: *anyopaque, path: []const u8, names: []const []const u8, files: []const bool, readable: bool) void,
    };
    /// The most entries a listing brings.
    pub const dir_limit = 400;

    pub fn listDir(s: *Server, session_id: []const u8, block_id: []const u8, path: []const u8, with_files: bool, cb: DirList) void {
        s.call("com.superlogical.terminal.list_dir", .{ .session_id = session_id, .block_id = block_id, .args = .{ .path = path, .files = with_files, .limit = dir_limit } }, DirList, cb, gotDir);
    }

    fn gotDir(_: *Server, cb: *DirList, r: Result) void {
        switch (r) {
            .ok => |payload| {
                var names: std.ArrayList([]const u8) = .empty;
                defer names.deinit(gpa);
                var files: std.ArrayList(bool) = .empty;
                defer files.deinit(gpa);
                for (json.array(payload, "entries")) |e| {
                    const name = json.str(e, "name") orelse continue;
                    names.append(gpa, name) catch break;
                    files.append(gpa, json.boolean(e, "file") orelse false) catch break;
                }
                cb.done(cb.ctx, json.str(payload, "path") orelse "", names.items, files.items, std.mem.eql(u8, json.str(payload, "status") orelse "", "ok"));
            },
            .err => cb.done(cb.ctx, "", &.{}, &.{}, false),
        }
    }

    /// Types text into a terminal as if from the keyboard.
    pub fn writeText(s: *Server, session_id: []const u8, block_id: []const u8, text: []const u8) void {
        s.act(session_id, "block.method", .{ .session_id = session_id, .block_id = block_id, .method = "write", .args = .{ .data = text } });
    }

    pub fn paste(s: *Server, session_id: []const u8, block_id: []const u8, text: []const u8) void {
        const c = s.control orelse return;
        c.fire("block.event", .{ .session_id = session_id, .block_id = block_id, .event = .{ .type = "paste", .payload = .{ .text = text } } });
    }

    pub fn sendFocus(s: *Server, session_id: []const u8, block_id: []const u8, focused: bool) void {
        const c = s.control orelse return;
        c.fire("block.event", .{ .session_id = session_id, .block_id = block_id, .event = .{ .type = "focus", .payload = .{ .action = if (focused) "in" else "out" } } });
    }

    /// `mods` is the held modifiers as Rex writes them, such as "shift+ctrl", or "".
    pub fn sendWheel(s: *Server, session_id: []const u8, block_id: []const u8, lines: f64, col: u16, row: u16, mods: []const u8) void {
        const c = s.control orelse return;
        c.fire("block.event", .{ .session_id = session_id, .block_id = block_id, .event = .{ .type = "wheel", .payload = .{
            .delta_mode = "line",
            .delta_x = 0,
            .delta_y = lines,
            .x = col,
            .y = row,
            .pixel = null,
            .mods = mods,
        } } });
    }

    pub fn sendMouse(s: *Server, session_id: []const u8, block_id: []const u8, action: []const u8, button: []const u8, col: u16, row: u16, mods: []const u8) void {
        const c = s.control orelse return;
        c.fire("block.event", .{ .session_id = session_id, .block_id = block_id, .event = .{ .type = "mouse", .payload = .{
            .action = action,
            .button = button,
            .buttons = Buttons{ .name = button, .pressed = eql(action, "press") },
            .x = col,
            .y = row,
            .pixel = null,
            .mods = mods,
        } } });
    }

    /// Rex wants the held buttons as {"left": true} on a press and null otherwise.
    const Buttons = struct {
        name: []const u8,
        pressed: bool,
        pub fn jsonStringify(b: Buttons, jw: anytype) !void {
            if (!b.pressed) return jw.write(null);
            try jw.beginObject();
            try jw.objectField(b.name);
            try jw.write(true);
            try jw.endObject();
        }
    };

    // Changes. Failures are shown to the person.

    /// The viewer and file browser speak the terminal protocol but aren't owned by
    /// the terminal creator. Dispatch resize through the block, then claim its size.
    pub fn fitBlock(s: *Server, session_id: []const u8, block_id: []const u8, cols: u16, rows: u16, cell_w: u32, cell_h: u32) void {
        s.act(session_id, "block.method", .{ .session_id = session_id, .block_id = block_id, .method = "resize", .args = .{
            .columns = cols,
            .rows = rows,
            .cell_width_px = std.math.clamp(cell_w, 1, 65535),
            .cell_height_px = std.math.clamp(cell_h, 1, 65535),
        } });
        s.act(session_id, "session.own_block", .{ .session_id = session_id, .block_ids = &[_][]const u8{block_id}, .mode = "take" });
    }

    pub fn focusBlock(s: *Server, session_id: []const u8, block_id: []const u8) void {
        s.act(session_id, "session.focus_block", .{ .session_id = session_id, .block_id = block_id });
    }

    pub fn focusWindow(s: *Server, session_id: []const u8, window_id: []const u8) void {
        s.act(session_id, "session.focus_window", .{ .session_id = session_id, .window_id = window_id });
    }

    pub fn closeBlock(s: *Server, session_id: []const u8, block_id: []const u8) void {
        s.act(session_id, "block.close", .{ .session_id = session_id, .block_id = block_id });
    }

    pub fn zoomBlock(s: *Server, session_id: []const u8, block_id: []const u8, zoom: bool) void {
        s.act(session_id, "session.zoom_block", .{ .session_id = session_id, .block_id = block_id, .zoom = zoom });
    }

    const ShellLayout = struct {
        block: struct {
            flavor: []const u8 = "com.superlogical.terminal.shell",
            options: ?struct { cwd: []const u8 } = null,
        } = .{},
    };
    const shell_layout: ShellLayout = .{};

    const ShellTarget = union(enum) {
        window: ?[]const u8,
        split: struct { anchor: []const u8, horizontal: bool, before: bool },
        floating: struct { window: []const u8, bounds: [4]f64 },
    };

    const NewShell = struct {
        arena: std.heap.ArenaAllocator,
        server: *Server,
        session_id: []const u8,
        target: ShellTarget,
        text: ?[]const u8,
        source_block: ?[]const u8 = null,

        fn release(p: *NewShell) void {
            var arena = p.arena;
            arena.deinit();
        }
    };

    fn newShell(s: *Server, session_id: []const u8, target: ShellTarget, text: ?[]const u8) void {
        if (s.control == null) return s.showMessage("Not connected to the server");
        var arena = std.heap.ArenaAllocator.init(gpa);
        const a = arena.allocator();
        const p = makeShellRequest(a, s, session_id, target, text) catch {
            arena.deinit();
            return;
        };
        p.arena = arena;
        s.whenAttached(p.session_id, *NewShell, p, shellAttached);
    }

    fn makeShellRequest(a: std.mem.Allocator, s: *Server, session_id: []const u8, target: ShellTarget, text: ?[]const u8) !*NewShell {
        const p = try a.create(NewShell);
        p.* = .{
            .arena = undefined,
            .server = s,
            .session_id = try a.dupe(u8, session_id),
            .target = switch (target) {
                .window => |id| .{ .window = if (id) |w| try a.dupe(u8, w) else null },
                .split => |t| .{ .split = .{ .anchor = try a.dupe(u8, t.anchor), .horizontal = t.horizontal, .before = t.before } },
                .floating => |t| .{ .floating = .{ .window = try a.dupe(u8, t.window), .bounds = t.bounds } },
            },
            .text = if (text) |t| try a.dupe(u8, t) else null,
        };
        return p;
    }

    fn shellAttached(s: *Server, pending: **NewShell, failure: ?control.Failure) void {
        const p = pending.*;
        if (failure) |f| {
            defer p.release();
            return s.showMessage(f.message);
        }
        const near = switch (p.target) {
            .window => |id| s.focusedIn(p.session_id, id),
            .split => |t| t.anchor,
            .floating => |t| s.focusedIn(p.session_id, t.window),
        };
        const c = s.control orelse {
            defer p.release();
            return s.showMessage("Not connected to the server");
        };
        const block = near orelse return sendShell(c, p, null);
        // Process cwd is live on the host and does not require shell integration.
        p.source_block = switch (p.target) {
            .split => |t| t.anchor,
            else => p.arena.allocator().dupe(u8, block) catch null,
        };
        c.callTimeout("com.superlogical.terminal.process", .{ .session_id = p.session_id, .block_id = block }, 1_000, control.Callback.of(NewShell, p, shellDirectory));
    }

    fn shellDirectory(p: *NewShell, r: Result) void {
        const s = p.server;
        const c = s.control orelse {
            defer p.release();
            return s.showMessage("Not connected to the server");
        };
        const cwd = switch (r) {
            .ok => |result| processDirectory(result),
            .err => |e| blk: {
                if (eql(e.code, "disconnected")) {
                    defer p.release();
                    return s.showMessage(e.message);
                }
                break :blk null;
            },
        };
        if (cwd) |dir| return sendShell(c, p, dir);
        const block = p.source_block orelse return sendShell(c, p, null);
        const info = s.blocks.getPtr(block) orelse return sendShell(c, p, null);
        const folder = info.folder orelse return sendShell(c, p, null);
        var buf: [2048]u8 = undefined;
        sendShell(c, p, folderPath(&buf, folder));
    }

    fn processDirectory(result: ?json.Value) ?[]const u8 {
        const cwd = json.str(json.get(result, "child") orelse return null, "cwd") orelse return null;
        return if (cwd.len != 0 and cwd[0] == '/') cwd else null;
    }

    fn sendShell(c: *Control, p: *NewShell, cwd: ?[]const u8) void {
        const layout: ShellLayout = if (cwd) |dir| .{ .block = .{ .options = .{ .cwd = dir } } } else shell_layout;
        const cb = control.Callback.of(NewShell, p, shellCreated);
        switch (p.target) {
            .window => c.call("session.new_window", .{ .session_id = p.session_id, .layout = layout }, cb),
            .split => |t| c.call("session.new_split", .{
                .session_id = p.session_id,
                .anchor_id = t.anchor,
                .direction = if (t.horizontal) "horizontal" else "vertical",
                .side = if (t.before) "before" else "after",
                .layout = layout,
                .focus = true,
            }, cb),
            .floating => |t| c.call("session.new_layer", .{ .session_id = p.session_id, .window_id = t.window, .bounds = t.bounds, .layout = layout, .focus = true }, cb),
        }
    }

    fn shellCreated(p: *NewShell, r: Result) void {
        defer p.release();
        switch (r) {
            .ok => |result| if (p.text) |text| {
                const ids = json.array(result, "block_ids");
                if (ids.len > 0 and ids[0] == .string) p.server.writeText(p.session_id, ids[0].string, text);
            },
            .err => |e| p.server.showMessage(e.message),
        }
    }

    /// The path in what a shell reports as its folder, which is a URL such as
    /// `file://host/Users/me/my%20work`: without the host, and with `%20` and the like read
    /// back into characters. Null when there is no usable path in it.
    pub fn folderPath(buf: []u8, pwd: []const u8) ?[]const u8 {
        var path = pwd;
        if (std.mem.startsWith(u8, path, "file://")) {
            path = path["file://".len..];
            path = path[std.mem.indexOfScalar(u8, path, '/') orelse return null ..];
        }
        if (path.len == 0 or path[0] != '/') return null;
        var n: usize = 0;
        var i: usize = 0;
        while (i < path.len) : (i += 1) {
            if (n == buf.len) return null;
            if (path[i] == '%' and i + 2 < path.len) {
                if (std.fmt.parseInt(u8, path[i + 1 .. i + 3], 16)) |byte| {
                    buf[n] = byte;
                    n += 1;
                    i += 2;
                    continue;
                } else |_| {}
            }
            buf[n] = path[i];
            n += 1;
        }
        return buf[0..n];
    }

    /// The pane with the keyboard in a window of a session, or in the session's shown window.
    fn focusedIn(s: *Server, session_id: []const u8, window_id: ?[]const u8) ?[]const u8 {
        const v = s.views.get(session_id) orelse return null;
        const w = (if (window_id) |id| v.window(id) else v.activeWindow()) orelse return null;
        return w.focused_block_id;
    }

    /// Splits the pane showing `anchor_id`, putting a new shell beside it or below it.
    pub fn newSplit(s: *Server, session_id: []const u8, anchor_id: []const u8, horizontal: bool, before: bool) void {
        s.newShell(session_id, .{ .split = .{ .anchor = anchor_id, .horizontal = horizontal, .before = before } }, null);
    }

    pub fn resizePane(s: *Server, session_id: []const u8, horizontal: bool, before_id: []const u8, after_id: []const u8, ratio: f64) void {
        s.act(session_id, "session.resize_pane", .{
            .session_id = session_id,
            .direction = if (horizontal) "horizontal" else "vertical",
            .before_block_id = before_id,
            .after_block_id = after_id,
            .ratio = std.math.clamp(ratio, 0.05, 0.95),
        });
    }

    /// A floating layer's bounds as sent: the server refuses any that don't fit the window, and
    /// float rounding can push an edge just past 1, so they stay a hair inside it.
    fn layerBounds(r: view.Rect) [4]f64 {
        const steps = 10_000.0;
        const down = struct {
            fn f(v: f64) f64 {
                return @floor(v * steps) / steps;
            }
        }.f;
        const x = std.math.clamp(down(r.x), 0, 0.9);
        const y = std.math.clamp(down(r.y), 0, 0.9);
        const margin = 1.0 / steps;
        return .{ x, y, @min(down(r.w), 1.0 - x - margin), @min(down(r.h), 1.0 - y - margin) };
    }

    pub fn floatBlock(s: *Server, session_id: []const u8, block_id: []const u8, bounds: view.Rect) void {
        s.act(session_id, "session.float_block", .{ .session_id = session_id, .block_id = block_id, .bounds = layerBounds(bounds) });
    }

    /// A new shell in its own floating layer of the shown window.
    pub fn newFloating(s: *Server, session_id: []const u8, window_id: []const u8, bounds: view.Rect) void {
        s.newShell(session_id, .{ .floating = .{ .window = window_id, .bounds = layerBounds(bounds) } }, null);
    }

    /// Moves a window just before another in the session's order, or to the end.
    pub fn moveWindow(s: *Server, session_id: []const u8, window_id: []const u8, before: ?[]const u8) void {
        if (before) |b| {
            s.act(session_id, "session.move_window", .{ .session_id = session_id, .window_id = window_id, .before_window_id = b });
        } else s.act(session_id, "session.move_window", .{ .session_id = session_id, .window_id = window_id });
    }

    /// Moves a session just before another in the list, or to the end.
    pub fn moveSession(s: *Server, session_id: []const u8, before: ?[]const u8) void {
        if (before) |b| {
            s.act(session_id, "session.move", .{ .session_id = session_id, .before_session_id = b });
        } else s.act(session_id, "session.move", .{ .session_id = session_id });
    }

    pub fn renameBlock(s: *Server, session_id: []const u8, block_id: []const u8, label: []const u8) void {
        s.act(session_id, "session.set_block_label", .{ .session_id = session_id, .block_id = block_id, .label = label });
    }

    pub fn setLayerMinimized(s: *Server, session_id: []const u8, layer_id: []const u8, minimized: bool) void {
        if (minimized) {
            s.act(session_id, "session.set_layer_state", .{ .session_id = session_id, .layer_id = layer_id, .state = "minimized" });
        } else {
            s.act(session_id, "session.set_layer_state", .{ .session_id = session_id, .layer_id = layer_id, .state = "normal", .focus = true });
        }
    }

    pub fn resizeLayer(s: *Server, session_id: []const u8, layer_id: []const u8, bounds: view.Rect) void {
        s.act(session_id, "session.resize_layer", .{ .session_id = session_id, .layer_id = layer_id, .bounds = layerBounds(bounds) });
    }

    pub fn raiseLayer(s: *Server, session_id: []const u8, layer_id: []const u8) void {
        s.act(session_id, "session.raise_layer", .{ .session_id = session_id, .layer_id = layer_id });
    }

    pub fn moveBlock(s: *Server, session_id: []const u8, block_id: []const u8, anchor_id: []const u8, horizontal: bool, before: bool) void {
        s.act(session_id, "session.move_block", .{
            .session_id = session_id,
            .block_id = block_id,
            .anchor_block_id = anchor_id,
            .direction = if (horizontal) "horizontal" else "vertical",
            .side = if (before) "before" else "after",
        });
    }

    pub fn swapBlocks(s: *Server, session_id: []const u8, a: []const u8, b: []const u8) void {
        s.act(session_id, "session.swap_blocks", .{ .session_id = session_id, .block_id = a, .other_block_id = b });
    }

    pub fn newWindow(s: *Server, session_id: []const u8, source_window: ?[]const u8) void {
        s.newShell(session_id, .{ .window = source_window }, null);
    }

    pub fn renameWindow(s: *Server, session_id: []const u8, window_id: []const u8, label: []const u8) void {
        s.act(session_id, "session.set_window_label", .{ .session_id = session_id, .window_id = window_id, .label = label });
    }

    pub fn renameSession(s: *Server, session_id: []const u8, label: []const u8) void {
        s.act(session_id, "session.set_label", .{ .session_id = session_id, .label = label });
    }

    /// Has the server read its config file again; every client then fetches its keymap.
    pub fn reloadConfig(s: *Server) void {
        if (s.control == null) return;
        s.call("server.config_reload", no_args, void, {}, acted);
    }

    pub fn closeWindow(s: *Server, session_id: []const u8, window_id: []const u8) void {
        s.act(session_id, "session.close_window", .{ .session_id = session_id, .window_id = window_id });
    }

    pub fn createSession(s: *Server, label: []const u8) void {
        if (s.control == null) return s.showMessage("Not connected to the server");
        s.call("session.create", .{
            .label = label,
            .initial_windows = &[_]@TypeOf(.{ .layout = shell_layout }){.{ .layout = shell_layout }},
        }, void, {}, createdSession);
    }

    fn createdSession(s: *Server, _: *void, r: Result) void {
        // Only the reply identifies a session we asked for. Every client gets the event.
        switch (r) {
            .ok => |p| s.notify(.session_created, json.str(p, "session_id")),
            .err => |e| {
                s.showMessage(e.message);
                s.notify(.session_created, null);
            },
        }
    }

    pub fn destroySession(s: *Server, session_id: []const u8) void {
        s.act(session_id, "session.destroy", .{ .session_id = session_id });
    }

    /// A change waiting for its session to be attached.
    const Pending = struct {
        method: []u8,
        payload: []u8,
        fn deinit(p: *Pending) void {
            gpa.free(p.method);
            gpa.free(p.payload);
        }
    };

    /// Check for updates only in the full app, not on every standalone launch.
    fn gotVersion(s: *Server, _: *void, r: Result) void {
        const payload = switch (r) {
            .ok => |p| p,
            .err => return,
        };
        if (json.str(payload, "rex_version")) |v| setStr(&s.rex_version, v);
        setStr(&s.platform, json.str(payload, "platform"));
        s.notify(.state, null);
        @import("updates.zig").check(s.rex_version);
    }

    /// The colors for the window while it shows this server: the theme picked in Settings, or
    /// the host's own where those come first or no theme is picked.
    pub fn windowColors(s: *Server) ?stream_mod.Colors {
        return stream_mod.chooseColors(s.own_colors, @import("../theme/themes.zig").active, s.host_colors);
    }

    /// The keys a pane on this server answers to: this server's own, or those of the server
    /// it takes its keys from once that one's are known.
    pub fn keyBindings(s: *Server) []Binding {
        if (s.keys_from) |other| if (other.isLive() and other.bindings.len > 0) return other.bindings;
        return s.bindings;
    }

    /// The keys of the key modes, such as resize, from the same place as `keyBindings`.
    pub fn modeBindings(s: *Server) []ModeBinding {
        if (s.keys_from) |other| if (other.isLive() and other.bindings.len > 0) return other.mode_bindings;
        return s.mode_bindings;
    }

    pub fn fetchKeymap(s: *Server) void {
        // The server resolves config keys over client defaults; recorded shortcuts go over both.
        const enter_key = if (@import("builtin").os.tag == .macos) "shift+cmd+c" else "ctrl+shift+space";
        s.call("client.keymap", json.Raw{ .text = "{\"defaults\":[{\"name\":\"renux\",\"bindings\":[{\"keys\":[\"" ++ enter_key ++ "\"],\"action\":\"pane.copy_mode.enter\"}]}]}" }, void, {}, gotDefaultKeymap);
    }

    fn gotDefaultKeymap(s: *Server, extra: *void, r: Result) void {
        // Older servers reject defaults; the docs do not name its introducing API revision.
        // The original handler ends a failed retry, rather than retrying again.
        switch (r) {
            .ok => gotKeymap(s, extra, r),
            .err => s.call("client.keymap", no_args, void, {}, gotKeymap),
        }
    }

    fn gotKeymap(s: *Server, _: *void, r: Result) void {
        const payload = switch (r) {
            .ok => |p| p,
            .err => |e| {
                log.warn("keymap failed: {s}", .{e.message});
                return;
            },
        };
        _ = s.keymap_arena.reset(.free_all);
        const a = s.keymap_arena.allocator();
        var list: std.ArrayList(Action) = .empty;
        for (json.array(payload, "actions")) |item| {
            const kind = json.str(item, "kind") orelse "";
            // Client actions belong to one specific app, such as Rex on a Mac.
            if (!eql(kind, "lua") and !eql(kind, "block")) continue;
            const name = json.str(item, "name") orelse continue;
            var keys: std.ArrayList(u8) = .empty;
            var args: ?[]const u8 = null;
            for (json.array(payload, "bindings")) |b| {
                if (json.str(b, "mode") != null) continue;
                if (!eql(json.str(b, "action") orelse "", name)) continue;
                if (s.only_window != null and json.array(b, "keys").len > 1) continue;
                if (keys.items.len > 0) break;
                for (json.array(b, "keys"), 0..) |k, i| {
                    if (i > 0) keys.append(a, ' ') catch {};
                    switch (k) {
                        .string => |t| keys.appendSlice(a, t) catch {},
                        else => {},
                    }
                }
                args = argsText(a, b);
            }
            list.append(a, .{
                .name = a.dupe(u8, name) catch continue,
                .title = a.dupe(u8, json.str(item, "title") orelse name) catch continue,
                .description = a.dupe(u8, json.str(item, "description") orelse "") catch continue,
                .category = a.dupe(u8, json.str(item, "category") orelse "") catch continue,
                .keywords = a.dupe(u8, json.str(item, "keywords") orelse "") catch continue,
                .keys = keys.items,
                .args = args,
                .needs_args = json.array(json.get(item, "args"), "required").len > 0,
            }) catch {};
        }
        s.actions = list.items;
        var modes: std.ArrayList(ModeBinding) = .empty;
        for (json.array(payload, "bindings")) |b| {
            const mode = json.str(b, "mode") orelse continue;
            const ks = json.array(b, "keys");
            if (ks.len != 1) continue;
            const key = switch (ks[0]) {
                .string => |t| t,
                else => continue,
            };
            const args = argsText(a, b);
            modes.append(a, .{
                .mode = a.dupe(u8, mode) catch continue,
                .keys = a.dupe(u8, key) catch continue,
                .action = a.dupe(u8, json.str(b, "action") orelse continue) catch continue,
                .args = args,
            }) catch {};
        }
        s.mode_bindings = modes.items;
        var binds: std.ArrayList(Binding) = .empty;
        for (json.array(payload, "bindings")) |b| {
            if (json.str(b, "mode") != null) continue;
            const action = json.str(b, "action") orelse continue;
            var seq: std.ArrayList([]const u8) = .empty;
            for (json.array(b, "keys")) |k| switch (k) {
                .string => |t| seq.append(a, a.dupe(u8, t) catch continue) catch {},
                else => {},
            };
            if (seq.items.len == 0) continue;
            var lua = false;
            for (json.array(payload, "actions")) |item| if (eql(json.str(item, "name") orelse "", action)) {
                lua = eql(json.str(item, "kind") orelse "", "lua");
            };
            const args = argsText(a, b);
            binds.append(a, .{ .keys = seq.items, .action = a.dupe(u8, action) catch continue, .args = args, .lua = lua }) catch {};
        }
        s.config_bindings = binds.items;
        s.applyShortcuts();
        if (std.c.getenv("RENUX_DEBUG") != null) log.info("keymap: {d} actions, {d} bindings, {d} in modes", .{ s.actions.len, json.array(payload, "bindings").len, modes.items.len });
        s.notify(.keymap, null);
    }

    /// Puts Renux's own shortcuts over the config's: an action with one loses the config's keys.
    pub fn applyShortcuts(s: *Server) void {
        _ = s.overrides_arena.reset(.retain_capacity);
        const a = s.overrides_arena.allocator();
        const mine = @import("../settings/settings.zig").current.shortcuts.items;
        var out: std.ArrayList(Binding) = .empty;
        for (s.config_bindings) |b| {
            // In a standalone terminal the first key (e.g. Ctrl+A) belongs to the shell.
            if (s.only_window != null and b.keys.len > 1) continue;
            const replaced = for (mine) |sc| {
                if (eql(sc.action, b.action) and eql(sc.args, b.args orelse "")) break true;
            } else false;
            if (!replaced) out.append(a, b) catch return;
        }
        for (mine) |sc| {
            if (sc.keys.len == 0) continue;
            var seq: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, sc.keys, ' ');
            while (it.next()) |k| seq.append(a, a.dupe(u8, k) catch return) catch return;
            if (s.only_window != null and seq.items.len > 1) continue;
            var lua = false;
            for (s.config_bindings) |b| if (eql(b.action, sc.action)) {
                lua = b.lua;
            };
            out.append(a, .{ .keys = seq.items, .action = a.dupe(u8, sc.action) catch return, .args = if (sc.args.len > 0) a.dupe(u8, sc.args) catch null else null, .lua = lua }) catch return;
        }
        s.addUnreadShortcut(&out);
        s.bindings = out.items;
    }

    fn addUnreadShortcut(s: *Server, out: *std.ArrayList(Binding)) void {
        const a = s.overrides_arena.allocator();
        const mine = @import("../settings/settings.zig").current.shortcuts.items;
        const sameKey = @import("../terminal/keys.zig").sameKey;
        const action = "client.tab.mark_unread";
        // Empty recorded keys explicitly turn the shortcut off.
        for (mine) |sc| if (eql(sc.action, action)) return;

        // Rex sends sequences, not a prefix. Prefer the one used to open a tab.
        var first: ?[]const u8 = null;
        var tab: ?[]const u8 = null;
        var ambiguous = false;
        for (out.items) |b| {
            if (eql(b.action, action)) return;
            if (b.keys.len < 2) continue;
            if (first == null) first = b.keys[0];
            if (!sameKey(first.?, b.keys[0])) ambiguous = true;
            if (eql(b.action, "client.tab.new")) {
                if (tab != null and !sameKey(tab.?, b.keys[0])) return;
                tab = b.keys[0];
            }
        }
        const prefix = tab orelse if (ambiguous) return else first orelse return;
        // Don't take over a key, including one that starts a longer sequence.
        for (out.items) |b| {
            if (b.keys.len == 0 or !sameKey(b.keys[0], prefix)) continue;
            if (b.keys.len == 1 or sameKey(b.keys[1], "u")) return;
        }
        const keys = a.dupe([]const u8, &.{ prefix, "u" }) catch return;
        out.append(a, .{ .keys = keys, .action = action, .args = null, .lua = false }) catch {};
    }

    /// Asks the server which other hosts it knows; the answer arrives as a `hosts` change.
    pub fn fetchHosts(s: *Server) void {
        s.call("hosts.list", no_args, void, {}, gotHosts);
    }

    fn gotHosts(s: *Server, _: *void, r: Result) void {
        const payload = switch (r) {
            .ok => |p| p,
            .err => |e| return s.showMessage(e.message),
        };
        _ = s.hosts_arena.reset(.free_all);
        const a = s.hosts_arena.allocator();
        var list: std.ArrayList(ListedHost) = .empty;
        for (json.array(payload, "hosts")) |h| {
            // The first supported address is the one a client connects to.
            var url: ?[]const u8 = null;
            for (json.array(h, "endpoints")) |e| switch (e) {
                .string => |t| if (url == null and (std.mem.startsWith(u8, t, "http://") or std.mem.startsWith(u8, t, "https://") or @import("ssh.zig").isSsh(t))) {
                    url = t;
                },
                else => {},
            };
            const u = url orelse continue;
            list.append(a, .{
                .label = a.dupe(u8, json.str(h, "label") orelse json.str(h, "id") orelse "Host") catch continue,
                .url = a.dupe(u8, u) catch continue,
            }) catch {};
        }
        s.listed_hosts = list.items;
        s.notify(.hosts, null);
    }

    /// Runs a client action here, the way the server would ask this client to: actions such as
    /// `pane.resize` or `client.mode.exit` belong to each app, so the server doesn't know them.
    pub fn performLocal(s: *Server, session_id: []const u8, action: []const u8, args: ?[]const u8) bool {
        const p = s.performer orelse return false;
        var parsed: ?std.json.Parsed(json.Value) = if (args) |t| std.json.parseFromSlice(json.Value, gpa, t, .{}) catch null else null;
        defer if (parsed) |*x| x.deinit();
        return p.perform(p.ctx, action, if (parsed) |x| x.value else null, session_id);
    }

    /// Runs one of the person's Rex actions, as the palette does.
    pub fn runAction(s: *Server, session_id: []const u8, block_id: ?[]const u8, action: []const u8, args: ?[]const u8) void {
        const text = actionRequest(gpa, session_id, block_id, action, args) catch return;
        defer gpa.free(text);
        s.act(session_id, "client.action", json.Raw{ .text = text });
    }

    /// Runs a change in a session, attaching to it first if needed. Failures are shown.
    fn act(s: *Server, session_id: []const u8, method: []const u8, payload: anytype) void {
        if (s.control == null) return s.showMessage("Not connected to the server");
        if (s.attached.contains(session_id)) {
            s.call(method, payload, void, {}, acted);
            return;
        }
        const encoded = std.json.Stringify.valueAlloc(gpa, payload, .{ .emit_null_optional_fields = false }) catch return;
        const p: Pending = .{
            .method = gpa.dupe(u8, method) catch return gpa.free(encoded),
            .payload = encoded,
        };
        s.whenAttached(session_id, Pending, p, actNow);
    }

    fn actNow(s: *Server, p: *Pending, failure: ?control.Failure) void {
        if (failure) |f| return s.showMessage(f.message);
        s.call(p.method, json.Raw{ .text = p.payload }, void, {}, acted);
    }

    fn acted(s: *Server, _: *void, r: Result) void {
        switch (r) {
            .ok => {},
            .err => |e| s.showMessage(e.message),
        }
    }

    /// Calls `method` and hands the result to `handler` along with `extra`, which the call owns.
    fn call(s: *Server, method: []const u8, payload: anytype, comptime Extra: type, extra: Extra, comptime handler: fn (*Server, *Extra, Result) void) void {
        const Ctx = struct {
            server: *Server,
            extra: Extra,
            fn done(ctx: *@This(), r: Result) void {
                handler(ctx.server, &ctx.extra, r);
                if (comptime hasDeinit(Extra)) ctx.extra.deinit();
                gpa.destroy(ctx);
            }
        };
        const ctx = gpa.create(Ctx) catch return;
        ctx.* = .{ .server = s, .extra = extra };
        const c = s.control orelse s.attempt orelse {
            Ctx.done(ctx, .{ .err = .{ .code = "disconnected", .message = "Not connected to the server" } });
            return;
        };
        c.call(method, payload, control.Callback.of(Ctx, ctx, Ctx.done));
    }
};

/// A `client.action` request. Fields go out only when set, as the Android app sends them.
fn actionRequest(a: std.mem.Allocator, session_id: []const u8, block_id: ?[]const u8, action: []const u8, args: ?[]const u8) ![]u8 {
    const request: struct { action: []const u8, session_id: []const u8, block_id: ?[]const u8, args: ?json.Raw, origin: []const u8 } = .{
        .action = action,
        .session_id = session_id,
        .block_id = block_id,
        .args = if (args) |t| .{ .text = t } else null,
        .origin = "palette",
    };
    return std.json.Stringify.valueAlloc(a, request, .{ .emit_null_optional_fields = false });
}

/// A binding's arguments as JSON text, or null when it has none.
fn argsText(a: std.mem.Allocator, binding: json.Value) ?[]const u8 {
    const v = json.get(binding, "args") orelse return null;
    if (v == .null) return null;
    return std.json.Stringify.valueAlloc(a, v, .{}) catch null;
}

/// A string a call owns until it finishes.
const Owned = struct {
    text: []u8,
    fn deinit(o: *Owned) void {
        gpa.free(o.text);
    }
};

fn hasDeinit(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "deinit"),
        else => false,
    };
}

fn freeKeys(map: anytype) void {
    var it = map.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    map.clearAndFree(gpa);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "a failed default keymap retries once even when the legacy request fails" {
    // A closed control connection reports each attempted call synchronously, without a socket.
    var c: Control = .{ .socket = undefined, .listener = undefined, .label = undefined, .version = undefined, .token = null, .revision = control.api_revision, .socket_done = true };
    defer c.pending.deinit(gpa);
    var bindings = [_]Binding{.{ .keys = &.{"ctrl+a"}, .action = "pane.zoom", .args = null, .lua = false }};
    var s: Server = .{ .url = undefined, .client_label = undefined, .control = &c, .bindings = &bindings };
    var extra: void = {};
    Server.gotDefaultKeymap(&s, &extra, .{ .err = .{ .code = "bad_request", .message = "Unknown field: defaults" } });
    try std.testing.expectEqual(@as(u64, 2), c.next_id);
    try std.testing.expectEqual(@as(usize, 0), c.pending.count());
    try std.testing.expectEqualStrings("pane.zoom", s.bindings[0].action);
}

test "a successful default keymap is parsed without a legacy retry" {
    const settings = @import("../settings/settings.zig");
    const shortcuts = settings.current.shortcuts;
    settings.current.shortcuts = .empty;
    defer settings.current.shortcuts = shortcuts;
    var c: Control = .{ .socket = undefined, .listener = undefined, .label = undefined, .version = undefined, .token = null, .revision = control.api_revision, .socket_done = true };
    defer c.pending.deinit(gpa);
    var s: Server = .{ .url = undefined, .client_label = undefined, .control = &c };
    defer s.keymap_arena.deinit();
    defer s.overrides_arena.deinit();
    var parsed = try std.json.parseFromSlice(json.Value, std.testing.allocator, "{\"bindings\":[{\"keys\":[\"ctrl+a\"],\"action\":\"pane.zoom\"}]}", .{});
    defer parsed.deinit();
    var extra: void = {};
    Server.gotDefaultKeymap(&s, &extra, .{ .ok = parsed.value });
    try std.testing.expectEqual(@as(u64, 1), c.next_id);
    try std.testing.expectEqual(@as(usize, 1), s.config_bindings.len);
    try std.testing.expectEqual(@as(usize, 1), s.bindings.len);
    try std.testing.expectEqualStrings("pane.zoom", s.config_bindings[0].action);
}

test "standalone terminals record the Rex revision without warning about it" {
    var s: Server = .{ .url = &.{}, .client_label = &.{}, .only_window = &.{} };
    defer s.message.deinit(gpa);
    const old = control.min_api_revision - 1;
    s.noteRevision(old);
    try std.testing.expectEqual(old, s.api_revision);
    try std.testing.expect(s.message.items.len == 0 and !s.warned_old);
    s.only_window = null;
    s.noteRevision(old);
    try std.testing.expect(s.warned_old and s.message.items.len > 0);
}

test "standalone terminals keep direct shortcuts but don't intercept prefixes" {
    const settings = @import("../settings/settings.zig");
    const saved = settings.current.shortcuts;
    defer settings.current.shortcuts = saved;
    var recorded = [_]settings.Shortcut{.{ .action = @constCast("session.new"), .keys = @constCast("ctrl+b c"), .args = "" }};
    settings.current.shortcuts.items = &recorded;
    var bindings = [_]Binding{
        .{ .keys = &.{ "ctrl+a", "c" }, .action = "client.tab.new", .args = null, .lua = false },
        .{ .keys = &.{"ctrl+shift+space"}, .action = "pane.copy_mode.enter", .args = null, .lua = false },
    };
    var s: Server = .{ .url = &.{}, .client_label = &.{}, .config_bindings = &bindings, .only_window = &.{} };
    defer s.overrides_arena.deinit();
    s.applyShortcuts();
    try std.testing.expectEqual(1, s.keyBindings().len);
    try std.testing.expectEqualStrings("pane.copy_mode.enter", s.keyBindings()[0].action);
    s.only_window = null;
    s.applyShortcuts();
    try std.testing.expectEqual(4, s.keyBindings().len);
}

test "mark unread follows the tab prefix without replacing a binding or a recorded shortcut" {
    const settings = @import("../settings/settings.zig");
    const shortcuts = settings.current.shortcuts;
    settings.current.shortcuts = .empty;
    defer settings.current.shortcuts = shortcuts;
    var bindings = [_]Binding{
        .{ .keys = &.{ "ctrl+x", "x" }, .action = "pane.close", .args = null, .lua = false },
        .{ .keys = &.{ "ctrl+b", "c" }, .action = "client.tab.new", .args = null, .lua = false },
        .{ .keys = &.{ "ctrl+b", "u", "z" }, .action = "pane.zoom", .args = null, .lua = false },
    };
    var s: Server = .{ .url = undefined, .client_label = undefined, .config_bindings = bindings[0..2] };
    defer s.overrides_arena.deinit();
    s.applyShortcuts();
    try std.testing.expectEqual(3, s.bindings.len);
    try std.testing.expectEqualStrings("client.tab.mark_unread", s.bindings[2].action);
    try std.testing.expectEqualStrings("ctrl+b", s.bindings[2].keys[0]);
    try std.testing.expectEqualStrings("u", s.bindings[2].keys[1]);

    s.config_bindings = &bindings;
    s.applyShortcuts();
    try std.testing.expectEqual(3, s.bindings.len);
    s.config_bindings = bindings[0..2];
    var disabled = [_]settings.Shortcut{.{ .action = @constCast("client.tab.mark_unread"), .keys = "", .args = "" }};
    settings.current.shortcuts.items = &disabled;
    s.applyShortcuts();
    try std.testing.expectEqual(2, s.bindings.len);
}

test "an unread reminder follows its window through a fresh view and ends with it" {
    var s: Server = .{ .url = &.{}, .client_label = &.{} };
    defer s.sessions.deinit(gpa);
    defer s.views.deinit(gpa);
    defer s.dropView("s");
    try s.sessions.append(gpa, .{ .id = @constCast("s"), .label = &.{} });
    const parsed = try std.json.parseFromSlice(json.Value, std.testing.allocator,
        \\[{"session_id":"s","revision":1,"windows":[{"window_id":"a"}]},
        \\ {"session_id":"s","revision":2,"windows":[{"window_id":"b"},{"window_id":"a"}]},
        \\ {"session_id":"s","revision":3,"windows":[{"window_id":"b"}]},
        \\ {"session_id":"s","revision":4,"windows":[{"window_id":"a"}]}]
    , .{});
    defer parsed.deinit();
    const changes = parsed.value.array.items;
    s.applyView(changes[0]);
    s.sessionView("s").?.window("a").?.unread = true;
    s.applyView(changes[1]);
    const v = s.sessionView("s").?;
    try std.testing.expect(v.window("a").?.unread and !v.window("b").?.unread);
    s.applyView(changes[2]);
    s.applyView(changes[3]);
    try std.testing.expect(!s.sessionView("s").?.window("a").?.unread);
}

test "a standalone client ignores events from other windows in the same session" {
    const s = try gpa.create(Server);
    s.* = .{ .url = &.{}, .client_label = &.{}, .only_window = &.{} };
    defer s.destroy();
    const parsed = try std.json.parseFromSlice(json.Value, std.testing.allocator,
        \\[{"session_id":"s","windows":[
        \\  {"window_id":"one","layers":[{"blocks":[{"block_id":"a"}]}]},
        \\  {"window_id":"two","layers":[{"blocks":[{"block_id":"b"}]}]}]},
        \\ {"block_id":"a","name":"bell"},{"block_id":"b","name":"bell"}]
    , .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    const v = (try view.parse(items[0])).?;
    try s.views.put(gpa, v.session_id, v);
    s.handleBlockEvent("s", items[1]);
    try std.testing.expect(s.blocks.count() == 0);
    s.pinWindow("s", "one");
    s.handleBlockEvent("s", items[1]);
    s.handleBlockEvent("s", items[2]);
    try std.testing.expect(s.blockInfo("a").?.attention and s.blockInfo("b") == null);
}

test "repeated prefetch leaves room for a switch and never evicts parked terminals" {
    const s = try gpa.create(Server);
    s.* = .{ .url = try gpa.dupe(u8, ""), .client_label = try gpa.dupe(u8, "") };
    defer s.destroy();
    try s.sessions.append(gpa, .{ .id = try gpa.dupe(u8, "s"), .label = try gpa.dupe(u8, "") });
    const parsed = try std.json.parseFromSlice(json.Value, std.testing.allocator,
        \\{"session_id":"s","windows":[{"window_id":"w","layers":[{}]}]}
    , .{});
    defer parsed.deinit();
    const v = (try view.parse(parsed.value)).?;
    try s.views.put(gpa, v.session_id, v);
    const a = v.arena.allocator();
    const blocks = try a.alloc(view.Block, max_parked + 1);
    for (blocks, 0..) |*b, i| b.* = .{ .id = try std.fmt.allocPrint(a, "b{d}", .{i}), .label = "", .creator = "rex.terminal", .owner = null, .flavor = "" };
    v.windows[0].layers[0].blocks = blocks;
    s.readyTerminals("s", "w");
    try std.testing.expectEqual(0, s.parked.items.len);
    s.readyTerminals("s", null);
    try std.testing.expectEqual(max_parked / 2, s.parked.items.len);
    for (0..4) |_| s.readyTerminals("s", null);
    try std.testing.expectEqual(max_parked - 1, s.parked.items.len);
    _ = s.terminal("s", "leaving") orelse return error.NoStream;
    s.parkTerminal("leaving");
    try std.testing.expect(s.streams.contains("b0"));
    // A different set of candidates must not displace the oldest parked terminal.
    std.mem.reverse(view.Block, blocks);
    s.readyTerminals("s", null);
    try std.testing.expect(s.streams.contains("b0") and !s.streams.contains(blocks[0].id));
}

test "only our create reply asks to open a session, not another client's announcement" {
    const Watch = struct {
        opened: ?[]const u8 = null,
        fn changed(ctx: *anyopaque, what: Change, id: ?[]const u8) void {
            const watch: *@This() = @ptrCast(@alignCast(ctx));
            if (what == .session_created) watch.opened = id;
        }
    };
    var watch: Watch = .{};
    var c: Control = .{ .socket = undefined, .listener = undefined, .label = undefined, .version = undefined, .token = null, .revision = control.api_revision, .socket_done = true };
    defer c.pending.deinit(gpa);
    var s: Server = .{ .url = &.{}, .client_label = &.{}, .control = &c, .observer = .{ .ctx = &watch, .changed = Watch.changed } };
    defer s.sessions.deinit(gpa);
    defer s.clearSessions();
    defer freeKeys(&s.fetching);
    const event = try std.json.parseFromSlice(json.Value, std.testing.allocator, "{\"session\":{\"session_id\":\"other\"}}", .{});
    defer event.deinit();
    Server.onEvent(&s, &c, "session_created", event.value);
    try std.testing.expect(s.hasSession("other") and watch.opened == null);

    const reply = try std.json.parseFromSlice(json.Value, std.testing.allocator, "{\"session_id\":\"ours\"}", .{});
    defer reply.deinit();
    var unused: void = {};
    Server.createdSession(&s, &unused, .{ .ok = reply.value });
    try std.testing.expectEqualStrings("ours", watch.opened.?);
}

test "refreshing an empty session list clears stale sessions" {
    var s: Server = .{ .url = &.{}, .client_label = &.{} };
    defer s.sessions.deinit(gpa);
    const parsed = try std.json.parseFromSlice(json.Value, std.testing.allocator, "{\"sessions\":[]}", .{});
    defer parsed.deinit();
    try s.sessions.append(gpa, .{ .id = try gpa.dupe(u8, "old"), .label = try gpa.dupe(u8, "gone") });
    var unused: void = {};
    Server.listed(&s, &unused, .{ .ok = parsed.value });
    try std.testing.expectEqual(@as(usize, 0), s.sessions.items.len);
}

test "an action request leaves out what isn't set" {
    const t = std.testing.allocator;
    const bare = try actionRequest(t, "s1", null, "pane.zoom", null);
    defer t.free(bare);
    try std.testing.expectEqualStrings("{\"action\":\"pane.zoom\",\"session_id\":\"s1\",\"origin\":\"palette\"}", bare);
    const full = try actionRequest(t, "s1", "b1", "pane.resize", "{\"by\":2}");
    defer t.free(full);
    try std.testing.expectEqualStrings("{\"action\":\"pane.resize\",\"session_id\":\"s1\",\"block_id\":\"b1\",\"args\":{\"by\":2},\"origin\":\"palette\"}", full);
}

test "a binding's arguments are read as JSON text" {
    var parsed = try std.json.parseFromSlice(json.Value, std.testing.allocator, "[{\"args\":{\"n\":1}},{\"args\":null},{}]", .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    const text = argsText(std.testing.allocator, items[0]).?;
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("{\"n\":1}", text);
    try std.testing.expectEqual(@as(?[]const u8, null), argsText(std.testing.allocator, items[1]));
    try std.testing.expectEqual(@as(?[]const u8, null), argsText(std.testing.allocator, items[2]));
}

test "a reported folder becomes a path" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("/usr/share/zsh", Server.folderPath(&buf, "file://host.local/usr/share/zsh").?);
    try std.testing.expectEqualStrings("/Users/me/my work", Server.folderPath(&buf, "file://h/Users/me/my%20work").?);
    try std.testing.expectEqualStrings("/tmp", Server.folderPath(&buf, "/tmp").?);
    try std.testing.expect(Server.folderPath(&buf, "file://hostonly") == null);
    try std.testing.expect(Server.folderPath(&buf, "") == null);
}
