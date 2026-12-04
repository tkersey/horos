// Copyright (c) 2026 Boundary contributors. MIT license.
const std = @import("std");
const horos = @import("horos");
const examples = horos.source.specialization_examples;

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    try output.interface.writeByte('[');
    for (examples.all, 0..) |loop, index| {
        var b = horos.source.Builder.init(init.gpa);
        defer b.deinit();
        const fixture = try examples.build(&b, loop);
        var specialized = try horos.source.specialize.specialize(
            init.gpa,
            fixture.module,
            fixture.request,
        );
        defer specialized.deinit();
        var variants: usize = 0;
        for (specialized.functions.items) |proof| {
            variants += @intFromBool(proof.before == fixture.loop);
        }
        if (index != 0) try output.interface.writeByte(',');
        try std.json.Stringify.value(.{
            .loop = loop,
            .variants = variants,
            .original = fixture.module,
            .specialized = specialized.module(),
        }, .{ .emit_strings_as_arrays = true }, &output.interface);
    }
    try output.interface.writeAll("]\n");
    try output.interface.flush();
}
