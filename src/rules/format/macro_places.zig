const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const stream = scylla.stream;
const Context = @import("../context.zig");
const RustKind = scylla.rust.Kind;

definitions: Definitions,
depth: u32,
groups: [scylla.limits.bracket_depth_max]Group,

const MacroPlaces = @This();

pub const Place = enum {
    definition,
    matcher,
    source,
    spelled,
    tokens,
    unverified,
};

const Arm = struct {
    allows_comma: bool,
    close: u32,
    open: u32,
    reading: ArmReading,
};

const ArmReading = enum { parsed, spelled, tokens };

const Definition = struct {
    allows_comma: bool,
    name: []const u8,
    open: u32,
    reading: Reading,
};

const Definitions = struct {
    built: bool,
    count: u32,
    overflowed: bool,
    rows: [definition_count_max]Definition,

    const unbuilt: Definitions = .{
        .built = false,
        .count = 0,
        .overflowed = false,
        .rows = undefined,
    };

    fn allows_comma(definitions: *Definitions, context: *const Context, name: []const u8) ?bool {
        assert(name.len > 0);
        assert(context.conventions.macros_invoke_with_bang);

        definitions.ensure(context);

        if (definitions.overflowed) return false;

        var found = false;

        for (definitions.rows[0..definitions.count]) |row| {
            if (!std.mem.eql(u8, row.name, name)) continue;
            if (!row.allows_comma) return false;

            found = true;
        }

        return if (found) true else null;
    }

    fn ensure(definitions: *Definitions, context: *const Context) void {
        assert(definitions.count <= definition_count_max);

        if (definitions.built) return;

        assert(definitions.count == 0);

        definitions.built = true;

        for (context.tokens, 0..) |token, position| {
            const index: u32 = @intCast(position);
            if (!token.opens_a_group_or_block()) continue;

            const name = definition_name(context, index) orelse continue;
            if (follows_a_sigil(context, name)) continue;

            if (definitions.count == definition_count_max) {
                definitions.overflowed = true;

                return;
            }

            definitions.rows[definitions.count] = definition_at(context, .{
                .name = name,
                .open = index,
            });

            definitions.count += 1;
        }
    }

    fn reading_of(definitions: *Definitions, context: *const Context, name: []const u8) ?Reading {
        assert(name.len > 0);
        assert(context.conventions.macros_invoke_with_bang);

        definitions.ensure(context);

        if (definitions.overflowed) return .refused;

        var found: ?Reading = null;

        for (definitions.rows[0..definitions.count]) |row| {
            if (!std.mem.eql(u8, row.name, name)) continue;
            if (row.reading == .refused) return .refused;
            if (found != .spelled) found = row.reading;
        }

        return found;
    }

    fn takes_the_list(
        definitions: *const Definitions,
        context: *const Context,
        options: *const struct { name: []const u8, path: []const Group },
    ) bool {
        assert(definitions.built);
        assert(options.path.len > 0);

        for (definitions.rows[0..definitions.count]) |*row| {
            if (!std.mem.eql(u8, row.name, options.name)) continue;
            if (!definition_takes(context, row, options.path)) return false;
        }

        return true;
    }
};

const Group = struct {
    invocation: u32,
    open: u32,
    place: Place,
};

const ParsedArm = struct {
    arm: ?Arm,
    next: u32,
};

const Patterns = struct {
    count: u32 = 0,
    holds_tokens: bool = false,
    opens: [arm_count_max]u32 = undefined,

    fn add(patterns: *Patterns, open: u32) bool {
        assert(open > 0);
        assert(patterns.count <= patterns.opens.len);

        if (patterns.count == patterns.opens.len) return false;

        patterns.opens[patterns.count] = open;
        patterns.count += 1;

        assert(patterns.count > 0);

        return true;
    }

    fn slice(patterns: *const Patterns) []const u32 {
        assert(patterns.count <= patterns.opens.len);

        return patterns.opens[0..patterns.count];
    }
};

const Reading = enum { parsed, refused, spelled };
const any_tokens_reversed = [_]?[]const u8{ ")", "tt", ":", null, "$", "(", "$" };
const arm_arrow = "=>";
const arm_count_max: u32 = 64;
const declaration_word = "macro";
const definition_count_max: u32 = 256;
const definition_word = "macro_rules";
const matcher_token_count_max: u32 = 4_096;
const metavariable_sigil = "$";
const optional_repetition_operators = [_][]const u8{ "*", "?" };

const parsed_fragments = [_][]const u8{
    "block",
    "expr",
    "expr_2021",
    "ident",
    "item",
    "lifetime",
    "literal",
    "pat",
    "pat_param",
    "path",
    "stmt",
    "ty",
    "vis",
};

const repeat_one_or_more_operators = [_][]const u8{ "*", "+" };
const repetition_operators = [_][]const u8{ "*", "+", "?" };

const std_comma_macros = [_][]const u8{
    "assert",
    "assert_eq",
    "assert_ne",
    "cfg",
    "compile_error",
    "concat",
    "dbg",
    "debug_assert",
    "debug_assert_eq",
    "debug_assert_ne",
    "env",
    "eprint",
    "eprintln",
    "format",
    "format_args",
    "include",
    "include_bytes",
    "include_str",
    "matches",
    "option_env",
    "panic",
    "print",
    "println",
    "todo",
    "unimplemented",
    "unreachable",
    "vec",
    "write",
    "writeln",
};

const std_macro_roots = [_][]const u8{ "alloc", "core", "std" };

pub const start: MacroPlaces = .{
    .definitions = .unbuilt,
    .depth = 0,
    .groups = undefined,
};

pub fn admits_a_list(places: *MacroPlaces, context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(places.depth <= places.groups.len);

    if (!context.conventions.macros_invoke_with_bang) return true;
    if (!context.tokens[index].opens_a_group_or_block()) return true;

    if (invoked_name(context, index)) |name| {
        if (!places.accepts_a_comma(context, name)) return false;
    }

    assert(places.depth > 0);

    const last = places.depth - 1;
    const group = places.groups[last];

    assert(group.open == index);

    if (last == 0) return true;

    const outer = places.groups[last - 1];
    if (outer.place != .spelled) return true;

    const opened = places.groups[outer.invocation].open;
    const name = context.text(context.tokens[invoked_name(context, opened).?]);

    return places.definitions.takes_the_list(context, &.{
        .name = name,
        .path = places.groups[outer.invocation + 1 .. places.depth],
    });
}

pub fn inside(places: *const MacroPlaces) Place {
    assert(places.depth <= places.groups.len);

    if (places.depth == 0) return .source;
    return places.groups[places.depth - 1].place;
}

pub fn opens_a_repetition(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);

    if (!context.conventions.macros_invoke_with_bang) return false;
    if (!context.tokens[open].is_punctuation(.paren_open)) return false;
    return follows_a_sigil(context, open);
}

pub fn repeats(context: *const Context, last: u32) bool {
    const tokens = context.tokens;

    assert(last < tokens.len);

    if (!context.conventions.macros_invoke_with_bang) return false;
    if (!scan.word_in(&repetition_operators, context.text(tokens[last]))) return false;

    var group_close = context.significant_before(last) orelse return false;

    if (!tokens[group_close].is_punctuation(.paren_close)) {
        group_close = context.significant_before(group_close) orelse return false;
    }

    if (!tokens[group_close].is_punctuation(.paren_close)) return false;

    const group_open = context.pairs.open_of(group_close) orelse return false;

    assert(group_open < group_close);

    return opens_a_repetition(context, group_open);
}

pub fn step(places: *MacroPlaces, context: *const Context, index: u32) Place {
    assert(index < context.tokens.len);
    assert(places.depth <= places.groups.len);

    if (!context.conventions.macros_invoke_with_bang) return .source;

    const token = context.tokens[index];

    if (token.closes_a_group_or_block()) {
        if (context.pairs.open_of(index)) |open| {
            assert(places.depth > 0);

            places.depth -= 1;

            assert(places.groups[places.depth].open == open);
        }
    }

    const held = places.inside();
    if (!token.opens_a_group_or_block()) return held;
    if (context.pairs.partner_of(index) == null) return held;

    const group = places.group_at(context, index);

    places.groups[places.depth] = group;
    places.depth += 1;

    return if (lists_macro_parameters(context, index)) .matcher else held;
}

fn accepts_a_comma(places: *MacroPlaces, context: *const Context, name: u32) bool {
    assert(name < context.tokens.len);
    assert(context.conventions.macros_invoke_with_bang);

    const text = context.text(context.tokens[name]);

    if (qualifies(context, name)) |separator| {
        return names_a_std_macro(context, .{ .name = name, .separator = separator });
    }

    return places.definitions.allows_comma(context, text) orelse
        scan.word_in(&std_comma_macros, text);
}

fn allows_trailing_comma(context: *const Context, open: u32) bool {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(tokens[open].opens_a_group_or_block());

    const close = context.pairs.partner_of(open) orelse return false;
    const last = context.significant_before(close) orelse return false;
    if (last <= open) return false;
    if (tokens[last].is_punctuation(.comma)) return true;

    const operator = context.text(tokens[last]);
    if (!scan.word_in(&repetition_operators, operator)) return false;

    const group_close = context.significant_before(last) orelse return false;
    if (group_close <= open) return false;
    if (!tokens[group_close].is_punctuation(.paren_close)) return false;

    const group_open = context.pairs.open_of(group_close) orelse return false;
    if (group_open <= open) return false;
    if (!opens_a_repetition(context, group_open)) return false;

    const inner_last = context.significant_before(group_close) orelse return false;
    if (inner_last <= group_open) return false;
    if (!tokens[inner_last].is_punctuation(.comma)) return false;

    const inner_first = stream.significant_next(
        tokens,
        .{ .from = group_open + 1, .until = group_close },
    ) orelse return false;

    if (inner_first == inner_last) return scan.word_in(&optional_repetition_operators, operator);
    return scan.word_in(&repeat_one_or_more_operators, operator);
}

fn arm_at(context: *const Context, options: struct { body_close: u32, open: u32 }) ?ParsedArm {
    const tokens = context.tokens;

    assert(options.open < options.body_close);
    assert(options.body_close < tokens.len);

    if (!tokens[options.open].opens_a_group_or_block()) return null;

    const close = context.pairs.partner_of(options.open) orelse return null;
    if (close >= options.body_close) return null;

    const arrow = stream.significant_next(
        tokens,
        .{ .from = close + 1, .until = options.body_close },
    ) orelse return null;

    if (!std.mem.eql(u8, context.text(tokens[arrow]), arm_arrow)) return null;

    const written_open = stream.significant_next(
        tokens,
        .{ .from = arrow + 1, .until = options.body_close },
    ) orelse return null;

    if (!tokens[written_open].opens_a_group_or_block()) return null;

    const written_close = context.pairs.partner_of(written_open) orelse return null;
    if (written_close >= options.body_close) return null;

    var next = written_close + 1;

    if (stream.significant_next(tokens, .{ .from = next, .until = options.body_close })) |after| {
        if (separates_arms(context, after)) next = after + 1;
    }

    const inner = stream.significant_next(tokens, .{ .from = options.open + 1, .until = close });
    if (inner == null) return .{ .arm = null, .next = next };

    return .{
        .arm = .{
            .allows_comma = allows_trailing_comma(context, options.open),
            .close = close,
            .open = options.open,
            .reading = arm_reading_of(context, options.open),
        },
        .next = next,
    };
}

fn arm_reading_of(context: *const Context, open: u32) ArmReading {
    assert(open < context.tokens.len);
    assert(context.tokens[open].opens_a_group_or_block());

    var patterns: Patterns = .{};
    const complete = spelled_groups(context, &.{ .open = open, .text = null }, &patterns);

    assert(patterns.count <= arm_count_max);

    if (!complete) return .spelled;
    if (patterns.count > 0) return .spelled;
    return if (patterns.holds_tokens) .tokens else .parsed;
}

fn arms_collect(context: *const Context, open: u32, arms: *[arm_count_max]Arm) ?u32 {
    assert(open < context.tokens.len);
    assert(definition_name(context, open) != null);

    const close = context.pairs.partner_of(open) orelse return null;
    var count: u32 = 0;
    var cursor = open + 1;
    var matcher_tokens: u32 = 0;

    for (0..close - open) |_| {
        const matcher = stream.significant_next(
            context.tokens,
            .{ .from = cursor, .until = close },
        ) orelse break;

        const parsed = arm_at(context, .{ .body_close = close, .open = matcher }) orelse
            return null;

        cursor = parsed.next;

        const arm = parsed.arm orelse continue;
        if (count == arm_count_max) return null;

        matcher_tokens += arm.close - arm.open;

        if (matcher_tokens > matcher_token_count_max) return null;

        arms[count] = arm;
        count += 1;
    }

    assert(count <= arm_count_max);

    return count;
}

fn definition_at(
    context: *const Context,
    options: struct { name: u32, open: u32 },
) Definition {
    assert(options.name < options.open);
    assert(options.open < context.tokens.len);

    var definition: Definition = .{
        .allows_comma = false,
        .name = context.text(context.tokens[options.name]),
        .open = options.open,
        .reading = .refused,
    };

    var arms: [arm_count_max]Arm = undefined;
    const count = arms_collect(context, options.open, &arms) orelse return definition;
    if (count == 0) return definition;

    definition.allows_comma = for (arms[0..count]) |arm| {
        if (arm.allows_comma) continue;
        if (!has_a_comma_companion(context, arms[0..count], arm)) break false;
    } else true;

    definition.reading = .parsed;

    for (arms[0..count]) |arm| {
        switch (arm.reading) {
            .parsed => {},
            .spelled => definition.reading = .spelled,
            .tokens => if (!definition.allows_comma) {
                if (definition.reading == .parsed) definition.reading = .refused;
            },
        }
    }

    return definition;
}

fn definition_name(context: *const Context, open: u32) ?u32 {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(tokens[open].opens_a_group_or_block());

    const name = context.significant_before(open) orelse return null;
    if (tokens[name].kind != .identifier) return null;

    var before = context.significant_before(name) orelse return null;

    if (std.mem.eql(u8, context.text(tokens[before]), metavariable_sigil)) {
        before = context.significant_before(before) orelse return null;
    }

    if (std.mem.eql(u8, context.text(tokens[before]), declaration_word)) {
        return if (tokens[open].kind == .block_start) name else null;
    }

    if (!tokens[before].is_punctuation(.bang)) return null;

    const word = context.significant_before(before) orelse return null;
    if (!std.mem.eql(u8, context.text(tokens[word]), definition_word)) return null;
    return name;
}

fn definition_takes(
    context: *const Context,
    definition: *const Definition,
    path: []const Group,
) bool {
    assert(path.len > 0);
    assert(definition.reading != .refused);

    var arms: [arm_count_max]Arm = undefined;
    const count = arms_collect(context, definition.open, &arms) orelse return false;
    var patterns: Patterns = .{};

    for (arms[0..count]) |arm| {
        if (!patterns.add(arm.open)) return false;
    }

    for (path) |group| {
        const text = context.text(context.tokens[group.open]);
        var below: Patterns = .{};

        for (patterns.slice()) |open| {
            if (!spelled_groups(context, &.{ .open = open, .text = text }, &below)) return false;
        }

        if (below.holds_tokens) {
            if (!definition.allows_comma) return false;
        }

        if (below.count == 0) return true;

        patterns = below;
    }

    for (patterns.slice()) |open| {
        if (allows_trailing_comma(context, open)) continue;
        if (!ends_in_any_tokens(context, open)) return false;
        if (!definition.allows_comma) return false;
    }

    return true;
}

fn ends_in_any_tokens(context: *const Context, open: u32) bool {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(tokens[open].opens_a_group_or_block());

    const close = context.pairs.partner_of(open) orelse return false;
    var cursor = context.significant_before(close) orelse return false;
    if (cursor <= open) return false;
    if (!repeats(context, cursor)) return false;

    for (any_tokens_reversed) |expected| {
        cursor = context.significant_before(cursor) orelse return false;

        assert(cursor < close);

        const text = expected orelse continue;
        if (!std.mem.eql(u8, context.text(tokens[cursor]), text)) return false;
    }

    return true;
}

fn extends_with_a_comma(
    context: *const Context,
    options: *const struct { base: Arm, extended: Arm },
) bool {
    const tokens = context.tokens;

    assert(options.base.open < options.base.close);
    assert(options.extended.open < options.extended.close);

    const comma = context.significant_before(options.extended.close) orelse return false;
    if (comma <= options.extended.open) return false;
    if (!tokens[comma].is_punctuation(.comma)) return false;

    var base_cursor = options.base.open + 1;
    var extended_cursor = options.extended.open + 1;

    for (0..options.base.close - options.base.open + 1) |_| {
        const base_next = stream.significant_next(
            tokens,
            .{ .from = base_cursor, .until = options.base.close },
        );

        const extended_next = stream.significant_next(
            tokens,
            .{ .from = extended_cursor, .until = comma },
        );

        const base_index = base_next orelse return extended_next == null;
        const extended_index = extended_next orelse return false;
        const base_text = context.text(tokens[base_index]);
        if (!std.mem.eql(u8, base_text, context.text(tokens[extended_index]))) return false;

        base_cursor = base_index + 1;
        extended_cursor = extended_index + 1;
    }

    return false;
}

fn follows_a_sigil(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.conventions.macros_invoke_with_bang);

    const before = context.significant_before(index) orelse return false;

    return std.mem.eql(u8, context.text(context.tokens[before]), metavariable_sigil);
}

fn follows_macro_parameters(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].opens_a_group_or_block());

    const close = context.significant_before(index) orelse return false;
    if (!context.tokens[close].is_punctuation(.paren_close)) return false;
    return lists_macro_parameters(context, context.pairs.open_of(close) orelse return false);
}

fn group_at(places: *MacroPlaces, context: *const Context, index: u32) Group {
    assert(index < context.tokens.len);
    assert(places.depth < places.groups.len);

    const held = places.inside();

    var group: Group = .{
        .invocation = if (places.depth == 0) 0 else places.groups[places.depth - 1].invocation,
        .open = index,
        .place = held,
    };

    switch (held) {
        .matcher, .unverified => return group,
        .definition => {
            group.place = if (precedes_an_arm(context, index)) .matcher else .tokens;

            return group;
        },
        .source, .spelled, .tokens => {},
    }

    if (definition_name(context, index) != null) {
        group.place = .definition;

        return group;
    }

    if (lists_macro_parameters(context, index)) {
        group.place = .matcher;

        return group;
    }

    const name = invoked_name(context, index) orelse {
        if (follows_macro_parameters(context, index)) group.place = .tokens;

        return group;
    };

    switch (places.reading_of(context, name)) {
        .parsed => group.place = if (held == .spelled) .spelled else .tokens,
        .refused => group.place = .unverified,
        .spelled => {
            group.invocation = places.depth;
            group.place = if (held == .spelled) .unverified else .spelled;
        },
    }

    return group;
}

fn has_a_comma_companion(context: *const Context, arms: []const Arm, target: Arm) bool {
    assert(target.open < target.close);
    assert(arms.len <= arm_count_max);

    for (arms) |candidate| {
        if (candidate.open == target.open) continue;
        if (extends_with_a_comma(context, &.{
            .base = target,
            .extended = candidate,
        })) return true;
    }

    return false;
}

fn invoked_name(context: *const Context, open: u32) ?u32 {
    const tokens = context.tokens;

    assert(open < tokens.len);
    assert(tokens[open].opens_a_group_or_block());

    const bang = context.significant_before(open) orelse return null;
    if (!tokens[bang].is_punctuation(.bang)) return null;

    const name = context.significant_before(bang) orelse return null;
    const exact = tokens[name].exact_kind(RustKind) orelse return null;

    return switch (exact) {
        .identifier, .try_keyword => name,
        else => null,
    };
}

fn lists_macro_parameters(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);

    if (!tokens[index].is_punctuation(.paren_open)) return false;

    const name = context.significant_before(index) orelse return false;
    if (tokens[name].kind != .identifier) return false;

    const word = context.significant_before(name) orelse return false;

    return std.mem.eql(u8, context.text(tokens[word]), declaration_word);
}

fn names_a_std_macro(context: *const Context, options: struct { name: u32, separator: u32 }) bool {
    const tokens = context.tokens;

    assert(options.separator < options.name);
    assert(context.is_path_separator(tokens[options.separator]));

    if (!scan.word_in(&std_comma_macros, context.text(tokens[options.name]))) return false;

    const root = context.significant_before(options.separator) orelse return false;
    if (tokens[root].kind != .identifier) return false;
    if (!scan.word_in(&std_macro_roots, context.text(tokens[root]))) return false;

    const leading = context.significant_before(root) orelse return true;
    if (!context.is_path_separator(tokens[leading])) return true;

    const before = context.significant_before(leading) orelse return true;

    return tokens[before].kind != .identifier;
}

fn precedes_an_arm(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);

    const close = context.pairs.partner_of(open) orelse return false;
    const after = context.significant_after(close) orelse return false;

    assert(after > close);

    return std.mem.eql(u8, context.text(context.tokens[after]), arm_arrow);
}

fn qualifies(context: *const Context, name: u32) ?u32 {
    assert(name < context.tokens.len);

    const separator = context.significant_before(name) orelse return null;

    assert(separator < name);

    if (!context.is_path_separator(context.tokens[separator])) return null;
    return separator;
}

fn reading_of(places: *MacroPlaces, context: *const Context, name: u32) Reading {
    assert(name < context.tokens.len);
    assert(context.conventions.macros_invoke_with_bang);

    const text = context.text(context.tokens[name]);

    if (qualifies(context, name)) |separator| {
        return if (names_a_std_macro(context, .{ .name = name, .separator = separator }))
            .parsed
        else
            .refused;
    }

    if (places.definitions.reading_of(context, text)) |reading| return reading;
    return if (scan.word_in(&std_comma_macros, text)) .parsed else .refused;
}

fn separates_arms(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    return token.is_punctuation(.semicolon) or token.is_punctuation(.comma);
}

fn spelled_groups(
    context: *const Context,
    pattern: *const struct { open: u32, text: ?[]const u8 },
    patterns: *Patterns,
) bool {
    const tokens = context.tokens;

    assert(pattern.open < tokens.len);
    assert(tokens[pattern.open].opens_a_group_or_block());

    const close = context.pairs.partner_of(pattern.open) orelse return false;
    var cursor = pattern.open + 1;

    for (0..close - pattern.open) |_| {
        const index = stream.significant_next(
            tokens,
            .{ .from = cursor, .until = close },
        ) orelse return true;

        cursor = index + 1;

        if (tokens[index].opens_a_group_or_block()) {
            cursor = (context.pairs.partner_of(index) orelse return false) + 1;

            if (pattern.text) |text| {
                if (!std.mem.eql(u8, context.text(tokens[index]), text)) continue;
            }

            if (!patterns.add(index)) return false;

            continue;
        }

        if (!std.mem.eql(u8, context.text(tokens[index]), metavariable_sigil)) continue;

        const named = stream.significant_next(
            tokens,
            .{ .from = cursor, .until = close },
        ) orelse return true;

        cursor = named + 1;

        if (tokens[named].is_punctuation(.paren_open)) continue;
        if (!takes_a_parsed_fragment(context, named)) patterns.holds_tokens = true;
    }

    return true;
}

fn takes_a_parsed_fragment(context: *const Context, name: u32) bool {
    assert(name < context.tokens.len);

    const colon = context.significant_after(name) orelse return true;
    if (!context.tokens[colon].is_punctuation(.colon)) return true;

    const fragment = context.significant_after(colon) orelse return false;

    assert(fragment > name);

    return scan.word_in(&parsed_fragments, context.text(context.tokens[fragment]));
}
