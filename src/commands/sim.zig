const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const app_mod = @import("../app.zig");
const build_cmd = @import("build.zig");
const refusal = @import("../refusal.zig");
const acquire = @import("../slot/acquire.zig");
const config_mod = @import("../sim/config.zig");
const defaults_mod = @import("../sim/defaults.zig");
const devices = @import("../sim/devices.zig");
const json = @import("../sim/json.zig");
const names = @import("../sim/names.zig");
const plist = @import("../sim/plist.zig");
const record = @import("../sim/record.zig");
const report_mod = @import("../sim/report.zig");
const services = @import("../sim/services.zig");
const capabilities = @import("../sim/capabilities.zig");
const needs_mod = @import("../sim/needs.zig");

const Report = report_mod.Report;
const Step = report_mod.Step;

pub const Action = enum { grant, revoke, reset };

pub const Privacy = struct {
    service: []const u8,
    action: Action,
};

pub const Pair = struct {
    key: []const u8,
    value: []const u8,
};

pub const Tools = struct {
    xcrun: []const u8 = "xcrun",
    gh: []const u8 = "gh",
    sqlite3: []const u8 = "sqlite3",
    tar: []const u8 = "tar",
    git: []const u8 = "git",
    xcodebuild: []const u8 = "xcodebuild",
    plutil: []const u8 = "plutil",
};

pub const Timing = struct {
    install_ms: i64 = 30_000,
    defaults_ms: i64 = 30_000,
    launch_ms: i64 = 60_000,
    storekit_ms: i64 = 10_000,
    pause_ms: i64 = 500,
};

pub const Opts = struct {
    config: ?[]const u8 = null,
    build: bool = false,
    app: ?[]const u8 = null,
    fresh: bool = false,
    instance: ?[]const u8 = null,
    udid: ?[]const u8 = null,
    checkout: ?[]const u8 = null,
    defaults: ?[]const u8 = null,
    privacy: []const Privacy = &.{},
    launch_env: []const Pair = &.{},
    build_settings: []const Pair = &.{},
    json: bool = false,
    events: bool = false,
    cwd: ?[]const u8 = null,
    tools: Tools = .{},
    timing: Timing = .{},
    launchd_dir: []const u8 = "/private/var/tmp",
    runner: ?Runner = null,
    builder: ?Builder = null,
    clock: ?Clock = null,
};

pub const Clock = struct {
    context: *anyopaque,
    now: *const fn (context: *anyopaque) i64,
    pause: *const fn (context: *anyopaque, ms: i64) void,
};

pub const Runner = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, arena: Allocator, tool: Tool, args: []const []const u8, environ: *const std.process.Environ.Map) Allocator.Error!Ran,
};

pub const Builder = struct {
    context: *anyopaque,
    build: *const fn (context: *anyopaque, app: app_mod.App, opts: build_cmd.Opts) u8,
};

pub const code = struct {
    pub const usage: u8 = build_cmd.code.usage;
    pub const not_a_repository: u8 = build_cmd.code.not_a_repository;
    pub const tool_missing: u8 = build_cmd.code.tool_missing;
    pub const slots_busy: u8 = build_cmd.code.slots_busy;
    pub const sync_failed: u8 = build_cmd.code.sync_failed;
    pub const products_failed: u8 = build_cmd.code.products_failed;
    pub const input_invalid: u8 = 116;
    pub const no_simulator: u8 = 117;
    pub const simulator_failed: u8 = 118;
    pub const release_failed: u8 = 119;
    pub const build_failed: u8 = 120;
    pub const install_failed: u8 = 121;
    pub const storekit_failed: u8 = 122;
    pub const privacy_failed: u8 = 123;
    pub const defaults_failed: u8 = 124;
    pub const launch_failed: u8 = 125;
};

const Kind = struct {
    status: u8,
    name: []const u8,
};

const kinds = struct {
    const usage: Kind = .{ .status = code.usage, .name = "usage_error" };
    const not_a_repository: Kind = .{ .status = code.not_a_repository, .name = "not_a_repository" };
    const tool_missing: Kind = .{ .status = code.tool_missing, .name = "tool_missing" };
    const slots_busy: Kind = .{ .status = code.slots_busy, .name = "slots_busy" };
    const sync_failed: Kind = .{ .status = code.sync_failed, .name = "sync_failed" };
    const products_failed: Kind = .{ .status = code.products_failed, .name = "products_failed" };
    const config_invalid: Kind = .{ .status = code.input_invalid, .name = "config_invalid" };
    const defaults_invalid: Kind = .{ .status = code.input_invalid, .name = "defaults_invalid" };
    const app_invalid: Kind = .{ .status = code.input_invalid, .name = "app_invalid" };
    const needs_invalid: Kind = .{ .status = code.input_invalid, .name = "needs_invalid" };
    const no_simulator: Kind = .{ .status = code.no_simulator, .name = "no_simulator" };
    const simulator_failed: Kind = .{ .status = code.simulator_failed, .name = "simulator_failed" };
    const release_failed: Kind = .{ .status = code.release_failed, .name = "release_failed" };
    const build_failed: Kind = .{ .status = code.build_failed, .name = "build_failed" };
    const install_failed: Kind = .{ .status = code.install_failed, .name = "install_failed" };
    const storekit_failed: Kind = .{ .status = code.storekit_failed, .name = "storekit_failed" };
    const privacy_failed: Kind = .{ .status = code.privacy_failed, .name = "privacy_failed" };
    const defaults_failed: Kind = .{ .status = code.defaults_failed, .name = "defaults_failed" };
    const launch_failed: Kind = .{ .status = code.launch_failed, .name = "launch_failed" };

    fn ofBuild(status: u8) Kind {
        return switch (status) {
            code.not_a_repository => not_a_repository,
            code.tool_missing => tool_missing,
            code.slots_busy => slots_busy,
            code.sync_failed => sync_failed,
            code.products_failed => products_failed,
            else => usage,
        };
    }
};

const Failure = struct {
    kind: Kind,
    message: []const u8,
};

const Error = error{ Failed, OutOfMemory };

pub const tracking_service = "tracking";
const tracking_tcc = "kTCCServiceUserTracking";
const parallel_runs = 8;
const services_named = 5;
const missing_app_marker = "domain=NSPOSIXErrorDomain, code=2";
const storekit_group = "group.com.apple.storekit";

pub fn appMissing(stderr: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, stderr, from, missing_app_marker)) |at| {
        const end = at + missing_app_marker.len;
        if (end == stderr.len or !std.ascii.isDigit(stderr[end])) return true;
        from = end;
    }
    return false;
}

pub fn pidOf(printed: []const u8) ?i64 {
    const text = std.mem.trim(u8, printed, " \t\r\n");
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return null;
    return std.fmt.parseInt(i64, std.mem.trim(u8, text[colon + 1 ..], " "), 10) catch null;
}

pub fn productsLock(arena: Allocator, cache: []const u8, folder: []const u8) Allocator.Error![]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(folder, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..4], .lower);
    return std.fmt.allocPrint(arena, "{s}/products-{s}.lock", .{ cache, &hex });
}

pub fn unpackedFolder(arena: Allocator, cache: []const u8, archive: []const u8) Allocator.Error![]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..4], .lower);
    return std.fs.path.join(arena, &.{ cache, "local", &hex });
}

pub fn cacheDir(arena: Allocator, home: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(arena, &.{ home, "Library", "Caches", "pfxrun" });
}

pub const Tool = enum { xcrun, gh, sqlite3, tar, git, plutil };

pub const Ran = struct {
    ok: bool,
    out: []const u8,
    err: []const u8,

    fn text(self: Ran) []const u8 {
        return trim(self.out);
    }
};

const Checkout = struct {
    root: []const u8,
    main: []const u8,
    branch: []const u8,
};

const Picked = struct {
    udid: []const u8,
    name: []const u8,
    made: bool,
};

const Source = struct {
    kind: []const u8,
    commit: ?[]const u8 = null,
    repository: ?[]const u8 = null,
    release: ?[]const u8 = null,
    asset: ?[]const u8 = null,
    version: ?[]const u8 = null,
    path: ?[]const u8 = null,
};

const Got = struct {
    path: []const u8,
    source: Source,
};

const Launched = struct {
    udid: []const u8,
    simulator: []const u8,
    bundle_id: []const u8,
    app: []const u8,
    source: Source,
    fresh: bool,
    needs: ?[]const []const u8,
    pid: ?i64,
    seconds: f64,
    steps: []const report_mod.Timed,
};

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn oneLine(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const flat = try arena.dupe(u8, trim(text));
    std.mem.replaceScalar(u8, flat, '\n', ' ');
    return std.mem.trimEnd(u8, flat, ". ");
}

const Span = struct {
    ms: i64,

    pub fn format(self: Span, w: *Io.Writer) Io.Writer.Error!void {
        if (@mod(self.ms, 1000) == 0) return w.print("{d}s", .{@divTrunc(self.ms, 1000)});
        return w.print("{d}ms", .{self.ms});
    }
};

pub fn run(base: app_mod.App, opts: Opts) u8 {
    var app = base;
    app.ui.divert = true;
    var report: Report = .init(app.gpa, app.io, app.ui.err, if (opts.events) .events else .human);
    var session: Session = .{ .app = app, .opts = opts, .arena = app.gpa, .io = app.io, .report = &report };
    const launched = session.launch() catch |err| {
        session.releaseProducts();
        if (err == error.OutOfMemory) session.failure = .{ .kind = kinds.tool_missing, .message = "pfxrun ran out of memory." };
        return refuse(app, &report, opts, session.failure);
    };
    if (opts.json) {
        const text = std.json.Stringify.valueAlloc(app.gpa, launched, .{ .whitespace = .indent_2 }) catch "";
        app.ui.payload("{s}\n", .{text});
    } else {
        app.ui.payload("{s}\n", .{launched.udid});
    }
    report.info("pfxrun: launched {s}{s} on {s} ({s}) in {d:.1}s", .{
        launched.bundle_id,
        if (launched.pid) |pid| std.fmt.allocPrint(app.gpa, " (pid {d})", .{pid}) catch "" else "",
        launched.simulator,
        launched.udid,
        launched.seconds,
    });
    app.ui.flush();
    return 0;
}

pub fn refuseArgs(base: app_mod.App, opts: Opts, message: []const u8) u8 {
    var app = base;
    app.ui.divert = true;
    var report: Report = .init(app.gpa, app.io, app.ui.err, if (opts.events) .events else .human);
    return refuse(app, &report, opts, .{ .kind = kinds.usage, .message = message });
}

fn refuse(app: app_mod.App, report: *Report, opts: Opts, failure: Failure) u8 {
    if (opts.json) app.ui.payload("{s}\n", .{refusal.body(app.gpa, failure.kind.name, failure.message, null)});
    switch (report.mode) {
        .human => app.ui.fail("{s}", .{failure.message}),
        .events => report.failure(failure.kind.name, failure.message),
    }
    app.ui.flush();
    return failure.kind.status;
}

const Session = struct {
    app: app_mod.App,
    opts: Opts,
    arena: Allocator,
    io: Io,
    report: *Report,
    failure: Failure = .{ .kind = kinds.usage, .message = "" },
    home: []const u8 = "",
    cache: []const u8 = "",
    config: config_mod.Config = undefined,
    config_path: []const u8 = "",
    products_lock: ?Io.File = null,
    base_services: ?[]const []const u8 = null,
    run_services: ?[]const []const u8 = null,

    fn fail(self: *Session, kind: Kind, comptime fmt: []const u8, args: anytype) Error {
        self.failure = .{ .kind = kind, .message = try std.fmt.allocPrint(self.arena, fmt, args) };
        self.report.failed();
        return error.Failed;
    }

    fn begin(self: *Session, step: Step, comptime fmt: []const u8, args: anytype, values: anytype) void {
        self.report.begin(step, fmt, args, values);
    }

    fn end(self: *Session) void {
        self.report.end();
    }

    fn launch(self: *Session) Error!Launched {
        const opts = self.opts;
        self.home = self.app.environ.get("HOME") orelse return self.fail(kinds.usage, "HOME is not set, so neither the simulators' data nor pfxrun's cache can be found.", .{});
        self.cache = try cacheDir(self.arena, self.home);
        try self.checkOptions();
        const need: config_mod.Need = if (opts.build) .build else if (opts.app != null) .local else .release;
        self.config = switch (try config_mod.load(self.arena, self.io, self.config_path, need)) {
            .config => |found| found,
            .invalid => |message| return self.fail(kinds.config_invalid, "{s}", .{message}),
        };
        const wanted = if (opts.defaults) |file| switch (try defaults_mod.load(self.arena, self.io, file)) {
            .wanted => |found| found,
            .invalid => |message| return self.fail(kinds.defaults_invalid, "{s}", .{message}),
        } else null;
        const local = if (opts.app) |given| try self.localApp(given) else null;
        const checkout = if (opts.build) try self.located() else null;
        const needs = if (checkout) |c| try self.taskNeeds(c.root) else null;
        self.base_services = try self.config.simulator.services(self.arena);
        self.run_services = if (self.base_services) |base_list| if (needs) |words| try capabilities.without(self.arena, base_list, try capabilities.expand(self.arena, words)) else base_list else null;

        const base = self.config.simulator.name;
        if (checkout) |c| record.write(self.arena, self.io, self.cache, c.main, base) catch {};
        const branch = if (checkout) |c| c.branch else null;
        const name = if (opts.instance) |label| try names.instanceName(self.arena, base, branch, label) else try names.name(self.arena, base, branch);
        const picked = try self.chosenSimulator(name, checkout);
        const udid = picked.udid;
        const bundle = self.config.bundle_id;
        defer self.releaseProducts();
        const got = if (local) |found| found else if (checkout) |c| try self.builtApp(c, udid) else try self.downloadedApp();

        {
            self.begin(.boot, "waiting for the simulator to boot", .{}, .{ .udid = udid });
            defer self.end();
            try self.simctl(kinds.simulator_failed, &.{ "bootstatus", udid, "-b" });
        }
        if (opts.udid == null) {
            if (self.run_services) |list| try self.settleServices(udid, list);
        }
        var container: ?[]const u8 = null;
        const fresh = fresh: {
            defer self.releaseProducts();
            self.begin(.install, "installing the app", .{}, .{ .app = got.path });
            defer self.end();
            const fresh = picked.made or opts.fresh or !(try self.run(.xcrun, &.{ "simctl", "get_app_container", udid, bundle })).ok;
            if (self.config.storekit) |file| try self.placeStoreKit(udid, got.path, file);
            if (opts.fresh) try self.uninstall(udid, got.path);
            _ = try self.run(.xcrun, &.{ "simctl", "terminate", udid, bundle });
            try self.simctl(kinds.install_failed, &.{ "install", udid, got.path });
            try self.awaitInstalled(udid, .only_missing, try std.fmt.allocPrint(self.arena, "{s} was not registered on {s} within {f} of its install: run again.", .{ bundle, udid, Span{ .ms = opts.timing.install_ms } }));
            if (wanted != null) container = try self.dataContainer(udid);
            break :fresh fresh;
        };
        if (opts.privacy.len > 0) {
            self.begin(.privacy, "answering privacy prompts", .{}, .{ .answers = opts.privacy.len });
            defer self.end();
            try self.answerPrivacy(udid);
        }
        _ = try self.run(.xcrun, &.{ "simctl", "terminate", udid, bundle });
        if (wanted) |set| {
            self.begin(.defaults, "writing the app's preferences", .{}, .{ .writes = set.writes.len, .deletes = set.deletes.len });
            defer self.end();
            try self.writeDefaults(udid, container.?, set);
        }
        const pid = pid: {
            self.begin(.launch, "launching the app", .{}, .{ .bundle_id = bundle });
            defer self.end();
            break :pid try self.launchApp(udid);
        };
        return .{
            .udid = udid,
            .simulator = picked.name,
            .bundle_id = bundle,
            .app = got.path,
            .source = got.source,
            .fresh = fresh,
            .needs = needs,
            .pid = pid,
            .seconds = self.report.total(),
            .steps = self.report.timed.items,
        };
    }

    fn checkOptions(self: *Session) Error!void {
        const opts = self.opts;
        self.config_path = opts.config orelse return self.fail(kinds.usage, "Name the app's config: `pfxrun sim --config app.json`.", .{});
        if (opts.instance) |label| {
            if (!names.validLabel(label)) return self.fail(kinds.usage, "--instance {s}: a label is 1 to {d} ASCII letters and digits, and not \"{s}\".", .{ label, names.max_label, names.template_label });
            if (opts.udid != null) return self.fail(kinds.usage, "--instance and --udid both say which simulator to run on: pass one of them.", .{});
        }
        if (opts.build and opts.app != null) return self.fail(kinds.usage, "--app and --build both say where the app comes from: pass one of them.", .{});
        if (!opts.build) {
            if (opts.checkout != null) return self.fail(kinds.usage, "--checkout names the checkout --build builds; add --build or drop --checkout.", .{});
            if (opts.build_settings.len > 0) return self.fail(kinds.usage, "--build-setting goes to the build --build runs; add --build or drop --build-setting.", .{});
        }
    }

    fn located(self: *Session) Error!Checkout {
        const from = self.opts.checkout orelse self.opts.cwd orelse ".";
        const top = try self.run(.git, &.{ "-C", from, "rev-parse", "--show-toplevel" });
        if (!top.ok) return self.fail(kinds.not_a_repository, "--build builds a git checkout, and {s} is not inside one: run it in the app's checkout or name one with --checkout.", .{from});
        const root = top.text();
        const target = self.config.build.?.target();
        const project = if (std.fs.path.isAbsolute(target)) target else try std.fs.path.join(self.arena, &.{ root, target });
        if (!self.exists(project)) {
            return self.fail(kinds.config_invalid, "--build builds {s}, which has no {s} that {s} names.", .{ root, target, self.config_path });
        }
        const branch = (try self.checked(kinds.not_a_repository, .git, &.{ "-C", root, "rev-parse", "--abbrev-ref", "HEAD" })).text();
        const common = try self.run(.git, &.{ "-C", root, "rev-parse", "--path-format=absolute", "--git-common-dir" });
        const main = if (common.ok and eql(std.fs.path.basename(common.text()), ".git")) std.fs.path.dirname(common.text()) orelse root else root;
        return .{ .root = root, .main = main, .branch = branch };
    }

    fn chosenSimulator(self: *Session, name: []const u8, checkout: ?Checkout) Error!Picked {
        const base = self.config.simulator.name;
        const choice = choice: {
            self.begin(.simulator, "looking for simulator {s}", .{name}, .{ .simulator = name });
            defer self.end();
            const listed = try self.listedDevices();
            if (checkout) |c| try self.deleteLeftovers(listed, c.root, try names.name(self.arena, base, c.branch));
            if (self.opts.udid) |udid| {
                for (listed) |device| {
                    if (eql(device.udid, udid)) return .{ .udid = udid, .name = device.name, .made = false };
                }
                return self.fail(kinds.no_simulator, "There is no simulator with udid {s} (xcrun simctl list devices).", .{udid});
            }
            const runtimes = try self.checked(kinds.simulator_failed, .xcrun, &.{ "simctl", "list", "runtimes", "-j" });
            const simulator = self.config.simulator;
            const choice = devices.newest(self.arena, runtimes.out, .{ .min_ios = simulator.min_ios, .device = simulator.device, .runtime = simulator.runtime }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unreadable => return self.fail(kinds.simulator_failed, "xcrun simctl list runtimes -j printed something other than its JSON.", .{}),
                error.NoSuitableRuntime => {
                    const runtime = if (simulator.runtime) |version| try std.fmt.allocPrint(self.arena, "iOS {s} runtime", .{version}) else try std.fmt.allocPrint(self.arena, "iOS {d} or later runtime", .{simulator.min_ios});
                    const device = if (simulator.device) |type_name| try std.fmt.allocPrint(self.arena, "that supports device type \"{s}\"", .{type_name}) else "with an iPhone <N> Pro";
                    return self.fail(kinds.no_simulator, "There is no available {s} {s}: install one in Xcode, Settings, Components.", .{ runtime, device });
                },
            };
            for (listed) |device| {
                if (sameSimulator(device, name, choice) and (device.device_type.len == 0 or eql(device.device_type, choice.device_type))) return .{ .udid = device.udid, .name = name, .made = false };
            }
            for (listed) |device| {
                if (sameSimulator(device, name, choice)) try self.replaceSimulator(device, choice);
            }
            break :choice choice;
        };
        const template = try names.templateName(self.arena, base);
        const udid = self.clonedSimulator(name, template, choice) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => udid: {
                self.report.recovered();
                const reason = try oneLine(self.arena, self.failure.message);
                self.report.note(.clone_failed, "could not clone simulator {s} from template {s}: {s}; creating it instead", .{ name, template, reason }, .{ .simulator = name, .template = template, .reason = reason });
                break :udid try self.createdSimulator(name, choice);
            },
        };
        return .{ .udid = udid, .name = name, .made = true };
    }

    fn replaceSimulator(self: *Session, device: devices.Device, choice: devices.Choice) Error!void {
        if (!device.shut_down) _ = try self.run(.xcrun, &.{ "simctl", "shutdown", device.udid });
        try self.simctl(kinds.simulator_failed, &.{ "delete", device.udid });
        self.report.note(.device_changed, "deleted simulator {s}: its device type is {s}, and this run picks {s}; making it again", .{ device.name, deviceTypeName(device.device_type), choice.device_type_name }, .{ .simulator = device.name, .udid = device.udid, .from = device.device_type, .to = choice.device_type });
    }

    fn listedDevices(self: *Session) Error![]const devices.Device {
        const listed = try self.checked(kinds.simulator_failed, .xcrun, &.{ "simctl", "list", "devices", "-j" });
        return devices.parseDevices(self.arena, listed.out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unreadable => return self.fail(kinds.simulator_failed, "xcrun simctl list devices -j printed something other than its JSON.", .{}),
        };
    }

    fn createdSimulator(self: *Session, name: []const u8, choice: devices.Choice) Error![]const u8 {
        return (try self.checked(kinds.simulator_failed, .xcrun, &.{ "simctl", "create", name, choice.device_type, choice.runtime })).text();
    }

    fn clonedSimulator(self: *Session, name: []const u8, template: []const u8, choice: devices.Choice) Error![]const u8 {
        try self.makeDirectory(self.cache);
        const lock = try self.lockFile(try std.fs.path.join(self.arena, &.{ self.cache, "simulator-template.lock" }), .wait_template, "waiting for another pfxrun sim to prepare template {s}", .{template}, .{ .template = template });
        defer lock.close(self.io);
        const wanted = self.base_services;
        var found: ?devices.Device = null;
        for (try self.listedDevices()) |device| {
            if (!eql(device.name, template)) continue;
            if (found == null and try self.templateFits(device, choice, wanted)) {
                found = device;
                continue;
            }
            _ = try self.run(.xcrun, &.{ "simctl", "delete", device.udid });
        }
        const source = if (found) |device| device.udid else try self.madeTemplate(template, choice, wanted);
        if (found) |device| {
            if (!device.shut_down) _ = try self.run(.xcrun, &.{ "simctl", "shutdown", device.udid });
        }
        const udid = udid: {
            self.begin(.clone, "cloning simulator {s} from template {s}", .{ name, template }, .{ .simulator = name, .template = template });
            defer self.end();
            break :udid (try self.checked(kinds.simulator_failed, .xcrun, &.{ "simctl", "clone", source, name })).text();
        };
        if (self.run_services) |list| try self.seedServices(udid, list);
        return udid;
    }

    fn lockFile(self: *Session, path: []const u8, step: Step, comptime fmt: []const u8, args: anytype, values: anytype) Error!Io.File {
        return Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            error.WouldBlock => {
                self.begin(step, fmt, args, values);
                defer self.end();
                return Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false, .lock = .exclusive }) catch |again|
                    self.fail(kinds.simulator_failed, "The lock {s} cannot be taken: {s}.", .{ path, @errorName(again) });
            },
            else => self.fail(kinds.simulator_failed, "The lock {s} cannot be taken: {s}.", .{ path, @errorName(err) }),
        };
    }

    fn releaseProducts(self: *Session) void {
        const file = self.products_lock orelse return;
        file.close(self.io);
        self.products_lock = null;
    }

    fn templateFits(self: *Session, device: devices.Device, choice: devices.Choice, wanted: ?[]const []const u8) Error!bool {
        if (!device.available) return false;
        if (!eql(device.runtime, choice.runtime) or !eql(device.device_type, choice.device_type)) return false;
        const list = wanted orelse return true;
        const kept = (try self.launchdDisabled(device.udid)) orelse return false;
        return (try services.drift(self.arena, list, kept)).none();
    }

    fn madeTemplate(self: *Session, template: []const u8, choice: devices.Choice, wanted: ?[]const []const u8) Error![]const u8 {
        const udid = udid: {
            self.begin(.template, "creating simulator template {s}", .{template}, .{ .template = template });
            defer self.end();
            const udid = (try self.checked(kinds.simulator_failed, .xcrun, &.{ "simctl", "create", template, choice.device_type, choice.runtime })).text();
            try self.simctl(kinds.simulator_failed, &.{ "bootstatus", udid, "-b" });
            break :udid udid;
        };
        if (wanted) |list| try self.settleServices(udid, list);
        self.begin(.template_shutdown, "shutting simulator template {s} down", .{template}, .{ .template = template });
        defer self.end();
        try self.simctl(kinds.simulator_failed, &.{ "shutdown", udid });
        return udid;
    }

    fn launchdDisabled(self: *Session, udid: []const u8) Error!?[]const []const u8 {
        const path = try services.listPath(self.arena, self.opts.launchd_dir, udid);
        const text = Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(1 << 20)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return services.kept(self.arena, text);
    }

    fn seedServices(self: *Session, udid: []const u8, wanted: []const []const u8) Error!void {
        const to = try services.listPath(self.arena, self.opts.launchd_dir, udid);
        const folder = std.fs.path.dirname(to) orelse return;
        Io.Dir.cwd().createDirPath(self.io, folder) catch return;
        const body = try services.document(self.arena, wanted);
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = to, .data = body }) catch return;
    }

    fn taskNeeds(self: *Session, root: []const u8) Error![]const []const u8 {
        const file = try needs_mod.path(self.arena, root);
        const read = needs_mod.read(self.arena, self.io, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unreadable => return self.fail(kinds.needs_invalid, "{s} cannot be read.", .{file}),
        };
        return switch (read) {
            .listed => |words| words,
            .unknown => |words| self.fail(kinds.needs_invalid, "{s} names {s}, which {s} not a capability or a service name. The capabilities are {s}; `pfxrun needs` lists what each brings back.", .{
                file,
                try std.mem.join(self.arena, ", ", words),
                if (words.len == 1) "is" else "are",
                try std.mem.join(self.arena, ", ", try capabilities.names(self.arena)),
            }),
        };
    }

    fn deleteLeftovers(self: *Session, listed: []const devices.Device, root: []const u8, own: []const u8) Error!void {
        const refs = try self.run(.git, &.{ "-C", root, "for-each-ref", "--format=%(refname:short)", "refs/heads" });
        if (!refs.ok) return;
        var keep: std.ArrayList([]const u8) = .empty;
        try keep.append(self.arena, own);
        var branches = std.mem.tokenizeScalar(u8, refs.out, '\n');
        while (branches.next()) |branch| {
            const trimmed = trim(branch);
            if (trimmed.len == 0) continue;
            try keep.append(self.arena, try names.name(self.arena, self.config.simulator.name, trimmed));
        }
        if (keep.items.len == 1) return;
        for (try names.leftovers(self.arena, listed, self.config.simulator.name, keep.items)) |device| {
            const deleted = try self.run(.xcrun, &.{ "simctl", "delete", device.udid });
            if (deleted.ok) {
                self.report.note(.leftover_deleted, "deleted simulator {s}: its branch is gone", .{device.name}, .{ .simulator = device.name, .udid = device.udid });
            } else {
                self.report.note(.leftover_kept, "could not delete simulator {s}: {s}", .{ device.name, deleted.err }, .{ .simulator = device.name, .udid = device.udid, .reason = deleted.err });
            }
        }
    }

    fn settleServices(self: *Session, udid: []const u8, wanted: []const []const u8) Error!void {
        const found = try services.drift(self.arena, wanted, try self.disabledNow(udid));
        if (found.none()) return;
        {
            self.begin(.services, "disabling the simulator services the app does not need", .{}, .{ .disable = found.disable.len, .enable = found.enable.len });
            defer self.end();
            var commands: std.ArrayList([]const []const u8) = .empty;
            for (found.disable) |service| try commands.append(self.arena, try self.launchctl(udid, "disable", service));
            for (found.enable) |service| try commands.append(self.arena, try self.launchctl(udid, "enable", service));
            try self.runAll(.xcrun, commands.items);
        }
        {
            self.begin(.services_reboot, "rebooting the simulator so the services stay off", .{}, .{ .udid = udid });
            defer self.end();
            try self.simctl(kinds.simulator_failed, &.{ "shutdown", udid });
            try self.simctl(kinds.simulator_failed, &.{ "boot", udid });
            try self.simctl(kinds.simulator_failed, &.{ "bootstatus", udid, "-b" });
        }
        const left = try services.drift(self.arena, wanted, try self.disabledNow(udid));
        if (!left.none()) {
            const all = try left.all(self.arena);
            const shown = try std.mem.join(self.arena, ", ", all[0..@min(all.len, services_named)]);
            self.report.note(.services_differ, "after the reboot the simulator's services still differ from the config: {s}{s}; going on with it as it is", .{ shown, if (all.len > services_named) "…" else "" }, .{ .services = all });
        }
    }

    fn disabledNow(self: *Session, udid: []const u8) Error![]const []const u8 {
        const listed = try self.checked(kinds.simulator_failed, .xcrun, &.{ "simctl", "spawn", udid, "launchctl", "print-disabled", "system" });
        return services.printed(self.arena, listed.out);
    }

    fn launchctl(self: *Session, udid: []const u8, verb: []const u8, service: []const u8) Error![]const []const u8 {
        const target = try std.fmt.allocPrint(self.arena, "system/{s}", .{service});
        return self.arena.dupe([]const u8, &.{ "simctl", "spawn", udid, "launchctl", verb, target });
    }

    fn downloadedApp(self: *Session) Error!Got {
        const release = self.config.app.?;
        const asset = release.asset;
        const stem = assetStem(asset);
        const stamp = try std.fmt.allocPrint(self.arena, "{s}/{s}.asset", .{ self.cache, stem });
        const unpacked = try std.fs.path.join(self.arena, &.{ self.cache, stem });
        const archive = try std.fs.path.join(self.arena, &.{ self.cache, asset });
        try self.makeDirectory(self.cache);
        const values = .{ .repository = release.repository, .release = release.release, .asset = asset };

        const released = released: {
            self.begin(.release, "checking release {s} of {s}", .{ release.release, release.repository }, values);
            defer self.end();
            break :released try self.releasedAsset();
        };
        const source: Source = .{ .kind = "release", .repository = release.repository, .release = release.release, .asset = asset, .version = released.version };
        const cached = Io.Dir.cwd().readFileAlloc(self.io, stamp, self.arena, .limited(4096)) catch null;
        if (cached != null and eql(cached.?, released.version)) {
            if (try self.bundledApp(unpacked)) |app| return .{ .path = app, .source = source };
        }
        {
            self.report.beginWatching(.download, "downloading {s} from release {s} of {s}", .{ asset, release.release, release.repository }, values, .{ .path = archive, .total_bytes = released.size });
            defer self.end();
            _ = try self.gh(&.{ "release", "download", release.release, "-R", release.repository, "-p", asset, "-D", self.cache, "--clobber" });
        }
        const app = app: {
            self.begin(.unpack, "unpacking {s}", .{asset}, values);
            defer self.end();
            Io.Dir.cwd().deleteTree(self.io, unpacked) catch {};
            try self.makeDirectory(unpacked);
            _ = try self.checked(kinds.release_failed, .tar, &.{ "-xzf", archive, "-C", unpacked });
            Io.Dir.cwd().deleteFile(self.io, archive) catch {};
            break :app (try self.bundledApp(unpacked)) orelse return self.fail(kinds.release_failed, "{s} holds no app with bundle id {s}.", .{ asset, self.config.bundle_id });
        };
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = stamp, .data = released.version }) catch {};
        return .{ .path = app, .source = source };
    }

    fn localApp(self: *Session, given: []const u8) Error!Got {
        const named = if (std.fs.path.isAbsolute(given)) given else try std.fs.path.join(self.arena, &.{ self.opts.cwd orelse ".", given });
        const path = Io.Dir.cwd().realPathFileAlloc(self.io, named, self.arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => return self.fail(kinds.app_invalid, "--app {s}: there is no such file or folder.", .{given}),
            else => return self.fail(kinds.app_invalid, "--app {s} cannot be read: {s}.", .{ given, @errorName(err) }),
        };
        const source: Source = .{ .kind = "local", .path = path };
        const stat = Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| return self.fail(kinds.app_invalid, "--app {s} cannot be read: {s}.", .{ path, @errorName(err) });
        if (stat.kind == .directory and std.mem.endsWith(u8, path, ".app")) {
            if (!try self.identified(path)) return self.fail(kinds.app_invalid, "--app {s} is not the app with bundle id {s}.", .{ path, self.config.bundle_id });
            return .{ .path = path, .source = source };
        }
        if (stat.kind != .file or !archived(path)) {
            return self.fail(kinds.app_invalid, "--app {s}: name a .app folder, or a .zip, .tar.gz or .tgz that holds the .app at its top level.", .{path});
        }

        const unpacked = try unpackedFolder(self.arena, self.cache, path);
        const folder = std.fs.path.dirname(unpacked).?;
        const stamp = try std.fmt.allocPrint(self.arena, "{s}.stamp", .{unpacked});
        const unchanged = try std.fmt.allocPrint(self.arena, "{d}:{d}", .{ stat.size, stat.mtime.nanoseconds });
        const cached = Io.Dir.cwd().readFileAlloc(self.io, stamp, self.arena, .limited(4096)) catch null;
        if (cached != null and eql(cached.?, unchanged)) {
            if (try self.bundledApp(unpacked)) |app| return .{ .path = app, .source = source };
        }

        self.begin(.unpack, "unpacking {s}", .{std.fs.path.basename(path)}, .{ .path = path, .folder = unpacked });
        defer self.end();
        try self.makeDirectory(folder);
        Io.Dir.cwd().deleteFile(self.io, stamp) catch {};
        Io.Dir.cwd().deleteTree(self.io, unpacked) catch {};
        try self.makeDirectory(unpacked);
        _ = try self.checked(kinds.app_invalid, .tar, &.{ "-xzf", path, "-C", unpacked });
        const app = (try self.bundledApp(unpacked)) orelse return self.fail(kinds.app_invalid, "--app {s} holds no app with bundle id {s} at its top level.", .{ path, self.config.bundle_id });
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = stamp, .data = unchanged }) catch {};
        return .{ .path = app, .source = source };
    }

    const Asset = struct {
        version: []const u8,
        size: u64,
    };

    fn releasedAsset(self: *Session) Error!Asset {
        const release = self.config.app.?;
        const view = try self.gh(&.{ "release", "view", release.release, "-R", release.repository, "--json", "assets" });
        const absent = "Release {s} of {s} has no asset {s}.";
        const value = json.parse(self.arena, view.out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotJson => return self.fail(kinds.release_failed, absent, .{ release.release, release.repository, release.asset }),
        };
        if (value != .object) return self.fail(kinds.release_failed, absent, .{ release.release, release.repository, release.asset });
        for (json.items(value.object.get("assets"))) |item| {
            if (item != .object) continue;
            const asset_name = json.string(item.object.get("name")) orelse continue;
            if (!eql(asset_name, release.asset)) continue;
            const version = json.string(item.object.get("digest")) orelse json.string(item.object.get("updatedAt")) orelse break;
            const size = json.integer(item.object.get("size")) orelse 0;
            return .{ .version = version, .size = @intCast(@max(size, 0)) };
        }
        return self.fail(kinds.release_failed, absent, .{ release.release, release.repository, release.asset });
    }

    fn gh(self: *Session, args: []const []const u8) Error!Ran {
        const result = try self.run(.gh, args);
        if (!result.ok) {
            return self.fail(kinds.release_failed, "gh {s} failed: pfxrun sim downloads the app through gh, signed in (gh auth login) with an account that can read {s}:\n{s}", .{ try std.mem.join(self.arena, " ", args), self.config.app.?.repository, result.err });
        }
        return result;
    }

    fn builtApp(self: *Session, checkout: Checkout, udid: []const u8) Error!Got {
        const build = self.config.build.?;
        const derived = if (std.fs.path.isAbsolute(build.derived_data)) build.derived_data else try std.fs.path.join(self.arena, &.{ checkout.root, build.derived_data });
        const log_path = try std.fs.path.join(self.arena, &.{ derived, "xcodebuild.log" });
        try self.makeDirectory(derived);
        try self.makeDirectory(self.cache);
        self.products_lock = try self.lockFile(try productsLock(self.arena, self.cache, derived), .wait_products, "waiting for another pfxrun sim to build and install the app from {s}", .{derived}, .{ .folder = derived });
        const head = try self.run(.git, &.{ "-C", checkout.root, "rev-parse", "HEAD" });
        const commit: ?[]const u8 = if (head.ok and head.text().len > 0) head.text() else null;

        self.begin(.build, "building {s} into {s}", .{ build.scheme, derived }, .{ .scheme = build.scheme, .folder = derived, .log = log_path });
        defer self.end();
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.arena, &.{
            self.opts.tools.xcodebuild,
            if (build.workspace != null) "-workspace" else "-project",
            build.target(),
            "-scheme",
            build.scheme,
            "-configuration",
            build.configuration,
            "-destination",
            build.destination orelse try std.fmt.allocPrint(self.arena, "platform=iOS Simulator,id={s}", .{udid}),
        });
        for (self.opts.build_settings) |setting| try argv.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}={s}", .{ setting.key, setting.value }));
        try argv.append(self.arena, "build");

        const file = Io.Dir.cwd().createFile(self.io, log_path, .{}) catch |err| return self.fail(kinds.build_failed, "The build log {s} cannot be written: {s}.", .{ log_path, @errorName(err) });
        defer file.close(self.io);
        var buffer: [16 * 1024]u8 = undefined;
        var log = file.writerStreaming(self.io, &buffer);
        var said: Io.Writer.Allocating = .init(self.arena);
        var refused: Io.Writer.Allocating = .init(self.arena);
        var inner = self.app;
        inner.ui = .{ .io = self.io, .out = &log.interface, .err = &said.writer, .divert = true, .failure = &refused.writer };
        var waits: Waits = .{ .report = self.report };
        var skip: build_cmd.Skip = .{};
        const build_opts: build_cmd.Opts = .{
            .skip = &skip,
            .argv = argv.items,
            .cwd = checkout.root,
            .products = build.derived_data,
            .log = &log.interface,
            .watch = waits.watch(),
        };
        const status = if (self.opts.builder) |builder| builder.build(builder.context, inner, build_opts) else build_cmd.run(inner, build_opts);
        log.interface.flush() catch {};
        const lines = said.written();
        self.relay(lines);
        if (status == 0 and skip.skipped) self.report.note(.build_skipped, "build skipped: nothing changed since the last successful build of {s} in slot {d}", .{ build.scheme, skip.slot }, .{ .scheme = build.scheme, .slot = skip.slot });
        if (status != 0) {
            const reason = trim(refused.written());
            if (reason.len > 0) return self.fail(kinds.ofBuild(status), "{s}", .{reason});
            if (status == code.products_failed) return self.fail(kinds.products_failed, "{s}", .{lastLine(lines)});
            return self.fail(kinds.build_failed, "The build of {s} failed (log: {s}){s}", .{ build.scheme, log_path, try self.errorLines(log_path) });
        }
        const products = try std.fs.path.join(self.arena, &.{ derived, "Build", "Products", try std.fmt.allocPrint(self.arena, "{s}-iphonesimulator", .{build.configuration}) });
        const app = (try self.bundledApp(products)) orelse return self.fail(kinds.build_failed, "The build left no app with bundle id {s} in {s}.", .{ self.config.bundle_id, products });
        return .{ .path = app, .source = .{ .kind = "build", .commit = commit } };
    }

    fn relay(self: *Session, said: []const u8) void {
        var lines = std.mem.splitScalar(u8, said, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            switch (self.report.mode) {
                .human => self.report.info("{s}", .{line}),
                .events => {
                    const text = if (std.mem.startsWith(u8, line, "pfxrun: ")) line["pfxrun: ".len..] else line;
                    self.report.note(.build, "{s}", .{text}, .{});
                },
            }
        }
    }

    fn errorLines(self: *Session, log_path: []const u8) Error![]const u8 {
        const text = Io.Dir.cwd().readFileAlloc(self.io, log_path, self.arena, .limited(64 << 20)) catch "";
        var errors: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (errors.items.len == 20) break;
            if (std.mem.indexOf(u8, line, " error: ") != null) try errors.append(self.arena, line);
        }
        if (errors.items.len == 0) return "";
        return std.fmt.allocPrint(self.arena, "\n{s}", .{try std.mem.join(self.arena, "\n", errors.items)});
    }

    fn bundledApp(self: *Session, directory: []const u8) Error!?[]const u8 {
        var dir = Io.Dir.cwd().openDir(self.io, directory, .{ .iterate = true }) catch return null;
        defer dir.close(self.io);
        var found: std.ArrayList([]const u8) = .empty;
        var entries = dir.iterate();
        while (entries.next(self.io) catch null) |entry| {
            if (entry.name.len > ".app".len and std.mem.endsWith(u8, entry.name, ".app")) {
                try found.append(self.arena, try self.arena.dupe(u8, entry.name));
            }
        }
        std.mem.sort([]const u8, found.items, {}, lessThan);
        for (found.items) |entry| {
            const app = try std.fs.path.join(self.arena, &.{ directory, entry });
            if (try self.identified(app)) return app;
        }
        return null;
    }

    fn identified(self: *Session, app: []const u8) Error!bool {
        const info = try std.fs.path.join(self.arena, &.{ app, "Info.plist" });
        const identifier = try self.run(.plutil, &.{ "-extract", "CFBundleIdentifier", "raw", "-o", "-", info });
        return identifier.ok and eql(identifier.text(), self.config.bundle_id);
    }

    const Retry = enum { only_missing, always };

    fn awaitInstalled(self: *Session, udid: []const u8, retry: Retry, missing: []const u8) Error!void {
        const bundle = self.config.bundle_id;
        const deadline = self.now() + self.opts.timing.install_ms;
        while (true) {
            const result = try self.run(.xcrun, &.{ "simctl", "get_app_container", udid, bundle });
            if (result.ok) return;
            if (retry == .only_missing and !appMissing(result.err)) {
                return self.fail(kinds.install_failed, "simctl get_app_container {s} {s} failed:\n{s}", .{ udid, bundle, result.err });
            }
            if (self.now() >= deadline) return self.fail(kinds.install_failed, "{s}\n{s}", .{ missing, result.err });
            self.pause();
        }
    }

    fn dataContainer(self: *Session, udid: []const u8) Error![]const u8 {
        const bundle = self.config.bundle_id;
        const path = (try self.checked(kinds.install_failed, .xcrun, &.{ "simctl", "get_app_container", udid, bundle, "data" })).text();
        if (!self.exists(path)) return self.fail(kinds.install_failed, "simctl names {s} the data container of {s} on {s}, and it is not there.", .{ path, bundle, udid });
        return path;
    }

    fn placeStoreKit(self: *Session, udid: []const u8, app_path: []const u8, file: []const u8) Error!void {
        const source = try std.fs.path.join(self.arena, &.{ app_path, file });
        if (!self.exists(source)) return self.fail(kinds.storekit_failed, "The config names the StoreKit configuration {s}, and {s} has none.", .{ file, app_path });
        if (try self.storeKitSaved(udid)) return;
        const group = (try self.storeKitGroup(udid)) orelse return self.fail(kinds.storekit_failed, "Simulator {s} has no {s} app group, where StoreKit keeps the app's test configuration.", .{ udid, storekit_group });
        const folder = try std.fs.path.join(self.arena, &.{ group, "Documents", "Persistence", "Octane", self.config.bundle_id });
        try self.makeDirectory(folder);
        const target = try std.fs.path.join(self.arena, &.{ folder, "Configuration.storekit" });
        Io.Dir.copyFile(Io.Dir.cwd(), source, Io.Dir.cwd(), target, self.io, .{}) catch |err|
            return self.fail(kinds.storekit_failed, "The StoreKit configuration {s} cannot be copied to {s}: {s}.", .{ source, target, @errorName(err) });
    }

    fn uninstall(self: *Session, udid: []const u8, app_path: []const u8) Error!void {
        const bundle = self.config.bundle_id;
        const file = self.config.storekit orelse {
            _ = try self.run(.xcrun, &.{ "simctl", "uninstall", udid, bundle });
            return;
        };
        const installed = (try self.run(.xcrun, &.{ "simctl", "get_app_container", udid, bundle })).ok;
        _ = try self.run(.xcrun, &.{ "simctl", "uninstall", udid, bundle });
        if (!installed) return;
        const limit = self.opts.timing.storekit_ms;
        const deadline = self.now() + limit;
        while (try self.storeKitSaved(udid)) {
            if (self.now() >= deadline) {
                self.report.note(.storekit_kept, "StoreKit kept the test configuration of {s} for {f} after the app was uninstalled; going on with it as it is", .{ bundle, Span{ .ms = limit } }, .{ .bundle_id = bundle });
                return;
            }
            self.pause();
        }
        try self.placeStoreKit(udid, app_path, file);
    }

    fn appGroups(self: *Session, udid: []const u8) Error![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.home, "Library", "Developer", "CoreSimulator", "Devices", udid, "data", "Containers", "Shared", "AppGroup" });
    }

    fn storeKitGroup(self: *Session, udid: []const u8) Error!?[]const u8 {
        const groups = try self.appGroups(udid);
        var dir = Io.Dir.cwd().openDir(self.io, groups, .{ .iterate = true }) catch return null;
        defer dir.close(self.io);
        var entries = dir.iterate();
        while (entries.next(self.io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const group = try std.fs.path.join(self.arena, &.{ groups, entry.name });
            const metadata = try std.fs.path.join(self.arena, &.{ group, ".com.apple.mobile_container_manager.metadata.plist" });
            if (!self.exists(metadata)) continue;
            const identifier = try self.run(.plutil, &.{ "-extract", "MCMMetadataIdentifier", "raw", "-o", "-", metadata });
            if (identifier.ok and eql(identifier.text(), storekit_group)) return group;
        }
        return null;
    }

    fn storeKitSaved(self: *Session, udid: []const u8) Error!bool {
        const groups = try self.appGroups(udid);
        var dir = Io.Dir.cwd().openDir(self.io, groups, .{ .iterate = true }) catch return false;
        defer dir.close(self.io);
        var entries = dir.iterate();
        while (entries.next(self.io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const saved = try std.fs.path.join(self.arena, &.{ groups, entry.name, "Documents", "Persistence", "Octane", self.config.bundle_id });
            if (self.exists(saved)) return true;
        }
        return false;
    }

    fn answerPrivacy(self: *Session, udid: []const u8) Error!void {
        const bundle = self.config.bundle_id;
        var tracking: ?Action = null;
        for (self.opts.privacy) |answer| {
            if (eql(answer.service, tracking_service)) tracking = answer.action;
        }
        if (tracking) |action| try self.answerTracking(udid, action);
        for (self.opts.privacy) |answer| {
            if (eql(answer.service, tracking_service)) continue;
            try self.simctl(kinds.privacy_failed, &.{ "privacy", udid, @tagName(answer.action), answer.service, bundle });
        }
    }

    fn trackingRow(self: *Session) Error![]const u8 {
        return std.fmt.allocPrint(self.arena, "service = '{s}' AND client = '{s}' AND client_type = 0", .{ tracking_tcc, self.config.bundle_id });
    }

    fn trackingValue(self: *Session, database: []const u8) Error![]const u8 {
        const select = try std.fmt.allocPrint(self.arena, "SELECT auth_value FROM access WHERE {s};", .{try self.trackingRow()});
        return (try self.checked(kinds.privacy_failed, .sqlite3, &.{ "-readonly", "-cmd", ".timeout 5000", database, select })).text();
    }

    fn answerTracking(self: *Session, udid: []const u8, action: Action) Error!void {
        const bundle = self.config.bundle_id;
        const database = try std.fs.path.join(self.arena, &.{ self.home, "Library", "Developer", "CoreSimulator", "Devices", udid, "data", "Library", "TCC", "TCC.db" });
        if (!self.exists(database)) return self.fail(kinds.privacy_failed, "The simulator's privacy database {s} is not there.", .{database});
        const wanted: []const u8 = switch (action) {
            .grant => "2",
            .revoke => "0",
            .reset => "",
        };
        if (eql(try self.trackingValue(database), wanted)) return;

        self.begin(.tracking_reboot, "rebooting the simulator so the tracking answer takes", .{}, .{ .udid = udid });
        defer self.end();
        try self.simctl(kinds.privacy_failed, &.{ "shutdown", udid });
        const statement = if (wanted.len == 0)
            try std.fmt.allocPrint(self.arena, "DELETE FROM access WHERE {s};", .{try self.trackingRow()})
        else
            try std.fmt.allocPrint(self.arena, "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, flags, last_reminded, one_time_reprompt_eligible) VALUES ('{s}', '{s}', 0, {s}, 2, 1, 0, 0, 0);", .{ tracking_tcc, bundle, wanted });
        _ = try self.checked(kinds.privacy_failed, .sqlite3, &.{ "-cmd", ".timeout 5000", database, statement });
        try self.simctl(kinds.privacy_failed, &.{ "boot", udid });
        try self.simctl(kinds.privacy_failed, &.{ "bootstatus", udid, "-b" });
        try self.awaitInstalled(udid, .always, try std.fmt.allocPrint(self.arena, "{s} is no longer installed on {s} after the reboot that takes the tracking answer: run again, and pfxrun sim installs it again.", .{ bundle, udid }));
        const kept = try self.trackingValue(database);
        if (!eql(kept, wanted)) {
            return self.fail(kinds.privacy_failed, "The tracking answer did not survive the reboot: wrote auth_value \"{s}\" while {s} was shut down, and found \"{s}\".", .{ wanted, udid, kept });
        }
    }

    fn writeDefaults(self: *Session, udid: []const u8, container: []const u8, wanted: defaults_mod.Wanted) Error!void {
        const bundle = self.config.bundle_id;
        if (!self.exists(container)) {
            return self.fail(kinds.defaults_failed, "The data container {s} that {s} had right after its install is gone, so its preferences cannot be written: run again.", .{ container, bundle });
        }
        const domain = try std.fs.path.join(self.arena, &.{ container, "Library", "Preferences", bundle });
        const file = try std.fs.path.join(self.arena, &.{ self.cache, try std.fmt.allocPrint(self.arena, "{s}.preferences.plist", .{udid}) });
        const limit = self.opts.timing.defaults_ms;
        const deadline = self.now() + limit;
        var found = try self.exportDefaults(udid, domain);
        var written = false;
        while (true) {
            var stale: std.json.ObjectMap = .empty;
            var gone: std.ArrayList([]const u8) = .empty;
            var mismatches: std.ArrayList([]const u8) = .empty;
            for (wanted.writes) |w| {
                const kept = found.at(w.key);
                if (kept == .value and json.same(w.value, kept.value)) continue;
                try stale.put(self.arena, w.key, w.value);
                try mismatches.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}: wanted {s}, found {s}", .{ w.key, try json.compact(self.arena, w.value), try kept.text(self.arena) }));
            }
            for (wanted.deletes) |key| {
                const kept = found.at(key);
                if (kept == .nothing) continue;
                try gone.append(self.arena, key);
                try mismatches.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}: wanted nothing, found {s}", .{ key, try kept.text(self.arena) }));
            }
            if (mismatches.items.len == 0) return;
            if (written) {
                std.mem.sort([]const u8, mismatches.items, {}, lessThan);
                const list = try std.mem.join(self.arena, "\n  ", mismatches.items);
                if (self.now() >= deadline) {
                    return self.fail(kinds.defaults_failed, "The app's preferences in {s} did not hold what pfxrun sim wrote within {f}, so the app was not launched:\n  {s}", .{ domain, Span{ .ms = limit }, list });
                }
                self.report.note(.defaults_retry, "the preferences did not hold after the write; writing them again:\n  {s}", .{list}, .{ .mismatches = mismatches.items });
                self.pause();
            }
            if (stale.count() > 0) try self.importDefaults(udid, domain, file, stale);
            for (gone.items) |key| _ = try self.run(.xcrun, &.{ "simctl", "spawn", udid, "defaults", "delete", domain, key });
            written = true;
            found = try self.exportDefaults(udid, domain);
        }
    }

    fn importDefaults(self: *Session, udid: []const u8, domain: []const u8, file: []const u8, entries: std.json.ObjectMap) Error!void {
        const text = plist.document(self.arena, entries) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => return self.fail(kinds.defaults_failed, "The app's preferences cannot be written as a plist: they hold a null.", .{}),
        };
        try self.makeDirectory(self.cache);
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = file, .data = text }) catch |err| return self.fail(kinds.defaults_failed, "The preferences file {s} cannot be written: {s}.", .{ file, @errorName(err) });
        defer Io.Dir.cwd().deleteFile(self.io, file) catch {};
        try self.simctl(kinds.defaults_failed, &.{ "spawn", udid, "defaults", "import", domain, file });
    }

    fn exportDefaults(self: *Session, udid: []const u8, domain: []const u8) Error!Exported {
        const result = try self.run(.xcrun, &.{ "simctl", "spawn", udid, "defaults", "export", domain, "-" });
        if (!result.ok) return .{ .unreadable = trim(result.err) };
        const root = plist.parse(self.arena, result.out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => return .{ .unreadable = "defaults export printed no plist" },
        };
        if (root != .object) return .{ .unreadable = "defaults export printed no dictionary" };
        return .{ .preferences = root.object };
    }

    fn launchApp(self: *Session, udid: []const u8) Error!?i64 {
        const bundle = self.config.bundle_id;
        const environ = try self.launchEnviron();
        const deadline = self.now() + self.opts.timing.launch_ms;
        while (true) {
            const result = try self.runWith(.xcrun, &.{ "simctl", "launch", udid, bundle }, environ);
            if (result.ok) return pidOf(result.out);
            if (self.now() >= deadline) {
                return self.fail(kinds.launch_failed, "The simulator did not launch {s} within {f}:\n{s}", .{ bundle, Span{ .ms = self.opts.timing.launch_ms }, result.err });
            }
            self.pause();
        }
    }

    fn launchEnviron(self: *Session) Error!*const std.process.Environ.Map {
        const map = try self.arena.create(std.process.Environ.Map);
        map.* = try self.app.environ.clone(self.arena);
        const platform = try self.run(.xcrun, &.{ "--sdk", "iphonesimulator", "--show-sdk-platform-path" });
        const dir = trim(platform.out);
        if (platform.ok and dir.len > 0) {
            try map.put("SIMCTL_CHILD_DYLD_FRAMEWORK_PATH", try std.fs.path.join(self.arena, &.{ dir, "Developer", "Library", "Frameworks" }));
        }
        for (self.opts.launch_env) |pair| {
            try map.put(try std.fmt.allocPrint(self.arena, "SIMCTL_CHILD_{s}", .{pair.key}), pair.value);
        }
        return map;
    }

    fn makeDirectory(self: *Session, path: []const u8) Error!void {
        Io.Dir.cwd().createDirPath(self.io, path) catch |err| return self.fail(kinds.usage, "The folder {s} cannot be created: {s}.", .{ path, @errorName(err) });
    }

    fn exists(self: *Session, path: []const u8) bool {
        Io.Dir.cwd().access(self.io, path, .{}) catch return false;
        return true;
    }

    fn toolPath(self: *Session, tool: Tool) []const u8 {
        return switch (tool) {
            inline else => |t| @field(self.opts.tools, @tagName(t)),
        };
    }

    fn simctl(self: *Session, kind: Kind, args: []const []const u8) Error!void {
        const argv = try self.arena.alloc([]const u8, args.len + 1);
        argv[0] = "simctl";
        @memcpy(argv[1..], args);
        _ = try self.checked(kind, .xcrun, argv);
    }

    fn run(self: *Session, tool: Tool, args: []const []const u8) Error!Ran {
        return self.runWith(tool, args, self.app.environ);
    }

    fn runWith(self: *Session, tool: Tool, args: []const []const u8, environ: *const std.process.Environ.Map) Error!Ran {
        if (self.opts.runner) |runner| {
            const result = try runner.run(runner.context, self.arena, tool, args, environ);
            return .{ .ok = result.ok, .out = result.out, .err = trim(result.err) };
        }
        const argv = try self.arena.alloc([]const u8, args.len + 1);
        argv[0] = self.toolPath(tool);
        @memcpy(argv[1..], args);
        const result = std.process.run(self.arena, self.io, .{
            .argv = argv,
            .environ_map = environ,
            .stdout_limit = .limited(64 << 20),
            .stderr_limit = .limited(4 << 20),
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail(kinds.tool_missing, "{s} could not be started: {s}.", .{ argv[0], @errorName(err) }),
        };
        return .{ .ok = result.term.success(), .out = result.stdout, .err = trim(result.stderr) };
    }

    fn checked(self: *Session, kind: Kind, tool: Tool, args: []const []const u8) Error!Ran {
        const result = try self.run(tool, args);
        if (!result.ok) return self.fail(kind, "{s} {s} failed:\n{s}", .{ @tagName(tool), try std.mem.join(self.arena, " ", args), result.err });
        return result;
    }

    fn runAll(self: *Session, tool: Tool, commands: []const []const []const u8) Error!void {
        if (self.opts.runner) |runner| {
            for (commands) |args| _ = try runner.run(runner.context, self.arena, tool, args, self.app.environ);
            return;
        }
        var at: usize = 0;
        while (at < commands.len) {
            const batch = commands[at..@min(at + parallel_runs, commands.len)];
            var children: [parallel_runs]std.process.Child = undefined;
            var started: usize = 0;
            var refused: ?anyerror = null;
            for (batch) |args| {
                const argv = try self.arena.alloc([]const u8, args.len + 1);
                argv[0] = self.toolPath(tool);
                @memcpy(argv[1..], args);
                children[started] = std.process.spawn(self.io, .{
                    .argv = argv,
                    .environ_map = self.app.environ,
                    .stdin = .ignore,
                    .stdout = .ignore,
                    .stderr = .ignore,
                }) catch |err| {
                    refused = err;
                    break;
                };
                started += 1;
            }
            for (children[0..started]) |*child| _ = child.wait(self.io) catch {};
            if (refused) |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return self.fail(kinds.tool_missing, "{s} could not be started: {s}.", .{ @tagName(tool), @errorName(err) });
            }
            at += batch.len;
        }
    }

    fn now(self: *Session) i64 {
        if (self.opts.clock) |clock| return clock.now(clock.context);
        const stamp = Io.Timestamp.now(self.io, .awake);
        return @intCast(@divTrunc(stamp.nanoseconds, std.time.ns_per_ms));
    }

    fn pause(self: *Session) void {
        if (self.opts.clock) |clock| return clock.pause(clock.context, self.opts.timing.pause_ms);
        self.io.sleep(.fromMilliseconds(self.opts.timing.pause_ms), .awake) catch {};
    }
};

const Waits = struct {
    report: *Report,

    fn watch(self: *Waits) acquire.Watch {
        return .{ .context = self, .began = began, .ended = ended };
    }

    const Holder = struct {
        slot: u32,
        pid: ?i64,
        worktree: ?[]const u8,
        label: ?[]const u8,
    };

    fn began(context: *anyopaque, waiting: acquire.Waiting) void {
        const self: *Waits = @ptrCast(@alignCast(context));
        const gpa = self.report.gpa;
        switch (waiting) {
            .slot => |busy| {
                var held: std.ArrayList(Holder) = .empty;
                var told: std.ArrayList([]const u8) = .empty;
                for (busy) |b| {
                    const h = b.holder;
                    held.append(gpa, .{ .slot = b.n, .pid = if (h) |x| x.pid else null, .worktree = if (h) |x| x.worktree else null, .label = if (h) |x| x.label else null }) catch {};
                    const line = if (h) |x| std.fmt.allocPrint(gpa, "slot {d}: {s} ({s}), pid {d}", .{ b.n, x.label, x.worktree, x.pid }) else std.fmt.allocPrint(gpa, "slot {d}: held", .{b.n});
                    told.append(gpa, line catch "") catch {};
                }
                const text = std.mem.join(gpa, "; ", told.items) catch "";
                self.report.begin(.wait_slot, "waiting for a build slot; {s}", .{text}, .{ .slots = held.items });
            },
            .permit => |jobs| self.report.begin(.wait_permit, "waiting for one of the {d} builds already running on this Mac", .{jobs}, .{ .builds = jobs }),
        }
    }

    fn ended(context: *anyopaque) void {
        const self: *Waits = @ptrCast(@alignCast(context));
        self.report.end();
    }
};

const Kept = union(enum) {
    value: std.json.Value,
    nothing,
    unreadable: []const u8,

    fn text(self: Kept, arena: Allocator) Allocator.Error![]const u8 {
        return switch (self) {
            .value => |value| json.compact(arena, value),
            .nothing => "nothing",
            .unreadable => |reason| std.fmt.allocPrint(arena, "nothing readable ({s})", .{reason}),
        };
    }
};

const Exported = union(enum) {
    preferences: std.json.ObjectMap,
    unreadable: []const u8,

    fn at(self: Exported, key: []const u8) Kept {
        return switch (self) {
            .preferences => |object| if (object.get(key)) |value| .{ .value = value } else .nothing,
            .unreadable => |reason| .{ .unreadable = reason },
        };
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn lastLine(text: []const u8) []const u8 {
    const trimmed = trim(text);
    const start = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |nl| nl + 1 else 0;
    const line = trimmed[start..];
    return if (std.mem.startsWith(u8, line, "pfxrun: ")) line["pfxrun: ".len..] else line;
}

fn sameSimulator(device: devices.Device, name: []const u8, choice: devices.Choice) bool {
    return device.available and eql(device.name, name) and eql(device.runtime, choice.runtime);
}

fn deviceTypeName(identifier: []const u8) []const u8 {
    const prefix = "com.apple.CoreSimulator.SimDeviceType.";
    return if (std.mem.startsWith(u8, identifier, prefix)) identifier[prefix.len..] else identifier;
}

fn archived(path: []const u8) bool {
    inline for (.{ ".zip", ".tar.gz", ".tgz" }) |suffix| {
        if (std.ascii.endsWithIgnoreCase(path, suffix)) return true;
    }
    return false;
}

fn assetStem(asset: []const u8) []const u8 {
    var stem = asset;
    inline for (.{ ".tar.gz", ".tgz", ".zip" }) |suffix| {
        if (std.mem.endsWith(u8, stem, suffix)) stem = stem[0 .. stem.len - suffix.len];
    }
    if (std.mem.endsWith(u8, stem, ".app")) stem = stem[0 .. stem.len - ".app".len];
    return if (stem.len == 0) asset else stem;
}

const fx = struct {
    const io = std.testing.io;
    const udid = "A1B2C3D4-0000-1111-2222-333344445555";
    const template_udid = "B1B2C3D4-0000-1111-2222-333344445555";
    const stale_template_udid = "C1B2C3D4-0000-1111-2222-333344445555";
    const sibling_udid = "D1B2C3D4-0000-1111-2222-333344445555";
    const gone_b_udid = "E1B2C3D4-0000-1111-2222-333344445555";
    const gone_udid = "6A1B2C3D-0000-1111-2222-333344445555";
    const booted_gone_udid = "7A1B2C3D-0000-1111-2222-333344445555";
    const main_udid = "8A1B2C3D-0000-1111-2222-333344445555";
    const own_udid = "9A1B2C3D-0000-1111-2222-333344445555";
    const stray_udid = "0A1B2C3D-0000-1111-2222-333344445555";
    const bundle = "com.example.acme";
    const device_type = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro";
    const runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2";
    const branch_name = "Acme live feature-acme-12-x";
    const instance_name = "Acme live feature-acme-12-x B";
    const template_name = "Acme live: template";
    const tracking_row = "service = 'kTCCServiceUserTracking' AND client = 'com.example.acme' AND client_type = 0";
    const digest_a = "sha256:1f0e9d8c7b6a5f4e3d2c1b0a9f8e7d6c5b4a3f2e1d0c9b8a7f6e5d4c3b2a1f0e";
    const digest_b = "sha256:9c8b7a6f5e4d3c2b1a0f9e8d7c6b5a4f3e2d1c0b9a8f7e6d5c4b3a2f1e0d9c8b";
    const unneeded = [_][]const u8{ "com.example.indexer", "com.example.tips", "com.example.weather" };
    const cache = "home/Library/Caches/pfxrun";
    const tcc_db = "home/Library/Developer/CoreSimulator/Devices/" ++ udid ++ "/data/Library/TCC/TCC.db";
    const app_groups = "home/Library/Developer/CoreSimulator/Devices/" ++ udid ++ "/data/Containers/Shared/AppGroup";
    const storekit_holder = app_groups ++ "/5A1B2C3D-0000-1111-2222-333344445555";
    const other_group = app_groups ++ "/0F1E2D3C-0000-1111-2222-333344445555";
    const group_metadata = "/.com.apple.mobile_container_manager.metadata.plist";
    const storekit_config = storekit_holder ++ "/Documents/Persistence/Octane/" ++ bundle ++ "/Configuration.storekit";
    const bundle_products = "products from the app";
    const held_products = "products the simulator already holds";
    const template_lock = cache ++ "/simulator-template.lock";
    const template_state = "vartmp/com.apple.CoreSimulator.SimDevice." ++ template_udid ++ "/disabled.plist";
    const stale_template_state = "vartmp/com.apple.CoreSimulator.SimDevice." ++ stale_template_udid ++ "/disabled.plist";
    const clone_state = "vartmp/com.apple.CoreSimulator.SimDevice." ++ udid ++ "/disabled.plist";
    const launchctl = "xcrun simctl spawn " ++ udid ++ " launchctl ";
    const print_disabled = launchctl ++ "print-disabled system";
    const template_launchctl = "xcrun simctl spawn " ++ template_udid ++ " launchctl ";
    const defaults_call = "xcrun simctl spawn " ++ udid ++ " defaults ";
    const launch_call = "xcrun simctl launch " ++ udid ++ " " ++ bundle;
    const installed_asked = "xcrun simctl get_app_container " ++ udid ++ " " ++ bundle;
    const timing: Timing = .{ .install_ms = 2_000, .defaults_ms = 2_000, .launch_ms = 2_000, .storekit_ms = 2_000, .pause_ms = 500 };
    const pause_cap = 1_000;
    const storekit_drop_pauses = 3;

    fn device(comptime id: []const u8, comptime label: []const u8, comptime state: []const u8) []const u8 {
        return "{\"udid\":\"" ++ id ++ "\",\"name\":\"" ++ label ++ "\",\"state\":\"" ++ state ++ "\",\"isAvailable\":true,\"deviceTypeIdentifier\":\"" ++ device_type ++ "\"}";
    }

    fn listed(comptime entries: []const u8) []const u8 {
        return "{\"devices\":{\"" ++ runtime ++ "\":[" ++ entries ++ "]}}";
    }

    fn staleTemplate(comptime stale_runtime: []const u8, comptime stale_type: []const u8) []const u8 {
        return "{\"devices\":{\"" ++ stale_runtime ++ "\":[{\"udid\":\"" ++ stale_template_udid ++ "\",\"name\":\"" ++ template_name ++ "\",\"state\":\"Shutdown\",\"isAvailable\":true,\"deviceTypeIdentifier\":\"" ++ stale_type ++ "\"}]}}";
    }

    const template_entry = device(template_udid, template_name, "Shutdown");
    const no_simulator = listed(device(stray_udid, "iPhone 18 Pro", "Shutdown"));
    const own_simulator = listed(device(udid, "Acme live", "Booted"));
    const template_simulators = listed(template_entry);
    const booted_template_simulators = listed(device(template_udid, template_name, "Booted"));
    const branch_simulator = listed(device(udid, branch_name, "Shutdown"));
};

const Container = union(enum) { found, other_error, missing: u32 };

const Refs = enum { listed, broken, none };

const Knobs = struct {
    devices_json: []const u8 = fx.no_simulator,
    container: Container = .found,
    tracking: []const u8 = "2",
    sqlite_keeps_writes: bool = true,
    launch_failures: u32 = 0,
    preferences_stick_on: u32 = 1,
    updated_at: []const u8 = "2026-11-10T09:00:00Z",
    digest: ?[]const u8 = fx.digest_a,
    platform: bool = true,
    storekit: bool = false,
    storekit_group: bool = true,
    storekit_held: bool = false,
    storekit_dropped: bool = true,
    bundle_storekit: bool = true,
    services: bool = false,
    disabled: []const []const u8 = &.{},
    services_persist: bool = true,
    delete_fails: bool = false,
    clone_fails: bool = false,
    build_fails: bool = false,
    build_skipped: bool = false,
    branches: Refs = .listed,
    destination: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    configuration: ?[]const u8 = null,
    device: ?[]const u8 = null,
    runtime: ?[]const u8 = null,
    without: ?[]const u8 = null,
};

const fake_commit = "4f2a9c1e7b3d5a8f0c6e2b9d4a7f1c3e5b8d0a2f";
const clone_refused = "An error was encountered processing the command (domain=NSCocoaErrorDomain, code=640):\nThe volume is out of space.\n";
const delete_refused = "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=164):\nUnable to delete a device in the current state: Booted.\n";
const container_other_error = "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):\nUnable to lookup in current state: Shutdown\n";
const container_missing = "An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=2):\nNo such file or directory\n";
const launch_refused = "An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=3):\nThe request to open \"com.example.acme\" failed. No such process\n";
const build_failed_lines = "CompileSwift normal arm64 /src/Main.swift\n/src/Main.swift:12:5: error: cannot find 'session' in scope\n** BUILD FAILED **\n";

const Worktree = struct {
    root: []const u8,
    main: []const u8,
    branch: ?[]const u8,
};

const Built = struct {
    cwd: []const u8,
    products: []const u8,
};

fn arg(args: []const []const u8, i: usize) []const u8 {
    return if (i < args.len) args[i] else "";
}

fn answered(out: []const u8) Ran {
    return .{ .ok = true, .out = out, .err = "" };
}

fn refusedWith(err: []const u8) Ran {
    return .{ .ok = false, .out = "", .err = err };
}

fn present(path: []const u8) bool {
    Io.Dir.cwd().access(fx.io, path, .{}) catch return false;
    return true;
}

fn slurp(arena: Allocator, path: []const u8) ?[]const u8 {
    return Io.Dir.cwd().readFileAlloc(fx.io, path, arena, .limited(16 << 20)) catch null;
}

fn put(path: []const u8, data: []const u8) void {
    if (std.fs.path.dirname(path)) |parent| Io.Dir.cwd().createDirPath(fx.io, parent) catch {};
    Io.Dir.cwd().writeFile(fx.io, .{ .sub_path = path, .data = data }) catch {};
}

fn remove(path: []const u8) void {
    Io.Dir.cwd().deleteFile(fx.io, path) catch {};
}

fn removeTree(path: []const u8) void {
    Io.Dir.cwd().deleteTree(fx.io, path) catch {};
}

fn isDir(path: []const u8) bool {
    var dir = Io.Dir.cwd().openDir(fx.io, path, .{}) catch return false;
    dir.close(fx.io);
    return true;
}

fn filesIn(arena: Allocator, path: []const u8) Allocator.Error![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var dir = Io.Dir.cwd().openDir(fx.io, path, .{ .iterate = true }) catch return found.items;
    defer dir.close(fx.io);
    var entries = dir.iterate();
    while (entries.next(fx.io) catch null) |entry| {
        if (entry.kind != .file or entry.name.len == 0 or entry.name[0] == '.') continue;
        try found.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, found.items, {}, lessThan);
    return found.items;
}

fn bump(arena: Allocator, path: []const u8) Allocator.Error!u32 {
    const text = slurp(arena, path) orelse "0";
    const n = (std.fmt.parseInt(u32, trim(text), 10) catch 0) + 1;
    put(path, try std.fmt.allocPrint(arena, "{d}\n", .{n}));
    return n;
}

const Entry = struct {
    path: []const u8,
    data: []const u8 = "",
    link: ?[]const u8 = null,
};

const Archive = struct {
    path: []const u8,
    entries: []const Entry,
};

const acme_app = [_]Entry{
    .{ .path = "Acme.app/Info.plist", .data = fx.bundle },
    .{ .path = "Acme.app/Products.storekit", .data = fx.bundle_products },
    .{ .path = "Acme.app/Frameworks/Kit.framework/Versions/A/Kit", .data = "kit" },
    .{ .path = "Acme.app/Frameworks/Kit.framework/Versions/Current", .link = "A" },
    .{ .path = "Acme.app/Frameworks/Kit.framework/Kit", .link = "Versions/Current/Kit" },
};
const aux_app = [_]Entry{.{ .path = "Aux.app/Info.plist", .data = "com.example.other" }};
const acme_and_aux = acme_app ++ aux_app;
const acme_without_storekit = [_]Entry{acme_app[0]} ++ aux_app;

const Fake = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    arena: Allocator,
    dir: []const u8,
    knobs: Knobs,
    environ: std.process.Environ.Map,
    config_path: []const u8,
    checkout: []const u8,
    out: []const u8,
    err: []const u8,
    shared_state: std.heap.ArenaAllocator,
    log: std.ArrayList([]const u8),
    worktrees: std.ArrayList(Worktree),
    branches: std.ArrayList([]const u8),
    archives: std.ArrayList(Archive),
    built: ?Built,
    gh_denied: bool,
    ms: i64,
    pauses: u32,
    storekit_drop: ?u32,
    runaway: bool,
    install_probe: ?[]const u8,
    held_at_install: ?bool,

    fn init(self: *Fake, knobs: Knobs) !void {
        self.arena_state = .init(std.testing.allocator);
        self.shared_state = .init(std.testing.allocator);
        self.tmp = std.testing.tmpDir(.{});
        const a = self.arena_state.allocator();
        self.arena = a;
        self.dir = try self.tmp.dir.realPathFileAlloc(fx.io, ".", a);
        self.knobs = knobs;
        self.out = "";
        self.err = "";
        self.log = .empty;
        self.worktrees = .empty;
        self.branches = .empty;
        self.archives = .empty;
        self.built = null;
        self.gh_denied = false;
        self.ms = 0;
        self.pauses = 0;
        self.storekit_drop = null;
        self.runaway = false;
        self.install_probe = null;
        self.held_at_install = null;
        self.environ = .init(a);
        try self.environ.put("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
        try self.environ.put("HOME", try self.path("home"));
        try self.environ.put("PFXRUN_SLOTS", try self.path("slots"));
        try self.environ.put("GIT_CEILING_DIRECTORIES", self.dir);
        self.config_path = try self.path("acme.json");
        self.checkout = try self.path("checkout");

        try self.write("container/.keep", "");
        try self.write("prefs/.keep", "");
        try self.write("sticks/.keep", "");
        try self.write("imported/count", "0");
        try self.write("devices.json", knobs.devices_json);
        try self.write("runtimes.json", devices.runtimes_json);
        try self.release(knobs.updated_at, knobs.digest);
        try self.write("tcc", knobs.tracking);
        try self.write(fx.tcc_db, "");
        try self.write("acme.json", try self.configText());
        for (knobs.disabled) |service| try self.write(try self.line("disabled/{s}", .{service}), "");
        try self.write(fx.other_group ++ fx.group_metadata, "group.com.example.other");
        if (knobs.storekit_group) try self.write(fx.storekit_holder ++ fx.group_metadata, "group.com.apple.storekit");
        if (knobs.storekit_held) try self.write(fx.storekit_config, fx.held_products);
    }

    fn deinit(self: *Fake) void {
        self.tmp.cleanup();
        self.shared_state.deinit();
        self.arena_state.deinit();
    }

    fn configText(self: *Fake) ![]const u8 {
        const a = self.arena;
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(a, "{\"bundle_id\":\"com.example.acme\",\"app\":{\"repository\":\"example/acme\",\"release\":\"latest\",\"asset\":\"Acme.app.tar.gz\"},");
        if (self.knobs.workspace) |workspace| {
            try text.print(a, "\"build\":{{\"workspace\":\"{s}\"", .{workspace});
        } else {
            try text.appendSlice(a, "\"build\":{\"project\":\"Acme.xcodeproj\"");
        }
        try text.appendSlice(a, ",\"scheme\":\"App\",\"derived_data\":\"DerivedData\",\"wrapper\":\"acme-wrap\"");
        if (self.knobs.destination) |destination| try text.print(a, ",\"destination\":\"{s}\"", .{destination});
        if (self.knobs.configuration) |configuration| try text.print(a, ",\"configuration\":\"{s}\"", .{configuration});
        try text.appendSlice(a, "},\"simulator\":{\"name\":\"Acme live\",\"min_ios\":17");
        if (self.knobs.device) |device| try text.print(a, ",\"device\":\"{s}\"", .{device});
        if (self.knobs.runtime) |runtime| try text.print(a, ",\"runtime\":\"{s}\"", .{runtime});
        if (self.knobs.without) |without| try text.print(a, ",\"without\":{s}", .{without});
        if (self.knobs.services) try text.appendSlice(a, ",\"disabled_services\":[\"com.example.indexer\",\"com.example.tips\",\"com.example.weather\"]");
        try text.appendSlice(a, "}");
        if (self.knobs.storekit) try text.appendSlice(a, ",\"storekit\":\"Products.storekit\"");
        try text.appendSlice(a, ",\"server\":{\"port\":8800},\"flags\":[\"ab_paywall\"]}");
        return text.items;
    }

    fn path(self: *Fake, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.dir, sub });
    }

    fn line(self: *Fake, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena, fmt, args);
    }

    fn write(self: *Fake, sub: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub)) |parent| try self.tmp.dir.createDirPath(fx.io, parent);
        try self.tmp.dir.writeFile(fx.io, .{ .sub_path = sub, .data = data });
    }

    fn expectSameServices(self: *Fake, expected: []const u8, actual: []const u8) !void {
        const want = (try services.kept(self.arena, try self.read(expected))) orelse return error.TestUnexpectedResult;
        const got = (try services.kept(self.arena, try self.read(actual))) orelse return error.TestUnexpectedResult;
        if (!(try services.drift(self.arena, want, got)).none()) {
            std.debug.print("{s} keeps other services disabled than {s}, so it boots unlike the run wants\n", .{ actual, expected });
            return error.TestUnexpectedResult;
        }
    }

    fn expectKept(self: *Fake, sub: []const u8, wanted: []const []const u8) !void {
        const got = (try services.kept(self.arena, try self.read(sub))) orelse return error.TestUnexpectedResult;
        if (!(try services.drift(self.arena, wanted, got)).none()) {
            std.debug.print("{s} keeps other services disabled than the run wants, so the simulator boots with the wrong ones on:\n", .{sub});
            for (got) |service| std.debug.print("  {s}\n", .{service});
            return error.TestUnexpectedResult;
        }
    }

    fn read(self: *Fake, sub: []const u8) ![]const u8 {
        return self.tmp.dir.readFileAlloc(fx.io, sub, self.arena, .limited(1 << 20));
    }

    fn exists(self: *Fake, sub: []const u8) bool {
        self.tmp.dir.access(fx.io, sub, .{}) catch return false;
        return true;
    }

    fn release(self: *Fake, updated_at: []const u8, digest: ?[]const u8) !void {
        const value = if (digest) |d| try self.line("\"{s}\"", .{d}) else "null";
        try self.write("release.json", try self.line("{{\"assets\":[{{\"name\":\"Acme-symbols.zip\",\"size\":1,\"digest\":\"{s}\",\"updatedAt\":\"2026-11-01T00:00:00Z\"}},{{\"name\":\"Acme.app.tar.gz\",\"size\":2048,\"digest\":{s},\"updatedAt\":\"{s}\"}}]}}", .{ fx.digest_b, value, updated_at }));
    }

    const Head = enum { branch, detached };

    fn checkoutFiles(self: *Fake, root: []const u8) !void {
        try self.write(try self.line("{s}/Acme.xcodeproj/project.pbxproj", .{root}), "");
        try self.write(try self.line("{s}/App/Main.swift", .{root}), "let answer = 42\n");
        try self.write(try self.line("{s}/.gitignore", .{root}), "DerivedData/\n");
    }

    fn repo(self: *Fake, head: Head) !void {
        try self.checkoutFiles("checkout");
        try self.branches.appendSlice(self.arena, &.{ "main", "feature/acme-12-x" });
        try self.worktrees.append(self.arena, .{ .root = self.checkout, .main = self.checkout, .branch = if (head == .branch) "feature/acme-12-x" else null });
    }

    fn worktree(self: *Fake, sub: []const u8, branch: []const u8) ![]const u8 {
        try self.checkoutFiles(sub);
        try self.branches.append(self.arena, branch);
        const root = try self.path(sub);
        try self.worktrees.append(self.arena, .{ .root = root, .main = self.checkout, .branch = branch });
        return root;
    }

    fn archive(self: *Fake, name: []const u8, entries: []const Entry) ![]const u8 {
        try self.write(name, try self.line("an archive of {d} entries", .{entries.len}));
        const out = try self.path(name);
        try self.holds(out, entries);
        return out;
    }

    fn holds(self: *Fake, archive_path: []const u8, entries: []const Entry) !void {
        const a = self.shared_state.allocator();
        for (self.archives.items) |*known| {
            if (eql(known.path, archive_path)) {
                known.entries = entries;
                return;
            }
        }
        try self.archives.append(a, .{ .path = try a.dupe(u8, archive_path), .entries = entries });
    }

    fn modified(self: *Fake, name: []const u8, seconds: i64) !void {
        try self.tmp.dir.setTimestamps(fx.io, name, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, seconds) * std.time.ns_per_s } } });
    }

    fn clock(self: *Fake) Clock {
        return .{ .context = self, .now = clockNow, .pause = clockPause };
    }

    fn clockNow(context: *anyopaque) i64 {
        const self: *Fake = @ptrCast(@alignCast(context));
        return self.ms;
    }

    fn clockPause(context: *anyopaque, ms: i64) void {
        const self: *Fake = @ptrCast(@alignCast(context));
        self.pauses += 1;
        self.ms += ms;
        if (self.pauses >= fx.pause_cap) {
            if (self.pauses >= 2 * fx.pause_cap) std.debug.panic("sim paused {d} times and still waits, though the simulator gave it everything it waits for", .{self.pauses});
            self.runaway = true;
            self.dropStoreKit();
        }
        if (self.storekit_drop) |due| {
            if (self.pauses >= due) self.dropStoreKit();
        }
    }

    fn dropStoreKit(self: *Fake) void {
        self.storekit_drop = null;
        const folder = std.fs.path.dirname(self.at(self.arena, fx.storekit_config) catch return).?;
        removeTree(folder);
    }

    fn expectCalm(self: *Fake) !void {
        if (self.runaway) {
            std.debug.print("sim paused {d} times, so with a real clock this wait would never end\n", .{self.pauses});
            return error.TestUnexpectedResult;
        }
    }

    fn opts(self: *Fake) !Opts {
        return .{
            .config = self.config_path,
            .timing = fx.timing,
            .launchd_dir = try self.path("vartmp"),
            .runner = .{ .context = self, .run = answer },
            .builder = .{ .context = self, .build = build },
            .clock = self.clock(),
        };
    }

    fn buildOpts(self: *Fake) !Opts {
        var o = try self.opts();
        o.build = true;
        o.checkout = self.checkout;
        return o;
    }

    fn sim(self: *Fake, o: Opts) u8 {
        var err: Io.Writer.Allocating = .init(self.arena);
        const status = self.simInto(o, &err.writer);
        self.err = err.written();
        return status;
    }

    fn simInto(self: *Fake, o: Opts, err: *Io.Writer) u8 {
        var out: Io.Writer.Allocating = .init(self.arena);
        const app: app_mod.App = .{
            .gpa = self.arena,
            .io = fx.io,
            .environ = &self.environ,
            .ui = .{ .io = fx.io, .out = &out.writer, .err = err },
        };
        const status = run(app, o);
        self.out = out.written();
        return status;
    }

    fn launched(self: *Fake, o: Opts) !std.json.ObjectMap {
        var json_opts = o;
        json_opts.json = true;
        const status = self.sim(json_opts);
        try self.expectCalm();
        if (status != 0) {
            std.debug.print("pfxrun sim exited {d}, so a caller gets no simulator to drive:\n{s}\n{s}\n", .{ status, self.out, self.err });
            return error.TestUnexpectedResult;
        }
        const value = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, self.out, .{});
        return value.object;
    }

    fn refused(self: *Fake, o: Opts, status: u8, error_code: []const u8) ![]const u8 {
        var json_opts = o;
        json_opts.json = true;
        const got = self.sim(json_opts);
        try self.expectCalm();
        if (got != status) {
            std.debug.print("pfxrun sim exited {d}, not {d}, so a caller cannot tell this failure from another:\n{s}\n{s}\n", .{ got, status, self.out, self.err });
            return error.TestUnexpectedResult;
        }
        const value = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, self.out, .{});
        const failure = value.object.get("error").?.object;
        try std.testing.expectEqualStrings(error_code, failure.get("code").?.string);
        return failure.get("message").?.string;
    }

    fn calls(self: *Fake) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (self.log.items) |entry| try out.append(self.arena, try self.arena.dupe(u8, entry));
        return out.items;
    }

    fn imports(self: *Fake) ![]const []const u8 {
        const total = try std.fmt.parseInt(usize, trim(try self.read("imported/count")), 10);
        var out: std.ArrayList([]const u8) = .empty;
        for (1..total + 1) |i| try out.append(self.arena, try self.read(try self.line("imported/{d}", .{i})));
        return out.items;
    }

    fn reset(self: *Fake) !void {
        self.log.clearRetainingCapacity();
        self.pauses = 0;
        self.ms = 0;
        try self.write("imported/count", "0");
    }

    fn defaultsFile(self: *Fake, text: []const u8) ![]const u8 {
        try self.write("defaults.json", text);
        return self.path("defaults.json");
    }

    fn domain(self: *Fake) ![]const u8 {
        return self.path("container/Library/Preferences/" ++ fx.bundle);
    }

    fn exportCall(self: *Fake) ![]const u8 {
        return self.line(fx.defaults_call ++ "export {s} -", .{try self.domain()});
    }

    fn importCall(self: *Fake) ![]const u8 {
        return self.line(fx.defaults_call ++ "import {s} {s}", .{ try self.domain(), try self.path(fx.cache ++ "/" ++ fx.udid ++ ".preferences.plist") });
    }

    fn deleteCall(self: *Fake, key: []const u8) ![]const u8 {
        return self.line(fx.defaults_call ++ "delete {s} {s}", .{ try self.domain(), key });
    }

    fn select(self: *Fake) ![]const u8 {
        return self.line("sqlite3 -readonly -cmd .timeout 5000 {s} SELECT auth_value FROM access WHERE " ++ fx.tracking_row ++ ";", .{try self.path(fx.tcc_db)});
    }

    fn record(self: *Fake, tool: []const u8, args: []const []const u8) Allocator.Error!void {
        const a = self.shared_state.allocator();
        const joined = try std.mem.join(a, " ", args);
        try self.log.append(a, try std.fmt.allocPrint(a, "{s} {s}", .{ tool, joined }));
    }

    fn at(self: *Fake, arena: Allocator, sub: []const u8) Allocator.Error![]const u8 {
        return std.fs.path.join(arena, &.{ self.dir, sub });
    }

    fn answer(context: *anyopaque, arena: Allocator, tool: Tool, args: []const []const u8, environ: *const std.process.Environ.Map) Allocator.Error!Ran {
        const self: *Fake = @ptrCast(@alignCast(context));
        return switch (tool) {
            .xcrun => self.xcrun(arena, args, environ),
            .sqlite3 => self.sqlite3(arena, args),
            .gh => self.gh(arena, args),
            .tar => self.tar(arena, args),
            .plutil => plutil(arena, args),
            .git => self.git(arena, args),
        };
    }

    fn xcrun(self: *Fake, arena: Allocator, args: []const []const u8, environ: *const std.process.Environ.Map) Allocator.Error!Ran {
        try self.record("xcrun", args);
        const k = self.knobs;
        if (eql(arg(args, 0), "--sdk") and eql(arg(args, 1), "iphonesimulator")) {
            if (!k.platform) return refusedWith("xcrun: error: SDK iphonesimulator cannot be located\n");
            return answered(try std.fmt.allocPrint(arena, "{s}/Platforms/iPhoneSimulator.platform\n", .{self.dir}));
        }
        if (!eql(arg(args, 0), "simctl")) return answered("");
        const verb = arg(args, 1);
        const udid = arg(args, 2);
        if (eql(verb, "list")) {
            return answered(slurp(arena, try self.at(arena, if (eql(udid, "devices")) "devices.json" else "runtimes.json")) orelse "");
        }
        if (eql(verb, "create")) return answered(if (eql(udid, fx.template_name)) fx.template_udid ++ "\n" else fx.udid ++ "\n");
        if (eql(verb, "clone")) return if (k.clone_fails) refusedWith(clone_refused) else answered(fx.udid ++ "\n");
        if (eql(verb, "delete")) return if (k.delete_fails) refusedWith(delete_refused) else answered("");
        if (eql(verb, "boot")) {
            if (!k.services_persist) {
                removeTree(try self.at(arena, "disabled"));
                removeTree(try self.at(arena, "vartmp"));
            }
            try self.load(arena, udid);
            return answered("");
        }
        if (eql(verb, "bootstatus")) {
            try self.load(arena, udid);
            return answered("");
        }
        if (eql(verb, "shutdown")) {
            try self.save(arena, udid);
            return answered("");
        }
        if (eql(verb, "install")) {
            if (self.install_probe) |lock| self.held_at_install = lockHeld(lock) catch false;
            return answered("");
        }
        if (eql(verb, "uninstall")) {
            if (k.storekit_dropped) self.storekit_drop = self.pauses + fx.storekit_drop_pauses;
            return answered("");
        }
        if (eql(verb, "get_app_container")) {
            if (eql(arg(args, 4), "data")) return answered(try std.fmt.allocPrint(arena, "{s}/container\n", .{self.dir}));
            return switch (k.container) {
                .found => answered(""),
                .other_error => refusedWith(container_other_error),
                .missing => |times| if (try bump(arena, try self.at(arena, "containers")) <= times and !self.runaway) refusedWith(container_missing) else answered(""),
            };
        }
        if (eql(verb, "launch")) return self.launch(arena, environ);
        if (eql(verb, "spawn")) return self.spawn(arena, args);
        return answered("");
    }

    fn launch(self: *Fake, arena: Allocator, environ: *const std.process.Environ.Map) Allocator.Error!Ran {
        put(try self.at(arena, "launch.env"), try std.fmt.allocPrint(arena, "{s}\n{s}\n{s}\n", .{
            environ.get("SIMCTL_CHILD_DYLD_FRAMEWORK_PATH") orelse "unset",
            environ.get("SIMCTL_CHILD_ACME_MODE") orelse "unset",
            environ.get("PATH") orelse "unset",
        }));
        if (try bump(arena, try self.at(arena, "launches")) <= self.knobs.launch_failures and !self.runaway) return refusedWith(launch_refused);
        if (self.storekit_drop != null) self.dropStoreKit();
        const seen = try self.at(arena, "storekit-at-launch");
        const before = slurp(arena, seen) orelse "";
        const now: []const u8 = if (present(try self.at(arena, fx.storekit_config))) "held\n" else "absent\n";
        put(seen, try std.mem.concat(arena, u8, &.{ before, now }));
        return answered("com.example.acme: 4242\n");
    }

    fn serviceDirs(self: *Fake, arena: Allocator, udid: []const u8) Allocator.Error![2][]const u8 {
        if (eql(udid, fx.udid)) return .{ try self.at(arena, "disabled"), try self.at(arena, "enabled") };
        return .{
            try self.at(arena, try std.fmt.allocPrint(arena, "disabled-{s}", .{udid})),
            try self.at(arena, try std.fmt.allocPrint(arena, "enabled-{s}", .{udid})),
        };
    }

    fn statePath(self: *Fake, arena: Allocator, udid: []const u8) Allocator.Error![]const u8 {
        return self.at(arena, try std.fmt.allocPrint(arena, "vartmp/com.apple.CoreSimulator.SimDevice.{s}/disabled.plist", .{udid}));
    }

    fn load(self: *Fake, arena: Allocator, udid: []const u8) Allocator.Error!void {
        const d = (try self.serviceDirs(arena, udid))[0];
        const text = slurp(arena, try self.statePath(arena, udid)) orelse return;
        if (isDir(d)) return;
        Io.Dir.cwd().createDirPath(fx.io, d) catch {};
        var key: []const u8 = "";
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var rest = raw;
            if (std.mem.indexOf(u8, rest, "<key>")) |open| {
                if (std.mem.indexOfPos(u8, rest, open, "</key>")) |close| {
                    key = rest[open + "<key>".len .. close];
                    rest = rest[close + "</key>".len ..];
                }
            }
            if (key.len > 0 and std.mem.indexOf(u8, rest, "<true/>") != null) {
                put(try std.fs.path.join(arena, &.{ d, key }), "");
                key = "";
            } else if (key.len > 0 and std.mem.indexOf(u8, rest, "<false/>") != null) {
                key = "";
            }
        }
    }

    fn save(self: *Fake, arena: Allocator, udid: []const u8) Allocator.Error!void {
        const dirs = try self.serviceDirs(arena, udid);
        if (!isDir(dirs[0]) and !isDir(dirs[1])) return;
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\">\n<dict>\n");
        for (try filesIn(arena, dirs[0])) |service| try text.print(arena, "\t<key>{s}</key>\n\t<true/>\n", .{service});
        for (try filesIn(arena, dirs[1])) |service| try text.print(arena, "\t<key>{s}</key>\n\t<false/>\n", .{service});
        try text.appendSlice(arena, "</dict>\n</plist>\n");
        put(try self.statePath(arena, udid), text.items);
    }

    fn spawn(self: *Fake, arena: Allocator, args: []const []const u8) Allocator.Error!Ran {
        const dirs = try self.serviceDirs(arena, arg(args, 2));
        const target = arg(args, 5);
        const service = if (std.mem.startsWith(u8, target, "system/")) target["system/".len..] else target;
        const verb = arg(args, 4);
        if (eql(verb, "print-disabled")) {
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(arena, "\n\tdisabled services = {\n");
            for (try filesIn(arena, dirs[0])) |name| try text.print(arena, "\t\t\"{s}\" => disabled\n", .{name});
            for (try filesIn(arena, dirs[1])) |name| try text.print(arena, "\t\t\"{s}\" => enabled\n", .{name});
            try text.appendSlice(arena, "\t}\n");
            return answered(text.items);
        }
        if (eql(verb, "disable") or eql(verb, "enable")) {
            const disabling = eql(verb, "disable");
            const on = if (disabling) dirs[0] else dirs[1];
            const off = if (disabling) dirs[1] else dirs[0];
            put(try std.fs.path.join(arena, &.{ on, service }), "");
            remove(try std.fs.path.join(arena, &.{ off, service }));
            return answered("");
        }
        if (eql(verb, "import")) {
            const n = try bump(arena, try self.at(arena, "imported/count"));
            const text = slurp(arena, arg(args, 6)) orelse "";
            put(try self.at(arena, try std.fmt.allocPrint(arena, "imported/{d}", .{n})), text);
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |entry| {
                if (!std.mem.startsWith(u8, entry, "<key>")) continue;
                const rest = entry["<key>".len..];
                const close = std.mem.indexOf(u8, rest, "</key>") orelse continue;
                const key = rest[0..close];
                if (key.len == 0) continue;
                const sticks = try self.at(arena, try std.fmt.allocPrint(arena, "sticks/{s}", .{key}));
                if (try bump(arena, sticks) >= self.knobs.preferences_stick_on or self.runaway) {
                    put(try self.at(arena, try std.fmt.allocPrint(arena, "prefs/{s}", .{key})), rest[close + "</key>".len ..]);
                }
            }
            return answered("");
        }
        if (eql(verb, "delete")) {
            remove(try self.at(arena, try std.fmt.allocPrint(arena, "prefs/{s}", .{arg(args, 6)})));
            return answered("");
        }
        if (eql(verb, "export")) {
            const prefs = try self.at(arena, "prefs");
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(arena, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\">\n<dict>\n");
            for (try filesIn(arena, prefs)) |key| {
                const value = slurp(arena, try std.fs.path.join(arena, &.{ prefs, key })) orelse "";
                try text.print(arena, "<key>{s}</key>\n{s}\n", .{ key, std.mem.trimEnd(u8, value, "\n") });
            }
            try text.appendSlice(arena, "</dict>\n</plist>\n");
            return answered(text.items);
        }
        return answered("");
    }

    fn sqlite3(self: *Fake, arena: Allocator, args: []const []const u8) Allocator.Error!Ran {
        try self.record("sqlite3", args);
        const tcc = try self.at(arena, "tcc");
        if (eql(arg(args, 0), "-readonly")) return answered(try std.mem.concat(arena, u8, &.{ slurp(arena, tcc) orelse "", "\n" }));
        if (!self.knobs.sqlite_keeps_writes) return answered("");
        const statement = arg(args, 3);
        if (std.mem.startsWith(u8, statement, "DELETE")) {
            put(tcc, "");
        } else if (std.mem.startsWith(u8, statement, "INSERT")) {
            const values = std.mem.lastIndexOf(u8, statement, "VALUES (") orelse return answered("");
            var fields = std.mem.splitSequence(u8, statement[values + "VALUES (".len ..], ", ");
            for (0..3) |_| _ = fields.next();
            const value = fields.next() orelse "";
            const digits = value[0 .. std.mem.indexOfNone(u8, value, "0123456789") orelse value.len];
            put(tcc, digits);
        }
        return answered("");
    }

    fn gh(self: *Fake, arena: Allocator, args: []const []const u8) Allocator.Error!Ran {
        if (self.gh_denied) return refusedWith("HTTP 404: Not Found\n");
        try self.record("gh", args);
        const verb = try std.fmt.allocPrint(arena, "{s} {s}", .{ arg(args, 0), arg(args, 1) });
        if (eql(verb, "release view")) return answered(slurp(arena, try self.at(arena, "release.json")) orelse "");
        if (eql(verb, "release download")) {
            const file = try std.fs.path.join(arena, &.{ arg(args, 8), arg(args, 6) });
            put(file, "the release's archive");
            try self.holds(file, if (self.knobs.bundle_storekit) &acme_and_aux else &acme_without_storekit);
        }
        return answered("");
    }

    fn tar(self: *Fake, arena: Allocator, args: []const []const u8) Allocator.Error!Ran {
        try self.record("tar", args);
        if (args.len != 4 or !eql(args[0], "-xzf") or !eql(args[2], "-C")) {
            return refusedWith(try std.fmt.allocPrint(arena, "tar: the fake answers only tar -xzf <archive> -C <folder>, not {s}\n", .{try std.mem.join(arena, " ", args)}));
        }
        const archive_path = args[1];
        const into = args[3];
        if (!present(archive_path)) return refusedWith(try std.fmt.allocPrint(arena, "tar: Error opening archive: Failed to open '{s}'\n", .{archive_path}));
        if (!isDir(into)) return refusedWith(try std.fmt.allocPrint(arena, "tar: could not chdir to '{s}'\n", .{into}));
        const entries = for (self.archives.items) |known| {
            if (eql(known.path, archive_path)) break known.entries;
        } else return refusedWith("tar: Error opening archive: Unrecognized archive format\n");
        for (entries) |entry| {
            const target = try std.fs.path.join(arena, &.{ into, entry.path });
            if (entry.link) |link| {
                Io.Dir.cwd().createDirPath(fx.io, std.fs.path.dirname(target).?) catch {};
                Io.Dir.cwd().symLink(fx.io, link, target, .{}) catch return refusedWith("tar: the fake could not write a symlink\n");
            } else {
                put(target, entry.data);
            }
        }
        return answered("");
    }

    fn plutil(arena: Allocator, args: []const []const u8) Allocator.Error!Ran {
        const head = try std.mem.join(arena, " ", args[0..@min(args.len, 5)]);
        if (!eql(head, "-extract CFBundleIdentifier raw -o -") and !eql(head, "-extract MCMMetadataIdentifier raw -o -")) {
            return refusedWith(try std.fmt.allocPrint(arena, "plutil: unexpected {s}\n", .{try std.mem.join(arena, " ", args)}));
        }
        const file = arg(args, 5);
        return if (slurp(arena, file)) |text| answered(text) else refusedWith(try std.fmt.allocPrint(arena, "cat: {s}: No such file or directory\n", .{file}));
    }

    fn git(self: *Fake, arena: Allocator, args: []const []const u8) Allocator.Error!Ran {
        try self.record("git", args);
        if (!eql(arg(args, 0), "-C")) return refusedWith("git: the fake answers only git -C\n");
        const from = arg(args, 1);
        var found: ?Worktree = null;
        for (self.worktrees.items) |tree| {
            const inside = eql(from, tree.root) or (std.mem.startsWith(u8, from, tree.root) and from.len > tree.root.len and from[tree.root.len] == '/');
            if (inside and (found == null or tree.root.len > found.?.root.len)) found = tree;
        }
        const tree = found orelse return refusedWith("fatal: not a git repository (or any of the parent directories): .git\n");
        const asked = try std.mem.join(arena, " ", args[2..]);
        if (eql(asked, "rev-parse --show-toplevel")) return answered(try std.fmt.allocPrint(arena, "{s}\n", .{tree.root}));
        if (eql(asked, "rev-parse --abbrev-ref HEAD")) return answered(try std.fmt.allocPrint(arena, "{s}\n", .{tree.branch orelse "HEAD"}));
        if (eql(asked, "rev-parse --path-format=absolute --git-common-dir")) return answered(try std.fmt.allocPrint(arena, "{s}/.git\n", .{tree.main}));
        if (eql(asked, "rev-parse HEAD")) return answered(fake_commit ++ "\n");
        if (eql(asked, "for-each-ref --format=%(refname:short) refs/heads")) {
            return switch (self.knobs.branches) {
                .broken => .{ .ok = false, .out = "main\n", .err = "fatal: bad object refs/heads/broken\n" },
                .none => answered(""),
                .listed => listed: {
                    const sorted = try arena.dupe([]const u8, self.branches.items);
                    std.mem.sort([]const u8, sorted, {}, lessThan);
                    var text: std.ArrayList(u8) = .empty;
                    for (sorted) |branch| try text.print(arena, "{s}\n", .{branch});
                    break :listed answered(text.items);
                },
            };
        }
        return refusedWith(try std.fmt.allocPrint(arena, "git: the fake does not answer {s}\n", .{asked}));
    }

    fn build(context: *anyopaque, app: app_mod.App, o: build_cmd.Opts) u8 {
        const self: *Fake = @ptrCast(@alignCast(context));
        const arena = app.gpa;
        {
            self.record("xcodebuild", o.argv[1..]) catch return 1;
            const a = self.shared_state.allocator();
            self.built = .{ .cwd = a.dupe(u8, o.cwd orelse "") catch return 1, .products = a.dupe(u8, o.products orelse "") catch return 1 };
        }
        app.ui.info("pfxrun: slot 1: synced 0 changed files in 0ms", .{});
        const log = o.log.?;
        if (self.knobs.build_skipped) if (o.skip) |skip| {
            skip.skipped = true;
            skip.slot = 1;
        };
        if (self.knobs.build_fails) {
            log.writeAll(build_failed_lines) catch {};
            return 65;
        }
        var configuration: []const u8 = "";
        for (o.argv, 0..) |word, i| {
            if (eql(word, "-configuration") and i + 1 < o.argv.len) configuration = o.argv[i + 1];
        }
        const products = std.fs.path.join(arena, &.{ o.cwd.?, o.products.?, "Build", "Products", std.fmt.allocPrint(arena, "{s}-iphonesimulator", .{configuration}) catch return 1, "Acme.app" }) catch return 1;
        put(std.fs.path.join(arena, &.{ products, "Info.plist" }) catch return 1, fx.bundle);
        put(std.fs.path.join(arena, &.{ products, "Products.storekit" }) catch return 1, fx.bundle_products);
        log.writeAll("** BUILD SUCCEEDED **\n") catch {};
        return 0;
    }
};

fn expectCalls(want: []const []const u8, got: []const []const u8) !void {
    var same = want.len == got.len;
    if (same) {
        for (want, got) |w, g| {
            if (!eql(w, g)) same = false;
        }
    }
    if (same) return;
    std.debug.print("pfxrun sim ran other commands than it should, so the simulator ends up other than the caller asked:\n", .{});
    for (0..@max(want.len, got.len)) |i| {
        const w = if (i < want.len) want[i] else "";
        const g = if (i < got.len) got[i] else "";
        const mark: []const u8 = if (eql(w, g)) "  " else "≠ ";
        std.debug.print("{s}want: {s}\n  got:  {s}\n", .{ mark, w, g });
    }
    return error.TestExpectedEqual;
}

fn count(entries: []const []const u8, prefix: []const u8) usize {
    var n: usize = 0;
    for (entries) |entry| {
        if (std.mem.startsWith(u8, entry, prefix)) n += 1;
    }
    return n;
}

fn mentioning(entries: []const []const u8, fragment: []const u8) usize {
    var n: usize = 0;
    for (entries) |entry| {
        if (std.mem.indexOf(u8, entry, fragment) != null) n += 1;
    }
    return n;
}

fn position(entries: []const []const u8, prefix: []const u8, from: usize) ?usize {
    for (entries[from..], from..) |entry, i| {
        if (std.mem.startsWith(u8, entry, prefix)) return i;
    }
    return null;
}

fn expectMentions(text: []const u8, fragments: []const []const u8) !void {
    for (fragments) |fragment| {
        if (std.mem.indexOf(u8, text, fragment) == null) {
            std.debug.print("\"{s}\" is missing, so whoever reads this cannot act on it:\n{s}\n", .{ fragment, text });
            return error.TestExpectedMention;
        }
    }
}

fn expectAbsent(text: []const u8, fragments: []const []const u8) !void {
    for (fragments) |fragment| {
        if (std.mem.indexOf(u8, text, fragment) != null) {
            std.debug.print("\"{s}\" is said although it did not happen:\n{s}\n", .{ fragment, text });
            return error.TestUnexpectedMention;
        }
    }
}

fn expectInOrder(text: []const u8, fragments: []const []const u8) !void {
    var at: usize = 0;
    for (fragments) |fragment| {
        const found = std.mem.indexOfPos(u8, text, at, fragment) orelse {
            std.debug.print("\"{s}\" is missing or out of order, so the progress misleads whoever watches it:\n{s}\n", .{ fragment, text });
            return error.TestExpectedOrder;
        };
        at = found + fragment.len;
    }
}

fn sortedCalls(arena: Allocator, entries: []const []const u8) ![]const []const u8 {
    const copy = try arena.dupe([]const u8, entries);
    std.mem.sort([]const u8, copy, {}, lessThan);
    return copy;
}

fn launchdList(arena: Allocator, kept: []const []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n<dict>\n");
    for (kept) |service| try text.print(arena, "\t<key>{s}</key>\n\t<true/>\n", .{service});
    try text.appendSlice(arena, "</dict>\n</plist>\n");
    return text.items;
}

fn lockHeld(path: []const u8) !bool {
    const file = try Io.Dir.cwd().openFile(fx.io, path, .{ .mode = .read_write });
    defer file.close(fx.io);
    if (try file.tryLock(fx.io, .exclusive)) {
        file.unlock(fx.io);
        return false;
    }
    return true;
}

fn field(object: std.json.ObjectMap, key: []const u8) std.json.Value {
    return object.get(key) orelse {
        std.debug.print("the result has no \"{s}\", and a caller reading it breaks\n", .{key});
        return .null;
    };
}

test "only an app that is not there yet counts as not installed: NSPOSIXErrorDomain code 2 exactly, not code 22 or another domain" {
    try std.testing.expect(appMissing("An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=2):\nNo such file or directory"));
    try std.testing.expect(appMissing("failed (domain=NSPOSIXErrorDomain, code=2"));
    try std.testing.expect(appMissing("(domain=NSPOSIXErrorDomain, code=22) then (domain=NSPOSIXErrorDomain, code=2)"));
    try std.testing.expect(!appMissing("An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=22):"));
    try std.testing.expect(!appMissing("An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=2):"));
    try std.testing.expect(!appMissing("An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=3):"));
}

test "the pid comes from what simctl launch prints after the bundle id, and nothing else reads as one" {
    try std.testing.expectEqual(@as(?i64, 4242), pidOf("com.example.acme: 4242\n"));
    try std.testing.expectEqual(@as(?i64, null), pidOf("com.example.acme"));
    try std.testing.expectEqual(@as(?i64, null), pidOf("com.example.acme: soon"));
}

test "a build folder gets one lock of its own under pfxrun's cache, and another folder another" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cache = try cacheDir(arena, "/Users/me");
    try std.testing.expectEqualStrings("/Users/me/Library/Caches/pfxrun", cache);
    const first = try productsLock(arena, cache, "/Users/me/src/app/DerivedData");
    try std.testing.expectEqualStrings(first, try productsLock(arena, cache, "/Users/me/src/app/DerivedData"));
    try std.testing.expect(std.mem.startsWith(u8, first, "/Users/me/Library/Caches/pfxrun/products-"));
    if (eql(first, try productsLock(arena, cache, "/Users/me/src/app-2/DerivedData"))) {
        std.debug.print("two worktrees' build folders share a lock, so one waits for the other's install for nothing\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "with the release app, sim clones its simulator from a new template, installs the app, answers the prompts, writes the preferences, launches it and prints the result" {
    var fake: Fake = undefined;
    try fake.init(.{});
    defer fake.deinit();
    var o = try fake.opts();
    o.defaults = try fake.defaultsFile("{\"acmeServerPort\": 8800, \"acmeTitle\": \"Tom & Jerry\", \"acmeOnboarded\": true, \"acmeLegacy\": null}");
    o.privacy = &.{ .{ .service = "tracking", .action = .grant }, .{ .service = "location", .action = .grant } };
    const result = try fake.launched(o);

    const cache = try fake.path(fx.cache);
    const unpacked = try fake.line("{s}/Acme", .{cache});
    try expectCalls(&.{
        "xcrun simctl list devices -j",
        "xcrun simctl list runtimes -j",
        "xcrun simctl list devices -j",
        "xcrun simctl create " ++ fx.template_name ++ " " ++ fx.device_type ++ " " ++ fx.runtime,
        "xcrun simctl bootstatus " ++ fx.template_udid ++ " -b",
        "xcrun simctl shutdown " ++ fx.template_udid,
        "xcrun simctl clone " ++ fx.template_udid ++ " Acme live",
        "gh release view latest -R example/acme --json assets",
        try fake.line("gh release download latest -R example/acme -p Acme.app.tar.gz -D {s} --clobber", .{cache}),
        try fake.line("tar -xzf {s}/Acme.app.tar.gz -C {s}", .{ cache, unpacked }),
        "xcrun simctl bootstatus " ++ fx.udid ++ " -b",
        "xcrun simctl terminate " ++ fx.udid ++ " " ++ fx.bundle,
        try fake.line("xcrun simctl install " ++ fx.udid ++ " {s}/Acme.app", .{unpacked}),
        fx.installed_asked,
        fx.installed_asked ++ " data",
        try fake.select(),
        "xcrun simctl privacy " ++ fx.udid ++ " grant location " ++ fx.bundle,
        "xcrun simctl terminate " ++ fx.udid ++ " " ++ fx.bundle,
        try fake.exportCall(),
        try fake.importCall(),
        try fake.exportCall(),
        "xcrun --sdk iphonesimulator --show-sdk-platform-path",
        fx.launch_call,
    }, try fake.calls());

    const imported = try fake.imports();
    try std.testing.expectEqual(@as(usize, 1), imported.len);
    try std.testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\<key>acmeOnboarded</key><true/>
        \\<key>acmeServerPort</key><integer>8800</integer>
        \\<key>acmeTitle</key><string>Tom &amp; Jerry</string>
        \\</dict>
        \\</plist>
        \\
    , imported[0]);
    try std.testing.expect(!fake.exists(fx.cache ++ "/" ++ fx.udid ++ ".preferences.plist"));
    try std.testing.expectEqualStrings(fx.digest_a, try fake.read(fx.cache ++ "/Acme.asset"));
    try std.testing.expect(!fake.exists(fx.cache ++ "/Acme.app.tar.gz"));

    try std.testing.expectEqualStrings(fx.udid, field(result, "udid").string);
    try std.testing.expectEqualStrings("Acme live", field(result, "simulator").string);
    try std.testing.expectEqualStrings(fx.bundle, field(result, "bundle_id").string);
    try std.testing.expectEqualStrings(try fake.line("{s}/Acme.app", .{unpacked}), field(result, "app").string);
    const source = field(result, "source").object;
    try std.testing.expectEqualStrings("release", field(source, "kind").string);
    try std.testing.expect(field(source, "commit") == .null);
    try std.testing.expectEqualStrings("example/acme", field(source, "repository").string);
    try std.testing.expectEqualStrings("latest", field(source, "release").string);
    try std.testing.expectEqualStrings("Acme.app.tar.gz", field(source, "asset").string);
    try std.testing.expectEqualStrings(fx.digest_a, field(source, "version").string);
    try std.testing.expect(field(source, "path") == .null);
    try std.testing.expect(field(result, "fresh").bool);
    try std.testing.expectEqual(@as(i64, 4242), field(result, "pid").integer);
    try std.testing.expect(field(result, "seconds") == .float or field(result, "seconds") == .integer);
    var steps: std.ArrayList([]const u8) = .empty;
    for (field(result, "steps").array.items) |step| try steps.append(fake.arena, field(step.object, "step").string);
    try expectCalls(&.{ "simulator", "template", "template_shutdown", "clone", "release", "download", "unpack", "boot", "install", "privacy", "defaults", "launch" }, steps.items);
}

test "without --json sim prints the simulator's UDID alone on stdout and its progress as lines on stderr, in the order it takes the steps" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.template_simulators });
    defer fake.deinit();
    try std.testing.expectEqual(@as(u8, 0), fake.sim(try fake.opts()));

    try std.testing.expectEqualStrings(fx.udid ++ "\n", fake.out);
    try expectInOrder(fake.err, &.{
        "pfxrun: looking for simulator Acme live…\n",
        "pfxrun: cloning simulator Acme live from template " ++ fx.template_name ++ "…\n",
        "pfxrun: checking release latest of example/acme…\n",
        "pfxrun: downloading Acme.app.tar.gz from release latest of example/acme…\n",
        "pfxrun: unpacking Acme.app.tar.gz…\n",
        "pfxrun: waiting for the simulator to boot…\n",
        "pfxrun: installing the app…\n",
        "pfxrun: launching the app…\n",
        "pfxrun: launched com.example.acme (pid 4242) on Acme live (" ++ fx.udid ++ ") in ",
    });
    try expectAbsent(fake.err, &.{ "creating simulator template", "answering privacy prompts", "writing the app's preferences" });
}

test "with --events every stderr line is one JSON object: each step starts and ends in order, the download names the file to watch and its size, and a failure ends with an error event" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.template_simulators });
    defer fake.deinit();
    var o = try fake.opts();
    o.events = true;
    try std.testing.expectEqual(@as(u8, 0), fake.sim(o));

    var started: std.ArrayList([]const u8) = .empty;
    var ended: std.ArrayList([]const u8) = .empty;
    var watch: ?std.json.ObjectMap = null;
    var lines = std.mem.splitScalar(u8, trim(fake.err), '\n');
    while (lines.next()) |text| {
        const value = std.json.parseFromSliceLeaky(std.json.Value, fake.arena, text, .{}) catch {
            std.debug.print("a line on stderr is not JSON, so a caller reading the events stops at it: {s}\n", .{text});
            return error.TestUnexpectedResult;
        };
        const event = field(value.object, "event").string;
        const step = field(value.object, "step");
        if (eql(event, "start")) {
            try started.append(fake.arena, step.string);
            if (eql(step.string, "download")) watch = field(value.object, "watch").object;
        }
        if (eql(event, "done")) try ended.append(fake.arena, step.string);
    }
    const order = [_][]const u8{ "simulator", "clone", "release", "download", "unpack", "boot", "install", "launch" };
    try expectCalls(&order, started.items);
    try expectCalls(&order, ended.items);
    try std.testing.expectEqualStrings(try fake.path(fx.cache ++ "/Acme.app.tar.gz"), field(watch.?, "path").string);
    try std.testing.expectEqual(@as(i64, 2048), field(watch.?, "total_bytes").integer);

    try fake.write("release.json", "{\"assets\":[]}");
    try fake.reset();
    try std.testing.expectEqual(code.release_failed, fake.sim(o));
    const all = trim(fake.err);
    const last = all[std.mem.lastIndexOfScalar(u8, all, '\n').? + 1 ..];
    const value = try std.json.parseFromSliceLeaky(std.json.Value, fake.arena, last, .{});
    try std.testing.expectEqualStrings("error", field(value.object, "event").string);
    try std.testing.expectEqualStrings("release_failed", field(value.object, "code").string);
    try expectMentions(all, &.{"{\"event\":\"failed\",\"step\":\"release\""});
}

test "a tracking answer that TCC.db already holds is left alone without a reboot, and the other answers reach simctl privacy in the order given" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .tracking = "0" });
    defer fake.deinit();
    var o = try fake.opts();
    o.privacy = &.{ .{ .service = "location", .action = .reset }, .{ .service = "location-always", .action = .revoke }, .{ .service = "tracking", .action = .revoke }, .{ .service = "photos", .action = .grant } };
    _ = try fake.launched(o);

    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl shutdown"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl boot "));
    try std.testing.expectEqual(@as(usize, 1), count(calls, "sqlite3 "));
    const first = position(calls, "xcrun simctl privacy", 0).?;
    try expectCalls(&.{
        "xcrun simctl privacy " ++ fx.udid ++ " reset location " ++ fx.bundle,
        "xcrun simctl privacy " ++ fx.udid ++ " revoke location-always " ++ fx.bundle,
        "xcrun simctl privacy " ++ fx.udid ++ " grant photos " ++ fx.bundle,
    }, calls[first .. first + 3]);
    try std.testing.expectEqual(@as(usize, 3), count(calls, "xcrun simctl privacy"));
}

test "a tracking answer that differs is written into TCC.db while the simulator is shut down, then it boots, the app is checked and the row is read back" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .tracking = "0" });
    defer fake.deinit();
    var o = try fake.opts();
    o.privacy = &.{.{ .service = "tracking", .action = .grant }};
    _ = try fake.launched(o);

    const insert = try fake.line("sqlite3 -cmd .timeout 5000 {s} INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, flags, last_reminded, one_time_reprompt_eligible) VALUES ('kTCCServiceUserTracking', '" ++ fx.bundle ++ "', 0, 2, 2, 1, 0, 0, 0);", .{try fake.path(fx.tcc_db)});
    const select = try fake.select();
    const calls = try fake.calls();
    const first_select = position(calls, select, 0).?;
    const shutdown = position(calls, "xcrun simctl shutdown " ++ fx.udid, first_select).?;
    const written = position(calls, insert, shutdown).?;
    const boot = position(calls, "xcrun simctl boot " ++ fx.udid, written).?;
    const bootstatus = position(calls, "xcrun simctl bootstatus " ++ fx.udid ++ " -b", boot).?;
    const installed = position(calls, fx.installed_asked, bootstatus).?;
    try std.testing.expectEqual(installed + 1, position(calls, select, installed).?);
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl shutdown"));
    try std.testing.expectEqualStrings("2", try fake.read("tcc"));
    try expectMentions(fake.err, &.{"pfxrun: rebooting the simulator so the tracking answer takes…"});
}

test "tracking=reset deletes the tracking row, so the app asks again" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .tracking = "2" });
    defer fake.deinit();
    var o = try fake.opts();
    o.privacy = &.{.{ .service = "tracking", .action = .reset }};
    _ = try fake.launched(o);

    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, try fake.line("sqlite3 -cmd .timeout 5000 {s} DELETE FROM access WHERE " ++ fx.tracking_row ++ ";", .{try fake.path(fx.tcc_db)})));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl privacy"));
    try std.testing.expectEqualStrings("", try fake.read("tcc"));
}

test "a tracking answer that does not survive the reboot stops sim with what it wrote and what it found, before the launch" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .tracking = "0", .sqlite_keeps_writes = false });
    defer fake.deinit();
    var o = try fake.opts();
    o.privacy = &.{.{ .service = "tracking", .action = .grant }};
    const message = try fake.refused(o, code.privacy_failed, "privacy_failed");
    try expectMentions(message, &.{ "auth_value \"2\"", "\"0\"", fx.udid });
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun simctl launch"));
}

test "get_app_container failing right after install for another reason than a missing app stops sim at once with simctl's message" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .container = .other_error });
    defer fake.deinit();
    var o = try fake.opts();
    o.fresh = true;
    const message = try fake.refused(o, code.install_failed, "install_failed");
    try expectMentions(message, &.{ "get_app_container", "domain=com.apple.CoreSimulator.SimError, code=405", "Unable to lookup in current state: Shutdown" });
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl get_app_container"));
    try std.testing.expectEqualStrings(fx.installed_asked, calls[calls.len - 1]);
}

test "an app that is not registered yet right after install is asked for again until it is, and one missing before the install makes the run fresh" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .container = .{ .missing = 2 } });
    defer fake.deinit();
    var o = try fake.opts();
    o.defaults = try fake.defaultsFile("{\"acmeServerPort\": 8800}");
    const result = try fake.launched(o);

    const calls = try fake.calls();
    const install = position(calls, "xcrun simctl install", 0).?;
    try std.testing.expectEqualStrings(fx.installed_asked, calls[install - 2]);
    try std.testing.expectEqualStrings(fx.installed_asked, calls[install + 1]);
    try std.testing.expectEqualStrings(fx.installed_asked, calls[install + 2]);
    try std.testing.expectEqualStrings(fx.installed_asked ++ " data", calls[install + 3]);
    try std.testing.expectEqual(@as(u32, 1), fake.pauses);
    try std.testing.expect(field(result, "fresh").bool);
}

test "an app that is never registered after its install is asked for at every pause until the install limit and then stops sim, naming the limit" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .container = .{ .missing = 1_000_000 } });
    defer fake.deinit();
    const message = try fake.refused(try fake.opts(), code.install_failed, "install_failed");
    try expectMentions(message, &.{ "was not registered on " ++ fx.udid ++ " within 2s of its install", "code=2" });
    const calls = try fake.calls();
    const install = position(calls, "xcrun simctl install", 0).?;
    try std.testing.expectEqual(@as(usize, 5), count(calls[install..], fx.installed_asked));
    try std.testing.expectEqual(@as(u32, 4), fake.pauses);
    try std.testing.expectEqual(@as(i64, 2_000), fake.ms);
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl launch"));
}

test "an app already on a simulator sim found is not fresh, and the same run with --fresh uninstalls it first and is" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    const kept = try fake.launched(try fake.opts());
    try std.testing.expect(!field(kept, "fresh").bool);
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun simctl uninstall"));

    try fake.reset();
    var o = try fake.opts();
    o.fresh = true;
    const fresh = try fake.launched(o);
    try std.testing.expect(field(fresh, "fresh").bool);
    const calls = try fake.calls();
    const uninstall = position(calls, "xcrun simctl uninstall " ++ fx.udid ++ " " ++ fx.bundle, 0).?;
    try std.testing.expect(uninstall < position(calls, "xcrun simctl install", 0).?);
    try std.testing.expectEqual(@as(usize, 0), count(calls[0..uninstall], "xcrun simctl get_app_container"));
}

test "a launch that fails with No such process right after a boot is retried until the app starts" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .launch_failures = 2 });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    try std.testing.expectEqual(@as(usize, 3), count(try fake.calls(), fx.launch_call));
    try std.testing.expectEqual(@as(u32, 2), fake.pauses);
}

test "a launch that keeps failing is tried at every pause until the launch limit, then stops sim with simctl's last message and the limit" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .launch_failures = 1_000_000 });
    defer fake.deinit();
    const message = try fake.refused(try fake.opts(), code.launch_failed, "launch_failed");
    try expectMentions(message, &.{ "did not launch " ++ fx.bundle ++ " within 2s", "No such process" });
    try std.testing.expectEqual(@as(usize, 5), count(try fake.calls(), fx.launch_call));
    try std.testing.expectEqual(@as(u32, 4), fake.pauses);
}

test "sim launches the app with the simulator platform's frameworks on its framework path, the caller's launch environment and the rest of its environment kept" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .launch_failures = 1 });
    defer fake.deinit();
    var o = try fake.opts();
    o.launch_env = &.{.{ .key = "ACME_MODE", .value = "demo" }};
    _ = try fake.launched(o);

    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun --sdk iphonesimulator --show-sdk-platform-path"));
    try std.testing.expectEqual(@as(usize, 2), count(calls, "xcrun simctl launch"));
    try std.testing.expectEqualStrings(
        try fake.line("{s}/Platforms/iPhoneSimulator.platform/Developer/Library/Frameworks\ndemo\n{s}\n", .{ fake.dir, fake.environ.get("PATH").? }),
        try fake.read("launch.env"),
    );
}

test "when xcrun cannot name the simulator platform, sim launches the app without the framework path all the same" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .platform = false });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    try std.testing.expect(std.mem.startsWith(u8, try fake.read("launch.env"), "unset\nunset\n"));
    try std.testing.expectEqual(@as(usize, 1), count(try fake.calls(), "xcrun simctl launch"));
}

test "without --defaults sim neither reads nor writes the app's preferences, nor asks for its data container" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.defaults_call));
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.installed_asked ++ " data"));
    try std.testing.expect(position(calls, "xcrun simctl terminate", position(calls, "xcrun simctl install", 0).?) != null);
}

test "preferences that do not read back as written are written again, and each mismatch is noted on stderr" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .preferences_stick_on = 2 });
    defer fake.deinit();
    var o = try fake.opts();
    o.defaults = try fake.defaultsFile("{\"acmeServerPort\": 8800, \"acmeTitle\": \"Hi\"}");
    _ = try fake.launched(o);

    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 3), count(calls, try fake.exportCall()));
    try std.testing.expectEqual(@as(usize, 2), count(calls, try fake.importCall()));
    const imported = try fake.imports();
    try std.testing.expectEqual(@as(usize, 2), imported.len);
    try std.testing.expectEqualStrings(imported[0], imported[1]);
    try std.testing.expectEqual(@as(u32, 1), fake.pauses);
    try expectMentions(fake.err, &.{ "acmeServerPort: wanted 8800, found nothing", "acmeTitle: wanted \"Hi\", found nothing" });
}

test "preferences that already hold every value sim wants are only read, with one export and no import or delete" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    try fake.write("prefs/acmeServerPort", "<integer>8800</integer>");
    try fake.write("prefs/acmeBoxes", "<array><dict><key>price</key><real>9.9900000000000002</real></dict></array>");
    var o = try fake.opts();
    o.defaults = try fake.defaultsFile("{\"acmeServerPort\": 8800, \"acmeBoxes\": [{\"price\": 9.99}], \"acmeLegacy\": null}");
    _ = try fake.launched(o);

    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, fx.defaults_call));
    try std.testing.expect(position(calls, try fake.exportCall(), 0).? < position(calls, fx.launch_call, 0).?);
    try std.testing.expectEqual(@as(usize, 0), (try fake.imports()).len);
    try expectAbsent(fake.err, &.{"writing them again"});
}

test "sim deletes only the keys the app's preferences hold and imports only the keys that differ, so the app's own keys stay as they are" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    try fake.write("prefs/acmeLocale", "<string>de_DE</string>");
    try fake.write("prefs/acmeServerPort", "<integer>8800</integer>");
    try fake.write("prefs/acmeSubscribed", "<true/>");
    var o = try fake.opts();
    o.defaults = try fake.defaultsFile("{\"acmeServerPort\": 8800, \"acmeTitle\": \"Hi\", \"acmeLocale\": null, \"acmeLanguages\": null}");
    _ = try fake.launched(o);

    const calls = try fake.calls();
    const delete = position(calls, try fake.deleteCall("acmeLocale"), 0).?;
    try std.testing.expect(position(calls, try fake.exportCall(), 0).? < delete);
    try std.testing.expect(position(calls, try fake.exportCall(), delete) != null);
    try std.testing.expectEqual(@as(usize, 1), count(calls, fx.defaults_call ++ "delete"));
    const imported = try fake.imports();
    try std.testing.expectEqual(@as(usize, 1), imported.len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, imported[0], "\n<key>"));
    try expectMentions(imported[0], &.{"\n<key>acmeTitle</key><string>Hi</string>\n"});
    try std.testing.expect(!fake.exists("prefs/acmeLocale"));
    try std.testing.expectEqualStrings("<true/>", try fake.read("prefs/acmeSubscribed"));
}

test "preferences that never hold stop sim before the launch with every key's wanted and found value" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .preferences_stick_on = 1_000_000 });
    defer fake.deinit();
    var o = try fake.opts();
    o.defaults = try fake.defaultsFile("{\"acmeServerPort\": 8800, \"acmeOnboarded\": false}");
    const message = try fake.refused(o, code.defaults_failed, "defaults_failed");
    try expectMentions(message, &.{ "acmeServerPort: wanted 8800, found nothing", "acmeOnboarded: wanted false, found nothing", "within 2s" });
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun simctl launch"));
    try std.testing.expectEqual(@as(usize, 5), (try fake.imports()).len);
    try std.testing.expectEqual(@as(u32, 4), fake.pauses);
}

test "a defaults file with a null inside a value stops sim before any simctl, naming where the null is" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    var o = try fake.opts();
    o.defaults = try fake.defaultsFile("{\"acmeBoxes\": [{\"title\": null}]}");
    const message = try fake.refused(o, code.input_invalid, "defaults_invalid");
    try expectMentions(message, &.{"acmeBoxes[0].title"});
    try std.testing.expectEqual(@as(usize, 0), (try fake.calls()).len);
}

const Round = struct { updated_at: []const u8, digest: ?[]const u8, downloads: usize };

fn expectRound(fake: *Fake, round: Round, kept: []const u8) !void {
    try fake.reset();
    try fake.release(round.updated_at, round.digest);
    const result = try fake.launched(try fake.opts());
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, "gh release view"));
    try std.testing.expectEqual(round.downloads, count(calls, "gh release download"));
    try std.testing.expectEqual(round.downloads, count(calls, "tar "));
    try std.testing.expectEqual(@as(usize, 1), count(calls, try fake.line("xcrun simctl install " ++ fx.udid ++ " {s}/Acme/Acme.app", .{try fake.path(fx.cache)})));
    try std.testing.expectEqualStrings(kept, try fake.read(fx.cache ++ "/Acme.asset"));
    try std.testing.expectEqualStrings(kept, field(field(result, "source").object, "version").string);
}

test "the release app is downloaded again only when its asset's digest changes, not when the same file is uploaded again" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    for ([_]Round{
        .{ .updated_at = "2026-11-10T09:00:00Z", .digest = fx.digest_a, .downloads = 1 },
        .{ .updated_at = "2026-11-10T12:30:00Z", .digest = fx.digest_a, .downloads = 0 },
        .{ .updated_at = "2026-11-10T12:30:00Z", .digest = fx.digest_a, .downloads = 0 },
        .{ .updated_at = "2026-11-11T08:00:00Z", .digest = fx.digest_b, .downloads = 1 },
    }) |round| try expectRound(&fake, round, round.digest.?);
}

test "an asset without a digest is downloaded again only when its updatedAt changes, and once more when it gains a digest" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    try expectRound(&fake, .{ .updated_at = "2026-11-10T09:00:00Z", .digest = null, .downloads = 1 }, "2026-11-10T09:00:00Z");
    try expectRound(&fake, .{ .updated_at = "2026-11-10T09:00:00Z", .digest = null, .downloads = 0 }, "2026-11-10T09:00:00Z");
    try expectRound(&fake, .{ .updated_at = "2026-11-10T12:30:00Z", .digest = null, .downloads = 1 }, "2026-11-10T12:30:00Z");
    try expectRound(&fake, .{ .updated_at = "2026-11-10T12:30:00Z", .digest = fx.digest_a, .downloads = 1 }, fx.digest_a);
    try expectRound(&fake, .{ .updated_at = "2026-11-10T12:30:00Z", .digest = fx.digest_a, .downloads = 0 }, fx.digest_a);
}

test "a release without the app's asset stops sim naming the release, the repository and the asset, and gh failing says how to sign in" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    try fake.write("release.json", "{\"assets\":[{\"name\":\"Acme-symbols.zip\",\"updatedAt\":\"2026-11-01T00:00:00Z\"}]}");
    const message = try fake.refused(try fake.opts(), code.release_failed, "release_failed");
    try expectMentions(message, &.{ "latest", "example/acme", "Acme.app.tar.gz" });
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "gh release download"));

    fake.gh_denied = true;
    const denied = try fake.refused(try fake.opts(), code.release_failed, "release_failed");
    try expectMentions(denied, &.{ "gh auth login", "example/acme", "HTTP 404: Not Found" });
}

test "a simulator given by --udid is used as is, never cloned or slimmed, and one simctl does not list stops sim naming it" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .services = true });
    defer fake.deinit();
    var unknown = try fake.opts();
    unknown.udid = "FFFFFFFF-0000-0000-0000-000000000000";
    const message = try fake.refused(unknown, code.no_simulator, "no_simulator");
    try expectMentions(message, &.{"FFFFFFFF-0000-0000-0000-000000000000"});
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun simctl list runtimes"));

    try fake.reset();
    var known = try fake.opts();
    known.udid = fx.udid;
    const result = try fake.launched(known);
    try std.testing.expectEqualStrings(fx.udid, field(result, "udid").string);
    try std.testing.expectEqualStrings("Acme live", field(result, "simulator").string);
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl list runtimes"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl create"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl clone"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.launchctl));
    try std.testing.expect(!fake.exists(fx.template_lock));
}

test "without an iOS runtime from the config's minimum sim stops before making anything, and says how to get one" {
    var fake: Fake = undefined;
    try fake.init(.{});
    defer fake.deinit();
    try fake.write("runtimes.json", "{\"runtimes\":[" ++ devices.old_runtime ++ "]}");
    const message = try fake.refused(try fake.opts(), code.no_simulator, "no_simulator");
    try expectMentions(message, &.{ "iOS 17", "Xcode" });
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun simctl create"));
}

test "a new simulator is a clone of the app's template, made first when there is none: created, booted once, its services disabled and shut down" {
    var fake: Fake = undefined;
    try fake.init(.{ .services = true });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    const calls = try fake.calls();

    const runtimes = position(calls, "xcrun simctl list runtimes -j", 0).?;
    try expectCalls(&.{
        "xcrun simctl list devices -j",
        "xcrun simctl create " ++ fx.template_name ++ " " ++ fx.device_type ++ " " ++ fx.runtime,
        "xcrun simctl bootstatus " ++ fx.template_udid ++ " -b",
        fx.template_launchctl ++ "print-disabled system",
    }, calls[runtimes + 1 .. runtimes + 5]);
    const shutdown = position(calls, "xcrun simctl shutdown " ++ fx.template_udid, runtimes).?;
    try expectCalls(&.{
        fx.template_launchctl ++ "disable system/com.example.indexer",
        fx.template_launchctl ++ "disable system/com.example.tips",
        fx.template_launchctl ++ "disable system/com.example.weather",
    }, try sortedCalls(fake.arena, calls[runtimes + 5 .. shutdown]));
    try expectCalls(&.{
        "xcrun simctl boot " ++ fx.template_udid,
        "xcrun simctl bootstatus " ++ fx.template_udid ++ " -b",
        fx.template_launchctl ++ "print-disabled system",
        "xcrun simctl shutdown " ++ fx.template_udid,
        "xcrun simctl clone " ++ fx.template_udid ++ " Acme live",
    }, calls[shutdown + 1 .. shutdown + 6]);
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl create "));
    try std.testing.expectEqual(@as(usize, 1), count(calls, fx.print_disabled));
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.launchctl ++ "disable"));
    try fake.expectSameServices(fx.template_state, fx.clone_state);
    try std.testing.expect(!try lockHeld(try fake.path(fx.template_lock)));
    try expectInOrder(fake.err, &.{
        "pfxrun: looking for simulator Acme live…\n",
        "pfxrun: creating simulator template " ++ fx.template_name ++ "…\n",
        "pfxrun: disabling the simulator services the app does not need…\n",
        "pfxrun: rebooting the simulator so the services stay off…\n",
        "pfxrun: shutting simulator template " ++ fx.template_name ++ " down…\n",
        "pfxrun: cloning simulator Acme live from template " ++ fx.template_name ++ "…\n",
        "pfxrun: waiting for the simulator to boot…\n",
        "pfxrun: installing the app…\n",
    });
}

test "a template on the runtime and device type sim picks, whose services match the config, is cloned as it is, without being created, booted or rebooted" {
    var fake: Fake = undefined;
    try fake.init(.{ .services = true, .devices_json = fx.template_simulators });
    defer fake.deinit();
    try fake.write(fx.template_state, try launchdList(fake.arena, &fx.unneeded));
    _ = try fake.launched(try fake.opts());
    const calls = try fake.calls();

    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl create "));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl delete "));
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl clone " ++ fx.template_udid ++ " Acme live"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl bootstatus " ++ fx.template_udid));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl shutdown "));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl boot "));
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.launchctl ++ "disable"));
    try fake.expectSameServices(fx.template_state, fx.clone_state);
    try expectAbsent(fake.err, &.{ "creating simulator template", "disabling the simulator services" });
}

test "a template on another runtime or device type than sim picks is deleted and made again on the one it picks before the clone" {
    const stale = [_][]const u8{
        comptime fx.staleTemplate("com.apple.CoreSimulator.SimRuntime.iOS-26-5", fx.device_type),
        comptime fx.staleTemplate(fx.runtime, "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"),
    };
    for (stale) |listed| {
        var fake: Fake = undefined;
        try fake.init(.{ .services = true, .devices_json = listed });
        defer fake.deinit();
        try fake.write(fx.stale_template_state, try launchdList(fake.arena, &fx.unneeded));
        _ = try fake.launched(try fake.opts());
        const calls = try fake.calls();

        const deleted = position(calls, "xcrun simctl delete " ++ fx.stale_template_udid, 0).?;
        const created = position(calls, "xcrun simctl create " ++ fx.template_name ++ " " ++ fx.device_type ++ " " ++ fx.runtime, deleted).?;
        try std.testing.expect(position(calls, "xcrun simctl clone " ++ fx.template_udid ++ " Acme live", created) != null);
        try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl clone " ++ fx.stale_template_udid));
    }
}

test "a template whose disabled services no longer match the config, or that keeps no list of them, is deleted and made again before the clone" {
    const lists = [_]?[]const []const u8{ &.{"com.example.indexer"}, null };
    for (lists) |list| {
        var fake: Fake = undefined;
        try fake.init(.{ .services = true, .devices_json = comptime fx.staleTemplate(fx.runtime, fx.device_type) });
        defer fake.deinit();
        if (list) |kept| try fake.write(fx.stale_template_state, try launchdList(fake.arena, kept));
        _ = try fake.launched(try fake.opts());
        const calls = try fake.calls();

        const deleted = position(calls, "xcrun simctl delete " ++ fx.stale_template_udid, 0).?;
        const created = position(calls, "xcrun simctl create " ++ fx.template_name, deleted).?;
        try std.testing.expect(position(calls, "xcrun simctl clone " ++ fx.template_udid ++ " Acme live", created) != null);
    }
}

test "a template that is not shut down is shut down before it is cloned" {
    var fake: Fake = undefined;
    try fake.init(.{ .services = true, .devices_json = fx.booted_template_simulators });
    defer fake.deinit();
    try fake.write(fx.template_state, try launchdList(fake.arena, &fx.unneeded));
    _ = try fake.launched(try fake.opts());
    const calls = try fake.calls();
    const shutdown = position(calls, "xcrun simctl shutdown " ++ fx.template_udid, 0).?;
    try std.testing.expect(position(calls, "xcrun simctl clone " ++ fx.template_udid ++ " Acme live", shutdown) != null);
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl create "));
}

test "when the clone fails, sim says why in one note and creates the simulator instead, and lets the template lock go" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.template_simulators, .clone_fails = true });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    const calls = try fake.calls();

    const clone = position(calls, "xcrun simctl clone " ++ fx.template_udid ++ " Acme live", 0).?;
    try std.testing.expectEqualStrings("xcrun simctl create Acme live " ++ fx.device_type ++ " " ++ fx.runtime, calls[clone + 1]);
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl create "));
    const at = std.mem.indexOf(u8, fake.err, "pfxrun: could not clone simulator Acme live from template " ++ fx.template_name).?;
    const note = fake.err[at .. std.mem.indexOfScalarPos(u8, fake.err, at, '\n') orelse fake.err.len];
    try expectMentions(note, &.{ "out of space", "creating it instead" });
    try std.testing.expect(!try lockHeld(try fake.path(fx.template_lock)));
}

test "a simulator that is already there is used as it is, never cloned, and no template is made for it" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = comptime fx.listed(fx.device(fx.udid, "Acme live", "Shutdown")) });
    defer fake.deinit();
    const result = try fake.launched(try fake.opts());
    try std.testing.expect(!field(result, "fresh").bool);
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl clone "));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl create "));
    try std.testing.expect(!fake.exists(fx.template_lock));
}

test "--instance without --build runs the app on a simulator of its own, named after the app with a colon and the label, and leaves the app's own alone" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = comptime fx.listed(fx.device(fx.sibling_udid, "Acme live", "Booted") ++ "," ++ fx.template_entry) });
    defer fake.deinit();
    var o = try fake.opts();
    o.instance = "B";
    const result = try fake.launched(o);
    try std.testing.expectEqualStrings("Acme live: B", field(result, "simulator").string);
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl clone " ++ fx.template_udid ++ " Acme live: B"));
    try std.testing.expectEqual(@as(usize, 0), mentioning(calls, fx.sibling_udid));
}

test "a wrong --instance, --instance beside --udid, and --checkout or --build-setting without --build stop sim before any command runs" {
    var fake: Fake = undefined;
    try fake.init(.{});
    defer fake.deinit();
    const Case = struct { instance: ?[]const u8 = null, udid: ?[]const u8 = null, checkout: ?[]const u8 = null, setting: bool = false, says: []const u8 };
    for ([_]Case{
        .{ .instance = "template", .says = "\"template\"" },
        .{ .instance = "a-b", .says = "1 to 16" },
        .{ .instance = "ABCDEFGHIJKLMNOPQ", .says = "1 to 16" },
        .{ .instance = "B", .udid = fx.udid, .says = "--udid" },
        .{ .checkout = "/Users/me/src/app", .says = "--checkout" },
        .{ .setting = true, .says = "--build-setting" },
    }) |case| {
        var o = try fake.opts();
        o.instance = case.instance;
        o.udid = case.udid;
        o.checkout = case.checkout;
        if (case.setting) o.build_settings = &.{.{ .key = "ACME_BUILD", .value = "7" }};
        try expectMentions(try fake.refused(o, code.usage, "usage_error"), &.{case.says});
    }
    try std.testing.expectEqual(@as(usize, 0), (try fake.calls()).len);
}

test "a config that lacks what the run needs stops sim before any command, listing every key that does not fit" {
    var fake: Fake = undefined;
    try fake.init(.{});
    defer fake.deinit();
    try fake.write("acme.json", "{\"bundle_id\":\"com.example.acme\",\"simulator\":{\"name\":\"Acme live\",\"min_ios\":\"17\"}}");
    try expectMentions(try fake.refused(try fake.opts(), code.input_invalid, "config_invalid"), &.{ try fake.path("acme.json"), "missing app", "simulator.min_ios" });

    var o = try fake.opts();
    o.config = try fake.path("missing.json");
    try expectMentions(try fake.refused(o, code.input_invalid, "config_invalid"), &.{"missing.json"});
    try std.testing.expectEqual(@as(usize, 0), (try fake.calls()).len);
}

test "without HOME sim cannot find the simulators' data or its cache and says so" {
    var fake: Fake = undefined;
    try fake.init(.{});
    defer fake.deinit();
    _ = fake.environ.swapRemove("HOME");
    try expectMentions(try fake.refused(try fake.opts(), code.usage, "usage_error"), &.{"HOME"});
}

test "on a simulator that runs every service, sim disables each one the config names, reboots it and reads them back, all before it installs the app" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .services = true });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    const calls = try fake.calls();

    const booted = position(calls, "xcrun simctl bootstatus " ++ fx.udid ++ " -b", 0).?;
    const read_back = position(calls, fx.print_disabled, booted).?;
    try std.testing.expectEqual(booted + 1, read_back);
    const shutdown = position(calls, "xcrun simctl shutdown " ++ fx.udid, read_back).?;
    try expectCalls(&.{
        fx.launchctl ++ "disable system/com.example.indexer",
        fx.launchctl ++ "disable system/com.example.tips",
        fx.launchctl ++ "disable system/com.example.weather",
    }, try sortedCalls(fake.arena, calls[read_back + 1 .. shutdown]));
    try expectCalls(&.{
        "xcrun simctl boot " ++ fx.udid,
        "xcrun simctl bootstatus " ++ fx.udid ++ " -b",
        fx.print_disabled,
    }, calls[shutdown + 1 .. shutdown + 4]);
    try std.testing.expect(position(calls, "xcrun simctl install", 0).? > shutdown + 3);
    for (fx.unneeded) |service| try std.testing.expect(fake.exists(try fake.line("disabled/{s}", .{service})));
}

test "a simulator whose disabled services already match the config is only read, not rebooted, and sim says nothing about its services" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .services = true, .disabled = &fx.unneeded });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, fx.print_disabled));
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.launchctl ++ "disable"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.launchctl ++ "enable"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl shutdown"));
    try expectAbsent(fake.err, &.{ "disabling the simulator services", "so the services stay off" });
}

test "a service the simulator keeps disabled but the config no longer names is enabled again, and the simulator is rebooted" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .services = true, .disabled = &(fx.unneeded ++ [_][]const u8{"com.example.clock"}) });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, fx.launchctl ++ "enable system/com.example.clock"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.launchctl ++ "disable"));
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl shutdown " ++ fx.udid));
    try std.testing.expect(!fake.exists("disabled/com.example.clock"));
}

test "a simulator that forgets its disabled services across the reboot is noted with the services it lost, and the app is launched all the same" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .services = true, .services_persist = false });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    try expectMentions(fake.err, &.{ "pfxrun: after the reboot the simulator's services still differ from the config", "com.example.indexer" });
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl shutdown " ++ fx.udid));
    try std.testing.expectEqual(@as(usize, 2), count(calls, fx.print_disabled));
    try std.testing.expectEqual(@as(usize, 1), count(calls, fx.launch_call));
}

test "on a simulator that does not hold the app's StoreKit test configuration, sim puts the app's into StoreKit's group before the only launch" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .storekit = true });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    try std.testing.expectEqual(@as(usize, 1), count(try fake.calls(), "xcrun simctl launch"));
    try std.testing.expectEqualStrings("held\n", try fake.read("storekit-at-launch"));
    try std.testing.expectEqualStrings(fx.bundle_products, try fake.read(fx.storekit_config));
    try std.testing.expect(!fake.exists(fx.other_group ++ "/Documents"));
}

test "a simulator that already holds the app's StoreKit test configuration keeps it as it is" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .storekit = true, .storekit_held = true });
    defer fake.deinit();
    _ = try fake.launched(try fake.opts());
    try std.testing.expectEqualStrings(fx.held_products, try fake.read(fx.storekit_config));
}

test "with --fresh, StoreKit drops the configuration with the uninstalled app, and sim waits for that and puts the app's own there before the only launch" {
    for ([_]bool{ true, false }) |held| {
        var fake: Fake = undefined;
        try fake.init(.{ .devices_json = fx.own_simulator, .storekit = true, .storekit_held = held });
        defer fake.deinit();
        var o = try fake.opts();
        o.fresh = true;
        _ = try fake.launched(o);
        try std.testing.expectEqual(@as(usize, 1), count(try fake.calls(), "xcrun simctl launch"));
        try std.testing.expectEqualStrings("held\n", try fake.read("storekit-at-launch"));
        try std.testing.expectEqualStrings(fx.bundle_products, try fake.read(fx.storekit_config));
        try expectAbsent(fake.err, &.{"StoreKit kept"});
        try std.testing.expectEqual(@as(u32, fx.storekit_drop_pauses), fake.pauses);
    }
}

test "when StoreKit keeps the configuration of the app --fresh uninstalled, sim waits no longer than its limit, notes it and launches with what the simulator holds" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .storekit = true, .storekit_held = true, .storekit_dropped = false });
    defer fake.deinit();
    var o = try fake.opts();
    o.fresh = true;
    _ = try fake.launched(o);
    try std.testing.expectEqualStrings(fx.held_products, try fake.read(fx.storekit_config));
    try expectMentions(fake.err, &.{ "pfxrun: StoreKit kept the test configuration of " ++ fx.bundle ++ " for 2s" });
    try std.testing.expectEqual(@as(u32, 4), fake.pauses);
    try std.testing.expectEqual(@as(usize, 1), count(try fake.calls(), fx.launch_call));
}

test "with --fresh and no app on the simulator, sim asks for the app before uninstalling it and, finding none, does not wait for StoreKit" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator, .storekit = true, .container = .{ .missing = 1 }, .storekit_held = true, .storekit_dropped = false });
    defer fake.deinit();
    var o = try fake.opts();
    o.fresh = true;
    _ = try fake.launched(o);
    const calls = try fake.calls();
    const uninstall = position(calls, "xcrun simctl uninstall", 0).?;
    try std.testing.expectEqualStrings(fx.installed_asked, calls[uninstall - 1]);
    try std.testing.expectEqualStrings(fx.held_products, try fake.read(fx.storekit_config));
    try expectAbsent(fake.err, &.{"StoreKit kept"});
}

test "an app without the StoreKit configuration its config names, or a simulator without StoreKit's group, is not launched, and the reason says which" {
    var missing_file: Fake = undefined;
    try missing_file.init(.{ .devices_json = fx.own_simulator, .storekit = true, .bundle_storekit = false });
    defer missing_file.deinit();
    try expectMentions(try missing_file.refused(try missing_file.opts(), code.storekit_failed, "storekit_failed"), &.{ "Products.storekit", "Acme.app" });
    try std.testing.expectEqual(@as(usize, 0), count(try missing_file.calls(), "xcrun simctl launch"));

    var missing_group: Fake = undefined;
    try missing_group.init(.{ .devices_json = fx.own_simulator, .storekit = true, .storekit_group = false });
    defer missing_group.deinit();
    try expectMentions(try missing_group.refused(try missing_group.opts(), code.storekit_failed, "storekit_failed"), &.{ "group.com.apple.storekit", fx.udid });
}

test "--build builds the checkout's scheme in a build slot for the simulator it runs on, installs the app from the checkout's products folder, on a simulator named after the branch" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.template_simulators });
    defer fake.deinit();
    try fake.repo(.branch);
    var o = try fake.buildOpts();
    o.build_settings = &.{.{ .key = "ACME_BUILD", .value = "7" }};
    const result = try fake.launched(o);
    const root = fake.checkout;
    const derived = try fake.line("{s}/DerivedData", .{root});

    const calls = try fake.calls();
    try expectCalls(&.{
        try fake.line("git -C {s} rev-parse --show-toplevel", .{root}),
        try fake.line("git -C {s} rev-parse --abbrev-ref HEAD", .{root}),
        try fake.line("git -C {s} rev-parse --path-format=absolute --git-common-dir", .{root}),
        "xcrun simctl list devices -j",
        try fake.line("git -C {s} for-each-ref --format=%(refname:short) refs/heads", .{root}),
        "xcrun simctl list runtimes -j",
        "xcrun simctl list devices -j",
        "xcrun simctl clone " ++ fx.template_udid ++ " " ++ fx.branch_name,
        try fake.line("git -C {s} rev-parse HEAD", .{root}),
    }, calls[0..9]);
    try std.testing.expectEqualStrings("xcodebuild -project Acme.xcodeproj -scheme App -configuration Debug -destination platform=iOS Simulator,id=" ++ fx.udid ++ " ACME_BUILD=7 build", calls[9]);
    try std.testing.expectEqualStrings(root, fake.built.?.cwd);
    try std.testing.expectEqualStrings("DerivedData", fake.built.?.products);
    try expectCalls(&.{
        "xcrun simctl bootstatus " ++ fx.udid ++ " -b",
        "xcrun simctl terminate " ++ fx.udid ++ " " ++ fx.bundle,
        try fake.line("xcrun simctl install " ++ fx.udid ++ " {s}/Build/Products/Debug-iphonesimulator/Acme.app", .{derived}),
    }, calls[10..13]);
    try std.testing.expectEqual(@as(usize, 0), count(calls, "gh "));

    try std.testing.expectEqualStrings(fx.branch_name, field(result, "simulator").string);
    const source = field(result, "source").object;
    try std.testing.expectEqualStrings("build", field(source, "kind").string);
    try std.testing.expectEqual(@as(usize, 40), field(source, "commit").string.len);
    try std.testing.expect(field(source, "release") == .null);
    try std.testing.expect(field(source, "path") == .null);
    try expectMentions(try fake.read("checkout/DerivedData/xcodebuild.log"), &.{"** BUILD SUCCEEDED **"});
    try expectMentions(fake.err, &.{ try fake.line("pfxrun: building App into {s}…", .{derived}), "pfxrun: slot 1: " });
    try std.testing.expect(!try lockHeld(try productsLock(fake.arena, try fake.path(fx.cache), derived)));
}

test "--build records the config's simulator name under the repository's main checkout, from the checkout or one of its worktrees, so forget can find its simulators" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.template_simulators });
    defer fake.deinit();
    try fake.repo(.branch);
    const linked = try fake.worktree("linked", "feature/acme-13");

    var o = try fake.buildOpts();
    o.checkout = linked;
    _ = try fake.launched(o);
    _ = try fake.launched(try fake.buildOpts());

    const records = try record.list(fake.arena, fx.io, try fake.path(fx.cache));
    if (records.len != 1 or !eql(records[0].main, fake.checkout) or !eql(records[0].name, "Acme live")) {
        std.debug.print("the records were {any}: pfxrun forget would find no simulator for this repository, or one per worktree\n", .{records});
        return error.TestUnexpectedResult;
    }
    _ = try fake.launched(try fake.opts());
    try std.testing.expectEqual(@as(usize, 1), (try record.list(fake.arena, fx.io, try fake.path(fx.cache))).len);
}

test "--build passes the destination the config names to xcodebuild as given, instead of the simulator it runs on" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.branch_simulator, .destination = "generic/platform=iOS Simulator" });
    defer fake.deinit();
    try fake.repo(.branch);
    _ = try fake.launched(try fake.buildOpts());
    const calls = try fake.calls();
    const build = calls[position(calls, "xcodebuild ", 0).?];
    try expectMentions(build, &.{"-destination generic/platform=iOS Simulator build"});
    try expectAbsent(build, &.{"id=" ++ fx.udid});
}

const cleanup_others = fx.device(fx.main_udid, "Acme live main B", "Shutdown") ++ "," ++
    fx.device(fx.gone_udid, "Acme live feature-acme-4-gone", "Shutdown") ++ "," ++
    fx.device(fx.gone_b_udid, "Acme live feature-acme-4-gone B", "Shutdown") ++ "," ++
    fx.device(fx.booted_gone_udid, "Acme live feature-acme-5-gone", "Booted") ++ "," ++
    fx.device(fx.own_udid, "Acme live", "Shutdown") ++ "," ++
    fx.device(fx.stray_udid, "Acme live: B", "Shutdown") ++ "," ++
    fx.template_entry;

test "the cleanup of --build, run by the branch's own simulator or its second, deletes a gone branch's simulators once they are shut down and keeps a live branch's, a booted one, the app's own, an instance and the template" {
    const Case = struct { instance: ?[]const u8, listed: []const u8 };
    for ([_]Case{
        .{ .instance = null, .listed = comptime fx.listed(fx.device(fx.udid, fx.branch_name, "Shutdown") ++ "," ++ fx.device(fx.sibling_udid, fx.instance_name, "Shutdown") ++ "," ++ cleanup_others) },
        .{ .instance = "B", .listed = comptime fx.listed(fx.device(fx.udid, fx.instance_name, "Shutdown") ++ "," ++ fx.device(fx.sibling_udid, fx.branch_name, "Shutdown") ++ "," ++ cleanup_others) },
    }) |case| {
        var fake: Fake = undefined;
        try fake.init(.{ .devices_json = case.listed });
        defer fake.deinit();
        try fake.repo(.branch);
        var o = try fake.buildOpts();
        o.instance = case.instance;
        const result = try fake.launched(o);

        const calls = try fake.calls();
        try std.testing.expectEqualStrings(fx.udid, field(result, "udid").string);
        try std.testing.expectEqual(@as(usize, 2), count(calls, "xcrun simctl delete "));
        try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl delete " ++ fx.gone_udid));
        try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl delete " ++ fx.gone_b_udid));
        try std.testing.expectEqual(@as(usize, 0), mentioning(calls, fx.sibling_udid));
        try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl clone "));
        try expectMentions(fake.err, &.{
            "pfxrun: deleted simulator Acme live feature-acme-4-gone: its branch is gone",
            "pfxrun: deleted simulator Acme live feature-acme-4-gone B: its branch is gone",
        });
    }
}

test "when git names no branch, --build deletes no simulator, so a failed listing never takes every branch for gone" {
    for ([_]Refs{ .broken, .none }) |branches| {
        var fake: Fake = undefined;
        try fake.init(.{ .devices_json = comptime fx.listed(fx.device(fx.udid, fx.branch_name, "Shutdown") ++ "," ++ cleanup_others), .branches = branches });
        defer fake.deinit();
        try fake.repo(.branch);
        _ = try fake.launched(try fake.buildOpts());
        try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun simctl delete "));
    }
}

test "on a detached HEAD --build keeps its own shut-down simulator, which no branch names, and runs the app on it" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = comptime fx.listed(fx.device(fx.udid, "Acme live HEAD", "Shutdown") ++ "," ++ fx.device(fx.sibling_udid, "Acme live HEAD B", "Shutdown")) });
    defer fake.deinit();
    try fake.repo(.detached);
    const result = try fake.launched(try fake.buildOpts());
    try std.testing.expectEqualStrings("Acme live HEAD", field(result, "simulator").string);
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl delete "));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl clone "));
}

const full_base = [_][]const u8{ "com.apple.apsd", "com.example.indexer", "com.example.tips", "com.example.weather" };

test "a new simulator of the branch starts with the project's base less what the worktree needs, so it is never rebooted for its services, while the template keeps the whole base" {
    var fake: Fake = undefined;
    try fake.init(.{ .services = true, .without = "[\"push\"]" });
    defer fake.deinit();
    try fake.repo(.branch);
    try fake.write("checkout/.pfxrun/needs", "push\ncom.example.tips\n");
    const result = try fake.launched(try fake.buildOpts());
    const calls = try fake.calls();

    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl clone " ++ fx.template_udid ++ " " ++ fx.branch_name));
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.launchctl ++ "disable"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.launchctl ++ "enable"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl shutdown " ++ fx.udid));
    try fake.expectKept(fx.template_state, &full_base);
    try fake.expectKept(fx.clone_state, &.{ "com.example.indexer", "com.example.weather" });
    const needs = field(result, "needs").array.items;
    try std.testing.expectEqual(@as(usize, 2), needs.len);
    try std.testing.expectEqualStrings("push", needs[0].string);
    try std.testing.expectEqualStrings("com.example.tips", needs[1].string);
}

test "what the worktree newly needs is turned on in the branch's simulator with one reboot, and the next run finds nothing to change" {
    var fake: Fake = undefined;
    try fake.init(.{ .services = true, .without = "[\"push\"]", .devices_json = fx.branch_simulator, .disabled = &full_base });
    defer fake.deinit();
    try fake.repo(.branch);
    try fake.write("checkout/.pfxrun/needs", "push\n");
    _ = try fake.launched(try fake.buildOpts());
    var calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, fx.launchctl ++ "enable system/com.apple.apsd"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.launchctl ++ "disable"));
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl shutdown " ++ fx.udid));
    try std.testing.expect(!fake.exists("disabled/com.apple.apsd"));

    _ = try fake.launched(try fake.buildOpts());
    calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl shutdown " ++ fx.udid));
    try std.testing.expectEqual(@as(usize, 1), count(calls, fx.launchctl ++ "enable"));
}

test "a run without --build never reads a worktree's needs: the app's own simulator keeps the whole base and the result names no needs" {
    var fake: Fake = undefined;
    try fake.init(.{ .services = true, .without = "[\"push\"]", .devices_json = fx.own_simulator, .disabled = &full_base });
    defer fake.deinit();
    try fake.repo(.branch);
    try fake.write("checkout/.pfxrun/needs", "push\n");
    var o = try fake.opts();
    o.cwd = fake.checkout;
    const result = try fake.launched(o);
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 0), count(calls, fx.launchctl ++ "enable"));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl shutdown "));
    try std.testing.expect(field(result, "needs") == .null);
}

test "a needs file naming a word that is not a capability stops --build with 116 before any simulator is touched, naming the word and the capabilities" {
    var fake: Fake = undefined;
    try fake.init(.{ .services = true, .without = "[\"push\"]", .devices_json = fx.template_simulators });
    defer fake.deinit();
    try fake.repo(.branch);
    try fake.write("checkout/.pfxrun/needs", "pushes\n");
    const message = try fake.refused(try fake.buildOpts(), code.input_invalid, "needs_invalid");
    try expectMentions(message, &.{ "pushes", "push, location" });
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun "));
}

test "a left-over simulator that simctl refuses to delete is noted with simctl's reason, and the app is launched all the same" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = comptime fx.listed(fx.device(fx.udid, fx.branch_name, "Shutdown") ++ "," ++ fx.device(fx.gone_udid, "Acme live feature-acme-4-gone", "Shutdown")), .delete_fails = true });
    defer fake.deinit();
    try fake.repo(.branch);
    _ = try fake.launched(try fake.buildOpts());
    try std.testing.expectEqual(@as(usize, 1), count(try fake.calls(), "xcrun simctl delete " ++ fx.gone_udid));
    try expectMentions(fake.err, &.{ "pfxrun: could not delete simulator Acme live feature-acme-4-gone", "Unable to delete a device in the current state: Booted." });
}

test "a failed build stops sim with the log's path and its error lines, before anything is installed" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.branch_simulator, .build_fails = true });
    defer fake.deinit();
    try fake.repo(.branch);
    const message = try fake.refused(try fake.buildOpts(), code.build_failed, "build_failed");
    try expectMentions(message, &.{ "App", try fake.path("checkout/DerivedData/xcodebuild.log"), "/src/Main.swift:12:5: error: cannot find 'session' in scope" });
    try expectAbsent(message, &.{"CompileSwift"});
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun simctl install"));
    try std.testing.expect(!try lockHeld(try productsLock(fake.arena, try fake.path(fx.cache), try fake.path("checkout/DerivedData"))));
}

test "--build outside a checkout, or in one without the project its config names, stops sim before touching a simulator" {
    var fake: Fake = undefined;
    try fake.init(.{});
    defer fake.deinit();
    try fake.write("plain/readme.txt", "");
    var outside = try fake.buildOpts();
    outside.checkout = try fake.path("plain");
    try expectMentions(try fake.refused(outside, code.not_a_repository, "not_a_repository"), &.{ "--build", try fake.path("plain") });
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun "));

    try fake.repo(.branch);
    try fake.tmp.dir.deleteTree(fx.io, "checkout/Acme.xcodeproj");
    try expectMentions(try fake.refused(try fake.buildOpts(), code.input_invalid, "config_invalid"), &.{ "Acme.xcodeproj", fake.checkout });
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun "));
}

test "--build needs the config's build and not its release, and a run without --build the other way round" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    try fake.write("acme.json", "{\"bundle_id\":\"com.example.acme\",\"build\":{\"project\":\"Acme.xcodeproj\",\"scheme\":\"App\",\"derived_data\":\"DerivedData\"},\"simulator\":{\"name\":\"Acme live\",\"min_ios\":17}}");
    try expectMentions(try fake.refused(try fake.opts(), code.input_invalid, "config_invalid"), &.{"missing app"});
    try fake.write("acme.json", "{\"bundle_id\":\"com.example.acme\",\"app\":{\"repository\":\"example/acme\",\"release\":\"latest\",\"asset\":\"Acme.app.tar.gz\"},\"simulator\":{\"name\":\"Acme live\",\"min_ios\":17}}");
    try expectMentions(try fake.refused(try fake.buildOpts(), code.input_invalid, "config_invalid"), &.{"missing build"});
    _ = try fake.launched(try fake.opts());
}

const local_config = "{\"bundle_id\":\"com.example.acme\",\"simulator\":{\"name\":\"Acme live\",\"min_ios\":17}}";

fn expectLocal(result: std.json.ObjectMap, path: []const u8) !void {
    const source = field(result, "source").object;
    try std.testing.expectEqualStrings("local", field(source, "kind").string);
    try std.testing.expectEqualStrings(path, field(source, "path").string);
    for ([_][]const u8{ "commit", "repository", "release", "asset", "version" }) |key| {
        if (field(source, key) != .null) {
            std.debug.print("source.{s} of an app given by --app is not null, so a caller reads it as a release or a build\n", .{key});
            return error.TestUnexpectedResult;
        }
    }
}

test "--app with a .app folder installs that folder where it is, without a download or an unpack, from a config that names no release or build" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    try fake.write("acme.json", local_config);
    try fake.write("builds/Acme.app/Info.plist", fx.bundle);
    const app = try fake.path("builds/Acme.app");
    var o = try fake.opts();
    o.cwd = fake.dir;
    o.app = "builds/Acme.app/";
    const result = try fake.launched(o);

    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 1), count(calls, try fake.line("xcrun simctl install " ++ fx.udid ++ " {s}", .{app})));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "gh "));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "tar "));
    try std.testing.expect(!fake.exists(fx.cache ++ "/local"));
    try std.testing.expectEqualStrings(app, field(result, "app").string);
    try expectLocal(result, app);
}

test "--app with a .tar.gz or a .zip unpacks it with tar -xzf into pfxrun's cache before the simulator is touched, and installs the app with the config's bundle id, symlinks and all, as tar wrote it" {
    for ([_][]const u8{ "Acme.tar.gz", "Acme.zip" }) |name| {
        var fake: Fake = undefined;
        try fake.init(.{ .devices_json = fx.own_simulator });
        defer fake.deinit();
        try fake.write("acme.json", local_config);
        const archive = try fake.archive(name, &acme_and_aux);
        var o = try fake.opts();
        o.app = archive;
        const result = try fake.launched(o);

        const unpacked = try unpackedFolder(fake.arena, try fake.path(fx.cache), archive);
        const app = try fake.line("{s}/Acme.app", .{unpacked});
        const calls = try fake.calls();
        try std.testing.expectEqualStrings(try fake.line("tar -xzf {s} -C {s}", .{ archive, unpacked }), calls[0]);
        try std.testing.expectEqual(@as(usize, 1), count(calls, "tar "));
        try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl install "));
        try std.testing.expectEqual(@as(usize, 1), count(calls, try fake.line("xcrun simctl install " ++ fx.udid ++ " {s}", .{app})));
        try std.testing.expectEqualStrings(app, field(result, "app").string);
        try expectLocal(result, archive);
        try std.testing.expectEqualStrings("unpack", field(field(result, "steps").array.items[0].object, "step").string);

        var buffer: [64]u8 = undefined;
        const current = try Io.Dir.cwd().readLink(fx.io, try fake.line("{s}/Frameworks/Kit.framework/Versions/Current", .{app}), &buffer);
        try std.testing.expectEqualStrings("A", buffer[0..current]);
        const kit = try Io.Dir.cwd().readLink(fx.io, try fake.line("{s}/Frameworks/Kit.framework/Kit", .{app}), &buffer);
        try std.testing.expectEqualStrings("Versions/Current/Kit", buffer[0..kit]);
        try std.testing.expectEqualStrings("kit", try Io.Dir.cwd().readFileAlloc(fx.io, try fake.line("{s}/Frameworks/Kit.framework/Kit", .{app}), fake.arena, .limited(64)));
        try std.testing.expect(fake.exists(name));
        try std.testing.expect(!fake.exists(fx.cache ++ "/Acme"));
    }
}

test "--app with an archive that has not changed since the last run installs what that run unpacked, and an archive with another modification time is unpacked again" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    try fake.write("acme.json", local_config);
    const archive = try fake.archive("Acme.zip", &acme_and_aux);
    try fake.modified("Acme.zip", 1_767_225_600);
    const app = try fake.line("{s}/Acme.app", .{try unpackedFolder(fake.arena, try fake.path(fx.cache), archive)});
    const rebuilt = [_]Entry{ .{ .path = "Acme.app/Info.plist", .data = fx.bundle }, .{ .path = "Acme.app/Build", .data = "2" } } ++ aux_app;
    var o = try fake.opts();
    o.app = archive;

    const Run = struct { modified: ?i64, unpacks: usize, build: ?[]const u8 };
    for ([_]Run{
        .{ .modified = null, .unpacks = 1, .build = null },
        .{ .modified = null, .unpacks = 0, .build = null },
        .{ .modified = 1_767_330_240, .unpacks = 1, .build = "2" },
        .{ .modified = null, .unpacks = 0, .build = "2" },
    }) |step| {
        if (step.modified) |seconds| {
            try fake.holds(archive, &rebuilt);
            try fake.modified("Acme.zip", seconds);
        }
        try fake.reset();
        const result = try fake.launched(o);
        const calls = try fake.calls();
        if (count(calls, "tar ") != step.unpacks) {
            std.debug.print("the archive was unpacked {d} times, not {d}, so a run either installs a stale app or unpacks for nothing:\n", .{ count(calls, "tar "), step.unpacks });
            for (calls) |call| std.debug.print("  {s}\n", .{call});
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(@as(usize, 1), count(calls, try fake.line("xcrun simctl install " ++ fx.udid ++ " {s}", .{app})));
        try std.testing.expectEqualStrings(app, field(result, "app").string);
        if (step.build) |build| {
            try std.testing.expectEqualStrings(build, try Io.Dir.cwd().readFileAlloc(fx.io, try fake.line("{s}/Build", .{app}), fake.arena, .limited(64)));
            try std.testing.expect(!present(try fake.line("{s}/Frameworks", .{app})));
        } else {
            try std.testing.expect(present(try fake.line("{s}/Frameworks/Kit.framework/Kit", .{app})));
        }
    }
}

test "--app beside --build is refused before any command runs, since both say where the app comes from" {
    var fake: Fake = undefined;
    try fake.init(.{});
    defer fake.deinit();
    var o = try fake.buildOpts();
    o.app = "/Users/me/src/app/Acme.app";
    try expectMentions(try fake.refused(o, code.usage, "usage_error"), &.{ "--app", "--build" });
    try std.testing.expectEqual(@as(usize, 0), (try fake.calls()).len);
}

test "--app naming nothing, something that is no app or archive, an app with another bundle id, or an archive without the config's app stops sim as app_invalid before it touches a simulator" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.own_simulator });
    defer fake.deinit();
    try fake.write("acme.json", local_config);
    try fake.write("notes.txt", "");
    try fake.write("builds/Other.app/Info.plist", "com.example.other");
    try fake.write("broken.zip", "not an archive");
    const aux = try fake.archive("Aux.tar.gz", &aux_app);
    const Case = struct { app: []const u8, says: []const []const u8 };
    for ([_]Case{
        .{ .app = try fake.path("gone/Acme.app"), .says = &.{ "gone/Acme.app", "no such file or folder" } },
        .{ .app = try fake.path("notes.txt"), .says = &.{ "notes.txt", ".app folder", ".zip, .tar.gz or .tgz" } },
        .{ .app = try fake.path("builds"), .says = &.{".app folder"} },
        .{ .app = try fake.path("builds/Other.app"), .says = &.{ "Other.app", "bundle id " ++ fx.bundle } },
        .{ .app = aux, .says = &.{ "Aux.tar.gz", "holds no app with bundle id " ++ fx.bundle } },
        .{ .app = try fake.path("broken.zip"), .says = &.{ "tar -xzf", "broken.zip", "Unrecognized archive format" } },
    }) |case| {
        var o = try fake.opts();
        o.app = case.app;
        try expectMentions(try fake.refused(o, code.input_invalid, "app_invalid"), case.says);
    }
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun "));
}

test "simulator.device and simulator.runtime pick the runtime and device type the template and the simulator are made of, an iPad included" {
    const Case = struct { device: ?[]const u8 = null, runtime: ?[]const u8 = null, made: []const u8 };
    for ([_]Case{
        .{ .device = "iPad Air 11-inch (M3)", .made = "com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M3 com.apple.CoreSimulator.SimRuntime.iOS-26-5" },
        .{ .runtime = "26", .made = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro com.apple.CoreSimulator.SimRuntime.iOS-26-5" },
        .{ .device = "iPhone Air", .runtime = "27.2", .made = "com.apple.CoreSimulator.SimDeviceType.iPhone-Air " ++ fx.runtime },
    }) |case| {
        var fake: Fake = undefined;
        try fake.init(.{ .devices_json = fx.own_simulator, .device = case.device, .runtime = case.runtime });
        defer fake.deinit();
        const result = try fake.launched(try fake.opts());
        const calls = try fake.calls();
        try std.testing.expectEqual(@as(usize, 1), count(calls, try fake.line("xcrun simctl create " ++ fx.template_name ++ " {s}", .{case.made})));
        try std.testing.expectEqual(@as(usize, 1), count(calls, "xcrun simctl clone " ++ fx.template_udid ++ " Acme live"));
        try std.testing.expect(field(result, "fresh").bool);
    }
}

test "a device type or iOS version that no available runtime has stops sim before it makes anything, naming what the config asks for" {
    var fake: Fake = undefined;
    try fake.init(.{ .device = "iPad Air 11-inch (M3)", .runtime = "27" });
    defer fake.deinit();
    try expectMentions(try fake.refused(try fake.opts(), code.no_simulator, "no_simulator"), &.{ "iOS 27 runtime", "\"iPad Air 11-inch (M3)\"", "Xcode" });
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun simctl create"));
}

test "a simulator with the run's name on the runtime it picks but of another device type is shut down, deleted and cloned again, and a device_changed note says so" {
    const other_type = "{\"udid\":\"" ++ fx.sibling_udid ++ "\",\"name\":\"Acme live\",\"state\":\"Booted\",\"isAvailable\":true,\"deviceTypeIdentifier\":\"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro\"}";
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = comptime fx.listed(other_type ++ "," ++ fx.template_entry) });
    defer fake.deinit();
    const result = try fake.launched(try fake.opts());

    const calls = try fake.calls();
    const shutdown = position(calls, "xcrun simctl shutdown " ++ fx.sibling_udid, 0).?;
    const deleted = position(calls, "xcrun simctl delete " ++ fx.sibling_udid, shutdown).?;
    try std.testing.expect(position(calls, "xcrun simctl clone " ++ fx.template_udid ++ " Acme live", deleted) != null);
    try std.testing.expectEqualStrings(fx.udid, field(result, "udid").string);
    try std.testing.expect(field(result, "fresh").bool);
    try expectMentions(fake.err, &.{"pfxrun: deleted simulator Acme live: its device type is iPhone-17-Pro, and this run picks iPhone 18 Pro; making it again\n"});

    try fake.reset();
    var o = try fake.opts();
    o.events = true;
    try std.testing.expectEqual(@as(u8, 0), fake.sim(o));
    var noted: ?std.json.ObjectMap = null;
    var lines = std.mem.splitScalar(u8, trim(fake.err), '\n');
    while (lines.next()) |text| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, fake.arena, text, .{});
        if (value.object.get("note")) |kind| {
            if (eql(kind.string, "device_changed")) noted = value.object;
        }
    }
    const note = noted orelse {
        std.debug.print("no device_changed event, so a caller reading the events never learns its simulator was replaced:\n{s}\n", .{fake.err});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings("simulator", field(note, "step").string);
    const values = field(note, "values").object;
    try std.testing.expectEqualStrings(fx.sibling_udid, field(values, "udid").string);
    try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro", field(values, "from").string);
    try std.testing.expectEqualStrings(fx.device_type, field(values, "to").string);
}

test "a build that was skipped is told in a build_skipped note, and the app is still installed and launched" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.branch_simulator, .build_skipped = true });
    defer fake.deinit();
    try fake.repo(.branch);
    var o = try fake.buildOpts();
    o.events = true;
    try std.testing.expectEqual(@as(u8, 0), fake.sim(o));
    var noted: ?std.json.ObjectMap = null;
    var lines = std.mem.splitScalar(u8, trim(fake.err), '\n');
    while (lines.next()) |text| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, fake.arena, text, .{});
        if (value.object.get("note")) |kind| {
            if (eql(kind.string, "build_skipped")) noted = value.object;
        }
    }
    const note = noted orelse {
        std.debug.print("no build_skipped event, so a caller cannot tell that no build ran:\n{s}\n", .{fake.err});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings("build", field(note, "step").string);
    try std.testing.expectEqual(@as(i64, 1), field(field(note, "values").object, "slot").integer);
    try std.testing.expectEqualStrings("App", field(field(note, "values").object, "scheme").string);
    try std.testing.expectEqual(@as(usize, 1), count(try fake.calls(), "xcrun simctl launch "));
}

test "a simulator with the run's name whose device type simctl does not report is used as it is, never deleted on a guess" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = comptime fx.listed("{\"udid\":\"" ++ fx.udid ++ "\",\"name\":\"Acme live\",\"state\":\"Shutdown\",\"isAvailable\":true}") });
    defer fake.deinit();
    const result = try fake.launched(try fake.opts());
    try std.testing.expect(!field(result, "fresh").bool);
    const calls = try fake.calls();
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl delete "));
    try std.testing.expectEqual(@as(usize, 0), count(calls, "xcrun simctl clone "));
    try expectAbsent(fake.err, &.{"its device type is"});
}

test "--build with build.workspace builds it with -workspace instead of -project, and a checkout without that workspace stops sim naming it" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.branch_simulator, .workspace = "Acme.xcworkspace" });
    defer fake.deinit();
    try fake.write("checkout/Acme.xcworkspace/contents.xcworkspacedata", "<Workspace version = \"1.0\"></Workspace>\n");
    try fake.repo(.branch);
    _ = try fake.launched(try fake.buildOpts());
    const calls = try fake.calls();
    const build = calls[position(calls, "xcodebuild ", 0).?];
    try std.testing.expect(std.mem.startsWith(u8, build, "xcodebuild -workspace Acme.xcworkspace -scheme App -configuration Debug "));
    try expectAbsent(build, &.{"-project"});

    try fake.tmp.dir.deleteTree(fx.io, "checkout/Acme.xcworkspace");
    try fake.reset();
    try expectMentions(try fake.refused(try fake.buildOpts(), code.input_invalid, "config_invalid"), &.{ "Acme.xcworkspace", fake.checkout });
    try std.testing.expectEqual(@as(usize, 0), count(try fake.calls(), "xcrun "));
}

test "--build with build.configuration builds that configuration and installs the app from that configuration's products folder" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.branch_simulator, .configuration = "Release" });
    defer fake.deinit();
    try fake.repo(.branch);
    const result = try fake.launched(try fake.buildOpts());
    const app = try fake.line("{s}/DerivedData/Build/Products/Release-iphonesimulator/Acme.app", .{fake.checkout});

    const calls = try fake.calls();
    try expectMentions(calls[position(calls, "xcodebuild ", 0).?], &.{" -configuration Release -destination "});
    try std.testing.expectEqual(@as(usize, 1), count(calls, try fake.line("xcrun simctl install " ++ fx.udid ++ " {s}", .{app})));
    try std.testing.expectEqualStrings(app, field(result, "app").string);
    try std.testing.expectEqual(@as(usize, 0), mentioning(calls, "Debug"));
}

const Tripwire = struct {
    writer: Io.Writer,
    arena: Allocator,
    text: std.ArrayList(u8) = .empty,
    needle: []const u8,
    fake: *Fake,
    holder: ?Io.File,
    built_while_held: ?bool = null,

    fn init(arena: Allocator, fake: *Fake, needle: []const u8, holder: Io.File) Tripwire {
        return .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} }, .arena = arena, .needle = needle, .fake = fake, .holder = holder };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Tripwire = @alignCast(@fieldParentPtr("writer", w));
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.text.appendSlice(self.arena, bytes) catch return error.WriteFailed;
            n += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| self.text.appendSlice(self.arena, last) catch return error.WriteFailed;
        n += last.len * splat;
        if (self.holder != null and std.mem.indexOf(u8, self.text.items, self.needle) != null) {
            self.built_while_held = count(self.fake.log.items, "xcodebuild ") > 0;
            self.release();
        }
        return n;
    }

    fn release(self: *Tripwire) void {
        if (self.holder) |file| file.close(fx.io);
        self.holder = null;
    }
};

test "a --build run holds the lock of its build folder until the app it built is installed, so no other run rewrites that app meanwhile, and lets it go after" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.branch_simulator });
    defer fake.deinit();
    try fake.repo(.branch);
    const lock = try productsLock(fake.arena, try fake.path(fx.cache), try fake.path("checkout/DerivedData"));
    fake.install_probe = lock;
    _ = try fake.launched(try fake.buildOpts());

    if (fake.held_at_install != true) {
        std.debug.print("the build folder was free while its app was being installed, so another run could rebuild it under the install\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(!try lockHeld(lock));
}

test "a --build run that finds another run building or installing from the same build folder waits, says so as a wait_products step, and builds only once that folder is let go" {
    var fake: Fake = undefined;
    try fake.init(.{ .devices_json = fx.branch_simulator });
    defer fake.deinit();
    try fake.repo(.branch);
    try fake.write(fx.cache ++ "/.keep", "");
    const lock = try productsLock(fake.arena, try fake.path(fx.cache), try fake.path("checkout/DerivedData"));
    const holder = try Io.Dir.cwd().createFile(fx.io, lock, .{ .lock = .exclusive });
    var tripwire: Tripwire = .init(fake.arena, &fake, "{\"event\":\"start\",\"step\":\"wait_products\"", holder);
    defer tripwire.release();
    var o = try fake.buildOpts();
    o.events = true;
    try std.testing.expectEqual(@as(u8, 0), fake.simInto(o, &tripwire.writer));

    if (tripwire.built_while_held != false) {
        std.debug.print("the run never said it waits for the build folder, or built while another run held it:\n{s}\n", .{tripwire.text.items});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 1), count(try fake.calls(), "xcodebuild "));
    try expectInOrder(tripwire.text.items, &.{ "{\"event\":\"start\",\"step\":\"wait_products\"", "{\"event\":\"done\",\"step\":\"wait_products\"", "{\"event\":\"start\",\"step\":\"build\"" });
}
