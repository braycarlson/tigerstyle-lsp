const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const rust_origins = @import("rust_origins.zig");
const scan = scylla.scan;
const Context = @import("context.zig");
const Positions = scylla.rust.Positions;
const RustResolver = @import("rust_resolver.zig");
const RustView = scylla.rust.View;
pub const Compared = struct { annotation: RustView, value: RustView };
pub const Held = struct { node: RustView, references: References = .{} };
pub const Passed = struct { annotation: RustView, coerces: bool, value: RustView };

const Base = struct {
    bound: ?Bound = null,
    dereference_count: u32 = 0,
    node: RustView,
    outer: References = .{},
};

const Borrow = struct { reaches_pointee: bool = false, references: References = .{} };

const Bound = union(enum) {
    annotation: RustView,
    iterated: RustView,
    matched: RustView,
    receiver: RustView,
    value: RustView,
};

const Converted = struct {
    references: References = .{},
    result: union(enum) { named: []const u8, viewed: RustView },

    const text_lent: Converted = .{
        .references = .{ .count = 1 },
        .result = .{ .named = unsized_name },
    };

    const text_owned: Converted = .{ .result = .{ .named = text_name } };
};

const Opened = union(enum) { matched: RustView, unwrapped: RustView };

pub const References = struct {
    count: u32 = 0,
    mutable: u32 = 0,

    pub fn equals(references: *const References, other: *const References) bool {
        assert(references.count <= references_max);
        assert(other.count <= references_max);

        if (references.count != other.count) return false;
        return references.mutable == other.mutable;
    }

    fn append(references: *References, mutable: bool) void {
        assert(references.count < references_max);

        references.mutable |= @as(u32, @intFromBool(mutable)) << @intCast(references.count);
        references.count += 1;
    }

    pub fn inner(references: *const References, dropped: u32) References {
        assert(dropped <= references.count);
        assert(references.count <= references_max);

        return .{
            .count = references.count - dropped,
            .mutable = references.mutable >> @intCast(dropped),
        };
    }

    fn is_mutable(references: *const References) bool {
        assert(references.count <= references_max);

        return references.mutable & 1 == 1;
    }

    fn merged(references: *const References) References {
        assert(references.count <= references_max);

        const every = (@as(u32, 1) << @intCast(references.count)) - 1;
        const is_mutable_throughout = references.count > 0 and references.mutable == every;

        return .{
            .count = @min(references.count, 1),
            .mutable = @intFromBool(is_mutable_throughout),
        };
    }

    pub fn outer(references: *const References, count: u32) References {
        assert(count <= references.count);
        assert(references.count <= references_max);

        const kept = (@as(u32, 1) << @intCast(count)) - 1;

        return .{ .count = count, .mutable = references.mutable & kept };
    }

    fn remove(references: *References) bool {
        assert(references.count <= references_max);

        if (references.count == 0) return false;

        references.* = references.inner(1);

        return true;
    }

    fn wrap(references: *References, around: *const References) void {
        assert(references.count + around.count <= references_max);

        references.mutable = around.mutable | references.mutable << @intCast(around.count);
        references.count += around.count;
    }
};

const Walk = struct {
    end: u32,
    index: u32,
    skipped: u32 = 0,

    fn of(node: RustView) Walk {
        assert(node.kind().is_node());

        return .{ .end = node.token_end(), .index = node.index() };
    }

    fn next(walk: *Walk, context: *const Context) ?RustView {
        const node_count = context.front.node_count();

        assert(walk.index <= node_count);
        assert(walk.skipped <= walk.end);

        for (walk.index..node_count) |node| {
            const view = context.view(@intCast(node)).rust;
            if (view.token_start() >= walk.end) return null;

            walk.index = @intCast(node + 1);

            if (view.token_start() < walk.skipped) continue;
            if (view.kind() != .lifetime) return view;

            walk.skipped = view.token_end();
        }

        return null;
    }
};

const arithmetic_operators = [_][]const u8{ "%", "&", "*", "+", "-", "/", "^", "|" };
const borrow_methods = [_][]const u8{ "as_deref", "as_ref", "iter" };
const borrow_mutable_methods = [_][]const u8{ "as_deref_mut", "as_mut", "iter_mut" };
const clone_methods = [_][]const u8{ "clone", "to_owned" };

const collection_names = [_][]const u8{
    "BTreeSet",
    "BinaryHeap",
    "HashSet",
    "LinkedList",
    "Option",
    "Vec",
    "VecDeque",
};

const drain_method = "drain";

const element_methods = [_][]const u8{
    "all",
    "any",
    "filter_map",
    "flat_map",
    "for_each",
    "map",
    "try_for_each",
};

const fold_methods = [_][]const u8{ "fold", "rfold", "try_fold", "try_rfold" };
const format_macro = "format";
const from_function = "from";
const list_name = "Vec";
const mutable_word = "mut";
const operands_max: u32 = 16;
const owned_method = "to_owned";
const owned_methods = [_][]const u8{ "ok", "take" };
const pattern_levels_max: u32 = 16;
const pointee_methods = [_][]const u8{ "as_deref", "as_deref_mut" };
const position_name = "usize";
const references_max: u32 = 31;

const same_element_methods = [_][]const u8{
    "chain",
    "cycle",
    "filter",
    "fuse",
    "inspect",
    "into_iter",
    "peekable",
    "rev",
    "skip",
    "skip_while",
    "step_by",
    "take",
    "take_while",
};

const self_name = "self";
const self_type_name = "Self";
const separator = ",";
const slice_method = "as_slice";
const slice_mutable_method = "as_mut_slice";
const steps_max: u32 = 8;

const text_lent_methods = [_][]const u8{
    "as_str",
    "trim",
    "trim_ascii",
    "trim_ascii_end",
    "trim_ascii_start",
    "trim_end",
    "trim_end_matches",
    "trim_left",
    "trim_left_matches",
    "trim_matches",
    "trim_right",
    "trim_right_matches",
    "trim_start",
    "trim_start_matches",
};

const text_name = "String";

const text_owned_methods = [_][]const u8{
    "repeat",
    "replace",
    "replacen",
    "to_ascii_lowercase",
    "to_ascii_uppercase",
    "to_lowercase",
    "to_owned",
    "to_string",
    "to_uppercase",
};

const unsized_name = "str";
const unsized_names = [_][]const u8{ "CStr", "OsStr", "Path", unsized_name };

pub fn annotated(resolver: *const RustResolver, annotation: RustView) Held {
    assert(resolver.is_ready);
    assert(annotation.kind().category() == .type);

    var held: Held = .{ .node = annotation };

    for (0..steps_max) |_| {
        switch (held.node.kind()) {
            .type_group, .type_paren => held.node = held.node.children().last() orelse break,
            .type_path => held.node = alias_followed(resolver, held.node) orelse break,
            .type_reference => {
                const referent = held.node.children().last() orelse break;

                held.references.append(is_mutable(resolver, referent));
                held.node = referent;
            },
            else => break,
        }
    }

    assert(held.references.count <= steps_max);

    return held;
}

pub fn declared_by(resolver: *const RustResolver, value: RustView) ?RustView {
    assert(value.kind().is_node());

    if (value.kind().category() == .type) return declared_by_type(resolver, value);

    const named = if (value.kind() == .expr_call)
        value.child_first() orelse return null
    else
        value;

    const written = resolver.path_named(named) orelse return null;
    if (std.mem.eql(u8, written.first(), self_type_name)) return declared_by_self(resolver, named);

    switch (resolver.resolve(&written)) {
        .declared => |binding| return resolver.holder_of(binding),
        .foreign, .module, .value => return null,
        .items => |items| {
            if (items.count != 1) return null;

            const node = items.held[0].node orelse return null;
            return resolver.context.view(node).rust.parent();
        },
        .member => |member| {
            if (resolver.variant_named(&member) == null) return null;
            return resolver.holder_of(member.binding);
        },
    }
}

pub fn dereferenced(resolver: *const RustResolver, reached: ?Held, count: u32) ?Held {
    assert(count <= steps_max);
    if (reached) |held| assert(held.references.count <= references_max);

    var held = reached orelse return null;

    for (0..count) |_| {
        if (held.references.remove()) continue;

        const pointee = pointee_of(resolver, held.node) orelse return null;

        held = annotated(resolver, pointee);
    }

    return held;
}

pub fn has_type(resolver: *const RustResolver, passed: *const Passed) bool {
    assert(resolver.is_ready);
    assert(passed.annotation.kind().category() == .type);

    const base = base_of(resolver, passed.value) orelse return false;
    const wanted = annotated(resolver, passed.annotation);

    if (converted(resolver, &base)) |*made| {
        if (is_converted(resolver, &wanted, made)) return true;
        return passed.coerces and coerces_to_text(resolver, &wanted, made);
    }

    const held = held_from(resolver, &base) orelse return false;

    if (held.references.equals(&wanted.references)) {
        const compared: Compared = .{ .annotation = wanted.node, .value = held.node };
        if (is_same_type(resolver, &compared)) return true;
    }

    return if (passed.coerces)
        is_coerced(resolver, .{ .held = &held, .wanted = &wanted })
    else
        false;
}

pub fn held_by(resolver: *const RustResolver, value: RustView) ?Held {
    assert(resolver.is_ready);
    assert(value.kind().is_node());

    const base = base_of(resolver, value) orelse return null;
    return held_from(resolver, &base);
}

pub fn is_parameter(resolver: *const RustResolver, annotation: RustView) bool {
    assert(resolver.is_ready);
    assert(annotation.kind().category() == .type);

    return switch (rust_origins.typed_by(resolver, annotation)) {
        .foreign, .other, .record => false,
        .parameter => true,
    };
}

pub fn is_same_annotation(resolver: *const RustResolver, compared: *const Compared) bool {
    assert(compared.annotation.kind().category() == .type);
    assert(compared.value.kind().category() == .type);

    const wanted = annotated(resolver, compared.annotation);
    const held = annotated(resolver, compared.value);
    if (!held.references.equals(&wanted.references)) return false;
    return is_same_type(resolver, &.{ .annotation = wanted.node, .value = held.node });
}

pub fn is_same_type(resolver: *const RustResolver, compared: *const Compared) bool {
    assert(compared.annotation.kind().category() == .type);
    assert(compared.value.kind().is_node());

    if (compared.annotation.index() == compared.value.index()) return true;

    if (declared_by(resolver, compared.value)) |declared| {
        if (declared_by_type(resolver, compared.annotation)) |wanted| {
            if (declared.index() != wanted.index()) return false;
            if (!has_parameters(wanted)) return true;
        }
    }

    if (compared.value.kind().category() != .type) return false;

    if (is_spelled_alike(resolver, compared)) return true;

    const written = name_plain(resolver, compared.annotation) orelse return false;
    const held = name_plain(resolver, compared.value) orelse return false;
    return resolver.is_same_name(.{ .left = &written, .right = &held });
}

pub fn name_of(resolver: *const RustResolver, node: RustView) ?[]const u8 {
    assert(resolver.is_ready);
    assert(node.kind().is_node());

    if (node.kind().category() != .type) {
        const declared = declared_by(resolver, node) orelse return null;
        const ident = declared.child_first_of(.ident) orelse return null;
        return ident.text(resolver.context.source);
    }

    if (node.kind() != .type_path) return null;
    if (is_parameter(resolver, node)) return null;

    const path = resolver.path_named(node) orelse return null;
    return path.last();
}

pub fn received(resolver: *const RustResolver, receiver: RustView) ?Held {
    assert(receiver.kind() == .receiver);

    const annotation = RustResolver.child_typed(receiver) orelse return null;
    const written = annotated(resolver, annotation);
    const name = written.node.text(resolver.context.source);
    if (!std.mem.eql(u8, name, self_name)) return written;

    const implementor = resolver.implementor_at(receiver.span().offset) orelse return null;
    var held = annotated(resolver, implementor);

    held.references.wrap(&written.references);

    return held;
}

fn alias_followed(resolver: *const RustResolver, annotation: RustView) ?RustView {
    assert(annotation.kind() == .type_path);

    const aliased = rust_origins.aliased_by(resolver, annotation) orelse return null;
    const holder = aliased.parent() orelse return null;

    assert(aliased.index() > holder.index());

    if (holder.kind() == .item_impl) return aliased;
    return if (has_parameters(holder)) null else aliased;
}

fn base_of(resolver: *const RustResolver, value: RustView) ?Base {
    assert(value.kind().is_node());

    var base: Base = .{ .node = value };

    for (0..steps_max) |_| {
        const node = base.node;

        switch (node.kind()) {
            .expr_group, .expr_paren => base.node = node.children().last() orelse return null,
            .expr_path => {
                const bound = bound_by(resolver, node) orelse return base;

                if (bound != .value) {
                    base.bound = bound;

                    return base;
                }

                base.node = bound.value;
            },
            .expr_reference => {
                const referent = node.children().last() orelse return null;

                if (base.dereference_count > 0) {
                    base.dereference_count -= 1;
                } else {
                    base.outer.append(is_mutable(resolver, referent));
                }

                base.node = referent;
            },
            .expr_unary => {
                if (!std.mem.startsWith(u8, node.text(resolver.context.source), "*")) return null;

                base.dereference_count += 1;
                base.node = node.child_first() orelse return null;
            },
            else => return base,
        }
    }

    return null;
}

fn borrow_around(base: *const Base, borrow: *const Borrow) ?Borrow {
    assert(base.node.kind() == .expr_method_call);
    assert(borrow.references.count <= 1);

    if (base.outer.count == 0) return borrow.*;
    if (borrow.references.count > 0) return null;
    return .{ .references = base.outer.merged() };
}

fn borrow_by_method(resolver: *const RustResolver, call: RustView) ?Borrow {
    assert(call.kind() == .expr_method_call);

    const name = method_name(resolver, call);
    if (std.mem.eql(u8, name, drain_method)) return .{};

    if (scan.word_in(&owned_methods, name)) {
        return if (call.children().count() == 2) .{} else null;
    }

    const is_mutable_borrow = scan.word_in(&borrow_mutable_methods, name);

    if (!is_mutable_borrow) {
        if (!scan.word_in(&borrow_methods, name)) return null;
    }

    var borrow: Borrow = .{ .reaches_pointee = scan.word_in(&pointee_methods, name) };

    borrow.references.append(is_mutable_borrow);

    return borrow;
}

fn borrow_of(resolver: *const RustResolver, matched: RustView) ?Borrow {
    assert(resolver.is_ready);
    assert(matched.kind().is_node());

    const base = base_of(resolver, matched) orelse return null;

    if (base.node.kind() == .expr_method_call) {
        if (borrow_by_method(resolver, base.node)) |*borrow| return borrow_around(&base, borrow);
    }

    const lent = base.outer.merged();
    if (lent.count > lent.mutable) return .{ .references = lent };

    const held = held_plainly(resolver, &base) orelse return null;
    return .{ .references = held.references.merged() };
}

fn borrow_unwrapped(resolver: *const RustResolver, receiver: RustView) ?Borrow {
    assert(resolver.is_ready);
    assert(receiver.kind().is_node());

    const base = base_of(resolver, receiver) orelse return null;

    if (base.node.kind() == .expr_method_call) {
        if (borrow_by_method(resolver, base.node)) |borrow| return borrow;
    }

    return if (held_plainly(resolver, &base) == null) null else .{};
}

fn borrowed(resolver: *const RustResolver, annotation: RustView, borrow: *const Borrow) ?Held {
    assert(annotation.kind().category() == .type);
    assert(borrow.references.count <= 1);

    const reached = if (borrow.reaches_pointee)
        pointee_of(resolver, annotation) orelse return null
    else
        annotation;

    var held = annotated(resolver, reached);

    held.references.wrap(&borrow.references);

    return held;
}

fn bound_by(resolver: *const RustResolver, name: RustView) ?Bound {
    assert(name.kind() == .expr_path);

    const path = resolver.path_named(name) orelse return null;
    if (path.count != 1) return null;

    const bindings = resolver.context.front.bindings();
    const span = resolver.context.tokens[path.start].span();
    const reference = bindings.reference_bound_named(span) orelse return null;

    const binding = switch (bindings.reference_at(reference).resolution) {
        .bound => |bound| bound,
        else => return null,
    };

    if (std.mem.eql(u8, resolver.name_of(binding), self_name)) {
        return .{ .receiver = receiver_of(resolver, binding) orelse return null };
    }

    const pattern = resolver.holder_of(binding) orelse return null;
    if (pattern.kind() != .pat_ident) return null;
    if (pattern.holds(.ref_keyword)) return null;

    const holder = pattern.parent() orelse return null;

    return switch (holder.kind()) {
        .expr_closure => .{ .iterated = iterated_by(resolver, &.{
            .closure = holder,
            .pattern = pattern,
        }) orelse return null },
        .expr_for_loop => .{ .iterated = resolver.sibling_after(pattern) orelse return null },
        .local => .{ .value = resolver.sibling_after(pattern) orelse return null },
        .pat_type => .{ .annotation = RustResolver.child_typed(holder) orelse return null },
        else => .{ .matched = matched_by(resolver, pattern) orelse return null },
    };
}

fn calculated(resolver: *const RustResolver, value: RustView) ?Held {
    assert(resolver.is_ready);
    assert(value.kind() == .expr_binary);

    var count: u32 = 1;
    var found: ?Held = null;
    var pending: [operands_max]RustView = undefined;

    pending[0] = value;

    for (0..operands_max * 2) |_| {
        if (count == 0) return found;

        count -= 1;

        const operand = pending[count];
        const base = base_of(resolver, operand) orelse return null;
        if (base.node.kind() == .expr_lit) continue;

        if (base.node.kind() == .expr_binary) {
            if (count + 2 > operands_max) return null;
            if (!is_arithmetic(resolver, base.node)) return null;

            pending[count] = base.node.child_first() orelse return null;
            pending[count + 1] = base.node.children().last() orelse return null;
            count += 2;

            continue;
        }

        const reached = value_reached(resolver, operand) orelse return null;
        const held = owned(resolver, &reached) orelse return null;
        if (!is_number(resolver, held.node)) return null;

        const known = found orelse held;

        const is_shared = is_same_type(resolver, &.{
            .annotation = known.node,
            .value = held.node,
        });

        if (!is_shared) return null;

        found = known;
    }

    return null;
}

fn cloned(resolver: *const RustResolver, held: *const Held) ?Held {
    assert(resolver.is_ready);
    assert(held.references.count <= references_max);

    if (!is_sized(resolver, held.node)) return null;

    var result = held.*;

    for (0..held.references.count) |_| {
        const inner = result.references.inner(1);

        if (result.references.is_mutable()) {
            result.references = inner;

            continue;
        }

        if (!inner.is_mutable()) result.references = inner;

        break;
    }

    return result;
}

fn cloned_by(resolver: *const RustResolver, base: *const Base) ?RustView {
    assert(base.node.kind().is_node());

    if (base.node.kind() != .expr_method_call) return null;
    if (!scan.word_in(&clone_methods, method_name(resolver, base.node))) return null;
    if (base.node.children().count() != 2) return null;
    return base.node.child_first();
}

fn coerces_to_text(
    resolver: *const RustResolver,
    wanted: *const Held,
    made: *const Converted,
) bool {
    assert(resolver.is_ready);
    assert(wanted.references.count <= references_max);

    if (made.references.count == 0) return false;
    if (made.result != .named) return false;
    if (wanted.references.count != 1) return false;
    if (wanted.references.mutable > 0) return false;
    return is_library_type(resolver, wanted.node, unsized_name);
}

fn collected(resolver: *const RustResolver, base: *const Base) ?Held {
    assert(resolver.is_ready);
    assert(base.node.kind().is_node());

    if (cloned_by(resolver, base)) |receiver| {
        const held = value_typed(resolver, receiver) orelse return null;
        return cloned(resolver, &held);
    }

    const receiver = sliced_by(base) orelse return typed(resolver, base);
    const held = value_typed(resolver, receiver) orelse return null;
    return owned(resolver, &held) orelse sliced(resolver, &held);
}

fn computed(resolver: *const RustResolver, value: RustView) ?Held {
    assert(value.kind().is_node());

    switch (value.kind()) {
        .expr_call, .expr_field, .expr_method_call, .expr_path, .expr_struct => {},
        .expr_cast => {
            const target = value.children().last() orelse return null;
            return if (target.kind().category() == .type) annotated(resolver, target) else null;
        },
        else => return null,
    }

    if (result_of(resolver, value)) |result| return annotated(resolver, result);
    if (value.kind() == .expr_field) return null;
    if (value.kind() == .expr_method_call) return null;
    if (declared_by(resolver, value) == null) return null;
    return .{ .node = value };
}

fn converted(resolver: *const RustResolver, base: *const Base) ?Converted {
    assert(resolver.is_ready);
    assert(base.node.kind().is_node());

    if (base.bound != null) return null;
    if (base.dereference_count > 0) return null;

    var made = converted_by(resolver, base) orelse return null;

    made.references.wrap(&base.outer);

    return made;
}

fn converted_by(resolver: *const RustResolver, base: *const Base) ?Converted {
    const node = base.node;

    assert(base.bound == null);
    assert(base.dereference_count == 0);

    switch (node.kind()) {
        .expr_call => return if (makes_a_string(resolver, node)) .text_owned else null,
        .expr_index => {
            const receiver = sliced_by(base) orelse return null;
            const held = value_reached(resolver, receiver) orelse return null;
            const collection = owned(resolver, &held) orelse return null;
            return .{ .result = .{ .viewed = collection.node } };
        },
        .expr_lit => return if (is_text_literal(resolver, node)) .text_lent else null,
        .expr_macro => return if (is_formatted(resolver, node)) .text_owned else null,
        .expr_method_call => return converted_by_method(resolver, node),
        else => return null,
    }
}

fn converted_by_method(resolver: *const RustResolver, call: RustView) ?Converted {
    assert(call.kind() == .expr_method_call);

    const name = method_name(resolver, call);
    const receiver = call.child_first() orelse return null;
    const lends_text = scan.word_in(&text_lent_methods, name);
    const makes_text = lends_text or scan.word_in(&text_owned_methods, name);

    if (makes_text) {
        const reference_count = text_references(resolver, receiver) orelse return null;
        const drops_a_reference = reference_count > 1 and std.mem.eql(u8, name, owned_method);
        if (drops_a_reference) return null;
        return if (lends_text) .text_lent else .text_owned;
    }

    const is_mutable_view = std.mem.eql(u8, name, slice_mutable_method);

    if (!is_mutable_view) {
        if (!std.mem.eql(u8, name, slice_method)) return null;
    }

    const held = value_reached(resolver, receiver) orelse return null;
    const collection = owned(resolver, &held) orelse return null;
    var view: Converted = .{ .result = .{ .viewed = collection.node } };

    view.references.append(is_mutable_view);

    return view;
}

fn declared_by_self(resolver: *const RustResolver, named: RustView) ?RustView {
    assert(named.kind().is_node());

    const written = resolver.path_named(named) orelse return null;
    const owner = resolver.implementor_at(named.span().offset) orelse return null;
    if (written.count == 1) return declared_by_type(resolver, owner);

    const path = resolver.path_named(owner) orelse return null;

    switch (resolver.resolve(&path)) {
        .declared => |binding| {
            const variant: RustResolver.Member = .{ .binding = binding, .name = written.last() };
            if (resolver.variant_named(&variant) == null) return null;
            return resolver.holder_of(binding);
        },
        .foreign, .items, .member, .module, .value => return null,
    }
}

fn declared_by_type(resolver: *const RustResolver, annotation: RustView) ?RustView {
    assert(annotation.kind().category() == .type);

    const other = switch (rust_origins.typed_by(resolver, annotation)) {
        .foreign, .parameter => return null,
        .other => |other| other,
        .record => |record| return record.fields.parent(),
    };

    if (other.kind() != .type_path) return null;

    const path = resolver.path_named(other) orelse return null;

    return switch (resolver.resolve(&path)) {
        .declared => |binding| resolver.holder_of(binding),
        .foreign, .items, .member, .module, .value => null,
    };
}

fn element_of(resolver: *const RustResolver, iterated: RustView) ?Held {
    assert(iterated.kind().is_node());

    var current = iterated;

    for (0..steps_max) |_| {
        const base = base_of(resolver, current) orelse return null;
        if (base.dereference_count > 0) return null;

        if (base.node.kind() == .expr_method_call) {
            const receiver = base.node.child_first() orelse return null;

            if (borrow_by_method(resolver, base.node)) |*method_borrow| {
                const borrow = borrow_around(&base, method_borrow) orelse return null;
                const lent = base_of(resolver, receiver) orelse return null;
                const collection = collected(resolver, &lent) orelse return null;
                const element = items_of(resolver, collection.node) orelse return null;
                return borrowed(resolver, element, &borrow);
            }

            if (scan.word_in(&same_element_methods, method_name(resolver, base.node))) {
                current = receiver;

                continue;
            }
        }

        var collection = collected(resolver, &base) orelse return null;

        collection.references.wrap(&base.outer);

        const element = items_of(resolver, collection.node) orelse return null;
        return borrowed(resolver, element, &.{ .references = collection.references.merged() });
    }

    return null;
}

fn has_parameters(declared: RustView) bool {
    assert(declared.kind().is_node());

    const generics = declared.child_first_of(.generics) orelse return false;
    if (generics.child_first_of(.type_param) != null) return true;
    return generics.child_first_of(.const_param) != null;
}

fn held_from(resolver: *const RustResolver, base: *const Base) ?Held {
    assert(resolver.is_ready);
    assert(base.node.kind().is_node());

    return surfaced(resolver, base, reached_from(resolver, base));
}

fn held_plainly(resolver: *const RustResolver, base: *const Base) ?Held {
    assert(resolver.is_ready);
    assert(base.node.kind().is_node());

    const receiver = cloned_by(resolver, base) orelse {
        return surfaced(resolver, base, settled(resolver, base));
    };

    const lent = base_of(resolver, receiver) orelse return null;
    const held = surfaced(resolver, &lent, settled(resolver, &lent)) orelse return null;
    return surfaced(resolver, base, cloned(resolver, &held));
}

fn holds_same_tokens(
    context: *const Context,
    options: *const struct { other: RustView, view: RustView },
) bool {
    assert(options.view.kind() == options.other.kind());
    assert(options.view.kind().is_node());

    var positions = options.view.positions();
    var others = options.other.positions();

    for (0..positions.remaining + 1) |_| {
        const first = token_next(context, &positions) orelse {
            return token_next(context, &others) == null;
        };

        const second = token_next(context, &others) orelse return false;
        if (!std.mem.eql(u8, first, second)) return false;
    }

    return false;
}

fn indexed(resolver: *const RustResolver, held: *const Held) ?Held {
    assert(resolver.is_ready);
    assert(held.references.count <= references_max);

    const annotation = items_of(resolver, held.node) orelse return null;
    return annotated(resolver, annotation);
}

fn indexed_by(resolver: *const RustResolver, base: *const Base) ?RustView {
    assert(base.node.kind().is_node());

    if (base.node.kind() != .expr_index) return null;

    const index = base.node.children().last() orelse return null;
    if (!is_position(resolver, index)) return null;
    return base.node.child_first();
}

fn is_arithmetic(resolver: *const RustResolver, value: RustView) bool {
    const context = resolver.context;

    assert(value.kind() == .expr_binary);

    var positions = value.positions();
    const position = positions.next() orelse return false;
    if (positions.next() != null) return false;

    const operator = context.span_text(context.front_token(position).span());
    return scan.word_in(&arithmetic_operators, operator);
}

fn is_array(resolver: *const RustResolver, node: RustView) bool {
    assert(resolver.is_ready);
    assert(node.kind().is_node());

    if (node.kind().category() != .type) return false;
    return rust_origins.typed_by(resolver, node).node().kind() == .type_array;
}

fn is_coerced(
    resolver: *const RustResolver,
    options: struct { held: *const Held, wanted: *const Held },
) bool {
    assert(resolver.is_ready);
    assert(options.wanted.references.count <= references_max);

    if (options.wanted.references.count == 0) return false;
    if (options.held.references.count < options.wanted.references.count) return false;

    const dropped = options.held.references.count - options.wanted.references.count;
    const inner = options.held.references.inner(dropped + 1);
    if (!inner.equals(&options.wanted.references.inner(1))) return false;

    if (options.wanted.references.outer(1).mutable > 0) {
        const lent = options.held.references.outer(dropped + 1).merged();
        if (lent.mutable == 0) return false;
    }

    const compared: Compared = .{ .annotation = options.wanted.node, .value = options.held.node };
    if (is_same_type(resolver, &compared)) return true;
    if (options.wanted.references.count > 1) return false;

    if (dropped > 0) {
        if (is_array(resolver, options.held.node)) return false;
    }

    return is_dereferenced(resolver, &compared);
}

fn is_converted(resolver: *const RustResolver, wanted: *const Held, made: *const Converted) bool {
    assert(resolver.is_ready);
    assert(wanted.node.kind().category() == .type);

    if (!made.references.equals(&wanted.references)) return false;

    return switch (made.result) {
        .named => |name| is_library_type(resolver, wanted.node, name),
        .viewed => |collection| is_viewed(resolver, &.{
            .annotation = wanted.node,
            .value = collection,
        }),
    };
}

fn is_dereferenced(resolver: *const RustResolver, compared: *const Compared) bool {
    assert(resolver.is_ready);
    assert(compared.annotation.kind().category() == .type);

    if (is_viewed(resolver, compared)) return true;

    var current = compared.value;

    for (0..steps_max) |_| {
        const pointee = pointee_of(resolver, current) orelse return false;
        const held = annotated(resolver, pointee);
        const reached: Compared = .{ .annotation = compared.annotation, .value = held.node };
        if (held.references.count > 0) return false;
        if (is_same_type(resolver, &reached)) return true;
        if (is_array(resolver, held.node)) return false;
        if (is_viewed(resolver, &reached)) return true;

        current = held.node;
    }

    return false;
}

fn is_formatted(resolver: *const RustResolver, value: RustView) bool {
    assert(resolver.is_ready);
    assert(value.kind() == .expr_macro);

    const macro = value.child_first_of(.macro) orelse return false;
    const path = resolver.path_named(macro) orelse return false;
    if (!std.mem.eql(u8, path.last(), format_macro)) return false;
    if (path.count > 1) return resolver.is_library_name(&path);

    const span = resolver.context.tokens[path.start].span();
    return resolver.context.front.bindings().reference_bound_named(span) == null;
}

fn is_library_type(resolver: *const RustResolver, node: RustView, name: []const u8) bool {
    assert(name.len > 0);

    if (node.kind().category() != .type) return false;

    return switch (rust_origins.typed_by(resolver, node)) {
        .foreign => |*foreign| blk: {
            if (!std.mem.eql(u8, foreign.path.last(), name)) break :blk false;
            break :blk resolver.is_library_name(&foreign.path);
        },
        .other, .parameter, .record => false,
    };
}

fn is_mutable(resolver: *const RustResolver, referent: RustView) bool {
    assert(referent.kind().is_node());

    const context = resolver.context;
    const before = context.significant_before(referent.token_start()) orelse return false;
    return std.mem.eql(u8, context.text(context.tokens[before]), mutable_word);
}

fn is_number(resolver: *const RustResolver, node: RustView) bool {
    assert(resolver.is_ready);
    assert(node.kind().is_node());

    if (node.kind().category() != .type) return false;

    switch (rust_origins.typed_by(resolver, node)) {
        .foreign => |foreign| {
            if (foreign.path.count != 1) return false;

            const names = resolver.context.grammar.primitive_types;
            return scan.word_listed(names, foreign.path.last());
        },
        .other, .parameter, .record => return false,
    }
}

fn is_position(resolver: *const RustResolver, index: RustView) bool {
    assert(index.kind().is_node());

    const base = base_of(resolver, index) orelse return false;

    const bound = base.bound orelse return switch (base.node.kind()) {
        .expr_binary, .expr_lit => true,
        else => false,
    };

    switch (bound) {
        .annotation => |annotation| {
            const named = rust_origins.typed_by(resolver, annotation).node();
            return std.mem.eql(u8, named.text(resolver.context.source), position_name);
        },
        .iterated => |iterated| {
            const walked = base_of(resolver, iterated) orelse return false;
            return walked.node.kind() == .expr_range;
        },
        .matched, .receiver, .value => return false,
    }
}

fn is_sized(resolver: *const RustResolver, value: RustView) bool {
    assert(value.kind().is_node());

    if (value.kind().category() != .type) return true;

    return switch (rust_origins.typed_by(resolver, value)) {
        .foreign => |foreign| !scan.word_in(&unsized_names, foreign.path.last()),
        .other => |other| switch (other.kind()) {
            .type_array, .type_path, .type_tuple => true,
            else => false,
        },
        .parameter => false,
        .record => true,
    };
}

fn is_spelled_alike(resolver: *const RustResolver, compared: *const Compared) bool {
    const context = resolver.context;
    const node_count = context.front.node_count();
    var names: Walk = .of(compared.annotation);
    var others: Walk = .of(compared.value);

    assert(compared.annotation.kind().category() == .type);
    assert(compared.value.kind().category() == .type);

    for (0..node_count) |_| {
        const written = names.next(context) orelse return others.next(context) == null;
        const other = others.next(context) orelse return false;
        if (written.kind() != other.kind()) return false;
        if (!holds_same_tokens(context, &.{ .other = other, .view = written })) return false;
        if (written.kind() != .path) continue;

        const path = resolver.path_spelled(written) orelse return false;
        const held = resolver.path_spelled(other) orelse return false;
        if (!resolver.is_same_name(.{ .left = &path, .right = &held })) return false;
    }

    return false;
}

fn is_text(resolver: *const RustResolver, node: RustView) bool {
    assert(node.kind().is_node());

    if (is_library_type(resolver, node, unsized_name)) return true;
    return is_library_type(resolver, node, text_name);
}

fn is_text_literal(resolver: *const RustResolver, literal: RustView) bool {
    assert(literal.kind() == .expr_lit);

    const spelled = literal.text(resolver.context.source);

    assert(spelled.len > 0);

    return spelled[0] == '"' or spelled[0] == 'r';
}

fn is_viewed(resolver: *const RustResolver, compared: *const Compared) bool {
    assert(resolver.is_ready);
    assert(compared.annotation.kind().category() == .type);

    if (is_library_type(resolver, compared.annotation, unsized_name)) {
        return is_library_type(resolver, compared.value, text_name);
    }

    if (compared.annotation.kind() != .type_slice) return false;
    if (compared.value.kind().category() != .type) return false;

    const collection = rust_origins.typed_by(resolver, compared.value).node();
    const wanted = RustResolver.child_typed(compared.annotation) orelse return false;

    const item = if (collection.kind() == .type_array)
        RustResolver.child_typed(collection)
    else if (is_library_type(resolver, collection, list_name))
        rust_origins.argument_at(collection, 0)
    else
        null;

    const held = item orelse return false;
    return is_same_annotation(resolver, &.{ .annotation = wanted, .value = held });
}

fn items_of(resolver: *const RustResolver, collection: RustView) ?RustView {
    if (collection.kind().category() != .type) return null;

    var current = collection;

    for (0..steps_max) |_| {
        switch (rust_origins.typed_by(resolver, current)) {
            .foreign => |foreign| {
                const is_collection = scan.word_in(&collection_names, foreign.path.last());
                if (is_collection) return rust_origins.argument_at(foreign.node, 0);

                current = pointee_of(resolver, current) orelse return null;
            },
            .other => |other| return switch (other.kind()) {
                .type_array, .type_slice => RustResolver.child_typed(other),
                else => null,
            },
            .parameter, .record => return null,
        }
    }

    return null;
}

fn iterated_by(
    resolver: *const RustResolver,
    options: *const struct { closure: RustView, pattern: RustView },
) ?RustView {
    assert(options.closure.kind() == .expr_closure);
    assert(options.pattern.index() > options.closure.index());

    const call = options.closure.parent() orelse return null;
    if (call.kind() != .expr_method_call) return null;

    const first = options.closure.child_first() orelse return null;
    const name = method_name(resolver, call);

    const takes_an_element = if (first.index() == options.pattern.index())
        scan.word_in(&element_methods, name)
    else
        scan.word_in(&fold_methods, name);

    if (!takes_an_element) return null;
    return call.child_first();
}

fn makes_a_string(resolver: *const RustResolver, call: RustView) bool {
    assert(call.kind() == .expr_call);

    const callee = call.child_first() orelse return false;
    if (callee.kind() != .expr_path) return false;

    var path = resolver.path_named(callee) orelse return false;
    if (path.count < 2) return false;
    if (!std.mem.eql(u8, path.last(), from_function)) return false;

    path.count -= 1;

    switch (resolver.resolve(&path)) {
        .foreign => |*foreign| {
            if (!std.mem.eql(u8, foreign.last(), text_name)) return false;
            return resolver.is_library_name(foreign);
        },
        .declared, .items, .member, .module, .value => return false,
    }
}

fn matched_by(resolver: *const RustResolver, pattern: RustView) ?RustView {
    assert(pattern.kind() == .pat_ident);

    var current = pattern;

    for (0..pattern_levels_max) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .arm => {
                const matched = parent.parent() orelse return null;
                return matched.child_first();
            },
            .expr_let, .local => return resolver.sibling_after(current),
            .field_pat,
            .pat_ident,
            .pat_or,
            .pat_paren,
            .pat_struct,
            .pat_tuple,
            .pat_tuple_struct,
            => current = parent,
            else => return null,
        }
    }

    return null;
}

fn method_name(resolver: *const RustResolver, call: RustView) []const u8 {
    assert(call.kind() == .expr_method_call);

    const name = call.child_first_of(.ident) orelse return "";
    return name.text(resolver.context.source);
}

fn name_plain(resolver: *const RustResolver, annotation: RustView) ?RustResolver.Path {
    assert(annotation.kind().category() == .type);

    if (annotation.kind() != .type_path) return null;

    const path = annotation.child_first_of(.path) orelse return null;
    var segments = path.children_of(.path_segment);

    for (0..segments.remaining) |_| {
        const segment = segments.next() orelse break;
        if (segment.children().count() != 1) return null;
    }

    return resolver.path_spelled(path);
}

fn opened_by(resolver: *const RustResolver, base: *const Base) ?Opened {
    assert(base.node.kind().is_node());

    if (base.bound) |bound| {
        return if (bound == .matched) .{ .matched = bound.matched } else null;
    }

    switch (base.node.kind()) {
        .expr_method_call => {
            if (!rust_origins.unwraps(method_name(resolver, base.node))) return null;
        },
        .expr_try => {},
        else => return null,
    }

    return .{ .unwrapped = base.node.child_first() orelse return null };
}

fn owned(resolver: *const RustResolver, held: *const Held) ?Held {
    assert(resolver.is_ready);
    assert(held.references.count <= references_max);

    if (!is_sized(resolver, held.node)) return null;
    return .{ .node = held.node };
}

fn pointee_of(resolver: *const RustResolver, annotation: RustView) ?RustView {
    if (annotation.kind().category() != .type) return null;

    return switch (rust_origins.typed_by(resolver, annotation)) {
        .foreign => |foreign| foreign.pointee(),
        .other, .parameter, .record => null,
    };
}

fn reached_by(resolver: *const RustResolver, base: *const Base) ?Held {
    assert(base.node.kind().is_node());

    const bound = base.bound orelse return typed(resolver, base);
    return if (bound == .iterated) element_of(resolver, bound.iterated) else typed(resolver, base);
}

fn reached_from(resolver: *const RustResolver, base: *const Base) ?Held {
    assert(resolver.is_ready);
    assert(base.node.kind().is_node());

    if (base.node.kind() == .expr_binary) return calculated(resolver, base.node);

    if (cloned_by(resolver, base)) |receiver| {
        const held = value_reached(resolver, receiver) orelse return null;
        return cloned(resolver, &held);
    }

    if (indexed_by(resolver, base)) |receiver| {
        const held = value_reached(resolver, receiver) orelse return null;
        return indexed(resolver, &held);
    }

    if (sliced_by(base)) |receiver| {
        const held = value_reached(resolver, receiver) orelse return null;
        return sliced(resolver, &held);
    }

    return reached_by(resolver, base);
}

fn receiver_of(resolver: *const RustResolver, binding: u32) ?RustView {
    assert(std.mem.eql(u8, resolver.name_of(binding), self_name));

    var current = resolver.context.view(resolver.node_of(binding)).rust;

    for (0..steps_max) |_| {
        if (current.kind() == .receiver) return current;

        current = current.parent() orelse return null;
    }

    return null;
}

fn result_of(resolver: *const RustResolver, value: RustView) ?RustView {
    assert(value.kind().is_node());

    switch (value.kind()) {
        .expr_call => {
            const callee = value.child_first() orelse return null;
            if (callee.kind() != .expr_path) return null;

            var path = resolver.path_named(callee) orelse return null;

            path.space = .value;

            const is_own = std.mem.eql(u8, path.first(), self_type_name);

            if (!is_own) {
                switch (resolver.resolve(&path)) {
                    .member, .value => {},
                    .declared, .foreign, .items, .module => return null,
                }
            }
        },
        .expr_field => {},
        .expr_method_call => {
            const name = method_name(resolver, value);
            if (rust_origins.adapts(name)) return null;
            if (rust_origins.unwraps(name)) return null;
        },
        else => return null,
    }

    return type_reached(resolver, value);
}

fn settled(resolver: *const RustResolver, base: *const Base) ?Held {
    assert(base.node.kind().is_node());

    const bound = base.bound orelse return computed(resolver, base.node);

    return switch (bound) {
        .annotation => |annotation| annotated(resolver, annotation),
        .iterated, .matched, .value => null,
        .receiver => |receiver| received(resolver, receiver),
    };
}

fn sliced(resolver: *const RustResolver, held: *const Held) ?Held {
    assert(resolver.is_ready);
    assert(held.references.count <= references_max);

    if (held.node.kind().category() != .type) return null;

    const is_slice = switch (rust_origins.typed_by(resolver, held.node)) {
        .foreign => |foreign| std.mem.eql(u8, foreign.path.last(), unsized_name),
        .other => |other| other.kind() == .type_slice,
        .parameter, .record => false,
    };

    return if (is_slice) .{ .node = held.node } else null;
}

fn sliced_by(base: *const Base) ?RustView {
    assert(base.node.kind().is_node());

    if (base.node.kind() != .expr_index) return null;

    const index = base.node.children().last() orelse return null;
    if (index.kind() != .expr_range) return null;
    return base.node.child_first();
}

fn surfaced(resolver: *const RustResolver, base: *const Base, reached: ?Held) ?Held {
    assert(base.outer.count <= references_max);
    if (reached) |held| assert(held.references.count <= references_max);

    var held = dereferenced(resolver, reached, base.dereference_count) orelse return null;

    held.references.wrap(&base.outer);

    return held;
}

fn text_references(resolver: *const RustResolver, value: RustView) ?u32 {
    assert(resolver.is_ready);
    assert(value.kind().is_node());

    const base = base_of(resolver, value) orelse return null;

    if (base.node.kind() == .expr_lit) {
        if (base.dereference_count > 0) return null;
        if (!is_text_literal(resolver, base.node)) return null;

        const reference_count = base.outer.count + 1;

        assert(reference_count <= references_max);

        return reference_count;
    }

    const held = held_from(resolver, &base) orelse return null;
    if (!is_text(resolver, held.node)) return null;

    assert(held.references.count <= references_max);

    return held.references.count;
}

fn token_next(context: *const Context, positions: *Positions) ?[]const u8 {
    assert(positions.limit <= positions.raw.len);
    assert(positions.remaining <= positions.raw.len);

    for (0..positions.remaining + 1) |_| {
        const position = positions.next() orelse return null;
        const text = context.span_text(context.front_token(position).span());
        if (!std.mem.eql(u8, text, separator)) return text;
    }

    return null;
}

fn type_reached(resolver: *const RustResolver, value: RustView) ?RustView {
    assert(value.kind().is_node());

    const origin = rust_origins.origin_of(resolver, value) orelse return null;
    return origin.type_exact(resolver);
}

fn typed(resolver: *const RustResolver, base: *const Base) ?Held {
    assert(base.node.kind().is_node());

    const opened = opened_by(resolver, base) orelse return settled(resolver, base);
    const annotation = type_reached(resolver, base.node) orelse return null;

    const borrow = switch (opened) {
        .matched => |matched| borrow_of(resolver, matched) orelse return null,
        .unwrapped => |receiver| borrow_unwrapped(resolver, receiver) orelse return null,
    };

    return borrowed(resolver, annotation, &borrow);
}

fn value_reached(resolver: *const RustResolver, value: RustView) ?Held {
    assert(resolver.is_ready);
    assert(value.kind().is_node());

    const base = base_of(resolver, value) orelse return null;
    return surfaced(resolver, &base, reached_by(resolver, &base));
}

fn value_typed(resolver: *const RustResolver, value: RustView) ?Held {
    assert(resolver.is_ready);
    assert(value.kind().is_node());

    const base = base_of(resolver, value) orelse return null;
    return surfaced(resolver, &base, typed(resolver, &base));
}
