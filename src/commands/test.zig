const std = @import("std");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const app_mod = @import("../app.zig");
const exec = @import("../exec.zig");
const git = @import("../git.zig");
const refusal = @import("../refusal.zig");
const env = @import("../slot/env.zig");
const home = @import("../slot/home.zig");
const build_cmd = @import("build.zig");
const manifest = @import("../swiftpm/manifest.zig");
const graph = @import("../swiftpm/graph.zig");
const digest = @import("../swiftpm/digest.zig");
const passed = @import("../swiftpm/passed.zig");

pub const Opts = struct {
    package_path: []const u8 = ".",
    all: bool = false,
    dry_run: bool = false,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
};

pub const code = struct {
    pub const manifest_unreadable: u8 = 126;
};

fn refuse(app: app_mod.App, status: u8, name: []const u8, comptime fmt: []const u8, a: anytype) u8 {
    refusal.refuse(app, .human, name, fmt, a, null) catch {};
    return status;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn filters(args: []const []const u8) bool {
    for (args) |a| {
        if (eq(a, "--filter") or eq(a, "--skip")) return true;
        if (std.mem.startsWith(u8, a, "--filter=") or std.mem.startsWith(u8, a, "--skip=")) return true;
    }
    return false;
}

const Loader = struct {
    app: app_mod.App,
    repo_dir: []const u8,
    version: []const u8,
    packages: std.ArrayList(*manifest.Package) = .empty,
    failure: ?[]const u8 = null,

    fn erased(self: *Loader) graph.Loader {
        return .{ .context = self, .load = load };
    }

    fn load(context: *anyopaque, dir: []const u8) anyerror!*const manifest.Package {
        const self: *Loader = @ptrCast(@alignCast(context));
        return self.find(dir);
    }

    fn find(self: *Loader, raw: []const u8) !*const manifest.Package {
        const gpa = self.app.gpa;
        const io = self.app.io;
        const dir = Io.Dir.cwd().realPathFileAlloc(io, raw, gpa) catch raw;
        for (self.packages.items) |p| if (eq(p.dir, dir)) return p;

        const cache_key = try self.manifestKey(dir);
        const body = passed.cached(gpa, io, self.repo_dir, &cache_key) orelse fresh: {
            const scratch = try passed.scratch(gpa, self.repo_dir);
            const ran = exec.launch(self.app.launcher, gpa, io, .{
                .argv = &.{ "swift", "package", "--package-path", dir, "--scratch-path", scratch, "dump-package" },
                .cwd = dir,
                .environ = self.app.environ,
                .stdio = .capture,
            }) catch {
                self.failure = try std.fmt.allocPrint(gpa, "Could not start `swift package dump-package` for {s}.", .{dir});
                return error.ManifestUnreadable;
            };
            if (ran.code != 0) {
                const said = std.mem.trim(u8, ran.stderr, " \t\r\n");
                self.failure = try std.fmt.allocPrint(gpa, "The manifest of {s} could not be read: {s}", .{ dir, if (said.len > 0) said else "swift package dump-package failed." });
                return error.ManifestUnreadable;
            }
            passed.keep(gpa, io, self.repo_dir, &cache_key, ran.stdout) catch {};
            break :fresh ran.stdout;
        };
        const package = try gpa.create(manifest.Package);
        package.* = manifest.parse(gpa, dir, body) catch {
            self.failure = try std.fmt.allocPrint(gpa, "The manifest of {s} came back as something other than SwiftPM's JSON.", .{dir});
            return error.ManifestUnreadable;
        };
        try self.packages.append(gpa, package);
        return package;
    }

    fn manifestKey(self: *Loader, dir: []const u8) !digest.Hex {
        const gpa = self.app.gpa;
        const io = self.app.io;
        var h: Sha256 = .init(.{});
        h.update(dir);
        h.update("\x00");
        h.update(self.version);
        var names: std.ArrayList([]const u8) = .empty;
        var folder = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return error.ManifestUnreadable;
        defer folder.close(io);
        var it = folder.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind == .directory) continue;
            if (std.mem.startsWith(u8, entry.name, "Package") and std.mem.endsWith(u8, entry.name, ".swift")) try names.append(gpa, try gpa.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (names.items) |name| {
            const body = folder.readFileAlloc(io, name, gpa, .limited(16 << 20)) catch "";
            h.update("\x00");
            h.update(name);
            h.update("\x00");
            h.update(body);
        }
        var d: [Sha256.digest_length]u8 = undefined;
        h.final(&d);
        return std.fmt.bytesToHex(d, .lower);
    }
};

fn moduleName(gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
    const out = try gpa.alloc(u8, name.len);
    for (name, out) |c, *o| o.* = if (std.ascii.isAlphanumeric(c) or c == '_') c else '_';
    if (out.len > 0 and std.ascii.isDigit(out[0])) return std.fmt.allocPrint(gpa, "_{s}", .{out});
    return out;
}

fn filterOf(gpa: std.mem.Allocator, targets: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(gpa, "^(");
    for (targets, 0..) |t, i| {
        if (i > 0) try out.append(gpa, '|');
        try out.appendSlice(gpa, try moduleName(gpa, t));
    }
    try out.appendSlice(gpa, ")\\.");
    return out.items;
}

pub fn run(base: app_mod.App, opts: Opts) u8 {
    var app = base;
    app.ui.divert = true;
    return runOrFail(app, opts) catch refuse(app, build_cmd.code.tool_missing, "tool_missing", "pfxrun ran out of memory.", .{});
}

fn runOrFail(app: app_mod.App, opts: Opts) !u8 {
    const gpa = app.gpa;
    const io = app.io;
    if (filters(opts.args)) {
        return refuse(app, build_cmd.code.usage, "usage_error", "pfxrun test picks the test targets itself and takes no --filter or --skip; for a filter of your own run `pfxrun build -- swift test --filter …`.", .{});
    }
    const cwd = Io.Dir.cwd().realPathFileAlloc(io, opts.cwd orelse ".", gpa) catch
        return refuse(app, build_cmd.code.usage, "usage_error", "The current folder cannot be read.", .{});
    const wanted = try std.fs.path.resolve(gpa, &.{ cwd, opts.package_path });
    const dir = Io.Dir.cwd().realPathFileAlloc(io, wanted, gpa) catch
        return refuse(app, build_cmd.code.usage, "usage_error", "{s} does not exist: name the package with --package-path.", .{wanted});
    _ = Io.Dir.cwd().statFile(io, try std.fs.path.join(gpa, &.{ dir, "Package.swift" }), .{}) catch
        return refuse(app, build_cmd.code.usage, "usage_error", "{s} holds no Package.swift: name the package with --package-path.", .{dir});

    var git_env = try env.forGit(gpa, app.environ);
    const g = git.of(app, &git_env);
    const top = g.toplevel(dir) orelse
        return refuse(app, build_cmd.code.not_a_repository, "not_a_repository", "{s} is not inside a git repository.", .{dir});
    const main = g.mainOf(dir) orelse top;
    const slots_root = home.root(gpa, app.environ) catch
        return refuse(app, build_cmd.code.usage, "usage_error", "HOME is not set.", .{});
    const repo = try home.repo(gpa, slots_root, main);

    const version_run = exec.launch(app.launcher, gpa, io, .{ .argv = &.{ "swift", "--version" }, .cwd = dir, .environ = app.environ, .stdio = .capture }) catch
        return refuse(app, build_cmd.code.tool_missing, "tool_missing", "Could not start `swift`.", .{});
    if (version_run.code != 0) return refuse(app, build_cmd.code.tool_missing, "tool_missing", "`swift --version` failed.", .{});
    const version = version_run.trimmed();

    var loader: Loader = .{ .app = app, .repo_dir = repo.dir, .version = version };
    const root = loader.find(dir) catch |err| return unreadable(app, &loader, err);
    const tests = try root.tests(gpa);
    if (tests.len == 0) {
        app.ui.info("pfxrun: test: {s} has no test targets; nothing to run.", .{dir});
        app.ui.flush();
        return 0;
    }

    const files = g.list(top, &.{ "ls-files", "-z", "-co", "--exclude-standard", "--deduplicate" }) orelse
        return refuse(app, build_cmd.code.not_a_repository, "not_a_repository", "git could not list the files of {s}.", .{top});
    var salt: std.ArrayList(u8) = .empty;
    try salt.appendSlice(gpa, version);
    for (opts.args) |a| {
        try salt.append(gpa, 0);
        try salt.appendSlice(gpa, a);
    }
    var digester = try digest.Digester.init(gpa, io, top, files);

    var chosen: std.ArrayList([]const u8) = .empty;
    var hashes: std.ArrayList(digest.Hex) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    for (tests) |t| {
        const c = graph.closure(gpa, loader.erased(), root, t) catch |err| return unreadable(app, &loader, err);
        const hash = try digester.of(c, root, t.name, salt.items);
        if (opts.all or !passed.has(gpa, io, repo.dir, &hash)) {
            try chosen.append(gpa, t.name);
            try hashes.append(gpa, hash);
        } else try skipped.append(gpa, t.name);
    }

    const label = digester.relative(dir) orelse dir;
    const shown = if (label.len == 0) "." else label;
    if (chosen.items.len == 0) {
        app.ui.success("pfxrun: test: all {d} test targets of {s} passed before with these sources; nothing to run.", .{ tests.len, shown });
        app.ui.flush();
        return 0;
    }
    const names = try std.mem.join(gpa, ", ", chosen.items);
    if (opts.all) {
        app.ui.info("pfxrun: test: --all: running all {d} test targets of {s}", .{ tests.len, shown });
    } else {
        app.ui.info("pfxrun: test: {d} of {d} test targets of {s} have not passed with these sources: {s}", .{ chosen.items.len, tests.len, shown, names });
    }
    if (skipped.items.len > 0) app.ui.info("pfxrun: test: skipped, passed before: {s}", .{try std.mem.join(gpa, ", ", skipped.items)});
    if (opts.dry_run) {
        app.ui.flush();
        return 0;
    }

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(gpa, &.{ "swift", "test", "--package-path", opts.package_path });
    try argv.appendSlice(gpa, opts.args);
    if (chosen.items.len < tests.len) try argv.appendSlice(gpa, &.{ "--filter", try filterOf(gpa, chosen.items) });
    app.ui.flush();
    const status = build_cmd.run(app, .{ .argv = argv.items, .cwd = opts.cwd });
    if (status != 0) {
        app.ui.info("pfxrun: test: swift test exited {d}; no test target recorded as passed.", .{status});
        app.ui.flush();
        return status;
    }
    for (hashes.items) |*hash| passed.mark(gpa, io, repo.dir, hash) catch |err| {
        app.ui.warn("pfxrun: test: could not record a passed test target: {s}", .{@errorName(err)});
    };
    app.ui.success("pfxrun: test: recorded {d} test targets as passed: {s}", .{ chosen.items.len, names });
    app.ui.flush();
    return 0;
}

fn unreadable(app: app_mod.App, loader: *Loader, err: anyerror) u8 {
    if (err == error.OutOfMemory) return refuse(app, build_cmd.code.tool_missing, "tool_missing", "pfxrun ran out of memory.", .{});
    return refuse(app, code.manifest_unreadable, "manifest_unreadable", "{s}", .{loader.failure orelse "A package's manifest could not be read."});
}

const Fake = @import("../fake_git.zig").Fake;
const Tools = @import("../fake_exec.zig").Fake;

const kit_json =
    \\{"name":"Kit","dependencies":[],"products":[{"name":"Kit","targets":["Kit"]}],
    \\ "targets":[{"name":"Kit","type":"regular","dependencies":[]}]}
;

const Bench = struct {
    arena: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    top: []const u8,
    environ: std.process.Environ.Map,
    fake: Fake,
    tools: Tools,
    out_buf: [64 * 1024]u8 = undefined,
    err_buf: [64 * 1024]u8 = undefined,
    out: Io.Writer = undefined,
    err: Io.Writer = undefined,

    fn init(self: *Bench, arena: std.mem.Allocator, io: Io, dir: []const u8) !void {
        self.* = .{ .arena = arena, .io = io, .dir = dir, .top = try std.fs.path.join(arena, &.{ dir, "repo" }), .environ = .init(arena), .fake = .init(arena, io), .tools = .init(arena, io) };
        try self.environ.put("PATH", "/usr/bin:/bin");
        try self.environ.put("HOME", dir);
        try self.environ.put("PFXRUN_SLOTS", try std.fs.path.join(arena, &.{ dir, "slots" }));
        for ([_][2][]const u8{
            .{ "Acme/Package.swift", "// Acme\n" },
            .{ "Acme/Sources/Core/Core.swift", "struct Core {}\n" },
            .{ "Acme/Sources/App/App.swift", "struct App {}\n" },
            .{ "Acme/Plugins/Gen/Gen.swift", "// plugin\n" },
            .{ "Acme/Tools/GenTool/main.swift", "// tool\n" },
            .{ "Acme/Tests/AppTests/AppTests.swift", "// app tests\n" },
            .{ "Acme/Tests/CoreTests/CoreTests.swift", "// core tests\n" },
            .{ "Kit/Package.swift", "// Kit\n" },
            .{ "Kit/Sources/Kit/Kit.swift", "struct Kit {}\n" },
            .{ "Plain/Package.swift", "// no tests\n" },
        }) |entry| try self.file(entry[0], entry[1]);
        try self.fake.repo(self.top);
        _ = try self.fake.commit(self.top);
        const acme = try std.mem.replaceOwned(u8, arena, manifest.acme_fixture, "/Users/me/src/app", self.top);
        try self.tools.manifest(.{ .dir = try self.path("Acme"), .json = acme });
        try self.tools.manifest(.{ .dir = try self.path("Kit"), .json = kit_json });
        try self.tools.manifest(.{ .dir = try self.path("Plain"), .json = "{\"name\":\"Plain\",\"dependencies\":[],\"products\":[],\"targets\":[]}" });
    }

    fn path(self: *Bench, rel: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.top, rel });
    }

    fn file(self: *Bench, rel: []const u8, data: []const u8) !void {
        const full = try self.path(rel);
        try Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(full).?);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = full, .data = data });
    }

    fn run(self: *Bench, opts: Opts) u8 {
        self.out = .fixed(&self.out_buf);
        self.err = .fixed(&self.err_buf);
        var o = opts;
        o.cwd = self.top;
        const app: app_mod.App = .{
            .gpa = self.arena,
            .io = self.io,
            .environ = &self.environ,
            .ui = .{ .io = self.io, .out = &self.out, .err = &self.err },
            .git = self.fake.runner(),
            .launcher = self.tools.launcher(),
        };
        return @import("test.zig").run(app, o);
    }

    fn tested(self: *Bench) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (self.tools.of("swift")) |c| {
            if (c.argv.len < 2 or !eq(c.argv[1], "test")) continue;
            var words: std.ArrayList([]const u8) = .empty;
            var i: usize = 1;
            while (i < c.argv.len) : (i += 1) {
                if (eq(c.argv[i], "--scratch-path")) {
                    i += 1;
                    continue;
                }
                try words.append(self.arena, c.argv[i]);
            }
            try out.append(self.arena, try std.mem.join(self.arena, " ", words.items));
        }
        return out.items;
    }

    fn said(self: *Bench, text: []const u8) bool {
        return std.mem.indexOf(u8, self.err.buffered(), text) != null;
    }
};

test "the first run tests every target and remembers them, the next runs nothing, and a change in a local package reruns only the tests that reach it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    try std.testing.expectEqual(@as(u8, 0), b.run(.{ .package_path = "Acme" }));
    var ran = try b.tested();
    try std.testing.expectEqual(@as(usize, 1), ran.len);
    if (!eq(ran[0], "test --package-path Acme")) {
        std.debug.print("the first run sent `swift {s}`, though no target had passed yet and every one should run unfiltered\n", .{ran[0]});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(b.said("recorded 2 test targets as passed"));
    const first = b.tools.last("swift").?.argv;
    if (!eq(first[2], "--scratch-path") or !std.mem.endsWith(u8, first[3], "/1/SwiftPM")) {
        std.debug.print("swift test built into {s} instead of the slot's SwiftPM folder, so each package rebuilds the packages it depends on\n", .{first[3]});
        return error.TestUnexpectedResult;
    }

    try std.testing.expectEqual(@as(u8, 0), b.run(.{ .package_path = "Acme" }));
    if ((try b.tested()).len != 1) {
        std.debug.print("a second run with the same sources started swift test again, so the skip saves nothing:\n{s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(b.said("nothing to run"));
    const dumps = b.tools.of("swift").len;

    try b.file("Kit/Sources/Kit/Kit.swift", "struct Kit { let x = 1 }\n");
    try std.testing.expectEqual(@as(u8, 0), b.run(.{ .package_path = "Acme" }));
    ran = try b.tested();
    if (ran.len != 2 or !eq(ran[1], "test --package-path Acme --filter ^(AppTests)\\.")) {
        std.debug.print("a change in Kit ran {s}; only AppTests reaches Kit, through App\n", .{if (ran.len > 1) ran[ran.len - 1] else "nothing"});
        return error.TestUnexpectedResult;
    }
    if (b.tools.of("swift").len - dumps != 2) {
        std.debug.print("the manifests were dumped again though no Package.swift changed, which costs a second per package on every run\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "a failed run records nothing, --dry-run starts nothing and --all runs every target" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    b.tools.status = 1;
    try std.testing.expectEqual(@as(u8, 1), b.run(.{ .package_path = "Acme" }));
    try std.testing.expect(b.said("no test target recorded as passed"));

    b.tools.status = 0;
    try std.testing.expectEqual(@as(u8, 0), b.run(.{ .package_path = "Acme", .dry_run = true }));
    if ((try b.tested()).len != 1 or !b.said("2 of 2 test targets")) {
        std.debug.print("after a failed run the dry run did not list both targets, or it started swift test:\n{s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }

    try std.testing.expectEqual(@as(u8, 0), b.run(.{ .package_path = "Acme" }));
    try std.testing.expectEqual(@as(u8, 0), b.run(.{ .package_path = "Acme", .all = true }));
    const ran = try b.tested();
    try std.testing.expectEqual(@as(usize, 3), ran.len);
    try std.testing.expectEqualStrings("test --package-path Acme", ran[2]);
}

test "a filter of the caller's own, a folder without a package and a manifest SwiftPM cannot read are refused with their own codes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    try std.testing.expectEqual(build_cmd.code.usage, b.run(.{ .package_path = "Acme", .args = &.{ "--filter", "Core" } }));
    try std.testing.expectEqual(build_cmd.code.usage, b.run(.{ .package_path = "Acme/Sources" }));
    try std.testing.expectEqual(@as(u8, 0), b.run(.{ .package_path = "Plain" }));
    try std.testing.expect(b.said("has no test targets"));
    try std.testing.expectEqual(@as(usize, 0), (try b.tested()).len);

    b.tools.manifests.items[1].status = 1;
    try b.file("Kit/Package.swift", "// Kit, broken\n");
    if (b.run(.{ .package_path = "Acme" }) != code.manifest_unreadable or !b.said("Invalid manifest")) {
        std.debug.print("a manifest SwiftPM could not read was not refused with 126 and SwiftPM's reason:\n{s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 0), (try b.tested()).len);
}
