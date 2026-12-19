//! The keyboard shortcut can hand a launch to a prepared window without loading GTK.
//! Both renux and the small Linux-only renux-single launcher use the same request.
const std = @import("std");
const glib = @import("glib");
const gio = @import("gio");

pub const path = "/dev/renux/Standby";
pub const interface = "dev.renux.Standby";

/// Keep separate displays, private Rex instances and different builds apart.
pub fn name(io: std.Io, binary: []const u8, buf: []u8) ?[:0]const u8 {
    if (@import("builtin").os.tag != .linux or std.c.getenv("RENUX_SERVER") != null) return null;
    const exe = std.Io.Dir.cwd().statFile(io, binary, .{}) catch return null;
    var key = std.hash.Wyhash.init(exe.inode);
    for ([_][:0]const u8{ "WAYLAND_DISPLAY", "DISPLAY", "XDG_CONFIG_HOME", "XDG_RUNTIME_DIR", "REX_RUNTIME_DIR", "HOME" }) |env| {
        if (std.c.getenv(env.ptr)) |value| key.update(std.mem.span(value));
        key.update("\x00");
    }
    return std.fmt.bufPrintSentinel(buf, interface ++ ".w{x}", .{key.final()}, 0) catch null;
}

pub fn offer(io: std.Io, binary: []const u8, id: [:0]const u8) bool {
    var buf: [80]u8 = undefined;
    const dest = name(io, binary, &buf) orelse return false;
    const bus = gio.busGetSync(.session, null, null) orelse return false;
    defer bus.unref();
    const args = glib.Variant.newTuple(&.{
        glib.Variant.newString(id.ptr),
        glib.Variant.newString(std.c.getenv("XDG_ACTIVATION_TOKEN") orelse ""),
    }, 2);
    const result = glib.VariantType.new("(b)");
    defer result.free();
    var failure: ?*glib.Error = null;
    const reply = bus.callSync(dest.ptr, path, interface, "Open", args, result, .{ .no_auto_start = true }, 300, null, &failure) orelse {
        const err = failure orelse return true;
        defer err.free();
        // Fall back only if the call definitely didn't reach a prepared window.
        // A delayed reply is not a rejection: retrying could create two sessions.
        for ([_]gio.DBusError{ .service_unknown, .name_has_no_owner, .unknown_object, .unknown_interface, .unknown_method }) |code| {
            if (err.matches(gio.DBusError.quark(), @backingInt(code)) != 0) return false;
        }
        std.log.warn("could not confirm the launch: {s}", .{err.f_message orelse "D-Bus error"});
        return true;
    };
    defer reply.unref();
    const accepted = reply.getChildValue(0);
    defer accepted.unref();
    return accepted.getBoolean() != 0;
}

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const id = args.next() orelse "";
    if ((id.len != 0 and (!std.mem.startsWith(u8, id, "window:") or id.len == "window:".len)) or args.next() != null) {
        std.debug.print("Usage: renux-single [window:ID]\n", .{});
        std.process.exit(2);
    }
    var dir: [4096]u8 = undefined;
    const n = try std.process.executableDirPath(init.io, &dir);
    var buf: [4096]u8 = undefined;
    const binary = try std.fmt.bufPrint(&buf, "{s}/renux", .{dir[0..n]});
    if (offer(init.io, binary, id)) return;
    // No prepared window, or another request just took it. Start normally.
    const argv = [_][]const u8{ binary, "--single", id };
    return std.process.replace(init.io, .{ .argv = argv[0..if (id.len == 0) @as(usize, 2) else 3] });
}
