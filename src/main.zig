const std = @import("std");
const Io = std.Io;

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

    var out_buffer: [4 * 1024]u8 = undefined;
    var out_writer: Io.File.Writer = .init(.stdout(), io, &out_buffer);
    const out = &out_writer.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2 or eq(args[1], "-h") or eq(args[1], "--help") or eq(args[1], "help")) {
        try out.print("{s}\n", .{usage});
        return;
    }
    if (eq(args[1], "-V") or eq(args[1], "--version")) {
        try out.print("{s}\n", .{version});
        return;
    }
    out.flush() catch {};
    var err_buffer: [1024]u8 = undefined;
    var err_writer: Io.File.Writer = .init(.stderr(), io, &err_buffer);
    err_writer.interface.print("Unknown command. Run `pfxrun --help`.\n", .{}) catch {};
    err_writer.interface.flush() catch {};
    std.process.exit(1);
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
