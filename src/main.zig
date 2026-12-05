const std = @import("std");
const Io = std.Io;

const app_mod = @import("app.zig");
const build_cmd = @import("commands/build.zig");
const slots_cmd = @import("commands/slots.zig");
const ui = @import("ui.zig");

const version = "0.1.0";

const usage =
    \\Usage: pfxrun <command> [options]
    \\
    \\Runs builds in warm build slots: folders that never move, one set per repository,
    \\so Xcode and SwiftPM build incrementally from any worktree
    \\
    \\Commands:
    \\  build -- <command>...    Run a build in one of the repository's warm build slots:
    \\                           the worktree is mirrored into a folder that never moves,
    \\                           so Xcode and SwiftPM build incrementally. Output and exit
    \\                           code are the command's, with paths pointing at your
    \\                           worktree; pfxrun's own lines go to stderr. Exits 110 when
    \\                           every slot stayed busy, 114 when the mirror failed
    \\    --products <dir>       after an xcodebuild that succeeded, clone the slot's
    \\                           Build/Products into <dir>/Build/Products, replacing
    \\                           what was there; <dir> is relative to the worktree
    \\                           root and must be ignored by git. Exits 115 when the
    \\                           clone failed
    \\  slots                    The repository's build slots: which are busy, who holds
    \\                           them, and what each built last
    \\    --json                 print the slots instead of a table
    \\  slots remove <n>...|--all
    \\                           Remove build slots; a busy one is left alone
    \\    --dry-run              say which would go
    \\    -y, --yes              go ahead — without it (or --dry-run) nothing is removed
    \\    --json                 print what was (or would be) removed
    \\  slots orphans            The slots of repositories whose checkout no longer exists,
    \\                           from anywhere: folder, checkout and size, biggest first
    \\    --json                 print them instead of a table
    \\  slots remove --orphans [<path>...]
    \\                           Remove those slots — all of them, or only the folders
    \\                           named; a slot a build still holds is left alone
    \\    --dry-run              say which would go
    \\    -y, --yes              go ahead — without it (or --dry-run) nothing is removed
    \\    --json                 print what was (or would be) removed
    \\
    \\  -h, --help               show this help
    \\  -V, --version            show version
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    ui.detectColor(io, init.environ_map);

    var out_buffer: [16 * 1024]u8 = undefined;
    var err_buffer: [4 * 1024]u8 = undefined;
    var out_writer: Io.File.Writer = .initStreaming(.stdout(), io, &out_buffer);
    var err_writer: Io.File.Writer = .initStreaming(.stderr(), io, &err_buffer);

    const app: app_mod.App = .{
        .gpa = arena,
        .io = io,
        .environ = init.environ_map,
        .ui = .{
            .io = io,
            .out = &out_writer.interface,
            .err = &err_writer.interface,
        },
    };
    defer app.ui.flush();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len > 1 and eq(args[1], "build")) {
        const status = buildCommand(app, args[2..]);
        app.ui.flush();
        app.ui.err.flush() catch {};
        std.process.exit(status);
    }
    dispatch(app, args[1..]) catch |err| {
        if (err == error.Failed) {
            app.ui.flush();
            std.process.exit(1);
        }
        app.ui.fail("{s}", .{describe(err)});
        app.ui.flush();
        std.process.exit(1);
    };
}

fn dispatch(app: app_mod.App, args: []const []const u8) !void {
    if (args.len == 0) {
        app.ui.info("{s}", .{usage});
        return;
    }

    const first = args[0];
    if (eq(first, "-h") or eq(first, "--help") or eq(first, "help")) {
        app.ui.info("{s}", .{usage});
        return;
    }
    if (eq(first, "-V") or eq(first, "--version")) {
        app.ui.info("{s}", .{version});
        return;
    }
    if (eq(first, "slots")) return slotsCommand(app, args[1..]);
    if (std.mem.startsWith(u8, first, "-")) return error.UnknownOption;
    return error.UnknownCommand;
}

fn slotsCommand(app: app_mod.App, args: []const []const u8) !void {
    return slots_cmd.run(app, try slotsOpts(app.gpa, args));
}

fn slotsOpts(gpa: std.mem.Allocator, args: []const []const u8) !slots_cmd.Opts {
    var opts: slots_cmd.Opts = .{};
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    if (args.len > 0 and eq(args[0], "remove")) {
        opts.remove = true;
        i = 1;
    } else if (args.len > 0 and eq(args[0], "orphans")) {
        opts.orphans = true;
        i = 1;
    }
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--json")) {
            opts.json = true;
        } else if (opts.remove and eq(arg, "--all")) {
            opts.all = true;
        } else if (opts.remove and eq(arg, "--orphans")) {
            opts.orphans = true;
        } else if (opts.remove and (eq(arg, "--yes") or eq(arg, "-y"))) {
            opts.yes = true;
        } else if (opts.remove and eq(arg, "--dry-run")) {
            opts.dry_run = true;
        } else if (opts.remove and !std.mem.startsWith(u8, arg, "-")) {
            try words.append(gpa, arg);
        } else return error.UnknownOption;
    }
    if (opts.remove and opts.orphans) {
        if (opts.all) return error.ConflictingTargets;
        opts.paths = words.items;
        return opts;
    }
    var numbers: std.ArrayList(u32) = .empty;
    for (words.items) |word| try numbers.append(gpa, std.fmt.parseInt(u32, word, 10) catch return error.UnknownOption);
    opts.numbers = numbers.items;
    return opts;
}

fn buildCommand(app: app_mod.App, args: []const []const u8) u8 {
    switch (buildOpts(args)) {
        .opts => |opts| return build_cmd.run(app, opts),
        .wrong => |message| {
            app.ui.fail("{s}", .{message});
            return build_cmd.code.usage;
        },
    }
}

const BuildArgs = union(enum) {
    opts: build_cmd.Opts,
    wrong: []const u8,
};

fn buildOpts(args: []const []const u8) BuildArgs {
    var opts: build_cmd.Opts = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--")) {
            opts.argv = args[i + 1 ..];
            return .{ .opts = opts };
        }
        if (eq(arg, "--products")) {
            if (i + 1 >= args.len or eq(args[i + 1], "--")) return .{ .wrong = "--products needs a folder: `pfxrun build --products DerivedData -- xcodebuild …`." };
            i += 1;
            opts.products = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) return .{ .wrong = "Put `--` before the command: `pfxrun build -- xcodebuild …`." };
        opts.argv = args[i..];
        return .{ .opts = opts };
    }
    return .{ .opts = opts };
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "pfxrun build reads --products before the command, and leaves everything after -- to the command" {
    const with = buildOpts(&.{ "--products", "DerivedData", "--", "xcodebuild", "--products", "build" });
    try std.testing.expectEqualStrings("DerivedData", with.opts.products.?);
    try std.testing.expectEqual(@as(usize, 3), with.opts.argv.len);
    try std.testing.expectEqualStrings("xcodebuild", with.opts.argv[0]);

    const plain = buildOpts(&.{ "--", "xcodebuild", "build" });
    try std.testing.expect(plain.opts.products == null);
    try std.testing.expectEqual(@as(usize, 2), plain.opts.argv.len);

    try std.testing.expect(buildOpts(&.{ "--products", "--", "xcodebuild" }) == .wrong);
    try std.testing.expect(buildOpts(&.{"--products"}) == .wrong);
    if (buildOpts(&.{ "-scheme", "App", "build" }) != .wrong) {
        std.debug.print("an xcodebuild flag before -- was read as pfxrun's, so the build would run without its first arguments\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "slots remove takes slot numbers or --all, and nothing else lands in the list" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const listed = try slotsOpts(arena, &.{"--json"});
    try std.testing.expect(listed.json and !listed.remove);

    const numbered = try slotsOpts(arena, &.{ "remove", "2", "3", "--yes" });
    try std.testing.expect(numbered.remove and numbered.yes);
    try std.testing.expectEqualSlices(u32, &.{ 2, 3 }, numbered.numbers);

    const all = try slotsOpts(arena, &.{ "remove", "--all", "--dry-run" });
    try std.testing.expect(all.all and all.dry_run);

    try std.testing.expectError(error.UnknownOption, slotsOpts(arena, &.{ "remove", "two" }));
    if (slotsOpts(arena, &.{"--all"})) |_| {
        std.debug.print("--all was accepted on the slot list, where it reads as a removal that never happens\n", .{});
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "orphans are listed with `slots orphans` and removed with `slots remove --orphans`, by folder path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const listed = try slotsOpts(arena, &.{ "orphans", "--json" });
    try std.testing.expect(listed.orphans and !listed.remove and listed.json);

    const named = try slotsOpts(arena, &.{ "remove", "--orphans", "/r/App-1234abcd", "--yes" });
    try std.testing.expect(named.remove and named.orphans and named.yes);
    try std.testing.expectEqual(@as(usize, 1), named.paths.len);
    try std.testing.expectEqualStrings("/r/App-1234abcd", named.paths[0]);
    try std.testing.expectEqual(@as(usize, 0), named.numbers.len);

    try std.testing.expectError(error.ConflictingTargets, slotsOpts(arena, &.{ "remove", "--orphans", "--all" }));
    try std.testing.expectError(error.UnknownOption, slotsOpts(arena, &.{ "orphans", "--yes" }));
}

test "the version is a plain semantic version" {
    var parts = std.mem.splitScalar(u8, version, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) _ = try std.fmt.parseInt(u32, part, 10);
    try std.testing.expectEqual(@as(usize, 3), count);
}

test {
    _ = @import("app.zig");
    _ = @import("config.zig");
    _ = @import("disk.zig");
    _ = @import("exec.zig");
    _ = @import("git.zig");
    _ = @import("refusal.zig");
    _ = @import("ui.zig");
    _ = @import("commands/build.zig");
    _ = @import("commands/slots.zig");
    _ = @import("sim/config.zig");
    _ = @import("sim/defaults.zig");
    _ = @import("sim/devices.zig");
    _ = @import("sim/json.zig");
    _ = @import("sim/names.zig");
    _ = @import("sim/plist.zig");
    _ = @import("sim/report.zig");
    _ = @import("sim/services.zig");
    _ = @import("slot/acquire.zig");
    _ = @import("slot/args.zig");
    _ = @import("slot/env.zig");
    _ = @import("slot/home.zig");
    _ = @import("slot/lock.zig");
    _ = @import("slot/orphans.zig");
    _ = @import("slot/output.zig");
    _ = @import("slot/products.zig");
    _ = @import("slot/state.zig");
    _ = @import("slot/sync.zig");
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownCommand => "Unknown command. Run `pfxrun --help`.",
        error.UnknownOption => "Unknown option. Run `pfxrun --help`.",
        error.NoHomeDirectory => "HOME is not set.",
        error.ConflictingTargets => "`pfxrun slots remove` takes slot numbers, --all or --orphans — one of them.",
        else => @errorName(err),
    };
}
