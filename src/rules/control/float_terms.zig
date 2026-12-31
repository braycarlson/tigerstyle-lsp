const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const float_types = @import("float_types.zig");
const macro_names = @import("macro_names.zig");
const rust_types = @import("../rust_types.zig");
const support = @import("../support.zig");
const type_places = @import("type_places.zig");
const value_calls = @import("value_calls.zig");
const value_operators = @import("value_operators.zig");
const value_places = @import("value_places.zig");
const value_sources = @import("value_sources.zig");
const Call = value_calls.Call;
const Candidates = @import("../name_chains.zig").Candidates;
const Context = @import("../context.zig");
const Language = scylla.Language;
const Place = value_places.Place;
const RecentType = @import("../recent.zig").RecentType;
const Source = value_places.Source;
const Steps = value_places.Steps;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const scan = scylla.scan;

pub const Memo = struct {
    rows: RecentType(Key, bool),

    pub const empty: Memo = .{ .rows = .empty };
};

pub const Operand = struct { assertion: u32, range: TokenRange };

const Key = struct {
    binding: u32,
    is_a_type: bool,
    steps: Steps,

    pub fn equals(key: *const Key, other: *const Key) bool {
        assert(key.steps.count <= key.steps.held.len);
        assert(other.steps.count <= other.steps.held.len);

        if (key.binding != other.binding) return false;
        if (key.is_a_type != other.is_a_type) return false;
        return key.steps.equals(&other.steps);
    }
};

const Term = union(enum) {
    binding: Key,
    operands: struct { place: Place, rank: u8 },
    place: Place,
};

const Walk = struct {
    context: *const Context,
    is_full: bool,
    memo: *Memo,
    pending: [pending_count_max]Term,
    pending_count: u32,
    sole_count: u32,
    spent: u32,
    visited: [visited_count_max]Key,
    visited_count: u32,

    fn divides_integers(walk: *Walk, range: TokenRange) bool {
        const context = walk.context;

        assert(is_script(context.front.language));
        assert(range.end <= context.tokens.len);

        for (range.start..range.end) |position| {
            if (walk.spent >= value_operators.token_count_max) return false;

            walk.spent += 1;

            const index: u32 = @intCast(position);
            const token = context.tokens[index];
            const text = context.text(token);

            if (token.kind == .number) {
                if (std.mem.endsWith(u8, text, "n")) return true;
            }

            if (token.kind != .identifier) continue;
            if (std.mem.eql(u8, text, bigint_constructor)) return true;
            if (holds_a_bigint(context, index)) return true;
        }

        return false;
    }

    fn generates_in(walk: *Walk, group: TokenRange) ?u32 {
        const context = walk.context;

        assert(group.start <= group.end);
        assert(group.end <= context.tokens.len);

        if (context.front.language != .python) return null;

        var held: value_operators.Scan = .over(context, group, &walk.spent);

        for (group.start..group.end) |_| {
            const index = held.next() orelse return null;
            if (context.tokens[index].is_punctuation(.comma)) return null;
            if (!std.mem.eql(u8, context.text(context.tokens[index]), "for")) continue;
            return if (index > group.start) index else null;
        }

        return null;
    }

    fn pop(walk: *Walk) ?Term {
        assert(walk.pending_count <= pending_count_max);

        if (walk.pending_count == 0) return null;

        walk.pending_count -= 1;

        return walk.pending[walk.pending_count];
    }

    fn push(walk: *Walk, term: Term) void {
        assert(walk.pending_count <= pending_count_max);

        if (walk.pending_count == pending_count_max) {
            walk.is_full = true;

            return;
        }

        walk.pending[walk.pending_count] = term;
        walk.pending_count += 1;
    }

    fn push_older(walk: *Walk, key: Key) bool {
        const context = walk.context;
        const bindings = context.front.bindings();

        assert(key.binding < bindings.count());
        assert(context.front.language == .odin or context.front.language == .python);

        const name = context.mangled_text(bindings.at(key.binding).name);
        var held = key.binding;

        for (0..older_count_max) |_| {
            held = bindings.binding_older(
                held,
                &.{ .name = name, .source = context.source },
            ) orelse return false;

            walk.spent += 1;

            const source = value_sources.source_of(
                context,
                .{ .binding = held, .is_a_type = key.is_a_type },
            );

            if (walk.push_source(source, key)) return true;
        }

        return true;
    }

    fn push_range(walk: *Walk, place: *const Place, range: TokenRange) void {
        assert(range.start <= range.end);
        assert(range.end <= walk.context.tokens.len);

        if (range.start < range.end) walk.push(.{ .place = place.at(range) });
    }

    fn push_source(walk: *Walk, source: Source, key: Key) bool {
        assert(key.binding < walk.context.front.bindings().count());

        switch (source) {
            .absent => {},
            .any => return true,
            .place => |place| walk.push(.{ .place = .{
                .is_a_type = place.is_a_type or key.is_a_type,
                .macro = place.macro,
                .range = place.range,
                .steps = .joined(.{ .later = &place.steps, .steps = &key.steps }),
            } }),
        }

        return false;
    }

    fn push_stores(walk: *Walk, key: Key, source: Source) bool {
        const bindings = walk.context.front.bindings();

        assert(key.binding < bindings.count());
        assert(source != .any);

        if (key.is_a_type) return false;

        switch (walk.context.front.language) {
            .css, .go, .markup, .zig => return false,
            .javascript, .typescript => {
                const is_typed = switch (source) {
                    .absent, .any => false,
                    .place => |place| place.is_a_type,
                };

                if (is_typed) return false;

                const held = bindings.at(key.binding);
                if (held.class == .constant) return false;
            },
            .odin, .python => return walk.push_older(key),
            .rust => if (source != .absent) return false,
        }

        var references = bindings.references_of(key.binding);

        for (0..reference_count_max) |_| {
            const reference = references.next() orelse return false;

            walk.spent += 1;

            if (!reference.is_store) continue;

            const stored = value_sources.stored_by(walk.context, &reference);
            if (walk.push_source(stored, key)) return true;
        }

        return true;
    }

    fn push_type(walk: *Walk, place: *const Place, range: TokenRange) void {
        assert(range.start <= range.end);
        assert(range.end <= walk.context.tokens.len);

        var typed = place.at(range);

        typed.is_a_type = true;

        walk.push(.{ .place = typed });
    }

    fn read_atom(walk: *Walk, place: *const Place) bool {
        const context = walk.context;
        const index = place.range.start;

        assert(index + 1 == place.range.end);
        assert(index < context.tokens.len);

        const token = context.tokens[index];
        const text = context.text(token);

        if (token.kind == .number) return spells_a_float(context.front.language, text);
        if (!names_a_term(token, text)) return false;

        const named = named_by(context, .{ .index = index, .macro = place.macro });

        switch (named) {
            .function => return false,
            .nothing => {
                if (std.mem.eql(u8, text, "this")) return walk.read_this(place);
                if (names_a_nan(text)) return true;
                if (float_types.names_a_float(text)) return true;
                return walk.read_used_fields(place, text);
            },
            .type => walk.push_type(place, place.range),
            .variable => |binding| {
                const key: Key = .{
                    .binding = binding,
                    .is_a_type = false,
                    .steps = place.steps,
                };

                const switched = value_sources.switched_by(
                    context,
                    .{ .binding = binding, .index = index },
                );

                if (switched) |source| return walk.push_source(source, key);

                walk.push(.{ .binding = key });
            },
        }

        return false;
    }

    fn read_binding(walk: *Walk, raw: Key) bool {
        assert(raw.binding < walk.context.front.bindings().count());
        assert(walk.visited_count <= visited_count_max);

        const key = newest_of(walk.context, raw);

        if (walk.memo.rows.find(key)) |admits| return admits.*;

        for (walk.visited[0..walk.visited_count]) |visited| {
            if (visited.equals(&key)) return false;
        }

        if (walk.visited_count == visited_count_max) return true;

        const stands_alone = walk.pending_count == 0 and walk.sole_count == walk.visited_count;

        walk.visited[walk.visited_count] = key;
        walk.visited_count += 1;

        if (stands_alone) walk.sole_count += 1;

        if (key.is_a_type) {
            if (key.steps.count > 0) {
                if (walk.read_declared(&key)) |admits| return admits;
            }
        }

        const source = value_sources.source_of(
            walk.context,
            .{ .binding = key.binding, .is_a_type = key.is_a_type },
        );

        if (walk.push_source(source, key)) return true;
        return walk.push_stores(key, source);
    }

    fn read_builtin(walk: *Walk, place: *const Place, call: *const Call) bool {
        const context = walk.context;
        const name = context.text(context.tokens[call.callee]);

        assert(context.front.language == .zig);
        assert(name[0] == '@');

        if (scan.word_in(&zig_float_builtins, name)) return true;

        const arguments = call.arguments;
        if (arguments.start >= arguments.end) return false;

        if (std.mem.eql(u8, name, zig_cast_builtin)) {
            const spelled = value_places.nth_in(context, arguments, 0) orelse return false;

            walk.push_type(place, spelled);

            return false;
        }

        if (scan.word_in(&zig_passing_builtins, name)) walk.push_range(place, arguments);
        return false;
    }

    fn read_call(walk: *Walk, place: *const Place) bool {
        const context = walk.context;
        const range = place.range;
        const close = range.end - 1;

        assert(context.tokens[close].is_punctuation(.paren_close));
        assert(range.end <= context.tokens.len);

        const open = context.pairs.partner_of(close) orelse return false;
        if (open <= range.start) return walk.read_literal(place);

        const arguments: TokenRange = .{ .end = close, .start = open + 1 };
        const before = context.tokens[open - 1];

        if (before.is_punctuation(.dot)) {
            walk.push_type(place, arguments);

            return false;
        }

        if (before.is_punctuation(.bang)) return walk.read_macro_call(place, open);

        const callee = Callee.before(context, .{ .end = open, .start = range.start }) orelse
            return walk.read_mentions(place);

        const call: Call = .{
            .arguments = arguments,
            .callee = callee.name,
            .macro = place.macro,
            .start = range.start,
        };

        if (context.text(context.tokens[callee.name])[0] == '@') {
            return walk.read_builtin(place, &call);
        }

        if (walk.read_returned(place, &call)) |admits| return admits;
        if (parses_a_float(context, place, &call)) |admits| return admits;
        if (walk.read_pairs(place, &call)) return false;
        if (walk.read_python_view(place, &call)) return false;
        if (walk.read_script_entries(place, &call)) return false;

        if (callee.types) |types| {
            if (settles(context, &call) orelse true) {
                const site: float_types.Site = .{ .macro = place.macro, .range = types };
                const spelled = float_types.mentioned_in(context, site);
                if (walk.read_spelled(&spelled, &.one(&.result))) return true;
            }
        }

        return walk.read_unread(place, &call);
    }

    fn read_callee(walk: *Walk, place: *const Place, call: *const Call) bool {
        const context = walk.context;
        const named = named_by(context, .{ .index = call.callee, .macro = place.macro });

        assert(call.start <= call.callee);
        assert(call.arguments.end <= context.tokens.len);

        switch (named) {
            .function => return false,
            .nothing => {
                const name = context.text(context.tokens[call.callee]);
                if (!is_script(context.front.language)) return false;
                if (!scan.word_in(&float_types.script_float_arrays, name)) return false;

                walk.push_type(place, .{ .end = call.callee + 1, .start = call.callee });

                return true;
            },
            .type => {
                walk.push_type(place, .{ .end = call.callee + 1, .start = call.callee });

                return true;
            },
            .variable => |binding| {
                walk.push(.{ .binding = .{
                    .binding = binding,
                    .is_a_type = false,
                    .steps = .one(&.result),
                } });

                return false;
            },
        }
    }

    fn read_constant(walk: *Walk, place: *const Place, key: u32) bool {
        const context = walk.context;

        assert(key > place.range.start + 1);
        assert(key < context.tokens.len);

        if (context.front.language != .rust) return false;

        const text = context.text(context.tokens[key]);

        if (!scan.word_in(&rust_integer_constants, text)) {
            const base: TokenRange = .{ .end = key - 1, .start = place.range.start };
            if (names_a_float_type(context, base)) return true;

            walk.push_type(place, base);
        }

        const bindings = context.front.bindings();
        const holder = context.text(context.tokens[key - 2]);
        var candidates = context.names().bindings_named(text);

        for (0..constant_count_max) |_| {
            const index = candidates.next() orelse return false;
            const held = bindings.at(index);
            if (held.class != .constant) continue;
            if (!std.mem.eql(u8, context.span_text(held.name), text)) continue;
            if (!is_held_by(context, held.node, holder)) continue;

            walk.push(.{ .binding = .{
                .binding = index,
                .is_a_type = false,
                .steps = place.steps,
            } });
        }

        return true;
    }

    fn read_declared(walk: *Walk, key: *const Key) ?bool {
        const context = walk.context;
        const name = context.front.bindings().at(key.binding).name;
        const index = context.lexer_index_from(name.offset);

        assert(key.is_a_type);
        assert(key.steps.count > 0);

        const place: Place = .{
            .is_a_type = true,
            .macro = null,
            .range = .{ .end = index + 1, .start = index },
            .steps = key.steps,
        };

        const stepped = type_places.step_declared(context, key.binding, &place);
        if (stepped == .binding) return null;
        return walk.read_stepped(&place, stepped);
    }

    fn read_expression(walk: *Walk, raw: *const Place) bool {
        const context = walk.context;

        assert(raw.range.start <= raw.range.end);
        assert(raw.range.end <= context.tokens.len);

        const place = walk.unwrapped(raw) orelse return false;
        const range = place.range;

        const operator = value_operators.weakest_in(context, range, &walk.spent) orelse {
            return walk.read_primary(&place);
        };

        assert(range.start <= operator.index);
        assert(operator.index < range.end);

        const is_script_file = is_script(context.front.language);

        switch (operator.action) {
            .arithmetic => if (is_script_file) {
                if (holds_a_string(context, range, &walk.spent)) return false;
            },
            .cast => {
                walk.push_type(&place, .{ .end = range.end, .start = operator.index + 1 });

                return false;
            },
            .choice => {
                const text = context.text(context.tokens[operator.index]);

                if (std.mem.eql(u8, text, odin_fallback)) {
                    walk.read_or_else(&place, operator.index);

                    return false;
                }
            },
            .comprehension => {
                walk.push(.{ .place = generated_by(context, &place, operator.index) });

                return false;
            },
            .conditional => {
                const arms = value_operators.arms_of(context, range, &walk.spent) orelse
                    return false;

                walk.push_range(&place, arms.first);
                walk.push_range(&place, arms.second);

                return false;
            },
            .division => {
                if (context.front.language == .python) return true;
                if (is_script_file) return !walk.divides_integers(range);
            },
            .fixed => return false,
        }

        return walk.read_operands(&place, operator.rank);
    }

    fn read_index(walk: *Walk, place: *const Place) bool {
        const context = walk.context;
        const range = place.range;

        assert(context.tokens[range.end - 1].is_punctuation(.bracket_close));
        assert(range.end <= context.tokens.len);

        const open = context.pairs.partner_of(range.end - 1) orelse return false;
        if (open <= range.start) return walk.read_literal(place);

        const before = context.tokens[open - 1];
        if (before.is_punctuation(.bang)) return walk.read_macro_call(place, open);

        const is_optional = std.mem.eql(u8, context.text(before), optional_joint);
        const end = if (is_optional) open - 1 else open;
        if (range.start >= end) return false;

        const inner: TokenRange = .{ .end = range.end - 1, .start = open + 1 };
        const base = place.at(.{ .end = end, .start = range.start });

        if (walk.takes_a_slice(inner)) {
            if (place.steps.count > 0) walk.push(.{ .place = base });
            return false;
        }

        walk.push(.{ .place = base.stepped(&index_step(context, inner)) });

        return false;
    }

    fn read_literal(walk: *Walk, place: *const Place) bool {
        const context = walk.context;
        const range = place.range;

        assert(range.start < range.end);
        assert(range.end <= context.tokens.len);

        const step = place.steps.last() orelse return false;

        if (type_places.spells_a_container(context, range)) {
            walk.push_type(place, range);

            return false;
        }

        const open = context.pairs.partner_of(range.end - 1) orelse return false;

        const is_typed = open > range.start + 1 or
            (open == range.start + 1 and !context.tokens[range.start].is_punctuation(.dot));

        if (is_typed) {
            walk.push_type(place, .{ .end = open, .start = range.start });

            return false;
        }

        const group: TokenRange = .{ .end = range.end - 1, .start = open + 1 };

        if (walk.generates_in(group)) |index| {
            walk.push(.{ .place = generated_by(context, &place.at(group), index) });

            return false;
        }

        const range_taken: ?TokenRange = switch (step) {
            .element, .iterated, .pointee, .result, .unknown => null,
            .key => |key| if (value_places.keyed_in(context, group, key)) |entry|
                entry.range
            else
                return is_filled_later(context, place),
            .position => |position| value_places.nth_in(context, group, position),
        };

        const taken = range_taken orelse {
            if (is_script(context.front.language)) {
                if (is_empty(context, group)) return true;
            }

            return walk.read_mentions(&place.at(group));
        };

        var held = place.at(taken);

        held.steps = place.steps.popped();

        walk.push(.{ .place = held });

        return false;
    }

    fn read_macro_call(walk: *Walk, place: *const Place, open: u32) bool {
        const context = walk.context;

        assert(open > place.range.start);
        assert(open < place.range.end);

        if (context.front.language != .rust) return false;
        if (open < place.range.start + 2) return false;

        const name = open - 2;
        const text = context.text(context.tokens[name]);

        if (scan.word_in(&rust_macros_without_floats, text)) return false;

        if (std.mem.eql(u8, text, rust_list_macro)) {
            if (place.steps.count == 0) return false;
        }

        var arguments = place.at(.{ .end = place.range.end - 1, .start = open + 1 });

        arguments.macro = place.macro orelse name;

        return walk.read_mentions(&arguments);
    }

    fn read_mention(walk: *Walk, place: *const Place, start: u32) ?u32 {
        const context = walk.context;
        const end = place.range.end;

        assert(place.range.start <= start);
        assert(start < end);

        if (opens_a_macro(context, .{ .end = end, .name = start })) |open| {
            const close = context.pairs.partner_of(open) orelse return start + 1;
            const inner: TokenRange = .{ .end = @min(close, end), .start = open + 1 };

            walk.push(.{ .place = .{
                .is_a_type = false,
                .macro = place.macro orelse start,
                .range = inner,
                .steps = .one(&.unknown),
            } });

            const next = @min(close + 1, end);

            assert(next > start);

            return next;
        }

        return walk.read_mentioned_name(place, start);
    }

    fn read_mentioned_name(walk: *Walk, place: *const Place, start: u32) ?u32 {
        const context = walk.context;
        const end = place.range.end;

        assert(place.range.start <= start);
        assert(start < end);

        switch (named_by(context, .{ .index = start, .macro = place.macro })) {
            .function => {
                const returned = value_calls.returned_by(context, &.{
                    .arguments = .{ .end = end, .start = end },
                    .callee = start,
                    .macro = place.macro,
                    .start = start,
                });

                walk.spent += returned.row_count;

                if (returned.admits) return null;

                for (returned.slice()) |range| {
                    const typed: Place = .of_type(range);

                    walk.push(.{ .place = typed.stepped(&.result) });
                }
            },
            .nothing => {
                const text = context.text(context.tokens[start]);

                const admits = names_a_nan(text) or
                    float_types.names_a_float(text) or
                    scan.word_in(&float_types.script_float_arrays, text);

                if (admits) return null;
            },
            .type => |binding| walk.push(.{ .binding = .{
                .binding = binding,
                .is_a_type = true,
                .steps = .one(&.result),
            } }),
            .variable => |binding| {
                const may_name_a_type = context.front.language == .odin and
                    context.front.bindings().at(binding).class == .constant;

                if (may_name_a_type) walk.push(.{ .binding = .{
                    .binding = binding,
                    .is_a_type = true,
                    .steps = .one(&.result),
                } });

                const next = member_last(context, .{ .end = end, .start = start }) + 1;

                const base: Place = .{
                    .is_a_type = false,
                    .macro = place.macro,
                    .range = .{ .end = next, .start = start },
                    .steps = .empty,
                };

                assert(next > start);

                walk.push(.{ .place = base.stepped(&.result) });

                return next;
            },
        }

        return start + 1;
    }

    fn read_mentions(walk: *Walk, place: *const Place) bool {
        const context = walk.context;
        const range = place.range;

        assert(range.start <= range.end);
        assert(range.end <= context.tokens.len);

        if (type_places.reads_a_size(context, place)) return false;

        var cursor = range.start;

        for (range.start..range.end) |_| {
            if (cursor >= range.end) return false;
            if (walk.is_full) return true;
            if (walk.spent >= value_operators.token_count_max) return true;

            walk.spent += 1;

            const token = context.tokens[cursor];
            const text = context.text(token);

            if (token.kind == .number) {
                if (spells_a_float(context.front.language, text)) return true;
            }

            if (std.mem.eql(u8, text, "/")) {
                if (context.front.language == .python) return true;
                if (is_script(context.front.language)) return !walk.divides_integers(range);
            }

            if (names_a_term(token, text)) {
                cursor = walk.read_mention(place, cursor) orelse return true;
            } else if (selects_elements(context, range, cursor)) {
                cursor = @min(value_places.past_group(context, cursor), range.end);
            } else {
                cursor += 1;
            }
        }

        return false;
    }

    fn read_odin_cast(walk: *Walk, place: *const Place) bool {
        const context = walk.context;
        const open = place.range.start + 1;

        assert(context.front.language == .odin);
        assert(open < place.range.end);

        if (!context.tokens[open].is_punctuation(.paren_open)) return false;

        const close = context.pairs.partner_of(open) orelse return false;

        walk.push_type(place, .{ .end = close, .start = open + 1 });

        return false;
    }

    fn read_operands(walk: *Walk, place: *const Place, rank: u8) bool {
        const range = place.range;

        assert(rank <= value_operators.rank_max);
        assert(range.end <= walk.context.tokens.len);

        const found = value_operators.ranked_in(
            walk.context,
            .{ .range = range, .rank = rank },
            &walk.spent,
        ) orelse {
            walk.push_range(place, range);

            return false;
        };

        const rest: TokenRange = .{ .end = range.end, .start = found + 1 };

        if (rest.start < rest.end) {
            walk.push(.{ .operands = .{ .place = place.at(rest), .rank = rank } });
        }

        walk.push_range(place, .{ .end = found, .start = range.start });

        return false;
    }

    fn read_or_else(walk: *Walk, place: *const Place, index: u32) void {
        const context = walk.context;

        assert(context.front.language == .odin);
        assert(place.range.start < index);

        const left = value_places.trimmed(context, .{ .end = index, .start = place.range.start });
        const held = place.at(left);

        walk.push(.{ .place = if (value_sources.spells_a_call(context, left))
            held.stepped(&.{ .position = 0 })
        else
            held });

        walk.push_range(place, .{ .end = place.range.end, .start = index + 1 });
    }

    fn read_pairs(walk: *Walk, place: *const Place, call: *const Call) bool {
        const context = walk.context;
        const name = context.text(context.tokens[call.callee]);

        assert(name.len > 0);
        assert(call.arguments.end <= context.tokens.len);

        switch (context.front.language) {
            .css, .go, .javascript, .markup, .odin, .typescript, .zig => return false,
            .python, .rust => {},
        }

        const numbers = std.mem.eql(u8, name, "enumerate");
        const pairs = numbers or std.mem.eql(u8, name, "zip");
        if (!pairs) return false;
        if (!iterates(&place.steps)) return false;

        const steps = place.steps.popped();

        const position = switch (steps.last() orelse .unknown) {
            .position => |held| held,
            .element, .iterated, .key, .pointee, .result, .unknown => return false,
        };

        if (numbers) {
            if (position == 0) return true;
        }

        const ordinal = if (numbers) position - 1 else position;

        const range = switch (context.front.language) {
            .rust => if (ordinal == 0)
                call.base(context)
            else
                value_places.nth_in(context, call.arguments, ordinal - 1),
            else => value_places.nth_in(context, call.arguments, ordinal),
        };

        var taken = place.at(range orelse return false);

        taken.steps = steps.popped();

        taken.steps.push(
            &(if (context.front.language == .python) .{ .iterated = 0 } else .element),
        );

        walk.push(.{ .place = taken });

        return true;
    }

    fn read_path(walk: *Walk, place: *const Place) bool {
        const context = walk.context;
        const range = place.range;

        assert(range.start + 1 < range.end);
        assert(range.end <= context.tokens.len);

        const key = range.end - 1;
        const joint = context.tokens[key - 1];
        const last = context.tokens[key];
        const text = context.text(last);
        const names = last.kind == .identifier or last.kind == .keyword or last.kind == .number;
        if (!names) return false;
        if (names_a_nan(text)) return true;
        if (context.is_path_separator(joint)) return walk.read_constant(place, key);

        const joins = joint.is_punctuation(.dot) or
            std.mem.eql(u8, context.text(joint), optional_joint);

        if (!joins) return false;

        const base: TokenRange = .{ .end = key - 1, .start = range.start };
        if (base.start >= base.end) return false;
        if (names_a_float_constant(context, base, text)) return true;

        walk.push(.{ .place = place.at(base).stepped(&(if (last.kind == .number)
            index_step(context, .{ .end = range.end, .start = key })
        else
            .{ .key = text })) });

        return false;
    }

    fn read_primary(walk: *Walk, place: *const Place) bool {
        const context = walk.context;
        const range = place.range;

        assert(range.start < range.end);
        assert(range.end <= context.tokens.len);

        if (range.start + 1 == range.end) return walk.read_atom(place);

        const first = context.tokens[range.start];
        const last = context.tokens[range.end - 1];

        if (scan.word_in(&postfix_unwraps, context.text(last))) {
            const drops_a_dot = context.tokens[range.end - 2].is_punctuation(.dot);
            const width: u32 = if (drops_a_dot) 2 else 1;
            if (range.start + width >= range.end) return false;

            const follows = scan.word_in(&postfix_pointers, context.text(last));
            const held = place.at(.{ .end = range.end - width, .start = range.start });

            walk.push(.{ .place = if (follows) held.stepped(&.pointee) else held });

            return false;
        }

        if (context.front.language == .odin) {
            if (scan.word_in(&odin_casts, context.text(first))) return walk.read_odin_cast(place);
        }

        const is_qualified = context.front.language == .rust and
            std.mem.eql(u8, context.text(first), "<");

        if (is_qualified) {
            const site: float_types.Site = .{ .macro = place.macro, .range = range };

            return walk.read_spelled(&float_types.mentioned_in(context, site), &.one(&.element));
        }

        if (runs_a_branch(context, range)) {
            if (context.front.language == .zig) {
                if (first.is_keyword(.branch)) return walk.read_zig_arms(place);
            }

            return walk.read_mentions(place);
        }

        if (last.is_punctuation(.paren_close)) return walk.read_call(place);
        if (last.is_punctuation(.bracket_close)) return walk.read_index(place);
        if (last.kind == .block_end) return walk.read_literal(place);
        return walk.read_path(place);
    }

    fn read_python_view(walk: *Walk, place: *const Place, call: *const Call) bool {
        const context = walk.context;
        const name = context.text(context.tokens[call.callee]);

        assert(name.len > 0);
        assert(call.arguments.end <= context.tokens.len);

        if (context.front.language != .python) return false;
        if (!iterates(&place.steps)) return false;
        if (std.mem.eql(u8, name, python_counter)) return !call.is_a_member(context);

        const base = call.base(context) orelse return false;
        var held = place.at(base);

        if (std.mem.eql(u8, name, "keys")) {
            walk.push(.{ .place = held });

            return true;
        }

        held.steps = place.steps.popped();

        if (std.mem.eql(u8, name, "values")) {
            held.steps.push(&.element);
            walk.push(.{ .place = held });

            return true;
        }

        if (!std.mem.eql(u8, name, "items")) return false;

        const position = switch (held.steps.last() orelse return false) {
            .position => |found| found,
            .element, .iterated, .key, .pointee, .result, .unknown => return false,
        };

        held.steps = held.steps.popped();
        held.steps.push(&(if (position == 0) .{ .iterated = 0 } else .element));
        walk.push(.{ .place = held });

        return true;
    }

    fn read_returned(walk: *Walk, place: *const Place, call: *const Call) ?bool {
        assert(call.arguments.end <= walk.context.tokens.len);
        assert(place.range.start == call.start);

        const returned = value_calls.returned_by(walk.context, call);

        walk.spent += returned.row_count;

        if (returned.admits) return true;

        for (returned.slice()) |range| walk.push_type(place, range);

        return if (returned.is_whole) false else null;
    }

    fn read_script_entries(walk: *Walk, place: *const Place, call: *const Call) bool {
        const context = walk.context;

        assert(call.start <= call.callee);
        assert(call.arguments.end <= context.tokens.len);

        if (!is_script(context.front.language)) return false;
        if (!iterates(&place.steps)) return false;

        const name = context.text(context.tokens[call.callee]);
        const head = context.text(context.tokens[call.start]);
        if (!std.mem.eql(u8, name, script_entries)) return false;
        if (!std.mem.eql(u8, head, script_object)) return false;

        const steps = place.steps.popped();

        const position = switch (steps.last() orelse return false) {
            .position => |held| held,
            .element, .iterated, .key, .pointee, .result, .unknown => return false,
        };

        if (position == 0) return true;

        var held = place.at(call.arguments);

        held.steps = steps.popped();
        held.steps.push(&.element);
        walk.push(.{ .place = held });

        return true;
    }

    fn read_spelled(walk: *Walk, spelled: *const float_types.Spelled, steps: *const Steps) bool {
        assert(steps.count <= steps.held.len);
        assert(walk.pending_count <= pending_count_max);

        if (spelled.admits) return true;

        for (spelled.slice()) |binding| {
            walk.push(.{ .binding = .{
                .binding = binding,
                .is_a_type = true,
                .steps = steps.*,
            } });
        }

        return false;
    }

    fn read_stepped(walk: *Walk, place: *const Place, stepped: type_places.Stepped) bool {
        assert(place.is_a_type);
        assert(place.steps.count > 0);

        switch (stepped) {
            .absent => return false,
            .any => return true,
            .binding => |binding| walk.push(.{ .binding = .{
                .binding = binding,
                .is_a_type = true,
                .steps = place.steps,
            } }),
            .moved => |moved| walk.push(.{ .place = moved }),
            .value => |binding| walk.push(.{ .binding = .{
                .binding = binding,
                .is_a_type = false,
                .steps = place.steps.popped(),
            } }),
            .stuck => |range| {
                const site: float_types.Site = .{ .macro = place.macro, .range = range };
                const selects = place.steps.last().? == .key;
                const steps = if (selects) place.steps else place.steps.popped();

                return walk.read_spelled(&float_types.mentioned_in(walk.context, site), &steps);
            },
        }

        return false;
    }

    fn read_this(walk: *Walk, place: *const Place) bool {
        const context = walk.context;

        assert(is_script(context.front.language));
        assert(place.range.start < place.range.end);

        if (place.steps.count == 0) return false;

        var typed = place.*;

        typed.is_a_type = true;

        return walk.read_stepped(&typed, type_places.step_enclosing(context, &typed));
    }

    fn read_type(walk: *Walk, place: *const Place) bool {
        const context = walk.context;

        assert(place.is_a_type);
        assert(place.range.end <= context.tokens.len);

        if (place.steps.count == 0) {
            const site: float_types.Site = .{ .macro = place.macro, .range = place.range };

            return walk.read_spelled(&float_types.read(context, site), &.empty);
        }

        return walk.read_stepped(place, type_places.step(context, place));
    }

    fn read_unread(walk: *Walk, place: *const Place, call: *const Call) bool {
        const context = walk.context;
        const step = place.steps.last() orelse .result;

        assert(call.start <= call.callee);
        assert(call.arguments.end <= context.tokens.len);

        const base = call.base(context);

        if (base == null) {
            if (walk.read_callee(place, call)) return false;
        }

        if (step != .result) {
            if (base) |held| walk.push_range(place, held);
            return walk.read_mentions(&place.at(call.arguments));
        }

        if (settles(context, call)) |admits| return admits;

        const whole = place.at(call.arguments);
        const held = if (place.steps.count == 0) whole.stepped(&.result) else whole;

        walk.push_range(&held, call.arguments);
        if (base) |range| walk.push_range(&held, range);

        return false;
    }

    fn read_used_fields(walk: *Walk, place: *const Place, name: []const u8) bool {
        const context = walk.context;

        assert(name.len > 0);
        assert(place.range.end <= context.tokens.len);

        var fields: UsedFields = .of(context, name);

        for (0..constant_count_max) |_| {
            walk.push(.{ .binding = .{
                .binding = fields.next() orelse return false,
                .is_a_type = false,
                .steps = place.steps,
            } });
        }

        return true;
    }

    fn read_zig_arms(walk: *Walk, place: *const Place) bool {
        const context = walk.context;
        const range = place.range;

        assert(context.front.language == .zig);
        assert(context.tokens[range.start].is_keyword(.branch));

        const head = value_places.past_group(context, range.start + 1);
        if (head >= range.end) return false;

        const arms: TokenRange = .{ .end = range.end, .start = head };
        var held: value_operators.Scan = .over(context, arms, &walk.spent);
        var start = head;

        for (head..range.end) |_| {
            const index = held.next() orelse break;
            if (!std.mem.eql(u8, context.text(context.tokens[index]), "else")) continue;

            walk.push_range(place, .{ .end = index, .start = start });

            start = index + 1;
        }

        walk.push_range(place, .{ .end = range.end, .start = start });

        return false;
    }

    fn remember(walk: *Walk, admits: bool) void {
        assert(walk.sole_count <= walk.visited_count);
        assert(walk.visited_count <= visited_count_max);

        const count = if (admits) walk.sole_count else walk.visited_count;

        for (walk.visited[0..count]) |key| {
            const row = walk.memo.rows.insert(key, admits);

            assert(row.* == admits);
        }
    }

    fn run(walk: *Walk) bool {
        assert(walk.pending_count == 1);
        assert(walk.visited_count == 0);

        for (0..value_operators.token_count_max) |_| {
            if (walk.is_full) return true;
            if (walk.spent >= value_operators.token_count_max) return true;

            const term = walk.pop() orelse return false;

            walk.spent += 1;

            const admits = switch (term) {
                .binding => |key| walk.read_binding(key),
                .operands => |held| walk.read_operands(&held.place, held.rank),
                .place => |place| if (place.is_a_type)
                    walk.read_type(&place)
                else
                    walk.read_expression(&place),
            };

            if (admits) return true;
        }

        return true;
    }

    fn spells_a_tuple(walk: *Walk, inner: TokenRange) bool {
        assert(inner.start <= inner.end);
        assert(inner.end <= walk.context.tokens.len);

        switch (walk.context.front.language) {
            .python, .rust => {},
            .css, .go, .javascript, .markup, .odin, .typescript, .zig => return false,
        }

        if (inner.start == inner.end) return true;

        var held: value_operators.Scan = .over(walk.context, inner, &walk.spent);

        for (inner.start..inner.end) |_| {
            const index = held.next() orelse return false;
            if (walk.context.tokens[index].is_punctuation(.comma)) return true;
        }

        return false;
    }

    fn starting_at(context: *const Context, memo: *Memo, place: Place) Walk {
        assert(!place.is_a_type);
        assert(place.range.end <= context.tokens.len);

        var walk: Walk = .{
            .context = context,
            .is_full = false,
            .memo = memo,
            .pending = undefined,
            .pending_count = 0,
            .sole_count = 0,
            .spent = 0,
            .visited = undefined,
            .visited_count = 0,
        };

        walk.push(.{ .place = place });

        return walk;
    }

    fn takes_a_slice(walk: *Walk, inner: TokenRange) bool {
        const context = walk.context;

        assert(inner.start <= inner.end);
        assert(inner.end <= context.tokens.len);

        const colon_slices = switch (context.front.language) {
            .go, .odin, .python => true,
            .css, .javascript, .markup, .rust, .typescript, .zig => false,
        };

        var held: value_operators.Scan = .over(context, inner, &walk.spent);

        for (inner.start..inner.end) |_| {
            const index = held.next() orelse return false;
            const token = context.tokens[index];
            if (scan.word_in(&range_marks, context.text(token))) return true;

            const slices = colon_slices and token.is_punctuation(.colon);
            if (slices) return true;
        }

        return false;
    }

    fn unwrapped(walk: *Walk, raw: *const Place) ?Place {
        const context = walk.context;
        var place = raw.*;

        assert(!raw.is_a_type);
        assert(raw.range.end <= context.tokens.len);

        for (0..wrapper_count_max) |_| {
            place.range = value_places.trimmed(context, place.range);

            const range = place.range;
            if (range.start >= range.end) return null;

            if (value_sources.before_an_exit(context, range)) |called| {
                if (value_sources.spells_a_call(context, called)) {
                    place.steps.push(&.{ .position = 0 });
                }

                place.range = called;

                continue;
            }

            const first = context.tokens[range.start];
            const text = context.text(first);

            if (place.steps.count == 0) {
                if (closes_over(context.front.language, text)) return null;
            }

            if (takes_the_address(context.front.language, text)) {
                const step = place.steps.last() orelse return null;
                if (step == .pointee) place.steps = place.steps.popped();

                place.range.start += 1;

                continue;
            }

            if (first.is_punctuation(.paren_open)) {
                const inner = value_places.grouped_in(context, range) orelse return place;
                if (walk.spells_a_tuple(inner)) return place;

                place.range = inner;
            } else if (std.mem.eql(u8, text, "|")) {
                const bar = capture_close(context, range) orelse return null;

                place.range.start = bar + 1;
            } else {
                const follows = context.front.language == .go and std.mem.eql(u8, text, "*");
                const receives = std.mem.eql(u8, text, receive_mark);
                if (follows) place.steps.push(&.pointee);
                if (receives) place.steps.push(&.element);

                const steps = receives or steps_over(context.front.language, text);
                if (!steps) return place;

                place.range.start += 1;
            }
        }

        return null;
    }
};

const Callee = struct {
    name: u32,
    types: ?TokenRange,

    fn before(context: *const Context, range: TokenRange) ?Callee {
        assert(range.start < range.end);
        assert(range.end <= context.tokens.len);

        const last = range.end - 1;
        if (context.tokens[last].kind == .identifier) return .{ .name = last, .types = null };

        var cursor = range.end;
        var depth: u32 = 0;

        for (0..angle_token_count_max) |_| {
            if (cursor <= range.start) return null;

            cursor -= 1;

            const text = context.text(context.tokens[cursor]);

            if (std.mem.eql(u8, text, ">")) depth += 1;
            if (std.mem.eql(u8, text, ">>")) depth += 2;
            if (std.mem.eql(u8, text, "<")) depth -|= 1;
            if (depth == 0) break;
        } else return null;

        if (cursor == last) return null;

        const is_rust = context.front.language == .rust;
        const width: u32 = if (is_rust) 2 else 1;
        if (cursor < range.start + width) return null;

        if (is_rust) {
            if (!context.is_path_separator(context.tokens[cursor - 1])) return null;
        }

        const name = cursor - width;
        if (context.tokens[name].kind != .identifier) return null;
        return .{ .name = name, .types = .{ .end = last, .start = cursor + 1 } };
    }
};

const UsedFields = struct {
    candidates: Candidates,
    context: *const Context,
    name: []const u8,

    fn next(fields: *UsedFields) ?u32 {
        const context = fields.context;
        const bindings = context.front.bindings();

        assert(fields.name.len > 0);

        if (context.front.language != .odin) return null;

        for (0..constant_count_max) |_| {
            const index = fields.candidates.next() orelse return null;
            const held = bindings.at(index);
            if (held.class != .field) continue;
            if (std.mem.eql(u8, context.span_text(held.name), fields.name)) return index;
        }

        return null;
    }

    fn of(context: *const Context, name: []const u8) UsedFields {
        assert(name.len > 0);
        assert(name.len <= context.source.len);

        return .{
            .candidates = context.names().bindings_named(name),
            .context = context,
            .name = name,
        };
    }
};

const Named = union(enum) {
    function,
    nothing,
    type: u32,
    variable: u32,
};

const angle_token_count_max: u32 = 256;
const bigint_constructor = "BigInt";
const bigint_type_name = "bigint";

const calls_without_nan = [_][]const u8{
    "Array",
    "BigInt",
    "Boolean",
    "Float32bits",
    "Float64bits",
    "Object",
    "Signbit",
    "String",
    "bool",
    "cap",
    "chr",
    "hash",
    "includes",
    "isNaN",
    "isclose",
    "isfinite",
    "isinf",
    "isinstance",
    "isnan",
    "join",
    "len",
    "list",
    "make",
    "new",
    "range",
    "repr",
    "str",
    "stringify",
    "toExponential",
    "toFixed",
    "toLocaleString",
    "toPrecision",
    "toString",
    "tuple",
};

const capture_token_count_max: u32 = 256;
const constant_count_max: u32 = 16;
const go_calls_without_nan = [_][]const u8{ "Alignof", "Offsetof", "Sizeof", "copy" };
const math_name = "Math";
const math_package = "math";
const member_count_max: u32 = 8;
const nan_names = [_][]const u8{ "NAN", "NaN", "nan" };

const odin_calls_without_nan = [_][]const u8{
    "align_of",
    "append",
    "append_elem",
    "append_elems",
    "card",
    "copy",
    "offset_of",
    "size_of",
    "typeid_of",
};

const odin_casts = [_][]const u8{ "cast", "transmute" };
const odin_fallback = "or_else";
const older_count_max: u32 = 64;
const optional_joint = "?.";
const pending_count_max: u32 = 32;
const postfix_pointers = [_][]const u8{ ".*", "^" };
const postfix_unwraps = [_][]const u8{ "!", ".*", "?", "^" };
const python_counter = "range";
const python_rounding_calls = [_][]const u8{ "ceil", "floor", "int", "trunc" };
const range_marks = [_][]const u8{ "..", "...", "..<", "..=" };
const receive_mark = "<-";
const reference_count_max: u32 = 256;

const rust_calls_without_nan = [_][]const u8{
    "align_of",
    "align_of_val",
    "all",
    "any",
    "capacity",
    "classify",
    "cmp",
    "contains",
    "contains_key",
    "count",
    "ends_with",
    "eq",
    "ge",
    "gt",
    "le",
    "lt",
    "ne",
    "partial_cmp",
    "position",
    "rposition",
    "size_of",
    "size_of_val",
    "starts_with",
    "to_bits",
    "to_string",
    "total_cmp",
    "type_name",
};

const rust_integer_constants = [_][]const u8{
    "DIGITS",
    "MANTISSA_DIGITS",
    "MAX_10_EXP",
    "MAX_EXP",
    "MIN_10_EXP",
    "MIN_EXP",
    "RADIX",
};

const rust_list_macro = "vec";

const rust_macros_without_floats = [_][]const u8{
    "column",
    "concat",
    "file",
    "format",
    "include_str",
    "line",
    "matches",
    "module_path",
    "stringify",
};

const script_calls_with_elements = [_][]const u8{
    "concat",
    "fill",
    "flatMap",
    "from",
    "map",
    "of",
    "push",
    "reduce",
    "unshift",
    "with",
};

const script_closing_words = [_][]const u8{
    "class",
    "delete",
    "function",
    "new",
    "typeof",
    "void",
};

const script_entries = "entries";

const script_float_calls = [_][]const u8{
    "NaN",
    "Number",
    "getTime",
    "parseFloat",
    "parseInt",
};

const script_object = "Object";
const self_type_name = "Self";

const stepped_words = [_][]const u8{
    "async",
    "auto_cast",
    "await",
    "comptime",
    "move",
    "mut",
    "nosuspend",
    "try",
};

const visited_count_max: u32 = 64;
const wrapper_count_max: u32 = 64;
const zig_cast_builtin = "@as";
const zig_float_builtins = [_][]const u8{ "@floatCast", "@floatFromInt" };

const zig_passing_builtins = [_][]const u8{
    "@abs",
    "@ceil",
    "@cos",
    "@exp",
    "@exp2",
    "@floor",
    "@log",
    "@log10",
    "@log2",
    "@max",
    "@min",
    "@mod",
    "@mulAdd",
    "@rem",
    "@round",
    "@sin",
    "@sqrt",
    "@tan",
    "@trunc",
};

pub fn admits_nan(context: *const Context, memo: *Memo, operand: Operand) bool {
    assert(operand.assertion < context.tokens.len);
    assert(operand.range.start < operand.range.end);
    assert(operand.range.end <= context.tokens.len);

    const place: Place = .{
        .is_a_type = false,
        .macro = macro_of(context, operand.assertion),
        .range = operand.range,
        .steps = .empty,
    };

    if (place.macro) |macro| {
        const rebinds = macro_names.may_rebind(context, &.{
            .assertion = operand.assertion,
            .macro = macro,
            .range = operand.range,
        });

        if (rebinds) return true;
    }

    if (!holds_a_variable(context, &place)) return false;

    var walk: Walk = .starting_at(context, memo, place);
    const admits = walk.run();

    walk.remember(admits);

    return admits;
}

fn capture_close(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const end = @min(range.end, range.start + capture_token_count_max);

    for (range.start + 1..end) |position| {
        if (std.mem.eql(u8, context.text(context.tokens[position]), "|")) return @intCast(position);
    }

    return null;
}

fn closes_over(language: Language, text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, text, "!")) return true;
    if (std.mem.eql(u8, text, "~")) return true;

    return switch (language) {
        .css, .go, .markup, .odin, .rust, .zig => false,
        .javascript, .typescript => scan.word_in(&script_closing_words, text),
        .python => std.mem.eql(u8, text, "not") or std.mem.eql(u8, text, "lambda"),
    };
}

fn generated_by(context: *const Context, place: *const Place, index: u32) Place {
    const range = place.range;

    assert(context.front.language == .python);
    assert(range.start < index);
    assert(index < range.end);

    const waits = std.mem.eql(u8, context.text(context.tokens[index - 1]), "async");
    var held = place.at(.{ .end = if (waits) index - 1 else index, .start = range.start });
    const step = place.steps.last() orelse return held;

    held.steps = place.steps.popped();

    var cursor = held.range.start;

    for (held.range.start..held.range.end) |_| {
        if (cursor >= held.range.end) break;

        if (context.tokens[cursor].is_punctuation(.colon)) {
            held.range = if (step == .iterated)
                .{ .end = cursor, .start = held.range.start }
            else
                .{ .end = held.range.end, .start = cursor + 1 };

            break;
        }

        cursor = value_places.past_group(context, cursor);
    }

    return held;
}

fn holds_a_bigint(context: *const Context, index: u32) bool {
    assert(is_script(context.front.language));
    assert(index < context.tokens.len);

    const binding = switch (named_by(context, .{ .index = index, .macro = null })) {
        .variable => |held| held,
        .function, .nothing, .type => return false,
    };

    const source = value_sources.source_of(context, .{ .binding = binding, .is_a_type = false });

    const range = switch (source) {
        .absent, .any => return false,
        .place => |place| value_places.trimmed(context, place.range),
    };

    if (range.start >= range.end) return false;

    const token = context.tokens[range.start];
    const text = context.text(token);

    if (token.kind == .number) return std.mem.endsWith(u8, text, "n");
    if (std.mem.eql(u8, text, bigint_type_name)) return true;
    return std.mem.eql(u8, text, bigint_constructor);
}

fn holds_a_string(context: *const Context, range: TokenRange, spent: *u32) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var held: value_operators.Scan = .over(context, range, spent);

    for (range.start..range.end) |_| {
        const index = held.next() orelse return false;
        const token = context.tokens[index];
        if (token.kind == .string) return true;
        if (std.mem.startsWith(u8, context.text(token), "`")) return true;
    }

    return false;
}

fn holds_a_variable(context: *const Context, place: *const Place) bool {
    const range = place.range;

    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    for (range.start..range.end) |position| {
        const index: u32 = @intCast(position);
        const token = context.tokens[index];
        if (!names_a_term(token, context.text(token))) continue;

        if (index > range.start) {
            const joint = context.tokens[index - 1];
            if (joint.is_punctuation(.dot)) continue;

            if (context.is_path_separator(joint)) {
                if (names_a_constant(context, context.text(token))) return true;

                continue;
            }
        }

        if (std.mem.eql(u8, context.text(token), "this")) return true;

        switch (named_by(context, .{ .index = index, .macro = place.macro })) {
            .function => {},
            .type => {
                const selects = is_script(context.front.language) and
                    index + 1 < range.end and
                    context.tokens[index + 1].is_punctuation(.dot);

                if (selects) return true;
            },
            .nothing => if (place.macro) |macro| {
                if (!rust_types.reads_a_scope_at(context, macro)) return true;
            } else {
                var fields: UsedFields = .of(context, context.text(token));
                if (fields.next() != null) return true;
            },
            .variable => |binding| {
                const holds_a_type = context.front.language == .zig and
                    zig_declares_a_type(context, binding);

                if (!holds_a_type) return true;
            },
        }
    }

    return false;
}

fn index_step(context: *const Context, inner: TokenRange) value_places.Step {
    assert(inner.start <= inner.end);
    assert(inner.end <= context.tokens.len);

    if (inner.start + 1 != inner.end) return .element;

    const token = context.tokens[inner.start];
    const text = context.text(token);

    if (token.kind == .string) {
        const key = std.mem.trim(u8, text, "\"'`");
        if (key.len == 0) return .element;

        const has_keyed_fields = is_script(context.front.language) or
            context.front.language == .python;

        return if (has_keyed_fields) .{ .key = key } else .element;
    }

    if (token.kind != .number) return .element;

    const position = std.fmt.parseInt(u16, text, 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return .element,
    };

    return .{ .position = position };
}

fn is_a_typed_constant(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    if (context.front.language != .odin) return false;

    const node = bindings.at(binding).node;
    if (node >= context.front.node_count()) return false;

    const above = context.view(node).odin.parent() orelse return false;

    return above.kind() == .const_type_declaration;
}

fn is_empty(context: *const Context, group: TokenRange) bool {
    assert(group.start <= group.end);
    assert(group.end <= context.tokens.len);

    const held = value_places.trimmed(context, group);

    return held.start == held.end;
}

fn is_filled_later(context: *const Context, place: *const Place) bool {
    assert(place.range.start < place.range.end);
    assert(place.range.end <= context.tokens.len);

    if (!is_script(context.front.language)) return false;
    if (context.tokens[place.range.end - 1].kind != .block_end) return false;
    return !type_places.reads_a_size(context, place);
}

fn is_held_by(context: *const Context, node: u32, holder: []const u8) bool {
    assert(node < context.front.node_count());
    assert(holder.len > 0);

    if (std.mem.eql(u8, holder, self_type_name)) return true;

    const item = context.view(node).rust.parent() orelse return true;
    if (item.kind() != .impl_item_const) return true;

    const spelled = type_places.enclosing_type(context, item.span().offset) orelse return true;
    if (spelled.start >= spelled.end) return true;

    const last = float_types.path_last(context, .{ .end = spelled.end, .start = spelled.start });

    return std.mem.eql(u8, context.text(context.tokens[last]), holder);
}

fn is_script(language: Language) bool {
    return switch (language) {
        .javascript, .typescript => true,
        .css, .go, .markup, .odin, .python, .rust, .zig => false,
    };
}

fn iterates(steps: *const Steps) bool {
    assert(steps.count <= steps.held.len);

    return switch (steps.last() orelse return false) {
        .element, .iterated => true,
        .key, .pointee, .position, .result, .unknown => false,
    };
}

fn macro_of(context: *const Context, assertion: u32) ?u32 {
    assert(assertion < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.front.language != .rust) return null;
    if (rust_types.macro_around(context, assertion)) |macro| return macro;

    const mark = context.significant_after(assertion) orelse return null;
    if (!context.tokens[mark].is_punctuation(.bang)) return null;
    return assertion;
}

fn member_last(context: *const Context, bounds: struct { end: u32, start: u32 }) u32 {
    assert(bounds.start < bounds.end);
    assert(bounds.end <= context.tokens.len);

    var last = bounds.start;

    for (0..member_count_max) |_| {
        if (last + 2 >= bounds.end) return last;
        if (!context.tokens[last + 1].is_punctuation(.dot)) return last;

        const key = context.tokens[last + 2];
        const names = key.kind == .identifier or key.kind == .number;
        if (!names) return last;

        if (last + 3 < bounds.end) {
            if (context.tokens[last + 3].is_punctuation(.paren_open)) return last;
        }

        last += 2;
    }

    assert(last < bounds.end);

    return last;
}

fn named_by(context: *const Context, name: float_types.Name) Named {
    assert(name.index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const binding = float_types.binding_named(context, name) orelse return .nothing;

    return switch (context.front.bindings().at(binding).class) {
        .function, .method => .function,
        .import => .nothing,
        .type => if (is_a_typed_constant(context, binding))
            .{ .variable = binding }
        else
            .{ .type = binding },
        .constant, .field, .local, .other, .parameter, .variant => .{ .variable = binding },
    };
}

fn names_a_constant(context: *const Context, name: []const u8) bool {
    const bindings = context.front.bindings();

    assert(name.len > 0);
    assert(bindings.count() <= std.math.maxInt(u32));

    if (context.front.language != .rust) return false;

    var candidates = context.names().bindings_named(name);

    for (0..constant_count_max) |_| {
        const held = bindings.at(candidates.next() orelse return false);
        if (held.class != .constant) continue;
        if (std.mem.eql(u8, context.span_text(held.name), name)) return true;
    }

    return false;
}

fn names_a_float_constant(context: *const Context, base: TokenRange, name: []const u8) bool {
    assert(base.start < base.end);
    assert(base.end <= context.tokens.len);

    const holder = context.tokens[base.end - 1];
    if (!std.mem.eql(u8, context.text(holder), math_package)) return false;

    return switch (context.front.language) {
        .css, .javascript, .markup, .rust, .typescript => false,
        .go => !std.mem.startsWith(u8, name, "MaxInt") and
            !std.mem.startsWith(u8, name, "MaxUint") and
            !std.mem.startsWith(u8, name, "MinInt"),
        .odin, .python => true,
        .zig => !std.mem.startsWith(u8, name, "max") and !std.mem.startsWith(u8, name, "min"),
    };
}

fn names_a_float_type(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    for (range.start..range.end) |position| {
        const token = context.tokens[position];
        if (token.kind != .identifier) continue;
        if (float_types.names_a_float(context.text(token))) return true;
    }

    return false;
}

fn names_a_nan(text: []const u8) bool {
    assert(text.len > 0);

    return scan.word_in(&nan_names, text);
}

fn names_a_term(token: Token, text: []const u8) bool {
    assert(text.len == token.length);

    if (token.kind == .identifier) return true;
    if (token.kind != .keyword) return false;
    return std.mem.eql(u8, text, "self") or std.mem.eql(u8, text, "this");
}

fn newest_of(context: *const Context, key: Key) Key {
    const bindings = context.front.bindings();

    assert(key.binding < bindings.count());

    if (context.front.language != .python) return key;

    const held = bindings.at(key.binding);
    const name = context.mangled_text(held.name);

    assert(name.len > 0);

    const newest = bindings.binding_newest(
        held.scope,
        &.{ .name = name, .source = context.source },
    );

    return .{
        .binding = newest orelse key.binding,
        .is_a_type = key.is_a_type,
        .steps = key.steps,
    };
}

fn opens_a_macro(context: *const Context, bounds: struct { end: u32, name: u32 }) ?u32 {
    assert(bounds.name < bounds.end);
    assert(bounds.end <= context.tokens.len);

    if (context.front.language != .rust) return null;
    if (bounds.name + 2 >= bounds.end) return null;
    if (!context.tokens[bounds.name + 1].is_punctuation(.bang)) return null;
    if (!context.tokens[bounds.name + 2].opens_a_group_or_block()) return null;
    return bounds.name + 2;
}

fn parses_a_float(context: *const Context, place: *const Place, call: *const Call) ?bool {
    const name = context.text(context.tokens[call.callee]);

    assert(name.len > 0);
    assert(place.range.start == call.start);

    const parses = switch (context.front.language) {
        .css, .javascript, .markup, .python, .rust, .typescript, .zig => false,
        .go => std.mem.eql(u8, name, "ParseFloat"),
        .odin => std.mem.startsWith(u8, name, "parse_f"),
    };

    if (!parses) return null;

    return switch (place.steps.last() orelse return true) {
        .position => |position| position == 0,
        .element, .iterated, .key, .pointee, .result, .unknown => true,
    };
}

fn runs_a_branch(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const first = context.tokens[range.start];

    switch (context.front.language) {
        .css, .go, .javascript, .markup, .odin, .python, .typescript => return false,
        .rust => {
            if (context.tokens[range.end - 1].kind != .block_end) return false;
            if (first.kind == .block_start) return true;
            return first.kind == .keyword;
        },
        .zig => {
            if (first.is_keyword(.branch)) return true;
            if (first.is_keyword(.match)) return true;
            if (first.kind == .block_start) return true;
            return context.tokens[range.start + 1].is_punctuation(.colon);
        },
    }
}

fn selects_elements(context: *const Context, range: TokenRange, index: u32) bool {
    assert(range.start <= index);
    assert(index < range.end);

    if (index == range.start) return false;

    const token = context.tokens[index];
    const before = context.tokens[index - 1];

    if (token.is_punctuation(.bracket_open)) {
        if (before.closes_a_group()) return true;
        if (before.kind == .identifier) return true;
        return std.mem.eql(u8, context.text(before), optional_joint);
    }

    if (!token.is_punctuation(.paren_open)) return false;
    if (!is_script(context.front.language)) return false;
    if (before.kind != .identifier) return false;
    if (index < range.start + 2) return false;
    if (!context.tokens[index - 2].is_punctuation(.dot)) return false;
    return !scan.word_in(&script_calls_with_elements, context.text(before));
}

fn settles(context: *const Context, call: *const Call) ?bool {
    assert(call.callee < context.tokens.len);
    assert(context.tokens[call.callee].kind == .identifier);

    const language = context.front.language;
    const name = context.text(context.tokens[call.callee]);
    const is_named_here = float_types.binding_named(
        context,
        .{ .index = call.callee, .macro = call.macro },
    ) != null;

    if (names_a_nan(name)) return true;

    if (!is_named_here) {
        if (float_types.names_a_float(name)) return true;
    }

    if (is_script(language)) {
        if (scan.word_in(&script_float_calls, name)) return true;
    }

    if (tests_a_number(name)) return false;
    if (support.is_primitive_type(context, name)) return false;

    const head = context.text(context.tokens[call.start]);
    if (std.mem.eql(u8, head, math_name)) return null;

    return switch (language) {
        .css, .markup => false,
        .go => settled: {
            if (scan.word_in(&calls_without_nan, name)) break :settled false;
            if (scan.word_in(&go_calls_without_nan, name)) break :settled false;
            break :settled null;
        },
        .odin => settled: {
            if (scan.word_in(&calls_without_nan, name)) break :settled false;
            if (scan.word_in(&odin_calls_without_nan, name)) break :settled false;
            break :settled null;
        },
        .javascript, .python, .typescript => settled: {
            const rounds = scan.word_in(&python_rounding_calls, name);
            if (rounds) break :settled false;
            if (scan.word_in(&calls_without_nan, name)) break :settled false;
            break :settled null;
        },
        .rust => settled: {
            if (scan.word_in(&rust_calls_without_nan, name)) break :settled false;
            if (std.mem.eql(u8, name, "len")) break :settled false;
            break :settled null;
        },
        .zig => if (scan.word_in(&calls_without_nan, name)) false else null,
    };
}

fn spells_a_float(language: Language, text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    const is_hexadecimal = std.mem.startsWith(u8, text, "0x") or
        std.mem.startsWith(u8, text, "0X");

    if (is_hexadecimal) return std.mem.findAny(u8, text, "pP") != null;
    if (std.mem.findScalar(u8, text, '.') != null) return true;
    if (is_script(language)) return false;

    const has_a_radix = text.len > 1 and text[0] == '0' and std.ascii.isAlphabetic(text[1]);

    if (has_a_radix) {
        if (std.mem.findScalar(u8, "eEf", text[1]) == null) return false;
    }

    if (std.mem.findAny(u8, text, "eE") != null) return !std.mem.endsWith(u8, text, "size");

    const last = text[text.len - 1];

    return switch (language) {
        .css, .javascript, .markup, .typescript, .zig => false,
        .go, .odin => last == 'i' or last == 'j' or last == 'k',
        .python => last == 'j' or last == 'J',
        .rust => std.mem.endsWith(u8, text, "f32") or std.mem.endsWith(u8, text, "f64"),
    };
}

fn steps_over(language: Language, text: []const u8) bool {
    assert(text.len > 0);

    if (scan.word_in(&stepped_words, text)) return true;
    if (std.mem.eql(u8, text, "+")) return true;
    if (std.mem.eql(u8, text, "-")) return true;
    if (std.mem.eql(u8, text, "...")) return true;

    return switch (language) {
        .css, .javascript, .markup, .odin, .typescript, .zig => false,
        .go => std.mem.eql(u8, text, "*"),
        .python => std.mem.eql(u8, text, "*") or std.mem.eql(u8, text, "**"),
        .rust => std.mem.eql(u8, text, "*") or
            std.mem.eql(u8, text, "&") or
            std.mem.eql(u8, text, "&&") or
            std.mem.eql(u8, text, "||"),
    };
}

fn takes_the_address(language: Language, text: []const u8) bool {
    assert(text.len > 0);

    return switch (language) {
        .css, .javascript, .markup, .python, .rust, .typescript => false,
        .go, .odin, .zig => std.mem.eql(u8, text, "&"),
    };
}

fn tests_a_number(name: []const u8) bool {
    assert(name.len > 0);

    const tests = std.mem.startsWith(u8, name, "Is") or std.mem.startsWith(u8, name, "is");
    if (!tests) return false;
    if (name.len < 3) return false;
    return name[2] == '_' or std.ascii.isUpper(name[2]);
}

fn zig_declares_a_type(context: *const Context, binding: u32) bool {
    assert(context.front.language == .zig);
    assert(binding < context.front.bindings().count());

    const source = value_sources.source_of(context, .{ .binding = binding, .is_a_type = false });

    const range = switch (source) {
        .absent, .any => return false,
        .place => |place| typed: {
            if (place.is_a_type) return false;
            break :typed value_places.trimmed(context, place.range);
        },
    };

    if (range.start >= range.end) return false;

    const token = context.tokens[range.start];
    if (token.kind != .identifier) return false;
    if (range.start + 1 != range.end) return false;
    return float_types.names_a_float(context.text(token));
}
