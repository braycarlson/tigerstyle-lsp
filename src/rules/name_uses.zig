const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value = @import("assertion.zig").assert_return_value;
const assert_return_value_languages = @import("assertion.zig").assert_return_value_languages;
const assert_return_value_payload = @import("assertion.zig").assert_return_value_payload;
const Context = @import("context.zig");
const JsView = scylla.javascript.View;
const NamePostings = @import("../linter.zig").NamePostings;
const Positions = NamePostings.Positions;
const PythonView = scylla.python.View;
const Range = NamePostings.Range;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

asserted: NamePostings,
declared: NamePostings,
guarded: NamePostings,
stepped: NamePostings,
written: NamePostings,

const NameUses = @This();

pub const Extent = struct {
    from: u32,
    until: u32,

    pub fn of(span: Span) Extent {
        assert(span.length <= std.math.maxInt(u32) - span.offset);

        const extent: Extent = .{ .from = span.offset, .until = span.end() };

        assert(extent.from <= extent.until);

        return extent;
    }

    pub fn clipped(extent: Extent, limits: struct { after: ?u32 = null, before: u32 }) Extent {
        assert(extent.from <= extent.until);
        if (limits.after) |after| assert(after < std.math.maxInt(u32));

        const from = if (limits.after) |after| @max(extent.from, after + 1) else extent.from;
        const until = @max(from, @min(extent.until, limits.before));

        assert(from <= until);

        return .{ .from = from, .until = until };
    }
};

pub fn init(gpa: std.mem.Allocator, token_count_max: u32) std.mem.Allocator.Error!NameUses {
    assert(token_count_max > 0);

    var asserted: NamePostings = try .init(gpa, token_count_max);
    errdefer asserted.deinit(gpa);

    var declared: NamePostings = try .init(gpa, token_count_max);
    errdefer declared.deinit(gpa);

    var guarded: NamePostings = try .init(gpa, token_count_max);
    errdefer guarded.deinit(gpa);

    var stepped: NamePostings = try .init(gpa, token_count_max);
    errdefer stepped.deinit(gpa);

    const written: NamePostings = try .init(gpa, token_count_max);

    assert(written.positions.len == asserted.positions.len);

    return .{
        .asserted = asserted,
        .declared = declared,
        .guarded = guarded,
        .stepped = stepped,
        .written = written,
    };
}

pub fn deinit(uses: *NameUses, gpa: std.mem.Allocator) void {
    assert(uses.asserted.positions.len == uses.written.positions.len);
    assert(uses.guarded.positions.len == uses.stepped.positions.len);

    uses.written.deinit(gpa);
    uses.stepped.deinit(gpa);
    uses.guarded.deinit(gpa);
    uses.declared.deinit(gpa);
    uses.asserted.deinit(gpa);
    uses.* = undefined;
}

pub fn reset(uses: *NameUses) void {
    uses.asserted.clear();
    uses.declared.clear();
    uses.guarded.clear();
    uses.stepped.clear();
    uses.written.clear();

    assert(!uses.asserted.is_settled());
    assert(!uses.written.is_settled());
}

pub fn assertions(
    uses: *NameUses,
    context: *const Context,
    name: []const u8,
    extent: Extent,
) Positions {
    assert(name.len > 0);
    assert(extent.until <= context.source.len);

    if (!uses.asserted.is_settled()) uses.collect_assertions(context);

    return uses.asserted.of(name, tokens_of(context, extent));
}

pub fn declarations(
    uses: *NameUses,
    context: *const Context,
    name: []const u8,
    extent: Extent,
) Positions {
    assert(name.len > 0);
    assert(extent.until <= context.source.len);
    assert(context.front.language != .python);

    if (!uses.written.is_settled()) uses.collect_writes(context);

    return uses.declared.of(name, nodes_of(context, extent));
}

pub fn guards(
    uses: *NameUses,
    context: *const Context,
    name: []const u8,
    extent: Extent,
) Positions {
    assert(name.len > 0);
    assert(extent.until <= context.source.len);

    if (!uses.guarded.is_settled()) uses.collect_guards(context);

    return uses.guarded.of(name, nodes_of(context, extent));
}

pub fn steps(
    uses: *NameUses,
    context: *const Context,
    name: []const u8,
    extent: Extent,
) Positions {
    assert(name.len > 0);
    assert(extent.until <= context.source.len);

    if (!uses.stepped.is_settled()) uses.collect_steps(context);

    return uses.stepped.of(name, tokens_of(context, extent));
}

pub fn writes(
    uses: *NameUses,
    context: *const Context,
    name: []const u8,
    extent: Extent,
) Positions {
    assert(name.len > 0);
    assert(extent.until <= context.source.len);

    if (!uses.written.is_settled()) uses.collect_writes(context);

    return uses.written.of(name, nodes_of(context, extent));
}

fn nodes_of(context: *const Context, extent: Extent) Range {
    assert(extent.from <= extent.until);

    const range: Range = .{
        .first = context.node_from(extent.from),
        .limit = context.node_from(extent.until),
    };

    assert(range.first <= range.limit);

    return range;
}

fn tokens_of(context: *const Context, extent: Extent) Range {
    assert(extent.from <= extent.until);

    const range: Range = .{
        .first = context.lexer_index_from(extent.from),
        .limit = context.lexer_index_from(extent.until),
    };

    assert(range.first <= range.limit);

    return range;
}

fn collect_assertions(uses: *NameUses, context: *const Context) void {
    assert(!uses.asserted.is_settled());
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (0..context.tokens.len) |position| {
        const index: u32 = @intCast(position);
        if (!assert_return_value.asserts(context, index)) continue;

        const range = assert_return_value.assertion_range(context, index) orelse continue;

        for (context.tokens[range.start..range.end]) |token| {
            if (!stands_for_a_name(token)) continue;

            uses.asserted.push(context.text(token), index);

            if (token.kind != .identifier) continue;

            const subject = assert_return_value_payload.subject_of(context, token) orelse continue;
            if (subject.len == 0) continue;

            uses.asserted.push(context.text(subject[0]), index);
        }
    }

    uses.asserted.settle();
}

fn collect_guards(uses: *NameUses, context: *const Context) void {
    assert(!uses.guarded.is_settled());
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.front.nodes_of(.branch)) |position| {
        const branch = context.view(position);
        const span = assert_return_value_languages.guard_condition_span(context, branch) orelse
            continue;

        for (context.tokens_in(span)) |token| {
            if (stands_for_a_name(token)) uses.guarded.push(context.text(token), position);
        }
    }

    uses.guarded.settle();
}

fn collect_steps(uses: *NameUses, context: *const Context) void {
    const tokens = context.tokens;

    assert(!uses.stepped.is_settled());
    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;

        const follows = index > 0 and assert_return_value.increments(context, tokens[index - 1]);
        const precedes = index + 1 < tokens.len and steps_by(context, tokens[index + 1]);
        const is_stepped = follows or precedes;
        if (is_stepped) uses.stepped.push(context.text(token), @intCast(index));
    }

    uses.stepped.settle();
}

fn steps_by(context: *const Context, operator: Token) bool {
    assert(operator.end() <= context.source.len);

    if (assert_return_value.increments(context, operator)) return true;
    return assert_return_value.assigns_by_operator(context, operator);
}

fn collect_writes(uses: *NameUses, context: *const Context) void {
    const count = context.front.node_count();

    assert(count > 0);
    assert(!uses.written.is_settled());

    for (0..count) |position| {
        const view = context.view(@intCast(position));

        switch (view) {
            .javascript => |held| uses.collect_script_writes(context, held),
            .python => |held| uses.collect_python_writes(context, held),
            .go, .odin, .rust, .zig => uses.collect_node_writes(context, view),
        }
    }

    uses.declared.settle();
    uses.written.settle();
}

fn collect_node_writes(uses: *NameUses, context: *const Context, view: View) void {
    assert(view != .javascript);
    assert(view != .python);

    switch (view.category()) {
        .assignment => {
            const written = assert_return_value.written_tokens(context, view);

            uses.collect_names(context, written, view.index());

            if (view.as_declaration() == null) return;

            collect_into(&uses.declared, context, written, view.index());
        },
        .declaration => {
            const declaration = view.as_declaration() orelse return;
            var names = declaration.names();

            for (0..names.remaining()) |_| {
                const position = names.next() orelse break;

                uses.declared.push(context.front_text(position), view.index());
                uses.written.push(context.front_text(position), view.index());
            }

            const position = declaration.name_token() orelse return;

            uses.declared.push(context.front_text(position), view.index());
            uses.written.push(context.front_text(position), view.index());
        },
        else => {},
    }
}

fn collect_python_writes(uses: *NameUses, context: *const Context, view: PythonView) void {
    assert(view.index() < context.front.node_count());

    switch (view.kind()) {
        .ann_assign, .named_expr => {
            const target = view.child_first() orelse return;

            uses.collect_names(context, context.tokens_in(target.span()), view.index());
        },
        .assign, .aug_assign => {
            const assign = view.as_assign() orelse return;
            var targets = assign.targets();

            for (0..targets.remaining) |_| {
                const target = targets.next() orelse break;

                uses.collect_names(context, context.tokens_in(target.span()), view.index());
            }
        },
        else => {},
    }
}

fn collect_script_writes(uses: *NameUses, context: *const Context, view: JsView) void {
    assert(view.index() < context.front.node_count());

    const target = switch (view.kind()) {
        .assignment_expression,
        .augmented_assignment_expression,
        .update_expression,
        => view.child_first(),
        .variable_declarator => target: {
            const declarator = view.as_declarator() orelse return;

            break :target declarator.target();
        },
        else => return,
    } orelse return;

    const tokens = context.tokens_in(target.span());

    uses.collect_names(context, tokens, view.index());

    if (view.kind() != .variable_declarator) return;

    collect_into(&uses.declared, context, tokens, view.index());
}

fn collect_names(
    uses: *NameUses,
    context: *const Context,
    tokens: []const Token,
    node: u32,
) void {
    assert(tokens.len <= context.tokens.len);
    assert(node < context.front.node_count());

    collect_into(&uses.written, context, tokens, node);
}

fn collect_into(
    postings: *NamePostings,
    context: *const Context,
    tokens: []const Token,
    node: u32,
) void {
    assert(!postings.is_settled());
    assert(tokens.len <= context.tokens.len);
    assert(node < context.front.node_count());

    for (tokens) |token| {
        if (stands_for_a_name(token)) postings.push(context.text(token), node);
    }
}

fn stands_for_a_name(token: Token) bool {
    return switch (token.kind) {
        .identifier, .keyword => true,
        .block_end, .block_start, .comment, .newline, .number, .punctuation, .string => false,
    };
}
