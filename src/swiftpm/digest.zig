const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const manifest = @import("manifest.zig");
const graph = @import("graph.zig");

pub const Hex = [Sha256.digest_length * 2]u8;

pub const Digester = struct {
    gpa: Allocator,
    io: Io,
    top: []const u8,
    files: []const []const u8,
    known: std.StringHashMapUnmanaged([Sha256.digest_length]u8) = .empty,

    pub fn init(gpa: Allocator, io: Io, top: []const u8, files: []const []const u8) Allocator.Error!Digester {
        var kept: std.ArrayList([]const u8) = .empty;
        for (files) |f| if (f.len > 0 and !std.mem.endsWith(u8, f, "/")) try kept.append(gpa, f);
        std.mem.sort([]const u8, kept.items, {}, lessThan);
        return .{ .gpa = gpa, .io = io, .top = std.mem.trimEnd(u8, top, "/"), .files = kept.items };
    }

    pub fn relative(self: *const Digester, dir: []const u8) ?[]const u8 {
        const clean = std.mem.trimEnd(u8, dir, "/");
        if (std.mem.eql(u8, clean, self.top)) return "";
        if (clean.len > self.top.len and std.mem.startsWith(u8, clean, self.top) and clean[self.top.len] == '/') return clean[self.top.len + 1 ..];
        return null;
    }

    pub fn of(self: *Digester, c: graph.Closure, root: *const manifest.Package, target: []const u8, salt: []const u8) !Hex {
        var picked: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (c.nodes) |node| {
            const base = self.relative(node.package.dir) orelse node.package.dir;
            for (node.target.roots) |r| {
                const prefix = try join(self.gpa, base, r);
                for (self.files) |f| if (inside(f, prefix)) try picked.put(self.gpa, f, {});
            }
        }
        for (c.packages) |p| {
            const base = self.relative(p.dir) orelse p.dir;
            for (self.files) |f| if (isManifest(f, base)) try picked.put(self.gpa, f, {});
        }
        const chosen = picked.keys();
        std.mem.sort([]const u8, chosen, {}, lessThan);

        var h: Sha256 = .init(.{});
        h.update("pfxrun test 1\n");
        h.update(salt);
        h.update("\x00");
        h.update(self.relative(root.dir) orelse root.dir);
        h.update("\x00");
        h.update(target);
        h.update("\x00");
        for (chosen) |f| {
            h.update(f);
            h.update("\x00");
            h.update(&try self.file(f));
        }
        h.update("Package.resolved\x00");
        h.update(&try self.digestAt(try std.fs.path.join(self.gpa, &.{ root.dir, "Package.resolved" })));
        var digest: [Sha256.digest_length]u8 = undefined;
        h.final(&digest);
        return std.fmt.bytesToHex(digest, .lower);
    }

    fn file(self: *Digester, rel: []const u8) ![Sha256.digest_length]u8 {
        if (self.known.get(rel)) |d| return d;
        const d = try self.digestAt(try std.fs.path.join(self.gpa, &.{ self.top, rel }));
        try self.known.put(self.gpa, rel, d);
        return d;
    }

    fn digestAt(self: *Digester, path: []const u8) ![Sha256.digest_length]u8 {
        var digest: [Sha256.digest_length]u8 = undefined;
        const body = Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(1 << 30)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                Sha256.hash("\x00absent", &digest, .{});
                return digest;
            },
        };
        defer self.gpa.free(body);
        Sha256.hash(body, &digest, .{});
        return digest;
    }
};

fn join(gpa: Allocator, base: []const u8, sub: []const u8) Allocator.Error![]const u8 {
    if (base.len == 0) return sub;
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ base, sub });
}

fn inside(file: []const u8, prefix: []const u8) bool {
    return file.len > prefix.len and std.mem.startsWith(u8, file, prefix) and file[prefix.len] == '/';
}

fn isManifest(file: []const u8, base: []const u8) bool {
    const name = if (base.len == 0) file else if (inside(file, base)) file[base.len + 1 ..] else return false;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
    return std.mem.startsWith(u8, name, "Package") and std.mem.endsWith(u8, name, ".swift");
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const kit_json =
    \\{"name":"Kit","dependencies":[],"products":[{"name":"Kit","targets":["Kit"]}],
    \\ "targets":[{"name":"Kit","type":"regular","dependencies":[]}]}
;

const Tree = struct {
    arena: Allocator,
    io: Io,
    root: []const u8,
    table: graph.Table,

    fn init(arena: Allocator, io: Io, root: []const u8) !Tree {
        var t: Tree = .{ .arena = arena, .io = io, .root = root, .table = .{ .gpa = arena } };
        for ([_][2][]const u8{
            .{ "Acme/Package.swift", "// Acme\n" },
            .{ "Acme/Package.resolved", "{}\n" },
            .{ "Acme/Sources/Core/Core.swift", "struct Core {}\n" },
            .{ "Acme/Sources/App/App.swift", "struct App {}\n" },
            .{ "Acme/Plugins/Gen/Gen.swift", "// plugin\n" },
            .{ "Acme/Tools/GenTool/main.swift", "// tool\n" },
            .{ "Acme/Tests/AppTests/AppTests.swift", "// app tests\n" },
            .{ "Acme/Tests/CoreTests/CoreTests.swift", "// core tests\n" },
            .{ "Kit/Package.swift", "// Kit\n" },
            .{ "Kit/Sources/Kit/Kit.swift", "struct Kit {}\n" },
        }) |entry| try t.write(entry[0], entry[1]);
        const acme = try std.mem.replaceOwned(u8, arena, manifest.acme_fixture, "/Users/me/src/app", root);
        try t.table.packages.append(arena, try manifest.parse(arena, try t.path("Acme"), acme));
        try t.table.packages.append(arena, try manifest.parse(arena, try t.path("Kit"), kit_json));
        return t;
    }

    fn path(self: *Tree, rel: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena, &.{ self.root, rel });
    }

    fn write(self: *Tree, rel: []const u8, data: []const u8) !void {
        const full = try self.path(rel);
        try Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(full).?);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = full, .data = data });
    }

    fn listed(self: *Tree) ![]const []const u8 {
        var dir = try Io.Dir.cwd().openDir(self.io, self.root, .{ .iterate = true });
        defer dir.close(self.io);
        var walker = try dir.walk(self.arena);
        defer walker.deinit();
        var out: std.ArrayList([]const u8) = .empty;
        while (try walker.next(self.io)) |entry| {
            if (entry.kind == .file) try out.append(self.arena, try self.arena.dupe(u8, entry.path));
        }
        return out.items;
    }

    fn digest(self: *Tree, target: []const u8, salt: []const u8) !Hex {
        var d = try Digester.init(self.arena, self.io, self.root, try self.listed());
        const acme = &self.table.packages.items[0];
        const c = try graph.closure(self.arena, self.table.loader(), acme, acme.target(target).?);
        return d.of(c, acme, target, salt);
    }
};

test "a test target's digest is the same in two worktrees with the same files, and moves only with the files its closure holds" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var one = try Tree.init(arena, io, try std.fs.path.join(arena, &.{ base, "one" }));
    var two = try Tree.init(arena, io, try std.fs.path.join(arena, &.{ base, "elsewhere", "two" }));
    const app = try one.digest("AppTests", "swift 6");
    const core = try one.digest("CoreTests", "swift 6");
    if (!std.mem.eql(u8, &app, &try two.digest("AppTests", "swift 6"))) {
        std.debug.print("the same files in a worktree at another path gave another digest, so a test that passed in one worktree runs again in every other\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(!std.mem.eql(u8, &app, &core));
    try std.testing.expect(!std.mem.eql(u8, &app, &try two.digest("AppTests", "swift 6.1")));

    try two.write("Kit/Sources/Kit/Kit.swift", "struct Kit { let x = 1 }\n");
    if (std.mem.eql(u8, &app, &try two.digest("AppTests", "swift 6"))) {
        std.debug.print("a change in the local package Kit left AppTests' digest alone, so its tests would be skipped though App uses Kit\n", .{});
        return error.TestUnexpectedResult;
    }
    if (!std.mem.eql(u8, &core, &try two.digest("CoreTests", "swift 6"))) {
        std.debug.print("a change in Kit moved CoreTests' digest, though CoreTests never reaches Kit: unrelated tests would rerun\n", .{});
        return error.TestUnexpectedResult;
    }

    try two.write("Acme/Plugins/Gen/Gen.swift", "// plugin, changed\n");
    try std.testing.expect(!std.mem.eql(u8, &app, &try two.digest("AppTests", "swift 6")));

    try one.write("Acme/Sources/Core/New.swift", "struct New {}\n");
    try std.testing.expect(!std.mem.eql(u8, &core, &try one.digest("CoreTests", "swift 6")));

    const before = try two.digest("CoreTests", "swift 6");
    try two.write("Acme/Package.resolved", "{\"pins\":[]}\n");
    try std.testing.expect(!std.mem.eql(u8, &before, &try two.digest("CoreTests", "swift 6")));
    const resolved = try two.digest("CoreTests", "swift 6");
    try two.write("Acme/Package.swift", "// Acme, with a new setting\n");
    try std.testing.expect(!std.mem.eql(u8, &resolved, &try two.digest("CoreTests", "swift 6")));
}
