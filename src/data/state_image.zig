// Copyright (c) 2026 Boundary contributors. MIT license.
//! PST3 graph codec. Graph validity does not grant Program-relative admission.
const std = @import("std");
const s = @import("process_state.zig");
const wire = @import("wire.zig");
const record = @import("record.zig");
const order = @import("graph_order.zig");
pub const Error = order.Error;
pub const Owned = order.Owned(s.State);
pub const Borrowed = struct {
    arena: std.heap.ArenaAllocator,
    input: []const u8,
    state: s.State,

    pub fn deinit(self: *Borrowed) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
/// Native defaults follow the allocator; finite budgets are caller policy.
pub const Limits = struct { max_decoded_bytes: usize = std.math.maxInt(usize) };
pub const magic = "ABL_PST3";

/// Structural checks only. Types, scopes, custody and code positions require
/// the matching admitted Program before any executable owner may be restored.
fn shape(state: s.State, allocator: std.mem.Allocator) Error!void {
    var owners: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer owners.deinit(allocator);
    for (state.nodes) |node| {
        const is_frame = node.record == .control or node.record == .continuation;
        if (is_frame != (node.activation != null)) return error.InvalidState;
        const activation = node.activation orelse continue;
        var previous: ?u64 = null;
        var owned_count: usize = 0;
        for (activation.bindings) |binding| {
            if (previous != null and previous.? >= binding.slot) return error.NonCanonical;
            previous = binding.slot;
            if (binding.value.body == .owned) owned_count += 1;
        }
        if (owned_count != activation.owners.len) return error.InvalidState;
        owners.clearRetainingCapacity();
        for (activation.owners) |owner| {
            if ((try owners.getOrPut(
                allocator,
                owner.slot,
            )).found_existing) return error.InvalidState;
            const binding = find(activation.bindings, owner.slot) orelse return error.InvalidState;
            if (binding.value.body != .owned) return error.InvalidState;
        }
    }
}

pub fn find(bindings: []const s.Binding, slot: u64) ?s.Binding {
    var low: usize = 0;
    var high = bindings.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (bindings[middle].slot < slot) low = middle + 1 else high = middle;
    }
    return if (low < bindings.len and bindings[low].slot == slot) bindings[low] else null;
}

pub fn canonicalize(allocator: std.mem.Allocator, state: s.State) Error!Owned {
    return normalize(allocator, state, .owned);
}

fn normalize(allocator: std.mem.Allocator, state: s.State, payloads: order.Payloads) Error!Owned {
    var result = try order.canonicalizeWith(allocator, state, null, payloads);
    errdefer result.deinit();
    try shape(result.state, allocator);
    return result;
}

pub fn checkGraph(allocator: std.mem.Allocator, state: s.State) Error!void {
    try order.checkCanonical(allocator, state);
    try shape(state, allocator);
}

fn length(state: s.State) Error!usize {
    var writer: wire.Writer = .{ .position = wire.header_length };
    try record.write(s.State, state, &writer);
    return writer.position;
}
fn write(state: s.State, size: usize, writer: *wire.Writer) Error!void {
    try writer.put(magic);
    try writer.fixed(u16, 3);
    try writer.fixed(u16, 0);
    try writer.fixed(u64, size - wire.header_length);
    try record.write(s.State, state, writer);
}

pub const Destination = union(enum) {
    none,
    buffer: []u8,
    allocate: std.mem.Allocator,
    allocate_if_granted: std.mem.Allocator,
};
pub const Serialization = struct {
    /// Absent for none and for a refused allocate_if_granted request.
    /// Ownership follows the destination.
    bytes: ?[]u8,
    length: usize,
};

/// One canonical PST3 emission, optionally materialized and/or hashed. The
/// codec adds no hash domain. Normalization owns inputs before a caller buffer
/// may overlap them; allocated output is fresh memory. Capacity/allocation
/// failures precede emission to either sink. A refused allocate_if_granted
/// request leaves that one emission digest-only.
pub fn serialize(
    allocator: std.mem.Allocator,
    state: s.State,
    destination: Destination,
    hasher: ?*std.crypto.hash.sha2.Sha256,
) Error!Serialization {
    var normalized = try normalize(allocator, state, switch (destination) {
        .buffer => .owned,
        .none, .allocate, .allocate_if_granted => .borrowed,
    });
    defer normalized.deinit();
    const size = try length(normalized.state);
    const output: ?[]u8 = switch (destination) {
        .none => null,
        .buffer => |buffer| if (buffer.len >= size) buffer[0..size] else return error.Capacity,
        .allocate => |output_allocator| try output_allocator.alloc(u8, size),
        .allocate_if_granted => |output_allocator| output_allocator.alloc(u8, size) catch |err|
            switch (err) {
                error.OutOfMemory => null,
            },
    };
    errdefer switch (destination) {
        .allocate, .allocate_if_granted => |output_allocator| if (output) |bytes|
            output_allocator.free(bytes),
        .none, .buffer => {},
    };
    var writer: wire.Writer = .{ .output = output, .hasher = hasher };
    try write(normalized.state, size, &writer);
    std.debug.assert(writer.position == size);
    return .{ .bytes = output, .length = size };
}

pub fn encode(allocator: std.mem.Allocator, state: s.State, output: []u8) Error![]const u8 {
    return (try serialize(allocator, state, .{ .buffer = output }, null)).bytes.?;
}

pub fn emit(allocator: std.mem.Allocator, state: s.State) Error![]u8 {
    return emitWith(allocator, state, allocator);
}

pub fn emitWith(
    allocator: std.mem.Allocator,
    state: s.State,
    output_allocator: std.mem.Allocator,
) Error![]u8 {
    return (try serialize(allocator, state, .{ .allocate = output_allocator }, null)).bytes.?;
}

pub fn decodeGraph(allocator: std.mem.Allocator, input: []const u8) Error!Owned {
    return decodeGraphLimited(allocator, input, .{});
}

pub fn decodeGraphLimited(
    allocator: std.mem.Allocator,
    input: []const u8,
    limits: Limits,
) Error!Owned {
    if (input.len < wire.header_length) return error.Truncated;
    if (input.len > limits.max_decoded_bytes) return error.Capacity;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const owned = try arena.allocator().dupe(u8, input);
    const state = try readGraph(allocator, arena.allocator(), owned, limits);
    return .{ .arena = arena, .state = state };
}

pub fn decodeGraphBorrowed(
    allocator: std.mem.Allocator,
    input: []const u8,
    limits: Limits,
) Error!Borrowed {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const state = try readGraph(allocator, arena.allocator(), input, limits);
    return .{ .arena = arena, .input = input, .state = state };
}

fn readGraph(
    scratch: std.mem.Allocator,
    storage: std.mem.Allocator,
    input: []const u8,
    limits: Limits,
) Error!s.State {
    if (input.len < wire.header_length) return error.Truncated;
    if (input.len > limits.max_decoded_bytes) return error.Capacity;
    var reader: wire.Reader = .{ .input = input };
    if (!std.mem.eql(u8, try reader.take(8), magic)) return error.InvalidFamily;
    if (try reader.fixed(u16) != 3) return error.UnsupportedVersion;
    if (try reader.fixed(u16) != 0) return error.InvalidFlags;
    if (try reader.fixed(u64) != input.len - wire.header_length) return error.InvalidLength;
    var remaining = limits.max_decoded_bytes - input.len;
    const state = try record.readBounded(s.State, &reader, storage, &remaining);
    try reader.finish();
    try order.checkCanonical(scratch, state);
    try shape(state, scratch);
    var comparison: wire.Writer = .{ .expected = input };
    try write(state, input.len, &comparison);
    if (comparison.position != input.len) return error.NonCanonical;
    return state;
}
