//! The settings window, laid out like Rex's: sections in a sidebar, their settings on the right.
//! Everything here changes only Renux; key bindings stay in the person's Rex config.
const std = @import("std");
const glib = @import("glib");
const gobject = @import("gobject");
const gio = @import("gio");
const gtk = @import("gtk");
const theme_editor = @import("theme_editor.zig");
const draw_util = @import("../util/draw.zig");
const cairo = @import("cairo");
const adw = @import("adw");
const pango = @import("pango");
const pangocairo = @import("pangocairo");
const settings = @import("settings.zig");
const themes = @import("../theme/themes.zig");
const Rgb = @import("../theme/theme.zig").Rgb;
const shortcuts = @import("shortcuts.zig");
const icons = @import("../icons/icons.zig");
const art = @import("settings_art.zig");
const App = @import("../app/app.zig").App;

const gpa = std.heap.c_allocator;

const Section = struct { title: [:0]const u8, icon: icons.Kind, build: *const fn (*Ctx) *gtk.Widget };

const sections = [_]Section{
    .{ .title = "Server", .icon = .server, .build = serverPage },
    .{ .title = "Interface", .icon = .interface, .build = interfacePage },
    .{ .title = "Themes", .icon = .palette, .build = themesPage },
    .{ .title = "Effects", .icon = .effects, .build = effectsPage },
    .{ .title = "Terminal", .icon = .terminal, .build = terminalPage },
    .{ .title = "Shortcuts", .icon = .keyboard, .build = shortcutsPage },
    .{ .title = "Notifications", .icon = .bell, .build = notificationsPage },
    .{ .title = "Remote Hosts", .icon = .add_host, .build = hostsPage },
    .{ .title = "Developer", .icon = .gear, .build = developerPage },
};

/// One open Settings window. Everything its rows point at is in `arena` or in here, and both
/// are freed only when the dialog itself is (`freed`), after every row is gone: a row that
/// still answers while the window closes finds its data in place.
const Ctx = struct {
    app: *App,
    dialog: *adw.Dialog,
    stack: *gtk.Stack,
    list: *gtk.ListBox,
    arena: std.heap.ArenaAllocator,
    /// Pages are built when first shown, so opening Settings doesn't build all seven.
    built: [sections.len]bool = @splat(false),
    banner: *adw.Banner,
    tick: c_uint = 0,
    /// The Server page, kept up to date while the window is open.
    server_page: ?*adw.PreferencesPage = null,
    /// The check marks of the theme rows.
    /// Theme values for the light and dark pickers: "" follows the host.
    theme_values: std.ArrayList([:0]u8) = .empty,
    font_family: ?*adw.ComboRow = null,
    font_size: ?*adw.SpinRow = null,
    font_names: std.ArrayList([:0]u8) = .empty,
    font_preview: ?*gtk.Label = null,
    /// The drawings that follow the settings: each is drawn again when a setting changes.
    drawings: std.ArrayList(*gtk.Widget) = .empty,
    icon_sample: ?*gtk.Widget = null,
    collapse_row: ?*gtk.Widget = null,
    tracking_row: ?*gtk.Widget = null,
    shortcuts_page: shortcuts.Page,

    fn syncDeveloperRows(ctx: *Ctx) void {
        const st = &settings.current;
        if (ctx.collapse_row) |row| row.setSensitive(@intFromBool(st.group_spawned_windows or (st.agent_board and st.board_subagents == .grouped)));
        if (ctx.tracking_row) |row| row.setVisible(@intFromBool(st.agent_board));
    }

    fn al(ctx: *Ctx) std.mem.Allocator {
        return ctx.arena.allocator();
    }

    /// A value a row's handlers point at, which lives as long as the window.
    fn keep(ctx: *Ctx, value: anytype) ?*@TypeOf(value) {
        const slot = ctx.al().create(@TypeOf(value)) catch return null;
        slot.* = value;
        return slot;
    }
};

/// The Settings window that is open, if one is. There is only ever one.
var open_ctx: ?*Ctx = null;

pub fn open(app: *App) void {
    // Asked for again while it's open: the one window takes the keyboard back.
    if (open_ctx) |shown| {
        _ = shown.dialog.as(gtk.Widget).grabFocus();
        return;
    }
    // What the icons' sample shows as "Before".
    art.icons_before = @import("../icons/programs.zig").Style.chosen();
    const ctx = gpa.create(Ctx) catch return;
    ctx.* = .{
        .app = app,
        .dialog = adw.Dialog.new(),
        .stack = gtk.Stack.new(),
        .list = gtk.ListBox.new(),
        .arena = .init(gpa),
        .banner = adw.Banner.new(""),
        .shortcuts_page = undefined,
    };
    ctx.shortcuts_page = .{ .al = ctx.al() };
    open_ctx = ctx;
    const d = ctx.dialog;
    d.setTitle("Settings");
    d.setContentWidth(900);
    d.setContentHeight(640);
    d.as(gobject.Object).setDataFull("renux-settings", ctx, &freed);
    _ = adw.Dialog.signals.closed.connect(d, *Ctx, &closed, ctx, .{});

    ctx.list.as(gtk.Widget).addCssClass("navigation-sidebar");
    _ = gtk.ListBox.signals.row_selected.connect(ctx.list, *Ctx, &picked, ctx, .{});
    for (sections) |sec| {
        const line = gtk.Box.new(.horizontal, 10);
        line.append(icons.image(sec.icon, 16));
        const label = gtk.Label.new(sec.title.ptr);
        label.setXalign(0);
        line.append(label.as(gtk.Widget));
        const row = gtk.ListBoxRow.new();
        row.setChild(line.as(gtk.Widget));
        ctx.list.append(row.as(gtk.Widget));
    }
    ctx.stack.setTransitionType(.crossfade);

    const side = adw.ToolbarView.new();
    const side_header = adw.HeaderBar.new();
    side_header.setShowEndTitleButtons(0);
    side.addTopBar(side_header.as(gtk.Widget));
    side.setContent(ctx.list.as(gtk.Widget));
    const content = adw.ToolbarView.new();
    content.addTopBar(adw.HeaderBar.new().as(gtk.Widget));
    content.addTopBar(ctx.banner.as(gtk.Widget));
    content.setContent(ctx.stack.as(gtk.Widget));
    const split = adw.NavigationSplitView.new();
    split.setSidebar(adw.NavigationPage.new(side.as(gtk.Widget), "Settings"));
    split.setContent(adw.NavigationPage.new(content.as(gtk.Widget), "Settings"));
    split.setMinSidebarWidth(200);
    d.setChild(split.as(gtk.Widget));
    // Development: RENUX_SETTINGS_PAGE opens on a page by its number.
    const first: c_int = if (!@import("build_options").dev) 0 else if (std.c.getenv("RENUX_SETTINGS_PAGE")) |n| std.fmt.parseInt(c_int, std.mem.span(n), 10) catch 0 else 0;
    ctx.list.selectRow(ctx.list.getRowAtIndex(first));
    refresh(ctx);
    ctx.tick = glib.timeoutAdd(500, &ticked, ctx);
    d.present(app.window.as(gtk.Widget));
}

/// The window closed. Its rows may still be on their way out, so nothing is freed yet.
fn closed(_: *adw.Dialog, ctx: *Ctx) callconv(.c) void {
    if (ctx.tick != 0) _ = glib.Source.remove(ctx.tick);
    ctx.tick = 0;
    shortcuts.closed(&ctx.shortcuts_page);
    if (open_ctx == ctx) open_ctx = null;
}

/// The dialog was freed, and its rows before it.
fn freed(data: ?*anyopaque) callconv(.c) void {
    const ctx: *Ctx = @ptrCast(@alignCast(data.?));
    if (ctx.tick != 0) _ = glib.Source.remove(ctx.tick);
    shortcuts.closed(&ctx.shortcuts_page);
    if (open_ctx == ctx) open_ctx = null;
    ctx.arena.deinit();
    gpa.destroy(ctx);
}

fn ticked(data: ?*anyopaque) callconv(.c) c_int {
    refresh(@ptrCast(@alignCast(data.?)));
    return 1;
}

/// What can change while the window is open: the connection's state and whether settings.ini
/// can be saved.
fn refresh(ctx: *Ctx) void {
    if (settings.problem) |why| ctx.banner.setTitle(why.ptr);
    ctx.banner.setRevealed(@intFromBool(settings.problem != null));
    if (ctx.server_page) |p| @import("../app/server_panel.zig").tick(p);
}

fn picked(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, ctx: *Ctx) callconv(.c) void {
    const r = row orelse return;
    const index = r.getIndex();
    if (index < 0 or index >= sections.len) return;
    const i: usize = @intCast(index);
    if (!ctx.built[i]) {
        ctx.built[i] = true;
        _ = ctx.stack.addNamed(sections[i].build(ctx), sections[i].title.ptr);
    }
    ctx.stack.setVisibleChildName(sections[i].title.ptr);
}

// Building blocks.

fn page() *adw.PreferencesPage {
    return adw.PreferencesPage.new();
}

fn group(p: *adw.PreferencesPage, title: [:0]const u8) *adw.PreferencesGroup {
    const g = adw.PreferencesGroup.new();
    g.setTitle(title.ptr);
    p.add(g);
    return g;
}

/// What a row's handlers need: the window, the setting the row is for, and what to do after
/// the setting changes.
fn Bound(comptime T: type) type {
    return struct {
        ctx: *Ctx,
        field: *T,
        after: ?*const fn (*App) void,

        fn changed(b: *@This()) void {
            settings.save();
            if (b.after) |f| f(b.ctx.app);
            b.ctx.syncDeveloperRows();
            redrawArt(b.ctx);
        }
    };
}

/// Development: the whole of the page showing, including what is scrolled out of sight, for
/// a screenshot.
pub fn wholePage() ?*gtk.Widget {
    const ctx = open_ctx orelse return null;
    var w = ctx.stack.getVisibleChild() orelse return null;
    // A preferences page keeps its rows in a scrolled window; what is inside that is the page.
    var depth: usize = 0;
    while (depth < 6) : (depth += 1) {
        if (w.getAncestor(gtk.Viewport.getGObjectType()) == w) return w.getFirstChild();
        w = w.getFirstChild() orelse return null;
    }
    return null;
}

/// Draws the window's pictures and samples again, after a setting they show changed.
fn redrawArt(ctx: *Ctx) void {
    for (ctx.drawings.items) |w| w.queueDraw();
}

pub fn refreshIconSample() void {
    const ctx = open_ctx orelse return;
    if (ctx.icon_sample) |sample| sample.queueDraw();
}

fn keepDrawing(ctx: *Ctx, w: *gtk.Widget) *gtk.Widget {
    ctx.drawings.append(ctx.al(), w) catch {};
    return w;
}

/// A row that holds something of its own instead of a title: a strip of cards, a sample.
fn plainRow(g: *adw.PreferencesGroup, child: *gtk.Widget) void {
    const row = adw.PreferencesRow.new();
    row.as(gtk.ListBoxRow).setActivatable(0);
    row.as(gtk.Widget).setFocusable(0);
    row.as(gtk.Widget).addCssClass("settings-plain-row");
    row.as(gtk.ListBoxRow).setChild(child);
    g.add(row.as(gtk.Widget));
}

/// A strip of picture cards under a small heading, to start filling.
fn cardStrip(g: *adw.PreferencesGroup, title: [:0]const u8) *gtk.Box {
    const column = gtk.Box.new(.vertical, 8);
    column.as(gtk.Widget).addCssClass("settings-cards");
    const heading = gtk.Label.new(title.ptr);
    heading.setXalign(0);
    heading.as(gtk.Widget).addCssClass("settings-cards-title");
    column.append(heading.as(gtk.Widget));
    // The cards share the row's whole width evenly.
    const strip = gtk.Box.new(.horizontal, 10);
    strip.setHomogeneous(1);
    column.append(strip.as(gtk.Widget));
    plainRow(g, column.as(gtk.Widget));
    return strip;
}

/// One card: a drawing with its name under it, lit while it is the one picked.
fn pickCard(ctx: *Ctx, kind: art.Art, label: [:0]const u8) *gtk.ToggleButton {
    const b = gtk.ToggleButton.new();
    const column = gtk.Box.new(.vertical, 6);
    const picture = keepDrawing(ctx, art.card(kind, 104, 68));
    picture.setHexpand(1);
    column.append(picture);
    const name = gtk.Label.new(label.ptr);
    column.append(name.as(gtk.Widget));
    b.as(gtk.Button).setChild(column.as(gtk.Widget));
    b.as(gtk.Widget).addCssClass("pick-card");
    b.as(gtk.Widget).setHexpand(1);
    b.as(gtk.Widget).addCssClass("flat");
    return b;
}

/// A choice among a few named things, each shown as a picture card.
fn cards(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, comptime E: type, field: *E, labels: []const [:0]const u8, pictures: []const art.Art, after: *const fn (*App) void) void {
    const sc = ctx.keep(Bound(E){ .ctx = ctx, .field = field, .after = after }) orelse return;
    const strip = cardStrip(g, title);
    var first: ?*gtk.ToggleButton = null;
    inline for (comptime std.enums.values(E), 0..) |value, i| {
        const b = pickCard(ctx, pictures[i], labels[i]);
        if (first) |fb| b.setGroup(fb) else first = b;
        b.setActive(@intFromBool(field.* == value));
        const Pick = struct {
            fn changed(btn: *gtk.ToggleButton, bound: *Bound(E)) callconv(.c) void {
                if (btn.getActive() == 0 or bound.field.* == value) return;
                bound.field.* = value;
                bound.changed();
            }
        };
        _ = gtk.ToggleButton.signals.toggled.connect(b, *Bound(E), &Pick.changed, sc, .{});
        strip.append(b.as(gtk.Widget));
    }
}

/// Two picture cards for an on-or-off setting whose two states each have a name.
fn boolCards(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, field: *bool, off: [:0]const u8, off_art: art.Art, on: [:0]const u8, on_art: art.Art, after: *const fn (*App) void) void {
    const sc = ctx.keep(Bound(bool){ .ctx = ctx, .field = field, .after = after }) orelse return;
    const strip = cardStrip(g, title);
    const off_card = pickCard(ctx, off_art, off);
    const on_card = pickCard(ctx, on_art, on);
    on_card.setGroup(off_card);
    (if (field.*) on_card else off_card).setActive(1);
    strip.append(off_card.as(gtk.Widget));
    strip.append(on_card.as(gtk.Widget));
    const H = struct {
        fn changed(btn: *gtk.ToggleButton, bound: *Bound(bool)) callconv(.c) void {
            const v = btn.getActive() != 0;
            if (v == bound.field.*) return;
            bound.field.* = v;
            bound.changed();
        }
    };
    _ = gtk.ToggleButton.signals.toggled.connect(on_card, *Bound(bool), &H.changed, sc, .{});
}

/// A live sample of the terminal at the top of a group.
fn sampleRow(ctx: *Ctx, g: *adw.PreferencesGroup, kind: art.Sample) void {
    const box = gtk.Box.new(.vertical, 0);
    box.as(gtk.Widget).addCssClass("settings-sample-row");
    box.append(keepDrawing(ctx, art.sample(kind)));
    plainRow(g, box.as(gtk.Widget));
}

/// A switch with the colored mark of the status it is about.
fn statusSwitch(ctx: *Ctx, g: *adw.PreferencesGroup, kind: art.Status, title: [:0]const u8, field: *bool) void {
    const row = adw.SwitchRow.new();
    row.as(adw.PreferencesRow).setTitle(title.ptr);
    row.as(adw.ActionRow).addPrefix(art.status(kind));
    row.setActive(@intFromBool(field.*));
    g.add(row.as(gtk.Widget));
    const t = ctx.keep(Bound(bool){ .ctx = ctx, .field = field, .after = null }) orelse return;
    _ = gobject.Object.signals.notify.connect(row, *Bound(bool), &toggled, t, .{ .detail = "active" });
}

/// A button for the end of a row.
fn rowButton(label: [:0]const u8) *gtk.Button {
    const b = gtk.Button.newWithLabel(label.ptr);
    b.as(gtk.Widget).addCssClass("flat");
    b.as(gtk.Widget).setValign(.center);
    return b;
}

/// A switch bound to one of the settings, with an optional follow-up when it changes.
fn switchRow(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, field: *bool, after: ?*const fn (*App) void) void {
    _ = addSwitch(ctx, g, title, null, field, after);
}

/// A switch with a line under its title saying what it does.
fn noteSwitchRow(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, note: [:0]const u8, field: *bool, after: ?*const fn (*App) void) void {
    _ = addSwitch(ctx, g, title, note, field, after);
}

fn addSwitch(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, note: ?[:0]const u8, field: *bool, after: ?*const fn (*App) void) *gtk.Widget {
    const row = adw.SwitchRow.new();
    row.as(adw.PreferencesRow).setTitle(title.ptr);
    if (note) |text| row.as(adw.ActionRow).setSubtitle(text.ptr);
    row.setActive(@intFromBool(field.*));
    g.add(row.as(gtk.Widget));
    if (ctx.keep(Bound(bool){ .ctx = ctx, .field = field, .after = after })) |t| {
        _ = gobject.Object.signals.notify.connect(row, *Bound(bool), &toggled, t, .{ .detail = "active" });
    }
    return row.as(gtk.Widget);
}

fn toggled(row: *adw.SwitchRow, _: *gobject.ParamSpec, t: *Bound(bool)) callconv(.c) void {
    const on = row.getActive() != 0;
    if (on == t.field.*) return;
    t.field.* = on;
    t.changed();
}

/// A number spinner bound to one of the settings, applied as it changes.
fn numberRow(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, field: *f64, min: f64, max: f64, step: f64, digits: c_uint, after: *const fn (*App) void) void {
    const row = adw.SpinRow.newWithRange(min, max, step);
    row.as(adw.PreferencesRow).setTitle(title.ptr);
    row.setDigits(digits);
    row.setValue(field.*);
    g.add(row.as(gtk.Widget));
    const n = ctx.keep(Bound(f64){ .ctx = ctx, .field = field, .after = after }) orelse return;
    _ = gobject.Object.signals.notify.connect(row, *Bound(f64), &numberChanged, n, .{ .detail = "value" });
}

fn numberChanged(row: *adw.SpinRow, _: *gobject.ParamSpec, n: *Bound(f64)) callconv(.c) void {
    const v = row.getValue();
    if (v == n.field.*) return;
    n.field.* = v;
    n.changed();
}

/// A 20 to 100 percent spinner for an opacity, stored as 0.2 to 1.
fn percentRow(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, field: *f64) void {
    rangePercentRow(ctx, g, title, field, 20, 100);
}

fn rangePercentRow(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, field: *f64, min: f64, max: f64) void {
    const row = adw.SpinRow.newWithRange(min, max, 5);
    row.as(adw.PreferencesRow).setTitle(title.ptr);
    row.setValue(@round(field.* * 100));
    g.add(row.as(gtk.Widget));
    const n = ctx.keep(Bound(f64){ .ctx = ctx, .field = field, .after = App.applyLook }) orelse return;
    _ = gobject.Object.signals.notify.connect(row, *Bound(f64), &percentChanged, n, .{ .detail = "value" });
}

fn percentChanged(row: *adw.SpinRow, _: *gobject.ParamSpec, n: *Bound(f64)) callconv(.c) void {
    const v = row.getValue() / 100;
    if (v == n.field.*) return;
    n.field.* = v;
    n.changed();
}

/// A color setting: a picked color, or none (0) for the default that `reset` names.
fn colorPicker(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, field: *u32, reset: [:0]const u8, after: *const fn (*App) void) void {
    const row = adw.ActionRow.new();
    row.as(adw.PreferencesRow).setTitle(title.ptr);
    const button = gtk.ColorDialogButton.new(gtk.ColorDialog.new());
    button.as(gtk.Widget).setValign(.center);
    if (field.* != 0) button.setRgba(&Rgb.of(field.*).rgba());
    const default = rowButton(reset);
    row.addSuffix(default.as(gtk.Widget));
    row.addSuffix(button.as(gtk.Widget));
    g.add(row.as(gtk.Widget));
    const cc = ctx.keep(Bound(u32){ .ctx = ctx, .field = field, .after = after }) orelse return;
    const H = struct {
        fn picked(b: *gtk.ColorDialogButton, _: *gobject.ParamSpec, x: *Bound(u32)) callconv(.c) void {
            // Pure black is kept as the next shade up, since 0 means the default.
            const c = @max(Rgb.fromRgba(b.getRgba()).pack(), 1);
            if (c == x.field.*) return;
            x.field.* = c;
            x.changed();
        }
        fn cleared(_: *gtk.Button, x: *Bound(u32)) callconv(.c) void {
            x.field.* = 0;
            x.changed();
        }
    };
    _ = gobject.Object.signals.notify.connect(button, *Bound(u32), &H.picked, cc, .{ .detail = "rgba" });
    _ = gtk.Button.signals.clicked.connect(default, *Bound(u32), &H.cleared, cc, .{});
}

/// Segmented buttons for an enum setting, like Rex's Comfortable / Compact.
fn segments(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, comptime E: type, field: *E, labels: []const [:0]const u8, after: *const fn (*App) void) void {
    const sc = ctx.keep(Bound(E){ .ctx = ctx, .field = field, .after = after }) orelse return;
    const box = segmentBox(g, title);
    var first: ?*gtk.ToggleButton = null;
    inline for (comptime std.enums.values(E), 0..) |value, i| {
        const b = gtk.ToggleButton.newWithLabel(labels[i].ptr);
        if (first) |fb| b.setGroup(fb) else first = b;
        b.setActive(@intFromBool(field.* == value));
        const Seg = struct {
            fn changed(btn: *gtk.ToggleButton, s: *Bound(E)) callconv(.c) void {
                if (btn.getActive() == 0 or s.field.* == value) return;
                s.field.* = value;
                s.changed();
            }
        };
        _ = gtk.ToggleButton.signals.toggled.connect(b, *Bound(E), &Seg.changed, sc, .{});
        box.append(b.as(gtk.Widget));
    }
}

fn segmentBox(g: *adw.PreferencesGroup, title: [:0]const u8) *gtk.Box {
    const row = adw.ActionRow.new();
    row.as(adw.PreferencesRow).setTitle(title.ptr);
    const box = gtk.Box.new(.horizontal, 0);
    box.as(gtk.Widget).addCssClass("linked");
    box.as(gtk.Widget).setValign(.center);
    row.addSuffix(box.as(gtk.Widget));
    g.add(row.as(gtk.Widget));
    return box;
}

/// Sets a row's title or subtitle from text that isn't zero-terminated.
fn setRowText(row: *adw.ActionRow, title: ?[]const u8, subtitle: ?[]const u8) void {
    if (title) |t| if (gpa.dupeSentinel(u8, t, 0)) |z| {
        defer gpa.free(z);
        row.as(adw.PreferencesRow).setTitle(z.ptr);
    } else |_| {};
    if (subtitle) |t| if (gpa.dupeSentinel(u8, t, 0)) |z| {
        defer gpa.free(z);
        row.setSubtitle(z.ptr);
    } else |_| {};
}

// Server.

/// Laid out as the Rex app lays it out: the server and its address, its Tailscale device, then
/// how this computer appears to Rex.
fn serverPage(ctx: *Ctx) *gtk.Widget {
    const p = page();
    const a = ctx.app;
    @import("../app/server_panel.zig").build(p, a);
    ctx.server_page = p;

    const info = group(p, "Client Info");
    const label = adw.EntryRow.new();
    label.as(adw.PreferencesRow).setTitle("Label");
    if (gpa.dupeSentinel(u8, if (settings.current.client_label.len > 0) settings.current.client_label else std.mem.span(glib.getHostName()), 0)) |current| {
        defer gpa.free(current);
        label.as(gtk.Editable).setText(current.ptr);
    } else |_| {}
    label.setShowApplyButton(1);
    _ = adw.EntryRow.signals.apply.connect(label, *Ctx, &labelApplied, ctx, .{});
    info.add(label.as(gtk.Widget));
    switchRow(ctx, info, "Remote Control", &settings.current.remote_control, null);

    const agents = @import("../app/manage.zig").agentsGroup(p, a);
    switchRow(ctx, agents, "Keep this computer awake while an agent is working", &settings.current.keep_awake_while_working, App.awakeChanged);
    const more = group(p, "Help");
    inline for (.{ .{ "Diagnostics", "client.diagnostics" }, .{ "Welcome pages", "client.onboarding" } }) |e| {
        const row = adw.ActionRow.new();
        row.as(adw.PreferencesRow).setTitle(e[0]);
        const open_button = rowButton("Open");
        const H = struct {
            fn run(_: *gtk.Button, cx: *Ctx) callconv(.c) void {
                if (cx.app.current) |h| _ = App.perform(h, e[1], null, null);
            }
        };
        _ = gtk.Button.signals.clicked.connect(open_button, *Ctx, &H.run, ctx, .{});
        row.addSuffix(open_button.as(gtk.Widget));
        more.add(row.as(gtk.Widget));
    }
    return p.as(gtk.Widget);
}

fn editorApplied(row: *adw.EntryRow, _: *Ctx) callconv(.c) void {
    settings.setString(&settings.current.editor_command, std.mem.trim(u8, std.mem.span(row.as(gtk.Editable).getText()), " "));
}

fn labelApplied(row: *adw.EntryRow, _: *Ctx) callconv(.c) void {
    settings.setString(&settings.current.client_label, std.mem.trim(u8, std.mem.span(row.as(gtk.Editable).getText()), " "));
}

// Interface.

fn interfacePage(ctx: *Ctx) *gtk.Widget {
    const p = page();
    const window = group(p, "Window");
    switchRow(ctx, window, "Show window on launch", &settings.current.show_on_launch, null);
    switchRow(ctx, window, "Window buttons", &settings.current.window_buttons, App.windowButtonsChanged);
    switchRow(ctx, window, "Unread badge", &settings.current.unread_badge, null);
    numberRow(ctx, window, "Sidebar text size", &settings.current.sidebar_text_scale, 0.8, 1.4, 0.05, 2, App.applyLook);

    const tabs = group(p, "Tabs");
    cards(ctx, tabs, "Tab style", settings.TabPosition, &settings.current.tab_position, &.{ "Left Side", "Right Side", "Above" }, &.{ .tabs_left, .tabs_right, .tabs_above }, App.tabsChanged);
    switchRow(ctx, tabs, "Fill available space", &settings.current.tab_fill, App.tabsChanged);
    switchRow(ctx, tabs, "Show each process", &settings.current.tab_processes, App.tabsChanged);

    const panes = group(p, "Panes");
    const Tight = struct {
        fn apply(app: *App) void {
            app.setTight(settings.current.tight);
        }
    };
    boolCards(ctx, panes, "Pane style", &settings.current.tight, "Comfortable", .panes_roomy, "Compact", .panes_compact, Tight.apply);
    switchRow(ctx, panes, "Show pane headers", &settings.current.show_headers, App.headersChanged);
    switchRow(ctx, panes, "Use color for program icons", &settings.current.brand_icons, App.redrawAll);
    switchRow(ctx, panes, "Match program backgrounds", &settings.current.match_program_bg, App.applyLook);
    switchRow(ctx, panes, "Autobalance splits", &settings.current.autobalance, null);

    const focus = group(p, "Focus");
    switchRow(ctx, focus, "Focus follows mouse", &settings.current.focus_follows_mouse, null);
    rangePercentRow(ctx, focus, "Fade inactive panes", &settings.current.fade_inactive, 0, 60);
    switchRow(ctx, focus, "Fade panes for inactive windows", &settings.current.fade_inactive_window, App.redrawAllPub);

    const hl = group(p, "Active Pane Highlight");
    switchRow(ctx, hl, "Show border on active pane", &settings.current.highlight_border, App.applyLook);
    switchRow(ctx, hl, "Animate active pane highlight", &settings.current.highlight_animate, App.applyLook);
    rangePercentRow(ctx, hl, "Highlight opacity", &settings.current.highlight_opacity, 10, 100);
    colorPicker(ctx, hl, "Highlight color", &settings.current.highlight_color, "Use Accent", App.applyLook);

    const trackpad = group(p, "Trackpad");
    switchRow(ctx, trackpad, "Trackpad gestures", &settings.current.trackpad_gestures, null);
    numberRow(ctx, trackpad, "Trackpad scroll speed", &settings.current.scroll_speed, 0.5, 5, 0.25, 2, App.redrawAllPub);

    const go = group(p, "Go to Anything");
    switchRow(ctx, go, "Show recently used paths", &settings.current.recent_paths_shown, null);
    return p.as(gtk.Widget);
}

// Effects.

/// What's drawn over and through the window: how much of the desktop shows through, and the
/// shaders, each with its sliders.
fn effectsPage(ctx: *Ctx) *gtk.Widget {
    const p = page();
    // Each is one layer: the terminals aren't drawn over the window's own background.
    const mac = @import("builtin").os.tag == .macos;
    const see = group(p, "Transparency");
    percentRow(ctx, see, "Window", &settings.current.window_opacity);
    percentRow(ctx, see, "Terminals", &settings.current.terminal_opacity);
    switchRow(ctx, see, "Window background", &settings.current.window_background, App.applyLook);
    if (!mac) switchRow(ctx, see, "Sharp gaps", &settings.current.sharp_gaps, App.applyLook);
    noteSwitchRow(ctx, see, "See-through pop-ups", if (mac) "Hover cards, file peeks, menus and the activity panel" else "Hover cards, file peeks, menus and the activity panel. Best where the desktop blurs behind pop-ups, as Hyprland does with blur:popups", &settings.current.popup_glass, App.applyLook);
    // On Linux the desktop does any blurring, so there's nothing for Renux to switch.
    if (mac) switchRow(ctx, see, "Blur", &settings.current.blur, App.applyLook);
    shaderRow(ctx, p);
    return p.as(gtk.Widget);
}

// Themes.

/// A theme's card: the setting it stands for, and its colors, or none to follow the host.
const ThemePick = struct { ctx: *Ctx, value: [:0]const u8, colors: ?@import("../rex/stream.zig").Colors };

/// Fills a picker's list with every theme, and `ctx.theme_values` with the setting for each.
fn themeNames(ctx: *Ctx, list: *gtk.StringList) void {
    const values = &ctx.theme_values;
    values.clearRetainingCapacity();
    // A name goes in the list only once its value is in: the two stay in step.
    values.append(ctx.al(), ctx.al().dupeSentinel(u8, "", 0) catch return) catch return;
    list.append("Follow host");
    for (&themes.builtins) |*t| {
        const z = ctx.al().dupeSentinel(u8, t.name, 0) catch continue;
        values.append(ctx.al(), z) catch continue;
        list.append(z.ptr);
    }
    var custom: std.ArrayList([:0]u8) = .empty;
    defer {
        for (custom.items) |c| gpa.free(c);
        custom.deinit(gpa);
    }
    theme_editor.list(&custom);
    for (custom.items) |path| {
        const base = gpa.dupeSentinel(u8, std.fs.path.basename(path), 0) catch continue;
        defer gpa.free(base);
        const value = std.fmt.allocPrintSentinel(ctx.al(), "file:{s}", .{path}, 0) catch continue;
        values.append(ctx.al(), value) catch continue;
        list.append(base.ptr);
    }
}

/// The shaders: one each pane is drawn through, and one drawn once over the window at its
/// cursor. Each is none, one that comes with Renux, or the person's own file, which
/// settings.ini names. Under each, a slider for every number its file marks as adjustable.
fn shaderRow(ctx: *Ctx, p: *adw.PreferencesPage) void {
    const g = group(p, "Shaders");
    // What the pane shader is drawn on, shown while there is one to draw.
    const targets = group(p, "Pane Shader Draws On");
    const st = &settings.current;
    switchRow(ctx, targets, "Panes", &st.shade_panes, App.shaderTargetsChanged);
    switchRow(ctx, targets, "Sidebar", &st.shade_sidebar, App.shaderTargetsChanged);
    switchRow(ctx, targets, "Agent board", &st.shade_board, App.shaderTargetsChanged);
    inline for (.{ shader_mod.Kind.pane, shader_mod.Kind.cursor }) |kind| {
        const params = group(p, "");
        const ui = ctx.keep(ParamsUi{ .ctx = ctx, .kind = kind, .group = params, .targets = if (kind == .pane) targets.as(gtk.Widget) else null }) orelse return;
        shaderPicker(ctx, g, ui);
        ui.rebuild();
    }
}

const shader_mod = @import("../terminal/shader.zig");

fn programOf(kind: shader_mod.Kind) *shader_mod.Program {
    return switch (kind) {
        .pane => &shader_mod.pane,
        .cursor => &shader_mod.cursor,
    };
}

fn shaderPicker(ctx: *Ctx, g: *adw.PreferencesGroup, ui: *ParamsUi) void {
    const field = switch (ui.kind) {
        .pane => &settings.current.custom_shader,
        .cursor => &settings.current.cursor_shader,
    };
    var values: std.ArrayList([]const u8) = .empty;
    const list = gtk.StringList.new(null);
    defer list.as(gobject.Object).unref();
    values.append(ctx.al(), "") catch return;
    list.append("None");
    // Cursor shaders come with names that say so.
    for (shader_mod.bundledNames(ctx.al())) |name| {
        if (std.mem.startsWith(u8, name, "cursor-") != (ui.kind == .cursor)) continue;
        values.append(ctx.al(), name) catch return;
        var buf: [64]u8 = undefined;
        list.append(shaderTitle(&buf, name).ptr);
    }
    // A file of the person's own is listed too, while it's the one set.
    const current = field.*;
    const known = for (values.items) |v| {
        if (std.mem.eql(u8, v, current)) break true;
    } else false;
    if (!known) {
        values.append(ctx.al(), ctx.al().dupe(u8, current) catch return) catch return;
        var buf: [300]u8 = undefined;
        const base = current[if (std.mem.lastIndexOfScalar(u8, current, '/')) |i| i + 1 else 0..];
        const title: [:0]const u8 = std.fmt.bufPrintSentinel(&buf, "Your own: {s}", .{base}, 0) catch "Your own";
        list.append(title.ptr);
    }
    const row = adw.ComboRow.new();
    row.as(adw.PreferencesRow).setTitle(if (ui.kind == .pane) "Pane shader" else "Cursor shader");
    row.setModel(list.as(gio.ListModel));
    for (values.items, 0..) |v, i| if (std.mem.eql(u8, v, current)) row.setSelected(@intCast(i));
    g.add(row.as(gtk.Widget));
    const Picked = struct { ui: *ParamsUi, field: *[]u8, values: []const []const u8 };
    const choice = ctx.keep(Picked{ .ui = ui, .field = field, .values = values.items }) orelse return;
    const H = struct {
        fn changed(r: *adw.ComboRow, _: *gobject.ParamSpec, pk: *Picked) callconv(.c) void {
            const i = r.getSelected();
            if (i >= pk.values.len or std.mem.eql(u8, pk.values[i], pk.field.*)) return;
            settings.setString(pk.field, pk.values[i]);
            programOf(pk.ui.kind).reload();
            pk.ui.rebuild();
            pk.ui.ctx.app.applyLook();
            pk.ui.ctx.app.redrawAll();
        }
    };
    _ = gobject.Object.signals.notify.connect(row, *Picked, &H.changed, choice, .{ .detail = "selected" });
}

/// The sliders of one shader, made again when another shader is picked.
const ParamsUi = struct {
    ctx: *Ctx,
    kind: shader_mod.Kind,
    group: *adw.PreferencesGroup,
    rows: std.ArrayList(*gtk.Widget) = .empty,
    sliders: std.ArrayList(*Slider) = .empty,
    reset: ?*gtk.Button = null,
    /// For the pane shader: the switches for what it draws on, hidden while there is none.
    targets: ?*gtk.Widget = null,

    fn setting(ui: *const ParamsUi) []const u8 {
        return programOf(ui.kind).setting();
    }

    fn rebuild(ui: *ParamsUi) void {
        for (ui.rows.items) |r| ui.group.remove(r);
        ui.rows.clearRetainingCapacity();
        ui.sliders.clearRetainingCapacity();
        const s = ui.setting();
        if (ui.targets) |t| t.setVisible(@intFromBool(s.len > 0));
        const params = if (s.len == 0) &[_]shader_mod.Param{} else shader_mod.paramsOf(ui.ctx.al(), s);
        ui.group.as(gtk.Widget).setVisible(@intFromBool(params.len > 0));
        if (params.len == 0) return;
        var tb: [96]u8 = undefined;
        var nb: [64]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&tb, "{s} Settings", .{if (shader_mod.isBundledName(s)) shaderTitle(&nb, s) else "Shader"}, 0) catch "Shader Settings";
        ui.group.setTitle(title.ptr);
        if (ui.reset == null) {
            const b = rowButton("Reset");
            _ = gtk.Button.signals.clicked.connect(b, *ParamsUi, &resetClicked, ui, .{});
            ui.group.setHeaderSuffix(b.as(gtk.Widget));
            ui.reset = b;
        }
        for (params) |param| {
            const row = adw.ActionRow.new();
            var hb: [64]u8 = undefined;
            row.as(adw.PreferencesRow).setTitle(humanName(&hb, param.name).ptr);
            if (param.about.len > 0) if (ui.ctx.al().dupeSentinel(u8, param.about, 0)) |about| row.setSubtitle(about.ptr) else |_| {};
            const step: f64 = (param.max - param.min) / 100;
            const scale = gtk.Scale.newWithRange(.horizontal, param.min, param.max, step);
            scale.setDrawValue(1);
            scale.setDigits(if (param.max - param.min >= 10) 1 else 2);
            scale.setValuePos(.left);
            scale.as(gtk.Widget).setSizeRequest(220, -1);
            scale.as(gtk.Widget).setValign(.center);
            scale.as(gtk.Range).setValue(param.value);
            row.addSuffix(scale.as(gtk.Widget));
            ui.group.add(row.as(gtk.Widget));
            ui.rows.append(ui.ctx.al(), row.as(gtk.Widget)) catch return;
            const slider = ui.ctx.keep(Slider{ .ui = ui, .name = param.name, .default = param.default, .scale = scale }) orelse return;
            ui.sliders.append(ui.ctx.al(), slider) catch return;
            _ = gtk.Range.signals.value_changed.connect(scale.as(gtk.Range), *Slider, &Slider.changed, slider, .{});
        }
    }

    fn resetClicked(_: *gtk.Button, ui: *ParamsUi) callconv(.c) void {
        for (ui.sliders.items) |sl| sl.scale.as(gtk.Range).setValue(sl.default);
    }
};

const Slider = struct {
    ui: *ParamsUi,
    name: []const u8,
    default: f32,
    scale: *gtk.Scale,

    fn changed(r: *gtk.Range, sl: *Slider) callconv(.c) void {
        const v: f32 = @floatCast(r.getValue());
        // Back at the shader's own value, the slider keeps nothing of its own.
        const own = @abs(v - sl.default) < 0.00005;
        shader_mod.setOverride(sl.ui.setting(), sl.name, if (own) null else v);
        programOf(sl.ui.kind).reload();
        sl.ui.ctx.app.redrawAll();
    }
};

/// A shader's constant as a title: MIN_JUMP is Min jump.
fn humanName(buf: []u8, name: []const u8) [:0]const u8 {
    const n = @min(name.len, buf.len - 1);
    for (name[0..n], 0..) |ch, i| buf[i] = if (ch == '_') ' ' else if (i == 0) std.ascii.toUpper(ch) else std.ascii.toLower(ch);
    buf[n] = 0;
    return buf[0..n :0];
}

/// A bundled shader's name as a title: crt is CRT, cursor-trail is Cursor trail.
fn shaderTitle(buf: []u8, name: []const u8) [:0]const u8 {
    // Initialisms keep their capitals.
    for ([_][2][:0]const u8{ .{ "crt", "CRT" }, .{ "vhs", "VHS" }, .{ "lcd", "LCD" } }) |pair| {
        if (std.mem.eql(u8, name, pair[0])) return pair[1];
    }
    const n = @min(name.len, buf.len - 1);
    for (name[0..n], 0..) |ch, i| buf[i] = if (ch == '-') ' ' else if (i == 0) std.ascii.toUpper(ch) else ch;
    buf[n] = 0;
    return buf[0..n :0];
}

const Slot = struct { ctx: *Ctx, field: *[]u8 };

/// A drop-down of every theme, for the light or the dark appearance.
fn slotRow(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, field: *[]u8) void {
    const list = gtk.StringList.new(null);
    themeNames(ctx, list);
    const row = adw.ComboRow.new();
    row.as(adw.PreferencesRow).setTitle(title.ptr);
    row.setModel(list.as(gio.ListModel));
    list.as(gobject.Object).unref();
    for (ctx.theme_values.items, 0..) |v, i| if (std.mem.eql(u8, v, field.*)) row.setSelected(@intCast(i));
    g.add(row.as(gtk.Widget));
    const slot = ctx.keep(Slot{ .ctx = ctx, .field = field }) orelse return;
    const H = struct {
        fn picked(r: *adw.ComboRow, _: *gobject.ParamSpec, sl: *Slot) callconv(.c) void {
            const values = sl.ctx.theme_values.items;
            const i = r.getSelected();
            if (i >= values.len or std.mem.eql(u8, values[i], sl.field.*)) return;
            settings.setString(sl.field, values[i]);
            sl.ctx.app.themeChanged();
        }
    };
    _ = gobject.Object.signals.notify.connect(row, *Slot, &H.picked, slot, .{ .detail = "selected" });
}

fn customThemes(ctx: *Ctx, p: *adw.PreferencesPage) void {
    const g = group(p, "Custom Themes");
    const new_button = rowButton("New Theme");
    g.setHeaderSuffix(new_button.as(gtk.Widget));
    _ = gtk.Button.signals.clicked.connect(new_button, *Ctx, &newTheme, ctx, .{});
    var custom: std.ArrayList([:0]u8) = .empty;
    defer {
        for (custom.items) |c| gpa.free(c);
        custom.deinit(gpa);
    }
    theme_editor.list(&custom);
    if (custom.items.len == 0) {
        const row = adw.ActionRow.new();
        row.as(adw.PreferencesRow).setTitle("No custom themes");
        g.add(row.as(gtk.Widget));
    }
    for (custom.items) |path| {
        const row = adw.ActionRow.new();
        setRowText(row, std.fs.path.basename(path), null);
        const edit = rowButton("Edit");
        const del = gtk.Button.newFromIconName("user-trash-symbolic");
        del.as(gtk.Widget).addCssClass("flat");
        del.as(gtk.Widget).setValign(.center);
        del.as(gtk.Widget).setTooltipText("Delete this theme");
        const use = rowButton("Use");
        row.addSuffix(use.as(gtk.Widget));
        row.addSuffix(edit.as(gtk.Widget));
        row.addSuffix(del.as(gtk.Widget));
        g.add(row.as(gtk.Widget));
        const ct = ctx.keep(CustomTheme{
            .ctx = ctx,
            .path = ctx.al().dupeSentinel(u8, path, 0) catch continue,
            .value = std.fmt.allocPrintSentinel(ctx.al(), "file:{s}", .{path}, 0) catch continue,
        }) orelse continue;
        _ = gtk.Button.signals.clicked.connect(edit, *CustomTheme, &editTheme, ct, .{});
        _ = gtk.Button.signals.clicked.connect(del, *CustomTheme, &deleteTheme, ct, .{});
        _ = gtk.Button.signals.clicked.connect(use, *CustomTheme, &useTheme, ct, .{});
    }
}

const CustomTheme = struct { ctx: *Ctx, path: [:0]u8, value: [:0]u8 };

/// Points every theme setting that names `old` (the main theme, the light one, the dark one) at
/// `new` instead. Returns whether any did.
pub fn retarget(old: []const u8, new: []const u8) bool {
    var any = false;
    const st = &settings.current;
    for ([_]*[]u8{ &st.theme, &st.theme_light, &st.theme_dark }) |slot| {
        if (!std.mem.eql(u8, slot.*, old)) continue;
        settings.setString(slot, new);
        any = true;
    }
    return any;
}

/// The theme editor saved a theme. A new one becomes the theme in use; one that was renamed
/// keeps every place it was picked for.
fn themeSaved(data: *anyopaque, old: ?[]const u8, path: []const u8) void {
    const app: *App = @ptrCast(@alignCast(data));
    const value = std.fmt.allocPrint(gpa, "file:{s}", .{path}) catch return;
    defer gpa.free(value);
    if (old) |o| {
        if (!std.mem.eql(u8, o, path)) if (std.fmt.allocPrint(gpa, "file:{s}", .{o})) |was| {
            defer gpa.free(was);
            _ = retarget(was, value);
        } else |_| {};
    } else settings.setString(&settings.current.theme, value);
    // Also for a theme edited in place: its colors changed under the same name.
    app.themeChanged();
    if (open_ctx) |ctx| rebuildThemes(ctx);
}

fn newTheme(_: *gtk.Button, ctx: *Ctx) callconv(.c) void {
    const start = themes.active orelse (if (ctx.app.server) |s| s.host_colors else null) orelse @import("../rex/stream.zig").Colors{};
    theme_editor.open(ctx.dialog.as(gtk.Widget), null, start, ctx.app, &themeSaved);
}

fn editTheme(_: *gtk.Button, ct: *CustomTheme) callconv(.c) void {
    theme_editor.open(ct.ctx.dialog.as(gtk.Widget), ct.path, .{}, ct.ctx.app, &themeSaved);
}

fn useTheme(_: *gtk.Button, ct: *CustomTheme) callconv(.c) void {
    settings.setString(&settings.current.theme, ct.value);
    ct.ctx.app.themeChanged();
    rebuildThemes(ct.ctx);
}

fn deleteTheme(_: *gtk.Button, ct: *CustomTheme) callconv(.c) void {
    _ = glib.unlink(ct.path.ptr);
    // Wherever it was picked goes back to following the host.
    if (retarget(ct.value, "")) ct.ctx.app.themeChanged();
    rebuildThemes(ct.ctx);
}

/// Builds the Themes page again, after a custom theme comes or goes.
fn rebuildThemes(ctx: *Ctx) void {
    const stack = ctx.stack;
    const index = comptime for (sections, 0..) |sec, i| {
        if (std.mem.eql(u8, sec.title, "Themes")) break i;
    } else unreachable;
    // Not built yet: it will be made from the settings as they are when it's first shown.
    if (!ctx.built[index]) return;
    const shown = if (stack.getVisibleChildName()) |n| std.mem.eql(u8, std.mem.span(n), "Themes") else false;
    if (stack.getChildByName("Themes")) |old| stack.remove(old);
    _ = stack.addNamed(themesPage(ctx), "Themes");
    if (shown) stack.setVisibleChildName("Themes");
}

fn themesPage(ctx: *Ctx) *gtk.Widget {
    const p = page();
    const look = group(p, "Appearance");
    cards(ctx, look, "Color scheme", settings.ColorScheme, &settings.current.color_scheme, &.{ "Auto", "Light", "Dark" }, &.{ .scheme_auto, .scheme_light, .scheme_dark }, App.themeChanged);
    switchRow(ctx, look, "Separate light and dark themes", &settings.current.theme_follow_system, App.themeChanged);
    switchRow(ctx, look, "Use colors from system theme", &settings.current.desktop_colors, App.desktopColorsChanged);
    slotRow(ctx, look, "Light theme", &settings.current.theme_light);
    slotRow(ctx, look, "Dark theme", &settings.current.theme_dark);
    iconRows(ctx, p);
    const hover = group(p, "Window Hover Card");
    cards(ctx, hover, "Style", settings.HoverCard, &settings.current.hover_card, &.{ "List", "Layout", "Peek", "Timeline" }, &.{ .hover_list, .hover_map, .hover_peek, .hover_timeline }, App.redrawAll);
    themeGrid(ctx, p);
    customThemes(ctx, p);
    const imp = group(p, "Import Theme");
    const row = adw.ActionRow.new();
    row.as(adw.PreferencesRow).setTitle("Import a Ghostty theme file");
    const b = gtk.Button.newWithLabel("Import");
    b.as(gtk.Widget).setValign(.center);
    _ = gtk.Button.signals.clicked.connect(b, *Ctx, &importClicked, ctx, .{});
    row.addSuffix(b.as(gtk.Widget));
    imp.add(row.as(gtk.Widget));
    return p.as(gtk.Widget);
}

/// How program icons look: with a tile or without, the tile's shape and the three parts of
/// its finish, under a picture of the icons as they were when the window opened and as they
/// are now.
fn iconRows(ctx: *Ctx, p: *adw.PreferencesPage) void {
    const g = group(p, "Program Icons");
    const box = gtk.Box.new(.vertical, 0);
    box.as(gtk.Widget).addCssClass("settings-sample-row");
    const sample = keepDrawing(ctx, art.iconSample());
    ctx.icon_sample = sample;
    box.append(sample);
    plainRow(g, box.as(gtk.Widget));
    const custom = adw.ActionRow.new();
    custom.as(adw.PreferencesRow).setTitle("Custom program icons");
    custom.setSubtitle("Add an SVG named for the command, like pi.svg. To set its tile color, add a line like pi 8B5CF6 to colors.txt.");
    const open_folder = rowButton("Open Folder");
    _ = gtk.Button.signals.clicked.connect(open_folder, *Ctx, &openIconFolder, ctx, .{});
    custom.addSuffix(open_folder.as(gtk.Widget));
    g.add(custom.as(gtk.Widget));
    switchRow(ctx, g, "Icon backgrounds", &settings.current.icon_backgrounds, App.iconsChanged);
    segments(ctx, g, "Shape", settings.IconShape, &settings.current.icon_shape, &.{ "Wide", "Square" }, App.iconsChanged);
    stackRow(ctx, g);
    const finish = ctx.keep(IconFinish{}) orelse return;
    finish.sliders[0] = finishRow(ctx, g, "Gradient", "icon_gradient", 40);
    finish.sliders[1] = finishRow(ctx, g, "Rim light", "icon_rim", 70);
    finish.sliders[2] = finishRow(ctx, g, "Gloss", "icon_gloss", 50);
    const reset = rowButton("Reset");
    _ = gtk.Button.signals.clicked.connect(reset, *IconFinish, &IconFinish.reset, finish, .{});
    g.setHeaderSuffix(reset.as(gtk.Widget));
}

fn openIconFolder(_: *gtk.Button, ctx: *Ctx) callconv(.c) void {
    const path = @import("../icons/programs.zig").iconFolder() orelse return;
    defer gpa.free(path);
    if (glib.mkdirWithParents(path.ptr, 0o700) != 0) return ctx.app.toast("Couldn't create the program icons folder");
    const folder = gio.File.newForPath(path.ptr);
    defer folder.as(gobject.Object).unref();
    const launcher = gtk.FileLauncher.new(folder);
    defer launcher.unref();
    launcher.launch(ctx.app.window.as(gtk.Window), null, null, null);
}

/// How many of a window's other panes show as tiles behind its own: a slider from none to
/// three, with a mark at each.
fn stackRow(ctx: *Ctx, g: *adw.PreferencesGroup) void {
    const row = adw.ActionRow.new();
    row.as(adw.PreferencesRow).setTitle("Tiles behind");
    const scale = gtk.Scale.newWithRange(.horizontal, 0, 3, 1);
    scale.setDrawValue(1);
    scale.setDigits(0);
    scale.setValuePos(.left);
    for (0..4) |i| scale.addMark(@floatFromInt(i), .bottom, null);
    scale.as(gtk.Range).setRoundDigits(0);
    scale.as(gtk.Widget).setSizeRequest(220, -1);
    scale.as(gtk.Widget).setValign(.center);
    scale.as(gtk.Range).setValue(@round(settings.current.icon_stack));
    row.addSuffix(scale.as(gtk.Widget));
    g.add(row.as(gtk.Widget));
    const bound = ctx.keep(Bound(f64){ .ctx = ctx, .field = &settings.current.icon_stack, .after = App.iconsChanged }) orelse return;
    const H = struct {
        fn changed(r: *gtk.Range, b: *Bound(f64)) callconv(.c) void {
            const v = @round(r.getValue());
            if (v == b.field.*) return;
            b.field.* = v;
            b.changed();
        }
    };
    _ = gtk.Range.signals.value_changed.connect(scale.as(gtk.Range), *Bound(f64), &H.changed, bound, .{});
}

/// The three sliders of the tiles' finish, each with the value it starts from.
const IconFinish = struct {
    sliders: [3]?FinishSlider = @splat(null),

    fn reset(_: *gtk.Button, f: *IconFinish) callconv(.c) void {
        for (f.sliders) |s| if (s) |slider| slider.scale.as(gtk.Range).setValue(slider.default);
    }
};

const FinishSlider = struct { scale: *gtk.Scale, default: f64 };

/// A slider from 0 to `max` for one part of the finish, kept as a share: 22 is 0.22.
fn finishRow(ctx: *Ctx, g: *adw.PreferencesGroup, title: [:0]const u8, comptime field: []const u8, max: f64) ?FinishSlider {
    const row = adw.ActionRow.new();
    row.as(adw.PreferencesRow).setTitle(title.ptr);
    const scale = gtk.Scale.newWithRange(.horizontal, 0, max, 1);
    scale.setDrawValue(1);
    scale.setDigits(0);
    scale.setValuePos(.left);
    scale.as(gtk.Widget).setSizeRequest(220, -1);
    scale.as(gtk.Widget).setValign(.center);
    scale.as(gtk.Range).setValue(@round(@field(settings.current, field) * 100));
    row.addSuffix(scale.as(gtk.Widget));
    g.add(row.as(gtk.Widget));
    const bound = ctx.keep(Bound(f64){ .ctx = ctx, .field = &@field(settings.current, field), .after = App.iconsChanged }) orelse return null;
    const H = struct {
        fn changed(r: *gtk.Range, b: *Bound(f64)) callconv(.c) void {
            const v = r.getValue() / 100;
            if (v == b.field.*) return;
            b.field.* = v;
            b.changed();
        }
    };
    _ = gtk.Range.signals.value_changed.connect(scale.as(gtk.Range), *Bound(f64), &H.changed, bound, .{});
    const default: f64 = comptime std.meta.fieldInfo(settings.Settings, @field(std.meta.FieldEnum(settings.Settings), field)).attrs.defaultValue(f64).?;
    return .{ .scale = scale, .default = @round(default * 100) };
}

/// The terminal themes as cards in rows and columns, as many to a row as fit: following the
/// host, the built-in ones, then the custom ones and any theme file in use. Each card is a
/// small picture of the theme: its background, text, a folder in its blue, its cursor and
/// its colors.
fn themeGrid(ctx: *Ctx, p: *adw.PreferencesPage) void {
    const g = group(p, "Terminal Theme");
    const flow = gtk.FlowBox.new();
    flow.setSelectionMode(.none);
    flow.setHomogeneous(1);
    flow.setMinChildrenPerLine(2);
    flow.setMaxChildrenPerLine(4);
    flow.setColumnSpacing(6);
    flow.setRowSpacing(6);
    flow.as(gtk.Widget).addCssClass("theme-grid");
    plainRow(g, flow.as(gtk.Widget));
    var first: ?*gtk.ToggleButton = null;
    themeCard(ctx, flow, &first, "Follow host", "");
    for (&themes.builtins) |*t| themeCard(ctx, flow, &first, t.name, t.name);
    var custom: std.ArrayList([:0]u8) = .empty;
    defer {
        for (custom.items) |c| gpa.free(c);
        custom.deinit(gpa);
    }
    theme_editor.list(&custom);
    var listed = !std.mem.startsWith(u8, settings.current.theme, "file:");
    for (custom.items) |path| {
        var buf: [1100]u8 = undefined;
        const value = std.fmt.bufPrint(&buf, "file:{s}", .{path}) catch continue;
        if (std.mem.eql(u8, value, settings.current.theme)) listed = true;
        themeCard(ctx, flow, &first, std.fs.path.stem(path), value);
    }
    // A theme file from elsewhere, such as an imported one, while it is the one in use.
    if (!listed) themeCard(ctx, flow, &first, std.fs.path.stem(settings.current.theme["file:".len..]), settings.current.theme);
}

fn themeCard(ctx: *Ctx, flow: *gtk.FlowBox, first: *?*gtk.ToggleButton, title: []const u8, value: []const u8) void {
    const pick = ctx.keep(ThemePick{ .ctx = ctx, .value = ctx.al().dupeSentinel(u8, value, 0) catch return, .colors = themes.resolve(value) }) orelse return;
    const b = gtk.ToggleButton.new();
    const column = gtk.Box.new(.vertical, 6);
    const picture = gtk.DrawingArea.new();
    picture.setContentWidth(theme_card_w);
    picture.setContentHeight(theme_card_h);
    picture.as(gtk.Widget).setHalign(.center);
    picture.setDrawFunc(&drawThemeCard, pick, null);
    column.append(picture.as(gtk.Widget));
    const name = gtk.Label.new(null);
    if (ctx.al().dupeSentinel(u8, title, 0)) |z| name.setText(z.ptr) else |_| {}
    name.setEllipsize(.end);
    name.setMaxWidthChars(13);
    column.append(name.as(gtk.Widget));
    b.as(gtk.Button).setChild(column.as(gtk.Widget));
    b.as(gtk.Widget).addCssClass("pick-card");
    b.as(gtk.Widget).addCssClass("flat");
    if (first.*) |f| b.setGroup(f) else first.* = b;
    b.setActive(@intFromBool(std.mem.eql(u8, settings.current.theme, value)));
    _ = gtk.ToggleButton.signals.toggled.connect(b, *ThemePick, &themePicked, pick, .{});
    flow.insert(b.as(gtk.Widget), -1);
    // The card is what takes the keyboard, not the cell the grid wraps it in.
    if (b.as(gtk.Widget).getParent()) |cell| cell.setFocusable(0);
}

fn themePicked(b: *gtk.ToggleButton, pick: *ThemePick) callconv(.c) void {
    if (b.getActive() == 0 or std.mem.eql(u8, settings.current.theme, pick.value)) return;
    settings.setString(&settings.current.theme, pick.value);
    pick.ctx.app.themeChanged();
    redrawArt(pick.ctx);
}

const theme_card_w = 116;
const theme_card_h = 62;

fn drawThemeCard(area: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const pick: *const ThemePick = @ptrCast(@alignCast(data.?));
    const widget = area.as(gtk.Widget);
    if (pick.colors) |c| return themeFace(cr, widget, c);
    // Following the host has no colors of its own: a dark terminal on one side of a slanted
    // line and a light one on the other.
    const dark = themes.colorsOf(.{ .name = "", .bg = 0x1d1d21, .fg = 0xe6e6e6, .cursor = 0xe6e6e6, .ansi = .{ 0x2a2a2e, 0xff6b6b, 0x7bd88f, 0xf5c065, 0x6ea8fe, 0xc79bf2, 0x5fd1c9, 0xd0d0d6, 0x6c6c75, 0xff6b6b, 0x7bd88f, 0xf5c065, 0x6ea8fe, 0xc79bf2, 0x5fd1c9, 0xffffff } });
    const light = themes.colorsOf(.{ .name = "", .bg = 0xf4f4f6, .fg = 0x2a2a2e, .cursor = 0x2a2a2e, .ansi = .{ 0x2a2a2e, 0xd64545, 0x2f9e55, 0xb7791f, 0x2f6fdd, 0x8e57c9, 0x1f8f88, 0xb8b8c0, 0x6c6c75, 0xd64545, 0x2f9e55, 0xb7791f, 0x2f6fdd, 0x8e57c9, 0x1f8f88, 0xffffff } });
    themeFace(cr, widget, dark);
    const w: f64 = theme_card_w;
    const h: f64 = theme_card_h;
    cr.save();
    cr.moveTo(w * 0.62, 0);
    cr.lineTo(w, 0);
    cr.lineTo(w, h);
    cr.lineTo(w * 0.38, h);
    cr.closePath();
    cr.clip();
    themeFace(cr, widget, light);
    cr.restore();
}

/// A theme in miniature: "Aa" in its text color on its background, a folder's name on a chip
/// of its blue, its cursor, and its first eight colors as dots.
fn themeFace(cr: *cairo.Context, widget: *gtk.Widget, c: @import("../rex/stream.zig").Colors) void {
    const w: f64 = theme_card_w;
    const h: f64 = theme_card_h;
    const palette = c.palette orelse @import("../rex/stream.zig").builtin_palette;
    const fg = c.fg & 0xffffff;
    const blue = palette[4] & 0xffffff;
    setRgb(cr, c.bg & 0xffffff);
    draw_util.roundRect(cr, 0, 0, w, h, 9);
    cr.fill();
    const ink = Rgb.of(fg);
    cr.setSourceRgba(ink.r, ink.g, ink.b, 0.14);
    cr.setLineWidth(1);
    draw_util.roundRect(cr, 0.5, 0.5, w - 1, h - 1, 8.5);
    cr.stroke();

    setRgb(cr, fg);
    themeText(cr, widget, "<span weight='600' size='12pt'>Aa</span>", 11, 7);
    const tint = Rgb.of(blue);
    cr.setSourceRgba(tint.r, tint.g, tint.b, 0.3);
    draw_util.roundRect(cr, 47, 8, 30, 22, 5);
    cr.fill();
    setRgb(cr, fg);
    themeText(cr, widget, "<span font_family='monospace' weight='600' size='10pt'>~/</span>", 54, 10);
    setRgb(cr, (if (c.cursor != 0) c.cursor else c.fg) & 0xffffff);
    draw_util.roundRect(cr, 85, 8, 12, 22, 3.5);
    cr.fill();
    for (0..8) |i| {
        setRgb(cr, palette[i + 1] & 0xffffff);
        cr.arc(13 + @as(f64, @floatFromInt(i)) * 12.8, h - 13, 4.2, 0, 2 * std.math.pi);
        cr.fill();
    }
}

fn themeText(cr: *cairo.Context, widget: *gtk.Widget, markup: [:0]const u8, x: f64, y: f64) void {
    const layout = widget.createPangoLayout(null);
    defer layout.as(gobject.Object).unref();
    layout.setMarkup(markup.ptr, -1);
    cr.moveTo(x, y);
    @import("pangocairo").showLayout(cr, layout);
}

fn setRgb(cr: *cairo.Context, c: u32) void {
    const rgb = Rgb.of(c);
    cr.setSourceRgb(rgb.r, rgb.g, rgb.b);
}

fn importClicked(_: *gtk.Button, ctx: *Ctx) callconv(.c) void {
    const fd = gtk.FileDialog.new();
    fd.setTitle("Import a Ghostty theme");
    // Answered with the app, not this window, which may have closed by then.
    fd.open(ctx.app.window.as(gtk.Window), null, &imported, ctx.app);
    fd.as(gobject.Object).unref();
}

fn imported(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(data.?));
    const fd: *gtk.FileDialog = @ptrCast(source orelse return);
    const f = fd.openFinish(result, null) orelse return;
    defer f.as(gobject.Object).unref();
    const path = f.getPath() orelse return;
    defer glib.free(path);
    const p = std.mem.span(path);
    if (themes.loadGhostty(p) == null) {
        app.toasts.addToast(adw.Toast.new("That file doesn't look like a Ghostty theme"));
        return;
    }
    const value = std.fmt.allocPrint(gpa, "file:{s}", .{p}) catch return;
    defer gpa.free(value);
    settings.setString(&settings.current.theme, value);
    app.themeChanged();
    // The page again, so the imported file has its own row with the check mark.
    if (open_ctx) |ctx| rebuildThemes(ctx);
}

// Terminal.

fn terminalPage(ctx: *Ctx) *gtk.Widget {
    const p = page();
    const g = group(p, "Typography");
    sampleRow(ctx, g, .typography);
    fontRows(ctx, g);
    numberRow(ctx, g, "Line height", &settings.current.line_height, 0.8, 2, 0.05, 2, App.fontChanged);
    numberRow(ctx, g, "Letter spacing", &settings.current.letter_spacing, -2, 6, 0.5, 1, App.fontChanged);
    switchRow(ctx, g, "Font ligatures", &settings.current.ligatures, App.terminalChanged);
    featuresRow(ctx, g);
    switchRow(ctx, g, "Font smoothing", &settings.current.font_smoothing, App.terminalChanged);
    segments(ctx, g, "Bold and italic", settings.BoldItalic, &settings.current.bold_italic, &.{ "Own Faces", "Regular" }, App.terminalChanged);
    styleFontRows(ctx, g);

    const padding = group(p, "Padding");
    numberRow(ctx, padding, "Horizontal padding", &settings.current.pad_x, 0, 40, 1, 0, App.terminalChanged);
    numberRow(ctx, padding, "Vertical padding", &settings.current.pad_y, 0, 40, 1, 0, App.terminalChanged);
    segments(ctx, padding, "Padding color", settings.PaddingColor, &settings.current.padding_color, &.{ "Terminal", "Theme" }, App.terminalChanged);

    const c = group(p, "Cursor");
    sampleRow(ctx, c, .cursor);
    segments(ctx, c, "Cursor style", settings.CursorStyle, &settings.current.cursor_style, &.{ "Program", "Block", "Bar", "Underline" }, App.redrawAll);
    numberRow(ctx, c, "Bar width", &settings.current.cursor_width, 1, 6, 0.5, 1, App.redrawAll);
    switchRow(ctx, c, "Blink", &settings.current.cursor_blink, App.redrawAll);
    numberRow(ctx, c, "Blink interval", &settings.current.cursor_blink_ms, 200, 2000, 50, 0, App.terminalChanged);
    switchRow(ctx, c, "Cursor in other panes", &settings.current.inactive_cursor, App.redrawAll);
    colorPicker(ctx, c, "Cursor text color", &settings.current.cursor_text_color, "Default", App.redrawAllPub);

    const sel = group(p, "Selection");
    sampleRow(ctx, sel, .selection);
    colorPicker(ctx, sel, "Background", &settings.current.selection_bg, "Theme", App.redrawAllPub);
    colorPicker(ctx, sel, "Foreground", &settings.current.selection_fg, "Theme", App.redrawAllPub);
    switchRow(ctx, sel, "Rounded corners", &settings.current.rounded_selection, App.redrawAllPub);
    numberRow(ctx, sel, "Corner radius", &settings.current.selection_radius, 1, 16, 1, 0, App.redrawAllPub);
    const colors = group(p, "Colors and Bell");
    switchRow(ctx, colors, "Improve text contrast", &settings.current.improve_contrast, App.redrawAll);
    switchRow(ctx, colors, "Extended theme palette", &settings.current.extended_palette, App.terminalChanged);
    switchRow(ctx, colors, "Flash on bell", &settings.current.visual_bell, null);
    const paste = group(p, "Copy and Paste");
    switchRow(ctx, paste, "Animation on copy", &settings.current.copy_animation, null);
    switchRow(ctx, paste, "Copy on select", &settings.current.copy_on_select, null);
    switchRow(ctx, paste, "Ask before pasting several lines", &settings.current.paste_warning, null);
    const files = group(p, "Files");
    const editor = adw.EntryRow.new();
    editor.as(adw.PreferencesRow).setTitle("Editor command");
    if (gpa.dupeSentinel(u8, settings.current.editor_command, 0)) |current| {
        defer gpa.free(current);
        editor.as(gtk.Editable).setText(current.ptr);
    } else |_| {}
    editor.setShowApplyButton(1);
    _ = adw.EntryRow.signals.apply.connect(editor, *Ctx, &editorApplied, ctx, .{});
    files.add(editor.as(gtk.Widget));
    return p.as(gtk.Widget);
}

// The font is picked right on the page: a monospace family, searchable, and a size.

fn fontRows(ctx: *Ctx, g: *adw.PreferencesGroup) void {
    const current_z = gpa.dupeSentinel(u8, settings.current.font, 0) catch return;
    defer gpa.free(current_z);
    const current = pango.FontDescription.fromString(current_z.ptr);
    defer current.free();
    const current_family = if (current.getFamily()) |f| std.mem.span(f) else "Monospace";
    const current_size: f64 = @as(f64, @floatFromInt(current.getSize())) / pango.SCALE;

    // Every monospace family this computer has, in order.
    const font_names = &ctx.font_names;
    font_names.clearRetainingCapacity();
    var families: [*]*pango.FontFamily = undefined;
    var count: c_int = 0;
    pangocairo.FontMap.getDefault().listFamilies(&families, &count);
    for (families[0..@intCast(count)]) |f| if (f.isMonospace() != 0 or looksMonospace(std.mem.span(f.getName()))) {
        font_names.append(ctx.al(), ctx.al().dupeSentinel(u8, std.mem.span(f.getName()), 0) catch continue) catch {};
    };
    glib.free(@ptrCast(families));
    std.mem.sort([:0]u8, font_names.items, {}, struct {
        fn less(_: void, a: [:0]u8, b: [:0]u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.less);
    const list = gtk.StringList.new(null);
    var selected: c_uint = 0;
    var found = false;
    for (font_names.items, 0..) |n, i| {
        list.append(n.ptr);
        if (std.ascii.eqlIgnoreCase(n, current_family)) {
            selected = @intCast(i);
            found = true;
        }
    }
    if (!found) {
        // Keep a family that isn't listed, such as the generic "Monospace".
        const z = ctx.al().dupeSentinel(u8, current_family, 0) catch return;
        font_names.append(ctx.al(), z) catch return;
        list.append(z.ptr);
        selected = @intCast(font_names.items.len - 1);
    }

    const family = adw.ComboRow.new();
    family.as(adw.PreferencesRow).setTitle("Font");
    family.setModel(list.as(gio.ListModel));
    list.as(gobject.Object).unref();
    family.setExpression(gtk.PropertyExpression.new(gtk.StringObject.getGObjectType(), null, "string").as(gtk.Expression));
    family.setEnableSearch(1);
    family.setSelected(selected);
    g.add(family.as(gtk.Widget));
    ctx.font_family = family;

    const size = adw.SpinRow.newWithRange(6, 40, 1);
    size.as(adw.PreferencesRow).setTitle("Size");
    size.setValue(current_size);
    g.add(size.as(gtk.Widget));
    ctx.font_size = size;

    const preview = gtk.Label.new("The quick brown fox jumps over the lazy dog  0O 1lI {}[] => !=");
    preview.setXalign(0);
    preview.setEllipsize(.end);
    preview.as(gtk.Widget).addCssClass("font-preview");
    const preview_row = adw.PreferencesRow.new();
    preview_row.as(gtk.ListBoxRow).setActivatable(0);
    preview_row.as(gtk.ListBoxRow).setChild(preview.as(gtk.Widget));
    g.add(preview_row.as(gtk.Widget));
    ctx.font_preview = preview;
    // The sample at the top of the group shows the font now; this line is kept out of sight.
    if (preview.as(gtk.Widget).getAncestor(gtk.ListBoxRow.getGObjectType())) |row| row.setVisible(0);
    showPreview(ctx);

    _ = gobject.Object.signals.notify.connect(family, *Ctx, &familyChanged, ctx, .{ .detail = "selected" });
    _ = gobject.Object.signals.notify.connect(size, *Ctx, &sizeChanged, ctx, .{ .detail = "value" });
}

/// The font's optional features by their OpenType names, such as a font's script italics.
fn featuresRow(ctx: *Ctx, g: *adw.PreferencesGroup) void {
    const row = adw.EntryRow.new();
    row.as(adw.PreferencesRow).setTitle("Font features, such as ss01, zero, -calt");
    if (gpa.dupeSentinel(u8, settings.current.font_features, 0)) |current| {
        defer gpa.free(current);
        row.as(gtk.Editable).setText(current.ptr);
    } else |_| {}
    row.setShowApplyButton(1);
    _ = adw.EntryRow.signals.apply.connect(row, *Ctx, &featuresApplied, ctx, .{});
    g.add(row.as(gtk.Widget));
}

fn featuresApplied(row: *adw.EntryRow, ctx: *Ctx) callconv(.c) void {
    settings.setString(&settings.current.font_features, std.mem.trim(u8, std.mem.span(row.as(gtk.Editable).getText()), " ,"));
    ctx.app.fontChanged();
    redrawArt(ctx);
}

/// Bold, italic and bold italic text in families of their own, under a switch. Off, the font
/// picked above draws all of them. It comes after `fontRows`, which lists the families.
fn styleFontRows(ctx: *Ctx, g: *adw.PreferencesGroup) void {
    const st = &settings.current;
    const row = adw.ExpanderRow.new();
    row.as(adw.PreferencesRow).setTitle("Custom bold and italic fonts");
    row.setShowEnableSwitch(1);
    row.setEnableExpansion(@intFromBool(st.custom_style_fonts));
    g.add(row.as(gtk.Widget));
    styleFontRow(ctx, row, "Bold", &st.font_bold);
    styleFontRow(ctx, row, "Italic", &st.font_italic);
    styleFontRow(ctx, row, "Bold italic", &st.font_bold_italic);
    // Switched on, the three fonts show without a click on the arrow.
    row.setExpanded(@intFromBool(st.custom_style_fonts));
    const t = ctx.keep(Bound(bool){ .ctx = ctx, .field = &st.custom_style_fonts, .after = App.fontChanged }) orelse return;
    _ = gobject.Object.signals.notify.connect(row, *Bound(bool), &styleFontsToggled, t, .{ .detail = "enable-expansion" });
}

fn styleFontsToggled(row: *adw.ExpanderRow, _: *gobject.ParamSpec, t: *Bound(bool)) callconv(.c) void {
    const on = row.getEnableExpansion() != 0;
    if (on == t.field.*) return;
    t.field.* = on;
    t.changed();
}

/// One style's family and the row that picks it.
const StyleFont = struct { ctx: *Ctx, field: *[]u8 };

/// A style's family: the main font, first in the list, or any of the monospace families.
fn styleFontRow(ctx: *Ctx, parent: *adw.ExpanderRow, title: [:0]const u8, field: *[]u8) void {
    const names = &ctx.font_names;
    const list = gtk.StringList.new(null);
    list.append("Main font");
    var selected: c_uint = 0;
    for (names.items, 1..) |n, i| {
        list.append(n.ptr);
        if (std.ascii.eqlIgnoreCase(n, field.*)) selected = @intCast(i);
    }
    if (field.len > 0 and selected == 0) {
        // Keep a family that isn't listed, such as one set by hand in the settings file.
        const z = ctx.al().dupeSentinel(u8, field.*, 0) catch return;
        names.append(ctx.al(), z) catch return;
        list.append(z.ptr);
        selected = @intCast(names.items.len);
    }
    const row = adw.ComboRow.new();
    row.as(adw.PreferencesRow).setTitle(title.ptr);
    row.setModel(list.as(gio.ListModel));
    list.as(gobject.Object).unref();
    row.setExpression(gtk.PropertyExpression.new(gtk.StringObject.getGObjectType(), null, "string").as(gtk.Expression));
    row.setEnableSearch(1);
    row.setSelected(selected);
    parent.addRow(row.as(gtk.Widget));
    const sf = ctx.keep(StyleFont{ .ctx = ctx, .field = field }) orelse return;
    _ = gobject.Object.signals.notify.connect(row, *StyleFont, &styleFontPicked, sf, .{ .detail = "selected" });
}

fn styleFontPicked(row: *adw.ComboRow, _: *gobject.ParamSpec, sf: *StyleFont) callconv(.c) void {
    const names = sf.ctx.font_names.items;
    const i = row.getSelected();
    // The first entry is the main font, which the setting says by naming none.
    const name: []const u8 = if (i == 0 or i > names.len) "" else names[i - 1];
    if (std.mem.eql(u8, name, sf.field.*)) return;
    settings.setString(sf.field, name);
    sf.ctx.app.fontChanged();
    redrawArt(sf.ctx);
}

/// Some fixed-width families, Nerd Fonts among them, don't say they're monospace; their names do.
fn looksMonospace(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "Symbols Nerd") or std.mem.indexOf(u8, name, "Propo") != null) return false;
    for ([_][]const u8{ "Mono", "Nerd Font", "Code", "Term", "Console", "Courier", "Fixed" }) |hint| {
        if (std.mem.indexOf(u8, name, hint) != null) return true;
    }
    return false;
}

fn chosenFont(ctx: *Ctx, buf: []u8) ?[:0]const u8 {
    const family = ctx.font_family orelse return null;
    const size = ctx.font_size orelse return null;
    const i = family.getSelected();
    if (i >= ctx.font_names.items.len) return null;
    return std.fmt.bufPrintSentinel(buf, "{s} {d}", .{ ctx.font_names.items[i], @round(size.getValue()) }, 0) catch null;
}

fn showPreview(ctx: *Ctx) void {
    const label = ctx.font_preview orelse return;
    var buf: [256]u8 = undefined;
    const font = chosenFont(ctx, &buf) orelse return;
    const escaped = glib.markupEscapeText(font.ptr, @intCast(font.len));
    defer glib.free(escaped);
    var markup: [512]u8 = undefined;
    const m = std.fmt.bufPrintSentinel(&markup, "<span font=\"{s}\">The quick brown fox jumps over the lazy dog  0O 1lI {{}}[] =&gt; !=</span>", .{std.mem.span(escaped)}, 0) catch return;
    label.setMarkup(m.ptr);
}

fn familyChanged(_: *adw.ComboRow, _: *gobject.ParamSpec, ctx: *Ctx) callconv(.c) void {
    fontChanged(ctx);
}

fn sizeChanged(_: *adw.SpinRow, _: *gobject.ParamSpec, ctx: *Ctx) callconv(.c) void {
    fontChanged(ctx);
}

fn fontChanged(ctx: *Ctx) void {
    var buf: [256]u8 = undefined;
    const font = chosenFont(ctx, &buf) orelse return;
    if (std.mem.eql(u8, font, settings.current.font)) return;
    settings.setString(&settings.current.font, font);
    showPreview(ctx);
    ctx.app.fontChanged();
    redrawArt(ctx);
}

// Shortcuts.

fn shortcutsPage(ctx: *Ctx) *gtk.Widget {
    const p = page();
    const hint_group = group(p, "Key Hints");
    switchRow(ctx, hint_group, "Show key sequence hints", &settings.current.key_hints, null);
    shortcuts.build(ctx.app, p, &ctx.shortcuts_page);
    return p.as(gtk.Widget);
}

// Notifications.

fn notificationsPage(ctx: *Ctx) *gtk.Widget {
    const p = page();
    const st = &settings.current;
    const g = group(p, "Program Activity");
    switchRow(ctx, g, "Show system notifications", &st.alerts, null);
    switchRow(ctx, g, "Play sounds", &st.sound, null);
    const which = group(p, "Notify When");
    statusSwitch(ctx, which, .blocked, "Blocked", &st.alert_blocked);
    statusSwitch(ctx, which, .failed, "Error", &st.alert_error);
    statusSwitch(ctx, which, .done, "Done", &st.alert_done);
    const sys = group(p, "Terminal Notifications");
    switchRow(ctx, sys, "Notifications from programs", &st.terminal_notifications, null);
    return p.as(gtk.Widget);
}

// Developer.

fn developerPage(ctx: *Ctx) *gtk.Widget {
    const p = page();
    const st = &settings.current;
    const views = group(p, "Views");
    switchRow(ctx, views, "Agent board", &st.agent_board, App.viewsChanged);
    switchRow(ctx, views, "Overview", &st.overview, App.viewsChanged);
    noteSwitchRow(ctx, views, "Group spawned windows", "Windows a pane opens, such as an orchestrator's agents, sit under its window in the sidebar and fold away. Only on this computer's server", &st.group_spawned_windows, App.spawnedWindowsChanged);
    ctx.collapse_row = addSwitch(ctx, views, "Collapse spawned windows by default", "Start groups collapsed in the sidebar and on the Agent Board. Groups you expand stay open as new windows appear.", &st.collapse_spawned_windows, App.spawnedWindowsChanged);
    const board_view = group(p, "Agent Board");
    board_view.setDescription("Grouped nests local subagents under their parent. Hidden removes them from both the board and the activity panel.");
    segments(ctx, board_view, "Subagents", settings.Subagents, &st.board_subagents, &.{ "Flat", "Grouped", "Hidden" }, App.agentsFilterChanged);
    noteSwitchRow(ctx, board_view, "Attention reasons", "Label questions, permission requests and sign-in prompts when the agent reports them to Rex", &st.board_attention_reasons, App.viewsChanged);
    noteSwitchRow(ctx, board_view, "Compact cards", "Keep messages on Attention cards and show the others on hover", &st.board_compact, App.viewsChanged);
    noteSwitchRow(ctx, board_view, "Hide idle", "Give the other three columns the full width of the board", &st.board_hide_idle, App.viewsChanged);
    const board = group(p, "Agent Board · Local Repositories");
    noteSwitchRow(ctx, board, "Project names", "Show the Git project on each card and add the By project grouping option", &st.board_projects, App.viewsChanged);
    noteSwitchRow(ctx, board, "Branch names", "Show the agent’s linked PR branch or the checked-out branch on each card", &st.board_branches, App.viewsChanged);
    noteSwitchRow(ctx, board, "Git change summary", "Show tracked files and lines changed since the last commit, across the whole checkout", &st.board_git_summary, App.viewsChanged);
    if (@import("builtin").os.tag == .linux) {
        ctx.tracking_row = addSwitch(ctx, board, "Track GitHub pull requests", "Watch local agents’ Git and gh processes, even when the board is closed. Uses your signed-in GitHub CLI to verify PRs.", &st.board_track_pull_requests, App.viewsChanged);
    }
    ctx.syncDeveloperRows();
    const experiments = group(p, "Experiments");
    switchRow(ctx, experiments, "Smooth scrolling in full-screen programs", &st.program_scroll_glide, App.redrawAllPub);
    return p.as(gtk.Widget);
}

// Remote hosts.

const HostRow = struct { ctx: *Ctx, index: usize };

/// A saved host's row, which opens to change its name and icon. It finds the host by its
/// address, which stays the same while the host is renamed.
const HostEdit = struct {
    ctx: *Ctx,
    url: [:0]const u8,
    row: *adw.ExpanderRow,
    /// Holds the icon at the row's start, which is swapped for another when one is picked.
    icon_slot: *gtk.Box,
};

const IconPick = struct { edit: *HostEdit, icon: settings.HostIcon };

const host_icon_names = [_][:0]const u8{ "Laptop", "Desktop", "Server", "Cloud", "Storage", "Dev Board", "Router", "Phone", "Home", "Work", "Gaming", "Lab" };

comptime {
    std.debug.assert(host_icon_names.len == std.enums.values(settings.HostIcon).len);
}

/// The row for one saved host: its icon, name and address, with its name and icon to edit
/// when it is opened.
fn hostRow(ctx: *Ctx, g: *adw.PreferencesGroup, h: settings.Host, index: usize) void {
    const row = adw.ExpanderRow.new();
    if (gpa.dupeSentinel(u8, h.label, 0)) |z| {
        defer gpa.free(z);
        row.as(adw.PreferencesRow).setTitle(z.ptr);
    } else |_| {}
    if (gpa.dupeSentinel(u8, h.url, 0)) |z| {
        defer gpa.free(z);
        row.setSubtitle(z.ptr);
    } else |_| {}
    const slot = gtk.Box.new(.horizontal, 0);
    slot.as(gtk.Widget).setValign(.center);
    slot.append(icons.image(icons.host(h.shownIcon()), 18));
    row.addPrefix(slot.as(gtk.Widget));
    const remove = gtk.Button.newWithLabel("Remove");
    remove.as(gtk.Widget).setValign(.center);
    remove.as(gtk.Widget).addCssClass("destructive-action");
    row.addSuffix(remove.as(gtk.Widget));
    g.add(row.as(gtk.Widget));
    if (ctx.keep(HostRow{ .ctx = ctx, .index = index })) |hr| {
        _ = gtk.Button.signals.clicked.connect(remove, *HostRow, &removeHost, hr, .{});
    }
    const url = ctx.al().dupeSentinel(u8, h.url, 0) catch return;
    const edit = ctx.keep(HostEdit{ .ctx = ctx, .url = url, .row = row, .icon_slot = slot }) orelse return;

    const name = adw.EntryRow.new();
    name.as(adw.PreferencesRow).setTitle("Name");
    if (gpa.dupeSentinel(u8, h.label, 0)) |z| {
        defer gpa.free(z);
        name.as(gtk.Editable).setText(z.ptr);
    } else |_| {}
    name.setShowApplyButton(1);
    _ = adw.EntryRow.signals.apply.connect(name, *HostEdit, &hostNameApplied, edit, .{});
    row.addRow(name.as(gtk.Widget));

    const column = gtk.Box.new(.vertical, 8);
    column.as(gtk.Widget).addCssClass("settings-cards");
    const heading = gtk.Label.new("Icon");
    heading.setXalign(0);
    heading.as(gtk.Widget).addCssClass("settings-cards-title");
    column.append(heading.as(gtk.Widget));
    // Two even rows of six, each icon with its name under it, lit while it is the one shown.
    var strip: *gtk.Box = undefined;
    var first: ?*gtk.ToggleButton = null;
    for (std.enums.values(settings.HostIcon), host_icon_names, 0..) |icon, label, i| {
        if (i % 6 == 0) {
            strip = gtk.Box.new(.horizontal, 8);
            strip.setHomogeneous(1);
            column.append(strip.as(gtk.Widget));
        }
        const b = gtk.ToggleButton.new();
        const card = gtk.Box.new(.vertical, 4);
        card.append(icons.image(icons.host(icon), 22));
        const caption = gtk.Label.new(label.ptr);
        caption.setEllipsize(.end);
        card.append(caption.as(gtk.Widget));
        b.as(gtk.Button).setChild(card.as(gtk.Widget));
        b.as(gtk.Widget).addCssClass("pick-card");
        b.as(gtk.Widget).addCssClass("host-icon-card");
        b.as(gtk.Widget).addCssClass("flat");
        b.as(gtk.Widget).setHexpand(1);
        if (first) |fb| b.setGroup(fb) else first = b;
        b.setActive(@intFromBool(h.shownIcon() == icon));
        strip.append(b.as(gtk.Widget));
        const pick = ctx.keep(IconPick{ .edit = edit, .icon = icon }) orelse continue;
        _ = gtk.ToggleButton.signals.toggled.connect(b, *IconPick, &hostIconPicked, pick, .{});
    }
    const holder = adw.PreferencesRow.new();
    holder.as(gtk.ListBoxRow).setActivatable(0);
    holder.as(gtk.Widget).setFocusable(0);
    holder.as(gtk.Widget).addCssClass("settings-plain-row");
    holder.as(gtk.ListBoxRow).setChild(column.as(gtk.Widget));
    row.addRow(holder.as(gtk.Widget));
}

fn hostNameApplied(entry: *adw.EntryRow, edit: *HostEdit) callconv(.c) void {
    if (!settings.renameHost(edit.url, std.mem.span(entry.as(gtk.Editable).getText()))) return;
    for (settings.current.hosts.items) |h| if (std.mem.eql(u8, h.url, std.mem.trimEnd(u8, edit.url, "/"))) {
        // An empty name went back to the one made from the address; the entry shows it.
        if (gpa.dupeSentinel(u8, h.label, 0)) |z| {
            defer gpa.free(z);
            edit.row.as(adw.PreferencesRow).setTitle(z.ptr);
            if (!std.mem.eql(u8, std.mem.span(entry.as(gtk.Editable).getText()), z)) entry.as(gtk.Editable).setText(z.ptr);
        } else |_| {}
    };
    edit.ctx.app.hostEdited(edit.url);
}

fn hostIconPicked(button: *gtk.ToggleButton, pick: *IconPick) callconv(.c) void {
    if (button.getActive() == 0) return;
    const edit = pick.edit;
    if (!settings.setHostIcon(edit.url, pick.icon)) return;
    const slot = edit.icon_slot;
    while (slot.as(gtk.Widget).getFirstChild()) |child| slot.remove(child);
    slot.append(icons.image(icons.host(pick.icon), 18));
    edit.ctx.app.hostEdited(edit.url);
}

fn hostsPage(ctx: *Ctx) *gtk.Widget {
    const p = page();
    const remote = group(p, "Keys, Colors and Links");
    switchRow(ctx, remote, "Use this computer's keys on remote hosts", &settings.current.local_keys, App.remoteOptionsChanged);
    switchRow(ctx, remote, "Use each remote host's own colors", &settings.current.remote_colors, App.remoteOptionsChanged);
    switchRow(ctx, remote, "Open remote links on this computer", &settings.current.remote_links_here, null);
    const g = group(p, "Remote Hosts");
    for (settings.current.hosts.items, 0..) |h, i| hostRow(ctx, g, h, i);
    if (settings.current.hosts.items.len == 0) {
        const row = adw.ActionRow.new();
        row.as(adw.PreferencesRow).setTitle("No saved hosts");
        g.add(row.as(gtk.Widget));
    }
    const buttons = gtk.Box.new(.horizontal, 8);
    buttons.as(gtk.Widget).setHalign(.end);
    buttons.as(gtk.Widget).setMarginTop(12);
    const import_button = gtk.Button.newWithLabel("Import From Server");
    import_button.as(gtk.Widget).setTooltipText("Add the hosts the server you're looking at already knows");
    _ = gtk.Button.signals.clicked.connect(import_button, *Ctx, &importHosts, ctx, .{});
    buttons.append(import_button.as(gtk.Widget));
    const add = gtk.Button.newWithLabel("Add Remote Host…");
    add.as(gtk.Actionable).setActionName("app.add-host");
    buttons.append(add.as(gtk.Widget));
    g.add(buttons.as(gtk.Widget));
    return p.as(gtk.Widget);
}

fn removeHost(_: *gtk.Button, hr: *HostRow) callconv(.c) void {
    const a = hr.ctx.app;
    const saved = settings.current.hosts.items;
    if (hr.index >= saved.len) return;
    const url = saved[hr.index].url;
    for (a.hosts.items) |h| if (std.mem.eql(u8, h.server.url, url)) {
        a.removeHost(h);
        break;
    };
    settings.removeHost(hr.index);
    _ = hr.ctx.dialog.close();
}

fn importHosts(_: *gtk.Button, ctx: *Ctx) callconv(.c) void {
    if (ctx.app.server) |s| s.fetchHosts();
}

test "a renamed or deleted theme is followed in every place it was picked" {
    const st = &settings.current;
    const saved = .{ st.theme, st.theme_light, st.theme_dark };
    defer {
        st.theme = saved[0];
        st.theme_light = saved[1];
        st.theme_dark = saved[2];
    }
    st.theme = try gpa.dupe(u8, "Nord");
    st.theme_light = try gpa.dupe(u8, "file:/themes/Mine");
    st.theme_dark = try gpa.dupe(u8, "file:/themes/Mine");
    defer for ([_][]u8{ st.theme, st.theme_light, st.theme_dark }) |t| gpa.free(t);
    try std.testing.expect(retarget("file:/themes/Mine", "file:/themes/Yours"));
    try std.testing.expectEqualStrings("Nord", st.theme);
    try std.testing.expectEqualStrings("file:/themes/Yours", st.theme_light);
    try std.testing.expectEqualStrings("file:/themes/Yours", st.theme_dark);
    try std.testing.expect(!retarget("file:/themes/Mine", ""));
    try std.testing.expect(retarget("file:/themes/Yours", ""));
    try std.testing.expectEqualStrings("", st.theme_dark);
}
