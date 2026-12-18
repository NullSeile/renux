//! The agent board: each agent has a card or a row under its parent. Rex reports its status:
//! Idle, Running, Attention (it needs you, or it failed) and Done (it finished and its pane
//! hasn't been looked at since; after that it is Idle).
//! Cards move between columns as programs change state, and a click on one goes to its pane.
const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const glib = @import("glib");
const gdk = @import("gdk");
const gio = @import("gio");
const github = @import("../rex/agent_pull.zig");
const graphene = @import("graphene");
const wayland = @import("../platform/wayland.zig");
const app_mod = @import("../app/app.zig");
const settings = @import("../settings/settings.zig");
const lineage = @import("../rex/lineage.zig");
const board_git = @import("board_git.zig");
const rex = @import("../rex/server.zig");
const blockicon = @import("../icons/blockicon.zig");
const icons = @import("../icons/icons.zig");
const programs = @import("../icons/programs.zig");
const art = @import("../settings/settings_art.zig");
const App = app_mod.App;
const keys = @import("../terminal/keys.zig");

const gpa = std.heap.c_allocator;

const Column = enum(usize) { idle, running, attention, done };
const column_names = [_][:0]const u8{ "Idle", "Running", "Attention", "Done" };
const column_empty = [_][:0]const u8{ "No idle agents", "Nothing is running", "Nothing needs you", "Nothing has finished" };

fn columnFor(info: *const rex.BlockInfo) Column {
    if (!info.has_status) return .idle;
    return switch (info.status) {
        .working => .running,
        .blocked, .failed => .attention,
        // A finished pane is idle once the person has seen it.
        .done => if (info.attention) .done else .idle,
        .other => .idle,
    };
}

test "seen completions and stale statuses count as idle, not active work" {
    var info: rex.BlockInfo = .{ .has_status = true, .status = .done, .attention = true };
    try std.testing.expectEqual(Column.done, columnFor(&info));
    info.attention = false;
    try std.testing.expectEqual(Column.idle, columnFor(&info));
    info.status = .blocked;
    try std.testing.expectEqual(Column.attention, columnFor(&info));
    info.has_status = false;
    try std.testing.expectEqual(Column.idle, columnFor(&info));
}

fn attentionLabel(status: rex.StatusKind, kind: ?[]const u8, reasons: bool) ?[:0]const u8 {
    if (status == .failed) return "Failed";
    if (!reasons or status != .blocked) return null;
    const k = kind orelse return "Blocked";
    if (std.mem.eql(u8, k, "question")) return "Question";
    if (std.mem.eql(u8, k, "permission")) return "Permission";
    if (std.mem.eql(u8, k, "auth")) return "Sign-in";
    return "Blocked";
}

test "attention labels use only the current Rex status and reported kind" {
    try std.testing.expectEqualStrings("Question", attentionLabel(.blocked, "question", true).?);
    try std.testing.expectEqualStrings("Permission", attentionLabel(.blocked, "permission", true).?);
    try std.testing.expectEqualStrings("Sign-in", attentionLabel(.blocked, "auth", true).?);
    try std.testing.expectEqualStrings("Blocked", attentionLabel(.blocked, "other", true).?);
    try std.testing.expectEqualStrings("Failed", attentionLabel(.failed, null, false).?);
    try std.testing.expect(attentionLabel(.working, "auth", true) == null);
    try std.testing.expect(attentionLabel(.blocked, "permission", false) == null);
}

const Card = struct {
    board: *Board,
    host: *app_mod.Host,
    session_id: [:0]u8,
    window_id: [:0]u8,
    block_id: [:0]u8,
    widget: *gtk.Widget,
    button: *gtk.Button,
    source: *gtk.Label,
    icon_slot: *gtk.Box,
    title: *gtk.Label,
    chip: *gtk.Label,
    message: *gtk.Label,
    where: *gtk.Label,
    pr: *gtk.LinkButton,
    pr_label: *gtk.Label,
    folder: ?*board_git.Folder = null,
    changes: *gtk.Box,
    files: *gtk.Label,
    added: *gtk.Label,
    removed: *gtk.Label,
    since: *gtk.Label,
    progress: *gtk.ProgressBar,
    column: ?Column = null,
    // Rebuilt from live cards on every pass. Attention children keep their own card,
    // with a reference to their parent but no containing group.
    parent: ?*Card = null,
    leader: ?*Card = null,
    members: std.ArrayList(*Card) = .empty,
    needs: usize = 0,
    depth: u8 = 0,
    folded: bool = false,
    group: ?Group = null,
    row: ?ChildRow = null,
    /// Set when the card changed column in the last pass, for it to arrive with a small move.
    moved: bool = false,
    /// When its status last changed, to put the latest first.
    since_us: i64 = 0,
    /// Where its host and its session come in the sidebar's order, and the session's name.
    host_rank: usize = 0,
    session_rank: usize = 0,
    session_label: [96]u8 = undefined,
    session_label_len: usize = 0,
    /// What the icon was drawn for, so it is only made again when that changes.
    icon_key: u64 = 0,
    seen: bool = true,

    fn repo(c: *const Card) ?board_git.Repo {
        return if (c.folder) |f| f.repo else null;
    }

    fn resetGroup(c: *Card, parent: ?*Card) void {
        c.parent = parent;
        c.leader = null;
        c.members.clearRetainingCapacity();
        c.needs = 0;
    }

    fn visibleColumn(c: *const Card) ?Column {
        return if (c.leader) |root| root.column else c.column;
    }

    fn focusTarget(c: *const Card) *gtk.Widget {
        const button = if (c.row) |row| row.button else c.button;
        return button.as(gtk.Widget);
    }

    fn shortTitle(c: *const Card) []const u8 {
        return conciseTitle(std.mem.span(c.title.getText()), std.mem.span(c.message.getText()));
    }

    fn free(c: *Card) void {
        if (c.row) |row| row.free();
        c.members.deinit(gpa);
        c.widget.as(gobject.Object).unref();
        gpa.free(c.session_id);
        gpa.free(c.window_id);
        gpa.free(c.block_id);
        gpa.destroy(c);
    }
};

// Some agents send both “feed - internal” as a title and “feed” as the message.
// Keep the full title on hover. Never interpret arbitrary progress text as a name.
fn conciseTitle(title: []const u8, message: []const u8) []const u8 {
    if (message.len > 0 and std.mem.startsWith(u8, title, message) and
        std.mem.startsWith(u8, title[message.len..], " - ")) return message;
    return title;
}

/// One disclosure per top-level agent. Its fold is local to the board, so inspecting a
/// team here doesn't rearrange the sidebar or change which windows are visible there.
const Group = struct {
    box: *gtk.Widget,
    fold: *gtk.Button,
    down: *gtk.Widget,
    right: *gtk.Widget,
    count: *gtk.Label,
    detail: *gtk.Label,
    attention: *gtk.Label,
    reveal: *gtk.Revealer,
    list: *gtk.Box,

    fn create(root: *Card) Group {
        const box = gtk.Box.new(.vertical, 0);
        box.as(gtk.Widget).addCssClass("board-group");
        const fold = gtk.Button.new();
        fold.as(gtk.Widget).addCssClass("flat");
        fold.as(gtk.Widget).addCssClass("board-fold");
        fold.as(gtk.Widget).setFocusable(0);
        const line = gtk.Box.new(.horizontal, 6);
        const down = icons.image(.down, 14);
        const right = icons.image(.right, 14);
        line.append(down);
        line.append(right);
        const count = gtk.Label.new("");
        const detail = gtk.Label.new("");
        detail.setXalign(1);
        detail.as(gtk.Widget).setHexpand(1);
        detail.as(gtk.Widget).addCssClass("board-card-meta");
        const attention = gtk.Label.new("");
        attention.as(gtk.Widget).addCssClass("agent-status");
        attention.as(gtk.Widget).addCssClass("blocked");
        for ([_]*gtk.Label{ count, detail, attention }) |label| {
            label.setEllipsize(.end);
            line.append(label.as(gtk.Widget));
        }
        fold.setChild(line.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(fold, *Card, &Board.foldClicked, root, .{});
        box.append(fold.as(gtk.Widget));
        const reveal = gtk.Revealer.new();
        reveal.setTransitionType(.slide_down);
        reveal.setTransitionDuration(@intFromFloat(App.fold_ms));
        const list = gtk.Box.new(.vertical, 0);
        reveal.setChild(list.as(gtk.Widget));
        box.append(reveal.as(gtk.Widget));
        @as(*gtk.Box, @ptrCast(root.widget)).append(box.as(gtk.Widget));
        return .{ .box = box.as(gtk.Widget), .fold = fold, .down = down, .right = right, .count = count, .detail = detail, .attention = attention, .reveal = reveal, .list = list };
    }

    fn header(g: *const Group, root: *Card) void {
        const rows = root.members.items;
        const total = rows.len + root.needs;
        const can_fold = rows.len > 0;
        g.down.setVisible(@intFromBool(can_fold and !root.folded));
        g.right.setVisible(@intFromBool(can_fold and root.folded));
        g.fold.as(gtk.Widget).setCanTarget(@intFromBool(can_fold));
        g.fold.as(gtk.Widget).setTooltipText(if (!can_fold) null else if (root.folded) "Expand subagents (z)" else "Collapse subagents (z)");
        g.reveal.setRevealChild(@intFromBool(can_fold and !root.folded));
        g.list.as(gtk.Widget).setCanTarget(@intFromBool(!root.folded));
        var buf: [128]u8 = undefined;
        Board.setLabel(g.count, std.fmt.bufPrintSentinel(&buf, "{d} {s}", .{ total, if (total == 1) "subagent" else "subagents" }, 0) catch "");
        g.attention.as(gtk.Widget).setVisible(@intFromBool(root.needs > 0));
        if (root.needs > 0) Board.setLabel(g.attention, std.fmt.bufPrintSentinel(&buf, "{d} {s}", .{ root.needs, if (root.needs == 1) "needs you" else "need you" }, 0) catch "");
        var shared = if (can_fold) std.mem.span(rows[0].where.getText()) else "";
        var running: usize = 0;
        var done: usize = 0;
        for (rows) |c| {
            if (!std.mem.eql(u8, shared, std.mem.span(c.where.getText()))) shared = "";
            if (c.column == .running) running += 1;
            if (c.column == .done) done += 1;
        }
        if (root.folded and can_fold) {
            const text = if (running > 0) "running" else if (done > 0) "done" else "idle";
            const n = if (running > 0) running else if (done > 0) done else rows.len;
            Board.setLabel(g.detail, std.fmt.bufPrintSentinel(&buf, "{d} {s}", .{ n, text }, 0) catch "");
        } else Board.setLabel(g.detail, if (std.mem.eql(u8, shared, std.mem.span(root.where.getText()))) "" else shared);
    }

    fn update(g: *const Group, root: *Card) void {
        g.header(root);
        if (std.mem.eql(u8, root.shortTitle(), std.mem.span(root.message.getText()))) root.message.as(gtk.Widget).setVisible(0);
        const rows = root.members.items;
        var previous: ?*gtk.Widget = null;
        for (rows, 0..) |c, i| {
            const branch = App.treeBranch(rows[i + 1 ..], c.depth);
            if (c.row) |row| if (!std.meta.eql(row.branch, branch)) {
                row.free();
                c.row = null;
            };
            if (c.row == null) c.row = ChildRow.create(c, branch);
            const row = &c.row.?;
            row.update(c);
            const w = row.button.as(gtk.Widget);
            if (w.getParent() != g.list.as(gtk.Widget)) {
                row.detach();
                g.list.insertChildAfter(w, previous);
            } else if (w.getPrevSibling() != previous) g.list.reorderChildAfter(w, previous);
            previous = w;
        }
    }
};

const ChildRow = struct {
    branch: App.TreeBranch,
    button: *gtk.Button,
    mark: *gtk.Label,
    name: *gtk.Label,
    since: *gtk.Label,

    fn create(c: *Card, branch: App.TreeBranch) ChildRow {
        const button = gtk.Button.new();
        // A parent may close first. The child keeps its row until the next layout.
        _ = button.as(gobject.Object).refSink();
        button.as(gtk.Widget).addCssClass("flat");
        button.as(gtk.Widget).addCssClass("board-child");
        const line = gtk.Box.new(.horizontal, 6);
        const mark = gtk.Label.new("");
        mark.as(gtk.Widget).addCssClass("board-child-mark");
        mark.as(gtk.Widget).setSizeRequest(12, -1);
        line.append(mark.as(gtk.Widget));
        const name = gtk.Label.new("");
        name.setEllipsize(.end);
        name.setXalign(0);
        name.as(gtk.Widget).setHexpand(1);
        line.append(name.as(gtk.Widget));
        const since = gtk.Label.new("");
        since.as(gtk.Widget).addCssClass("board-card-meta");
        line.append(since.as(gtk.Widget));
        button.setChild(App.withTree(branch, line));
        _ = gtk.Button.signals.clicked.connect(button, *Card, &Board.cardClicked, c, .{});
        return .{ .branch = branch, .button = button, .mark = mark, .name = name, .since = since };
    }

    fn detach(row: ChildRow) void {
        const w = row.button.as(gtk.Widget);
        const old = w.getParent() orelse return;
        // Clear focus before unparenting, or GTK leaves the old group's focus ring on.
        if (w.getRoot()) |root| if (root.getFocus() == w) root.setFocus(null);
        @as(*gtk.Box, @ptrCast(old)).remove(w);
    }

    fn free(row: ChildRow) void {
        row.detach();
        row.button.as(gobject.Object).unref();
    }

    fn update(row: *const ChildRow, c: *Card) void {
        const w = row.button.as(gtk.Widget);
        if (c.column == .done) w.addCssClass("done") else w.removeCssClass("done");
        if (c.column == .running) w.addCssClass("running") else w.removeCssClass("running");
        Board.setLabel(row.mark, if (c.column == .done) "✓" else "●");
        var buf: [8192]u8 = undefined;
        Board.setLabel(row.name, zt(&buf, c.shortTitle()));
        Board.setLabel(row.since, std.mem.span(c.since.getText()));
        // Never scrape terminal output. The full title, status and Git labels already
        // belong to the normal card and respect the same Developer switches.
        var tip = std.Io.Writer.fixed(&buf);
        tip.print("{s} · {s}", .{ c.title.getText(), column_names[@backingInt(c.column.?)] }) catch return;
        const message = std.mem.span(c.message.getText());
        if (message.len > 0 and !std.mem.eql(u8, message, c.shortTitle())) tip.print("\n{s}", .{message}) catch return;
        if (c.progress.as(gtk.Widget).getVisible() != 0) tip.print(" · {d:.0}%", .{c.progress.getFraction() * 100}) catch return;
        tip.print("\n{s}", .{c.where.getText()}) catch return;
        if (c.pr.as(gtk.Widget).getVisible() != 0) tip.print(" · {s}", .{c.pr_label.getText()}) catch return;
        if (c.changes.as(gtk.Widget).getVisible() != 0) tip.print("\n{s}  {s}  {s}", .{ c.files.getText(), c.added.getText(), c.removed.getText() }) catch return;
        tip.writeByte(0) catch return;
        w.setTooltipText(@ptrCast(&buf));
    }
};

pub const Board = struct {
    app: *app_mod.App,
    revealer: *gtk.Revealer,
    lists: [4]*gtk.Box = undefined,
    counts: [4]*gtk.Label = undefined,
    /// The first visible column: Idle, or Running when Idle is hidden.
    first: usize = 0,
    columns: *gtk.Widget = undefined,
    column_cards: [4]*gtk.Widget = undefined,
    /// The line shown on a divider under the pointer or being dragged, and which divider.
    line: *gtk.Widget = undefined,
    line_at: usize = 0,
    /// The divider being dragged, and where its column edge was when the drag began.
    resizing: ?usize = null,
    drag_from: f64 = 0,
    /// Where each column was last put, left edge and width, for the dividers between them.
    placed: [4][2]f64 = @splat(.{ 0, 0 }),
    empties: [4]*gtk.Label = undefined,
    /// What each column's list holds now, as a hash of its rows in order, so a list is only
    /// laid out again when its rows or their order change.
    laid_out: [4]u64 = .{ 0, 0, 0, 0 },
    cards: std.ArrayList(*Card) = .empty,
    git: board_git.Cache = .{},
    /// The whole board, which holds the keyboard itself when there is no card to hold it.
    page: *gtk.Widget = undefined,
    /// The card the keyboard is on, moved with h, j, k and l.
    cursor: ?*Card = null,
    take_idle: c_uint = 0,
    refresh_source: c_uint = 0,
    clock: c_uint = 0,

    pub fn create(a: *app_mod.App) *Board {
        const b = gpa.create(Board) catch @panic("out of memory");
        b.* = .{ .app = a, .revealer = gtk.Revealer.new() };
        b.revealer.setTransitionType(.crossfade);
        b.revealer.setTransitionDuration(160);

        const page = gtk.Box.new(.vertical, 12);
        page.as(gtk.Widget).addCssClass("board");
        page.as(gtk.Widget).setFocusable(1);
        b.page = page.as(gtk.Widget);

        // The columns are as wide as their dividers say, which a box can't do, so it gets a
        // layout of its own.
        const columns = gtk.Box.new(.horizontal, 0);
        b.columns = columns.as(gtk.Widget);
        b.columns.setLayoutManager(gtk.CustomLayout.new(null, &measureColumns, &allocateColumns).as(gtk.LayoutManager));
        gobject.Object.setData(b.columns.as(gobject.Object), "renux-board", b);
        b.columns.setVexpand(1);
        inline for (comptime std.enums.values(Column), 0..) |col, i| {
            const column = gtk.Box.new(.vertical, 8);
            column.as(gtk.Widget).addCssClass("board-column");
            const top = gtk.Box.new(.horizontal, 8);
            top.as(gtk.Widget).addCssClass("board-column-head");
            top.append(switch (col) {
                .idle => art.status(.idle),
                .running => art.status(.working),
                .attention => art.status(.blocked),
                .done => art.status(.done),
            });
            const name = gtk.Label.new(column_names[i].ptr);
            name.as(gtk.Widget).addCssClass("board-column-title");
            name.setXalign(0);
            name.setEllipsize(.end);
            name.as(gtk.Widget).setHexpand(1);
            top.append(name.as(gtk.Widget));
            b.counts[i] = gtk.Label.new("0");
            b.counts[i].as(gtk.Widget).addCssClass("board-count");
            top.append(b.counts[i].as(gtk.Widget));
            column.append(top.as(gtk.Widget));

            const empty = gtk.Label.new(column_empty[i].ptr);
            empty.as(gtk.Widget).addCssClass("board-empty");
            // On more lines in a narrow column, which is then no wider for it.
            empty.setWrap(1);
            empty.setJustify(.center);
            b.empties[i] = empty;
            b.lists[i] = gtk.Box.new(.vertical, 8);
            const inner = gtk.Box.new(.vertical, 0);
            inner.append(b.lists[i].as(gtk.Widget));
            inner.append(empty.as(gtk.Widget));
            const scroller = gtk.ScrolledWindow.new();
            scroller.setPolicy(.never, .external);
            scroller.as(gtk.Widget).setVexpand(1);
            scroller.setChild(inner.as(gtk.Widget));
            column.append(scroller.as(gtk.Widget));
            // Each column is drawn through the pane shader, as a pane is.
            const shaded = @import("shaded.zig").Shaded.wrap(column.as(gtk.Widget), .board);
            columns.append(shaded);
            b.column_cards[i] = shaded;
        }
        // A line between two columns while the pointer is on their divider or dragging it, as
        // between two panes.
        const line = gtk.Box.new(.horizontal, 0);
        line.as(gtk.Widget).addCssClass("divider-line");
        line.as(gtk.Widget).setCanTarget(0);
        columns.append(line.as(gtk.Widget));
        b.line = line.as(gtk.Widget);
        const drag = gtk.GestureDrag.new();
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Board, &dividerBegin, b, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Board, &dividerUpdate, b, .{});
        _ = gtk.GestureDrag.signals.drag_end.connect(drag, *Board, &dividerEnd, b, .{});
        _ = gtk.Gesture.signals.cancel.connect(drag, *Board, &dividerCancel, b, .{});
        b.columns.addController(drag.as(gtk.EventController));
        const motion = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Board, &hover, b, .{});
        _ = gtk.EventControllerMotion.signals.leave.connect(motion, *Board, &hoverLeft, b, .{});
        b.columns.addController(motion.as(gtk.EventController));
        _ = gtk.Widget.signals.map.connect(b.columns, *Board, &columnsMapped, b, .{});
        // The columns take all the height; the buttons that group the cards float over them,
        // shared with the overview (`group_foot.zig`).
        page.append(columns.as(gtk.Widget));
        b.revealer.setChild(page.as(gtk.Widget));
        return b;
    }

    /// The pane shader came, went or changed: the columns are drawn again through it.
    pub fn shaderChanged(b: *Board) void {
        for (b.column_cards) |c| c.queueDraw();
    }

    pub fn widget(b: *Board) *gtk.Widget {
        return b.revealer.as(gtk.Widget);
    }

    pub fn shown(b: *Board) bool {
        return b.revealer.getRevealChild() != 0;
    }

    pub fn toggle(b: *Board) void {
        b.show(!b.shown());
    }

    pub fn show(b: *Board, on: bool) void {
        if (on == b.shown()) return;
        b.revealer.setRevealChild(@intFromBool(on));
        if (on) {
            b.refresh();
            // "4 min" under each card is kept up to date while the board is open.
            b.clock = glib.timeoutAddSeconds(20, &ticked, b);
        } else if (b.clock != 0) {
            b.page.removeCssClass("keyboard");
            _ = glib.Source.remove(b.clock);
            b.clock = 0;
        }
        // Hidden, the board lets the pointer through to the panes under it.
        b.widget().setCanTarget(@intFromBool(on));
        b.app.footChanged();
        // The keyboard comes with it, once its cards are on screen to take it.
        if (on and b.take_idle == 0) b.take_idle = glib.idleAdd(&takeKeyboardLater, b);
    }

    fn takeKeyboardLater(data: ?*anyopaque) callconv(.c) c_int {
        const b: *Board = @ptrCast(@alignCast(data.?));
        b.take_idle = 0;
        if (b.shown()) b.takeKeyboard();
        return 0;
    }

    /// Puts the keyboard on a card: the one it was on last, or else the first of whichever
    /// column most wants looking at. With no cards the board itself holds it, so Escape
    /// still closes.
    fn takeKeyboard(b: *Board) void {
        if (b.cursor) |c| if (c.column != null) return b.focusCard(c, false);
        var buf: [256]*Card = undefined;
        for ([_]Column{ .attention, .done, .running, .idle }) |col| {
            const in = b.cardsIn(col, &buf);
            if (in.len > 0) return b.focusCard(in[0], false);
        }
        b.cursor = null;
        _ = b.page.grabFocus();
    }

    /// `ring` shows the outline that marks the card: wanted once keys are moving it.
    fn focusCard(b: *Board, c: *Card, ring: bool) void {
        b.cursor = c;
        if (ring) {
            b.page.addCssClass("keyboard");
            b.app.window.as(gtk.Window).setFocusVisible(1);
        }
        _ = c.focusTarget().grabFocus();
    }

    /// A column's cards from top to bottom, as they are laid out.
    fn cardsIn(b: *Board, col: Column, buf: []*Card) []*Card {
        var n: usize = 0;
        var child = b.lists[@backingInt(col)].as(gtk.Widget).getFirstChild();
        while (child) |w| : (child = w.getNextSibling()) {
            if (n == buf.len) break;
            for (b.cards.items) |c| if (c.widget == w) {
                buf[n] = c;
                n += 1;
                if (!c.folded) for (c.members.items) |member| {
                    if (n == buf.len) break;
                    buf[n] = member;
                    n += 1;
                };
                break;
            };
        }
        return buf[0..n];
    }

    /// A key while the board is open, which the window hears first: h and l change column, j and k move within one, Ctrl+D
    /// and Ctrl+U jump, g and G go to a column's ends, Enter goes to the card's pane, z
    /// folds a group, p opens its PR, Shift+P links a copied PR, and Escape goes back to the panes.
    pub fn handleKey(b: *Board, keyval: c_uint, mods: u4) bool {
        if (!b.shown()) return false;
        var buf: [256]*Card = undefined;
        const at = b.cursor;
        const col = if (at) |c| c.visibleColumn() else null;
        const in: []*Card = if (col) |k| b.cardsIn(k, &buf) else &.{};
        const index: ?usize = if (at) |c| std.mem.indexOfScalar(*Card, in, c) else null;
        if (mods == keys.ctrl) {
            switch (keyval) {
                'd', 'D' => b.step(in, index, 3),
                'u', 'U' => b.step(in, index, -3),
                else => return false,
            }
            return true;
        }
        if (mods & ~@as(u4, keys.shift) != 0) return false;
        if (mods == keys.shift and (keyval == 'P' or keyval == 'p')) {
            const c = at orelse return false;
            if (!settings.trackAgentPulls() or c.host.remote()) return false;
            if (b.app.agent_tracker.tokenFor(c.host.serial, c.block_id)) |token| {
                const req = gpa.create(PastePull) catch return true;
                req.* = .{ .board = b, .token = token };
                b.page.getClipboard().readTextAsync(null, &PastePull.received, req);
            } else b.app.toast("Select a running local agent to link a pull request");
            return true;
        }
        switch (keyval) {
            'j', 0xff54 => b.step(in, index, 1),
            'k', 0xff52 => b.step(in, index, -1),
            'g', 0xff50 => b.step(in, index, -@as(isize, @intCast(in.len))),
            'G', 0xff57 => b.step(in, index, @intCast(in.len)),
            'h', 0xff51 => b.across(col, index, -1),
            'l', 0xff53 => b.across(col, index, 1),
            0xff0d, 0xff8d, ' ' => if (at) |c| open(c),
            'z' => {
                const c = at orelse return false;
                const root = c.leader orelse c;
                if (root.members.items.len == 0) return false;
                toggleGroup(root, true);
            },
            'p' => {
                const c = at orelse return false;
                if (c.pr.as(gtk.Widget).getVisible() == 0) {
                    if (!settings.trackAgentPulls() or c.host.remote()) return false;
                    b.app.toast("Copy a GitHub pull request URL, then press Shift+P to link it");
                    return true;
                }
                if (c.leader == null) return c.pr.as(gtk.Widget).activate() != 0;
                // A child row's full card (and its link button) is not attached to the window.
                const launcher = gtk.UriLauncher.new(c.pr.getUri());
                defer launcher.as(gobject.Object).unref();
                launcher.launch(b.app.window.as(gtk.Window), null, null, null);
            },
            0xff1b, 'q' => b.app.showBoard(false),
            else => return false,
        }
        return true;
    }

    // The card may disappear or the pane may have a new agent before the clipboard replies.
    const PastePull = struct {
        board: *Board,
        token: u64,

        fn received(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
            const req: *PastePull = @ptrCast(@alignCast(data.?));
            defer gpa.destroy(req);
            const clipboard: *gdk.Clipboard = @ptrCast(source orelse return);
            const text = clipboard.readTextFinish(result, null);
            defer if (text) |s| glib.free(s);
            if (!req.board.shown() or !settings.trackAgentPulls()) return;
            req.board.app.agent_tracker.paste(req.token, if (text) |s| std.mem.span(s) else "");
        }
    };

    /// Moves the keyboard `by` cards down its column, stopping at the ends.
    fn step(b: *Board, in: []*Card, index: ?usize, by: isize) void {
        const i = index orelse return b.takeKeyboard();
        if (in.len == 0) return;
        const to = std.math.clamp(@as(isize, @intCast(i)) + by, 0, @as(isize, @intCast(in.len - 1)));
        b.focusCard(in[@intCast(to)], true);
    }

    /// Moves the keyboard to the next column that has cards, left or right, onto the card as
    /// far down as the one it leaves.
    fn across(b: *Board, col: ?Column, index: ?usize, dir: isize) void {
        const from = col orelse return b.takeKeyboard();
        var buf: [256]*Card = undefined;
        var k: isize = @as(isize, @intCast(@backingInt(from))) + dir;
        while (k >= 0 and k < 4) : (k += dir) {
            const in = b.cardsIn(@fromBackingInt(@intCast(@as(usize, @intCast(k)))), &buf);
            if (in.len == 0) continue;
            return b.focusCard(in[@min(index orelse 0, in.len - 1)], true);
        }
    }

    /// Puts the cards in one run per column, or groups them by session, host or project.
    pub fn setGrouping(b: *Board, want: settings.Grouping) void {
        if (want == settings.boardGrouping()) return;
        settings.current.board_grouping = want;
        settings.save();
        b.refresh();
    }

    // The dividers between the columns, dragged as the ones between panes are.

    const gap: f64 = 10;
    /// No column is dragged narrower than this, or than what it holds needs. A window too
    /// narrow for four of these has them as narrow as what they hold lets them be.
    const narrowest: f64 = 150;

    fn splits() [3]*f64 {
        const s = &settings.current;
        return .{ &s.board_split_1, &s.board_split_2, &s.board_split_3 };
    }

    fn gapsBefore(b: *Board, i: usize) f64 {
        return gap * @as(f64, @floatFromInt(i - b.first));
    }

    // Keep all three saved dividers in four-column coordinates. When Idle is hidden,
    // stretch the span to its right across the whole board, including during a drag.
    fn origin(b: *Board) f64 {
        return if (b.first == 0) 0 else @min(settings.current.board_split_1, 0.99);
    }

    /// Where the middle of a divider's gap is, across the columns.
    fn dividerX(b: *Board, i: usize) f64 {
        return b.placed[i][0] + b.placed[i][1] + gap / 2;
    }

    fn dividerAt(b: *Board, x: f64) ?usize {
        for (b.first..3) |i| if (@abs(x - b.dividerX(i)) <= gap / 2 + 3) return i;
        return null;
    }

    fn hover(_: *gtk.EventControllerMotion, x: f64, _: f64, b: *Board) callconv(.c) void {
        if (b.resizing != null) return;
        const at = b.dividerAt(x);
        b.columns.setCursorFromName(if (at != null) "col-resize" else null);
        b.showLine(at);
    }

    fn hoverLeft(_: *gtk.EventControllerMotion, b: *Board) callconv(.c) void {
        if (b.resizing == null) b.showLine(null);
    }

    /// Shows the line on one divider, or fades it out. It keeps its last place while it fades.
    fn showLine(b: *Board, at: ?usize) void {
        if (at) |i| {
            if (b.line_at != i) {
                b.line_at = i;
                b.columns.queueAllocate();
            }
            b.line.addCssClass("shown");
        } else b.line.removeCssClass("shown");
    }

    fn dividerBegin(g: *gtk.GestureDrag, x: f64, _: f64, b: *Board) callconv(.c) void {
        b.resizing = b.dividerAt(x);
        const i = b.resizing orelse {
            _ = g.as(gtk.Gesture).setState(.denied);
            return;
        };
        _ = g.as(gtk.Gesture).setState(.claimed);
        b.drag_from = b.placed[i][0] + b.placed[i][1];
    }

    /// Moves the divider being dragged with the pointer. The two columns beside it share the
    /// change; the others stay as they are.
    fn dividerUpdate(_: *gtk.GestureDrag, dx: f64, _: f64, b: *Board) callconv(.c) void {
        const i = b.resizing orelse return;
        const room = @as(f64, @floatFromInt(b.columns.getWidth())) - b.gapsBefore(3);
        if (room <= 0) return;
        // Each of the two columns keeps the least it can be.
        const least = b.leasts(room);
        const lowest = b.placed[i][0] + least[i];
        const highest = b.placed[i + 1][0] + b.placed[i + 1][1] - least[i + 1] - gap;
        if (highest < lowest) return;
        const edge = std.math.clamp(b.drag_from + dx, lowest, highest);
        // The column's right edge without the gaps before it, as a part of the room there is.
        const start = b.origin();
        splits()[i].* = start + (1 - start) * (edge - b.gapsBefore(i)) / room;
        b.columns.queueAllocate();
    }

    fn dividerEnd(_: *gtk.GestureDrag, _: f64, _: f64, b: *Board) callconv(.c) void {
        b.dividerDone();
    }

    /// The drag was taken away and no end follows: the columns stay where they were let go.
    fn dividerCancel(_: *gtk.GestureDrag, _: ?*gdk.EventSequence, b: *Board) callconv(.c) void {
        b.dividerDone();
    }

    /// Development: drags a divider `dx` to the side and leaves the line on it, as the pointer
    /// does while it is held.
    pub fn simulateDivider(b: *Board, i: usize, dx: f64) void {
        if (i < b.first or i > 2) return;
        b.resizing = i;
        b.drag_from = b.placed[i][0] + b.placed[i][1];
        dividerUpdate(undefined, dx, 0, b);
        b.resizing = null;
        b.showLine(i);
        settings.save();
    }

    fn dividerDone(b: *Board) void {
        if (b.resizing == null) return;
        b.resizing = null;
        b.showLine(null);
        b.columns.setCursorFromName(null);
        settings.save();
    }

    /// The least width each column can be given in `room`: what it holds needs, and no less
    /// than `narrowest` while there is room for all the visible columns at that width.
    fn leasts(b: *Board, room: f64) [4]f64 {
        var out: [4]f64 = @splat(0);
        var roomy: f64 = 0;
        for (out[b.first..], b.column_cards[b.first..]) |*o, card| {
            var minimum: c_int = 0;
            card.measure(.horizontal, -1, &minimum, null, null, null);
            o.* = @floatFromInt(minimum);
            roomy += @max(o.*, narrowest);
        }
        if (roomy <= room) for (out[b.first..]) |*o| {
            o.* = @max(o.*, narrowest);
        };
        return out;
    }

    /// Puts the columns where the dividers are, each no narrower than it can be, and the line
    /// on the divider it was last shown for.
    fn place(b: *Board, width: c_int, height: c_int) void {
        const room = @as(f64, @floatFromInt(width)) - b.gapsBefore(3);
        var edges: [5]f64 = .{ 0, 0, 0, 0, room };
        const start = b.origin();
        for (b.first..3) |i| edges[i + 1] = @round((splits()[i].* - start) / (1 - start) * room);
        const least = b.leasts(room);
        var least_after: f64 = least[0] + least[1] + least[2] + least[3];
        for (b.first..4) |i| {
            const need = least[i];
            least_after -= need;
            // Wide enough itself, and leaving the columns after it the room they need.
            if (i < 3) edges[i + 1] = @max(edges[i] + need, @min(edges[i + 1], room - least_after));
            const x = edges[i] + b.gapsBefore(i);
            b.placed[i] = .{ x, @max(1, edges[i + 1] - edges[i]) };
            var at: gtk.Allocation = .{ .f_x = @intFromFloat(x), .f_y = 0, .f_width = @intFromFloat(b.placed[i][1]), .f_height = height };
            b.column_cards[i].sizeAllocate(&at, -1);
        }
        const inset: c_int = 10;
        var at: gtk.Allocation = .{ .f_x = @intFromFloat(@round(b.dividerX(b.line_at) - 1.5)), .f_y = inset, .f_width = 3, .f_height = @max(1, height - 2 * inset) };
        b.line.sizeAllocate(&at, -1);
        // What the desktop blurs behind the columns follows them.
        if (b.shown()) b.app.frost();
    }

    /// The columns are on screen. When the board is asked for they are not there yet to be
    /// named, so the desktop is told what to blur behind them now, without waiting for
    /// something in the window to be laid out or drawn again.
    fn columnsMapped(_: *gtk.Widget, b: *Board) callconv(.c) void {
        b.app.frost();
    }

    /// The columns as parts for the desktop to blur behind, when the window has no background
    /// and each column lies on the desktop like a pane.
    pub fn frostParts(b: *Board, target: *gtk.Widget, dx: f64, dy: f64, out: *std.ArrayList(wayland.Part)) void {
        for (b.column_cards) |card| {
            var at: graphene.Rect = undefined;
            if (card.getMapped() == 0 or card.computeBounds(target, &at) == 0) continue;
            out.append(gpa, .{ .x = at.f_origin.f_x + dx, .y = at.f_origin.f_y + dy, .w = at.f_size.f_width, .h = at.f_size.f_height, .radius = 11 }) catch return;
        }
    }

    fn ticked(data: ?*anyopaque) callconv(.c) c_int {
        const b: *Board = @ptrCast(@alignCast(data.?));
        b.refresh();
        return 1;
    }

    /// Something a program reports changed; the board catches up on the next idle moment.
    pub fn changed(b: *Board) void {
        if (!b.shown() or b.refresh_source != 0) return;
        b.refresh_source = glib.idleAdd(&refreshLater, b);
    }

    fn refreshLater(data: ?*anyopaque) callconv(.c) c_int {
        const b: *Board = @ptrCast(@alignCast(data.?));
        b.refresh_source = 0;
        b.refresh();
        return 0;
    }

    /// A host is gone: its cards go at once, since each holds a pointer to it.
    pub fn hostRemoved(b: *Board) void {
        b.refresh();
    }

    /// Brings the cards in line with what every pane reports now: new panes get a card, a
    /// pane that closed loses its card, and a card whose program changed state moves column.
    pub fn refresh(b: *Board) void {
        const window = b.app.window.as(gtk.Window);
        const had_focus = if (b.cursor) |c| window.getFocus() == c.focusTarget() else false;
        const first: usize = @intFromBool(settings.current.board_hide_idle);
        if (first != b.first) {
            b.resizing = null;
            b.showLine(null);
            b.columns.setCursorFromName(null);
            b.first = first;
            b.line_at = first;
            b.column_cards[0].setVisible(@intFromBool(first == 0));
            b.columns.queueResize();
        }
        const compact = settings.current.board_compact;
        if (compact) b.page.addCssClass("compact") else b.page.removeCssClass("compact");
        for (b.lists) |list| list.setSpacing(if (compact) 4 else 8);
        for (b.cards.items) |c| c.seen = false;
        var rank: usize = 0;
        for (b.app.hosts.items, 1..) |h, host_rank| {
            const s = h.server;
            for (s.sessions.items) |session| {
                rank += 1;
                const v = s.sessionView(session.id) orelse continue;
                for (v.windows) |w| for (w.layers) |l| for (l.blocks) |blk| {
                    if (!blk.isTerminal()) continue;
                    // An orchestrator's helpers stay off it when the person asks.
                    if (settings.current.board_subagents == .hidden and !h.remote() and lineage.isSpawned(v, w.id)) continue;
                    // Only agents are on the board: a pane that reports a status, or runs a
                    // program known to be one. Plain shells and editors stay off it.
                    const info = s.blockInfo(blk.id) orelse continue;
                    if (!info.has_status and !programs.isAgent(info.program)) continue;
                    const col = columnFor(info);
                    if (@backingInt(col) < first) continue;
                    const c = b.cardFor(h, session.id, w.id, blk.id) orelse continue;
                    c.seen = true;
                    c.host_rank = host_rank;
                    c.session_rank = rank;
                    b.fill(c, info, col, if (session.label.len > 0) session.label else "session");
                };
            }
        }
        var i: usize = 0;
        while (i < b.cards.items.len) {
            const c = b.cards.items[i];
            if (c.seen) {
                i += 1;
                continue;
            }
            if (c.widget.getParent()) |parent| @as(*gtk.Box, @ptrCast(parent)).remove(c.widget);
            if (b.cursor == c) b.cursor = null;
            // Siblings retain their creation order even when a different pane closes.
            _ = b.cards.orderedRemove(i);
            c.free();
        }
        b.git.sweep();
        b.groupAgents();
        b.layout();
        if (b.cursor) |c| if (c.leader) |root| {
            if (root.folded) b.cursor = root;
        };
        // GTK may give focus to a sibling when a row becomes an Attention card or back.
        // Keep it on the same pane without taking it from an open dialog.
        const focus = window.getFocus();
        if (b.shown() and (b.cursor == null or focus == null or (had_focus and focus != b.cursor.?.focusTarget()))) b.takeKeyboard();
        // Count agents by their own status, even when nested in another column or folded.
        var totals = [_]usize{ 0, 0, 0, 0 };
        for (b.cards.items) |c| if (c.column) |col| {
            totals[@backingInt(col)] += 1;
        };
        for (totals, 0..) |n, k| {
            var buf: [16]u8 = undefined;
            const text: [:0]const u8 = std.fmt.bufPrintSentinel(&buf, "{d}", .{n}, 0) catch "";
            setLabel(b.counts[k], text);
            const empty = b.lists[k].as(gtk.Widget).getFirstChild() == null;
            if (empty) setLabel(b.empties[k], if (n == 0) column_empty[k] else "Shown under parent agents");
            b.empties[k].as(gtk.Widget).setVisible(@intFromBool(empty));
        }
    }

    /// Resolve links only after all the cards exist. Lineage identifies a window, not a
    /// particular agent in a split, so an ambiguous parent is left flat rather than guessed.
    fn parentFor(b: *Board, c: *Card) ?*Card {
        if (settings.current.board_subagents != .grouped or c.host.remote()) return null;
        const v = c.host.server.sessionView(c.session_id) orelse return null;
        const window = lineage.shownParent(v, c.window_id) orelse return null;
        var found: ?*Card = null;
        for (b.cards.items) |candidate| {
            if (c.session_rank != candidate.session_rank or !std.mem.eql(u8, candidate.window_id, window)) continue;
            if (found != null) return null;
            found = candidate;
        }
        return found;
    }

    fn groupAgents(b: *Board) void {
        const cards = b.cards.items;
        for (cards) |c| c.resetGroup(b.parentFor(c));
        if (settings.current.board_subagents == .grouped) {
            for (cards) |root| if (root.parent == null) collect(cards, root, root, 1);
        }
        for (cards) |c| {
            if (c.row) |row| if (c.leader == null) {
                row.free();
                c.row = null;
            };
            const detached = c.parent != null and c.column == .attention;
            c.source.as(gtk.Widget).setVisible(@intFromBool(detached));
            if (detached) {
                var buf: [352]u8 = undefined;
                setLabel(c.source, std.fmt.bufPrintSentinel(&buf, "From {s}", .{c.parent.?.shortTitle()}, 0) catch "");
            }
            const has_group = c.members.items.len + c.needs > 0;
            if (has_group) {
                c.folded = lineage.isFolded(c.window_id, .board);
                if (c.group == null) c.group = Group.create(c);
                c.group.?.update(c);
            }
            if (c.group) |group| group.box.setVisible(@intFromBool(has_group));
        }
    }

    /// Walk in sibling order, not status-change order. A blocked or failed child breaks
    /// out into Attention even when its siblings are folded. Never count it as a row too.
    fn collect(cards: []const *Card, root: *Card, parent: *Card, depth: u8) void {
        for (cards) |c| {
            if (c.parent != parent) continue;
            if (c.column == .attention) {
                root.needs += 1;
                // Its own helpers belong under that independent card, not a false sibling.
                collect(cards, c, c, 1);
            } else {
                root.members.append(gpa, c) catch continue;
                c.leader = root;
                c.depth = @min(depth, 3);
                collect(cards, root, c, depth + 1);
            }
        }
    }

    fn toggleGroup(root: *Card, keyboard: bool) void {
        if (root.members.items.len == 0) return;
        root.folded = !root.folded;
        lineage.setFolded(root.window_id, root.session_id, .board, root.folded);
        root.board.focusCard(root, keyboard);
        root.group.?.header(root);
    }

    fn foldClicked(_: *gtk.Button, root: *Card) callconv(.c) void {
        toggleGroup(root, false);
    }

    fn cardFor(b: *Board, h: *app_mod.Host, session_id: []const u8, window_id: []const u8, block_id: []const u8) ?*Card {
        for (b.cards.items) |c| if (c.host == h and std.mem.eql(u8, c.block_id, block_id)) {
            // A pane can move to another window or session and keep its card.
            if (!std.mem.eql(u8, c.window_id, window_id)) replace(&c.window_id, window_id);
            if (!std.mem.eql(u8, c.session_id, session_id)) replace(&c.session_id, session_id);
            return c;
        };
        const c = gpa.create(Card) catch return null;
        // A button captures clicks on all its children. Keep the pane button and PR link
        // beside one another so following a link doesn't also leave the board.
        const card = gtk.Box.new(.vertical, 4);
        _ = card.as(gobject.Object).refSink();
        card.as(gtk.Widget).addCssClass("board-card");
        const source = gtk.Label.new("");
        source.setXalign(0);
        source.setEllipsize(.end);
        source.as(gtk.Widget).addCssClass("board-card-meta");
        card.append(source.as(gtk.Widget));
        const button = gtk.Button.new();
        button.as(gtk.Widget).addCssClass("board-card-open");
        const body = gtk.Box.new(.vertical, 4);
        const top = gtk.Box.new(.horizontal, 8);
        const icon_slot = gtk.Box.new(.horizontal, 0);
        icon_slot.as(gtk.Widget).setValign(.center);
        top.append(icon_slot.as(gtk.Widget));
        const title = gtk.Label.new("");
        title.setXalign(0);
        title.setEllipsize(.end);
        title.as(gtk.Widget).setHexpand(1);
        title.as(gtk.Widget).addCssClass("board-card-title");
        top.append(title.as(gtk.Widget));
        const chip = gtk.Label.new("");
        chip.as(gtk.Widget).addCssClass("agent-status");
        chip.setEllipsize(.end);
        chip.as(gtk.Widget).setValign(.center);
        top.append(chip.as(gtk.Widget));
        body.append(top.as(gtk.Widget));
        const message = gtk.Label.new("");
        message.setXalign(0);
        message.setWrap(1);
        message.setWrapMode(.word_char);
        message.setLines(2);
        message.setEllipsize(.end);
        message.as(gtk.Widget).addCssClass("board-card-message");
        body.append(message.as(gtk.Widget));
        const progress = gtk.ProgressBar.new();
        progress.as(gtk.Widget).addCssClass("board-card-progress");
        body.append(progress.as(gtk.Widget));
        button.setChild(body.as(gtk.Widget));
        card.append(button.as(gtk.Widget));
        const foot = gtk.Box.new(.horizontal, 8);
        const where = gtk.Label.new("");
        where.setXalign(0);
        where.setEllipsize(.middle);
        where.as(gtk.Widget).setHexpand(1);
        where.as(gtk.Widget).addCssClass("board-card-meta");
        foot.append(where.as(gtk.Widget));
        const pr = gtk.LinkButton.new("");
        pr.as(gtk.Widget).addCssClass("board-card-pr");
        pr.as(gtk.Widget).setFocusOnClick(0);
        const pr_label = gtk.Label.new("");
        pr_label.setEllipsize(.end);
        pr.as(gtk.Button).setChild(pr_label.as(gtk.Widget));
        foot.append(pr.as(gtk.Widget));
        const since = gtk.Label.new("");
        since.as(gtk.Widget).addCssClass("board-card-meta");
        foot.append(since.as(gtk.Widget));
        card.append(foot.as(gtk.Widget));
        const changes = gtk.Box.new(.horizontal, 8);
        changes.as(gtk.Widget).addCssClass("board-card-meta");
        changes.as(gtk.Widget).setTooltipText("Tracked changes since the last commit, shared by every agent in this checkout. Excludes untracked files.");
        const files = gtk.Label.new("");
        const added = gtk.Label.new("");
        const removed = gtk.Label.new("");
        added.as(gtk.Widget).addCssClass("board-added");
        removed.as(gtk.Widget).addCssClass("board-removed");
        for ([_]*gtk.Label{ files, added, removed }) |label| {
            label.setEllipsize(.end);
            changes.append(label.as(gtk.Widget));
        }
        card.append(changes.as(gtk.Widget));
        c.* = .{
            .board = b,
            .host = h,
            .session_id = gpa.dupeSentinel(u8, session_id, 0) catch return null,
            .window_id = gpa.dupeSentinel(u8, window_id, 0) catch return null,
            .block_id = gpa.dupeSentinel(u8, block_id, 0) catch return null,
            .widget = card.as(gtk.Widget),
            .button = button,
            .source = source,
            .icon_slot = icon_slot,
            .title = title,
            .chip = chip,
            .message = message,
            .where = where,
            .pr = pr,
            .pr_label = pr_label,
            .changes = changes,
            .files = files,
            .added = added,
            .removed = removed,
            .since = since,
            .progress = progress,
        };
        _ = gtk.Button.signals.clicked.connect(button, *Card, &cardClicked, c, .{});
        // A click on the padding or footer that neither button claimed also opens the pane.
        const click = gtk.GestureClick.new();
        _ = gtk.GestureClick.signals.released.connect(click, *Card, &backgroundClicked, c, .{});
        c.widget.addController(click.as(gtk.EventController));
        b.cards.append(gpa, c) catch return null;
        return c;
    }

    fn replace(slot: *[:0]u8, value: []const u8) void {
        const copy = gpa.dupeSentinel(u8, value, 0) catch return;
        gpa.free(slot.*);
        slot.* = copy;
    }

    /// Writes a card's text from what its pane reports, and puts it in the column for it.
    fn fill(b: *Board, c: *Card, info: *const rex.BlockInfo, col: Column, session_label: []const u8) void {
        const s = c.host.server;
        const compact = settings.current.board_compact;
        @as(*gtk.Box, @ptrCast(c.widget)).setSpacing(if (compact) 1 else 4);
        var buf: [320]u8 = undefined;
        var zbuf: [321]u8 = undefined;

        const prog = (if (info.has_status) info.status_app else null) orelse info.program;
        setLabel(c.title, zt(&zbuf, App.taskOf(info) orelse programs.displayTitle(&buf, prog, null)));

        const status = if (info.has_status) info.status else .other;
        const chip = attentionLabel(status, info.status_kind, settings.current.board_attention_reasons);
        const badge = c.chip.as(gtk.Widget);
        badge.setVisible(@intFromBool(chip != null));
        if (chip) |text| {
            setLabel(c.chip, text);
            badge.removeCssClass(if (status == .failed) "blocked" else "failed");
            badge.addCssClass(if (status == .failed) "failed" else "blocked");
        }

        // What it says about itself, or failing that what kind of thing it waits on.
        const said = if (info.message != null and info.message.?.len > 0) info.message else null;
        const kind = if (status == .blocked and chip == null) info.status_kind else null;
        const line: ?[]const u8 = said orelse if (kind) |k| (if (std.mem.eql(u8, k, "permission")) "permission prompt" else k) else null;
        c.message.setLines(if (compact) 1 else 2);
        c.message.as(gtk.Widget).setVisible(@intFromBool(line != null and (!compact or col == .attention)));
        setLabel(c.message, zt(&zbuf, line orelse ""));
        c.button.as(gtk.Widget).setTooltipText(if (compact and line != null) c.message.getText() else null);

        const shows_progress = status == .working and info.progress != null and info.progress.? >= 0;
        c.progress.as(gtk.Widget).setVisible(@intFromBool(shows_progress));
        if (shows_progress) c.progress.setFraction(@as(f64, @floatFromInt(info.progress.?)) / 100.0);

        const local = !c.host.remote() and b.shown();
        const tracked = if (local and settings.trackAgentPulls()) b.app.agent_tracker.match(c.host.serial, c.block_id) else null;
        var decoded: [4096]u8 = undefined;
        const path = if (tracked) |m| m.path else rex.Server.folderPath(&decoded, info.folder orelse "");
        c.folder = if (local and path != null) b.git.lookup(b, path.?) else null;
        const where = if (tracked) |m| m.path orelse github.parseUrl(m.pull.url).?.repo else info.folder;
        fillLocation(c, session_label, where, if (tracked) |m| m.pull else null);
        c.session_label_len = @min(session_label.len, c.session_label.len);
        @memcpy(c.session_label[0..c.session_label_len], session_label[0..c.session_label_len]);

        const since_us = info.since;
        c.since_us = since_us;
        setLabel(c.since, if (col == .idle) "" else ago(&zbuf, since_us));

        // The icon carries the program and its status dot; it is made again when either changes.
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(prog orelse "");
        hasher.update(std.mem.asBytes(&status));
        hasher.update(std.mem.asBytes(&compact));
        const key = hasher.final() | 1;
        if (key != c.icon_key) {
            c.icon_key = key;
            while (c.icon_slot.as(gtk.Widget).getFirstChild()) |old| c.icon_slot.remove(old);
            c.icon_slot.append(blockicon.create(s, c.block_id, if (compact) 16 else 20));
        }

        if (c.column != col) {
            // Arriving in a new column, the card comes in with a small move; the cards a
            // freshly opened board starts with just appear.
            c.moved = c.column != null;
            c.column = col;
            const w = c.widget;
            inline for (.{ "idle", "running", "attention", "done" }, 0..) |name, k| {
                if (k == @backingInt(col)) w.addCssClass(name) else w.removeCssClass(name);
            }
        }
    }

    /// Git details share the existing footer. Keep its session and path when there's nothing
    /// to show, including on remote hosts and while the first lookup is in flight.
    fn fillLocation(c: *Card, session: []const u8, pwd: ?[]const u8, pull: ?github.Pull) void {
        const st = &settings.current;
        const grouping = settings.boardGrouping();
        const repo = c.repo();
        const project = if (!st.board_projects) null else if (repo) |r| r.project else if (pull != null and c.folder == null) pwd else null;
        const checkout = if (repo) |r| r.branch else null;
        const other_branch = if (pull) |pr| !std.mem.eql(u8, checkout orelse "", pr.headRefName) else false;
        const branch = if (!st.board_branches) null else if (pull) |pr| pr.headRefName else checkout;
        var buf: [8192]u8 = undefined;
        var short: [4096]u8 = undefined;
        const where = if (branch) |name| blk: {
            const label = if (grouping == .project) "" else project orelse if (grouping == .session) "" else session;
            break :blk std.fmt.bufPrintSentinel(&buf, "{s}{s}\u{f126} {s}", .{ label, if (label.len > 0) "  " else "", name }, 0) catch zt(&buf, name);
        } else if (project != null and grouping != .project)
            zt(&buf, project.?)
        else if (pwd) |p| blk: {
            const folder = programs.shortFolder(&short, p);
            if (grouping == .session) break :blk zt(&buf, folder);
            break :blk std.fmt.bufPrintSentinel(&buf, "{s} · {s}", .{ session, folder }, 0) catch zt(&buf, session);
        } else zt(&buf, if (grouping == .session) "" else session);
        setLabel(c.where, where);
        if (project != null or branch != null or pull != null) {
            const prefix = if (branch == null) "" else if (other_branch) "\nPR branch: " else "\n";
            const path = if (c.folder) |f| f.path else pwd orelse "";
            const tip = std.fmt.bufPrintSentinel(&buf, "{s} · {s}\n{s}{s}{s}", .{ c.host.label, session, path, prefix, branch orelse "" }, 0) catch zt(&buf, path);
            c.widget.setTooltipText(tip.ptr);
        } else c.widget.setTooltipText(null);
        const summary = if (st.board_git_summary and c.folder != null and !other_branch) c.folder.?.summary else null;
        c.changes.as(gtk.Widget).setVisible(@intFromBool(summary != null));
        if (summary) |counts| {
            setLabel(c.files, std.fmt.bufPrintSentinel(&buf, "Checkout · {d} {s}", .{ counts.files, if (counts.files == 1) "file" else "files" }, 0) catch "");
            c.added.as(gtk.Widget).setVisible(@intFromBool(counts.added != 0));
            c.removed.as(gtk.Widget).setVisible(@intFromBool(counts.removed != 0));
            setLabel(c.added, std.fmt.bufPrintSentinel(&buf, "+{d}", .{counts.added}, 0) catch "");
            setLabel(c.removed, std.fmt.bufPrintSentinel(&buf, "−{d}", .{counts.removed}, 0) catch "");
        }
        c.pr.as(gtk.Widget).setVisible(@intFromBool(pull != null));
        if (pull) |pr| {
            const state = pr.status();
            const label = std.fmt.bufPrintSentinel(&buf, "#{d} · {s}", .{ pr.number, state }, 0) catch return;
            setLabel(c.pr_label, label);
            if (!std.mem.eql(u8, std.mem.span(c.pr.getUri()), pr.url)) c.pr.setUri(pr.url.ptr);
            const tip = std.fmt.bufPrintSentinel(&buf, "{s} · {s}\n{s} · Open pull request (p)", .{ state, pr.title, pr.headRefName }, 0) catch pr.url;
            c.pr.as(gtk.Widget).setTooltipText(tip.ptr);
        }
    }

    /// Within each group the latest change comes first. A column whose rows are already
    /// right is left alone, so nothing under the pointer flickers.
    fn layout(b: *Board) void {
        const grouping = settings.boardGrouping();
        const Order = struct {
            fn groupOrder(g: settings.Grouping, x: *const Card, y: *const Card) std.math.Order {
                return switch (g) {
                    .none => .eq,
                    .session => std.math.order(x.session_rank, y.session_rank),
                    .host => std.math.order(x.host_rank, y.host_rank),
                    .project => board_git.Repo.order(x.repo(), y.repo()),
                };
            }
            fn groupName(g: settings.Grouping, c: *const Card) []const u8 {
                return switch (g) {
                    .none => "",
                    .session => c.session_label[0..c.session_label_len],
                    .host => c.host.label,
                    .project => if (c.repo()) |r| r.project else "Other",
                };
            }
            fn before(g: settings.Grouping, x: *Card, y: *Card) bool {
                const order = groupOrder(g, x, y);
                if (order != .eq) return order == .lt;
                if (x.since_us != y.since_us) return x.since_us > y.since_us;
                return @intFromPtr(x) < @intFromPtr(y);
            }
        };
        var sorted: std.ArrayList(*Card) = .empty;
        defer sorted.deinit(gpa);
        for (0..4) |k| {
            sorted.clearRetainingCapacity();
            for (b.cards.items) |c| if (c.column) |col| {
                if (c.leader == null and @backingInt(col) == k) sorted.append(gpa, c) catch {};
            };
            std.mem.sort(*Card, sorted.items, grouping, Order.before);
            var hasher = std.hash.Wyhash.init(@backingInt(grouping));
            for (sorted.items) |c| {
                hasher.update(std.mem.asBytes(&c));
                hasher.update(Order.groupName(grouping, c));
                if (grouping == .project) if (c.repo()) |r| hasher.update(r.common);
                if (grouping == .host) hasher.update(@tagName(settings.iconFor(c.host.server.url)));
            }
            const sig = hasher.final() | 1;
            const list = b.lists[k];
            if (sig != b.laid_out[k]) {
                b.laid_out[k] = sig;
                while (list.as(gtk.Widget).getFirstChild()) |child| list.remove(child);
                for (sorted.items, 0..) |c, i| {
                    if (grouping != .none and (i == 0 or Order.groupOrder(grouping, c, sorted.items[i - 1]) != .eq)) {
                        var zbuf: [4096]u8 = undefined;
                        const heading = gtk.Box.new(.horizontal, 5);
                        heading.as(gtk.Widget).addCssClass("board-session");
                        // A host's name comes after its icon, as in the sidebar.
                        if (grouping == .host) heading.append(icons.image(icons.host(settings.iconFor(c.host.server.url)), 13));
                        const name = gtk.Label.new(zt(&zbuf, Order.groupName(grouping, c)).ptr);
                        name.setXalign(0);
                        name.setEllipsize(.end);
                        heading.append(name.as(gtk.Widget));
                        list.append(heading.as(gtk.Widget));
                    }
                    // A card moving left, as from Done to Idle, is still in the list of the column
                    // it left, which is laid out after this one; GTK won't add it here until it
                    // leaves there, and it would end up in neither.
                    const w = c.widget;
                    if (w.getParent()) |parent| @as(*gtk.Box, @ptrCast(parent)).remove(w);
                    list.append(w);
                }
            }
            for (sorted.items) |c| {
                const w = c.widget;
                if (c.moved) {
                    w.removeCssClass("arrived");
                    w.addCssClass("arrived");
                    c.moved = false;
                }
            }
        }
    }

    fn setLabel(label: *gtk.Label, text: [:0]const u8) void {
        if (!std.mem.eql(u8, std.mem.span(label.getText()), text)) label.setText(text.ptr);
    }

    fn backgroundClicked(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, c: *Card) callconv(.c) void {
        if (c.widget.contains(x, y) != 0) open(c);
    }

    fn cardClicked(_: *gtk.Button, c: *Card) callconv(.c) void {
        open(c);
    }

    /// Leaves the board for the card's pane.
    fn open(c: *Card) void {
        const b = c.board;
        // Only a host that is still here; a card can outlive its host by a moment.
        if (std.mem.indexOfScalar(*app_mod.Host, b.app.hosts.items, c.host) == null) return;
        b.app.showBoard(false);
        b.app.jumpTo(c.host, c.session_id, c.window_id, c.block_id);
    }
};

test "folded groups keep attention cards independent and restore tree order on recovery" {
    // Only the layout fields are used; no window or GTK widgets are needed.
    var storage: [4]Card = undefined;
    const root, const first, const nested, const last = .{ &storage[0], &storage[1], &storage[2], &storage[3] };
    const cards = [_]*Card{ root, first, last, nested };
    const parents = [_]?*Card{ null, root, root, first };
    for (cards) |c| {
        c.members = .empty;
        c.column = .running;
    }
    defer for (cards) |c| c.members.deinit(gpa);
    root.folded = true;
    first.column = .attention;
    nested.column = .done;
    for (cards, parents) |c, parent| c.resetGroup(parent);
    Board.collect(&cards, root, root, 1);
    try std.testing.expectEqual(1, root.needs);
    try std.testing.expectEqualSlices(*Card, &.{last}, root.members.items);
    try std.testing.expect(first.leader == null and first.parent == root);
    try std.testing.expectEqualSlices(*Card, &.{nested}, first.members.items);
    try std.testing.expectEqual(Column.attention, nested.visibleColumn().?);

    first.column = .running;
    for (cards, parents) |c, parent| c.resetGroup(parent);
    Board.collect(&cards, root, root, 1);
    try std.testing.expectEqual(0, root.needs);
    try std.testing.expectEqualSlices(*Card, &.{ first, nested, last }, root.members.items);
    try std.testing.expect(root.folded and nested.depth == 2 and nested.leader == root);
    try std.testing.expectEqual(Column.running, nested.visibleColumn().?);
    try std.testing.expectEqual(Column.done, nested.column.?);
}

test "short subagent names require a matching title and message" {
    try std.testing.expectEqualStrings("feed", conciseTitle("feed - internal", "feed"));
    try std.testing.expectEqualStrings("feed - internal", conciseTitle("feed - internal", "checking tests"));
    try std.testing.expectEqualStrings("feedback", conciseTitle("feedback", "feed"));
}

/// How long ago a moment on the monotonic clock was, in a word: "now", "4 min", "2 h", "3 d".
/// Empty for a moment that was never set.
pub fn ago(buf: []u8, since_us: i64) [:0]const u8 {
    if (since_us == 0) return "";
    const mins = @divTrunc(glib.getMonotonicTime() - since_us, 60 * std.time.us_per_s);
    if (mins < 1) return "now";
    if (mins < 60) return std.fmt.bufPrintSentinel(buf, "{d} min", .{mins}, 0) catch "";
    if (mins < 24 * 60) return std.fmt.bufPrintSentinel(buf, "{d} h", .{@divTrunc(mins, 60)}, 0) catch "";
    return std.fmt.bufPrintSentinel(buf, "{d} d", .{@divTrunc(mins, 24 * 60)}, 0) catch "";
}

/// `text` with the zero at its end that GTK reads to, cut short if it's longer than `buf`.
fn zt(buf: []u8, text: []const u8) [:0]const u8 {
    const n = @min(text.len, buf.len - 1);
    @memcpy(buf[0..n], text[0..n]);
    buf[n] = 0;
    return buf[0..n :0];
}

fn boardOf(widget: *gtk.Widget) ?*Board {
    return @ptrCast(@alignCast(gobject.Object.getData(widget.as(gobject.Object), "renux-board") orelse return null));
}

fn measureColumns(widget: *gtk.Widget, orientation: gtk.Orientation, _: c_int, minimum: *c_int, natural: *c_int, min_baseline: *c_int, nat_baseline: *c_int) callconv(.c) void {
    min_baseline.* = -1;
    nat_baseline.* = -1;
    minimum.* = 120;
    natural.* = 480;
    const b = boardOf(widget) orelse return;
    if (orientation != .horizontal) {
        // As tall as the column that needs most.
        for (b.column_cards[b.first..]) |card| {
            var needs: c_int = 0;
            card.measure(.vertical, -1, &needs, null, null, null);
            minimum.* = @max(minimum.*, needs);
        }
        natural.* = @max(minimum.*, natural.*);
        return;
    }
    // What the columns hold needs, and no more: in a narrow window they are narrow.
    var least: f64 = b.gapsBefore(3);
    for (b.leasts(0)) |l| least += l;
    minimum.* = @intFromFloat(least);
    natural.* = @max(minimum.*, 640);
}

fn allocateColumns(widget: *gtk.Widget, width: c_int, height: c_int, _: c_int) callconv(.c) void {
    if (boardOf(widget)) |b| b.place(width, height);
}
