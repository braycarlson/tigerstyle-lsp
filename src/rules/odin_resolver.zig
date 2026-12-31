const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("context.zig");
const OdinView = scylla.odin.View;
const Span = scylla.Span;

context: *const Context,
usings: Usings = .{},

const OdinResolver = @This();

pub const Atom = union(enum) {
    array: ?u32,
    basic: Basic,
    declared: u32,
    dynamic_array,
    form: u32,
    layout: Layout,
    map,
    multi_pointer,
    pointer,
    procedure,
    slice,
    specialized,
    spelled: Span,
    unknown,
};

pub const Basic = struct {
    family: Family,
    name: []const u8,

    const boolean: Basic = .{ .family = .boolean, .name = "bool" };
    const byte: Basic = .{ .family = .integer, .name = "u8" };
    const float: Basic = .{ .family = .float, .name = "f64" };
    const integer: Basic = .{ .family = .integer, .name = "int" };
    const rune: Basic = .{ .family = .rune, .name = "rune" };
    const string: Basic = .{ .family = .string, .name = "string" };
};

pub const Bound = union(enum) { none, one: u32, several };

pub const Family = enum {
    any,
    boolean,
    complex,
    float,
    integer,
    raw_pointer,
    rune,
    string,
    typeid,
};

pub const Field = struct { is_behind_a_pointer: bool, typed: OdinView };
pub const Layout = enum { fixed_capacity, simd, soa, soa_dynamic, soa_slice };

pub const Operand = union(enum) {
    typed: Type,
    unknown,
    untyped: Untyped,
};

pub const Relation = enum { different, same, unsure };

pub const Type = struct {
    atoms: [atom_count_max]Atom,
    count: u32,

    const empty: Type = .{ .atoms = undefined, .count = 0 };

    pub fn append(held: *Type, atom: *const Atom) void {
        assert(held.count <= atom_count_max);

        if (held.count == atom_count_max) {
            held.atoms[atom_count_max - 1] = .unknown;

            return;
        }

        held.atoms[held.count] = atom.*;
        held.count += 1;
    }

    pub fn element(held: *const Type) Type {
        assert(held.count > 1);
        assert(held.count <= atom_count_max);

        return held.from(1);
    }

    pub fn head(held: *const Type) Atom {
        assert(held.count > 0);

        return held.atoms[0];
    }

    pub fn is_open(held: *const Type) bool {
        assert(held.count > 0);
        assert(held.count <= atom_count_max);

        for (held.atoms[0..held.count]) |atom| {
            if (atom == .layout) return true;
        }

        return held.atoms[held.count - 1] == .unknown;
    }

    pub fn of(atom: *const Atom) Type {
        var held: Type = .empty;

        held.append(atom);

        assert(held.count == 1);

        return held;
    }

    fn from(held: *const Type, start: u32) Type {
        assert(start < held.count);

        var rest: Type = .empty;

        for (held.atoms[start..held.count]) |atom| rest.append(&atom);

        assert(rest.count == held.count - start);

        return rest;
    }

    fn under(held: *const Type, atom: *const Atom) Type {
        assert(atom.* != .unknown);
        assert(held.count > 0);

        var wrapped: Type = .of(atom);

        for (held.atoms[0..held.count]) |inner| wrapped.append(&inner);

        assert(wrapped.count > 1);

        return wrapped;
    }

    fn value_of_map(held: *const Type) ?Type {
        assert(held.head() == .map);

        var remaining: u32 = 1;

        for (held.atoms[1..held.count], 1..) |atom, index| {
            if (remaining == 0) return held.from(@intCast(index));

            switch (atom) {
                .array,
                .dynamic_array,
                .layout,
                .multi_pointer,
                .pointer,
                .slice,
                .specialized,
                => {},
                .basic, .declared, .form, .procedure, .spelled => remaining -= 1,
                .map => remaining += 1,
                .unknown => return null,
            }
        }

        return null;
    }
};

pub const Untyped = struct {
    family: enum { boolean, float, integer, length, nil, rune, string },
    is_constant: bool,
    value: ?i128 = null,
};

pub const Usings = struct {
    count: u32 = 0,
    functions: [using_count_max]u32 = undefined,

    fn add(usings: *Usings, function: u32) void {
        assert(usings.count <= using_count_max + 1);
        assert(function < std.math.maxInt(u32));

        if (usings.count > using_count_max) return;
        if (usings.count < using_count_max) usings.functions[usings.count] = function;

        usings.count += 1;
    }

    fn cover(usings: *const Usings, function: u32) bool {
        assert(usings.count <= using_count_max + 1);
        assert(function < std.math.maxInt(u32));

        if (usings.count > using_count_max) return true;

        return std.mem.findScalar(u32, usings.functions[0..usings.count], function) != null;
    }

    fn of(context: *const Context) Usings {
        assert(context.front.language == .odin);

        const root = context.view(0).odin;
        var usings: Usings = .{};

        for (root.raw, root.tokens) |kind, token| {
            if (kind != .using_keyword) continue;

            const function = context.function_at(token.offset) orelse continue;

            usings.add(function.index());
        }

        return usings;
    }
};

pub const Value = struct { ordinal: ?u32, view: OdinView };
const Embedded = struct { is_behind_a_pointer: bool, structure: OdinView };
const Fold = enum { arithmetic, choice, extreme };

const Machine = struct {
    is_full: bool,
    task_count: u32,
    tasks: [task_count_max]Task,
    value_count: u32,
    values: [value_count_max]Operand,

    const empty: Machine = .{
        .is_full = false,
        .task_count = 0,
        .tasks = undefined,
        .value_count = 0,
        .values = undefined,
    };

    fn keep(machine: *Machine, operand: *const Operand) void {
        assert(machine.value_count <= value_count_max);

        if (machine.value_count == value_count_max) {
            machine.is_full = true;

            return;
        }

        machine.values[machine.value_count] = operand.*;
        machine.value_count += 1;
    }

    fn push(machine: *Machine, task: Task) void {
        assert(machine.task_count <= task_count_max);

        if (machine.task_count == task_count_max) {
            machine.is_full = true;

            return;
        }

        machine.tasks[machine.task_count] = task;
        machine.task_count += 1;
    }

    fn take(machine: *Machine) Operand {
        assert(machine.value_count > 0);

        machine.value_count -= 1;

        return machine.values[machine.value_count];
    }

    fn task_next(machine: *Machine) ?Task {
        assert(machine.task_count <= task_count_max);

        if (machine.is_full) return null;
        if (machine.task_count == 0) return null;

        machine.task_count -= 1;

        return machine.tasks[machine.task_count];
    }
};

const Reading = union(enum) {
    both: struct { fold: Fold = .arithmetic, views: [2]OdinView },
    of: struct { task: Task, view: OdinView },
    operand: Operand,

    const boolean: Reading = .{ .operand = .{ .untyped = .{
        .family = .boolean,
        .is_constant = false,
    } } };

    const unknown: Reading = .{ .operand = .unknown };

    fn constant(family: @FieldType(Untyped, "family")) Reading {
        return .{ .operand = .{ .untyped = .{
            .family = family,
            .is_constant = true,
            .value = null,
        } } };
    }

    fn constant_integer(value: i128) Reading {
        return .{ .operand = .{ .untyped = .{
            .family = .integer,
            .is_constant = true,
            .value = value,
        } } };
    }

    fn type_of(held: *const Type) Reading {
        assert(held.count > 0);

        return if (held.head() == .unknown) .unknown else .{ .operand = .{ .typed = held.* } };
    }
};

const Results = struct {
    count: u32,
    wanted: ?OdinView,

    const nothing: Results = .{ .count = 0, .wanted = null };
};

const Shape = enum { bit_field, bit_set, enumeration, matrix, structure, variant };

const Step = union(enum) {
    atom: Atom,
    holder: struct { atom: Atom, element: OdinView },
    instance: OdinView,
    map: struct { key: OdinView, value: OdinView },
    open: Atom,
    other: OdinView,

    const unknown: Step = .{ .atom = .unknown };
};

const Task = union(enum) {
    address,
    default,
    dereference,
    field: Span,
    fold: Fold,
    index,
    invert,
    iterate: u32,
    length,
    logical_not,
    magnitude,
    negate,
    read: OdinView,
    same,
    shift,
    slice,
};

const alias_count_max: u32 = 8;
const atom_count_max: u32 = 12;
const boolean_names = [_][]const u8{ "b16", "b32", "b64", "b8", "bool" };
const byte_name = "byte";
const choice_names = [_][]const u8{ "max", "min" };
const complex_names = [_][]const u8{
    "complex128",
    "complex32",
    "complex64",
    "quaternion128",
    "quaternion256",
    "quaternion64",
};

const declared_count_max: u32 = 64;
const embed_count_max: u32 = 8;
const field_count_max: u32 = 64;
const float_names = [_][]const u8{
    "f16",
    "f16be",
    "f16le",
    "f32",
    "f32be",
    "f32le",
    "f64",
    "f64be",
    "f64le",
};

const hexadecimal_float_prefix = "0h";
const hexadecimal_prefix = "0x";
const integer_names = [_][]const u8{
    "i128",
    "i128be",
    "i128le",
    "i16",
    "i16be",
    "i16le",
    "i32",
    "i32be",
    "i32le",
    "i64",
    "i64be",
    "i64le",
    "i8",
    "int",
    "u128",
    "u128be",
    "u128le",
    "u16",
    "u16be",
    "u16le",
    "u32",
    "u32be",
    "u32le",
    "u64",
    "u64be",
    "u64le",
    "u8",
    "uint",
    "uintptr",
};

const pending_count_max: u32 = 16;
const relation_step_max: u32 = 2 * atom_count_max;
const scope_step_max: u32 = 33;
const simd_tag = "#simd";
const size_names = [_][]const u8{ "align_of", "size_of" };
const soa_tag = "#soa";
const step_count_max: u32 = 64;
const string_names = [_][]const u8{ "cstring", "cstring16", "string", "string16" };
const subtype_tag = "#subtype";
const swizzle_characters = "abgrwxyz";
const swizzle_length_max: u32 = 4;
const task_count_max: u32 = 32;
const task_step_max: u32 = 128;
const using_count_max: u32 = 64;
const value_count_max: u32 = 16;

pub fn base_of(types: *const OdinResolver, held: *const Type) Type {
    assert(held.count > 0);

    var current = held.*;

    for (0..alias_count_max) |_| {
        const binding = switch (current.head()) {
            .declared => |declared| declared,
            .specialized => {
                current = current.element();

                continue;
            },
            else => return current,
        };

        const holder = types.holder_of(binding) orelse return .of(&.unknown);

        const value = switch (holder.kind()) {
            .const_declaration, .const_type_declaration => types.value_of(holder, binding),
            else => return current,
        };

        const distinct = value orelse return .of(&.unknown);
        if (distinct.view.kind() != .distinct_type) return current;

        const inner = distinct.view.child_first() orelse return .of(&.unknown);

        current = types.type_spelled(inner);
    }

    return .of(&.unknown);
}

pub fn basic_named(name: []const u8) ?Basic {
    assert(name.len > 0);

    if (std.mem.eql(u8, name, byte_name)) return .byte;
    if (std.mem.eql(u8, name, "any")) return .{ .family = .any, .name = name };
    if (std.mem.eql(u8, name, "rawptr")) return .{ .family = .raw_pointer, .name = name };
    if (std.mem.eql(u8, name, "rune")) return .rune;
    if (std.mem.eql(u8, name, "typeid")) return .{ .family = .typeid, .name = name };
    if (scan.word_in(&boolean_names, name)) return .{ .family = .boolean, .name = name };
    if (scan.word_in(&complex_names, name)) return .{ .family = .complex, .name = name };
    if (scan.word_in(&float_names, name)) return .{ .family = .float, .name = name };
    if (scan.word_in(&integer_names, name)) return .{ .family = .integer, .name = name };
    if (scan.word_in(&string_names, name)) return .{ .family = .string, .name = name };
    return null;
}

pub fn bound_at(types: *const OdinResolver, name: OdinView) Bound {
    assert(name.kind() == .identifier_node);

    if (types.is_under_using(name)) return .several;

    const source = types.context.source;
    const bindings = types.context.front.bindings();
    const reference = bindings.reference_bound_named(name.span()) orelse return .none;
    const binding = bindings.reference_at(reference).resolution.bound;
    const scope = bindings.at(binding).scope;
    const text = name.text(source);

    const newest = bindings.binding_newest(scope, &.{ .name = text, .source = source }) orelse {
        return .several;
    };

    const older = bindings.binding_older(newest, &.{ .name = text, .source = source });

    return if (older == null) .{ .one = binding } else .several;
}

pub fn declaration_of(types: *const OdinResolver, base: *const Type) ?OdinView {
    assert(base.count > 0);

    return switch (base.head()) {
        .declared => |binding| types.holder_of(binding),
        .form => |form| types.context.view(form).odin,
        else => null,
    };
}

pub fn field_selected(types: *const OdinResolver, held: *const Type, name: Span) ?Field {
    assert(held.count > 0);
    assert(name.length > 0);

    const base = types.reached(held);
    const structure = types.structure_of(&base) orelse return null;

    return types.field_in(structure, types.context.span_text(name));
}

pub fn holder_of(types: *const OdinResolver, binding: u32) ?OdinView {
    const front = types.context.front;

    assert(front.language == .odin);
    assert(binding < front.bindings().count());

    const node = front.bindings().at(binding).node;
    if (node >= front.node_count()) return null;

    const holder = types.context.view(node).declaring_of().odin;

    return switch (holder.kind()) {
        .unary_expression => holder.parent(),
        else => holder,
    };
}

pub fn init(context: *const Context) OdinResolver {
    assert(context.front.language == .odin);

    const indexes = context.indexes orelse return .{
        .context = context,
        .usings = .of(context),
    };

    if (indexes.odin_usings == null) indexes.odin_usings = .of(context);
    return .{ .context = context, .usings = indexes.odin_usings.? };
}

pub fn may_be_embedded(types: *const OdinResolver, target: *const Type) bool {
    assert(target.count > 0);

    const owner = types.reached(target);

    return switch (owner.head()) {
        .array, .layout, .spelled, .unknown => true,
        .declared, .form => {
            const holder = types.declaration_of(&owner) orelse return true;

            return switch (holder.kind()) {
                .bit_field_declaration, .bit_field_type => true,
                .struct_declaration, .struct_type => true,
                else => false,
            };
        },
        else => false,
    };
}

pub fn may_embed(types: *const OdinResolver, held: *const Type) bool {
    assert(held.count > 0);

    const base = types.reached(held);

    switch (base.head()) {
        .spelled, .unknown => return true,
        else => {},
    }

    const structure = types.structure_of(&base) orelse return false;
    var fields = structure.children();

    for (0..field_count_max) |_| {
        const field = fields.next() orelse return false;
        if (is_embedded(types.context, field)) return true;
    }

    return true;
}

pub fn name_at(types: *const OdinResolver, token: u32) ?OdinView {
    const context = types.context;

    assert(token < context.tokens.len);
    assert(context.tokens[token].kind == .identifier);

    const offset = context.tokens[token].offset;
    const node = context.node_from(offset);
    if (node == context.front.node_count()) return null;

    var current = context.view(node).odin;

    for (0..step_count_max) |_| {
        if (current.span().offset != offset) return null;
        if (current.kind() == .identifier_node) return current;

        current = current.child_first() orelse return null;
    }

    return null;
}

pub fn operand_of(types: *const OdinResolver, root: OdinView) Operand {
    assert(types.context.front.language == .odin);
    assert(root.index() < root.tree.count());

    var machine: Machine = .empty;

    machine.push(.{ .read = root });

    for (0..task_step_max) |_| {
        const task = machine.task_next() orelse break;

        switch (task) {
            .fold => |fold| {
                const second = machine.take();
                const first = machine.take();

                machine.keep(&types.folded(fold, &.{ first, second }));
            },
            .read => |view| types.read(view, &machine),
            else => {
                const operand = machine.take();

                machine.keep(&types.applied(task, &operand));
            },
        }
    }

    if (machine.is_full) return .unknown;
    if (machine.task_count > 0) return .unknown;

    assert(machine.value_count == 1);

    return machine.take();
}

pub fn procedure_spelled(types: *const OdinResolver, typed: OdinView) ?OdinView {
    assert(types.context.front.language == .odin);
    assert(typed.index() < typed.tree.count());

    var current = typed;

    for (0..step_count_max) |_| {
        switch (types.step_of(current)) {
            .atom => return if (current.kind() == .procedure_type) current else null,
            .holder, .instance, .map, .open => return null,
            .other => |other| current = other,
        }
    }

    return null;
}

pub fn relation(
    types: *const OdinResolver,
    pair: struct { left: *const Type, right: *const Type },
) Relation {
    assert(pair.left.count > 0);
    assert(pair.right.count > 0);

    var first = pair.left.*;
    var index: u32 = 0;
    var is_sure = true;
    var second = pair.right.*;

    for (0..relation_step_max) |_| {
        if (index == @min(first.count, second.count)) break;

        const atom = first.atoms[index];
        const other = second.atoms[index];
        const is_specialized = atom == .specialized or other == .specialized;

        if (is_specialized) {
            first = types.base_of(&first.from(index));
            is_sure = false;
            second = types.base_of(&second.from(index));
            index = 0;

            continue;
        }

        switch (types.atoms_relate(.{ .left = &atom, .right = &other })) {
            .different => return .different,
            .same => {},
            .unsure => switch (atom) {
                .array => is_sure = false,
                else => return .unsure,
            },
        }

        index += 1;
    }

    const is_same = is_sure and first.count == second.count;

    return if (is_same) .same else .unsure;
}

pub fn tagged_by(tag: OdinView) ?OdinView {
    assert(tag.kind() == .tag);
    assert(tag.index() < tag.tree.count());

    const next = tag.at(tag.tree.sibling_next_of(tag.index()) orelse return null);

    for (tag.raw[tag.token_end()..next.token_start()]) |kind| {
        if (!kind.is_trivia()) return null;
    }

    return next;
}

pub fn type_defaulted(operand: *const Operand) Type {
    const untyped = switch (operand.*) {
        .typed => |held| return held,
        .unknown => return .of(&.unknown),
        .untyped => |held| held,
    };

    return switch (untyped.family) {
        .boolean => .of(&.{ .basic = .boolean }),
        .float => .of(&.{ .basic = .float }),
        .integer, .length => .of(&.{ .basic = .integer }),
        .nil => .of(&.unknown),
        .rune => .of(&.{ .basic = .rune }),
        .string => .of(&.{ .basic = .string }),
    };
}

pub fn type_spelled(types: *const OdinResolver, node: OdinView) Type {
    assert(types.context.front.language == .odin);
    assert(node.index() < node.tree.count());

    var held: Type = .empty;
    var pending: [pending_count_max]OdinView = undefined;
    var pending_count: u32 = 1;

    pending[0] = node;

    for (0..step_count_max) |_| {
        if (pending_count == 0) return held;

        pending_count -= 1;

        switch (types.step_of(pending[pending_count])) {
            .atom => |atom| held.append(&atom),
            .holder => |holder| {
                held.append(&holder.atom);
                pending[pending_count] = holder.element;
                pending_count += 1;
            },
            .instance => |named| {
                held.append(&types.atom_named(named));
                held.append(&.unknown);
            },
            .map => |map| {
                if (pending_count + 2 > pending_count_max) break;

                held.append(&.map);
                pending[pending_count] = map.value;
                pending[pending_count + 1] = map.key;
                pending_count += 2;
            },
            .open => |atom| {
                held.append(&atom);
                held.append(&.unknown);
            },
            .other => |other| {
                pending[pending_count] = other;
                pending_count += 1;
            },
        }
    }

    held.append(&.unknown);

    return held;
}

pub fn value_of(types: *const OdinResolver, holder: OdinView, binding: u32) ?Value {
    assert(binding < types.context.front.bindings().count());
    assert(holder.index() < holder.tree.count());

    if (!declares_few(holder)) return null;

    const name = types.context.front.bindings().at(binding).name;

    const separator = holder.token_first(.colon_colon) orelse
        holder.token_first(.colon_equal) orelse
        holder.token_first(.equal) orelse return null;

    var children = holder.children();
    var follows_a_tag = false;
    var name_count: u32 = 0;
    var ordinal: ?u32 = null;
    var value_count: u32 = 0;
    var value_first: ?OdinView = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (child.token_start() < separator) {
            if (child.span().offset == name.offset) ordinal = name_count;
            if (child.kind() == .identifier_node) name_count += 1;

            continue;
        }

        const is_tagged = follows_a_tag;

        follows_a_tag = child.kind() == .tag and tagged_by(child) != null;

        if (is_tagged) continue;
        if (value_first == null) value_first = child;

        if (ordinal) |wanted| {
            const is_wanted = wanted > 0 and value_count == wanted;
            if (is_wanted) return .{ .ordinal = null, .view = child };
        }

        value_count += 1;
    }

    const wanted = ordinal orelse return null;
    const first = value_first orelse return null;
    if (name_count == 1) return .{ .ordinal = null, .view = first };
    if (value_count == 1) return .{ .ordinal = wanted, .view = first };
    if (wanted == 0) return .{ .ordinal = null, .view = first };
    return null;
}

fn applied(types: *const OdinResolver, task: Task, operand: *const Operand) Operand {
    assert(task != .fold);
    assert(task != .read);

    const boolean: Operand = .{ .untyped = .{ .family = .boolean, .is_constant = false } };
    const length: Operand = .{ .untyped = .{ .family = .length, .is_constant = false } };

    const held = switch (operand.*) {
        .typed => |typed| typed,
        .unknown => return switch (task) {
            .length => length,
            .logical_not => boolean,
            else => .unknown,
        },
        .untyped => |untyped| return untyped_applied(task, &untyped),
    };

    const found: ?Type = switch (task) {
        .address => held.under(&.pointer),
        .default, .invert, .negate, .same, .shift => held,
        .dereference => types.pointee_of(&held),
        .field => |name| types.field_of(&held, name),
        .fold, .read => unreachable,
        .index => types.element_of(&held),
        .iterate => |position| types.iterated(&held, position),
        .length => return types.measured(&held),
        .logical_not => return boolean,
        .magnitude => if (types.is_complex(&held)) null else held,
        .slice => types.sliced(&held),
    };

    return if (found) |result| .{ .typed = result } else .unknown;
}

fn array_atom_of(node: OdinView, source: []const u8) Atom {
    assert(node.index() < node.tree.count());
    assert(node.span().end() <= source.len);

    const open = node.token_first(.bracket_open) orelse return .unknown;
    const close = node.token_first(.bracket_close) orelse return .unknown;

    assert(open < close);

    if (node.holds(.semicolon)) return .{ .layout = .fixed_capacity };
    if (node.holds(.dynamic_keyword)) return .dynamic_array;
    if (node.holds(.caret)) return .multi_pointer;
    if (node.holds(.question)) return .{ .array = null };
    if (close == open + 1) return .slice;

    const length = node.child_first() orelse return .unknown;
    if (length.kind() != .number_node) return .{ .array = null };

    const parsed: ?u32 = std.fmt.parseInt(u32, length.text(source), 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => null,
    };

    return .{ .array = parsed };
}

fn atom_named(types: *const OdinResolver, node: OdinView) Atom {
    assert(node.index() < node.tree.count());

    var current = node;

    for (0..alias_count_max) |_| {
        switch (types.step_of(current)) {
            .atom => |atom| return atom,
            .other => |other| current = other,
            .holder, .instance, .map, .open => return .unknown,
        }
    }

    return .unknown;
}

fn atoms_relate(
    types: *const OdinResolver,
    pair: struct { left: *const Atom, right: *const Atom },
) Relation {
    if (is_unmodelled(pair.left)) return .unsure;
    if (is_unmodelled(pair.right)) return .unsure;

    const is_spelled = pair.left.* == .spelled or pair.right.* == .spelled;

    if (is_spelled) {
        const both = pair.left.* == .spelled and pair.right.* == .spelled;
        if (!both) return .unsure;

        const context = types.context;
        const first = context.span_text(pair.left.spelled);

        return if (std.mem.eql(u8, first, context.span_text(pair.right.spelled)))
            .same
        else
            .unsure;
    }

    const is_form = pair.left.* == .form or pair.right.* == .form;
    if (is_form) return types.forms_relate(.{ .left = pair.left, .right = pair.right });
    if (std.meta.activeTag(pair.left.*) != std.meta.activeTag(pair.right.*)) return .different;

    return switch (pair.left.*) {
        .array => |length| lengths_relate(.{ .left = length, .right = pair.right.array }),
        .basic => |basic| if (std.mem.eql(
            u8,
            basic.name,
            pair.right.basic.name,
        )) .same else .different,
        .declared => |binding| types.declarations_relate(.{
            .left = binding,
            .right = pair.right.declared,
        }),
        .dynamic_array, .map, .multi_pointer, .pointer, .slice => .same,
        .procedure => .unsure,
        .form, .layout, .specialized, .spelled, .unknown => unreachable,
    };
}

fn child_after(node: OdinView, position: u32) ?OdinView {
    assert(node.index() < node.tree.count());
    assert(position < node.token_end());

    var children = node.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        if (child.token_start() > position) return child;
    }

    return null;
}

fn declarations_relate(
    types: *const OdinResolver,
    pair: struct { left: u32, right: u32 },
) Relation {
    const bindings = types.context.front.bindings();

    assert(pair.left < bindings.count());
    assert(pair.right < bindings.count());

    if (pair.left == pair.right) return .same;

    const first = types.context.span_text(bindings.at(pair.left).name);
    const second = types.context.span_text(bindings.at(pair.right).name);

    return if (std.mem.eql(u8, first, second)) .unsure else .different;
}

fn declares_few(holder: OdinView) bool {
    assert(holder.index() < holder.tree.count());

    var children = holder.children();

    for (0..declared_count_max) |_| {
        if (children.next() == null) return true;
    }

    return false;
}

fn element_of(types: *const OdinResolver, held: *const Type) ?Type {
    assert(held.count > 0);

    const base = types.reached(held);

    return switch (base.head()) {
        .array, .dynamic_array, .layout, .multi_pointer, .slice => base.element(),
        .basic => |basic| if (basic.family == .string) .of(&.{ .basic = .byte }) else null,
        .map => base.value_of_map(),
        else => null,
    };
}

fn enumeration_at(types: *const OdinResolver, name: OdinView) ?u32 {
    assert(name.index() < name.tree.count());

    if (name.kind() != .identifier_node) return null;

    const binding = switch (types.bound_at(name)) {
        .none, .several => return null,
        .one => |bound| bound,
    };

    const holder = types.holder_of(binding) orelse return null;
    return if (holder.kind() == .enum_declaration) binding else null;
}

fn field_declared(types: *const OdinResolver, structure: OdinView, name: []const u8) ?OdinView {
    assert(structure.kind() == .struct_declaration or structure.kind() == .struct_type);
    assert(name.len > 0);

    const context = types.context;

    if (structure.kind() == .struct_declaration) {
        const scope = types.scope_of(structure.index()) orelse return null;

        const binding = context.front.bindings().binding_newest(
            scope,
            &.{ .name = name, .source = context.source },
        ) orelse return null;

        return field_type_of(types.holder_of(binding) orelse return null);
    }

    var fields = structure.children();

    for (0..field_count_max) |_| {
        const field = fields.next() orelse return null;
        const typed = field_type_of(field) orelse continue;
        if (names_a_field(context, field, name)) return typed;
    }

    return null;
}

fn field_in(types: *const OdinResolver, root: OdinView, name: []const u8) ?Field {
    assert(root.index() < root.tree.count());
    assert(name.len > 0);

    var pending: [embed_count_max]Embedded = undefined;
    var pending_count: u32 = 1;
    var visited: u32 = 0;

    pending[0] = .{ .is_behind_a_pointer = false, .structure = root };

    for (0..embed_count_max) |_| {
        if (visited == pending_count) return null;

        const holder = pending[visited];

        if (types.field_declared(holder.structure, name)) |typed| {
            return .{ .is_behind_a_pointer = holder.is_behind_a_pointer, .typed = typed };
        }

        var fields = holder.structure.children();

        visited += 1;

        for (0..field_count_max) |_| {
            const field = fields.next() orelse break;
            const typed = field_type_of(field) orelse continue;
            if (!field.holds(.using_keyword)) continue;
            if (pending_count == embed_count_max) return null;

            const spelled = types.type_spelled(typed);
            const is_a_pointer = spelled.head() == .pointer;
            const owner = if (is_a_pointer) spelled.element() else spelled;
            const base = types.base_of(&owner);

            pending[pending_count] = .{
                .is_behind_a_pointer = holder.is_behind_a_pointer or is_a_pointer,
                .structure = types.structure_of(&base) orelse return null,
            };

            pending_count += 1;
        }
    }

    return null;
}

fn field_of(types: *const OdinResolver, held: *const Type, name: Span) ?Type {
    assert(held.count > 0);
    assert(name.length > 0);

    const base = types.reached(held);
    const text = types.context.span_text(name);

    if (base.head() == .array) return swizzled(&base, text);
    if (base.head() == .layout) return types.field_of_each(&base, text);

    const structure = types.structure_of(&base) orelse return null;
    const field = types.field_in(structure, text) orelse return null;

    return types.type_spelled(field.typed);
}

fn field_of_each(types: *const OdinResolver, base: *const Type, name: []const u8) ?Type {
    assert(base.head() == .layout);
    assert(name.len > 0);

    const row = types.base_of(&base.element());
    const structure = types.structure_of(&row) orelse return null;
    const field = types.field_in(structure, name) orelse return null;
    const held = types.type_spelled(field.typed);

    return switch (base.head().layout) {
        .fixed_capacity, .simd => null,
        .soa => held.under(&.{ .array = null }),
        .soa_dynamic, .soa_slice => held.under(&.multi_pointer),
    };
}

fn field_type_of(field: OdinView) ?OdinView {
    assert(field.index() < field.tree.count());

    return switch (field.kind()) {
        .field, .struct_member => field.child_first_of(.type),
        else => null,
    };
}

fn folded(types: *const OdinResolver, fold: Fold, operands: *const [2]Operand) Operand {
    if (operands[0] == .unknown) return .unknown;
    if (operands[1] == .unknown) return .unknown;

    const first = switch (operands[0]) {
        .typed => |held| held,
        .unknown => unreachable,
        .untyped => |held| return switch (operands[1]) {
            .typed => operands[1],
            .unknown => unreachable,
            .untyped => |other| untyped_folded(fold, &.{ held, other }),
        },
    };

    const second = switch (operands[1]) {
        .typed => |held| held,
        .unknown => unreachable,
        .untyped => return operands[0],
    };

    if (types.relation(.{ .left = &first, .right = &second }) == .same) return operands[0];
    if (types.scales(.{ .array = &first, .scalar = &second })) return operands[0];
    if (types.scales(.{ .array = &second, .scalar = &first })) return operands[1];
    return .unknown;
}

fn forms_relate(
    types: *const OdinResolver,
    pair: struct { left: *const Atom, right: *const Atom },
) Relation {
    assert(pair.left.* == .form or pair.right.* == .form);

    const first = types.declaration_of(&.of(pair.left)) orelse return .different;
    const second = types.declaration_of(&.of(pair.right)) orelse return .different;
    if (first.index() == second.index()) return .same;

    const shape = shape_of(first) orelse return .unsure;
    const other = shape_of(second) orelse return .unsure;
    if (shape != other) return .different;
    if (shape == .matrix) return .unsure;

    const is_unnamed = pair.left.* == .form and pair.right.* == .form;

    return if (is_unnamed) .unsure else .different;
}

fn is_complex(types: *const OdinResolver, held: *const Type) bool {
    assert(held.count > 0);

    return switch (types.base_of(held).head()) {
        .basic => |basic| basic.family == .complex,
        else => false,
    };
}

fn is_embedded(context: *const Context, field: OdinView) bool {
    assert(field.index() < field.tree.count());

    if (field_type_of(field) == null) return false;
    if (field.holds(.using_keyword)) return true;

    const tag = field.child_first_of(.tag) orelse return false;
    return std.mem.eql(u8, tag.text(context.source), subtype_tag);
}

fn is_under_using(types: *const OdinResolver, name: OdinView) bool {
    assert(name.index() < name.tree.count());

    if (types.usings.count == 0) return false;

    const function = types.context.function_at(name.span().offset) orelse return false;

    return types.usings.cover(function.index());
}

fn is_unmodelled(atom: *const Atom) bool {
    const is_known = switch (atom.*) {
        .layout, .unknown => false,
        else => true,
    };

    if (atom.* == .basic) assert(is_known);

    return !is_known;
}

fn iterated(types: *const OdinResolver, held: *const Type, position: u32) ?Type {
    assert(held.count > 0);
    assert(position < 2);

    const base = types.reached(held);
    const integer: Type = .of(&.{ .basic = .integer });

    return switch (base.head()) {
        .array, .dynamic_array, .layout, .slice => if (position == 0) base.element() else integer,
        .basic => |basic| switch (basic.family) {
            .float, .integer => if (position == 0) held.* else integer,
            .string => if (position == 0) .of(&.{ .basic = .rune }) else integer,
            else => null,
        },
        .map => if (position == 0) null else base.value_of_map(),
        else => null,
    };
}

fn lengths_relate(pair: struct { left: ?u32, right: ?u32 }) Relation {
    const first = pair.left orelse return .unsure;
    const second = pair.right orelse return .unsure;

    return if (first == second) .same else .different;
}

fn measured(types: *const OdinResolver, held: *const Type) Operand {
    assert(held.count > 0);

    const base = types.reached(held);

    return switch (base.head()) {
        .array => .{ .untyped = .{ .family = .integer, .is_constant = true } },
        .basic, .dynamic_array, .map, .slice => .{ .typed = .of(&.{ .basic = .integer }) },
        else => .{ .untyped = .{ .family = .length, .is_constant = false } },
    };
}

fn names_a_field(context: *const Context, field: OdinView, name: []const u8) bool {
    assert(name.len > 0);
    assert(field_type_of(field) != null);

    var names = field.children_of(.identifier_node);

    for (0..field_count_max) |_| {
        const held = names.next() orelse return false;
        if (std.mem.eql(u8, held.text(context.source), name)) return true;
    }

    return false;
}

fn pointee_of(types: *const OdinResolver, held: *const Type) ?Type {
    assert(held.count > 0);

    const base = types.base_of(held);

    return if (base.head() == .pointer) base.element() else null;
}

fn reached(types: *const OdinResolver, held: *const Type) Type {
    assert(held.count > 0);

    const base = types.base_of(held);
    if (base.head() != .pointer) return base;

    const element = base.element();

    return types.base_of(&element);
}

fn read(types: *const OdinResolver, view: OdinView, machine: *Machine) void {
    assert(view.index() < view.tree.count());
    assert(machine.task_count < task_count_max);

    switch (types.reading_of(view)) {
        .both => |held| {
            machine.push(.{ .fold = held.fold });
            machine.push(.{ .read = held.views[1] });
            machine.push(.{ .read = held.views[0] });
        },
        .of => |held| {
            machine.push(held.task);
            machine.push(.{ .read = held.view });
        },
        .operand => |operand| machine.keep(&operand),
    }
}

fn reading_applied(task: Task, view: OdinView) Reading {
    assert(view.index() < view.tree.count());

    const operand = view.child_first() orelse return .unknown;

    return .{ .of = .{ .task = task, .view = operand } };
}

fn reading_of(types: *const OdinResolver, view: OdinView) Reading {
    assert(view.index() < view.tree.count());

    return switch (view.kind()) {
        .address => reading_applied(.dereference, view),
        .binary_expression => types.reading_of_binary(view),
        .boolean => .constant(.boolean),
        .call_expression => types.reading_of_call(view),
        .cast_expression => types.reading_of_cast(view),
        .character_node => .constant(.rune),
        .float_node, .number_node => types.reading_of_number(view),
        .identifier_node => types.reading_of_name(view),
        .in_expression => .boolean,
        .index_expression => reading_applied(.index, view),
        .map, .matrix => .type_of(&types.type_spelled(view)),
        .member_expression => types.reading_of_member(view),
        .nil => .constant(.nil),
        .or_break_expression,
        .or_continue_expression,
        .or_return_expression,
        => types.reading_of_first(view),
        .parenthesized_expression => reading_applied(.same, view),
        .procedure => .type_of(&.of(&.procedure)),
        .range_expression => reading_of_pair(view, &.{ .fold = .choice }),
        .slice_expression => reading_applied(.slice, view),
        .string => .constant(.string),
        .@"struct" => types.reading_of_literal(view),
        .tag => types.reading_of_tagged(view),
        .ternary_expression => reading_of_ternary(view),
        .unary_expression => reading_of_unary(view),
        else => .unknown,
    };
}

fn reading_of_binary(types: *const OdinResolver, view: OdinView) Reading {
    assert(view.kind() == .binary_expression);

    var positions = view.positions();
    const operator = view.token_kind(positions.next() orelse return .unknown);

    return switch (operator) {
        .bang_equal,
        .equal_equal,
        .greater,
        .greater_equal,
        .less,
        .less_equal,
        => .boolean,
        .ampersand,
        .ampersand_ampersand,
        .ampersand_tilde,
        .bar,
        .bar_bar,
        .minus,
        .percent,
        .percent_percent,
        .plus,
        .slash,
        .star,
        .tilde,
        => reading_of_pair(view, &.{}),
        .greater_greater, .less_less => reading_applied(.shift, view),
        .or_else_keyword => types.reading_of_first(view),
        else => .unknown,
    };
}

fn reading_of_builtin(types: *const OdinResolver, view: OdinView, name: []const u8) Reading {
    assert(view.kind() == .call_expression);
    assert(name.len > 0);

    if (basic_named(name)) |basic| return .type_of(&.of(&.{ .basic = basic }));
    if (scan.word_in(&size_names, name)) return .constant(.integer);

    var arguments = view.children();

    _ = arguments.next();

    const first = arguments.next() orelse return .unknown;

    if (scan.word_in(&choice_names, name)) {
        const second = arguments.next() orelse return .unknown;
        if (arguments.next() != null) return .unknown;
        return .{ .both = .{ .fold = .extreme, .views = .{ first, second } } };
    }

    if (std.mem.eql(u8, name, "abs")) return .{ .of = .{ .task = .magnitude, .view = first } };
    if (std.mem.eql(u8, name, "cap")) return .{ .of = .{ .task = .length, .view = first } };
    if (std.mem.eql(u8, name, "len")) return .{ .of = .{ .task = .length, .view = first } };
    if (std.mem.eql(u8, name, "make")) return .type_of(&types.type_spelled(first));
    if (std.mem.eql(u8, name, "new")) return .type_of(&types.type_spelled(first).under(&.pointer));
    return .unknown;
}

fn reading_of_call(types: *const OdinResolver, view: OdinView) Reading {
    assert(view.kind() == .call_expression);

    const callee = view.child_first() orelse return .unknown;

    switch (callee.kind()) {
        .cast_expression, .parenthesized_expression => {
            return .type_of(&types.type_spelled(callee));
        },
        .identifier_node => {},
        else => return .unknown,
    }

    return switch (types.bound_at(callee)) {
        .none => types.reading_of_builtin(view, callee.text(types.context.source)),
        .one => |binding| types.reading_of_result(callee, binding),
        .several => .unknown,
    };
}

fn reading_of_cast(types: *const OdinResolver, view: OdinView) Reading {
    assert(view.kind() == .cast_expression);

    if (view.holds(.auto_cast_keyword)) return .unknown;

    const typed = view.child_first_of(.type) orelse return .unknown;

    return .type_of(&types.type_spelled(typed));
}

fn reading_of_constant(types: *const OdinResolver, holder: OdinView, binding: u32) Reading {
    assert(binding < types.context.front.bindings().count());
    assert(holder.kind() == .const_declaration);

    if (type_written(holder) != null) return types.reading_typed(holder);

    const value = types.value_of(holder, binding) orelse return .unknown;
    if (value.ordinal != null) return .unknown;
    return .{ .of = .{ .task = .same, .view = value.view } };
}

fn reading_of_element(types: *const OdinResolver, loop: OdinView, binding: u32) Reading {
    assert(binding < types.context.front.bindings().count());
    assert(loop.kind() == .for_statement);

    const name = types.context.front.bindings().at(binding).name;
    const in = loop.token_first(.in_keyword) orelse return .unknown;
    var children = loop.children();
    var position: ?u32 = null;
    var count: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse return .unknown;

        if (child.token_start() > in) {
            const held = position orelse return .unknown;
            if (held > 1) return .unknown;
            return .{ .of = .{ .task = .{ .iterate = held }, .view = child } };
        }

        if (child.span().contains(name.offset)) position = count;

        count += 1;
    }

    return .unknown;
}

fn reading_of_first(types: *const OdinResolver, view: OdinView) Reading {
    assert(view.index() < view.tree.count());

    const inner = view.child_first() orelse return .unknown;

    if (inner.kind() != .call_expression) {
        return .{ .of = .{ .task = .default, .view = inner } };
    }

    const results = types.results_of_call(inner, 0);
    if (results.count != 2) return .unknown;
    return .type_of(&(types.type_spelled(results.wanted orelse return .unknown)));
}

fn reading_of_literal(types: *const OdinResolver, view: OdinView) Reading {
    assert(view.kind() == .@"struct");

    if (view.holds(.bracket_open)) return .type_of(&types.type_spelled(view));

    const named = view.child_first() orelse return .unknown;

    return switch (named.kind()) {
        .bit_field_type,
        .call_expression,
        .identifier_node,
        .struct_type,
        => .type_of(&types.type_spelled(named)),
        else => .unknown,
    };
}

fn reading_of_member(types: *const OdinResolver, view: OdinView) Reading {
    assert(view.kind() == .member_expression);

    var children = view.children();
    const base = children.next() orelse return .unknown;
    const member = children.next() orelse return .unknown;

    switch (member.kind()) {
        .cast_expression, .parenthesized_expression => {
            return .type_of(&types.type_spelled(member));
        },
        .identifier_node => {},
        else => return .unknown,
    }

    if (types.enumeration_at(base)) |binding| return .type_of(&.of(&.{ .declared = binding }));
    return .{ .of = .{ .task = .{ .field = member.span() }, .view = base } };
}

fn reading_of_name(types: *const OdinResolver, view: OdinView) Reading {
    assert(view.kind() == .identifier_node);

    const binding = switch (types.bound_at(view)) {
        .none, .several => return .unknown,
        .one => |bound| bound,
    };

    const holder = types.holder_of(binding) orelse return .unknown;

    return switch (holder.kind()) {
        .assignment_statement, .variable_declaration => types.reading_of_value(holder, binding),
        .const_declaration => types.reading_of_constant(holder, binding),
        .default_parameter, .parameter => types.reading_of_parameter(holder),
        .for_statement => types.reading_of_element(holder, binding),
        .named_type, .var_declaration => types.reading_typed(holder),
        .procedure_declaration => .type_of(&.of(&.procedure)),
        else => .unknown,
    };
}

fn reading_of_number(types: *const OdinResolver, view: OdinView) Reading {
    assert(view.kind() == .float_node or view.kind() == .number_node);

    const text = view.text(types.context.source);

    assert(text.len > 0);

    if (std.mem.startsWith(u8, text, hexadecimal_float_prefix)) return .constant(.float);

    if (!std.mem.startsWith(u8, text, hexadecimal_prefix)) {
        if (std.ascii.isAlphabetic(text[text.len - 1])) return .unknown;
    }

    if (view.kind() == .float_node) return .constant(.float);

    const value = std.fmt.parseInt(i128, text, 0) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return .constant(.integer),
    };

    return .constant_integer(value);
}

fn reading_of_pair(
    view: OdinView,
    options: *const struct { first: u32 = 0, fold: Fold = .arithmetic, second: ?u32 = null },
) Reading {
    const second = options.second orelse options.first + 1;

    assert(view.index() < view.tree.count());
    assert(options.first < second);

    var children = view.children();
    var left: ?OdinView = null;

    for (0..second + 1) |position| {
        const child = children.next() orelse return .unknown;
        if (position == options.first) left = child;
        if (position != second) continue;

        const views: [2]OdinView = .{ left orelse return .unknown, child };

        return .{ .both = .{ .fold = options.fold, .views = views } };
    }

    return .unknown;
}

fn reading_of_parameter(types: *const OdinResolver, holder: OdinView) Reading {
    assert(holder.kind() == .default_parameter or holder.kind() == .parameter);

    const typed = type_written(holder) orelse {
        const separator = holder.token_first(.colon_equal) orelse return .unknown;
        const value = child_after(holder, separator) orelse return .unknown;

        return .{ .of = .{ .task = .default, .view = value } };
    };

    const variadic = typed.child_first_of(.variadic_type) orelse return types.reading_typed(holder);
    const element = variadic.child_first() orelse return .unknown;
    return .type_of(&types.type_spelled(element).under(&.slice));
}

fn reading_of_result(types: *const OdinResolver, callee: OdinView, binding: u32) Reading {
    assert(binding < types.context.front.bindings().count());
    assert(callee.kind() == .identifier_node);

    const holder = types.holder_of(binding) orelse return .unknown;

    if (holder.kind() == .procedure_declaration) {
        const results = types.results_of(holder, 0);
        if (results.count != 1) return .unknown;
        return .type_of(&(types.type_spelled(results.wanted orelse return .unknown)));
    }

    if (holder.child_first_of(.polymorphic_parameters) != null) return .unknown;
    return .type_of(&types.type_spelled(callee));
}

fn reading_of_tagged(types: *const OdinResolver, tag: OdinView) Reading {
    assert(tag.kind() == .tag);
    assert(tag.index() < tag.tree.count());

    const value = tagged_by(tag) orelse return .unknown;

    return switch (value.kind()) {
        .matrix, .@"struct" => .type_of(&types.type_spelled(tag)),
        else => .{ .of = .{ .task = .same, .view = value } },
    };
}

fn reading_of_ternary(view: OdinView) Reading {
    assert(view.kind() == .ternary_expression);

    if (view.holds(.when_keyword)) return .unknown;
    if (view.holds(.question)) return reading_of_pair(view, &.{ .first = 1, .fold = .choice });
    return reading_of_pair(view, &.{ .fold = .choice, .second = 2 });
}

fn reading_of_unary(view: OdinView) Reading {
    assert(view.kind() == .unary_expression);

    var positions = view.positions();
    const operator = view.token_kind(positions.next() orelse return .unknown);

    return switch (operator) {
        .ampersand => reading_applied(.address, view),
        .bang => reading_applied(.logical_not, view),
        .minus => reading_applied(.negate, view),
        .plus => reading_applied(.same, view),
        .tilde => reading_applied(.invert, view),
        else => .unknown,
    };
}

fn reading_of_value(types: *const OdinResolver, holder: OdinView, binding: u32) Reading {
    assert(binding < types.context.front.bindings().count());
    assert(holder.kind() == .assignment_statement or holder.kind() == .variable_declaration);

    const value = types.value_of(holder, binding) orelse return .unknown;

    const ordinal = value.ordinal orelse {
        return .{ .of = .{ .task = .default, .view = value.view } };
    };

    return switch (value.view.kind()) {
        .call_expression => {
            const result = types.results_of_call(value.view, ordinal).wanted;
            return .type_of(&(types.type_spelled(result orelse return .unknown)));
        },
        .index_expression, .member_expression => if (ordinal == 0)
            .{ .of = .{ .task = .default, .view = value.view } }
        else
            .type_of(&.of(&.{ .basic = .boolean })),
        else => .unknown,
    };
}

fn reading_typed(types: *const OdinResolver, holder: OdinView) Reading {
    assert(holder.index() < holder.tree.count());

    const typed = type_written(holder) orelse return .unknown;
    return .type_of(&types.type_spelled(typed));
}

fn results_of(types: *const OdinResolver, procedure: OdinView, position: u32) Results {
    assert(position < types.context.front.node_count());
    assert(procedure.kind() == .procedure_declaration);
    assert(procedure.index() < types.context.front.node_count());

    const function = types.context.view(procedure.index()).as_function() orelse return .nothing;
    const returned = (function.returns() orelse return .nothing).odin;
    const inner = returned.child_first() orelse return .nothing;

    if (inner.kind() != .tuple_type) {
        return .{ .count = 1, .wanted = if (position == 0) returned else null };
    }

    var held: Results = .nothing;
    var results = inner.children();

    for (0..results.remaining) |_| {
        const result = results.next() orelse break;
        const names = result.children_of(.identifier_node).count();
        const step = if (result.kind() == .named_type) @max(names, 1) else 1;
        const is_wanted = position >= held.count and position < held.count + step;

        if (is_wanted) held.wanted = result;

        held.count += step;
    }

    return held;
}

fn results_of_call(types: *const OdinResolver, call: OdinView, position: u32) Results {
    assert(position < types.context.front.node_count());
    assert(call.kind() == .call_expression);

    const callee = call.child_first() orelse return .nothing;
    if (callee.kind() != .identifier_node) return .nothing;

    const binding = switch (types.bound_at(callee)) {
        .none, .several => return .nothing,
        .one => |bound| bound,
    };

    const holder = types.holder_of(binding) orelse return .nothing;
    if (holder.kind() != .procedure_declaration) return .nothing;
    return types.results_of(holder, position);
}

fn scales(
    types: *const OdinResolver,
    options: struct { array: *const Type, scalar: *const Type },
) bool {
    assert(options.array.count > 0);
    assert(options.scalar.count > 0);

    const base = types.base_of(options.array);
    if (base.head() != .array) return false;

    const element = base.element();

    return types.relation(.{ .left = &element, .right = options.scalar }) == .same;
}

fn scope_of(types: *const OdinResolver, node: u32) ?u32 {
    const bindings = types.context.front.bindings();

    assert(node < types.context.front.node_count());

    var low: u32 = 0;
    var high = bindings.scope_count();

    for (0..scope_step_max) |_| {
        if (low >= high) return null;

        const middle = low + @divFloor(high - low, 2);
        const held = bindings.scope_at(middle).node;

        if (held == node) {
            assert(middle < bindings.scope_count());

            return middle;
        }

        if (held < node) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }

    return null;
}

fn shape_of(node: OdinView) ?Shape {
    assert(node.index() < node.tree.count());

    return switch (node.kind()) {
        .bit_field_declaration, .bit_field_type => .bit_field,
        .bit_set_type => .bit_set,
        .enum_declaration, .enum_type => .enumeration,
        .matrix, .matrix_type => .matrix,
        .struct_declaration, .struct_type => .structure,
        .union_declaration, .union_type => .variant,
        else => null,
    };
}

fn sliced(types: *const OdinResolver, held: *const Type) ?Type {
    assert(held.count > 0);

    const owner = if (held.head() == .pointer) held.element() else held.*;
    const base = types.base_of(&owner);

    return switch (base.head()) {
        .array, .dynamic_array => base.element().under(&.slice),
        .basic => |basic| if (basic.family == .string) owner else null,
        .layout => |layout| switch (layout) {
            .fixed_capacity => base.element().under(&.slice),
            .simd => null,
            .soa, .soa_dynamic, .soa_slice => base.element().under(&.{ .layout = .soa_slice }),
        },
        .slice => owner,
        else => null,
    };
}

fn step_of(types: *const OdinResolver, node: OdinView) Step {
    assert(node.index() < node.tree.count());

    return switch (node.kind()) {
        .array_type, .@"struct" => step_of_array(node, types.context.source),
        .bit_field_type,
        .bit_set_type,
        .enum_type,
        .matrix,
        .matrix_type,
        .struct_type,
        .union_type,
        => .{ .atom = .{ .form = node.index() } },
        .call_expression, .polymorphic_type => .{
            .instance = node.child_first() orelse return .unknown,
        },
        .cast_expression,
        .named_type,
        .parenthesized_expression,
        .pointer_type,
        .type,
        => step_of_wrapper(node),
        .constant_type => step_of_constant(node),
        .field_type, .member_expression => .{ .atom = .{ .spelled = node.span() } },
        .identifier_node => types.step_of_name(node),
        .map, .map_type => step_of_map(node),
        .procedure_type => .{ .atom = .procedure },
        .tag => step_of_tag(node, types.context.source),
        else => .unknown,
    };
}

fn step_of_array(node: OdinView, source: []const u8) Step {
    assert(node.kind() == .array_type or node.kind() == .@"struct");
    assert(node.span().end() <= source.len);

    const atom = array_atom_of(node, source);
    if (atom == .unknown) return .unknown;

    const close = node.token_first(.bracket_close) orelse return .unknown;
    const element = child_after(node, close) orelse return .unknown;
    return .{ .holder = .{ .atom = atom, .element = element } };
}

fn step_of_constant(node: OdinView) Step {
    assert(node.kind() == .constant_type);

    const typed = node.child_first_of(.type) orelse return .unknown;
    const specialized = typed.child_first_of(.specialized_type) orelse return .unknown;
    var children = specialized.children_of(.type);

    _ = children.next();

    const element = children.next() orelse return .unknown;

    return .{ .holder = .{ .atom = .specialized, .element = element } };
}

fn step_of_map(node: OdinView) Step {
    assert(node.kind() == .map or node.kind() == .map_type);

    var children = node.children_of(.type);
    const key = children.next() orelse return .unknown;
    const value = children.next() orelse return .unknown;

    return .{ .map = .{ .key = key, .value = value } };
}

fn step_of_name(types: *const OdinResolver, node: OdinView) Step {
    assert(node.kind() == .identifier_node);

    const binding = switch (types.bound_at(node)) {
        .none => {
            const name = node.text(types.context.source);
            if (basic_named(name)) |basic| return .{ .atom = .{ .basic = basic } };
            return .{ .atom = .{ .spelled = node.span() } };
        },
        .one => |bound| bound,
        .several => return .unknown,
    };

    const holder = types.holder_of(binding) orelse return .unknown;

    switch (holder.kind()) {
        .bit_field_declaration, .enum_declaration, .struct_declaration, .union_declaration => {
            return .{ .atom = .{ .declared = binding } };
        },
        .const_declaration, .const_type_declaration => {},
        else => return .unknown,
    }

    const value = types.value_of(holder, binding) orelse return .unknown;
    if (value.ordinal != null) return .unknown;

    return switch (value.view.kind()) {
        .distinct_type => .{ .atom = .{ .declared = binding } },
        .array_type,
        .bit_set_type,
        .enum_type,
        .field_type,
        .identifier_node,
        .map_type,
        .matrix_type,
        .member_expression,
        .pointer_type,
        .polymorphic_type,
        .procedure_type,
        .struct_type,
        .tag,
        .type,
        .union_type,
        => .{ .other = value.view },
        else => .unknown,
    };
}

fn step_of_tag(tag: OdinView, source: []const u8) Step {
    assert(tag.kind() == .tag);
    assert(tag.span().end() <= source.len);

    const next = tagged_by(tag) orelse return .unknown;
    const first = next.child_first() orelse return .unknown;
    const is_array_literal = next.kind() == .@"struct" and first.kind() == .array_type;
    const tagged = if (is_array_literal) first else next;
    const name = tag.token_at(tag.token_end() - 1).text(source);
    const is_soa = std.mem.eql(u8, name, soa_tag);
    const is_laid_out = is_soa or std.mem.eql(u8, name, simd_tag);
    if (!is_laid_out) return .{ .other = tagged };

    const holder = switch (tagged.kind()) {
        .array_type => switch (step_of_array(tagged, source)) {
            .holder => |holder| holder,
            .atom, .instance, .map, .open, .other => return .unknown,
        },
        .pointer_type => return .{ .open = .pointer },
        else => return .unknown,
    };

    const layout: Layout = switch (holder.atom) {
        .array => if (is_soa) .soa else .simd,
        .dynamic_array => .soa_dynamic,
        .slice => .soa_slice,
        else => return .unknown,
    };

    return .{ .holder = .{ .atom = .{ .layout = layout }, .element = holder.element } };
}

fn step_of_wrapper(node: OdinView) Step {
    assert(node.index() < node.tree.count());

    const inner = switch (node.kind()) {
        .named_type => node.child_first_of(.type),
        else => node.child_first(),
    };

    const element = inner orelse return .unknown;

    return switch (node.kind()) {
        .pointer_type => .{ .holder = .{ .atom = .pointer, .element = element } },
        else => .{ .other = element },
    };
}

fn structure_of(types: *const OdinResolver, base: *const Type) ?OdinView {
    const node = types.declaration_of(base) orelse return null;

    return switch (node.kind()) {
        .struct_declaration, .struct_type => node,
        else => null,
    };
}

fn swizzled(base: *const Type, name: []const u8) ?Type {
    assert(base.head() == .array);
    assert(name.len > 0);

    if (name.len > swizzle_length_max) return null;

    for (name) |character| {
        if (std.mem.findScalar(u8, swizzle_characters, character) == null) return null;
    }

    const element = base.element();
    if (name.len == 1) return element;
    return element.under(&.{ .array = @intCast(name.len) });
}

fn type_written(holder: OdinView) ?OdinView {
    assert(holder.index() < holder.tree.count());

    const last = holder.children().last() orelse return null;
    const closes_a_list = last.kind() == .type and last.token_start() > holder.token_start();

    if (closes_a_list) {
        if (holder.token_kind(last.token_start() - 1) == .colon) return last;
    }

    return holder.child_first_of(.type);
}

fn untyped_applied(task: Task, untyped: *const Untyped) Operand {
    assert(task != .fold);
    assert(task != .read);
    if (untyped.family == .nil) assert(untyped.is_constant);

    const operand: Operand = .{ .untyped = untyped.* };
    const is_text = untyped.family == .string;

    return switch (task) {
        .address, .dereference, .field => .unknown,
        .default => .{ .typed = type_defaulted(&operand) },
        .fold, .read => unreachable,
        .index => if (is_text) .{ .typed = .of(&.{ .basic = .byte }) } else .unknown,
        .invert, .magnitude => .{ .untyped = .{
            .family = untyped.family,
            .is_constant = untyped.is_constant,
        } },
        .iterate => |position| if (is_text)
            .unknown
        else if (position == 0)
            .{ .typed = type_defaulted(&operand) }
        else
            .{ .typed = .of(&.{ .basic = .integer }) },
        .length => if (is_text)
            .{ .untyped = .{ .family = .integer, .is_constant = true } }
        else
            .unknown,
        .negate => .{ .untyped = .{
            .family = untyped.family,
            .is_constant = untyped.is_constant,
            .value = if (untyped.value) |value| -%value else null,
        } },
        .logical_not, .same => operand,
        .shift => if (untyped.family == .integer)
            .{ .untyped = .{ .family = .length, .is_constant = false } }
        else
            .unknown,
        .slice => if (is_text) .{ .typed = type_defaulted(&operand) } else .unknown,
    };
}

fn untyped_folded(fold: Fold, operands: *const [2]Untyped) Operand {
    const first = operands[0];
    const second = operands[1];

    if (first.family == .nil) assert(first.is_constant);
    if (second.family == .nil) assert(second.is_constant);

    const is_constant = fold != .choice and first.is_constant and second.is_constant;

    if (first.family == second.family) {
        if (first.family == .nil) return .{ .untyped = first };
        return .{ .untyped = .{ .family = first.family, .is_constant = is_constant } };
    }

    if (fold != .arithmetic) return .unknown;

    const float_first = first.family == .float and second.family == .integer;
    const float_second = first.family == .integer and second.family == .float;
    const is_float = float_first or float_second;
    if (!is_float) return .unknown;
    return .{ .untyped = .{ .family = .float, .is_constant = is_constant } };
}
