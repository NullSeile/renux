//! A widget drawn through the pane shader, as a pane is: what it holds is drawn into a
//! picture, the shader runs over the picture, and the shader's result is shown in its place.
//! The agent board's columns are each one, and so is the sidebar, so under a CRT shader they
//! are screens like the panes beside them. Each has its own switch (Settings > Effects).
//!
//! Only when what it holds is drawn again: GTK keeps a widget's drawing while nothing in it
//! changes, so a board standing still costs nothing. A shader that moves with time stands
//! still here; only the pane with the keyboard is given frames for it.
const std = @import("std");
const gobject = @import("gobject");
const gtk = @import("gtk");
const shader = @import("../terminal/shader.zig");

const gpa = std.heap.c_allocator;

pub const Shaded = extern struct {
    parent_instance: Parent,
    /// Its pictures and the shader's state, kept between frames. Null once it is disposed.
    pane: ?*shader.Pane,
    /// Which switch in Settings says whether it is shaded.
    target: shader.Target,

    pub const Parent = gtk.Widget;
    const Self = @This();

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "RenuxShaded",
        .classInit = &Class.init,
        .parent_class = &Class.parent,
    });

    /// A widget that holds `child` and draws it through the pane shader while one is on.
    pub fn wrap(child: *gtk.Widget, target: shader.Target) *gtk.Widget {
        const self = gobject.ext.newInstance(Self, .{});
        self.target = target;
        const w = self.as(gtk.Widget);
        w.setLayoutManager(gtk.BinLayout.new().as(gtk.LayoutManager));
        self.pane = gpa.create(shader.Pane) catch null;
        if (self.pane) |p| p.* = .{};
        child.setParent(w);
        return w;
    }

    pub fn as(self: *Self, comptime T: type) *T {
        return gobject.ext.as(T, self);
    }

    fn children(w: *gtk.Widget, sn: *gtk.Snapshot) void {
        var c = w.getFirstChild();
        while (c) |child| : (c = child.getNextSibling()) w.snapshotChild(child, sn);
    }

    fn snapshot(self: *Self, sn: *gtk.Snapshot) callconv(.c) void {
        const w = self.as(gtk.Widget);
        const p = self.pane orelse return children(w, sn);
        if (!shader.shades(self.target)) {
            // Its pictures aren't needed while it is drawn as it is.
            if (p.input != 0) p.deinit();
            return children(w, sn);
        }
        const own = gtk.Snapshot.new();
        children(w, own);
        const node = own.freeToNode() orelse return;
        defer node.unref();
        // No cursor and no keyboard: the shader sees a still screen.
        const look: shader.Look = .{};
        if (!shader.updateInput(p, w, node) or !shader.drawOutput(p, &look, false, sn)) sn.appendNode(node);
    }

    fn dispose(self: *Self) callconv(.c) void {
        const w = self.as(gtk.Widget);
        while (w.getFirstChild()) |child| child.unparent();
        if (self.pane) |p| {
            p.deinit();
            gpa.destroy(p);
            self.pane = null;
        }
        gobject.Object.virtual_methods.dispose.call(Class.parent, self.as(Parent));
    }

    pub const Class = extern struct {
        parent_class: Parent.Class,

        var parent: *Parent.Class = undefined;

        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            gtk.Widget.virtual_methods.snapshot.implement(class, &snapshot);
            gobject.Object.virtual_methods.dispose.implement(class, &dispose);
        }

        pub fn as(class: *Class, comptime T: type) *T {
            return gobject.ext.as(T, class);
        }
    };
};
