const std = @import("std");
const Io = std.Io;

var color_enabled: bool = true;

pub fn detectColor(io: Io, environ: *const std.process.Environ.Map) void {
    if (environ.get("NO_COLOR")) |v| {
        if (v.len > 0) {
            color_enabled = false;
            return;
        }
    }
    color_enabled = Io.File.stdout().isTty(io) catch false;
}

const Code = struct {
    const reset = "\x1b[0m";
    const bold = "\x1b[1m";
    const dim = "\x1b[2m";
    const red = "\x1b[31m";
    const green = "\x1b[32m";
    const yellow = "\x1b[33m";
};

pub const Painted = struct {
    code: []const u8,
    text: []const u8,

    pub fn format(self: Painted, w: *Io.Writer) Io.Writer.Error!void {
        if (self.text.len == 0) return;
        if (!color_enabled) return w.writeAll(self.text);
        try w.writeAll(self.code);
        try w.writeAll(self.text);
        try w.writeAll(Code.reset);
    }
};

pub fn bold(text: []const u8) Painted {
    return .{ .code = Code.bold, .text = text };
}
pub fn red(text: []const u8) Painted {
    return .{ .code = Code.red, .text = text };
}
pub fn green(text: []const u8) Painted {
    return .{ .code = Code.green, .text = text };
}
pub fn yellow(text: []const u8) Painted {
    return .{ .code = Code.yellow, .text = text };
}

pub const Ui = struct {
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,
    divert: bool = false,
    failure: ?*Io.Writer = null,

    fn log(self: Ui) *Io.Writer {
        return if (self.divert) self.err else self.out;
    }

    pub fn info(self: Ui, comptime fmt: []const u8, args: anytype) void {
        self.log().print(fmt ++ "\n", args) catch {};
    }

    pub fn success(self: Ui, comptime fmt: []const u8, args: anytype) void {
        self.log().print("{f} " ++ fmt ++ "\n", .{green("✓")} ++ args) catch {};
    }

    pub fn warn(self: Ui, comptime fmt: []const u8, args: anytype) void {
        self.log().print("{f} " ++ fmt ++ "\n", .{yellow("!")} ++ args) catch {};
    }

    pub fn hint(self: Ui, comptime fmt: []const u8, args: anytype) void {
        const w = self.log();
        if (color_enabled) w.writeAll(Code.dim) catch {};
        w.print(fmt, args) catch {};
        if (color_enabled) w.writeAll(Code.reset) catch {};
        w.writeAll("\n") catch {};
    }

    pub fn fail(self: Ui, comptime fmt: []const u8, args: anytype) void {
        if (self.failure) |sink| {
            sink.print(fmt ++ "\n", args) catch {};
            return;
        }
        self.flush();
        self.err.print("{f} " ++ fmt ++ "\n", .{red("✗")} ++ args) catch {};
        self.err.flush() catch {};
    }

    pub fn payload(self: Ui, comptime fmt: []const u8, args: anytype) void {
        self.out.print(fmt, args) catch {};
    }

    pub fn flush(self: Ui) void {
        self.out.flush() catch {};
        if (self.divert) self.err.flush() catch {};
    }
};

pub const Padded = struct {
    text: []const u8,
    width: usize,

    pub fn format(self: Padded, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll(self.text);
        const len = displayWidth(self.text);
        if (len < self.width) try w.splatByteAll(' ', self.width - len);
    }
};

pub fn pad(text: []const u8, width: usize) Padded {
    return .{ .text = text, .width = width };
}

pub fn displayWidth(text: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i += @min(len, text.len - i);
        cols += 1;
    }
    return cols;
}

pub const Bytes = struct {
    value: u64,

    pub fn format(self: Bytes, w: *Io.Writer) Io.Writer.Error!void {
        if (self.value < 1024) return w.print("{d} B", .{self.value});
        const units = [_][]const u8{ "KB", "MB", "GB", "TB" };
        var v: f64 = @as(f64, @floatFromInt(self.value)) / 1024.0;
        var unit: usize = 0;
        while (v >= 1024 and unit < units.len - 1) {
            v /= 1024;
            unit += 1;
        }
        if (v < 10) {
            try w.print("{d:.1} {s}", .{ v, units[unit] });
        } else {
            try w.print("{d:.0} {s}", .{ v, units[unit] });
        }
    }
};

pub fn bytes(value: u64) Bytes {
    return .{ .value = value };
}

test "a failure goes to the caller's sink as plain text when it gives one, and to stderr otherwise" {
    var out_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var sink_buf: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var err: Io.Writer = .fixed(&err_buf);
    var sink: Io.Writer = .fixed(&sink_buf);

    const plain: Ui = .{ .io = std.testing.io, .out = &out, .err = &err };
    plain.fail("slot {d} is gone", .{3});
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "slot 3 is gone") != null);

    err = .fixed(&err_buf);
    const caught: Ui = .{ .io = std.testing.io, .out = &out, .err = &err, .failure = &sink };
    caught.fail("slot {d} is gone", .{3});
    if (err.buffered().len != 0) {
        std.debug.print("a failure the caller takes as its own message also reached stderr, so it is said twice: {s}\n", .{err.buffered()});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("slot 3 is gone\n", sink.buffered());
    try std.testing.expectEqualStrings("", out.buffered());
}

test "bytes keeps one decimal only below ten units" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { value: u64, want: []const u8 }{
        .{ .value = 512, .want = "512 B" },
        .{ .value = 1536, .want = "1.5 KB" },
        .{ .value = 12 * 1024, .want = "12 KB" },
        .{ .value = 2 * 1024 * 1024 * 1024, .want = "2.0 GB" },
    };
    for (cases) |case| {
        const got = try std.fmt.allocPrint(gpa, "{f}", .{bytes(case.value)});
        defer gpa.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
}
