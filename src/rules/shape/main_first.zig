const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const python_origins = @import("../python_origins.zig");
const testing = @import("../testing.zig");
const value_targets = @import("../value_targets.zig");
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const HandOvers = @import("../hand_overs.zig");
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const View = scylla.View;

const Entry = struct {
    named: u32,
    offset: u32,
};

const Scan = struct {
    earliest_other: ?u32,
    entry: ?Entry,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"_Order_ matters for readability (even if it doesn't affect semantics). " ++
                "On the first read, a file is read top-down, so put important things near the " ++
                "top. The `main` function goes first.\"",
        },
    },
    .code = "TS048",
    .default_on = false,
    .description = "The entry point comes first in the file, so a reader meets the top of the " ++
        "call graph before its parts.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "main-first",
    .severity = .information,
    .summary = "Put `main` first",
    .url = "",
};

const entry_name = "main";
const entry_symbol = "\"main\"";
const export_word = "export";
const link_name_word = "link_name";
const odin_attribute_mark = "@";
const parenthesized_depth_max: u32 = 16;
const rust_attribute_mark = "#";

pub fn run(context: *const Context, sink: *Sink) void {
    var functions = context.views(.function);
    var lambdas = context.views(.lambda);
    var state: Scan = .{ .earliest_other = null, .entry = null };

    assert(functions.remaining <= context.front.node_count());
    assert(lambdas.remaining <= context.front.node_count());

    for (0..functions.remaining) |_| {
        const node = functions.next() orelse break;

        consider(context, node, &state);
    }

    for (0..lambdas.remaining) |_| {
        const node = lambdas.next() orelse break;

        consider(context, node, &state);
    }

    const found = state.entry orelse return;
    const other = state.earliest_other orelse return;
    if (other > found.offset) return;

    assert(other < found.offset);

    sink.report(
        context.front_token(found.named).span(),
        "the entry point comes after another function; put main first",
    );
}

fn consider(context: *const Context, node: View, state: *Scan) void {
    assert(node.index() < context.front.node_count());

    if (is_nested(node)) return;
    if (!has_body(node)) return;

    const named = bound_name_of(context, node) orelse {
        if (is_default_export_function(node)) {
            const offset = node.span().offset;

            assert(offset < context.source.len);

            state.earliest_other = @min(state.earliest_other orelse offset, offset);
        }

        return;
    };

    const offset = context.front_token(named).offset;

    assert(offset < context.source.len);

    if (!names_the_entry_point(context, node, named)) {
        state.earliest_other = @min(state.earliest_other orelse offset, offset);

        return;
    }

    if (state.entry) |held| {
        if (offset >= held.offset) return;
    }

    state.entry = .{ .named = named, .offset = offset };
}

fn has_body(node: View) bool {
    assert(node.index() < node.node_count());

    if (node.category() == .lambda) return true;

    if (node == .javascript) {
        return switch (node.javascript.kind()) {
            .function_declaration,
            .function_expression,
            .generator_function,
            .generator_function_declaration,
            .method_definition,
            => node.javascript.child_first_of(.statement_block) != null,
            else => false,
        };
    }

    const function = node.as_function() orelse return false;

    assert(function.view.index() == node.index());

    return function.body() != null;
}

fn is_default_export_function(node: View) bool {
    assert(node.index() < node.node_count());

    if (node != .javascript) return false;

    switch (node.javascript.kind()) {
        .function_declaration,
        .function_expression,
        .generator_function,
        .generator_function_declaration,
        => {},
        else => return false,
    }

    const unwrapped = unwrap_parenthesized(node);
    const parent = unwrapped.parent() orelse return false;

    assert(parent.index() < unwrapped.index());

    return parent.javascript.kind() == .export_statement;
}

fn names_the_entry_point(context: *const Context, node: View, named: u32) bool {
    assert(node.index() > 0);
    assert(named < context.front.tokens().len);

    if (!std.mem.eql(u8, context.front_text(named), entry_name)) return false;

    switch (context.front.language) {
        .css, .javascript, .markup, .typescript, .zig => return true,
        .python => return !registered_without_a_call(context, node),
        .go, .odin, .rust => {},
    }

    const function = node.as_function() orelse return true;
    if (function.parameters().count() == 0) return true;
    return carries_an_attribute(context, node);
}

fn registered_without_a_call(context: *const Context, node: View) bool {
    assert(context.front.language == .python);
    assert(node.index() < context.front.node_count());

    if (node.category() != .function) return false;
    if (!decorated_for_registration(context, node)) return false;
    return !HandOvers.called_directly(context, node);
}

fn decorated_for_registration(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);
    assert(function.category() == .function);

    var decorators = function.attributes_before();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        if (wraps_with_click(context, decorator)) continue;
        if (HandOvers.decorator_hands_over(context, decorator)) return true;
    }

    return false;
}

fn wraps_with_click(context: *const Context, decorator: View) bool {
    assert(context.front.language == .python);
    assert(decorator.category() == .attribute);

    const applied = decorator.child_first() orelse return false;
    const called = if (applied.python.as_call()) |call| call.callee() else applied.python;
    const origins = python_origins.origins_of(context, called orelse return false);

    for (origins.slice()) |*origin| {
        const module, const name = std.mem.cutScalar(u8, origin.path.text(), '.') orelse continue;
        if (!std.mem.eql(u8, module, "click")) continue;
        if (std.mem.findScalar(u8, name, '.') == null) return true;
    }

    return false;
}

fn bound_name_of(context: *const Context, view: View) ?u32 {
    assert(view.index() < view.node_count());

    if (!is_bound_value_function(view)) {
        const function = view.as_function() orelse return null;

        return function.name_token();
    }

    const unwrapped = unwrap_parenthesized(view);
    const parent = unwrapped.parent() orelse return null;
    const offset = unwrapped.span().offset;

    assert(unwrapped.index() <= view.index());
    assert(parent.index() < unwrapped.index());

    if (value_targets.holds_a_list(parent)) {
        return value_targets.variable_of(context, &.{ .parent = parent, .value = unwrapped });
    }

    return switch (parent.category()) {
        .declaration => declared_name_of(parent, offset),
        .assignment => if (updates_in_place(parent)) null else name_before(parent, offset),
        .expression => keyed_name_of(.{ .parent = parent, .view = unwrapped }),
        else => null,
    };
}

fn is_bound_value_function(view: View) bool {
    assert(view.index() < view.node_count());

    if (view.category() == .lambda) return true;
    if (view != .javascript) return false;

    switch (view.javascript.kind()) {
        .function_expression, .generator_function => {},
        else => return false,
    }

    assert(view.category() == .function);

    return !is_default_export_function(view);
}

fn unwrap_parenthesized(view: View) View {
    assert(view.index() < view.node_count());

    var current = view;

    for (0..parenthesized_depth_max) |_| {
        const parent = current.parent() orelse break;
        if (!is_parenthesized(parent)) break;

        current = parent;
    }

    assert(current.index() <= view.index());

    return current;
}

fn is_parenthesized(view: View) bool {
    assert(view.index() < view.node_count());

    const grouped = switch (view) {
        .go => |held| held.kind() == .paren_expr,
        .javascript => |held| switch (held.kind()) {
            .as_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            .type_assertion,
            => true,
            else => false,
        },
        .odin => |held| held.kind() == .parenthesized_expression,
        .python => |held| held.kind() == .parenthesized,
        .rust => |held| held.kind() == .expr_paren or held.kind() == .expr_group,
        .zig => |held| held.kind() == .grouped_expression,
    };

    if (grouped) assert(view.category() == .expression);

    return grouped;
}

fn declared_name_of(parent: View, offset: u32) ?u32 {
    assert(offset <= parent.span().end());
    assert(parent.category() == .declaration);

    if (parent.as_declaration()) |declaration| {
        var names = declaration.names();
        if (names.next()) |position| return position;
    }

    return name_before(parent, offset);
}

fn keyed_name_of(options: struct { parent: View, view: View }) ?u32 {
    assert(options.parent.category() == .expression);
    assert(options.parent.index() < options.view.index());

    if (options.parent == .python) return null;

    var children = options.parent.children();
    const key = children.next() orelse return null;
    const value = children.next() orelse return null;

    assert(key.index() < value.index());

    if (key.category() != .name) return null;
    if (!std.meta.eql(value.span(), options.view.span())) return null;
    if (!is_keyed(&.{ .key = key, .value = value })) return null;

    var positions = key.positions();

    return positions.next();
}

fn updates_in_place(assignment: View) bool {
    assert(assignment.category() == .assignment);
    assert(assignment.index() < assignment.node_count());

    return switch (assignment) {
        .python => |held| held.kind() == .aug_assign,
        else => false,
    };
}

fn is_keyed(options: *const struct { key: View, value: View }) bool {
    assert(options.key.category() == .name);
    assert(options.key.token_end() <= options.value.token_start());

    for (options.key.token_end()..options.value.token_start()) |position| {
        const token = options.key.token_at(@intCast(position));
        if (token.is_punctuation(.assign)) return true;
        if (token.is_punctuation(.colon)) return true;
    }

    return false;
}

fn name_before(parent: View, offset: u32) ?u32 {
    assert(parent.index() < parent.node_count());

    var names = parent.children_of(.name);

    for (0..names.remaining) |_| {
        const name = names.next() orelse return null;

        assert(name.category() == .name);
        assert(name.index() > parent.index());

        if (name.span().end() > offset) continue;

        var positions = name.positions();

        return positions.next();
    }

    return null;
}

fn carries_an_attribute(context: *const Context, node: View) bool {
    assert(node.index() > 0);

    const close = context.significant_before(Frame.header_of(context, node)) orelse return false;
    const token = context.tokens[close];

    switch (context.front.language) {
        .css, .go, .javascript, .markup, .python, .typescript, .zig => return false,
        .odin => if (!token.is_punctuation(.paren_close)) return false,
        .rust => if (!token.is_punctuation(.bracket_close)) return false,
    }

    const open = context.pairs.partner_of(close) orelse return false;

    assert(open < close);

    const mark = context.significant_before(open) orelse return false;
    const mark_text = context.text(context.tokens[mark]);

    if (context.front.language == .rust) return std.mem.eql(u8, mark_text, rust_attribute_mark);
    if (!std.mem.eql(u8, mark_text, odin_attribute_mark)) return false;
    return exports_the_entry_point(context, .{ .open = open, .close = close });
}

fn exports_the_entry_point(
    context: *const Context,
    options: struct { open: u32, close: u32 },
) bool {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const tokens = context.tokens;

    for (options.open + 1..options.close) |index| {
        const text = context.text(tokens[index]);
        if (std.mem.eql(u8, text, export_word)) return true;
        if (!std.mem.eql(u8, text, link_name_word)) continue;
        if (index + 2 >= options.close) continue;
        if (!tokens[index + 1].is_punctuation(.assign)) continue;
        if (std.mem.eql(u8, context.text(tokens[index + 2]), entry_symbol)) return true;
    }

    return false;
}

fn is_nested(node: View) bool {
    assert(node.index() > 0);

    if (node == .javascript) return is_nested_script(node);

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return false;

        assert(parent.index() < node.index());

        switch (parent.category()) {
            .function, .lambda, .@"struct" => return true,
            .block => if (opens_a_scope(parent)) return true,
            else => {},
        }
    }

    return false;
}

fn is_nested_script(node: View) bool {
    assert(node == .javascript);
    assert(node.index() > 0);

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return false;

        assert(parent.index() < node.index());

        switch (parent.javascript.kind()) {
            .as_expression,
            .assignment_expression,
            .else_clause,
            .export_statement,
            .expression_statement,
            .if_statement,
            .lexical_declaration,
            .non_null_expression,
            .parenthesized_expression,
            .program,
            .satisfies_expression,
            .switch_body,
            .switch_case,
            .switch_default,
            .switch_statement,
            .type_assertion,
            .variable_declaration,
            .variable_declarator,
            => {},
            .statement_block => {
                const owner = parent.parent() orelse return true;

                switch (owner.javascript.kind()) {
                    .else_clause, .if_statement, .switch_case, .switch_default => {},
                    else => return true,
                }
            },
            else => return true,
        }
    }

    return false;
}

fn opens_a_scope(block: View) bool {
    assert(block.category() == .block);

    const owner = block.parent() orelse return false;

    assert(owner.index() < block.index());

    return switch (owner.category()) {
        .branch, .except, .loop, .match, .@"try" => false,
        else => true,
    };
}

test "main after another function is reported" {
    const source = "fn helper() {\n}\n\nfn main() {\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a main that takes arguments starts no program" {
    const helpers = [_]struct { scylla.Language, []const u8 }{
        .{ .go, "package p\n\nfunc helper() {}\n\nfunc main(count int) {}\n" },
        .{ .odin, "package p\n\nhelper :: proc() {}\n\nmain :: proc(count: int) {}\n" },
        .{ .rust, "fn helper() {}\n\npub(crate) fn main(item: TokenStream) -> TokenStream {}\n" },
    };

    const entries = [_]struct { scylla.Language, []const u8 }{
        .{ .python, "def helper():\n    pass\n\ndef main(argv):\n    pass\n" },
        .{ .rust, "fn helper() {}\n\n#[embassy::main]\nasync fn main(held: Spawner) {}\n" },
        .{ .zig, "fn helper() void {}\n\npub fn main(init: std.process.Init) !void {}\n" },
    };

    for (helpers) |held| {
        try testing.expect_quiet(@This(), held[0], held[1]);
    }

    for (entries) |held| {
        var findings = try testing.analyze(@This(), held[0], held[1]);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), findings.count());
    }
}

test "a main with arguments that an attribute exports starts the program" {
    const linked = "package p\n\nhelper :: proc() {}\n\n" ++
        "@(link_name=\"main\", linkage=\"strong\", require)\n" ++
        "main :: proc \"c\" (argc: i32, argv: [^]cstring) -> i32 {\n    return 0\n}\n";

    const exported = "package p\n\nhelper :: proc() {}\n\n" ++
        "@(export)\nmain :: proc \"c\" (argc: i32) -> i32 {\n    return argc\n}\n";

    const renamed = "package p\n\nhelper :: proc() {}\n\n" ++
        "@(link_name=\"start\")\nmain :: proc \"c\" (argc: i32) -> i32 {\n    return argc\n}\n";

    const private = "package p\n\nhelper :: proc() {}\n\n" ++
        "@(private)\nmain :: proc(count: int) {}\n";

    try testing.expect_anchors(@This(), .odin, linked, &.{.{ 6, 1 }});
    try testing.expect_anchors(@This(), .odin, exported, &.{.{ 6, 1 }});
    try testing.expect_quiet(@This(), .odin, renamed);
    try testing.expect_quiet(@This(), .odin, private);
}

test "main first is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn main() {\n}\n\nfn helper() {\n}\n");
}

test "main bound as an arrow function is the entry point" {
    const source = "function helper() {\n}\n\nconst main = () => {\n    helper();\n};\n";
    var findings = try testing.analyze(@This(), .javascript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "main bound as an arrow function first is quiet" {
    const source = "const main = () => {\n    helper();\n};\n\nfunction helper() {\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "TIGER-1345 a main that a go list binds behind another value is the entry point" {
    const single = "package p\n\nvar helper = func() {}\nvar main = func() {}\n";
    const listed = "package p\n\nvar count, helper, main = 1, func() {}, func() {}\n";

    try testing.expect_anchors(@This(), .go, single, &.{.{ 4, 5 }});
    try testing.expect_anchors(@This(), .go, listed, &.{.{ 3, 20 }});
}

test "a function inside a module is not top level" {
    const sources = [_]struct { scylla.Language, []const u8 }{
        .{ .rust, "mod w {\n    pub fn helper() {\n    }\n}\n\nfn main() {\n}\n" },
        .{ .rust, "mod a {\n    mod b {\n        fn helper() {}\n    }\n}\n\nfn main() {}\n" },
        .{ .typescript, "namespace N {\n    function helper() {}\n}\n\nfunction main() {}\n" },
    };

    for (sources) |held| {
        try testing.expect_quiet(@This(), held[0], held[1]);
    }
}

test "a function a top level branch declares is still top level" {
    const sources = [_]struct { scylla.Language, []const u8 }{
        .{ .python, "if X:\n    def helper():\n        pass\n\ndef main():\n    pass\n" },
        .{
            .odin,
            "package p\n\nwhen ODIN_OS == .Windows {\n    helper :: proc() {}\n}\n\n" ++
                "main :: proc() {}\n",
        },
    };

    for (sources) |held| {
        var findings = try testing.analyze(@This(), held[0], held[1]);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), findings.count());
    }
}

test "a top level function below a module still precedes main" {
    const source = "mod w {\n    pub fn helper() {\n    }\n}\n\nfn other() {\n}\n\n" ++
        "fn main() {\n}\n";

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a python route handler named main without a direct call is quiet" {
    const handler = "@app.get(\"/items\")\ndef items():\n    return []\n\n" ++
        "@app.get(\"/\")\nasync def main():\n    return {}\n";

    const called = "def helper():\n    return 1\n\n@app.command()\ndef main():\n    return 1\n\n" ++
        "if __name__ == \"__main__\":\n    main()\n";

    const wrapped = "def helper():\n    return 1\n\n@functools.cache\ndef main():\n" ++
        "    return helper()\n";

    try testing.expect_quiet(@This(), .python, handler);
    try testing.expect_anchors(@This(), .python, called, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, wrapped, &.{.{ 5, 5 }});
}

test "TIGER-484 a click command named main is the entry point" {
    const helper = "\n\ndef helper():\n    return 1\n\n\n";
    const main = "def main():\n    helper()\n";
    const bare = "import click" ++ helper ++ "@click.command\n" ++ main;
    const called = "import click" ++ helper ++
        "@click.command()\n@click.option(\"--all\")\n" ++ main;

    const group = "from click import group as held" ++ helper ++ "@held()\n" ++ main;

    const registered = "import click\n\n\n@click.group()\ndef cli():\n    pass" ++ helper ++
        "@cli.command()\n" ++ main;

    const typer = "import typer\n\napp = typer.Typer()" ++ helper ++ "@app.command()\n" ++ main;

    try testing.expect_anchors(@This(), .python, bare, &.{.{ 8, 5 }});
    try testing.expect_anchors(@This(), .python, called, &.{.{ 9, 5 }});
    try testing.expect_anchors(@This(), .python, group, &.{.{ 8, 5 }});
    try testing.expect_quiet(@This(), .python, registered);
    try testing.expect_quiet(@This(), .python, typer);
}

test "a zig extern prototype above main is quiet while functions with bodies report" {
    const prototypes = "extern \"kernel32\" fn Sleep(milliseconds: u32) " ++
        "callconv(.winapi) void;\n" ++
        "pub extern \"c\" fn abort() noreturn;\n\npub fn main() void {}\n";

    const exported = "export fn step() void {}\n\npub fn main() void {}\n";
    const inlined = "inline fn step() void {}\n\npub fn main() void {}\n";
    const plain = "fn step() void {}\n\npub fn main() void {}\n";

    try testing.expect_quiet(@This(), .zig, prototypes);
    try testing.expect_anchors(@This(), .zig, exported, &.{.{ 3, 8 }});
    try testing.expect_anchors(@This(), .zig, inlined, &.{.{ 3, 8 }});
    try testing.expect_anchors(@This(), .zig, plain, &.{.{ 3, 8 }});
}

test "a python dictionary lambda above main is quiet while a parenthesised binding reports" {
    const dictionary_entry = "table = {key: lambda a: a}\n\ndef main():\n    pass\n";
    const grouped = "helper = (lambda a: a)\n\ndef main():\n    pass\n";

    try testing.expect_quiet(@This(), .python, dictionary_entry);
    try testing.expect_anchors(@This(), .python, grouped, &.{.{ 3, 5 }});
}

test "a typescript bodiless declaration or overload signature does not count as a function" {
    const bodiless_above = "declare function acquire(): void;\n\n" ++
        "function main() {\n    acquire();\n}\n";

    const bodiless_main = "function helper() {\n    return 1;\n}\n\n" ++
        "declare function main(): void;\n\nexport { helper };\n";

    const overload_main = "function helper() {\n    return 1;\n}\n\n" ++
        "function main(): void;\nfunction main(argv?: string[]) {\n    helper();\n}\n\n" ++
        "export { main };\n";

    try testing.expect_quiet(@This(), .typescript, bodiless_above);
    try testing.expect_quiet(@This(), .typescript, bodiless_main);
    try testing.expect_anchors(@This(), .typescript, overload_main, &.{.{ 6, 10 }});
}

test "a javascript bound function expression or default export counts under its bound name" {
    const fnexpr_main = "const helper = () => 1;\nconst main = function () {\n" ++
        "    return helper();\n};\n\nmain();\n";

    const named_fnexpr_main = "const helper = () => 1;\nconst main = function run() {\n" ++
        "    return helper();\n};\n\nmain();\n";

    const fnexpr_above = "var helper = function () {\n    return 1;\n};\n\n" ++
        "function main() {\n    return helper();\n}\n\nmain();\n";

    const default_above = "export default function () {\n    return 1;\n}\n\n" ++
        "function main() {\n    return 2;\n}\n\nmain();\n";

    const cast_above = "const helper = (() => 1) as () => number;\n\n" ++
        "function main() {\n    return helper();\n}\n\nmain();\n";

    try testing.expect_anchors(@This(), .javascript, fnexpr_main, &.{.{ 2, 7 }});
    try testing.expect_anchors(@This(), .javascript, named_fnexpr_main, &.{.{ 2, 7 }});
    try testing.expect_anchors(@This(), .javascript, fnexpr_above, &.{.{ 5, 10 }});
    try testing.expect_anchors(@This(), .javascript, default_above, &.{.{ 5, 10 }});
    try testing.expect_anchors(@This(), .typescript, cast_above, &.{.{ 3, 10 }});
}

test "an unbound javascript named function expression does not count at top level" {
    const named_iife = "function readStdin() {\n    return 1;\n}\n\n" ++
        "(async function main() {\n    readStdin();\n})();\n";

    const named_argument = "setTimeout(function tick() {\n    return 1;\n}, 0);\n\n" ++
        "function main() {\n    return 2;\n}\n\nmain();\n";

    try testing.expect_quiet(@This(), .javascript, named_iife);
    try testing.expect_quiet(@This(), .javascript, named_argument);
}

test "a javascript function inside an object literal, loop, try, or bare block is nested" {
    const object_member = "register({ helper: () => 1 });\n\n" ++
        "function main() {\n    return 2;\n}\n\nmain();\n";

    const object_main = "function helper() {\n    return 1;\n}\n\n" ++
        "const api = {\n    main() {\n        return helper();\n    },\n};\n\napi.main();\n";

    const loop_above = "for (const item of [1]) {\n    function helper() {\n" ++
        "        return item;\n    }\n    helper();\n}\n\n" ++
        "function main() {\n    return 2;\n}\n\nmain();\n";

    const block_main = "function helper() {\n    return 1;\n}\n\n" ++
        "{\n    function main() {\n        return helper();\n    }\n    main();\n}\n";

    const branch_above = "if (flag) {\n    function helper() {\n        return 1;\n    }\n}\n\n" ++
        "function main() {\n    return 2;\n}\n";

    try testing.expect_quiet(@This(), .javascript, object_member);
    try testing.expect_quiet(@This(), .javascript, object_main);
    try testing.expect_quiet(@This(), .javascript, loop_above);
    try testing.expect_quiet(@This(), .javascript, block_main);
    try testing.expect_anchors(@This(), .javascript, branch_above, &.{.{ 7, 10 }});
}
