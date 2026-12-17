const std = @import("std");
const Io = std.Io;

const no_project = [_][]const u8{
    "-help",                   "-usage",                 "-version",            "-showsdks",
    "-license",                "-runFirstLaunch",        "-checkFirstLaunchStatus", "-downloadPlatform",
    "-downloadAllPlatforms",   "-importPlatform",        "-downloadComponent",  "-importComponent",
    "-create-xcframework",     "-exportArchive",         "-exportNotarizedApp",
};

const asking = [_][]const u8{
    "-showBuildSettings", "-showBuildSettingsForIndex", "-list", "-showdestinations",
    "-showTestPlans",     "-resolvePackageDependencies",
};

const building = [_][]const u8{ "build", "build-for-testing", "test", "docbuild" };

const not_building = [_][]const u8{
    "archive",            "clean",               "install",               "installsrc",
    "analyze",            "test-without-building", "-exportLocalizations", "-importLocalizations",
};

const caller_paths = [_][]const u8{
    "-resultBundlePath",  "-resultStreamPath",        "-archivePath",       "-exportPath",
    "-xctestrun",         "-testProductsPath",        "-localizationPath",  "-codesizeProfileOutputDir",
    "-importPath",        "-authenticationKeyPath",   "-test-enumeration-output-path",
};

pub fn isXcodebuild(argv: []const []const u8) bool {
    return argv.len > 0 and std.mem.eql(u8, std.fs.path.basename(argv[0]), "xcodebuild");
}

pub fn needsNoProject(argv: []const []const u8) bool {
    if (!isXcodebuild(argv)) return false;
    for (argv[1..]) |word| {
        for (no_project) |flag| if (std.mem.eql(u8, word, flag)) return true;
    }
    return false;
}

pub fn hasDerivedDataPath(argv: []const []const u8) bool {
    for (argv) |word| {
        if (std.mem.eql(u8, word, "-derivedDataPath") or std.mem.startsWith(u8, word, "-derivedDataPath=")) return true;
    }
    return false;
}

pub const cache_setting = "COMPILATION_CACHE_CAS_PATH";

pub fn setsBuildSetting(argv: []const []const u8, name: []const u8) bool {
    for (argv[@min(argv.len, 1)..]) |word| {
        if (word.len > name.len and std.mem.startsWith(u8, word, name) and word[name.len] == '=') return true;
    }
    return false;
}

pub fn withSharedCache(gpa: std.mem.Allocator, words: []const []const u8, cache: []const u8) ![]const []const u8 {
    if (setsBuildSetting(words, cache_setting)) return words;
    const at = if (words.len >= 3 and std.mem.eql(u8, words[words.len - 2], "-derivedDataPath")) words.len - 2 else words.len;
    const out = try gpa.alloc([]const u8, words.len + 1);
    @memcpy(out[0..at], words[0..at]);
    out[at] = try std.fmt.allocPrint(gpa, "{s}={s}", .{ cache_setting, cache });
    @memcpy(out[at + 1 ..], words[at..]);
    return out;
}

const swift_building = [_][]const u8{ "build", "test", "run" };
const swift_tools = [_][]const u8{ "swift-build", "swift-test", "swift-run" };
const scratch_flags = [_][]const u8{ "--scratch-path", "--build-path" };

fn swiftCommandEnd(argv: []const []const u8) ?usize {
    if (argv.len == 0) return null;
    const tool = std.fs.path.basename(argv[0]);
    if (oneOf(tool, &swift_tools)) return 1;
    if (std.mem.eql(u8, tool, "swift") and argv.len > 1 and oneOf(argv[1], &swift_building)) return 2;
    return null;
}

fn flagValue(argv: []const []const u8, flags: []const []const u8) ?[]const u8 {
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const word = argv[i];
        if (std.mem.eql(u8, word, "--")) return null;
        for (flags) |flag| {
            if (std.mem.eql(u8, word, flag)) return if (i + 1 < argv.len) argv[i + 1] else "";
            if (word.len > flag.len and std.mem.startsWith(u8, word, flag) and word[flag.len] == '=') return word[flag.len + 1 ..];
        }
    }
    return null;
}

pub fn withScratchPath(gpa: std.mem.Allocator, argv: []const []const u8, scratch: []const u8) !?[]const []const u8 {
    const at = swiftCommandEnd(argv) orelse return null;
    if (flagValue(argv, &scratch_flags) != null) return null;
    const out = try gpa.alloc([]const u8, argv.len + 2);
    @memcpy(out[0..at], argv[0..at]);
    out[at] = "--scratch-path";
    out[at + 1] = scratch;
    @memcpy(out[at + 2 ..], argv[at..]);
    return out;
}

pub fn packageDir(gpa: std.mem.Allocator, argv: []const []const u8, cwd: []const u8) ![]const u8 {
    const given = flagValue(argv, &.{"--package-path"}) orelse return cwd;
    if (given.len == 0) return cwd;
    return std.fs.path.resolvePosix(gpa, &.{ cwd, given });
}

fn oneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, word, item)) return true;
    return false;
}

fn mentions(argv: []const []const u8, list: []const []const u8) bool {
    if (!isXcodebuild(argv)) return false;
    for (argv[1..]) |word| if (oneOf(word, list)) return true;
    return false;
}

pub fn onlyAsks(argv: []const []const u8) bool {
    return mentions(argv, &asking);
}

pub fn cleans(argv: []const []const u8) bool {
    return mentions(argv, &.{"clean"});
}

pub fn takesDerivedDataPath(argv: []const []const u8) bool {
    return mentions(argv, &.{ "-scheme", "-testProductsPath", "-xctestrun" });
}

pub fn leavesProducts(argv: []const []const u8) bool {
    if (!isXcodebuild(argv) or needsNoProject(argv)) return false;
    var other = false;
    for (argv[1..]) |word| {
        if (oneOf(word, &building)) return true;
        if (oneOf(word, &not_building)) other = true;
    }
    return !other;
}

pub fn workspaceArg(argv: []const []const u8) ?[]const u8 {
    var project: ?[]const u8 = null;
    var i: usize = 1;
    while (i + 1 < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "-workspace")) return argv[i + 1];
        if (std.mem.eql(u8, argv[i], "-project") and project == null) project = argv[i + 1];
    }
    return project;
}

pub const Stripped = struct {
    argv: []const []const u8,
    derived_data: ?[]const u8 = null,
};

pub fn withoutDerivedDataPath(gpa: std.mem.Allocator, argv: []const []const u8) !Stripped {
    var out: std.ArrayList([]const u8) = .empty;
    var derived_data: ?[]const u8 = null;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const word = argv[i];
        if (i > 0 and std.mem.eql(u8, word, "-derivedDataPath") and i + 1 < argv.len and argv[i + 1].len > 0) {
            i += 1;
            derived_data = argv[i];
            continue;
        }
        if (i > 0 and std.mem.startsWith(u8, word, "-derivedDataPath=") and word.len > "-derivedDataPath=".len) {
            derived_data = word["-derivedDataPath=".len..];
            continue;
        }
        try out.append(gpa, word);
    }
    return .{ .argv = try out.toOwnedSlice(gpa), .derived_data = derived_data };
}

pub const Paths = struct {
    worktree: []const u8,
    src: []const u8,
    caller_cwd: []const u8,
};

pub fn mapPath(gpa: std.mem.Allocator, value: []const u8, from: []const u8, to: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, value, from)) return try gpa.dupe(u8, to);
    if (value.len > from.len and std.mem.startsWith(u8, value, from) and value[from.len] == '/') {
        return try std.fmt.allocPrint(gpa, "{s}{s}", .{ to, value[from.len..] });
    }
    return null;
}

fn mapWord(gpa: std.mem.Allocator, word: []const u8, p: Paths) ![]const u8 {
    if (try mapPath(gpa, word, p.worktree, p.src)) |mapped| return mapped;
    if (std.mem.indexOfScalar(u8, word, '=')) |eq| {
        if (try mapPath(gpa, word[eq + 1 ..], p.worktree, p.src)) |mapped| {
            return std.fmt.allocPrint(gpa, "{s}{s}", .{ word[0 .. eq + 1], mapped });
        }
    }
    return word;
}

fn isCallerPath(word: []const u8) bool {
    for (caller_paths) |flag| if (std.mem.eql(u8, word, flag)) return true;
    return false;
}

fn fromCaller(gpa: std.mem.Allocator, value: []const u8, p: Paths) ![]const u8 {
    if (std.fs.path.isAbsolute(value) or std.mem.eql(u8, value, "-")) return value;
    return std.fs.path.join(gpa, &.{ p.caller_cwd, value });
}

pub fn map(gpa: std.mem.Allocator, argv: []const []const u8, p: Paths, derived_data: ?[]const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const word = argv[i];
        if (derived_data != null and isCallerPath(word) and i + 1 < argv.len) {
            try out.append(gpa, word);
            i += 1;
            try out.append(gpa, try fromCaller(gpa, argv[i], p));
            continue;
        }
        try out.append(gpa, if (i == 0) word else try mapWord(gpa, word, p));
    }
    if (derived_data) |dd| try out.appendSlice(gpa, &.{ "-derivedDataPath", dd });
    return out.toOwnedSlice(gpa);
}

pub fn soleProjectIn(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) ?[]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const name = gpa.dupe(u8, entry.name) catch return null;
        names.append(gpa, name) catch return null;
    }
    return soleProject(names.items);
}

pub fn soleProject(names: []const []const u8) ?[]const u8 {
    var project: ?[]const u8 = null;
    for (names) |name| {
        if (std.mem.endsWith(u8, name, ".xcworkspace")) return null;
        if (!std.mem.endsWith(u8, name, ".xcodeproj")) continue;
        if (project != null) return null;
        project = name[0 .. name.len - ".xcodeproj".len];
    }
    return project;
}

pub fn projectKey(gpa: std.mem.Allocator, argv: []const []const u8, rel_cwd: []const u8, sole_project: ?[]const u8) ![]const u8 {
    var i: usize = 1;
    while (i + 1 < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "-project") or std.mem.eql(u8, argv[i], "-workspace")) {
            const base = std.fs.path.basename(argv[i + 1]);
            const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
            if (stem.len > 0) return sanitize(gpa, stem);
        }
    }
    if (sole_project) |stem| if (stem.len > 0) return sanitize(gpa, stem);
    const trimmed = std.mem.trim(u8, rel_cwd, "/");
    if (trimmed.len == 0) return gpa.dupe(u8, "root");
    return sanitize(gpa, trimmed);
}

fn sanitize(gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
    const out = try gpa.dupe(u8, name);
    for (out) |*c| {
        if (!(std.ascii.isAlphanumeric(c.*) or c.* == '-' or c.* == '_' or c.* == '.')) c.* = '_';
    }
    return out;
}

pub fn label(gpa: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (argv[0..@min(argv.len, 6)], 0..) |word, i| {
        if (i > 0) try out.append(gpa, ' ');
        try out.appendSlice(gpa, word);
    }
    if (out.items.len > 80) out.shrinkRetainingCapacity(80);
    return out.toOwnedSlice(gpa);
}

test "a worktree path in an argument points into the slot, alone or after a flag's equals sign" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p: Paths = .{ .worktree = "/w/ab-1", .src = "/s/App-1/2/src", .caller_cwd = "/w/ab-1" };

    const out = try map(arena, &.{ "swift", "test", "--package-path", "/w/ab-1/Kit", "--scratch-path=/w/ab-1/x", "/w/ab-10/Other", "--filter", "A" }, p, null);
    try std.testing.expectEqualStrings("/s/App-1/2/src/Kit", out[3]);
    try std.testing.expectEqualStrings("--scratch-path=/s/App-1/2/src/x", out[4]);
    if (!std.mem.eql(u8, out[5], "/w/ab-10/Other")) {
        std.debug.print("a sibling worktree whose path merely starts with this one's was mapped into the slot: {s}\n", .{out[5]});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 8), out.len);
}

test "xcodebuild gets the slot's build data last, and its output paths stay where the caller asked" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p: Paths = .{ .worktree = "/w/ab-1", .src = "/s/1/src", .caller_cwd = "/w/ab-1/App" };

    const out = try map(arena, &.{
        "xcodebuild", "-project", "/w/ab-1/App/App.xcodeproj", "-resultBundlePath", "out.xcresult", "-scheme", "App", "build",
    }, p, "/s/1/DerivedData/App");
    try std.testing.expectEqualStrings("/s/1/src/App/App.xcodeproj", out[2]);
    try std.testing.expectEqualStrings("/w/ab-1/App/out.xcresult", out[4]);
    try std.testing.expectEqualStrings("-derivedDataPath", out[out.len - 2]);
    try std.testing.expectEqualStrings("/s/1/DerivedData/App", out[out.len - 1]);
}

test "an xcodebuild in a slot shares the repository's compilation cache, and a cache path of the caller's own wins" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const shared = try withSharedCache(arena, &.{ "xcodebuild", "-scheme", "App", "build", "-derivedDataPath", "/s/1/DerivedData/App" }, "/s/CompilationCache.noindex");
    try std.testing.expectEqualStrings("COMPILATION_CACHE_CAS_PATH=/s/CompilationCache.noindex", shared[4]);
    if (!std.mem.eql(u8, shared[shared.len - 2], "-derivedDataPath")) {
        std.debug.print("the cache setting pushed -derivedDataPath off the end of the command: {s}\n", .{shared[shared.len - 2]});
        return error.TestUnexpectedResult;
    }

    const own: []const []const u8 = &.{ "xcodebuild", "COMPILATION_CACHE_CAS_PATH=/mine", "build", "-derivedDataPath", "/s/1/DerivedData/App" };
    const kept = try withSharedCache(arena, own, "/s/CompilationCache.noindex");
    if (kept.len != own.len) {
        std.debug.print("a caller that names its own cache got a second one, and xcodebuild takes whichever comes last\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(!setsBuildSetting(&.{ "xcodebuild", "COMPILATION_CACHE_CAS_PATHX=/x" }, cache_setting));
    try std.testing.expect(!setsBuildSetting(&.{"COMPILATION_CACHE_CAS_PATH=/x"}, cache_setting));
}

test "each project in a slot keeps its own build data, named after the project or the folder it builds in" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("Acme", try projectKey(arena, &.{ "xcodebuild", "-project", "Acme.xcodeproj", "build" }, "", null));
    try std.testing.expectEqualStrings("Kit", try projectKey(arena, &.{ "xcodebuild", "-scheme", "Kit", "test" }, "Kit", null));
    try std.testing.expectEqualStrings("Pkg_Sub", try projectKey(arena, &.{ "xcodebuild", "test" }, "/Pkg/Sub/", null));
    try std.testing.expectEqualStrings("root", try projectKey(arena, &.{ "xcodebuild", "build" }, "", null));
}

test "flags that need no project run without a slot, and a caller's own build data is noticed" {
    try std.testing.expect(needsNoProject(&.{ "xcodebuild", "-version" }));
    try std.testing.expect(!needsNoProject(&.{ "xcodebuild", "-list" }));
    try std.testing.expect(!needsNoProject(&.{ "swift", "-version" }));
    try std.testing.expect(hasDerivedDataPath(&.{ "xcodebuild", "-derivedDataPath", "dd", "build" }));
    try std.testing.expect(!hasDerivedDataPath(&.{ "xcodebuild", "build" }));
}

test "an xcodebuild leaves products when it builds, or names no action, and not when it only archives, cleans or tests what is built" {
    const leaving = [_][]const []const u8{
        &.{ "xcodebuild", "-scheme", "App" },
        &.{ "/usr/bin/xcodebuild", "-scheme", "App", "build" },
        &.{ "xcodebuild", "-scheme", "App", "test" },
        &.{ "xcodebuild", "-scheme", "App", "build-for-testing" },
        &.{ "xcodebuild", "-scheme", "App", "clean", "build" },
    };
    for (leaving) |argv| try std.testing.expect(leavesProducts(argv));
    const none = [_][]const []const u8{
        &.{ "xcodebuild", "-scheme", "App", "archive", "-archivePath", "out.xcarchive" },
        &.{ "xcodebuild", "-scheme", "App", "clean" },
        &.{ "xcodebuild", "-scheme", "App", "test-without-building" },
        &.{ "xcodebuild", "-exportLocalizations", "-localizationPath", "loc" },
        &.{ "xcodebuild", "-version" },
        &.{ "swift", "build" },
    };
    for (none) |argv| if (leavesProducts(argv)) {
        std.debug.print("{s} {s} was taken to leave products, so a run that succeeded would exit 115 when the slot has none\n", .{ argv[0], argv[argv.len - 1] });
        return error.TestUnexpectedResult;
    };
}

test "a call that only asks, and one that cleans, are told apart from a build" {
    try std.testing.expect(onlyAsks(&.{ "xcodebuild", "-project", "Acme.xcodeproj", "-showBuildSettings", "-json" }));
    try std.testing.expect(onlyAsks(&.{ "xcodebuild", "-list" }));
    try std.testing.expect(onlyAsks(&.{ "xcodebuild", "-resolvePackageDependencies" }));
    if (onlyAsks(&.{ "xcodebuild", "-scheme", "App", "-showBuildTimingSummary", "build" })) {
        std.debug.print("a build with -showBuildTimingSummary was taken for a question, so it would never run in a slot\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(cleans(&.{ "xcodebuild", "-scheme", "App", "clean", "build" }));
    try std.testing.expect(!cleans(&.{ "xcodebuild", "-scheme", "App", "build" }));
}

test "xcodebuild takes a -derivedDataPath only beside a scheme or a test bundle to run" {
    try std.testing.expect(takesDerivedDataPath(&.{ "xcodebuild", "-scheme", "App", "build" }));
    try std.testing.expect(takesDerivedDataPath(&.{ "xcodebuild", "-xctestrun", "App.xctestrun", "test-without-building" }));
    try std.testing.expect(takesDerivedDataPath(&.{ "xcodebuild", "-testProductsPath", "App.xctestproducts", "test-without-building" }));
    if (takesDerivedDataPath(&.{ "xcodebuild", "-target", "App", "build" })) {
        std.debug.print("a build of targets was taken to accept -derivedDataPath; xcodebuild refuses it, so the build fails in a slot\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(!takesDerivedDataPath(&.{ "xcodebuild", "build" }));
}

test "the workspace named on the command line wins over the project, and a missing value names neither" {
    try std.testing.expectEqualStrings("Acme.xcworkspace", workspaceArg(&.{ "xcodebuild", "-project", "Acme.xcodeproj", "-workspace", "Acme.xcworkspace" }).?);
    try std.testing.expectEqualStrings("../Acme.xcodeproj", workspaceArg(&.{ "xcodebuild", "-project", "../Acme.xcodeproj", "build" }).?);
    try std.testing.expect(workspaceArg(&.{ "xcodebuild", "-scheme", "App", "-project" }) == null);
}

test "a caller's own build data is taken off the call in either spelling, and the rest keeps its order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const spaced = try withoutDerivedDataPath(arena, &.{ "xcodebuild", "-scheme", "App", "-derivedDataPath", "out", "build" });
    try std.testing.expectEqualStrings("out", spaced.derived_data.?);
    try std.testing.expectEqual(@as(usize, 4), spaced.argv.len);
    try std.testing.expectEqualStrings("build", spaced.argv[3]);
    try std.testing.expect(!hasDerivedDataPath(spaced.argv));

    const joined = try withoutDerivedDataPath(arena, &.{ "xcodebuild", "-derivedDataPath=/x/dd", "build" });
    try std.testing.expectEqualStrings("/x/dd", joined.derived_data.?);
    try std.testing.expectEqual(@as(usize, 2), joined.argv.len);

    const dangling = try withoutDerivedDataPath(arena, &.{ "xcodebuild", "build", "-derivedDataPath" });
    if (dangling.derived_data != null or !hasDerivedDataPath(dangling.argv)) {
        std.debug.print("a -derivedDataPath with no folder after it was dropped, so xcodebuild never reports the mistake\n", .{});
        return error.TestUnexpectedResult;
    }
}

fn expectOneFolder(sole_project: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const named = try projectKey(arena, &.{ "xcodebuild", "-project", "App.xcodeproj", "-scheme", "App", "build" }, "", sole_project);
    const implied = try projectKey(arena, &.{ "xcodebuild", "-scheme", "App", "build" }, "", sole_project);
    if (!std.mem.eql(u8, named, implied)) {
        std.debug.print(
            \\
            \\one project got two build-data folders in a slot:
            \\  with -project:    {s}
            \\  without -project: {s}
            \\  cost:             a build without -project starts cold and keeps a second full copy of the build data
            \\
        , .{ named, implied });
        return error.ProjectSplitAcrossFolders;
    }
}

test "xcodebuild without -project builds into the same folder as -project naming the one project beside it" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "App.xcodeproj");
    try tmp.dir.createDirPath(io, "Core");
    try tmp.dir.writeFile(io, .{ .sub_path = "Package.swift", .data = "" });
    try expectOneFolder(soleProjectIn(arena, io, tmp.dir));
}

test "a folder with no project, two projects or a workspace keeps the folder-name fallback" {
    try std.testing.expectEqualStrings("App", soleProject(&.{ "README.md", "App.xcodeproj" }) orelse "");
    try std.testing.expect(soleProject(&.{ "Package.swift", "Sources" }) == null);
    try std.testing.expect(soleProject(&.{ "App.xcodeproj", "Other.xcodeproj" }) == null);
    try std.testing.expect(soleProject(&.{ "App.xcodeproj", "App.xcworkspace" }) == null);
}

test "a swift build, test or run in a slot builds into the slot's one SwiftPM folder, put right after the subcommand" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = (try withScratchPath(arena, &.{ "swift", "test", "--package-path", "/s/1/src/Kit", "--filter", "A" }, "/s/1/SwiftPM")).?;
    const want: []const []const u8 = &.{ "swift", "test", "--scratch-path", "/s/1/SwiftPM", "--package-path", "/s/1/src/Kit", "--filter", "A" };
    try std.testing.expectEqual(want.len, out.len);
    for (want, out) |w, o| try std.testing.expectEqualStrings(w, o);

    const tool = (try withScratchPath(arena, &.{ "/usr/bin/swift-build", "-c", "release" }, "/s/1/SwiftPM")).?;
    try std.testing.expectEqualStrings("--scratch-path", tool[1]);
    try std.testing.expectEqualStrings("-c", tool[3]);

    const run = (try withScratchPath(arena, &.{ "swift", "run", "Tool", "--", "--scratch-path", "x" }, "/s/1/SwiftPM")).?;
    if (!std.mem.eql(u8, run[2], "--scratch-path") or !std.mem.eql(u8, run[3], "/s/1/SwiftPM")) {
        std.debug.print("an argument after -- belongs to the program swift run starts, yet it kept the package's build out of the slot's folder\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "a swift command that names its own build folder, or builds nothing, keeps its arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const own = [_][]const []const u8{
        &.{ "swift", "build", "--scratch-path", "/mine" },
        &.{ "swift", "test", "--scratch-path=/mine" },
        &.{ "swift", "build", "--build-path", "/mine" },
        &.{ "swift-test", "--build-path=/mine" },
    };
    for (own) |argv| if (try withScratchPath(arena, argv, "/s/1/SwiftPM")) |out| {
        std.debug.print("a caller's own build folder got a second one beside it, and SwiftPM takes the last: {s}\n", .{out[2]});
        return error.TestUnexpectedResult;
    };
    const other = [_][]const []const u8{
        &.{ "swift", "package", "resolve" },
        &.{ "swift", "--version" },
        &.{"swift"},
        &.{ "xcodebuild", "build" },
        &.{ "swiftc", "x.swift" },
    };
    for (other) |argv| try std.testing.expect(try withScratchPath(arena, argv, "/s/1/SwiftPM") == null);
}

test "the package a swift command builds is its --package-path, read from the folder it runs in, or that folder" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("/s/1/src/Kit", try packageDir(arena, &.{ "swift", "test", "--package-path", "/s/1/src/Kit" }, "/s/1/src/App"));
    try std.testing.expectEqualStrings("/s/1/src/Kit", try packageDir(arena, &.{ "swift", "test", "--package-path=../Kit" }, "/s/1/src/App"));
    try std.testing.expectEqualStrings("/s/1/src/App", try packageDir(arena, &.{ "swift", "build" }, "/s/1/src/App"));
}
