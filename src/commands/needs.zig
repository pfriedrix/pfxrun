const std = @import("std");
const Io = std.Io;
const app_mod = @import("../app.zig");
const git = @import("../git.zig");
const refusal = @import("../refusal.zig");
const ui = @import("../ui.zig");
const capabilities = @import("../sim/capabilities.zig");
const needs_mod = @import("../sim/needs.zig");

pub const Action = enum { show, set, add, remove, clear };

pub const Opts = struct {
    action: Action = .show,
    words: []const []const u8 = &.{},
    checkout: ?[]const u8 = null,
    json: bool = false,
};

pub const Result = struct {
    worktree: []const u8,
    file: []const u8,
    needs: []const []const u8,
    capabilities: []const capabilities.Capability,
};

pub fn run(base: app_mod.App, opts: Opts) !void {
    var app = base;
    app.ui.divert = opts.json;
    const mode: refusal.Mode = if (opts.json) .json else .human;

    const from = opts.checkout orelse ".";
    const root = git.toplevel(app.gpa, app.io, from, app.environ) orelse
        return refusal.refuse(app, mode, "not_a_repository", "{s} is not inside a git checkout: run `pfxrun needs` in the worktree, or name it with --checkout.", .{from}, null);
    const file = try needs_mod.path(app.gpa, root);

    var wrong: std.ArrayList([]const u8) = .empty;
    for (opts.words) |word| {
        if (!capabilities.known(word)) try wrong.append(app.gpa, word);
    }
    if (wrong.items.len > 0) {
        return refuseUnknown(app, mode, "{s} {s} not a capability or a service name (a service name has a dot: com.apple.apsd). The capabilities:", .{
            try std.mem.join(app.gpa, ", ", wrong.items),
            if (wrong.items.len == 1) "is" else "are",
        });
    }

    const listed: []const []const u8 = switch (opts.action) {
        .set, .clear => &.{},
        .show, .add, .remove => try current(app, mode, file, root),
    };
    const next: []const []const u8 = switch (opts.action) {
        .show => listed,
        .clear => &.{},
        .set => try merged(app.gpa, &.{}, opts.words),
        .add => try merged(app.gpa, listed, opts.words),
        .remove => try capabilities.without(app.gpa, listed, opts.words),
    };
    if (opts.action != .show) {
        needs_mod.write(app.gpa, app.io, root, next) catch |err|
            return refusal.refuse(app, mode, "needs_unwritable", "{s} cannot be written: {s}.", .{ file, @errorName(err) }, null);
    }

    const result: Result = .{ .worktree = root, .file = file, .needs = next, .capabilities = &capabilities.table };
    if (opts.action == .remove) {
        for (opts.words) |word| {
            if (!contains(listed, word)) app.ui.warn("{s} was not among this worktree's needs.", .{word});
        }
    }
    if (opts.json) {
        const body = try std.json.Stringify.valueAlloc(app.gpa, result, .{ .whitespace = .indent_2 });
        app.ui.payload("{s}\n", .{body});
        app.ui.flush();
        return;
    }
    say(app, opts.action, result);
}

fn current(app: app_mod.App, mode: refusal.Mode, file: []const u8, root: []const u8) ![]const []const u8 {
    const read = needs_mod.read(app.gpa, app.io, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => return refusal.refuse(app, mode, "needs_invalid", "{s} cannot be read.", .{file}, null),
    };
    return switch (read) {
        .listed => |words| words,
        .unknown => |words| refuseUnknown(app, mode, "{s} names {s}, which {s} not a capability or a service name: replace the list with `pfxrun needs set <capability>...` or empty it with `pfxrun needs clear`. The capabilities:", .{
            file,
            try std.mem.join(app.gpa, ", ", words),
            if (words.len == 1) "is" else "are",
        }),
    };
}

fn refuseUnknown(app: app_mod.App, mode: refusal.Mode, comptime fmt: []const u8, args: anytype) error{ Failed, OutOfMemory } {
    const options = try app.gpa.alloc(refusal.Option, capabilities.table.len);
    for (capabilities.table, options) |capability, *option| option.* = .{ .value = capability.name, .label = capability.about };
    return refusal.refuse(app, mode, "needs_invalid", fmt, args, .{ .flag = null, .options = options });
}

fn merged(gpa: std.mem.Allocator, first: []const []const u8, then: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const []const u8{ first, then }) |list| {
        for (list) |word| {
            if (!contains(out.items, word)) try out.append(gpa, word);
        }
    }
    return out.items;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, item)) return true;
    }
    return false;
}

fn say(app: app_mod.App, action: Action, result: Result) void {
    const joined = std.mem.join(app.gpa, ", ", result.needs) catch "";
    switch (action) {
        .show => {
            if (result.needs.len == 0) {
                app.ui.info("{s} needs nothing back: `pfxrun sim --build` from it runs its simulator with the project's base.", .{result.worktree});
            } else {
                app.ui.info("{s} needs back: {s}", .{ result.worktree, joined });
            }
            app.ui.info("", .{});
            app.ui.info("Capabilities — `pfxrun needs add <name>` turns one back on for this worktree's simulator:", .{});
            var width: usize = 0;
            for (result.capabilities) |capability| width = @max(width, capability.name.len);
            for (result.capabilities) |capability| {
                const mark: []const u8 = if (contains(result.needs, capability.name)) "*" else " ";
                app.ui.info(" {s} {f}  {s}", .{ mark, ui.pad(capability.name, width), capability.about });
            }
            app.ui.hint("A service by its own name (com.apple.…) works too. Only `pfxrun sim --build` reads the needs: its simulator belongs to this worktree's branch.", .{});
        },
        else => {
            if (result.needs.len == 0) {
                app.ui.success("{s} needs nothing back: the next `pfxrun sim --build` from it runs its simulator with the project's base.", .{result.worktree});
            } else {
                app.ui.success("{s} needs back: {s}. The next `pfxrun sim --build` from it turns them on.", .{ result.worktree, joined });
            }
            app.ui.hint("A simulator the branch already has reboots once to take the change; a new one starts with it.", .{});
        },
    }
}

const Bench = struct {
    arena: std.mem.Allocator,
    io: Io,
    base: []const u8,
    environ: std.process.Environ.Map,
    out_buf: [16 * 1024]u8 = undefined,
    err_buf: [4 * 1024]u8 = undefined,
    out: Io.Writer = undefined,
    err: Io.Writer = undefined,

    fn init(self: *Bench, arena: std.mem.Allocator, io: Io, base: []const u8) !void {
        self.* = .{ .arena = arena, .io = io, .base = base, .environ = .init(arena) };
        try self.environ.put("PATH", "/usr/bin:/bin");
        try self.environ.put("HOME", try self.path("home"));
        try self.environ.put("PFXRUN_SLOTS", try self.path("slots"));
        try self.environ.put("GIT_CEILING_DIRECTORIES", base);
    }

    fn path(self: *Bench, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.base, sub });
    }

    fn app(self: *Bench) app_mod.App {
        self.out = .fixed(&self.out_buf);
        self.err = .fixed(&self.err_buf);
        return .{ .gpa = self.arena, .io = self.io, .environ = &self.environ, .ui = .{ .io = self.io, .out = &self.out, .err = &self.err } };
    }

    fn repo(self: *Bench) ![]const u8 {
        const root = try self.path("app");
        try Io.Dir.cwd().createDirPath(self.io, root);
        try @import("../slot/sync.zig").runGitForTest(self.arena, self.io, self.base, &.{ "init", "-q", "-b", "main", "app" });
        return root;
    }

    fn answered(self: *Bench, opts: Opts) ![]const []const u8 {
        var json = opts;
        json.json = true;
        try run(self.app(), json);
        const Answer = struct { worktree: []const u8, file: []const u8, needs: []const []const u8, capabilities: []const capabilities.Capability };
        const answer = try std.json.parseFromSliceLeaky(Answer, self.arena, self.out.buffered(), .{});
        if (answer.capabilities.len != capabilities.table.len) {
            std.debug.print("pfxrun needs --json left capabilities out, so an agent cannot see what it may ask for:\n{s}\n", .{self.out.buffered()});
            return error.TestUnexpectedResult;
        }
        return answer.needs;
    }
};

fn expectWords(expected: []const []const u8, actual: []const []const u8) !void {
    if (expected.len == actual.len) {
        for (expected, actual) |e, a| {
            if (!std.mem.eql(u8, e, a)) break;
        } else return;
    }
    std.debug.print("the worktree's needs are not what the commands left, so its simulator turns on other services than the task asked for\nexpected:", .{});
    for (expected) |word| std.debug.print(" {s}", .{word});
    std.debug.print("\nactual:  ", .{});
    for (actual) |word| std.debug.print(" {s}", .{word});
    std.debug.print("\n", .{});
    return error.TestUnexpectedResult;
}

test "needs are set, added to once each, removed and cleared in the worktree's file, which the next read of the worktree finds" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const root = try b.repo();

    try expectWords(&.{}, try b.answered(.{ .checkout = root }));
    try expectWords(&.{ "push", "location" }, try b.answered(.{ .action = .set, .words = &.{ "push", "location", "push" }, .checkout = root }));
    try expectWords(&.{ "push", "location", "com.apple.weatherd" }, try b.answered(.{ .action = .add, .words = &.{ "location", "com.apple.weatherd" }, .checkout = root }));
    try expectWords(&.{ "location", "com.apple.weatherd" }, try b.answered(.{ .action = .remove, .words = &.{ "push", "maps" }, .checkout = root }));
    if (std.mem.indexOf(u8, b.err.buffered(), "maps was not among") == null) {
        std.debug.print("removing a capability that was not listed said nothing, so a typo in remove goes unnoticed:\n{s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }
    try expectWords(&.{ "location", "com.apple.weatherd" }, (try needs_mod.read(arena, io, root)).listed);
    try expectWords(&.{ "location", "com.apple.weatherd" }, try b.answered(.{ .checkout = try std.fs.path.join(arena, &.{ root, needs_mod.folder }) }));

    try expectWords(&.{}, try b.answered(.{ .action = .clear, .checkout = root }));
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try needs_mod.path(arena, root), .{}));
}

test "a word that is not a capability is refused with every capability as a choice and leaves the file alone, and so is a file holding one" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: Bench = undefined;
    try b.init(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const root = try b.repo();

    try needs_mod.write(arena, io, root, &.{"push"});
    try std.testing.expectError(error.Failed, run(b.app(), .{ .action = .add, .words = &.{"pushes"}, .checkout = root, .json = true }));
    const Refusal = struct { @"error": struct { code: []const u8, message: []const u8, choices: ?refusal.Choices } };
    const refused = try std.json.parseFromSliceLeaky(Refusal, arena, b.out.buffered(), .{});
    try std.testing.expectEqualStrings("needs_invalid", refused.@"error".code);
    if (refused.@"error".choices == null or refused.@"error".choices.?.options.len != capabilities.table.len) {
        std.debug.print("a misspelt capability was refused without the list of capabilities, so the agent has to guess again:\n{s}\n", .{b.out.buffered()});
        return error.TestUnexpectedResult;
    }
    try expectWords(&.{"push"}, (try needs_mod.read(arena, io, root)).listed);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try needs_mod.path(arena, root), .data = "push\nlocaton\n" });
    try std.testing.expectError(error.Failed, run(b.app(), .{ .action = .add, .words = &.{"maps"}, .checkout = root }));
    if (std.mem.indexOf(u8, b.err.buffered(), "locaton") == null) {
        std.debug.print("a needs file with a misspelt word was added to without naming the word:\n{s}\n", .{b.err.buffered()});
        return error.TestUnexpectedResult;
    }
    try expectWords(&.{"maps"}, try b.answered(.{ .action = .set, .words = &.{"maps"}, .checkout = root }));

    try Io.Dir.cwd().createDirPath(io, try b.path("loose"));
    try std.testing.expectError(error.Failed, run(b.app(), .{ .checkout = try b.path("loose"), .json = true }));
    try std.testing.expect(std.mem.indexOf(u8, b.out.buffered(), "not_a_repository") != null);
}
