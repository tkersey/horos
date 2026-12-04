// Copyright (c) 2026 Boundary contributors. MIT license.
const std = @import("std");
const sets = @import("analysis_sets.zig");
const testing = std.testing;

const Bounds = []const u64;
const Operation = enum { unite, intersect, difference };
const probe_members_max = 70;

fn covers(bounds: Bounds, member: u64) bool {
    var index: usize = 0;
    while (index < bounds.len) : (index += 2) {
        if (bounds[index] <= member and member < bounds[index + 1]) return true;
    }
    return false;
}

fn modelCombine(
    arena: std.mem.Allocator,
    operation: Operation,
    left: Bounds,
    right: Bounds,
) !Bounds {
    const points = try arena.alloc(u64, left.len + right.len);
    @memcpy(points[0..left.len], left);
    @memcpy(points[left.len..], right);
    std.mem.sort(u64, points, {}, std.sort.asc(u64));
    var result: std.ArrayList(u64) = .empty;
    var index: usize = 0;
    while (index + 1 < points.len) : (index += 1) {
        const low = points[index];
        const high = points[index + 1];
        if (low == high) continue;
        const in_left = covers(left, low);
        const in_right = covers(right, low);
        const kept = switch (operation) {
            .unite => in_left or in_right,
            .intersect => in_left and in_right,
            .difference => in_left and !in_right,
        };
        if (!kept) continue;
        if (result.items.len != 0 and result.items[result.items.len - 1] == low) {
            result.items[result.items.len - 1] = high;
        } else try result.appendSlice(arena, &.{ low, high });
    }
    return result.items;
}

fn modelRun(arena: std.mem.Allocator, low: u64, high: u64) !Bounds {
    if (low == high) return &.{};
    return arena.dupe(u64, &.{ low, high });
}

fn modelCount(bounds: Bounds) u64 {
    var result: u64 = 0;
    var index: usize = 0;
    while (index < bounds.len) : (index += 2) result += bounds[index + 1] - bounds[index];
    return result;
}

fn modelLowWord(bounds: Bounds) u64 {
    var result: u64 = 0;
    for (0..64) |bit| {
        if (covers(bounds, bit)) result |= @as(u64, 1) << @intCast(bit);
    }
    return result;
}

fn expectAgrees(pool: *const sets.Pool, root: sets.Root, bounds: Bounds, limit: u64) !void {
    try testing.expectEqual(modelCount(bounds), pool.count(root));
    try testing.expectEqual(if (bounds.len == 0) null else bounds[0], pool.first(root));
    try testing.expectEqual(modelLowWord(bounds), pool.lowWord(root));
    var index: usize = 0;
    while (index < bounds.len) : (index += 2) {
        const low = bounds[index];
        const high = bounds[index + 1];
        for ([_]u64{ low, high - 1, low -| 1, @min(high, limit - 1) }) |member| {
            try testing.expectEqual(covers(bounds, member), pool.contains(root, member));
        }
    }
    var members = pool.iterator(root);
    var produced: usize = 0;
    index = 0;
    outer: while (index < bounds.len) : (index += 2) {
        var member = bounds[index];
        while (member < bounds[index + 1]) : (member += 1) {
            if (produced == probe_members_max) break :outer;
            try testing.expectEqual(member, members.next().?);
            produced += 1;
        }
    } else try testing.expect(members.next() == null);
}

fn interesting(random: std.Random, limit: u64) u64 {
    const anchors = [_]u64{
        0,       1,             31,      62,        63,
        64,      65,            127,     128,       4095,
        1 << 32, (1 << 32) - 1, 1 << 63, limit - 1, limit -| 65,
    };
    const anchor = if (random.uintLessThan(u8, 6) == 0)
        random.int(u64)
    else
        anchors[random.uintLessThan(usize, anchors.len)];
    const offset = random.uintLessThan(u64, 7);
    return @min(limit - 1, (anchor % limit) +| offset -| 3);
}

const Entry = struct { root: sets.Root, bounds: Bounds };

const Sequence = struct {
    arena: std.mem.Allocator,
    random: std.Random,
    limit: u64,
    fallible: *testing.FailingAllocator,
    entries: std.ArrayList(Entry) = .empty,

    fn pick(self: *Sequence) Entry {
        return self.entries.items[self.random.uintLessThan(usize, self.entries.items.len)];
    }

    fn combined(self: *Sequence, operation: Operation, left: Bounds, right: Bounds) !Bounds {
        return modelCombine(self.arena, operation, left, right);
    }

    fn apply(self: *Sequence, pool: *sets.Pool) !Entry {
        const left = self.pick();
        const right = self.pick();
        const member = interesting(self.random, self.limit);
        const single = try modelRun(self.arena, member, member + 1);
        switch (self.random.uintLessThan(u8, 7)) {
            0 => {
                const other = interesting(self.random, self.limit) + 1;
                const low = @min(member, other);
                const high = @max(member, other);
                return .{
                    .root = try pool.run(low, high),
                    .bounds = try modelRun(self.arena, low, high),
                };
            },
            1 => return .{
                .root = try pool.insert(left.root, member),
                .bounds = try self.combined(.unite, left.bounds, single),
            },
            2 => return .{
                .root = try pool.remove(left.root, member),
                .bounds = try self.combined(.difference, left.bounds, single),
            },
            3 => return .{
                .root = try pool.unite(left.root, right.root),
                .bounds = try self.combined(.unite, left.bounds, right.bounds),
            },
            4 => return .{
                .root = try pool.intersect(left.root, right.root),
                .bounds = try self.combined(.intersect, left.bounds, right.bounds),
            },
            5 => return .{
                .root = try pool.difference(left.root, right.root),
                .bounds = try self.combined(.difference, left.bounds, right.bounds),
            },
            else => {
                var target = left.root;
                const changed = try pool.merge(&target, right.root, &.{member});
                try testing.expectEqual(target != left.root, changed);
                const kept = try self.combined(.difference, right.bounds, single);
                return .{ .root = target, .bounds = try self.combined(.unite, left.bounds, kept) };
            },
        }
    }

    fn record(self: *Sequence, pool: *const sets.Pool, entry: Entry) !void {
        try expectAgrees(pool, entry.root, entry.bounds, self.limit);
        for (self.entries.items) |other| {
            const same = std.mem.eql(u64, other.bounds, entry.bounds);
            try testing.expectEqual(same, other.root == entry.root);
        }
        try self.entries.append(self.arena, entry);
    }

    fn steps(self: *Sequence, pool: *sets.Pool, count: usize) !void {
        for (0..count) |_| {
            if (self.random.uintLessThan(u8, 8) == 0)
                self.fallible.fail_index =
                    self.fallible.alloc_index + self.random.uintLessThan(u8, 3);
            const result = self.apply(pool);
            self.fallible.fail_index = std.math.maxInt(usize);
            const entry = result catch |err| switch (err) {
                error.OutOfMemory => {
                    const prior = self.pick();
                    try expectAgrees(pool, prior.root, prior.bounds, self.limit);
                    continue;
                },
                else => return err,
            };
            try self.record(pool, entry);
        }
    }
};

fn modelSequence(seed: u64, limit: u64) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    var fallible = testing.FailingAllocator.init(testing.allocator, .{});
    var sequence: Sequence = .{
        .arena = arena.allocator(),
        .random = prng.random(),
        .limit = limit,
        .fallible = &fallible,
    };
    try sequence.entries.append(sequence.arena, .{ .root = sets.empty, .bounds = &.{} });
    var base: sets.Pool = .{ .allocator = fallible.allocator(), .limit = limit };
    defer base.deinit();
    try sequence.steps(&base, 160);
    var overlay = sets.Pool.overlay(fallible.allocator(), try base.readOnly());
    defer overlay.deinit();
    try sequence.steps(&overlay, 160);
}

test "analysis sets agree with an interval model under random operation sequences" {
    const limits = [_]u64{
        8,    64,            65,            200,
        4096, (1 << 32) - 1, (1 << 32) + 1, std.math.maxInt(u64),
    };
    for (limits, 0..) |limit, index| {
        for (0..6) |seed| try modelSequence(index * 1000 + seed, limit);
    }
}

const Reentry = struct {
    parent: std.mem.Allocator,
    pool: ?*sets.Pool = null,
    operands: [2]sets.Root = .{ sets.empty, sets.empty },
    expected: sets.Root = sets.empty,
    entries: usize = 0,
    mismatches: usize = 0,
    failures: usize = 0,
    inner_visits_max: usize = 0,

    fn allocator(self: *Reentry) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(context: *anyopaque, length: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Reentry = @ptrCast(@alignCast(context));
        if (self.pool) |pool| {
            self.pool = null;
            defer self.pool = pool;
            self.entries += 1;
            const visits = pool.visits;
            self.check(pool);
            self.inner_visits_max = @max(self.inner_visits_max, pool.visits - visits);
        }
        return self.parent.rawAlloc(length, alignment, ra);
    }

    fn check(self: *Reentry, pool: *sets.Pool) void {
        const united = pool.unite(self.operands[0], self.operands[1]) catch {
            self.failures += 1;
            return;
        };
        const removed = pool.remove(united, 64) catch {
            self.failures += 1;
            return;
        };
        const restored = pool.insert(removed, 64) catch {
            self.failures += 1;
            return;
        };
        if (united != self.expected or restored != self.expected) self.mismatches += 1;
        if (pool.count(united) != pool.count(self.operands[0]) * 2) self.mismatches += 1;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Reentry = @ptrCast(@alignCast(context));
        self.parent.rawFree(memory, alignment, ra);
    }
};

fn comb(pool: *sets.Pool, offset: u64) !sets.Root {
    var root = sets.empty;
    for (6..64) |bit| root = try pool.insert(root, (@as(u64, 1) << @intCast(bit)) + offset);
    return root;
}

fn fillNodeCapacity(pool: *sets.Pool) !void {
    var member: u64 = 3;
    while (pool.nodeCount() != pool.nodeCapacity()) : (member += 2) {
        _ = try pool.run(member, member + 1);
    }
}

test "set operations reentered from the pool allocator keep separate traversal frames" {
    var reentry: Reentry = .{ .parent = testing.allocator };
    var pool: sets.Pool = .{ .allocator = reentry.allocator(), .limit = std.math.maxInt(u64) };
    defer pool.deinit();
    reentry.operands = .{ try comb(&pool, 0), try comb(&pool, 1) };
    reentry.expected = try pool.unite(reentry.operands[0], reentry.operands[1]);
    _ = try pool.insert(try pool.remove(reentry.expected, 64), 64);
    const outer = try comb(&pool, 2);
    try fillNodeCapacity(&pool);
    reentry.pool = &pool;
    const united = try pool.unite(reentry.operands[0], outer);
    reentry.pool = null;
    try testing.expect(reentry.entries != 0);
    try testing.expectEqual(0, reentry.failures);
    try testing.expectEqual(0, reentry.mismatches);
    try testing.expect(reentry.inner_visits_max >= 58);
    var isolated: sets.Pool = .{ .allocator = testing.allocator, .limit = std.math.maxInt(u64) };
    defer isolated.deinit();
    const expected = try isolated.unite(try comb(&isolated, 0), try comb(&isolated, 2));
    var actual_members = pool.iterator(united);
    var expected_members = isolated.iterator(expected);
    while (expected_members.next()) |member| try testing.expectEqual(member, actual_members.next());
    try testing.expectEqual(null, actual_members.next());
}
