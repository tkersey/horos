const std = @import("std");
const ir = @import("activation.zig");
const image = @import("program_image.zig");
const admission = @import("state_admission.zig");
const state_image = @import("state_image.zig");
const ps = @import("process_state.zig");
const p = @import("program.zig");
const g = @import("graph.zig");
const a = std.testing.allocator;

const ordinary: ir.Program = .{
    .roots = .{ .entry = 0, .result = 0, .failure = 1 },
    .schemas = &.{ .u64, .unit },
    .constants = &.{.{ .schema = 0, .bytes = &.{ 42, 0, 0, 0, 0, 0, 0, 0 } }},
    .effects = &.{},
    .functions = &.{.{
        .entry = 0,
        .inputs = &.{},
        .layout = .{ .slots = &.{0} },
        .result = 0,
    }},
    .blocks = &.{.{
        .function = 0,
        .instructions = &.{.{ .opcode = .constant, .destination = 0 }},
        .terminator = .{ .return_value = 0 },
    }},
};

fn admit(program: ir.Program) !*image.Admitted {
    const bytes = try a.alloc(u8, try image.encodedLength(.unhinted(program)));
    defer a.free(bytes);
    _ = try image.encode(a, .unhinted(program), bytes);
    return image.Admitted.decode(a, bytes);
}

fn active(owner: *const image.Admitted) ps.State {
    return .{
        .program_identity = owner.identity(),
        .status = .active,
        .roots = .{ .current = .{ .id = 0 } },
        .nodes = &.{.{ .record = .{ .control = .{ .block = 0 } }, .activation = .{
            .position = 1,
            .scope = 0,
            .owners = &.{},
            .bindings = &.{.{
                .slot = 0,
                .value = .{ .schema = 0, .body = .{ .scalar = .{ 42, 0, 0, 0, 0, 0, 0, 0 } } },
            }},
        } }},
    };
}

fn cancelled(owner: *const image.Admitted) ps.State {
    return .{
        .program_identity = owner.identity(),
        .status = .cancelled,
        .roots = .{ .exit = .{ .id = 0 } },
        .nodes = &.{.{ .record = .{ .exit = .{
            .reason = .cancellation,
            .cancellation = .{ .text = "cancelled" },
        } } }},
    };
}

fn roundTrip(owner: *const image.Admitted, state: ps.State) !void {
    const expected = try state_image.emit(a, state);
    defer a.free(expected);
    try admission.validateAdmitted(a, owner, state);
    try admission.validateStable(a, owner.image(), state);
    var restored = try state_image.decodeGraph(a, expected);
    defer restored.deinit();
    try admission.validateAdmitted(a, owner, restored.state);
    const actual = try state_image.emit(a, restored.state);
    defer a.free(actual);
    try std.testing.expectEqualSlices(u8, expected, actual);
}

test "public-only state admission storage is independent of unrelated program blocks" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const storage = arena.allocator();
    var bytes: [2]usize = undefined;
    for ([_]usize{ 1, 512 }, 0..) |count, sample| {
        var program = ordinary;
        const functions = try storage.alloc(ir.Function, count);
        const blocks = try storage.alloc(ir.Block, count);
        for (functions, blocks, 0..) |*function, *block, id| {
            function.* = ordinary.functions[0];
            function.entry = id;
            block.* = ordinary.blocks[0];
            block.function = id;
        }
        program.functions = functions;
        program.blocks = blocks;
        const owner = try admit(program);
        defer owner.deinit();
        const state = active(owner);
        var counted = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
        try admission.validateAdmitted(counted.allocator(), owner, state);
        try std.testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
        bytes[sample] = counted.allocated_bytes;
        try roundTrip(owner, state);
    }
    try std.testing.expectEqual(bytes[0], bytes[1]);
}

test "public-only state admission rejects fabricated handler attachments and owned values" {
    const owner = try admit(ordinary);
    defer owner.deinit();
    const original = active(owner);
    var nodes = [_]ps.Node{
        original.nodes[0],
        .{ .record = .{ .attachment = .{
            .handler = .{ .id = 2 },
            .outer = null,
            .return_to = null,
        } } },
        .{ .record = .{ .handler = .{ .definition = 0, .state = &.{}, .evidence = null } } },
    };
    nodes[0].record.control.parent = .{ .id = 1 };
    var state = original;
    state.nodes = &nodes;
    try expectRejected(error.InvalidState, owner, state);
    nodes[0] = original.nodes[0];
    nodes[1] = .{ .record = .{ .aggregate = .{ .schema = 0, .tag = 0, .fields = &.{} } } };
    nodes[0].activation.?.bindings = &.{.{
        .slot = 0,
        .value = .{ .schema = 0, .body = .{ .owned = .{ .node = .{ .id = 1 } } } },
    }};
    state.nodes = nodes[0..2];
    try expectRejected(error.InvalidState, owner, state);
}

fn expectRejected(expected: anyerror, owner: *const image.Admitted, state: ps.State) !void {
    try std.testing.expectError(expected, admission.validateAdmitted(a, owner, state));
    try std.testing.expectError(expected, admission.validateStable(a, owner.image(), state));
}

test "state admission retains scoped-schema and handler analysis paths" {
    var scoped = ordinary;
    scoped.schemas = &.{ .u64, .unit, .{ .internal = .{ .region = 0 } } };
    scoped.scopes.region_count = 1;
    const scoped_owner = try admit(scoped);
    defer scoped_owner.deinit();
    try roundTrip(scoped_owner, active(scoped_owner));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const handled = try @import("evidence_forwarding_tests.zig").fixture(arena.allocator());
    const handler_owner = try admit(handled);
    defer handler_owner.deinit();
    try roundTrip(handler_owner, cancelled(handler_owner));
}

fn allocationFailure(allocator: std.mem.Allocator, owner: *const image.Admitted) !void {
    try admission.validateAdmitted(allocator, owner, active(owner));
}

test "public-only state admission releases every failed allocation" {
    const owner = try admit(ordinary);
    defer owner.deinit();
    try @import("allocation_testing.zig").check(a, allocationFailure, .{owner});
}

const closure_schema = 2;
const private_schemas: []const p.Schema = &.{
    .u64,
    .unit,
    .{ .internal = .{ .computation = .{ .parameters = &.{}, .result = 0 } } },
};
const unused_handler: []const ir.Handler = &.{.{
    .mode = .deep,
    .input = 0,
    .answer = 0,
    .return_function = 1,
    .clauses = &.{},
}};
const constant: []const ir.Instruction = &.{.{ .opcode = .constant, .destination = 0 }};

const closures: ir.Program = .{
    .roots = .{ .entry = 0, .result = 0, .failure = 1 },
    .schemas = private_schemas,
    .constants = ordinary.constants,
    .effects = &.{},
    .functions = &.{
        .{
            .entry = 0,
            .inputs = &.{},
            .layout = .{ .slots = &.{ 0, closure_schema } },
            .result = 0,
        },
        .{ .entry = 1, .inputs = &.{0}, .layout = .{ .slots = &.{0} }, .result = 0 },
        .{ .entry = 2, .inputs = &.{}, .layout = .{ .slots = &.{0} }, .result = 0 },
        .{ .entry = 3, .inputs = &.{}, .layout = .{ .slots = &.{0} }, .result = 0 },
    },
    .blocks = &.{
        .{
            .function = 0,
            .instructions = &.{.{ .opcode = .computation, .destination = 1, .immediate = 0 }},
            .terminator = .{ .apply = .{ .computation = 1, .arguments = &.{}, .next = .{
                .block = 4,
                .assignments = &.{.{ .destination = 0, .source = .returned }},
            } } },
        },
        .{ .function = 1, .instructions = &.{}, .terminator = .{ .return_value = 0 } },
        .{ .function = 2, .instructions = constant, .terminator = .{ .return_value = 0 } },
        .{ .function = 3, .instructions = constant, .terminator = .{ .return_value = 0 } },
        .{ .function = 0, .instructions = &.{}, .terminator = .{ .return_value = 0 } },
    },
    .handlers = unused_handler,
    .scopes = .{ .captures = &.{.{ .fields = &.{}, .use = .reusable }} },
    .constructors = &.{
        .{ .function = 2, .capture = 0, .schema = closure_schema },
        .{ .function = 3, .capture = 0, .schema = closure_schema },
    },
};

fn closureState(owner: *const image.Admitted, comptime constructor: p.Id) ps.State {
    const closure: g.Value = .{ .schema = closure_schema, .body = .{ .reference = .{ .id = 1 } } };
    return .{
        .program_identity = owner.identity(),
        .status = .active,
        .roots = .{ .current = .{ .id = 0 } },
        .nodes = &.{
            .{ .record = .{ .control = .{ .block = 0 } }, .activation = .{
                .position = 1,
                .scope = 0,
                .owners = &.{},
                .bindings = &.{.{ .slot = 1, .value = closure }},
            } },
            .{ .record = .{ .computation = .{
                .constructor = constructor,
                .environment = .{ .id = 2 },
            } } },
            .{ .record = .{ .environment = .{ .values = &.{}, .tail = null } } },
        },
    };
}

test "handler provenance still rejects a forged closure that private schemas alone admit" {
    for ([_][]const ir.Handler{ unused_handler, &.{} }) |handlers| {
        var program = closures;
        program.handlers = handlers;
        const owner = try admit(program);
        defer owner.deinit();
        try admission.validateAdmitted(a, owner, closureState(owner, 0));
        try admission.validateStable(a, .unhinted(program), closureState(owner, 0));
        if (handlers.len == 0) {
            try admission.validateAdmitted(a, owner, closureState(owner, 1));
        } else try expectRejected(error.InvalidOwnership, owner, closureState(owner, 1));
    }
}

fn widened(storage: std.mem.Allocator, base: ir.Program, count: usize) !ir.Program {
    const functions = try storage.alloc(ir.Function, base.functions.len + count);
    const blocks = try storage.alloc(ir.Block, base.blocks.len + count);
    @memcpy(functions[0..base.functions.len], base.functions);
    @memcpy(blocks[0..base.blocks.len], base.blocks);
    for (
        functions[base.functions.len..],
        blocks[base.blocks.len..],
        0..,
    ) |*function, *block, index| {
        function.* = ordinary.functions[0];
        function.entry = base.blocks.len + index;
        block.* = ordinary.blocks[0];
        block.function = base.functions.len + index;
    }
    var program = base;
    program.functions = functions;
    program.blocks = blocks;
    return program;
}

test "handlers or private schemas still derive provenance for every program block" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var handled = ordinary;
    handled.functions = &.{
        ordinary.functions[0],
        .{ .entry = 1, .inputs = &.{0}, .layout = .{ .slots = &.{0} }, .result = 0 },
    };
    handled.blocks = &.{
        ordinary.blocks[0],
        .{ .function = 1, .instructions = &.{}, .terminator = .{ .return_value = 0 } },
    };
    handled.handlers = unused_handler;
    var private = ordinary;
    private.schemas = private_schemas;
    for ([_]ir.Program{ handled, private }) |base| {
        var bytes: [2]usize = undefined;
        for ([_]usize{ 1, 512 }, &bytes) |count, *requested| {
            const owner = try admit(try widened(arena.allocator(), base, count));
            defer owner.deinit();
            var counted = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
            try admission.validateAdmitted(counted.allocator(), owner, active(owner));
            requested.* = counted.allocated_bytes;
            try @import("allocation_testing.zig").check(a, allocationFailure, .{owner});
        }
        try std.testing.expect(bytes[1] > bytes[0]);
    }
}

const cleanup_owned = "test/authoring-baseline/source-cleanup-disposal-owned.bpi3";
const cleanup_nested = "test/fixtures/cleanup-nested.bpi3";

fn fixtureBytes(comptime path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .unlimited);
}

fn cleanupProgram(comptime path: []const u8) !*image.Admitted {
    const bytes = try fixtureBytes(path);
    defer a.free(bytes);
    return image.Admitted.decode(a, bytes);
}

fn cleanupCut(comptime name: []const u8) !state_image.Owned {
    const bytes = try fixtureBytes("test/fixtures/cleanup-" ++ name ++ ".pst3");
    defer a.free(bytes);
    return state_image.decodeGraph(a, bytes);
}

fn checkCut(owner: *const image.Admitted, cut: ps.State, expected: ?anyerror) !void {
    var ordered = try state_image.canonicalize(a, cut);
    defer ordered.deinit();
    if (expected) |err| return expectRejected(err, owner, ordered.state);
    try roundTrip(owner, ordered.state);
}

test "a captured cleanup scopes its discarded one-shot at the owning return" {
    const owner = try cleanupProgram(cleanup_owned);
    defer owner.deinit();
    var cut = try cleanupCut("captured");
    defer cut.deinit();
    const nodes = @constCast(cut.state.nodes);
    const cleanup = nodes[8].record.cleanup_return;
    const saved = &nodes[cleanup.exit.id].record.exit;
    cut.state.roots.exit = null;
    try checkCut(owner, cut.state, null);
    const captured = &nodes[6].record.one_shot.delimiter;
    const discarded = &nodes[17].record.one_shot.delimiter;
    std.mem.swap(g.NodeRef, captured, discarded);
    try checkCut(owner, cut.state, error.InvalidScope);
    std.mem.swap(g.NodeRef, captured, discarded);
    saved.outer = cleanup.exit;
    try checkCut(owner, cut.state, error.InvalidState);
    saved.outer = null;
    saved.reason = .{ .normal = saved.discarded[0] };
    saved.discarded = &.{};
    saved.cancellation = null;
    saved.stop = cleanup.parent;
    try checkCut(owner, cut.state, null);
    cut.state.roots.exit = cleanup.exit;
    try checkCut(owner, cut.state, error.CapturedExitOnLiveChain);
}

test "disposal retains the captured exit apart from its driver" {
    const owner = try cleanupProgram(cleanup_owned);
    defer owner.deinit();
    var cut = try cleanupCut("disposing");
    defer cut.deinit();
    const nodes = @constCast(cut.state.nodes);
    const active_exit = cut.state.roots.exit.?;
    const driver = &nodes[active_exit.id].record.exit;
    const saved = nodes[2].record.cleanup_return.exit;
    driver.outer = null;
    try checkCut(owner, cut.state, null);
    driver.outer = saved;
    try checkCut(owner, cut.state, error.CapturedExitOnLiveChain);
    driver.* = .{ .reason = .{ .failure = .{ .schema = 0, .body = .{ .scalar = @splat(0) } } } };
    const after = nodes[5].record.attachment.return_to.?;
    const parent = nodes[after.id].record.continuation.parent;
    nodes[after.id] = .{ .record = .{ .disposal_return = .{
        .schema = 12,
        .parent = parent,
    } } };
    try checkCut(owner, cut.state, null);
    const parked = &nodes[saved.id].record.exit;
    driver.outer = saved;
    try checkCut(owner, cut.state, error.CapturedExitOnLiveChain);
    driver.outer = null;
    parked.outer = active_exit;
    cut.state.roots.exit = saved;
    try checkCut(owner, cut.state, error.InvalidState);
    cut.state.roots.exit = active_exit;
    const discarded = [_]g.Value{parked.reason.normal};
    parked.* = .{
        .reason = .cancellation,
        .cancellation = .{ .text = "stop" },
        .discarded = &discarded,
    };
    try checkCut(owner, cut.state, error.InvalidState);
    const count = nodes.len;
    const marked = try cut.arena.allocator().alloc(ps.Node, count + 1);
    @memcpy(marked[0..count], nodes);
    const cleanup = &marked[2].record.cleanup_return;
    marked[count] = .{ .record = .{ .disposal_return = .{
        .schema = 12,
        .parent = cleanup.parent,
    } } };
    cleanup.parent = .{ .id = count };
    cut.state.nodes = marked;
    try checkCut(owner, cut.state, null);
    marked[active_exit.id].record.exit.outer = saved;
    try checkCut(owner, cut.state, error.CapturedExitOnLiveChain);
}

test "a cleanup started by disposal can fail above the cancellation it owns" {
    const owner = try cleanupProgram("test/fixtures/cleanup-disposal-fault.bpi3");
    defer owner.deinit();
    var cut = try cleanupCut("disposal-fault");
    defer cut.deinit();
    const failure = cut.state.nodes[cut.state.roots.exit.?.id].record.exit;
    try std.testing.expect(failure.reason == .failure);
    const cursor = cut.state.nodes[cut.state.roots.current.?.id].record.unwind.cursor.?;
    const saved = cut.state.nodes[cursor.id].record.cleanup_return.exit;
    try std.testing.expectEqual(saved, failure.outer.?);
    try std.testing.expect(cut.state.nodes[saved.id].record.exit.reason == .cancellation);
    try roundTrip(owner, cut.state);
    const nodes = @constCast(cut.state.nodes);
    nodes[cut.state.roots.exit.?.id].record.exit.outer = null;
    try checkCut(owner, cut.state, error.InvalidState);
}

test "a resumed cleanup with no ambient exit restores the saved head" {
    const owner = try cleanupProgram(cleanup_nested);
    defer owner.deinit();
    var cut = try cleanupCut("resumed");
    defer cut.deinit();
    try checkCut(owner, cut.state, null);
    cut.state.roots.exit = null;
    try checkCut(owner, cut.state, error.InvalidState);
}

test "a returning unwind cannot skip the enclosing cleanup" {
    const owner = try cleanupProgram(cleanup_nested);
    defer owner.deinit();
    var cut = try cleanupCut("resumed");
    defer cut.deinit();
    const nodes = @constCast(cut.state.nodes);
    const current = &nodes[cut.state.roots.current.?.id];
    const cleanup = nodes[current.record.control.parent.?.id].record.cleanup_return;
    current.* = .{ .record = .{ .unwind = .{ .cursor = cleanup.parent } } };
    cut.state.status = .unwinding;
    cut.state.roots.evidence = null;
    try checkCut(owner, cut.state, null);
    const exit = &nodes[cleanup.exit.id].record.exit;
    exit.stop = nodes[exit.outer.?.id].record.exit.stop;
    try checkCut(owner, cut.state, error.InvalidState);
}

test "resumption defers a saved cancellation across an ambient disposal" {
    const owner = try cleanupProgram(cleanup_nested);
    defer owner.deinit();
    var cut = try cleanupCut("resumed");
    defer cut.deinit();
    const storage = cut.arena.allocator();
    const count = cut.state.nodes.len;
    const nodes = try storage.alloc(ps.Node, count + 2);
    @memcpy(nodes[0..count], cut.state.nodes);
    cut.state.nodes = nodes;
    const delimiter = nodes[7].record.attachment;
    const caller = &nodes[delimiter.return_to.?.id].record.continuation;
    const schema = owner.program().handlers[0].clauses[0].resumption;
    nodes[count] = .{ .record = .{ .disposal_return = .{
        .schema = schema,
        .parent = caller.parent,
    } } };
    caller.parent = .{ .id = count };
    const unit: g.Value = .{ .schema = 0, .body = .{ .scalar = @splat(0) } };
    const ambient: g.NodeRef = .{ .id = count + 1 };
    nodes[ambient.id] = .{ .record = .{ .exit = .{ .reason = .{ .failure = unit } } } };
    const inner = cut.state.roots.exit.?;
    const outer = nodes[inner.id].record.exit.outer.?;
    const tail = &nodes[outer.id].record.exit;
    cut.state.roots.exit = ambient;
    try checkCut(owner, cut.state, error.InvalidState);
    tail.outer = ambient;
    cut.state.roots.exit = inner;
    try checkCut(owner, cut.state, null);
    tail.* = .{ .reason = .cancellation, .cancellation = .{ .text = "stop" } };
    cut.state.roots.exit = ambient;
    try checkCut(owner, cut.state, null);
    tail.outer = ambient;
    cut.state.roots.exit = inner;
    try checkCut(owner, cut.state, error.InvalidState);
}

test "captured cleanup exits follow the frame order up to their delimiter" {
    const owner = try cleanupProgram(cleanup_nested);
    defer owner.deinit();
    var cut = try cleanupCut("nested");
    defer cut.deinit();
    const count = cut.state.nodes.len;
    const nodes = try cut.arena.allocator().alloc(ps.Node, count + 1);
    @memcpy(nodes[0..count], cut.state.nodes);
    nodes[count] = .{ .record = .{ .exit = .{
        .reason = .cancellation,
        .cancellation = .{ .text = "stop" },
    } } };
    cut.state.nodes = nodes;
    const inner = &nodes[4].record.cleanup_return;
    const outer = &nodes[7].record.cleanup_return;
    const first = &nodes[inner.exit.id].record.exit;
    const last = &nodes[outer.exit.id].record.exit;
    cut.state.roots.exit = null;
    try checkCut(owner, cut.state, null);
    first.outer = null;
    try checkCut(owner, cut.state, error.InvalidState);
    last.outer = inner.exit;
    try checkCut(owner, cut.state, error.InvalidState);
    last.outer = .{ .id = count };
    first.outer = outer.exit;
    try checkCut(owner, cut.state, error.InvalidState);
    last.outer = null;
    const inner_stop = first.stop;
    first.stop = last.stop;
    try checkCut(owner, cut.state, error.InvalidState);
    first.stop = inner_stop;
    const token = nodes[2].record.one_shot;
    nodes[2].record = .{ .multi_template = token };
    try checkCut(owner, cut.state, error.InvalidOwnership);
    nodes[2].record = .{ .one_shot = token };
    outer.exit = inner.exit;
    try checkCut(owner, cut.state, error.InvalidOwnership);
}

test "a captured disposal retains its local unwind driver" {
    const baseline = "test/authoring-baseline/source-cleanup-disposal-running.bpi3";
    const owner = try cleanupProgram(baseline);
    defer owner.deinit();
    var cut = try cleanupCut("captured-disposal");
    defer cut.deinit();
    const nodes = @constCast(cut.state.nodes);
    const driver = &nodes[cut.state.roots.exit.?.id].record.exit;
    cut.state.roots.exit = null;
    try checkCut(owner, cut.state, null);
    const marker = &nodes[driver.stop.?.id];
    const after = marker.record.continuation;
    const block = owner.program().blocks[after.source_block];
    const slots = owner.program().functions[block.function].layout.slots;
    marker.* = .{ .record = .{ .disposal_return = .{
        .schema = slots[block.terminator.dispose.owned],
        .parent = after.parent,
    } } };
    driver.* = .{ .reason = .cancellation, .cancellation = .{ .text = "stop" } };
    try checkCut(owner, cut.state, null);
}

const cleanup_recapture = "test/fixtures/cleanup-recapture.bpi3";
const cleanup_local_primary = "test/fixtures/cleanup-local-primary.bpi3";

test "a recaptured cleanup keeps its abandoned stop at the disposal caller" {
    const owner = try cleanupProgram(cleanup_recapture);
    defer owner.deinit();
    var kept = try cleanupCut("recaptured-true");
    defer kept.deinit();
    try checkCut(owner, kept.state, null);
    var cut = try cleanupCut("recaptured-false");
    defer cut.deinit();
    try checkCut(owner, cut.state, null);
    const nodes = @constCast(cut.state.nodes);
    const clause = nodes[cut.state.roots.current.?.id].record.control;
    const cleanup = nodes[8].record.cleanup_return;
    const saved = &nodes[cleanup.exit.id].record.exit;
    const stop = saved.stop.?;
    try std.testing.expectEqual(stop, clause.parent.?);
    cut.state.roots.exit = cleanup.exit;
    try checkCut(owner, cut.state, error.CapturedExitOnLiveChain);
    cut.state.roots.exit = null;
    saved.stop = nodes[stop.id].record.continuation.parent;
    try checkCut(owner, cut.state, error.InvalidState);
    saved.stop = stop;
    saved.* = .{ .reason = .cancellation, .cancellation = .{ .text = "stop" }, .stop = stop };
    try checkCut(owner, cut.state, error.InvalidState);
}

test "a recaptured cleanup drives the disposal it captured toward its caller" {
    const owner = try cleanupProgram(cleanup_owned);
    defer owner.deinit();
    var cut = try cleanupCut("recaptured-owned");
    defer cut.deinit();
    try checkCut(owner, cut.state, null);
    const nodes = @constCast(cut.state.nodes);
    const cleanup = nodes[9].record.cleanup_return;
    cut.state.roots.exit = cleanup.exit;
    try checkCut(owner, cut.state, error.CapturedExitOnLiveChain);
}

test "a resumed cleanup's own cancellation stays parked until that cleanup returns" {
    const owner = try cleanupProgram(cleanup_local_primary);
    defer owner.deinit();
    var cut = try cleanupCut("parked-cancellation");
    defer cut.deinit();
    try checkCut(owner, cut.state, null);
    const nodes = @constCast(cut.state.nodes);
    const inner = nodes[1].record.cleanup_return.exit;
    const outer = cut.state.roots.exit.?;
    const parked = &nodes[inner.id].record.exit;
    try std.testing.expect(parked.reason == .cancellation and parked.outer == null);
    parked.outer = outer;
    cut.state.roots.exit = inner;
    try checkCut(owner, cut.state, error.InvalidState);
}

test "a returned cleanup links its own cancellation beneath the running outer cleanup" {
    const owner = try cleanupProgram(cleanup_local_primary);
    defer owner.deinit();
    inline for (.{ "linked-release", "linked-owned" }) |name| {
        var owned_cut = try cleanupCut(name);
        defer owned_cut.deinit();
        try checkCut(owner, owned_cut.state, null);
    }
    var cut = try cleanupCut("linked-cancellation");
    defer cut.deinit();
    try checkCut(owner, cut.state, null);
    const nodes = @constCast(cut.state.nodes);
    const driver = &nodes[cut.state.roots.exit.?.id].record.exit;
    const ambient = driver.outer.?;
    try std.testing.expect(nodes[ambient.id].record.exit.cancellation != null);
    const original = driver.*;
    driver.outer = null;
    try checkCut(owner, cut.state, error.InvalidState);
    driver.* = original;
    const failure: g.Value = .{
        .schema = owner.program().roots.failure,
        .body = .{ .scalar = @splat(0) },
    };
    driver.reason = .{ .failure = failure };
    try checkCut(owner, cut.state, error.InvalidState);
    driver.* = original;
    const failures = [_]g.Value{failure};
    driver.cleanup_failures = &failures;
    try checkCut(owner, cut.state, error.InvalidState);
    driver.* = original;
    driver.cancellation = null;
    try checkCut(owner, cut.state, error.InvalidState);
    driver.* = original;
    try checkCut(owner, cut.state, null);
}

const cleanup_disposal = "test/authoring-baseline/source-cleanup-disposal.bpi3";
const cleanup_running = "test/authoring-baseline/source-cleanup-disposal-running.bpi3";

test "a disposed recapture parks its cleanup's abandoned stop at or above the disposal" {
    inline for (.{
        .{ cleanup_disposal, "disposed-caller" },
        .{ cleanup_running, "disposed-boundary" },
    }) |case| {
        const owner = try cleanupProgram(case[0]);
        defer owner.deinit();
        var cut = try cleanupCut(case[1]);
        defer cut.deinit();
        try checkCut(owner, cut.state, null);
        const nodes = cut.state.nodes;
        const parked = nodes[nodes[2].record.cleanup_return.exit.id].record.exit;
        try std.testing.expect(parked.reason == .abandoned and parked.outer == null);
        const driver = nodes[cut.state.roots.exit.?.id].record.exit;
        try std.testing.expect(driver.reason == .abandoned);
        try std.testing.expect(driver.stop.?.id != parked.stop.?.id);
    }
}
