const std = @import("std");
const Io = std.Io;

pub const Mapper = struct {
    gpa: std.mem.Allocator,
    io: Io,
    spellings: []const []const u8,
    worktree: []const u8,
    exists: std.StringHashMapUnmanaged(bool) = .empty,
    probe: *const fn (Io, []const u8) bool = probeDisk,

    pub fn init(gpa: std.mem.Allocator, io: Io, src: []const u8, worktree: []const u8) !Mapper {
        var spellings: std.ArrayList([]const u8) = .empty;
        try spellings.append(gpa, src);
        if (std.mem.startsWith(u8, src, "/private/")) {
            try spellings.append(gpa, src["/private".len..]);
        } else if (std.mem.startsWith(u8, src, "/tmp/") or std.mem.startsWith(u8, src, "/var/")) {
            try spellings.append(gpa, try std.fmt.allocPrint(gpa, "/private{s}", .{src}));
        }
        return .{ .gpa = gpa, .io = io, .spellings = spellings.items, .worktree = worktree };
    }

    fn found(self: *Mapper, rel: []const u8) bool {
        if (rel.len == 0) return true;
        if (skipped(rel)) return false;
        const path = std.fs.path.join(self.gpa, &.{ self.worktree, rel }) catch return false;
        if (self.exists.get(path)) |known| return known;
        const yes = self.probe(self.io, path);
        self.exists.put(self.gpa, path, yes) catch {};
        return yes;
    }

    pub fn line(self: *Mapper, text: []const u8) []const u8 {
        var any = false;
        for (self.spellings) |s| if (std.mem.indexOf(u8, text, s) != null) {
            any = true;
            break;
        };
        if (!any) return text;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        outer: while (i < text.len) {
            for (self.spellings) |s| {
                if (!std.mem.startsWith(u8, text[i..], s)) continue;
                if (i > 0 and isPathChar(text[i - 1])) continue;
                const after = i + s.len;
                if (after < text.len and text[after] != '/' and isPathChar(text[after])) continue;
                var end = after;
                if (after < text.len and text[after] == '/') {
                    end = after + 1;
                    while (end < text.len and !isStop(text[end])) end += 1;
                }
                const rel = std.mem.trim(u8, text[after..end], "/");
                if (self.found(rel)) {
                    out.appendSlice(self.gpa, self.worktree) catch return text;
                    out.appendSlice(self.gpa, text[after..end]) catch return text;
                } else {
                    out.appendSlice(self.gpa, text[i..end]) catch return text;
                }
                i = end;
                continue :outer;
            }
            out.append(self.gpa, text[i]) catch return text;
            i += 1;
        }
        return out.items;
    }
};

fn skipped(rel: []const u8) bool {
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".build") or std.mem.eql(u8, part, "DerivedData")) return true;
    }
    return false;
}

fn isPathChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-' or c == '/';
}

fn isStop(c: u8) bool {
    return c < 0x20 or c == ':' or c == '\'' or c == '"' or c == ' ' or c == '\t' or
        c == ')' or c == ']' or c == '>' or c == ',' or c == ';';
}

fn probeDisk(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn fakeProbe(_: Io, path: []const u8) bool {
    return std.mem.endsWith(u8, path, "App/A.swift") or std.mem.endsWith(u8, path, "/App");
}

test "a compiler error in the slot names the worktree's file, and a file only the slot has keeps the slot's path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var m = try Mapper.init(arena, std.testing.io, "/s/App-1/1/src", "/w/ab-1");
    m.probe = fakeProbe;

    try std.testing.expectEqualStrings(
        "/w/ab-1/App/A.swift:3:5: error: cannot find 'x' in scope",
        m.line("/s/App-1/1/src/App/A.swift:3:5: error: cannot find 'x' in scope"),
    );
    try std.testing.expectEqualStrings(
        "note: /s/App-1/1/src/Gen/Out.swift:1:1",
        m.line("note: /s/App-1/1/src/Gen/Out.swift:1:1"),
    );
    try std.testing.expectEqualStrings("cd /w/ab-1", m.line("cd /s/App-1/1/src"));
    try std.testing.expectEqualStrings("(in /w/ab-1/App)", m.line("(in /s/App-1/1/src/App)"));
    try std.testing.expectEqualStrings("plain line", m.line("plain line"));
}

test "build output under .build or DerivedData keeps the slot's path, never a stale copy in the worktree" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var m = try Mapper.init(arena, std.testing.io, "/s/1/src", "/w/ab-1");
    m.probe = struct {
        fn always(_: Io, _: []const u8) bool {
            return true;
        }
    }.always;
    const line = "/s/1/src/Kit/.build/debug/Tool";
    if (!std.mem.eql(u8, m.line(line), line)) {
        std.debug.print("a binary built in the slot was reported at the worktree's path, where an old build may still sit\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "a slot under /tmp is found in output whichever spelling the tool printed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var m = try Mapper.init(arena, std.testing.io, "/tmp/s/1/src", "/w/ab-1");
    m.probe = fakeProbe;
    try std.testing.expectEqualStrings("/w/ab-1/App/A.swift:1", m.line("/private/tmp/s/1/src/App/A.swift:1"));
    try std.testing.expectEqualStrings("/w/ab-1/App/A.swift:1", m.line("/tmp/s/1/src/App/A.swift:1"));
    try std.testing.expectEqualStrings("/tmp/s/1/srcX", m.line("/tmp/s/1/srcX"));
}
