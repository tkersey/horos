// Copyright (c) 2026 Boundary contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const source = @import("../source.zig");
const pe = @import("specialize.zig");

pub const Loop = enum { dynamic_bound, known_bound, callee_control, carried, mutual, known_table };
pub const all = std.enums.values(Loop);
pub const Fixture = struct { module: source.ast.Module, request: pe.Request, loop: p.Id };
pub const keys_per_function = 8;
const Case = std.meta.Elem(@FieldType(@FieldType(source.ast.Term, "match_sum"), "cases"));

const Kit = struct {
    b: *source.Builder,
    word: p.Id,
    boolean: p.Id,
    failure: p.Id,

    fn init(b: *source.Builder) source.Error!Kit {
        return .{
            .b = b,
            .word = try b.scalar(u64),
            .boolean = try b.scalar(bool),
            .failure = try b.failureLiteral(try b.constant(void, {})),
        };
    }

    fn add(self: Kit, left: p.Id, right: p.Id) source.Error!p.Id {
        return self.b.value(.{ .schema = self.word, .expression = .{ .primitive = .{
            .opcode = .integer_add,
            .operands = try self.b.allocator().dupe(p.Id, &.{ left, right }),
            .failures = try self.b.allocator().dupe(
                p.InstructionFailure,
                &.{.{ .kind = .arithmetic_overflow, .value = self.failure }},
            ),
        } } });
    }

    fn less(self: Kit, left: p.Id, right: p.Id) source.Error!p.Id {
        return self.b.primitive(self.boolean, .less, &.{ left, right }, 0);
    }

    fn number(self: Kit, value: u64) source.Error!p.Id {
        return self.b.constant(u64, value);
    }

    fn call(self: Kit, function: p.Id, arguments: []const p.Id) source.Error!p.Id {
        return self.b.term(.{ .call = .{
            .function = function,
            .arguments = try self.b.allocator().dupe(p.Id, arguments),
        } });
    }

    fn branch(self: Kit, condition: p.Id, yes: p.Id, no: p.Id) source.Error!p.Id {
        return self.b.term(.{ .conditional = .{
            .condition = condition,
            .when_true = yes,
            .when_false = no,
        } });
    }

    fn parameter(self: Kit, function: p.Id, index: usize) source.Error!p.Id {
        return self.b.reference(self.b.parameter(function, index));
    }
};

pub fn build(b: *source.Builder, loop: Loop) source.Error!Fixture {
    const kit = try Kit.init(b);
    const entry = try b.declare(&.{ kit.word, kit.word }, kit.word, &.{}, &.{});
    const target = switch (loop) {
        .dynamic_bound, .known_bound => try counter(kit, null),
        .callee_control => try counter(kit, try controlStep(kit)),
        .carried => try carried(kit),
        .mutual => try mutual(kit),
        .known_table => try table(kit),
    };
    const acc = try kit.parameter(entry, 0);
    const bound = if (loop == .known_bound) try kit.number(4) else try kit.parameter(entry, 1);
    const zero = try kit.number(0);
    const start = switch (loop) {
        .carried => try kit.call(target, &.{
            try b.primitive(try carriedSchema(kit), .product, &.{ acc, zero }, 0),
            bound,
        }),
        else => try kit.call(target, &.{ acc, zero, bound }),
    };
    try b.define(entry, start);
    return .{
        .module = b.module(entry, try b.scalar(void)),
        .request = .{
            .context = std.mem.zeroes(pe.Context),
            .function = entry,
            .arguments = &.{ .dynamic, .dynamic },
            .policy = .{ .keys_per_function = keys_per_function },
        },
        .loop = target,
    };
}

fn counter(kit: Kit, step: ?p.Id) source.Error!p.Id {
    const b = kit.b;
    const loop = try b.declare(&.{ kit.word, kit.word, kit.word }, kit.word, &.{}, &.{});
    const acc = try kit.parameter(loop, 0);
    const index = try kit.parameter(loop, 1);
    const bound = try kit.parameter(loop, 2);
    const next = try kit.add(index, try kit.number(1));
    const recurse = if (step) |helper| blk: {
        const stepped = try b.variable(kit.word);
        break :blk try b.bind(
            stepped,
            try kit.call(helper, &.{ acc, index }),
            try kit.call(loop, &.{ try b.reference(stepped), next, bound }),
        );
    } else try kit.call(loop, &.{ try kit.add(acc, index), next, bound });
    try b.define(loop, try kit.branch(try kit.less(index, bound), recurse, try b.pure(acc)));
    return loop;
}

fn controlStep(kit: Kit) source.Error!p.Id {
    const b = kit.b;
    const step = try b.declare(&.{ kit.word, kit.word }, kit.word, &.{}, &.{});
    const acc = try kit.parameter(step, 0);
    const index = try kit.parameter(step, 1);
    const three = try b.primitive(kit.boolean, .equal, &.{ index, try kit.number(3) }, 0);
    try b.define(step, try kit.branch(
        three,
        try b.pure(acc),
        try b.pure(try kit.add(acc, index)),
    ));
    return step;
}

fn carriedSchema(kit: Kit) source.Error!p.Id {
    return kit.b.schema(.{ .product = try kit.b.allocator().dupe(p.Id, &.{ kit.word, kit.word }) });
}

fn carried(kit: Kit) source.Error!p.Id {
    const b = kit.b;
    const pair = try carriedSchema(kit);
    const loop = try b.declare(&.{ pair, kit.word }, kit.word, &.{}, &.{});
    const acc = try b.variable(kit.word);
    const index = try b.variable(kit.word);
    const bound = try kit.parameter(loop, 1);
    const acc_value = try b.reference(acc);
    const index_value = try b.reference(index);
    const state = try b.primitive(pair, .product, &.{
        try kit.add(acc_value, index_value),
        try kit.add(index_value, try kit.number(1)),
    }, 0);
    const body = try kit.branch(
        try kit.less(index_value, bound),
        try kit.call(loop, &.{ state, bound }),
        try b.pure(acc_value),
    );
    try b.define(loop, try b.term(.{ .unpack_product = .{
        .value = try kit.parameter(loop, 0),
        .variables = try b.allocator().dupe(p.Id, &.{ acc, index }),
        .body = body,
    } }));
    return loop;
}

fn mutual(kit: Kit) source.Error!p.Id {
    const b = kit.b;
    const even = try b.declare(&.{ kit.word, kit.word, kit.word }, kit.word, &.{}, &.{});
    const odd = try b.declare(&.{ kit.word, kit.word, kit.word }, kit.word, &.{}, &.{});
    for ([_][2]p.Id{ .{ even, odd }, .{ odd, even } }, 0..) |pair, parity| {
        const acc = try kit.parameter(pair[0], 0);
        const index = try kit.parameter(pair[0], 1);
        const bound = try kit.parameter(pair[0], 2);
        const delta = if (parity == 0) index else try kit.number(1);
        const recurse = try kit.call(pair[1], &.{
            try kit.add(acc, delta),
            try kit.add(index, try kit.number(1)),
            bound,
        });
        try b.define(pair[0], try kit.branch(
            try kit.less(index, bound),
            recurse,
            try b.pure(acc),
        ));
    }
    return even;
}

fn table(kit: Kit) source.Error!p.Id {
    const b = kit.b;
    const element = try b.schema(.{ .seq = kit.word });
    const cases = try b.allocator().dupe(p.Id, &.{ try b.scalar(void), kit.word });
    const option = try b.schema(.{ .sum = cases });
    const loop = try b.declare(&.{ kit.word, kit.word, kit.word }, kit.word, &.{}, &.{});
    const acc = try kit.parameter(loop, 0);
    const index = try kit.parameter(loop, 1);
    const bound = try kit.parameter(loop, 2);
    var bytes: [1 + 4 * 8]u8 = undefined;
    bytes[0] = 4;
    for (0..4) |slot| std.mem.writeInt(u64, bytes[1 + slot * 8 ..][0..8], 10 * slot + 7, .little);
    const owned = try b.allocator().dupe(u8, &bytes);
    const values = try b.literal(.{ .schema = element, .bytes = owned });
    const found = try b.primitive(option, .sequence_get, &.{ values, index }, 0);
    const missing = try b.variable(try b.scalar(void));
    const entry = try b.variable(kit.word);
    const recurse = try kit.call(loop, &.{
        try kit.add(acc, try b.reference(entry)),
        try kit.add(index, try kit.number(1)),
        bound,
    });
    const lookup = try b.term(.{ .match_sum = .{
        .value = found,
        .cases = try b.allocator().dupe(Case, &.{
            .{ .variable = missing, .body = try b.pure(acc) },
            .{ .variable = entry, .body = recurse },
        }),
    } });
    try b.define(loop, try kit.branch(try kit.less(index, bound), lookup, try b.pure(acc)));
    return loop;
}
