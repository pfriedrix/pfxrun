const std = @import("std");
const Io = std.Io;
const app_mod = @import("app.zig");

pub const Mode = enum { human, json };

pub const Option = struct {
    value: []const u8,
    label: []const u8,
};

pub const Choices = struct {
    flag: ?[]const u8,
    options: []const Option,
};

pub fn refuse(
    app: app_mod.App,
    mode: Mode,
    code: []const u8,
    comptime fmt: []const u8,
    args: anytype,
    choices: ?Choices,
) error{Failed} {
    const message = std.fmt.allocPrint(app.gpa, fmt, args) catch "";
    if (mode == .json) app.ui.payload("{s}\n", .{body(app.gpa, code, message, choices)});
    app.ui.fail("{s}", .{withChoices(app.gpa, message, choices)});
    app.ui.flush();
    return error.Failed;
}

fn withChoices(gpa: std.mem.Allocator, message: []const u8, choices: ?Choices) []const u8 {
    const offered = choices orelse return message;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(gpa, message) catch return message;
    for (offered.options) |option| {
        const line = if (offered.flag) |flag|
            std.fmt.allocPrint(gpa, "\n  {s} {s}  ({s})", .{ flag, option.value, option.label })
        else
            std.fmt.allocPrint(gpa, "\n  {s}  ({s})", .{ option.value, option.label });
        out.appendSlice(gpa, line catch return message) catch return message;
    }
    return out.items;
}

pub fn body(gpa: std.mem.Allocator, code: []const u8, message: []const u8, choices: ?Choices) []const u8 {
    return std.json.Stringify.valueAlloc(gpa, .{
        .@"error" = .{ .code = code, .message = message, .choices = choices },
    }, .{ .whitespace = .indent_2 }) catch "{\"error\":{\"code\":\"internal\"}}";
}

const Captured = struct {
    out_buf: [4096]u8 = undefined,
    err_buf: [4096]u8 = undefined,
    out: Io.Writer = undefined,
    err: Io.Writer = undefined,

    fn app(self: *Captured, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, divert: bool) app_mod.App {
        self.out = .fixed(&self.out_buf);
        self.err = .fixed(&self.err_buf);
        return .{
            .gpa = gpa,
            .io = std.testing.io,
            .environ = environ,
            .ui = .{ .io = std.testing.io, .out = &self.out, .err = &self.err, .divert = divert },
        };
    }
};

test "a refusal under --json carries code, message and choices, with choices null when there are none" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);

    var plain: Captured = .{};
    const bare = refuse(plain.app(arena, &environ, true), .json, "not_a_repository", "Run {s} inside a repository.", .{"`pfxrun slots`"}, null);
    try std.testing.expectEqual(error.Failed, bare);

    const Schema = struct {
        @"error": struct {
            code: []const u8,
            message: []const u8,
            choices: ?struct { flag: ?[]const u8, options: []struct { value: []const u8, label: []const u8 } },
        },
    };
    const parsed = try std.json.parseFromSliceLeaky(Schema, arena, plain.out.buffered(), .{});
    try std.testing.expectEqualStrings("not_a_repository", parsed.@"error".code);
    try std.testing.expectEqualStrings("Run `pfxrun slots` inside a repository.", parsed.@"error".message);
    if (parsed.@"error".choices != null or std.mem.indexOf(u8, plain.out.buffered(), "\"choices\": null") == null) {
        std.debug.print("a refusal with nothing to choose from must still carry \"choices\": null — a caller " ++
            "that reads the key unconditionally breaks on its absence. Payload: {s}\n", .{plain.out.buffered()});
        return error.TestExpectedEqual;
    }

    var offered: Captured = .{};
    try std.testing.expectEqual(error.Failed, refuse(offered.app(arena, &environ, true), .json, "slot_not_found", "There is no slot 4.", .{}, .{
        .flag = null,
        .options = &.{ .{ .value = "1", .label = "slot" }, .{ .value = "2", .label = "slot" } },
    }));
    const with = try std.json.parseFromSliceLeaky(Schema, arena, offered.out.buffered(), .{});
    try std.testing.expect(with.@"error".choices.?.flag == null);
    try std.testing.expectEqual(@as(usize, 2), with.@"error".choices.?.options.len);
    try std.testing.expectEqualStrings("2", with.@"error".choices.?.options[1].value);
}

test "a human refusal writes nothing to stdout and lists the choices under the message" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);

    var cap: Captured = .{};
    try std.testing.expectEqual(error.Failed, refuse(cap.app(arena, &environ, false), .human, "target_not_found", "That folder is not an orphan.", .{}, .{
        .flag = "--path",
        .options = &.{.{ .value = "/r/App-1234abcd", .label = "App-1234abcd" }},
    }));
    try std.testing.expectEqualStrings("", cap.out.buffered());
    try std.testing.expect(std.mem.indexOf(u8, cap.err.buffered(), "That folder is not an orphan.") != null);
    try std.testing.expect(std.mem.indexOf(u8, cap.err.buffered(), "--path /r/App-1234abcd") != null);
}
