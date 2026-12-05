const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Entry = struct {
    key: []const u8,
    value: Value,
};

pub const Sorted = struct {
    object: std.json.ObjectMap,
    previous: ?[]const u8 = null,

    pub fn next(self: *Sorted) ?Entry {
        const keys = self.object.keys();
        var best: ?usize = null;
        for (keys, 0..) |key, i| {
            if (self.previous) |previous| {
                if (!std.mem.lessThan(u8, previous, key)) continue;
            }
            if (best == null or std.mem.lessThan(u8, key, keys[best.?])) best = i;
        }
        const index = best orelse return null;
        self.previous = keys[index];
        return .{ .key = keys[index], .value = self.object.values()[index] };
    }
};

pub fn sorted(object: std.json.ObjectMap) Sorted {
    return .{ .object = object };
}

pub fn parse(arena: Allocator, text: []const u8) error{ OutOfMemory, NotJson }!Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotJson,
    };
}

pub fn compact(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    write(&out.writer, value) catch return error.OutOfMemory;
    return out.written();
}

pub fn write(w: *Io.Writer, value: Value) Io.Writer.Error!void {
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try std.json.Stringify.encodeJsonString(s, .{}, w),
        .array => |array| {
            try w.writeByte('[');
            for (array.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try write(w, item);
            }
            try w.writeByte(']');
        },
        .object => |object| {
            try w.writeByte('{');
            var entries = sorted(object);
            var first = true;
            while (entries.next()) |entry| {
                if (!first) try w.writeByte(',');
                first = false;
                try std.json.Stringify.encodeJsonString(entry.key, .{}, w);
                try w.writeByte(':');
                try write(w, entry.value);
            }
            try w.writeByte('}');
        },
    }
}

fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

pub fn same(a: Value, b: Value) bool {
    switch (a) {
        .object => |object| {
            if (b != .object or b.object.count() != object.count()) return false;
            var entries = object.iterator();
            while (entries.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse return false;
                if (!same(entry.value_ptr.*, other)) return false;
            }
            return true;
        },
        .array => |array| {
            if (b != .array or b.array.items.len != array.items.len) return false;
            for (array.items, b.array.items) |x, y| {
                if (!same(x, y)) return false;
            }
            return true;
        },
        .integer, .float, .number_string => {
            const x = number(a) orelse return false;
            const y = number(b) orelse return false;
            return x == y;
        },
        .string => |s| return b == .string and std.mem.eql(u8, s, b.string),
        .bool => |v| return b == .bool and b.bool == v,
        .null => return b == .null,
    }
}

pub fn nullPath(arena: Allocator, value: Value, at: []const u8) Allocator.Error!?[]const u8 {
    switch (value) {
        .null => return at,
        .object => |object| {
            var entries = sorted(object);
            while (entries.next()) |entry| {
                const child = if (at.len == 0) entry.key else try std.fmt.allocPrint(arena, "{s}.{s}", .{ at, entry.key });
                if (try nullPath(arena, entry.value, child)) |found| return found;
            }
        },
        .array => |list| {
            for (list.items, 0..) |item, i| {
                if (try nullPath(arena, item, try std.fmt.allocPrint(arena, "{s}[{d}]", .{ at, i }))) |found| return found;
            }
        },
        else => {},
    }
    return null;
}

pub fn string(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

pub fn integer(value: ?Value) ?i64 {
    const v = value orelse return null;
    return if (v == .integer) v.integer else null;
}

pub fn items(value: ?Value) []const Value {
    const v = value orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

test "compact JSON sorts keys at every depth and leaves non-ASCII text and slashes unescaped" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const value = try parse(arena, "{\"b\":{\"z\":1,\"a\":[true,null]},\"a\":\"Café / bar\"}");
    try std.testing.expectEqualStrings("{\"a\":\"Café / bar\",\"b\":{\"a\":[true,null],\"z\":1}}", try compact(arena, value));
}

test "text that is not JSON is told apart from JSON that is not an object" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(error.NotJson, parse(arena, "{not json"));
    try std.testing.expect((try parse(arena, "[1]")) == .array);
}

test "two values are the same when they hold the same data, a number however many digits it is printed with and an object in any key order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(same(try parse(arena, "9.99"), try parse(arena, "9.9900000000000002")));
    try std.testing.expect(same(try parse(arena, "3"), try parse(arena, "3.0")));
    try std.testing.expect(same(try parse(arena, "{\"a\":1,\"b\":[\"x\"]}"), try parse(arena, "{\"b\":[\"x\"],\"a\":1}")));
    if (same(try parse(arena, "{\"a\":1}"), try parse(arena, "{\"a\":1,\"b\":2}"))) {
        std.debug.print("a value with a key more read as the same, so a preference the app keeps beside the wanted one would hide a mismatch\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(!same(try parse(arena, "\"1\""), try parse(arena, "1")));
    try std.testing.expect(!same(try parse(arena, "[1,2]"), try parse(arena, "[2,1]")));
    try std.testing.expect(!same(try parse(arena, "true"), try parse(arena, "1")));
}

test "the first null in a value is named by its path, keys in order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("boxes[1].title", (try nullPath(arena, try parse(arena, "{\"boxes\":[{\"title\":\"a\"},{\"title\":null}],\"z\":null}"), "")).?);
    try std.testing.expect(try nullPath(arena, try parse(arena, "{\"a\":[1,{\"b\":false}]}"), "") == null);
}
