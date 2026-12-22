//! The card that appears beside a sidebar row when the pointer rests on it, as in Rex: the
//! window's name, then its panes, shown one of four ways as Settings has it. A line for each
//! pane; the window's layout drawn small with each pane in its place; each pane's last lines
//! of output; or the panes by how lately each changed. The pointer can move onto the card,
//! and a click on a pane goes to that pane.
const std = @import("std");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const gdk = @import("gdk");
const graphene = @import("graphene");
const adw = @import("adw");
const cairo = @import("cairo");
const pango = @import("pango");
const pangocairo = @import("pangocairo");
const server_mod = @import("../rex/server.zig");
const Server = server_mod.Server;
const view = @import("../rex/view.zig");
const blockicon = @import("../icons/blockicon.zig");
const programs = @import("../icons/programs.zig");
const settings = @import("../settings/settings.zig");
const draw_util = @import("../util/draw.zig");
const popmotion = @import("popmotion.zig");

const gpa = std.heap.c_allocator;

/// How long the pointer rests on a row before its card shows, and how long the card waits
/// after the pointer leaves the row, which is the time it has to reach the card.
const delay_ms = 450;
const grace_ms = 220;
/// With a card already showing, how long the pointer rests on another row before the card
/// moves there: long enough that sweeping down the sidebar doesn't stop at every row.
const switch_ms = 70;

/// The most panes a card lists.
const max_panes = 8;

/// One card serves every row; it sits beside whichever row the pointer is on.
var card: ?*gtk.Popover = null;
var timer: c_uint = 0;
var hovered: ?*Ctx = null;
var current: ?*Ctx = null;
var slide_tick: c_uint = 0;
var slide_start: i64 = 0;
var slide_from: c_int = 0;
var destination: gdk.Rectangle = undefined;
var closing: c_uint = 0;
/// While the card fades on its way out (`popmotion.leave`).
var fading: c_uint = 0;
var over_card = false;
/// What the widgets of the card now showing point at: pane names, ids, the layout's boxes.
var shown: ?std.heap.ArenaAllocator = null;

/// Goes to a pane: its window is shown and the keyboard is put in it. The app sets this.
pub const Go = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, server: *Server, session_id: []const u8, window_id: []const u8, block_id: []const u8) void,
};
pub var go: ?Go = null;

const Ctx = struct {
    row: *gtk.ListBoxRow,
    /// The row's own name for the window, which heads the card. It lives as long as the row.
    title: *gtk.Label,
    /// The row's "•••" menu, which the card keeps out of the way of.
    menu: *gtk.MenuButton,
    server: *Server,
    session_id: []u8,
    window_id: []u8,
};

/// Makes `row` show the card for one window of a session while the pointer rests on it.
pub fn attach(row: *gtk.ListBoxRow, title: *gtk.Label, menu: *gtk.MenuButton, server: *Server, session_id: []const u8, window_id: []const u8) void {
    const ctx = gpa.create(Ctx) catch return;
    const sid = gpa.dupe(u8, session_id) catch return gpa.destroy(ctx);
    const wid = gpa.dupe(u8, window_id) catch {
        gpa.free(sid);
        return gpa.destroy(ctx);
    };
    ctx.* = .{ .row = row, .title = title, .menu = menu, .server = server, .session_id = sid, .window_id = wid };
    // The row's menu and the card never show together: opening the menu puts the card away.
    _ = gobject.Object.signals.notify.connect(menu, *Ctx, &menuToggled, ctx, .{ .detail = "active" });
    const motion = gtk.EventControllerMotion.new();
    _ = gtk.EventControllerMotion.signals.enter.connect(motion, *Ctx, &entered, ctx, .{});
    _ = gtk.EventControllerMotion.signals.leave.connect(motion, *Ctx, &left, ctx, .{});
    row.as(gtk.Widget).addController(motion.as(gtk.EventController));
    _ = gtk.Widget.signals.destroy.connect(row, *Ctx, &rowGone, ctx, .{});
    last = ctx;
}

/// Development: the row attached last, and its card shown as resting the pointer on it would.
var last: ?*Ctx = null;

/// Development: the card's widget while it is showing, for screenshots.
pub fn visibleCard() ?*gtk.Widget {
    const c = card orelse return null;
    return if (c.as(gtk.Widget).getMapped() != 0) c.as(gtk.Widget) else null;
}

pub fn showLast() void {
    if (last) |ctx| show(ctx);
}

fn nearby(from: c_int, to: c_int) bool {
    return from >= 0 and to >= 0 and @abs(to - from) <= 3;
}

test "hover card glides at most three rows in either direction" {
    try std.testing.expect(nearby(6, 3) and nearby(6, 9));
    try std.testing.expect(!nearby(6, 2) and !nearby(6, 10));
    try std.testing.expect(!nearby(-1, 0));
}

fn entered(_: *gtk.EventControllerMotion, _: f64, _: f64, ctx: *Ctx) callconv(.c) void {
    if (@import("reorder.zig").busy()) return;
    hovered = ctx;
    schedule(switch_ms);
}

/// Keep the card anchored to the viewport while rows pass under the pointer. Even kinetic
/// scrolling changes the adjustment, so only the row at rest builds a new preview.
pub fn scrolled(_: *gtk.Adjustment, _: ?*anyopaque) callconv(.c) void {
    if (hovered == null) return;
    stopSlide();
    schedule(110);
}

fn schedule(pause: c_uint) void {
    const ctx = hovered orelse return;
    cancel();
    var delay: c_uint = delay_ms;
    if (current) |from| {
        if (nearby(from.row.getIndex(), ctx.row.getIndex())) {
            stay();
            delay = pause;
        } else {
            fade();
            delay = popmotion.leave_ms + switch_ms;
        }
    }
    timer = glib.timeoutAdd(delay, &fire, null);
}

fn menuToggled(_: *gtk.MenuButton, _: *gobject.ParamSpec, ctx: *Ctx) callconv(.c) void {
    if (ctx.menu.getActive() == 0) return;
    dismiss();
}

fn left(_: *gtk.EventControllerMotion, ctx: *Ctx) callconv(.c) void {
    if (hovered != ctx) return;
    hovered = null;
    cancel();
    leaveSoon();
}

fn rowGone(_: *gtk.ListBoxRow, ctx: *Ctx) callconv(.c) void {
    if (hovered == ctx) {
        hovered = null;
        cancel();
    }
    if (last == ctx) last = null;
    if (current == ctx) dismiss();
    gpa.free(ctx.session_id);
    gpa.free(ctx.window_id);
    gpa.destroy(ctx);
}

/// Puts the card away at once, and forgets a row the pointer was resting on.
pub fn dismiss() void {
    hovered = null;
    cancel();
    stay();
    close();
}

fn close() void {
    stopSlide();
    current = null;
    over_card = false;
    if (card) |c| {
        c.popdown();
        if (c.as(gtk.Widget).getParent() != null) c.as(gtk.Widget).unparent();
    }
}

fn cancel() void {
    if (timer != 0) _ = glib.Source.remove(timer);
    timer = 0;
}

/// The pointer left the row or the card: the card goes unless the pointer reaches the other
/// of the two in time.
fn leaveSoon() void {
    if (current == null or fading != 0 or hovered != null) return;
    stay();
    closing = glib.timeoutAdd(grace_ms, &leaveFire, null);
}

fn stay() void {
    if (closing != 0) _ = glib.Source.remove(closing);
    closing = 0;
    if (fading != 0) {
        _ = glib.Source.remove(fading);
        fading = 0;
        if (card) |c| popmotion.stay(c);
    }
}

fn leaveFire(_: ?*anyopaque) callconv(.c) c_int {
    closing = 0;
    if (!over_card) fade();
    return 0;
}

fn fade() void {
    if (fading != 0) return;
    const c = card orelse return;
    stay();
    stopSlide();
    popmotion.leave(c);
    fading = glib.timeoutAdd(popmotion.leave_ms, &faded, null);
}

fn faded(_: ?*anyopaque) callconv(.c) c_int {
    fading = 0;
    close();
    return 0;
}

fn cardEntered(_: *gtk.EventControllerMotion, _: f64, _: f64, _: ?*anyopaque) callconv(.c) void {
    over_card = true;
    stay();
}

fn cardLeft(_: *gtk.EventControllerMotion, _: ?*anyopaque) callconv(.c) void {
    over_card = false;
    leaveSoon();
}

fn fire(_: ?*anyopaque) callconv(.c) c_int {
    timer = 0;
    if (hovered) |ctx| show(ctx);
    return 0;
}

/// How a pane is doing, from least to most urgent.
const Status = enum {
    unread,
    working,
    done,
    failed,
    blocked,

    fn of(info: ?*const server_mod.BlockInfo) ?Status {
        const b = info orelse return null;
        if (b.has_status) return switch (b.status) {
            .working => .working,
            .blocked => .blocked,
            .done => .done,
            .failed => .failed,
            .other => null,
        };
        return if (b.attention) .unread else null;
    }

    fn word(s: Status) [:0]const u8 {
        return switch (s) {
            .unread => "Unread",
            .working => "Working",
            .done => "Done",
            .failed => "Failed",
            .blocked => "Blocked",
        };
    }

    fn color(s: Status) u32 {
        return switch (s) {
            .unread => 0x9a9aa0,
            .working => 0x5aa9ff,
            .done => 0x4cc76a,
            .failed => 0xff5a52,
            .blocked => 0xffa424,
        };
    }
};

/// Where a click on a pane goes.
const Target = struct { server: *Server, session_id: []const u8, window_id: []const u8, block_id: []const u8 };

/// A pane as the card shows it.
const Pane = struct {
    id: []const u8,
    name: [:0]const u8,
    folder: ?[:0]const u8 = null,
    /// What it says about itself, or failing that what kind of thing it waits on.
    said: ?[:0]const u8 = null,
    status: ?Status = null,
    since: i64 = 0,
    target: *Target,
};

fn z(al: std.mem.Allocator, text: []const u8) ?[:0]const u8 {
    return al.dupeSentinel(u8, text[0..@min(text.len, 320)], 0) catch null;
}

/// The window's terminals, as many as the card lists.
fn gather(al: std.mem.Allocator, ctx: *const Ctx, w: *const view.Window) []Pane {
    var panes: std.ArrayList(Pane) = .empty;
    var buf: [320]u8 = undefined;
    for (w.layers) |l| for (l.blocks) |b| {
        if (!b.hasTerminalUI() or panes.items.len == max_panes) continue;
        const info = ctx.server.blockInfo(b.id);
        // What runs there: the title a program gave its pane, or the program's name.
        const prog: ?[]const u8 = if (info) |i| ((if (i.has_status) i.status_app else null) orelse i.program) else null;
        // A shell's own title is only its prompt's idea of one, so a shell goes by its name.
        const is_shell = if (prog) |p| @import("../terminal/termview.zig").TermView.isShell(programs.programName(p)) else true;
        const own_title: ?[]const u8 = if (is_shell) null else if (info) |i| (if (i.title) |t| (if (t.len > 0) t else null) else null) else null;
        const target = al.create(Target) catch continue;
        target.* = .{
            .server = ctx.server,
            .session_id = al.dupe(u8, ctx.session_id) catch continue,
            .window_id = al.dupe(u8, ctx.window_id) catch continue,
            .block_id = al.dupe(u8, b.id) catch continue,
        };
        const name = if (!b.isTerminal() and b.label.len > 0) b.label else programs.displayTitle(&buf, prog, null);
        var pane: Pane = .{
            .id = target.block_id,
            .name = z(al, own_title orelse name) orelse continue,
            .status = Status.of(info),
            .target = target,
        };
        if (info) |i| {
            pane.since = i.since;
            const said: ?[]const u8 = if (i.message) |m| (if (m.len > 0) m else null) else null;
            const kind: ?[]const u8 = if (!i.has_status) null else if (i.status_kind) |k| (if (std.mem.eql(u8, k, "permission")) "permission prompt" else if (k.len > 0) k else null) else null;
            if (said orelse kind) |text| pane.said = z(al, text);
            if (i.folder) |f| pane.folder = z(al, programs.shortFolder(&buf, f));
        }
        panes.append(al, pane) catch break;
    };
    return panes.items;
}

fn stopSlide() void {
    if (slide_tick != 0) card.?.as(gtk.Widget).removeTickCallback(slide_tick);
    slide_tick = 0;
}

fn slide(_: *gtk.Widget, clock: *gdk.FrameClock, _: ?*anyopaque) callconv(.c) c_int {
    const elapsed: f64 = @floatFromInt(clock.getFrameTime() - slide_start);
    const remaining = std.math.clamp(1 - elapsed / 140_000, 0, 1);
    var at = destination;
    const distance: f64 = @floatFromInt(slide_from - at.f_y);
    at.f_y += @intFromFloat(@round(distance * remaining * remaining * remaining));
    card.?.setPointingTo(&at);
    if (remaining > 0) return 1;
    slide_tick = 0;
    return 0;
}

fn show(ctx: *Ctx) void {
    if (!ctx.server.isLive()) return;
    if (ctx.menu.getActive() != 0) return;
    const v = ctx.server.sessionView(ctx.session_id) orelse return;
    const w = v.window(ctx.window_id) orelse return;
    const row = ctx.row.as(gtk.Widget);
    const anchor = row.getAncestor(gtk.ScrolledWindow.getGObjectType()) orelse return;
    var bounds: graphene.Rect = undefined;
    if (row.computeBounds(anchor, &bounds) == 0) return;
    const y: c_int = @intFromFloat(@round(bounds.f_origin.f_y));
    const height: c_int = @intFromFloat(@round(bounds.f_size.f_height));
    if (y + height <= 0 or y >= anchor.getHeight()) return dismiss();
    const c = card orelse blk: {
        const made = gtk.Popover.new();
        _ = made.as(gobject.Object).refSink();
        made.setAutohide(0);
        made.setHasArrow(0);
        made.setPosition(.right);
        // Its top lines up with the row's, as Rex's does, rather than its middle.
        made.as(gtk.Widget).setValign(.start);
        made.as(gtk.Widget).setCanFocus(0);
        made.as(gtk.Widget).addCssClass("hover-card");
        popmotion.attach(made);
        // The pointer may go from the row onto the card, which stays while it is on either.
        const motion = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.enter.connect(motion, ?*anyopaque, &cardEntered, null, .{});
        _ = gtk.EventControllerMotion.signals.leave.connect(motion, ?*anyopaque, &cardLeft, null, .{});
        made.as(gtk.Widget).addController(motion.as(gtk.EventController));
        card = made;
        break :blk made;
    };
    const cw = c.as(gtk.Widget);
    if (cw.getParent() == null) cw.setParent(anchor);
    stay();
    stopSlide();
    destination = .{
        .f_x = @intFromFloat(@round(bounds.f_origin.f_x)),
        .f_y = @max(0, y),
        .f_width = @intFromFloat(@round(bounds.f_size.f_width)),
        .f_height = height,
    };
    var origin: gdk.Rectangle = undefined;
    if (cw.getMapped() != 0 and c.getPointingTo(&origin) != 0 and origin.f_y != destination.f_y and adw.getEnableAnimations(cw) != 0) {
        slide_from = origin.f_y;
        slide_start = glib.getMonotonicTime();
        slide_tick = cw.addTickCallback(&slide, null, null);
    } else c.setPointingTo(&destination);
    if (current == ctx and cw.getMapped() != 0) return;
    current = ctx;
    over_card = false;

    // The new card's own things, kept until the next card takes its place.
    var arena = std.heap.ArenaAllocator.init(gpa);
    const al = arena.allocator();
    const panes = gather(al, ctx, w);
    const box = gtk.Box.new(.vertical, 4);
    box.append(heading(ctx.title.getText(), panes.len));
    switch (settings.current.hover_card) {
        .list => list(box, ctx, panes),
        .map => if (!map(al, box, w, panes)) list(box, ctx, panes),
        .peek => peek(al, box, ctx, panes),
        .timeline => timeline(al, box, ctx, panes),
    }
    c.setChild(box.as(gtk.Widget));
    if (shown) |*old| old.deinit();
    shown = arena;
    if (cw.getMapped() == 0) c.popup();
}

/// How wide the card's text may run before it is cut short, in characters.
const max_chars = 44;

fn label(text: [:0]const u8, class: [:0]const u8, chars: c_int) *gtk.Label {
    const l = gtk.Label.new(text.ptr);
    l.setXalign(0);
    l.setEllipsize(.end);
    l.setMaxWidthChars(chars);
    l.as(gtk.Widget).addCssClass(class.ptr);
    return l;
}

/// The window's name, with how many panes it has at the end of the line.
fn heading(title: [*:0]const u8, count: usize) *gtk.Widget {
    const line = gtk.Box.new(.horizontal, 10);
    line.as(gtk.Widget).addCssClass("hover-heading");
    const name = label(std.mem.span(title), "hover-title", max_chars - 10);
    name.as(gtk.Widget).setHexpand(1);
    line.append(name.as(gtk.Widget));
    var buf: [24]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{d} {s}", .{ count, if (count == 1) "pane" else "panes" }, 0) catch "";
    line.append(label(text, "hover-count", 10).as(gtk.Widget));
    return line.as(gtk.Widget);
}

/// A pane's part of the card, which goes to the pane when clicked.
fn paneButton(pane: *const Pane, child: *gtk.Widget) *gtk.Widget {
    const b = gtk.Button.new();
    b.setChild(child);
    const w = b.as(gtk.Widget);
    w.setFocusOnClick(0);
    w.setCanFocus(0);
    w.addCssClass("flat");
    w.addCssClass("hover-pane");
    _ = gtk.Button.signals.clicked.connect(b, *Target, &clicked, pane.target, .{});
    return w;
}

fn clicked(_: *gtk.Button, t: *Target) callconv(.c) void {
    activate(t);
}

fn activate(t: *const Target) void {
    const g = go orelse return;
    // Its own copies, since the card's are freed with the card.
    var ids: [3][256]u8 = undefined;
    const parts = [_][]const u8{ t.session_id, t.window_id, t.block_id };
    var held: [3][]const u8 = undefined;
    for (parts, &ids, &held) |p, *buf, *h| {
        if (p.len > buf.len) return;
        @memcpy(buf[0..p.len], p);
        h.* = buf[0..p.len];
    }
    const server = t.server;
    dismiss();
    g.f(g.ctx, server, held[0], held[1], held[2]);
}

fn tile(ctx: *const Ctx, pane: *const Pane) *gtk.Widget {
    const icon = blockicon.create(ctx.server, pane.id, 16);
    icon.setValign(.center);
    return icon;
}

/// How a pane is doing, as a colored dot and a word; nothing for a pane that says nothing.
fn statusLabel(pane: *const Pane) ?*gtk.Widget {
    const s = pane.status orelse return null;
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "● {s}", .{s.word()}, 0) catch return null;
    const l = gtk.Label.new(text.ptr);
    l.as(gtk.Widget).addCssClass("hover-status");
    l.as(gtk.Widget).addCssClass(@tagName(s));
    l.as(gtk.Widget).setValign(.center);
    return l.as(gtk.Widget);
}

/// One line for each pane: what runs there, where, and how it is doing.
fn list(box: *gtk.Box, ctx: *const Ctx, panes: []const Pane) void {
    for (panes) |*pane| {
        const line = gtk.Box.new(.horizontal, 8);
        line.append(tile(ctx, pane));
        line.append(label(pane.name, "hover-name", 24).as(gtk.Widget));
        const where = label(pane.folder orelse "", "hover-dim", 22);
        where.as(gtk.Widget).setHexpand(1);
        line.append(where.as(gtk.Widget));
        if (statusLabel(pane)) |s| line.append(s);
        box.append(paneButton(pane, line.as(gtk.Widget)));
    }
}

/// Each pane with the last lines on its screen under it, for the panes Renux has open: a
/// terminal that was never shown here has no screen to read, and says what it is doing
/// instead.
fn peek(al: std.mem.Allocator, box: *gtk.Box, ctx: *const Ctx, panes: []const Pane) void {
    for (panes) |*pane| {
        const part = gtk.Box.new(.vertical, 4);
        const line = gtk.Box.new(.horizontal, 8);
        line.append(tile(ctx, pane));
        const name = label(pane.name, "hover-name", 30);
        name.as(gtk.Widget).setHexpand(1);
        line.append(name.as(gtk.Widget));
        if (statusLabel(pane)) |s| line.append(s);
        part.append(line.as(gtk.Widget));
        const screen: ?[:0]const u8 = read: {
            const st = ctx.server.streams.get(pane.id) orelse break :read null;
            const term = st.term orelse break :read null;
            if (st.cols == 0 or st.rows == 0) break :read null;
            const lines = term.tailLines(al, 2, st.cols, st.rows);
            if (lines.len == 0) break :read null;
            break :read std.mem.joinZ(al, "\n", lines) catch null;
        };
        if (screen) |text| {
            const l = gtk.Label.new(text.ptr);
            l.setXalign(0);
            l.setEllipsize(.end);
            l.setMaxWidthChars(max_chars);
            l.setLines(2);
            l.as(gtk.Widget).addCssClass("hover-screen");
            part.append(l.as(gtk.Widget));
        } else if (pane.said orelse pane.folder) |text| {
            part.append(label(text, "hover-dim", max_chars).as(gtk.Widget));
        }
        box.append(paneButton(pane, part.as(gtk.Widget)));
    }
}

/// The panes by how lately each changed what it is doing, with how long ago that was, down a
/// line that joins them. Panes that never said anything come last, in their own order.
fn timeline(al: std.mem.Allocator, box: *gtk.Box, ctx: *const Ctx, panes: []const Pane) void {
    const order = al.dupe(Pane, panes) catch return;
    std.mem.sort(Pane, order, {}, struct {
        fn later(_: void, a: Pane, b: Pane) bool {
            const at = if (a.status != null) a.since else 0;
            const bt = if (b.status != null) b.since else 0;
            return at > bt;
        }
    }.later);
    const rows = gtk.Box.new(.vertical, 0);
    for (order, 0..) |*pane, i| {
        const line = gtk.Box.new(.horizontal, 8);
        const rail = al.create(Rail) catch return;
        rail.* = .{ .color = if (pane.status) |s| s.color() else null, .first = i == 0, .last = i + 1 == order.len };
        const mark = gtk.DrawingArea.new();
        mark.setContentWidth(12);
        mark.setDrawFunc(&Rail.draw, rail, null);
        line.append(mark.as(gtk.Widget));
        const text = gtk.Box.new(.vertical, 1);
        text.as(gtk.Widget).addCssClass("hover-step");
        text.as(gtk.Widget).setHexpand(1);
        const top = gtk.Box.new(.horizontal, 8);
        top.append(tile(ctx, pane));
        const name = label(pane.name, "hover-name", 28);
        name.as(gtk.Widget).setHexpand(1);
        top.append(name.as(gtk.Widget));
        var tbuf: [32]u8 = undefined;
        if (pane.status != null) top.append(label(@import("board.zig").ago(&tbuf, pane.since), "hover-count", 8).as(gtk.Widget));
        text.append(top.as(gtk.Widget));
        if (pane.status) |s| {
            const word = label(s.word(), "hover-status", 12);
            word.as(gtk.Widget).addCssClass(@tagName(s));
            text.append(word.as(gtk.Widget));
        }
        if (pane.said orelse pane.folder) |said| text.append(label(said, "hover-dim", max_chars - 6).as(gtk.Widget));
        line.append(text.as(gtk.Widget));
        const button = paneButton(pane, line.as(gtk.Widget));
        button.addCssClass("timeline");
        rows.append(button);
    }
    box.append(rows.as(gtk.Widget));
}

/// A pane's mark on the timeline's line: a dot in its status's color, and the line through it.
const Rail = struct {
    color: ?u32,
    first: bool,
    last: bool,

    fn draw(area: *gtk.DrawingArea, cr: *cairo.Context, wi: c_int, hi: c_int, data: ?*anyopaque) callconv(.c) void {
        const r: *const Rail = @ptrCast(@alignCast(data.?));
        const x: f64 = @as(f64, @floatFromInt(wi)) / 2;
        const h: f64 = @floatFromInt(hi);
        const at: f64 = 14;
        var ink: gdk.RGBA = undefined;
        area.as(gtk.Widget).getColor(&ink);
        cr.setSourceRgba(ink.f_red, ink.f_green, ink.f_blue, 0.18);
        cr.setLineWidth(1.5);
        cr.moveTo(x, if (r.first) at else 0);
        cr.lineTo(x, if (r.last) at else h);
        cr.stroke();
        if (r.color) |c| draw_util.setColor(cr, c) else cr.setSourceRgba(ink.f_red, ink.f_green, ink.f_blue, 0.4);
        cr.arc(x, at, 3.5, 0, 2 * std.math.pi);
        cr.fill();
    }
};

/// The window drawn small: each tiled pane a box where it lies, floating ones over them, with
/// the pane's program, name and status in its box, and under the drawing a line about the
/// pane that most needs a look. False when the window has no layout to draw.
fn map(al: std.mem.Allocator, box: *gtk.Box, w: *const view.Window, panes: []const Pane) bool {
    const m = al.create(Map) catch return false;
    m.* = .{ .panes = panes };
    var boxes: std.ArrayList(Map.Box) = .empty;
    for (w.layers) |l| {
        if (l.minimized) continue;
        if (!l.floating) {
            if (l.layout) |root| Map.leaves(al, root, panes, &boxes);
        } else if (l.blocks.len > 0) if (Map.indexOf(panes, l.blocks[0].id)) |i| {
            boxes.append(al, .{ .rect = l.bounds, .pane = i, .floating = true }) catch {};
        };
    }
    if (boxes.items.len == 0) return false;
    m.boxes = boxes.items;
    const area = gtk.DrawingArea.new();
    m.area = area;
    area.setContentWidth(Map.width);
    area.setContentHeight(Map.height);
    area.as(gtk.Widget).addCssClass("hover-map");
    area.as(gtk.Widget).setCursorFromName("pointer");
    area.setDrawFunc(&Map.draw, m, null);
    const click = gtk.GestureClick.new();
    _ = gtk.GestureClick.signals.released.connect(click, *Map, &Map.released, m, .{});
    area.as(gtk.Widget).addController(click.as(gtk.EventController));
    const motion = gtk.EventControllerMotion.new();
    _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Map, &Map.moved, m, .{});
    _ = gtk.EventControllerMotion.signals.leave.connect(motion, *Map, &Map.out, m, .{});
    area.as(gtk.Widget).addController(motion.as(gtk.EventController));
    box.append(area.as(gtk.Widget));

    // The pane that most needs a look, in a sentence.
    var urgent: ?*const Pane = null;
    for (panes) |*p| if (p.status) |s| {
        if (urgent == null or @backingInt(s) > @backingInt(urgent.?.status.?)) urgent = p;
    };
    if (urgent) |p| {
        var buf: [400]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "{s} {s}{s}{s}", .{ p.name, switch (p.status.?) {
            .blocked => "needs you",
            .failed => "failed",
            .working => "is working",
            .done => "is done",
            .unread => "has something new",
        }, if (p.said != null) ": " else "", p.said orelse "" }, 0) catch return true;
        const line = label(text, "hover-dim", max_chars);
        line.as(gtk.Widget).addCssClass("hover-note");
        box.append(line.as(gtk.Widget));
    }
    return true;
}

const Map = struct {
    panes: []const Pane,
    boxes: []const Box = &.{},
    area: ?*gtk.DrawingArea = null,
    /// The box the pointer is over.
    over: ?usize = null,

    const width = 312;
    const height = 176;

    const Box = struct { rect: view.Rect, pane: usize, floating: bool = false };

    fn indexOf(panes: []const Pane, id: []const u8) ?usize {
        for (panes, 0..) |p, i| if (std.mem.eql(u8, p.id, id)) return i;
        return null;
    }

    fn leaves(al: std.mem.Allocator, n: *const view.Node, panes: []const Pane, into: *std.ArrayList(Box)) void {
        switch (n.*) {
            .leaf => |l| if (indexOf(panes, l.block_id)) |i| into.append(al, .{ .rect = l.rect, .pane = i }) catch {},
            .split => |s| {
                leaves(al, s.before, panes, into);
                leaves(al, s.after, panes, into);
            },
        }
    }

    /// A box's place in the drawing, with a little air around it.
    fn place(b: Box) [4]f64 {
        const gap: f64 = 2;
        return .{
            view.clampWithin(b.rect.x, 0, 1) * width + gap,
            view.clampWithin(b.rect.y, 0, 1) * height + gap,
            @max(8, @min(b.rect.w, 1) * width - 2 * gap),
            @max(8, @min(b.rect.h, 1) * height - 2 * gap),
        };
    }

    /// The box at a point, the ones drawn last first: floating panes lie over tiled ones.
    fn at(m: *const Map, x: f64, y: f64) ?usize {
        var i = m.boxes.len;
        while (i > 0) {
            i -= 1;
            const p = place(m.boxes[i]);
            if (x >= p[0] and x < p[0] + p[2] and y >= p[1] and y < p[1] + p[3]) return i;
        }
        return null;
    }

    fn released(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, m: *Map) callconv(.c) void {
        const i = m.at(x, y) orelse return;
        activate(m.panes[m.boxes[i].pane].target);
    }

    fn moved(_: *gtk.EventControllerMotion, x: f64, y: f64, m: *Map) callconv(.c) void {
        const now = m.at(x, y);
        if (now == m.over) return;
        m.over = now;
        if (m.area) |a| a.as(gtk.Widget).queueDraw();
    }

    fn out(_: *gtk.EventControllerMotion, m: *Map) callconv(.c) void {
        if (m.over == null) return;
        m.over = null;
        if (m.area) |a| a.as(gtk.Widget).queueDraw();
    }

    fn draw(area: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
        const m: *const Map = @ptrCast(@alignCast(data.?));
        const widget = area.as(gtk.Widget);
        var ink: gdk.RGBA = undefined;
        widget.getColor(&ink);
        const ink_rgb = draw_util.rgb(ink);
        const dark = ink.f_red + ink.f_green + ink.f_blue > 1.5;
        const neutral: u32 = if (dark) 0x3a3a3c else 0xdedee2;
        const style = programs.Style.chosen();
        for (m.boxes, 0..) |b, i| {
            const pane = &m.panes[b.pane];
            const p = place(b);
            // A floating pane hides what is under it.
            if (b.floating) {
                cr.setSourceRgba(if (dark) 0.13 else 0.96, if (dark) 0.13 else 0.96, if (dark) 0.14 else 0.97, 1);
                draw_util.roundRect(cr, p[0], p[1], p[2], p[3], 6);
                cr.fill();
            }
            cr.setSourceRgba(ink.f_red, ink.f_green, ink.f_blue, if (m.over == i) 0.13 else 0.06);
            draw_util.roundRect(cr, p[0], p[1], p[2], p[3], 6);
            cr.fill();
            if (pane.status) |s| draw_util.setColor(cr, s.color()) else cr.setSourceRgba(ink.f_red, ink.f_green, ink.f_blue, 0.16);
            cr.setLineWidth(if (pane.status != null) 1.4 else 1);
            draw_util.roundRect(cr, p[0] + 0.5, p[1] + 0.5, p[2] - 1, p[3] - 1, 5.5);
            cr.stroke();

            // Its program, then as much of its name, status and message as the box has room for.
            const size: f64 = 14;
            const tile_w = if (style.tiles) @round(size * style.aspect) else size;
            if (p[2] < tile_w + 10 or p[3] < size + 10) continue;
            cr.save();
            draw_util.roundRect(cr, p[0], p[1], p[2], p[3], 6);
            cr.clip();
            defer cr.restore();
            // An open map can outlive the custom icon it showed before a folder reload.
            const server = pane.target.server;
            const info = if (settings.current.brand_icons and server.isLive()) server.blockInfo(pane.id) else null;
            const icon = if (info) |block| programs.iconFor(if (block.has_status) block.status_app else null, block.program) else null;
            if (style.tiles) {
                programs.drawTileWide(cr, icon, p[0] + 7, p[1] + 7, tile_w, size, dark, neutral, ink_rgb);
            } else programs.drawGlyph(cr, icon, p[0] + 7, p[1] + 7, size, ink_rgb);
            const room = p[2] - tile_w - 20;
            if (room > 24) text(cr, widget, pane.name, p[0] + tile_w + 13, p[1] + 5, room, ink, 0.95, false, null);
            var y = p[1] + size + 12;
            if (pane.status) |s| if (y + 14 < p[1] + p[3] and p[2] > 40) {
                text(cr, widget, s.word(), p[0] + 7, y, p[2] - 14, ink, 1, true, s.color());
                y += 15;
            };
            if (pane.said orelse pane.folder) |said| if (y + 14 < p[1] + p[3] and p[2] > 60) {
                text(cr, widget, said, p[0] + 7, y, p[2] - 14, ink, 0.6, false, null);
            };
        }
    }

    /// One line of small text at (x, y), cut short at `room` wide.
    fn text(cr: *cairo.Context, widget: *gtk.Widget, words: [:0]const u8, x: f64, y: f64, room: f64, ink: gdk.RGBA, alpha: f64, bold: bool, color: ?u32) void {
        const layout = widget.createPangoLayout(null);
        defer layout.as(gobject.Object).unref();
        const escaped = glib.markupEscapeText(words.ptr, @intCast(words.len));
        defer glib.free(escaped);
        var buf: [900]u8 = undefined;
        const markup = std.fmt.bufPrintSentinel(&buf, "<span size='smaller'{s}>{s}</span>", .{ if (bold) " weight='600'" else "", std.mem.span(escaped) }, 0) catch return;
        layout.setMarkup(markup.ptr, -1);
        layout.setWidth(@intFromFloat(room * pango.SCALE));
        layout.setEllipsize(.end);
        if (color) |c| draw_util.setColor(cr, c) else cr.setSourceRgba(ink.f_red, ink.f_green, ink.f_blue, alpha);
        cr.moveTo(x, y);
        pangocairo.showLayout(cr, layout);
    }
};

test "the most urgent status comes last" {
    try std.testing.expect(@backingInt(Status.blocked) > @backingInt(Status.failed));
    try std.testing.expect(@backingInt(Status.failed) > @backingInt(Status.done));
    try std.testing.expect(@backingInt(Status.done) > @backingInt(Status.working));
    try std.testing.expect(Status.of(null) == null);
    try std.testing.expectEqualStrings("Blocked", Status.blocked.word());
}
