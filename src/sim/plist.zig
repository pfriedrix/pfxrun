const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const json = @import("json.zig");

pub const Error = error{Malformed} || Allocator.Error;

const max_depth = 32;

const document_header =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
    "<plist version=\"1.0\">\n<dict>\n";

pub fn document(arena: Allocator, object: std.json.ObjectMap) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writeEntries(&out.writer, object) catch |err| switch (err) {
        error.Malformed => return error.Malformed,
        else => return error.OutOfMemory,
    };
    return out.written();
}

fn writeEntries(w: *std.Io.Writer, object: std.json.ObjectMap) (std.Io.Writer.Error || error{Malformed})!void {
    try w.writeAll(document_header);
    var entries = json.sorted(object);
    while (entries.next()) |entry| {
        try w.writeAll("<key>");
        try writeEscaped(w, entry.key);
        try w.writeAll("</key>");
        try writeValue(w, entry.value);
        try w.writeByte('\n');
    }
    try w.writeAll("</dict>\n</plist>\n");
}

fn writeEscaped(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |byte| switch (byte) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&apos;"),
        else => try w.writeByte(byte),
    };
}

fn writeValue(w: *std.Io.Writer, value: Value) (std.Io.Writer.Error || error{Malformed})!void {
    switch (value) {
        .null => return error.Malformed,
        .bool => |b| try w.writeAll(if (b) "<true/>" else "<false/>"),
        .integer => |number| try w.print("<integer>{d}</integer>", .{number}),
        .float => |number| try w.print("<real>{d}</real>", .{number}),
        .number_string => |digits| try w.print("<real>{s}</real>", .{digits}),
        .string => |text| {
            try w.writeAll("<string>");
            try writeEscaped(w, text);
            try w.writeAll("</string>");
        },
        .array => |array| {
            if (array.items.len == 0) return w.writeAll("<array/>");
            try w.writeAll("<array>");
            for (array.items) |item| try writeValue(w, item);
            try w.writeAll("</array>");
        },
        .object => |object| {
            if (object.count() == 0) return w.writeAll("<dict/>");
            try w.writeAll("<dict>");
            var entries = json.sorted(object);
            while (entries.next()) |entry| {
                try w.writeAll("<key>");
                try writeEscaped(w, entry.key);
                try w.writeAll("</key>");
                try writeValue(w, entry.value);
            }
            try w.writeAll("</dict>");
        },
    }
}

pub fn parse(arena: Allocator, text: []const u8) Error!Value {
    var parser: Parser = .{ .arena = arena, .text = text };
    try parser.prolog();
    const open = try parser.tag();
    if (open.closing or !std.mem.eql(u8, open.name, "plist")) return error.Malformed;
    if (open.empty) return error.Malformed;
    const root = try parser.value(0);
    try parser.close("plist");
    parser.skipMisc();
    if (parser.index != text.len) return error.Malformed;
    return root;
}

const Tag = struct {
    name: []const u8,
    closing: bool,
    empty: bool,
};

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    index: usize = 0,

    fn prolog(self: *Parser) Error!void {
        self.skipMisc();
        if (self.index >= self.text.len or self.text[self.index] != '<') return error.Malformed;
    }

    fn skipMisc(self: *Parser) void {
        while (true) {
            self.skipSpace();
            const rest = self.text[self.index..];
            const end = if (std.mem.startsWith(u8, rest, "<?"))
                std.mem.indexOf(u8, rest, "?>")
            else if (std.mem.startsWith(u8, rest, "<!--"))
                std.mem.indexOf(u8, rest, "-->")
            else if (std.mem.startsWith(u8, rest, "<!"))
                std.mem.indexOfScalar(u8, rest, '>')
            else
                return;
            const stop = end orelse return;
            const length: usize = if (std.mem.startsWith(u8, rest, "<!--")) 3 else if (std.mem.startsWith(u8, rest, "<?")) 2 else 1;
            self.index += stop + length;
        }
    }

    fn skipSpace(self: *Parser) void {
        while (self.index < self.text.len and std.ascii.isWhitespace(self.text[self.index])) self.index += 1;
    }

    fn tag(self: *Parser) Error!Tag {
        self.skipMisc();
        if (self.index >= self.text.len or self.text[self.index] != '<') return error.Malformed;
        const end = std.mem.indexOfScalarPos(u8, self.text, self.index, '>') orelse return error.Malformed;
        var inner = self.text[self.index + 1 .. end];
        self.index = end + 1;
        const closing = inner.len > 0 and inner[0] == '/';
        if (closing) inner = inner[1..];
        const empty = inner.len > 0 and inner[inner.len - 1] == '/';
        if (empty) inner = inner[0 .. inner.len - 1];
        const name_end = std.mem.indexOfAny(u8, inner, " \t\r\n") orelse inner.len;
        const name = inner[0..name_end];
        if (name.len == 0 or (closing and empty)) return error.Malformed;
        return .{ .name = name, .closing = closing, .empty = empty };
    }

    fn close(self: *Parser, name: []const u8) Error!void {
        const end = try self.tag();
        if (!end.closing or !std.mem.eql(u8, end.name, name)) return error.Malformed;
    }

    fn peekClosing(self: *Parser, name: []const u8) Error!bool {
        const saved = self.index;
        const next = try self.tag();
        if (next.closing and std.mem.eql(u8, next.name, name)) return true;
        self.index = saved;
        return false;
    }

    fn content(self: *Parser, name: []const u8) Error![]const u8 {
        const start = self.index;
        const end = std.mem.indexOfScalarPos(u8, self.text, start, '<') orelse return error.Malformed;
        self.index = end;
        try self.close(name);
        return unescape(self.arena, self.text[start..end]);
    }

    fn value(self: *Parser, depth: usize) Error!Value {
        if (depth > max_depth) return error.Malformed;
        const open = try self.tag();
        if (open.closing) return error.Malformed;
        const name = open.name;

        if (std.mem.eql(u8, name, "dict")) {
            var object: std.json.ObjectMap = .empty;
            if (open.empty) return .{ .object = object };
            while (!try self.peekClosing("dict")) {
                const key_tag = try self.tag();
                if (key_tag.closing or !std.mem.eql(u8, key_tag.name, "key")) return error.Malformed;
                const key = if (key_tag.empty) "" else try self.content("key");
                try object.put(self.arena, key, try self.value(depth + 1));
            }
            return .{ .object = object };
        }
        if (std.mem.eql(u8, name, "array")) {
            var array: std.json.Array = .init(self.arena);
            if (open.empty) return .{ .array = array };
            while (!try self.peekClosing("array")) try array.append(try self.value(depth + 1));
            return .{ .array = array };
        }
        if (std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false")) {
            if (!open.empty) try self.close(name);
            return .{ .bool = name[0] == 't' };
        }
        if (std.mem.eql(u8, name, "integer")) {
            if (open.empty) return error.Malformed;
            const text = std.mem.trim(u8, try self.content(name), " \t\r\n");
            return .{ .integer = std.fmt.parseInt(i64, text, 10) catch return error.Malformed };
        }
        if (std.mem.eql(u8, name, "real")) {
            if (open.empty) return error.Malformed;
            const text = std.mem.trim(u8, try self.content(name), " \t\r\n");
            return .{ .float = std.fmt.parseFloat(f64, text) catch return error.Malformed };
        }
        if (open.empty) return .{ .string = "" };
        const text = try self.content(name);
        if (std.mem.eql(u8, name, "string")) return .{ .string = text };
        return .{ .string = std.mem.trim(u8, text, " \t\r\n") };
    }
};

fn unescape(arena: Allocator, text: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '&') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '&') {
            try out.append(arena, text[i]);
            i += 1;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, text, i, ';') orelse return error.Malformed;
        const entity = text[i + 1 .. end];
        i = end + 1;
        if (named(entity)) |byte| {
            try out.append(arena, byte);
            continue;
        }
        if (entity.len < 2 or entity[0] != '#') return error.Malformed;
        const code = if (entity[1] == 'x' or entity[1] == 'X')
            std.fmt.parseInt(u21, entity[2..], 16)
        else
            std.fmt.parseInt(u21, entity[1..], 10);
        var buffer: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(code catch return error.Malformed, &buffer) catch return error.Malformed;
        try out.appendSlice(arena, buffer[0..length]);
    }
    return out.items;
}

fn named(entity: []const u8) ?u8 {
    const table = [_]struct { []const u8, u8 }{
        .{ "amp", '&' },
        .{ "lt", '<' },
        .{ "gt", '>' },
        .{ "quot", '"' },
        .{ "apos", '\'' },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, entry[0], entity)) return entry[1];
    }
    return null;
}

const exported =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\  <key>Accounts</key>
    \\  <array>
    \\    <dict>
    \\      <key>Id</key>
    \\      <integer>3</integer>
    \\      <key>Name</key>
    \\      <string>Tom &amp; Jerry &lt;3&gt;</string>
    \\      <key>Interval</key>
    \\      <real>1.5</real>
    \\      <key>Since</key>
    \\      <date>2026-11-12T03:15:13Z</date>
    \\      <key>Extra</key>
    \\      <dict/>
    \\      <key>Note</key>
    \\      <string/>
    \\      <key>Paired</key>
    \\      <true/>
    \\      <key>Hidden</key>
    \\      <false/>
    \\      <key>Token</key>
    \\      <data>AAEC</data>
    \\    </dict>
    \\  </array>
    \\</dict>
    \\</plist>
;

fn field(object: Value, key: []const u8) !Value {
    if (object != .object) return error.TestExpectedObject;
    return object.object.get(key) orelse error.TestMissingKey;
}

test "an exported plist is read with nested dicts and arrays, numbers as numbers, entities unescaped and other kinds as their text" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try parse(arena, exported);
    const account = (try field(root, "Accounts")).array.items[0];
    try std.testing.expectEqual(@as(i64, 3), (try field(account, "Id")).integer);
    try std.testing.expectEqualStrings("Tom & Jerry <3>", (try field(account, "Name")).string);
    try std.testing.expectEqual(@as(f64, 1.5), (try field(account, "Interval")).float);
    try std.testing.expectEqualStrings("2026-11-12T03:15:13Z", (try field(account, "Since")).string);
    try std.testing.expectEqualStrings("AAEC", (try field(account, "Token")).string);
    try std.testing.expectEqual(@as(usize, 0), (try field(account, "Extra")).object.count());
    try std.testing.expectEqualStrings("", (try field(account, "Note")).string);
    try std.testing.expect((try field(account, "Paired")).bool);
    try std.testing.expect(!(try field(account, "Hidden")).bool);
}

test "a document that is not a plist or is cut off is malformed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(error.Malformed, parse(arena, ""));
    try std.testing.expectError(error.Malformed, parse(arena, "{\"Accounts\":[]}"));
    try std.testing.expectError(error.Malformed, parse(arena, "<plist version=\"1.0\"><dict><key>Accounts</key><array><dict>"));
    try std.testing.expectError(error.Malformed, parse(arena, "<plist version=\"1.0\"><dict><key>Id</key><integer>three</integer></dict></plist>"));
}

const preferences_json =
    \\{"text":"Try & buy\nnext","port":8800,"on":true,"langs":["de"],"payload":{},"box":{"price":9.99,"best":false},"none":[]}
;
const preferences_document =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\<key>box</key><dict><key>best</key><false/><key>price</key><real>9.99</real></dict>
    \\<key>langs</key><array><string>de</string></array>
    \\<key>none</key><array/>
    \\<key>on</key><true/>
    \\<key>payload</key><dict/>
    \\<key>port</key><integer>8800</integer>
    \\<key>text</key><string>Try &amp; buy
    \\next</string>
    \\</dict>
    \\</plist>
    \\
;

test "a JSON object is written as a whole plist document, one entry per line in key order with its type kept, and reads back as the same object" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const wanted = try json.parse(arena, preferences_json);
    const written = try document(arena, wanted.object);
    try std.testing.expectEqualStrings(preferences_document, written);
    if (!json.same(wanted, try parse(arena, written))) {
        std.debug.print("the written document reads back as another value, so the check after an import would always find a mismatch:\n{s}\n", .{written});
        return error.TestUnexpectedResult;
    }
}

test "a null anywhere in an object has no plist element, so the whole document is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(error.Malformed, document(arena, (try json.parse(arena, "{\"boxes\":[{\"title\":null}]}")).object));
}

test "a real reads back as the same number however many digits defaults prints it with" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const read = try parse(arena, "<plist version=\"1.0\"><dict><key>price</key><real>9.9900000000000002</real><key>whole</key><real>3</real></dict></plist>");
    try std.testing.expectEqual(@as(f64, 9.99), read.object.get("price").?.float);
    try std.testing.expectEqual(@as(f64, 3), read.object.get("whole").?.float);
    try std.testing.expectError(error.Malformed, parse(arena, "<plist version=\"1.0\"><real>nine</real></plist>"));
}
