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
    forward_pid = child.id.?;
    forwarding(true);
    defer {
        forwarding(false);
        forward_pid = 0;
    }
    const term = child.wait(io) catch return Error.SpawnFailed;
    return statusOf(term);
}

pub fn detach(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: ?[]const u8,
    environ: ?*const std.process.Environ.Map,
) Error!u8 {
    const words = try gpa.alloc([]const u8, argv.len + 4);
    defer gpa.free(words);
    words[0] = "/bin/sh";
    words[1] = "-c";
    words[2] = "\"$@\" </dev/null >/dev/null 2>&1 &";
    words[3] = "pfxrun-detached";
    @memcpy(words[4..], argv);
    var child = std.process.spawn(io, .{
        .argv = words,
        .cwd = cwdOption(cwd),
        .environ_map = environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }) catch return Error.SpawnFailed;
    const term = child.wait(io) catch return Error.SpawnFailed;
    return exitCode(term);
}

pub const Sink = struct {
    context: *anyopaque,
    write: *const fn (context: *anyopaque, index: usize, bytes: []const u8) void,

    pub fn emit(self: Sink, index: usize, bytes: []const u8) void {
        self.write(self.context, index, bytes);
    }
};

pub fn stream(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: ?[]const u8,
    environ: ?*const std.process.Environ.Map,
    sink: Sink,
) Error!u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = cwdOption(cwd),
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

pub const Stdio = union(enum) {
    capture,
    inherit,
    forward,
    stream: Sink,
    detached,
};

pub const Launch = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    environ: ?*const std.process.Environ.Map = null,
    stdio: Stdio = .capture,
};

pub const Launcher = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, gpa: std.mem.Allocator, launch: Launch) Error!Output,
};

pub fn launch(launcher: ?Launcher, gpa: std.mem.Allocator, io: Io, l: Launch) Error!Output {
    if (launcher) |it| return it.run(it.context, gpa, l);
    return switch (l.stdio) {
        .capture => runWith(gpa, io, l.argv, l.cwd, l.environ),
        .inherit => status(try inheritWith(io, l.argv, l.cwd, l.environ)),
        .forward => status(try foreground(io, l.argv, l.cwd, l.environ)),
        .stream => |sink| status(try stream(gpa, io, l.argv, l.cwd, l.environ, sink)),
        .detached => status(try detach(gpa, io, l.argv, l.cwd, l.environ)),
    };
}

fn status(code: u8) Output {
    return .{ .stdout = &.{}, .stderr = &.{}, .code = code };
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

const Collected = struct {
    out: std.ArrayList(u8) = .empty,
    err: std.ArrayList(u8) = .empty,

    fn sink(self: *Collected) Sink {
        return .{ .context = self, .write = collect };
    }

    fn collect(context: *anyopaque, index: usize, bytes: []const u8) void {
        const self: *Collected = @ptrCast(@alignCast(context));
        const into = if (index == 0) &self.out else &self.err;
        into.appendSlice(std.testing.allocator, bytes) catch {};
    }
};

test "with no launcher a command runs as a process in the given folder, its stdout and stderr reach the sink apart and its exit code comes back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = std.testing.allocator;
    const folder = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(folder);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    try environ.put("GREETING", "hello");

    var got: Collected = .{};
    defer got.out.deinit(gpa);
    defer got.err.deinit(gpa);
    const streamed = try launch(null, gpa, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "pwd -P; echo \"$GREETING\"; echo oops >&2; exit 5" },
        .cwd = folder,
        .environ = &environ,
        .stdio = .{ .stream = got.sink() },
    });
    try std.testing.expectEqual(@as(u8, 5), streamed.code);
    const wanted = try std.fmt.allocPrint(gpa, "{s}\nhello\n", .{folder});
    defer gpa.free(wanted);
    if (!std.mem.eql(u8, got.out.items, wanted) or !std.mem.eql(u8, got.err.items, "oops\n")) {
        std.debug.print("a slot's command printed {s} and {s}: a build's lines are lost, or land on the wrong stream\n", .{ got.out.items, got.err.items });
        return error.TestUnexpectedResult;
    }

    const captured = try launch(null, gpa, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", "pwd -P; exit 3" }, .cwd = folder });
    defer captured.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 3), captured.code);
    try std.testing.expectEqualStrings(folder, captured.trimmed());
    try std.testing.expectEqual(@as(u8, 4), (try launch(null, gpa, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", "exit 4" }, .stdio = .inherit })).code);
    try std.testing.expectError(Error.SpawnFailed, launch(null, gpa, std.testing.io, .{ .argv = &.{"/nonexistent/xcrun"} }));
}

extern "c" fn getpgrp() std.c.pid_t;

test "a detached command is handed off at once, outlives the wait and runs in a process group of its own" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = std.testing.allocator;
    const folder = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(folder);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");

    const started = Io.Timestamp.now(std.testing.io, .awake);
    const out = try launch(null, gpa, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 0.5; ps -o pgid= -p $$ > group.tmp; mv group.tmp group" },
        .cwd = folder,
        .environ = &environ,
        .stdio = .detached,
    });
    const waited_ms = @divTrunc(Io.Timestamp.now(std.testing.io, .awake).nanoseconds - started.nanoseconds, std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u8, 0), out.code);
    if (waited_ms >= 500) {
        std.debug.print("launching a detached command took {d} ms, as long as the command itself: the build waits for its own cleanup\n", .{waited_ms});
        return error.TestUnexpectedResult;
    }

    var group: ?[]u8 = null;
    defer if (group) |g| gpa.free(g);
    for (0..100) |_| {
        group = tmp.dir.readFileAlloc(std.testing.io, "group", gpa, .limited(64)) catch null;
        if (group != null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(50), .awake);
    }
    const written = group orelse {
        std.debug.print("the detached command never finished: it died with the launch that started it\n", .{});
        return error.TestUnexpectedResult;
    };
    const pgid = try std.fmt.parseInt(i32, std.mem.trim(u8, written, " \n"), 10);
    if (pgid == getpgrp()) {
        std.debug.print("the detached command shares pfxrun's process group, so Ctrl-C on the build stops the cleanup halfway\n", .{});
        return error.TestUnexpectedResult;
    }
}
