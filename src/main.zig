const std = @import("std");
const Io = std.Io;

const app_mod = @import("app.zig");
const build_cmd = @import("commands/build.zig");
const forget_cmd = @import("commands/forget.zig");
const needs_cmd = @import("commands/needs.zig");
const prepare_cmd = @import("commands/prepare.zig");
const shim_cmd = @import("commands/shim.zig");
const sim_cmd = @import("commands/sim.zig");
const slots_cmd = @import("commands/slots.zig");
const test_cmd = @import("commands/test.zig");
const xcodebuild_cmd = @import("commands/xcodebuild.zig");
const ui = @import("ui.zig");

const build_options = @import("build_options");
const version = build_options.version;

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
    \\  test [-- <arg>...]       Run `swift test` in a build slot for the test targets that
    \\                           have not passed with their current sources: a target's
    \\                           digest covers its files, those of every local target it
    \\                           reaches, the manifests, Package.resolved, the Swift
    \\                           version and the arguments. Exits with swift test's code;
    \\                           126 when a manifest could not be read
    \\    --package-path <dir>   the package (default: the current folder)
    \\    --all                  run every test target, passed or not
    \\    --dry-run              say which targets would run, and run none
    \\  xcodebuild <arg>...      Run xcodebuild as if it were called directly, but in a
    \\                           warm build slot where it can be: a -derivedDataPath of
    \\                           the caller's own is taken off the call, and once a build
    \\                           succeeds the slot's Build/Products is cloned into that
    \\                           folder, or else into the one Xcode keeps for the project.
    \\                           Calls that only ask (-showBuildSettings, -list, -version,
    \\                           ...), a clean, a call outside a git repository and one
    \\                           pfxrun build would refuse run /usr/bin/xcodebuild
    \\                           directly. Exits with xcodebuild's code; 115 when the
    \\                           products could not be cloned
    \\  shim install             Write a script named xcodebuild that runs `pfxrun
    \\                           xcodebuild`, for a tool that finds it first on its PATH.
    \\                           Changes no PATH and no shell file; safe to run twice
    \\    --dir <dir>            the script's folder (default ~/.local/share/pfxrun/shim)
    \\    --json                 print {"dir", "path", "outcome"}
    \\  shim remove              Delete that script, and only if pfxrun wrote it
    \\    --dir <dir>            the script's folder (default ~/.local/share/pfxrun/shim)
    \\    --json                 print {"dir", "path", "outcome"}
    \\  needs [add|remove|set <capability>...|clear]
    \\                           What this worktree's task needs back on its simulator:
    \\                           capabilities the project's base turns off (push,
    \\                           location, ...) that `pfxrun sim --build` from here turns
    \\                           on again. Without an action, lists them and every
    \\                           capability. Kept in .pfxrun/needs, which git ignores
    \\    --checkout <dir>       the worktree (default: the one around the current folder)
    \\    --json                 print {"worktree", "file", "needs", "capabilities"}
    \\  sim --config <file>      Get an app onto an iOS simulator and launch it: pick or
    \\                           create the app's simulator, take the app from its GitHub
    \\                           release (or build it in a slot, or take a local one),
    \\                           boot, install, answer privacy prompts, write preferences,
    \\                           launch. Prints the simulator's UDID on stdout and
    \\                           progress on stderr. Exits 116-125 on its own failures
    \\                           (see the README)
    \\    --build                build the app from its checkout in a build slot instead
    \\                           of downloading its release, and run it on the branch's
    \\                           own simulator with what `pfxrun needs` lists turned on
    \\    --app <path>           install this app instead of downloading its release: a
    \\                           .app folder, or a .zip, .tar.gz or .tgz holding one
    \\    --checkout <dir>       the checkout --build builds (default: the one around
    \\                           the current folder)
    \\    --build-setting <K=V>  pass K=V to the build's xcodebuild; repeatable
    \\    --fresh                uninstall the app first, so it starts with no data
    \\    --instance <label>     run on a simulator of its own, named after <label>
    \\    --udid <udid>          run on this simulator as it is
    \\    --defaults <file>      make the app's preferences hold the keys of this JSON
    \\                           object; a null value means the key is absent
    \\    --privacy <svc>=<act>  grant, revoke or reset a privacy service for the app;
    \\                           repeatable; `tracking` answers App Tracking
    \\    --launch-env <K=V>     set K=V in the app's environment; repeatable
    \\    --json                 print the result as JSON on stdout
    \\    --events               print progress as NDJSON events on stderr
    \\  slots                    The repository's build slots: which are busy, who holds
    \\                           them, and what each built last
    \\    --size                 measure each slot and their shared compilation cache
    \\                           (takes seconds per slot of a large app)
    \\    --json                 print the slots instead of a table
    \\  slots remove <n>...|--all
    \\                           Remove build slots; a busy one is left alone. --all also
    \\                           removes their shared compilation cache
    \\    --dry-run              say which would go
    \\    -y, --yes              go ahead — without it (or --dry-run) nothing is removed
    \\    --json                 print what was (or would be) removed
    \\  slots trim               Bring the slots back under slotsSize (60 GB by default):
    \\                           remove the free slots used longest ago, never a busy one
    \\                           or the one used last. Runs by itself in the background
    \\                           after a build, at most once an hour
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
    \\  prepare <worktree>       Get a new worktree ready for Xcode: carry the main
    \\                           checkout's workspace-relative DerivedData setting into
    \\                           it and clone its resolved Swift packages in (APFS), so
    \\                           Xcode and xcodebuild resolve nothing again. Safe to run
    \\                           twice; a missing donor is a note, not a failure
    \\    --json                 print what was done instead of lines
    \\  forget <worktree>        Remove the build state that belongs to a worktree: its
    \\                           DerivedData, in Xcode's root and inside it, and the
    \\                           simulators `pfxrun sim --build` made for its branch
    \\    --branch <name>        the worktree's branch, when its folder is already gone
    \\    --dry-run              say what would go
    \\    -y, --yes              go ahead — without it (or --dry-run) nothing is removed
    \\    --json                 print what was (or would be) removed
    \\  forget --orphans [<path>|<udid>...]
    \\                           Remove the DerivedData of workspaces that no longer
    \\                           exist and the shut-down simulators of branches that are
    \\                           gone — all of them, or only the ones named
    \\    --dry-run              say what would go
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
    if (args.len > 1 and eq(args[1], "xcodebuild")) {
        const status = xcodebuildCommand(app, args[2..]);
        app.ui.flush();
        app.ui.err.flush() catch {};
        std.process.exit(status);
    }
    if (args.len > 1 and eq(args[1], "test")) {
        const status = testCommand(app, args[2..]);
        app.ui.flush();
        app.ui.err.flush() catch {};
        std.process.exit(status);
    }
    if (args.len > 1 and eq(args[1], "sim")) {
        const status = simCommand(app, args[2..]);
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
        if (build_options.commit) |commit| app.ui.info("{s}+{s}", .{ version, commit }) else app.ui.info("{s}", .{version});
        return;
    }
    if (eq(first, "slots")) return slotsCommand(app, args[1..]);
    if (eq(first, "shim")) return shim_cmd.run(app, try shimOpts(args[1..]));
    if (eq(first, "prepare")) return prepare_cmd.run(app, try prepareOpts(args[1..]));
    if (eq(first, "forget")) return forget_cmd.run(app, try forgetOpts(app.gpa, args[1..]));
    if (eq(first, "needs")) return needs_cmd.run(app, try needsOpts(app.gpa, args[1..]));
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
    } else if (args.len > 0 and eq(args[0], "trim")) {
        opts.trim = true;
        i = 1;
    }
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--json")) {
            opts.json = true;
        } else if (opts.trim and (eq(arg, "--yes") or eq(arg, "-y"))) {
            opts.yes = true;
        } else if (opts.trim and eq(arg, "--dry-run")) {
            opts.dry_run = true;
        } else if (!opts.remove and !opts.orphans and !opts.trim and eq(arg, "--size")) {
            opts.size = true;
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

fn prepareOpts(args: []const []const u8) !prepare_cmd.Opts {
    var opts: prepare_cmd.Opts = .{};
    for (args) |arg| {
        if (eq(arg, "--json")) {
            opts.json = true;
        } else if (!std.mem.startsWith(u8, arg, "-") and opts.worktree == null) {
            opts.worktree = arg;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            return error.OneWorktree;
        } else return error.UnknownOption;
    }
    return opts;
}

fn forgetOpts(gpa: std.mem.Allocator, args: []const []const u8) !forget_cmd.Opts {
    var opts: forget_cmd.Opts = .{};
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--json")) {
            opts.json = true;
        } else if (eq(arg, "--orphans")) {
            opts.orphans = true;
        } else if (eq(arg, "--yes") or eq(arg, "-y")) {
            opts.yes = true;
        } else if (eq(arg, "--dry-run")) {
            opts.dry_run = true;
        } else if (eq(arg, "--branch")) {
            if (i + 1 >= args.len or std.mem.startsWith(u8, args[i + 1], "-")) return error.MissingBranch;
            i += 1;
            opts.branch = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            try words.append(gpa, arg);
        } else return error.UnknownOption;
    }
    if (opts.orphans) {
        if (opts.branch != null) return error.ConflictingForget;
        opts.paths = words.items;
        return opts;
    }
    if (words.items.len != 1) return error.ConflictingForget;
    opts.worktree = words.items[0];
    return opts;
}

fn needsOpts(gpa: std.mem.Allocator, args: []const []const u8) !needs_cmd.Opts {
    var opts: needs_cmd.Opts = .{};
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    if (args.len > 0 and !std.mem.startsWith(u8, args[0], "-")) {
        opts.action = std.meta.stringToEnum(needs_cmd.Action, args[0]) orelse return error.NeedsAction;
        i = 1;
    }
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--json")) {
            opts.json = true;
        } else if (eq(arg, "--checkout")) {
            if (i + 1 >= args.len or std.mem.startsWith(u8, args[i + 1], "-")) return error.MissingCheckout;
            i += 1;
            opts.checkout = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            try words.append(gpa, arg);
        } else return error.UnknownOption;
    }
    const takes_words = opts.action == .set or opts.action == .add or opts.action == .remove;
    if (takes_words and words.items.len == 0) return error.NeedsWords;
    if (!takes_words and words.items.len > 0) return error.NeedsAction;
    opts.words = words.items;
    return opts;
}

fn shimOpts(args: []const []const u8) !shim_cmd.Opts {
    if (args.len == 0) return error.ShimAction;
    var opts: shim_cmd.Opts = .{ .action = std.meta.stringToEnum(shim_cmd.Action, args[0]) orelse return error.ShimAction };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--json")) {
            opts.json = true;
        } else if (eq(arg, "--dir")) {
            if (i + 1 >= args.len or std.mem.startsWith(u8, args[i + 1], "-")) return error.MissingDir;
            i += 1;
            opts.dir = args[i];
        } else return error.UnknownOption;
    }
    return opts;
}

fn xcodebuildCommand(app: app_mod.App, args: []const []const u8) u8 {
    return xcodebuild_cmd.run(app, .{ .args = args });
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

fn testCommand(app: app_mod.App, args: []const []const u8) u8 {
    switch (testOpts(args)) {
        .opts => |opts| return test_cmd.run(app, opts),
        .wrong => |message| {
            app.ui.fail("{s}", .{message});
            return build_cmd.code.usage;
        },
    }
}

const TestArgs = union(enum) {
    opts: test_cmd.Opts,
    wrong: []const u8,
};

fn testOpts(args: []const []const u8) TestArgs {
    var opts: test_cmd.Opts = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--")) {
            opts.args = args[i + 1 ..];
            return .{ .opts = opts };
        }
        if (eq(arg, "--all")) {
            opts.all = true;
        } else if (eq(arg, "--dry-run")) {
            opts.dry_run = true;
        } else if (eq(arg, "--package-path")) {
            if (i + 1 >= args.len or std.mem.startsWith(u8, args[i + 1], "-")) return .{ .wrong = "--package-path needs a folder: `pfxrun test --package-path <dir>`." };
            i += 1;
            opts.package_path = args[i];
        } else return .{ .wrong = "pfxrun test takes --package-path, --all and --dry-run; put swift test's own arguments after `--`." };
    }
    return .{ .opts = opts };
}

fn simCommand(app: app_mod.App, args: []const []const u8) u8 {
    switch (simOpts(app.gpa, args)) {
        .opts => |opts| return sim_cmd.run(app, opts),
        .wrong => |message| {
            var json = false;
            var events = false;
            for (args) |arg| {
                if (eq(arg, "--json")) json = true;
                if (eq(arg, "--events")) events = true;
            }
            return sim_cmd.refuseArgs(app, .{ .json = json, .events = events }, message);
        },
    }
}

const SimArgs = union(enum) {
    opts: sim_cmd.Opts,
    wrong: []const u8,
};

fn simOpts(gpa: std.mem.Allocator, args: []const []const u8) SimArgs {
    return simOptsOrFail(gpa, args) catch .{ .wrong = "pfxrun ran out of memory." };
}

fn simOptsOrFail(gpa: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!SimArgs {
    var opts: sim_cmd.Opts = .{};
    var privacy: std.ArrayList(sim_cmd.Privacy) = .empty;
    var launch_env: std.ArrayList(sim_cmd.Pair) = .empty;
    var build_settings: std.ArrayList(sim_cmd.Pair) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--build")) {
            opts.build = true;
        } else if (eq(arg, "--fresh")) {
            opts.fresh = true;
        } else if (eq(arg, "--json")) {
            opts.json = true;
        } else if (eq(arg, "--events")) {
            opts.events = true;
        } else if (simValueFlag(arg)) {
            if (i + 1 >= args.len or std.mem.startsWith(u8, args[i + 1], "--")) {
                return .{ .wrong = try std.fmt.allocPrint(gpa, "{s} needs a value: `pfxrun sim {s} <{s}>`.", .{ arg, arg, simValueName(arg) }) };
            }
            i += 1;
            const value = args[i];
            if (eq(arg, "--config")) {
                opts.config = value;
            } else if (eq(arg, "--app")) {
                opts.app = value;
            } else if (eq(arg, "--instance")) {
                opts.instance = value;
            } else if (eq(arg, "--udid")) {
                opts.udid = value;
            } else if (eq(arg, "--checkout")) {
                opts.checkout = value;
            } else if (eq(arg, "--defaults")) {
                opts.defaults = value;
            } else if (eq(arg, "--privacy")) {
                const pair = splitPair(value) orelse return .{ .wrong = try std.fmt.allocPrint(gpa, "--privacy {s}: write <service>=grant, <service>=revoke or <service>=reset.", .{value}) };
                const action = std.meta.stringToEnum(sim_cmd.Action, pair.value) orelse return .{ .wrong = try std.fmt.allocPrint(gpa, "--privacy {s}: the answer is grant, revoke or reset, not \"{s}\".", .{ value, pair.value }) };
                try privacy.append(gpa, .{ .service = pair.key, .action = action });
            } else if (eq(arg, "--launch-env")) {
                const pair = splitPair(value) orelse return .{ .wrong = try std.fmt.allocPrint(gpa, "--launch-env {s}: write KEY=VALUE.", .{value}) };
                try launch_env.append(gpa, pair);
            } else {
                const pair = splitPair(value) orelse return .{ .wrong = try std.fmt.allocPrint(gpa, "--build-setting {s}: write NAME=VALUE.", .{value}) };
                try build_settings.append(gpa, pair);
            }
        } else {
            return .{ .wrong = try std.fmt.allocPrint(gpa, "pfxrun sim does not take {s}; see `pfxrun --help`.", .{arg}) };
        }
    }
    opts.privacy = privacy.items;
    opts.launch_env = launch_env.items;
    opts.build_settings = build_settings.items;
    return .{ .opts = opts };
}

const sim_value_flags = [_][2][]const u8{
    .{ "--config", "file" },
    .{ "--app", "path" },
    .{ "--instance", "label" },
    .{ "--udid", "udid" },
    .{ "--checkout", "dir" },
    .{ "--defaults", "file" },
    .{ "--privacy", "service>=<grant|revoke|reset" },
    .{ "--launch-env", "KEY>=<VALUE" },
    .{ "--build-setting", "NAME>=<VALUE" },
};

fn simValueFlag(arg: []const u8) bool {
    for (sim_value_flags) |flag| if (eq(flag[0], arg)) return true;
    return false;
}

fn simValueName(arg: []const u8) []const u8 {
    for (sim_value_flags) |flag| if (eq(flag[0], arg)) return flag[1];
    return "value";
}

fn splitPair(text: []const u8) ?sim_cmd.Pair {
    const at = std.mem.indexOfScalar(u8, text, '=') orelse return null;
    if (at == 0) return null;
    return .{ .key = text[0..at], .value = text[at + 1 ..] };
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

test "pfxrun test reads its own flags before --, and hands everything after it to swift test" {
    const given = testOpts(&.{ "--package-path", "Features", "--dry-run", "--", "--parallel", "--all" });
    try std.testing.expectEqualStrings("Features", given.opts.package_path);
    try std.testing.expect(given.opts.dry_run and !given.opts.all);
    try std.testing.expectEqual(@as(usize, 2), given.opts.args.len);
    try std.testing.expectEqualStrings("--all", given.opts.args[1]);

    try std.testing.expect(testOpts(&.{"--all"}).opts.all);
    try std.testing.expect(testOpts(&.{ "--package-path", "--all" }) == .wrong);
    if (testOpts(&.{"--parallel"}) != .wrong) {
        std.debug.print("a swift test flag before -- was taken, so it would never reach swift test\n", .{});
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

    const trimmed = try slotsOpts(arena, &.{ "trim", "--yes", "--json" });
    try std.testing.expect(trimmed.trim and trimmed.yes and trimmed.json and !trimmed.remove);
    try std.testing.expect((try slotsOpts(arena, &.{ "trim", "--dry-run" })).dry_run);
    try std.testing.expectError(error.UnknownOption, slotsOpts(arena, &.{ "trim", "2" }));
    try std.testing.expectError(error.UnknownOption, slotsOpts(arena, &.{ "trim", "--size" }));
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

test "prepare takes one worktree and nothing else" {
    const prepared = try prepareOpts(&.{ "/w/fix-login", "--json" });
    try std.testing.expectEqualStrings("/w/fix-login", prepared.worktree.?);
    try std.testing.expect(prepared.json);
    try std.testing.expectError(error.OneWorktree, prepareOpts(&.{ "/w/a", "/w/b" }));
    try std.testing.expectError(error.UnknownOption, prepareOpts(&.{ "/w/a", "--yes" }));
}

test "forget takes one worktree, with its branch when it is gone, or --orphans with the folders and simulators it names" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const one = try forgetOpts(arena, &.{ "/w/fix-login", "--branch", "fix/login", "--dry-run", "--json" });
    try std.testing.expectEqualStrings("/w/fix-login", one.worktree.?);
    try std.testing.expectEqualStrings("fix/login", one.branch.?);
    try std.testing.expect(one.dry_run and one.json and !one.orphans and !one.yes);

    const orphans = try forgetOpts(arena, &.{ "--orphans", "/dd/Acme-abc", "A1B2C3D4-0000-1111-2222-333344445555", "-y" });
    try std.testing.expect(orphans.orphans and orphans.yes and orphans.worktree == null);
    try std.testing.expectEqual(@as(usize, 2), orphans.paths.len);

    try std.testing.expectError(error.MissingBranch, forgetOpts(arena, &.{ "/w/a", "--branch" }));
    try std.testing.expectError(error.ConflictingForget, forgetOpts(arena, &.{ "--orphans", "--branch", "x" }));
    if (forgetOpts(arena, &.{ "/w/a", "/w/b", "--yes" })) |_| {
        std.debug.print("two worktrees were taken by forget, which would forget the second under the first one's branch\n", .{});
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectError(error.ConflictingForget, forgetOpts(arena, &.{"--yes"}));
}

test "pfxrun sim reads --app's path as the app to install, and --app without a path is refused rather than taking the next flag for one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const given = simOpts(arena, &.{ "--config", "acme.json", "--app", "/Users/me/src/app/Acme.zip", "--json" });
    try std.testing.expectEqualStrings("/Users/me/src/app/Acme.zip", given.opts.app.?);
    try std.testing.expectEqualStrings("acme.json", given.opts.config.?);
    try std.testing.expect(given.opts.json and !given.opts.build);

    const missing = simOpts(arena, &.{ "--config", "acme.json", "--app", "--json" });
    try std.testing.expect(std.mem.indexOf(u8, missing.wrong, "--app <path>") != null);
}

test "needs lists without an action, takes add, remove and set with words and clear without, and a word alone is not an action" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const shown = try needsOpts(arena, &.{ "--checkout", "/w/fix-login", "--json" });
    try std.testing.expectEqual(needs_cmd.Action.show, shown.action);
    try std.testing.expectEqualStrings("/w/fix-login", shown.checkout.?);
    try std.testing.expect(shown.json);

    const added = try needsOpts(arena, &.{ "add", "push", "location" });
    try std.testing.expectEqual(needs_cmd.Action.add, added.action);
    try std.testing.expectEqual(@as(usize, 2), added.words.len);
    try std.testing.expectEqual(needs_cmd.Action.clear, (try needsOpts(arena, &.{"clear"})).action);

    if (needsOpts(arena, &.{"push"})) |_| {
        std.debug.print("`pfxrun needs push` was taken, though it does not say whether push is added, removed or the whole list\n", .{});
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.NeedsAction, err);
    try std.testing.expectError(error.NeedsWords, needsOpts(arena, &.{"remove"}));
    try std.testing.expectError(error.NeedsAction, needsOpts(arena, &.{ "clear", "push" }));
    try std.testing.expectError(error.MissingCheckout, needsOpts(arena, &.{ "--checkout", "--json" }));
    try std.testing.expectError(error.UnknownOption, needsOpts(arena, &.{ "add", "push", "--yes" }));
}

test "shim takes install or remove, with a folder and --json, and nothing else" {
    const installed = try shimOpts(&.{ "install", "--dir", "/Users/me/bin", "--json" });
    try std.testing.expectEqual(shim_cmd.Action.install, installed.action);
    try std.testing.expectEqualStrings("/Users/me/bin", installed.dir.?);
    try std.testing.expect(installed.json);

    const removed = try shimOpts(&.{"remove"});
    try std.testing.expectEqual(shim_cmd.Action.remove, removed.action);
    try std.testing.expect(removed.dir == null and !removed.json);

    try std.testing.expectError(error.ShimAction, shimOpts(&.{}));
    try std.testing.expectError(error.ShimAction, shimOpts(&.{"--dir"}));
    try std.testing.expectError(error.MissingDir, shimOpts(&.{ "install", "--dir" }));
    try std.testing.expectError(error.MissingDir, shimOpts(&.{ "install", "--dir", "--json" }));
    try std.testing.expectError(error.UnknownOption, shimOpts(&.{ "install", "--yes" }));
}

test "the version comes from build.zig.zon as a plain semantic version, which the release tag is named after" {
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
    _ = @import("fake_exec.zig");
    _ = @import("git.zig");
    _ = @import("refusal.zig");
    _ = @import("ui.zig");
    _ = @import("commands/build.zig");
    _ = @import("commands/forget.zig");
    _ = @import("commands/needs.zig");
    _ = @import("commands/prepare.zig");
    _ = @import("commands/shim.zig");
    _ = @import("commands/sim.zig");
    _ = @import("commands/slots.zig");
    _ = @import("commands/test.zig");
    _ = @import("commands/xcodebuild.zig");
    _ = @import("sim/config.zig");
    _ = @import("sim/defaults.zig");
    _ = @import("sim/devices.zig");
    _ = @import("sim/json.zig");
    _ = @import("sim/names.zig");
    _ = @import("sim/plist.zig");
    _ = @import("sim/record.zig");
    _ = @import("sim/report.zig");
    _ = @import("sim/services.zig");
    _ = @import("sim/capabilities.zig");
    _ = @import("sim/needs.zig");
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
    _ = @import("slot/trim.zig");
    _ = @import("swiftpm/digest.zig");
    _ = @import("swiftpm/graph.zig");
    _ = @import("swiftpm/manifest.zig");
    _ = @import("swiftpm/passed.zig");
    _ = @import("xcode/derived.zig");
    _ = @import("xcode/packages.zig");
    _ = @import("xcode/plist.zig");
    _ = @import("xcode/settings.zig");
    _ = @import("xcode/workspace.zig");
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownCommand => "Unknown command. Run `pfxrun --help`.",
        error.UnknownOption => "Unknown option. Run `pfxrun --help`.",
        error.NoHomeDirectory => "HOME is not set.",
        error.ConflictingTargets => "`pfxrun slots remove` takes slot numbers, --all or --orphans — one of them.",
        error.OneWorktree => "`pfxrun prepare` takes one worktree.",
        error.MissingBranch => "--branch needs the branch's name: `pfxrun forget <worktree> --branch <name>`.",
        error.ShimAction => "`pfxrun shim` takes install or remove: `pfxrun shim install [--dir <dir>]`.",
        error.MissingDir => "--dir needs a folder: `pfxrun shim install --dir <dir>`.",
        error.NeedsAction => "`pfxrun needs` takes add, remove or set with capabilities, or clear: `pfxrun needs add push`. Alone it lists them.",
        error.NeedsWords => "Name one capability or more: `pfxrun needs add push location`. `pfxrun needs clear` empties the list.",
        error.MissingCheckout => "--checkout needs a folder: `pfxrun needs --checkout <dir>`.",
        error.ConflictingForget => "`pfxrun forget` takes one worktree (with --branch when it is gone), or --orphans with the folders or simulators to remove.",
        else => @errorName(err),
    };
}
