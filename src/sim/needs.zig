const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const capabilities = @import("capabilities.zig");

pub const folder = ".pfxrun";
pub const file_name = "needs";

const header =
    \\# What this worktree's task needs back on its simulator, one capability or service per line.
    \\# Written by `pfxrun needs`; read by `pfxrun sim --build`. `pfxrun needs` lists the capabilities.
    \\
;

pub const Read = union(enum) {
    listed: []const []const u8,
    unknown: []const []const u8,
};

pub fn path(arena: Allocator, root: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(arena, &.{ root, folder, file_name });
}

pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Read {
    var listed: std.ArrayList([]const u8) = .empty;
    var unknown: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, raw, '#')) |hash| raw[0..hash] else raw, " \t\r");
        if (line.len == 0) continue;
        const target = if (capabilities.known(line)) &listed else &unknown;
        if (!contains(target.items, line)) try target.append(arena, line);
    }
    if (unknown.items.len > 0) return .{ .unknown = unknown.items };
    return .{ .listed = listed.items };
}

pub fn read(arena: Allocator, io: Io, root: []const u8) (Allocator.Error || error{Unreadable})!Read {
    const text = Io.Dir.cwd().readFileAlloc(io, try path(arena, root), arena, .limited(64 << 10)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{ .listed = &.{} },
        else => return error.Unreadable,
    };
    return parse(arena, text);
}

pub fn write(arena: Allocator, io: Io, root: []const u8, words: []const []const u8) !void {
    const dir = try std.fs.path.join(arena, &.{ root, folder });
    if (words.len == 0) {
        Io.Dir.cwd().deleteFile(io, try path(arena, root)) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return;
    }
    try Io.Dir.cwd().createDirPath(io, dir);
    const ignore = try std.fs.path.join(arena, &.{ dir, ".gitignore" });
    if (Io.Dir.cwd().statFile(io, ignore, .{})) |_| {} else |_| {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore, .data = "*\n" });
    }
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(arena, header);
    for (words) |word| {
        try body.appendSlice(arena, word);
        try body.append(arena, '\n');
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try path(arena, root), .data = body.items });
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, item)) return true;
    }
    return false;
}

test "a needs file lists capabilities and service names, skips comments and blank lines, and keeps each once" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const got = try parse(arena, "# for the push work\npush\n\n  location  # map screen\ncom.example.indexer\npush\n");
    try std.testing.expectEqual(@as(usize, 3), got.listed.len);
    try std.testing.expectEqualStrings("push", got.listed[0]);
    try std.testing.expectEqualStrings("location", got.listed[1]);
    try std.testing.expectEqualStrings("com.example.indexer", got.listed[2]);

    const wrong = try parse(arena, "push\npushes\nlocaton\n");
    if (wrong != .unknown) {
        std.debug.print("a misspelt capability was accepted, so the task gets nothing back and nobody is told\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 2), wrong.unknown.len);
}

test "writing needs leaves a folder git ignores by itself, and clearing them removes the file" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try std.testing.expectEqual(@as(usize, 0), (try read(arena, io, root)).listed.len);
    try write(arena, io, root, &.{ "push", "location" });
    const again = try read(arena, io, root);
    try std.testing.expectEqual(@as(usize, 2), again.listed.len);
    const ignore = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ root, folder, ".gitignore" }), arena, .limited(64));
    if (!std.mem.eql(u8, ignore, "*\n")) {
        std.debug.print("the needs folder is not ignored by its own .gitignore, so a task's needs end up in a commit: {s}\n", .{ignore});
        return error.TestUnexpectedResult;
    }

    try write(arena, io, root, &.{});
    try std.testing.expectEqual(@as(usize, 0), (try read(arena, io, root)).listed.len);
}
