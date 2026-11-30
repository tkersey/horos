const std = @import("std");
const data = @import("horos_data");
const blob = data.blob;
const p = data.program;

const lengths = [_]usize{ 0, 1, 7, 8, 9, 64, 16384 };
const Family = enum { scattered, text, ascii };
const text_cycle = "a\u{e9}\u{20ac}\u{1f600}";
const class_lengths = [_]usize{ 0, 1, 16, 31, 32, 33 };
const ClassPattern = enum { full, alternating, scattered };

const Points = struct {
    values: [8]u64 = undefined,
    len: usize = 0,

    fn of(n: u64) Points {
        var points: Points = .{};
        for ([_]u64{ 0, 1, n / 2, n, n + 1, 1 << 32, std.math.maxInt(u64) }) |value| {
            points.values[points.len] = value;
            points.len += 1;
        }
        if (n > 0) {
            points.values[points.len] = n - 1;
            points.len += 1;
        }
        return points;
    }

    fn slice(self: *const Points) []const u64 {
        return self.values[0..self.len];
    }
};

pub fn main(init: std.process.Init) !void {
    const storage = try init.gpa.alloc(u8, lengths[lengths.len - 1]);
    defer init.gpa.free(storage);
    var buffer: [1 << 16]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &output.interface;
    for (lengths) |length| {
        for (std.meta.tags(Family)) |family| {
            const source = fill(storage[0..length], family);
            try out.writeAll("{\"blob\":\"");
            try writeHex(out, source);
            try out.writeAll("\"}\n");
            try sliceCases(out, source);
            try spanCases(out, source);
        }
    }
    try out.flush();
}

fn fill(target: []u8, family: Family) []const u8 {
    var state: u64 = 0x9e3779b97f4a7c15 ^ @as(u64, target.len);
    for (target, 0..) |*byte, index| byte.* = switch (family) {
        .scattered => next: {
            state = state *% 6364136223846793005 +% 1442695040888963407;
            break :next @truncate(state >> 56);
        },
        .text => text_cycle[index % text_cycle.len],
        .ascii => @intCast(0x20 + index % 95),
    };
    return target;
}

fn writeHex(out: *std.Io.Writer, bytes: []const u8) !void {
    for (bytes) |byte| try out.print("{x:0>2}", .{byte});
}

fn sliceCases(out: *std.Io.Writer, source: []const u8) !void {
    const n: u64 = source.len;
    const points = Points.of(n);
    for (points.slice()) |start| for (points.slice()) |end| {
        try sliceCase(out, source, .bytes, start, end);
        try sliceCase(out, source, .text, start, end);
        const base = if (start <= end and end <= n) end - start else n;
        for ([_]u64{ base -| 1, base, base +| 1 }) |size| {
            for ([_]p.Schema{
                .{ .bounded_bytes = size },
                .{ .bounded_text = size },
                .{ .array = .{ .element = 0, .length = size } },
            }) |target| try sliceCase(out, source, target, start, end);
        }
    };
}

fn sliceCase(
    out: *std.Io.Writer,
    source: []const u8,
    target: p.Schema,
    start: u64,
    end: u64,
) !void {
    try out.writeAll("{\"slice\":[");
    switch (target) {
        .bounded_bytes, .bounded_text => |maximum| try out.print(
            "{{\"{t}\":{d}}}",
            .{ target, maximum },
        ),
        .array => |array| try out.print("{{\"array\":{{\"length\":{d}}}}}", .{array.length}),
        else => try out.print("\"{t}\"", .{target}),
    }
    try out.print(",{d},{d}],\"result\":", .{ start, end });
    switch (blob.sliceAs(target, source, start, end)) {
        .bytes => |window| try out.print("{{\"at\":{d},\"length\":{d}}}}}\n", .{
            @intFromPtr(window.ptr) - @intFromPtr(source.ptr),
            window.len,
        }),
        .fault => |fault| try out.print("\"{t}\"}}\n", .{fault}),
    }
}

fn classBits(target: []u8, pattern: ClassPattern) []const u8 {
    var state: u64 = 0x2545f4914f6cdd1d ^ @as(u64, target.len);
    for (target, 0..) |*bits, index| bits.* = switch (pattern) {
        .full => 0xff,
        .alternating => if (index % 2 == 0) 0x55 else 0xaa,
        .scattered => next: {
            state = state *% 6364136223846793005 +% 1442695040888963407;
            break :next @truncate(state >> 56);
        },
    };
    return target;
}

fn spanCases(out: *std.Io.Writer, source: []const u8) !void {
    var storage: [class_lengths[class_lengths.len - 1]]u8 = undefined;
    const points = Points.of(source.len);
    for (class_lengths) |class_length| for (std.meta.tags(ClassPattern)) |pattern| {
        const class = classBits(storage[0..class_length], pattern);
        for (points.slice()) |start| for (points.slice()) |limit| {
            try out.print("{{\"span\":[{d},{d},\"", .{ start, limit });
            try writeHex(out, class);
            try out.print("\"],\"result\":{d}}}\n", .{blob.span(source, start, limit, class)});
        };
    };
}
