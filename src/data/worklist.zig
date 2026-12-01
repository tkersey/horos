// Copyright (c) 2026 Boundary contributors. MIT license.
const std = @import("std");

pub fn Worklist(comptime Item: type, comptime capacity: usize) type {
    return struct {
        items: [capacity]Item,
        length: usize,

        const Self = @This();
        pub const items_max = capacity;

        pub fn init() Self {
            @setRuntimeSafety(false);
            return .{ .items = undefined, .length = 0 };
        }
        pub fn isEmpty(self: *const Self) bool {
            return self.length == 0;
        }
        pub fn push(self: *Self, item: Item) void {
            std.debug.assert(self.length < capacity);
            self.items[self.length] = item;
            self.length += 1;
        }
        pub fn top(self: *Self) *Item {
            std.debug.assert(self.length != 0);
            return &self.items[self.length - 1];
        }
        pub fn pop(self: *Self) Item {
            std.debug.assert(self.length != 0);
            self.length -= 1;
            return self.items[self.length];
        }
    };
}

test "a worklist returns pushed items in reverse order within its capacity" {
    var list: Worklist(u32, 3) = .init();
    try std.testing.expect(list.isEmpty());
    for ([_]u32{ 7, 8, 9 }) |item| list.push(item);
    try std.testing.expectEqual(9, list.top().*);
    list.top().* = 10;
    try std.testing.expectEqual(10, list.pop());
    try std.testing.expectEqual(8, list.pop());
    list.push(11);
    try std.testing.expectEqual(11, list.pop());
    try std.testing.expectEqual(7, list.pop());
    try std.testing.expect(list.isEmpty());
}
