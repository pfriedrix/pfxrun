const std = @import("std");

const git_repo_vars = [_][]const u8{
    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CONFIG",           "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",                 "GIT_OBJECT_DIRECTORY", "GIT_DIR",
    "GIT_WORK_TREE",                    "GIT_IMPLICIT_WORK_TREE", "GIT_GRAFT_FILE",
    "GIT_INDEX_FILE",                   "GIT_NO_REPLACE_OBJECTS", "GIT_REPLACE_REF_BASE",
    "GIT_PREFIX",                       "GIT_SHALLOW_FILE",     "GIT_COMMON_DIR",
};

const session_vars = [_][]const u8{
    "OLDPWD",           "SHLVL",                "_",                  "TERM_SESSION_ID",
    "ITERM_SESSION_ID", "SECURITYSESSIONID",    "Apple_PubSub_Socket_Render", "TMUX",
    "TMUX_PANE",        "WINDOWID",             "TERM_PROGRAM",       "TERM_PROGRAM_VERSION",
    "LC_TERMINAL",      "LC_TERMINAL_VERSION",  "XPC_FLAGS",          "XPC_SERVICE_NAME",
    "__CFBundleIdentifier", "SSH_TTY",          "SSH_CLIENT",         "SSH_CONNECTION",
    "STY",              "COLORTERM",
};

const session_prefixes = [_][]const u8{
    "CLAUDE_",  "CLAUDECODE", "CODEX_",  "CURSOR_",   "ZMX_",      "GHOSTTY_",
    "VSCODE_",  "WARP_",      "KITTY_",  "WEZTERM_",  "ALACRITTY_", "ZED_",
};

fn isGitRepoVar(name: []const u8) bool {
    for (git_repo_vars) |v| if (std.mem.eql(u8, v, name)) return true;
    return false;
}

fn isSessionVar(name: []const u8) bool {
    for (session_vars) |v| if (std.mem.eql(u8, v, name)) return true;
    for (session_prefixes) |p| if (std.mem.startsWith(u8, name, p)) return true;
    return false;
}

pub fn forGit(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) !std.process.Environ.Map {
    var out: std.process.Environ.Map = .init(gpa);
    var it = environ.iterator();
    while (it.next()) |entry| {
        if (isGitRepoVar(entry.key_ptr.*)) continue;
        try out.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    return out;
}

pub fn forCommand(
    gpa: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    cwd: []const u8,
    derived_data: []const u8,
) !std.process.Environ.Map {
    var out: std.process.Environ.Map = .init(gpa);
    var it = environ.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (isGitRepoVar(name) or isSessionVar(name)) continue;
        if (std.mem.eql(u8, name, "PWD") or std.mem.startsWith(u8, name, "PFXRUN_SLOT_")) continue;
        try out.put(name, entry.value_ptr.*);
    }
    try out.put("PWD", cwd);
    try out.put("PFXRUN_SLOT_DERIVED_DATA", derived_data);
    return out;
}

test "the environment a build sees is the same from any terminal, session or worktree" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var first: std.process.Environ.Map = .init(arena);
    try first.put("PATH", "/usr/bin");
    try first.put("KEEP_ME", "1");
    try first.put("PWD", "/w/ab-1");
    try first.put("OLDPWD", "/w");
    try first.put("TERM_SESSION_ID", "w0t0p0:AAA");
    try first.put("CLAUDE_CODE_SESSION_ID", "s-1");
    try first.put("CLAUDECODE", "1");
    try first.put("ZMX_SESSION", "ab-1");
    try first.put("GIT_DIR", "/w/ab-1/.git");

    var second: std.process.Environ.Map = .init(arena);
    try second.put("PATH", "/usr/bin");
    try second.put("KEEP_ME", "1");
    try second.put("PWD", "/w/ab-2/App");
    try second.put("TERM_SESSION_ID", "w1t0p0:BBB");
    try second.put("CLAUDE_CODE_SESSION_ID", "s-2");
    try second.put("GHOSTTY_RESOURCES_DIR", "/x");
    try second.put("SHLVL", "3");

    const a = try forCommand(arena, &first, "/slots/App-1/1/src", "/slots/App-1/1/DerivedData/App");
    const b = try forCommand(arena, &second, "/slots/App-1/1/src", "/slots/App-1/1/DerivedData/App");
    try std.testing.expectEqual(a.count(), b.count());
    var it = a.iterator();
    while (it.next()) |entry| {
        const other = b.get(entry.key_ptr.*) orelse {
            std.debug.print("{s} reaches one build and not the other: Xcode hashes the environment into its " ++
                "build plan and would re-plan every worktree\n", .{entry.key_ptr.*});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(entry.value_ptr.*, other);
    }
    try std.testing.expectEqualStrings("1", a.get("KEEP_ME").?);
    try std.testing.expectEqualStrings("/slots/App-1/1/src", a.get("PWD").?);
    try std.testing.expect(a.get("GIT_DIR") == null);
}

test "git run for the slot never follows a repository a hook exported" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("GIT_DIR", "/elsewhere/.git");
    try environ.put("GIT_INDEX_FILE", "/elsewhere/.git/index");
    try environ.put("TERM_SESSION_ID", "kept for git");
    const env = try forGit(arena, &environ);
    try std.testing.expect(env.get("GIT_DIR") == null);
    try std.testing.expect(env.get("GIT_INDEX_FILE") == null);
    try std.testing.expect(env.get("TERM_SESSION_ID") != null);
}
