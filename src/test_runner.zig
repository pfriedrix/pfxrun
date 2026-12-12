const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const testing = std.testing;

pub const std_options: std.Options = .{ .logFn = log };

const clock: Io = Io.Threaded.global_single_threaded.io();
const slowest_shown = 10;

var log_err_count: usize = 0;

const Timed = struct { name: []const u8, ns: i96 };

pub fn main(init: std.process.Init.Minimal) void {
    const tests = builtin.test_functions;
    var timed_buf: [8192]Timed = undefined;
    const timed = timed_buf[0..tests.len];
    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    var leaked: usize = 0;
    const started = Io.Timestamp.now(clock, .awake);

    for (tests, 0..) |t, i| {
        testing.allocator_instance = .init(std.heap.page_allocator, .{ .canary = 0xc3a701ba, .check_write_after_free = true });
        testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
        testing.log_level = .warn;
        testing.environ = init.environ;

        const before = Io.Timestamp.now(clock, .awake);
        const outcome = t.func();
        timed[i] = .{ .name = t.name, .ns = Io.Timestamp.now(clock, .awake).nanoseconds - before.nanoseconds };

        testing.io_instance.deinit();
        if (testing.allocator_instance.deinit() != 0) {
            leaked += 1;
            std.debug.print("LEAK {s}\n", .{t.name});
        }
        if (outcome) |_| {
            passed += 1;
        } else |err| switch (err) {
            error.SkipZigTest => skipped += 1,
            else => {
                failed += 1;
                std.debug.print("FAIL {s} ({t})\n", .{ t.name, err });
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        }
    }

    std.mem.sort(Timed, timed, {}, slower);
    std.debug.print("Slowest tests:\n", .{});
    for (timed[0..@min(slowest_shown, timed.len)]) |t| std.debug.print("{d:>7.2}s  {s}\n", .{ seconds(t.ns), t.name });
    std.debug.print("{d} passed; {d} skipped; {d} failed in {d:.2}s.\n", .{ passed, skipped, failed, seconds(Io.Timestamp.now(clock, .awake).nanoseconds - started.nanoseconds) });
    if (leaked != 0) std.debug.print("{d} tests leaked memory.\n", .{leaked});
    if (log_err_count != 0) std.debug.print("{d} errors were logged.\n", .{log_err_count});
    if (failed != 0 or leaked != 0 or log_err_count != 0) std.process.exit(1);
}

fn slower(_: void, a: Timed, b: Timed) bool {
    return a.ns > b.ns;
}

fn seconds(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

pub fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@backingInt(level) <= @backingInt(std.log.Level.err)) log_err_count +|= 1;
    if (@backingInt(level) <= @backingInt(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
    }
}
