// Copyright (c) 2026 Boundary contributors. MIT license.
//! Pure type, scope, and custody admission of portable machine positions.
const std = @import("std");
const p = @import("program.zig");
const g = @import("graph.zig");
const a = @import("admission.zig");
const scalar = @import("scalar.zig");
const image = @import("program_image.zig");
const contracts = @import("contracts.zig");
const traits = @import("traits.zig");
const borrows = @import("borrow_flow.zig");
const state_effects = @import("state_effects.zig");
const provenance = @import("control_provenance.zig");
pub const Error = image.Error || @import("activation_ownership.zig").Error || error{
    CapturedExitOnLiveChain,
    InvalidState,
    InvalidScope,
};

const ReturnPath = enum {
    normal,
    disposal,
    invalid,

    fn accepts(self: ReturnPath, exit: ?g.NodeRef) bool {
        return self == .normal or (self == .disposal and exit != null);
    }
};

pub fn node(state: anytype, reference: g.NodeRef) Error!g.Node {
    if (reference.id >= state.nodes.len) return error.InvalidReference;
    return state.nodes[@intCast(reference.id)];
}
pub fn next(term: @import("activation.zig").Terminator) ?@import("activation.zig").Edge {
    return switch (term) {
        .call => |v| v.next,
        .perform => |v| v.next,
        .apply => |v| v.next,
        .handle => |v| v.next,
        .resume_value => |v| v.next,
        .resume_with => |v| v.next,
        .resume_computation => |v| v.next,
        .dispose => |v| v.next,
        .protect => |v| v.next,
        .with_region => |v| v.next,
        else => null,
    };
}
fn isFrame(record: g.Node) bool {
    return record == .control or
        record == .continuation or
        record == .attachment or
        record == .region_scope or
        record == .injection or
        record == .protection or
        record == .cleanup_return or
        record == .disposal_return or
        record == .unwind;
}
fn frameParent(record: g.Node) ?g.NodeRef {
    return switch (record) {
        .control => |v| v.parent,
        .continuation => |v| v.parent,
        .attachment => |v| v.return_to,
        .region_scope => |v| v.return_to,
        .injection => |v| v.continuation,
        .protection => |v| v.return_to,
        .cleanup_return => |v| v.parent,
        .disposal_return => |v| v.parent,
        .unwind => |v| v.cursor,
        else => null,
    };
}
fn treeParent(record: g.Node) ?g.NodeRef {
    if (record == .region) return record.region.outer;
    // Cutting custody at a delimiter preserves its borrowed lexical evidence.
    if (record == .attachment and
        record.attachment.phase == .suspended)
        return record.attachment.outer;
    return frameParent(record);
}

const stable_ir = @import("activation.zig");
const ps = @import("process_state.zig");
const StateView = struct {
    program_identity: [32]u8,
    status: ps.Status,
    roots: g.Roots,
    nodes: []const g.Node,
    blobs: []const g.Blob,
};

pub fn validateStable(
    allocator: std.mem.Allocator,
    subject: image.Image,
    state: ps.State,
) Error!void {
    var verified = try image.identityWithFlow(allocator, subject, null);
    defer verified.deinit();
    if (!std.mem.eql(u8, &state.program_identity, &verified.identity)) return error.InvalidState;
    var view = verified.facts.view();
    return validateStableRecords(allocator, subject.program, state, &view, null);
}

/// Only the opaque immutable byte-admitted owner can supply reusable facts.
pub fn validateAdmitted(
    allocator: std.mem.Allocator,
    admitted: *const @import("program_image.zig").Admitted,
    state: ps.State,
) Error!void {
    if (!std.mem.eql(u8, &state.program_identity, &admitted.identity())) return error.InvalidState;
    var analysis = try admitted.analysis(allocator);
    defer analysis.deinit();
    return validateStableRecords(allocator, admitted.program(), state, &analysis.facts, admitted);
}

fn validateStableRecords(
    allocator: std.mem.Allocator,
    program: stable_ir.Program,
    state: ps.State,
    view: *@import("activation_flow.zig").View,
    admitted: ?*const @import("program_image.zig").Admitted,
) Error!void {
    try @import("state_image.zig").checkGraph(allocator, state);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const records = try scratch.allocator().alloc(g.Node, state.nodes.len);
    const frames = try scratch.allocator().alloc(?ps.Activation, state.nodes.len);
    for (records, frames, state.nodes) |*record, *frame, source| {
        record.* = source.record;
        frame.* = source.activation;
    }
    return validateInternal(allocator, program, .{
        .program_identity = state.program_identity,
        .status = state.status,
        .roots = state.roots,
        .nodes = records,
        .blobs = state.blobs,
    }, frames, view, admitted);
}

fn validateInternal(
    allocator: std.mem.Allocator,
    program: stable_ir.Program,
    state: StateView,
    activations: []const ?ps.Activation,
    flow: ?*@import("activation_flow.zig").View,
    admitted: ?*const @import("program_image.zig").Admitted,
) Error!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const temporary = arena.allocator();
    var context = try initContext(temporary, program, state, activations, flow, admitted);
    try validateRoots(state);
    try countCustody(&context);
    try context.frameForest();
    try context.exits();
    const returning = switch (state.status) {
        .active, .yielded => state.roots.current,
        .parked => (try node(state, state.roots.pending.?)).pending.continuation,
        .unwinding, .completed, .failed, .cancelled => null,
    };
    if (returning) |ref| if (!context.return_path[@intCast(ref.id)].accepts(state.roots.exit))
        return error.InvalidState;
    context.effect_check = try Context.EffectCheck.init(
        temporary,
        program,
        state,
        context.captured_delimiters,
        context.frame_children,
        context.enter,
        context.leave,
        if (admitted) |owner| owner.effectFacts() else null,
    );
    context.effect_check.?.activations = activations;
    context.effect_check.?.control = context.control.analysis();
    for (state.blobs) |blob| try a.value(
        temporary,
        program.schemas,
        context.facts,
        .{ .schema = blob.schema, .bytes = blob.bytes },
    );
    var pending_count: usize = 0;
    for (state.nodes, 0..) |record, id| {
        try context.checkRecord(record, id);
        if (record == .pending) pending_count += 1;
    }
    // Frame custody prevents a dormant capture from sharing the live control
    // spine. Every suspended delimiter must belong to one such capture.
    for (state.nodes, context.captured_delimiters) |record, captured| {
        if (record == .attachment and record.attachment.phase == .suspended and captured == null)
            return error.InvalidState;
    }
    if (pending_count != @as(
        usize,
        if (state.roots.pending != null) 1 else 0,
    )) return error.InvalidState;
    try context.valueScopes();
    try validateOwnership(&context);
    if (context.control.analysis()) |control|
        try control.validateState(temporary, state.nodes, activations);
    try context.effect_check.?.futureCaptures(&context, Context.visitFutureCapture);
}

fn countCustody(context: *Context) Error!void {
    const state = context.state;
    const program = context.program;
    try context.custodian(state.roots.current, null);
    // Count custody before following captures, so shared forged control rejects in O(N).
    for (state.nodes, 0..) |record, id| {
        try context.custodian(frameParent(record), .{ .id = id });
        switch (record) {
            .attachment => |attachment| {
                // Every semantic traversal may follow this link, regardless of node order.
                const activation = try node(state, attachment.handler);
                if (activation != .handler or activation.handler.definition >= program.handlers.len)
                    return error.InvalidState;
            },
            .one_shot, .multi_template => |v| {
                try context.custodian(v.capture, .{ .id = id });
                if (try node(state, v.delimiter) != .attachment) return error.InvalidState;
                const captured = &context.captured_delimiters[@intCast(v.delimiter.id)];
                if (captured.* != null) return error.InvalidOwnership;
                captured.* = v.schema;
            },
            .pending => |v| try context.custodian(v.continuation, .{ .id = id }),
            .computation => |v| {
                if (v.environment.id >= state.nodes.len) return error.InvalidReference;
                context.environments[@intCast(v.environment.id)] += 1;
            },
            .region_scope => |scope| {
                if (try node(state, scope.region) != .region) return error.InvalidState;
                context.region_owners[@intCast(scope.region.id)] += 1;
            },
            .protection => |scope| {
                try context.ownObligation(scope.obligation);
                if (scope.loan) |loan| {
                    if (try node(state, loan) != .region) return error.InvalidState;
                    context.region_owners[@intCast(loan.id)] += 1;
                    const obligation = (try node(state, scope.obligation.node)).obligation;
                    const resource = obligation.resource orelse return error.InvalidState;
                    if (resource.body != .owned) return error.InvalidOwnership;
                    context.loan_resources[@intCast(loan.id)] = resource.body.owned.node;
                }
            },
            .cleanup_return => |cleanup| try context.ownObligation(cleanup.obligation),
            else => {},
        }
    }
    for (
        state.nodes,
        context.custody,
    ) |record, count| if (isFrame(record) and count != 1) return error.InvalidOwnership;
    for (
        state.nodes,
        context.region_owners,
    ) |record, count| if (record == .region and count != 1) return error.InvalidOwnership;
}

fn validateOwnership(context: *Context) Error!void {
    const state = context.state;
    const program = context.program;
    for (
        state.nodes,
        context.owned,
        context.environments,
    ) |record, owned, environment_owners| switch (record) {
        .one_shot, .package, .resource => if (owned != 1) return error.InvalidOwnership,
        .obligation => if (owned != 1) return error.InvalidOwnership,
        .computation => |closure| {
            const constructor = program.constructors[@intCast(closure.constructor)];
            if (owned != @as(
                usize,
                if (context.uses.copy[@intCast(constructor.schema)]) 0 else 1,
            )) return error.InvalidOwnership;
        },
        .aggregate => |aggregate| if (owned != @as(
            usize,
            if (context.uses.copy[@intCast(aggregate.schema)]) 0 else 1,
        )) return error.InvalidOwnership,
        .environment => |environment| {
            for (environment.values) |value| if (!context.uses.copy[
                @intCast(value.schema)
            ] and environment_owners != 1) return error.InvalidOwnership;
        },
        else => if (owned != 0) return error.InvalidOwnership,
    };
}

fn initContext(
    temporary: std.mem.Allocator,
    program: stable_ir.Program,
    state: StateView,
    activations: []const ?ps.Activation,
    flow: ?*@import("activation_flow.zig").View,
    admitted: ?*const @import("program_image.zig").Admitted,
) Error!Context {
    const facts = if (admitted) |owner|
        owner.schemaFacts()
    else
        try a.schemas(temporary, program.schemas);
    const context: Context = .{
        .allocator = temporary,
        .program = program,
        .control = try Control.derive(temporary, program, facts.exportable),
        .state = state,
        .activations = activations,
        .flow = flow,
        .facts = facts,
        .uses = if (admitted) |owner| owner.traits() else try traits.derive(
            temporary,
            program.schemas,
        ),
        .custody = try temporary.alloc(usize, state.nodes.len),
        .owned = try temporary.alloc(usize, state.nodes.len),
        .environments = try temporary.alloc(usize, state.nodes.len),
        .region_owners = try temporary.alloc(usize, state.nodes.len),
        .loan_resources = try temporary.alloc(?g.NodeRef, state.nodes.len),
        .captured_delimiters = try temporary.alloc(?p.Id, state.nodes.len),
        .frame_children = try temporary.alloc(?g.NodeRef, state.nodes.len),
        .return_path = try temporary.alloc(ReturnPath, state.nodes.len),
        .enter = try temporary.alloc(usize, state.nodes.len),
        .leave = try temporary.alloc(usize, state.nodes.len),
    };
    @memset(context.custody, 0);
    @memset(context.owned, 0);
    @memset(context.environments, 0);
    @memset(context.region_owners, 0);
    @memset(context.loan_resources, null);
    @memset(context.captured_delimiters, null);
    @memset(context.frame_children, null);
    return context;
}

fn validateRoots(state: StateView) Error!void {
    if (state.roots.detached.len != 0) return error.InvalidState;
    switch (state.status) {
        .completed, .failed, .cancelled => {
            if (state.roots.current != null or
                state.roots.pending != null or
                state.roots.evidence != null or
                state.roots.exit == null)
                return error.InvalidState;
        },
        .active, .yielded => {
            if (state.roots.current == null or
                state.roots.pending != null)
                return error.InvalidState;
            const current = try node(state, state.roots.current.?);
            if (current != .control or !std.meta.eql(
                current.control.evidence,
                state.roots.evidence,
            )) return error.InvalidState;
        },
        .parked => {
            if (state.roots.current != null or
                state.roots.pending == null)
                return error.InvalidState;
            const pending = try node(state, state.roots.pending.?);
            if (pending != .pending) return error.InvalidState;
            const saved = try node(state, pending.pending.continuation);
            if (saved != .continuation or !std.meta.eql(
                saved.continuation.evidence,
                state.roots.evidence,
            )) return error.InvalidState;
        },
        .unwinding => {
            if (state.roots.current == null or
                state.roots.pending != null or
                state.roots.evidence != null or
                state.roots.exit == null)
                return error.InvalidState;
            if (try node(state, state.roots.current.?) != .unwind) return error.InvalidState;
        },
    }
}

const Program = stable_ir.Program;
const Block = std.meta.Elem(@FieldType(Program, "blocks"));
const Control = union(enum) {
    exportable: ?*const provenance.Analysis,
    scoped: *const provenance.Analysis,

    const imports: []const p.Id = &.{};
    const component = false;

    fn derive(
        allocator: std.mem.Allocator,
        program: Program,
        exportable: []const bool,
    ) Error!Control {
        if (!std.mem.allEqual(bool, exportable, true))
            return .{ .scoped = try provenance.derive(allocator, program, imports, component) };
        if (!provenance.analyzesValues(program, imports, component)) return .{ .exportable = null };
        return .{ .exportable = try provenance.derive(allocator, program, imports, component) };
    }

    fn analysis(self: Control) ?*const provenance.Analysis {
        return switch (self) {
            .exportable => |control| control,
            .scoped => |control| control,
        };
    }
};

test "exportable state control derives provenance exactly when it analyzes values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const handled: Program = .{
        .roots = .{ .entry = 0, .result = 0, .failure = 1 },
        .schemas = &.{ .u64, .unit },
        .constants = &.{.{ .schema = 0, .bytes = &.{ 42, 0, 0, 0, 0, 0, 0, 0 } }},
        .effects = &.{},
        .functions = &.{
            .{ .entry = 0, .inputs = &.{}, .layout = .{ .slots = &.{0} }, .result = 0 },
            .{ .entry = 1, .inputs = &.{0}, .layout = .{ .slots = &.{0} }, .result = 0 },
        },
        .blocks = &.{
            .{
                .function = 0,
                .instructions = &.{.{ .opcode = .constant, .destination = 0 }},
                .terminator = .{ .return_value = 0 },
            },
            .{ .function = 1, .instructions = &.{}, .terminator = .{ .return_value = 0 } },
        },
        .handlers = &.{.{
            .mode = .deep,
            .input = 0,
            .answer = 0,
            .return_function = 1,
            .clauses = &.{},
        }},
    };
    var unhandled = handled;
    unhandled.handlers = &.{};
    var observed: [2]bool = @splat(false);
    for ([_]Program{ handled, unhandled }) |program| {
        const facts = try a.schemas(allocator, program.schemas);
        const control = try Control.derive(allocator, program, facts.exportable);
        const derived = try provenance.derive(
            allocator,
            program,
            Control.imports,
            Control.component,
        );
        try std.testing.expect(control == .exportable);
        try std.testing.expectEqual(derived.precise(), control.exportable != null);
        if (control.exportable) |analysis| try std.testing.expect(analysis.precise());
        observed[@intFromBool(derived.precise())] = true;
    }
    try std.testing.expect(observed[0] and observed[1]);
}

const ExitCustody = struct {
    owner: ?g.NodeRef = null,
    live: bool = false,
    inner: ?g.NodeRef = null,
    deferred_to: ?g.NodeRef = null,
    disposal_driver: ?g.NodeRef = null,
    bounding_stop: ?g.NodeRef = null,
};

const Context = struct {
    const EffectCheck = state_effects.CheckFor(Program, StateView);
    const BorrowFlow = borrows.StableFlow;
    allocator: std.mem.Allocator,
    program: Program,
    control: Control,
    state: StateView,
    activations: []const ?ps.Activation,
    flow: ?*@import("activation_flow.zig").View,
    facts: a.SchemaFacts,
    uses: traits.Facts,
    custody: []usize,
    owned: []usize,
    environments: []usize,
    region_owners: []usize,
    loan_resources: []?g.NodeRef,
    captured_delimiters: []?p.Id,
    frame_children: []?g.NodeRef,
    exit_custody: []ExitCustody = &.{},
    return_path: []ReturnPath,
    effect_check: ?EffectCheck = null,
    enter: []usize,
    leave: []usize,

    fn ownObligation(self: *Context, owned: g.OwnedRef) Error!void {
        if (try node(self.state, owned.node) != .obligation) return error.InvalidState;
        self.owned[@intCast(owned.node.id)] += 1;
        if (self.owned[@intCast(owned.node.id)] > 1) return error.InvalidOwnership;
    }

    fn indexExits(self: Context) Error!?g.NodeRef {
        var tail: ?g.NodeRef = null;
        var cursor = self.state.roots.exit;
        while (cursor) |ref| {
            const record = try node(self.state, ref);
            const info = &self.exit_custody[@intCast(ref.id)];
            if (record != .exit or info.live) return error.InvalidState;
            if (record.exit.reason == .abandoned) {
                const stop = record.exit.stop orelse return error.InvalidState;
                const destination = &self.exit_custody[@intCast(stop.id)].disposal_driver;
                if (destination.* != null) return error.InvalidState;
                destination.* = ref;
            }
            info.live = true;
            tail = ref;
            cursor = record.exit.outer;
        }
        for (self.state.nodes, 0..) |record, id| {
            if (record == .exit) {
                const outer = record.exit.outer orelse continue;
                if (try node(self.state, outer) != .exit) return error.InvalidState;
                const inner = &self.exit_custody[@intCast(outer.id)].inner;
                if (inner.* != null) return error.InvalidState;
                inner.* = .{ .id = id };
            }
            if (record != .cleanup_return) continue;
            const ref = record.cleanup_return.exit;
            if (try node(self.state, ref) != .exit) return error.InvalidState;
            const info = &self.exit_custody[@intCast(ref.id)];
            if (info.owner != null) return error.InvalidOwnership;
            info.owner = .{ .id = id };
        }
        if (self.state.roots.exit) |head| {
            if (self.exit_custody[@intCast(head.id)].inner != null) return error.InvalidState;
        }
        return tail;
    }

    fn exits(self: *Context) Error!void {
        if (self.state.roots.exit == null) {
            for (self.state.nodes) |record| switch (record) {
                .exit, .cleanup_return, .disposal_return => break,
                else => {},
            } else return;
        }
        self.exit_custody = try self.allocator.alloc(ExitCustody, self.state.nodes.len);
        @memset(self.exit_custody, .{});
        const tail = try self.indexExits();
        var frames: std.ArrayList(g.NodeRef) = .empty;
        for (self.state.nodes, 0..) |record, id| switch (record) {
            .one_shot, .multi_template => |token| {
                try self.exitFrames(&frames, token.capture, token.delimiter);
                var path: ExitPath = .{ .delimiter = token.delimiter };
                while (frames.pop()) |ref| {
                    const frame = try node(self.state, ref);
                    if (frame == .cleanup_return) {
                        if (record == .multi_template) return error.InvalidOwnership;
                        if (self.exit_custody[@intCast(frame.cleanup_return.exit.id)].live)
                            return error.CapturedExitOnLiveChain;
                    }
                    try self.exitFrame(&path, ref, frame);
                }
                self.exit_custody[id].bounding_stop = path.escaping;
            },
            else => {},
        };
        try self.exitFrames(&frames, self.activeFrame(), null);
        var path: ExitPath = .{ .next_live = tail };
        while (frames.pop()) |ref| try self.exitFrame(&path, ref, try node(self.state, ref));
        if (self.state.status == .unwinding) try self.unwindExit();
        if (path.next_live) |ref| {
            const info = self.exit_custody[@intCast(ref.id)];
            if (info.owner != null or info.inner != null or
                (self.state.status != .unwinding and @backingInt(self.state.status) < 4))
                return error.InvalidState;
        }
        for (self.state.nodes, self.exit_custody) |record, info| {
            if (record == .exit and !info.live and info.owner == null) return error.InvalidState;
        }
    }

    fn unwindExit(self: Context) Error!void {
        const ref = self.state.roots.exit.?;
        if (self.exit_custody[@intCast(ref.id)].owner != null) return error.InvalidState;
        var outer = self.state.nodes[@intCast(ref.id)].exit.outer;
        const enclosing = while (outer) |next_ref| {
            if (self.exit_custody[@intCast(next_ref.id)].owner) |owner| break owner;
            outer = self.state.nodes[@intCast(next_ref.id)].exit.outer;
        } else null;
        try self.exitStop(ref, self.state.roots.current.?, enclosing);
    }

    fn activeFrame(self: Context) ?g.NodeRef {
        if (self.state.roots.current) |ref| return ref;
        const ref = self.state.roots.pending orelse return null;
        return self.state.nodes[@intCast(ref.id)].pending.continuation;
    }

    fn exitFrames(
        self: Context,
        frames: *std.ArrayList(g.NodeRef),
        first: ?g.NodeRef,
        delimiter: ?g.NodeRef,
    ) Error!void {
        var cursor = first;
        while (cursor) |ref| {
            if (std.meta.eql(cursor, delimiter)) return;
            const frame = try node(self.state, ref);
            if (!isFrame(frame)) return error.InvalidState;
            try frames.append(self.allocator, ref);
            cursor = frameParent(frame);
        }
        if (delimiter != null) return error.InvalidScope;
    }

    const ExitPath = struct {
        delimiter: ?g.NodeRef = null,
        cleanup: ?g.NodeRef = null,
        head: ?g.NodeRef = null,
        next_live: ?g.NodeRef = null,
        boundary: ?ExitBoundary = null,
        parked: ?g.NodeRef = null,
        escaping: ?g.NodeRef = null,
    };

    fn exitStop(self: Context, ref: g.NodeRef, frame: g.NodeRef, enclosing: ?g.NodeRef) Error!void {
        const exit = self.state.nodes[@intCast(ref.id)].exit;
        const stop = exit.stop orelse return;
        if (!self.ancestor(stop, frame)) return error.InvalidState;
        if (exit.reason == .normal) {
            if (enclosing) |owner| if (!self.ancestor(owner, stop)) return error.InvalidState;
        }
    }

    fn escapingStop(self: Context, path: ExitPath, saved: g.NodeRef) ?g.NodeRef {
        const delimiter = path.delimiter orelse return null;
        const exit = self.state.nodes[@intCast(saved.id)].exit;
        const stop = exit.stop orelse return null;
        if (self.ancestor(delimiter, stop)) return null;
        if (exit.reason != .abandoned or exit.outer != null) return null;
        return stop;
    }

    fn takeLive(self: Context, path: *ExitPath, ref: g.NodeRef) void {
        path.head = ref;
        path.next_live = self.exit_custody[@intCast(ref.id)].inner;
    }

    fn exitFrame(self: Context, path: *ExitPath, ref: g.NodeRef, frame: g.Node) Error!void {
        if (frame == .cleanup_return) {
            const saved = frame.cleanup_return.exit;
            const driver = std.meta.eql(path.head, @as(?g.NodeRef, saved));
            if (self.escapingStop(path.*, saved)) |stop| {
                if (path.cleanup != null or (path.head != null and !driver))
                    return error.InvalidState;
                path.escaping = stop;
            } else {
                try self.exitStop(saved, ref, if (driver) null else path.cleanup);
                const exit = self.state.nodes[@intCast(saved.id)].exit;
                if (exit.stop) |stop| {
                    if (path.delimiter) |delimiter|
                        if (!self.ancestor(delimiter, stop)) return error.InvalidState;
                }
            }
            path.cleanup = ref;
            return self.savedExit(path, saved, frame.cleanup_return.parent);
        }
        if (frame == .disposal_return) {
            if (self.frame_children[@intCast(ref.id)]) |child| {
                if ((try node(self.state, child)) == .cleanup_return) return;
            }
            try self.disposalDriver(path, ref);
            if (path.head == null) return error.InvalidState;
        }
        const boundary = try self.exitBoundary(ref, frame) orelse return;
        if (boundary.disposing) {
            if (self.state.nodes[@intCast(boundary.after.id)] != .disposal_return)
                try self.disposalDriver(path, boundary.after);
            if (path.head == null) return;
        }
        path.boundary = boundary;
        path.parked = null;
    }

    fn disposalDriver(self: Context, path: *ExitPath, after: g.NodeRef) Error!void {
        if (path.delimiter != null) {
            if (path.head) |head| {
                const owner = self.exit_custody[@intCast(head.id)].owner.?;
                if (self.ancestor(after, owner)) return;
            }
            if (try self.capturedDriver(path.*, after)) |driver| path.head = driver;
            return;
        }
        const ref = path.next_live orelse return;
        if (self.exit_custody[@intCast(after.id)].disposal_driver) |driver| {
            if (driver.id != ref.id) return error.CapturedExitOnLiveChain;
        }
        const exit = self.state.nodes[@intCast(ref.id)].exit;
        if (exit.stop) |stop| if (!self.ancestor(stop, after)) {
            if (self.state.nodes[@intCast(after.id)] == .disposal_return and path.head == null)
                return error.CapturedExitOnLiveChain;
            return;
        };
        if (self.state.nodes[@intCast(after.id)] == .continuation and exit.stop != null and
            (exit.reason != .abandoned or exit.stop.?.id != after.id)) return;
        self.takeLive(path, ref);
    }

    fn capturedDriver(self: Context, path: ExitPath, after: g.NodeRef) Error!?g.NodeRef {
        const outer = path.head;
        var cursor = self.frame_children[@intCast(after.id)];
        while (cursor) |frame| {
            const record = try node(self.state, frame);
            if (!isFrame(record)) break;
            cursor = self.frame_children[@intCast(frame.id)];
            if (record != .cleanup_return) continue;
            const saved = record.cleanup_return.exit;
            const exit = self.state.nodes[@intCast(saved.id)].exit;
            if (!std.meta.eql(exit.outer, outer)) continue;
            const parent = record.cleanup_return.parent orelse return error.InvalidState;
            if (try node(self.state, parent) == .disposal_return) continue;
            if (exit.stop) |stop| if (self.escapingStop(path, saved) == null) {
                if (!self.ancestor(stop, after)) continue;
                if (self.state.nodes[@intCast(after.id)] == .continuation and
                    (exit.reason != .abandoned or stop.id != after.id)) continue;
            };
            return saved;
        }
        return null;
    }

    fn savedExit(
        self: Context,
        path: *ExitPath,
        saved: g.NodeRef,
        parent: ?g.NodeRef,
    ) Error!void {
        const info = &self.exit_custody[@intCast(saved.id)];
        const exit = self.state.nodes[@intCast(saved.id)].exit;
        const after = try node(self.state, parent orelse return error.InvalidState);
        const marked = after == .disposal_return;
        if (info.live) {
            if (marked) return error.CapturedExitOnLiveChain;
            if (std.meta.eql(path.next_live, @as(?g.NodeRef, saved))) {
                if (path.boundary) |boundary| if (!boundary.disposing and
                    exit.reason == .cancellation and exit.outer != null)
                    return error.InvalidState;
                self.takeLive(path, saved);
            } else if (!std.meta.eql(path.head, @as(?g.NodeRef, saved))) return error.InvalidState;
            path.boundary = null;
            path.parked = null;
            return;
        }
        if (!marked and path.delimiter != null and (std.meta.eql(exit.outer, path.head) or
            std.meta.eql(@as(?g.NodeRef, saved), path.head)))
        {
            path.head = saved;
            path.boundary = null;
            path.parked = null;
            return;
        }
        const boundary = path.boundary orelse return error.InvalidState;
        if (exit.stop) |stop| {
            const caller = path.delimiter == null and path.parked == null and
                boundary.disposing and exit.reason == .abandoned and
                self.ancestor(stop, boundary.after);
            if (!caller and (stop.id == boundary.after.id or !self.ancestor(boundary.after, stop)))
                return error.InvalidState;
        }
        if (!std.meta.eql(exit.outer, path.parked)) return error.InvalidState;
        const needs_marker = boundary.disposing and path.parked == null and exit.stop == null;
        if (marked != needs_marker) return error.InvalidState;
        if (marked and (after.disposal_return.schema != boundary.schema or
            after.disposal_return.values.len != 0)) return error.InvalidState;
        if (path.parked == null) {
            const ambient = path.head orelse return error.InvalidState;
            if (!boundary.disposing and
                exit.cancellation == null and exit.cleanup_failures.len == 0)
                return error.InvalidState;
            info.deferred_to = ambient;
        }
        path.parked = saved;
    }

    const ExitBoundary = struct { after: g.NodeRef, disposing: bool, schema: p.Id };

    fn exitBoundary(self: Context, ref: g.NodeRef, frame: g.Node) Error!?ExitBoundary {
        const attached = frame == .attachment and frame.attachment.phase == .active;
        const after = if (attached) frame.attachment.return_to orelse return null else ref;
        const caller = try node(self.state, after);
        if (attached and caller == .disposal_return) {
            const schema = caller.disposal_return.schema;
            if (try self.captureBoundary(frame.attachment.handler, schema))
                return .{ .after = after, .disposing = true, .schema = schema };
            return null;
        }
        if (caller != .continuation) return null;
        const source = caller.continuation.source_block;
        if (source >= self.program.blocks.len) return error.InvalidReference;
        const block = self.program.blocks[@intCast(source)];
        const slot = switch (block.terminator) {
            .dispose => |v| v.owned,
            inline .resume_value, .resume_with, .resume_computation => |v| v.resumption,
            else => return null,
        };
        const schema = try self.slotType(block, slot);
        const signature = try contracts.resumption(self.program, schema);
        const disposing = block.terminator == .dispose;
        if (signature.use == .multi or !signature.obligations) return null;
        if (attached) {
            if (block.terminator == .resume_with) {
                const handler = (try node(self.state, frame.attachment.handler)).handler;
                if (handler.definition != block.terminator.resume_with.handler) return null;
            } else if (!try self.captureBoundary(frame.attachment.handler, schema)) return null;
        } else if (disposing or block.terminator == .resume_with or signature.mode != .shallow)
            return null;
        return .{ .after = after, .disposing = disposing, .schema = schema };
    }

    fn captureBoundary(self: Context, handler: g.NodeRef, schema: p.Id) Error!bool {
        const signature = try contracts.resumption(self.program, schema);
        if (!signature.obligations or signature.use == .multi) return false;
        const activation = (try node(self.state, handler)).handler;
        for (self.program.handlers[@intCast(activation.definition)].clauses) |clause| {
            if (clause.resumption == schema) return true;
        }
        return false;
    }

    fn custodian(self: *Context, reference: ?g.NodeRef, child: ?g.NodeRef) Error!void {
        if (reference) |ref| {
            if (!isFrame(try node(self.state, ref))) return error.InvalidState;
            self.custody[@intCast(ref.id)] += 1;
            if (self.custody[@intCast(ref.id)] > 1) return error.InvalidOwnership;
            self.frame_children[@intCast(ref.id)] = child;
        }
    }

    /// Euler intervals make scope checks constant-time, even on deep stacks.
    fn frameForest(self: *Context) Error!void {
        const children = try self.allocator.alloc(std.ArrayList(usize), self.state.nodes.len);
        for (children) |*list| list.* = .empty;
        for (self.state.nodes, 0..) |record, id| if (treeParent(record)) |parent| {
            _ = try node(self.state, parent);
            try children[@intCast(parent.id)].append(self.allocator, id);
        };
        const Task = struct { id: usize, leaving: bool };
        var pending: std.ArrayList(Task) = .empty;
        @memset(self.enter, std.math.maxInt(usize));
        @memset(self.leave, std.math.maxInt(usize));
        @memset(self.return_path, .invalid);
        for (
            self.state.nodes,
            0..,
        ) |record, id|
            if ((isFrame(record) or
                record == .region) and
                treeParent(record) == null)
                try pending.append(self.allocator, .{ .id = id, .leaving = false });
        var clock: usize = 0;
        while (pending.pop()) |task| {
            if (task.leaving) {
                self.leave[task.id] = clock;
                clock += 1;
                continue;
            }
            if (self.enter[task.id] != std.math.maxInt(usize)) return error.InvalidState;
            self.enter[task.id] = clock;
            clock += 1;
            const record = self.state.nodes[task.id];
            self.return_path[task.id] = switch (record) {
                // Completing cleanup resumes an existing, independently checked exit.
                .cleanup_return => .normal,
                .disposal_return => .disposal,
                // Protection creates a normal exit that must eventually return here.
                .control,
                .continuation,
                .attachment,
                .region_scope,
                .injection,
                .protection,
                => if (frameParent(record)) |parent|
                    self.return_path[@intCast(parent.id)]
                else
                    .normal,
                else => .invalid,
            };
            try pending.append(self.allocator, .{ .id = task.id, .leaving = true });
            for (children[task.id].items) |id| try pending.append(
                self.allocator,
                .{ .id = id, .leaving = false },
            );
        }
        for (
            self.state.nodes,
            0..,
        ) |record, id| if ((isFrame(
            record,
        ) or record == .region) and self.enter[id] == std.math.maxInt(
            usize,
        )) return error.InvalidState;
    }

    fn ancestor(self: Context, parent: g.NodeRef, child: g.NodeRef) bool {
        return self.enter[@intCast(parent.id)] <= self.enter[@intCast(child.id)] and
            self.leave[@intCast(child.id)] <= self.leave[@intCast(parent.id)];
    }

    fn containsScope(self: Context, parent: ?g.NodeRef, attachment: g.NodeRef) Error!void {
        const child = parent orelse return error.InvalidScope;
        if (attachment.id >= self.state.nodes.len or
            child.id >= self.state.nodes.len)
            return error.InvalidReference;
        if (!self.ancestor(attachment, child)) return error.InvalidScope;
    }

    fn value(self: *Context, item: g.Value, expected: p.Id) Error!void {
        if (item.schema != expected) return error.TypeMismatch;
        const shape = try a.schemaAt(self.program.schemas, expected);
        switch (item.body) {
            .scalar => |bytes| {
                const width = scalar.width(shape) orelse return error.InvalidValue;
                if (!std.mem.allEqual(u8, bytes[width..], 0)) return error.InvalidValue;
                try a.value(
                    self.allocator,
                    self.program.schemas,
                    self.facts,
                    .{ .schema = expected, .bytes = bytes[0..width] },
                );
            },
            .blob => |ref| {
                if (scalar.width(shape) != null or !self.facts.exportable[
                    @intCast(expected)
                ] or ref.id >= self.state.blobs.len) return error.InvalidValue;
                if (self.state.blobs[
                    @intCast(ref.id)
                ].schema != expected) return error.TypeMismatch;
            },
            .reference, .owned => {
                const ref = switch (item.body) {
                    .reference => |ref| ref,
                    .owned => |owned| owned.node,
                    else => unreachable,
                };
                const record_value = try node(self.state, ref);
                if ((item.body == .reference) != self.uses.copy[
                    @intCast(expected)
                ]) return error.InvalidOwnership;
                if (item.body == .owned) self.owned[@intCast(ref.id)] += 1;
                if (shape != .internal) {
                    if (self.facts.exportable[
                        @intCast(expected)
                    ] or
                        record_value != .aggregate or
                        record_value.aggregate.schema != expected)
                        return error.InvalidValue;
                    return;
                }
                try self.internalValue(shape.internal, record_value, expected);
            },
        }
    }

    fn internalValue(
        self: *Context,
        internal: @FieldType(p.Schema, "internal"),
        record_value: g.Node,
        expected: p.Id,
    ) Error!void {
        switch (internal) {
            .capability => |effect| {
                if (record_value != .attachment) return error.TypeMismatch;
                const activation = try node(
                    self.state,
                    record_value.attachment.handler,
                );
                if (activation != .handler or
                    activation.handler.definition >= self.program.handlers.len)
                    return error.InvalidState;
                var found = false;
                for (self.program.handlers[
                    @intCast(activation.handler.definition)
                ].clauses) |clause| if (clause.effect == effect) {
                    found = true;
                    break;
                };
                if (!found) return error.TypeMismatch;
            },
            .computation => {
                if (record_value != .computation or
                    record_value.computation.constructor >=
                        self.program.constructors.len)
                    return error.TypeMismatch;
                if (self.program.constructors[
                    @intCast(record_value.computation.constructor)
                ].schema != expected) return error.TypeMismatch;
            },
            .resumption => |signature| {
                if (signature.use == .multi) {
                    if (record_value != .multi_template or
                        record_value.multi_template.schema != expected)
                        return error.TypeMismatch;
                } else if (record_value != .one_shot or
                    record_value.one_shot.schema != expected)
                    return error.TypeMismatch;
            },
            .region => |descriptor| {
                if (record_value != .region or
                    record_value.region.descriptor != descriptor)
                    return error.TypeMismatch;
            },
            .cell => {
                if (record_value != .cell or
                    record_value.cell.schema != expected)
                    return error.TypeMismatch;
            },
            .suspension_package => {
                if (record_value != .package or
                    record_value.package.schema != expected)
                    return error.TypeMismatch;
            },
            .abstract_resource => {
                if (record_value != .resource or
                    record_value.resource.schema != expected)
                    return error.TypeMismatch;
            },
            .borrowed => {
                if (record_value != .borrow or
                    record_value.borrow.schema != expected)
                    return error.TypeMismatch;
            },
        }
    }

    fn values(self: *Context, items: []const g.Value, types: []const p.Id) Error!void {
        if (items.len != types.len) return error.TypeMismatch;
        for (items, types) |item, ty| try self.value(item, ty);
    }

    fn evidence(self: Context, reference: ?g.NodeRef) Error!void {
        if (reference) |ref| if (try node(
            self.state,
            ref,
        ) != .attachment) return error.InvalidScope;
    }

    fn expectedResult(self: Context, source: Block) Error!p.Id {
        return switch (source.terminator) {
            .call => |call| self.program.functions[@intCast(call.function)].result,
            .perform => |perform| self.program.effects[@intCast(perform.effect)].result,
            .apply => |apply| (try contracts.computation(
                self.program,
                try self.slotType(source, apply.computation),
            )).result,
            .handle => |handle| self.program.handlers[@intCast(handle.handler)].answer,
            .resume_value => |resuming| (try contracts.resumption(
                self.program,
                try self.slotType(source, resuming.resumption),
            )).answer,
            .resume_with => |resuming| self.program.handlers[@intCast(resuming.handler)].answer,
            .resume_computation => |resuming| (try contracts.resumption(
                self.program,
                try self.slotType(source, resuming.resumption),
            )).answer,
            .with_region => |scope| (try contracts.computation(
                self.program,
                try self.slotType(source, scope.body),
            )).result,
            .protect => |protection| (try contracts.computation(
                self.program,
                try self.slotType(source, protection.body),
            )).result,
            else => error.InvalidState,
        };
    }

    fn checkActivation(self: *Context, id: usize, block_id: p.Id, saved: bool) Error!void {
        const frame = self.activations[id] orelse return error.InvalidState;
        const block = self.program.blocks[@intCast(block_id)];
        const function = self.program.functions[@intCast(block.function)];
        const flow = self.flow.?;
        if (frame.position > block.instructions.len or frame.scope != block.custody or
            (saved and frame.position != block.instructions.len)) return error.InvalidState;
        if (flow.positions[@intCast(block_id)].len == 0) return error.InvalidState;
        const position: usize = @intCast(frame.position);
        const available = flow.positions[@intCast(block_id)][position];
        var retained = flow.live[@intCast(block_id)][position];
        if (saved) {
            const edge = next(block.terminator) orelse return error.InvalidState;
            const after = flow.live[@intCast(edge.block)][0];
            retained = after;
            for (edge.assignments) |assignment| retained = try flow.pool.remove(
                retained,
                assignment.destination,
            );
            for (edge.assignments) |assignment|
                if (assignment.source == .slot and
                    flow.pool.contains(after, assignment.destination))
                {
                    retained = try flow.pool.insert(retained, assignment.source.slot);
                };
        }
        const record = self.state.nodes[id];
        const parent = if (saved) record.continuation.parent else record.control.parent;
        const region_context = if (saved) record.continuation.region else record.control.region;
        for (frame.bindings) |binding| {
            if (binding.slot >= function.layout.slots.len or !flow.pool.contains(
                retained,
                binding.slot,
            )) return error.InvalidState;
            if (!flow.pool.contains(
                available.available,
                binding.slot,
            ) and !flow.pool.contains(
                available.obligations,
                binding.slot,
            )) return error.InvalidState;
            const schema = function.layout.slots[@intCast(binding.slot)];
            try self.value(binding.value, schema);
            const shape = self.program.schemas[@intCast(schema)];
            if (shape == .internal and shape.internal == .capability) try self.containsScope(
                parent,
                binding.value.body.reference,
            );
            try self.valueRegion(binding.value, region_context);
        }
        var needed = flow.pool.iterator(try flow.pool.intersect(retained, available.available));
        while (needed.next()) |slot| if (@import("state_image.zig").find(
            frame.bindings,
            slot,
        ) == null) return error.InvalidState;
        var scope = frame.scope;
        for (frame.owners) |owner| {
            while (scope != owner.scope) scope = function.custody[
                @intCast(scope)
            ].parent orelse return error.InvalidState;
        }
    }

    fn slotType(self: Context, block: Block, slot: p.Id) Error!p.Id {
        return contracts.programSlotSchema(self.program, block, slot);
    }

    fn checkParent(self: Context, reference: ?g.NodeRef, result_type: p.Id) Error!void {
        if (reference) |ref|
            switch (try node(self.state, ref)) {
                .continuation => |saved| {
                    if (saved.source_block >= self.program.blocks.len)
                        return error.InvalidReference;
                    const source = self.program.blocks[@intCast(saved.source_block)];
                    // Cleanup can invoke a handler clause that returns to the
                    // disposal continuation. Its edge binds no result, so the
                    // clause's answer is ignored rather than token-answer typed.
                    if (source.terminator != .dispose and
                        result_type != try self.expectedResult(source))
                        return error.TypeMismatch;
                },
                .attachment => |attachment| {
                    const activation = (try node(self.state, attachment.handler)).handler;
                    if (result_type != self.program.handlers[
                        @intCast(activation.definition)
                    ].input) return error.TypeMismatch;
                },
                .region_scope => |scope| {
                    if (scope.source_block >= self.program.blocks.len or
                        result_type != try self.expectedResult(
                            self.program.blocks[
                                @intCast(scope.source_block)
                            ],
                        ))
                        return error.TypeMismatch;
                },
                .injection => |injected| {
                    const saved = try node(self.state, injected.continuation);
                    if (saved != .continuation or
                        saved.continuation.source_block >= self.program.blocks.len)
                        return error.InvalidState;
                    if (result_type != try self.expectedResult(
                        self.program.blocks[
                            @intCast(saved.continuation.source_block)
                        ],
                    )) return error.TypeMismatch;
                },
                .protection => |protection| {
                    if (protection.source_block >= self.program.blocks.len or
                        result_type != try self.expectedResult(
                            self.program.blocks[
                                @intCast(protection.source_block)
                            ],
                        ))
                        return error.TypeMismatch;
                },
                .cleanup_return => |cleanup| try self.checkCleanupParent(cleanup, result_type),
                // A nested disposal marker continues an unwind, not ordinary
                // execution. return_path requires the retained exit at that point.
                .disposal_return => {},
                else => return error.InvalidState,
            }
        else if (result_type != self.program.roots.result) return error.TypeMismatch;
    }

    fn checkCleanupParent(
        self: Context,
        cleanup: @FieldType(g.Node, "cleanup_return"),
        result_type: p.Id,
    ) Error!void {
        const obligation = try node(self.state, cleanup.obligation.node);
        if (obligation != .obligation or
            obligation.obligation.source_block >= self.program.blocks.len)
            return error.InvalidState;
        const source = self.program.blocks[
            @intCast(obligation.obligation.source_block)
        ];
        if (source.terminator != .protect) return error.InvalidState;
        const signature = try contracts.computation(
            self.program,
            try self.slotType(source, source.terminator.protect.cleanup),
        );
        if (result_type != signature.result) return error.TypeMismatch;
    }

    fn checkRecord(self: *Context, item: g.Node, id: usize) Error!void {
        switch (item) {
            .unwind => |unwind| try self.checkUnwindRecord(unwind, id),
            .protection => |protection| try self.checkProtectionRecord(protection),
            .cleanup_return => |cleanup| try self.checkCleanupReturnRecord(cleanup, id),
            .disposal_return => |disposal| try self.checkDisposalReturnRecord(disposal),
            .obligation => |obligation| try self.checkObligationRecord(obligation, id),
            .exit => |exit| try self.checkExitRecord(exit, self.exit_custody[id].deferred_to),
            .control => |control| try self.checkControlRecord(control, id),
            .continuation => |saved| try self.checkContinuationRecord(saved, id),
            .handler => |activation| try self.checkHandlerRecord(activation),
            .attachment => |attachment| try self.checkAttachmentRecord(attachment, id),
            .environment => |environment| try self.checkEnvironmentRecord(environment),
            .aggregate => |aggregate| try self.checkAggregateRecord(aggregate),
            .region => |scope| try self.checkRegionRecord(scope),
            .region_scope => |scope| try self.checkRegionScopeRecord(scope),
            .cell => |cell| try self.checkCellRecord(cell),
            .injection => |injected| try self.checkInjectionRecord(injected),
            .computation => |closure| try self.checkComputationRecord(closure),
            .one_shot => |token| try self.checkOneShotRecord(token),
            .package => |package| try self.checkPackageRecord(package),
            .resource => |resource| try self.checkResourceRecord(resource),
            .borrow => |borrow| try self.checkBorrowRecord(borrow),
            .multi_template => |token| try self.checkMultiTemplateRecord(token),
            .pending => |pending| try self.checkPendingRecord(pending),
            else => return error.InvalidState,
        }
    }

    fn checkUnwindRecord(
        self: *Context,
        unwind: @FieldType(g.Node, "unwind"),
        id: usize,
    ) Error!void {
        if (self.state.status != .unwinding or
            self.state.roots.current.?.id != id)
            return error.InvalidState;
        for (unwind.values) |value_item| {
            if (value_item.body != .owned) return error.InvalidOwnership;
            try self.value(value_item, value_item.schema);
        }
    }

    fn checkProtectionRecord(
        self: *Context,
        protection: @FieldType(g.Node, "protection"),
    ) Error!void {
        if (protection.source_block >= self.program.blocks.len)
            return error.InvalidReference;
        const source = self.program.blocks[@intCast(protection.source_block)];
        if (source.terminator != .protect) return error.InvalidState;
        const obligation = try node(self.state, protection.obligation.node);
        if (obligation != .obligation or
            obligation.obligation.source_block != protection.source_block or
            obligation.obligation.status != .pending)
            return error.InvalidState;
        const after = try node(
            self.state,
            protection.return_to orelse return error.InvalidState,
        );
        if (after != .continuation or
            after.continuation.source_block != protection.source_block or
            !std.meta.eql(after.continuation.evidence, protection.evidence) or
            !std.meta.eql(after.continuation.region, protection.region))
            return error.InvalidState;
        if (source.terminator.protect.loan_region) |descriptor| {
            const loan = try node(
                self.state,
                protection.loan orelse return error.InvalidScope,
            );
            if (loan != .region or
                loan.region.descriptor != descriptor or
                !std.meta.eql(loan.region.outer, protection.region))
                return error.InvalidScope;
        } else if (protection.loan != null) return error.InvalidScope;
    }

    fn checkCleanupReturnRecord(
        self: *Context,
        cleanup: @FieldType(g.Node, "cleanup_return"),
        id: usize,
    ) Error!void {
        const obligation = try node(self.state, cleanup.obligation.node);
        if (obligation != .obligation or
            obligation.obligation.status != .running or
            obligation.obligation.status.running.id != id)
            return error.InvalidState;
        var after = try node(self.state, cleanup.parent orelse return error.InvalidState);
        if (after == .disposal_return)
            after = try node(
                self.state,
                after.disposal_return.parent orelse return error.InvalidState,
            );
        if (after != .continuation or
            after.continuation.source_block != obligation.obligation.source_block)
            return error.InvalidState;
    }

    fn checkDisposalReturnRecord(
        self: *Context,
        disposal: @FieldType(g.Node, "disposal_return"),
    ) Error!void {
        const signature = try contracts.resumption(self.program, disposal.schema);
        if (signature.use == .multi) return error.InvalidState;
        for (disposal.values) |value_item| {
            if (value_item.body != .owned) return error.InvalidOwnership;
            try self.value(value_item, value_item.schema);
        }
    }

    fn checkObligationRecord(
        self: *Context,
        obligation: @FieldType(g.Node, "obligation"),
        id: usize,
    ) Error!void {
        if (obligation.source_block >= self.program.blocks.len)
            return error.InvalidReference;
        const source = self.program.blocks[@intCast(obligation.source_block)];
        if (source.terminator != .protect) return error.InvalidState;
        if (obligation.status == .pending) {
            try self.value(
                obligation.cleanup orelse return error.InvalidState,
                try self.slotType(source, source.terminator.protect.cleanup),
            );
            if (source.terminator.protect.resource) |slot| {
                try self.value(
                    obligation.resource orelse return error.InvalidState,
                    try self.slotType(source, slot),
                );
            } else if (obligation.resource != null) return error.InvalidOwnership;
        } else {
            if (obligation.cleanup != null or
                obligation.resource != null or
                obligation.status != .running)
                return error.InvalidState;
            const cleanup = try node(self.state, obligation.status.running);
            if (cleanup != .cleanup_return or
                cleanup.cleanup_return.obligation.node.id != id)
                return error.InvalidState;
        }
    }

    fn checkCompletedExit(self: *Context, exit: @FieldType(g.Node, "exit")) Error!void {
        if (exit.stop != null or
            exit.outer != null or
            exit.discarded.len != 0)
            return error.InvalidState;
        switch (self.state.status) {
            .completed => {
                if (exit.reason != .normal or
                    exit.cleanup_failures.len != 0 or
                    exit.cancellation != null)
                    return error.InvalidState;
                try self.value(exit.reason.normal, self.program.roots.result);
            },
            .failed => {
                if (exit.reason != .failure) return error.InvalidState;
                try self.value(exit.reason.failure, self.program.roots.failure);
            },
            .cancelled => if (exit.reason != .cancellation or
                exit.cancellation == null)
                return error.InvalidState,
            else => unreachable,
        }
        for (exit.cleanup_failures) |failure| try self.value(
            failure,
            self.program.roots.failure,
        );
        if (exit.cancellation) |reason|
            if (reason == .text and
                !std.unicode.utf8ValidateSlice(reason.text))
                return error.InvalidUtf8;
        return;
    }

    fn checkExitRecord(self: *Context, exit: g.Exit, deferred_to: ?g.NodeRef) Error!void {
        if (@backingInt(self.state.status) >= 4) return self.checkCompletedExit(exit);
        if (exit.cancellation) |reason|
            if (reason == .text and
                !std.unicode.utf8ValidateSlice(reason.text))
                return error.InvalidUtf8;
        for (exit.cleanup_failures) |failure| try self.value(
            failure,
            self.program.roots.failure,
        );
        for (exit.discarded) |value_item| {
            if (value_item.body != .owned) return error.InvalidOwnership;
            try self.value(value_item, value_item.schema);
        }
        if (exit.outer != null and (exit.cleanup_failures.len != 0 or
            (exit.cancellation != null and exit.reason != .cancellation)))
            return error.InvalidState;
        switch (exit.reason) {
            .normal => |value_item| {
                try self.value(value_item, value_item.schema);
                const after = try node(
                    self.state,
                    exit.stop orelse return error.InvalidState,
                );
                if (after != .continuation or
                    after.continuation.source_block >= self.program.blocks.len or
                    self.program.blocks[
                        @intCast(after.continuation.source_block)
                    ].terminator != .protect)
                    return error.InvalidState;
                if (!self.return_path[
                    @intCast(exit.stop.?.id)
                ].accepts(
                    exit.outer orelse deferred_to,
                )) return error.InvalidState;
                try self.checkParent(exit.stop, value_item.schema);
            },
            .abandoned => {
                const after = try node(
                    self.state,
                    exit.stop orelse return error.InvalidState,
                );
                if (after != .continuation or
                    after.continuation.source_block >= self.program.blocks.len or
                    self.program.blocks[
                        @intCast(after.continuation.source_block)
                    ].terminator != .dispose)
                    return error.InvalidState;
                if (!self.return_path[
                    @intCast(exit.stop.?.id)
                ].accepts(
                    exit.outer orelse deferred_to,
                )) return error.InvalidState;
            },
            .failure => |failure| {
                try self.value(failure, self.program.roots.failure);
                if (exit.stop != null) return error.InvalidState;
            },
            .cancellation => if (exit.cancellation == null or
                exit.stop != null)
                return error.InvalidState,
        }
    }

    fn checkControlRecord(
        self: *Context,
        control: @FieldType(g.Node, "control"),
        id: usize,
    ) Error!void {
        if (control.block >= self.program.blocks.len) return error.InvalidReference;
        const block = self.program.blocks[@intCast(control.block)];
        try self.checkActivation(id, control.block, false);
        try self.checkParent(
            control.parent,
            self.program.functions[@intCast(block.function)].result,
        );
        try self.effect_check.?.requireEffects(
            control.parent,
            self.program.functions[@intCast(block.function)].effects,
        );
        try self.evidence(control.evidence);
        if (control.evidence) |evidence_ref| try self.containsScope(
            control.parent,
            evidence_ref,
        );
        try self.region(control.region);
        try self.regionContext(control.region, control.parent);
    }

    fn checkContinuationRecord(
        self: *Context,
        saved: @FieldType(g.Node, "continuation"),
        id: usize,
    ) Error!void {
        if (saved.source_block >= self.program.blocks.len)
            return error.InvalidReference;
        const source = self.program.blocks[@intCast(saved.source_block)];
        _ = next(source.terminator) orelse return error.InvalidState;
        try self.checkActivation(id, saved.source_block, true);
        try self.checkParent(
            saved.parent,
            self.program.functions[@intCast(source.function)].result,
        );
        try self.effect_check.?.requireEffects(
            saved.parent,
            self.program.functions[@intCast(source.function)].effects,
        );
        try self.evidence(saved.evidence);
        if (saved.evidence) |evidence_ref| try self.containsScope(
            saved.parent,
            evidence_ref,
        );
        try self.region(saved.region);
        try self.regionContext(saved.region, saved.parent);
    }

    fn checkHandlerRecord(self: *Context, activation: @FieldType(g.Node, "handler")) Error!void {
        if (activation.definition >= self.program.handlers.len)
            return error.InvalidReference;
        try self.values(
            activation.state,
            self.program.handlers[@intCast(activation.definition)].state,
        );
        try self.evidence(activation.evidence);
        try self.region(activation.region);
        for (activation.state) |value_item| try self.valueRegion(
            value_item,
            activation.region,
        );
    }

    fn checkAttachmentRecord(
        self: *Context,
        attachment: @FieldType(g.Node, "attachment"),
        id: usize,
    ) Error!void {
        const activation = try node(self.state, attachment.handler);
        if (!std.meta.eql(
            attachment.outer,
            activation.handler.evidence,
        )) return error.InvalidScope;
        try self.evidence(attachment.outer);
        if (attachment.phase == .active) try self.checkParent(
            attachment.return_to,
            self.program.handlers[@intCast(activation.handler.definition)].answer,
        ) else if (attachment.return_to != null) return error.InvalidState;
        if (attachment.phase == .active)
            if (attachment.outer) |outer|
                try self.containsScope(attachment.return_to, outer);
        if (!std.meta.eql(
            attachment.region,
            activation.handler.region,
        )) return error.InvalidScope;
        if (attachment.phase == .active) try self.regionContext(
            attachment.region,
            attachment.return_to,
        );
        try self.effect_check.?.attachment(.{ .id = id });
    }

    fn checkEnvironmentRecord(
        self: *Context,
        environment: @FieldType(g.Node, "environment"),
    ) Error!void {
        if (environment.tail != null) return error.InvalidState;
        for (environment.values) |item_value| try self.value(
            item_value,
            item_value.schema,
        );
    }

    fn checkAggregateRecord(self: *Context, aggregate: @FieldType(g.Node, "aggregate")) Error!void {
        const shape = try a.schemaAt(self.program.schemas, aggregate.schema);
        if (self.facts.exportable[
            @intCast(aggregate.schema)
        ]) return error.InvalidValue;
        switch (shape) {
            .product => |fields| {
                if (aggregate.tag != 0) return error.InvalidValue;
                try self.values(aggregate.fields, fields);
            },
            .sum => |variants| {
                if (aggregate.tag >= variants.len) return error.InvalidValue;
                try self.values(
                    aggregate.fields,
                    &.{variants[@intCast(aggregate.tag)]},
                );
            },
            .seq, .vector => {
                if (aggregate.tag != 0 or
                    (shape == .vector and
                        aggregate.fields.len > shape.vector.maximum))
                    return error.InvalidValue;
                const element = if (shape == .seq) shape.seq else shape.vector.element;
                for (aggregate.fields) |field| try self.value(field, element);
            },
            .array => |array| {
                if (aggregate.tag != 0 or
                    aggregate.fields.len != array.length)
                    return error.InvalidValue;
                for (aggregate.fields) |field| try self.value(field, array.element);
            },
            else => return error.InvalidValue,
        }
    }

    fn checkRegionRecord(self: *Context, scope: @FieldType(g.Node, "region")) Error!void {
        if (scope.descriptor >= self.program.scopes.region_count or
            scope.obligations.len != 0)
            return error.InvalidState;
        try self.region(scope.outer);
    }

    fn checkRegionScopeRecord(
        self: *Context,
        scope: @FieldType(g.Node, "region_scope"),
    ) Error!void {
        const region_node = try node(self.state, scope.region);
        if (region_node != .region or
            scope.source_block >= self.program.blocks.len)
            return error.InvalidState;
        const source = self.program.blocks[@intCast(scope.source_block)];
        if (source.terminator != .with_region or
            source.terminator.with_region.region != region_node.region.descriptor)
            return error.InvalidState;
        try self.checkParent(scope.return_to, try self.expectedResult(source));
        const after = try node(
            self.state,
            scope.return_to orelse return error.InvalidState,
        );
        if (after != .continuation or
            after.continuation.source_block != scope.source_block or
            !std.meta.eql(after.continuation.region, region_node.region.outer))
            return error.InvalidScope;
    }

    fn checkCellRecord(self: *Context, cell: @FieldType(g.Node, "cell")) Error!void {
        const shape = try a.schemaAt(self.program.schemas, cell.schema);
        if (shape != .internal or shape.internal != .cell) return error.TypeMismatch;
        const scope = try node(self.state, cell.region);
        if (scope != .region or
            scope.region.descriptor != shape.internal.cell.region)
            return error.InvalidScope;
        const content = cell.value orelse return error.InvalidState;
        try self.value(content, shape.internal.cell.element);
        try self.valueRegion(content, cell.region);
    }

    fn checkInjectionRecord(self: *Context, injected: @FieldType(g.Node, "injection")) Error!void {
        const saved = try node(self.state, injected.continuation);
        if (saved != .continuation or
            saved.continuation.source_block >= self.program.blocks.len)
            return error.InvalidState;
        const source = self.program.blocks[@intCast(saved.continuation.source_block)];
        if (source.terminator != .perform) return error.InvalidState;
    }

    fn checkComputationRecord(
        self: *Context,
        closure: @FieldType(g.Node, "computation"),
    ) Error!void {
        if (closure.constructor >= self.program.constructors.len)
            return error.InvalidReference;
        const constructor = self.program.constructors[@intCast(closure.constructor)];
        const environment = try node(self.state, closure.environment);
        if (environment != .environment) return error.InvalidState;
        const fields = self.program.scopes.captures[
            @intCast(constructor.capture)
        ].fields;
        if (fields.len != environment.environment.values.len) return error.TypeMismatch;
        for (
            fields,
            environment.environment.values,
        ) |schema, item_value|
            if (schema != item_value.schema)
                return error.TypeMismatch;
    }

    fn checkOneShotRecord(self: *Context, token: @FieldType(g.Node, "one_shot")) Error!void {
        if ((try contracts.resumption(
            self.program,
            token.schema,
        )).use == .multi) return error.InvalidState;
        try self.capture(token);
    }

    fn checkPackageRecord(self: *Context, package: @FieldType(g.Node, "package")) Error!void {
        const shape = try a.schemaAt(self.program.schemas, package.schema);
        if (shape != .internal or
            shape.internal != .suspension_package)
            return error.TypeMismatch;
        try self.value(package.continuation, shape.internal.suspension_package);
    }

    fn checkResourceRecord(self: *Context, resource: @FieldType(g.Node, "resource")) Error!void {
        const descriptor = try @import("resource_admission.zig").descriptor(
            self.program,
            resource.schema,
        );
        try self.value(resource.value, descriptor.representation);
    }

    fn checkBorrowRecord(self: *Context, borrow: @FieldType(g.Node, "borrow")) Error!void {
        const shape = try a.schemaAt(self.program.schemas, borrow.schema);
        if (shape != .internal or
            shape.internal != .borrowed)
            return error.TypeMismatch;
        const resource = try node(self.state, borrow.resource);
        const region_node = try node(self.state, borrow.region);
        if (resource != .resource or
            resource.resource.schema != shape.internal.borrowed.value or
            region_node != .region or
            region_node.region.descriptor != shape.internal.borrowed.region)
            return error.TypeMismatch;
        if (!std.meta.eql(
            self.loan_resources[@intCast(borrow.region.id)],
            @as(?g.NodeRef, borrow.resource),
        )) return error.InvalidScope;
    }

    fn checkMultiTemplateRecord(
        self: *Context,
        token: @FieldType(g.Node, "multi_template"),
    ) Error!void {
        if ((try contracts.resumption(
            self.program,
            token.schema,
        )).use != .multi) return error.InvalidState;
        try self.capture(token);
    }

    fn checkPendingRecord(self: *Context, pending: @FieldType(g.Node, "pending")) Error!void {
        if (pending.effect >= self.program.effects.len) return error.InvalidEffect;
        const effect = self.program.effects[@intCast(pending.effect)];
        if (!effect.external) return error.InvalidEffect;
        try self.value(pending.payload, effect.payload);
        const saved = try node(self.state, pending.continuation);
        if (saved != .continuation or
            saved.continuation.source_block != pending.source_block or
            pending.source_block >= self.program.blocks.len)
            return error.InvalidState;
        const source = self.program.blocks[@intCast(pending.source_block)].terminator;
        if (source != .perform or
            source.perform.effect != pending.effect or
            source.perform.capability != null)
            return error.InvalidState;
        try self.checkParent(pending.continuation, effect.result);
    }

    fn region(self: Context, reference: ?g.NodeRef) Error!void {
        if (reference) |ref| if (try node(
            self.state,
            ref,
        ) != .region) return error.InvalidScope;
    }
    fn regionContext(self: Context, required: ?g.NodeRef, parent: ?g.NodeRef) Error!void {
        const selected = required orelse return;
        try self.containsScope(try self.availableRegion(parent), selected);
    }
    fn availableRegion(self: Context, parent: ?g.NodeRef) Error!?g.NodeRef {
        var cursor = parent;
        while (cursor) |ref| switch (try node(self.state, ref)) {
            .control => |control| return control.region,
            .continuation => |saved| return saved.region,
            .attachment => |attachment| return attachment.region,
            .region_scope => |scope| return scope.region,
            .protection => |protection| return protection.loan orelse protection.region,
            .injection => |injected| {
                const saved = try node(self.state, injected.continuation);
                if (saved != .continuation) return error.InvalidState;
                return saved.continuation.region;
            },
            .cleanup_return => |cleanup| {
                cursor = cleanup.parent;
                continue;
            },
            .disposal_return => |disposal| {
                cursor = disposal.parent;
                continue;
            },
            .unwind => |unwind| {
                cursor = unwind.cursor;
                continue;
            },
            else => return error.InvalidState,
        };
        return null;
    }
    fn valueRegion(self: Context, item: g.Value, context: ?g.NodeRef) Error!void {
        const shape = self.program.schemas[@intCast(item.schema)];
        if (shape != .internal) return;
        const ref: ?g.NodeRef = switch (shape.internal) {
            .region => item.body.reference,
            .cell => (try node(self.state, item.body.reference)).cell.region,
            .borrowed => (try node(self.state, item.body.reference)).borrow.region,
            else => null,
        };
        if (ref) |required| try self.containsScope(context, required);
    }

    const Bound = struct {
        present: bool = false,
        forbidden: bool = false,
        first: usize = std.math.maxInt(usize),
        last: usize = 0,

        fn merge(self: *Bound, other: Bound) void {
            if (!other.present) return;
            self.present = true;
            self.forbidden = self.forbidden or other.forbidden;
            self.first = @min(self.first, other.first);
            self.last = @max(self.last, other.last);
        }
    };
    const UseScope = struct {
        frame: Bound = .{},
        region: Bound = .{},
        fn merge(self: *UseScope, other: UseScope) void {
            self.frame.merge(other.frame);
            self.region.merge(other.region);
        }
    };

    fn bound(self: Context, ref: ?g.NodeRef) Bound {
        if (ref) |present| return .{
            .present = true,
            .first = self.enter[@intCast(present.id)],
            .last = self.leave[@intCast(present.id)],
        };
        return .{ .present = true, .forbidden = true };
    }
    fn within(self: Context, required: ?g.NodeRef, use: Bound) Error!void {
        if (!use.present) return;
        if (required) |ref| {
            if (use.forbidden or self.enter[
                @intCast(ref.id)
            ] > use.first or self.leave[
                @intCast(ref.id)
            ] < use.last) return error.InvalidScope;
        }
    }
    fn holder(record: g.Node) bool {
        return record == .computation or
            record == .environment or
            record == .aggregate or
            record == .package;
    }

    const BorrowContext = struct {
        frame: ?g.NodeRef = null,
        region: ?g.NodeRef = null,
        frame_present: bool = true,
        region_present: bool = true,

        fn selected(self: BorrowContext, component: ?borrows.Ambient) BorrowContext {
            return .{
                .frame = if (component == .region) null else self.frame,
                .region = if (component == .evidence) null else self.region,
                .frame_present = component != .region and self.frame_present,
                .region_present = component != .evidence and self.region_present,
            };
        }
    };
    const Projection = union(enum) { value: g.Value, borrow: BorrowContext };
    const ProjectionTask = union(enum) {
        value: struct { value: g.Value, path: usize },
        source: struct { frame: g.NodeRef, source: borrows.Source },
        delivered: struct { frame: g.NodeRef, path: usize },
    };

    fn framePosition(self: Context, frame: g.NodeRef) ?usize {
        return switch (self.state.nodes[@intCast(frame.id)]) {
            .control => @intCast(self.activations[@intCast(frame.id)].?.position),
            .continuation => 0,
            else => null,
        };
    }

    fn frameSource(self: Context, frame: g.NodeRef, source: borrows.Source) Error!?g.Value {
        const record = self.state.nodes[@intCast(frame.id)];
        var slot = source.parameter;
        if (record == .control and !source.stable_slot) {
            const block = self.program.blocks[@intCast(record.control.block)];
            const inputs = self.program.functions[@intCast(block.function)].inputs;
            if (slot >= inputs.len) return error.InvalidState;
            slot = inputs[@intCast(slot)];
        } else if (record == .continuation) {
            if (!source.stable_slot) return error.InvalidState;
            const edge = next(
                self.program.blocks[
                    @intCast(record.continuation.source_block)
                ].terminator,
            ).?;
            for (edge.assignments) |assignment| if (assignment.destination == slot) {
                slot = switch (assignment.source) {
                    .slot => |source_slot| source_slot,
                    .returned => return null,
                };
                break;
            };
        }
        const binding = @import("state_image.zig").find(
            self.activations[@intCast(frame.id)].?.bindings,
            slot,
        ) orelse return error.InvalidState;
        return binding.value;
    }

    fn projectSource(
        self: Context,
        pending: *std.ArrayList(ProjectionTask),
        result: *std.ArrayList(Projection),
        frame: g.NodeRef,
        source: borrows.Source,
    ) Error!void {
        const record = try node(self.state, frame);
        if (source.ambient) |ambient| {
            const context: BorrowContext = switch (record) {
                .control => |v| .{ .frame = v.evidence, .region = v.region },
                .continuation => |v| .{ .frame = v.evidence, .region = v.region },
                .attachment => |v| blk: {
                    const handler = (try node(self.state, v.handler)).handler;
                    break :blk .{ .frame = handler.evidence, .region = handler.region };
                },
                else => return error.InvalidState,
            };
            try result.append(self.allocator, .{ .borrow = context.selected(ambient) });
            return;
        }
        const parameter: usize = @intCast(source.parameter);
        const value_item: ?g.Value = switch (record) {
            .control, .continuation => try self.frameSource(frame, source),
            .attachment => |v| blk: {
                const handler = (try node(self.state, v.handler)).handler;
                break :blk if (parameter < handler.state.len)
                    handler.state[parameter]
                else
                    null;
            },
            else => return error.InvalidState,
        };
        if (value_item) |argument| {
            try pending.append(self.allocator, .{ .value = .{
                .value = argument,
                .path = source.path,
            } });
        } else {
            try pending.append(self.allocator, .{ .delivered = .{
                .frame = frame,
                .path = source.path,
            } });
        }
    }

    const ProjectionSeen = std.AutoHashMapUnmanaged(struct { id: p.Id, path: usize }, void);

    fn projectFieldStep(
        self: Context,
        pending: *std.ArrayList(ProjectionTask),
        selected: @FieldType(ProjectionTask, "value"),
        record: g.Node,
        path: anytype,
    ) Error!void {
        switch (path.step) {
            .field => |field| {
                if (record != .aggregate) return;
                const shape = self.program.schemas[@intCast(selected.value.schema)];
                if (shape == .sum) {
                    if (record.aggregate.tag != field) return;
                    try pending.append(
                        self.allocator,
                        .{ .value = .{
                            .value = record.aggregate.fields[0],
                            .path = path.tail,
                        } },
                    );
                } else if (field < record.aggregate.fields.len) try pending.append(
                    self.allocator,
                    .{ .value = .{
                        .value = record.aggregate.fields[@intCast(field)],
                        .path = path.tail,
                    } },
                );
            },
            else => unreachable,
        }
    }

    fn projectElementStep(
        self: Context,
        pending: *std.ArrayList(ProjectionTask),
        record: g.Node,
        path: anytype,
    ) Error!void {
        switch (path.step) {
            .element => if (record == .aggregate) {
                for (record.aggregate.fields) |value_item| try pending.append(
                    self.allocator,
                    .{ .value = .{ .value = value_item, .path = path.tail } },
                );
            },
            else => unreachable,
        }
    }

    fn projectEnvironmentStep(
        self: Context,
        pending: *std.ArrayList(ProjectionTask),
        record: g.Node,
        path: anytype,
    ) Error!void {
        switch (path.step) {
            .environment => |environment| if (record == .computation and
                record.computation.constructor == environment.constructor)
            {
                const fields = (try node(
                    self.state,
                    record.computation.environment,
                )).environment.values;
                try pending.append(
                    self.allocator,
                    .{ .value = .{
                        .value = fields[@intCast(environment.field)],
                        .path = path.tail,
                    } },
                );
            },
            else => unreachable,
        }
    }

    fn projectHandlerStateStep(
        self: Context,
        pending: *std.ArrayList(ProjectionTask),
        record: g.Node,
        path: anytype,
    ) Error!void {
        switch (path.step) {
            .handler_state => |state| if (record == .attachment) {
                const handler = (try node(
                    self.state,
                    record.attachment.handler,
                )).handler;
                if (handler.definition == state.handler) try pending.append(
                    self.allocator,
                    .{ .value = .{
                        .value = handler.state[@intCast(state.field)],
                        .path = path.tail,
                    } },
                );
            },
            else => unreachable,
        }
    }

    fn projectBodyResultStep(
        self: Context,
        pending: *std.ArrayList(ProjectionTask),
        record: g.Node,
        ref: g.NodeRef,
        path: anytype,
    ) Error!void {
        switch (path.step) {
            .body_result => |schema| {
                const delimiter = switch (record) {
                    .one_shot, .multi_template => |token| token.delimiter,
                    .attachment => ref,
                    else => return,
                };
                const attachment = (try node(self.state, delimiter)).attachment;
                const handler = (try node(self.state, attachment.handler)).handler;
                if (self.program.handlers[
                    @intCast(handler.definition)
                ].input == schema) {
                    try pending.append(self.allocator, .{ .delivered = .{
                        .frame = delimiter,
                        .path = path.tail,
                    } });
                }
            },
            else => unreachable,
        }
    }

    fn projectCellContentStep(
        self: Context,
        pending: *std.ArrayList(ProjectionTask),
        record: g.Node,
        path: anytype,
    ) Error!void {
        switch (path.step) {
            .cell_content => if (record == .cell) {
                try pending.append(
                    self.allocator,
                    .{ .value = .{
                        .value = record.cell.value.?,
                        .path = path.tail,
                    } },
                );
            },
            else => unreachable,
        }
    }

    fn projectPackageTokenStep(
        self: Context,
        pending: *std.ArrayList(ProjectionTask),
        record: g.Node,
        path: anytype,
    ) Error!void {
        switch (path.step) {
            .package_token => if (record == .package) {
                try pending.append(
                    self.allocator,
                    .{ .value = .{
                        .value = record.package.continuation,
                        .path = path.tail,
                    } },
                );
            },
            else => unreachable,
        }
    }

    fn projectUseSiteStep(
        self: Context,
        pending: *std.ArrayList(ProjectionTask),
        record: g.Node,
        path: anytype,
    ) Error!void {
        switch (path.step) {
            .use_site => |site| switch (record) {
                .one_shot, .multi_template => |token| try pending.append(
                    self.allocator,
                    .{ .value = .{
                        .value = token.use_site_capabilities[@intCast(site.index)],
                        .path = path.tail,
                    } },
                ),
                else => {},
            },
            else => unreachable,
        }
    }

    fn projectOuterStep(
        self: Context,
        result: *std.ArrayList(Projection),
        record: g.Node,
        path: anytype,
    ) Error!void {
        switch (path.step) {
            .outer => |component| if (record == .attachment) {
                const activation = (try node(
                    self.state,
                    record.attachment.handler,
                )).handler;
                const context: BorrowContext = .{
                    .frame = record.attachment.outer,
                    .region = activation.region,
                };
                try result.append(
                    self.allocator,
                    .{ .borrow = context.selected(component) },
                );
            },
            else => unreachable,
        }
    }

    fn projectResumedStep(
        self: Context,
        result: *std.ArrayList(Projection),
        record: g.Node,
        ref: g.NodeRef,
        path: anytype,
    ) Error!void {
        switch (path.step) {
            .resumed => |component| switch (record) {
                .one_shot, .multi_template => |token| {
                    const saved = (try node(
                        self.state,
                        token.capture.?,
                    )).continuation;
                    const context: BorrowContext = .{
                        .frame = saved.evidence,
                        .region = saved.region,
                    };
                    try result.append(
                        self.allocator,
                        .{ .borrow = context.selected(component) },
                    );
                },
                .attachment => |attachment| {
                    const context: BorrowContext = .{
                        .frame = ref,
                        .region = attachment.region,
                    };
                    try result.append(
                        self.allocator,
                        .{ .borrow = context.selected(component) },
                    );
                },
                else => {},
            },
            else => unreachable,
        }
    }

    fn projectValue(
        self: Context,
        flow: *BorrowFlow,
        pending: *std.ArrayList(ProjectionTask),
        result: *std.ArrayList(Projection),
        seen_values: *ProjectionSeen,
        selected: @FieldType(ProjectionTask, "value"),
    ) Error!void {
        if (selected.path == 0) {
            try result.append(self.allocator, .{ .value = selected.value });
            return;
        }
        const ref = switch (selected.value.body) {
            .reference => |ref| ref,
            .owned => |ref| ref.node,
            else => return,
        };
        if ((try seen_values.getOrPut(
            self.allocator,
            .{ .id = ref.id, .path = selected.path },
        )).found_existing) return;
        const record = try node(self.state, ref);
        const path = flow.paths.items[selected.path - 1];
        switch (path.step) {
            .field => try self.projectFieldStep(pending, selected, record, path),
            .element => try self.projectElementStep(pending, record, path),
            .environment => try self.projectEnvironmentStep(pending, record, path),
            .handler_state => try self.projectHandlerStateStep(pending, record, path),
            .body_result => try self.projectBodyResultStep(pending, record, ref, path),
            .cell_content => try self.projectCellContentStep(pending, record, path),
            .package_token => try self.projectPackageTokenStep(pending, record, path),
            .use_site => try self.projectUseSiteStep(pending, record, path),
            .outer => try self.projectOuterStep(result, record, path),
            .resumed => try self.projectResumedStep(result, record, ref, path),
        }
    }

    fn deliveredStart(
        self: Context,
        pending: *std.ArrayList(ProjectionTask),
        selected: @FieldType(ProjectionTask, "delivered"),
        child: g.NodeRef,
        record: g.Node,
    ) Error!?p.Id {
        return switch (record) {
            .control => |v| v.block,
            .continuation => |v| next(
                self.program.blocks[
                    @intCast(v.source_block)
                ].terminator,
            ).?.block,
            .attachment => |v| blk: {
                const handler = (try node(self.state, v.handler)).handler;
                break :blk self.program.functions[
                    @intCast(
                        self.program.handlers[
                            @intCast(handler.definition)
                        ].return_function,
                    )
                ].entry;
            },
            .region_scope, .protection, .injection => blk: {
                try pending.append(
                    self.allocator,
                    .{ .delivered = .{ .frame = child, .path = selected.path } },
                );
                break :blk null;
            },
            .cleanup_return => |v| blk: {
                const exit = (try node(self.state, v.exit)).exit;
                if (exit.reason == .normal) try pending.append(
                    self.allocator,
                    .{ .value = .{
                        .value = exit.reason.normal,
                        .path = selected.path,
                    } },
                );
                break :blk null;
            },
            // Resumed operation inputs and cleanup/disposal results are
            // exportable. A dormant token has no hidden native input.
            .one_shot, .multi_template, .pending, .disposal_return, .unwind => null,
            else => return error.InvalidState,
        };
    }

    fn projectDelivered(
        self: Context,
        flow: *BorrowFlow,
        children: []const ?g.NodeRef,
        pending: *std.ArrayList(ProjectionTask),
        delivered: *ProjectionSeen,
        selected: @FieldType(ProjectionTask, "delivered"),
    ) Error!void {
        if ((try delivered.getOrPut(
            self.allocator,
            .{ .id = selected.frame.id, .path = selected.path },
        )).found_existing) return;
        const child = children[
            @intCast(selected.frame.id)
        ] orelse return error.InvalidState;
        const record = try node(self.state, child);
        const start = try self.deliveredStart(pending, selected, child, record);
        if (start) |block| {
            const sources = if (self.framePosition(child)) |position|
                try flow.returnedFrom(block, position, selected.path)
            else
                try flow.returnedAt(block, selected.path);
            for (sources) |source| try pending.append(
                self.allocator,
                .{ .source = .{ .frame = child, .source = source } },
            );
        }
    }

    fn projected(
        self: Context,
        flow: *BorrowFlow,
        children: []const ?g.NodeRef,
        first: ProjectionTask,
    ) Error![]const Projection {
        var pending: std.ArrayList(ProjectionTask) = .empty;
        var result: std.ArrayList(Projection) = .empty;
        var delivered: ProjectionSeen = .empty;
        var seen_values: ProjectionSeen = .empty;
        try pending.append(self.allocator, first);
        while (pending.pop()) |task|
            switch (task) {
                .value => |selected| try self.projectValue(
                    flow,
                    &pending,
                    &result,
                    &seen_values,
                    selected,
                ),
                .source => |selected| try self.projectSource(
                    &pending,
                    &result,
                    selected.frame,
                    selected.source,
                ),
                .delivered => |selected| try self.projectDelivered(
                    flow,
                    children,
                    &pending,
                    &delivered,
                    selected,
                ),
            };
        return result.items;
    }

    fn useProjection(
        self: Context,
        contexts: []UseScope,
        projected_value: Projection,
        use: UseScope,
    ) Error!void {
        switch (projected_value) {
            .value => |value_item| try self.useValue(contexts, value_item, use),
            .borrow => |context| {
                try self.within(context.frame, use.frame);
                try self.within(context.region, use.region);
            },
        }
    }

    fn ownerScope(
        self: Context,
        projected_owner: Projection,
        kind: borrows.Bound,
        region_frames: []const ?g.NodeRef,
    ) Error!?UseScope {
        if (projected_owner == .borrow) {
            const context = projected_owner.borrow;
            return .{
                .frame = if (context.frame_present) self.bound(context.frame) else .{},
                .region = if (context.region_present) self.bound(context.region) else .{},
            };
        }
        var current = projected_owner.value;
        for (0..self.state.nodes.len + 1) |_| {
            const ref = switch (current.body) {
                .reference => |ref| ref,
                .owned => |ref| ref.node,
                else => return null,
            };
            const record = try node(self.state, ref);
            switch (kind) {
                .region => {
                    const region_ref = switch (record) {
                        .region => ref,
                        .cell => |v| v.region,
                        .borrow => |v| v.region,
                        else => return null,
                    };
                    return .{
                        .frame = self.bound(region_frames[@intCast(region_ref.id)]),
                        .region = self.bound(region_ref),
                    };
                },
                .clause, .capture => {
                    const delimiter = switch (record) {
                        .attachment => record.attachment,
                        .one_shot, .multi_template => |v| (try node(
                            self.state,
                            v.delimiter,
                        )).attachment,
                        .package => |v| {
                            current = v.continuation;
                            continue;
                        },
                        else => return null,
                    };
                    const activation = (try node(self.state, delimiter.handler)).handler;
                    return .{
                        .frame = self.bound(
                            if (kind == .clause and
                                delimiter.phase == .active)
                                delimiter.return_to
                            else
                                delimiter.outer,
                        ),
                        .region = self.bound(activation.region),
                    };
                },
            }
        }
        return error.InvalidState;
    }

    fn futureBlockScopes(
        self: *Context,
        flow: *BorrowFlow,
        contexts: []UseScope,
        region_frames: []const ?g.NodeRef,
        children: []const ?g.NodeRef,
        frame: g.NodeRef,
        block: p.Id,
    ) Error!void {
        const constraints = if (self.framePosition(
            frame,
        )) |position| try flow.requiredFrom(
            block,
            position,
        ) else try flow.required(block);
        for (constraints) |constraint| {
            const owners = try self.projected(
                flow,
                children,
                .{ .source = .{ .frame = frame, .source = constraint.owner } },
            );
            const values_to_use = try self.projected(
                flow,
                children,
                .{ .source = .{ .frame = frame, .source = constraint.value } },
            );
            for (owners) |owner| if (try self.ownerScope(
                owner,
                constraint.bound,
                region_frames,
            )) |use| for (values_to_use) |value_item| try self.useProjection(
                contexts,
                value_item,
                use,
            );
        }
    }

    fn futureRecordScopes(
        self: *Context,
        flow: *BorrowFlow,
        contexts: []UseScope,
        region_frames: []const ?g.NodeRef,
        children: []const ?g.NodeRef,
        record: g.Node,
        id: usize,
    ) Error!void {
        const frame: g.NodeRef = .{ .id = id };
        const start: ?p.Id = switch (record) {
            .control => |v| v.block,
            .continuation => |v| next(
                self.program.blocks[
                    @intCast(v.source_block)
                ].terminator,
            ).?.block,
            .attachment => |v| blk: {
                const handler = (try node(self.state, v.handler)).handler;
                break :blk self.program.functions[
                    @intCast(
                        self.program.handlers[
                            @intCast(handler.definition)
                        ].return_function,
                    )
                ].entry;
            },
            else => null,
        };
        if (start) |block| try self.futureBlockScopes(
            flow,
            contexts,
            region_frames,
            children,
            frame,
            block,
        );
        const outside: ?UseScope = switch (record) {
            .attachment => |v| blk: {
                const handler = (try node(self.state, v.handler)).handler;
                break :blk .{
                    .frame = self.bound(if (v.phase == .active) v.return_to else v.outer),
                    .region = self.bound(handler.region),
                };
            },
            .region_scope => |v| .{
                .frame = self.bound(v.return_to),
                .region = self.bound((try node(self.state, v.region)).region.outer),
            },
            .protection => |v| if (v.loan != null) .{
                .frame = self.bound(v.return_to),
                .region = self.bound(v.region),
            } else null,
            else => null,
        };
        if (outside) |use| for (try self.projected(
            flow,
            children,
            .{ .delivered = .{ .frame = frame, .path = 0 } },
        )) |value_item| try self.useProjection(contexts, value_item, use);
    }

    fn futureScopes(
        self: *Context,
        contexts: []UseScope,
        region_frames: []const ?g.NodeRef,
    ) Error!void {
        // Exportable-only schemas cannot carry scoped values. Their borrow
        // constraints have the empty fixed point, including across calls.
        // Surrounding admission still checks records, ownership and holder DAGs.
        const control = switch (self.control) {
            .exportable => return,
            .scoped => |scoped| scoped,
        };
        var flow = try BorrowFlow.initWithControl(
            self.allocator,
            self.program,
            self.facts.exportable,
            control,
        );
        const children = try self.allocator.alloc(?g.NodeRef, self.state.nodes.len);
        @memset(children, null);
        for (self.state.nodes, 0..) |record, id| {
            if (frameParent(record)) |parent| children[@intCast(parent.id)] = .{ .id = id };
            switch (record) {
                .one_shot, .multi_template => |v| if (v.capture) |captured| {
                    children[@intCast(captured.id)] = .{ .id = id };
                },
                .pending => |v| children[@intCast(v.continuation.id)] = .{ .id = id },
                else => {},
            }
        }
        for (self.state.nodes, 0..) |record, id| try self.futureRecordScopes(
            &flow,
            contexts,
            region_frames,
            children,
            record,
            id,
        );
    }

    /// Propagate all use contexts through the immutable holder DAG once. Mutable
    /// cells and dormant captures introduce their own scope boundary, so legal
    /// continuation/cell cycles do not become recursive validation calls.
    fn seedUnwindScope(
        self: *Context,
        record: g.Node,
        contexts: []UseScope,
    ) Error!void {
        switch (record) {
            .unwind => |unwind| for (unwind.values) |item| try self.useValue(
                contexts,
                item,
                .{
                    .frame = self.bound(unwind.cursor),
                    .region = self.bound(try self.availableRegion(unwind.cursor)),
                },
            ),
            else => unreachable,
        }
    }

    fn seedDisposalReturnScope(
        self: *Context,
        record: g.Node,
        contexts: []UseScope,
    ) Error!void {
        switch (record) {
            .disposal_return => |disposal| for (disposal.values) |item| try self.useValue(
                contexts,
                item,
                .{
                    .frame = self.bound(disposal.parent),
                    .region = self.bound(try self.availableRegion(disposal.parent)),
                },
            ),
            else => unreachable,
        }
    }

    fn seedObligationScope(
        self: *Context,
        record: g.Node,
        contexts: []UseScope,
        obligation_frames: []const ?g.NodeRef,
        id: usize,
    ) Error!void {
        switch (record) {
            .obligation => |obligation| if (obligation.cleanup) |cleanup| {
                const frame = obligation_frames[id] orelse return error.InvalidState;
                const protection = (try node(self.state, frame)).protection;
                try self.useValue(
                    contexts,
                    cleanup,
                    .{
                        .frame = self.bound(protection.return_to),
                        .region = self.bound(protection.region),
                    },
                );
                if (obligation.resource) |resource| try self.useValue(
                    contexts,
                    resource,
                    .{
                        .frame = self.bound(protection.return_to),
                        .region = self.bound(protection.region),
                    },
                );
            },
            else => unreachable,
        }
    }

    fn exitConsumer(self: Context, id: usize, active_frame: ?g.NodeRef) ?g.NodeRef {
        const owner = self.exit_custody[id].owner orelse return active_frame;
        if (active_frame) |active| if (self.ancestor(owner, active)) return active_frame;
        return self.state.nodes[@intCast(owner.id)].cleanup_return.parent;
    }

    fn seedExitScope(
        self: *Context,
        record: g.Node,
        contexts: []UseScope,
        active_frame: ?g.NodeRef,
        id: usize,
    ) Error!void {
        switch (record) {
            .exit => |exit| {
                const frame = exit.stop orelse self.exitConsumer(id, active_frame);
                const use: UseScope = .{
                    .frame = self.bound(frame),
                    .region = self.bound(try self.availableRegion(frame)),
                };
                if (exit.reason == .normal) try self.useValue(
                    contexts,
                    exit.reason.normal,
                    use,
                );
                for (exit.discarded) |item| try self.useValue(contexts, item, use);
            },
            else => unreachable,
        }
    }

    fn seedComputationScope(
        _: *Context,
        record: g.Node,
        indegrees: []usize,
    ) Error!void {
        switch (record) {
            .computation => |closure| indegrees[@intCast(closure.environment.id)] += 1,
            else => unreachable,
        }
    }

    fn seedEnvironmentScope(
        self: *Context,
        record: g.Node,
        indegrees: []usize,
    ) Error!void {
        switch (record) {
            .environment, .aggregate, .package => {
                const fields = if (record == .environment)
                    record.environment.values
                else if (record == .aggregate)
                    record.aggregate.fields
                else
                    (&record.package.continuation)[0..1];
                for (fields) |item| if (self.holderRef(item)) |ref| {
                    indegrees[@intCast(ref.id)] += 1;
                };
            },
            else => unreachable,
        }
    }

    fn seedControlScope(
        self: *Context,
        record: g.Node,
        contexts: []UseScope,
        id: usize,
    ) Error!void {
        switch (record) {
            .control => |control| {
                for (self.activations[id].?.bindings) |binding| try self.useValue(
                    contexts,
                    binding.value,
                    .{
                        .frame = self.bound(control.parent),
                        .region = self.bound(control.region),
                    },
                );
            },
            else => unreachable,
        }
    }

    fn seedContinuationScope(
        self: *Context,
        record: g.Node,
        contexts: []UseScope,
        id: usize,
    ) Error!void {
        switch (record) {
            .continuation => |saved| {
                for (self.activations[id].?.bindings) |binding| try self.useValue(
                    contexts,
                    binding.value,
                    .{
                        .frame = self.bound(saved.parent),
                        .region = self.bound(saved.region),
                    },
                );
            },
            else => unreachable,
        }
    }

    fn seedHandlerScope(
        self: *Context,
        record: g.Node,
        contexts: []UseScope,
    ) Error!void {
        switch (record) {
            .handler => |activation| for (activation.state) |item| try self.useValue(
                contexts,
                item,
                .{
                    .frame = self.bound(activation.evidence),
                    .region = self.bound(activation.region),
                },
            ),
            else => unreachable,
        }
    }

    fn seedCellScope(
        self: *Context,
        record: g.Node,
        contexts: []UseScope,
        region_frames: []const ?g.NodeRef,
    ) Error!void {
        switch (record) {
            .cell => |cell| try self.useValue(
                contexts,
                cell.value.?,
                .{
                    .frame = self.bound(region_frames[@intCast(cell.region.id)]),
                    .region = self.bound(cell.region),
                },
            ),
            else => unreachable,
        }
    }

    fn seedOneShotScope(
        self: *Context,
        record: g.Node,
        contexts: []UseScope,
    ) Error!void {
        switch (record) {
            .one_shot, .multi_template => |token| {
                const saved = (try node(self.state, token.capture.?)).continuation;
                for (token.use_site_capabilities) |item| try self.useValue(
                    contexts,
                    item,
                    .{
                        .frame = self.bound(saved.parent),
                        .region = self.bound(saved.region),
                    },
                );
            },
            else => unreachable,
        }
    }

    fn valueScopes(self: *Context) Error!void {
        const length = self.state.nodes.len;
        const contexts = try self.allocator.alloc(UseScope, length);
        @memset(contexts, .{});
        const indegrees = try self.allocator.alloc(usize, length);
        @memset(indegrees, 0);
        const region_frames = try self.allocator.alloc(?g.NodeRef, length);
        @memset(region_frames, null);
        const obligation_frames = try self.allocator.alloc(?g.NodeRef, length);
        @memset(obligation_frames, null);
        for (self.state.nodes, 0..) |record, id| if (record == .region_scope) {
            region_frames[@intCast(record.region_scope.region.id)] = .{ .id = id };
        };
        for (self.state.nodes, 0..) |record, id| if (record == .protection) {
            obligation_frames[@intCast(record.protection.obligation.node.id)] = .{ .id = id };
            if (record.protection.loan) |loan| region_frames[@intCast(loan.id)] = .{ .id = id };
        };
        const active_frame = self.activeFrame();
        for (self.state.nodes, 0..) |record, id|
            switch (record) {
                .unwind => try self.seedUnwindScope(record, contexts),
                .disposal_return => try self.seedDisposalReturnScope(record, contexts),
                .obligation => try self.seedObligationScope(
                    record,
                    contexts,
                    obligation_frames,
                    id,
                ),
                .exit => try self.seedExitScope(record, contexts, active_frame, id),
                .computation => try self.seedComputationScope(record, indegrees),
                .environment, .aggregate, .package => try self.seedEnvironmentScope(
                    record,
                    indegrees,
                ),
                .control => try self.seedControlScope(record, contexts, id),
                .continuation => try self.seedContinuationScope(record, contexts, id),
                .handler => try self.seedHandlerScope(record, contexts),
                .cell => try self.seedCellScope(record, contexts, region_frames),
                .one_shot, .multi_template => try self.seedOneShotScope(record, contexts),
                else => {},
            };
        try self.futureScopes(contexts, region_frames);
        try self.propagateHolderScopes(contexts, indegrees);
    }
    fn propagateHolderScopes(self: *Context, contexts: []UseScope, indegrees: []usize) Error!void {
        var pending: std.ArrayList(usize) = .empty;
        var expected: usize = 0;
        for (self.state.nodes, indegrees, 0..) |record, incoming, id| if (holder(record)) {
            expected += 1;
            if (incoming == 0) try pending.append(self.allocator, id);
        };
        var visited: usize = 0;
        while (pending.pop()) |id| {
            visited += 1;
            const record = self.state.nodes[id];
            if (record == .computation) {
                const target: usize = @intCast(record.computation.environment.id);
                contexts[target].merge(contexts[id]);
                indegrees[target] -= 1;
                if (indegrees[target] == 0) try pending.append(self.allocator, target);
            } else {
                const fields = if (record == .environment)
                    record.environment.values
                else if (record == .aggregate)
                    record.aggregate.fields
                else
                    (&record.package.continuation)[0..1];
                for (fields) |item| {
                    try self.useValue(contexts, item, contexts[id]);
                    if (self.holderRef(item)) |ref| {
                        const target: usize = @intCast(ref.id);
                        indegrees[target] -= 1;
                        if (indegrees[target] == 0) try pending.append(self.allocator, target);
                    }
                }
            }
        }
        if (visited != expected) return error.InvalidState;
    }

    fn holderRef(self: Context, item: g.Value) ?g.NodeRef {
        const ref = switch (item.body) {
            .reference => |ref| ref,
            .owned => |owned| owned.node,
            else => return null,
        };
        return if (holder(self.state.nodes[@intCast(ref.id)])) ref else null;
    }
    fn useValue(self: Context, contexts: []UseScope, item: g.Value, use: UseScope) Error!void {
        if (self.holderRef(item)) |ref| {
            contexts[@intCast(ref.id)].merge(use);
            return;
        }
        const ref = switch (item.body) {
            .reference => |ref| ref,
            .owned => |owned| owned.node,
            else => return,
        };
        switch (try node(self.state, ref)) {
            .attachment => try self.within(ref, use.frame),
            .region => try self.within(ref, use.region),
            .cell => |cell| try self.within(cell.region, use.region),
            .borrow => |borrow| try self.within(borrow.region, use.region),
            .one_shot, .multi_template => |token| {
                const delimiter = (try node(self.state, token.delimiter)).attachment;
                const activation = (try node(self.state, delimiter.handler)).handler;
                try self.within(delimiter.outer, use.frame);
                try self.within(activation.region, use.region);
                if (self.exit_custody.len != 0) {
                    if (self.exit_custody[@intCast(ref.id)].bounding_stop) |stop|
                        try self.within(stop, use.frame);
                }
            },
            else => {},
        }
    }

    fn capture(self: *Context, token: anytype) Error!void {
        const signature = try contracts.resumption(self.program, token.schema);
        if (token.capture == null) return error.InvalidState;
        if (!self.return_path[
            @intCast(token.capture.?.id)
        ].accepts(
            null,
        )) return error.InvalidState;
        const saved = try node(self.state, token.capture.?);
        const delimiter = try node(self.state, token.delimiter);
        if (saved != .continuation or
            delimiter != .attachment or
            delimiter.attachment.phase != .suspended)
            return error.InvalidState;
        if (saved.continuation.source_block >= self.program.blocks.len)
            return error.InvalidReference;
        const source = self.program.blocks[
            @intCast(saved.continuation.source_block)
        ].terminator;
        if (source != .perform or
            source.perform.effect != signature.effect or
            source.perform.capability == null)
            return error.InvalidState;
        const activation = try node(self.state, delimiter.attachment.handler);
        var matching = false;
        for (self.program.handlers[
            @intCast(activation.handler.definition)
        ].clauses) |clause|
            if (clause.effect == signature.effect and
                (clause.resumption == token.schema or
                    try contracts.cloneCompatible(
                        self.program,
                        clause.resumption,
                        token.schema,
                    )))
            {
                matching = true;
                break;
            };
        if (!matching or !std.meta.eql(
            token.evidence,
            saved.continuation.evidence,
        )) return error.TypeMismatch;
        const effect = self.program.effects[@intCast(signature.effect)];
        if (token.use_site_capabilities.len != effect.use_site_effects.len)
            return error.InvalidEffect;
        for (token.use_site_capabilities, effect.use_site_effects) |value_item, id| {
            try self.value(value_item, value_item.schema);
            try contracts.capability(self.program, value_item.schema, id);
        }
        var cursor: ?g.NodeRef = token.capture;
        while (cursor) |ref| {
            if (ref.id == token.delimiter.id) return;
            const frame = try node(self.state, ref);
            try self.captureFrame(signature, @intCast(ref.id));
            cursor = frameParent(frame);
        }
        return error.InvalidScope;
    }

    fn visitFutureCapture(pointer: *anyopaque, frame_id: usize, schema: p.Id) Error!void {
        const self: *Context = @ptrCast(@alignCast(pointer));
        try self.captureFrame(try contracts.resumption(self.program, schema), frame_id);
    }
    fn captureFrame(self: *Context, signature: p.ResumptionType, frame_id: usize) Error!void {
        const frame = self.state.nodes[frame_id];
        switch (frame) {
            .continuation => {
                for (self.activations[frame_id].?.bindings) |binding| try self.capturedValue(
                    signature,
                    binding.value,
                );
            },
            .attachment => |attachment| {
                const handler = (try node(self.state, attachment.handler)).handler;
                for (handler.state) |item| try self.capturedValue(signature, item);
            },
            .disposal_return => |disposal| {
                for (disposal.values) |item| try self.capturedValue(signature, item);
            },
            else => {},
        }
        if (frame == .region_scope) {
            const region_node = (try node(self.state, frame.region_scope.region)).region;
            if (std.mem.indexOfScalar(
                p.Id,
                signature.owned_regions,
                region_node.descriptor,
            ) == null) return error.InvalidOwnership;
        }
        if ((frame == .protection or
            frame == .cleanup_return) and
            (!signature.obligations or
                signature.use == .multi))
            return error.InvalidOwnership;
        if (frame == .protection) if (frame.protection.loan) |loan| {
            const descriptor = (try node(self.state, loan)).region.descriptor;
            if (std.mem.indexOfScalar(
                p.Id,
                signature.owned_regions,
                descriptor,
            ) == null) return error.InvalidOwnership;
        };
    }

    fn capturedValue(_: Context, signature: p.ResumptionType, item: g.Value) Error!void {
        if (std.mem.indexOfScalar(p.Id, signature.capture_bound, item.schema) == null)
            return error.InvalidOwnership;
    }
};
