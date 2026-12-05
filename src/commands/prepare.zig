const std = @import("std");
const Io = std.Io;
const app_mod = @import("../app.zig");
const disk = @import("../disk.zig");
const git = @import("../git.zig");
const refusal = @import("../refusal.zig");
const home = @import("../slot/home.zig");
const sync = @import("../slot/sync.zig");
const derived = @import("../xcode/derived.zig");
const packages = @import("../xcode/packages.zig");
const settings = @import("../xcode/settings.zig");
const workspace = @import("../xcode/workspace.zig");

pub const Opts = struct {
    worktree: ?[]const u8 = null,
    json: bool = false,
};

pub const Settled = struct {
    outcome: []const u8,
    @"error": ?[]const u8 = null,
};

pub const Source = struct {
    checkout: []const u8,
    main: bool,
    path: []const u8,
};

pub const Seeded = struct {
    path: []const u8,
    from: []const u8,
    outcome: []const u8,
    @"error": ?[]const u8 = null,
};

pub const Result = struct {
    worktree: []const u8,
    workspace: ?[]const u8 = null,
    settings: ?Settled = null,
    donor: ?Source = null,
    xcode: ?Seeded = null,
    xcodebuild: ?Seeded = null,
};

pub fn run(base: app_mod.App, opts: Opts) !void {
    var app = base;
    app.ui.divert = opts.json;
    const mode: refusal.Mode = if (opts.json) .json else .human;

    const named = opts.worktree orelse
        return refusal.refuse(app, mode, "target_missing", "Name the worktree to prepare: `pfxrun prepare <worktree>`.", .{}, null);
    if (disk.presence(app.io, named) != .present)
        return refusal.refuse(app, mode, "target_not_found", "{s} is not a folder.", .{named}, null);
    const top = git.toplevel(app.gpa, app.io, named, app.environ) orelse
        return refusal.refuse(app, mode, "not_a_repository", "{s} is not inside a git checkout.", .{named}, null);

    const listed = git.worktrees(app.gpa, app.io, top, app.environ) orelse &.{};
    const slots_root = home.root(app.gpa, app.environ) catch "";
    var roots: std.ArrayList([]const u8) = .empty;
    for (listed) |root| {
        if (slots_root.len > 0 and home.isInsideRoot(slots_root, root)) continue;
        try roots.append(app.gpa, root);
    }
    const main: ?[]const u8 = if (listed.len > 0) listed[0] else null;

    const result = try prepare(app, top, main, roots.items);
    if (opts.json) {
        const body = try std.json.Stringify.valueAlloc(app.gpa, result, .{ .whitespace = .indent_2 });
        app.ui.payload("{s}\n", .{body});
        app.ui.flush();
        return;
    }
    say(app, result);
}

pub fn prepare(app: app_mod.App, path: []const u8, main_root: ?[]const u8, roots: []const []const u8) !Result {
    var result: Result = .{ .worktree = path };
    const target = (try workspace.find(app.gpa, app.io, path, 4)) orelse return result;
    if (target.kind == .package) return result;
    if (!std.mem.startsWith(u8, target.path, path) or target.path.len <= path.len + 1) return result;
    result.workspace = target.path;
    const relative = target.path[path.len + 1 ..];
    const user = settings.user(app.environ);

    if (main_root) |main| {
        if (!std.mem.eql(u8, main, path)) if (user) |name| {
            result.settings = inheritFrom(app, main, relative, target.path, name);
        };
    }

    const dd_root = try derived.root(app.gpa, app.io, app.environ);
    const standard = try derived.list(app.gpa, app.io, dd_root);
    const entries = try packages.candidates(app.gpa, app.io, standard, roots, relative, user);
    const donor = (try packages.pickDonor(app.gpa, app.io, entries, main_root, roots, path, relative)) orelse return result;
    result.donor = .{ .checkout = donor.root, .main = donor.main, .path = donor.entry.path };

    const location = try settings.derivedData(app.gpa, app.io, target.path, user);
    const place = try packages.place(app.gpa, dd_root, target.path, location);
    const folder = packages.seed(app.gpa, app.io, place, donor, path) catch |err| packages.Outcome{ .failed = @errorName(err) };
    result.xcode = try seeded(app.gpa, try std.fs.path.join(app.gpa, &.{ place.folder, "SourcePackages" }), donor, folder);

    if (location == .relative and disk.isInside(app.gpa, path, place.root)) {
        const from = packages.rootDonor(app.gpa, app.io, entries, donor, user) catch donor;
        const root = packages.seedRoot(app.gpa, app.io, place, from, path) catch |err| packages.Outcome{ .failed = @errorName(err) };
        result.xcodebuild = try seeded(app.gpa, try std.fs.path.join(app.gpa, &.{ place.root, "SourcePackages" }), from, root);
    }
    return result;
}

fn inheritFrom(app: app_mod.App, main: []const u8, relative: []const u8, to: []const u8, user: []const u8) Settled {
    const from = std.fs.path.join(app.gpa, &.{ main, relative }) catch return .{ .outcome = "failed", .@"error" = "OutOfMemory" };
    const inherited = settings.inherit(app.gpa, app.io, from, to, user) catch |err| return .{ .outcome = "failed", .@"error" = @errorName(err) };
    return .{ .outcome = @tagName(inherited) };
}

fn seeded(gpa: std.mem.Allocator, path: []const u8, donor: packages.Donor, outcome: packages.Outcome) !Seeded {
    const from = try std.fs.path.join(gpa, &.{ donor.entry.path, "SourcePackages" });
    return switch (outcome) {
        .seeded => .{ .path = path, .from = from, .outcome = "seeded" },
        .exists => .{ .path = path, .from = from, .outcome = "exists" },
        .failed => |why| .{ .path = path, .from = from, .outcome = "failed", .@"error" = why },
    };
}

fn is(step: ?Seeded, outcome: []const u8) bool {
    const s = step orelse return false;
    return std.mem.eql(u8, s.outcome, outcome);
}

fn say(app: app_mod.App, result: Result) void {
    if (result.settings) |s| {
        if (std.mem.eql(u8, s.outcome, "copied")) app.ui.success("Copied Xcode's workspace settings from the main checkout", .{});
        if (s.@"error") |why| app.ui.warn("Could not copy Xcode's workspace settings from the main checkout: {s} — Xcode uses its default DerivedData here.", .{why});
    }
    if (result.workspace == null) {
        app.ui.info("No Xcode project or workspace in {s} — nothing to seed.", .{result.worktree});
        return;
    }
    const donor = result.donor orelse {
        app.ui.hint("No resolved Swift packages to seed from — open the main checkout in Xcode once, and later worktrees start with them.", .{});
        return;
    };
    const for_xcode = is(result.xcode, "seeded");
    const for_cli = is(result.xcodebuild, "seeded");
    if (for_xcode or for_cli) {
        app.ui.success("Seeded Swift packages {s}from {s} — an APFS clone, nothing to download", .{
            if (!for_cli) "" else if (for_xcode) "for Xcode and xcodebuild " else "for xcodebuild ",
            if (donor.main) "the main checkout" else std.fs.path.basename(donor.checkout),
        });
        if (!donor.main) app.ui.hint("  The main checkout has no resolved packages yet — open it in Xcode once to make it the source.", .{});
    }
    if (result.xcode) |s| if (s.@"error") |why| app.ui.warn("Could not seed Swift packages: {s} — Xcode resolves them itself on first open.", .{why});
    if (result.xcodebuild) |s| if (s.@"error") |why| app.ui.warn("Could not seed Swift packages for xcodebuild: {s} — its first build resolves them itself.", .{why});
    if (!for_xcode and !for_cli and !is(result.xcode, "failed") and !is(result.xcodebuild, "failed")) {
        app.ui.info("Swift packages are already in place.", .{});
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
        try self.environ.put("PATH", "/usr/bin:/bin");
        try self.environ.put("HOME", try self.path("home"));
        try self.environ.put("USER", "me");
        try self.environ.put("PFXRUN_DERIVED_DATA", try self.path("dd"));
        try self.environ.put("PFXRUN_SLOTS", try self.path("slots"));
        try Io.Dir.cwd().createDirPath(io, try self.path("dd"));
    }

    fn path(self: *Bench, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.base, sub });
    }

    fn app(self: *Bench) app_mod.App {
        self.out = .fixed(&self.out_buf);
        self.err = .fixed(&self.err_buf);
        return .{ .gpa = self.arena, .io = self.io, .environ = &self.environ, .ui = .{ .io = self.io, .out = &self.out, .err = &self.err } };
    }

    fn said(self: *Bench) ![]const u8 {
        return std.mem.concat(self.arena, u8, &.{ self.out.buffered(), self.err.buffered() });
    }
};

fn writeState(arena: std.mem.Allocator, io: Io, file: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(file).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = try std.fmt.allocPrint(arena, fmt, args) });
}

test "a new worktree takes the main checkout's Xcode settings first, so its packages are seeded into the DerivedData they name" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));

    try tmp.dir.createDirPath(io, "App/.worktrees/ab-1/App.xcodeproj");
    try tmp.dir.createDirPath(io, "App/DerivedData/App/SourcePackages/checkouts/acme-kit");
    const main_root = try b.path("App");
    const wt_root = try std.fs.path.join(arena, &.{ main_root, ".worktrees", "ab-1" });
    const main_ws = try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" });
    const wt_ws = try std.fs.path.join(arena, &.{ wt_root, "App.xcodeproj" });
    try settings.write(arena, io, main_ws, "me", "WorkspaceRelativePath", "DerivedData");
    try writeState(arena, io, try b.path("App/DerivedData/App/SourcePackages/workspace-state.json"), "{{\"object\":{{\"a\":\"{s}/DerivedData/App/SourcePackages/checkouts/acme-kit\"}},\"version\":7}}", .{main_root});

    const app = b.app();
    const result = try prepare(app, wt_root, main_root, &.{main_root});
    say(app, result);

    try std.testing.expectEqualStrings(try settings.settingsXml(arena, "WorkspaceRelativePath", "DerivedData"), try Io.Dir.cwd().readFileAlloc(io, try settings.path(arena, wt_ws, "me"), arena, .limited(1 << 20)));
    try std.testing.expectEqualStrings("copied", result.settings.?.outcome);
    const seeded_at = try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "App", "SourcePackages" });
    if (!disk.isDirectory(io, try std.fs.path.join(arena, &.{ seeded_at, "checkouts", "acme-kit" }))) {
        std.debug.print(
            "the worktree's packages are not under its own DerivedData/App: either the settings were copied " ++
                "after the seed picked its folder, or the seed still targets Xcode's hashed folder.\nOutput: {s}\n",
            .{try b.said()},
        );
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings(seeded_at, result.xcode.?.path);
    try std.testing.expectEqualStrings("seeded", result.xcode.?.outcome);
    try std.testing.expect(disk.presence(io, try std.fs.path.join(arena, &.{ try b.path("dd"), try packages.folderName(arena, wt_ws) })) == .missing);

    const cli = try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "SourcePackages" });
    if (!disk.isDirectory(io, try std.fs.path.join(arena, &.{ cli, "checkouts", "acme-kit" }))) {
        std.debug.print(
            "the worktree's DerivedData root has no SourcePackages: a command-line build pointed at that root " ++
                "downloads and unpacks every package again although Xcode's folder beside it has them.\nOutput: {s}\n",
            .{try b.said()},
        );
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("seeded", result.xcodebuild.?.outcome);
    try std.testing.expect(result.donor.?.main);

    const lines = std.mem.count(u8, try b.said(), "Seeded Swift packages");
    if (lines != 1 or std.mem.indexOf(u8, try b.said(), "Seeded Swift packages for Xcode and xcodebuild from the main checkout") == null) {
        std.debug.print("seeding both folders has to read as one line naming both, got {d} line(s):\n{s}\n", .{ lines, try b.said() });
        return error.TestUnexpectedResult;
    }

    const again = try prepare(b.app(), wt_root, main_root, &.{main_root});
    if (!std.mem.eql(u8, again.settings.?.outcome, "present") or !std.mem.eql(u8, again.xcode.?.outcome, "exists") or !std.mem.eql(u8, again.xcodebuild.?.outcome, "exists")) {
        std.debug.print("a second prepare answered settings {s}, xcode {s}, xcodebuild {s}: preparing twice must change nothing\n", .{ again.settings.?.outcome, again.xcode.?.outcome, again.xcodebuild.?.outcome });
        return error.TestUnexpectedResult;
    }
}

test "a seed of xcodebuild's root that fails leaves Xcode's folder seeded, with one warning and no failure" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));

    try tmp.dir.createDirPath(io, "App/.worktrees/ab-1/App.xcodeproj");
    try tmp.dir.createDirPath(io, "App/DerivedData/SourcePackages/checkouts/acme-kit");
    try tmp.dir.createDirPath(io, "App/DerivedData/App/SourcePackages/checkouts/acme-kit");
    const main_root = try b.path("App");
    const wt_root = try std.fs.path.join(arena, &.{ main_root, ".worktrees", "ab-1" });
    const main_ws = try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" });
    try settings.write(arena, io, main_ws, "me", "WorkspaceRelativePath", "DerivedData");
    try derived.writeForTest(arena, io, try b.path("App/DerivedData"), main_ws);
    try writeState(arena, io, try b.path("App/DerivedData/SourcePackages/workspace-state.json"), "{{\"object\":", .{});
    try writeState(arena, io, try b.path("App/DerivedData/App/SourcePackages/workspace-state.json"), "{{\"object\":{{\"a\":\"{s}/DerivedData/App/SourcePackages/checkouts/acme-kit\"}},\"version\":7}}", .{main_root});

    const app = b.app();
    const result = try prepare(app, wt_root, main_root, &.{main_root});
    say(app, result);

    if (!disk.isDirectory(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "App", "SourcePackages", "checkouts", "acme-kit" }))) {
        std.debug.print("Xcode's folder was not seeded when the seed of xcodebuild's root failed: one broken donor cost the worktree both copies.\nOutput: {s}\n", .{try b.said()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(disk.presence(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "SourcePackages" })) == .missing);
    try std.testing.expect(disk.presence(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData", ".pfxrun-seed-SourcePackages" })) == .missing);
    try std.testing.expectEqualStrings("failed", result.xcodebuild.?.outcome);
    try std.testing.expectEqualStrings("workspace-state.json is not JSON pfxrun can rewrite", result.xcodebuild.?.@"error".?);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try b.said(), "Seeded Swift packages from the main checkout"));
    if (std.mem.count(u8, try b.said(), "Could not seed Swift packages for xcodebuild: workspace-state.json is not JSON pfxrun can rewrite") != 1) {
        std.debug.print("the failed seed of xcodebuild's root has to say so in one line:\n{s}\n", .{try b.said()});
        return error.TestUnexpectedResult;
    }
}

test "a workspace-relative root outside the worktree is shared, so only Xcode's folder in it is seeded" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));

    try tmp.dir.createDirPath(io, "repos/App/App.xcodeproj");
    try tmp.dir.createDirPath(io, "repos/App.worktrees/ab-1/App.xcodeproj");
    try tmp.dir.createDirPath(io, "repos/Shared/App/SourcePackages/checkouts/acme-kit");
    const main_root = try b.path("repos/App");
    const wt_root = try b.path("repos/App.worktrees/ab-1");
    try settings.write(arena, io, try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" }), "me", "WorkspaceRelativePath", "../Shared");
    const shared = try b.path("repos/Shared");
    try writeState(arena, io, try b.path("repos/Shared/App/SourcePackages/workspace-state.json"), "{{\"object\":{{\"a\":\"{s}/App/SourcePackages/checkouts/acme-kit\"}},\"version\":7}}", .{shared});

    const result = try prepare(b.app(), wt_root, main_root, &.{main_root});

    const root = try b.path("repos/App.worktrees/Shared");
    try std.testing.expect(disk.isDirectory(io, try std.fs.path.join(arena, &.{ root, "App", "SourcePackages", "checkouts", "acme-kit" })));
    if (disk.presence(io, try std.fs.path.join(arena, &.{ root, "SourcePackages" })) != .missing or result.xcodebuild != null) {
        std.debug.print("{s} lies outside the worktree and may be every sibling's, yet pfxrun seeded SourcePackages into it: git never deletes it.\n", .{root});
        return error.TestUnexpectedResult;
    }
}

test "a main checkout that keeps DerivedData at an absolute location hands the worktree nothing, so Xcode builds where pfxrun seeds and forgets" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "AbsolutePath", "WorkspaceRelativePath" }) |style| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var b: Bench = undefined;
        try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
        try tmp.dir.createDirPath(io, "App/.worktrees/ab-1/App.xcodeproj");
        try tmp.dir.createDirPath(io, "abs");
        const main_root = try b.path("App");
        const wt_root = try std.fs.path.join(arena, &.{ main_root, ".worktrees", "ab-1" });
        const main_ws = try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" });
        const wt_ws = try std.fs.path.join(arena, &.{ wt_root, "App.xcodeproj" });
        const dd_root = try b.path("dd");
        const custom = try b.path("abs");
        try settings.write(arena, io, main_ws, "me", style, custom);

        const donor = try std.fs.path.join(arena, &.{ dd_root, try packages.folderName(arena, main_ws) });
        try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ donor, "SourcePackages", "checkouts", "acme-kit" }));
        try derived.writeForTest(arena, io, donor, main_ws);
        try writeState(arena, io, try std.fs.path.join(arena, &.{ donor, "SourcePackages", "workspace-state.json" }), "{{\"object\":{{\"a\":\"{s}/SourcePackages/checkouts/acme-kit\"}},\"version\":7}}", .{donor});

        const result = try prepare(b.app(), wt_root, main_root, &.{main_root});

        if (Io.Dir.cwd().access(io, try settings.path(arena, wt_ws, "me"), .{})) |_| {
            std.debug.print(
                "a {s} setting of {s} was copied into the worktree: Xcode then builds it into a folder under {s} " ++
                    "that the seed never fills and pfxrun forget never finds.\n",
                .{ style, custom, custom },
            );
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.FileNotFound, err);
        try std.testing.expectEqualStrings("not_relative", result.settings.?.outcome);
        const checkout = try std.fs.path.join(arena, &.{ dd_root, try packages.folderName(arena, wt_ws), "SourcePackages", "checkouts", "acme-kit" });
        if (!disk.isDirectory(io, checkout)) {
            std.debug.print("with no settings handed over, Xcode builds the worktree into its DerivedData root, yet the packages were not seeded there.\n", .{});
            return error.TestUnexpectedResult;
        }
        var left = try Io.Dir.cwd().openDir(io, custom, .{ .iterate = true });
        defer left.close(io);
        var it = left.iterate();
        try std.testing.expect((try it.next(io)) == null);
        try std.testing.expect(result.xcodebuild == null);
        try std.testing.expect(disk.presence(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData" })) == .missing);
    }
}

test "with no donor anywhere, prepare says so and seeds nothing, and a checkout with no Xcode project is left alone" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    try tmp.dir.createDirPath(io, "App/App.xcodeproj");
    try tmp.dir.createDirPath(io, "wt/App.xcodeproj");
    try tmp.dir.createDirPath(io, "plain/Sources");

    var app = b.app();
    const lonely = try prepare(app, try b.path("wt"), try b.path("App"), &.{try b.path("App")});
    say(app, lonely);
    try std.testing.expect(lonely.donor == null and lonely.xcode == null and lonely.xcodebuild == null);
    try std.testing.expect(std.mem.indexOf(u8, try b.said(), "No resolved Swift packages to seed from") != null);

    app = b.app();
    const bare = try prepare(app, try b.path("plain"), try b.path("App"), &.{try b.path("App")});
    try std.testing.expect(bare.workspace == null and bare.settings == null and bare.donor == null);
}

test "prepare reads the repository from git: the main checkout is the donor, and a folder outside any checkout is refused" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    try b.environ.put("GIT_CEILING_DIRECTORIES", b.base);

    const main_root = try b.path("app");
    const wt_root = try b.path("app.worktrees/fix-login");
    try tmp.dir.createDirPath(io, "app/Acme.xcodeproj");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/Acme.xcodeproj/project.pbxproj", .data = "// !$*UTF8*$!\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/.gitignore", .data = "DerivedData/\nxcuserdata/\n" });
    try sync.runGitForTest(arena, io, b.base, &.{ "init", "-q", "-b", "main", "app" });
    try sync.runGitForTest(arena, io, main_root, &.{ "add", ".gitignore", "Acme.xcodeproj" });
    try sync.runGitForTest(arena, io, main_root, &.{ "commit", "-q", "-m", "init" });
    try sync.runGitForTest(arena, io, main_root, &.{ "worktree", "add", "-q", wt_root, "-b", "fix/login" });

    const main_ws = try std.fs.path.join(arena, &.{ main_root, "Acme.xcodeproj" });
    const donor = try std.fs.path.join(arena, &.{ b.base, "dd", try packages.folderName(arena, main_ws) });
    try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ donor, "SourcePackages", "checkouts", "acme-kit" }));
    try derived.writeForTest(arena, io, donor, main_ws);
    try writeState(arena, io, try std.fs.path.join(arena, &.{ donor, "SourcePackages", "workspace-state.json" }), "{{\"object\":{{\"a\":\"{s}/SourcePackages/checkouts/acme-kit\"}},\"version\":7}}", .{donor});

    try run(b.app(), .{ .worktree = wt_root, .json = true });
    const Answer = struct { worktree: []const u8, workspace: ?[]const u8, donor: ?Source, xcode: ?Seeded, xcodebuild: ?Seeded };
    const answer = try std.json.parseFromSliceLeaky(Answer, arena, b.out.buffered(), .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings(wt_root, answer.worktree);
    if (answer.donor == null or !answer.donor.?.main or !std.mem.eql(u8, answer.donor.?.checkout, main_root)) {
        std.debug.print("the main checkout was not taken as the donor from git's worktree list:\n{s}\n", .{b.out.buffered()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("seeded", answer.xcode.?.outcome);
    try std.testing.expect(answer.xcodebuild == null);

    try std.testing.expectError(error.Failed, run(b.app(), .{ .worktree = try b.path("nowhere"), .json = true }));
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "target_not_found") != null);
    try tmp.dir.createDirPath(io, "loose");
    try std.testing.expectError(error.Failed, run(b.app(), .{ .worktree = try b.path("loose"), .json = true }));
}
