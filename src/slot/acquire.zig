const std = @import("std");
const Io = std.Io;
const app_mod = @import("../app.zig");
const home = @import("home.zig");
const lock = @import("lock.zig");
const state_mod = @import("state.zig");
const git_mod = @import("../git.zig");

pub const Rank = struct {
    n: u32,
    tier: u2,
    distance: u64,
    used_at: i64,

    fn lessThan(_: void, a: Rank, b: Rank) bool {
        if (a.tier != b.tier) return a.tier < b.tier;
        if (a.distance != b.distance) return a.distance < b.distance;
        if (a.used_at != b.used_at) return a.used_at < b.used_at;
        return a.n < b.n;
    }
};

const Unmeasured = struct {
    pub fn of(_: Unmeasured, _: []const u8) ?u64 {
        return 0;
    }
};

pub const Seen = struct {
    n: u32,
    state: state_mod.State,
};

pub fn order(gpa: std.mem.Allocator, worktree: []const u8, seen: []const Seen, distance: anytype) ![]Rank {
    const ranks = try gpa.alloc(Rank, seen.len);
    for (seen, ranks) |slot, *rank| {
        const st = slot.state;
        rank.* = .{ .n = slot.n, .tier = 2, .distance = 0, .used_at = st.used_at orelse 0 };
        if (st.source != null and std.mem.eql(u8, st.source.?, worktree)) {
            rank.tier = 0;
        } else if (st.head) |head| {
            rank.tier = 1;
            rank.distance = distance.of(head) orelse std.math.maxInt(u64) - 1;
        }
    }
    std.mem.sort(Rank, ranks, {}, Rank.lessThan);
    return ranks;
}

pub const Distance = struct {
    git: git_mod.Git,
    worktree: []const u8,
    head: []const u8,

    pub fn of(self: Distance, slot_head: []const u8) ?u64 {
        const changed = self.git.list(self.worktree, &.{ "diff", "-z", "--name-only", slot_head, self.head }) orelse return null;
        return changed.len;
    }
};

pub const Busy = struct {
    n: u32,
    holder: ?lock.Holder,
};

pub const Taken = struct {
    slot: home.Slot,
    held: lock.Held,
    state: state_mod.State,
};

pub const Outcome = union(enum) {
    taken: Taken,
    busy: []Busy,
};

pub const Want = struct {
    repo: home.Repo,
    worktree: []const u8,
    head: []const u8,
    holder: lock.Holder,
    slots: u32,
    wait_seconds: u32,
    watch: ?Watch = null,
    pause: ?Pause = null,
};

pub const Pause = struct {
    context: *anyopaque,
    wait: *const fn (context: *anyopaque) void,

    fn between(self: ?Pause, io: std.Io) void {
        if (self) |p| return p.wait(p.context);
        io.sleep(.fromSeconds(2), .awake) catch {};
    }
};

pub const Waiting = union(enum) {
    slot: []const Busy,
    permit: u32,
};

pub const Watch = struct {
    context: *anyopaque,
    began: *const fn (context: *anyopaque, waiting: Waiting) void,
    ended: *const fn (context: *anyopaque) void,

    fn begin(self: ?Watch, waiting: Waiting) bool {
        const watch = self orelse return false;
        watch.began(watch.context, waiting);
        return true;
    }

    fn end(self: ?Watch, told: bool) void {
        const watch = self orelse return;
        if (told) watch.ended(watch.context);
    }
};

pub fn holders(app: app_mod.App, paths: []const []const u8, numbers: []const u32) ![]Busy {
    var out: std.ArrayList(Busy) = .empty;
    for (paths, numbers) |path, n| switch (lock.probe(app.gpa, app.io, path)) {
        .free => {},
        .held => |holder| try out.append(app.gpa, .{ .n = n, .holder = holder }),
    };
    return out.toOwnedSlice(app.gpa);
}

fn describe(app: app_mod.App, busy: []const Busy, now: i64) void {
    for (busy) |b| {
        if (b.holder) |h| {
            app.ui.info("  slot {d}: {s} ({s}), {d}s, pid {d}", .{ b.n, h.label, h.worktree, now - h.since, h.pid });
        } else app.ui.info("  slot {d}: held", .{b.n});
    }
}

pub fn take(app: app_mod.App, g: git_mod.Git, want: Want) !Outcome {
    const started = app_mod.nowSeconds(app.io);
    var told = false;
    var last_note = started;
    const count = @max(want.slots, 1);
    const distance: Distance = .{ .git = g, .worktree = want.worktree, .head = want.head };
    while (true) {
        var seen: std.ArrayList(Seen) = .empty;
        var slots: std.ArrayList(home.Slot) = .empty;
        var n: u32 = 1;
        while (n <= count) : (n += 1) {
            const slot = try want.repo.slot(app.gpa, n);
            try slots.append(app.gpa, slot);
            try seen.append(app.gpa, .{ .n = n, .state = state_mod.load(app.gpa, app.io, slot.state) });
        }
        const own = try order(app.gpa, want.worktree, seen.items, Unmeasured{});
        for (0..2) |pass| {
            const ranks = if (pass == 0) own else try order(app.gpa, want.worktree, seen.items, distance);
            for (ranks) |rank| {
                if ((rank.tier == 0) != (pass == 0)) continue;
                const slot = slots.items[rank.n - 1];
                if (try lock.tryTake(app.gpa, app.io, slot.lock, want.holder)) |held| {
                    Watch.end(want.watch, told);
                    if (told and want.watch == null) {
                        app.ui.info("pfxrun: slot {d}: taken after waiting {d}s", .{ slot.n, app_mod.nowSeconds(app.io) - started });
                        app.ui.flush();
                    }
                    return .{ .taken = .{ .slot = slot, .held = held, .state = seen.items[rank.n - 1].state } };
                }
            }
        }

        var paths: std.ArrayList([]const u8) = .empty;
        var numbers: std.ArrayList(u32) = .empty;
        for (slots.items) |slot| {
            try paths.append(app.gpa, slot.lock);
            try numbers.append(app.gpa, slot.n);
        }
        const now = app_mod.nowSeconds(app.io);
        const busy = try holders(app, paths.items, numbers.items);
        if (now - started >= want.wait_seconds) {
            Watch.end(want.watch, told);
            return .{ .busy = busy };
        }
        if (!told and Watch.begin(want.watch, .{ .slot = busy })) {
            told = true;
        } else if (!told) {
            app.ui.info("pfxrun: waiting for a build slot:", .{});
            describe(app, busy, now);
            app.ui.flush();
            told = true;
            last_note = now;
        } else if (want.watch == null and now - last_note >= 60) {
            app.ui.info("pfxrun: still waiting for a build slot ({d}s)", .{now - started});
            app.ui.flush();
            last_note = now;
        }
        Pause.between(want.pause, app.io);
    }
}

pub fn permit(app: app_mod.App, slots_root: []const u8, jobs: u32, holder: lock.Holder, wait_seconds: u32, watch: ?Watch, pause: ?Pause) !?lock.Held {
    const started = app_mod.nowSeconds(app.io);
    var told = false;
    const count = @max(jobs, 1);
    while (true) {
        var i: u32 = 1;
        while (i <= count) : (i += 1) {
            const path = try home.permit(app.gpa, slots_root, i);
            if (try lock.tryTake(app.gpa, app.io, path, holder)) |held| {
                Watch.end(watch, told);
                if (told and watch == null) {
                    app.ui.info("pfxrun: started after waiting {d}s for another build on this Mac", .{app_mod.nowSeconds(app.io) - started});
                    app.ui.flush();
                }
                return held;
            }
        }
        const now = app_mod.nowSeconds(app.io);
        if (now - started >= wait_seconds) {
            Watch.end(watch, told);
            return null;
        }
        if (!told and Watch.begin(watch, .{ .permit = count })) {
            told = true;
        } else if (!told) {
            app.ui.info("pfxrun: {d} builds already run on this Mac; waiting for one to finish", .{count});
            app.ui.flush();
            told = true;
        }
        Pause.between(pause, app.io);
    }
}

const FixedDistance = struct {
    table: []const struct { head: []const u8, d: ?u64 },
    pub fn of(self: FixedDistance, head: []const u8) ?u64 {
        for (self.table) |row| if (std.mem.eql(u8, row.head, head)) return row.d;
        return null;
    }
};

test "a worktree goes back to its own slot, then to the closest tree, and a never-built slot comes last" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const seen = [_]Seen{
        .{ .n = 1, .state = .{} },
        .{ .n = 2, .state = .{ .source = "/w/other", .head = "far", .used_at = 1 } },
        .{ .n = 3, .state = .{ .source = "/w/other", .head = "near", .used_at = 9 } },
        .{ .n = 4, .state = .{ .source = "/w/mine", .head = "far", .used_at = 2 } },
        .{ .n = 5, .state = .{ .source = "/w/x", .head = "near", .used_at = 3 } },
        .{ .n = 6, .state = .{ .source = "/w/y", .head = "unknown", .used_at = 0 } },
    };
    const distance: FixedDistance = .{ .table = &.{
        .{ .head = "far", .d = 500 },
        .{ .head = "near", .d = 2 },
        .{ .head = "unknown", .d = null },
    } };
    const ranks = try order(arena, "/w/mine", &seen, distance);
    var got: [6]u32 = undefined;
    for (ranks, 0..) |r, i| got[i] = r.n;
    const want = [_]u32{ 4, 5, 3, 2, 6, 1 };
    if (!std.mem.eql(u32, &got, &want)) {
        std.debug.print("slot order {any}, expected {any}: a worktree that loses its own warm slot rebuilds " ++
            "what it already built, and a cold slot taken early costs a full build\n", .{ got, want });
        return error.TestUnexpectedResult;
    }
}

test "a slot's distance is the number of files that differ between its commit and the worktree's, and an unknown commit has none" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "repo" });

    var fake: @import("../fake_git.zig").Fake = .init(arena, io);
    try fake.repo(top);
    try tmp.dir.createDirPath(io, "repo/App");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/App/A.swift", .data = "let a = 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/App/B.swift", .data = "let b = 1\n" });
    const old = try fake.commit(top);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/App/A.swift", .data = "let a = 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/App/C.swift", .data = "let c = 1\n" });
    const new = try fake.commit(top);

    const distance: Distance = .{ .git = .{ .gpa = arena, .io = io, .runner = fake.runner() }, .worktree = top, .head = new };
    const far = distance.of(old);
    if (far != 2) {
        std.debug.print("a slot two files away measured {?d}: the worktree takes a slot further from its tree and rebuilds more than it must\n", .{far});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(fake.called(top, try std.fmt.allocPrint(arena, "diff -z --name-only {s} {s}", .{ old, new })));
    try std.testing.expectEqual(@as(?u64, 0), distance.of(new));
    try std.testing.expectEqual(@as(?u64, null), distance.of("0123456789abcdef0123456789abcdef01234567"));
}

test "a worktree whose own slot is free takes it without measuring the others, and measures them only when its own is busy" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const top = try std.fs.path.join(arena, &.{ base, "repo" });

    var fake: @import("../fake_git.zig").Fake = .init(arena, io);
    try fake.repo(top);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/A.swift", .data = "let a = 1\n" });
    const head = try fake.commit(top);
    const repo = try home.repo(arena, try std.fs.path.join(arena, &.{ base, "slots" }), top);
    for ([_]state_mod.State{
        .{ .source = "/Users/me/src/other", .head = head, .used_at = 5 },
        .{ .source = top, .head = head, .used_at = 1 },
    }, 1..) |st, n| {
        const slot = try repo.slot(arena, @intCast(n));
        try Io.Dir.cwd().createDirPath(io, slot.dir);
        try state_mod.save(arena, io, slot.state, st);
    }

    var environ: std.process.Environ.Map = .init(arena);
    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var err: Io.Writer = .fixed(&err_buf);
    const app: app_mod.App = .{ .gpa = arena, .io = io, .environ = &environ, .ui = .{ .io = io, .out = &out, .err = &err }, .git = fake.runner() };
    const g: git_mod.Git = .{ .gpa = arena, .io = io, .runner = fake.runner() };
    const want: Want = .{ .repo = repo, .worktree = top, .head = head, .holder = .{ .pid = 1, .worktree = top, .label = "swift build", .since = 0 }, .slots = 3, .wait_seconds = 0 };

    const first = (try take(app, g, want)).taken;
    defer first.held.release(io);
    try std.testing.expectEqual(@as(u32, 2), first.slot.n);
    if (std.mem.indexOf(u8, try fake.log(), "diff") != null) {
        std.debug.print("the worktree's own free slot was taken only after git measured every other slot, which costs a git process per slot on every build:\n{s}\n", .{try fake.log()});
        return error.TestUnexpectedResult;
    }

    const second = (try take(app, g, want)).taken;
    defer second.held.release(io);
    try std.testing.expectEqual(@as(u32, 1), second.slot.n);
    try std.testing.expect(fake.called(top, try std.fmt.allocPrint(arena, "diff -z --name-only {s} {s}", .{ head, head })));
}
