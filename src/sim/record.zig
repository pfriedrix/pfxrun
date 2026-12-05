const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const home = @import("../slot/home.zig");

pub const Record = struct {
    main: []const u8,
    name: []const u8,
};

pub fn folder(arena: Allocator, cache: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(arena, &.{ cache, "simulators" });
}

pub fn file(arena: Allocator, cache: []const u8, main: []const u8, name: []const u8) ![]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..4], .lower);
    return std.fs.path.join(arena, &.{ try folder(arena, cache), try std.fmt.allocPrint(arena, "{s}-{s}.json", .{ try home.repoName(arena, main), &hex }) });
}

pub fn write(arena: Allocator, io: Io, cache: []const u8, main: []const u8, name: []const u8) !void {
    const path = try file(arena, cache, main, name);
    const body = try std.json.Stringify.valueAlloc(arena, Record{ .main = main, .name = name }, .{});
    if (Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 10))) |held| {
        if (std.mem.eql(u8, held, body)) return;
    } else |_| {}
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    const staging = try std.fmt.allocPrint(arena, "{s}.{d}.tmp", .{ path, std.c.getpid() });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = staging, .data = body });
    Io.Dir.rename(Io.Dir.cwd(), staging, Io.Dir.cwd(), path, io) catch |err| {
        Io.Dir.cwd().deleteFile(io, staging) catch {};
        return err;
    };
}

pub fn list(arena: Allocator, io: Io, cache: []const u8) ![]const Record {
    var out: std.ArrayList(Record) = .empty;
    const at = try folder(arena, cache);
    var dir = Io.Dir.cwd().openDir(io, at, .{ .iterate = true }) catch return out.items;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const raw = dir.readFileAlloc(io, entry.name, arena, .limited(64 << 10)) catch continue;
        const parsed = std.json.parseFromSliceLeaky(Record, arena, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        if (parsed.main.len == 0 or parsed.name.len == 0) continue;
        try out.append(arena, parsed);
    }
    std.mem.sort(Record, out.items, {}, before);
    return out.items;
}

fn before(_: void, a: Record, b: Record) bool {
    const order = std.mem.order(u8, a.main, b.main);
    if (order != .eq) return order == .lt;
    return std.mem.lessThan(u8, a.name, b.name);
}

pub fn namesOf(arena: Allocator, records: []const Record, main: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (records) |r| {
        if (std.mem.eql(u8, r.main, main)) try out.append(arena, r.name);
    }
    return out.items;
}

test "each repository keeps one record per simulator name it ran with, and writing the same one again changes nothing" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try write(arena, io, cache, "/Users/me/src/app", "Acme live");
    try write(arena, io, cache, "/Users/me/src/app", "Acme check");
    try write(arena, io, cache, "/Users/me/src/app", "Acme live");
    try write(arena, io, cache, "/Users/me/src/other", "Acme live");

    const records = try list(arena, io, cache);
    try std.testing.expectEqual(@as(usize, 3), records.len);
    const names = try namesOf(arena, records, "/Users/me/src/app");
    if (names.len != 2 or !std.mem.eql(u8, names[0], "Acme check") or !std.mem.eql(u8, names[1], "Acme live")) {
        std.debug.print("the repository's recorded names were {any}: forget would miss the simulators a second config made\n", .{names});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 1), (try namesOf(arena, records, "/Users/me/src/other")).len);
    try std.testing.expectEqual(@as(usize, 0), (try namesOf(arena, records, "/Users/me/src/none")).len);
}

test "a cache with no records, or with a file that is not one, reads as no records rather than failing" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try std.testing.expectEqual(@as(usize, 0), (try list(arena, io, cache)).len);
    try tmp.dir.createDirPath(io, "simulators");
    try tmp.dir.writeFile(io, .{ .sub_path = "simulators/broken.json", .data = "{\"main\":" });
    try tmp.dir.writeFile(io, .{ .sub_path = "simulators/empty.json", .data = "{\"main\":\"\",\"name\":\"Acme live\"}" });
    try std.testing.expectEqual(@as(usize, 0), (try list(arena, io, cache)).len);
}
