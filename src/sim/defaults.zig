const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const json = @import("json.zig");

pub const Preference = struct {
    key: []const u8,
    value: Value,
};

pub const Wanted = struct {
    writes: []const Preference,
    deletes: []const []const u8,
};

pub const Loaded = union(enum) {
    wanted: Wanted,
    invalid: []const u8,
};

const max_size = 4 << 20;

pub fn load(arena: Allocator, io: Io, file: []const u8) Allocator.Error!Loaded {
    const text = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(max_size)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{ .invalid = try std.fmt.allocPrint(arena, "There is no defaults file {s}.", .{file}) },
        else => return .{ .invalid = try std.fmt.allocPrint(arena, "The defaults file {s} cannot be read: {s}.", .{ file, @errorName(err) }) },
    };
    return parse(arena, file, text);
}

pub fn parse(arena: Allocator, file: []const u8, text: []const u8) Allocator.Error!Loaded {
    const value = json.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotJson => null,
    };
    if (value == null or value.? != .object) {
        return .{ .invalid = try std.fmt.allocPrint(arena, "The defaults file {s} is not a JSON object of preference keys.", .{file}) };
    }
    var writes: std.ArrayList(Preference) = .empty;
    var deletes: std.ArrayList([]const u8) = .empty;
    var problems: std.ArrayList([]const u8) = .empty;
    var entries = json.sorted(value.?.object);
    while (entries.next()) |entry| {
        if (entry.value == .null) {
            try deletes.append(arena, entry.key);
            continue;
        }
        if (try json.nullPath(arena, entry.value, entry.key)) |at| {
            try problems.append(arena, try std.fmt.allocPrint(arena, "{s} is null inside a value, and a preference cannot hold null; only a whole key can be null, which deletes it", .{at}));
            continue;
        }
        try writes.append(arena, .{ .key = entry.key, .value = entry.value });
    }
    if (problems.items.len > 0) {
        return .{ .invalid = try std.fmt.allocPrint(arena, "The defaults file {s} cannot be written:\n  {s}", .{ file, try std.mem.join(arena, "\n  ", problems.items) }) };
    }
    return .{ .wanted = .{ .writes = writes.items, .deletes = deletes.items } };
}

test "a defaults file sets every key it gives a value and deletes every key it gives null, in key order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const wanted = (try parse(arena, "d.json", "{\"port\": 8800, \"language\": null, \"enabled\": true, \"box\": {\"price\": 9.99}, \"area\": null}")).wanted;
    try std.testing.expectEqual(@as(usize, 3), wanted.writes.len);
    try std.testing.expectEqualStrings("box", wanted.writes[0].key);
    try std.testing.expectEqualStrings("enabled", wanted.writes[1].key);
    try std.testing.expectEqualStrings("port", wanted.writes[2].key);
    try std.testing.expectEqual(@as(i64, 8800), wanted.writes[2].value.integer);
    try std.testing.expectEqual(@as(usize, 2), wanted.deletes.len);
    try std.testing.expectEqualStrings("area", wanted.deletes[0]);
    try std.testing.expectEqualStrings("language", wanted.deletes[1]);
}

test "a null inside a value is refused with its path, since a preference cannot hold one, and a file that is not an object is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const message = (try parse(arena, "/w/d.json", "{\"boxes\": [{\"title\": null}], \"ok\": 1}")).invalid;
    if (std.mem.indexOf(u8, message, "boxes[0].title") == null or std.mem.indexOf(u8, message, "/w/d.json") == null) {
        std.debug.print("the refusal does not say where the null is, so the caller cannot find it: {s}\n", .{message});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect((try parse(arena, "d.json", "[1]")) == .invalid);
    try std.testing.expect((try parse(arena, "d.json", "{nope")) == .invalid);
}
