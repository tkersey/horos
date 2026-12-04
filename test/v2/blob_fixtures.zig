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

pub fn byteArrayKinds(builder: *horos.source.Builder) !horos.source.Module {
    const context = try horos.authoring.Context.init(builder);
    const index = try context.schema(u64);
    const array = try context.schema([4]u8);
    const entry = try context.function(
        "byte array kinds",
        .{ .value = array, .start = index, .end = index },
        array,
        &.{},
    );
    const text = try context.schema(native.Text(null));
    const bounded_text = try context.schema(native.Text(4));
    const body = try context.body(entry);
    const zero = try body.constant(u64, 0);
    const four = try body.constant(u64, 4);
    const same = try body.blobSlice(
        array,
        try body.parameter("value"),
        try body.parameter("start"),
        try body.parameter("end"),
        .{ .capacity = try context.literalFailure(u8, 1) },
    );
    const bounded = try body.blobSlice(
        try context.schema(native.Bytes(4)),
        same,
        zero,
        four,
        .{ .capacity = try context.literalFailure(u8, 2) },
    );
    const from_bounded = try body.blobSlice(array, bounded, zero, four, .{
        .capacity = try context.literalFailure(u8, 3),
    });
    const as_text = try body.blobSlice(text, from_bounded, zero, four, .{
        .capacity = try context.literalFailure(u8, 4),
        .invalid_utf8 = try context.literalFailure(u8, 5),
    });
    const from_text = try body.blobSlice(array, as_text, zero, four, .{
        .capacity = try context.literalFailure(u8, 6),
    });
    const as_bounded_text = try body.blobSlice(bounded_text, from_text, zero, four, .{
        .capacity = try context.literalFailure(u8, 7),
        .invalid_utf8 = try context.literalFailure(u8, 8),
    });
    const back = try body.blobSlice(array, as_bounded_text, zero, four, .{
        .capacity = try context.literalFailure(u8, 9),
    });
    try context.define(entry, try body.ret(back));
    return context.module(entry, try context.schema(u8));
}

pub fn byteTextKinds(builder: *horos.source.Builder) !horos.source.Module {
    const context = try horos.authoring.Context.init(builder);
    const index = try context.schema(u64);
    const bytes = try context.schema(native.Bytes(null));
    const text = try context.schema(native.Text(null));
    const bounded_bytes = try context.schema(native.Bytes(4));
    const bounded_text = try context.schema(native.Text(4));
    const entry = try context.function(
        "byte text kinds",
        .{ .value = bytes, .start = index, .end = index },
        bytes,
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
    const narrowed = try body.blobSlice(
        bounded_bytes,
        checked,
        zero,
        try body.blobLength(checked),
        .{ .capacity = try context.literalFailure(u8, 3) },
    );
    const bounded = try body.blobSlice(
        bounded_text,
        narrowed,
        zero,
        try body.blobLength(narrowed),
        .{
            .capacity = try context.literalFailure(u8, 4),
            .invalid_utf8 = try context.literalFailure(u8, 5),
        },
    );
    const raw = try body.blobSlice(bounded_bytes, bounded, zero, try body.blobLength(bounded), .{
        .capacity = try context.literalFailure(u8, 6),
    });
    const widened = try body.blobSlice(text, raw, zero, try body.blobLength(raw), .{
        .capacity = try context.literalFailure(u8, 7),
        .invalid_utf8 = try context.literalFailure(u8, 8),
    });
    const back = try body.blobSlice(bytes, widened, zero, try body.blobLength(widened), .{
        .capacity = try context.literalFailure(u8, 9),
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

pub fn byteSpanLoop(builder: *horos.source.Builder) !horos.source.Module {
    const context = try horos.authoring.Context.init(builder);
    const index = try context.schema(u64);
    const bytes = try context.schema(native.Bytes(null));
    const result = try context.schema(struct { loop: u64, span: u64 });
    const scan = try context.function(
        "byte loop",
        .{ .blob = bytes, .index = index, .end = index, .class = bytes },
        index,
        &.{},
    );
    try defineByteLoop(context, scan);
    const entry = try context.function(
        "byte span",
        .{ .blob = bytes, .start = index, .limit = index, .class = bytes },
        result,
        &.{},
    );
    const body = try context.body(entry);
    const blob = try body.parameter("blob");
    const start = try body.parameter("start");
    const limit = try body.parameter("limit");
    const class = try body.parameter("class");
    const length = try body.blobLength(blob);
    const end = try body.select(try body.less(limit, length), limit, length);
    const loop = try body.call(scan, .{ .blob = blob, .index = start, .end = end, .class = class });
    const span = try body.blobSpan(blob, start, limit, class);
    try context.define(entry, try body.ret(try body.product(result, .{
        .loop = loop,
        .span = span,
    })));
    return context.module(entry, try context.schema(u8));
}

fn defineByteLoop(context: *horos.authoring.Context, scan: anytype) !void {
    const body = try context.body(scan);
    const blob = try body.parameter("blob");
    const position = try body.parameter("index");
    const end = try body.parameter("end");
    const class = try body.parameter("class");
    const stop = try body.branch();
    const step = try body.branch();
    const byte = try step.blobByte(blob, position);
    const some = try step.caseOf(byte, "some");
    const none = try step.caseOf(byte, "none");
    const inside = some.body();
    const hit = try inside.branch();
    const next = try hit.checkedAdd(
        position,
        try hit.constant(u64, 1),
        try context.literalFailure(u8, 1),
    );
    const miss = try inside.branch();
    const continued = try inside.conditional(
        try classContains(context, inside, class, some.payload()),
        try hit.ret(try hit.call(scan, .{
            .blob = blob,
            .index = next,
            .end = end,
            .class = class,
        })),
        try miss.ret(position),
    );
    const scanned = try step.match(byte, .{
        .some = try some.ret(continued),
        .none = try none.ret(position),
    });
    try context.define(scan, try body.ret(try body.conditional(
        try body.less(position, end),
        try step.ret(scanned),
        try stop.ret(position),
    )));
}

fn classContains(
    context: *horos.authoring.Context,
    body: anytype,
    class: anytype,
    byte: anytype,
) !*const horos.authoring.Value(horos.authoring.Shape(bool)) {
    const index = try context.schema(u64);
    const wide = try body.convertInteger(index, byte, .{});
    const failure = try context.literalFailure(u8, 1);
    const slot = try body.checked(.divide, wide, try body.constant(u64, 8), .{
        .overflow = failure,
        .division_by_zero = failure,
    });
    const bit = try body.bitwise(.@"and", wide, try body.constant(u64, 7));
    const bits = try body.blobByte(class, slot);
    const some = try body.caseOf(bits, "some");
    const none = try body.caseOf(bits, "none");
    const inside = some.body();
    const word = try inside.convertInteger(index, some.payload(), .{});
    const masked = try inside.bitwise(.@"and", word, try bitMask(inside, bit));
    const set = try inside.booleanNot(try inside.equal(masked, try inside.constant(u64, 0)));
    return body.match(bits, .{
        .some = try some.ret(set),
        .none = try none.ret(try none.body().constant(bool, false)),
    });
}

fn bitMask(body: anytype, bit: anytype) !*const horos.authoring.Value(horos.authoring.Shape(u64)) {
    var mask = try body.constant(u64, 1);
    for (1..8) |shift| {
        mask = try body.select(
            try body.equal(bit, try body.constant(u64, shift)),
            try body.constant(u64, @as(u64, 1) << @intCast(shift)),
            mask,
        );
    }
    return mask;
}
