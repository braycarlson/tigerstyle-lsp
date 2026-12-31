const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const parameter_domains = @import("parameter_domains.zig");
const remote_domains = @import("remote_domains.zig");
const remote_operands = @import("remote_operands.zig");
const remote_types = @import("remote_types.zig");
const scan = scylla.scan;
const unreachable_domains = @import("unreachable_domains.zig");
const BoundProof = parameter_domains.BoundProof;
const Comparison = parameter_domains.Comparison;
const Comparisons = parameter_domains.Comparisons;
const Context = @import("../context.zig");
const DomainIndex = @import("../../linter.zig").DomainIndex;
const Held = remote_types.Held;
const IndexBoundQuery = parameter_domains.IndexBoundQuery;
const LengthNames = parameter_domains.LengthNames;
const NamePostings = @import("../../linter.zig").NamePostings;
const NullNames = parameter_domains.NullNames;
const Parts = parameter_domains.Parts;
const Positions = NamePostings.Positions;
const Reading = DomainIndex.Reading;
const Span = scylla.Span;
const StandingProofs = @import("../../linter.zig").StandingProofs;
const Token = scylla.Token;
const View = scylla.View;

pub const Place = struct {
    body: View,
    offset: u32,
};

const Proven = struct {
    key: u64,
    strength: u64,
};

pub const FieldReaders = struct {
    container: u32,
    field: []const u8,
    held: *const Held,
    positions: Positions,

    pub fn next(readers: *FieldReaders) ?u32 {
        const held = readers.held;

        assert(held.context.domain_index != null);
        assert(readers.field.len > 0);

        for (0..readers.positions.remaining()) |_| {
            const index = readers.positions.next() orelse return null;
            if (reading_at(held, index).passes(readers.container)) continue;

            const token = held.code_tokens[index];
            if (std.mem.eql(u8, held.text_of(token), readers.field)) return index;
        }

        return null;
    }
};

pub const StatementsNaming = struct {
    body: View,
    end: u32,
    held: *const Held,
    name: []const u8,
    positions: Positions,

    pub fn next(naming: *StatementsNaming) ?View {
        const held = naming.held;

        assert(naming.end <= held.source.len);
        assert(naming.name.len > 0);

        for (0..naming.positions.remaining()) |_| {
            const token = held.code_tokens[naming.positions.next() orelse return null];
            if (token.offset < naming.end) continue;
            if (!std.mem.eql(u8, held.text_of(token), naming.name)) continue;

            const statement = naming.body.child_covering(token.span()) orelse continue;
            const span = statement.span();

            naming.end = span.end();

            const tokens = remote_types.tokens_within(held, span);
            if (remote_domains.names_in(held, tokens, naming.name)) return statement;
        }

        return null;
    }
};

const Words = struct {
    position: u32,
    text: []const u8,

    fn next(words: *Words) ?[]const u8 {
        const text = words.text;

        assert(words.position <= text.len);

        for (words.position..text.len) |_| {
            if (is_word_byte(text[words.position])) break;

            words.position += 1;
        }

        const start = words.position;

        for (start..text.len) |_| {
            if (!is_word_byte(text[words.position])) break;

            words.position += 1;
        }

        return if (words.position == start) null else text[start..words.position];
    }

    fn is_word_byte(byte: u8) bool {
        return byte >= 0x80 or scan.is_identifier_part(byte);
    }
};

const Key = struct {
    hasher: std.hash.Fnv1a_64,

    const separator = [_]u8{0};

    fn of(kind: Kind) Key {
        var key: Key = .{ .hasher = .init() };

        key.hasher.update(&.{@backingInt(kind)});

        return key;
    }

    fn add_tokens(
        key: *Key,
        context: *const Context,
        tokens: []const Token,
        after: []const u8,
    ) void {
        assert(tokens.len <= context.tokens.len);
        assert(after.len <= separator.len);

        for (tokens) |token| {
            if (!Token.is_significant(token.kind)) continue;

            key.hasher.update(context.text(token));
            key.hasher.update(after);
        }
    }

    fn named(kind: Kind, name: []const u8, node: u32) u64 {
        assert(name.len > 0);
        assert(kind != .bound);
        assert(node < std.math.maxInt(u32));

        var key: Key = .of(kind);

        key.hasher.update(std.mem.asBytes(&node));
        key.hasher.update(name);

        return key.hasher.final();
    }
};

const Kind = enum(u8) {
    absent,
    bound,
    guarded,
    length,
    maximum,
    narrowed,
};

const Guard = struct {
    context: *const Context,
    parent: View,
    proofs: *StandingProofs,
    statement: View,

    fn push(guard: *const Guard, proven: *const Proven) void {
        assert(guard.statement.span().end() < guard.parent.span().end());

        if (proven.strength == 0) return;

        guard.proofs.push(&.{
            .key = proven.key,
            .parent = guard.parent.index(),
            .stands_from = guard.statement.span().end(),
            .stands_until = guard.parent.span().end(),
            .strength = proven.strength,
        });
    }

    fn push_absent(guard: *const Guard, condition: []const u8) void {
        assert(condition.len <= guard.context.source.len);

        var names: NullNames = .of(condition);

        for (0..condition.len + 1) |_| {
            const name = names.next() orelse break;

            if (name.len > 0) {
                guard.push(&.{ .key = Key.named(.absent, name, 0), .strength = 1 });
            }
        }
    }

    fn push_bounds(guard: *const Guard) void {
        const context = guard.context;

        const parens = parameter_domains.branch_condition_parens(context, guard.statement) orelse {
            return;
        };

        const condition = context.tokens[parens.open + 1 .. parens.close];
        var parts: Parts = .of(context, condition, &.{ .refused = "and", .word = "or" });

        for (0..condition.len + 1) |_| {
            const part = parts.next() orelse break;
            const comparison = parameter_domains.comparison_of(context, part) orelse continue;
            const forward = bound_in(context, &comparison, .{ .flipped = false });

            if (forward) |bound| guard.push(&bound);

            const reversed = bound_in(context, &comparison, .{ .flipped = true }) orelse continue;

            if (forward) |bound| {
                if (bound.key == reversed.key) continue;
            }

            guard.push(&reversed);
        }
    }

    fn push_lengths(guard: *const Guard, condition: []const u8) void {
        assert(condition.len <= guard.context.source.len);

        var names: LengthNames = .{ .condition = condition, .position = 0 };

        for (0..LengthNames.position_count) |_| {
            const name = names.next() orelse break;
            const proof = parameter_domains.slice_length_condition(
                guard.context,
                guard.statement,
                &.{ .condition = condition, .name = name },
            ) orelse continue;

            if (!proof.negated) continue;

            guard.push(&.{ .key = Key.named(.length, name, 0), .strength = proof.length });
        }
    }

    fn push_maximum(guard: *const Guard) void {
        assert(guard.statement.index() > guard.parent.index());

        const name = name_at_maximum(guard.context, guard.statement) orelse return;

        guard.proofs.push(&.{
            .key = Key.named(.maximum, name, guard.parent.index()),
            .parent = guard.parent.index(),
            .stands_from = guard.statement.span().offset + 1,
            .stands_until = guard.parent.span().end(),
            .strength = 1,
        });
    }
};

pub fn assertions_on(held: *const Held, name: []const u8, place: Place) Positions {
    assert(name.len > 0);
    assert(place.offset <= held.source.len);

    const first = held.front.node_from(place.body.span().offset);
    const limit = held.front.node_from(place.offset);

    return list_of(held.context, .asserted).of(name, .{
        .first = first,
        .limit = @max(first, limit),
    });
}

pub fn bound_proof(
    context: *const Context,
    query: *const IndexBoundQuery,
    place: Place,
) BoundProof {
    assert(query.index_name.len > 0);
    assert(query.slice_tokens.len > 0);
    assert(place.offset <= context.source.len);

    var key: Key = .of(.bound);

    key.hasher.update(query.index_name);
    key.hasher.update(&Key.separator);
    key.add_tokens(context, query.slice_tokens, &Key.separator);

    const strength = strongest_at(context, key.hasher.final(), place);

    for ([_]BoundProof{ .strict, .non_strict }) |proof| {
        if (strength == strength_of(proof)) return proof;
    }

    assert(strength == 0);

    return .none;
}

pub fn compared_before_exit(held: *const Held, name: []const u8, place: Place) bool {
    assert(name.len > 0);
    assert(place.body.index() < held.front.node_count());

    var guards = guards_on(held, name, place);

    for (0..guards.remaining()) |_| {
        const statement = held.front.view(guards.next() orelse break) orelse continue;
        const parent = statement.parent() orelse continue;
        if (parent.index() != place.body.index()) continue;

        const condition = condition_returning(held, statement) orelse continue;
        if (scan.find_word(&.{ .haystack = condition, .name = name })) return true;
    }

    return false;
}

pub fn exits_at_maximum(context: *const Context, name: []const u8, place: Place) bool {
    assert(name.len > 0);
    assert(place.offset <= context.source.len);

    return strongest_at(context, Key.named(.maximum, name, place.body.index()), place) > 0;
}

pub fn fields_computed(held: *const Held) bool {
    const name = remote_domains.field_call;
    var calls = readers_of(held, &.{ .container = 0, .field = name });

    for (0..held.code_tokens.len) |_| {
        const index = calls.next() orelse return false;
        if (remote_domains.reads_a_member(held, index)) return true;
    }

    return false;
}

pub fn guarded_before(held: *const Held, body: View, at: u32) bool {
    const tokens = held.code_tokens;

    assert(at < tokens.len);
    assert(body.span().end() <= held.source.len);

    const name = held.text_of(tokens[at]);
    const start = unreachable_domains.token_index_at(tokens, body.span().offset);

    assert(start <= at);

    const target = held.as_unreachable();
    var compared = list_of(held.context, .compared).of(name, .{ .first = start, .limit = at });

    for (0..compared.remaining()) |_| {
        const position = compared.next() orelse break;
        if (tokens[position].kind != .identifier) continue;
        if (!std.mem.eql(u8, held.text_of(tokens[position]), name)) continue;

        const guarded = unreachable_domains.compared_in_a_guard(
            &target,
            .{ .end = at, .position = position, .start = start },
        );

        if (guarded) return true;
    }

    return false;
}

pub fn length_min(context: *const Context, name: []const u8, place: Place) u64 {
    assert(name.len > 0);
    assert(place.offset <= context.source.len);

    return strongest_at(context, Key.named(.length, name, 0), place);
}

pub fn narrowing(
    context: *const Context,
    name: []const u8,
    options: struct { before: u32, block: u32 },
) Positions {
    assert(name.len > 0);
    assert(options.block < options.before);

    const key = Key.named(.narrowed, name, options.block);

    return list_of(context, .narrowed).of(std.mem.asBytes(&key), .{
        .first = options.block + 1,
        .limit = options.before,
    });
}

pub fn readers_of(
    held: *const Held,
    options: *const struct { container: u32, field: []const u8 },
) FieldReaders {
    assert(options.container < held.front.node_count());
    assert(options.field.len > 0);

    const limit: u32 = @intCast(held.code_tokens.len);

    return .{
        .container = options.container,
        .field = options.field,
        .held = held,
        .positions = list_of(held.context, .read).of(options.field, .{
            .first = 0,
            .limit = limit,
        }),
    };
}

pub fn reading_at(held: *const Held, index: u32) *Reading {
    const domains = held.context.domain_index.?;

    assert(index < held.code_tokens.len);
    assert(domains.lists.get(.read).is_settled());

    return &domains.readings[index];
}

pub fn rules_out_null(context: *const Context, name: []const u8, place: Place) bool {
    assert(name.len > 0);
    assert(place.offset <= context.source.len);

    return strongest_at(context, Key.named(.absent, name, 0), place) > 0;
}

pub fn statements_naming(held: *const Held, name: []const u8, body: View) StatementsNaming {
    assert(name.len > 0);
    assert(body.span().end() <= held.source.len);

    const span = body.span();

    return .{
        .body = body,
        .end = span.offset,
        .held = held,
        .name = name,
        .positions = list_of(held.context, .mentioned).of(name, .{
            .first = remote_domains.token_index_at(held.code_tokens, span.offset),
            .limit = remote_domains.token_index_at(held.code_tokens, span.end()),
        }),
    };
}

pub fn written_in(context: *const Context, name: []const u8, span: Span) Positions {
    assert(name.len > 0);
    assert(span.end() <= context.source.len);

    const range = context.range_of(span);

    return list_of(context, .written).of(name, .{ .first = range.start, .limit = range.end });
}

fn guards_on(held: *const Held, name: []const u8, place: Place) Positions {
    assert(name.len > 0);
    assert(place.offset <= held.source.len);

    const first = place.body.index() + 1;
    const limit = @max(first, held.front.node_from(place.offset));
    var words: Words = .{ .position = 0, .text = name };
    const word = words.next() orelse return .{ .every = .{ .first = first, .limit = limit } };
    const key = Key.named(.guarded, word, place.body.index());

    return list_of(held.context, .guarded).of(
        std.mem.asBytes(&key),
        .{ .first = first, .limit = limit },
    );
}

fn condition_returning(held: *const Held, statement: View) ?[]const u8 {
    assert(statement.span().end() <= held.source.len);

    if (statement.category() != .branch) return null;

    const branch = statement.as_statement() orelse return null;
    const header = branch.header() orelse return null;
    const condition = header.text(held.source);
    if (std.mem.findAny(u8, condition, "<>") == null) return null;

    const target = held.as_unreachable();

    const exits = unreachable_domains.exits_by_return(
        &target,
        &.{ .header = header, .statement = statement },
    );

    return if (exits) condition else null;
}

fn strongest_at(context: *const Context, key: u64, place: Place) u64 {
    assert(context.front.language == .zig);
    assert(place.body.span().end() <= context.source.len);

    const proofs = &context.domain_index.?.proofs;
    const within = place.body.span().offset;
    if (place.offset < within) return 0;

    if (!proofs.settled) {
        collect_proofs(context, proofs);
        proofs.settle();
    }

    return proofs.strongest(&.{ .key = key, .offset = place.offset, .within = within });
}

fn list_of(context: *const Context, role: DomainIndex.Role) *const NamePostings {
    assert(context.front.language == .zig);

    const list = context.domain_index.?.lists.getPtr(role);

    if (!list.is_settled()) {
        switch (role) {
            .asserted => collect_asserted(context, list),
            .compared => collect_compared(context, list),
            .guarded => collect_guarded(context, list),
            .mentioned => collect_mentioned(context, list),
            .narrowed => collect_narrowed(context, list),
            .read => collect_read(context, list),
            .written => collect_written(context, list),
        }

        list.settle();
    }

    assert(list.is_settled());

    return list;
}

fn collect_asserted(context: *const Context, list: *NamePostings) void {
    assert(!list.is_settled());

    const held: Held = .local_of(context);
    const target = held.as_unreachable();

    for (context.front.nodes_of(.call)) |position| {
        const node = context.view(position);
        const call = node.as_call() orelse continue;
        const callee = remote_operands.callee_text(&held, call) orelse continue;
        if (!unreachable_domains.is_assert_callee(&target, call, callee)) continue;

        const tokens = remote_types.tokens_within(&held, node.span());

        for (tokens, 0..) |token, index| {
            if (token.kind != .identifier) continue;

            const dotted = index > 0 and tokens[index - 1].is_punctuation(.dot);

            if (!dotted) list.push(held.text_of(token), position);
        }
    }
}

fn collect_compared(context: *const Context, list: *NamePostings) void {
    assert(!list.is_settled());

    const held: unreachable_domains.Held = .local_of(context);
    const end: u32 = @intCast(context.code_tokens.len);

    for (0..end) |index| {
        const position: u32 = @intCast(index);
        if (context.code_tokens[position].kind != .identifier) continue;

        const guarded = unreachable_domains.compared_in_a_guard(
            &held,
            .{ .end = end, .position = position, .start = 0 },
        );

        if (guarded) list.push(context.code_text(position), position);
    }
}

fn collect_guarded(context: *const Context, list: *NamePostings) void {
    assert(!list.is_settled());

    const held: Held = .local_of(context);

    for (context.front.nodes_of(.branch)) |position| {
        const statement = context.view(position);
        const parent = statement.parent() orelse continue;
        const condition = condition_returning(&held, statement) orelse continue;
        var words: Words = .{ .position = 0, .text = condition };

        for (0..condition.len) |_| {
            const word = words.next() orelse break;
            const key = Key.named(.guarded, word, parent.index());

            list.push(std.mem.asBytes(&key), position);
        }
    }
}

fn collect_mentioned(context: *const Context, list: *NamePostings) void {
    assert(!list.is_settled());

    for (context.code_tokens, 0..) |token, position| {
        if (token.kind == .identifier) list.push(context.text(token), @intCast(position));
    }
}

fn collect_narrowed(context: *const Context, list: *NamePostings) void {
    assert(!list.is_settled());

    for (context.front.nodes_of(.branch)) |position| {
        const statement = context.view(position).zig;
        const parent = statement.parent() orelse continue;
        if (parent.kind() != .block) continue;

        const condition = parameter_domains.condition_ruled_out(statement) orelse continue;
        var comparisons: Comparisons = .of(condition, false);

        for (0..Comparisons.step_max) |_| {
            const node = (comparisons.next() orelse break).node;
            var sides = node.children();

            for (0..2) |_| {
                const side = parameter_domains.unwrap_grouped(sides.next() orelse break);
                if (side.kind() != .identifier_node) continue;

                const name = side.text(context.source);
                if (!parameter_domains.compares_with_a_literal(context, node, name)) continue;

                const key = Key.named(.narrowed, name, parent.index());

                list.push(std.mem.asBytes(&key), position);
            }
        }
    }
}

fn collect_proofs(context: *const Context, proofs: *StandingProofs) void {
    assert(!proofs.settled);
    assert(proofs.count == 0);

    for (context.front.nodes_of(.branch)) |position| {
        const statement = context.view(position);
        if (statement.zig.holds(.else_keyword)) continue;

        const guard: Guard = .{
            .context = context,
            .parent = statement.parent() orelse continue,
            .proofs = proofs,
            .statement = statement,
        };

        if (guard.parent.span().end() <= statement.span().end()) continue;

        const condition = parameter_domains.branch_condition(context, statement) orelse continue;

        if (std.mem.find(u8, condition, "maxInt") != null) guard.push_maximum();

        const measured = std.mem.find(u8, condition, "len") != null or
            std.mem.find(u8, condition, "u8, ") != null;

        const nullable = std.mem.find(u8, condition, "null") != null;
        const useful = measured or nullable;
        if (!useful) continue;

        const exits = parameter_domains.is_guard(context, statement) or
            parameter_domains.branch_leaves(context, statement);

        if (exits) {
            guard.push_absent(condition);
            guard.push_lengths(condition);
            guard.push_bounds();
        } else {
            const parsed = statement.zig.as_statement() orelse continue;
            const body = parsed.body() orelse continue;

            if (parameter_domains.branch_always_exits(body)) guard.push_bounds();
        }
    }
}

fn collect_read(context: *const Context, list: *NamePostings) void {
    assert(!list.is_settled());

    const held: Held = .local_of(context);

    @memset(context.domain_index.?.readings[0..context.code_tokens.len], .unknown);

    for (context.code_tokens, 0..) |token, index| {
        const position: u32 = @intCast(index);

        if (remote_domains.reads_a_member(&held, position)) {
            list.push(context.text(token), position);
        }
    }
}

fn collect_written(context: *const Context, list: *NamePostings) void {
    assert(!list.is_settled());

    for (context.tokens, 0..) |token, index| {
        const position: u32 = @intCast(index);

        if (parameter_domains.writes_a_name(context, position)) {
            list.push(context.text(token), position);
        }
    }
}

fn bound_in(
    context: *const Context,
    comparison: *const Comparison,
    options: struct { flipped: bool },
) ?Proven {
    assert(comparison.left.len <= context.tokens.len);
    assert(comparison.right.len <= context.tokens.len);

    const index = if (options.flipped) comparison.right else comparison.left;
    const length = if (options.flipped) comparison.left else comparison.right;
    const measured = parameter_domains.measured_by(context, length) orelse return null;
    const pair = comparison.proves(.{ .flipped = options.flipped });
    var key: Key = .of(.bound);

    key.add_tokens(context, index, "");
    key.hasher.update(&Key.separator);
    key.add_tokens(context, measured, &Key.separator);

    return .{ .key = key.hasher.final(), .strength = strength_of(pair.when_false) };
}

fn name_at_maximum(context: *const Context, statement: View) ?[]const u8 {
    assert(statement.span().end() <= context.source.len);
    assert(statement.category() == .branch);

    const branch = statement.as_statement() orelse return null;
    const header = branch.header() orelse return null;
    const written = scan.trim_ascii(header.text(context.source));

    const condition = if (std.mem.cutPrefix(u8, written, "(")) |rest| blk: {
        const balanced = std.mem.count(u8, written, "(") == std.mem.count(u8, written, ")");
        const inner = if (balanced) std.mem.cutSuffix(u8, rest, ")") orelse rest else rest;

        break :blk scan.trim_ascii(inner);
    } else written;

    const name = unreachable_domains.name_at_max_int(condition) orelse return null;
    if (name.len == 0) return null;

    const held: unreachable_domains.Held = .local_of(context);

    const exits = unreachable_domains.exits_by_return(
        &held,
        &.{ .header = header, .statement = statement },
    );

    return if (exits) name else null;
}

fn strength_of(proof: BoundProof) u64 {
    return switch (proof) {
        .none => 0,
        .non_strict => 1,
        .strict => 2,
    };
}
