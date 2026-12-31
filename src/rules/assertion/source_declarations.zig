const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_side_effects = @import("assert_side_effects.zig");
const effects = @import("effects.zig");
const member_index = @import("member_index.zig");
const source_values = @import("source_values.zig");
const Binding = Bindings.Binding;
const Bindings = scylla.Front.Bindings;
const Body = effects.Body;
const Context = @import("../context.zig");
const Enclosures = @import("../enclosures.zig");
const NameStores = StoreMemo.NameStores;
const scan = scylla.scan;
const Span = scylla.Span;
const StoreMemo = @import("../store_memo.zig");
const View = scylla.View;

pub const Assigned = struct {
    binding: u32,
    declared: Declared,
    gathers: bool,
    offset: u32,
    settles: bool,

    const unknown: Assigned = .{
        .binding = 0,
        .declared = .unknown,
        .gathers = false,
        .offset = 0,
        .settles = false,
    };
};

pub const Assignments = struct {
    body: *const Body,
    count: u32,
    declaration: ?u32,
    is_short: bool,
    named: Named,
    repeated: ?Repeated,
    stores: [store_count_max]u32,

    pub fn before(body: *const Body, named: *const Named) Assignments {
        const context = body.context;
        const bindings = context.front.bindings();

        assert(named.binding < bindings.count());
        assert(named.offset <= context.source.len);

        var assignments: Assignments = .{
            .body = body,
            .count = 0,
            .declaration = named.binding,
            .is_short = false,
            .named = named.*,
            .repeated = null,
            .stores = undefined,
        };

        if (context.front.language == .python) return assignments;

        const stores = stores_of(context, named.binding);

        if (!stores.is_short) {
            for (stores.slice()) |store| {
                if (store.offset < named.offset) assignments.keep(store.node);
            }

            assignments.is_short = stores.until < named.offset;

            return assignments;
        }

        var references = bindings.references_of(named.binding);

        for (0..reference_count_max) |_| {
            const reference = references.next() orelse return assignments;
            if (reference.name.offset >= named.offset) return assignments;
            if (reference.is_store) assignments.keep(reference.node);
        }

        assignments.is_short = true;

        return assignments;
    }

    pub fn next(assignments: *Assignments) ?Assigned {
        assert(assignments.count <= store_count_max);
        assert(assignments.named.offset <= assignments.body.context.source.len);

        if (assignments.repeated) |*repeated| return assignments.next_repeated(repeated);

        const assigned = assignments.next_before() orelse return null;

        if (assigned.settles) assignments.repeated = assignments.repeated_after(&assigned);

        return assigned;
    }

    fn assigned_again(assignments: *const Assignments, binding: u32, node: View) ?Assigned {
        const context = assignments.body.context;
        const used = assignments.named.offset;

        assert(node.index() < context.front.node_count());
        assert(binding < context.front.bindings().count());

        const held = holder_of(node);
        const spans_the_use = held.holder.span().contains(used);
        const is_considered = !spans_the_use or !is_an_assignment(held.holder);
        const comes_first = node.span().offset < used and is_considered;
        if (comes_first) return null;

        return .{
            .binding = binding,
            .declared = declared_in(assignments.body, &held),
            .gathers = gathers_the_rest(context, node.index()),
            .offset = node.span().offset,
            .settles = false,
        };
    }

    fn assigned_at(assignments: *const Assignments, binding: u32, node: View) ?Assigned {
        const context = assignments.body.context;
        const used = assignments.named.offset;

        assert(node.index() < context.front.node_count());
        assert(binding < context.front.bindings().count());

        const held = holder_of(node);
        const spans_the_use = held.holder.span().contains(used);
        const is_unfinished = spans_the_use and is_an_assignment(held.holder);
        if (is_unfinished) return null;

        const reached: StoreUse = .{ .stored = node.span().offset, .used = used };
        const declared = declared_in(assignments.body, &held);
        const replaces = declared != .kept and !keeps_the_old_value(context, held.holder);

        return .{
            .binding = binding,
            .declared = declared,
            .gathers = gathers_the_rest(context, node.index()),
            .offset = reached.stored,
            .settles = replaces and
                (declared == .each or !is_in_a_clause(context, reached)) and
                settles_at(context, reached),
        };
    }

    fn declared_at(assignments: *const Assignments, declaration: u32, last: Last) Assigned {
        const context = assignments.body.context;
        const bindings = context.front.bindings();

        assert(assignments.count == 0);
        assert(declaration < bindings.count());

        const binding = bindings.at(declaration);

        return .{
            .binding = declaration,
            .declared = last.declared,
            .gathers = gathers_the_rest(context, binding.node),
            .offset = binding.name.offset,
            .settles = last.settles,
        };
    }

    fn keep(assignments: *Assignments, node: u32) void {
        assert(assignments.count <= store_count_max);
        assert(node < assignments.body.context.front.node_count());

        if (assignments.count == store_count_max) {
            assignments.is_short = true;

            std.mem.copyForwards(
                u32,
                assignments.stores[0 .. store_count_max - 1],
                assignments.stores[1..],
            );

            assignments.count -= 1;
        }

        assignments.stores[assignments.count] = node;
        assignments.count += 1;
    }

    fn next_before(assignments: *Assignments) ?Assigned {
        const context = assignments.body.context;

        assert(assignments.repeated == null);
        assert(assignments.count <= store_count_max);

        for (0..store_count_max) |_| {
            if (assignments.count == 0) break;

            assignments.count -= 1;

            const node = context.view(assignments.stores[assignments.count]);
            return assignments.assigned_at(assignments.named.binding, node) orelse continue;
        }

        if (assignments.is_short) {
            assignments.is_short = false;

            return .unknown;
        }

        const declaration = assignments.declaration orelse return null;
        const binding = context.front.bindings().at(declaration);
        const is_python = context.front.language == .python;

        assignments.declaration = if (is_python) assignments.older_than(declaration) else null;

        const is_last = assignments.declaration == null;
        const is_a_node = binding.node < context.front.node_count();
        const is_followed = is_python and is_a_node;

        if (!is_followed) return assignments.declared_at(declaration, .{
            .declared = declared_by(assignments.body, &binding),
            .settles = true,
        });

        var assigned = assignments.assigned_at(declaration, context.view(binding.node)) orelse {
            return assignments.declared_at(declaration, .{ .declared = .kept, .settles = is_last });
        };

        if (is_last) assigned.settles = true;

        return assigned;
    }

    fn next_newer(assignments: *const Assignments, repeated: *Repeated) ?Assigned {
        const context = assignments.body.context;
        const bindings = context.front.bindings();

        assert(context.front.language == .python);
        assert(repeated.until <= context.source.len);

        for (0..reference_count_max) |_| {
            const newer = repeated.newer orelse return null;
            const binding = bindings.at(newer);

            if (binding.name.offset <= repeated.settled) return null;

            repeated.newer = assignments.older_than(newer);

            if (binding.name.offset >= repeated.until) continue;
            if (binding.node >= context.front.node_count()) continue;
            return assignments.assigned_again(newer, context.view(binding.node)) orelse continue;
        }

        repeated.newer = null;

        return .unknown;
    }

    fn next_repeated(assignments: *const Assignments, repeated: *Repeated) ?Assigned {
        const context = assignments.body.context;
        const binding = assignments.named.binding;

        assert(repeated.settled <= repeated.until);
        assert(repeated.until <= context.source.len);

        if (repeated.until <= assignments.named.offset) return null;
        if (context.front.language == .python) return assignments.next_newer(repeated);

        for (0..reference_count_max) |_| {
            const reference = repeated.references.next() orelse return null;
            if (reference.name.offset >= repeated.until) return null;
            if (reference.name.offset <= repeated.settled) continue;
            if (!reference.is_store) continue;

            const node = context.view(reference.node);
            return assignments.assigned_again(binding, node) orelse continue;
        }

        repeated.until = assignments.named.offset;

        return .unknown;
    }

    fn older_than(assignments: *const Assignments, binding: u32) ?u32 {
        const context = assignments.body.context;
        const bindings = context.front.bindings();

        assert(binding < bindings.count());
        assert(context.front.language == .python);

        return bindings.binding_older(binding, &.{
            .name = context.mangled_text(bindings.at(binding).name),
            .source = context.source,
        });
    }

    fn repeated_after(assignments: *const Assignments, assigned: *const Assigned) Repeated {
        const context = assignments.body.context;
        const bindings = context.front.bindings();
        const used = assignments.named.offset;
        const binding = bindings.at(assignments.named.binding);

        assert(assigned.settles);
        assert(assigned.offset <= context.source.len);

        const until = assignments.repeated_until(assigned);
        const has_newer = until > used and context.front.language == .python;

        return .{
            .newer = if (has_newer)
                bindings.binding_newest(binding.scope, &.{
                    .name = context.mangled_text(binding.name),
                    .source = context.source,
                })
            else
                null,
            .references = bindings.references_of(assignments.named.binding),
            .settled = @min(assigned.offset, until),
            .until = until,
        };
    }

    fn repeated_until(assignments: *const Assignments, assigned: *const Assigned) u32 {
        const context = assignments.body.context;
        const used = assignments.named.offset;

        assert(assigned.settles);
        assert(used <= context.source.len);

        const is_every_round = assigned.declared == .each or assigned.offset >= used;
        if (is_every_round) return used;

        const until = repeats_until(context, .{ .stored = assigned.offset, .used = used });
        if (context.front.language == .python) return until;

        const stores = stores_of(context, assignments.named.binding);
        const repeats = stores.stores_within(.{ .after = assigned.offset, .before = until });

        return if (repeats) until else used;
    }
};

pub const Declared = union(enum) {
    each: View,
    element: View,
    fresh,
    kept,
    parameter: u32,
    rest: u32,
    unknown,
    value: View,
    within: u32,
};

pub const Named = struct {
    binding: u32,
    offset: u32,
};

pub const Place = enum { inside, module, outer };

pub const Running = struct {
    argument: ?View,
    call: View.Call,
};

pub const StoreUse = struct {
    stored: u32,
    used: u32,
};

const Held = struct {
    below: View,
    holder: View,
    node: View,
};

const Last = struct {
    declared: Declared,
    settles: bool,
};

const Paired = struct {
    target: View,
    value: View,
};

const Position = struct {
    is_whole: bool,
    ordinal: u32,
    variadic: bool,
};

const Repeated = struct {
    newer: ?u32,
    references: Bindings.BindingReferences,
    settled: u32,
    until: u32,
};

const block_slot = Enclosures.slot_of(.block).?;
const branch_slot = Enclosures.slot_of(.branch).?;
const choosing_marks = [_][]const u8{ "&&=", "??=", "||=" };
const climb_count_max: u32 = 16;
const element_words = [_][]const u8{ "in", "of", "range" };
const folding_methods = [_][]const u8{ "reduce", "reduceRight" };
const loop_count_max: u32 = 16;
const loop_slot = Enclosures.slot_of(.loop).?;
const parameter_count_max: u32 = 64;
const reference_count_max: u32 = 256;
const settling_slots = [_]u32{ block_slot, branch_slot, loop_slot };
const store_count_max: u32 = 8;
const target_count_max: u32 = 64;

pub fn captures_the_receiver(function: View) bool {
    assert(function.index() < function.node_count());

    const held = switch (function) {
        .javascript => |held| held,
        .go, .odin, .python, .rust, .zig => return false,
    };

    if (held.kind() != .arrow_function) return false;

    const holder = held.parent() orelse return true;

    return switch (holder.kind()) {
        .field_definition, .public_field_definition => false,
        else => true,
    };
}

pub fn declared_by(body: *const Body, binding: *const Binding) Declared {
    const context = body.context;

    assert(binding.name.end() <= context.source.len);

    if (binding.node >= context.front.node_count()) return .unknown;

    const held = holder_of(context.view(binding.node));

    return declared_in(body, &held);
}

pub fn is_a_pattern(holder: View) bool {
    assert(holder.index() < holder.node_count());

    return switch (holder) {
        .go => |held| held.kind() == .paren_expr,
        .javascript => |held| switch (held.kind()) {
            .array,
            .array_pattern,
            .assignment_pattern,
            .non_null_expression,
            .object,
            .object_assignment_pattern,
            .object_pattern,
            .pair,
            .pair_pattern,
            .parenthesized_expression,
            .rest_pattern,
            .spread_element,
            => true,
            else => false,
        },
        .odin => |held| switch (held.kind()) {
            .parenthesized_expression, .unary_expression => true,
            else => false,
        },
        .python => |held| switch (held.kind()) {
            .list, .parenthesized, .starred, .tuple => true,
            else => false,
        },
        .rust, .zig => false,
    };
}

pub fn is_an_assignment(holder: View) bool {
    assert(holder.index() < holder.node_count());

    return switch (holder) {
        .go => |held| switch (held.kind()) {
            .assign_stmt, .value_spec => true,
            else => false,
        },
        .javascript => |held| switch (held.kind()) {
            .assignment_expression,
            .augmented_assignment_expression,
            .variable_declarator,
            => true,
            else => false,
        },
        .odin => |held| switch (held.kind()) {
            .assignment_statement, .var_declaration => true,
            else => false,
        },
        .python => |held| switch (held.kind()) {
            .ann_assign, .assign, .aug_assign, .named_expr => true,
            else => false,
        },
        .rust, .zig => false,
    };
}

pub fn is_declared_global(body: *const Body, name: Span) bool {
    const context = body.context;

    assert(name.length > 0);
    assert(name.end() <= context.source.len);

    if (context.front.language != .python) return false;

    const opener = body.function.view.index();
    const scope = member_index.scope_opened_by(context.front, opener) orelse return false;
    const bindings = context.front.bindings();

    const declared = bindings.binding_newest(scope, &.{
        .name = context.mangled_text(name),
        .source = context.source,
    }) orelse return false;

    return bindings.at(declared).class == .other;
}

pub fn is_spread(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view) {
        .javascript => |held| switch (held.kind()) {
            .rest_pattern, .spread_element => true,
            else => false,
        },
        .python => |held| held.kind() == .starred,
        .go, .odin, .rust, .zig => false,
    };
}

pub fn is_transparent(enclosing: View) bool {
    assert(enclosing.index() < enclosing.node_count());

    return switch (enclosing) {
        .go => |held| held.kind() == .paren_expr,
        .javascript => |held| switch (held.kind()) {
            .arguments,
            .as_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => true,
            else => false,
        },
        .odin => |held| held.kind() == .parenthesized_expression,
        .python => |held| switch (held.kind()) {
            .keyword, .parenthesized => true,
            else => false,
        },
        .rust, .zig => false,
    };
}

pub fn named_before(context: *const Context, named: *const Named) Named {
    const bindings = context.front.bindings();
    const offset = named.offset;

    assert(named.binding < bindings.count());
    assert(offset <= context.source.len);

    if (context.front.language != .python) return named.*;

    const known = bindings.at(named.binding);
    const name = context.mangled_text(known.name);

    var newest = bindings.binding_newest(known.scope, &.{
        .name = name,
        .source = context.source,
    });

    for (0..reference_count_max) |_| {
        const held = newest orelse return named.*;
        if (bindings.at(held).name.offset < offset) return .{ .binding = held, .offset = offset };

        newest = bindings.binding_older(held, &.{ .name = name, .source = context.source });
    }

    return named.*;
}

pub fn place_of(body: *const Body, binding: *const Binding) Place {
    const context = body.context;
    const function = body.function.view;
    const offset = binding.name.offset;

    assert(function.index() < context.front.node_count());
    assert(offset <= context.source.len);

    if (context.front.language == .python) {
        const scope = context.front.bindings().scope_at(binding.scope);
        if (scope.class == .module) return .module;
    }

    const names_the_function = names: {
        const named = body.function.name_token() orelse break :names false;

        break :names context.front_token(named).offset == offset;
    };

    if (!names_the_function) {
        if (function.span().contains(offset)) return .inside;
    }

    const holder = if (names_the_function)
        function.enclosing_function()
    else
        context.function_at(offset);

    const held = holder orelse return .module;
    if (!names_itself(context, held, offset)) return .outer;
    return if (held.enclosing_function() == null) .module else .outer;
}

pub fn repeats_until(context: *const Context, reached: StoreUse) u32 {
    assert(reached.stored <= context.source.len);
    assert(reached.used <= context.source.len);

    var until = callback_end(context, reached);

    var loops = context.enclosures.outward(context.front, .{
        .offset = reached.used,
        .slot = loop_slot,
    });

    for (0..loop_count_max) |_| {
        const loop = context.view(loops.next() orelse return until);
        if (!loop.span().contains(reached.used)) continue;

        if (loop.span().contains(reached.stored)) {
            if (!is_in_the_clause(context, loop, reached.stored)) return until;
        }

        until = @max(until, loop.span().end());
    }

    return until;
}

pub fn running(context: *const Context, function: View) ?Running {
    assert(function.index() < context.front.node_count());
    assert(function.as_function() != null);

    if (is_a_statement(function)) return null;

    var current = function;

    for (0..climb_count_max) |_| {
        const enclosing = current.parent() orelse return null;

        assert(enclosing.index() < current.index());

        if (enclosing.as_call()) |call| {
            const callee = call.callee() orelse return null;
            if (callee.index() == current.index()) return .{ .argument = null, .call = call };
            if (!runs_its_argument(context, &call)) return null;
            return .{ .argument = function, .call = call };
        }

        if (!is_transparent(enclosing)) return null;

        current = enclosing;
    }

    return null;
}

pub fn settles_at(context: *const Context, reached: StoreUse) bool {
    assert(reached.stored <= context.source.len);
    assert(reached.used <= context.source.len);

    for (settling_slots) |slot| {
        const held = context.enclosures.innermost(context.front, .{
            .offset = reached.stored,
            .slot = slot,
        });

        switch (held) {
            .absent => {},
            .found => |position| {
                if (!context.view(position).span().contains(reached.used)) return false;
            },
            .unordered => return false,
        }
    }

    return true;
}

fn callback_end(context: *const Context, reached: StoreUse) u32 {
    assert(reached.stored <= context.source.len);
    assert(reached.used <= context.source.len);

    var until = reached.used;
    var function = context.function_at(reached.used);

    for (0..climb_count_max) |_| {
        const held = function orelse return until;
        if (held.span().contains(reached.stored)) return until;

        until = held.span().end();
        function = held.enclosing_function();
    }

    return until;
}

fn captured(node: View) Declared {
    assert(node == .python);
    assert(node.index() < node.node_count());

    var below = node;

    for (0..climb_count_max) |_| {
        const holder = below.parent() orelse return .unknown;

        if (holder.python.kind() == .match_case) {
            const matching = holder.parent() orelse return .unknown;
            const subject = matching.child_first() orelse return .unknown;
            const is_whole = below.index() == node.index();

            return if (is_whole) .{ .value = subject } else .{ .element = subject };
        }

        below = holder;
    }

    return .unknown;
}

fn child_after(held: *const Held) ?View {
    assert(held.holder.index() < held.below.index());
    assert(held.below.index() < held.holder.node_count());

    var children = held.holder.children();

    for (0..target_count_max) |_| {
        const child = children.next() orelse return null;
        if (child.index() == held.below.index()) return children.next();
    }

    return null;
}

fn declared_in(body: *const Body, held: *const Held) Declared {
    const context = body.context;

    assert(held.holder.index() <= held.below.index());
    assert(held.below.index() < context.front.node_count());

    return switch (held.holder) {
        .go => go_declared(body, held),
        .javascript => script_declared(body, held),
        .odin => odin_declared(body, held),
        .python => python_declared(body, held),
        .rust, .zig => .unknown,
    };
}

fn declares_by_itself(node: View) bool {
    assert(node.index() < node.node_count());

    return switch (node) {
        .go, .odin => false,
        .javascript => |held| held.kind() != .identifier_node and
            held.kind() != .shorthand_property_identifier_pattern,
        .python => |held| held.kind() != .name_node,
        .rust, .zig => true,
    };
}

fn element_after(context: *const Context, holder: View) Declared {
    assert(holder.index() < context.front.node_count());

    var children = holder.children();

    for (0..target_count_max) |_| {
        const child = children.next() orelse return .unknown;
        const before = context.significant_before(child.token_start()) orelse continue;
        const word = context.text(context.tokens[before]);

        if (scan.word_in(&element_words, word)) return .{ .each = child };
    }

    return .unknown;
}

fn gathers_the_rest(context: *const Context, name: u32) bool {
    assert(name > 0);
    assert(context.source.len > 0);

    if (name >= context.front.node_count()) return false;

    const node = context.view(name);

    const is_a_rest = switch (node) {
        .python => |held| held.kind() == .match_mapping or held.kind() == .match_star,
        .go, .javascript, .odin, .rust, .zig => false,
    };

    if (is_a_rest) return true;

    const spread = node.parent() orelse return false;
    if (!is_spread(spread)) return false;

    const holder = spread.parent() orelse return false;

    return is_a_pattern(holder);
}

fn go_declared(body: *const Body, held: *const Held) Declared {
    const context = body.context;

    assert(context.front.language == .go);
    assert(held.holder.index() <= held.below.index());

    return switch (held.holder.go.kind()) {
        .assign_stmt, .value_spec => listed(context, held),
        .field => parameter_at(body, held.below.span().offset),
        .func_decl, .type_spec => .fresh,
        .inc_dec_stmt => .kept,
        .range_stmt => element_after(context, held.holder),
        else => .unknown,
    };
}

fn holder_of(node: View) Held {
    assert(node.index() < node.node_count());

    var below = node;

    for (0..climb_count_max) |_| {
        const holder = below.parent() orelse break;

        if (!is_a_pattern(holder)) {
            const names_itself_here = declares_by_itself(node);

            return .{
                .below = below,
                .holder = if (names_itself_here) node else holder,
                .node = node,
            };
        }

        below = holder;
    }

    return .{ .below = below, .holder = below, .node = node };
}

fn is_a_clause_loop(loop: View) bool {
    assert(loop.category() == .loop);
    assert(loop.index() < loop.node_count());

    return switch (loop) {
        .go => |held| held.kind() == .for_stmt,
        .javascript => |held| held.kind() == .for_statement,
        .odin => |held| held.kind() == .for_statement,
        .python, .rust, .zig => false,
    };
}

fn is_a_list(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view) {
        .javascript => |held| switch (held.kind()) {
            .array, .array_pattern => true,
            else => false,
        },
        .python => |held| switch (held.kind()) {
            .list, .tuple => true,
            else => false,
        },
        .go, .odin, .rust, .zig => false,
    };
}

fn is_a_statement(function: View) bool {
    assert(function.index() < function.node_count());

    return switch (function) {
        .go => |held| held.kind() == .func_decl,
        .javascript => |held| switch (held.kind()) {
            .arrow_function, .function_expression => false,
            else => true,
        },
        .odin => false,
        .python => |held| held.kind() != .lambda,
        .rust, .zig => true,
    };
}

fn is_in_a_clause(context: *const Context, reached: StoreUse) bool {
    assert(reached.stored <= context.source.len);
    assert(reached.used <= context.source.len);

    const held = context.enclosures.innermost(context.front, .{
        .offset = reached.stored,
        .slot = loop_slot,
    });

    if (held != .found) return false;

    const loop = context.view(held.found);
    if (!loop.span().contains(reached.used)) return false;

    return is_in_the_clause(context, loop, reached.stored);
}

fn is_in_the_clause(context: *const Context, loop: View, stored: u32) bool {
    assert(loop.category() == .loop);
    assert(loop.span().contains(stored));

    if (!is_a_clause_loop(loop)) return false;

    const block = context.enclosures.innermost(context.front, .{
        .offset = stored,
        .slot = block_slot,
    });

    return switch (block) {
        .absent => true,
        .found => |position| context.view(position).span().offset < loop.span().offset,
        .unordered => true,
    };
}

fn keeps_the_old_value(context: *const Context, holder: View) bool {
    assert(holder.index() < context.front.node_count());

    if (holder != .javascript) return false;
    if (holder.javascript.kind() != .augmented_assignment_expression) return false;

    const target = holder.child_first() orelse return true;
    const value = holder.children().last() orelse return true;

    assert(target.index() <= value.index());

    return target.index() != value.index();
}

fn listed(context: *const Context, held: *const Held) Declared {
    assert(held.holder.index() < held.below.index());

    var children = held.holder.children();
    var position: ?u32 = null;
    var value_count: u32 = 0;
    var value_first: ?View = null;
    var value_own: ?View = null;

    for (0..target_count_max) |distance| {
        const child = children.next() orelse break;

        if (value_first == null) {
            if (child.index() == held.below.index()) position = @intCast(distance);

            const before = context.significant_before(child.token_start()) orelse continue;
            if (distance == 0) continue;
            if (!spells_an_assignment(context, before)) continue;

            value_first = child;
        }

        if (position == null) return .unknown;
        if (value_count == position.?) value_own = child;

        value_count += 1;
    } else return .unknown;

    const first = value_first orelse return .fresh;
    if (value_count > 1) return .{ .value = value_own orelse first };
    return if (position.? == 0) .{ .value = first } else .fresh;
}

fn names_itself(context: *const Context, function: View, offset: u32) bool {
    assert(function.index() < context.front.node_count());
    assert(offset <= context.source.len);

    const held = function.as_function() orelse return false;
    const named = held.name_token() orelse return false;

    return context.front_token(named).offset == offset;
}

fn odin_declared(body: *const Body, held: *const Held) Declared {
    const context = body.context;

    assert(context.front.language == .odin);
    assert(held.holder.index() <= held.below.index());

    return switch (held.holder.odin.kind()) {
        .assignment_statement, .var_declaration => listed(context, held),
        .const_declaration, .named_type, .procedure_declaration => .fresh,
        .default_parameter, .parameter => parameter_at(body, held.below.span().offset),
        .for_statement => element_after(context, held.holder),
        .in_expression => if (child_after(held)) |value| .{ .value = value } else .unknown,
        .update_statement => .kept,
        else => .unknown,
    };
}

fn pair_within(lists: *const Paired, offset: u32) ?Paired {
    assert(lists.target.span().offset <= offset);
    assert(lists.value.index() < lists.value.node_count());

    var paired: ?Paired = null;
    var targets = lists.target.children();
    var values = lists.value.children();

    for (0..target_count_max) |_| {
        const target = targets.next() orelse {
            return if (values.next() == null) paired else null;
        };

        const value = values.next() orelse return null;

        if (is_spread(target)) return null;
        if (is_spread(value)) return null;

        if (target.span().contains(offset)) paired = .{ .target = target, .value = value };
    }

    return null;
}

fn parameter_at(body: *const Body, offset: u32) Declared {
    const context = body.context;

    assert(offset <= context.source.len);

    const holder = context.function_at(offset) orelse return .unknown;
    const function = holder.as_function() orelse return .unknown;
    const is_nested = holder.index() != body.function.view.index();

    const position = position_in(context, function, offset) orelse {
        const receiver = function.receiver() orelse return .fresh;
        const is_the_receiver = receiver.span().contains(offset);

        if (!is_the_receiver) return .fresh;
        return if (is_nested) .unknown else .{ .parameter = 0 };
    };

    if (is_nested) {
        if (position.variadic) return .unknown;

        const passed = passed_to(context, holder, position.ordinal);
        if (position.is_whole) return passed;
        return if (passed == .value) .{ .element = passed.value } else passed;
    }

    const ordinal = if (body.is_a_method) position.ordinal else position.ordinal + 1;

    if (position.is_whole) {
        return if (position.variadic) .{ .rest = ordinal } else .{ .parameter = ordinal };
    }

    return if (position.variadic) .unknown else .{ .within = ordinal };
}

fn passed_to(context: *const Context, function: View, position: u32) Declared {
    assert(function.index() < context.front.node_count());
    assert(position < parameter_count_max);

    const run = running(context, function) orelse return .unknown;

    if (run.argument == null) {
        var arguments = run.call.arguments();

        for (0..position) |_| _ = arguments.next() orelse return .fresh;

        return .{ .value = arguments.next() orelse return .fresh };
    }

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => {
            var arguments = run.call.arguments();

            for (0..parameter_count_max) |_| {
                const argument = arguments.next() orelse return .unknown;
                if (argument.span().contains(function.span().offset)) continue;

                return .{ .each = argument };
            }

            return .unknown;
        },
    }

    const name = run.call.name_text(context.source) orelse return .unknown;
    var arguments = run.call.arguments();
    const first = arguments.next() orelse return .unknown;

    if (scan.word_in(&folding_methods, name)) {
        if (position == 0) return .{ .value = arguments.next() orelse return .unknown };
    }

    if (first.index() != run.argument.?.index()) return .{ .each = first };
    return .{ .each = run.call.receiver() orelse return .unknown };
}

fn position_in(context: *const Context, function: View.Function, offset: u32) ?Position {
    assert(offset <= context.source.len);
    assert(function.view.index() < function.view.node_count());

    var parameters = function.parameters();
    var spanned: ?Position = null;

    for (0..parameter_count_max) |ordinal| {
        const parameter = parameters.next() orelse break;
        if (!parameter.span.contains(offset)) continue;

        var position: Position = .{
            .is_whole = false,
            .ordinal = @intCast(ordinal),
            .variadic = parameter.variadic,
        };

        if (parameter.name) |named| {
            position.is_whole = context.front_token(named).offset == offset;

            if (position.is_whole) return position;
        }

        if (spanned == null) spanned = position;
    }

    return spanned;
}

fn python_declared(body: *const Body, held: *const Held) Declared {
    assert(body.context.front.language == .python);
    assert(held.holder.index() <= held.below.index());

    const holder = held.holder.python;

    switch (holder.kind()) {
        .ann_assign => {
            return .{ .value = source_values.child_at(held.holder, 2) orelse return .fresh };
        },
        .arg => return parameter_at(body, holder.span().offset),
        .assign => {
            const value = held.holder.children().last() orelse return .unknown;
            if (value.index() == held.below.index()) return .unknown;
            return unpacked(held, value);
        },
        .async_for, .comprehension, .@"for" => {
            return .{ .each = source_values.child_at(held.holder, 1) orelse return .unknown };
        },
        .async_function_def, .class_def, .except_handler, .function_def => return .fresh,
        .aug_assign, .delete => return .kept,
        .match_as, .match_mapping, .match_star => return captured(held.node),
        .named_expr, .with_item => {
            const position: u32 = if (holder.kind() == .named_expr) 1 else 0;
            const value = source_values.child_at(held.holder, position) orelse return .unknown;

            return unpacked(held, value);
        },
        else => return .unknown,
    }
}

fn runs_its_argument(context: *const Context, call: *const View.Call) bool {
    assert(call.view.index() < context.front.node_count());

    return switch (context.front.language) {
        .go, .odin => true,
        .javascript, .python, .typescript => {
            const callee = call.callee() orelse return false;

            return assert_side_effects.runs_its_argument(context, callee);
        },
        else => false,
    };
}

fn script_declared(body: *const Body, held: *const Held) Declared {
    const context = body.context;
    const holder = held.holder.javascript;

    assert(held.holder.index() <= held.below.index());
    assert(held.below.index() < context.front.node_count());

    switch (holder.kind()) {
        .arrow_function, .formal_parameters, .optional_parameter, .required_parameter => {
            return parameter_at(body, held.node.span().offset);
        },
        .assignment_expression => {
            return unpacked(held, held.holder.children().last() orelse return .unknown);
        },
        .augmented_assignment_expression => {
            const target = held.holder.child_first() orelse return .unknown;
            const value = held.holder.children().last() orelse return .unknown;
            const operator = source_values.operator_between(context, &.{
                .left = target,
                .right = value,
            });

            const is_a_choice = scan.word_in(&choosing_marks, operator);

            return if (is_a_choice) .{ .value = value } else .kept;
        },
        .catch_clause, .class, .class_declaration, .enum_declaration => return .fresh,
        .for_in_statement => {
            return .{ .each = child_after(held) orelse return .unknown };
        },
        .function_declaration, .function_expression, .generator_function_declaration => {
            return .fresh;
        },
        .update_expression => return .kept,
        .variable_declarator => {
            const last = held.holder.children().last() orelse return .fresh;
            if (last.index() == held.below.index()) return .fresh;
            if (last.javascript.kind() == .type_annotation) return .fresh;
            return unpacked(held, last);
        },
        else => return .unknown,
    }
}

fn spells_an_assignment(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const text = context.text(context.tokens[index]);

    assert(text.len > 0);

    return std.mem.eql(u8, text, "=") or std.mem.eql(u8, text, ":=");
}

fn stores_of(context: *const Context, binding: u32) NameStores {
    const bindings = context.front.bindings();
    const memo = &context.function_effects.?.memo;

    assert(binding < bindings.count());
    assert(context.front.language != .python);

    if (memo.names.find(binding)) |known| return known.*;

    var references = bindings.references_of(binding);
    var stores: NameStores = .none;

    for (0..reference_count_max) |_| {
        const reference = references.next() orelse break;
        if (!reference.is_store) continue;

        stores.add(.{ .node = reference.node, .offset = reference.name.offset });
    }

    if (references.next()) |unread| stores.until = unread.name.offset;

    return memo.names.insert(binding, stores).*;
}

fn unpacked(held: *const Held, value: View) Declared {
    assert(held.node.index() < held.node.node_count());
    assert(value.index() < value.node_count());

    var paired: Paired = .{ .target = held.below, .value = value };

    for (0..climb_count_max) |_| {
        if (paired.target.index() == held.node.index()) return .{ .value = paired.value };

        const lists_both = is_a_list(paired.target) and is_a_list(paired.value);
        if (!lists_both) return .{ .element = paired.value };

        paired = pair_within(&paired, held.node.span().offset) orelse return .unknown;
    }

    return .unknown;
}
