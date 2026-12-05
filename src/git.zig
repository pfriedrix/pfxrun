const std = @import("std");
const Io = std.Io;
const exec = @import("exec.zig");

pub const Error = error{NotAGitRepository} || std.mem.Allocator.Error;

pub fn repoRoot(gpa: std.mem.Allocator, io: Io, cwd: ?[]const u8) Error![]u8 {
    const top = exec.capture(gpa, io, &.{ "git", "rev-parse", "--show-toplevel" }, cwd) catch
        return Error.NotAGitRepository;

    const common = exec.capture(gpa, io, &.{
        "git", "rev-parse", "--path-format=absolute", "--git-common-dir",
    }, cwd) catch return top;
    defer gpa.free(common);

    if (!std.mem.eql(u8, std.fs.path.basename(common), ".git")) return top;
    const main_root = std.fs.path.dirname(common) orelse return top;
    gpa.free(top);
    return gpa.dupe(u8, main_root);
}

pub const Environ = ?*const std.process.Environ.Map;

fn captured(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, cwd: []const u8, environ: Environ) ?[]const u8 {
    const out = exec.runWith(gpa, io, argv, cwd, environ) catch return null;
    if (!out.ok()) return null;
    return out.trimmed();
}

pub fn toplevel(gpa: std.mem.Allocator, io: Io, cwd: []const u8, environ: Environ) ?[]const u8 {
    return captured(gpa, io, &.{ "git", "rev-parse", "--show-toplevel" }, cwd, environ);
}

pub fn mainOf(gpa: std.mem.Allocator, io: Io, cwd: []const u8, environ: Environ) ?[]const u8 {
    const top = toplevel(gpa, io, cwd, environ) orelse return null;
    const common = captured(gpa, io, &.{ "git", "rev-parse", "--path-format=absolute", "--git-common-dir" }, cwd, environ) orelse return top;
    if (!std.mem.eql(u8, std.fs.path.basename(common), ".git")) return top;
    return std.fs.path.dirname(common) orelse top;
}

pub fn worktrees(gpa: std.mem.Allocator, io: Io, cwd: []const u8, environ: Environ) ?[]const []const u8 {
    const listed = captured(gpa, io, &.{ "git", "worktree", "list", "--porcelain" }, cwd, environ) orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "worktree ")) continue;
        out.append(gpa, line["worktree ".len..]) catch return null;
    }
    return out.items;
}

pub fn branch(gpa: std.mem.Allocator, io: Io, cwd: []const u8, environ: Environ) ?[]const u8 {
    return captured(gpa, io, &.{ "git", "symbolic-ref", "--quiet", "--short", "HEAD" }, cwd, environ);
}

pub fn branches(gpa: std.mem.Allocator, io: Io, cwd: []const u8, environ: Environ) ?[]const []const u8 {
    const listed = captured(gpa, io, &.{ "git", "for-each-ref", "--format=%(refname:short)", "refs/heads" }, cwd, environ) orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) out.append(gpa, trimmed) catch return null;
    }
    return out.items;
}

fn runGit(gpa: std.mem.Allocator, io: Io, cwd: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{
        "git",
        "-c",
        "user.email=pfxrun@example.com",
        "-c",
        "user.name=pfxrun",
        "-c",
        "commit.gpgsign=false",
    });
    try argv.appendSlice(gpa, args);

    const out = try exec.run(gpa, io, argv.items, cwd);
    defer out.deinit(gpa);
    if (!out.ok()) {
        std.debug.print("git {s} failed: {s}\n", .{ args[0], exec.message(out) });
        return error.GitFailed;
    }
}

test "repoRoot answers the main worktree from inside a linked worktree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const main = try std.fs.path.join(gpa, &.{ base, "app" });
    defer gpa.free(main);
    const linked = try std.fs.path.join(gpa, &.{ base, "app.worktrees", "x" });
    defer gpa.free(linked);

    try runGit(gpa, io, base, &.{ "init", "-q", "-b", "main", "app" });
    try runGit(gpa, io, main, &.{ "commit", "-q", "--allow-empty", "-m", "init" });
    try runGit(gpa, io, main, &.{ "worktree", "add", "-q", linked, "-b", "feature/x" });

    const from_main = try repoRoot(gpa, io, main);
    defer gpa.free(from_main);
    const from_linked = try repoRoot(gpa, io, linked);
    defer gpa.free(from_linked);

    const top = try exec.capture(gpa, io, &.{ "git", "rev-parse", "--show-toplevel" }, linked);
    defer gpa.free(top);
    if (std.mem.eql(u8, top, from_linked)) {
        std.debug.print("a linked worktree answered as its own repository: each worktree would get its own slots, " ++
            "and none of them would be warm for the next\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings(from_main, from_linked);
}

test "the worktree list starts with the main checkout, names every linked one, and a worktree's branch is its own" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const main = try std.fs.path.join(arena, &.{ base, "app" });
    const linked = try std.fs.path.join(arena, &.{ base, "app.worktrees", "x" });
    try runGit(arena, io, base, &.{ "init", "-q", "-b", "main", "app" });
    try runGit(arena, io, main, &.{ "commit", "-q", "--allow-empty", "-m", "init" });
    try runGit(arena, io, main, &.{ "worktree", "add", "-q", linked, "-b", "feature/x" });

    const listed = worktrees(arena, io, linked, null).?;
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expectEqualStrings(main, listed[0]);
    try std.testing.expectEqualStrings(linked, listed[1]);
    try std.testing.expectEqualStrings(main, mainOf(arena, io, linked, null).?);
    try std.testing.expectEqualStrings(linked, toplevel(arena, io, linked, null).?);
    try std.testing.expectEqualStrings("feature/x", branch(arena, io, linked, null).?);
    try std.testing.expectEqual(@as(usize, 2), branches(arena, io, main, null).?.len);

    try runGit(arena, io, linked, &.{ "checkout", "-q", "--detach" });
    try std.testing.expect(branch(arena, io, linked, null) == null);

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("GIT_CEILING_DIRECTORIES", base);
    try environ.put("PATH", "/usr/bin:/bin");
    try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ base, "loose" }));
    try std.testing.expect(toplevel(arena, io, try std.fs.path.join(arena, &.{ base, "loose" }), &environ) == null);
}
