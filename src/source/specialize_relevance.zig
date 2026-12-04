// Copyright (c) 2026 Boundary contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const ast = @import("ast.zig");
const values = @import("static_value.zig");
const Set = @import("check.zig").Set;
const Knowledge = values.Knowledge;
const Allocator = std.mem.Allocator;
pub const Error = values.Error;
pub const Mask = u64;
pub const leaves_max = @bitSizeOf(Mask);
const no_origin = std.math.maxInt(u8);
const Tag = enum(u8) { dynamic, known, product };
const Cell = struct {
    tag: Tag,
    origin: u8 = no_origin,
    fields: u32 = 0,
    size: u32 = 1,
    deps: Mask = 0,
};
const Fact = []const Cell;
const dynamic_fact: Fact = &.{.{ .tag = .dynamic }};
const literal_fact: Fact = &.{.{ .tag = .known }};
const Edge = struct { callee: usize, deps: []const Mask, origins: []const u8 };
pub const Node = struct {
    function: p.Id,
    key: []const u8,
    leaves: usize,
    unanalyzed: bool,
    local: Mask = 0,
    decisive: Mask = 0,
    varying: Mask = 0,
    edges: []const Edge = &.{},
};
const Binding = struct { variable: p.Id, fact: Fact };

pub const Analysis = struct {
    arena: std.heap.ArenaAllocator,
    module: ast.Module,
    facts: data.admission.SchemaFacts,
    captures: []const Set,
    work: ?*u64,
    nodes: std.ArrayList(Node) = .empty,
    index: std.StringHashMapUnmanaged(usize) = .empty,
    shape: std.ArrayList(u8) = .empty,
    walked: usize = 0,
    settled: usize = 0,

    pub fn init(
        a: Allocator,
        module: ast.Module,
        facts: data.admission.SchemaFacts,
        captures: []const Set,
        work: ?*u64,
    ) Analysis {
        return .{
            .arena = .init(a),
            .module = module,
            .facts = facts,
            .captures = captures,
            .work = work,
        };
    }

    pub fn deinit(self: *Analysis) void {
        self.shape.deinit(self.arena.child_allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn node(self: *Analysis, function: p.Id, arguments: []const Knowledge) Error!*const Node {
        const a = self.arena.child_allocator;
        self.shape.clearRetainingCapacity();
        try encodeFunction(a, &self.shape, function);
        for (arguments) |argument| try encodeKnowledge(a, &self.shape, argument);
        const found = try self.intern(function, self.shape.items);
        try self.complete();
        return &self.nodes.items[found];
    }

    pub fn generalizable(
        self: *Analysis,
        function: p.Id,
        arguments: []const Knowledge,
    ) Error!Mask {
        const found = try self.node(function, arguments);
        if (found.unanalyzed) return 0;
        return found.varying & ~found.decisive;
    }

    fn intern(self: *Analysis, function: p.Id, shape: []const u8) Error!usize {
        try data.admission.spend(self.work, shape.len);
        const entry = try self.index.getOrPut(self.arena.allocator(), shape);
        if (entry.found_existing) return entry.value_ptr.*;
        const key = try self.arena.allocator().dupe(u8, shape);
        entry.key_ptr.* = key;
        entry.value_ptr.* = self.nodes.items.len;
        const leaves = countLeaves(key[@sizeOf(u64)..]);
        try self.nodes.append(self.arena.allocator(), .{
            .function = function,
            .key = key,
            .leaves = leaves,
            .unanalyzed = leaves > leaves_max or !self.eligible(function),
        });
        return entry.value_ptr.*;
    }

    fn eligible(self: *const Analysis, function: p.Id) bool {
        if (function >= self.module.functions.len) return false;
        if (self.module.functions[@intCast(function)].body == null) return false;
        if (self.captures[@intCast(function)].items.len != 0) return false;
        for (self.module.resources) |resource| {
            for ([_][]const p.Id{ resource.introducers, resource.eliminators }) |owners| {
                if (std.mem.indexOfScalar(p.Id, owners, function) != null) return false;
            }
        }
        return true;
    }

    fn complete(self: *Analysis) Error!void {
        while (self.walked < self.nodes.items.len) : (self.walked += 1) {
            if (self.nodes.items[self.walked].unanalyzed) continue;
            var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
            defer scratch.deinit();
            var walk: Walk = .{
                .analysis = self,
                .current = self.walked,
                .scratch = scratch.allocator(),
            };
            try walk.run();
        }
        try self.settle();
    }

    fn settle(self: *Analysis) Error!void {
        const first = self.settled;
        try self.vary(first);
        for (self.nodes.items[first..]) |*n| {
            n.decisive = if (n.unanalyzed) std.math.maxInt(Mask) else n.local;
        }
        var changed = true;
        while (changed) {
            changed = false;
            var cursor = self.nodes.items.len;
            while (cursor > first) {
                cursor -= 1;
                if (try self.pull(cursor)) changed = true;
            }
        }
        self.settled = self.nodes.items.len;
    }

    fn vary(self: *Analysis, first: usize) Error!void {
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        const component = try components(scratch.allocator(), self.nodes.items, first, self.work);
        var changed = true;
        while (changed) {
            changed = false;
            for (self.nodes.items[first..], component) |*n, group| {
                for (n.edges) |edge| {
                    if (edge.callee < first or component[edge.callee - first] != group) continue;
                    if (try self.carry(n.varying, edge)) changed = true;
                }
            }
        }
    }

    fn carry(self: *Analysis, source: Mask, edge: Edge) Error!bool {
        try data.admission.spend(self.work, edge.origins.len);
        const target = &self.nodes.items[edge.callee];
        if (target.unanalyzed) return false;
        var varying = target.varying;
        for (edge.origins, edge.deps, 0..) |origin, deps, leaf| {
            const fresh = origin == no_origin and deps != 0;
            const copied = origin != no_origin and source & bit(origin) != 0;
            if (fresh or copied) varying |= bit(leaf);
        }
        if (varying == target.varying) return false;
        target.varying = varying;
        return true;
    }

    fn pull(self: *Analysis, current: usize) Error!bool {
        const n = &self.nodes.items[current];
        if (n.unanalyzed) return false;
        var gathered = n.decisive;
        for (n.edges) |edge| {
            const target = &self.nodes.items[edge.callee];
            try data.admission.spend(self.work, edge.deps.len);
            for (edge.deps, 0..) |deps, leaf| {
                if (target.unanalyzed or target.decisive & bit(leaf) != 0) gathered |= deps;
            }
        }
        if (gathered == n.decisive) return false;
        n.decisive = gathered;
        return true;
    }
};

fn bit(leaf: usize) Mask {
    return @as(Mask, 1) << @intCast(leaf);
}

fn encodeFunction(a: Allocator, shape: *std.ArrayList(u8), function: p.Id) Error!void {
    var bytes: [@sizeOf(u64)]u8 = undefined;
    std.mem.writeInt(u64, &bytes, function, .little);
    try shape.appendSlice(a, &bytes);
}

fn encodeTag(a: Allocator, shape: *std.ArrayList(u8), tag: Tag, fields: u32) Error!void {
    try shape.append(a, @backingInt(tag));
    if (tag != .product) return;
    var bytes: [@sizeOf(u32)]u8 = undefined;
    std.mem.writeInt(u32, &bytes, fields, .little);
    try shape.appendSlice(a, &bytes);
}

fn encodeKnowledge(a: Allocator, shape: *std.ArrayList(u8), root: Knowledge) Error!void {
    var pending: std.ArrayList(Knowledge) = .empty;
    defer pending.deinit(a);
    try pending.append(a, root);
    while (pending.pop()) |current| switch (current) {
        .dynamic => try encodeTag(a, shape, .dynamic, 0),
        .known => try encodeTag(a, shape, .known, 0),
        .product => |product| {
            const count = std.math.cast(u32, product.fields.len) orelse
                return error.SpecializationLimit;
            try encodeTag(a, shape, .product, count);
            var index = product.fields.len;
            while (index > 0) {
                index -= 1;
                try pending.append(a, product.fields[index]);
            }
        },
    };
}

fn encodeFact(a: Allocator, shape: *std.ArrayList(u8), fact: Fact) Error!void {
    for (fact) |cell| try encodeTag(a, shape, cell.tag, cell.fields);
}

fn countLeaves(shape: []const u8) usize {
    var count: usize = 0;
    var cursor: usize = 0;
    while (cursor < shape.len) {
        const tag: Tag = @fromBackingInt(@intCast(shape[cursor]));
        cursor += 1;
        switch (tag) {
            .dynamic => {},
            .known => count += 1,
            .product => cursor += @sizeOf(u32),
        }
    }
    return count;
}

const Fold = enum { lookup, compute };
const Frame = struct {
    term: p.Id,
    base: usize,
    phase: usize = 0,
    decided: bool = false,
    guard: Fact = dynamic_fact,
    result: Fact = dynamic_fact,
};
const Operand = struct {
    value: p.Id,
    operands: []Fact = &.{},
    cursor: usize = 0,
};

const Walk = struct {
    analysis: *Analysis,
    current: usize,
    scratch: Allocator,
    env: std.ArrayList(Binding) = .empty,
    local: Mask = 0,
    edges: std.ArrayList(Edge) = .empty,

    fn run(self: *Walk) Error!void {
        const n = self.analysis.nodes.items[self.current];
        const function = self.analysis.module.functions[@intCast(n.function)];
        const parameters = try parameterFacts(self.scratch, n.key, function.parameters.len);
        for (function.parameters, parameters) |variable, fact| {
            try self.env.append(self.scratch, .{ .variable = variable, .fact = fact });
        }
        var pending: std.ArrayList(Frame) = .empty;
        try pending.append(self.scratch, .{ .term = function.body.?, .base = self.env.items.len });
        var child: Fact = dynamic_fact;
        while (pending.items.len > 0) {
            const top = pending.items.len - 1;
            if (try self.step(&pending.items[top], child)) |next| {
                try pending.append(self.scratch, .{ .term = next, .base = self.env.items.len });
                continue;
            }
            child = pending.items[top].result;
            self.env.shrinkRetainingCapacity(pending.items[top].base);
            _ = pending.pop();
        }
        const stored = &self.analysis.nodes.items[self.current];
        stored.local = self.local;
        stored.edges = try self.analysis.arena.allocator().dupe(Edge, self.edges.items);
    }

    fn step(self: *Walk, frame: *Frame, child: Fact) Error!?p.Id {
        try data.admission.spend(self.analysis.work, 1);
        const phase = frame.phase;
        frame.phase += 1;
        switch (self.analysis.module.terms[@intCast(frame.term)]) {
            .value => |v| frame.result = try self.value(v),
            .fail => |v| _ = try self.value(v),
            .perform => |v| try self.perform(v),
            .call => |v| try self.call(v.function, v.arguments),
            .yield_then => |v| {
                if (phase == 0) return v;
                frame.result = child;
            },
            .bind => |v| switch (phase) {
                0 => return v.value,
                1 => {
                    try self.bindVariable(v.variable, child);
                    return v.next;
                },
                else => frame.result = child,
            },
            .conditional => |v| return self.conditional(frame, phase, child, v),
            .unpack_product => |v| {
                if (phase != 0) {
                    frame.result = child;
                    return null;
                }
                const record = try self.value(v.value);
                for (v.variables, 0..) |variable, index| {
                    try self.bindVariable(variable, try self.field(record, index));
                }
                return v.body;
            },
            .match_sum => |v| return self.match(frame, phase, child, v),
            else => {},
        }
        return null;
    }

    fn conditional(
        self: *Walk,
        frame: *Frame,
        phase: usize,
        child: Fact,
        v: @FieldType(ast.Term, "conditional"),
    ) Error!?p.Id {
        switch (phase) {
            0 => {
                const condition = try self.value(v.condition);
                frame.decided = self.decide(condition);
                return v.when_true;
            },
            1 => {
                frame.result = child;
                return v.when_false;
            },
            else => frame.result = try self.join(frame.result, child, frame.decided),
        }
        return null;
    }

    fn match(
        self: *Walk,
        frame: *Frame,
        phase: usize,
        child: Fact,
        v: @FieldType(ast.Term, "match_sum"),
    ) Error!?p.Id {
        if (phase == 0) {
            frame.guard = try self.value(v.value);
            frame.decided = self.decide(frame.guard);
        } else {
            self.env.shrinkRetainingCapacity(frame.base);
            frame.result = if (phase == 1) child else try self.join(frame.result, child, true);
        }
        if (phase == v.cases.len) {
            if (!frame.decided) frame.result = dynamic_fact;
            return null;
        }
        const payload: Fact = if (frame.decided)
            try self.derived(.compute, &.{frame.guard})
        else
            dynamic_fact;
        try self.bindVariable(v.cases[phase].variable, payload);
        return v.cases[phase].body;
    }

    fn bindVariable(self: *Walk, variable: p.Id, fact: Fact) Error!void {
        try self.env.append(self.scratch, .{ .variable = variable, .fact = fact });
    }

    fn lookup(self: *Walk, variable: p.Id) Error!Fact {
        var cursor = self.env.items.len;
        while (cursor > 0) {
            try data.admission.spend(self.analysis.work, 1);
            cursor -= 1;
            if (self.env.items[cursor].variable == variable) return self.env.items[cursor].fact;
        }
        return dynamic_fact;
    }

    fn decide(self: *Walk, fact: Fact) bool {
        if (!isKnown(fact)) return false;
        self.local |= fact[0].deps;
        return true;
    }

    fn derived(self: *Walk, fold: Fold, operands: []const Fact) Error!Fact {
        var deps: Mask = 0;
        for (operands) |operand| deps |= allDeps(operand);
        if (fold == .lookup) self.local |= deps;
        const cell = try self.scratch.alloc(Cell, 1);
        cell[0] = .{ .tag = .known, .deps = deps };
        return cell;
    }

    fn join(self: *Walk, left: Fact, right: Fact, decided: bool) Error!Fact {
        if (isDynamic(left)) return if (decided) right else dynamic_fact;
        if (isDynamic(right)) return if (decided) left else dynamic_fact;
        const cell = try self.scratch.alloc(Cell, 1);
        const same = isKnown(left) and isKnown(right) and left[0].origin == right[0].origin;
        cell[0] = .{
            .tag = .known,
            .deps = allDeps(left) | allDeps(right),
            .origin = if (same) left[0].origin else no_origin,
        };
        return cell;
    }

    fn field(self: *Walk, fact: Fact, index: usize) Error!Fact {
        if (isDynamic(fact)) return dynamic_fact;
        if (isKnown(fact)) return self.derived(.compute, &.{fact});
        if (index >= fact[0].fields) return dynamic_fact;
        var cursor: usize = 1;
        for (0..index) |_| {
            try data.admission.spend(self.analysis.work, 1);
            cursor += fact[cursor].size;
        }
        return fact[cursor..][0..fact[cursor].size];
    }

    fn construct(self: *Walk, operands: []const Fact) Error!Fact {
        var all_known = true;
        var all_dynamic = true;
        var size: usize = 1;
        for (operands) |operand| {
            all_known = all_known and isKnown(operand);
            all_dynamic = all_dynamic and isDynamic(operand);
            size += operand.len;
        }
        if (all_dynamic) return dynamic_fact;
        if (all_known) {
            const cell = try self.scratch.alloc(Cell, 1);
            var deps: Mask = 0;
            for (operands) |operand| deps |= operand[0].deps;
            cell[0] = .{ .tag = .known, .deps = deps };
            return cell;
        }
        try data.admission.spend(self.analysis.work, size);
        const cells = try self.scratch.alloc(Cell, size);
        cells[0] = .{
            .tag = .product,
            .fields = std.math.cast(u32, operands.len) orelse return error.SpecializationLimit,
            .size = std.math.cast(u32, size) orelse return error.SpecializationLimit,
        };
        var cursor: usize = 1;
        for (operands) |operand| {
            @memcpy(cells[cursor..][0..operand.len], operand);
            cursor += operand.len;
        }
        return cells;
    }

    fn primitive(self: *Walk, expression: ast.Value, operands: []const Fact) Error!Fact {
        const op = expression.expression.primitive;
        if (!self.analysis.facts.exportable[@intCast(expression.schema)]) return dynamic_fact;
        switch (op.opcode) {
            .product => return self.construct(operands),
            .field => return self.field(operands[0], @intCast(op.immediate)),
            .move => return operands[0],
            else => {},
        }
        for (operands) |operand| if (!isKnown(operand)) return dynamic_fact;
        const fold: Fold = switch (op.opcode) {
            .sequence_get, .sequence_length => .lookup,
            .variant_tag,
            .variant_payload,
            .variant,
            .sequence,
            .boolean_not,
            .integer_add,
            .integer_sub,
            .integer_mul,
            .integer_div,
            .integer_rem,
            .integer_bit_and,
            .integer_bit_or,
            .integer_bit_xor,
            .equal,
            .less,
            .integer_convert,
            .integer_bit_not,
            .enum_tag,
            .select,
            => .compute,
            else => return dynamic_fact,
        };
        return self.derived(fold, operands);
    }

    fn value(self: *Walk, root: p.Id) Error!Fact {
        var pending: std.ArrayList(Operand) = .empty;
        try pending.append(self.scratch, try self.enter(root));
        while (pending.items.len > 0) {
            const top = pending.items[pending.items.len - 1];
            const expression = self.analysis.module.values[@intCast(top.value)];
            if (expression.expression == .primitive and top.cursor < top.operands.len) {
                const next = expression.expression.primitive.operands[top.cursor];
                try pending.append(self.scratch, try self.enter(next));
                continue;
            }
            const result = try self.finish(top);
            _ = pending.pop();
            if (pending.items.len == 0) return result;
            const parent = &pending.items[pending.items.len - 1];
            parent.operands[parent.cursor] = result;
            parent.cursor += 1;
        }
        unreachable;
    }

    fn enter(self: *Walk, id: p.Id) Error!Operand {
        try data.admission.spend(self.analysis.work, 1);
        const expression = self.analysis.module.values[@intCast(id)].expression;
        if (expression != .primitive) return .{ .value = id };
        const count = expression.primitive.operands.len;
        return .{ .value = id, .operands = try self.scratch.alloc(Fact, count) };
    }

    fn finish(self: *Walk, frame: Operand) Error!Fact {
        const expression = self.analysis.module.values[@intCast(frame.value)];
        return switch (expression.expression) {
            .variable => |variable| self.lookup(variable),
            .literal => literal_fact,
            .lambda => dynamic_fact,
            .primitive => self.primitive(expression, frame.operands),
        };
    }

    fn perform(self: *Walk, operation: ast.Operation) Error!void {
        _ = try self.value(operation.payload);
        if (operation.capability) |capability| _ = try self.value(capability);
        for (operation.bodies) |body| _ = try self.value(body);
        for (operation.use_site_capabilities) |capability| _ = try self.value(capability);
    }

    fn call(self: *Walk, function: p.Id, arguments: []const p.Id) Error!void {
        const facts = try self.scratch.alloc(Fact, arguments.len);
        for (arguments, facts) |argument, *fact| fact.* = try self.value(argument);
        if (!self.analysis.eligible(function)) return;
        const storage = self.analysis.arena.allocator();
        var shape: std.ArrayList(u8) = .empty;
        try encodeFunction(self.scratch, &shape, function);
        for (facts) |fact| try encodeFact(self.scratch, &shape, fact);
        const callee = try self.analysis.intern(function, shape.items);
        var deps: std.ArrayList(Mask) = .empty;
        var origins: std.ArrayList(u8) = .empty;
        for (facts) |fact| for (fact) |cell| if (cell.tag == .known) {
            try deps.append(storage, cell.deps);
            try origins.append(storage, cell.origin);
        };
        try self.edges.append(self.scratch, .{
            .callee = callee,
            .deps = deps.items,
            .origins = origins.items,
        });
    }
};

fn isKnown(fact: Fact) bool {
    return fact.len == 1 and fact[0].tag == .known;
}

fn isDynamic(fact: Fact) bool {
    return fact.len == 1 and fact[0].tag == .dynamic;
}

fn allDeps(fact: Fact) Mask {
    var deps: Mask = 0;
    for (fact) |cell| deps |= cell.deps;
    return deps;
}

fn parameterFacts(a: Allocator, key: []const u8, count: usize) Error![]Fact {
    const result = try a.alloc(Fact, count);
    var cursor: usize = @sizeOf(u64);
    var leaf: usize = 0;
    for (result) |*fact| {
        var cells: std.ArrayList(Cell) = .empty;
        var open: usize = 1;
        while (open > 0) : (open -= 1) {
            const tag: Tag = @fromBackingInt(@intCast(key[cursor]));
            cursor += 1;
            var cell: Cell = .{ .tag = tag };
            if (tag == .known) {
                cell.deps = bit(leaf);
                cell.origin = @intCast(leaf);
                leaf += 1;
            }
            if (tag == .product) {
                cell.fields = std.mem.readInt(u32, key[cursor..][0..@sizeOf(u32)], .little);
                cursor += @sizeOf(u32);
                open += cell.fields;
            }
            try cells.append(a, cell);
        }
        try measure(a, cells.items);
        fact.* = cells.items;
    }
    return result;
}

fn measure(a: Allocator, cells: []Cell) Error!void {
    var sizes: std.ArrayList(u32) = .empty;
    defer sizes.deinit(a);
    var cursor = cells.len;
    while (cursor > 0) {
        cursor -= 1;
        var size: u32 = 1;
        for (0..cells[cursor].fields) |_| size += sizes.pop().?;
        cells[cursor].size = size;
        try sizes.append(a, size);
    }
}

const Rebuild = struct {
    source: []const Knowledge,
    schema: p.Id,
    fields: []Knowledge,
    index: usize,
};

pub fn generalize(
    a: Allocator,
    arguments: []const Knowledge,
    mask: Mask,
    work: ?*u64,
) Error![]Knowledge {
    const result = try a.alloc(Knowledge, arguments.len);
    var leaf: usize = 0;
    for (arguments, result) |argument, *target| {
        target.* = try generalizeOne(a, argument, mask, &leaf, work);
    }
    return result;
}

fn generalizeOne(
    a: Allocator,
    root: Knowledge,
    mask: Mask,
    leaf: *usize,
    work: ?*u64,
) Error!Knowledge {
    var pending: std.ArrayList(Rebuild) = .empty;
    defer pending.deinit(a);
    var current = root;
    var entering = true;
    while (entering or pending.items.len > 0) {
        try data.admission.spend(work, 1);
        if (entering) {
            switch (current) {
                .dynamic => {},
                .known => {
                    if (leaf.* < leaves_max and mask & bit(leaf.*) != 0) current = .dynamic;
                    leaf.* += 1;
                },
                .product => |product| if (product.fields.len != 0) {
                    try pending.append(a, .{
                        .source = product.fields,
                        .schema = product.schema,
                        .fields = try a.alloc(Knowledge, product.fields.len),
                        .index = 0,
                    });
                    current = product.fields[0];
                    continue;
                },
            }
            entering = false;
        }
        if (pending.items.len == 0) break;
        const top = &pending.items[pending.items.len - 1];
        top.fields[top.index] = current;
        top.index += 1;
        if (top.index < top.source.len) {
            current = top.source[top.index];
            entering = true;
            continue;
        }
        current = .{ .product = .{ .schema = top.schema, .fields = top.fields } };
        _ = pending.pop();
    }
    return current;
}

const unvisited = std.math.maxInt(usize);
const Visit = struct { node: usize, cursor: usize = 0 };

fn components(a: Allocator, nodes: []const Node, first: usize, work: ?*u64) Error![]usize {
    const count = nodes.len - first;
    const order = try a.alloc(usize, count);
    const low = try a.alloc(usize, count);
    const group = try a.alloc(usize, count);
    const open = try a.alloc(bool, count);
    @memset(order, unvisited);
    @memset(open, false);
    var stack: std.ArrayList(usize) = .empty;
    var visits: std.ArrayList(Visit) = .empty;
    var next: usize = 0;
    for (0..count) |root| {
        if (order[root] != unvisited) continue;
        try visits.append(a, .{ .node = root });
        while (visits.items.len > 0) {
            try data.admission.spend(work, 1);
            const top = &visits.items[visits.items.len - 1];
            const v = top.node;
            if (top.cursor == 0 and order[v] == unvisited) {
                order[v] = next;
                low[v] = next;
                next += 1;
                try stack.append(a, v);
                open[v] = true;
            }
            const edges = nodes[first + v].edges;
            if (top.cursor < edges.len) {
                const callee = edges[top.cursor].callee;
                top.cursor += 1;
                if (callee < first) continue;
                const w = callee - first;
                if (order[w] == unvisited) {
                    try visits.append(a, .{ .node = w });
                } else if (open[w]) low[v] = @min(low[v], order[w]);
                continue;
            }
            _ = visits.pop();
            if (visits.items.len > 0) {
                const parent = visits.items[visits.items.len - 1].node;
                low[parent] = @min(low[parent], low[v]);
            }
            if (low[v] != order[v]) continue;
            while (stack.pop()) |member| {
                open[member] = false;
                group[member] = v;
                if (member == v) break;
            }
        }
    }
    return group;
}
