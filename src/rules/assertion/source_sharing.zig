const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const effects = @import("effects.zig");
const source_declarations = @import("source_declarations.zig");
const source_results = @import("source_results.zig");
const source_values = @import("source_values.zig");
const Binding = scylla.Front.Bindings.Binding;
const Body = effects.Body;
const Context = @import("../context.zig");
const Named = source_declarations.Named;
const scan = scylla.scan;
const View = scylla.View;

pub const Inner = struct {
    is_deep: bool,
    member: View,
    reach: Reach,
};

pub const Reach = enum { field, index, method };
pub const Sharing = enum { copies, shares, unknown };

const Inferred = union(enum) {
    aliased: u32,
    settled: Typed,
};

const Path = struct {
    count: u32,
    steps: [path_count_max]Step,

    const none: Path = .{ .count = 0, .steps = @splat(.element) };

    fn is_full(path: *const Path) bool {
        assert(path.count <= path_count_max);
        assert(path.steps.len == path_count_max);

        return path.count == path_count_max;
    }

    fn push(path: *Path, step: Step) void {
        assert(!path.is_full());

        path.steps[path.count] = step;
        path.count += 1;

        assert(path.count > 0);
    }
};

const Spelled = struct {
    start: u32,
    unknown: Sharing,
};

const Step = union(enum) {
    element,
    field: View,
};

const Typed = union(enum) {
    settled: Sharing,
    spelled: Spelled,
};

const alias_count_max: u32 = 8;
const field_count_max: u32 = 64;

const copied_types = [_][]const u8{
    "bit_field",
    "bit_set",
    "bool",
    "byte",
    "complex128",
    "complex64",
    "cstring",
    "enum",
    "f32",
    "f64",
    "float32",
    "float64",
    "i16",
    "i32",
    "i64",
    "i8",
    "int",
    "int16",
    "int32",
    "int64",
    "int8",
    "matrix",
    "rune",
    "string",
    "struct",
    "u16",
    "u32",
    "u64",
    "u8",
    "uint",
    "uint16",
    "uint32",
    "uint64",
    "uint8",
    "uintptr",
    "union",
};

const open_lengths = [_][]const u8{ "]", "^", "dynamic" };
const path_count_max: u32 = 4;
const pointer_marks = [_][]const u8{ "*", "^" };

const shared_types = [_][]const u8{
    "*",
    "^",
    "any",
    "chan",
    "error",
    "func",
    "interface",
    "map",
    "proc",
    "rawptr",
};

const type_position_max: u32 = 64;
const wrapping_words = [_][]const u8{ "(", "distinct" };

pub fn copies_its_fields(body: *const Body, name: View) bool {
    const context = body.context;

    assert(name.index() < context.front.node_count());
    assert(source_values.value_of(context, name) == .name);

    const offset = name.span().offset;
    const found = context.reference_at(offset) orelse return false;

    return switch (context.front.bindings().reference_at(found).resolution) {
        .bound => |binding| copies: {
            const named: Named = .{ .binding = binding, .offset = offset };

            break :copies sharing_of(body, &named, .field) == .copies;
        },
        else => false,
    };
}

pub fn field_sharing(body: *const Body, named: *const Named, inner: *const Inner) Sharing {
    const context = body.context;

    assert(inner.member.index() < context.front.node_count());
    assert(named.binding < context.front.bindings().count());

    const spelled = switch (type_of(body, named, .field)) {
        .settled => return .unknown,
        .spelled => |spelled| spelled,
    };

    const is_an_element = switch (source_values.value_of(context, inner.member)) {
        .member => |member| member.indexed,
        else => false,
    };

    const step: Step = if (is_an_element) .element else .{ .field = inner.member };
    const start = step_type_start(context, spelled.start, step) orelse return .unknown;
    const unknown: Sharing = if (inner.reach == .index) .shares else .unknown;

    return spelled_sharing(context, .{ .start = start, .unknown = unknown });
}

pub fn is_by_reference(context: *const Context, binding: *const Binding) bool {
    assert(binding.name.end() <= context.source.len);

    if (context.front.language != .odin) return false;

    const name = context.lexer_index_from(binding.name.offset);
    if (name == 0) return false;
    return std.mem.eql(u8, context.text(context.tokens[name - 1]), "&");
}

pub fn pointee_sharing(context: *const Context, pointer: View, reach: Reach) Sharing {
    assert(pointer.index() < context.front.node_count());
    assert(context.front.language == .go or context.front.language == .odin);

    return switch (pointee_type(context, pointer, reach)) {
        .settled => .unknown,
        .spelled => |spelled| spelled_sharing(context, spelled),
    };
}

pub fn sharing_of(body: *const Body, named: *const Named, reach: Reach) Sharing {
    const context = body.context;

    assert(context.front.language == .go or context.front.language == .odin);
    assert(named.binding < context.front.bindings().count());

    return switch (type_of(body, named, reach)) {
        .settled => |sharing| sharing,
        .spelled => |spelled| spelled_sharing(context, spelled),
    };
}

fn child_last(view: View) ?View {
    assert(view.index() < view.node_count());

    const last = view.children().last() orelse return null;

    assert(last.index() > view.index());

    return last;
}

fn declaration_named(context: *const Context, name: u32) ?View {
    const bindings = context.front.bindings();

    assert(name < context.tokens.len);
    assert(context.tokens[name].kind == .identifier);

    const found = context.reference_at(context.tokens[name].offset) orelse return null;

    const binding = switch (bindings.reference_at(found).resolution) {
        .bound => |index| bindings.at(index),
        else => return null,
    };

    if (binding.node >= context.front.node_count()) return null;

    const holder = context.view(binding.node).parent() orelse return null;

    const declares = switch (holder) {
        .go => |held| held.kind() == .type_spec,
        .odin => |held| switch (held.kind()) {
            .const_declaration, .const_type_declaration, .struct_declaration => true,
            else => false,
        },
        .javascript, .python, .rust, .zig => false,
    };

    return if (declares) holder else null;
}

fn element_start(context: *const Context, start: u32) ?u32 {
    const tokens = context.tokens;

    assert(start < tokens.len);

    const text = context.text(tokens[start]);
    const open = if (std.mem.eql(u8, text, "map")) start + 1 else start;
    if (open >= tokens.len) return null;
    if (!tokens[open].is_punctuation(.bracket_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;

    assert(close > open);

    return if (close + 1 < tokens.len) close + 1 else null;
}

fn field_type_start(context: *const Context, declaration: View, name: []const u8) ?u32 {
    assert(name.len > 0);
    assert(declaration.index() < context.front.node_count());

    const holder = struct_fields(declaration) orelse return null;
    var fields = holder.children();

    for (0..field_count_max) |_| {
        const field = fields.next() orelse return null;
        const typed = child_last(field) orelse continue;
        var names = field.children();

        for (0..field_count_max) |_| {
            const named = names.next() orelse break;
            if (named.index() == typed.index()) break;
            if (std.mem.eql(u8, named.text(context.source), name)) return typed.token_start();
        }
    }

    return null;
}

fn member_name(context: *const Context, member: View) ?[]const u8 {
    assert(member.index() < context.front.node_count());

    const name = child_last(member) orelse return null;
    const text = name.text(context.source);

    return if (text.len == 0) null else text;
}

fn pointee_type(context: *const Context, pointer: View, reach: Reach) Typed {
    const unknown: Sharing = if (reach == .index) .shares else .copies;

    assert(pointer.index() < context.front.node_count());

    if (source_values.value_of(context, pointer) != .name) return .{ .settled = unknown };

    const found = context.reference_at(pointer.span().offset) orelse return .{ .settled = unknown };

    const binding = switch (context.front.bindings().reference_at(found).resolution) {
        .bound => |index| context.front.bindings().at(index),
        else => return .{ .settled = unknown },
    };

    const start = type_start_of(context, &binding) orelse return .{ .settled = unknown };
    const marks_a_pointer = scan.word_in(&pointer_marks, context.text(context.tokens[start]));

    if (!marks_a_pointer) return .{ .settled = unknown };
    if (start + 1 == context.tokens.len) return .{ .settled = unknown };
    return .{ .spelled = .{ .start = start + 1, .unknown = unknown } };
}

fn spelled_sharing(context: *const Context, spelled: Spelled) Sharing {
    const tokens = context.tokens;

    assert(spelled.start < tokens.len);

    var index = spelled.start;

    for (0..alias_count_max) |_| {
        const text = context.text(tokens[index]);

        if (tokens[index].is_punctuation(.bracket_open)) {
            if (index + 1 >= tokens.len) return .unknown;

            const length = context.text(tokens[index + 1]);

            return if (scan.word_in(&open_lengths, length)) .shares else .copies;
        }

        if (scan.word_in(&shared_types, text)) return .shares;
        if (scan.word_in(&copied_types, text)) return .copies;

        if (scan.word_in(&wrapping_words, text)) {
            index += 1;

            if (index >= tokens.len) return .unknown;

            continue;
        }

        if (tokens[index].kind != .identifier) return .unknown;

        index = type_named(context, index) orelse return spelled.unknown;
    }

    return .unknown;
}

fn step_type_start(context: *const Context, start: u32, step: Step) ?u32 {
    const tokens = context.tokens;

    assert(start < tokens.len);

    const points = scan.word_in(&pointer_marks, context.text(tokens[start]));
    const held = if (points) start + 1 else start;
    if (held >= tokens.len) return null;

    const field = switch (step) {
        .element => return element_start(context, held),
        .field => |field| field,
    };

    if (tokens[held].kind != .identifier) return null;

    const declared = declaration_named(context, held) orelse return null;
    const name = member_name(context, field) orelse return null;

    return field_type_start(context, declared, name);
}

fn struct_fields(declaration: View) ?View {
    assert(declaration.index() < declaration.node_count());

    if (declaration != .go) return declaration;

    const spelled = child_last(declaration) orelse return null;
    if (spelled.go.kind() != .struct_type) return null;
    return spelled.child_first();
}

fn struct_word_in(context: *const Context, holder: View) ?u32 {
    assert(context.front.language == .odin);
    assert(holder.token_end() <= context.tokens.len);

    for (holder.token_start()..holder.token_end()) |position| {
        const index: u32 = @intCast(position);
        if (std.mem.eql(u8, context.text(context.tokens[index]), "struct")) return index;
    }

    return null;
}

fn type_converted(value: View) ?View {
    assert(value.index() < value.node_count());

    return switch (value) {
        .go => |held| if (held.kind() == .type_assert_expr) child_last(value) else null,
        .odin => |held| if (held.kind() == .cast_expression) value.child_first() else null,
        .javascript, .python, .rust, .zig => null,
    };
}

fn type_named(context: *const Context, name: u32) ?u32 {
    assert(name < context.tokens.len);

    const holder = declaration_named(context, name) orelse return null;
    const is_a_struct = holder == .odin and holder.odin.kind() == .struct_declaration;
    if (is_a_struct) return struct_word_in(context, holder);

    const spelled = child_last(holder) orelse return null;
    const named = holder.child_first() orelse return null;

    return if (spelled.index() == named.index()) null else spelled.token_start();
}

fn type_of(body: *const Body, named: *const Named, reach: Reach) Typed {
    const context = body.context;
    const bindings = context.front.bindings();

    assert(named.binding < bindings.count());
    assert(named.offset <= context.source.len);

    var current = named.binding;
    var path: Path = .none;
    const unknown = unknown_type_sharing(&bindings.at(current), reach);

    for (0..alias_count_max) |_| {
        const binding = bindings.at(current);

        if (type_start_of(context, &binding)) |start| return type_within(
            context,
            .{ .spelled = .{ .start = start, .unknown = unknown_type_sharing(&binding, reach) } },
            &path,
            unknown,
        );

        const value = switch (source_declarations.declared_by(body, &binding)) {
            .each => |iterable| element: {
                if (is_by_reference(context, &binding)) return .{ .settled = .shares };
                if (path.is_full()) return .{ .settled = .unknown };

                path.push(.element);

                break :element iterable;
            },
            .fresh => return type_within(context, .{ .settled = .copies }, &path, unknown),
            .value => |value| value,
            else => return .{ .settled = .unknown },
        };

        current = switch (value_type(context, value, reach, &path)) {
            .aliased => |alias| alias,
            .settled => |typed| return type_within(context, typed, &path, unknown),
        };
    }

    return .{ .settled = .unknown };
}

fn type_start_of(context: *const Context, binding: *const Binding) ?u32 {
    assert(binding.name.end() <= context.source.len);

    if (binding.node >= context.front.node_count()) return null;

    const named = context.view(binding.node);
    const holder = named.parent() orelse return null;

    const lists_a_type = switch (holder) {
        .go => |held| switch (held.kind()) {
            .field, .value_spec => true,
            else => false,
        },
        .odin => |held| switch (held.kind()) {
            .default_parameter, .named_type, .parameter, .var_declaration => true,
            else => false,
        },
        .javascript, .python, .rust, .zig => false,
    };

    if (!lists_a_type) return null;

    var children = holder.children();

    for (0..type_position_max) |_| {
        const child = children.next() orelse return null;
        if (child.index() <= named.index()) continue;

        const before = context.significant_before(child.token_start()) orelse return null;
        const text = context.text(context.tokens[before]);
        if (std.mem.eql(u8, text, ",")) continue;
        if (std.mem.eql(u8, text, "=")) return null;
        return child.token_start();
    }

    return null;
}

fn type_within(context: *const Context, typed: Typed, path: *const Path, unknown: Sharing) Typed {
    assert(path.count <= path_count_max);
    assert(context.front.language == .go or context.front.language == .odin);
    assert(typed == .settled or typed.spelled.start < context.tokens.len);

    if (path.count == 0) return typed;

    var start = switch (typed) {
        .settled => return .{ .settled = .unknown },
        .spelled => |spelled| spelled.start,
    };

    for (0..path.count) |distance| {
        const step = path.steps[path.count - 1 - distance];

        start = step_type_start(context, start, step) orelse return .{ .settled = .unknown };
    }

    return .{ .spelled = .{ .start = start, .unknown = unknown } };
}

fn unknown_type_sharing(binding: *const Binding, reach: Reach) Sharing {
    assert(binding.name.length > 0);

    return switch (reach) {
        .field => .copies,
        .index => .shares,
        .method => if (binding.class == .parameter) .shares else .copies,
    };
}

fn value_type(context: *const Context, value: View, reach: Reach, path: *Path) Inferred {
    assert(value.index() < context.front.node_count());
    assert(path.count <= path_count_max);

    var current = value;

    for (0..alias_count_max) |_| {
        if (type_converted(current)) |spelled| return .{ .settled = .{ .spelled = .{
            .start = spelled.token_start(),
            .unknown = .unknown,
        } } };

        current = switch (source_values.value_of(context, current)) {
            .choice => |choice| choice.first,
            .member => |member| base: {
                if (path.is_full()) break;

                path.push(if (member.indexed) .element else .{ .field = current });

                break :base member.base;
            },
            .same => |inner| inner,
            else => return value_type_plain(context, current, reach),
        };
    }

    return .{ .settled = .{ .settled = .unknown } };
}

fn value_type_plain(context: *const Context, value: View, reach: Reach) Inferred {
    assert(value.index() < context.front.node_count());

    const settled: Sharing = switch (source_values.value_of(context, value)) {
        .address, .part => .shares,
        .call => |call| if (source_results.allocates(context, &call)) .shares else .unknown,
        .choice, .copied, .listed, .member, .receiver, .same, .unknown => .unknown,
        .fresh => return .{ .settled = .{ .spelled = .{
            .start = value.token_start(),
            .unknown = .copies,
        } } },
        .name => aliased: {
            const found = context.reference_at(value.span().offset) orelse break :aliased .unknown;

            switch (context.front.bindings().reference_at(found).resolution) {
                .bound => |binding| return .{ .aliased = binding },
                else => break :aliased .unknown,
            }
        },
        .pointee => |base| return .{ .settled = pointee_type(context, base, reach) },
    };

    return .{ .settled = .{ .settled = settled } };
}
