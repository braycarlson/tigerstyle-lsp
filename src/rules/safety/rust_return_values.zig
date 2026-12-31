const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const rust_functions = @import("../rust_functions.zig");
const rust_origins = @import("../rust_origins.zig");
const safety = @import("../safety.zig");
const shape = @import("../shape.zig");
const scan = scylla.scan;
const Context = @import("../context.zig");
const RustResolver = @import("../rust_resolver.zig");
const RustView = scylla.rust.View;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;

const Block = union(enum) {
    leaves,
    nothing,
    value: RustView,
};

const Calls = struct {
    agreements: [agreements_max]Agreement = @splat(.{}),
    branch_count: u32 = 0,
    branches: [branches_max]Branch = undefined,
    context: *const Context,
    macro_words: ?Words = null,
    resolver: RustResolver,

    const Agreement = struct {
        discard: ?Discard = null,
        is_awaited: bool = false,
        method: []const u8 = "",
    };

    const Branch = struct { end: u32, holds_a_unit: bool, node: u32 };

    fn may_read_in_a_macro(calls: *Calls, name: []const u8) bool {
        assert(name.len > 0);

        if (calls.macro_words == null) calls.macro_words = macro_words_of(calls.context);

        return calls.macro_words.?.isSet(word_slot(name));
    }
};

const Discard = enum { future, lazy, none, value };

const Dropped = struct {
    is_explicit: bool,
    is_fixable: bool,
    node: RustView,
};

const Pending = struct {
    count: u32 = 0,
    held: [pending_max]RustView = undefined,

    fn pop(pending: *Pending) ?RustView {
        assert(pending.count <= pending_max);

        if (pending.count == 0) return null;

        pending.count -= 1;

        return pending.held[pending.count];
    }

    fn push(pending: *Pending, node: ?RustView) void {
        const held = node orelse return;

        assert(held.kind().is_node());
        assert(pending.count < pending_max);

        pending.held[pending.count] = held;
        pending.count += 1;
    }
};

const Query = struct { call: RustView, is_awaited: bool };
const Words = std.bit_set.Array(usize, words_max);
const agreements_max: u32 = 64;
const branches_max: u32 = 32;
const levels_max: u32 = 32;
const pending_max: u32 = 64;
const words_max: u32 = 1 << 12;
const argumentless_methods = [_][]const u8{ "into_iter", "iter", "iter_mut" };
const comparisons = [_][]const u8{ "!=", "<=", "==", ">=" };
const discard_names = [_][]const u8{ "drop", "forget" };
const discard_prefix = "_";
const exit_names = [_][]const u8{ "abort", "exit" };
const lazy_methods = [_][]const u8{
    "chain",
    "cloned",
    "copied",
    "cycle",
    "enumerate",
    "filter",
    "filter_map",
    "flat_map",
    "flatten",
    "fuse",
    "inspect",
    "into_iter",
    "iter",
    "iter_mut",
    "map",
    "map_while",
    "peekable",
    "rev",
    "skip",
    "skip_while",
    "step_by",
    "take_while",
    "zip",
};
const leaving_macros = [_][]const u8{ "panic", "todo", "unimplemented", "unreachable" };
const memory_module = "mem";
const memory_name_max: u32 = 32;
const process_module = "process";
const pushes_max: u32 = 2;
const rotate_methods = [_][]const u8{ "rotate_left", "rotate_right" };
const self_name = "self";
const slice_methods = [_][]const u8{ "as_mut_slice", "as_slice" };
const slice_types = [_][]const u8{ "Vec", "VecDeque" };
const take_name = "take";
const text_types = [_][]const u8{ "Arc", "Box", "Cow", "Rc", "String", "str" };

const trimming_methods = [_][]const u8{
    "trim",
    "trim_end",
    "trim_end_matches",
    "trim_matches",
    "trim_start",
    "trim_start_matches",
};

const unit_macros = [_][]const u8{
    "assert",
    "assert_eq",
    "assert_ne",
    "debug",
    "debug_assert",
    "debug_assert_eq",
    "debug_assert_ne",
    "eprint",
    "eprintln",
    "error",
    "info",
    "print",
    "println",
    "trace",
    "warn",
};
const unnamed_call = "the call";
const vector_macro = "vec";

pub fn run(context: *const Context, sink: *Sink) void {
    assert(context.front.language == .rust);

    var calls: Calls = .{ .context = context, .resolver = .{ .context = context } };

    for (context.front.nodes_of(.call)) |position| {
        const call = context.view(position).rust;

        switch (call.kind()) {
            .expr_call, .expr_method_call => report(&calls, sink, call),
            else => {},
        }
    }
}

fn report(calls: *Calls, sink: *Sink, call: RustView) void {
    const context = calls.context;

    assert(call.span().end() <= context.source.len);

    const awaited = safety.rust_awaited_by(.{ .rust = call });
    const held = if (awaited) |outer| outer.rust else call;
    const dropped = dropped_by(calls, held) orelse return;

    calls.resolver.prepare();

    const discard = discard_of(calls, &.{ .call = call, .is_awaited = awaited != null });
    if (discard == .none) return;

    if (dropped.is_explicit) {
        if (discard != .future) return;
    }

    if (context.function_at(call.span().offset) == null) return;
    if (context.is_assertion(.{ .rust = call })) return;

    const span = dropped.node.span();
    const name = name_of(context, call);

    if (discard == .future) {
        sink.report_formatted(
            span,
            "the future {s} returns is never awaited; await it or remove the call",
            .{name},
        );

        return;
    }

    const is_fixable = dropped.is_fixable and discard == .value;

    if (is_fixable) {
        sink.fix_begin("Discard the return value", .safe, null);
        sink.fix_edit_formatted(
            .{ .offset = span.offset, .length = 0 },
            "{s}",
            .{context.grammar.discard_prefix},
        );
        sink.report_fixed_formatted(span, "the value {s} returns is discarded", .{name});

        return;
    }

    sink.report_formatted(span, "the value {s} returns is discarded", .{name});
}

fn agreed_discard(calls: *Calls, query: *const Query, method: []const u8) ?Discard {
    assert(calls.resolver.is_ready);
    assert(method.len > 0);

    const held = &calls.agreements[word_slot(method) % agreements_max];

    if (held.is_awaited == query.is_awaited) {
        if (std.mem.eql(u8, held.method, method)) return held.discard;
    }

    held.* = .{
        .discard = agreement_on(calls, query, method),
        .is_awaited = query.is_awaited,
        .method = method,
    };

    return held.discard;
}

fn agreement_on(calls: *const Calls, query: *const Query, method: []const u8) ?Discard {
    const context = calls.context;
    const bindings = context.front.bindings();

    assert(query.call.kind() == .expr_method_call);
    assert(method.len > 0);

    var agreed: ?Discard = null;
    var candidates = context.names().bindings_named(method);

    for (0..bindings.count()) |_| {
        const binding = candidates.next() orelse break;
        if (!std.mem.eql(u8, bindings.at(binding).name.text(context.source), method)) continue;

        const signature = calls.resolver.holder_of(binding) orelse continue;
        if (signature.kind() != .signature) continue;

        const function = signature.parent() orelse continue;

        switch (function.kind()) {
            .impl_item_fn, .trait_item_fn => {},
            else => continue,
        }

        const returned = rust_functions.returned_by(&calls.resolver, function);

        if (query.is_awaited) {
            const is_never_awaited = returned.future == .none and returned.output == .nothing;
            if (is_never_awaited) continue;
        }

        const discard = discard_returned(&returned, query.is_awaited);
        const held = agreed orelse discard;
        const is_split = (held == .none) != (discard == .none);
        if (is_split) return null;

        agreed = if (held == discard) discard else .lazy;
    }

    return agreed;
}

fn arm_after(calls: *const Calls, arm: RustView) ?RustView {
    assert(arm.kind() == .arm);

    const next = calls.resolver.sibling_after(arm) orelse return null;
    return if (next.kind() == .arm) next else null;
}

fn block_tail(calls: *const Calls, block: RustView) Block {
    assert(block.kind() == .block);

    const last = block.children().last() orelse return .nothing;

    switch (last.kind()) {
        .item_const,
        .item_enum,
        .item_extern_crate,
        .item_fn,
        .item_foreign_mod,
        .item_impl,
        .item_macro,
        .item_mod,
        .item_static,
        .item_struct,
        .item_trait,
        .item_trait_alias,
        .item_type,
        .item_union,
        .item_use,
        .local,
        => return .nothing,
        else => {},
    }

    if (!ends_with_a_semicolon(calls.context, last)) return .{ .value = last };

    return if (leaves(calls, last)) .leaves else .nothing;
}

fn compound_above(
    calls: *const Calls,
    options: *const struct { current: RustView, parent: RustView },
) bool {
    assert(options.current.index() > options.parent.index());
    assert(options.parent.index() < options.parent.tree.count());

    switch (options.parent.kind()) {
        .arm, .block => {
            if (calls.resolver.sibling_after(options.current) != null) return false;
            if (options.parent.kind() == .arm) return true;

            const holder = options.parent.parent() orelse return false;

            return switch (holder.kind()) {
                .arm, .expr_block, .expr_if, .expr_unsafe => true,
                else => false,
            };
        },
        .expr_binary => {
            if (calls.resolver.sibling_after(options.current) != null) return false;

            const operator = operator_of(calls.context, options.parent) orelse return false;
            return std.mem.eql(u8, operator, "&&") or std.mem.eql(u8, operator, "||");
        },
        .expr_block, .expr_group, .expr_paren, .expr_unsafe => return true,
        .expr_if => {
            const condition = options.parent.child_first() orelse return false;
            return condition.index() != options.current.index();
        },
        .expr_match => return options.current.kind() == .arm,
        else => return false,
    }
}

fn declares_a_type(context: *const Context, owner: ?[]const u8) bool {
    if (owner) |held| assert(held.len <= context.source.len);

    const name = owner orelse return false;
    if (name.len == 0) return false;

    const bindings = context.front.bindings();
    var candidates = context.names().bindings_named(name);

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse return false;
        const binding = bindings.at(index);
        if (binding.class != .type) continue;
        if (std.mem.eql(u8, binding.name.text(context.source), name)) return true;
    }

    return false;
}

fn discard_of(calls: *Calls, query: *const Query) Discard {
    assert(calls.resolver.is_ready);
    assert(query.call.kind().category() == .call);

    if (query.call.kind() == .expr_method_call) return discard_of_method(calls, query);

    if (rust_functions.called_by(&calls.resolver, query.call)) |function| {
        return discard_of_function(calls, function, query.is_awaited);
    }

    return discard_of_path(calls, query.call);
}

fn discard_of_function(calls: *const Calls, function: RustView, is_awaited: bool) Discard {
    assert(calls.resolver.is_ready);
    assert(function.as_function() != null);

    const returned = rust_functions.returned_by(&calls.resolver, function);
    return discard_returned(&returned, is_awaited);
}

fn discard_of_method(calls: *Calls, query: *const Query) Discard {
    const context = calls.context;
    const conventions = context.conventions;

    assert(query.call.kind() == .expr_method_call);

    const receiver = query.call.child_first() orelse return .none;
    const name = method_of(context, query.call) orelse return .none;

    const owner = context.tables.receiver_type_of(&.{
        .node = .{ .rust = query.call },
        .receiver = .{ .rust = receiver },
    });

    if (owner) |held| {
        if (context.tables.method_of(&.{ .held = held, .name = name })) |function| {
            const view = context.view(function.node).rust;
            return discard_of_function(calls, view, query.is_awaited);
        }
    }

    const reads_the_file = query.is_awaited or
        std.mem.eql(u8, receiver.text(context.source), self_name) or
        declares_a_type(context, owner);

    if (reads_the_file) {
        if (agreed_discard(calls, query, name)) |discard| return discard;
    }

    if (scan.word_listed(conventions.call_void_methods, name)) return .none;
    if (scan.word_listed(conventions.call_checked_methods, name)) return .none;
    if (!scan.word_listed(conventions.call_value_methods, name)) return .none;
    if (is_foreign_to_the_standard_library(query.call, name, owner)) return .none;
    if (scan.word_in(&lazy_methods, name)) return .lazy;

    if (scan.word_in(&rotate_methods, name)) {
        return if (receives_a_slice(calls, receiver, owner)) .none else .value;
    }

    if (!std.mem.eql(u8, name, take_name)) return .value;
    return if (gives_an_iterator(context, receiver)) .lazy else .value;
}

fn discard_of_path(calls: *const Calls, call: RustView) Discard {
    const context = calls.context;

    assert(call.kind() == .expr_call);

    const path = path_outside(calls, call) orelse return .none;
    const module = path.qualifier() orelse return .none;
    if (!std.mem.eql(u8, module, memory_module)) return .none;

    var buffer: [memory_module.len + Context.path_separator.len + memory_name_max]u8 = undefined;

    const joined = std.mem.print(&buffer, "{s}{s}{s}", .{
        memory_module,
        Context.path_separator,
        path.last(),
    }) catch |err| switch (err) {
        error.NoSpaceLeft => return .none,
    };

    return if (scan.word_listed(context.conventions.call_value_methods, joined)) .value else .none;
}

fn discard_returned(returned: *const rust_functions.Returned, is_awaited: bool) Discard {
    if (is_awaited) {
        if (returned.future == .none) return .none;
    } else {
        switch (returned.future) {
            .conditional => return .lazy,
            .none => {},
            .sure => return .future,
        }
    }

    return switch (returned.output) {
        .never, .nothing, .unknown => .none,
        .type => .value,
    };
}

fn dropped_by(calls: *Calls, held: RustView) ?Dropped {
    const context = calls.context;

    assert(held.kind().is_node());

    var branching: ?RustView = null;
    var current = held;
    var is_compound = false;

    for (0..levels_max) |_| {
        const parent = current.parent() orelse return null;
        const is_a_statement = parent.kind() == .block and ends_with_a_semicolon(context, current);

        const is_explicit = !is_a_statement and
            drops(calls, &.{ .parent = parent, .value = current });

        const is_dropped = is_a_statement or is_explicit;

        if (is_dropped) {
            if (branching) |compound| {
                if (holds_a_unit(calls, compound, held.span().offset)) return null;
            }

            const statement = if (is_explicit) parent else current;

            return .{
                .is_explicit = is_explicit,
                .is_fixable = !is_compound,
                .node = if (is_compound) held else statement,
            };
        }

        if (!compound_above(calls, &.{ .current = current, .parent = parent })) return null;

        switch (parent.kind()) {
            .expr_group, .expr_paren => {},
            .expr_if, .expr_match => {
                branching = parent;
                is_compound = true;
            },
            else => is_compound = true,
        }

        current = parent;
    }

    return null;
}

fn drops(calls: *Calls, options: *const struct { parent: RustView, value: RustView }) bool {
    assert(options.value.index() > options.parent.index());
    assert(options.value.parent() != null);

    switch (options.parent.kind()) {
        .expr_assign => {
            const target = options.parent.child_first() orelse return false;
            return target.kind() == .expr_infer;
        },
        .expr_call => {
            const argument = options.parent.child_at(1) orelse return false;
            if (argument.index() != options.value.index()) return false;
            return drops_its_argument(calls, options.parent);
        },
        .local => {
            const local = options.parent.as_local() orelse return false;
            const pattern = local.target() orelse return false;
            const bound = calls.resolver.sibling_after(pattern) orelse return false;
            if (bound.index() != options.value.index()) return false;
            return ignores(calls, pattern);
        },
        else => return false,
    }
}

fn drops_its_argument(calls: *Calls, call: RustView) bool {
    assert(call.kind() == .expr_call);

    calls.resolver.prepare();

    const path = path_outside(calls, call) orelse return false;
    if (!scan.word_in(&discard_names, path.last())) return false;

    const module = path.qualifier() orelse return true;
    return std.mem.eql(u8, module, memory_module);
}

fn ends_with_a_semicolon(context: *const Context, node: RustView) bool {
    const span = node.span();

    assert(span.length > 0);
    assert(span.end() <= context.source.len);

    if (context.source[span.end() - 1] == ';') return true;

    const after = context.significant_from(span.end()) orelse return false;
    return context.tokens[after].is_punctuation(.semicolon);
}

fn finds_a_unit(calls: *const Calls, compound: RustView) bool {
    assert(compound.kind() == .expr_if or compound.kind() == .expr_match);

    var pending: Pending = .{};

    pending.push(compound);

    for (0..compound.tree.count()) |_| {
        const node = pending.pop() orelse return false;
        if (pending.count + pushes_max > pending_max) return true;

        switch (node.kind()) {
            .arm => {
                pending.push(arm_after(calls, node));
                pending.push(node.children().last());
            },
            .block => switch (block_tail(calls, node)) {
                .leaves => {},
                .nothing => return true,
                .value => |value| pending.push(value),
            },
            .expr_block, .expr_group, .expr_paren, .expr_unsafe => {
                pending.push(node.children().last());
            },
            .expr_if => {
                const taken = node.child_first_of(.block) orelse return false;

                pending.push(calls.resolver.sibling_after(taken) orelse return true);
                pending.push(taken);
            },
            .expr_match => pending.push(node.child_first_of(.arm)),
            else => if (is_unit(calls, node)) return true,
        }
    }

    return false;
}

fn gives_an_iterator(context: *const Context, receiver: RustView) bool {
    assert(receiver.kind().is_node());

    if (receiver.kind() != .expr_method_call) return false;

    const name = method_of(context, receiver) orelse return false;
    return std.mem.eql(u8, name, take_name) or scan.word_in(&lazy_methods, name);
}

fn gives_nothing(calls: *const Calls, query: *const Query) bool {
    const context = calls.context;

    assert(calls.resolver.is_ready);

    const function = if (query.call.kind() == .expr_method_call)
        method_called(calls, query.call)
    else
        rust_functions.called_by(&calls.resolver, query.call);

    if (function) |held| {
        const returned = rust_functions.returned_by(&calls.resolver, held);
        const is_future = returned.future != .none;
        if (is_future != query.is_awaited) return false;
        return returned.output == .nothing;
    }

    if (query.call.kind() != .expr_method_call) return false;

    const name = method_of(context, query.call) orelse return false;
    return scan.word_listed(context.conventions.call_void_methods, name);
}

fn holds_a_unit(calls: *Calls, compound: RustView, offset: u32) bool {
    assert(compound.kind().is_node());

    const span = compound.span();

    assert(span.offset <= offset);
    assert(offset < span.end());

    for (0..branches_max) |_| {
        if (calls.branch_count == 0) break;
        if (calls.branches[calls.branch_count - 1].end > offset) break;

        calls.branch_count -= 1;
    }

    for (calls.branches[0..calls.branch_count]) |branch| {
        if (branch.node == compound.index()) return branch.holds_a_unit;
    }

    calls.resolver.prepare();

    const is_unit_found = finds_a_unit(calls, compound);

    if (calls.branch_count < branches_max) {
        calls.branches[calls.branch_count] = .{
            .end = span.end(),
            .holds_a_unit = is_unit_found,
            .node = compound.index(),
        };

        calls.branch_count += 1;
    }

    return is_unit_found;
}

fn ignores(calls: *Calls, pattern: RustView) bool {
    const context = calls.context;

    assert(pattern.kind().is_node());

    var current = pattern;

    for (0..levels_max) |_| {
        switch (current.kind()) {
            .pat_ident => break,
            .pat_paren, .pat_type => current = current.child_first() orelse return false,
            .pat_wild => return true,
            else => return false,
        }
    } else return false;

    const named = current.child_first_of(.ident) orelse return false;
    const name = named.text(context.source);
    if (!std.mem.startsWith(u8, name, discard_prefix)) return false;

    const binding = shape.declaration_binding_of(context, named.span()) orelse return false;
    var references = context.front.bindings().references_of(binding);
    if (references.next() != null) return false;
    return !calls.may_read_in_a_macro(name);
}

fn is_foreign_to_the_standard_library(
    call: RustView,
    name: []const u8,
    owner: ?[]const u8,
) bool {
    assert(call.kind() == .expr_method_call);
    assert(name.len > 0);
    if (owner) |held| assert(held.len > 0);

    if (scan.word_in(&argumentless_methods, name)) {
        const held = call.as_call() orelse return false;
        var arguments = held.arguments();

        return arguments.next() != null;
    }

    if (!scan.word_in(&trimming_methods, name)) return false;

    const held = owner orelse return false;
    return !scan.word_in(&text_types, held);
}

fn is_unit(calls: *const Calls, node: RustView) bool {
    const context = calls.context;

    assert(node.kind().is_node());

    switch (node.kind()) {
        .expr_assign, .expr_for_loop, .expr_while => return true,
        .expr_await => {
            const call = rust_functions.unparenthesized(node.child_first() orelse return false);
            if (call.kind().category() != .call) return false;
            return gives_nothing(calls, &.{ .call = call, .is_awaited = true });
        },
        .expr_binary => {
            const operator = operator_of(context, node) orelse return false;
            if (scan.word_in(&comparisons, operator)) return false;
            return std.mem.endsWith(u8, operator, "=");
        },
        .expr_call, .expr_method_call => {
            return gives_nothing(calls, &.{ .call = node, .is_awaited = false });
        },
        .expr_macro, .stmt_macro => {
            return scan.word_in(&unit_macros, macro_name(context, node) orelse return false);
        },
        .expr_tuple => return node.child_first() == null,
        else => return false,
    }
}

fn leaves(calls: *const Calls, statement: RustView) bool {
    assert(statement.kind().is_node());

    switch (statement.kind()) {
        .expr_break, .expr_continue, .expr_return => return true,
        .expr_call => {
            if (rust_functions.called_by(&calls.resolver, statement)) |function| {
                const returned = rust_functions.returned_by(&calls.resolver, function);
                return returned.output == .never;
            }

            const path = path_outside(calls, statement) orelse return false;
            if (!scan.word_in(&exit_names, path.last())) return false;

            const module = path.qualifier() orelse return false;
            return std.mem.eql(u8, module, process_module);
        },
        .expr_macro, .stmt_macro => {
            const context = calls.context;
            const name = macro_name(context, statement) orelse return false;
            return scan.word_in(&leaving_macros, name);
        },
        else => return false,
    }
}

fn macro_name(context: *const Context, node: RustView) ?[]const u8 {
    assert(node.kind() == .expr_macro or node.kind() == .stmt_macro);

    const invoked = node.child_first_of(.macro) orelse return null;
    const path = invoked.child_first_of(.path) orelse return null;
    const segment = path.children_of(.path_segment).last() orelse return null;
    return segment.text(context.source);
}

fn macro_words_of(context: *const Context) Words {
    const bindings = context.front.bindings();

    assert(context.front.language == .rust);

    var words: Words = .empty;

    for (context.tokens) |token| {
        if (token.kind != .identifier) continue;

        const text = context.text(token);
        if (!std.mem.startsWith(u8, text, discard_prefix)) continue;
        if (shape.declaration_binding_of(context, token.span()) != null) continue;
        if (bindings.reference_bound_named(token.span()) != null) continue;

        words.set(word_slot(text));
    }

    return words;
}

fn makes_a_slice(calls: *const Calls, value: RustView) bool {
    assert(value.kind().is_node());

    switch (value.kind()) {
        .expr_array, .expr_repeat => return true,
        .expr_call => {
            const callee = value.child_first() orelse return false;
            if (callee.kind() != .expr_path) return false;

            const path = calls.resolver.path_named(callee) orelse return false;
            const made = path.qualifier() orelse return false;
            return scan.word_in(&slice_types, made);
        },
        .expr_macro => {
            const context = calls.context;
            const name = macro_name(context, value) orelse return false;
            return std.mem.eql(u8, name, vector_macro);
        },
        else => return false,
    }
}

fn method_called(calls: *const Calls, call: RustView) ?RustView {
    const context = calls.context;

    assert(call.kind() == .expr_method_call);

    const receiver = call.child_first() orelse return null;
    const name = method_of(context, call) orelse return null;
    const tables = context.tables;

    const owner = tables.receiver_type_of(&.{
        .node = .{ .rust = call },
        .receiver = .{ .rust = receiver },
    }) orelse return null;

    const found = tables.method_of(&.{ .held = owner, .name = name }) orelse return null;
    return context.view(found.node).rust;
}

fn method_of(context: *const Context, call: RustView) ?[]const u8 {
    assert(call.kind() == .expr_method_call);

    const named = call.child_first_of(.ident) orelse return null;
    const name = named.text(context.source);

    assert(name.len > 0);

    return name;
}

fn name_of(context: *const Context, call: RustView) []const u8 {
    assert(call.span().end() <= context.source.len);

    if (call.kind() == .expr_method_call) return method_of(context, call) orelse unnamed_call;

    const callee = call.child_first() orelse return unnamed_call;
    if (callee.kind() != .expr_path) return unnamed_call;
    return callee.text(context.source);
}

fn operator_of(context: *const Context, binary: RustView) ?[]const u8 {
    assert(binary.kind() == .expr_binary);

    const left = binary.child_first() orelse return null;
    const right = binary.children().last() orelse return null;
    const start = left.span().end();
    if (right.span().offset <= start) return null;

    const operator = scan.trim_ascii(context.source[start..right.span().offset]);

    assert(operator.len > 0);

    return operator;
}

fn path_outside(calls: *const Calls, call: RustView) ?RustResolver.Path {
    assert(calls.resolver.is_ready);
    assert(call.kind() == .expr_call);

    const callee = call.child_first() orelse return null;
    if (callee.kind() != .expr_path) return null;

    var path = calls.resolver.path_named(callee) orelse return null;

    path.space = .value;

    return switch (calls.resolver.resolve(&path)) {
        .foreign => |foreign| foreign,
        else => null,
    };
}

fn receives_a_slice(calls: *const Calls, receiver: RustView, owner: ?[]const u8) bool {
    const context = calls.context;

    assert(receiver.kind().is_node());
    if (owner) |held| assert(held.len <= context.source.len);

    if (owner) |held| {
        if (scan.word_in(&slice_types, held)) return true;
        if (std.mem.startsWith(u8, held, "[")) return true;
    }

    const held = rust_functions.unparenthesized(receiver);

    if (held.kind() == .expr_method_call) {
        const name = method_of(context, held) orelse return false;
        if (scan.word_in(&slice_methods, name)) return true;
    }

    const origin = rust_origins.origin_of(&calls.resolver, held) orelse return false;
    if (origin.members.count > 0) return false;

    if (origin.is_type()) {
        return switch (rust_origins.type_of(&calls.resolver, &origin)) {
            .foreign => |foreign| scan.word_in(&slice_types, foreign.path.last()),
            .other => |other| other.kind() == .type_array or other.kind() == .type_slice,
            .parameter, .record => false,
        };
    }

    return makes_a_slice(calls, origin.node);
}

fn word_slot(word: []const u8) u32 {
    assert(word.len > 0);

    const slot: u32 = @intCast(std.hash.Wyhash.hash(0, word) % words_max);

    assert(slot < words_max);

    return slot;
}
