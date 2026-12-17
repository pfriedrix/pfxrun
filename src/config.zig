const std = @import("std");
const Io = std.Io;

pub const Stored = struct {
    slots: ?u32 = null,
    slotJobs: ?u32 = null,
    slotWait: ?u32 = null,
    slotsSize: ?f64 = null,
};

pub const Config = struct {
    slots: u32,
    slotJobs: u32,
    slotWait: u32,
    slotsSize: f64,

    pub fn sizeLimit(self: Config) ?u64 {
        if (!(self.slotsSize > 0)) return null;
        const max_gb: f64 = @floatFromInt(std.math.maxInt(u64) >> 30);
        return @intFromFloat(@min(self.slotsSize, max_gb) * (1 << 30));
    }
};

pub const slot_limits = struct {
    pub const slots: [2]u32 = .{ 1, 16 };
    pub const jobs: [2]u32 = .{ 1, 32 };
};

pub const defaults: Config = .{ .slots = 3, .slotJobs = 3, .slotWait = 1800, .slotsSize = 60 };

pub fn path(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    const home = environ.get("HOME") orelse return error.NoHomeDirectory;
    return std.fs.path.join(gpa, &.{ home, ".config", "pfxrun", "config.json" });
}

pub fn loadStored(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
) !Stored {
    const file_path = try path(gpa, environ);
    defer gpa.free(file_path);

    const raw = Io.Dir.cwd().readFileAlloc(io, file_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer gpa.free(raw);

    return std.json.parseFromSliceLeaky(Stored, gpa, raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.InvalidConfig;
}

pub fn load(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
) !Config {
    return resolve(try loadStored(gpa, io, environ));
}

pub fn resolve(stored: Stored) Config {
    return .{
        .slots = std.math.clamp(stored.slots orelse defaults.slots, slot_limits.slots[0], slot_limits.slots[1]),
        .slotJobs = std.math.clamp(stored.slotJobs orelse defaults.slotJobs, slot_limits.jobs[0], slot_limits.jobs[1]),
        .slotWait = stored.slotWait orelse defaults.slotWait,
        .slotsSize = stored.slotsSize orelse defaults.slotsSize,
    };
}

test "with no config file every slot setting takes its default" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    const cfg = try load(arena, std.testing.io, &environ);
    try std.testing.expectEqual(@as(u32, 3), cfg.slots);
    try std.testing.expectEqual(@as(u32, 3), cfg.slotJobs);
    try std.testing.expectEqual(@as(u32, 1800), cfg.slotWait);
    try std.testing.expectEqual(@as(?u64, 60 << 30), cfg.sizeLimit());
}

test "slotsSize caps a repository's slots in gigabytes, a fraction included, and 0 or less turns the cap off" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try tmp.dir.createDirPath(std.testing.io, ".config/pfxrun");

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".config/pfxrun/config.json", .data = "{\"slotsSize\": 40}" });
    try std.testing.expectEqual(@as(?u64, 40 << 30), (try load(arena, std.testing.io, &environ)).sizeLimit());
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".config/pfxrun/config.json", .data = "{\"slotsSize\": 0.5}" });
    try std.testing.expectEqual(@as(?u64, 512 << 20), (try load(arena, std.testing.io, &environ)).sizeLimit());
    for ([_][]const u8{ "{\"slotsSize\": 0}", "{\"slotsSize\": -3}" }) |body| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".config/pfxrun/config.json", .data = body });
        if ((try load(arena, std.testing.io, &environ)).sizeLimit()) |limit| {
            std.debug.print("{s} left a cap of {d} bytes, so pfxrun keeps removing slots the person asked it to keep\n", .{ body, limit });
            return error.TestUnexpectedResult;
        }
    }
}

test "the config file sets the slot settings, and a count past what a Mac can run is clamped" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", home);
    try tmp.dir.createDirPath(std.testing.io, ".config/pfxrun");

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".config/pfxrun/config.json", .data = "{\"slots\": 5, \"slotJobs\": 0, \"slotWait\": 0, \"other\": true}" });
    const cfg = try load(arena, std.testing.io, &environ);
    try std.testing.expectEqual(@as(u32, 5), cfg.slots);
    try std.testing.expectEqual(@as(u32, 1), cfg.slotJobs);
    try std.testing.expectEqual(@as(u32, 0), cfg.slotWait);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".config/pfxrun/config.json", .data = "{\"slots\": 99, \"slotJobs\": 99}" });
    const capped = try load(arena, std.testing.io, &environ);
    if (capped.slots != 16 or capped.slotJobs != 32) {
        std.debug.print("slots {d} and slotJobs {d} went past 16 and 32: that many builds at once starve the Mac\n", .{ capped.slots, capped.slotJobs });
        return error.TestUnexpectedResult;
    }

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".config/pfxrun/config.json", .data = "{not json" });
    try std.testing.expectError(error.InvalidConfig, load(arena, std.testing.io, &environ));
}
