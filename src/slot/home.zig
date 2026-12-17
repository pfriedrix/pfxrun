const std = @import("std");
const Io = std.Io;

pub const Error = error{NoHomeDirectory} || std.mem.Allocator.Error;

pub fn root(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) Error![]const u8 {
    if (environ.get("PFXRUN_SLOTS")) |path| {
        if (path.len > 0) return gpa.dupe(u8, path);
    }
    const home = environ.get("HOME") orelse return Error.NoHomeDirectory;
    return std.fs.path.join(gpa, &.{ home, "Library", "Developer", "pfxrun", "slots" });
}

pub fn repoName(gpa: std.mem.Allocator, main: []const u8) ![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(main, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..4], .lower);
    return std.fmt.allocPrint(gpa, "{s}-{s}", .{ std.fs.path.basename(main), &hex });
}

pub const Repo = struct {
    dir: []const u8,
    main: []const u8,

    pub fn slot(self: Repo, gpa: std.mem.Allocator, n: u32) !Slot {
        const dir = try std.fmt.allocPrint(gpa, "{s}/{d}", .{ self.dir, n });
        return .{
            .n = n,
            .dir = dir,
            .src = try std.fs.path.join(gpa, &.{ dir, "src" }),
            .derived_data = try std.fs.path.join(gpa, &.{ dir, "DerivedData" }),
            .swiftpm = try std.fs.path.join(gpa, &.{ dir, "SwiftPM" }),
            .state = try std.fs.path.join(gpa, &.{ dir, "state.json" }),
            .lock = try std.fs.path.join(gpa, &.{ dir, "lock" }),
            .cache = try self.cache(gpa),
        };
    }

    pub fn cache(self: Repo, gpa: std.mem.Allocator) ![]const u8 {
        return std.fs.path.join(gpa, &.{ self.dir, "CompilationCache.noindex" });
    }
};

pub const Slot = struct {
    n: u32,
    dir: []const u8,
    src: []const u8,
    derived_data: []const u8,
    swiftpm: []const u8,
    state: []const u8,
    lock: []const u8,
    cache: []const u8,
};

pub fn repo(gpa: std.mem.Allocator, slots_root: []const u8, main: []const u8) !Repo {
    const name = try repoName(gpa, main);
    return .{ .dir = try std.fs.path.join(gpa, &.{ slots_root, name }), .main = main };
}

pub fn permit(gpa: std.mem.Allocator, slots_root: []const u8, i: u32) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/permits/{d}", .{ slots_root, i });
}

pub fn writeMarker(gpa: std.mem.Allocator, io: Io, r: Repo) !void {
    try Io.Dir.cwd().createDirPath(io, r.dir);
    const path = try std.fs.path.join(gpa, &.{ r.dir, "repo.json" });
    const body = try std.json.Stringify.valueAlloc(gpa, .{ .main = r.main }, .{});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body });
}

pub fn readMarker(gpa: std.mem.Allocator, io: Io, repo_dir: []const u8) ?[]const u8 {
    const path = std.fs.path.join(gpa, &.{ repo_dir, "repo.json" }) catch return null;
    const raw = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 10)) catch return null;
    const parsed = std.json.parseFromSliceLeaky(struct { main: []const u8 }, gpa, raw, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    return parsed.main;
}

pub fn existingSlots(gpa: std.mem.Allocator, io: Io, repo_dir: []const u8) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    var dir = Io.Dir.cwd().openDir(io, repo_dir, .{ .iterate = true }) catch return out.toOwnedSlice(gpa);
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const n = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        if (n == 0) continue;
        try out.append(gpa, n);
    }
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    return out.toOwnedSlice(gpa);
}

pub fn isInsideRoot(slots_root: []const u8, path: []const u8) bool {
    const base = std.mem.trimEnd(u8, slots_root, "/");
    if (base.len == 0) return false;
    return std.mem.startsWith(u8, path, base) and path.len > base.len and path[base.len] == '/';
}

test "a repository's slots are named after its main checkout and stay put when the worktree moves" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = try repoName(arena, "/x/Projects/App");
    const b = try repoName(arena, "/x/Projects/App");
    const other = try repoName(arena, "/y/Projects/App");
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(std.mem.startsWith(u8, a, "App-"));
    try std.testing.expectEqual(@as(usize, "App-".len + 8), a.len);
    if (std.mem.eql(u8, a, other)) {
        std.debug.print("two checkouts named App in different folders would share slots and overwrite each other's mirror\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "the slots root follows PFXRUN_SLOTS and otherwise lives under the user's Library" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", "/Users/someone");
    try std.testing.expectEqualStrings("/Users/someone/Library/Developer/pfxrun/slots", try root(arena, &environ));
    try environ.put("PFXRUN_SLOTS", "/tmp/slots");
    try std.testing.expectEqualStrings("/tmp/slots", try root(arena, &environ));
}

test "only a path strictly under the slots root counts as a slot's" {
    try std.testing.expect(isInsideRoot("/r/slots", "/r/slots/App-1234abcd/1/src"));
    try std.testing.expect(isInsideRoot("/r/slots/", "/r/slots/App-1234abcd/1/src"));
    try std.testing.expect(!isInsideRoot("/r/slots", "/r/slots"));
    try std.testing.expect(!isInsideRoot("/r/slots", "/r/slotsother/x"));
    try std.testing.expect(!isInsideRoot("", "/anything"));
}
