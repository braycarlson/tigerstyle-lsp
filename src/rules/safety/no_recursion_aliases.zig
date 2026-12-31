const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_recursion = @import("no_recursion.zig");
const no_recursion_odin = @import("no_recursion_odin.zig");
const no_recursion_rust = @import("no_recursion_rust.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const ExtraGraph = no_recursion.ExtraGraph;
const GoView = scylla.go.View;
const RustMethods = no_recursion_rust.Methods;
const RustView = scylla.rust.View;
const Span = scylla.Span;

const GoCallees = struct {
    bindings: [callee_slot_count]u32 = @splat(absent),
    targets: [callee_slot_count]?u32 = @splat(null),

    fn target_of(callees: *GoCallees, context: *const Context, callee: GoView) ?u32 {
        assert(callee.kind() == .ident);

        const bindings = context.front.bindings();
        const reference = bindings.reference_bound_named(callee.span()) orelse return null;
        const binding = bindings.reference_at(reference).resolution.bound;
        const slot = binding % callee_slot_count;

        assert(binding != absent);

        if (callees.bindings[slot] != binding) {
            callees.bindings[slot] = binding;
            callees.targets[slot] = go_resolve_callee(context, callee);
        }

        return callees.targets[slot];
    }
};

const absent = std.math.maxInt(u32);
const alias_hop_max: u32 = 4;
const callee_slot_count: u32 = 256;
const package_scope: u32 = 0;
const peel_depth_max: u32 = 8;

pub fn edges_collect(context: *const Context, extra: *ExtraGraph) void {
    assert(extra.edge_count == 0);
    assert(context.front.node_count() <= std.math.maxInt(u32));

    if (context.tables.functions().len == 0) return;

    switch (context.front.language) {
        .go => go_edges_collect(context, extra),
        .odin => no_recursion_odin.edges_collect(context, extra),
        .rust => rust_edges_collect(context, extra),
        else => unreachable,
    }
}

fn go_edges_collect(context: *const Context, extra: *ExtraGraph) void {
    assert(context.front.language == .go);
    assert(context.tables.functions().len > 0);

    var callees: GoCallees = .{};

    for (context.front.nodes_of(.call)) |node| {
        const call_view = context.view(node).go;
        if (call_view.kind() != .call_expr) continue;

        const call = call_view.as_call() orelse continue;
        const callee = go_unwrap(call.callee() orelse continue);
        if (callee.kind() != .ident) continue;

        const target = callees.target_of(context, callee) orelse continue;

        const caller = no_recursion.owner_function_row(
            context,
            context.view(call_view.index()),
        ) orelse continue;

        extra.push(context, .{ .call = call_view.span(), .source = caller, .target = target });
    }
}

fn go_unwrap(root: GoView) GoView {
    assert(root.index() < root.tree.count());

    var current = root;

    for (0..peel_depth_max) |_| {
        if (current.kind() != .paren_expr) break;

        current = current.child_first() orelse break;
    }

    assert(current.index() >= root.index());

    return current;
}

fn go_second_child(parent: GoView) ?GoView {
    assert(parent.index() < parent.tree.count());

    var children = parent.children();
    _ = children.next() orelse return null;

    return children.next();
}

fn go_resolve_callee(context: *const Context, root: GoView) ?u32 {
    assert(context.front.language == .go);
    assert(root.index() < root.tree.count());

    var current = root;

    for (0..alias_hop_max + 1) |_| {
        current = go_unwrap(current);

        switch (current.kind()) {
            .func_lit => return no_recursion.function_row_of_node(context, current.index()),
            .selector_expr => return go_resolve_selector(context, current),
            .ident => {
                const bindings = context.front.bindings();
                const reference = bindings.reference_bound_named(current.span()) orelse return null;
                const bound = bindings.reference_at(reference).resolution.bound;
                const binding = bindings.at(bound);
                if (binding.node >= context.front.node_count()) return null;

                var declaration = context.view(binding.node).declaring_of().go;

                if (declaration.kind() == .func_type) {
                    declaration = declaration.parent() orelse return null;
                }

                if (declaration.kind() == .func_decl) {
                    return no_recursion.function_row_of_node(context, declaration.index());
                }

                if (no_recursion.is_reassigned(context, bound)) return null;

                current = go_binding_rhs(context, declaration, binding.name) orelse return null;
            },
            else => return null,
        }
    }

    return null;
}

fn go_binding_rhs(context: *const Context, declaration: GoView, name: Span) ?GoView {
    assert(context.front.language == .go);
    assert(name.length > 0);
    assert(declaration.span().end() <= context.source.len);

    return switch (declaration.kind()) {
        .assign_stmt => go_assign_rhs(declaration, name),
        .value_spec => go_value_specification_rhs(declaration, name),
        else => null,
    };
}

fn go_assign_rhs(assign: GoView, name: Span) ?GoView {
    assert(assign.kind() == .assign_stmt);
    assert(name.length > 0);

    const separator = assign.token_first(.colon_equal) orelse
        assign.token_first(.equal) orelse return null;
    var lhs_ordinal: ?u32 = null;
    var lhs_count: u32 = 0;
    var rhs_count: u32 = 0;
    var children = assign.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (child.token_end() <= separator) {
            if (child.span().offset == name.offset) lhs_ordinal = lhs_count;

            lhs_count += 1;
        } else {
            if (lhs_ordinal) |wanted| {
                if (rhs_count == wanted) return child;
            }

            rhs_count += 1;
        }
    }

    return null;
}

fn go_value_specification_rhs(specification: GoView, name: Span) ?GoView {
    assert(specification.kind() == .value_spec);
    assert(name.length > 0);

    const equal = specification.token_first(.equal) orelse return null;
    var lhs_ordinal: ?u32 = null;
    var lhs_count: u32 = 0;
    var rhs_count: u32 = 0;
    var children = specification.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (child.token_end() <= equal) {
            if (child.kind() != .ident) continue;
            if (child.span().offset == name.offset) lhs_ordinal = lhs_count;

            lhs_count += 1;
        } else {
            if (lhs_ordinal) |wanted| {
                if (rhs_count == wanted) return child;
            }

            rhs_count += 1;
        }
    }

    return null;
}

fn go_resolve_selector(context: *const Context, selector: GoView) ?u32 {
    assert(selector.kind() == .selector_expr);
    assert(context.front.language == .go);

    const receiver = selector.child_first() orelse return null;
    const member = go_second_child(selector) orelse return null;
    if (member.kind() != .ident) return null;

    const held = go_type_named(context, receiver) orelse context.tables.receiver_type_of(&.{
        .node = .{ .go = selector },
        .receiver = .{ .go = receiver },
    }) orelse return null;

    if (!go_is_package_type(context, held)) return null;

    const method = context.tables.method_of(&.{
        .held = held,
        .name = member.text(context.source),
    }) orelse return null;

    return no_recursion.function_row_of_node(context, method.node);
}

fn go_is_package_type(context: *const Context, held: []const u8) bool {
    assert(context.front.language == .go);
    assert(held.len > 0);

    const offset = @intFromPtr(held.ptr) - @intFromPtr(context.source.ptr);
    const name: Span = .{ .length = @intCast(held.len), .offset = @intCast(offset) };

    assert(name.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(name) orelse return true;

    return bindings.at(bindings.reference_at(reference).resolution.bound).scope == package_scope;
}

fn go_type_named(context: *const Context, receiver: GoView) ?[]const u8 {
    assert(context.front.language == .go);
    assert(receiver.index() < receiver.tree.count());

    var current = receiver;

    for (0..peel_depth_max) |_| {
        switch (current.kind()) {
            .paren_expr, .star_expr => current = current.child_first() orelse return null,
            else => break,
        }
    }

    if (current.kind() != .ident) return null;

    const name = current.text(context.source);
    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(current.span()) orelse return name;
    const named = bindings.at(bindings.reference_at(reference).resolution.bound);
    return if (named.class == .type) name else null;
}

fn rust_edges_collect(context: *const Context, extra: *ExtraGraph) void {
    assert(context.front.language == .rust);
    assert(context.tables.functions().len > 0);

    var methods: RustMethods = .{ .context = context };

    for (context.front.nodes_of(.call)) |node| {
        const call_view = context.view(node).rust;
        if (call_view.kind() != .expr_call) continue;

        const caller = no_recursion.owner_function_row(
            context,
            context.view(call_view.index()),
        ) orelse continue;
        const call = call_view.as_call() orelse continue;
        const callee = rust_unwrap(call.callee() orelse continue);
        if (callee.kind() != .expr_path) continue;

        const target = rust_resolve_path(&methods, &.{
            .root = callee,
            .site = call_view,
        }) orelse continue;

        extra.push(context, .{ .call = call_view.span(), .source = caller, .target = target });
    }
}

fn rust_unwrap(root: RustView) RustView {
    assert(root.index() < root.tree.count());

    var current = root;

    for (0..peel_depth_max) |_| {
        switch (current.kind()) {
            .expr_cast, .expr_group, .expr_paren, .expr_reference => {
                current = current.child_first() orelse break;
            },
            else => break,
        }
    }

    assert(current.index() >= root.index());

    return current;
}

fn rust_resolve_path(
    methods: *RustMethods,
    options: *const struct { root: RustView, site: RustView },
) ?u32 {
    const context = methods.context;

    assert(context.front.language == .rust);
    assert(options.root.index() < options.root.tree.count());
    assert(options.site.kind() == .expr_call);

    var current = options.root;

    for (0..alias_hop_max + 1) |_| {
        current = rust_unwrap(current);

        if (current.kind() == .expr_closure) {
            return no_recursion.function_row_of_node(context, current.index());
        }

        if (current.kind() != .expr_path) return null;

        if (rust_resolve_qualified_method(methods, &.{
            .expression_path = current,
            .site = options.site,
        })) |row| return row;

        const ident_span = rust_path_single_ident(current) orelse return null;
        const bindings = context.front.bindings();
        const reference = bindings.reference_bound_named(ident_span) orelse return null;
        const binding = bindings.at(bindings.reference_at(reference).resolution.bound);
        if (binding.node >= context.front.node_count()) return null;

        var declaration = context.view(binding.node).declaring_of().rust;
        const declares_a_type = declaration.kind() == .signature or declaration.kind() == .pat_type;

        if (declares_a_type) {
            declaration = declaration.parent() orelse return null;
        }

        switch (declaration.kind()) {
            .item_fn, .impl_item_fn => {
                return no_recursion.function_row_of_node(context, declaration.index());
            },
            .local => {
                const local = declaration.as_local() orelse return null;
                if (!declaration.holds(.equal)) return null;

                const target = local.target() orelse return null;
                if (rust_pattern_is_mut(target)) return null;

                current = local.value() orelse return null;
            },
            .item_const, .impl_item_const, .item_static => {
                if (declaration.kind() == .item_static) {
                    if (declaration.holds(.mut_keyword)) return null;
                }

                current = rust_const_value(declaration) orelse return null;
            },
            else => return null,
        }
    }

    return null;
}

fn rust_pattern_is_mut(pattern: RustView) bool {
    assert(pattern.index() < pattern.tree.count());

    if (pattern.holds(.mut_keyword)) return true;

    if (pattern.kind() == .pat_type) {
        const inner = pattern.child_first() orelse return false;
        return inner.holds(.mut_keyword);
    }

    return false;
}

fn rust_path_single_ident(expression_path: RustView) ?Span {
    assert(expression_path.kind() == .expr_path);
    assert(expression_path.index() < expression_path.tree.count());

    const path = expression_path.child_first_of(.path) orelse return null;
    var segments = path.children_of(.path_segment);
    const first = segments.next() orelse return null;
    if (segments.next() != null) return null;

    const ident = first.child_first_of(.ident) orelse return null;
    return ident.span();
}

fn rust_const_value(declaration: RustView) ?RustView {
    assert(declaration.index() < declaration.tree.count());

    const equal = declaration.token_first(.equal) orelse return null;
    var children = declaration.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() > equal) return child;
    }

    return null;
}

fn rust_resolve_qualified_method(
    methods: *RustMethods,
    options: *const struct { expression_path: RustView, site: RustView },
) ?u32 {
    const context = methods.context;

    assert(options.expression_path.kind() == .expr_path);
    assert(context.front.language == .rust);
    assert(options.site.kind() == .expr_call);

    const path = options.expression_path.child_first_of(.path) orelse return null;
    var segments = path.children_of(.path_segment);
    const first = segments.next() orelse return null;
    const second = segments.next() orelse return null;
    if (segments.next() != null) return null;

    const head_text = first.text(context.source);
    const member_node = second.child_first_of(.ident) orelse return null;
    const member_name = member_node.text(context.source);
    const is_self = std.mem.eql(u8, head_text, "Self");

    const site_implementation = if (is_self)
        rust_enclosing_implementation_node(options.site) orelse return null
    else
        null;

    const type_name = if (site_implementation) |implementation_node| blk: {
        const owner = no_recursion_rust.owner_of(implementation_node) orelse return null;
        break :blk owner.text(context.source);
    } else head_text;

    return methods.find(&.{
        .implementation = site_implementation,
        .name = member_name,
        .owner = type_name,
    });
}

fn rust_enclosing_implementation_node(node: RustView) ?RustView {
    assert(node.index() < node.tree.count());

    var current: ?RustView = node;

    for (0..peel_depth_max * 4) |_| {
        const held = current orelse return null;
        if (held.kind() == .item_impl) return held;

        current = held.parent();
    }

    return null;
}

test "go function alias, method value, and method expression close cycles" {
    const alias =
        \\package main
        \\
        \\func walk(n int) int {
        \\    if n == 0 {
        \\        return 0
        \\    }
        \\    again := walk
        \\    return again(n - 1)
        \\}
        \\
    ;

    const method_value =
        \\package main
        \\
        \\type Node struct {
        \\    next *Node
        \\}
        \\
        \\func (n *Node) Value() int {
        \\    if n == nil {
        \\        return 0
        \\    }
        \\    g := n.next.Value
        \\    return g()
        \\}
        \\
    ;

    const method_expression =
        \\package main
        \\
        \\type Node struct {
        \\    next *Node
        \\}
        \\
        \\func (n *Node) Expr() int {
        \\    if n == nil {
        \\        return 0
        \\    }
        \\    f := (*Node).Expr
        \\    return f(n.next)
        \\}
        \\
    ;

    var found_alias = try testing.analyze(no_recursion, .go, alias);
    defer found_alias.deinit();

    var found_value = try testing.analyze(no_recursion, .go, method_value);
    defer found_value.deinit();

    var found_expression = try testing.analyze(no_recursion, .go, method_expression);
    defer found_expression.deinit();

    try std.testing.expectEqual(@as(u32, 1), found_alias.count());
    try std.testing.expectEqual(@as(u32, 1), found_value.count());
    try std.testing.expectEqual(@as(u32, 1), found_expression.count());
}

test "a go alias whose address is taken may hold another function" {
    const source =
        \\package probe
        \\
        \\func change(held *func(int)) {
        \\    *held = other
        \\}
        \\
        \\func other(n int) {}
        \\
        \\func plain(n int) {
        \\    again := plain
        \\    again(n - 1)
        \\}
        \\
        \\func taken(n int) {
        \\    again := taken
        \\    change(&again)
        \\    again(n - 1)
        \\}
        \\
        \\func wrapped(n int) {
        \\    again := wrapped
        \\    pointer := &(again)
        \\    *pointer = other
        \\    again(n - 1)
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .go, source, &.{.{ 11, 5 }});
}

test "go method values of an element, a local, and a generic type close cycles" {
    const source =
        \\package sample
        \\
        \\type Node struct {
        \\    list  []Node
        \\    next  *Node
        \\    owner Owner
        \\    table map[string]*Node
        \\}
        \\
        \\type Owner interface{ Owned() int }
        \\
        \\type Pair[Item any] struct{ next *Pair[Item] }
        \\
        \\func (n *Node) Composite() int {
        \\    other := &Node{}
        \\    again := other.Composite
        \\    return again()
        \\}
        \\
        \\func (n *Node) Indexed() int {
        \\    again := n.list[0].Indexed
        \\    return again()
        \\}
        \\
        \\func (n *Node) Local() int {
        \\    other := n.next
        \\    again := other.Local
        \\    return again()
        \\}
        \\
        \\func (n *Node) Mapped() int {
        \\    again := n.table["a"].Mapped
        \\    return again()
        \\}
        \\
        \\func (n *Node) Owned() int {
        \\    again := n.owner.Owned
        \\    return again()
        \\}
        \\
        \\func (p *Pair[Item]) Next() int {
        \\    again := p.next.Next
        \\    return again()
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .go, source, &.{
        .{ 17, 12 },
        .{ 22, 12 },
        .{ 28, 12 },
        .{ 33, 12 },
        .{ 43, 12 },
    });
}

test "a go method expression reaches a type of another file" {
    const source =
        \\package sample
        \\
        \\func (n *Node) Expression() int {
        \\    again := (*Node).Expression
        \\    return again(n.next)
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .go, source, &.{.{ 5, 12 }});
}

test "a go parameter or a local type with the name of a type hides its methods" {
    const source =
        \\package sample
        \\
        \\type Leaf struct{ value int }
        \\
        \\type Node struct{ next *Node }
        \\
        \\func (l Leaf) Shadowed(depth int) int {
        \\    return l.value + depth
        \\}
        \\
        \\func (n *Node) Expression() int {
        \\    type Node struct{ *Other }
        \\
        \\    again := (*Node).Expression
        \\    return again(nil)
        \\}
        \\
        \\func (n *Node) Hidden() int {
        \\    type Node struct{ Hidden func() int }
        \\
        \\    var other Node
        \\    again := other.Hidden
        \\    return again()
        \\}
        \\
        \\func (n *Node) Shadowed(Node Leaf) int {
        \\    again := Node.Shadowed
        \\    return again(3)
        \\}
        \\
        \\type Other struct{ value int }
        \\
        \\func (o *Other) Expression() int {
        \\    return o.value
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .go, source);
}

test "rust let and const function aliases close cycles while mut aliases stay quiet" {
    const local_alias =
        \\fn walk(n: u32) -> u32 {
        \\    if n == 0 {
        \\        return 0;
        \\    }
        \\    let again = walk;
        \\    again(n - 1)
        \\}
        \\
    ;

    const const_alias =
        \\const STEP: fn(u32) -> u32 = step;
        \\
        \\fn step(n: u32) -> u32 {
        \\    if n == 0 {
        \\        return 0;
        \\    }
        \\    STEP(n - 1)
        \\}
        \\
    ;

    const mut_rebound =
        \\fn stop(n: u32) -> u32 {
        \\    n
        \\}
        \\
        \\fn walk(n: u32) -> u32 {
        \\    if n == 0 {
        \\        return 0;
        \\    }
        \\    let mut again: fn(u32) -> u32 = walk;
        \\    again = stop;
        \\    again(n - 1)
        \\}
        \\
    ;

    const method_alias =
        \\struct Node;
        \\
        \\impl Node {
        \\    fn step(&self, n: u32) -> u32 {
        \\        if n == 0 {
        \\            return 0;
        \\        }
        \\        let f = Self::step;
        \\        f(self, n - 1)
        \\    }
        \\}
        \\
    ;

    var found_local = try testing.analyze(no_recursion, .rust, local_alias);
    defer found_local.deinit();

    var found_const = try testing.analyze(no_recursion, .rust, const_alias);
    defer found_const.deinit();

    var found_method = try testing.analyze(no_recursion, .rust, method_alias);
    defer found_method.deinit();

    try std.testing.expectEqual(@as(u32, 1), found_local.count());
    try std.testing.expectEqual(@as(u32, 1), found_const.count());
    try std.testing.expectEqual(@as(u32, 1), found_method.count());
    try testing.expect_quiet(no_recursion, .rust, mut_rebound);
}

test "odin procedure alias and proc group close cycles" {
    const alias =
        \\package main
        \\
        \\walk :: proc(n: int) -> int {
        \\    if n == 0 {
        \\        return 0
        \\    }
        \\    again :: walk
        \\    return again(n - 1)
        \\}
        \\
    ;

    const process_group =
        \\package main
        \\
        \\print_str :: proc(s: string) -> int {
        \\    return len(s)
        \\}
        \\
        \\print_int :: proc(n: int) -> int {
        \\    if n == 0 {
        \\        return 0
        \\    }
        \\    return print(n - 1)
        \\}
        \\
        \\print :: proc{print_int, print_str}
        \\
    ;

    var found_alias = try testing.analyze(no_recursion, .odin, alias);
    defer found_alias.deinit();

    var found_group = try testing.analyze(no_recursion, .odin, process_group);
    defer found_group.deinit();

    try std.testing.expectEqual(@as(u32, 1), found_alias.count());
    try std.testing.expectEqual(@as(u32, 1), found_group.count());
}

test "odin proc groups match call arity and argument shape without false cycles" {
    const groups =
        \\package probe
        \\
        \\sin_f32 :: proc "c" (x: f32) -> f32 {
        \\    return x
        \\}
        \\
        \\sin_vec2 :: proc "c" (x: [2]f32) -> [2]f32 {
        \\    return {sin(x.x), sin(x.y)}
        \\}
        \\
        \\sin :: proc {
        \\    sin_f32,
        \\    sin_vec2,
        \\}
        \\
        \\validate_ymd :: proc(year: int, month: int, day: int) -> bool {
        \\    return year > 0 && month > 0 && day > 0
        \\}
        \\
        \\validate_date :: proc(date: [3]int) -> bool {
        \\    return validate(date[0], date[1], date[2])
        \\}
        \\
        \\validate :: proc {
        \\    validate_ymd,
        \\    validate_date,
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .odin, groups);

    const cbor_group =
        \\package main
        \\
        \\Value :: union { u8, ^[]Value }
        \\
        \\to_diagnostic_format :: proc {
        \\    to_diagnostic_format_string,
        \\    to_diagnostic_format_writer,
        \\}
        \\
        \\to_diagnostic_format_string :: proc(
        \\    val: Value,
        \\    padding := 0,
        \\    allocator := context.allocator,
        \\) -> string {
        \\    return to_diagnostic_format_writer(nil, val, padding)
        \\}
        \\
        \\to_diagnostic_format_writer :: proc(w: io.Writer, val: Value, padding := 0) -> string {
        \\    padding := padding
        \\    to_diagnostic_format(w, val, padding)
        \\    return ""
        \\}
        \\
    ;

    var cbor_findings = try testing.analyze(no_recursion, .odin, cbor_group);
    defer cbor_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), cbor_findings.count());
    try std.testing.expect(
        std.mem.find(u8, cbor_findings.message(0), "to_diagnostic_format_writer") != null,
    );
}

test "rust qualified method lookup resolves inherent impls separately from trait impls" {
    const from_impls =
        \\use std::borrow::Cow;
        \\
        \\pub struct Interned {
        \\    inner: &'static str,
        \\}
        \\
        \\impl<'a> From<&'a str> for Interned {
        \\    fn from(item: &'a str) -> Self {
        \\        Interned::new(item)
        \\    }
        \\}
        \\
        \\impl<'a> From<Cow<'a, str>> for Interned {
        \\    fn from(cs: Cow<'a, str>) -> Self {
        \\        Interned { inner: cs.into_owned().leak() }
        \\    }
        \\}
        \\
        \\impl Interned {
        \\    pub fn new(s: &str) -> Interned {
        \\        Interned::from(Cow::Borrowed(s))
        \\    }
        \\}
        \\
    ;

    const delegate_two =
        \\pub trait Listener {
        \\    async fn accept(&mut self) -> u32;
        \\}
        \\
        \\impl Listener for tokio::net::TcpListener {
        \\    async fn accept(&mut self) -> u32 {
        \\        loop {
        \\            match Self::accept(self).await {
        \\                Ok((stream, _)) => return stream,
        \\                Err(error) => handle(error).await,
        \\            }
        \\        }
        \\    }
        \\}
        \\
        \\impl Listener for tokio::net::UnixListener {
        \\    async fn accept(&mut self) -> u32 {
        \\        loop {
        \\            match Self::accept(self).await {
        \\                Ok((stream, _)) => return stream,
        \\                Err(error) => handle(error).await,
        \\            }
        \\        }
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, from_impls);
    try testing.expect_quiet(no_recursion, .rust, delegate_two);
}

test "odin parameter defaults that name each other end the shape of an argument" {
    const names_itself =
        \\package probe
        \\
        \\group :: proc {
        \\    first,
        \\    second,
        \\}
        \\
        \\first :: proc(n: int, m := m) -> int {
        \\    return group(n, m)
        \\}
        \\
        \\second :: proc(n: f32) -> int {
        \\    return 0
        \\}
        \\
    ;

    const name_each_other =
        \\package probe
        \\
        \\group :: proc {
        \\    first,
        \\    second,
        \\}
        \\
        \\first :: proc(n: int, a := b, b := a) -> int {
        \\    return group(n, a + b)
        \\}
        \\
        \\second :: proc(n: f32) -> int {
        \\    return 0
        \\}
        \\
    ;

    const by_shape =
        \\package probe
        \\
        \\group :: proc {
        \\    first,
        \\    second,
        \\}
        \\
        \\first :: proc(n: int, m := "b", b := m) -> int {
        \\    return group(n, b)
        \\}
        \\
        \\second :: proc(n: int, m: f64) -> int {
        \\    return first(n)
        \\}
        \\
        \\third :: proc(n: int, m := 1.5, b := m * 2) -> int {
        \\    return other(n, b + 1)
        \\}
        \\
        \\other :: proc {
        \\    third_text,
        \\    fourth,
        \\}
        \\
        \\third_text :: proc(n: int, m: string) -> int {
        \\    return third(n)
        \\}
        \\
        \\fourth :: proc(n: int, m: f64) -> int {
        \\    return 0
        \\}
        \\
    ;

    var names = try testing.analyze(no_recursion, .odin, names_itself);
    defer names.deinit();

    var pair = try testing.analyze(no_recursion, .odin, name_each_other);
    defer pair.deinit();

    var shaped = try testing.analyze(no_recursion, .odin, by_shape);
    defer shaped.deinit();

    try std.testing.expectEqual(@as(u32, 1), names.count());
    try std.testing.expectEqual(@as(u32, 1), pair.count());
    try std.testing.expectEqual(@as(u32, 1), shaped.count());
}
