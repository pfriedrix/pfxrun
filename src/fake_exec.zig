const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const exec = @import("exec.zig");

pub const Call = struct {
    argv: []const []const u8,
    cwd: ?[]const u8,
    environ: ?std.process.Environ.Map,
    stdio: std.meta.Tag(exec.Stdio),

    pub fn tool(self: Call) []const u8 {
        return std.fs.path.basename(self.argv[0]);
    }

    pub fn env(self: Call, key: []const u8) ?[]const u8 {
        const map = self.environ orelse return null;
        return map.get(key);
    }
};

pub const Manifest = struct {
    dir: []const u8,
    json: []const u8,
    status: u8 = 0,
};

pub const Fake = struct {
    arena: Allocator,
    io: Io,
    calls: std.ArrayList(Call) = .empty,
    status: u8 = 0,
    out: []const u8 = "",
    err: []const u8 = "",
    build: []const u8 = "built",
    no_products: bool = false,
    devices: []const u8 = "{\"devices\":{}}",
    sims: ?[]const u8 = null,
    refused: std.ArrayList([]const u8) = .empty,
    manifests: std.ArrayList(Manifest) = .empty,
    swift_version: []const u8 = "Apple Swift version 6.0 (fake)\n",

    pub fn init(arena: Allocator, io: Io) Fake {
        return .{ .arena = arena, .io = io };
    }

    pub fn launcher(self: *Fake) exec.Launcher {
        return .{ .context = self, .run = answer };
    }

    pub fn clear(self: *Fake) void {
        self.calls.clearRetainingCapacity();
    }

    pub fn manifest(self: *Fake, m: Manifest) !void {
        try self.manifests.append(self.arena, m);
    }

    pub fn refuse(self: *Fake, udid: []const u8) !void {
        try self.refused.append(self.arena, udid);
    }

    pub fn of(self: *Fake, tool: []const u8) []const Call {
        var out: std.ArrayList(Call) = .empty;
        for (self.calls.items) |c| {
            if (std.mem.eql(u8, c.tool(), tool)) out.append(self.arena, c) catch return &.{};
        }
        return out.items;
    }

    pub fn last(self: *Fake, tool: []const u8) ?Call {
        const all = self.of(tool);
        return if (all.len == 0) null else all[all.len - 1];
    }

    pub fn log(self: *Fake, tool: []const u8) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.of(tool)) |c| {
            out.appendSlice(self.arena, std.mem.join(self.arena, " ", c.argv[1..]) catch return "") catch return "";
            out.append(self.arena, '\n') catch return "";
        }
        return out.items;
    }

    fn answer(context: *anyopaque, gpa: Allocator, l: exec.Launch) exec.Error!exec.Output {
        const self: *Fake = @ptrCast(@alignCast(context));
        return self.reply(gpa, l) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => {
                std.log.err("the fake could not answer {s}: {s}", .{ l.argv[0], @errorName(err) });
                return error.SpawnFailed;
            },
        };
    }

    fn reply(self: *Fake, gpa: Allocator, l: exec.Launch) !exec.Output {
        const call: Call = .{
            .argv = try self.copyAll(l.argv),
            .cwd = if (l.cwd) |cwd| try self.arena.dupe(u8, cwd) else null,
            .environ = if (l.environ) |map| try map.clone(self.arena) else null,
            .stdio = l.stdio,
        };
        try self.calls.append(self.arena, call);
        const tool = call.tool();
        if (std.mem.eql(u8, tool, "xcrun")) return self.xcrun(gpa, l, call.argv[1..]);
        if (std.mem.eql(u8, tool, "du")) return self.du(gpa, l, call.argv[1..]);
        if (std.mem.eql(u8, tool, "swift")) if (try self.swift(gpa, l, call.argv[1..])) |out| return out;
        const cwd = call.cwd orelse ".";
        if (std.mem.eql(u8, tool, "xcodebuild")) try self.products(cwd, call.argv[1..]);
        return self.done(gpa, l, self.status, try std.mem.replaceOwned(u8, self.arena, self.out, "{cwd}", cwd), try std.mem.replaceOwned(u8, self.arena, self.err, "{cwd}", cwd));
    }

    fn copyAll(self: *Fake, argv: []const []const u8) ![]const []const u8 {
        const out = try self.arena.alloc([]const u8, argv.len);
        for (argv, 0..) |word, i| out[i] = try self.arena.dupe(u8, word);
        return out;
    }

    fn done(self: *Fake, gpa: Allocator, l: exec.Launch, code: u8, out: []const u8, err: []const u8) !exec.Output {
        _ = self;
        switch (l.stdio) {
            .stream => |sink| {
                if (out.len > 0) sink.emit(0, out);
                if (err.len > 0) sink.emit(1, err);
            },
            .capture => {
                const stdout = try gpa.dupe(u8, out);
                errdefer gpa.free(stdout);
                return .{ .stdout = stdout, .stderr = try gpa.dupe(u8, err), .code = code };
            },
            .inherit, .forward, .detached => {},
        }
        return .{ .stdout = &.{}, .stderr = &.{}, .code = code };
    }

    fn products(self: *Fake, cwd: []const u8, args: []const []const u8) !void {
        if (self.no_products) return;
        const dd = for (args, 0..) |word, i| {
            if (std.mem.eql(u8, word, "-derivedDataPath") and i + 1 < args.len) break args[i + 1];
        } else return;
        const app = try std.fs.path.resolvePosix(self.arena, &.{ cwd, dd, "Build/Products/Debug-iphonesimulator/App.app" });
        try Io.Dir.cwd().createDirPath(self.io, app);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = try std.fs.path.join(self.arena, &.{ app, "Info.plist" }), .data = self.build });
    }

    fn xcrun(self: *Fake, gpa: Allocator, l: exec.Launch, args: []const []const u8) !exec.Output {
        if (args.len >= 2 and std.mem.eql(u8, args[0], "simctl")) {
            if (std.mem.eql(u8, args[1], "list")) return self.done(gpa, l, 0, self.devices, "");
            if (std.mem.eql(u8, args[1], "shutdown") and args.len == 3) return self.done(gpa, l, 0, "", "");
            if (std.mem.eql(u8, args[1], "delete") and args.len == 3) {
                for (self.refused.items) |udid| if (std.mem.eql(u8, udid, args[2])) {
                    return self.done(gpa, l, 1, "",
                        \\An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):
                        \\Unable to delete a device in the current state: Booted.
                        \\
                    );
                };
                if (self.sims) |dir| try Io.Dir.cwd().deleteTree(self.io, try std.fs.path.join(self.arena, &.{ dir, args[2] }));
                return self.done(gpa, l, 0, "", "");
            }
        }
        std.log.err("the fake xcrun has no model of `xcrun {s}`", .{try std.mem.join(self.arena, " ", args)});
        return self.done(gpa, l, 1, "", "");
    }

    fn swift(self: *Fake, gpa: Allocator, l: exec.Launch, args: []const []const u8) !?exec.Output {
        if (args.len == 1 and std.mem.eql(u8, args[0], "--version")) return try self.done(gpa, l, 0, self.swift_version, "");
        const dumps = for (args) |word| {
            if (std.mem.eql(u8, word, "dump-package")) break true;
        } else false;
        if (!dumps) return null;
        const dir = for (args, 0..) |word, i| {
            if (std.mem.eql(u8, word, "--package-path") and i + 1 < args.len) break args[i + 1];
        } else l.cwd orelse ".";
        for (self.manifests.items) |m| if (std.mem.eql(u8, m.dir, dir)) {
            if (m.status != 0) return try self.done(gpa, l, m.status, "", "error: Invalid manifest\n");
            return try self.done(gpa, l, 0, m.json, "");
        };
        std.log.err("the fake swift has no manifest for {s}", .{dir});
        return try self.done(gpa, l, 1, "", "");
    }

    fn du(self: *Fake, gpa: Allocator, l: exec.Launch, args: []const []const u8) !exec.Output {
        if (args.len == 0 or !std.mem.eql(u8, args[0], "-sk")) {
            std.log.err("the fake du has no model of `du {s}`", .{try std.mem.join(self.arena, " ", args)});
            return self.done(gpa, l, 1, "", "");
        }
        var out: std.ArrayList(u8) = .empty;
        for (args[1..]) |path| {
            const bytes = self.size(path) catch continue;
            try out.print(self.arena, "{d}\t{s}\n", .{ (bytes + 1023) / 1024, path });
        }
        return self.done(gpa, l, 0, out.items, "");
    }

    fn size(self: *Fake, path: []const u8) !u64 {
        var dir = try Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
        defer dir.close(self.io);
        var walker = try dir.walk(self.arena);
        defer walker.deinit();
        var sum: u64 = 0;
        while (try walker.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            sum += (try entry.dir.statFile(self.io, entry.basename, .{})).size;
        }
        return sum;
    }
};

test "the fake answers a launch the way the tool would, and logs it with its folder and environment" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    var fake: Fake = .init(arena, std.testing.io);
    fake.status = 2;
    fake.out = "{cwd}/a.swift:1:1: error: x\n";
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("KEEP", "1");

    const ran = try exec.launch(fake.launcher(), std.testing.allocator, std.testing.io, .{ .argv = &.{ "swift", "build" }, .cwd = base, .environ = &environ });
    defer ran.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 2), ran.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}/a.swift:1:1: error: x\n", .{base}), ran.stdout);
    try std.testing.expectEqualStrings("build\n", fake.log("swift"));
    try std.testing.expectEqualStrings("1", fake.last("swift").?.env("KEEP").?);

    try tmp.dir.createDirPath(std.testing.io, "big/inner");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big/inner/blob", .data = &@as([3000]u8, @splat('x')) });
    const big = try std.fs.path.join(arena, &.{ base, "big" });
    const sized = try exec.launch(fake.launcher(), std.testing.allocator, std.testing.io, .{ .argv = &.{ "du", "-sk", big, "/nonexistent/folder" } });
    defer sized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "3\t{s}\n", .{big}), sized.stdout);
}
