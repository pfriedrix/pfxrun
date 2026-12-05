const std = @import("std");
const Io = std.Io;
const disk = @import("../disk.zig");
const exec = @import("../exec.zig");
const plist = @import("plist.zig");
const settings = @import("settings.zig");
const workspace = @import("workspace.zig");

pub const Entry = struct {
    path: []const u8,
    name: []const u8,
    workspace_path: []const u8,
};

pub fn root(gpa: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map) ![]const u8 {
    const home = environ.get("HOME") orelse return error.NoHomeDirectory;

    if (environ.get("PFXRUN_DERIVED_DATA")) |raw| {
        const override = std.mem.trim(u8, raw, " \t");
        if (override.len > 0) {
            if (std.mem.eql(u8, override, "~")) return home;
            if (std.mem.startsWith(u8, override, "~/")) return std.fs.path.join(gpa, &.{ home, override[2..] });
            return gpa.dupe(u8, override);
        }
    }

    if (exec.capture(gpa, io, &.{ "defaults", "read", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation" }, null)) |custom| {
        if (custom.len > 0 and std.fs.path.isAbsolute(custom)) return custom;
    } else |_| {}

    return std.fs.path.join(gpa, &.{ home, "Library", "Developer", "Xcode", "DerivedData" });
}

pub fn list(gpa: std.mem.Allocator, io: Io, dir_path: []const u8) ![]Entry {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);

    var entries: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |dirent| {
        if (dirent.kind != .directory or std.mem.startsWith(u8, dirent.name, ".")) continue;
        const name = try gpa.dupe(u8, dirent.name);
        const full = try std.fs.path.join(gpa, &.{ dir_path, name });
        const named = readWorkspacePath(gpa, io, full) orelse continue;
        try entries.append(gpa, .{ .path = full, .name = name, .workspace_path = named });
    }
    return entries.toOwnedSlice(gpa);
}

pub fn readWorkspacePath(gpa: std.mem.Allocator, io: Io, dir_path: []const u8) ?[]const u8 {
    const file = std.fs.path.join(gpa, &.{ dir_path, "info.plist" }) catch return null;
    const text = plist.xml(gpa, io, file) orelse return null;
    return plist.string(gpa, text, "WorkspacePath");
}

pub fn forWorktree(gpa: std.mem.Allocator, io: Io, entries: []const Entry, worktree_path: []const u8) ![]Entry {
    const resolved = disk.realPath(gpa, io, worktree_path);
    var matched: std.ArrayList(Entry) = .empty;
    for (entries) |entry| {
        if (disk.isInside(gpa, resolved, entry.workspace_path) or disk.isInside(gpa, worktree_path, entry.workspace_path)) {
            try matched.append(gpa, entry);
        }
    }
    return matched.toOwnedSlice(gpa);
}

pub fn insideWorktree(gpa: std.mem.Allocator, io: Io, worktree_path: []const u8, user_name: ?[]const u8) !?Entry {
    const target = (try workspace.find(gpa, io, worktree_path, 4)) orelse return null;
    if (target.kind == .package) return null;
    const dd_root = switch (try settings.derivedData(gpa, io, target.path, user_name)) {
        .standard => return null,
        .relative => |at| at,
    };
    if (!disk.isInside(gpa, worktree_path, dd_root) or !disk.isDirectory(io, dd_root)) return null;
    return .{
        .path = dd_root,
        .name = try std.fs.path.relativePosix(gpa, "/", worktree_path, dd_root),
        .workspace_path = target.path,
    };
}

pub fn orphans(gpa: std.mem.Allocator, io: Io, entries: []const Entry) ![]Entry {
    var dead: std.ArrayList(Entry) = .empty;
    for (entries) |entry| {
        if (disk.gone(io, entry.workspace_path)) try dead.append(gpa, entry);
    }
    return dead.toOwnedSlice(gpa);
}

pub fn remove(io: Io, entry: Entry, dir_path: []const u8) !void {
    if (entry.name.len == 0) return error.RefusingToDelete;
    disk.removeChild(io, dir_path, entry.path) catch return error.RefusingToDelete;
}

pub fn writeForTest(arena: std.mem.Allocator, io: Io, folder: []const u8, workspace_path: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, folder);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ folder, "info.plist" }),
        .data = try plist.document(arena, "WorkspacePath", workspace_path),
    });
}

test "a folder in the DerivedData root is listed by the workspace its info.plist names, and Xcode's own caches are not" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try writeForTest(arena, io, try std.fs.path.join(arena, &.{ base, "Acme-abc" }), "/Users/me/src/app/Acme.xcodeproj");
    try tmp.dir.createDirPath(io, "ModuleCache.noindex");
    try writeForTest(arena, io, try std.fs.path.join(arena, &.{ base, ".pfxrun-seed-Acme-def" }), "/Users/me/src/app/Acme.xcodeproj");

    const found = try list(arena, io, base);
    if (found.len != 1) {
        std.debug.print("{d} folders were listed: a folder without an info.plist is Xcode's shared cache, and one under a dot-name is a seed still being assembled\n", .{found.len});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("Acme-abc", found[0].name);
    try std.testing.expectEqualStrings("/Users/me/src/app/Acme.xcodeproj", found[0].workspace_path);
}

test "a DerivedData folder belongs to the worktree its workspace lies in, and not to one whose path only starts the same" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entries = [_]Entry{
        .{ .path = "/dd/Acme-a", .name = "Acme-a", .workspace_path = "/Users/me/src/app.worktrees/fix-login/Acme.xcodeproj" },
        .{ .path = "/dd/Acme-b", .name = "Acme-b", .workspace_path = "/Users/me/src/app.worktrees/fix-login-2/Acme.xcodeproj" },
        .{ .path = "/dd/Acme-c", .name = "Acme-c", .workspace_path = "/Users/me/src/app/Acme.xcodeproj" },
    };
    const found = try forWorktree(arena, std.testing.io, &entries, "/Users/me/src/app.worktrees/fix-login");
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("Acme-a", found[0].name);
}

test "a DerivedData the worktree's settings keep inside it is found, and one kept outside or not built yet is not" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "wt/Acme.xcodeproj");
    try tmp.dir.createDirPath(io, "wt/DerivedData/Acme/Build");
    try tmp.dir.createDirPath(io, "shared/Acme");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const wt = try std.fs.path.join(arena, &.{ base, "wt" });
    const ws = try std.fs.path.join(arena, &.{ wt, "Acme.xcodeproj" });

    try settings.write(arena, io, ws, "me", "WorkspaceRelativePath", "DerivedData");
    const found = (try insideWorktree(arena, io, wt, "me")) orelse {
        std.debug.print(
            "the worktree's own DerivedData was not found: forgetting the worktree would list nothing while its " ++
                "build data takes gigabytes inside it.\n",
            .{},
        );
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ wt, "DerivedData" }), found.path);
    try std.testing.expectEqualStrings("DerivedData", found.name);
    try std.testing.expectEqualStrings(ws, found.workspace_path);
    try std.testing.expect(try insideWorktree(arena, io, wt, null) == null);

    try settings.write(arena, io, ws, "me", "WorkspaceRelativePath", "../shared");
    if (try insideWorktree(arena, io, wt, "me")) |outside| {
        std.debug.print(
            "{s} lies outside the worktree, so other checkouts may share it, yet it was counted as the worktree's.\n",
            .{outside.path},
        );
        return error.TestUnexpectedResult;
    }

    try settings.write(arena, io, ws, "me", "WorkspaceRelativePath", "Build/DD");
    try std.testing.expect(try insideWorktree(arena, io, wt, "me") == null);
}

test "only a folder whose workspace is definitely gone is an orphan, and removal takes only a direct child of the root" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/app/Acme.xcodeproj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dd = try std.fs.path.join(arena, &.{ base, "dd" });
    try writeForTest(arena, io, try std.fs.path.join(arena, &.{ dd, "Acme-live" }), try std.fs.path.join(arena, &.{ base, "src", "app", "Acme.xcodeproj" }));
    try writeForTest(arena, io, try std.fs.path.join(arena, &.{ dd, "Acme-gone" }), try std.fs.path.join(arena, &.{ base, "src", "old", "Acme.xcodeproj" }));

    const dead = try orphans(arena, io, try list(arena, io, dd));
    try std.testing.expectEqual(@as(usize, 1), dead.len);
    try std.testing.expectEqualStrings("Acme-gone", dead[0].name);

    try std.testing.expectError(error.RefusingToDelete, remove(io, .{ .path = "/elsewhere/Acme-gone", .name = "Acme-gone", .workspace_path = "" }, dd));
    try remove(io, dead[0], dd);
    try std.testing.expect(disk.presence(io, dead[0].path) == .missing);
    try std.testing.expect(disk.presence(io, try std.fs.path.join(arena, &.{ dd, "Acme-live" })) == .present);
}
