const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const js_parameters = @import("../assertion.zig").assert_parameters_javascript;
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const shape = @import("../shape.zig");
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const CallbackNames = @import("../callback_names.zig");
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const Function = scylla.View.Function;
const Parameter = scylla.View.Parameter;
const Range = scylla.Brackets.Range;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const is_identifier_part = scan.is_identifier_part;
const parameter_count_max = scylla.limits.parameter_count_max;

const Aliases = struct {
    script: js_parameters.Index,
    script_built: bool,

    const Resolved = struct {
        container: ?[]const u8,
        head: Span,
        owner: u32,
    };

    const pending: Aliases = .{ .script = .empty, .script_built = false };

    fn names_a_script_callback(
        aliases: *Aliases,
        context: *const Context,
        function: Function,
        parameter: Parameter,
    ) bool {
        assert(function.view == .javascript);
        assert(js_parameters.is_javascript(context));
        assert(parameter.span.end() <= context.source.len);

        if (!aliases.script_built) {
            aliases.script.build(context);
            aliases.script_built = true;
        }

        return js_parameters.type_is_a_function(context, &aliases.script, function, parameter);
    }
};

const MarkedLine = struct {
    first: u32,
    marked: bool,
    until: u32,

    const empty: MarkedLine = .{ .first = 0, .marked = false, .until = 0 };

    fn is_marked(
        line: *MarkedLine,
        context: *const Context,
        range: struct { first: u32, until: u32 },
    ) bool {
        const first = range.first;
        const until = range.until;

        assert(first <= until);
        assert(until <= context.tokens.len);

        const continues = line.first == first and line.until <= until;

        if (!continues) line.* = .{ .first = first, .marked = false, .until = first };

        if (!line.marked) line.marked = holds_a_marker(context, context.tokens[line.until..until]);

        line.until = until;

        return line.marked;
    }
};

const ContextPair = struct {
    argument: Span,
    owner: u32,
    parameter: Span,
};

const ScriptTypeSubst = struct {
    arguments: [script_type_subst_max]Span,
    count: u32,
    parameters: [script_type_subst_max][]const u8,

    const empty: ScriptTypeSubst = .{ .arguments = undefined, .count = 0, .parameters = undefined };

    fn lookup(subst: *const ScriptTypeSubst, name: []const u8) ?Span {
        assert(subst.count <= script_type_subst_max);
        assert(name.len > 0);

        for (0..subst.count) |index| {
            if (std.mem.eql(u8, subst.parameters[index], name)) return subst.arguments[index];
        }

        return null;
    }
};

const ScriptTypeWork = struct {
    depth: u8,
    node: View,
    subst: ScriptTypeSubst,
};

const PythonSpelling = struct {
    offset: usize,
    text: []const u8,
    word_before: bool,
    word_ended: bool,

    fn of(text: []const u8) PythonSpelling {
        assert(text.len > 0);
        assert(text.len <= std.math.maxInt(u32));

        return .{
            .offset = 0,
            .text = text,
            .word_before = false,
            .word_ended = false,
        };
    }

    fn next(spelling: *PythonSpelling) ?u8 {
        assert(spelling.text.len > 0);
        assert(spelling.offset <= spelling.text.len);

        for (0..spelling.text.len + 1) |_| {
            if (spelling.offset == spelling.text.len) return null;

            const byte = spelling.text[spelling.offset];

            if (byte == '#') {
                spelling.skip_comment();
                spelling.word_ended = spelling.word_before;

                continue;
            }

            const ignorable = switch (byte) {
                ' ', '\t', '\n', '\r', '"', '\'' => true,
                else => false,
            };

            if (ignorable) {
                spelling.offset += 1;
                spelling.word_ended = spelling.word_before;

                continue;
            }

            const joins = is_identifier_part(byte) or byte >= 0x80;

            if (spelling.word_ended) {
                if (joins) {
                    spelling.word_ended = false;
                    spelling.word_before = false;

                    return ' ';
                }
            }

            spelling.offset += 1;
            spelling.word_before = joins;
            spelling.word_ended = false;

            return byte;
        }

        unreachable;
    }

    fn skip_comment(spelling: *PythonSpelling) void {
        assert(spelling.offset < spelling.text.len);
        assert(spelling.text[spelling.offset] == '#');

        const rest = spelling.text[spelling.offset..];
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;

        spelling.offset += end;
    }
};

const Invocation = enum {
    asserted,
    direct,
};

const UnwrappedCallee = struct {
    invocation: Invocation,
    view: View,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Callbacks go last in the list of parameters. This mirrors control flow: " ++
                "callbacks are also _invoked_ last.\"",
        },
    },
    .code = "TS034",
    .default_on = false,
    .description = "A callback parameter comes last, because it is the one the function invokes.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "callback-last",
    .severity = .warning,
    .summary = "Put callbacks last in the parameter list",
    .url = "",
};

const bound_ends = ",>{\n";
const bound_introducers = [_][]const u8{ ":", "extends" };

const class_attributes = [_][]const u8{
    "DoesNotExist",
    "MultipleObjectsReturned",
    "__mro__",
    "__subclasses__",
    "_meta",
    "objects",
};

const class_type_opener = '[';
const composite_decorator = "composite";
const comptime_word = "comptime";
const execute_wrapper_tail = [_][]const u8{ "sql", "params", "many", "context" };
const isinstance_word = "isinstance";
const issubclass_word = "issubclass";
const opaque_types = [_][]const u8{ "any", "anyopaque", "object", "rawptr", "unknown" };
const odin_caller_location = "#caller_location";
const optional_marker = "?";
const pointer_prefix_count_max: u32 = 8;
const pytest_decorator_names = [_][]const u8{ "fixture", "parametrize" };
const pytest_mark_infix = ".mark.";
const pytest_mark_prefix = "mark.";
const python_file_extension = ".py";
const python_non_context_words = [_][]const u8{ "False", "None", "True" };
const python_test_class_prefix = "Test";
const python_test_file_prefix = "test_";
const python_test_file_suffix = "_test.py";
const python_test_prefix = "test";
const receiver_word = "self";
const root_node: u32 = 0;
const script_type_alias_depth_max: u8 = 8;
const script_type_subst_max: u32 = 16;
const script_type_work_max: u32 = 32;
const script_unwrap_depth_max: u32 = 16;
const test_case_suffix = "TestCase";

const text_types = [_][]const u8{
    "CStr",
    "CString",
    "OsStr",
    "OsString",
    "Path",
    "PathBuf",
    "String",
};

const this_call = "@This()";
const this_dot = "@This().";
const type_names = [_][]const u8{ "type", "typeid" };
const unsafe_word = "unsafe";
const zig_fn_word = "fn";
const zig_paren_qualifiers = [_][]const u8{ "addrspace", "align" };
const zig_pointer_qualifiers = [_][]const u8{ "allowzero", "const", "volatile" };
const zig_this_word = "@This";

pub fn run(context: *const Context, sink: *Sink) void {
    var aliases: Aliases = .pending;
    var line: MarkedLine = .empty;
    var functions = support.functions_and_bound_lambdas(context);

    for (0..context.front.node_count()) |_| {
        const function = functions.next() orelse break;
        if (is_unbound_function_expression(function)) continue;

        const held = function.as_function() orelse continue;
        if (dictated_by_the_other_side(context, &line, held)) continue;
        if (pytest_injected(context, function, held)) continue;
        if (shape.implements_overloads(context, held)) continue;

        const anchor = callback_before_a_required(context, &aliases, held) orelse continue;
        if (shape.signature_dictated(context, held)) continue;

        assert(anchor.end() <= context.source.len);
        assert(anchor.offset >= function.span().offset);

        sink.report(anchor, "the callback comes before another parameter; callbacks go last");
    }
}

fn is_unbound_function_expression(view: View) bool {
    assert(view.index() < view.node_count());

    if (view != .javascript) return false;

    const kind = view.javascript.kind();

    if (kind != .function_expression) {
        if (kind != .generator_function) return false;
    }

    const unwrapped = support.unwrap_bound_expression(view);
    const parent = unwrapped.parent() orelse return true;

    assert(parent.index() < unwrapped.index());

    return switch (parent.javascript.kind()) {
        .assignment_expression,
        .assignment_pattern,
        .export_statement,
        .field_definition,
        .optional_parameter,
        .pair,
        .public_field_definition,
        .required_parameter,
        .variable_declarator,
        => false,
        else => true,
    };
}

fn dictated_by_the_other_side(
    context: *const Context,
    line: *MarkedLine,
    held: Function,
) bool {
    assert(held.view.span().end() <= context.source.len);

    if (context.conventions.pointer_boundary_markers.len == 0) return false;
    if (declared_in_a_foreign_block(context, held.view)) return true;

    const span = held.view.span();
    const parameters = held.parameters_span() orelse return false;
    const open = context.lexer_index_from(parameters.offset);
    const close = context.pairs.partner_of(open) orelse return false;
    if (context.tokens[close].end() > parameters.end()) return false;

    const body = if (held.body()) |found| found.span().offset else span.end();
    const first = context.lexer_index_from(context.line_span(context.line_of(span.offset)).offset);
    const last = context.lexer_index_from(body);

    assert(first <= open);
    assert(close < last);

    if (line.is_marked(context, .{ .first = first, .until = open })) return true;
    return holds_a_marker(context, context.tokens[close + 1 .. last]);
}

fn holds_a_marker(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len <= context.tokens.len);

    const markers = context.conventions.pointer_boundary_markers;

    assert(markers.len > 0);

    for (tokens) |token| {
        if (token.kind != .keyword) continue;
        if (scan.word_listed(markers, context.text(token))) return true;
    }

    return false;
}

fn declared_in_a_foreign_block(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    const token = context.lexer_index_from(function.span().offset);
    if (token >= context.tokens.len) return false;

    var frames = Frame.covering(context, token);

    for (0..context.front.node_count()) |_| {
        const covering = frames.next() orelse return false;

        assert(covering.frame.covers(token));

        if (opens_a_foreign_block(context, covering.frame.opening_line(context))) {
            return true;
        }
    }

    return false;
}

fn opens_a_foreign_block(context: *const Context, opening: []const u8) bool {
    assert(std.mem.findScalar(u8, opening, '\n') == null);

    const markers = context.conventions.pointer_boundary_markers;
    const trimmed = std.mem.trimStart(u8, opening, scan.ascii_whitespace);
    const word = leading_word(trimmed);

    assert(markers.len > 0);

    if (!std.mem.eql(u8, word, unsafe_word)) return scan.word_listed(markers, word);

    const rest = std.mem.trimStart(u8, trimmed[word.len..], scan.ascii_whitespace);

    return scan.word_listed(markers, leading_word(rest));
}

fn leading_word(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    for (text, 0..) |byte, index| {
        if (!is_identifier_part(byte)) return text[0..index];
    }

    return text;
}

fn callback_before_a_required(
    context: *const Context,
    aliases: *Aliases,
    function: Function,
) ?Span {
    assert(function.view.span().end() <= context.source.len);

    if (parameter_last_of(function)) |closing| {
        if (is_callback(context, aliases, function, closing)) return null;
    }

    var group: ?u32 = null;
    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;
        const is_first_of_group = parameter.group != group;

        group = parameter.group;

        if (!is_callback(context, aliases, function, parameter)) continue;

        if (has_required_after(context, aliases, function, &parameter, parameters)) {
            if (is_first_of_group) return parameter.span;
            return context.front_token(parameter.name.?).span();
        }
    }

    return null;
}

fn parameter_last_of(function: Function) ?Parameter {
    assert(function.view.span().end() <= std.math.maxInt(u32));

    var parameters = function.parameters();
    var last: ?Parameter = null;

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;

        last = parameter;
    }

    if (last) |held| assert(held.span.offset >= function.view.span().offset);

    return last;
}

fn has_required_after(
    context: *const Context,
    aliases: *Aliases,
    function: Function,
    callback: *const Parameter,
    parameters: View.Parameters,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(callback.span.end() <= context.source.len);

    const is_group_callable = invocation_of(context, function, callback.*) != .asserted;
    var following = parameters;

    for (0..parameter_count_max + 1) |_| {
        const parameter = following.next() orelse break;
        if (defaults_past_the_callback(context, parameter)) continue;
        if (shape.starred(context, parameter)) continue;

        if (parameter.group == callback.group) {
            if (is_group_callable) continue;
        } else {
            const is_paired = paired_to_the_callback(context, function, &.{
                .callback = callback.*,
                .parameter = parameter,
            });

            if (is_paired) continue;
        }

        if (is_callback(context, aliases, function, parameter)) continue;

        return true;
    }

    return false;
}

fn defaults_past_the_callback(context: *const Context, parameter: Parameter) bool {
    assert(parameter.span.end() <= context.source.len);

    const value = parameter.default orelse return false;

    assert(value.span().end() <= context.source.len);

    return switch (context.front.language) {
        .javascript, .typescript => false,
        .odin => std.mem.eql(
            u8,
            scan.trim_ascii(context.span_text(value.span())),
            odin_caller_location,
        ),
        else => true,
    };
}

fn paired_to_the_callback(
    context: *const Context,
    function: Function,
    options: *const struct { callback: Parameter, parameter: Parameter },
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(options.callback.span.offset < options.parameter.span.offset);
    assert(options.parameter.span.end() <= context.source.len);

    const spelled = options.parameter.type_span orelse return false;
    const typed = options.callback.type_span orelse return false;

    if (context.front.language == .typescript) {
        if (options.callback.type_of) |callback_type| {
            return paired_to_the_callback_script(context, callback_type, spelled);
        }
    }

    const signature = signature_of(context, function, typed);

    if (context.conventions.forward_references_are_strings) {
        return paired_to_the_callback_python(context, .{
            .signature = signature.head,
            .spelled = spelled,
        });
    }

    const group = argument_group(context, signature.head) orelse return false;

    const measure = spelled_from(context, .{
        .first = context.lexer_index_from(spelled.offset),
        .stop = context.lexer_index_from(spelled.end()),
    }) orelse return false;

    assert(group.first < group.last);
    assert(measure.end() <= spelled.end());

    if (!names_a_context(context, measure)) return false;

    var first = group.first + 1;

    for (0..parameter_count_max + 1) |_| {
        if (first >= group.last) return false;

        const last = context.pairs.argument_end(first, group);

        assert(last >= first);
        assert(last <= group.last);

        if (argument_type_of(context, .{ .first = first, .last = last })) |held| {
            if (argument_matches_context(context, function.view, &.{
                .argument = held,
                .owner = signature.owner,
                .parameter = measure,
            })) return true;
        }

        first = last + 1;
    }

    return false;
}

fn argument_matches_context(
    context: *const Context,
    function: View,
    pair: *const ContextPair,
) bool {
    assert(function.span().end() <= context.source.len);
    assert(pair.argument.end() <= context.source.len);
    assert(pair.parameter.end() <= context.source.len);

    if (shape.spelled_alike(context, .{
        .left = pair.argument,
        .right = pair.parameter,
    })) return true;

    if (context.front.language != .zig) return false;
    if (pair.owner == CallbackNames.owner_file) return false;

    return zig_context_pairs_in_container(context, function, pair);
}

fn zig_context_pairs_in_container(
    context: *const Context,
    function: View,
    pair: *const ContextPair,
) bool {
    assert(context.front.language == .zig);
    assert(function.span().end() <= context.source.len);
    assert(pair.owner < context.front.node_count());

    const argument = zig_tokens_slice(context, pair.argument);
    const parameter = zig_tokens_slice(context, pair.parameter);
    const shared = zig_shared_prefix_length(context, &.{ .left = argument, .right = parameter });
    const argument_rest = zig_skip_this_prefix(context, pair.owner, argument[shared..]);
    const parameter_rest = parameter[shared..];

    if (zig_qualified_matches(context, pair.owner, &.{
        .bare = argument_rest,
        .qualified = parameter_rest,
    })) return true;

    if (has_ancestor(function, pair.owner)) {
        if (zig_qualified_matches(context, pair.owner, &.{
            .bare = parameter_rest,
            .qualified = argument_rest,
        })) return true;
    }

    return false;
}

fn zig_tokens_slice(context: *const Context, span: Span) []const Token {
    assert(span.end() <= context.source.len);
    assert(context.front.language == .zig);

    return context.tokens_in(span);
}

fn zig_shared_prefix_length(
    context: *const Context,
    pair: *const struct { left: []const Token, right: []const Token },
) usize {
    assert(pair.left.len <= context.tokens.len);
    assert(pair.right.len <= context.tokens.len);

    var index: usize = 0;

    for (0..@min(pair.left.len, pair.right.len)) |_| {
        if (!Token.is_significant(pair.left[index].kind)) break;
        if (!Token.is_significant(pair.right[index].kind)) break;

        const text = context.text(pair.left[index]);
        if (!std.mem.eql(u8, text, context.text(pair.right[index]))) break;

        const prefix = pair.left[index].is_punctuation(.star) or
            std.mem.eql(u8, text, optional_marker) or
            scan.word_in(&zig_pointer_qualifiers, text);

        if (!prefix) break;

        index += 1;
    }

    assert(index <= pair.left.len);
    assert(index <= pair.right.len);

    return index;
}

fn zig_skip_this_prefix(
    context: *const Context,
    owner: u32,
    tokens: []const Token,
) []const Token {
    assert(owner < context.front.node_count());
    assert(tokens.len <= context.tokens.len);

    const first = zig_next_significant(tokens, 0) orelse return tokens;
    const text = context.text(tokens[first]);

    if (std.mem.eql(u8, text, zig_this_word)) {
        const open = zig_next_significant(tokens, first + 1) orelse return tokens;
        if (!tokens[open].is_punctuation(.paren_open)) return tokens;

        const close = zig_next_significant(tokens, open + 1) orelse return tokens;
        if (!tokens[close].is_punctuation(.paren_close)) return tokens;

        const dot = zig_next_significant(tokens, close + 1) orelse return tokens;
        if (!tokens[dot].is_punctuation(.dot)) return tokens;

        return tokens[dot + 1 ..];
    }

    if (tokens[first].kind != .identifier) return tokens;
    if (!owner_aliases_this(context, owner, text)) return tokens;

    const dot = zig_next_significant(tokens, first + 1) orelse return tokens;
    if (!tokens[dot].is_punctuation(.dot)) return tokens;

    return tokens[dot + 1 ..];
}

fn zig_qualified_matches(
    context: *const Context,
    owner: u32,
    options: *const struct { bare: []const Token, qualified: []const Token },
) bool {
    assert(owner < context.front.node_count());
    assert(options.qualified.len <= context.tokens.len);
    assert(options.bare.len <= context.tokens.len);

    const bare_span = zig_significant_span(options.bare) orelse return false;
    var segments: [pointer_prefix_count_max][]const u8 = undefined;
    var count: u32 = 0;
    var cursor: usize = 0;

    for (0..pointer_prefix_count_max) |_| {
        const name_at = zig_next_significant(options.qualified, cursor) orelse return false;
        if (options.qualified[name_at].kind != .identifier) return false;

        const dot = zig_next_significant(options.qualified, name_at + 1) orelse return false;
        if (!options.qualified[dot].is_punctuation(.dot)) return false;

        segments[count] = context.text(options.qualified[name_at]);
        count += 1;
        cursor = dot + 1;

        if (!zig_container_chain_matches(context, owner, segments[0..count])) continue;

        const rest_span = zig_significant_span(options.qualified[cursor..]) orelse return false;

        if (shape.spelled_alike(context, .{ .left = rest_span, .right = bare_span })) {
            return true;
        }
    }

    return false;
}

fn zig_container_chain_matches(
    context: *const Context,
    owner: u32,
    segments: []const []const u8,
) bool {
    assert(owner < context.front.node_count());
    assert(segments.len > 0);

    var container: ?View = context.view(owner);
    var step = segments.len;

    for (0..segments.len) |_| {
        step -= 1;

        const held = container orelse return false;
        if (held.category() != .@"struct") return false;
        if (!zig_container_matches_segment(context, held, segments[step])) return false;

        container = held.ancestor_of(.@"struct");
    }

    return true;
}

fn zig_container_matches_segment(
    context: *const Context,
    container: View,
    segment: []const u8,
) bool {
    assert(container.category() == .@"struct");
    assert(segment.len > 0);

    if (zig_container_name(context, container)) |named| {
        if (std.mem.eql(u8, named, segment)) return true;
    }

    return owner_aliases_this(context, container.index(), segment);
}

fn zig_next_significant(tokens: []const Token, from: usize) ?usize {
    assert(from <= tokens.len);

    for (tokens[from..], from..) |token, index| {
        if (Token.is_significant(token.kind)) {
            assert(index >= from);

            return index;
        }
    }

    return null;
}

fn zig_significant_span(tokens: []const Token) ?Span {
    assert(tokens.len <= std.math.maxInt(u32));

    var first: ?Token = null;
    var last: ?Token = null;

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (first == null) first = token;

        last = token;
    }

    const opened = first orelse return null;
    const closed = last.?;

    assert(closed.end() >= opened.offset);

    return .between(.{ .start = opened.offset, .stop = closed.end() });
}

fn paired_to_the_callback_python(
    context: *const Context,
    options: struct { signature: Span, spelled: Span },
) bool {
    assert(options.signature.end() <= context.source.len);
    assert(options.spelled.end() <= context.source.len);

    const measure = scan.trim_ascii(context.span_text(options.spelled));
    if (!names_a_context_text(context, measure)) return false;

    const list = python_argument_list(context.span_text(options.signature)) orelse return false;

    assert(list.len <= options.signature.length);

    var cursor: usize = 0;

    for (0..parameter_count_max + 1) |_| {
        if (cursor >= list.len) return false;

        const end = python_argument_end(list, cursor);

        assert(end >= cursor);
        assert(end <= list.len);

        const held = scan.trim_ascii(list[cursor..end]);

        if (held.len > 0) {
            if (python_types_alike(&.{ .left = held, .right = measure })) return true;
        }

        cursor = end + 1;
    }

    return false;
}

fn names_a_context_text(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);

    var pointee: ?[]const u8 = null;
    var index: usize = 0;

    for (0..text.len + 1) |_| {
        if (index >= text.len) break;

        if (text[index] == '#') {
            const rest = text[index..];

            index += std.mem.findScalar(u8, rest, '\n') orelse rest.len;

            continue;
        }

        if (!is_identifier_part(text[index])) {
            index += 1;

            continue;
        }

        const start = index;
        const numeric = std.ascii.isDigit(text[start]);

        for (text[start..]) |byte| {
            if (!is_identifier_part(byte)) break;

            index += 1;
        }

        if (numeric) continue;

        const word = text[start..index];
        if (!scan.word_in(&python_non_context_words, word)) pointee = word;
    }

    const name = pointee orelse return false;

    assert(name.len > 0);

    if (scan.word_in(&opaque_types, name)) return true;
    if (scan.word_in(&text_types, name)) return false;
    return !support.is_primitive_type(context, name);
}

fn python_argument_list(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var index: usize = 0;

    for (0..text.len + 1) |_| {
        if (index >= text.len) return null;

        if (text[index] == '#') {
            const rest = text[index..];

            index += std.mem.findScalar(u8, rest, '\n') orelse rest.len;

            continue;
        }

        if (text[index] != '[') {
            index += 1;

            continue;
        }

        const inner = python_next_code_byte(text, index + 1) orelse return null;

        if (text[inner] == '[') {
            const close = python_bracket_close(text, inner) orelse return null;

            assert(close > inner);

            return text[inner + 1 .. close];
        }

        index += 1;
    }

    return null;
}

fn python_next_code_byte(text: []const u8, start: usize) ?usize {
    assert(start <= text.len);
    assert(text.len <= std.math.maxInt(u32));

    var index = start;

    for (0..text.len - start + 1) |_| {
        if (index >= text.len) return null;

        const byte = text[index];

        if (byte == '#') {
            const rest = text[index..];

            index += std.mem.findScalar(u8, rest, '\n') orelse rest.len;

            continue;
        }

        const ignorable = switch (byte) {
            ' ', '\t', '\n', '\r', '"', '\'' => true,
            else => false,
        };

        if (ignorable) {
            index += 1;

            continue;
        }

        assert(index >= start);
        assert(index < text.len);

        return index;
    }

    return null;
}

fn python_bracket_close(text: []const u8, open: usize) ?usize {
    assert(open < text.len);
    assert(text[open] == '[');

    var depth: u32 = 0;
    var index = open;

    for (0..text.len - open + 1) |_| {
        if (index >= text.len) return null;

        const byte = text[index];

        if (byte == '#') {
            const rest = text[index..];

            index += std.mem.findScalar(u8, rest, '\n') orelse rest.len;

            continue;
        }

        switch (byte) {
            '(', '[' => depth += 1,
            ')', ']' => {
                depth -|= 1;

                if (depth == 0) {
                    assert(index > open);
                    assert(index < text.len);

                    return index;
                }
            },
            else => {},
        }

        index += 1;
    }

    return null;
}

fn python_argument_end(list: []const u8, start: usize) usize {
    assert(start < list.len);
    assert(list.len <= std.math.maxInt(u32));

    var depth: u32 = 0;
    var index = start;

    for (0..list.len - start + 1) |_| {
        if (index >= list.len) return list.len;

        const byte = list[index];

        if (byte == '#') {
            const rest = list[index..];

            index += std.mem.findScalar(u8, rest, '\n') orelse rest.len;

            continue;
        }

        switch (byte) {
            '(', '[' => depth += 1,
            ')', ']' => depth -|= 1,
            ',' => if (depth == 0) {
                assert(index >= start);
                assert(index < list.len);

                return index;
            },
            else => {},
        }

        index += 1;
    }

    return list.len;
}

fn python_types_alike(options: *const struct { left: []const u8, right: []const u8 }) bool {
    assert(options.left.len > 0);
    assert(options.right.len > 0);

    var first: PythonSpelling = .of(options.left);
    var second: PythonSpelling = .of(options.right);
    const steps = 2 * @max(options.left.len, options.right.len) + 1;

    for (0..steps) |_| {
        const byte = first.next();
        const other = second.next();

        if (byte == null) return other == null;
        if (other == null) return false;
        if (byte.? != other.?) return false;
    }

    unreachable;
}

fn unquote_python(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(text);

    assert(trimmed.len <= text.len);

    if (trimmed.len < 2) return trimmed;

    switch (trimmed[0]) {
        '"', '\'' => {},
        else => return trimmed,
    }

    if (trimmed[trimmed.len - 1] != trimmed[0]) return trimmed;

    const inner = trimmed[1 .. trimmed.len - 1];
    if (std.mem.findScalar(u8, inner, trimmed[0]) != null) return trimmed;
    return scan.trim_ascii(inner);
}

fn signature_of(context: *const Context, function: Function, typed: Span) Aliases.Resolved {
    assert(typed.end() <= context.source.len);
    assert(function.view.index() < context.front.node_count());

    const inline_result: Aliases.Resolved = .{
        .container = null,
        .head = typed,
        .owner = CallbackNames.owner_file,
    };

    var text = scan.trim_ascii(context.span_text(typed));

    if (context.conventions.forward_references_are_strings) text = unquote_python(text);
    if (context.front.language == .zig) text = strip_zig_prefixes(text);
    if (text.len == 0) return inline_result;

    if (alias_resolved(context, function.view, text)) |resolved| {
        assert(resolved.head.end() <= context.source.len);

        return resolved;
    }

    if (!context.conventions.forward_references_are_strings) return inline_result;

    var names = support.referenced_names(context, text);

    for (0..text.len + 1) |_| {
        const name = names.next() orelse return inline_result;

        if (alias_resolved(context, function.view, name)) |resolved| {
            assert(resolved.head.end() <= context.source.len);

            return resolved;
        }
    }

    return inline_result;
}

fn paired_to_the_callback_script(
    context: *const Context,
    callback_type: View,
    spelled: Span,
) bool {
    assert(context.front.language == .typescript);
    assert(callback_type == .javascript);
    assert(spelled.end() <= context.source.len);

    const measure = spelled_from(context, .{
        .first = context.lexer_index_from(spelled.offset),
        .stop = context.lexer_index_from(spelled.end()),
    }) orelse return false;

    if (!names_a_context(context, measure)) return false;

    var stack: [script_type_work_max]ScriptTypeWork = undefined;
    var count: u32 = 1;

    stack[0] = .{ .depth = 0, .node = callback_type, .subst = .empty };

    for (0..script_type_work_max * 2) |_| {
        if (count == 0) return false;

        count -= 1;

        const item = stack[count];

        switch (item.node.javascript.kind()) {
            .constructor_type, .function_type => {
                if (script_function_type_matches(context, item.node, &item.subst, measure)) {
                    return true;
                }

                continue;
            },
            else => {},
        }

        script_push_pairing_step(context, &stack, &count, &item);
    }

    return false;
}

fn script_push_pairing_step(
    context: *const Context,
    stack: *[script_type_work_max]ScriptTypeWork,
    count: *u32,
    item: *const ScriptTypeWork,
) void {
    assert(item.node == .javascript);
    assert(count.* <= script_type_work_max);

    switch (item.node.javascript.kind()) {
        .optional_type, .parenthesized_type, .readonly_type => {
            const inner = item.node.child_first() orelse return;

            script_push_work(stack, count, &.{
                .depth = item.depth,
                .node = inner,
                .subst = item.subst,
            });
        },
        .intersection_type, .union_type => {
            var children = item.node.children();

            for (0..children.remaining) |_| {
                const child = children.next() orelse break;

                script_push_work(stack, count, &.{
                    .depth = item.depth,
                    .node = child,
                    .subst = item.subst,
                });
            }
        },
        .type_identifier => {
            if (item.depth >= script_type_alias_depth_max) return;

            const name = context.span_text(item.node.span());
            const alias = script_find_type_alias(context, name) orelse return;
            const rhs = script_type_alias_rhs(alias) orelse return;

            script_push_work(stack, count, &.{
                .depth = item.depth + 1,
                .node = rhs,
                .subst = .empty,
            });
        },
        .generic_type => script_push_generic_alias(context, stack, count, item),
        else => {},
    }
}

fn script_push_generic_alias(
    context: *const Context,
    stack: *[script_type_work_max]ScriptTypeWork,
    count: *u32,
    item: *const ScriptTypeWork,
) void {
    assert(item.node == .javascript);
    assert(item.node.javascript.kind() == .generic_type);

    if (item.depth >= script_type_alias_depth_max) return;

    const head = item.node.javascript.child_first() orelse return;
    if (head.kind() != .type_identifier) return;

    const alias = script_find_type_alias(context, context.span_text(head.span())) orelse return;
    const rhs = script_type_alias_rhs(alias) orelse return;

    const subst_next = script_build_type_subst(
        context,
        &.{ .alias = alias, .generic = item.node },
        &item.subst,
    );

    script_push_work(stack, count, &.{
        .depth = item.depth + 1,
        .node = rhs,
        .subst = subst_next,
    });
}

fn script_push_work(
    stack: *[script_type_work_max]ScriptTypeWork,
    count: *u32,
    work: *const ScriptTypeWork,
) void {
    assert(count.* <= script_type_work_max);
    assert(work.node == .javascript);

    if (count.* >= script_type_work_max) return;

    stack[count.*] = work.*;
    count.* += 1;
}

fn script_find_type_alias(context: *const Context, name: []const u8) ?View {
    assert(context.front.language == .typescript);
    assert(name.len > 0);

    var declarations = context.nodes().nodes_of(&.{ .category = .declaration, .name = name });

    for (0..context.front.nodes_of(.declaration).len) |_| {
        const declaration = declarations.next() orelse break;
        if (declaration.javascript.kind() != .type_alias_declaration) continue;

        const ident = declaration.javascript.child_first_of(.type_identifier) orelse continue;
        if (std.mem.eql(u8, context.span_text(ident.span()), name)) return declaration;
    }

    return null;
}

fn script_type_alias_rhs(alias: View) ?View {
    assert(alias == .javascript);
    assert(alias.javascript.kind() == .type_alias_declaration);

    const last = alias.children().last() orelse return null;

    switch (last.javascript.kind()) {
        .type_identifier, .type_parameters => {
            var children = alias.children();
            var seen: u32 = 0;

            for (0..children.remaining) |_| {
                _ = children.next() orelse break;

                seen += 1;
            }

            if (seen <= 1) return null;
            if (last.javascript.kind() == .type_parameters) return null;
            return last;
        },
        else => return last,
    }
}

fn script_build_type_subst(
    context: *const Context,
    options: *const struct { alias: View, generic: View },
    outer: *const ScriptTypeSubst,
) ScriptTypeSubst {
    assert(options.alias == .javascript);
    assert(options.generic == .javascript);

    var result: ScriptTypeSubst = .empty;

    const type_parameters = options.alias.javascript.child_first_of(
        .type_parameters,
    ) orelse return result;

    const type_arguments = options.generic.javascript.child_first_of(
        .type_arguments,
    ) orelse return result;

    var parameters = type_parameters.children_of(.type_parameter);
    var arguments = type_arguments.children();

    for (0..script_type_subst_max) |_| {
        const parameter = parameters.next() orelse break;
        const argument = arguments.next() orelse break;
        const ident = parameter.child_first_of(.type_identifier) orelse continue;
        const parameter_name = context.span_text(ident.span());
        const argument_span = if (argument.kind() == .type_identifier)
            outer.lookup(context.span_text(argument.span())) orelse argument.span()
        else
            argument.span();

        result.parameters[result.count] = parameter_name;
        result.arguments[result.count] = argument_span;
        result.count += 1;
    }

    return result;
}

fn script_function_type_matches(
    context: *const Context,
    function_type: View,
    subst: *const ScriptTypeSubst,
    measure: Span,
) bool {
    assert(function_type == .javascript);
    assert(function_type.category() == .type);
    assert(measure.end() <= context.source.len);

    const formal = function_type.javascript.child_first_of(.formal_parameters) orelse return false;
    var parameters = formal.children();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;
        const annotation = parameter.child_first_of(.type_annotation) orelse continue;
        const typed = annotation.child_first() orelse continue;

        const argument_span = spelled_from(context, .{
            .first = context.lexer_index_from(typed.span().offset),
            .stop = context.lexer_index_from(typed.span().end()),
        }) orelse continue;

        if (shape.spelled_alike(context, .{ .left = argument_span, .right = measure })) return true;

        if (typed.kind() == .type_identifier) {
            if (subst.lookup(context.span_text(typed.span()))) |mapped| {
                if (shape.spelled_alike(context, .{ .left = mapped, .right = measure })) {
                    return true;
                }
            }
        }
    }

    return false;
}

fn names_a_context(context: *const Context, spelled: Span) bool {
    assert(spelled.end() <= context.source.len);

    var pointee: ?Token = null;

    for (context.tokens_in(spelled)) |token| {
        if (token.kind == .identifier) {
            pointee = token;

            continue;
        }

        if (token.kind == .keyword) {
            if (support.is_primitive_type(context, context.text(token))) pointee = token;
        }
    }

    const held = pointee orelse return false;
    const name = context.text(held);

    assert(name.len > 0);

    if (scan.word_in(&opaque_types, name)) return true;
    if (scan.word_in(&text_types, name)) return false;
    return !support.is_primitive_type(context, name);
}

fn argument_group(context: *const Context, signature: Span) ?Range {
    assert(signature.end() <= context.source.len);

    const start = context.lexer_index_from(signature.offset);
    const stop = context.lexer_index_from(signature.end());

    assert(start <= stop);

    if (context.front.language == .zig) {
        return zig_argument_group(context, .{ .start = start, .stop = stop });
    }

    for (context.tokens[start..stop], start..) |token, position| {
        const index: u32 = @intCast(position);
        if (!token.opens_a_group()) continue;

        if (token.is_punctuation(.paren_open)) {
            return group_from(context, .{ .open = index, .stop = stop });
        }

        const inner = inner_list_of(context, index) orelse return null;

        return group_from(context, .{ .open = inner, .stop = stop });
    }

    return null;
}

fn zig_argument_group(context: *const Context, options: struct { start: u32, stop: u32 }) ?Range {
    assert(options.start <= options.stop);
    assert(options.stop <= context.tokens.len);

    var cursor = options.start;

    for (0..options.stop - options.start) |_| {
        if (cursor >= options.stop) return null;

        const token = context.tokens[cursor];

        if (token.opens_a_group_or_block()) {
            const close = context.pairs.partner_of(cursor) orelse return null;
            if (close >= options.stop) return null;

            cursor = close + 1;

            continue;
        }

        if (token.kind == .keyword) {
            if (std.mem.eql(u8, context.text(token), zig_fn_word)) {
                const open = context.significant_after(cursor) orelse return null;
                if (open >= options.stop) return null;
                if (!context.tokens[open].is_punctuation(.paren_open)) return null;
                return group_from(context, .{ .open = open, .stop = options.stop });
            }
        }

        cursor += 1;
    }

    return null;
}

fn group_from(context: *const Context, options: struct { open: u32, stop: u32 }) ?Range {
    assert(options.open < options.stop);
    assert(options.stop <= context.tokens.len);

    const close = context.pairs.partner_of(options.open) orelse return null;
    if (close >= options.stop) return null;

    assert(close > options.open);

    return .{ .first = options.open, .last = close };
}

fn inner_list_of(context: *const Context, bracket: u32) ?u32 {
    assert(bracket < context.tokens.len);
    assert(context.tokens[bracket].is_punctuation(.bracket_open));

    const inner = context.significant_after(bracket) orelse return null;
    if (!context.tokens[inner].is_punctuation(.bracket_open)) return null;

    assert(inner > bracket);

    return inner;
}

fn argument_type_of(context: *const Context, argument: Range) ?Span {
    assert(argument.first <= argument.last);
    assert(argument.last < context.tokens.len);

    const depth = context.pairs.depth_of(argument.first);
    var first = argument.first;

    for (context.tokens[argument.first..argument.last], argument.first..) |token, position| {
        if (!token.is_punctuation(.colon)) continue;
        if (context.is_path_separator(token)) continue;
        if (context.pairs.depth_of(@intCast(position)) != depth) continue;

        first = @intCast(position + 1);

        break;
    }

    if (first == argument.first) {
        if (context.conventions.declarations_spell_types_after_names) {
            first = past_a_name(context, argument);
        }
    }

    assert(first <= argument.last);

    return spelled_from(context, .{ .first = first, .stop = argument.last });
}

fn past_a_name(context: *const Context, argument: Range) u32 {
    assert(argument.first <= argument.last);

    const name = context.tokens[argument.first];
    if (name.kind != .identifier) return argument.first;

    const next = context.significant_after(argument.first) orelse return argument.first;
    if (next >= argument.last) return argument.first;
    if (context.tokens[next].is_punctuation(.dot)) return argument.first;

    assert(next > argument.first);

    return next;
}

fn spelled_from(context: *const Context, options: struct { first: u32, stop: u32 }) ?Span {
    assert(options.first <= options.stop);
    assert(options.stop <= context.tokens.len);

    var opened: ?Token = null;
    var closed: ?Token = null;

    for (context.tokens[options.first..options.stop]) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (opened == null) {
            if (std.mem.eql(u8, context.text(token), optional_marker)) continue;

            opened = token;
        }

        closed = token;
    }

    const first = opened orelse return null;
    const last = closed.?;

    assert(last.end() >= first.offset);

    return .between(.{ .start = first.offset, .stop = last.end() });
}

fn is_callback(
    context: *const Context,
    aliases: *Aliases,
    function: Function,
    parameter: Parameter,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    if (shape.preceded_by(context, parameter, comptime_word)) return false;
    if (is_receiver(context, parameter)) return false;
    if (dictated_first_parameter(context, function, parameter)) return false;

    if (parameter.default) |value| {
        switch (value.category()) {
            .function, .lambda => return true,
            else => {},
        }
    }

    if (parameter.type_span) |spelled| {
        const text = scan.trim_ascii(context.span_text(spelled));

        assert(text.len <= spelled.length);

        if (scan.word_listed(&type_names, text)) return false;

        const script = js_parameters.is_javascript(context);

        if (script) {
            if (aliases.names_a_script_callback(context, function, parameter)) return true;
        } else {
            if (support.names_a_callback_type(context, text)) return true;
        }

        if (support.spells_a_sequence(text)) return false;

        if (!script) {
            if (callable_type_parameter(context, function, text)) return true;
        }

        if (names_a_class_type(context, text)) return false;
        if (is_non_callable_primitive(context, text)) return false;
    }

    const name = parameter.name orelse return false;
    const text = context.front_text(name);

    assert(text.len > 0);

    if (names_a_class(context, text)) return false;
    if (used_as_a_class(context, function, text)) return false;
    return invocation_of(context, function, parameter) != null;
}

fn is_non_callable_primitive(context: *const Context, spelled: []const u8) bool {
    assert(spelled.len <= context.source.len);

    var members = support.referenced_names(context, spelled);
    var seen: u32 = 0;

    for (0..32) |_| {
        const name = members.next() orelse break;
        if (std.mem.eql(u8, name, "None")) continue;
        if (std.mem.eql(u8, name, "null")) continue;
        if (std.mem.eql(u8, name, "undefined")) continue;

        seen += 1;

        if (scan.word_in(&opaque_types, name)) return false;
        if (std.mem.eql(u8, name, "anytype")) return false;
        if (!support.is_primitive_type(context, name)) return false;
    }

    return seen > 0;
}

fn invocation_of(
    context: *const Context,
    function: Function,
    parameter: Parameter,
) ?Invocation {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    const body = function.body() orelse return null;
    const parameter_token = parameter.name orelse return null;
    const text = context.front_text(parameter_token);
    const parameter_offset = context.front_token(parameter_token).offset;
    var calls = support.calls_within(context, body.span());

    if (function.view == .javascript) {
        for (0..calls.remaining) |_| {
            const call = calls.next() orelse break;
            if (call.javascript.kind() == .new_expression) continue;

            const held = call.as_call() orelse continue;
            const raw_callee = held.callee() orelse continue;
            const callee = script_unwrap_callee(raw_callee);
            if (callee.javascript.kind() != .identifier_node) continue;
            if (!std.mem.eql(u8, callee.text(context.source), text)) continue;
            if (script_binds_parameter(context, callee.span(), parameter_offset)) return .direct;
        }

        return null;
    }

    const parameter_scope = parameter_scope_of(context, parameter_offset);

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const held = call.as_call() orelse continue;

        if (zig_builtin_invokes(context, held, text, parameter_offset, parameter_scope)) {
            return .direct;
        }

        const raw_callee = held.callee() orelse continue;
        const unwrapped = unwrap_non_script_callee(raw_callee);
        const callee = unwrapped.view;
        if (callee.category() != .name) continue;
        if (!std.mem.eql(u8, callee.text(context.source), text)) continue;

        if (unwrapped.invocation == .direct) {
            if (!callee_called_directly(context, callee)) continue;
        }

        if (binds_parameter(context, callee.span(), parameter_offset, parameter_scope)) {
            return unwrapped.invocation;
        }
    }

    return null;
}

fn unwrap_non_script_callee(callee: View) UnwrappedCallee {
    assert(callee != .javascript);
    assert(callee.index() < callee.node_count());

    var unwrapped: UnwrappedCallee = .{ .invocation = .direct, .view = callee };

    for (0..script_unwrap_depth_max) |_| {
        const operand = unwrapped.view.child_first() orelse break;

        switch (assertion_layer_of(unwrapped.view)) {
            .asserted => unwrapped = .{ .invocation = .asserted, .view = operand },
            .grouped => unwrapped.view = operand,
            .none => break,
        }
    }

    return unwrapped;
}

fn assertion_layer_of(callee: View) enum { asserted, grouped, none } {
    assert(callee.index() < callee.node_count());

    return switch (callee) {
        .go => |view| switch (view.kind()) {
            .paren_expr => .grouped,
            .type_assert_expr => .asserted,
            else => .none,
        },
        .odin => |view| switch (view.kind()) {
            .member_expression => if (view.child_first_of(.cast_expression) == null)
                .none
            else
                .asserted,
            .parenthesized_expression => .grouped,
            else => .none,
        },
        else => .none,
    };
}

fn callee_called_directly(context: *const Context, callee: View) bool {
    assert(callee.span().end() <= context.source.len);

    const start = context.lexer_index_from(callee.span().offset);

    assert(start <= context.tokens.len);

    if (start > 0) {
        if (context.tokens[start - 1].is_punctuation(.dot)) return false;
    }

    const after = context.lexer_index_from(callee.span().end());

    assert(after <= context.tokens.len);

    if (after >= context.tokens.len) return false;
    return context.tokens[after].is_punctuation(.paren_open);
}

fn zig_builtin_invokes(
    context: *const Context,
    call: scylla.View.Call,
    text: []const u8,
    parameter_offset: u32,
    parameter_scope: ?u32,
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(text.len > 0);
    assert(parameter_offset < context.source.len);

    if (call.view != .zig) return false;

    const named = call.name_token() orelse return false;
    if (!std.mem.eql(u8, context.front_text(named), "@call")) return false;

    var arguments = call.arguments();
    _ = arguments.next() orelse return false;
    const function_argument = arguments.next() orelse return false;
    if (function_argument.category() != .name) return false;
    if (!std.mem.eql(u8, function_argument.text(context.source), text)) return false;

    return binds_parameter(context, function_argument.span(), parameter_offset, parameter_scope);
}

fn parameter_scope_of(context: *const Context, parameter_offset: u32) ?u32 {
    assert(parameter_offset < context.source.len);

    const bindings = context.front.bindings();
    if (bindings == .empty) return null;

    var declared = context.names().bindings_at(parameter_offset);

    for (0..bindings.count()) |_| {
        const held = bindings.at(declared.next() orelse return null);
        if (held.name.offset == parameter_offset) return held.scope;
    }

    return null;
}

fn binds_parameter(
    context: *const Context,
    span: Span,
    parameter_offset: u32,
    parameter_scope: ?u32,
) bool {
    assert(span.end() <= context.source.len);
    assert(parameter_offset < context.source.len);

    const bindings = context.front.bindings();
    if (bindings == .empty) return true;

    const reference_index = bindings.reference_bound_named(
        span,
    ) orelse return parameter_scope == null;

    const bound = bindings.at(bindings.reference_at(reference_index).resolution.bound);

    if (context.front.language == .python) {
        if (parameter_scope) |scope| return bound.scope == scope;
        return bound.name.offset == parameter_offset;
    }

    return bound.name.offset == parameter_offset;
}

fn script_unwrap_callee(callee: View) View {
    assert(callee == .javascript);
    assert(callee.index() < callee.node_count());

    var current = callee;

    for (0..script_unwrap_depth_max) |_| {
        const inner: ?View = switch (current.javascript.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current.child_first(),
            .type_assertion => if (current.javascript.child_at(1)) |child|
                .{ .javascript = child }
            else
                null,
            else => return current,
        };

        current = inner orelse return current;
    }

    return current;
}

fn script_binds_parameter(context: *const Context, span: Span, parameter_offset: u32) bool {
    assert(span.end() <= context.source.len);
    assert(parameter_offset < context.source.len);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(span) orelse return false;

    return switch (bindings.reference_at(reference_index).resolution) {
        .bound => |binding_index| bindings.at(binding_index).name.offset == parameter_offset,
        .builtin, .external, .maybe, .unresolved => false,
    };
}

fn is_receiver(context: *const Context, parameter: Parameter) bool {
    assert(parameter.span.end() <= context.source.len);

    if (support.is_typescript_this_parameter(parameter)) return true;

    const named = parameter.name orelse return false;
    const spelled = context.front_text(named);

    assert(spelled.len > 0);

    if (std.mem.eql(u8, spelled, receiver_word)) return true;
    return scan.word_listed(context.conventions.receiver_names, spelled);
}

fn dictated_first_parameter(
    context: *const Context,
    function: Function,
    parameter: Parameter,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    if (context.front.language != .python) return false;
    if (!is_first_non_receiver(context, function, parameter)) return false;
    if (has_decorator_named(context, function.view, composite_decorator)) return true;
    return is_execute_wrapper(context, function);
}

fn is_first_non_receiver(
    context: *const Context,
    function: Function,
    parameter: Parameter,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    var parameters = function.parameters();
    var first = true;

    for (0..parameter_count_max + 1) |_| {
        const held = parameters.next() orelse return false;

        if (first) {
            first = false;

            if (is_receiver(context, held)) continue;
        }

        return held.span.offset == parameter.span.offset;
    }

    return false;
}

fn is_execute_wrapper(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(context.front.language == .python);

    var parameters = function.parameters();
    var position: u32 = 0;
    var skipped_receiver = false;

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;

        if (position == 0) {
            if (!skipped_receiver) {
                if (is_receiver(context, parameter)) {
                    skipped_receiver = true;

                    continue;
                }
            }
        }

        if (position <= execute_wrapper_tail.len) {
            if (shape.starred(context, parameter)) return false;

            if (position == 0) {
                if (parameter.name == null) return false;
            } else {
                const named = parameter.name orelse return false;
                const bare = std.mem.trimStart(u8, context.front_text(named), "_");
                if (!std.mem.eql(u8, bare, execute_wrapper_tail[position - 1])) return false;
            }

            position += 1;

            continue;
        }

        if (parameter.default == null) {
            if (!shape.starred(context, parameter)) return false;
        }
    }

    return position == execute_wrapper_tail.len + 1;
}

fn pytest_injected(context: *const Context, function: View, held: Function) bool {
    assert(function.span().end() <= context.source.len);
    assert(held.view.index() == function.index());

    if (context.front.language != .python) return false;
    if (function.category() != .function) return false;
    if (has_pytest_decorator(context, function)) return true;

    const named = held.name_token() orelse return false;
    if (!is_pytest_function_name(context.front_text(named))) return false;

    const parent = function.parent() orelse return false;
    if (parent.category() == .file) return true;
    if (parent.category() != .block) return false;

    const class = parent.parent() orelse return false;
    if (class.category() != .@"struct") return false;
    if (is_pytest_file(context.path)) return true;
    return is_pytest_class(context, class);
}

fn is_pytest_function_name(name: []const u8) bool {
    assert(name.len > 0);
    assert(python_test_prefix.len > 0);

    if (name.len <= python_test_prefix.len) return false;
    if (!std.mem.startsWith(u8, name, python_test_prefix)) return false;
    return !std.ascii.isLower(name[python_test_prefix.len]);
}

fn is_pytest_file(path: []const u8) bool {
    assert(path.len <= std.math.maxInt(u32));

    const file = scylla.path.file_name(path);

    assert(file.len <= path.len);

    if (!std.mem.endsWith(u8, file, python_file_extension)) return false;
    if (std.mem.startsWith(u8, file, python_test_file_prefix)) return true;
    return std.mem.endsWith(u8, file, python_test_file_suffix);
}

fn is_pytest_class(context: *const Context, class: View) bool {
    assert(class.category() == .@"struct");
    assert(class.span().end() <= context.source.len);

    if (has_pytest_decorator(context, class)) return true;

    const container = class.as_container() orelse return false;

    if (container.name_token()) |named| {
        const name = context.front_text(named);

        if (std.mem.startsWith(u8, name, python_test_class_prefix)) {
            if (name.len == python_test_class_prefix.len) return true;
            if (!std.ascii.isLower(name[python_test_class_prefix.len])) return true;
        }
    }

    var bases = container.bases();

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse return false;
        const text = scan.trim_ascii(base.text(context.source));
        const dot = std.mem.findScalarLast(u8, text, '.');
        const name = if (dot) |index| text[index + 1 ..] else text;
        if (std.mem.endsWith(u8, name, test_case_suffix)) return true;
    }

    return false;
}

fn has_decorator_named(context: *const Context, view: View, wanted: []const u8) bool {
    assert(view.span().end() <= context.source.len);
    assert(wanted.len > 0);

    if (view.category() != .function) return false;

    var decorators = view.attributes_before();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        const dotted = decorator_path(context, decorator);
        if (std.mem.eql(u8, segment_last(dotted), wanted)) return true;
    }

    return false;
}

fn has_pytest_decorator(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);
    assert(view.index() < context.front.node_count());

    var decorators = view.attributes_before();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        if (is_pytest_decorator(context, decorator)) return true;
    }

    return false;
}

fn is_pytest_decorator(context: *const Context, decorator: View) bool {
    assert(decorator.category() == .attribute);
    assert(decorator.span().end() <= context.source.len);

    const dotted = decorator_path(context, decorator);
    const leaf = segment_last(dotted);

    if (scan.word_in(&pytest_decorator_names, leaf)) return true;
    if (std.mem.startsWith(u8, dotted, pytest_mark_prefix)) return true;
    return scan.find(&.{ .haystack = dotted, .needle = pytest_mark_infix }) != null;
}

fn decorator_path(context: *const Context, decorator: View) []const u8 {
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

fn used_as_a_class(context: *const Context, function: Function, name: []const u8) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    if (context.front.language != .python) return false;

    const body = function.body() orelse return false;
    if (reads_a_class_attribute(context, body.span(), name)) return true;
    return tested_as_a_class(context, body.span(), name);
}

fn reads_a_class_attribute(context: *const Context, span: Span, name: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens;
    const start = context.lexer_index_from(span.offset);
    const stop = context.lexer_index_from(span.end());

    assert(start <= stop);

    for (tokens[start..stop], start..) |token, position| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;

        const index: u32 = @intCast(position);

        if (context.significant_before(index)) |before| {
            if (tokens[before].is_punctuation(.dot)) continue;
        }

        const dot = context.significant_after(index) orelse continue;
        if (dot >= stop) continue;
        if (!tokens[dot].is_punctuation(.dot)) continue;

        const member = context.significant_after(dot) orelse continue;
        if (member >= stop) continue;
        if (tokens[member].kind != .identifier) continue;
        if (scan.word_in(&class_attributes, context.text(tokens[member]))) return true;
    }

    return false;
}

fn tested_as_a_class(context: *const Context, span: Span, name: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(name.len > 0);

    var calls = support.calls_within(context, span);

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const held = call.as_call() orelse continue;
        const callee = held.callee() orelse continue;
        if (callee.category() != .name) continue;

        const callee_name = callee.text(context.source);
        var arguments = held.arguments();

        if (std.mem.eql(u8, callee_name, issubclass_word)) {
            const first = arguments.next() orelse continue;
            if (names_the_argument(context, first, name)) return true;

            const second = arguments.next() orelse continue;
            if (names_the_argument(context, second, name)) return true;

            continue;
        }

        if (std.mem.eql(u8, callee_name, isinstance_word)) {
            _ = arguments.next() orelse continue;

            const second = arguments.next() orelse continue;
            if (names_the_argument(context, second, name)) return true;
        }
    }

    return false;
}

fn names_the_argument(context: *const Context, argument: View, name: []const u8) bool {
    assert(argument.span().end() <= context.source.len);
    assert(name.len > 0);

    if (argument.category() != .name) return false;
    return std.mem.eql(u8, argument.text(context.source), name);
}

fn callable_type_parameter(context: *const Context, function: Function, text: []const u8) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(text.len <= context.source.len);

    if (names_a_type_parameter(context, text)) {
        assert(text.len > 0);
        assert(is_identifier_part(text[text.len - 1]));

        if (bounded_as_a_function(context, function, text)) return true;
    }

    const bare = if (context.front.language == .zig) strip_zig_prefixes(text) else text;
    if (bare.len == 0) return false;

    if (context.front.language == .zig) {
        if (std.mem.startsWith(u8, bare, this_dot)) {
            return aliases_a_function(context, function.view, bare);
        }
    }

    var names = support.referenced_names(context, bare);

    for (0..bare.len + 1) |_| {
        const name = names.next() orelse return false;

        if (names_a_type_parameter(context, name)) {
            if (bounded_as_a_function(context, function, name)) return true;
        }

        if (aliases_a_function(context, function.view, name)) return true;
    }

    return false;
}

fn strip_zig_prefixes(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var rest = text;

    for (0..pointer_prefix_count_max) |_| {
        const trimmed = std.mem.trimStart(u8, rest, scan.ascii_whitespace);

        if (std.mem.startsWith(u8, trimmed, optional_marker)) {
            rest = trimmed[optional_marker.len..];

            continue;
        }

        if (std.mem.startsWith(u8, trimmed, "*")) {
            rest = trimmed[1..];

            continue;
        }

        if (strip_zig_word_qualifier(trimmed)) |after| {
            rest = after;

            continue;
        }

        if (strip_zig_paren_qualifier(trimmed)) |after| {
            rest = after;

            continue;
        }

        assert(trimmed.len <= text.len);

        return trimmed;
    }

    const final = std.mem.trimStart(u8, rest, scan.ascii_whitespace);

    assert(final.len <= text.len);

    return final;
}

fn strip_zig_word_qualifier(trimmed: []const u8) ?[]const u8 {
    assert(trimmed.len <= std.math.maxInt(u32));

    for (zig_pointer_qualifiers) |word| {
        assert(word.len > 0);

        if (!std.mem.startsWith(u8, trimmed, word)) continue;
        if (trimmed.len <= word.len) continue;
        if (!std.ascii.isWhitespace(trimmed[word.len])) continue;
        return trimmed[word.len..];
    }

    return null;
}

fn strip_zig_paren_qualifier(trimmed: []const u8) ?[]const u8 {
    assert(trimmed.len <= std.math.maxInt(u32));

    for (zig_paren_qualifiers) |word| {
        assert(word.len > 0);

        if (!std.mem.startsWith(u8, trimmed, word)) continue;

        const after = std.mem.trimStart(u8, trimmed[word.len..], scan.ascii_whitespace);
        if (!std.mem.startsWith(u8, after, "(")) continue;

        var depth: u32 = 0;

        for (after, 0..) |byte, offset| {
            if (byte == '(') {
                depth += 1;
            } else if (byte == ')') {
                depth -|= 1;

                if (depth == 0) return after[offset + 1 ..];
            } else {}
        }
    }

    return null;
}

fn names_a_class_type(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);

    for (context.conventions.class_type_names) |name| {
        assert(name.len > 0);

        if (!std.mem.startsWith(u8, text, name)) continue;
        if (text.len == name.len) return true;
        if (text[name.len] == class_type_opener) return true;
    }

    return false;
}

fn names_a_class(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    for (context.conventions.class_name_suffixes) |suffix| {
        assert(suffix.len > 0);

        if (std.mem.endsWith(u8, name, suffix)) return true;
    }

    if (!context.conventions.class_names_title_case) return false;
    if (!std.ascii.isUpper(name[0])) return false;

    for (name[1..]) |byte| {
        if (std.ascii.isLower(byte)) return true;
    }

    return false;
}

fn names_a_type_parameter(context: *const Context, text: []const u8) bool {
    if (text.len == 0) return false;

    assert(text.len <= context.source.len);

    for (text) |byte| {
        if (!is_identifier_part(byte)) return false;
    }

    assert(is_identifier_part(text[0]));

    return !support.is_primitive_type(context, text);
}

fn bounded_as_a_function(context: *const Context, function: Function, name: []const u8) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    if (function.view == .javascript) {
        return script_bounded_as_a_function(context, function.view, name);
    }

    const parameters = function.parameters_span() orelse return false;
    const span = function.view.span();
    const body_start = if (function.body()) |body| body.span().offset else span.end();
    const opens = @max(body_start, parameters.end());

    assert(parameters.offset >= span.offset);
    assert(opens <= context.source.len);

    const head = context.source[span.offset..parameters.offset];
    const tail = context.source[parameters.end()..opens];

    if (bound_of(&.{ .name = name, .text = head })) |bound| {
        if (support.carries_a_callback_marker(context, bound)) return true;
    }

    const bound = bound_of(&.{ .name = name, .text = tail }) orelse return false;

    return support.carries_a_callback_marker(context, bound);
}

fn script_bounded_as_a_function(
    context: *const Context,
    function_view: View,
    name: []const u8,
) bool {
    assert(function_view == .javascript);
    assert(name.len > 0);

    const type_parameters = function_view.javascript.child_first_of(.type_parameters) orelse {
        return false;
    };

    var items = type_parameters.children_of(.type_parameter);

    for (0..parameter_count_max + 1) |_| {
        const item = items.next() orelse return false;
        const ident = item.child_first_of(.type_identifier) orelse continue;
        if (!std.mem.eql(u8, context.span_text(ident.span()), name)) continue;

        const constraint = item.child_first_of(.constraint) orelse return false;
        const bound = constraint.child_first() orelse return false;

        return script_type_node_is_callback(context, &.{
            .function_view = function_view,
            .root = .{ .javascript = bound },
        });
    }

    return false;
}

fn script_type_node_is_callback(
    context: *const Context,
    options: *const struct { function_view: View, root: View },
) bool {
    assert(options.function_view == .javascript);
    assert(options.root == .javascript);

    var stack: [script_type_work_max]View = undefined;
    var count: u32 = 1;

    stack[0] = options.root;

    for (0..script_type_work_max * 2) |_| {
        if (count == 0) return false;

        count -= 1;

        const current = stack[count];

        switch (current.javascript.kind()) {
            .constructor_type, .function_type => return true,
            .array_type, .tuple_type => {},
            .optional_type, .parenthesized_type, .readonly_type => {
                if (current.child_first()) |inner| {
                    if (count < script_type_work_max) {
                        stack[count] = inner;
                        count += 1;
                    }
                }
            },
            .intersection_type, .union_type => {
                var children = current.children();

                for (0..children.remaining) |_| {
                    if (count < script_type_work_max) {
                        const child = children.next() orelse break;

                        stack[count] = child;
                        count += 1;
                    }
                }
            },
            .type_identifier => {
                const word = context.span_text(current.span());
                if (support.carries_a_callback_marker(context, word)) return true;
                if (aliases_a_function(context, options.function_view, word)) return true;
            },
            .generic_type => {
                if (support.spells_a_sequence(context.span_text(current.span()))) continue;

                const head = current.javascript.child_first() orelse continue;
                const word = context.span_text(head.span());
                if (support.carries_a_callback_marker(context, word)) return true;
                if (aliases_a_function(context, options.function_view, word)) return true;
            },
            else => {},
        }
    }

    return false;
}

fn bound_of(options: *const struct { name: []const u8, text: []const u8 }) ?[]const u8 {
    assert(options.name.len > 0);

    var cursor: usize = 0;

    for (0..options.text.len + 1) |_| {
        if (cursor >= options.text.len) break;

        const found = scan.find(&.{
            .haystack = options.text[cursor..],
            .needle = options.name,
        }) orelse return null;

        const at = cursor + found;
        const after = at + options.name.len;

        cursor = after;

        if (at > 0) {
            if (is_identifier_part(options.text[at - 1])) continue;
        }

        if (after < options.text.len) {
            if (is_identifier_part(options.text[after])) continue;
        }

        const introduced = introduced_of(options.text[after..]) orelse continue;
        if (std.mem.startsWith(u8, introduced, ":")) continue;

        const end = std.mem.findAny(u8, introduced, bound_ends) orelse introduced.len;

        assert(end <= introduced.len);

        return introduced[0..end];
    }

    return null;
}

fn introduced_of(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const rest = std.mem.trimStart(u8, text, scan.ascii_whitespace);

    assert(rest.len <= text.len);

    for (bound_introducers) |word| {
        if (!std.mem.startsWith(u8, rest, word)) continue;

        assert(rest.len >= word.len);

        return rest[word.len..];
    }

    return null;
}

fn aliases_a_function(context: *const Context, function: View, name: []const u8) bool {
    assert(function.index() < context.front.node_count());
    assert(name.len > 0);

    return alias_named(context, function, name) != null;
}

fn alias_resolved(context: *const Context, function: View, name: []const u8) ?Aliases.Resolved {
    assert(function.index() < context.front.node_count());
    assert(name.len > 0);

    const index = alias_named(context, function, name) orelse return null;
    const entry = context.callbacks().entry_at(index);
    const node = entry.node orelse return null;

    const container = if (entry.owner == CallbackNames.owner_file)
        null
    else
        zig_container_name(context, context.view(entry.owner));

    return .{
        .container = container,
        .head = alias_head_span(context, context.view(node)),
        .owner = entry.owner,
    };
}

fn alias_named(context: *const Context, function: View, query: []const u8) ?u32 {
    assert(function.index() < context.front.node_count());
    assert(query.len > 0);

    const callbacks = context.callbacks();

    if (std.mem.cutPrefix(u8, query, this_dot)) |leaf| {
        if (leaf.len == 0) return null;
        return callbacks.first(&.{ .name = leaf, .owner = enclosing_owner_of(function) });
    }

    const whole = callbacks.first(&.{ .name = query });
    if (context.front.language != .zig) return whole;

    const dot = std.mem.findScalarLast(u8, query, '.') orelse {
        return earliest(.{ whole, alias_around(context, function, query) });
    };

    return earliest(.{
        whole,
        alias_qualified(context, function, &.{
            .leaf = query[dot + 1 ..],
            .qualifier = segment_last(query[0..dot]),
        }),
    });
}

fn alias_around(context: *const Context, function: View, name: []const u8) ?u32 {
    assert(context.front.language == .zig);
    assert(function.index() < context.front.node_count());
    assert(name.len > 0);

    var ancestors = function.ancestors();
    var found: ?u32 = null;

    for (0..ancestors.remaining + 1) |_| {
        const held = ancestors.next() orelse break;
        if (held.category() != .@"struct") continue;

        const member = context.callbacks().first(&.{ .name = name, .owner = held.index() });

        found = earliest(.{ found, member });
    }

    return found;
}

fn alias_qualified(
    context: *const Context,
    function: View,
    path: *const struct { leaf: []const u8, qualifier: []const u8 },
) ?u32 {
    assert(context.front.language == .zig);
    assert(function.index() < context.front.node_count());

    if (path.leaf.len == 0) return null;
    if (path.qualifier.len == 0) return null;

    const callbacks = context.callbacks();

    var containers = context.nodes().nodes_of(&.{
        .category = .@"struct",
        .name = path.qualifier,
    });

    var found: ?u32 = null;

    for (0..context.front.nodes_of(.@"struct").len) |_| {
        const container = containers.next() orelse break;
        const member = callbacks.first(&.{ .name = path.leaf, .owner = container.index() });

        found = earliest(.{ found, member });
    }

    const owner = this_alias_owner(context, function, path.qualifier) orelse return found;
    return earliest(.{ found, callbacks.first(&.{ .name = path.leaf, .owner = owner }) });
}

fn earliest(pair: [2]?u32) ?u32 {
    const left = pair[0] orelse return pair[1];
    const right = pair[1] orelse return left;
    const found = @min(left, right);

    assert(found <= left);
    assert(found <= right);

    return found;
}

fn this_alias_owner(context: *const Context, function: View, qualifier: []const u8) ?u32 {
    assert(context.front.language == .zig);
    assert(function.index() < context.front.node_count());
    assert(qualifier.len > 0);

    var ancestors = function.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const held = ancestors.next() orelse break;
        if (held.category() != .@"struct") continue;
        if (owner_aliases_this(context, held.index(), qualifier)) return held.index();
    }

    const owner = CallbackNames.owner_file;
    return if (owner_aliases_this(context, owner, qualifier)) owner else null;
}

fn zig_container_name(context: *const Context, container: View) ?[]const u8 {
    assert(container.category() == .@"struct");
    assert(container.span().end() <= context.source.len);

    const held = container.as_container() orelse return null;
    const named = held.name_token() orelse return null;

    return context.front_text(named);
}

fn owner_aliases_this(context: *const Context, owner: u32, qualifier: []const u8) bool {
    assert(context.front.language == .zig);
    assert(qualifier.len > 0);
    if (owner != CallbackNames.owner_file) assert(owner < context.front.node_count());

    var declarations = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = qualifier,
        .place = .{ .parent = if (owner == CallbackNames.owner_file) root_node else owner },
    });

    for (0..context.front.nodes_of(.declaration).len) |_| {
        const child = declarations.next() orelse break;
        if (child.zig.kind() != .var_decl) continue;

        const declaration = child.as_declaration() orelse continue;
        if (!declaration.is_constant()) continue;

        const value = declaration.value() orelse continue;
        const text = scan.trim_ascii(value.text(context.source));
        if (std.mem.eql(u8, text, this_call)) return true;
    }

    return false;
}

fn has_ancestor(view: View, ancestor: u32) bool {
    assert(view.index() < view.node_count());
    assert(ancestor < view.node_count());

    var ancestors = view.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const held = ancestors.next() orelse return false;
        if (held.index() == ancestor) return true;
    }

    return false;
}

fn enclosing_owner_of(view: View) u32 {
    assert(view.index() < view.node_count());

    const container = view.ancestor_of(.@"struct") orelse return CallbackNames.owner_file;

    assert(container.index() < view.index());

    return container.index();
}

fn segment_last(path: []const u8) []const u8 {
    assert(path.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalarLast(u8, path, '.');
    const leaf = if (dot) |index| path[index + 1 ..] else path;

    assert(leaf.len <= path.len);

    return leaf;
}

fn alias_head_span(context: *const Context, view: View) Span {
    assert(view.span().end() <= context.source.len);

    const head = support.alias_head(context, view);
    const span: Span = .{ .length = @intCast(head.len), .offset = view.span().offset };

    assert(span.end() <= view.span().end());
    assert(head.ptr == context.source[span.offset..].ptr);

    return span;
}

fn expect_one(language: scylla.Language, source: []const u8) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a javascript parameter the body invokes is a callback" {
    try expect_one(.javascript, "function run(handler, name) {\n    handler(name);\n}\n");

    const last = "function run(name, handler) {\n    handler(name);\n}\n";

    try testing.expect_quiet(@This(), .javascript, last);
}

test "a parameter whose default is a lambda is a callback" {
    const source = "def run(handler=lambda: 1, value=2):\n    return value\n";

    try testing.expect_quiet(@This(), .python, source);

    const required = "def run(handler=lambda: 1, value):\n    return value\n";

    try expect_one(.python, required);
}

test "a rust type parameter bounded by fn is a callback" {
    const generic = "fn run<F: Fn(u32)>(handler: F, name: &str) {\n    work(name);\n}\n";

    try expect_one(.rust, generic);

    const clause = "fn run<F>(handler: F, name: &str)\nwhere\n    F: FnMut(u32),\n{\n    " ++
        "work(name);\n}\n";

    try expect_one(.rust, clause);
}

test "a file local alias of a function type is a callback" {
    const go = "package main\n\ntype Handler func(int)\n\nfunc run(handler Handler, name " ++
        "string) {\n\twork(name)\n}\n";

    try expect_one(.go, go);

    const typescript = "type Handler = (v: number) => void;\n\nfunction run(handler: Handler, " ++
        "name: string): void {\n    work(name);\n}\n";

    try expect_one(.typescript, typescript);

    const odin = "package main\n\nHandler :: proc(int)\n\nrun :: proc(handler: Handler, name: " ++
        "string) {\n    work(name)\n}\n";

    try expect_one(.odin, odin);
}

test "a function a foreign block declares keeps the order the other side fixes" {
    const declared = "extern \"C\" {\n    fn set_timeout(\n" ++
        "        callback: extern \"C\" fn(*mut c_void),\n        delay: f64,\n" ++
        "        data: *mut c_void,\n    ) -> i32;\n}\n";

    const unsafe_declared = "unsafe extern \"C\" {\n" ++
        "    fn set_timeout(callback: extern \"C\" fn(*mut c_void), delay: f64) -> i32;\n}\n";

    const odin = "package main\n\nforeign lib {\n" ++
        "    set_timeout :: proc(callback: proc \"c\" (rawptr), delay: f64) -> i32 ---\n}\n";

    const defined = "mod timer {\n    fn set_timeout(callback: fn(u32), delay: f64) -> i32 {\n" ++
        "        callback(1);\n        0\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, declared);
    try testing.expect_quiet(@This(), .rust, unsafe_declared);
    try testing.expect_quiet(@This(), .odin, odin);
    try expect_one(.rust, defined);
}

test "a receiver the body calls is no callback" {
    const rust = "impl<T: Fn(&mut App)> Plugin for T {\n    fn build(&self, app: &mut App) {\n" ++
        "        self(app);\n    }\n}\n";

    const python = "class Hook:\n    def run(self, app):\n        self(app)\n";

    const after = "impl Runner {\n    fn run(&self, handler: impl Fn(u32), name: &str) {\n" ++
        "        handler(1);\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .python, python);
    try expect_one(.rust, after);
}

test "a sequence of callbacks is not a callback" {
    const source = "fn invoke(list: &[fn(&str) -> Option<u32>], executable: &str) -> u32 {\n" ++
        "    0\n}\n";

    const single = "fn invoke(check: fn(&str) -> bool, executable: &str) -> u32 {\n" ++
        "    0\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_one(.rust, single);
}

test "a zig context the callback receives after it is exempt" {
    const source = "fn read(callback: *const fn (*Context) void, context: *Context) void {\n    " ++
        "callback(context);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a context paired to the callback by type follows it" {
    const prepare = "fn write_prepare(\n    journal: *Journal,\n" ++
        "    callback: *const fn (journal: *Replica, wrote: ?*Message.Prepare) void,\n" ++
        "    message: *Message.Prepare,\n) void {\n    _ = journal;\n" ++
        "    callback(undefined, message);\n}\n";

    const opaque_context = "fn groupAsyncEager(\n" ++
        "    start: *const fn (context: *const anyopaque) void,\n" ++
        "    context: *const anyopaque,\n) void {\n    start(context);\n}\n";

    const unpaired = "fn count(callback: *const fn (*Ctx) void, total: u32) void {\n" ++
        "    _ = total;\n    callback(undefined);\n}\n";

    const trailing = "fn mixed(callback: *const fn (*Ctx) void, ctx: *Ctx, total: u32) void {\n" ++
        "    _ = total;\n    callback(ctx);\n}\n";

    const rust = "fn read(callback: fn(&mut Ctx), ctx: &mut Ctx) {\n    callback(ctx);\n}\n";
    const go = "package p\n\nfunc read(callback func(c *Ctx), ctx *Ctx) {\n\tcallback(ctx)\n}\n";

    try testing.expect_quiet(@This(), .zig, prepare);
    try testing.expect_quiet(@This(), .zig, opaque_context);
    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .go, go);
    try expect_one(.zig, unpaired);
    try expect_one(.zig, trailing);
}

test "names grouped under one callback type are ordered as one parameter" {
    const go = "package p\n\nfunc list(total int, a, b func(string) bool) {\n\ta(\"\")\n" ++
        "\tb(\"\")\n}\n";

    const followed = "package p\n\nfunc list(a, b func(*Ctx) bool, ctx *Ctx, total int) {\n" ++
        "\ta(ctx)\n\tb(ctx)\n}\n";

    const callbacks = "package p\n\nfunc list(a, b func(string) bool, c func(int)) {\n" ++
        "\ta(\"\")\n\tc(1)\n}\n";

    const odin = "package p\n\nlist :: proc(total: int, a, b: proc(name: string)) {\n" ++
        "\ta(\"\")\n\tb(\"\")\n}\n";

    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .go, callbacks);
    try testing.expect_quiet(@This(), .odin, odin);
    try expect_one(.go, followed);
}

test "a primitive value of the callback's argument type is no context" {
    const zig = "fn each(callback: *const fn (u32) void, value: u32) void {\n" ++
        "    callback(value);\n}\n";

    const buffer = "fn each(callback: *const fn (*std.ArrayList(u8)) void, " ++
        "buffer: *std.ArrayList(u8)) void {\n    callback(buffer);\n}\n";

    const python = "from typing import Callable\n\n\n" ++
        "def each(callback: Callable[[int], None], value: int):\n    callback(value)\n";

    const odin = "package p\n\neach :: proc(callback: proc(data: rawptr), data: rawptr) {\n" ++
        "\tcallback(data)\n}\n";

    const typescript = "function each(callback: (data: unknown) => void, data: unknown) {\n" ++
        "    callback(data);\n}\n";

    const opaque_python = "from typing import Callable\n\n\n" ++
        "def each(callback: Callable[[object], None], data: object):\n    callback(data)\n";

    const go = "package p\n\nfunc each(callback func(s string), name string) {\n" ++
        "\tcallback(name)\n}\n";

    const opaque_go = "package p\n\nfunc opaque(callback func(data any), data any) {\n" ++
        "\tcallback(data)\n}\n";

    try expect_one(.zig, zig);
    try expect_one(.zig, buffer);
    try expect_one(.python, python);
    try expect_one(.go, go);
    try testing.expect_quiet(@This(), .odin, odin);
    try testing.expect_quiet(@This(), .typescript, typescript);
    try testing.expect_quiet(@This(), .python, opaque_python);
    try testing.expect_quiet(@This(), .go, opaque_go);
}

test "a text or path type the callback receives is data rather than a context" {
    const text = "pub fn string(\n    replacement: &str,\n" ++
        "    mut append: impl FnMut(usize, &mut String),\n    dst: &mut String,\n) {\n" ++
        "    append(0, dst);\n}\n";

    const bytes = "pub fn bytes(\n    replacement: &[u8],\n" ++
        "    mut append: impl FnMut(usize, &mut Vec<u8>),\n    dst: &mut Vec<u8>,\n) {\n" ++
        "    append(0, dst);\n}\n";

    const path = "from pathlib import Path\nfrom typing import Callable\n\n\n" ++
        "def walk(visit: Callable[[Path], None], root: Path):\n    visit(root)\n";

    try testing.expect_anchors(@This(), .rust, text, &.{.{ 3, 5 }});
    try testing.expect_anchors(@This(), .rust, bytes, &.{.{ 3, 5 }});
    try expect_one(.python, path);
}

test "a context pairs with its own callback and no other" {
    const shared = "fn watch(\n    on_open: *const fn (*Ctx) void,\n" ++
        "    on_close: *const fn (*Ctx) void,\n    ctx: *Ctx,\n) void {\n" ++
        "    on_open(ctx);\n    on_close(ctx);\n}\n";

    const borrowed = "fn watch(\n    on_open: *const fn (*Ctx) void,\n" ++
        "    on_close: *const fn (u32) void,\n    ctx: *Ctx,\n) void {\n" ++
        "    on_open(ctx);\n    on_close(1);\n}\n";

    try testing.expect_quiet(@This(), .zig, shared);
    try testing.expect_anchors(@This(), .zig, borrowed, &.{.{ 3, 5 }});
}

test "a context pairs with a callback typed by an alias the file declares" {
    const zig = "const Compare = *const fn (a: u32, context: *anyopaque) bool;\n\n" ++
        "pub fn sort_alias(compare: Compare, context: *anyopaque) void {\n" ++
        "    _ = compare(1, context);\n}\n";

    const zig_count = "const Compare = *const fn (a: u32, context: *anyopaque) bool;\n\n" ++
        "pub fn sort_count(compare: Compare, total: u32) void {\n" ++
        "    _ = compare(total, undefined);\n}\n";

    const zig_imported = "const sort = @import(\"sort.zig\");\n\n" ++
        "pub fn sort_imported(compare: sort.Compare, context: *anyopaque) void {\n" ++
        "    _ = compare(1, context);\n}\n";

    const odin = "package p\n\nLPARAM :: distinct int\n\n" ++
        "Compare :: #type proc(a, b: LPARAM, user: LPARAM) -> int\n\n" ++
        "Compare_System :: #type proc \"system\" (a, b: LPARAM, user: LPARAM) -> int\n\n" ++
        "sort :: proc(cmp: Compare, user: LPARAM) {\n\tcmp(1, 2, user)\n}\n\n" ++
        "sort_system :: proc(cmp: Compare_System, user: LPARAM) {\n\tcmp(1, 2, user)\n}\n";

    const odin_count = "package p\n\nLPARAM :: distinct int\n\n" ++
        "Compare :: #type proc(a, b: LPARAM, user: LPARAM) -> int\n\n" ++
        "sort_count :: proc(cmp: Compare, total: int) {\n\tcmp(1, 2, LPARAM(total))\n}\n";

    const go = "package p\n\ntype Ctx struct{}\n\ntype Handler func(c *Ctx)\n\n" ++
        "func read(callback Handler, ctx *Ctx) {\n\tcallback(ctx)\n}\n";

    const typescript = "type Handler = (data: unknown) => void;\n\n" ++
        "function each(callback: Handler, data: unknown): void {\n    callback(data);\n}\n";

    const python = "from typing import Callable\n\nHandler = Callable[[object], None]\n\n\n" ++
        "def each(callback: Handler, data: object):\n    callback(data)\n";

    const rust = "pub struct Ctx;\n\npub type Handler = fn(&mut Ctx);\n\n" ++
        "pub fn read(callback: Handler, ctx: &mut Ctx) {\n    callback(ctx);\n}\n";

    try testing.expect_quiet(@This(), .zig, zig);
    try testing.expect_quiet(@This(), .odin, odin);
    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .typescript, typescript);
    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .rust, rust);
    try expect_one(.zig, zig_count);
    try expect_one(.zig, zig_imported);
    try expect_one(.odin, odin_count);
}

test "a container of callbacks is no callback" {
    const go = "package p\n\ntype Handlers []func(int)\n\n" ++
        "func keyed(entries map[string]func(int), count int) int {\n" ++
        "\treturn len(entries) + count\n}\n\nfunc each(handlers Handlers, count int) int {\n" ++
        "\treturn len(handlers) + count\n}\n\nfunc store(handler func(int), count int) int {\n" ++
        "\tkeep(handler)\n\treturn count\n}\n\nfunc keep(handler func(int)) {\n\t_ = handler\n" ++
        "}\n";

    const zig = "const Handlers = []const *const fn (u32) void;\n" ++
        "const Handler = *const fn (u32) void;\n\n" ++
        "fn each(handlers: Handlers, count: u32) usize {\n    return handlers.len + count;\n}\n" ++
        "\nfn store(handler: Handler, count: u32) u32 {\n    keep(handler);\n    return count;\n" ++
        "}\n\nfn keep(handler: Handler) void {\n    _ = handler;\n}\n";

    const odin = "package p\n\nHandlers :: []proc(n: int)\n\n" ++
        "each :: proc(handlers: Handlers, count: int) -> int {\n\treturn len(handlers) + count\n" ++
        "}\n\nkeyed :: proc(entries: map[string]proc(n: int), count: int) -> int {\n" ++
        "\treturn len(entries) + count\n}\n";

    const python = "from typing import Callable\n\nHandlers = list[Callable[[int], None]]\n\n\n" ++
        "def each(handlers: list[Callable[[int], None]], count: int) -> int:\n" ++
        "    return len(handlers) + count\n\n\n" ++
        "def keyed(entries: dict[str, Callable[[int], None]], count: int) -> int:\n" ++
        "    return len(entries) + count\n\n\n" ++
        "def aliased(handlers: Handlers, count: int) -> int:\n    return len(handlers) + count\n" ++
        "\n\ndef store(handler: Callable[[int], None], count: int) -> int:\n    keep(handler)\n" ++
        "    return count\n\n\ndef keep(handler: Callable[[int], None]) -> None:\n" ++
        "    del handler\n";

    try expect_one(.go, go);
    try expect_one(.zig, zig);
    try testing.expect_quiet(@This(), .odin, odin);
    try expect_one(.python, python);
}

test "an exported typescript alias of a function type names a callback" {
    const exported = "export type Handler = (value: number) => void;\n" ++
        "export type Handlers = Array<() => void>;\n\n" ++
        "export function store(handler: Handler, count: number): number {\n    keep(handler);\n" ++
        "    return count + 1;\n}\n\nexport function each(handlers: Handlers): number {\n" ++
        "    return handlers.length + 1;\n}\n\nfunction keep(handler: Handler): void {\n" ++
        "    void handler;\n}\n";

    try expect_one(.typescript, exported);
}

test "an exported value that shares a type's name names no callback" {
    const shared = "export interface Handler {\n    readonly name: string;\n}\n\n" ++
        "function make(name: string, initialize: (handler: Handler) => void): Handler {\n" ++
        "    const handler: Handler = { name };\n    initialize(handler);\n    return handler;\n" ++
        "}\n\nexport const Handler = make(\"Handler\", (handler: Handler): void => {\n" ++
        "    void handler;\n});\n\n" ++
        "export function store(handler: Handler, count: number): number {\n" ++
        "    return handler.name.length + count;\n}\n";

    try testing.expect_quiet(@This(), .typescript, shared);
}

test "a union reads as a callback when any member is one" {
    const first = "from typing import Callable, Sequence\n\n\n" ++
        "def first(rows: Sequence[int] | Callable[[int], bool], count: int) -> int:\n" ++
        "    return count + 1\n";

    const wrapped = "from typing import Callable, Optional, Sequence\n\n\n" ++
        "def wrapped(rows: Optional[Sequence[Callable[[int], bool]]], count: int) -> int:\n" ++
        "    return count + 1\n";

    try expect_one(.python, first);
    try testing.expect_quiet(@This(), .python, wrapped);
}

test "a name that ends in a callback marker names a callback" {
    const python = "from .typing import TemplateFilterCallable\n\n\n" ++
        "def register(f: TemplateFilterCallable, count: int) -> int:\n    return count + 1\n";

    try expect_one(.python, python);
}

test "a type the file calls a value of names a callback" {
    const python = "from .visitors import _CloneCallableType\n\n\nclass CallableType:\n" ++
        "    pass\n\n\ndef forward(clone: _CloneCallableType, count: int) -> int:\n" ++
        "    return copy_internals(clone=clone, count=count)\n\n\n" ++
        "def copy_internals(clone: _CloneCallableType, count: int) -> int:\n" ++
        "    return clone(count) + 1\n\n\n" ++
        "def defer(deferred: _CloneCallableType | None, count: int) -> int:\n" ++
        "    return count + 1\n\n\ndef inspect(item: CallableType, count: int) -> int:\n" ++
        "    return count + 1\n\n\ndef describe(item: CallableType, count: int) -> int:\n" ++
        "    return inspect(item, count)\n";

    try testing.expect_anchors(@This(), .python, python, &.{
        .{ 8, 13 },
        .{ 12, 20 },
        .{ 16, 11 },
    });
}

test "a same-file callable alias names a callback through a quote, a wrapper, or type arguments" {
    const python = "from __future__ import annotations\n\n" ++
        "from typing import TYPE_CHECKING, Callable, Optional, TypeVar, Union\n\n" ++
        "if TYPE_CHECKING:\n    Loader = Callable[[str], bytes]\n    Rows = list[int]\n\n" ++
        "T = TypeVar(\"T\")\nFormatter = Callable[[str], str]\nHandler = Callable[[T], None]\n\n" ++
        "\ndef quoted(formatter: Optional[\"Formatter\"], count: int) -> int:\n" ++
        "    return count + 1\n\n\n" ++
        "def wrapped(formatter: Optional[Formatter], count: int) -> int:\n    return count + 1\n" ++
        "\n\ndef argued(handler: Handler[int], count: int) -> int:\n    return count + 1\n\n\n" ++
        "def checked(loader: Loader, count: int) -> int:\n    return count + 1\n\n\n" ++
        "def united(formatter: Union[str, Formatter], count: int) -> int:\n" ++
        "    return count + 1\n\n\ndef listed(rows: Rows, count: int) -> int:\n" ++
        "    return count + 1\n";

    try testing.expect_anchors(@This(), .python, python, &.{
        .{ 14, 12 },
        .{ 18, 13 },
        .{ 22, 12 },
        .{ 26, 13 },
        .{ 30, 12 },
    });
}

test "a class whose only public method is the call names a callback" {
    const python = "from typing import Protocol, TypeVar\n\nT = TypeVar(\"T\")\n\n\n" ++
        "class Comparator(Protocol):\n" ++
        "    def __call__(self, left: int, right: int) -> bool: ...\n\n\n" ++
        "class Transform(Protocol[T]):\n    def __call__(self, value: T) -> T: ...\n\n\n" ++
        "class Dependency:\n    def __call__(self, value: str) -> str:\n" ++
        "        return self._normalized(value)\n\n" ++
        "    def _normalized(self, value: str) -> str:\n        return value\n\n\n" ++
        "class Action:\n    def __call__(self, value: str) -> str:\n        return value\n\n" ++
        "    def format_usage(self) -> str:\n        return \"usage\"\n\n\nclass Settings:\n" ++
        "    def load(self, value: str) -> str:\n        return value\n\n\n" ++
        "def compared(compare: Comparator, count: int) -> int:\n    return count + 1\n\n\n" ++
        "def transformed(transform: Transform[int], count: int) -> int:\n    return count + 1\n" ++
        "\n\ndef resolved(dependency: Dependency, count: int) -> int:\n    return count + 1\n\n" ++
        "\ndef acted(action: Action, count: int) -> int:\n    return count + 1\n\n\n" ++
        "def configured(settings: Settings, count: int) -> int:\n    return count + 1\n";

    try testing.expect_anchors(@This(), .python, python, &.{
        .{ 35, 14 },
        .{ 39, 17 },
        .{ 43, 14 },
    });
}

test "a generic bound on a struct names no callback" {
    const rust = "pub struct Guard<'a, T: Send, F: Fn() -> T> {\n    pub value: &'a T,\n" ++
        "    pub create: F,\n}\n\n" ++
        "pub fn release<F: Fn() -> u32>(guard: Guard<'_, u32, F>, count: u32) -> u32 {\n" ++
        "    *guard.value + count\n}\n";

    try testing.expect_quiet(@This(), .rust, rust);
}

test "a parameter bounded by an async closure trait is a callback" {
    const rust = "pub fn poll<F>(f: F, key: u32) -> u32\nwhere\n    F: AsyncFn(u32) -> u32,\n{\n" ++
        "    keep(f, key)\n}\n\n" ++
        "pub fn poll_mut<F: AsyncFnMut(u32) -> u32>(f: F, key: u32) -> u32 {\n    keep(f, key)\n" ++
        "}\n\npub fn poll_once(f: impl AsyncFnOnce(u32) -> u32, key: u32) -> u32 {\n" ++
        "    keep(f, key)\n}\n\nfn keep<T>(value: T, key: u32) -> u32 {\n    drop(value);\n" ++
        "    key\n}\n";

    try testing.expect_anchors(@This(), .rust, rust, &.{
        .{ 1, 16 },
        .{ 8, 44 },
        .{ 12, 18 },
    });
}

test "an anytype parameter invoked through the call builtin is a callback" {
    const builtin = "pub fn run(f: anytype, x: u32) void {\n    @call(.auto, f, .{x});\n}\n";
    const direct = "pub fn run(f: anytype, x: u32) void {\n    f(x);\n}\n";
    const last = "pub fn run(x: u32, f: anytype) void {\n    @call(.auto, f, .{x});\n}\n";
    const other = "pub fn run(f: anytype, x: u32) void {\n    @call(.auto, g, .{ f, x });\n}\n";

    try expect_one(.zig, builtin);
    try expect_one(.zig, direct);
    try testing.expect_quiet(@This(), .zig, last);
    try testing.expect_quiet(@This(), .zig, other);
}

test "a data model method keeps the order the language calls it with" {
    const exits = "class Guard:\n    def __exit__(self, typ, value, traceback):\n" ++
        "        typ()\n\n    async def __aexit__(self, typ, value, traceback):\n" ++
        "        typ()\n";

    const constructed = "class Guard:\n    def __init__(self, callback, name):\n" ++
        "        callback(name)\n";

    const called = "class Guard:\n    def __call__(self, callback, name):\n" ++
        "        callback(name)\n";

    try testing.expect_quiet(@This(), .python, exits);
    try expect_one(.python, constructed);
    try expect_one(.python, called);
}

test "a framework hook keeps the order the framework calls it with" {
    const middleware = "from django.http import HttpRequest\n\n\nclass TimingMiddleware:\n" ++
        "    def process_view(self, request: HttpRequest, view_func, view_args, view_kwargs):\n" ++
        "        return view_func(request, *view_args, **view_kwargs)\n";

    const unrelated = "class TimingMiddleware:\n" ++
        "    def process_view(self, request, view_func, view_args, view_kwargs):\n" ++
        "        return view_func(request, *view_args, **view_kwargs)\n";

    try testing.expect_quiet(@This(), .python, middleware);
    try expect_one(.python, unrelated);
}

test "a struct whose body mentions a callable is not an alias" {
    const source = "const Blob = struct {\n    destroy: *const fn () void,\n\n" ++
        "    fn wrap(self: *Blob, name: u32) void {\n        _ = self;\n        _ = name;\n" ++
        "    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a python class whose body mentions a callable is not an alias" {
    const class = "class Action(Holder):\n    def __init__(self, type: Callable[[str], int]) -> " ++
        "None:\n        self.type = type\n\n\ndef check(action: Action, name: str) -> None:\n" ++
        "    work(name)\n";

    const alias = "Handler = Callable[[int], None]\n\n\n" ++
        "def run(handler: Handler, name: str) -> None:\n    work(name)\n";

    try testing.expect_quiet(@This(), .python, class);
    try expect_one(.python, alias);
}

test "a marker inside a longer name is no marker" {
    const longer = "def check(callee_type: CallableType, name: str) -> None:\n" ++
        "    work(callee_type, name)\n";

    const marked = "def check(callee: Callable[[int], None], name: str) -> None:\n" ++
        "    work(callee, name)\n";

    try testing.expect_quiet(@This(), .python, longer);
    try expect_one(.python, marked);
}

test "a zig alias of a function type is still a callback" {
    const source = "const Handler = *const fn (u32) void;\n\n" ++
        "fn run(handler: Handler, name: u32) void {\n    _ = handler;\n    _ = name;\n}\n";

    try expect_one(.zig, source);
}

test "a python parameter annotated as a class is constructed rather than called back" {
    const class = "def parse(parser_type: type[Any], data: bytes) -> Any:\n" ++
        "    return parser_type(data)\n";

    const untyped = "def parse(parser, data):\n    return parser(data)\n";

    try testing.expect_quiet(@This(), .python, class);
    try expect_one(.python, untyped);
}

test "a class method's receiver is constructed rather than called back" {
    const receiver = "class Vector:\n    @classmethod\n    def from_parameter(cls, config):\n" ++
        "        return cls(config)\n";

    const callback = "class Vector:\n    @classmethod\n    def from_parameter(build, config):\n" ++
        "        return build(config)\n";

    try testing.expect_quiet(@This(), .python, receiver);
    try expect_one(.python, callback);
}

test "a python parameter named as a class is constructed rather than called back" {
    const suffixed = "def create(pk, klass, data):\n    return klass(id=pk)\n\n\n" ++
        "def alter(migration_class, name):\n    return migration_class(name)\n\n\n" ++
        "def build_from(constructor, data):\n    return constructor(data)\n";

    const titled = "def build(Model, data, db):\n    return Model(**data)\n";
    const factory = "def create(pk, factory, data):\n    return factory(id=pk)\n";
    const screaming = "def create(PK, FACTORY, data):\n    return FACTORY(id=PK)\n";

    try testing.expect_quiet(@This(), .python, suffixed);
    try testing.expect_quiet(@This(), .python, titled);
    try expect_one(.python, factory);
    try expect_one(.python, screaming);
}

test "a signature the other side dictates keeps its order" {
    const exported = "export fn add_listener(proxy: ?*Proxy, implementation: " ++
        "*const fn () callconv(.c) void, data: ?*anyopaque) c_int {\n" ++
        "    return listen(proxy, implementation, data);\n}\n";

    const convention = "fn add_listener(\n    proxy: ?*Proxy,\n" ++
        "    implementation: *const fn () void,\n    data: ?*anyopaque,\n" ++
        ") callconv(.c) c_int {\n    return listen(proxy, implementation, data);\n}\n";

    const own = "fn add_listener(proxy: ?*Proxy, implementation: " ++
        "*const fn () callconv(.c) void, data: ?*anyopaque) c_int {\n" ++
        "    return listen(proxy, implementation, data);\n}\n";

    try testing.expect_quiet(@This(), .zig, exported);
    try testing.expect_quiet(@This(), .zig, convention);
    try expect_one(.zig, own);
}

test "a parameter list the lexer closes past the parser's parameters dictates nothing" {
    try testing.expect_quiet(@This(), .go, "func([))");
}

test "an odin type parameter or a member call of the same name is no callback" {
    const source = "package p\n\nfixint :: proc($T: typeid, a: f64) -> T {\n\treturn T(a)\n}\n\n" ++
        "wait :: proc(futex: ^Futex, expected: u32) {\n\tlinux.futex(futex, expected)\n}\n\n" ++
        "create :: proc(procedure: Thread_Proc, priority: int) {\n\tt.procedure(t)\n}\n\n" ++
        "run :: proc(callback: Thread_Proc, count: int) {\n\tcallback(count)\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 15, 13 }});
}

test "a lambda bound to a name orders its callback like a function" {
    try expect_one(.python, "bound = lambda handler, value: handler(value)\n");
    try expect_one(.python, "other = lambda handler=(lambda: 0), *, value: handler()\n");
    try testing.expect_quiet(@This(), .python, "last = lambda value, handler: handler(value)\n");
}

test "a hypothesis composite strategy or django execute wrapper keeps its first callback" {
    const composite = "from hypothesis import strategies as st\n" ++
        "from hypothesis.strategies import DrawFn, composite\n\n\n" ++
        "@composite\ndef rows(draw: DrawFn, count: int) -> list[int]:\n" ++
        "    return [draw(st.integers()) for _ in range(count)]\n\n\n" ++
        "@st.composite\ndef tagged(draw, count):\n    return draw(st.integers()) + count\n\n\n" ++
        "class Factory:\n    @composite\n    def build(self, draw: DrawFn, count: int):\n" ++
        "        return draw(st.integers()) + count\n";

    const composite_second = "from typing import Callable\n" ++
        "from hypothesis.strategies import DrawFn, composite\n\n\n" ++
        "@composite\ndef rows(draw: DrawFn, transform: Callable[[int], int], count: int):\n" ++
        "    return transform(draw(count))\n";

    const plain_draw = "def event_time(draw: DrawFn, now: int) -> int:\n" ++
        "    return draw(st.integers()) + now\n";

    const wrapper = "def counted(execute, sql, params, many, context):\n" ++
        "    return execute(sql, params, many, context)\n\n\n" ++
        "def underscored(execute, _sql, _params, _many, _context):\n" ++
        "    return execute(_sql, _params, _many, _context)\n\n\n" ++
        "class QueryCounter:\n    def __call__(self, execute, sql, params, many, context):\n" ++
        "        return execute(sql, params, many, context)\n";

    const short_wrapper = "def counted(execute, sql, params):\n    return execute(sql, params)\n";

    try testing.expect_quiet(@This(), .python, composite);
    try testing.expect_quiet(@This(), .python, wrapper);
    try testing.expect_anchors(@This(), .python, composite_second, &.{.{ 6, 24 }});
    try expect_one(.python, plain_draw);
    try expect_one(.python, short_wrapper);
}

test "a pytest test or fixture keeps its factory fixtures in any order" {
    const module_test = "def test_list_filters(demo_start, partner):\n    demo_start()\n" ++
        "    assert partner\n";

    const marked = "@pytest.mark.django_db\ndef test_list_filters(demo_start, partner):\n" ++
        "    demo_start()\n    assert partner\n\n\n" ++
        "@pytest.mark.parametrize(\"kind\", [\"a\"])\ndef test_kind(demo_start, kind):\n" ++
        "    demo_start(kind)\n";

    const class_test = "class TestOrders:\n" ++
        "    def test_list_filters(self, demo_start, partner):\n        demo_start()\n" ++
        "        assert partner\n\n\nclass OrderViewTests(TestCase):\n" ++
        "    def test_list_filters(self, demo_start, partner):\n        demo_start()\n" ++
        "        assert partner\n";

    const fixture_fn = "@pytest.fixture\ndef order(make_customer, partner):\n" ++
        "    return make_customer(partner)\n";

    const helper = "def run(callback, value):\n    return callback(value)\n";

    const plain_class = "class Report:\n    def test_totals(self, callback, value):\n" ++
        "        return callback(value)\n";

    const nested = "def test_outer(demo_start, partner):\n    def helper(callback, value):\n" ++
        "        return callback(value)\n    demo_start()\n    return helper(str, partner)\n";

    try testing.expect_quiet(@This(), .python, module_test);
    try testing.expect_quiet(@This(), .python, marked);
    try testing.expect_quiet(@This(), .python, class_test);
    try testing.expect_quiet(@This(), .python, fixture_fn);
    try expect_one(.python, helper);
    try expect_one(.python, plain_class);
    try expect_one(.python, nested);
}

test "pytest collects camel case test methods and test methods inside pytest test files" {
    const camel = "class TestHour:\n    def testRollback(self, make_offset, moment):\n" ++
        "        return make_offset(moment)\n";

    const suite = "class ReflectionTest(fixtures.TestBase):\n" ++
        "    def test_comments(self, testing_engine, comment_table):\n" ++
        "        testing_engine(comment_table)\n";

    const suite_helper = "class ReflectionTest(fixtures.TestBase):\n" ++
        "    def _stack_loaders(self, loader_fn, depth):\n        return loader_fn(depth)\n";

    const suite_word = "class ReflectionTest(fixtures.TestBase):\n" ++
        "    def tester(self, callback, value):\n        return callback(value)\n";

    const bare_test = "def test(callback, value):\n    return callback(value)\n";

    try testing.expect_quiet(@This(), .python, camel);
    try expect_one(.python, bare_test);

    var prefixed = try testing.analyze_at(@This(), .python, &.{
        .path = "test/engine/test_reflection.py",
        .source = suite,
    });

    defer prefixed.deinit();

    try std.testing.expectEqual(@as(u32, 0), prefixed.count());

    var suffixed = try testing.analyze_at(@This(), .python, &.{
        .path = "tests/reflection_test.py",
        .source = suite,
    });

    defer suffixed.deinit();

    try std.testing.expectEqual(@as(u32, 0), suffixed.count());

    var non_test_path = try testing.analyze_at(@This(), .python, &.{
        .path = "app/reflection.py",
        .source = suite,
    });

    defer non_test_path.deinit();

    try std.testing.expectEqual(@as(u32, 1), non_test_path.count());

    var private_helper = try testing.analyze_at(@This(), .python, &.{
        .path = "test/orm/test_recursive_loaders.py",
        .source = suite_helper,
    });

    defer private_helper.deinit();

    try std.testing.expectEqual(@as(u32, 1), private_helper.count());

    var word_method = try testing.analyze_at(@This(), .python, &.{
        .path = "test/test_word.py",
        .source = suite_word,
    });

    defer word_method.deinit();

    try std.testing.expectEqual(@as(u32, 1), word_method.count());
}

test "a python parameter used as a class in the body is constructed rather than called back" {
    const objects = "def found(model, pk):\n    try:\n        return model.objects.get(pk=pk)\n" ++
        "    except model.DoesNotExist:\n        return model()\n";

    const meta = "def inspect(model, pk):\n    _ = model._meta\n    return model(pk=pk)\n";

    const subclass = "def convert(typ, value):\n    if issubclass(typ, dict):\n" ++
        "        return typ(value)\n    return value\n";

    const instance = "def coerce(typ, value):\n    if isinstance(value, typ):\n" ++
        "        return value\n    return typ(value)\n";

    const factory = "def found(factory, pk):\n    return factory(pk)\n";

    const callable_check = "def run(callback, value):\n    if isinstance(callback, Callable):\n" ++
        "        return callback(value)\n    return value\n";

    try testing.expect_quiet(@This(), .python, objects);
    try testing.expect_quiet(@This(), .python, meta);
    try testing.expect_quiet(@This(), .python, subclass);
    try testing.expect_quiet(@This(), .python, instance);
    try expect_one(.python, factory);
    try expect_one(.python, callable_check);
}

test "a zig callback alias inside a struct or behind a pointer or optional is a callback" {
    const wrapped = "const Callback = *const fn (u32) void;\n\n" ++
        "fn optional(callback: ?Callback, value: u32) void {\n    _ = callback;\n" ++
        "    _ = value;\n}\n\nfn pointer(callback: *const Callback, value: u32) void {\n" ++
        "    _ = callback;\n    _ = value;\n}\n";

    const scoped = "const Pool = struct {\n    pub const Callback = *const fn (u32) void;\n\n" ++
        "    fn run(callback: Callback, value: u32) void {\n        _ = callback;\n" ++
        "        _ = value;\n    }\n\n    fn maybe(callback: ?Callback, value: u32) void {\n" ++
        "        _ = callback;\n        _ = value;\n    }\n};\n\n" ++
        "fn outside(callback: Pool.Callback, value: u32) void {\n    _ = callback;\n" ++
        "    _ = value;\n}\n";

    const holder = "const Handler = struct {\n    run: *const fn (u32) void,\n};\n\n" ++
        "fn use(handler: Handler, value: u32) void {\n    _ = handler;\n    _ = value;\n}\n\n" ++
        "fn maybe(handler: ?Handler, value: u32) void {\n    _ = handler;\n    _ = value;\n}\n";

    const paired = "const Pool = struct {\n    pub const Callback = *const fn (*Context) void;\n" ++
        "\n    fn run(callback: ?Callback, context: *Context) void {\n        _ = callback;\n" ++
        "        _ = context;\n    }\n};\n\n" ++
        "fn outside(callback: Pool.Callback, context: *Context) void {\n    _ = callback;\n" ++
        "    _ = context;\n}\n\nfn listed(callbacks: []const Pool.Callback, count: u32) void {\n" ++
        "    _ = callbacks;\n    _ = count;\n}\n";

    const sibling_self = "const Pool = struct {\n    const This = " ++ "@This();\n" ++
        "    pub const Callback = *const fn (u32) void;\n\n" ++
        "    fn own(callback: This.Callback, value: u32) void {\n        _ = callback;\n" ++
        "        _ = value;\n    }\n};\n\nconst Other = struct {\n    const This = " ++
        "@This();\n    pub const Callback = u32;\n\n" ++
        "    fn run(callback: This.Callback, value: u32) void {\n        _ = callback;\n" ++
        "        _ = value;\n    }\n};\n";

    try testing.expect_anchors(@This(), .zig, wrapped, &.{ .{ 3, 13 }, .{ 8, 12 } });
    try testing.expect_anchors(@This(), .zig, scoped, &.{ .{ 4, 12 }, .{ 9, 14 }, .{ 15, 12 } });
    try testing.expect_anchors(@This(), .zig, sibling_self, &.{.{ 5, 12 }});
    try testing.expect_quiet(@This(), .zig, holder);
    try testing.expect_quiet(@This(), .zig, paired);
}

test "a python callback context pairs through quoted forward references" {
    const quoted_context = "from typing import Callable\n\n\n" ++
        "def run(callback: Callable[[Context], None], context: \"Context\") -> None:\n" ++
        "    callback(context)\n";

    const quoted_argument = "from typing import Callable\n\n\n" ++
        "def run(callback: Callable[[\"Context\"], None], context: Context) -> None:\n" ++
        "    callback(context)\n";

    const quoted_both = "from typing import Callable\n\n\n" ++
        "def run(callback: Callable[[\"Context\"], None], context: \"Context\") -> None:\n" ++
        "    callback(context)\n";

    const quoted_whole = "from typing import Callable\n\n\n" ++
        "def run(callback: \"Callable[[Context], None]\", context: Context) -> None:\n" ++
        "    callback(context)\n";

    const quoted_nested = "from typing import Callable\n\n\n" ++
        "def run(callback: \"Callable[['Context'], None]\", context: \"Context\") -> None:\n" ++
        "    callback(context)\n";

    const quoted_optional = "from typing import Callable, Optional\n\n" ++
        "Handler = Callable[[\"Context\"], None]\n\n\n" ++
        "def run(callback: Optional[\"Handler\"], context: Context) -> None:\n" ++
        "    if callback is not None:\n        callback(context)\n\n\n" ++
        "def nullable(\n    callback: Callable[[\"Context\" | None], None],\n" ++
        "    context: Context | None,\n):\n    callback(context)\n";

    const mismatched = "from typing import Callable\n\n\n" ++
        "def run(callback: Callable[[\"Context\"], None], context: \"Other\") -> None:\n" ++
        "    callback(context)\n";

    const primitive = "from typing import Callable\n\n\n" ++
        "def run(callback: Callable[[\"int\"], None], value: \"int\") -> None:\n" ++
        "    callback(value)\n";

    const nullable_primitive = "from typing import Callable\n\n\n" ++
        "def run(callback: Callable[[int | None], None], value: int | None) -> None:\n" ++
        "    callback(value)\n";

    const unpaired_whole = "from typing import Callable\n\n\n" ++
        "def run(callback: \"Callable[[Context], None]\", count: int) -> None:\n" ++
        "    callback(count)\n";

    try testing.expect_quiet(@This(), .python, quoted_context);
    try testing.expect_quiet(@This(), .python, quoted_argument);
    try testing.expect_quiet(@This(), .python, quoted_both);
    try testing.expect_quiet(@This(), .python, quoted_whole);
    try testing.expect_quiet(@This(), .python, quoted_nested);
    try testing.expect_quiet(@This(), .python, quoted_optional);
    try expect_one(.python, mismatched);
    try expect_one(.python, primitive);
    try expect_one(.python, nullable_primitive);
    try expect_one(.python, unpaired_whole);
}

test "a python function whose last parameter is a callback is exempt even with a default" {
    const typed_default = "from typing import Callable\n\n\n" ++
        "def f(first: Callable[[int], None], value: int, " ++
        "last: Callable[[int], None] = helper) -> None:\n    first(value)\n    last(value)\n";

    const invoked_default = "from typing import Callable\n\n\n" ++
        "def f(first: Callable[[int], None], value: int, last=helper) -> None:\n" ++
        "    first(value)\n    last(value)\n";

    const optional_default = "from typing import Callable\n\n\n" ++
        "def f(first: Callable[[int], None], value: int, " ++
        "last: Callable[[int], None] | None = None) -> None:\n    first(value)\n";

    const kwonly_default = "from typing import Callable\n\n\n" ++
        "def f(first: Callable[[int], None], value: int, *, last=helper) -> None:\n" ++
        "    first(value)\n    last(value)\n";

    const extra_after = "from typing import Callable\n\n\n" ++
        "def f(first: Callable[[int], None], value: int, " ++
        "last: Callable[[int], None], extra=None) -> None:\n    first(value)\n    last(value)\n";

    const trailing_callbacks = "def g(first, second, *args):\n    first()\n    second(*args)\n";

    try testing.expect_quiet(@This(), .python, typed_default);
    try testing.expect_quiet(@This(), .python, invoked_default);
    try testing.expect_quiet(@This(), .python, optional_default);
    try testing.expect_quiet(@This(), .python, kwonly_default);
    try testing.expect_quiet(@This(), .python, trailing_callbacks);
    try expect_one(.python, extra_after);
}

test "a zig aligned or addrspace callback pointer pairs its context" {
    const aliased = "pub const DisplayCallback = ?*align(8) const fn (?*anyopaque) void;\n\n" ++
        "pub fn set(display_cb: DisplayCallback, display_ctx: ?*anyopaque) void {\n" ++
        "    _ = display_cb;\n    _ = display_ctx;\n}\n";

    const inline_align = "pub fn set(\n" ++
        "    display_cb: ?*align(8) const fn (?*anyopaque) void,\n" ++
        "    display_ctx: ?*anyopaque,\n) void {\n" ++
        "    _ = display_cb;\n    _ = display_ctx;\n}\n";

    const nested_align = "pub fn set(\n" ++
        "    display_cb: *align(@alignOf(u64)) const fn (?*anyopaque) void,\n" ++
        "    display_ctx: ?*anyopaque,\n) void {\n" ++
        "    _ = display_cb;\n    _ = display_ctx;\n}\n";

    const address_space = "pub fn set(\n" ++
        "    display_cb: *addrspace(.generic) const fn (?*anyopaque) void,\n" ++
        "    display_ctx: ?*anyopaque,\n) void {\n" ++
        "    _ = display_cb;\n    _ = display_ctx;\n}\n";

    const unpaired = "pub fn set(\n" ++
        "    display_cb: ?*align(8) const fn (?*anyopaque) void,\n" ++
        "    count: u32,\n) void {\n" ++
        "    _ = display_cb;\n    _ = count;\n}\n";

    try testing.expect_quiet(@This(), .zig, aliased);
    try testing.expect_quiet(@This(), .zig, inline_align);
    try testing.expect_quiet(@This(), .zig, nested_align);
    try testing.expect_quiet(@This(), .zig, address_space);
    try expect_one(.zig, unpaired);
}

test "a zig callback alias pairs a context named through its container" {
    const read_prepare = "pub const Read = struct {\n" ++
        "    pub const Options = struct { op: u64 };\n" ++
        "    const Callback = *const fn (replica: *Replica, options: Options) void;\n};\n\n" ++
        "pub fn read_prepare(replica: *Replica, callback: Read.Callback, " ++
        "options: Read.Options) void {\n    _ = replica;\n    _ = callback;\n" ++
        "    _ = options;\n}\n";

    const pointer_qualified = "pub const Read = struct {\n" ++
        "    pub const Options = struct { op: u64 };\n" ++
        "    pub const Callback = *const fn (options: *const Options) void;\n};\n\n" ++
        "pub fn read_prepare(callback: ?Read.Callback, options: *const Read.Options) void {\n" ++
        "    _ = callback;\n    _ = options;\n}\n";

    const wrong_container = "pub const Read = struct {\n" ++
        "    pub const Options = struct { op: u64 };\n" ++
        "    pub const Callback = *const fn (options: Options) void;\n};\n\n" ++
        "pub const Write = struct {\n    pub const Options = struct { op: u64 };\n};\n\n" ++
        "pub fn read_prepare(callback: Read.Callback, options: Write.Options) void {\n" ++
        "    _ = callback;\n    _ = options;\n}\n";

    try testing.expect_quiet(@This(), .zig, read_prepare);
    try testing.expect_quiet(@This(), .zig, pointer_qualified);
    try expect_one(.zig, wrong_container);
}

test "a javascript or typescript rest parameter after a callback still reports" {
    const typed = "export function b(cb: () => void, ...xs: number[]) {}\n" ++
        "export function c(cb: () => void, x = 1) {}\n";

    const untyped = "export function d(cb, ...xs) {\n    cb(xs);\n}\n";

    const required_before_rest = "export function e(cb: () => void, " ++
        "x: number, ...xs: number[]) {}\n";

    try testing.expect_anchors(@This(), .typescript, typed, &.{ .{ 1, 19 }, .{ 2, 19 } });
    try testing.expect_anchors(@This(), .javascript, untyped, &.{.{ 1, 19 }});
    try testing.expect_anchors(@This(), .typescript, required_before_rest, &.{.{ 1, 19 }});
}

test "a javascript new expression constructs and does not invoke a callback parameter" {
    const source = "export function make(Ctor, options) {\n    return new Ctor(options);\n}\n" ++
        "export function pack(form, Blob, limitError, boundary) {\n" ++
        "    limitError(new Blob([form]));\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{.{ 4, 34 }});
}

test "a javascript call to a shadowing nested parameter does not invoke the outer parameter" {
    const source = "export function load(urls, onLoad, onProgress) {\n" ++
        "    function step(onLoad) {\n        onLoad();\n    }\n    step(urls);\n}\n" ++
        "export function run(cb, value, done) {\n    cb(value);\n" ++
        "    [1].forEach(function (done) {\n        done();\n    });\n}\n";

    const closure_call = "export function wrap(cb, value) {\n" ++
        "    return () => cb(value);\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{.{ 7, 21 }});
    try testing.expect_anchors(@This(), .javascript, closure_call, &.{.{ 1, 22 }});
}

test "a typescript type parameter bound handles arrow types, unions, arrays, and return types" {
    const source = "export function a<T extends (x: number) => void>(fn: T, ms: number) {}\n" ++
        "export function b<T extends (x: number) => void>(fn: T | undefined, ms: number) {}\n" ++
        "export function c<V>(fn: Function, name: string, value: V): " ++
        "V extends Function ? 1 : 2 {\n    return null!;\n}\n" ++
        "export function d<F extends Function[]>(fns: F, name: string) {}\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 1, 50 },
        .{ 2, 50 },
        .{ 3, 22 },
    });
}

test "a typescript type parameter bound reads through a same-file callback alias" {
    const source = "type Decorator<T> = ((options?: T) => void) & { KEY: string };\n" ++
        "export function get<T extends Decorator<unknown>>(decorator: T, name: string) {}\n";

    const array_alias = "type Decorator<T> = ((options?: T) => void) & { KEY: string };\n" ++
        "export function get<T extends Decorator<unknown>[]>(decorators: T, name: string) {}\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{.{ 2, 51 }});
    try testing.expect_quiet(@This(), .typescript, array_alias);
}

test "a typescript context pairs through parenthesized unions and generic aliases" {
    const quiet = "interface Ctx { id: number }\n" ++
        "export function a(fn: ((c: Ctx) => void) | string, c: Ctx) {}\n" ++
        "type Reducer<S, A> = (state: S, action: A) => S;\n" ++
        "export function b<S, A>(reducer: Reducer<S, A>, initial: S) {}\n" ++
        "export function b2(reducer: Reducer<Ctx, number>, initial: Ctx) {}\n" ++
        "type Resolver = Record<string, unknown> | ((c: Ctx) => void);\n" ++
        "export function d(resolve: Resolver, c: Ctx) {}\n" ++
        "export function e(fn: (c: Ctx) => void, c: Ctx) {}\n";

    const unpaired = "interface Ctx { id: number }\n" ++
        "export function f(fn: ((c: Ctx) => void) | string, count: number) {}\n";

    try testing.expect_quiet(@This(), .typescript, quiet);
    try testing.expect_anchors(@This(), .typescript, unpaired, &.{.{ 2, 19 }});
}

test "a typescript union whose last named type is void does not pair as a context" {
    const source = "interface Ctx { id: number }\n" ++
        "export function a(cb: (c: Ctx | void) => void, c: Ctx | void) {}\n" ++
        "export function b(cb: (c: Ctx | null) => void, c: Ctx | null) {}\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 2, 19 },
        .{ 3, 19 },
    });
}

test "javascript and typescript invocation forms count as calling a parameter" {
    const source_javascript = "export function a(cb, x) { cb?.(x); }\n" ++
        "export function b(cb, x) { (cb)(x); }\n" ++
        "export function c(cb, x) { cb`${x}`; }\n";

    const source_typescript =
        "export function d(cb: unknown, x: number) { (cb as Function)(x); }\n" ++
        "export function e(cb: any, x: number) { cb!(x); }\n" ++
        "export function f(cb: any, x: number) { cb<number>(x); }\n";

    try testing.expect_anchors(@This(), .javascript, source_javascript, &.{
        .{ 1, 19 },
        .{ 2, 19 },
        .{ 3, 19 },
    });

    try testing.expect_anchors(@This(), .typescript, source_typescript, &.{
        .{ 1, 19 },
        .{ 2, 19 },
        .{ 3, 19 },
    });
}

test "a typescript optional or defaulted parameter still counts after a callback" {
    const optional_after =
        \\export function custom(check?: (data: any) => any, _params = {}, fatal?: boolean) {
        \\    return [check, _params, fatal];
        \\}
        \\
    ;

    const default_after =
        \\export function withDefault(cb: () => void, x = 1) {
        \\    cb();
        \\    return x;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, optional_after, &.{.{ 1, 24 }});
    try testing.expect_anchors(@This(), .typescript, default_after, &.{.{ 1, 29 }});
}

test "python awaitable and coroutine parameters are values rather than callbacks" {
    const quiet = "from typing import Awaitable, Coroutine\n\n" ++
        "async def run(task: Awaitable[int], timeout: float):\n" ++
        "    return await wait_for(task, timeout)\n\n" ++
        "async def run_coro(coro: Coroutine[None, None, int], timeout: float):\n" ++
        "    return await wait_for(coro, timeout)\n";

    const async_callback = "from typing import Awaitable, Callable\n\n" ++
        "async def run(cb: Callable[[], Awaitable[int]], timeout: float):\n" ++
        "    return await wait_for(cb(), timeout)\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try testing.expect_anchors(@This(), .python, async_callback, &.{.{ 3, 15 }});
}

test "javascript function expression passed as a call argument stays quiet like an arrow" {
    const passed = "app.param('id', function (req, res, next, id) {\n" ++
        "    next();\n    return id;\n});\n" ++
        "app.param('id', (req, res, next, id) => {\n    next();\n    return id;\n});\n";

    const bound = "const handle = function (cb, id) {\n    cb();\n    return id;\n};\n";

    try testing.expect_quiet(@This(), .javascript, passed);
    try testing.expect_anchors(@This(), .javascript, bound, &.{.{ 1, 26 }});
}

test "a shadowed typed parameter is not a callback in go, odin, rust, or python" {
    const go_source = "package p\n\nfunc f(flag bool, n int) int {\n\tif flag {\n" ++
        "\t\tflag := func(x int) int { return x }\n\t\treturn flag(n)\n\t}\n\treturn n\n}\n";

    const odin_source = "package p\n\nf :: proc(flag: bool, n: int) -> int {\n    if flag {\n" ++
        "        flag := proc(x: int) -> int { return x }\n        return flag(n)\n    }\n" ++
        "    return n\n}\n";

    const rust_source = "fn f(flag: bool, n: u32) -> u32 {\n    if flag {\n" ++
        "        let flag = |x: u32| x;\n        return flag(n);\n    }\n    n\n}\n";

    const py_source = "def f(flag: bool, n: int) -> int:\n    if flag:\n" ++
        "        flag = lambda x: x\n        return flag(n)\n    return n\n";

    try testing.expect_quiet(@This(), .go, go_source);
    try testing.expect_quiet(@This(), .odin, odin_source);
    try testing.expect_quiet(@This(), .rust, rust_source);
    try testing.expect_quiet(@This(), .python, py_source);
}

test "go any parameter invoked through a type assertion reports as a callback" {
    const firing = "package p\n\nfunc run(cb any, n int) {\n\tcb.(func(int))(n)\n}\n" ++
        "func run_iface(cb interface{}, n int) {\n\t(cb.(func(int)))(n)\n}\n";

    const shadowed = "package p\n\nfunc run(cb any, n int) {\n\tif n > 0 {\n" ++
        "\t\tcb := other\n\t\tcb.(func(int))(n)\n\t}\n}\n";

    try testing.expect_anchors(@This(), .go, firing, &.{ .{ 3, 10 }, .{ 6, 16 } });
    try testing.expect_quiet(@This(), .go, shadowed);
}

test "TIGER-1545 an interface shared by a group says nothing of its other parameters" {
    const go =
        \\package p
        \\
        \\type Handler func(int)
        \\
        \\func first(cb, n any)           { cb.(func(int))(1) }
        \\func middle(a, cb, n any)       { cb.(Handler)(1) }
        \\func other(a, cb any, n int)    { (cb.(func()))() }
        \\func last(a, cb, n any)         { cb.(func())(); n.(func())() }
        \\func handlers(cb, n Handler)    { cb(1) }
        \\func held(cb, n any)            { _ = cb.(func()) }
        \\func shadowed(cb, n any)        { for _, cb := range all { cb.(func())() } }
        \\func generic[F func()](cb, n F) { cb() }
        \\
    ;

    const odin =
        \\package p
        \\
        \\single :: proc(cb: any, n: int) { cb.(proc(value: int))(n) }
        \\paired :: proc(cb, n: any) { (cb.(proc(value: int)))(1) }
        \\shared :: proc(cb, n: proc(value: int)) { cb(1) }
        \\member :: proc(cb, n: any) { cb.call(1) }
        \\
    ;

    try testing.expect_anchors(@This(), .go, go, &.{ .{ 5, 12 }, .{ 6, 16 }, .{ 7, 15 } });
    try testing.expect_anchors(@This(), .odin, odin, &.{ .{ 3, 16 }, .{ 4, 16 } });
}

test "typescript overloaded function implementation is quiet while overloads report" {
    const source = "export function run(cb: () => void, n: number): void;\n" ++
        "export function run(cb: () => void, n: string): void;\n" ++
        "export function run(cb: () => void, n: number | string): void {\n" ++
        "    cb();\n    void n;\n}\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 1, 21 },
        .{ 2, 21 },
    });
}

test {
    _ = @import("callback_last_test.zig");
}

test "TIGER-1265 a default after a callback counts where the language allows another order" {
    const script =
        \\export function with_default(callback, options = {}) {
        \\    callback(options);
        \\}
        \\export function in_order(options = {}, callback) {
        \\    callback(options);
        \\}
        \\
    ;

    const odin =
        \\package p
        \\
        \\late :: proc(callback: proc(), count: int = 1) {
        \\    callback()
        \\}
        \\
        \\located :: proc(callback: proc(), loc := #caller_location) {
        \\    callback()
        \\}
        \\
    ;

    const python = "def with_default(callback, options=None):\n    callback(options)\n";

    try testing.expect_anchors(@This(), .javascript, script, &.{.{ 1, 30 }});
    try testing.expect_anchors(@This(), .odin, odin, &.{.{ 3, 14 }});
    try testing.expect_quiet(@This(), .python, python);
}

test "TIGER-1218 a type parameter bounded by a constructor type is a callback" {
    const source =
        \\function direct(make: new () => object, ms: number) { return [make, ms]; }
        \\function bound<C extends new () => object>(make: C, ms: number) { return [make, ms]; }
        \\function base<C extends abstract new () => object>(make: C, ms: number) { return ms; }
        \\function held<C extends (new () => object)[]>(make: C, ms: number) { return ms; }
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 1, 17 },
        .{ 2, 44 },
        .{ 3, 52 },
    });
}

test "TIGER-1673 a context pairs with the constructor type that takes it" {
    const source =
        \\type Factory = new (ctx: Ctx) => object;
        \\function run_new(make: new (ctx: Ctx) => object, ctx: Ctx) { return [make, ctx]; }
        \\function run_base(make: abstract new (ctx: Ctx) => object, ctx: Ctx) { return ctx; }
        \\function run_alias(make: Factory, ctx: Ctx) { return [make, ctx]; }
        \\function apart(make: new (other: Other) => object, ctx: Ctx) { return [make, ctx]; }
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, source, &.{.{ 5, 16 }});
}

test "TIGER-1547 an overload implementation is quiet under a string, computed, or default name" {
    const methods =
        \\class A {
        \\    'run'(cb: () => void, n: number): void;
        \\    run(cb: () => void, n: any): void { cb(); }
        \\    [k](cb: () => void, n: number): void;
        \\    [k](cb: () => void, n: any): void { cb(); }
        \\    'stop'(cb: () => void, n: any): void { cb(); }
        \\}
        \\
    ;

    const exported =
        \\export default function (cb: () => void, n: number): void;
        \\export default function (cb: () => void, n: any): void { cb(); }
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, methods, &.{
        .{ 2, 11 },
        .{ 4, 9 },
        .{ 6, 12 },
    });

    try testing.expect_anchors(@This(), .typescript, exported, &.{.{ 1, 26 }});
}

test "TIGER-1854 only the member right before a function makes it an overload implementation" {
    const members =
        \\class A {
        \\    run(cb: () => void, n: number): void;
        \\    // The implementation follows.
        \\    @bound run(cb: () => void, n: any): void { cb(); }
        \\    stop(cb: () => void, n: number): void;
        \\    start(cb: () => void, n: any): void { cb(); }
        \\    static {
        \\        function inner(cb: () => void, n: number): void;
        \\        function inner(cb: () => void, n: any): void { cb(); }
        \\    }
        \\}
        \\namespace N {
        \\    export function pad(cb: () => void, n: number): void;
        \\    export function pad(cb: () => void, n: any): void { cb(); }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .typescript, members, &.{
        .{ 2, 9 },
        .{ 5, 10 },
        .{ 6, 11 },
        .{ 8, 24 },
        .{ 13, 25 },
    });
}

test "TIGER-1904 the parameter order of an override is quiet" {
    const python =
        \\from collections.abc import Callable
        \\from typing import override
        \\
        \\
        \\class Child(Base):
        \\    @override
        \\    def later(self, callback: Callable[[], None], name: str) -> None:
        \\        callback()
        \\
        \\    def sooner(self, callback: Callable[[], None], name: str) -> None:
        \\        callback()
        \\
    ;

    const typescript =
        \\class Child extends Base {
        \\    override later(callback: () => void, name: string): void {
        \\        callback();
        \\    }
        \\
        \\    override link = (callback: () => void, name: string): void => {
        \\        callback();
        \\    };
        \\
        \\    sooner(callback: () => void, name: string): void {
        \\        callback();
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .python, python, &.{.{ 10, 22 }});
    try testing.expect_anchors(@This(), .typescript, typescript, &.{.{ 10, 12 }});
}
