const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("../naming.zig");
const options_types = @import("options_struct_types.zig");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const Function = scylla.View.Function;
const HandOvers = @import("../hand_overs.zig");
const Parameter = scylla.View.Parameter;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const parameter_count_max = scylla.limits.parameter_count_max;

const OverloadGroups = struct {
    count: u32,
    groups: [overload_group_count_max]Group,

    const Group = struct {
        handed_over: bool,
        node_first: u32,
        node_last: u32,
        scope: u32,
    };

    const empty: OverloadGroups = .{ .count = 0, .groups = undefined };

    fn handed_over(
        overloads: *OverloadGroups,
        context: *const Context,
        hand_overs: *HandOvers,
        signature: View,
    ) bool {
        assert(signature == .javascript);
        assert(overloads.count <= overload_group_count_max);

        const member = shape.overload_member_of(signature) orelse return false;
        const scope = member.parent().?.index();

        if (overloads.innermost_at(signature.index())) |group| {
            if (group.scope == scope) return group.handed_over;
        }

        const found = shape.overload_group_of(context, signature) orelse return false;

        const is_handed_over = if (found.implementation) |implementation|
            hand_overs.covers(context, implementation)
        else
            false;

        if (overloads.count == overload_group_count_max) return is_handed_over;

        overloads.groups[overloads.count] = .{
            .handed_over = is_handed_over,
            .node_first = signature.index(),
            .node_last = found.node_last,
            .scope = scope,
        };

        overloads.count += 1;

        return is_handed_over;
    }

    fn innermost_at(overloads: *OverloadGroups, node: u32) ?Group {
        assert(overloads.count <= overload_group_count_max);

        for (0..overloads.count) |_| {
            const group = overloads.groups[overloads.count - 1];

            assert(group.node_first <= node);

            if (node <= group.node_last) return group;

            overloads.count -= 1;
        }

        return null;
    }
};

const Pair = struct {
    earlier: Parameter,
    later: Parameter,
    later_measure: Span,
    measure: Span,
};

const LaterMatch = struct {
    measure: Span,
    parameter: Parameter,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Zig has named arguments through the `options: struct` pattern. Use it " ++
                "when arguments can be mixed up. A function taking two `u64` must use an " ++
                "options struct. If an argument can be `null`, it should be named so that the " ++
                "meaning of `null` literal at the call site is clear.\"",
        },
    },
    .code = "TS033",
    .default_on = false,
    .description = "Two parameters of one type can be transposed at the call site; take a " ++
        "struct whose fields are named.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "options-struct",
    .severity = .warning,
    .summary = "Take an options struct rather than two same-typed parameters",
    .url = "",
};

const author_signed_methods = [_][]const u8{ "__call__", "__init__", "__new__" };
const comparator_order = "Order";
const comparator_verdict = "bool";
const comparator_void = "void";
const comparator_this = "@This()";

const django_dictated_methods = [_][]const u8{
    "_open",
    "clean",
    "create_parser",
    "encode",
    "get_by_natural_key",
    "harden_runtime",
    "lookup_allowed",
    "verify",
};

const django_module = "django";
const django_request_exact = "rest_framework.request.Request";

const django_request_modules = [_][]const u8{
    "django.core.handlers.asgi",
    "django.core.handlers.wsgi",
    "django.http",
    "django.http.request",
};

const django_request_types = [_][]const u8{ "ASGIRequest", "HttpRequest", "WSGIRequest" };
const django_rest_request_modules = [_][]const u8{"rest_framework.request"};
const django_rest_request_word = "Request";

const django_view_methods = [_][]const u8{
    "delete",
    "dispatch",
    "get",
    "head",
    "options",
    "patch",
    "post",
    "put",
    "trace",
};

const double_underscore = "__";
const enum_bases = [_][]const u8{ "Choices", "Enum", "EnumMeta", "EnumType", "Flag" };
const enum_value_generator = "_generate_next_value_";
const extern_word = "extern";
const foreign_words = [_][]const u8{"foreign"};
const hypothesis_decorators = [_][]const u8{ "given", "rule" };
const js_modifier_scan_max: u32 = 32;
const overload_group_count_max: u32 = 16;
const parameter_label_max: u32 = 40;
const patch_children = [_][]const u8{ "dict", "object" };
const patch_word = "patch";
const spread_prefix = "...";
const stub_body = "...";
const test_prefix = "test";
const test_underscore_prefix = "test_";
const unpickler_bases = [_][]const u8{"Unpickler"};
const unpickler_method = "find_class";
const usize_word = "usize";
const zig_equality_names = [_][]const u8{ "eql", "equal", "equals" };
const zig_context_methods = [_][]const u8{ "eql", "lessThan" };
const zig_eql_word = "eql";
const zig_this_word = "@This";

pub fn run(context: *const Context, sink: *Sink) void {
    var aliases: options_types.TypeAliases = .unbuilt;
    var functions = support.functions_and_bound_lambdas(context);
    var hand_overs: HandOvers = undefined;
    var overloads: OverloadGroups = .empty;

    hand_overs.begin();

    for (0..context.front.node_count()) |_| {
        const function = functions.next() orelse break;
        const held = function.as_function() orelse continue;

        if (binds_a_foreign_signature(context, function)) continue;
        if (stubs_a_signature(context, held)) continue;

        const pair = transposable_pair(context, &aliases, held) orelse continue;

        if (signature_dictated(context, held)) continue;
        if (handed_over(context, &hand_overs, &overloads, function)) continue;
        if (shapes_a_comparator(context, held, pair)) continue;
        if (shapes_an_equality(context, &aliases, held, pair)) continue;
        if (shape.implements_overloads(context, held)) continue;

        const matched = options_types.types_match(context, &aliases, held, .{
            .left = pair.measure,
            .right = pair.later_measure,
        });

        assert(matched);
        assert(pair.later.span.offset >= pair.earlier.span.offset);

        report_a_pair(context, &aliases, held, sink, pair);
    }
}

fn signature_dictated(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(function.view.index() < context.front.node_count());

    if (shape.signature_dictated(context, function)) return true;
    if (zig_signature_dictated(context, function)) return true;
    if (python_signature_dictated(context, function)) return true;
    return is_django_view(context, function);
}

fn zig_signature_dictated(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);

    if (function.view != .zig) return false;

    const token = function.name_token() orelse return false;
    const name = context.front_text(token);

    assert(name.len > 0);

    if (name.len <= double_underscore.len * 2) return false;
    if (!std.mem.startsWith(u8, name, double_underscore)) return false;
    if (!std.mem.endsWith(u8, name, double_underscore)) return false;
    return !scan.word_in(&author_signed_methods, name);
}

fn python_signature_dictated(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);

    if (function.view != .python) return false;
    if (function.view.category() != .function) return false;

    const token = function.name_token() orelse return false;
    const name = context.front_text(token);
    const class = enclosing_python_class(function.view) orelse return false;

    assert(class.category() == .@"struct");

    if (std.mem.eql(u8, name, enum_value_generator)) {
        return naming.derives_from(context, class, &enum_bases);
    }

    if (std.mem.eql(u8, name, unpickler_method)) {
        return naming.derives_from(context, class, &unpickler_bases);
    }

    if (!scan.word_in(&django_dictated_methods, name)) return false;
    return file_imports_django(context);
}

fn file_imports_django(context: *const Context) bool {
    assert(context.front.language == .python);

    var imports = context.views(.import);

    assert(imports.remaining <= context.front.node_count());

    for (0..imports.remaining) |_| {
        const node = imports.next() orelse break;
        const held = node.python.as_import() orelse continue;

        if (node.python.kind() == .import_from) {
            if (held.level() != 0) continue;
            if (import_from_root_is_django(context, held)) return true;

            continue;
        }

        if (node.python.kind() == .import) {
            var aliases = held.aliases();

            for (0..aliases.remaining) |_| {
                const alias = aliases.next() orelse break;
                var ids = alias.view.positions_of(.identifier);
                const first = ids.next() orelse continue;
                if (std.mem.eql(u8, context.front_text(first), django_module)) return true;
            }
        }
    }

    return false;
}

fn import_from_root_is_django(context: *const Context, held: scylla.python.Import) bool {
    assert(held.view.kind() == .import_from);

    var positions = held.view.positions();
    var started = false;

    assert(held.view.raw.len <= context.front.tokens().len);

    for (0..held.view.raw.len + 1) |_| {
        const position = positions.next() orelse return false;
        const kind = held.view.token_kind(position);

        if (kind == .import_keyword) return false;

        if (kind == .from_keyword) {
            started = true;

            continue;
        }

        if (!started) continue;
        if (kind != .identifier) continue;
        return std.mem.eql(u8, context.front_text(position), django_module);
    }

    return false;
}

fn is_django_view(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);

    if (function.view != .python) return false;
    if (function.view.category() != .function) return false;

    var parameters = function.parameters();

    if (enclosing_python_class(function.view) == null) {
        if (function.view.ancestor_of(.function) != null) return false;
    } else {
        const token = function.name_token() orelse return false;
        const name = context.front_text(token);
        if (!scan.word_in(&django_view_methods, name)) return false;

        if (!support.is_static_method(context, function.view)) {
            _ = parameters.next() orelse return false;
        }
    }

    const first = parameters.next() orelse return false;
    const span = first.type_span orelse return false;

    assert(span.end() <= context.source.len);

    return names_django_request(context, span);
}

fn names_django_request(context: *const Context, span: Span) bool {
    assert(context.front.language == .python);
    assert(span.end() <= context.source.len);

    const held = span_unquoted(context, span);
    if (held.length == 0) return false;

    const text = context.span_text(held);
    if (std.mem.eql(u8, text, django_request_exact)) return true;

    const segment = if (std.mem.findScalarLast(u8, text, '.')) |dot| text[dot + 1 ..] else text;

    assert(segment.len <= text.len);

    if (scan.word_in(&django_request_types, segment)) return true;

    if (naming.python_imported_origin_in(context, held, &django_request_modules)) |origin| {
        if (scan.word_in(&django_request_types, origin)) return true;
    }

    const origin = naming.python_imported_origin_in(
        context,
        held,
        &django_rest_request_modules,
    ) orelse return false;

    return std.mem.eql(u8, origin, django_rest_request_word);
}

fn span_unquoted(context: *const Context, span: Span) Span {
    assert(span.end() <= context.source.len);

    var held = naming.span_trimmed(context.source, span);
    if (held.length < 2) return held;

    const first = context.source[held.offset];
    const last = context.source[held.end() - 1];
    const is_quoted = first == last and (first == '"' or first == '\'');
    if (!is_quoted) return held;

    held = .{ .length = held.length - 2, .offset = held.offset + 1 };

    assert(held.end() < context.source.len);

    return naming.span_trimmed(context.source, held);
}

fn enclosing_python_class(view: View) ?View {
    assert(view == .python);
    assert(view.index() < view.node_count());

    var ancestors = view.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const ancestor = ancestors.next() orelse return null;

        switch (ancestor.category()) {
            .@"struct" => return ancestor,
            .function, .lambda => return null,
            else => {},
        }
    }

    return null;
}

fn handed_over(
    context: *const Context,
    hand_overs: *HandOvers,
    overloads: *OverloadGroups,
    function: View,
) bool {
    assert(function.span().end() <= context.source.len);
    assert(function.as_function() != null);

    const held = function.as_function() orelse return false;

    if (held.body() == null) {
        if (function != .javascript) return false;
        return overloads.handed_over(context, hand_overs, function);
    }

    if (function == .python) {
        if (HandOvers.is_property(context, function)) return false;
        if (python_is_test_target(context, held)) return true;
        if (python_has_hypothesis_decorator(context, function)) return true;
    }

    return hand_overs.covers(context, function);
}

fn python_is_test_target(context: *const Context, function: Function) bool {
    assert(function.view == .python);

    if (function.view.category() != .function) return false;
    if (function.view.ancestor_of(.function) != null) return false;

    const token = function.name_token() orelse return false;
    const name = context.front_text(token);

    assert(name.len > 0);

    if (std.mem.startsWith(u8, name, test_underscore_prefix)) return true;
    if (!std.mem.startsWith(u8, name, test_prefix)) return false;

    const class = enclosing_python_class(function.view) orelse return false;

    return python_class_has_patch_decorator(context, class);
}

fn python_has_hypothesis_decorator(context: *const Context, function: View) bool {
    assert(function == .python);

    if (function.category() != .function) return false;

    var decorators = function.attributes_before();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        const pair = HandOvers.python_decorator_tail(context, decorator);
        if (scan.word_in(&hypothesis_decorators, pair.last)) return true;
    }

    return false;
}

fn python_class_has_patch_decorator(context: *const Context, class: View) bool {
    assert(class == .python);
    assert(class.category() == .@"struct");

    var decorators = class.attributes_before();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        const pair = HandOvers.python_decorator_tail(context, decorator);
        if (std.mem.eql(u8, pair.last, patch_word)) return true;
        if (!std.mem.eql(u8, pair.previous, patch_word)) continue;
        if (scan.word_in(&patch_children, pair.last)) return true;
    }

    return false;
}

fn transposable_pair(
    context: *const Context,
    aliases: *options_types.TypeAliases,
    function: Function,
) ?Pair {
    assert(function.view.span().end() <= context.source.len);

    const keyed = keyed_from(context, function);
    var parameters = function.parameters();

    if (keyed) |from| assert(from <= context.source.len);

    for (0..parameter_count_max + 1) |index| {
        const earlier = parameters.next() orelse return null;
        const measure = measure_of(context, earlier, .{ .keyed = keyed }) orelse continue;

        const found = later_matching(
            context,
            aliases,
            function,
            @intCast(index + 1),
            measure,
            keyed,
        ) orelse continue;

        assert(found.parameter.span.offset >= earlier.span.offset);

        return .{
            .earlier = earlier,
            .later = found.parameter,
            .later_measure = found.measure,
            .measure = measure,
        };
    }

    return null;
}

fn later_matching(
    context: *const Context,
    aliases: *options_types.TypeAliases,
    function: Function,
    skipped: u32,
    measure: Span,
    keyed: ?u32,
) ?LaterMatch {
    assert(function.view.span().end() <= context.source.len);
    if (keyed) |present| assert(present <= context.source.len);
    assert(skipped > 0);
    assert(measure.end() <= context.source.len);

    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |index| {
        const later = parameters.next() orelse return null;

        if (index < skipped) continue;

        const held = measure_of(context, later, .{ .keyed = keyed }) orelse continue;

        if (!options_types.types_match(context, aliases, function, .{
            .left = held,
            .right = measure,
        })) continue;

        assert(index >= skipped);

        return .{ .measure = held, .parameter = later };
    }

    return null;
}

fn report_a_pair(
    context: *const Context,
    aliases: *options_types.TypeAliases,
    function: Function,
    sink: *Sink,
    pair: Pair,
) void {
    assert(pair.earlier.span.offset <= pair.later.span.offset);
    assert(function.view.index() < context.front.node_count());

    const first = parameter_label(context, pair.earlier, "the earlier");
    const second = parameter_label(context, pair.later, "the later");
    var canonical: options_types.Canonical = undefined;

    const displayed = options_types.display_type(
        context,
        aliases,
        function,
        .{ .left = pair.measure, .right = pair.later_measure },
        &canonical,
    );

    assert(first.len > 0);
    assert(second.len > 0);
    assert(pair.later.span.end() >= pair.earlier.span.offset);
    assert(pair.later.span.end() <= context.source.len);

    sink.report_formatted(
        .between(.{ .start = pair.earlier.span.offset, .stop = pair.later.span.end() }),
        "the parameters {s} and {s} are both {s}; a call site can transpose them",
        .{
            scan.utf8_or(&.{ .bytes = first, .fallback = "the earlier" }),
            scan.utf8_or(&.{ .bytes = second, .fallback = "the later" }),
            scan.utf8_or(&.{ .bytes = displayed, .fallback = "one type" }),
        },
    );
}

fn parameter_label(context: *const Context, parameter: Parameter, fallback: []const u8) []const u8 {
    assert(parameter.span.end() <= context.source.len);
    assert(fallback.len > 0);

    if (parameter.name) |name| {
        const text = context.front_text(name);
        if (text.len > 0) return text;
    }

    const raw = if (parameter.node == .javascript)
        context.span_text(script_pattern_span(parameter))
    else blk: {
        const text = context.span_text(parameter.span);
        const colon = std.mem.findScalar(u8, text, ':') orelse break :blk "";
        break :blk text[0..colon];
    };

    const trimmed = scan.trim_ascii(raw);
    if (trimmed.len == 0) return fallback;
    if (trimmed.len > parameter_label_max) return fallback;
    if (std.mem.findAny(u8, trimmed, "\r\n") != null) return fallback;
    return trimmed;
}

fn script_pattern_span(parameter: Parameter) Span {
    assert(parameter.node == .javascript);
    assert(parameter.span.offset <= parameter.span.end());

    const node = parameter.node.javascript;

    const pattern = switch (node.kind()) {
        .optional_parameter, .required_parameter => blk: {
            var children = node.children();

            for (0..js_modifier_scan_max) |_| {
                const child = children.next() orelse break;

                switch (child.kind()) {
                    .accessibility_modifier,
                    .decorator,
                    .override_modifier,
                    .type_annotation,
                    => continue,
                    else => break :blk child,
                }
            }

            break :blk node;
        },
        else => node,
    };

    if (pattern.kind() == .assignment_pattern) {
        if (pattern.child_first()) |target| return target.span();
    }

    return pattern.span();
}

fn keyed_from(context: *const Context, function: Function) ?u32 {
    assert(function.view.span().end() <= context.source.len);

    var from = bare_star_of(context, function);
    var parameters = function.parameters();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;
        if (!shape.starred(context, parameter)) continue;

        from = @min(from orelse parameter.span.offset, parameter.span.offset);
    }

    if (from) |offset| assert(offset <= context.source.len);
    assert(parameters.remaining < parameter_count_max);

    return from;
}

fn bare_star_of(context: *const Context, function: Function) ?u32 {
    assert(function.view.span().end() <= context.source.len);

    const span = function.parameters_span() orelse return null;
    const tokens = context.tokens_in(span);

    assert(tokens.len <= context.tokens.len);

    for (tokens, 0..) |token, index| {
        if (!token.is_punctuation(.star)) continue;
        if (index + 1 >= tokens.len) continue;

        const next = tokens[index + 1];
        const closes = next.is_punctuation(.comma) or next.is_punctuation(.paren_close);
        if (!closes) continue;

        assert(token.offset >= span.offset);

        return token.offset;
    }

    return null;
}

fn measure_of(
    context: *const Context,
    parameter: Parameter,
    options: struct { keyed: ?u32 },
) ?Span {
    if (options.keyed) |present| assert(present <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    if (parameter.variadic) return null;
    if (support.is_typescript_this_parameter(parameter)) return null;
    if (is_typescript_decorated_parameter(parameter)) return null;

    if (options.keyed) |from| {
        if (parameter.span.offset >= from) return null;
    }

    if (parameter.name) |name| {
        const text = context.front_text(name);
        if (support.names_the_discard(context, text)) return null;

        if (parameter.node == .javascript) {
            if (std.mem.eql(u8, text, "_")) return null;
        }
    }

    if (parameter.name == null) {
        if (discards_by_pattern(context, parameter)) return null;
    }

    const spelled = parameter.type_span orelse return null;
    const measure = normalized(context, spelled) orelse return null;

    assert(measure.length <= spelled.length);
    assert(measure.offset >= spelled.offset);

    if (shape.spelled_as(context, measure, shape.type_word)) return null;
    return measure;
}

fn is_typescript_decorated_parameter(parameter: Parameter) bool {
    assert(parameter.span.offset <= parameter.span.end());
    assert(parameter.node.index() < parameter.node.node_count());

    if (parameter.node != .javascript) return false;
    return parameter.node.child_first_of(.attribute) != null;
}

fn discards_by_pattern(context: *const Context, parameter: Parameter) bool {
    assert(parameter.name == null);

    const text = context.span_text(parameter.span);
    const pattern = if (std.mem.findScalar(u8, text, ':')) |colon| text[0..colon] else text;
    const trimmed = scan.trim_ascii(pattern);

    assert(trimmed.len <= text.len);

    if (trimmed.len == 0) return false;
    return support.names_the_discard(context, trimmed);
}

fn normalized(context: *const Context, spelled: Span) ?Span {
    assert(spelled.end() <= context.source.len);

    var depth: u32 = 0;
    var first: ?Token = null;
    var last: ?Token = null;

    for (context.tokens_in(spelled)) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (token.length == 0) continue;

        if (depth == 0) {
            if (token.is_punctuation(.assign)) break;
        }

        if (token.opens_a_group_or_block()) {
            depth += 1;
        } else if (token.closes_a_group_or_block()) {
            depth -|= 1;
        } else {}

        if (first == null) {
            if (std.mem.eql(u8, context.text(token), spread_prefix)) return null;

            first = token;
        }

        last = token;
    }

    const opened = first orelse return null;
    const closed = last.?;

    assert(opened.offset >= spelled.offset);
    assert(closed.end() >= opened.offset);

    return .between(.{ .start = opened.offset, .stop = closed.end() });
}

fn binds_a_foreign_signature(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);
    assert(function.index() < context.front.node_count());

    return switch (function) {
        .zig => zig_binds_foreign_signature(function),
        .rust => rust_binds_foreign_signature(context, function),
        .odin => odin_binds_foreign_signature(context, function),
        .javascript => typescript_binds_foreign_signature(context, function),
        .go, .python => false,
    };
}

fn typescript_binds_foreign_signature(context: *const Context, function: View) bool {
    assert(function == .javascript);
    assert(function.index() < context.front.node_count());

    if (is_declaration_file(context.path)) return true;

    var ancestors = function.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const ancestor = ancestors.next() orelse return false;
        if (ancestor.javascript.kind() == .ambient_declaration) return true;
    }

    return false;
}

fn is_declaration_file(path: []const u8) bool {
    assert(path.len <= std.math.maxInt(u32));

    if (std.mem.endsWith(u8, path, ".d.ts")) return true;
    if (std.mem.endsWith(u8, path, ".d.mts")) return true;
    return std.mem.endsWith(u8, path, ".d.cts");
}

fn zig_binds_foreign_signature(function: View) bool {
    assert(function == .zig);
    assert(function.index() < function.node_count());

    if (zig_node_has_foreign_token(function)) return true;

    const proto = function.child_first_of(.parameters) orelse return false;

    return zig_node_has_foreign_token(proto);
}

fn zig_node_has_foreign_token(node: View) bool {
    assert(node == .zig);
    assert(node.index() < node.node_count());

    var positions = node.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;

        switch (node.zig.token_kind(position)) {
            .callconv_keyword, .export_keyword, .extern_keyword => return true,
            else => {},
        }
    }

    return false;
}

fn rust_binds_foreign_signature(context: *const Context, function: View) bool {
    assert(function == .rust);
    assert(function.span().end() <= context.source.len);

    const held = function.as_function() orelse return false;

    const stop = if (held.parameters_span()) |parameters|
        parameters.offset
    else
        function.span().end();

    const header = Span.between(.{ .start = function.span().offset, .stop = stop });

    for (context.tokens_in(header)) |token| {
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        if (std.mem.eql(u8, context.text(token), extern_word)) return true;
    }

    return false;
}

fn odin_binds_foreign_signature(context: *const Context, function: View) bool {
    assert(function == .odin);
    assert(function.span().end() <= context.source.len);

    const token = context.lexer_index_from(function.span().offset);
    if (token >= context.tokens.len) return false;

    var frames = Frame.covering(context, token);

    for (0..context.front.node_count()) |_| {
        const covering = frames.next() orelse return false;
        const opening = covering.frame.opening_word(context);

        assert(covering.frame.covers(token));

        if (scan.word_in(&foreign_words, opening)) return true;
    }

    return false;
}

fn shapes_a_comparator(context: *const Context, function: Function, pair: Pair) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(pair.earlier.span.offset <= pair.later.span.offset);

    if (function.view != .zig) return false;

    const returns = function.returns_span() orelse return false;
    const result = scan.trim_ascii(context.span_text(returns));
    if (!judges_an_order(result)) return false;

    var parameters = function.parameters();
    const first = parameters.next() orelse return false;
    const left = parameters.next() orelse return false;
    const right = parameters.next() orelse return false;
    const fourth = parameters.next();

    if (fourth) |extra| {
        if (parameters.next() != null) return false;
        if (!std.mem.eql(u8, result, comparator_verdict)) return false;

        const extra_span = extra.type_span orelse return false;
        const extra_measure = normalized(context, extra_span) orelse return false;
        if (!shape.spelled_as(context, extra_measure, usize_word)) return false;

        const named = function.name_token() orelse return false;
        if (!std.mem.eql(u8, context.front_text(named), zig_eql_word)) return false;
        return is_zig_comparator_context(context, function, first);
    }

    if (pair.earlier.span.offset != left.span.offset) return false;
    if (pair.later.span.offset != right.span.offset) return false;
    return is_zig_comparator_context(context, function, first);
}

fn is_zig_comparator_context(
    context: *const Context,
    function: Function,
    parameter: Parameter,
) bool {
    assert(function.view == .zig);
    assert(parameter.span.end() <= context.source.len);

    const holder = parameter.type_span orelse return false;
    const measure = normalized(context, holder) orelse return false;
    const spelled = context.span_text(measure);
    const base = strip_zig_pointer_prefix(spelled);

    if (std.mem.eql(u8, base, comparator_void)) return std.mem.eql(u8, spelled, comparator_void);

    const named = function.name_token() orelse return false;
    if (!scan.word_in(&zig_context_methods, context.front_text(named))) return false;
    if (std.mem.eql(u8, base, comparator_this)) return true;
    if (matches_zig_this_call(base)) return true;
    return names_zig_enclosing_container(context, function.view, base);
}

fn strip_zig_pointer_prefix(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var rest = scan.trim_ascii(text);

    if (std.mem.startsWith(u8, rest, "*")) {
        rest = scan.trim_ascii(rest[1..]);

        if (std.mem.startsWith(u8, rest, "const")) {
            const after = rest[5..];

            if (after.len > 0) {
                if (scan.is_ascii_whitespace(after[0])) rest = scan.trim_ascii(after);
            }
        }
    }

    assert(rest.len <= text.len);

    return rest;
}

fn matches_zig_this_call(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, text, zig_this_word)) return false;

    const rest = scan.trim_ascii(text[zig_this_word.len..]);
    if (!std.mem.startsWith(u8, rest, "(")) return false;
    if (!std.mem.endsWith(u8, rest, ")")) return false;

    assert(rest.len >= 2);

    return scan.trim_ascii(rest[1 .. rest.len - 1]).len == 0;
}

fn names_zig_enclosing_container(
    context: *const Context,
    function: View,
    name: []const u8,
) bool {
    assert(function == .zig);

    if (name.len == 0) return false;

    const container = function.parent() orelse return false;

    assert(container.index() < function.index());

    if (zig_struct_declares_name(context, container, name)) return true;

    var siblings = container.children();

    for (0..siblings.remaining) |_| {
        const child = siblings.next() orelse break;
        const declaration = child.as_declaration() orelse continue;
        if (!declaration.is_constant()) continue;

        const position = declaration.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;

        const value = declaration.value() orelse continue;
        if (matches_zig_this_call(scan.trim_ascii(value.text(context.source)))) return true;
    }

    return false;
}

fn zig_struct_declares_name(context: *const Context, container: View, name: []const u8) bool {
    assert(container == .zig);
    assert(name.len > 0);

    if (container.category() != .@"struct") return false;

    const owner = container.parent() orelse return false;
    const declaration = owner.as_declaration() orelse return false;
    const position = declaration.name_token() orelse return false;

    return std.mem.eql(u8, context.front_text(position), name);
}

fn shapes_an_equality(
    context: *const Context,
    aliases: *options_types.TypeAliases,
    function: Function,
    pair: Pair,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(pair.earlier.span.offset <= pair.later.span.offset);

    if (function.view != .zig) return false;

    const named = function.name_token() orelse return false;
    if (!scan.word_in(&zig_equality_names, context.front_text(named))) return false;

    const returns = function.returns_span() orelse return false;
    if (!std.mem.eql(u8, scan.trim_ascii(context.span_text(returns)), comparator_verdict)) {
        return false;
    }

    var parameters = function.parameters();
    const first = parameters.next() orelse return false;
    const second = parameters.next() orelse return false;
    const third = parameters.next();

    if (third) |extra| {
        if (parameters.next() != null) return false;

        const leading = pair.earlier.span.offset == first.span.offset and
            pair.later.span.offset == second.span.offset;

        if (leading) {
            return !parameter_matches_measure(context, aliases, function, extra, pair.measure);
        }

        const trailing = pair.earlier.span.offset == second.span.offset and
            pair.later.span.offset == extra.span.offset;

        if (trailing) {
            return !parameter_matches_measure(context, aliases, function, first, pair.measure);
        }

        return false;
    }

    if (pair.earlier.span.offset != first.span.offset) return false;
    return pair.later.span.offset == second.span.offset;
}

fn parameter_matches_measure(
    context: *const Context,
    aliases: *options_types.TypeAliases,
    function: Function,
    parameter: Parameter,
    measure: Span,
) bool {
    assert(parameter.span.end() <= context.source.len);
    assert(measure.end() <= context.source.len);
    assert(function.view.index() < context.front.node_count());

    const held = measure_of(context, parameter, .{ .keyed = null }) orelse return false;

    return options_types.types_match(context, aliases, function, .{
        .left = held,
        .right = measure,
    });
}

fn judges_an_order(result: []const u8) bool {
    assert(result.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, result, comparator_verdict)) return true;

    assert(!std.mem.eql(u8, result, comparator_verdict));

    return std.mem.endsWith(u8, result, comparator_order);
}

fn stubs_a_signature(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);

    const body = function.body() orelse return function.view != .javascript;
    if (function.view == .python) return python_stubs_a_signature(context, body);

    const text = scan.trim_ascii(context.span_text(body.span()));

    assert(body.index() > function.view.index());
    assert(text.len <= body.span().length);

    return std.mem.eql(u8, text, stub_body);
}

fn python_stubs_a_signature(context: *const Context, body: View) bool {
    assert(body == .python);
    assert(body.span().end() <= context.source.len);

    var children = body.children();
    const first = children.next() orelse return false;

    if (is_python_ellipsis(context, first)) return children.next() == null;
    if (!is_python_docstring(context, first)) return false;

    const second = children.next() orelse return false;
    if (!is_python_ellipsis(context, second)) return false;
    return children.next() == null;
}

fn is_python_ellipsis(context: *const Context, statement: View) bool {
    assert(statement == .python);
    assert(statement.span().end() <= context.source.len);

    if (statement.category() != .expression) return false;

    var found: ?Token = null;

    for (context.tokens_in(statement.span())) |token| {
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        if (found != null) return false;

        found = token;
    }

    const token = found orelse return false;

    return std.mem.eql(u8, context.text(token), stub_body);
}

fn is_python_docstring(context: *const Context, statement: View) bool {
    assert(statement == .python);
    assert(statement.span().end() <= context.source.len);

    if (statement.category() != .expression) return false;

    var count: u32 = 0;

    for (context.tokens_in(statement.span())) |token| {
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        if (token.kind != .string) return false;

        count += 1;
    }

    return count > 0;
}

test "two anytype parameters are one type" {
    const source = "fn run(first: anytype, second: anytype) void {\n    _ = first;\n    " ++
        "_ = second;\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "anytype") != null);
}

test "two same typed parameters apart are reported" {
    const source = "fn span(start: u32, name: &str, end: u32) -> u32 {\n    end - start\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "start and end") != null);
}

test "a function handed over as a value takes the signature it fills" {
    const sorted = "fn sort(items: []u32) void {\n    std.mem.sort(u32, items, {}, less);\n}\n\n" ++
        "fn less(_: void, left: u32, right: u32) bool {\n    return left < right;\n}\n";

    const table = "const table: Table = .{ .owes = Rules.owes };\n\n" ++
        "const Rules = struct {\n    fn owes(kind: Kind, parent: Kind) bool {\n" ++
        "        return kind == parent;\n    }\n};\n";

    const called = "fn sort(items: []u32) bool {\n" ++
        "    return less(items[0], items[1]);\n}\n\n" ++
        "fn less(left: u32, right: u32) bool {\n    return left < right;\n}\n";

    try testing.expect_quiet(@This(), .zig, sorted);
    try testing.expect_quiet(@This(), .zig, table);

    var findings = try testing.analyze(@This(), .zig, called);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a function handed over with its own arguments keeps its signature" {
    const source = "fn run(first: u32, second: u32) !void {\n" ++
        "    const thread = try std.Thread.spawn(.{}, work, .{ first, second });\n" ++
        "    thread.join();\n}\n\nfn work(first: u32, second: u32) void {\n" ++
        "    _ = first;\n    _ = second;\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
}

test "a function beside an empty tuple or an options literal is handed over" {
    const empty = "const sub = binary(work, .{});\n\n" ++
        "fn work(left: u32, right: u32) u32 {\n    return left - right;\n}\n";

    const literal = "test \"work\" {\n    try check({}, work, .{ .corpus = &.{} });\n}\n\n" ++
        "fn work(left: u32, right: u32) u32 {\n    return left - right;\n}\n";

    const tuple = "const sub = call(.auto, work, .{ .one, 2 });\n\n" ++
        "fn work(left: u32, right: u32) u32 {\n    return left - right;\n}\n";

    try testing.expect_quiet(@This(), .zig, empty);
    try testing.expect_quiet(@This(), .zig, literal);
    try testing.expect_anchors(@This(), .zig, tuple, &.{.{ 3, 9 }});
}

test "the compiler fixes the signature of an attribute macro" {
    const attribute = "#[proc_macro_attribute]\n#[doc(hidden)]\n" ++
        "pub fn main_rt(args: TokenStream, item: TokenStream) -> TokenStream {\n" ++
        "    expand(args, item)\n}\n";

    const helper = "#[inline]\n" ++
        "pub fn expand(args: TokenStream, item: TokenStream) -> TokenStream {\n" ++
        "    merge(args, item)\n}\n";

    try testing.expect_quiet(@This(), .rust, attribute);

    var findings = try testing.analyze(@This(), .rust, helper);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "an overload implementation is called only through its overload signatures" {
    const overloaded = "class Record {\n" ++
        "    static create(value: string): Record;\n" ++
        "    static create(key: number, value: string): Record;\n" ++
        "    static create(first: any, second?: any): Record {\n" ++
        "        return new Record();\n    }\n}\n";

    const plain = "class Record {\n" ++
        "    static create(first: any, second?: any): Record {\n" ++
        "        return new Record();\n    }\n}\n";

    try testing.expect_quiet(@This(), .typescript, overloaded);

    var findings = try testing.analyze(@This(), .typescript, plain);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a function expression assigned to a member fills the member's signature" {
    const assigned = "inst.run = function shim(first: number, second: number): number {\n" ++
        "    return first + second;\n};\n";

    const bound = "const shim = function run(first: number, second: number): number {\n" ++
        "    return first + second;\n};\n";

    const field = "class Sorter {\n    compare = (first: number, second: number): number => {\n" ++
        "        return first - second;\n    };\n}\n";

    const declared = "const Peer = struct {\n    likely: u128,\n\n" ++
        "    pub fn transition(old: u32, new: u32) u32 {\n        return old + new;\n    }\n};\n";

    const method = "const methods = {\n    clone() {\n        return 0;\n    },\n" ++
        "    register(first: number, second: number) {\n        return first + second;\n" ++
        "    },\n};\n";

    try testing.expect_quiet(@This(), .typescript, assigned);

    var bound_findings = try testing.analyze(@This(), .typescript, bound);
    defer bound_findings.deinit();

    var field_findings = try testing.analyze(@This(), .typescript, field);
    defer field_findings.deinit();

    var declared_findings = try testing.analyze(@This(), .zig, declared);
    defer declared_findings.deinit();

    var method_findings = try testing.analyze(@This(), .typescript, method);
    defer method_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), bound_findings.count());
    try std.testing.expectEqual(@as(u32, 1), field_findings.count());
    try std.testing.expectEqual(@as(u32, 1), declared_findings.count());
    try std.testing.expectEqual(@as(u32, 1), method_findings.count());
}

test "an alias, an export, or a procedure group fixes no signature" {
    const aliased = "pub const build = run;\n\nfn run(first: u32, second: u32) u32 {\n" ++
        "    return first + second;\n}\n";

    const exported = "function run(first: number, second: number): number {\n" ++
        "    return first + second;\n}\n\nexport { run };\nexport default run;\n";

    const grouped = "add :: proc{add_ints, add_floats}\n\n" ++
        "add_ints :: proc(first: int, second: int) -> int {\n    return first + second\n}\n";

    var alias_findings = try testing.analyze(@This(), .zig, aliased);
    defer alias_findings.deinit();

    var export_findings = try testing.analyze(@This(), .typescript, exported);
    defer export_findings.deinit();

    var group_findings = try testing.analyze(@This(), .odin, grouped);
    defer group_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), alias_findings.count());
    try std.testing.expectEqual(@as(u32, 1), export_findings.count());
    try std.testing.expectEqual(@as(u32, 1), group_findings.count());
}

test "a generic call, a comparison, a prong, or a shadowing parameter hands nothing over" {
    const generic = "fn run<T>(first: u32, second: u32) -> u32 {\n    first + second\n}\n\n" ++
        "fn main() {\n    run::<u8>(1, 2);\n}\n";

    const compared = "function run(first: number, second: number): number {\n" ++
        "    return first + second;\n}\n\nif (handler === run) {\n}\n";

    const selected = "pub const init = switch (mode) {\n    .fast => run,\n" ++
        "    .slow => run,\n};\n\nfn run(first: u32, second: u32) u32 {\n" ++
        "    return first + second;\n}\n";

    const shadowed = "newline :: proc(first: int, second: int) -> int {\n" ++
        "    return first + second\n}\n\nbreak_with :: proc(newline := true) -> Document {\n" ++
        "    return Document{newline = newline}\n}\n";

    var generic_findings = try testing.analyze(@This(), .rust, generic);
    defer generic_findings.deinit();

    var compared_findings = try testing.analyze(@This(), .typescript, compared);
    defer compared_findings.deinit();

    var selected_findings = try testing.analyze(@This(), .zig, selected);
    defer selected_findings.deinit();

    var shadowed_findings = try testing.analyze(@This(), .odin, shadowed);
    defer shadowed_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), generic_findings.count());
    try std.testing.expectEqual(@as(u32, 1), compared_findings.count());
    try std.testing.expectEqual(@as(u32, 1), selected_findings.count());
    try std.testing.expectEqual(@as(u32, 1), shadowed_findings.count());
}

test "a zig test named after a function hands nothing over" {
    const documented = "fn cut(haystack: []const u8, needle: []const u8) []const u8 {\n" ++
        "    return haystack[needle.len..];\n}\n\ntest cut {\n    _ = cut(\"ab\", \"a\");\n}\n";

    const handed = "fn cut(haystack: []const u8, needle: []const u8) []const u8 {\n" ++
        "    return haystack[needle.len..];\n}\n\ntest cut {\n    each(cut);\n}\n";

    var documented_findings = try testing.analyze(@This(), .zig, documented);
    defer documented_findings.deinit();

    var handed_findings = try testing.analyze(@This(), .zig, handed);
    defer handed_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), documented_findings.count());
    try std.testing.expectEqual(@as(u32, 0), handed_findings.count());
}

test "a comparator shaped for a sort or a hash map context fills that interface" {
    const sorted = "pub fn less_than(context: void, left: Row, right: Row) bool {\n" ++
        "    _ = context;\n\n    return left.start < right.start;\n}\n";

    const hashed = "pub fn eql(_: @This(), left: u64, right: u64) bool {\n" ++
        "    return left == right;\n}\n";

    const ordered = "pub fn order(context: void, left: u32, right: u32) std.math.Order {\n" ++
        "    _ = context;\n\n    return std.math.order(left, right);\n}\n";

    const sized = "pub fn span(context: void, left: u32, right: u32) u32 {\n" ++
        "    _ = context;\n\n    return right - left;\n}\n";

    try testing.expect_quiet(@This(), .zig, sorted);
    try testing.expect_quiet(@This(), .zig, hashed);
    try testing.expect_quiet(@This(), .zig, ordered);

    var findings = try testing.analyze(@This(), .zig, sized);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a go grouped parameter list reads as a comparator shape without tripping" {
    const source = "package main\n\nfunc equal(t *testing.T, expected, actual any) bool {\n" ++
        "\treturn expected == actual\n}\n";

    var findings = try testing.analyze(@This(), .go, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a discard parameter carries nothing to transpose" {
    const source = "fn never(_: Kind, _: Kind) bool {\n    return false;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a rust wildcard parameter carries nothing to transpose" {
    const wildcard = "fn variant(self, _: &'static str, _: u32, _: &'static str) -> u32 {\n" ++
        "    0\n}\n";

    const named = "fn variant(self, name: &'static str, _: u32, variant: &'static str) " ++
        "-> u32 {\n    0\n}\n";

    var findings = try testing.analyze(@This(), .rust, named);
    defer findings.deinit();

    try testing.expect_quiet(@This(), .rust, wildcard);
    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a grouped go declaration still pairs" {
    const source = "package main\n\nfunc span(start, end int) int {\n\treturn end - start\n}\n";
    var findings = try testing.analyze(@This(), .go, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

fn expect_one(language: scylla.Language, source: []const u8) !void {
    assert(language.lexes());
    assert(source.len > 0);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "two spellings of one type that differ only in whitespace pair" {
    const zig = [_][]const u8{
        "fn f(a: [] const u8, b: []const u8) void {\n    _ = a;\n    _ = b;\n}\n",
        "fn g(a: ?  u32, b: ?u32) void {\n    _ = a;\n    _ = b;\n}\n",
        "fn h(a: *const  u8, b: *const u8) void {\n    _ = a;\n    _ = b;\n}\n",
        "fn k(a: std.ArrayList( u8 ), b: std.ArrayList(u8)) void {\n    _ = a;\n    _ = b;\n}\n",
        "fn m(a: * *u8, b: **u8) void {\n    _ = a;\n    _ = b;\n}\n",
    };

    for (zig) |source| try expect_one(.zig, source);

    try expect_one(.rust, "fn f(a: &  str, b: &str) {}\n");
    try expect_one(.python, "def spaced(start: dict[str, int], end: dict[str,int]):\n    pass\n");
    try expect_one(.python, "def spaced(start: Optional[int], end: Optional[ int ]):\n    pass\n");
}

test "a function type keeps the result after its arrow" {
    const differs = "function f(a: (x: number) => void, b: (x: number) => string): void {\n" ++
        "    work(a, b);\n}\n";

    const same = "function f(a: (x: number) => void, b: (x: number) => void): void {\n" ++
        "    work(a, b);\n}\n";

    try testing.expect_quiet(@This(), .typescript, differs);
    try expect_one(.typescript, same);
}

test "a variadic parameter takes no part in a pair" {
    const go = "package p\n\nfunc f(a int, b ...int) {\n}\n";
    const script = "function g(a: number[], ...b: number[]): void {\n    work(a, b);\n}\n";

    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .typescript, script);
}

test "a decorator hands the function it decorates over" {
    const registered = "from django import template\n\nregister = template.Library()\n\n\n" ++
        "@register.filter\ndef suffix(value: str, argument: str) -> str:\n" ++
        "    return value + argument\n\n\n@register.simple_tag(takes_context=False)\n" ++
        "def joined(first: str, second: str) -> str:\n    return first + second\n";

    const spanning = "@pytest.mark.parametrize(\n    \"a, b\",\n    [(1, 2)],\n)\n" ++
        "def test_add(a: int, b: int):\n    assert a < b\n";

    const static = "class Span:\n    @staticmethod\n    def of(start: int, end: int) -> int:\n" ++
        "        return end - start\n";

    const cached = "import functools\n\n\n@functools.cache\n" ++
        "def span(start: int, end: int) -> int:\n    return end - start\n";

    const attribute = "package p\n\n@(private)\nspan :: proc(start: int, end: int) -> int {\n" ++
        "\treturn end - start\n}\n";

    const signal = "from django.dispatch import receiver\n\n\n" ++
        "@receiver(post_save, sender=Order)\n" ++
        "def saved(sender: Model, instance: Model, **kwargs):\n    return instance\n";

    const displayed = "from django.contrib import admin\n\n\n" ++
        "@admin.display(description=\"Span\")\ndef span(start: int, end: int) -> int:\n" ++
        "    return end - start\n";

    const routed = "class Routes {\n    @Get(\":id\")\n" ++
        "    find(id: string, query: string): string {\n        return id + query;\n    }\n}\n\n" ++
        "class Plain {\n    find(id: string, query: string): string {\n" ++
        "        return id + query;\n    }\n}\n";

    try testing.expect_quiet(@This(), .python, registered);
    try testing.expect_quiet(@This(), .python, spanning);
    try testing.expect_quiet(@This(), .python, signal);
    try testing.expect_quiet(@This(), .python, displayed);
    try testing.expect_anchors(@This(), .typescript, routed, &.{.{ 9, 10 }});
    try expect_one(.python, static);
    try expect_one(.python, cached);
    try expect_one(.odin, attribute);
}

test "a python decorator that registers nothing hands nothing over" {
    const named = "from pandas.util import set_module\n\n\n@set_module(\"pandas\")\n" ++
        "def span(start: int, end: int) -> int:\n    return end - start\n";

    const method = "class Select:\n    @_generative\n" ++
        "    def with_hint(self, text: str, dialect: str) -> Self:\n        return self\n";

    const imported = "from sqlalchemy import util\n\n\n@util.preload_module(\"orm\")\n" ++
        "def span(start: int, end: int) -> int:\n    return end - start\n";

    const validated = "@validate_call\ndef span(start: int, end: int) -> int:\n" ++
        "    return end - start\n";

    try expect_one(.python, named);
    try expect_one(.python, method);
    try expect_one(.python, imported);
    try expect_one(.python, validated);
}

test "a python decorator that registers the function hands it over" {
    const sources = [_][]const u8{
        "app = FastAPI()\n\n\n@app.lifespan(\"startup\")\n" ++
            "def span(start: int, end: int) -> int:\n    return end - start\n",
        "from .main import app\n\n\n@app.get(\"/{start}/{end}\")\n" ++
            "async def span(start: int, end: int) -> int:\n    return end - start\n",
        "import pytest\n\n\n@pytest.mark.slow\n" ++
            "def test_span(start: int, end: int):\n    assert start < end\n",
        "from unittest import mock\n\n\n@mock.patch.object(os, \"getcwd\")\n" ++
            "def test_span(start: int, end: int):\n    assert start < end\n",
        "from sqlalchemy import event\n\n\n@event.listens_for(Engine, \"connect\")\n" ++
            "def span(start: int, end: int) -> int:\n    return end - start\n",
    };

    for (sources) |source| try testing.expect_quiet(@This(), .python, source);
}

test "a method handed over through its own instance or container is handed over" {
    const instance = "import functools\n\n\nclass K:\n" ++
        "    def compare(self, left: int, right: int) -> int:\n        return left - right\n\n" ++
        "    def sort(self, items):\n" ++
        "        return sorted(items, key=functools.cmp_to_key(self.compare))\n";

    const classed = "import functools\n\n\nclass K:\n    @staticmethod\n" ++
        "    def compare(left: int, right: int) -> int:\n        return left - right\n\n" ++
        "    @classmethod\n    def sort(cls, items):\n" ++
        "        return sorted(items, key=functools.cmp_to_key(cls.compare))\n";

    const called = "class K:\n    def compare(self, left: int, right: int) -> int:\n" ++
        "        return left - right\n\n    def sort(self):\n" ++
        "        return self.compare(1, 2)\n";

    const aliased = "const Self = " ++ "@This();\n\nfn combine(a: u32, b: u32) u32 {\n" ++
        "    return a + b;\n}\n\npub fn main() void {\n    register(Self.combine);\n}\n";

    const builtin = "fn mix(a: u32, b: u32) u32 {\n    return a + b;\n}\n\n" ++
        "pub fn main() void {\n    register(@This().mix);\n}\n";

    const nested = "const W = struct {\n    const Self = " ++ "@This();\n\n" ++
        "    fn merge(a: u32, b: u32) u32 {\n        return a + b;\n    }\n\n" ++
        "    fn arm() void {\n        register(Self.merge);\n    }\n};\n";

    try testing.expect_quiet(@This(), .python, instance);
    try testing.expect_quiet(@This(), .python, classed);
    try testing.expect_quiet(@This(), .zig, aliased);
    try testing.expect_quiet(@This(), .zig, builtin);
    try testing.expect_quiet(@This(), .zig, nested);
    try expect_one(.python, called);
}

test "a method handed over through the container's own name for itself is handed over" {
    const rust = "use std::cmp::Ordering;\n\nstruct K;\n\nimpl K {\n" ++
        "    fn compare(left: &u32, right: &u32) -> Ordering {\n" ++
        "        left.cmp(right)\n    }\n\n" ++
        "    fn sort(items: &mut Vec<u32>) {\n" ++
        "        items.sort_by(Self::compare);\n    }\n}\n\n" ++
        "struct J;\n\nimpl J {\n    fn compare(left: &u32, right: &u32) -> Ordering {\n" ++
        "        right.cmp(left)\n    }\n}\n";

    const typescript = "class K {\n    compare(left: number, right: number): number {\n" ++
        "        return left - right;\n    }\n\n    sort(items: number[]): number[] {\n" ++
        "        return items.sort(this.compare);\n    }\n}\n\nclass J {\n" ++
        "    compare(left: number, right: number): number {\n        return right - left;\n" ++
        "    }\n}\n";

    const go = "package p\n\nimport \"slices\"\n\ntype K struct{}\n\ntype J struct{}\n\n" ++
        "func (k K) compare(left int, right int) int {\n\treturn left - right\n}\n\n" ++
        "func (k K) sort(items []int) {\n\tslices.SortFunc(items, k.compare)\n}\n\n" ++
        "func (j J) compare(left int, right int) int {\n\treturn right - left\n}\n";

    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 18, 16 }});
    try testing.expect_anchors(@This(), .typescript, typescript, &.{.{ 12, 13 }});
    try testing.expect_anchors(@This(), .go, go, &.{.{ 17, 20 }});
}

test "a signature the language or a framework fixes takes no options struct" {
    const item = "class Table:\n    def __setitem__(self, key: str, value: str) -> None:\n" ++
        "        pass\n";

    const constructed = "class Span:\n    def __init__(self, start: int, end: int) -> None:\n" ++
        "        pass\n";

    const widget = "from django import forms\n\n\nclass W(forms.Widget):\n" ++
        "    def value_from_datadict(self, data: dict, files: dict, name: str):\n" ++
        "        return data.get(name)\n";

    const result = "from unittest import TestCase, TestResult\n\n\nclass R(TestResult):\n" ++
        "    def addSubTest(self, test: TestCase, subtest: TestCase, outcome):\n" ++
        "        pass\n";

    const plain = "class W:\n" ++
        "    def value_from_datadict(self, data: dict, files: dict, name: str):\n" ++
        "        return data.get(name)\n";

    try testing.expect_quiet(@This(), .python, item);
    try testing.expect_quiet(@This(), .python, widget);
    try testing.expect_quiet(@This(), .python, result);
    try expect_one(.python, constructed);
    try expect_one(.python, plain);
}

test "a space that parts two words or a string's own space still tells types apart" {
    const words = "fn f(a: *const u8, b: *constu8) void {\n    _ = a;\n    _ = b;\n}\n";
    const quoted = "function f(a: \"x  y\", b: \"x y\"): void {\n    work(a, b);\n}\n";

    try testing.expect_quiet(@This(), .zig, words);
    try testing.expect_quiet(@This(), .typescript, quoted);
}

test "TIGER-1716 a view request is read through its import" {
    const quiet =
        \\from django.http import HttpRequest as Req
        \\from rest_framework import request as rest
        \\from rest_framework.request import Request
        \\from rest_framework.request import Request as RestRequest
        \\
        \\
        \\class ItemApi(APIView):
        \\    def get(self, request: Request, pk: int, item_pk: int):
        \\        return pk
        \\
        \\    def post(self, request: "Request", pk: int, item_pk: int):
        \\        return pk
        \\
        \\    def put(self, request: RestRequest, pk: int, item_pk: int):
        \\        return pk
        \\
        \\    def patch(self, request: rest.Request, pk: int, item_pk: int):
        \\        return pk
        \\
        \\
        \\def item(request: Req, pk: int, item_pk: int):
        \\    return pk
        \\
    ;

    const loud =
        \\from starlette.requests import Request
        \\
        \\
        \\class ItemApi:
        \\    def get(self, request: Request, pk: int, item_pk: int):
        \\        return pk
        \\
    ;

    const unbound =
        \\def item(request: Request, pk: int, item_pk: int):
        \\    return pk
        \\
    ;

    try testing.expect_quiet(@This(), .python, quiet);
    try testing.expect_anchors(@This(), .python, loud, &.{.{ 5, 37 }});
    try testing.expect_anchors(@This(), .python, unbound, &.{.{ 1, 28 }});
}

test "a django view taking a request annotation is quiet while helpers still report" {
    const view_fn = "from django.http import HttpRequest\n\n" ++
        "def item_view(request: HttpRequest, pk: int, item_pk: int):\n" ++
        "    return (pk, item_pk)\n";

    const view_class = "from django.http import HttpRequest\n\nclass ItemView:\n" ++
        "    def get(self, request: HttpRequest, pk: int, item_pk: int):\n" ++
        "        return (pk, item_pk)\n\n" ++
        "    def post(self, request: \"django.http.HttpRequest\", pk: int, item_pk: int):\n" ++
        "        return (pk, item_pk)\n";

    const helper_fn = "def item_move(pk: int, item_pk: int):\n    return (pk, item_pk)\n";

    const helper_method = "class ItemView:\n" ++
        "    def helper(self, request: HttpRequest, pk: int, item_pk: int):\n" ++
        "        return (pk, item_pk)\n";

    try testing.expect_quiet(@This(), .python, view_fn);
    try testing.expect_quiet(@This(), .python, view_class);
    try expect_one(.python, helper_fn);
    try expect_one(.python, helper_method);
}

test "a python test, hypothesis test, or patched test class method is quiet" {
    const pytest_fn = "def test_copy(source: Path, target: Path):\n    assert source != target\n";

    const hypothesis = "from hypothesis import given\nfrom hypothesis.stateful import rule\n\n" ++
        "@given(first=integers(), second=integers())\n" ++
        "def check_add(first: int, second: int):\n" ++
        "    assert first + second == second + first\n\n" ++
        "class Machine:\n    @rule(a=integers(), b=integers())\n" ++
        "    def step(self, a: int, b: int):\n        assert a <= b or b < a\n";

    const patched_class = "from unittest.mock import patch\n\n@patch(\"mod.a\")\n" ++
        "@patch(\"mod.b\")\nclass MyTests:\n" ++
        "    def testRun(self, first: MagicMock, second: MagicMock):\n" ++
        "        assert first is not second\n\n" ++
        "    def helper(self, a: int, b: int):\n        return a + b\n";

    try testing.expect_quiet(@This(), .python, pytest_fn);
    try testing.expect_quiet(@This(), .python, hypothesis);
    try testing.expect_anchors(@This(), .python, patched_class, &.{.{ 9, 22 }});
}

test "python enum, unpickler, and django framework hooks are quiet" {
    const enum_hook = "from enum import Enum\n\nclass Kind(Enum):\n" ++
        "    def _generate_next_value_(name: str, start: int, count: int, last_values: list):\n" ++
        "        return name\n";

    const unpickler = "import pickle\n\nclass SafeUnpickler(pickle.Unpickler):\n" ++
        "    def find_class(self, module: str, name: str):\n        return (module, name)\n";

    const django_hooks = "from django import forms\n\nclass Upload(forms.FileField):\n" ++
        "    def clean(self, data: object, initial: object = None):\n        return data\n\n" ++
        "    def lookup_allowed(self, lookup: str, value: str):\n        return True\n\n" ++
        "    def verify(self, password: str, encoded: str):\n        return True\n\n" ++
        "    def encode(self, password: str, salt: str):\n        return password\n\n" ++
        "    def harden_runtime(self, password: str, encoded: str):\n        return None\n\n" ++
        "    def get_by_natural_key(self, app: str, model: str):\n        return None\n\n" ++
        "    def _open(self, name: str, mode: str):\n        return None\n\n" ++
        "    def create_parser(self, prog_name: str, subcommand: str):\n        return None\n\n" ++
        "    def place(self, prog_name: str, subcommand: str):\n        return None\n";

    try testing.expect_quiet(@This(), .python, enum_hook);
    try testing.expect_quiet(@This(), .python, unpickler);
    try testing.expect_anchors(@This(), .python, django_hooks, &.{.{ 28, 21 }});
}

test "a zig array hash map comparator and named context are quiet" {
    const array_hash = "pub fn eql(_: @This(), first: Key, second: Key, _: usize) bool {\n" ++
        "    return first == second;\n}\n";

    const named_context = "const Context = struct {\n" ++
        "    pub fn eql(_: Context, first: Key, second: Key, _: usize) bool {\n" ++
        "        return first == second;\n    }\n\n" ++
        "    pub fn lessThan(_: *const @This(), first: Key, second: Key) bool {\n" ++
        "        return first < second;\n    }\n};\n";

    const aliased = "const Context = struct {\n    const Ctx = @This();\n\n" ++
        "    pub fn eql(_: *const Ctx, first: Key, second: Key) bool {\n" ++
        "        return first == second;\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, array_hash);
    try testing.expect_quiet(@This(), .zig, named_context);
    try testing.expect_quiet(@This(), .zig, aliased);
}

test "a zig equality function is quiet while an ordering helper reports" {
    const equal = "pub fn eql(point: Point, other: Point) bool {\n" ++
        "    return point.x == other.x;\n}\n\n" ++
        "pub fn equal(a: *const Header, b: *const Header) bool {\n" ++
        "    return a.id == b.id;\n}\n\n" ++
        "pub fn equals(a: u32, b: u32) bool {\n    return a == b;\n}\n";

    const less = "fn less(first: u32, second: u32) bool {\n    return first < second;\n}\n";

    try testing.expect_quiet(@This(), .zig, equal);
    try expect_one(.zig, less);
}

test "a wrapped zig foreign signature is quiet and foreign names or callbacks report" {
    const wrapped = "fn callback(\n    first: u32,\n    second: u32,\n) callconv(.c) void {\n" ++
        "    _ = first;\n    _ = second;\n}\n";

    const callback_parameter = "fn register(cb: *const fn () callconv(.c) void, a: u32, b: u32) " ++
        "void {\n    _ = cb;\n    _ = a;\n    _ = b;\n}\n";

    const zig_foreign = "fn link(foreign: []const u8, local: []const u8) void {\n" ++
        "    _ = foreign;\n    _ = local;\n}\n";

    const py_foreign = "def link(foreign: str, local: str) -> str:\n    return foreign + local\n";

    try testing.expect_quiet(@This(), .zig, wrapped);
    try expect_one(.zig, callback_parameter);
    try expect_one(.zig, zig_foreign);
    try expect_one(.python, py_foreign);
}

test "a python quoted or unquoted annotation naming a function never crashes and still reports" {
    const quoted_parameter = "def area(width: int, height: int) -> int:\n" ++
        "    return width * height\n\ndef run(callback: \"area\"):\n    return callback\n";

    const quoted_forms = "def area(width: int, height: int) -> int:\n" ++
        "    return width * height\n\nheld: \"area\" = None\n" ++
        "other = cast(\"area\", held)\nT = TypeVar(\"T\", bound=\"area\")\n" ++
        "type Held = \"area\"\n";

    const quoted_return = "class Query:\n" ++
        "    def list(self, page: int, size: int) -> \"list[int]\":\n" ++
        "        return [page, size]\n";

    const unquoted_return = "class Query:\n" ++
        "    def list(self, page: int, size: int) -> list[int]:\n" ++
        "        return [page, size]\n";

    const unquoted_parameter = "class Query:\n" ++
        "    def slice(self, start: int, stop: int):\n        return (start, stop)\n\n" ++
        "    def take(self, item: slice):\n        return item\n";

    const annotated_depends = "def common_parameters(skip: int, limit: int) -> dict:\n" ++
        "    return {\"skip\": skip, \"limit\": limit}\n\n" ++
        "def read(commons: \"Annotated[dict, Depends(common_parameters)]\"):\n" ++
        "    return commons\n";

    try expect_one(.python, quoted_parameter);
    try expect_one(.python, quoted_forms);
    try expect_one(.python, quoted_return);
    try expect_one(.python, unquoted_return);
    try expect_one(.python, unquoted_parameter);
    try expect_one(.python, annotated_depends);
}

test "a python stub with a comment or docstring above ellipsis is quiet" {
    const commented = "class Reader:\n    def seek(self, offset: int, whence: int) -> int:\n" ++
        "        # seek to offset\n        ...\n";

    const documented = "class Reader:\n    def seek(self, offset: int, whence: int) -> int:\n" ++
        "        \"\"\"Seek to offset.\"\"\"\n        ...\n";

    const implemented = "class Reader:\n    def seek(self, offset: int, whence: int) -> int:\n" ++
        "        \"\"\"Seek to offset.\"\"\"\n        return offset + whence\n";

    try testing.expect_quiet(@This(), .python, commented);
    try testing.expect_quiet(@This(), .python, documented);
    try expect_one(.python, implemented);
}

test "a zig double underscore data model method is quiet except init, new, and call" {
    const setitem = "pub fn __setitem__(_: *Bag, key: []const u8, value: []const u8) void {\n" ++
        "    _ = key;\n    _ = value;\n}\n";

    const init_fn = "pub fn __init__(_: *Bag, key: []const u8, value: []const u8) void {\n" ++
        "    _ = key;\n    _ = value;\n}\n";

    const single = "pub fn _setitem(_: *Bag, key: []const u8, value: []const u8) void {\n" ++
        "    _ = key;\n    _ = value;\n}\n";

    try testing.expect_quiet(@This(), .zig, setitem);
    try expect_one(.zig, init_fn);
    try expect_one(.zig, single);
}

test "a python annotation keeps keyword equals inside brackets" {
    const distinct = "def f(\n    first: Annotated[int, Field(alias=\"x\")],\n" ++
        "    second: Annotated[int, Field(alias=\"y\")],\n) -> int:\n" ++
        "    return first + second\n\n\n" ++
        "def g(\n    first: Annotated[int, Field(gt=1)] = 2,\n" ++
        "    second: Annotated[int, Field(gt=2)] = 3,\n) -> int:\n" ++
        "    return first + second\n\n\n" ++
        "def h(first: Literal[f(a=1)], second: Literal[f(a=2)]) -> int:\n" ++
        "    return first + second\n";

    const identical = "def f(\n    first: Annotated[int, Field(alias=\"x\")] = 1,\n" ++
        "    second: Annotated[int, Field(alias=\"x\")] = 2,\n) -> int:\n" ++
        "    return first + second\n";

    try testing.expect_quiet(@This(), .python, distinct);
    try expect_one(.python, identical);
}

test "a zig equality function with a context parameter is quiet" {
    const trailing_context = "const Type = struct {\n" ++
        "    pub fn eql(a: Type, b: Type, zcu: *const Zcu) bool {\n" ++
        "        _ = zcu;\n        return a == b;\n    }\n};\n\n" ++
        "const Macro = struct {\n" ++
        "    fn eql(a: Macro, b: Macro, pp: *Preprocessor) bool {\n" ++
        "        _ = pp;\n        return a == b;\n    }\n};\n";

    const leading_context = "pub fn eql(zcu: *const Zcu, a: Point, b: Point) bool {\n" ++
        "    _ = zcu;\n    return a == b;\n}\n";

    const three_same = "pub fn eql(a: u32, b: u32, c: u32) bool {\n" ++
        "    return a == b and b == c;\n}\n";

    const order_trailing = "const Value = struct {\n" ++
        "    pub fn order(lhs: Value, rhs: Value, zcu: *Zcu) std.math.Order {\n" ++
        "        _ = zcu;\n        return std.math.order(lhs, rhs);\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, trailing_context);
    try testing.expect_quiet(@This(), .zig, leading_context);
    try expect_one(.zig, three_same);
    try expect_one(.zig, order_trailing);
}

test "a zig adapted array hash map eql with a usize key is quiet" {
    const adapted = "const Adapter = struct {\n" ++
        "    pub fn eql(_: Adapter, a_text_base: usize, b_module: Module, " ++
        "b_index: usize) bool {\n        _ = b_module;\n        return a_text_base == b_index;\n" ++
        "    }\n};\n";

    const adapted_this = "const Adapter = struct {\n" ++
        "    pub fn eql(_: @This(), a_key: Module, b_key: usize, b_index: usize) bool {\n" ++
        "        _ = a_key;\n        return b_key == b_index;\n    }\n};\n";

    const non_context = "pub fn eql(other: u32, a_text_base: usize, b_module: Module, " ++
        "b_index: usize) bool {\n    _ = other;\n    _ = b_module;\n" ++
        "    return a_text_base == b_index;\n}\n";

    const non_eql = "const List = struct {\n" ++
        "    pub fn copy(self: *List, start: usize, other: *List, end: usize) bool {\n" ++
        "        _ = self;\n        _ = other;\n        return start < end;\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, adapted);
    try testing.expect_quiet(@This(), .zig, adapted_this);
    try expect_one(.zig, non_context);
    try expect_one(.zig, non_eql);
}

test "a python plain alias hands nothing over while typed or attribute bindings do" {
    const module_alias = "def area(width: int, height: int) -> int:\n" ++
        "    return width * height\n\nbuild = area\n";

    const local_alias = "def area(width: int, height: int) -> int:\n" ++
        "    return width * height\n\ndef use() -> int:\n    handler = area\n" ++
        "    return handler(1, 2)\n";

    const class_alias = "def area(width: int, height: int) -> int:\n" ++
        "    return width * height\n\nclass Box:\n    product = area\n";

    const method_alias = "class Series:\n    def area(self, width: int, height: int) -> int:\n" ++
        "        return width * height\n\n    product = area\n";

    const chained_alias = "def area(width: int, height: int) -> int:\n" ++
        "    return width * height\n\nfirst = second = area\n";

    const receiver_alias = "class Box:\n    def area(self, width: int, height: int) -> int:\n" ++
        "        return width * height\n\n    def run(self) -> int:\n" ++
        "        handler = self.area\n        return handler(1, 2)\n";

    const typed_alias = "def area(width: int, height: int) -> int:\n" ++
        "    return width * height\n\nbuild: object = area\n";

    const attribute_slot = "def area(width: int, height: int) -> int:\n" ++
        "    return width * height\n\nholder.build = area\n";

    try expect_one(.python, module_alias);
    try expect_one(.python, local_alias);
    try expect_one(.python, class_alias);
    try expect_one(.python, method_alias);
    try expect_one(.python, chained_alias);
    try expect_one(.python, receiver_alias);
    try testing.expect_quiet(@This(), .python, typed_alias);
    try testing.expect_quiet(@This(), .python, attribute_slot);
}

test "a python function passed beside a tuple of its arguments still reports" {
    const thread = "import threading\n\ndef spawned(left: int, right: int) -> int:\n" ++
        "    return left + right\n\nthreading.Thread(target=spawned, args=(1, 2))\n";

    const process = "import multiprocessing\n\ndef spawned(left: int, right: int) -> int:\n" ++
        "    return left + right\n\nmultiprocessing.Process(target=spawned, args=(1, 2))\n";

    const timer = "import threading\n\ndef timed(left: int, right: int) -> int:\n" ++
        "    return left + right\n\nthreading.Timer(1.0, timed, (1, 2))\n";

    const apply = "def applied(left: int, right: int) -> int:\n    return left + right\n\n" ++
        "pool.apply(applied, (1, 2))\n";

    const apply_async = "def applied(left: int, right: int) -> int:\n" ++
        "    return left + right\n\npool.apply_async(applied, (1, 2))\n";

    const method_thread = "import threading\n\nclass Worker:\n" ++
        "    def spawned(self, left: int, right: int) -> int:\n        return left + right\n\n" ++
        "    def start(self):\n        threading.Thread(target=self.spawned, args=(1, 2))\n";

    const callback_slot = "def on_done(left: int, right: int) -> int:\n" ++
        "    return left + right\n\npool.apply_async(other, (1, 2), callback=on_done)\n";

    const no_arguments_thread =
        "import threading\n\ndef spawned(left: int, right: int) -> int:\n" ++
        "    return left + right\n\nthreading.Thread(target=spawned)\n";

    const empty_arguments_thread =
        "import threading\n\ndef spawned(left: int, right: int) -> int:\n" ++
        "    return left + right\n\nthreading.Thread(target=spawned, args=())\n";

    try expect_one(.python, thread);
    try expect_one(.python, process);
    try expect_one(.python, timer);
    try expect_one(.python, apply);
    try expect_one(.python, apply_async);
    try expect_one(.python, method_thread);
    try testing.expect_quiet(@This(), .python, callback_slot);
    try testing.expect_quiet(@This(), .python, no_arguments_thread);
    try testing.expect_quiet(@This(), .python, empty_arguments_thread);
}

test "TIGER-856 any callee that takes a tuple of the function's own arguments reports" {
    const head = "import sched\nimport threading\nimport _thread\n\n\n" ++
        "class Worker(threading.Thread):\n    pass\n\n\n" ++
        "def spawned(left: int, right: int) -> int:\n    return left + right\n\n\n";

    try expect_one(.python, head ++ "_thread.start_new_thread(spawned, (1, 2))\n");
    try expect_one(.python, head ++ "Worker(target=spawned, args=(1, 2))\n");
    try expect_one(.python, head ++ "scheduler.enter(1, 1, spawned, argument=(1, 2))\n");
    try expect_one(.python, head ++ "run_later((spawned), ((1, 2)))\n");
    try testing.expect_quiet(@This(), .python, head ++ "run_later(spawned, (1, 2, 3))\n");
    try testing.expect_quiet(@This(), .python, head ++ "run_later(spawned, 1, 2)\n");
    try testing.expect_quiet(@This(), .python, head ++ "run_later(spawned, (), (1, 2))\n");
    try testing.expect_quiet(@This(), .python, head ++ "run_later(spawned, [1, 2])\n");
    try testing.expect_quiet(@This(), .python, head ++ "run_later((1, 2), spawned)\n");
}

test "python decorators are matched as expressions across whitespace and parentheses" {
    const static_views = "import builtins\nfrom django.http import HttpRequest\n\n" ++
        "class ItemView:\n    @ staticmethod\n" ++
        "    def get(request: HttpRequest, pk: int, item_pk: int):\n" ++
        "        return (pk, item_pk)\n\n    @builtins.staticmethod\n" ++
        "    def post(request: HttpRequest, pk: int, item_pk: int):\n" ++
        "        return (pk, item_pk)\n\n    @(staticmethod)\n" ++
        "    def put(request: HttpRequest, pk: int, item_pk: int):\n" ++
        "        return (pk, item_pk)\n";

    const static_helpers = "import builtins\n\nclass Span:\n    @ staticmethod\n" ++
        "    def first(start: int, end: int) -> int:\n        return end - start\n\n" ++
        "    @builtins.staticmethod\n    def second(start: int, end: int) -> int:\n" ++
        "        return end - start\n\n    @(staticmethod)\n" ++
        "    def third(start: int, end: int) -> int:\n        return end - start\n";

    const registered = "from django import template\n\nregister = template.Library()\n\n" ++
        "@ register.filter\ndef spaced(value: str, argument: str) -> str:\n" ++
        "    return value + argument\n\n@(register.filter)\n" ++
        "def parenthesized(value: str, argument: str) -> str:\n" ++
        "    return value + argument\n\n@(register.filter(name=\"x\"))\n" ++
        "def parenthesized_call(value: str, argument: str) -> str:\n" ++
        "    return value + argument\n\n@(register).filter\n" ++
        "def parenthesized_base(value: str, argument: str) -> str:\n" ++
        "    return value + argument\n";

    const property_parenthesized = "class Box:\n    @(property)\n" ++
        "    def area(self, width: int, height: int) -> int:\n        return width * height\n\n" ++
        "    def read(self):\n        return self.area\n";

    const hypothesis_parenthesized = "from hypothesis import given\n" ++
        "from hypothesis.stateful import rule\n\n" ++
        "@(given(first=integers(), second=integers()))\n" ++
        "def check_add(first: int, second: int):\n" ++
        "    assert first + second == second + first\n\n" ++
        "class Machine:\n    @(rule(a=integers(), b=integers()))\n" ++
        "    def step(self, a: int, b: int):\n        assert a <= b or b < a\n";

    const patched_parenthesized = "from unittest import mock\n" ++
        "from unittest.mock import patch\n\n@(patch(\"mod.a\"))\n" ++
        "@(mock.patch).object(os, \"getcwd\")\nclass MyTests:\n" ++
        "    def testRun(self, first: MagicMock, second: MagicMock):\n" ++
        "        assert first is not second\n\n    def helper(self, a: int, b: int):\n" ++
        "        return a + b\n";

    var helpers = try testing.analyze(@This(), .python, static_helpers);
    defer helpers.deinit();

    try std.testing.expectEqual(@as(u32, 3), helpers.count());
    try testing.expect_quiet(@This(), .python, static_views);
    try testing.expect_quiet(@This(), .python, registered);
    try expect_one(.python, property_parenthesized);
    try testing.expect_quiet(@This(), .python, hypothesis_parenthesized);
    try testing.expect_anchors(@This(), .python, patched_parenthesized, &.{.{ 10, 22 }});
}

test "typescript generic, parenthesized, non-null, and tagged calls hand nothing over" {
    const calls = "function viaGeneric<T>(first: string, second: string): T | undefined {\n" ++
        "    return undefined;\n}\nfunction viaParens(first: string, second: string) {\n" ++
        "    return first;\n}\nfunction viaNonNull(first: string, second: string) {\n" ++
        "    return first;\n}\nclass Client {\n" ++
        "    request<T>(first: string, second: string): T | undefined {\n" ++
        "        return undefined;\n    }\n    run() {\n" ++
        "        this.request<number>(\"a\", \"b\");\n    }\n}\nexport function use() {\n" ++
        "    viaGeneric<number>(\"a\", \"b\");\n    (viaParens)(\"a\", \"b\");\n" ++
        "    viaNonNull!(\"a\", \"b\");\n}\n";

    const mentions = "function asType(a: string, b: string) { return a; }\n" ++
        "export type Shape = typeof asType;\n" ++
        "function asTest(a: string, b: string) { return a; }\n" ++
        "export function testIt() { if (asTest) return 1; return 0; }\n" ++
        "function asNegation(a: string, b: string) { return a; }\n" ++
        "export function negate() { return !asNegation; }\n" ++
        "function asInstance(a: string, b: string) { return a; }\n" ++
        "export function instance() { return asInstance instanceof Function; }\n" ++
        "function asTag(a: TemplateStringsArray, b: TemplateStringsArray) { return a; }\n" ++
        "export function tag() { return asTag`x`; }\n";

    try testing.expect_anchors(@This(), .typescript, calls, &.{
        .{ 1, 24 },
        .{ 4, 20 },
        .{ 7, 21 },
        .{ 11, 16 },
    });

    try testing.expect_anchors(@This(), .typescript, mentions, &.{
        .{ 1, 17 },
        .{ 3, 17 },
        .{ 5, 21 },
        .{ 7, 21 },
        .{ 9, 16 },
    });
}

test "typescript object methods, index assignment, and parenthesized iife match their slots" {
    const source = "const ops = {\n" ++
        "    first(a: number, b: number) { return a > b; },\n" ++
        "    \"<\"(a: number, b: number) { return a < b; },\n" ++
        "    delete(a: number, b: number) { return a === b; },\n" ++
        "};\n" ++
        "target[method] = function (a: number, b: number) { return a; };\n" ++
        "(function (a: number, b: number) { return a; })(1, 2);\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 2, 11 },
        .{ 3, 9 },
        .{ 4, 12 },
        .{ 7, 12 },
    });
}

test "typescript exported overload implementations are quiet while signatures report" {
    const exported = "export function pad(text: string): string;\n" ++
        "export function pad(text: number): string;\n" ++
        "export function pad(text: any, fill?: any): string { return String(text); }\n" ++
        "namespace N {\n    export function trim(text: string): string;\n" ++
        "    export function trim(text: any, fill?: any): string { return String(text); }\n}\n";

    const signatures = "export interface Range { span(start: number, end: number): number; }\n" ++
        "export abstract class Shape {\n" ++
        "    abstract scale(width: number, height: number): void;\n}\n" ++
        "export declare function clamp(low: number, high: number): number;\n" ++
        "function pad(text: string): string;\n" ++
        "function pad(text: string, width: number, fill: number): string;\n" ++
        "function pad(text: string, width?: number, fill?: number): string { return text; }\n" ++
        "export type Area = { measure(width: number, height: number): number };\n";

    try testing.expect_quiet(@This(), .typescript, exported);

    try testing.expect_anchors(@This(), .typescript, signatures, &.{
        .{ 1, 31 },
        .{ 3, 20 },
        .{ 7, 28 },
        .{ 9, 30 },
    });

    var declaration_file = try testing.analyze_at(@This(), .typescript, &.{
        .path = "types.d.ts",
        .source = "export interface Range { span(start: number, end: number): number; }\n",
    });

    defer declaration_file.deinit();

    try std.testing.expectEqual(@as(u32, 0), declaration_file.count());
}

test "typescript reassignments, containers, and bind hand functions over" {
    const reassigned = "export function choose(flag: boolean) {\n    let pick: unknown;\n" ++
        "    if (flag) {\n        pick = function (a: string, b: string) { return a; };\n" ++
        "    } else {\n        pick = function (a: string, b: string) { return b; };\n" ++
        "    }\n    return pick;\n}\n";

    const reassigned_called = "export function run(flag: boolean) {\n    let pick: any;\n" ++
        "    if (flag) {\n        pick = function (a: string, b: string) { return a; };\n" ++
        "    } else {\n        pick = function (a: string, b: string) { return b; };\n" ++
        "    }\n    return pick(\"a\", \"b\");\n}\n";

    const containers = "export namespace Order {\n" ++
        "    export function compare(a: number, b: number) { return a - b; }\n}\n" ++
        "export function sortOrders(values: number[]) { return values.sort(Order.compare); }\n" ++
        "export class Sorter {\n" ++
        "    private readonly byValue = (a: number, b: number) => a - b;\n" ++
        "    sort(values: number[]) { return values.sort(this.byValue); }\n}\n" ++
        "const handlers = { press(a: string, b: string) { return a + b; } };\n" ++
        "export function listen(node: { on(name: string, f: unknown): void }) {\n" ++
        "    node.on(\"key\", handlers.press);\n}\n";

    const bound = "function compare(a: number, b: number) { return a - b; }\n" ++
        "export const bound = compare.bind(null);\nexport class Sorter {\n" ++
        "    order(a: number, b: number) { return a - b; }\n" ++
        "    sort(values: number[]) { return values.sort(this.order.bind(this)); }\n}\n";

    const bound_called = "function compare(a: number, b: number) { return a - b; }\n" ++
        "export const result = compare.bind(null)(1, 2);\n";

    try testing.expect_quiet(@This(), .typescript, reassigned);

    try testing.expect_anchors(
        @This(),
        .typescript,
        reassigned_called,
        &.{ .{ 4, 26 }, .{ 6, 26 } },
    );

    try testing.expect_quiet(@This(), .typescript, containers);
    try testing.expect_quiet(@This(), .typescript, bound);
    try expect_one(.typescript, bound_called);
}

test "typescript flow aliases, untyped class fields, decorators, overrides, this, and discards" {
    const flow_aliases = "function encodeFast(text: string, path: string) {\n" ++
        "    return text + path;\n}\nfunction encodeSlow(text: string, path: string) {\n" ++
        "    return path + text;\n}\nexport function encode(fast: boolean) {\n" ++
        "    const encoder = fast ? encodeFast : encodeSlow;\n" ++
        "    return encoder(\"a\", \"b\");\n" ++
        "}\nfunction packDefault(name: string, version: string) { return name + version; }\n" ++
        "export function pack(options: { pack?: (name: string, version: string) => string }) {\n" ++
        "    return (options.pack ?? packDefault)(\"a\", \"b\");\n}\n";

    const class_fields = "export class Model {\n" ++
        "    private readonly compareFn = Model.compare;\n" ++
        "    private readonly byLength = (a: string, b: string) => a.length - b.length;\n" ++
        "    private static compare(a: string, b: string) { return a.length - b.length; }\n" ++
        "    private readonly typedFn: (a: string, b: string) => number = Model.typed;\n" ++
        "    private static typed(a: string, b: string) { return a.length - b.length; }\n}\n";

    const decorators = "@Injectable()\nexport class Service {\n" ++
        "    constructor(\n        @Inject(A) private readonly first: Store,\n" ++
        "        @Inject(B) private readonly second: Store,\n    ) {}\n" ++
        "    handle(@Body() body: Dto, @Query() query: Dto) { return body; }\n}\n" ++
        "@Injectable()\nexport class Editor {\n" ++
        "    constructor(uri: string, title: string, @Inject(S) s: S) {}\n}\n";

    const overrides_this_discard = "export class Item extends TreeItem {\n" ++
        "    override resolve(first: string, second: string): void {}\n}\n" ++
        "export function setValue(this: Element, value: Element) { return value; }\n" ++
        "export function render(index: number, _: number, data: string) {\n" ++
        "    return data + index;\n}\n" ++
        "export function named(index: number, _unused: number) { return index + _unused; }\n";

    const destructured = "export function sameTooltip(\n    { tooltip }: Entry,\n" ++
        "    { tooltip: other }: Entry,\n) {\n    return tooltip === other;\n}\n";

    try testing.expect_anchors(@This(), .typescript, flow_aliases, &.{
        .{ 1, 21 },
        .{ 4, 21 },
        .{ 11, 22 },
    });

    try testing.expect_anchors(@This(), .typescript, class_fields, &.{ .{ 4, 28 }, .{ 3, 34 } });
    try testing.expect_anchors(@This(), .typescript, decorators, &.{.{ 11, 17 }});
    try testing.expect_anchors(@This(), .typescript, overrides_this_discard, &.{.{ 8, 23 }});

    var destructured_findings = try testing.analyze(@This(), .typescript, destructured);
    defer destructured_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), destructured_findings.count());

    try std.testing.expectEqualStrings(
        "the parameters { tooltip } and { tooltip: other } are both Entry; " ++
            "a call site can transpose them",
        destructured_findings.message(0),
    );
}

test "same-file type aliases pair across zig, rust, go, typescript, odin, and python" {
    const zig_source = "const Id = u64;\nconst uid_t = u32;\nconst gid_t = u32;\n\n" ++
        "fn alias(a: Id, b: u64) void {\n    _ = a;\n    _ = b;\n}\n\n" ++
        "fn fchown(fd: i32, owner: uid_t, group: gid_t) void {\n    _ = fd;\n" ++
        "    _ = owner;\n    _ = group;\n}\n\n" ++
        "fn shadowed(comptime Id: type, a: Id, b: u64) void {\n    _ = a;\n    _ = b;\n}\n";

    const rust_source = "type Id = u64;\nfn alias(a: Id, b: u64) { let _ = (a, b); }\n" ++
        "fn shadowed<Id>(a: Id, b: u64) { let _ = (a, b); }\n";

    const go_source = "package p\n\ntype Id = uint64\ntype Distinct uint64\n\n" ++
        "func alias(a Id, b uint64) {}\nfunc distinct_fn(a Distinct, b uint64) {}\n";

    const ts_source = "type Id = number;\nfunction alias(a: Id, b: number) { return a + b; }\n" ++
        "function shadowed<Id>(a: Id, b: number) { return [a, b]; }\n";

    const odin_source = "package p\n\nId :: u64\nDistinct :: distinct u64\n\n" ++
        "alias :: proc(a: Id, b: u64) {}\n" ++
        "distinct_proc :: proc(a: Distinct, b: u64) {}\n";

    const py_source = "from typing import TypeAlias\n\nId = int\n" ++
        "Kind: TypeAlias = str\ntype Code = bytes\n\n" ++
        "def a(x: Id, y: int) -> None:\n    pass\n\n" ++
        "def b(x: Kind, y: str) -> None:\n    pass\n\n" ++
        "def c(x: Code, y: bytes) -> None:\n    pass\n";

    try testing.expect_anchors(@This(), .zig, zig_source, &.{ .{ 5, 10 }, .{ 10, 20 } });
    try testing.expect_anchors(@This(), .rust, rust_source, &.{.{ 2, 10 }});
    try testing.expect_anchors(@This(), .go, go_source, &.{.{ 6, 12 }});
    try testing.expect_anchors(@This(), .typescript, ts_source, &.{.{ 2, 16 }});
    try testing.expect_anchors(@This(), .odin, odin_source, &.{.{ 6, 15 }});
    try testing.expect_anchors(@This(), .python, py_source, &.{
        .{ 7, 7 },
        .{ 10, 7 },
        .{ 13, 7 },
    });
}

test "built-in language aliases and equivalent type spellings pair" {
    const go_source = "package p\n\nfunc f(a any, b interface{}) {}\n" ++
        "func g(a byte, b uint8) {}\nfunc h(a rune, b int32) {}\n";

    const py_source = "from typing import List, Optional, Union\n\n" ++
        "def f(a: Optional[int], b: int | None) -> None:\n    pass\n\n" ++
        "def h(a: Union[int, None], b: Optional[int]) -> None:\n    pass\n\n" ++
        "def g(a: List[int], b: list[int]) -> None:\n    pass\n";

    const ts_source = "function r_arr(a: number[], b: Array<number>) { return [a, b]; }\n" ++
        "function r_ro(a: readonly string[], b: ReadonlyArray<string>) { return [a, b]; }\n";

    try testing.expect_anchors(@This(), .go, go_source, &.{
        .{ 3, 8 },
        .{ 4, 8 },
        .{ 5, 8 },
    });

    try testing.expect_anchors(@This(), .python, py_source, &.{
        .{ 3, 7 },
        .{ 6, 7 },
        .{ 9, 7 },
    });

    try testing.expect_anchors(@This(), .typescript, ts_source, &.{
        .{ 1, 16 },
        .{ 2, 15 },
    });
}

test "TIGER-1655 go methods sharing std interface names still check their parameters" {
    const source =
        \\package p
        \\
        \\type store struct{}
        \\
        \\func (s *store) ReadFile(volume string, path string) int {
        \\    return len(volume) + len(path)
        \\}
        \\
        \\func (s *store) ReadDir(volume string, path string) int {
        \\    return len(volume) + len(path)
        \\}
        \\
        \\func (s *store) ServeHTTP(volume string, path string) int {
        \\    return len(volume) + len(path)
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, source, &.{
        .{ 5, 26 },
        .{ 9, 25 },
        .{ 13, 27 },
    });
}

test "TIGER-1468 a go method with the signature of a standard interface keeps its parameters" {
    const source =
        \\package p
        \\
        \\type byName []string
        \\
        \\func (b byName) Less(i, j int) bool { return b[i] < b[j] }
        \\func (b byName) Swap(i, j int) { b[i], b[j] = b[j], b[i] }
        \\func (b byName) XORKeyStream(dst, src []byte) {}
        \\
        \\type byAge []int
        \\
        \\func (b byAge) Less(i, j int) int { return b[i] - b[j] }
        \\func (b byAge) Swap(i, j int) bool { return i < j }
        \\
        \\func Less(i, j int) bool { return i < j }
        \\
    ;

    try testing.expect_anchors(@This(), .go, source, &.{
        .{ 11, 21 },
        .{ 12, 21 },
        .{ 14, 11 },
    });
}

test "python alias expanding to typing.Union does not panic during canonicalization" {
    const source =
        \\import typing
        \\
        \\SOCKET_OPTION = typing.Union[
        \\    typing.Tuple[int, int, int],
        \\    typing.Tuple[int, int, typing.Union[bytes, bytearray]],
        \\    typing.Tuple[int, int, None, int],
        \\]
        \\
        \\def f(
        \\    first: typing.Iterable[SOCKET_OPTION] | None = None,
        \\    second: int = 0,
        \\) -> None:
        \\    pass
        \\
        \\def g(
        \\    first: typing.Iterable[SOCKET_OPTION] | None = None,
        \\    second: typing.Iterable[SOCKET_OPTION] | None = None,
        \\) -> None:
        \\    pass
        \\
    ;

    try testing.expect_anchors(@This(), .python, source, &.{.{ 16, 5 }});
}

test {
    _ = @import("options_struct_test.zig");
}

test "TIGER-1831 a zig method receiver is a comparator context only in an interface method" {
    const source =
        \\const std = @import("std");
        \\
        \\const Range = struct {
        \\    low: u64,
        \\    high: u64,
        \\
        \\    pub fn overlaps(range: *const Range, start: u64, end: u64) bool {
        \\        return start < range.high and range.low < end;
        \\    }
        \\
        \\    pub fn compare(range: Range, earlier: u64, later: u64) std.math.Order {
        \\        return std.math.order(earlier + range.low, later);
        \\    }
        \\
        \\    pub fn less(_: @This(), left: u64, right: u64) bool {
        \\        return left < right;
        \\    }
        \\
        \\    pub fn lessThan(_: Range, left: u64, right: u64) bool {
        \\        return left < right;
        \\    }
        \\
        \\    pub fn eql(_: Range, left: u64, right: u64) bool {
        \\        return left == right;
        \\    }
        \\};
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{
        .{ 7, 42 },
        .{ 11, 34 },
        .{ 15, 29 },
    });
}

test "TIGER-1832 only a zig function named eql gets the four parameter exemption" {
    const source =
        \\const Buffer = struct {
        \\    pub fn within(_: @This(), low: u32, high: u32, index: usize) bool {
        \\        return index >= low and index < high;
        \\    }
        \\
        \\    pub fn eql(_: Buffer, first: u32, second: u32, index: usize) bool {
        \\        _ = index;
        \\        return first == second;
        \\    }
        \\};
        \\
        \\pub fn spans(_: void, first: u64, last: u64, slack: usize) bool {
        \\    return last - first < slack;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 2, 31 }, .{ 12, 23 } });
}

test "TIGER-1386 a zig container expression and @This() keep aliases distinct" {
    const source =
        \\const Object = ?*opaque {};
        \\const Method = ?*opaque {};
        \\const Other = Object;
        \\const File = @This();
        \\
        \\fn call(object: Object, method: Method) void {
        \\    _ = .{ object, method };
        \\}
        \\
        \\fn both(object: Object, other: Other) void {
        \\    _ = .{ object, other };
        \\}
        \\
        \\const Pool = struct {
        \\    const Held = @This();
        \\
        \\    fn mix(pool: @This(), file: File) void {
        \\        _ = .{ pool, file };
        \\    }
        \\
        \\    fn join(pool: *const Held, other: *const @This()) void {
        \\        _ = .{ pool, other };
        \\    }
        \\};
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 10, 9 }, .{ 21, 13 } });

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqualStrings(
        "the parameters pool and other are both *const Held; a call site can transpose them",
        findings.message(1),
    );
}

test "TIGER-1386 an odin type directive is compared whole" {
    const source =
        \\package p
        \\
        \\Loader :: #type proc(data: []byte) -> bool
        \\Destroyer :: #type proc(image: ^int)
        \\Wide :: #simd[8]f32
        \\Narrow :: #simd[4]f32
        \\
        \\apart :: proc(a: Loader, b: Destroyer) {}
        \\lanes :: proc(a: Wide, b: Narrow) {}
        \\same :: proc(a: Loader, b: #type proc(data: []byte) -> bool) {}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 10, 14 }});
}

test "TIGER-1386 a python typing name pairs under the name its import gives it" {
    const source =
        \\import typing as t
        \\from typing import List as L, TypeAlias as TA
        \\
        \\Id: t.TypeAlias = int
        \\Key: TA = int
        \\
        \\def a(x: t.Optional[int], y: int | None): ...
        \\def b(x: t.Union[int, None], y: "t.Optional[int]"): return x
        \\def c(x: L[int], y: list[int]): return x
        \\def d(x: Id, y: Key): return x
        \\def e(x: other.List[int], y: list[int]): return x
        \\
    ;

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 8, 7 },
        .{ 9, 7 },
        .{ 10, 7 },
    });
}

test "TIGER-1206 a script hands a method over through nested objects, keys, and class fields" {
    const handed =
        \\const table = { keys: { press(a: string, b: string) { return a + b; } } };
        \\const bracket = { drag(a: string, b: string) { return a + b; } };
        \\const optional = { drop(a: string, b: string) { return a + b; } };
        \\class Widget {
        \\    #handlers = { hold(a: string, b: string) { return a + b; } };
        \\    static slots = { move(a: string, b: string) { return a + b; } };
        \\    bind(node: Node) {
        \\        node.on('w', this.#handlers.hold);
        \\        node.on('x', Widget.slots.move);
        \\    }
        \\}
        \\node.on('a', table.keys.press);
        \\node.on('b', bracket['drag']);
        \\node.on('c', optional?.drop);
        \\
    ;

    const called =
        \\const table = { keys: { press(a: string, b: string) { return a + b; } } };
        \\const other = { keys: { press(a: string, b: string) { return a + b; } } };
        \\const bracket = { drag(a: string, b: string) { return a + b; } };
        \\other.keys.press('a', 'b');
        \\bracket['drag']('a', 'b');
        \\bracket?.drag('a', 'b');
        \\node.on('a', table.keys.press);
        \\node.on('b', bracket[key]);
        \\
    ;

    try testing.expect_quiet(@This(), .typescript, handed);
    try testing.expect_anchors(@This(), .typescript, called, &.{ .{ 2, 31 }, .{ 3, 24 } });
}

test "TIGER-1674 the overload signatures of a handed over function are quiet" {
    const source =
        \\function compare(a: string, b: string): number;
        \\function compare(a: number, b: number): number;
        \\function compare(a: any, b: any) { return 0; }
        \\values.sort(compare);
        \\export namespace Order {
        \\    export function rank(a: number, b: number): number;
        \\    export function rank(a: any, b: any) { return 0; }
        \\}
        \\values.sort(Order.rank);
        \\class Sorter {
        \\    order(a: number, b: number): number;
        \\    order(a: any, b: any) { return 0; }
        \\    sort(values: number[]) { return values.sort(this.order); }
        \\}
        \\function called(a: string, b: string): number;
        \\function called(a: any, b: any) { return 0; }
        \\called('a', 'b');
        \\class Marked {
        \\    place(a: number, b: number): number;
        \\    @bound place(a: any, b: any) { return 0; }
        \\    sort(values: number[]) { return values.sort(this.place); }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, source, &.{.{ 15, 17 }});
}

test "TIGER-1904 the parameters of an override are quiet" {
    const python =
        \\from typing import overload, override
        \\
        \\
        \\class Child(Base):
        \\    @override
        \\    def __init__(self, first: str, second: str) -> None:
        \\        print(first, second)
        \\
        \\    @overload
        \\    def copy(self, source: str, target: str) -> None:
        \\        pass
        \\
        \\    @override
        \\    def copy(self, source: str, target: str) -> None:
        \\        print(source, target)
        \\
        \\    def move(self, source: str, target: str) -> None:
        \\        print(source, target)
        \\
    ;

    const typescript =
        \\class Child extends Base {
        \\    copy(source: string, target: string): void;
        \\    override copy(source: string, target: string, count?: number): void {
        \\        console.log(source, target, count);
        \\    }
        \\
        \\    override link = (source: string, target: string): void => {
        \\        console.log(source, target);
        \\    };
        \\
        \\    override trace = function (source: string, target: string): void {
        \\        console.log(source, target);
        \\    };
        \\
        \\    move(source: string, target: string): void {
        \\        console.log(source, target);
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .python, python, &.{.{ 17, 20 }});
    try testing.expect_anchors(@This(), .typescript, typescript, &.{.{ 15, 10 }});
}

test "TIGER-1904 a marked definition exempts the overloads of a quoted name" {
    const source =
        \\class Child extends Base {
        \\    "copy"(source: string, target: string): void;
        \\    override "copy"(source: string, target: string, count?: number): void {}
        \\
        \\    "move"(source: string, target: string): void;
        \\    "move"(source: string, target: string, count?: number): void {}
        \\
        \\    static override "link"(source: string, target: string): void {}
        \\    "link"(source: string, target: string): void {}
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, source, &.{ .{ 5, 12 }, .{ 9, 12 } });
}

test "TIGER-1904 a marked definition exempts the overloads of a computed or a numeric name" {
    const source =
        \\class Child extends Base {
        \\    [copy](source: string, target: string): void;
        \\    @logged
        \\    [copy](source: string, target: string, count: number): void;
        \\    override [copy](source: string, target: string, count?: number): void {}
        \\
        \\    override [Symbol.iterator](source: string, target: string): void;
        \\    [Symbol.iterator](source: string, target: string, count: number): void;
        \\    [Symbol.iterator](source: string, target: string, count?: number): void {}
        \\
        \\    42(source: string, target: string): void;
        \\    override 42(source: string, target: string, count?: number): void {
        \\        class Inner {
        \\            static total = 1;
        \\        }
        \\    }
        \\
        \\    [move](source: string, target: string): void {}
        \\    static override [link](source: string, target: string): void {}
        \\    [link](source: string, target: string): void {}
        \\    override [trace](source: string, target: string): void {}
        \\    count = 1;
        \\    [trace](source: string, target: string): void {}
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 18, 12 },
        .{ 20, 12 },
        .{ 23, 13 },
    });
}

test "TIGER-1904 each group of overloads of an overridden name is exempt" {
    const source =
        \\class Child extends Base {
        \\    override 42(source: string, target: string): void {}
        \\    override get run(): string { return ""; }
        \\
        \\    42(source: string, target: string): void;
        \\    42(source: string, target: string, count: number): void;
        \\    override 42(source: string, target: string, count?: number): void {}
        \\
        \\    ["run"](source: string, target: string): void;
        \\    ["run"](source: string, target: string, count?: number): void {}
        \\
        \\    static ["run"](source: string, target: string): void {}
        \\    link(source: string, target: string): void {}
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, source, &.{ .{ 12, 20 }, .{ 13, 10 } });
}

test "TIGER-1904 a literal in a computed name is the name of the overloads" {
    const source =
        \\class Child extends Base {
        \\    ["copy"](source: string, target: string): void;
        \\    [("copy")](source: string, target: string, count?: number): void {}
        \\
        \\    [7](source: string, target: string): void;
        \\    7(source: string, target: string, count?: number): void {}
        \\
        \\    link(source: string, target: string): void;
        \\    ['link'](source: string, target: string, count?: number): void {}
        \\
        \\    ["move"](source: string, target: string): void;
        \\    override move(source: string, target: string, count?: number): void {}
        \\
        \\    override 9(source: string, target: string): void;
        \\    [9](source: string, target: string, count?: number): void {}
        \\
        \\    [trace](source: string, target: string): void {}
        \\    trace(source: string, target: string): void {}
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 2, 14 },
        .{ 5, 9 },
        .{ 8, 10 },
        .{ 17, 13 },
        .{ 18, 11 },
    });
}
