// Copyright (c) 2026 Boundary contributors. MIT license.
const std = @import("std");

const run_length = 16;
const pending_max = @bitSizeOf(usize);

const Span = struct { low: usize, middle: usize, high: usize };

pub fn sort(
    comptime T: type,
    items: []T,
    context: anytype,
    comptime lessThan: fn (@TypeOf(context), T, T) bool,
) void {
    var start: usize = 0;
    while (start < items.len) {
        const end = start + @min(run_length, items.len - start);
        std.sort.insertion(T, items[start..end], context, lessThan);
        start = end;
    }
    var width: usize = run_length;
    while (width < items.len) : (width *|= 2) {
        var low: usize = 0;
        while (items.len - low > width) {
            const middle = low + width;
            const high = middle + @min(width, items.len - middle);
            merge(T, items, .{ .low = low, .middle = middle, .high = high }, context, lessThan);
            low = high;
        }
    }
}

fn merge(
    comptime T: type,
    items: []T,
    first: Span,
    context: anytype,
    comptime lessThan: fn (@TypeOf(context), T, T) bool,
) void {
    var pending: [pending_max]Span = undefined;
    pending[0] = first;
    var count: usize = 1;
    while (count != 0) {
        count -= 1;
        const span = pending[count];
        if (span.middle - span.low == 1) {
            insertFirst(T, items, span, context, lessThan);
        } else if (span.high - span.middle == 1) {
            insertLast(T, items, span, context, lessThan);
        } else {
            const halves = split(T, items, span, context, lessThan);
            for (halves) |half| if (half) |part| {
                std.debug.assert(count < pending.len);
                pending[count] = part;
                count += 1;
            };
        }
    }
}

fn split(
    comptime T: type,
    items: []T,
    span: Span,
    context: anytype,
    comptime lessThan: fn (@TypeOf(context), T, T) bool,
) [2]?Span {
    const half = (span.high - span.low) / 2;
    const middle = span.low + half;
    var start = middle - @min(half, span.high - span.middle);
    var limit = @min(middle, span.middle);
    while (start < limit) {
        const probe = start + (limit - start) / 2;
        const mirror = span.middle + (middle - probe) - 1;
        if (lessThan(context, items[mirror], items[probe])) {
            limit = probe;
        } else start = probe + 1;
    }
    const end = span.middle + (middle - start);
    if (start < span.middle and span.middle < end)
        std.mem.rotate(T, items[start..end], span.middle - start);
    return .{
        if (span.low < start and start < middle)
            .{ .low = span.low, .middle = start, .high = middle }
        else
            null,
        if (middle < end and end < span.high)
            .{ .low = middle, .middle = end, .high = span.high }
        else
            null,
    };
}

fn insertFirst(
    comptime T: type,
    items: []T,
    span: Span,
    context: anytype,
    comptime lessThan: fn (@TypeOf(context), T, T) bool,
) void {
    var low = span.middle;
    var high = span.high;
    while (low < high) {
        const probe = low + (high - low) / 2;
        if (lessThan(context, items[probe], items[span.low])) low = probe + 1 else high = probe;
    }
    std.mem.rotate(T, items[span.low..low], 1);
}

fn insertLast(
    comptime T: type,
    items: []T,
    span: Span,
    context: anytype,
    comptime lessThan: fn (@TypeOf(context), T, T) bool,
) void {
    var low = span.low;
    var high = span.middle;
    while (low < high) {
        const probe = low + (high - low) / 2;
        if (!lessThan(context, items[span.middle], items[probe])) low = probe + 1 else high = probe;
    }
    std.mem.rotate(T, items[low..span.high], span.high - low - 1);
}

const Keyed = struct { key: u8, order: u32 };

fn keyLess(_: void, left: Keyed, right: Keyed) bool {
    return left.key < right.key;
}

test "merge spans above half the address space" {
    const half = @as(usize, 1) << (@bitSizeOf(usize) - 1);
    const max = std.math.maxInt(usize);
    const items = try std.testing.allocator.alloc(void, max);
    defer std.testing.allocator.free(items);
    const Equal = struct {
        fn less(calls: *usize, _: void, _: void) bool {
            calls.* += 1;
            return false;
        }
    };
    for ([_]Span{
        .{ .low = half, .middle = half + 16, .high = half + 32 },
        .{ .low = half, .middle = half + 13, .high = half + 33 },
        .{ .low = half, .middle = half + 20, .high = half + 33 },
        .{ .low = max - 32, .middle = max - 16, .high = max },
        .{ .low = 0, .middle = half + 1, .high = max },
    }) |span| {
        var calls: usize = 0;
        merge(void, items, span, &calls, Equal.less);
        try std.testing.expect(calls > 0);
    }
}

test "stable sort matches the standard stable sort on keys with repeated values" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var expected: [700]Keyed = undefined;
    var actual: [700]Keyed = undefined;
    const boundaries = [_]usize{ 15, 16, 17, 31, 32, 33 };
    for (0..400 + boundaries.len) |round| {
        const length = if (round < 400)
            random.uintLessThan(usize, expected.len + 1)
        else
            boundaries[round - 400];
        const keys = 1 + random.uintLessThan(u8, if (round % 3 == 0) 4 else 250);
        for (expected[0..length], 0..) |*item, order|
            item.* = .{ .key = random.uintLessThan(u8, keys), .order = @intCast(order) };
        @memcpy(actual[0..length], expected[0..length]);
        std.sort.block(Keyed, expected[0..length], {}, keyLess);
        sort(Keyed, actual[0..length], {}, keyLess);
        try std.testing.expectEqualSlices(Keyed, expected[0..length], actual[0..length]);
    }
}

test "stable sort keeps presorted and reversed runs stable" {
    var expected: [257]Keyed = undefined;
    var actual: [257]Keyed = undefined;
    for (expected[0..], 0..) |*item, order|
        item.* = .{ .key = @intCast((expected.len - order) / 3), .order = @intCast(order) };
    @memcpy(&actual, &expected);
    std.sort.block(Keyed, &expected, {}, keyLess);
    sort(Keyed, &actual, {}, keyLess);
    try std.testing.expectEqualSlices(Keyed, &expected, &actual);
    sort(Keyed, &actual, {}, keyLess);
    try std.testing.expectEqualSlices(Keyed, &expected, &actual);
}
