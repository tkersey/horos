// Copyright (c) 2026 Boundary contributors. MIT license.
//! Direct lowering into function-local stable slots. No block-parameter program
//! is built. The returned construction owns admitted records and flow facts;
//! encoding checks the current records again before producing canonical BPI3.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;
const ast = @import("ast.zig");
const source = @import("../source.zig");
const check = @import("check.zig");
const Error = source.Error || data.activation_flow.Error || data.activation_types.Error;
const scope = @import("binding_scope.zig");
const none = scope.empty;

/// A binding can have several locations after source control duplication.
/// Presence here does not assert liveness at every cut; inspect the admitted
/// activation binding at the selected final function and slot.
pub const RecoveryBinding = struct {
    source_function: p.Id,
    variable: p.Id,
    source_schema: p.Id,
    function: p.Id,
    slot: p.Id,
    schema: p.Id,

    /// Transport an actual lowering origin through a checked correspondence.
    /// This operation does not certify the correspondence or the source origin.
    pub fn relocated(
        self: RecoveryBinding,
        map: data.coalescing.Correspondence,
    ) error{InvalidCorrespondence}!?RecoveryBinding {
        const functions = map.maps[@backingInt(data.relocation.Kind.function)];
        const schemas = map.maps[@backingInt(data.relocation.Kind.schema)];
        if (self.function >= functions.len or
            self.function >= map.locals.len or
            self.schema >= schemas.len)
            return error.InvalidCorrespondence;
        const function = functions[@intCast(self.function)];
        if (function == data.relocation.missing) return null;
        const slots = map.locals[@intCast(self.function)].slots;
        if (self.slot >= slots.len or schemas[
            @intCast(self.schema)
        ] == data.relocation.missing) return error.InvalidCorrespondence;
        var result = self;
        result.function = function;
        result.schema = schemas[@intCast(self.schema)];
        result.slot = slots[@intCast(self.slot)];
        return result;
    }
};
pub const RecoveryEvidence = struct {
    correspondence: data.coalescing.Correspondence,
};

pub const Construction = struct {
    arena: std.heap.ArenaAllocator,
    program: ir.Program,
    flow: data.activation_flow.Facts,
    recovery: []const RecoveryBinding = &.{},
    /// Independently checked parameter locations. These do not promise that a
    /// parameter remains live at every instruction in its function.
    parameters: []const RecoveryBinding = &.{},
    recovery_evidence: ?RecoveryEvidence = null,
    hints: []const data.binding_time.Hint,

    pub fn image(self: *const Construction) data.program_image.Image {
        return .{ .program = self.program, .hints = self.hints };
    }

    pub fn encode(
        self: *const Construction,
        allocator: std.mem.Allocator,
    ) data.program_image.Error![]u8 {
        return data.program_image.encodeAlloc(allocator, self.image());
    }

    pub fn deinit(self: *Construction) void {
        self.flow.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Borrow source only during the call; own the resulting records independently.
/// No analysis scratch or authoring AST survives in the result arena. This
/// construction does not grant executable/trusted status.
pub fn lower(allocator: std.mem.Allocator, input: ast.Module) Error!Construction {
    return lowerObserved(allocator, input, .{});
}

pub fn lowerObserved(
    allocator: std.mem.Allocator,
    input: ast.Module,
    options: source.CompileOptions,
) Error!Construction {
    return lowerInternal(allocator, input, &.{}, false, &.{}, options);
}

pub fn lowerComponent(
    allocator: std.mem.Allocator,
    input: ast.Module,
    imports: []const p.Id,
    borrows: []const data.borrow_contract.Summary,
) Error!Construction {
    return lowerComponentObserved(allocator, input, imports, borrows, .{});
}
pub fn lowerComponentObserved(
    allocator: std.mem.Allocator,
    input: ast.Module,
    imports: []const p.Id,
    borrows: []const data.borrow_contract.Summary,
    options: source.CompileOptions,
) Error!Construction {
    return lowerInternal(allocator, input, imports, true, borrows, options);
}
fn lowerInternal(
    allocator: std.mem.Allocator,
    input: ast.Module,
    imports: []const p.Id,
    component: bool,
    borrows: []const data.borrow_contract.Summary,
    options: source.CompileOptions,
) Error!Construction {
    options.resetObservations();
    if (options.hints) |hints| if (hints.table.len != 0) {
        if (component or !try hints.recordedAgainst(input)) return error.InvalidSource;
        if (options.contract != .structural) return error.InvalidCorrespondence;
    };
    if (component and options.recovery) return error.InvalidSource;
    return (lowerBody(
        allocator,
        input,
        imports,
        component,
        borrows,
        options,
        false,
        null,
        null,
    ) catch |err| {
        if (options.diagnostic) |diagnostic| diagnostic.code = err;
        return err;
    }).?;
}

/// Reconstruct the canonical input to recovery-preserving coalescing. The
/// frontend remains trusted; no submitted intermediate program is accepted.
pub fn lowerRecoveryInput(allocator: std.mem.Allocator, input: ast.Module) Error!Construction {
    return lowerRecoveryInputWithWork(allocator, input, null);
}

pub fn lowerRecoveryInputWithWork(
    allocator: std.mem.Allocator,
    input: ast.Module,
    work: ?*u64,
) Error!Construction {
    return (try lowerBody(
        allocator,
        input,
        &.{},
        false,
        &.{},
        .{ .recovery = true },
        true,
        work,
        null,
    )).?;
}
pub fn admitWithWork(
    allocator: std.mem.Allocator,
    input: ast.Module,
    work: *u64,
) Error!void {
    return admitObservedWithWork(allocator, input, work, null);
}

pub const AdmissionObserver = struct {
    context: *anyopaque,
    receive: *const fn (*anyopaque, ir.Program, check.Facts) source.Error!void,
};

const Observation = union(enum) {
    admission: AdmissionObserver,
    constructors: *ConstructorDerivation,
};

const ConstructorDerivation = struct {
    storage: std.mem.Allocator,
    bindings: []const source.constructor_bindings.Binding = &.{},

    fn receive(self: *@This(), compiler: *Compiler, program: ir.Program) Error!void {
        _ = try data.contracts.validateDiagnosedWithWork(
            compiler.allocator,
            program,
            null,
            compiler.work,
        );
        try data.admission.spend(compiler.work, program.constructors.len);
        const bindings = try self.storage.alloc(
            source.constructor_bindings.Binding,
            program.constructors.len,
        );
        var initialized: usize = 0;
        errdefer {
            for (bindings[0..initialized]) |binding| self.storage.free(binding.captures);
            self.storage.free(bindings);
        }
        for (bindings, program.constructors) |*binding, constructor| {
            const captures = compiler.facts.functions[@intCast(constructor.function)].items;
            try data.admission.spend(compiler.work, captures.len);
            binding.* = .{
                .function = constructor.function,
                .schema = constructor.schema,
                .captures = try self.storage.dupe(u64, captures),
            };
            initialized += 1;
        }
        self.bindings = bindings;
    }
};

pub fn deriveConstructorBindings(
    allocator: std.mem.Allocator,
    storage: std.mem.Allocator,
    input: ast.Module,
    work: *u64,
) Error![]const source.constructor_bindings.Binding {
    var derivation: ConstructorDerivation = .{ .storage = storage };
    _ = try lowerBody(allocator, input, &.{}, false, &.{}, .{}, false, work, .{
        .constructors = &derivation,
    });
    return derivation.bindings;
}

pub fn admitObservedWithWork(
    allocator: std.mem.Allocator,
    input: ast.Module,
    work: *u64,
    observer: ?AdmissionObserver,
) Error!void {
    const observation: ?Observation = if (observer) |selected|
        .{ .admission = selected }
    else
        null;
    _ = try lowerBody(allocator, input, &.{}, false, &.{}, .{}, false, work, observation);
}

fn lowerBody(
    allocator: std.mem.Allocator,
    input: ast.Module,
    imports: []const p.Id,
    component: bool,
    borrows: []const data.borrow_contract.Summary,
    options: source.CompileOptions,
    recovery_input: bool,
    work: ?*u64,
    observer: ?Observation,
) Error!?Construction {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The source checker is independent of both lowering representations.
    // Only genuine captures are enumerated; intermediate free sets share roots.
    options.stage(.source_check);
    const facts = try check.analyzeComponentWithWork(a, input, imports, options.diagnostic, work);
    const traits = try data.traits.deriveWithWork(a, input.schemas, work);
    options.stage(.lowering);
    var compiler: Compiler = .{
        .work = work,
        .allocator = a,
        .source = input,
        .facts = facts,
        .capture_observer = options.captures,
        .slot_variables = if (options.captures != null) try a.alloc(
            []const ?p.Id,
            input.functions.len,
        ) else &.{},
        .cacheable = try @import("value_cache.zig").deriveWithWork(a, input, traits, work),
        .uses = traits,
        .recovery_enabled = options.recovery,
        .hinted = try hintedValues(a, input, hintTable(options)),
    };
    const program = try lowerProgram(&compiler, options);
    if (options.diagnostic) |diagnostic| diagnostic.function = null;
    try checkPrimitiveCatalog(&compiler, program, options);
    if (observer) |selected| if (selected == .constructors) {
        try selected.constructors.receive(&compiler, program);
        return null;
    };
    options.stage(.target_check);
    var original_facts = try checkTarget(
        allocator,
        &compiler,
        program,
        imports,
        component,
        borrows,
        null,
        compiler.originalCaptureObserver(),
        options,
    );
    original_facts.deinit();
    if (observer) |selected| {
        const admitted = selected.admission;
        try admitted.receive(admitted.context, program, facts);
    }
    if (work != null and !recovery_input) return null;
    if (work) |remaining| {
        var direct_records: data.wire.Writer = .{ .remaining = remaining };
        try data.record.write(ir.Program, program, &direct_records);
    }
    const ordered = try optimizeDirect(&compiler, program, options);
    if (!component and !recovery_input) return try coalesce(allocator, ordered, &compiler, options);
    return try ownConstruction(allocator, ordered, &compiler, imports, component, borrows, options);
}

fn hintTable(options: source.CompileOptions) []const ast.Hint {
    return if (options.hints) |hints| hints.table else &.{};
}

fn hintedValues(
    a: std.mem.Allocator,
    input: ast.Module,
    hints: []const ast.Hint,
) Error![]const ?data.binding_time.Kind {
    if (hints.len == 0) return &.{};
    const hinted = try a.alloc(?data.binding_time.Kind, input.values.len);
    @memset(hinted, null);
    for (hints) |hint| {
        if (hint.value >= input.values.len) return error.InvalidSource;
        const kind = &hinted[@intCast(hint.value)];
        kind.* = if (kind.*) |present| present.join(hint.kind) else hint.kind;
    }
    return hinted;
}

fn checkPrimitiveCatalog(
    compiler: *Compiler,
    program: ir.Program,
    options: source.CompileOptions,
) Error!void {
    try data.admission.spend(compiler.work, compiler.source.values.len);
    const slots = try compiler.allocator.alloc(p.Id, compiler.source.values.len);
    for (compiler.source.values, slots) |value, *slot| slot.* = value.schema;
    for (compiler.source.values, 0..) |value, index| {
        if (value.expression != .primitive) continue;
        if (options.diagnostic) |diagnostic| diagnostic.value = index;
        const op = value.expression.primitive;
        try data.admission.spend(compiler.work, op.operands.len);
        try data.admission.spend(compiler.work, op.failures.len);
        try data.admission.validateInstructionShapeWithWork(program, .{
            .opcode = op.opcode,
            .result_type = value.schema,
            .operands = op.operands,
            .immediate = op.immediate,
            .failures = op.failures,
        }, slots, compiler.uses, compiler.work);
    }
    if (options.diagnostic) |diagnostic| diagnostic.value = null;
}

const CompilationObserver = struct {
    options: source.CompileOptions,
    compiler: *Compiler,
    fn correspondence(
        context: *anyopaque,
        trace: *const data.coalescing.OriginsTrace,
    ) data.coalescing.Error!void {
        const self: *CompilationObserver = @ptrCast(@alignCast(context));
        self.compiler.correspondence = try data.coalescing.Correspondence.copy(
            self.compiler.allocator,
            trace,
        );
        for (self.compiler.recovery_bindings.items) |binding| {
            if (try binding.relocated(self.compiler.correspondence.?)) |final|
                try self.compiler.final_bindings.append(self.compiler.allocator, final);
        }
        if (self.options.coalescing.correspondence) |observer| try observer.receive(
            observer.context,
            trace,
        );
    }
    fn service(
        context: *anyopaque,
        report: ?data.closed_compilation.ServiceObservation.Report,
    ) void {
        const self: *CompilationObserver = @ptrCast(@alignCast(context));
        const observer = self.options.compilation_observer.?;
        observer.service.?.receive(observer.context, report);
    }
    fn enter(context: *anyopaque, stage: data.closed_compilation.Stage) void {
        const self: *CompilationObserver = @ptrCast(@alignCast(context));
        self.options.stage(if (stage == .p01) .coalescing else .semantic_optimization);
        if (self.options.compilation_observer) |observer| observer.enter(observer.context, stage);
    }
};
fn coalesce(
    allocator: std.mem.Allocator,
    program: ir.Program,
    compiler: *Compiler,
    options: source.CompileOptions,
) Error!Construction {
    var observation: CompilationObserver = .{ .options = options, .compiler = compiler };
    var statistics: data.closed_compilation.Statistics = .{};
    defer if (options.semantic_statistics) |out| {
        out.* = statistics;
    };
    var detail: data.coalescing.Diagnostic = .{};
    var selected = options.coalescing;
    if (options.recovery) selected.correspondence = .{
        .context = &observation,
        .receive = CompilationObserver.correspondence,
    };
    if (options.diagnostic) |diagnostic| {
        diagnostic.target = .{};
        diagnostic.function = null;
        diagnostic.variable = null;
        diagnostic.origins = .{};
        selected.diagnostic = &detail;
    }
    defer {
        if (options.diagnostic != null) if (options.coalescing.diagnostic) |out| {
            out.* = detail;
        };
    }
    const hinted: data.program_image.Image = .{
        .program = program,
        .hints = data.binding_time.normalize(compiler.hint_sites.items),
    };
    var result = data.closed_compilation.run(
        allocator,
        hinted,
        compilationOptions(options, &observation, &statistics, selected),
    ) catch |err| {
        diagnoseCoalescing(compiler, options, statistics, detail);
        return err;
    };
    errdefer result.deinit();
    return finishCoalescing(allocator, program, compiler, options, &result);
}

fn checkTarget(
    allocator: std.mem.Allocator,
    compiler: *Compiler,
    program: ir.Program,
    imports: []const p.Id,
    component: bool,
    borrows: []const data.borrow_contract.Summary,
    origins: ?[]const p.Id,
    observer: ?data.activation_ownership.CaptureObserver,
    options: source.CompileOptions,
) Error!data.activation_flow.Facts {
    if (component) return data.activation_ownership.analyzeComponentObserved(
        allocator,
        program,
        imports,
        borrows,
        observer,
    );
    // Admission can fail before setting a location (notably on allocation).
    // A previous pass's function ID belongs to a different, unprojected catalog.
    if (options.diagnostic) |diagnostic| {
        diagnostic.target = .{};
        diagnostic.function = null;
        diagnostic.variable = null;
        diagnostic.origins = .{};
    }
    return data.activation_ownership.analyzeObservedWithWork(
        allocator,
        program,
        if (options.diagnostic) |diagnostic| &diagnostic.target else null,
        observer,
        compiler.work,
    ) catch |err|
        {
            if (options.diagnostic) |diagnostic| {
                @import("diagnostic_origins.zig").translate(
                    diagnostic,
                    program,
                    origins,
                    compiler.facts.functions,
                );
            }
            return err;
        };
}

const ConstructorKey = struct { function: p.Id, schema: p.Id };
const Compiler = struct {
    work: ?*u64 = null,
    allocator: std.mem.Allocator,
    source: ast.Module,
    facts: check.Facts,
    capture_observer: ?@import("diagnostic.zig").CaptureObserver,
    slot_variables: [][]const ?p.Id,
    recovery_enabled: bool = false,
    recovery_bindings: std.ArrayList(RecoveryBinding) = .empty,
    parameter_bindings: std.ArrayList(RecoveryBinding) = .empty,
    final_bindings: std.ArrayList(RecoveryBinding) = .empty,
    correspondence: ?data.coalescing.Correspondence = null,
    hinted: []const ?data.binding_time.Kind,
    hint_sites: std.ArrayList(data.binding_time.Hint) = .empty,
    cacheable: []const bool,
    uses: data.traits.Facts,
    constants: std.ArrayList(p.Literal) = .empty,
    blocks: std.ArrayList(ir.Block) = .empty,
    captures: std.ArrayList(p.Capture) = .empty,
    constructors: std.ArrayList(p.Constructor) = .empty,
    constructor_ids: std.AutoHashMapUnmanaged(ConstructorKey, p.Id) = .empty,

    fn originalCaptureObserver(self: *Compiler) ?data.activation_ownership.CaptureObserver {
        const observer = self.capture_observer orelse return null;
        return .{
            .context = self,
            .capture = observeCapture,
            .explanation = if (observer.explanation != null) observeExplanation else null,
        };
    }

    fn rememberBinding(self: *Compiler, function: p.Id, variable: p.Id, slot: p.Id) Error!void {
        if (!self.recovery_enabled) return;
        try self.recovery_bindings.append(
            self.allocator,
            self.bindingOrigin(function, variable, slot),
        );
    }
    fn bindingOrigin(
        self: *const Compiler,
        function: p.Id,
        variable: p.Id,
        slot: p.Id,
    ) RecoveryBinding {
        const schema = self.source.variables[@intCast(variable)];
        return .{
            .source_function = function,
            .variable = variable,
            .source_schema = schema,
            .function = function,
            .slot = slot,
            .schema = schema,
        };
    }
    const binding_lists = .{ "recovery_bindings", "parameter_bindings", "hint_sites" };

    fn reorderBindings(
        context: *anyopaque,
        maps: []const ?[]const p.Id,
    ) std.mem.Allocator.Error!void {
        const self: *Compiler = @ptrCast(@alignCast(context));
        inline for (binding_lists) |field|
            for (@field(
                self,
                field,
            ).items) |*binding| if (maps[@intCast(binding.function)]) |slots| {
                binding.slot = slots[@intCast(binding.slot)];
            };
    }

    fn selectTails(self: *Compiler, program: ir.Program) Error!ir.Program {
        const a = self.allocator;
        var selection = try data.tail_clauses.optimize(a, program, self.uses);
        inline for (binding_lists) |field| {
            const bindings = &@field(self, field);
            for (0..bindings.items.len) |index| {
                var binding = bindings.items[index];
                binding.function = try selection.tail(a, binding.function, binding.slot) orelse
                    continue;
                try bindings.append(a, binding);
            }
        }
        return selection.program;
    }

    fn noteHint(self: *Compiler, function: p.Id, value: p.Id, slot: p.Id) Error!void {
        if (self.hinted.len == 0) return;
        const kind = self.hinted[@intCast(value)] orelse return;
        try self.hint_sites.append(
            self.allocator,
            .{ .function = function, .slot = slot, .kind = kind },
        );
    }

    fn observeCapture(
        pointer: *anyopaque,
        function: p.Id,
        selected: *const data.activation_ownership.CaptureSite,
        slot: p.Id,
    ) void {
        const self: *Compiler = @ptrCast(@alignCast(pointer));
        if (self.slot_variables[@intCast(function)][@intCast(slot)]) |variable|
            self.capture_observer.?.capture(self.capture_observer.?.context, selected, variable);
    }

    fn observeExplanation(
        pointer: *anyopaque,
        function: p.Id,
        selected: *const data.activation_ownership.CaptureSite,
        slot: p.Id,
        explanation: ?data.activation_ownership.CaptureExplanation,
    ) void {
        const self: *Compiler = @ptrCast(@alignCast(pointer));
        const variable = self.slot_variables[@intCast(function)][@intCast(slot)] orelse return;
        var mapped = explanation;
        if (mapped) |*present| {
            const reasons = self.allocator.dupe(
                data.activation_ownership.CaptureExplanation.Reason,
                present.reasons,
            ) catch {
                self.capture_observer.?.explanation.?(
                    self.capture_observer.?.context,
                    selected,
                    variable,
                    null,
                );
                return;
            };
            for (reasons) |*reason| if (reason.location.function) |origin_function| {
                if (reason.location.slot) |origin_slot|
                    reason.location.source_variable = self.slot_variables[
                        @intCast(origin_function)
                    ][
                        @intCast(origin_slot)
                    ];
            };
            present.reasons = reasons;
        }
        self.capture_observer.?.explanation.?(
            self.capture_observer.?.context,
            selected,
            variable,
            mapped,
        );
    }

    fn constructor(self: *Compiler, function: p.Id, schema: p.Id, value_id: p.Id) Error!p.Id {
        if (self.capture_observer) |observer| for (self.facts.functions[
            @intCast(function)
        ].items) |variable|
            observer.closure(observer.context, value_id, variable);
        const key: ConstructorKey = .{ .function = function, .schema = schema };
        if (self.constructor_ids.get(key)) |id| return id;
        const shape = self.source.schemas[@intCast(schema)];
        if (shape != .internal or shape.internal != .computation) return error.TypeMismatch;
        const free = self.facts.functions[@intCast(function)].items;
        try data.admission.spend(self.work, free.len);
        const fields = try self.allocator.alloc(p.Id, free.len);
        for (fields, free) |*field, name| field.* = self.source.variables[@intCast(name)];
        const capture = self.captures.items.len;
        try self.captures.append(self.allocator, .{
            .fields = fields,
            .use = shape.internal.computation.use,
        });
        const id = self.constructors.items.len;
        try self.constructors.append(self.allocator, .{
            .function = function,
            .schema = schema,
            .capture = capture,
        });
        try self.constructor_ids.put(self.allocator, key, id);
        return id;
    }

    fn unit(self: *Compiler) Error!p.Id {
        const selected = try check.selectUnit(
            self.source.schemas,
            self.constants.items,
            self.work,
        ) orelse return error.TypeMismatch;
        if (selected.constant) |id| return id;
        const id = self.constants.items.len;
        try self.constants.append(self.allocator, .{ .schema = selected.schema, .bytes = &.{} });
        return id;
    }
};

fn stableHandlers(
    allocator: std.mem.Allocator,
    input: []const p.Handler,
    work: ?*u64,
) Error![]const ir.Handler {
    try data.admission.spend(work, input.len);
    const output = try allocator.alloc(ir.Handler, input.len);
    for (output, input) |*target, handler| {
        try data.admission.spend(work, handler.clauses.len);
        const clauses = try allocator.alloc(ir.Clause, handler.clauses.len);
        for (clauses, handler.clauses) |*clause, original| {
            clause.* = .{
                .effect = original.effect,
                .function = original.function,
                .resumption = original.resumption,
            };
        }
        target.* = .{
            .mode = handler.mode,
            .input = handler.input,
            .answer = handler.answer,
            .return_function = handler.return_function,
            .clauses = clauses,
            .state = handler.state,
            .effects = handler.effects,
        };
    }
    return output;
}

const Continuation = struct { block: p.Id, destination: p.Id };
const Task = struct {
    block: p.Id,
    term: p.Id,
    environment: p.Id,
    next: ?Continuation,
    custody: p.Id,
};
const TaskKey = struct {
    term: p.Id,
    environment: p.Id,
    next: p.Id,
    destination: p.Id,
    custody: p.Id,
};

const Function = struct {
    compiler: *Compiler,
    id: p.Id,
    slots: std.ArrayList(p.Id) = .empty,
    slot_variables: std.ArrayList(?p.Id) = .empty,
    custody: std.ArrayList(ir.CustodyScope) = .empty,
    bindings: scope.Scopes,
    tasks: std.ArrayList(Task) = .empty,
    memo: std.AutoHashMapUnmanaged(TaskKey, p.Id) = .empty,
    returned: ?Continuation = null,

    fn lower(self: *Function) Error!ir.Function {
        const compiler = self.compiler;
        const definition = compiler.source.functions[@intCast(self.id)];
        try self.custody.append(compiler.allocator, .{});
        const free = compiler.facts.functions[@intCast(self.id)].items;
        const input_count = std.math.add(usize, free.len, definition.parameters.len) catch
            return error.RelationLimit;
        try data.admission.spend(compiler.work, input_count);
        const inputs = try compiler.allocator.alloc(p.Id, input_count);
        var environment: p.Id = none;
        for (free, 0..) |name, index| {
            environment = try self.bind(environment, name);
            inputs[index] = try self.resolve(environment, name);
        }
        for (definition.parameters, 0..) |name, index| {
            environment = try self.bind(environment, name);
            inputs[free.len + index] = try self.resolve(environment, name);
            if (compiler.recovery_enabled)
                try compiler.parameter_bindings.append(
                    compiler.allocator,
                    compiler.bindingOrigin(self.id, name, inputs[free.len + index]),
                );
        }
        const entry = if (definition.body) |body| try self.schedule(
            body,
            environment,
            null,
            0,
        ) else data.relocation.missing;
        while (self.tasks.pop()) |task| try self.emit(task);
        std.debug.assert(self.tasks.items.len == 0);
        std.debug.assert(inputs.len == free.len + definition.parameters.len);
        std.debug.assert(self.custody.items.len >= 1 and self.custody.items[0].parent == null);
        if (compiler.capture_observer != null) {
            std.debug.assert(self.slot_variables.items.len == self.slots.items.len);
            compiler.slot_variables[@intCast(self.id)] = self.slot_variables.items;
        }
        return .{
            .entry = entry,
            .inputs = inputs,
            .layout = .{ .slots = self.slots.items },
            .custody = self.custody.items,
            .result = definition.result,
            .effects = definition.effects,
            .regions = definition.regions,
        };
    }

    fn slot(self: *Function, schema: p.Id) Error!p.Id {
        try data.admission.spend(self.compiler.work, 1);
        const id = self.slots.items.len;
        try self.slots.append(self.compiler.allocator, schema);
        if (self.compiler.capture_observer != null) try self.slot_variables.append(
            self.compiler.allocator,
            null,
        );
        return id;
    }

    fn bind(self: *Function, parent: p.Id, name: p.Id) Error!p.Id {
        const destination = try self.slot(self.compiler.source.variables[@intCast(name)]);
        try self.compiler.rememberBinding(self.id, name, destination);
        if (self.compiler.capture_observer != null) self.slot_variables.items[
            @intCast(destination)
        ] = name;
        return self.bindings.bind(parent, name, destination);
    }

    fn bindingCustody(self: *Function, parent: p.Id, names: []const p.Id) Error!p.Id {
        for (names) |name| {
            try data.admission.spend(self.compiler.work, 1);
            const schema = self.compiler.source.variables[@intCast(name)];
            if (self.compiler.uses.copy[@intCast(schema)]) continue;
            const id = self.custody.items.len;
            try self.custody.append(self.compiler.allocator, .{ .parent = parent });
            return id;
        }
        return parent;
    }

    fn resolve(self: *const Function, environment: p.Id, name: p.Id) Error!p.Id {
        return self.bindings.resolve(environment, name);
    }

    fn reserveBlock(self: *Function) Error!p.Id {
        try data.admission.spend(self.compiler.work, 1);
        const id = self.compiler.blocks.items.len;
        try self.compiler.blocks.append(self.compiler.allocator, .{
            .function = self.id,
            .instructions = &.{},
            .terminator = .{ .return_value = none },
        });
        return id;
    }

    fn schedule(
        self: *Function,
        term_id: p.Id,
        env: p.Id,
        next: ?Continuation,
        custody: p.Id,
    ) Error!p.Id {
        const key: TaskKey = .{
            .term = term_id,
            .environment = env,
            .custody = custody,
            .next = if (next) |n| n.block else none,
            .destination = if (next) |n| n.destination else none,
        };
        if (self.memo.get(key)) |id| return id;
        const block = try self.reserveBlock();
        try self.memo.put(self.compiler.allocator, key, block);
        try self.tasks.append(self.compiler.allocator, .{
            .block = block,
            .term = term_id,
            .environment = env,
            .custody = custody,
            .next = next,
        });
        return block;
    }

    fn returnSite(self: *Function) Error!Continuation {
        if (self.returned) |next| return next;
        const result = self.compiler.source.functions[@intCast(self.id)].result;
        const destination = try self.slot(result);
        const block = try self.reserveBlock();
        self.compiler.blocks.items[@intCast(block)].terminator = .{ .return_value = destination };
        const next: Continuation = .{ .block = block, .destination = destination };
        self.returned = next;
        return next;
    }

    fn edge(self: *Function, next: Continuation, value: ir.Source) Error!ir.Edge {
        if (value == .slot and value.slot == next.destination) return .{ .block = next.block };
        const assignments = try self.compiler.allocator.alloc(ir.Assignment, 1);
        assignments[0] = .{ .destination = next.destination, .source = value };
        return .{ .block = next.block, .assignments = assignments };
    }

    fn emit(self: *Function, task: Task) Error!void {
        try data.admission.spend(self.compiler.work, 1);
        var block: Block = .{ .function = self, .environment = task.environment };
        const terminator = try self.term(&block, task);
        self.compiler.blocks.items[@intCast(task.block)] = .{
            .function = self.id,
            .custody = task.custody,
            .instructions = block.instructions.items,
            .terminator = terminator,
        };
    }

    fn term(self: *Function, block: *Block, task: Task) Error!ir.Terminator {
        var current = task;
        var traversed: usize = 0;
        while (self.compiler.source.terms[@intCast(current.term)] == .bind) {
            try data.admission.spend(self.compiler.work, 1);
            const expression = self.compiler.source.terms[@intCast(current.term)];
            const binding = expression.bind;
            const value_term = self.compiler.source.terms[@intCast(binding.value)];
            const schema = self.compiler.source.variables[@intCast(binding.variable)];
            // Owned bindings introduce custody scopes and keep their original
            // boundaries. A copyable value has no such scope transition.
            if (value_term != .value or !self.compiler.uses.copy[@intCast(schema)]) break;
            if (traversed >= self.compiler.source.terms.len) return error.InvalidSource;
            traversed += 1;
            const first_fresh = self.slots.items.len;
            const value = try block.value(value_term.value);
            if (value < first_fresh) {
                // Preserve distinct named-variable provenance for aliases.
                const environment = try self.bind(current.environment, binding.variable);
                const rest = try self.schedule(
                    binding.next,
                    environment,
                    current.next,
                    current.custody,
                );
                return .{ .jump = try self.edge(
                    .{
                        .block = rest,
                        .destination = try self.resolve(environment, binding.variable),
                    },
                    .{ .slot = value },
                ) };
            }
            if (self.compiler.capture_observer != null) self.slot_variables.items[
                @intCast(value)
            ] = binding.variable;
            try self.compiler.rememberBinding(self.id, binding.variable, value);
            current.environment = try self.bindings.bind(
                current.environment,
                binding.variable,
                value,
            );
            current.term = binding.next;
            block.environment = current.environment;
            // Staging remains eager. A repeated cell read after a write must
            // execute again, even when source expressions share an ID.
            block.computed.clearAndFree(self.compiler.allocator);
            block.products.clearAndFree(self.compiler.allocator);
        }
        return self.termAfterValues(block, current);
    }

    fn termAfterValues(self: *Function, block: *Block, task: Task) Error!ir.Terminator {
        const expression = self.compiler.source.terms[@intCast(task.term)];
        switch (expression) {
            .bind => |binding| {
                const env = try self.bind(task.environment, binding.variable);
                const custody = try self.bindingCustody(task.custody, &.{binding.variable});
                const rest = try self.schedule(binding.next, env, task.next, custody);
                const next: Continuation = .{
                    .block = rest,
                    .destination = try self.resolve(env, binding.variable),
                };
                // A control operation ends this block in the same custody
                // scope. Its result still enters the binding's successor scope.
                // Do not add an empty edge after eagerly staged operands.
                const value_term = self.compiler.source.terms[@intCast(binding.value)];
                switch (value_term) {
                    .call,
                    .apply,
                    .perform,
                    .handle,
                    .with_region,
                    .protect,
                    .resume_value,
                    .resume_with,
                    .resume_computation,
                    => return self.control(block, value_term, next),
                    else => {},
                }
                return .{ .jump = .{
                    .block = try self.schedule(binding.value, task.environment, next, task.custody),
                } };
            },
            .value => |value| {
                const result = try block.value(value);
                return if (task.next) |next|
                    .{ .jump = try self.edge(next, .{ .slot = result }) }
                else
                    .{ .return_value = result };
            },
            .fail => |value| return .{ .fail = try block.value(value) },
            .yield_then => |body| return .{ .yield_value = .{
                .block = try self.schedule(body, task.environment, task.next, task.custody),
            } },
            .conditional => |branch| return .{ .branch = .{
                .condition = try block.value(branch.condition),
                .when_true = .{
                    .block = try self.schedule(
                        branch.when_true,
                        task.environment,
                        task.next,
                        task.custody,
                    ),
                },
                .when_false = .{
                    .block = try self.schedule(
                        branch.when_false,
                        task.environment,
                        task.next,
                        task.custody,
                    ),
                },
            } },
            .match_sum => return self.match(block, task),
            .unpack_product => return self.unpack(block, task),
            .dispose => return self.dispose(block, task),
            else => return self.control(block, expression, task.next),
        }
    }

    fn match(self: *Function, block: *Block, task: Task) Error!ir.Terminator {
        const selected = self.compiler.source.terms[@intCast(task.term)].match_sum;
        const value = try block.value(selected.value);
        try data.admission.spend(self.compiler.work, selected.cases.len);
        const cases = try self.compiler.allocator.alloc(ir.Edge, selected.cases.len);
        for (cases, selected.cases) |*edge_value, case| {
            const env = try self.bind(task.environment, case.variable);
            const custody = try self.bindingCustody(task.custody, &.{case.variable});
            edge_value.* = try self.edge(.{
                .block = try self.schedule(case.body, env, task.next, custody),
                .destination = try self.resolve(env, case.variable),
            }, .returned);
        }
        return .{ .switch_variant = .{ .value = value, .cases = cases } };
    }

    fn unpack(self: *Function, block: *Block, task: Task) Error!ir.Terminator {
        const unpacking = self.compiler.source.terms[@intCast(task.term)].unpack_product;
        const value = try block.value(unpacking.value);
        try data.admission.spend(self.compiler.work, unpacking.variables.len);
        const destinations = try self.compiler.allocator.alloc(p.Id, unpacking.variables.len);
        var env = task.environment;
        for (destinations, unpacking.variables) |*destination, name| {
            env = try self.bind(env, name);
            destination.* = try self.resolve(env, name);
        }
        const custody = try self.bindingCustody(task.custody, unpacking.variables);
        return .{ .unpack_product = .{
            .value = value,
            .destinations = destinations,
            .next = .{ .block = try self.schedule(unpacking.body, env, task.next, custody) },
        } };
    }

    fn dispose(self: *Function, block: *Block, task: Task) Error!ir.Terminator {
        const owned = try block.value(self.compiler.source.terms[@intCast(task.term)].dispose);
        const next = task.next orelse try self.returnSite();
        var adapter: Block = .{ .function = self, .environment = task.environment };
        const literal = try self.compiler.unit();
        const schema = self.compiler.constants.items[@intCast(literal)].schema;
        const unit = try adapter.instruction(schema, .{
            .opcode = .constant,
            .immediate = literal,
        });
        const id = try self.reserveBlock();
        self.compiler.blocks.items[@intCast(id)] = .{
            .function = self.id,
            .custody = task.custody,
            .instructions = adapter.instructions.items,
            .terminator = .{ .jump = try self.edge(next, .{ .slot = unit }) },
        };
        return .{ .dispose = .{ .owned = owned, .next = .{ .block = id } } };
    }

    fn control(
        self: *Function,
        block: *Block,
        expression: ast.Term,
        continuation: ?Continuation,
    ) Error!ir.Terminator {
        const next = try self.edge(continuation orelse try self.returnSite(), .returned);
        return switch (expression) {
            .call => |call| .{ .call = .{
                .function = call.function,
                .arguments = try block.callArguments(call.function, call.arguments),
                .next = next,
            } },
            .apply => |apply| try block.application(apply, next),
            .perform => |perform| .{ .perform = .{
                .effect = perform.effect,
                .capability = try block.optional(perform.capability),
                .payload = try block.value(perform.payload),
                .bodies = try block.values(perform.bodies),
                .use_site_capabilities = try block.values(perform.use_site_capabilities),
                .next = next,
            } },
            .handle => |handle| try block.handler(handle, next),
            else => return self.retainedControl(block, expression, next),
        };
    }

    fn retainedControl(
        self: *Function,
        block: *Block,
        expression: ast.Term,
        next: ir.Edge,
    ) Error!ir.Terminator {
        _ = self;
        return switch (expression) {
            .resume_value => |resume_value| .{ .resume_value = .{
                .resumption = try block.value(resume_value.resumption),
                .argument = try block.value(resume_value.argument),
                .next = next,
            } },
            .resume_with => |resume_with| .{ .resume_with = .{
                .resumption = try block.value(resume_with.resumption),
                .argument = try block.value(resume_with.argument),
                .handler = resume_with.handler,
                .state = try block.values(resume_with.state),
                .next = next,
            } },
            .resume_computation => |resume_computation| .{ .resume_computation = .{
                .resumption = try block.value(resume_computation.resumption),
                .computation = try block.value(resume_computation.computation),
                .next = next,
            } },
            .protect => |protect| .{ .protect = .{
                .body = try block.value(protect.body),
                .cleanup = try block.value(protect.cleanup),
                .arguments = try block.values(protect.arguments),
                .resource = try block.optional(protect.resource),
                .loan_region = protect.loan_region,
                .next = next,
            } },
            .with_region => |region| .{ .with_region = .{
                .region = region.region,
                .body = try block.value(region.body),
                .arguments = try block.values(region.arguments),
                .next = next,
            } },
            else => return error.InvalidSource,
        };
    }
};

const Block = struct {
    function: *Function,
    environment: p.Id,
    instructions: std.ArrayList(ir.Instruction) = .empty,
    computed: std.AutoHashMapUnmanaged(p.Id, p.Id) = .empty,
    products: std.AutoHashMapUnmanaged(p.Id, []const p.Id) = .empty,

    fn handler(
        self: *Block,
        handle: @FieldType(ast.Term, "handle"),
        next: ir.Edge,
    ) Error!ir.Terminator {
        const compiler = self.function.compiler;
        const body_value = compiler.source.values[@intCast(handle.body)];
        const shape = compiler.source.schemas[@intCast(body_value.schema)];
        // A reusable closed lambda reads no operand and has no authored effect
        // or fault. Place only that construction next to its immediate use;
        // all argument/state evaluation keeps its original relative order.
        const closed = body_value.expression == .lambda and
            compiler.facts.functions[@intCast(body_value.expression.lambda)].items.len == 0 and
            shape == .internal and
            shape.internal == .computation and
            shape.internal.computation.use == .reusable;
        const early_body: ?p.Id = if (closed) null else try self.value(handle.body);
        const arguments = try self.values(handle.arguments);
        const state = try self.values(handle.state);
        const body = early_body orelse try self.value(handle.body);
        return .{ .handle = .{
            .handler = handle.handler,
            .body = body,
            .arguments = arguments,
            .state = state,
            .next = next,
        } };
    }

    const Operation = struct {
        opcode: p.Opcode,
        operands: []const p.Id = &.{},
        immediate: p.Id = 0,
        failures: []const p.InstructionFailure = &.{},
    };

    fn instruction(self: *Block, schema: p.Id, operation: Operation) Error!p.Id {
        // Slots written in this block are fresh. A copyable product therefore
        // still contains these exact operand values, even after later mutable
        // operations. Keep its construction and all operand evaluation; only
        // the redundant projection is omitted. Never forward a consumed owner.
        const compiler = self.function.compiler;
        if (operation.opcode == .field and operation.operands.len == 1 and
            operation.failures.len == 0 and compiler.uses.copy[@intCast(schema)])
        {
            if (self.products.get(operation.operands[0])) |fields| {
                const product = compiler.source.schemas[
                    @intCast(self.function.slots.items[
                        @intCast(operation.operands[0])
                    ])
                ].product;
                // Full target admission follows lowering. Leave malformed source
                // projections intact for that owner to reject, rather than
                // erasing their invalid type, index, arity or failure mapping.
                if (operation.immediate < fields.len and operation.immediate < product.len and
                    product[@intCast(operation.immediate)] == schema)
                    return fields[@intCast(operation.immediate)];
            }
        }
        const destination = try self.function.slot(schema);
        try self.instructions.append(self.function.compiler.allocator, .{
            .destination = destination,
            .opcode = operation.opcode,
            .operands = operation.operands,
            .immediate = operation.immediate,
            .failures = operation.failures,
        });
        if (operation.opcode == .product and compiler.source.schemas[
            @intCast(schema)
        ] == .product and
            compiler.uses.copy[@intCast(schema)] and compiler.uses.drop[@intCast(schema)])
            try self.products.put(compiler.allocator, destination, operation.operands);
        return destination;
    }

    const ValueTask = struct { id: p.Id, operands: []p.Id, next: usize = 0 };
    fn value(self: *Block, id: p.Id) Error!p.Id {
        if (self.computed.get(id)) |slot| return slot;
        const compiler = self.function.compiler;
        var tasks: std.ArrayList(ValueTask) = .empty;
        defer tasks.deinit(compiler.allocator);
        try tasks.append(compiler.allocator, try self.valueTask(id));
        while (tasks.items.len != 0) {
            try data.admission.spend(compiler.work, 1);
            const task = &tasks.items[tasks.items.len - 1];
            const expression = compiler.source.values[@intCast(task.id)].expression;
            if (expression == .primitive and task.next < task.operands.len) {
                const child = expression.primitive.operands[task.next];
                if (self.computed.get(child)) |slot| {
                    task.operands[task.next] = slot;
                    task.next += 1;
                } else try tasks.append(compiler.allocator, try self.valueTask(child));
                continue;
            }
            const result = try self.emitValue(task.id, task.operands);
            try compiler.noteHint(self.function.id, task.id, result);
            if (compiler.cacheable[@intCast(task.id)])
                try self.computed.put(compiler.allocator, task.id, result);
            _ = tasks.pop();
            if (tasks.items.len == 0) return result;
            const parent = &tasks.items[tasks.items.len - 1];
            parent.operands[parent.next] = result;
            parent.next += 1;
        }
        return error.InvalidSource;
    }

    fn valueTask(self: *Block, id: p.Id) Error!ValueTask {
        const compiler = self.function.compiler;
        const expression = compiler.source.values[@intCast(id)].expression;
        const count = if (expression == .primitive) expression.primitive.operands.len else 0;
        try data.admission.spend(compiler.work, count);
        return .{ .id = id, .operands = try compiler.allocator.alloc(p.Id, count) };
    }

    fn emitValue(self: *Block, id: p.Id, operands: []const p.Id) Error!p.Id {
        const compiler = self.function.compiler;
        const definition = compiler.source.values[@intCast(id)];
        const operation: Operation = switch (definition.expression) {
            .variable => |name| return self.function.resolve(self.environment, name),
            .literal => |literal| .{ .opcode = .constant, .immediate = literal },
            .primitive => |primitive| .{
                .opcode = primitive.opcode,
                .operands = operands,
                .immediate = primitive.immediate,
                .failures = primitive.failures,
            },
            .lambda => |function| .{
                .opcode = .computation,
                .operands = try self.captures(function),
                .immediate = try compiler.constructor(function, definition.schema, id),
            },
        };
        return self.instruction(definition.schema, operation);
    }

    fn captures(self: *Block, function: p.Id) Error![]const p.Id {
        const compiler = self.function.compiler;
        const free = compiler.facts.functions[@intCast(function)].items;
        try data.admission.spend(compiler.work, free.len);
        const result = try compiler.allocator.alloc(p.Id, free.len);
        for (result, free) |*slot, name| {
            slot.* = try self.function.resolve(self.environment, name);
        }
        return result;
    }

    fn callArguments(self: *Block, function: p.Id, supplied: []const p.Id) Error![]const p.Id {
        const captured = try self.captures(function);
        const arguments = try self.values(supplied);
        const count = std.math.add(usize, captured.len, arguments.len) catch
            return error.RelationLimit;
        try data.admission.spend(self.function.compiler.work, count);
        return std.mem.concat(self.function.compiler.allocator, p.Id, &.{ captured, arguments });
    }

    fn application(self: *Block, apply: anytype, next: ir.Edge) Error!ir.Terminator {
        const compiler = self.function.compiler;
        const value_definition = compiler.source.values[@intCast(apply.computation)];
        if (value_definition.expression == .lambda) direct: {
            const function = value_definition.expression.lambda;
            // Moving an owner into a closure precedes argument evaluation. Keep
            // that custody boundary unless all captures can remain in the caller.
            for (compiler.facts.functions[@intCast(function)].items) |name| {
                const schema = compiler.source.variables[@intCast(name)];
                if (!compiler.uses.copy[@intCast(schema)]) break :direct;
            }
            // Keep the source callable's signature/capture contract in target
            // admission even though execution needs no closure object.
            _ = try compiler.constructor(function, value_definition.schema, apply.computation);
            return .{ .call = .{
                .function = function,
                .arguments = try self.callArguments(function, apply.arguments),
                .next = next,
            } };
        }
        return .{ .apply = .{
            .computation = try self.value(apply.computation),
            .arguments = try self.values(apply.arguments),
            .next = next,
        } };
    }

    fn values(self: *Block, supplied: []const p.Id) Error![]const p.Id {
        try data.admission.spend(self.function.compiler.work, supplied.len);
        const result = try self.function.compiler.allocator.alloc(p.Id, supplied.len);
        for (result, supplied) |*slot, id| slot.* = try self.value(id);
        return result;
    }

    fn optional(self: *Block, supplied: ?p.Id) Error!?p.Id {
        return if (supplied) |id| try self.value(id) else null;
    }
};

fn lowerProgram(compiler: *Compiler, options: source.CompileOptions) Error!ir.Program {
    const a = compiler.allocator;
    const owned = compiler.source;
    try data.admission.spend(compiler.work, owned.constants.len);
    try data.admission.spend(compiler.work, owned.functions.len);
    try compiler.constants.appendSlice(a, owned.constants);
    const functions = try a.alloc(ir.Function, owned.functions.len);
    for (functions, 0..) |*function, id| {
        if (options.diagnostic) |diagnostic| diagnostic.function = id;
        var lowering: Function = .{
            .compiler = compiler,
            .id = id,
            .bindings = .{
                .allocator = a,
                .name_count = owned.variables.len,
                .work = compiler.work,
            },
        };
        function.* = try lowering.lower();
    }
    std.debug.assert(functions.len == owned.functions.len);
    std.debug.assert(compiler.captures.items.len == compiler.constructors.items.len);
    return .{
        .roots = .{
            .entry = owned.entry,
            .result = owned.functions[@intCast(owned.entry)].result,
            .failure = owned.failure,
        },
        .schemas = owned.schemas,
        .constants = compiler.constants.items,
        .effects = owned.effects,
        .functions = functions,
        .blocks = compiler.blocks.items,
        .handlers = try stableHandlers(a, owned.handlers, compiler.work),
        .scopes = .{
            .captures = compiler.captures.items,
            .region_count = owned.region_count,
            .resources = owned.resources,
        },
        .constructors = compiler.constructors.items,
    };
}

fn optimizeDirect(
    compiler: *Compiler,
    program: ir.Program,
    options: source.CompileOptions,
) Error!ir.Program {
    const a = compiler.allocator;
    options.stage(.direct_optimization);
    const threaded = try @import("thread_jumps.zig").optimize(a, program);
    // Tail-clause conversion adds functions and erases a resumption input.
    // Recovery keeps the general clauses; source specialization and checked
    // structural coalescing remain enabled.
    const selected = if (options.recovery) threaded else try compiler.selectTails(threaded);
    return try @import("slot_order.zig").optimizeObserved(
        a,
        selected,
        if (options.recovery or compiler.hinted.len != 0) .{
            .context = compiler,
            .receive = Compiler.reorderBindings,
        } else null,
    );
}

fn ownConstruction(
    allocator: std.mem.Allocator,
    ordered: ir.Program,
    compiler: *Compiler,
    imports: []const p.Id,
    component: bool,
    borrows: []const data.borrow_contract.Summary,
    options: source.CompileOptions,
) Error!Construction {
    if (component) {
        if (options.semantic_statistics) |stats| stats.outcome = .deferred_open_component;
        if (options.coalescing.statistics) |stats| stats.* = .{
            .rounds = stats.rounds,
            .outcome = .deferred_open_component,
        };
    }
    var output = std.heap.ArenaAllocator.init(allocator);
    errdefer output.deinit();
    options.stage(.source_copy);
    const result = try source.own(ir.Program, output.allocator(), ordered);
    options.stage(.target_check);
    const recovery = try output.allocator().dupe(RecoveryBinding, compiler.recovery_bindings.items);
    const parameters = try output.allocator().dupe(
        RecoveryBinding,
        compiler.parameter_bindings.items,
    );
    const hints = try output.allocator().dupe(
        data.binding_time.Hint,
        data.binding_time.normalize(compiler.hint_sites.items),
    );
    const flow = try checkTarget(
        allocator,
        compiler,
        result,
        imports,
        component,
        borrows,
        null,
        null,
        options,
    );
    options.stage(.complete);
    if (options.diagnostic) |diagnostic| diagnostic.* = .{ .phase = .complete };
    std.debug.assert(result.roots.entry < result.functions.len);
    std.debug.assert(
        flow.positions.len == result.blocks.len and flow.live.len == result.blocks.len,
    );
    return .{
        .arena = output,
        .program = result,
        .flow = flow,
        .recovery = recovery,
        .parameters = parameters,
        .hints = hints,
    };
}

fn compilationOptions(
    options: source.CompileOptions,
    observation: *CompilationObserver,
    statistics: *data.closed_compilation.Statistics,
    selected: data.coalescing.Options,
) data.closed_compilation.Options {
    return .{
        .contract = options.contract,
        .objective = options.objective,
        .image_growth_bytes = options.image_growth_bytes,
        .max_image_bytes = options.max_image_bytes,
        .profile = options.profile,
        .work_limit = options.semantic_work_limit,
        .round_limit = options.semantic_round_limit,
        .statistics = statistics,
        .observer = .{
            .context = observation,
            .enter = CompilationObserver.enter,
            .service = if (options.compilation_observer) |observer|
                if (observer.service) |service|
                    .{ .contract = service.contract, .receive = CompilationObserver.service }
                else
                    null
            else
                null,
        },
        .coalescing = selected,
    };
}

fn diagnoseCoalescing(
    compiler: *Compiler,
    options: source.CompileOptions,
    statistics: data.closed_compilation.Statistics,
    detail: data.coalescing.Diagnostic,
) void {
    if (options.diagnostic) |diagnostic| {
        if (statistics.stages_run != 0 or
            (statistics.failed_stage != null and
                statistics.failed_stage != .p01))
        {
            // Semantic records no longer use the source's original indices.
            diagnostic.target = .{};
            diagnostic.origins = .{ .ambiguous = true };
            diagnostic.function = null;
            diagnostic.variable = null;
            return;
        }
        diagnostic.target = detail.target;
        diagnostic.origins = detail.origins;
        if (detail.origins.count != 0) {
            const function = detail.origins.functions[0];
            diagnostic.function = function;
            if (!detail.origins.ambiguous and detail.target.capture != null) {
                if (detail.target.field) |field| {
                    const free = compiler.facts.functions[@intCast(function)].items;
                    if (field < free.len) diagnostic.variable = free[@intCast(field)];
                }
            }
        }
    }
}

fn finishCoalescing(
    allocator: std.mem.Allocator,
    program: ir.Program,
    compiler: *Compiler,
    options: source.CompileOptions,
    result: *data.closed_compilation.Compiled,
) Error!Construction {
    const recovery = try result.arena.allocator().dupe(
        RecoveryBinding,
        compiler.final_bindings.items,
    );
    for (recovery) |binding| {
        if (binding.function >= result.program.functions.len) return error.InvalidSource;
        const slots = result.program.functions[@intCast(binding.function)].layout.slots;
        if (binding.slot >= slots.len or slots[
            @intCast(binding.slot)
        ] != binding.schema) return error.InvalidSource;
    }
    var parameters: std.ArrayList(RecoveryBinding) = .empty;
    const evidence: ?RecoveryEvidence = if (options.recovery) try source.own(
        RecoveryEvidence,
        result.arena.allocator(),
        .{ .correspondence = compiler.correspondence orelse return error.InvalidCorrespondence },
    ) else null;
    if (evidence) |proof| {
        try data.coalescing.validateCorrespondence(
            allocator,
            program,
            result.program,
            proof.correspondence,
        );
        for (compiler.parameter_bindings.items) |binding|
            if (try binding.relocated(proof.correspondence)) |final|
                try parameters.append(result.arena.allocator(), final);
    }
    const constructed: Construction = .{
        .arena = result.arena,
        .program = result.program,
        .flow = result.flow,
        .recovery = recovery,
        .parameters = parameters.items,
        .recovery_evidence = evidence,
        .hints = result.hints,
    };
    options.stage(.complete);
    if (options.diagnostic) |diagnostic| diagnostic.* = .{ .phase = .complete };
    std.debug.assert(constructed.program.roots.entry < constructed.program.functions.len);
    std.debug.assert(
        constructed.flow.positions.len == constructed.program.blocks.len and
            constructed.flow.live.len == constructed.program.blocks.len,
    );
    if (options.recovery) std.debug.assert(constructed.recovery_evidence != null);
    return constructed;
}
