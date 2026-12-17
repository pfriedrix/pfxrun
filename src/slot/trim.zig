const std = @import("std");
const Io = std.Io;
const home = @import("home.zig");
const lock = @import("lock.zig");

pub const every_seconds: i64 = 3600;

pub const Measured = struct {
    n: u32,
    bytes: u64,
    used_at: ?i64,
    busy: bool,
};

fn lastUse(s: Measured) i64 {
    return s.used_at orelse std.math.minInt(i64);
}

fn olderFirst(_: void, a: Measured, b: Measured) bool {
    return lastUse(a) < lastUse(b);
}

pub fn pick(gpa: std.mem.Allocator, slots: []const Measured, total: u64, limit: u64) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    if (total <= limit or slots.len == 0) return out.toOwnedSlice(gpa);
    var newest: usize = 0;
    for (slots, 0..) |s, i| if (lastUse(s) > lastUse(slots[newest])) {
        newest = i;
    };
    var free: std.ArrayList(Measured) = .empty;
    defer free.deinit(gpa);
    for (slots, 0..) |s, i| if (!s.busy and i != newest) try free.append(gpa, s);
    std.mem.sort(Measured, free.items, {}, olderFirst);
    var left = total;
    for (free.items) |s| {
        if (left <= limit) break;
        try out.append(gpa, s.n);
        left -|= s.bytes;
    }
    return out.toOwnedSlice(gpa);
}

pub fn marker(gpa: std.mem.Allocator, repo_dir: []const u8) ![]const u8 {
    return std.fs.path.join(gpa, &.{ repo_dir, "trim.lock" });
}

pub fn due(io: Io, marker_path: []const u8, now: i64) bool {
    const st = Io.Dir.cwd().statFile(io, marker_path, .{}) catch return true;
    const at: i64 = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_s));
    return now - at >= every_seconds;
}

pub const Evicted = enum { removed, busy, failed };

pub fn evict(gpa: std.mem.Allocator, io: Io, repo: home.Repo, n: u32, now: i64, dry_run: bool) !Evicted {
    const slot = try repo.slot(gpa, n);
    const held = try lock.tryTake(gpa, io, slot.lock, .{
        .pid = std.c.getpid(),
        .worktree = "",
        .label = "removing this slot",
        .since = now,
    }) orelse return .busy;
    defer held.release(io);
    if (dry_run) return .removed;
    const grave = try std.fmt.allocPrint(gpa, "{s}/.removed-{d}-{d}", .{ repo.dir, n, now });
    Io.Dir.renameAbsolute(slot.dir, grave, io) catch return .failed;
    Io.Dir.cwd().deleteTree(io, grave) catch {};
    return .removed;
}

const gb: u64 = 1 << 30;

fn expectPicked(want: []const u32, slots: []const Measured, total: u64, limit: u64, why: []const u8) !void {
    const got = try pick(std.testing.allocator, slots, total, limit);
    defer std.testing.allocator.free(got);
    if (!std.mem.eql(u32, want, got)) {
        std.debug.print("picked {any} instead of {any}: {s}\n", .{ got, want, why });
        return error.TestUnexpectedResult;
    }
}

test "past the limit, the slots used longest ago go first, and only until the rest fits" {
    const slots = [_]Measured{
        .{ .n = 1, .bytes = 30 * gb, .used_at = 300, .busy = false },
        .{ .n = 2, .bytes = 20 * gb, .used_at = 100, .busy = false },
        .{ .n = 3, .bytes = 25 * gb, .used_at = 200, .busy = false },
    };
    try expectPicked(&.{2}, &slots, 82 * gb, 65 * gb, "removing slot 2 alone brings 82 GB under 65 GB, and every further slot removed makes one more build cold");
    try expectPicked(&.{ 2, 3 }, &slots, 82 * gb, 40 * gb, "slot 2 alone leaves 62 GB, so slot 3, the next oldest, goes too");
    try expectPicked(&.{}, &slots, 60 * gb, 60 * gb, "slots that fit the limit exactly are under it");
}

test "a busy slot and the slot used last are never picked, even when the rest cannot fit the limit without them" {
    const slots = [_]Measured{
        .{ .n = 1, .bytes = 30 * gb, .used_at = 300, .busy = false },
        .{ .n = 2, .bytes = 20 * gb, .used_at = 100, .busy = true },
        .{ .n = 3, .bytes = 25 * gb, .used_at = null, .busy = false },
    };
    try expectPicked(&.{3}, &slots, 82 * gb, 1 * gb, "slot 2 is building and slot 1 was used last: removing slot 1 makes the next build cold on a slot that just got warm");
    try expectPicked(&.{}, &.{.{ .n = 1, .bytes = 90 * gb, .used_at = 5, .busy = false }}, 90 * gb, 1 * gb, "a lone slot above the limit stays, or every build in the repository starts cold");
}

test "a trim is due when none ran in the last hour, by the marker's time" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const path = try marker(gpa, dir);
    defer gpa.free(path);

    const now: i64 = @intCast(@divTrunc(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
    try std.testing.expect(due(io, path, now));
    try tmp.dir.writeFile(io, .{ .sub_path = "trim.lock", .data = "" });
    if (due(io, path, now)) {
        std.debug.print("a trim that just ran is due again, so every build starts another scan of the slots that takes a minute\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(due(io, path, now + every_seconds + 1));
}

test "evicting a slot removes its folder, but a slot a build holds stays, and a dry run removes nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo: home.Repo = .{ .dir = try tmp.dir.realPathFileAlloc(io, ".", arena), .main = "/w/app" };
    for ([_][]const u8{ "1/src/a.swift", "2/src/a.swift" }) |rel| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(rel).?);
        try tmp.dir.writeFile(io, .{ .sub_path = rel, .data = "x" });
    }
    const two = try repo.slot(arena, 2);
    const holder = (try lock.tryTake(arena, io, two.lock, .{ .pid = 1, .worktree = "/w/app", .label = "swift build", .since = 0 })).?;
    defer holder.release(io);

    try std.testing.expectEqual(Evicted.removed, try evict(arena, io, repo, 1, 10, true));
    try std.testing.expect((try tmp.dir.statFile(io, "1/src/a.swift", .{})).kind == .file);
    try std.testing.expectEqual(Evicted.removed, try evict(arena, io, repo, 1, 10, false));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "1", .{}));
    if (try evict(arena, io, repo, 2, 10, false) != .busy) {
        std.debug.print("a slot a build holds was removed under it, and that build fails halfway\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect((try tmp.dir.statFile(io, "2/src/a.swift", .{})).kind == .file);
}
