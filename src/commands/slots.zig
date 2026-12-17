const std = @import("std");
const Io = std.Io;
const app_mod = @import("../app.zig");
const config = @import("../config.zig");
const disk = @import("../disk.zig");
const git = @import("../git.zig");
const refusal = @import("../refusal.zig");
const ui = @import("../ui.zig");
const home = @import("../slot/home.zig");
const lock = @import("../slot/lock.zig");
const orphans_mod = @import("../slot/orphans.zig");
const state_mod = @import("../slot/state.zig");
const trim_mod = @import("../slot/trim.zig");

pub const Opts = struct {
    json: bool = false,
    remove: bool = false,
    trim: bool = false,
    orphans: bool = false,
    numbers: []const u32 = &.{},
    paths: []const []const u8 = &.{},
    all: bool = false,
    yes: bool = false,
    dry_run: bool = false,
    size: bool = false,
    cwd: ?[]const u8 = null,
};

pub const Row = struct {
    n: u32,
    path: []const u8,
    busy: bool,
    holder: ?lock.Holder,
    last_worktree: ?[]const u8,
    head: ?[]const u8,
    used_at: ?i64,
    bytes: ?u64 = null,
};

pub fn rows(app: app_mod.App, repo: home.Repo) ![]Row {
    var out: std.ArrayList(Row) = .empty;
    for (try home.existingSlots(app.gpa, app.io, repo.dir)) |n| {
        const slot = try repo.slot(app.gpa, n);
        const st = state_mod.load(app.gpa, app.io, slot.state);
        const probe = lock.probe(app.gpa, app.io, slot.lock);
        try out.append(app.gpa, .{
            .n = n,
            .path = slot.dir,
            .busy = probe != .free,
            .holder = switch (probe) {
                .free => null,
                .held => |h| h,
            },
            .last_worktree = st.source,
            .head = st.head,
            .used_at = st.used_at,
        });
    }
    return out.toOwnedSlice(app.gpa);
}

fn ago(gpa: std.mem.Allocator, seconds: i64) []const u8 {
    if (seconds < 120) return std.fmt.allocPrint(gpa, "{d}s", .{seconds}) catch "";
    if (seconds < 7200) return std.fmt.allocPrint(gpa, "{d}m", .{@divTrunc(seconds, 60)}) catch "";
    if (seconds < 172800) return std.fmt.allocPrint(gpa, "{d}h", .{@divTrunc(seconds, 3600)}) catch "";
    return std.fmt.allocPrint(gpa, "{d}d", .{@divTrunc(seconds, 86400)}) catch "";
}

pub fn run(base: app_mod.App, opts: Opts) !void {
    var app = base;
    app.ui.divert = opts.json;
    const mode: refusal.Mode = if (opts.json) .json else .human;
    if (opts.orphans) {
        const root = try home.root(app.gpa, app.environ);
        return if (opts.remove) removeOrphans(app, mode, opts, root) else listOrphans(app, opts, root);
    }
    const main = git.repoRoot(git.of(app, null), opts.cwd) catch
        return refusal.refuse(app, mode, "not_a_repository", "Run `pfxrun slots` inside a repository.", .{}, null);
    const repo = try home.repo(app.gpa, try home.root(app.gpa, app.environ), main);
    if (opts.remove) return remove(app, mode, opts, repo);
    if (opts.trim) return trim(app, mode, opts, repo);

    const found = try rows(app, repo);
    const cache = try sharedCache(app, repo);
    var cache_bytes: ?u64 = null;
    var total_bytes: ?u64 = null;
    if (opts.size) {
        const sized = try measure(app, found, cache);
        cache_bytes = sized.cache;
        total_bytes = sized.total;
    }
    if (opts.json) {
        const body = try std.json.Stringify.valueAlloc(app.gpa, .{
            .repository = main,
            .root = repo.dir,
            .slots = found,
            .cache = cache,
            .cache_bytes = cache_bytes,
            .total_bytes = total_bytes,
        }, .{ .whitespace = .indent_2 });
        app.ui.payload("{s}\n", .{body});
        app.ui.flush();
        return;
    }
    if (found.len == 0) {
        app.ui.info("No build slots yet. `pfxrun build -- <command>` makes the first one.", .{});
        return;
    }
    const now = app_mod.nowSeconds(app.io);
    for (found) |row| {
        const size = if (row.bytes) |b| try std.fmt.allocPrint(app.gpa, "  {f}", .{ui.bytes(b)}) else "";
        if (row.holder) |h| {
            app.ui.info("slot {d}{s}  {f}  {s}  {s}  {s}", .{ row.n, size, ui.yellow("busy"), h.label, h.worktree, ago(app.gpa, now - h.since) });
        } else if (row.busy) {
            app.ui.info("slot {d}{s}  {f}", .{ row.n, size, ui.yellow("busy") });
        } else if (row.last_worktree) |w| {
            app.ui.info("slot {d}{s}  {f}  last built {s} at {s}, {s} ago", .{
                row.n, size, ui.green("free"), w, app_mod.shortHead(row.head orelse ""), ago(app.gpa, now - (row.used_at orelse now)),
            });
        } else app.ui.info("slot {d}{s}  {f}  never built", .{ row.n, size, ui.green("free") });
    }
    if (cache_bytes) |b| app.ui.info("shared compilation cache  {f}", .{ui.bytes(b)});
    if (total_bytes) |b| app.ui.info("{f} in {d} slot{s}{s}.", .{
        ui.bold(try std.fmt.allocPrint(app.gpa, "{f}", .{ui.bytes(b)})),
        found.len,
        plural(found.len, "", "s"),
        if (cache != null) " and their shared compilation cache" else "",
    });
}

fn sharedCache(app: app_mod.App, repo: home.Repo) !?[]const u8 {
    const path = try repo.cache(app.gpa);
    return if (disk.isDirectory(app.io, path)) path else null;
}

const Sized = struct { cache: ?u64, total: u64 };

fn measure(app: app_mod.App, found: []Row, cache: ?[]const u8) !Sized {
    var paths: std.ArrayList([]const u8) = .empty;
    for (found) |row| try paths.append(app.gpa, row.path);
    if (cache) |c| try paths.append(app.gpa, c);
    const sizes = try disk.usage(app.gpa, app.io, app.launcher, paths.items);
    var sum: u64 = 0;
    for (found, sizes[0..found.len]) |*row, s| {
        row.bytes = s;
        sum += s;
    }
    const cache_bytes: ?u64 = if (cache != null) sizes[found.len] else null;
    return .{ .cache = cache_bytes, .total = sum + (cache_bytes orelse 0) };
}

const Trimmed = struct {
    total: ?u64 = null,
    removed: []const u32 = &.{},
    busy: []const u32 = &.{},
    freed: u64 = 0,
    running: bool = false,
};

fn trim(app: app_mod.App, mode: refusal.Mode, opts: Opts, repo: home.Repo) !void {
    if (!opts.dry_run and !opts.yes) return refusal.refuse(
        app,
        mode,
        "confirmation_required",
        "Nothing removed. Re-run with --dry-run to see what would go, or with --yes to remove it.",
        .{},
        null,
    );
    const cfg = config.load(app.gpa, app.io, app.environ) catch
        return refusal.refuse(app, mode, "invalid_config", "Configuration is invalid. Fix ~/.config/pfxrun/config.json.", .{}, null);
    const limit = cfg.sizeLimit();
    const done: Trimmed = if (limit) |cap| try trimTo(app, opts.dry_run, repo, cap) else .{};

    if (opts.json) {
        const body = try std.json.Stringify.valueAlloc(app.gpa, .{
            .dry_run = opts.dry_run,
            .limit_bytes = limit,
            .total_bytes = done.total,
            .removed = done.removed,
            .busy = done.busy,
            .freed_bytes = done.freed,
        }, .{ .whitespace = .indent_2 });
        app.ui.payload("{s}\n", .{body});
        app.ui.flush();
        return;
    }
    const cap = limit orelse {
        app.ui.info("No size limit: slotsSize is 0 in ~/.config/pfxrun/config.json. Nothing removed.", .{});
        return;
    };
    if (done.running) {
        app.ui.info("Another trim of these slots is running. Nothing removed.", .{});
        return;
    }
    const taken = done.total.?;
    if (done.removed.len == 0 and taken <= cap) {
        app.ui.success("The slots take {f} of their {f} limit. Nothing to remove.", .{ ui.bytes(taken), ui.bytes(cap) });
        return;
    }
    if (done.removed.len > 0) app.ui.success("{s} slot{s} {any} ({f}): the slots took {f} of their {f} limit.", .{
        if (opts.dry_run) "Would remove" else "Removed",
        plural(done.removed.len, "", "s"),
        done.removed,
        ui.bytes(done.freed),
        ui.bytes(taken),
        ui.bytes(cap),
    });
    const left = taken -| done.freed;
    if (left > cap) {
        const building = if (done.busy.len > 0) try std.fmt.allocPrint(app.gpa, ", and so do the slots building now ({any})", .{done.busy}) else "";
        app.ui.warn("{f} stays above the {f} limit: the slot used last stays, so the next build is warm{s}.", .{ ui.bytes(left), ui.bytes(cap), building });
    }
}

fn trimTo(app: app_mod.App, dry_run: bool, repo: home.Repo, cap: u64) !Trimmed {
    const now = app_mod.nowSeconds(app.io);
    const held = if (dry_run) null else try lock.tryTake(app.gpa, app.io, try trim_mod.marker(app.gpa, repo.dir), .{
        .pid = std.c.getpid(),
        .worktree = repo.main,
        .label = "trimming the slots",
        .since = now,
    });
    if (!dry_run and held == null) return .{ .running = true };
    defer if (held) |h| h.release(app.io);

    const found = try rows(app, repo);
    const sized = try measure(app, found, try sharedCache(app, repo));
    var measured: std.ArrayList(trim_mod.Measured) = .empty;
    var busy: std.ArrayList(u32) = .empty;
    for (found) |row| {
        try measured.append(app.gpa, .{ .n = row.n, .bytes = row.bytes orelse 0, .used_at = row.used_at, .busy = row.busy });
        if (row.busy) try busy.append(app.gpa, row.n);
    }
    var removed: std.ArrayList(u32) = .empty;
    var freed: u64 = 0;
    for (try trim_mod.pick(app.gpa, measured.items, sized.total, cap)) |n| switch (try trim_mod.evict(app.gpa, app.io, repo, n, now, dry_run)) {
        .removed => {
            try removed.append(app.gpa, n);
            for (found) |row| if (row.n == n) {
                freed += row.bytes orelse 0;
            };
        },
        .busy => try busy.append(app.gpa, n),
        .failed => app.ui.warn("Could not remove slot {d}.", .{n}),
    };
    if (!dry_run and removed.items.len > 0) _ = git.of(app, null).run(repo.main, &.{ "worktree", "prune" });
    return .{ .total = sized.total, .removed = removed.items, .busy = busy.items, .freed = freed };
}

fn remove(app: app_mod.App, mode: refusal.Mode, opts: Opts, repo: home.Repo) !void {
    if (!opts.all and opts.numbers.len == 0) {
        return refusal.refuse(app, mode, "target_missing", "Name the slots to remove, or pass --all.", .{}, null);
    }
    if (!opts.dry_run and !opts.yes) return refusal.refuse(
        app,
        mode,
        "confirmation_required",
        "Nothing removed. Re-run with --dry-run to see what would go, or with --yes to remove it.",
        .{},
        null,
    );
    const existing = try home.existingSlots(app.gpa, app.io, repo.dir);
    var wanted: std.ArrayList(u32) = .empty;
    if (opts.all) try wanted.appendSlice(app.gpa, existing) else for (opts.numbers) |n| {
        if (std.mem.indexOfScalar(u32, existing, n) == null) {
            const offered = try app.gpa.alloc(refusal.Option, existing.len);
            for (existing, 0..) |e, i| offered[i] = .{ .value = try std.fmt.allocPrint(app.gpa, "{d}", .{e}), .label = "slot" };
            return refusal.refuse(app, mode, "slot_not_found", "There is no slot {d}.", .{n}, .{ .flag = null, .options = offered });
        }
        try wanted.append(app.gpa, n);
    }

    var removed: std.ArrayList(u32) = .empty;
    var busy: std.ArrayList(u32) = .empty;
    for (wanted.items) |n| switch (try trim_mod.evict(app.gpa, app.io, repo, n, app_mod.nowSeconds(app.io), opts.dry_run)) {
        .removed => try removed.append(app.gpa, n),
        .busy => try busy.append(app.gpa, n),
        .failed => app.ui.warn("Could not remove slot {d}.", .{n}),
    };
    if (!opts.dry_run and removed.items.len > 0) {
        _ = git.of(app, null).run(repo.main, &.{ "worktree", "prune" });
    }
    const cache_removed = opts.all and busy.items.len == 0 and try removeCache(app, repo, opts.dry_run);

    if (opts.json) {
        const body = try std.json.Stringify.valueAlloc(app.gpa, .{
            .dry_run = opts.dry_run,
            .removed = removed.items,
            .busy = busy.items,
            .cache_removed = cache_removed,
        }, .{ .whitespace = .indent_2 });
        app.ui.payload("{s}\n", .{body});
        app.ui.flush();
        return;
    }
    const verb = if (opts.dry_run) "Would remove" else "Removed";
    if (removed.items.len > 0) app.ui.success("{s} slot{s} {any}.", .{ verb, if (removed.items.len == 1) "" else "s", removed.items });
    if (cache_removed) app.ui.success("{s} their shared compilation cache.", .{verb});
    for (busy.items) |n| app.ui.warn("Slot {d} is building; left alone.", .{n});
}

fn removeCache(app: app_mod.App, repo: home.Repo, dry_run: bool) !bool {
    const cache = try repo.cache(app.gpa);
    if (!disk.isDirectory(app.io, cache)) return false;
    if (dry_run) return true;
    const grave = try std.fmt.allocPrint(app.gpa, "{s}/.removed-cache-{d}", .{ repo.dir, app_mod.nowSeconds(app.io) });
    Io.Dir.renameAbsolute(cache, grave, app.io) catch {
        app.ui.warn("Could not remove the shared compilation cache.", .{});
        return false;
    };
    Io.Dir.cwd().deleteTree(app.io, grave) catch {};
    return true;
}

pub const Orphan = struct {
    name: []const u8,
    path: []const u8,
    main: []const u8,
    bytes: u64,

    fn entry(self: Orphan) orphans_mod.Entry {
        return .{ .name = self.name, .path = self.path, .main = self.main };
    }

    fn bigger(_: void, a: Orphan, b: Orphan) bool {
        return a.bytes > b.bytes;
    }
};

pub const Scan = struct {
    scanned: usize,
    orphans: []Orphan,
};

pub fn scan(app: app_mod.App, slots_root: []const u8) !Scan {
    const entries = try orphans_mod.list(app.gpa, app.io, slots_root);
    const found = try orphans_mod.orphans(app.gpa, app.io, entries);
    const paths = try app.gpa.alloc([]const u8, found.len);
    for (found, paths) |e, *p| p.* = e.path;
    const sizes = try disk.usage(app.gpa, app.io, app.launcher, paths);
    const out = try app.gpa.alloc(Orphan, found.len);
    for (found, sizes, out) |e, size, *o| o.* = .{ .name = e.name, .path = e.path, .main = e.main, .bytes = size };
    std.mem.sort(Orphan, out, {}, Orphan.bigger);
    return .{ .scanned = entries.len, .orphans = out };
}

fn total(found: []const Orphan) u64 {
    var sum: u64 = 0;
    for (found) |o| sum += o.bytes;
    return sum;
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

fn listOrphans(app: app_mod.App, opts: Opts, slots_root: []const u8) !void {
    const s = try scan(app, slots_root);
    if (opts.json) {
        const body = try std.json.Stringify.valueAlloc(app.gpa, .{
            .root = slots_root,
            .scanned = s.scanned,
            .orphans = s.orphans,
            .total_bytes = total(s.orphans),
        }, .{ .whitespace = .indent_2 });
        app.ui.payload("{s}\n", .{body});
        app.ui.flush();
        return;
    }
    if (s.scanned == 0) {
        app.ui.info("No build slots in {s}.", .{disk.abbreviate(app.gpa, app.environ, slots_root)});
        return;
    }
    if (s.orphans.len == 0) {
        app.ui.success("No orphaned slots among {d} {s}.", .{ s.scanned, plural(s.scanned, "repository", "repositories") });
        return;
    }
    var size_width: usize = 0;
    var name_width: usize = 0;
    for (s.orphans) |o| {
        size_width = @max(size_width, (try std.fmt.allocPrint(app.gpa, "{f}", .{ui.bytes(o.bytes)})).len);
        name_width = @max(name_width, ui.displayWidth(o.name));
    }
    for (s.orphans) |o| {
        const size = try std.fmt.allocPrint(app.gpa, "{f}", .{ui.bytes(o.bytes)});
        const lead = try app.gpa.alloc(u8, size_width - size.len);
        @memset(lead, ' ');
        app.ui.info("{s}{s}  {f}  {s}", .{ lead, size, ui.pad(o.name, name_width), disk.abbreviate(app.gpa, app.environ, o.main) });
    }
    app.ui.info("{f} in the slots of {d} {s} that no longer exist.", .{
        ui.bold(try std.fmt.allocPrint(app.gpa, "{f}", .{ui.bytes(total(s.orphans))})),
        s.orphans.len,
        plural(s.orphans.len, "repository", "repositories"),
    });
    app.ui.hint("`pfxrun slots remove --orphans --yes` removes them; name their folders to remove only those.", .{});
}

const Outcome = struct {
    name: []const u8,
    path: []const u8,
    main: []const u8,
    bytes: u64,
    outcome: []const u8,
    @"error": ?[]const u8 = null,
};

fn only(app: app_mod.App, mode: refusal.Mode, found: []const Orphan, paths: []const []const u8) ![]const Orphan {
    var out: std.ArrayList(Orphan) = .empty;
    for (paths) |wanted| {
        const trimmed = std.mem.trimEnd(u8, wanted, "/");
        for (found) |o| {
            if (std.mem.eql(u8, o.path, trimmed)) {
                try out.append(app.gpa, o);
                break;
            }
        } else {
            const offered = try app.gpa.alloc(refusal.Option, found.len);
            for (found, offered) |o, *option| option.* = .{ .value = o.path, .label = o.name };
            return refusal.refuse(
                app,
                mode,
                "target_not_found",
                "{s} is not one of the orphaned slot folders pfxrun found — it is left alone.",
                .{wanted},
                .{ .flag = null, .options = offered },
            );
        }
    }
    return out.toOwnedSlice(app.gpa);
}

fn removeOrphans(app: app_mod.App, mode: refusal.Mode, opts: Opts, slots_root: []const u8) !void {
    if (!opts.dry_run and !opts.yes) return refusal.refuse(
        app,
        mode,
        "confirmation_required",
        "Nothing removed. Re-run with --dry-run to see what would go, or with --yes to remove it.",
        .{},
        null,
    );
    const s = try scan(app, slots_root);
    const picked = if (opts.paths.len == 0) s.orphans else try only(app, mode, s.orphans, opts.paths);

    const outcomes = try app.gpa.alloc(Outcome, picked.len);
    var reclaimed: u64 = 0;
    for (picked, outcomes) |o, *out| {
        out.* = .{ .name = o.name, .path = o.path, .main = o.main, .bytes = o.bytes, .outcome = "would_delete" };
        if (opts.dry_run) continue;
        orphans_mod.remove(app.gpa, app.io, o.entry(), slots_root) catch |err| {
            out.outcome = "failed";
            out.@"error" = @errorName(err);
            continue;
        };
        out.outcome = "deleted";
        reclaimed += o.bytes;
    }

    if (opts.json) {
        const body = try std.json.Stringify.valueAlloc(app.gpa, .{
            .dry_run = opts.dry_run,
            .scanned = s.scanned,
            .orphans = outcomes,
            .total_bytes = total(picked),
            .reclaimed_bytes = reclaimed,
        }, .{ .whitespace = .indent_2 });
        app.ui.payload("{s}\n", .{body});
        app.ui.flush();
        return;
    }
    if (outcomes.len == 0) {
        app.ui.success("No orphaned slots to remove.", .{});
        return;
    }
    for (outcomes) |o| {
        const size = try std.fmt.allocPrint(app.gpa, "({f})", .{ui.bytes(o.bytes)});
        if (std.mem.eql(u8, o.outcome, "deleted")) {
            app.ui.success("Removed {s} {f}", .{ o.name, ui.yellow(size) });
        } else if (std.mem.eql(u8, o.outcome, "failed")) {
            app.ui.warn("Could not remove {s}: {s}", .{ o.name, o.@"error".? });
        } else app.ui.info("Would remove {s} {s}, the slots of {s}", .{ o.name, size, disk.abbreviate(app.gpa, app.environ, o.main) });
    }
    if (opts.dry_run) {
        app.ui.hint("Nothing removed — re-run with --yes, or name the folders to remove only those.", .{});
        return;
    }
    app.ui.success("Reclaimed {f}.", .{ui.bold(try std.fmt.allocPrint(app.gpa, "{f}", .{ui.bytes(reclaimed)}))});
}

test "the slot list says which slots are busy, who holds them and what each built last" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const repo = try home.repo(arena, dir, "/x/App");

    const one = try repo.slot(arena, 1);
    const two = try repo.slot(arena, 2);
    try Io.Dir.cwd().createDirPath(io, one.dir);
    try Io.Dir.cwd().createDirPath(io, two.dir);
    try state_mod.save(arena, io, two.state, .{ .source = "/w/ab-2", .head = "abcdef0123", .used_at = 100 });
    const held = (try lock.tryTake(arena, io, one.lock, .{ .pid = 7, .worktree = "/w/ab-1", .label = "swift test", .since = 1 })).?;
    defer held.release(io);

    var environ: std.process.Environ.Map = .init(arena);
    var out_buf: [1024]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var err: Io.Writer = .fixed(&err_buf);
    const app: app_mod.App = .{ .gpa = arena, .io = io, .environ = &environ, .ui = .{ .io = io, .out = &out, .err = &err } };
    const found = try rows(app, repo);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expect(found[0].busy);
    try std.testing.expectEqualStrings("/w/ab-1", found[0].holder.?.worktree);
    try std.testing.expect(!found[1].busy);
    try std.testing.expectEqualStrings("/w/ab-2", found[1].last_worktree.?);
}

const Fake = @import("../fake_git.zig").Fake;
const Tools = @import("../fake_exec.zig").Fake;

const Bench = struct {
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
    alive: home.Repo,
    gone: home.Repo,
    environ: std.process.Environ.Map,
    fake: Fake,
    tools: Tools,
    out_buf: [16 * 1024]u8 = undefined,
    err_buf: [16 * 1024]u8 = undefined,
    out: Io.Writer = undefined,
    err: Io.Writer = undefined,

    fn init(self: *Bench, arena: std.mem.Allocator, io: Io, dir: []const u8) !void {
        const root = try std.fs.path.join(arena, &.{ dir, "slots" });
        const alive_main = try std.fs.path.join(arena, &.{ dir, "src", "app" });
        try Io.Dir.cwd().createDirPath(io, alive_main);
        self.* = .{
            .arena = arena,
            .io = io,
            .root = root,
            .alive = try home.repo(arena, root, alive_main),
            .gone = try home.repo(arena, root, try std.fs.path.join(arena, &.{ dir, "src", "old-app" })),
            .environ = .init(arena),
            .fake = .init(arena, io),
            .tools = .init(arena, io),
        };
        try self.environ.put("PATH", "/usr/bin:/bin");
        try self.environ.put("HOME", dir);
        try self.environ.put("PFXRUN_SLOTS", root);
        for ([_]home.Repo{ self.alive, self.gone }) |repo| {
            try home.writeMarker(arena, io, repo);
            const slot = try repo.slot(arena, 1);
            try Io.Dir.cwd().createDirPath(io, slot.src);
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ slot.src, "big.bin" }), .data = &@as([64 * 1024]u8, @splat('x')) });
        }
    }

    fn run(self: *Bench, opts: Opts) !void {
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
        return @import("slots.zig").run(app, opts);
    }
};

const Listed = struct {
    root: []const u8,
    scanned: usize,
    orphans: []const struct { name: []const u8, path: []const u8, main: []const u8, bytes: u64 },
    total_bytes: u64,
};

const Removed = struct {
    dry_run: bool,
    scanned: usize,
    orphans: []const struct { name: []const u8, path: []const u8, main: []const u8, bytes: u64, outcome: []const u8, @"error": ?[]const u8 },
    total_bytes: u64,
    reclaimed_bytes: u64,
};

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn withCache(b: *Bench) ![]const u8 {
    try b.fake.repo(b.alive.main);
    const cache = try b.alive.cache(b.arena);
    try Io.Dir.cwd().createDirPath(b.io, cache);
    try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = try std.fs.path.join(b.arena, &.{ cache, "blob" }), .data = &@as([32 * 1024]u8, @splat('c')) });
    return cache;
}

test "with --size, the list carries each slot's size, their shared compilation cache's and the total of both" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    const cache = try withCache(&b);

    try b.run(.{ .json = true, .cwd = b.alive.main });
    const plain = try std.json.parseFromSliceLeaky(struct {
        slots: []const struct { n: u32, bytes: ?u64 },
        cache: ?[]const u8,
        cache_bytes: ?u64,
        total_bytes: ?u64,
    }, arena, b.out.buffered(), .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings(cache, plain.cache.?);
    if (plain.slots[0].bytes != null or plain.total_bytes != null) {
        std.debug.print("the list measured the slots without --size, which costs seconds per slot on a real app\n", .{});
        return error.TestUnexpectedResult;
    }

    try b.run(.{ .json = true, .size = true, .cwd = b.alive.main });
    const sized = try std.json.parseFromSliceLeaky(struct {
        slots: []const struct { n: u32, bytes: ?u64 },
        cache_bytes: ?u64,
        total_bytes: ?u64,
    }, arena, b.out.buffered(), .{ .ignore_unknown_fields = true });
    const slot = sized.slots[0].bytes.?;
    const shared = sized.cache_bytes.?;
    try std.testing.expect(slot >= 64 * 1024);
    try std.testing.expect(shared >= 32 * 1024);
    if (sized.total_bytes.? != slot + shared) {
        std.debug.print("the total ({d}) is not the slots plus their cache ({d} + {d}), so the disk it names is not what removing them gives back\n", .{ sized.total_bytes.?, slot, shared });
        return error.TestUnexpectedResult;
    }

    try b.run(.{ .size = true, .cwd = b.alive.main });
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "shared compilation cache  ") != null);
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "in 1 slot and their shared compilation cache.") != null);
}

test "removing every slot takes their shared compilation cache with them, unless a build still holds a slot" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    const cache = try withCache(&b);
    const two = try b.alive.slot(arena, 2);
    try Io.Dir.cwd().createDirPath(b.io, two.dir);

    {
        const held = (try lock.tryTake(arena, b.io, two.lock, .{ .pid = 7, .worktree = "/w/ab-2", .label = "xcodebuild", .since = 1 })).?;
        defer held.release(b.io);
        try b.run(.{ .remove = true, .all = true, .yes = true, .json = true, .cwd = b.alive.main });
        const kept = try std.json.parseFromSliceLeaky(struct { busy: []const u32, cache_removed: bool }, arena, b.out.buffered(), .{ .ignore_unknown_fields = true });
        try std.testing.expectEqualSlices(u32, &.{2}, kept.busy);
        if (!b.fake.called(b.alive.main, "worktree prune")) {
            std.debug.print("slot 1 went without a git worktree prune, so git keeps a record of a checkout that is gone:\n{s}\n", .{try b.fake.log()});
            return error.TestUnexpectedResult;
        }
        if (kept.cache_removed or !exists(b.io, cache)) {
            std.debug.print("the cache went while slot 2 was building into it, so that build fails mid-way\n", .{});
            return error.TestUnexpectedResult;
        }
    }

    try b.run(.{ .remove = true, .all = true, .dry_run = true, .json = true, .cwd = b.alive.main });
    const would = try std.json.parseFromSliceLeaky(struct { cache_removed: bool }, arena, b.out.buffered(), .{ .ignore_unknown_fields = true });
    try std.testing.expect(would.cache_removed);
    try std.testing.expect(exists(b.io, cache));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try b.fake.log(), "worktree prune"));

    try b.run(.{ .remove = true, .all = true, .yes = true, .cwd = b.alive.main });
    if (exists(b.io, cache)) {
        std.debug.print("every slot is gone but their compilation cache stays behind, and nothing else ever removes it\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "Removed their shared compilation cache.") != null);
}

test "the orphans are the slots of a repository whose checkout is gone, each with its folder, checkout and size" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    try b.run(.{ .orphans = true, .json = true });
    const listed = try std.json.parseFromSliceLeaky(Listed, arena, b.out.buffered(), .{});
    try std.testing.expectEqual(@as(usize, 2), listed.scanned);
    try std.testing.expectEqual(@as(usize, 1), listed.orphans.len);
    const o = listed.orphans[0];
    try std.testing.expectEqualStrings(std.fs.path.basename(b.gone.dir), o.name);
    try std.testing.expectEqualStrings(b.gone.dir, o.path);
    try std.testing.expectEqualStrings(b.gone.main, o.main);
    if (o.bytes < 64 * 1024 or listed.total_bytes != o.bytes) {
        std.debug.print("the orphan was listed at {d} bytes of a total {d}: a caller ranking what to delete by size " ++
            "would put the biggest folder last\n", .{ o.bytes, listed.total_bytes });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(exists(b.io, b.alive.dir) and exists(b.io, b.gone.dir));
}

test "removing orphans asks for --yes, refuses a folder the scan did not offer, and leaves one a build holds" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));

    try std.testing.expectError(error.Failed, b.run(.{ .remove = true, .orphans = true, .json = true }));
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "confirmation_required") != null);

    try std.testing.expectError(error.Failed, b.run(.{ .remove = true, .orphans = true, .json = true, .yes = true, .paths = &.{b.alive.dir} }));
    if (std.mem.indexOf(u8, b.out.buffered(), "target_not_found") == null or exists(b.io, b.alive.dir) == false) {
        std.debug.print("a live repository's slots were not refused by name: `slots remove --orphans <path> --yes` " ++
            "must never delete what its own scan did not offer. Payload: {s}\n", .{b.out.buffered()});
        return error.TestUnexpectedResult;
    }

    const slot = try b.gone.slot(arena, 1);
    const held = (try lock.tryTake(arena, b.io, slot.lock, .{ .pid = 1, .worktree = "/w", .label = "swift build", .since = 0 })).?;
    try b.run(.{ .remove = true, .orphans = true, .json = true, .yes = true });
    const blocked = try std.json.parseFromSliceLeaky(Removed, arena, b.out.buffered(), .{});
    try std.testing.expectEqualStrings("failed", blocked.orphans[0].outcome);
    try std.testing.expectEqualStrings("SlotInUse", blocked.orphans[0].@"error".?);
    try std.testing.expect(exists(b.io, b.gone.dir));
    held.release(b.io);

    try b.run(.{ .remove = true, .orphans = true, .json = true, .dry_run = true });
    const dry = try std.json.parseFromSliceLeaky(Removed, arena, b.out.buffered(), .{});
    try std.testing.expectEqualStrings("would_delete", dry.orphans[0].outcome);
    try std.testing.expect(exists(b.io, b.gone.dir));

    try b.run(.{ .remove = true, .orphans = true, .json = true, .yes = true, .paths = &.{b.gone.dir} });
    const done = try std.json.parseFromSliceLeaky(Removed, arena, b.out.buffered(), .{});
    try std.testing.expectEqualStrings("deleted", done.orphans[0].outcome);
    try std.testing.expect(done.orphans[0].@"error" == null);
    try std.testing.expectEqual(done.total_bytes, done.reclaimed_bytes);
    try std.testing.expect(!exists(b.io, b.gone.dir));
    try std.testing.expect(exists(b.io, b.alive.dir));
}

const Trim = struct {
    dry_run: bool,
    limit_bytes: ?u64,
    total_bytes: ?u64,
    removed: []const u32,
    busy: []const u32,
    freed_bytes: u64,
};

fn slotUsedAt(b: *Bench, n: u32, used_at: i64) !home.Slot {
    const slot = try b.alive.slot(b.arena, n);
    try Io.Dir.cwd().createDirPath(b.io, slot.src);
    try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = try std.fs.path.join(b.arena, &.{ slot.src, "big.bin" }), .data = &@as([64 * 1024]u8, @splat('x')) });
    try state_mod.save(b.arena, b.io, slot.state, .{ .source = b.alive.main, .head = "abc", .used_at = used_at });
    return slot;
}

fn sizeLimit(b: *Bench, body: []const u8) !void {
    const dir = try std.fs.path.join(b.arena, &.{ b.environ.get("HOME").?, ".config", "pfxrun" });
    try Io.Dir.cwd().createDirPath(b.io, dir);
    try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = try std.fs.path.join(b.arena, &.{ dir, "config.json" }), .data = body });
}

test "trim removes the free slots used longest ago until the rest fits slotsSize, and leaves a busy slot and the one used last" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.fake.repo(b.alive.main);
    const one = try slotUsedAt(&b, 1, 300);
    const two = try slotUsedAt(&b, 2, 100);
    const three = try slotUsedAt(&b, 3, 200);
    const four = try slotUsedAt(&b, 4, 50);
    const holder = (try lock.tryTake(arena, b.io, three.lock, .{ .pid = 1, .worktree = b.alive.main, .label = "swift build", .since = 0 })).?;
    defer holder.release(b.io);
    try sizeLimit(&b, "{\"slotsSize\": 0.0001}");

    try std.testing.expectError(error.Failed, b.run(.{ .trim = true, .cwd = b.alive.main }));
    try std.testing.expect(exists(b.io, two.dir) and exists(b.io, four.dir));

    try b.run(.{ .trim = true, .dry_run = true, .json = true, .cwd = b.alive.main });
    const dry = try std.json.parseFromSliceLeaky(Trim, arena, b.out.buffered(), .{});
    try std.testing.expectEqualSlices(u32, &.{ 4, 2 }, dry.removed);
    try std.testing.expect(exists(b.io, two.dir) and exists(b.io, four.dir));

    try b.run(.{ .trim = true, .yes = true, .json = true, .cwd = b.alive.main });
    const done = try std.json.parseFromSliceLeaky(Trim, arena, b.out.buffered(), .{});
    try std.testing.expectEqual(@as(?u64, 107374), done.limit_bytes);
    try std.testing.expectEqualSlices(u32, &.{ 4, 2 }, done.removed);
    try std.testing.expectEqualSlices(u32, &.{3}, done.busy);
    try std.testing.expect(done.freed_bytes >= 2 * 64 * 1024 and done.freed_bytes < done.total_bytes.?);
    if (exists(b.io, two.dir) or exists(b.io, four.dir)) {
        std.debug.print("the slots used longest ago are still on disk after a trim past the limit\n", .{});
        return error.TestUnexpectedResult;
    }
    if (!exists(b.io, one.src) or !exists(b.io, three.src)) {
        std.debug.print("trim removed the slot used last or one a build holds, so the next build is cold or the running one fails\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(b.fake.called(b.alive.main, "worktree prune"));

    try b.run(.{ .trim = true, .yes = true, .cwd = b.alive.main });
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "stays above") != null);
}

test "with slotsSize 0, trim measures nothing and removes nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, std.testing.io, try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena));
    try b.fake.repo(b.alive.main);
    _ = try slotUsedAt(&b, 2, 100);
    try sizeLimit(&b, "{\"slotsSize\": 0}");

    try b.run(.{ .trim = true, .yes = true, .json = true, .cwd = b.alive.main });
    const done = try std.json.parseFromSliceLeaky(Trim, arena, b.out.buffered(), .{});
    try std.testing.expect(done.limit_bytes == null and done.total_bytes == null and done.removed.len == 0);
    if (b.tools.of("du").len != 0) {
        std.debug.print("trim measured the slots with the limit off, a minute of disk scanning for nothing\n", .{});
        return error.TestUnexpectedResult;
    }
}
