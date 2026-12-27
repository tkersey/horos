// Copyright (c) 2026 Boundary contributors. MIT license.
//! The successor image encodes stable records directly, with no legacy fallback.
const std = @import("std");
const ir = @import("activation.zig");
const wire = @import("wire.zig");
const record = @import("record.zig");
const body_record = @import("program_record.zig");
const admission = @import("activation_ownership.zig");
const flow = @import("activation_flow.zig");
const sets = @import("analysis_sets.zig");
const binding_time = @import("binding_time.zig");
pub const Error = admission.Error || binding_time.Error;
pub const magic = "ABL_BPI3";
pub const identity_domain = "boundary.program/v3\x00";
/// Native defaults follow the allocator; finite budgets are caller policy.
pub const Limits = struct { max_decoded_bytes: usize = std.math.maxInt(usize) };

pub const Image = struct {
    program: ir.Program,
    hints: []const binding_time.Hint,

    pub fn unhinted(program: ir.Program) Image {
        return .{ .program = program, .hints = &.{} };
    }
};

pub fn encodedLength(image: Image) Error!usize {
    return encodedLengthWithWork(image, null);
}

pub fn encodedLengthWithWork(image: Image, work: ?*u64) Error!usize {
    var writer: wire.Writer = .{ .position = wire.header_length, .remaining = work };
    try writer.charge(wire.header_length);
    try writeBody(image, &writer);
    std.debug.assert(writer.position >= wire.header_length);
    return writer.position;
}

fn writeBody(image: Image, writer: *wire.Writer) Error!void {
    var context: body_record.Context = .{};
    try body_record.write(ir.Program, image.program, writer, &context);
    if (image.hints.len != 0) try binding_time.write(image.hints, writer);
}

fn write(image: Image, length: usize, writer: *wire.Writer) Error!void {
    try writer.put(magic);
    try writer.fixed(u16, 3);
    try writer.fixed(u16, 0);
    try writer.fixed(u64, length - wire.header_length);
    try writeBody(image, writer);
}

/// Full admission, sizing and overlap checks precede the first output write.
pub fn encode(allocator: std.mem.Allocator, image: Image, output: []u8) Error![]const u8 {
    var checked = try admission.analyze(allocator, image.program);
    defer checked.deinit();
    try binding_time.validate(image.program, image.hints);
    const length = try encodedLength(image);
    std.debug.assert(length >= wire.header_length);
    if (output.len < length) return error.Capacity;
    if (record.overlaps(ir.Program, image.program, output[0..length]) or
        wire.overlap(std.mem.sliceAsBytes(image.hints), output[0..length]))
        return error.InvalidBuffers;
    var writer: wire.Writer = .{ .output = output[0..length] };
    try write(image, length, &writer);
    std.debug.assert(writer.position == length);
    std.debug.assert(std.mem.eql(u8, output[0..magic.len], magic));
    return output[0..length];
}

pub fn encodeAlloc(allocator: std.mem.Allocator, image: Image) Error![]u8 {
    const output = try allocator.alloc(u8, try encodedLength(image));
    errdefer allocator.free(output);
    const encoded = try encode(allocator, image, output);
    std.debug.assert(encoded.len == output.len);
    return output;
}

/// Domain-separated identity over the admitted compact structural encoding.
pub fn identity(allocator: std.mem.Allocator, image: Image) Error![32]u8 {
    var checked = try identityWithFlow(allocator, image, null);
    defer checked.deinit();
    return checked.identity;
}

pub const VerifiedIdentity = struct {
    identity: [32]u8,
    facts: flow.Facts,

    pub fn deinit(self: *VerifiedIdentity) void {
        self.facts.deinit();
        self.* = undefined;
    }
};

pub fn identityWithFlow(
    allocator: std.mem.Allocator,
    image: Image,
    work: ?*u64,
) Error!VerifiedIdentity {
    var facts = try admission.analyzeObservedWithWork(allocator, image.program, null, null, work);
    errdefer facts.deinit();
    try binding_time.validate(image.program, image.hints);
    const length = try encodedLengthWithWork(image, work);
    std.debug.assert(length >= wire.header_length);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var writer: wire.Writer = .{ .hasher = &hash, .remaining = work };
    try writer.charge(identity_domain.len);
    hash.update(identity_domain);
    try write(image, length, &writer);
    std.debug.assert(writer.position == length);
    return .{ .identity = hash.finalResult(), .facts = facts };
}

pub const Decoded = struct {
    arena: std.heap.ArenaAllocator,
    block_catalog: []ir.Block,
    program: ir.Program,
    hints: []const binding_time.Hint,
    bytes: []const u8,
    identity: [32]u8,
    decoded_bytes: usize,

    pub fn image(self: *const Decoded) Image {
        return .{ .program = self.program, .hints = self.hints };
    }

    pub fn deinit(self: *Decoded) void {
        self.arena.child_allocator.free(self.block_catalog);
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn decode(allocator: std.mem.Allocator, input: []const u8) Error!Decoded {
    return decodeLimited(allocator, input, .{});
}

pub fn decodeLimited(
    allocator: std.mem.Allocator,
    input: []const u8,
    limits: Limits,
) Error!Decoded {
    var checked = try decodeChecked(allocator, input, limits);
    checked.analysis.deinit();
    return checked.decoded;
}

const Checked = struct {
    decoded: Decoded,
    analysis: flow.Facts,
    fn deinit(self: *Checked) void {
        self.analysis.deinit();
        self.decoded.deinit();
    }
};
fn decodeChecked(allocator: std.mem.Allocator, input: []const u8, limits: Limits) Error!Checked {
    if (input.len < wire.header_length) return error.Truncated;
    if (input.len > limits.max_decoded_bytes) return error.Capacity;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var block_catalog: []ir.Block = &.{};
    errdefer allocator.free(block_catalog);
    const owned = try arena.allocator().dupe(u8, input);
    var reader: wire.Reader = .{ .input = owned };
    if (!std.mem.eql(u8, try reader.take(8), magic)) return error.InvalidFamily;
    if (try reader.fixed(u16) != 3) return error.UnsupportedVersion;
    if (try reader.fixed(u16) != 0) return error.InvalidFlags;
    if (try reader.fixed(u64) != owned.len - wire.header_length) return error.InvalidLength;
    var context: body_record.Context = .{};
    var budget: body_record.Budget = .{ .used = owned.len, .maximum = limits.max_decoded_bytes };
    const program = try body_record.readProgram(
        &reader,
        arena.allocator(),
        allocator,
        &block_catalog,
        &budget,
        &context,
    );
    const hints: []const binding_time.Hint = if (reader.position == owned.len)
        &.{}
    else
        try binding_time.read(&reader, arena.allocator(), &budget);
    try reader.finish();
    var checked = try admission.analyze(allocator, program);
    errdefer checked.deinit();
    try binding_time.validate(program, hints);
    // Re-emission checks every omitted default and compressed spelling. The hash
    // receives those same bytes; neither path expands old live interfaces.
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(identity_domain);
    var canonical: wire.Writer = .{ .expected = owned, .hasher = &hash };
    try write(.{ .program = program, .hints = hints }, owned.len, &canonical);
    if (canonical.position != owned.len) return error.NonCanonical;
    // Paired decode invariants: canonical re-emission and admission agree on bytes and blocks.
    std.debug.assert(reader.position == owned.len and canonical.position == owned.len);
    std.debug.assert(budget.used >= owned.len and budget.used <= limits.max_decoded_bytes);
    std.debug.assert(
        checked.positions.len == program.blocks.len and
            checked.live.len == program.blocks.len,
    );
    std.debug.assert(program.roots.entry < program.functions.len);
    return .{
        .decoded = .{
            .arena = arena,
            .block_catalog = block_catalog,
            .program = program,
            .hints = hints,
            .bytes = owned,
            .identity = hash.finalResult(),
            .decoded_bytes = budget.used,
        },
        .analysis = checked,
    };
}

pub const Analysis = struct {
    allocator: std.mem.Allocator,
    facts: flow.View,
    pub fn deinit(self: *Analysis) void {
        self.facts.pool.deinit();
        self.allocator.destroy(self.facts.pool);
        self.* = undefined;
    }
};
const AdmittedStorage = struct {
    allocator: std.mem.Allocator,
    decoded: Decoded,
    analysis: flow.Facts,
    schemas: @import("admission.zig").SchemaFacts,
    uses: @import("traits.zig").Facts,
    effects: @import("effect_scope.zig").Facts,
};

/// Immutable reusable admission owner. Construction accepts bytes only, never
/// caller-supplied facts, identity, or a mutable Decoded lookalike.
pub const Admitted = opaque {
    fn storage(self: *const Admitted) *const AdmittedStorage {
        return @ptrCast(@alignCast(self));
    }
    pub fn decode(allocator: std.mem.Allocator, input: []const u8) Error!*Admitted {
        var checked = try decodeChecked(allocator, input, .{});
        errdefer checked.deinit();
        const derived = checked.analysis.arena.allocator();
        const schemas = try @import("admission.zig").schemas(
            derived,
            checked.decoded.program.schemas,
        );
        const uses = try @import("traits.zig").derive(derived, checked.decoded.program.schemas);
        const effects = try @import("effect_scope.zig").derive(derived, checked.decoded.program);
        const schema_count = checked.decoded.program.schemas.len;
        std.debug.assert(
            schemas.minimum.len == schema_count and schemas.exportable.len == schema_count,
        );
        std.debug.assert(
            uses.copy.len == schema_count and
                uses.drop.len == schema_count and
                uses.clone.len == schema_count,
        );
        const owner = try allocator.create(AdmittedStorage);
        owner.* = .{
            .allocator = allocator,
            .decoded = checked.decoded,
            .analysis = checked.analysis,
            .schemas = schemas,
            .uses = uses,
            .effects = effects,
        };
        return @ptrCast(owner);
    }
    pub fn deinit(self: *Admitted) void {
        const owner: *AdmittedStorage = @ptrCast(@alignCast(self));
        const allocator = owner.allocator;
        owner.analysis.deinit();
        owner.decoded.deinit();
        allocator.destroy(owner);
    }
    pub fn program(self: *const Admitted) ir.Program {
        return self.storage().decoded.program;
    }
    pub fn identity(self: *const Admitted) [32]u8 {
        return self.storage().decoded.identity;
    }
    pub fn image(self: *const Admitted) Image {
        return self.storage().decoded.image();
    }
    pub fn schemaFacts(self: *const Admitted) @import("admission.zig").SchemaFacts {
        return self.storage().schemas;
    }
    pub fn traits(self: *const Admitted) @import("traits.zig").Facts {
        return self.storage().uses;
    }
    pub fn effectFacts(self: *const Admitted) @import("effect_scope.zig").Facts {
        return self.storage().effects;
    }
    pub fn storageBytes(self: *const Admitted) usize {
        const owner = self.storage();
        const catalogs = owner.decoded.block_catalog.len * @sizeOf(ir.Block);
        return @sizeOf(AdmittedStorage) +
            owner.decoded.arena.queryCapacity() +
            catalogs +
            owner.analysis.arena.queryCapacity() +
            owner.analysis.pool.storageBytes();
    }
    /// Per-consumer mutable set nodes; all original maps remain shared read-only.
    /// This analysis borrows the admitted owner for its entire lifetime.
    pub fn analysis(self: *const Admitted, allocator: std.mem.Allocator) Error!Analysis {
        const original = &self.storage().analysis;
        const pool = try allocator.create(sets.Pool);
        errdefer allocator.destroy(pool);
        pool.* = sets.Pool.overlay(allocator, try original.pool.readOnly());
        return .{
            .allocator = allocator,
            .facts = .{ .pool = pool, .positions = original.positions, .live = original.live },
        };
    }
};
