const std = @import("std");
const Io = std.Io;

pub const Holder = struct {
    pid: i64,
    worktree: []const u8,
    label: []const u8,
    since: i64,
};

pub const Held = struct {
    file: Io.File,

    pub fn release(self: Held, io: Io) void {
        self.file.close(io);
    }
};

pub fn tryTake(gpa: std.mem.Allocator, io: Io, path: []const u8, holder: Holder) !?Held {
    if (std.fs.path.dirname(path)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    const file = try Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false });
    errdefer file.close(io);
    if (!try file.tryLock(io, .exclusive)) {
        file.close(io);
        return null;
    }
    const body = try std.json.Stringify.valueAlloc(gpa, holder, .{});
    file.setLength(io, 0) catch {};
    file.writePositionalAll(io, body, 0) catch {};
    return .{ .file = file };
}

pub const Probe = union(enum) {
    free,
    held: ?Holder,
};

pub fn probe(gpa: std.mem.Allocator, io: Io, path: []const u8) Probe {
    const file = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch return .free;
    defer file.close(io);
    const free = file.tryLock(io, .shared) catch false;
    if (free) {
        file.unlock(io);
        return .free;
    }
    var buf: [8192]u8 = undefined;
    const n = file.readPositionalAll(io, &buf, 0) catch return .{ .held = null };
    const copy = gpa.dupe(u8, buf[0..n]) catch return .{ .held = null };
    const holder = std.json.parseFromSliceLeaky(Holder, gpa, copy, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .held = null };
    return .{ .held = holder };
}

test "a slot lock has one holder, says who it is, and is free again the moment its file is closed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ dir, "1", "lock" });

    const first = (try tryTake(arena, io, path, .{ .pid = 11, .worktree = "/w/a", .label = "xcodebuild -scheme App", .since = 5 })).?;
    try std.testing.expect(try tryTake(arena, io, path, .{ .pid = 12, .worktree = "/w/b", .label = "swift test", .since = 6 }) == null);
    switch (probe(arena, io, path)) {
        .free => {
            std.debug.print("a held slot read as free: a second build would mirror another tree into it mid-build\n", .{});
            return error.TestUnexpectedResult;
        },
        .held => |holder| {
            try std.testing.expectEqualStrings("/w/a", holder.?.worktree);
            try std.testing.expectEqual(@as(i64, 11), holder.?.pid);
        },
    }
    first.release(io);
    try std.testing.expect(probe(arena, io, path) == .free);
    const second = (try tryTake(arena, io, path, .{ .pid = 12, .worktree = "/w/b", .label = "swift test", .since = 6 })).?;
    defer second.release(io);
    switch (probe(arena, io, path)) {
        .free => return error.TestUnexpectedResult,
        .held => |holder| try std.testing.expectEqualStrings("/w/b", holder.?.worktree),
    }
}

test "a child process does not inherit the lock, so a build tool's daemon cannot keep a slot taken" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ dir, "lock" });

    const held = (try tryTake(arena, io, path, .{ .pid = 1, .worktree = "/w", .label = "x", .since = 0 })).?;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    held.release(io);
    if (probe(arena, io, path) != .free) {
        std.debug.print("the lock outlived its holder because a child kept the descriptor: every slot an " ++
            "xcodebuild daemon touched would stay busy until the daemon exits\n", .{});
        return error.TestUnexpectedResult;
    }
}
