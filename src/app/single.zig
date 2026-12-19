//! A standalone client follows one Rex window, never the session's active tab.
const std = @import("std");
const Server = @import("../rex/server.zig").Server;

pub const Mode = union(enum) {
    standby,
    new,
    creating,
    existing: []const u8,
    pinned,
    failed,
};

pub const Selection = union(enum) {
    wait,
    missing,
    show: struct { session: []const u8, window: []const u8 },
};

/// The create reply and the first view can arrive in either order. For a window ID
/// supplied on the command line we don't yet know which session owns it.
pub fn find(mode: Mode, s: *Server, created: ?[]const u8) Selection {
    switch (mode) {
        .creating => {
            const v = s.sessionView(created orelse return .wait) orelse return .wait;
            if (v.windows.len == 0) return .wait;
            return .{ .show = .{ .session = v.session_id, .window = v.windows[0].id } };
        },
        .existing => |id| {
            var complete = true;
            for (s.sessions.items) |session| {
                const v = s.sessionView(session.id) orelse {
                    complete = false;
                    continue;
                };
                if (v.window(id) != null) return .{ .show = .{ .session = session.id, .window = id } };
            }
            return if (complete) .missing else .wait;
        },
        else => return .wait,
    }
}

/// Keep navigation out of both the command palette and Rex keyboard shortcuts.
pub fn allows(action: []const u8) bool {
    for ([_][]const u8{ "client.sidebar.", "client.board.", "client.overview.", "client.tab.move", "session.collapse", "session.expand" }) |prefix| {
        if (std.mem.startsWith(u8, action, prefix)) return false;
    }
    for ([_][]const u8{
        "app.new-window",         "app.new-session",         "app.open-single",           "app.toggle-sidebar",            "app.overview",
        "client.tab.new",         "client.tab.next",         "client.tab.previous",       "client.tab.goto",               "client.tab.close_others",
        "client.tab.mark_unread", "client.tab_style.toggle", "client.visibility.toggle",  "client.host.add",               "client.host.switch",
        "client.host.remove",     "session.select",          "session.new",               "session.switch",                "session.next",
        "session.previous",       "session.new_window",      "session.focus_next_window", "session.focus_previous_window", "pane.go_to",
        "pane.view_activity",
    }) |name| if (std.mem.eql(u8, name, action)) return false;
    return true;
}

test "standalone waits for the right session and never substitutes an active window" {
    const view = @import("../rex/view.zig");
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"session_id":"s","active_window_id":"other","windows":[{"window_id":"first"},{"window_id":"other"}]}
    , .{});
    defer parsed.deinit();
    const v = (try view.parse(parsed.value)).?;
    defer v.destroy();
    const alloc = std.testing.allocator;
    var s: Server = .{ .url = &.{}, .client_label = &.{} };
    defer s.views.deinit(alloc);
    defer s.sessions.deinit(alloc);
    try s.sessions.append(alloc, .{ .id = @constCast("s"), .label = &.{} });
    const target: Mode = .{ .existing = "first" };
    try std.testing.expect(find(target, &s, null) == .wait);
    try std.testing.expect(find(.creating, &s, "s") == .wait);
    try s.views.put(alloc, v.session_id, v);
    try std.testing.expect(find(.creating, &s, null) == .wait);
    try std.testing.expectEqualStrings("first", find(.creating, &s, "s").show.window);
    try std.testing.expectEqualStrings("first", find(target, &s, null).show.window);
    try std.testing.expect(find(.{ .existing = "gone" }, &s, null) == .missing);
    try std.testing.expect(!allows("session.select") and !allows("client.tab.next") and allows("pane.split_right"));
}
