const std = @import("std");
const Io = std.Io;
const ui = @import("ui.zig");
const git = @import("git.zig");
const exec = @import("exec.zig");

pub const App = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    ui: ui.Ui,
    git: ?git.Runner = null,
    launcher: ?exec.Launcher = null,
};

pub fn nowSeconds(io: Io) i64 {
    const ts = Io.Timestamp.now(io, .real);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
}

pub fn shortHead(head: []const u8) []const u8 {
    return head[0..@min(8, head.len)];
}
