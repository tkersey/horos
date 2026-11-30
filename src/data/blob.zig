// Copyright (c) 2026 Boundary contributors. MIT license.
const std = @import("std");
const p = @import("program.zig");

pub const Slice = union(enum) { bytes: []const u8, fault: p.Fault };

pub fn isByteString(catalog: []const p.Schema, schema: p.Schema) bool {
    return switch (schema) {
        .bytes, .text, .bounded_bytes, .bounded_text => true,
        .array => |array| array.element < catalog.len and
            catalog[@intCast(array.element)] == .u8,
        else => false,
    };
}

pub fn sliceAs(target: p.Schema, source: []const u8, start: u64, end: u64) Slice {
    const capacity: Slice = .{ .fault = .capacity_exceeded };
    if (start > end or end > @as(u64, source.len)) return capacity;
    const length = end - start;
    switch (target) {
        .bounded_bytes, .bounded_text => |maximum| if (length > maximum) return capacity,
        else => {},
    }
    switch (target) {
        .array => |array| if (length != array.length) return capacity,
        else => {},
    }
    const window = source[@intCast(start)..@intCast(end)];
    switch (target) {
        .text, .bounded_text => if (!std.unicode.utf8ValidateSlice(window))
            return .{ .fault = .invalid_utf8 },
        else => {},
    }
    return .{ .bytes = window };
}

pub fn classContains(class: []const u8, byte: u8) bool {
    const index = byte >> 3;
    const bit: u3 = @truncate(byte);
    return index < class.len and (class[index] >> bit) & 1 == 1;
}

pub fn span(blob: []const u8, start: u64, limit: u64, class: []const u8) u64 {
    const end = @min(@as(u64, blob.len), limit);
    var index = start;
    while (index < end) : (index += 1) {
        if (!classContains(class, blob[@intCast(index)])) return index;
    }
    return @max(start, end);
}
