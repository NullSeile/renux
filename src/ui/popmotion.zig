//! How every pop-up comes and goes: the hover card, the file peek and the menus. Each grows in
//! from a little smaller and a few points toward what opened it, fading in, quickly; and it
//! goes faster still. The motion is in the CSS (`popover.pop` in app.zig): this only switches
//! its classes at the right moments.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");

/// How long a pop-up takes to go, which those that close themselves wait out before they do.
pub const leave_ms = 110;

/// Has `pop` come and go as the others do.
pub fn attach(pop: *gtk.Popover) void {
    const w = pop.as(gtk.Widget);
    w.addCssClass("pop");
    _ = gtk.Widget.signals.map.connect(w, ?*anyopaque, &mapped, null, .{});
    _ = gtk.Widget.signals.unmap.connect(w, ?*anyopaque, &unmapped, null, .{});
}

/// Starts `pop` on its way out; it is still on screen until it pops down.
pub fn leave(pop: *gtk.Popover) void {
    pop.as(gtk.Widget).removeCssClass("shown");
}

/// Back after `leave`, before it was gone.
pub fn stay(pop: *gtk.Popover) void {
    pop.as(gtk.Widget).addCssClass("shown");
}

/// The next time it shows, it is there at once, as when the hover card moves to another row.
pub fn skipNext(pop: *gtk.Popover) void {
    pop.as(gtk.Widget).addCssClass("instant");
}

fn mapped(w: *gtk.Widget, _: ?*anyopaque) callconv(.c) void {
    // Which way it opens, for the way it grows: from the side nearest what opened it.
    const side: [:0]const u8 = switch (gtk.Popover.getPosition(@ptrCast(w))) {
        .top => "from-bottom",
        .bottom => "from-top",
        .left => "from-right",
        .right => "from-left",
        else => "from-top",
    };
    for ([_][:0]const u8{ "from-top", "from-bottom", "from-left", "from-right" }) |c| w.removeCssClass(c.ptr);
    w.addCssClass(side.ptr);
    if (w.hasCssClass("instant") != 0 or adw.getEnableAnimations(w) == 0) {
        w.removeCssClass("instant");
        w.addCssClass("shown");
        return;
    }
    // Drawn once as it starts, then on its way: a class added in the same frame would show it
    // at its end at once.
    _ = w.addTickCallback(&reveal, null, null);
}

fn reveal(w: *gtk.Widget, _: *gdk.FrameClock, _: ?*anyopaque) callconv(.c) c_int {
    w.addCssClass("shown");
    return 0;
}

fn unmapped(w: *gtk.Widget, _: ?*anyopaque) callconv(.c) void {
    // Ready to come in again the next time, unless it is to be there at once.
    if (w.hasCssClass("instant") == 0) w.removeCssClass("shown");
}
