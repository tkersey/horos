// Copyright (c) 2026 Boundary contributors. MIT license.
const std = @import("std");
const source = @import("../source.zig");
const p = @import("horos_data").program;
const pe = source.specialize;
const examples = source.specialization_examples;

fn variants(output: *const pe.Output, function: p.Id) usize {
    var count: usize = 0;
    for (output.functions.items) |proof| count += @intFromBool(proof.before == function);
    return count;
}

fn expectVariants(loop: examples.Loop, expected: usize) !void {
    const a = std.testing.allocator;
    var b = source.Builder.init(a);
    defer b.deinit();
    const fixture = try examples.build(&b, loop);
    var output = try pe.specialize(a, fixture.module, fixture.request);
    defer output.deinit();
    try std.testing.expectEqual(expected, variants(&output, fixture.loop));
    try pe.validate(a, fixture.module, fixture.request, &output);
    var compiled = try source.lower(a, output.module());
    compiled.deinit();
}

test "a loop counter that only indexes and bounds work keeps one residual body" {
    try expectVariants(.dynamic_bound, 1);
    try expectVariants(.carried, 1);
    try expectVariants(.mutual, 1);
}

test "a loop counter that decides control keeps one body per known value" {
    try expectVariants(.known_bound, 5);
    try expectVariants(.known_table, 5);
    try expectVariants(.callee_control, examples.keys_per_function);
}

test "a generalized callee assumption must follow from every call site" {
    const a = std.testing.allocator;
    var b = source.Builder.init(a);
    defer b.deinit();
    const fixture = try examples.build(&b, .dynamic_bound);
    var output = try pe.specialize(a, fixture.module, fixture.request);
    defer output.deinit();
    const loop = for (output.functions.items) |*proof| {
        if (proof.before == fixture.loop) break proof;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(.dynamic, std.meta.activeTag(loop.arguments[1]));
    const generalized = loop.arguments;
    var zero: [8]u8 = @splat(0);
    const word = output.original.variables[
        @intCast(output.original.functions[@intCast(fixture.loop)].parameters[1])
    ];
    const forged = try output.builder.allocator().dupe(pe.Knowledge, generalized);
    forged[1] = .{ .known = .{ .schema = word, .bytes = &zero } };
    loop.arguments = forged;
    try std.testing.expectError(
        error.InvalidSpecialization,
        pe.validate(a, fixture.module, fixture.request, &output),
    );
    loop.arguments = generalized;
    try pe.validate(a, fixture.module, fixture.request, &output);
}
