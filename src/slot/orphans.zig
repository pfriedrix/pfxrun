const std = @import("std");
const Io = std.Io;
const disk = @import("../disk.zig");
const home = @import("home.zig");
const lock = @import("lock.zig");

pub const Entry = struct {
    name: []const u8,
    path: []const u8,
    main: []const u8,
};

pub fn list(gpa: std.mem.Allocator, io: Io, slots_root: []const u8) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    var dir = Io.Dir.cwd().openDir(io, slots_root, .{ .iterate = true }) catch return out.toOwnedSlice(gpa);
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory or std.mem.eql(u8, entry.name, "permits")) continue;
        const path = try std.fs.path.join(gpa, &.{ slots_root, entry.name });
        const main = home.readMarker(gpa, io, path) orelse continue;
        try out.append(gpa, .{ .name = try gpa.dupe(u8, entry.name), .path = path, .main = main });
    }
    return out.toOwnedSlice(gpa);
}

pub fn orphans(gpa: std.mem.Allocator, io: Io, entries: []const Entry) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (entries) |entry| {
        if (disk.presence(io, entry.main) == .missing) try out.append(gpa, entry);
    }
    return out.toOwnedSlice(gpa);
}

pub fn held(gpa: std.mem.Allocator, io: Io, entry: Entry) !bool {
    for (try home.existingSlots(gpa, io, entry.path)) |n| {
        const path = try std.fmt.allocPrint(gpa, "{s}/{d}/lock", .{ entry.path, n });
        if (lock.probe(gpa, io, path) != .free) return true;
    }
    return false;
}

pub fn remove(gpa: std.mem.Allocator, io: Io, entry: Entry, slots_root: []const u8) !void {
    if (try held(gpa, io, entry)) return error.SlotInUse;
    disk.removeChild(io, slots_root, entry.path) catch return error.RefusingToDelete;
}

test "only the slots of a repository whose checkout is gone are orphans, and a slot in use is never removed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ dir, "slots" });
    const alive_main = try std.fs.path.join(arena, &.{ dir, "Alive" });
    try Io.Dir.cwd().createDirPath(io, alive_main);

    const alive = try home.repo(arena, root, alive_main);
    const gone = try home.repo(arena, root, try std.fs.path.join(arena, &.{ dir, "Gone" }));
    try home.writeMarker(arena, io, alive);
    try home.writeMarker(arena, io, gone);
    try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ root, "permits" }));

    const found = try orphans(arena, io, try list(arena, io, root));
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings(gone.dir, found[0].path);

    const slot = try gone.slot(arena, 1);
    const holding = (try lock.tryTake(arena, io, slot.lock, .{ .pid = 1, .worktree = "/w", .label = "x", .since = 0 })).?;
    if (remove(arena, io, found[0], root)) |_| {
        std.debug.print("a slot a build still holds was deleted under it\n", .{});
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.SlotInUse, err);
    holding.release(io);
    try remove(arena, io, found[0], root);
    try std.testing.expect(disk.presence(io, gone.dir) == .missing);
    try std.testing.expect(disk.presence(io, alive.dir) == .present);
}
