const std = @import("std");
const Allocator = std.mem.Allocator;
const plist = @import("plist.zig");

const disabled_marker = "\" => disabled";

pub fn printed(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var services: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len <= disabled_marker.len or line[0] != '"' or !std.mem.endsWith(u8, line, disabled_marker)) continue;
        try services.append(arena, line[1 .. line.len - disabled_marker.len]);
    }
    return services.items;
}

pub fn kept(arena: Allocator, text: []const u8) Allocator.Error!?[]const []const u8 {
    const root = plist.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return null,
    };
    if (root != .object) return null;
    var disabled: std.ArrayList([]const u8) = .empty;
    var entries = root.object.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.* == .bool and entry.value_ptr.bool) try disabled.append(arena, entry.key_ptr.*);
    }
    return disabled.items;
}

pub fn document(arena: Allocator, disabled: []const []const u8) Allocator.Error![]const u8 {
    var object: std.json.ObjectMap = .empty;
    for (disabled) |service| try object.put(arena, service, .{ .bool = true });
    return plist.document(arena, object) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => unreachable,
    };
}

pub fn listPath(arena: Allocator, launchd_dir: []const u8, udid: []const u8) Allocator.Error![]const u8 {
    const folder = try std.fmt.allocPrint(arena, "com.apple.CoreSimulator.SimDevice.{s}", .{udid});
    return std.fs.path.join(arena, &.{ launchd_dir, folder, "disabled.plist" });
}

pub const Drift = struct {
    disable: []const []const u8,
    enable: []const []const u8,

    pub fn none(self: Drift) bool {
        return self.disable.len == 0 and self.enable.len == 0;
    }

    pub fn all(self: Drift, arena: Allocator) Allocator.Error![]const []const u8 {
        return std.mem.concat(arena, []const u8, &.{ self.disable, self.enable });
    }
};

pub fn drift(arena: Allocator, wanted: []const []const u8, found: []const []const u8) Allocator.Error!Drift {
    var disable: std.ArrayList([]const u8) = .empty;
    var enable: std.ArrayList([]const u8) = .empty;
    for (wanted) |service| {
        if (!contains(found, service)) try disable.append(arena, service);
    }
    for (found) |service| {
        if (!contains(wanted, service)) try enable.append(arena, service);
    }
    return .{ .disable = disable.items, .enable = enable.items };
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, item)) return true;
    }
    return false;
}

test "of what launchctl prints, only the services it lists as disabled count, not the enabled ones or the header" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const text = "\n\tdisabled services = {\n\t\t\"com.example.helperd\" => disabled\n\t\t\"com.example.historyd\" => enabled\n\t\t\"com.example.awardsd\" => disabled\n\t}\n";

    const services = try printed(arena_state.allocator(), text);
    try std.testing.expectEqual(@as(usize, 2), services.len);
    try std.testing.expectEqualStrings("com.example.helperd", services[0]);
    try std.testing.expectEqualStrings("com.example.awardsd", services[1]);
}

test "the list launchd keeps for a simulator gives the services set to true, and a file that is not a plist gives no list" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\">\n<dict>\n\t<key>com.example.indexer</key>\n\t<true/>\n\t<key>com.example.tips</key>\n\t<false/>\n</dict>\n</plist>\n";
    const found = (try kept(arena, text)).?;
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("com.example.indexer", found[0]);
    try std.testing.expect(try kept(arena, "not a plist") == null);
    try std.testing.expectEqualStrings("/private/var/tmp/com.apple.CoreSimulator.SimDevice.AAAA/disabled.plist", try listPath(arena, "/private/var/tmp", "AAAA"));
}

test "the list written for a simulator before it boots reads back as exactly the services it names" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const written = try document(arena, &.{ "com.apple.weatherd", "com.example.a&b" });
    const back = (try kept(arena, written)).?;
    if (!(try drift(arena, &.{ "com.apple.weatherd", "com.example.a&b" }, back)).none()) {
        std.debug.print("the seeded list does not read back as written, so the clone boots with other services than its run wants:\n{s}\n", .{written});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 0), (try kept(arena, try document(arena, &.{}))).?.len);
}

test "a drift names what to disable and what to enable again, and none when the lists hold the same services in any order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found = try drift(arena, &.{ "a", "b", "c" }, &.{ "c", "d" });
    try std.testing.expectEqual(@as(usize, 2), found.disable.len);
    try std.testing.expectEqualStrings("a", found.disable[0]);
    try std.testing.expectEqualStrings("b", found.disable[1]);
    try std.testing.expectEqual(@as(usize, 1), found.enable.len);
    try std.testing.expectEqualStrings("d", found.enable[0]);
    try std.testing.expect((try drift(arena, &.{ "a", "b" }, &.{ "b", "a" })).none());
}
