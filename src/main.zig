const std = @import("std");
const Io = std.Io;

const app_mod = @import("app.zig");
const ui = @import("ui.zig");

const version = "0.1.0";

const usage =
    \\Usage: pfxrun <command> [options]
    \\
    \\Runs builds in warm build slots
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
    var out_writer: Io.File.Writer = .init(.stdout(), io, &out_buffer);
    var err_writer: Io.File.Writer = .init(.stderr(), io, &err_buffer);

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
    if (std.mem.startsWith(u8, first, "-")) return error.UnknownOption;
    return error.UnknownCommand;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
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
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownCommand => "Unknown command. Run `pfxrun --help`.",
        error.UnknownOption => "Unknown option. Run `pfxrun --help`.",
        else => @errorName(err),
    };
}
