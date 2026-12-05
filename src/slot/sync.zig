const std = @import("std");
const Io = std.Io;
const exec = @import("../exec.zig");
const state_mod = @import("state.zig");

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

pub const Error = error{ SyncFailed, CaseClash } || std.mem.Allocator.Error;

pub const Result = struct {
    files: usize,
    changed: usize,
    removed: usize,
    clash: ?[2][]const u8 = null,
};

pub const Git = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,

    pub fn run(self: Git, cwd: []const u8, args: []const []const u8) ?[]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        argv.append(self.gpa, "git") catch return null;
        argv.appendSlice(self.gpa, args) catch return null;
        const out = exec.runWith(self.gpa, self.io, argv.items, cwd, self.environ) catch return null;
        if (!out.ok()) return null;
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
};

pub fn listTree(g: Git, top: []const u8) ?[][]const u8 {
    const tracked = g.list(top, &.{ "ls-files", "-z", "-c" }) orelse return null;
    const untracked = g.list(top, &.{ "ls-files", "-z", "-o", "--exclude-standard" }) orelse return null;
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    for ([_][][]const u8{ tracked, untracked }) |group| {
        for (group) |path| {
            if (std.mem.endsWith(u8, path, "/")) continue;
            seen.put(g.gpa, path, {}) catch return null;
        }
    }
    return seen.keys();
}

pub fn caseClash(gpa: std.mem.Allocator, paths: []const []const u8) !?[2][]const u8 {
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (paths) |path| {
        var end: usize = 0;
        while (end < path.len) {
            end = if (std.mem.indexOfScalarPos(u8, path, end + 1, '/')) |slash| slash else path.len;
            const name = path[0..end];
            const lower = try std.ascii.allocLowerString(gpa, name);
            const got = try seen.getOrPut(gpa, lower);
            if (got.found_existing) {
                if (!std.mem.eql(u8, got.value_ptr.*, name)) return .{ got.value_ptr.*, name };
            } else got.value_ptr.* = name;
        }
    }
    return null;
}

fn lstat(io: Io, path: []const u8) ?Io.File.Stat {
    return Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch null;
}

fn sameStamp(a: ?state_mod.Stamp, b: ?state_mod.Stamp) bool {
    const x = a orelse return false;
    const y = b orelse return false;
    return x[0] == y[0] and x[1] == y[1] and x[2] == y[2];
}

fn stampOrNull(stat: ?Io.File.Stat) ?state_mod.Stamp {
    return if (stat) |s| state_mod.stampOf(s) else null;
}

const Parents = struct {
    known: std.StringHashMapUnmanaged(void) = .empty,

    fn real(self: *Parents, gpa: std.mem.Allocator, io: Io, root: []const u8, rel: []const u8) bool {
        var end: usize = 0;
        while (std.mem.indexOfScalarPos(u8, rel, end, '/')) |slash| : (end = slash + 1) {
            const dir = std.fs.path.join(gpa, &.{ root, rel[0..slash] }) catch return false;
            if (self.known.contains(dir)) continue;
            const info = lstat(io, dir) orelse return false;
            if (info.kind != .directory) return false;
            self.known.put(gpa, dir, {}) catch return false;
        }
        return true;
    }

    fn make(self: *Parents, gpa: std.mem.Allocator, io: Io, root: []const u8, rel: []const u8) !void {
        var end: usize = 0;
        while (std.mem.indexOfScalarPos(u8, rel, end, '/')) |slash| : (end = slash + 1) {
            const dir = try std.fs.path.join(gpa, &.{ root, rel[0..slash] });
            if (self.known.contains(dir)) continue;
            if (lstat(io, dir)) |info| {
                if (info.kind != .directory) {
                    try Io.Dir.cwd().deleteFile(io, dir);
                    try Io.Dir.cwd().createDir(io, dir, .default_dir);
                }
            } else try Io.Dir.cwd().createDir(io, dir, .default_dir);
            try self.known.put(gpa, dir, {});
        }
    }
};

fn sameContent(io: Io, from: []const u8, a: Io.File.Stat, to: []const u8) bool {
    const b = lstat(io, to) orelse return false;
    if (b.kind == .directory) return false;
    if ((a.kind == .sym_link) != (b.kind == .sym_link)) return false;
    if (a.kind == .sym_link) {
        var x: [std.fs.max_path_bytes]u8 = undefined;
        var y: [std.fs.max_path_bytes]u8 = undefined;
        const lx = Io.Dir.cwd().readLink(io, from, &x) catch return false;
        const ly = Io.Dir.cwd().readLink(io, to, &y) catch return false;
        return std.mem.eql(u8, x[0..lx], y[0..ly]);
    }
    if (a.size != b.size) return false;
    const fa = Io.Dir.cwd().openFile(io, from, .{}) catch return false;
    defer fa.close(io);
    const fb = Io.Dir.cwd().openFile(io, to, .{}) catch return false;
    defer fb.close(io);
    var ba: [64 * 1024]u8 = undefined;
    var bb: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const na = fa.readPositionalAll(io, &ba, offset) catch return false;
        const nb = fb.readPositionalAll(io, &bb, offset) catch return false;
        if (na != nb) return false;
        if (na == 0) return true;
        if (!std.mem.eql(u8, ba[0..na], bb[0..nb])) return false;
        offset += na;
    }
}

fn copyEntry(gpa: std.mem.Allocator, io: Io, from: []const u8, stat: Io.File.Stat, to: []const u8) !void {
    if (lstat(io, to)) |found| {
        if (found.kind == .directory) try Io.Dir.cwd().deleteTree(io, to) else try Io.Dir.cwd().deleteFile(io, to);
    }
    if (stat.kind == .sym_link) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try Io.Dir.cwd().readLink(io, from, &buf);
        try Io.Dir.cwd().symLink(io, buf[0..n], to, .{});
        return;
    }
    const src_z = try gpa.dupeSentinel(u8, from, 0);
    const dst_z = try gpa.dupeSentinel(u8, to, 0);
    if (clonefile(src_z, dst_z, 0) != 0) {
        try Io.Dir.cwd().copyFile(from, Io.Dir.cwd(), to, io, .{});
    }
    try Io.Dir.cwd().setFilePermissions(io, to, stat.permissions, .{});
    try Io.Dir.cwd().setTimestampsNow(io, to, .{});
}

fn sameMode(a: Io.File.Stat, b: ?Io.File.Stat) bool {
    const other = b orelse return false;
    return (a.permissions.toMode() & 0o7777) == (other.permissions.toMode() & 0o7777);
}

pub fn mirror(
    g: Git,
    top: []const u8,
    head: []const u8,
    src: []const u8,
    known: state_mod.State,
) Error!struct { result: Result, files: []state_mod.Entry } {
    const gpa = g.gpa;
    const io = g.io;
    _ = g.run(src, &.{ "reset", "-q", "--mixed", head }) orelse return Error.SyncFailed;
    const listed = listTree(g, top) orelse return Error.SyncFailed;
    const in_slot = g.list(src, &.{ "ls-files", "-z", "-co", "--exclude-standard", "--deduplicate" }) orelse
        return Error.SyncFailed;

    var sources: std.StringArrayHashMapUnmanaged(Io.File.Stat) = .empty;
    for (listed) |path| {
        const full = try std.fs.path.join(gpa, &.{ top, path });
        const info = lstat(io, full) orelse continue;
        if (info.kind == .directory) continue;
        try sources.put(gpa, path, info);
    }

    const case_insensitive = lstat(io, try std.fs.path.join(gpa, &.{ src, ".GIT" })) != null;
    if (case_insensitive) {
        if (try caseClash(gpa, sources.keys())) |pair| {
            return .{ .result = .{ .files = sources.count(), .changed = 0, .removed = 0, .clash = pair }, .files = &.{} };
        }
    }

    const index = try known.index(gpa);
    var parents: Parents = .{};
    var removed: usize = 0;
    var gone: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (in_slot) |path| if (!std.mem.endsWith(u8, path, "/")) try gone.put(gpa, path, {});
    for (known.files) |entry| try gone.put(gpa, entry.path, {});
    for (gone.keys()) |path| {
        if (sources.contains(path)) continue;
        if (!parents.real(gpa, io, src, path)) continue;
        const full = try std.fs.path.join(gpa, &.{ src, path });
        const found = lstat(io, full) orelse continue;
        if (found.kind == .directory) continue;
        Io.Dir.cwd().deleteFile(io, full) catch return Error.SyncFailed;
        parents.known.clearRetainingCapacity();
        removed += 1;
    }

    var files: std.ArrayList(state_mod.Entry) = .empty;
    try files.ensureTotalCapacity(gpa, sources.count());
    var changed: usize = 0;
    var it = sources.iterator();
    while (it.next()) |item| {
        const path = item.key_ptr.*;
        const source = item.value_ptr.*;
        const from = try std.fs.path.join(gpa, &.{ top, path });
        const to = try std.fs.path.join(gpa, &.{ src, path });
        const in_place = parents.real(gpa, io, src, path);
        var target = if (in_place) lstat(io, to) else null;
        const recorded = index.get(path);
        const untouched = in_place and recorded != null and
            sameStamp(recorded.?.src, state_mod.stampOf(source)) and sameStamp(recorded.?.dst, stampOrNull(target));
        if (!untouched) {
            if (!in_place or !sameContent(io, from, source, to)) {
                parents.make(gpa, io, src, path) catch return Error.SyncFailed;
                copyEntry(gpa, io, from, source, to) catch return Error.SyncFailed;
                changed += 1;
            } else if (source.kind == .file and !sameMode(source, target)) {
                Io.Dir.cwd().setFilePermissions(io, to, source.permissions, .{}) catch return Error.SyncFailed;
                changed += 1;
            }
            target = lstat(io, to);
        }
        const dst = stampOrNull(target) orelse return Error.SyncFailed;
        files.appendAssumeCapacity(.{ .path = path, .src = state_mod.stampOf(source), .dst = dst });
    }
    return .{ .result = .{ .files = sources.count(), .changed = changed, .removed = removed }, .files = files.items };
}

pub fn changedBy(gpa: std.mem.Allocator, io: Io, src: []const u8, files: []const state_mod.Entry) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (files) |entry| {
        const full = try std.fs.path.join(gpa, &.{ src, entry.path });
        if (!sameStamp(entry.dst, stampOrNull(lstat(io, full)))) try out.append(gpa, entry.path);
    }
    return out.toOwnedSlice(gpa);
}

pub fn runGitForTest(gpa: std.mem.Allocator, io: Io, cwd: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(gpa, &.{ "git", "-c", "user.email=pfxrun@example.com", "-c", "user.name=pfxrun", "-c", "commit.gpgsign=false" });
    try argv.appendSlice(gpa, args);
    const out = try exec.run(gpa, io, argv.items, cwd);
    if (!out.ok()) {
        std.debug.print("git {s} failed: {s}\n", .{ args[0], exec.message(out) });
        return error.GitFailed;
    }
}

const Fixture = struct {
    arena: std.mem.Allocator,
    io: Io,
    top: []const u8,
    src: []const u8,
    environ: std.process.Environ.Map,

    fn git(self: *Fixture) Git {
        return .{ .gpa = self.arena, .io = self.io, .environ = &self.environ };
    }

    fn write(self: *Fixture, rel: []const u8, data: []const u8) !void {
        const full = try std.fs.path.join(self.arena, &.{ self.top, rel });
        if (std.fs.path.dirname(full)) |dir| try Io.Dir.cwd().createDirPath(self.io, dir);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = full, .data = data });
    }

    fn mtime(self: *Fixture, rel: []const u8) i96 {
        const full = std.fs.path.join(self.arena, &.{ self.src, rel }) catch unreachable;
        return (lstat(self.io, full) orelse unreachable).mtime.nanoseconds;
    }

    fn head(self: *Fixture) ![]const u8 {
        const out = try exec.capture(self.arena, self.io, &.{ "git", "rev-parse", "HEAD" }, self.top);
        return out;
    }
};

fn fixture(arena: std.mem.Allocator, io: Io, dir: []const u8) !Fixture {
    const top = try std.fs.path.join(arena, &.{ dir, "repo" });
    try Io.Dir.cwd().createDirPath(io, top);
    var f: Fixture = .{ .arena = arena, .io = io, .top = top, .src = try std.fs.path.join(arena, &.{ dir, "slot", "src" }), .environ = .init(arena) };
    try f.environ.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");
    try f.environ.put("HOME", dir);
    try runGitForTest(arena, io, top, &.{ "init", "-q", "-b", "main" });
    try f.write("App/A.swift", "let a = 1\n");
    try f.write("App/B.swift", "let b = 2\n");
    try f.write("README.md", "hi\n");
    try f.write(".gitignore", "build/\n");
    try runGitForTest(arena, io, top, &.{ "add", "-A" });
    try runGitForTest(arena, io, top, &.{ "commit", "-q", "-m", "first" });
    try runGitForTest(arena, io, top, &.{ "worktree", "add", "-q", "-f", "--detach", f.src, "HEAD" });
    return f;
}

test "a second mirror of an unchanged tree rewrites nothing, and a changed file alone gets a new mtime" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var f = try fixture(arena, io, dir);

    const first = try mirror(f.git(), f.top, try f.head(), f.src, .{});
    try std.testing.expectEqual(@as(usize, 0), first.result.changed);
    const untouched_before = f.mtime("App/B.swift");

    try f.write("App/A.swift", "let a = 42\n");
    try f.write("App/New.swift", "let n = 0\n");
    const second = try mirror(f.git(), f.top, try f.head(), f.src, .{ .files = first.files });
    try std.testing.expectEqual(@as(usize, 2), second.result.changed);
    if (f.mtime("App/B.swift") != untouched_before) {
        std.debug.print("an unchanged file got a new mtime: Xcode recompiles it and the slot is no warmer than a fresh worktree\n", .{});
        return error.TestUnexpectedResult;
    }
    const copied = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ f.src, "App/A.swift" }), arena, .limited(1024));
    try std.testing.expectEqualStrings("let a = 42\n", copied);

    const third = try mirror(f.git(), f.top, try f.head(), f.src, .{ .files = second.files });
    try std.testing.expectEqual(@as(usize, 0), third.result.changed);
    try std.testing.expectEqual(@as(usize, 0), third.result.removed);
}

test "a file deleted in the worktree leaves the slot, and ignored build output in the slot is never touched" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var f = try fixture(arena, io, dir);

    const first = try mirror(f.git(), f.top, try f.head(), f.src, .{});
    const output = try std.fs.path.join(arena, &.{ f.src, "build", "out.o" });
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(output).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = output, .data = "obj" });

    try Io.Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ f.top, "README.md" }));
    const second = try mirror(f.git(), f.top, try f.head(), f.src, .{ .files = first.files });
    try std.testing.expectEqual(@as(usize, 1), second.result.removed);
    try std.testing.expect(lstat(io, try std.fs.path.join(arena, &.{ f.src, "README.md" })) == null);
    if (lstat(io, output) == null) {
        std.debug.print("the mirror deleted ignored build output in the slot: every build there would start cold\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "a symlink is mirrored as a link, a file that became a folder is replaced, and nothing is written through a link" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var f = try fixture(arena, io, dir);

    try Io.Dir.cwd().symLink(io, "App", try std.fs.path.join(arena, &.{ f.top, "Link" }), .{});
    const first = try mirror(f.git(), f.top, try f.head(), f.src, .{});
    const link = lstat(io, try std.fs.path.join(arena, &.{ f.src, "Link" })).?;
    try std.testing.expectEqual(Io.File.Kind.sym_link, link.kind);

    try Io.Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ f.top, "README.md" }));
    try f.write("README.md/inner.txt", "now a folder\n");
    const second = try mirror(f.git(), f.top, try f.head(), f.src, .{ .files = first.files });
    const inner = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ f.src, "README.md", "inner.txt" }), arena, .limited(1024));
    try std.testing.expectEqualStrings("now a folder\n", inner);

    const third = try mirror(f.git(), f.top, try f.head(), f.src, .{ .files = second.files });
    try std.testing.expectEqual(@as(usize, 0), third.result.changed);
}

test "only the permission bits changing keeps the file's mtime" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var f = try fixture(arena, io, dir);

    const first = try mirror(f.git(), f.top, try f.head(), f.src, .{});
    const before = f.mtime("App/A.swift");
    try Io.Dir.cwd().setFilePermissions(io, try std.fs.path.join(arena, &.{ f.top, "App/A.swift" }), .fromMode(0o755), .{});
    const second = try mirror(f.git(), f.top, try f.head(), f.src, .{ .files = first.files });
    try std.testing.expectEqual(@as(usize, 1), second.result.changed);
    try std.testing.expectEqual(before, f.mtime("App/A.swift"));
    const mode = lstat(io, try std.fs.path.join(arena, &.{ f.src, "App/A.swift" })).?.permissions.toMode();
    try std.testing.expectEqual(@as(u32, 0o755), @as(u32, @intCast(mode & 0o7777)));
}

test "two paths that differ only in case are named instead of mirrored onto one file" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pair = (try caseClash(arena, &.{ "App/Model.swift", "app/Other.swift" })).?;
    try std.testing.expectEqualStrings("App", pair[0]);
    try std.testing.expectEqualStrings("app", pair[1]);
    try std.testing.expect(try caseClash(arena, &.{ "App/Model.swift", "App/model2.swift" }) == null);
}

test "files the command changed in the slot are found by their stamps" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var f = try fixture(arena, io, dir);

    const synced = try mirror(f.git(), f.top, try f.head(), f.src, .{});
    try std.testing.expectEqual(@as(usize, 0), (try changedBy(arena, io, f.src, synced.files)).len);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ f.src, "App/B.swift" }), .data = "let b = 3\n" });
    const changed = try changedBy(arena, io, f.src, synced.files);
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expectEqualStrings("App/B.swift", changed[0]);
}
