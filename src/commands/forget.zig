const std = @import("std");
const Io = std.Io;
const app_mod = @import("../app.zig");
const disk = @import("../disk.zig");
const exec = @import("../exec.zig");
const git = @import("../git.zig");
const refusal = @import("../refusal.zig");
const ui = @import("../ui.zig");
const devices = @import("../sim/devices.zig");
const names = @import("../sim/names.zig");
const record = @import("../sim/record.zig");
const sim_cmd = @import("sim.zig");
const derived = @import("../xcode/derived.zig");
const settings = @import("../xcode/settings.zig");

pub const Tools = struct {
    xcrun: []const u8 = "xcrun",
};

pub const Opts = struct {
    worktree: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    orphans: bool = false,
    paths: []const []const u8 = &.{},
    dry_run: bool = false,
    yes: bool = false,
    json: bool = false,
    cwd: ?[]const u8 = null,
    tools: Tools = .{},
};

pub const Folder = struct {
    kind: []const u8,
    name: []const u8,
    path: []const u8,
    workspace: []const u8,
    bytes: u64 = 0,
    outcome: []const u8 = "would_delete",
    @"error": ?[]const u8 = null,
};

pub const Simulator = struct {
    name: []const u8,
    udid: []const u8,
    state: []const u8,
    path: ?[]const u8,
    repository: ?[]const u8,
    branch: []const u8,
    instance: ?[]const u8,
    bytes: u64 = 0,
    outcome: []const u8 = "would_delete",
    @"error": ?[]const u8 = null,
};

const Forgotten = struct {
    dry_run: bool,
    worktree: []const u8,
    repository: ?[]const u8,
    branch: ?[]const u8,
    simulator_names: ?[]const []const u8,
    derived_data: []Folder,
    simulators: ?[]Simulator,
    total_bytes: u64,
    reclaimed_bytes: u64,
};

const Scanned = struct {
    derived_data: usize,
    simulators: ?usize,
};

const Orphaned = struct {
    dry_run: bool,
    derived_data_root: []const u8,
    scanned: Scanned,
    simulator_names: []const []const u8,
    derived_data: []Folder,
    simulators: ?[]Simulator,
    total_bytes: u64,
    reclaimed_bytes: u64,
};

pub fn run(base: app_mod.App, opts: Opts) !void {
    var app = base;
    app.ui.divert = opts.json;
    const mode: refusal.Mode = if (opts.json) .json else .human;
    if (!opts.dry_run and !opts.yes) return refusal.refuse(
        app,
        mode,
        "confirmation_required",
        "Nothing removed. Re-run with --dry-run to see what would go, or with --yes to remove it.",
        .{},
        null,
    );
    if (opts.orphans) return forgetOrphans(app, mode, opts);
    return forgetWorktree(app, mode, opts);
}

fn cacheOf(app: app_mod.App) ![]const u8 {
    const home = app.environ.get("HOME") orelse return error.NoHomeDirectory;
    return sim_cmd.cacheDir(app.gpa, home);
}

fn absolute(app: app_mod.App, opts: Opts, raw: []const u8) ![]const u8 {
    const trimmed = if (raw.len > 1) std.mem.trimEnd(u8, raw, "/") else raw;
    if (std.fs.path.isAbsolute(trimmed)) return trimmed;
    const here = Io.Dir.cwd().realPathFileAlloc(app.io, opts.cwd orelse ".", app.gpa) catch return trimmed;
    return std.fs.path.resolvePosix(app.gpa, &.{ here, trimmed });
}

fn forgetWorktree(app: app_mod.App, mode: refusal.Mode, opts: Opts) !void {
    const named = opts.worktree orelse return refusal.refuse(app, mode, "target_missing", "Name the worktree to forget, or pass --orphans.", .{}, null);
    const given = try absolute(app, opts, named);
    const present = disk.presence(app.io, given) == .present;
    const top: ?[]const u8 = if (present) git.toplevel(app.gpa, app.io, disk.realPath(app.gpa, app.io, given), app.environ) else null;
    const worktree = top orelse if (present) disk.realPath(app.gpa, app.io, given) else given;
    const main: ?[]const u8 = if (top != null)
        git.mainOf(app.gpa, app.io, worktree, app.environ)
    else
        git.mainOf(app.gpa, app.io, opts.cwd orelse ".", app.environ);

    if (top != null and main != null and std.mem.eql(u8, top.?, main.?)) return refusal.refuse(
        app,
        mode,
        "main_checkout",
        "{s} is the repository's main checkout: its build data is what every worktree is seeded from, and pfxrun forget takes only a linked worktree.",
        .{worktree},
        null,
    );
    const branch = opts.branch orelse if (top != null) git.branch(app.gpa, app.io, worktree, app.environ) else null;

    const dd_root = try derived.root(app.gpa, app.io, app.environ);
    var folders: std.ArrayList(Folder) = .empty;
    const nested: []const []const u8 = if (top != null) try nestedIn(app, worktree) else &.{};
    for (try derived.forWorktree(app.gpa, app.io, try derived.list(app.gpa, app.io, dd_root), worktree)) |entry| {
        if (insideAny(app.gpa, nested, entry.workspace_path)) continue;
        try folders.append(app.gpa, .{ .kind = "standard", .name = entry.name, .path = entry.path, .workspace = entry.workspace_path });
    }
    if (present) {
        if (try derived.insideWorktree(app.gpa, app.io, worktree, settings.user(app.environ))) |entry| {
            try folders.append(app.gpa, .{ .kind = "workspace_relative", .name = entry.name, .path = entry.path, .workspace = entry.workspace_path });
        }
    }

    const records = try record.list(app.gpa, app.io, try cacheOf(app));
    const bases: ?[]const []const u8 = if (main) |m| try record.namesOf(app.gpa, records, m) else null;
    var sims: ?[]Simulator = &.{};
    if (bases != null and bases.?.len > 0) {
        if (branch) |b| {
            sims = try branchSimulators(app, opts, records, bases.?, main.?, b);
            if (sims == null) app.ui.warn("Could not list the simulators (xcrun simctl list devices failed), so none is touched.", .{});
        } else if (top == null) {
            app.ui.hint("The worktree is gone and no --branch was given, so no simulator is touched.", .{});
        }
    }

    try measure(app, folders.items, sims);
    var reclaimed: u64 = 0;
    if (!opts.dry_run) reclaimed = try removeAll(app, opts, worktree, dd_root, folders.items, sims);

    const result: Forgotten = .{
        .dry_run = opts.dry_run,
        .worktree = worktree,
        .repository = main,
        .branch = branch,
        .simulator_names = bases,
        .derived_data = folders.items,
        .simulators = sims,
        .total_bytes = total(folders.items, sims),
        .reclaimed_bytes = reclaimed,
    };
    if (opts.json) return emit(app, result);
    tell(app, opts, folders.items, sims, result.total_bytes, reclaimed, "the worktree's build data and simulators");
}

fn nestedIn(app: app_mod.App, worktree: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (git.worktrees(app.gpa, app.io, worktree, app.environ) orelse &.{}) |root| {
        if (disk.isInside(app.gpa, worktree, root)) try out.append(app.gpa, root);
    }
    return out.items;
}

fn insideAny(gpa: std.mem.Allocator, roots: []const []const u8, path: []const u8) bool {
    for (roots) |root| {
        if (disk.isInside(gpa, root, path)) return true;
    }
    return false;
}

fn allNames(app: app_mod.App, records: []const record.Record) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    outer: for (records) |r| {
        for (out.items) |seen| if (std.mem.eql(u8, seen, r.name)) continue :outer;
        try out.append(app.gpa, r.name);
    }
    return out.items;
}

fn contains(list: []const []const u8, wanted: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, wanted)) return true;
    return false;
}

fn listDevices(app: app_mod.App, opts: Opts) ?[]const devices.Device {
    const out = exec.runWith(app.gpa, app.io, &.{ opts.tools.xcrun, "simctl", "list", "devices", "-j" }, null, app.environ) catch return null;
    if (!out.ok()) return null;
    return devices.parseDevices(app.gpa, out.stdout) catch null;
}

fn deviceFolder(device: devices.Device) ?[]const u8 {
    if (device.data_path.len == 0 or !std.mem.eql(u8, std.fs.path.basename(device.data_path), "data")) return null;
    return std.fs.path.dirname(device.data_path);
}

fn simulatorOf(device: devices.Device, owned: names.Owned, repository: ?[]const u8) Simulator {
    return .{
        .name = device.name,
        .udid = device.udid,
        .state = device.state,
        .path = deviceFolder(device),
        .repository = repository,
        .branch = owned.branch,
        .instance = owned.label,
    };
}

fn branchSimulators(app: app_mod.App, opts: Opts, records: []const record.Record, bases: []const []const u8, main: []const u8, branch: []const u8) !?[]Simulator {
    const token = try names.dashed(app.gpa, branch);
    for (git.branches(app.gpa, app.io, main, app.environ) orelse &.{}) |other| {
        if (std.mem.eql(u8, other, branch)) continue;
        if (std.mem.eql(u8, try names.dashed(app.gpa, other), token)) {
            app.ui.hint("Branches {s} and {s} name the same simulators, so neither's is touched.", .{ branch, other });
            return &.{};
        }
    }
    const listed = listDevices(app, opts) orelse return null;
    const every = try allNames(app, records);
    var out: std.ArrayList(Simulator) = .empty;
    for (listed) |device| {
        const owned = names.owner(device.name, every) orelse continue;
        if (!contains(bases, owned.base) or !std.mem.eql(u8, owned.branch, token)) continue;
        try out.append(app.gpa, simulatorOf(device, owned, main));
    }
    return out.items;
}

fn measure(app: app_mod.App, folders: []Folder, sims: ?[]Simulator) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    for (folders) |f| try paths.append(app.gpa, f.path);
    if (sims) |list| for (list) |s| if (s.path) |p| try paths.append(app.gpa, p);
    const sizes = try disk.usage(app.gpa, app.io, paths.items);
    var at: usize = 0;
    for (folders) |*f| {
        f.bytes = sizes[at];
        at += 1;
    }
    if (sims) |list| for (list) |*s| if (s.path != null) {
        s.bytes = sizes[at];
        at += 1;
    };
}

fn total(folders: []const Folder, sims: ?[]const Simulator) u64 {
    var sum: u64 = 0;
    for (folders) |f| sum += f.bytes;
    if (sims) |list| for (list) |s| {
        sum += s.bytes;
    };
    return sum;
}

fn removeAll(app: app_mod.App, opts: Opts, worktree: ?[]const u8, dd_root: []const u8, folders: []Folder, sims: ?[]Simulator) !u64 {
    var reclaimed: u64 = 0;
    for (folders) |*f| {
        removeFolder(app, worktree, dd_root, f.*) catch |err| {
            f.outcome = "failed";
            f.@"error" = @errorName(err);
            continue;
        };
        f.outcome = "deleted";
        reclaimed += f.bytes;
    }
    if (sims) |list| for (list) |*s| {
        if (removeSimulator(app, opts, s.*)) |why| {
            s.outcome = "failed";
            s.@"error" = why;
            continue;
        }
        s.outcome = "deleted";
        reclaimed += s.bytes;
    };
    return reclaimed;
}

fn removeFolder(app: app_mod.App, worktree: ?[]const u8, dd_root: []const u8, f: Folder) !void {
    if (std.mem.eql(u8, f.kind, "workspace_relative")) {
        const inside = worktree orelse return error.RefusingToDelete;
        if (!disk.isInside(app.gpa, inside, f.path)) return error.RefusingToDelete;
        return Io.Dir.cwd().deleteTree(app.io, f.path);
    }
    return derived.remove(app.io, .{ .path = f.path, .name = f.name, .workspace_path = f.workspace }, dd_root);
}

fn removeSimulator(app: app_mod.App, opts: Opts, s: Simulator) ?[]const u8 {
    if (!std.mem.eql(u8, s.state, "Shutdown")) {
        if (exec.runWith(app.gpa, app.io, &.{ opts.tools.xcrun, "simctl", "shutdown", s.udid }, null, app.environ)) |out| {
            _ = out;
        } else |_| return "xcrun could not be started";
    }
    const out = exec.runWith(app.gpa, app.io, &.{ opts.tools.xcrun, "simctl", "delete", s.udid }, null, app.environ) catch return "xcrun could not be started";
    if (out.ok()) return null;
    var lines = std.mem.splitBackwardsScalar(u8, exec.message(out), '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return "simctl delete failed";
}

fn emit(app: app_mod.App, value: anytype) void {
    const body = std.json.Stringify.valueAlloc(app.gpa, value, .{ .whitespace = .indent_2 }) catch return;
    app.ui.payload("{s}\n", .{body});
    app.ui.flush();
}

fn tell(app: app_mod.App, opts: Opts, folders: []const Folder, sims: ?[]const Simulator, sum: u64, reclaimed: u64, what: []const u8) void {
    const list = sims orelse &.{};
    if (folders.len == 0 and list.len == 0) {
        app.ui.success("Nothing to forget.", .{});
        return;
    }
    if (opts.dry_run) {
        var width: usize = 0;
        for (folders) |f| width = @max(width, sizeText(app.gpa, f.bytes).len);
        for (list) |s| width = @max(width, sizeText(app.gpa, s.bytes).len);
        for (folders) |f| {
            const size = sizeText(app.gpa, f.bytes);
            app.ui.info("{s}{s}  DerivedData  {s}  {s}", .{ blanks(app.gpa, width - size.len), size, f.name, disk.abbreviate(app.gpa, app.environ, f.workspace) });
        }
        for (list) |s| {
            const size = sizeText(app.gpa, s.bytes);
            app.ui.info("{s}{s}  simulator    {s}  ({s})", .{ blanks(app.gpa, width - size.len), size, s.name, s.state });
        }
        app.ui.info("{f} in {s} would go.", .{ ui.bold(sizeText(app.gpa, sum)), what });
        app.ui.hint("Nothing removed — re-run with --yes to remove it.", .{});
        return;
    }
    for (folders) |f| {
        if (f.@"error") |why| {
            app.ui.warn("Could not remove {s}: {s}", .{ f.name, why });
        } else app.ui.success("Removed DerivedData {s} {f}", .{ f.name, ui.yellow(std.fmt.allocPrint(app.gpa, "({s})", .{sizeText(app.gpa, f.bytes)}) catch "") });
    }
    for (list) |s| {
        if (s.@"error") |why| {
            app.ui.warn("Could not delete simulator {s}: {s}", .{ s.name, why });
        } else app.ui.success("Deleted simulator {s} {f}", .{ s.name, ui.yellow(std.fmt.allocPrint(app.gpa, "({s})", .{sizeText(app.gpa, s.bytes)}) catch "") });
    }
    app.ui.success("Reclaimed {f}.", .{ui.bold(sizeText(app.gpa, reclaimed))});
}

fn sizeText(gpa: std.mem.Allocator, value: u64) []const u8 {
    return std.fmt.allocPrint(gpa, "{f}", .{ui.bytes(value)}) catch "";
}

fn blanks(gpa: std.mem.Allocator, n: usize) []const u8 {
    const out = gpa.alloc(u8, n) catch return "";
    @memset(out, ' ');
    return out;
}

const Repository = struct {
    main: ?[]const u8,
    names: []const []const u8,
};

fn forgetOrphans(app: app_mod.App, mode: refusal.Mode, opts: Opts) !void {
    const dd_root = try derived.root(app.gpa, app.io, app.environ);
    const listed = try derived.list(app.gpa, app.io, dd_root);
    var folders: std.ArrayList(Folder) = .empty;
    for (try derived.orphans(app.gpa, app.io, listed)) |entry| {
        try folders.append(app.gpa, .{ .kind = "standard", .name = entry.name, .path = entry.path, .workspace = entry.workspace_path });
    }

    const records = try record.list(app.gpa, app.io, try cacheOf(app));
    const every = try allNames(app, records);
    var sims: ?[]Simulator = &.{};
    var sims_scanned: ?usize = 0;
    if (every.len > 0) {
        if (listDevices(app, opts)) |found| {
            sims_scanned = found.len;
            sims = try goneBranchSimulators(app, records, every, found);
        } else {
            sims = null;
            sims_scanned = null;
            app.ui.warn("Could not list the simulators (xcrun simctl list devices failed), so none is touched.", .{});
        }
    }

    try measure(app, folders.items, sims);
    std.mem.sort(Folder, folders.items, {}, biggerFolder);
    if (sims) |list| std.mem.sort(Simulator, list, {}, biggerSimulator);

    var picked_folders = folders.items;
    var picked_sims = sims;
    if (opts.paths.len > 0) {
        const chosen = try only(app, mode, folders.items, sims orelse &.{}, opts.paths);
        picked_folders = chosen.folders;
        picked_sims = if (sims != null) chosen.sims else null;
    }

    var reclaimed: u64 = 0;
    if (!opts.dry_run) reclaimed = try removeAll(app, opts, null, dd_root, picked_folders, picked_sims);

    const result: Orphaned = .{
        .dry_run = opts.dry_run,
        .derived_data_root = dd_root,
        .scanned = .{ .derived_data = listed.len, .simulators = sims_scanned },
        .simulator_names = every,
        .derived_data = picked_folders,
        .simulators = picked_sims,
        .total_bytes = total(picked_folders, picked_sims),
        .reclaimed_bytes = reclaimed,
    };
    if (opts.json) return emit(app, result);
    tell(app, opts, picked_folders, picked_sims, result.total_bytes, reclaimed, "build data and simulators nothing uses any more");
}

fn biggerFolder(_: void, a: Folder, b: Folder) bool {
    return a.bytes > b.bytes;
}

fn biggerSimulator(_: void, a: Simulator, b: Simulator) bool {
    return a.bytes > b.bytes;
}

const Chosen = struct {
    folders: []Folder,
    sims: []Simulator,
};

fn only(app: app_mod.App, mode: refusal.Mode, folders: []const Folder, sims: []const Simulator, wanted: []const []const u8) !Chosen {
    var out_folders: std.ArrayList(Folder) = .empty;
    var out_sims: std.ArrayList(Simulator) = .empty;
    for (wanted) |raw| {
        const name = if (raw.len > 1) std.mem.trimEnd(u8, raw, "/") else raw;
        const folder: ?Folder = for (folders) |f| {
            if (std.mem.eql(u8, f.path, name)) break f;
        } else null;
        if (folder) |f| {
            try out_folders.append(app.gpa, f);
            continue;
        }
        const sim: ?Simulator = for (sims) |s| {
            if (std.mem.eql(u8, s.udid, name) or (s.path != null and std.mem.eql(u8, s.path.?, name))) break s;
        } else null;
        if (sim) |s| {
            try out_sims.append(app.gpa, s);
            continue;
        }
        const offered = try app.gpa.alloc(refusal.Option, folders.len + sims.len);
        for (folders, 0..) |f, i| offered[i] = .{ .value = f.path, .label = f.name };
        for (sims, 0..) |s, i| offered[folders.len + i] = .{ .value = s.udid, .label = s.name };
        return refusal.refuse(app, mode, "target_not_found", "{s} is not one of the orphaned DerivedData folders or simulators pfxrun found — it is left alone.", .{raw}, .{ .flag = null, .options = offered });
    }
    return .{ .folders = out_folders.items, .sims = out_sims.items };
}

fn goneBranchSimulators(app: app_mod.App, records: []const record.Record, every: []const []const u8, listed: []const devices.Device) ![]Simulator {
    var repositories: std.ArrayList(Repository) = .empty;
    var known: std.ArrayList([]const u8) = .empty;
    var unknown: std.ArrayList([]const u8) = .empty;
    for (every) |base| {
        var live: std.ArrayList([]const u8) = .empty;
        var doubt = false;
        var first: ?[]const u8 = null;
        var shared = false;
        for (records) |r| {
            if (!std.mem.eql(u8, r.name, base)) continue;
            if (first != null) shared = true;
            if (first == null) first = r.main;
            switch (disk.presence(app.io, r.main)) {
                .missing => continue,
                .unknown => doubt = true,
                .present => {
                    const found = git.branches(app.gpa, app.io, r.main, app.environ) orelse &.{};
                    if (found.len == 0) doubt = true;
                    for (found) |b| try live.append(app.gpa, try names.dashed(app.gpa, b));
                },
            }
        }
        if (doubt) {
            try unknown.append(app.gpa, base);
            continue;
        }
        try known.append(app.gpa, base);
        try repositories.append(app.gpa, .{ .main = if (shared) null else first, .names = live.items });
    }

    var out: std.ArrayList(Simulator) = .empty;
    for (listed) |device| {
        if (!device.shut_down) continue;
        const owned = names.owner(device.name, every) orelse continue;
        if (contains(unknown.items, owned.base)) continue;
        const at = for (known.items, 0..) |base, i| {
            if (std.mem.eql(u8, base, owned.base)) break i;
        } else continue;
        if (contains(repositories.items[at].names, owned.branch)) continue;
        try out.append(app.gpa, simulatorOf(device, owned, repositories.items[at].main));
    }
    return out.items;
}

const sync = @import("../slot/sync.zig");
const blob: [4096]u8 = @splat('x');

const Bench = struct {
    arena: std.mem.Allocator,
    io: Io,
    base: []const u8,
    environ: std.process.Environ.Map,
    main: []const u8 = "",
    worktree: []const u8 = "",
    out_buf: [32 * 1024]u8 = undefined,
    err_buf: [32 * 1024]u8 = undefined,
    out: Io.Writer = undefined,
    err: Io.Writer = undefined,

    fn init(self: *Bench, arena: std.mem.Allocator, io: Io, base: []const u8) !void {
        self.* = .{ .arena = arena, .io = io, .base = base, .environ = .init(arena) };
        try self.environ.put("PATH", "/usr/bin:/bin");
        try self.environ.put("HOME", try self.path("home"));
        try self.environ.put("USER", "me");
        try self.environ.put("PFXRUN_DERIVED_DATA", try self.path("dd"));
        try self.environ.put("GIT_CEILING_DIRECTORIES", base);
        try Io.Dir.cwd().createDirPath(io, try self.path("dd"));
        try self.write("devices.json", "{\"devices\":{}}");
        try self.write("xcrun",
            \\#!/bin/sh
            \\here=$(dirname "$0")
            \\echo "$*" >> "$here/xcrun.log"
            \\case "$2" in
            \\  list) cat "$here/devices.json" ;;
            \\  delete)
            \\    if [ -f "$here/refuse-$3" ]; then
            \\      echo "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):" >&2
            \\      echo "Unable to delete a device in the current state: Booted." >&2
            \\      exit 1
            \\    fi
            \\    rm -rf "$here/sims/$3" ;;
            \\esac
            \\
        );
        try Io.Dir.cwd().setFilePermissions(io, try self.path("xcrun"), .fromMode(0o755), .{});
    }

    fn path(self: *Bench, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.base, sub });
    }

    fn write(self: *Bench, sub: []const u8, data: []const u8) !void {
        const at = try self.path(sub);
        try Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(at).?);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = at, .data = data });
    }

    fn app(self: *Bench) app_mod.App {
        self.out = .fixed(&self.out_buf);
        self.err = .fixed(&self.err_buf);
        return .{ .gpa = self.arena, .io = self.io, .environ = &self.environ, .ui = .{ .io = self.io, .out = &self.out, .err = &self.err } };
    }

    fn opts(self: *Bench, given: Opts) !Opts {
        var with = given;
        with.tools = .{ .xcrun = try self.path("xcrun") };
        if (with.cwd == null) with.cwd = self.base;
        return with;
    }

    fn said(self: *Bench) ![]const u8 {
        return std.mem.concat(self.arena, u8, &.{ self.out.buffered(), self.err.buffered() });
    }

    fn calls(self: *Bench) []const u8 {
        return Io.Dir.cwd().readFileAlloc(self.io, self.path("xcrun.log") catch return "", self.arena, .limited(64 << 10)) catch "";
    }

    fn repo(self: *Bench) !void {
        self.main = try self.path("app");
        self.worktree = try self.path("app.worktrees/fix-login");
        try self.write("app/Acme.xcodeproj/project.pbxproj", "// !$*UTF8*$!\n");
        try self.write("app/.gitignore", "DerivedData/\nxcuserdata/\n");
        try sync.runGitForTest(self.arena, self.io, self.base, &.{ "init", "-q", "-b", "main", "app" });
        try sync.runGitForTest(self.arena, self.io, self.main, &.{ "add", ".gitignore", "Acme.xcodeproj" });
        try sync.runGitForTest(self.arena, self.io, self.main, &.{ "commit", "-q", "-m", "init" });
        try sync.runGitForTest(self.arena, self.io, self.main, &.{ "worktree", "add", "-q", self.worktree, "-b", "fix/login" });
        try sync.runGitForTest(self.arena, self.io, self.main, &.{ "branch", "fix-login-2" });
    }

    fn folder(self: *Bench, name: []const u8, workspace: []const u8) !void {
        const at = try std.fs.path.join(self.arena, &.{ self.base, "dd", name });
        try derived.writeForTest(self.arena, self.io, at, workspace);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = try std.fs.path.join(self.arena, &.{ at, "Build.db" }), .data = &blob });
    }

    fn device(self: *Bench, udid: []const u8, name: []const u8, state: []const u8) ![]const u8 {
        try self.write(try std.fmt.allocPrint(self.arena, "sims/{s}/data/blob", .{udid}), &blob);
        return std.fmt.allocPrint(self.arena, "{{\"udid\":\"{s}\",\"name\":\"{s}\",\"state\":\"{s}\",\"isAvailable\":true,\"dataPath\":\"{s}/sims/{s}/data\"}}", .{ udid, name, state, self.base, udid });
    }

    fn devices(self: *Bench, listed: []const []const u8) !void {
        const joined = try std.mem.join(self.arena, ",", listed);
        try self.write("devices.json", try std.fmt.allocPrint(self.arena, "{{\"devices\":{{\"com.apple.CoreSimulator.SimRuntime.iOS-26-0\":[{s}]}}}}", .{joined}));
    }

    fn remember(self: *Bench, main: []const u8, name: []const u8) !void {
        try record.write(self.arena, self.io, try sim_cmd.cacheDir(self.arena, try self.path("home")), main, name);
    }

    fn ws(self: *Bench, root: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ root, "Acme.xcodeproj" });
    }
};

const Answer = struct {
    dry_run: bool,
    worktree: []const u8,
    repository: ?[]const u8,
    branch: ?[]const u8,
    simulator_names: ?[]const []const u8,
    derived_data: []const Folder,
    simulators: ?[]const Simulator,
    total_bytes: u64,
    reclaimed_bytes: u64,
};

const OrphanAnswer = struct {
    dry_run: bool,
    derived_data_root: []const u8,
    scanned: Scanned,
    simulator_names: []const []const u8,
    derived_data: []const Folder,
    simulators: ?[]const Simulator,
    total_bytes: u64,
    reclaimed_bytes: u64,
};

fn names_of(arena: std.mem.Allocator, sims: ?[]const Simulator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (sims orelse &.{}) |s| {
        try out.appendSlice(arena, s.name);
        try out.append(arena, '|');
    }
    return out.items;
}

fn setUpWorktree(b: *Bench) !void {
    try b.repo();
    try b.folder("Acme-wt", try b.ws(b.worktree));
    try b.folder("Acme-main", try b.ws(b.main));
    try b.folder("Acme-next", try b.ws(try b.path("app.worktrees/fix-login-2")));
    try settings.write(b.arena, b.io, try b.ws(b.worktree), "me", "WorkspaceRelativePath", "DerivedData");
    try b.write("app.worktrees/fix-login/DerivedData/Acme/Build/Intermediates.noindex/blob", &blob);
    try b.remember(b.main, "Acme live");
    try b.devices(&.{
        try b.device("U-APP", "Acme live", "Shutdown"),
        try b.device("U-WT", "Acme live fix-login", "Booted"),
        try b.device("U-WT2", "Acme live fix-login second", "Shutdown"),
        try b.device("U-TPL", "Acme live: template", "Shutdown"),
        try b.device("U-NEXT", "Acme live fix-login-2", "Shutdown"),
        try b.device("U-MAIN", "Acme live main", "Shutdown"),
        try b.device("U-OTHER", "Other app fix-login", "Shutdown"),
    });
}

test "forget lists a worktree's DerivedData, in Xcode's root and inside it, and the simulators sim made for its branch, and nothing of the main checkout, another branch or the template" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    try setUpWorktree(&b);
    const nested = try b.path("app.worktrees/fix-login/.worktrees/spike");
    try sync.runGitForTest(arena, io, b.main, &.{ "worktree", "add", "-q", nested, "-b", "spike" });
    try b.folder("Acme-spike", try b.ws(nested));

    try run(b.app(), try b.opts(.{ .worktree = b.worktree, .dry_run = true, .json = true }));
    const answer = try std.json.parseFromSliceLeaky(Answer, arena, b.out.buffered(), .{});
    try std.testing.expectEqualStrings(b.worktree, answer.worktree);
    try std.testing.expectEqualStrings(b.main, answer.repository.?);
    try std.testing.expectEqualStrings("fix/login", answer.branch.?);
    if (answer.derived_data.len != 2) {
        std.debug.print("{d} DerivedData folders were listed: the one of the worktree nested inside it belongs to that worktree, which lives on\n", .{answer.derived_data.len});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("standard", answer.derived_data[0].kind);
    try std.testing.expectEqualStrings("Acme-wt", answer.derived_data[0].name);
    try std.testing.expectEqualStrings("workspace_relative", answer.derived_data[1].kind);
    try std.testing.expectEqualStrings(try b.path("app.worktrees/fix-login/DerivedData"), answer.derived_data[1].path);
    const listed = try names_of(arena, answer.simulators);
    if (!std.mem.eql(u8, listed, "Acme live fix-login|Acme live fix-login second|")) {
        std.debug.print("the worktree's simulators were {s}: only the branch's own and its second one belong to it\n", .{listed});
        return error.TestUnexpectedResult;
    }
    const second = answer.simulators.?[1];
    try std.testing.expectEqualStrings("fix-login", second.branch);
    try std.testing.expectEqualStrings("second", second.instance.?);
    try std.testing.expectEqualStrings(try b.path("sims/U-WT2"), second.path.?);
    try std.testing.expectEqualStrings("Booted", answer.simulators.?[0].state);
    for (answer.derived_data) |f| try std.testing.expect(f.bytes > 0 and std.mem.eql(u8, f.outcome, "would_delete"));
    for (answer.simulators.?) |s| try std.testing.expect(s.bytes > 0);
    try std.testing.expectEqual(answer.derived_data[0].bytes + answer.derived_data[1].bytes + answer.simulators.?[0].bytes + answer.simulators.?[1].bytes, answer.total_bytes);
    try std.testing.expectEqual(@as(u64, 0), answer.reclaimed_bytes);
    try std.testing.expectEqualStrings("simctl list devices -j\n", b.calls());

    try run(b.app(), try b.opts(.{ .worktree = b.worktree, .dry_run = true }));
    const text = try b.said();
    for ([_][]const u8{ "DerivedData  Acme-wt", "DerivedData  DerivedData", "simulator    Acme live fix-login  (Booted)", "would go.", "--yes" }) |line| {
        if (std.mem.indexOf(u8, text, line) == null) {
            std.debug.print("the dry run did not say \"{s}\":\n{s}\n", .{ line, text });
            return error.TestUnexpectedResult;
        }
    }
}

test "--yes shuts a booted simulator down before deleting it, removes each folder, and a removal that fails is reported without stopping the rest" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    try setUpWorktree(&b);
    try b.write("refuse-U-WT2", "");

    try run(b.app(), try b.opts(.{ .worktree = b.worktree, .yes = true, .json = true }));
    const answer = try std.json.parseFromSliceLeaky(Answer, arena, b.out.buffered(), .{});
    try std.testing.expectEqualStrings(
        "simctl list devices -j\nsimctl shutdown U-WT\nsimctl delete U-WT\nsimctl delete U-WT2\n",
        b.calls(),
    );
    for (answer.derived_data) |f| try std.testing.expectEqualStrings("deleted", f.outcome);
    try std.testing.expectEqualStrings("deleted", answer.simulators.?[0].outcome);
    try std.testing.expectEqualStrings("failed", answer.simulators.?[1].outcome);
    try std.testing.expectEqualStrings("Unable to delete a device in the current state: Booted.", answer.simulators.?[1].@"error".?);
    try std.testing.expectEqual(answer.total_bytes - answer.simulators.?[1].bytes, answer.reclaimed_bytes);

    try std.testing.expect(disk.presence(io, try b.path("dd/Acme-wt")) == .missing);
    try std.testing.expect(disk.presence(io, try b.path("app.worktrees/fix-login/DerivedData")) == .missing);
    try std.testing.expect(disk.presence(io, try b.path("app.worktrees/fix-login/Acme.xcodeproj")) == .present);
    for ([_][]const u8{ "dd/Acme-main", "dd/Acme-next" }) |kept| {
        if (disk.presence(io, try b.path(kept)) != .present) {
            std.debug.print("{s} was removed with the worktree, yet it belongs to another checkout\n", .{kept});
            return error.TestUnexpectedResult;
        }
    }
}

test "a worktree whose folder is gone is forgotten by its path and the branch it is given, and without the branch no simulator is touched" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    try setUpWorktree(&b);
    try sync.runGitForTest(arena, io, b.main, &.{ "worktree", "remove", "--force", b.worktree });

    try run(b.app(), try b.opts(.{ .worktree = b.worktree, .branch = "fix/login", .dry_run = true, .json = true, .cwd = b.main }));
    const answer = try std.json.parseFromSliceLeaky(Answer, arena, b.out.buffered(), .{});
    try std.testing.expectEqualStrings(b.main, answer.repository.?);
    try std.testing.expectEqual(@as(usize, 1), answer.derived_data.len);
    try std.testing.expectEqualStrings("Acme-wt", answer.derived_data[0].name);
    try std.testing.expectEqualStrings("Acme live fix-login|Acme live fix-login second|", try names_of(arena, answer.simulators));

    try Io.Dir.cwd().deleteFile(io, try b.path("xcrun.log"));
    try run(b.app(), try b.opts(.{ .worktree = b.worktree, .dry_run = true, .json = true, .cwd = b.main }));
    const unnamed = try std.json.parseFromSliceLeaky(Answer, arena, b.out.buffered(), .{});
    try std.testing.expect(unnamed.branch == null);
    try std.testing.expectEqual(@as(usize, 0), unnamed.simulators.?.len);
    try std.testing.expectEqualStrings("", b.calls());
    try std.testing.expect(std.mem.indexOf(u8, b.err.buffered(), "no --branch") != null);
}

test "with no record of the repository's simulators forget touches none, two branches that name the same simulator keep it, and the main checkout is refused" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    try setUpWorktree(&b);
    try Io.Dir.cwd().deleteTree(io, try b.path("home"));

    try run(b.app(), try b.opts(.{ .worktree = b.worktree, .dry_run = true, .json = true }));
    const unrecorded = try std.json.parseFromSliceLeaky(Answer, arena, b.out.buffered(), .{});
    try std.testing.expectEqual(@as(usize, 0), unrecorded.simulator_names.?.len);
    try std.testing.expectEqual(@as(usize, 0), unrecorded.simulators.?.len);
    if (b.calls().len != 0) {
        std.debug.print("simctl was called with no record of the repository's simulator names: {s}\n", .{b.calls()});
        return error.TestUnexpectedResult;
    }

    try b.remember(b.main, "Acme live");
    try sync.runGitForTest(arena, io, b.main, &.{ "branch", "fix-login" });
    try run(b.app(), try b.opts(.{ .worktree = b.worktree, .yes = true, .json = true }));
    const shared = try std.json.parseFromSliceLeaky(Answer, arena, b.out.buffered(), .{});
    try std.testing.expectEqual(@as(usize, 0), shared.simulators.?.len);
    try std.testing.expect(std.mem.indexOf(u8, b.calls(), "delete") == null);

    try std.testing.expectError(error.Failed, run(b.app(), try b.opts(.{ .worktree = b.main, .yes = true, .json = true })));
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "main_checkout") != null);
    try std.testing.expect(disk.presence(io, try b.path("dd/Acme-main")) == .present);

    try std.testing.expectError(error.Failed, run(b.app(), try b.opts(.{ .worktree = b.worktree, .json = true })));
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "confirmation_required") != null);
    try std.testing.expectError(error.Failed, run(b.app(), try b.opts(.{ .dry_run = true, .json = true })));
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "target_missing") != null);
}

test "--orphans lists DerivedData whose workspace is gone and shut-down simulators of recorded repositories whose branch is gone, and nothing still in use or in doubt" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    try b.repo();
    try b.folder("Acme-main", try b.ws(b.main));
    try b.folder("Acme-wt", try b.ws(b.worktree));
    try b.folder("Acme-gone", try b.ws(try b.path("app.worktrees/old-thing")));
    try b.remember(b.main, "Acme live");
    try b.remember(try b.path("vanished"), "Gone app");
    try b.write("loose/README", "");
    try b.remember(try b.path("loose"), "Loose app");
    try b.devices(&.{
        try b.device("U-APP", "Acme live", "Shutdown"),
        try b.device("U-WT", "Acme live fix-login", "Shutdown"),
        try b.device("U-OLD", "Acme live old-thing", "Shutdown"),
        try b.device("U-OLD2", "Acme live old-thing second", "Booted"),
        try b.device("U-TPL", "Acme live: template", "Shutdown"),
        try b.device("U-VAN", "Gone app main", "Shutdown"),
        try b.device("U-LOOSE", "Loose app old-thing", "Shutdown"),
        try b.device("U-OTHER", "Other app old-thing", "Shutdown"),
    });

    try run(b.app(), try b.opts(.{ .orphans = true, .dry_run = true, .json = true }));
    const answer = try std.json.parseFromSliceLeaky(OrphanAnswer, arena, b.out.buffered(), .{});
    try std.testing.expectEqualStrings(try b.path("dd"), answer.derived_data_root);
    try std.testing.expectEqual(@as(usize, 3), answer.scanned.derived_data);
    try std.testing.expectEqual(@as(usize, 8), answer.scanned.simulators.?);
    try std.testing.expectEqual(@as(usize, 1), answer.derived_data.len);
    try std.testing.expectEqualStrings("Acme-gone", answer.derived_data[0].name);
    var picked: [2][]const u8 = .{ "", "" };
    if (answer.simulators.?.len != 2) {
        std.debug.print("orphaned simulators were {s}: only a shut-down one of a gone branch, or of a gone repository, is an orphan\n", .{try names_of(arena, answer.simulators)});
        return error.TestUnexpectedResult;
    }
    for (answer.simulators.?, 0..) |s, i| picked[i] = s.name;
    std.mem.sort([]const u8, &picked, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    try std.testing.expectEqualStrings("Acme live old-thing", picked[0]);
    try std.testing.expectEqualStrings("Gone app main", picked[1]);
    for (answer.simulators.?) |s| {
        if (std.mem.eql(u8, s.name, "Acme live old-thing")) try std.testing.expectEqualStrings(b.main, s.repository.?);
    }

    try std.testing.expectError(error.Failed, run(b.app(), try b.opts(.{ .orphans = true, .yes = true, .json = true, .paths = &.{"U-WT"} })));
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "target_not_found") != null);
    try std.testing.expect(std.mem.indexOf(u8, b.calls(), "delete") == null);

    try run(b.app(), try b.opts(.{ .orphans = true, .yes = true, .json = true, .paths = &.{"U-OLD"} }));
    const removed = try std.json.parseFromSliceLeaky(OrphanAnswer, arena, b.out.buffered(), .{});
    try std.testing.expectEqual(@as(usize, 0), removed.derived_data.len);
    try std.testing.expectEqual(@as(usize, 1), removed.simulators.?.len);
    try std.testing.expectEqualStrings("deleted", removed.simulators.?[0].outcome);
    try std.testing.expect(std.mem.indexOf(u8, b.calls(), "simctl delete U-OLD\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, b.calls(), "simctl delete U-VAN") == null);
    try std.testing.expect(disk.presence(io, try b.path("dd/Acme-gone")) == .present);

    try run(b.app(), try b.opts(.{ .orphans = true, .yes = true, .json = true, .paths = &.{try b.path("dd/Acme-gone/")} }));
    try std.testing.expect(disk.presence(io, try b.path("dd/Acme-gone")) == .missing);
    try std.testing.expect(disk.presence(io, try b.path("dd/Acme-wt")) == .present);
}
