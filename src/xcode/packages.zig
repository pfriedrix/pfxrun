const std = @import("std");
const Io = std.Io;
const derived = @import("derived.zig");
const disk = @import("../disk.zig");
const plist = @import("plist.zig");
const settings = @import("settings.zig");

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

pub const Donor = struct {
    entry: derived.Entry,
    root: []const u8,
    main: bool = false,
};

pub const Outcome = union(enum) {
    seeded: Donor,
    exists,
    failed: []const u8,
};

pub const Place = struct {
    root: []const u8,
    folder: []const u8,
    workspace_ref: []const u8,
};

pub fn folderName(gpa: std.mem.Allocator, workspace_path: []const u8) ![]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(workspace_path, &digest, .{});

    var hash: [28]u8 = undefined;
    for (0..2) |half| {
        var value = std.mem.readInt(u64, digest[half * 8 ..][0..8], .big);
        var i: usize = 14;
        while (i > 0) {
            i -= 1;
            hash[half * 14 + i] = 'a' + @as(u8, @intCast(value % 26));
            value /= 26;
        }
    }
    return std.fmt.allocPrint(gpa, "{s}-{s}", .{ std.fs.path.stem(workspace_path), hash });
}

pub fn resolvedFile(gpa: std.mem.Allocator, workspace_path: []const u8) ![]const u8 {
    if (std.mem.endsWith(u8, workspace_path, ".xcworkspace")) {
        return std.fs.path.join(gpa, &.{ workspace_path, "xcshareddata", "swiftpm", "Package.resolved" });
    }
    return std.fs.path.join(gpa, &.{ workspace_path, "project.xcworkspace", "xcshareddata", "swiftpm", "Package.resolved" });
}

fn stateFile(gpa: std.mem.Allocator, folder: []const u8) ![]const u8 {
    return std.fs.path.join(gpa, &.{ folder, "SourcePackages", "workspace-state.json" });
}

pub fn place(gpa: std.mem.Allocator, dd_root: []const u8, workspace_path: []const u8, location: settings.Location) !Place {
    switch (location) {
        .standard => return .{
            .root = dd_root,
            .folder = try std.fs.path.join(gpa, &.{ dd_root, try folderName(gpa, workspace_path) }),
            .workspace_ref = workspace_path,
        },
        .relative => |at| {
            const folder = try std.fs.path.join(gpa, &.{ at, std.fs.path.stem(workspace_path) });
            return .{
                .root = at,
                .folder = folder,
                .workspace_ref = try std.fs.path.relativePosix(gpa, "/", folder, workspace_path),
            };
        },
    }
}

pub fn candidates(
    gpa: std.mem.Allocator,
    io: Io,
    standard: []const derived.Entry,
    roots: []const []const u8,
    relative_workspace: []const u8,
    user_name: ?[]const u8,
) ![]derived.Entry {
    var found: std.ArrayList(derived.Entry) = .empty;
    try found.appendSlice(gpa, standard);
    for (roots) |root| {
        const workspace = try std.fs.path.join(gpa, &.{ root, relative_workspace });
        const dd_root = switch (try settings.derivedData(gpa, io, workspace, user_name)) {
            .standard => continue,
            .relative => |at| at,
        };
        const folder = try std.fs.path.join(gpa, &.{ dd_root, std.fs.path.stem(workspace) });
        try found.append(gpa, .{ .path = folder, .name = std.fs.path.basename(folder), .workspace_path = workspace });

        const named = derived.readWorkspacePath(gpa, io, dd_root) orelse continue;
        if (!std.mem.eql(u8, named, workspace)) continue;
        try found.append(gpa, .{ .path = dd_root, .name = std.fs.path.basename(dd_root), .workspace_path = workspace });
    }
    return found.toOwnedSlice(gpa);
}

pub fn pickDonor(
    gpa: std.mem.Allocator,
    io: Io,
    entries: []const derived.Entry,
    main_root: ?[]const u8,
    roots: []const []const u8,
    target_root: []const u8,
    relative_workspace: []const u8,
) !?Donor {
    const wanted = readOrNull(gpa, io, try resolvedFile(gpa, try std.fs.path.join(gpa, &.{ target_root, relative_workspace })));

    var best: ?Donor = null;
    var best_matches = false;
    var best_mtime: i96 = std.math.minInt(i96);

    for (roots) |root| {
        if (std.mem.eql(u8, root, target_root)) continue;
        const workspace = try std.fs.path.join(gpa, &.{ root, relative_workspace });
        for (entries) |entry| {
            if (!std.mem.eql(u8, entry.workspace_path, workspace)) continue;
            const stat = Io.Dir.cwd().statFile(io, try stateFile(gpa, entry.path), .{}) catch continue;
            const mtime = stat.mtime.nanoseconds;

            const theirs = readOrNull(gpa, io, try resolvedFile(gpa, workspace));
            const matches = wanted != null and theirs != null and std.mem.eql(u8, wanted.?, theirs.?);

            const main = if (main_root) |m| std.mem.eql(u8, root, m) else false;
            const better = if (best == null)
                true
            else if (main != best.?.main)
                main
            else if (matches != best_matches)
                matches
            else
                mtime > best_mtime;
            if (!better) continue;

            best = .{ .entry = entry, .root = root, .main = main };
            best_matches = matches;
            best_mtime = mtime;
        }
    }
    return best;
}

pub fn rootDonor(gpa: std.mem.Allocator, io: Io, entries: []const derived.Entry, donor: Donor, user_name: ?[]const u8) !Donor {
    const workspace = donor.entry.workspace_path;
    const dd_root = switch (try settings.derivedData(gpa, io, workspace, user_name)) {
        .standard => return donor,
        .relative => |at| at,
    };
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.path, dd_root) or !std.mem.eql(u8, entry.workspace_path, workspace)) continue;
        _ = Io.Dir.cwd().statFile(io, try stateFile(gpa, entry.path), .{}) catch continue;
        return .{ .entry = entry, .root = donor.root, .main = donor.main };
    }
    return donor;
}

fn readOrNull(gpa: std.mem.Allocator, io: Io, path: []const u8) ?[]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4 << 20)) catch null;
}

pub fn seed(gpa: std.mem.Allocator, io: Io, target: Place, donor: Donor, target_root: []const u8) !Outcome {
    const final = target.folder;
    if (disk.presence(io, final) != .missing) return .exists;

    const staging = try std.fs.path.join(gpa, &.{
        target.root,
        try std.fmt.allocPrint(gpa, ".pfxrun-seed-{s}", .{std.fs.path.basename(final)}),
    });
    const cwd = Io.Dir.cwd();
    cwd.deleteTree(io, staging) catch {};
    cwd.createDirPath(io, staging) catch return .{ .failed = "could not create a folder in DerivedData" };
    errdefer cwd.deleteTree(io, staging) catch {};

    return settle(io, staging, final, try fill(gpa, io, staging, target, donor, target_root));
}

pub fn seedRoot(gpa: std.mem.Allocator, io: Io, target: Place, donor: Donor, target_root: []const u8) !Outcome {
    const final = try std.fs.path.join(gpa, &.{ target.root, "SourcePackages" });
    if (disk.presence(io, final) != .missing) return .exists;

    const staging = try std.fs.path.join(gpa, &.{ target.root, ".pfxrun-seed-SourcePackages" });
    const cwd = Io.Dir.cwd();
    cwd.deleteTree(io, staging) catch {};
    cwd.createDirPath(io, target.root) catch return .{ .failed = "could not create the DerivedData folder" };
    errdefer cwd.deleteTree(io, staging) catch {};

    return settle(io, staging, final, try clonePackages(gpa, io, donor, staging, final, target_root));
}

fn settle(io: Io, staging: []const u8, final: []const u8, outcome: Outcome) Outcome {
    const cwd = Io.Dir.cwd();
    if (outcome == .seeded) {
        if (Io.Dir.rename(cwd, staging, cwd, final, io)) |_| return outcome else |_| {}
        cwd.deleteTree(io, staging) catch {};
        return .{ .failed = "could not move the seeded folder into place" };
    }
    cwd.deleteTree(io, staging) catch {};
    return outcome;
}

fn fill(gpa: std.mem.Allocator, io: Io, staging: []const u8, target: Place, donor: Donor, target_root: []const u8) !Outcome {
    const into = try std.fs.path.join(gpa, &.{ staging, "SourcePackages" });
    const lands_at = try std.fs.path.join(gpa, &.{ target.folder, "SourcePackages" });
    const outcome = try clonePackages(gpa, io, donor, into, lands_at, target_root);
    if (outcome != .seeded) return outcome;

    const plist_path = try std.fs.path.join(gpa, &.{ staging, "info.plist" });
    Io.Dir.cwd().writeFile(io, .{ .sub_path = plist_path, .data = try plist.document(gpa, "WorkspacePath", target.workspace_ref) }) catch
        return .{ .failed = "could not write info.plist" };

    return outcome;
}

fn clonePackages(gpa: std.mem.Allocator, io: Io, donor: Donor, into: []const u8, lands_at: []const u8, target_root: []const u8) !Outcome {
    const source = try std.fs.path.joinZ(gpa, &.{ donor.entry.path, "SourcePackages" });
    if (clonefile(source, try gpa.dupeSentinel(u8, into, 0), 0) != 0) {
        return .{ .failed = "the volume cannot clone files (clonefile failed)" };
    }

    const state_path = try std.fs.path.join(gpa, &.{ into, "workspace-state.json" });
    const raw = Io.Dir.cwd().readFileAlloc(io, state_path, gpa, .limited(64 << 20)) catch
        return .{ .failed = "the donor has no workspace-state.json" };
    const rewritten = (try rewriteState(gpa, raw, &.{
        .{ .from = source, .to = lands_at },
        .{ .from = donor.root, .to = target_root },
    })) orelse return .{ .failed = "workspace-state.json is not JSON pfxrun can rewrite" };
    Io.Dir.cwd().writeFile(io, .{ .sub_path = state_path, .data = rewritten }) catch
        return .{ .failed = "could not write workspace-state.json" };

    return .{ .seeded = donor };
}

pub const Move = struct {
    from: []const u8,
    to: []const u8,
};

pub fn rewriteState(gpa: std.mem.Allocator, raw: []const u8, moves: []const Move) !?[]u8 {
    var value = std.json.parseFromSliceLeaky(std.json.Value, gpa, raw, .{}) catch return null;
    try rewriteValue(gpa, &value, moves);
    return try std.json.Stringify.valueAlloc(gpa, value, .{});
}

fn rewriteValue(gpa: std.mem.Allocator, value: *std.json.Value, moves: []const Move) !void {
    switch (value.*) {
        .string => |text| {
            var longest: ?Move = null;
            for (moves) |move| {
                if (!under(text, move.from)) continue;
                if (longest == null or move.from.len > longest.?.from.len) longest = move;
            }
            const move = longest orelse return;
            value.* = .{ .string = try std.mem.concat(gpa, u8, &.{ move.to, text[move.from.len..] }) };
        },
        .array => |array| for (array.items) |*item| try rewriteValue(gpa, item, moves),
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |kv| try rewriteValue(gpa, kv.value_ptr, moves);
        },
        else => {},
    }
}

fn under(text: []const u8, from: []const u8) bool {
    if (from.len == 0 or !std.mem.startsWith(u8, text, from)) return false;
    return text.len == from.len or text[from.len] == '/';
}

test "the folder name is the one Xcode derives from the workspace path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { path: []const u8, name: []const u8 }{
        .{ .path = "/Users/me/Projects/App/App.xcodeproj", .name = "App-fpcqhebjbecxvegaxbcqemnobqph" },
        .{ .path = "/Users/me/Projects/App.worktrees/ab-1-thing/App.xcworkspace", .name = "App-ekefurhpzfvpsvgfcufnacleajiu" },
    };
    for (cases) |case| {
        const got = try folderName(arena, case.path);
        if (!std.mem.eql(u8, got, case.name)) {
            std.debug.print(
                "{s} hashed to {s}, Xcode names it {s}: the seeded packages land in a folder Xcode " ++
                    "never opens, and the worktree downloads every package anyway.\n",
                .{ case.path, got, case.name },
            );
            return error.TestUnexpectedResult;
        }
    }
}

test "a worktree nested inside the donor checkout gets its own paths, not the donor's twice over" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        \\{"object":{"dependencies":[
        \\{"packageRef":{"location":"/x/App/Core","kind":"fileSystem"},"subpath":"Core"},
        \\{"packageRef":{"location":"https://github.com/example/acme-kit"},"subpath":"acme-kit"},
        \\{"path":"/dd/App-aaa/SourcePackages/checkouts/acme-kit"},
        \\{"path":"/x/AppOther/y"},
        \\{"path":"\/x\/App\/Feature"}
        \\]},"version":7}
    ;
    const out = (try rewriteState(arena, raw, &.{
        .{ .from = "/dd/App-aaa/SourcePackages", .to = "/dd/App-bbb/SourcePackages" },
        .{ .from = "/x/App", .to = "/x/App/.worktrees/ab-1" },
    })).?;

    const expected = [_][]const u8{
        "\"/x/App/.worktrees/ab-1/Core\"",
        "\"https://github.com/example/acme-kit\"",
        "\"/dd/App-bbb/SourcePackages/checkouts/acme-kit\"",
        "\"/x/AppOther/y\"",
        "\"/x/App/.worktrees/ab-1/Feature\"",
    };
    for (expected) |needle| {
        if (std.mem.indexOf(u8, out, needle) == null) {
            std.debug.print(
                "the rewritten state is missing {s}: Xcode reads a local package or a checkout at " ++
                    "the donor's path, builds the donor's sources into this worktree, or " ++
                    "re-resolves from scratch.\n{s}\n",
                .{ needle, out },
            );
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, out, "/dd/App-aaa") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ab-1/.worktrees") == null);
}

test "a state file that is not JSON is refused rather than copied with the donor's paths" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expect((try rewriteState(arena_state.allocator(), "{\"object\":", &.{
        .{ .from = "/a", .to = "/b" },
        .{ .from = "/c", .to = "/d" },
    })) == null);
}

test "the longest matching prefix decides where a path goes, whatever order the moves come in" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        \\{"object":{"artifacts":[
        \\{"path":"/x/App/DerivedData/App/SourcePackages/artifacts/acme-kit/AcmeKit.xcframework"},
        \\{"path":"/x/App/DerivedData/App/SourcePackagesOld/a"},
        \\{"location":"/x/App/Core"},
        \\{"location":"/x/App"},
        \\{"path":"/elsewhere/App/DerivedData/App/SourcePackages/b"}
        \\]},"version":7}
    ;
    const out = (try rewriteState(arena, raw, &.{
        .{ .from = "/x/App", .to = "/y/wt" },
        .{ .from = "/x/App/DerivedData/App/SourcePackages", .to = "/y/wt/DerivedData/SourcePackages" },
    })).?;

    const expected = [_][]const u8{
        "\"/y/wt/DerivedData/SourcePackages/artifacts/acme-kit/AcmeKit.xcframework\"",
        "\"/y/wt/DerivedData/App/SourcePackagesOld/a\"",
        "\"/y/wt/Core\"",
        "\"/y/wt\"",
        "\"/elsewhere/App/DerivedData/App/SourcePackages/b\"",
    };
    for (expected) |needle| {
        if (std.mem.indexOf(u8, out, needle) == null) {
            std.debug.print(
                "the rewritten state is missing {s}: a package path that took the checkout's move instead of " ++
                    "the longer packages move points xcodebuild at the IDE's folder, which it does not own, and " ++
                    "it resolves every package again.\n{s}\n",
                .{ needle, out },
            );
            return error.TestUnexpectedResult;
        }
    }
}

pub fn fakeDonorForTest(io: Io, dir: Io.Dir, folder: []const u8, workspace: []const u8, state: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try dir.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/SourcePackages/checkouts/acme-kit", .{folder}));
    try dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/SourcePackages/checkouts/acme-kit/Package.swift", .{folder}),
        .data = "// swift-tools-version:5.9\n",
    });
    try dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/SourcePackages/workspace-state.json", .{folder}),
        .data = state,
    });
    try dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/info.plist", .{folder}),
        .data = try plist.document(arena, "WorkspacePath", workspace),
    });
}

test "a seeded worktree finds the donor's packages under its own DerivedData name, with its own paths" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "DerivedData");
    try tmp.dir.createDirPath(io, "App/App.xcodeproj");
    try tmp.dir.createDirPath(io, "App.worktrees/ab-1/App.xcodeproj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dd_root = try std.fs.path.join(arena, &.{ base, "DerivedData" });
    const main_root = try std.fs.path.join(arena, &.{ base, "App" });
    const wt_root = try std.fs.path.join(arena, &.{ base, "App.worktrees", "ab-1" });
    const main_ws = try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" });
    const wt_ws = try std.fs.path.join(arena, &.{ wt_root, "App.xcodeproj" });

    const donor_folder = try std.fs.path.join(arena, &.{ dd_root, try folderName(arena, main_ws) });
    const state = try std.fmt.allocPrint(arena, "{{\"object\":{{\"a\":\"{s}/SourcePackages/checkouts/acme-kit\",\"b\":\"{s}/Core\"}},\"version\":7}}", .{ donor_folder, main_root });
    try fakeDonorForTest(io, tmp.dir, try std.fmt.allocPrint(arena, "DerivedData/{s}", .{std.fs.path.basename(donor_folder)}), main_ws, state);

    const entries = try derived.list(arena, io, dd_root);
    const donor = (try pickDonor(arena, io, entries, main_root, &.{ main_root, wt_root }, wt_root, "App.xcodeproj")) orelse {
        std.debug.print("the main checkout's DerivedData was not picked as a donor for its own worktree.\n", .{});
        return error.TestUnexpectedResult;
    };
    const outcome = try seed(arena, io, try place(arena, dd_root, wt_ws, .standard), donor, wt_root);
    if (outcome != .seeded) {
        std.debug.print("seed answered {s}\n", .{@tagName(outcome)});
        if (outcome == .failed) std.debug.print("  {s}\n", .{outcome.failed});
        return error.TestUnexpectedResult;
    }

    const seeded = try std.fs.path.join(arena, &.{ dd_root, try folderName(arena, wt_ws) });
    try std.testing.expect(disk.isDirectory(io, try std.fs.path.join(arena, &.{ seeded, "SourcePackages", "checkouts", "acme-kit" })));

    const rewritten = try Io.Dir.cwd().readFileAlloc(io, try stateFile(arena, seeded), arena, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, rewritten, try std.fmt.allocPrint(arena, "\"{s}/SourcePackages/checkouts/acme-kit\"", .{seeded})) != null);
    try std.testing.expect(std.mem.indexOf(u8, rewritten, try std.fmt.allocPrint(arena, "\"{s}/Core\"", .{wt_root})) != null);

    const original = try Io.Dir.cwd().readFileAlloc(io, try stateFile(arena, donor_folder), arena, .limited(1 << 20));
    try std.testing.expectEqualStrings(state, original);

    var found = false;
    for (try derived.list(arena, io, dd_root)) |entry| {
        if (std.mem.eql(u8, entry.workspace_path, wt_ws)) found = true;
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".pfxrun-seed-"));
    }
    if (!found) {
        std.debug.print(
            "the seeded folder carries no WorkspacePath pfxrun can read: pfxrun forget never matches it " ++
                "to the worktree, and never finds it once the worktree is gone.\n",
            .{},
        );
        return error.TestUnexpectedResult;
    }
}

test "a worktree Xcode already made a DerivedData folder for is left exactly as it is" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const wt_ws = try std.fs.path.join(arena, &.{ base, "wt", "App.xcodeproj" });
    const name = try folderName(arena, wt_ws);
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "DerivedData/{s}/Build", .{name}));

    const donor: Donor = .{
        .entry = .{ .path = "/nowhere", .name = "App-x", .workspace_path = "/main/App.xcodeproj" },
        .root = "/main",
    };
    const target = try place(arena, try std.fs.path.join(arena, &.{ base, "DerivedData" }), wt_ws, .standard);
    const outcome = try seed(arena, io, target, donor, try std.fs.path.join(arena, &.{ base, "wt" }));
    try std.testing.expect(outcome == .exists);
}

test "a donor resolved to the same package versions wins over a fresher one that is not" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const resolved_at = "project.xcworkspace/xcshareddata/swiftpm";
    for ([_][]const u8{ "same", "other", "target" }) |root| {
        try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/App.xcodeproj/{s}", .{ root, resolved_at }));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "target/App.xcodeproj/" ++ resolved_at ++ "/Package.resolved", .data = "v1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "same/App.xcodeproj/" ++ resolved_at ++ "/Package.resolved", .data = "v1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/App.xcodeproj/" ++ resolved_at ++ "/Package.resolved", .data = "v2" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try fakeDonorForTest(io, tmp.dir, "DerivedData/App-same", try std.fs.path.join(arena, &.{ base, "same", "App.xcodeproj" }), "{}");
    try fakeDonorForTest(io, tmp.dir, "DerivedData/App-other", try std.fs.path.join(arena, &.{ base, "other", "App.xcodeproj" }), "{}");

    const entries = try derived.list(arena, io, try std.fs.path.join(arena, &.{ base, "DerivedData" }));
    const roots = [_][]const u8{
        try std.fs.path.join(arena, &.{ base, "other" }),
        try std.fs.path.join(arena, &.{ base, "same" }),
        try std.fs.path.join(arena, &.{ base, "target" }),
    };
    const donor = (try pickDonor(arena, io, entries, null, &roots, roots[2], "App.xcodeproj")).?;
    try std.testing.expectEqualStrings("App-same", donor.entry.name);
}

test "the main checkout is the donor whenever it has packages, even against a closer sibling" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const resolved_at = "project.xcworkspace/xcshareddata/swiftpm";
    for ([_][]const u8{ "main", "sibling", "target" }) |root| {
        try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/App.xcodeproj/{s}", .{ root, resolved_at }));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "target/App.xcodeproj/" ++ resolved_at ++ "/Package.resolved", .data = "v2" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sibling/App.xcodeproj/" ++ resolved_at ++ "/Package.resolved", .data = "v2" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main/App.xcodeproj/" ++ resolved_at ++ "/Package.resolved", .data = "v1" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try fakeDonorForTest(io, tmp.dir, "DerivedData/App-main", try std.fs.path.join(arena, &.{ base, "main", "App.xcodeproj" }), "{}");
    try fakeDonorForTest(io, tmp.dir, "DerivedData/App-sibling", try std.fs.path.join(arena, &.{ base, "sibling", "App.xcodeproj" }), "{}");

    const dd_root = try std.fs.path.join(arena, &.{ base, "DerivedData" });
    const main_root = try std.fs.path.join(arena, &.{ base, "main" });
    const roots = [_][]const u8{
        try std.fs.path.join(arena, &.{ base, "sibling" }),
        main_root,
        try std.fs.path.join(arena, &.{ base, "target" }),
    };

    const donor = (try pickDonor(arena, io, try derived.list(arena, io, dd_root), main_root, &roots, roots[2], "App.xcodeproj")).?;
    if (!donor.main) {
        std.debug.print(
            "{s} was picked over the main checkout: which worktree feeds the next one depends on " ++
                "whichever was resolved last, so the packages drift with every branch instead of " ++
                "following the checkout the work is cut from.\n",
            .{donor.entry.name},
        );
        return error.TestUnexpectedResult;
    }

    try Io.Dir.cwd().deleteTree(io, try std.fs.path.join(arena, &.{ dd_root, "App-main" }));
    const fallback = (try pickDonor(arena, io, try derived.list(arena, io, dd_root), main_root, &roots, roots[2], "App.xcodeproj")).?;
    try std.testing.expectEqualStrings("App-sibling", fallback.entry.name);
    try std.testing.expect(!fallback.main);
}

test "a workspace-relative folder is named after the workspace with no hash, and points back to it the way Xcode does" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const relative = try place(arena, "/dd", "/x/App/App.xcodeproj", .{ .relative = "/x/App/DerivedData" });
    try std.testing.expectEqualStrings("/x/App/DerivedData", relative.root);
    std.testing.expectEqualStrings("/x/App/DerivedData/App", relative.folder) catch |err| {
        std.debug.print(
            "with a workspace-relative location Xcode builds into <root>/<workspace name>, not into the root " ++
                "and not into a hashed folder: the seed lands where Xcode never looks.\n",
            .{},
        );
        return err;
    };
    try std.testing.expectEqualStrings("../../App.xcodeproj", relative.workspace_ref);

    const standard = try place(arena, "/dd", "/Users/me/Projects/App/App.xcodeproj", .standard);
    try std.testing.expectEqualStrings("/dd", standard.root);
    try std.testing.expectEqualStrings("/dd/App-fpcqhebjbecxvegaxbcqemnobqph", standard.folder);
    try std.testing.expectEqualStrings("/Users/me/Projects/App/App.xcodeproj", standard.workspace_ref);
}

test "a worktree that keeps DerivedData inside itself is seeded there, from the main checkout's own folder" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "DerivedData");
    try tmp.dir.createDirPath(io, "App/.worktrees/ab-1/App.xcodeproj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dd_root = try std.fs.path.join(arena, &.{ base, "DerivedData" });
    const main_root = try std.fs.path.join(arena, &.{ base, "App" });
    const wt_root = try std.fs.path.join(arena, &.{ main_root, ".worktrees", "ab-1" });
    const main_ws = try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" });
    const wt_ws = try std.fs.path.join(arena, &.{ wt_root, "App.xcodeproj" });
    try settings.write(arena, io, main_ws, "me", "WorkspaceRelativePath", "DerivedData");
    try settings.write(arena, io, wt_ws, "me", "WorkspaceRelativePath", "DerivedData");

    const donor_folder = try std.fs.path.join(arena, &.{ main_root, "DerivedData", "App" });
    const state = try std.fmt.allocPrint(arena, "{{\"object\":{{\"a\":\"{s}/SourcePackages/checkouts/acme-kit\",\"b\":\"{s}/Core\"}},\"version\":7}}", .{ donor_folder, main_root });
    try fakeDonorForTest(io, tmp.dir, "App/DerivedData/App", "../../App.xcodeproj", state);

    const roots = [_][]const u8{ main_root, wt_root };
    const entries = try candidates(arena, io, try derived.list(arena, io, dd_root), &roots, "App.xcodeproj", "me");
    const donor = (try pickDonor(arena, io, entries, main_root, &roots, wt_root, "App.xcodeproj")) orelse {
        std.debug.print(
            "the main checkout's workspace-relative DerivedData was not found as a donor: every worktree " ++
                "downloads its packages again although the main checkout has them on disk.\n",
            .{},
        );
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(donor.main);
    try std.testing.expectEqualStrings(donor_folder, donor.entry.path);

    const target = try place(arena, dd_root, wt_ws, try settings.derivedData(arena, io, wt_ws, "me"));
    const outcome = try seed(arena, io, target, donor, wt_root);
    if (outcome != .seeded) {
        std.debug.print("seed answered {s}\n", .{@tagName(outcome)});
        if (outcome == .failed) std.debug.print("  {s}\n", .{outcome.failed});
        return error.TestUnexpectedResult;
    }

    const seeded = try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "App" });
    if (!disk.isDirectory(io, try std.fs.path.join(arena, &.{ seeded, "SourcePackages", "checkouts", "acme-kit" }))) {
        std.debug.print(
            "the packages are not in {s}, the folder Xcode builds this worktree into: its first open " ++
                "resolves everything from the network.\n",
            .{seeded},
        );
        return error.TestUnexpectedResult;
    }
    const rewritten = try Io.Dir.cwd().readFileAlloc(io, try stateFile(arena, seeded), arena, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, rewritten, try std.fmt.allocPrint(arena, "\"{s}/SourcePackages/checkouts/acme-kit\"", .{seeded})) != null);
    try std.testing.expect(std.mem.indexOf(u8, rewritten, try std.fmt.allocPrint(arena, "\"{s}/Core\"", .{wt_root})) != null);
    try std.testing.expect(std.mem.indexOf(u8, rewritten, try std.fmt.allocPrint(arena, "{s}/", .{donor_folder})) == null);

    const plist_text = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ seeded, "info.plist" }), arena, .limited(1 << 20));
    try std.testing.expectEqualStrings("../../App.xcodeproj", plist.string(arena, plist_text, "WorkspacePath").?);
    try std.testing.expect(disk.presence(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData", ".pfxrun-seed-App" })) == .missing);
    Io.Dir.cwd().access(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "info.plist" }), .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        const hashed = try std.fs.path.join(arena, &.{ dd_root, try folderName(arena, wt_ws) });
        try std.testing.expect(disk.presence(io, hashed) == .missing);
        return;
    };
    std.debug.print(
        "an info.plist was written at the DerivedData root: Xcode keeps one only in the workspace's own " ++
            "folder in this layout, and the root's belongs to whatever xcodebuild built there.\n",
        .{},
    );
    return error.TestUnexpectedResult;
}

test "the main checkout's packages are found in the folder its settings name, and in an xcodebuild folder at that root only for the same workspace" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "DerivedData");
    try tmp.dir.createDirPath(io, "main/App.xcodeproj");
    try tmp.dir.createDirPath(io, "target/App.xcodeproj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dd_root = try std.fs.path.join(arena, &.{ base, "DerivedData" });
    const main_root = try std.fs.path.join(arena, &.{ base, "main" });
    const main_ws = try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" });
    const roots = [_][]const u8{ main_root, try std.fs.path.join(arena, &.{ base, "target" }) };
    try settings.write(arena, io, main_ws, "me", "WorkspaceRelativePath", "DerivedData");

    try fakeDonorForTest(io, tmp.dir, "main/DerivedData", main_ws, "{}");
    var entries = try candidates(arena, io, try derived.list(arena, io, dd_root), &roots, "App.xcodeproj", "me");
    var donor = (try pickDonor(arena, io, entries, main_root, &roots, roots[1], "App.xcodeproj")) orelse {
        std.debug.print(
            "the xcodebuild folder at the main checkout's DerivedData root was not taken, although its " ++
                "info.plist names the same workspace and its packages are resolved.\n",
            .{},
        );
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ main_root, "DerivedData" }), donor.entry.path);

    try tmp.dir.writeFile(io, .{ .sub_path = "main/DerivedData/info.plist", .data = try plist.document(arena, "WorkspacePath", "/elsewhere/App.xcodeproj") });
    entries = try candidates(arena, io, try derived.list(arena, io, dd_root), &roots, "App.xcodeproj", "me");
    if (try pickDonor(arena, io, entries, main_root, &roots, roots[1], "App.xcodeproj")) |wrong| {
        std.debug.print(
            "{s} was taken as the main checkout's donor although its info.plist names another workspace: " ++
                "the worktree would start with packages resolved for a different project.\n",
            .{wrong.entry.path},
        );
        return error.TestUnexpectedResult;
    }

    try fakeDonorForTest(io, tmp.dir, "main/DerivedData/App", "../../App.xcodeproj", "{}");
    entries = try candidates(arena, io, try derived.list(arena, io, dd_root), &roots, "App.xcodeproj", "me");
    donor = (try pickDonor(arena, io, entries, main_root, &roots, roots[1], "App.xcodeproj")).?;
    try std.testing.expect(donor.main);
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ main_root, "DerivedData", "App" }), donor.entry.path);
}

test "a main checkout whose own folder holds no packages falls back to its folder in Xcode's root, and only then to a sibling" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "main", "sibling", "target" }) |root| {
        try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/App.xcodeproj", .{root}));
    }
    try tmp.dir.createDirPath(io, "main/DerivedData/App");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dd_root = try std.fs.path.join(arena, &.{ base, "DerivedData" });
    const main_root = try std.fs.path.join(arena, &.{ base, "main" });
    const main_ws = try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" });
    const roots = [_][]const u8{
        try std.fs.path.join(arena, &.{ base, "sibling" }),
        main_root,
        try std.fs.path.join(arena, &.{ base, "target" }),
    };
    try settings.write(arena, io, main_ws, "me", "WorkspaceRelativePath", "DerivedData");
    try fakeDonorForTest(io, tmp.dir, "DerivedData/App-sibling", try std.fs.path.join(arena, &.{ base, "sibling", "App.xcodeproj" }), "{}");

    var entries = try candidates(arena, io, try derived.list(arena, io, dd_root), &roots, "App.xcodeproj", "me");
    const sibling = (try pickDonor(arena, io, entries, main_root, &roots, roots[2], "App.xcodeproj")).?;
    try std.testing.expectEqualStrings("App-sibling", sibling.entry.name);
    try std.testing.expect(!sibling.main);

    try fakeDonorForTest(io, tmp.dir, "DerivedData/App-main", main_ws, "{}");
    entries = try candidates(arena, io, try derived.list(arena, io, dd_root), &roots, "App.xcodeproj", "me");
    const legacy = (try pickDonor(arena, io, entries, main_root, &roots, roots[2], "App.xcodeproj")).?;
    if (!legacy.main or !std.mem.eql(u8, legacy.entry.name, "App-main")) {
        std.debug.print(
            "{s} was picked while the main checkout's folder in Xcode's root still holds its packages: moving " ++
                "the main checkout's DerivedData into the checkout lost the fallback it had before.\n",
            .{legacy.entry.path},
        );
        return error.TestUnexpectedResult;
    }
}

fn expectState(arena: std.mem.Allocator, io: Io, folder: []const u8, present: []const []const u8, absent: []const []const u8) !void {
    const state = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ folder, "workspace-state.json" }), arena, .limited(1 << 20));
    for (present) |needle| {
        if (std.mem.indexOf(u8, state, needle) != null) continue;
        std.debug.print(
            "the seeded state is missing {s}: xcodebuild reads a checkout or a local package at the donor's path, " ++
                "builds the donor's sources into this worktree, or resolves every package again.\n{s}\n",
            .{ needle, state },
        );
        return error.TestUnexpectedResult;
    }
    for (absent) |needle| {
        if (std.mem.indexOf(u8, state, needle) == null) continue;
        std.debug.print(
            "the seeded state still holds {s}: a path left pointing at the donor sends xcodebuild to packages it " ++
                "does not own.\n{s}\n",
            .{ needle, state },
        );
        return error.TestUnexpectedResult;
    }
}

test "xcodebuild's root in a new worktree gets the packages of the main checkout's Xcode folder, at its own paths" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "DerivedData");
    try tmp.dir.createDirPath(io, "App/App.xcodeproj");
    try tmp.dir.createDirPath(io, "App.worktrees/ab-1/App.xcodeproj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dd_root = try std.fs.path.join(arena, &.{ base, "DerivedData" });
    const main_root = try std.fs.path.join(arena, &.{ base, "App" });
    const wt_root = try std.fs.path.join(arena, &.{ base, "App.worktrees", "ab-1" });
    const main_ws = try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" });
    const wt_ws = try std.fs.path.join(arena, &.{ wt_root, "App.xcodeproj" });
    try settings.write(arena, io, main_ws, "me", "WorkspaceRelativePath", "DerivedData");
    try settings.write(arena, io, wt_ws, "me", "WorkspaceRelativePath", "DerivedData");

    const state = try std.fmt.allocPrint(
        arena,
        "{{\"object\":{{\"a\":\"{s}/DerivedData/App/SourcePackages/checkouts/acme-kit\",\"b\":\"{s}/Core\"," ++
            "\"c\":\"https://github.com/example/acme-kit\",\"d\":\"/elsewhere/App/Shared\"}},\"version\":7}}",
        .{ main_root, main_root },
    );
    try fakeDonorForTest(io, tmp.dir, "App/DerivedData/App", "../../App.xcodeproj", state);

    const roots = [_][]const u8{ main_root, wt_root };
    const entries = try candidates(arena, io, try derived.list(arena, io, dd_root), &roots, "App.xcodeproj", "me");
    const donor = (try pickDonor(arena, io, entries, main_root, &roots, wt_root, "App.xcodeproj")).?;
    const from = try rootDonor(arena, io, entries, donor, "me");
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ main_root, "DerivedData", "App" }), from.entry.path);

    const target = try place(arena, dd_root, wt_ws, try settings.derivedData(arena, io, wt_ws, "me"));
    const outcome = try seedRoot(arena, io, target, from, wt_root);
    if (outcome != .seeded) {
        std.debug.print("seedRoot answered {s}\n", .{@tagName(outcome)});
        if (outcome == .failed) std.debug.print("  {s}\n", .{outcome.failed});
        return error.TestUnexpectedResult;
    }

    const seeded = try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "SourcePackages" });
    if (!disk.isDirectory(io, try std.fs.path.join(arena, &.{ seeded, "checkouts", "acme-kit" }))) {
        std.debug.print(
            "the packages are not in {s}, where a command-line build of the worktree keeps them: its first " ++
                "build downloads and unpacks every package again.\n",
            .{seeded},
        );
        return error.TestUnexpectedResult;
    }
    try expectState(arena, io, seeded, &.{
        try std.fmt.allocPrint(arena, "\"{s}/checkouts/acme-kit\"", .{seeded}),
        try std.fmt.allocPrint(arena, "\"{s}/Core\"", .{wt_root}),
        "\"https://github.com/example/acme-kit\"",
        "\"/elsewhere/App/Shared\"",
    }, &.{
        try std.fmt.allocPrint(arena, "\"{s}/", .{main_root}),
        "DerivedData/App/SourcePackages",
    });

    try std.testing.expectEqualStrings(state, try Io.Dir.cwd().readFileAlloc(io, try stateFile(arena, from.entry.path), arena, .limited(1 << 20)));
    try std.testing.expect(disk.presence(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData", ".pfxrun-seed-SourcePackages" })) == .missing);
    Io.Dir.cwd().access(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "info.plist" }), .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    std.debug.print(
        "an info.plist was written at the worktree's DerivedData root: xcodebuild reuses the packages without one " ++
            "and writes its own on the first build.\n",
        .{},
    );
    return error.TestUnexpectedResult;
}

test "xcodebuild's root in a nested worktree is seeded from the main checkout's own xcodebuild root, even when its Xcode folder resolved later" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "DerivedData");
    try tmp.dir.createDirPath(io, "App/.worktrees/ab-1/App.xcodeproj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dd_root = try std.fs.path.join(arena, &.{ base, "DerivedData" });
    const main_root = try std.fs.path.join(arena, &.{ base, "App" });
    const wt_root = try std.fs.path.join(arena, &.{ main_root, ".worktrees", "ab-1" });
    const main_ws = try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" });
    const wt_ws = try std.fs.path.join(arena, &.{ wt_root, "App.xcodeproj" });
    try settings.write(arena, io, main_ws, "me", "WorkspaceRelativePath", "DerivedData");
    try settings.write(arena, io, wt_ws, "me", "WorkspaceRelativePath", "DerivedData");

    const cli_state = try std.fmt.allocPrint(
        arena,
        "{{\"object\":{{\"a\":\"{s}/DerivedData/SourcePackages/checkouts/acme-kit\",\"b\":\"{s}/Core\",\"by\":\"xcodebuild\"}},\"version\":7}}",
        .{ main_root, main_root },
    );
    try fakeDonorForTest(io, tmp.dir, "App/DerivedData", main_ws, cli_state);
    const ide_state = try std.fmt.allocPrint(
        arena,
        "{{\"object\":{{\"a\":\"{s}/DerivedData/App/SourcePackages/checkouts/acme-kit\",\"by\":\"xcode\"}},\"version\":7}}",
        .{main_root},
    );
    try fakeDonorForTest(io, tmp.dir, "App/DerivedData/App", "../../App.xcodeproj", ide_state);

    const roots = [_][]const u8{ main_root, wt_root };
    const entries = try candidates(arena, io, try derived.list(arena, io, dd_root), &roots, "App.xcodeproj", "me");
    const donor = (try pickDonor(arena, io, entries, main_root, &roots, wt_root, "App.xcodeproj")).?;
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ main_root, "DerivedData", "App" }), donor.entry.path);
    const from = try rootDonor(arena, io, entries, donor, "me");
    std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ main_root, "DerivedData" }), from.entry.path) catch |err| {
        std.debug.print(
            "the main checkout's xcodebuild root was passed over for its Xcode folder: the worktree's command-line " ++
                "build starts from what Xcode resolved instead of what xcodebuild itself left.\n",
            .{},
        );
        return err;
    };
    try std.testing.expect(from.main);

    const target = try place(arena, dd_root, wt_ws, try settings.derivedData(arena, io, wt_ws, "me"));
    const outcome = try seedRoot(arena, io, target, from, wt_root);
    if (outcome != .seeded) {
        std.debug.print("seedRoot answered {s}\n", .{@tagName(outcome)});
        if (outcome == .failed) std.debug.print("  {s}\n", .{outcome.failed});
        return error.TestUnexpectedResult;
    }

    const seeded = try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "SourcePackages" });
    try std.testing.expect(disk.isDirectory(io, try std.fs.path.join(arena, &.{ seeded, "checkouts", "acme-kit" })));
    try expectState(arena, io, seeded, &.{
        try std.fmt.allocPrint(arena, "\"{s}/checkouts/acme-kit\"", .{seeded}),
        try std.fmt.allocPrint(arena, "\"{s}/Core\"", .{wt_root}),
        "\"xcodebuild\"",
    }, &.{
        try std.fmt.allocPrint(arena, "\"{s}/DerivedData/", .{main_root}),
        try std.fmt.allocPrint(arena, "\"{s}/Core\"", .{main_root}),
        "ab-1/.worktrees",
    });
    try std.testing.expectEqualStrings(cli_state, try Io.Dir.cwd().readFileAlloc(io, try stateFile(arena, from.entry.path), arena, .limited(1 << 20)));
}

test "a worktree whose xcodebuild root already holds packages keeps them exactly as they are" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "wt/DerivedData/SourcePackages/checkouts/mine");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/DerivedData/SourcePackages/workspace-state.json", .data = "{\"own\":true}" });
    try tmp.dir.createDirPath(io, "main/App.xcodeproj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const main_root = try std.fs.path.join(arena, &.{ base, "main" });
    const wt_root = try std.fs.path.join(arena, &.{ base, "wt" });
    try fakeDonorForTest(io, tmp.dir, "main/DerivedData/App", "../../App.xcodeproj", "{}");

    const donor: Donor = .{
        .entry = .{
            .path = try std.fs.path.join(arena, &.{ main_root, "DerivedData", "App" }),
            .name = "App",
            .workspace_path = try std.fs.path.join(arena, &.{ main_root, "App.xcodeproj" }),
        },
        .root = main_root,
        .main = true,
    };
    const target = try place(arena, "/dd", try std.fs.path.join(arena, &.{ wt_root, "App.xcodeproj" }), .{
        .relative = try std.fs.path.join(arena, &.{ wt_root, "DerivedData" }),
    });
    const outcome = try seedRoot(arena, io, target, donor, wt_root);
    if (outcome != .exists) {
        std.debug.print(
            "seedRoot answered {s} for a root whose SourcePackages already exist: whatever xcodebuild resolved there " ++
                "is replaced under it.\n",
            .{@tagName(outcome)},
        );
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("{\"own\":true}", try tmp.dir.readFileAlloc(io, "wt/DerivedData/SourcePackages/workspace-state.json", arena, .limited(1 << 20)));
    try std.testing.expect(disk.isDirectory(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "SourcePackages", "checkouts", "mine" })));
    try std.testing.expect(!disk.isDirectory(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData", "SourcePackages", "checkouts", "acme-kit" })));
    try std.testing.expect(disk.presence(io, try std.fs.path.join(arena, &.{ wt_root, "DerivedData", ".pfxrun-seed-SourcePackages" })) == .missing);
}
