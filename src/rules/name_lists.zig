const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const hand_overs = @import("hand_overs.zig");
const memory = @import("memory.zig");
const naming = @import("naming.zig");
const scan = scylla.scan;
const shape = @import("shape.zig");
const support = @import("support.zig");
const Context = @import("context.zig");
const Front = scylla.Front;
const JsView = scylla.javascript.View;
const NamePostings = @import("../linter.zig").NamePostings;
const Positions = NamePostings.Positions;
const Range = NamePostings.Range;
const RelatedManagers = memory.RelatedManagers;
const Span = scylla.Span;
const View = scylla.View;
const Words = @import("named_tokens.zig").Words;
const WordsIn = @import("name_chains.zig").WordsIn;

lists: std.EnumArray(Role, List),

const NameLists = @This();
const callback_name_prefix = naming.callback_name_prefix;
const no_dynamic_alloc = memory.no_dynamic_alloc;
const no_dynamic_alloc_escapes = memory.no_dynamic_alloc_escapes;
const positional_null_argument = shape.positional_null_argument;

const List = struct {
    front: ?*const Front,
    postings: NamePostings,
};

pub const Query = struct {
    name: []const u8,
    role: Role,
    within: ?Span = null,
};

pub const Role = enum {
    admin_action,
    annotation_word,
    assigned_binding,
    assigned_member,
    bare_call,
    bare_function,
    call_edge,
    closure,
    derived_class,
    import_word,
    macro_token,
    member_access,
    member_call,
    member_spelling,
    object_member,
    outer_scope_name,
    receiver,
    related_line,
    related_name,
    self_word,
    tuple_call,

    fn unit(role: Role) Unit {
        return switch (role) {
            .admin_action,
            .annotation_word,
            .assigned_binding,
            .assigned_member,
            .bare_call,
            .bare_function,
            .derived_class,
            .member_access,
            .object_member,
            .tuple_call,
            => .node,
            .call_edge => .edge,
            .closure => .closure,
            .import_word, .related_line, .related_name => .offset,
            .macro_token,
            .member_call,
            .member_spelling,
            .outer_scope_name,
            .receiver,
            .self_word,
            => .token,
        };
    }
};

const Unit = enum {
    closure,
    edge,
    node,
    offset,
    token,
};

const paren_peel_max: u32 = 32;

pub fn init(gpa: std.mem.Allocator, count_max: u32) std.mem.Allocator.Error!NameLists {
    assert(count_max > 0);

    var names: NameLists = .{ .lists = .initUndefined() };
    var made: u32 = 0;
    errdefer for (names.lists.values[0..made]) |*list| list.postings.deinit(gpa);

    for (&names.lists.values) |*list| {
        list.* = .{ .front = null, .postings = try .init(gpa, count_max) };
        made += 1;
    }

    assert(made == names.lists.values.len);

    return names;
}

pub fn deinit(names: *NameLists, gpa: std.mem.Allocator) void {
    for (&names.lists.values) |*list| {
        assert(list.postings.positions.len > 0);

        list.postings.deinit(gpa);
    }

    names.* = undefined;
}

pub fn reset(names: *NameLists) void {
    for (&names.lists.values) |*list| {
        assert(list.postings.positions.len > 0);

        list.front = null;
    }
}

pub fn of(names: *NameLists, context: *const Context, query: *const Query) Positions {
    assert(query.name.len > 0);

    const list = names.lists.getPtr(query.role);

    if (list.front) |held| {
        assert(held == context.front);
    } else {
        list.postings.clear();
        collect(context, &list.postings, query.role);
        list.postings.settle();
        list.front = context.front;
    }

    assert(list.postings.is_settled());

    return list.postings.of(query.name, range_of(context, query));
}

fn range_of(context: *const Context, query: *const Query) Range {
    const whole: Span = .{ .length = @intCast(context.source.len), .offset = 0 };
    const span = query.within orelse whole;

    assert(span.end() <= context.source.len);

    return switch (query.role.unit()) {
        .closure => .{ .first = 0, .limit = closure_count(context) },
        .edge => .{ .first = 0, .limit = context.tables.edges.count() },
        .node => .{
            .first = context.node_from(span.offset),
            .limit = context.node_from(span.end()),
        },
        .offset => .{ .first = span.offset, .limit = span.end() },
        .token => .{
            .first = context.lexer_index_from(span.offset),
            .limit = context.lexer_index_from(span.end()),
        },
    };
}

fn collect(context: *const Context, postings: *NamePostings, role: Role) void {
    assert(postings.positions.len >= context.front.node_count());
    assert(postings.positions.len >= context.tokens.len);

    switch (role) {
        .admin_action => collect_admin_actions(context, postings),
        .annotation_word => collect_annotation_words(context, postings),
        .assigned_binding => collect_assigned_bindings(context, postings),
        .assigned_member => collect_assigned_members(context, postings),
        .bare_call => collect_bare_calls(context, postings),
        .bare_function => collect_bare_functions(context, postings),
        .call_edge => collect_call_edges(context, postings),
        .closure => collect_closures(context, postings),
        .derived_class => collect_derived_classes(context, postings),
        .import_word => collect_import_words(context, postings),
        .macro_token => collect_macro_tokens(context, postings),
        .member_access => collect_member_accesses(context, postings),
        .member_call => collect_member_calls(context, postings),
        .member_spelling => collect_member_spellings(context, postings),
        .object_member => collect_object_members(context, postings),
        .outer_scope_name => collect_outer_scope_names(context, postings),
        .receiver => collect_receivers(context, postings),
        .related_line => RelatedManagers.collect_lines(context.source, postings),
        .related_name => RelatedManagers.collect_names(context.source, postings),
        .self_word => collect_self_words(context, postings),
        .tuple_call => collect_tuple_calls(context, postings),
    }
}

fn collect_admin_actions(context: *const Context, postings: *NamePostings) void {
    assert(context.front.language == .python);

    var names = context.identifiers_named(no_dynamic_alloc.actions_name);

    for (0..names.rows.len) |_| {
        const offset = context.tokens[names.next() orelse break].offset;
        const actions = no_dynamic_alloc.python_actions_at(context, offset) orelse continue;
        var elements = actions.children();

        for (0..elements.remaining) |_| {
            const element = elements.next() orelse break;
            const name = no_dynamic_alloc.python_action_name(context, element) orelse continue;

            if (name.len > 0) postings.push(name, element.index());
        }
    }

    assert(!postings.overflowed);
}

fn collect_annotation_words(context: *const Context, postings: *NamePostings) void {
    assert(context.front.language == .python);

    for (0..context.front.node_count()) |position| {
        const holder: u32 = @intCast(position);

        const annotation = naming.python_annotation_of(context.view(holder).python) orelse {
            continue;
        };

        for (context.tokens_in(annotation.span())) |token| {
            switch (token.kind) {
                .identifier, .string => {},
                else => continue,
            }

            push_annotation_words(postings, holder, context.text(token));
        }
    }

    assert(!postings.overflowed);
}

fn push_annotation_words(postings: *NamePostings, holder: u32, text: []const u8) void {
    assert(holder < postings.positions.len);
    assert(text.len <= postings.positions.len);

    var words: WordsIn = .{ .text = text };

    for (0..text.len) |_| {
        const word = words.next() orelse break;

        postings.push(word, holder);
    }

    const is_plain = for (text) |byte| {
        if (byte >= 0x80) break false;
    } else true;

    if (!is_plain) postings.push(naming.annotation_key(text), holder);
}

fn collect_assigned_bindings(context: *const Context, postings: *NamePostings) void {
    assert(naming.is_script(context));

    for (context.front.nodes_of(.assignment)) |position| {
        const assign = context.view(position);

        const target = positional_null_argument.script_assigned_binding(context, assign) orelse {
            continue;
        };

        postings.push(context.span_text(target.name), position);
    }

    assert(!postings.overflowed);
}

fn collect_assigned_members(context: *const Context, postings: *NamePostings) void {
    assert(naming.is_script(context));

    var buffer: [positional_null_argument.member_key_length_max]u8 = undefined;

    for (context.front.nodes_of(.assignment)) |position| {
        const assign = context.view(position);

        const target = positional_null_argument.script_assigned_member(context, assign) orelse {
            continue;
        };

        const object = context.span_text(target.object.name);
        const property = context.span_text(target.property);

        const key = positional_null_argument.script_member_key(&buffer, &.{
            .object = object,
            .property = property,
        });

        postings.push(key, position);
    }

    assert(!postings.overflowed);
}

fn collect_bare_calls(context: *const Context, postings: *NamePostings) void {
    const language = context.front.language;

    assert(postings.positions.len >= 2 * context.front.nodes_of(.call).len);

    for (context.front.nodes_of(.call)) |position| {
        const names = callback_name_prefix.names_called(context, context.view(position));

        for (names) |name| {
            if (name.len > 0) postings.push(callback_name_prefix.key_of(language, name), position);
        }
    }

    assert(!postings.overflowed);
}

fn collect_bare_functions(context: *const Context, postings: *NamePostings) void {
    const language = context.front.language;

    assert(postings.positions.len >= context.front.nodes_of(.function).len);

    for (context.front.nodes_of(.function)) |position| {
        const name = callback_name_prefix.name_declared(context, context.view(position));

        if (name.len > 0) postings.push(callback_name_prefix.key_of(language, name), position);
    }

    assert(!postings.overflowed);
}

fn collect_call_edges(context: *const Context, postings: *NamePostings) void {
    const edges = context.tables.edges.const_slice();
    const functions = context.tables.functions();

    assert(edges.len <= std.math.maxInt(u32));

    for (edges, 0..) |edge, position| {
        const name = context.span_text(functions[edge.target].name);

        if (name.len > 0) postings.push(name, @intCast(position));
    }

    assert(!postings.is_settled());
}

fn collect_closures(context: *const Context, postings: *NamePostings) void {
    const count = closure_count(context);

    assert(count <= context.front.node_count());

    for (0..count) |position| {
        const ordinal: u32 = @intCast(position);
        const named = support.bound_name_of(context, closure_at(context, ordinal)) orelse continue;

        postings.push(context.front_text(named), ordinal);
    }

    assert(!postings.overflowed);
}

pub fn closure_at(context: *const Context, ordinal: u32) View {
    const functions = context.front.nodes_of(.function);

    assert(ordinal < closure_count(context));

    if (ordinal < functions.len) return context.view(functions[ordinal]);
    return context.view(context.front.nodes_of(.lambda)[ordinal - functions.len]);
}

pub fn closure_count(context: *const Context) u32 {
    const front = context.front;
    const count: u32 = @intCast(front.nodes_of(.function).len + front.nodes_of(.lambda).len);

    assert(count <= front.node_count());

    return count;
}

fn collect_derived_classes(context: *const Context, postings: *NamePostings) void {
    assert(context.front.node_count() <= postings.positions.len);

    for (context.front.nodes_of(.@"struct")) |position| {
        const container = context.view(position).as_container() orelse continue;
        var bases = container.bases();

        for (0..bases.remaining) |_| {
            const base = bases.next() orelse break;
            const bound = no_dynamic_alloc_escapes.base_binding(context, base) orelse continue;

            postings.push(context.span_text(bound.name), position);
        }
    }

    assert(!postings.overflowed);
}

fn collect_import_words(context: *const Context, postings: *NamePostings) void {
    assert(context.source.len <= std.math.maxInt(u32));

    var listed: u32 = 0;

    for (context.front.nodes_of(.import)) |position| {
        const span = context.view(position).span();
        const start = @min(@max(listed, span.offset), span.end());
        var words: Words = .init(context.source[start..span.end()]);

        for (start..span.end()) |_| {
            const word = words.next() orelse break;
            const offset = start + words.cursor - @as(u32, @intCast(word.len));

            postings.push(word, offset);
        }

        listed = @max(listed, span.end());
    }

    assert(!postings.overflowed);
}

pub fn word_at(context: *const Context, offset: u32) []const u8 {
    assert(offset < context.source.len);

    var words: Words = .init(context.source[offset..]);
    const word = words.next().?;

    assert(words.cursor == word.len);

    return word;
}

fn collect_macro_tokens(context: *const Context, postings: *NamePostings) void {
    assert(context.front.language == .rust);

    var listed: u32 = 0;

    for (context.front.nodes_of(.call)) |position| {
        const call = context.view(position);
        if (call.rust.kind() != .macro) continue;

        const start = hand_overs.rust_macro_body_start(context, call.span()) orelse continue;
        const end = context.lexer_index_from(call.span().end());

        for (@min(@max(listed, start), end)..end) |index| {
            const token = context.tokens[index];
            if (token.kind != .identifier) continue;

            postings.push(context.text(token), @intCast(index));
        }

        listed = @max(listed, end);
    }

    assert(!postings.overflowed);
}

fn collect_member_accesses(context: *const Context, postings: *NamePostings) void {
    assert(naming.is_script(context));

    for (context.front.nodes_of(.expression)) |position| {
        const access = context.view(position);
        const name = hand_overs.js_member_name(context, access) orelse continue;

        postings.push(context.span_text(name), position);
    }

    assert(!postings.overflowed);
}

fn collect_member_calls(context: *const Context, postings: *NamePostings) void {
    assert(postings.positions.len >= context.tokens.len);

    for (context.token_index.identifiers()) |position| {
        if (!callback_name_prefix.names_a_member_call(context, position)) continue;

        postings.push(context.text(context.tokens[position]), position);
    }

    assert(!postings.overflowed);
}

fn collect_member_spellings(context: *const Context, postings: *NamePostings) void {
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (0..context.tokens.len) |position| {
        const index: u32 = @intCast(position);
        const name = naming.member_spelled_at(context, index) orelse continue;

        postings.push(name, index);
    }

    assert(!postings.overflowed);
}

fn collect_object_members(context: *const Context, postings: *NamePostings) void {
    assert(naming.is_script(context));

    for (0..context.front.node_count()) |position| {
        const member = context.view(@intCast(position)).javascript;
        const name = object_member_name(context, member) orelse continue;

        if (name.len > 0) postings.push(name, member.index());
    }

    assert(!postings.overflowed);
}

pub fn object_member_name(context: *const Context, member: JsView) ?[]const u8 {
    assert(member.index() < member.node_count());

    switch (member.kind()) {
        .method_definition => {
            const function = member.as_function() orelse return null;
            const named = function.name_token() orelse return null;

            return context.front_text(named);
        },
        .pair => {
            const key = member.child_first() orelse return null;

            return key.text(context.source);
        },
        else => return null,
    }
}

fn collect_outer_scope_names(context: *const Context, postings: *NamePostings) void {
    const words = context.conventions.outer_scope_words;
    var listed = false;

    assert(words.len > 0);

    for (context.tokens, 0..) |token, position| {
        const text = context.text(token);

        switch (token.kind) {
            .keyword => listed = scan.word_listed(words, text),
            .newline => listed = false,
            else => {
                const is_named = listed and text.len > 0;

                if (is_named) postings.push(text, @intCast(position));
            },
        }
    }

    assert(!postings.overflowed);
}

fn collect_receivers(context: *const Context, postings: *NamePostings) void {
    const tokens = context.tokens;

    assert(tokens.len <= std.math.maxInt(u32));

    for (context.token_index.identifiers()) |index| {
        const is_member = index > 0 and tokens[index - 1].is_punctuation(.dot);
        if (is_member) continue;

        if (member_after(context, index) != null) postings.push(context.text(tokens[index]), index);
    }

    assert(!postings.overflowed);
}

pub fn member_after(context: *const Context, receiver: u32) ?u32 {
    assert(receiver < context.tokens.len);

    const tokens = context.tokens;
    const limit = @min(tokens.len, @as(usize, receiver) + 1 + paren_peel_max);

    for (tokens[receiver + 1 .. limit], receiver + 1..) |token, dot| {
        if (token.is_punctuation(.paren_close)) continue;
        if (!token.is_punctuation(.dot)) return null;
        if (dot + 1 == tokens.len) return null;

        const member: u32 = @intCast(dot + 1);

        assert(member > receiver);

        return member;
    }

    return null;
}

fn collect_self_words(context: *const Context, postings: *NamePostings) void {
    const words = context.conventions.container_self_names;

    assert(words.len > 0);

    for (context.tokens, 0..) |token, position| {
        if (token.kind != .keyword) continue;

        const text = context.text(token);

        if (scan.word_listed(words, text)) postings.push(text, @intCast(position));
    }

    assert(!postings.overflowed);
}

fn collect_tuple_calls(context: *const Context, postings: *NamePostings) void {
    assert(context.front.language == .zig);

    for (context.front.nodes_of(.call)) |position| {
        const call = context.view(position).as_call() orelse continue;
        if (shape.explicit_options.passes_a_tuple(call)) {
            const named = call.name_token() orelse continue;

            postings.push(context.front_text(named), position);
        }
    }

    assert(!postings.overflowed);
}
