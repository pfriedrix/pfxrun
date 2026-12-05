const std = @import("std");
const Allocator = std.mem.Allocator;
const Device = @import("devices.zig").Device;

pub const template_label = "template";
pub const max_label = 16;

pub fn name(arena: Allocator, base: []const u8, branch: ?[]const u8) Allocator.Error![]const u8 {
    const b = branch orelse return base;
    return std.fmt.allocPrint(arena, "{s} {s}", .{ base, try dashed(arena, b) });
}

pub fn instanceName(arena: Allocator, base: []const u8, branch: ?[]const u8, label: []const u8) Allocator.Error![]const u8 {
    const b = branch orelse return std.fmt.allocPrint(arena, "{s}: {s}", .{ base, label });
    return std.fmt.allocPrint(arena, "{s} {s}", .{ try name(arena, base, b), label });
}

pub fn templateName(arena: Allocator, base: []const u8) Allocator.Error![]const u8 {
    return instanceName(arena, base, null, template_label);
}

pub fn validLabel(label: []const u8) bool {
    if (label.len == 0 or label.len > max_label or std.mem.eql(u8, label, template_label)) return false;
    for (label) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

pub fn dashed(arena: Allocator, branch: []const u8) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, branch);
    std.mem.replaceScalar(u8, out, '/', '-');
    return out;
}

pub const Owned = struct {
    base: []const u8,
    branch: []const u8,
    label: ?[]const u8,
};

pub fn owner(device_name: []const u8, bases: []const []const u8) ?Owned {
    for (bases) |base| {
        if (std.mem.eql(u8, device_name, base)) return null;
        if (std.mem.startsWith(u8, device_name, base) and std.mem.startsWith(u8, device_name[base.len..], ": ")) return null;
    }
    var best: ?Owned = null;
    for (bases) |base| {
        const found = branchOf(device_name, base) orelse continue;
        if (best == null or base.len > best.?.base.len) best = found;
    }
    return best;
}

fn branchOf(device_name: []const u8, base: []const u8) ?Owned {
    if (base.len == 0 or device_name.len <= base.len + 1) return null;
    if (!std.mem.startsWith(u8, device_name, base) or device_name[base.len] != ' ') return null;
    const rest = device_name[base.len + 1 ..];
    var words = std.mem.splitScalar(u8, rest, ' ');
    const branch = words.next() orelse return null;
    const label = words.next();
    if (words.next() != null or !branchLike(branch)) return null;
    if (label) |l| if (!validLabel(l)) return null;
    return .{ .base = base, .branch = branch, .label = label };
}

fn branchLike(token: []const u8) bool {
    if (token.len == 0) return false;
    return std.mem.indexOfAny(u8, token, " :~^?*[\\") == null;
}

pub fn leftovers(arena: Allocator, devices: []const Device, base: []const u8, keep: []const []const u8) Allocator.Error![]const Device {
    var out: std.ArrayList(Device) = .empty;
    for (devices) |device| {
        if (!device.shut_down) continue;
        const branch = branchSimulator(device.name, base) orelse continue;
        if (kept(branch, keep)) continue;
        try out.append(arena, device);
    }
    return out.items;
}

fn branchSimulator(device_name: []const u8, base: []const u8) ?[]const u8 {
    if (device_name.len <= base.len + 1 or !std.mem.startsWith(u8, device_name, base) or device_name[base.len] != ' ') return null;
    const end = std.mem.indexOfScalarPos(u8, device_name, base.len + 1, ' ') orelse device_name.len;
    return device_name[0..end];
}

fn kept(device_name: []const u8, keep: []const []const u8) bool {
    for (keep) |k| {
        if (std.mem.eql(u8, k, device_name)) return true;
    }
    return false;
}

const rt = "com.apple.CoreSimulator.SimRuntime.iOS-27-2";

test "the app's simulator is named after the branch with every slash turned into a dash, and without a branch keeps the app's name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("Acme live", try name(arena, "Acme live", null));
    try std.testing.expectEqualStrings("Acme live feature-login-x", try name(arena, "Acme live", "feature/login-x"));
    try std.testing.expectEqualStrings("Other live fix-a-b-c", try name(arena, "Other live", "fix/a/b/c"));
}

test "a second simulator of a branch is the branch's name with its label after a space, and without a branch the app's name with a colon before the label, which no branch gives" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("Acme live feature-login-x B", try instanceName(arena, "Acme live", "feature/login-x", "B"));
    try std.testing.expectEqualStrings("Other live fix-a-b user2", try instanceName(arena, "Other live", "fix/a/b", "user2"));
    const plain = try instanceName(arena, "Acme live", null, "B");
    try std.testing.expectEqualStrings("Acme live: B", plain);
    for ([_][]const u8{ "B", ":", "main" }) |branch| {
        try std.testing.expect(!std.mem.eql(u8, plain, try name(arena, "Acme live", branch)));
    }
    try std.testing.expect(!std.mem.eql(u8, plain, try templateName(arena, "Acme live")));
}

test "the template has a name no branch gives, so the cleanup of left-over branch simulators never takes it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const template = try templateName(arena, "Acme live");
    try std.testing.expectEqualStrings("Acme live: template", template);
    for ([_][]const u8{ "template", ": template", "template/x", "main" }) |branch| {
        try std.testing.expect(!std.mem.eql(u8, template, try name(arena, "Acme live", branch)));
    }
    try std.testing.expect(!std.mem.eql(u8, template, try name(arena, "Acme live", null)));

    const devices = [_]Device{
        .{ .udid = "TEMPLATE", .name = template, .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "GONE", .name = "Acme live feature-old", .runtime = rt, .available = true, .shut_down = true },
    };
    const found = try leftovers(arena, &devices, "Acme live", &.{"Acme live main"});
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("GONE", found[0].udid);
}

test "a label is 1 to 16 letters and digits and never the template's, so it cannot read as a branch or the template" {
    for ([_][]const u8{ "B", "user2", "abcdefghijklmnop" }) |label| try std.testing.expect(validLabel(label));
    for ([_][]const u8{ "", "template", "a b", "a-b", "a/b", "abcdefghijklmnopq", "Ü" }) |label| {
        if (validLabel(label)) {
            std.debug.print("\"{s}\" was taken as a label, though a simulator named with it could read as a branch's or the template\n", .{label});
            return error.TestUnexpectedResult;
        }
    }
}

test "a shut-down simulator named after a branch that no kept name matches is left over, and the app's own, a kept one, a booted one and other names are not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const devices = [_]Device{
        .{ .udid = "OWN", .name = "Acme live", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "KEPT", .name = "Acme live feature-login-x", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "GONE", .name = "Acme live feature-old", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "BOOTED", .name = "Acme live feature-older", .runtime = rt, .available = true, .shut_down = false },
        .{ .udid = "UNAVAILABLE", .name = "Acme live fix-old", .runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-5", .available = false, .shut_down = true },
        .{ .udid = "PLAIN", .name = "iPhone 18 Pro", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "CLOSE", .name = "Acme liveliness", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "OTHER", .name = "Other live feature-old", .runtime = rt, .available = true, .shut_down = true },
    };
    const found = try leftovers(arena, &devices, "Acme live", &.{ "Acme live feature-login-x", "Acme live main" });
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("GONE", found[0].udid);
    try std.testing.expectEqualStrings("UNAVAILABLE", found[1].udid);
}

test "a branch's second simulator counts as that branch's: it is left over only once the branch is gone and it is shut down, and a second simulator without a branch never is" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const devices = [_]Device{
        .{ .udid = "KEPT", .name = "Acme live feature-login-x B", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "MAIN", .name = "Acme live main user2", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "GONE", .name = "Acme live feature-old B", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "GONE_OWN", .name = "Acme live feature-old", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "BOOTED", .name = "Acme live feature-older B", .runtime = rt, .available = true, .shut_down = false },
        .{ .udid = "PREFIX", .name = "Acme live feature-login B", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "PLAIN", .name = "Acme live: B", .runtime = rt, .available = true, .shut_down = true },
        .{ .udid = "TEMPLATE", .name = "Acme live: template", .runtime = rt, .available = true, .shut_down = true },
    };
    const found = try leftovers(arena, &devices, "Acme live", &.{ "Acme live feature-login-x", "Acme live main" });
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings("GONE", found[0].udid);
    try std.testing.expectEqualStrings("GONE_OWN", found[1].udid);
    try std.testing.expectEqualStrings("PREFIX", found[2].udid);
}

test "a simulator belongs to the longest recorded name it starts with, as that name's branch or a branch's instance" {
    const bases = [_][]const u8{ "Acme live", "Acme live beta", "Other" };

    const own = owner("Acme live feature-acme-12-x", &bases).?;
    try std.testing.expectEqualStrings("Acme live", own.base);
    try std.testing.expectEqualStrings("feature-acme-12-x", own.branch);
    try std.testing.expect(own.label == null);

    const second = owner("Acme live feature-acme-12-x B", &bases).?;
    try std.testing.expectEqualStrings("feature-acme-12-x", second.branch);
    try std.testing.expectEqualStrings("B", second.label.?);

    const longer = owner("Acme live beta main", &bases).?;
    if (!std.mem.eql(u8, longer.base, "Acme live beta") or !std.mem.eql(u8, longer.branch, "main")) {
        std.debug.print("a simulator of another recorded name was read as {s}'s branch {s}: forgetting that branch would delete another app's simulator\n", .{ longer.base, longer.branch });
        return error.TestUnexpectedResult;
    }
}

test "the app's own simulator, an instance without a branch, the template and names no branch can have belong to no branch" {
    const bases = [_][]const u8{ "Acme", "Acme live" };
    for ([_][]const u8{
        "Acme live",
        "Acme live: B",
        "Acme live: template",
        "Acme live feature-x template",
        "Acme live feature-x B C",
        "Acme live feature-x b-2",
        "iPhone 18 Pro",
    }) |device_name| {
        if (owner(device_name, &bases)) |found| {
            std.debug.print("{s} was read as {s}'s branch {s}: a cleanup of gone branches would delete it\n", .{ device_name, found.base, found.branch });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(owner("Acme liveliness main", &.{"Acme live"}) == null);
}
