const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const division_intent = @import("division_intent.zig");
const Context = @import("../context.zig");
const Front = scylla.Front;
const NamePostings = @import("../../linter.zig").NamePostings;
const NameTokens = @import("../name_tokens.zig");
const Operand = division_intent.Operand;
const StaticAllocator = scylla.StaticAllocator;
const TokenRange = Context.TokenRange;
const UnwrapMode = division_intent.UnwrapMode;

declared: NamePostings,
declared_in_file: NamePostings,
field_kinds: []FieldKinds,
front: ?*const Front,
met: NamePostings,

const DivisionNames = @This();
pub const FieldKinds = std.EnumArray(UnwrapMode, ?Operand);

pub const Role = enum {
    declared,
    declared_in_file,
    met,
};

pub fn init(
    gpa: std.mem.Allocator,
    capacity: *const Front.Capacity,
) std.mem.Allocator.Error!DivisionNames {
    assert(capacity.node_count_max > 0);
    assert(capacity.token_count_max > 0);

    var declared: NamePostings = try .init(gpa, capacity.token_count_max);
    errdefer declared.deinit(gpa);

    var declared_in_file: NamePostings = try .init(gpa, capacity.token_count_max);
    errdefer declared_in_file.deinit(gpa);

    var met: NamePostings = try .init(gpa, capacity.token_count_max);
    errdefer met.deinit(gpa);

    return .{
        .declared = declared,
        .declared_in_file = declared_in_file,
        .field_kinds = try StaticAllocator.reserve(FieldKinds, gpa, capacity.node_count_max),
        .front = null,
        .met = met,
    };
}

pub fn deinit(names: *DivisionNames, gpa: std.mem.Allocator) void {
    assert(names.declared.positions.len == names.declared_in_file.positions.len);
    assert(names.declared.positions.len == names.met.positions.len);

    StaticAllocator.release(FieldKinds, gpa, names.field_kinds);
    names.met.deinit(gpa);
    names.declared_in_file.deinit(gpa);
    names.declared.deinit(gpa);
    names.* = undefined;
}

pub fn reset(names: *DivisionNames) void {
    names.front = null;

    assert(names.field_kinds.len > 0);
}

pub fn ensure(names: *DivisionNames, context: *const Context) void {
    const field_count = context.tables.fields.count();

    assert(field_count <= names.field_kinds.len);

    if (names.front) |held| {
        assert(held == context.front);

        return;
    }

    @memset(names.field_kinds[0..field_count], .initFill(null));

    names.declared.clear();
    names.declared_in_file.clear();
    names.met.clear();

    for (context.token_index.identifiers()) |index| {
        const name = context.text(context.tokens[index]);

        if (is_declared(context, index)) {
            names.declared.push(name, index);

            if (context.pairs.depth_of(index) == 0) names.declared_in_file.push(name, index);
        }

        if (is_beside_a_float(context, index)) names.met.push(name, index);
    }

    names.declared.settle();
    names.declared_in_file.settle();
    names.met.settle();
    names.front = context.front;
}

pub fn of(
    names: *const DivisionNames,
    context: *const Context,
    options: *const struct { name: []const u8, range: TokenRange, role: Role },
) NameTokens {
    assert(names.front == context.front);
    assert(options.range.end <= context.tokens.len);

    const postings = switch (options.role) {
        .declared => &names.declared,
        .declared_in_file => &names.declared_in_file,
        .met => &names.met,
    };

    return .{
        .context = context,
        .name = options.name,
        .positions = postings.of(options.name, .{
            .first = options.range.start,
            .limit = @max(options.range.start, options.range.end),
        }),
    };
}

fn is_declared(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    if (index > 0) {
        const before = tokens[index - 1];
        if (before.is_keyword(.constant)) return true;
        if (before.is_keyword(.declare)) return true;
        if (before.is_keyword(.mutable)) return true;
    }

    if (index + 1 >= tokens.len) return false;

    const after = tokens[index + 1];
    if (after.is_punctuation(.colon)) return !context.is_path_separator(after);
    if (after.is_punctuation(.comma)) return context.front.language == .odin;
    if (!after.is_punctuation(.assign)) return false;
    if (index + 2 >= tokens.len) return false;
    return std.mem.eql(u8, context.text(tokens[index + 2]), division_intent.self_type_builtin);
}

fn is_beside_a_float(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    if (index + 2 < tokens.len) {
        if (division_intent.is_float_literal(context, index + 2)) return true;
    }

    if (index < 2) return false;
    return division_intent.is_float_literal(context, index - 2);
}
