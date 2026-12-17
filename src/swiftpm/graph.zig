const std = @import("std");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const Package = manifest.Package;
const Target = manifest.Target;

pub const Loader = struct {
    context: *anyopaque,
    load: *const fn (context: *anyopaque, dir: []const u8) anyerror!*const Package,

    fn of(self: Loader, dir: []const u8) anyerror!*const Package {
        return self.load(self.context, dir);
    }
};

pub const Node = struct {
    package: *const Package,
    target: *const Target,
};

pub const Closure = struct {
    nodes: []const Node,
    packages: []const *const Package,
};

const Walk = struct {
    gpa: Allocator,
    loader: Loader,
    nodes: std.ArrayList(Node) = .empty,
    packages: std.ArrayList(*const Package) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    fn visit(self: *Walk, package: *const Package, target: *const Target) anyerror!void {
        const key = try std.fmt.allocPrint(self.gpa, "{s}\x00{s}", .{ package.dir, target.name });
        if (self.seen.contains(key)) return;
        try self.seen.put(self.gpa, key, {});
        try self.nodes.append(self.gpa, .{ .package = package, .target = target });
        for (self.packages.items) |p| {
            if (p == package) break;
        } else try self.packages.append(self.gpa, package);
        for (target.deps) |dep| switch (dep) {
            .target => |name| if (package.target(name)) |t| try self.visit(package, t),
            .by_name => |name| {
                if (package.target(name)) |t| {
                    try self.visit(package, t);
                    continue;
                }
                for (package.locals) |l| {
                    const other = try self.loader.of(l.path);
                    if (other.product(name)) |product| try self.visitProduct(other, product);
                }
            },
            .product => |wanted| {
                const other = try self.local(package, wanted.package) orelse continue;
                if (other.product(wanted.name)) |product| try self.visitProduct(other, product);
            },
        };
    }

    fn visitProduct(self: *Walk, package: *const Package, product: *const manifest.Product) anyerror!void {
        for (product.targets) |name| if (package.target(name)) |t| try self.visit(package, t);
    }

    fn local(self: *Walk, package: *const Package, name: []const u8) anyerror!?*const Package {
        for (package.locals) |l| {
            if (std.ascii.eqlIgnoreCase(l.identity, name)) return try self.loader.of(l.path);
        }
        for (package.locals) |l| {
            const other = try self.loader.of(l.path);
            if (std.mem.eql(u8, other.name, name)) return other;
        }
        return null;
    }
};

pub fn closure(gpa: Allocator, loader: Loader, package: *const Package, target: *const Target) anyerror!Closure {
    var walk: Walk = .{ .gpa = gpa, .loader = loader };
    try walk.visit(package, target);
    return .{ .nodes = walk.nodes.items, .packages = walk.packages.items };
}

pub const Table = struct {
    gpa: Allocator,
    packages: std.ArrayList(Package) = .empty,

    pub fn loader(self: *Table) Loader {
        return .{ .context = self, .load = find };
    }

    fn find(context: *anyopaque, dir: []const u8) anyerror!*const Package {
        const self: *Table = @ptrCast(@alignCast(context));
        for (self.packages.items) |*p| if (std.mem.eql(u8, p.dir, dir)) return p;
        return error.UnknownPackage;
    }
};

const kit_fixture =
    \\{"name":"Kit","dependencies":[],
    \\ "products":[{"name":"Kit","targets":["Kit","KitSupport"]},{"name":"Extra","targets":["Extra"]}],
    \\ "targets":[
    \\  {"name":"Kit","type":"regular","dependencies":[]},
    \\  {"name":"KitSupport","type":"regular","dependencies":[]},
    \\  {"name":"Extra","type":"regular","dependencies":[]},
    \\  {"name":"KitTests","type":"test","dependencies":["Kit"]}]}
;

fn names(gpa: Allocator, c: Closure) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (c.nodes) |n| try out.print(gpa, "{s}/{s} ", .{ n.package.name, n.target.name });
    return out.items;
}

test "a test target's closure follows its targets, the plugins they use and the products of local packages, and stops at a remote package" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var table: Table = .{ .gpa = arena };
    try table.packages.append(arena, try manifest.parse(arena, "/Users/me/src/app/Acme", manifest.acme_fixture));
    try table.packages.append(arena, try manifest.parse(arena, "/Users/me/src/app/Kit", kit_fixture));
    const acme = &table.packages.items[0];

    const app = try closure(arena, table.loader(), acme, acme.target("AppTests").?);
    const listed = try names(arena, app);
    const wanted = "Acme/AppTests Acme/App Acme/Core Kit/Kit Kit/KitSupport Acme/Gen Acme/GenTool ";
    if (!std.mem.eql(u8, listed, wanted)) {
        std.debug.print("AppTests' closure was {s}\nwanted {s}\na target left out is a change that does not rerun the tests that depend on it\n", .{ listed, wanted });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 2), app.packages.len);

    const core = try closure(arena, table.loader(), acme, acme.target("CoreTests").?);
    if (!std.mem.eql(u8, try names(arena, core), "Acme/CoreTests Acme/Core ")) {
        std.debug.print("CoreTests reached {s}: a change to App or Kit would rerun tests that never touch them\n", .{try names(arena, core)});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 1), core.packages.len);
}
