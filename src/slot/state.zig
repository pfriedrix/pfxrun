const std = @import("std");
const Io = std.Io;

pub const Stamp = [3]i64;

pub const Entry = struct {
    path: []const u8,
    src: Stamp,
    dst: Stamp,
};

pub const Built = struct {
    source: []const u8,
    head: []const u8,
    args: u64,
    files: u64,
    products: u64,
};

pub const State = struct {
    source: ?[]const u8 = null,
    head: ?[]const u8 = null,
    used_at: ?i64 = null,
    built: ?Built = null,
    files: []const Entry = &.{},

    pub fn index(self: State, gpa: std.mem.Allocator) !std.StringHashMapUnmanaged(Entry) {
        var map: std.StringHashMapUnmanaged(Entry) = .empty;
        try map.ensureTotalCapacity(gpa, @intCast(self.files.len));
        for (self.files) |entry| map.putAssumeCapacity(entry.path, entry);
        return map;
    }
};

pub fn filesKey(files: []const Entry) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    for (files) |entry| {
        hasher.update(entry.path);
        hasher.update(&.{0});
        hasher.update(std.mem.sliceAsBytes(&entry.src));
        hasher.update(std.mem.sliceAsBytes(&entry.dst));
    }
    return hasher.final();
}

pub fn argsKey(argv: []const []const u8) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    for (argv) |word| {
        hasher.update(word);
        hasher.update(&.{0});
    }
    return hasher.final();
}

pub fn stampOf(stat: Io.File.Stat) Stamp {
    return .{
        @intCast(stat.size),
        @intCast(stat.mtime.nanoseconds),
        @intCast(@as(u32, @intCast(stat.permissions.toMode())) | kindBits(stat.kind)),
    };
}

fn kindBits(kind: Io.File.Kind) u32 {
    return switch (kind) {
        .sym_link => 0o120000,
        .directory => 0o040000,
        .file => 0o100000,
        else => 0,
    };
}

pub fn load(gpa: std.mem.Allocator, io: Io, path: []const u8) State {
    const raw = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 << 20)) catch return .{};
    return std.json.parseFromSliceLeaky(State, gpa, raw, .{ .ignore_unknown_fields = true }) catch .{};
}

pub fn save(gpa: std.mem.Allocator, io: Io, path: []const u8, state: State) !void {
    const body = try std.json.Stringify.valueAlloc(gpa, state, .{});
    const staged = try std.fmt.allocPrint(gpa, "{s}.writing", .{path});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = staged, .data = body });
    try Io.Dir.renameAbsolute(staged, path, io);
}

test "a state written and read back keeps every file's stamps, and a broken file reads as nothing known" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ dir, "state.json" });

    const written: State = .{
        .source = "/w/ab-1",
        .head = "abc123",
        .used_at = 1700000000,
        .files = &.{.{ .path = "App/A.swift", .src = .{ 10, 1_700_000_000_123_456_789, 0o100644 }, .dst = .{ 10, 5, 0o100644 } }},
    };
    try save(arena, std.testing.io, path, written);
    const read = load(arena, std.testing.io, path);
    try std.testing.expectEqualStrings("/w/ab-1", read.source.?);
    try std.testing.expectEqual(@as(usize, 1), read.files.len);
    try std.testing.expectEqual(written.files[0].src, read.files[0].src);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "state.json", .data = "{not json" });
    const broken = load(arena, std.testing.io, path);
    if (broken.files.len != 0 or broken.head != null) {
        std.debug.print("a damaged state must read as empty so the next sync compares every file instead of trusting garbage\n", .{});
        return error.TestUnexpectedResult;
    }
}
