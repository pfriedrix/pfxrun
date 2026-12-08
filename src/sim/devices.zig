const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const json = @import("json.zig");

pub const Device = struct {
    udid: []const u8,
    name: []const u8,
    runtime: []const u8,
    available: bool,
    shut_down: bool = false,
    device_type: []const u8 = "",
    state: []const u8 = "",
    data_path: []const u8 = "",
};

pub const Choice = struct {
    runtime: []const u8,
    device_type: []const u8,
    device_type_name: []const u8,
};

pub const DevicesError = error{Unreadable} || Allocator.Error;
pub const ChoiceError = error{ Unreadable, NoSuitableRuntime } || Allocator.Error;

fn parseJson(arena: Allocator, text: []const u8) DevicesError!Value {
    return json.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotJson => error.Unreadable,
    };
}

fn required(object: std.json.ObjectMap, key: []const u8) error{Unreadable}![]const u8 {
    const value = object.get(key) orelse return error.Unreadable;
    if (value != .string) return error.Unreadable;
    return value.string;
}

fn optionalString(object: std.json.ObjectMap, key: []const u8) error{Unreadable}!?[]const u8 {
    const value = object.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .string) return error.Unreadable;
    return value.string;
}

fn optionalBool(object: std.json.ObjectMap, key: []const u8) error{Unreadable}!?bool {
    const value = object.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .bool) return error.Unreadable;
    return value.bool;
}

pub fn parseDevices(arena: Allocator, listed: []const u8) DevicesError![]const Device {
    const root = try parseJson(arena, listed);
    if (root != .object) return error.Unreadable;
    const runtimes = root.object.get("devices") orelse return error.Unreadable;
    if (runtimes != .object) return error.Unreadable;

    var out: std.ArrayList(Device) = .empty;
    var entries = json.sorted(runtimes.object);
    while (entries.next()) |entry| {
        if (entry.value != .array) return error.Unreadable;
        for (entry.value.array.items) |item| {
            if (item != .object) return error.Unreadable;
            const state = (try optionalString(item.object, "state")) orelse "";
            try out.append(arena, .{
                .udid = try required(item.object, "udid"),
                .name = try required(item.object, "name"),
                .runtime = entry.key,
                .available = (try optionalBool(item.object, "isAvailable")) orelse false,
                .shut_down = std.mem.eql(u8, state, "Shutdown"),
                .device_type = (try optionalString(item.object, "deviceTypeIdentifier")) orelse "",
                .state = state,
                .data_path = (try optionalString(item.object, "dataPath")) orelse "",
            });
        }
    }
    return out.items;
}

const Candidate = struct {
    version: []const i64,
    model: i64,
    runtime: []const u8,
    device_type: []const u8,
    device_type_name: []const u8,
};

pub const Want = struct {
    min_ios: u32,
    device: ?[]const u8 = null,
    runtime: ?[]const u8 = null,
};

pub fn newest(arena: Allocator, listed: []const u8, want: Want) ChoiceError!Choice {
    const root = try parseJson(arena, listed);
    if (root != .object) return error.Unreadable;
    const runtimes = root.object.get("runtimes") orelse return error.Unreadable;
    if (runtimes != .array) return error.Unreadable;

    var best: ?Candidate = null;
    for (runtimes.array.items) |item| {
        const found = try candidate(arena, item, want) orelse continue;
        if (best == null or precedes(best.?, found)) best = found;
    }
    const chosen = best orelse return error.NoSuitableRuntime;
    return .{ .runtime = chosen.runtime, .device_type = chosen.device_type, .device_type_name = chosen.device_type_name };
}

pub fn versionMatches(version: []const u8, wanted: []const u8) bool {
    if (!std.mem.startsWith(u8, version, wanted)) return false;
    return version.len == wanted.len or version[wanted.len] == '.';
}

fn candidate(arena: Allocator, item: Value, want: Want) ChoiceError!?Candidate {
    if (item != .object) return error.Unreadable;
    const runtime = item.object;
    const identifier = try required(runtime, "identifier");
    const version_text = try required(runtime, "version");
    const available = (try optionalBool(runtime, "isAvailable")) orelse return error.Unreadable;
    const platform = try optionalString(runtime, "platform");

    var best: ?struct { model: i64, identifier: []const u8, name: []const u8 } = null;
    if (runtime.get("supportedDeviceTypes")) |types| {
        if (types != .null) {
            if (types != .array) return error.Unreadable;
            for (types.array.items) |device_type| {
                if (device_type != .object) return error.Unreadable;
                const type_name = try required(device_type.object, "name");
                const type_identifier = try required(device_type.object, "identifier");
                const model = if (want.device) |name| (if (std.mem.eql(u8, type_name, name)) @as(i64, 0) else continue) else proModel(type_name) orelse continue;
                if (best == null or best.?.model < model) best = .{ .model = model, .identifier = type_identifier, .name = type_name };
            }
        }
    }

    if (platform == null or !std.mem.eql(u8, platform.?, "iOS")) return null;
    if (!available) return null;
    if (want.runtime) |wanted| {
        if (!versionMatches(version_text, wanted)) return null;
    }
    var version: std.ArrayList(i64) = .empty;
    var parts = std.mem.tokenizeScalar(u8, version_text, '.');
    while (parts.next()) |part| {
        const number = std.fmt.parseInt(i64, part, 10) catch continue;
        try version.append(arena, number);
    }
    if (version.items.len == 0 or version.items[0] < want.min_ios) return null;
    const pro = best orelse return null;
    return .{ .version = version.items, .model = pro.model, .runtime = identifier, .device_type = pro.identifier, .device_type_name = pro.name };
}

fn proModel(type_name: []const u8) ?i64 {
    var words = std.mem.tokenizeScalar(u8, type_name, ' ');
    const first = words.next() orelse return null;
    const number = words.next() orelse return null;
    const last = words.next() orelse return null;
    if (words.next() != null) return null;
    if (!std.mem.eql(u8, first, "iPhone") or !std.mem.eql(u8, last, "Pro")) return null;
    return std.fmt.parseInt(i64, number, 10) catch null;
}

fn precedes(a: Candidate, b: Candidate) bool {
    return switch (std.mem.order(i64, a.version, b.version)) {
        .lt => true,
        .gt => false,
        .eq => a.model < b.model,
    };
}

pub const old_runtime =
    \\{"bundlePath":"/b","buildversion":"20E247","platform":"iOS","runtimeRoot":"/r","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-16-4","version":"16.4","isInternal":false,"isAvailable":true,"name":"iOS 16.4","supportedDeviceTypes":[{"bundlePath":"/d","name":"iPhone 15 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-15-Pro","productFamily":"iPhone"}]}
;

pub const runtimes_json = "{\"runtimes\":[\n" ++ old_runtime ++ ",\n" ++
    \\{"bundlePath":"/b","buildversion":"23F1","platform":"iOS","runtimeRoot":"/r","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-5","version":"26.5","isInternal":false,"isAvailable":true,"name":"iOS 26.5","supportedDeviceTypes":[{"bundlePath":"/d","name":"iPhone 17 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro","productFamily":"iPhone"},{"bundlePath":"/d","name":"iPad Air 11-inch (M3)","identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M3","productFamily":"iPad"}]},
    \\{"bundlePath":"/b","buildversion":"24C1","platform":"iOS","runtimeRoot":"/r","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","version":"27.2","isInternal":false,"isAvailable":true,"name":"iOS 27.2","supportedDeviceTypes":[{"bundlePath":"/d","name":"iPhone 17 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro","productFamily":"iPhone"},{"bundlePath":"/d","name":"iPhone 18 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","productFamily":"iPhone"},{"bundlePath":"/d","name":"iPhone Air","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-Air","productFamily":"iPhone"}]},
    \\{"bundlePath":"/b","buildversion":"24C2","platform":"iOS","runtimeRoot":"/r","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4","version":"27.2","isInternal":false,"isAvailable":true,"name":"iOS 27.2","supportedDeviceTypes":[{"bundlePath":"/d","name":"iPhone Duo","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-Duo","productFamily":"iPhone"}]},
    \\{"bundlePath":"/b","buildversion":"24D1","platform":"iOS","runtimeRoot":"/r","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-3","version":"27.3","isInternal":false,"isAvailable":false,"name":"iOS 27.3","supportedDeviceTypes":[{"bundlePath":"/d","name":"iPhone 18 Pro","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","productFamily":"iPhone"}]},
    \\{"bundlePath":"/b","buildversion":"23R1","platform":"watchOS","runtimeRoot":"/r","identifier":"com.apple.CoreSimulator.SimRuntime.watchOS-12-0","version":"12.0","isInternal":false,"isAvailable":true,"name":"watchOS 12.0","supportedDeviceTypes":[{"bundlePath":"/d","name":"Apple Watch Series 11 (46mm)","identifier":"com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-11-46mm","productFamily":"Apple Watch"}]}
    \\]}
;

test "of the installed runtimes the newest available iOS from the minimum with the newest iPhone Pro is chosen, not a Duo-only or an unavailable one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const choice = try newest(arena_state.allocator(), runtimes_json, .{ .min_ios = 17 });
    try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimRuntime.iOS-27-2", choice.runtime);
    try std.testing.expectEqualStrings("iPhone 18 Pro", choice.device_type_name);
    try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro", choice.device_type);
}

test "without an iOS from the minimum no simulator is chosen, and a list that is not simctl's JSON is unreadable" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const only_old = "{\"runtimes\":[" ++ old_runtime ++ "]}";
    try std.testing.expectError(error.NoSuitableRuntime, newest(arena, only_old, .{ .min_ios = 17 }));
    try std.testing.expectError(error.NoSuitableRuntime, newest(arena, runtimes_json, .{ .min_ios = 28 }));
    try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimRuntime.iOS-16-4", (try newest(arena, only_old, .{ .min_ios = 16 })).runtime);
    try std.testing.expectError(error.Unreadable, newest(arena, "== Runtimes ==\niOS 27.2 (27.2 - 24C1)", .{ .min_ios = 17 }));
    try std.testing.expectError(error.Unreadable, newest(arena, "{\"runtimes\":[{\"version\":\"27.2\",\"isAvailable\":true}]}", .{ .min_ios = 17 }));
}

test "runtimes of the same version are told apart by the newest iPhone Pro each supports" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const text =
        \\{"runtimes":[
        \\{"identifier":"rt.a","version":"27.2","platform":"iOS","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 17 Pro","identifier":"dt.17"}]},
        \\{"identifier":"rt.b","version":"27.2","platform":"iOS","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 19 Pro","identifier":"dt.19"},{"name":"iPhone 9 Pro","identifier":"dt.9"}]},
        \\{"identifier":"rt.c","version":"27.1.9","platform":"iOS","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 20 Pro","identifier":"dt.20"}]}
        \\]}
    ;
    const choice = try newest(arena_state.allocator(), text, .{ .min_ios = 17 });
    try std.testing.expectEqualStrings("rt.b", choice.runtime);
    try std.testing.expectEqualStrings("dt.19", choice.device_type);
}

test "a device type the config names by its exact name picks the newest runtime that supports it, even an older one than an iPhone Pro would get" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ipad = try newest(arena, runtimes_json, .{ .min_ios = 17, .device = "iPad Air 11-inch (M3)" });
    try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimRuntime.iOS-26-5", ipad.runtime);
    try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M3", ipad.device_type);
    try std.testing.expectEqualStrings("iPad Air 11-inch (M3)", ipad.device_type_name);

    const air = try newest(arena, runtimes_json, .{ .min_ios = 17, .device = "iPhone Air" });
    try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimRuntime.iOS-27-2", air.runtime);
    try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimDeviceType.iPhone-Air", air.device_type);

    try std.testing.expectError(error.NoSuitableRuntime, newest(arena, runtimes_json, .{ .min_ios = 17, .device = "iPad Air" }));
    try std.testing.expectError(error.NoSuitableRuntime, newest(arena, runtimes_json, .{ .min_ios = 27, .device = "iPad Air 11-inch (M3)" }));
}

test "an iOS version the config names matches a runtime's version up to a dot, so 26 takes 26.0 and 26.2 but 26.2 never takes 26.20" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(versionMatches("26.0", "26"));
    try std.testing.expect(versionMatches("26.2", "26.2"));
    try std.testing.expect(versionMatches("26.2.1", "26.2"));
    try std.testing.expect(!versionMatches("26.20", "26.2"));
    try std.testing.expect(!versionMatches("260.1", "26"));
    try std.testing.expect(!versionMatches("26", "26.0"));

    const text =
        \\{"runtimes":[
        \\{"identifier":"rt.26-2","version":"26.2","platform":"iOS","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 17 Pro","identifier":"dt.17"}]},
        \\{"identifier":"rt.26-20","version":"26.20","platform":"iOS","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 17 Pro","identifier":"dt.17"}]},
        \\{"identifier":"rt.27-1","version":"27.1","platform":"iOS","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 18 Pro","identifier":"dt.18"}]}
        \\]}
    ;
    try std.testing.expectEqualStrings("rt.26-2", (try newest(arena, text, .{ .min_ios = 17, .runtime = "26.2" })).runtime);
    try std.testing.expectEqualStrings("rt.26-20", (try newest(arena, text, .{ .min_ios = 17, .runtime = "26" })).runtime);
    try std.testing.expectEqualStrings("rt.27-1", (try newest(arena, text, .{ .min_ios = 17 })).runtime);
    try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimRuntime.iOS-27-2", (try newest(arena, runtimes_json, .{ .min_ios = 17, .runtime = "27" })).runtime);
    try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimRuntime.iOS-26-5", (try newest(arena, runtimes_json, .{ .min_ios = 17, .runtime = "26", .device = "iPhone 17 Pro" })).runtime);
    try std.testing.expectError(error.NoSuitableRuntime, newest(arena, runtimes_json, .{ .min_ios = 17, .runtime = "27.3" }));
    try std.testing.expectError(error.NoSuitableRuntime, newest(arena, runtimes_json, .{ .min_ios = 17, .runtime = "26", .device = "iPhone 18 Pro" }));
}

test "simctl's device list gives every device with its runtime, type, state and whether it is available, and other output is unreadable" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\{"devices":{
        \\"com.apple.CoreSimulator.SimRuntime.iOS-27-2":[{"udid":"AAAA","name":"Acme live","state":"Shutdown","isAvailable":true,"deviceTypeIdentifier":"dt.18","dataPath":"/Users/me/Library/Developer/CoreSimulator/Devices/AAAA/data"},{"udid":"BBBB","name":"iPhone 18 Pro","state":"Booted","isAvailable":false},{"udid":"DDDD","name":"Acme live b","state":"Shutting Down","isAvailable":true}],
        \\"com.apple.CoreSimulator.SimRuntime.iOS-26-5":[{"udid":"CCCC","name":"Acme live"}]
        \\}}
    ;
    const devices = try parseDevices(arena, text);
    try std.testing.expectEqual(@as(usize, 4), devices.len);
    for (devices) |device| {
        if (std.mem.eql(u8, device.udid, "AAAA")) {
            try std.testing.expectEqualStrings("Acme live", device.name);
            try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimRuntime.iOS-27-2", device.runtime);
            try std.testing.expectEqualStrings("dt.18", device.device_type);
            try std.testing.expectEqualStrings("Shutdown", device.state);
            try std.testing.expectEqualStrings("/Users/me/Library/Developer/CoreSimulator/Devices/AAAA/data", device.data_path);
            try std.testing.expect(device.available and device.shut_down);
        } else if (std.mem.eql(u8, device.udid, "CCCC")) {
            try std.testing.expectEqualStrings("com.apple.CoreSimulator.SimRuntime.iOS-26-5", device.runtime);
            try std.testing.expectEqualStrings("", device.device_type);
            try std.testing.expectEqualStrings("", device.data_path);
            try std.testing.expect(!device.available and !device.shut_down);
        } else {
            if (device.shut_down) {
                std.debug.print("{s} is not shut down but read as such, so the cleanup would delete a simulator in use\n", .{device.udid});
                return error.TestUnexpectedResult;
            }
        }
    }

    try std.testing.expectError(error.Unreadable, parseDevices(arena, "== Devices =="));
    try std.testing.expectError(error.Unreadable, parseDevices(arena, "{\"devices\":{\"rt\":[{\"name\":\"no udid\"}]}}"));
}
