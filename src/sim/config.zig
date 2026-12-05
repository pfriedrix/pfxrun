const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const json = @import("json.zig");

pub const Release = struct {
    repository: []const u8,
    release: []const u8,
    asset: []const u8,
};

pub const Build = struct {
    project: []const u8,
    scheme: []const u8,
    derived_data: []const u8,
    destination: ?[]const u8 = null,
};

pub const Simulator = struct {
    name: []const u8,
    min_ios: u32,
    disabled_services: ?[]const []const u8 = null,
};

pub const Config = struct {
    bundle_id: []const u8,
    app: ?Release = null,
    build: ?Build = null,
    simulator: Simulator,
    storekit: ?[]const u8 = null,
};

pub const Need = enum { release, build };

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
        },
        .storekit = try check.optionalString(root, "", "storekit"),
    };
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
                .project = try check.string(build, "build.", "project"),
                .scheme = try check.string(build, "build.", "scheme"),
                .derived_data = try check.string(build, "build.", "derived_data"),
                .destination = if (build) |b| try check.optionalString(b, "build.", "destination") else null,
            };
        },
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
    try std.testing.expectEqualStrings("Acme.xcodeproj", built.build.?.project);
    try std.testing.expectEqualStrings("App", built.build.?.scheme);
    try std.testing.expectEqualStrings("DerivedData", built.build.?.derived_data);
    try std.testing.expect(built.build.?.destination == null);
    try std.testing.expect(built.app == null);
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
