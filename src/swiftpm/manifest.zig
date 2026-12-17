const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Error = error{Unreadable} || Allocator.Error;

pub const Kind = enum { regular, executable, macro, system, binary, plugin, @"test", other };

pub const Dep = union(enum) {
    target: []const u8,
    by_name: []const u8,
    product: Wanted,

    pub const Wanted = struct { name: []const u8, package: []const u8 };
};

pub const Target = struct {
    name: []const u8,
    kind: Kind,
    roots: []const []const u8,
    deps: []const Dep,
};

pub const Product = struct {
    name: []const u8,
    targets: []const []const u8,
};

pub const Local = struct {
    identity: []const u8,
    path: []const u8,
};

pub const Package = struct {
    name: []const u8,
    dir: []const u8,
    locals: []const Local,
    products: []const Product,
    targets: []const Target,

    pub fn target(self: *const Package, name: []const u8) ?*const Target {
        for (self.targets) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }

    pub fn product(self: *const Package, name: []const u8) ?*const Product {
        for (self.products) |*p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }

    pub fn tests(self: *const Package, gpa: Allocator) Allocator.Error![]const *const Target {
        var out: std.ArrayList(*const Target) = .empty;
        for (self.targets) |*t| if (t.kind == .@"test") try out.append(gpa, t);
        return out.items;
    }
};

const source_folders = [_][]const u8{ "Sources", "Source", "src", "srcs" };

pub fn parse(gpa: Allocator, dir: []const u8, text: []const u8) Error!Package {
    const root = std.json.parseFromSliceLeaky(Value, gpa, text, .{}) catch return error.Unreadable;
    const top = object(root) orelse return error.Unreadable;
    const name = string(top.get("name")) orelse return error.Unreadable;

    var locals: std.ArrayList(Local) = .empty;
    for (array(top.get("dependencies"))) |dep| {
        const entry = object(dep) orelse continue;
        for (array(entry.get("fileSystem"))) |fs| {
            const local = object(fs) orelse continue;
            const identity = string(local.get("identity")) orelse continue;
            const path = string(local.get("path")) orelse continue;
            try locals.append(gpa, .{ .identity = identity, .path = path });
        }
    }

    var products: std.ArrayList(Product) = .empty;
    for (array(top.get("products"))) |raw| {
        const p = object(raw) orelse continue;
        var targets: std.ArrayList([]const u8) = .empty;
        for (array(p.get("targets"))) |t| if (string(t)) |s| try targets.append(gpa, s);
        try products.append(gpa, .{ .name = string(p.get("name")) orelse continue, .targets = targets.items });
    }

    var targets: std.ArrayList(Target) = .empty;
    for (array(top.get("targets"))) |raw| {
        const t = object(raw) orelse return error.Unreadable;
        const target_name = string(t.get("name")) orelse return error.Unreadable;
        const kind = std.meta.stringToEnum(Kind, string(t.get("type")) orelse "other") orelse .other;
        var deps: std.ArrayList(Dep) = .empty;
        for (array(t.get("dependencies"))) |d| if (try dependency(d)) |dep| try deps.append(gpa, dep);
        for (array(t.get("pluginUsages"))) |d| if (try dependency(d)) |dep| try deps.append(gpa, dep);
        try targets.append(gpa, .{
            .name = target_name,
            .kind = kind,
            .roots = try roots(gpa, kind, target_name, string(t.get("path"))),
            .deps = deps.items,
        });
    }

    return .{ .name = name, .dir = dir, .locals = locals.items, .products = products.items, .targets = targets.items };
}

fn roots(gpa: Allocator, kind: Kind, name: []const u8, path: ?[]const u8) Allocator.Error![]const []const u8 {
    if (path) |custom| {
        const out = try gpa.alloc([]const u8, 1);
        out[0] = std.mem.trimEnd(u8, custom, "/");
        return out;
    }
    const parents: []const []const u8 = switch (kind) {
        .@"test" => &.{"Tests"},
        .plugin => &.{"Plugins"},
        else => &source_folders,
    };
    const out = try gpa.alloc([]const u8, parents.len);
    for (parents, out) |parent, *slot| slot.* = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ parent, name });
    return out;
}

fn dependency(raw: Value) Allocator.Error!?Dep {
    const d = object(raw) orelse return null;
    if (array(d.get("target")).len > 0) return .{ .target = string(array(d.get("target"))[0]) orelse return null };
    if (array(d.get("byName")).len > 0) return .{ .by_name = string(array(d.get("byName"))[0]) orelse return null };
    const product = array(d.get("product"));
    if (product.len >= 2) {
        const name = string(product[0]) orelse return null;
        return .{ .product = .{ .name = name, .package = string(product[1]) orelse return null } };
    }
    const plugin = array(d.get("plugin"));
    if (plugin.len >= 1) {
        const name = string(plugin[0]) orelse return null;
        if (plugin.len >= 2) if (string(plugin[1])) |package| return .{ .product = .{ .name = name, .package = package } };
        return .{ .by_name = name };
    }
    return null;
}

fn object(v: ?Value) ?std.json.ObjectMap {
    const value = v orelse return null;
    return switch (value) {
        .object => |o| o,
        else => null,
    };
}

fn array(v: ?Value) []const Value {
    const value = v orelse return &.{};
    return switch (value) {
        .array => |a| a.items,
        else => &.{},
    };
}

fn string(v: ?Value) ?[]const u8 {
    const value = v orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

pub const acme_fixture =
    \\{"name":"Acme","dependencies":[
    \\  {"fileSystem":[{"identity":"kit","path":"/Users/me/src/app/Kit","productFilter":null}]},
    \\  {"sourceControl":[{"identity":"swift-algorithms","location":{"remote":[{"urlString":"https://example.com/swift-algorithms"}]}}]}],
    \\ "products":[{"name":"App","targets":["App"],"type":{"library":["automatic"]}}],
    \\ "targets":[
    \\  {"name":"Core","type":"regular","path":null,"dependencies":[]},
    \\  {"name":"App","type":"regular","path":null,"dependencies":[{"byName":["Core",null]},{"product":["Kit","Kit",null,null]},{"product":["Algorithms","swift-algorithms",null,null]}],"pluginUsages":[{"plugin":["Gen",null]}]},
    \\  {"name":"GenTool","type":"executable","path":"Tools/GenTool/","dependencies":[]},
    \\  {"name":"Gen","type":"plugin","path":null,"dependencies":[{"byName":["GenTool",null]}]},
    \\  {"name":"AppTests","type":"test","path":null,"dependencies":[{"target":["App",null]}]},
    \\  {"name":"CoreTests","type":"test","path":null,"dependencies":[{"byName":["Core",null]}]}]}
;

test "a dumped manifest gives each target its folder and every kind of dependency, and local packages their paths" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const p = try parse(arena, "/Users/me/src/app/Acme", acme_fixture);
    try std.testing.expectEqualStrings("Acme", p.name);
    try std.testing.expectEqual(@as(usize, 1), p.locals.len);
    try std.testing.expectEqualStrings("kit", p.locals[0].identity);
    try std.testing.expectEqualStrings("/Users/me/src/app/Kit", p.locals[0].path);
    try std.testing.expectEqualStrings("App", p.product("App").?.targets[0]);

    const app = p.target("App").?;
    try std.testing.expectEqual(Kind.regular, app.kind);
    try std.testing.expectEqualStrings("Sources/App", app.roots[0]);
    try std.testing.expectEqual(@as(usize, 4), app.deps.len);
    try std.testing.expectEqualStrings("Core", app.deps[0].by_name);
    try std.testing.expectEqualStrings("Kit", app.deps[1].product.package);
    try std.testing.expectEqualStrings("swift-algorithms", app.deps[2].product.package);
    if (app.deps[3] != .by_name or !std.mem.eql(u8, app.deps[3].by_name, "Gen")) {
        std.debug.print("the build plugin App uses was not read as a dependency, so a change to the plugin would not rerun App's tests\n", .{});
        return error.TestUnexpectedResult;
    }

    try std.testing.expectEqualStrings("Tools/GenTool", p.target("GenTool").?.roots[0]);
    try std.testing.expectEqualStrings("Plugins/Gen", p.target("Gen").?.roots[0]);
    try std.testing.expectEqualStrings("Tests/AppTests", p.target("AppTests").?.roots[0]);
    try std.testing.expectEqualStrings("App", p.target("AppTests").?.deps[0].target);

    const tests = try p.tests(arena);
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expectEqualStrings("AppTests", tests[0].name);

    try std.testing.expectError(error.Unreadable, parse(arena, "/x", "swift: error: manifest parse error"));
}
