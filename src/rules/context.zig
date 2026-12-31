const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const classify = @import("classify.zig");
const memory = @import("memory.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const BindingFacts = @import("binding_facts.zig");
const BindingWrites = @import("binding_writes.zig");
const BindingsWithin = @import("bindings_within.zig");
const CallbackNames = @import("callback_names.zig");
const Category = scylla.View.Category;
const Conventions = @import("../linter.zig").Conventions;
const DiscardReads = @import("discard_reads.zig");
const DivisionNames = @import("control.zig").DivisionNames;
const DomainIndex = @import("../linter.zig").DomainIndex;
const Enclosures = @import("enclosures.zig");
const FailureSpans = memory.FailureSpans;
const FieldTypes = memory.FieldTypes;
const Frames = @import("frames.zig");
const Front = scylla.Front;
const FunctionEffects = @import("function_effects.zig");
const GoLists = @import("go_lists.zig");
const Grammar = @import("../linter.zig").Grammar;
const ImportedNames = @import("imported_names.zig");
const Imports = @import("../linter.zig").Imports;
const Index = scylla.LineIndex;
const Indexes = @import("indexes.zig");
const MacroOpeners = @import("macro_openers.zig");
const NameChains = @import("name_chains.zig");
const NameLists = @import("name_lists.zig");
const NameMentions = @import("name_mentions.zig");
const NameTokens = @import("name_tokens.zig");
const NameUses = @import("name_uses.zig");
const NamedNodes = @import("../linter.zig").NamedNodes;
const NamedTokens = @import("named_tokens.zig");
const NestingLevels = @import("nesting_levels.zig");
const Overrides = @import("overrides.zig");
const Pairs = scylla.Brackets;
const ParsedEnums = @import("parsed_enums.zig");
const Positions = @import("../linter.zig").NamePostings.Positions;
const PythonTargets = @import("python_targets.zig");
const Registry = scylla.rule.Registry;
const RelatedManagers = memory.RelatedManagers;
const ReturnedNames = @import("shape.zig").ReturnedNames;
const ScopeNodes = @import("scope_nodes.zig");
const Settings = @import("../linter.zig").Settings;
const Span = scylla.Span;
const StandingChecks = @import("control.zig").StandingChecks;
const Subscripts = @import("subscripts.zig");
const Tables = scylla.Calls;
const Token = scylla.Token;
const TokenIndex = scylla.TokenIndex;
const TypeMemo = @import("type_memo.zig");
const ValueLists = @import("value_lists.zig");
const View = scylla.View;

code_tokens: []const Token,
conventions: *const Conventions,
domain_index: ?*DomainIndex = null,
enclosures: *const Enclosures,
expectation_aliases: *classify.ExpectationAliases,
frames: ?*Frames = null,
front: *const Front,
function_effects: ?*FunctionEffects = null,
grammar: *const Grammar,
imports: ?*Imports = null,
indexes: ?*Indexes = null,
lines: *const Index,
macro_openers: *const MacroOpeners,
named_nodes: ?*NamedNodes = null,
nesting_levels: ?*NestingLevels = null,
pairs: *const Pairs,
path: []const u8,
registry: *const Registry,
settings: *const Settings,
source: []const u8,
tables: *const Tables,
token_index: *const TokenIndex,
tokens: []const Token,

const Context = @This();

pub const Views = struct {
    front: *const Front,
    positions: []const u32,
    remaining: u32,

    pub fn next(iterator: *Views) ?View {
        assert(iterator.remaining <= iterator.positions.len);

        if (iterator.remaining == 0) return null;

        const position = iterator.positions[iterator.positions.len - iterator.remaining];

        iterator.remaining -= 1;

        return iterator.front.view(position).?;
    }
};

pub const TokenRange = struct {
    end: u32,
    start: u32,
};

pub const callable_categories = [_]Category{ .function, .lambda };
const export_word = "export";
const public_word = "pub";
pub const path_separator = "::";
const significant_lookbehind_max: u32 = 256;
const function_slot = Enclosures.slot_of(.function).?;
const lambda_slot = Enclosures.slot_of(.lambda).?;

pub fn of_file(context: *const Context, file: *const Imports.File) Context {
    assert(file.path.len > 0);
    assert(file.front.node_count() > 0);

    var opened = context.*;

    opened.code_tokens = file.code_tokens;
    opened.domain_index = file.domain_index;
    opened.front = file.front;
    opened.indexes = null;
    opened.named_nodes = file.named_nodes;
    opened.pairs = file.pairs;
    opened.path = file.path;
    opened.source = file.source;
    opened.token_index = file.token_index;
    opened.tokens = file.front.tokens();

    return opened;
}

pub fn view(context: *const Context, node: u32) View {
    assert(node < context.front.node_count());

    const held = context.front.view(node).?;

    assert(held.index() == node);

    return held;
}

pub fn views(context: *const Context, category: Category) Views {
    assert(category != .other);

    const positions = context.front.nodes_of(category);

    assert(positions.len <= context.front.node_count());

    return .{
        .front = context.front,
        .positions = positions,
        .remaining = @intCast(positions.len),
    };
}

pub fn view_at(context: *const Context, category: Category, offset: u32) ?View {
    assert(category != .other);
    assert(offset <= context.source.len);

    return context.front.view_at(category, offset);
}

pub fn bindings_within(context: *const Context, name: []const u8, span: Span) BindingsWithin {
    assert(name.len > 0);
    assert(span.end() <= context.source.len);

    return .of(context, name, span);
}

pub fn branch_first(context: *const Context, branch: View) View {
    assert(branch.category() == .branch);
    assert(branch.index() < context.front.node_count());

    return context.enclosures.branch_first(context.front, branch);
}

pub fn callbacks(context: *const Context) *const CallbackNames {
    assert(context.source.len <= std.math.maxInt(u32));

    const held = &context.indexes.?.callback_names;

    held.ensure(context);

    return held;
}

pub fn discard_reads_of(context: *const Context) *const DiscardReads {
    assert(context.front.language == .python);

    const held = &context.indexes.?.discard_reads;

    held.ensure(context.front);

    return held;
}

pub fn division_names(context: *const Context) *DivisionNames {
    assert(context.source.len <= std.math.maxInt(u32));

    const held = &context.indexes.?.division_names;

    held.ensure(context);

    return held;
}

pub fn failure_spans(context: *const Context) *FailureSpans {
    assert(context.source.len <= std.math.maxInt(u32));

    const held = &context.indexes.?.failure_spans;

    held.clear();

    return held;
}

pub fn facts_of(context: *const Context, binding: u32) BindingFacts.Facts {
    assert(binding < context.front.bindings().count());

    const held = &context.indexes.?.binding_facts;

    held.ensure(context.front);

    return held.of(binding);
}

pub fn facts_named(context: *const Context, name: []const u8) BindingFacts.Named {
    assert(name.len > 0);

    const held = &context.indexes.?.binding_facts;

    held.ensure(context.front);

    return held.named(name);
}

pub fn field_types(context: *const Context, name: []const u8) FieldTypes.Row {
    assert(context.front.language == .zig);
    assert(name.len > 0);

    return context.indexes.?.field_types.of(context, name);
}

pub fn go_lists(context: *const Context) ?*GoLists {
    assert(context.front.language == .go);
    assert(context.source.len <= std.math.maxInt(u32));

    const indexes = context.indexes orelse return null;

    return &indexes.go_lists;
}

pub fn identifiers(context: *const Context, name: []const u8, span: Span) NamedTokens.Tokens {
    assert(name.len > 0);
    assert(span.end() <= context.source.len);

    const held = &context.indexes.?.named_tokens;

    held.ensure(context);

    return held.identifiers(context, .{ .name = name, .range = context.range_of(span) });
}

pub fn identifiers_named(context: *const Context, name: []const u8) NamedTokens.Tokens {
    assert(name.len > 0);
    assert(context.source.len <= std.math.maxInt(u32));

    return context.identifiers(name, .{ .length = @intCast(context.source.len), .offset = 0 });
}

pub fn interpolations(context: *const Context, name: []const u8, span: Span) NamedTokens.Tokens {
    assert(name.len > 0);
    assert(span.end() <= context.source.len);

    const held = &context.indexes.?.named_tokens;

    held.ensure(context);

    return held.interpolations(context, .{ .name = name, .range = context.range_of(span) });
}

pub fn range_of(context: *const Context, span: Span) TokenRange {
    assert(span.end() <= context.source.len);

    const start = context.lexer_index_from(span.offset);
    const end = context.lexer_index_from(span.end());

    assert(start <= end);

    return .{ .end = end, .start = start };
}

pub fn listed(context: *const Context, query: *const NameLists.Query) Positions {
    assert(query.name.len > 0);
    assert(context.source.len <= std.math.maxInt(u32));

    return context.indexes.?.name_lists.of(context, query);
}

pub fn macro_names(context: *const Context, name: []const u8, span: Span) NameTokens {
    assert(name.len > 0);
    assert(span.end() <= context.source.len);

    const positions = context.listed(&.{ .name = name, .role = .macro_token, .within = span });

    return .{ .context = context, .name = name, .positions = positions };
}

pub fn mentions(context: *const Context) *const NameMentions {
    assert(context.front.language == .python);

    const held = &context.indexes.?.name_mentions;

    held.ensure(context.front);

    return held;
}

pub fn named_import_of(context: *const Context, binding: u32) ?Front.Fact {
    assert(binding < context.front.bindings().count());

    var facts = context.facts_of(binding);

    for (0..context.front.facts().len) |_| {
        const fact = facts.next() orelse return null;
        if (fact.kind == .import_named) return fact.*;
    }

    return null;
}

pub fn names(context: *const Context) *const NameChains {
    assert(context.source.len <= std.math.maxInt(u32));

    const chains = &context.indexes.?.name_chains;

    chains.ensure(context);

    return chains;
}

pub fn node_from(context: *const Context, offset: u32) u32 {
    assert(offset <= context.source.len);

    return context.front.node_from(offset);
}

pub fn nodes(context: *const Context) *const NamedNodes {
    assert(context.source.len <= std.math.maxInt(u32));

    const held = context.named_nodes.?;

    held.ensure(context.front);

    return held;
}

pub fn origins_of(context: *const Context, name: []const u8) ImportedNames.Origins {
    assert(name.len > 0);

    const held = &context.indexes.?.imported_names;

    held.ensure(context.front);

    return held.origins_of(name);
}

pub fn overrides(context: *const Context) *const Overrides {
    assert(context.source.len <= std.math.maxInt(u32));

    const held = &context.indexes.?.overrides;

    held.ensure(context);

    return held;
}

pub fn parsed_enums(context: *const Context) *const ParsedEnums {
    assert(context.front.language == .zig);

    const held = &context.indexes.?.parsed_enums;

    held.ensure(context);

    return held;
}

pub fn receivers_named(context: *const Context, name: []const u8) NameTokens {
    assert(name.len > 0);
    assert(context.source.len <= std.math.maxInt(u32));

    const positions = context.listed(&.{ .name = name, .role = .receiver });

    return .{ .context = context, .name = name, .positions = positions };
}

pub fn related_managers(context: *const Context) *RelatedManagers {
    assert(context.front.language == .python);
    assert(context.source.len <= std.math.maxInt(u32));

    return &context.indexes.?.related_managers;
}

pub fn returns_naming(
    context: *const Context,
    function: View,
    name: []const u8,
) ReturnedNames.Returns {
    assert(function.index() < context.front.node_count());
    assert(name.len > 0);

    const held = &context.indexes.?.returned_names;

    held.ensure(context);

    return held.returns_of(function.index(), name);
}

pub fn scopes(context: *const Context) *const ScopeNodes {
    assert(context.source.len <= std.math.maxInt(u32));

    const held = &context.indexes.?.scope_nodes;

    held.ensure(context.front);

    return held;
}

pub fn standing_checks(context: *const Context) *StandingChecks {
    assert(context.source.len <= std.math.maxInt(u32));

    const held = &context.indexes.?.standing_checks;

    held.clear();

    return held;
}

pub fn subscripts_of(context: *const Context) *const Subscripts {
    assert(context.source.len <= std.math.maxInt(u32));

    const held = &context.indexes.?.subscripts;

    held.ensure(context);

    return held;
}

pub fn targets(context: *const Context) *const PythonTargets {
    assert(context.front.language == .python);

    const held = &context.indexes.?.python_targets;

    held.ensure(context);

    return held;
}

pub fn type_memo(context: *const Context) *TypeMemo {
    assert(context.front.language == .python);
    assert(context.source.len <= std.math.maxInt(u32));

    return &context.indexes.?.type_memo;
}

pub fn uses(context: *const Context) *NameUses {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.indexes != null);

    return &context.indexes.?.name_uses;
}

pub fn value_lists(context: *const Context) ?*ValueLists {
    assert(context.source.len <= std.math.maxInt(u32));

    const indexes = context.indexes orelse return null;

    return &indexes.value_lists;
}

pub fn writes(context: *const Context) *const BindingWrites {
    assert(context.source.len <= std.math.maxInt(u32));

    const held = &context.indexes.?.binding_writes;

    held.ensure(context);

    return held;
}

pub fn function_at(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);

    const enclosures = context.enclosures;

    const function = enclosures.innermost(context.front, .{
        .offset = offset,
        .slot = function_slot,
    });

    const lambda = enclosures.innermost(context.front, .{ .offset = offset, .slot = lambda_slot });

    const outer = switch (function) {
        .absent => null,
        .found => |position| context.view(position),
        .unordered => return context.front.function_at(offset),
    };

    const inner = switch (lambda) {
        .absent => return outer,
        .found => |position| context.view(position),
        .unordered => return context.front.function_at(offset),
    };

    const held = outer orelse return inner;
    if (inner.span().offset >= held.span().offset) return inner;
    return held;
}

fn lexer_token_at(context: *const Context, offset: u32) ?Token {
    assert(offset <= context.source.len);

    const index = stream.index_at(Token, context.tokens, offset) orelse return null;

    assert(index < context.tokens.len);

    return context.tokens[index];
}

pub fn declares_an_expectation_name(context: *const Context) bool {
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.front.language != .zig) return false;
    return context.expectation_aliases.declares_a_name();
}

pub fn calls_an_expectation_alias(context: *const Context, index: u32) bool {
    assert(index <= context.tokens.len);

    const next = index + 1;

    assert(index < context.tokens.len);

    if (next == context.tokens.len) return false;
    if (!context.tokens[next].is_punctuation(.paren_open)) return false;
    if (context.front.language != .zig) return false;

    assert(context.tokens[index].end() <= context.source.len);

    return context.expectation_aliases.calls(context.tokens[index]);
}

pub fn expectation_alias_target(context: *const Context, index: u32) ?[]const u8 {
    assert(index < context.tokens.len);

    if (!context.calls_an_expectation_alias(index)) return null;

    const name = context.text(context.tokens[index]);

    assert(name.len > 0);

    return context.expectation_aliases.target_of(name);
}

pub fn is_assertion(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    const leading = context.tokens_in(statement.span());

    if (leading.len > 0) {
        if (leading[0].is_keyword(.assert)) return true;
        if (is_comptime_assertion(context, leading)) return true;
    }

    const call = statement.as_call() orelse call: {
        const child = statement.child_first_of(.call) orelse return false;

        break :call child.as_call() orelse return false;
    };

    const name = call.name_token() orelse return false;
    const token = context.lexer_token_at(context.front_token(name).offset) orelse return false;

    assert(token.offset == context.front_token(name).offset);

    if (token.is_keyword(.assert)) return true;
    if (context.front.language != .zig) return false;
    return context.expectation_aliases.calls(token);
}

fn is_comptime_assertion(context: *const Context, leading: []const Token) bool {
    assert(leading.len > 0);
    assert(leading[0].end() <= context.source.len);

    if (context.front.language != .zig) return false;
    if (!std.mem.eql(u8, context.text(leading[0]), "comptime")) return false;

    const next = stream.significant_next(
        leading,
        .{ .from = 1, .until = @intCast(leading.len) },
    ) orelse return false;

    return leading[next].is_keyword(.assert);
}

pub fn lexer_index_at(context: *const Context, offset: u32) ?u32 {
    assert(offset <= context.source.len);

    const index = stream.index_at(Token, context.tokens, offset) orelse return null;

    assert(index < context.tokens.len);

    return index;
}

pub fn lexer_index_from(context: *const Context, offset: u32) u32 {
    assert(offset <= context.source.len);

    const index = stream.index_from(Token, context.tokens, offset);

    assert(index <= context.tokens.len);

    return index;
}

pub fn lexer_index_from_hint(
    context: *const Context,
    options: struct { hint: u32, offset: u32 },
) u32 {
    assert(options.offset <= context.source.len);

    const index = stream.index_from_hint(
        Token,
        context.tokens,
        .{ .hint = options.hint, .offset = options.offset },
    );

    assert(index >= options.hint);
    assert(index <= context.tokens.len);

    return index;
}

pub fn inside(context: *const Context, category: Category, offset: u32) bool {
    assert(category != .other);
    assert(offset <= context.source.len);

    return context.front.enclosing(category, offset) != null;
}

pub fn front_token(context: *const Context, position: u32) Token {
    const tokens = context.front.tokens();

    assert(position < tokens.len);

    return tokens[position];
}

pub fn front_text(context: *const Context, position: u32) []const u8 {
    assert(position < context.front.tokens().len);

    const token = context.front_token(position);

    assert(token.end() <= context.source.len);

    return context.source[token.offset..token.end()];
}

pub fn span_text(context: *const Context, span: Span) []const u8 {
    assert(span.end() <= context.source.len);

    return context.source[span.offset..span.end()];
}

pub fn mangled_text(context: *const Context, name: Span) []const u8 {
    assert(name.length > 0);
    assert(name.end() <= context.source.len);

    const mangled = switch (context.front.bindings()) {
        .python => |semantic| scylla.python.semantic.spelled_for(semantic, name),
        .empty, .go, .javascript, .odin, .rust, .zig => null,
    };

    return mangled orelse context.span_text(name);
}

pub fn code_text(context: *const Context, position: u32) []const u8 {
    assert(position < context.code_tokens.len);

    const token = context.code_tokens[position];

    assert(token.end() <= context.source.len);

    return context.source[token.offset..token.end()];
}

pub fn tokens_in(context: *const Context, span: Span) []const Token {
    assert(span.end() <= context.source.len);

    const held = stream.in_span(Token, context.tokens, span);

    assert(held.len <= context.tokens.len);

    return held;
}

pub fn line_count(context: *const Context) u32 {
    const count = context.lines.count();

    assert(count > 0);

    return count;
}

pub fn line_of(context: *const Context, offset: u32) u32 {
    assert(offset <= context.source.len);

    const line = context.lines.line_of(offset);

    assert(line < context.line_count());

    return line;
}

pub fn line_span(context: *const Context, line: u32) Span {
    assert(line < context.line_count());

    return context.lines.line_span(line, context.source);
}

pub fn line_text(context: *const Context, line: u32) []const u8 {
    assert(line < context.line_count());

    return context.span_text(context.line_span(line));
}

pub fn lines_of(context: *const Context, span: Span) u32 {
    assert(span.end() <= context.source.len);

    const end = @min(span.end(), @as(u32, @intCast(context.source.len)));
    const first = context.line_of(span.offset);
    var last = context.line_of(end);

    if (last > first) {
        if (end == context.line_span(last).offset) last -= 1;
    }

    const lines_max = last - first;

    for (0..lines_max) |_| {
        if (last == first) break;

        const trails = trails_the_block(
            context.source,
            context.lines,
            .{ .first = first, .last = last },
            context.grammar,
        );

        if (!trails) break;

        last -= 1;
    }

    assert(last >= first);

    return last - first + 1;
}

pub fn text(context: *const Context, token: Token) []const u8 {
    assert(token.end() <= context.source.len);

    return token.text(context.source);
}

fn trails_the_block(
    source: []const u8,
    index: *const Index,
    options: struct { first: u32, last: u32 },
    grammar: *const Grammar,
) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(options.first <= options.last);
    assert(options.last < index.count());

    const line = index.line_span(options.last, source).text(source);
    const trimmed = scan.trim_ascii(line);
    if (trimmed.len == 0) return true;

    const prefix = grammar.comment_prefix;
    if (prefix.len == 0) return false;
    if (!std.mem.startsWith(u8, trimmed, prefix)) return false;

    const opening = index.line_span(options.first, source).text(source);

    return scan.indent_width(line) <= scan.indent_width(opening);
}

pub fn declares_publicly(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    const name = bindings.at(binding).name;
    const start = context.line_span(context.line_of(name.offset)).offset;
    const before = context.source[start..name.offset];

    assert(start <= name.offset);

    if (scan.find_word(&.{ .haystack = before, .name = export_word })) return true;
    return scan.find_word(&.{ .haystack = before, .name = public_word });
}

pub fn significant_before(context: *const Context, index: u32) ?u32 {
    assert(index <= context.tokens.len);

    var cursor = index;

    for (0..significant_lookbehind_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;

        if (Token.is_significant(context.tokens[cursor].kind)) break;
    } else return null;

    assert(cursor < index);

    return cursor;
}

pub fn significant_after(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const found = context.significant_from_hint(.{
        .hint = index + 1,
        .offset = context.tokens[index].end(),
    });

    if (found) |held| assert(held > index);

    return found;
}

pub fn significant_from_hint(
    context: *const Context,
    options: struct { hint: u32, offset: u32 },
) ?u32 {
    assert(options.offset <= context.source.len);

    const start = context.lexer_index_from_hint(.{
        .hint = options.hint,
        .offset = options.offset,
    });

    assert(start >= options.hint);

    for (context.tokens[start..], start..) |token, index| {
        if (Token.is_significant(token.kind)) {
            assert(token.offset >= options.offset);

            return @intCast(index);
        }
    }

    return null;
}

pub fn significant_from(context: *const Context, offset: u32) ?u32 {
    assert(offset <= context.source.len);

    const start = context.lexer_index_from(offset);

    assert(start <= context.tokens.len);

    for (context.tokens[start..], start..) |token, index| {
        if (Token.is_significant(token.kind)) {
            assert(token.offset >= offset);

            return @intCast(index);
        }
    }

    return null;
}

pub fn is_path_separator(context: *const Context, token: Token) bool {
    if (!token.is_punctuation(.colon)) return false;

    assert(token.length >= 1);
    assert(token.end() <= context.source.len);

    return std.mem.eql(u8, context.text(token), path_separator);
}

pub fn declaration_of(context: *const Context, offset: u32) ?View {
    const bindings = context.front.bindings();

    assert(offset <= context.source.len);

    const index = context.reference_at(offset) orelse return null;

    const bound = switch (bindings.reference_at(index).resolution) {
        .bound => |bound| bound,
        .builtin, .external, .maybe, .unresolved => return null,
    };

    if (bound >= bindings.count()) return null;

    const binding = bindings.at(bound);
    if (binding.node >= context.front.node_count()) return null;
    return context.view(binding.node).declaring_of();
}

fn references_ascend(bindings: scylla.Front.Bindings) bool {
    assert(bindings.reference_count() < std.math.maxInt(u32));

    return switch (bindings) {
        .empty => true,
        inline else => |semantic| semantic.references_sorted,
    };
}

pub fn reference_at(context: *const Context, offset: u32) ?u32 {
    const bindings = context.front.bindings();
    const count = bindings.reference_count();

    assert(offset <= context.source.len);

    if (!references_ascend(bindings)) {
        for (0..count) |position| {
            const index: u32 = @intCast(position);

            if (bindings.reference_at(index).name.offset == offset) return index;
        }

        return null;
    }

    var ceiling = count;
    var floor: u32 = 0;

    for (0..@bitSizeOf(u32) + 1) |_| {
        if (floor == ceiling) break;

        const middle = floor + @divFloor(ceiling - floor, 2);

        if (bindings.reference_at(middle).name.offset < offset) {
            floor = middle + 1;
        } else {
            ceiling = middle;
        }
    }

    assert(floor == ceiling);

    if (floor == count) return null;
    if (bindings.reference_at(floor).name.offset != offset) return null;
    return floor;
}
