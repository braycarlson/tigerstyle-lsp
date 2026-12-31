const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const javascript = @import("hand_overs_javascript.zig");
const support = @import("support.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const Context = @import("context.zig");
const Enclosures = @import("enclosures.zig");
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const parameter_count_max = scylla.limits.parameter_count_max;

alias_count: u32,
aliases: [hand_over_aliases_max]u32,
container_lengths: u64,
lengths: u64,
member_count: u32,
members: [hand_over_pairs_max]Member,
name_count: u32,
names: [hand_over_names_max]u32,
pair_count: u32,
pairs: [hand_over_pairs_max]Pair,
row_count: u32,
row_state: State,
rows: [hand_over_rows_max]NodeRow,
state: State,

const HandOvers = @This();

pub const DecoratorTail = struct {
    last: []const u8,
    previous: []const u8,
};

pub const Handing = struct {
    count: u32,
    owner: ?View,
};

const HandingOwners = struct {
    count: u32,
    first: u32,
    function: u32,

    const file_owner: u32 = std.math.maxInt(u32);

    fn add(owners: *HandingOwners, context: *const Context, offset: u32) void {
        assert(owners.count <= handing_owner_count_max);
        assert(offset <= context.source.len);

        if (owners.count == handing_owner_count_max) return;

        const owner = if (context.function_at(offset)) |held| held.index() else file_owner;
        if (owner == owners.function) return;

        if (owners.count > 0) {
            if (owner == owners.first) return;
        }

        if (owners.count == 0) owners.first = owner;

        owners.count += 1;
    }

    fn add_references(owners: *HandingOwners, context: *const Context, binding: u32) void {
        const bindings = context.front.bindings();

        assert(binding < bindings.count());

        var references = bindings.references_of(binding);

        for (0..bindings.reference_count()) |_| {
            const reference = references.next() orelse return;
            const name = reference.name;

            assert(name.end() <= context.source.len);

            if (!hands_over(context, .{
                .end = name.end(),
                .follow_aliases = true,
                .start = name.offset,
            })) continue;
            if (shadowed_by_a_parameter(context, name)) continue;

            owners.add(context, name.offset);
        }
    }

    fn add_qualified(owners: *HandingOwners, context: *const Context, path: Path) void {
        assert(path.name.end() <= context.source.len);

        const tokens = context.tokens;
        var names = context.identifiers_named(context.span_text(path.name));

        for (0..names.rows.len) |_| {
            const name = names.next() orelse return;
            const qualifier = qualifier_of(context, name) orelse continue;
            if (!names_the_container(context, path, qualifier)) continue;

            if (!hands_over(context, .{
                .end = tokens[name].end(),
                .follow_aliases = true,
                .start = tokens[qualifier].offset,
            })) continue;

            owners.add(context, tokens[qualifier].offset);
        }
    }

    fn add_members(owners: *HandingOwners, context: *const Context, path: Path) void {
        assert(is_script(context));
        assert(path.name.end() <= context.source.len);

        var accesses = context.listed(&.{
            .name = context.span_text(path.name),
            .role = .member_access,
        });

        for (0..accesses.remaining()) |_| {
            const access = context.view(accesses.next() orelse return);
            if (!js_member_reaches(context, access, path)) continue;

            if (!js_expression_hands_over(context, access, .{
                .follow_aliases = true,
                .in_place = false,
            })) continue;

            owners.add(context, access.span().offset);
        }
    }

    fn add_rust_macro_uses(
        owners: *HandingOwners,
        context: *const Context,
        function: View,
        row: *const scylla.Calls.Function,
    ) void {
        assert(row.node == function.index());
        assert(row.name.end() <= context.source.len);

        if (context.front.language != .rust) return;
        if (row.name.length == 0) return;

        const scope = rust_macro_scope_of(context, function);
        var names = context.macro_names(context.span_text(row.name), scope);
        var earlier: ?u32 = null;

        for (0..names.positions.remaining()) |_| {
            const index = names.next() orelse return;
            if (!rust_macro_name_hands_over(context, function, row, index, true)) continue;

            if (rust_macro_opens(context, .{ .after = earlier, .index = index, .scope = scope })) {
                owners.add(context, context.tokens[index].offset);
            }

            earlier = index;
        }
    }
};

const AliasTargets = struct {
    count: u32,
    spans: [alias_targets_max]Span,
};

const AliasWorklist = struct {
    visited: [alias_worklist_max]u32,
    visited_count: u32,
    work_count: u32,
    worklist: [alias_worklist_max]u32,

    fn init() AliasWorklist {
        return .{
            .visited = undefined,
            .visited_count = 0,
            .work_count = 0,
            .worklist = undefined,
        };
    }

    fn enqueue(state: *AliasWorklist, context: *const Context, targets: AliasTargets) void {
        assert(targets.count <= alias_targets_max);
        assert(state.work_count <= alias_worklist_max);

        for (targets.spans[0..targets.count]) |span| {
            if (context.function_at(span.offset) == null) continue;

            const binding = binding_at_span(context, span) orelse continue;
            if (state.seen(binding)) continue;
            if (state.work_count == alias_worklist_max) return;
            if (state.visited_count == alias_worklist_max) return;

            state.worklist[state.work_count] = binding;
            state.work_count += 1;
            state.visited[state.visited_count] = binding;
            state.visited_count += 1;
        }
    }

    fn seen(state: *const AliasWorklist, binding: u32) bool {
        assert(state.visited_count <= alias_worklist_max);
        assert(state.work_count <= state.visited_count);

        for (state.visited[0..state.visited_count]) |held| {
            if (held == binding) return true;
        }

        return false;
    }
};

const HandOverStep = union(enum) {
    alias: AliasTargets,
    no,
    yes,
};

const Path = struct {
    container: ?Span,
    name: Span,
    owner: u32,
};

const ContainerReference = struct {
    first: u32,
    reference: u32,
};

const ValueStep = enum { carries, owns, stops };

const JsStep = enum {
    decide,
    stop_false,
    unwrap,
    unwrap_typed,
};

const PythonTupleDispatch = struct {
    args_keyword: []const u8,
    arguments_position: u32,
    name: []const u8,
    target_keyword: []const u8,
    target_position: u32,
};

const NodeRow = struct {
    node: u32,
    position: u32,

    fn earlier(_: void, left: NodeRow, right: NodeRow) bool {
        if (left.node != right.node) return left.node < right.node;
        return left.position < right.position;
    }

    fn order(node: u32, held: NodeRow) std.math.Order {
        return std.math.order(node, held.node);
    }
};

const Member = struct {
    hash: u32,
    node: u32,
};

const Pair = struct {
    hash: u32,
    name: u32,
    token: u32,

    fn earlier(_: void, left: Pair, right: Pair) bool {
        return left.hash < right.hash;
    }

    fn order(hash: u32, pair: Pair) std.math.Order {
        return std.math.order(hash, pair.hash);
    }
};

pub const State = enum {
    built,
    overflowed,
    unbuilt,
};

const alias_targets_max: u32 = 8;
const alias_worklist_max: u32 = 16;
const container_file: u32 = std.math.maxInt(u32);
const hand_over_aliases_max: u32 = 64;
const hand_over_names_max: u32 = 2_048;
const hand_over_pairs_max: u32 = 1_024;
const hand_over_rows_max: u32 = 2_048;
const handing_owner_count_max: u32 = 2;
const container_layout_words = [_][]const u8{ "extern", "packed" };
const container_paren_count_max: u32 = 4;
const is_word = "is";
const not_word = "not";
const prong_arrow = "=>";
const python_test_depth_max: u32 = 16;
const prong_nesting_max: u32 = 8;
const rust_address_compare_name = "fn_addr_eq";
const rust_compared_count: u32 = 2;
const rust_compared_depth_max: u32 = 8;

const rust_macro_compare_names = [_][]const u8{
    "assert_eq",
    "assert_ne",
    "debug_assert_eq",
    "debug_assert_ne",
};

const rust_macro_skip_names = [_][]const u8{
    "cfg",
    "macro_rules",
    "stringify",
};

const python_arguments_keywords = [_][]const u8{ "args", "argument", "arguments" };

const python_tuple_dispatches = [_]PythonTupleDispatch{
    .{
        .args_keyword = "args",
        .arguments_position = 3,
        .name = "Process",
        .target_keyword = "target",
        .target_position = 1,
    },
    .{
        .args_keyword = "args",
        .arguments_position = 3,
        .name = "Thread",
        .target_keyword = "target",
        .target_position = 1,
    },
    .{
        .args_keyword = "args",
        .arguments_position = 2,
        .name = "Timer",
        .target_keyword = "function",
        .target_position = 1,
    },
    .{
        .args_keyword = "args",
        .arguments_position = 1,
        .name = "apply",
        .target_keyword = "func",
        .target_position = 0,
    },
    .{
        .args_keyword = "args",
        .arguments_position = 1,
        .name = "apply_async",
        .target_keyword = "func",
        .target_position = 0,
    },
};

const property_decorator_names = [_][]const u8{
    "abstractproperty",
    "cached_property",
    "deleter",
    "getter",
    "property",
    "setter",
};

const generic_scan_max: u32 = 256;
const js_operator_scan_max: u32 = 64;
const js_walk_depth_max: u32 = 128;
const path_lookbehind_max: u32 = 64;
const name_list_lookbehind_max: u32 = 1_024;
const default_word = "default";
const this_builtin = "@This";
const value_categories = [_]View.Category{ .name, .branch, .match };
const value_owner_steps_max: u32 = 32;
const this_call = "@This()";

pub fn begin(hand_overs: *HandOvers) void {
    hand_overs.row_state = .unbuilt;
    hand_overs.state = .unbuilt;

    assert(hand_overs.row_state == hand_overs.state);
}

pub fn covers(hand_overs: *HandOvers, context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);
    assert(hand_overs.state == .unbuilt or hand_overs.pair_count <= hand_over_pairs_max);

    return handed_over_through(context, function, .{ .hand_overs = hand_overs });
}

fn build(hand_overs: *HandOvers, context: *const Context) void {
    assert(hand_overs.state == .unbuilt);

    hand_overs.alias_count = 0;
    hand_overs.container_lengths = 0;
    hand_overs.lengths = 0;
    hand_overs.member_count = 0;
    hand_overs.name_count = 0;
    hand_overs.pair_count = 0;
    hand_overs.state = .overflowed;

    if (!hand_overs.names_collect(context)) return;
    if (!hand_overs.aliases_collect(context)) return;
    if (!hand_overs.pairs_collect(context)) return;

    if (is_script(context)) {
        if (!hand_overs.members_collect(context)) return;
    }

    hand_overs.state = .built;

    assert(hand_overs.pair_count <= hand_over_pairs_max);
}

fn row_of(
    hand_overs: *HandOvers,
    context: *const Context,
    function: View,
) ?*const scylla.Calls.Function {
    assert(function.span().end() <= context.source.len);

    if (hand_overs.row_state == .unbuilt) hand_overs.rows_collect(context);
    if (hand_overs.row_state != .built) return function_row_of(context, function);

    const node = function.index();
    const rows = hand_overs.rows[0..hand_overs.row_count];
    const first = std.sort.lowerBound(NodeRow, rows, node, NodeRow.order);

    assert(first <= rows.len);

    if (first == rows.len) return null;
    if (rows[first].node != node) return null;

    const row = &context.tables.functions()[rows[first].position];

    assert(row.node == node);

    return row;
}

fn rows_collect(hand_overs: *HandOvers, context: *const Context) void {
    const functions = context.tables.functions();

    assert(hand_overs.row_state == .unbuilt);

    hand_overs.row_count = 0;
    hand_overs.row_state = .overflowed;

    if (functions.len > hand_over_rows_max) return;

    for (functions, 0..) |row, position| {
        hand_overs.rows[hand_overs.row_count] = .{
            .node = row.node,
            .position = @intCast(position),
        };

        hand_overs.row_count += 1;
    }

    const rows = hand_overs.rows[0..hand_overs.row_count];

    std.sort.pdq(NodeRow, rows, {}, NodeRow.earlier);

    hand_overs.row_state = .built;

    assert(rows.len == functions.len);
}

fn names_collect(hand_overs: *HandOvers, context: *const Context) bool {
    assert(hand_overs.name_count == 0);

    for (context.tables.functions()) |*row| {
        const contained = row.container != null or row.container_node != null;
        if (!contained) continue;
        if (row.name.length == 0) continue;
        if (hand_overs.name_count == hand_over_names_max) return false;

        hand_overs.names[hand_overs.name_count] = name_hash(context.span_text(row.name));
        hand_overs.name_count += 1;
        hand_overs.lengths |= bit_of_length(row.name.length);

        if (row.container) |container| {
            hand_overs.container_lengths |= bit_of_length(container.length);
        }
    }

    const names = hand_overs.names[0..hand_overs.name_count];

    std.sort.pdq(u32, names, {}, std.sort.asc(u32));

    assert(names.len <= hand_over_names_max);

    return true;
}

fn aliases_collect(hand_overs: *HandOvers, context: *const Context) bool {
    const tokens = context.tokens;

    assert(hand_overs.alias_count == 0);

    for (context.token_index.identifiers()) |index| {
        if (!std.mem.eql(u8, context.text(tokens[index]), this_builtin)) continue;
        if (path_name_of(context, index) != null) continue;

        const assign = context.significant_before(index) orelse continue;
        if (!tokens[assign].is_punctuation(.assign)) continue;

        const name = context.significant_before(assign) orelse continue;
        if (tokens[name].kind != .identifier) continue;

        const keyword = context.significant_before(name) orelse continue;
        if (!declares_a_binding(tokens[keyword])) continue;
        if (hand_overs.alias_count == hand_over_aliases_max) return false;

        hand_overs.aliases[hand_overs.alias_count] = name;
        hand_overs.alias_count += 1;
    }

    assert(hand_overs.alias_count <= hand_over_aliases_max);

    return true;
}

fn pairs_collect(hand_overs: *HandOvers, context: *const Context) bool {
    assert(hand_overs.pair_count == 0);

    for (context.token_index.identifiers()) |index| {
        assert(context.tokens[index].kind == .identifier);

        if (!hand_overs.pair_add(context, index)) return false;
    }

    if (context.conventions.container_self_names.len > 0) {
        for (context.tokens, 0..) |token, position| {
            if (token.kind != .keyword) continue;
            if (!qualifies_a_path(context, token)) continue;
            if (!hand_overs.pair_add(context, @intCast(position))) return false;
        }
    }

    const pairs = hand_overs.pairs[0..hand_overs.pair_count];

    std.sort.pdq(Pair, pairs, {}, Pair.earlier);

    assert(pairs.len <= hand_over_pairs_max);

    return true;
}

fn members_collect(hand_overs: *HandOvers, context: *const Context) bool {
    assert(is_script(context));
    assert(hand_overs.member_count == 0);

    var expressions = context.views(.expression);

    for (0..expressions.remaining) |_| {
        const access = expressions.next() orelse break;
        const name = js_member_name(context, access) orelse continue;
        const hash = name_hash(context.span_text(name));

        if (!hand_overs.names_a_row(hash)) continue;

        if (!js_expression_hands_over(context, access, .{
            .follow_aliases = false,
            .in_place = false,
        })) continue;

        if (hand_overs.member_count == hand_over_pairs_max) return false;

        hand_overs.members[hand_overs.member_count] = .{ .hash = hash, .node = access.index() };
        hand_overs.member_count += 1;
    }

    assert(hand_overs.member_count <= hand_over_pairs_max);

    return true;
}

pub fn js_member_name(context: *const Context, access: View) ?Span {
    assert(is_script(context));
    assert(access.index() < context.front.node_count());

    if (javascript.is_plain(context, access)) return null;

    const name = javascript.name_of(context, access) orelse return null;

    assert(name.length > 0);

    return name;
}

fn pair_add(hand_overs: *HandOvers, context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(hand_overs.pair_count <= hand_over_pairs_max);

    if (index + 2 >= tokens.len) return true;

    const named = hand_overs.candidate_name_of(context, index) orelse return true;
    if (opens_a_call_at(tokens, named + 1)) return true;

    if (!hands_over_from(context, .{
        .end = tokens[named].end(),
        .follow_aliases = false,
        .leading = index,
    })) return true;

    if (hand_overs.pair_count == hand_over_pairs_max) return false;

    hand_overs.pairs[hand_overs.pair_count] = .{
        .hash = name_hash(context.text(tokens[named])),
        .name = named,
        .token = index,
    };

    hand_overs.pair_count += 1;

    return true;
}

fn candidate_name_of(hand_overs: *const HandOvers, context: *const Context, index: u32) ?u32 {
    const tokens = context.tokens;

    assert(index + 2 < tokens.len);
    assert(qualifies_a_path(context, tokens[index]));

    if (hand_overs.names_itself(context, index)) return path_name_of(context, index);
    if (hand_overs.name_count == 0) return null;
    if (hand_overs.container_lengths & bit_of_length(tokens[index].length) == 0) return null;
    if (hand_overs.lengths & bit_of_length(tokens[index + 2].length) == 0) return null;
    if (!separates_a_path(context, tokens[index + 1])) return null;
    if (!hand_overs.names_a_row(name_hash(context.text(tokens[index + 2])))) return null;

    return index + 2;
}

fn names_itself(hand_overs: *const HandOvers, context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(hand_overs.alias_count <= hand_over_aliases_max);

    const text = context.text(context.tokens[index]);

    if (std.mem.eql(u8, text, this_builtin)) return true;
    if (scan.word_listed(context.conventions.container_self_names, text)) return true;
    if (scan.word_listed(context.conventions.receiver_names, text)) return true;

    for (hand_overs.aliases[0..hand_overs.alias_count]) |alias| {
        if (std.mem.eql(u8, context.text(context.tokens[alias]), text)) return true;
    }

    return receiver_type_of(context, index) != null;
}

fn qualifies_a_path(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind == .identifier) return true;
    if (token.kind != .keyword) return false;
    return scan.word_listed(context.conventions.container_self_names, context.text(token));
}

fn names_a_row(hand_overs: *const HandOvers, hash: u32) bool {
    const names = hand_overs.names[0..hand_overs.name_count];
    const first = std.sort.lowerBound(u32, names, hash, order_of_hash);

    assert(names.len <= hand_over_names_max);
    assert(first <= names.len);

    if (first == names.len) return false;
    return names[first] == hash;
}

fn qualified(hand_overs: *const HandOvers, context: *const Context, path: Path) bool {
    assert(path.name.end() <= context.source.len);

    const named = context.span_text(path.name);
    const hash = name_hash(named);
    const pairs = hand_overs.pairs[0..hand_overs.pair_count];
    const first = std.sort.lowerBound(Pair, pairs, hash, Pair.order);

    assert(hand_overs.state == .built);
    assert(first <= pairs.len);

    for (pairs[first..]) |pair| {
        if (pair.hash != hash) break;

        assert(pair.name < context.tokens.len);
        assert(pair.token < pair.name);

        if (!std.mem.eql(u8, context.text(context.tokens[pair.name]), named)) continue;
        if (names_the_container(context, path, pair.token)) return true;
    }

    for (hand_overs.members[0..hand_overs.member_count]) |member| {
        if (member.hash != hash) continue;
        if (js_member_reaches(context, context.view(member.node), path)) return true;
    }

    return false;
}

fn js_member_reaches(context: *const Context, access: View, path: Path) bool {
    assert(access.index() < context.front.node_count());
    assert(is_script(context));
    assert(path.name.end() <= context.source.len);

    const name = js_member_name(context, access) orelse return false;
    if (!std.mem.eql(u8, context.span_text(name), context.span_text(path.name))) return false;

    return javascript.reaches(context, access, .{
        .container = path.container,
        .owner = path.owner,
    });
}

fn js_members_hand_over(context: *const Context, path: Path) bool {
    assert(is_script(context));
    assert(path.name.end() <= context.source.len);

    var accesses = context.listed(&.{
        .name = context.span_text(path.name),
        .role = .member_access,
    });

    for (0..accesses.remaining()) |_| {
        const access = context.view(accesses.next() orelse return false);
        if (!js_member_reaches(context, access, path)) continue;

        if (js_expression_hands_over(context, access, .{
            .follow_aliases = false,
            .in_place = false,
        })) return true;
    }

    return false;
}

fn names_the_container(context: *const Context, path: Path, qualifier: u32) bool {
    assert(qualifier < context.tokens.len);
    assert(path.name.end() <= context.source.len);

    if (path.container) |container| {
        const held = context.span_text(container);

        assert(held.len > 0);

        if (std.mem.eql(u8, context.text(context.tokens[qualifier]), held)) return true;
        if (receiver_type_of(context, qualifier)) |spelled| return std.mem.eql(u8, spelled, held);
    }

    const denoted = denoted_container(context, qualifier) orelse return false;

    return denoted == path.owner;
}

fn receiver_type_of(context: *const Context, qualifier: u32) ?[]const u8 {
    assert(qualifier < context.tokens.len);

    const bound = bound_of(context, qualifier) orelse return null;
    if (bound.class != .parameter) return null;

    const declaration = context.view(bound.node).parent() orelse return null;
    const list = declaration.parent() orelse return null;
    const function = list.ancestor_of(.function) orelse return null;
    const held = function.as_function() orelse return null;
    const receiver = held.receiver() orelse return null;
    if (receiver.index() != list.index()) return null;

    const spelled = declaration.type_of() orelse return null;

    assert(declaration.index() > list.index());

    for (context.tokens_in(spelled.span())) |token| {
        if (token.kind == .identifier) return context.text(token);
    }

    return null;
}

fn bound_of(context: *const Context, qualifier: u32) ?scylla.Front.Bindings.Binding {
    assert(qualifier < context.tokens.len);

    const token = context.tokens[qualifier];
    if (token.kind != .identifier) return null;

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(.{
        .length = token.length,
        .offset = token.offset,
    }) orelse return null;

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |index| bindings.at(index),
        else => return null,
    };

    if (bound.node >= context.front.node_count()) return null;

    assert(reference < bindings.reference_count());

    return bound;
}

fn denoted_container(context: *const Context, qualifier: u32) ?u32 {
    assert(qualifier < context.tokens.len);

    const token = context.tokens[qualifier];
    const text = context.text(token);

    if (std.mem.eql(u8, text, this_builtin)) return container_at(context, token.offset);

    if (scan.word_listed(context.conventions.container_self_names, text)) {
        return container_at(context, token.offset);
    }

    const bound = bound_of(context, qualifier) orelse return null;
    const node = context.view(bound.node);

    if (scan.word_listed(context.conventions.receiver_names, text)) {
        if (bound.class != .parameter) return null;

        const class = node.ancestor_of(.@"struct") orelse return null;

        return class.index();
    }

    const declaring = node.declaring_of();
    const declaration = declaring.as_declaration() orelse return null;
    const value = declaration.value() orelse return null;
    if (!std.mem.eql(u8, scan.trim_ascii(value.text(context.source)), this_call)) return null;

    return container_of(declaring);
}

fn container_of(view: View) u32 {
    assert(view.index() < view.node_count());

    const class = view.ancestor_of(.@"struct") orelse return container_file;

    assert(class.index() < view.index());

    return class.index();
}

fn container_at(context: *const Context, offset: u32) u32 {
    assert(offset <= context.source.len);

    if (is_script(context)) return js_container_at(context, offset);

    const slot = Enclosures.slot_of(.@"struct").?;

    const found = switch (context.enclosures.innermost(context.front, .{
        .offset = offset,
        .slot = slot,
    })) {
        .absent => return container_file,
        .found => |position| context.view(position),
        .unordered => struct_covering(context, offset) orelse return container_file,
    };

    assert(found.category() == .@"struct");
    assert(found.span().contains(offset));

    return found.index();
}

fn is_script(context: *const Context) bool {
    const language = context.front.language;

    assert(context.source.len <= std.math.maxInt(u32));

    return language == .javascript or language == .typescript;
}

fn js_object_around(value: View) ?u32 {
    assert(value.index() < value.node_count());

    const pair = value.parent() orelse return null;
    if (pair.javascript.kind() != .pair) return null;

    const key = pair.child_first() orelse return null;
    if (key.index() == value.index()) return null;

    const object = pair.parent() orelse return null;
    if (object.javascript.kind() != .object) return null;

    return object.index();
}

pub fn js_container_at(context: *const Context, offset: u32) u32 {
    assert(is_script(context));
    assert(offset <= context.source.len);

    if (offset == context.source.len) return container_file;

    var current = js_node_covering(context, .{
        .end = offset + 1,
        .start = offset,
    }) orelse return container_file;

    for (0..js_walk_depth_max) |_| {
        switch (current.javascript.kind()) {
            .abstract_class_declaration, .class, .class_declaration => return current.index(),
            .method_definition => {
                if (current.parent()) |parent| {
                    if (parent.javascript.kind() == .object) return parent.index();
                }
            },
            .function_expression, .generator_function => {
                const wrapped = js_unwrap_parens_up(current);

                if (js_object_around(wrapped)) |object| return object;
            },
            else => {},
        }

        current = current.parent() orelse return container_file;
    }

    return container_file;
}

fn struct_covering(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);

    var found: ?View = null;
    var structs = context.views(.@"struct");

    for (0..structs.remaining) |_| {
        const held = structs.next() orelse break;
        const span = held.span();
        if (!span.contains(offset)) continue;

        if (found) |inner| {
            if (inner.span().offset > span.offset) continue;
        }

        found = held;
    }

    if (found) |held| assert(held.span().contains(offset));

    return found;
}

fn path_name_of(context: *const Context, qualifier: u32) ?u32 {
    const tokens = context.tokens;

    assert(qualifier < tokens.len);

    var separator = qualifier + 1;

    if (std.mem.eql(u8, context.text(tokens[qualifier]), this_builtin)) {
        if (qualifier + 2 >= tokens.len) return null;
        if (!tokens[qualifier + 1].is_punctuation(.paren_open)) return null;
        if (!tokens[qualifier + 2].is_punctuation(.paren_close)) return null;

        separator = qualifier + 3;
    }

    if (separator + 1 >= tokens.len) return null;
    if (!separates_a_path(context, tokens[separator])) return null;
    if (tokens[separator + 1].kind != .identifier) return null;

    assert(separator + 1 > qualifier);

    return separator + 1;
}

fn qualifier_of(context: *const Context, name: u32) ?u32 {
    const tokens = context.tokens;

    assert(name < tokens.len);

    for ([_]u32{ 2, 4 }) |distance| {
        if (name < distance) return null;

        const qualifier = name - distance;
        if (!qualifies_a_path(context, tokens[qualifier])) continue;
        if (path_name_of(context, qualifier) != name) continue;

        assert(qualifier < name);

        return qualifier;
    }

    return null;
}

fn path_of(function: View, row: *const scylla.Calls.Function) Path {
    assert(row.node == function.index());
    assert(row.name.length > 0);

    const owner = if (function == .javascript)
        row.container_node orelse container_of(function)
    else
        container_of(function);

    return .{
        .container = row.container,
        .name = row.name,
        .owner = owner,
    };
}

pub fn value_hands_over(context: *const Context, options: struct { last: u32, start: u32 }) bool {
    assert(options.start < options.last);
    assert(options.last < context.tokens.len);

    return hands_over_after(context, .{
        .end = context.tokens[options.last].end(),
        .follow_aliases = false,
        .leading = options.start,
        .leading_first = options.start,
    });
}

pub fn handed_over(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    return handed_over_through(context, function, .{ .hand_overs = null });
}

pub fn handing_of(context: *const Context, function: View) Handing {
    assert(function.as_function() != null);
    assert(function.index() < context.front.node_count());

    if (is_property(context, function)) return .{ .count = 0, .owner = null };

    if (handed_over_in_place(context, function)) {
        return .{ .count = 1, .owner = function.enclosing_function() };
    }

    var owners: HandingOwners = .{ .count = 0, .first = 0, .function = function.index() };

    if (container_reference(context, function)) |named| {
        const token = context.tokens[named.reference];

        if (hands_over_after(context, .{
            .end = token.end(),
            .follow_aliases = true,
            .leading = named.reference,
            .leading_first = named.first,
        })) {
            owners.add(context, token.offset);
        }
    }

    if (function_row_of(context, function)) |row| {
        if (row.binding) |binding| {
            owners.add_references(context, binding);
        } else if (function == .javascript) {
            if (js_assigned_binding(context, function)) |binding| {
                owners.add_references(context, binding);
            }
        } else {}

        if (row.name.length > 0) {
            const path = path_of(function, row);

            owners.add_qualified(context, path);

            if (is_script(context)) owners.add_members(context, path);

            owners.add_rust_macro_uses(context, function, row);
        }
    } else if (function == .javascript) {
        if (js_assigned_binding(context, function)) |binding| {
            owners.add_references(context, binding);
        }
    } else {}

    assert(owners.count <= handing_owner_count_max);

    if (owners.count != 1) return .{ .count = owners.count, .owner = null };
    if (owners.first == HandingOwners.file_owner) return .{ .count = 1, .owner = null };
    return .{ .count = 1, .owner = context.view(owners.first) };
}

pub fn called_directly(context: *const Context, function: View) bool {
    assert(function.as_function() != null);

    const row = function_row_of(context, function) orelse return false;
    const binding = row.binding orelse return false;
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    var references = bindings.references_of(binding);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse return false;

        if (is_script(context)) {
            if (js_is_direct_call(context, reference.name)) return true;

            continue;
        }

        if (context.lexer_index_at(reference.name.offset)) |leading| {
            const first = path_start(context, leading);

            if (decorates_as_callee(context, .{
                .end = reference.name.end(),
                .first = first,
            })) return true;
        }

        const after = context.significant_from(reference.name.end()) orelse continue;
        if (context.tokens[after].is_punctuation(.paren_open)) return true;
    }

    return false;
}

pub fn decorator_hands_over(context: *const Context, decorator: View) bool {
    assert(decorator.category() == .attribute);
    assert(decorator.span().end() <= context.source.len);

    if (!context.conventions.decorators_hand_over) return false;
    return hands_to(context, decorator);
}

fn handed_over_through(
    context: *const Context,
    function: View,
    options: struct { hand_overs: ?*HandOvers },
) bool {
    assert(function.span().end() <= context.source.len);

    const held = function.as_function() orelse return false;

    assert(function.index() < context.front.node_count());

    if (!found_handed_over(context, function, options.hand_overs)) return false;
    return held.body() != null;
}

fn found_handed_over(context: *const Context, function: View, hand_overs: ?*HandOvers) bool {
    assert(function.as_function() != null);
    assert(function.index() < context.front.node_count());

    if (is_property(context, function)) return false;
    if (handed_over_in_place(context, function)) return true;
    if (handed_to_a_decorator(context, function)) return true;
    if (handed_over_through_its_container(context, function)) return true;

    if (function == .javascript) {
        if (js_assigned_binding(context, function)) |binding| {
            if (referenced_uncalled(context, binding)) return true;
        }
    }

    const row = row_through(context, function, hand_overs) orelse return false;

    assert(row.node == function.index());

    if (row.binding) |binding| {
        if (referenced_uncalled(context, binding)) return true;
    }

    if (row.name.length == 0) return false;
    if (rust_macro_hands_over(context, function, row)) return true;

    const path = path_of(function, row);

    if (hand_overs) |index| {
        if (index.state == .unbuilt) index.build(context);
        if (index.state == .built) return index.qualified(context, path);
    }

    if (qualified_uncalled(context, path)) return true;
    return is_script(context) and js_members_hand_over(context, path);
}

fn handed_to_a_decorator(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    if (!context.conventions.decorators_hand_over) return false;

    var children = function.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.category() != .attribute) break;
        if (hands_to(context, child)) return true;
    }

    var decorators = function.attributes_before();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        if (hands_to(context, decorator)) return true;
    }

    return false;
}

fn hands_to(context: *const Context, decorator: View) bool {
    assert(decorator.category() == .attribute);
    assert(decorator.span().end() <= context.source.len);

    const tail = decorator_tail(context, decorator);
    const registering = context.conventions.decorator_registering_names;

    assert(tail.last.len <= decorator.span().length);

    if (scan.word_listed(context.conventions.decorator_wrapper_names, tail.last)) return false;
    if (registering.len == 0) return true;
    if (scan.word_listed(registering, tail.last)) return true;
    if (tail.previous.len == 0) return false;
    if (scan.word_listed(registering, tail.previous)) return true;
    return reached_through_a_created_object(context, decorator);
}

pub fn is_property(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);
    assert(function.index() < context.front.node_count());

    if (function == .javascript) return js_is_accessor(context, function);
    if (context.front.language != .python) return false;
    if (function.category() != .function) return false;

    var decorators = function.attributes_before();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        if (decorates_as_property(context, decorator)) return true;
    }

    return false;
}

pub fn python_decorator_tail(context: *const Context, decorator: View) DecoratorTail {
    assert(decorator == .python);
    assert(decorator.category() == .attribute);
    assert(decorator.span().end() <= context.source.len);

    const empty: DecoratorTail = .{ .last = "", .previous = "" };
    const target = python_decorator_target(decorator.python) orelse return empty;

    return switch (target.kind()) {
        .name_node => if (target.token_first(.identifier)) |token|
            .{ .last = context.front_text(token), .previous = "" }
        else
            empty,
        .attribute => if (target.token_first(.identifier)) |member|
            .{
                .last = context.front_text(member),
                .previous = python_attribute_previous(context, target),
            }
        else
            empty,
        else => empty,
    };
}

fn python_attribute_previous(context: *const Context, attribute: scylla.python.View) []const u8 {
    assert(attribute.kind() == .attribute);
    assert(attribute.span().end() <= context.source.len);

    const raw_base = attribute.child_first() orelse return "";
    const base = raw_base.unwrap_parenthesized();

    return switch (base.kind()) {
        .attribute, .name_node => if (base.token_first(.identifier)) |token|
            context.front_text(token)
        else
            "",
        else => "",
    };
}

fn decorates_as_property(context: *const Context, decorator: View) bool {
    assert(decorator.category() == .attribute);
    assert(decorator.span().end() <= context.source.len);

    const tail = decorator_tail(context, decorator);

    assert(tail.last.len <= decorator.span().length);

    return scan.word_in(&property_decorator_names, tail.last);
}

fn decorator_tail(context: *const Context, decorator: View) DecoratorTail {
    assert(decorator.category() == .attribute);
    assert(decorator.span().end() <= context.source.len);

    if (decorator == .python) return python_decorator_tail(context, decorator);

    const dotted = decorator_path(context, decorator);
    const dot = std.mem.findScalarLast(u8, dotted, '.');
    const last = scan.trim_ascii(if (dot) |at| dotted[at + 1 ..] else dotted);

    assert(last.len <= dotted.len);

    const path = dotted[0 .. dot orelse return .{ .last = last, .previous = "" }];
    const owner = if (std.mem.findScalarLast(u8, path, '.')) |at| path[at + 1 ..] else path;

    return .{ .last = last, .previous = scan.trim_ascii(owner) };
}

fn decorator_path(context: *const Context, decorator: View) []const u8 {
    assert(decorator != .python);
    assert(decorator.category() == .attribute);
    assert(decorator.span().end() <= context.source.len);

    const text = scan.trim_ascii(decorator.text(context.source));
    const prefix = context.grammar.decorator_prefix;
    const bare = if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else text;
    const callee = if (std.mem.findScalar(u8, bare, '(')) |open| bare[0..open] else bare;
    const dotted = scan.trim_ascii(callee);

    assert(dotted.len <= text.len);

    return dotted;
}

fn python_decorator_target(decorator: scylla.python.View) ?scylla.python.View {
    assert(decorator.kind() == .decorator);

    const expression = decorator.child_first() orelse return null;
    const unwrapped = expression.unwrap_parenthesized();

    const target = if (unwrapped.as_call()) |call|
        if (call.callee()) |callee| callee.unwrap_parenthesized() else unwrapped
    else
        unwrapped;

    assert(target.index() >= decorator.index());

    return target;
}

fn decorator_head_token(context: *const Context, decorator: View) ?u32 {
    assert(decorator.category() == .attribute);
    assert(decorator.span().end() <= context.source.len);

    if (decorator == .python) {
        var current = python_decorator_target(decorator.python) orelse return null;

        for (0..path_lookbehind_max) |_| {
            if (current.kind() != .attribute) break;

            const object = current.child_first() orelse return null;

            current = object.unwrap_parenthesized();
        }

        if (current.kind() != .name_node) return null;
        return context.lexer_index_at(current.span().offset);
    }

    const prefix = context.lexer_index_from(decorator.span().offset);
    if (prefix >= context.tokens.len) return null;
    return context.significant_after(prefix);
}

fn reached_through_a_created_object(context: *const Context, decorator: View) bool {
    assert(decorator.category() == .attribute);
    assert(decorator.span().end() <= context.source.len);

    const head = decorator_head_token(context, decorator) orelse return false;
    const bound = bound_of(context, head) orelse return false;
    const declaring = context.view(bound.node).declaring_of();
    const declaration = declaring.as_declaration() orelse return false;
    const value = declaration.value() orelse return false;

    assert(head < context.tokens.len);

    return value.category() == .call;
}

fn handed_over_through_its_container(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    const named = container_reference(context, function) orelse return false;
    const token = context.tokens[named.reference];

    assert(token.kind == .identifier);
    assert(token.offset > function.span().offset);

    return hands_over_after(context, .{
        .end = token.end(),
        .follow_aliases = false,
        .leading = named.reference,
        .leading_first = named.first,
    });
}

fn container_reference(context: *const Context, function: View) ?ContainerReference {
    assert(function.span().end() <= context.source.len);

    const tokens = context.tokens;
    const named = function.name_token() orelse return null;
    const name = context.front_text(named);
    const enclosing = context.pairs.enclosing_at(function.span().offset) orelse return null;

    assert(name.len > 0);
    assert(enclosing.open < tokens.len);

    if (tokens[enclosing.open].kind != .block_start) return null;

    const close = context.pairs.partner_of(enclosing.open) orelse return null;
    const wrapped = container_wrapped(context, .{ .close = close, .open = enclosing.open });
    const end = if (wrapped) |range| range.end else close;
    const dot = context.significant_after(end) orelse return null;
    const reference = context.significant_after(dot) orelse return null;

    if (!tokens[dot].is_punctuation(.dot)) return null;
    if (tokens[reference].kind != .identifier) return null;
    if (!std.mem.eql(u8, context.text(tokens[reference]), name)) return null;

    assert(reference > close);

    const first = if (wrapped) |range| range.start else reference;

    return .{ .first = first, .reference = reference };
}

fn container_wrapped(
    context: *const Context,
    options: struct { close: u32, open: u32 },
) ?Context.TokenRange {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const header = container_header_start(context, options.open) orelse return null;
    var wrapped: Context.TokenRange = .{ .end = options.close, .start = header };

    for (0..container_paren_count_max) |_| {
        const paren = context.significant_after(wrapped.end) orelse break;
        if (!context.tokens[paren].is_punctuation(.paren_close)) break;

        const partner = context.pairs.partner_of(paren) orelse break;
        const inner = context.significant_after(partner) orelse break;
        if (inner != wrapped.start) break;

        wrapped = .{ .end = paren, .start = partner };
    }

    assert(wrapped.start < options.open);
    assert(wrapped.end >= options.close);

    return wrapped;
}

fn container_header_start(context: *const Context, open: u32) ?u32 {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(tokens[open].kind == .block_start);

    var keyword = context.significant_before(open) orelse return null;

    if (tokens[keyword].is_punctuation(.paren_close)) {
        const partner = context.pairs.partner_of(keyword) orelse return null;

        keyword = context.significant_before(partner) orelse return null;
    }

    if (!tokens[keyword].is_keyword(.@"struct")) return null;

    var start = keyword;

    for (0..support.modifier_count_max) |_| {
        const before = context.significant_before(start) orelse break;
        if (!scan.word_listed(&container_layout_words, context.text(tokens[before]))) break;

        start = before;
    }

    assert(start <= keyword);

    return start;
}

fn row_through(
    context: *const Context,
    function: View,
    hand_overs: ?*HandOvers,
) ?*const scylla.Calls.Function {
    assert(function.index() < context.front.node_count());

    if (hand_overs) |index| return index.row_of(context, function);
    return function_row_of(context, function);
}

fn function_row_of(context: *const Context, function: View) ?*const scylla.Calls.Function {
    assert(function.span().end() <= context.source.len);

    const row = context.tables.function_at(function.index()) orelse return null;

    assert(row.name.end() <= context.source.len);

    return row;
}

fn referenced_uncalled(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    var references = bindings.references_of(binding);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse return false;

        assert(reference.name.end() <= context.source.len);

        if (!hands_over(context, .{
            .end = reference.name.end(),
            .follow_aliases = false,
            .start = reference.name.offset,
        })) continue;

        if (!shadowed_by_a_parameter(context, reference.name)) return true;
    }

    return false;
}

fn handed_over_in_place(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    if (function == .javascript) return js_handed_over_in_place(context, function);

    const start = context.lexer_index_from(function.span().offset);
    if (start >= context.tokens.len) return false;

    const before = context.significant_before(start) orelse return false;

    assert(before < start);
    assert(context.tokens[before].end() <= context.tokens[start].offset);

    if (!fills_a_slot(context, before)) return false;
    if (declares_in_a_scope(function)) return false;
    return !opens_with_its_name(context, start);
}

fn fills_a_slot(context: *const Context, before: u32) bool {
    assert(before < context.tokens.len);

    const token = context.tokens[before];

    assert(token.end() <= context.source.len);

    if (token.is_punctuation(.paren_open)) return true;
    if (token.is_punctuation(.comma)) return true;
    if (token.is_punctuation(.colon)) return !context.is_path_separator(token);
    if (!token.is_punctuation(.assign)) return false;

    const target = context.significant_before(before) orelse return false;
    const dot = context.significant_before(target) orelse return false;

    return context.tokens[dot].is_punctuation(.dot);
}

fn opens_with_its_name(context: *const Context, start: u32) bool {
    assert(start < context.tokens.len);

    var cursor = start;

    for (0..support.modifier_count_max) |_| {
        if (!context.tokens[cursor].is_keyword(.other)) break;

        cursor = context.significant_after(cursor) orelse return false;
    }

    assert(cursor >= start);

    return context.tokens[cursor].kind == .identifier;
}

fn declares_in_a_scope(function: View) bool {
    assert(function.index() < function.node_count());

    const parent = function.parent() orelse return true;

    assert(parent.index() < function.index());
    assert(parent.span().offset <= function.span().offset);

    return switch (parent.category()) {
        .block, .file, .@"struct" => true,
        else => false,
    };
}

fn bit_of_length(length: u32) u64 {
    const shift: u6 = @intCast(@min(length, 63));
    const bit = @as(u64, 1) << shift;

    assert(@popCount(bit) == 1);

    return bit;
}

fn opens_a_call_at(tokens: []const Token, index: u32) bool {
    if (index >= tokens.len) return false;
    return tokens[index].is_punctuation(.paren_open);
}

fn name_hash(text: []const u8) u32 {
    assert(text.len > 0);

    return std.hash.Fnv1a_32.hash(text);
}

fn order_of_hash(hash: u32, held: u32) std.math.Order {
    return std.math.order(hash, held);
}

fn shadowed_by_a_parameter(context: *const Context, name: Span) bool {
    assert(name.end() <= context.source.len);

    const enclosing = context.function_at(name.offset) orelse return false;
    const held = enclosing.as_function() orelse return false;
    const named = context.span_text(name);
    var parameters = held.parameters();

    assert(named.len > 0);
    assert(enclosing.span().offset <= name.offset);

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse return false;
        const declared = parameter.name orelse continue;
        if (std.mem.eql(u8, context.front_text(declared), named)) return true;
    }

    return false;
}

fn qualified_uncalled(context: *const Context, path: Path) bool {
    assert(path.name.end() <= context.source.len);

    const tokens = context.tokens;
    var names = context.identifiers_named(context.span_text(path.name));

    for (0..names.rows.len) |_| {
        const name = names.next() orelse return false;
        const qualifier = qualifier_of(context, name) orelse continue;
        if (!names_the_container(context, path, qualifier)) continue;

        if (hands_over(context, .{
            .end = tokens[name].end(),
            .follow_aliases = false,
            .start = tokens[qualifier].offset,
        })) return true;
    }

    return false;
}

fn hands_over(
    context: *const Context,
    options: struct { end: u32, follow_aliases: bool, start: u32 },
) bool {
    assert(options.start < options.end);
    assert(options.end <= context.source.len);

    const leading = context.lexer_index_at(options.start) orelse return false;
    if (context.tokens[leading].kind == .string) return false;
    if (context.tokens[leading].offset >= options.end) return false;

    return hands_over_from(context, .{
        .end = options.end,
        .follow_aliases = options.follow_aliases,
        .leading = leading,
    });
}

fn hands_over_from(
    context: *const Context,
    options: struct { end: u32, follow_aliases: bool, leading: u32 },
) bool {
    assert(options.leading < context.tokens.len);

    return hands_over_after(context, .{
        .end = options.end,
        .follow_aliases = options.follow_aliases,
        .leading = options.leading,
        .leading_first = path_start(context, options.leading),
    });
}

fn hands_over_after(
    context: *const Context,
    options: struct { end: u32, follow_aliases: bool, leading: u32, leading_first: u32 },
) bool {
    assert(options.leading < context.tokens.len);
    assert(options.leading_first <= options.leading);
    assert(context.tokens[options.leading].offset < options.end);

    if (is_script(context)) {
        return js_hands_over(context, .{
            .end = options.end,
            .follow_aliases = options.follow_aliases,
            .start = context.tokens[options.leading].offset,
        });
    }

    return switch (hand_over_step_after(context, .{
        .end = options.end,
        .leading = options.leading,
        .leading_first = options.leading_first,
    })) {
        .yes => true,
        .no => false,
        .alias => |targets| options.follow_aliases and local_aliases_hand_over(context, targets),
    };
}

fn hand_over_step(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) HandOverStep {
    assert(options.start < options.end);
    assert(options.end <= context.source.len);

    if (is_script(context)) {
        const node = js_node_covering(context, .{
            .end = options.end,
            .start = options.start,
        }) orelse return .no;

        if (node.span().end() != options.end) return .no;
        return js_expression_step_result(context, node, false);
    }

    const leading = context.lexer_index_at(options.start) orelse return .no;
    if (context.tokens[leading].kind == .string) return .no;
    if (context.tokens[leading].offset >= options.end) return .no;

    return hand_over_step_after(context, .{
        .end = options.end,
        .leading = leading,
        .leading_first = path_start(context, leading),
    });
}

fn hand_over_step_after(
    context: *const Context,
    options: struct { end: u32, leading: u32, leading_first: u32 },
) HandOverStep {
    assert(options.leading < context.tokens.len);
    assert(options.leading_first <= options.leading);
    assert(context.tokens[options.leading].offset < options.end);

    var start = options.leading;
    var first = options.leading_first;
    var stop = options.end;

    for (0..prong_nesting_max) |_| {
        if (!hands_over_at(context, .{ .end = stop, .leading = start })) return .no;

        const head = address_unwrapped(context, first);

        if (follows_a_comparison(context, head)) return .no;
        if (rust_compares_addresses(context, head)) return .no;

        if (value_owner(context, .{ .first = head, .stop = stop })) |owner| {
            const span = owner.span();

            assert(span.end() <= context.source.len);

            start = context.lexer_index_from(span.offset);
            first = start;
            stop = span.end();

            continue;
        }

        if (!follows_a_prong(context, head)) {
            return hand_over_unlisted_step(context, .{ .end = stop, .first = head });
        }

        const owner = prong_owner(context, head) orelse return .no;
        const span = owner.span();

        assert(span.offset < context.tokens[head].offset);
        assert(span.end() <= context.source.len);

        start = context.lexer_index_from(span.offset);
        first = path_start(context, start);
        stop = span.end();
    }

    return .no;
}

fn value_owner(context: *const Context, options: struct { first: u32, stop: u32 }) ?View {
    assert(options.first < context.tokens.len);
    assert(options.stop <= context.source.len);

    const offset = context.tokens[options.first].offset;
    var current = value_node_at(context, options.first) orelse return null;
    var found: ?View = null;

    for (0..value_owner_steps_max) |_| {
        const parent = current.parent() orelse return found;
        const span = parent.span();

        assert(parent.index() < current.index());

        const is_inside = offset <= span.offset and span.end() <= options.stop;

        if (!is_inside) {
            switch (value_step_of(context, &.{ .owner = parent, .value = current })) {
                .carries => {},
                .owns => found = parent,
                .stops => return found,
            }
        }

        current = parent;
    }

    return found;
}

fn value_node_at(context: *const Context, first: u32) ?View {
    assert(first < context.tokens.len);
    assert(value_categories.len > 0);

    const token = context.tokens[first];

    const leading = if (token.is_punctuation(.ampersand))
        context.significant_after(first) orelse return null
    else
        first;

    for (value_categories) |category| {
        if (context.view_at(category, context.tokens[leading].offset)) |held| return held;
    }

    return null;
}

fn value_step_of(
    context: *const Context,
    options: *const struct { owner: View, value: View },
) ValueStep {
    assert(options.owner.index() < options.value.index());
    assert(options.value.span().end() <= context.source.len);

    return switch (options.owner) {
        .go, .javascript => .stops,
        .odin => |held| switch (held.kind()) {
            .parenthesized_expression => .owns,
            .ternary_expression => if (is_condition(context, options.value)) .stops else .owns,
            else => .stops,
        },
        .python => |held| switch (held.kind()) {
            .if_exp => if (is_condition(context, options.value)) .stops else .owns,
            else => .stops,
        },
        .rust => |held| switch (held.kind()) {
            .block => if (ends_a_block(context, &.{
                .block = options.owner,
                .value = options.value,
            })) .carries else .stops,
            .expr_block, .expr_paren => .owns,
            .expr_if => if (is_child_first(&.{
                .owner = options.owner,
                .value = options.value,
            })) .stops else .owns,
            else => .stops,
        },
        .zig => |held| switch (held.kind()) {
            .@"catch", .@"orelse", .grouped_expression => .owns,
            .@"if" => if (is_child_first(&.{
                .owner = options.owner,
                .value = options.value,
            })) .stops else .owns,
            else => .stops,
        },
    };
}

fn is_child_first(options: *const struct { owner: View, value: View }) bool {
    assert(options.owner.index() < options.value.index());
    assert(options.owner.node_count() == options.value.node_count());

    const first = options.owner.child_first() orelse return false;

    return first.index() == options.value.index();
}

fn is_condition(context: *const Context, value: View) bool {
    assert(value.index() < value.node_count());

    const span = value.span();

    assert(span.offset < span.end());
    assert(span.end() <= context.source.len);

    if (context.significant_from(span.end())) |after| {
        if (std.mem.eql(u8, context.text(context.tokens[after]), "?")) return true;
    }

    const first = context.lexer_index_from(span.offset);
    const before = context.significant_before(first) orelse return false;

    return context.tokens[before].is_keyword(.branch);
}

fn ends_a_block(context: *const Context, options: *const struct { block: View, value: View }) bool {
    assert(options.block.index() < options.value.index());
    assert(options.value.span().end() <= options.block.span().end());

    const after = context.significant_from(options.value.span().end()) orelse return false;

    return context.tokens[after].end() == options.block.span().end();
}

fn address_unwrapped(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    const before = context.significant_before(index) orelse return index;
    if (!context.tokens[before].is_punctuation(.ampersand)) return index;

    assert(before < index);

    return before;
}

fn hand_over_unlisted_step(
    context: *const Context,
    options: struct { end: u32, first: u32 },
) HandOverStep {
    assert(options.first < context.tokens.len);
    assert(context.tokens[options.first].offset < options.end);

    if (in_python_annotation(context, options.first)) return .no;

    if (python_tests_a_mention(context, .{ .end = options.end, .first = options.first })) {
        return .no;
    }

    if (decorates_as_callee(context, .{ .end = options.end, .first = options.first })) {
        return .no;
    }

    if (passed_beside_python_arguments(context, .{ .end = options.end, .first = options.first })) {
        return .no;
    }

    if (discards_at(context, options.first)) return .no;

    if (alias_targets_at(context, .{ .end = options.end, .first = options.first })) |targets| {
        return .{ .alias = targets };
    }

    if (exports_by_default(context, options.first)) return .no;
    if (names_a_test(context, options.first)) return .no;
    return if (lists_a_name(context, options.first)) .no else .yes;
}

fn discards_at(context: *const Context, first: u32) bool {
    assert(first < context.tokens.len);
    assert(context.tokens[first].end() <= context.source.len);

    const operator = context.significant_before(first) orelse return false;
    if (!context.tokens[operator].is_punctuation(.assign)) return false;

    const target = context.significant_before(operator) orelse return false;
    if (context.tokens[target].kind != .identifier) return false;
    return std.mem.eql(u8, context.text(context.tokens[target]), "_");
}

fn local_aliases_hand_over(context: *const Context, initial: AliasTargets) bool {
    assert(initial.count > 0);
    assert(initial.count <= alias_targets_max);

    var state = AliasWorklist.init();

    state.enqueue(context, initial);

    var cursor: u32 = 0;

    for (0..alias_worklist_max) |_| {
        if (cursor >= state.work_count) return false;

        const binding = state.worklist[cursor];
        cursor += 1;

        if (alias_binding_hands_over(context, binding, &state)) return true;
    }

    return false;
}

fn alias_binding_hands_over(
    context: *const Context,
    binding: u32,
    state: *AliasWorklist,
) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());
    assert(state.work_count <= alias_worklist_max);

    var references = bindings.references_of(binding);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;
        const name = reference.name;

        assert(name.end() <= context.source.len);

        if (shadowed_by_a_parameter(context, name)) continue;

        switch (hand_over_step(context, .{ .end = name.end(), .start = name.offset })) {
            .yes => return true,
            .no => {},
            .alias => |targets| state.enqueue(context, targets),
        }
    }

    if (context.front.language == .rust) return rust_local_macro_hands_over(context, binding);
    return false;
}

fn binding_at_span(context: *const Context, span: Span) ?u32 {
    assert(span.end() <= context.source.len);
    assert(span.length > 0);

    const bindings = context.front.bindings();
    var candidates = context.names().bindings_at(span.offset);

    for (0..candidates.remaining) |_| {
        const index = candidates.next() orelse return null;
        const held = bindings.at(index);

        if (held.name.offset == span.offset) {
            if (held.name.length == span.length) return index;
        }
    }

    return null;
}

fn rust_macro_hands_over(
    context: *const Context,
    function: View,
    row: *const scylla.Calls.Function,
) bool {
    assert(row.node == function.index());
    assert(row.name.end() <= context.source.len);

    if (context.front.language != .rust) return false;
    if (row.name.length == 0) return false;

    const scope = rust_macro_scope_of(context, function);
    var names = context.macro_names(context.span_text(row.name), scope);

    for (0..names.positions.remaining()) |_| {
        const index = names.next() orelse return false;
        if (!rust_macro_name_hands_over(context, function, row, index, false)) continue;
        if (rust_macro_opens(context, .{ .index = index, .scope = scope })) return true;
    }

    return false;
}

fn rust_macro_scope_of(context: *const Context, function: View) Span {
    assert(function == .rust);
    assert(function.span().end() <= context.source.len);

    const enclosing = function.enclosing_function() orelse {
        return .{ .length = @intCast(context.source.len), .offset = 0 };
    };

    return enclosing.span();
}

fn rust_macro_opens(
    context: *const Context,
    options: struct { after: ?u32 = null, index: u32, scope: Span },
) bool {
    assert(context.front.language == .rust);
    assert(options.index < context.tokens.len);

    var around = context.front.enclosing(.call, context.tokens[options.index].offset);

    for (0..context.front.node_count()) |_| {
        const call = around orelse return false;
        const span = call.span();
        if (span.offset < options.scope.offset) return false;
        if (span.end() > options.scope.end()) return false;

        around = call.ancestor_of(.call);

        if (call.rust.kind() != .macro) continue;

        const start = rust_macro_body_start(context, span) orelse continue;
        if (options.index < start) continue;

        const earlier = options.after orelse return true;

        return earlier < start;
    }

    return false;
}

pub fn rust_macro_body_start(context: *const Context, span: Span) ?u32 {
    assert(context.front.language == .rust);
    assert(span.end() <= context.source.len);

    const first = context.lexer_index_from(span.offset);

    for (context.tokens[first..], first..) |token, position| {
        if (token.offset >= span.end()) return null;
        if (!token.is_punctuation(.bang)) continue;

        const bang: u32 = @intCast(position);

        if (context.significant_before(bang)) |before| {
            if (context.tokens[before].kind == .identifier) {
                if (scan.word_in(&rust_macro_skip_names, context.text(context.tokens[before]))) {
                    return null;
                }
            }
        }

        assert(bang >= first);

        return bang + 1;
    }

    return null;
}

fn rust_macro_name_hands_over(
    context: *const Context,
    function: View,
    row: *const scylla.Calls.Function,
    index: u32,
    follow_aliases: bool,
) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);
    assert(row.node == function.index());

    if (!rust_macro_token_valid_after(context, index)) return false;

    const first = rust_macro_token_start(context, function, row, index) orelse return false;
    if (rust_macro_compares(context, first)) return false;

    return hands_over_after(context, .{
        .end = context.tokens[index].end(),
        .follow_aliases = follow_aliases,
        .leading = index,
        .leading_first = first,
    });
}

fn rust_macro_compares(context: *const Context, first: u32) bool {
    assert(context.front.language == .rust);
    assert(first < context.tokens.len);

    const tokens = context.tokens;
    var offset = tokens[first].offset;

    for (0..rust_compared_depth_max) |_| {
        const enclosing = context.pairs.enclosing_at(offset) orelse return false;
        const before = context.significant_before(enclosing.open) orelse return false;

        assert(before < first);

        if (tokens[before].is_punctuation(.bang)) {
            if (enclosing.commas >= rust_compared_count) return false;

            const name = context.significant_before(before) orelse return false;
            return scan.word_in(&rust_macro_compare_names, context.text(tokens[name]));
        }

        if (tokens[enclosing.open].kind == .block_start) return false;
        if (rust_group_takes_arguments(context, before)) return false;

        offset = tokens[enclosing.open].offset;
    }

    return false;
}

fn rust_group_takes_arguments(context: *const Context, before: u32) bool {
    assert(context.front.language == .rust);
    assert(before < context.tokens.len);

    const token = context.tokens[before];
    if (token.kind != .punctuation) return true;
    if (token.closes_a_group_or_block()) return true;
    return std.mem.eql(u8, context.text(token), ">");
}

fn rust_compares_addresses(context: *const Context, first: u32) bool {
    assert(first < context.tokens.len);

    if (context.front.language != .rust) return false;

    const tokens = context.tokens;
    const before = context.significant_before(first) orelse return false;
    const is_argument = tokens[before].is_punctuation(.comma) or
        tokens[before].is_punctuation(.paren_open);

    if (!is_argument) return false;

    const enclosing = context.pairs.enclosing_at(tokens[first].offset) orelse return false;
    const callee = context.significant_before(enclosing.open) orelse return false;

    assert(callee < first);

    return std.mem.eql(u8, context.text(tokens[callee]), rust_address_compare_name);
}

fn rust_macro_token_valid_after(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const after = context.significant_after(index) orelse return true;
    const token = context.tokens[after];

    if (token.is_punctuation(.bang)) return false;
    if (context.is_path_separator(token)) return false;

    if (token.is_punctuation(.colon)) {
        if (std.mem.eql(u8, context.text(token), ":")) return false;
    }

    return true;
}

fn rust_macro_token_start(
    context: *const Context,
    function: View,
    row: *const scylla.Calls.Function,
    index: u32,
) ?u32 {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);
    assert(row.node == function.index());

    const tokens = context.tokens;

    if (context.significant_before(index)) |before| {
        const previous = tokens[before];
        if (previous.is_punctuation(.dot)) return null;
        if (std.mem.eql(u8, context.text(previous), "$")) return null;

        if (context.is_path_separator(previous)) {
            const qualifier = context.significant_before(before) orelse return null;

            if (row.container != null) {
                if (!names_the_container(context, path_of(function, row), qualifier)) return null;
                return qualifier;
            }

            if (!rust_self_module_qualifier(context, qualifier)) return null;
            return qualifier;
        }
    }

    if (row.container != null) return null;

    const token = tokens[index];
    if (rust_shadowed_at(context, function, token.span())) return null;
    return index;
}

fn rust_self_module_qualifier(context: *const Context, qualifier: u32) bool {
    assert(context.front.language == .rust);
    assert(qualifier < context.tokens.len);

    if (context.significant_before(qualifier)) |earlier| {
        if (context.is_path_separator(context.tokens[earlier])) return false;
    }

    const word = context.text(context.tokens[qualifier]);
    return std.mem.eql(u8, word, "self") or std.mem.eql(u8, word, "crate");
}

fn rust_shadowed_at(context: *const Context, function: View, name: Span) bool {
    assert(context.front.language == .rust);
    assert(name.end() <= context.source.len);

    if (shadowed_by_a_parameter(context, name)) return true;

    const enclosing = context.function_at(name.offset) orelse return false;
    const bindings = context.front.bindings();
    var declared = context.bindings_within(context.span_text(name), enclosing.span());

    for (0..bindings.count()) |_| {
        const held = bindings.at(declared.next() orelse return false);
        if (held.node == function.index()) continue;
        if (held.class == .parameter) return true;
        if (held.node >= context.front.node_count()) continue;

        const declaring = context.view(held.node).declaring_of();
        if (declaring.span().end() > name.offset) continue;

        const parent = declaring.parent() orelse continue;
        if (parent.span().contains(name.offset)) return true;
    }

    return false;
}

fn rust_local_macro_hands_over(context: *const Context, binding: u32) bool {
    assert(context.front.language == .rust);
    assert(binding < context.front.bindings().count());

    const held = context.front.bindings().at(binding);
    const enclosing = context.function_at(held.name.offset) orelse return false;
    const start = held.name.offset + 1;
    const stop = @max(start, enclosing.span().end());
    const scope: Span = .between(.{ .start = start, .stop = stop });
    var names = context.macro_names(context.span_text(held.name), scope);

    for (0..names.positions.remaining()) |_| {
        const index = names.next() orelse return false;
        if (!rust_local_in_macro_hands_over(context, index)) continue;
        if (rust_macro_opens(context, .{ .index = index, .scope = scope })) return true;
    }

    return false;
}

fn rust_local_in_macro_hands_over(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index < tokens.len);

    if (!rust_macro_token_valid_after(context, index)) return false;

    if (context.significant_before(index)) |before| {
        const previous = tokens[before];
        if (previous.is_punctuation(.dot)) return false;
        if (context.is_path_separator(previous)) return false;
        if (std.mem.eql(u8, context.text(previous), "$")) return false;
    }

    if (rust_macro_compares(context, index)) return false;

    const step = hand_over_step_after(context, .{
        .end = tokens[index].end(),
        .leading = index,
        .leading_first = index,
    });

    return step == .yes;
}

fn in_python_annotation(context: *const Context, first: u32) bool {
    assert(first < context.tokens.len);

    if (context.front.language != .python) return false;

    const offset = context.tokens[first].offset;
    const current = context.front.view_at(.name, offset) orelse return false;
    var ancestors = current.ancestors();

    assert(current.span().offset == offset);

    for (0..ancestors.remaining + 1) |_| {
        const ancestor = ancestors.next() orelse return false;

        switch (ancestor.python.kind()) {
            .arg, .param_spec, .type_alias, .type_var, .type_var_tuple => return true,
            .async_function_def, .function_def => {
                const fn_view = ancestor.as_function() orelse continue;
                const returned = fn_view.returns_span() orelse continue;
                if (returned.contains(offset)) return true;
            },
            .ann_assign => {
                const assign = ancestor.python.as_assign() orelse continue;
                const ann = assign.annotation() orelse continue;
                if (ann.span().contains(offset)) return true;
            },
            else => {},
        }
    }

    return false;
}

fn decorates_as_callee(
    context: *const Context,
    options: struct { end: u32, first: u32 },
) bool {
    assert(options.first < context.tokens.len);
    assert(options.end <= context.source.len);

    if (context.front.language != .python) return false;

    var cursor = options.first;

    for (0..container_paren_count_max + 1) |_| {
        const before = context.significant_before(cursor) orelse return false;
        if (!context.tokens[before].is_punctuation(.paren_open)) break;

        cursor = before;
    }

    const at = context.significant_before(cursor) orelse return false;
    if (!std.mem.eql(u8, context.text(context.tokens[at]), context.grammar.decorator_prefix)) {
        return false;
    }

    const decorator = context.front.view_at(.attribute, context.tokens[at].offset) orelse {
        return false;
    };

    const expression = decorator.python.child_first() orelse return false;
    const span = expression.unwrap_parenthesized().span();

    return span.offset == context.tokens[options.first].offset and span.end() == options.end;
}

fn python_mention_at(
    context: *const Context,
    options: struct { end: u32, first: u32 },
) ?scylla.python.View {
    assert(context.front.language == .python);
    assert(options.first < context.tokens.len);

    const offset = context.tokens[options.first].offset;
    const leaf = context.front.view_at(.name, offset) orelse return null;
    var current = leaf.python;

    for (0..path_lookbehind_max) |_| {
        if (current.span().end() >= options.end) break;

        current = current.parent() orelse return null;
    }

    if (current.span().offset != offset) return null;
    if (current.span().end() != options.end) return null;
    return current;
}

fn python_tests_a_mention(
    context: *const Context,
    options: struct { end: u32, first: u32 },
) bool {
    assert(options.first < context.tokens.len);
    assert(options.end <= context.source.len);

    if (context.front.language != .python) return false;

    var current = python_mention_at(context, .{
        .end = options.end,
        .first = options.first,
    }) orelse return false;

    for (0..python_test_depth_max) |_| {
        const above = current.parent() orelse return false;

        switch (above.kind()) {
            .bool_op, .parenthesized => {},
            .compare => return true,
            .unary_op => return above.token_first(.not_keyword) != null,
            .assert, .@"if", .@"while" => return is_child_at(
                &.{ .child = current, .parent = above },
                0,
            ),
            .if_exp => return is_child_at(&.{ .child = current, .parent = above }, 1),
            .match_case => return current.kind() != .block,
            .comprehension => {
                if (is_child_at(&.{ .child = current, .parent = above }, 0)) return false;
                return !is_child_at(&.{ .child = current, .parent = above }, 1);
            },
            else => return false,
        }

        assert(above.index() < current.index());

        current = above;
    }

    return false;
}

fn is_child_at(
    options: *const struct { child: scylla.python.View, parent: scylla.python.View },
    position: u32,
) bool {
    assert(options.parent.index() < options.child.index());
    assert(position < 2);

    var held = options.parent.child_first() orelse return false;

    for (0..position) |_| {
        held = held.sibling_next() orelse return false;
    }

    return held.index() == options.child.index();
}

fn passed_beside_python_arguments(
    context: *const Context,
    options: struct { end: u32, first: u32 },
) bool {
    assert(options.first < context.tokens.len);
    assert(options.end <= context.source.len);

    if (context.front.language != .python) return false;

    var current = python_mention_at(context, .{
        .end = options.end,
        .first = options.first,
    }) orelse return false;

    for (0..container_paren_count_max + 1) |_| {
        const above = current.parent() orelse return false;
        if (above.kind() != .parenthesized) break;

        current = above;
    }

    const slot = current.parent() orelse return false;

    const call_view = if (slot.kind() == .keyword)
        slot.parent() orelse return false
    else
        slot;

    const call = call_view.as_call() orelse return false;

    const dispatch = python_tuple_dispatch_of(context, call) orelse {
        const beside = python_tuple_beside(context, &.{
            .call = call,
            .current = current,
            .slot = slot,
        }) orelse return false;

        return python_tuple_fills_parameters(context, beside, options.end);
    };

    if (!python_mention_fills_target(context, .{
        .call = call,
        .current = current,
        .dispatch = dispatch,
        .slot = slot,
    })) return false;

    const arguments_value = python_call_argument(context, call, &.{
        .keyword = dispatch.args_keyword,
        .position = dispatch.arguments_position,
    }) orelse return false;

    return python_arguments_pass_parameters(context, arguments_value, options.end);
}

fn python_tuple_dispatch_of(
    context: *const Context,
    call: scylla.python.Call,
) ?*const PythonTupleDispatch {
    assert(context.front.language == .python);

    const callee = (call.callee() orelse return null).unwrap_parenthesized();
    const text = scan.trim_ascii(callee.text(context.source));
    const dot = std.mem.findScalarLast(u8, text, '.');
    const name = scan.trim_ascii(if (dot) |at| text[at + 1 ..] else text);

    assert(name.len <= text.len);

    for (&python_tuple_dispatches) |*dispatch| {
        if (std.mem.eql(u8, name, dispatch.name)) return dispatch;
    }

    return null;
}

fn python_mention_fills_target(
    context: *const Context,
    options: struct {
        call: scylla.python.Call,
        current: scylla.python.View,
        dispatch: *const PythonTupleDispatch,
        slot: scylla.python.View,
    },
) bool {
    assert(context.front.language == .python);
    assert(options.dispatch.target_keyword.len > 0);

    if (options.slot.as_keyword()) |keyword| {
        const name_token = keyword.name_token() orelse return false;
        const name = keyword.view.token_at(name_token).span().text(context.source);

        return std.mem.eql(u8, name, options.dispatch.target_keyword);
    }

    var arguments = options.call.arguments();
    var index: u32 = 0;

    for (0..parameter_count_max + 1) |_| {
        const argument = arguments.next() orelse return false;

        if (argument.index() == options.current.index()) {
            return index == options.dispatch.target_position;
        }

        index += 1;
    }

    assert(index > options.dispatch.target_position);

    return false;
}

fn python_call_argument(
    context: *const Context,
    call: scylla.python.Call,
    wanted: *const struct { keyword: []const u8, position: u32 },
) ?scylla.python.View {
    assert(context.front.language == .python);
    assert(wanted.keyword.len > 0);

    var keywords = call.keywords();

    for (0..parameter_count_max + 1) |_| {
        const keyword = keywords.next() orelse break;
        const name_token = keyword.name_token() orelse continue;
        const name = keyword.view.token_at(name_token).span().text(context.source);

        if (std.mem.eql(u8, name, wanted.keyword)) return keyword.value();
    }

    var arguments = call.arguments();
    var index: u32 = 0;

    for (0..parameter_count_max + 1) |_| {
        const argument = arguments.next() orelse return null;
        if (index == wanted.position) return argument;

        index += 1;
    }

    return null;
}

fn python_tuple_beside(context: *const Context, handed: *const struct {
    call: scylla.python.Call,
    current: scylla.python.View,
    slot: scylla.python.View,
}) ?scylla.python.View {
    assert(context.front.language == .python);
    assert(handed.current.index() < context.front.node_count());

    if (handed.call.callee()) |callee| {
        if (callee.index() == handed.current.index()) return null;
    }

    if (handed.slot.as_keyword() == null) {
        if (handed.current.sibling_next()) |next| {
            const beside = next.unwrap_parenthesized();
            if (beside.kind() == .tuple) return beside;
        }
    }

    var keywords = handed.call.keywords();

    for (0..parameter_count_max + 1) |_| {
        const keyword = keywords.next() orelse return null;
        const name_token = keyword.name_token() orelse continue;
        const name = keyword.view.token_at(name_token).span().text(context.source);
        if (!scan.word_in(&python_arguments_keywords, name)) continue;

        const beside = (keyword.value() orelse return null).unwrap_parenthesized();
        if (beside.kind() != .tuple) return null;
        return beside;
    }

    return null;
}

fn python_tuple_fills_parameters(
    context: *const Context,
    tuple: scylla.python.View,
    mention_end: u32,
) bool {
    assert(tuple.kind() == .tuple);
    assert(mention_end <= context.source.len);

    const function = python_mentioned_function(context, mention_end) orelse return false;
    const definition = function.view.python.as_function() orelse return false;
    var items = tuple.children();
    const item_count = items.count();

    for (0..item_count) |_| {
        const item = items.next() orelse return false;
        if (item.kind() == .starred) return false;
    }

    var parameters = definition.parameters();
    var accepted: u32 = 0;
    var required: u32 = 0;

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;

        switch (definition.parameter_class(&parameter)) {
            .positional, .positional_only => {},
            .positional_rest => return item_count >= required,
            else => continue,
        }

        accepted += 1;

        if (parameter.default() == null) required += 1;
    }

    if (item_count == 0) return false;
    if (item_count < required) return false;
    return item_count <= accepted;
}

fn python_arguments_pass_parameters(
    context: *const Context,
    arguments_value: scylla.python.View,
    mention_end: u32,
) bool {
    assert(context.front.language == .python);
    assert(mention_end <= context.source.len);

    const value = arguments_value.unwrap_parenthesized();

    if (value.kind() == .constant) {
        if (std.mem.eql(u8, scan.trim_ascii(value.text(context.source)), "None")) return false;
    }

    switch (value.kind()) {
        .tuple, .list => {
            if (value.child_first() == null) {
                return !python_target_takes_parameter(context, mention_end);
            }
        },
        else => {},
    }

    return true;
}

fn python_mentioned_function(context: *const Context, mention_end: u32) ?View.Function {
    assert(context.front.language == .python);
    assert(mention_end <= context.source.len);

    const end_index = context.lexer_index_from(mention_end);
    const name = context.significant_before(end_index) orelse return null;
    const declaration = context.declaration_of(context.tokens[name].offset) orelse return null;

    return declaration.as_function();
}

fn python_target_takes_parameter(context: *const Context, mention_end: u32) bool {
    assert(context.front.language == .python);
    assert(mention_end <= context.source.len);

    const function = python_mentioned_function(context, mention_end) orelse return false;
    var parameters = function.parameters();

    return parameters.next() != null;
}

fn names_a_test(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const before = context.significant_before(index) orelse return false;
    const token = context.tokens[before];

    assert(before < index);

    if (!token.is_keyword(.other)) return false;
    return scan.word_listed(context.conventions.declaration_test_words, context.text(token));
}

fn follows_a_comparison(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    var before = context.significant_before(index) orelse return false;

    if (context.tokens[before].is_punctuation(.ampersand)) {
        before = context.significant_before(before) orelse return false;
    }

    assert(before < index);

    const token = context.tokens[before];
    if (compares(context, token)) return true;
    if (context.front.language != .python) return false;
    if (!token.is_punctuation(.bang)) return false;
    if (!std.mem.eql(u8, context.text(token), not_word)) return false;

    const earlier = context.significant_before(before) orelse return false;

    assert(earlier < before);

    return is_identity_operator(context, context.tokens[earlier]);
}

fn follows_a_prong(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const before = context.significant_before(index) orelse return false;

    assert(before < index);

    return std.mem.eql(u8, context.text(context.tokens[before]), prong_arrow);
}

fn prong_owner(context: *const Context, first: u32) ?View {
    assert(first < context.tokens.len);

    if (context.conventions.arrows_open_lambdas) return null;

    const arrow = context.significant_before(first) orelse return null;
    const offset = context.tokens[arrow].offset;
    const slot = Enclosures.slot_of(.match).?;

    assert(arrow < first);

    const found = switch (context.enclosures.innermost(context.front, .{
        .offset = offset,
        .slot = slot,
    })) {
        .absent => return null,
        .found => |position| context.view(position),
        .unordered => match_covering(context, offset) orelse return null,
    };

    assert(found.category() == .match);
    assert(found.span().contains(offset));

    return found;
}

fn match_covering(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);

    var found: ?View = null;
    var matches = context.views(.match);

    for (0..matches.remaining) |_| {
        const held = matches.next() orelse break;
        const span = held.span();
        if (!span.contains(offset)) continue;

        if (found) |inner| {
            if (inner.span().offset > span.offset) continue;
        }

        found = held;
    }

    if (found) |held| assert(held.span().contains(offset));

    return found;
}

fn compares(context: *const Context, token: Token) bool {
    assert(Token.is_significant(token.kind));
    assert(token.end() <= context.source.len);

    if (token.is_punctuation(.equal)) return true;
    if (token.is_punctuation(.not_equal)) return true;
    return is_identity_operator(context, token);
}

fn is_identity_operator(context: *const Context, token: Token) bool {
    assert(Token.is_significant(token.kind));
    assert(token.end() <= context.source.len);

    if (context.front.language != .python) return false;
    if (!token.is_keyword(.other)) return false;
    return std.mem.eql(u8, context.text(token), is_word);
}

fn past_generic_arguments(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    if (!std.mem.eql(u8, context.text(context.tokens[index]), Context.path_separator)) return index;

    const opener = context.significant_after(index) orelse return index;
    if (!context.tokens[opener].is_punctuation(.less)) return index;

    assert(opener > index);

    var depth: u32 = 0;
    var cursor = opener;

    for (0..generic_scan_max) |_| {
        const token = context.tokens[cursor];

        if (token.is_punctuation(.less)) depth += 1;
        if (token.is_punctuation(.greater)) depth -= 1;
        if (depth == 0) return context.significant_after(cursor);

        cursor = context.significant_after(cursor) orelse return null;
    }

    return null;
}

fn path_start(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    var first = index;

    for (0..path_lookbehind_max) |_| {
        const dot = context.significant_before(first) orelse return first;
        if (!context.tokens[dot].is_punctuation(.dot)) return first;

        const root = context.significant_before(dot) orelse return first;
        if (context.tokens[root].kind != .identifier) return first;

        first = root;
    }

    assert(first <= index);

    return first;
}

fn alias_targets_at(
    context: *const Context,
    options: struct { end: u32, first: u32 },
) ?AliasTargets {
    assert(options.first < context.tokens.len);
    assert(options.end <= context.source.len);

    if (context.front.language == .python) {
        return python_alias_targets_at(context, .{ .end = options.end, .first = options.first });
    }

    const operator = context.significant_before(options.first) orelse return null;
    const name = context.significant_before(operator) orelse return null;
    const token = context.tokens[operator];

    assert(name < operator);

    if (context.tokens[name].kind != .identifier) return null;

    if (!token.is_punctuation(.assign_declare)) {
        if (!token.is_punctuation(.assign)) return null;

        const keyword = context.significant_before(name) orelse return null;
        if (!declares_a_binding(context.tokens[keyword])) return null;
    }

    var targets: AliasTargets = .{ .count = 1, .spans = undefined };
    targets.spans[0] = context.tokens[name].span();

    return targets;
}

fn python_alias_targets_at(
    context: *const Context,
    options: struct { end: u32, first: u32 },
) ?AliasTargets {
    assert(context.front.language == .python);
    assert(options.first < context.tokens.len);
    assert(options.end <= context.source.len);

    var cursor = options.first;

    for (0..container_paren_count_max + 1) |_| {
        const before = context.significant_before(cursor) orelse return null;
        if (!context.tokens[before].is_punctuation(.paren_open)) break;

        cursor = before;
    }

    const operator = context.significant_before(cursor) orelse return null;
    if (!context.tokens[operator].is_punctuation(.assign)) return null;

    var target = context.significant_before(operator) orelse return null;
    if (context.tokens[target].kind != .identifier) return null;

    for (0..path_lookbehind_max) |_| {
        const before = context.significant_before(target) orelse break;
        if (!context.tokens[before].is_punctuation(.assign)) break;

        const earlier = context.significant_before(before) orelse break;
        if (context.tokens[earlier].kind != .identifier) break;

        target = earlier;
    }

    const declaration = context.front.view_at(.declaration, context.tokens[target].offset) orelse {
        return null;
    };

    const assign = declaration.python.as_assign() orelse return null;
    if (assign.kind() != .assign) return null;

    var out: AliasTargets = .{ .count = 0, .spans = undefined };
    var targets = assign.targets();

    for (0..path_lookbehind_max + 1) |_| {
        const held = targets.next() orelse break;
        if (held.kind() != .name_node) return null;

        if (out.count < alias_targets_max) {
            out.spans[out.count] = held.span();
            out.count += 1;
        }
    }

    if (out.count == 0) return null;

    const value = assign.value() orelse return null;
    const span = value.unwrap_parenthesized().span();
    if (span.offset != context.tokens[options.first].offset) return null;
    if (span.end() != options.end) return null;

    return out;
}

fn declares_a_binding(token: Token) bool {
    assert(Token.is_significant(token.kind));

    return switch (token.kind) {
        .keyword => |keyword| switch (keyword) {
            .constant, .declare, .mutable => true,
            else => false,
        },
        else => false,
    };
}

fn exports_by_default(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const word = context.significant_before(index) orelse return false;
    if (!std.mem.eql(u8, context.text(context.tokens[word]), default_word)) return false;

    const keyword = context.significant_before(word) orelse return false;

    assert(keyword < word);

    return context.tokens[keyword].kind.eql(.{ .keyword = .import });
}

fn lists_a_name(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..name_list_lookbehind_max) |_| {
        cursor = context.significant_before(cursor) orelse return false;

        const token = context.tokens[cursor];
        if (token.kind == .block_start) return opens_a_name_list(context, cursor);
        if (!continues_a_name_list(token)) return false;
    }

    assert(cursor < index);

    return false;
}

fn continues_a_name_list(token: Token) bool {
    assert(Token.is_significant(token.kind));

    return switch (token.kind) {
        .identifier => true,
        .keyword => |keyword| keyword == .other,
        .punctuation => |punctuation| punctuation == .comma or punctuation == .dot,
        else => false,
    };
}

fn opens_a_name_list(context: *const Context, brace: u32) bool {
    assert(brace < context.tokens.len);
    assert(context.tokens[brace].kind == .block_start);

    const before = context.significant_before(brace) orelse return false;

    return switch (context.tokens[before].kind) {
        .keyword => |keyword| keyword == .function or keyword == .import,
        else => false,
    };
}

fn hands_over_at(context: *const Context, options: struct { end: u32, leading: u32 }) bool {
    assert(options.end <= context.source.len);
    assert(options.leading < context.tokens.len);

    const next = context.significant_from_hint(.{
        .hint = options.leading,
        .offset = options.end,
    }) orelse return true;

    const after = past_generic_arguments(context, next) orelse return false;
    const token = context.tokens[after];

    assert(token.offset >= options.end);

    if (token.is_punctuation(.paren_open)) return false;
    if (token.is_punctuation(.dot)) return false;
    if (token.is_punctuation(.assign)) return false;
    if (token.is_punctuation(.assign_declare)) return false;

    if (token.is_punctuation(.colon)) {
        if (std.mem.eql(u8, context.text(token), ":=")) return false;
    }

    if (compares(context, token)) return false;
    if (!token.is_punctuation(.comma)) return true;

    const brace = tuple_open(context, after) orelse return true;
    const first = context.significant_after(brace) orelse return false;
    if (context.tokens[first].kind == .block_end) return takes_a_parameter(context, after);
    return names_a_field(context, first);
}

fn names_a_field(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!context.tokens[index].is_punctuation(.dot)) return false;

    const name = context.significant_after(index) orelse return false;
    const assign = context.significant_after(name) orelse return false;

    assert(assign > name);

    return context.tokens[assign].is_punctuation(.assign);
}

fn tuple_open(context: *const Context, comma: u32) ?u32 {
    assert(comma < context.tokens.len);
    assert(context.tokens[comma].is_punctuation(.comma));

    const dot = context.significant_after(comma) orelse return null;
    if (!context.tokens[dot].is_punctuation(.dot)) return null;

    const brace = context.significant_after(dot) orelse return null;
    if (context.tokens[brace].kind != .block_start) return null;

    assert(brace > dot);

    return brace;
}

fn takes_a_parameter(context: *const Context, comma: u32) bool {
    assert(comma < context.tokens.len);

    const name = context.significant_before(comma) orelse return false;
    const declaration = context.declaration_of(context.tokens[name].offset) orelse return false;
    const function = declaration.as_function() orelse return false;
    var parameters = function.parameters();

    return parameters.next() != null;
}

fn separates_a_path(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.is_punctuation(.dot)) return std.mem.eql(u8, context.text(token), ".");
    return context.is_path_separator(token);
}

fn js_is_accessor(context: *const Context, function: View) bool {
    assert(function == .javascript);
    assert(function.index() < context.front.node_count());

    switch (function.javascript.kind()) {
        .abstract_method_signature, .method_definition, .method_signature => {},
        else => return false,
    }

    var positions = function.javascript.positions();

    for (0..js_operator_scan_max) |_| {
        const position = positions.next() orelse return false;
        if (function.javascript.token_kind(position) != .identifier) continue;

        const word = context.front_text(position);
        if (std.mem.eql(u8, word, "get")) return true;
        if (std.mem.eql(u8, word, "set")) return true;
    }

    return false;
}

fn js_assigned_binding(context: *const Context, function: View) ?u32 {
    assert(function == .javascript);
    assert(function.index() < context.front.node_count());

    const wrapped = js_unwrap_value_up(function);
    const parent = wrapped.parent() orelse return null;
    if (parent.javascript.kind() != .assignment_expression) return null;

    var children = parent.children();
    const lhs = children.next() orelse return null;
    const rhs = children.next() orelse return null;
    if (rhs.index() != wrapped.index()) return null;

    const target = js_unwrap_value_down(lhs);
    if (target.javascript.kind() != .identifier_node) return null;

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(target.span()) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| index,
        else => null,
    };
}

fn js_is_direct_call(context: *const Context, span: Span) bool {
    assert(is_script(context));
    assert(span.end() <= context.source.len);

    const node = js_node_covering(context, .{
        .end = span.end(),
        .start = span.offset,
    }) orelse return false;

    if (node.span().end() != span.end()) return false;

    const wrapped = js_unwrap_value_up(node);
    const parent = wrapped.parent() orelse return false;

    switch (parent.javascript.kind()) {
        .call_expression, .new_expression => {},
        else => return false,
    }

    const callee = parent.child_first() orelse return false;
    return callee.index() == wrapped.index();
}

fn js_handed_over_in_place(context: *const Context, function: View) bool {
    assert(function == .javascript);
    assert(function.index() < context.front.node_count());

    switch (function.javascript.kind()) {
        .arrow_function, .function_expression, .generator_function => {},
        else => return false,
    }

    return js_expression_hands_over(context, function, .{
        .follow_aliases = false,
        .in_place = true,
    });
}

fn js_hands_over(
    context: *const Context,
    options: struct { end: u32, follow_aliases: bool, start: u32 },
) bool {
    assert(is_script(context));
    assert(options.start < options.end);
    assert(options.end <= context.source.len);

    const node = js_node_covering(context, .{
        .end = options.end,
        .start = options.start,
    }) orelse return false;

    if (node.span().end() != options.end) return false;
    return js_expression_hands_over(context, node, .{
        .follow_aliases = options.follow_aliases,
        .in_place = false,
    });
}

fn js_expression_hands_over(
    context: *const Context,
    start_node: View,
    options: struct { follow_aliases: bool, in_place: bool },
) bool {
    assert(start_node == .javascript);
    assert(start_node.index() < context.front.node_count());

    return switch (js_expression_step_result(context, start_node, options.in_place)) {
        .yes => true,
        .no => false,
        .alias => |targets| options.follow_aliases and local_aliases_hand_over(context, targets),
    };
}

fn js_expression_step_result(
    context: *const Context,
    start_node: View,
    in_place: bool,
) HandOverStep {
    assert(start_node == .javascript);
    assert(start_node.index() < context.front.node_count());

    var current = start_node;
    var typed = false;

    for (0..js_walk_depth_max) |_| {
        const parent = current.parent() orelse return .no;
        if (parent.category() == .type) return .no;

        if (parent.javascript.kind() == .member_expression) {
            const first = parent.child_first() orelse return .no;

            if (first.index() == current.index()) {
                return if (js_member_hands_over(context, parent)) .yes else .no;
            }

            current = parent;

            continue;
        }

        switch (js_expression_step(&.{ .child = current, .parent = parent })) {
            .stop_false => return .no,
            .unwrap => current = parent,
            .unwrap_typed => {
                typed = true;
                current = parent;
            },
            .decide => return js_parent_step_result(
                &.{ .child = current, .parent = parent },
                .{ .in_place = in_place, .typed = typed },
            ),
        }
    }

    return .no;
}

fn js_expression_step(options: *const struct { child: View, parent: View }) JsStep {
    assert(options.parent == .javascript);
    assert(options.child.index() > options.parent.index());

    return switch (options.parent.javascript.kind()) {
        .await_expression,
        .nested_identifier,
        .non_null_expression,
        .parenthesized_expression,
        => .unwrap,
        .as_expression, .satisfies_expression => blk: {
            const first = options.parent.child_first() orelse break :blk .stop_false;
            break :blk if (first.index() == options.child.index()) .unwrap_typed else .stop_false;
        },
        .type_assertion => blk: {
            const last = options.parent.children().last() orelse break :blk .stop_false;
            break :blk if (last.index() == options.child.index()) .unwrap_typed else .stop_false;
        },
        .instantiation_expression => blk: {
            const first = options.parent.child_first() orelse break :blk .stop_false;
            break :blk if (first.index() == options.child.index()) .unwrap else .stop_false;
        },
        .ternary_expression => blk: {
            const first = options.parent.child_first() orelse break :blk .stop_false;
            break :blk if (first.index() == options.child.index()) .stop_false else .unwrap;
        },
        .sequence_expression => blk: {
            const last = options.parent.children().last() orelse break :blk .stop_false;
            break :blk if (last.index() == options.child.index()) .unwrap else .stop_false;
        },
        .binary_expression => if (js_binary_unwraps(&.{
            .binary = options.parent,
            .child = options.child,
        })) .unwrap else .stop_false,
        else => .decide,
    };
}

fn js_parent_step_result(
    pair: *const struct { child: View, parent: View },
    options: struct { in_place: bool, typed: bool },
) HandOverStep {
    assert(pair.parent == .javascript);
    assert(pair.child.index() > pair.parent.index());

    if (pair.parent.javascript.kind() == .variable_declarator) {
        const target = pair.parent.child_first() orelse return .no;
        if (target.index() == pair.child.index()) return .no;
        if (options.typed) return .yes;
        if (pair.parent.javascript.child_first_of(.type_annotation) != null) return .yes;

        if (target.javascript.kind() != .identifier_node) return .no;

        var targets: AliasTargets = .{ .count = 1, .spans = undefined };
        targets.spans[0] = target.span();

        return .{ .alias = targets };
    }

    return if (js_parent_hands_over(
        &.{ .child = pair.child, .parent = pair.parent },
        .{ .in_place = options.in_place, .typed = options.typed },
    )) .yes else .no;
}

fn js_parent_hands_over(
    pair: *const struct { child: View, parent: View },
    options: struct { in_place: bool, typed: bool },
) bool {
    assert(pair.parent == .javascript);
    assert(pair.child.index() > pair.parent.index());

    return switch (pair.parent.javascript.kind()) {
        .arguments, .object => true,
        .array, .jsx_expression, .return_statement, .yield_expression => !options.in_place,
        .arrow_function => blk: {
            const held = pair.parent.as_function() orelse break :blk false;
            const body = held.body() orelse break :blk false;
            break :blk body.index() == pair.child.index();
        },
        .pair => blk: {
            const first = pair.parent.child_first() orelse break :blk false;
            break :blk first.index() != pair.child.index();
        },
        .assignment_pattern => blk: {
            const first = pair.parent.child_first() orelse break :blk false;
            break :blk first.index() != pair.child.index();
        },
        .optional_parameter, .required_parameter => blk: {
            const equal = pair.parent.javascript.token_first(.equal) orelse break :blk false;
            break :blk pair.child.token_start() > equal;
        },
        .field_definition,
        .public_field_definition,
        .variable_declarator,
        => js_declaration_hands_over(
            &.{ .child = pair.child, .parent = pair.parent },
            options.typed,
        ),
        .assignment_expression,
        .augmented_assignment_expression,
        => js_assignment_hands_over(
            &.{ .child = pair.child, .parent = pair.parent },
            options.in_place,
        ),
        else => false,
    };
}

fn js_binary_unwraps(options: *const struct { binary: View, child: View }) bool {
    assert(options.binary == .javascript);
    assert(options.binary.javascript.kind() == .binary_expression);

    var positions = options.binary.javascript.positions();

    for (0..js_operator_scan_max) |_| {
        const position = positions.next() orelse return false;

        switch (options.binary.javascript.token_kind(position)) {
            .bar_bar, .question_question => return true,
            .ampersand_ampersand => {
                const first = options.binary.child_first() orelse return false;
                return first.index() != options.child.index();
            },
            .comment => {},
            else => return false,
        }
    }

    return false;
}

fn js_member_hands_over(context: *const Context, member: View) bool {
    assert(member == .javascript);
    assert(member.javascript.kind() == .member_expression);

    const parsed = member.javascript.as_member() orelse return false;
    const property = parsed.property() orelse return false;
    if (!std.mem.eql(u8, property.text(context.source), "bind")) return false;

    const callee = js_unwrap_parens_up(member);
    const call = callee.parent() orelse return false;
    if (call.javascript.kind() != .call_expression) return false;

    const first = call.child_first() orelse return false;
    if (first.index() != callee.index()) return false;

    const bound = js_unwrap_value_up(call);
    const outer = bound.parent() orelse return true;

    switch (outer.javascript.kind()) {
        .call_expression, .new_expression => {
            const outer_callee = outer.child_first() orelse return true;
            return outer_callee.index() != bound.index();
        },
        .member_expression => {
            const outer_first = outer.child_first() orelse return true;
            if (outer_first.index() != bound.index()) return true;

            const outer_parsed = outer.javascript.as_member() orelse return true;
            const outer_property = outer_parsed.property() orelse return true;
            const name = outer_property.text(context.source);
            if (std.mem.eql(u8, name, "call")) return false;
            if (std.mem.eql(u8, name, "apply")) return false;
            return true;
        },
        else => return true,
    }
}

fn js_declaration_hands_over(
    options: *const struct { child: View, parent: View },
    typed: bool,
) bool {
    assert(options.parent == .javascript);
    assert(options.child.index() > options.parent.index());

    if (options.parent.javascript.kind() == .variable_declarator) {
        const target = options.parent.child_first() orelse return false;
        if (target.index() == options.child.index()) return false;
        return typed or options.parent.javascript.child_first_of(.type_annotation) != null;
    }

    const field = options.parent.as_field() orelse return false;
    const value = field.value() orelse return false;
    if (value.index() != options.child.index()) return false;
    return typed or options.parent.javascript.child_first_of(.type_annotation) != null;
}

fn js_assignment_hands_over(
    options: *const struct { child: View, parent: View },
    in_place: bool,
) bool {
    assert(options.parent == .javascript);
    assert(options.child.index() > options.parent.index());

    var children = options.parent.children();
    const lhs = children.next() orelse return false;
    const rhs = children.next() orelse return false;
    if (rhs.index() != options.child.index()) return false;
    if (!in_place) return true;

    const target = js_unwrap_value_down(lhs);

    return switch (target.javascript.kind()) {
        .member_expression, .subscript_expression => true,
        else => false,
    };
}

fn js_node_covering(context: *const Context, bounds: struct { end: u32, start: u32 }) ?View {
    assert(is_script(context));
    assert(bounds.start < bounds.end);
    assert(bounds.end <= context.source.len);

    const root = context.front.root() orelse return null;

    return root.covering(.between(.{ .start = bounds.start, .stop = bounds.end }));
}

fn js_unwrap_parens_up(node: View) View {
    assert(node == .javascript);
    assert(node.index() < node.node_count());

    var current = node;

    for (0..js_walk_depth_max) |_| {
        const parent = current.parent() orelse return current;

        switch (parent.javascript.kind()) {
            .non_null_expression, .parenthesized_expression => current = parent,
            else => return current,
        }
    }

    return current;
}

fn js_unwrap_value_up(node: View) View {
    assert(node == .javascript);
    assert(node.index() < node.node_count());

    var current = node;

    for (0..js_walk_depth_max) |_| {
        const parent = current.parent() orelse return current;

        switch (parent.javascript.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            .type_assertion,
            => current = parent,
            else => return current,
        }
    }

    return current;
}

pub fn js_unwrap_value_down(node: View) View {
    assert(node == .javascript);
    assert(node.index() < node.node_count());

    var current = node;

    for (0..js_walk_depth_max) |_| {
        switch (current.javascript.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current = current.child_first() orelse return current,
            .type_assertion => current = current.children().last() orelse return current,
            else => return current,
        }
    }

    return current;
}

test "an untyped alias of a function address does not count as handing it over" {
    const testing = @import("testing.zig");
    const Sink = scylla.rule.Sink;

    const Probe = struct {
        pub const rule: scylla.Rule = .{
            .citations = &.{},
            .code = "TS999",
            .default_on = true,
            .description = "probe",
            .explanation = "",
            .fix_title = "",
            .fixable = .never,
            .group = .stable,
            .name = "probe",
            .severity = .warning,
            .summary = "probe",
            .url = "",
        };

        pub fn run(context: *const Context, sink: *Sink) void {
            var functions = context.views(.function);

            for (0..functions.remaining) |_| {
                const function = functions.next() orelse break;
                if (!handed_over(context, function)) continue;

                sink.report(function.span(), "handed");
            }
        }
    };

    const alias_pub = "fn run(first: u32, second: u32) u32 {\n    return first + second;\n}\n" ++
        "pub const build = &run;\n";

    const alias_local = "fn run(first: u32, second: u32) u32 {\n    return first + second;\n}\n" ++
        "fn use(a: u32, b: u32) u32 {\n    const step = &run;\n    return step(a, b);\n}\n";

    const alias_switch = "fn combine(first: u32, second: u32) u32 {\n" ++
        "    return first + second;\n}\nfn other(first: u32, second: u32) u32 {\n" ++
        "    return first - second;\n}\nfn pick(fast: bool, a: u32, b: u32) u32 {\n" ++
        "    const step = switch (fast) { true => &combine, false => &other };\n" ++
        "    return step(a, b);\n}\n";

    const typed_alias = "fn run(first: u32, second: u32) u32 {\n    return first + second;\n}\n" ++
        "pub const build: *const fn (u32, u32) u32 = &run;\n";

    const struct_field = "const Ops = struct { cb: *const fn (u32, u32) u32 };\n" ++
        "fn run(first: u32, second: u32) u32 {\n    return first + second;\n}\n" ++
        "pub const ops: Ops = .{ .cb = &run };\n";

    try testing.expect_quiet(Probe, .zig, alias_pub);
    try testing.expect_quiet(Probe, .zig, alias_local);
    try testing.expect_quiet(Probe, .zig, alias_switch);

    var typed = try testing.analyze(Probe, .zig, typed_alias);
    defer typed.deinit();

    try std.testing.expectEqual(@as(u32, 1), typed.count());

    var field = try testing.analyze(Probe, .zig, struct_field);
    defer field.deinit();

    try std.testing.expectEqual(@as(u32, 1), field.count());
}

test "python decorator use, plain aliases, tuple dispatch, and parenthesized decorators" {
    const testing = @import("testing.zig");
    const Sink = scylla.rule.Sink;

    const Probe = struct {
        pub const rule: scylla.Rule = .{
            .citations = &.{},
            .code = "TS998",
            .default_on = true,
            .description = "probe",
            .explanation = "",
            .fix_title = "",
            .fixable = .never,
            .group = .stable,
            .name = "probe",
            .severity = .warning,
            .summary = "probe",
            .url = "",
        };

        pub fn run(context: *const Context, sink: *Sink) void {
            var functions = context.views(.function);

            for (0..functions.remaining) |_| {
                const function = functions.next() orelse break;
                if (!handed_over(context, function)) continue;

                sink.report(function.span(), "handed");
            }
        }
    };

    const decorator_use =
        "def decorated_callback(function):\n    return function\n\n" ++
        "def decorates():\n    @decorated_callback\n    def inner():\n        return 1\n" ++
        "    return inner()\n";

    const parenthesized_decorator_use =
        "def decorated_callback(function):\n    return function\n\n" ++
        "def decorates():\n    @(decorated_callback)\n    def inner():\n        return 1\n" ++
        "    return inner()\n";

    const decorator_argument =
        "def callback(x):\n    return x\n\n" ++
        "@other(callback)\ndef inner():\n    return 1\n";

    const plain_alias_module =
        "def area(width: int, height: int) -> int:\n    return width * height\n\n" ++
        "build = area\n";

    const plain_alias_class =
        "class Series:\n    def prod(self, left: int, right: int) -> int:\n" ++
        "        return left + right\n    product = prod\n";

    const plain_alias_chained =
        "def area(width: int, height: int) -> int:\n    return width * height\n\n" ++
        "first = second = area\n";

    const typed_python_alias =
        "def area(width: int, height: int) -> int:\n    return width * height\n\n" ++
        "build: object = area\n";

    const attribute_target =
        "def area(width: int, height: int) -> int:\n    return width * height\n\n" ++
        "holder.build = area\n";

    const tuple_dispatch =
        "import threading\n\n" ++
        "def spawned(left: int, right: int) -> int:\n    return left + right\n\n" ++
        "def applied(left: int, right: int) -> int:\n    return left + right\n\n" ++
        "def timed(left: int, right: int) -> int:\n    return left + right\n\n" ++
        "threading.Thread(target=spawned, args=(1, 2))\n" ++
        "pool.apply_async(applied, (1, 2))\n" ++
        "threading.Timer(1.0, timed, (1, 2))\n";

    const callback_slot =
        "def on_done(result):\n    return result\n\n" ++
        "pool.apply_async(other, (1, 2), callback=on_done)\n";

    const no_arguments_thread =
        "import threading\n\n" ++
        "def spawned(left: int, right: int) -> int:\n    return left + right\n\n" ++
        "threading.Thread(target=spawned)\n";

    const paren_register =
        "register = Library()\n\n" ++
        "@(register.filter)\ndef clean(value):\n    return value\n\n" ++
        "@(register.filter(name=\"x\"))\ndef format_value(value):\n    return value\n";

    try testing.expect_quiet(Probe, .python, decorator_use);
    try testing.expect_quiet(Probe, .python, parenthesized_decorator_use);
    try testing.expect_quiet(Probe, .python, plain_alias_module);
    try testing.expect_quiet(Probe, .python, plain_alias_class);
    try testing.expect_quiet(Probe, .python, plain_alias_chained);
    try testing.expect_quiet(Probe, .python, tuple_dispatch);

    var decrement_argument = try testing.analyze(Probe, .python, decorator_argument);
    defer decrement_argument.deinit();

    try std.testing.expectEqual(@as(u32, 1), decrement_argument.count());

    var typed = try testing.analyze(Probe, .python, typed_python_alias);
    defer typed.deinit();

    try std.testing.expectEqual(@as(u32, 1), typed.count());

    var attribute = try testing.analyze(Probe, .python, attribute_target);
    defer attribute.deinit();

    try std.testing.expectEqual(@as(u32, 1), attribute.count());

    var callback = try testing.analyze(Probe, .python, callback_slot);
    defer callback.deinit();

    try std.testing.expectEqual(@as(u32, 1), callback.count());

    var thread_no_arguments = try testing.analyze(Probe, .python, no_arguments_thread);
    defer thread_no_arguments.deinit();

    try std.testing.expectEqual(@as(u32, 1), thread_no_arguments.count());

    var registered = try testing.analyze(Probe, .python, paren_register);
    defer registered.deinit();

    try std.testing.expectEqual(@as(u32, 2), registered.count());
}
