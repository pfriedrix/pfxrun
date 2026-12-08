const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const json = @import("json.zig");
const capabilities = @import("capabilities.zig");

pub const Release = struct {
    repository: []const u8,
    release: []const u8,
    asset: []const u8,
};

pub const Build = struct {
    project: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    scheme: []const u8,
    derived_data: []const u8,
    configuration: []const u8 = "Debug",
    destination: ?[]const u8 = null,

    pub fn target(self: Build) []const u8 {
        return self.workspace orelse self.project orelse "";
    }
};

pub const Simulator = struct {
    name: []const u8,
    min_ios: u32,
    disabled_services: ?[]const []const u8 = null,
    without: ?[]const []const u8 = null,
    device: ?[]const u8 = null,
    runtime: ?[]const u8 = null,

    pub fn services(self: Simulator, arena: Allocator) Allocator.Error!?[]const []const u8 {
        if (self.without == null and self.disabled_services == null) return null;
        var words: std.ArrayList([]const u8) = .empty;
        if (self.without) |names| try words.appendSlice(arena, names);
        if (self.disabled_services) |raw| try words.appendSlice(arena, raw);
        return try capabilities.expand(arena, words.items);
    }
};

pub const Config = struct {
    bundle_id: []const u8,
    app: ?Release = null,
    build: ?Build = null,
    simulator: Simulator,
    storekit: ?[]const u8 = null,
};

pub const Need = enum { release, build, local };

pub const Loaded = union(enum) {
    config: Config,
    invalid: []const u8,
};

const max_size = 1 << 20;

pub fn load(arena: Allocator, io: Io, file: []const u8, need: Need) Allocator.Error!Loaded {
    const text = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(max_size)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{ .invalid = try std.fmt.allocPrint(arena, "There is no config {s}.", .{file}) },
        else => return .{ .invalid = try std.fmt.allocPrint(arena, "The config {s} cannot be read: {s}.", .{ file, @errorName(err) }) },
    };
    return parse(arena, file, text, need);
}

pub fn parse(arena: Allocator, file: []const u8, text: []const u8, need: Need) Allocator.Error!Loaded {
    const value = json.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotJson => return notAnObject(arena, file),
    };
    if (value != .object) return notAnObject(arena, file);

    var check: Check = .{ .arena = arena };
    const root = value.object;
    const bundle_id = try check.string(root, "", "bundle_id");
    if (check.found and !bundleLike(bundle_id)) {
        try check.problem("bundle_id {s} is not a bundle id: only ASCII letters, digits, \".\" and \"-\"", .{try json.compact(arena, .{ .string = bundle_id })});
    }
    const simulator = try check.object(root, "", "simulator");
    var config: Config = .{
        .bundle_id = bundle_id,
        .simulator = .{
            .name = try check.string(simulator, "simulator.", "name"),
            .min_ios = try check.version(simulator, "simulator.", "min_ios"),
            .disabled_services = try check.optionalStrings(simulator, "simulator.", "disabled_services"),
            .without = try check.capabilityList(simulator, "simulator.", "without"),
            .device = if (simulator) |s| try check.optionalString(s, "simulator.", "device") else null,
            .runtime = if (simulator) |s| try check.optionalString(s, "simulator.", "runtime") else null,
        },
        .storekit = try check.optionalString(root, "", "storekit"),
    };
    if (config.simulator.runtime) |runtime| {
        if (versionMajor(runtime)) |major| {
            if (major < config.simulator.min_ios) {
                try check.problem("simulator.runtime {s} is older than simulator.min_ios {d}", .{ try json.compact(arena, .{ .string = runtime }), config.simulator.min_ios });
            }
        } else {
            try check.problem("simulator.runtime must be an iOS version such as \"26\" or \"26.2\", not {s}", .{try json.compact(arena, .{ .string = runtime })});
        }
    }
    switch (need) {
        .release => {
            const app = try check.object(root, "", "app");
            config.app = .{
                .repository = try check.string(app, "app.", "repository"),
                .release = try check.string(app, "app.", "release"),
                .asset = try check.string(app, "app.", "asset"),
            };
        },
        .build => {
            const build = try check.object(root, "", "build");
            config.build = .{
                .project = if (build) |b| try check.optionalString(b, "build.", "project") else null,
                .workspace = if (build) |b| try check.optionalString(b, "build.", "workspace") else null,
                .scheme = try check.string(build, "build.", "scheme"),
                .derived_data = try check.string(build, "build.", "derived_data"),
                .configuration = if (build) |b| (try check.optionalString(b, "build.", "configuration")) orelse "Debug" else "Debug",
                .destination = if (build) |b| try check.optionalString(b, "build.", "destination") else null,
            };
            if (build) |b| {
                const named = config.build.?;
                if (named.project != null and named.workspace != null) {
                    try check.problem("build.project and build.workspace both name what to build: keep one of them", .{});
                } else if (named.project == null and named.workspace == null and b.get("project") == null and b.get("workspace") == null) {
                    try check.problem("missing build.project or build.workspace (a string)", .{});
                }
            }
        },
        .local => {},
    }

    if (check.problems.items.len > 0) {
        const list = try std.mem.join(arena, "\n  ", check.problems.items);
        return .{ .invalid = try std.fmt.allocPrint(arena, "The config {s} does not fit pfxrun sim:\n  {s}", .{ file, list }) };
    }
    return .{ .config = config };
}

fn notAnObject(arena: Allocator, file: []const u8) Allocator.Error!Loaded {
    return .{ .invalid = try std.fmt.allocPrint(arena, "The config {s} is not a JSON object.", .{file}) };
}

fn versionMajor(text: []const u8) ?u32 {
    var major: ?u32 = null;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| {
        if (part.len == 0) return null;
        for (part) |c| if (!std.ascii.isDigit(c)) return null;
        const number = std.fmt.parseInt(u32, part, 10) catch return null;
        if (major == null) major = number;
    }
    return major;
}

fn bundleLike(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return false;
    }
    return true;
}

const Check = struct {
    arena: Allocator,
    problems: std.ArrayList([]const u8) = .empty,
    found: bool = false,

    fn problem(self: *Check, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try self.problems.append(self.arena, try std.fmt.allocPrint(self.arena, fmt, args));
    }

    fn field(self: *Check, parent: ?std.json.ObjectMap, prefix: []const u8, key: []const u8, kind: []const u8) Allocator.Error!?Value {
        self.found = false;
        const map = parent orelse return null;
        return map.get(key) orelse {
            try self.problem("missing {s}{s} ({s})", .{ prefix, key, kind });
            return null;
        };
    }

    fn wrong(self: *Check, prefix: []const u8, key: []const u8, kind: []const u8, value: Value) Allocator.Error!void {
        try self.problem("{s}{s} must be {s}, not {s}", .{ prefix, key, kind, try json.compact(self.arena, value) });
    }

    fn string(self: *Check, parent: ?std.json.ObjectMap, prefix: []const u8, key: []const u8) Allocator.Error![]const u8 {
        const value = (try self.field(parent, prefix, key, "a string")) orelse return "";
        if (value != .string) {
            try self.wrong(prefix, key, "a string", value);
            return "";
        }
        self.found = true;
        return value.string;
    }

    fn optionalString(self: *Check, parent: std.json.ObjectMap, prefix: []const u8, key: []const u8) Allocator.Error!?[]const u8 {
        const value = parent.get(key) orelse return null;
        if (value != .string) {
            try self.wrong(prefix, key, "a string", value);
            return null;
        }
        return value.string;
    }

    fn capabilityList(self: *Check, parent: ?std.json.ObjectMap, prefix: []const u8, key: []const u8) Allocator.Error!?[]const []const u8 {
        const map = parent orelse return null;
        const value = map.get(key) orelse return null;
        if (value == .string and std.mem.eql(u8, value.string, capabilities.everything)) return try capabilities.names(self.arena);
        if (value != .array) {
            try self.wrong(prefix, key, "\"all\" or an array of capability names", value);
            return null;
        }
        const list = try self.arena.alloc([]const u8, value.array.items.len);
        for (value.array.items, list) |item, *slot| {
            if (item != .string) {
                try self.wrong(prefix, key, "\"all\" or an array of capability names", value);
                return null;
            }
            if (capabilities.lookup(item.string) == null) {
                const known = try std.mem.join(self.arena, ", ", try capabilities.names(self.arena));
                try self.problem("{s}{s} names {s}, which is not a capability; the capabilities are {s}, and a service by its own name goes in {s}disabled_services", .{ prefix, key, try json.compact(self.arena, item), known, prefix });
                return null;
            }
            slot.* = item.string;
        }
        return list;
    }

    fn optionalStrings(self: *Check, parent: ?std.json.ObjectMap, prefix: []const u8, key: []const u8) Allocator.Error!?[]const []const u8 {
        const map = parent orelse return null;
        const value = map.get(key) orelse return null;
        if (value == .array) {
            const list = try self.arena.alloc([]const u8, value.array.items.len);
            for (value.array.items, list) |item, *slot| {
                if (item != .string) break;
                slot.* = item.string;
            } else return list;
        }
        try self.wrong(prefix, key, "an array of strings", value);
        return null;
    }

    fn object(self: *Check, parent: ?std.json.ObjectMap, prefix: []const u8, key: []const u8) Allocator.Error!?std.json.ObjectMap {
        const value = (try self.field(parent, prefix, key, "an object")) orelse return null;
        if (value != .object) {
            try self.wrong(prefix, key, "an object", value);
            return null;
        }
        return value.object;
    }

    fn version(self: *Check, parent: ?std.json.ObjectMap, prefix: []const u8, key: []const u8) Allocator.Error!u32 {
        const value = (try self.field(parent, prefix, key, "a whole number")) orelse return 0;
        if (value == .integer and value.integer >= 0 and value.integer <= std.math.maxInt(u32)) return @intCast(value.integer);
        try self.wrong(prefix, key, "a whole number from 0", value);
        return 0;
    }
};

pub const example =
    \\{
    \\  "bundle_id": "com.example.acme",
    \\  "app": {"repository": "example/acme", "release": "latest", "asset": "Acme.app.tar.gz"},
    \\  "build": {"project": "Acme.xcodeproj", "scheme": "App", "derived_data": "DerivedData", "wrapper": ["warm", "--"]},
    \\  "simulator": {"name": "Acme live", "min_ios": 17},
    \\  "server": {"port": "acme_port"},
    \\  "flags": {"onboarding": {"default": "v1"}}
    \\}
;

test "a config gives the bundle id, the release or the build the run needs, and the simulator, and ignores every other key" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const released = (try parse(arena, "acme.json", example, .release)).config;
    try std.testing.expectEqualStrings("com.example.acme", released.bundle_id);
    try std.testing.expectEqualStrings("example/acme", released.app.?.repository);
    try std.testing.expectEqualStrings("latest", released.app.?.release);
    try std.testing.expectEqualStrings("Acme.app.tar.gz", released.app.?.asset);
    try std.testing.expect(released.build == null);
    try std.testing.expectEqualStrings("Acme live", released.simulator.name);
    try std.testing.expectEqual(@as(u32, 17), released.simulator.min_ios);
    try std.testing.expect(released.simulator.disabled_services == null);
    try std.testing.expect(released.storekit == null);

    const built = (try parse(arena, "acme.json", example, .build)).config;
    try std.testing.expectEqualStrings("Acme.xcodeproj", built.build.?.project.?);
    try std.testing.expect(built.build.?.workspace == null);
    try std.testing.expectEqualStrings("App", built.build.?.scheme);
    try std.testing.expectEqualStrings("DerivedData", built.build.?.derived_data);
    try std.testing.expectEqualStrings("Debug", built.build.?.configuration);
    try std.testing.expect(built.build.?.destination == null);
    try std.testing.expect(built.app == null);
    try std.testing.expect(built.simulator.device == null and built.simulator.runtime == null);

    const local = (try parse(arena, "acme.json", "{\"bundle_id\": \"com.example.acme\", \"simulator\": {\"name\": \"Acme live\", \"min_ios\": 17}}", .local)).config;
    try std.testing.expect(local.app == null and local.build == null);
}

test "a config names a workspace instead of a project, a configuration other than Debug, and the simulator's device type and iOS version when it has them" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\{"bundle_id": "com.example.acme",
        \\ "build": {"workspace": "/Users/me/src/app/Acme.xcworkspace", "scheme": "App", "derived_data": "DerivedData", "configuration": "Release"},
        \\ "simulator": {"name": "Acme live", "min_ios": 17, "device": "iPad Air 11-inch (M3)", "runtime": "26.2"}}
    ;
    const config = (try parse(arena, "acme.json", text, .build)).config;
    try std.testing.expectEqualStrings("/Users/me/src/app/Acme.xcworkspace", config.build.?.workspace.?);
    try std.testing.expect(config.build.?.project == null);
    try std.testing.expectEqualStrings("/Users/me/src/app/Acme.xcworkspace", config.build.?.target());
    try std.testing.expectEqualStrings("Release", config.build.?.configuration);
    try std.testing.expectEqualStrings("iPad Air 11-inch (M3)", config.simulator.device.?);
    try std.testing.expectEqualStrings("26.2", config.simulator.runtime.?);
}

test "a build that names both a project and a workspace, or neither, is refused, and so is a runtime that is not an iOS version or is older than the minimum" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const both =
        \\{"bundle_id": "com.example.acme", "build": {"project": "Acme.xcodeproj", "workspace": "Acme.xcworkspace", "scheme": "App", "derived_data": "DerivedData"},
        \\ "simulator": {"name": "Acme live", "min_ios": 17, "runtime": "26.x"}}
    ;
    const twice = (try parse(arena, "acme.json", both, .build)).invalid;
    for ([_][]const u8{ "build.project and build.workspace both name what to build", "simulator.runtime must be an iOS version", "\"26.x\"" }) |fragment| {
        if (std.mem.indexOf(u8, twice, fragment) == null) {
            std.debug.print("\"{s}\" is missing from:\n{s}\n", .{ fragment, twice });
            return error.TestExpectedMention;
        }
    }

    const neither =
        \\{"bundle_id": "com.example.acme", "build": {"scheme": "App", "derived_data": "DerivedData"},
        \\ "simulator": {"name": "Acme live", "min_ios": 17, "runtime": "16.4"}}
    ;
    const none = (try parse(arena, "acme.json", neither, .build)).invalid;
    for ([_][]const u8{ "missing build.project or build.workspace", "simulator.runtime \"16.4\" is older than simulator.min_ios 17" }) |fragment| {
        if (std.mem.indexOf(u8, none, fragment) == null) {
            std.debug.print("\"{s}\" is missing from:\n{s}\n", .{ fragment, none });
            return error.TestExpectedMention;
        }
    }
    const without_runtime = try std.mem.replaceOwned(u8, arena, neither, ", \"runtime\": \"16.4\"", "");
    try std.testing.expect((try parse(arena, "acme.json", without_runtime, .local)) == .config);
}

test "a config names the build's destination, the services to keep disabled and the StoreKit configuration when it has them" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\{"bundle_id": "com.example.acme", "storekit": "Products.storekit",
        \\ "build": {"project": "Acme.xcodeproj", "scheme": "App", "derived_data": "DerivedData", "destination": "generic/platform=iOS Simulator"},
        \\ "simulator": {"name": "Acme live", "min_ios": 17, "disabled_services": ["com.example.indexer", "com.example.tips"]}}
    ;
    const config = (try parse(arena, "acme.json", text, .build)).config;
    try std.testing.expectEqualStrings("generic/platform=iOS Simulator", config.build.?.destination.?);
    try std.testing.expectEqualStrings("Products.storekit", config.storekit.?);
    try std.testing.expectEqual(@as(usize, 2), config.simulator.disabled_services.?.len);
    try std.testing.expectEqualStrings("com.example.tips", config.simulator.disabled_services.?[1]);
}

test "simulator.without names capabilities or all, adds their services ahead of disabled_services, and refuses a word that is not a capability" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const named = (try parse(arena, "acme.json",
        \\{"bundle_id": "com.example.acme", "simulator": {"name": "Acme live", "min_ios": 17, "without": ["push", "weather"], "disabled_services": ["com.example.indexer", "com.apple.apsd"]}}
    , .local)).config;
    const base = (try named.simulator.services(arena)).?;
    try std.testing.expectEqual(@as(usize, 3), base.len);
    try std.testing.expectEqualStrings("com.apple.apsd", base[0]);
    try std.testing.expectEqualStrings("com.apple.weatherd", base[1]);
    try std.testing.expectEqualStrings("com.example.indexer", base[2]);

    const all = (try parse(arena, "acme.json",
        \\{"bundle_id": "com.example.acme", "simulator": {"name": "Acme live", "min_ios": 17, "without": "all"}}
    , .local)).config;
    try std.testing.expectEqual(capabilities.table.len, all.simulator.without.?.len);

    const none = (try parse(arena, "acme.json",
        \\{"bundle_id": "com.example.acme", "simulator": {"name": "Acme live", "min_ios": 17}}
    , .local)).config;
    if (try none.simulator.services(arena) != null) {
        std.debug.print("a config that names no services would have every simulator's services rewritten\n", .{});
        return error.TestUnexpectedResult;
    }

    const wrong = try parse(arena, "acme.json",
        \\{"bundle_id": "com.example.acme", "simulator": {"name": "Acme live", "min_ios": 17, "without": ["pushes"]}}
    , .local);
    try std.testing.expect(std.mem.indexOf(u8, wrong.invalid, "simulator.without names \"pushes\", which is not a capability") != null);
    try std.testing.expect(std.mem.indexOf(u8, wrong.invalid, "push, location") != null);
}

test "a config without the build is refused for --build but not for the release, and every missing key and key of the wrong type is named by its path in one message that names the file" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\{"bundle_id": "com.example.acme", "app": {"repository": "example/acme", "release": "latest", "asset": "Acme.app.tar.gz"},
        \\ "simulator": {"name": "Acme live", "min_ios": "17", "disabled_services": "com.example.indexer"}, "storekit": 3}
    ;
    const message = (try parse(arena, "/w/acme.json", text, .build)).invalid;
    for ([_][]const u8{ "/w/acme.json", "missing build (an object)", "simulator.min_ios must be a whole number from 0, not \"17\"", "simulator.disabled_services must be an array of strings", "storekit must be a string, not 3" }) |fragment| {
        if (std.mem.indexOf(u8, message, fragment) == null) {
            std.debug.print("\"{s}\" is missing from:\n{s}\n", .{ fragment, message });
            return error.TestExpectedMention;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, message, "app.") == null);

    const nameless = "{\"bundle_id\": \"com.example.acme\", \"build\": {\"project\": \"Acme.xcodeproj\", \"scheme\": \"App\", \"derived_data\": \"DerivedData\"}, \"simulator\": {\"name\": \"Acme live\", \"min_ios\": 17}}";
    const missing = (try parse(arena, "acme.json", nameless, .release)).invalid;
    try std.testing.expect(std.mem.indexOf(u8, missing, "missing app (an object)") != null);
    try std.testing.expect((try parse(arena, "acme.json", nameless, .build)) == .config);
}

test "a bundle id with characters a bundle id cannot have is refused, because it goes into the simulator's privacy database" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try std.mem.replaceOwned(u8, arena, example, "com.example.acme", "com.example.acme'; DROP TABLE access; --");
    const message = (try parse(arena, "acme.json", text, .release)).invalid;
    try std.testing.expect(std.mem.indexOf(u8, message, "is not a bundle id") != null);
}

test "a config that is not there, not JSON or not an object is refused with a reason that names the file" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);

    const absent = try std.fs.path.join(arena, &.{ dir, "absent.json" });
    try std.testing.expect(std.mem.indexOf(u8, (try load(arena, std.testing.io, absent, .release)).invalid, absent) != null);
    try std.testing.expect(std.mem.indexOf(u8, (try parse(arena, "x.json", "{nope", .release)).invalid, "x.json is not a JSON object") != null);
    try std.testing.expect(std.mem.indexOf(u8, (try parse(arena, "x.json", "[1]", .release)).invalid, "x.json is not a JSON object") != null);
}
