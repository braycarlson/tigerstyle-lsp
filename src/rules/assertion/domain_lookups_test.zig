const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_parameters = @import("assert_parameters.zig");
const domain_lookups = @import("domain_lookups.zig");
const parameter_domains = @import("parameter_domains.zig");
const remote_domains = @import("remote_domains.zig");
const remote_operands = @import("remote_operands.zig");
const remote_types = @import("remote_types.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const unreachable_domains = @import("unreachable_domains.zig");
const Comparisons = parameter_domains.Comparisons;
const Context = @import("../context.zig");
const DomainIndex = @import("../../linter.zig").DomainIndex;
const Fixture = testing.Fixture;
const Held = remote_types.Held;
const Positions = @import("../../linter.zig").NamePostings.Positions;
const Token = scylla.Token;
const View = scylla.View;

const Block = struct {
    end: u32,
    parent: u32,
    start: u32,
};

const Condition = struct {
    facts: []const Fact,
    text: []const u8,
};

const Exit = struct {
    returns: bool,
    stands: enum { always, for_bounds, never },
    text: []const u8,
};

const Fact = struct {
    name: []const u8,
    question: Question,
    strength: u64,
};

const Guard = struct {
    block: u32,
    condition: *const Condition,
    end: u32,
    exit: *const Exit,
    start: u32,

    fn strength(guard: *const Guard, wanted: *const Wanted) u64 {
        assert(guard.start < guard.end);
        assert(wanted.name.len > 0);

        const stands = switch (guard.exit.stands) {
            .always => true,
            .for_bounds => wanted.question == .bound,
            .never => false,
        };

        if (!stands) return 0;

        var strongest: u64 = 0;

        for (guard.condition.facts) |fact| {
            if (fact.question != wanted.question) continue;
            if (std.mem.eql(u8, fact.name, wanted.name)) strongest = @max(strongest, fact.strength);
        }

        return strongest;
    }
};

const Place = struct {
    block: u32,
    offset: u32,
};

const Program = struct {
    block_count: u32,
    blocks: [block_count_max]Block,
    current: u32,
    guard_count: u32,
    guards: [statement_count]Guard,
    place_count: u32,
    places: [place_count_max]Place,
    random: std.Random.DefaultPrng,
    writer: std.Io.Writer,

    const block_count_max = 32;
    const place_count_max = statement_count + block_count_max;
    const statement_count = 48;

    fn fill(program: *Program, buffer: []u8, seed: u64) !void {
        assert(buffer.len >= source_bytes_max);
        assert(seed > 0);

        program.block_count = 0;
        program.current = 0;
        program.guard_count = 0;
        program.place_count = 0;
        program.random = .init(seed);
        program.writer = .fixed(buffer);

        try program.writer.writeAll(head);
        try program.open("");

        for (0..statement_count) |_| {
            program.mark();

            switch (program.random.random().uintLessThan(u32, 12)) {
                0 => if (program.block_count < block_count_max) {
                    const openers = [_][]const u8{ "", "if (flag) ", "while (flag) " };

                    try program.open(openers[program.pick(openers.len)]);
                },
                1 => if (program.current > 0) try program.close(),
                2, 3, 4, 5, 6 => try program.write_guard(),
                else => try program.writer.writeAll(statements[program.pick(statements.len)]),
            }
        }

        for (0..block_count_max) |_| {
            program.mark();

            const is_outermost = program.current == 0;

            try program.close();

            if (is_outermost) break;
        }

        assert(program.current == 0);
    }

    fn close(program: *Program) !void {
        assert(program.block_count > 0);
        assert(program.current < program.block_count);

        try program.writer.writeAll("}\n");

        const block = &program.blocks[program.current];

        block.end = @intCast(program.writer.end - 1);
        program.current = block.parent;
    }

    fn mark(program: *Program) void {
        assert(program.block_count > 0);
        assert(program.place_count < place_count_max);

        program.places[program.place_count] = .{
            .block = program.current,
            .offset = @intCast(program.writer.end),
        };

        program.place_count += 1;
    }

    fn open(program: *Program, opener: []const u8) !void {
        assert(program.block_count < block_count_max);
        assert(opener.len <= std.math.maxInt(u32));

        try program.writer.writeAll(opener);

        const start: u32 = @intCast(program.writer.end);

        try program.writer.writeAll("{\n");

        program.blocks[program.block_count] = .{
            .end = std.math.maxInt(u32),
            .parent = program.current,
            .start = start,
        };

        program.current = program.block_count;
        program.block_count += 1;
    }

    fn pick(program: *Program, count: u32) u32 {
        assert(count > 0);

        const picked = program.random.random().uintLessThan(u32, count);

        assert(picked < count);

        return picked;
    }

    fn write_guard(program: *Program) !void {
        assert(program.guard_count < statement_count);
        assert(program.current < program.block_count);

        const start: u32 = @intCast(program.writer.end);
        const condition = &conditions[program.pick(conditions.len)];
        const exit = &exits[program.pick(exits.len)];

        try program.writer.print("if ({s}) {s}\n", .{ condition.text, exit.text });

        program.guards[program.guard_count] = .{
            .block = program.current,
            .condition = condition,
            .end = @intCast(program.writer.end - 1),
            .exit = exit,
            .start = start,
        };

        program.guard_count += 1;
    }

    fn strongest(program: *const Program, wanted: *const Wanted, place: Place) u64 {
        assert(place.block < program.block_count);
        assert(place.offset < program.writer.end);

        var strength: u64 = 0;

        for (program.guards[0..program.guard_count]) |*guard| {
            if (guard.start <= program.blocks[place.block].start) continue;
            if (guard.end > place.offset) continue;
            if (place.offset >= program.blocks[guard.block].end) continue;

            strength = @max(strength, guard.strength(wanted));
        }

        return strength;
    }

    fn returns_at_maximum(program: *const Program, place: Place) bool {
        assert(place.block < program.block_count);
        assert(place.offset < program.writer.end);

        return for (program.guards[0..program.guard_count]) |*guard| {
            if (guard.block != place.block) continue;
            if (guard.start >= place.offset) continue;
            if (!guard.exit.returns) continue;
            if (std.mem.eql(u8, guard.condition.text, at_maximum)) break true;
        } else false;
    }
};

const Question = enum { absent, bound, length };

const Wanted = struct {
    name: []const u8,
    question: Question,
};

const at_maximum = "index == std.math.maxInt(usize)";

const conditions = [_]Condition{
    .{ .facts = &.{absent_first}, .text = "first == null" },
    .{ .facts = &.{absent_second}, .text = "(null == second)" },
    .{ .facts = &.{ absent_first, absent_second }, .text = "(first) == null or second == null" },
    .{ .facts = &.{}, .text = "first == null and second == null" },
    .{ .facts = &.{}, .text = "first != null" },
    .{ .facts = &.{bounded(2)}, .text = "index >= items.len" },
    .{ .facts = &.{bounded(2)}, .text = "(items.len <= index)" },
    .{ .facts = &.{bounded(2)}, .text = "!(index < items.len)" },
    .{ .facts = &.{bounded(1)}, .text = "index > items.len" },
    .{ .facts = &.{bounded(1)}, .text = "items.len != index" },
    .{ .facts = &.{}, .text = "index == items.len" },
    .{ .facts = &.{}, .text = "index < items.len" },
    .{ .facts = &.{ bounded(2), absent_first }, .text = "index >= items.len or first == null" },
    .{ .facts = &.{}, .text = "index >= items.len and first == null" },
    .{ .facts = &.{measured(4)}, .text = "items.len < 4" },
    .{ .facts = &.{measured(5)}, .text = "items.len <= 4" },
    .{ .facts = &.{measured(9)}, .text = "9 > items.len" },
    .{ .facts = &.{measured(1)}, .text = "items.len == 0" },
    .{ .facts = &.{}, .text = "items.len != 0" },
    .{ .facts = &.{}, .text = "items.len > 4" },
    .{ .facts = &.{measured(3)}, .text = "!std.mem.startsWith(u8, items, \"abc\")" },
    .{ .facts = &.{}, .text = "std.mem.startsWith(u8, items, \"abc\")" },
    .{ .facts = &.{}, .text = "index < 4" },
    .{ .facts = &.{}, .text = "9 < index or index == 5" },
    .{ .facts = &.{}, .text = "!(index != 3) or index > 40" },
    .{ .facts = &.{}, .text = "4 < @\"-\"" },
    .{ .facts = &.{}, .text = "@\"held size\" > 4" },
    .{ .facts = &.{}, .text = "held.first > 4 or std.mem.eql(u8, items, \"total second\")" },
    .{ .facts = &.{}, .text = at_maximum },
};

const exits = [_]Exit{
    .{ .returns = true, .stands = .always, .text = "return;" },
    .{ .returns = true, .stands = .always, .text = "{\nreturn;\n}" },
    .{ .returns = false, .stands = .always, .text = "continue;" },
    .{ .returns = false, .stands = .for_bounds, .text = "{\nother();\nreturn;\n}" },
    .{ .returns = false, .stands = .never, .text = "other();" },
    .{ .returns = false, .stands = .never, .text = "return else other();" },
};

const absent_first: Fact = .{ .name = "first", .question = .absent, .strength = 1 };
const absent_second: Fact = .{ .name = "second", .question = .absent, .strength = 1 };
const head = "fn work(first: ?u32, second: ?u32, items: []const u8, index: usize) void ";

const names = [_][]const u8{
    "@\"-\"",
    "@\"held size\"",
    "first",
    "held",
    "index",
    "items",
    "len",
    "second",
    "size",
    "total",
};

const source_bytes_max = 1 << 13;

const statements = [_][]const u8{
    "other();\n",
    "assert(index < 4);\n",
    "assert(held.first > total);\n",
    "std.debug." ++ "assert(items.len > index);\n",
    "index += 1;\n",
    "var total = first;\n",
    "const second = held.size;\n",
    "held.size = index;\n",
    "held.size(total);\n",
    "other(.{ .size = total, .first = held.first });\n",
    "for (items, 0..) |*first, total| other(first, total);\n",
};

fn bounded(strength: u64) Fact {
    assert(strength > 0);
    assert(strength <= 2);

    return .{ .name = "index", .question = .bound, .strength = strength };
}

fn measured(length: u64) Fact {
    assert(length > 0);
    assert(length < source_bytes_max);

    return .{ .name = "items", .question = .length, .strength = length };
}

fn token_named(context: *const Context, name: []const u8) []const Token {
    assert(name.len > 0);
    assert(context.tokens.len > 0);

    return for (context.tokens, 0..) |token, index| {
        if (std.mem.eql(u8, context.text(token), name)) break context.tokens[index .. index + 1];
    } else unreachable;
}

fn strength_at(context: *const Context, wanted: *const Wanted, place: domain_lookups.Place) u64 {
    assert(wanted.name.len > 0);
    assert(place.offset <= context.source.len);

    switch (wanted.question) {
        .absent => return @intFromBool(domain_lookups.rules_out_null(context, wanted.name, place)),
        .bound => {
            const query: parameter_domains.IndexBoundQuery = .{
                .expression_offset = place.offset,
                .index_name = wanted.name,
                .slice_tokens = token_named(context, "items"),
                .strict = true,
            };

            return switch (domain_lookups.bound_proof(context, &query, place)) {
                .none => 0,
                .non_strict => 1,
                .strict => 2,
            };
        },
        .length => return domain_lookups.length_min(context, wanted.name, place),
    }
}

fn count_proven(
    context: *const Context,
    program: *const Program,
    place: Place,
    body: View,
) !u32 {
    assert(place.block < program.block_count);
    assert(body.span().end() <= context.source.len);

    const questions = [_]Wanted{
        .{ .name = "first", .question = .absent },
        .{ .name = "second", .question = .absent },
        .{ .name = "total", .question = .absent },
        .{ .name = "index", .question = .bound },
        .{ .name = "total", .question = .bound },
        .{ .name = "items", .question = .length },
    };

    var proven_count: u32 = 0;

    for (questions) |wanted| {
        const strength = strength_at(
            context,
            &wanted,
            .{ .body = body, .offset = place.offset },
        );

        try std.testing.expectEqual(program.strongest(&wanted, place), strength);

        if (strength > 0) proven_count += 1;
    }

    assert(proven_count <= questions.len);

    return proven_count;
}

test "the proofs that stand at a place are the ones that the guards around it give" {
    var buffer: [source_bytes_max]u8 = undefined;
    var program: Program = undefined;
    var proven_count: u32 = 0;
    var returned_count: u32 = 0;

    for (0..40) |round| {
        try program.fill(&buffer, 1892 + round);

        var fixture: Fixture = undefined;
        try fixture.init(.zig, program.writer.buffered());
        defer fixture.deinit();

        const context = &fixture.context;

        for (program.places[0..program.place_count]) |marked| {
            var place = marked;
            var body = context.front.enclosing(.block, place.offset).?;

            if (body.span().offset == place.offset) body = body.ancestor_of(.block).?;

            for (0..Program.block_count_max) |_| {
                const asked: domain_lookups.Place = .{ .body = body, .offset = place.offset };
                const returns = domain_lookups.exits_at_maximum(context, "index", asked);

                try std.testing.expectEqual(program.blocks[place.block].start, body.span().offset);
                try std.testing.expectEqual(program.returns_at_maximum(place), returns);

                if (returns) returned_count += 1;

                proven_count += try count_proven(context, &program, place, body);

                if (place.block == 0) break;

                place.block = program.blocks[place.block].parent;
                body = body.ancestor_of(.block).?;
            }
        }
    }

    try std.testing.expect(proven_count > 4_000);
    try std.testing.expect(returned_count > 100);
}

fn expect_listed(expected: *const Rows, positions: Positions) !u32 {
    assert(expected.count <= expected.rows.len);
    assert(positions.remaining() < source_bytes_max);

    var found = positions;
    var previous: ?u32 = null;
    var remaining = expected.slice();
    var strange_count: u32 = 0;

    for (0..positions.remaining()) |_| {
        const position = found.next().?;
        if (position == previous) continue;

        const is_expected = remaining.len > 0 and remaining[0] == position;

        if (is_expected) {
            remaining = remaining[1..];
        } else {
            strange_count += 1;
        }

        previous = position;
    }

    try std.testing.expectEqual(0, remaining.len);

    assert(strange_count <= positions.remaining());

    return strange_count;
}

const Rows = struct {
    count: u32,
    rows: [1024]u32,

    const empty: Rows = .{ .count = 0, .rows = undefined };

    fn add(rows: *Rows, row: u32) void {
        assert(row < source_bytes_max);
        assert(rows.count < rows.rows.len);

        rows.rows[rows.count] = row;
        rows.count += 1;
    }

    fn slice(rows: *const Rows) []const u32 {
        assert(rows.count <= rows.rows.len);

        return rows.rows[0..rows.count];
    }
};

fn assertions_by_scan(held: *const Held, name: []const u8, place: domain_lookups.Place) Rows {
    assert(name.len > 0);
    assert(place.offset <= held.source.len);

    const target = held.as_unreachable();
    var rows: Rows = .empty;

    for (held.front.nodes_of(.call)) |position| {
        const node = held.front.view(position).?;
        const span = node.span();
        if (span.offset < place.body.span().offset) continue;
        if (span.offset >= place.offset) continue;

        const call = node.as_call() orelse continue;
        const callee = remote_operands.callee_text(held, call) orelse continue;
        if (!unreachable_domains.is_assert_callee(&target, call, callee)) continue;

        const tokens = remote_types.tokens_within(held, span);

        for (tokens, 0..) |token, index| {
            if (token.kind != .identifier) continue;
            if (!std.mem.eql(u8, held.text_of(token), name)) continue;
            if (index > 0) {
                if (std.mem.eql(u8, held.text_of(tokens[index - 1]), ".")) continue;
            }

            rows.add(position);

            break;
        }
    }

    return rows;
}

fn compared_by_scan(held: *const Held, name: []const u8, place: domain_lookups.Place) bool {
    assert(name.len > 0);
    assert(place.offset <= held.source.len);

    const target = held.as_unreachable();
    var children = place.body.children();

    return for (0..children.remaining) |_| {
        const statement = children.next() orelse break false;
        if (statement.span().offset >= place.offset) break false;
        if (statement.category() != .branch) continue;

        const branch = statement.as_statement() orelse continue;
        const header = branch.header() orelse continue;
        const condition = header.text(held.source);
        if (!scan.find_word(&.{ .haystack = condition, .name = name })) continue;
        if (std.mem.findAny(u8, condition, "<>") == null) continue;

        const returns = unreachable_domains.exits_by_return(
            &target,
            &.{ .header = header, .statement = statement },
        );

        if (returns) break true;
    } else false;
}

fn guarded_by_scan(held: *const Held, body: View, at: u32) bool {
    const tokens = held.code_tokens;

    assert(at < tokens.len);
    assert(body.span().end() <= held.source.len);

    const start = unreachable_domains.token_index_at(tokens, body.span().offset);
    const target = held.as_unreachable();

    return for (tokens[start..at], start..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, held.text_of(token), held.text_of(tokens[at]))) continue;

        const guarded = unreachable_domains.compared_in_a_guard(
            &target,
            .{ .end = at, .position = @intCast(index), .start = start },
        );

        if (guarded) break true;
    } else false;
}

fn naming_by_scan(held: *const Held, name: []const u8, body: View) Rows {
    assert(name.len > 0);
    assert(body.span().end() <= held.source.len);

    var children = body.children();
    var rows: Rows = .empty;

    for (0..children.remaining) |_| {
        const statement = children.next() orelse break;
        const tokens = remote_types.tokens_within(held, statement.span());

        if (remote_domains.names_in(held, tokens, name)) rows.add(statement.index());
    }

    return rows;
}

fn narrowing_by_scan(context: *const Context, name: []const u8, block: View, before: u32) Rows {
    assert(name.len > 0);
    assert(block.index() < before);

    var children = block.children();
    var rows: Rows = .empty;

    for (0..children.remaining) |_| {
        const statement = children.next() orelse break;
        if (statement.index() >= before) break;

        const condition = parameter_domains.condition_ruled_out(statement.zig) orelse continue;
        var comparisons: Comparisons = .of(condition, false);

        for (0..Comparisons.step_max) |_| {
            const node = (comparisons.next() orelse break).node;
            if (!parameter_domains.compares_with_a_literal(context, node, name)) continue;

            rows.add(statement.index());

            break;
        }
    }

    return rows;
}

fn readers_by_scan(held: *const Held, name: []const u8) Rows {
    assert(name.len > 0);
    assert(held.code_tokens.len > 0);

    const tokens = held.code_tokens;
    var rows: Rows = .empty;

    for (tokens, 0..) |token, index| {
        if (index == 0) continue;
        if (!std.mem.eql(u8, held.text_of(token), name)) continue;
        if (!std.mem.eql(u8, held.text_of(tokens[index - 1]), ".")) continue;

        const called = index + 1 < tokens.len and
            std.mem.eql(u8, held.text_of(tokens[index + 1]), "(");

        if (!called) rows.add(@intCast(index));
    }

    return rows;
}

fn written_by_scan(context: *const Context, name: []const u8, body: View) Rows {
    assert(name.len > 0);
    assert(body.span().end() <= context.source.len);

    var rows: Rows = .empty;

    for (context.tokens, 0..) |token, index| {
        if (!body.span().contains(token.offset)) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (parameter_domains.writes_a_name(context, @intCast(index))) rows.add(@intCast(index));
    }

    return rows;
}

const Counts = struct {
    compared: u32,
    found: u32,
    guarded: u32,
    strange: u32,

    fn add(counts: *Counts, expected: *const Rows, positions: Positions) !void {
        assert(expected.count <= expected.rows.len);
        assert(positions.remaining() < source_bytes_max);

        counts.found += expected.count;
        counts.strange += try expect_listed(expected, positions);
    }
};

fn expect_in_block(
    context: *const Context,
    name: []const u8,
    block: View,
    counts: *Counts,
) !void {
    assert(name.len > 0);
    assert(block.category() == .block);

    const held: Held = .local_of(context);
    const named = naming_by_scan(&held, name, block);
    const written = written_by_scan(context, name, block);
    var children = block.children();
    var naming = domain_lookups.statements_naming(&held, name, block);

    for (named.slice()) |index| {
        const statement = naming.next().?;

        try std.testing.expectEqual(index, statement.index());
    }

    const surplus = naming.next();

    try std.testing.expectEqual(null, surplus);
    try counts.add(&written, domain_lookups.written_in(context, name, block.span()));

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        const narrowing = narrowing_by_scan(context, name, block, child.index());
        const place: domain_lookups.Place = .{ .body = block, .offset = child.span().offset };
        const assertions = assertions_by_scan(&held, name, place);
        const compared = domain_lookups.compared_before_exit(&held, name, place);

        try std.testing.expectEqual(compared_by_scan(&held, name, place), compared);

        counts.compared += @intFromBool(compared);

        try counts.add(&assertions, domain_lookups.assertions_on(&held, name, place));

        const narrowed = domain_lookups.narrowing(
            context,
            name,
            .{ .before = child.index(), .block = block.index() },
        );

        try counts.add(&narrowing, narrowed);
    }
}

fn expect_readers(context: *const Context, name: []const u8) !void {
    assert(name.len > 0);
    assert(context.code_tokens.len > 0);

    const held: Held = .local_of(context);
    const expected = readers_by_scan(&held, name);
    var readers = domain_lookups.readers_of(&held, &.{ .container = 0, .field = name });
    var remaining = expected.slice();

    for (context.code_tokens) |_| {
        const index = readers.next() orelse break;
        if (!remote_domains.reads_a_member(&held, index)) continue;

        try std.testing.expect(remaining.len > 0);
        try std.testing.expectEqual(remaining[0], index);

        remaining = remaining[1..];
    }

    try std.testing.expectEqual(0, remaining.len);
}

fn guarded_count_of(context: *const Context) !u32 {
    assert(context.code_tokens.len > 0);

    const held: Held = .local_of(context);
    const body = context.view(context.front.nodes_of(.block)[0]);
    var guarded_count: u32 = 0;

    for (held.code_tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!body.span().contains(token.offset)) continue;

        const at: u32 = @intCast(index);
        const guarded = domain_lookups.guarded_before(&held, body, at);

        try std.testing.expectEqual(guarded_by_scan(&held, body, at), guarded);

        if (guarded) guarded_count += 1;
    }

    assert(guarded_count <= held.code_tokens.len);

    return guarded_count;
}

fn count_listed(row_count_max: u32) !Counts {
    var capacity = testing.limits.front;

    assert(row_count_max > 0);
    assert(row_count_max <= capacity.node_count_max);

    capacity.node_count_max = row_count_max;

    const gpa = std.testing.allocator;
    var buffer: [source_bytes_max]u8 = undefined;
    var counts: Counts = .{ .compared = 0, .found = 0, .guarded = 0, .strange = 0 };
    var program: Program = undefined;
    var index: DomainIndex = try .init(gpa, &capacity);
    defer index.deinit(gpa);

    for (0..20) |round| {
        try program.fill(&buffer, 7 + round);

        var fixture: Fixture = undefined;
        try fixture.init(.zig, program.writer.buffered());
        defer fixture.deinit();

        index.reset();
        fixture.context.domain_index = &index;

        const context = &fixture.context;

        for (names) |name| {
            try expect_readers(context, name);

            for (context.front.nodes_of(.block)) |position| {
                try expect_in_block(context, name, context.view(position), &counts);
            }
        }

        counts.guarded += try guarded_count_of(context);
    }

    return counts;
}

test "the writes, guards, assertions, and readers of a name are the ones that a scan finds" {
    const ample = try count_listed(testing.limits.front.node_count_max);
    const full = try count_listed(4);

    try std.testing.expect(ample.compared > 200);
    try std.testing.expect(ample.found > 2_000);
    try std.testing.expect(ample.guarded > 800);
    try std.testing.expect(ample.strange < ample.found / 2);
    try std.testing.expect(full.strange > ample.found);
    try std.testing.expectEqual(ample.compared, full.compared);
    try std.testing.expectEqual(ample.found, full.found);
    try std.testing.expectEqual(ample.guarded, full.guarded);
}

test "a file has fewer proofs than nodes" {
    const guards = [_][]const u8{
        "if (items.len <= 3) return;\n",
        "if (items.len == 0) return;\n",
        "if (items.len != more.len) return;\n",
        "if (null == maybe) return;\n",
        "if (null == maybe or index >= items.len) return;\n",
        "if (items.len <= 3 or items.len != more.len or maybe == null) return;\n",
        "if (index == std.math.maxInt(u32)) return;\n",
        "if (!std.mem.startsWith(u8, items, \"abc\")) return;\n",
    };
    const count = 40;

    for (guards) |guard| {
        var buffer: [source_bytes_max]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);

        try writer.writeAll("fn work(items: []u8, more: []u8, maybe: ?u8, index: u32) void {\n");

        for (0..count) |_| try writer.writeAll(guard);

        try writer.writeAll("}\n");

        var fixture: Fixture = undefined;
        try fixture.init(.zig, writer.buffered());
        defer fixture.deinit();

        const context = &fixture.context;
        const body = context.view(context.front.nodes_of(.block)[0]);
        const place: domain_lookups.Place = .{ .body = body, .offset = body.span().end() - 1 };
        const is_ruled_out = domain_lookups.rules_out_null(context, "maybe", place);
        const proof_count = context.domain_index.?.proofs.count;

        try std.testing.expectEqual(std.mem.find(u8, guard, "null") != null, is_ruled_out);
        try std.testing.expect(proof_count >= count);
        try std.testing.expect(proof_count < context.front.node_count());
    }
}

test "a field that is read by a computed name is found unless the call names a type" {
    const reads = "fn work(held: Held) u32 { return @field(held, \"size\") + held.size; }\n";
    const types = "fn work() u32 { return @field(Held, \"size\") + held.size; }\n";

    for ([_][]const u8{ reads, types }, [_]bool{ true, false }) |source, expected| {
        var fixture: Fixture = undefined;
        try fixture.init(.zig, source);
        defer fixture.deinit();

        const held: Held = .local_of(&fixture.context);

        try std.testing.expectEqual(expected, domain_lookups.fields_computed(&held));
    }
}

const limited_field =
    \\const First = struct {
    \\    size: u32,
    \\    fn set(first: *First, size: u32) void { first.size = size; }
    \\    fn pick(first: *const First) u32 { return table[first.size]; }
    \\};
    \\
;

const read_whole =
    \\fn pick(item: anytype) u32 { return table[item.size]; }
    \\
;

const table =
    \\const table = [_]u32{ 1, 2, 3 };
    \\
;

const unlimited_field =
    \\const Second = struct {
    \\    size: u32,
    \\    fn set(second: *Second, size: u32) void { second.size = size; }
    \\    fn same(second: *const Second) bool { return second.size == 1; }
    \\};
    \\
;

test "a reader of one container does not decide what another container stores" {
    for ([_]struct { reported_count: u32, source: []const u8 }{
        .{ .reported_count = 1, .source = table ++ limited_field ++ unlimited_field },
        .{ .reported_count = 1, .source = table ++ unlimited_field ++ limited_field },
        .{ .reported_count = 0, .source = table ++ unlimited_field },
        .{ .reported_count = 2, .source = table ++ limited_field ++ unlimited_field ++ read_whole },
        .{ .reported_count = 2, .source = table ++ read_whole ++ unlimited_field ++ limited_field },
        .{ .reported_count = 1, .source = table ++ read_whole ++ unlimited_field },
    }) |case| {
        var findings = try testing.analyze(assert_parameters, .zig, case.source);
        defer findings.deinit();

        var reported_count: u32 = 0;

        for (0..findings.count()) |index| {
            const message = findings.message(@intCast(index));

            if (std.mem.find(u8, message, "assert size at") != null) reported_count += 1;
        }

        try std.testing.expectEqual(case.reported_count, reported_count);
    }
}

const callee_head =
    \\const table = [_]u32{ 1, 2, 3 };
    \\var total: u32 = 0;
    \\fn small(size: u32) void { if (size > 3) total = 1; }
    \\fn large(size: u32) void { total = size + 1; }
    \\fn held(size: u32) void {
    \\
;

const callee_lines = [_][]const u8{
    "if (size > 3) total = 1;\n",
    "if (size > 3) total = 2;\n",
    "if (size > 9) return;\n",
    "switch (size) { 0 => total = 1, else => {} }\n",
    "total |= size;\n",
    "small(size);\n",
    "small(size); small(size);\n",
    "{ const copy = size; if (copy > 4) total = 1; }\n",
    "for (0..size) |at| total = at;\n",
    "total = size + 1;\n",
    "total = table[size];\n",
    "large(size);\n",
    "assert(size < 4);\n",
};

const callers = [_][]const u8{
    "fn pair(size: u32, other: u32) void { held(size); assert(other > 1); }\n",
    "fn first(size: u32, other: u32) void { pair(size, other); }\n",
    "fn second(size: u32, other: u32) void { first(size, other); held(size); }\n",
    "fn third(size: u32, other: u32) void { held(size); second(size, other); }\n",
    "fn fourth(size: u32, other: u32) void { third(size, other); }\n",
    "fn fifth(size: u32, other: u32) void { fourth(size, other); }\n",
    "fn sixth(size: u32, other: u32) void { fifth(size, other); }\n",
    "fn seventh(size: u32, other: u32) void { sixth(size, other); fourth(size, other); }\n",
    "fn eighth(size: u32, other: u32) void { second(size, other); seventh(size, other); }\n",
    "fn ninth(size: u32, other: u32) void { first(size, other); }\n",
    "fn tenth(size: u32, other: u32) void { second(size, other); }\n",
};

fn message_in(options: *const struct { function: []const u8, source: []const u8 }) !u64 {
    assert(options.function.len > 0);
    assert(options.source.len > options.function.len);

    var findings = try testing.analyze(assert_parameters, .zig, options.source);
    defer findings.deinit();

    const start = std.mem.find(u8, options.source, options.function).?;

    return for (0..findings.count()) |index| {
        const offset = findings.span(@intCast(index)).offset;
        const is_inside = offset >= start and offset < start + options.function.len;

        if (is_inside) break std.hash.Fnv1a_64.hash(findings.message(@intCast(index)));
    } else 0;
}

fn expect_reported(source: []const u8, functions: []const []const u8) !void {
    assert(functions.len > 0);
    assert(source.len > functions.len);

    var findings = try testing.analyze(assert_parameters, .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(functions.len, findings.count());

    for (functions, 0..) |function, index| {
        const span = findings.span(@intCast(index));

        try std.testing.expect(std.mem.endsWith(u8, source[0..span.offset], function));
    }
}

test "a caller is judged alike as the first and as the last of many callers" {
    const gpa = std.testing.allocator;
    const round_count = 24;
    var messages: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer messages.deinit(gpa);

    var random: std.Random.DefaultPrng = .init(1892);

    for (0..round_count) |_| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(gpa);

        try source.appendSlice(gpa, callee_head);

        for (0..random.random().uintLessThan(u32, 5) + 1) |_| {
            const reach: u32 = if (random.random().boolean()) callee_lines.len else 8;

            try source.appendSlice(gpa, callee_lines[random.random().uintLessThan(u32, reach)]);
        }

        try source.appendSlice(gpa, "}\n");

        for (callers) |caller| try source.appendSlice(gpa, caller);

        for (callers) |caller| {
            const first = try std.mem.concat(gpa, u8, &.{ caller, source.items });
            defer gpa.free(first);

            errdefer std.debug.print("{s}\n", .{first});

            const renamed = first[caller.len..];
            const place = std.mem.find(u8, renamed, caller).?;

            @memset(renamed[place..][0..caller.len], ' ');

            const expected = try message_in(&.{ .function = caller, .source = first });
            const message = try message_in(&.{ .function = caller, .source = source.items });

            try std.testing.expectEqual(expected, message);
            try messages.put(gpa, expected, {});
        }
    }

    try std.testing.expectEqual(4, messages.count());
}

test "an optional that is forced further on is reported beside one that is only opened" {
    const source =
        \\const std = @import("std");
        \\const Kind = enum { first, second };
        \\const Held = struct { kind: ?Kind };
        \\var kept: Kind = .first;
        \\var total: u32 = 0;
        \\fn opened(maybe: ?Kind) void { if (maybe) |kind| kept = kind; }
        \\fn any_opened(any: anytype) void { opened(any); }
        \\fn passing_opened(maybe: ?Kind) void { opened(maybe); }
        \\fn field_opened(held: *const Held) void { opened(held.kind); }
        \\fn forced(maybe: ?Kind) void { if (maybe.? == .first) total = 1; }
        \\fn any_forced(any: anytype) void { forced(any); }
        \\fn passing_forced(maybe: ?Kind) void { forced(maybe); }
        \\fn field_forced(held: *const Held) void { forced(held.kind); }
        \\fn allocator_forced(gpa: ?std.mem.Allocator) void { gpa.?.free(&[_]u8{}); }
        \\fn passing_allocator(gpa: ?std.mem.Allocator) void { allocator_forced(gpa); }
        \\fn passing_both(gpa: ?std.mem.Allocator, maybe: ?Kind) void {
        \\    passing_allocator(gpa);
        \\    passing_forced(maybe);
        \\}
        \\
    ;

    try expect_reported(source, &.{
        "fn forced",
        "fn any_forced",
        "fn passing_forced",
        "fn allocator_forced",
        "fn passing_allocator",
        "fn passing_both",
    });
}

test "a function that fills the walk is judged alike before and after a caller that passes more" {
    const small = "fn small(size: u32) void { if (size > 3) total = 1; }\n";
    const opening = "var total: u32 = 0;\n" ++ small ++ "fn wide(size: u32) void {\n";
    const alone = "fn alone(size: u32) void { wide(size); }\n";
    const beside = "fn beside(size: u32) void { small(size); wide(size); }\n";

    for ([_][]const u8{ alone ++ beside, beside ++ alone }) |callers_text| {
        var buffer: [source_bytes_max]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);

        try writer.writeAll(opening);

        for (0..remote_domains.item_count_max) |_| try writer.writeAll("small(size);\n");

        try writer.writeAll("}\n");
        try writer.writeAll(callers_text);
        try expect_reported(writer.buffered(), &.{"fn beside"});
    }
}
