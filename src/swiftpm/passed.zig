const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn folder(gpa: Allocator, repo_dir: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(gpa, &.{ repo_dir, "tests" });
}

pub fn scratch(gpa: Allocator, repo_dir: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(gpa, &.{ repo_dir, "tests", "swiftpm" });
}

fn marker(gpa: Allocator, repo_dir: []const u8, hash: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(gpa, &.{ repo_dir, "tests", "passed", hash });
}

fn manifestFile(gpa: Allocator, repo_dir: []const u8, key: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(gpa, "{s}/tests/manifests/{s}.json", .{ repo_dir, key });
}

pub fn has(gpa: Allocator, io: Io, repo_dir: []const u8, hash: []const u8) bool {
    const path = marker(gpa, repo_dir, hash) catch return false;
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

pub fn mark(gpa: Allocator, io: Io, repo_dir: []const u8, hash: []const u8) !void {
    try place(gpa, io, try marker(gpa, repo_dir, hash), "");
}

pub fn cached(gpa: Allocator, io: Io, repo_dir: []const u8, key: []const u8) ?[]u8 {
    const path = manifestFile(gpa, repo_dir, key) catch return null;
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)) catch null;
}

pub fn keep(gpa: Allocator, io: Io, repo_dir: []const u8, key: []const u8, body: []const u8) !void {
    try place(gpa, io, try manifestFile(gpa, repo_dir, key), body);
}

fn place(gpa: Allocator, io: Io, path: []const u8, body: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    const staging = try std.fmt.allocPrint(gpa, "{s}.{d}.tmp", .{ path, std.c.getpid() });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = staging, .data = body });
    Io.Dir.rename(Io.Dir.cwd(), staging, Io.Dir.cwd(), path, io) catch |err| {
        Io.Dir.cwd().deleteFile(io, staging) catch {};
        return err;
    };
}

test "a passed digest is remembered next to the repository's slots, and a cached manifest comes back as it was kept" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "App-1234abcd" });

    try std.testing.expect(!has(arena, io, repo, "aa11"));
    try mark(arena, io, repo, "aa11");
    try mark(arena, io, repo, "aa11");
    if (!has(arena, io, repo, "aa11") or has(arena, io, repo, "bb22")) {
        std.debug.print("a digest marked as passed was not found again, or another one was: tests would rerun every time, or be skipped unseen\n", .{});
        return error.TestUnexpectedResult;
    }

    try std.testing.expect(cached(arena, io, repo, "k1") == null);
    try keep(arena, io, repo, "k1", "{\"name\":\"Acme\"}");
    try std.testing.expectEqualStrings("{\"name\":\"Acme\"}", cached(arena, io, repo, "k1").?);
}
