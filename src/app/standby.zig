//! Optional one-shot GTK window. No Rex connection, session or terminal until launch.
//! Each visible window still has its own process and can outlive all the others.
const std = @import("std");
const glib = @import("glib");
const gio = @import("gio");
const gtk = @import("gtk");
const App = @import("app.zig").App;
const launch = @import("../single_launch.zig");
const xml =
    \\<node><interface name="dev.renux.Standby"><method name="Open">
    \\<arg type="s" direction="in"/><arg type="s" direction="in"/>
    \\<arg type="b" direction="out"/>
    \\</method></interface></node>
;

var owner: c_uint = 0;
var registration: c_uint = 0;

fn borrowed(_: ?*anyopaque) callconv(.c) void {}

pub fn listen(a: *App) bool {
    var buf: [80]u8 = undefined;
    const dest = launch.name(@import("../main.zig").io, "/proc/self/exe", &buf) orelse return false;
    const bus = a.app.as(gio.Application).getDbusConnection() orelse return false;
    const node = gio.DBusNodeInfo.newForXml(xml, null) orelse return false;
    defer node.unref();
    const methods: gio.DBusInterfaceVTable = .{ .f_method_call = &open, .f_get_property = null, .f_set_property = null, .f_padding = undefined };
    registration = bus.registerObject(launch.path, node.lookupInterface(launch.interface).?, &methods, a, &borrowed, null);
    if (registration == 0) return false;
    owner = gio.busOwnNameOnConnection(bus, dest.ptr, .{ .do_not_queue = true }, null, &lost, a, null);
    return owner != 0;
}

fn lost(_: *gio.DBusConnection, _: [*:0]const u8, ctx: ?*anyopaque) callconv(.c) void {
    const a: *App = @ptrCast(@alignCast(ctx.?));
    if (owner != 0) a.app.as(gio.Application).quit();
}

fn open(bus: *gio.DBusConnection, _: ?[*:0]const u8, _: [*:0]const u8, _: ?[*:0]const u8, _: [*:0]const u8, args: *glib.Variant, call: *gio.DBusMethodInvocation, ctx: ?*anyopaque) callconv(.c) void {
    const a: *App = @ptrCast(@alignCast(ctx.?));
    const target = args.getChildValue(0);
    defer target.unref();
    const id = std.mem.span(target.getString(null));
    const activation = args.getChildValue(1);
    defer activation.unref();
    // A second request while this window is being claimed starts normally instead.
    const accept = owner != 0 and (id.len == 0 or std.mem.startsWith(u8, id, "window:"));
    call.returnValue(glib.Variant.newTuple(&.{glib.Variant.newBoolean(@intFromBool(accept))}, 1));
    if (!accept) return;
    _ = bus.unregisterObject(registration);
    gio.busUnownName(owner);
    owner = 0;
    const token = activation.getString(null);
    if (token[0] != 0) a.window.as(gtk.Window).setStartupId(token);
    a.openPrepared(if (id.len == 0) .new else .{ .existing = std.heap.c_allocator.dupe(u8, id) catch @panic("out of memory") });
    _ = glib.idleAdd(&refill, null);
}

fn refill(_: ?*anyopaque) callconv(.c) c_int {
    var exe: [4096]u8 = undefined;
    const n = std.process.executablePath(@import("../main.zig").io, &exe) catch return 0;
    if (n >= exe.len) return 0;
    exe[n] = 0;
    var argv = [_:null]?[*:0]u8{ @ptrCast(&exe), @constCast("--prepare-single") };
    _ = glib.spawnAsync(null, &argv, null, .{}, null, null, null, null);
    return 0;
}
