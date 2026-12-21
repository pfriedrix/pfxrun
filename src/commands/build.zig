const std = @import("std");
const Io = std.Io;
const app_mod = @import("../app.zig");
const config = @import("../config.zig");
const disk = @import("../disk.zig");
const exec = @import("../exec.zig");
const git = @import("../git.zig");
const refusal = @import("../refusal.zig");
const acquire = @import("../slot/acquire.zig");
const args_mod = @import("../slot/args.zig");
const env = @import("../slot/env.zig");
const home = @import("../slot/home.zig");
const lock = @import("../slot/lock.zig");
const output = @import("../slot/output.zig");
const products_mod = @import("../slot/products.zig");
const state_mod = @import("../slot/state.zig");
const sync = @import("../slot/sync.zig");
const trim = @import("../slot/trim.zig");

pub const Skip = struct {
    skipped: bool = false,
    slot: u32 = 0,
};

pub const Opts = struct {
    skip: ?*Skip = null,
    argv: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    products: ?[]const u8 = null,
    log: ?*Io.Writer = null,
    watch: ?acquire.Watch = null,
    pause: ?acquire.Pause = null,
};

pub const code = struct {
    pub const usage: u8 = 101;
    pub const not_a_repository: u8 = 102;
    pub const tool_missing: u8 = 103;
    pub const slots_busy: u8 = 110;
    pub const sync_failed: u8 = 114;
    pub const products_failed: u8 = 115;
};

fn refuse(app: app_mod.App, status: u8, name: []const u8, comptime fmt: []const u8, a: anytype) u8 {
    refusal.refuse(app, .human, name, fmt, a, null) catch {};
    return status;
}

fn elapsedMs(io: Io, since: Io.Timestamp) i64 {
    const now = Io.Timestamp.now(io, .awake);
    return @intCast(@divTrunc(now.nanoseconds - since.nanoseconds, std.time.ns_per_ms));
}

const Sink = struct {
    out: *Io.Writer,
    err: *Io.Writer,
    mapper: *output.Mapper,

    fn erased(self: *Sink) exec.Sink {
        return .{ .context = self, .write = emit };
    }

    fn emit(context: *anyopaque, index: usize, bytes: []const u8) void {
        const self: *Sink = @ptrCast(@alignCast(context));
        const w = if (index == 0) self.out else self.err;
        var rest = bytes;
        while (rest.len > 0) {
            const end = if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| nl + 1 else rest.len;
            w.writeAll(self.mapper.line(rest[0..end])) catch {};
            rest = rest[end..];
        }
        w.flush() catch {};
    }
};

fn direct(app: app_mod.App, argv: []const []const u8, cwd: []const u8) u8 {
    var words: std.ArrayList([]const u8) = .empty;
    words.appendSlice(app.gpa, argv) catch return code.tool_missing;
    if (app.environ.get("PFXRUN_SLOT_DERIVED_DATA")) |dd| {
        if (args_mod.isXcodebuild(argv) and !args_mod.needsNoProject(argv) and !args_mod.hasDerivedDataPath(argv)) {
            words.appendSlice(app.gpa, &.{ "-derivedDataPath", dd }) catch return code.tool_missing;
        }
    }
    app.ui.flush();
    const out = exec.launch(app.launcher, app.gpa, app.io, .{ .argv = words.items, .cwd = cwd, .environ = app.environ, .stdio = .inherit }) catch
        return refuse(app, code.tool_missing, "tool_missing", "Could not start `{s}`.", .{argv[0]});
    return out.code;
}

fn trimmed(text: ?[]u8) ?[]const u8 {
    const t = text orelse return null;
    const out = std.mem.trim(u8, t, " \t\r\n");
    return if (out.len == 0) null else out;
}

const Located = struct { top: []const u8, head: []const u8, main: []const u8 };

fn located(g: git.Git, cwd: []const u8) ?Located {
    const out = g.run(cwd, &.{ "rev-parse", "--show-toplevel", "--path-format=absolute", "--git-common-dir", "HEAD^{commit}" }) orelse return null;
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    const top = std.mem.trim(u8, lines.next() orelse return null, " \t\r");
    const common = std.mem.trim(u8, lines.next() orelse return null, " \t\r");
    const head = std.mem.trim(u8, lines.next() orelse return null, " \t\r");
    if (lines.next() != null or top.len == 0 or head.len == 0) return null;
    const main = if (std.mem.eql(u8, std.fs.path.basename(common), ".git")) std.fs.path.dirname(common) orelse top else top;
    return .{ .top = top, .head = head, .main = main };
}

fn mainCheckout(g: git.Git, cwd: []const u8, top: []const u8) []const u8 {
    const common = trimmed(g.run(cwd, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" })) orelse return top;
    if (!std.mem.eql(u8, std.fs.path.basename(common), ".git")) return top;
    return std.fs.path.dirname(common) orelse top;
}

pub fn run(base: app_mod.App, opts: Opts) u8 {
    var app = base;
    app.ui.divert = true;
    const argv = opts.argv;
    if (argv.len == 0) return refuse(app, code.usage, "usage_error", "Name the command to run in a slot: `pfxrun build -- xcodebuild …` or `pfxrun build -- swift test …`.", .{});

    const cwd = Io.Dir.cwd().realPathFileAlloc(app.io, opts.cwd orelse ".", app.gpa) catch
        return refuse(app, code.usage, "usage_error", "The current folder cannot be read.", .{});

    if (opts.products != null and !args_mod.leavesProducts(argv)) {
        const said = args_mod.label(app.gpa, argv) catch argv[0];
        return refuse(app, code.usage, "usage_error", "--products takes the build products of an xcodebuild build; `{s}` leaves none in the slot. Drop --products.", .{said});
    }
    if (args_mod.needsNoProject(argv) or app.environ.get("PFXRUN_SLOT_DERIVED_DATA") != null) return inPlace(app, argv, cwd, opts.products);
    if (args_mod.isXcodebuild(argv) and args_mod.hasDerivedDataPath(argv)) {
        return refuse(app, code.usage, "usage_error", "Drop -derivedDataPath: the slot keeps its own build data, which is what keeps it warm.", .{});
    }

    const slots_root = home.root(app.gpa, app.environ) catch
        return refuse(app, code.usage, "usage_error", "HOME is not set.", .{});
    if (home.isInsideRoot(slots_root, cwd)) return inPlace(app, argv, cwd, opts.products);

    var git_env = env.forGit(app.gpa, app.environ) catch return code.tool_missing;
    const g = git.of(app, &git_env);
    const repo_of = located(g, cwd) orelse slow: {
        const top = trimmed(g.run(cwd, &.{ "rev-parse", "--show-toplevel" })) orelse
            return refuse(app, code.not_a_repository, "not_a_repository", "{s} is not inside a git repository.", .{cwd});
        const head = trimmed(g.run(top, &.{ "rev-parse", "--verify", "-q", "HEAD^{commit}" })) orelse
            return refuse(app, code.usage, "usage_error", "{s} has no commit yet; a slot mirrors a commit plus your changes.", .{top});
        break :slow Located{ .top = top, .head = head, .main = mainCheckout(g, cwd, top) };
    };
    const top = repo_of.top;
    const head = repo_of.head;
    const main = repo_of.main;
    const products = if (opts.products) |dir| products_mod.destination(app.gpa, top, dir) catch return code.tool_missing else null;
    if (products) |dir| if (products_mod.insideWorktree(top, dir)) |rel| {
        const probe = std.fs.path.join(app.gpa, &.{ if (rel.len == 0) "." else rel, "Build", "Products" }) catch return code.tool_missing;
        if (g.run(top, &.{ "check-ignore", "-q", probe }) == null) {
            return refuse(app, code.usage, "usage_error", "git does not ignore {s}: the products would be mirrored into the slot on every build. Add it to .gitignore.", .{dir});
        }
    };

    const cfg = config.load(app.gpa, app.io, app.environ) catch
        return refuse(app, code.usage, "usage_error", "Configuration is invalid. Fix ~/.config/pfxrun/config.json.", .{});
    const repo = home.repo(app.gpa, slots_root, main) catch return code.tool_missing;
    home.writeMarker(app.gpa, app.io, repo) catch
        return refuse(app, code.sync_failed, "sync_failed", "Could not create {s}.", .{repo.dir});

    const label = args_mod.label(app.gpa, argv) catch return code.tool_missing;
    const holder: lock.Holder = .{
        .pid = std.c.getpid(),
        .worktree = top,
        .label = label,
        .since = app_mod.nowSeconds(app.io),
    };
    const outcome = acquire.take(app, g, .{
        .repo = repo,
        .worktree = top,
        .head = head,
        .holder = holder,
        .slots = cfg.slots,
        .wait_seconds = cfg.slotWait,
        .watch = opts.watch,
        .pause = opts.pause,
    }) catch return refuse(app, code.sync_failed, "sync_failed", "Could not take a slot in {s}.", .{repo.dir});
    const taken = switch (outcome) {
        .taken => |t| t,
        .busy => |busy| {
            app.ui.info("pfxrun: every build slot is busy after {d}s:", .{cfg.slotWait});
            for (busy) |b| {
                if (b.holder) |h| app.ui.info("  slot {d}: {s} ({s}), pid {d}", .{ b.n, h.label, h.worktree, h.pid }) else app.ui.info("  slot {d}: held", .{b.n});
            }
            return refuse(app, code.slots_busy, "slots_busy", "Other builds hold every slot; wait and run the same command again. Do not stop another session's build.", .{});
        },
    };
    defer taken.held.release(app.io);
    return inSlot(app, g, cfg, slots_root, taken, .{ .top = top, .head = head, .cwd = cwd, .argv = argv, .holder = holder, .products = products, .skip = opts.skip, .log = opts.log, .watch = opts.watch, .pause = opts.pause });
}

fn inPlace(app: app_mod.App, argv: []const []const u8, cwd: []const u8, products: ?[]const u8) u8 {
    if (products != null) app.ui.info("pfxrun: --products ignored: this build runs in place, in the slot of the build that started it", .{});
    return direct(app, argv, cwd);
}

const Call = struct {
    top: []const u8,
    head: []const u8,
    cwd: []const u8,
    argv: []const []const u8,
    holder: lock.Holder,
    products: ?[]const u8 = null,
    skip: ?*Skip = null,
    log: ?*Io.Writer = null,
    watch: ?acquire.Watch = null,
    pause: ?acquire.Pause = null,
};

fn ensureCheckout(app: app_mod.App, g: git.Git, slot: home.Slot, top: []const u8, head: []const u8) bool {
    const marker = std.fs.path.join(app.gpa, &.{ slot.src, ".git" }) catch return false;
    if (Io.Dir.cwd().statFile(app.io, marker, .{ .follow_symlinks = false })) |_| return true else |_| {}
    Io.Dir.cwd().createDirPath(app.io, slot.dir) catch return false;
    Io.Dir.cwd().deleteTree(app.io, slot.src) catch {};
    _ = g.run(top, &.{ "-c", "core.hooksPath=/dev/null", "worktree", "add", "-q", "-f", "--detach", slot.src, head }) orelse return false;
    return true;
}

fn inSlot(app: app_mod.App, g: git.Git, cfg: config.Config, slots_root: []const u8, taken: acquire.Taken, call: Call) u8 {
    const slot = taken.slot;
    const sync_started = Io.Timestamp.now(app.io, .awake);
    if (!ensureCheckout(app, g, slot, call.top, call.head)) {
        return refuse(app, code.sync_failed, "sync_failed", "Could not create the slot's checkout at {s}.", .{slot.src});
    }
    const mirrored = sync.mirror(g, call.top, call.head, slot.src, taken.state) catch
        return refuse(app, code.sync_failed, "sync_failed", "Could not mirror {s} into slot {d}.", .{ call.top, slot.n });
    if (mirrored.result.clash) |pair| {
        return refuse(app, code.usage, "usage_error", "{s} and {s} differ only in case, and the slot's volume ignores case. Rename one of them.", .{ pair[0], pair[1] });
    }
    state_mod.save(app.gpa, app.io, slot.state, .{
        .source = call.top,
        .head = call.head,
        .used_at = app_mod.nowSeconds(app.io),
        .files = mirrored.files,
    }) catch return refuse(app, code.sync_failed, "sync_failed", "Could not record slot {d}'s state.", .{slot.n});
    app.ui.info("pfxrun: slot {d}: synced {d} changed files in {d}ms", .{ slot.n, mirrored.result.changed + mirrored.result.removed, elapsedMs(app.io, sync_started) });

    const rel = if (std.mem.startsWith(u8, call.cwd, call.top)) std.mem.trimStart(u8, call.cwd[call.top.len..], "/") else "";
    const slot_cwd = if (rel.len == 0) slot.src else std.fs.path.join(app.gpa, &.{ slot.src, rel }) catch return code.tool_missing;
    Io.Dir.cwd().createDirPath(app.io, slot_cwd) catch {};

    const xcode = args_mod.isXcodebuild(call.argv);
    const sole_project = if (xcode) blk: {
        var dir = Io.Dir.cwd().openDir(app.io, slot_cwd, .{ .iterate = true }) catch break :blk null;
        defer dir.close(app.io);
        break :blk args_mod.soleProjectIn(app.gpa, app.io, dir);
    } else null;
    const derived_data = if (xcode)
        std.fs.path.join(app.gpa, &.{ slot.derived_data, args_mod.projectKey(app.gpa, call.argv, rel, sole_project) catch "root" }) catch return code.tool_missing
    else
        slot.derived_data;
    const plain = args_mod.map(app.gpa, call.argv, .{ .worktree = call.top, .src = slot.src, .caller_cwd = call.cwd }, if (xcode) derived_data else null) catch
        return code.tool_missing;
    const scratch = if (xcode) null else args_mod.withScratchPath(app.gpa, plain, slot.swiftpm) catch return code.tool_missing;
    const mapped = if (xcode) args_mod.withSharedCache(app.gpa, plain, slot.cache) catch return code.tool_missing else scratch orelse plain;
    if (scratch != null) dropOwnBuildFolder(app, slot, plain, slot_cwd);

    const args_key = state_mod.argsKey(mapped);
    const files_key = state_mod.filesKey(mirrored.files);
    if (xcode) if (call.skip) |skip| if (unchanged(app, taken.state.built, call, mirrored.result, args_key, files_key, derived_data)) {
        state_mod.save(app.gpa, app.io, slot.state, .{
            .source = call.top,
            .head = call.head,
            .used_at = app_mod.nowSeconds(app.io),
            .files = mirrored.files,
            .built = taken.state.built,
        }) catch return refuse(app, code.sync_failed, "sync_failed", "Could not record slot {d}'s state.", .{slot.n});
        skip.skipped = true;
        skip.slot = slot.n;
        if (call.products) |dir| return leaveProducts(app, slot.n, derived_data, dir);
        app.ui.flush();
        return 0;
    };

    const permit = acquire.permit(app, slots_root, cfg.slotJobs, call.holder, cfg.slotWait, call.watch, call.pause) catch null;
    const held = permit orelse
        return refuse(app, code.slots_busy, "slots_busy", "{d} builds kept running on this Mac for {d}s; run the same command again.", .{ cfg.slotJobs, cfg.slotWait });

    var child_env = env.forCommand(app.gpa, app.environ, slot_cwd, derived_data) catch {
        held.release(app.io);
        return code.tool_missing;
    };
    var mapper = output.Mapper.init(app.gpa, app.io, slot.src, call.top) catch {
        held.release(app.io);
        return code.tool_missing;
    };
    var sink: Sink = .{ .out = call.log orelse app.ui.out, .err = call.log orelse app.ui.err, .mapper = &mapper };
    app.ui.flush();
    const started = Io.Timestamp.now(app.io, .awake);
    const ran = exec.launch(app.launcher, app.gpa, app.io, .{ .argv = mapped, .cwd = slot_cwd, .environ = &child_env, .stdio = .{ .stream = sink.erased() } }) catch {
        held.release(app.io);
        return refuse(app, code.tool_missing, "tool_missing", "Could not start `{s}`.", .{call.argv[0]});
    };
    const status = ran.code;
    held.release(app.io);
    const took = elapsedMs(app.io, started);

    const changed = sync.changedBy(app.gpa, app.io, slot.src, mirrored.files) catch &.{};
    if (changed.len > 0) {
        app.ui.info("pfxrun: the command changed {d} files in slot {d}, not copied back to your worktree:", .{ changed.len, slot.n });
        for (changed[0..@min(changed.len, 10)]) |path| app.ui.info("  {s}", .{path});
    }
    const built: ?state_mod.Built = if (xcode and call.skip != null and status == 0 and changed.len == 0) recorded: {
        const products_key = products_mod.fingerprint(app.gpa, app.io, derived_data) orelse break :recorded null;
        break :recorded .{ .source = call.top, .head = call.head, .args = args_key, .files = files_key, .products = products_key };
    } else null;
    state_mod.save(app.gpa, app.io, slot.state, .{
        .source = call.top,
        .head = call.head,
        .used_at = app_mod.nowSeconds(app.io),
        .files = mirrored.files,
        .built = built,
    }) catch {};
    trimLater(app, cfg, std.fs.path.dirname(slot.dir) orelse slot.dir, call.top);
    app.ui.info("pfxrun: slot {d}: {s} exited {d} after {d}.{d}s", .{
        slot.n, std.fs.path.basename(call.argv[0]), status, @divTrunc(took, 1000), @divTrunc(@mod(took, 1000), 100),
    });
    if (status == 0) if (call.products) |dir| return leaveProducts(app, slot.n, derived_data, dir);
    app.ui.flush();
    return status;
}

fn unchanged(app: app_mod.App, recorded: ?state_mod.Built, call: Call, mirrored: sync.Result, args_key: u64, files_key: u64, derived_data: []const u8) bool {
    const built = recorded orelse return false;
    if (mirrored.changed != 0 or mirrored.removed != 0) return false;
    if (!std.mem.eql(u8, built.source, call.top) or !std.mem.eql(u8, built.head, call.head)) return false;
    if (built.args != args_key or built.files != files_key) return false;
    const products_key = products_mod.fingerprint(app.gpa, app.io, derived_data) orelse return false;
    return built.products == products_key;
}

fn trimLater(app: app_mod.App, cfg: config.Config, repo_dir: []const u8, top: []const u8) void {
    if (cfg.sizeLimit() == null) return;
    const marker = trim.marker(app.gpa, repo_dir) catch return;
    if (!trim.due(app.io, marker, app_mod.nowSeconds(app.io))) return;
    const self = std.process.executablePathAlloc(app.io, app.gpa) catch return;
    _ = exec.launch(app.launcher, app.gpa, app.io, .{
        .argv = &.{ self, "slots", "trim", "--yes" },
        .cwd = top,
        .environ = app.environ,
        .stdio = .detached,
    }) catch {};
}

fn dropOwnBuildFolder(app: app_mod.App, slot: home.Slot, argv: []const []const u8, slot_cwd: []const u8) void {
    const package = args_mod.packageDir(app.gpa, argv, slot_cwd) catch return;
    if (!std.mem.eql(u8, package, slot.src) and !disk.isInside(app.gpa, slot.src, package)) return;
    const own = std.fs.path.join(app.gpa, &.{ package, ".build" }) catch return;
    if (!disk.isDirectory(app.io, own)) return;
    Io.Dir.cwd().deleteTree(app.io, own) catch {};
}

fn leaveProducts(app: app_mod.App, n: u32, derived_data: []const u8, dir: []const u8) u8 {
    defer app.ui.flush();
    const started = Io.Timestamp.now(app.io, .awake);
    const outcome: products_mod.Outcome = products_mod.place(app.gpa, app.io, derived_data, dir) catch .{ .failed = "out of memory" };
    switch (outcome) {
        .placed => {
            app.ui.info("pfxrun: slot {d}: build products cloned into {s}/Build/Products in {d}ms", .{ n, dir, elapsedMs(app.io, started) });
            return 0;
        },
        .failed => |why| {
            app.ui.info("pfxrun: slot {d}: the build succeeded, but its products are not in {s}: {s}", .{ n, dir, why });
            return code.products_failed;
        },
    }
}

const Fake = @import("../fake_git.zig").Fake;
const Tools = @import("../fake_exec.zig").Fake;

const Bench = struct {
    arena: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    top: []const u8,
    environ: std.process.Environ.Map,
    fake: Fake,
    tools: Tools,
    out_buf: [256 * 1024]u8 = undefined,
    err_buf: [64 * 1024]u8 = undefined,
    out: Io.Writer = undefined,
    err: Io.Writer = undefined,

    fn init(self: *Bench, arena: std.mem.Allocator, io: Io, dir: []const u8) !void {
        self.* = .{ .arena = arena, .io = io, .dir = dir, .top = try std.fs.path.join(arena, &.{ dir, "repo" }), .environ = .init(arena), .fake = .init(arena, io), .tools = .init(arena, io) };
        try self.environ.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");
        try self.environ.put("HOME", dir);
        try self.environ.put("PFXRUN_SLOTS", try std.fs.path.join(arena, &.{ dir, "slots" }));
        try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ self.top, "App" }));
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ self.top, "App", "x.txt" }), .data = "x\n" });
        try self.fake.repo(self.top);
        _ = try self.fake.commit(self.top);
    }

    fn config(self: *Bench, body: []const u8) !void {
        const path = try std.fs.path.join(self.arena, &.{ self.dir, ".config", "pfxrun" });
        try Io.Dir.cwd().createDirPath(self.io, path);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = try std.fs.path.join(self.arena, &.{ path, "config.json" }), .data = body });
    }

    fn worktree(self: *Bench, name: []const u8) ![]const u8 {
        const path = try std.fs.path.join(self.arena, &.{ self.dir, name });
        try self.fake.worktree(self.top, path, .detach);
        return path;
    }

    fn run(self: *Bench, cwd: []const u8, argv: []const []const u8) u8 {
        return self.runWith(cwd, argv, null);
    }

    fn runWith(self: *Bench, cwd: []const u8, argv: []const []const u8, products: ?[]const u8) u8 {
        return self.runOpts(.{ .argv = argv, .cwd = cwd, .products = products });
    }

    fn runOpts(self: *Bench, opts: Opts) u8 {
        self.out = .fixed(&self.out_buf);
        self.err = .fixed(&self.err_buf);
        const app: app_mod.App = .{
            .gpa = self.arena,
            .io = self.io,
            .environ = &self.environ,
            .ui = .{ .io = self.io, .out = &self.out, .err = &self.err },
            .git = self.fake.runner(),
            .launcher = self.tools.launcher(),
        };
        return @import("build.zig").run(app, opts);
    }

    fn file(self: *Bench, rel: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(self.arena, &.{ self.top, rel });
        try Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(path).?);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *Bench, rel: []const u8) ?[]u8 {
        const path = std.fs.path.join(self.arena, &.{ self.top, rel }) catch return null;
        return Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(1 << 20)) catch null;
    }

    fn commandEnv(self: *Bench) ![]const u8 {
        const call = self.tools.last("swift") orelse return error.TestUnexpectedResult;
        var lines: std.ArrayList([]const u8) = .empty;
        var it = call.environ.?.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.key_ptr.*, "PWD")) continue;
            try lines.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}={s}\n", .{ entry.key_ptr.*, entry.value_ptr.* }));
        }
        std.mem.sort([]const u8, lines.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        return std.mem.concat(self.arena, u8, lines.items);
    }

    fn slot(self: *Bench) !home.Slot {
        return (try home.repo(self.arena, self.environ.get("PFXRUN_SLOTS").?, self.top)).slot(self.arena, 1);
    }
};

const new_app = "DerivedData/Build/Products/Debug-iphonesimulator/App.app/Info.plist";
const old_app = "DerivedData/Build/Products/Debug-iphonesimulator/Old.app/Info.plist";

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "a command runs in the slot's copy of the folder, its exit code passes through, and its paths come back as the worktree's" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    b.tools.out = "{cwd}/x.txt:1:5: error: boom\n";
    b.tools.err = "{cwd}\n";
    b.tools.status = 7;
    const status = b.run(try std.fs.path.join(arena, &.{ b.top, "App" }), &.{ "swift", "build" });
    try std.testing.expectEqual(@as(u8, 7), status);
    const wanted = try std.fmt.allocPrint(arena, "{s}/App/x.txt:1:5: error: boom\n", .{b.top});
    if (!std.mem.eql(u8, b.out.buffered(), wanted)) {
        std.debug.print("stdout was {s}; an error that names the slot's file sends the agent to edit a copy the next sync overwrites\n", .{b.out.buffered()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(contains(b.err.buffered(), try std.fmt.allocPrint(arena, "{s}/App\n", .{b.top})));
    try std.testing.expect(contains(b.err.buffered(), "pfxrun: slot 1: swift exited 7"));

    const slot = try b.slot();
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "build --scratch-path {s}\n", .{slot.swiftpm}), b.tools.log("swift"));
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ slot.src, "App" }), b.tools.last("swift").?.cwd.?);
    const head = try b.fake.head(b.top);
    const checkout = try std.fmt.allocPrint(arena, "-c core.hooksPath=/dev/null worktree add -q -f --detach {s} {s}", .{ slot.src, head });
    if (!b.fake.called(b.top, checkout)) {
        std.debug.print("the slot's checkout was not made as a detached worktree of the commit with hooks off, so a repository's hooks run on every new slot:\n{s}\n", .{try b.fake.log()});
        return error.TestUnexpectedResult;
    }
    if (b.fake.called(slot.src, try std.fmt.allocPrint(arena, "reset -q --mixed {s}", .{head}))) {
        std.debug.print("a slot made at the worktree's commit was reset to it again, which rewrites its index on every build for nothing\n", .{});
        return error.TestUnexpectedResult;
    }

    try b.file("App/x.txt", "y\n");
    const next = try b.fake.commit(b.top);
    _ = b.run(b.top, &.{ "swift", "build" });
    if (!b.fake.called(slot.src, try std.fmt.allocPrint(arena, "reset -q --mixed {s}", .{next}))) {
        std.debug.print("the slot kept its old commit after the worktree moved, so a build script that asks git sees the wrong one:\n{s}\n", .{try b.fake.log()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings(next, sync.checkedOut(arena, std.testing.io, slot.src).?);
}

test "every package a slot builds with SwiftPM shares the slot's one build folder, and the package's own .build in the slot goes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.file("Kit/Package.swift", "// Kit\n");
    try b.file("Kit/.build/debug/Kit.o", "worktree's own\n");
    _ = try b.fake.commit(b.top);
    const slot = try b.slot();

    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "swift", "build" }));
    const stale = try std.fs.path.join(arena, &.{ slot.src, "Kit", ".build", "debug", "Kit.o" });
    try Io.Dir.cwd().createDirPath(b.io, std.fs.path.dirname(stale).?);
    try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = stale, .data = "an old build\n" });

    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "swift", "test", "--package-path", "Kit" }));
    const wanted = try std.fmt.allocPrint(arena, "test --scratch-path {s} --package-path Kit\n", .{slot.swiftpm});
    const sent = b.tools.log("swift");
    if (!std.mem.endsWith(u8, sent, wanted)) {
        std.debug.print("swift was sent\n{s}instead of a build into the slot's SwiftPM folder, so each package rebuilds what it depends on\n", .{sent});
        return error.TestUnexpectedResult;
    }
    if (disk.isDirectory(b.io, try std.fs.path.join(arena, &.{ slot.src, "Kit", ".build" }))) {
        std.debug.print("the package's old .build stayed in the slot: gigabytes no build reads again\n", .{});
        return error.TestUnexpectedResult;
    }
    if (b.read("Kit/.build/debug/Kit.o") == null) {
        std.debug.print("the worktree's own .build was deleted; only the slot's copy is pfxrun's\n", .{});
        return error.TestUnexpectedResult;
    }

    try Io.Dir.cwd().createDirPath(b.io, std.fs.path.dirname(stale).?);
    try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = stale, .data = "a build of the caller's own\n" });
    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "swift", "build", "--package-path", "Kit", "--scratch-path", "Kit/.build" }));
    const own = try std.mem.join(arena, " ", b.tools.last("swift").?.argv);
    if (std.mem.indexOf(u8, own, slot.swiftpm) != null or !disk.isDirectory(b.io, std.fs.path.dirname(stale).?)) {
        std.debug.print("a command that names its own build folder got the slot's, or lost the folder it named\n", .{});
        return error.TestUnexpectedResult;
    }
}

fn trims(b: *Bench) usize {
    var n: usize = 0;
    for (b.tools.calls.items) |c| {
        if (c.stdio != .detached) continue;
        if (c.argv.len == 4 and std.mem.eql(u8, c.argv[1], "slots") and std.mem.eql(u8, c.argv[2], "trim") and std.mem.eql(u8, c.argv[3], "--yes")) n += 1;
    }
    return n;
}

test "after a build, pfxrun trims the repository's slots in the background at most once an hour, and never with slotsSize 0" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    const slot = try b.slot();
    const marker = try trim.marker(arena, std.fs.path.dirname(slot.dir).?);

    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "swift", "build" }));
    if (trims(&b) != 1) {
        std.debug.print("a build with the default 60 GB limit started {d} background trims, so the slots grow past it unchecked\n", .{trims(&b)});
        return error.TestUnexpectedResult;
    }
    const call = b.tools.calls.items[b.tools.calls.items.len - 1];
    try std.testing.expectEqualStrings(b.top, call.cwd.?);
    try std.testing.expectEqualStrings(b.environ.get("PFXRUN_SLOTS").?, call.env("PFXRUN_SLOTS").?);

    try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = marker, .data = "" });
    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "swift", "build" }));
    if (trims(&b) != 1) {
        std.debug.print("a trim that ran a minute ago was started again, and every build pays for another scan of the slots\n", .{});
        return error.TestUnexpectedResult;
    }

    try Io.Dir.cwd().deleteFile(b.io, marker);
    try b.config("{\"slotsSize\": 0}");
    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "swift", "build" }));
    try std.testing.expectEqual(@as(usize, 1), trims(&b));
}

test "a fresh worktree of a commit the slot already holds mirrors nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    const first = try b.worktree("ab-1");
    const second = try b.worktree("ab-2");
    try std.testing.expectEqual(@as(u8, 0), b.run(first, &.{ "swift", "build" }));
    try std.testing.expectEqual(@as(u8, 0), b.run(second, &.{ "swift", "build" }));
    if (!contains(b.err.buffered(), "slot 1: synced 0 changed files")) {
        std.debug.print("a fresh worktree rewrote files in the warm slot, so its first build is not incremental: {s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }

    try Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ second, "App", "x.txt" }), .data = "changed\n" });
    try std.testing.expectEqual(@as(u8, 0), b.run(second, &.{ "swift", "build" }));
    const slot = try b.slot();
    try std.testing.expectEqualStrings(slot.src, b.tools.last("swift").?.cwd.?);
    const seen = try Io.Dir.cwd().readFileAlloc(b.io, try std.fs.path.join(arena, &.{ slot.src, "App", "x.txt" }), arena, .limited(1 << 10));
    try std.testing.expectEqualStrings("changed\n", seen);
    try std.testing.expect(contains(b.err.buffered(), "slot 1: synced 1 changed files"));
}

test "the command sees the same environment from two worktrees and two sessions" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    const first = try b.worktree("ab-1");
    const second = try b.worktree("ab-2");
    try b.environ.put("CLAUDE_CODE_SESSION_ID", "one");
    try b.environ.put("TERM_SESSION_ID", "w0");
    try b.environ.put("ZMX_SESSION", "ab-1");
    try b.environ.put("KEEP_ME", "1");
    try std.testing.expectEqual(@as(u8, 0), b.run(first, &.{ "swift", "build" }));
    const a = try b.commandEnv();
    try b.environ.put("CLAUDE_CODE_SESSION_ID", "two");
    try b.environ.put("TERM_SESSION_ID", "w1");
    _ = b.environ.swapRemove("ZMX_SESSION");
    try b.environ.put("OLDPWD", "/somewhere");
    try std.testing.expectEqual(@as(u8, 0), b.run(second, &.{ "swift", "build" }));
    const again = try b.commandEnv();
    if (!std.mem.eql(u8, a, again)) {
        std.debug.print("the environment differs between sessions, so Xcode re-plans the build in each:\n{s}\n---\n{s}\n", .{ a, again });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(contains(a, "KEEP_ME=1"));
}

test "with every slot taken and no time to wait, the build refuses with the holder named and exit 110" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.config("{\"slots\": 1, \"slotWait\": 0}");

    const repo = try home.repo(arena, b.environ.get("PFXRUN_SLOTS").?, b.top);
    const slot = try repo.slot(arena, 1);
    const held = (try lock.tryTake(arena, std.testing.io, slot.lock, .{ .pid = 4242, .worktree = "/w/other", .label = "xcodebuild -scheme App build", .since = 0 })).?;
    defer held.release(std.testing.io);

    try std.testing.expectEqual(code.slots_busy, b.run(b.top, &.{ "swift", "build" }));
    try std.testing.expect(contains(b.err.buffered(), "xcodebuild -scheme App build"));
    try std.testing.expect(contains(b.err.buffered(), "/w/other"));
}

test "a caller's own -derivedDataPath is refused before any slot is taken" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try std.testing.expectEqual(code.usage, b.run(b.top, &.{ "xcodebuild", "-derivedDataPath", "dd", "build" }));
    try std.testing.expect(contains(b.err.buffered(), "Drop -derivedDataPath"));
}

test "every slot of a repository compiles into one compilation cache beside the slots, and a command that is not xcodebuild gets none" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "xcodebuild", "-scheme", "App", "build" }));
    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "swift", "build" }));
    const repo = try home.repo(arena, try home.root(arena, &b.environ), b.top);
    const logged = try std.mem.concat(arena, u8, &.{ b.tools.log("xcodebuild"), b.tools.log("swift") });
    const want = try std.fmt.allocPrint(arena, "COMPILATION_CACHE_CAS_PATH={s}/CompilationCache.noindex ", .{repo.dir});
    if (!contains(logged, want)) {
        std.debug.print("the slot's xcodebuild compiles into a cache of its own, so a second slot recompiles what the first already cached: {s}\n", .{logged});
        return error.TestUnexpectedResult;
    }
    if (std.mem.count(u8, logged, "COMPILATION_CACHE_CAS_PATH") != 1) {
        std.debug.print("a command other than xcodebuild was handed an Xcode build setting: {s}\n", .{logged});
        return error.TestUnexpectedResult;
    }
}

test "with --products, a successful xcodebuild leaves its products in the worktree in place of the old ones" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.file(".gitignore", "DerivedData/\n");
    try b.file(old_app, "old");
    try b.file("DerivedData/SourcePackages/workspace-state.json", "{}");
    b.tools.build = "one";

    const status = b.runWith(b.top, &.{ "xcodebuild", "-scheme", "App", "build" }, "DerivedData");
    if (status != 0) {
        std.debug.print("exit {d}: {s}\n", .{ status, b.err.buffered() });
        return error.TestUnexpectedResult;
    }
    if (b.read(new_app)) |got| try std.testing.expectEqualStrings("one", got) else {
        std.debug.print("the app the slot built is not in the worktree, so a caller that takes it from there finds nothing to install: {s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(b.read(old_app) == null);
    try std.testing.expectEqualStrings("{}", b.read("DerivedData/SourcePackages/workspace-state.json") orelse "");
    try std.testing.expect(contains(b.err.buffered(), "pfxrun: slot 1: build products cloned into"));

    b.tools.build = "two";
    try std.testing.expectEqual(@as(u8, 0), b.runWith(b.top, &.{ "xcodebuild", "-scheme", "App", "build" }, "DerivedData"));
    try std.testing.expectEqualStrings("two", b.read(new_app) orelse "");
}

const skip_argv: []const []const u8 = &.{ "xcodebuild", "-project", "Acme.xcodeproj", "-scheme", "App", "build" };

fn runSkipping(b: *Bench, cwd: []const u8, argv: []const []const u8, skip: *Skip) u8 {
    skip.* = .{};
    return b.runOpts(.{ .argv = argv, .cwd = cwd, .products = "DerivedData", .skip = skip });
}

fn builds(b: *Bench) usize {
    return b.tools.of("xcodebuild").len;
}

fn skipBench(b: *Bench, arena: std.mem.Allocator, dir: []const u8) !void {
    try b.init(arena, std.testing.io, dir);
    try b.file(".gitignore", "DerivedData/\n");
    try b.file("Acme.xcodeproj/project.pbxproj", "p\n");
}

test "a build asked to skip does not run xcodebuild again when nothing changed since its last success, and still leaves the products in the worktree" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try skipBench(&b, arena, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    var skip: Skip = .{};

    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));
    try std.testing.expect(!skip.skipped);
    try std.testing.expectEqual(@as(usize, 1), builds(&b));

    try Io.Dir.cwd().deleteTree(b.io, try std.fs.path.join(arena, &.{ b.top, "DerivedData" }));
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));
    if (!skip.skipped or builds(&b) != 1) {
        std.debug.print("an unchanged tree was built again: {d} xcodebuild runs, skipped {any}. Every relaunch pays the ~14 s plan again\n", .{ builds(&b), skip.skipped });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(u32, 1), skip.slot);
    try std.testing.expectEqualStrings("built", b.read(new_app) orelse "");

    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));
    try std.testing.expect(skip.skipped);
    try std.testing.expectEqual(@as(usize, 1), builds(&b));
}

test "a build not asked to skip runs xcodebuild every time" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try skipBench(&b, arena, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try std.testing.expectEqual(@as(u8, 0), b.runWith(b.top, skip_argv, "DerivedData"));
    try std.testing.expectEqual(@as(u8, 0), b.runWith(b.top, skip_argv, "DerivedData"));
    try std.testing.expectEqual(@as(usize, 2), builds(&b));
}

test "one changed file builds again, and the build after it skips" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try skipBench(&b, arena, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    var skip: Skip = .{};
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));

    try b.file("App/x.txt", "edited\n");
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));
    if (skip.skipped or builds(&b) != 2) {
        std.debug.print("an edited file was not built: the app that gets installed is the old one\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));
    try std.testing.expect(skip.skipped);
    try std.testing.expectEqual(@as(usize, 2), builds(&b));
}

test "a failed build leaves no record, so the next one builds even though nothing changed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try skipBench(&b, arena, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    var skip: Skip = .{};
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));

    try b.file("App/x.txt", "broken\n");
    b.tools.status = 65;
    try std.testing.expectEqual(@as(u8, 65), runSkipping(&b, b.top, skip_argv, &skip));
    b.tools.status = 0;
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));
    if (skip.skipped or builds(&b) != 3) {
        std.debug.print("a build that failed was followed by a skipped one, so the broken code reads as built\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "different xcodebuild arguments build again, the same ones skip" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try skipBench(&b, arena, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    var skip: Skip = .{};
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));

    const other: []const []const u8 = &.{ "xcodebuild", "-project", "Acme.xcodeproj", "-scheme", "App", "-configuration", "Release", "build" };
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, other, &skip));
    if (skip.skipped or builds(&b) != 2) {
        std.debug.print("a build with another configuration was skipped, so the app is not the one asked for\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, other, &skip));
    try std.testing.expect(skip.skipped);
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));
    try std.testing.expect(!skip.skipped);
    try std.testing.expectEqual(@as(usize, 3), builds(&b));
}

test "products that are gone or altered since the build are built again" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try skipBench(&b, arena, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    var skip: Skip = .{};
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));
    const slot = try b.slot();
    const key = try std.fs.path.join(arena, &.{ slot.derived_data, "Acme" });
    const products = try std.fs.path.join(arena, &.{ key, "Build", "Products" });

    try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = try std.fs.path.join(arena, &.{ products, "Debug-iphonesimulator", "App.app", "Info.plist" }), .data = "patched by hand" });
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));
    if (skip.skipped or builds(&b) != 2) {
        std.debug.print("an app changed after the build was installed as the build's result\n", .{});
        return error.TestUnexpectedResult;
    }

    try Io.Dir.cwd().deleteTree(b.io, products);
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, b.top, skip_argv, &skip));
    if (skip.skipped or builds(&b) != 3) {
        std.debug.print("a build whose products are gone was skipped, so sim finds no app to install\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "a build by another worktree, or by another command, in the slot cannot be skipped into" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try skipBench(&b, arena, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    var skip: Skip = .{};
    const first = try b.worktree("ab-1");
    const second = try b.worktree("ab-2");
    for ([_][]const u8{ first, second }) |tree| {
        try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = try std.fs.path.join(arena, &.{ tree, ".gitignore" }), .data = "DerivedData/\n" });
        try Io.Dir.cwd().createDirPath(b.io, try std.fs.path.join(arena, &.{ tree, "Acme.xcodeproj" }));
        try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = try std.fs.path.join(arena, &.{ tree, "Acme.xcodeproj", "project.pbxproj" }), .data = "p\n" });
    }

    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, first, skip_argv, &skip));
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, second, skip_argv, &skip));
    if (skip.skipped or builds(&b) != 2) {
        std.debug.print("a worktree reused another worktree's build of the same commit\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, second, skip_argv, &skip));
    try std.testing.expect(skip.skipped);

    try std.testing.expectEqual(@as(u8, 0), b.run(second, &.{ "swift", "build" }));
    try std.testing.expectEqual(@as(u8, 0), runSkipping(&b, second, skip_argv, &skip));
    try std.testing.expect(!skip.skipped);
}

test "a failed xcodebuild leaves the worktree's products as they were and exits with its own code" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.file(".gitignore", "DerivedData/\n");
    try b.file(old_app, "old");
    b.tools.status = 65;

    try std.testing.expectEqual(@as(u8, 65), b.runWith(b.top, &.{ "xcodebuild", "build" }, "DerivedData"));
    try std.testing.expectEqualStrings("old", b.read(old_app) orelse "");
    if (b.read(new_app) != null) {
        std.debug.print("a failed build's half-made products reached the worktree, where they read as the build's result\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "an xcodebuild that succeeds without products exits 115 and leaves the worktree's products alone" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.file(".gitignore", "DerivedData/\n");
    try b.file(old_app, "old");
    b.tools.no_products = true;

    const status = b.runWith(b.top, &.{ "xcodebuild", "build" }, "DerivedData");
    if (status != code.products_failed) {
        std.debug.print("exit {d}: a build whose products never reached the worktree read as a success, so the caller installs whatever stale app is there\n", .{status});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(contains(b.err.buffered(), "pfxrun: slot 1: the build succeeded, but its products are not in"));
    try std.testing.expectEqualStrings("old", b.read(old_app) orelse "");
}

test "--products is refused before any slot is taken for a command that is not xcodebuild or a folder git does not ignore" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    try std.testing.expectEqual(code.usage, b.runWith(b.top, &.{ "swift", "build" }, "DerivedData"));
    try std.testing.expect(contains(b.err.buffered(), "--products takes the build products of an xcodebuild build"));

    if (b.runWith(b.top, &.{ "xcodebuild", "-scheme", "App", "archive" }, "DerivedData") != code.usage) {
        std.debug.print("--products was taken for an archive, which leaves no Build/Products, so the archive that succeeded exits 115: {s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }

    try std.testing.expectEqual(code.usage, b.runWith(b.top, &.{ "xcodebuild", "build" }, "out"));
    if (!contains(b.err.buffered(), "git does not ignore")) {
        std.debug.print("a products folder git tracks was accepted, so every later build mirrors the products into the slot: {s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(pathExists(b.io, b.environ.get("PFXRUN_SLOTS").?) == false);
}

test "with a log, the command's output goes into it with the worktree's paths, and none of it reaches stdout or stderr" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    var log_buf: [4096]u8 = undefined;
    var log: Io.Writer = .fixed(&log_buf);
    b.tools.out = "{cwd}/App/x.txt:1:1: error: out\n";
    b.tools.err = "err\n";
    b.tools.status = 3;
    const status = b.runOpts(.{ .argv = &.{ "swift", "build" }, .cwd = b.top, .log = &log });
    try std.testing.expectEqual(@as(u8, 3), status);
    try std.testing.expect(contains(log.buffered(), try std.fmt.allocPrint(arena, "{s}/App/x.txt:1:1: error: out\n", .{b.top})));
    try std.testing.expect(contains(log.buffered(), "err\n"));
    if (b.out.buffered().len != 0 or contains(b.err.buffered(), "error: out")) {
        std.debug.print("the command's output reached the caller's own streams, where a caller printing JSON on stdout breaks: {s}\n", .{b.out.buffered()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(contains(b.err.buffered(), "pfxrun: slot 1: swift exited 3"));
}

const Heard = struct {
    began: usize = 0,
    ended: usize = 0,
    slots: usize = 0,

    fn watch(self: *Heard) acquire.Watch {
        return .{ .context = self, .began = onBegan, .ended = onEnded };
    }

    fn onBegan(context: *anyopaque, waiting: acquire.Waiting) void {
        const self: *Heard = @ptrCast(@alignCast(context));
        self.began += 1;
        if (waiting == .slot) self.slots = waiting.slot.len;
    }

    fn onEnded(context: *anyopaque) void {
        const self: *Heard = @ptrCast(@alignCast(context));
        self.ended += 1;
    }
};

const FreeOnPause = struct {
    held: ?lock.Held,
    pauses: usize = 0,

    fn pause(self: *FreeOnPause) acquire.Pause {
        return .{ .context = self, .wait = onPause };
    }

    fn onPause(context: *anyopaque) void {
        const self: *FreeOnPause = @ptrCast(@alignCast(context));
        self.pauses += 1;
        if (self.held) |held| held.release(std.testing.io);
        self.held = null;
    }
};

fn expectInOrder(text: []const u8, lines: []const []const u8) !void {
    var at: usize = 0;
    for (lines) |line| {
        const found = std.mem.indexOfPos(u8, text, at, line) orelse {
            std.debug.print("\"{s}\" is missing or out of order:\n{s}\n", .{ line, text });
            return error.TestUnexpectedResult;
        };
        at = found + line.len;
    }
}

fn waitedSeconds(err: []const u8, prefix: []const u8) !i64 {
    const at = std.mem.indexOf(u8, err, prefix) orelse {
        std.debug.print("no line says how long the build waited:\n{s}\n", .{err});
        return error.TestUnexpectedResult;
    };
    const rest = err[at + prefix.len ..];
    const end = std.mem.indexOfScalar(u8, rest, 's') orelse return error.TestUnexpectedResult;
    return std.fmt.parseInt(i64, rest[0..end], 10);
}

test "a caller that watches the wait for a slot hears when it begins and ends, and pfxrun prints no waiting lines of its own" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.config("{\"slots\": 1, \"slotWait\": 30}");

    const repo = try home.repo(arena, b.environ.get("PFXRUN_SLOTS").?, b.top);
    const slot = try repo.slot(arena, 1);
    var other: FreeOnPause = .{ .held = (try lock.tryTake(arena, std.testing.io, slot.lock, .{ .pid = 4242, .worktree = "/w/other", .label = "xcodebuild -scheme App build", .since = 0 })).? };

    var heard: Heard = .{};
    try std.testing.expectEqual(@as(u8, 0), b.runOpts(.{ .argv = &.{ "swift", "build" }, .cwd = b.top, .watch = heard.watch(), .pause = other.pause() }));
    try std.testing.expectEqual(@as(usize, 1), other.pauses);
    try std.testing.expectEqual(@as(usize, 1), heard.began);
    try std.testing.expectEqual(@as(usize, 1), heard.ended);
    try std.testing.expectEqual(@as(usize, 1), heard.slots);
    if (contains(b.err.buffered(), "waiting")) {
        std.debug.print("pfxrun printed its own waiting lines beside the caller's, so a caller printing events gets a line that is not one: {s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }
}

test "a build that waited for a slot says how long it waited once it takes one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.config("{\"slots\": 1, \"slotWait\": 30}");

    const repo = try home.repo(arena, b.environ.get("PFXRUN_SLOTS").?, b.top);
    const slot = try repo.slot(arena, 1);
    var other: FreeOnPause = .{ .held = (try lock.tryTake(arena, std.testing.io, slot.lock, .{ .pid = 4242, .worktree = "/w/other", .label = "xcodebuild -scheme App build", .since = 0 })).? };

    try std.testing.expectEqual(@as(u8, 0), b.runOpts(.{ .argv = &.{ "swift", "build" }, .cwd = b.top, .pause = other.pause() }));
    try std.testing.expectEqual(@as(usize, 1), other.pauses);
    try expectInOrder(b.err.buffered(), &.{ "pfxrun: waiting for a build slot:", "pfxrun: slot 1: taken after waiting " });
    try std.testing.expect(try waitedSeconds(b.err.buffered(), "pfxrun: slot 1: taken after waiting ") >= 0);
}

test "a build that waited for another build on this Mac says how long it waited once it starts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.config("{\"slots\": 1, \"slotJobs\": 1, \"slotWait\": 30}");

    const permit = try home.permit(arena, b.environ.get("PFXRUN_SLOTS").?, 1);
    var other: FreeOnPause = .{ .held = (try lock.tryTake(arena, std.testing.io, permit, .{ .pid = 4242, .worktree = "/w/other", .label = "xcodebuild -scheme App build", .since = 0 })).? };

    try std.testing.expectEqual(@as(u8, 0), b.runOpts(.{ .argv = &.{ "swift", "build" }, .cwd = b.top, .pause = other.pause() }));
    try std.testing.expectEqual(@as(usize, 1), other.pauses);
    try expectInOrder(b.err.buffered(), &.{ "pfxrun: 1 builds already run on this Mac; waiting for one to finish", "pfxrun: started after waiting " });
    try std.testing.expect(try waitedSeconds(b.err.buffered(), "pfxrun: started after waiting ") >= 0);
}

test "a build that took a free slot at once prints no waiting line" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "swift", "build" }));
    try std.testing.expect(!contains(b.err.buffered(), "waiting"));
}

fn pathExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

test "one rev-parse finds the worktree, its commit and the main checkout, and a folder outside git or without a commit is still refused by name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    try std.testing.expectEqual(@as(u8, 0), b.run(b.top, &.{ "swift", "build" }));
    var asked: usize = 0;
    for (b.fake.calls.items) |line| {
        if (std.mem.indexOf(u8, line, " rev-parse ") != null) asked += 1;
    }
    if (asked != 1) {
        std.debug.print("a build asked git rev-parse {d} times; each one is a git process on every build:\n{s}\n", .{ asked, try b.fake.log() });
        return error.TestUnexpectedResult;
    }

    const empty = try std.fs.path.join(arena, &.{ b.dir, "empty" });
    try Io.Dir.cwd().createDirPath(b.io, empty);
    try b.fake.repo(empty);
    try std.testing.expectEqual(code.usage, b.run(empty, &.{ "swift", "build" }));
    try std.testing.expect(contains(b.err.buffered(), "has no commit yet"));

    const loose = try std.fs.path.join(arena, &.{ b.dir, "loose" });
    try Io.Dir.cwd().createDirPath(b.io, loose);
    try std.testing.expectEqual(code.not_a_repository, b.run(loose, &.{ "swift", "build" }));
}
