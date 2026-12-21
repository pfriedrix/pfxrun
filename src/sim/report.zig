const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Mode = enum { human, events };

pub const Step = enum {
    simulator,
    wait_template,
    template,
    template_shutdown,
    clone,
    release,
    download,
    unpack,
    wait_products,
    build,
    wait_slot,
    wait_permit,
    boot,
    services,
    services_reboot,
    install,
    privacy,
    tracking_reboot,
    defaults,
    launch,
};

pub const Note = enum {
    leftover_deleted,
    leftover_kept,
    clone_failed,
    device_changed,
    services_differ,
    defaults_retry,
    storekit_kept,
    build,
    build_skipped,
};

pub const Watch = struct {
    path: []const u8,
    total_bytes: u64,
};

pub const Timed = struct {
    step: []const u8,
    seconds: f64,
};

const Open = struct {
    step: Step,
    started: i64,
    index: usize,
};

pub const Report = struct {
    gpa: Allocator,
    io: Io,
    err: *Io.Writer,
    mode: Mode,
    started: i64,
    open: std.ArrayList(Open) = .empty,
    timed: std.ArrayList(Timed) = .empty,
    failing: bool = false,

    pub fn init(gpa: Allocator, io: Io, err: *Io.Writer, mode: Mode) Report {
        return .{ .gpa = gpa, .io = io, .err = err, .mode = mode, .started = nowMs(io) };
    }

    pub fn begin(self: *Report, step: Step, comptime fmt: []const u8, args: anytype, values: anytype) void {
        self.beginWatching(step, fmt, args, values, null);
    }

    pub fn beginWatching(self: *Report, step: Step, comptime fmt: []const u8, args: anytype, values: anytype, watch: ?Watch) void {
        const label = std.fmt.allocPrint(self.gpa, fmt, args) catch fmt;
        self.timed.append(self.gpa, .{ .step = @tagName(step), .seconds = 0 }) catch return;
        self.open.append(self.gpa, .{ .step = step, .started = nowMs(self.io), .index = self.timed.items.len - 1 }) catch return;
        switch (self.mode) {
            .human => self.line("pfxrun: {s}…", .{label}),
            .events => self.event(.{ .event = "start", .step = @tagName(step), .label = label, .values = values, .watch = watch }),
        }
    }

    pub fn end(self: *Report) void {
        const open = self.open.pop() orelse return;
        const took = secondsSince(self.io, open.started);
        self.timed.items[open.index].seconds = took;
        if (self.mode == .events) {
            self.event(.{ .event = if (self.failing) "failed" else "done", .step = @tagName(open.step), .seconds = took });
        }
    }

    pub fn note(self: *Report, kind: Note, comptime fmt: []const u8, args: anytype, values: anytype) void {
        const message = std.fmt.allocPrint(self.gpa, fmt, args) catch fmt;
        switch (self.mode) {
            .human => self.line("pfxrun: {s}", .{message}),
            .events => self.event(.{ .event = "note", .step = self.current(), .note = @tagName(kind), .message = message, .values = values }),
        }
    }

    pub fn info(self: *Report, comptime fmt: []const u8, args: anytype) void {
        if (self.mode == .human) self.line(fmt, args);
    }

    pub fn failure(self: *Report, code: []const u8, message: []const u8) void {
        if (self.mode == .events) self.event(.{ .event = "error", .code = code, .message = message });
    }

    pub fn failed(self: *Report) void {
        self.failing = true;
    }

    pub fn recovered(self: *Report) void {
        self.failing = false;
    }

    pub fn total(self: *Report) f64 {
        return secondsSince(self.io, self.started);
    }

    fn current(self: *Report) ?[]const u8 {
        const last = self.open.getLastOrNull() orelse return null;
        return @tagName(last.step);
    }

    fn line(self: *Report, comptime fmt: []const u8, args: anytype) void {
        self.err.print(fmt ++ "\n", args) catch {};
        self.err.flush() catch {};
    }

    fn event(self: *Report, value: anytype) void {
        const text = std.json.Stringify.valueAlloc(self.gpa, value, .{}) catch return;
        self.line("{s}", .{text});
    }
};

fn nowMs(io: Io) i64 {
    const stamp = Io.Timestamp.now(io, .awake);
    return @intCast(@divTrunc(stamp.nanoseconds, std.time.ns_per_ms));
}

fn secondsSince(io: Io, started: i64) f64 {
    const ms = @max(nowMs(io) - started, 0);
    return @as(f64, @floatFromInt(ms)) / 1000.0;
}

const Captured = struct {
    buffer: [8192]u8 = undefined,
    writer: Io.Writer = undefined,

    fn report(self: *Captured, gpa: Allocator, mode: Mode) Report {
        self.writer = .fixed(&self.buffer);
        return .init(gpa, std.testing.io, &self.writer, mode);
    }
};

test "in human mode a step is one line when it starts and a note is a line of its own, and nothing marks the end" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var captured: Captured = .{};
    var report = captured.report(arena_state.allocator(), .human);

    report.begin(.clone, "cloning simulator {s} from template {s}", .{ "Acme live x", "Acme live: template" }, .{ .simulator = "Acme live x" });
    report.note(.clone_failed, "could not clone {s}", .{"Acme live x"}, .{});
    report.end();
    try std.testing.expectEqualStrings(
        "pfxrun: cloning simulator Acme live x from template Acme live: template…\npfxrun: could not clone Acme live x\n",
        captured.writer.buffered(),
    );
    try std.testing.expectEqual(@as(usize, 1), report.timed.items.len);
    try std.testing.expectEqualStrings("clone", report.timed.items[0].step);
}

test "in events mode every line is one JSON object: a step's start with its label, values and watch, its end with seconds, and a note inside it names the step" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var captured: Captured = .{};
    var report = captured.report(arena, .events);

    report.beginWatching(.download, "downloading {s}", .{"Acme.app.tar.gz"}, .{ .asset = "Acme.app.tar.gz" }, .{ .path = "/c/Acme.app.tar.gz", .total_bytes = 2048 });
    report.note(.build, "slot {d}: synced", .{1}, .{});
    report.end();
    report.note(.leftover_deleted, "deleted", .{}, .{ .simulator = "Acme live old" });
    report.failure("build_failed", "the build failed");

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, captured.writer.buffered(), "\n"), '\n');
    var parsed: std.ArrayList(std.json.Value) = .empty;
    while (lines.next()) |text| {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch {
            std.debug.print("a line on stderr is not JSON, so a caller reading events stops at it: {s}\n", .{text});
            return error.TestUnexpectedResult;
        };
        try parsed.append(arena, value);
    }
    try std.testing.expectEqual(@as(usize, 5), parsed.items.len);
    const start = parsed.items[0].object;
    try std.testing.expectEqualStrings("start", start.get("event").?.string);
    try std.testing.expectEqualStrings("download", start.get("step").?.string);
    try std.testing.expectEqualStrings("downloading Acme.app.tar.gz", start.get("label").?.string);
    try std.testing.expectEqualStrings("Acme.app.tar.gz", start.get("values").?.object.get("asset").?.string);
    try std.testing.expectEqual(@as(i64, 2048), start.get("watch").?.object.get("total_bytes").?.integer);
    try std.testing.expectEqualStrings("download", parsed.items[1].object.get("step").?.string);
    const done = parsed.items[2].object;
    try std.testing.expectEqualStrings("done", done.get("event").?.string);
    try std.testing.expect(done.get("seconds").? == .float or done.get("seconds").? == .integer);
    const outside = parsed.items[3].object;
    try std.testing.expect(outside.get("step").? == .null);
    try std.testing.expectEqualStrings("leftover_deleted", outside.get("note").?.string);
    try std.testing.expectEqualStrings("Acme live old", outside.get("values").?.object.get("simulator").?.string);
    const failure = parsed.items[4].object;
    try std.testing.expectEqualStrings("error", failure.get("event").?.string);
    try std.testing.expectEqualStrings("build_failed", failure.get("code").?.string);
}

test "a step that ends while a run fails ends as failed, and one after the run recovered ends as done" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var captured: Captured = .{};
    var report = captured.report(arena_state.allocator(), .events);

    report.begin(.clone, "cloning", .{}, .{});
    report.begin(.template, "making the template", .{}, .{});
    report.failed();
    report.end();
    report.end();
    report.recovered();
    report.begin(.boot, "booting", .{}, .{});
    report.end();
    const text = captured.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "{\"event\":\"failed\",\"step\":\"template\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "{\"event\":\"failed\",\"step\":\"clone\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "{\"event\":\"done\",\"step\":\"boot\"") != null);
}
