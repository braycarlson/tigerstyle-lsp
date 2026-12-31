const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("control.zig");
const go_testing = @import("go_testing.zig");
const stream = scylla.stream;
const javascript_asserts = @import("javascript_asserts.zig");
const testing = @import("testing.zig");
const value_targets = @import("value_targets.zig");
const Category = scylla.View.Category;
const CallView = scylla.View.Call;
const CallsFunction = scylla.Calls.Function;
const ContainerView = scylla.View.Container;
const Context = @import("context.zig");
const Declarations = @import("declarations.zig");
const Enclosures = @import("enclosures.zig");
const Frame = @import("frame.zig");
const Front = scylla.Front;
const FunctionView = scylla.View.Function;
const JavascriptKind = scylla.javascript.Kind;
const Language = scylla.Language;
const Parameter = scylla.View.Parameter;
const Parameters = scylla.View.Parameters;
const PythonKind = scylla.python.Kind;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const Views = Context.Views;
const scan = scylla.scan;

const AliasCandidates = struct {
    context: *const Context,
    declarations: Views,
    functions: Views,
    structs: Views,

    pub fn next(candidates: *AliasCandidates) ?View {
        if (candidates.structs.next()) |held| {
            assert(held.category() == .@"struct");

            return held;
        }

        for (0..candidates.functions.remaining) |_| {
            const held = candidates.functions.next() orelse break;
            const function = held.as_function() orelse continue;
            if (function.body() == null) return held;
        }

        for (0..candidates.declarations.remaining) |_| {
            const held = candidates.declarations.next() orelse break;
            const parent = held.parent() orelse continue;

            assert(parent.index() < held.index());

            if (parent.category() == .file) return held;
            if (binds_in_a_file_block(candidates.context, parent)) return held;
            if (!exports_from_the_file(parent)) continue;
            if (declares_a_type(candidates.context, held)) return held;
        }

        return null;
    }
};

const Aliased = struct {
    bound: bool,
    text: []const u8,
};

const CalledTypes = struct {
    context: *const Context,
    functions: Views,
    held: ?Held,

    const Held = struct {
        function: FunctionView,
        parameters: Parameters,
    };

    pub fn next(called: *CalledTypes) ?[]const u8 {
        assert(called.functions.remaining <= called.functions.positions.len);

        const context = called.context;

        for (0..context.front.node_count() + 1) |_| {
            if (called.held) |*held| {
                if (held.parameters.next()) |parameter| {
                    if (called_type_of(context, held.function, parameter)) |name| return name;

                    continue;
                }

                called.held = null;
            }

            const view = called.functions.next() orelse return null;
            const function = view.as_function() orelse continue;

            called.held = .{ .function = function, .parameters = function.parameters() };
        }

        return null;
    }
};

const CallsWithin = struct {
    front: *const Front,
    ordered: bool,
    positions: []const u32,
    remaining: u32,
    span: Span,

    pub fn next(calls: *CallsWithin) ?View {
        assert(calls.remaining <= calls.positions.len);

        const first = calls.positions.len - calls.remaining;

        for (calls.positions[first..]) |position| {
            const call = calls.front.view(position).?;
            const held = call.span();

            calls.remaining -= 1;

            if (calls.ordered) {
                if (held.offset > calls.span.end()) break;
            }

            if (held.offset < calls.span.offset) continue;
            if (held.end() > calls.span.end()) continue;

            assert(call.category() == .call);

            return call;
        }

        calls.remaining = 0;

        return null;
    }
};

const Cutoff = struct {
    front: *const Front,
    offset: u32,

    fn starts_before(cutoff: Cutoff, position: u32) bool {
        assert(position < cutoff.front.node_count());

        return cutoff.front.view(position).?.span().offset < cutoff.offset;
    }
};

const FunctionsAndBoundLambdas = struct {
    context: *const Context,
    functions: Views,
    lambdas: Views,

    pub fn next(iterator: *FunctionsAndBoundLambdas) ?View {
        if (iterator.functions.next()) |function| {
            assert(function.category() == .function);

            return function;
        }

        for (0..iterator.lambdas.remaining) |_| {
            const lambda = iterator.lambdas.next() orelse return null;

            assert(lambda.category() == .lambda);

            if (bound_name_of(iterator.context, lambda) != null) return lambda;
        }

        return null;
    }
};

const Member = struct {
    separator: u8,
    text: []const u8,
};

const Quotes = enum {
    f_string,
    template,

    pub fn closes(quotes: Quotes, token: Token) bool {
        assert(token.length <= std.math.maxInt(u32) - token.offset);

        return switch (quotes) {
            .f_string => token.exact_kind(PythonKind) == .f_string_end,
            .template => token.exact_kind(JavascriptKind) == .template_end,
        };
    }

    pub fn opens(quotes: Quotes, token: Token) bool {
        assert(token.length <= std.math.maxInt(u32) - token.offset);

        return switch (quotes) {
            .f_string => token.exact_kind(PythonKind) == .f_string_start,
            .template => token.exact_kind(JavascriptKind) == .template_start,
        };
    }
};

const ReferencedNames = struct {
    members: TypeMembers,

    pub fn next(names: *ReferencedNames) ?[]const u8 {
        assert(names.members.count <= member_count_max);

        for (0..member_step_count_max + 2) |_| {
            const member = names.members.next() orelse return null;
            if (spells_a_sequence(member)) continue;
            if (referenced_name(member)) |name| return name;
        }

        return null;
    }
};

const TypeMembers = struct {
    count: u32,
    pending: [member_count_max]Member,
    quoted: bool,
    state: State,
    steps: u32,
    text: []const u8,

    const State = enum { done, walking, whole };

    fn inner_of(members: *const TypeMembers, separator: u8, spelled: []const u8) ?Member {
        assert(members.count < member_count_max);
        assert(spelled.len <= members.text.len);

        if (separator != union_bar) return .{ .separator = union_bar, .text = spelled };
        return wrapped_member(spelled);
    }

    fn push(members: *TypeMembers, member: *const Member) void {
        assert(members.count < member_count_max);
        assert(member.text.len <= members.text.len);

        members.pending[members.count] = member.*;
        members.count += 1;
    }

    fn unquoted(members: *const TypeMembers, spelled: []const u8) ?[]const u8 {
        assert(spelled.len <= members.text.len);

        if (!members.quoted) return null;
        return unquoted_of(spelled);
    }

    pub fn next(members: *TypeMembers) ?[]const u8 {
        assert(members.count <= member_count_max);
        assert(members.steps <= member_step_count_max);

        for (0..member_step_count_max + 2) |_| {
            switch (members.state) {
                .done => return null,
                .walking => {},
                .whole => {
                    members.state = .done;

                    return members.text;
                },
            }

            if (members.count == 0) {
                members.state = .done;

                return null;
            }

            if (members.steps == member_step_count_max) {
                members.state = .whole;

                continue;
            }

            members.count -= 1;
            members.steps += 1;

            const member = members.pending[members.count];
            const spelled = scan.trim_ascii(member.text);

            if (members.unquoted(spelled)) |inner| {
                members.push(&.{ .separator = union_bar, .text = inner });

                continue;
            }

            if (top_level_index(spelled, member.separator)) |split| {
                if (members.count + 2 > member_count_max) {
                    members.state = .whole;

                    continue;
                }

                members.push(&.{ .separator = member.separator, .text = spelled[split + 1 ..] });
                members.push(&.{ .separator = union_bar, .text = spelled[0..split] });

                continue;
            }

            const inner = members.inner_of(member.separator, spelled) orelse return spelled;

            members.push(&inner);
        }

        return null;
    }
};

const alias_depth_max: u32 = 8;
const array_suffix = "[]";
const arrow_marker = "=>";
const arrow_starts = "-=";
const as_word = "as";
const assert_word = "assert";
const assertion_head_count_max: u32 = 16;
const binding_word = "let";
const block_depth_max: u32 = 16;
const block_prefix_tokens_max: u32 = 4;
const block_prefix_words = [_][]const u8{ "const", "unsafe" };
const body_opener = '{';
const call_builtin = "@call";
const cast_depth_max: u32 = 8;

const comparison_names = [_][]const u8{
    "eq_",
    "expect_value",
    "is_",
    "is_not",
    "is_not_",
    "ne_",
};

const comparison_suffixes = [_][]const u8{ "_eq", "_ne" };
const comparison_word = "equal";

pub const condition_helpers = [_][]const u8{
    "#assert",
    "False",
    "Falsef",
    "True",
    "Truef",
    "assert",
    "assertFalse",
    "assertTrue",
    "assert_contextless",
    "assertf",
    "debug_assert",
    "ensure",
    "ensure_contextless",
    "ensuref",
    "expect",
    "expectf",
    "failUnless",
    "invariant",
    "ok",
    "prop_assert",
};

const const_word = "const";
const constant_binding = "::";
const debug_suffix = ".debug";

const diverging_types = [_][]const u8{
    "!",
    "Never",
    "NoReturn",
    "never",
    "typing.Never",
    "typing.NoReturn",
};

const double_underscore = "__";
const expect_word = "expect";
pub const falsehood_helpers = [_][]const u8{ "False", "Falsef", "assertFalse" };
const format_method = "fmt";
const generic_openers = "(<[";
const group_closers = ")]}>";
const group_openers = "([{<";
const implementation_target_word = "for";
const implementation_word = "impl";
const invariant_word = "invariant";
const js_builtin_asserts = [_][]const u8{ "assert", "expect", "invariant" };
const lifetime_mark = "'";

const literal_words = [_][]const u8{
    "Ellipsis",
    "False",
    "None",
    "NotImplemented",
    "True",
    "__debug__",
    "false",
    "iota",
    "nil",
    "null",
    "true",
    "undefined",
};

const member_count_max: u32 = 16;
const member_separator = ',';
const member_step_count_max: u32 = 64;
pub const modifier_count_max: u32 = 4;
const odin_context_helpers = [_][]const u8{ "expect", "expect_value", "expectf" };
const optional_names = [_][]const u8{ "Option", "Optional" };
const path_separators = ".:";
const private_prefix = "_";
const question_mark = "?";
const return_attribute_words = [_][]const u8{ "addrspace", "align", "callconv", "linksection" };
const satisfies_word = "satisfies";
const std_import = "@import(\"std\")";
const std_word = "std";
const strict_word = "strict";
const testing_namespace = "testing";
const testing_suffix = ".testing";
const type_arguments_scan_max: u32 = 128;

const zig_expectations = [_][]const u8{
    "expect",
    "expectApproxEqAbs",
    "expectApproxEqRel",
    "expectEqual",
    "expectEqualDeep",
    "expectEqualSentinel",
    "expectEqualSlices",
    "expectEqualStrings",
    "expectError",
    "expectFmt",
    "expectStringEndsWith",
    "expectStringStartsWith",
};

comptime {
    for (condition_helpers[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, condition_helpers[index], name));
    }

    for (falsehood_helpers[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, falsehood_helpers[index], name));
    }

    for (odin_context_helpers[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, odin_context_helpers[index], name));
    }
}

const sequence_names = [_][]const u8{
    "Array",
    "ArrayHashMap",
    "ArrayList",
    "ArrayListUnmanaged",
    "AutoArrayHashMap",
    "AutoHashMap",
    "BTreeMap",
    "BTreeSet",
    "BinaryHeap",
    "BoundedArray",
    "Collection",
    "DefaultDict",
    "Deque",
    "Dict",
    "EnumArray",
    "EnumMap",
    "FrozenSet",
    "HashMap",
    "HashSet",
    "Iterable",
    "Iterator",
    "LinkedList",
    "List",
    "Map",
    "Mapping",
    "MultiArrayList",
    "MutableMapping",
    "MutableSequence",
    "MutableSet",
    "OrderedDict",
    "ReadonlyArray",
    "ReadonlyMap",
    "ReadonlySet",
    "Record",
    "SegmentedList",
    "Sequence",
    "Set",
    "StringArrayHashMap",
    "StringHashMap",
    "Tuple",
    "Vec",
    "VecDeque",
    "WeakMap",
    "WeakSet",
    "defaultdict",
    "deque",
    "dict",
    "frozenset",
    "list",
    "set",
    "tuple",
};

const builtins_module = "builtins";
const sequence_openers = [_][]const u8{ "[", "map[" };
const sequence_prefix_count_max: u32 = 8;
const sequence_prefixes = [_][]const u8{ "&", "*", "?", "const ", "distinct ", "mut " };
const statement_terminator = ";";
const static_method_name = "staticmethod";
const string_constant_prefixes = "bBrRuU";
const string_quotes = "\"'";
const tab_stop_columns: u32 = 4;
const trait_implementation_words = [_][]const u8{ "for", "impl" };
const truth_words = [_][]const u8{ "1", "True", "not False", "true" };
const type_argument_openers = "<[";
const type_word = "type";
const union_bar = '|';
const union_name = "Union";
const value_binding = '=';
const where_word = "where";
const bound_wrapper_depth_max: u32 = 16;
const panic_guard_depth_max: u32 = 4;
const string_quotes_length: u32 = 2;
const panic_names = [_][]const u8{ "@compileError", "@panic", "panic" };
const panic_paths = [_][]const u8{ "core::panic", "std.debug.panic", "std::panic" };

pub fn implements_a_trait(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);

    if (context.front.language != .rust) return false;

    var frames = Frame.covering(context, token);

    for (0..context.front.node_count()) |_| {
        const covering = frames.next() orelse return false;

        assert(covering.frame.covers(token));

        if (opens_a_trait_implementation(covering.frame.opening_line(context))) return true;
        if (continues_a_trait_implementation(context, covering.frame)) return true;
    }

    return false;
}

fn continues_a_trait_implementation(context: *const Context, frame: Frame) bool {
    assert(frame.start < context.tokens.len);

    const tokens = context.tokens;
    const end = @min(frame.start, @as(u32, @intCast(tokens.len)));
    if (frame.header >= end) return false;
    if (!std.mem.eql(u8, context.text(tokens[frame.header]), implementation_word)) return false;

    var depth: u32 = 0;

    for (tokens[frame.header..end]) |token| {
        const text = context.text(token);
        if (std.mem.eql(u8, text, where_word)) return false;

        if (token.kind == .punctuation) {
            if (std.mem.allEqual(u8, text, '<')) depth += token.length;
            if (std.mem.allEqual(u8, text, '>')) depth -|= token.length;
        }

        if (depth > 0) continue;
        if (std.mem.eql(u8, text, implementation_target_word)) return true;
    }

    return false;
}

fn opens_a_trait_implementation(opening: []const u8) bool {
    comptime assert(trait_implementation_words.len > 0);

    assert(std.mem.findScalar(u8, opening, '\n') == null);

    for (trait_implementation_words) |word| {
        if (!scan.find_word(&.{ .haystack = opening, .name = word })) return false;
    }

    return true;
}

pub fn formats_for_a_trait(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);

    const callable = function.as_function() orelse return false;
    const named = callable.name_token() orelse return false;
    const token = context.lexer_index_at(context.front_token(named).offset) orelse return false;

    assert(token < context.tokens.len);
    assert(context.tokens[token].offset == context.front_token(named).offset);

    if (!std.mem.eql(u8, context.text(context.tokens[token]), format_method)) return false;
    return implements_a_trait(context, token);
}

pub fn tail_site(context: *const Context, block: View) ?View {
    assert(block.span().end() <= context.source.len);

    if (!context.conventions.returns_tail_expression) return null;

    const last = block.children().last() orelse return null;

    assert(last.index() > block.index());

    switch (last.category()) {
        .attribute, .branch, .declaration, .import, .loop, .match, .@"return" => return null,
        else => {},
    }

    const extent = last.span();
    const body = context.tokens_in(extent);
    if (invokes_a_macro(body)) return null;

    if (body.len > 0) {
        if (body[body.len - 1].is_punctuation(.semicolon)) return null;
    }

    const after = context.lexer_index_from(extent.end());

    if (after < context.tokens.len) {
        if (context.tokens[after].is_punctuation(.semicolon)) return null;
    }

    assert(last.category() != .@"return");

    return last;
}

fn invokes_a_macro(body: []const Token) bool {
    if (body.len < 2) return false;

    assert(body[0].offset <= body[1].offset);

    if (body[0].kind != .identifier) return false;
    return body[1].is_punctuation(.bang);
}

pub fn opens_with_a_word(context: *const Context, frame: Frame, words: []const []const u8) bool {
    if (words.len == 0) return false;
    if (frame.start <= frame.header) return false;

    assert(frame.header < frame.start);
    assert(frame.header < context.tokens.len);

    return scan.word_listed(words, context.text(context.tokens[frame.header]));
}

pub fn suspends_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(text.len == token.length);

    if (token.kind == .keyword) {
        if (!scan.word_listed(context.conventions.suspension_words, text)) return false;
        if (!scan.word_listed(context.conventions.suspension_words_postfix, text)) return true;
        if (index == 0) return false;
        return context.tokens[index - 1].is_punctuation(.dot);
    }

    if (token.kind != .identifier) return false;
    if (!scan.word_listed(context.conventions.suspension_methods, text)) return false;
    if (index == 0) return false;
    if (index + 1 == context.tokens.len) return false;
    if (!context.tokens[index - 1].is_punctuation(.dot)) return false;
    return context.tokens[index + 1].is_punctuation(.paren_open);
}

pub fn column_after(columns: u32, byte: u8) u32 {
    assert(columns <= std.math.maxInt(u32) - tab_stop_columns);
    assert(byte != '\n');

    if (byte == '\t') {
        const tabbed = columns + tab_stop_columns - columns % tab_stop_columns;

        assert(tabbed > columns);
        assert(tabbed % tab_stop_columns == 0);

        return tabbed;
    }

    if (byte & 0xc0 == 0x80) return columns;
    return columns + 1;
}

pub fn in_signature(context: *const Context, offset: u32) bool {
    assert(offset <= context.source.len);

    return signature_owner(context, offset) != null;
}

pub fn interpolates(options: *const struct { name: []const u8, text: []const u8 }) bool {
    assert(options.name.len > 0);

    var cursor: u32 = 0;

    for (0..options.text.len) |_| {
        const found = std.mem.findPos(u8, options.text, cursor, options.name) orelse return false;
        const end = found + options.name.len;

        assert(end <= options.text.len);

        cursor = @intCast(end);

        if (found == 0) continue;
        if (end == options.text.len) continue;

        if (options.text[end] == '$') {
            if (counts_in_a_field(options.text, @intCast(found))) return true;

            continue;
        }

        if (options.text[found - 1] != '{') continue;

        if (found >= 2) {
            if (options.text[found - 2] == '{') continue;
        }

        if (options.text[end] == '}') return true;
        if (options.text[end] == ':') return true;
    }

    return false;
}

fn counts_in_a_field(text: []const u8, found: u32) bool {
    assert(found > 0);
    assert(found < text.len);

    var cursor = found;

    for (0..found) |_| {
        if (!std.ascii.isDigit(text[cursor - 1])) break;

        cursor -= 1;

        if (cursor == 0) return false;
    }

    const before = text[cursor - 1];
    if (std.ascii.isAlphanumeric(before)) return false;
    if (before == '_') return false;

    var specified = false;

    for (0..cursor) |_| {
        cursor -= 1;

        switch (text[cursor]) {
            ':' => specified = true,
            '}' => return false,
            '{' => {
                if (cursor == 0) return specified;
                return specified and text[cursor - 1] != '{';
            },
            else => {},
        }
    }

    return false;
}

pub fn function_returns_a_value(context: *const Context, function: *const CallsFunction) bool {
    if (!function.value) return false;

    const held = context.view(function.node).as_function() orelse return true;
    const span = returns_span(context, held) orelse return true;

    assert(span.end() <= context.source.len);

    const spelled = span.text(context.source);
    if (scan.word_listed(&diverging_types, spelled)) return false;
    return scylla.Calls.is_value(spelled);
}

pub fn returns_span(context: *const Context, function: FunctionView) ?Span {
    assert(function.view.span().end() <= context.source.len);

    const span = function.returns_span() orelse return null;
    if (context.front.language != .zig) return span;

    const start = context.lexer_index_at(span.offset) orelse return span;
    if (start < 2) return span;
    if (!opens_a_return_attribute(context, start - 2)) return span;

    const first = return_type_start(context, start - 2) orelse return null;
    const end = return_type_end(context, function);
    const offset = context.tokens[first].offset;
    if (offset >= end) return null;

    const text = scan.trim_ascii(context.source[offset..end]);

    assert(text.len <= end - offset);

    return .{ .offset = offset, .length = @intCast(text.len) };
}

fn opens_a_return_attribute(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    if (index + 1 >= tokens.len) return false;
    if (!tokens[index + 1].is_punctuation(.paren_open)) return false;
    return scan.word_listed(&return_attribute_words, context.text(tokens[index]));
}

fn return_type_start(context: *const Context, word: u32) ?u32 {
    assert(opens_a_return_attribute(context, word));

    var index = word;

    for (0..return_attribute_words.len) |_| {
        if (!opens_a_return_attribute(context, index)) break;

        const close = context.pairs.partner_of(index + 1) orelse return null;

        assert(close > index);

        index = close + 1;
    }

    if (index >= context.tokens.len) return null;
    assert(index >= word);

    return index;
}

fn return_type_end(context: *const Context, function: FunctionView) u32 {
    assert(function.view.span().end() <= context.source.len);

    const span = function.view.span();

    assert(span.end() <= context.source.len);

    if (function.view.child_first_of(.block)) |body| return body.span().offset;

    const text = scan.trim_ascii(span.text(context.source));
    const bare = std.mem.trimEnd(u8, text, ";");
    const end = span.offset + @as(u32, @intCast(bare.len));

    assert(end <= span.end());

    return end;
}

pub fn runs_after(
    context: *const Context,
    options: struct { after: u32, name: Span, owner: View },
) bool {
    assert(options.after <= context.source.len);
    assert(options.name.end() <= context.source.len);

    const scope = options.owner.span();
    if (options.name.offset < scope.offset) return false;
    if (options.name.end() > scope.end()) return false;
    if (options.name.offset >= options.after) return true;
    if (context.front.language == .rust) return false;

    const function = context.function_at(options.name.offset) orelse return false;
    return function.index() != options.owner.index();
}

pub fn signature_owner(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);

    for (Context.callable_categories) |category| {
        const slot = Enclosures.slot_of(category).?;
        var outermost: ?View = null;

        var outward = context.enclosures.outward(context.front, .{
            .offset = offset,
            .slot = slot,
        });

        for (0..outward.positions.len + 1) |_| {
            const function = context.view(outward.next() orelse break);

            assert(function.category() == category);

            if (function.signature_covers(offset)) outermost = function;
        }

        if (outermost) |function| return function;
    }

    return null;
}

pub fn literal_span(context: *const Context, index: u32) Span {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const quotes = quotes_of(context.front.language) orelse return token.span();
    if (!quotes.opens(token)) return token.span();

    var depth: u32 = 0;
    var end = token.end();

    for (context.tokens[index..]) |piece| {
        depth = quote_depth(quotes, depth, piece);
        end = piece.end();

        if (depth == 0) break;
    }

    assert(end > token.offset);
    assert(end <= context.source.len);

    return .{ .offset = token.offset, .length = end - token.offset };
}

pub fn literal_start_of(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    const quotes = quotes_of(context.front.language) orelse return index;
    if (!quotes.closes(tokens[index])) return index;

    var depth: u32 = 0;
    var cursor = index + 1;

    while (cursor > 0) {
        cursor -= 1;

        if (quotes.closes(tokens[cursor])) depth += 1;
        if (!quotes.opens(tokens[cursor])) continue;

        assert(depth > 0);

        depth -= 1;

        if (depth == 0) return cursor;
    }

    assert(cursor == 0);

    return index;
}

pub fn quote_depth(quotes: Quotes, depth: u32, token: Token) u32 {
    assert(depth < std.math.maxInt(u32));
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (quotes.opens(token)) return depth + 1;
    if (quotes.closes(token)) return depth -| 1;
    return depth;
}

pub fn quotes_of(language: Language) ?Quotes {
    return switch (language) {
        .javascript, .typescript => .template,
        .python => .f_string,
        else => null,
    };
}

pub fn is_literal_constant(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const literal = scan.word_in(&literal_words, text);

    if (literal) assert(text.len > 0);

    return literal;
}

pub fn is_primitive_type(context: *const Context, text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    for (context.grammar.primitive_types) |marker| {
        assert(marker.len > 0);

        if (std.mem.endsWith(u8, marker, "*")) {
            if (std.mem.startsWith(u8, text, marker[0 .. marker.len - 1])) return true;

            continue;
        }

        if (std.mem.eql(u8, text, marker)) return true;
    }

    return false;
}

pub fn is_type_level(context: *const Context, frame: Frame) bool {
    assert(frame.header < context.tokens.len);

    if (returns_a_namespace(context, frame)) return true;
    if (!context.conventions.types_are_values) return false;

    const first = frame.header + 1;
    const last = @min(frame.start, @as(u32, @intCast(context.tokens.len)));
    if (first >= last) return false;

    for (context.tokens[first..last], first..) |token, offset| {
        assert(offset > 0);

        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), type_word)) continue;
        if (context.tokens[offset - 1].is_punctuation(.colon)) return true;
    }

    return false;
}

fn returns_a_namespace(context: *const Context, frame: Frame) bool {
    if (!context.conventions.types_are_values) return false;
    if (frame.start < 2) return false;

    assert(frame.header < context.tokens.len);
    assert(frame.start <= context.tokens.len);

    const spelled = context.tokens[frame.start - 1];
    const closing = context.tokens[frame.start - 2];

    if (spelled.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(spelled), type_word)) return false;
    return closing.is_punctuation(.paren_close);
}

pub fn assert_arguments(context: *const Context, index: u32) ?Context.TokenRange {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_keyword(.assert) or context.tokens[index].kind == .identifier);

    const line = assertion_line_end(context, index + 1);
    var open = index + 1;

    if (skips_a_bang(context, .{ .line = line, .open = open })) open += 1;
    if (skips_a_method(context, .{ .line = line, .open = open })) open += 2;
    if (skips_strict_member(context, .{ .index = index, .line = line, .open = open })) open += 2;

    var skipped_type_arguments = false;

    if (skips_type_arguments(context, open)) |after| {
        open = after;
        skipped_type_arguments = true;
    }

    if (open < context.tokens.len) {
        const reached = open < line or skipped_type_arguments;

        if (reached) {
            if (context.tokens[open].is_punctuation(.paren_open)) {
                const group = context.pairs.arguments_of(open) orelse return null;

                assert(group.first == open);

                const whole = skipped_type_arguments or
                    arguments_whole(context, .{ .close = group.last, .line = line });
                const grouped: Context.TokenRange = .{ .end = group.last + 1, .start = open };

                if (whole) return grouped;
                if (calls_an_assertion_helper(context, index)) return grouped;
            }
        }
    }

    if (!context.conventions.assertions_omit_parentheses) return null;
    if (open >= line) return null;
    return .{ .end = line, .start = open };
}

fn skips_strict_member(
    context: *const Context,
    options: struct { index: u32, line: u32, open: u32 },
) bool {
    assert(options.index < context.tokens.len);
    assert(options.open <= options.line);

    if (context.front.language != .javascript) {
        if (context.front.language != .typescript) return false;
    }

    if (options.open != options.index + 3) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[options.index + 2]), strict_word)) {
        return false;
    }

    return skips_a_method(context, .{ .line = options.line, .open = options.open });
}

fn opening_paren_after(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const next = context.significant_after(index) orelse return null;
    if (context.tokens[next].is_punctuation(.paren_open)) return next;

    return null;
}

fn skips_type_arguments(context: *const Context, open: u32) ?u32 {
    assert(open <= context.tokens.len);

    if (context.front.language != .typescript) return null;
    if (open >= context.tokens.len) return null;
    if (!context.tokens[open].is_punctuation(.less)) return null;

    var angle_depth: u32 = 0;
    var group_depth: u32 = 0;
    var cursor = open;

    for (0..type_arguments_scan_max) |_| {
        if (cursor >= context.tokens.len) return null;

        const token = context.tokens[cursor];
        const text = context.text(token);

        if (token.is_punctuation(.semicolon)) return null;

        const breaks_a_type = group_depth == 0 and token.kind == .punctuation and
            !std.mem.eql(u8, text, arrow_marker);

        if (token.opens_a_group_or_block()) {
            group_depth += 1;
        } else if (token.closes_a_group_or_block()) {
            group_depth -|= 1;
        } else if (breaks_a_type) {
            if (std.mem.allEqual(u8, text, '<')) {
                angle_depth += token.length;
            } else if (std.mem.allEqual(u8, text, '>')) {
                angle_depth -|= token.length;

                if (angle_depth == 0) return opening_paren_after(context, cursor);
            } else {}
        } else {}

        cursor += 1;
    }

    return null;
}

pub fn is_condition_helper(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    if (name.len == 0) return false;
    return scan.word_in(&condition_helpers, name);
}

pub fn is_falsehood_helper(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    if (name.len == 0) return false;
    return scan.word_in(&falsehood_helpers, name);
}

pub fn asserts_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.tokens[index].is_keyword(.assert)) return true;
    if (zig_alias_target(context, index) != null) return true;
    return context.calls_an_expectation_alias(index);
}

pub fn assertion_helper_name(context: *const Context, index: u32) []const u8 {
    assert(index < context.tokens.len);

    if (zig_alias_target(context, index)) |target| return target;
    if (context.expectation_alias_target(index)) |target| return target;

    const tokens = context.tokens;
    const is_script = context.front.language == .javascript or
        context.front.language == .typescript;

    const reaches_field = index + 2 < tokens.len and
        tokens[index + 1].is_punctuation(.dot) and
        tokens[index + 2].kind == .identifier;

    if (reaches_field) {
        const first = context.text(tokens[index + 2]);

        if (is_script) {
            if (std.mem.eql(u8, first, strict_word)) {
                const reaches_member = index + 4 < tokens.len and
                    tokens[index + 3].is_punctuation(.dot) and
                    tokens[index + 4].kind == .identifier;

                if (reaches_member) {
                    return context.text(tokens[index + 4]);
                }

                return assert_word;
            }
        }

        return first;
    }

    const name = context.text(tokens[index]);

    if (is_script) {
        if (!scan.word_in(&js_builtin_asserts, name)) {
            const span = tokens[index].span();

            if (javascript_asserts.target_of(context.front, context.source, span)) |target| {
                return target;
            }
        }
    }

    return name;
}

pub fn matches_through_a_receiver(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!std.mem.eql(u8, context.text(context.tokens[index]), expect_word)) return false;
    if (index == 0) return false;
    if (!context.tokens[index - 1].is_punctuation(.dot)) return false;
    if (context.front.language == .odin) return false;
    if (index < 2) return true;
    if (context.front.language != .zig) return true;

    const receiver = context.tokens[index - 2];

    assert(receiver.offset < context.tokens[index].offset);

    if (std.mem.eql(u8, context.text(receiver), testing_namespace)) return false;
    return !zig_is_testing_receiver(context, index - 2);
}

pub fn zig_is_testing_receiver(context: *const Context, receiver_index: u32) bool {
    assert(context.front.language == .zig);
    assert(receiver_index < context.tokens.len);

    const receiver = context.tokens[receiver_index];
    if (receiver.kind != .identifier) return false;

    if (receiver_index > 0) {
        if (context.tokens[receiver_index - 1].is_punctuation(.dot)) return false;
    }

    return zig_is_namespace_alias(context, receiver.span(), testing_suffix);
}

pub fn zig_alias_target(context: *const Context, index: u32) ?[]const u8 {
    assert(index < context.tokens.len);

    if (context.front.language != .zig) return null;
    if (index + 1 >= context.tokens.len) return null;
    if (!context.tokens[index + 1].is_punctuation(.paren_open)) return null;

    const token = context.tokens[index];
    if (token.kind != .identifier) return null;

    if (index > 0) {
        if (context.tokens[index - 1].is_punctuation(.dot)) return null;
    }

    var current = token.span();

    for (0..alias_depth_max) |_| {
        const value = zig_constant_value(context, current) orelse return null;
        const text = scan.trim_ascii(value.text(context.source));

        if (std.mem.findScalarLast(u8, text, '.')) |dot| {
            assert(dot < text.len);

            return zig_member_target(context, value, &.{
                .member = scan.trim_ascii(text[dot + 1 ..]),
                .qualifier = scan.trim_ascii(text[0..dot]),
            });
        }

        current = single_identifier_span(context, value, text) orelse return null;
    }

    return null;
}

fn zig_member_target(
    context: *const Context,
    value: View,
    parts: *const struct { member: []const u8, qualifier: []const u8 },
) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(value.span().end() <= context.source.len);

    if (parts.member.len == 0) return null;
    if (parts.qualifier.len == 0) return null;

    if (scan.word_in(&zig_expectations, parts.member)) {
        if (zig_qualifier_is_namespace(context, value, &.{
            .qualifier = parts.qualifier,
            .suffix = testing_suffix,
        })) {
            return parts.member;
        }

        return null;
    }

    if (std.mem.eql(u8, parts.member, assert_word)) {
        if (zig_qualifier_is_namespace(context, value, &.{
            .qualifier = parts.qualifier,
            .suffix = debug_suffix,
        })) {
            return assert_word;
        }
    }

    return null;
}

fn zig_qualifier_is_namespace(
    context: *const Context,
    value: View,
    options: *const struct { qualifier: []const u8, suffix: []const u8 },
) bool {
    assert(context.front.language == .zig);
    assert(options.qualifier.len > 0);
    assert(options.suffix.len > 1);

    if (std.mem.eql(u8, options.qualifier, options.suffix[1..])) return true;

    if (zig_value_has_std_member(context, value, &.{
        .suffix = options.suffix,
        .text = options.qualifier,
    })) {
        return true;
    }

    const first = single_identifier_span(context, value, options.qualifier) orelse return false;

    return zig_is_namespace_alias(context, first, options.suffix);
}

fn zig_is_namespace_alias(context: *const Context, span: Span, suffix: []const u8) bool {
    assert(context.front.language == .zig);
    assert(span.end() <= context.source.len);
    assert(suffix.len > 1);

    var current = span;

    for (0..alias_depth_max) |_| {
        const value = zig_constant_value(context, current) orelse return false;
        const text = scan.trim_ascii(value.text(context.source));

        if (zig_value_has_std_member(context, value, &.{
            .suffix = suffix,
            .text = text,
        })) {
            return true;
        }

        current = single_identifier_span(context, value, text) orelse return false;
    }

    return false;
}

fn zig_value_has_std_member(
    context: *const Context,
    value: View,
    options: *const struct { suffix: []const u8, text: []const u8 },
) bool {
    assert(context.front.language == .zig);
    assert(value.span().end() <= context.source.len);
    assert(options.suffix.len > 1);

    if (!std.mem.endsWith(u8, options.text, options.suffix)) return false;

    const prefix = scan.trim_ascii(options.text[0 .. options.text.len - options.suffix.len]);
    if (prefix.len == 0) return false;
    if (std.mem.eql(u8, prefix, std_word)) return true;
    if (std.mem.eql(u8, prefix, std_import)) return true;

    const first = single_identifier_span(context, value, prefix) orelse return false;

    return zig_is_std_namespace(context, first);
}

fn zig_is_std_namespace(context: *const Context, span: Span) bool {
    assert(context.front.language == .zig);
    assert(span.end() <= context.source.len);

    var current = span;

    for (0..alias_depth_max) |_| {
        const value = zig_constant_value(context, current) orelse return false;
        const text = scan.trim_ascii(value.text(context.source));

        if (std.mem.eql(u8, text, std_word)) return true;
        if (std.mem.eql(u8, text, std_import)) return true;

        current = single_identifier_span(context, value, text) orelse return false;
    }

    return false;
}

fn zig_constant_value(context: *const Context, span: Span) ?View {
    assert(context.front.language == .zig);
    assert(span.end() <= context.source.len);

    const bindings = context.front.bindings();
    const found = bindings.reference_bound_named(span) orelse return null;
    const reference = bindings.reference_at(found);
    const binding = bindings.at(reference.resolution.bound);

    switch (binding.class) {
        .field, .function, .parameter => return null,
        else => {},
    }

    if (binding.node >= context.front.node_count()) return null;

    const declaring = context.view(binding.node).declaring_of();
    const declaration = declaring.as_declaration() orelse return null;
    if (!declaration.is_constant()) return null;
    return declaration.value();
}

fn single_identifier_span(context: *const Context, value: View, text: []const u8) ?Span {
    assert(value.span().end() <= context.source.len);
    assert(text.len <= value.span().length);

    const first = context.lexer_index_from(value.span().offset);
    if (first >= context.tokens.len) return null;

    const token = context.tokens[first];
    if (token.kind != .identifier) return null;
    if (!std.mem.eql(u8, context.text(token), text)) return null;
    return token.span();
}

pub fn peel_assertion_wrapper(
    context: *const Context,
    range: Context.TokenRange,
) ?Context.TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (context.front.language == .rust) return peel_rust_block(context, range);
    if (context.front.language == .typescript) return peel_typescript_cast(context, range);
    return null;
}

fn peel_rust_block(context: *const Context, range: Context.TokenRange) ?Context.TokenRange {
    assert(context.front.language == .rust);
    assert(range.start < range.end);

    const open = rust_block_open(context, range) orelse return null;
    if (open + 2 >= range.end) return null;

    const close = matching_block_end(context, .{
        .end = range.end,
        .open = open,
    }) orelse return null;

    if (close != range.end - 1) return null;

    const inside: Context.TokenRange = .{ .end = close, .start = open + 1 };
    if (control.top_level_punctuation(context, inside, .semicolon) != null) return null;
    return inside;
}

fn rust_block_open(context: *const Context, range: Context.TokenRange) ?u32 {
    assert(context.front.language == .rust);
    assert(range.start < range.end);

    var cursor = range.start;
    var labelled = false;

    for (0..block_prefix_tokens_max) |_| {
        const token = context.tokens[cursor];
        if (token.kind == .block_start) return cursor;

        const text = context.text(token);
        const labels = std.mem.startsWith(u8, text, lifetime_mark);
        const allowed = labels or labelled or scan.word_in(&block_prefix_words, text);
        if (!allowed) return null;

        labelled = labelled or labels;

        cursor = stream.significant_next(
            context.tokens,
            .{ .from = cursor + 1, .until = range.end },
        ) orelse return null;
    }

    return null;
}

fn matching_block_end(context: *const Context, bounds: struct { end: u32, open: u32 }) ?u32 {
    assert(bounds.open < bounds.end);
    assert(context.tokens[bounds.open].kind == .block_start);

    if (context.pairs.partner_of(bounds.open)) |closed| {
        if (closed > bounds.open) {
            if (closed < bounds.end) return closed;
        }
    }

    var depth: u32 = 1;

    for (context.tokens[bounds.open + 1 .. bounds.end], bounds.open + 1..) |token, position| {
        if (token.kind == .block_start) {
            depth += 1;
        } else if (token.kind == .block_end) {
            depth -= 1;

            if (depth == 0) return @intCast(position);
        } else {}
    }

    return null;
}

fn peel_typescript_cast(context: *const Context, range: Context.TokenRange) ?Context.TokenRange {
    assert(context.front.language == .typescript);
    assert(range.start < range.end);

    if (ts_type_assertion_operand(context, range)) |operand| {
        return .{ .end = range.end, .start = operand };
    }

    if (range.end > range.start + 1) {
        if (context.tokens[range.end - 1].is_punctuation(.bang)) {
            return .{ .end = range.end - 1, .start = range.start };
        }
    }

    if (ts_trailing_cast_start(context, range)) |cast_start| {
        return .{ .end = cast_start, .start = range.start };
    }

    return null;
}

fn ts_type_assertion_operand(context: *const Context, range: Context.TokenRange) ?u32 {
    assert(context.front.language == .typescript);
    assert(range.start < range.end);

    const token = context.tokens[range.start];
    if (!token.is_punctuation(.less)) return null;
    if (token.length != 1) return null;

    const type_arguments = context.view_at(.type, token.offset) orelse return null;
    if (type_arguments.javascript.kind() != .type_arguments) return null;

    const parent = type_arguments.parent() orelse return null;
    if (parent.javascript.kind() != .type_assertion) return null;
    if (parent.span().end() < context.tokens[range.end - 1].end()) return null;

    const after = context.lexer_index_from(type_arguments.span().end());
    if (after <= range.start) return null;
    if (after >= range.end) return null;
    return stream.significant_next(context.tokens, .{ .from = after, .until = range.end });
}

fn ts_trailing_cast_start(context: *const Context, range: Context.TokenRange) ?u32 {
    assert(context.front.language == .typescript);
    assert(range.start < range.end);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, position| {
        const offset: u32 = @intCast(position);

        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (offset == range.start) continue;
        if (ts_spans_whole_cast(context, range, offset)) return offset;
    }

    return null;
}

fn ts_spans_whole_cast(context: *const Context, range: Context.TokenRange, offset: u32) bool {
    assert(offset > range.start);
    assert(offset < range.end);

    const token = context.tokens[offset];
    const word_like = token.kind == .identifier or token.is_keyword(.other);
    const is_as = word_like and std.mem.eql(u8, context.text(token), as_word);

    if (!is_as) {
        const is_satisfies = word_like and std.mem.eql(u8, context.text(token), satisfies_word);
        if (!is_satisfies) return false;
    }

    const after = ts_cast_suffix_end(context, .{
        .cursor = offset,
        .end = range.end,
    }) orelse return false;

    if (stream.significant_next(context.tokens, .{ .from = after, .until = range.end }) != null) {
        return false;
    }

    const next = stream.significant_next(
        context.tokens,
        .{ .from = offset + 1, .until = range.end },
    ) orelse return false;

    const asserts_const = is_as and context.tokens[next].is_keyword(.constant) and
        std.mem.eql(u8, context.text(context.tokens[next]), const_word);

    if (asserts_const) {
        return true;
    }

    const type_view = context.view_at(.type, context.tokens[next].offset) orelse return false;
    const parent = type_view.parent() orelse return false;
    return parent.span().offset == context.tokens[range.start].offset;
}

fn ts_cast_suffix_end(context: *const Context, bounds: struct { cursor: u32, end: u32 }) ?u32 {
    assert(bounds.cursor <= bounds.end);
    assert(bounds.end <= context.tokens.len);

    var current = bounds.cursor;
    var advanced = false;

    for (0..cast_depth_max) |_| {
        const keyword_index = stream.significant_next(
            context.tokens,
            .{ .from = current, .until = bounds.end },
        ) orelse break;

        const token = context.tokens[keyword_index];
        const word_like = token.kind == .identifier or token.is_keyword(.other);
        const is_as = word_like and std.mem.eql(u8, context.text(token), as_word);

        if (!is_as) {
            const is_satisfies = word_like and std.mem.eql(u8, context.text(token), satisfies_word);
            if (!is_satisfies) break;
        }

        const next = stream.significant_next(
            context.tokens,
            .{ .from = keyword_index + 1, .until = bounds.end },
        ) orelse break;

        const asserts_const = is_as and context.tokens[next].is_keyword(.constant) and
            std.mem.eql(u8, context.text(context.tokens[next]), const_word);

        if (asserts_const) {
            current = next + 1;
            advanced = true;

            continue;
        }

        const type_view = context.view_at(.type, context.tokens[next].offset) orelse break;
        const parent = type_view.parent() orelse break;
        const parent_kind = parent.javascript.kind();

        if (parent_kind != .as_expression) {
            if (parent_kind != .satisfies_expression) break;
        }

        const after = context.lexer_index_from(type_view.span().end());
        if (after <= next) break;
        if (after > bounds.end) break;

        current = after;
        advanced = true;
    }

    return if (advanced) current else null;
}

fn calls_an_assertion_helper(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_keyword(.assert) or context.tokens[index].kind == .identifier);

    return !std.mem.eql(u8, context.text(context.tokens[index]), assert_word);
}

fn skips_a_bang(context: *const Context, options: struct { line: u32, open: u32 }) bool {
    assert(options.open <= options.line);
    assert(options.line <= context.tokens.len);

    if (!context.conventions.macros_invoke_with_bang) return false;
    if (options.open >= options.line) return false;
    return context.tokens[options.open].is_punctuation(.bang);
}

fn skips_a_method(context: *const Context, options: struct { line: u32, open: u32 }) bool {
    assert(options.open <= options.line);
    assert(options.line <= context.tokens.len);

    if (options.open + 2 >= options.line) return false;
    if (!context.tokens[options.open].is_punctuation(.dot)) return false;
    return context.tokens[options.open + 1].kind == .identifier;
}

fn arguments_whole(context: *const Context, options: struct { close: u32, line: u32 }) bool {
    assert(options.close < context.tokens.len);
    assert(context.tokens[options.close].is_punctuation(.paren_close));

    if (options.close + 1 >= options.line) return true;
    if (context.tokens[options.close + 1].is_punctuation(.comma)) return true;
    return !context.conventions.assertions_omit_parentheses;
}

fn assertion_line_end(context: *const Context, start: u32) u32 {
    const count: u32 = @intCast(context.tokens.len);

    assert(start <= count);
    assert(assertion_head_count_max > 0);

    const until = if (context.conventions.assertions_omit_parentheses)
        count
    else
        @min(count, start + assertion_head_count_max);

    return code_end_within(context.tokens[0..until], start);
}

fn code_end_within(tokens: []const Token, start: u32) u32 {
    assert(start <= tokens.len);

    const line = stream.statement_end(tokens, start);
    const last = stream.significant_previous(tokens, line) orelse return start;

    if (last < start) return start;

    assert(last < tokens.len);

    return last + 1;
}

pub fn assert_condition(context: *const Context, index: u32) ?Context.TokenRange {
    assert(index <= context.tokens.len);

    const arguments = assert_arguments(context, index) orelse return null;

    assert(arguments.start < arguments.end);

    if (!parenthesised(context, arguments)) {
        const end = statement_argument_end(context, .{
            .end = arguments.end,
            .start = arguments.start,
        });

        return .{ .end = end, .start = arguments.start };
    }

    if (context.conventions.assertion_condition_spans_arguments) return arguments;

    const last = arguments.end - 1;
    const group: scylla.Brackets.Range = .{ .first = arguments.start, .last = last };
    var first = arguments.start + 1;

    const skips_context = (assert_names_a_receiver(context, .{
        .index = index,
        .open = arguments.start,
    }) and context.conventions.assertion_helpers_take_a_context_first) or
        odin_takes_context_first(context, index);

    if (skips_context) {
        const skipped = context.pairs.argument_end(first, group);

        first = @min(skipped + 1, last);

        assert(first <= last);
    }

    const end = context.pairs.argument_end(first, group);

    assert(end <= last);

    return .{ .end = end, .start = first };
}

pub fn assert_non_context_span(context: *const Context, index: u32) ?Span {
    assert(index < context.tokens.len);

    if (!odin_takes_context_first(context, index)) return null;

    const arguments = assert_arguments(context, index) orelse return null;
    if (!parenthesised(context, arguments)) return null;

    const last = arguments.end - 1;
    const group: scylla.Brackets.Range = .{ .first = arguments.start, .last = last };
    const first = arguments.start + 1;
    const skipped = context.pairs.argument_end(first, group);
    const start = @min(skipped + 1, last);

    assert(start <= last);

    if (start >= last) return .{ .length = 0, .offset = context.tokens[last].offset };
    return stream.span_of_range(context.tokens, .{ .start = start, .until = last });
}

fn odin_takes_context_first(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.front.language != .odin) return false;
    return scan.word_in(&odin_context_helpers, context.text(context.tokens[index]));
}

fn parenthesised(context: *const Context, arguments: Context.TokenRange) bool {
    assert(arguments.start < arguments.end);
    assert(arguments.end <= context.tokens.len);

    if (!context.tokens[arguments.start].is_punctuation(.paren_open)) return false;

    const partner = context.pairs.partner_of(arguments.start) orelse return false;

    return partner == arguments.end - 1;
}

fn assert_names_a_receiver(
    context: *const Context,
    options: struct { index: u32, open: u32 },
) bool {
    assert(options.index < options.open);
    assert(options.open < context.tokens.len);

    if (options.open < options.index + 3) return false;
    return context.tokens[options.open - 2].is_punctuation(.dot);
}

fn statement_argument_end(context: *const Context, options: struct { end: u32, start: u32 }) u32 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[options.start..options.end], options.start..) |token, offset| {
        if (control.opens_a_nesting(context, token)) depth += 1;
        if (control.closes_a_nesting(context, token)) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.comma)) return @intCast(offset);
    }

    return options.end;
}

pub fn statement_start_of(tokens: []const Token, index: u32) u32 {
    assert(index < tokens.len);
    assert(Token.is_significant(tokens[index].kind));

    var first = index;
    var cursor = index;

    for (0..index) |_| {
        const previous = tokens[cursor - 1];

        switch (previous.kind) {
            .block_end, .block_start, .newline => break,
            .comment => {},
            .identifier, .keyword, .number, .punctuation, .string => first = cursor - 1,
        }

        cursor -= 1;
    }

    assert(first <= index);
    assert(Token.is_significant(tokens[first].kind));

    return first;
}

pub fn statement_code_end(context: *const Context, start: u32) u32 {
    assert(start <= context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    return code_end_within(context.tokens, start);
}

pub fn starts_a_force_unwrap(context: *const Context, tokens: []const Token, index: usize) bool {
    assert(index < tokens.len);

    if (!tokens[index].is_punctuation(.dot)) return false;

    const until: u32 = @intCast(tokens.len);

    const next = stream.significant_next(
        tokens,
        .{ .from = @intCast(index + 1), .until = until },
    ) orelse return false;

    return std.mem.eql(u8, context.text(tokens[next]), question_mark);
}

pub fn assertion_is_trivial(context: *const Context, index: u32) bool {
    assert(index <= context.tokens.len);

    const condition = assert_condition(context, index) orelse return false;
    if (condition.start >= condition.end) return false;

    assert(condition.end <= context.tokens.len);

    const extent = stream.span_of_range(
        context.tokens,
        .{ .start = condition.start, .until = condition.end },
    );

    const text = scan.stripped_group(context.span_text(extent));
    if (scan.word_in(&truth_words, text)) return !compares_two_values(context, index);
    return asserts_a_truthy_display(context, index);
}

fn asserts_a_truthy_display(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!context.conventions.assertions_omit_parentheses) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[index]), assert_word)) return false;

    const arguments = assert_arguments(context, index) orelse return false;
    const end = statement_argument_end(context, .{
        .end = arguments.end,
        .start = arguments.start,
    });

    if (end <= arguments.start) return false;

    const tested: Context.TokenRange = .{ .end = end, .start = arguments.start };

    assert(tested.end <= context.tokens.len);

    if (spells_a_filled_string(context, tested)) return true;
    return displays_a_filled_collection(context, tested);
}

fn spells_a_filled_string(context: *const Context, tested: Context.TokenRange) bool {
    assert(tested.start < tested.end);
    assert(tested.end <= context.tokens.len);

    var filled = false;

    for (context.tokens[tested.start..tested.end]) |token| {
        if (token.kind != .string) return false;

        const text = context.text(token);
        const opening = std.mem.findAny(u8, text, string_quotes) orelse return false;
        const prefix = text[0..opening];

        for (prefix) |byte| {
            if (std.mem.findScalar(u8, string_constant_prefixes, byte) == null) return false;
        }

        const raw = std.mem.findAny(u8, prefix, "rR") != null;
        const content = string_content_of(text[opening..]) orelse return false;

        if (holds_a_character(content, raw)) filled = true;
    }

    return filled;
}

fn string_content_of(quoted: []const u8) ?[]const u8 {
    assert(quoted.len > 0);
    assert(std.mem.findScalar(u8, string_quotes, quoted[0]) != null);

    const triple = quoted.len >= 6 and quoted[1] == quoted[0] and quoted[2] == quoted[0];
    const quote_length: usize = if (triple) 3 else 1;

    if (quoted.len < 2 * quote_length) return null;

    const content = quoted[quote_length .. quoted.len - quote_length];

    assert(content.len + 2 * quote_length == quoted.len);

    return content;
}

pub fn holds_a_character(content: []const u8, raw: bool) bool {
    assert(content.len <= std.math.maxInt(u32));

    if (raw) return content.len > 0;

    var index: usize = 0;

    for (0..content.len) |_| {
        if (index >= content.len) return false;
        if (content[index] != '\\') return true;
        if (index + 1 >= content.len) return true;

        const continued = std.mem.startsWith(u8, content[index + 1 ..], "\n") or
            std.mem.startsWith(u8, content[index + 1 ..], "\r\n");

        if (!continued) return true;

        index += if (content[index + 1] == '\r') 3 else 2;
    }

    return false;
}

fn displays_a_filled_collection(context: *const Context, tested: Context.TokenRange) bool {
    assert(tested.start < tested.end);
    assert(tested.end <= context.tokens.len);

    const tokens = context.tokens;
    const opening = context.text(tokens[tested.start]);
    if (!scan.word_in(&.{ "(", "[", "{" }, opening)) return false;

    const partner = context.pairs.partner_of(tested.start) orelse return false;
    if (partner != tested.end - 1) return false;
    if (partner < tested.start + 2) return false;

    var depth: u32 = 0;
    var previous = tokens[tested.start];
    var separated = false;

    for (tokens[tested.start + 1 .. partner]) |token| {
        defer previous = token;

        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_keyword(.loop)) return std.mem.eql(u8, opening, "(");
        if (unpacks_an_element(context, &.{ .previous = previous, .token = token })) return false;
        if (token.is_punctuation(.comma)) separated = true;
    }

    if (std.mem.eql(u8, opening, "(")) return separated;
    return true;
}

fn unpacks_an_element(
    context: *const Context,
    options: *const struct { previous: Token, token: Token },
) bool {
    assert(options.token.end() <= context.source.len);
    assert(options.previous.end() <= options.token.offset);

    if (!scan.word_in(&.{ "*", "**" }, context.text(options.token))) return false;
    if (options.previous.is_punctuation(.comma)) return true;
    return options.previous.opens_a_group_or_block();
}

fn compares_two_values(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);

    var name = context.text(tokens[index]);

    if (index + 2 < tokens.len) {
        if (tokens[index + 1].is_punctuation(.dot)) {
            const method = tokens[index + 2];

            if (method.kind == .identifier) name = context.text(method);
        }
    }

    assert(name.len > 0);

    return names_a_value_comparison(name);
}

pub fn names_a_value_comparison(name: []const u8) bool {
    assert(name.len > 0);

    if (scan.contains_folded(&.{ .haystack = name, .needle = comparison_word })) return true;
    if (scan.word_listed(&comparison_names, name)) return true;

    for (comparison_suffixes) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }

    return false;
}

pub fn names_the_data_model(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    if (!context.conventions.double_underscore_names_dictated) return false;
    if (name.len <= double_underscore.len * 2) return false;
    if (!std.mem.startsWith(u8, name, double_underscore)) return false;
    return std.mem.endsWith(u8, name, double_underscore);
}

pub fn names_the_discard(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    const prefix = context.grammar.discard_prefix;
    if (prefix.len == 0) return false;

    var words = std.mem.splitScalar(u8, prefix, ' ');

    for (0..prefix.len + 1) |_| {
        const word = words.next() orelse return false;

        assert(word.len <= prefix.len);
        assert(std.mem.findScalar(u8, word, ' ') == null);

        if (word.len == 0) continue;
        if (std.mem.eql(u8, word, binding_word)) continue;
        return std.mem.eql(u8, name, word);
    }

    return false;
}

pub fn is_mutating_name(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    const mutating = scan.word_listed(context.conventions.mutation_methods, name);

    if (mutating) assert(name.len > 0);

    return mutating;
}

pub fn calls_within(context: *const Context, span: Span) CallsWithin {
    assert(span.end() <= context.source.len);

    const positions = context.front.nodes_of(.call);
    const ordered = context.enclosures.calls_ordered;
    const cutoff: Cutoff = .{ .front = context.front, .offset = span.offset };
    var first: usize = 0;

    if (ordered) first = std.sort.partitionPoint(u32, positions, cutoff, Cutoff.starts_before);

    assert(first <= positions.len);

    return .{
        .front = context.front,
        .ordered = ordered,
        .positions = positions,
        .remaining = @intCast(positions.len - first),
        .span = span,
    };
}

pub fn functions_and_bound_lambdas(context: *const Context) FunctionsAndBoundLambdas {
    const iterator: FunctionsAndBoundLambdas = .{
        .context = context,
        .functions = context.views(.function),
        .lambdas = context.views(.lambda),
    };

    assert(iterator.functions.remaining == iterator.functions.positions.len);
    assert(iterator.lambdas.remaining == iterator.lambdas.positions.len);

    return iterator;
}

pub fn alias_candidates(context: *const Context) AliasCandidates {
    const candidates: AliasCandidates = .{
        .context = context,
        .declarations = context.views(.declaration),
        .functions = context.views(.function),
        .structs = context.views(.@"struct"),
    };

    assert(candidates.structs.remaining == candidates.structs.positions.len);
    assert(candidates.functions.remaining == candidates.functions.positions.len);

    return candidates;
}

pub fn alias_head(context: *const Context, view: View) []const u8 {
    assert(view.span().end() <= context.source.len);

    const text = view.text(context.source);
    const container = view.as_container() orelse return brace_head(text);
    const body = container.body();
    if (body.index() == view.index()) return brace_head(text);

    const span = view.span();
    const opened = body.span().offset;

    assert(opened >= span.offset);
    assert(opened <= span.end());

    return brace_head(context.source[span.offset..opened]);
}

pub fn alias_name_of(context: *const Context, view: View) []const u8 {
    assert(view.span().end() <= context.source.len);

    if (view.name_token()) |name| return context.front_text(name);

    const tokens = context.tokens_in(view.span());
    const head = @min(tokens.len, modifier_count_max + 1);

    assert(head <= tokens.len);
    assert(head <= modifier_count_max + 1);

    for (tokens[0..head]) |token| {
        if (token.kind == .identifier) return context.text(token);
        if (token.kind != .keyword) continue;
        if (std.mem.eql(u8, context.text(token), type_word)) continue;

        break;
    }

    return "";
}

pub fn brace_head(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const body = std.mem.findScalar(u8, text, body_opener) orelse return text;
    const head = text[0..body];

    assert(head.len < text.len);
    assert(text[head.len] == body_opener);

    return head;
}

pub fn callback_alias_name(context: *const Context, view: View) ?[]const u8 {
    assert(view.span().end() <= context.source.len);

    const name = alias_name_of(context, view);
    if (name.len == 0) return null;

    if (view.as_container()) |container| {
        if (!declares_a_type_alias(container)) {
            if (declares_a_callable_object(context, container)) return name;
            if (derives_a_callable(context, container)) return name;
            return null;
        }
    }

    const aliased = aliased_type_of(&.{
        .head = alias_head(context, view),
        .name = name,
    }) orelse return null;
    const declares_a_function = view.category() == .function and !aliased.bound;
    if (declares_a_function) return null;
    if (!names_a_callback_type(context, aliased.text)) return null;

    return name;
}

pub fn called_types(context: *const Context) CalledTypes {
    const called: CalledTypes = .{
        .context = context,
        .functions = context.views(.function),
        .held = null,
    };

    assert(called.functions.remaining == called.functions.positions.len);

    return called;
}

pub fn carries_a_callback_marker(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);

    for (context.conventions.callback_markers) |marker| {
        assert(marker.len > 0);

        if (spells_a_marker(&.{ .marker = marker, .text = text })) return true;
    }

    return false;
}

pub fn invoked_in(context: *const Context, function: FunctionView, name: []const u8) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(name.len > 0);

    const body = function.body() orelse return false;
    var calls = calls_within(context, body.span());

    assert(body.span().end() <= context.source.len);

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const held = call.as_call() orelse continue;
        if (calls_through_the_builtin(context, held, name)) return true;

        const callee = held.callee() orelse continue;

        assert(callee.index() > call.index());

        if (calls_the_name(context, callee, name)) return true;
    }

    return false;
}

pub fn names_a_callback_type(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);

    var members = type_members(context, text);

    for (0..member_step_count_max + 2) |_| {
        const member = members.next() orelse return false;
        if (spells_a_sequence(member)) continue;
        if (carries_a_callback_marker(context, member)) return true;
    }

    return false;
}

pub fn referenced_names(context: *const Context, text: []const u8) ReferencedNames {
    assert(text.len <= context.source.len);

    return .{ .members = type_members(context, text) };
}

pub fn spells_a_marker(options: *const struct { marker: []const u8, text: []const u8 }) bool {
    assert(options.marker.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    const opens_a_word = scan.is_identifier_part(options.marker[0]);
    const closes_a_word = scan.is_identifier_part(options.marker[options.marker.len - 1]);
    var offset: usize = 0;

    for (0..options.text.len) |_| {
        const found = offset + (scan.find(&.{
            .haystack = options.text[offset..],
            .needle = options.marker,
        }) orelse return false);

        const end = found + options.marker.len;
        const opened = !opens_a_word or found == 0 or begins_a_word(
            options.marker,
            options.text[found - 1],
        );

        assert(found >= offset);
        assert(end <= options.text.len);

        if (opened) {
            const closed = !closes_a_word or end == options.text.len or !scan.is_identifier_part(
                options.text[end],
            );

            if (closed) return true;
        }

        offset = found + 1;
    }

    return false;
}

pub fn spells_a_sequence(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const spelled = std.mem.trimEnd(u8, text, statement_terminator ++ scan.ascii_whitespace);
    if (ends_an_array(spelled)) return true;

    var rest = spelled;

    for (0..sequence_prefix_count_max) |_| {
        const trimmed = std.mem.trimStart(u8, rest, scan.ascii_whitespace);
        const prefix = sequence_prefix_of(trimmed) orelse return opens_a_sequence(trimmed);

        rest = trimmed[prefix.len..];
    }

    return false;
}

fn aliased_type_of(options: *const struct { head: []const u8, name: []const u8 }) ?Aliased {
    assert(options.head.len <= std.math.maxInt(u32));
    assert(options.name.len > 0);

    const start = @intFromPtr(options.head.ptr);
    const named = @intFromPtr(options.name.ptr);
    if (named < start) return null;

    const after = named - start + options.name.len;
    if (after > options.head.len) return null;

    const rest = std.mem.trimStart(u8, options.head[after..], scan.ascii_whitespace);

    if (std.mem.startsWith(u8, rest, constant_binding)) {
        return .{ .bound = true, .text = rest[constant_binding.len..] };
    }

    const binding = std.mem.findScalar(u8, rest, value_binding) orelse rest.len;
    const bound = binding < rest.len;
    const aliased = if (bound) rest[binding + 1 ..] else rest;

    return .{ .bound = bound, .text = aliased };
}

fn arrows_at_top_level(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        const follows_an_equals = index > 0 and text[index - 1] == arrow_marker[0];
        const closes_an_arrow = byte == arrow_marker[1] and follows_an_equals;

        if (closes_an_arrow) {
            if (depth == 0) return true;

            continue;
        }

        if (std.mem.findScalar(u8, group_openers, byte) != null) depth += 1;
        if (std.mem.findScalar(u8, group_closers, byte) != null) depth -|= 1;
    }

    return false;
}

fn begins_a_word(marker: []const u8, previous: u8) bool {
    assert(marker.len > 0);

    if (!scan.is_identifier_part(previous)) return true;
    if (!std.ascii.isUpper(marker[0])) return false;
    return std.ascii.isLower(previous) or std.ascii.isDigit(previous);
}

fn binds_in_a_file_block(context: *const Context, block: View) bool {
    assert(block.index() < block.node_count());

    if (!context.conventions.bindings_outlive_blocks) return false;

    var current: ?View = block;

    for (0..block_depth_max) |_| {
        const held = current orelse return false;

        switch (held.category()) {
            .block, .branch => current = held.parent(),
            .file => return true,
            else => return false,
        }
    }

    return false;
}

fn called_type_of(
    context: *const Context,
    function: FunctionView,
    parameter: Parameter,
) ?[]const u8 {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    const spelled = parameter.type_span orelse return null;
    const named = parameter.name orelse return null;
    const name = marked_name_of(context, context.span_text(spelled)) orelse return null;
    if (!invoked_in(context, function, context.front_text(named))) return null;
    return name;
}

fn calls_the_name(context: *const Context, callee: View, name: []const u8) bool {
    assert(name.len > 0);

    if (callee.category() != .name) return false;
    if (!std.mem.eql(u8, callee.text(context.source), name)) return false;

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

fn calls_through_the_builtin(context: *const Context, call: CallView, name: []const u8) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(name.len > 0);

    const start = context.lexer_index_from(call.view.span().offset);
    if (start >= context.tokens.len) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[start]), call_builtin)) return false;

    var arguments = call.arguments();
    _ = arguments.next() orelse return false;
    const function = arguments.next() orelse return false;

    assert(function.span().offset > context.tokens[start].offset);

    if (function.category() != .name) return false;
    return std.mem.eql(u8, function.text(context.source), name);
}

fn closes_a_group(text: []const u8, index: usize) bool {
    assert(index < text.len);

    const byte = text[index];
    if (std.mem.findScalar(u8, group_closers, byte) == null) return false;
    if (byte != arrow_marker[1]) return true;
    if (index == 0) return true;
    return std.mem.findScalar(u8, arrow_starts, text[index - 1]) == null;
}

fn contains_a_callback_marker(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    for (context.conventions.callback_markers) |marker| {
        assert(marker.len > 0);

        if (scan.find(&.{ .haystack = name, .needle = marker }) != null) return true;
    }

    return false;
}

fn declares_a_callable_object(context: *const Context, container: ContainerView) bool {
    assert(container.view.span().end() <= context.source.len);

    const methods = context.conventions.callable_object_methods;
    if (methods.len == 0) return false;

    var functions = container.body().children_of(.function);
    var callable = false;

    for (0..functions.remaining) |_| {
        const held = functions.next() orelse break;
        const token = held.name_token() orelse continue;
        const name = context.front_text(token);

        if (scan.word_listed(methods, name)) {
            callable = true;

            continue;
        }

        if (!std.mem.startsWith(u8, name, private_prefix)) return false;
    }

    return callable;
}

fn declares_a_type(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    const tokens = context.tokens_in(view.span());
    if (tokens.len < 2) return false;
    if (!std.mem.eql(u8, context.text(tokens[0]), type_word)) return false;
    return tokens[1].kind == .identifier;
}

fn declares_a_type_alias(container: ContainerView) bool {
    assert(container.view.index() < container.view.node_count());

    return switch (container.view) {
        .go => container.body().index() == container.view.index(),
        .rust => |inner| inner.kind() == .item_type,
        else => false,
    };
}

fn derives_a_callable(context: *const Context, container: ContainerView) bool {
    assert(container.view.span().end() <= context.source.len);

    var bases = container.bases();

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse break;
        if (names_a_callback_type(context, base.text(context.source))) return true;
    }

    return false;
}

fn ends_an_array(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (!std.mem.endsWith(u8, text, array_suffix)) return false;
    return !arrows_at_top_level(text);
}

fn exports_from_the_file(view: View) bool {
    assert(view.index() < view.node_count());

    if (view.category() != .import) return false;

    const parent = view.parent() orelse return false;

    assert(parent.index() < view.index());

    return parent.category() == .file;
}

fn group_end(text: []const u8, start: usize) ?usize {
    assert(start < text.len);
    assert(std.mem.findScalar(u8, group_openers, text[start]) != null);

    var depth: u32 = 0;

    for (text[start..], start..) |byte, index| {
        if (std.mem.findScalar(u8, group_openers, byte) != null) depth += 1;
        if (!closes_a_group(text, index)) continue;

        depth -|= 1;
        if (depth == 0) return index;
    }

    return null;
}

fn identifier_path_end(text: []const u8) usize {
    assert(text.len <= std.math.maxInt(u32));

    var end: usize = 0;

    for (text) |byte| {
        const separates = std.mem.findScalar(u8, path_separators, byte) != null;
        const continues = scan.is_identifier_part(byte) or separates;
        if (!continues) break;

        end += 1;
    }

    assert(end <= text.len);

    return end;
}

fn marked_name_of(context: *const Context, text: []const u8) ?[]const u8 {
    assert(text.len <= context.source.len);

    var names = referenced_names(context, text);
    var marked: ?[]const u8 = null;

    for (0..text.len + 1) |_| {
        const name = names.next() orelse return marked;
        if (!contains_a_callback_marker(context, name)) continue;
        if (marked != null) return null;

        marked = name;
    }

    return null;
}

fn opens_a_sequence(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    for (sequence_openers) |opener| {
        if (std.mem.startsWith(u8, text, opener)) return true;
    }

    const end = identifier_path_end(text);
    if (end == 0) return false;
    if (end == text.len) return false;
    if (std.mem.findScalar(u8, generic_openers, text[end]) == null) return false;

    return scan.word_listed(&sequence_names, segment_last(text[0..end]));
}

fn referenced_name(member: []const u8) ?[]const u8 {
    assert(member.len <= std.math.maxInt(u32));

    const end = identifier_path_end(member);
    if (end == 0) return null;
    if (end == member.len) return member;
    if (std.mem.findScalar(u8, type_argument_openers, member[end]) == null) return null;

    const closing = group_end(member, end) orelse return null;
    if (closing + 1 != member.len) return null;
    return member[0..end];
}

fn segment_last(path: []const u8) []const u8 {
    assert(path.len <= std.math.maxInt(u32));

    const last = std.mem.findLastAny(u8, path, path_separators);
    return if (last) |separator| path[separator + 1 ..] else path;
}

fn sequence_prefix_of(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    for (sequence_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return prefix;
    }

    return null;
}

fn top_level_index(text: []const u8, wanted: u8) ?usize {
    assert(text.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        const found = depth == 0 and byte == wanted;
        if (found) return index;

        if (std.mem.findScalar(u8, group_openers, byte) != null) depth += 1;
        if (closes_a_group(text, index)) depth -|= 1;
    }

    return null;
}

fn type_members(context: *const Context, text: []const u8) TypeMembers {
    assert(text.len <= context.source.len);

    var members: TypeMembers = .{
        .count = 0,
        .pending = undefined,
        .quoted = context.conventions.forward_references_are_strings,
        .state = .walking,
        .steps = 0,
        .text = text,
    };

    members.push(&.{ .separator = union_bar, .text = text });

    return members;
}

fn unquoted_of(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return null;
    if (std.mem.findScalar(u8, string_quotes, text[0]) == null) return null;
    if (text[text.len - 1] != text[0]) return null;

    const inner = text[1 .. text.len - 1];
    if (std.mem.findScalar(u8, inner, text[0]) != null) return null;
    return inner;
}

fn wrapped_member(text: []const u8) ?Member {
    assert(text.len <= std.math.maxInt(u32));

    const end = identifier_path_end(text);
    if (end == 0) return null;
    if (end + 1 >= text.len) return null;
    if (std.mem.findScalar(u8, generic_openers, text[end]) == null) return null;

    const closing = group_end(text, end) orelse return null;
    if (closing != text.len - 1) return null;

    const segment = segment_last(text[0..end]);
    const inner = text[end + 1 .. closing];

    if (std.mem.eql(u8, segment, union_name)) {
        return .{ .separator = member_separator, .text = inner };
    }

    if (!scan.word_listed(&optional_names, segment)) return null;
    return .{ .separator = union_bar, .text = inner };
}

pub fn is_static_method(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);
    assert(function.as_function() != null);

    if (context.front.language != .python) return false;

    var decorators = function.attributes_before();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        if (is_static_method_decorator(context, decorator)) return true;
    }

    return false;
}

fn is_static_method_decorator(context: *const Context, decorator: View) bool {
    assert(context.front.language == .python);
    assert(decorator == .python);
    assert(decorator.category() == .attribute);

    const raw = decorator.python.child_first() orelse return false;
    const expression = raw.unwrap_parenthesized();

    switch (expression.kind()) {
        .name_node => {
            const token = expression.token_first(.identifier) orelse return false;

            return std.mem.eql(u8, context.front_text(token), static_method_name);
        },
        .attribute => {
            const member = expression.token_first(.identifier) orelse return false;
            if (!std.mem.eql(u8, context.front_text(member), static_method_name)) return false;

            const raw_base = expression.child_first() orelse return false;
            const base = raw_base.unwrap_parenthesized();
            if (base.kind() != .name_node) return false;

            const module = base.token_first(.identifier) orelse return false;

            return std.mem.eql(u8, context.front_text(module), builtins_module);
        },
        else => return false,
    }
}

pub fn bound_name_of(context: *const Context, view: View) ?u32 {
    assert(view.index() < view.node_count());

    if (view.category() != .lambda) {
        const function = view.as_function() orelse return null;
        if (function.name_token()) |named| return named;
        if (!is_anonymous_function_expression(view)) return null;
    }

    const unwrapped = unwrap_bound_expression(view);
    const parent = unwrapped.parent() orelse return null;
    const offset = unwrapped.span().offset;

    assert(unwrapped.index() <= view.index());
    assert(parent.index() < unwrapped.index());

    return switch (parent.category()) {
        .declaration => declared_name_of(
            context,
            &.{ .parent = parent, .view = unwrapped },
            offset,
        ),
        .assignment => assigned_name_of(
            context,
            &.{ .parent = parent, .view = unwrapped },
            offset,
        ),
        .expression => keyed_name_of(.{ .parent = parent, .view = unwrapped }),
        .parameter => parameter_default_name_of(&.{ .parent = parent, .view = unwrapped }),
        .attribute,
        .block,
        .branch,
        .call,
        .condition,
        .except,
        .file,
        .function,
        .import,
        .lambda,
        .loop,
        .match,
        .name,
        .other,
        .parameters,
        .@"return",
        .@"struct",
        .@"try",
        .type,
        .value,
        => null,
    };
}

pub fn bound_name_text(context: *const Context, position: u32) []const u8 {
    assert(position < context.front.tokens().len);

    const text = context.front_text(position);

    assert(text.len > 0);

    if (context.front_token(position).kind != .string) return text;
    if (text.len <= string_quotes_length) return text;
    if (text[0] != text[text.len - 1]) return text;

    return text[1 .. text.len - 1];
}

pub fn follows_a_value(context: *const Context, view: View) bool {
    assert(view.index() < view.node_count());

    const unwrapped = unwrap_bound_expression(view);
    const parent = unwrapped.parent() orelse return false;

    assert(parent.index() < unwrapped.index());

    if (!value_targets.holds_a_list(parent)) return false;
    return value_targets.follows_a_value(context, &.{ .parent = parent, .value = unwrapped });
}

pub fn is_typescript_this_parameter(parameter: Parameter) bool {
    assert(parameter.node.index() < parameter.node.node_count());

    if (parameter.node != .javascript) return false;

    const held = parameter.node.javascript;

    switch (held.kind()) {
        .optional_parameter, .required_parameter => {},
        .this => return true,
        else => return false,
    }

    var children = held.children();

    assert(children.remaining <= held.node_count());

    for (0..children.remaining) |_| {
        const child = children.next() orelse return false;

        switch (child.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => continue,
            .this => return true,
            else => return false,
        }
    }

    return false;
}

pub fn is_anonymous_function_expression(view: View) bool {
    assert(view.index() < view.node_count());

    if (view != .javascript) return false;

    const expression = view.javascript.kind() == .function_expression or
        view.javascript.kind() == .generator_function;
    if (!expression) return false;

    const function = view.as_function() orelse return false;

    return function.name_token() == null;
}

pub fn unwrap_bound_expression(view: View) View {
    assert(view.index() < view.node_count());

    var current = view;

    for (0..bound_wrapper_depth_max) |_| {
        const parent = current.parent() orelse break;
        if (!is_transparent_bound_wrapper(&.{ .child = current, .parent = parent })) break;

        current = parent;
    }

    assert(current.index() <= view.index());

    return current;
}

fn is_transparent_bound_wrapper(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());
    assert(options.parent.index() < options.parent.node_count());

    if (is_parenthesized_view(options.parent)) return true;

    if (options.parent == .rust) {
        if (options.parent.rust.kind() == .expr_cast) {
            return same_first_child(&.{ .child = options.child, .parent = options.parent });
        }

        return false;
    }

    if (options.parent != .javascript) return false;

    return switch (options.parent.javascript.kind()) {
        .as_expression, .non_null_expression, .satisfies_expression => same_first_child(&.{
            .child = options.child,
            .parent = options.parent,
        }),
        .type_assertion => same_last_child(&.{ .child = options.child, .parent = options.parent }),
        else => false,
    };
}

fn is_parenthesized_view(view: View) bool {
    assert(view.index() < view.node_count());

    const grouped = switch (view) {
        .go => |held| held.kind() == .paren_expr,
        .javascript => |held| held.kind() == .parenthesized_expression,
        .odin => |held| held.kind() == .parenthesized_expression,
        .python => |held| held.kind() == .parenthesized,
        .rust => |held| held.kind() == .expr_paren or held.kind() == .expr_group,
        .zig => |held| held.kind() == .grouped_expression,
    };

    if (grouped) assert(view.category() == .expression);

    return grouped;
}

fn same_first_child(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());

    const first = options.parent.child_first() orelse return false;

    assert(first.index() > options.parent.index());

    return first.index() == options.child.index();
}

fn same_last_child(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent.index() < options.child.index());

    const last = options.parent.children().last() orelse return false;

    assert(last.index() > options.parent.index());

    return last.index() == options.child.index();
}

fn token_first_of(view: View) ?u32 {
    assert(view.index() < view.node_count());
    assert(view.token_start() <= view.token_end());

    for (view.token_start()..view.token_end()) |position| {
        const index: u32 = @intCast(position);
        if (view.token_at(index).kind != .comment) return index;
    }

    return null;
}

fn declared_name_of(
    context: *const Context,
    options: *const struct { parent: View, view: View },
    offset: u32,
) ?u32 {
    assert(offset <= options.parent.span().end());
    assert(options.parent.category() == .declaration);
    assert(options.parent.span().offset <= options.view.span().offset);

    if (value_targets.holds_a_list(options.parent)) {
        return value_targets.name_of(
            context,
            &.{ .parent = options.parent, .value = options.view },
        );
    }

    if (options.parent == .javascript) {
        if (options.parent.as_field()) |field| {
            const value = field.value() orelse return null;
            if (!std.meta.eql(value.span(), options.view.span())) return null;
            return field.name_token();
        }
    }

    if (options.parent.as_declaration()) |declaration| {
        if (declaration.value()) |value| {
            if (!std.meta.eql(value.span(), options.view.span())) return null;
        }

        var names = declaration.names();
        if (names.next()) |position| return position;

        if (options.parent == .python) {
            return python_assigned_target_name(options.parent.python, options.view);
        }
    }

    return name_before(options.parent, offset);
}

fn python_assigned_target_name(parent: scylla.python.View, view: View) ?u32 {
    assert(view == .python);
    assert(parent.index() < view.index());

    const assign = parent.as_assign() orelse return null;
    const value = assign.value() orelse return null;
    if (!std.meta.eql(value.span(), view.span())) return null;

    var targets = assign.targets();
    const target = targets.next() orelse return null;

    return switch (target.kind()) {
        .attribute => target.token_first(.identifier) orelse token_first_of(.{ .python = target }),
        .subscript => subscript_name_of(.{ .python = target }),
        else => null,
    };
}

fn subscript_name_of(target: View) ?u32 {
    assert(target == .javascript or target == .python);
    assert(target.index() < target.node_count());

    var children = target.children();
    const table = children.next() orelse return token_first_of(target);
    const key = children.next() orelse return token_first_of(table);

    if (token_first_of(key)) |position| {
        const token = key.token_at(position);

        if (token.kind == .string) {
            if (position + 1 == key.token_end()) {
                if (token.length > string_quotes_length) return position;
            }
        }
    }

    return switch (table) {
        .javascript => |held| if (held.kind() == .member_expression)
            js_member_name(table)
        else
            token_first_of(table),
        .python => |held| if (held.kind() == .attribute)
            held.token_first(.identifier) orelse token_first_of(table)
        else
            token_first_of(table),
        .go, .odin, .rust, .zig => token_first_of(table),
    };
}

fn assigned_name_of(
    context: *const Context,
    options: *const struct { parent: View, view: View },
    offset: u32,
) ?u32 {
    assert(options.parent.category() == .assignment);
    assert(offset <= options.parent.span().end());
    assert(options.parent.span().offset <= options.view.span().offset);

    if (updates_in_place(options.parent)) return null;

    if (value_targets.holds_a_list(options.parent)) {
        return value_targets.name_of(
            context,
            &.{ .parent = options.parent, .value = options.view },
        );
    }

    if (options.parent == .javascript) {
        const kind = options.parent.javascript.kind();

        if (kind != .assignment_expression) {
            if (kind != .augmented_assignment_expression) return null;
        }

        var children = options.parent.children();
        const target = children.next() orelse return null;
        const value = children.next() orelse return null;

        assert(target.index() < value.index());

        if (!std.meta.eql(value.span(), options.view.span())) return null;
        return js_target_name(target);
    }

    if (options.parent == .rust) {
        var children = options.parent.children();
        const target = children.next() orelse return null;
        const value = children.next() orelse return null;

        assert(target.index() < value.index());

        if (!std.meta.eql(value.span(), options.view.span())) return null;
        return rust_target_name(target);
    }

    if (name_before(options.parent, offset)) |position| return position;

    const first = options.parent.child_first() orelse return null;
    if (first.span().end() > offset) return null;
    return token_first_of(first);
}

fn js_member_name(target: View) ?u32 {
    assert(target == .javascript);
    assert(target.javascript.kind() == .member_expression);

    const member = target.javascript.as_member() orelse return token_first_of(target);
    const property = member.property() orelse return token_first_of(target);

    return token_first_of(.{ .javascript = property });
}

fn js_target_name(target: View) ?u32 {
    assert(target == .javascript);
    assert(target.index() < target.node_count());

    return switch (target.javascript.kind()) {
        .member_expression => js_member_name(target),
        .subscript_expression => subscript_name_of(target),
        else => token_first_of(target),
    };
}

fn rust_target_name(target: View) ?u32 {
    assert(target == .rust);
    assert(target.index() < target.node_count());

    if (target.rust.kind() == .expr_field) {
        if (target.rust.child_first_of(.ident)) |ident| {
            return token_first_of(.{ .rust = ident });
        }
    }

    return token_first_of(target);
}

fn keyed_name_of(options: struct { parent: View, view: View }) ?u32 {
    assert(options.parent.category() == .expression);

    if (options.parent == .python) return null;

    var children = options.parent.children();
    const key = children.next() orelse return null;
    const value = children.next() orelse return null;

    assert(key.index() < value.index());

    if (!std.meta.eql(value.span(), options.view.span())) return null;

    if (options.parent == .javascript) {
        return switch (options.parent.javascript.kind()) {
            .assignment_pattern, .pair => token_first_of(key),
            else => null,
        };
    }

    if (key.category() != .name) return null;
    if (!is_keyed(&.{ .key = key, .value = value })) return null;

    return token_first_of(key);
}

fn parameter_default_name_of(options: *const struct { parent: View, view: View }) ?u32 {
    assert(options.parent.category() == .parameter);
    assert(options.parent.index() < options.view.index());

    if (options.parent != .javascript) return null;

    switch (options.parent.javascript.kind()) {
        .optional_parameter, .required_parameter => {},
        else => return null,
    }

    const equal = options.parent.javascript.token_first(.equal) orelse return null;
    if (options.view.token_start() <= equal) return null;

    var children = options.parent.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;

        switch (child.javascript.kind()) {
            .accessibility_modifier, .decorator, .override_modifier => continue,
            else => return token_first_of(child),
        }
    }

    return null;
}

fn updates_in_place(assignment: View) bool {
    assert(assignment.category() == .assignment);
    assert(assignment.index() < assignment.node_count());

    return switch (assignment) {
        .javascript => |held| held.kind() == .augmented_assignment_expression and
            !held.holds(.question_question_equal) and
            !held.holds(.bar_bar_equal) and
            !held.holds(.ampersand_ampersand_equal),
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

        return token_first_of(name);
    }

    return null;
}

pub fn is_panic_guard(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    return panic_guard_condition_span(context, statement) != null;
}

pub fn panic_guard_condition_span(context: *const Context, statement: View) ?Span {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (statement.category() != .branch) return null;

    const tokens = context.front.tokens();
    const first = statement.token_start();
    if (first >= tokens.len) return null;
    if (!std.mem.eql(u8, context.front_text(first), "if")) return null;

    if (first > 0) {
        if (stream.significant_previous(tokens, first)) |before| {
            if (tokens[before].is_keyword(.branch_else)) return null;
        }
    }

    const innermost = panic_guard_innermost(context, statement) orelse return null;
    const body = panic_branch_body(innermost) orelse return null;
    const start = tokens[first].end();
    var finish = body.span().offset;
    if (start >= finish) return null;

    if (context.front.language == .odin) {
        const before_body = scan.trim_ascii(context.source[start..finish]);

        if (std.mem.endsWith(u8, before_body, "do")) {
            const cut = before_body.len - 2;
            const separated = cut == 0 or !scan.is_identifier_part(before_body[cut - 1]);

            if (separated) {
                const offset = @intFromPtr(before_body.ptr) - @intFromPtr(context.source.ptr);

                finish = @intCast(offset + cut);
            }
        }
    }

    if (start >= finish) return null;

    return .{ .length = finish - start, .offset = start };
}

fn panic_guard_innermost(context: *const Context, statement: View) ?View {
    assert(statement.category() == .branch);
    assert(statement.span().end() <= context.source.len);

    var current = statement;

    for (0..panic_guard_depth_max) |_| {
        if (current.category() != .branch) return null;
        if (branch_has_else(context, current)) return null;

        const body = panic_branch_body(current) orelse return null;
        const inner = sole_statement_of(body) orelse return null;

        if (single_call_of(context, inner)) |call| {
            if (call_is_panic_or_go_fail(context, call)) return current;
            return null;
        }

        if (inner.category() != .branch) return null;

        current = inner;
    }

    return null;
}

fn branch_has_else(context: *const Context, branch: View) bool {
    assert(branch.category() == .branch);
    assert(branch.span().end() <= context.source.len);

    const tokens = context.front.tokens();
    var positions = branch.positions();
    var children = branch.children();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;

        assert(position < tokens.len);

        if (tokens[position].is_keyword(.branch_else)) return true;
    }

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        const first = child.token_start();

        assert(first <= tokens.len);

        if (first == tokens.len) continue;
        if (tokens[first].is_keyword(.branch_else)) return true;
    }

    return false;
}

fn panic_branch_body(branch: View) ?View {
    assert(branch.category() == .branch);
    assert(branch.index() < branch.node_count());

    if (branch.as_statement()) |parsed| {
        if (parsed.body()) |body| return body;
    }

    var iterator_first = branch.children();
    var iterator_last = branch.children();
    const first = iterator_first.next() orelse return null;
    const last = iterator_last.last() orelse return null;
    if (last.index() == first.index()) return null;
    return last;
}

fn sole_statement_of(body: View) ?View {
    assert(body.index() < body.node_count());
    assert(body.token_start() <= body.token_end());

    if (body.category() != .block) return body;

    var children = body.children();
    const first = children.next() orelse return null;
    if (children.next() != null) return null;
    return first;
}

fn single_call_of(context: *const Context, statement: View) ?View {
    assert(statement.span().end() <= context.source.len);
    assert(statement.index() < context.front.node_count());

    if (statement.category() == .call) return statement;
    if (statement.category() == .@"return") return null;

    var children = statement.children();
    const first = children.next() orelse return null;
    if (children.next() != null) return null;
    if (first.category() != .call) return null;

    const outer = context.tokens_in(statement.span());
    const inner = first.span();

    for (outer) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (token.offset >= inner.offset) {
            if (token.end() <= inner.end()) continue;
        }
        if (token.is_punctuation(.semicolon)) continue;
        return null;
    }

    return first;
}

fn call_is_panic_or_go_fail(context: *const Context, call: View) bool {
    assert(call.category() == .call);
    assert(call.span().end() <= context.source.len);

    if (call_names_a_panic(context, call)) {
        if (call_named_a_panic(context, call)) return true;
    }

    return go_testing.fails(context, call);
}

fn call_names_a_panic(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    const callee = panic_callee_text(context, call);
    if (scan.word_in(&panic_names, callee)) return true;
    if (scan.word_in(&panic_paths, callee)) return true;

    const separator = std.mem.findScalar(u8, callee, '.') orelse return false;
    const target = context.tables.alias_of(callee[0..separator]) orelse return false;
    const qualifier = context.span_text(target);
    const rest = callee[separator..];

    assert(separator > 0);
    assert(rest.len < callee.len);

    for (panic_paths) |path| {
        if (path.len != qualifier.len + rest.len) continue;
        if (!std.mem.startsWith(u8, path, qualifier)) continue;
        if (std.mem.eql(u8, path[qualifier.len..], rest)) return true;
    }

    return false;
}

fn call_named_a_panic(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    const held = call.as_call() orelse return true;
    const named = held.name_token() orelse return true;

    return scan.word_in(&panic_names, context.front_text(named));
}

fn panic_callee_text(context: *const Context, call: View) []const u8 {
    assert(call.category() == .call);

    if (call.as_call()) |held| {
        if (held.callee()) |callee| return callee.text(context.source);
    }

    const body = context.tokens_in(call.span());
    if (body.len == 0) return "";
    return context.text(body[0]);
}

fn declared_of(language: Language, source: []const u8) !Declared {
    assert(language.lexes());
    assert(source.len > 0);

    var declared: Declared = .{ .count = 0, .source = source, .spans = undefined };
    var fixture: testing.Fixture = undefined;

    try fixture.init(language, source);
    defer fixture.deinit();

    try declared_collect(&declared, &fixture.context);

    return declared;
}

fn declared_collect(declared: *Declared, context: *const Context) !void {
    var declarations = Declarations.of(context);

    for (0..declaration_count_max + 1) |_| {
        const declaration = declarations.next() orelse return;

        try std.testing.expect(declared.count < declaration_count_max);

        declared.spans[declared.count] = context.tokens[declaration.token].span();
        declared.count += 1;
    }
}

fn frame_first(context: *const Context, category: Category) !Frame {
    assert(category != .other);

    for (context.front.nodes_of(category)) |position| {
        if (Frame.of(context, context.view(position))) |frame| return frame;
    }

    return error.TestExpectedFrame;
}

fn expect_no_arguments(context: *const Context) !void {
    const index = for (context.tokens, 0..) |token, position| {
        if (token.is_keyword(.assert)) break position;
    } else return error.TestExpectedAssert;

    try std.testing.expectEqual(null, assert_arguments(context, @intCast(index)));
    try std.testing.expectEqual(null, assert_condition(context, @intCast(index)));
}

fn expect_namespace(expected: bool, context: *const Context) !void {
    const held = try frame_first(context, .function);

    try std.testing.expectEqual(expected, returns_a_namespace(context, held));
}

fn expect_type_level(expected: bool, context: *const Context) !void {
    const held = try frame_first(context, .function);

    try std.testing.expectEqual(expected, is_type_level(context, held));
}

fn expect_opening(context: *const Context) !void {
    const held = try frame_first(context, .@"struct");

    try std.testing.expectEqualStrings("type", held.opening_word(context));
    try std.testing.expectStringStartsWith(held.opening_line(context), "type Held struct");
}

fn calls_agree(context: *const Context) !void {
    var calls: u32 = 0;

    try std.testing.expect(context.enclosures.calls_ordered);

    for ([_]Category{ .function, .block }) |category| {
        var holders = context.views(category);

        for (0..holders.remaining) |_| {
            const holder = holders.next() orelse break;

            calls += try calls_within_agree(context, holder.span());
        }
    }

    try std.testing.expect(calls > 0);
}

fn calls_within_agree(context: *const Context, span: Span) !u32 {
    assert(span.end() <= context.source.len);

    var indexed = calls_within(context, span);
    var linear = context.views(.call);
    const total = linear.remaining;
    var count: u32 = 0;

    for (0..linear.remaining) |_| {
        const call = linear.next() orelse break;
        const held = call.span();
        if (held.offset < span.offset) continue;
        if (held.end() > span.end()) continue;

        const found = indexed.next() orelse return error.TestUnexpectedResult;

        try std.testing.expectEqual(call.index(), found.index());

        count += 1;
    }

    const surplus = indexed.next();

    try std.testing.expect(surplus == null);

    assert(count <= total);

    return count;
}

fn enclosures_agree(context: *const Context) !void {
    var functions: u32 = 0;
    var frames: u32 = 0;

    try std.testing.expect(context.front.node_count() > 0);

    for (0..context.source.len + 1) |offset| {
        const indexed = context.function_at(@intCast(offset));
        const linear = context.front.function_at(@intCast(offset));

        try std.testing.expectEqual(index_of_view(linear), index_of_view(indexed));

        const owner = signature_owner(context, @intCast(offset));
        const owner_linear = signature_owner_linear(context, @intCast(offset));

        try std.testing.expectEqual(index_of_view(owner_linear), index_of_view(owner));

        if (indexed != null) functions += 1;
    }

    for (0..context.tokens.len) |token| {
        frames += try frames_agree(context, @intCast(token));
    }

    try std.testing.expect(functions > 0);
    try std.testing.expect(frames > 0);
}

fn index_of_view(view: ?View) ?u32 {
    if (view) |present| assert(present.index() < present.node_count());

    const held = view orelse return null;

    return held.index();
}

fn frames_agree(context: *const Context, token: u32) !u32 {
    assert(token <= context.tokens.len);

    var indexed = Frame.covering(context, token);
    var count: u32 = 0;
    var total: u32 = 0;

    for (Frame.categories) |category| {
        const positions = context.front.nodes_of(category);

        total += @intCast(positions.len);

        for (0..positions.len) |step| {
            const view = context.view(positions[positions.len - 1 - step]);
            const expected = covering_linear(context, view, token) orelse continue;
            const found = indexed.next() orelse return error.TestUnexpectedResult;

            try std.testing.expectEqual(expected.view.index(), found.view.index());
            try std.testing.expectEqual(expected.frame.header, found.frame.header);
            try std.testing.expectEqual(expected.frame.start, found.frame.start);
            try std.testing.expectEqual(expected.frame.end, found.frame.end);

            count += 1;
        }
    }

    const surplus = indexed.next();

    try std.testing.expect(surplus == null);

    assert(count <= total);

    return count;
}

fn covering_linear(context: *const Context, view: View, token: u32) ?Frame.Covering {
    assert(view.span().end() <= context.source.len);
    assert(token < context.tokens.len);

    const offset = context.tokens[token].offset;
    const extent = view.span();
    const line = context.line_of(extent.end() -| 1);
    const limit = context.line_span(line).end();

    if (offset < extent.offset) return null;
    if (offset >= limit) return null;

    const frame = Frame.built_of(context, view) orelse return null;
    if (!frame.covers(token)) return null;
    return .{ .frame = frame, .view = view };
}

fn signature_owner_linear(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);

    for (Context.callable_categories) |category| {
        for (context.front.nodes_of(category)) |position| {
            const function = context.view(position);
            if (function.signature_covers(offset)) return function;
        }
    }

    return null;
}

fn spells_a_marker_by_position(
    options: *const struct { marker: []const u8, text: []const u8 },
) bool {
    var word_starts: [64]bool = undefined;

    assert(options.marker.len > 0);
    assert(options.text.len <= word_starts.len);

    if (options.marker.len > options.text.len) return false;

    for (options.text, 0..) |byte, index| {
        const previous: u8 = if (index == 0) ' ' else options.text[index - 1];
        const after_a_lower = std.ascii.isLower(previous) or std.ascii.isDigit(previous);
        const camel = std.ascii.isUpper(byte) and after_a_lower;

        word_starts[index] = !scan.is_identifier_part(previous) or camel;
    }

    const word_start = scan.is_identifier_part(options.marker[0]);
    const word_end = scan.is_identifier_part(options.marker[options.marker.len - 1]);

    for (0..options.text.len - options.marker.len + 1) |start| {
        const end = start + options.marker.len;
        if (!std.mem.eql(u8, options.text[start..end], options.marker)) continue;

        const opened = !word_start or word_starts[start];

        const closed = !word_end or end == options.text.len or !scan.is_identifier_part(
            options.text[end],
        );

        const whole = opened and closed;
        if (whole) return true;
    }

    return false;
}

fn expect_callback_verdicts(language: Language, verdicts: []const CallbackVerdict) !void {
    assert(language.lexes());
    assert(verdicts.len > 0);

    const padding: [256]u8 = @splat('\n');
    var fixture: testing.Fixture = undefined;

    try fixture.init(language, &padding);
    defer fixture.deinit();

    for (verdicts) |verdict| {
        const callback = names_a_callback_type(&fixture.context, verdict[0]);

        try std.testing.expectEqual(verdict[1], callback);
    }
}

fn expect_referenced_names(
    context: *const Context,
    text: []const u8,
    expected: []const []const u8,
) !void {
    assert(text.len <= context.source.len);
    assert(expected.len < member_count_max);

    var names = referenced_names(context, text);

    for (expected) |name| {
        const found = names.next() orelse return error.TestExpectedEqual;

        try std.testing.expectEqualStrings(name, found);
    }

    const rest = names.next();

    try std.testing.expect(rest == null);
}

fn expect_member_laws(
    language: Language,
    members: []const []const u8,
    comptime spellings: struct { optional: ?[]const u8, united: ?[]const u8 },
) !void {
    comptime assert(std.mem.count(u8, spellings.optional orelse "{s}", "{s}") == 1);
    comptime assert(std.mem.count(u8, spellings.united orelse "{s}{s}", "{s}") == 2);
    assert(language.lexes());
    assert(members.len > 0);

    const padding: [512]u8 = @splat('\n');
    var fixture: testing.Fixture = undefined;

    try fixture.init(language, &padding);
    defer fixture.deinit();

    const context = &fixture.context;

    for (members) |first| {
        var buffer: [3][160]u8 = undefined;
        const alone = names_a_callback_type(context, first);

        if (spellings.optional) |optional| {
            const wrapped = try std.mem.print(&buffer[0], optional, .{first});

            try std.testing.expectEqual(alone, names_a_callback_type(context, wrapped));
        }

        for (members) |second| {
            const either = alone or names_a_callback_type(context, second);
            const forward = try std.mem.print(&buffer[1], "{s} | {s}", .{ first, second });
            const backward = try std.mem.print(&buffer[2], "{s} | {s}", .{ second, first });

            try std.testing.expectEqual(either, names_a_callback_type(context, forward));
            try std.testing.expectEqual(either, names_a_callback_type(context, backward));

            if (spellings.united) |united| {
                const spelled = try std.mem.print(&buffer[0], united, .{ first, second });

                try std.testing.expectEqual(either, names_a_callback_type(context, spelled));
            }
        }
    }
}

test "the calls within a span agree with a linear scan" {
    for (enclosed_samples) |sample| {
        var fixture: testing.Fixture = undefined;

        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        try calls_agree(&fixture.context);
    }
}

const declaration_count_max: u32 = 256;

const Declared = struct {
    count: u32,
    source: []const u8,
    spans: [declaration_count_max]Span,

    fn contains(declared: *const Declared, name: []const u8) bool {
        assert(name.len > 0);

        return declared.count_of(name) > 0;
    }

    fn count_of(declared: *const Declared, name: []const u8) u32 {
        assert(name.len > 0);

        var found: u32 = 0;

        for (declared.spans[0..declared.count]) |held| {
            if (std.mem.eql(u8, held.text(declared.source), name)) found += 1;
        }

        assert(found <= declared.count);

        return found;
    }

    fn expect_named(declared: *const Declared, name: []const u8) !void {
        assert(name.len > 0);

        if (declared.contains(name)) return;

        declared.print();

        return error.TestExpectedName;
    }

    fn expect_unnamed(declared: *const Declared, name: []const u8) !void {
        assert(name.len > 0);

        if (!declared.contains(name)) return;

        declared.print();

        return error.TestUnexpectedName;
    }

    fn print(declared: *const Declared) void {
        std.debug.print("declared {d} names:\n", .{declared.count});

        for (declared.spans[0..declared.count]) |held| {
            std.debug.print("  {s}\n", .{held.text(declared.source)});
        }
    }
};

const Enclosed = struct {
    language: Language,
    source: []const u8,
};

const enclosed_samples = [_]Enclosed{
    .{
        .language = .rust,
        .source = "impl Display for Point {\n" ++
            "    fn fmt(&self, formatter: &mut Formatter) -> Result {\n" ++
            "        let closure = |value: u32| {\n" ++
            "            if value > 0 {\n" ++
            "                return value;\n" ++
            "            }\n" ++
            "            0\n" ++
            "        };\n" ++
            "        match self.x {\n" ++
            "            0 => write!(formatter, \"zero\"),\n" ++
            "            _ => loop {\n" ++
            "                break write!(formatter, \"{}\", closure(1));\n" ++
            "            },\n" ++
            "        }\n" ++
            "    }\n" ++
            "}\n\nstruct Holder {\n    value: u32,\n}\n",
    },
    .{
        .language = .javascript,
        .source = "(function () {\n" ++
            "    class Widget {\n" ++
            "        render() {\n" ++
            "            try {\n" ++
            "                return [1, 2].map((item) => {\n" ++
            "                    if (item) {\n" ++
            "                        return item * 2;\n" ++
            "                    }\n" ++
            "                    return 0;\n" ++
            "                });\n" ++
            "            } catch (error) {\n" ++
            "                return null;\n" ++
            "            }\n" ++
            "        }\n" ++
            "    }\n" ++
            "    const make = function () { return new Widget(); };\n" ++
            "    for (const value of [make()]) { value.render(); }\n" ++
            "})();\n",
    },
    .{
        .language = .python,
        .source = "@decorated\ndef outer(value):\n" ++
            "    def inner(item):\n" ++
            "        return lambda other: item + other\n" ++
            "    try:\n" ++
            "        for index in range(value):\n" ++
            "            if index:\n" ++
            "                yield inner(index)(1)\n" ++
            "    except ValueError:\n" ++
            "        pass\n\n\n" ++
            "class Holder:\n" ++
            "    @property\n" ++
            "    def value(self):\n" ++
            "        return [x for x in range(3)]\n",
    },
    .{
        .language = .go,
        .source = "package main\n\ntype Holder struct {\n\tvalue int\n}\n\n" ++
            "func (holder *Holder) Run() int {\n" ++
            "\tcallback := func(item int) int {\n" ++
            "\t\tswitch item {\n" ++
            "\t\tcase 0:\n" ++
            "\t\t\treturn 1\n" ++
            "\t\tdefault:\n" ++
            "\t\t\tfor index := 0; index < item; index++ {\n" ++
            "\t\t\t\tif index > 2 {\n" ++
            "\t\t\t\t\treturn index\n" ++
            "\t\t\t\t}\n" ++
            "\t\t\t}\n" ++
            "\t\t}\n" ++
            "\t\treturn 0\n" ++
            "\t}\n" ++
            "\treturn callback(holder.value)\n" ++
            "}\n",
    },
    .{
        .language = .zig,
        .source = "const Holder = struct {\n    value: u32,\n\n" ++
            "    pub fn run(holder: *const Holder) u32 {\n" ++
            "        for (0..holder.value) |index| {\n" ++
            "            if (index > 2) return @intCast(index);\n" ++
            "        }\n\n" ++
            "        return switch (holder.value) {\n" ++
            "            0 => 1,\n" ++
            "            else => blk: {\n" ++
            "                break :blk 2;\n" ++
            "            },\n" ++
            "        };\n" ++
            "    }\n" ++
            "};\n",
    },
};

const CallbackVerdict = struct { []const u8, bool };

test "the enclosures agree with a linear scan" {
    for (enclosed_samples) |sample| {
        var fixture: testing.Fixture = undefined;

        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        try enclosures_agree(&fixture.context);
    }
}

test "an assertion with no argument names no arguments" {
    const sources = [_][]const u8{ "assert", "assert\n", "assert  " };

    for (sources) |source| {
        var fixture: testing.Fixture = undefined;

        try fixture.init(.python, source);
        defer fixture.deinit();

        try expect_no_arguments(&fixture.context);
    }
}

test "a parameter names itself past its attributes" {
    const declared = try declared_of(.rust, "fn f(#[allow(unused)] value: u32) {\n}\n");

    try declared.expect_named("value");
    try declared.expect_unnamed("allow");
}

test "a with expression binds nothing" {
    const source = "def generator(ctx):\n    with ctx:\n        return None\n";
    const declared = try declared_of(.python, source);

    try std.testing.expectEqual(1, declared.count_of("ctx"));
}

test "an annotated name outside a with still binds" {
    const declared = try declared_of(.python, "def f():\n    total: int = 0\n    return total\n");

    try declared.expect_named("total");
}

test "a struct pattern parameter binds nothing" {
    const declared = try declared_of(.rust, "fn f(Point { x, y }: Point) {\n}\n");

    try declared.expect_unnamed("Point");
}

test "a qualified name is not a binding" {
    const source = "fn f<'t, I>(mappings: I) -> HashMap<&'t str, Vec<String>>\nwhere\n" ++
        "I: IntoIterator<Item = (&'t GlobMatcher, &'t MappingTarget<'t>)>,\n{\n" ++
        "for mapping in mappings {\n" ++
        "if let (matcher, MappingTarget::MapTo(s)) = mapping {\n" ++
        "g(matcher, s);\n        }\n    }\n}\n";

    const declared = try declared_of(.rust, source);

    try declared.expect_unnamed("MappingTarget");
}

test "a name run binds each name" {
    const declared = try declared_of(.go, "package main\n\nvar first, second int\n");

    try declared.expect_named("first");
    try declared.expect_named("second");
}

test "a modifier does not close a statement" {
    const source = "fn f() void {\n    comptime var len: usize = 0;\n    _ = len;\n}\n";
    const declared = try declared_of(.zig, source);

    try declared.expect_named("len");
}

test "a zig comptime type parameter returns a namespace" {
    const source = "fn Held(comptime T: type) type {\n    return struct { value: T };\n}\n";
    var fixture: testing.Fixture = undefined;

    try fixture.init(.zig, source);
    defer fixture.deinit();

    try expect_namespace(true, &fixture.context);
}

test "a zig function returning a value is no namespace" {
    const source = "fn held(value: u32) u32 {\n    return value;\n}\n";
    var fixture: testing.Fixture = undefined;

    try fixture.init(.zig, source);
    defer fixture.deinit();

    try expect_namespace(false, &fixture.context);
}

test "a folded needle is found whatever the case" {
    try std.testing.expect(scan.contains_folded(&.{ .haystack = "HeldValue", .needle = "value" }));
    try std.testing.expect(scan.contains_folded(&.{ .haystack = "value", .needle = "value" }));
    try std.testing.expect(!scan.contains_folded(&.{ .haystack = "HeldValu", .needle = "value" }));
    try std.testing.expect(!scan.contains_folded(&.{ .haystack = "", .needle = "value" }));
    try std.testing.expect(!scan.contains_folded(&.{ .haystack = "value", .needle = "" }));
}

test "a format string interpolates a name as a field, a width, or a precision" {
    const interpolated = [_][]const u8{
        "\"{held}\"",
        "\"{held:?}\"",
        "\"{:>held$}\"",
        "\"{value:.held$}\"",
        "\"{:1$.held$}\"",
        "\"{:0held$}\"",
    };

    const literal = [_][]const u8{
        "\"held\"",
        "\"{{held}}\"",
        "\"held$\"",
        "\"{} held$\"",
        "\"{{:held$}}\"",
        "\"{:w2held$}\"",
        "\"{heldover}\"",
    };

    for (interpolated) |text| {
        try std.testing.expect(interpolates(&.{ .name = "held", .text = text }));
    }

    for (literal) |text| {
        try std.testing.expect(!interpolates(&.{ .name = "held", .text = text }));
    }
}

test "a zig type parameter makes a declaration type level" {
    const source = "const Held = struct {\n    fn make(comptime T: type) T {\n" ++
        "        return undefined;\n    }\n};\n";

    var fixture: testing.Fixture = undefined;

    try fixture.init(.zig, source);
    defer fixture.deinit();

    try expect_type_level(true, &fixture.context);
}

test "a zig value parameter leaves it alone" {
    const source = "const Held = struct {\n    fn make(value: u32) u32 {\n" ++
        "        return value;\n    }\n};\n";

    var fixture: testing.Fixture = undefined;

    try fixture.init(.zig, source);
    defer fixture.deinit();

    try expect_type_level(false, &fixture.context);
}

test "a block opens with the word that declares it" {
    const source = "package main\n\ntype Held struct {\n\tvalue int\n}\n";
    var fixture: testing.Fixture = undefined;

    try fixture.init(.go, source);
    defer fixture.deinit();

    try expect_opening(&fixture.context);
}

test "a short declaration binds every name before it" {
    const source = "package main\n\nfunc run() {\n\tfirst, second, third := call()\n" ++
        "\t_, _, _ = first, second, third\n}\n";

    const declared = try declared_of(.go, source);

    try declared.expect_named("first");
    try declared.expect_named("second");
    try declared.expect_named("third");
}

test "a grouped declaration binds each line" {
    const source = "package main\n\nvar (\n\tfirst int\n\t// A comment between them.\n" ++
        "\tsecond int\n)\n";

    const declared = try declared_of(.go, source);

    try declared.expect_named("first");
    try declared.expect_named("second");
}

test "a grouped declaration skips a constructed value" {
    const source = "package main\n\nvar (\n\tfirst = make(map[string]int)\n\tsecond int\n)\n";
    const declared = try declared_of(.go, source);

    try declared.expect_named("first");
    try declared.expect_named("second");
    try declared.expect_unnamed("make");
}

test "a grouped declaration stops at its closing parenthesis" {
    const source = "package main\n\nvar (\n\tfirst int\n)\n\nfunc run(outside int) int {\n" ++
        "\treturn outside\n}\n";

    const declared = try declared_of(.go, source);

    try declared.expect_named("first");
    try std.testing.expectEqual(1, declared.count_of("outside"));
}

test "a name run in a group binds every name" {
    const declared = try declared_of(.go, "package main\n\nvar (\n\tfirst, second int\n)\n");

    try declared.expect_named("first");
    try declared.expect_named("second");
}

test "a parameter names itself past two attributes" {
    const source = "fn held(#[allow(unused)] #[cfg(test)] value: u32) {\n}\n";
    const declared = try declared_of(.rust, source);

    try declared.expect_named("value");
    try declared.expect_unnamed("allow");
    try declared.expect_unnamed("cfg");
}

test "a parameter names itself past a nested attribute" {
    const source = "fn held(#[cfg(any(test, feature = \"held\"))] value: u32) {\n}\n";
    const declared = try declared_of(.rust, source);

    try declared.expect_named("value");
    try declared.expect_unnamed("cfg");
}

test "a lambda takes a name only where a key or a plain assignment binds it" {
    const sources = [_]struct { Language, []const u8, []const []const u8 }{
        .{ .javascript, "const a = { held: (v) => v + 1 };\n", &.{"held"} },
        .{ .javascript, "const a = [held, (v) => v + 1];\n", &.{} },
        .{ .javascript, "call(held, (v) => v + 1);\n", &.{} },
        .{ .javascript, "const a = (held, (v) => v + 1);\n", &.{} },
        .{ .javascript, "const held = (v) => v + 1;\n", &.{"held"} },
        .{ .python, "a = (held, lambda v: v + 1)\n", &.{} },
        .{ .python, "a = [held, lambda v: v + 1]\n", &.{} },
        .{ .python, "TABLE = {bytes: lambda v: v + 1}\n", &.{} },
        .{ .python, "held = lambda v: v + 1\n", &.{"held"} },
        .{ .python, "held = other = lambda v: v + 1\n", &.{"held"} },
        .{ .python, "held += lambda v: v + 1\n", &.{} },
        .{ .typescript, "const a = { held: (v: number) => v + 1 };\n", &.{"held"} },
        .{ .typescript, "call(held, (v: number) => v + 1);\n", &.{} },
        .{ .typescript, "held ??= (v: number) => v + 1;\n", &.{"held"} },
    };

    for (sources) |source| {
        const language, const text, const expected = source;
        var fixture: testing.Fixture = undefined;

        try fixture.init(language, text);
        defer fixture.deinit();

        var lambdas = fixture.context.views(.lambda);
        const lambda = lambdas.next() orelse return error.TestExpectedLambda;
        const bound = bound_name_of(&fixture.context, lambda);
        const surplus = lambdas.next();

        try std.testing.expectEqual(expected.len == 1, bound != null);
        try std.testing.expectEqual(null, surplus);

        if (bound) |position| {
            const name = fixture.context.tokens[position];

            try std.testing.expectEqualStrings(expected[0], fixture.context.text(name));
        }
    }
}

test "TIGER-1345 a target that nests deeper than the bound names no literal" {
    const gpa = std.testing.allocator;

    for ([_]u32{ 1, 63, 64, 65, 200 }) |count| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(gpa);

        try source.appendSlice(gpa, "package p\n\nfunc f() {\n\ta");

        for (0..count) |_| try source.appendSlice(gpa, "[0]");

        try source.appendSlice(gpa, ", b = func() {}, func() {}\n}\n");

        var fixture: testing.Fixture = undefined;

        try fixture.init(.go, source.items);
        defer fixture.deinit();

        var lambdas = fixture.context.views(.lambda);
        const deep = bound_name_of(&fixture.context, lambdas.next().?);
        const plain = bound_name_of(&fixture.context, lambdas.next().?);

        try std.testing.expectEqual(count < 64, deep != null);
        try std.testing.expect(plain != null);
    }
}

test "TIGER-1345 each function literal of a go or odin value list takes its own name" {
    const sources = [_]struct { Language, []const u8, []const u8 }{
        .{ .go, "var first, second = func() {}, func() {}\n", "first second" },
        .{ .go, "var first, second func() = func() {}, func() {}\n", "first second" },
        .{ .go, "var first, second = (func() {}), (func() {})\n", "first second" },
        .{ .go, "var count, held = 3, func() {}\n", "held" },
        .{ .go, "var (\n\tone, held = 3, func() {}\n\t_, other = 3, func() {}\n)\n", "held other" },
        .{ .go, "func f() {\n\ta, b := /* one, two */ func() {}, func() {}\n}\n", "a b" },
        .{ .go, "var first, second = func() {}, /* next */ func() {}\n", "first second" },
        .{ .go, "var first = 1, func() {}\n", "-" },
        .{ .go, "func f() {\n\t(a), *b = func() {}, func() {}\n}\n", "a b" },
        .{ .go, "func f() {\n\ta[index], b = func() {}, func() {}\n}\n", "a b" },
        .{ .go, "func f() {\n\ta.first, (*a).second = func() {}, func() {}\n}\n", "first second" },
        .{ .go, "func f() {\n\ta[0], a[\"held\"] = func() {}, func() {}\n}\n", "a held" },
        .{ .go, "func f() {\n\ta[\"\"], b = func() {}, func() {}\n}\n", "a b" },
        .{ .go, "func f() {\n\tcall(1, func() {})\n}\n", "-" },
        .{ .go, "var a = b{held: func() {}, \"c\": func() {}, 0: func() {}}\n", "held - -" },
        .{ .odin, "first, second := proc() {}, proc() {}\n", "first second" },
        .{ .odin, "first, second: proc() = proc() {}, proc() {}\n", "first second" },
        .{ .odin, "first, second := (proc() {}), (proc() {})\n", "first second" },
        .{ .odin, "count, held := 3, proc() {}\n", "held" },
        .{ .odin, "@(private) first, second := proc() {}, proc() {}\n", "first second" },
        .{ .odin, "first, second := proc() {}, /* next */ proc() {}\n", "first second" },
        .{ .odin, "first := 1, proc() {}\n", "-" },
        .{ .odin, "f :: proc() {\n    (a), b^ = proc() {}, proc() {}\n}\n", "a b" },
        .{ .odin, "f :: proc() {\n    a[index], b = proc() {}, proc() {}\n}\n", "a b" },
        .{ .odin, "f :: proc() {\n    a, b := 1, #force_inline proc() {}\n}\n", "b" },
        .{ .odin, "f :: proc() {\n    a, held := one(), proc() {}\n}\n", "held" },
        .{ .odin, "f :: proc() {\n    a, b, held := two(), proc() {}\n}\n", "held" },
        .{ .odin, "f :: proc() {\n    a, held, b, c := one(), proc() {}, two()\n}\n", "held" },
        .{ .odin, "f :: proc() {\n    a, held, b, c, d := g(), proc() {}, 3, h()\n}\n", "held" },
        .{ .odin, "f :: proc() {\n    held, a, b := proc() {}, two()\n}\n", "held" },
        .{ .odin, "f :: proc() {\n    a.b, c.d = proc() {}, proc() {}\n}\n", "b d" },
        .{ .odin, "f :: proc() {\n    a[0], a[\"held\"] = proc() {}, proc() {}\n}\n", "a held" },
        .{ .odin, "f :: proc() {\n    call(1, proc() {})\n}\n", "-" },
        .{ .odin, "a := B{held = proc() {}, \"c\" = proc() {}, 0 = proc() {}}\n", "held - -" },
        .{ .odin, "a := [Kind]proc(){.First = proc() {}, .Second = proc() {}}\n", "- -" },
    };

    const gpa = std.testing.allocator;

    for (sources) |source| {
        const language, const text, const expected = source;
        const whole = try std.mem.concat(gpa, u8, &.{ "package p\n\n", text });
        defer gpa.free(whole);

        var fixture: testing.Fixture = undefined;

        try fixture.init(language, whole);
        defer fixture.deinit();

        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(gpa);

        var lambdas = fixture.context.views(.lambda);

        for (0..lambdas.remaining) |_| {
            const lambda = lambdas.next() orelse break;
            if (lambda.parent().?.category() == .function) continue;

            const position = bound_name_of(&fixture.context, lambda);
            const name = if (position) |held| bound_name_text(&fixture.context, held) else "-";

            if (names.items.len > 0) try names.append(gpa, ' ');
            try names.appendSlice(gpa, name);
        }

        try std.testing.expectEqualStrings(expected, names.items);
    }
}

test "a force unwrap starts where the zig tokenizer puts a period before a question mark" {
    const source = "fn sample(held: ?*Node, maybe: ?u32, items: []const ?u8) u32 {\n" ++
        "    const first = held.?.value;\n    const second = maybe. ?;\n" ++
        "    const third = items[0].?;\n    const fourth = held.?.*.count;\n" ++
        "    const fifth = maybe.\n        ?;\n    const point = .{ .x = 1 };\n" ++
        "    const named = \"held.?\";\n    // maybe.?\n" ++
        "    return first + second + third + fourth + fifth + point.x + named.len;\n}\n";

    const gpa = std.testing.allocator;
    var fixture: testing.Fixture = undefined;

    try fixture.init(.zig, source);
    defer fixture.deinit();

    var expected: std.ArrayList(u32) = .empty;
    defer expected.deinit(gpa);

    var found: std.ArrayList(u32) = .empty;
    defer found.deinit(gpa);

    var tokenizer: std.zig.Tokenizer = .init(source);
    var previous = tokenizer.next();

    for (0..source.len) |_| {
        const token = tokenizer.next();
        const unwraps = previous.tag == .period and token.tag == .question_mark;
        if (unwraps) try expected.append(gpa, @intCast(previous.loc.start));
        if (token.tag == .eof) break;

        previous = token;
    }

    const context = &fixture.context;

    for (context.tokens, 0..) |token, index| {
        if (!starts_a_force_unwrap(context, context.tokens, index)) continue;

        try found.append(gpa, token.offset);
    }

    try std.testing.expectEqual(5, expected.items.len);
    try std.testing.expectEqualSlices(u32, expected.items, found.items);
}

test "a marker agrees with a scan at every position" {
    const markers = [_][]const u8{ "=>", "Callable", "Fn(", "dyn Fn", "fn (", "fn(", "proc \"" };

    const fragments = [_][]const u8{
        "",
        " ",
        "\"",
        "(",
        ".",
        "9",
        "=>",
        "Any",
        "Async",
        "Callable",
        "Fn",
        "Type",
        "_",
        "a",
        "dyn",
        "fn",
        "proc",
    };

    const slots: u32 = 4;
    const total = std.math.pow(u32, fragments.len, slots);

    for (0..total) |code| {
        var buffer: [64]u8 = undefined;
        var length: usize = 0;
        var rest = code;

        for (0..slots) |_| {
            const fragment = fragments[rest % fragments.len];

            @memcpy(buffer[length..][0..fragment.len], fragment);
            length += fragment.len;
            rest = @divFloor(rest, fragments.len);
        }

        const text = buffer[0..length];

        for (markers) |marker| {
            const expected = spells_a_marker_by_position(&.{ .marker = marker, .text = text });
            const spelled = spells_a_marker(&.{ .marker = marker, .text = text });

            try std.testing.expectEqual(expected, spelled);
        }
    }
}

test "a referenced name reads alike through a quote, a wrapper, and a union with none" {
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ "Formatter", &.{"Formatter"} },
        .{ "Handler[int]", &.{"Handler"} },
        .{ "Union[str, Formatter]", &.{ "str", "Formatter" } },
        .{ "ft.RouteCallable | Loader", &.{ "ft.RouteCallable", "Loader" } },
        .{ "list[Formatter]", &.{} },
        .{ "Optional[Transform[int]]", &.{"Transform"} },
    };

    const padding: [512]u8 = @splat('\n');
    var fixture: testing.Fixture = undefined;

    try fixture.init(.python, &padding);
    defer fixture.deinit();

    for (cases) |case| {
        var buffer_optional: [128]u8 = undefined;
        var buffer_quoted: [128]u8 = undefined;
        var buffer_united: [128]u8 = undefined;
        var names_united: [member_count_max][]const u8 = undefined;

        @memcpy(names_united[0..case[1].len], case[1]);
        names_united[case[1].len] = "None";

        const text_optional = try std.mem.print(&buffer_optional, "Optional[{s}]", .{case[0]});
        const text_quoted = try std.mem.print(&buffer_quoted, "\"{s}\"", .{case[0]});
        const text_united = try std.mem.print(&buffer_united, "{s} | None", .{case[0]});
        const united = names_united[0 .. case[1].len + 1];

        try expect_referenced_names(&fixture.context, case[0], case[1]);
        try expect_referenced_names(&fixture.context, text_optional, case[1]);
        try expect_referenced_names(&fixture.context, text_quoted, case[1]);
        try expect_referenced_names(&fixture.context, text_united, united);
    }
}

test "a quoted type outside python references no name" {
    const padding: [64]u8 = @splat('\n');
    var fixture: testing.Fixture = undefined;

    try fixture.init(.typescript, &padding);
    defer fixture.deinit();

    try expect_referenced_names(&fixture.context, "\"Formatter\"", &.{});
    try expect_referenced_names(&fixture.context, "Handler<number> | undefined", &.{
        "Handler",
        "undefined",
    });
}

test "a word marker counts as a whole name or as the last word of a camel case name" {
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "Callable", "TemplateFilterCallable", true },
        .{ "Callable", "ft.RouteCallable | None", true },
        .{ "Callable", "Optional[_LoaderCallable]", true },
        .{ "Callable", "x9Callable", true },
        .{ "Callable", "CallableType", false },
        .{ "Callable", "NormalizedCallableType", false },
        .{ "Callable", "AnyCallableT", false },
        .{ "Callable", "Any_Callable", false },
        .{ "Callable", "HTTPCallable", false },
        .{ "Fn(", "AsyncFn(u32)", true },
        .{ "fn(", "hash_fn(u64)", false },
        .{ "fn(", "hashfn(u64)", false },
        .{ "Function", "MiddlewareFunction", true },
        .{ "Function", "FunctionDeclaration", false },
    };

    for (cases) |case| {
        const spelled = spells_a_marker(&.{ .marker = case[0], .text = case[1] });

        try std.testing.expectEqual(case[2], spelled);
    }
}

test "a sequence keeps its spelling under a prefix and a callback becomes one in a slice" {
    const sequences = [_][]const u8{
        "[]const *const fn (u32) void",
        "?[]const *const fn (u32) void",
        "*const [4]*const fn () void",
        "&[fn(u32)]",
        "&mut [fn(u32)]",
        "[]func(int)",
        "map[string]func(int)",
        "[]proc(n: int)",
        "distinct []proc()",
        "map[string]proc(n: int)",
        "list[Callable[[int], None]]",
        "typing.List[Callable[[], None]]",
        "dict[str, Callable[[int], None]]",
        "collections.abc.Sequence[Callable[[], None]]",
        "Vec<fn(u32)>",
        "std::vec::Vec<Box<dyn Fn()>>",
        "std.StringHashMap(*const fn (u32) void)",
        "Array<() => void>",
        "(() => void)[]",
        "Array<() => void>[]",
        "[]const *const fn (u32) void;",
    };

    const callbacks = [_][]const u8{
        "*const fn (u32) void",
        "?*const fn (u32) void",
        "fn(u32)",
        "&dyn Fn(u32)",
        "Box<dyn Fn(u32)>",
        "Option<fn(u32)>",
        "func(int)",
        "proc(n: int)",
        "#type proc(n: int)",
        "Callable[[int], None]",
        "Optional[Callable[[int], None]]",
        "(value: number) => void",
        "() => string[]",
        "() => (string | number)[]",
    };

    const prefixes = [_][]const u8{ "&", "&mut ", "*const ", "?" };

    for (sequences) |sequence| {
        try std.testing.expect(spells_a_sequence(sequence));

        for (prefixes) |prefix| {
            var buffer: [128]u8 = undefined;
            const prefixed = try std.mem.print(&buffer, "{s}{s}", .{ prefix, sequence });

            try std.testing.expect(spells_a_sequence(prefixed));
        }
    }

    for (callbacks) |callback| {
        var buffer: [128]u8 = undefined;
        const sliced = try std.mem.print(&buffer, "[]{s}", .{callback});

        try std.testing.expect(!spells_a_sequence(callback));
        try std.testing.expect(spells_a_sequence(sliced));
    }
}

test "a union names a callback when a member does, in any order and any spelling" {
    const python = [_][]const u8{
        "Callable[[int], bool]",
        "t.Callable[..., Any]",
        "Sequence[int]",
        "list[Callable[[int], bool]]",
        "dict[str, Callable[..., Any]]",
        "int",
        "None",
    };

    const typescript = [_][]const u8{
        "(() => void)",
        "((value: number) => string)",
        "Array<() => void>",
        "(() => void)[]",
        "number",
        "undefined",
    };

    const rust = [_][]const u8{ "fn(u32)", "Box<dyn Fn()>", "Vec<fn(u32)>", "&[fn(u32)]", "u32" };

    try expect_member_laws(.python, &python, .{
        .optional = "Optional[{s}]",
        .united = "Union[{s}, {s}]",
    });

    try expect_member_laws(.typescript, &typescript, .{ .optional = null, .united = null });
    try expect_member_laws(.rust, &rust, .{ .optional = "Option<{s}>", .united = null });
}

test "a wrapped or united type names a callback as its members do" {
    try expect_callback_verdicts(.python, &.{
        .{ "Callable[[int], bool]", true },
        .{ "Sequence[int] | int | Callable[[int], bool] | None", true },
        .{ "Optional[Sequence[Callable[[int], bool]]]", false },
        .{ "Union[Sequence[int], Callable[[int], bool]]", true },
        .{ "dict[str, Callable[..., Any]] | None", false },
        .{ "Optional[Callable[[], None]]", true },
        .{ "Union[Optional[list[Callable[[], None]]], None]", false },
    });

    try expect_callback_verdicts(.typescript, &.{
        .{ "Array<number> | (() => void)", true },
        .{ "undefined | Array<() => void>", false },
        .{ "(() => void)[] | null", false },
        .{ "() => string[] | null", true },
    });

    try expect_callback_verdicts(.rust, &.{
        .{ "Option<Vec<fn(u32)>>", false },
        .{ "Option<fn(u32)>", true },
        .{ "Option<Box<dyn Fn()>>", true },
    });
}

test "a python staticmethod decorator matches through spaces, builtins, and parentheses" {
    const cases = [_]struct { []const u8, bool }{
        .{ "class C:\n    @staticmethod\n    def f(self, x):\n        return self, x\n", true },
        .{ "class C:\n    @ staticmethod\n    def f(self, x):\n        return self, x\n", true },
        .{
            "class C:\n    @builtins.staticmethod\n    def f(self, x):\n        return self, x\n",
            true,
        },
        .{
            "class C:\n    @(staticmethod)\n    def f(self, x):\n        return self, x\n",
            true,
        },
        .{
            "class C:\n    @(builtins.staticmethod)\n    def f(self, x):\n" ++
                "        return self, x\n",
            true,
        },
        .{
            "class C:\n    @other.staticmethod\n    def f(self, x):\n        return self, x\n",
            false,
        },
        .{ "class C:\n    @classmethod\n    def f(cls, x):\n        return cls, x\n", false },
    };

    for (cases) |entry| {
        const source, const expected = entry;
        var fixture: testing.Fixture = undefined;

        try fixture.init(.python, source);
        defer fixture.deinit();

        var functions = fixture.context.views(.function);
        const function = functions.next() orelse return error.TestExpectedFunction;

        try std.testing.expectEqual(expected, is_static_method(&fixture.context, function));
    }
}
