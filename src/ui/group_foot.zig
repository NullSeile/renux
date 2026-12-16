//! The grouping buttons at the foot of the agent board and of the overview.
//! One set serves both and lies over them, so going from one to the other leaves the buttons
//! where they are: only what they are pressed for follows the view, each keeping its own way
//! of grouping. They come in as the first of the two opens and go as the last one closes.
const std = @import("std");
const gtk = @import("gtk");
const app_mod = @import("../app/app.zig");
const settings = @import("../settings/settings.zig");

const gpa = std.heap.c_allocator;

pub const GroupFoot = struct {
    app: *app_mod.App,
    box: *gtk.Box,
    /// In the order of `settings.Grouping` after none.
    buttons: [3]*gtk.ToggleButton = undefined,
    /// The view the buttons group now. While it is none they are fading out as they were.
    view: View = .none,
    /// Set while the buttons are made to show a view's grouping, so their toggles do nothing.
    syncing: bool = false,

    const View = enum { none, board, overview };

    pub fn create(a: *app_mod.App) *GroupFoot {
        const f = gpa.create(GroupFoot) catch @panic("out of memory");
        const box = gtk.Box.new(.horizontal, 8);
        f.* = .{ .app = a, .box = box };
        const w = box.as(gtk.Widget);
        w.addCssClass("group-foot");
        w.setHalign(.end);
        w.setValign(.end);
        w.setCanTarget(0);
        for (&f.buttons, [_][:0]const u8{ "By session", "By host", "By project" }) |*slot, name| {
            const button = gtk.ToggleButton.newWithLabel(name.ptr);
            button.as(gtk.Widget).addCssClass("pill");
            button.as(gtk.Widget).addCssClass("overview-button");
            button.as(gtk.Widget).setFocusable(0);
            box.append(button.as(gtk.Widget));
            _ = gtk.ToggleButton.signals.toggled.connect(button, *GroupFoot, &toggled, f, .{});
            slot.* = button;
        }
        return f;
    }

    pub fn widget(f: *GroupFoot) *gtk.Widget {
        return f.box.as(gtk.Widget);
    }

    /// Brings the buttons in, out, or over to the other view, after the board or the overview
    /// opened or closed. The overview counts as closed from the moment it zooms into a tab.
    pub fn update(f: *GroupFoot) void {
        const a = f.app;
        const view: View = if (a.overview.shown() and !a.overview.goingIn()) .overview else if (a.board.shown()) .board else .none;
        if (view == f.view) return;
        f.view = view;
        const w = f.widget();
        w.setCanTarget(@intFromBool(view != .none));
        if (view == .none) return w.removeCssClass("shown");
        w.addCssClass("shown");
        f.sync();
    }

    /// Presses the button for the grouping the view in front uses.
    pub fn sync(f: *GroupFoot) void {
        const grouping = f.inUse() orelse return;
        f.syncing = true;
        defer f.syncing = false;
        const project = f.buttons[@backingInt(settings.Grouping.project) - 1];
        project.as(gtk.Widget).setVisible(@intFromBool(f.view == .board and settings.current.board_projects));
        for (f.buttons, 1..) |button, i| button.setActive(@intFromBool(@backingInt(grouping) == i));
    }

    fn inUse(f: *GroupFoot) ?settings.Grouping {
        return switch (f.view) {
            .none => null,
            .board => settings.boardGrouping(),
            .overview => settings.current.overview_grouping,
        };
    }

    /// A button going on groups the view its way; the one in use going off ungroups it.
    fn toggled(button: *gtk.ToggleButton, f: *GroupFoot) callconv(.c) void {
        if (f.syncing) return;
        const now = f.inUse() orelse return;
        const i = std.mem.indexOfScalar(*gtk.ToggleButton, &f.buttons, button) orelse return;
        const pressed: settings.Grouping = @fromBackingInt(@intCast(i + 1));
        const want: settings.Grouping = if (button.getActive() != 0) pressed else if (now == pressed) .none else return;
        switch (f.view) {
            .none => {},
            .board => f.app.board.setGrouping(want),
            .overview => f.app.overview.setGrouping(want),
        }
        f.sync();
    }
};
