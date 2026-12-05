const std = @import("std");
const Io = std.Io;
const exec = @import("../exec.zig");
const parser = @import("../sim/plist.zig");

pub fn string(arena: std.mem.Allocator, text: []const u8, key: []const u8) ?[]const u8 {
    const root = parser.parse(arena, text) catch return null;
    if (root != .object) return null;
    const value = root.object.get(key) orelse return null;
    if (value != .string) return null;
    const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

pub fn xml(arena: std.mem.Allocator, io: Io, path: []const u8) ?[]const u8 {
    const raw = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch return null;
    if (!std.mem.startsWith(u8, raw, "bplist")) return raw;
    return exec.capture(arena, io, &.{ "plutil", "-convert", "xml1", "-o", "-", path }, null) catch null;
}

pub fn document(arena: std.mem.Allocator, key: []const u8, value: []const u8) std.mem.Allocator.Error![]u8 {
    var escaped: std.ArrayList(u8) = .empty;
    for (value) |c| switch (c) {
        '&' => try escaped.appendSlice(arena, "&amp;"),
        '<' => try escaped.appendSlice(arena, "&lt;"),
        '>' => try escaped.appendSlice(arena, "&gt;"),
        else => try escaped.append(arena, c),
    };
    return std.fmt.allocPrint(arena,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\    <key>{s}</key>
        \\    <string>{s}</string>
        \\</dict>
        \\</plist>
        \\
    , .{ key, escaped.items });
}

test "a key names its own string, with entities read back as the characters they stand for" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        \\<plist><dict>
        \\<key>LastAccessedDate</key>
        \\<date>2026-11-01T09:00:00Z</date>
        \\<key>WorkspacePath</key>
        \\<string>/Users/me/src/App &amp; Co/Acme.xcodeproj</string>
        \\</dict></plist>
    ;
    try std.testing.expectEqualStrings("/Users/me/src/App & Co/Acme.xcodeproj", string(arena, text, "WorkspacePath").?);
    try std.testing.expect(string(arena, text, "Other") == null);
}

test "a key answered by something other than a string, an empty string or text that is no plist is no value" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(string(arena, "<plist><dict><key>Flag</key><true/></dict></plist>", "Flag") == null);
    try std.testing.expect(string(arena, "<plist><dict><key>V</key><string>  </string></dict></plist>", "V") == null);
    try std.testing.expect(string(arena, "<key>WorkspacePath</key><string>/nope</string>", "WorkspacePath") == null);
}

test "a one-key document reads back as the value it was written with, whatever characters the value holds" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const value = "/Users/me/src/A<B> & C/Acme.xcodeproj";
    try std.testing.expectEqualStrings(value, string(arena, try document(arena, "WorkspacePath", value), "WorkspacePath").?);
}
