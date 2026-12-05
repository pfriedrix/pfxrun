const std = @import("std");
const Io = std.Io;

const ignore_dirs = [_][]const u8{ "node_modules", "Pods", "Carthage", "DerivedData", "vendor" };

pub const Kind = enum {
    workspace,
    project,
    package,

    fn rank(self: Kind) u8 {
        return switch (self) {
            .workspace => 0,
            .project => 1,
            .package => 2,
        };
    }
};

pub const Target = struct {
    path: []const u8,
    kind: Kind,
};

const Candidate = struct {
    path: []const u8,
    kind: Kind,
    depth: u8,
};

pub fn find(gpa: std.mem.Allocator, io: Io, root: []const u8, max_depth: u8) !?Target {
    var found: std.ArrayList(Candidate) = .empty;
    try walk(gpa, io, root, 0, max_depth, &found);
    if (found.items.len == 0) return null;

    std.mem.sort(Candidate, found.items, {}, better);
    const best = found.items[0];
    return .{ .path = best.path, .kind = best.kind };
}

fn better(_: void, a: Candidate, b: Candidate) bool {
    if (a.depth != b.depth) return a.depth < b.depth;
    if (a.kind != b.kind) return a.kind.rank() < b.kind.rank();
    return a.path.len < b.path.len;
}

fn walk(gpa: std.mem.Allocator, io: Io, path: []const u8, depth: u8, max_depth: u8, out: *std.ArrayList(Candidate)) !void {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const full = try std.fs.path.join(gpa, &.{ path, entry.name });
        if (entry.kind == .directory) {
            if (std.mem.endsWith(u8, entry.name, ".xcworkspace")) {
                try out.append(gpa, .{ .path = full, .kind = .workspace, .depth = depth });
                continue;
            }
            if (std.mem.endsWith(u8, entry.name, ".xcodeproj")) {
                try out.append(gpa, .{ .path = full, .kind = .project, .depth = depth });
                continue;
            }
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            if (ignored(entry.name)) continue;
            if (depth < max_depth) try walk(gpa, io, full, depth + 1, max_depth, out);
        } else if (entry.kind == .file and std.mem.eql(u8, entry.name, "Package.swift")) {
            try out.append(gpa, .{ .path = full, .kind = .package, .depth = depth });
        }
    }
}

fn ignored(name: []const u8) bool {
    for (ignore_dirs) |dir| {
        if (std.mem.eql(u8, dir, name)) return true;
    }
    return false;
}

test "the shallowest project wins, and a workspace beats a project beside it" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "App/Deep/Nested/Thing.xcodeproj");
    try tmp.dir.createDirPath(io, "App/Thing.xcodeproj");
    try tmp.dir.createDirPath(io, "App/Thing.xcworkspace");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const found = (try find(arena, io, root, 4)).?;
    if (found.kind != .workspace or !std.mem.endsWith(u8, found.path, "App/Thing.xcworkspace")) {
        std.debug.print("{s} was taken for the checkout's workspace: its packages are seeded into the DerivedData of a project Xcode never opens\n", .{found.path});
        return error.TestUnexpectedResult;
    }
}

test "a Swift package is found when there is no project, and folders of vendored code are not searched" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Package.swift", .data = "// swift-tools-version:5.9\n" });
    try tmp.dir.createDirPath(io, "node_modules/thing.xcodeproj");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const found = (try find(arena, io, root, 4)).?;
    try std.testing.expectEqual(Kind.package, found.kind);
}

test "a checkout with no project, workspace or package has no target" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Sources/App");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try std.testing.expect((try find(arena, io, root, 4)) == null);
}
