const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const rust_types = @import("../rust_types.zig");
const type_places = @import("type_places.zig");
const value_places = @import("value_places.zig");
const Bindings = scylla.Front.Bindings;
const Context = @import("../context.zig");
const Enclosures = @import("../enclosures.zig");
const Place = value_places.Place;
const RustView = scylla.rust.View;
const Source = value_places.Source;
const Step = value_places.Step;
const Steps = value_places.Steps;
const TokenRange = Context.TokenRange;
const View = scylla.View;
const range_of = type_places.range_of;
const scan = scylla.scan;

pub const Query = struct {
    binding: u32,
    is_a_type: bool,
};

const RustLink = struct {
    below: RustView,
    holder: RustView,
};

const branch_slot = Enclosures.slot_of(.branch).?;
const case_count_max: u32 = 64;
const climb_count_max: u32 = 16;
const name_count_max: u32 = 64;
const odin_exits = [_][]const u8{ "or_break", "or_continue", "or_return" };
const range_marks = [_][]const u8{ "..", "...", "..<", "..=" };
const rust_transparent_variants = [_][]const u8{ "Ok", "Some" };
const separator_token_count_max: u32 = 512;

const typescript_bounds_without_numbers = [_][]const u8{
    "bigint",
    "boolean",
    "null",
    "string",
    "symbol",
    "undefined",
};

pub fn before_an_exit(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (context.front.language != .odin) return null;

    for (1..3) |width| {
        if (range.end - range.start <= width) return null;

        const index = range.end - @as(u32, @intCast(width));
        if (!scan.word_in(&odin_exits, context.text(context.tokens[index]))) continue;

        return value_places.trimmed(context, .{ .end = index, .start = range.start });
    }

    return null;
}

pub fn source_of(context: *const Context, query: Query) Source {
    const bindings = context.front.bindings();

    assert(query.binding < bindings.count());

    const held = bindings.at(query.binding);
    if (held.node >= context.front.node_count()) return .absent;

    switch (held.class) {
        .function, .import, .method => return .absent,
        .constant, .field, .local, .other, .parameter, .type, .variant => {},
    }

    return switch (context.front.language) {
        .css, .markup => .absent,
        .go => go_source(context, query, &held),
        .javascript, .typescript => script_source(context, query, &held),
        .odin => odin_source(context, query, &held),
        .python => python_source(context, query, &held),
        .rust => rust_source(context, &held),
        .zig => zig_source(context, query, &held),
    };
}

pub fn spells_a_call(context: *const Context, raw: TokenRange) bool {
    assert(raw.start <= raw.end);
    assert(raw.end <= context.tokens.len);

    const range = value_places.trimmed(context, raw);
    if (range.start >= range.end) return false;

    const close = range.end - 1;
    if (!context.tokens[close].is_punctuation(.paren_close)) return false;

    const open = context.pairs.partner_of(close) orelse return false;
    if (open <= range.start) return false;
    return !context.tokens[open - 1].is_punctuation(.dot);
}

pub fn stored_by(context: *const Context, reference: *const Bindings.Reference) Source {
    assert(reference.is_store);
    assert(reference.name.end() <= context.source.len);

    if (reference.node >= context.front.node_count()) return .any;

    return switch (context.front.language) {
        .css, .go, .markup, .odin, .python, .zig => .absent,
        .javascript, .typescript => script_stored(context, context.view(reference.node)),
        .rust => rust_stored(context, context.view(reference.node).rust),
    };
}

pub fn switched_by(context: *const Context, query: struct { binding: u32, index: u32 }) ?Source {
    const bindings = context.front.bindings();

    assert(query.binding < bindings.count());
    assert(query.index < context.tokens.len);

    if (context.front.language != .odin) return null;

    const held = bindings.at(query.binding);
    if (held.node >= context.front.node_count()) return null;

    const above = context.view(held.node).parent() orelse return null;
    if (above.odin.kind() != .in_expression) return null;

    const opener = above.parent() orelse return null;

    var cases = context.enclosures.outward(context.front, .{
        .offset = context.tokens[query.index].offset,
        .slot = branch_slot,
    });

    for (0..case_count_max) |_| {
        const position = cases.next() orelse return .any;
        const case = context.view(position);
        const holder = case.parent() orelse continue;
        if (holder.index() == opener.index()) return clause_type(context, case);
    }

    return .any;
}

fn annotated(context: *const Context, bounds: struct { limit: u32, name: u32 }) Source {
    assert(bounds.name < bounds.limit);
    assert(bounds.limit <= context.tokens.len);

    const colon = context.significant_after(bounds.name) orelse return .absent;
    if (colon >= bounds.limit) return .absent;
    if (!context.tokens[colon].is_punctuation(.colon)) return .absent;
    return spelled_from(context, .{ .limit = bounds.limit, .start = colon + 1 });
}

fn bar_before(context: *const Context, name: u32) ?u32 {
    assert(name < context.tokens.len);
    assert(context.front.language == .zig);

    var cursor = name;

    for (0..name_count_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;

        const text = context.text(context.tokens[cursor]);
        if (!std.mem.eql(u8, text, "|")) continue;

        assert(cursor < name);

        return cursor;
    }

    return null;
}

fn child_after(options: *const struct { below: View, holder: View }) ?View {
    assert(options.holder.index() < options.below.index());
    assert(options.below.index() < options.holder.node_count());

    var children = options.holder.children();

    for (0..name_count_max) |_| {
        const child = children.next() orelse return null;
        if (child.index() == options.below.index()) return children.next();
    }

    return null;
}

fn clause_type(context: *const Context, clause: View) Source {
    assert(context.front.language == .go or context.front.language == .odin);
    assert(clause.index() < clause.node_count());

    const range = range_of(context, clause);
    var cursor = range.start + 1;

    for (0..separator_token_count_max) |_| {
        if (cursor >= range.end) return .any;

        const token = context.tokens[cursor];
        if (token.is_punctuation(.comma)) return .any;

        if (token.is_punctuation(.colon)) {
            if (cursor == range.start + 1) return .any;
            return .{ .place = .of_type(.{ .end = cursor, .start = range.start + 1 }) };
        }

        cursor = value_places.past_group(context, cursor);
    }

    return .any;
}

fn element_of(range: TokenRange) Source {
    assert(range.start <= range.end);

    const whole: Place = .of_value(range);

    return .{ .place = whole.stepped(&.element) };
}

fn go_source(context: *const Context, query: Query, held: *const Bindings.Binding) Source {
    assert(context.front.language == .go);
    assert(held.node < context.front.node_count());

    const above = context.view(held.node).parent() orelse return .absent;
    const name = context.lexer_index_from(held.name.offset);
    const range = range_of(context, above);

    switch (above.go.kind()) {
        .assign_stmt, .value_spec => {
            const scope = context.front.bindings().scope_at(held.scope);

            if (scope.node < context.front.node_count()) {
                const opener = context.view(scope.node);

                if (opener.go.kind() == .case_clause) {
                    const switched = above.parent() orelse return .any;
                    const by_type = switched.go.kind() == .type_switch_stmt;
                    if (by_type) return clause_type(context, opener);
                }
            }

            return listed(context, .{ .name = name, .range = range });
        },
        .field => {
            if (held.class == .type) return .any;

            const start = value_places.past_names(context, .{
                .end = range.end,
                .name = name,
            }) orelse return .any;

            return spelled_from(context, .{ .limit = range.end, .start = start });
        },
        .range_stmt => {
            const iterated = iterated_after(context, name, "range") orelse return .any;

            return loop_value(context, .{
                .iterated = iterated,
                .names = .{ .end = name, .start = range.start },
            });
        },
        .type_spec => return type_at(context, above.children().last() orelse return .absent),
        else => return if (query.is_a_type) .any else .absent,
    }
}

fn is_only_name(context: *const Context, name: u32) bool {
    assert(name < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const after = context.significant_after(name) orelse return true;

    return !context.tokens[after].is_punctuation(.comma);
}

fn iterated_after(context: *const Context, name: u32, word: []const u8) ?TokenRange {
    assert(name < context.tokens.len);
    assert(word.len > 0);

    var cursor = name + 1;
    var start: ?u32 = null;

    for (0..separator_token_count_max) |_| {
        if (cursor >= context.tokens.len) return null;

        const token = context.tokens[cursor];

        if (start) |first| {
            if (token.kind == .block_start) return .{ .end = cursor, .start = first };
        } else {
            if (std.mem.eql(u8, context.text(token), word)) start = cursor + 1;
        }

        cursor = value_places.past_group(context, cursor);
    }

    return null;
}

fn listed(context: *const Context, declared: struct { name: u32, range: TokenRange }) Source {
    assert(declared.range.start <= declared.name);
    assert(declared.name < declared.range.end);

    const end = declared.range.end;
    const position = value_places.position_among(
        context,
        .{ .end = declared.name, .start = declared.range.start },
    ) orelse return .any;

    const after = value_places.past_names(context, .{
        .end = end,
        .name = declared.name,
    }) orelse return .any;

    const separator = separator_from(context, .{ .end = end, .start = after }) orelse {
        return if (context.front.language == .go)
            spelled_from(context, .{ .limit = end, .start = after })
        else
            .any;
    };

    if (separator > after) return spelled_from(context, .{ .limit = separator, .start = after });

    const right = value_places.trimmed(context, .{ .end = end, .start = separator + 1 });
    const is_alone = position == 0 and is_only_name(context, declared.name);
    if (is_alone) return .{ .place = .of_value(right) };
    if (value_places.nth_in(context, right, 1) == null) {
        const called = before_an_exit(context, right) orelse right;
        const whole: Place = .of_value(called);

        if (!spells_a_call(context, called)) return if (position == 0)
            .{ .place = whole }
        else
            .absent;

        return .{ .place = whole.stepped(&.{ .position = position }) };
    }

    return .{ .place = .of_value(value_places.nth_in(context, right, position) orelse {
        return .absent;
    }) };
}

fn loop_value(
    context: *const Context,
    options: struct { iterated: TokenRange, names: TokenRange },
) Source {
    assert(options.names.start <= options.names.end);
    assert(options.iterated.end <= context.tokens.len);

    const position = value_places.position_among(context, options.names) orelse return .any;
    if (position > 1) return .any;

    const whole: Place = .of_value(options.iterated);

    return .{ .place = whole.stepped(&.{ .iterated = position }) };
}

fn names_the_type_type(context: *const Context, spelled: Source) bool {
    assert(context.front.language == .zig);

    const range = switch (spelled) {
        .absent, .any => return false,
        .place => |place| place.range,
    };

    assert(range.start < range.end);

    return std.mem.eql(u8, context.text(context.tokens[range.start]), "type");
}

fn odin_source(context: *const Context, query: Query, held: *const Bindings.Binding) Source {
    assert(context.front.language == .odin);
    assert(held.node < context.front.node_count());

    const written = context.view(held.node).parent() orelse return .absent;

    const above = if (written.odin.kind() == .unary_expression)
        written.parent() orelse return .absent
    else
        written;

    const name = context.lexer_index_from(held.name.offset);
    const range = range_of(context, above);

    switch (above.odin.kind()) {
        .assignment_statement, .variable_declaration => {
            return listed(context, .{ .name = name, .range = range });
        },
        .const_declaration => {
            const value = above.children().last() orelse return .absent;
            if (value.index() == held.node) return .absent;
            if (query.is_a_type) return type_at(context, value);
            return value_at(context, value);
        },
        .constant_type, .in_expression, .polymorphic_type, .type => return .any,
        .default_parameter => {
            return value_at(context, above.children().last() orelse return .absent);
        },
        .const_type_declaration,
        .field,
        .named_type,
        .parameter,
        .polymorphic_parameters,
        .tuple_type,
        .var_declaration,
        => {
            const is_polymorphic = name > 0 and
                std.mem.eql(u8, context.text(context.tokens[name - 1]), "$");

            if (is_polymorphic) {
                if (query.is_a_type) return .any;
            }

            const colon = value_places.past_names(context, .{
                .end = range.end,
                .name = name,
            }) orelse return .any;

            if (!context.tokens[colon].is_punctuation(.colon)) {
                return listed(context, .{ .name = name, .range = range });
            }

            return spelled_from(context, .{ .limit = range.end, .start = colon + 1 });
        },
        .for_statement => {
            const iterated = iterated_after(context, name, "in") orelse return .absent;
            if (spans_numbers(context, iterated)) return .absent;

            return loop_value(context, .{
                .iterated = iterated,
                .names = .{ .end = name, .start = range.start },
            });
        },
        else => return .absent,
    }
}

fn position_of(options: *const struct { below: View, holder: View }) Step {
    assert(options.holder.index() < options.below.index());
    assert(options.below.index() < options.holder.node_count());

    var children = options.holder.children();

    for (0..name_count_max) |position| {
        const child = children.next() orelse return .unknown;
        if (child.index() == options.below.index()) return .{ .position = @intCast(position) };

        const skips = switch (child) {
            .go, .javascript, .odin, .zig => false,
            .python => |held| held.kind() == .match_star or held.kind() == .starred,
            .rust => |held| held.kind() == .pat_rest,
        };

        if (skips) return .unknown;
    }

    return .unknown;
}

fn python_annotated(context: *const Context, query: Query, holder: View) Source {
    assert(context.front.language == .python);
    assert(holder.python.kind() == .ann_assign);

    const spelled = holder.python.child_at(1) orelse return .absent;

    if (query.is_a_type) {
        const value = holder.children().last() orelse return .absent;
        if (value.index() != spelled.node) return type_at(context, value);
    }

    return type_at(context, .{ .python = spelled });
}

fn python_attribute(context: *const Context, pattern: View) ?Step {
    assert(pattern.index() < pattern.node_count());
    assert(pattern.span().offset < context.source.len);

    const start = context.lexer_index_at(pattern.span().offset) orelse return null;
    if (start < 2) return null;
    if (!context.tokens[start - 1].is_punctuation(.assign)) return null;
    return .{ .key = context.text(context.tokens[start - 2]) };
}

fn python_augmented(
    context: *const Context,
    options: *const struct { below: View, holder: View },
) Source {
    assert(context.front.language == .python);
    assert(options.holder.index() < options.below.index());

    const value = child_after(&.{
        .below = options.below,
        .holder = options.holder,
    }) orelse return .any;

    const between = context.source[options.below.span().end()..value.span().offset];

    if (std.mem.find(u8, between, "/=") != null) {
        if (std.mem.find(u8, between, "//=") == null) return .any;
    }

    return value_at(context, value);
}

fn python_checked_class(pattern: View) ?View {
    assert(pattern.index() < pattern.node_count());

    if (pattern.python.kind() != .match_as) return null;

    const checked = pattern.child_first() orelse return null;

    assert(checked.index() > pattern.index());

    if (checked.python.kind() != .match_class) return null;
    return checked.child_first();
}

fn python_matched(context: *const Context, pattern: View) Source {
    assert(context.front.language == .python);
    assert(pattern.index() < pattern.node_count());

    if (python_checked_class(pattern)) |class| return type_at(context, class);

    var below = pattern;
    var steps: Steps = .empty;

    if (pattern.python.kind() != .match_as) steps.push(&.unknown);

    for (0..climb_count_max) |_| {
        const holder = below.parent() orelse return .any;

        switch (holder.python.kind()) {
            .match => {
                const matched = holder.child_first() orelse return .any;

                return .{ .place = value_stepped(range_of(context, matched), steps) };
            },
            .match_as, .match_case, .match_or => {},
            .match_class => {
                const class = holder.child_first() orelse return .any;

                steps.push(&(python_attribute(context, below) orelse return .any));

                var typed = value_stepped(range_of(context, class), steps);

                typed.is_a_type = true;

                return .{ .place = typed };
            },
            .match_sequence => steps.push(&position_of(&.{ .below = below, .holder = holder })),
            else => steps.push(&.unknown),
        }

        below = holder;
    }

    return .any;
}

fn python_source(context: *const Context, query: Query, held: *const Bindings.Binding) Source {
    assert(context.front.language == .python);
    assert(held.node < context.front.node_count());

    const node = context.view(held.node);

    switch (node.python.kind()) {
        .arg => return type_at(context, node.child_first() orelse return .any),
        .name_node => {},
        .type_alias => return type_at(context, node.children().last() orelse return .absent),
        .match_as, .match_mapping, .match_star => return python_matched(context, node),
        .type_var => return type_at(context, node.children().last() orelse return .any),
        else => return .absent,
    }

    var below = node;
    var steps: Steps = .empty;

    for (0..climb_count_max) |_| {
        const holder = below.parent() orelse return .absent;

        switch (holder.python.kind()) {
            .ann_assign => return python_annotated(context, query, holder),
            .assign => {
                const value = holder.children().last() orelse return .absent;

                return .{ .place = .{
                    .is_a_type = query.is_a_type,
                    .macro = null,
                    .range = range_of(context, value),
                    .steps = steps,
                } };
            },
            .aug_assign => return python_augmented(context, &.{ .below = below, .holder = holder }),
            .comprehension, .@"for" => {
                const iterated = child_after(&.{
                    .below = below,
                    .holder = holder,
                }) orelse return .absent;

                steps.push(&.{ .iterated = 0 });

                return .{ .place = value_stepped(range_of(context, iterated), steps) };
            },
            .list, .tuple => steps.push(&position_of(&.{ .below = below, .holder = holder })),
            .named_expr => return value_at(context, holder.children().last() orelse below),
            .parenthesized => {},
            else => return .absent,
        }

        below = holder;
    }

    return .any;
}

fn rust_after(options: *const RustLink) ?RustView {
    assert(options.holder.node < options.below.node);
    assert(options.below.node < options.below.tree.count());

    const found = child_after(&.{
        .below = .{ .rust = options.below },
        .holder = .{ .rust = options.holder },
    }) orelse return null;

    return found.rust;
}

fn rust_bound(context: *const Context, named: RustView) Source {
    assert(context.front.language == .rust);
    assert(named.kind() == .pat_ident);

    var below = named;
    var steps: Steps = .empty;

    for (0..climb_count_max) |_| {
        const holder = below.parent() orelse return .absent;
        const link: RustLink = .{ .below = below, .holder = holder };

        switch (holder.kind()) {
            .arm => {
                const matched = holder.parent() orelse return .absent;
                const value = matched.child_first() orelse return .absent;

                return .{ .place = value_stepped(range_of(context, .{ .rust = value }), steps) };
            },
            .expr_closure => return .any,
            .expr_for_loop => {
                const iterated = rust_after(&link) orelse return .absent;
                const range = range_of(context, .{ .rust = iterated });

                steps.push(&.element);

                return .{ .place = value_stepped(range, steps) };
            },
            .expr_let, .local => {
                const value = rust_after(&link) orelse return .absent;

                return .{ .place = value_stepped(range_of(context, .{ .rust = value }), steps) };
            },
            .field_pat, .pat_tuple_struct => {
                if (rust_payload(context, &link, &steps)) |spelled| {
                    return .{ .place = .{
                        .is_a_type = true,
                        .macro = null,
                        .range = range_of(context, .{ .rust = spelled }),
                        .steps = steps,
                    } };
                }
            },
            .pat_ident, .pat_or, .pat_paren, .pat_reference, .pat_struct => {},
            .pat_slice => steps.push(&.element),
            .pat_tuple => steps.push(
                &position_of(&.{ .below = .{ .rust = below }, .holder = .{ .rust = holder } }),
            ),
            .pat_type => {
                const spelled = rust_after(&link) orelse return .absent;

                return .{ .place = .{
                    .is_a_type = true,
                    .macro = null,
                    .range = range_of(context, .{ .rust = spelled }),
                    .steps = steps,
                } };
            },
            else => return .absent,
        }

        below = holder;
    }

    return .any;
}

fn rust_payload(context: *const Context, options: *const RustLink, steps: *Steps) ?RustView {
    assert(options.holder.kind() == .field_pat or options.holder.kind() == .pat_tuple_struct);
    assert(options.holder.node < options.below.node);

    const is_a_field = options.holder.kind() == .field_pat;
    const pattern = if (is_a_field) options.holder.parent() orelse return null else options.holder;
    const path = pattern.child_first_of(.path) orelse return null;
    const last = path.children().last() orelse return null;
    const head = context.front_text(last.token_start());
    const transparent = !is_a_field and scan.word_in(&rust_transparent_variants, head);
    if (transparent) return null;

    const item = rust_types.declaration_of(context, pattern) orelse {
        steps.push(&.unknown);

        return null;
    };

    const spelled = if (is_a_field)
        rust_types.field_type(context, item, context.front_text(options.holder.token_start()))
    else switch (position_of(&.{
        .below = .{ .rust = options.below },
        .holder = .{ .rust = pattern },
    })) {
        .position => |position| if (position == 0)
            null
        else
            rust_types.element_type(context, item, position - 1),
        .element, .iterated, .key, .pointee, .result, .unknown => null,
    };

    if (spelled == null) steps.push(&.unknown);
    return spelled;
}

fn rust_source(context: *const Context, held: *const Bindings.Binding) Source {
    assert(context.front.language == .rust);
    assert(held.node < context.front.node_count());

    const named = context.view(held.node).rust;

    if (named.kind() == .receiver) {
        return type_at(context, .{ .rust = rust_typed(named) orelse return .any });
    }

    const above = named.parent() orelse return .absent;

    switch (above.kind()) {
        .const_param,
        .field,
        .impl_item_const,
        .item_const,
        .item_static,
        .trait_item_const,
        => return type_at(context, .{ .rust = rust_typed(above) orelse return .absent }),
        .item_type => {
            return type_at(context, .{ .rust = above.children().last() orelse return .absent });
        },
        .pat_ident => return rust_bound(context, above),
        .path_segment => {
            const spelled = type_places.enclosing_type(context, held.name.offset) orelse {
                return .any;
            };

            return .{ .place = .of_type(spelled) };
        },
        .type_param => return .any,
        else => return .absent,
    }
}

fn rust_stored(context: *const Context, named: RustView) Source {
    assert(context.front.language == .rust);
    assert(named.node < context.front.node_count());

    var below = named;

    for (0..climb_count_max) |_| {
        const holder = below.parent() orelse return .any;

        switch (holder.kind()) {
            .expr_assign, .expr_binary => {
                return value_at(context, .{
                    .rust = rust_after(&.{ .below = below, .holder = holder }) orelse return .any,
                });
            },
            .expr_paren, .expr_path, .path, .path_segment => {},
            else => return .any,
        }

        below = holder;
    }

    return .any;
}

fn rust_typed(holder: RustView) ?RustView {
    assert(holder.node < holder.tree.count());

    var children = holder.children();

    for (0..name_count_max) |_| {
        const child = children.next() orelse return null;
        if (child.kind().is_type()) return child;
    }

    return null;
}

fn script_annotated(context: *const Context, holder: View, steps: *const Steps) ?Source {
    assert(holder.index() < holder.node_count());
    assert(holder.span().end() <= context.source.len);

    const annotation = holder.javascript.child_first_of(.type_annotation) orelse return null;
    const range = range_of(context, .{ .javascript = annotation });
    const has_a_colon = context.tokens[range.start].is_punctuation(.colon);

    return .{ .place = .{
        .is_a_type = true,
        .macro = null,
        .range = .{
            .end = range.end,
            .start = if (has_a_colon) range.start + 1 else range.start,
        },
        .steps = steps.*,
    } };
}

fn script_bound(context: *const Context, offset: u32) Source {
    assert(offset < context.source.len);

    const name = context.lexer_index_from(offset);
    const word = context.significant_after(name) orelse return .any;
    if (!std.mem.eql(u8, context.text(context.tokens[word]), "extends")) return .any;

    const bound = context.significant_after(word) orelse return .any;

    assert(bound > name);

    if (scan.word_in(&typescript_bounds_without_numbers, context.text(context.tokens[bound]))) {
        return .absent;
    }

    return .any;
}

fn script_declared(context: *const Context, holder: View, steps: *const Steps) Source {
    assert(holder.javascript.kind() == .variable_declarator);
    assert(holder.span().end() <= context.source.len);

    if (holder.children().count() < 2) return .absent;

    const value = holder.children().last() orelse return .absent;

    return .{ .place = value_stepped(range_of(context, value), steps.*) };
}

fn script_iterated(
    context: *const Context,
    options: *const struct { below: View, holder: View },
    steps: *const Steps,
) Source {
    assert(options.holder.javascript.kind() == .for_in_statement);
    assert(options.holder.index() < options.below.index());

    const iterated = child_after(&.{
        .below = options.below,
        .holder = options.holder,
    }) orelse return .absent;

    const between = context.source[options.below.span().end()..iterated.span().offset];
    if (std.mem.find(u8, between, "of") == null) return .absent;

    var held = steps.*;

    held.push(&.element);

    return .{ .place = value_stepped(range_of(context, iterated), held) };
}

fn script_position_of(
    context: *const Context,
    options: *const struct { below: View, holder: View },
) Step {
    assert(options.holder.javascript.kind() == .array_pattern);
    assert(options.holder.index() < options.below.index());

    const start = range_of(context, options.holder).start + 1;
    const end = context.lexer_index_from(options.below.span().offset);
    if (start > end) return .unknown;

    const position = value_places.position_among(
        context,
        .{ .end = end, .start = start },
    ) orelse return .unknown;

    return .{ .position = position };
}

fn script_source(context: *const Context, query: Query, held: *const Bindings.Binding) Source {
    assert(query.binding < context.front.bindings().count());
    assert(held.node < context.front.node_count());

    const node = context.view(held.node);
    var below = node;
    var steps: Steps = .empty;

    switch (node.javascript.kind()) {
        .identifier_node => {},
        .shorthand_property_identifier_pattern => {
            steps.push(&.{ .key = context.span_text(held.name) });
        },
        .interface_declaration, .type_alias_declaration => {
            return type_at(context, node.children().last() orelse return .absent);
        },
        .type_parameter => return script_bound(context, held.name.offset),
        else => return .absent,
    }

    for (0..climb_count_max) |_| {
        const holder = below.parent() orelse return .absent;

        switch (holder.javascript.kind()) {
            .array_pattern => steps.push(
                &script_position_of(context, &.{ .below = below, .holder = holder }),
            ),
            .arrow_function, .catch_clause, .formal_parameters => return .any,
            .assignment_pattern, .object_assignment_pattern, .object_pattern => {},
            .for_in_statement => return script_iterated(
                context,
                &.{ .below = below, .holder = holder },
                &steps,
            ),
            .optional_parameter, .required_parameter => {
                return script_annotated(context, holder, &steps) orelse .any;
            },
            .pair_pattern => {
                const key = holder.child_first() orelse return .any;

                steps.push(&.{ .key = key.text(context.source) });
            },
            .rest_pattern => {},
            .variable_declarator => {
                return script_annotated(context, holder, &steps) orelse
                    script_declared(context, holder, &steps);
            },
            else => return .absent,
        }

        below = holder;
    }

    return .any;
}

fn script_stored(context: *const Context, named: View) Source {
    assert(named.index() < named.node_count());
    assert(named.span().end() <= context.source.len);

    const holder = named.parent() orelse return .any;

    switch (holder.javascript.kind()) {
        .assignment_expression => {
            return value_at(
                context,
                child_after(&.{ .below = named, .holder = holder }) orelse return .any,
            );
        },
        .augmented_assignment_expression => {
            const value = child_after(&.{ .below = named, .holder = holder }) orelse return .any;
            const between = context.source[named.span().end()..value.span().offset];
            if (std.mem.find(u8, between, "/=") != null) return .any;
            return value_at(context, value);
        },
        .update_expression, .variable_declarator => return .absent,
        else => return .any,
    }
}

fn separator_from(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start;

    for (0..separator_token_count_max) |_| {
        if (cursor >= range.end) return null;

        const text = context.text(context.tokens[cursor]);
        if (std.mem.eql(u8, text, ":=")) return cursor;
        if (std.mem.eql(u8, text, "=")) return cursor;

        cursor = value_places.past_group(context, cursor);
    }

    return null;
}

fn spans_numbers(context: *const Context, range: TokenRange) bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start;

    for (0..separator_token_count_max) |_| {
        if (cursor >= range.end) return false;
        if (scan.word_in(&range_marks, context.text(context.tokens[cursor]))) return true;

        cursor = value_places.past_group(context, cursor);
    }

    return false;
}

fn spelled_from(context: *const Context, bounds: struct { limit: u32, start: u32 }) Source {
    assert(bounds.start <= bounds.limit);
    assert(bounds.limit <= context.tokens.len);

    var cursor = bounds.start;

    for (0..separator_token_count_max) |_| {
        if (cursor >= bounds.limit) break;

        const token = context.tokens[cursor];
        const text = context.text(token);

        const ends = token.closes_a_group_or_block() or
            token.is_punctuation(.comma) or
            token.is_punctuation(.semicolon) or
            std.mem.eql(u8, text, "=") or
            std.mem.eql(u8, text, ":=") or
            (context.front.language == .odin and token.is_punctuation(.colon));

        if (ends) break;

        cursor = value_places.past_group(context, cursor);
    }

    if (cursor == bounds.start) return .absent;
    return .{ .place = .of_type(.{ .end = @min(cursor, bounds.limit), .start = bounds.start }) };
}

fn type_at(context: *const Context, node: View) Source {
    assert(node.index() < node.node_count());
    assert(node.span().end() <= context.source.len);

    return .{ .place = .of_type(range_of(context, node)) };
}

fn value_at(context: *const Context, node: View) Source {
    assert(node.index() < node.node_count());
    assert(node.span().end() <= context.source.len);

    return .{ .place = .of_value(range_of(context, node)) };
}

fn value_stepped(range: TokenRange, steps: Steps) Place {
    assert(range.start <= range.end);

    return .{ .is_a_type = false, .macro = null, .range = range, .steps = steps };
}

fn zig_declared(context: *const Context, query: Query, node: View, name: u32) Source {
    assert(name < context.tokens.len);
    assert(node.zig.kind() == .var_decl);

    const holder = node.parent() orelse return .absent;

    if (holder.zig.kind() == .assign_destructure) {
        const typed = annotated(context, .{ .limit = range_of(context, holder).end, .name = name });
        if (typed != .absent) return typed;

        const value = holder.children().last() orelse return .absent;
        const whole: Place = .of_value(range_of(context, value));

        return .{ .place = whole.stepped(&position_of(&.{ .below = node, .holder = holder })) };
    }

    const typed = annotated(context, .{ .limit = range_of(context, node).end, .name = name });
    if (typed != .absent) return typed;

    const value = node.children().last() orelse return .absent;
    if (query.is_a_type) return type_at(context, value);
    return value_at(context, value);
}

fn zig_iterated(context: *const Context, node: View, name: u32) Source {
    assert(name < context.tokens.len);
    assert(node.zig.kind() == .@"for");

    const bar = bar_before(context, name) orelse return .absent;
    const close = context.significant_before(bar) orelse return .absent;
    if (!context.tokens[close].is_punctuation(.paren_close)) return .absent;

    const open = context.pairs.partner_of(close) orelse return .absent;
    const position = value_places.position_among(
        context,
        .{ .end = name, .start = bar + 1 },
    ) orelse return .any;

    const header: TokenRange = .{ .end = close, .start = open + 1 };
    const range = value_places.nth_in(context, header, position) orelse return .any;

    if (spans_numbers(context, range)) return .absent;
    return element_of(range);
}

fn zig_prong(context: *const Context, node: View, name: u32) Source {
    assert(name < context.tokens.len);
    assert(node.zig.kind() == .switch_case);

    const range = range_of(context, node);
    const bar = bar_before(context, name) orelse return .absent;
    const position = value_places.position_among(
        context,
        .{ .end = name, .start = bar + 1 },
    ) orelse return .any;

    if (position > 0) return .absent;

    const switched = node.parent() orelse return .absent;
    const operand = switched.child_first() orelse return .absent;
    const whole: Place = .of_value(range_of(context, operand));
    const names_a_tag = context.tokens[range.start].is_punctuation(.dot) and
        range.start + 1 < range.end;

    if (!names_a_tag) return .{ .place = whole };
    return .{ .place = whole.stepped(&.{
        .key = context.text(context.tokens[range.start + 1]),
    }) };
}

fn zig_source(context: *const Context, query: Query, held: *const Bindings.Binding) Source {
    assert(context.front.language == .zig);
    assert(held.node < context.front.node_count());

    const node = context.view(held.node);
    const name = context.lexer_index_from(held.name.offset);
    const range = range_of(context, node);

    switch (node.zig.kind()) {
        .container_field => return annotated(context, .{ .limit = range.end, .name = name }),
        .fn_proto => {
            const spelled = annotated(context, .{
                .limit = @intCast(context.tokens.len),
                .name = name,
            });

            if (!query.is_a_type) return spelled;
            return if (names_the_type_type(context, spelled)) .any else spelled;
        },
        .@"for" => return zig_iterated(context, node, name),
        .@"if", .@"while" => {
            const bar = bar_before(context, name) orelse return .absent;
            const before = context.significant_before(bar) orelse return .absent;
            if (!context.tokens[before].is_punctuation(.paren_close)) return .absent;
            return value_at(context, node.child_first() orelse return .absent);
        },
        .switch_case => return zig_prong(context, node, name),
        .var_decl => return zig_declared(context, query, node, name),
        else => return .absent,
    }
}
