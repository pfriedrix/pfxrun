const std = @import("std");
const Io = std.Io;
const app_mod = @import("../app.zig");
const disk = @import("../disk.zig");
const exec = @import("../exec.zig");
const git = @import("../git.zig");
const refusal = @import("../refusal.zig");
const build = @import("build.zig");
const args_mod = @import("../slot/args.zig");
const env = @import("../slot/env.zig");
const home = @import("../slot/home.zig");
const lock = @import("../slot/lock.zig");
const sync = @import("../slot/sync.zig");
const derived = @import("../xcode/derived.zig");
const packages = @import("../xcode/packages.zig");
const plist = @import("../xcode/plist.zig");
const settings = @import("../xcode/settings.zig");

pub const Opts = struct {
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    xcodebuild: []const u8 = "/usr/bin/xcodebuild",
};

const before_start = [_]u8{
    build.code.usage,
    build.code.not_a_repository,
    build.code.tool_missing,
    build.code.slots_busy,
    build.code.sync_failed,
};

const Products = union(enum) {
    none,
    caller: []const u8,
    xcode: packages.Place,
    unknown: []const u8,

    fn dir(self: Products) ?[]const u8 {
        return switch (self) {
            .caller => |at| at,
            .xcode => |place| place.folder,
            .none, .unknown => null,
        };
    }
};

pub fn run(base: app_mod.App, opts: Opts) u8 {
    var app = base;
    app.ui.divert = true;
    var words: std.ArrayList([]const u8) = .empty;
    words.append(app.gpa, opts.xcodebuild) catch return build.code.tool_missing;
    words.appendSlice(app.gpa, opts.args) catch return build.code.tool_missing;
    const argv = words.items;

    if (args_mod.needsNoProject(argv)) return direct(app, opts, argv);
    if (app.environ.get("PFXRUN_SLOT_DERIVED_DATA") != null) {
        if (!args_mod.takesDerivedDataPath(argv)) return direct(app, opts, argv);
        return inSlot(app, opts, argv, .{ .argv = argv, .cwd = opts.cwd }, null);
    }
    if (args_mod.onlyAsks(argv) or args_mod.cleans(argv)) return direct(app, opts, argv);

    const cwd = Io.Dir.cwd().realPathFileAlloc(app.io, opts.cwd orelse ".", app.gpa) catch return direct(app, opts, argv);
    var git_env = env.forGit(app.gpa, app.environ) catch return direct(app, opts, argv);
    if (git.toplevel(app.gpa, app.io, cwd, &git_env) == null) return direct(app, opts, argv);
    if (!args_mod.takesDerivedDataPath(argv)) {
        return fallBack(app, opts, argv, "without -scheme, xcodebuild builds targets into the project's own build folder and takes no -derivedDataPath.");
    }

    const call = args_mod.withoutDerivedDataPath(app.gpa, argv) catch return direct(app, opts, argv);
    const products = destination(app, cwd, call) catch return direct(app, opts, argv);
    switch (products) {
        .unknown => |why| return fallBack(app, opts, argv, why),
        else => {},
    }
    const xcode: ?packages.Place = switch (products) {
        .xcode => |place| place,
        else => null,
    };
    return inSlot(app, opts, argv, .{ .argv = call.argv, .cwd = cwd, .products = products.dir() }, xcode);
}

fn destination(app: app_mod.App, cwd: []const u8, call: args_mod.Stripped) !Products {
    if (!args_mod.leavesProducts(call.argv)) return .none;
    if (call.derived_data) |dd| return .{ .caller = try std.fs.path.resolvePosix(app.gpa, &.{ cwd, dd }) };
    const workspace = (try workspaceIn(app, cwd, call.argv)) orelse return .{
        .unknown = try std.fmt.allocPrint(app.gpa, "there is no -project or -workspace, nor a single .xcodeproj in {s}, to tell which folder Xcode keeps the products in.", .{cwd}),
    };
    const root = derived.root(app.gpa, app.io, app.environ) catch |err| switch (err) {
        error.NoHomeDirectory => return .{ .unknown = "HOME is not set." },
        else => |e| return e,
    };
    const location = try settings.derivedData(app.gpa, app.io, workspace, settings.user(app.environ));
    return .{ .xcode = try packages.place(app.gpa, root, workspace, location) };
}

fn workspaceIn(app: app_mod.App, cwd: []const u8, argv: []const []const u8) !?[]const u8 {
    if (args_mod.workspaceArg(argv)) |named| return try std.fs.path.resolvePosix(app.gpa, &.{ cwd, named });
    var dir = Io.Dir.cwd().openDir(app.io, cwd, .{ .iterate = true }) catch return null;
    defer dir.close(app.io);
    const stem = args_mod.soleProjectIn(app.gpa, app.io, dir) orelse return null;
    return try std.fs.path.join(app.gpa, &.{ cwd, try std.fmt.allocPrint(app.gpa, "{s}.xcodeproj", .{stem}) });
}

fn inSlot(app: app_mod.App, opts: Opts, argv: []const []const u8, call: build.Opts, xcode: ?packages.Place) u8 {
    var refused: Io.Writer.Allocating = .init(app.gpa);
    var inner = app;
    inner.ui.failure = &refused.writer;
    const status = build.run(inner, call);
    const reason = std.mem.trim(u8, refused.written(), " \t\r\n");
    if (reason.len > 0 and std.mem.indexOfScalar(u8, &before_start, status) != null) return fallBack(app, opts, argv, reason);
    if (reason.len > 0) app.ui.fail("{s}", .{reason});
    if (xcode) |place| claim(app, place);
    return status;
}

fn fallBack(app: app_mod.App, opts: Opts, argv: []const []const u8, reason: []const u8) u8 {
    app.ui.info("pfxrun: running xcodebuild directly, without a slot: {s}", .{reason});
    return direct(app, opts, argv);
}

fn direct(app: app_mod.App, opts: Opts, argv: []const []const u8) u8 {
    app.ui.flush();
    return exec.foreground(app.io, argv, opts.cwd, app.environ) catch {
        refusal.refuse(app, .human, "tool_missing", "Could not start {s}.", .{argv[0]}, null) catch {};
        return build.code.tool_missing;
    };
}

fn claim(app: app_mod.App, place: packages.Place) void {
    if (!disk.isDirectory(app.io, place.folder)) return;
    const file = std.fs.path.join(app.gpa, &.{ place.folder, "info.plist" }) catch return;
    if (Io.Dir.cwd().statFile(app.io, file, .{ .follow_symlinks = false })) |_| return else |_| {}
    const body = plist.document(app.gpa, "WorkspacePath", place.workspace_ref) catch return;
    Io.Dir.cwd().writeFile(app.io, .{ .sub_path = file, .data = body }) catch {};
}

const Bench = struct {
    arena: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    top: []const u8,
    tool: []const u8 = "",
    environ: std.process.Environ.Map,
    out_buf: [64 * 1024]u8 = undefined,
    err_buf: [64 * 1024]u8 = undefined,
    out: Io.Writer = undefined,
    err: Io.Writer = undefined,

    fn init(self: *Bench, arena: std.mem.Allocator, io: Io, dir: []const u8) !void {
        self.* = .{ .arena = arena, .io = io, .dir = dir, .top = try std.fs.path.join(arena, &.{ dir, "repo" }), .environ = .init(arena) };
        try self.environ.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");
        try self.environ.put("HOME", dir);
        try self.environ.put("USER", "me");
        try self.environ.put("PFXRUN_SLOTS", try self.at("slots"));
        try self.environ.put("PFXRUN_DERIVED_DATA", try self.at("dd"));
        try self.environ.put("GIT_CEILING_DIRECTORIES", dir);
        try self.file("Acme.xcodeproj/project.pbxproj", "// Acme\n");
        try self.file("App/x.txt", "x\n");
        try sync.runGitForTest(arena, io, self.top, &.{ "init", "-q", "-b", "main" });
        try sync.runGitForTest(arena, io, self.top, &.{ "add", "-A" });
        try sync.runGitForTest(arena, io, self.top, &.{ "commit", "-q", "-m", "first" });

        const bin = try self.at("bin");
        try Io.Dir.cwd().createDirPath(io, bin);
        self.tool = try std.fs.path.join(arena, &.{ bin, "xcodebuild" });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = self.tool, .data = try std.fmt.allocPrint(arena,
            \\#!/bin/sh
            \\printf 'cwd=%s\n' "$(pwd -P)" >> '{s}'
            \\printf 'argv=%s\n' "$*" >> '{s}'
            \\dd=""
            \\while [ $# -gt 0 ]; do
            \\  if [ "$1" = "-derivedDataPath" ]; then dd="$2"; shift; fi
            \\  shift
            \\done
            \\if [ -n "$dd" ] && [ -z "$FAKE_NO_PRODUCTS" ]; then
            \\  mkdir -p "$dd/Build/Products/Debug-iphonesimulator/App.app"
            \\  printf '%s' "${{FAKE_BUILD:-built}}" > "$dd/Build/Products/Debug-iphonesimulator/App.app/Info.plist"
            \\fi
            \\exit "${{FAKE_STATUS:-0}}"
            \\
        , .{ try self.at("calls.log"), try self.at("calls.log") }) });
        try Io.Dir.cwd().setFilePermissions(io, self.tool, .fromMode(0o755), .{});
    }

    fn at(self: *Bench, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.dir, sub });
    }

    fn file(self: *Bench, rel: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(self.arena, &.{ self.top, rel });
        try Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(path).?);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = data });
    }

    fn run(self: *Bench, cwd: []const u8, args: []const []const u8) u8 {
        Io.Dir.cwd().deleteFile(self.io, self.at("calls.log") catch unreachable) catch {};
        self.out = .fixed(&self.out_buf);
        self.err = .fixed(&self.err_buf);
        const app: app_mod.App = .{
            .gpa = self.arena,
            .io = self.io,
            .environ = &self.environ,
            .ui = .{ .io = self.io, .out = &self.out, .err = &self.err },
        };
        return @import("xcodebuild.zig").run(app, .{ .args = args, .cwd = cwd, .xcodebuild = self.tool });
    }

    fn calls(self: *Bench) []const u8 {
        const path = self.at("calls.log") catch return "";
        return Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(1 << 20)) catch "";
    }

    fn read(self: *Bench, path: []const u8) ?[]u8 {
        return Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(1 << 20)) catch null;
    }

    fn xcodeFolder(self: *Bench) ![]const u8 {
        const workspace = try std.fs.path.join(self.arena, &.{ self.top, "Acme.xcodeproj" });
        return std.fs.path.join(self.arena, &.{ try self.at("dd"), try packages.folderName(self.arena, workspace) });
    }

    fn slotsMade(self: *Bench) bool {
        return disk.presence(self.io, self.environ.get("PFXRUN_SLOTS").?) == .present;
    }

    fn slotDerivedData(self: *Bench) ![]const u8 {
        return std.fmt.allocPrint(self.arena, "-derivedDataPath {s}/", .{self.environ.get("PFXRUN_SLOTS").?});
    }
};

const app_plist = "Build/Products/Debug-iphonesimulator/App.app/Info.plist";

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn productIn(b: *Bench, folder: []const u8) ?[]u8 {
    return b.read(std.fs.path.join(b.arena, &.{ folder, app_plist }) catch return null);
}

test "outside a git repository xcodebuild runs directly, in the caller's folder, with the caller's arguments and exit code" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    const plain = try b.at("plain");
    try Io.Dir.cwd().createDirPath(b.io, try std.fs.path.join(arena, &.{ plain, "Acme.xcodeproj" }));
    try b.environ.put("FAKE_STATUS", "3");

    try std.testing.expectEqual(@as(u8, 3), b.run(plain, &.{ "-scheme", "App", "build" }));
    try std.testing.expect(contains(b.calls(), try std.fmt.allocPrint(arena, "cwd={s}\n", .{plain})));
    try std.testing.expect(contains(b.calls(), "argv=-scheme App build\n"));
    if (b.slotsMade() or contains(b.err.buffered(), "pfxrun:")) {
        std.debug.print("a build outside any repository went near the slots or said so, though it can only ever run directly: {s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }
}

test "calls that only ask, need no project or clean run xcodebuild directly and take no slot" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    const calls = [_][]const []const u8{
        &.{"-version"},
        &.{ "-project", "Acme.xcodeproj", "-scheme", "App", "-showBuildSettings", "-json" },
        &.{"-list"},
        &.{ "-scheme", "App", "-showdestinations" },
        &.{"-resolvePackageDependencies"},
        &.{ "-scheme", "App", "clean", "build" },
    };
    for (calls) |args| {
        try std.testing.expectEqual(@as(u8, 0), b.run(b.top, args));
        const wanted = try std.fmt.allocPrint(arena, "cwd={s}\nargv={s}\n", .{ b.top, try std.mem.join(arena, " ", args) });
        if (!std.mem.eql(u8, b.calls(), wanted)) {
            std.debug.print("xcodebuild {s} did not run as given in the caller's folder:\n{s}\nwanted:\n{s}\n", .{ args[args.len - 1], b.calls(), wanted });
            return error.TestUnexpectedResult;
        }
    }
    if (b.slotsMade()) {
        std.debug.print("a question to xcodebuild took a slot, so -showBuildSettings answers with the slot's folders instead of the ones Xcode uses for the worktree\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "a build runs in a slot and its products land in the folder Xcode keeps for the worktree's project" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    const status = b.run(b.top, &.{ "-scheme", "App", "build" });
    if (status != 0) {
        std.debug.print("exit {d}: {s}\n", .{ status, b.err.buffered() });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(contains(b.calls(), try b.slotDerivedData()));
    try std.testing.expect(contains(b.calls(), try std.fmt.allocPrint(arena, "cwd={s}/", .{b.environ.get("PFXRUN_SLOTS").?})));

    const folder = try b.xcodeFolder();
    if (productIn(&b, folder)) |got| try std.testing.expectEqualStrings("built", got) else {
        std.debug.print("the app is not in {s}, where -showBuildSettings sends a tool to find it: {s}\n", .{ folder, b.err.buffered() });
        return error.TestUnexpectedResult;
    }
    const named = derived.readWorkspacePath(arena, b.io, folder) orelse "";
    if (!std.mem.eql(u8, named, try std.fs.path.join(arena, &.{ b.top, "Acme.xcodeproj" }))) {
        std.debug.print("the folder names workspace \"{s}\", so pfxrun forget never finds it when the worktree goes\n", .{named});
        return error.TestUnexpectedResult;
    }

    try b.environ.put("FAKE_BUILD", "two");
    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "-project", "Acme.xcodeproj", "-scheme", "App", "build" }));
    try std.testing.expectEqualStrings("two", productIn(&b, folder) orelse "");
}

test "a caller's own -derivedDataPath is taken off the call, and the products land in that folder instead" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.file(".gitignore", "out/\nbuilt/\n");

    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "-scheme", "App", "-derivedDataPath", "out", "build" }));
    if (std.mem.count(u8, b.calls(), "-derivedDataPath") != 1 or !contains(b.calls(), try b.slotDerivedData())) {
        std.debug.print("the caller's -derivedDataPath reached xcodebuild, so the build ran cold in the caller's folder: {s}\n", .{b.calls()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("built", productIn(&b, try std.fs.path.join(arena, &.{ b.top, "out" })) orelse "");
    try std.testing.expect(disk.presence(b.io, try b.xcodeFolder()) == .missing);

    const app_dir = try std.fs.path.join(arena, &.{ b.top, "App" });
    try std.testing.expectEqual(@as(u8, 0), b.run(app_dir, &.{ "-project", "../Acme.xcodeproj", "-scheme", "App", "-derivedDataPath=../built", "build" }));
    if (productIn(&b, try std.fs.path.join(arena, &.{ b.top, "built" }))) |got| try std.testing.expectEqualStrings("built", got) else {
        std.debug.print("a -derivedDataPath= relative to the caller's folder was read against another one: {s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }
}

test "a failed build clones nothing and exits with the build's own code" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.environ.put("FAKE_STATUS", "65");

    try std.testing.expectEqual(@as(u8, 65), b.run(b.top, &.{ "-scheme", "App", "build" }));
    try std.testing.expect(contains(b.calls(), try b.slotDerivedData()));
    if (disk.presence(b.io, try b.xcodeFolder()) != .missing) {
        std.debug.print("a failed build left a folder in Xcode's DerivedData, where a tool takes its half-made products for the result\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "an archive builds in a slot and succeeds without products to bring back" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.environ.put("FAKE_NO_PRODUCTS", "1");

    const status = b.run(b.top, &.{ "-scheme", "App", "archive", "-archivePath", "/Users/me/Archives/App.xcarchive" });
    if (status != 0) {
        std.debug.print("an archive that succeeded exited {d}, so fastlane reports a failed release build: {s}\n", .{ status, b.err.buffered() });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(contains(b.calls(), try b.slotDerivedData()));
}

test "a call pfxrun would refuse runs xcodebuild directly, with one line saying why" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.environ.put("FAKE_STATUS", "4");

    try std.testing.expectEqual(@as(u8, 4), b.run(b.top, &.{ "-scheme", "App", "-derivedDataPath", "out", "build" }));
    const wanted = try std.fmt.allocPrint(arena, "cwd={s}\nargv=-scheme App -derivedDataPath out build\n", .{b.top});
    if (!std.mem.eql(u8, b.calls(), wanted)) {
        std.debug.print("after the refusal xcodebuild did not run as the caller gave it:\n{s}\n", .{b.calls()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, b.err.buffered(), "pfxrun: running xcodebuild directly, without a slot: git does not ignore"));
    if (contains(b.err.buffered(), "✗")) {
        std.debug.print("the refusal was printed as a failure although the build went ahead: {s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(!b.slotsMade());
}

test "with every slot busy, the build runs directly instead of exiting 110" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    const config_dir = try b.at(".config/pfxrun");
    try Io.Dir.cwd().createDirPath(b.io, config_dir);
    try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = try std.fs.path.join(arena, &.{ config_dir, "config.json" }), .data = "{\"slots\": 1, \"slotWait\": 0}" });

    const repo = try home.repo(arena, b.environ.get("PFXRUN_SLOTS").?, b.top);
    const slot = try repo.slot(arena, 1);
    const held = (try lock.tryTake(arena, b.io, slot.lock, .{ .pid = 4242, .worktree = "/Users/me/src/app.worktrees/other", .label = "xcodebuild -scheme App build", .since = 0 })).?;
    defer held.release(b.io);

    const status = b.run(b.top, &.{ "-scheme", "App", "build" });
    if (status != 0 or contains(b.calls(), "-derivedDataPath")) {
        std.debug.print("exit {d}; a busy machine left the caller without a build: {s}\n{s}\n", .{ status, b.calls(), b.err.buffered() });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(contains(b.err.buffered(), "/Users/me/src/app.worktrees/other"));
    try std.testing.expect(contains(b.err.buffered(), "pfxrun: running xcodebuild directly, without a slot:"));
}

test "a call from a command already running in a slot builds in place, into that slot's build data" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    const outer = try b.at("outer-slot/DerivedData/Acme");
    try b.environ.put("PFXRUN_SLOT_DERIVED_DATA", outer);

    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "-scheme", "App", "build" }));
    const wanted = try std.fmt.allocPrint(arena, "cwd={s}\nargv=-scheme App build -derivedDataPath {s}\n", .{ b.top, outer });
    if (!std.mem.eql(u8, b.calls(), wanted) or b.slotsMade()) {
        std.debug.print("a build inside a slot's command took a second slot or lost the slot's build data, which deadlocks with one slot:\n{s}\n", .{b.calls()});
        return error.TestUnexpectedResult;
    }

    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "-target", "App", "build" }));
    if (contains(b.calls(), "-derivedDataPath")) {
        std.debug.print("a build of targets inside a slot's command got -derivedDataPath, which xcodebuild refuses without -scheme: {s}\n", .{b.calls()});
        return error.TestUnexpectedResult;
    }
}

test "a build of targets, without -scheme, runs xcodebuild directly, saying why" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "-target", "App", "-configuration", "Debug", "build" }));
    const wanted = try std.fmt.allocPrint(arena, "cwd={s}\nargv=-target App -configuration Debug build\n", .{b.top});
    if (!std.mem.eql(u8, b.calls(), wanted) or b.slotsMade()) {
        std.debug.print("a build of targets went into a slot, where xcodebuild refuses the slot's -derivedDataPath:\n{s}\n", .{b.calls()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(contains(b.err.buffered(), "pfxrun: running xcodebuild directly, without a slot: without -scheme"));
}

test "a folder with no project to name runs xcodebuild directly, saying why" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    const app_dir = try std.fs.path.join(arena, &.{ b.top, "App" });
    try std.testing.expectEqual(@as(u8, 0), b.run(app_dir, &.{ "-scheme", "App", "build" }));
    try std.testing.expect(!contains(b.calls(), "-derivedDataPath"));
    try std.testing.expect(contains(b.calls(), try std.fmt.allocPrint(arena, "cwd={s}\n", .{app_dir})));
    try std.testing.expect(contains(b.err.buffered(), "pfxrun: running xcodebuild directly, without a slot: there is no -project or -workspace"));
    try std.testing.expect(!b.slotsMade());
}

test "a worktree whose Xcode settings keep DerivedData inside it gets the products in that folder" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.file(".gitignore", "DerivedData/\n");
    try settings.write(arena, b.io, try std.fs.path.join(arena, &.{ b.top, "Acme.xcodeproj" }), "me", "WorkspaceRelativePath", "DerivedData");

    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "-scheme", "App", "build" }));
    const folder = try std.fs.path.join(arena, &.{ b.top, "DerivedData", "Acme" });
    if (productIn(&b, folder)) |got| try std.testing.expectEqualStrings("built", got) else {
        std.debug.print("the products are not in {s}, the folder the worktree's settings send Xcode to: {s}\n", .{ folder, b.err.buffered() });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("../../Acme.xcodeproj", derived.readWorkspacePath(arena, b.io, folder) orelse "");
    try std.testing.expect(disk.presence(b.io, try b.xcodeFolder()) == .missing);
}
