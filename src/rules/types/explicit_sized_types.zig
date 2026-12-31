const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const parameter_count_max = scylla.limits.parameter_count_max;
const scan = scylla.scan;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const types = @import("../types.zig");
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const HandOvers = @import("../hand_overs.zig");
const Language = scylla.Language;
const MacroBodies = @import("../macro_bodies.zig");
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const TestScope = @import("../test_scope.zig");
const Token = scylla.Token;
const View = scylla.View;
const ZigKind = scylla.zig.Kind;
const ZigView = scylla.zig.View;

const Binding = struct {
    index: u32,
    kind: UsageKind,
    name: []const u8,
};

const Named = struct {
    declared: ?u32,
    text: []const u8,

    fn declares(named: *const Named, context: *const Context, token: Token) bool {
        assert(named.text.len > 0);
        assert(token.end() <= context.source.len);

        if (named.declared) |offset| return token.offset == offset;
        return std.mem.eql(u8, context.text(token), named.text);
    }
};

const ParameterHeld = struct {
    binding: Binding,
    type_index: u32,
};

const ParameterSlot = struct {
    function: u32,
    position: u32,
};

const ParameterWalk = struct {
    count: u32,
    slots: [parameter_walk_max]ParameterSlot,

    fn push(walk: *ParameterWalk, slot: ParameterSlot) void {
        assert(walk.count <= parameter_walk_max);
        assert(slot.position < std.math.maxInt(u32));

        if (walk.count == parameter_walk_max) return;

        for (walk.slots[0..walk.count]) |held| {
            if (std.meta.eql(held, slot)) return;
        }

        walk.slots[walk.count] = slot;
        walk.count += 1;
    }
};

const ReturnMeasure = enum {
    index,
    neutral,
    other,
};

const StructCover = struct {
    count: u32,
    pairs: [struct_cover_capacity]Pair,
    state: State,

    const Pair = struct {
        end: u32,
        start: u32,

        fn earlier(_: void, left: Pair, right: Pair) bool {
            return left.start < right.start;
        }
    };

    const State = enum {
        built,
        overflowed,
        unbuilt,
    };

    fn build(cover: *StructCover, context: *const Context) void {
        assert(cover.state == .unbuilt);

        var structs = context.views(.@"struct");

        cover.count = 0;
        cover.state = .built;

        for (0..structs.remaining) |_| {
            const held = structs.next() orelse break;
            const frame = Frame.of(context, held) orelse continue;

            if (cover.count == struct_cover_capacity) {
                cover.state = .overflowed;

                return;
            }

            cover.pairs[cover.count] = .{
                .end = frame.end orelse std.math.maxInt(u32),
                .start = frame.start,
            };

            cover.count += 1;
        }

        const pairs = cover.pairs[0..cover.count];
        var reach: u32 = 0;

        std.sort.pdq(Pair, pairs, {}, Pair.earlier);

        for (pairs) |*pair| {
            reach = @max(reach, pair.end);
            pair.end = reach;
        }

        assert(cover.count <= struct_cover_capacity);
    }

    fn covers(cover: *const StructCover, index: u32) bool {
        assert(cover.state == .built);
        assert(index < std.math.maxInt(u32));

        const pairs = cover.pairs[0..cover.count];
        const after = std.sort.partitionPoint(Pair, pairs, index, start_at_or_before);

        assert(after <= cover.count);

        if (after == 0) return false;
        return index < pairs[after - 1].end;
    }

    fn start_at_or_before(index: u32, pair: Pair) bool {
        return pair.start <= index;
    }
};

const TypeMatch = struct {
    end: u32,
    start: u32,
};

const UsageKind = enum {
    field,
    value,
};

const UsageTarget = struct {
    declaration_index: ?u32,
    kind: UsageKind,
    name: []const u8,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use explicitly-sized types like `u32` for everything, avoid " ++
                "architecture-specific `usize`.\"",
        },
    },
    .code = "TS027",
    .default_on = false,
    .description = "A type spells its width, so the same program runs the same way on a smaller " ++
        "target.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "explicit-sized-types",
    .severity = .warning,
    .summary = "Avoid architecture-dependent `usize`/`isize` where a sized type serves",
    .url = "",
};

const alias_step_max: u32 = 8;

const go_c_type_names = [_][]const u8{
    "char",
    "int",
    "intptr_t",
    "long",
    "longlong",
    "ptrdiff_t",
    "short",
    "size_t",
    "ssize_t",
    "uint",
    "uintptr_t",
    "ulong",
    "ulonglong",
    "ushort",
    "wchar_t",
};

const index_scan_max: u32 = 4_096;
const odin_c_name = "c";
const odin_c_package = "\"core:c\"";

const odin_c_type_names = [_][]const u8{
    "char",
    "int",
    "intptr_t",
    "long",
    "longdouble",
    "longlong",
    "ptrdiff_t",
    "short",
    "size_t",
    "ssize_t",
    "uint",
    "uintptr_t",
    "ulong",
    "ulonglong",
    "ushort",
    "wchar_t",
};

const rust_c_type_names = [_][]const u8{
    "c_char",
    "c_int",
    "c_long",
    "c_longlong",
    "c_short",
    "c_size_t",
    "c_ssize_t",
    "c_uint",
    "c_ulong",
    "c_ulonglong",
    "c_ushort",
    "intptr_t",
    "ptrdiff_t",
    "size_t",
    "ssize_t",
    "uintptr_t",
};

const struct_cover_capacity: u32 = 2_048;
const measure_calls = [_][]const u8{ "cap", "count", "len", "position", "rposition" };
const measure_field = "len";
const measure_words = [_][]const u8{ "cap", "len" };
const odin_type_queries = [_][]const u8{ "align_of", "size_of", "type_info_of", "typeid_of" };
const optional_marker = "?";
const parameter_walk_max: u32 = 32;
const pointer_argument_words = [_][]const u8{ "Pointer", "data", "ptr", "raw_data", "rawptr" };
const pointer_prefixes = [_][]const u8{ "?*const ", "?*", "*const ", "*" };
const pointer_width_name = "uintptr";

const range_type_names = [_][]const u8{
    "Range",
    "RangeFrom",
    "RangeInclusive",
    "RangeTo",
    "RangeToInclusive",
};

const return_wrappers = [_][]const u8{ "Err", "Ok", "Some" };
const step_operators = [_][]const u8{ "+", "-" };
const path_segment_count_max: u32 = 8;
const tuple_struct_depth_max: u32 = 8;
const type_argument_scan_max: u32 = 64;
const wrapper_depth_max: u32 = 8;

const zig_atomic_builtins = [_][]const u8{
    "@atomicLoad",
    "@atomicRmw",
    "@atomicStore",
    "@cmpxchgStrong",
    "@cmpxchgWeak",
};

const zig_c_type_names = [_][]const u8{
    "c_char",
    "c_int",
    "c_long",
    "c_longdouble",
    "c_longlong",
    "c_short",
    "c_uint",
    "c_ulong",
    "c_ulonglong",
    "c_ushort",
};

const zig_math_type_queries = [_][]const u8{
    "maxInt",
    "minInt",
};

const zig_type_queries = [_][]const u8{
    "@alignOf",
    "@bitSizeOf",
    "@sizeOf",
    "@typeInfo",
    "@typeName",
};

const zig_vector_builtin = "@Vector";

pub fn run(context: *const Context, sink: *Sink) void {
    const names = context.grammar.sized_type_names;
    if (names.len == 0) return;

    var cover: StructCover = undefined;
    var hand_overs: HandOvers = undefined;

    cover.state = .unbuilt;

    hand_overs.begin();

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (context.front.language == .rust) {
            if (token.kind == .number) {
                report_rust_sized_literal(context, index, sink);

                continue;
            }
        }

        const matched = sized_type_at(context, index) orelse continue;
        if (exempt(context, &cover, &hand_overs, matched)) continue;

        const span = Span.between(.{
            .start = context.tokens[matched.start].offset,
            .stop = context.tokens[matched.end].end(),
        });
        const text = context.span_text(span);

        assert(span.length == text.len);
        assert(span.end() <= context.source.len);

        sink.report_formatted(
            span,
            "{s} is architecture dependent; spell the width",
            .{scan.utf8_or(&.{ .bytes = text, .fallback = "the type" })},
        );
    }
}

fn sized_type_at(context: *const Context, index: u32) ?TypeMatch {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].end() <= context.source.len);

    const text = context.text(tokens[index]);

    if (scan.word_listed(context.grammar.sized_type_names, text)) {
        return .{ .end = index, .start = index };
    }

    return switch (context.front.language) {
        .zig => if (scan.word_in(&zig_c_type_names, text))
            .{ .end = index, .start = index }
        else
            null,
        .rust => rust_c_type_at(context, index, text),
        .odin => odin_c_type_at(context, index, text),
        .go => go_c_type_at(context, index, text),
        .css, .javascript, .markup, .python, .typescript => null,
    };
}

fn rust_c_type_at(context: *const Context, index: u32, text: []const u8) ?TypeMatch {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index < tokens.len);

    if (tokens[index].kind != .identifier) return null;
    if (!scan.word_in(&rust_c_type_names, text)) return null;
    if (context.inside(.import, tokens[index].offset)) return null;

    const start = rust_path_start(context, index);
    if (context.view_at(.type, tokens[start].offset) == null) return null;

    assert(start <= index);

    return .{ .end = index, .start = start };
}

fn rust_path_start(context: *const Context, index: u32) u32 {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index < tokens.len);

    var start = index;

    for (0..path_segment_count_max) |_| {
        const separator = context.significant_before(start) orelse break;
        if (!context.is_path_separator(tokens[separator])) break;

        const previous = context.significant_before(separator) orelse {
            start = separator;

            break;
        };

        if (tokens[previous].kind != .identifier) {
            start = separator;

            break;
        }

        start = previous;
    }

    assert(start <= index);

    return start;
}

fn odin_c_type_at(context: *const Context, index: u32, text: []const u8) ?TypeMatch {
    const tokens = context.tokens;

    assert(context.front.language == .odin);
    assert(index < tokens.len);

    if (tokens[index].kind != .identifier) return null;
    if (!odin_is_c_package(context, text)) return null;

    const dot = context.significant_after(index) orelse return null;
    if (!is_member_dot(tokens[dot])) return null;

    const member = context.significant_after(dot) orelse return null;
    if (tokens[member].kind != .identifier) return null;
    if (!scan.word_in(&odin_c_type_names, context.text(tokens[member]))) return null;
    if (context.inside(.import, tokens[index].offset)) return null;
    if (context.view_at(.type, tokens[index].offset) == null) return null;

    assert(index < member);

    return .{ .end = member, .start = index };
}

fn odin_is_c_package(context: *const Context, name: []const u8) bool {
    assert(context.front.language == .odin);
    assert(name.len <= context.source.len);

    var imports = context.views(.import);

    for (0..imports.remaining) |_| {
        const held = imports.next() orelse break;
        if (held.odin.kind() != .import_declaration) continue;

        const spelled = held.text(context.source);
        if (std.mem.find(u8, spelled, odin_c_package) == null) continue;

        const alias = held.odin.child_first_of(.identifier_node);
        const bound = if (alias) |node| node.text(context.source) else odin_c_name;
        if (std.mem.eql(u8, bound, name)) return true;
    }

    return false;
}

fn go_c_type_at(context: *const Context, index: u32, text: []const u8) ?TypeMatch {
    const tokens = context.tokens;

    assert(context.front.language == .go);
    assert(index < tokens.len);

    if (tokens[index].kind != .identifier) return null;
    if (!std.mem.eql(u8, text, "C")) return null;
    if (context.inside(.import, tokens[index].offset)) return null;
    if (!go_imports_c(context)) return null;

    const dot = context.significant_after(index) orelse return null;
    if (!is_member_dot(tokens[dot])) return null;

    const member = context.significant_after(dot) orelse return null;
    if (tokens[member].kind != .identifier) return null;
    if (!scan.word_in(&go_c_type_names, context.text(tokens[member]))) return null;

    const bindings = context.front.bindings();

    if (bindings.reference_bound_named(tokens[index].span())) |reference_index| {
        const bound = bindings.reference_at(reference_index).resolution.bound;

        if (bound < bindings.count()) {
            if (bindings.at(bound).class != .import) return null;
        }
    }

    assert(index < member);

    return .{ .end = member, .start = index };
}

fn go_imports_c(context: *const Context) bool {
    assert(context.front.language == .go);
    assert(context.source.len <= std.math.maxInt(u32));

    var imports = context.views(.import);

    for (0..imports.remaining) |_| {
        const held = imports.next() orelse break;
        if (std.mem.find(u8, held.text(context.source), "\"C\"") != null) return true;
    }

    return false;
}

fn report_rust_sized_literal(context: *const Context, index: u32, sink: *Sink) void {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index < tokens.len);

    const token = tokens[index];
    const name_index = rust_literal_binding_name(context, index) orelse return;

    if (TestScope.file_is_a_fixture(context)) return;
    if (MacroBodies.holds(context, index)) return;
    if (types.line_marks_a_boundary(context, token.offset)) return;
    if (types.nests_a_boundary(context, index)) return;

    const binding: Binding = .{
        .index = name_index,
        .kind = .value,
        .name = context.text(tokens[name_index]),
    };

    if (indexes_with(context, index, &binding)) return;

    assert(token.end() <= context.source.len);

    const suffix = rust_sized_literal_suffix(context.text(token)) orelse return;

    sink.report_formatted(
        token.span(),
        "{s} is architecture dependent; spell the width",
        .{suffix},
    );
}

fn rust_sized_literal_suffix(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const suffixes = [_][]const u8{ "isize", "usize" };

    for (suffixes) |suffix| {
        if (text.len <= suffix.len) continue;
        if (!std.mem.endsWith(u8, text, suffix)) continue;

        const before = text[text.len - suffix.len - 1];
        if (std.ascii.isHex(before)) return suffix;
        if (before == '_') return suffix;
    }

    return null;
}

fn rust_literal_binding_name(context: *const Context, index: u32) ?u32 {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index < tokens.len);

    const after = context.significant_after(index) orelse return null;
    if (!tokens[after].is_punctuation(.semicolon)) return null;

    var before = context.significant_before(index) orelse return null;

    if (std.mem.eql(u8, context.text(tokens[before]), "-")) {
        before = context.significant_before(before) orelse return null;
    }

    if (!tokens[before].is_punctuation(.assign)) return null;

    const name = context.significant_before(before) orelse return null;
    if (tokens[name].kind != .identifier) return null;

    var keyword = context.significant_before(name) orelse return null;

    if (tokens[keyword].is_keyword(.mutable)) {
        keyword = context.significant_before(keyword) orelse return null;
    }

    if (tokens[keyword].is_keyword(.declare)) return name;
    if (std.mem.eql(u8, context.text(tokens[keyword]), "static")) return name;
    return null;
}

fn exempt(
    context: *const Context,
    cover: *StructCover,
    hand_overs: *HandOvers,
    matched: TypeMatch,
) bool {
    assert(matched.start <= matched.end);
    assert(matched.end < context.tokens.len);

    const index = matched.start;

    if (qualifies_a_name(context, matched)) return true;
    if (justifies_a_width(context, cover, hand_overs, matched)) return true;
    if (TestScope.file_is_a_fixture(context)) return true;
    if (converts_a_pointer(context, index)) return true;
    if (lists_a_type(context, index)) return true;
    if (MacroBodies.holds(context, index)) return true;
    if (dictated_by_a_signature(context, hand_overs, index)) return true;
    if (declares_a_field(context, cover, index)) return false;
    if (!names_an_element(context, index)) return false;
    return !stores_in_a_file_field(context, index);
}

fn stores_in_a_file_field(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;
    if (context.function_at(offset) != null) return false;

    var current = context.front.enclosing(.declaration, offset);

    for (0..context.front.node_count()) |_| {
        const held = current orelse return false;
        const parent = held.parent() orelse return false;

        assert(held.span().contains(offset));

        if (parent.category() == .file) {
            if (held.category() != .declaration) return false;
            return held.as_field() != null;
        }

        current = parent;
    }

    return false;
}

fn qualifies_a_name(context: *const Context, matched: TypeMatch) bool {
    assert(matched.start <= matched.end);
    assert(matched.end < context.tokens.len);

    if (matched.start > 0) {
        if (is_member_dot(context.tokens[matched.start - 1])) return true;
    }

    if (matched.start == matched.end) {
        if (names_an_enum_variant(context, matched.start)) return true;
        if (names_an_odin_declaration(context, matched.start)) return true;
    }

    if (matched.end + 1 >= context.tokens.len) return false;

    const next = context.tokens[matched.end + 1];

    assert(next.offset >= context.tokens[matched.end].offset);

    if (is_member_dot(next)) return true;
    if (!next.is_punctuation(.colon)) return false;
    if (context.front.language != .odin) return true;
    return context.view_at(.type, context.tokens[matched.start].offset) == null;
}

fn names_an_odin_declaration(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.front.language != .odin) return false;

    const token = context.tokens[index];
    if (token.kind != .identifier) return false;
    if (context.front.bindings().reference_bound_named(token.span()) != null) return true;

    var declared = context.bindings_within(context.text(token), token.span());

    return declared.next() != null;
}

fn is_member_dot(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const matched = token.is_punctuation(.dot) and token.length == 1;

    if (matched) assert(token.length == 1);

    return matched;
}

fn names_an_enum_variant(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const opener = types.enclosing_group_opener(context, index) orelse return false;
    if (tokens[opener].kind != .block_start) return false;

    var head = context.significant_before(opener) orelse return false;

    if (tokens[head].is_punctuation(.paren_close)) {
        const paren_open = context.pairs.open_of(head) orelse return false;

        head = context.significant_before(paren_open) orelse return false;
    }

    if (tokens[head].exact_kind(ZigKind) != .enum_keyword) return false;

    const before = context.significant_before(index) orelse return false;
    const opens_entry = before == opener or tokens[before].is_punctuation(.comma);
    if (!opens_entry) return false;

    const after = context.significant_after(index) orelse return false;
    const token = tokens[after];
    if (token.is_punctuation(.comma)) return true;
    if (token.is_punctuation(.assign)) return true;
    return token.kind == .block_end;
}

fn justifies_a_width(
    context: *const Context,
    cover: *StructCover,
    hand_overs: *HandOvers,
    matched: TypeMatch,
) bool {
    assert(matched.start <= matched.end);
    assert(matched.end < context.tokens.len);

    const index = matched.start;

    if (follows_a_cast(context, index)) return true;
    if (queries_a_type(context, index)) return true;
    if (types_an_atomic(context, index)) return true;
    if (converts_a_value(context, matched.end)) return true;
    if (carries_a_completion(context, index)) return true;
    if (spans_a_range(context, index)) return true;
    if (returns_an_index(context, index)) return true;

    const binding = declared_binding(context, cover, index) orelse return false;

    assert(binding.name.len > 0);

    if (indexes_with(context, index, &binding)) return true;
    if (lends_to_a_parameter(context, index, binding.name)) return true;
    return passes_to_an_exempt_parameter(context, hand_overs, index, &binding);
}

fn follows_a_cast(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const words = context.grammar.cast_words;
    if (words.len == 0) return false;
    if (index == 0) return false;

    var cursor = index - 1;

    if (context.tokens[cursor].is_punctuation(.paren_open)) {
        if (cursor == 0) return false;

        cursor -= 1;
    }

    assert(cursor < index);

    if (!scan.word_listed(words, context.text(context.tokens[cursor]))) return false;
    if (context.front.language != .zig) return true;
    return cast_assigned_name(context, cursor) == null;
}

fn cast_assigned_name(context: *const Context, cast_index: u32) ?u32 {
    const tokens = context.tokens;

    assert(cast_index < tokens.len);
    assert(context.front.language == .zig);

    if (!std.mem.eql(u8, context.text(tokens[cast_index]), "@as")) return null;

    const open = context.significant_after(cast_index) orelse return null;
    if (!tokens[open].is_punctuation(.paren_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    const after = context.significant_after(close) orelse return null;
    if (!tokens[after].is_punctuation(.semicolon)) return null;

    const assign = context.significant_before(cast_index) orelse return null;
    if (!tokens[assign].is_punctuation(.assign)) return null;

    const name = context.significant_before(assign) orelse return null;
    if (tokens[name].kind != .identifier) return null;

    const keyword = context.significant_before(name) orelse return null;

    if (!tokens[keyword].is_keyword(.constant)) {
        if (!tokens[keyword].is_keyword(.mutable)) return null;
    }

    return name;
}

fn queries_a_type(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const queries: []const []const u8 = switch (context.front.language) {
        .odin => &odin_type_queries,
        .zig => &zig_type_queries,
        .css, .go, .javascript, .markup, .python, .rust, .typescript => return false,
    };

    const opener = types.enclosing_group_opener(context, index) orelse return false;
    if (opener == 0) return false;
    if (!context.tokens[opener].is_punctuation(.paren_open)) return false;

    const callee = context.tokens[opener - 1];

    assert(callee.offset < context.tokens[opener].offset);

    if (callee.kind != .identifier) return false;

    const callee_text = context.text(callee);
    if (scan.word_listed(queries, callee_text)) return true;
    if (context.front.language != .zig) return false;
    return zig_math_type_query(context, opener, callee_text);
}

fn zig_math_type_query(context: *const Context, opener: u32, callee_text: []const u8) bool {
    assert(context.front.language == .zig);
    assert(opener > 0);
    assert(opener < context.tokens.len);
    assert(callee_text.len > 0);

    if (opener >= 3) {
        if (is_member_dot(context.tokens[opener - 2])) {
            if (!scan.word_in(&zig_math_type_queries, callee_text)) return false;

            const base = context.tokens[opener - 3];
            if (std.mem.eql(u8, context.text(base), "math")) return true;
            if (base.kind != .identifier) return false;

            const value = zig_bound_const_value(context, base.span()) orelse return false;
            return zig_expression_is_math_module(context, value);
        }
    }

    const callee = context.tokens[opener - 1];
    var value = zig_bound_const_value(context, callee.span()) orelse return false;

    for (0..alias_step_max) |_| {
        value = zig_unwrap_grouped(value) orelse return false;

        switch (value.kind()) {
            .identifier_node => {
                value = zig_bound_const_value(context, value.span()) orelse return false;
            },
            .field_access => {
                const member = zig_field_member_name(context, value) orelse return false;
                if (!scan.word_in(&zig_math_type_queries, member)) return false;

                const base = value.child_first() orelse return false;
                return zig_expression_is_math_module(context, base);
            },
            else => return false,
        }
    }

    return false;
}

fn zig_expression_is_math_module(context: *const Context, expression: ZigView) bool {
    assert(context.front.language == .zig);
    assert(expression.index() < context.front.node_count());

    var current = expression;

    for (0..alias_step_max) |_| {
        current = zig_unwrap_grouped(current) orelse return false;

        switch (current.kind()) {
            .identifier_node => {
                if (std.mem.eql(u8, current.text(context.source), "math")) return true;

                current = zig_bound_const_value(context, current.span()) orelse return false;
            },
            .field_access => {
                const member = zig_field_member_name(context, current) orelse return false;
                return std.mem.eql(u8, member, "math");
            },
            else => return false,
        }
    }

    return false;
}

fn zig_unwrap_grouped(expression: ZigView) ?ZigView {
    assert(expression.index() < expression.tree.count());
    assert(expression.token_start() <= expression.token_end());

    var current = expression;

    for (0..alias_step_max) |_| {
        if (current.kind() != .grouped_expression) return current;

        current = current.child_first() orelse return null;
    }

    return if (current.kind() == .grouped_expression) null else current;
}

fn zig_bound_const_value(context: *const Context, name_span: Span) ?ZigView {
    assert(context.front.language == .zig);
    assert(name_span.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(name_span) orelse return null;
    const reference = bindings.reference_at(reference_index);

    const bound = switch (reference.resolution) {
        .bound => |binding_index| binding_index,
        .builtin, .external, .maybe, .unresolved => return null,
    };

    if (bound >= bindings.count()) return null;

    const held = bindings.at(bound);
    if (held.class != .constant) return null;
    if (held.node >= context.front.node_count()) return null;

    const declaration = context.view(held.node).zig.as_declaration() orelse return null;
    if (declaration.is_mutable()) return null;
    return declaration.value();
}

fn zig_field_member_name(context: *const Context, access: ZigView) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(access.kind() == .field_access);

    const token = access.token_first(.identifier) orelse return null;
    const text = access.token_at(token).text(context.source);
    if (text.len == 0) return null;
    return text;
}

fn types_an_atomic(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.front.language != .zig) return false;

    const opener = types.enclosing_group_opener(context, index) orelse return false;
    if (opener == 0) return false;
    if (!context.tokens[opener].is_punctuation(.paren_open)) return false;

    const callee = context.tokens[opener - 1];

    assert(opener < index);

    if (callee.kind != .identifier) return false;
    if (!scan.word_in(&zig_atomic_builtins, context.text(callee))) return false;
    return leads_the_arguments(context, .{ .index = index, .opener = opener });
}

fn leads_the_arguments(
    context: *const Context,
    options: struct { index: u32, opener: u32 },
) bool {
    assert(options.opener < options.index);
    assert(options.index < context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[options.opener + 1 .. options.index]) |token| {
        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            assert(depth > 0);

            depth -= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.comma)) return false;
    }

    assert(depth == 0);

    return true;
}

fn converts_a_value(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const text = context.text(context.tokens[index]);

    assert(text.len > 0);

    if (std.mem.eql(u8, text, pointer_width_name)) return false;
    if (index + 1 >= context.tokens.len) return false;
    return context.tokens[index + 1].is_punctuation(.paren_open);
}

fn carries_a_completion(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index == 0) return false;
    if (!context.tokens[index - 1].is_punctuation(.bang)) return false;

    assert(context.tokens[index - 1].offset < context.tokens[index].offset);

    return inside_a_parameter(context, index);
}

fn spans_a_range(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index < 2) return false;
    if (!context.tokens[index - 1].is_punctuation(.less)) return false;

    assert(context.tokens[index - 2].offset <= context.tokens[index - 1].offset);

    return scan.word_in(&range_type_names, context.text(context.tokens[index - 2]));
}

fn inside_a_parameter(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;
    var current = context.front.enclosing(.function, offset);

    for (0..context.front.node_count()) |_| {
        const held = current orelse return false;
        if (lists_a_parameter_at(held, offset)) return true;

        current = held.parent();
    }

    return false;
}

fn lists_a_parameter_at(view: View, offset: u32) bool {
    assert(view.index() < view.node_count());
    assert(view.span().contains(offset));

    if (view.category() != .function) return false;

    const callable = view.as_function() orelse return false;
    const span = callable.parameters_span() orelse return false;

    return span.contains(offset);
}

fn returns_an_index(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;
    if (!support.in_signature(context, offset)) return false;
    if (inside_a_parameter(context, index)) return false;

    const function = context.function_at(offset) orelse return false;
    const callable = function.as_function() orelse return false;
    const body = callable.body() orelse return false;
    const span = body.span();
    var measured: u32 = 0;

    assert(span.end() <= context.source.len);

    for (context.front.nodes_in(.@"return", span)) |position| {
        const held = context.view(position).span();
        if (held.end() > span.end()) continue;

        switch (measures_an_index(context, index, context.tokens_in(held))) {
            .index => measured += 1,
            .neutral => {},
            .other => return false,
        }
    }

    if (support.tail_site(context, body)) |tail| {
        switch (measures_an_index(context, index, context.tokens_in(tail.span()))) {
            .index => measured += 1,
            .neutral => {},
            .other => return false,
        }
    }

    return measured > 0;
}

fn measures_an_index(context: *const Context, index: u32, tokens: []const Token) ReturnMeasure {
    assert(index < context.tokens.len);
    assert(tokens.len <= context.tokens.len);

    const value = stepped_name(context, unwrapped(context, returned_value(tokens)));

    assert(value.len <= tokens.len);

    if (is_neutral_return(context, value)) return .neutral;

    if (value.len == 3) {
        if (reads_a_field(value)) {
            const tokens_end: u32 = @intCast(context.tokens.len);

            if (indexes_within(
                context,
                .{ .end = tokens_end, .first = 0 },
                &.{ .declaration_index = null, .kind = .field, .name = context.text(value[2]) },
            )) return .index;
        }
    }

    if (value.len == 1) {
        if (value[0].kind == .identifier) {
            const name = context.text(value[0]);

            const named: Named = .{
                .declared = declared_offset(context, value[0].span()),
                .text = name,
            };

            if (indexes_with_value(context, index, &named)) return .index;
            if (bound_to_a_measure(context, index, &named)) return .index;
            if (captured_from_a_range(context, index, &named)) return .index;
        }
    }

    return if (calls_a_measure(context, value)) .index else .other;
}

fn declared_offset(context: *const Context, name: Span) ?u32 {
    assert(name.end() <= context.source.len);

    const bindings = context.front.bindings();
    const found = bindings.reference_bound_named(name) orelse return null;
    const bound = bindings.reference_at(found).resolution.bound;

    assert(bound < bindings.count());

    return bindings.at(bound).name.offset;
}

fn is_neutral_return(context: *const Context, value: []const Token) bool {
    assert(value.len <= context.tokens.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (value.len == 1) {
        if (value[0].kind == .number) return true;

        const text = context.text(value[0]);
        if (std.mem.eql(u8, text, "null")) return true;
        return std.mem.eql(u8, text, "None");
    }

    if (context.front.language != .zig) return false;
    if (value.len != 3) return false;
    if (value[0].exact_kind(ZigKind) != .error_keyword) return false;
    if (!is_member_dot(value[1])) return false;
    return value[2].kind == .identifier;
}

fn captured_from_a_range(context: *const Context, index: u32, named: *const Named) bool {
    assert(index < context.tokens.len);
    assert(named.text.len > 0);

    if (context.front.language != .zig) return false;

    const function = context.function_at(context.tokens[index].offset) orelse return false;
    const span = function.span();
    const tokens = context.tokens;
    const tokens_end: u32 = @intCast(tokens.len);
    const first = context.lexer_index_from(span.offset);
    const last = @min(context.lexer_index_from(span.end()), tokens_end);

    assert(first <= last);

    for (first..last) |position| {
        const cursor: u32 = @intCast(position);
        if (tokens[cursor].exact_kind(ZigKind) != .for_keyword) continue;

        const open = context.significant_after(cursor) orelse continue;
        if (!tokens[open].is_punctuation(.paren_open)) continue;

        const close = context.pairs.partner_of(open) orelse continue;
        if (close >= last) continue;

        const slot = capture_slot_of(context, .{ .after = close, .limit = last }, named) orelse
            continue;

        if (for_operand_is_range(context, .{ .close = close, .open = open, .slot = slot })) {
            return true;
        }
    }

    return false;
}

fn capture_slot_of(
    context: *const Context,
    options: struct { after: u32, limit: u32 },
    named: *const Named,
) ?u32 {
    const tokens = context.tokens;

    assert(options.after < options.limit);
    assert(named.text.len > 0);

    const pipe_open = context.significant_after(options.after) orelse return null;
    if (pipe_open >= options.limit) return null;
    if (tokens[pipe_open].exact_kind(ZigKind) != .pipe) return null;

    var slot: u32 = 0;

    for (pipe_open + 1..options.limit) |position| {
        const token = tokens[position];
        if (token.exact_kind(ZigKind) == .pipe) return null;

        if (token.is_punctuation(.comma)) {
            slot += 1;

            continue;
        }

        if (token.kind != .identifier) continue;

        if (named.declares(context, token)) {
            assert(slot < options.limit - pipe_open);

            return slot;
        }
    }

    return null;
}

fn for_operand_is_range(
    context: *const Context,
    options: struct { close: u32, open: u32, slot: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.open < options.close);
    assert(options.close < tokens.len);

    var current: u32 = 0;
    var cursor = options.open + 1;

    for (0..options.close - options.open) |_| {
        if (cursor >= options.close) break;

        const token = tokens[cursor];

        if (token.opens_a_group_or_block()) {
            if (context.pairs.partner_of(cursor)) |partner| {
                if (partner < options.close) {
                    cursor = partner + 1;

                    continue;
                }
            }
        }

        if (token.is_punctuation(.comma)) {
            current += 1;
            cursor += 1;

            continue;
        }

        if (current == options.slot) {
            if (token.exact_kind(ZigKind) == .dot_dot) return true;
        }

        cursor += 1;
    }

    return false;
}

fn returned_value(tokens: []const Token) []const Token {
    assert(tokens.len <= std.math.maxInt(u32));

    var value = tokens;

    if (value.len > 0) {
        if (value[0].is_keyword(.@"return")) value = value[1..];
    }

    if (value.len > 0) {
        if (value[value.len - 1].is_punctuation(.semicolon)) value = value[0 .. value.len - 1];
    }

    assert(value.len <= tokens.len);
    assert(value.len + 2 >= tokens.len);

    return value;
}

fn unwrapped(context: *const Context, tokens: []const Token) []const Token {
    assert(tokens.len <= context.tokens.len);

    var value = tokens;

    for (0..wrapper_depth_max) |_| {
        if (value.len < 3) break;

        const first = value[0];
        const inner = value[1 .. value.len - 1];

        assert(inner.len >= 1);

        if (first.kind != .identifier) break;
        if (!scan.word_in(&return_wrappers, context.text(first))) break;
        if (!inner[0].is_punctuation(.paren_open)) break;
        if (!value[value.len - 1].is_punctuation(.paren_close)) break;

        value = inner[1..];
    }

    assert(value.len <= tokens.len);

    return value;
}

fn stepped_name(context: *const Context, value: []const Token) []const Token {
    assert(value.len <= context.tokens.len);

    if (value.len != 3) return value;

    assert(value[0].offset <= value[1].offset);

    if (!scan.word_in(&step_operators, context.text(value[1]))) return value;
    if (value[2].kind != .number) return value;

    assert(value[1].offset < value[2].offset);

    return value[0..1];
}

fn reads_a_field(value: []const Token) bool {
    assert(value.len == 3);

    const receiver = switch (value[0].kind) {
        .identifier => true,
        .keyword => |keyword| keyword == .other,
        else => false,
    };

    if (!receiver) return false;
    if (!value[1].is_punctuation(.dot)) return false;

    assert(value[0].offset <= value[1].offset);

    return value[2].kind == .identifier;
}

fn calls_a_measure(context: *const Context, value: []const Token) bool {
    assert(value.len <= context.tokens.len);

    var depth: u32 = 0;

    for (0..value.len) |step| {
        const cursor = value.len - 1 - step;
        const token = value[cursor];

        if (token.closes_a_group()) {
            depth += 1;

            continue;
        }

        if (token.opens_a_group()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.dot)) continue;
        if (cursor + 1 >= value.len) return false;
        if (reads_a_length(context, value[cursor + 1 ..])) return true;
        if (cursor + 2 >= value.len) return false;

        assert(cursor + 2 < value.len);

        if (!scan.word_in(&measure_calls, context.text(value[cursor + 1]))) return false;
        return value[cursor + 2].is_punctuation(.paren_open);
    }

    return false;
}

fn reads_a_length(context: *const Context, rest: []const Token) bool {
    assert(rest.len > 0);
    assert(rest.len <= context.tokens.len);

    if (context.front.language != .zig) return false;
    if (rest[0].kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(rest[0]), measure_field)) return false;
    if (rest.len == 1) return true;
    if (rest.len != 3) return false;
    if (!scan.word_in(&step_operators, context.text(rest[1]))) return false;
    return rest[2].kind == .number;
}

fn bound_to_a_measure(context: *const Context, index: u32, named: *const Named) bool {
    assert(index < context.tokens.len);
    assert(named.text.len > 0);

    const offset = context.tokens[index].offset;
    const function = context.function_at(offset) orelse return false;
    const span = function.span();
    const tokens_end: u32 = @intCast(context.tokens.len);
    const first = context.lexer_index_from(span.offset);
    const last = @min(context.lexer_index_from(span.end()), tokens_end);

    assert(first <= last);

    for (first..last) |position| {
        const cursor: u32 = @intCast(position);
        if (!opens_a_binding(context, cursor)) continue;

        const declared = declared_name(context, cursor) orelse continue;
        if (!named.declares(context, context.tokens[declared])) continue;

        if (calls_a_measure(
            context,
            statement_tokens(context, .{ .from = declared, .limit = last }),
        )) return true;
    }

    return false;
}

fn opens_a_binding(context: *const Context, cursor: u32) bool {
    assert(cursor < context.tokens.len);

    const token = context.tokens[cursor];

    if (token.is_keyword(.declare)) return true;
    if (context.front.language != .zig) return false;
    if (token.is_keyword(.constant)) return true;
    return token.is_keyword(.mutable);
}

fn declared_name(context: *const Context, declare: u32) ?u32 {
    assert(opens_a_binding(context, declare));

    var named = declare + 1;

    if (named < context.tokens.len) {
        if (context.tokens[named].is_keyword(.mutable)) named += 1;
    }

    if (named >= context.tokens.len) return null;
    if (context.tokens[named].kind != .identifier) return null;

    assert(named > declare);

    return named;
}

fn statement_tokens(
    context: *const Context,
    options: struct { from: u32, limit: u32 },
) []const Token {
    assert(options.from < context.tokens.len);
    assert(options.limit <= context.tokens.len);

    if (options.from >= options.limit) return context.tokens[options.from..options.from];

    for (context.tokens[options.from..options.limit], options.from..) |token, cursor| {
        if (token.is_punctuation(.semicolon)) return context.tokens[options.from..cursor];
    }

    return context.tokens[options.from..options.limit];
}

fn declared_binding(context: *const Context, cover: *StructCover, index: u32) ?Binding {
    assert(index < context.tokens.len);

    const declaration_index = annotated_name_index(context, index) orelse
        adjacent_name_index(context, index) orelse
        cast_binding_index(context, index) orelse
        return null;

    const name = context.text(context.tokens[declaration_index]);
    const kind = binding_usage_kind(context, cover, .{
        .declaration_index = declaration_index,
        .type_index = index,
    });

    assert(name.len > 0);

    return .{ .index = declaration_index, .kind = kind, .name = name };
}

fn binding_usage_kind(
    context: *const Context,
    cover: *StructCover,
    options: struct { declaration_index: u32, type_index: u32 },
) UsageKind {
    const tokens = context.tokens;

    assert(options.declaration_index < tokens.len);
    assert(options.type_index < tokens.len);

    if (context.significant_before(options.declaration_index)) |before| {
        const token = tokens[before];
        if (token.is_keyword(.constant)) return .value;
        if (token.is_keyword(.mutable)) return .value;
        if (token.is_keyword(.declare)) return .value;
        if (std.mem.eql(u8, context.text(token), "static")) return .value;
    }

    const offset = tokens[options.declaration_index].offset;

    if (context.function_at(offset) != null) {
        if (context.view_at(.declaration, offset)) |declaration| {
            if (declares_a_struct_field(declaration)) return .field;
        }

        return .value;
    }

    if (declares_a_field(context, cover, options.type_index)) return .field;
    if (stores_in_a_file_field(context, options.type_index)) return .field;
    return .value;
}

fn declares_a_struct_field(declaration: View) bool {
    assert(declaration.index() < declaration.node_count());

    if (declaration.as_field() == null) return false;
    if (declaration != .go) return true;

    const list = declaration.go.parent() orelse return false;
    if (list.kind() != .field_list) return false;

    const owner = list.parent() orelse return false;
    return owner.kind() == .struct_type;
}

fn cast_binding_index(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    if (context.front.language != .zig) return null;
    if (index < 2) return null;
    if (!context.tokens[index - 1].is_punctuation(.paren_open)) return null;
    return cast_assigned_name(context, index - 2);
}

fn adjacent_name_index(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    if (context.grammar.type_follows_colon) return null;
    if (index == 0) return null;

    const before = context.tokens[index - 1];
    if (before.kind != .identifier) return null;

    assert(before.length > 0);

    return index - 1;
}

fn annotated_name_index(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..wrapper_depth_max) |_| {
        if (cursor == 0) break;

        const before = context.tokens[cursor - 1];
        if (before.is_punctuation(.colon)) break;
        if (!wraps_a_type(context, before)) return null;

        cursor -= 1;
    }

    assert(cursor <= index);

    if (cursor < 2) return null;

    const colon = context.tokens[cursor - 1];
    const named = context.tokens[cursor - 2];

    if (!colon.is_punctuation(.colon)) return null;
    if (named.kind != .identifier) return null;

    assert(named.offset < colon.offset);

    return cursor - 2;
}

fn wraps_a_type(context: *const Context, before: Token) bool {
    assert(before.end() <= context.source.len);
    assert(!before.is_punctuation(.colon));

    if (before.kind == .identifier) return true;
    if (before.is_punctuation(.less)) return true;
    if (before.is_punctuation(.ampersand)) return true;
    if (before.is_punctuation(.bracket_open)) return true;
    if (before.is_punctuation(.star)) return true;
    return scan.word_listed(context.conventions.optional_markers, context.text(before));
}

fn indexes_with(context: *const Context, index: u32, binding: *const Binding) bool {
    assert(index < context.tokens.len);
    assert(binding.name.len > 0);

    const offset = context.tokens[index].offset;
    const tokens_end: u32 = @intCast(context.tokens.len);

    const target: UsageTarget = .{
        .declaration_index = binding.index,
        .kind = binding.kind,
        .name = binding.name,
    };

    const function = context.function_at(offset) orelse
        return indexes_within(context, .{ .end = tokens_end, .first = 0 }, &target);

    const span = function.span();
    const first = context.lexer_index_from(span.offset);
    const last = context.lexer_index_from(span.end());
    const end = @min(last, first + index_scan_max, tokens_end);

    assert(first <= end);

    return indexes_within(context, .{ .end = end, .first = first }, &target);
}

fn indexes_with_value(context: *const Context, index: u32, named: *const Named) bool {
    assert(index < context.tokens.len);
    assert(named.text.len > 0);

    const offset = context.tokens[index].offset;
    const tokens_end: u32 = @intCast(context.tokens.len);
    const declared = if (named.declared) |held| context.lexer_index_at(held) else null;

    const target: UsageTarget = .{
        .declaration_index = declared,
        .kind = .value,
        .name = named.text,
    };

    const function = context.function_at(offset) orelse
        return indexes_within(context, .{ .end = tokens_end, .first = 0 }, &target);

    const span = function.span();
    const first = context.lexer_index_from(span.offset);
    const last = context.lexer_index_from(span.end());
    const end = @min(last, first + index_scan_max, tokens_end);

    assert(first <= end);

    return indexes_within(context, .{ .end = end, .first = first }, &target);
}

fn indexes_within(
    context: *const Context,
    options: struct { end: u32, first: u32 },
    target: *const UsageTarget,
) bool {
    assert(options.first <= options.end);
    assert(options.end <= context.tokens.len);
    assert(target.name.len > 0);

    for (context.tokens[options.first..options.end], options.first..) |token, position| {
        const cursor: u32 = @intCast(position);

        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), target.name)) continue;
        if (!matches_usage_target(context, cursor, target.declaration_index, target.kind)) continue;
        if (subscripts(context, cursor)) return true;
        if (compares_to_a_length(context, cursor)) return true;
    }

    return false;
}

fn matches_usage_target(
    context: *const Context,
    cursor: u32,
    declaration_index: ?u32,
    kind: UsageKind,
) bool {
    const tokens = context.tokens;

    assert(cursor < tokens.len);
    assert(tokens[cursor].kind == .identifier);
    if (declaration_index) |declared| assert(declared < tokens.len);

    const after_dot = cursor > 0 and is_member_dot(tokens[cursor - 1]);

    switch (kind) {
        .field => return after_dot,
        .value => {
            if (after_dot) return false;

            const declared = declaration_index orelse return true;
            const bindings = context.front.bindings();
            const found = bindings.reference_bound_named(tokens[cursor].span()) orelse return true;
            const reference = bindings.reference_at(found);
            const binding = bindings.at(reference.resolution.bound);

            return binding.name.offset == tokens[declared].offset;
        },
    }
}

fn subscripts(context: *const Context, cursor: u32) bool {
    const tokens = context.tokens;

    assert(cursor < tokens.len);
    assert(tokens[cursor].kind == .identifier);

    const opener = types.enclosing_group_opener(context, cursor) orelse return false;
    if (!tokens[opener].is_punctuation(.bracket_open)) return false;
    if (context.view_at(.type, tokens[opener].offset) != null) return false;
    if (!opens_a_subscript(context, opener)) return false;

    return direct_index_position(context, .{ .cursor = cursor, .opener = opener });
}

fn opens_a_subscript(context: *const Context, opener: u32) bool {
    const tokens = context.tokens;

    assert(opener < tokens.len);
    assert(tokens[opener].is_punctuation(.bracket_open));

    const before = context.significant_before(opener) orelse return false;
    const token = tokens[before];

    if (token.is_punctuation(.paren_close)) {
        const paren_open = context.pairs.open_of(before) orelse return false;
        const head = context.significant_before(paren_open) orelse return true;
        const previous = tokens[head];
        if (previous.is_keyword(.branch)) return false;
        if (previous.is_keyword(.loop)) return false;
        if (scan.word_in(&types.pointer_qualifier_groups, context.text(previous))) return false;
        return true;
    }

    if (token.ends_a_value()) return true;
    if (context.front.language != .zig) return false;
    if (token.exact_kind(ZigKind) == .dot_asterisk) return true;
    return token.exact_kind(ZigKind) == .question;
}

fn direct_index_position(
    context: *const Context,
    options: struct { cursor: u32, opener: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.opener < options.cursor);
    assert(options.cursor < tokens.len);

    var index = options.opener + 1;

    for (0..options.cursor - options.opener) |_| {
        if (index >= options.cursor) break;

        const token = tokens[index];

        if (token.opens_a_group_or_block()) {
            if (context.pairs.partner_of(index)) |partner| {
                if (partner < options.cursor) {
                    index = partner + 1;

                    continue;
                }
            }
        }

        if (token.is_punctuation(.semicolon)) return false;
        if (token.is_punctuation(.comma)) return false;

        if (context.front.language == .zig) {
            if (token.is_punctuation(.colon)) return false;
        }

        index += 1;
    }

    return true;
}

fn dotted_start(context: *const Context, cursor: u32) u32 {
    assert(cursor < context.tokens.len);

    var head = cursor;

    for (0..path_segment_count_max) |_| {
        if (head < 2) break;
        if (!is_member_dot(context.tokens[head - 1])) break;
        if (!names_a_segment(context.tokens[head - 2])) break;

        head -= 2;
    }

    assert(head <= cursor);

    return head;
}

fn names_a_segment(token: Token) bool {
    if (token.kind == .identifier) return true;
    return std.meta.activeTag(token.kind) == .keyword;
}

fn compares_to_a_length(context: *const Context, cursor: u32) bool {
    assert(cursor < context.tokens.len);
    assert(context.tokens[cursor].kind == .identifier);

    if (!compared(context, cursor)) return false;

    const line = context.line_text(context.line_of(context.tokens[cursor].offset));

    assert(std.mem.findScalar(u8, line, '\n') == null);

    for (measure_words) |word| {
        if (scan.find_word(&.{ .haystack = line, .name = word })) return true;
    }

    return false;
}

fn compared(context: *const Context, cursor: u32) bool {
    assert(cursor < context.tokens.len);
    assert(context.tokens[cursor].kind == .identifier);

    const head = dotted_start(context, cursor);

    if (head > 0) {
        if (compares(context.tokens[head - 1])) return true;
    }

    if (cursor + 1 >= context.tokens.len) return false;
    return compares(context.tokens[cursor + 1]);
}

fn compares(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const punctuation = switch (token.kind) {
        .punctuation => |held| held,
        else => return false,
    };

    const comparison = switch (punctuation) {
        .equal, .greater, .greater_equal, .less, .less_equal, .not_equal => true,
        else => false,
    };

    if (comparison) assert(token.length > 0);
    if (comparison) assert(!token.opens_a_group_or_block());

    return comparison;
}

fn lends_to_a_parameter(context: *const Context, index: u32, name: []const u8) bool {
    assert(index < context.tokens.len);
    assert(name.len > 0);

    if (context.front.language != .zig) return false;
    if (index == 0) return false;
    if (!context.tokens[index - 1].is_punctuation(.colon)) return false;

    const function = context.function_at(context.tokens[index].offset) orelse return false;
    const width = context.text(context.tokens[index]);
    var calls = support.calls_within(context, function.span());

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const held = call.as_call() orelse continue;
        const lent = lent_argument(context, held, name) orelse continue;

        if (takes_a_pointer(context, held, &.{ .position = lent, .width = width })) return true;
    }

    return false;
}

fn passes_to_an_exempt_parameter(
    context: *const Context,
    hand_overs: *HandOvers,
    index: u32,
    binding: *const Binding,
) bool {
    assert(index < context.tokens.len);
    assert(binding.name.len > 0);

    if (context.front.language != .zig) return false;
    if (binding.kind != .value) return false;

    const function = context.function_at(context.tokens[index].offset) orelse return false;
    const width = context.text(context.tokens[index]);
    var calls = support.calls_within(context, function.span());

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse break;
        const held = call.as_call() orelse continue;
        const passed = passed_argument(context, held, binding) orelse continue;

        if (callee_parameter_is_exempt(context, hand_overs, held, &.{
            .caller_node = function.index(),
            .position = passed,
            .width = width,
        })) return true;
    }

    return false;
}

fn passed_argument(context: *const Context, call: View.Call, binding: *const Binding) ?u32 {
    assert(call.view.category() == .call);
    assert(binding.name.len > 0);

    var arguments = call.arguments();

    for (0..arguments.remaining) |position| {
        const argument = arguments.next() orelse return null;
        const span = argument.span();
        const text = scan.trim_ascii(context.span_text(span));
        if (!std.mem.eql(u8, text, binding.name)) continue;

        const argument_index = context.lexer_index_from(span.offset);
        if (argument_index >= context.tokens.len) continue;
        if (context.tokens[argument_index].kind != .identifier) continue;
        if (!matches_usage_target(context, argument_index, binding.index, .value)) continue;
        return @intCast(position);
    }

    return null;
}

fn callee_parameter_is_exempt(
    context: *const Context,
    hand_overs: *HandOvers,
    call: View.Call,
    options: *const struct { caller_node: u32, position: u32, width: []const u8 },
) bool {
    assert(call.view.category() == .call);
    assert(options.width.len > 0);

    var walk: ParameterWalk = .{ .count = 0, .slots = undefined };

    if (!callees_push(context, call, &walk, .{
        .caller_node = options.caller_node,
        .position = options.position,
    })) return false;

    for (0..parameter_walk_max) |step| {
        if (step == walk.count) return false;

        const slot = walk.slots[step];
        const function = context.view(slot.function).as_function() orelse continue;

        const parameter = parameter_of_width(context, function, &.{
            .position = slot.position,
            .width = options.width,
        }) orelse continue;

        if (dictated_by_a_signature(context, hand_overs, parameter.type_index)) return true;
        if (indexes_with(context, parameter.type_index, &parameter.binding)) return true;

        const binding = &parameter.binding;
        if (lends_to_a_parameter(context, parameter.type_index, binding.name)) return true;

        passed_on_push(context, slot.function, binding, &walk);
    }

    return false;
}

fn passed_on_push(
    context: *const Context,
    caller_node: u32,
    binding: *const Binding,
    walk: *ParameterWalk,
) void {
    assert(caller_node < context.front.node_count());
    assert(binding.name.len > 0);

    var calls = support.calls_within(context, context.view(caller_node).span());

    for (0..calls.remaining) |_| {
        const call = calls.next() orelse return;
        const held = call.as_call() orelse continue;
        const passed = passed_argument(context, held, binding) orelse continue;

        _ = callees_push(context, held, walk, .{
            .caller_node = caller_node,
            .position = passed,
        });
    }
}

fn callees_push(
    context: *const Context,
    call: View.Call,
    walk: *ParameterWalk,
    options: struct { caller_node: u32, position: u32 },
) bool {
    assert(call.view.category() == .call);
    assert(options.caller_node < context.front.node_count());

    const count_before = walk.count;
    const named = call.name_token() orelse return false;
    const callee = context.front_text(named);
    const arguments = argument_count(call);
    const resolved = callee_resolved(context, call, options.caller_node);
    var functions = context.nodes().nodes_of(&.{ .category = .function, .name = callee });

    assert(options.position < arguments);

    for (0..context.front.nodes_of(.function).len) |_| {
        const function = functions.next() orelse break;

        if (resolved) |node| {
            if (function.index() != node) continue;
        }

        const held = function.as_function() orelse continue;

        const shift = receiver_shift(call, .{
            .arguments = arguments,
            .parameters = held.parameters().count(),
        }) orelse continue;

        walk.push(.{ .function = function.index(), .position = options.position + shift });
    }

    return walk.count > count_before;
}

fn callee_resolved(context: *const Context, call: View.Call, caller_node: u32) ?u32 {
    assert(call.view.category() == .call);
    assert(caller_node < context.front.node_count());

    const caller = context.tables.function_at(caller_node) orelse return null;
    const span = call.view.span();

    for (context.tables.edges_of(caller)) |edge| {
        if (!std.meta.eql(edge.call, span)) continue;

        const target = context.tables.functions()[edge.target].node;

        assert(target < context.front.node_count());

        return target;
    }

    return null;
}

fn parameter_of_width(
    context: *const Context,
    function: View.Function,
    options: *const struct { position: u32, width: []const u8 },
) ?ParameterHeld {
    assert(function.view.span().end() <= context.source.len);
    assert(options.width.len > 0);

    var parameters = function.parameters();

    for (0..parameter_count_max) |index| {
        const parameter = parameters.next() orelse return null;
        if (index < options.position) continue;

        const span = parameter.type_span orelse return null;
        const written = scan.trim_ascii(context.span_text(span));
        if (!std.mem.eql(u8, written, options.width)) return null;

        const type_index = context.lexer_index_from(span.offset);
        if (type_index >= context.tokens.len) return null;

        const name_token = parameter.name orelse return null;
        const declaration_index = context.lexer_index_from(context.front_token(name_token).offset);
        if (declaration_index >= context.tokens.len) return null;

        return .{
            .binding = .{
                .index = declaration_index,
                .kind = .value,
                .name = context.front_text(name_token),
            },
            .type_index = type_index,
        };
    }

    return null;
}

fn lent_argument(context: *const Context, call: View.Call, name: []const u8) ?u32 {
    assert(call.view.category() == .call);
    assert(name.len > 0);

    var arguments = call.arguments();

    for (0..arguments.remaining) |position| {
        const argument = arguments.next() orelse return null;
        const text = context.span_text(argument.span());

        if (text.len != name.len + 1) continue;
        if (text[0] != '&') continue;
        if (std.mem.eql(u8, text[1..], name)) return @intCast(position);
    }

    return null;
}

fn takes_a_pointer(
    context: *const Context,
    call: View.Call,
    options: *const struct { position: u32, width: []const u8 },
) bool {
    assert(call.view.category() == .call);
    assert(options.width.len > 0);

    const named = call.name_token() orelse return false;
    const callee = context.front_text(named);
    const arguments = argument_count(call);
    const caller = context.function_at(call.view.span().offset) orelse return false;
    const resolved = callee_resolved(context, call, caller.index());
    var functions = context.nodes().nodes_of(&.{ .category = .function, .name = callee });

    assert(options.position < arguments);

    for (0..context.front.nodes_of(.function).len) |_| {
        const function = functions.next() orelse break;

        if (resolved) |node| {
            if (function.index() != node) continue;
        }

        const held = function.as_function() orelse continue;
        const parameters = held.parameters().count();

        const shift = receiver_shift(call, .{
            .arguments = arguments,
            .parameters = parameters,
        }) orelse continue;

        const position = options.position + shift;

        assert(position < parameters);

        if (points_at_the_width(context, held, &.{
            .position = position,
            .width = options.width,
        })) return true;
    }

    return false;
}

fn argument_count(call: View.Call) u32 {
    assert(call.view.category() == .call);

    var arguments = call.arguments();
    const bound = arguments.remaining;
    var count: u32 = 0;

    for (0..bound) |_| {
        _ = arguments.next() orelse break;
        count += 1;
    }

    assert(count <= bound);

    return count;
}

fn receiver_shift(call: View.Call, counts: struct { arguments: u32, parameters: u32 }) ?u32 {
    assert(call.view.category() == .call);
    assert(counts.parameters <= parameter_count_max);

    if (counts.parameters == counts.arguments) return 0;
    if (counts.parameters != counts.arguments + 1) return null;
    if (call.receiver() == null) return null;
    return 1;
}

fn points_at_the_width(
    context: *const Context,
    function: View.Function,
    options: *const struct { position: u32, width: []const u8 },
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(options.width.len > 0);

    var parameters = function.parameters();

    for (0..parameter_count_max) |index| {
        const parameter = parameters.next() orelse return false;
        if (index < options.position) continue;

        const span = parameter.type_span orelse return false;
        const written = scan.trim_ascii(context.span_text(span));

        for (pointer_prefixes) |prefix| {
            if (!std.mem.startsWith(u8, written, prefix)) continue;
            return std.mem.eql(u8, scan.trim_ascii(written[prefix.len..]), options.width);
        }

        return false;
    }

    return false;
}

fn converts_a_pointer(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (!std.mem.eql(u8, context.text(context.tokens[index]), pointer_width_name)) return false;
    if (index + 1 >= context.tokens.len) return false;
    if (!context.tokens[index + 1].is_punctuation(.paren_open)) return false;

    const tokens_end: u32 = @intCast(context.tokens.len);
    const limit = @min(index + 1 + types.function_type_scan_max, tokens_end);
    var depth: u32 = 0;

    assert(limit > index + 1);

    for (context.tokens[index + 1 .. limit]) |token| {
        if (token.is_punctuation(.paren_open)) {
            depth += 1;

            continue;
        }

        if (token.is_punctuation(.paren_close)) {
            assert(depth > 0);

            depth -= 1;

            if (depth == 0) return false;

            continue;
        }

        const text = context.text(token);
        if (std.mem.eql(u8, text, "&")) return true;
        if (std.mem.eql(u8, text, "^")) return true;
        if (scan.word_in(&pointer_argument_words, text)) return true;
    }

    return false;
}

fn lists_a_type(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const opener = types.enclosing_group_opener(context, index) orelse return false;
    const token = context.tokens[opener];

    assert(opener < index);

    if (token.kind != .block_start) {
        if (!std.mem.eql(u8, context.text(token), "{")) return false;
    }

    if (opener == 0) return false;
    return context.tokens[opener - 1].is_punctuation(.dot);
}

fn names_an_element(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index == 0) return false;

    const before = context.tokens[index - 1];

    assert(before.offset <= context.tokens[index].offset);

    if (before.is_punctuation(.bracket_close)) return true;
    if (before.is_punctuation(.less)) return true;
    if (std.mem.eql(u8, context.text(before), optional_marker)) return true;
    if (before.is_keyword(.constant)) return qualifies_a_slice(context, index - 1);
    if (before.is_punctuation(.comma)) return follows_a_type_argument(context, index - 1);
    return argues_a_container_type(context, index - 1);
}

fn follows_a_type_argument(context: *const Context, comma: u32) bool {
    assert(comma < context.tokens.len);
    assert(context.tokens[comma].is_punctuation(.comma));

    if (context.front.language == .rust) return opens_a_type_argument_list(context, comma);

    const opener = types.enclosing_group_opener(context, comma) orelse return false;

    return argues_a_container_type(context, opener);
}

fn opens_a_type_argument_list(context: *const Context, comma: u32) bool {
    assert(comma < context.tokens.len);

    const step_count: u32 = @min(comma, type_argument_scan_max);
    var angle_depth: u32 = 0;
    var group_depth: u32 = 0;

    for (0..step_count) |step| {
        const token = context.tokens[comma - 1 - @as(u32, @intCast(step))];

        if (token.closes_a_group_or_block()) {
            group_depth += 1;

            continue;
        }

        if (token.opens_a_group_or_block()) {
            if (group_depth == 0) return false;

            group_depth -= 1;

            continue;
        }

        if (group_depth > 0) continue;
        if (token.is_punctuation(.semicolon)) return false;

        if (token.is_punctuation(.greater)) {
            angle_depth += 1;

            continue;
        }

        if (!token.is_punctuation(.less)) continue;
        if (angle_depth == 0) return true;

        angle_depth -= 1;
    }

    return false;
}

fn qualifies_a_slice(context: *const Context, qualifier: u32) bool {
    assert(qualifier < context.tokens.len);
    assert(context.tokens[qualifier].is_keyword(.constant));

    if (qualifier == 0) return false;
    return context.tokens[qualifier - 1].is_punctuation(.bracket_close);
}

fn argues_a_container_type(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);

    if (!context.conventions.types_are_values) return false;
    if (open == 0) return false;
    if (!context.tokens[open].is_punctuation(.paren_open)) return false;

    const callee = context.tokens[open - 1];
    const name = context.text(callee);

    assert(callee.offset < context.tokens[open].offset);

    if (callee.kind != .identifier) return false;
    if (std.ascii.isUpper(name[0])) return true;
    if (std.mem.eql(u8, name, zig_vector_builtin)) return true;
    return scan.word_listed(context.conventions.allocation_methods, name);
}

fn declares_a_field(context: *const Context, cover: *StructCover, index: u32) bool {
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;
    if (context.function_at(offset) != null) return false;
    if (inside_a_tuple_struct(context, index)) return true;

    if (cover.state == .unbuilt) cover.build(context);
    if (cover.state == .built) return cover.covers(index);

    assert(cover.state == .overflowed);

    var structs = context.views(.@"struct");

    for (0..structs.remaining) |_| {
        const held = structs.next() orelse return false;
        const frame = Frame.of(context, held) orelse continue;
        if (!frame.covers(index)) continue;

        assert(frame.start <= index);

        return true;
    }

    return false;
}

fn inside_a_tuple_struct(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..tuple_struct_depth_max) |_| {
        const opener = types.enclosing_group_opener(context, cursor) orelse return false;
        const token = context.tokens[opener];

        assert(opener < cursor);

        if (token.is_punctuation(.paren_open)) {
            if (names_a_tuple_struct(context, opener)) return true;
        } else {
            if (!token.is_punctuation(.bracket_open)) return false;
        }

        cursor = opener;
    }

    return false;
}

fn names_a_tuple_struct(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    if (open < 2) return false;
    if (context.tokens[open - 1].kind != .identifier) return false;
    return context.tokens[open - 2].is_keyword(.@"struct");
}

fn dictated_by_a_signature(
    context: *const Context,
    hand_overs: *HandOvers,
    index: u32,
) bool {
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;

    assert(offset <= context.source.len);

    if (types.line_marks_a_boundary(context, offset)) return true;
    if (types.signature_marks_a_boundary(context, offset)) return true;
    if (types.nests_a_boundary(context, index)) return true;

    const function = support.signature_owner(context, offset) orelse return false;

    if (types.declares_without_a_body(context, offset)) return true;
    if (hand_overs.covers(context, function)) return true;
    return support.implements_a_trait(context, index);
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a zig file's own field stores its element width" {
    const source = "limbs: std.ArrayList(usize),\nunified: ?usize = 3,\n\n" ++
        "fn run(options: struct { count: ?usize = null }) void {\n" ++
        "    var first_index: ?usize = null;\n    first_index = options.count;\n}\n";

    try expect_count(.zig, source, 2);
}

test "a closure written in place as an argument takes the receiver's widths" {
    const source = "package main\n\nfunc run(items []Item) {\n" ++
        "\tsort.Slice(items, func(i, j int) bool { return items[i].key < items[j].key })\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a closure bound to a name and only called keeps its own widths" {
    const source = "package main\n\nfunc run() {\n" ++
        "\tnext := func(n int) int { return n }\n\tuse(next(4))\n}\n";

    try expect_count(.go, source, 2);
}

test "a procedure type named in a field is a type rather than a function handed over" {
    const source = "Reader_Fn :: proc(data: rawptr) -> int\n\n" ++
        "Reader :: struct {\n    reader_fn: Reader_Fn,\n}\n";

    try expect_count(.odin, source, 1);
}

test "an odin procedure without a body keeps the width its definition chose" {
    const declared = "offset_of_by_string :: proc($T: typeid, member: string) -> uintptr ---\n";
    const defined = "offset_of :: proc(member: string) -> uintptr {\n    return 0\n}\n";

    try testing.expect_quiet(@This(), .odin, declared);
    try expect_count(.odin, defined, 1);
}

test "a counter bounded by a length is quiet" {
    const source = "fn run(items: []u8) void {\n    var i: usize = 0;\n" ++
        "    while (i < items.len) : (i += 1) {\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a field the file indexes with keeps the language width" {
    const indexed = "struct Cursor {\n    position: usize,\n}\n\nimpl Cursor {\n" ++
        "    fn byte(&self, source: &[u8]) -> u8 {\n        source[self.position]\n    }\n}\n";

    const stored = "struct Table {\n    count: usize,\n}\n\nimpl Table {\n" ++
        "    fn grow(&mut self) {\n        self.count += 1;\n    }\n}\n";

    const bounded = "const NAME_LENGTH_MAX: usize = 31;\n\nfn short(name: &[u8]) -> bool {\n" ++
        "    name.len() <= NAME_LENGTH_MAX\n}\n";

    try testing.expect_quiet(@This(), .rust, indexed);
    try expect_count(.rust, stored, 1);
    try testing.expect_quiet(@This(), .rust, bounded);
}

test "a range of usize is the slice index" {
    const source = "struct Entry {\n    data: Range<usize>,\n}\n\n" ++
        "fn cut(source: &[u8], range: Range<usize>) -> &[u8] {\n    &source[range]\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a returned index keeps the language width" {
    const indexed = "fn skip(source: &[u8], position: usize) -> usize {\n" ++
        "    if source[position] == b' ' {\n        return position + 1;\n    }\n\n" ++
        "    position\n}\n";

    const counted = "fn spaces(source: &[u8]) -> usize {\n" ++
        "    let length = source.iter().filter(|byte| **byte == b' ').count();\n\n" ++
        "    length\n}\n";

    const wrapped = "fn tail(source: &[u8]) -> Option<usize> {\n    Some(source.len() - 1)\n}\n";
    const computed = "fn doubled(count: u32) -> usize {\n    count as usize * 2\n}\n";

    const field = "struct Cursor {\n    position: usize,\n}\n\nimpl Cursor {\n" ++
        "    fn position(&self) -> usize {\n        self.position\n    }\n\n" ++
        "    fn byte(&self, source: &[u8]) -> u8 {\n        source[self.position]\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, indexed);
    try testing.expect_quiet(@This(), .rust, counted);
    try testing.expect_quiet(@This(), .rust, wrapped);
    try expect_count(.rust, computed, 1);
    try testing.expect_quiet(@This(), .rust, field);
}

test "a counter bounded by a constant is reported" {
    const source = "fn run() void {\n    var i: usize = 0;\n" ++
        "                       while (i < 4) : (i += 1) {\n    }\n}\n";

    try expect_count(.zig, source, 1);
}

test "a completion parameter is quiet" {
    try testing.expect_quiet(@This(), .zig, "fn on_recv(result: RecvError!usize) void {\n}\n");
}

test "a completion return type is the authors choice" {
    try expect_count(.zig, "fn read() ReadError!usize {\n    return 0;\n}\n", 1);
}

test "an architecture dependent type is reported" {
    const source = "fn read() -> u32 {\n    let sector: usize = 0;\n    return 0;\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "usize") != null);
}

test "a signature width is the authors choice off a boundary" {
    const source = "fn read(sector: usize) -> usize {\n    return sector;\n}\n";
    const foreign = "extern \"C\" fn read(sector: usize) -> usize {\n    return sector;\n}\n";

    const implemented = "impl Index<usize> for Table {\n" ++
        "    fn index(&self, at: usize) -> usize {\n        at\n    }\n}\n";

    try expect_count(.rust, source, 2);
    try testing.expect_quiet(@This(), .rust, foreign);
    try testing.expect_quiet(@This(), .rust, implemented);
}

test "a zig line on a foreign boundary dictates its widths without a body" {
    const declared = "extern \"c\" fn memcpy(*anyopaque, *const anyopaque, usize) *anyopaque;\n";

    const pointer = "const Vtable = struct {\n" ++
        "    alloc: *const fn (*anyopaque, len: usize) callconv(.c) ?[*]u8,\n" ++
        "    count: usize,\n};\n";

    try testing.expect_quiet(@This(), .zig, declared);
    try expect_count(.zig, pointer, 1);
}

test "a name alone does not justify a width" {
    try expect_count(.rust, "fn read(count: usize) -> u32 {\n    return 0;\n}\n", 1);
}

test "an index use justifies a width for a local or a parameter" {
    const parameter = "fn read(items: &[u8], steps: usize) -> u8 {\n    items[steps]\n}\n";
    const local = "fn read(items: &[u8]) -> u8 {\n    let at: usize = 1;\n    items[at]\n}\n";

    try testing.expect_quiet(@This(), .rust, parameter);
    try testing.expect_quiet(@This(), .rust, local);
}

test "a stored width is reported whatever its name" {
    const source = "struct Table {\n    count: usize,\n    offsets: Vec<usize>,\n" ++
        "    lines: [usize; 4],\n}\n";

    try expect_count(.rust, source, 3);
    try expect_count(.zig, "const Table = struct {\n    count: usize,\n};\n", 1);
}

test "an element width in a local is quiet" {
    const source = "fn read() -> u32 {\n    let held: Option<usize> = None;\n    return 0;\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a later type argument in a local is an element width" {
    const quiet = "fn read() -> u32 {\n    let held: HashMap<String, usize> = HashMap::new();\n" ++
        "    let pairs = BTreeMap::<isize, isize>::new();\n    return 0;\n}\n";

    const reported = "struct Table {\n    counts: HashMap<String, usize>,\n}\n\n" ++
        "struct Counts(HashMap<(u32, bool), usize>);\n\n" ++
        "fn read() -> u32 {\n    let pair: (u32, usize) = (0, 0);\n    return 0;\n}\n";

    try testing.expect_quiet(@This(), .rust, quiet);
    try expect_count(.rust, reported, 3);
}

test "a rust tuple struct's field stores its element width" {
    const source = "struct Offsets(Vec<usize>);\n\nstruct Lines(pub [usize; 4], u32);\n";

    try expect_count(.rust, source, 2);
}

test "a zig later type constructor argument in a local is an element width" {
    const source = "fn read() void {\n    var seen: std.AutoHashMap(u32, usize) = undefined;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig element width in a local is quiet" {
    const source = "fn read(items: []const u8, arena: Allocator) !void {\n" ++
        "    var dot: ?usize = null;\n    var stack: std.ArrayList(usize) = .empty;\n" ++
        "    const found = try arena.alloc(usize, items.len);\n" ++
        "    const widths: []const usize = &.{1};\n}\n";

    const drawn = "fn read(prng: *PRNG) void {\n    const chosen = prng.int(usize);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
    try expect_count(.zig, drawn, 1);
}

test "a zig pointer to an index keeps the language width" {
    const indexed = "fn read(text: []const u8, cursor: *usize) u8 {\n" ++
        "    return text[cursor.*];\n}\n";

    const counted = "fn bump(count: *usize) void {\n    count.* += 1;\n}\n";

    try testing.expect_quiet(@This(), .zig, indexed);
    try expect_count(.zig, counted, 1);
}

test "a zig field read through a receiver at a range start or a comparison keeps its width" {
    const source = "const Cursor = struct {\n    text: []const u8,\n    start: usize = 0,\n" ++
        "    end: usize = 0,\n    count: usize = 0,\n\n" ++
        "    fn rest(cursor: *Cursor) []const u8 {\n        cursor.count += 1;\n" ++
        "        return cursor.text[cursor.start..];\n    }\n\n" ++
        "    fn done(cursor: *const Cursor) bool {\n" ++
        "        return cursor.text.len <= cursor.end;\n    }\n};\n";

    const deref = "fn take(text: []const u8, start: usize, end: *usize) []const u8 {\n" ++
        "    return text[start..end.*];\n}\n";

    try expect_count(.zig, source, 1);
    try testing.expect_quiet(@This(), .zig, deref);
}

test "a zig local lent to a parameter the file declares takes the callee's width" {
    const declared = "fn fill(out: *usize) void {\n    out.* = 4;\n}\n\nfn run() void {\n" ++
        "    var len: usize = 0;\n    fill(&len);\n}\n";

    const foreign = "export fn fill(out: *usize) void {\n    out.* = 4;\n}\n\nfn run() void {\n" ++
        "    var len: usize = 0;\n    fill(&len);\n}\n";

    const method = "const Box = struct {\n    fn fill(box: *Box, out: *usize) void {\n" ++
        "        _ = box;\n        out.* = 4;\n    }\n};\n\nfn run(box: *Box) void {\n" ++
        "    var len: usize = 0;\n    box.fill(&len);\n}\n";

    const generic = "fn fill(out: anytype) void {\n    out.* = 4;\n}\n\nfn run() void {\n" ++
        "    var len: usize = 0;\n    fill(&len);\n}\n";

    const elsewhere = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    var len: usize = 0;\n    std.mem.doNotOptimizeAway(&len);\n}\n";

    try expect_count(.zig, declared, 1);
    try testing.expect_quiet(@This(), .zig, foreign);
    try expect_count(.zig, method, 1);
    try expect_count(.zig, generic, 1);
    try expect_count(.zig, elsewhere, 1);
}

test "a function handed to a vtable takes the vtable's widths" {
    const source = "fn reader(held: *Held) Reader {\n" ++
        "    return .{ .vtable = &.{ .stream = stream } };\n}\n\n" ++
        "fn stream(held: *Reader, length: usize) StreamError!usize {\n    return length;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a container function a nested prong hands over takes the widths it fills" {
    const returned = "const Parser = struct {\n" ++
        "    fn seek(parser: *Parser, offset: isize) void {\n        _ = parser;\n" ++
        "        _ = offset;\n    }\n};\n\nfn pick(state: State, byte: u8) Seek {\n" ++
        "    return switch (state) {\n        .begin => switch (byte) {\n" ++
        "            ' ' => Parser.seek,\n            else => Parser.seek,\n        },\n" ++
        "    };\n}\n";

    const aliased = "const Parser = struct {\n" ++
        "    fn seek(parser: *Parser, offset: isize) void {\n        _ = parser;\n" ++
        "        _ = offset;\n    }\n};\n\nfn pick(state: State, byte: u8) void {\n" ++
        "    const chosen = switch (state) {\n        .begin => switch (byte) {\n" ++
        "            ' ' => Parser.seek,\n            else => Parser.seek,\n        },\n" ++
        "    };\n    _ = chosen;\n}\n";

    try testing.expect_quiet(@This(), .zig, returned);
    try expect_count(.zig, aliased, 1);
}

test "a go conversion is a cast" {
    const source = "package fixture\n\nfunc take(value int32) int32 {\n" ++
        "\treturn int32(int(value))\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a closure parameter is reported" {
    try expect_count(.rust, "fn read() -> u32 {\n    let f = |x: usize| x;\n    return 0;\n}\n", 1);
}

test "a cast to a width is exempt" {
    const source = "fn read(sector: u32) -> u32 {\n    let value = sector as usize;\n" ++
        "return 0;\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a sized type is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn read(count: u32) -> u32 {\n    return 0;\n}\n");
}

test "the type argument of a type query measures the target rather than storing a width" {
    const query = "pub fn e() u32 {\n" ++
        "    return @sizeOf(usize) + @alignOf(isize) + @bitSizeOf(usize);\n}\n";

    const nested = "const Header = struct {\n    data: [*]u8 align(@alignOf(usize)),\n};\n\n" ++
        "pub fn f() u32 {\n    return @sizeOf([4]usize) + @sizeOf(?usize);\n}\n";

    const named = "pub fn n() []const u8 {\n    _ = @typeInfo(isize);\n\n" ++
        "    return @typeName(usize);\n}\n";

    const odin = "f :: proc() -> int {\n\treturn size_of(int) + align_of(uintptr)\n}\n";

    const generic = "pub fn r(prng: std.Random) u32 {\n" ++
        "    return @intCast(prng.int(usize) % 7);\n}\n";

    try testing.expect_quiet(@This(), .zig, query);
    try testing.expect_quiet(@This(), .zig, nested);
    try testing.expect_quiet(@This(), .zig, named);
    try expect_count(.odin, odin, 1);
    try expect_count(.zig, generic, 1);
}

test "the type argument of an atomic builtin is the width its pointer operand stores" {
    const source = "var shared: usize = 0;\nvar slot: ?*usize = null;\n\nfn bump() void {\n" ++
        "    _ = @atomicRmw(usize, &shared, .Add, 1, .monotonic);\n" ++
        "    @atomicStore(usize, &shared, 0, .release);\n" ++
        "    _ = @cmpxchgStrong(usize, &shared, 0, 1, .seq_cst, .seq_cst);\n" ++
        "    _ = @cmpxchgWeak(usize, &shared, 0, 1, .seq_cst, .seq_cst);\n" ++
        "    _ = @atomicLoad(usize, &shared, .acquire);\n" ++
        "    _ = @atomicLoad(?*usize, &slot, .acquire);\n}\n\ncomptime {\n    _ = &bump;\n}\n";

    const generic = "var shared: u32 = 0;\n\nfn bump(prng: std.Random) void {\n" ++
        "    _ = @atomicRmw(u32, &shared, .Add, @intCast(prng.int(usize)), .monotonic);\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 1, 13 }, .{ 2, 13 } });
    try testing.expect_anchors(@This(), .zig, generic, &.{.{ 4, 58 }});
}

test "a zig return that hands back a slice length keeps the language's width" {
    const sources = [_][]const u8{
        "pub fn a(items: []const u8) usize {\n    return items.len;\n}\n",
        "pub fn a(items: []const u8) usize {\n    const n = items.len;\n\n    return n;\n}\n",
        "pub fn a(items: []const u8) usize {\n    return items.len + 1;\n}\n",
        "const List = struct {\n    items: []const u8,\n\n" ++
            "    fn count(self: List) usize {\n        return self.items.len;\n    }\n};\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(@This(), .zig, source);
    }

    const scaled = "pub fn a(items: []const u8) usize {\n    return items.len * 2;\n}\n";
    const stored = "pub fn a(list: List) usize {\n    return list.capacity;\n}\n";

    try expect_count(.zig, scaled, 1);
    try expect_count(.zig, stored, 1);
}

test "a field and a local of the same name do not justify each other" {
    const field_vs_local = "const S = struct {\n    count: usize,\n};\n\n" ++
        "fn g(count: u32, items: []u8) []u8 {\n    return items[0..count];\n}\n";

    const local_vs_field = "fn f(count: usize, row: anytype, items: []u8) u8 {\n" ++
        "    _ = count;\n    return items[row.count];\n}\n";

    const shadowed = "fn f(count: usize, items: []u8) u8 {\n    _ = count;\n    {\n" ++
        "        const count: u32 = 0;\n        return items[count];\n    }\n}\n";

    try expect_count(.zig, field_vs_local, 1);
    try expect_count(.zig, local_vs_field, 1);
    try expect_count(.zig, shadowed, 1);
}

test "an array type length is no subscript" {
    const source = "const count_max: usize = 8;\nconst T = struct {\n" ++
        "    rows: [count_max]u32,\n};\n";

    try expect_count(.zig, source, 1);
}

test "a wrapped zig foreign signature or extern struct is at the boundary" {
    const extern_fn = "extern \"c\" fn send(\n    data: *const u8,\n" ++
        "    size: usize,\n) u32;\n";

    const export_fn = "export fn send(\n    size: usize,\n) void {\n    _ = size;\n}\n";

    const function_pointer = "const Vtable = struct {\n    alloc: *const fn (\n" ++
        "        ctx: *anyopaque,\n        len: usize,\n    ) callconv(.c) ?[*]u8,\n" ++
        "    count: usize,\n};\n";

    const extern_struct = "const Header = extern struct {\n    count: usize,\n};\n";

    try testing.expect_quiet(@This(), .zig, extern_fn);
    try testing.expect_quiet(@This(), .zig, export_fn);
    try expect_count(.zig, function_pointer, 1);
    try testing.expect_quiet(@This(), .zig, extern_struct);
}

test "a zig return with an error, literal, or range capture keeps its index width" {
    const error_exit = "fn f(a: []const u8) !usize {\n" ++
        "    if (a.len == 0) return error.Empty;\n    return a.len;\n}\n";

    const zero_exit = "fn f(a: []const u8) usize {\n" ++
        "    if (a.len == 0) return 0;\n    return a.len;\n}\n";

    const range_capture = "fn f(a: []const u8) !usize {\n    for (a, 0..) |byte, index| {\n" ++
        "        if (byte == 0) return index;\n    }\n    return error.NotFound;\n}\n";

    const element_capture = "fn f(a: []const u8) !usize {\n    for (a, 0..) |byte, index| {\n" ++
        "        _ = index;\n        return byte;\n    }\n    return error.NotFound;\n}\n";

    try testing.expect_quiet(@This(), .zig, error_exit);
    try testing.expect_quiet(@This(), .zig, zero_exit);
    try testing.expect_quiet(@This(), .zig, range_capture);
    try expect_count(.zig, element_capture, 1);
}

test "a slice sentinel or arithmetic bound keeps its index width" {
    const sentinel = "fn f(a: []const u8, n: usize) []const u8 {\n" ++
        "    return a[0..n :0];\n}\n";

    const arithmetic = "fn f(a: []const u8, n: usize) []const u8 {\n" ++
        "    return a[1..n + 1];\n}\n";

    try testing.expect_quiet(@This(), .zig, sentinel);
    try testing.expect_quiet(@This(), .zig, arithmetic);
}

test "a zig enum variant named usize or isize is no type while a backing type reports" {
    const variants = "const Kind = enum {\n    u8,\n    usize,\n    isize,\n};\n";
    const backing = "const Kind = enum(usize) {\n    a,\n};\n";

    try testing.expect_quiet(@This(), .zig, variants);
    try expect_count(.zig, backing, 1);
}

test "std.math.maxInt and minInt query the type width" {
    const quiet = "fn bounds() void {\n    _ = std.math.maxInt(usize);\n" ++
        "    _ = std.math.minInt(isize);\n}\n";

    const drawn = "fn draw(prng: *PRNG) usize {\n    return prng.int(usize);\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, drawn, 2);
}

test "an untyped binding initialized with @as reports like an annotated one" {
    const local = "fn f() void {\n    var i = @as(usize, 0);\n    _ = i;\n}\n";
    const file_const = "const count_max = @as(usize, 4);\n";
    const indexed = "fn f(items: []const u8) u8 {\n    var i = @as(usize, 0);\n" ++
        "    return items[i];\n}\n";
    const call_argument = "fn f(a: u32) void {\n    g(@as(usize, a));\n}\n";

    try expect_count(.zig, local, 1);
    try expect_count(.zig, file_const, 1);
    try testing.expect_quiet(@This(), .zig, indexed);
    try testing.expect_quiet(@This(), .zig, call_argument);
}

test "a zig value passed to an exempt parameter in the same file keeps its width" {
    const exempt_method = "const List = struct {\n    items: []const u8,\n\n" ++
        "    fn get(list: List, at: usize) u8 {\n        return list.items[at];\n    }\n};\n\n" ++
        "fn f(list: List, index: usize) u8 {\n    return list.get(index);\n}\n";

    const non_exempt_method = "const List = struct {\n" ++
        "    fn record(list: List, count: usize) void {\n" ++
        "        _ = list;\n        _ = count;\n    }\n};\n\n" ++
        "fn f(list: List, count: usize) void {\n    list.record(count);\n}\n";

    try testing.expect_quiet(@This(), .zig, exempt_method);
    try expect_count(.zig, non_exempt_method, 2);
}

test "same-file aliases of std.math.maxInt and minInt query the type width" {
    const quiet =
        \\const std = @import("std");
        \\const math = std.math;
        \\const m = std.math;
        \\const maxInt = std.math.maxInt;
        \\const minInt = math.minInt;
        \\const max_alias = maxInt;
        \\const min_alias = m.minInt;
        \\fn bounds() void {
        \\    const local_max = std.math.maxInt;
        \\    _ = maxInt(usize);
        \\    _ = minInt(isize);
        \\    _ = max_alias(usize);
        \\    _ = min_alias(isize);
        \\    _ = local_max(usize);
        \\    _ = m.maxInt(usize);
        \\}
        \\
    ;

    const local_fn =
        \\fn maxInt(comptime T: type) u32 {
        \\    _ = T;
        \\    return 0;
        \\}
        \\fn bounds() void {
        \\    _ = maxInt(usize);
        \\}
        \\
    ;

    const other_alias =
        \\const other = @import("other.zig");
        \\const maxInt = other.maxInt;
        \\fn bounds() void {
        \\    _ = maxInt(usize);
        \\}
        \\
    ;

    const shadowed =
        \\const std = @import("std");
        \\const maxInt = std.math.maxInt;
        \\fn bounds(maxInt: anytype) void {
        \\    _ = maxInt(usize);
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, local_fn, 1);
    try expect_count(.zig, other_alias, 1);
    try expect_count(.zig, shadowed, 1);
}

test "a zig @Vector element width is quiet outside fields and reports in fields" {
    const quiet =
        \\const V = @Vector(4, usize);
        \\
        \\fn run(xs: @Vector(4, usize), set: anytype) @Vector(4, usize) {
        \\    var v: @Vector(4, usize) = @splat(0);
        \\    const cast = @as(@Vector(4, usize), set.ints);
        \\    _ = .{ &v, cast };
        \\    return xs;
        \\}
        \\
    ;

    const struct_field =
        \\const Holder = struct {
        \\    values: @Vector(4, usize),
        \\};
        \\
    ;

    const file_field =
        \\values: @Vector(4, usize),
        \\
    ;

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, struct_field, 1);
    try expect_count(.zig, file_field, 1);
}

test "a go parameter used as an index or slice bound or compared to len is quiet" {
    const indexed =
        \\package main
        \\
        \\func a(items []byte, i int) byte {
        \\    return items[i]
        \\}
        \\
        \\func slice_bounds(items []byte, start int, end int) []byte {
        \\    return items[start:end]
        \\}
        \\
        \\func grouped(items []byte, start, end int) []byte {
        \\    return items[start:end]
        \\}
        \\
        \\func bounded(items []byte, n int) bool {
        \\    return n < len(items)
        \\}
        \\
        \\type Chars struct {
        \\    slice []rune
        \\}
        \\
        \\func (chars *Chars) Get(i int) rune {
        \\    return chars.slice[i]
        \\}
        \\
    ;

    const unindexed =
        \\package main
        \\
        \\func a(items []byte, count int) byte {
        \\    return items[0]
        \\}
        \\
        \\func local_struct() {
        \\    type Local struct {
        \\        count int
        \\    }
        \\    _ = Local{}
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .go, indexed);
    try expect_count(.go, unindexed, 2);
}

test "an odin typed constant reports unless the file indexes with it" {
    const reported =
        \\package main
        \\
        \\LIMIT_TYPED : int : 10
        \\OTHER: uint : 3
        \\
        \\work :: proc() -> int {
        \\    LOCAL_CONST : int : 5
        \\    return LOCAL_CONST
        \\}
        \\
    ;

    const indexed =
        \\package main
        \\
        \\LIMIT_TYPED : int : 10
        \\
        \\pick :: proc(items: []u8) -> u8 {
        \\    LOCAL_CONST : int : 5
        \\    return items[LIMIT_TYPED] + items[LOCAL_CONST]
        \\}
        \\
    ;

    try expect_count(.odin, reported, 4);
    try testing.expect_quiet(@This(), .odin, indexed);
}

test "a rust binding typed by a usize or isize literal suffix reports unless indexed" {
    const reported =
        \\fn run() {
        \\    let m = 3usize;
        \\    let k = -3_isize;
        \\    let mut count = 0usize;
        \\    let _ = (m, k, count);
        \\}
        \\
    ;

    const quiet =
        \\fn run(items: &[u8]) -> u8 {
        \\    let idx = 0usize;
        \\    let mut i = 0usize;
        \\    while i < items.len() {
        \\        i += 1usize;
        \\    }
        \\    take(3usize);
        \\    if items.len() > 2usize {
        \\        return items[idx];
        \\    }
        \\    0
        \\}
        \\
    ;

    const annotated =
        \\fn run() {
        \\    let n: usize = 0usize;
        \\    let _ = n;
        \\}
        \\
    ;

    try expect_count(.rust, reported, 3);
    try testing.expect_quiet(@This(), .rust, quiet);
    try expect_count(.rust, annotated, 1);
}

test "c integer and float widths report off a foreign boundary and stay quiet on one" {
    const zig_reported =
        \\const Row = struct {
        \\    a: c_int,
        \\    b: c_ulonglong,
        \\};
        \\pub fn a(
        \\    n: c_long,
        \\    s: c_short,
        \\    u: c_ushort,
        \\    ll: c_longlong,
        \\    ch: c_char,
        \\    ld: c_longdouble,
        \\) c_long {
        \\    _ = .{ s, u, ll, ch, ld };
        \\    return n;
        \\}
        \\
    ;

    const zig_quiet =
        \\const Header = extern struct {
        \\    a: c_int,
        \\    b: c_ulonglong,
        \\};
        \\extern "c" fn a(n: c_long) c_long;
        \\pub fn b(n: c_long) callconv(.c) c_long {
        \\    return n;
        \\}
        \\
    ;

    const rust_reported =
        \\use libc::size_t;
        \\struct Row {
        \\    a: c_int,
        \\    b: c_ulong,
        \\    c: libc::size_t,
        \\}
        \\pub fn a(n: c_long) -> c_long {
        \\    n
        \\}
        \\
    ;

    const rust_quiet =
        \\use std::ffi::c_long;
        \\extern "C" {
        \\    fn ext(n: c_long, sz: libc::size_t) -> c_int;
        \\}
        \\pub extern "C" fn a(n: c_long) -> c_long {
        \\    n
        \\}
        \\fn local_var() -> u32 {
        \\    let c_int = 1u32;
        \\    c_int
        \\}
        \\
    ;

    const odin_reported =
        \\package main
        \\
        \\import "core:c"
        \\
        \\Row :: struct {
        \\    sz: c.size_t,
        \\    n: c.int,
        \\}
        \\
        \\a :: proc(n: c.long) -> c.long {
        \\    return n
        \\}
        \\
    ;

    const odin_quiet =
        \\package main
        \\
        \\import "core:c"
        \\
        \\foreign lib {
        \\    ext :: proc(n: c.long, sz: c.size_t) -> c.int ---
        \\}
        \\
        \\a :: proc "c" (n: c.long) -> c.long {
        \\    return n
        \\}
        \\
    ;

    const go_reported =
        \\package main
        \\
        \\import "C"
        \\
        \\type Row struct {
        \\    sz C.size_t
        \\    n C.int
        \\}
        \\
        \\func a(n C.long) C.long {
        \\    return n
        \\}
        \\
    ;

    const go_quiet =
        \\package main
        \\
        \\import "C"
        \\
        \\func a(x int32) int32 {
        \\    return int32(C.long(x))
        \\}
        \\
    ;

    try expect_count(.zig, zig_reported, 9);
    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try expect_count(.rust, rust_reported, 5);
    try testing.expect_quiet(@This(), .rust, rust_quiet);
    try expect_count(.odin, odin_reported, 4);
    try testing.expect_quiet(@This(), .odin, odin_quiet);
    try expect_count(.go, go_reported, 4);
    try testing.expect_quiet(@This(), .go, go_quiet);
}

test "a returned name is the binding it reads" {
    const source =
        \\fn sibling(a: []const u8, b: []const u32) usize {
        \\    for (a, 0..) |_, index| {
        \\        _ = index;
        \\    }
        \\
        \\    for (b) |index| {
        \\        if (index > 4) return index;
        \\    }
        \\
        \\    return a.len;
        \\}
        \\
        \\fn later(a: []const u8, b: u32) usize {
        \\    for (a, 0..) |byte, index| {
        \\        if (byte == 0) return index;
        \\    }
        \\
        \\    const index = b * 3;
        \\
        \\    return index;
        \\}
        \\
        \\fn ranged(a: []const u8) usize {
        \\    for (a, 0..) |byte, index| {
        \\        if (byte == 0) return index;
        \\    }
        \\
        \\    return a.len;
        \\}
        \\
        \\fn measured(a: []const u8, b: u32) usize {
        \\    if (b > 1) {
        \\        const count = a.len;
        \\        _ = count;
        \\    }
        \\
        \\    const count = b * 3;
        \\
        \\    return count;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 1, 43 }, .{ 13, 33 }, .{ 31, 36 } });
}

test "a value handed on is read by the callee the call resolves to" {
    const holders =
        \\const Alpha = struct {
        \\    items: []const u8,
        \\
        \\    fn get(alpha: Alpha, at: usize) u8 {
        \\        return alpha.items[at];
        \\    }
        \\};
        \\
        \\const Beta = struct {
        \\    total: u32,
        \\
        \\    fn get(beta: Beta, count: usize) u32 {
        \\        return beta.total + @as(u32, @intCast(count));
        \\    }
        \\};
        \\
        \\
    ;

    const passed = holders ++
        \\fn via_beta(beta: Beta, amount: usize) u32 {
        \\    return beta.get(amount);
        \\}
        \\
        \\fn via_alpha(alpha: Alpha, slot: usize) u8 {
        \\    return alpha.get(slot);
        \\}
        \\
    ;

    const chained = holders ++
        \\fn outer(alpha: Alpha, index: usize) u8 {
        \\    return middle(alpha, index);
        \\}
        \\
        \\fn middle(alpha: Alpha, at: usize) u8 {
        \\    return alpha.get(at);
        \\}
        \\
        \\fn first(count: usize) void {
        \\    second(count);
        \\}
        \\
        \\fn second(count: usize) void {
        \\    first(count);
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, passed, &.{ .{ 12, 31 }, .{ 17, 33 } });

    try testing.expect_anchors(@This(), .zig, chained, &.{
        .{ 12, 31 },
        .{ 25, 17 },
        .{ 29, 18 },
    });
}

test "an odin C width is read through the name the import binds" {
    const aliased = "package p\n\nimport cc \"core:c\"\n\n" ++
        "add :: proc(n: cc.long, m: cc.int) -> cc.size_t {\n    return 0\n}\n";

    const foreign = "package p\n\nimport c \"vendor:color\"\n\n" ++
        "add :: proc(n: c.long) -> i32 {\n    return 0\n}\n";

    try testing.expect_anchors(@This(), .odin, aliased, &.{ .{ 5, 16 }, .{ 5, 28 }, .{ 5, 39 } });
    try testing.expect_quiet(@This(), .odin, foreign);
}

test "a foreign convention in one parameter dictates that parameter alone" {
    const wrapped =
        \\pub inline fn map_async(
        \\    offset: usize,
        \\    comptime callback: fn (count: usize) callconv(.c) void,
        \\) usize {
        \\    callback(offset);
        \\    return 0;
        \\}
        \\
    ;

    const inline_form =
        \\fn map(size: usize, callback: *const fn (count: usize) callconv(.c) void) void {
        \\    callback(size);
        \\}
        \\
    ;

    const own =
        \\fn handle(
        \\    count: usize,
        \\    callback: *const fn () void,
        \\) callconv(.c) usize {
        \\    callback();
        \\    return count;
        \\}
        \\
    ;

    const odin = "package p\n\nfill :: proc(size: int, call: proc \"c\" (count: int)) {\n}\n";
    const rust = "fn map(size: usize, call: extern \"C\" fn(usize)) {\n    call(size);\n}\n";

    try testing.expect_anchors(@This(), .zig, wrapped, &.{ .{ 2, 13 }, .{ 4, 3 } });
    try testing.expect_anchors(@This(), .zig, inline_form, &.{.{ 1, 14 }});
    try testing.expect_quiet(@This(), .zig, own);
    try testing.expect_anchors(@This(), .odin, odin, &.{.{ 3, 20 }});
    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 1, 14 }});
}

test "an odin declaration named int or uint is no sized type" {
    const source =
        \\package p
        \\
        \\Pair :: struct {
        \\    int: f32,
        \\    uint, uintptr: f32,
        \\}
        \\
        \\modf :: proc "contextless" (x: f32) -> (int: f32, frac: f32) {
        \\    return x, x
        \\}
        \\
        \\grouped :: proc(x: f32) -> (uint, int: f32) {
        \\    uint = x
        \\    int = x
        \\    return
        \\}
        \\
        \\listed :: proc(int, uint: f32) -> f32 {
        \\    return int + uint
        \\}
        \\
        \\local :: proc() -> f32 {
        \\    int: f32 = 2
        \\    uint, uintptr := f32(1), f32(2)
        \\    return int + uint + uintptr
        \\}
        \\
        \\counted :: proc() -> f32 {
        \\    total: f32
        \\
        \\    for int in 0 ..< 3 {
        \\        total += f32(int)
        \\    }
        \\
        \\    return total
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .odin, source);
}

test "an odin result typed int or uint still reports" {
    const source =
        \\package p
        \\
        \\unnamed :: proc(x: f32) -> (int, uint) {
        \\    return 1, 2
        \\}
        \\
        \\typed :: proc(x: f32) -> (a: int, b: uint) {
        \\    return 1, 2
        \\}
        \\
        \\before :: proc() -> i32 {
        \\    held: int = 4
        \\    return i32(held)
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .odin, source, &.{
        .{ 3, 29 },
        .{ 3, 34 },
        .{ 7, 30 },
        .{ 7, 38 },
        .{ 12, 11 },
    });
}
