const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const git = @import("git.zig");

const File = struct { path: []const u8, data: []const u8 };

const Commit = struct { id: []const u8, files: []const File };

const Worktree = struct {
    path: []const u8,
    admin: []const u8,
    branch: ?[]const u8,
    detached: ?usize = null,
};

const Branch = struct { name: []const u8, commit: ?usize };

const Repo = struct {
    main: []const u8,
    worktrees: std.ArrayList(Worktree) = .empty,
    branches: std.ArrayList(Branch) = .empty,
};

const zero_id: [40]u8 = @splat('0');

const Where = struct { repo: usize, tree: usize };

pub const Added = union(enum) { branch: []const u8, detach };

pub const Fake = struct {
    arena: Allocator,
    io: Io,
    commits: std.ArrayList(Commit) = .empty,
    repos: std.ArrayList(Repo) = .empty,
    calls: std.ArrayList([]const u8) = .empty,

    pub fn init(arena: Allocator, io: Io) Fake {
        return .{ .arena = arena, .io = io };
    }

    pub fn runner(self: *Fake) git.Runner {
        return .{ .context = self, .run = answer };
    }

    pub fn repo(self: *Fake, main: []const u8) !void {
        try Io.Dir.cwd().createDirPath(self.io, try std.fs.path.join(self.arena, &.{ main, ".git" }));
        var r: Repo = .{ .main = main };
        try r.branches.append(self.arena, .{ .name = "main", .commit = null });
        try r.worktrees.append(self.arena, .{ .path = main, .admin = try std.fs.path.join(self.arena, &.{ main, ".git" }), .branch = "main" });
        try self.repos.append(self.arena, r);
        try self.writeHead(.{ .repo = self.repos.items.len - 1, .tree = 0 });
    }

    pub fn commit(self: *Fake, path: []const u8) ![]const u8 {
        const at = self.find(path) orelse return error.NotACheckout;
        const files = try self.snapshot(at);
        const id = try std.fmt.allocPrint(self.arena, "{x:0>16}{x:0>24}", .{ (self.commits.items.len + 1) *% 0x9e3779b97f4a7c15, self.commits.items.len + 1 });
        try self.commits.append(self.arena, .{ .id = id, .files = files });
        try self.setHead(at, self.commits.items.len - 1);
        return id;
    }

    pub fn worktree(self: *Fake, main: []const u8, path: []const u8, how: Added) !void {
        const at = self.find(main) orelse return error.NotACheckout;
        try self.add(at.repo, path, self.headOf(at), how);
    }

    pub fn branch(self: *Fake, main: []const u8, name: []const u8) !void {
        const at = self.find(main) orelse return error.NotACheckout;
        try self.repos.items[at.repo].branches.append(self.arena, .{ .name = name, .commit = self.headOf(at) });
    }

    pub fn remove(self: *Fake, path: []const u8) !void {
        const at = self.find(path) orelse return error.NotACheckout;
        try Io.Dir.cwd().deleteTree(self.io, path);
        _ = self.repos.items[at.repo].worktrees.orderedRemove(at.tree);
    }

    pub fn detach(self: *Fake, path: []const u8) !void {
        const at = self.find(path) orelse return error.NotACheckout;
        const w = self.tree(at);
        w.detached = self.headOf(at);
        w.branch = null;
        try self.writeHead(at);
    }

    pub fn head(self: *Fake, path: []const u8) ![]const u8 {
        const at = self.find(path) orelse return error.NotACheckout;
        return self.commits.items[self.headOf(at) orelse return error.NoCommit].id;
    }

    pub fn called(self: *Fake, cwd: []const u8, command: []const u8) bool {
        for (self.calls.items) |line| {
            if (!std.mem.startsWith(u8, line, "git -C ")) continue;
            const rest = line["git -C ".len..];
            if (rest.len > cwd.len and std.mem.startsWith(u8, rest, cwd) and rest[cwd.len] == ' ' and std.mem.eql(u8, rest[cwd.len + 1 ..], command)) return true;
        }
        return false;
    }

    pub fn log(self: *Fake) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.calls.items) |line| {
            try out.appendSlice(self.arena, line);
            try out.append(self.arena, '\n');
        }
        return out.items;
    }

    fn tree(self: *Fake, at: Where) *Worktree {
        return &self.repos.items[at.repo].worktrees.items[at.tree];
    }

    fn find(self: *Fake, cwd: []const u8) ?Where {
        var best: ?Where = null;
        var best_len: usize = 0;
        for (self.repos.items, 0..) |r, ri| {
            for (r.worktrees.items, 0..) |w, ti| {
                const inside = std.mem.eql(u8, cwd, w.path) or
                    (cwd.len > w.path.len and std.mem.startsWith(u8, cwd, w.path) and cwd[w.path.len] == '/');
                if (inside and w.path.len > best_len) {
                    best = .{ .repo = ri, .tree = ti };
                    best_len = w.path.len;
                }
            }
        }
        return best;
    }

    fn headOf(self: *Fake, at: Where) ?usize {
        const w = self.tree(at).*;
        if (w.branch) |name| {
            for (self.repos.items[at.repo].branches.items) |b| if (std.mem.eql(u8, b.name, name)) return b.commit;
            return null;
        }
        return w.detached;
    }

    fn setHead(self: *Fake, at: Where, c: usize) !void {
        const w = self.tree(at);
        if (w.branch) |name| {
            for (self.repos.items[at.repo].branches.items) |*b| if (std.mem.eql(u8, b.name, name)) {
                b.commit = c;
                return;
            };
            try self.repos.items[at.repo].branches.append(self.arena, .{ .name = name, .commit = c });
        } else w.detached = c;
        try self.writeHead(at);
    }

    fn writeHead(self: *Fake, at: Where) !void {
        const w = self.tree(at).*;
        const body = if (w.branch) |name|
            try std.fmt.allocPrint(self.arena, "ref: refs/heads/{s}\n", .{name})
        else
            try std.fmt.allocPrint(self.arena, "{s}\n", .{if (w.detached) |c| self.commits.items[c].id else &zero_id});
        try Io.Dir.cwd().createDirPath(self.io, w.admin);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = try std.fs.path.join(self.arena, &.{ w.admin, "HEAD" }), .data = body });
    }

    fn adminFor(self: *Fake, r: *const Repo, path: []const u8) ![]const u8 {
        const name = std.fs.path.basename(path);
        var n: usize = 0;
        while (true) : (n += 1) {
            const candidate = if (n == 0)
                try std.fmt.allocPrint(self.arena, "{s}/.git/worktrees/{s}", .{ r.main, name })
            else
                try std.fmt.allocPrint(self.arena, "{s}/.git/worktrees/{s}{d}", .{ r.main, name, n });
            for (r.worktrees.items) |w| {
                if (std.mem.eql(u8, w.admin, candidate)) break;
            } else return candidate;
        }
    }

    fn resolve(self: *Fake, at: Where, rev: []const u8) ?usize {
        if (std.mem.eql(u8, rev, "HEAD")) return self.headOf(at);
        for (self.commits.items, 0..) |c, i| if (std.mem.eql(u8, c.id, rev)) return i;
        for (self.repos.items[at.repo].branches.items) |b| if (std.mem.eql(u8, b.name, rev)) return b.commit;
        return null;
    }

    fn add(self: *Fake, repo_index: usize, path: []const u8, c: ?usize, how: Added) !void {
        const r = &self.repos.items[repo_index];
        try Io.Dir.cwd().createDirPath(self.io, path);
        if (c) |index| for (self.commits.items[index].files) |f| {
            const full = try std.fs.path.join(self.arena, &.{ path, f.path });
            try Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(full).?);
            try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = full, .data = f.data });
        };
        const admin = try self.adminFor(r, path);
        const marker = try std.fmt.allocPrint(self.arena, "gitdir: {s}\n", .{admin});
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = try std.fs.path.join(self.arena, &.{ path, ".git" }), .data = marker });
        switch (how) {
            .branch => |name| {
                try r.branches.append(self.arena, .{ .name = name, .commit = c });
                try r.worktrees.append(self.arena, .{ .path = path, .admin = admin, .branch = name });
            },
            .detach => try r.worktrees.append(self.arena, .{ .path = path, .admin = admin, .branch = null, .detached = c }),
        }
        try self.writeHead(.{ .repo = repo_index, .tree = r.worktrees.items.len - 1 });
    }

    fn tracked(self: *Fake, at: Where) []const File {
        const c = self.headOf(at) orelse return &.{};
        return self.commits.items[c].files;
    }

    fn isTracked(files: []const File, path: []const u8) bool {
        for (files) |f| if (std.mem.eql(u8, f.path, path)) return true;
        return false;
    }

    fn lstat(self: *Fake, path: []const u8) ?Io.File.Stat {
        return Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch null;
    }

    fn patterns(self: *Fake, root: []const u8) ![]const []const u8 {
        const file = try std.fs.path.join(self.arena, &.{ root, ".gitignore" });
        const body = Io.Dir.cwd().readFileAlloc(self.io, file, self.arena, .limited(1 << 16)) catch return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, body, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const name = std.mem.trimEnd(u8, line, "/");
            if (std.mem.indexOfAny(u8, name, "*?[]!/\\") != null) {
                std.log.err("fake git: {s} holds the pattern \"{s}\", and the fake reads only a plain name or a name/ of a folder", .{ file, line });
                return error.Unanswered;
            }
            try out.append(self.arena, line);
        }
        return out.items;
    }

    fn ignored(rules: []const []const u8, rel: []const u8, is_dir: bool) bool {
        var parts = std.mem.splitScalar(u8, rel, '/');
        while (parts.next()) |part| {
            const folder = parts.peek() != null or is_dir;
            for (rules) |rule| {
                const dir_only = std.mem.endsWith(u8, rule, "/");
                if (std.mem.eql(u8, part, std.mem.trimEnd(u8, rule, "/")) and (folder or !dir_only)) return true;
            }
        }
        return false;
    }

    fn untracked(self: *Fake, at: Where) ![]const []const u8 {
        const root = self.tree(at).path;
        const rules = try self.patterns(root);
        var out: std.ArrayList([]const u8) = .empty;
        try self.walk(root, "", self.tracked(at), rules, &out);
        std.mem.sort([]const u8, out.items, {}, lessThan);
        return out.items;
    }

    fn walk(self: *Fake, root: []const u8, rel: []const u8, files: []const File, rules: []const []const u8, out: *std.ArrayList([]const u8)) !void {
        var dir = Io.Dir.cwd().openDir(self.io, if (rel.len == 0) root else try std.fs.path.join(self.arena, &.{ root, rel }), .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (rel.len == 0 and std.mem.eql(u8, entry.name, ".git")) continue;
            const path = if (rel.len == 0) try self.arena.dupe(u8, entry.name) else try std.fs.path.join(self.arena, &.{ rel, entry.name });
            if (entry.kind == .directory) {
                if (ignored(rules, path, true)) continue;
                if (self.lstat(try std.fs.path.join(self.arena, &.{ root, path, ".git" })) != null) {
                    try out.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}/", .{path}));
                    continue;
                }
                try self.walk(root, path, files, rules, out);
                continue;
            }
            if (isTracked(files, path) or ignored(rules, path, false)) continue;
            try out.append(self.arena, path);
        }
    }

    fn snapshot(self: *Fake, at: Where) ![]const File {
        const root = self.tree(at).path;
        var paths: std.ArrayList([]const u8) = .empty;
        for (self.tracked(at)) |f| try paths.append(self.arena, f.path);
        for (try self.untracked(at)) |p| if (!std.mem.endsWith(u8, p, "/")) try paths.append(self.arena, p);
        std.mem.sort([]const u8, paths.items, {}, lessThan);
        var out: std.ArrayList(File) = .empty;
        for (paths.items) |p| {
            const full = try std.fs.path.join(self.arena, &.{ root, p });
            const info = self.lstat(full) orelse continue;
            switch (info.kind) {
                .directory => continue,
                .file => try out.append(self.arena, .{ .path = p, .data = try Io.Dir.cwd().readFileAlloc(self.io, full, self.arena, .limited(1 << 24)) }),
                else => {
                    std.log.err("fake git: {s} is neither a file nor a folder, and the fake commits only files", .{full});
                    return error.Unanswered;
                },
            }
        }
        return out.items;
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    fn zeroed(gpa: Allocator, paths: []const []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        for (paths) |p| {
            try out.appendSlice(gpa, p);
            try out.append(gpa, 0);
        }
        return out.items;
    }

    fn answer(context: *anyopaque, gpa: Allocator, cwd: ?[]const u8, args: []const []const u8) ?[]u8 {
        const self: *Fake = @ptrCast(@alignCast(context));
        const joined = std.mem.join(self.arena, " ", args) catch return null;
        const line = (if (cwd) |dir| std.fmt.allocPrint(self.arena, "git -C {s} {s}", .{ dir, joined }) else std.fmt.allocPrint(self.arena, "git {s}", .{joined})) catch return null;
        self.calls.append(self.arena, line) catch return null;
        const dir = cwd orelse return unanswered(line);
        return self.reply(gpa, dir, args, joined) catch |err| switch (err) {
            error.Unanswered => unanswered(line),
            else => null,
        };
    }

    fn unanswered(line: []const u8) ?[]u8 {
        std.log.err("fake git does not answer `{s}`: pfxrun issued a command the fake has no model of", .{line});
        return null;
    }

    fn reply(self: *Fake, gpa: Allocator, cwd: []const u8, all: []const []const u8, joined: []const u8) ![]u8 {
        var args = all;
        while (args.len >= 2 and std.mem.eql(u8, args[0], "-c")) {
            if (!std.mem.eql(u8, args[1], "core.hooksPath=/dev/null")) return error.Unanswered;
            args = args[2..];
        }
        const asked = if (args.len == all.len) joined else try std.mem.join(self.arena, " ", args);
        const at = self.find(cwd) orelse return error.NotARepository;
        const r = &self.repos.items[at.repo];
        const eql = std.mem.eql;

        if (eql(u8, asked, "rev-parse --show-toplevel")) return std.fmt.allocPrint(gpa, "{s}\n", .{self.tree(at).path});
        if (eql(u8, asked, "rev-parse --show-toplevel --path-format=absolute --git-common-dir HEAD^{commit}")) {
            const c = self.headOf(at) orelse return error.NoCommit;
            return std.fmt.allocPrint(gpa, "{s}\n{s}/.git\n{s}\n", .{ self.tree(at).path, r.main, self.commits.items[c].id });
        }
        if (eql(u8, asked, "rev-parse --path-format=absolute --git-common-dir")) return std.fmt.allocPrint(gpa, "{s}/.git\n", .{r.main});
        if (eql(u8, asked, "rev-parse --verify -q HEAD^{commit}")) {
            const c = self.headOf(at) orelse return error.NoCommit;
            return std.fmt.allocPrint(gpa, "{s}\n", .{self.commits.items[c].id});
        }
        if (eql(u8, asked, "symbolic-ref --quiet --short HEAD")) {
            const name = self.tree(at).branch orelse return error.Detached;
            return std.fmt.allocPrint(gpa, "{s}\n", .{name});
        }
        if (eql(u8, asked, "for-each-ref --format=%(refname:short) refs/heads")) {
            var names: std.ArrayList([]const u8) = .empty;
            for (r.branches.items) |b| if (b.commit != null) try names.append(self.arena, b.name);
            std.mem.sort([]const u8, names.items, {}, lessThan);
            var out: std.ArrayList(u8) = .empty;
            for (names.items) |name| try out.print(gpa, "{s}\n", .{name});
            return out.items;
        }
        if (eql(u8, asked, "worktree list --porcelain")) {
            var out: std.ArrayList(u8) = .empty;
            for (r.worktrees.items, 0..) |w, i| {
                const c = self.headOf(.{ .repo = at.repo, .tree = i });
                try out.print(gpa, "worktree {s}\nHEAD {s}\n", .{ w.path, if (c) |index| self.commits.items[index].id else &zero_id });
                if (w.branch) |name| try out.print(gpa, "branch refs/heads/{s}\n\n", .{name}) else try out.appendSlice(gpa, "detached\n\n");
            }
            return out.items;
        }
        if (eql(u8, asked, "worktree prune")) {
            var i: usize = r.worktrees.items.len;
            while (i > 1) {
                i -= 1;
                if (self.lstat(r.worktrees.items[i].path) == null) _ = r.worktrees.orderedRemove(i);
            }
            return gpa.dupe(u8, "");
        }
        if (eql(u8, asked, "ls-files -z -c")) {
            var paths: std.ArrayList([]const u8) = .empty;
            for (self.tracked(at)) |f| try paths.append(self.arena, f.path);
            return zeroed(gpa, paths.items);
        }
        if (eql(u8, asked, "ls-files -z -o --exclude-standard")) return zeroed(gpa, try self.untracked(at));
        if (eql(u8, asked, "ls-files -z -co --exclude-standard --deduplicate")) {
            var paths: std.ArrayList([]const u8) = .empty;
            for (self.tracked(at)) |f| try paths.append(self.arena, f.path);
            for (try self.untracked(at)) |p| try paths.append(self.arena, p);
            std.mem.sort([]const u8, paths.items, {}, lessThan);
            return zeroed(gpa, paths.items);
        }
        if (args.len == 4 and eql(u8, args[0], "reset") and eql(u8, args[1], "-q") and eql(u8, args[2], "--mixed")) {
            try self.setHead(at, self.resolve(at, args[3]) orelse return error.UnknownRevision);
            return gpa.dupe(u8, "");
        }
        if (args.len == 3 and eql(u8, args[0], "check-ignore") and eql(u8, args[1], "-q")) {
            const root = self.tree(at).path;
            const info = self.lstat(try std.fs.path.join(self.arena, &.{ root, args[2] }));
            if (!ignored(try self.patterns(root), args[2], info != null and info.?.kind == .directory)) return error.NotIgnored;
            return gpa.dupe(u8, "");
        }
        if (args.len == 7 and eql(u8, args[0], "worktree") and eql(u8, args[1], "add") and eql(u8, args[2], "-q") and eql(u8, args[3], "-f") and eql(u8, args[4], "--detach")) {
            const c = self.resolve(at, args[6]) orelse return error.UnknownRevision;
            try self.add(at.repo, args[5], c, .detach);
            return gpa.dupe(u8, "");
        }
        if (args.len == 5 and eql(u8, args[0], "diff") and eql(u8, args[1], "-z") and eql(u8, args[2], "--name-only")) {
            const a = self.commits.items[self.resolve(at, args[3]) orelse return error.UnknownRevision].files;
            const b = self.commits.items[self.resolve(at, args[4]) orelse return error.UnknownRevision].files;
            var paths: std.ArrayList([]const u8) = .empty;
            for (a) |f| {
                const same = for (b) |g| {
                    if (eql(u8, f.path, g.path)) break eql(u8, f.data, g.data);
                } else false;
                if (!same) try paths.append(self.arena, f.path);
            }
            for (b) |g| if (!isTracked(a, g.path)) try paths.append(self.arena, g.path);
            std.mem.sort([]const u8, paths.items, {}, lessThan);
            return zeroed(gpa, paths.items);
        }
        return error.Unanswered;
    }
};
