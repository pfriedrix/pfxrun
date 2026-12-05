const std = @import("std");
const Io = std.Io;
const exec = @import("exec.zig");

pub fn usage(gpa: std.mem.Allocator, io: Io, paths: []const []const u8) ![]u64 {
    const sizes = try gpa.alloc(u64, paths.len);
    @memset(sizes, 0);
    if (paths.len == 0) return sizes;

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(gpa, &.{ "du", "-sk" });
    for (paths) |path| try argv.append(gpa, path);

    const out = exec.run(gpa, io, argv.items, null) catch return sizes;
    defer out.deinit(gpa);

    var lines = std.mem.splitScalar(u8, out.stdout, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const kb = std.fmt.parseInt(u64, std.mem.trim(u8, line[0..tab], " "), 10) catch continue;
        const path = std.mem.trim(u8, line[tab + 1 ..], " \r");
        for (paths, 0..) |candidate, i| {
            if (std.mem.eql(u8, candidate, path)) {
                sizes[i] = kb * 1024;
                break;
            }
        }
    }
    return sizes;
}

pub const Presence = enum { present, missing, unknown };

pub fn presence(io: Io, path: []const u8) Presence {
    if (path.len == 0) return .missing;
    const info = Io.Dir.cwd().statFile(io, path, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        else => .unknown,
    };
    return if (info.kind == .directory) .present else .missing;
}

pub fn removeChild(io: Io, parent: []const u8, path: []const u8) !void {
    const dirname = std.fs.path.dirname(path) orelse return error.RefusingToDelete;
    const trimmed = std.mem.trimEnd(u8, parent, "/");
    const leaf = std.fs.path.basename(path);
    if (!std.mem.eql(u8, dirname, trimmed) or leaf.len == 0) return error.RefusingToDelete;
    try Io.Dir.cwd().deleteTree(io, path);
}

pub fn abbreviate(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, path: []const u8) []const u8 {
    const home = environ.get("HOME") orelse return path;
    if (home.len == 0 or !std.mem.startsWith(u8, path, home)) return path;
    if (path.len == home.len) return "~";
    if (path[home.len] != '/') return path;
    return std.fmt.allocPrint(gpa, "~{s}", .{path[home.len..]}) catch path;
}

test "a checkout we are not allowed to look at is not the same answer as one that was deleted" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const sealed = try std.fs.path.join(arena, &.{ base, "sealed" });
    const inside = try std.fs.path.join(arena, &.{ sealed, "app" });
    try Io.Dir.cwd().createDirPath(io, inside);

    var dir = try Io.Dir.cwd().openDir(io, sealed, .{});
    defer dir.close(io);
    try dir.setPermissions(io, @enumFromInt(0o000));
    defer dir.setPermissions(io, @enumFromInt(0o700)) catch {};

    switch (presence(io, inside)) {
        .unknown, .present => {},
        .missing => {
            std.debug.print(
                "a checkout behind a directory this process cannot enter answered `gone`: a " ++
                    "permission error, an unmounted volume or a stalled network mount would offer " ++
                    "every slot of a live repository for removal.\n",
                .{},
            );
            return error.TestUnexpectedResult;
        },
    }

    const file = try std.fs.path.join(arena, &.{ base, "a-file" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "" });
    try std.testing.expectEqual(Presence.missing, presence(io, file));

    const removed = try std.fs.path.join(arena, &.{ base, "removed" });
    try std.testing.expectEqual(Presence.missing, presence(io, removed));
    try std.testing.expectEqual(Presence.missing, presence(io, ""));
    try std.testing.expectEqual(Presence.present, presence(io, base));
}

test "removeChild refuses anything that is not a direct child" {
    const io = std.testing.io;
    try std.testing.expectError(
        error.RefusingToDelete,
        removeChild(io, "/root", "/root/nested/deep"),
    );
    try std.testing.expectError(
        error.RefusingToDelete,
        removeChild(io, "/root", "/elsewhere/thing"),
    );
}

test "abbreviate only collapses a whole path segment" {
    const gpa = std.testing.allocator;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", "/Users/me");

    try std.testing.expectEqualStrings("~/src/app", abbreviate(arena, &environ, "/Users/me/src/app"));
    try std.testing.expectEqualStrings("~", abbreviate(arena, &environ, "/Users/me"));
    try std.testing.expectEqualStrings("/Users/mercury/x", abbreviate(arena, &environ, "/Users/mercury/x"));
}
