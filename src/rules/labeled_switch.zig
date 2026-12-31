const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("control.zig");
const scan = scylla.scan;
const Context = @import("context.zig");
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;
const ArmSet = std.bit_set.Static(arm_count_max);

const Graph = struct {
    arms: [arm_count_max]TokenRange,
    count: u32,
    fallback: ?u32,
    targets: [arm_count_max]ArmSet,

    fn add(graph: *Graph, arm: TokenRange, catches: bool) bool {
        assert(arm.start < arm.end);
        assert(graph.count <= arm_count_max);

        if (graph.count == arm_count_max) return false;
        if (catches) graph.fallback = graph.count;

        graph.arms[graph.count] = arm;
        graph.targets[graph.count] = .empty;
        graph.count += 1;

        return true;
    }

    fn cycles(graph: *const Graph) bool {
        assert(graph.count <= arm_count_max);

        var standing: ArmSet = .empty;

        for (0..graph.count) |arm| standing.set(arm);

        for (0..graph.count) |_| {
            var left = standing;

            for (0..graph.count) |arm| {
                if (!standing.isSet(arm)) continue;
                if (graph.targets[arm].intersectWith(standing).count() == 0) left.unset(arm);
            }

            if (left.eql(standing)) return standing.count() > 0;

            standing = left;
        }

        assert(standing.count() == 0);

        return false;
    }
};

const ArmMatch = enum {
    matched,
    missed,
    unknown,
};

const Expect = union(enum) {
    else_branch,
    paren_close: u32,
};

const Guard = struct {
    after: u32,
    branch: TokenRange,
    condition: TokenRange,
};

const Label = struct {
    body: TokenRange,
    name: []const u8,
    view: View,
};

const Leaf = struct {
    end: u32,
    value: Value,
};

const Operand = union(enum) {
    known: Value,
    unknown,
};

const Order = enum { equal, greater, less };

const Unwind = union(enum) {
    continue_at: u32,
    done: u32,
    invalid,
};

const Value = union(enum) {
    boolean: bool,
    integer: i128,
    tag: []const u8,

    fn equal(left: *const Value, right: *const Value) bool {
        if (left.* == .tag) assert(left.tag.len > 0);
        if (right.* == .tag) assert(right.tag.len > 0);

        return switch (left.*) {
            .boolean => |held| right.* == .boolean and held == right.boolean,
            .integer => |held| right.* == .integer and held == right.integer,
            .tag => |held| right.* == .tag and std.mem.eql(u8, held, right.tag),
        };
    }
};

const arm_count_max: u32 = 256;
const assert_word = "assert";
const capture_length_max: u32 = 16;
const counter_steps = [_][]const u8{ "+=", "-=" };
const else_word = "else";
const error_word = "error";
const false_word = "false";
const group_depth_max: u32 = 16;
const inline_word = "inline";
const minus_mark = "-";
const operand_depth_max: u32 = 32;
const operand_step_max: u32 = 128;
const plus_mark = "+";
const prong_arrow = "=>";
const qualifier_depth_max: u32 = 16;
const range_dots = "...";
const true_word = "true";

pub fn loops(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const label = label_of(context, index) orelse return false;
    if (!continues(context, label)) return false;

    var graph: Graph = .{ .arms = undefined, .count = 0, .fallback = null, .targets = undefined };

    if (!arms_collect(context, label, &graph)) return true;

    for (0..graph.count) |arm| {
        if (!targets_collect(context, label, &graph, @intCast(arm))) return true;
    }

    return graph.cycles();
}

pub fn repeats(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    const label = label_of(context, index) orelse return false;
    return continues(context, label);
}

pub fn match_repeats(context: *const Context, match: View) bool {
    assert(match.category() == .match);
    assert(match.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const index = match_switch_index(context, match) orelse return false;
    return repeats(context, index);
}

fn match_switch_index(context: *const Context, match: View) ?u32 {
    assert(match.category() == .match);
    assert(match.span().end() <= context.source.len);

    const tokens = context.tokens;
    const start = context.lexer_index_from(match.span().offset);
    if (start >= tokens.len) return null;
    if (tokens[start].is_keyword(.match)) return start;

    if (start + 2 >= tokens.len) return null;
    if (!tokens[start + 2].is_keyword(.match)) return null;
    if (tokens[start + 2].offset >= match.span().end()) return null;

    assert(tokens[start].offset < tokens[start + 2].offset);

    return start + 2;
}

fn label_of(context: *const Context, index: u32) ?Label {
    assert(index < context.tokens.len);

    if (index < 2) return null;
    if (!context.tokens[index - 1].is_punctuation(.colon)) return null;
    if (context.tokens[index - 2].kind != .identifier) return null;

    const body = switch_body(context, index) orelse return null;
    const name = context.text(context.tokens[index - 2]);

    const view = context.view_at(.match, context.tokens[index].offset) orelse
        context.view_at(.match, context.tokens[index - 2].offset) orelse return null;

    assert(name.len > 0);
    assert(body.start <= body.end);

    return .{ .body = body, .name = name, .view = view };
}

fn switch_body(context: *const Context, index: u32) ?TokenRange {
    assert(index < context.tokens.len);

    const group = control.header_group(context, index) orelse return null;
    const opened = control.significant_after(context, group.closed + 1) orelse return null;
    if (context.tokens[opened].kind != .block_start) return null;

    const closed = context.pairs.partner_of(opened) orelse return null;
    if (closed <= opened) return null;

    assert(opened > index);

    return .{ .end = closed, .start = opened + 1 };
}

fn continues(context: *const Context, label: Label) bool {
    assert(label.name.len > 0);
    assert(label.body.end <= context.tokens.len);

    for (label.body.start..label.body.end) |cursor| {
        if (operand_start(context, label, @intCast(cursor)) != null) return true;
    }

    return false;
}

fn operand_start(context: *const Context, label: Label, index: u32) ?u32 {
    assert(index < context.tokens.len);
    assert(label.name.len > 0);

    if (!context.tokens[index].is_keyword(.@"continue")) return null;
    if (index + 2 >= label.body.end) return null;
    if (!context.tokens[index + 1].is_punctuation(.colon)) return null;
    if (!std.mem.eql(u8, context.text(context.tokens[index + 2]), label.name)) return null;
    return index + 3;
}

fn arms_collect(context: *const Context, label: Label, graph: *Graph) bool {
    assert(graph.count == 0);
    assert(label.body.start > 0);

    const opened = context.tokens[label.body.start - 1];

    assert(opened.kind == .block_start);

    var children = label.view.children();

    for (0..label.view.node_count()) |_| {
        const child = children.next() orelse break;
        const span = child.span();
        if (span.offset < opened.end()) continue;

        const start = context.lexer_index_from(span.offset);
        const end = context.lexer_index_from(span.end());
        const arrow = arrow_in(context, .{ .end = end, .start = start }) orelse return false;
        const catches = catches_the_rest(context, .{ .end = arrow, .start = start });

        assert(arrow < end);

        if (!graph.add(.{ .end = end, .start = start }, catches)) return false;
    }

    return graph.count > 0;
}

fn catches_the_rest(context: *const Context, items: TokenRange) bool {
    assert(items.start <= items.end);
    assert(items.end <= context.tokens.len);

    for (context.tokens[items.start..items.end]) |token| {
        if (std.mem.eql(u8, context.text(token), else_word)) return true;
    }

    return false;
}

fn arrow_in(context: *const Context, arm: TokenRange) ?u32 {
    assert(arm.start <= arm.end);
    assert(arm.end <= context.tokens.len);

    for (context.tokens[arm.start..arm.end], arm.start..) |token, index| {
        if (std.mem.eql(u8, context.text(token), prong_arrow)) return @intCast(index);
    }

    return null;
}

fn targets_collect(context: *const Context, label: Label, graph: *Graph, arm: u32) bool {
    assert(arm < graph.count);
    assert(label.name.len > 0);

    const range = guarded_range(context, graph.arms[arm]) orelse graph.arms[arm];

    for (range.start..range.end) |cursor| {
        const start = operand_start(context, label, @intCast(cursor)) orelse continue;

        if (!targets_at(context, .{ .end = range.end, .start = start }, graph, arm)) return false;
    }

    return true;
}

fn targets_at(context: *const Context, range: TokenRange, graph: *Graph, arm: u32) bool {
    assert(range.start <= range.end);
    assert(arm < graph.count);

    var stack: [operand_depth_max]Expect = undefined;
    var depth: u32 = 0;
    var cursor = range.start;

    for (0..operand_step_max) |_| {
        const first = significant_in(context, .{ .end = range.end, .start = cursor }) orelse
            return false;

        const token = context.tokens[first];

        if (token.is_punctuation(.paren_open)) {
            const closed = context.pairs.partner_of(first) orelse return false;
            if (closed <= first) return false;
            if (closed >= range.end) return false;
            if (depth == operand_depth_max) return false;

            stack[depth] = .{ .paren_close = closed };
            depth += 1;
            cursor = first + 1;

            continue;
        }

        if (token.is_keyword(.branch)) {
            const then_start = if_then_start(context, .{ .end = range.end, .start = first }) orelse
                return false;

            if (depth == operand_depth_max) return false;

            stack[depth] = .else_branch;
            depth += 1;
            cursor = then_start;

            continue;
        }

        const leaf = leaf_operand_at(context, .{ .end = range.end, .start = first }) orelse
            return false;

        const target = arm_matching(context, graph, &leaf.value) orelse return false;

        assert(target < graph.count);

        graph.targets[arm].set(target);

        switch (unwind_operand(context, &.{
            .cursor = leaf.end,
            .depth = &depth,
            .limit = range.end,
            .stack = &stack,
        })) {
            .continue_at => |next| cursor = next,
            .done => |next| {
                return ends_the_operand(context, .{ .end = range.end, .start = next });
            },
            .invalid => return false,
        }
    }

    return false;
}

fn if_then_start(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const group = control.header_group(context, range.start) orelse return null;
    if (group.closed >= range.end) return null;
    return skip_capture(context, .{ .end = range.end, .start = group.closed + 1 });
}

fn skip_capture(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const first = significant_in(context, range) orelse return null;
    if (!control.captures(context, first)) return first;

    const stop = @min(first + 1 + capture_length_max, range.end);

    for (first + 1..stop) |position| {
        if (!control.captures(context, @intCast(position))) continue;

        return significant_in(context, .{
            .end = range.end,
            .start = @intCast(position + 1),
        });
    }

    return null;
}

fn unwind_operand(
    context: *const Context,
    options: *const struct {
        cursor: u32,
        depth: *u32,
        limit: u32,
        stack: *[operand_depth_max]Expect,
    },
) Unwind {
    assert(options.cursor <= options.limit);
    assert(options.limit <= context.tokens.len);

    var cursor = options.cursor;

    for (0..operand_depth_max + 1) |_| {
        if (options.depth.* == 0) return .{ .done = cursor };

        const top = options.stack[options.depth.* - 1];

        switch (top) {
            .paren_close => |closed| {
                assert(closed < options.limit);

                if (significant_in(context, .{ .end = closed, .start = cursor }) != null) {
                    return .invalid;
                }

                options.depth.* -= 1;
                cursor = closed + 1;
            },
            .else_branch => {
                const next = significant_in(context, .{
                    .end = options.limit,
                    .start = cursor,
                }) orelse return .invalid;

                if (!context.tokens[next].is_keyword(.branch_else)) return .invalid;

                options.depth.* -= 1;

                const after = skip_capture(context, .{
                    .end = options.limit,
                    .start = next + 1,
                }) orelse return .invalid;

                return .{ .continue_at = after };
            },
        }
    }

    return .invalid;
}

fn guarded_range(context: *const Context, arm: TokenRange) ?TokenRange {
    assert(arm.start < arm.end);
    assert(arm.end <= context.tokens.len);

    const body = arm_block(context, arm) orelse return null;
    const first = assertions_skipped(context, body) orelse return null;
    const guard = guard_at(context, .{ .end = body.end, .start = first }) orelse return null;

    if (!exits(context, guard.branch)) return null;
    if (steps_the_counter(context, guard, body.end)) return guard.branch;
    if (calls_a_counter(context, guard.condition)) return guard.branch;
    return null;
}

fn arm_block(context: *const Context, arm: TokenRange) ?TokenRange {
    assert(arm.start < arm.end);
    assert(arm.end <= context.tokens.len);

    const arrow = arrow_in(context, arm) orelse return null;

    const opened = significant_in(context, .{
        .end = arm.end,
        .start = arrow + 1,
    }) orelse return null;

    if (context.tokens[opened].kind != .block_start) return null;

    const closed = context.pairs.partner_of(opened) orelse return null;
    if (closed <= opened) return null;

    assert(opened > arrow);

    return .{ .end = closed, .start = opened + 1 };
}

fn assertions_skipped(context: *const Context, body: TokenRange) ?u32 {
    assert(body.start <= body.end);
    assert(body.end <= context.tokens.len);

    var cursor = body.start;

    for (body.start..body.end) |_| {
        const rest: TokenRange = .{ .end = body.end, .start = cursor };
        const first = significant_in(context, rest) orelse return null;
        const statement: TokenRange = .{ .end = rest.end, .start = first };
        const ended = assertion_end(context, statement) orelse return first;

        assert(ended > first);

        cursor = ended + 1;
    }

    return null;
}

fn assertion_end(context: *const Context, statement: TokenRange) ?u32 {
    assert(statement.start < statement.end);
    assert(statement.end <= context.tokens.len);

    for (context.tokens[statement.start..statement.end], statement.start..) |token, index| {
        if (token.is_punctuation(.paren_open)) {
            if (index == statement.start) return null;
            if (!names_assert(context, context.tokens[index - 1])) return null;

            const closed = context.pairs.partner_of(@intCast(index)) orelse return null;

            const ended = significant_in(context, .{
                .end = statement.end,
                .start = closed + 1,
            }) orelse return null;

            assert(ended > index);

            if (!context.tokens[ended].is_punctuation(.semicolon)) return null;
            return ended;
        }

        const path = token.kind == .identifier or token.is_punctuation(.dot) or
            token.is_keyword(.assert);

        if (!path) return null;
    }

    return null;
}

fn names_assert(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.is_keyword(.assert)) return true;
    if (token.kind != .identifier) return false;
    return std.mem.eql(u8, context.text(token), assert_word);
}

fn guard_at(context: *const Context, statement: TokenRange) ?Guard {
    assert(statement.start < statement.end);
    assert(statement.end <= context.tokens.len);

    if (!context.tokens[statement.start].is_keyword(.branch)) return null;

    const group = control.header_group(context, statement.start) orelse return null;

    const first = significant_in(context, .{
        .end = statement.end,
        .start = group.closed + 1,
    }) orelse return null;

    const branch: TokenRange = .{ .end = statement.end, .start = first };
    const last = statement_last(context, branch) orelse return null;
    const after = last + 1;

    assert(group.closed > group.open);
    assert(after > first);

    if (chains_an_else(context, .{ .end = statement.end, .start = after })) return null;

    return .{
        .after = after,
        .branch = .{ .end = after, .start = first },
        .condition = .{ .end = group.closed, .start = group.open + 1 },
    };
}

fn statement_last(context: *const Context, statement: TokenRange) ?u32 {
    assert(statement.start < statement.end);
    assert(statement.end <= context.tokens.len);

    if (context.tokens[statement.start].kind == .block_start) {
        return context.pairs.partner_of(statement.start);
    }

    var cursor = statement.start;

    for (statement.start..statement.end) |_| {
        if (cursor >= statement.end) return null;

        const token = context.tokens[cursor];
        if (token.is_punctuation(.semicolon)) return cursor;

        if (!token.opens_a_group_or_block()) {
            cursor += 1;

            continue;
        }

        const closed = context.pairs.partner_of(cursor) orelse return null;
        const rest: TokenRange = .{ .end = statement.end, .start = closed + 1 };
        const ended = token.kind == .block_start and ends_a_statement(context, rest);

        assert(closed > cursor);

        if (ended) return closed;

        cursor = closed + 1;
    }

    return null;
}

fn ends_a_statement(context: *const Context, rest: TokenRange) bool {
    assert(rest.start <= rest.end);
    assert(rest.end <= context.tokens.len);

    const next = significant_in(context, rest) orelse return true;
    const token = context.tokens[next];

    if (token.kind == .punctuation) return false;
    return !token.is_keyword(.branch_else);
}

fn chains_an_else(context: *const Context, rest: TokenRange) bool {
    assert(rest.start <= rest.end);
    assert(rest.end <= context.tokens.len);

    const next = significant_in(context, rest) orelse return false;
    return context.tokens[next].is_keyword(.branch_else);
}

fn exits(context: *const Context, branch: TokenRange) bool {
    assert(branch.start < branch.end);
    assert(branch.end <= context.tokens.len);

    const first = context.tokens[branch.start];
    if (first.kind != .block_start) return leaves(first);

    const final = statement_final(context, .{
        .end = branch.end - 1,
        .start = branch.start + 1,
    }) orelse return false;

    return leaves(context.tokens[final]);
}

fn statement_final(context: *const Context, block: TokenRange) ?u32 {
    assert(block.start <= block.end);
    assert(block.end <= context.tokens.len);

    var start = significant_in(context, block) orelse return null;

    for (block.start..block.end) |_| {
        assert(start < block.end);

        const statement: TokenRange = .{ .end = block.end, .start = start };
        const last = statement_last(context, statement) orelse return null;
        const next = significant_in(context, .{ .end = block.end, .start = last + 1 }) orelse
            return start;

        assert(next > last);

        start = next;
    }

    return null;
}

fn leaves(token: Token) bool {
    assert(token.length > 0);

    if (token.is_keyword(.@"return")) return true;
    if (token.is_keyword(.@"break")) return true;
    return token.is_keyword(.@"continue");
}

fn steps_the_counter(context: *const Context, guard: Guard, end: u32) bool {
    assert(guard.after <= end);
    assert(end <= context.tokens.len);

    const rest: TokenRange = .{ .end = end, .start = guard.after };
    const start = significant_in(context, rest) orelse return false;
    const operator = step_operator(context, .{ .end = end, .start = start }) orelse return false;
    const rising = std.mem.eql(u8, context.text(context.tokens[operator]), counter_steps[0]);

    assert(operator > start);

    return compares_the_counter(context, guard.condition, .{
        .name = .{ .end = operator, .start = start },
        .rising = rising,
    });
}

fn step_operator(context: *const Context, statement: TokenRange) ?u32 {
    assert(statement.start < statement.end);
    assert(statement.end <= context.tokens.len);

    if (context.tokens[statement.start].kind != .identifier) return null;

    const rest = statement.start + 1;

    for (context.tokens[rest..statement.end], rest..) |token, index| {
        if (token.kind == .identifier) continue;
        if (token.is_punctuation(.dot)) continue;
        if (scan.word_in(&counter_steps, context.text(token))) return @intCast(index);
        return null;
    }

    return null;
}

fn compares_the_counter(
    context: *const Context,
    condition: TokenRange,
    step: struct { name: TokenRange, rising: bool },
) bool {
    assert(condition.start <= condition.end);
    assert(step.name.start < step.name.end);

    const length = step.name.end - step.name.start;
    if (condition.end - condition.start < length) return false;

    const toward: Order = if (step.rising) .greater else .less;
    const away: Order = if (step.rising) .less else .greater;

    for (condition.start..condition.end - length + 1) |start| {
        if (!names_at(context, step.name, @intCast(start))) continue;

        const next = start + length;
        const before = if (start > condition.start) order_of(context.tokens[start - 1]) else null;
        const after = if (next < condition.end) order_of(context.tokens[next]) else null;

        if (before == .equal) return true;
        if (after == .equal) return true;
        if (after == toward) return true;
        if (before == away) return true;
    }

    return false;
}

fn names_at(context: *const Context, name: TokenRange, at: u32) bool {
    assert(name.start < name.end);
    assert(at + (name.end - name.start) <= context.tokens.len);

    for (name.start..name.end, at..) |left, right| {
        const expected = context.text(context.tokens[left]);
        const found = context.text(context.tokens[right]);

        if (!std.mem.eql(u8, expected, found)) return false;
    }

    return true;
}

fn order_of(token: Token) ?Order {
    assert(token.length > 0);
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    const punctuation = switch (token.kind) {
        .punctuation => |punctuation| punctuation,
        else => return null,
    };

    return switch (punctuation) {
        .equal => .equal,
        .greater => if (token.length == 1) .greater else null,
        .greater_equal => .greater,
        .less => if (token.length == 1) .less else null,
        .less_equal => .less,
        else => null,
    };
}

fn calls_a_counter(context: *const Context, condition: TokenRange) bool {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    const first = significant_in(context, condition) orelse return false;
    const negated = context.tokens[first].is_punctuation(.bang);
    const call: TokenRange = .{ .end = condition.end, .start = if (negated) first + 1 else first };
    const name = callee_name(context, call) orelse return false;
    const body = function_body(context, name) orelse return false;
    const opening = assertions_skipped(context, body) orelse return false;
    const guard = guard_at(context, .{ .end = body.end, .start = opening }) orelse return false;
    const exhausted = if (negated) false_word else true_word;

    assert(call.start <= call.end);

    if (!returns_the_word(context, guard.branch, exhausted)) return false;
    return steps_the_counter(context, guard, body.end);
}

fn callee_name(context: *const Context, call: TokenRange) ?[]const u8 {
    assert(call.start <= call.end);
    assert(call.end <= context.tokens.len);

    var name: ?Token = null;

    for (context.tokens[call.start..call.end], call.start..) |token, index| {
        if (token.is_punctuation(.paren_open)) {
            const callee = name orelse return null;
            const closed = context.pairs.partner_of(@intCast(index)) orelse return null;
            const trailing = significant_in(context, .{ .end = call.end, .start = closed + 1 });
            const text = context.text(callee);

            assert(closed > index);
            assert(text.len > 0);

            if (trailing != null) return null;
            return text;
        }

        if (token.kind == .identifier) {
            name = token;

            continue;
        }

        if (token.is_punctuation(.dot)) continue;
        if (Token.is_significant(token.kind)) return null;
    }

    return null;
}

fn function_body(context: *const Context, name: []const u8) ?TokenRange {
    assert(name.len > 0);
    assert(context.tokens.len > 0);

    const nodes = context.nodes();
    const view = nodes.first(&.{ .category = .function, .name = name }) orelse return null;
    const function = view.as_function() orelse return null;
    const body = function.body() orelse return null;
    const opened = context.lexer_index_from(body.span().offset);
    if (opened >= context.tokens.len) return null;
    if (context.tokens[opened].kind != .block_start) return null;

    const closed = context.pairs.partner_of(opened) orelse return null;
    if (closed <= opened) return null;
    return .{ .end = closed, .start = opened + 1 };
}

fn returns_the_word(context: *const Context, branch: TokenRange, word: []const u8) bool {
    assert(branch.start < branch.end);
    assert(word.len > 0);

    if (!context.tokens[branch.start].is_keyword(.@"return")) return false;

    const value = significant_in(context, .{
        .end = branch.end,
        .start = branch.start + 1,
    }) orelse return false;

    if (!std.mem.eql(u8, context.text(context.tokens[value]), word)) return false;

    const rest: TokenRange = .{ .end = branch.end, .start = value + 1 };
    const ended = significant_in(context, rest) orelse return false;

    return context.tokens[ended].is_punctuation(.semicolon);
}

fn operand_at(context: *const Context, range: TokenRange) Operand {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const current = unwrapped_operand(context, range) orelse return .unknown;
    const first = significant_in(context, current) orelse return .unknown;

    const leaf = leaf_operand_at(context, .{ .end = current.end, .start = first }) orelse
        return .unknown;

    if (!ends_the_operand(context, .{ .end = current.end, .start = leaf.end })) return .unknown;
    return .{ .known = leaf.value };
}

fn leaf_operand_at(context: *const Context, range: TokenRange) ?Leaf {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const first = range.start;
    const token = context.tokens[first];

    return switch (token.kind) {
        .identifier => named_leaf(context, range, first),
        .keyword => |keyword| if (keyword == .@"struct")
            error_leaf(context, range, first)
        else
            null,
        .number => number_leaf(context, range, .{ .index = first, .negative = false }),
        .punctuation => |punctuation| switch (punctuation) {
            .dot => dotted_leaf(context, range, first),
            .other => signed_leaf(context, range, first),
            else => null,
        },
        .string => character_leaf(context, range, first),
        else => null,
    };
}

fn unwrapped_operand(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var current = range;

    for (0..group_depth_max) |_| {
        const first = significant_in(context, current) orelse return null;
        if (!context.tokens[first].is_punctuation(.paren_open)) return current;

        const closed = context.pairs.partner_of(first) orelse return null;
        if (closed <= first) return null;
        if (closed >= current.end) return null;
        if (!ends_the_operand(context, .{ .end = current.end, .start = closed + 1 })) return null;

        current = .{ .end = closed, .start = first + 1 };
    }

    return null;
}

fn signed_leaf(context: *const Context, range: TokenRange, sign: u32) ?Leaf {
    assert(sign >= range.start);
    assert(sign < range.end);

    const text = context.text(context.tokens[sign]);
    const negative = std.mem.eql(u8, text, minus_mark);

    if (!negative) {
        if (!std.mem.eql(u8, text, plus_mark)) return null;
    }

    const number = significant_in(context, .{ .end = range.end, .start = sign + 1 }) orelse
        return null;

    if (context.tokens[number].kind != .number) return null;
    return number_leaf(context, range, .{ .index = number, .negative = negative });
}

fn number_leaf(
    context: *const Context,
    range: TokenRange,
    options: struct { index: u32, negative: bool },
) ?Leaf {
    assert(options.index >= range.start);
    assert(options.index < range.end);

    const value = integer_value(
        context.text(context.tokens[options.index]),
        options.negative,
    ) orelse return null;

    return .{ .end = options.index + 1, .value = .{ .integer = value } };
}

fn integer_value(text: []const u8, negative: bool) ?i128 {
    assert(text.len > 0);

    const magnitude = std.fmt.parseInt(u128, text, 0) catch |failure| switch (failure) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    const signed_max: u128 = @intCast(std.math.maxInt(i128));

    assert(signed_max > 0);

    if (!negative) {
        if (magnitude > signed_max) return null;

        const value: i128 = @intCast(magnitude);

        assert(value >= 0);

        return value;
    }

    if (magnitude == signed_max + 1) return std.math.minInt(i128);
    if (magnitude > signed_max) return null;

    const value: i128 = -@as(i128, @intCast(magnitude));

    assert(value <= 0);

    return value;
}

fn character_leaf(context: *const Context, range: TokenRange, index: u32) ?Leaf {
    assert(index >= range.start);
    assert(index < range.end);

    const codepoint = character_codepoint(context.text(context.tokens[index])) orelse
        return null;

    return .{ .end = index + 1, .value = .{ .integer = codepoint } };
}

fn character_codepoint(text: []const u8) ?i128 {
    assert(text.len > 0);

    if (text.len < 3) return null;
    if (text[0] != '\'') return null;
    if (text[text.len - 1] != '\'') return null;

    const inner = text[1 .. text.len - 1];

    assert(inner.len > 0);

    if (inner[0] == '\\') return escaped_codepoint(inner);

    const width = std.unicode.utf8ByteSequenceLength(inner[0]) catch |err| switch (err) {
        error.Utf8InvalidStartByte => return null,
    };

    if (width != inner.len) return null;

    const codepoint: u21 = switch (width) {
        1 => inner[0],
        2 => std.unicode.utf8Decode2(inner[0..2].*) catch |err| switch (err) {
            error.Utf8ExpectedContinuation, error.Utf8OverlongEncoding => return null,
        },
        3 => std.unicode.utf8Decode3(inner[0..3].*) catch |err| switch (err) {
            error.Utf8ExpectedContinuation,
            error.Utf8OverlongEncoding,
            error.Utf8EncodesSurrogateHalf,
            => return null,
        },
        4 => std.unicode.utf8Decode4(inner[0..4].*) catch |err| switch (err) {
            error.Utf8ExpectedContinuation,
            error.Utf8OverlongEncoding,
            error.Utf8CodepointTooLarge,
            => return null,
        },
        else => unreachable,
    };

    assert(codepoint <= 0x10_FFFF);

    return @intCast(codepoint);
}

fn escaped_codepoint(inner: []const u8) ?i128 {
    assert(inner.len > 0);
    assert(inner[0] == '\\');

    const escape = inner[1..];
    if (escape.len == 0) return null;

    if (escape.len == 1) {
        return switch (escape[0]) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '\\' => '\\',
            '\'' => '\'',
            '"' => '"',
            else => null,
        };
    }

    if (escape[0] == 'x') {
        if (escape.len != 3) return null;

        const value = std.fmt.parseInt(u8, escape[1..3], 16) catch |failure| switch (failure) {
            error.InvalidCharacter, error.Overflow => return null,
        };

        const codepoint: i128 = @intCast(value);

        assert(codepoint >= 0);

        return codepoint;
    }

    if (escape[0] == 'u') {
        if (escape.len < 4) return null;
        if (escape[1] != '{') return null;
        if (escape[escape.len - 1] != '}') return null;

        const value = std.fmt.parseInt(
            u21,
            escape[2 .. escape.len - 1],
            16,
        ) catch |failure| switch (failure) {
            error.InvalidCharacter, error.Overflow => return null,
        };

        if (value > 0x10_FFFF) return null;

        const codepoint: i128 = @intCast(value);

        assert(codepoint <= 0x10_FFFF);

        return codepoint;
    }

    return null;
}

fn error_leaf(context: *const Context, range: TokenRange, index: u32) ?Leaf {
    assert(index >= range.start);
    assert(index < range.end);

    if (!std.mem.eql(u8, context.text(context.tokens[index]), error_word)) return null;

    const dot = significant_in(context, .{ .end = range.end, .start = index + 1 }) orelse
        return null;

    if (!context.tokens[dot].is_punctuation(.dot)) return null;
    if (context.tokens[dot].length != 1) return null;

    const member = significant_in(context, .{ .end = range.end, .start = dot + 1 }) orelse
        return null;

    if (context.tokens[member].kind != .identifier) return null;
    return .{ .end = member + 1, .value = .{ .tag = context.text(context.tokens[member]) } };
}

fn dotted_leaf(context: *const Context, range: TokenRange, dot: u32) ?Leaf {
    assert(dot >= range.start);
    assert(dot < range.end);

    if (context.tokens[dot].length != 1) return null;

    const second = significant_in(context, .{ .end = range.end, .start = dot + 1 }) orelse
        return null;

    if (context.tokens[second].kind == .block_start) return braced_leaf(context, range, second);
    if (context.tokens[second].kind != .identifier) return null;
    return .{ .end = second + 1, .value = .{ .tag = context.text(context.tokens[second]) } };
}

fn braced_leaf(context: *const Context, range: TokenRange, opened: u32) ?Leaf {
    assert(opened < range.end);
    assert(context.tokens[opened].kind == .block_start);

    const closed = context.pairs.partner_of(opened) orelse return null;
    if (closed <= opened) return null;
    if (closed >= range.end) return null;

    const value = initialised_tag(context, .{ .end = closed, .start = opened + 1 }) orelse
        return null;

    return .{ .end = closed + 1, .value = value };
}

fn named_leaf(context: *const Context, range: TokenRange, first: u32) ?Leaf {
    assert(first >= range.start);
    assert(first < range.end);

    const text = context.text(context.tokens[first]);

    if (std.mem.eql(u8, text, true_word)) {
        return .{ .end = first + 1, .value = .{ .boolean = true } };
    }

    if (std.mem.eql(u8, text, false_word)) {
        return .{ .end = first + 1, .value = .{ .boolean = false } };
    }

    var previous: ?u32 = null;
    var last = first;

    for (0..qualifier_depth_max) |_| {
        const next = significant_in(context, .{ .end = range.end, .start = last + 1 }) orelse break;
        const token = context.tokens[next];

        if (token.kind == .block_start) {
            if (!std.ascii.isUpper(context.text(context.tokens[last])[0])) return null;
            return braced_leaf(context, range, next);
        }

        if (!token.is_punctuation(.dot)) break;
        if (token.length != 1) break;

        const member = significant_in(context, .{ .end = range.end, .start = next + 1 }) orelse
            return null;

        if (context.tokens[member].kind != .identifier) return null;

        previous = last;
        last = member;
    }

    const holder = previous orelse return null;
    if (!std.ascii.isUpper(context.text(context.tokens[holder])[0])) return null;
    return .{ .end = last + 1, .value = .{ .tag = context.text(context.tokens[last]) } };
}

fn initialised_tag(context: *const Context, range: TokenRange) ?Value {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const dot = significant_in(context, range) orelse return null;
    if (!context.tokens[dot].is_punctuation(.dot)) return null;
    if (context.tokens[dot].length != 1) return null;

    const name = significant_in(context, .{
        .end = range.end,
        .start = dot + 1,
    }) orelse return null;

    if (context.tokens[name].kind != .identifier) return null;

    const assigned = significant_in(context, .{
        .end = range.end,
        .start = name + 1,
    }) orelse return null;

    assert(assigned > name);

    if (!context.tokens[assigned].is_punctuation(.assign)) return null;
    return .{ .tag = context.text(context.tokens[name]) };
}

fn ends_the_operand(context: *const Context, range: TokenRange) bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const next = significant_in(context, range) orelse return true;
    const token = context.tokens[next];

    if (token.kind == .block_end) return true;
    if (token.is_punctuation(.comma)) return true;
    if (std.mem.eql(u8, context.text(token), else_word)) return true;
    return token.is_punctuation(.semicolon);
}

fn arm_matching(context: *const Context, graph: *const Graph, value: *const Value) ?u32 {
    assert(graph.count > 0);
    assert(graph.count <= arm_count_max);
    if (value.* == .tag) assert(value.tag.len > 0);

    var has_unknown = false;

    for (graph.arms[0..graph.count], 0..) |arm, position| {
        if (graph.fallback) |fallback| {
            if (fallback == position) continue;
        }

        const arrow = arrow_in(context, arm) orelse return null;
        const start = skip_inline(context, .{ .end = arrow, .start = arm.start });

        switch (arm_matches(context, .{ .end = arrow, .start = start }, value)) {
            .matched => return @intCast(position),
            .missed => {},
            .unknown => has_unknown = true,
        }
    }

    if (has_unknown) return null;
    return graph.fallback;
}

fn skip_inline(context: *const Context, range: TokenRange) u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const first = significant_in(context, range) orelse return range.start;
    if (!std.mem.eql(u8, context.text(context.tokens[first]), inline_word)) return range.start;

    const after = first + 1;

    assert(after > range.start);
    assert(after <= range.end);

    return after;
}

fn arm_matches(context: *const Context, items: TokenRange, value: *const Value) ArmMatch {
    assert(items.start <= items.end);
    assert(items.end <= context.tokens.len);
    if (value.* == .tag) assert(value.tag.len > 0);

    var cursor = items.start;
    var has_unknown = false;

    for (items.start..items.end + 1) |_| {
        if (cursor >= items.end) break;

        const split = next_comma(context, .{ .end = items.end, .start = cursor });
        const item_end = split orelse items.end;
        const item: TokenRange = .{ .end = item_end, .start = cursor };

        if (significant_in(context, item) != null) {
            switch (item_matches(context, item, value)) {
                .matched => return .matched,
                .missed => {},
                .unknown => has_unknown = true,
            }
        }

        cursor = if (split) |comma| comma + 1 else items.end;
    }

    return if (has_unknown) .unknown else .missed;
}

fn item_matches(context: *const Context, item: TokenRange, value: *const Value) ArmMatch {
    assert(item.start < item.end);
    assert(item.end <= context.tokens.len);
    if (value.* == .tag) assert(value.tag.len > 0);

    if (range_separator(context, item)) |dots| {
        const low_integer = switch (operand_at(context, .{ .end = dots, .start = item.start })) {
            .known => |held| switch (held) {
                .integer => |number| number,
                else => return .unknown,
            },
            .unknown => return .unknown,
        };

        const high_integer = switch (operand_at(context, .{ .end = item.end, .start = dots + 1 })) {
            .known => |held| switch (held) {
                .integer => |number| number,
                else => return .unknown,
            },
            .unknown => return .unknown,
        };

        if (value.* != .integer) return .missed;
        if (value.integer < low_integer) return .missed;
        if (value.integer > high_integer) return .missed;
        return .matched;
    }

    return switch (operand_at(context, item)) {
        .known => |held| if (held.equal(value)) .matched else .missed,
        .unknown => .unknown,
    };
}

fn next_comma(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_punctuation(.comma)) return @intCast(index);
    }

    return null;
}

fn range_separator(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, index| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (!token.is_punctuation(.dot)) continue;
        if (std.mem.eql(u8, context.text(token), range_dots)) return @intCast(index);
    }

    return null;
}

fn significant_in(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    for (context.tokens[range.start..range.end], range.start..) |token, index| {
        if (Token.is_significant(token.kind)) return @intCast(index);
    }

    return null;
}
