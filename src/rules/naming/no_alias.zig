const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const naming = @import("../naming.zig");
const naming_python = @import("../naming_python.zig");
const naming_support = @import("support.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Bindings = scylla.Front.Bindings;
const Context = @import("../context.zig");
const Declaration = scylla.View.Declaration;
const OdinResolver = @import("../odin_resolver.zig");
const Pair = value_targets.Pair;
const RecentType = @import("../recent.zig").RecentType;
const Rule = scylla.Rule;
const RustView = scylla.rust.View;
const RustWrites = @import("rust_writes.zig");
const ShadowedReads = @import("shadowed_reads.zig");
const Sink = scylla.rule.Sink;
const SourceWrites = @import("source_writes.zig");
const Span = scylla.Span;
const ValueCopies = @import("value_copies.zig");
const value_targets = @import("../value_targets.zig");
const View = scylla.View;
const ZigMutations = @import("zig_mutations.zig");
const parameter_count_max = scylla.limits.parameter_count_max;
const word_in = scan.word_in;

const Alias = struct {
    binding: ?u32,
    declaration: ?Declaration,
    name: []const u8,
    node: View,
    owner: View,
    value: View,

    fn begin(alias: *const Alias) u32 {
        assert(alias.name.len > 0);
        assert(alias.owner.index() < alias.node.index());

        return if (value_targets.holds_a_list(alias.node))
            alias.node.span().offset
        else
            alias.end();
    }

    fn end(alias: *const Alias) u32 {
        assert(alias.name.len > 0);
        assert(alias.owner.index() < alias.node.index());

        return alias.node.span().end();
    }
};

const Movement = struct { after: u32, binding: u32, owner: View };

const Settled = struct {
    rows: [settled_count_max]?Movement,

    const empty: Settled = .{ .rows = @splat(null) };

    fn holds(settled: *const Settled, movement: *const Movement) bool {
        const held = settled.rows[movement.binding % settled_count_max] orelse return false;
        if (held.binding != movement.binding) return false;
        if (held.owner.index() != movement.owner.index()) return false;
        return held.after <= movement.after;
    }

    fn record(settled: *Settled, movement: *const Movement) void {
        settled.rows[movement.binding % settled_count_max] = movement.*;

        assert(settled.holds(movement));
    }
};

pub const NamedBindings = struct {
    bindings: Bindings,
    name: []const u8,
    source: []const u8,
    upcoming: ?u32,

    pub fn next(named: *NamedBindings) ?u32 {
        assert(named.name.len > 0);
        assert(named.source.len <= std.math.maxInt(u32));

        const index = named.upcoming orelse return null;

        named.upcoming = named.bindings.binding_older(
            index,
            &.{ .name = named.name, .source = named.source },
        );

        return index;
    }
};

const Tracked = struct {
    copies: ValueCopies,
    headers: RecentType(u32, u32),
    macros: RustWrites,
    mutations: ZigMutations,
    oldest: RecentType(u32, u32),
    settled: Settled,
    shadowed_reads: ShadowedReads,
    writes: SourceWrites,

    const empty: Tracked = .{
        .copies = .empty,
        .headers = .empty,
        .macros = .empty,
        .mutations = .empty,
        .oldest = .empty,
        .settled = .empty,
        .shadowed_reads = .empty,
        .writes = .empty,
    };
};

const ScopePair = struct { inner: u32, outer: u32 };
const Site = struct { node: View, owner: View };

const Target = struct {
    alias: []const u8,
    declaration: ?Declaration,
    name_offset: u32,
    value: View,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Don't duplicate variables or take aliases to them. This will reduce the " ++
                "probability that state gets out of sync.\"",
        },
    },
    .code = "TS045",
    .default_on = false,
    .description = "A binding that renames another value gives one thing two names, which can " ++
        "disagree.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-alias",
    .severity = .information,
    .summary = "Do not alias a variable",
    .url = "",
};

const configuration_word = "cfg";
const comptime_word = "comptime";
const paren_depth_max: u32 = 16;
const script_constants = [_][]const u8{ "Infinity", "NaN", "undefined" };
const self_word = "this";
const settled_count_max: u32 = 64;
const statement_lookbehind_max: u32 = 64;
const storage_markers = [_][]const u8{"undefined"};

pub fn run(context: *const Context, sink: *Sink) void {
    var bindings = naming.bindings_of(context);
    var tracked: Tracked = .empty;

    for (0..bindings.count()) |_| {
        const node = bindings.next() orelse break;
        const first = target_of(context, node) orelse continue;

        assert(first.alias.len > 0);
        assert(first.value.index() > node.index());

        const site: Site = .{
            .node = node,
            .owner = owner_of(context, node, &first) orelse continue,
        };

        var pairs = value_targets.Pairs.of(node) orelse {
            if (is_an_alias(context, &site, &first, &tracked)) report(context, sink, &first);

            continue;
        };

        for (0..pairs.value_count) |_| {
            const pair = pairs.next() orelse break;
            const target = paired_with(context, &first, &pair) orelse continue;
            if (is_an_alias(context, &site, &target, &tracked)) report(context, sink, &target);
        }
    }
}

fn paired_with(context: *const Context, first: *const Target, pair: *const Pair) ?Target {
    assert(first.declaration != null);
    assert(pair.value.span().end() <= context.source.len);

    const name = pair.name orelse return null;

    return .{
        .alias = context.front_text(name),
        .declaration = first.declaration,
        .name_offset = context.front_token(name).offset,
        .value = unwrap_parentheses(pair.value),
    };
}

fn report(context: *const Context, sink: *Sink, target: *const Target) void {
    const value = target.value;

    assert(value.span().end() <= context.source.len);
    assert(value.token_end() == value.token_start() + 1);

    sink.report_formatted(value.span(), "the binding is an alias of {s}", .{
        scan.utf8_or(&.{ .bytes = value.text(context.source), .fallback = "the word" }),
    });
}

fn owner_of(context: *const Context, node: View, target: *const Target) ?View {
    assert(node.span().end() <= context.source.len);
    assert(target.alias.len > 0);

    if (holds_no_state(context, target)) return null;
    if (declares_inside(node)) return null;
    if (naming.enclosing_loop(node) != null) return null;

    if (target.declaration) |declaration| {
        if (copies_into_a_variable(context, declaration)) return null;
    }

    return body_around(context, node);
}

fn is_an_alias(
    context: *const Context,
    site: *const Site,
    target: *const Target,
    tracked: *Tracked,
) bool {
    assert(site.owner.index() < site.node.index());
    assert(target.alias.len > 0);

    const value = target.value;
    if (support.names_the_discard(context, target.alias)) return false;
    if (!names_a_value(context, value)) return false;

    const binding = binding_at(context, target.name_offset, target.alias);
    if (rebinds_an_outer_name(context, binding)) return false;

    if (target.declaration) |declaration| {
        if (coerces_to_another_type(context, declaration, value)) return false;
    }

    const alias: Alias = .{
        .binding = binding,
        .declaration = target.declaration,
        .name = target.alias,
        .node = site.node,
        .owner = site.owner,
        .value = value,
    };

    if (keeps_a_distinct_name(context, &alias, tracked)) return false;
    return !freezes_a_comptime_variable(context, &alias);
}

fn target_of(context: *const Context, node: View) ?Target {
    assert(node.span().end() <= context.source.len);

    if (node.as_declaration()) |declaration| {
        const named = declaration.name_token() orelse return null;
        const raw_value = declaration.value() orelse return null;
        const value = unwrap_parentheses(raw_value);

        return .{
            .alias = context.front_text(named),
            .declaration = declaration,
            .name_offset = context.front_token(named).offset,
            .value = value,
        };
    }

    if (!is_an_assignment_expression(node)) return null;

    var children = node.children();
    const name = children.next() orelse return null;
    const raw_value = children.next() orelse return null;
    if (name.category() != .name) return null;

    const value = unwrap_parentheses(raw_value);

    assert(name.index() > node.index());
    assert(value.index() > name.index());

    return .{
        .alias = name.text(context.source),
        .declaration = null,
        .name_offset = name.span().offset,
        .value = value,
    };
}

fn unwrap_parentheses(initial: View) View {
    assert(initial.index() < initial.node_count());

    var current = initial;

    for (0..paren_depth_max) |_| {
        const inner: ?View = switch (current) {
            .go => |held| if (held.kind() == .paren_expr)
                (if (held.child_first()) |child| .{ .go = child } else null)
            else
                null,
            .javascript => |held| if (held.kind() == .parenthesized_expression)
                (if (held.child_first()) |child| .{ .javascript = child } else null)
            else
                null,
            .odin => |held| if (held.kind() == .parenthesized_expression)
                (if (held.child_first()) |child| .{ .odin = child } else null)
            else
                null,
            .python => |held| if (held.kind() == .parenthesized)
                (if (held.child_first()) |child| .{ .python = child } else null)
            else
                null,
            .rust => |held| switch (held.kind()) {
                .expr_group, .expr_paren => if (held.child_first()) |child|
                    .{ .rust = child }
                else
                    null,
                else => null,
            },
            .zig => |held| if (held.kind() == .grouped_expression)
                (if (held.child_first()) |child| .{ .zig = child } else null)
            else
                null,
        };

        current = inner orelse break;
    }

    assert(current.index() >= initial.index());

    return current;
}

fn holds_no_state(context: *const Context, target: *const Target) bool {
    assert(target.alias.len > 0);
    assert(target.value.span().end() <= context.source.len);

    const declaration = target.declaration orelse return false;

    return switch (context.front.language) {
        .css, .javascript, .markup, .python, .typescript, .zig => false,
        .go, .odin => declaration.is_constant(),
        .rust => if (declaration.view.rust.kind() == .local)
            std.ascii.isUpper(target.alias[0])
        else
            true,
    };
}

fn is_an_assignment_expression(node: View) bool {
    assert(node.index() < node.node_count());

    return switch (node) {
        .python => |held| held.kind() == .named_expr,
        .go, .javascript, .odin, .rust, .zig => false,
    };
}

fn coerces_to_another_type(context: *const Context, target: Declaration, value: View) bool {
    assert(target.view.span().end() <= context.source.len);
    assert(value.span().end() <= context.source.len);

    switch (context.front.language) {
        .css, .go, .javascript, .markup, .python, .rust, .typescript => return false,
        .odin, .zig => {},
    }

    const annotation = target.type_of() orelse return false;
    if (names_a_polymorphic_procedure(context, value)) return true;

    const spelled = source_type_of(context, value) orelse return false;
    const wanted = scan.trim_ascii(annotation.text(context.source));

    assert(wanted.len > 0);

    if (std.mem.eql(u8, wanted, scan.trim_ascii(spelled))) return false;
    if (context.front.language == .zig) return true;
    return !has_the_odin_type(context, &.{ .annotation = annotation, .value = value });
}

fn has_the_odin_type(
    context: *const Context,
    bound: *const struct { annotation: View, value: View },
) bool {
    assert(bound.annotation.span().end() <= context.source.len);
    assert(bound.value.span().end() <= context.source.len);

    const types: OdinResolver = .init(context);
    const wanted = types.type_spelled(bound.annotation.odin);

    const held = switch (types.operand_of(bound.value.odin)) {
        .typed => |typed| typed,
        .unknown, .untyped => return false,
    };

    return types.relation(.{ .left = &wanted, .right = &held }) == .same;
}

fn names_a_polymorphic_procedure(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    if (context.front.language != .odin) return false;

    const bound = binding_of(context, value) orelse return false;
    const binding = context.front.bindings().at(bound);
    if (binding.node >= context.front.node_count()) return false;

    const declared = context.view(binding.node).declaring_of().odin;
    if (declared.kind() != .procedure_declaration) return false;

    const function = declared.as_function() orelse return false;
    const body = function.body() orelse return false;
    const signature = declared.raw[declared.token_start()..body.token_start()];

    return std.mem.findScalar(scylla.odin.Kind, signature, .dollar) != null;
}

fn source_type_of(context: *const Context, value: View) ?[]const u8 {
    assert(value.span().end() <= context.source.len);

    const bound = binding_of(context, value) orelse return null;
    const binding = context.front.bindings().at(bound);
    if (binding.node >= context.front.node_count()) return null;

    const node = context.view(binding.node).declaring_of();

    if (binding.class == .parameter) {
        return naming.parameter_type_of(context, node, binding.name.offset);
    }

    const declaration = node.as_declaration() orelse return null;
    const spelled = declaration.type_of() orelse return null;

    return spelled.text(context.source);
}

fn binding_at(context: *const Context, offset: u32, name: []const u8) ?u32 {
    assert(offset < context.source.len);
    assert(name.len > 0);

    const bindings = context.front.bindings();
    var candidates = context.names().bindings_at(offset);

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse return null;
        const held = bindings.at(index);
        if (held.name.offset != offset) continue;
        if (held.class == .other) continue;
        if (std.mem.eql(u8, context.span_text(held.name), name)) return index;
    }

    return null;
}

fn binding_of(context: *const Context, value: View) ?u32 {
    assert(value.span().end() <= context.source.len);

    const bindings = context.front.bindings();
    const index = bindings.reference_bound_named(value.span()) orelse return null;

    const bound = switch (bindings.reference_at(index).resolution) {
        .bound => |bound| bound,
        .builtin, .external, .maybe, .unresolved => return null,
    };

    if (bound >= bindings.count()) return null;

    return bound;
}

fn rebinds_an_outer_name(context: *const Context, binding: ?u32) bool {
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.conventions.outer_scope_words.len == 0) return false;

    const bindings = context.front.bindings();
    const held = binding orelse return true;

    assert(held < bindings.count());

    return bindings.scope_at(bindings.at(held).scope).class == .module;
}

fn copies_into_a_variable(context: *const Context, declaration: Declaration) bool {
    assert(declaration.view.span().end() <= context.source.len);
    assert(declaration.view.index() < context.front.node_count());

    if (context.conventions.compiler_rejects_an_unmutated_variable) {
        return declaration.is_mutable();
    }

    if (context.front.language != .rust) return false;
    if (declaration.view.rust.kind() != .local) return false;
    return declaration.is_mutable() and !borrows_the_source(declaration);
}

fn borrows_the_source(declaration: Declaration) bool {
    assert(declaration.view.index() < declaration.view.node_count());

    if (declaration.view != .rust) return false;

    const local = declaration.view.rust.as_local() orelse return false;
    var pattern = local.target() orelse return false;

    for (0..paren_depth_max) |_| {
        switch (pattern.kind()) {
            .pat_paren, .pat_type => pattern = pattern.child_first() orelse return false,
            else => break,
        }
    }

    return pattern.holds(.ref_keyword);
}

fn freezes_a_comptime_variable(context: *const Context, alias: *const Alias) bool {
    assert(alias.name.len > 0);
    assert(alias.value.index() > alias.node.index());

    if (!context.conventions.compiler_rejects_an_unmutated_variable) return false;
    if (!holds_a_variable(context, alias.value)) return false;
    if (runs_at_compile_time(context, alias.node)) return true;
    return lends_past_its_block(context, alias);
}

fn holds_a_variable(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    const source = context.declaration_of(value.span().offset) orelse return false;
    const held = source.as_declaration() orelse return false;

    assert(source.index() < context.front.node_count());

    return held.is_mutable();
}

fn lends_past_its_block(context: *const Context, alias: *const Alias) bool {
    assert(alias.name.len > 0);

    const bindings = context.front.bindings();
    var references = bindings.references_of(alias.binding orelse return false);

    assert(bindings.reference_count() > 0);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse return false;
        const index = context.lexer_index_at(reference.name.offset) orelse continue;
        const lead = lent_from(context, index) orelse continue;
        if (escapes_after(context, lead)) return true;
    }

    return false;
}

fn lent_from(context: *const Context, index: u32) ?u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);

    if (index > 0) {
        if (tokens[index - 1].is_punctuation(.ampersand)) return index - 1;
    }

    if (index + 1 >= tokens.len) return null;
    if (tokens[index + 1].is_punctuation(.bracket_open)) return index;
    return null;
}

fn escapes_after(context: *const Context, lead: u32) bool {
    assert(lead <= context.tokens.len);

    const tokens = context.tokens;
    const before = context.significant_before(lead) orelse return false;
    const token = tokens[before];

    assert(before < lead);

    if (token.is_keyword(.@"return")) return true;
    if (token.is_keyword(.@"break")) return true;
    if (token.is_punctuation(.assign)) return !declares_the_target(context, before);
    if (token.kind != .identifier) return false;

    const colon = context.significant_before(before) orelse return false;
    if (!tokens[colon].is_punctuation(.colon)) return false;

    const keyword = context.significant_before(colon) orelse return false;

    return tokens[keyword].is_keyword(.@"break");
}

fn declares_the_target(context: *const Context, assign: u32) bool {
    assert(assign < context.tokens.len);

    var cursor = assign;

    for (0..statement_lookbehind_max) |_| {
        cursor = context.significant_before(cursor) orelse return false;

        const token = context.tokens[cursor];
        if (token.is_keyword(.constant)) return true;
        if (token.is_keyword(.mutable)) return true;
        if (token.is_punctuation(.semicolon)) return false;
        if (token.kind == .block_start) return false;
        if (token.kind == .block_end) return false;
    }

    return true;
}

fn runs_at_compile_time(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return false;

        assert(parent.index() < node.index());

        switch (parent.category()) {
            .function, .lambda => return false,
            else => {},
        }

        if (parent.category() != .block) continue;

        const open = context.lexer_index_from(parent.span().offset);
        if (open == 0) continue;
        if (open >= context.tokens.len) continue;
        if (std.mem.eql(u8, context.text(context.tokens[open - 1]), comptime_word)) return true;
    }

    return false;
}

fn body_around(context: *const Context, node: View) ?View {
    assert(node.index() < context.front.node_count());

    var current = node;

    for (0..node.index() + 1) |_| {
        const parent = current.parent() orelse return null;

        assert(parent.index() < node.index());

        switch (parent.category()) {
            .@"struct" => return null,
            .branch => current = context.branch_first(parent),
            .function, .lambda => return parent,
            else => current = parent,
        }
    }

    return null;
}

fn declares_inside(node: View) bool {
    assert(node.as_declaration() != null or node.category() == .declaration);

    var children = node.children_of(.declaration);

    for (0..children.remaining) |_| {
        const child = children.next() orelse return false;

        assert(child.category() == .declaration);

        if (child.as_declaration() != null) return true;
    }

    return false;
}

fn names_a_value(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    if (value.token_end() != value.token_start() + 1) return false;

    const text = value.text(context.source);
    const self_reference = value.category() == .expression and std.mem.eql(u8, text, self_word);

    if (naming.is_script(context)) {
        if (word_in(&script_constants, text)) return binding_of(context, value) != null;
    }

    if (value.category() != .name) {
        if (!self_reference) return false;
    }

    if (value.category() != .name) assert(self_reference);

    assert(value.token_start() < value.token_end());

    if (naming.is_screaming(text)) return false;
    if (support.is_literal_constant(text)) return false;

    if (context.front.language != .typescript) {
        if (support.is_primitive_type(context, text)) return false;
    }

    return !word_in(&storage_markers, text);
}

fn keeps_a_distinct_name(
    context: *const Context,
    alias: *const Alias,
    tracked: *Tracked,
) bool {
    const text = alias.value.text(context.source);

    assert(text.len > 0);
    assert(alias.declaration != null or alias.node.category() == .declaration);

    if (std.mem.eql(u8, alias.name, text)) return true;

    if (names_a_type(
        context,
        &.{ .name = alias.name, .value = text, .view = alias.value },
    )) return true;

    if (binds_a_container_constant(context, alias.value)) return true;
    if (loop_binds(context, alias, &tracked.headers)) return true;
    if (rebinds(context, alias, &tracked.oldest)) return true;
    if (binds_a_parameter(context, alias)) return true;
    if (needed_by_inner_scope(context, alias)) return true;
    if (reassigned(context, alias, tracked)) return true;
    if (mutates_value_copy(context, alias, &tracked.copies)) return true;
    if (read_under_a_shadow(context, alias, &tracked.shadowed_reads)) return true;

    if (alias.declaration) |declaration| {
        if (borrows_the_source(declaration)) return false;
    }

    return source_reassigned(context, alias, tracked);
}

fn names_a_type(
    context: *const Context,
    options: *const struct { name: []const u8, value: []const u8, view: View },
) bool {
    assert(options.value.len > 0);
    assert(options.view.span().end() <= context.source.len);

    if (options.name.len == 0) return false;

    if (context.conventions.class_names_title_case) {
        if (holds_no_upper(options.name)) {
            if (naming.is_title_case(options.value)) return true;
            if (binds_a_type(context, options.view)) return true;
        }
    }

    if (context.front.language == .odin) {
        return opens_with_upper(options.name) and opens_with_upper(options.value);
    }

    return naming.is_title_case(options.name) and naming.is_title_case(options.value);
}

fn holds_no_upper(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var offset: u32 = 0;

    for (0..text.len) |_| {
        if (offset >= text.len) return true;

        const character = scylla.unicode.decode(text, offset) orelse return false;
        if (naming.is_unicode_upper(character.value)) return false;

        offset += character.width;
    }

    return offset >= text.len;
}

fn opens_with_upper(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    const first = scylla.unicode.decode(text, 0) orelse return false;
    return naming.is_unicode_upper(first.value);
}

fn binds_a_type(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    const bound = binding_of(context, value) orelse return false;
    const bindings = context.front.bindings();

    assert(bound < bindings.count());

    return bindings.at(bound).class == .type;
}

fn binds_a_container_constant(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const bound = binding_of(context, value) orelse return false;
    const bindings = context.front.bindings();
    const binding = bindings.at(bound);

    assert(binding.scope < bindings.scope_count());

    if (bindings.scope_at(binding.scope).class != .type) return false;

    return binding.class == .constant;
}

fn needed_by_inner_scope(context: *const Context, alias: *const Alias) bool {
    assert(alias.name.len > 0);
    assert(alias.node.span().end() <= context.source.len);

    if (context.front.language != .python) return false;

    const bindings = context.front.bindings();
    const held = bindings.at(alias.binding orelse return false);
    const scope = held.scope;
    var named = named_in_scope(context, scope, held.name);
    var scope_judged = scope;

    for (0..bindings.count()) |_| {
        var references = bindings.references_of(named.next() orelse return false);

        for (0..bindings.reference_count()) |_| {
            const reference = references.next() orelse break;
            if (reference.scope == scope) continue;
            if (reference.scope == scope_judged) continue;

            const scopes: ScopePair = .{ .inner = reference.scope, .outer = scope };

            scope_judged = reference.scope;

            if (rebinds_the_source_between(context, alias, scopes)) return true;
            if (captures_the_source_between(context, alias, scopes)) return true;
        }
    }

    return false;
}

fn rebinds_the_source_between(
    context: *const Context,
    alias: *const Alias,
    scopes: ScopePair,
) bool {
    const bindings = context.front.bindings();
    const name = alias.value.span();
    const is_private = scylla.python.identifier.is_private(context.span_text(name));

    assert(scopes.inner < bindings.scope_count());
    assert(scopes.outer < bindings.scope_count());

    var current = scopes.inner;

    for (0..bindings.scope_count()) |_| {
        if (current == scopes.outer) return false;

        const scope = bindings.scope_at(current);
        var is_visible = true;

        if (scope.class == .type) {
            if (is_private) return true;

            is_visible = current == scopes.inner;
        }

        if (is_visible) {
            if (scope_binds_name(context, current, name)) return true;
        }

        current = scope.parent orelse return false;
    }

    return false;
}

fn captures_the_source_between(
    context: *const Context,
    alias: *const Alias,
    scopes: ScopePair,
) bool {
    const bindings = context.front.bindings();
    const source = bindings.at(binding_of(context, alias.value) orelse return false);

    assert(scopes.inner < bindings.scope_count());
    assert(scopes.outer < bindings.scope_count());

    if (source.scope == 0) return false;

    var walk = bindings.scopes_from(scopes.inner);

    for (0..bindings.scope_count()) |_| {
        const current = walk.next() orelse return false;
        if (current == source.scope) return false;

        if (bindings.scope_at(current).class != .type) {
            if (naming_python.comprehension_captures(context, source.name, .{
                .outer = current,
                .reader = scopes.inner,
            })) return true;
        }

        if (current == scopes.outer) return false;
    }

    return false;
}

fn read_under_a_shadow(context: *const Context, alias: *const Alias, reads: *ShadowedReads) bool {
    assert(alias.name.len > 0);
    assert(alias.value.span().end() <= context.source.len);

    switch (context.front.language) {
        .css, .markup, .python, .zig => return false,
        .go, .javascript, .odin, .rust, .typescript => {},
    }

    if (value_is_self(context, alias.value)) return false;

    return reads.any(context, &.{
        .after = alias.end(),
        .alias = alias.binding orelse return false,
        .name = alias.value.text(context.source),
        .source = binding_of(context, alias.value),
    });
}

pub fn named_in_scope(context: *const Context, scope: u32, name: Span) NamedBindings {
    const bindings = context.front.bindings();

    assert(context.front.language == .python);
    assert(name.length > 0);
    assert(scope < bindings.scope_count());

    const mangled = context.mangled_text(name);

    return .{
        .bindings = bindings,
        .name = mangled,
        .source = context.source,
        .upcoming = bindings.binding_newest(
            scope,
            &.{ .name = mangled, .source = context.source },
        ),
    };
}

fn scope_binds_name(context: *const Context, scope_index: u32, name: Span) bool {
    const bindings = context.front.bindings();

    assert(scope_index < bindings.scope_count());
    assert(name.length > 0);

    var named = named_in_scope(context, scope_index, name);

    for (0..bindings.count()) |_| {
        const index = named.next() orelse break;
        if (bindings.at(index).class != .other) return true;
    }

    return false;
}

fn binds_a_parameter(context: *const Context, alias: *const Alias) bool {
    assert(alias.name.len > 0);
    assert(alias.owner.index() < alias.node.index());

    switch (context.front.language) {
        .css, .go, .javascript, .markup, .odin, .typescript => return false,
        .python, .rust, .zig => {},
    }

    const function = alias.owner.as_function() orelse return false;

    assert(function.view.index() == alias.owner.index());

    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse return false;
        const name = parameter.name orelse continue;
        if (std.mem.eql(u8, context.front_text(name), alias.name)) return true;
    }

    return false;
}

fn rebinds(context: *const Context, alias: *const Alias, oldest: *RecentType(u32, u32)) bool {
    assert(alias.name.len > 0);

    const reuses_a_name = context.front.language == .go;
    const binding = alias.binding orelse return reuses_a_name;

    assert(binding < context.front.bindings().count());

    if (naming.is_script(context)) return naming.script_alias_rebinds(context, binding);
    if (context.front.language == .python) return rebinds_in_scope(context, binding);
    if (is_an_alternative(context, alias, binding)) return true;
    return rebinds_an_enclosing_name(context, binding, oldest);
}

fn is_an_alternative(context: *const Context, alias: *const Alias, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(alias.name.len > 0);
    assert(binding < bindings.count());

    const newest = bindings.binding_newest(
        bindings.at(binding).scope,
        &.{ .name = alias.name, .source = context.source },
    ) orelse return false;

    if (newest == binding) return false;

    return switch (alias.node) {
        .go, .javascript, .python, .zig => false,
        .odin => true,
        .rust => |local| is_configured(context, local),
    };
}

fn is_configured(context: *const Context, local: RustView) bool {
    assert(context.front.language == .rust);

    var attributes = local.children_of(.attribute);

    for (0..attributes.remaining) |_| {
        const attribute = attributes.next() orelse return false;

        assert(attribute.index() > local.index());

        const metadata = attribute.child_first_of(.meta_list) orelse continue;
        const path = metadata.child_first_of(.path) orelse continue;
        if (std.mem.eql(u8, path.text(context.source), configuration_word)) return true;
    }

    return false;
}

fn rebinds_an_enclosing_name(
    context: *const Context,
    binding: u32,
    oldest: *RecentType(u32, u32),
) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());
    assert(context.front.language != .python);

    const held = bindings.at(binding);
    const name = context.span_text(held.name);
    var scope_index = held.scope;

    for (0..bindings.scope_count()) |_| {
        const newest = bindings.binding_newest(
            scope_index,
            &.{ .name = name, .source = context.source },
        );

        if (newest) |index| {
            const first = oldest.find(index) orelse
                oldest.insert(index, visible_first(context, index));

            if (first.* <= held.name.offset) return true;
        }

        const scope = bindings.scope_at(scope_index);
        if (scope.class == .function) return false;

        scope_index = scope.parent orelse return false;
    }

    return false;
}

fn visible_first(context: *const Context, newest: u32) u32 {
    const bindings = context.front.bindings();

    assert(newest < bindings.count());
    assert(context.front.language != .python);

    const name = context.span_text(bindings.at(newest).name);
    var first: u32 = std.math.maxInt(u32);
    var index = newest;

    for (0..bindings.count()) |_| {
        const held = bindings.at(index);

        switch (held.class) {
            .constant, .local, .parameter => {
                first = @min(first, naming_support.visible_from(context, index));
            },
            else => {},
        }

        index = bindings.binding_older(
            index,
            &.{ .name = name, .source = context.source },
        ) orelse break;
    }

    return first;
}

fn rebinds_in_scope(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());
    assert(context.front.language == .python);

    const held = bindings.at(binding);
    var named = named_in_scope(context, held.scope, held.name);

    named.upcoming = binding;

    for (0..bindings.count()) |_| {
        const index = named.next() orelse break;
        if (index >= binding) continue;

        const other = bindings.at(index);
        if (other.class == .other) continue;
        if (other.name.offset < held.name.offset) return true;
    }

    return false;
}

fn loop_binds(
    context: *const Context,
    alias: *const Alias,
    headers: *RecentType(u32, u32),
) bool {
    assert(alias.name.len > 0);
    assert(alias.value.index() > alias.node.index());

    if (naming.is_script(context)) {
        return naming.script_header_binds(context, &.{ .node = alias.node, .value = alias.value });
    }

    const declared = declared_offset_of(context, alias.value);
    const own = alias.node.span().offset;
    const text = alias.value.text(context.source);
    var ancestors = alias.node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return false;

        assert(parent.index() < alias.node.index());

        if (parent.index() == alias.owner.index()) return false;

        if (parent.category() == .block) {
            const holds_a_header = labels_statements(parent) or parent.as_statement() != null;
            if (!holds_a_header) continue;
        }

        if (declared) |offset| {
            if (offset < parent.span().offset) continue;
        }

        const header = headers.find(parent.index()) orelse
            headers.insert(parent.index(), header_end(context, parent));
        const end = @min(header.*, own);

        if (declared) |offset| {
            if (offset < end) return true;
        } else {
            if (header_names(context, parent, end, text)) return true;
        }
    }

    return false;
}

fn declared_offset_of(context: *const Context, value: View) ?u32 {
    assert(value.span().end() <= context.source.len);

    const bound = binding_of(context, value) orelse return null;
    const offset = context.front.bindings().at(bound).name.offset;

    assert(offset < context.source.len);

    return offset;
}

fn header_end(context: *const Context, parent: View) u32 {
    assert(parent.index() < parent.node_count());
    assert(parent.span().end() <= context.source.len);

    const span = parent.span();
    const is_clause = labels_statements(parent);
    const first = context.lexer_index_from(span.offset);
    const last = context.lexer_index_from(span.end());
    var cursor = first;

    for (first..last) |_| {
        if (cursor >= last) break;

        const token = context.tokens[cursor];

        if (token.kind == .block_start) return token.offset;

        if (is_clause) {
            if (token.is_punctuation(.colon)) return token.offset;
            if (token.opens_a_group()) cursor = context.pairs.partner_of(cursor) orelse cursor;
        }

        cursor += 1;
    }

    const body = parent.child_first_of(.block) orelse return span.offset;

    return body.span().offset;
}

fn labels_statements(parent: View) bool {
    assert(parent.index() < parent.node_count());

    return switch (parent) {
        .go => |held| switch (held.kind()) {
            .case_clause, .comm_clause => true,
            else => false,
        },
        .odin => |held| held.kind() == .switch_case,
        .javascript, .python, .rust, .zig => false,
    };
}

fn header_names(context: *const Context, parent: View, end: u32, value: []const u8) bool {
    assert(parent.span().offset <= end);
    assert(value.len > 0);

    for (context.tokens_in(parent.span())) |token| {
        if (token.offset >= end) break;
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), value)) return true;
    }

    return false;
}

fn reassigned(context: *const Context, alias: *const Alias, tracked: *Tracked) bool {
    assert(alias.name.len > 0);

    const binding = alias.binding orelse return false;
    const query: SourceWrites.Query = .{ .after = alias.end(), .owner = alias.owner };

    assert(binding < context.front.bindings().count());

    if (naming.is_script(context)) {
        return naming.script_binding_moves(context, .once, binding, query);
    }

    if (context.front.language == .python) {
        return binding_moves_after(context, .once, binding, query);
    }

    if (SourceWrites.moves_once(context, binding, query)) return true;
    if (context.front.language != .rust) return false;

    const holder = holder_of(alias.node) orelse return false;

    return tracked.macros.assigns_in_a_macro(
        context,
        alias.name,
        .{ .after = query.after, .end = holder.span().end(), .owner = alias.owner },
    );
}

fn binding_moves_after(
    context: *const Context,
    reading: SourceWrites.Reading,
    binding: u32,
    query: SourceWrites.Query,
) bool {
    const bindings = context.front.bindings();

    assert(context.front.language == .python);
    assert(query.after <= context.source.len);
    assert(binding < bindings.count());

    const held = bindings.at(binding);
    var named = named_in_scope(context, held.scope, held.name);

    for (0..bindings.count()) |_| {
        const index = named.next() orelse break;

        if (index != binding) {
            const other = bindings.at(index);

            const moved = support.runs_after(context, .{
                .after = query.after,
                .name = other.name,
                .owner = query.owner,
            });

            if (moved) {
                if (python_binding_writes(context, &other)) return true;
            }
        }

        if (reading.moves(context, index, query)) return true;
    }

    return false;
}

fn python_binding_writes(context: *const Context, binding: *const Bindings.Binding) bool {
    assert(context.front.language == .python);
    assert(binding.name.end() <= context.source.len);

    if (binding.class == .other) return false;
    if (binding.node >= context.front.node_count()) return true;

    const declaration = context.view(binding.node).declaring_of().as_declaration() orelse {
        return true;
    };

    if (declaration.type_of() == null) return true;
    return declaration.value() != null;
}

fn mutates_value_copy(context: *const Context, alias: *const Alias, copies: *ValueCopies) bool {
    assert(alias.name.len > 0);
    assert(alias.node.span().end() <= context.source.len);

    return switch (context.front.language) {
        .go, .odin => copies.is_changed(context, &.{
            .after = alias.begin(),
            .alias = alias.binding orelse return false,
            .owner = alias.owner,
            .value = alias.value,
        }),
        else => false,
    };
}

fn source_reassigned(context: *const Context, alias: *const Alias, tracked: *Tracked) bool {
    const query: SourceWrites.Query = .{ .after = alias.begin(), .owner = alias.owner };
    const text = alias.value.text(context.source);

    assert(text.len > 0);
    assert(alias.owner.index() < context.front.node_count());

    if (value_is_self(context, alias.value)) return false;

    const binding = binding_of(context, alias.value) orelse {
        if (tracked.writes.moves_later(context, &.{ .name = text }, query)) return true;
        return written_in_a_macro(context, alias, &tracked.macros);
    };

    const movement: Movement = .{
        .after = query.after,
        .binding = binding,
        .owner = query.owner,
    };

    if (context.front.language == .zig) return source_moves(context, alias, binding, tracked);
    if (tracked.settled.holds(&movement)) return false;

    const moved = source_moves(context, alias, binding, tracked);

    if (!moved) tracked.settled.record(&movement);

    return moved;
}

fn source_moves(
    context: *const Context,
    alias: *const Alias,
    source: u32,
    tracked: *Tracked,
) bool {
    const query: SourceWrites.Query = .{ .after = alias.begin(), .owner = alias.owner };
    const writes = &tracked.writes;

    assert(query.after <= context.source.len);
    assert(source < context.front.bindings().count());

    if (is_file_variable(context, source)) {
        if (writes.file_write_last(context, source) > query.after) return true;
    }

    switch (context.front.language) {
        .css, .markup => return false,
        .go, .odin, .rust, .zig => {},
        .javascript, .typescript => {
            return naming.script_binding_moves(context, .{ .resumed = writes }, source, query);
        },
        .python => return binding_moves_after(context, .{ .resumed = writes }, source, query),
    }

    if (writes.moves_later(context, &.{ .binding = source }, query)) return true;
    if (written_in_a_macro(context, alias, &tracked.macros)) return true;
    return mutates_before_a_read(context, alias, source, &tracked.mutations);
}

fn is_file_variable(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    if (naming.is_script(context)) return naming.script_is_file_variable(context, binding);

    const held = bindings.at(binding);

    assert(held.scope < bindings.scope_count());

    const scope_class = bindings.scope_at(held.scope).class;

    switch (context.front.language) {
        .rust => if (scope_class != .module) return false,
        .zig => {
            if (scope_class != .module) {
                if (scope_class != .type) return false;
            }
        },
        else => return scope_class == .module and held.class == .local,
    }

    if (held.node >= context.front.node_count()) return false;

    const declaration = context.view(held.node).declaring_of().as_declaration() orelse {
        return false;
    };

    return declaration.is_mutable();
}

fn mutates_before_a_read(
    context: *const Context,
    alias: *const Alias,
    source: u32,
    mutations: *ZigMutations,
) bool {
    assert(alias.name.len > 0);
    assert(source < context.front.bindings().count());

    if (context.front.language != .zig) return false;
    if (!holds_a_variable(context, alias.value)) return false;

    const bindings = context.front.bindings();
    var references = bindings.references_of(alias.binding orelse return false);
    var last: u32 = 0;

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;

        last = @max(last, reference.name.offset);
    }

    return mutations.within(context, source, .{ .after = alias.end(), .before = last });
}

fn value_is_self(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    if (!naming.is_script(context)) return false;

    return std.mem.eql(u8, value.text(context.source), self_word);
}

fn written_in_a_macro(context: *const Context, alias: *const Alias, macros: *RustWrites) bool {
    assert(alias.name.len > 0);
    assert(alias.owner.index() < context.front.node_count());

    if (context.front.language != .rust) return false;

    return macros.assigns_in_a_macro(context, alias.value.text(context.source), .{
        .after = alias.end(),
        .end = alias.owner.span().end(),
        .owner = alias.owner,
    });
}

fn holder_of(node: View) ?View {
    assert(node.index() < node.node_count());

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return null;

        assert(parent.index() < node.index());

        if (parent.category() != .declaration) return parent;
    }

    return null;
}

fn expect_count(language: scylla.Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

fn expect_message(
    language: scylla.Language,
    options: *const struct { source: []const u8, text: []const u8 },
) !void {
    assert(languages.linted_set.contains(language));
    assert(options.source.len > 0);
    assert(options.text.len > 0);

    var findings = try testing.analyze(@This(), language, options.source);
    defer findings.deinit();

    if (findings.count() == 1) {
        if (std.mem.find(u8, findings.message(0), options.text) != null) return;
    }

    findings.print();

    return error.TestUnexpectedFindings;
}

test "a loop counter is not an alias" {
    const source = "package main\n\nfunc run(top int, bot int) {\n" ++
        "\tfor y := top; y < bot; y++ {\n\t\tuse(y)\n\t}\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a discard is not an alias" {
    try testing.expect_quiet(@This(), .go, "package main\n\nfunc run(held int) {\n\t_ = held\n}\n");
}

test "a binding outside a loop header is still an alias" {
    const source = "package main\n\nfunc run(top int) {\n\tstart := top\n\tuse(start)\n}\n";

    try expect_count(.go, source, 1);
}

test "a zig undefined binding is quiet" {
    try testing.expect_quiet(@This(), .zig, "fn read() void {\n    var a: u32 = undefined;\n}\n");
}

test "a zig binding of a name is an alias" {
    const source = "fn read() void {\n    var a: u32 = 1;\n    const b = a;\n}\n";

    try expect_message(.zig, &.{ .source = source, .text = "alias of a" });
}

test "a zig variable started from a name is a new variable" {
    const iterated = "fn tally(iterator: Iterator) u32 {\n    var rest = iterator;\n" ++
        "    var total: u32 = 0;\n\n    while (rest.next()) |_| total += 1;\n\n" ++
        "    return total;\n}\n";

    const modified = "fn limited() Limits {\n    var limits = limits_test;\n\n" ++
        "    limits.depth_max = 2;\n\n    return limits;\n}\n";

    try testing.expect_quiet(@This(), .zig, iterated);
    try testing.expect_quiet(@This(), .zig, modified);
}

test "a zig comptime variable frozen into a constant is not an alias" {
    const frozen = "fn kebab_of(comptime snake: []const u8) []const u8 {\n    comptime {\n" ++
        "        var buffer: [snake.len]u8 = snake[0..snake.len].*;\n\n" ++
        "        buffer[0] = '-';\n\n        const kebab = buffer;\n\n" ++
        "        return &kebab;\n    }\n}\n";

    const runtime = "fn read() void {\n    var buffer: [2]u8 = undefined;\n\n" ++
        "    buffer[0] = 1;\n\n    const held = buffer;\n\n    use(&held);\n}\n";

    try testing.expect_quiet(@This(), .zig, frozen);
    try expect_message(.zig, &.{ .source = runtime, .text = "alias of buffer" });
}

test "a zig constant frozen to lend its bytes past the block is not an alias" {
    const lent = "fn numeric() [:0]const u8 {\n    const text = text: {\n" ++
        "        var buffer: [11]u8 = @splat(0);\n\n        buffer[0] = '1';\n\n" ++
        "        const final = buffer;\n\n        break :text final[0..1 :0];\n    };\n\n" ++
        "    return text;\n}\n";

    const used = "fn numeric() void {\n    var buffer: [11]u8 = @splat(0);\n\n" ++
        "    buffer[0] = '1';\n\n    const final = buffer;\n\n    use(final[0..1]);\n}\n";

    try testing.expect_quiet(@This(), .zig, lent);
    try expect_message(.zig, &.{ .source = used, .text = "alias of buffer" });
}

test "a source assigned later, directly or through its address, saves a snapshot" {
    const assigned = "package main\n\nfunc run(value int) int {\n\tcopied := value\n" ++
        "\tvalue = 5\n\treturn copied\n}\n";

    try testing.expect_quiet(@This(), .go, assigned);

    const addressed = "package main\n\nfunc run(value int) int {\n\tcopied := value\n" ++
        "\tp := &value\n\t*p = 5\n\treturn copied\n}\n";

    try testing.expect_quiet(@This(), .go, addressed);
}

test "an alias assigned again is a new variable" {
    const stepped = "package main\n\nfunc run(value int) int {\n\tm := value\n\tm += 1\n" ++
        "\treturn m\n}\n";

    try testing.expect_quiet(@This(), .go, stepped);

    const incremented = "package main\n\nfunc run(value int) int {\n\tm := value\n\tm++\n" ++
        "\treturn m\n}\n";

    try testing.expect_quiet(@This(), .go, incremented);
}

test "an alias reassigned in a target list or a nested block is a new variable" {
    const tuple = "package fixture\n\nrun :: proc(path: string) -> string {\n" ++
        "    p := path\n    p, _ = replace(p)\n    return p\n}\n";

    const nested = "fn run(i: usize) -> usize {\n    let mut end = i;\n" ++
        "    while ok(end) {\n        end += 1;\n    }\n    end\n}\n";

    const grouped = "fn run(&self, id: u32) -> u32 {\n    let mut held = self;\n" ++
        "    (held, id) = nearest(held, id);\n    held.len() + id\n}\n";

    const swapped = "function run(value, other) {\n    let held = value;\n" ++
        "    [held, other] = [other, held];\n    return held;\n}\n";

    const indexed = "def run(value):\n    held = value\n    table[held] = 3\n    return held\n";
    const keyword = "def run(value):\n    held = value\n    call(held=3)\n    return held\n";

    const declared = "package main\n\nfunc run(value int) int {\n\tif value > 1 {\n" ++
        "\t\terr := limit\n\t\treturn err\n\t}\n\tresult, err := other()\n" ++
        "\treturn result + err\n}\n";

    try testing.expect_quiet(@This(), .odin, tuple);
    try testing.expect_quiet(@This(), .rust, nested);
    try testing.expect_quiet(@This(), .rust, grouped);
    try testing.expect_quiet(@This(), .javascript, swapped);
    try expect_message(.python, &.{ .source = indexed, .text = "alias of value" });
    try expect_message(.python, &.{ .source = keyword, .text = "alias of value" });
    try expect_message(.go, &.{ .source = declared, .text = "alias of limit" });
}

test "a compile time definition or a path pattern names no variable" {
    const quiet = [_]struct { scylla.Language, []const u8 }{
        .{ .odin, "package p\n\nrun :: proc() -> f32 {\n    X :: rotate_x\n    return X(1)\n}\n" },
        .{ .go, "package p\n\nfunc run() int {\n\tconst most = limit\n\treturn most\n}\n" },
        .{ .rust, "fn run(self) -> bool {\n    let ExprConst = self;\n    true\n}\n" },
    };

    const judged = [_]struct { scylla.Language, []const u8 }{
        .{ .odin, "package p\n\nrun :: proc(x: int) -> int {\n    y := x\n    return y\n}\n" },
        .{ .go, "package p\n\nfunc run(x int) int {\n\ty := x\n\treturn y\n}\n" },
        .{ .rust, "fn run() -> u32 {\n    let guard = Abort;\n    guard.arm()\n}\n" },
    };

    for (quiet) |held| {
        try testing.expect_quiet(@This(), held[0], held[1]);
    }

    for (judged) |held| {
        try expect_count(held[0], held[1], 1);
    }
}

test "a javascript self is an alias of this" {
    const source = "function run() {\n    const self = this;\n    return self;\n}\n";

    try expect_message(.javascript, &.{ .source = source, .text = "alias of this" });
}

test "a python second order alias is an alias" {
    try expect_count(.python, "def run(value):\n    copy = value\n    x = copy\n    return x\n", 2);

    const member = "class Other:\n    def run(self):\n        a = self.a\n        b = a\n" ++
        "        return b\n";

    try expect_count(.python, member, 1);
}

test "a python name a nested function declares nonlocal is the outer binding" {
    const outer = "def handle(app):\n    seen_headers = None\n\n" ++
        "    def start(status, response_headers):\n        nonlocal seen_headers\n" ++
        "        seen_headers = response_headers\n\n    app(start)\n    return seen_headers\n";

    const local = "def start(status, response_headers):\n    headers = response_headers\n" ++
        "    return headers\n";

    try expect_count(.python, outer, 0);
    try expect_count(.python, local, 1);
}

test "a python loop variable is bound by the header alone" {
    const source = "def run(items):\n    for item in items:\n        first = item\n" ++
        "        other = first\n";

    try expect_count(.python, source, 1);
}

test "a compound assignment rebinds an alias" {
    const nullish = "function run(value, other) {\n    let held = value;\n    held ??= other;\n" ++
        "    return held;\n}\n";

    const cleared = "package main\n\nfunc run(value uint32) uint32 {\n\theld := value\n" ++
        "\theld &^= 4\n\treturn held\n}\n";

    const named = "def run(value, other):\n    held = value\n    if (held := other):\n" ++
        "        return held\n    return held\n";

    try testing.expect_quiet(@This(), .javascript, nullish);
    try testing.expect_quiet(@This(), .go, cleared);
    try testing.expect_quiet(@This(), .python, named);
}

test "vector to array coercion changes representation" {
    const source = "const Lanes = @Vector(8, u8);\n" ++
        "fn bytes() void {\n    const lanes: Lanes = @splat(1);\n" ++
        "    const array: [8]u8 = lanes;\n    consume(array);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "an explicit annotation does not excuse a same representation alias" {
    const source = "fn bytes() void {\n    const original: [8]u8 = undefined;\n" ++
        "    const alias: [8]u8 = original;\n    consume(alias);\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a python builtin type is a type alias" {
    const source = "def run():\n    Alias = int\n    alias_two = str\n    listed = list\n" ++
        "    return Alias, alias_two, listed\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a value a python with statement binds is not aliased" {
    const bound = "def run(value):\n    with open(value) as handle:\n        reader = handle\n" ++
        "        return reader\n";

    const outer = "def run(value):\n    with open(value) as handle:\n        reader = value\n" ++
        "        return reader, handle\n";

    try testing.expect_quiet(@This(), .python, bound);
    try expect_message(.python, &.{ .source = outer, .text = "alias of value" });
}

test "a zig declaration that coerces to another type is not an alias" {
    const tagged = "const Tag = enum { a, b };\nconst Value = union(Tag) { a: u32, b: u32 };\n\n" ++
        "fn c2(v: Value) Tag {\n    const tag: Tag = v;\n    return tag;\n}\n";

    const widened = "fn c1(x: u8) void {\n    const wide: u32 = x;\n    use(wide);\n}\n";
    const same = "fn c3(x: u32) void {\n    const same: u32 = x;\n    use(same);\n}\n";
    const untyped = "fn c4() void {\n    const x = 5;\n    const wide: u64 = x;\n" ++
        "    use(wide);\n}\n";

    try testing.expect_quiet(@This(), .zig, tagged);
    try testing.expect_quiet(@This(), .zig, widened);
    try expect_message(.zig, &.{ .source = same, .text = "alias of x" });
    try expect_message(.zig, &.{ .source = untyped, .text = "alias of x" });
}

test "an odin declaration that converts to another type is not an alias" {
    const quiet = [_][]const u8{
        "f :: proc(c: u8) -> simd.u8x16 {\n    wide: simd.u8x16 = c\n    return wide + wide\n}\n",
        "f :: proc(c: f32) -> f32 {\n    v: [4]f32 = c\n    return v.x + v.y\n}\n",
        "f :: proc(c: int) -> any {\n    held: any = c\n    return held\n}\n",
        "Base :: struct {}\n\nf :: proc(n: ^$T) -> ^Base {\n    base: ^Base = n\n" ++
            "    return base\n}\n",
        "g :: proc(x: $T) -> T {\n    return x\n}\n\nf :: proc() -> int {\n" ++
            "    p: proc(int) -> int = g\n    return p(1)\n}\n",
    };

    const reported = [_][]const u8{
        "f :: proc(c: u8) -> u8 {\n    copied: u8 = c\n    return copied + copied\n}\n",
        "f :: proc(c: u8) -> u8 {\n    copied: byte = c\n    return copied + copied\n}\n",
        "f :: proc(a, c: f32) -> f32 {\n    copied: f32 = c\n    return copied + a\n}\n",
        "f :: proc() -> int {\n    c := made()\n    copied: int = c\n    return copied\n}\n",
    };

    inline for (quiet) |source| {
        try testing.expect_quiet(@This(), .odin, "package p\n\n" ++ source);
    }

    inline for (reported) |source| {
        try expect_message(.odin, &.{
            .source = "package p\n\n" ++ source,
            .text = "alias of c",
        });
    }
}

test "a python assignment expression declares an alias" {
    const sources = [_][]const u8{
        "def run(value):\n    if (copied := value):\n        return copied\n",
        "def run(value):\n    work(copied := value)\n    return copied\n",
        "def run(value):\n    (copied := value)\n    return copied\n",
    };

    for (sources) |source| {
        try expect_message(.python, &.{ .source = source, .text = "alias of value" });
    }
}

test "a python rebinding of any tuple target is an update" {
    const later = "def run(pair, compute):\n    held, rest = pair\n    other = compute()\n" ++
        "    rest = other\n    return held, rest\n";

    const first = "def run(pair, compute):\n    held, rest = pair\n    other = compute()\n" ++
        "    held = other\n    return held, rest\n";

    try testing.expect_quiet(@This(), .python, later);
    try testing.expect_quiet(@This(), .python, first);
}

test "a python builtin constant is a value rather than a name" {
    const source = "def run():\n    held = NotImplemented\n    other = Ellipsis\n" ++
        "    flag = __debug__\n    return held, other, flag\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a name the header only reads is still aliased" {
    const iterated = "def run(items):\n    for item in items:\n        held = items\n" ++
        "        use(held, item)\n";

    const matched = "def run(error_type, handler):\n    try:\n        handler()\n" ++
        "    except error_type as error:\n        kind = error_type\n        use(kind, error)\n";

    const captured = "fn run(items: []const u32) void {\n    for (items) |item| {\n" ++
        "        const held = items;\n        use(held, item);\n    }\n}\n";

    const ranged = "package main\n\nfunc run(items []int) {\n\tfor _, item := range items {\n" ++
        "\t\theld := items\n\t\tuse(held, item)\n\t}\n}\n";

    try expect_message(.python, &.{ .source = iterated, .text = "alias of items" });
    try expect_message(.python, &.{ .source = matched, .text = "alias of error_type" });
    try expect_message(.zig, &.{ .source = captured, .text = "alias of items" });
    try expect_message(.go, &.{ .source = ranged, .text = "alias of items" });
}

test "a name the header binds is not aliased in any language" {
    const excepted = "def run(handler):\n    try:\n        handler()\n" ++
        "    except ValueError as error:\n        failure = error\n        use(failure)\n";

    const captured = "fn run(items: []const u32) void {\n    for (items) |item| {\n" ++
        "        const held = item;\n        use(held);\n    }\n}\n";

    const caught = "fn run() void {\n    read() catch |err| {\n        const failure = err;\n" ++
        "        use(@errorName(failure));\n    };\n}\n";

    const ranged = "package main\n\nfunc run(items []int) {\n\tfor _, item := range items {\n" ++
        "\t\theld := item\n\t\tuse(held)\n\t}\n}\n";

    const scripted = "function run(items) {\n    for (const item of items) {\n" ++
        "        const held = item;\n        use(held);\n    }\n    try {\n        read();\n" ++
        "    } catch (error) {\n        const failure = error;\n        use(failure);\n    }\n}\n";

    const matched = "pub fn run(items: &[u32], maybe: Option<u32>) {\n    for item in items {\n" ++
        "        let held = item;\n        use_it(held);\n    }\n" ++
        "    if let Some(value) = maybe {\n        let held = value;\n        use_it(held);\n" ++
        "    }\n}\n";

    const looped = "package probe\n\nrun :: proc(items: []u32) {\n\tfor item in items {\n" ++
        "\t\theld := item\n\t\tuse(held)\n\t}\n}\n";

    try testing.expect_quiet(@This(), .python, excepted);
    try testing.expect_quiet(@This(), .zig, captured);
    try testing.expect_quiet(@This(), .zig, caught);
    try testing.expect_quiet(@This(), .go, ranged);
    try testing.expect_quiet(@This(), .javascript, scripted);
    try testing.expect_quiet(@This(), .rust, matched);
    try testing.expect_quiet(@This(), .odin, looped);
}

test "a python variable bound across branches is one variable" {
    const branched = "def pick(member, author):\n    if member is None:\n" ++
        "        target = author.main\n    else:\n        target = member\n    return target\n";

    const matched = "def pick(kind, first, fallback):\n    match kind:\n        case 1:\n" ++
        "            target = first\n        case _:\n            target = fallback\n" ++
        "    return target\n";

    const nested = "def pick(member):\n    def inner():\n        target = 1\n" ++
        "        return target\n    target = member\n    return target, inner\n";

    try testing.expect_quiet(@This(), .python, branched);
    try testing.expect_quiet(@This(), .python, matched);
    try expect_message(.python, &.{ .source = nested, .text = "alias of member" });
}

test "a python second name needed by an inner scope that shadows the source is exempt" {
    const method_self = "class Server:\n    def start(self):\n        gateway = self\n\n" ++
        "        class Handler:\n            def do_GET(self):\n" ++
        "                return gateway.port\n\n        return Handler\n";

    const class_attribute = "def make(registry):\n    held = registry\n\n    class Base:\n" ++
        "        registry = held\n\n    return Base\n";

    const unused_shadow = "class Server:\n    def start(self):\n        gateway = self\n" ++
        "        return gateway.port\n";

    try testing.expect_quiet(@This(), .python, method_self);
    try testing.expect_quiet(@This(), .python, class_attribute);
    try expect_message(.python, &.{ .source = unused_shadow, .text = "alias of self" });
}

test "TIGER-583 a second name read in the enclosing scope is not needed by the inner one" {
    const default = "def run(registry):\n    held = registry\n\n" ++
        "    def inner(registry=held):\n        return registry\n\n    return inner\n";

    const lambda = "def run(registry):\n    held = registry\n" ++
        "    return lambda registry=held: registry\n";

    const swept = "def run(registry):\n    held = registry\n\n" ++
        "    def inner(registry=[held for _ in range(2)]):\n        return registry\n\n" ++
        "    return inner\n";

    const nested = "def run(registry):\n    held = registry\n\n" ++
        "    def inner():\n        registry = 1\n\n        def deep():\n" ++
        "            return held\n\n        return registry, deep\n\n    return inner\n";

    try testing.expect_anchors(@This(), .python, default, &.{.{ 2, 12 }});
    try testing.expect_anchors(@This(), .python, lambda, &.{.{ 2, 12 }});
    try testing.expect_anchors(@This(), .python, swept, &.{.{ 2, 12 }});
    try testing.expect_quiet(@This(), .python, nested);
}

test "TIGER-584 a class under a second name that is no lowercase local is an alias" {
    const head = "class Span:\n    pass\n\n\ndef run(items):\n";
    const lowered = head ++ "    _span = Span\n    return [_span() for _ in items]\n";
    const paired = head ++ "    Alias = Span\n    return [Alias() for _ in items]\n";
    const private = head ++ "    _Span = Span\n    return [_Span() for _ in items]\n";
    const trailing = head ++ "    Span_ = Span\n    return [Span_() for _ in items]\n";

    try testing.expect_quiet(@This(), .python, lowered);
    try testing.expect_quiet(@This(), .python, paired);
    try testing.expect_anchors(@This(), .python, private, &.{.{ 6, 13 }});
    try testing.expect_anchors(@This(), .python, trailing, &.{.{ 6, 13 }});
}

test "TIGER-1796 a python annotated assignment with a value is a write" {
    const head = "def run(start, work):\n    code = start\n    work(code)\n";
    const bare = head ++ "    code: int\n    work(code)\n";
    const nested = head ++ "    if work(1):\n        code: int = 2\n    work(code)\n";
    const plain = head ++ "    code: int = 2\n    work(code)\n";

    try testing.expect_anchors(@This(), .python, bare, &.{.{ 2, 12 }});
    try testing.expect_quiet(@This(), .python, nested);
    try testing.expect_quiet(@This(), .python, plain);
}

test "TIGER-1798 a python class body binding leaves the alias of the function alone" {
    const head = "def run(start):\n    code = start\n\n    class Box:\n";
    const tail = "\n    return code, Box\n";
    const annotated = head ++ "        code: int = 2\n" ++ tail;
    const plain = head ++ "        code = 2\n" ++ tail;
    const outer = "class Outer:\n    def run(self, start):\n        code = start\n" ++
        "        self.work(code)\n        code = 2\n        return code\n";

    try testing.expect_anchors(@This(), .python, annotated, &.{.{ 2, 12 }});
    try testing.expect_anchors(@This(), .python, plain, &.{.{ 2, 12 }});
    try testing.expect_quiet(@This(), .python, outer);
}

test "a python class bound to a lowercase local is a type reference" {
    const quiet = "class OrderForm:\n    pass\n\n\nclass custom_form:\n    pass\n\n\n" ++
        "def build():\n    form_class = OrderForm\n    other_class = custom_form\n" ++
        "    return form_class, other_class\n";

    const value = "def build(order_form):\n    held = order_form\n    return held\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_message(.python, &.{ .source = value, .text = "alias of order_form" });
}

test "TIGER-1703 a rust closure above the alias has released the source" {
    const spent = "fn run(mut id: u32) -> (u32, u32) {\n    let mut bump = || id += 1;\n" ++
        "    bump();\n    let held = id;\n    (held, id)\n}\n";

    const later = "fn run(mut id: u32) -> (u32, u32) {\n    let held = id;\n" ++
        "    let mut bump = || id += 1;\n    bump();\n    (held, id)\n}\n";

    try testing.expect_anchors(@This(), .rust, spent, &.{.{ 4, 16 }});
    try testing.expect_quiet(@This(), .rust, later);
}

test "TIGER-1848 a source that settles after a write reports only the later aliases" {
    const source = "def run(value, other):\n    first = value\n    value = other\n" ++
        "    second = value\n    third = value\n    fourth = other\n" ++
        "    return first, second, third, fourth\n";

    const closure = "def run(value):\n    first = value\n    second = value\n\n" ++
        "    def move():\n        nonlocal value\n        value = 1\n\n" ++
        "    third = value\n    return first, second, third, move\n";

    const private = "def run(__value):\n    first = __value\n    __value = 1\n" ++
        "    second = __value\n    return first, second\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 4, 14 },
        .{ 5, 13 },
        .{ 6, 14 },
    });
    try testing.expect_quiet(@This(), .python, closure);
    try testing.expect_anchors(@This(), .python, private, &.{.{ 4, 14 }});
}

test "saving a variable that moves later is a snapshot in zig and python" {
    const zig_loop = "fn scan(text: []const u8) []const u8 {\n    var index: usize = 0;\n" ++
        "    const start = index;\n\n    while (index < text.len) {\n        index += 1;\n" ++
        "    }\n\n    return text[start..index];\n}\n";

    const zig_reset = "fn merge(limit: u32) u32 {\n    var count: u32 = limit;\n" ++
        "    const count_duplicates = count;\n    count = 0;\n" ++
        "    return count + count_duplicates;\n}\n";

    const python = "def forward(x):\n    residual = x\n    x = layer(x)\n" ++
        "    return x + residual\n";

    const nested_py = "def forward(x):\n    residual = x\n\n    def inner():\n        x = 5\n" ++
        "        return x\n\n    return residual, inner\n";

    try testing.expect_quiet(@This(), .zig, zig_loop);
    try testing.expect_quiet(@This(), .zig, zig_reset);
    try testing.expect_quiet(@This(), .python, python);
    try expect_message(.python, &.{ .source = nested_py, .text = "alias of x" });
}

test "a zig local binding to a file or struct constant is exempt while a function alias reports" {
    const quiet = "const console_port_base: u16 = 8000;\n\nconst Config = struct {\n" ++
        "    const limit: u32 = 10;\n\n    fn run() u32 {\n" ++
        "        const base = console_port_base;\n        const bound = limit;\n" ++
        "        return base + bound;\n    }\n};\n";

    const function_alias = "fn test_quorums_working() u32 {\n    return 1;\n}\n\n" ++
        "fn run() u32 {\n    const t = test_quorums_working;\n    return t();\n}\n";

    const file_variable = "var counter: u32 = 0;\n\nfn run() u32 {\n    const held = counter;\n" ++
        "    return held;\n}\n";

    const local_const = "fn run(param: u32) u32 {\n    const first: u32 = 1;\n" ++
        "    const second = first;\n    const third = param;\n    return second + third;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_message(.zig, &.{
        .source = function_alias,
        .text = "alias of test_quorums_working",
    });
    try expect_message(.zig, &.{ .source = file_variable, .text = "alias of counter" });
    try expect_count(.zig, local_const, 2);
}

test "TIGER-731 a mutating method reached through a field moves the source" {
    const head = "const List = struct {\n    len: u32,\n\n" ++
        "    fn append(self: *List, value: u32) void {\n        self.len += value;\n    }\n\n" ++
        "    fn total(self: *const List) u32 {\n        return self.len;\n    }\n};\n\n" ++
        "pub fn run(seed: Rows) u32 {\n    var rows = seed;\n    const before = rows;\n";

    const tail = "    return before.list.len + rows.list.len;\n}\n";
    const field = head ++ "    rows.list.append(1);\n" ++ tail;
    const element = head ++ "    rows.lists[0].append(1);\n" ++ tail;
    const optional = head ++ "    rows.list.?.append(1);\n" ++ tail;
    const reads = head ++ "    _ = rows.list.total();\n" ++ tail;

    try testing.expect_quiet(@This(), .zig, field);
    try testing.expect_quiet(@This(), .zig, element);
    try testing.expect_quiet(@This(), .zig, optional);
    try expect_message(.zig, &.{ .source = reads, .text = "alias of rows" });
}

test "TIGER-1703 a write to the source inside a closure makes the binding a snapshot" {
    const js_head = "export function run(sink, index) {\n    const start = index;\n";
    const js_tail = "    sink.push(start, index);\n}\n";

    const go = "package main\n\nfunc run(sink []int, index int) []int {\n\tstart := index\n" ++
        "\tbump := func() {\n\t\tindex = index + 1\n\t}\n\tbump()\n" ++
        "\treturn append(sink, start, index)\n}\n";

    const go_shadow = "package main\n\nfunc run(index int) int {\n\tstart := index\n" ++
        "\tbump := func(index int) int {\n\t\tindex = 3\n\t\treturn index\n\t}\n" ++
        "\treturn bump(1) + start\n}\n";

    const python = "def run(sink, index):\n    start = index\n\n    def bump():\n" ++
        "        nonlocal index\n        index = index + 1\n\n    bump()\n" ++
        "    sink.append((start, index))\n";

    const python_earlier = "def run(sink):\n    index = 0\n    index = read(index)\n\n" ++
        "    def bump():\n        nonlocal index\n        index += 1\n\n" ++
        "    start = index\n    bump()\n    sink.append((start, index))\n";

    const python_shadow = "def run(sink, index):\n    start = index\n\n    def bump():\n" ++
        "        index = 1\n        return index\n\n    sink.append((start, bump()))\n";

    const rust = "fn run(mut index: u32) -> u32 {\n    let start = index;\n" ++
        "    let mut bump = || index += 1;\n    bump();\n    start + index\n}\n";

    const js_quiet = [_][]const u8{
        "    const bump = () => {\n        index = index + 1;\n    };\n    bump();\n",
        "    const bump = () => index++;\n    bump();\n",
        "    function bump() {\n        index += 1;\n    }\n    bump();\n",
    };

    inline for (js_quiet) |body| {
        try testing.expect_quiet(@This(), .javascript, js_head ++ body ++ js_tail);
    }

    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .python, python_earlier);
    try testing.expect_quiet(@This(), .rust, rust);
    try expect_count(.go, go_shadow, 1);

    const js_shadow = js_head ++ "    const bump = () => {\n        let index = 0;\n" ++
        "        index = index + 1;\n        return index;\n    };\n    bump();\n" ++ js_tail;

    try expect_count(.javascript, js_shadow, 1);
    try expect_count(.python, python_shadow, 1);
}

test "TIGER-1089 a script variable that shadows a built-in constant is aliased" {
    const parameter = "export function run(NaN, sink) {\n    const missing = NaN;\n" ++
        "    sink.push(missing);\n}\n";

    const local = "export function run(read, sink) {\n    let Infinity = read();\n" ++
        "    const endless = Infinity;\n    sink.push(endless);\n}\n";

    const arrow = "export function run(sink) {\n    return (undefined) => {\n" ++
        "        const nothing = undefined;\n        sink.push(nothing);\n    };\n}\n";

    for ([_][]const u8{ parameter, local, arrow }) |source| {
        try expect_count(.javascript, source, 1);
        try expect_count(.typescript, source, 1);
    }
}

test "TIGER-1848 a python name under global or nonlocal updates the outer binding" {
    const quiet = "total = 0\n\n\ndef count(value):\n    global total\n    total = value\n\n\n" ++
        "def create(value):\n    global created\n    created = value\n    created = value\n\n\n" ++
        "def outer(value):\n    held = 0\n\n    def inner():\n        nonlocal held\n" ++
        "        held = value\n\n    inner()\n    return held\n\n\n" ++
        "class Box:\n    def fill(self, value):\n        global __size\n" ++
        "        __size = value\n";

    const reported = "def outer(value):\n    global total\n    held = value\n" ++
        "    return held\n\n\ndef after(value):\n    held = value\n    use(held)\n    del held\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, reported, 2);
}

test "a zig binding saved before mutating a var by address, method, or field is a snapshot" {
    const by_address = "fn scan(text: []const u8) []const u8 {\n    var cursor: usize = 0;\n" ++
        "    const start = cursor;\n    skip(text, &cursor);\n" ++
        "    return text[start..cursor];\n}\n";

    const by_method = "fn grow() u32 {\n    var rows: List = .{};\n" ++
        "    const before = rows;\n    rows.push(1);\n" ++
        "    return diff(before, rows);\n}\n";

    const by_local_method = "const List = struct {\n    len: u32 = 0,\n\n" ++
        "    fn push(self: *List, item: u32) void {\n        self.len += item;\n    }\n};\n\n" ++
        "fn grow() u32 {\n    var rows: List = .{};\n    const before = rows;\n" ++
        "    rows.push(1);\n    return rows.len - before.len;\n}\n";

    const by_field = "fn bump() u32 {\n    var state: State = .{};\n" ++
        "    const before = state;\n    state.count += 1;\n" ++
        "    return state.count - before.count;\n}\n";

    const const_address = "fn bad(text: []const u8) u32 {\n    const cursor: u32 = 0;\n" ++
        "    const start = cursor;\n    read(text, &cursor);\n    return start;\n}\n";

    const bitand = "fn bad(mask: u32) u32 {\n    var cursor: u32 = 1;\n" ++
        "    const start = cursor;\n    const kept = mask & cursor;\n" ++
        "    return start + kept;\n}\n";

    const field_read = "fn bad() List {\n    var rows: List = .{};\n" ++
        "    const before = rows;\n    _ = rows.len;\n    return before;\n}\n";

    const const_method = "const List = struct {\n    len: u32 = 0,\n\n" ++
        "    fn count(self: *const List) u32 {\n        return self.len;\n    }\n};\n\n" ++
        "fn bad() u32 {\n    var rows: List = .{};\n    const before = rows;\n" ++
        "    _ = rows.count();\n    return before.len;\n}\n";

    const unread_after = "fn bad(text: []const u8) void {\n    var cursor: usize = 0;\n" ++
        "    const start = cursor;\n    use(start);\n    skip(text, &cursor);\n}\n";

    try testing.expect_quiet(@This(), .zig, by_address);
    try testing.expect_quiet(@This(), .zig, by_method);
    try testing.expect_quiet(@This(), .zig, by_local_method);
    try testing.expect_quiet(@This(), .zig, by_field);
    try expect_message(.zig, &.{ .source = const_address, .text = "alias of cursor" });
    try expect_message(.zig, &.{ .source = bitand, .text = "alias of cursor" });
    try expect_message(.zig, &.{ .source = field_read, .text = "alias of rows" });
    try expect_message(.zig, &.{ .source = const_method, .text = "alias of rows" });
    try expect_message(.zig, &.{ .source = unread_after, .text = "alias of cursor" });
}

test "TIGER-1085 javascript update, pattern, and for-in/for-of writes count as reassignment" {
    const source = "function run(index, cursor, remaining, current, key, " ++
        "source, list, table) {\n" ++
        "    const a = index;\n    ++index;\n" ++
        "    const b = cursor;\n    table[cursor++] = 1;\n" ++
        "    let r = remaining;\n    while (r-- > 0) { use(r); }\n" ++
        "    let c = cursor;\n    while (more()) c++;\n" ++
        "    let d = cursor;\n    switch (key) { case 1: d++; break; }\n" ++
        "    let e = cursor\n    e++\n" ++
        "    const prev = current;\n    ({ current } = source);\n" ++
        "    const prev2 = current;\n    ({ other: current } = source);\n" ++
        "    const prev3 = current;\n    [current = 1] = list;\n" ++
        "    const prev4 = current;\n    for (current of list) {}\n" ++
        "    const prev5 = key;\n    for (key in table) {}\n" ++
        "    return [a, b, c, d, e, prev, prev2, prev3, prev4, prev5];\n" ++
        "}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "TIGER-1086 javascript strict equality and typeof queries do not silence aliases" {
    const js_source = "function check(input, other) {\n" ++
        "    const value = input;\n" ++
        "    if (typeof input === \"number\") return typeof value === \"string\";\n" ++
        "    return value === other || value !== other;\n" ++
        "}\n";

    const ts_source = "function copy_args(args: Record<string, number>) {\n" ++
        "    const held = args;\n" ++
        "    const copy: typeof args = {};\n" ++
        "    return [held, copy];\n" ++
        "}\n";

    try testing.expect_anchors(@This(), .javascript, js_source, &.{.{ 2, 19 }});
    try testing.expect_anchors(@This(), .typescript, ts_source, &.{.{ 2, 18 }});
}

test "TIGER-1087 javascript rebinding and reassignment resolve by semantic binding" {
    const reported = "function check(resource, value, checks, other) {\n" ++
        "    const r = resource;\n" ++
        "    { const resource = 2; use(resource); }\n" ++
        "    const held = value;\n" ++
        "    { const held = 2; use(held); }\n" ++
        "    const visible = checks;\n" ++
        "    class Panel { checks = visible; }\n" ++
        "    { let value = other; use(value); }\n" ++
        "    return [r, held, Panel];\n" ++
        "}\n";

    const variable_updates = "function pick(kind, data, other, value) {\n" ++
        "    if (kind) {\n        var held = data;\n    } else {\n" ++
        "        var held = other;\n    }\n" ++
        "    var value = other;\n" ++
        "    return [held, value];\n" ++
        "}\n";

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 2, 15 },
        .{ 4, 18 },
        .{ 6, 21 },
        .{ 8, 19 },
    });

    try testing.expect_quiet(@This(), .javascript, variable_updates);
}

test "TIGER-1088 javascript declarator lists and switch cases are not binding headers" {
    const reported = "function parse(op, kind) {\n" ++
        "    var begin = read(), end = begin;\n" ++
        "    switch (kind) {\n" ++
        "        case 1:\n" ++
        "            const trigger = op.trigger;\n" ++
        "            const unhandled = trigger;\n" ++
        "            return [end, unhandled];\n" ++
        "    }\n" ++
        "    return [end];\n" ++
        "}\n";

    const quiet = "function walk(list) {\n" ++
        "    for (const item of list) {\n" ++
        "        const captured = item;\n" ++
        "        use(captured);\n" ++
        "    }\n" ++
        "    try { run(); } catch (err) {\n" ++
        "        const saved = err;\n" ++
        "        return saved;\n" ++
        "    }\n" ++
        "}\n";

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 2, 31 },
        .{ 6, 31 },
    });

    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "TIGER-1089 javascript built-in constants NaN, Infinity, and undefined stay quiet" {
    const source = "function limits() {\n" ++
        "    const missing = NaN;\n" ++
        "    const endless = Infinity;\n" ++
        "    const nothing = undefined;\n" ++
        "    return [missing, endless, nothing];\n" ++
        "}\n";

    try testing.expect_quiet(@This(), .javascript, source);
    try testing.expect_quiet(@This(), .typescript, source);
}

test "TIGER-1099 typescript primitive type words in value position report as aliases" {
    const source = "function make(object: unknown, string: unknown, number: unknown) {\n" ++
        "    const light = object;\n" ++
        "    const label = string;\n" ++
        "    const total = number;\n" ++
        "    return [light, label, total];\n" ++
        "}\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 2, 19 },
        .{ 3, 19 },
        .{ 4, 19 },
    });
}

test "TIGER-1121 title-case type aliases reject underscores outside odin and handle unicode" {
    const reported = "function check(Other, Base_Value, ReactPropTypesSecret) {\n" ++
        "    const Alias_Name = Other;\n" ++
        "    const AliasName = Base_Value;\n" ++
        "    var ReactPropTypesSecret_1 = ReactPropTypesSecret;\n" ++
        "    return [Alias_Name, AliasName, ReactPropTypesSecret_1];\n" ++
        "}\n";

    const unicode_quiet = "function check(Ölwert) {\n" ++
        "    const Ärger = Ölwert;\n" ++
        "    return Ärger;\n" ++
        "}\n";

    const odin_quiet = "package main\n\nrun :: proc(Base_Type: typeid) {\n" ++
        "    Alias_Type := Base_Type\n    use(Alias_Type)\n}\n";

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 2, 24 },
        .{ 3, 23 },
        .{ 4, 34 },
    });

    try testing.expect_quiet(@This(), .javascript, unicode_quiet);
    try testing.expect_quiet(@This(), .odin, odin_quiet);
}

test "TIGER-1507 parenthesized single-name values still report as aliases" {
    const python = "def run(value):\n    grouped = (value)\n    nested = ((value))\n" ++
        "    single_tuple = (value,)\n    return grouped, nested, single_tuple\n";

    const source_javascript = "function run(value) {\n    const grouped = (value);\n" ++
        "    const nested = ((value));\n    return [grouped, nested];\n}\n";

    const go = "package main\n\nfunc run(value int) int {\n\tgrouped := (value)\n" ++
        "\treturn grouped\n}\n";

    const rust = "fn run(value: u32) -> (u32, (u32,)) {\n    let grouped = (value);\n" ++
        "    let tuple = (value,);\n    (grouped, tuple)\n}\n";

    const zig = "fn run(total: u32) u32 {\n    const grouped = (total);\n    return grouped;\n}\n";

    const odin = "package main\n\nrun :: proc(value: int) -> int {\n" ++
        "    grouped := (value)\n    return grouped\n}\n";

    try expect_count(.python, python, 2);
    try expect_count(.javascript, source_javascript, 2);
    try expect_count(.go, go, 1);
    try expect_count(.rust, rust, 1);
    try expect_count(.zig, zig, 1);
    try expect_count(.odin, odin, 1);
}

test "TIGER-1514 closure writes to captured aliases exempt while shadowing reports" {
    const go_write = "package main\n\nfunc closureWrite(start int) int {\n\tcode := start\n" ++
        "\tset := func(value int) {\n\t\tcode = value\n\t}\n\tset(3)\n\treturn code\n}\n";

    const go_shadow = "package main\n\nfunc closureShadow(start int) int {\n\tcode := start\n" ++
        "\tset := func(code int) int {\n\t\tcode = 3\n\t\treturn code\n\t}\n" ++
        "\treturn set(1) + code\n}\n";

    const py_write = "def closure_write(start):\n    code = start\n\n" ++
        "    def set_code(value):\n        nonlocal code\n        code = value\n\n" ++
        "    set_code(3)\n    return code\n";

    const py_shadow = "def closure_shadow(start):\n    code = start\n\n" ++
        "    def set_code(value):\n        code = value + 1\n        return code\n\n" ++
        "    set_code(3)\n    return code\n";

    const js_write = "function closureWrite(start) {\n    let code = start;\n" ++
        "    const set = (value) => { code = value; };\n    set(3);\n    return code;\n}\n";

    const js_shadow = "function closureShadow(start) {\n    const code = start;\n" ++
        "    const set = () => { let code = 1; code = 2; return code; };\n" ++
        "    return set() + code;\n}\n";

    const rust_write = "fn closure_write(start: u32) -> u32 {\n    let mut code = start;\n" ++
        "    let mut set = |value: u32| code = value;\n    set(3);\n    code\n}\n";

    try testing.expect_quiet(@This(), .go, go_write);
    try expect_count(.go, go_shadow, 1);
    try testing.expect_quiet(@This(), .python, py_write);
    try expect_count(.python, py_shadow, 1);
    try testing.expect_quiet(@This(), .javascript, js_write);
    try expect_count(.javascript, js_shadow, 1);
    try testing.expect_quiet(@This(), .rust, rust_write);
}

test "TIGER-1515 rust let mut copy is exempt while immutable let alias reports" {
    const quiet = "fn edit(pair: Pair, items: Vec<u32>) -> (Pair, Vec<u32>) {\n" ++
        "    let mut copy = pair;\n    copy.attr = 5;\n" ++
        "    let mut list = items;\n    list.push(1);\n" ++
        "    (copy, list)\n}\n";

    const reported = "fn read(pair: Pair) -> Pair {\n    let copy = pair;\n    copy\n}\n";

    try testing.expect_quiet(@This(), .rust, quiet);
    try expect_count(.rust, reported, 1);
}

test "a rust constant or static inside a function is no alias" {
    const source =
        \\extern "C" fn held() {}
        \\
        \\fn run() {
        \\    #[used]
        \\    static _KEPT: extern "C" fn() = held;
        \\    const _SAME: extern "C" fn() = held;
        \\    let named = held;
        \\    named();
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 7, 17 }});
}

test "TIGER-1764 a rust ref mut binding is a second name for the source it borrows" {
    const reported = "fn edit(mut pair: Pair, mut items: Vec<u32>, mut count: u32) -> usize {\n" ++
        "    let ref mut held = pair;\n    held.attr = 5;\n" ++
        "    let ref mut typed: Pair = pair;\n    typed.attr = 6;\n" ++
        "    let ref mut whole @ _ = pair;\n    whole.attr = 7;\n" ++
        "    let ref mut list = items;\n    list.push(1);\n" ++
        "    let ref mut step = count;\n    *step += 1;\n    count = 7;\n" ++
        "    items.len()\n}\n";

    const quiet = "fn edit(pair: Pair, items: Vec<u32>) -> usize {\n" ++
        "    let mut held: Pair = pair;\n    held.attr = 5;\n" ++
        "    let mut list @ _ = items;\n    list.push(1);\n    list.len()\n}\n";

    try testing.expect_anchors(@This(), .rust, reported, &.{
        .{ 2, 24 },
        .{ 4, 31 },
        .{ 6, 29 },
        .{ 8, 24 },
        .{ 10, 24 },
    });
    try testing.expect_quiet(@This(), .rust, quiet);
}

test "grouping parentheses around a rust pattern change no report" {
    const patterns = [_]struct { count: u32, text: []const u8 }{
        .{ .count = 1, .text = "held" },
        .{ .count = 1, .text = "ref held" },
        .{ .count = 1, .text = "ref mut held" },
        .{ .count = 1, .text = "ref mut held @ _" },
        .{ .count = 0, .text = "mut held" },
        .{ .count = 0, .text = "mut held @ _" },
        .{ .count = 0, .text = "Pair(ref mut held, _)" },
        .{ .count = 0, .text = "_" },
    };

    const groups = [_][2][]const u8{
        .{ "", "" },
        .{ "(", ")" },
        .{ "((", "))" },
        .{ "((", ")): Pair" },
    };

    inline for (patterns) |pattern| {
        inline for (groups) |group| {
            const source = "fn edit(mut pair: Pair) -> u32 {\n    let " ++ group[0] ++
                pattern.text ++ group[1] ++ " = pair;\n    pair.0\n}\n";

            errdefer std.debug.print("{s}", .{source});

            try expect_count(.rust, source, pattern.count);
        }
    }
}

test "a rust pattern outside a let or inside the value it matches binds no alias" {
    const quiet = "fn edit((ref mut first): Pair, mut pair: Pair, held_by: &mut Pair) -> u32 {\n" ++
        "    match pair {\n        (ref mut held) => held.0 = 5,\n    }\n" ++
        "    if let (ref mut held) = pair {\n        held.0 = 6;\n    }\n" ++
        "    let edit = |(ref mut held): Pair| held.0 = 7;\n    edit(pair);\n" ++
        "    let ((ref mut held), _) = (pair, 1);\n    held.0 = 8;\n" ++
        "    let &mut (ref mut held) = held_by;\n    held.0 = 9;\n" ++
        "    first.0 = 5;\n    first.0 + pair.0\n}\n";

    const reported = "fn edit(mut pair: Pair) -> u32 {\n    let (ref mut held) = pair;\n" ++
        "    held.0 = 5;\n    let ((kept)) = pair;\n    kept.0\n}\n";

    try testing.expect_quiet(@This(), .rust, quiet);
    try testing.expect_anchors(@This(), .rust, reported, &.{ .{ 2, 26 }, .{ 4, 20 } });
}

test "TIGER-1516 go and odin struct or fixed array value copies mutating members are exempt" {
    const go_quiet = "package main\n\ntype Pair struct { attr int }\n\n" ++
        "func (p Pair) withAttr(attr int) Pair {\n\tdup := p\n\tdup.attr = attr\n" ++
        "\treturn dup\n}\n\n" ++
        "func editArray(arr [4]int) [4]int {\n\tdup := arr\n\tdup[0] = 5\n\treturn dup\n}\n\n" ++
        "func editLiteral() Pair {\n\tp := Pair{attr: 1}\n\tdup := p\n\tdup.attr = 5\n" ++
        "\treturn dup\n}\n";

    const go_reported = "package main\n\ntype Pair struct { attr int }\n\n" ++
        "func (p *Pair) withAttr(attr int) *Pair {\n\tdup := p\n\tdup.attr = attr\n" ++
        "\treturn dup\n}\n\n" ++
        "func editSlice(items []int) []int {\n\tdup := items\n\tdup[0] = 5\n" ++
        "\treturn dup\n}\n\n" ++
        "func (p Pair) readAttr() int {\n\tdup := p\n\treturn dup.attr\n}\n";

    const odin_quiet = "package main\n\nPair :: struct { attr: int }\n\n" ++
        "with_attr :: proc(pair: Pair, attr: int) -> Pair {\n" ++
        "    copy := pair\n    copy.attr = attr\n    return copy\n}\n\n" ++
        "edit_array :: proc(arr: [4]int) -> [4]int {\n" ++
        "    copy := arr\n    copy[0] = 5\n    return copy\n}\n";

    const odin_reported = "package main\n\nPair :: struct { attr: int }\n\n" ++
        "with_ptr :: proc(pair: ^Pair, attr: int) -> ^Pair {\n" ++
        "    copy := pair\n    copy.attr = attr\n    return copy\n}\n\n" ++
        "edit_slice :: proc(items: []int) -> []int {\n" ++
        "    copy := items\n    copy[0] = 5\n    return copy\n}\n";

    try testing.expect_quiet(@This(), .go, go_quiet);
    try expect_count(.go, go_reported, 3);
    try testing.expect_quiet(@This(), .odin, odin_quiet);
    try expect_count(.odin, odin_reported, 2);
}

test "TIGER-1860 an odin type name bound as a constant resolves to the array or struct it names" {
    const types = "package p\n\nPlain :: [4]u64\nFixed :: distinct [4]u64\n" ++
        "Pair :: struct { attr: int }\nNamed :: Pair\nFresh :: distinct Pair\n" ++
        "Slice :: distinct []u64\nPointer :: ^Pair\n\n";

    const array_edit = "    held := tmp\n    held[0] = 1\n    return held\n}\n\n";
    const field_edit = "    held := tmp\n    held.attr = 1\n    return held\n}\n\n";

    const quiet = types ++
        "a :: proc(tmp: Plain) -> Plain {\n" ++ array_edit ++
        "b :: proc(tmp: Fixed) -> Fixed {\n    held := tmp\n    carry: u64\n" ++
        "    held[0], carry = sub(tmp[0], 1)\n    return held\n}\n\n" ++
        "c :: proc(tmp: Named) -> Named {\n" ++ field_edit ++
        "d :: proc(tmp: Fresh) -> Fresh {\n" ++ field_edit;

    const reported = types ++
        "e :: proc(tmp: Slice) -> Slice {\n" ++ array_edit ++
        "f :: proc(tmp: Pointer) -> Pointer {\n" ++ field_edit;

    try testing.expect_quiet(@This(), .odin, quiet);
    try expect_count(.odin, reported, 2);
}

test "TIGER-1524 saved snapshot of a file-level mutable variable assigned elsewhere is exempt" {
    const zig_quiet = "var counter: u32 = 0;\n\nfn restore() void {\n    counter += 1;\n}\n\n" ++
        "fn check() bool {\n    const current = counter;\n    restore();\n" ++
        "    return current != counter;\n}\n";

    const go_quiet = "package main\n\nvar counter = 0\n\nfunc restore() {\n\tcounter++\n}\n\n" ++
        "func check() func() bool {\n\tcurrent := counter\n" ++
        "\treturn func() bool { return current != counter }\n}\n";

    const go_unassigned = "package main\n\nvar counter = 0\n\nfunc check() int {\n" ++
        "\tcurrent := counter\n\treturn current\n}\n";

    const js_quiet = "let counter = 0;\nfunction restore() { counter += 1; }\n" ++
        "function check() {\n    const current = counter;\n    restore();\n" ++
        "    return current !== counter;\n}\n";

    const js_const = "const counter = 0;\nfunction check() {\n    const current = counter;\n" ++
        "    return current;\n}\n";

    const py_quiet = "counter = 0\n\n\ndef restore():\n    global counter\n    counter += 1\n\n" ++
        "\ndef check():\n    current = counter\n    restore()\n    return current != counter\n";

    const py_unassigned = "counter = 0\n\n\ndef check():\n    current = counter\n" ++
        "    return current\n";

    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try testing.expect_quiet(@This(), .go, go_quiet);
    try expect_count(.go, go_unassigned, 1);
    try testing.expect_quiet(@This(), .javascript, js_quiet);
    try expect_count(.javascript, js_const, 1);
    try testing.expect_quiet(@This(), .python, py_quiet);
    try expect_count(.python, py_unassigned, 1);
}

test "TIGER-1647 unresolved, qualified, and polymorphic reference types report in go and odin" {
    const go_reported = "package p\n\nimport (\n\t\"net/http\"\n\t\"sort\"\n)\n\n" ++
        "func f(header http.Header) {\n\tcopied := header\n\tcopied[\"a\"] = nil\n}\n\n" ++
        "func g(values sort.IntSlice) {\n\tcopied := values\n\tcopied[0] = 1\n}\n\n" ++
        "func h[S ~[]int](items S) {\n\tcopied := items\n\tcopied[0] = 1\n}\n";

    const odin_reported = "package p\n\n" ++
        "f :: proc(array: $A/[]$T) {\n\ta := array\n\ta[0], a[1] = a[1], a[0]\n}\n\n" ++
        "g :: proc(list: $A/[dynamic]$T) {\n\tl := list\n\tl[0] = l[1]\n}\n\n" ++
        "h :: proc(table: $M/map[$K]$V, key: K, value: V) {\n" ++
        "\tt := table\n\tt[key] = value\n}\n\n" ++
        "k :: proc(items: pkg.Slice) {\n\tc := items\n\tc[0] = 1\n}\n";

    const odin_fixed_poly = "package p\n\n" ++
        "f :: proc(array: $A/[4]$T) {\n\ta := array\n\ta[0] = a[1]\n}\n";

    try expect_count(.go, go_reported, 3);
    try expect_count(.odin, odin_reported, 4);
    try testing.expect_quiet(@This(), .odin, odin_fixed_poly);
}

test "TIGER-1648 python del of an alias does not count as reassignment" {
    const reported =
        \\def f(g):
        \\    x = [1]
        \\    y = x
        \\    g(x)
        \\    del y
        \\
        \\
        \\def h(g):
        \\    x = [1]
        \\    y = x
        \\    g(x, y)
        \\
        \\
        \\class T:
        \\    def test_check_reference(self):
        \\        x = make()
        \\        y = x
        \\        check(x)
        \\        del y
        \\
    ;

    const reassigned_after_del =
        \\def f(g):
        \\    x = [1]
        \\    y = x
        \\    del y
        \\    y = [2]
        \\    return g(x, y)
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 3, 9 },
        .{ 10, 9 },
        .{ 17, 13 },
    });
    try testing.expect_quiet(@This(), .python, reassigned_after_del);
}

test "TIGER-1860 a rust alias read while its source's name is taken is no second name" {
    const read_while_taken =
        \\fn same_block(div: u32) -> u32 {
        \\    let div_original = div;
        \\    let mut div = div << 1;
        \\    div >>= 1;
        \\    div_original + div
        \\}
        \\
        \\fn inner_block(count: u32) -> u32 {
        \\    let total = count;
        \\    let mut sum = 0;
        \\    for item in items() {
        \\        let count = item + 1;
        \\        sum += total + count;
        \\    }
        \\    sum
        \\}
        \\
        \\fn closure_reads(count: u32) -> u32 {
        \\    let total = count;
        \\    let add = |count: u32| count + total;
        \\    add(1)
        \\}
        \\
        \\fn arm_reads(count: u32) -> u32 {
        \\    let total = count;
        \\    match next() {
        \\        Some(count) => count + total,
        \\        None => 0,
        \\    }
        \\}
        \\
    ;

    const read_in_the_open =
        \\fn closure_does_not_read(count: u32) -> u32 {
        \\    let bump = |count: u32| count + 1;
        \\    let padding = 0;
        \\    let total = count;
        \\    let other = |count: u32| count + 1;
        \\    bump(1) + total + other(padding)
        \\}
        \\
        \\fn reads_before_the_shadow(count: u32) -> u32 {
        \\    let total = count;
        \\    let used = total + 1;
        \\    let count = used;
        \\    count
        \\}
        \\
        \\fn initializer_reads(count: u32) -> u32 {
        \\    let total = count;
        \\    let count = total + 1;
        \\    count
        \\}
        \\
        \\fn arm_does_not_read(count: u32) -> u32 {
        \\    let total = count;
        \\    let next = match next() {
        \\        Some(count) => count,
        \\        None => 0,
        \\    };
        \\    next + total
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .rust, read_while_taken);

    try testing.expect_anchors(@This(), .rust, read_in_the_open, &.{
        .{ 4, 17 },
        .{ 10, 17 },
        .{ 17, 17 },
        .{ 23, 17 },
    });
}

test "TIGER-1860 a rust macro reads an alias when its tokens name it" {
    const named_in_a_macro =
        \\fn in_the_arguments(count: u32) {
        \\    let total = count;
        \\    let count = 3;
        \\    record!(count, total);
        \\}
        \\
        \\fn in_a_nested_macro(count: u32) {
        \\    let total = count;
        \\    let count = 3;
        \\    record!("nothing", count, inner!(total));
        \\}
        \\
        \\fn in_a_format_string(count: u32) {
        \\    let total = count;
        \\    for item in items() {
        \\        let count = item + 1;
        \\        println!("{count} of {total}");
        \\    }
        \\}
        \\
    ;

    const absent_from_the_macro =
        \\fn before_the_shadow(count: u32) -> u32 {
        \\    let total = count;
        \\    println!("{total}");
        \\    let count = 3;
        \\    count + 1
        \\}
        \\
        \\fn another_name(count: u32) {
        \\    let total = count;
        \\    let count = 2;
        \\    record!("nothing", count, inner!(count));
        \\}
        \\
        \\fn renamed_before_the_macro(count: u32) {
        \\    let total = count;
        \\    let total = widened(total);
        \\    let count = 2;
        \\    record!(count, total);
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .rust, named_in_a_macro);

    try testing.expect_anchors(@This(), .rust, absent_from_the_macro, &.{
        .{ 2, 17 },
        .{ 9, 17 },
        .{ 15, 17 },
    });
}

test "TIGER-1860 an alias read while its source's name is taken is quiet in go, odin, and scripts" {
    const go_source =
        \\package p
        \\
        \\func inner(err error) error {
        \\    first := err
        \\    for {
        \\        file, err := open()
        \\        if err != nil {
        \\            return first
        \\        }
        \\        use(file)
        \\    }
        \\}
        \\
        \\func inner_unread(err error) error {
        \\    first := err
        \\    for {
        \\        file, err := open()
        \\        if err != nil {
        \\            break
        \\        }
        \\        use(file)
        \\    }
        \\    return first
        \\}
        \\
        \\func literal(value int) int {
        \\    held := value
        \\    add := func(value int) int { return value + held }
        \\    return add(1)
        \\}
        \\
        \\func initializer(value int) int {
        \\    held := value
        \\    {
        \\        value := held + 1
        \\        use(value)
        \\    }
        \\    return value
        \\}
        \\
        \\func switched(value kind) {
        \\    switch held := value; held.Kind() {
        \\    case 1:
        \\        var value string
        \\        held.Set(value)
        \\    }
        \\}
        \\
    ;

    const odin_source =
        \\package p
        \\
        \\fits :: proc(width: int) -> int {
        \\    start_width := width
        \\    width := width
        \\    width -= 1
        \\    return start_width - width
        \\}
        \\
        \\fits_unread :: proc(width: int) -> int {
        \\    start_width := width
        \\    {
        \\        width := 3
        \\        consume(width)
        \\    }
        \\    return start_width + width
        \\}
        \\
    ;

    const javascript_source =
        \\function inner(count) {
        \\    const total = count;
        \\    return items.map((count) => count + total);
        \\}
        \\
        \\function inner_unread(count) {
        \\    const total = count;
        \\    const next = items.map((count) => count + 1);
        \\    return next + total;
        \\}
        \\
        \\function block(count) {
        \\    const total = count;
        \\    {
        \\        use(total);
        \\        const count = 3;
        \\        use(count);
        \\    }
        \\}
        \\
        \\function self_kept() {
        \\    const self = this;
        \\    return function (count) {
        \\        return self.count + count;
        \\    };
        \\}
        \\
    ;

    const typescript_source =
        \\function inner(count: number): number[] {
        \\    const total = count;
        \\    return items.map((count: number) => count + total);
        \\}
        \\
        \\function inner_unread(count: number): number {
        \\    const total = count;
        \\    const next = items.map((count: number) => count + 1);
        \\    return next.length + total;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, go_source, &.{ .{ 15, 14 }, .{ 33, 13 } });
    try testing.expect_anchors(@This(), .odin, odin_source, &.{.{ 11, 20 }});

    try testing.expect_anchors(@This(), .javascript, javascript_source, &.{
        .{ 7, 19 },
        .{ 22, 18 },
    });

    try testing.expect_anchors(@This(), .typescript, typescript_source, &.{.{ 7, 19 }});
}

test "TIGER-1860 every target of an assignment writes the variable it names" {
    const rust_written =
        \\fn tuple(first: u32, second: u32) -> u32 {
        \\    let mut held = first;
        \\    let kept = held;
        \\    (held, _) = (second, 1);
        \\    kept + held
        \\}
        \\
        \\fn array(first: u32, second: u32) -> u32 {
        \\    let mut held = first;
        \\    let kept = held;
        \\    [_, held] = [1, second];
        \\    kept + held
        \\}
        \\
        \\fn pattern(first: u32, second: Pair) -> u32 {
        \\    let mut held = first;
        \\    let kept = held;
        \\    Pair { attr: held, .. } = second;
        \\    kept + held
        \\}
        \\
        \\fn shorthand(first: u32, second: Pair) -> u32 {
        \\    let mut held = first;
        \\    let kept = held;
        \\    Pair { held, .. } = second;
        \\    kept + held
        \\}
        \\
        \\fn grouped(first: u32, second: u32) -> u32 {
        \\    let mut held = first;
        \\    let kept = held;
        \\    (held) = second;
        \\    kept + held
        \\}
        \\
        \\fn in_a_macro(first: u32, second: u32) -> u32 {
        \\    let mut held = first;
        \\    let kept = held;
        \\    assert!({
        \\        held = second;
        \\        held > 0
        \\    });
        \\    kept + held
        \\}
        \\
    ;

    const rust_kept =
        \\fn through_the_value(first: &mut Pair) -> u32 {
        \\    let held = borrowed(first);
        \\    let kept = held;
        \\    held.attr = 3;
        \\    kept.attr
        \\}
        \\
        \\fn compared_in_a_macro(first: u32) -> u32 {
        \\    let mut held = first;
        \\    let kept = held;
        \\    assert!(held == 3);
        \\    kept + held
        \\}
        \\
    ;

    const go_written =
        \\package p
        \\
        \\func swapped(first, second int) int {
        \\    held := first
        \\    kept := held
        \\    second, held = held, second
        \\    return kept + held + second
        \\}
        \\
        \\func ranged(first int, rows []int) int {
        \\    held := first
        \\    kept := held
        \\    for held = range rows {
        \\        use(held)
        \\    }
        \\    return kept + held
        \\}
        \\
        \\func stepped(first int) int {
        \\    held := first
        \\    kept := held
        \\    held++
        \\    return kept + held
        \\}
        \\
    ;

    const odin_written =
        \\package p
        \\
        \\swapped :: proc(first, second: int) -> int {
        \\    held, other := first, second
        \\    kept := held
        \\    other, held = held, other
        \\    return kept + held + other
        \\}
        \\
        \\grouped :: proc(first: int) -> int {
        \\    held := first
        \\    kept := held
        \\    (held) = 3
        \\    return kept + held
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .rust, rust_written);
    try testing.expect_anchors(@This(), .rust, rust_kept, &.{ .{ 3, 16 }, .{ 10, 16 } });
    try testing.expect_quiet(@This(), .go, go_written);
    try testing.expect_quiet(@This(), .odin, odin_written);
}

test "TIGER-1860 a write to another variable of the source's name leaves the alias" {
    const rust_source =
        \\fn inner(first: u32) -> u32 {
        \\    let held = first + 1;
        \\    let kept = held;
        \\    {
        \\        let mut held = 1;
        \\        held += 1;
        \\        consume(held);
        \\    }
        \\    kept + held
        \\}
        \\
    ;

    const go_source =
        \\package p
        \\
        \\func inner(first int) int {
        \\    held := first + 1
        \\    kept := held
        \\    {
        \\        held := 1
        \\        held += 1
        \\        use(held)
        \\    }
        \\    return kept + held
        \\}
        \\
    ;

    const javascript_source =
        \\function inner(first) {
        \\    const held = first + 1;
        \\    const kept = held;
        \\    {
        \\        let held = 1;
        \\        held += 1;
        \\        use(held);
        \\    }
        \\    return kept + held;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, rust_source, &.{.{ 3, 16 }});
    try testing.expect_anchors(@This(), .go, go_source, &.{.{ 5, 13 }});
    try testing.expect_anchors(@This(), .javascript, javascript_source, &.{.{ 3, 18 }});
}

test "TIGER-1860 a go short declaration writes a variable its scope already holds" {
    const go_source =
        \\package p
        \\
        \\func result(base int) (b int, err error) {
        \\    b, prefix := base, 0
        \\    use(prefix)
        \\    return
        \\}
        \\
        \\func local(base int) int {
        \\    b := 1
        \\    b, prefix := base, 0
        \\    return b + prefix
        \\}
        \\
        \\func fresh(base int) int {
        \\    b, prefix := base, 0
        \\    return b + prefix
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, go_source, &.{.{ 16, 18 }});
}

test "TIGER-1860 the statements before a binding in one clause are no header" {
    const go_source =
        \\package p
        \\
        \\func clause(value int) {
        \\    switch value {
        \\    case 1:
        \\        held := measure(value)
        \\        other := held
        \\        use(other)
        \\    }
        \\    select {
        \\    case received := <-channel:
        \\        kept := received
        \\        use(kept)
        \\    case row, ready := <-rows:
        \\        use(ready)
        \\        kept := row
        \\        use(kept)
        \\    }
        \\}
        \\
    ;

    const odin_source =
        \\package p
        \\
        \\clause :: proc(value: int) {
        \\    switch value {
        \\    case 1:
        \\        held := measure(value)
        \\        other := held
        \\        use(other)
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, go_source, &.{.{ 7, 18 }});
    try testing.expect_anchors(@This(), .odin, odin_source, &.{.{ 7, 18 }});
}

test "TIGER-1860 the alternatives of one configured variable are no aliases" {
    const odin_source =
        \\package p
        \\
        \\first :: proc(dst: []byte) -> int {
        \\    when WIDE {
        \\        buf := dst
        \\    } else {
        \\        buf: [4]byte
        \\    }
        \\    return len(buf)
        \\}
        \\
        \\second :: proc(dst: []byte) -> int {
        \\    when WIDE {
        \\        buf: [4]byte
        \\    } else {
        \\        buf := dst
        \\    }
        \\    return len(buf)
        \\}
        \\
    ;

    const rust_source =
        \\fn first(held: u32) -> u32 {
        \\    #[cfg(wide)]
        \\    let other = held;
        \\    #[cfg(not(wide))]
        \\    let other = 2;
        \\    other
        \\}
        \\
        \\fn second(held: u32) -> u32 {
        \\    #[cfg(not(wide))]
        \\    let other = 2;
        \\    #[cfg(wide)]
        \\    let other = held;
        \\    other
        \\}
        \\
        \\fn allowed(held: u32) -> u32 {
        \\    #[allow(unused)]
        \\    let other = held;
        \\    other
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .odin, odin_source);
    try testing.expect_anchors(@This(), .rust, rust_source, &.{.{ 19, 17 }});
}

test "TIGER-1860 a name the enclosing pattern has yet to bind does not hold the alias" {
    const rust_source =
        \\fn pattern(count: u32) -> u32 {
        \\    let (endian, rest) = {
        \\        let endian = count;
        \\        (endian, 1)
        \\    };
        \\    endian + rest
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, rust_source, &.{.{ 3, 22 }});
}

test "TIGER-1860 each zig alias of one variable is judged by the changes after it" {
    const zig_source =
        \\fn moved(text: []const u8) u32 {
        \\    var cursor: u32 = 0;
        \\    const start = cursor;
        \\    skip(text, &cursor);
        \\    const middle = cursor;
        \\    skip(text, &cursor);
        \\    const last = cursor;
        \\    return start + middle + last;
        \\}
        \\
        \\fn unread(text: []const u8) u32 {
        \\    var cursor: u32 = 0;
        \\    const start = cursor;
        \\    use(start);
        \\    skip(text, &cursor);
        \\    return cursor;
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, zig_source, &.{ .{ 7, 18 }, .{ 13, 19 } });
}

fn rust_pairs(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "fn run(first: u32) {\n    let mut shared = first + 1;\n");

    for (0..count) |index| {
        try source.print(gpa, "    let mut held{d} = {d};\n", .{ index, index });
        try source.print(gpa, "    let kept{d} = held{d};\n", .{ index, index });
        try source.print(gpa, "    let copy{d} = shared;\n", .{index});
    }

    for (0..count) |index| {
        try source.print(gpa, "    held{d} = kept{d} + copy{d};\n", .{ index, index, index });
    }

    try source.appendSlice(gpa, "    shared += 1;\n    consume(shared);\n}\n");

    return source.toOwnedSlice(gpa);
}

fn zig_pairs(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "fn run(first: u32) u32 {\n    var shared = first + 1;\n");

    for (0..count) |index| {
        try source.print(gpa, "    var held{d}: u32 = {d};\n", .{ index, index });
        try source.print(gpa, "    const kept{d} = held{d};\n", .{ index, index });
        try source.print(gpa, "    const copy{d} = shared;\n", .{index});
    }

    for (0..count) |index| {
        try source.print(gpa, "    held{d} = kept{d} + copy{d};\n", .{ index, index, index });
    }

    try source.appendSlice(gpa, "    shared += 1;\n    return shared;\n}\n");

    return source.toOwnedSlice(gpa);
}

test "TIGER-1860 the aliases of one function take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS045",
        .count = 500,
        .language = .rust,
        .path = "pairs.rs",
        .source_of = rust_pairs,
    });

    try testing.expect_linear(&.{
        .code = "TS045",
        .count = 500,
        .language = .zig,
        .path = "pairs.zig",
        .source_of = zig_pairs,
    });
}

test "TIGER-1904 a private python name is one variable for each class that spells it" {
    const written =
        \\class A:
        \\    def read(self):
        \\        global __cache
        \\        __cache = 1
        \\        held = __cache
        \\        self.write()
        \\        return held
        \\
        \\    def write(self):
        \\        global __cache
        \\        __cache = 2
        \\
    ;

    const apart =
        \\class A:
        \\    def read(self, items):
        \\        global __cache
        \\        held = __cache
        \\        items()
        \\        return held
        \\
        \\class Other:
        \\    def write(self):
        \\        global __cache
        \\        __cache = 2
        \\
    ;

    try testing.expect_mangled_alike(@This(), written, 0);
    try testing.expect_anchors(@This(), .python, apart, &.{.{ 4, 16 }});
}

test "TIGER-1904 an alias read in a nested class replaces a private python name" {
    const nested =
        \\class A:
        \\    def run(self, __value):
        \\        held = __value
        \\
        \\        class Reader:
        \\            def read(self):
        \\                return held
        \\
        \\        return Reader
        \\
    ;

    const inner =
        \\class A:
        \\    def run(self, __value):
        \\        held = __value
        \\
        \\        def read():
        \\            return held
        \\
        \\        return read
        \\
    ;

    try testing.expect_mangled_alike(@This(), nested, 0);
    try testing.expect_mangled_alike(@This(), inner, 1);
}

test "TIGER-1904 an alias read in an inner scope that binds the source is needed" {
    const above =
        \\def run(value):
        \\    def read(value):
        \\        return held, value
        \\
        \\    held = value
        \\    return read
        \\
    ;

    const swept =
        \\def run(value, items):
        \\    held = value
        \\    return sum(held * value for value in items)
        \\
    ;

    const filtered =
        \\def run(value, items):
        \\    held = value
        \\    return [item for item in items if item > held for value in item]
        \\
    ;

    for ([_][]const u8{ above, swept, filtered }) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        try testing.expect_quiet(@This(), .python, source);
    }
}

test "TIGER-1904 an alias is not needed where the binding of an inner scope is not visible" {
    const method =
        \\def make(registry):
        \\    held = registry
        \\
        \\    class Base:
        \\        registry = 1
        \\
        \\        def read(self):
        \\            return held
        \\
        \\    return Base
        \\
    ;

    const iterated =
        \\def run(value):
        \\    held = value
        \\    return [value for value in held]
        \\
    ;

    try testing.expect_anchors(@This(), .python, method, &.{.{ 2, 12 }});
    try testing.expect_anchors(@This(), .python, iterated, &.{.{ 2, 12 }});
}

test "TIGER-1904 an alias is needed where a comprehension captures the source" {
    const inner_function =
        \\def run(value):
        \\    held = value
        \\
        \\    def inner():
        \\        swept = [value for value in (5,)]
        \\        return swept, lambda: held
        \\
        \\    return inner
        \\
    ;

    const same_function =
        \\def outer(value):
        \\    def run():
        \\        held = value
        \\        swept = [value for value in (5,)]
        \\        return swept, lambda: held
        \\
        \\    return run
        \\
    ;

    const second_comprehension =
        \\def run(value):
        \\    held = value
        \\
        \\    def inner():
        \\        swept = [value for value in (5,)]
        \\        return swept, [held for other in (1,)]
        \\
        \\    return inner
        \\
    ;

    const outer_comprehension =
        \\def run(value):
        \\    held = value
        \\    return [([value for value in (5,)], lambda: held) for other in (1, 2)]
        \\
    ;

    const private =
        \\class Held:
        \\    def run(self, __value):
        \\        held = __value
        \\
        \\        def inner():
        \\            swept = [_Held__value for _Held__value in (5,)]
        \\            return swept, lambda: held
        \\
        \\        return inner
        \\
    ;

    for ([_][]const u8{
        inner_function,
        same_function,
        second_comprehension,
        outer_comprehension,
        private,
    }) |source| try testing.expect_quiet(@This(), .python, source);
}

test "TIGER-1904 an alias is not needed where no comprehension captures the source" {
    const own_parameter =
        \\def run(value):
        \\    held = value
        \\    swept = [value for value in (5,)]
        \\    return swept, lambda: held
        \\
    ;

    const generator =
        \\def run(value):
        \\    held = value
        \\
        \\    def inner():
        \\        swept = list(value for value in (5,))
        \\        return swept, lambda: held
        \\
        \\    return inner
        \\
    ;

    const global =
        \\value = 2
        \\
        \\
        \\def run():
        \\    held = value
        \\
        \\    def inner():
        \\        swept = [value for value in (5,)]
        \\        return swept, lambda: held
        \\
        \\    return inner
        \\
    ;

    const class_body =
        \\def run(value):
        \\    held = value
        \\
        \\    class Inner:
        \\        swept = [value for value in (5,)]
        \\
        \\        def read(self):
        \\            return held
        \\
        \\    return Inner
        \\
    ;

    const inner_comprehension =
        \\def run(value):
        \\    held = value
        \\
        \\    def inner():
        \\        return [([value for value in (5,)], held) for other in (1, 2)]
        \\
        \\    return inner
        \\
    ;

    try testing.expect_anchors(@This(), .python, own_parameter, &.{.{ 2, 12 }});
    try testing.expect_anchors(@This(), .python, generator, &.{.{ 2, 12 }});
    try testing.expect_anchors(@This(), .python, global, &.{.{ 5, 12 }});
    try testing.expect_anchors(@This(), .python, class_body, &.{.{ 2, 12 }});
    try testing.expect_anchors(@This(), .python, inner_comprehension, &.{.{ 2, 12 }});
}
