const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_dynamic_alloc = @import("no_dynamic_alloc.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Context = @import("../context.zig");
const JavascriptView = scylla.javascript.View;
const Language = scylla.Language;
const Namesakes = @import("namesakes.zig");
const Span = scylla.Span;
const View = scylla.View;

const MemberParts = struct {
    leaf: []const u8,
    receiver: View,
};

const BoundRows = struct {
    bound: Binding,
    declared: ?u32,
    named: []const u32,

    fn of(context: *const Context, namesakes: *const Namesakes, bound: Binding) BoundRows {
        assert(bound.name.length > 0);
        assert(namesakes.order.len <= context.tables.functions().len);

        const name = context.span_text(bound.name);
        const is_a_node = bound.node < context.front.node_count();
        const declared = if (is_a_node) no_dynamic_alloc.row_of(context, bound.node) else null;
        const is_tracked = declared != null and declared.? < namesakes.order.len;

        return .{
            .bound = bound,
            .declared = if (is_tracked) declared else null,
            .named = namesakes.rows_in(namesakes.named(name)),
        };
    }

    fn next(rows: *BoundRows, context: *const Context) ?u32 {
        const functions = context.tables.functions();

        assert(rows.named.len <= functions.len);

        if (rows.declared) |row| {
            rows.declared = null;

            return row;
        }

        for (0..rows.named.len) |_| {
            const row = rows.named[0];

            rows.named = rows.named[1..];

            if (std.meta.eql(functions[row].name, rows.bound.name)) return row;
        }

        return null;
    }
};

const ReceiverTarget = struct {
    allow_unique_fallback: bool,
    call: View,
    leaf: []const u8,
    receiver: View,
};

const ancestry_max: u32 = 32;
const argument_scan_max: u32 = 64;
const python_constructor = "__init__";
const receiver_types_max = scylla.Calls.method_targets_max;
const self_names = [_][]const u8{ "cls", "self", "this" };
const unwrap_depth_max: u32 = 16;

pub fn collect_module_calls(context: *const Context, bridge: anytype) void {
    assert(bridge.tracked <= context.tables.functions().len);
    assert(context.source.len <= std.math.maxInt(u32));

    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const offset = call.span().offset;
        if (no_dynamic_alloc.function_running(context, offset) != null) continue;
        if (bridge.is_test(offset)) continue;
        if (bridge.is_instance_field(call)) continue;

        mark_module_call(context, bridge, call);
    }
}

fn mark_module_call(context: *const Context, bridge: anytype, call: View) void {
    assert(call.category() == .call);
    assert(bridge.tracked <= context.tables.functions().len);

    const held = call.as_call() orelse return;
    const leaf = held.name_text(context.source) orelse return;
    if (leaf.len == 0) return;

    if (held.receiver()) |receiver| {
        mark_module_member(context, bridge, .{
            .call = call,
            .leaf = leaf,
            .receiver = receiver,
        });

        return;
    }

    const callee = held.callee() orelse return;

    if (bare_callee_span(callee)) |span| {
        if (binding_of_span(context, span)) |bound| {
            mark_module_by_binding(context, bridge, bound);

            return;
        }
    }

    mark_module_free_by_name(context, bridge, leaf);
}

fn mark_module_by_binding(context: *const Context, bridge: anytype, bound: Binding) void {
    assert(bound.name.end() <= context.source.len);
    assert(bridge.tracked <= context.tables.functions().len);

    var rows: BoundRows = .of(context, bridge.namesakes, bound);

    for (0..rows.named.len + 1) |_| {
        const row = rows.next(context) orelse return;

        bridge.mark_module_init(row);
    }
}

fn mark_module_free_by_name(context: *const Context, bridge: anytype, name: []const u8) void {
    assert(name.len > 0);
    assert(bridge.tracked <= context.tables.functions().len);

    const namesakes = bridge.namesakes;
    const range = namesakes.named(name);
    if (range.count() == 0) return;

    for (namesakes.rows_in(namesakes.unheld(range))) |row| {
        bridge.mark_module_init(row);
    }

    const alias = context.tables.file_alias orelse return;
    const functions = context.tables.functions();

    for (namesakes.rows_in(namesakes.owned_by(range, context.span_text(alias)))) |row| {
        const container = functions[row].container orelse continue;

        if (container.offset == alias.offset) bridge.mark_module_init(row);
    }
}

fn mark_module_member(
    context: *const Context,
    bridge: anytype,
    options: struct { call: View, leaf: []const u8, receiver: View },
) void {
    assert(options.leaf.len > 0);
    assert(bridge.tracked <= context.tables.functions().len);

    var type_names: [receiver_types_max][]const u8 = undefined;

    const resolved = context.tables.receiver_types_of(
        &.{ .node = options.call, .receiver = options.receiver },
        &type_names,
    );

    for (resolved) |type_name| {
        mark_module_container_method(context, bridge, &.{
            .container = type_name,
            .leaf = options.leaf,
        });
    }

    const written = scan.trim_ascii(context.span_text(options.receiver.span()));
    if (written.len == 0) return;

    mark_module_container_method(context, bridge, &.{ .container = written, .leaf = options.leaf });
}

fn mark_module_container_method(
    context: *const Context,
    bridge: anytype,
    options: *const struct { container: []const u8, leaf: []const u8 },
) void {
    assert(options.container.len > 0);
    assert(options.leaf.len > 0);
    assert(bridge.tracked <= context.tables.functions().len);

    const namesakes = bridge.namesakes;
    const functions = context.tables.functions();
    const range = namesakes.named(options.leaf);
    if (range.count() == 0) return;

    for (namesakes.rows_in(namesakes.owned_by(range, options.container))) |row| {
        const owner = functions[row].container orelse continue;

        if (std.mem.eql(u8, context.span_text(owner), options.container)) {
            bridge.mark_module_init(row);
        }
    }
}

pub fn promote(context: *const Context, bridge: anytype) void {
    assert(bridge.tracked <= context.tables.functions().len);
    assert(context.source.len <= std.math.maxInt(u32));

    var calls = context.views(.call);

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const offset = call.span().offset;
        if (bridge.is_test(offset)) continue;

        if (no_dynamic_alloc.function_running(context, offset) != null) {
            if (!bridge.has_enclosing_row(call)) promote_closure_call(context, bridge, call);
        }

        promote_callback_arguments(context, bridge, call);
    }
}

fn promote_closure_call(context: *const Context, bridge: anytype, call: View) void {
    assert(call.category() == .call);
    assert(bridge.tracked <= context.tables.functions().len);

    const held = call.as_call() orelse return;
    const leaf = held.name_text(context.source) orelse return;
    if (leaf.len == 0) return;

    if (held.receiver()) |receiver| {
        promote_receiver_target(context, bridge, &.{
            .call = call,
            .leaf = leaf,
            .receiver = receiver,
            .allow_unique_fallback = true,
        });

        return;
    }

    const callee = held.callee() orelse return;
    const span = bare_callee_span(callee) orelse return;

    if (promote_by_binding(context, bridge, span)) return;

    promote_free_by_name(context, bridge, leaf);
}

fn promote_callback_arguments(context: *const Context, bridge: anytype, call: View) void {
    assert(call.category() == .call);
    assert(bridge.tracked <= context.tables.functions().len);

    const held = call.as_call() orelse return;
    var arguments = held.arguments();

    for (0..argument_scan_max) |_| {
        const raw = arguments.next() orelse break;
        const argument = unwrap_argument(context, raw);

        promote_argument_target(context, bridge, &.{ .argument = argument, .call = call });
    }
}

fn promote_argument_target(
    context: *const Context,
    bridge: anytype,
    options: *const struct { argument: View, call: View },
) void {
    assert(options.call.category() == .call);
    assert(bridge.tracked <= context.tables.functions().len);
    assert(options.argument.index() > options.call.index());

    if (argument_identifier_span(options.argument)) |span| {
        _ = promote_by_binding(context, bridge, span);

        return;
    }

    const member = argument_member_parts(context, options.argument) orelse return;

    promote_receiver_target(context, bridge, &.{
        .call = options.call,
        .leaf = member.leaf,
        .receiver = member.receiver,
        .allow_unique_fallback = false,
    });
}

fn unwrap_argument(context: *const Context, raw: View) View {
    assert(raw.index() < context.front.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    var current = raw;

    for (0..unwrap_depth_max) |_| {
        const next = switch (current) {
            .javascript => |held| unwrap_javascript_step(context, held),
            .python => |held| unwrap_python_step(held),
            else => return current,
        };

        const found = next orelse return current;
        if (found.index() == current.index()) return current;

        current = found;
    }

    return current;
}

fn unwrap_javascript_step(context: *const Context, node: JavascriptView) ?View {
    assert(node.node < node.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    switch (node.kind()) {
        .as_expression,
        .non_null_expression,
        .parenthesized_expression,
        .satisfies_expression,
        => {
            const inner = node.child_first() orelse return null;
            return .{ .javascript = inner };
        },
        .type_assertion => {
            const inner = node.child_at(1) orelse return null;
            return .{ .javascript = inner };
        },
        .call_expression => {
            const js_call = node.as_call() orelse return null;
            const callee = js_call.callee() orelse return null;
            if (callee.kind() != .member_expression) return null;

            const member = callee.as_member() orelse return null;
            const property = member.property() orelse return null;
            if (!std.mem.eql(u8, property.text(context.source), "bind")) return null;

            const object = member.object() orelse return null;
            return .{ .javascript = object };
        },
        else => return null,
    }
}

fn unwrap_python_step(node: scylla.python.View) ?View {
    assert(node.node < node.node_count());

    if (node.kind() == .keyword) {
        const keyword = node.as_keyword() orelse return null;
        const value = keyword.value() orelse return null;
        return .{ .python = value };
    }

    return null;
}

fn argument_identifier_span(argument: View) ?Span {
    assert(argument.index() < argument.node_count());

    return switch (argument) {
        .go => |held| if (held.kind() == .identifier) held.span() else null,
        .javascript => |held| if (held.kind() == .identifier_node) held.span() else null,
        .odin => |held| if (held.kind() == .identifier) held.span() else null,
        .python => |held| if (held.kind() == .name_node) held.span() else null,
        .rust => |held| if (held.kind() == .identifier) held.span() else null,
        .zig => |held| if (held.kind() == .identifier) held.span() else null,
    };
}

fn argument_member_parts(context: *const Context, argument: View) ?MemberParts {
    assert(argument.index() < context.front.node_count());
    assert(context.source.len <= std.math.maxInt(u32));

    switch (argument) {
        .javascript => |held| {
            if (held.kind() != .member_expression) return null;

            const member = held.as_member() orelse return null;
            const object = member.object() orelse return null;
            const property = member.property() orelse return null;
            const leaf = property.text(context.source);
            if (leaf.len == 0) return null;

            return .{ .leaf = leaf, .receiver = .{ .javascript = object } };
        },
        .python => |held| {
            if (held.kind() != .attribute) return null;

            const object = held.child_first() orelse return null;
            const leaf = trailing_identifier_text(context, held.span()) orelse return null;

            return .{ .leaf = leaf, .receiver = .{ .python = object } };
        },
        else => return null,
    }
}

fn bare_callee_span(callee: View) ?Span {
    assert(callee.index() < callee.node_count());

    var current = callee;

    for (0..unwrap_depth_max) |_| {
        if (argument_identifier_span(current)) |span| return span;

        if (current == .javascript) {
            const transparent = current.javascript.kind() == .parenthesized_expression or
                current.javascript.kind() == .non_null_expression or
                current.javascript.kind() == .instantiation_expression;

            if (transparent) {
                const inner = current.javascript.child_first() orelse return null;

                current = .{ .javascript = inner };

                continue;
            }
        }

        return null;
    }

    return null;
}

fn promote_by_binding(context: *const Context, bridge: anytype, span: Span) bool {
    assert(span.end() <= context.source.len);
    assert(bridge.tracked <= context.tables.functions().len);

    const bound = binding_of_span(context, span) orelse return false;
    var rows: BoundRows = .of(context, bridge.namesakes, bound);
    var promoted = false;

    for (0..rows.named.len + 1) |_| {
        const row = rows.next(context) orelse break;

        bridge.promote_row(row);
        promoted = true;
    }

    return promoted;
}

fn promote_free_by_name(context: *const Context, bridge: anytype, name: []const u8) void {
    assert(name.len > 0);
    assert(bridge.tracked <= context.tables.functions().len);

    const namesakes = bridge.namesakes;
    const range = namesakes.named(name);
    if (range.count() == 0) return;

    for (namesakes.rows_in(namesakes.unheld(range))) |row| {
        bridge.promote_row(row);
    }
}

fn promote_receiver_target(
    context: *const Context,
    bridge: anytype,
    target: *const ReceiverTarget,
) void {
    assert(target.leaf.len > 0);
    assert(bridge.tracked <= context.tables.functions().len);

    const receiver_text = scan.trim_ascii(context.span_text(target.receiver.span()));
    var matched = false;

    if (scan.word_in(&self_names, receiver_text)) {
        promote_overrides(context, bridge, target.call, target.leaf);

        if (enclosing_container_name(context, target.call)) |container| {
            if (promote_container_method(context, bridge, &.{
                .container = container,
                .leaf = target.leaf,
            })) return;
        }
    }

    var type_names: [receiver_types_max][]const u8 = undefined;

    const resolved = context.tables.receiver_types_of(
        &.{ .node = target.call, .receiver = target.receiver },
        &type_names,
    );

    for (resolved) |type_name| {
        if (promote_container_method(context, bridge, &.{
            .container = type_name,
            .leaf = target.leaf,
        })) matched = true;
    }

    if (receiver_text.len > 0) {
        if (promote_container_method(context, bridge, &.{
            .container = receiver_text,
            .leaf = target.leaf,
        })) matched = true;
    }

    if (matched) return;
    if (!target.allow_unique_fallback) return;

    const named = bridge.namesakes.named(target.leaf);

    if (named.count() == 1) bridge.promote_row(bridge.namesakes.rows_in(named)[0]);
}

fn promote_overrides(
    context: *const Context,
    bridge: anytype,
    node: View,
    leaf: []const u8,
) void {
    assert(node.index() < node.node_count());
    assert(leaf.len > 0);
    assert(bridge.tracked <= context.tables.functions().len);

    if (std.mem.eql(u8, leaf, python_constructor)) return;

    const base = node.ancestor_of(.@"struct") orelse return;
    if (!has_a_subclass(context, base)) return;

    const functions = context.tables.functions();
    const named = bridge.namesakes.named(leaf);

    for (bridge.namesakes.rows_in(named)) |row| {
        if (functions[row].container == null) continue;

        const class = context.view(functions[row].node).ancestor_of(.@"struct") orelse continue;

        if (descends_from(context, &.{ .base = base, .class = class })) bridge.promote_row(row);
    }
}

fn has_a_subclass(context: *const Context, base: View) bool {
    assert(base.category() == .@"struct");
    assert(base.index() < context.front.node_count());

    const name = container_name(context, base) orelse return false;
    var derived = context.listed(&.{ .name = name, .role = .derived_class });

    for (0..derived.remaining()) |_| {
        const class = context.view(derived.next() orelse return false);
        const container = class.as_container() orelse continue;
        var bases = container.bases();

        for (0..bases.remaining) |_| {
            const above = class_of_base(context, bases.next() orelse break) orelse continue;
            if (above == base.index()) return true;
        }
    }

    return false;
}

fn descends_from(context: *const Context, options: *const struct { base: View, class: View }) bool {
    assert(options.class.category() == .@"struct");
    assert(options.base.category() == .@"struct");

    var pending: [ancestry_max]u32 = undefined;
    var count: u32 = 1;

    pending[0] = options.class.index();

    for (0..ancestry_max) |cursor| {
        if (cursor >= count) return false;

        const container = context.view(pending[cursor]).as_container() orelse continue;
        var bases = container.bases();

        for (0..bases.remaining) |_| {
            const written = bases.next() orelse break;
            const above = class_of_base(context, written) orelse continue;
            if (above == options.base.index()) return true;
            if (count == ancestry_max) break;

            pending[count] = above;
            count += 1;
        }
    }

    return false;
}

fn class_of_base(context: *const Context, written: View) ?u32 {
    assert(written.index() < context.front.node_count());

    const bound = base_binding(context, written) orelse return null;

    var classes = context.nodes().nodes_of(&.{
        .category = .@"struct",
        .name = context.span_text(bound.name),
    });

    for (0..context.front.node_count()) |_| {
        const class = classes.next() orelse return null;
        const container = class.as_container() orelse continue;
        const name = container.name_token() orelse continue;
        if (context.front_token(name).offset == bound.name.offset) return class.index();
    }

    return null;
}

pub fn base_binding(context: *const Context, written: View) ?Binding {
    assert(written.index() < context.front.node_count());
    assert(written.span().end() <= context.source.len);

    const tokens = context.tokens_in(written.span());
    if (tokens.len == 0) return null;
    if (tokens[0].kind != .identifier) return null;

    if (tokens.len > 1) {
        if (tokens[1].is_punctuation(.dot)) return null;
    }

    return binding_of_span(context, tokens[0].span());
}

fn promote_container_method(
    context: *const Context,
    bridge: anytype,
    options: *const struct { container: []const u8, leaf: []const u8 },
) bool {
    assert(options.container.len > 0);
    assert(options.leaf.len > 0);
    assert(bridge.tracked <= context.tables.functions().len);

    const namesakes = bridge.namesakes;
    const functions = context.tables.functions();
    const range = namesakes.named(options.leaf);
    if (range.count() == 0) return false;

    var matched = false;

    for (namesakes.rows_in(namesakes.owned_by(range, options.container))) |row| {
        const owner = functions[row].container orelse continue;
        if (!std.mem.eql(u8, context.span_text(owner), options.container)) continue;

        bridge.promote_row(row);
        matched = true;
    }

    return matched;
}

fn enclosing_container_name(context: *const Context, node: View) ?[]const u8 {
    assert(node.index() < context.front.node_count());

    const class = node.ancestor_of(.@"struct") orelse return null;

    return container_name(context, class);
}

fn container_name(context: *const Context, class: View) ?[]const u8 {
    assert(class.category() == .@"struct");
    assert(class.index() < context.front.node_count());

    const container = class.as_container() orelse return null;
    const token = container.name_token() orelse return null;
    const text = context.front_text(token);
    return if (text.len > 0) text else null;
}

fn binding_of_span(context: *const Context, span: Span) ?Binding {
    assert(span.end() <= context.source.len);
    assert(span.length > 0);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(span) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| if (index < bindings.count()) bindings.at(index) else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn trailing_identifier_text(context: *const Context, span: Span) ?[]const u8 {
    assert(span.end() <= context.source.len);
    assert(span.length > 0);

    const tokens = context.tokens_in(span);
    var cursor = tokens.len;

    for (0..tokens.len) |_| {
        cursor -= 1;

        if (tokens[cursor].kind != .identifier) continue;

        const text = context.text(tokens[cursor]);
        return if (text.len > 0) text else null;
    }

    return null;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(no_dynamic_alloc, language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "module-level closure calls move javascript initializers into the run phase" {
    const setup_source = "function setup() {\n    return [1];\n}\n" ++
        "window.addEventListener(\"load\", () => {\n    setup();\n});\n";

    const member_source = "const S = {\n    init: function () {\n        return [1];\n    },\n" ++
        "};\nwindow.addEventListener(\"load\", () => {\n    S.init();\n});\n";

    const startup_source = "const S = {\n    init: function () {\n        return [1];\n    },\n" ++
        "};\nS.init();\n";

    try expect_count(.javascript, setup_source, 1);
    try expect_count(.javascript, member_source, 1);
    try testing.expect_quiet(no_dynamic_alloc, .javascript, startup_source);
}

test "a helper passed as a callback argument reports in javascript typescript and python" {
    const ts_source = "interface Bus {\n" ++
        "    subscribe(listener: () => void, owner: object): void;\n}\n" ++
        "export class Panel {\n    items: number[][] = [];\n    constructor(bus: Bus) {\n" ++
        "        bus.subscribe(this.update, this);\n        this.update();\n    }\n" ++
        "    private update(): void {\n        this.items.push([1]);\n    }\n}\n";

    const js_source = "function update(state) {\n    state.items.push([1]);\n}\n" ++
        "export function init(bus, state) {\n    bus.subscribe(update);\n    update(state);\n}\n";

    const bound_source = "export class Panel {\n    items = [];\n    constructor(bus) {\n" ++
        "        bus.subscribe(this.update.bind(this));\n        this.update();\n    }\n" ++
        "    update() {\n        this.items.push([1]);\n    }\n}\n";

    const py_source = "class Panel:\n    def __init__(self, bus):\n        self.items = []\n" ++
        "        bus.subscribe(self.update)\n        self.update()\n\n" ++
        "    def update(self):\n        self.items.append([1])\n";

    try expect_count(.typescript, ts_source, 2);
    try expect_count(.javascript, js_source, 2);
    try expect_count(.javascript, bound_source, 2);
    try expect_count(.python, py_source, 2);
}

test "one-level helper limit reports non-named callees while initializers follow caller phase" {
    const helper_to_helper = "function leaf() {\n    return [];\n}\n" ++
        "function middle() {\n    return leaf();\n}\n" ++
        "export function init() {\n    return middle();\n}\n";

    const ctor_helper_startup = "class B {\n    constructor() {\n        this.items = [];\n" ++
        "    }\n}\nexport class A {\n    constructor() {\n        this.h();\n    }\n" ++
        "    h() {\n        this.b = new B();\n    }\n}\n";

    const ctor_helper_run = "class B {\n    constructor() {\n        this.items = [];\n" ++
        "    }\n}\nclass A {\n    constructor() {\n        this.h();\n    }\n" ++
        "    h() {\n        this.b = new B();\n    }\n}\n" ++
        "export function work() {\n    return new A();\n}\n";

    try expect_count(.javascript, helper_to_helper, 1);
    try testing.expect_quiet(no_dynamic_alloc, .javascript, ctor_helper_startup);
    try expect_count(.javascript, ctor_helper_run, 1);
}

test "a python lambda at module scope, in a class, or at the end of init reports" {
    const source = "BUILD = lambda: [1]\n\n\nclass Registry:\n    make = lambda self: [2]\n\n" ++
        "    def __init__(self):\n        self.build = lambda: list()\n\n\n" ++
        "class Held:\n    def __init__(self):\n        self.build = lambda: [3]\n";

    try testing.expect_anchors(no_dynamic_alloc, .python, source, &.{
        .{ 8, 30 },
        .{ 1, 17 },
        .{ 5, 25 },
        .{ 13, 30 },
    });
}

test "a zig init called from a loop or run phase reports at the call and inside init" {
    const called_in_loop = "const std = @import(\"std\");\n" ++
        "const Allocator = std.mem.Allocator;\n\n" ++
        "const Parser = struct {\n    buf: []u8,\n\n" ++
        "    fn init(gpa: Allocator) !Parser {\n" ++
        "        return .{ .buf = try gpa.alloc(u8, 16) };\n    }\n};\n\n" ++
        "pub fn main(gpa: Allocator, count: usize) !void {\n" ++
        "    for (0..count) |_| {\n" ++
        "        var parser = try Parser.init(gpa);\n        _ = &parser;\n    }\n}\n";

    const setup_only = "const std = @import(\"std\");\n" ++
        "const Allocator = std.mem.Allocator;\n\n" ++
        "const Parser = struct {\n    buf: []u8,\n\n" ++
        "    fn init(gpa: Allocator) !Parser {\n" ++
        "        return .{ .buf = try gpa.alloc(u8, 16) };\n    }\n};\n\n" ++
        "pub fn main(gpa: Allocator, count: usize) !void {\n" ++
        "    var parser = try Parser.init(gpa);\n    for (0..count) |_| {\n" ++
        "        _ = &parser;\n    }\n}\n";

    const setup_via_helper = "const std = @import(\"std\");\n" ++
        "const Allocator = std.mem.Allocator;\n\n" ++
        "const Parser = struct {\n    buf: []u8,\n\n" ++
        "    fn init(gpa: Allocator) !Parser {\n" ++
        "        return .{ .buf = try gpa.alloc(u8, 16) };\n    }\n};\n\n" ++
        "fn build(gpa: Allocator) !Parser {\n    return try Parser.init(gpa);\n}\n\n" ++
        "pub fn main(gpa: Allocator, count: usize) !void {\n" ++
        "    var parser = try build(gpa);\n    for (0..count) |_| {\n" ++
        "        _ = &parser;\n    }\n}\n";

    try testing.expect_anchors(no_dynamic_alloc, .zig, called_in_loop, &.{
        .{ 8, 30 },
        .{ 14, 26 },
    });
    try testing.expect_quiet(no_dynamic_alloc, .zig, setup_only);
    try testing.expect_quiet(no_dynamic_alloc, .zig, setup_via_helper);
}
