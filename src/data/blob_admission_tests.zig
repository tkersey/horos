const std = @import("std");
const p = @import("program.zig");
const admission = @import("admission.zig");

const catalog = [_]p.Schema{
    .unit,
    .u8,
    .u64,
    .bytes,
    .text,
    .{ .bounded_bytes = 4 },
    .{ .bounded_text = 4 },
    .{ .array = .{ .element = 1, .length = 4 } },
    .{ .array = .{ .element = 1, .length = 0 } },
    .i8,
    .{ .array = .{ .element = 9, .length = 4 } },
    .u16,
    .{ .array = .{ .element = 11, .length = 4 } },
    .{ .seq = 1 },
    .{ .vector = .{ .element = 1, .maximum = 4 } },
    .u32,
};
const byte_strings = [_]p.Id{ 3, 4, 5, 6, 7, 8 };
const other_schemas = [_]p.Id{ 1, 2, 9, 10, 12, 13, 14, 15 };
const constants = [_]p.Literal{.{ .schema = 0, .bytes = &.{} }};
const image = .{
    .schemas = &catalog,
    .constants = &constants,
    .roots = .{ .failure = @as(u64, 0) },
};
const capacity = [_]p.InstructionFailure{.{ .kind = .capacity_exceeded, .value = 0 }};
const text_failures = [_]p.InstructionFailure{
    .{ .kind = .capacity_exceeded, .value = 0 },
    .{ .kind = .invalid_utf8, .value = 0 },
};
const operand_slots = [_]p.Id{ 0, 1, 2, 3, 4 };

fn validate(
    comptime opcode: p.Opcode,
    result: p.Id,
    slots: []const p.Id,
    immediate: u64,
    failures: []const p.InstructionFailure,
) admission.Error!void {
    return admission.validateInstruction(image, 0, .{
        .opcode = opcode,
        .result_type = result,
        .operands = operand_slots[0..slots.len],
        .immediate = immediate,
        .failures = failures,
    }, slots, undefined);
}

fn sliceFailures(result: p.Id) []const p.InstructionFailure {
    return if (result == 4 or result == 6) &text_failures else &capacity;
}

test "blob_slice admits exactly byte string sources and targets with u64 indices" {
    const all = byte_strings ++ other_schemas;
    for (all) |source| for (all) |result| {
        const verdict = validate(.blob_slice, result, &.{ source, 2, 2 }, 0, sliceFailures(result));
        const admitted = std.mem.indexOfScalar(p.Id, &byte_strings, source) != null and
            std.mem.indexOfScalar(p.Id, &byte_strings, result) != null;
        if (admitted) try verdict else try std.testing.expectError(error.TypeMismatch, verdict);
    };
    for ([_][3]p.Id{ .{ 7, 15, 2 }, .{ 7, 2, 15 }, .{ 3, 1, 2 } }) |slots| {
        try std.testing.expectError(
            error.TypeMismatch,
            validate(.blob_slice, 7, &slots, 0, &capacity),
        );
    }
}

test "blob_slice refuses other arities a nonzero immediate and failures not keyed on the target" {
    try std.testing.expectError(
        error.TypeMismatch,
        validate(.blob_slice, 3, &.{ 7, 2 }, 0, &capacity),
    );
    try std.testing.expectError(
        error.TypeMismatch,
        validate(.blob_slice, 3, &.{ 7, 2, 2, 2 }, 0, &capacity),
    );
    try std.testing.expectError(
        error.InvalidProgram,
        validate(.blob_slice, 3, &.{ 7, 2, 2 }, 1, &capacity),
    );
    for ([_][2]p.Id{ .{ 3, 4 }, .{ 7, 6 }, .{ 4, 7 }, .{ 6, 3 } }) |pair| {
        const wrong: []const p.InstructionFailure = if (sliceFailures(pair[1]).len == 2)
            &capacity
        else
            &text_failures;
        try std.testing.expectError(
            error.InvalidProgram,
            validate(.blob_slice, pair[1], &.{ pair[0], 2, 2 }, 0, wrong),
        );
    }
}

test "blob_concat and blob_length keep refusing u8 arrays and mixed families" {
    try validate(.blob_concat, 4, &.{ 4, 6 }, 0, &capacity);
    try validate(.blob_concat, 5, &.{ 3, 5 }, 0, &capacity);
    try validate(.blob_length, 2, &.{3}, 0, &.{});
    for ([_][3]p.Id{ .{ 3, 7, 7 }, .{ 7, 3, 3 }, .{ 7, 7, 7 }, .{ 3, 4, 3 }, .{ 3, 3, 4 } }) |c| {
        try std.testing.expectError(
            error.TypeMismatch,
            validate(.blob_concat, c[0], &.{ c[1], c[2] }, 0, &capacity),
        );
    }
    try std.testing.expectError(error.TypeMismatch, validate(.blob_length, 2, &.{7}, 0, &.{}));
}
