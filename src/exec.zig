const std = @import("std");
const Io = std.Io;

pub const Error = error{
    SpawnFailed,
    CommandFailed,
} || std.mem.Allocator.Error;

pub const Output = struct {
    stdout: []u8,
    stderr: []u8,
    code: u8,

    pub fn deinit(self: Output, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }

    pub fn ok(self: Output) bool {
        return self.code == 0;
    }

    pub fn trimmed(self: Output) []const u8 {
        return std.mem.trim(u8, self.stdout, " \t\r\n");
    }
};

fn cwdOption(cwd: ?[]const u8) std.process.Child.Cwd {
    return if (cwd) |path| .{ .path = path } else .inherit;
}

fn exitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

pub fn run(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, cwd: ?[]const u8) Error!Output {
    return runWith(gpa, io, argv, cwd, null);
}

pub fn runWith(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: ?[]const u8,
    environ: ?*const std.process.Environ.Map,
) Error!Output {
    const result = std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = cwdOption(cwd),
        .environ_map = environ,
    }) catch return Error.SpawnFailed;
    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .code = exitCode(result.term),
    };
}

pub fn capture(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, cwd: ?[]const u8) Error![]u8 {
    const out = try run(gpa, io, argv, cwd);
    defer out.deinit(gpa);
    if (!out.ok()) return Error.CommandFailed;
    return gpa.dupe(u8, out.trimmed());
}

pub fn succeeds(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, cwd: ?[]const u8) bool {
    const out = run(gpa, io, argv, cwd) catch return false;
    defer out.deinit(gpa);
    return out.ok();
}

pub fn inheritWith(
    io: Io,
    argv: []const []const u8,
    cwd: ?[]const u8,
    environ: ?*const std.process.Environ.Map,
) Error!u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = cwdOption(cwd),
        .environ_map = environ,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch return Error.SpawnFailed;
    const term = child.wait(io) catch return Error.SpawnFailed;
    return exitCode(term);
}

var forward_pid: std.posix.pid_t = 0;

fn forwardSignal(sig: std.posix.SIG) callconv(.c) void {
    if (forward_pid > 0) std.posix.kill(forward_pid, sig) catch {};
}

fn forwarding(on: bool) void {
    const act = std.posix.Sigaction{
        .handler = .{ .handler = if (on) forwardSignal else std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = if (on) std.posix.SA.RESTART else 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.HUP, &act, null);
}

pub fn statusOf(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal => |sig| 128 +| @as(u8, @truncate(@intFromEnum(sig))),
        else => 1,
    };
}

pub fn foreground(
    io: Io,
    argv: []const []const u8,
    cwd: ?[]const u8,
    environ: *const std.process.Environ.Map,
) Error!u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = cwdOption(cwd),
        .environ_map = environ,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch return Error.SpawnFailed;
    forward_pid = child.id.?;
    forwarding(true);
    defer {
        forwarding(false);
        forward_pid = 0;
    }
    const term = child.wait(io) catch return Error.SpawnFailed;
    return statusOf(term);
}

pub fn stream(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    environ: *const std.process.Environ.Map,
    sink: anytype,
) Error!u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = environ,
        .stdin = .inherit,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return Error.SpawnFailed;
    forward_pid = child.id.?;
    forwarding(true);
    defer {
        forwarding(false);
        forward_pid = 0;
    }

    var streams: Io.File.MultiReader.Buffer(2) = undefined;
    var reader: Io.File.MultiReader = undefined;
    reader.init(gpa, io, streams.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    while (true) {
        const more = if (reader.fill(4096, .none)) |_| true else |err| switch (err) {
            error.EndOfStream => false,
            else => return Error.SpawnFailed,
        };
        for (0..2) |index| {
            const r = reader.reader(index);
            const data = r.buffered();
            const cut = if (!more) data.len else if (std.mem.lastIndexOfScalar(u8, data, '\n')) |nl| nl + 1 else 0;
            if (cut == 0) continue;
            sink.emit(index, data[0..cut]);
            r.toss(cut);
        }
        if (!more) break;
    }
    const term = child.wait(io) catch return Error.SpawnFailed;
    return statusOf(term);
}

pub fn message(out: Output) []const u8 {
    const err = std.mem.trim(u8, out.stderr, " \t\r\n");
    if (err.len > 0) return err;
    return std.mem.trim(u8, out.stdout, " \t\r\n");
}

test "a command run in the foreground hands back its own exit code, and a signal as 128 plus its number" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    try std.testing.expectEqual(@as(u8, 7), try foreground(std.testing.io, &.{ "/bin/sh", "-c", "exit 7" }, null, &environ));
    const killed = try foreground(std.testing.io, &.{ "/bin/sh", "-c", "kill -TERM $$" }, null, &environ);
    if (killed != 128 + 15) {
        std.debug.print("a command killed by SIGTERM came back as {d}, so a caller reads a stopped build as one that failed on its own\n", .{killed});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectError(Error.SpawnFailed, foreground(std.testing.io, &.{"/nonexistent/xcodebuild"}, null, &environ));
}
