// Copyright (c) 2026 Boundary contributors. MIT license.
const std = @import("std");

pub const insertion_items_max = 16;

pub fn sort(
    comptime T: type,
    items: []T,
    context: anytype,
    comptime lessThan: fn (@TypeOf(context), T, T) bool,
) void {
    if (items.len <= insertion_items_max) {
        std.sort.insertion(T, items, context, lessThan);
    } else std.sort.block(T, items, context, lessThan);
}

const Keyed = struct { key: u8, position: u16 };

fn keyBefore(_: void, a: Keyed, b: Keyed) bool {
    return a.key < b.key;
}

test "stable sort orders equal keys exactly as the block sort across the insertion boundary" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var expected: [3 * insertion_items_max]Keyed = undefined;
    var actual: [3 * insertion_items_max]Keyed = undefined;
    for (0..expected.len + 1) |length| {
        for (0..24) |_| {
            for (expected[0..length], 0..) |*item, position| item.* = .{
                .key = random.uintLessThan(u8, 5),
                .position = @intCast(position),
            };
            @memcpy(actual[0..length], expected[0..length]);
            std.sort.block(Keyed, expected[0..length], {}, keyBefore);
            sort(Keyed, actual[0..length], {}, keyBefore);
            try std.testing.expectEqualSlices(Keyed, expected[0..length], actual[0..length]);
        }
    }
}
