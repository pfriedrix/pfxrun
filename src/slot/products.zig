const std = @import("std");
const Io = std.Io;
const state_mod = @import("state.zig");

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

pub fn destination(gpa: std.mem.Allocator, worktree: []const u8, dir: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(dir)) return gpa.dupe(u8, std.mem.trimEnd(u8, dir, "/"));
    return std.fs.path.join(gpa, &.{ worktree, std.mem.trim(u8, dir, "/") });
}

pub fn insideWorktree(worktree: []const u8, path: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, path, worktree)) return "";
    if (path.len > worktree.len and std.mem.startsWith(u8, path, worktree) and path[worktree.len] == '/') {
        return path[worktree.len + 1 ..];
    }
    return null;
}

pub fn fingerprint(gpa: std.mem.Allocator, io: Io, derived_data: []const u8) ?u64 {
    const root = std.fs.path.join(gpa, &.{ derived_data, "Build", "Products" }) catch return null;
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var walker = dir.walk(gpa) catch return null;
    defer walker.deinit();
    var sum: u64 = 0;
    var count: u64 = 0;
    while (walker.next(io) catch return null) |entry| {
        const stat = entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false }) catch return null;
        var hasher: std.hash.Wyhash = .init(0);
        hasher.update(entry.path);
        hasher.update(std.mem.asBytes(&state_mod.stampOf(stat)));
        sum +%= hasher.final();
        count += 1;
    }
    if (count == 0) return null;
    return sum +% count;
}

pub const Outcome = union(enum) {
    placed,
    failed: []const u8,
};

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

pub fn place(gpa: std.mem.Allocator, io: Io, derived_data: []const u8, dir: []const u8) !Outcome {
    const source = try std.fs.path.join(gpa, &.{ derived_data, "Build", "Products" });
    if (!exists(io, source)) return .{ .failed = try std.fmt.allocPrint(gpa, "the build left no {s}", .{source}) };

    const build = try std.fs.path.join(gpa, &.{ dir, "Build" });
    const final = try std.fs.path.join(gpa, &.{ build, "Products" });
    const staging = try std.fs.path.join(gpa, &.{ build, ".pfxrun-Products.new" });
    const old = try std.fs.path.join(gpa, &.{ build, ".pfxrun-Products.old" });
    const cwd = Io.Dir.cwd();

    cwd.createDirPath(io, build) catch return .{ .failed = try std.fmt.allocPrint(gpa, "could not create {s}", .{build}) };
    cwd.deleteTree(io, staging) catch {};
    cwd.deleteTree(io, old) catch {};

    const rc = clonefile(try gpa.dupeSentinel(u8, source, 0), try gpa.dupeSentinel(u8, staging, 0), 0);
    if (rc != 0) {
        cwd.deleteTree(io, staging) catch {};
        return .{ .failed = try std.fmt.allocPrint(gpa, "could not clone {s} into {s} (clonefile: {s})", .{ source, build, @tagName(std.c.errno(rc)) }) };
    }

    const had = exists(io, final);
    if (had) Io.Dir.rename(cwd, final, cwd, old, io) catch {
        cwd.deleteTree(io, staging) catch {};
        return .{ .failed = try std.fmt.allocPrint(gpa, "could not move the old {s} aside", .{final}) };
    };
    Io.Dir.rename(cwd, staging, cwd, final, io) catch {
        if (had) Io.Dir.rename(cwd, old, cwd, final, io) catch {};
        cwd.deleteTree(io, staging) catch {};
        return .{ .failed = try std.fmt.allocPrint(gpa, "could not move the clone into {s}", .{final}) };
    };
    if (had) cwd.deleteTree(io, old) catch {};
    return .placed;
}

fn expectPlaced(outcome: Outcome) !void {
    switch (outcome) {
        .placed => {},
        .failed => |why| {
            std.debug.print("the products were not left in the folder: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
    }
}

fn write(io: Io, root: []const u8, gpa: std.mem.Allocator, rel: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(gpa, &.{ root, rel });
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn read(io: Io, gpa: std.mem.Allocator, root: []const u8, rel: []const u8) ?[]u8 {
    const path = std.fs.path.join(gpa, &.{ root, rel }) catch return null;
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch null;
}

test "the slot's products replace the folder's old ones whole and leave the rest of the folder alone" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const slot_dd = try std.fs.path.join(arena, &.{ root, "slot", "DerivedData", "App" });
    const dir = try std.fs.path.join(arena, &.{ root, "wt", "DerivedData" });

    try write(io, slot_dd, arena, "Build/Products/Debug-iphonesimulator/App.app/Info.plist", "new");
    try write(io, slot_dd, arena, "Build/Intermediates.noindex/x.o", "slot-only");
    try write(io, dir, arena, "Build/Products/Debug-iphonesimulator/Old.app/Info.plist", "old");
    try write(io, dir, arena, "SourcePackages/workspace-state.json", "{}");
    try write(io, dir, arena, "xcodebuild.log", "log");

    try expectPlaced(try place(arena, io, slot_dd, dir));

    try std.testing.expectEqualStrings("new", read(io, arena, dir, "Build/Products/Debug-iphonesimulator/App.app/Info.plist") orelse "");
    if (read(io, arena, dir, "Build/Products/Debug-iphonesimulator/Old.app/Info.plist") != null) {
        std.debug.print("an app the slot did not build stayed in the worktree's products, where a caller picking an app by its bundle id can take a stale one\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("{}", read(io, arena, dir, "SourcePackages/workspace-state.json") orelse "");
    try std.testing.expectEqualStrings("log", read(io, arena, dir, "xcodebuild.log") orelse "");
    try std.testing.expect(read(io, arena, dir, "Build/Intermediates.noindex/x.o") == null);
    try std.testing.expect(!exists(io, try std.fs.path.join(arena, &.{ dir, "Build", ".pfxrun-Products.new" })));
    try std.testing.expect(!exists(io, try std.fs.path.join(arena, &.{ dir, "Build", ".pfxrun-Products.old" })));
    try std.testing.expectEqualStrings("new", read(io, arena, slot_dd, "Build/Products/Debug-iphonesimulator/App.app/Info.plist") orelse "");
}

test "a slot with no products fails and leaves the folder's products as they were" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const slot_dd = try std.fs.path.join(arena, &.{ root, "slot", "DerivedData", "App" });
    const dir = try std.fs.path.join(arena, &.{ root, "wt", "DerivedData" });
    try write(io, dir, arena, "Build/Products/Debug-iphonesimulator/Old.app/Info.plist", "old");

    const outcome = try place(arena, io, slot_dd, dir);
    try std.testing.expect(outcome == .failed);
    try std.testing.expectEqualStrings("old", read(io, arena, dir, "Build/Products/Debug-iphonesimulator/Old.app/Info.plist") orelse "");
}

test "a folder with no products yet gets them, Build folder and all" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const slot_dd = try std.fs.path.join(arena, &.{ root, "slot", "DerivedData", "App" });
    const dir = try std.fs.path.join(arena, &.{ root, "wt", "DerivedData" });
    try write(io, slot_dd, arena, "Build/Products/Debug/tool", "bin");

    try expectPlaced(try place(arena, io, slot_dd, dir));
    try std.testing.expectEqualStrings("bin", read(io, arena, dir, "Build/Products/Debug/tool") orelse "");
}

test "a relative folder is the worktree's, an absolute one is taken as given" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/w/ab-1/DerivedData", try destination(arena, "/w/ab-1", "DerivedData/"));
    try std.testing.expectEqualStrings("/w/ab-1/out/dd", try destination(arena, "/w/ab-1", "out/dd"));
    try std.testing.expectEqualStrings("/elsewhere/dd", try destination(arena, "/w/ab-1", "/elsewhere/dd/"));
    try std.testing.expectEqualStrings("DerivedData", insideWorktree("/w/ab-1", "/w/ab-1/DerivedData").?);
    if (insideWorktree("/w/ab-1", "/w/ab-10/DerivedData") != null) {
        std.debug.print("a sibling worktree whose path starts with this one's was read as inside it, so its products folder would be checked against the wrong .gitignore\n", .{});
        return error.TestUnexpectedResult;
    }
}
