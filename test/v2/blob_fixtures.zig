const std = @import("std");
const horos = @import("horos");
const native = horos.data.schema.native;

pub fn byteArrayRetyping(builder: *horos.source.Builder) !horos.source.Module {
    const context = try horos.authoring.Context.init(builder);
    const index = try context.schema(u64);
    const array = try context.schema([4]u8);
    const entry = try context.function(
        "byte array retyping",
        .{ .value = array, .start = index, .end = index },
        array,
        &.{},
    );
    const body = try context.body(entry);
    const raw = try body.blobSlice(
        try context.schema(native.Bytes(null)),
        try body.parameter("value"),
        try body.constant(u64, 0),
        try body.constant(u64, 4),
        .{ .capacity = try context.literalFailure(u8, 1) },
    );
    const back = try body.blobSlice(
        array,
        raw,
        try body.parameter("start"),
        try body.parameter("end"),
        .{ .capacity = try context.literalFailure(u8, 2) },
    );
    try context.define(entry, try body.ret(back));
    return context.module(entry, try context.schema(u8));
}

pub fn textRetyping(builder: *horos.source.Builder) !horos.source.Module {
    const context = try horos.authoring.Context.init(builder);
    const index = try context.schema(u64);
    const bytes = try context.schema(native.Bytes(null));
    const text = try context.schema(native.Text(4));
    const entry = try context.function(
        "text retyping",
        .{ .value = bytes, .start = index, .end = index },
        text,
        &.{},
    );
    const body = try context.body(entry);
    const zero = try body.constant(u64, 0);
    const checked = try body.blobSlice(
        text,
        try body.parameter("value"),
        try body.parameter("start"),
        try body.parameter("end"),
        .{
            .capacity = try context.literalFailure(u8, 1),
            .invalid_utf8 = try context.literalFailure(u8, 2),
        },
    );
    const raw = try body.blobSlice(
        bytes,
        checked,
        zero,
        try body.blobLength(checked),
        .{ .capacity = try context.literalFailure(u8, 3) },
    );
    const back = try body.blobSlice(text, raw, zero, try body.blobLength(raw), .{
        .capacity = try context.literalFailure(u8, 4),
        .invalid_utf8 = try context.literalFailure(u8, 5),
    });
    try context.define(entry, try body.ret(back));
    return context.module(entry, try context.schema(u8));
}

pub fn expectOpcodeCount(
    program: anytype,
    opcode: horos.data.program.Opcode,
    expected: usize,
) !void {
    var count: usize = 0;
    for (program.blocks) |block| {
        for (block.instructions) |op| count += @intFromBool(op.opcode == opcode);
    }
    if (count != expected) return error.UnexpectedOpcodeCount;
}
