const std = @import("std");
const Io = std.Io;
const app_mod = @import("../app.zig");
const refusal = @import("../refusal.zig");

pub const Action = enum { install, remove };

pub const Opts = struct {
    action: Action = .install,
    dir: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    json: bool = false,
};

pub const script =
    \\#!/bin/sh
    \\exec pfxrun xcodebuild "$@"
    \\
;

pub const Outcome = enum { installed, present, removed, absent };

pub const Result = struct {
    dir: []const u8,
    path: []const u8,
    outcome: Outcome,
};

const Found = enum { missing, ours, other };

pub fn run(base: app_mod.App, opts: Opts) !void {
    var app = base;
    app.ui.divert = opts.json;
    const mode: refusal.Mode = if (opts.json) .json else .human;

    const dir = try folder(app, opts);
    const path = try std.fs.path.join(app.gpa, &.{ dir, "xcodebuild" });
    const outcome: Outcome = switch (opts.action) {
        .install => switch (look(app, path)) {
            .other => return refusal.refuse(app, mode, "target_exists", "{s} is not the shim pfxrun writes, and pfxrun leaves it alone. Remove it yourself, or pass another --dir.", .{path}, null),
            .ours => blk: {
                try Io.Dir.cwd().setFilePermissions(app.io, path, .fromMode(0o755), .{});
                break :blk .present;
            },
            .missing => blk: {
                try Io.Dir.cwd().createDirPath(app.io, dir);
                try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = script });
                try Io.Dir.cwd().setFilePermissions(app.io, path, .fromMode(0o755), .{});
                break :blk .installed;
            },
        },
        .remove => switch (look(app, path)) {
            .other => return refusal.refuse(app, mode, "target_not_found", "{s} is not the shim pfxrun writes, and pfxrun leaves it alone.", .{path}, null),
            .missing => .absent,
            .ours => blk: {
                try Io.Dir.cwd().deleteFile(app.io, path);
                break :blk .removed;
            },
        },
    };

    const result: Result = .{ .dir = dir, .path = path, .outcome = outcome };
    if (opts.json) {
        const body = try std.json.Stringify.valueAlloc(app.gpa, result, .{ .whitespace = .indent_2 });
        app.ui.payload("{s}\n", .{body});
        app.ui.flush();
        return;
    }
    say(app, result);
}

fn folder(app: app_mod.App, opts: Opts) ![]const u8 {
    if (opts.dir) |raw| {
        if (std.fs.path.isAbsolute(raw)) return std.fs.path.resolvePosix(app.gpa, &.{raw});
        const here = try Io.Dir.cwd().realPathFileAlloc(app.io, opts.cwd orelse ".", app.gpa);
        return std.fs.path.resolvePosix(app.gpa, &.{ here, raw });
    }
    const home = app.environ.get("HOME") orelse return error.NoHomeDirectory;
    return std.fs.path.join(app.gpa, &.{ home, ".local", "share", "pfxrun", "shim" });
}

fn look(app: app_mod.App, path: []const u8) Found {
    const data = Io.Dir.cwd().readFileAlloc(app.io, path, app.gpa, .limited(64 << 10)) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        else => .other,
    };
    return if (std.mem.eql(u8, data, script)) .ours else .other;
}

fn say(app: app_mod.App, result: Result) void {
    switch (result.outcome) {
        .installed => app.ui.success("Wrote the xcodebuild shim to {s}", .{result.path}),
        .present => app.ui.info("The xcodebuild shim is already in {s}", .{result.dir}),
        .removed => app.ui.success("Removed the xcodebuild shim from {s}", .{result.dir}),
        .absent => app.ui.info("There is no xcodebuild shim in {s}; nothing to remove.", .{result.dir}),
    }
    if (result.outcome == .installed or result.outcome == .present) {
        app.ui.info("A tool builds through pfxrun only where this folder comes first on its PATH. In a shell:", .{});
        app.ui.info("  export PATH=\"{s}:$PATH\"", .{result.dir});
        app.ui.hint("Or set it in one tool's own environment only. pfxrun changes no PATH and no shell file.", .{});
    }
}

const Bench = struct {
    arena: std.mem.Allocator,
    io: Io,
    base: []const u8,
    environ: std.process.Environ.Map,
    out_buf: [16 * 1024]u8 = undefined,
    err_buf: [16 * 1024]u8 = undefined,
    out: Io.Writer = undefined,
    err: Io.Writer = undefined,

    fn init(self: *Bench, arena: std.mem.Allocator, io: Io, base: []const u8) !void {
        self.* = .{ .arena = arena, .io = io, .base = base, .environ = .init(arena) };
        try self.environ.put("HOME", try std.fs.path.join(arena, &.{ base, "home" }));
    }

    fn run(self: *Bench, opts: Opts) !Result {
        self.out = .fixed(&self.out_buf);
        self.err = .fixed(&self.err_buf);
        var json = opts;
        json.json = true;
        if (json.cwd == null) json.cwd = self.base;
        try @import("shim.zig").run(.{
            .gpa = self.arena,
            .io = self.io,
            .environ = &self.environ,
            .ui = .{ .io = self.io, .out = &self.out, .err = &self.err },
        }, json);
        return (try std.json.parseFromSliceLeaky(Result, self.arena, self.out.buffered(), .{}));
    }

    fn read(self: *Bench, path: []const u8) ?[]u8 {
        return Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(1 << 20)) catch null;
    }
};

test "install writes the exact script as an executable file, and a second install finds it in place" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    const first = try b.run(.{ .action = .install, .dir = "tools/shim" });
    const dir = try std.fs.path.join(arena, &.{ b.base, "tools", "shim" });
    try std.testing.expectEqual(Outcome.installed, first.outcome);
    try std.testing.expectEqualStrings(dir, first.dir);
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ dir, "xcodebuild" }), first.path);
    try std.testing.expectEqualStrings("#!/bin/sh\nexec pfxrun xcodebuild \"$@\"\n", b.read(first.path) orelse "");
    const stat = try Io.Dir.cwd().statFile(b.io, first.path, .{});
    if (stat.permissions.toMode() & 0o111 != 0o111) {
        std.debug.print("the shim is not executable (mode {o}), so a tool that finds it on PATH fails with permission denied\n", .{stat.permissions.toMode()});
        return error.TestUnexpectedResult;
    }

    const again = try b.run(.{ .action = .install, .dir = dir });
    try std.testing.expectEqual(Outcome.present, again.outcome);
    try std.testing.expectEqualStrings(script, b.read(first.path) orelse "");
}

test "without --dir the shim goes into the folder under HOME" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    const installed = try b.run(.{ .action = .install });
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ b.base, "home", ".local", "share", "pfxrun", "shim", "xcodebuild" }), installed.path);
    try std.testing.expectEqualStrings(script, b.read(installed.path) orelse "");
}

test "remove deletes the script pfxrun wrote, finds nothing the second time, and never touches a file it did not write" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    const dir = try std.fs.path.join(arena, &.{ b.base, "shim" });
    const path = try std.fs.path.join(arena, &.{ dir, "xcodebuild" });

    _ = try b.run(.{ .action = .install, .dir = dir });
    try std.testing.expectEqual(Outcome.removed, (try b.run(.{ .action = .remove, .dir = dir })).outcome);
    try std.testing.expect(b.read(path) == null);
    try std.testing.expectEqual(Outcome.absent, (try b.run(.{ .action = .remove, .dir = dir })).outcome);

    const own = "#!/bin/sh\nexec /opt/tools/xcodebuild-wrapper \"$@\"\n";
    try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = path, .data = own });
    try std.testing.expectError(error.Failed, b.run(.{ .action = .remove, .dir = dir }));
    if (!std.mem.eql(u8, b.read(path) orelse "", own)) {
        std.debug.print("pfxrun shim remove deleted an xcodebuild script it did not write\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "\"code\": \"target_not_found\"") != null);

    try std.testing.expectError(error.Failed, b.run(.{ .action = .install, .dir = dir }));
    try std.testing.expectEqualStrings(own, b.read(path) orelse "");
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "\"code\": \"target_exists\"") != null);
}
