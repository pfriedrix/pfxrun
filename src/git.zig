const std = @import("std");
const Io = std.Io;
const app_mod = @import("app.zig");
const exec = @import("exec.zig");

pub const Error = error{NotAGitRepository};

pub const Environ = ?*const std.process.Environ.Map;

pub const Runner = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, gpa: std.mem.Allocator, cwd: ?[]const u8, args: []const []const u8) ?[]u8,
};

pub fn of(app: app_mod.App, environ: Environ) Git {
    return .{ .gpa = app.gpa, .io = app.io, .environ = environ, .runner = app.git };
}

pub const Git = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: Environ = null,
    runner: ?Runner = null,

    pub fn run(self: Git, cwd: ?[]const u8, args: []const []const u8) ?[]u8 {
        if (self.runner) |runner| return runner.run(runner.context, self.gpa, cwd, args);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        argv.append(self.gpa, "git") catch return null;
        argv.appendSlice(self.gpa, args) catch return null;
        const out = exec.runWith(self.gpa, self.io, argv.items, cwd, self.environ) catch return null;
        self.gpa.free(out.stderr);
        if (!out.ok()) {
            self.gpa.free(out.stdout);
            return null;
        }
        return out.stdout;
    }

    pub fn list(self: Git, cwd: []const u8, args: []const []const u8) ?[][]const u8 {
        const raw = self.run(cwd, args) orelse return null;
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, raw, 0);
        while (it.next()) |path| {
            if (path.len == 0) continue;
            out.append(self.gpa, path) catch return null;
        }
        return out.toOwnedSlice(self.gpa) catch null;
    }

    fn captured(self: Git, cwd: ?[]const u8, args: []const []const u8) ?[]const u8 {
        const out = self.run(cwd, args) orelse return null;
        return std.mem.trim(u8, out, " \t\r\n");
    }

    pub fn toplevel(self: Git, cwd: ?[]const u8) ?[]const u8 {
        return self.captured(cwd, &.{ "rev-parse", "--show-toplevel" });
    }

    pub fn mainOf(self: Git, cwd: ?[]const u8) ?[]const u8 {
        const top = self.toplevel(cwd) orelse return null;
        const common = self.captured(cwd, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" }) orelse return top;
        if (!std.mem.eql(u8, std.fs.path.basename(common), ".git")) return top;
        return std.fs.path.dirname(common) orelse top;
    }

    pub fn worktrees(self: Git, cwd: []const u8) ?[]const []const u8 {
        const listed = self.captured(cwd, &.{ "worktree", "list", "--porcelain" }) orelse return null;
        var out: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, listed, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "worktree ")) continue;
            out.append(self.gpa, line["worktree ".len..]) catch return null;
        }
        return out.items;
    }

    pub fn branch(self: Git, cwd: []const u8) ?[]const u8 {
        return self.captured(cwd, &.{ "symbolic-ref", "--quiet", "--short", "HEAD" });
    }

    pub fn branches(self: Git, cwd: []const u8) ?[]const []const u8 {
        const listed = self.captured(cwd, &.{ "for-each-ref", "--format=%(refname:short)", "refs/heads" }) orelse return null;
        var out: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, listed, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len > 0) out.append(self.gpa, trimmed) catch return null;
        }
        return out.items;
    }
};

pub fn repoRoot(g: Git, cwd: ?[]const u8) Error![]const u8 {
    return g.mainOf(cwd) orelse Error.NotAGitRepository;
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
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);

    const main = try std.fs.path.join(gpa, &.{ base, "app" });
    const linked = try std.fs.path.join(gpa, &.{ base, "app.worktrees", "x" });

    try runGit(gpa, io, base, &.{ "init", "-q", "-b", "main", "app" });
    try runGit(gpa, io, main, &.{ "commit", "-q", "--allow-empty", "-m", "init" });
    try runGit(gpa, io, main, &.{ "worktree", "add", "-q", linked, "-b", "feature/x" });

    const g: Git = .{ .gpa = gpa, .io = io };
    const from_main = try repoRoot(g, main);
    const from_linked = try repoRoot(g, linked);

    const top = try exec.capture(gpa, io, &.{ "git", "rev-parse", "--show-toplevel" }, linked);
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

    const g: Git = .{ .gpa = arena, .io = io };
    const listed = g.worktrees(linked).?;
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expectEqualStrings(main, listed[0]);
    try std.testing.expectEqualStrings(linked, listed[1]);
    try std.testing.expectEqualStrings(main, g.mainOf(linked).?);
    try std.testing.expectEqualStrings(linked, g.toplevel(linked).?);
    try std.testing.expectEqualStrings("feature/x", g.branch(linked).?);
    try std.testing.expectEqual(@as(usize, 2), g.branches(main).?.len);

    try runGit(arena, io, linked, &.{ "checkout", "-q", "--detach" });
    try std.testing.expect(g.branch(linked) == null);

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("GIT_CEILING_DIRECTORIES", base);
    try environ.put("PATH", "/usr/bin:/bin");
    try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ base, "loose" }));
    try std.testing.expect((Git{ .gpa = arena, .io = io, .environ = &environ }).toplevel(try std.fs.path.join(arena, &.{ base, "loose" })) == null);
}
