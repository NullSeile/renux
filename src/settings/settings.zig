//! Renux's settings, kept in ~/.config/renux/settings.ini, and the recent folders, which are
//! state rather than settings, in ~/.local/state/renux/state.ini. Everything here only changes
//! this app; nothing is sent to a Rex server.
const std = @import("std");
const glib = @import("glib");

const gpa = std.heap.c_allocator;

/// The narrowest the sidebar goes: room for a row's icon, a few letters and its menu.
pub const sidebar_min: f64 = 130;
pub const ColorScheme = enum { auto, light, dark };

/// What the card beside a window's row shows when the pointer rests on it: a line for each
/// pane, the window's layout drawn small, each pane's last lines, or the panes by how lately
/// each changed.
pub const HoverCard = enum { list, map, peek, timeline };

/// The shape of a program's tile: wider than tall, as Rex has them, or square.
pub const IconShape = enum { wide, square };
pub const CursorStyle = enum { program, block, bar, underline };
/// Where a session's windows show as tabs: in the sidebar on the left or right, or above the panes.
pub const TabPosition = enum { left, right, above };
pub const BoldItalic = enum { fonts, plain };
pub const PaddingColor = enum { terminal, theme };
/// How the overview and the agent board gather their tabs and cards: not at all, under each
/// session's name, under each host's, or (on the board only) by Git project.
pub const Grouping = enum { none, session, host, project };
pub const Subagents = enum { flat, grouped, hidden };

/// The former branch lookup did not inspect child processes. Require a fresh opt-in.
pub fn trackAgentPulls() bool {
    return @import("builtin").os.tag == .linux and current.agent_board and current.board_track_pull_requests;
}

/// Remember the last choice without grouping by a field the person has switched off.
pub fn boardGrouping() Grouping {
    if (current.board_grouping == .project and !current.board_projects) return .none;
    return current.board_grouping;
}

/// What a host is shown as beside its name: the kind of computer it is.
pub const HostIcon = enum { laptop, desktop, server, cloud, storage, board, router, phone, home, work, game, lab };

/// A saved host. Without an icon of its own it shows as a laptop when it is this computer's
/// server and as a server otherwise.
pub const Host = struct {
    label: []u8,
    url: []u8,
    icon: ?HostIcon = null,

    pub fn shownIcon(h: Host) HostIcon {
        return h.icon orelse defaultIcon(h.url);
    }
};

pub fn defaultIcon(url: []const u8) HostIcon {
    return if (std.mem.startsWith(u8, url, "unix://")) .laptop else .server;
}

/// The icon a host with this address shows: its own if it was saved with one.
pub fn iconFor(url: []const u8) HostIcon {
    const clean = std.mem.trimEnd(u8, url, "/");
    for (current.hosts.items) |h| if (std.mem.eql(u8, h.url, clean)) return h.shownIcon();
    return defaultIcon(clean);
}

/// A key sequence set in Renux for an action, over the config's own. Empty keys unbind it.
pub const Shortcut = struct { keys: []u8, action: []u8, args: []u8 };

pub const Settings = struct {
    font: []u8,
    tight: bool = false,
    show_headers: bool = true,
    color_scheme: ColorScheme = .auto,
    /// The desktop's GTK colors (~/.config/gtk-4.0/gtk.css) go over the theme's in the window.
    desktop_colors: bool = false,
    brand_icons: bool = true,
    /// A colored tile behind each program's logo; off shows the logo alone, in the text's color.
    icon_backgrounds: bool = true,
    icon_shape: IconShape = .wide,
    /// How many of a window's other panes show as tiles stacked behind its own: none to three.
    icon_stack: f64 = 2,
    hover_card: HoverCard = .list,
    /// A program tile's finish: how much lighter its top and darker its bottom are, how bright
    /// the line along its top edge is, and how strong the sheen over its top half. All zero is
    /// one flat color.
    icon_gradient: f64 = 0.22,
    icon_rim: f64 = 0.5,
    icon_gloss: f64 = 0.17,
    cursor_style: CursorStyle = .program,
    cursor_blink: bool = true,
    /// Panes without the keyboard show where their cursor is as an outline; off leaves it out.
    inactive_cursor: bool = true,
    /// The bar cursor's width in pixels.
    cursor_width: f64 = 2,
    /// Row height as a multiple of the font's own line height.
    line_height: f64 = 1,
    /// A Shadertoy-style GLSL file, as Ghostty's custom-shader, that panes are drawn through;
    /// empty for none.
    custom_shader: []u8,
    /// The shader drawn once over the whole window at its one cursor, which moves from pane to
    /// pane with the keyboard; empty for none.
    cursor_shader: []u8,
    /// What the pane shader is drawn on, while there is one: the panes, the sidebar and the
    /// agent board's columns, each on its own.
    shade_panes: bool = true,
    shade_sidebar: bool = true,
    shade_board: bool = true,
    /// The shaders' sliders: `shader|NAME|value` entries, split by `;`.
    shader_params: []u8,
    /// Extra pixels between characters; negative brings them closer.
    letter_spacing: f64 = 0,
    /// How opaque the window behind the panes is, from 0.2 to 1.
    window_opacity: f64 = 1,
    /// How opaque the terminals are, from 0.2 to 1. Floating panes stay solid.
    terminal_opacity: f64 = 1,
    /// Blurs what shows through. On Linux the desktop decides; KDE and Hyprland do it.
    blur: bool = true,
    /// Whether the window draws a background of its own. Without one only the cards show:
    /// the panes, the sidebar and the board, with the desktop between them.
    window_background: bool = true,
    /// Without the window's background: whether the desktop shows sharp between the cards,
    /// by naming to the desktop what to blur. Off, the desktop blurs behind all of the window,
    /// the room between the cards too. Hyprland (0.57) draws all of a window that names what
    /// to blur again on its every update, however small, so this costs smoothness there.
    sharp_gaps: bool = false,
    /// Whether pop-ups (the hover card, file peeks, menus) are see-through, about as much as the
    /// window. Readable only where the desktop blurs behind them: on Hyprland that is its
    /// `decoration:blur:popups` setting.
    popup_glass: bool = false,
    /// The sidebar's width in pixels, set by dragging its edge.
    sidebar_width: f64 = 292,
    /// How far a trackpad's movement scrolls a terminal, as a multiple of the fingers' own.
    scroll_speed: f64 = 2,
    /// After a prefix such as ctrl+a, list the keys that can follow.
    key_hints: bool = true,
    /// Whether the welcome pages have been seen.
    welcomed: bool = false,
    /// Show the window at launch; off starts hidden until `renux --toggle`.
    show_on_launch: bool = true,
    /// Two-finger swipes sideways switch tabs.
    trackpad_gestures: bool = true,
    sidebar_text_scale: f64 = 1,
    /// A count of panes that need you, on the Dock or the desktop's launcher.
    unread_badge: bool = true,
    /// Pointing at a pane gives it the keyboard.
    focus_follows_mouse: bool = false,
    /// How much panes without the keyboard fade, 0 to 0.6.
    fade_inactive: f64 = 0,
    /// Fade every pane while Renux isn't the active window.
    fade_inactive_window: bool = false,
    /// The pane with the keyboard shows a colored border.
    highlight_border: bool = true,
    highlight_opacity: f64 = 0.85,
    highlight_animate: bool = true,
    /// 0 is the theme's accent; otherwise 0xRRGGBB.
    highlight_color: u32 = 0,
    /// Splits share space evenly after a pane comes or goes.
    autobalance: bool = false,
    /// Panes on remote hosts answer to the keys of the Rex config on this computer, not to
    /// their own host's.
    local_keys: bool = false,
    /// Panes on remote hosts take their host's terminal colors, not the theme picked here.
    remote_colors: bool = false,
    /// Ctrl+click on a link in a remote host's pane opens it on this computer, even when the
    /// program there takes the mouse and would open it on its own host.
    remote_links_here: bool = true,
    /// What opens a file named in a pane, typed at a shell: `{path}` and `{line}` are filled in.
    editor_command: []u8,
    /// The overview shows tabs together under their session's name, or their host's.
    overview_grouping: Grouping = .none,
    /// The close, minimize and maximize buttons in the window's top left corner are shown.
    window_buttons: bool = true,
    /// A pane's frame takes its program's background color.
    match_program_bg: bool = false,
    rounded_selection: bool = true,
    /// How round a rounded selection's outer corners are, in points.
    selection_radius: f64 = 7,
    ligatures: bool = true,
    font_smoothing: bool = true,
    /// Bold and italic text in their own faces, or all in the regular one.
    bold_italic: BoldItalic = .fonts,
    /// OpenType features switched on or off in every face, split by commas as HarfBuzz reads
    /// them: `ss01, zero, -calt`. Empty leaves the font's own defaults.
    font_features: []u8,
    /// Bold, italic and bold italic text each take the family named below instead of the
    /// font's own. Off, or a name left empty, uses the font's own face.
    custom_style_fonts: bool = false,
    font_bold: []u8,
    font_italic: []u8,
    font_bold_italic: []u8,
    cursor_blink_ms: f64 = 530,
    /// The character under a block cursor; 0 uses the terminal's background.
    cursor_text_color: u32 = 0,
    /// 0 swaps the text's own colors.
    selection_bg: u32 = 0,
    selection_fg: u32 = 0,
    pad_x: f64 = 8,
    pad_y: f64 = 8,
    padding_color: PaddingColor = .terminal,
    /// Colors 16 to 255 made from the theme's own 16, so they match it.
    extended_palette: bool = false,
    copy_animation: bool = true,
    board_grouping: Grouping = .none,
    board_attention_reasons: bool = false,
    board_compact: bool = false,
    board_hide_idle: bool = false,
    board_git_summary: bool = false,
    board_projects: bool = false,
    board_branches: bool = false,
    board_track_pull_requests: bool = false,
    /// Where the three dividers between the board's four columns are, as parts of its width.
    board_split_1: f64 = 0.25,
    board_split_2: f64 = 0.5,
    board_split_3: f64 = 0.75,
    agent_board: bool = false,
    /// Ask the desktop to prevent suspend and idle sleep while a pane reports working.
    keep_awake_while_working: bool = false,
    overview: bool = false,
    program_scroll_glide: bool = false,
    /// The sidebar shows windows that a pane opened, such as an orchestrator's agents, under
    /// the window they were opened from, where they can be folded away.
    group_spawned_windows: bool = false,
    /// Initial state of groups in the sidebar and on the Agent Board.
    collapse_spawned_windows: bool = false,
    /// Hidden also keeps spawned agents off the activity panel, as the old switch did.
    board_subagents: Subagents = .flat,
    /// Link schemes, such as vscode, that open their app without asking.
    trusted_schemes: std.ArrayList([]u8) = .empty,
    tab_position: TabPosition = .left,
    /// Tabs above the panes share the width between them.
    tab_fill: bool = true,
    /// A tab lists every program in its window, not just the focused one.
    tab_processes: bool = false,
    alerts: bool = true,
    alert_blocked: bool = true,
    alert_error: bool = true,
    alert_done: bool = true,
    sound: bool = false,
    terminal_notifications: bool = true,
    improve_contrast: bool = true,
    visual_bell: bool = true,
    paste_warning: bool = true,
    /// Selecting text in a pane also puts it on the clipboard, not only the primary selection.
    copy_on_select: bool = true,
    /// Empty follows each host's theme; otherwise a built-in theme's name or `file:PATH`.
    theme: []u8,
    /// Empty uses this computer's name.
    client_label: []u8,
    /// Look up whether a later Rex than a server runs has been released.
    rex_updates: bool = true,
    /// Keep this computer's Rex server on the tailnet. A restarted server starts with its
    /// Tailscale node off, so Renux turns it on again each time it connects.
    local_tailscale: bool = false,
    /// Let anyone the tailnet's access rules allow reach that server, not only the Tailscale
    /// account that signed it in.
    tailscale_open: bool = false,
    /// The name its Tailscale device asks for; empty takes Rex's own choice.
    tailscale_hostname: []u8,
    /// Let Rex and other clients perform actions in this app, such as focusing a pane.
    remote_control: bool = true,
    /// The release last announced, so each is announced once and not at every start.
    rex_update_told: []u8,
    /// Separate themes for a light and a dark system appearance, instead of `theme`.
    theme_follow_system: bool = false,
    theme_light: []u8,
    theme_dark: []u8,
    hosts: std.ArrayList(Host) = .empty,
    /// Folders panes were in lately, newest first, for Go to Anything.
    recent_paths: std.ArrayList([]u8) = .empty,
    recent_paths_shown: bool = true,
    shortcuts: std.ArrayList(Shortcut) = .empty,
};

/// Sets (or, with `keys` null, removes) Renux's own shortcut for an action and its arguments.
pub fn setShortcut(action: []const u8, args: []const u8, keys: ?[]const u8) void {
    const list = &current.shortcuts;
    for (list.items, 0..) |sc, i| if (std.mem.eql(u8, sc.action, action) and std.mem.eql(u8, sc.args, args)) {
        gpa.free(sc.keys);
        gpa.free(sc.action);
        gpa.free(sc.args);
        _ = list.orderedRemove(i);
        break;
    };
    if (keys) |k| appendShortcut(k, action, args);
    save();
}

/// Puts a folder first among the recent ones, keeping at most 30.
pub fn addRecentPath(path: []const u8) void {
    const list = &current.recent_paths;
    for (list.items, 0..) |p, i| if (std.mem.eql(u8, p, path)) {
        if (i == 0) return;
        const keep = list.orderedRemove(i);
        list.insert(gpa, 0, keep) catch gpa.free(keep);
        return saveRecentPaths();
    };
    const copy = gpa.dupe(u8, path) catch return;
    list.insert(gpa, 0, copy) catch return gpa.free(copy);
    while (list.items.len > 30) gpa.free(list.pop().?);
    saveRecentPaths();
}

pub var current: Settings = undefined;

const log = std.log.scoped(.settings);

/// Set when settings.ini is there but can't be read or written. Renux then leaves the file
/// alone, so a slip made editing it by hand costs nothing; the Settings window shows this.
pub var problem: ?[:0]const u8 = null;

/// Tests keep their files here instead of in the person's own config folder.
pub var test_dir: ?[]const u8 = null;

fn configDir() []const u8 {
    return test_dir orelse std.mem.span(glib.getUserConfigDir());
}

fn dir() ?[:0]u8 {
    return std.fmt.allocPrintSentinel(gpa, "{s}/renux", .{configDir()}, 0) catch null;
}

fn file() ?[:0]u8 {
    return std.fmt.allocPrintSentinel(gpa, "{s}/renux/settings.ini", .{configDir()}, 0) catch null;
}

fn stateRoot() []const u8 {
    return test_dir orelse std.mem.span(glib.getUserStateDir());
}

fn stateFile() ?[:0]u8 {
    return std.fmt.allocPrintSentinel(gpa, "{s}/renux/state.ini", .{stateRoot()}, 0) catch null;
}

// Every field of `Settings` that isn't a list is one key of the [renux] group, read and written
// from the field itself: its name with dashes is the key, its type says how it is stored and its
// default is the one in the struct. So a new setting is declared once, there. Only what a field
// can't say lives here: keys that differ from the name, the range of each number and the
// starting text of each string.

const renamed = [_][2][:0]const u8{
    .{ "pad_x", "padding-x" },
    .{ "pad_y", "padding-y" },
    .{ "recent_paths_shown", "recent-paths" },
};

const ranges = [_]struct { []const u8, f64, f64 }{
    .{ "cursor_width", 1, 6 },
    .{ "icon_stack", 0, 3 },
    .{ "icon_gradient", 0, 0.4 },
    .{ "icon_rim", 0, 0.7 },
    .{ "icon_gloss", 0, 0.5 },
    .{ "line_height", 0.8, 2 },
    .{ "letter_spacing", -2, 6 },
    .{ "window_opacity", 0.2, 1 },
    .{ "terminal_opacity", 0.2, 1 },
    .{ "sidebar_width", sidebar_min, 480 },
    .{ "scroll_speed", 0.5, 5 },
    .{ "sidebar_text_scale", 0.8, 1.4 },
    .{ "fade_inactive", 0, 0.6 },
    .{ "highlight_opacity", 0.1, 1 },
    .{ "selection_radius", 1, 16 },
    .{ "cursor_blink_ms", 200, 2000 },
    .{ "pad_x", 0, 40 },
    .{ "pad_y", 0, 40 },
    .{ "board_split_1", 0, 1 },
    .{ "board_split_2", 0, 1 },
    .{ "board_split_3", 0, 1 },
};

const texts = [_][2][]const u8{
    .{ "font", "Monospace 11" },
    .{ "theme_light", "Solarized Light" },
    .{ "editor_command", "nvim +{line} {path}" },
};

const fields = @typeInfo(Settings).@"struct";

fn isList(comptime T: type) bool {
    return T == std.ArrayList([]u8) or T == std.ArrayList(Host) or T == std.ArrayList(Shortcut);
}

fn keyOf(comptime name: []const u8) [:0]const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        for (renamed) |r| if (std.mem.eql(u8, r[0], name)) break :blk r[1];
        var buf: [name.len:0]u8 = undefined;
        for (name, 0..) |c, i| buf[i] = if (c == '_') '-' else c;
        const out = buf;
        break :blk &out;
    };
}

fn rangeOf(comptime name: []const u8) [2]f64 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        for (ranges) |r| if (std.mem.eql(u8, r[0], name)) break :blk .{ r[1], r[2] };
        @compileError("the number setting " ++ name ++ " needs a range in settings.zig");
    };
}

fn textOf(comptime name: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        for (texts) |t| if (std.mem.eql(u8, t[0], name)) break :blk t[1];
        break :blk "";
    };
}

fn str(kf: *glib.KeyFile, key: [*:0]const u8, default: []const u8) []u8 {
    // Out of memory leaves it empty, which every use takes and `gpa.free` accepts.
    const v = kf.getString("renux", key, null) orelse return gpa.dupe(u8, default) catch &.{};
    defer glib.free(v);
    return gpa.dupe(u8, std.mem.span(v)) catch &.{};
}

fn boolean(kf: *glib.KeyFile, key: [*:0]const u8, default: bool) bool {
    var err: ?*glib.Error = null;
    const v = kf.getBoolean("renux", key, &err);
    if (err) |e| {
        e.free();
        return default;
    }
    return v != 0;
}

fn number(kf: *glib.KeyFile, key: [*:0]const u8, default: f64, min: f64, max: f64) f64 {
    var err: ?*glib.Error = null;
    const v = kf.getDouble("renux", key, &err);
    if (err) |e| {
        e.free();
        return default;
    }
    return if (std.math.isFinite(v)) std.math.clamp(v, min, max) else default;
}

fn enumOf(comptime E: type, kf: *glib.KeyFile, key: [*:0]const u8, default: E) E {
    const v = kf.getString("renux", key, null) orelse return default;
    defer glib.free(v);
    return std.meta.stringToEnum(E, std.mem.span(v)) orelse default;
}

fn readScalars(kf: *glib.KeyFile, s: *Settings) void {
    inline for (fields.field_names, fields.field_types, fields.field_attrs) |name, T, attrs| {
        if (comptime isList(T)) {
            @field(s, name) = .empty;
            continue;
        }
        const key = comptime keyOf(name);
        @field(s, name) = switch (T) {
            []u8 => str(kf, key, comptime textOf(name)),
            bool => boolean(kf, key, comptime attrs.defaultValue(T).?),
            f64 => number(kf, key, comptime attrs.defaultValue(T).?, comptime rangeOf(name)[0], comptime rangeOf(name)[1]),
            // A color, 0xRRGGBB, with 0 for none.
            u32 => @intFromFloat(number(kf, key, @floatFromInt(comptime attrs.defaultValue(T).?), 0, 0xffffff)),
            else => enumOf(T, kf, key, comptime attrs.defaultValue(T).?),
        };
    }
    if (s.overview_grouping == .project) s.overview_grouping = .none;
    if (kf.hasKey("renux", "board-subagents", null) == 0 and boolean(kf, "hide-spawned-agents", false)) s.board_subagents = .hidden;
}

fn writeScalars(kf: *glib.KeyFile, s: *const Settings) error{OutOfMemory}!void {
    inline for (fields.field_names, fields.field_types) |name, T| {
        if (comptime isList(T)) continue;
        const key = comptime keyOf(name);
        const v = @field(s, name);
        switch (T) {
            []u8 => {
                const z = try gpa.dupeSentinel(u8, v, 0);
                defer gpa.free(z);
                kf.setString("renux", key, z.ptr);
            },
            bool => kf.setBoolean("renux", key, @intFromBool(v)),
            f64 => kf.setDouble("renux", key, v),
            u32 => kf.setDouble("renux", key, @floatFromInt(v)),
            else => kf.setString("renux", key, @tagName(v)),
        }
    }
}

fn readList(kf: *glib.KeyFile, group: [*:0]const u8, key: [*:0]const u8, out: *std.ArrayList([]u8)) void {
    var n: usize = 0;
    const list = kf.getStringList(group, key, &n, null) orelse return;
    defer glib.strfreev(@ptrCast(list));
    for (0..n) |i| if (std.mem.span(list[i])) |item| {
        const copy = gpa.dupe(u8, item) catch continue;
        out.append(gpa, copy) catch gpa.free(copy);
    };
}

fn writeList(kf: *glib.KeyFile, group: [*:0]const u8, key: [*:0]const u8, items: []const []const u8) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const list = try arena.allocator().alloc(?[*:0]const u8, items.len);
    for (items, list) |item, *slot| slot.* = (try arena.allocator().dupeSentinel(u8, item, 0)).ptr;
    kf.setStringList(group, key, @ptrCast(list.ptr), list.len);
}

/// Everything in `s`, as the key file that holds it.
fn toKeyFile(s: *const Settings) error{OutOfMemory}!*glib.KeyFile {
    const kf = glib.KeyFile.new();
    errdefer kf.unref();
    try writeScalars(kf, s);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const al = arena.allocator();
    // Hosts are stored as matching lists of labels, addresses and icons. Icons are only
    // written once a host has one picked, so a file with none stays as it was.
    const labels = try al.alloc([]const u8, s.hosts.items.len);
    const urls = try al.alloc([]const u8, s.hosts.items.len);
    const host_icons = try al.alloc([]const u8, s.hosts.items.len);
    var any_icon = false;
    for (s.hosts.items, labels, urls, host_icons) |h, *l, *u, *ic| {
        l.* = h.label;
        u.* = h.url;
        ic.* = if (h.icon) |i| @tagName(i) else "";
        if (h.icon != null) any_icon = true;
    }
    try writeList(kf, "hosts", "labels", labels);
    try writeList(kf, "hosts", "urls", urls);
    if (any_icon) try writeList(kf, "hosts", "icons", host_icons);
    try writeList(kf, "links", "trusted", s.trusted_schemes.items);
    // Each shortcut is "keys<TAB>action<TAB>args".
    const lines = try al.alloc([]const u8, s.shortcuts.items.len);
    for (s.shortcuts.items, lines) |sc, *line| line.* = try std.fmt.allocPrint(al, "{s}\t{s}\t{s}", .{ sc.keys, sc.action, sc.args });
    try writeList(kf, "shortcuts", "bindings", lines);
    return kf;
}

const Read = enum { ok, missing, broken };

/// Reads settings.ini into `kf`, keeping its comments and the keys Renux doesn't know.
fn readFile(kf: *glib.KeyFile) Read {
    const f = file() orelse return .missing;
    defer gpa.free(f);
    var err: ?*glib.Error = null;
    if (kf.loadFromFile(f.ptr, .{ .keep_comments = true, .keep_translations = true }, &err) != 0) return .ok;
    const e = err orelse return .broken;
    defer e.free();
    if (e.matches(glib.fileErrorQuark(), @backingInt(glib.FileError.noent)) != 0) return .missing;
    log.warn("settings.ini can't be read, so it is left as it is: {s}", .{if (e.f_message) |m| std.mem.span(m) else "unknown error"});
    return .broken;
}

const unreadable = "settings.ini can't be read, so changes made now aren't saved. Fix or remove the file.";
const unwritable = "settings.ini can't be written, so changes made now aren't saved.";

/// What this process last read from or wrote to the file. A save writes only the keys that
/// differ from it, so the changes another Renux window made in the meantime stay.
var base: ?*glib.KeyFile = null;
var dirty = false;
var paths_dirty = false;
var timer: c_uint = 0;

/// The app was first called Compy and kept its files in ~/.config/compy under a [compy] group.
/// A person who has those and nothing under the new name keeps them: the folder is renamed,
/// custom themes and all, and the group with it.
fn adoptOldName() void {
    const new = dir() orelse return;
    defer gpa.free(new);
    if (glib.fileTest(new.ptr, .{ .exists = true }) != 0) return;
    const old = std.fmt.allocPrintSentinel(gpa, "{s}/compy", .{configDir()}, 0) catch return;
    defer gpa.free(old);
    if (glib.fileTest(old.ptr, .{ .is_dir = true }) == 0) return;
    if (std.c.rename(old.ptr, new.ptr) != 0) return;
    const f = file() orelse return;
    defer gpa.free(f);
    var contents: [*]u8 = undefined;
    var len: usize = 0;
    if (glib.fileGetContents(f.ptr, &contents, &len, null) == 0) return;
    defer glib.free(contents);
    const text = std.mem.replaceOwned(u8, gpa, contents[0..len], "[compy]", "[renux]") catch return;
    defer gpa.free(text);
    _ = glib.fileSetContents(f.ptr, @ptrCast(text.ptr), @intCast(text.len), null);
}

test adoptOldName {
    var tmp_buf: [64]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "/tmp/renux-adopt-{d}", .{std.c.getpid()}, 0) catch unreachable;
    var path_buf: [128]u8 = undefined;
    const old = std.fmt.bufPrintSentinel(&path_buf, "{s}/compy", .{tmp}, 0) catch unreachable;
    _ = glib.mkdirWithParents(old.ptr, 0o700);
    var ini_buf: [160]u8 = undefined;
    const old_ini = std.fmt.bufPrintSentinel(&ini_buf, "{s}/settings.ini", .{old}, 0) catch unreachable;
    const before = "[compy]\nfont-size=17\n";
    _ = glib.fileSetContents(old_ini.ptr, before, before.len, null);
    const saved = test_dir;
    test_dir = tmp;
    defer test_dir = saved;
    adoptOldName();
    const f = file().?;
    defer gpa.free(f);
    var contents: [*]u8 = undefined;
    var len: usize = 0;
    try std.testing.expect(glib.fileGetContents(f.ptr, &contents, &len, null) != 0);
    defer glib.free(contents);
    try std.testing.expectEqualStrings("[renux]\nfont-size=17\n", contents[0..len]);
    try std.testing.expect(glib.fileTest(old.ptr, .{ .exists = true }) == 0);
    _ = std.c.unlink(f.ptr);
    const d = dir().?;
    defer gpa.free(d);
    _ = std.c.rmdir(d.ptr);
    _ = std.c.rmdir(tmp.ptr);
}

pub fn load() void {
    adoptOldName();
    const kf = glib.KeyFile.new();
    defer kf.unref();
    problem = if (readFile(kf) == .broken) unreadable else null;
    readScalars(kf, &current);
    const s = &current;
    readList(kf, "links", "trusted", &s.trusted_schemes);
    const adopted = loadRecentPaths(kf);
    {
        var lines: std.ArrayList([]u8) = .empty;
        defer {
            for (lines.items) |l| gpa.free(l);
            lines.deinit(gpa);
        }
        readList(kf, "shortcuts", "bindings", &lines);
        for (lines.items) |line| {
            var parts = std.mem.splitScalar(u8, line, '\t');
            const k = parts.next() orelse continue;
            const act = parts.next() orelse continue;
            appendShortcut(k, act, parts.next() orelse "");
        }
    }
    {
        var labels: std.ArrayList([]u8) = .empty;
        var urls: std.ArrayList([]u8) = .empty;
        var host_icons: std.ArrayList([]u8) = .empty;
        defer for ([_]*std.ArrayList([]u8){ &labels, &urls, &host_icons }) |list| {
            for (list.items) |l| gpa.free(l);
            list.deinit(gpa);
        };
        readList(kf, "hosts", "labels", &labels);
        readList(kf, "hosts", "urls", &urls);
        readList(kf, "hosts", "icons", &host_icons);
        for (0..@min(labels.items.len, urls.items.len)) |i| {
            addHostNoSave(labels.items[i], urls.items[i]);
            const icon = if (i < host_icons.items.len) std.meta.stringToEnum(HostIcon, host_icons.items[i]) else null;
            if (icon) |ic| for (current.hosts.items) |*h| if (std.mem.eql(u8, h.url, std.mem.trimEnd(u8, urls.items[i], "/"))) {
                h.icon = ic;
            };
        }
    }
    if (base) |old| old.unref();
    base = toKeyFile(&current) catch null;
    dirty = false;
    // Written to state.ini, and settings.ini rewritten without them.
    if (adopted) {
        saveRecentPaths();
        save();
    }
    adoptOldGrouping(kf);
    migrateOldServer();
}

/// Reads the recent folders from state.ini. Older versions kept them in settings.ini's [paths],
/// taken from there while state.ini doesn't exist yet. True when they were.
fn loadRecentPaths(settings_kf: *glib.KeyFile) bool {
    const f = stateFile() orelse return false;
    defer gpa.free(f);
    const kf = glib.KeyFile.new();
    defer kf.unref();
    if (kf.loadFromFile(f.ptr, .{}, null) != 0) {
        readList(kf, "paths", "recent", &current.recent_paths);
        return false;
    }
    readList(settings_kf, "paths", "recent", &current.recent_paths);
    return settings_kf.hasGroup("paths") != 0;
}

/// Notes that the recent folders changed, written with the next save without touching
/// settings.ini, so a pane changing folder doesn't change the person's settings file.
fn saveRecentPaths() void {
    paths_dirty = true;
    if (timer == 0) timer = glib.timeoutAdd(1000, &onTimer, null);
}

fn flushRecentPaths() void {
    const kf = glib.KeyFile.new();
    defer kf.unref();
    writeList(kf, "paths", "recent", current.recent_paths.items) catch return;
    const d = std.fmt.allocPrintSentinel(gpa, "{s}/renux", .{stateRoot()}, 0) catch return;
    defer gpa.free(d);
    _ = glib.mkdirWithParents(d.ptr, 0o700);
    const f = stateFile() orelse return;
    defer gpa.free(f);
    var err: ?*glib.Error = null;
    if (kf.saveToFile(f.ptr, &err) == 0) {
        if (err) |e| {
            log.warn("state.ini can't be written: {s}", .{if (e.f_message) |m| std.mem.span(m) else "unknown error"});
            e.free();
        }
        return;
    }
    paths_dirty = false;
}

/// Grouping was once a switch for sessions alone. Someone who had it on keeps it, written
/// under the new key on the next save.
fn adoptOldGrouping(kf: *glib.KeyFile) void {
    inline for (.{ .{ "overview_grouping", "overview-by-session" }, .{ "board_grouping", "board-by-session" } }) |p| {
        if (kf.getString("renux", comptime keyOf(p[0]), null)) |set| {
            glib.free(set);
        } else if (boolean(kf, p[1], false)) {
            @field(current, p[0]) = .session;
            save();
        }
    }
}

fn appendShortcut(keys: []const u8, action: []const u8, args: []const u8) void {
    const k = gpa.dupe(u8, keys) catch return;
    const act = gpa.dupe(u8, action) catch return gpa.free(k);
    const ar = gpa.dupe(u8, args) catch {
        gpa.free(k);
        return gpa.free(act);
    };
    current.shortcuts.append(gpa, .{ .keys = k, .action = act, .args = ar }) catch {
        gpa.free(k);
        gpa.free(act);
        gpa.free(ar);
    };
}

/// The first version kept one server address in ~/.config/renux/server.
fn migrateOldServer() void {
    if (current.hosts.items.len > 0) return;
    const old = std.fmt.allocPrintSentinel(gpa, "{s}/renux/server", .{configDir()}, 0) catch return;
    defer gpa.free(old);
    var contents: [*]u8 = undefined;
    var len: usize = 0;
    if (glib.fileGetContents(old.ptr, &contents, &len, null) == 0) return;
    defer glib.free(contents);
    const url = std.mem.trim(u8, contents[0..len], " \n\r\t");
    if (url.len == 0) return;
    addHostNoSave(labelFor(url), url);
    save();
}

/// A short name for an address: its host part, before any dot.
pub fn labelFor(url: []const u8) []const u8 {
    // A socket is only ever this computer's own server.
    if (std.mem.startsWith(u8, url, "unix://")) return "This Computer";
    if (@import("../rex/ssh.zig").isSsh(url)) {
        const address = @import("../rex/ssh.zig").parse(url) catch return "SSH host";
        const host = address.host;
        if (std.mem.indexOfScalar(u8, host, ':') != null or std.ascii.isDigit(host[0])) return host;
        return host[0 .. std.mem.indexOfScalar(u8, host, '.') orelse host.len];
    }
    var rest = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
    rest = rest[0 .. std.mem.indexOfAny(u8, rest, ":/") orelse rest.len];
    // A numeric address says nothing without all of it.
    if (rest.len > 0 and std.ascii.isDigit(rest[0])) return rest;
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '.') orelse rest.len];
}

fn addHostNoSave(label: []const u8, url: []const u8) void {
    // One entry per address, which also drops repeats saved before this check.
    const clean = std.mem.trimEnd(u8, url, "/");
    for (current.hosts.items) |h| if (std.mem.eql(u8, h.url, clean)) return;
    current.hosts.append(gpa, .{
        .label = gpa.dupe(u8, label) catch return,
        .url = gpa.dupe(u8, std.mem.trimEnd(u8, url, "/")) catch return,
    }) catch {};
}

pub fn addHost(label: []const u8, url: []const u8) void {
    addHostNoSave(label, url);
    // Written at once: a window opened next is another process, which reads the file.
    save();
    flush();
}

/// Gives the saved host with this address another name. A name left empty is the one made
/// from the address. False if no saved host has the address.
pub fn renameHost(url: []const u8, label: []const u8) bool {
    const h = savedHost(url) orelse return false;
    const name = std.mem.trim(u8, label, " \t");
    const copy = gpa.dupe(u8, if (name.len > 0) name else labelFor(h.url)) catch return false;
    gpa.free(h.label);
    h.label = copy;
    save();
    flush();
    return true;
}

/// Shows the saved host with this address as `icon`. False if no saved host has the address.
pub fn setHostIcon(url: []const u8, icon: HostIcon) bool {
    const h = savedHost(url) orelse return false;
    h.icon = icon;
    save();
    flush();
    return true;
}

fn savedHost(url: []const u8) ?*Host {
    const clean = std.mem.trimEnd(u8, url, "/");
    for (current.hosts.items) |*h| if (std.mem.eql(u8, h.url, clean)) return h;
    return null;
}

/// Moves the saved host with this address to just before the one with the address `before`,
/// or to the end of the list.
pub fn moveHost(url: []const u8, before: ?[]const u8) void {
    const from = hostIndex(url) orelse return;
    const h = current.hosts.orderedRemove(from);
    const to = (if (before) |b| hostIndex(b) else null) orelse current.hosts.items.len;
    current.hosts.insertAssumeCapacity(to, h);
    save();
    flush();
}

fn hostIndex(url: []const u8) ?usize {
    const clean = std.mem.trimEnd(u8, url, "/");
    for (current.hosts.items, 0..) |h, i| if (std.mem.eql(u8, h.url, clean)) return i;
    return null;
}

pub fn removeHost(index: usize) void {
    if (index >= current.hosts.items.len) return;
    const h = current.hosts.orderedRemove(index);
    gpa.free(h.label);
    gpa.free(h.url);
    save();
    flush();
}

pub fn setString(slot: *[]u8, value: []const u8) void {
    const copy = gpa.dupe(u8, value) catch return;
    gpa.free(slot.*);
    slot.* = copy;
    save();
}

/// The folder the settings file lives in, for watching it. The caller frees it.
pub fn folder() ?[:0]u8 {
    return dir();
}

/// Reads the file again after something else wrote it: a script that switches themes, another
/// Renux window, an editor. Whatever this window has yet to save is written first, so nothing
/// is lost either way. Only plain settings are taken up, not the lists (hosts, shortcuts,
/// recent folders), which a running window keeps as they are. True if any setting changed.
pub fn reload() bool {
    if (dirty) flush();
    const kf = glib.KeyFile.new();
    defer kf.unref();
    if (readFile(kf) != .ok) return false;
    var fresh: Settings = undefined;
    readScalars(kf, &fresh);
    var changed = false;
    inline for (fields.field_names, fields.field_types) |name, T| {
        if (comptime isList(T)) continue;
        if (T == []u8) {
            if (std.mem.eql(u8, @field(current, name), @field(fresh, name))) {
                gpa.free(@field(fresh, name));
            } else {
                gpa.free(@field(current, name));
                @field(current, name) = @field(fresh, name);
                changed = true;
            }
        } else if (!std.meta.eql(@field(current, name), @field(fresh, name))) {
            @field(current, name) = @field(fresh, name);
            changed = true;
        }
    }
    if (changed) {
        // What was read is what the file holds, so the next save leaves those keys alone.
        if (toKeyFile(&current)) |now| {
            if (base) |old| old.unref();
            base = now;
        } else |_| {}
    }
    return changed;
}

/// Notes that a setting changed. The file is written a second later, so a burst of changes
/// (a spinner held down, a pane changing folder over and over) is one write.
pub fn save() void {
    dirty = true;
    if (timer == 0) timer = glib.timeoutAdd(1000, &onTimer, null);
}

fn onTimer(_: ?*anyopaque) callconv(.c) c_int {
    timer = 0;
    flush();
    return 0;
}

/// Writes what changed now: as Renux quits, and for changes another window is about to read.
pub fn flush() void {
    if (timer != 0) {
        _ = glib.Source.remove(timer);
        timer = 0;
    }
    // A test that hasn't set up a folder of its own never reaches the person's real settings.
    if (@import("builtin").is_test and test_dir == null) return;
    if (paths_dirty) flushRecentPaths();
    if (!dirty) return;
    const mine = toKeyFile(&current) catch return;
    var keep = false;
    defer if (!keep) mine.unref();
    // The file as it is now, which another window may have written since this one read it.
    const disk = glib.KeyFile.new();
    defer disk.unref();
    if (readFile(disk) == .broken) {
        problem = unreadable;
        return;
    }
    merge(disk, mine, base);
    // Recent folders from older versions, now in state.ini.
    _ = disk.removeGroup("paths", null);
    const d = dir() orelse return;
    defer gpa.free(d);
    _ = glib.mkdirWithParents(d.ptr, 0o700);
    const f = file() orelse return;
    defer gpa.free(f);
    var err: ?*glib.Error = null;
    if (disk.saveToFile(f.ptr, &err) == 0) {
        if (err) |e| {
            log.warn("settings.ini can't be written: {s}", .{if (e.f_message) |m| std.mem.span(m) else "unknown error"});
            e.free();
        }
        problem = unwritable;
        return;
    }
    problem = null;
    dirty = false;
    if (base) |old| old.unref();
    base = mine;
    keep = true;
}

fn sameValue(kf: ?*glib.KeyFile, group: [*:0]const u8, key: [*:0]const u8, value: [*:0]const u8) bool {
    const other = (kf orelse return false).getValue(group, key, null) orelse return false;
    defer glib.free(other);
    return std.mem.eql(u8, std.mem.span(other), std.mem.span(value));
}

/// Copies into `disk` every key of `mine` whose value isn't the one in `since`.
fn merge(disk: *glib.KeyFile, mine: *glib.KeyFile, since: ?*glib.KeyFile) void {
    const groups = mine.getGroups(null);
    defer glib.strfreev(@ptrCast(groups));
    var gi: usize = 0;
    while (groups[gi]) |group| : (gi += 1) {
        const names = mine.getKeys(group, null, null) orelse continue;
        defer glib.strfreev(@ptrCast(names));
        // A host's label and address are two lists that only make sense together.
        var whole_group = false;
        if (std.mem.eql(u8, std.mem.span(group), "hosts")) {
            var hi: usize = 0;
            while (names[hi]) |key| : (hi += 1) {
                const value = mine.getValue(group, key, null) orelse continue;
                defer glib.free(value);
                if (!sameValue(since, group, key, value)) whole_group = true;
            }
        }
        var ki: usize = 0;
        while (names[ki]) |key| : (ki += 1) {
            const value = mine.getValue(group, key, null) orelse continue;
            defer glib.free(value);
            if (whole_group or !sameValue(since, group, key, value)) disk.setValue(group, key, value);
        }
    }
}

fn clearForTest() void {
    if (timer != 0) _ = glib.Source.remove(timer);
    timer = 0;
    if (base) |old| old.unref();
    base = null;
    dirty = false;
    paths_dirty = false;
    problem = null;
}

/// A folder of its own for one test's settings.ini, with `text` in the file when given.
fn testFolder(text: ?[]const u8) ![:0]u8 {
    const tmp = glib.Dir.makeTmp("renux-test-XXXXXX", null) orelse return error.NoTempFolder;
    defer glib.free(tmp);
    const root = try gpa.dupeSentinel(u8, std.mem.span(tmp), 0);
    test_dir = root;
    clearForTest();
    if (text) |t| {
        const d = dir().?;
        defer gpa.free(d);
        _ = glib.mkdirWithParents(d.ptr, 0o700);
        try writeTestFile(t);
    }
    return root;
}

fn writeTestFile(text: []const u8) !void {
    const f = file().?;
    defer gpa.free(f);
    if (glib.fileSetContents(f.ptr, @ptrCast(text.ptr), @intCast(text.len), null) == 0) return error.WriteFailed;
}

fn readTestFile() ![]u8 {
    const f = file().?;
    defer gpa.free(f);
    var contents: [*]u8 = undefined;
    var len: usize = 0;
    if (glib.fileGetContents(f.ptr, &contents, &len, null) == 0) return error.ReadFailed;
    defer glib.free(contents);
    return gpa.dupe(u8, contents[0..len]);
}

fn removeTestFolder(root: [:0]u8) void {
    if (stateFile()) |f| {
        _ = glib.unlink(f.ptr);
        gpa.free(f);
    }
    if (file()) |f| {
        _ = glib.unlink(f.ptr);
        gpa.free(f);
    }
    if (dir()) |d| {
        _ = glib.rmdir(d.ptr);
        gpa.free(d);
    }
    _ = glib.rmdir(root.ptr);
    clearForTest();
    test_dir = null;
    gpa.free(root);
}

test "every setting comes back as it was saved" {
    const root = try testFolder(null);
    defer removeTestFolder(root);
    load();
    try std.testing.expectEqualStrings("Monospace 11", current.font);
    try std.testing.expectEqualStrings("Solarized Light", current.theme_light);
    try std.testing.expect(current.show_headers and !current.tight);
    try std.testing.expect(!current.keep_awake_while_working);
    setString(&current.font, "Iosevka 13");
    current.tight = true;
    current.keep_awake_while_working = true;
    current.pad_x = 12;
    current.cursor_style = .bar;
    current.highlight_color = 0x4fe3c1;
    current.recent_paths_shown = false;
    addHostNoSave("box", "http://box:8765/");
    addRecentPath("/srv/app");
    setShortcut("pane.close", "", "ctrl+a x");
    flush();
    load();
    try std.testing.expectEqualStrings("Iosevka 13", current.font);
    try std.testing.expect(current.tight);
    try std.testing.expect(current.keep_awake_while_working);
    try std.testing.expectEqual(@as(f64, 12), current.pad_x);
    try std.testing.expectEqual(CursorStyle.bar, current.cursor_style);
    try std.testing.expectEqual(@as(u32, 0x4fe3c1), current.highlight_color);
    try std.testing.expect(!current.recent_paths_shown);
    try std.testing.expectEqual(@as(usize, 1), current.hosts.items.len);
    try std.testing.expectEqualStrings("http://box:8765", current.hosts.items[0].url);
    try std.testing.expectEqualStrings("/srv/app", current.recent_paths.items[0]);
    try std.testing.expectEqualStrings("ctrl+a x", current.shortcuts.items[0].keys);
    // The keys in the file are the ones older versions wrote.
    const text = try readTestFile();
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "padding-x=12") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "recent-paths=false") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "cursor-style=bar") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "keep-awake-while-working=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[paths]") == null);
}

test "recent folders move from settings.ini to state.ini" {
    const root = try testFolder("[renux]\ntheme=Nord\n\n[paths]\nrecent=/old;\n");
    defer removeTestFolder(root);
    load();
    try std.testing.expectEqualStrings("/old", current.recent_paths.items[0]);
    flush();
    const text = try readTestFile();
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "[paths]") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "theme=Nord") != null);
    // A folder change writes state.ini only.
    addRecentPath("/new");
    flush();
    const after = try readTestFile();
    defer gpa.free(after);
    try std.testing.expectEqualStrings(text, after);
    load();
    try std.testing.expectEqualStrings("/new", current.recent_paths.items[0]);
    try std.testing.expectEqualStrings("/old", current.recent_paths.items[1]);
}

test "a save keeps what another window wrote, unknown keys and comments" {
    const root = try testFolder("# mine\n[renux]\ntheme=Nord\nfrom-the-future=1\n");
    defer removeTestFolder(root);
    load();
    try std.testing.expectEqualStrings("Nord", current.theme);
    // Another window changes the theme and adds a host while this one is open.
    try writeTestFile("# mine\n[renux]\ntheme=Dracula\nfrom-the-future=1\n\n[hosts]\nlabels=box;\nurls=http://box:8765;\n");
    current.tight = true;
    save();
    flush();
    const text = try readTestFile();
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "theme=Dracula") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "from-the-future=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "# mine") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "tight=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "labels=box;") != null);
    // What this window didn't change isn't written at all.
    try std.testing.expect(std.mem.indexOf(u8, text, "font=") == null);
}

test "collapsing spawned windows is opt-in and independent of grouping" {
    const root = try testFolder("[renux]\ngroup-spawned-windows=true\n");
    defer removeTestFolder(root);
    load();
    try std.testing.expect(!current.collapse_spawned_windows);
    current.collapse_spawned_windows = true;
    save();
    flush();
    load();
    try std.testing.expect(current.group_spawned_windows and current.collapse_spawned_windows);
    try std.testing.expectEqual(Subagents.flat, current.board_subagents);
}

test "the former hide-spawned-agents switch is respected until a display mode is chosen" {
    const root = try testFolder("[renux]\nhide-spawned-agents=true\n");
    defer removeTestFolder(root);
    load();
    try std.testing.expectEqual(Subagents.hidden, current.board_subagents);
    current.board_subagents = .flat;
    save();
    flush();
    load();
    try std.testing.expectEqual(Subagents.flat, current.board_subagents);
}

test "board Git details are opt-in and project grouping is only for the board" {
    const root = try testFolder("[renux]\nboard-grouping=project\noverview-grouping=project\nboard-pull-requests=true\n");
    defer removeTestFolder(root);
    load();
    try std.testing.expectEqual(Subagents.flat, current.board_subagents);
    try std.testing.expect(!current.board_projects and !current.board_branches and !current.board_track_pull_requests);
    try std.testing.expect(!current.board_attention_reasons and !current.board_compact and !current.board_hide_idle and !current.board_git_summary);
    try std.testing.expectEqual(Grouping.none, boardGrouping());
    try std.testing.expectEqual(Grouping.none, current.overview_grouping);
    current.board_subagents = .grouped;
    current.board_projects = true;
    current.board_track_pull_requests = true;
    current.board_attention_reasons = true;
    current.board_compact = true;
    current.board_hide_idle = true;
    current.board_git_summary = true;
    save();
    flush();
    load();
    try std.testing.expectEqual(Grouping.project, boardGrouping());
    try std.testing.expectEqual(Subagents.grouped, current.board_subagents);
    try std.testing.expect(!current.board_branches and current.board_track_pull_requests);
    try std.testing.expect(!trackAgentPulls());
    current.agent_board = true;
    try std.testing.expectEqual(@import("builtin").os.tag == .linux, trackAgentPulls());
    current.board_track_pull_requests = false;
    try std.testing.expect(!trackAgentPulls());
    try std.testing.expect(current.board_attention_reasons and current.board_compact and current.board_hide_idle and current.board_git_summary);
}

test "grouping by session from before By host is kept, and a newer choice wins" {
    const root = try testFolder("[renux]\noverview-by-session=true\nboard-by-session=true\nboard-grouping=host\n");
    defer removeTestFolder(root);
    load();
    try std.testing.expectEqual(Grouping.session, current.overview_grouping);
    try std.testing.expectEqual(Grouping.host, current.board_grouping);
    flush();
    const text = try readTestFile();
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "overview-grouping=session") != null);
}

test "a host keeps the name and icon picked for it" {
    const root = try testFolder("[hosts]\nlabels=This Computer;box;\nurls=unix:///run/rex.sock;http://box:8765;\n");
    defer removeTestFolder(root);
    const forget = struct {
        fn hosts() void {
            for (current.hosts.items) |h| {
                gpa.free(h.label);
                gpa.free(h.url);
            }
            current.hosts.clearRetainingCapacity();
        }
    }.hosts;
    forget();
    defer forget();
    load();
    try std.testing.expectEqual(HostIcon.laptop, iconFor("unix:///run/rex.sock"));
    try std.testing.expectEqual(HostIcon.server, iconFor("http://box:8765/"));
    try std.testing.expect(renameHost("http://box:8765", "  Basement Pi "));
    try std.testing.expect(setHostIcon("http://box:8765", .board));
    try std.testing.expect(!renameHost("http://elsewhere:1", "x"));
    const text = try readTestFile();
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "labels=This Computer;Basement Pi;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icons=;board;") != null);
    forget();
    load();
    try std.testing.expectEqualStrings("Basement Pi", current.hosts.items[1].label);
    try std.testing.expectEqual(HostIcon.board, iconFor("http://box:8765"));
    try std.testing.expectEqual(@as(?HostIcon, null), current.hosts.items[0].icon);
    // An empty name goes back to the one made from the address.
    try std.testing.expect(renameHost("http://box:8765", ""));
    try std.testing.expectEqualStrings("box", current.hosts.items[1].label);
}

test "a settings file that can't be read is left alone" {
    const broken = "[renux\ntheme=Nord\n";
    const root = try testFolder(broken);
    defer removeTestFolder(root);
    load();
    try std.testing.expect(problem != null);
    try std.testing.expectEqualStrings("", current.theme);
    current.tight = true;
    save();
    flush();
    const text = try readTestFile();
    defer gpa.free(text);
    try std.testing.expectEqualStrings(broken, text);
    // Once the file is fixed, the change waiting to be saved goes in.
    try writeTestFile("[renux]\ntheme=Nord\n");
    flush();
    try std.testing.expect(problem == null);
    const fixed = try readTestFile();
    defer gpa.free(fixed);
    try std.testing.expect(std.mem.indexOf(u8, fixed, "theme=Nord") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixed, "tight=true") != null);
}

test "labels from addresses" {
    try std.testing.expectEqualStrings("my-mac-rex", labelFor("https://my-mac-rex.tail0000.ts.net"));
    try std.testing.expectEqualStrings("127.0.0.1", labelFor("http://127.0.0.1:18765"));
    try std.testing.expectEqualStrings("box", labelFor("box:8765"));
    try std.testing.expectEqualStrings("box", labelFor("ssh://alice@box.example:2222"));
    try std.testing.expectEqualStrings("::1", labelFor("ssh://alice@[::1]:2222"));
    try std.testing.expectEqualStrings("This Computer", labelFor("unix:///run/user/1000/rex/server.sock"));
}

test "a host moved in the sidebar is saved in its new place, with its name and icon" {
    const root = try testFolder("[hosts]\nlabels=This Computer;box;atlas;\nurls=unix:///run/rex.sock;http://box:8765;http://atlas:8765;\nicons=;board;;\n");
    defer removeTestFolder(root);
    const forget = struct {
        fn hosts() void {
            for (current.hosts.items) |h| {
                gpa.free(h.label);
                gpa.free(h.url);
            }
            current.hosts.clearRetainingCapacity();
        }
    }.hosts;
    forget();
    defer forget();
    load();
    // The last host to the front, before the first.
    moveHost("http://atlas:8765/", "unix:///run/rex.sock");
    try std.testing.expectEqualStrings("atlas", current.hosts.items[0].label);
    // The first to the end, and a host nobody saved moves nothing.
    moveHost("http://atlas:8765", null);
    moveHost("http://elsewhere:1", null);
    moveHost("unix:///run/rex.sock", "http://atlas:8765");
    const text = try readTestFile();
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "labels=box;This Computer;atlas;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "urls=http://box:8765;unix:///run/rex.sock;http://atlas:8765;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "icons=board;;;") != null);
}
