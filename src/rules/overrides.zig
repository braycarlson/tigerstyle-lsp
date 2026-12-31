const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("naming.zig");
const naming_javascript = @import("naming_javascript.zig");
const python_origins = @import("python_origins.zig");
const safety = @import("safety.zig");
const shape = @import("shape.zig");
const support = @import("support.zig");
const testing = @import("testing.zig");
const Context = @import("context.zig");
const Declaration = @import("declarations.zig").Declaration;
const Front = scylla.Front;
const JavascriptView = scylla.javascript.View;
const Place = @import("../linter.zig").NamedNodes.Place;
const PythonArgument = scylla.python.Arg;
const PythonView = scylla.python.View;
const StaticAllocator = scylla.StaticAllocator;
const View = scylla.View;

front: ?*const Front,
marked: []bool,

const Overrides = @This();
const private_prefix = "__";
const python_marker = "override";

const python_marker_paths = [_][]const u8{
    "typing.override",
    "typing_extensions.override",
};

pub fn init(gpa: std.mem.Allocator, node_count_max: u32) std.mem.Allocator.Error!Overrides {
    assert(node_count_max > 0);

    const marked = try StaticAllocator.reserve(bool, gpa, node_count_max);

    assert(marked.len == node_count_max);

    return .{ .front = null, .marked = marked };
}

pub fn deinit(overrides: *Overrides, gpa: std.mem.Allocator) void {
    assert(overrides.marked.len > 0);

    StaticAllocator.release(bool, gpa, overrides.marked);
    overrides.* = undefined;
}

pub fn reset(overrides: *Overrides) void {
    overrides.front = null;

    assert(overrides.marked.len > 0);
}

pub fn ensure(overrides: *Overrides, context: *const Context) void {
    assert(context.front.language == .python or context.front.language == .typescript);
    assert(context.front.node_count() <= overrides.marked.len);

    if (overrides.front) |held| {
        assert(held == context.front);

        return;
    }

    @memset(overrides.marked[0..context.front.node_count()], false);
    overrides.collect(context);
    overrides.front = context.front;
}

fn collect(overrides: *Overrides, context: *const Context) void {
    assert(overrides.front == null);

    if (context.front.language == .python) {
        var mentions = context.identifiers_named(python_marker);
        if (mentions.next() == null) return;
    }

    var functions = context.views(.function);
    var is_any = false;

    for (0..functions.remaining) |_| {
        const function = functions.next() orelse break;
        if (overrides.marked[function.index()]) continue;
        if (!is_marked(context, function)) continue;

        const place = place_of(function) orelse continue;

        overrides.mark(context, function, place);
        is_any = true;
    }

    if (!is_any) return;
    if (context.front.language == .typescript) overrides.mark_overloads(context);
}

fn mark(overrides: *Overrides, context: *const Context, function: View, place: Place) void {
    assert(place == .owner or place == .parent);
    assert(!overrides.marked[function.index()]);

    overrides.marked[function.index()] = true;

    const held = function.as_function() orelse return;
    const name = shape.overload_name_of(context, held) orelse return;
    const is_static = is_typescript_static(context, function);

    var definitions = context.nodes().nodes_of(&.{
        .category = .function,
        .name = name,
        .place = place,
        .spelling = .unquoted,
    });

    for (0..context.front.node_count()) |_| {
        const definition = definitions.next() orelse return;
        if (is_typescript_static(context, definition) != is_static) continue;

        overrides.marked[definition.index()] = true;
    }
}

fn mark_overloads(overrides: *Overrides, context: *const Context) void {
    assert(context.front.language == .typescript);
    assert(overrides.front == null);

    var functions = context.views(.function);

    for (0..functions.remaining) |_| {
        const function = functions.next() orelse break;
        const before = overload_before(context, function) orelse continue;
        if (overrides.marked[before.index()]) overrides.marked[function.index()] = true;
    }

    functions = context.views(.function);

    for (0..functions.remaining) |_| {
        const function = functions.next() orelse return;
        if (!overrides.marked[function.index()]) continue;

        overrides.mark_before(context, function);
    }
}

fn mark_before(overrides: *Overrides, context: *const Context, function: View) void {
    assert(context.front.language == .typescript);
    assert(overrides.marked[function.index()]);

    var current = function;

    for (0..context.front.node_count()) |_| {
        current = overload_before(context, current) orelse return;
        if (overrides.marked[current.index()]) return;

        overrides.marked[current.index()] = true;
    }
}

fn overload_before(context: *const Context, function: View) ?View {
    assert(context.front.language == .typescript);
    assert(function.category() == .function);

    const held = function.as_function() orelse return null;
    const name = shape.overload_name_of(context, held) orelse return null;
    const before = shape.scope_member_before(context, function) orelse return null;
    const overload = shape.function_named(context, before, name) orelse return null;
    const is_static = is_typescript_static(context, function);

    return if (is_typescript_static(context, overload.view) == is_static) overload.view else null;
}

fn place_of(function: View) ?Place {
    assert(function.category() == .function);
    assert(function == .javascript or function == .python);

    if (function == .javascript) {
        const parent = function.parent() orelse return null;
        if (parent.javascript.kind() != .class_body) return null;
        return .{ .parent = parent.index() };
    }

    const owner = function.ancestor_among(
        comptime .initMany(&.{ .function, .lambda, .@"struct" }),
    ) orelse return null;

    if (owner.category() != .@"struct") return null;
    return .{ .owner = owner.index() };
}

fn is_typescript_static(context: *const Context, definition: View) bool {
    assert(definition.category() == .function);
    assert(definition.span().end() <= context.source.len);

    if (definition != .javascript) return false;

    const offset = if (definition.name_token()) |named|
        context.front_token(named).offset
    else
        definition.span().end();

    return naming_javascript.member_is_static(context, definition.javascript, offset);
}

fn is_marked(context: *const Context, definition: View) bool {
    assert(definition.category() == .function);
    assert(definition == .javascript or definition == .python);

    if (definition == .javascript) return typescript_is_marked(definition.javascript);
    return python_is_marked(context, definition.python);
}

fn typescript_is_marked(member: JavascriptView) bool {
    assert(member.index() < member.node_count());

    return member.child_first_of(.override_modifier) != null;
}

fn python_is_marked(context: *const Context, definition: PythonView) bool {
    assert(definition.span().end() <= context.source.len);

    const function = definition.as_function() orelse return false;
    var decorators = function.decorators();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse return false;
        const expression = decorator.child_first() orelse continue;
        if (python_names_the_marker(context, expression)) return true;
    }

    return false;
}

fn python_names_the_marker(context: *const Context, expression: PythonView) bool {
    assert(expression.index() < context.front.node_count());

    const origins = python_origins.origins_of(context, expression);

    if (origins.names(&python_marker_paths)) return true;

    for (origins.slice()) |*origin| {
        if (origin.is_bound) continue;
        if (!std.mem.eql(u8, origin.path.text(), python_marker)) continue;

        for (naming.python_typing_modules) |module| {
            if (safety.no_recursion_callbacks.has_star_import(context, module)) return true;
        }
    }

    return false;
}

pub fn dictates(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);
    assert(declaration.node.index() < context.front.node_count());

    return switch (context.front.language) {
        .python => python_dictates(context, declaration),
        .typescript => typescript_dictates(context, declaration),
        .css, .go, .javascript, .markup, .odin, .rust, .zig => false,
    };
}

fn python_dictates(context: *const Context, declaration: *const Declaration) bool {
    assert(context.front.language == .python);

    const node = declaration.node;

    if (!declaration.parameter) {
        if (declaration.kind != .function) return false;
        return context.overrides().marked[node.index()];
    }

    const method = node.enclosing_function() orelse return false;
    if (!context.overrides().marked[method.index()]) return false;

    const argument = node.python.as_argument() orelse return false;

    return python_passes_by_keyword(context, method, &argument);
}

fn python_passes_by_keyword(
    context: *const Context,
    method: View,
    argument: *const PythonArgument,
) bool {
    assert(method.category() == .function);
    assert(argument.view.index() > method.index());

    const function = method.python.as_function() orelse return false;
    const named = argument.name_token() orelse return false;
    if (python_is_private(context.front_text(named))) return false;

    switch (function.parameter_class(argument)) {
        .keyword => return true,
        .keyword_rest, .positional_only, .positional_rest => return false,
        .positional => {},
    }

    var parameters = function.parameters();
    const receiver = parameters.next() orelse return false;
    if (receiver.view.index() != argument.view.index()) return true;
    return support.is_static_method(context, method);
}

fn python_is_private(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, name, private_prefix)) return false;
    return !std.mem.endsWith(u8, name, private_prefix);
}

fn typescript_dictates(context: *const Context, declaration: *const Declaration) bool {
    assert(context.front.language == .typescript);

    const member = declaration.node.javascript;

    switch (member.kind()) {
        .field_definition,
        .optional_parameter,
        .public_field_definition,
        .required_parameter,
        => return typescript_is_marked(member),
        .abstract_method_signature, .method_definition, .method_signature => {
            if (declaration.parameter) return false;
            return context.overrides().marked[member.index()];
        },
        else => return false,
    }
}

pub fn is_override(context: *const Context, function: View) bool {
    assert(function.index() < context.front.node_count());
    assert(function.category() == .function or function.category() == .lambda);

    switch (context.front.language) {
        .python, .typescript => {},
        .css, .go, .javascript, .markup, .odin, .rust, .zig => return false,
    }

    if (typescript_field_of(function)) |field| return typescript_is_marked(field);
    return context.overrides().marked[function.index()];
}

fn typescript_field_of(function: View) ?JavascriptView {
    assert(function.index() < function.node_count());

    if (function != .javascript) return null;

    const holder = support.unwrap_bound_expression(function).parent() orelse return null;

    return switch (holder.javascript.kind()) {
        .field_definition, .public_field_definition => holder.javascript,
        else => null,
    };
}

fn expect_dictated(
    language: scylla.Language,
    source: []const u8,
    names: []const []const u8,
) !void {
    assert(language.lexes());
    assert(names.len <= source.len);

    try testing.expect_findings(Probe, language, source, names);
}

const Probe = struct {
    pub const rule: scylla.Rule = .{
        .citations = &.{},
        .code = "TS037",
        .default_on = true,
        .description = "The probe reports the names that a base class declares.",
        .explanation = "",
        .fix_title = "",
        .fixable = .never,
        .group = .stable,
        .name = "probe",
        .severity = .information,
        .summary = "Report the names that a base class declares",
        .url = "",
    };

    pub fn run(context: *const Context, sink: *scylla.rule.Sink) void {
        var names = naming.names_of(context);

        for (0..names.count_max()) |_| {
            const declaration = names.next() orelse break;
            if (!dictates(context, &declaration)) continue;

            const span = context.tokens[declaration.token].span();

            sink.report_formatted(span, "{s}", .{context.span_text(span)});
        }

        const beyond = names.next();

        assert(beyond == null);
    }
};

test "TIGER-1904 a base class declares the name and the keyword parameters of an override" {
    try expect_dictated(
        .python,
        \\from html.parser import HTMLParser
        \\from typing import override
        \\
        \\
        \\class Reader(HTMLParser):
        \\    @override
        \\    def handle_starttag(self, tag, attrs):
        \\        first = attrs[0]
        \\        self.last = lambda item: item
        \\
        \\        def keep(entry):
        \\            return entry
        \\
        \\        return keep(first)
        \\
        \\    def handle_endtag(self, tag):
        \\        return tag
        \\
    ,
        &.{ "handle_starttag", "tag", "attrs" },
    );
}

test "TIGER-1904 a parameter that no caller passes by keyword is not exempt" {
    try expect_dictated(
        .python,
        \\from typing import override
        \\
        \\
        \\class Child(Base):
        \\    @override
        \\    def first(self, a, b, /, c, d=4 / 2, *rest, e, **options):
        \\        pass
        \\
        \\    @override
        \\    def second(self, __f, __g__):
        \\        pass
        \\
        \\    @staticmethod
        \\    @override
        \\    def third(h, i):
        \\        pass
        \\
        \\    @classmethod
        \\    @override
        \\    def fourth(cls, j):
        \\        pass
        \\
    ,
        &.{ "first", "c", "d", "e", "second", "__g__", "third", "h", "i", "fourth", "j" },
    );
}

test "TIGER-1904 the decorator is resolved through each form of import" {
    const method = "\n\nclass Child(Base):\n    {s}\n    def run(self, item):\n        pass\n";

    for ([_][2][]const u8{
        .{ "from typing import override", "@override" },
        .{ "from typing import override", "@(override)" },
        .{ "from typing_extensions import override", "@override" },
        .{ "from typing import override as overriding", "@overriding" },
        .{ "from typing import *", "@override" },
        .{ "from typing_extensions import *", "@override" },
        .{ "import typing", "@typing.override" },
        .{ "import typing as t", "@t.override" },
        .{ "import typing_extensions as t", "@t.override" },
        .{ "import typing\n\nmarker = typing.override", "@marker" },
        .{
            "try:\n    from typing import override\nexcept ImportError:\n" ++
                "    from typing_extensions import override",
            "@override",
        },
        .{
            "try:\n    from typing import override\nexcept ImportError:\n" ++
                "    def override(function):\n        return function",
            "@override",
        },
        .{
            "import sys\n\nif sys.version_info >= (3, 12):\n    from typing import override\n" ++
                "else:\n    from typing_extensions import override",
            "@override",
        },
    }) |pair| {
        const source = try std.testing.allocator.print("{s}" ++ method, .{ pair[0], pair[1] });
        defer std.testing.allocator.free(source);

        try expect_dictated(.python, source, &.{ "run", "item" });
    }
}

test "TIGER-1904 a decorator of the same name from another module exempts no name" {
    const method = "\n\nclass Child(Base):\n    {s}\n    def run(self, item):\n        pass\n";

    for ([_][2][]const u8{
        .{ "from django.utils.translation import override", "@override(\"de\")" },
        .{ "from django.utils import translation", "@translation.override(\"fi\")" },
        .{ "from settings import override", "@override" },
        .{ "from settings import *", "@override" },
        .{ "def override(function):\n    return function", "@override" },
        .{ "from typing import final as override", "@override" },
        .{ "from typing import override", "@registry.override" },
        .{ "from typing import override", "@wraps(override)" },
        .{ "from typing import final, override", "@final" },
    }) |pair| {
        const source = try std.testing.allocator.print("{s}" ++ method, .{ pair[0], pair[1] });
        defer std.testing.allocator.free(source);

        try expect_dictated(.python, source, &.{});
    }
}

test "TIGER-1904 one marked definition exempts each definition of the method" {
    try expect_dictated(
        .python,
        \\import sys
        \\from typing import overload, override
        \\
        \\
        \\class Child(Base):
        \\    @overload
        \\    def first(self, a: int) -> int: ...
        \\    @overload
        \\    def first(self, b: str) -> str: ...
        \\    @override
        \\    def first(self, c):
        \\        return c
        \\
        \\    @property
        \\    @override
        \\    def second(self):
        \\        return 1
        \\
        \\    @second.setter
        \\    def second(self, d):
        \\        self.kept = d
        \\
        \\    if sys.version_info >= (3, 14):
        \\        @override
        \\        def third(self, e):
        \\            return e
        \\    else:
        \\        def third(self, f):
        \\            return f
        \\
        \\
        \\class Other(Base):
        \\    def first(self, g):
        \\        return g
        \\
        \\    def fourth(self, h):
        \\        def first(i):
        \\            return i
        \\
        \\        return first(h)
        \\
    ,
        &.{ "first", "a", "b", "c", "second", "d", "third", "e", "f" },
    );
}

test "TIGER-1904 a marked function outside a class body exempts no name" {
    try expect_dictated(
        .python,
        \\from typing import override
        \\
        \\
        \\@override
        \\def free(a):
        \\    return a
        \\
        \\
        \\def build():
        \\    class Local(Base):
        \\        @override
        \\        def held(self, b):
        \\            @override
        \\            def nested(c):
        \\                return c
        \\
        \\            return nested(b)
        \\
        \\    return Local
        \\
    ,
        &.{ "held", "b" },
    );
}

test "TIGER-1904 a base class declares the names of the members that typescript marks" {
    try expect_dictated(
        .typescript,
        \\abstract class Child extends Base {
        \\    override first = 1;
        \\    protected static override readonly second: number = 2;
        \\    override third = (a: string): string => a;
        \\    override fourth: (b: string) => void = noop;
        \\    abstract override fifth(c: string): string;
        \\
        \\    constructor(override readonly sixth: number, readonly plain: number) {
        \\        super();
        \\    }
        \\
        \\    override async seventh({ d }: Held, e = (f: number) => f): Promise<void> {
        \\        const g = d + e(1);
        \\    }
        \\
        \\    override get eighth(): string {
        \\        return "";
        \\    }
        \\
        \\    override: string = "";
        \\    ninth = { override: 1, held(h: string): string { return h; } };
        \\
        \\    tenth(i: string): string {
        \\        return i;
        \\    }
        \\}
        \\
    ,
        &.{ "sixth", "first", "second", "third", "fourth", "fifth", "seventh", "eighth" },
    );
}

test "TIGER-1904 one marked typescript definition exempts its overloads and its accessor" {
    try testing.expect_anchors(
        Probe,
        .typescript,
        \\class Child extends Base {
        \\    first(a: string): string;
        \\    first(a: number): number;
        \\    override first(a: unknown): never {
        \\        throw a;
        \\    }
        \\
        \\    override get second(): string {
        \\        return "";
        \\    }
        \\
        \\    set second(b: string) {}
        \\
        \\    static third(): void {}
        \\    override third(): void {}
        \\}
        \\
        \\class Other extends Base {
        \\    first(c: string): string {
        \\        return c;
        \\    }
        \\}
        \\
    ,
        &.{ .{ 2, 5 }, .{ 8, 18 }, .{ 12, 9 }, .{ 15, 14 } },
    );
}
