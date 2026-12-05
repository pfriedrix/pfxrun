const std = @import("std");
const Io = std.Io;
const app_mod = @import("../app.zig");
const git = @import("../git.zig");
const refusal = @import("../refusal.zig");
const ui = @import("../ui.zig");
const home = @import("../slot/home.zig");
const lock = @import("../slot/lock.zig");
const state_mod = @import("../slot/state.zig");

pub const Opts = struct {
    json: bool = false,
    remove: bool = false,
    numbers: []const u32 = &.{},
    all: bool = false,
    yes: bool = false,
    dry_run: bool = false,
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
    const main = git.repoRoot(app.gpa, app.io, opts.cwd) catch
        return refusal.refuse(app, mode, "not_a_repository", "Run `pfxrun slots` inside a repository.", .{}, null);
    const repo = try home.repo(app.gpa, try home.root(app.gpa, app.environ), main);
    if (opts.remove) return remove(app, mode, opts, repo);

    const found = try rows(app, repo);
    if (opts.json) {
        const body = try std.json.Stringify.valueAlloc(app.gpa, .{
            .repository = main,
            .root = repo.dir,
            .slots = found,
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
        if (row.holder) |h| {
            app.ui.info("slot {d}  {f}  {s}  {s}  {s}", .{ row.n, ui.yellow("busy"), h.label, h.worktree, ago(app.gpa, now - h.since) });
        } else if (row.busy) {
            app.ui.info("slot {d}  {f}", .{ row.n, ui.yellow("busy") });
        } else if (row.last_worktree) |w| {
            app.ui.info("slot {d}  {f}  last built {s} at {s}, {s} ago", .{
                row.n, ui.green("free"), w, app_mod.shortHead(row.head orelse ""), ago(app.gpa, now - (row.used_at orelse now)),
            });
        } else app.ui.info("slot {d}  {f}  never built", .{ row.n, ui.green("free") });
    }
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
    for (wanted.items) |n| {
        const slot = try repo.slot(app.gpa, n);
        const held = try lock.tryTake(app.gpa, app.io, slot.lock, .{
            .pid = std.c.getpid(),
            .worktree = "",
            .label = "removing this slot",
            .since = app_mod.nowSeconds(app.io),
        }) orelse {
            try busy.append(app.gpa, n);
            continue;
        };
        defer held.release(app.io);
        if (opts.dry_run) {
            try removed.append(app.gpa, n);
            continue;
        }
        const grave = try std.fmt.allocPrint(app.gpa, "{s}/.removed-{d}-{d}", .{ repo.dir, n, app_mod.nowSeconds(app.io) });
        Io.Dir.renameAbsolute(slot.dir, grave, app.io) catch {
            app.ui.warn("Could not remove slot {d}.", .{n});
            continue;
        };
        Io.Dir.cwd().deleteTree(app.io, grave) catch {};
        try removed.append(app.gpa, n);
    }
    if (!opts.dry_run and removed.items.len > 0) {
        _ = @import("../exec.zig").succeeds(app.gpa, app.io, &.{ "git", "worktree", "prune" }, repo.main);
    }

    if (opts.json) {
        const body = try std.json.Stringify.valueAlloc(app.gpa, .{
            .dry_run = opts.dry_run,
            .removed = removed.items,
            .busy = busy.items,
        }, .{ .whitespace = .indent_2 });
        app.ui.payload("{s}\n", .{body});
        app.ui.flush();
        return;
    }
    const verb = if (opts.dry_run) "Would remove" else "Removed";
    if (removed.items.len > 0) app.ui.success("{s} slot{s} {any}.", .{ verb, if (removed.items.len == 1) "" else "s", removed.items });
    for (busy.items) |n| app.ui.warn("Slot {d} is building; left alone.", .{n});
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
