const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("naming.zig");
const Context = @import("context.zig");
const Front = scylla.Front;
const Postings = @import("../linter.zig").Postings;
const Span = scylla.Span;
const StaticAllocator = scylla.StaticAllocator;
const View = scylla.View;

front: ?*const Front,
marked: []bool,
names: []Span,
postings: Postings,

const ParsedEnums = @This();
pub const parser_name = "stringToEnum";

pub fn init(gpa: std.mem.Allocator, node_count_max: u32) std.mem.Allocator.Error!ParsedEnums {
    assert(node_count_max > 0);

    const marked = try StaticAllocator.reserve(bool, gpa, node_count_max);
    errdefer StaticAllocator.release(bool, gpa, marked);

    const names = try StaticAllocator.reserve(Span, gpa, node_count_max);
    errdefer StaticAllocator.release(Span, gpa, names);

    const postings: Postings = try .init(gpa, node_count_max);

    assert(marked.len == names.len);

    return .{ .front = null, .marked = marked, .names = names, .postings = postings };
}

pub fn deinit(enums: *ParsedEnums, gpa: std.mem.Allocator) void {
    assert(enums.marked.len == enums.names.len);

    enums.postings.deinit(gpa);
    StaticAllocator.release(Span, gpa, enums.names);
    StaticAllocator.release(bool, gpa, enums.marked);
    enums.* = undefined;
}

pub fn reset(enums: *ParsedEnums) void {
    enums.front = null;

    assert(enums.marked.len > 0);
}

pub fn ensure(enums: *ParsedEnums, context: *const Context) void {
    assert(context.front.language == .zig);
    assert(context.front.node_count() <= enums.marked.len);

    if (enums.front) |held| {
        assert(held == context.front);

        return;
    }

    @memset(enums.marked[0..context.front.node_count()], false);
    enums.postings.clear();

    var parsers = context.identifiers_named(parser_name);

    for (0..context.tokens.len) |_| {
        const position = parsers.next() orelse break;

        enums.collect(context, position);
    }

    enums.postings.settle();
    enums.front = context.front;
}

fn collect(enums: *ParsedEnums, context: *const Context, position: u32) void {
    assert(enums.front == null);
    assert(position < context.tokens.len);

    const above = context.front.enclosing(.call, context.tokens[position].offset) orelse return;
    const call = above.zig.as_call() orelse return;
    if (call.name_token() != position) return;

    var arguments = call.arguments();
    const first = arguments.next() orelse return;

    switch (naming.zig_container_named(context, first)) {
        .container => |found| enums.marked[found.index()] = true,
        .foreign => {},
        .unknown => {
            if (first.kind() != .field_access) return;

            const last = first.positions_of(.identifier).last() orelse return;
            const name = context.front_token(last).span();
            const row = enums.postings.push(slot_of(context.span_text(name)));

            enums.names[row] = name;
        },
    }
}

pub fn holds(enums: *const ParsedEnums, context: *const Context, container: View) bool {
    assert(container.category() == .@"struct");
    assert(enums.front == context.front);

    if (enums.marked[container.index()]) return true;

    const name = naming.container_name_of(context, container) orelse return false;

    for (enums.postings.of(slot_of(name))) |row| {
        if (std.mem.eql(u8, context.span_text(enums.names[row]), name)) return true;
    }

    return false;
}

fn slot_of(name: []const u8) u32 {
    assert(name.len > 0);

    const slot = std.hash.Fnv1a_32.hash(name) % Postings.slot_count;

    assert(slot < Postings.slot_count);

    return slot;
}
