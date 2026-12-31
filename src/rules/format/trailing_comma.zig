const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const owners = @import("../owners.zig");
const rust_paths = @import("../rust_paths.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Category = scylla.View.Category;
const Context = @import("../context.zig");
const JavascriptKind = scylla.javascript.Kind;
const JavascriptView = scylla.javascript.View;
const MacroPlaces = @import("macro_places.zig");
const OdinView = scylla.odin.View;
const PythonKind = scylla.python.Kind;
const Rule = scylla.Rule;
const RustKind = scylla.rust.Kind;
const RustView = scylla.rust.View;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const ZigKind = scylla.zig.Kind;

const Brace = struct {
    index: u32,
    place: MacroPlaces.Place,
};

const BracketKind = enum {
    comma_only,
    list,
    none,
    other,
    rest_list,
};

const Element = struct {
    last: u32,
    start: u32,
};

const Lambdas = struct {
    unclosed: u32 = 0,

    fn separates(lambdas: *Lambdas, context: *const Context, token: Token) bool {
        assert(Token.is_significant(token.kind));
        assert(token.end() <= context.source.len);

        if (context.front.language != .python) return token.is_punctuation(.comma);

        if (token.is_keyword(.lambda)) {
            lambdas.unclosed += 1;

            return false;
        }

        if (token.is_punctuation(.colon)) {
            lambdas.unclosed -|= 1;

            return false;
        }

        if (!token.is_punctuation(.comma)) return false;
        return lambdas.unclosed == 0;
    }
};

const Site = struct {
    close: u32,
    inside: MacroPlaces.Place,
    open: u32,
    place: MacroPlaces.Place,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"To wrap a function signature, call or data structure, add a trailing " ++
                "comma, close your eyes and let `zig fmt` do the rest.\"",
        },
    },
    .code = "TS055",
    .default_on = false,
    .description = "Wrapped lists end with a trailing comma, so adding or removing the last " ++
        "element is a one-line change.",
    .explanation = "",
    .fix_title = "Add the trailing comma",
    .fixable = .sometimes,
    .group = .stable,
    .name = "trailing-comma",
    .severity = .information,
    .summary = "A wrapped list ends with a trailing comma",
    .url = "",
};

const array_nest_max: u32 = 8;
const attribute_sigil = "#";
const closure_bar = "|";
const data_structure_words = [_][]const u8{ "enum", "export", "import", "struct", "union" };
const field_prefix_count_max: u32 = 8;
const field_prefixes = [_][]const u8{ "..", "mut", "ref" };
const field_separators = [_][]const u8{ ",", ":" };
const header_barriers = [_][]const u8{ ";", "=>" };
const header_lookbehind_max: u32 = 256;
const header_openers = [_][]const u8{ "->", "where" };
const membership_word = "in";
const message = "the wrapped list ends without a trailing comma";
const metavariable_sigil = "$";
const nested_categories = [_]Category{ .name, .parameters, .type };
const pattern_followers = [_][]const u8{ "=", "in", "|" };
const python_match_words = [_][]const u8{ "case", "match" };
const rust_infix_keywords = [_][]const u8{ "as", "else", "in" };
const rust_rest_word = "..";
const rust_use_word = "use";
const rust_value_keywords = [_][]const u8{
    "Self",
    "await",
    "crate",
    "false",
    "self",
    "super",
    "true",
};

const rust_variadic_word = "...";
const search_steps_max: u32 = 34;

pub fn run(context: *const Context, sink: *Sink) void {
    const tokens = context.tokens;
    var places: MacroPlaces = .start;

    for (tokens, 0..) |token, token_index| {
        const index: u32 = @intCast(token_index);
        const place = places.step(context, index);
        if (token.length == 0) continue;

        const close = list_close_of(context, index) orelse continue;
        if (close <= index) continue;
        if (context.line_of(token.offset) == context.line_of(tokens[close].offset)) continue;

        switch (place) {
            .definition, .matcher, .unverified => continue,
            .source, .spelled, .tokens => {},
        }

        const site: Site = .{
            .close = close,
            .inside = places.inside(),
            .open = index,
            .place = place,
        };

        const bracket = list_kind_of(context, &site);
        if (bracket == .none) continue;
        if (!places.admits_a_list(context, index)) continue;

        judge(context, sink, bracket, &site);
    }
}

fn judge(context: *const Context, sink: *Sink, bracket: BracketKind, site: *const Site) void {
    assert(bracket != .none);
    assert(site.open < site.close);

    const element = element_last_of(context, bracket, site) orelse return;
    const held = context.tokens[element.last];

    assert(element.last < site.close);

    if (held.is_punctuation(.comma)) return;
    if (held.is_punctuation(.semicolon)) return;
    if (closes_a_block_or_hugged_literal(context, site, element.last)) return;
    if (closes_a_do_body(context, .{ .close = site.close, .last = element.last })) return;
    if (spreads(context, &.{ .bracket = bracket, .element = element, .open = site.open })) return;
    if (MacroPlaces.repeats(context, element.last)) return;

    if (!lays_one_per_line(context, site, element.last)) {
        sink.report(span_reported(context, element.last), message);

        return;
    }

    comma_report(context, sink, element.last);
}

fn list_close_of(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.opens_a_group_or_block()) return context.pairs.partner_of(index);
    if (token.is_punctuation(.less)) return generic_close_of(context, index);
    return null;
}

fn list_kind_of(context: *const Context, site: *const Site) BracketKind {
    assert(site.open < site.close);
    assert(site.close < context.tokens.len);

    const opener = context.tokens[site.open];
    if (opener.is_punctuation(.less)) return .list;
    if (wrapped_only_by_multiline_string(context, .{
        .close = site.close,
        .open = site.open,
    })) return .none;

    const bracket = js_list_kind_of(context, .{ .close = site.close, .open = site.open });
    if (bracket != .other) return bracket;
    if (opens_a_zig_asm(context, site.open)) return .none;
    if (MacroPlaces.opens_a_repetition(context, site.open)) return .none;

    if (opener.kind == .block_start) {
        const brace: Brace = .{ .index = site.open, .place = site.place };

        return if (opens_a_data_structure(context, brace)) .other else .none;
    }

    return if (owner_holds_a_list(context, site.open)) .other else .none;
}

fn owner_holds_a_list(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].opens_a_group_or_block());

    switch (context.front.language) {
        .odin => {
            if (context.tokens[index].is_punctuation(.bracket_open)) return false;

            const owner = owners.innermost_at(context, OdinView, index) orelse return true;

            return switch (owner.kind()) {
                .asm_template,
                .block,
                .cast_expression,
                .conditional_type,
                .parenthesized_expression,
                .switch_statement,
                => false,
                else => true,
            };
        },
        .rust => {
            const owner = owners.innermost_at(context, RustView, index) orelse return true;

            return switch (owner.kind()) {
                .assoc_type,
                .constraint,
                .expr_array,
                .expr_call,
                .expr_method_call,
                .expr_struct,
                .expr_tuple,
                .fields_named,
                .fields_unnamed,
                .item_enum,
                .macro,
                .meta_list,
                .pat_slice,
                .pat_struct,
                .pat_tuple,
                .pat_tuple_struct,
                .path_segment,
                .signature,
                .type_bare_fn,
                .type_tuple,
                .use_group,
                => true,
                else => false,
            };
        },
        else => return true,
    }
}

fn generic_close_of(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);
    assert(context.tokens[index].is_punctuation(.less));

    return switch (context.front.language) {
        .rust => rust_generic_close_of(context, index),
        .typescript => ts_generic_close_of(context, index),
        else => null,
    };
}

fn ts_generic_close_of(context: *const Context, index: u32) ?u32 {
    assert(context.front.language == .typescript);
    assert(index < context.tokens.len);

    if (context.front.node_count() == 0) return null;

    const root = context.front.root_as(JavascriptView);
    const nodes = root.tree.slice();
    const start = owners.node_at_or_before(nodes, index) orelse return null;
    var cursor: ?u32 = start;

    for (0..nodes.len) |_| {
        const held = cursor orelse return null;
        const node = nodes[held];
        if (node.token_start < index) return null;

        if (node.token_start == index) {
            const kind = root.tree.kind_at(held);

            if (kind == .type_parameters) {
                if (node.token_end <= index + 1) return null;

                const close = node.token_end - 1;
                if (context.tokens[close].exact_kind(JavascriptKind) != .greater) return null;
                assert(close > index);

                return close;
            }
        }

        cursor = root.tree.parent_of(held);
    }

    return null;
}

fn rust_generic_close_of(context: *const Context, index: u32) ?u32 {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    if (context.front.node_count() == 0) return null;

    const root = context.front.root_as(RustView);
    const nodes = root.tree.slice();
    const start = owners.node_at_or_before(nodes, index) orelse return null;
    var cursor: ?u32 = start;

    for (0..nodes.len) |_| {
        const held = cursor orelse return null;

        if (nodes[held].token_end > index) {
            const view = root.at(held);

            if (rust_owns_generic_list(view.kind())) {
                if (rust_direct_generic_close(context, view, index)) |close| return close;
            }
        }

        cursor = root.tree.parent_of(held);
    }

    return null;
}

fn rust_owns_generic_list(kind: RustKind) bool {
    const owned = switch (kind) {
        .assoc_type,
        .bound_lifetimes,
        .constraint,
        .expr_method_call,
        .generics,
        .path_segment,
        .precise_capture,
        => true,
        else => false,
    };

    if (owned) assert(kind.is_node());

    return owned;
}

fn rust_direct_generic_close(context: *const Context, view: RustView, open: u32) ?u32 {
    assert(context.front.language == .rust);
    assert(open < context.tokens.len);
    assert(view.span().end() <= context.source.len);

    var positions = view.positions();
    var opened = false;

    for (0..view.raw.len + 1) |_| {
        const position = positions.next() orelse return null;

        if (!opened) {
            if (position == open) opened = true;

            continue;
        }

        if (context.tokens[position].exact_kind(RustKind) == .greater) return position;
    }

    return null;
}

fn opens_a_zig_asm(context: *const Context, open: u32) bool {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(tokens[open].opens_a_group_or_block() or tokens[open].is_punctuation(.less));

    if (context.front.language != .zig) return false;
    if (!tokens[open].is_punctuation(.paren_open)) return false;

    const before = context.significant_before(open) orelse return false;
    const exact = tokens[before].exact_kind(ZigKind) orelse return false;
    if (exact == .asm_keyword) return true;
    if (exact != .volatile_keyword) return false;

    const earlier = context.significant_before(before) orelse return false;
    return tokens[earlier].exact_kind(ZigKind) == .asm_keyword;
}

fn lays_one_per_line(context: *const Context, site: *const Site, last: u32) bool {
    const tokens = context.tokens;

    assert(site.open < last);
    assert(last < site.close);

    if (context.line_of(
        tokens[site.close].offset,
    ) == context.line_of(tokens[last].offset)) return false;

    var cursor = site.open + 1;
    var before = site.open;
    var lambdas: Lambdas = .{};
    var starting = true;

    for (0..site.close - site.open) |_| {
        if (cursor >= site.close) break;

        const token = tokens[cursor];

        if (Token.is_significant(token.kind)) {
            if (starting) {
                if (context.line_of(token.offset) == context.line_of(tokens[before].offset)) {
                    return false;
                }

                starting = false;
            }

            if (lambdas.separates(context, token)) {
                starting = true;
                before = cursor;
            }
        }

        if (nested_last(context, site, cursor)) |partner| cursor = partner;

        cursor += 1;
    }

    return true;
}

fn closes_a_do_body(context: *const Context, options: struct { close: u32, last: u32 }) bool {
    assert(options.last < options.close);
    assert(options.close < context.tokens.len);

    if (context.front.language != .odin) return false;

    const tokens = context.tokens;

    const ended = for (tokens[options.last + 1 .. options.close]) |token| {
        if (token.kind == .newline) break true;
    } else false;

    if (!ended) return false;

    var cursor = options.last + 1;

    for (0..options.last + 1) |_| {
        if (cursor == 0) return false;

        cursor -= 1;

        const token = tokens[cursor];
        if (token.kind == .newline) return false;
        if (!token.is_keyword(.other)) continue;
        if (std.mem.eql(u8, context.text(token), "do")) return true;
    }

    assert(cursor < options.last + 1);

    return false;
}

fn comma_report(context: *const Context, sink: *Sink, last: u32) void {
    assert(last < context.tokens.len);

    const held = context.tokens[last];

    assert(Token.is_significant(held.kind));
    assert(!held.is_punctuation(.comma));

    const at: Span = .{ .offset = held.end(), .length = 0 };
    const reported = span_reported(context, last);

    sink.fix_begin("Add the trailing comma", .safe, null);

    if (std.mem.startsWith(u8, context.text(held), "\\\\")) {
        const line = context.line_text(context.line_of(held.offset));
        const indent = line.len - std.mem.trimStart(u8, line, scan.ascii_whitespace).len;

        sink.fix_edit_formatted(at, "\n{[empty]s:[indent]},", .{ .empty = "", .indent = indent });
    } else {
        sink.fix_edit(at, ",");
    }

    sink.report_fixed(reported, message);
}

fn element_last_of(context: *const Context, bracket: BracketKind, site: *const Site) ?Element {
    assert(site.open < site.close);
    assert(site.close < context.tokens.len);
    assert(bracket != .none);

    if (holds_a_comprehension(context, .{ .close = site.close, .open = site.open })) return null;

    const tokens = context.tokens;
    var comma_seen = false;
    var cursor = site.open + 1;
    var first: ?u32 = null;
    var lambdas: Lambdas = .{};
    var last: ?u32 = null;
    var start = site.open + 1;

    for (0..site.close - site.open) |_| {
        if (cursor >= site.close) break;

        const token = tokens[cursor];
        if (token.is_punctuation(.semicolon)) return null;

        if (Token.is_significant(token.kind)) {
            if (first == null) first = cursor;

            if (lambdas.separates(context, token)) {
                comma_seen = true;
                start = cursor + 1;
            }

            last = cursor;
        }

        if (nested_last(context, site, cursor)) |partner| {
            cursor = partner;
            last = cursor;
        }

        cursor += 1;
    }

    assert(cursor >= site.close);

    const ended = last orelse return null;

    if (!comma_seen) {
        const begun = first orelse return null;

        if (!allows_single_element(context, &.{
            .bracket = bracket,
            .close = site.close,
            .first = begun,
            .last = ended,
            .open = site.open,
        })) return null;
    }

    assert(ended > site.open);
    assert(start <= site.close);

    return .{ .last = ended, .start = start };
}

fn allows_single_element(
    context: *const Context,
    options: *const struct { bracket: BracketKind, close: u32, first: u32, last: u32, open: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.open < options.first);
    assert(options.last < options.close);
    assert(options.bracket != .none);

    const opener = tokens[options.open];

    const hugs_open = context.line_of(opener.offset) ==
        context.line_of(tokens[options.first].offset);

    if (hugs_open) {
        const hugs_close = context.line_of(tokens[options.last].end()) ==
            context.line_of(tokens[options.close].offset);

        if (hugs_close) return false;
    }

    switch (options.bracket) {
        .comma_only => return false,
        .list, .rest_list => return true,
        .none => unreachable,
        .other => {},
    }

    if (opener.kind == .block_start) return allows_single_block_element(context, options.open);

    if (opener.is_punctuation(.paren_open)) {
        return allows_single_paren_element(context, options.open);
    }

    if (opener.is_punctuation(.bracket_open)) {
        return allows_single_bracket_element(context, .{
            .close = options.close,
            .open = options.open,
        });
    }

    return false;
}

fn allows_single_block_element(context: *const Context, open: u32) bool {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(tokens[open].kind == .block_start);
    assert(!is_javascript(context));

    switch (context.front.language) {
        .go => {
            const previous = significant_before(tokens, open) orelse return false;
            const text = context.text(tokens[previous]);
            if (std.mem.eql(u8, text, "struct")) return false;
            return !std.mem.eql(u8, text, "interface");
        },
        .odin, .zig => return true,
        .rust => {
            const previous = significant_before(tokens, open) orelse return false;
            const token_previous = tokens[previous];
            if (token_previous.kind == .identifier) return true;
            if (token_previous.is_punctuation(.greater)) return true;
            if (context.is_path_separator(token_previous)) return true;
            return scan.word_in(&data_structure_words, context.text(token_previous));
        },
        else => return false,
    }
}

fn allows_single_bracket_element(
    context: *const Context,
    options: struct { close: u32, open: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.open < options.close);
    assert(options.close < tokens.len);
    assert(!is_javascript(context));

    const previous = significant_before(tokens, options.open);

    switch (context.front.language) {
        .python => {
            if (std.mem.eql(u8, context.text(tokens[options.open]), "{")) {
                if (previous) |before| {
                    if (tokens[before].kind == .string) return false;
                }

                return true;
            }

            if (previous) |before| {
                if (python_precedes_subscript(context, .{
                    .before = before,
                    .open = options.open,
                })) return false;
            }

            return true;
        },
        .rust => {
            if (rust_stands_in_a_type(context, options.open)) return false;

            if (previous) |before| {
                if (tokens[before].ends_a_value()) return false;
                if (std.mem.eql(u8, context.text(tokens[before]), "#")) return false;
                if (tokens[before].is_punctuation(.bang)) return false;
            }

            return true;
        },
        else => return false,
    }
}

fn rust_stands_in_a_type(context: *const Context, open: u32) bool {
    assert(context.front.language == .rust);
    assert(open < context.tokens.len);

    const owner = owners.innermost_at(context, RustView, open) orelse return false;
    const parent = owner.parent() orelse return false;

    assert(parent.span().offset <= owner.span().offset);

    return parent.kind().category() == .type;
}

fn allows_single_paren_element(context: *const Context, open: u32) bool {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(tokens[open].is_punctuation(.paren_open));

    const previous = significant_before(tokens, open) orelse return false;

    if (context.front.language == .python) {
        return allows_single_python_paren_element(context, .{
            .open = open,
            .previous = previous,
        });
    }

    const held = tokens[previous];
    if (held.is_keyword(.function)) return true;
    if (held.kind == .identifier) return true;

    if (held.is_keyword(.assert)) {
        if (context.front.language == .zig) return held.exact_kind(ZigKind) == .identifier;
        return true;
    }

    if (held.end() != tokens[open].offset) return false;
    if (held.is_punctuation(.paren_close)) return true;
    if (held.is_punctuation(.bracket_close)) return true;
    if (!held.is_punctuation(.greater)) return false;
    if (context.front.language != .rust) return true;
    return rust_paths.angle_open(context, previous) != null;
}

fn allows_single_python_paren_element(
    context: *const Context,
    options: struct { open: u32, previous: u32 },
) bool {
    const tokens = context.tokens;

    assert(context.front.language == .python);
    assert(options.previous < options.open);
    assert(options.open < tokens.len);

    for (tokens[options.previous + 1 .. options.open]) |token| {
        if (token.kind == .newline) return false;
    }

    const held = tokens[options.previous];
    const exact = held.exact_kind(PythonKind) orelse return false;
    if (exact == .import_keyword) return true;

    if (exact == .identifier) {
        if (held.kind != .identifier) {
            if (!held.is_keyword(.assert)) return false;
        }

        return !scan.word_in(&python_match_words, context.text(held));
    }

    if (held.end() != tokens[options.open].offset) return false;
    return exact == .paren_close or exact == .bracket_close;
}

fn python_precedes_subscript(
    context: *const Context,
    options: struct { before: u32, open: u32 },
) bool {
    const tokens = context.tokens;

    assert(context.front.language == .python);
    assert(options.before < options.open);
    assert(options.open < tokens.len);

    for (tokens[options.before + 1 .. options.open]) |token| {
        if (token.kind == .newline) return false;
    }

    if (python_heads_a_list(context, options.before)) return false;
    return python_token_ends_subscriptable(tokens[options.before]);
}

fn python_heads_a_list(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .python);
    assert(index < tokens.len);

    const offset = tokens[index].offset;

    if (context.view_at(.match, offset)) |held| {
        if (held.python.kind() == .match) return true;
    }

    if (context.view_at(.branch, offset)) |held| {
        if (held.python.kind() == .match_case) return true;
    }

    const before = significant_before(tokens, index) orelse return false;
    const exact = tokens[before].exact_kind(PythonKind) orelse return false;
    if (exact == .class_keyword) return true;
    if (exact == .def_keyword) return true;

    const alias = context.view_at(.declaration, tokens[before].offset) orelse return false;
    return alias.python.kind() == .type_alias;
}

fn python_token_ends_subscriptable(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (token.is_keyword(.match)) return false;

    const exact = token.exact_kind(PythonKind) orelse return false;

    const ends = switch (exact) {
        .brace_close,
        .bracket_close,
        .f_string_end,
        .false_keyword,
        .identifier,
        .none_keyword,
        .number_binary,
        .number_complex,
        .number_float,
        .number_hexadecimal,
        .number_integer,
        .number_octal,
        .paren_close,
        .string_bytes,
        .string_format,
        .string_plain,
        .true_keyword,
        => true,
        else => false,
    };

    if (ends) assert(token.length > 0);

    return ends;
}

fn closes_a_block_or_hugged_literal(
    context: *const Context,
    site: *const Site,
    last: u32,
) bool {
    const tokens = context.tokens;

    assert(last < site.close);
    assert(site.close < tokens.len);

    if (tokens[last].kind != .block_end) return false;

    const open = context.pairs.open_of(last) orelse return true;

    assert(open < last);

    if (!is_javascript(context)) {
        if (!opens_a_data_structure(context, .{ .index = open, .place = site.inside })) return true;
    }

    const inner_open_line = context.line_of(tokens[open].offset);
    const inner_close_line = context.line_of(tokens[last].offset);
    const outer_close_line = context.line_of(tokens[site.close].offset);

    return inner_open_line < inner_close_line and inner_close_line == outer_close_line;
}

fn is_javascript(context: *const Context) bool {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.tokens.len <= std.math.maxInt(u32));

    return context.front.language == .javascript or context.front.language == .typescript;
}

fn js_list_kind_of(
    context: *const Context,
    pair: struct { close: u32, open: u32 },
) BracketKind {
    assert(pair.open < pair.close);
    assert(pair.close < context.tokens.len);

    if (!is_javascript(context)) return .other;

    const owner = js_bracket_owner(context, .{
        .close = pair.close,
        .open = pair.open,
    }) orelse return .none;

    const node = owner.tree.at(owner.node);
    if (node.token_start != pair.open) return .none;
    if (node.token_end != pair.close + 1) return .none;

    return switch (owner.kind()) {
        .arguments => if (owner.parent()) |parent|
            if (parent.kind() == .import_type) .none else .list
        else
            .list,
        .array, .object => if (js_is_assignment_target(owner)) .rest_list else .list,
        .array_pattern, .formal_parameters, .object_pattern => .rest_list,
        .enum_body,
        .export_clause,
        .named_imports,
        .tuple_type,
        => .list,
        .interface_body, .object_type => .comma_only,
        else => .none,
    };
}

fn js_is_assignment_target(owner: JavascriptView) bool {
    assert(owner.node < owner.tree.count());

    var current = owner;

    for (0..scylla.limits.bracket_depth_max) |_| {
        const above = current.parent() orelse return false;

        switch (above.kind()) {
            .parenthesized_expression => {
                current = above;

                continue;
            },
            .assignment_expression, .assignment_pattern, .for_in_statement => {
                const first = above.child_first() orelse return false;
                return first.node == current.node;
            },
            else => return false,
        }
    }

    return false;
}

fn js_bracket_owner(
    context: *const Context,
    pair: struct { close: u32, open: u32 },
) ?JavascriptView {
    assert(is_javascript(context));
    assert(pair.open < pair.close);

    if (context.front.node_count() == 0) return null;

    const root = context.front.root_as(JavascriptView);
    const nodes = root.tree.slice();
    if (nodes.len == 0) return null;
    if (nodes[0].token_start > pair.open) return null;

    var low: u32 = 0;
    var high: u32 = @intCast(nodes.len);

    for (0..search_steps_max) |_| {
        if (low + 1 >= high) break;

        const middle = low + (high - low) / 2;

        if (nodes[middle].token_start <= pair.open) {
            low = middle;
        } else {
            high = middle;
        }
    } else unreachable;

    assert(low < nodes.len);
    assert(nodes[low].token_start <= pair.open);

    var cursor: ?u32 = low;

    for (0..nodes.len) |_| {
        const held = cursor orelse return null;
        if (nodes[held].token_end > pair.close) return root.at(held);

        cursor = root.tree.parent_of(held);
    }

    return null;
}

fn wrapped_only_by_multiline_string(
    context: *const Context,
    options: struct { close: u32, open: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.open < options.close);
    assert(options.close < tokens.len);

    switch (context.front.language) {
        .javascript, .python, .typescript, .zig => {},
        else => return false,
    }

    var saw_multiline = false;
    var previous = options.open;
    var template_depth: u32 = 0;

    for (options.open + 1..options.close + 1) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];
        if (!Token.is_significant(token.kind)) continue;

        const token_previous = tokens[previous];
        const end_line_previous = context.line_of(token_previous.end());
        const token_line = context.line_of(token.offset);

        if (token_previous.kind == .string) {
            if (context.line_of(token_previous.offset) < end_line_previous) saw_multiline = true;
        }

        if (end_line_previous < token_line) {
            if (!line_break_in_multiline_string(context, .{
                .current = token,
                .previous = token_previous,
                .template_depth = template_depth,
            })) return false;

            saw_multiline = true;
        }

        template_depth = template_depth_step(context, token, template_depth);
        previous = index;
    }

    return saw_multiline;
}

fn line_break_in_multiline_string(
    context: *const Context,
    options: struct { current: Token, previous: Token, template_depth: u32 },
) bool {
    assert(options.previous.end() <= context.source.len);
    assert(options.current.end() <= context.source.len);

    if (options.template_depth > 0) return true;
    if (context.front.language != .zig) return false;
    if (is_zig_multiline_string(context, options.previous)) return true;
    return is_zig_multiline_string(context, options.current);
}

fn template_depth_step(context: *const Context, token: Token, depth: u32) u32 {
    assert(token.end() <= context.source.len);
    assert(depth <= context.tokens.len);

    if (!is_javascript(context)) return depth;

    const exact = token.exact_kind(JavascriptKind) orelse return depth;
    if (exact == .template_start) return depth + 1;
    if (exact == .template_end) return depth -| 1;
    return depth;
}

fn is_zig_multiline_string(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.front.language == .zig);

    return token.exact_kind(ZigKind) == .text_line;
}

fn holds_a_comprehension(context: *const Context, options: struct { close: u32, open: u32 }) bool {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    var cursor = options.open + 1;
    var iterates = false;

    for (0..options.close - options.open) |_| {
        if (cursor >= options.close) return false;

        const token = context.tokens[cursor];

        if (token.is_keyword(.loop)) iterates = true;

        if (iterates) {
            if (std.mem.eql(u8, context.text(token), membership_word)) return true;
        }

        if (token.opens_a_group_or_block()) {
            if (nested_close(context, .{
                .close = options.close,
                .open = cursor,
            })) |partner| cursor = partner;
        }

        cursor += 1;
    }

    return false;
}

fn is_javascript_spread(context: *const Context, token: Token) bool {
    assert(token.length > 0);
    assert(token.end() <= context.source.len);

    switch (context.front.language) {
        .javascript, .typescript => {},
        else => return false,
    }

    return std.mem.eql(u8, context.text(token), "...");
}

fn names_a_lifetime(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(Token.is_significant(context.tokens[index].kind));

    if (context.front.language != .rust) return false;
    if (index == 0) return false;

    const quote = context.tokens[index - 1];
    if (quote.exact_kind(RustKind) != .apostrophe) return false;
    return quote.end() == context.tokens[index].offset;
}

fn nested_close(context: *const Context, options: struct { close: u32, open: u32 }) ?u32 {
    assert(options.open < options.close);
    assert(context.tokens[options.open].opens_a_group_or_block());

    const partner = context.pairs.partner_of(options.open) orelse return null;
    if (partner <= options.open) return null;
    if (partner >= options.close) return null;
    return partner;
}

fn nested_last(context: *const Context, site: *const Site, index: u32) ?u32 {
    assert(site.open < index);
    assert(index < site.close);

    const token = context.tokens[index];

    if (token.opens_a_group_or_block()) {
        return nested_close(context, .{ .close = site.close, .open = index });
    }

    if (context.front.language == .rust) {
        if (rust_nested_last(context, site, index)) |last| return last;
    }

    if (token.is_punctuation(.less)) {
        if (generic_close_of(context, index)) |partner| {
            if (partner > index) {
                if (partner < site.close) return partner;
            }
        }
    }

    return nested_type_last(context, .{ .close = site.close, .open = index });
}

fn rust_nested_last(context: *const Context, site: *const Site, index: u32) ?u32 {
    assert(context.front.language == .rust);
    assert(index < site.close);

    if (std.mem.eql(u8, context.text(context.tokens[index]), closure_bar)) {
        return closure_bar_last(context, site, index);
    }

    if (rust_paths.angle_opens(context, index) == 0) return null;

    switch (site.inside) {
        .definition, .matcher, .unverified => return null,
        .source => if (!rust_lists_an_attribute(context, site.open)) return null,
        .spelled, .tokens => {},
    }

    return rust_paths.angle_close(context, .{ .open = index, .until = site.close });
}

fn rust_lists_an_attribute(context: *const Context, open: u32) bool {
    assert(context.front.language == .rust);
    assert(open < context.tokens.len);

    const owner = owners.innermost_at(context, RustView, open) orelse return false;

    assert(owner.node < context.front.node_count());

    return owner.kind() == .meta_list;
}

fn closure_bar_last(context: *const Context, site: *const Site, index: u32) ?u32 {
    assert(context.front.language == .rust);
    assert(index < site.close);

    const before = context.significant_before(index) orelse return null;
    if (before > site.open) {
        if (ends_a_rust_operand(context, before)) return null;
    }

    var cursor = index;

    for (index..site.close) |_| {
        cursor = context.significant_after(cursor) orelse return null;

        if (cursor >= site.close) return null;
        if (std.mem.eql(u8, context.text(context.tokens[cursor]), closure_bar)) return cursor;
        if (!context.tokens[cursor].opens_a_group_or_block()) continue;

        cursor = context.pairs.partner_of(cursor) orelse return null;
    }

    return null;
}

fn ends_a_rust_operand(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    return switch (token.kind) {
        .block_end, .identifier, .number, .string => true,
        .keyword => scan.word_in(&rust_value_keywords, text),
        .punctuation => token.closes_a_group() or std.mem.eql(u8, text, "?"),
        .block_start, .comment, .newline => false,
    };
}

fn nested_type_last(context: *const Context, options: struct { close: u32, open: u32 }) ?u32 {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const offset = context.tokens[options.open].offset;

    for (nested_categories) |category| {
        const nested = context.front.view_at(category, offset) orelse continue;
        const extent = nested.span();

        const end = context.lexer_index_from_hint(.{
            .hint = nested.token_end(),
            .offset = extent.end(),
        });

        if (end <= options.open + 1) continue;
        if (end > options.close) continue;

        const last = end - 1;

        assert(last > options.open);
        assert(context.tokens[last].end() <= extent.end());

        return last;
    }

    return null;
}

fn opens_a_data_structure(context: *const Context, brace: Brace) bool {
    assert(brace.index < context.tokens.len);
    assert(context.tokens[brace.index].kind == .block_start);

    const index = brace.index;
    const tokens = context.tokens;

    if (!owner_holds_a_list(context, index)) return false;
    if (opens_a_function_body(context, index)) return false;

    const previous = significant_before(tokens, index) orelse return false;
    if (opens_a_bare_literal(context, previous)) return true;
    if (tokens[previous].kind != .identifier) return false;
    if (opens_a_line_block(context, .{ .index = index, .previous = previous })) return false;

    const earlier = significant_before(tokens, previous) orelse return false;
    if (!precedes_a_literal(context, earlier)) return false;
    if (brace.place == .source) return true;
    if (scan.word_in(&data_structure_words, context.text(tokens[earlier]))) return true;
    if (closes_a_rust_header(context, index)) return false;
    return holds_rust_fields(context, index);
}

fn opens_a_bare_literal(context: *const Context, previous: u32) bool {
    assert(previous < context.tokens.len);
    assert(Token.is_significant(context.tokens[previous].kind));

    if (context.front.language == .rust) {
        const token = context.tokens[previous];
        if (context.is_path_separator(token)) return true;
        return std.mem.eql(u8, context.text(token), rust_use_word);
    }

    if (opens_a_literal(context, piece_last(context, previous))) return true;
    return closes_a_type_argument(context, previous);
}

fn precedes_a_literal(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(Token.is_significant(context.tokens[index].kind));

    if (opens_a_literal(context, piece_last(context, index))) return true;
    if (closes_an_array_type(context, index)) return true;
    if (opens_a_typed_literal(context, index)) return true;

    return switch (context.tokens[index].kind) {
        .keyword => |keyword| switch (keyword) {
            .constant, .declare, .mutable => true,
            else => false,
        },
        else => false,
    };
}

fn holds_rust_fields(context: *const Context, open: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(tokens[open].kind == .block_start);

    const close = context.pairs.partner_of(open) orelse return false;
    if (context.significant_after(open) == close) return true;

    var cursor = open;

    const name = for (0..field_prefix_count_max) |_| {
        const before = cursor;

        cursor = context.significant_after(cursor) orelse return false;

        if (cursor >= close) return false;

        const text = context.text(tokens[cursor]);
        if (scan.word_in(&field_prefixes, text)) return true;
        if (std.mem.eql(u8, text, metavariable_sigil)) continue;

        if (std.mem.eql(u8, text, attribute_sigil)) {
            const bracket = context.significant_after(cursor) orelse return false;
            if (!tokens[bracket].is_punctuation(.bracket_open)) return false;

            cursor = context.pairs.partner_of(bracket) orelse return false;

            continue;
        }

        if (!tokens[cursor].is_punctuation(.paren_open)) break cursor;
        if (!std.mem.eql(u8, context.text(tokens[before]), metavariable_sigil)) return false;
    } else return false;

    if (tokens[name].kind != .identifier) {
        if (tokens[name].kind != .number) return false;
    }

    const after = context.significant_after(name) orelse return false;
    if (after == close) return true;
    return scan.word_in(&field_separators, context.text(tokens[after]));
}

fn opens_a_function_body(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .block_start);

    const offset = context.tokens[index].offset;
    const block = context.front.view_at(.block, offset) orelse return false;
    const owner = block.parent() orelse return false;

    assert(owner.span().offset <= offset);

    return switch (owner.category()) {
        .function, .lambda => true,
        else => false,
    };
}

fn opens_a_line_block(context: *const Context, options: struct { index: u32, previous: u32 }) bool {
    const tokens = context.tokens;

    assert(options.previous < options.index);
    assert(tokens[options.index].kind == .block_start);

    if (context.grammar.statements_end_with_semicolon) return false;

    const named = context.line_of(tokens[options.previous].offset);
    const opened = context.line_of(tokens[options.index].offset);

    assert(named <= opened);

    return named < opened;
}

fn closes_a_rust_header(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(tokens[index].kind == .block_start);

    var bodies: u32 = 0;
    var cursor = index;

    for (0..header_lookbehind_max) |_| {
        const after = cursor;

        cursor = context.significant_before(cursor) orelse return false;

        const token = tokens[cursor];
        if (token.opens_a_group_or_block()) return false;

        if (token.closes_a_group_or_block()) {
            const open = context.pairs.open_of(cursor) orelse return false;

            if (token.kind == .block_end) {
                if (begins_a_rust_statement(context, after)) return false;
                if (closes_a_rust_body(context, .{ .after = after, .open = open })) bodies += 1;
            }

            cursor = open;

            continue;
        }

        if (scan.word_in(&header_barriers, context.text(token))) return false;
        if (scan.word_in(&header_openers, context.text(token))) return true;
        if (!opens_a_header(token)) continue;
        if (bodies == 0) return true;

        bodies -= 1;
    }

    return false;
}

fn begins_a_rust_statement(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    return switch (token.kind) {
        .block_start, .identifier, .number, .string => true,
        .keyword => !scan.word_in(&rust_infix_keywords, context.text(token)),
        .punctuation => token.opens_a_group(),
        .block_end, .comment, .newline => false,
    };
}

fn closes_a_rust_body(
    context: *const Context,
    options: struct { after: u32, open: u32 },
) bool {
    assert(context.front.language == .rust);
    assert(options.open < options.after);

    const follower = context.text(context.tokens[options.after]);
    if (scan.word_in(&pattern_followers, follower)) return false;

    const before = context.significant_before(options.open) orelse return false;

    return ends_a_rust_operand(context, before);
}

fn opens_a_header(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    return switch (token.kind) {
        .keyword => |keyword| switch (keyword) {
            .branch, .loop, .match => true,
            else => false,
        },
        else => false,
    };
}

fn closes_a_type_argument(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const tokens = context.tokens;
    if (!tokens[index].is_punctuation(.paren_close)) return false;

    const open = context.pairs.open_of(index) orelse return false;

    assert(open < index);

    const before = significant_before(tokens, open) orelse return false;
    if (scan.word_in(&data_structure_words, context.text(tokens[before]))) return true;
    if (context.front.language != .zig) return false;
    return tokens[before].kind == .identifier;
}

fn closes_an_array_type(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(Token.is_significant(tokens[index].kind));

    if (!tokens[index].is_punctuation(.bracket_close)) return false;

    var cursor = index;

    for (0..array_nest_max) |_| {
        if (!tokens[cursor].is_punctuation(.bracket_close)) break;

        const open = context.pairs.open_of(cursor) orelse return false;

        assert(open < cursor);

        cursor = significant_before(tokens, open) orelse return false;
    }

    if (opens_a_literal(context, piece_last(context, cursor))) return true;
    return opens_a_typed_literal(context, cursor);
}

fn opens_a_typed_literal(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(Token.is_significant(tokens[index].kind));

    if (context.front.language != .zig) return false;

    const exact = tokens[index].exact_kind(ZigKind) orelse return false;

    const opens = switch (exact) {
        .ampersand,
        .arrow,
        .break_keyword,
        .catch_keyword,
        .comptime_keyword,
        .else_keyword,
        .nosuspend_keyword,
        .orelse_keyword,
        .pipe,
        .plus_plus,
        .try_keyword,
        => true,
        else => false,
    };

    if (opens) return true;
    if (closes_a_condition(context, index)) return true;
    return closes_a_break_label(context, index);
}

fn closes_a_condition(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(context.front.language == .zig);

    if (!tokens[index].is_punctuation(.paren_close)) return false;

    const open = context.pairs.open_of(index) orelse return false;

    assert(open < index);

    const before = significant_before(tokens, open) orelse return false;
    return tokens[before].exact_kind(ZigKind) == .if_keyword;
}

fn closes_a_break_label(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(context.front.language == .zig);

    if (tokens[index].kind != .identifier) return false;

    const colon = significant_before(tokens, index) orelse return false;
    if (!tokens[colon].is_punctuation(.colon)) return false;

    const before = significant_before(tokens, colon) orelse return false;
    return tokens[before].exact_kind(ZigKind) == .break_keyword;
}

fn opens_a_literal(context: *const Context, token: Token) bool {
    assert(Token.is_significant(token.kind));
    assert(token.end() <= context.source.len);

    const opens = switch (token.kind) {
        .punctuation => |punctuation| switch (punctuation) {
            .assign, .assign_declare, .bracket_open, .colon, .comma, .dot, .paren_open => true,
            else => false,
        },
        .keyword => |keyword| switch (keyword) {
            .import, .@"return", .@"struct" => true,
            else => false,
        },
        else => false,
    };

    if (opens) return true;
    return scan.word_in(&data_structure_words, context.text(token));
}

fn piece_last(context: *const Context, index: u32) Token {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (std.meta.activeTag(token.kind) != .punctuation) return token;
    if (is_javascript_spread(context, token)) return token;

    var offset = token.offset;
    var piece = scan.punctuation_of(context.source, offset);
    if (piece.length >= token.length) return token;

    for (0..token.length) |_| {
        if (offset + piece.length >= token.end()) break;

        offset += piece.length;
        piece = scan.punctuation_of(context.source, offset);
    }

    assert(offset > token.offset);
    assert(offset < token.end());

    return .{
        .offset = offset,
        .length = token.end() - offset,
        .kind = .{ .punctuation = piece.punctuation },
    };
}

fn significant_before(tokens: []const Token, index: u32) ?u32 {
    assert(index < tokens.len);

    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        if (Token.is_significant(tokens[cursor].kind)) {
            assert(cursor < index);

            return cursor;
        }
    }

    assert(cursor == 0);

    return null;
}

fn span_reported(context: *const Context, last: u32) Span {
    assert(last < context.tokens.len);

    const start = if (names_a_lifetime(context, last))
        last - 1
    else
        support.literal_start_of(context, last);

    if (start == last) return piece_last(context, last).span();

    const first = context.tokens[start];
    const held = context.tokens[last];

    assert(first.offset < held.offset);

    return .{ .offset = first.offset, .length = held.end() - first.offset };
}

fn spreads(
    context: *const Context,
    options: *const struct { bracket: BracketKind, element: Element, open: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.element.start <= options.element.last);
    assert(options.element.last < tokens.len);

    const start = stream.significant_next(
        tokens,
        .{ .from = options.element.start, .until = options.element.last + 1 },
    ) orelse return false;

    const first = tokens[start];

    switch (context.front.language) {
        .rust => {
            const last = context.text(tokens[options.element.last]);
            if (std.mem.eql(u8, last, rust_variadic_word)) return true;
            if (tokens[options.open].kind != .block_start) return false;
            return std.mem.eql(u8, context.text(first), rust_rest_word);
        },
        .javascript, .typescript => {
            if (options.bracket != .rest_list) return false;
            return is_javascript_spread(context, first);
        },
        else => return false,
    }
}

test "a wrapped call without a trailing comma gains one" {
    const source = "fn f() {\n    call(\n        a,\n        b\n    );\n}\n";
    const expected = "fn f() {\n    call(\n        a,\n        b,\n    );\n}\n";

    try testing.expect_fixed(@This(), .rust, &.{ .expected = expected, .source = source }, .safe);
}

test "a zig multiline string takes its comma on a line of its own" {
    const source = "fn f() void {\n    call(\n        a,\n        \\\\text\n    );\n}\n";

    const expected = "fn f() void {\n    call(\n        a,\n        \\\\text\n" ++
        "        ,\n    );\n}\n";

    try testing.expect_fixed(@This(), .zig, &.{ .expected = expected, .source = source }, .safe);
}

test "a hugged or packed list reports without a fix" {
    const hugged = "fn f() void {\n    call(.{\n        .a = 1,\n    }, 0);\n}\n";
    const packed_list = "fn f() void {\n    call(\n        a, b,\n        c\n    );\n}\n";

    try testing.expect_fixed(@This(), .zig, &.{ .expected = hugged, .source = hugged }, .unsafe);

    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = packed_list, .source = packed_list },
        .unsafe,
    );

    try testing.expect_findings(@This(), .zig, hugged, &.{message});
    try testing.expect_findings(@This(), .zig, packed_list, &.{message});
}

test "two trailing commas land in one pass" {
    const gpa = std.testing.allocator;
    const source = "first = [\n    1,\n    2\n]\nsecond = [\n    3,\n    4\n]\n";
    const expected = "first = [\n    1,\n    2,\n]\nsecond = [\n    3,\n    4,\n]\n";
    const fixed = try testing.fixed_once(@This(), .python, source, .safe);
    defer gpa.free(fixed);

    try std.testing.expectEqualStrings(expected, fixed);
}

test "a template literal anchors at its opening backtick" {
    const source = "call(\n    a,\n    `x${b}y`\n);\n";

    try testing.expect_spans(@This(), .typescript, source, &.{.{ 17, 25 }});
}

test "a comprehension is no list" {
    const comprehension = "values = [\n    item.decode()\n    for _, key, item in pairs\n" ++
        "    if key == wanted\n]\n";

    const generator = "header = \", \".join(\n    f\"{key}={value}\"\n" ++
        "    for key, value in data.items()\n)\n";

    const listed = "values = [\n    first,\n    second\n]\n";

    try testing.expect_quiet(@This(), .python, comprehension);
    try testing.expect_quiet(@This(), .python, generator);
    try testing.expect_findings(@This(), .python, listed, &.{message});
}

test "a python f-string anchors at its prefix" {
    const source = "call(\n    a,\n    f\"x{b}y\"\n)\n";

    try testing.expect_spans(@This(), .python, source, &.{.{ 17, 25 }});
}

test "a postfix increment anchors at its last character" {
    const source = "call(\n    a,\n    b++\n);\n";

    try testing.expect_spans(@This(), .typescript, source, &.{.{ 19, 20 }});
}

test "a rust lifetime anchors at its quote" {
    const source = "fn f(\n    a: u8,\n    b: impl Fn() + 'static\n) {\n}\n";

    try testing.expect_spans(@This(), .rust, source, &.{.{ 36, 43 }});
}

test "a nullish assignment opens a data structure" {
    const source = "options ??= {\n    a: 1,\n    b: 2\n};\n";

    try testing.expect_spans(@This(), .typescript, source, &.{.{ 31, 32 }});
}

test "a spread object literal opens a data structure" {
    const source = "call(...{\n    a: 1,\n    b: 2\n});\n";
    const expected = "call(...{\n    a: 1,\n    b: 2,\n});\n";

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = expected, .source = source },
        .safe,
    );
}

test "a struct update or a spread after a comment takes no comma" {
    const sources = [_]struct { scylla.Language, []const u8 }{
        .{
            .rust,
            "fn f() -> S {\n    let s = S {\n        a: 1,\n        // The rest.\n" ++
                "        ..S::new()\n    };\n    s\n}\n",
        },
        .{
            .typescript,
            "function f(\n    a: number,\n    // The rest.\n" ++
                "    ...rest: number[]\n) {}\n",
        },
    };

    for (sources) |held| {
        try testing.expect_quiet(@This(), held[0], held[1]);
    }
}

test "a field after a comment still takes its comma" {
    const source = "fn f() -> S {\n    let s = S {\n        a: 1,\n        // The rest.\n" ++
        "        b: 2\n    };\n    s\n}\n";

    const expected = "fn f() -> S {\n    let s = S {\n        a: 1,\n        // The rest.\n" ++
        "        b: 2,\n    };\n    s\n}\n";

    try testing.expect_fixed(@This(), .rust, &.{ .expected = expected, .source = source }, .safe);
}

test "an odin half-open range does not open a data structure" {
    const source = "f :: proc() {\n\tfor i in 0..<n {\n\t\ta, b = c()\n\t}\n}\n";

    try testing.expect_quiet(@This(), .odin, source);
}

test "an odin do body ends the list where its statement ends" {
    const source = "f :: proc() {\n\tfor x in s.items {\n\t\tif x do return x, true\n\t}\n}\n";

    try testing.expect_quiet(@This(), .odin, source);
}

test "a macro repetition ending a list supplies its own separators" {
    const source = "macro_rules! array {\n    ($($x:expr),+) => {\n        [\n            " ++
        "$(\n                $x\n            ),+\n        ]\n    };\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a macro matcher is a pattern rather than a list" {
    const sources = [_][]const u8{
        "macro_rules! check {\n    (\n        $search:expr, $replace:expr,\n        " ++
            "$result:expr\n    ) => {\n        f($search, $replace, $result)\n    };\n}\n",
        "macro_rules! map {\n    (\n        $ty:ident <K, V>\n    ) => {};\n}\n",
        "macro_rules! group {\n    ($name:ident {\n        $field:ident,\n        " ++
            "$kind:ty\n    }) => {};\n}\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(@This(), .rust, source);
    }
}

test "a list a macro transcriber writes still takes its comma" {
    const source = "macro_rules! check {\n    ($a:expr) => {\n        f(\n            $a,\n" ++
        "            2\n        )\n    };\n}\n";

    const expected = "macro_rules! check {\n    ($a:expr) => {\n        f(\n            $a,\n" ++
        "            2,\n        )\n    };\n}\n";

    try testing.expect_fixed(@This(), .rust, &.{ .expected = expected, .source = source }, .safe);

    const sum = "fn f() {\n    call(\n        a,\n        b + c\n    );\n}\n";

    const match_arm = "fn f(v: V) {\n    match v {\n        V::Pair(\n            a,\n" ++
        "            b\n        ) => {}\n    }\n}\n";

    var findings = try testing.analyze(@This(), .rust, sum);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    var arms = try testing.analyze(@This(), .rust, match_arm);
    defer arms.deinit();

    try std.testing.expectEqual(@as(u32, 1), arms.count());
}

test "a braceless zig branch before an array literal opens no header for it" {
    const source = "test \"t\" {\n" ++
        "    if (builtin.zig_backend == .stage2_c) return error.Skip;\n\n" ++
        "    const bytes = [_]u8{\n        0x6a, 0x53,\n        0x2d\n    };\n    _ = bytes;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 6, 9 }});
}

test "an odin block, switch body, or branch body after a name is no list" {
    const source = "package p\n\nf :: proc(m: M, x: X) -> (int, X) {\n\ttotal: int\n\t{\n" ++
        "\t\ta, b := 1, 2\n\t}\n\tswitch m.mode {\n\tcase .A, .B:\n\t\tsize = 1\n\t}\n" ++
        "\tif x != .None {\n\t\treturn 1, .Bad\n\t}\n\to := pkg.Options{\n\t\ta = 1,\n" ++
        "\t\tb = 2\n\t}\n\treturn total, x\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 17, 7 }});
}

test "a comma inside a nested type sits below the list's top level" {
    const sources = [_][]const u8{
        "export interface Totals {\n    readonly by_name: Map<string, number>\n" ++
            "    readonly count: number\n}\n",
        "export function totals_of(names: readonly string[]): number {\n" ++
            "    const totals = new Map<string, number>()\n\n" ++
            "    return totals.size + names.length\n}\n",
        "export class Tally {\n    private readonly counts: Map<string, number> = new Map()\n" ++
            "    private total = 0\n}\n",
        "type Picker = {\n    pick<Left, Right>(left: Left, right: Right): Left\n" ++
            "    name: string\n}\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(@This(), .typescript, source);
    }
}

test "a function body after a return type is a body rather than a list" {
    const sources = [_][]const u8{
        "export function sum(): number {\n    let left = 1, right = 2\n\n    left += right\n\n" ++
            "    return left\n}\n",
        "export class Tally {\n    total(): number {\n        let left = 1, right = 2\n\n" ++
            "        return left + right\n    }\n}\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(@This(), .typescript, source);
    }
}

test "a typed list without its trailing comma still reports" {
    const object_type = "type Pair = {\n    left: Map<string, number>,\n    right: number\n}\n";

    const literal = "const named: Map<string, number> = new Map([\n    ['left', 1],\n" ++
        "    ['right', 2]\n])\n";

    try testing.expect_findings(@This(), .typescript, object_type, &.{message});
    try testing.expect_findings(@This(), .typescript, literal, &.{message});
}

test "a rust turbofish comma sits below the list's top level" {
    const single = "fn caller() {\n    let held = (\n        make::<Alpha, Beta>()\n    );\n}\n";

    const source = "fn caller() {\n    sum(\n        first,\n" ++
        "        make::<Alpha, Beta>()\n    );\n}\n";

    const expected = "fn caller() {\n    sum(\n        first,\n" ++
        "        make::<Alpha, Beta>(),\n    );\n}\n";

    try testing.expect_quiet(@This(), .rust, single);
    try testing.expect_fixed(@This(), .rust, &.{ .expected = expected, .source = source }, .safe);
}

test "a rust field with a generic type keeps its list one per line" {
    const source = "struct Totals {\n    by_name: HashMap<String, u32>,\n    count: u32\n}\n";
    const expected = "struct Totals {\n    by_name: HashMap<String, u32>,\n    count: u32,\n}\n";

    try testing.expect_fixed(@This(), .rust, &.{ .expected = expected, .source = source }, .safe);
}

test "a zig container whose keyword takes an argument is a list" {
    const tagged = "const E = enum(u8) {\n    a,\n    b\n};\n";
    const tagged_union = "const U = union(enum) {\n    a: u8,\n    b: u16\n};\n";
    const backed = "const P = packed struct(u8) {\n    low: u4,\n    high: u4\n};\n";

    const vector = "fn run() void {\n    const vector = @Vector(4, u8){\n        1,\n" ++
        "        2\n    };\n    use(vector);\n}\n";

    const point = "fn run() void {\n    const point = Point(f32){\n        .x = 1,\n" ++
        "        .y = 2\n    };\n    use(point);\n}\n";

    try testing.expect_findings(@This(), .zig, tagged, &.{message});
    try testing.expect_findings(@This(), .zig, tagged_union, &.{message});
    try testing.expect_findings(@This(), .zig, backed, &.{message});
    try testing.expect_findings(@This(), .zig, vector, &.{message});
    try testing.expect_findings(@This(), .zig, point, &.{message});

    const expected = "const E = enum(u8) {\n    a,\n    b,\n};\n";

    try testing.expect_fixed(@This(), .zig, &.{ .expected = expected, .source = tagged }, .safe);
}

test "a zig body after a call stays a body" {
    const returned = "fn make() Point(f32) {\n    const a = 1;\n    const b = 2;\n" ++
        "    return .{ .x = a, .y = b };\n}\n";

    const looped = "fn run() void {\n    var i: u32 = 0;\n    while (i < 2) : (i += 1) {\n" ++
        "        use(i, 2);\n    }\n    if (check(i, 2)) {\n        use(i, 2);\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, returned);
    try testing.expect_quiet(@This(), .zig, looped);
}

test "a python lambda's parameter commas are no list" {
    const wrapped = "other = (\n    lambda first,\n    second: first\n)\n";
    const keyed = "key = mapping[\n    lambda a,\n    b: a\n]\n";
    const lone = "handler = (\n    lambda first, second: first\n)\n";

    try testing.expect_quiet(@This(), .python, wrapped);
    try testing.expect_quiet(@This(), .python, keyed);
    try testing.expect_quiet(@This(), .python, lone);
}

test "a python list of lambdas is a list" {
    const source = "handlers = [\n    lambda first, second: first,\n    lambda third: third\n]\n";

    const expected = "handlers = [\n    lambda first, second: first,\n" ++
        "    lambda third: third,\n]\n";

    const paired = "pair = (\n    lambda first: first,\n    2\n)\n";
    const fixed = "pair = (\n    lambda first: first,\n    2,\n)\n";

    try testing.expect_fixed(@This(), .python, &.{ .expected = expected, .source = source }, .safe);
    try testing.expect_fixed(@This(), .python, &.{ .expected = fixed, .source = paired }, .safe);
}

test "a call wrapped only by a multiline string is quiet" {
    const zig_after = "fn f() void {\n    work(1,\n        \\\\text\n    );\n}\n";
    const zig_before = "fn f() void {\n    work(\n        \\\\text\n        , 1);\n}\n";
    const zig_lone = "fn f() void {\n    work(\n        \\\\text\n    );\n}\n";
    const python_after = "work(1, \"\"\"a\nb\"\"\")\n";
    const python_before = "work(\"\"\"a\nb\"\"\", 1)\n";
    const python_wrapped = "work(\n    1,\n    \"\"\"a\nb\"\"\"\n)\n";

    try testing.expect_quiet(@This(), .zig, zig_after);
    try testing.expect_quiet(@This(), .zig, zig_before);
    try testing.expect_quiet(@This(), .zig, zig_lone);
    try testing.expect_quiet(@This(), .python, python_after);
    try testing.expect_quiet(@This(), .python, python_before);
    try testing.expect_findings(@This(), .python, python_wrapped, &.{message});
}

test "a zig typed literal reports in expression positions" {
    const sources = [_][]const u8{
        "const a = &[_]u32{\n    1,\n    2\n};\n",
        "fn f(a: ?Point) Point {\n    return a orelse Point{\n        .x = 1,\n" ++
            "        .y = 2\n    };\n}\n",
        "fn f(t: Tag) Point {\n    return switch (t) {\n        .tag => Point{\n" ++
            "            .x = 1,\n            .y = 2\n        },\n    };\n}\n",
        "fn f(flag: bool) Point {\n    return if (flag) Point{\n        .x = 1,\n" ++
            "        .y = 2\n    } else Point{\n        .x = 3,\n        .y = 4,\n    };\n}\n",
        "fn f(flag: bool) Point {\n    return if (flag) .{\n        .x = 1,\n" ++
            "        .y = 2,\n    } else Point{\n        .x = 3,\n        .y = 4\n    };\n}\n",
        "const c = a ++ [_]u32{\n    1,\n    2\n};\n",
        "fn f(flag: bool) [2]u32 {\n    return if (flag) [_]u32{\n        1,\n" ++
            "        2\n    } else .{ 3, 4 };\n}\n",
        "const table = comptime [_]u8{\n    1,\n    2\n};\n",
        "fn f() [2]u8 {\n    return comptime [_]u8{\n        1,\n        2\n    };\n}\n",
        "fn f() void {\n    inline for (comptime [_]u32{\n        1,\n        2\n" ++
            "    }) |x| {\n        use(x);\n    }\n}\n",
        "fn f() void {\n    lib.work(\n        1,\n        comptime [_]u8{ 2, 3 }\n    );\n}\n",
    };

    for (sources) |source| {
        try testing.expect_findings(@This(), .zig, source, &.{message});
    }
}

test "a list ending in a struct literal reports while a hugged one stays quiet" {
    const array_of_structs = "const items = [_]Point{\n    .{ .x = 1 },\n    .{ .x = 2 }\n};\n";
    const call_argument = "fn f() void {\n    work(\n        1,\n        .{ .x = 2 }\n    );\n}\n";

    const wrapped_argument = "fn f() void {\n    work(\n        1,\n        .{\n" ++
        "            .x = 2,\n        }\n    );\n}\n";

    const hugged = "fn f() void {\n    work(1, .{\n        .x = 2,\n    });\n}\n";

    try testing.expect_findings(@This(), .zig, array_of_structs, &.{message});
    try testing.expect_findings(@This(), .zig, call_argument, &.{message});
    try testing.expect_findings(@This(), .zig, wrapped_argument, &.{message});
    try testing.expect_quiet(@This(), .zig, hugged);
}

test "a single-element wrapped list reports while a grouping or hugged form stays quiet" {
    const zig_call = "fn f() void {\n    work(\n        a\n    );\n}\n";
    const zig_call_fixed = "fn f() void {\n    work(\n        a,\n    );\n}\n";
    const py_call = "work(\n    a\n)\n";
    const py_signature = "def f(\n    a\n):\n    return a\n";
    const py_list = "rows = [\n    a\n]\n";
    const py_dictionary = "d = {\n    \"k\": v\n}\n";
    const py_import = "from m import (\n    a\n)\n";
    const py_group = "x = (\n    a\n)\n";
    const py_subscript = "x = rows[\n    a\n]\n";
    const py_hugged = "work({\n    \"k\": v,\n})\n";
    const py_match = "match (\n    x\n):\n    case (\n        y\n    ):\n        pass\n";
    const rust_block = "fn f() -> u32 {\n    let x = {\n        1\n    };\n    x\n}\n";

    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = zig_call_fixed, .source = zig_call },
        .safe,
    );

    try testing.expect_findings(@This(), .python, py_call, &.{message});
    try testing.expect_findings(@This(), .python, py_signature, &.{message});
    try testing.expect_findings(@This(), .python, py_list, &.{message});
    try testing.expect_findings(@This(), .python, py_dictionary, &.{message});
    try testing.expect_findings(@This(), .python, py_import, &.{message});
    try testing.expect_quiet(@This(), .python, py_group);
    try testing.expect_quiet(@This(), .python, py_subscript);
    try testing.expect_quiet(@This(), .python, py_hugged);
    try testing.expect_quiet(@This(), .python, py_match);
    try testing.expect_quiet(@This(), .rust, rust_block);
}

test "a wrapped list walks past its entire span without a fixed token cap" {
    const allocator = std.testing.allocator;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);

    try buffer.appendSlice(allocator, "const table = [_]u8{\n");

    for (0..300) |_| {
        try buffer.appendSlice(allocator, "    1,\n");
    }

    try buffer.appendSlice(allocator, "    1\n};\n");

    try testing.expect_findings(@This(), .zig, buffer.items, &.{message});
}

test "a python group after from or a name line stays quiet" {
    const sources = [_][]const u8{
        "raise ValueError from (\n    cause\n)\n",
        "def generate(rows):\n    yield from (\n        rows\n    )\n",
        "from shop.models import Order\n\n(\n    Order.objects.all()\n" ++
            "    .update(total=0)\n)\n",
        "first = second\n(\n    left + right\n)\n",
        "first = second  # note\n# next\n(\n    left + right\n)\n",
        "def check(value):\n    return (\n        value\n    )\n",
        "def check(flag):\n    if (\n        flag\n    ):\n        pass\n",
        "def check(flag):\n    assert (\n        flag\n    )\n",
        "def check(value, items):\n    return value in (\n        items\n    )\n",
        "def check():\n    value = None\n    (\n        left + right\n    )\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a python wrapped call or import list still reports" {
    const cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "foo(\n    bar,\n)\n",
            .source = "foo(\n    bar\n)\n",
        },
        .{
            .expected = "from mod import (\n    Order,\n)\n",
            .source = "from mod import (\n    Order\n)\n",
        },
        .{
            .expected = "foo \\\n(\n    bar,\n)\n",
            .source = "foo \\\n(\n    bar\n)\n",
        },
        .{
            .expected = "result = (\n    foo\n    (\n        bar,\n    )\n)\n",
            .source = "result = (\n    foo\n    (\n        bar\n    )\n)\n",
        },
        .{
            .expected = "from shop.models import Order\n\n(\n    Order.objects.all()\n" ++
                "    .update(\n        total=0,\n    )\n)\n",
            .source = "from shop.models import Order\n\n(\n    Order.objects.all()\n" ++
                "    .update(\n        total=0\n    )\n)\n",
        },
        .{
            .expected = "raise ValueError from (\n    make_cause(\n" ++
                "        reason,\n    )\n)\n",
            .source = "raise ValueError from (\n    make_cause(\n" ++
                "        reason\n    )\n)\n",
        },
    };

    for (cases) |case| {
        try testing.expect_fixed(
            @This(),
            .python,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
    }
}

test "a zig asm expression takes no trailing comma on its parentheses" {
    const clobbers_hugged = "fn f(addr: usize) void {\n    asm volatile (\"nop\"\n        :\n" ++
        "        : [addr] \"r\" (addr),\n        : .{ .r0 = true });\n}\n";

    const clobbers_wrapped = "fn f(addr: usize) void {\n    asm volatile (\n        \"nop\"\n" ++
        "        :\n        : [addr] \"r\" (addr),\n        : .{ .r0 = true }\n    );\n}\n";

    const non_volatile = "fn f(addr: usize) usize {\n    return asm (\"nop\"\n" ++
        "        : [ret] \"=r\" (-> usize),\n        : [addr] \"r\" (addr),\n" ++
        "        : .{ .r0 = true }\n    );\n}\n";

    const nested_clobber_struct = "fn f(addr: usize) void {\n    asm volatile (\"nop\"\n" ++
        "        :\n        : [addr] \"r\" (addr),\n        : .{\n            .r0 = true,\n" ++
        "            .r1 = true\n        });\n}\n";

    const nested_clobber_fixed = "fn f(addr: usize) void {\n    asm volatile (\"nop\"\n" ++
        "        :\n        : [addr] \"r\" (addr),\n        : .{\n            .r0 = true,\n" ++
        "            .r1 = true,\n        });\n}\n";

    const nested_call = "fn f(a: usize, b: usize) void {\n    asm volatile (\"nop\"\n" ++
        "        :\n        : [addr] \"r\" (compute(\n            a,\n            b\n" ++
        "        )),\n        : .{ .r0 = true });\n}\n";

    try testing.expect_quiet(@This(), .zig, clobbers_hugged);
    try testing.expect_quiet(@This(), .zig, clobbers_wrapped);
    try testing.expect_quiet(@This(), .zig, non_volatile);

    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = nested_clobber_fixed, .source = nested_clobber_struct },
        .safe,
    );

    try testing.expect_findings(@This(), .zig, nested_call, &.{message});
}

test "a zig call with two multiline string arguments stays quiet" {
    const two_strings = "fn f() void {\n    check(\n        \\\\alpha\n        ,\n" ++
        "        \\\\beta\n    );\n}\n";

    const wrapped_with_plain = "fn f() void {\n    check(\n        1,\n" ++
        "        \\\\alpha\n        ,\n        \\\\beta\n    );\n}\n";

    try testing.expect_quiet(@This(), .zig, two_strings);
    try testing.expect_findings(@This(), .zig, wrapped_with_plain, &.{message});
}

test "wrapped single-argument assert and expect calls report in zig and python" {
    const zig_sources = [_][]const u8{
        "fn f(a: bool, b: bool) void {\n    assert(\n        a or b\n    );\n}\n",
        "fn f(a: bool, b: bool) void {\n    std.debug." ++
            "assert(\n        a or b\n    );\n}\n",
        "fn f(a: bool) !void {\n    try std.testing.expect(\n        a\n    );\n}\n",
    };

    for (zig_sources) |source| {
        try testing.expect_findings(@This(), .zig, source, &.{message});
    }

    const python_calls = [_][]const u8{
        "def check(self, value):\n    self.assertTrue(\n        value\n    )\n",
        "def check(self, value):\n    self.assertIsNone(\n        value\n    )\n",
        "def check(self):\n    self.fail(\n        \"bad\"\n    )\n",
        "def check(value):\n    assert_(\n        value\n    )\n",
        "def check(value):\n    assert_equal(\n        value\n    )\n",
    };

    for (python_calls) |source| {
        try testing.expect_findings(@This(), .python, source, &.{message});
    }

    const assert_group = "def check(flag):\n    assert (\n        flag\n    )\n";

    try testing.expect_quiet(@This(), .python, assert_group);
}

test "python ellipsis is an ordinary element rather than a spread" {
    const cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "t: Tuple[\n    int,\n    ...,\n] = ()\n",
            .source = "t: Tuple[\n    int,\n    ...\n] = ()\n",
        },
        .{
            .expected = "f(\n    a,\n    ...,\n)\n",
            .source = "f(\n    a,\n    ...\n)\n",
        },
        .{
            .expected = "values = [\n    a,\n    ...,\n]\n",
            .source = "values = [\n    a,\n    ...\n]\n",
        },
    };

    for (cases) |case| {
        try testing.expect_fixed(
            @This(),
            .python,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
    }

    try testing.expect_findings(@This(), .python, "t: Tuple[\n    int, ...\n] = ()\n", &.{message});
}

test "TIGER-565 a python type parameter list or pattern of one element is a list" {
    const reported = [_][]const u8{
        "def generic[\n    T\n](value: T) -> T:\n    return value\n",
        "class Box[\n    T\n]:\n    pass\n",
        "type Alias[\n    T\n] = list[T]\n",
        "match [\n    x\n]:\n    case _:\n        pass\n",
        "match x:\n    case [\n        1\n    ]:\n        pass\n",
    };

    const quiet = [_][]const u8{
        "match[\n    x\n] = 1\n",
        "case[\n    x\n]: int = 1\n",
        "type[\n    x\n] = 1\n",
        "match rows[\n    x\n]:\n    case _:\n        pass\n",
        "class Box(Base[\n    T\n]):\n    pass\n",
        "def run() -> list[\n    int\n]:\n    pass\n",
    };

    for (reported) |source| {
        try testing.expect_findings(@This(), .python, source, &.{message});
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a python single-element list after a keyword operator still reports" {
    const sources = [_][]const u8{
        "if a in [\n    1\n]:\n    pass\n",
        "if a not in [\n    1\n]:\n    pass\n",
        "for item in [\n    1\n]:\n    pass\n",
        "y = a is [\n    1\n]\n",
        "def gen():\n    yield [\n        1\n    ]\n",
        "async def run():\n    z = await [\n        1\n    ]\n    return z\n",
        "del [\n    a\n]\n",
    };

    for (sources) |source| {
        try testing.expect_findings(@This(), .python, source, &.{message});
    }

    const subscripts = [_][]const u8{
        "x = rows[\n    a\n]\n",
        "x = call()[\n    a\n]\n",
        "x = \"abc\"[\n    0\n]\n",
    };

    for (subscripts) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "javascript non-list brackets stay quiet" {
    const js_sources = [_][]const u8{
        "function f(a) {\n    return (\n        openBlock(),\n        createBlock(a)\n    );\n}\n",
        "function f(a, b) {\n    if (\n        a(),\n        b\n    ) {}\n}\n",
        "function f(a, b) {\n    while (\n        a(),\n        b\n    ) {}\n}\n",
        "void (\n    a(),\n    b\n);\n",
        "const f = () => (\n    a(),\n    b\n);\n",
        "switch (x) {\n    case 1: {\n        a(),\n        b()\n    }\n}\n",
        "outer: {\n    a,\n    b\n}\n",
        "const a = fn?.[\n    key\n];\n",
        "const c = arr[\n    a(),\n    b\n];\n",
        "function View() {\n    return <Tag title={\n        value\n    } code={\n" ++
            "        [first, second]\n    } />;\n}\n",
    };

    for (js_sources) |source| {
        try testing.expect_quiet(@This(), .javascript, source);
    }

    const ts_sources = [_][]const u8{
        "const rootEl = <HTMLElement>(\n    expression\n);\n",
        "const x = list as (\n    | Type<PipeTransform>\n    | PipeTransform\n)[];\n",
        "const b = arr![\n    index\n];\n",
        "import B1 = require(\n    \"b\"\n);\n",
        "type T = import(\n    \"b\"\n).Foo;\n",
    };

    for (ts_sources) |source| {
        try testing.expect_quiet(@This(), .typescript, source);
    }
}

test "javascript lists wrapped only by a template literal stay quiet" {
    const quiet = [_][]const u8{
        "server.setContent('/', `\n    <button>Submit</button>\n`, 'text/html');\n",
        "const obj = { a: 1, b: `\n    text\n` };\n",
        "const arr = [1, `\n    text\n`];\n",
        "call(1, `head\n${a}\ntail`, 2);\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .typescript, source);
    }

    const wrapped = "call(\n    '/',\n    `\n    text\n`,\n    'text/html'\n);\n";

    try testing.expect_findings(@This(), .typescript, wrapped, &.{message});
}

test "javascript single-element signatures and calls report" {
    const cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "const f = (\n    a,\n) => a;\n",
            .source = "const f = (\n    a\n) => a;\n",
        },
        .{
            .expected = "const g = async (\n    a,\n) => a;\n",
            .source = "const g = async (\n    a\n) => a;\n",
        },
        .{
            .expected = "type F = (\n    a: number,\n) => void;\n",
            .source = "type F = (\n    a: number\n) => void;\n",
        },
        .{
            .expected = "type C = new (\n    a: T,\n) => R;\n",
            .source = "type C = new (\n    a: T\n) => R;\n",
        },
        .{
            .expected = "interface I {\n    (\n        a: T,\n    ): void;\n}\n",
            .source = "interface I {\n    (\n        a: T\n    ): void;\n}\n",
        },
        .{
            .expected = "interface I {\n    m?(\n        a: T,\n    ): void;\n}\n",
            .source = "interface I {\n    m?(\n        a: T\n    ): void;\n}\n",
        },
        .{
            .expected = "async function f() {\n    await import(\n        url,\n    );\n}\n",
            .source = "async function f() {\n    await import(\n        url\n    );\n}\n",
        },
        .{
            .expected = "class C extends B {\n    constructor() {\n        super(\n" ++
                "            item,\n        );\n    }\n}\n",
            .source = "class C extends B {\n    constructor() {\n        super(\n" ++
                "            item\n        );\n    }\n}\n",
        },
        .{
            .expected = "fn?.(\n    arg,\n);\n",
            .source = "fn?.(\n    arg\n);\n",
        },
    };

    for (cases) |case| {
        try testing.expect_fixed(
            @This(),
            .typescript,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
    }
}

test "javascript single-element arrays and patterns report" {
    const cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "export default [\n    item,\n];\n",
            .source = "export default [\n    item\n];\n",
        },
        .{
            .expected = "const x = flag ? [\n    a,\n] : b;\n",
            .source = "const x = flag ? [\n    a\n] : b;\n",
        },
        .{
            .expected = "for (const x of [\n    a,\n]) {}\n",
            .source = "for (const x of [\n    a\n]) {}\n",
        },
        .{
            .expected = "const [\n    a,\n]: number[] = xs;\n",
            .source = "const [\n    a\n]: number[] = xs;\n",
        },
    };

    for (cases) |case| {
        try testing.expect_fixed(
            @This(),
            .typescript,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
    }
}

test "javascript data structure braces report in every position" {
    const ts_cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "const x = flag ? {\n    k: 1,\n} : b;\n",
            .source = "const x = flag ? {\n    k: 1\n} : b;\n",
        },
        .{
            .expected = "const {\n    a,\n} = obj;\n",
            .source = "const {\n    a\n} = obj;\n",
        },
        .{
            .expected = "const x = <T>{\n    a: 1,\n};\n",
            .source = "const x = <T>{\n    a: 1\n};\n",
        },
        .{
            .expected = "export default {\n    a: 1,\n};\n",
            .source = "export default {\n    a: 1\n};\n",
        },
        .{
            .expected = "const x = a ?? {\n    k: 1,\n};\n",
            .source = "const x = a ?? {\n    k: 1\n};\n",
        },
        .{
            .expected = "const x = a && {\n    k: 1,\n};\n",
            .source = "const x = a && {\n    k: 1\n};\n",
        },
        .{
            .expected = "import type {\n    Foo,\n} from \"./m\";\n",
            .source = "import type {\n    Foo\n} from \"./m\";\n",
        },
        .{
            .expected = "export type {\n    Foo,\n} from \"./m\";\n",
            .source = "export type {\n    Foo\n} from \"./m\";\n",
        },
        .{
            .expected = "import x from \"./m\" with {\n    type: \"json\",\n};\n",
            .source = "import x from \"./m\" with {\n    type: \"json\"\n};\n",
        },
        .{
            .expected = "type T = A & {\n    a: number,\n    b: string,\n};\n",
            .source = "type T = A & {\n    a: number,\n    b: string\n};\n",
        },
    };

    for (ts_cases) |case| {
        try testing.expect_fixed(
            @This(),
            .typescript,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
    }

    const jsx_style =
        "function View() {\n    return <Tag style={{\n" ++
        "        color: \"red\"\n    }} />;\n}\n";

    const jsx_style_fixed =
        "function View() {\n    return <Tag style={{\n" ++
        "        color: \"red\",\n    }} />;\n}\n";

    try testing.expect_fixed(
        @This(),
        .javascript,
        &.{ .expected = jsx_style_fixed, .source = jsx_style },
        .safe,
    );
}

test "javascript block-ending last elements report unless hugged" {
    const cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "g(\n    1,\n    b || {\n        x: 1,\n    },\n);\n",
            .source = "g(\n    1,\n    b || {\n        x: 1,\n    }\n);\n",
        },
        .{
            .expected = "function f(\n    a: number,\n" ++
                "    b: A & {\n        x: number;\n    },\n) {}\n",
            .source = "function f(\n    a: number,\n" ++
                "    b: A & {\n        x: number;\n    }\n) {}\n",
        },
        .{
            .expected = "const obj = {\n    a: 1,\n" ++
                "    method() {\n        return 2;\n    },\n};\n",
            .source = "const obj = {\n    a: 1,\n" ++
                "    method() {\n        return 2;\n    }\n};\n",
        },
        .{
            .expected = "work(\n    1,\n    () => {\n        return 2;\n    },\n);\n",
            .source = "work(\n    1,\n    () => {\n        return 2;\n    }\n);\n",
        },
        .{
            .expected = "const xs = [\n    1,\n    new class extends Base<T>() {\n" ++
                "        x = 1;\n    },\n];\n",
            .source = "const xs = [\n    1,\n    new class extends Base<T>() {\n" ++
                "        x = 1;\n    }\n];\n",
        },
    };

    for (cases) |case| {
        try testing.expect_fixed(
            @This(),
            .typescript,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
    }

    try testing.expect_quiet(@This(), .typescript, "work(1, () => {\n    return 2;\n});\n");
}

test "a data structure past sixteen comment lines still reports" {
    const allocator = std.testing.allocator;
    var js_buffer: std.ArrayList(u8) = .empty;
    defer js_buffer.deinit(allocator);

    try js_buffer.appendSlice(allocator, "const items = [\n    1,\n");

    for (0..20) |_| {
        try js_buffer.appendSlice(allocator, "    // note\n");
    }

    try js_buffer.appendSlice(allocator, "    {\n        b: 1,\n        c: 2\n    }\n];\n");

    try testing.expect_findings(@This(), .javascript, js_buffer.items, &.{ message, message });

    var zig_buffer: std.ArrayList(u8) = .empty;
    defer zig_buffer.deinit(allocator);

    try zig_buffer.appendSlice(allocator, "const items = [_]Point{\n    .{ .x = 1 },\n");

    for (0..20) |_| {
        try zig_buffer.appendSlice(allocator, "    // note\n");
    }

    try zig_buffer.appendSlice(allocator, "    .{\n        .x = 2,\n        .y = 3\n    }\n};\n");

    try testing.expect_findings(@This(), .zig, zig_buffer.items, &.{ message, message });
}

test "wrapped generic parameter and argument lists report and fix in rust and typescript" {
    const rust_cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "fn foo<\n    T: Clone,\n    U: Debug,\n>(a: T, b: U) {}\n",
            .source = "fn foo<\n    T: Clone,\n    U: Debug\n>(a: T, b: U) {}\n",
        },
        .{
            .expected = "struct Pair<\n    'a,\n    'b,\n>(&'a u8, &'b u8);\n",
            .source = "struct Pair<\n    'a,\n    'b\n>(&'a u8, &'b u8);\n",
        },
        .{
            .expected = "type Map = HashMap<\n    String,\n    Vec<u32>,\n>;\n",
            .source = "type Map = HashMap<\n    String,\n    Vec<u32>\n>;\n",
        },
        .{
            .expected = "fn f() {\n    let x = items.collect::<\n        Vec<u8>,\n    >();\n}\n",
            .source = "fn f() {\n    let x = items.collect::<\n        Vec<u8>\n    >();\n}\n",
        },
        .{
            .expected = "fn f() {\n    call::<\n        Alpha,\n        Beta,\n    >();\n}\n",
            .source = "fn f() {\n    call::<\n        Alpha,\n        Beta\n    >();\n}\n",
        },
        .{
            .expected = "type FnPtr = for<\n    'a,\n    'b,\n> fn(&'a u8, &'b u8);\n",
            .source = "type FnPtr = for<\n    'a,\n    'b\n> fn(&'a u8, &'b u8);\n",
        },
        .{
            .expected = "fn f<'a, T>() -> impl Trait + use<\n" ++
                "    'a,\n    T,\n> {\n    todo!()\n}\n",
            .source = "fn f<'a, T>() -> impl Trait + use<\n" ++
                "    'a,\n    T\n> {\n    todo!()\n}\n",
        },
    };

    for (rust_cases) |case| {
        try testing.expect_fixed(
            @This(),
            .rust,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
        try testing.expect_quiet(@This(), .rust, case.expected);
    }

    const rust_quiet = [_][]const u8{
        "fn f(a: u32, b: u32, c: u32, d: u32) bool {\n    a <\n        b && c >\n        d\n}\n",
        "type X = <T as Trait>::Item;\n",
        "type Nested = Vec<Option<\n    String,\n>>;\n",
    };

    for (rust_quiet) |source| try testing.expect_quiet(@This(), .rust, source);

    const ts_cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "function foo<\n    T,\n    U,\n>(a: T, b: U) {}\n",
            .source = "function foo<\n    T,\n    U\n>(a: T, b: U) {}\n",
        },
        .{
            .expected = "const id = <\n    T,\n    U,\n>(a: T, b: U) => a;\n",
            .source = "const id = <\n    T,\n    U\n>(a: T, b: U) => a;\n",
        },
        .{
            .expected = "interface Box<\n    T,\n    U,\n> {\n    left: T;\n}\n",
            .source = "interface Box<\n    T,\n    U\n> {\n    left: T;\n}\n",
        },
    };

    for (ts_cases) |case| {
        try testing.expect_fixed(
            @This(),
            .typescript,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
        try testing.expect_quiet(@This(), .typescript, case.expected);
    }

    const ts_quiet = [_][]const u8{
        "const flag = a <\n    b && c >\n    d;\n",
        "type Nested = Promise<Map<\n    string,\n    number,\n>>;\n",
        "foo<\n    string,\n    number\n>(\"a\", 1);\n",
        "const m = new Map<\n    string,\n    number\n>();\n",
        "type RecordMap = Map<\n    string,\n    Record<string, number>\n>;\n",
    };

    for (ts_quiet) |source| try testing.expect_quiet(@This(), .typescript, source);
}

test "javascript spreads and zig variadics report while rest elements stay quiet" {
    const js_cases = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "const arr = [\n    1,\n    ...others,\n];\n",
            .source = "const arr = [\n    1,\n    ...others\n];\n",
        },
        .{
            .expected = "const obj = {\n    a: 1,\n    ...remaining,\n};\n",
            .source = "const obj = {\n    a: 1,\n    ...remaining\n};\n",
        },
        .{
            .expected = "f(\n    1,\n    ...others,\n);\n",
            .source = "f(\n    1,\n    ...others\n);\n",
        },
    };

    for (js_cases) |case| {
        try testing.expect_fixed(
            @This(),
            .javascript,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
        try testing.expect_quiet(@This(), .javascript, case.expected);
        try testing.expect_fixed(
            @This(),
            .typescript,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
        try testing.expect_quiet(@This(), .typescript, case.expected);
    }

    const js_rest_quiet = [_][]const u8{
        "function f(\n    a,\n    ...rest\n) {}\n",
        "const [\n    first,\n    ...others\n] = arr;\n",
        "const {\n    x,\n    ...remaining\n} = obj;\n",
        "[\n    first,\n    ...others\n] = arr;\n",
        "({\n    x,\n    ...remaining\n} = obj);\n",
    };

    for (js_rest_quiet) |source| {
        try testing.expect_quiet(@This(), .javascript, source);
        try testing.expect_quiet(@This(), .typescript, source);
    }

    const zig_variadic = "extern fn printf(\n    format: [*:0]const u8,\n    ...\n) c_int;\n";

    const zig_variadic_fixed = "extern fn printf(\n    format: [*:0]const u8,\n" ++
        "    ...,\n) c_int;\n";

    try testing.expect_fixed(
        @This(),
        .zig,
        &.{ .expected = zig_variadic_fixed, .source = zig_variadic },
        .safe,
    );
    try testing.expect_quiet(@This(), .zig, zig_variadic_fixed);
}

test "rust std macros and comma-accepting macro_rules report while unknown macros stay quiet" {
    const quiet = [_][]const u8{
        "macro_rules! pair {\n    ($a:expr, $b:expr) => {\n        ($a, $b)\n    };\n}\n" ++
            "fn f() {\n    let q = pair!(\n        1,\n        2\n    );\n}\n",
        "fn f() {\n    eqnice!(\n        1,\n        2\n    );\n}\n",
        "fn f() {\n    other::format!(\n        \"{}\",\n        1\n    );\n}\n",
        "fn f() {\n    my_dsl! {\n        route(\n            \"a\",\n" ++
            "            \"b\"\n        )\n    }\n}\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .rust, source);
        try testing.expect_fixed(@This(), .rust, &.{ .expected = source, .source = source }, .safe);
    }

    const reported = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "fn f() {\n    assert_eq!(\n        1,\n        2,\n    );\n}\n",
            .source = "fn f() {\n    assert_eq!(\n        1,\n        2\n    );\n}\n",
        },
        .{
            .expected = "fn f() {\n    let items = vec![\n        1,\n        2,\n    ];\n}\n",
            .source = "fn f() {\n    let items = vec![\n        1,\n        2\n    ];\n}\n",
        },
        .{
            .expected = "fn f() {\n    let text = std::format!(\n        \"{}\",\n" ++
                "        1,\n    );\n}\n",
            .source = "fn f() {\n    let text = std::format!(\n        \"{}\",\n" ++
                "        1\n    );\n}\n",
        },
        .{
            .expected = "macro_rules! pair {\n    ($a:expr, $b:expr $(,)?) => {\n" ++
                "        ($a, $b)\n    };\n}\n" ++
                "fn f() {\n    let q = pair!(\n        1,\n        2,\n    );\n}\n",
            .source = "macro_rules! pair {\n    ($a:expr, $b:expr $(,)?) => {\n" ++
                "        ($a, $b)\n    };\n}\n" ++
                "fn f() {\n    let q = pair!(\n        1,\n        2\n    );\n}\n",
        },
        .{
            .expected = "macro_rules! pair {\n    ($a:expr, $b:expr,) => { pair!($a, $b) };\n" ++
                "    ($a:expr, $b:expr) => { ($a, $b) };\n}\n" ++
                "fn f() {\n    let q = pair!(\n        1,\n        2,\n    );\n}\n",
            .source = "macro_rules! pair {\n    ($a:expr, $b:expr,) => { pair!($a, $b) };\n" ++
                "    ($a:expr, $b:expr) => { ($a, $b) };\n}\n" ++
                "fn f() {\n    let q = pair!(\n        1,\n        2\n    );\n}\n",
        },
    };

    for (reported) |case| {
        try testing.expect_fixed(
            @This(),
            .rust,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
        try testing.expect_quiet(@This(), .rust, case.expected);
    }

    const inner_attribute = "#![cfg_attr(\n    test,\n    allow(dead_code)\n)]\n";
    const inner_attribute_fixed = "#![cfg_attr(\n    test,\n    allow(dead_code),\n)]\n";

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = inner_attribute_fixed, .source = inner_attribute },
        .safe,
    );
    try testing.expect_quiet(@This(), .rust, inner_attribute_fixed);
}

test "TIGER-1646 a list rust parses inside a macro argument reports" {
    const matchers_opaque = [_][]const u8{
        "$($token:tt)*",
        "($left:expr, $right:expr)",
        "$(($left:expr, $right:expr)),* $(,)?",
        "$(#[$held:meta])* call($left:expr, $right:expr)",
    };

    const matchers_parsed = [_][]const u8{
        "$left:expr",
        "$name:ident, $fun:expr",
        "$($item:expr),*",
        "$body:block",
        "$held:item",
        "$left:ty => $right:pat",
        "$(#[$held:meta])* $left:expr",
    };

    const wrapped = "fn f() {\n    held!(call(\n        1,\n        2\n    ));\n}\n";
    const wrapped_fixed = "fn f() {\n    held!(call(\n        1,\n        2,\n    ));\n}\n";

    inline for (matchers_parsed) |matcher| {
        const definition = "macro_rules! held {\n    (" ++ matcher ++ ") => {\n" ++
            "        0\n    };\n}\n\n";

        try testing.expect_fixed(
            @This(),
            .rust,
            &.{ .expected = definition ++ wrapped_fixed, .source = definition ++ wrapped },
            .safe,
        );
    }

    inline for (matchers_opaque) |matcher| {
        const definition = "macro_rules! held {\n    (" ++ matcher ++ ") => {\n" ++
            "        0\n    };\n}\n\n";

        try testing.expect_quiet(@This(), .rust, definition ++ wrapped);
    }

    const mixed = "macro_rules! held {\n    ($left:expr) => { 0 };\n" ++
        "    ($left:expr, $($rest:tt)*) => { 0 };\n}\n\n" ++ wrapped;

    const direct = "macro_rules! held {\n    ($left:expr, $right:expr) => {\n" ++
        "        0\n    };\n}\n\nfn f() {\n    held!(\n        1,\n        2\n    );\n}\n";

    try testing.expect_quiet(@This(), .rust, mixed);
    try testing.expect_quiet(@This(), .rust, direct);
}

test "TIGER-1680 a rust tuple or slice rest and a range value take the comma" {
    const reported = [_]struct { expected: []const u8, source: []const u8 }{
        .{
            .expected = "fn f() {\n    let (\n        first,\n        ..,\n    ) = held;\n}\n",
            .source = "fn f() {\n    let (\n        first,\n        ..\n    ) = held;\n}\n",
        },
        .{
            .expected = "fn f() {\n    let [\n        first,\n        ..,\n    ] = held;\n}\n",
            .source = "fn f() {\n    let [\n        first,\n        ..\n    ] = held;\n}\n",
        },
        .{
            .expected = "fn f() {\n    let Pair(\n        first,\n        ..,\n    ) = held;\n}\n",
            .source = "fn f() {\n    let Pair(\n        first,\n        ..\n    ) = held;\n}\n",
        },
        .{
            .expected = "fn f() {\n    call(\n        1,\n        ..end,\n    );\n}\n",
            .source = "fn f() {\n    call(\n        1,\n        ..end\n    );\n}\n",
        },
        .{
            .expected = "fn f() {\n    let held = [\n        ..1,\n        ..=end,\n    ];\n}\n",
            .source = "fn f() {\n    let held = [\n        ..1,\n        ..=end\n    ];\n}\n",
        },
    };

    const quiet = "fn f() {\n    let Held {\n        first,\n        ..\n    } = held;\n" ++
        "    let next = Held {\n        first: 1,\n        ..held\n    };\n" ++
        "    let part = items[\n        ..end\n    ];\n}\n\n" ++
        "unsafe extern \"C\" {\n    fn printf(\n        text: *const u8,\n" ++
        "        ...\n    ) -> i32;\n}\n\n" ++
        "unsafe extern \"C\" fn sum(\n    count: usize,\n    mut list: ...\n) -> i32 {\n" ++
        "    1\n}\n";

    for (reported) |case| {
        try testing.expect_fixed(
            @This(),
            .rust,
            &.{ .expected = case.expected, .source = case.source },
            .safe,
        );
        try testing.expect_quiet(@This(), .rust, case.expected);
    }

    try testing.expect_quiet(@This(), .rust, quiet);
}

test "a rust body after a name is no list" {
    const sources = [_][]const u8{
        "fn f(held: Held) -> (u8, u8) {\n    if let Flags::Generic {\n        kind,\n" ++
            "        size,\n    } = held.flags {\n        (kind, size)\n    } else {\n" ++
            "        (0, 0)\n    }\n}\n",
        "fn f(light: Light, name: u8) -> u8 {\n    if let Light::Sun { .. } = light {\n" ++
            "        name\n    } else {\n        0\n    }\n}\n",
        "fn f(pair: Pair) -> Option<u8> {\n    if let Meta(Held { lit, .. }) = &pair.value {\n" ++
            "        Some(lit.value())\n    } else {\n        None\n    }\n}\n",
        "fn f(mut held: Held, name: u8) {\n    while let Pair { left, right } = held.items {\n" ++
            "        call(left, right, name)\n    }\n}\n",
        "fn f(held: Held, name: u8) {\n    for Pair { left, .. } in held.items {\n" ++
            "        call(left, name)\n    }\n}\n",
        "fn f(held: &Held) -> u8 {\n    match unsafe { read(held) }.kind {\n        1 => 2,\n" ++
            "        _ => 3\n    }\n}\n",
        "fn f(held: Held, name: u8) -> u8 {\n    if Kind::First == held.kind {\n" ++
            "        name\n    } else {\n        0\n    }\n}\n",
    };

    for (sources) |source| {
        try expect_no_comma(.rust, source);
    }
}

test "a rust body after a name inside a macro is no list" {
    const arguments = [_][]const u8{
        "if let Light::Sun { .. } = light {\n        name\n    } else {\n        0\n    }",
        "if name == Kind::First {\n        name\n    } else {\n        other\n    }",
        "if match held { _ => 1 } == name {\n        name\n    } else {\n        1\n    }",
        "match held.kind {\n        1 => 2,\n        _ => 3\n    }",
        "|| -> crate::Held {\n        call::<u8, u8>()\n    }",
        "'held: {\n        call(1, 2)\n    }",
        "{\n        call::<u8, u8>()\n    }",
    };

    inline for (arguments) |argument| {
        const source = "fn f() {\n    assert_eq!(1, " ++ argument ++ ");\n}\n";

        try expect_no_comma(.rust, source);
    }

    const written = [_][]const u8{
        "fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {\n" ++
            "            write!(f, \"{}\", self.0)\n        }",
        "fn held(&self) -> &dyn ::core::any::Any {\n            self\n        }",
        "impl<T> Held for crate::$name\n        where\n            T: Send,\n        {\n" ++
            "            call!(first, second)\n        }",
        "for Pair { left, right } in $name {\n            call(left, right)\n        }",
        "if let Pair { left, .. } = Pair::NEW {\n            left\n        } else {\n" ++
            "            0\n        }",
    };

    inline for (written) |body| {
        const source = "macro_rules! held {\n    ($name:ident) => {\n        " ++ body ++
            "\n    };\n}\n";

        try expect_no_comma(.rust, source);
    }
}

test "a rust data structure inside a macro is a list" {
    const cases = [_][2][]const u8{
        .{
            "fn f() {\n    let held = vec![Pair {\n        left: 1,\n        right: 2",
            "\n    }];\n}\n",
        },
        .{
            "fn f() {\n    assert_eq!(held, Kind::Pair {\n        left,\n        right: 2",
            "\n    });\n}\n",
        },
        .{
            "macro_rules! held {\n    ($left:expr) => {\n        crate::Pair {\n" ++
                "            left: $left,\n            ..other()",
            "\n        }\n    };\n}\n",
        },
        .{
            "macro_rules! held {\n    ($name:ident) => {\n        pub enum Kind {\n" ++
                "            First(u8),\n            $name",
            "\n        }\n    };\n}\n",
        },
        .{
            "macro_rules! held {\n    ($name:ident) => {\n        pub use crate::{\n" ++
                "            First,\n            $name",
            "\n        };\n    };\n}\n",
        },
        .{
            "fn f() {\n    let held = vec![\n        1,\n        2,\n        Kind::Empty {}",
            "\n    ];\n}\n",
        },
    };

    inline for (cases, 0..) |case, index| {
        const source = case[0] ++ case[1];
        const expected = if (index == 2) source else case[0] ++ "," ++ case[1];

        try testing.expect_fixed(
            @This(),
            .rust,
            &.{ .expected = expected, .source = source },
            .safe,
        );
        try testing.expect_quiet(@This(), .rust, expected);
    }
}

test "a rust grouping parenthesis or subscript is no list" {
    const sources = [_][]const u8{
        "fn f() {\n    let held = (\n        |left: u8, right: u8| left + right\n    );\n}\n",
        "fn f() {\n    let held = (\n        call::<u8, u8>()\n    );\n}\n",
        "fn f(left: u8, right: u8) -> bool {\n    left >(\n        right\n    )\n}\n",
        "fn f(held: &[u8]) -> u8 {\n    held[\n        call::<u8, u8>()\n    ]\n}\n",
        "fn f(held: &dyn Fn(\n    u8,\n    u8,\n) -> u8) {}\n",
        "fn f() {\n    assert_eq!(1, held >(\n        call::<u8, u8>()\n    ),);\n}\n",
    };

    for (sources) |source| {
        try expect_no_comma(.rust, source);
    }
}

test "a comma between a rust closure's parameters is no element separator" {
    const source = "fn f() {\n    call(\n        |left, right| left + right\n    );\n" ++
        "    call(\n        1,\n        |left, right| left + right\n    );\n" ++
        "    assert_eq!(\n        first | second,\n        held(|left, (one, two)| left)\n" ++
        "    );\n}\n";

    const expected = "fn f() {\n    call(\n        |left, right| left + right,\n    );\n" ++
        "    call(\n        1,\n        |left, right| left + right,\n    );\n" ++
        "    assert_eq!(\n        first | second,\n        held(|left, (one, two)| left),\n" ++
        "    );\n}\n";

    const hugged = "fn f() {\n    let held = vec![|left, right| {\n        left + right\n" ++
        "    }];\n}\n";

    try testing.expect_fixed(@This(), .rust, &.{ .expected = expected, .source = source }, .safe);
    try testing.expect_quiet(@This(), .rust, expected);
    try expect_no_comma(.rust, hugged);
}

test "a macro repetition is no list" {
    const source = "macro_rules! held {\n    ($($left:expr => $right:expr);*) => {\n" ++
        "        [\n            $(\n                $left,\n                $right\n" ++
        "            ),*\n        ]\n    };\n}\n";

    const inner = "macro_rules! held {\n    ($($left:expr => $right:expr);*) => {\n" ++
        "        [\n            $(\n                (\n                    $left,\n" ++
        "                    $right\n                )\n            ),*\n        ]\n" ++
        "    };\n}\n";

    const definitions = [_][]const u8{
        "macro_rules! held\n{\n    (\n        $left:expr,\n        $right:expr\n    ) => {};\n}\n",
        "macro_rules! outer {\n    ($name:ident) => {\n        macro_rules! $name {\n" ++
            "            (\n                $$left:expr,\n                $$right:expr\n" ++
            "            ) => {};\n        }\n    };\n}\n",
        "pub macro held {\n    (\n        $left:expr,\n        $right:expr\n    ) => {},\n}\n",
        "pub macro held(\n    $left:expr,\n    $right:expr\n) {\n    1\n}\n",
    };

    try expect_no_comma(.rust, source);
    try testing.expect_findings(@This(), .rust, inner, &.{message});

    for (definitions) |definition| {
        try expect_no_comma(.rust, definition);
    }
}

test "a list in a macro's own brackets follows the matcher of those brackets" {
    const cases = [_]struct { arguments: []const u8, matcher: []const u8, reports: bool }{
        .{
            .arguments = "(one, call(\n        1,\n        2\n    ))",
            .matcher = "($name:ident, $right:expr)",
            .reports = true,
        },
        .{
            .arguments = "(\n        one,\n        call(1, 2)\n    )",
            .matcher = "($name:ident, $right:expr)",
            .reports = false,
        },
        .{
            .arguments = "[one, call(\n        1,\n        2\n    )]",
            .matcher = "[$name:ident, $right:expr]",
            .reports = true,
        },
        .{
            .arguments = "(\n        1,\n        2\n    )",
            .matcher = "($left:expr, $right:expr)",
            .reports = false,
        },
        .{
            .arguments = "(\n        1,\n        2\n    )",
            .matcher = "($left:expr, $right:expr $(,)?)",
            .reports = true,
        },
        .{
            .arguments = "(\n        1,\n        2\n    ), 3",
            .matcher = "($($left:expr),* $(,)?), $($rest:tt)*",
            .reports = false,
        },
        .{
            .arguments = "one: [\n        1,\n        2\n    ]",
            .matcher = "$($name:ident: $value:tt),* $(,)?",
            .reports = true,
        },
        .{
            .arguments = "one: [\n        1,\n        2\n    ]",
            .matcher = "$($name:ident: $value:tt),*",
            .reports = false,
        },
        .{
            .arguments = "[\n        1,\n        2\n    ]",
            .matcher = "[$($held:tt)*] $(,)?",
            .reports = true,
        },
        .{
            .arguments = "[\n        1,\n        2\n    ]",
            .matcher = "[$($held:tt)*]",
            .reports = false,
        },
    };

    inline for (cases) |case| {
        const source = "macro_rules! held {\n    (" ++ case.matcher ++ ") => {\n" ++
            "        0\n    };\n}\n\nfn f() {\n    held!(" ++ case.arguments ++ ");\n}\n";

        if (case.reports) {
            try testing.expect_findings(@This(), .rust, source, &.{message});
        } else {
            try expect_no_comma(.rust, source);
        }
    }
}

test "an odin body, operand or subscript is no list" {
    const sources = [_][]const u8{
        "package p\n\nf :: proc(x: u32) -> i32 {\n\treturn transmute(i32)(\n\t\tx\n\t)\n}\n",
        "package p\n\nf :: proc(x: u32) -> i32 {\n\treturn cast(i32)(\n\t\tcall(x, 1)\n\t)\n}\n",
        "package p\n\nf :: proc(x: u32) -> i32 {\n\theld: i32 = auto_cast (\n\t\tx\n\t)\n" ++
            "\treturn held\n}\n",
        "package p\n\nf :: proc() {\n\tone: {\n\t\tdefer one\n\t}\n}\n",
        "package p\n\nf :: proc(x: int) {\n\tone: if x == 1 {\n\t\tcall(x, 1)\n\t}\n}\n",
        "package p\n\nf :: proc(x: int) {\n\tone: for y in 0 ..< x {\n\t\tcall(x, y)\n\t}\n}\n",
        "package p\n\nf :: proc(x: int) {\n\tone: switch x {\n\tcase 1:\n\t\tcall(x, 1)\n\t}\n}\n",
        "package p\n\nf :: proc() -> int {\n\tif held = stat(1, {.Empty}); held != .None {\n" ++
            "\t\treturn 1\n\t}\n\treturn 0\n}\n",
        "package p\n\nf :: proc(m: matrix[2, 2]f32) -> f32 {\n\treturn m[\n\t\t0,\n\t\t1\n\t]\n}\n",
        "package p\n\nHeld :: matrix[\n\t2,\n\t2\n]f32\n",
    };

    for (sources) |source| {
        try expect_no_comma(.odin, source);
    }

    const source = "package p\n\nf :: proc(x: u32) -> i32 {\n\treturn i32(\n\t\tx\n\t)\n}\n";
    const expected = "package p\n\nf :: proc(x: u32) -> i32 {\n\treturn i32(\n\t\tx,\n\t)\n}\n";

    try testing.expect_fixed(@This(), .odin, &.{ .expected = expected, .source = source }, .safe);
}

fn expect_no_comma(comptime language: scylla.Language, source: []const u8) !void {
    assert(source.len > 0);

    try testing.expect_quiet(@This(), language, source);
    try testing.expect_fixed(
        @This(),
        language,
        &.{ .expected = source, .source = source },
        .unsafe,
    );
}
