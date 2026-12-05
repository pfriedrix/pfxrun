const std = @import("std");
const Io = std.Io;
const disk = @import("../disk.zig");
const exec = @import("../exec.zig");
const plist = @import("plist.zig");

pub const Location = union(enum) {
    standard,
    relative: []const u8,
};

pub const Inherited = enum { copied, absent, present, not_relative };

pub fn user(environ: *const std.process.Environ.Map) ?[]const u8 {
    for ([_][]const u8{ "USER", "LOGNAME" }) |key| {
        const value = environ.get(key) orelse continue;
        if (value.len == 0 or std.mem.indexOfScalar(u8, value, '/') != null) continue;
        return value;
    }
    return null;
}

pub fn path(gpa: std.mem.Allocator, workspace_path: []const u8, user_name: []const u8) ![]const u8 {
    const container = if (std.mem.endsWith(u8, workspace_path, ".xcworkspace"))
        workspace_path
    else
        try std.fs.path.join(gpa, &.{ workspace_path, "project.xcworkspace" });
    const folder = try std.fmt.allocPrint(gpa, "{s}.xcuserdatad", .{user_name});
    return std.fs.path.join(gpa, &.{ container, "xcuserdata", folder, "WorkspaceSettings.xcsettings" });
}

pub fn inherit(gpa: std.mem.Allocator, io: Io, from_workspace: []const u8, to_workspace: []const u8, user_name: []const u8) !Inherited {
    const cwd = Io.Dir.cwd();
    const source = try path(gpa, from_workspace, user_name);
    const data = cwd.readFileAlloc(io, source, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .absent,
        else => return err,
    };
    const text = try asXml(gpa, io, source, data);
    if (try locate(gpa, text, to_workspace) != .relative) return .not_relative;

    const destination = try path(gpa, to_workspace, user_name);
    try cwd.createDirPath(io, std.fs.path.dirname(destination).?);
    cwd.writeFile(io, .{ .sub_path = destination, .data = data, .flags = .{ .exclusive = true } }) catch |err| switch (err) {
        error.PathAlreadyExists => return .present,
        else => return err,
    };
    return .copied;
}

pub fn derivedData(gpa: std.mem.Allocator, io: Io, workspace_path: []const u8, user_name: ?[]const u8) !Location {
    const settings = try path(gpa, workspace_path, user_name orelse return .standard);
    const raw = Io.Dir.cwd().readFileAlloc(io, settings, gpa, .limited(1 << 20)) catch return .standard;
    return locate(gpa, asXml(gpa, io, settings, raw) catch return .standard, workspace_path);
}

fn asXml(gpa: std.mem.Allocator, io: Io, file: []const u8, raw: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, raw, "bplist")) return raw;
    return exec.capture(gpa, io, &.{ "plutil", "-convert", "xml1", "-o", "-", file }, null);
}

pub fn locate(gpa: std.mem.Allocator, xml: []const u8, workspace_path: []const u8) !Location {
    const style = plist.string(gpa, xml, "DerivedDataLocationStyle") orelse return .standard;
    if (!std.mem.eql(u8, style, "WorkspaceRelativePath")) return .standard;
    const custom = plist.string(gpa, xml, "DerivedDataCustomLocation") orelse return .standard;
    if (std.fs.path.isAbsolute(custom)) return .standard;
    const base = std.fs.path.dirname(workspace_path) orelse return .standard;
    return .{ .relative = try std.fs.path.resolvePosix(gpa, &.{ base, custom }) };
}

pub fn settingsXml(gpa: std.mem.Allocator, style: []const u8, custom: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\    <key>BuildLocationStyle</key>
        \\    <string>UseAppPreferences</string>
        \\    <key>DerivedDataCustomLocation</key>
        \\    <string>{s}</string>
        \\    <key>DerivedDataLocationStyle</key>
        \\    <string>{s}</string>
        \\</dict>
        \\</plist>
        \\
    , .{ custom, style });
}

pub fn write(arena: std.mem.Allocator, io: Io, workspace: []const u8, user_name: []const u8, style: []const u8, custom: []const u8) !void {
    const file = try path(arena, workspace, user_name);
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(file).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = try settingsXml(arena, style, custom) });
}

test "the settings live in the user's own xcuserdata, inside a project's embedded workspace or a standalone one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "/x/App/Acme.xcodeproj/project.xcworkspace/xcuserdata/me.xcuserdatad/WorkspaceSettings.xcsettings",
        try path(arena, "/x/App/Acme.xcodeproj", "me"),
    );
    try std.testing.expectEqualStrings(
        "/x/App/Acme.xcworkspace/xcuserdata/me.xcuserdatad/WorkspaceSettings.xcsettings",
        try path(arena, "/x/App/Acme.xcworkspace", "me"),
    );

    var environ: std.process.Environ.Map = .init(arena);
    try std.testing.expect(user(&environ) == null);
    try environ.put("LOGNAME", "fallback");
    try std.testing.expectEqualStrings("fallback", user(&environ).?);
    try environ.put("USER", "me");
    try std.testing.expectEqualStrings("me", user(&environ).?);
}

test "a workspace-relative DerivedData is that location under the folder holding the project, and nothing else is" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = "/x/App/Acme.xcodeproj";

    const relative = try locate(arena, try settingsXml(arena, "WorkspaceRelativePath", "DerivedData"), workspace);
    if (relative != .relative or !std.mem.eql(u8, relative.relative, "/x/App/DerivedData")) {
        std.debug.print(
            "a WorkspaceRelativePath of DerivedData did not resolve to /x/App/DerivedData: the packages are " ++
                "seeded into a folder Xcode never opens, and the worktree downloads every package anyway.\n",
            .{},
        );
        return error.TestUnexpectedResult;
    }
    const up = try locate(arena, try settingsXml(arena, "WorkspaceRelativePath", "../Shared/DD"), workspace);
    try std.testing.expectEqualStrings("/x/Shared/DD", up.relative);

    const standard = [_][]const u8{
        try settingsXml(arena, "Default", "DerivedData"),
        try settingsXml(arena, "UseAppPreferences", "DerivedData"),
        try settingsXml(arena, "AbsolutePath", "/Volumes/Build/DD"),
        try settingsXml(arena, "WorkspaceRelativePath", ""),
        try settingsXml(arena, "WorkspaceRelativePath", "/Volumes/Build/DD"),
        "<plist><dict><key>BuildLocationStyle</key><string>UseAppPreferences</string></dict></plist>",
    };
    for (standard) |xml| {
        const got = try locate(arena, xml, workspace);
        if (got != .standard) {
            std.debug.print(
                "settings that do not name a workspace-relative folder resolved to {s}: pfxrun would seed a " ++
                    "folder Xcode keeps nowhere near it.\n{s}\n",
                .{ got.relative, xml },
            );
            return error.TestUnexpectedResult;
        }
    }
}

test "a worktree inherits the main checkout's workspace settings byte for byte, and reads them the same way" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/Acme.xcodeproj");
    try tmp.dir.createDirPath(io, "wt/Acme.xcodeproj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const main_ws = try std.fs.path.join(arena, &.{ base, "main", "Acme.xcodeproj" });
    const wt_ws = try std.fs.path.join(arena, &.{ base, "wt", "Acme.xcodeproj" });

    const settings = try settingsXml(arena, "WorkspaceRelativePath", "DerivedData");
    try write(arena, io, main_ws, "me", "WorkspaceRelativePath", "DerivedData");

    try std.testing.expectEqual(Inherited.copied, try inherit(arena, io, main_ws, wt_ws, "me"));
    const copied = Io.Dir.cwd().readFileAlloc(io, try path(arena, wt_ws, "me"), arena, .limited(1 << 20)) catch {
        std.debug.print(
            "the worktree has no WorkspaceSettings.xcsettings after inheriting: Xcode builds it into " ++
                "~/Library, a second DerivedData per worktree that pfxrun prepare was supposed to prevent.\n",
            .{},
        );
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(settings, copied);

    const location = try derivedData(arena, io, wt_ws, "me");
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ base, "wt", "DerivedData" }), location.relative);
    try std.testing.expect(try derivedData(arena, io, wt_ws, "someone-else") == .standard);
    try std.testing.expect(try derivedData(arena, io, wt_ws, null) == .standard);
}

test "a main checkout with no workspace settings leaves the worktree's xcuserdata untouched" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/Acme.xcodeproj");
    try tmp.dir.createDirPath(io, "wt/Acme.xcodeproj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const main_ws = try std.fs.path.join(arena, &.{ base, "main", "Acme.xcodeproj" });
    const wt_ws = try std.fs.path.join(arena, &.{ base, "wt", "Acme.xcodeproj" });

    try std.testing.expectEqual(Inherited.absent, try inherit(arena, io, main_ws, wt_ws, "me"));
    if (disk.presence(io, try std.fs.path.join(arena, &.{ wt_ws, "project.xcworkspace" })) != .missing) {
        std.debug.print(
            "with nothing to inherit, pfxrun still created folders inside the worktree's project: preparing " ++
                "a repository without workspace settings must change nothing Xcode reads.\n",
            .{},
        );
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(try derivedData(arena, io, wt_ws, "me") == .standard);
}

test "settings already in the worktree are kept, never overwritten by the main checkout's" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const main_ws = try std.fs.path.join(arena, &.{ base, "main", "Acme.xcworkspace" });
    const wt_ws = try std.fs.path.join(arena, &.{ base, "wt", "Acme.xcworkspace" });

    try write(arena, io, main_ws, "me", "WorkspaceRelativePath", "DerivedData");
    try write(arena, io, wt_ws, "me", "Default", "");
    const own = try settingsXml(arena, "Default", "");

    try std.testing.expectEqual(Inherited.present, try inherit(arena, io, main_ws, wt_ws, "me"));
    const kept = try Io.Dir.cwd().readFileAlloc(io, try path(arena, wt_ws, "me"), arena, .limited(1 << 20));
    std.testing.expectEqualStrings(own, kept) catch |err| {
        std.debug.print(
            "the worktree's own workspace settings were replaced by the main checkout's: whatever was " ++
                "chosen for that worktree in Xcode is silently undone by pfxrun prepare.\n",
            .{},
        );
        return err;
    };
}

test "settings that do not keep DerivedData workspace-relative stay in the main checkout, so the worktree builds where it did before" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_][2][]const u8{
        .{ "AbsolutePath", "/Volumes/Build/DD" },
        .{ "WorkspaceRelativePath", "/Volumes/Build/DD" },
        .{ "WorkspaceRelativePath", "" },
        .{ "Default", "DerivedData" },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "wt/Acme.xcodeproj");
        const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
        const main_ws = try std.fs.path.join(arena, &.{ base, "main", "Acme.xcodeproj" });
        const wt_ws = try std.fs.path.join(arena, &.{ base, "wt", "Acme.xcodeproj" });
        try write(arena, io, main_ws, "me", case[0], case[1]);

        const got = try inherit(arena, io, main_ws, wt_ws, "me");
        if (got != .not_relative or disk.presence(io, try std.fs.path.join(arena, &.{ wt_ws, "project.xcworkspace" })) != .missing) {
            std.debug.print(
                "a {s} setting of \"{s}\" was carried into the worktree ({s}): its DerivedData moves to a folder " ++
                    "pfxrun prepare does not seed and pfxrun forget never reclaims.\n",
                .{ case[0], case[1], @tagName(got) },
            );
            return error.TestUnexpectedResult;
        }
    }
}

test "a workspace-relative setting Xcode saved as a binary plist is still carried, byte for byte" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "wt/Acme.xcodeproj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const main_ws = try std.fs.path.join(arena, &.{ base, "main", "Acme.xcodeproj" });
    const wt_ws = try std.fs.path.join(arena, &.{ base, "wt", "Acme.xcodeproj" });

    try write(arena, io, main_ws, "me", "WorkspaceRelativePath", "DerivedData");
    const main_file = try path(arena, main_ws, "me");
    _ = try exec.capture(arena, io, &.{ "plutil", "-convert", "binary1", main_file }, null);
    const binary = try Io.Dir.cwd().readFileAlloc(io, main_file, arena, .limited(1 << 20));
    try std.testing.expect(std.mem.startsWith(u8, binary, "bplist"));

    const got = try inherit(arena, io, main_ws, wt_ws, "me");
    if (got != .copied) {
        std.debug.print(
            "a binary WorkspaceSettings.xcsettings set to WorkspaceRelativePath was not carried ({s}): the worktree " ++
                "builds into Xcode's DerivedData root instead of keeping its build data inside itself.\n",
            .{@tagName(got)},
        );
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualSlices(u8, binary, try Io.Dir.cwd().readFileAlloc(io, try path(arena, wt_ws, "me"), arena, .limited(1 << 20)));
}
