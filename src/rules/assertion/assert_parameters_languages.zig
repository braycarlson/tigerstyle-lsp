const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_parameters = @import("assert_parameters.zig");
const go_testing = @import("../go_testing.zig");
const rust_types = @import("../rust_types.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Function = scylla.View.Function;
const Language = scylla.Language;
const Parameter = scylla.View.Parameter;
const RustView = scylla.rust.View;
const View = scylla.View;
const parameter_count_max = scylla.limits.parameter_count_max;

pub const RustBinding = struct {
    by_reference: bool,
    name: []const u8,
    type_text: []const u8,
};

const RustElements = struct {
    container: ?RustView,
    context: *const Context,
    pattern_count: u32,
    type_count: u32,

    fn of(context: *const Context, pattern: RustView, container: ?RustView) RustElements {
        assert(pattern.node < context.front.node_count());
        if (container) |held| assert(held.node < context.front.node_count());

        var patterns = pattern.children();
        var pattern_count: u32 = 0;

        for (0..patterns.remaining) |_| {
            const child = patterns.next() orelse break;
            if (is_rust_element(child)) pattern_count += 1;
        }

        return .{
            .container = container,
            .context = context,
            .pattern_count = pattern_count,
            .type_count = if (container) |held| rust_element_count(held) else 0,
        };
    }

    fn type_at(elements: *const RustElements, place: RustPlace) ?RustView {
        assert(place.ordinal < elements.pattern_count);

        const container = elements.container orelse return null;
        if (elements.type_count < elements.pattern_count) return null;

        const skipped = elements.type_count - elements.pattern_count;
        const ordinal = if (place.after_rest) place.ordinal + skipped else place.ordinal;

        assert(ordinal < elements.type_count);

        if (container.kind() == .type_tuple) return container.child_at(ordinal);
        return rust_types.element_type(elements.context, container, ordinal);
    }
};

const RustPatternItem = struct {
    by_reference: bool,
    pattern: RustView,
    type_of: ?RustView,
};

const RustPatternWalk = struct {
    context: *const Context,
    found_count: u32,
    items: [rust_pattern_stack_max]RustPatternItem,
    items_count: u32,
    out: *[parameter_count_max]RustBinding,

    fn push(walk: *RustPatternWalk, item: *const RustPatternItem) void {
        assert(walk.items_count <= rust_pattern_stack_max);
        assert(item.pattern.node < walk.context.front.node_count());

        if (walk.items_count == rust_pattern_stack_max) return;

        walk.items[walk.items_count] = item.*;
        walk.items_count += 1;
    }

    fn push_elements(walk: *RustPatternWalk, item: *const RustPatternItem) void {
        assert(item.pattern.kind() == .pat_tuple or item.pattern.kind() == .pat_tuple_struct);

        const context = walk.context;
        const unwrapped = rust_unpeel_ergonomics(context, item);

        const container = if (item.pattern.kind() == .pat_tuple)
            unwrapped.type_of
        else
            rust_item_matched(context, item.pattern);

        const elements: RustElements = .of(context, item.pattern, container);
        const start = walk.items_count;
        var place: RustPlace = .{ .after_rest = false, .ordinal = 0 };
        var children = item.pattern.children();

        for (0..children.remaining) |_| {
            const child = children.next() orelse break;
            if (child.kind() == .pat_rest) place.after_rest = true;
            if (!is_rust_element(child)) continue;

            walk.push(&.{
                .by_reference = unwrapped.by_reference,
                .pattern = child,
                .type_of = elements.type_at(place),
            });

            place.ordinal += 1;
        }

        assert(place.ordinal == elements.pattern_count);

        walk.reverse_from(start);
    }

    fn push_fields(walk: *RustPatternWalk, item: *const RustPatternItem) void {
        assert(item.pattern.kind() == .pat_struct);

        const context = walk.context;
        const matched = rust_item_matched(context, item.pattern);
        const start = walk.items_count;
        var fields = item.pattern.children_of(.field_pat);

        assert(start <= rust_pattern_stack_max);

        for (0..fields.remaining) |_| {
            const field = fields.next() orelse break;
            const inner = field.children().last() orelse continue;
            if (inner.kind() == .attribute) continue;

            walk.push(&.{
                .by_reference = rust_unpeel_ergonomics(context, item).by_reference,
                .pattern = inner,
                .type_of = if (matched) |held| rust_field_type(context, &.{
                    .field = field,
                    .item = held,
                }) else null,
            });
        }

        walk.reverse_from(start);
    }

    fn push_slice(walk: *RustPatternWalk, item: *const RustPatternItem) void {
        assert(item.pattern.kind() == .pat_slice);

        const unwrapped = rust_unpeel_ergonomics(walk.context, item);
        const element = if (unwrapped.type_of) |held| rust_slice_element(held) else null;
        const start = walk.items_count;
        var children = item.pattern.children();

        assert(start <= rust_pattern_stack_max);

        for (0..children.remaining) |_| {
            const child = children.next() orelse break;
            if (!is_rust_element(child)) continue;

            walk.push(&.{
                .by_reference = unwrapped.by_reference,
                .pattern = child,
                .type_of = if (binds_the_rest(child)) unwrapped.type_of else element,
            });
        }

        walk.reverse_from(start);
    }

    fn record(walk: *RustPatternWalk, item: *const RustPatternItem) void {
        assert(item.pattern.kind() == .ident or item.pattern.kind() == .pat_ident);
        assert(walk.found_count <= parameter_count_max);

        const context = walk.context;

        var ident = if (item.pattern.kind() == .ident)
            item.pattern
        else
            item.pattern.child_first_of(.ident) orelse return;

        for (0..rust_ident_depth_max) |_| {
            ident = ident.child_first_of(.ident) orelse break;
        }

        var positions = ident.positions();
        const position = positions.next() orelse return;
        const name = context.front_text(position);
        if (name.len == 0) return;
        if (rust_names_an_item(context, position)) return;
        if (walk.found_count == parameter_count_max) return;

        const inherited = item.by_reference and !item.pattern.holds(.mut_keyword);

        walk.out[walk.found_count] = .{
            .by_reference = inherited or item.pattern.holds(.ref_keyword),
            .name = name,
            .type_text = if (item.type_of) |held|
                scan.trim_ascii(rust_types.resolved(context, held).text(context.source))
            else
                "",
        };

        walk.found_count += 1;
    }

    fn reverse_from(walk: *RustPatternWalk, start: u32) void {
        assert(start <= walk.items_count);
        assert(walk.items_count <= rust_pattern_stack_max);

        std.mem.reverse(RustPatternItem, walk.items[start..walk.items_count]);
    }

    fn step(walk: *RustPatternWalk, item: *const RustPatternItem) void {
        assert(item.pattern.node < walk.context.front.node_count());

        switch (item.pattern.kind()) {
            .ident, .pat_ident => {
                walk.record(item);
                walk.step_into(rust_subpattern(item.pattern), item);
            },
            .pat_or, .pat_paren => walk.step_into(rust_first_non_attribute(item.pattern), item),
            .pat_reference => walk.step_into(rust_first_non_attribute(item.pattern), &.{
                .by_reference = false,
                .pattern = item.pattern,
                .type_of = if (item.type_of) |held|
                    rust_deref_type(rust_types.resolved(walk.context, held))
                else
                    null,
            }),
            .pat_slice => walk.push_slice(item),
            .pat_struct => walk.push_fields(item),
            .pat_tuple, .pat_tuple_struct => walk.push_elements(item),
            else => {},
        }
    }

    fn step_into(walk: *RustPatternWalk, inner: ?RustView, outer: *const RustPatternItem) void {
        const pattern = inner orelse return;

        assert(pattern.node > outer.pattern.node);

        walk.push(&.{
            .by_reference = outer.by_reference,
            .pattern = pattern,
            .type_of = outer.type_of,
        });
    }
};

const RustPlace = struct {
    after_rest: bool,
    ordinal: u32,
};

const rust_ident_depth_max: u32 = 4;
const rust_pattern_stack_max: u32 = 32;
const rust_pattern_walk_max: u32 = 64;
const rust_reference_depth_max: u32 = 8;

pub fn go_receiver_parameter(context: *const Context, function: Function) ?Parameter {
    assert(context.front.language == .go);
    assert(function.view.span().end() <= context.source.len);

    const receiver_list = function.receiver() orelse return null;
    const field = receiver_list.go.child_first_of(.field) orelse return null;
    const wrapped = field.as_field() orelse return null;
    var names = wrapped.names();
    const name_node = names.next() orelse return null;
    var positions = name_node.positions();
    const position = positions.next() orelse return null;
    const typed = wrapped.type_of();
    const type_of: ?View = if (typed) |held| .{ .go = held } else null;
    const node: View = .{ .go = field };

    return .{
        .default = null,
        .group = node.index(),
        .name = position,
        .node = node,
        .span = node.span(),
        .type_of = type_of,
        .type_span = if (type_of) |held| held.span() else null,
        .variadic = false,
    };
}

pub fn is_go_exempt_test_function(context: *const Context, node: View, function: Function) bool {
    assert(node.span().end() <= context.source.len);
    assert(function.view.span().end() <= context.source.len);

    if (context.front.language != .go) return false;
    if (!std.mem.endsWith(u8, context.path, "_test.go")) return false;
    if (function.receiver() != null) return false;

    const parent = node.parent() orelse return false;
    if (parent.category() != .file) return false;

    const token = function.name_token() orelse return false;
    const name = context.front_text(token);
    var parameters = function.parameters();
    const first = parameters.next() orelse return false;
    if (parameters.next() != null) return false;

    const typed = first.type_of orelse return false;
    const kind = go_testing.pointed_kind_of(context, typed.go) orelse return false;
    if (std.mem.eql(u8, name, "TestMain")) return kind == .main;

    const prefix = switch (kind) {
        .benchmark => "Benchmark",
        .fuzz => "Fuzz",
        .main, .shared => return false,
        .unit => "Test",
    };

    return go_test_name_matches(&.{ .name = name, .prefix = prefix });
}

pub fn is_odin_comptime_typeid(
    context: *const Context,
    parameter: Parameter,
    text: []const u8,
) bool {
    assert(parameter.span.end() <= context.source.len);
    assert(text.len <= context.source.len);

    if (context.front.language != .odin) return false;

    const rest = std.mem.cutPrefix(u8, text, "typeid") orelse return false;
    const trimmed = scan.trim_ascii(rest);

    if (trimmed.len > 0) {
        if (trimmed[0] != '/') return false;
    }

    const position = parameter.name orelse return false;
    const index = context.lexer_index_from(context.front_token(position).offset);
    if (index == 0) return false;

    const before = context.significant_before(index) orelse return false;

    return std.mem.eql(u8, context.text(context.tokens[before]), "$");
}

pub fn rust_names_an_item(context: *const Context, position: u32) bool {
    assert(context.front.language == .rust);
    assert(position < context.front.tokens().len);

    const span = context.front_token(position).span();

    return context.front.bindings().reference_bound_named(span) != null;
}

pub fn collect_rust_pattern_bindings(
    context: *const Context,
    parameter: Parameter,
    out: *[parameter_count_max]RustBinding,
) u32 {
    assert(context.front.language == .rust);
    assert(parameter.node == .rust);

    const pattern = rust_parameter_pattern(parameter) orelse return 0;
    const root = if (parameter.name == null) pattern else rust_subpattern(pattern) orelse return 0;

    var walk: RustPatternWalk = .{
        .context = context,
        .found_count = 0,
        .items = undefined,
        .items_count = 0,
        .out = out,
    };

    walk.push(&.{
        .by_reference = false,
        .pattern = root,
        .type_of = if (parameter.type_of) |held| held.rust else null,
    });

    for (0..rust_pattern_walk_max) |_| {
        if (walk.items_count == 0) break;

        walk.items_count -= 1;

        const item = walk.items[walk.items_count];

        walk.step(&item);
    }

    assert(walk.found_count <= parameter_count_max);

    return walk.found_count;
}

fn go_test_name_matches(options: *const struct { name: []const u8, prefix: []const u8 }) bool {
    assert(options.prefix.len > 0);
    assert(options.name.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, options.name, options.prefix)) return false;
    if (options.name.len == options.prefix.len) return true;
    return !std.ascii.isLower(options.name[options.prefix.len]);
}

fn rust_parameter_pattern(parameter: Parameter) ?RustView {
    assert(parameter.node == .rust);
    assert(parameter.node.index() < parameter.node.node_count());

    const node = parameter.node.rust;
    if (node.kind() != .pat_type) return node;
    return rust_first_non_attribute(node);
}

fn rust_first_non_attribute(node: RustView) ?RustView {
    assert(node.node < node.tree.count());

    var children = node.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        if (child.kind() != .attribute) return child;
    }

    return null;
}

fn rust_deref_type(held: RustView) ?RustView {
    assert(held.node < held.tree.count());

    if (held.kind() != .type_reference) return null;

    var children = held.children();
    var found: ?RustView = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind().is_type()) found = child;
    }

    return found;
}

fn rust_unpeel_ergonomics(context: *const Context, item: *const RustPatternItem) struct {
    by_reference: bool,
    type_of: ?RustView,
} {
    assert(item.pattern.node < context.front.node_count());

    var current = item.type_of orelse return .{
        .by_reference = item.by_reference,
        .type_of = null,
    };

    var by_reference = item.by_reference;

    for (0..rust_reference_depth_max) |_| {
        current = rust_types.resolved(context, current);

        if (current.kind() != .type_reference) break;

        by_reference = true;
        current = rust_deref_type(current) orelse return .{ .by_reference = true, .type_of = null };
    }

    return .{ .by_reference = by_reference, .type_of = current };
}

fn rust_element_count(container: RustView) u32 {
    assert(container.node < container.tree.count());

    return switch (container.kind()) {
        .item_struct, .variant => count: {
            const group = container.child_first_of(.fields_unnamed) orelse break :count 0;

            break :count group.children_of(.field).count();
        },
        .type_tuple => container.children().count(),
        else => 0,
    };
}

fn rust_field_type(
    context: *const Context,
    options: *const struct { field: RustView, item: RustView },
) ?RustView {
    assert(options.field.kind() == .field_pat);
    assert(options.item.node < context.front.node_count());

    const named = options.field.child_first() orelse return null;

    const ident = switch (named.kind()) {
        .ident => named,
        .index => {
            const ordinal = rust_types.ordinal_of(named.text(context.source)) orelse return null;

            return rust_types.element_type(context, options.item, ordinal);
        },
        .pat_ident => named.child_first_of(.ident) orelse return null,
        else => return null,
    };

    var positions = ident.positions();

    const position = positions.next() orelse inner: {
        const inner = ident.child_first_of(.ident) orelse return null;

        break :inner inner.token_start();
    };

    return rust_types.field_type(context, options.item, context.front_text(position));
}

fn rust_item_matched(context: *const Context, pattern: RustView) ?RustView {
    assert(pattern.kind() == .pat_struct or pattern.kind() == .pat_tuple_struct);
    assert(pattern.node < context.front.node_count());

    const path = pattern.child_first_of(.path) orelse return null;

    return rust_types.declaration_of(context, rust_types.resolved(context, path));
}

fn rust_slice_element(container: RustView) ?RustView {
    assert(container.node < container.tree.count());

    switch (container.kind()) {
        .type_array, .type_slice => {},
        else => return null,
    }

    const element = container.child_first() orelse return null;
    if (!element.kind().is_type()) return null;
    return element;
}

fn rust_subpattern(pattern: RustView) ?RustView {
    assert(pattern.node < pattern.tree.count());

    if (pattern.kind() != .pat_ident) return null;
    if (!pattern.holds(.at)) return null;

    const last = pattern.children().last() orelse return null;
    if (last.kind() == .ident) return null;
    return last;
}

fn binds_the_rest(pattern: RustView) bool {
    assert(pattern.node < pattern.tree.count());

    const inner = rust_subpattern(pattern) orelse return false;

    return inner.kind() == .pat_rest;
}

fn is_rust_element(child: RustView) bool {
    assert(child.node < child.tree.count());

    return switch (child.kind()) {
        .attribute, .pat_rest, .path, .type_path => false,
        else => true,
    };
}

fn expect_mentions(language: Language, source: []const u8, parts: []const []const u8) !void {
    assert(source.len > 0);
    assert(parts.len > 0);

    var findings = try testing.analyze(assert_parameters, language, source);
    defer findings.deinit();

    if (findings.count() != parts.len) findings.print();

    try std.testing.expectEqual(parts.len, findings.count());

    for (parts, 0..) |part, index| {
        const message = findings.message(@intCast(index));

        try std.testing.expect(std.mem.find(u8, message, part) != null);
    }
}

test "go method receiver is checked like any other parameter" {
    const source = "package main\n\n" ++
        "type S struct { n int }\n\n" ++
        "func (s *S) total(value int) int {\n\treturn s.n + value\n}\n\n" ++
        "func (s S) get() int {\n\treturn s.n\n}\n\n" ++
        "func (s *S) checked(value int) int {\n\tif s == nil {\n\t\tpanic(\"nil\")\n\t}\n" ++
        "\tif value < 0 {\n\t\tpanic(\"neg\")\n\t}\n\treturn s.n + value\n}\n\n" ++
        "func (_ *S) discarded() int {\n\treturn 1\n}\n\n" ++
        "func (*S) unnamed() int {\n\treturn 1\n}\n";

    try expect_mentions(.go, source, &.{
        "assert s, value at entry",
        "assert s at entry",
    });
}

test "go test functions in _test.go files exempt their testing runner parameter" {
    const source = "package main\n\nimport \"testing\"\n\n" ++
        "func TestAdd(t *testing.T) {\n\t_ = t\n}\n\n" ++
        "func BenchmarkAdd(b *testing.B) {\n\t_ = b\n}\n\n" ++
        "func FuzzAdd(f *testing.F) {\n\t_ = f\n}\n\n" ++
        "func TestMain(m *testing.M) {\n\t_ = m\n}\n\n" ++
        "func helper(t *testing.T) {\n\t_ = t\n}\n\n" ++
        "func TestExtra(t *testing.T, extra int) {\n\t_ = extra\n}\n";

    var in_test = try testing.analyze_at(assert_parameters, .go, &.{
        .path = "add_test.go",
        .source = source,
    });

    defer in_test.deinit();

    if (in_test.count() != 2) in_test.print();

    try std.testing.expectEqual(@as(u32, 2), in_test.count());
    try std.testing.expect(std.mem.find(u8, in_test.message(0), "assert t at entry") != null);
    try std.testing.expect(
        std.mem.find(u8, in_test.message(1), "assert t, extra at entry") != null,
    );

    var in_non_test = try testing.analyze_at(assert_parameters, .go, &.{
        .path = "add.go",
        .source = source,
    });

    defer in_non_test.deinit();

    try std.testing.expectEqual(@as(u32, 6), in_non_test.count());
}

test "panic guards satisfy TS022 in go, odin, rust, and zig" {
    const go_source = "package main\n\n" ++
        "func ok(value int) int {\n\tif value < 0 {\n\t\tpanic(\"negative\")\n\t}\n" ++
        "\treturn value + 1\n}\n\n" ++
        "func msg_only(a int, b int) int {\n\tif a < 0 {\n\t\tpanic(b)\n\t}\n" ++
        "\treturn a + b\n}\n\n" ++
        "func returns_only(value int) int {\n\tif value < 0 {\n\t\treturn 0\n\t}\n" ++
        "\treturn value + 1\n}\n";

    const odin_source = "package main\n\n" ++
        "ok :: proc(value: int) -> int {\n\tif value < 0 {\n\t\tpanic(\"neg\")\n\t}\n" ++
        "\treturn value + 1\n}\n\n" ++
        "ok_do :: proc(value: int) -> int {\n\tif value < 0 do panic(\"neg\")\n" ++
        "\treturn value + 1\n}\n";

    const rust_source = "pub fn ok(value: u32) -> u32 {\n" ++
        "    if value == 0 {\n        panic!(\"zero\");\n    }\n    value + 1\n}\n";

    const zig_source = "pub fn ok(value: u32) u32 {\n" ++
        "    if (value == 0) @panic(\"zero\");\n    return value + 1;\n}\n";

    try expect_mentions(.go, go_source, &.{
        "assert b at entry",
        "assert value at entry",
    });
    try testing.expect_quiet(assert_parameters, .odin, odin_source);
    try testing.expect_quiet(assert_parameters, .rust, rust_source);
    try testing.expect_quiet(assert_parameters, .zig, zig_source);
}

test "rust bound closures and pattern parameters are checked by TS022" {
    const closures = "pub fn host() -> u32 {\n" ++
        "    let f = |n: u32| n * 2;\n" ++
        "    let g = |n: u32| -> u32 { n * 2 };\n" ++
        "    let h = move |n: u32| n - 1;\n" ++
        "    let p = (|n: u32| n * 2);\n" ++
        "    let checked = |n: u32| { assert!(n > 0); n * 2 };\n" ++
        "    f(1) + g(1) + h(1) + p(1) + checked(1)\n" ++
        "}\n";

    const patterns = "struct P { x: u32, y: u32 }\n\n" ++
        "pub fn b01((a, b): (u32, u32)) -> u32 { a + b }\n" ++
        "pub fn b02(P { x, y }: P) -> u32 { x + y }\n" ++
        "pub fn b03([first, second]: [u32; 2]) -> u32 { first + second }\n" ++
        "pub fn b04(&value: &u32) -> u32 { value + 1 }\n" ++
        "pub fn b05((a, flag): (u32, bool)) -> u32 {\n" ++
        "    assert!(a > 0); if flag { a } else { 0 }\n}\n" ++
        "pub fn b06(&flag: &bool) -> u32 { if flag { 1 } else { 0 } }\n" ++
        "pub fn b07(P { x: a, y: b }: P) -> u32 { assert!(a > 0); a + b }\n";

    try expect_mentions(.rust, closures, &.{
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
    });

    try expect_mentions(.rust, patterns, &.{
        "assert a, b at entry",
        "assert x, y at entry",
        "assert first, second at entry",
        "assert value at entry",
        "assert b at entry",
    });
}

test "TIGER-1758 the names bound after an at sign are listed with the name before it" {
    const reported = "struct P { x: u32, flag: bool }\n\n" ++
        "fn e01(whole @ (a, b): (u32, u32)) -> u32 { whole.0 + a + b }\n" ++
        "fn e02(whole @ [first, .., last]: [u32; 4]) -> u32 { whole[0] + first + last }\n" ++
        "fn e03(whole @ P { x, flag }: P) -> u32 { if flag { whole.x } else { x } }\n" ++
        "fn e04((whole @ (a, b), c): ((u32, u32), u32)) -> u32 { whole.0 + a + b + c }\n" ++
        "fn e05(outer @ (inner @ (flag, b), _): ((bool, u32), u32)) -> u32 { b }\n" ++
        "fn e06(mut whole @ (a, ref b): (u32, u32)) -> u32 { whole.0 += a; *b }\n" ++
        "fn e07(whole @ &(a, b): &(u32, u32)) -> u32 { whole.0 + a + b }\n" ++
        "fn e08(whole @ (Ok(n) | Err(n)): Result<u32, u32>) -> u32 { n + 1 }\n" ++
        "fn e09(whole @ (a, b): (u32, u32)) -> u32 { assert!(a > 0); whole.0 + a + b }\n" ++
        "fn e10() -> u32 { let f = |whole @ (a, b): (u32, u32)| whole.0 + a + b; f((1, 2)) }\n";

    const quiet = "fn f01(whole @ (a, b): (u32, u32)) -> u32 {\n" ++
        "    assert!(whole.0 > 0);\n    assert!(a > 0);\n    assert!(b > 0);\n    a + b\n}\n" ++
        "fn f02(whole @ (a, b): &(u32, u32)) -> u32 { whole.0 + a + b }\n" ++
        "fn f03(ref whole @ (ref a, ref b): (u32, u32)) -> u32 {\n" ++
        "    assert!(whole.0 > 0);\n    a + b\n}\n";

    try expect_mentions(.rust, reported, &.{
        "assert whole, a, b at entry",
        "assert whole, first, last at entry",
        "assert whole, x at entry",
        "assert whole, a, b, c at entry",
        "assert outer, inner, b at entry",
        "assert whole, a at entry",
        "assert a, b at entry",
        "assert whole, n at entry",
        "assert whole, b at entry",
        "assert whole, a, b at entry",
    });
    try testing.expect_quiet(assert_parameters, .rust, quiet);
}

test "TIGER-1758 each name a rust pattern binds is judged by its own type" {
    const source = "type Flag = bool;\ntype Pair = (u32, Flag);\ntype Name = &'static str;\n" ++
        "enum Kind { Small, Large }\nstruct Unit;\nstruct Wrap(bool, u32);\n" ++
        "struct P { flag: bool, kind: Kind, n: u32 }\nstruct Held<T> { value: T }\n\n" ++
        "impl P {\n    fn g01(Self { flag, kind, n }: Self) -> u32 { n + 1 }\n}\n" ++
        "fn g02((n, flag): Pair) -> u32 { n + 1 }\n" ++
        "fn g03(P { flag, kind: held, n }: P) -> u32 { n + 1 }\n" ++
        "fn g04(Wrap(.., n): Wrap) -> u32 { n + 1 }\n" ++
        "fn g05(Wrap { 0: flag, 1: n }: Wrap) -> u32 { n + 1 }\n" ++
        "fn g06([flag, rest @ ..]: [bool; 4]) -> bool { flag && rest[0] }\n" ++
        "fn g07((name, unit, n): (Name, Kind, u32)) -> u32 { n + 1 }\n" ++
        "fn g08((Unit, n): (Unit, u32)) -> u32 { n + 1 }\n" ++
        "fn g09((&a, b): &(&u32, u32)) -> u32 { a + b }\n" ++
        "fn g10(Held { value }: Held<u32>) -> u32 { value + 1 }\n";

    const quiet = "type Flag = bool;\ntype Name = &'static str;\nstruct Unit;\n" ++
        "struct Wrap(bool, u32);\n\n" ++
        "fn h01(flag: Flag) -> u32 { if flag { 1 } else { 0 } }\n" ++
        "fn h02(name: Name) -> usize { name.len() }\n" ++
        "fn h03(Unit: Unit) -> u32 { 1 }\n" ++
        "fn h04(Wrap(flag, ..): Wrap) -> bool { flag }\n";

    try expect_mentions(.rust, source, &.{
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
        "assert rest at entry",
        "assert n at entry",
        "assert n at entry",
        "assert a at entry",
        "assert value at entry",
    });
    try testing.expect_quiet(assert_parameters, .rust, quiet);
}

test "TIGER-1758 a rust unit struct spelled as a path keeps its place in a tuple pattern" {
    const reported = "mod m {\n    pub struct Unit;\n    pub enum Mode { Fast }\n}\n\n" ++
        "struct Leading(m::Unit, u32);\n\n" ++
        "fn i01((m::Unit, n): (m::Unit, u32)) -> u32 { n + 1 }\n" ++
        "fn i02((n, m::Unit): (u32, m::Unit)) -> u32 { n + 1 }\n" ++
        "fn i03((m::Unit, flag, n): (m::Unit, bool, u32)) -> u32 { if flag { n } else { 0 } }\n" ++
        "fn i04((m::Unit, .., n): (m::Unit, bool, u32)) -> u32 { n + 1 }\n" ++
        "fn i05(Leading(m::Unit, n): Leading) -> u32 { n + 1 }\n";

    const quiet = "mod m {\n    pub struct Unit;\n    pub enum Mode { Fast }\n}\n\n" ++
        "struct Trailing(bool, m::Unit);\n\n" ++
        "fn j01((m::Unit, flag): (m::Unit, bool)) -> bool { !flag }\n" ++
        "fn j02((flag, m::Unit): (bool, m::Unit)) -> bool { !flag }\n" ++
        "fn j03((.., m::Unit, flag): (u32, m::Unit, bool)) -> bool { !flag }\n" ++
        "fn j04((m::Mode::Fast, flag): (m::Mode, bool)) -> bool { !flag }\n" ++
        "fn j05(Trailing(flag, m::Unit): Trailing) -> bool { !flag }\n";

    try expect_mentions(.rust, reported, &.{
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
    });
    try testing.expect_quiet(assert_parameters, .rust, quiet);
}

test "TIGER-1758 a rust type named by a path of several segments gives its fields their types" {
    const reported = "mod m {\n    pub type Flag = bool;\n" ++
        "    pub struct Pair(pub u32, pub bool);\n}\n\n" ++
        "enum One { Only(bool, u32) }\nenum Two { Only { flag: bool, n: u32 } }\n\n" ++
        "impl One {\n" ++
        "    fn k01(Self::Only(flag, n): Self) -> u32 { if flag { n } else { 0 } }\n}\n" ++
        "fn k02(m::Pair(n, flag): m::Pair) -> u32 { if flag { n } else { 0 } }\n" ++
        "fn k03((flag, n): (m::Flag, u32)) -> u32 { if flag { n } else { 0 } }\n" ++
        "fn k04(One::Only(flag, n): One) -> u32 { if flag { n } else { 0 } }\n" ++
        "fn k05(Two::Only { flag, n }: Two) -> u32 { if flag { n } else { 0 } }\n";

    const quiet = "mod m {\n    pub type Flag = bool;\n\n" ++
        "    pub fn l01(super::Outer(flag): super::Outer) -> bool { !flag }\n}\n\n" ++
        "type Flag = bool;\nstruct Outer(bool);\n\n" ++
        "fn l02(self::Outer(flag): self::Outer) -> bool { !flag }\n" ++
        "fn l03(crate::Outer(flag): crate::Outer) -> bool { !flag }\n" ++
        "fn l04(flag: self::Flag) -> bool { !flag }\n" ++
        "fn l05(flag: m::Flag) -> bool { !flag }\n";

    try expect_mentions(.rust, reported, &.{
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
        "assert n at entry",
    });
    try testing.expect_quiet(assert_parameters, .rust, quiet);
}

test "odin compile-time typeid parameters and do assertion branches work in TS022" {
    const source = "package main\n\n" ++
        "c01 :: proc($T: typeid) -> int {\n\treturn size_of(T)\n}\n\n" ++
        "c03 :: proc($T: typeid, n: int) -> []T {\n\tassert(n > 0)\n\treturn make([]T, n)\n}\n\n" ++
        "d01 :: proc($T: typeid/[]$E, n: int) -> T {\n\treturn make(T, n)\n}\n\n" ++
        "runtime_tid :: proc(t: typeid) -> int {\n\treturn size_of(t)\n}\n\n" ++
        "do_branch :: proc(value: int, limit: int) -> int {\n" ++
        "\tif value <= limit do assert(value > 0)\n\treturn value\n}\n\n" ++
        "when_do :: proc(value: int) -> int {\n" ++
        "\twhen ODIN_DEBUG do assert(value > 0)\n\treturn value\n}\n";

    try expect_mentions(.odin, source, &.{
        "assert n at entry",
        "assert t at entry",
    });
}

test "zig force unwrap after a null check accepts total uses and refuses overflow" {
    const quiet = "const Sample = struct { one_way_delay: i64 };\n\n" ++
        "pub fn first(a: ?u32) u32 {\n" ++
        "    if (a == null) return 0;\n    return a.?;\n}\n\n" ++
        "pub fn third(a: ?u32) u32 {\n" ++
        "    if (a != null) return a.?;\n    return 0;\n}\n\n" ++
        "pub fn else_arm(a: ?u32) u32 {\n" ++
        "    if (a == null) return 0 else return a.?;\n}\n\n" ++
        "pub fn minimum_one_way_delay(a: ?Sample, b: ?Sample) ?Sample {\n" ++
        "    if (a == null) return b;\n" ++
        "    if (b == null) return a;\n" ++
        "    return if (a.?.one_way_delay < b.?.one_way_delay) a else b;\n}\n";

    const refused = "pub fn overflows(a: ?u32) u32 {\n" ++
        "    if (a == null) return 0;\n    return a.? + 1;\n}\n\n" ++
        "pub fn unguarded(a: ?u32) u32 {\n" ++
        "    return a.?;\n}\n";

    try testing.expect_quiet(assert_parameters, .zig, quiet);
    try expect_mentions(.zig, refused, &.{
        "assert a at entry",
        "assert a at entry",
    });
}

test "TIGER-1652 odin testing context argument does not count as asserted" {
    const source = "package p\n\nimport \"core:testing\"\n\n" ++
        "with_value :: proc(t: ^testing.T, count: int) {\n" ++
        "\ttesting.expect_value(t, count, 2)\n}\n\n" ++
        "with_expect :: proc(t: ^testing.T, count: int) {\n" ++
        "\ttesting.expect(t, count > 0)\n}\n\n" ++
        "with_expectf :: proc(t: ^testing.T, count: int) {\n" ++
        "\ttesting.expectf(t, count > 0, \"count %d\", count)\n}\n\n" ++
        "with_expectf_msg :: proc(t: ^testing.T, flag: bool, count: int) {\n" ++
        "\ttesting.expectf(t, flag, \"count %d\", count)\n}\n\n" ++
        "checked :: proc(t: ^testing.T, count: int) {\n" ++
        "\tassert(t != nil)\n\ttesting.expect_value(t, count, 2)\n}\n";

    try expect_mentions(.odin, source, &.{
        "assert t at entry",
        "assert t at entry",
        "assert t at entry",
        "assert t, count at entry",
    });
}
