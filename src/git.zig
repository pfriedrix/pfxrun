const std = @import("std");
const Io = std.Io;
const exec = @import("exec.zig");

pub const Error = error{NotAGitRepository} || std.mem.Allocator.Error;

pub fn repoRoot(gpa: std.mem.Allocator, io: Io, cwd: ?[]const u8) Error![]u8 {
    const toplevel = exec.capture(gpa, io, &.{ "git", "rev-parse", "--show-toplevel" }, cwd) catch
        return Error.NotAGitRepository;

    const common = exec.capture(gpa, io, &.{
        "git", "rev-parse", "--path-format=absolute", "--git-common-dir",
    }, cwd) catch return toplevel;
    defer gpa.free(common);

    if (!std.mem.eql(u8, std.fs.path.basename(common), ".git")) return toplevel;
    const main_root = std.fs.path.dirname(common) orelse return toplevel;
    gpa.free(toplevel);
    return gpa.dupe(u8, main_root);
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

    const toplevel = try exec.capture(gpa, io, &.{ "git", "rev-parse", "--show-toplevel" }, linked);
    defer gpa.free(toplevel);
    if (std.mem.eql(u8, toplevel, from_linked)) {
        std.debug.print("a linked worktree answered as its own repository: each worktree would get its own slots, " ++
            "and none of them would be warm for the next\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings(from_main, from_linked);
}
