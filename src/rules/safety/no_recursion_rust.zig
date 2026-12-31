const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_recursion = @import("no_recursion.zig");
const rust_values = @import("../rust_values.zig");
const Context = @import("../context.zig");
const Order = std.math.Order;
const RustReceivers = @import("../rust_receivers.zig");
const RustResolver = @import("../rust_resolver.zig");
const RustView = scylla.rust.View;
const Span = scylla.Span;
const scan = scylla.scan;

pub const Methods = struct {
    context: *const Context,
    count: u32 = 0,
    has_copy_implementation: bool = false,
    has_macro_impls: bool = false,
    is_ready: bool = false,
    owners: [no_recursion.cycle_node_count_max]Span = undefined,
    rows: [no_recursion.cycle_node_count_max]u16 = undefined,
    scope: Scope = .inherent,

    const Scope = union(enum) { declared: *const RustResolver, inherent, selected };

    pub fn find(methods: *Methods, query: *const Query) ?u32 {
        assert(methods.scope == .inherent);
        assert(query.owner.len > 0);

        const found = methods.rows_of(&.{ .name = query.name, .owner = query.owner });

        if (query.implementation) |implementation| {
            for (found) |row| {
                const function = methods.context.tables.functions()[row];
                const method = methods.context.view(function.node).rust;
                const held = method.parent() orelse continue;
                if (held.index() == implementation.index()) return row;
            }
        }

        return if (found.len == 1) found[0] else null;
    }

    fn collect(methods: *Methods) void {
        const context = methods.context;
        const functions = context.tables.functions();

        assert(context.front.language == .rust);
        assert(methods.count == 0);

        for (functions, 0..) |*function, row| {
            if (row == methods.rows.len) break;

            const method = context.view(function.node).rust;

            methods.owners[row] = switch (methods.scope) {
                .declared => |resolver| owner_declared(resolver, method) orelse continue,
                .inherent => owner_inherent(method) orelse continue,
                .selected => if (is_selected_by_type(context, method)) open_owner else continue,
            };

            methods.rows[methods.count] = @intCast(row);
            methods.count += 1;
        }

        std.sort.pdq(u16, methods.rows[0..methods.count], @as(*const Methods, methods), precedes);

        if (methods.scope == .declared) {
            methods.has_copy_implementation = has_a_copy_implementation(context);
            methods.has_macro_impls = has_an_implementation_in_a_macro(context);
        }

        methods.is_ready = true;
    }

    fn key_of(methods: *const Methods, row: u16) Key {
        const context = methods.context;

        assert(row < context.tables.functions().len);
        assert(row < methods.owners.len);

        return .{
            .name = context.span_text(context.tables.functions()[row].name),
            .owner = context.span_text(methods.owners[row]),
        };
    }

    fn method_at(methods: *const Methods, row: u16) RustView {
        const context = methods.context;

        assert(row < context.tables.functions().len);

        return context.view(context.tables.functions()[row].node).rust;
    }

    fn precedes(methods: *const Methods, left: u16, right: u16) bool {
        assert(left != right);

        const key = methods.key_of(left);

        return switch (Key.order(.{ .key = &key, .other = &methods.key_of(right) })) {
            .eq => left < right,
            .gt => false,
            .lt => true,
        };
    }

    fn receivers_of(methods: *Methods, receiver: RustView) ?RustReceivers {
        const resolver = methods.scope.declared;

        assert(resolver.is_ready);
        assert(receiver.kind().is_node());

        if (!methods.is_ready) methods.collect();

        return .of(resolver, &.{
            .has_copy_implementation = methods.has_copy_implementation,
            .value = receiver,
        });
    }

    fn rows_of(methods: *Methods, named: *const Named) []const u16 {
        assert(named.name.len > 0);

        if (!methods.is_ready) methods.collect();

        const search: Search = .{ .methods = methods, .named = named };
        const rows = methods.rows[0..methods.count];
        const range = std.sort.equalRange(u16, rows, &search, Search.order);

        assert(range[0] <= range[1]);

        return rows[range[0]..range[1]];
    }

    fn shows_every_implementation(methods: *Methods) bool {
        assert(methods.scope == .declared);

        if (!methods.is_ready) methods.collect();

        assert(methods.count <= methods.rows.len);

        return !methods.has_macro_impls;
    }
};

pub const Query = struct { implementation: ?RustView, name: []const u8, owner: []const u8 };
const Answer = enum { absent, concealed, shown };

const Candidates = struct {
    count: u32 = 0,
    rows: [candidate_count_max]u16 = undefined,

    fn append(candidates: *Candidates, row: u16) void {
        assert(candidates.count < candidate_count_max);
        if (candidates.count > 0) assert(candidates.rows[candidates.count - 1] < row);

        candidates.rows[candidates.count] = row;
        candidates.count += 1;
    }

    fn slice(candidates: *const Candidates) []const u16 {
        assert(candidates.count <= candidate_count_max);

        return candidates.rows[0..candidates.count];
    }
};

const Found = struct { method: RustView, name: []const u8, position: u32 };
const Header = struct { target: RustView, trait: RustView, written: u32 };
const Holding = enum { absent, hidden, visible };

const Key = struct {
    name: []const u8,
    owner: []const u8,

    fn order(options: struct { key: *const Key, other: *const Key }) Order {
        assert(options.key.name.len > 0);
        assert(options.other.name.len > 0);

        const named = std.mem.order(u8, options.key.name, options.other.name);

        return if (named == .eq)
            std.mem.order(u8, options.key.owner, options.other.owner)
        else
            named;
    }
};

const Named = struct { name: []const u8, owner: ?[]const u8 = null };

const Owner = union(enum) {
    path: RustResolver.Path,
    type: rust_values.Held,

    fn name(owner: *const Owner, resolver: *const RustResolver) ?[]const u8 {
        return switch (owner.*) {
            .path => |*path| path.last(),
            .type => |held| rust_values.name_of(resolver, held.node),
        };
    }
};

const Question = struct {
    call: RustView,
    coerces: bool,
    holding: Holding,
    selector: RustView,
    signature: RustView,
};

const Search = struct {
    methods: *const Methods,
    named: *const Named,

    fn order(search: *const Search, row: u16) Order {
        assert(row < search.methods.owners.len);
        assert(search.named.name.len > 0);

        const key = search.methods.key_of(row);
        const owner = search.named.owner orelse key.owner;

        return Key.order(.{
            .key = &.{ .name = search.named.name, .owner = owner },
            .other = &key,
        });
    }
};

const Selection = struct { call: RustView, coerces: bool, method: RustView };
const Selector = struct { argument: RustView, position: u32 };

const Selectors = struct {
    count: u32 = 0,
    held: [selector_count_max]Selector = undefined,

    fn append(selectors: *Selectors, selector: *const Selector) bool {
        assert(selector.argument.kind().is_node());
        assert(selectors.count <= selector_count_max);

        if (selectors.count == selector_count_max) return false;

        selectors.held[selectors.count] = selector.*;
        selectors.count += 1;

        return true;
    }

    fn append_defaults(
        selectors: *Selectors,
        context: *const Context,
        header: *const Header,
    ) bool {
        const generics = header.trait.child_first_of(.generics) orelse return true;
        var parameters = generics.children();
        var count: u32 = 0;

        assert(header.trait.kind().is_node());

        for (0..parameters.remaining) |_| {
            const parameter = parameters.next() orelse break;

            switch (parameter.kind()) {
                .const_param, .type_param => {},
                else => continue,
            }

            count += 1;

            if (count <= header.written) continue;

            const default = default_of(parameter) orelse continue;
            const name = default.text(context.source);
            if (declares_a_parameter(context, header.trait, name)) continue;

            const is_own = std.mem.eql(u8, name, self_type_name);

            const is_held = selectors.append(&.{
                .argument = if (is_own) header.target else default,
                .position = count - 1,
            });

            if (!is_held) return false;
        }

        return true;
    }

    fn slice(selectors: *const Selectors) []const Selector {
        assert(selectors.count <= selector_count_max);

        return selectors.held[0..selectors.count];
    }
};

const candidate_count_max: u32 = 64;
const copy_name = "Copy";

const defaulted_traits = [_][]const u8{
    "Add",
    "AddAssign",
    "BitAnd",
    "BitAndAssign",
    "BitOr",
    "BitOrAssign",
    "BitXor",
    "BitXorAssign",
    "Div",
    "DivAssign",
    "Mul",
    "MulAssign",
    "PartialEq",
    "PartialOrd",
    "Rem",
    "RemAssign",
    "Shl",
    "ShlAssign",
    "Shr",
    "ShrAssign",
    "Sub",
    "SubAssign",
};

const for_word = "for";
const implementation_word = "impl";
const open_owner: Span = .{ .length = 0, .offset = 0 };
const promise_mark = ";";
const selector_count_max: u32 = 16;
const self_type_name = "Self";

pub fn edges_collect(
    resolver: *RustResolver,
    declared: *Methods,
    extra: *no_recursion.ExtraGraph,
) void {
    const context = resolver.context;

    assert(context.front.language == .rust);
    assert(!extra.base_filtered);

    var selected: Methods = .{ .context = context, .scope = .selected };

    selected.collect();

    if (selected.count == 0) return;

    for (context.front.nodes_of(.call)) |node| {
        const call = context.view(node).rust;
        const name = name_called(context, call) orelse continue;
        if (selected.rows_of(&.{ .name = name }).len == 0) continue;

        resolver.prepare();

        const target = target_of(declared, call) orelse continue;
        const caller = no_recursion.owner_function_row(context, context.view(node)) orelse continue;

        extra.push(context, .{ .call = call.span(), .source = caller, .target = target });
    }
}

pub fn implements_a_trait(method: RustView) bool {
    assert(method.kind().is_node());

    if (method.kind() != .impl_item_fn) return false;

    const implementation = method.parent() orelse return false;
    if (implementation.kind() != .item_impl) return false;
    return trait_of(implementation) != null;
}

pub fn is_a_parameter(context: *const Context, function: RustView, name: []const u8) bool {
    assert(function.kind().is_node());
    assert(name.len > 0);

    if (function.child_first_of(.signature)) |signature| {
        if (declares_a_parameter(context, signature, name)) return true;
    }

    const implementation = function.parent() orelse return false;
    if (implementation.kind() != .item_impl) return false;

    const owner = RustResolver.child_typed(implementation) orelse return false;
    if (std.mem.eql(u8, owner.text(context.source), name)) return false;
    return declares_a_parameter(context, implementation, name);
}

pub fn owner_of(implementation: RustView) ?RustView {
    assert(implementation.kind() == .item_impl);

    const target = RustResolver.child_typed(implementation) orelse return null;
    const segment = segment_last_of(target) orelse return null;
    return segment.child_first_of(.ident);
}

pub fn reaches(
    declared: *Methods,
    options: *const struct { call: RustView, method: RustView },
) bool {
    const resolver = declared.scope.declared;

    assert(resolver.is_ready);
    assert(options.call.kind().is_node());
    assert(options.method.kind() == .impl_item_fn);

    const is_selected_here = selects(resolver, &.{
        .call = options.call,
        .coerces = declared.shows_every_implementation(),
        .method = options.method,
    });

    if (!is_selected_here) return false;

    if (options.call.kind() == .expr_call) {
        return may_name(resolver, &.{ .call = options.call, .method = options.method });
    }

    const receiver = options.call.child_first() orelse return true;
    const receivers = declared.receivers_of(receiver) orelse return true;

    const place = switch (receivers.position_of(&.{ .match = .named, .method = options.method })) {
        .at => |at| at,
        .never => return false,
        .unknown => return true,
    };

    if (!place.is_certain) return false;
    if (place.position == 0) return true;

    const name = name_called(resolver.context, options.call) orelse return true;
    const nearest = position_nearest_to(declared, &receivers, name) orelse return true;
    if (place.position > nearest) return false;

    return !is_promised_before(declared, &receivers, &.{
        .method = options.method,
        .name = name,
        .position = place.position,
    });
}

fn answered(resolver: *const RustResolver, question: *const Question) Answer {
    assert(question.holding != .absent);
    assert(question.signature.kind() == .signature);

    var arguments = question.call.children();
    var parameters = question.signature.children_of(.pat_type);
    var answer: Answer = .absent;
    const argument_count = arguments.count();
    const parameter_count = parameters.count();
    if (argument_count < parameter_count) return .concealed;

    for (0..argument_count - parameter_count) |_| _ = arguments.next();

    for (0..parameter_count) |_| {
        const parameter = parameters.next() orelse return .concealed;
        const argument = arguments.next() orelse return .concealed;
        const annotation = RustResolver.child_typed(parameter) orelse return .concealed;

        if (holding_of(resolver, &.{
            .annotation = annotation,
            .selector = question.selector,
        }) != question.holding) continue;

        const is_passed = rust_values.has_type(resolver, &.{
            .annotation = annotation,
            .coerces = question.coerces,
            .value = argument,
        });

        if (!is_passed) return .concealed;

        answer = .shown;
    }

    return answer;
}

fn argument_spelled(call: RustView, position: u32) ?RustView {
    assert(call.kind().is_node());

    if (call.kind() != .expr_call) return null;

    const segment = trait_segment_called(call) orelse return null;
    var arguments = segment.children();
    var count: u32 = 0;

    for (0..arguments.remaining) |_| {
        const argument = arguments.next() orelse break;
        if (!is_type_argument(argument)) continue;
        if (count == position) return if (argument.kind() == .type_infer) null else argument;

        count += 1;
    }

    assert(count <= position);

    return null;
}

fn candidates_named(declared: *Methods, call: RustView, name: []const u8) ?Candidates {
    const resolver = declared.scope.declared;

    assert(name.len > 0);
    assert(call.kind() == .expr_call);

    const owner = owner_called(resolver, call) orelse return null;
    const trait = trait_called(resolver, call);
    const named: Named = .{ .name = name, .owner = owner.name(resolver) orelse return null };
    const rows = declared.rows_of(&named);
    if (rows.len > candidate_count_max) return null;

    var candidates: Candidates = .{};

    for (rows) |row| {
        const method = declared.method_at(row);
        if (!is_method_of(resolver, &owner, method)) continue;
        if (!is_from_trait(resolver, if (trait) |*path| path else null, method)) continue;
        if (!is_selected(resolver, method)) return null;

        candidates.append(row);
    }

    return candidates;
}

fn candidates_received(declared: *Methods, call: RustView, name: []const u8) ?Candidates {
    const resolver = declared.scope.declared;

    assert(name.len > 0);
    assert(call.kind() == .expr_method_call);

    const receiver = call.child_first() orelse return null;
    const receivers = declared.receivers_of(receiver) orelse return null;
    const nearest = position_nearest_to(declared, &receivers, name) orelse return null;
    const held = receivers.held_at(nearest);
    const owner = rust_values.name_of(resolver, held.node) orelse return null;
    const rows = declared.rows_of(&.{ .name = name, .owner = owner });
    if (rows.len > candidate_count_max) return null;

    var candidates: Candidates = .{};

    for (rows) |row| {
        const method = declared.method_at(row);

        const place = switch (receivers.position_of(&.{ .match = .exact, .method = method })) {
            .at => |at| at,
            .never, .unknown => continue,
        };

        if (place.position != nearest) continue;
        if (!place.is_certain) return null;
        if (!is_selected(resolver, method)) return null;

        const is_promised = is_promised_before(declared, &receivers, &.{
            .method = method,
            .name = name,
            .position = nearest,
        });

        if (is_promised) return null;

        candidates.append(row);
    }

    return candidates;
}

fn declares_a_parameter(context: *const Context, holder: RustView, name: []const u8) bool {
    assert(holder.kind().is_node());
    assert(name.len > 0);

    const generics = holder.child_first_of(.generics) orelse return false;
    var parameters = generics.children();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;

        switch (parameter.kind()) {
            .const_param, .type_param => {},
            else => continue,
        }

        const declared = parameter.child_first_of(.ident) orelse continue;
        if (std.mem.eql(u8, declared.text(context.source), name)) return true;
    }

    return false;
}

fn declares_the_trait_of(resolver: *const RustResolver, implementation: RustView) bool {
    assert(resolver.is_ready);
    assert(implementation.kind() == .item_impl);

    const named = trait_of(implementation) orelse return false;
    const path = resolver.path_spelled(named) orelse return false;

    return switch (resolver.resolve(&path)) {
        .declared => true,
        .foreign, .items, .member, .module, .value => false,
    };
}

fn default_of(parameter: RustView) ?RustView {
    assert(parameter.kind().category() == .parameter);

    if (parameter.kind() != .type_param) return null;

    const last = parameter.children().last() orelse return null;
    if (last.kind().category() != .type) return null;

    return switch (last.kind()) {
        .bound_lifetimes, .trait_bound => null,
        else => last,
    };
}

fn has_a_copy_implementation(context: *const Context) bool {
    assert(context.front.language == .rust);
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.tokens, 0..) |token, position| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), copy_name)) continue;

        const next = context.significant_after(@intCast(position)) orelse return false;
        if (std.mem.eql(u8, context.text(context.tokens[next]), for_word)) return true;
    }

    return false;
}

fn has_an_implementation_in_a_macro(context: *const Context) bool {
    const openers = context.macro_openers;
    var end: u32 = 0;

    assert(context.front.language == .rust);
    assert(openers.count <= openers.indexes.len);

    if (openers.overflowed) return true;

    for (openers.indexes[0..openers.count]) |open| {
        if (open < end) continue;

        end = context.pairs.partner_of(open) orelse return true;

        assert(end > open);

        for (context.tokens[open..end]) |token| {
            if (token.kind != .keyword) continue;
            if (std.mem.eql(u8, context.text(token), implementation_word)) return true;
        }
    }

    return false;
}

fn holding_of(
    resolver: *const RustResolver,
    options: *const struct { annotation: RustView, selector: RustView },
) Holding {
    const context = resolver.context;
    const source = context.source;

    assert(options.annotation.kind().category() == .type);
    assert(options.selector.kind().is_node());

    if (std.mem.eql(u8, options.annotation.text(source), options.selector.text(source))) {
        return .visible;
    }

    const is_type = options.selector.kind().category() == .type;

    const wanted = if (is_type)
        rust_values.annotated(resolver, options.selector).node
    else
        options.selector;

    const held = rust_values.annotated(resolver, options.annotation).node;
    var holding: Holding = .hidden;

    for (held.index()..context.front.node_count()) |node| {
        const view = context.view(@intCast(node)).rust;
        if (view.token_start() >= held.token_end()) break;
        if (view.kind() != .path) continue;

        const path = resolver.path_spelled(view) orelse return .hidden;
        if (is_named_in(resolver, wanted, &path)) return .visible;
        if (!is_known(resolver, &path)) return .hidden;

        holding = .absent;
    }

    if (holding == .hidden) return .hidden;
    return if (names_known_types(resolver, wanted)) .absent else .hidden;
}

fn is_defaulted(resolver: *const RustResolver, trait: *const RustResolver.Path) bool {
    assert(resolver.is_ready);
    assert(trait.count > 0);

    if (!scan.word_in(&defaulted_traits, trait.last())) return false;
    return trait.count == 1 or resolver.is_library_name(trait);
}

fn is_from_trait(
    resolver: *const RustResolver,
    called: ?*const RustResolver.Path,
    method: RustView,
) bool {
    assert(resolver.is_ready);
    assert(method.kind() == .impl_item_fn);

    const wanted = called orelse return true;
    const implementation = method.parent() orelse return false;
    if (implementation.kind() != .item_impl) return false;

    const written = trait_of(implementation) orelse return false;
    const named = resolver.path_spelled(written) orelse return false;
    return resolver.is_same_name(.{ .left = wanted, .right = &named });
}

fn is_known(resolver: *const RustResolver, path: *const RustResolver.Path) bool {
    assert(resolver.is_ready);
    assert(path.count > 0);

    switch (resolver.resolve(path)) {
        .declared => |binding| {
            const holder = resolver.holder_of(binding) orelse return false;

            return switch (holder.kind()) {
                .item_enum, .item_struct, .item_trait, .item_union => true,
                else => false,
            };
        },
        .foreign => |*foreign| return !std.mem.eql(u8, foreign.first(), self_type_name),
        .items => |items| {
            if (items.count != 1) return false;
            return items.held[0].kind == .record;
        },
        .member, .module, .value => return false,
    }
}

fn is_method_of(resolver: *const RustResolver, owner: *const Owner, method: RustView) bool {
    assert(resolver.is_ready);
    assert(method.kind() == .impl_item_fn);

    const implementation = method.parent() orelse return false;
    const written = RustResolver.child_typed(implementation) orelse return false;
    const target = rust_values.annotated(resolver, written);

    switch (owner.*) {
        .path => |*path| {
            if (target.references.count > 0) return false;

            const segment = segment_last_of(target.node) orelse return false;
            if (segment.children().count() != 1) return false;

            const named = resolver.path_named(target.node) orelse return false;
            return resolver.is_same_name(.{ .left = path, .right = &named });
        },
        .type => |*held| {
            if (!held.references.equals(&target.references)) return false;
            return rust_values.is_same_type(resolver, &.{
                .annotation = target.node,
                .value = held.node,
            });
        },
    }
}

fn is_named_in(
    resolver: *const RustResolver,
    selector: RustView,
    named: *const RustResolver.Path,
) bool {
    const context = resolver.context;

    assert(named.count > 0);
    assert(selector.kind().is_node());

    for (selector.index()..context.front.node_count()) |node| {
        const view = context.view(@intCast(node)).rust;
        if (view.token_start() >= selector.token_end()) break;
        if (view.kind() != .path) continue;

        const path = resolver.path_spelled(view) orelse continue;
        if (std.mem.eql(u8, path.last(), named.last())) return true;
        if (resolver.is_same_name(.{ .left = &path, .right = named })) return true;
    }

    return false;
}

fn is_promised_before(
    declared: *Methods,
    receivers: *const RustReceivers,
    found: *const Found,
) bool {
    const resolver = declared.scope.declared;

    assert(found.name.len > 0);
    assert(receivers.count > 0);

    const rows = declared.rows_of(&.{ .name = found.name, .owner = promise_mark });
    if (rows.len > candidate_count_max) return true;

    const own = trait_name_of(resolver.context, found.method) orelse "";

    for (rows) |row| {
        const method = declared.method_at(row);
        const trait = trait_name_of(resolver.context, method) orelse continue;
        if (std.mem.eql(u8, trait, own)) continue;

        switch (receivers.position_of(&.{ .match = .named, .method = method })) {
            .at => |place| if (place.position < found.position) return true,
            .never => {},
            .unknown => return true,
        }
    }

    return false;
}

fn is_selected(resolver: *const RustResolver, method: RustView) bool {
    assert(resolver.is_ready);
    assert(method.kind().is_node());

    if (is_selected_by_type(resolver.context, method)) return true;
    if (method.kind() != .impl_item_fn) return false;

    const implementation = method.parent() orelse return false;
    if (implementation.kind() != .item_impl) return false;

    const selectors = selectors_of(resolver, implementation) orelse return false;
    return selectors.count > 0;
}

fn is_selected_by_type(context: *const Context, method: RustView) bool {
    assert(context.front.language == .rust);
    assert(method.kind().is_node());

    if (method.kind() != .impl_item_fn) return false;

    const implementation = method.parent() orelse return false;
    if (implementation.kind() != .item_impl) return false;

    const segment = trait_segment_of(implementation) orelse return false;
    var arguments = segment.children();
    var written: u32 = 0;

    for (0..arguments.remaining) |_| {
        const argument = arguments.next() orelse break;
        if (!is_type_argument(argument)) continue;

        written += 1;

        if (is_selector(context, &.{ .argument = argument, .implementation = implementation })) {
            return true;
        }
    }

    if (written > 0) return false;

    const name = segment.child_first_of(.ident) orelse return false;
    return scan.word_in(&defaulted_traits, name.text(context.source));
}

fn is_selector(
    context: *const Context,
    options: *const struct { argument: RustView, implementation: RustView },
) bool {
    assert(is_type_argument(options.argument));
    assert(options.implementation.kind() == .item_impl);

    return !declares_a_parameter(
        context,
        options.implementation,
        options.argument.text(context.source),
    );
}

fn is_spelled_as(resolver: *const RustResolver, compared: *const rust_values.Compared) bool {
    const source = resolver.context.source;
    const annotation = compared.annotation;
    const value = compared.value;

    assert(annotation.kind().is_node());
    assert(value.kind().is_node());

    const spells_types = annotation.kind().category() == .type and
        value.kind().category() == .type;

    if (!spells_types) return std.mem.eql(u8, annotation.text(source), value.text(source));

    const selector = rust_values.annotated(resolver, annotation);
    const spelled = rust_values.annotated(resolver, value);
    if (!spelled.references.equals(&selector.references)) return false;

    return rust_values.is_same_type(resolver, &.{
        .annotation = selector.node,
        .value = spelled.node,
    });
}

fn is_type_argument(argument: RustView) bool {
    assert(argument.kind().is_node());

    return switch (argument.kind()) {
        .ident, .lifetime => false,
        else => true,
    };
}

fn may_name(
    resolver: *const RustResolver,
    options: *const struct { call: RustView, method: RustView },
) bool {
    assert(options.call.kind() == .expr_call);
    assert(options.method.kind() == .impl_item_fn);

    if (trait_called(resolver, options.call)) |*trait| {
        if (!is_from_trait(resolver, trait, options.method)) return false;
    }

    const owner = owner_called(resolver, options.call) orelse return true;
    const implementation = options.method.parent() orelse return true;
    const written = RustResolver.child_typed(implementation) orelse return true;
    const target = rust_values.annotated(resolver, written);

    return switch (owner) {
        .path => target.references.count == 0,
        .type => |*held| held.references.equals(&target.references),
    };
}

fn name_called(context: *const Context, call: RustView) ?[]const u8 {
    assert(call.kind().is_node());

    const ident = switch (call.kind()) {
        .expr_call => blk: {
            const callee = call.child_first() orelse return null;
            if (callee.kind() != .expr_path) return null;

            const path = callee.child_first_of(.path) orelse return null;
            const segment = path.children_of(.path_segment).last() orelse return null;
            break :blk segment.child_first_of(.ident) orelse return null;
        },
        .expr_method_call => call.child_first_of(.ident) orelse return null,
        else => return null,
    };

    return ident.text(context.source);
}

fn names_known_types(resolver: *const RustResolver, selector: RustView) bool {
    const context = resolver.context;

    assert(resolver.is_ready);
    assert(selector.kind().is_node());

    for (selector.index()..context.front.node_count()) |node| {
        const view = context.view(@intCast(node)).rust;
        if (view.token_start() >= selector.token_end()) break;
        if (view.kind() != .path) continue;

        const path = resolver.path_spelled(view) orelse return false;
        if (!is_known(resolver, &path)) return false;
    }

    return true;
}

fn owner_called(resolver: *const RustResolver, call: RustView) ?Owner {
    assert(resolver.is_ready);
    assert(call.kind() == .expr_call);

    const first = call.child_first() orelse return null;
    const head = first.child_first() orelse return null;
    if (head.kind().category() == .type) return .{ .type = rust_values.annotated(resolver, head) };
    if (head.kind() != .path) return null;

    var path = resolver.path_spelled(head) orelse return null;
    if (path.count < 2) return null;

    if (std.mem.eql(u8, path.first(), self_type_name)) {
        if (path.count != 2) return null;

        const target = resolver.implementor_at(call.span().offset) orelse return null;
        return .{ .type = rust_values.annotated(resolver, target) };
    }

    var segments = head.children_of(.path_segment);

    for (0..path.count - 1) |_| {
        const segment = segments.next() orelse return null;
        if (segment.children().count() != 1) return null;
    }

    path.count -= 1;

    switch (resolver.resolve(&path)) {
        .items => |items| {
            if (items.count != 1) return null;

            const item = items.held[0];
            if (item.kind == .record) return .{ .path = path };

            const node = item.node orelse return null;
            const aliased = resolver.context.view(node).rust;
            return .{ .type = rust_values.annotated(resolver, aliased) };
        },
        else => return .{ .path = path },
    }
}

fn owner_declared(resolver: *const RustResolver, method: RustView) ?Span {
    const holder = method.parent() orelse return null;

    assert(holder.index() < method.index());

    switch (method.kind()) {
        .impl_item_fn => {
            if (holder.kind() != .item_impl) return null;

            const written = RustResolver.child_typed(holder) orelse return null;
            const target = rust_values.annotated(resolver, written).node;
            if (rust_values.is_parameter(resolver, target)) return open_owner;

            const segment = segment_last_of(target) orelse return null;
            const ident = segment.child_first_of(.ident) orelse return null;
            return ident.span();
        },
        .trait_item_fn => {
            if (method.child_first_of(.block) != null) return open_owner;

            const last = resolver.context.tokens[method.token_end() - 1].span();
            const is_promise = std.mem.eql(u8, resolver.context.span_text(last), promise_mark);
            return if (is_promise) last else null;
        },
        else => return null,
    }
}

fn owner_inherent(method: RustView) ?Span {
    assert(method.kind().is_node());

    if (method.kind() != .impl_item_fn) return null;

    const implementation = method.parent() orelse return null;
    if (implementation.kind() != .item_impl) return null;
    if (trait_of(implementation) != null) return null;

    const owner = owner_of(implementation) orelse return null;
    return owner.span();
}

fn position_nearest_to(
    declared: *Methods,
    receivers: *const RustReceivers,
    name: []const u8,
) ?u32 {
    const resolver = declared.scope.declared;
    var nearest: ?u32 = null;
    var owner: []const u8 = "";

    assert(name.len > 0);
    assert(receivers.count > 0);

    for (0..receivers.count + 1) |step| {
        if (step > 0) {
            const held = receivers.slice()[step - 1].node;
            const named = rust_values.name_of(resolver, held) orelse continue;
            if (std.mem.eql(u8, named, owner)) continue;

            owner = named;
        }

        const rows = declared.rows_of(&.{ .name = name, .owner = owner });
        if (rows.len > candidate_count_max) return null;

        for (rows) |row| {
            const place = switch (receivers.position_of(&.{
                .match = .named,
                .method = declared.method_at(row),
            })) {
                .at => |at| at,
                .never => continue,
                .unknown => return null,
            };

            nearest = @min(nearest orelse place.position, place.position);
        }
    }

    return nearest;
}

fn segment_last_of(target: RustView) ?RustView {
    assert(target.kind().is_node());

    if (target.kind() != .type_path) return null;

    const path = target.child_first_of(.path) orelse return null;
    return path.children_of(.path_segment).last();
}

fn selectors_of(resolver: *const RustResolver, implementation: RustView) ?Selectors {
    const context = resolver.context;
    var selectors: Selectors = .{};

    assert(resolver.is_ready);
    assert(implementation.kind() == .item_impl);

    const named = trait_of(implementation) orelse return selectors;
    const segment = named.children_of(.path_segment).last() orelse return selectors;
    var arguments = segment.children();
    var written: u32 = 0;

    for (0..arguments.remaining) |_| {
        const argument = arguments.next() orelse break;
        if (!is_type_argument(argument)) continue;

        written += 1;

        if (!is_selector(context, &.{ .argument = argument, .implementation = implementation })) {
            continue;
        }

        if (!selectors.append(&.{ .argument = argument, .position = written - 1 })) return null;
    }

    const target = RustResolver.child_typed(implementation) orelse return selectors;
    const path = resolver.path_spelled(named) orelse return selectors;

    const is_whole = switch (resolver.resolve(&path)) {
        .declared => |binding| selectors.append_defaults(context, &.{
            .target = target,
            .trait = resolver.holder_of(binding) orelse return selectors,
            .written = written,
        }),
        .foreign => |*foreign| written > 0 or
            !is_defaulted(resolver, foreign) or
            selectors.append(&.{ .argument = target, .position = 0 }),
        .items, .member, .module, .value => true,
    };

    return if (is_whole) selectors else null;
}

fn selects(resolver: *const RustResolver, selection: *const Selection) bool {
    assert(resolver.is_ready);
    assert(selection.method.kind() == .impl_item_fn);

    const implementation = selection.method.parent() orelse return false;
    const signature = selection.method.child_first_of(.signature) orelse return false;
    const selectors = selectors_of(resolver, implementation) orelse return false;
    const coerces = selection.coerces and declares_the_trait_of(resolver, implementation);

    for (selectors.slice()) |*selector| {
        const argument = selector.argument;

        if (argument_spelled(selection.call, selector.position)) |spelled| {
            if (is_spelled_as(resolver, &.{ .annotation = argument, .value = spelled })) continue;
            return false;
        }

        const is_shown = shows(resolver, &.{
            .call = selection.call,
            .coerces = coerces,
            .holding = .visible,
            .selector = argument,
            .signature = signature,
        });

        if (!is_shown) return false;
    }

    return true;
}

fn shows(resolver: *const RustResolver, question: *const Question) bool {
    assert(question.holding == .visible);
    assert(question.signature.kind() == .signature);

    switch (answered(resolver, question)) {
        .absent => {},
        .concealed => return false,
        .shown => return true,
    }

    if (RustResolver.child_typed(question.signature)) |result| {
        if (holding_of(resolver, &.{
            .annotation = result,
            .selector = question.selector,
        }) != .absent) return false;
    }

    return answered(resolver, &.{
        .call = question.call,
        .coerces = question.coerces,
        .holding = .hidden,
        .selector = question.selector,
        .signature = question.signature,
    }) != .concealed;
}

fn target_of(declared: *Methods, call: RustView) ?u32 {
    const resolver = declared.scope.declared;

    assert(resolver.is_ready);
    assert(call.kind().is_node());

    const name = name_called(resolver.context, call) orelse return null;

    const candidates = switch (call.kind()) {
        .expr_call => candidates_named(declared, call, name) orelse return null,
        .expr_method_call => candidates_received(declared, call, name) orelse return null,
        else => return null,
    };

    const coerces = candidates.count == 1 and declared.shows_every_implementation();
    var found: ?u32 = null;

    for (candidates.slice()) |row| {
        const method = declared.method_at(row);
        if (!selects(resolver, &.{ .call = call, .coerces = coerces, .method = method })) continue;
        if (found != null) return null;

        found = row;
    }

    return found;
}

fn trait_called(resolver: *const RustResolver, call: RustView) ?RustResolver.Path {
    assert(resolver.is_ready);
    assert(call.kind() == .expr_call);

    const callee = call.child_first() orelse return null;
    if (callee.kind() != .expr_path) return null;

    const head = callee.child_first() orelse return null;
    if (head.kind().category() != .type) return null;

    const written = callee.child_first_of(.path) orelse return null;
    var path = resolver.path_spelled(written) orelse return null;
    if (path.count < 2) return null;

    path.count -= 1;

    return path;
}

fn trait_name_of(context: *const Context, method: RustView) ?[]const u8 {
    assert(context.front.language == .rust);
    assert(method.kind().is_node());

    const holder = method.parent() orelse return null;

    const ident = switch (holder.kind()) {
        .item_impl => blk: {
            const segment = trait_segment_of(holder) orelse return null;
            break :blk segment.child_first_of(.ident) orelse return null;
        },
        .item_trait => holder.child_first_of(.ident) orelse return null,
        else => return null,
    };

    return ident.text(context.source);
}

fn trait_of(implementation: RustView) ?RustView {
    assert(implementation.kind() == .item_impl);

    var children = implementation.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        if (child.kind() == .path) return child;
        if (child.kind().category() == .type) return null;
    }

    return null;
}

fn trait_segment_called(call: RustView) ?RustView {
    assert(call.kind() == .expr_call);

    const callee = call.child_first() orelse return null;
    if (callee.kind() != .expr_path) return null;

    const head = callee.child_first() orelse return null;
    if (head.kind().category() != .type) return null;

    const written = callee.child_first_of(.path) orelse return null;
    var segments = written.children_of(.path_segment);
    const segment_count = segments.count();
    if (segment_count < 2) return null;

    for (0..segment_count - 2) |_| _ = segments.next();

    const segment = segments.next() orelse return null;

    assert(segment.kind() == .path_segment);

    return segment;
}

fn trait_segment_of(implementation: RustView) ?RustView {
    assert(implementation.kind() == .item_impl);

    const named = trait_of(implementation) orelse return null;
    return named.children_of(.path_segment).last();
}
