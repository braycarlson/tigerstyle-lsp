const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("../control.zig");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Category = scylla.View.Category;
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const NestingLevels = @import("../nesting_levels.zig");
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

const Child = struct {
    header: ?u32,
    index: u32,

    fn of(context: *const Context, view: View) Child {
        assert(view.index() < context.front.node_count());

        return .{ .header = significant_header(context, view), .index = view.index() };
    }
};

const Outward = union(enum) {
    held: View,
    standing: NestingLevels.Standing,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use only very simple, explicit control flow for clarity.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 1: \"Restrict all code to very simple control flow " ++
                "constructs [...].\"",
        },
    },
    .code = "TS008",
    .default_on = true,
    .description = "A block nests at most four levels inside its function, so control flow " ++
        "stays readable without a map.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "nesting-depth",
    .severity = .warning,
    .summary = "Control flow must not nest deeper than `nesting_depth_max`",
    .url = "",
};

const control_parents = [_]Category{
    .block,
    .branch,
    .except,
    .function,
    .lambda,
    .loop,
    .match,
    .@"try",
};

const capture_length_max: u32 = 16;
const chain_depth_max: u32 = 64;
const defer_words = [_][]const u8{ "defer", "errdefer" };
const handler_parents = [_]Category{ .branch, .except, .loop, .match, .@"try" };
const nesting_categories = [_]Category{ .block, .branch, .except, .loop, .match, .@"try" };
const zig_operator_words = [_][]const u8{ "and", "or", "orelse" };
const orelse_word = "orelse";
const position_none: u32 = std.math.maxInt(u32);

pub fn run(context: *const Context, sink: *Sink) void {
    const allowed = context.settings.thresholds.nesting_depth_max;
    var cursors: [nesting_categories.len]u32 = @splat(0);

    assert(context.nesting_levels.?.describes(context.front));

    for (0..context.front.node_count()) |_| {
        const index = nesting_next(context, &cursors) orelse break;
        const view = context.view(index);

        assert(listed(&nesting_categories, view.category()));

        if (!nests(context, view)) continue;
        if (continues_a_chain(context, view)) continue;

        const depth = nesting_of(context, view) orelse continue;
        if (depth <= allowed) continue;

        assert(depth > 1);

        sink.report_formatted(
            marker_modified(context, view),
            "the branch nests {d} levels deep, over the {d} level limit",
            .{ depth, allowed },
        );
    }
}

fn nesting_next(context: *const Context, cursors: *[nesting_categories.len]u32) ?u32 {
    var found: u32 = position_none;
    var chosen: usize = 0;

    for (nesting_categories, cursors, 0..) |category, cursor, slot| {
        const positions = context.front.nodes_of(category);
        if (cursor == positions.len) continue;
        if (positions[cursor] > found) continue;

        found = positions[cursor];
        chosen = slot;
    }

    if (found == position_none) return null;

    assert(found < context.front.node_count());

    cursors[chosen] += 1;

    assert(cursors[chosen] <= context.front.nodes_of(nesting_categories[chosen]).len);

    return found;
}

fn listed(categories: []const Category, category: Category) bool {
    assert(categories.len > 0);

    const found = std.mem.findScalar(Category, categories, category);

    if (found) |index| assert(categories[index] == category);

    return found != null;
}

fn marker_modified(context: *const Context, view: View) Span {
    assert(view.span().end() <= context.source.len);

    if (handler_keyword(context, view)) |keyword| return context.tokens[keyword].span();

    const header = shape.header_of(context, view) orelse return view.span();
    const first = context.pairs.modifier_start(context.source, .{
        .index = header,
        .skip_count_max = support.modifier_count_max,
    });

    assert(first <= header);
    assert(context.tokens[first].end() <= context.source.len);

    return context.tokens[past_the_operator(context, .{ .first = first, .header = header })].span();
}

fn past_the_operator(context: *const Context, options: struct { first: u32, header: u32 }) u32 {
    assert(options.first <= options.header);
    assert(options.header < context.tokens.len);

    if (context.front.language != .zig) return options.first;

    var start = options.first;

    for (options.first..options.header) |position| {
        const text = context.text(context.tokens[position]);
        if (scan.word_in(&zig_operator_words, text)) start = @intCast(position + 1);
    }

    assert(start <= options.header);

    return start;
}

fn nests(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    const category = view.category();

    if (category == .branch) {
        if (view.is_an_arm()) return false;
        if (is_ternary(view)) return false;
        return counts_as_control(context, view);
    }

    if (category == .loop) return counts_as_control(context, view);
    if (category == .match) return stands_as_control(context, view);
    if (category == .@"try") return Frame.of(context, view) != null;

    const handles = category == .block or category == .except;
    if (!handles) return false;
    if (handler_keyword(context, view) != null) return true;

    const header = shape.header_of(context, view) orelse return false;

    assert(header < context.tokens.len);

    if (holds_its_header_in_a_child(context, view, header)) return false;
    if (shares_its_parents_header(context, view, header)) return false;

    return names_a_nesting_word(context, header);
}

fn is_ternary(view: View) bool {
    assert(view.category() == .branch);

    const ternary = switch (view) {
        .javascript => |held| held.kind() == .ternary_expression,
        .go, .odin, .python, .rust, .zig => false,
    };

    if (ternary) assert(view == .javascript);

    return ternary;
}

fn names_a_nesting_word(context: *const Context, header: u32) bool {
    assert(header < context.tokens.len);

    const limit: u32 = @intCast(context.tokens.len);
    var cursor = header;

    for (0..support.modifier_count_max) |_| {
        const token = context.tokens[cursor];
        const word = context.text(token);
        if (scan.word_listed(context.conventions.nesting_words, word)) return true;
        if (!token.is_keyword(.other)) return false;

        cursor = stream.significant_next(
            context.tokens,
            .{ .from = cursor + 1, .until = limit },
        ) orelse return false;
    }

    assert(cursor < limit);

    return false;
}

fn handler_keyword(context: *const Context, view: View) ?u32 {
    assert(view.span().end() <= context.source.len);

    if (view.category() != .block) return null;
    if (!is_braced_block(context, view)) return null;
    if (holds_nothing(context, view)) return null;

    const start = context.lexer_index_from(view.span().offset);
    if (start >= context.tokens.len) return null;

    var keyword = stream.significant_previous(context.tokens, start) orelse return null;

    if (control.captures(context, keyword)) {
        const opened = capture_open(context, keyword) orelse return null;
        keyword = stream.significant_previous(context.tokens, opened) orelse return null;
    }

    const token = context.tokens[keyword];
    const handles = token.is_keyword(.except) or is_orelse(context, token);
    if (!handles) return null;

    const parent = view.parent() orelse return null;
    if (parent.span().offset >= token.offset) return null;

    assert(keyword < start);

    return keyword;
}

fn holds_nothing(context: *const Context, block: View) bool {
    assert(block.category() == .block);
    assert(block.span().end() <= context.source.len);

    const open = context.lexer_index_from(block.span().offset);
    const end = context.lexer_index_from(block.span().end());

    for (open..end) |position| {
        switch (context.tokens[position].kind) {
            .block_end, .block_start, .comment, .newline => {},
            else => return false,
        }
    }

    return true;
}

fn capture_open(context: *const Context, close: u32) ?u32 {
    assert(close < context.tokens.len);
    assert(control.captures(context, close));

    const floor = close -| capture_length_max;

    for (0..close - floor) |step| {
        const cursor = close - 1 - @as(u32, @intCast(step));
        if (!control.captures(context, cursor)) continue;

        assert(cursor < close);

        return cursor;
    }

    return null;
}

fn is_orelse(context: *const Context, token: Token) bool {
    if (!token.is_keyword(.other)) return false;

    const text = context.text(token);

    assert(text.len > 0);
    assert(token.kind == .keyword);

    return std.mem.eql(u8, text, orelse_word);
}

fn shares_its_parents_header(context: *const Context, view: View, header: u32) bool {
    assert(view.span().end() <= context.source.len);
    assert(header < context.tokens.len);

    const parent = view.parent() orelse return false;
    const held = shape.header_of(context, parent) orelse return false;

    assert(parent.index() < view.index());

    if (held != header) return false;
    return !holds_its_header_in_a_child(context, parent, held);
}

fn holds_its_header_in_a_child(context: *const Context, view: View, header: u32) bool {
    assert(view.span().end() <= context.source.len);
    assert(header < context.tokens.len);

    var children = view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return false;

        assert(child.index() > view.index());

        if (context.lexer_index_from(child.span().offset) == header) return true;
    }

    return false;
}

fn stands_as_control(context: *const Context, view: View) bool {
    if (Frame.of(context, view) != null) return true;
    if (has_braced_block_child(context, view)) return true;

    const header = shape.header_of(context, view) orelse return false;

    assert(header < context.tokens.len);

    if (context.tokens[header].kind != .keyword) {
        if (!is_labeled_loop(context, header)) return false;
    }

    const parent = control_parent_of(view) orelse return false;

    assert(parent.index() < view.index());

    if (is_defer_parent(context, parent)) return true;
    return listed(&control_parents, parent.category());
}

fn control_parent_of(view: View) ?View {
    assert(view.index() < view.node_count());

    var current = view.parent() orelse return null;

    for (0..chain_depth_max) |_| {
        if (current != .javascript) break;
        if (current.javascript.kind() != .labeled_statement) break;

        current = current.parent() orelse return null;
    }

    assert(current.index() < view.index());

    return current;
}

fn is_braced_block(context: *const Context, view: View) bool {
    assert(view.category() == .block);
    assert(view.span().end() <= context.source.len);

    if (context.front.language != .zig) return true;

    return switch (view.zig.kind()) {
        .@"comptime", .@"nosuspend", .@"suspend" => {
            const child = view.child_first() orelse return false;

            return child.zig.kind() == .block;
        },
        else => true,
    };
}

fn has_braced_block_child(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);
    assert(view.index() < view.node_count());

    var children = view.children_of(.block);

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (is_braced_block(context, child)) return true;
    }

    return false;
}

fn chain_has_braced_block(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);
    assert(view.index() < view.node_count());

    var current = view;

    for (0..chain_depth_max) |_| {
        if (Frame.of(context, current) != null) return true;
        if (has_braced_block_child(context, current)) return true;
        if (current.category() != .branch) return false;

        const next = else_if_child(context, current) orelse return false;

        assert(next.index() > current.index());

        current = next;
    }

    return false;
}

fn else_if_child(context: *const Context, branch: View) ?View {
    assert(branch.category() == .branch);
    assert(branch.span().end() <= context.source.len);

    var children = branch.children_of(.branch);

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (continues_a_chain(context, child)) return child;
    }

    return null;
}

fn is_labeled_loop(context: *const Context, header: u32) bool {
    assert(header < context.tokens.len);

    if (context.tokens[header].kind != .identifier) return false;
    if (header + 2 >= context.tokens.len) return false;
    if (!context.tokens[header + 1].is_punctuation(.colon)) return false;

    const next = control.significant_after(context, header + 2) orelse return false;

    return context.tokens[next].kind == .keyword;
}

fn is_defer_parent(context: *const Context, parent: View) bool {
    assert(parent.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const header = shape.header_of(context, parent) orelse return false;
    const token = context.tokens[header];
    if (token.kind != .keyword) return false;
    return scan.word_in(&defer_words, context.text(token));
}

fn counts_as_control(context: *const Context, view: View) bool {
    assert(view.category() == .branch or view.category() == .loop);
    assert(view.span().end() <= context.source.len);

    if (chain_has_braced_block(context, view)) return true;
    if (!stands_as_control(context, view)) return false;
    return !stands_as_a_value(context, view);
}

fn stands_as_a_value(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const nesting = context.nesting_levels.?;
    const walk_max = view.index() + 1;
    var standing: NestingLevels.Standing = .unknown;
    var walked = view;

    for (0..walk_max) |_| {
        standing = nesting.standing_of(walked.index());
        if (standing != .unknown) break;

        switch (outward_of(context, walked)) {
            .held => |outer| walked = outer,
            .standing => |found| {
                standing = found;

                break;
            },
        }
    }

    assert(standing != .unknown);

    var marked = view;

    for (0..walk_max) |_| {
        if (nesting.standing_of(marked.index()) != .unknown) break;

        nesting.stand(marked.index(), standing);

        switch (outward_of(context, marked)) {
            .held => |outer| marked = outer,
            .standing => break,
        }
    }

    return standing == .value;
}

fn outward_of(context: *const Context, held: View) Outward {
    assert(held == .zig);
    assert(held.index() < context.front.node_count());

    const parent = held.parent() orelse return .{ .standing = .statement };

    assert(parent.index() < held.index());

    if (parent.is_an_arm()) {
        const outer = parent.parent() orelse return .{ .standing = .statement };

        return .{ .held = outer };
    }

    if (is_defer_parent(context, parent)) return .{ .standing = .statement };

    const category = parent.category();

    switch (category) {
        .branch, .loop => {
            if (!in_zig_branch_or_loop_body(&.{ .child = held, .parent = parent })) {
                return .{ .standing = .value };
            }

            return .{ .held = parent };
        },
        .match, .@"try" => return .{ .standing = .value },
        else => {},
    }

    if (!listed(&control_parents, category)) return .{ .standing = .value };

    const unbraced_wrapper = (category == .block and !is_braced_block(context, parent)) or
        (category == .except and Frame.of(context, parent) == null);

    if (!unbraced_wrapper) return .{ .standing = .statement };
    return .{ .held = parent };
}

fn in_zig_branch_or_loop_body(options: *const struct { child: View, parent: View }) bool {
    assert(options.parent == .zig);
    assert(options.child == .zig);
    assert(options.parent.index() < options.child.index());

    const statement = options.parent.zig.as_statement() orelse return false;

    if (statement.body()) |body| {
        if (body.node == options.child.zig.node) return true;
    }

    if (statement.else_branch()) |alternate| {
        if (alternate.node == options.child.zig.node) return true;
    }

    return false;
}

fn continues_a_chain(context: *const Context, view: View) bool {
    if (view.category() != .branch) return false;

    const header = shape.header_of(context, view) orelse return false;

    assert(header < context.tokens.len);

    if (context.tokens[header].is_keyword(.branch_else)) return true;

    const previous = stream.significant_previous(context.tokens, header) orelse return false;

    assert(previous < header);

    if (context.tokens[previous].is_keyword(.branch_else)) return true;
    if (!control.captures(context, previous)) return false;

    const opened = capture_open(context, previous) orelse return false;
    const before = stream.significant_previous(context.tokens, opened) orelse return false;

    return context.tokens[before].is_keyword(.branch_else);
}

fn nesting_of(context: *const Context, view: View) ?u32 {
    assert(view.span().end() <= context.source.len);
    assert(listed(&nesting_categories, view.category()));

    const nearest = holder_of(context, view) orelse return null;
    const level = holder_settle(context, nearest);

    assert(nearest.index() < view.index());

    if (level.resets) return 1;
    if (!level.grounded) return null;

    const child: Child = .of(context, view);

    const depth = 1 + levels_above(context, nearest, child, .{
        .chained = false,
        .handled = view.category() == .block or view.category() == .except,
    });

    assert(depth <= view.index() + 1);

    return depth;
}

fn holder_of(context: *const Context, view: View) ?View {
    assert(view.index() < context.front.node_count());

    var ancestors = view.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const held = ancestors.next() orelse return null;

        assert(held.index() < view.index());

        if (!held.is_an_arm()) return held;
        if (may_reset_the_count(context, held)) return held;
    }

    return null;
}

fn holder_settle(context: *const Context, nearest: View) *const NestingLevels.Level {
    assert(nearest.index() < context.front.node_count());

    const nesting = context.nesting_levels.?;
    const walk_max = nearest.index() + 1;
    var above: ?View = nearest;
    var pending: ?u32 = null;

    for (0..walk_max) |_| {
        const held = above orelse break;
        if (nesting.at(held.index()) != null) break;

        nesting.link(held.index(), pending);
        pending = held.index();
        above = holder_of(context, held);
    }

    for (0..walk_max) |_| {
        const index = pending orelse break;
        const held = context.view(index);

        pending = nesting.below(index);
        nesting.settle(index, &level_of(context, held, above));
        above = held;
    }

    assert(pending == null);

    return nesting.at(nearest.index()).?;
}

fn level_of(context: *const Context, view: View, above: ?View) NestingLevels.Level {
    assert(view.index() < context.front.node_count());
    if (above) |held| assert(held.index() < view.index());

    const grounded = if (above) |held| holds_a_count(context, held) else false;

    var level: NestingLevels.Level = .{
        .chains = false,
        .counts = false,
        .grounded = grounded,
        .header = null,
        .outer = @splat(0),
        .resets = resets_the_count(context, view, grounded),
    };

    const outer = above orelse return level;
    if (level.resets) return level;
    if (!level.grounded) return level;

    const child: Child = .of(context, view);

    level.chains = continues_a_chain(context, view);
    level.counts = nests(context, view);
    level.header = child.header;

    for (&level.outer, 0..) |*added, position| {
        added.* = levels_above(context, outer, child, .of(@intCast(position)));
    }

    return level;
}

fn holds_a_count(context: *const Context, view: View) bool {
    assert(view.index() < context.front.node_count());

    const level = context.nesting_levels.?.at(view.index()).?;

    return level.grounded or level.resets;
}

fn levels_above(
    context: *const Context,
    held: View,
    child: Child,
    state: NestingLevels.State,
) u32 {
    assert(held.index() < child.index);

    const level = context.nesting_levels.?.at(held.index()).?;
    if (level.resets) return 0;

    assert(level.grounded);

    const category = held.category();
    const handles = category == .block or category == .except;

    const counted = level.counts and switch (category) {
        .branch, .loop => !state.chained,
        .@"try" => !state.handled,
        else => true,
    };

    const chained = switch (category) {
        .branch => level.chains,
        .loop => false,
        else => state.chained,
    };

    const header_shared = level.header != null and level.header == child.header;
    const carried = !level.counts and
        (header_shared or opens_a_python_try_body(context, held, child.index));

    const next: NestingLevels.State = .{
        .chained = chained,
        .handled = if (carried) state.handled else level.counts and handles,
    };

    const levels = @intFromBool(counted) + level.outer[next.index()];

    assert(levels <= held.index() + 1);

    return levels;
}

fn may_reset_the_count(context: *const Context, view: View) bool {
    assert(view.index() < context.front.node_count());

    return switch (view.category()) {
        .block => opens_a_scope(context, view),
        .function, .lambda => true,
        else => false,
    };
}

fn resets_the_count(context: *const Context, view: View, grounded: bool) bool {
    assert(view.index() < context.front.node_count());

    if (!may_reset_the_count(context, view)) return false;
    if (view.category() != .lambda) return true;

    return switch (view) {
        .go, .odin, .rust => !grounded,
        .javascript => true,
        .python, .zig => false,
    };
}

fn opens_a_python_try_body(context: *const Context, held: View, child_index: u32) bool {
    assert(held.span().end() <= context.source.len);
    assert(child_index < held.node_count());

    if (context.front.language != .python) return false;
    if (held.python.kind() != .block) return false;

    const parent = held.parent() orelse return false;
    if (parent.category() != .@"try") return false;

    const first = held.child_first() orelse return false;
    return first.index() == child_index;
}

fn significant_header(context: *const Context, view: View) ?u32 {
    assert(view.span().end() <= context.source.len);

    const header = shape.header_of(context, view) orelse return null;

    return control.significant_after(context, header);
}

fn opens_a_scope(context: *const Context, view: View) bool {
    if (view.category() != .block) return false;

    if (view == .javascript) {
        if (view.javascript.kind() == .class_static_block) return true;
    }

    if (!is_braced_block(context, view)) return false;

    const parent = view.parent();

    if (parent) |above| assert(above.index() < view.index());

    const held = if (parent) |above| listed(&handler_parents, above.category()) else false;

    if (held) {
        if (follows_a_condition(context, view)) return false;
    }

    const frame = Frame.of(context, view) orelse return false;

    assert(frame.header < context.tokens.len);

    return support.opens_with_a_word(context, frame, context.conventions.scope_words);
}

fn follows_a_condition(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    const header = shape.header_of(context, view) orelse return false;
    const previous = stream.significant_previous(context.tokens, header) orelse return false;

    assert(previous < header);
    assert(header < context.tokens.len);

    const token = context.tokens[previous];
    if (token.is_punctuation(.paren_close)) return true;
    return token.is_keyword(.branch_else);
}

test "a view that opens past the last token reports nothing" {
    try testing.expect_quiet(@This(), .javascript, "##?");
}

test "a switch operand does not add a level per branch" {
    const source = "fn f() void {\n    switch (pick(Action, .{\n" ++
        ".a = if (ready) 2 else 0,\n        .b = if (ready) 4 else 0,\n" ++
        "})) {\n        else => {},\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a format literal is not a branch body" {
    const source = "fn f() void {\n    if (ready) try writer.print(\"{s}\", .{\n" ++
        "name,\n    });\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "deep nesting is reported at the first level over" {
    const source = "fn deep() {\n    if a {\n        if b {\n            if c {\n" ++
        "if d {\n                    if e {\n                    }\n" ++
        "}\n            }\n        }\n    }\n}\n";

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "5 levels") != null);
}

test "a python with block adds a level" {
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    try source.appendSlice(gpa, "def deep(a):\n");

    for (1..6) |depth| {
        try source.appendNTimes(gpa, ' ', depth * 4);
        try source.appendSlice(gpa, "with a:\n");
    }

    try source.appendSlice(gpa, "                        pass\n");

    var findings = try testing.analyze(@This(), .python, source.items);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a python with beside another with is a sibling rather than a level" {
    const siblings = "def run(self):\n    for combinator in combinators:\n" ++
        "        for operator, function in operators:\n" ++
        "            with self.subTest(combinator=combinator):\n" ++
        "                with self.assertRaises(TypeError):\n                    function(1)\n" ++
        "                with self.assertRaises(TypeError):\n                    function(2)\n" ++
        "                if ready:\n                    function(3)\n";

    const deeper = "def run(self):\n    for combinator in combinators:\n" ++
        "        for operator, function in operators:\n" ++
        "            with self.subTest(combinator=combinator):\n" ++
        "                with self.assertRaises(TypeError):\n                    function(1)\n" ++
        "                with self.assertRaises(TypeError):\n" ++
        "                    with deeper:\n                        function(2)\n";

    try testing.expect_quiet(@This(), .python, siblings);

    var findings = try testing.analyze(@This(), .python, deeper);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a zig labelled block does not reset the count" {
    const source = "fn deep() void {\n    if (a) {\n        if (b) {\n            blk: {\n" ++
        "if (c) {\n                    if (d) {\n                        if (e) " ++
        "{}\n                    }\n                }\n            }\n        }\n" ++
        "}\n}\n";

    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
}

test "a zig catch block opens a level" {
    const statement = "fn f(a: bool) void {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                foo() catch |err| {\n" ++
        "                    if (a) {\n                        use(err);\n" ++
        "                    }\n                };\n            }\n        }\n    }\n}\n";

    const valued = "fn f(a: bool) void {\n    if (a) {\n        if (a) {\n            if (a) {\n" ++
        "                const w = foo() catch |err| blk: {\n                    if (a) {\n" ++
        "                        break :blk 1;\n                    }\n" ++
        "                    break :blk 2;\n                };\n                use(w);\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_anchors(@This(), .zig, statement, &.{.{ 6, 21 }});
    try testing.expect_anchors(@This(), .zig, valued, &.{.{ 6, 21 }});
}

test "a zig catch block past the limit is anchored at the catch" {
    const source = "fn f(a: bool) void {\n    if (a) {\n        if (a) {\n            if (a) {\n" ++
        "                if (a) {\n                    foo() catch |err| {\n" ++
        "                        use(err);\n                    };\n                }\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 6, 27 }});
}

test "a zig catch block that holds nothing opens no level" {
    const source = "fn f(a: bool) void {\n    if (a) {\n        if (a) {\n            if (a) {\n" ++
        "                if (a) {\n                    foo() catch {};\n" ++
        "                    foo() catch |err| switch (err) {};\n" ++
        "                    foo() catch {\n                        // ignored\n" ++
        "                    };\n                    foo() catch {\n" ++
        "                        return;\n                    };\n                }\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 7, 39 }, .{ 11, 27 } });
}

test "a zig orelse block opens a level" {
    const source = "fn f(a: bool, x: u32) void {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                _ = g() orelse {\n" ++
        "                    if (x > 3) {\n                        if (x > 4) return;\n" ++
        "                    }\n                    return;\n                };\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 6, 21 }, .{ 7, 25 } });
}

test "a zig value if whose body is a labeled block opens a level" {
    const source = "fn f(a: bool) void {\n    if (a) {\n        if (a) {\n            if (a) {\n" ++
        "                const v = if (a) blk: {\n                    if (a) {\n" ++
        "                        break :blk 1;\n                    }\n" ++
        "                    break :blk 2;\n                } else 2;\n                use(v);\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 6, 21 }});
}

test "a python async with opens a level" {
    const source = "async def aw(a):\n    async with a:\n        while a:\n            if a:\n" ++
        "                if a:\n                    if a:\n                        pass\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 6, 21 }});
}

test "a python with that opens a try body counts beside the try" {
    const opened = "def g(items):\n    for x in items:\n        if x:\n            try:\n" ++
        "                with open(x) as h:\n                    if h:\n" ++
        "                        pass\n            except E:\n                pass\n";

    const later = "def g(items):\n    for x in items:\n        if x:\n            try:\n" ++
        "                work()\n                with open(x) as h:\n                    if h:\n" ++
        "                        pass\n            except E:\n                pass\n";

    try testing.expect_quiet(@This(), .python, opened);
    try testing.expect_anchors(@This(), .python, later, &.{.{ 7, 21 }});
}

test "a value switch opens a level through its braced arms" {
    const switched = "fn f(a: bool, op: u8) u8 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    const r = switch (op) {\n" ++
        "                        1 => 2,\n                        else => 3,\n" ++
        "                    };\n                    return r;\n" ++
        "                }\n            }\n        }\n    }\n    return 0;\n}\n";

    const returned = "fn f(a: bool, op: u8) u8 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    return switch (op) {\n" ++
        "                        1 => 2,\n                        else => 3,\n" ++
        "                    };\n                }\n            }\n        }\n" ++
        "    }\n    return 0;\n}\n";

    const matched = "fn f(a: bool, op: u8) -> u8 {\n    if a {\n        if a {\n" ++
        "            if a {\n                if a {\n" ++
        "                    let r = match op {\n" ++
        "                        1 => 2,\n                        _ => 3,\n" ++
        "                    };\n                    return r;\n" ++
        "                }\n            }\n        }\n    }\n    0\n}\n";

    try testing.expect_anchors(@This(), .zig, switched, &.{.{ 6, 31 }});
    try testing.expect_anchors(@This(), .zig, returned, &.{.{ 6, 28 }});
    try testing.expect_anchors(@This(), .rust, matched, &.{.{ 6, 29 }});
}

test "a braceless if that stands as the value of an arm or an if is no level" {
    const armed = "fn f(a: bool, b: u8, op: u8) u8 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    const r = switch (op) {\n" ++
        "                        1 => if (b > 2) 2 else 3,\n" ++
        "                        else => 4,\n                    };\n" ++
        "                    return r;\n                }\n            }\n" ++
        "        }\n    }\n    return 0;\n}\n";

    const nested = "fn f(a: bool, b: u8) u8 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    const r = if (b > 1) if (b > 2) 1 else 2 else 3;\n" ++
        "                    return r;\n                }\n            }\n" ++
        "        }\n    }\n    return 0;\n}\n";

    const chained = "fn f(a: bool, m: u8, op: u8) u8 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                const r: u8 = if (m == 0)\n" ++
        "                    op\n                else if (m == 1) switch (op) {\n" ++
        "                    1 => 2,\n                    else => 3,\n" ++
        "                } else 4;\n                return r;\n            }\n" ++
        "        }\n    }\n    return 0;\n}\n";

    try testing.expect_anchors(@This(), .zig, armed, &.{.{ 6, 31 }});
    try testing.expect_quiet(@This(), .zig, nested);
    try testing.expect_quiet(@This(), .zig, chained);
}

test "a braceless if in a statement arm or carrying a block opens a level" {
    const statement = "fn f(a: bool, b: u8, op: u8) u8 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    switch (op) {\n" ++
        "                        1 => if (b > 2) work(b) else work(op),\n" ++
        "                        else => {},\n                    }\n" ++
        "                }\n            }\n        }\n    }\n    return 0;\n}\n" ++
        "fn work(value: u8) void {\n    _ = value;\n}\n";

    const blocked = "fn f(a: bool, b: u8, op: u8) u8 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    const r = switch (op) {\n" ++
        "                        1 => if (b > 2) blk: {\n" ++
        "                            break :blk 2;\n" ++
        "                        } else 3,\n                        else => 4,\n" ++
        "                    };\n                    return r;\n" ++
        "                }\n            }\n        }\n    }\n    return 0;\n}\n";

    try testing.expect_anchors(@This(), .zig, statement, &.{ .{ 6, 21 }, .{ 7, 30 } });
    try testing.expect_anchors(@This(), .zig, blocked, &.{ .{ 6, 31 }, .{ 7, 30 } });
}

test "a zig braceless value if after catch, try, or comptime opens no level" {
    const caught = "fn f(a: bool, b: bool) !usize {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    const size = read() catch |err| if (b) 0 else return err;\n" ++
        "                    return size;\n                }\n            }\n        }\n" ++
        "    }\n    return 0;\n}\n";

    const tried = "fn f(a: bool, b: bool) !usize {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    return try if (b) read() else read();\n" ++
        "                }\n            }\n        }\n    }\n    return 0;\n}\n";

    const compiled = "fn f(a: bool) usize {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    return comptime if (@sizeOf(usize) == 8) 1 else 2;\n" ++
        "                }\n            }\n        }\n    }\n    return 0;\n}\n";

    try testing.expect_quiet(@This(), .zig, caught);
    try testing.expect_quiet(@This(), .zig, tried);
    try testing.expect_quiet(@This(), .zig, compiled);
}

test "a zig braceless statement after defer or in a labeled loop opens a level" {
    const deferred = "fn f(a: bool, b: bool, items: []const u8) void {\n    if (a) {\n" ++
        "        if (a) {\n            if (a) {\n                if (a) {\n" ++
        "                    defer if (b) use(1);\n" ++
        "                    defer for (items) |item| use(item);\n" ++
        "                }\n            }\n        }\n    }\n}\n";

    const labeled = "fn f(a: bool, items: []const u8) void {\n    if (a) {\n" ++
        "        if (a) {\n            if (a) {\n" ++
        "                outer: for (items) |item| if (item == 1) break :outer;\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_anchors(@This(), .zig, deferred, &.{ .{ 6, 21 }, .{ 7, 21 } });
    try testing.expect_anchors(@This(), .zig, labeled, &.{.{ 5, 43 }});
}

test "a zig comptime block opening its enclosing block still resets nesting" {
    const source = "fn f(a: bool) void {\n    if (a) {\n        if (a) {\n" ++
        "            comptime {\n                if (a) {\n                    if (a) {\n" ++
        "                        if (a) {\n                            use(0);\n" ++
        "                        }\n                    }\n                }\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a python with after a leading comment in a try still counts beside the try" {
    const source = "def g(items):\n    for x in items:\n        if x:\n            try:\n" ++
        "                # open the handle\n                with open(x) as h:\n" ++
        "                    if h:\n                        pass\n            except E:\n" ++
        "                pass\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a zig comptime expression is not a comptime block" {
    const quiet = "fn f(a: bool, b: u32) u32 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    const size = if (comptime known(8)) 1 else 2;\n" ++
        "                    const arm = if (a) comptime known(8) else b;\n" ++
        "                    const opt = find(1) orelse comptime known(8);\n" ++
        "                    const err = read() catch comptime known(8);\n" ++
        "                    return size + arm + opt + err;\n                }\n" ++
        "            }\n        }\n    }\n    return 0;\n}\n";

    const switched = "fn f(a: bool, mode: u8) u32 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    const size = comptime switch (mode) {\n" ++
        "                        1 => 2,\n                        else => 3,\n" ++
        "                    };\n                    return size;\n                }\n" ++
        "            }\n        }\n    }\n    return 0;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, switched, &.{.{ 6, 34 }});
}

test "a zig else capture if and loop else if continue their chain" {
    const capture = "fn f(a: bool) void {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (read()) |value| {\n" ++
        "                    use(value);\n" ++
        "                } else |err| if (@intFromError(err) != 0) {\n" ++
        "                    use(0);\n                }\n            }\n        }\n    }\n}\n";

    const looped = "fn f(a: bool, b: bool, items: []const u8) void {\n    while (a) {\n" ++
        "        while (b) {\n            for (items) |item| {\n" ++
        "                use(item);\n            } else if (b) {\n" ++
        "                if (a) {\n                    use(1);\n                }\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, capture);
    try testing.expect_quiet(@This(), .zig, looped);
}

test "a zig value if chain with a block in a later arm opens a level once" {
    const middle = "fn f(a: bool, b: bool) u32 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    const size = if (a) 1 else if (b) blk: {\n" ++
        "                        break :blk 2;\n                    } else 3;\n" ++
        "                    return size;\n                }\n            }\n" ++
        "        }\n    }\n    return 0;\n}\n";

    const tail = "fn f(a: bool, b: bool) u32 {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (a) {\n" ++
        "                    const size = if (a) 1 else if (b) 2 else blk: {\n" ++
        "                        break :blk 3;\n                    };\n" ++
        "                    return size;\n                }\n            }\n" ++
        "        }\n    }\n    return 0;\n}\n";

    try testing.expect_anchors(@This(), .zig, middle, &.{.{ 6, 34 }});
    try testing.expect_anchors(@This(), .zig, tail, &.{.{ 6, 34 }});
}

test "a python with opening a try else block adds a level past the try" {
    const source = "def f(a):\n    if a:\n        if a:\n            try:\n" ++
        "                work()\n            except E:\n                pass\n" ++
        "            else:\n                with a:\n                    if a:\n" ++
        "                        if a:\n                            work()\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 10, 21 }, .{ 11, 25 } });
}

test "a zig braceless value if in a branch or loop header opens no level" {
    const if_header = "fn f(a: bool, b: bool) void {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                if (if (a) b else a) {\n" ++
        "                    use(1);\n                }\n            }\n        }\n    }\n}\n";

    const while_header = "fn f(a: bool, b: bool) void {\n    if (a) {\n        if (a) {\n" ++
        "            if (a) {\n                while (if (a) b else a) {\n" ++
        "                    break;\n                }\n            }\n        }\n    }\n}\n";

    const for_header = "fn f(a: bool, s: []const u8, t: []const u8) void {\n    if (a) {\n" ++
        "        if (a) {\n            if (a) {\n" ++
        "                for (if (a) s else t) |item| {\n" ++
        "                    use(item);\n                }\n            }\n        }\n    }\n}\n";

    const switch_in_if = "fn f(a: bool, b: bool, op: u8) void {\n    if (a) {\n" ++
        "        if (a) {\n            if (a) {\n" ++
        "                if (switch (op) {\n" ++
        "                    1 => if (a) b else a,\n" ++
        "                    else => false,\n" ++
        "                }) {\n                    use(1);\n                }\n" ++
        "            }\n        }\n    }\n}\n";

    const switch_operand = "fn f(a: bool, x: u8, y: u8) void {\n    if (a) {\n" ++
        "        if (a) {\n            if (a) {\n" ++
        "                switch (if (a) x else y) {\n" ++
        "                    else => {},\n                }\n            }\n        }\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, if_header);
    try testing.expect_quiet(@This(), .zig, while_header);
    try testing.expect_quiet(@This(), .zig, for_header);
    try testing.expect_anchors(@This(), .zig, switch_in_if, &.{.{ 5, 21 }});
    try testing.expect_quiet(@This(), .zig, switch_operand);
}

test "javascript arrow functions reset nesting depth and count their own body" {
    const inside = "function walk(items) {\n    if (items) {\n        if (items.length > 0) {\n" ++
        "            items.forEach((item) => {\n                if (item) {\n" ++
        "                    if (item.done) {\n                        if (item.value) {\n" ++
        "                            return item.value;\n                        }\n" ++
        "                    }\n                }\n            });\n        }\n    }\n}\n";

    const top_level = "const walk = (items) => {\n    if (items) {\n" ++
        "        if (items.length > 0) {\n            for (const item of items) {\n" ++
        "                if (item) {\n                    if (item.done) {\n" ++
        "                        return item.value;\n                    }\n" ++
        "                }\n            }\n        }\n    }\n};\n";

    try testing.expect_quiet(@This(), .javascript, inside);
    try testing.expect_anchors(@This(), .javascript, top_level, &.{.{ 6, 21 }});
}

test "javascript ternaries opening with a keyword do not open a nesting level" {
    const source = "function label(value) {\n    if (value) {\n        if (value.kind) {\n" ++
        "            if (value.name) {\n                if (value.size) {\n" ++
        "                    return value.flag ? \"flag\" : typeof value.size === \"number\"" ++
        " ? \"number\" : \"other\";\n                }\n            }\n        }\n    }\n" ++
        "    return \"none\";\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "javascript labelled loops without braces open a nesting level" {
    const source = "function scan(rows) {\n    if (rows) {\n        if (rows.length > 0) {\n" ++
        "            outer: for (const row of rows)\n" ++
        "                for (const cell of row) {\n                    if (cell) {\n" ++
        "                        if (cell.done) continue outer;\n" ++
        "                    }\n                }\n        }\n    }\n}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{ .{ 6, 21 }, .{ 7, 25 } });
}

test "go, rust, and odin lambdas count through their enclosing function" {
    const go_nested = "package p\n\nfunc run(a bool, xs []int) {\n\tif a {\n" ++
        "\t\tfor range xs {\n\t\t\tfor a {\n\t\t\t\tfunc() {\n" ++
        "\t\t\t\t\tif a {\n\t\t\t\t\t\tif a {}\n\t\t\t\t\t}\n" ++
        "\t\t\t\t}()\n\t\t\t}\n\t\t}\n\t}\n}\n";

    const rust_nested = "fn run(a: bool, xs: &[u32]) {\n    if a {\n        for _ in xs {\n" ++
        "            while a {\n                xs.iter().for_each(|_| {\n" ++
        "                    if a {\n                        if a {}\n" ++
        "                    }\n                });\n            }\n        }\n    }\n}\n";

    const odin_nested = "package p\n\nrun :: proc(a: bool, xs: []int) {\n    if a {\n" ++
        "        for _ in xs {\n            for a {\n                g := proc(b: bool) {\n" ++
        "                    if b {\n                        if b {}\n" ++
        "                    }\n                }\n                g(a)\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_anchors(@This(), .go, go_nested, &.{.{ 9, 7 }});
    try testing.expect_anchors(@This(), .rust, rust_nested, &.{.{ 7, 25 }});
    try testing.expect_anchors(@This(), .odin, odin_nested, &.{.{ 9, 25 }});
}

test "a go, rust, or odin lambda that no function encloses counts its own body" {
    const go_literals =
        \\package p
        \\
        \\var deep = func(a bool) {
        \\    if a {
        \\        for a {
        \\            switch {
        \\            case a:
        \\                if a {
        \\                    if a {
        \\                    }
        \\                }
        \\            }
        \\        }
        \\    }
        \\}
        \\
        \\var listed = map[string]func(bool){
        \\    "a": func(a bool) {
        \\        if a {
        \\            if a {
        \\                run(func(b bool) {
        \\                    if b {
        \\                        if b {
        \\                            if b {
        \\                            }
        \\                        }
        \\                    }
        \\                })
        \\            }
        \\        }
        \\    },
        \\}
        \\
    ;

    const rust_closures =
        \\const F: fn(bool) = |a| {
        \\    if a {
        \\        if a {
        \\            if a {
        \\                if a {
        \\                    if a {}
        \\                }
        \\            }
        \\        }
        \\    }
        \\};
        \\
        \\static LAZY: LazyLock<u32> = LazyLock::new(|| {
        \\    if a {
        \\        while a {
        \\            match a {
        \\                true => {
        \\                    if a {}
        \\                }
        \\                false => {
        \\                    if a {
        \\                        if a {}
        \\                    }
        \\                }
        \\            }
        \\        }
        \\    }
        \\
        \\    1
        \\});
        \\
    ;

    const odin_literals =
        \\package p
        \\
        \\when ODIN_OS == .Linux {
        \\    chosen := proc(a: bool) {
        \\        if a {
        \\            if a {
        \\                if a {
        \\                    if a {}
        \\                }
        \\            }
        \\        }
        \\    }
        \\}
        \\
        \\list := [1]proc(a: bool){
        \\    proc(a: bool) {
        \\        if a {
        \\            if a {
        \\                if a {
        \\                    if a {
        \\                        if a {}
        \\                    }
        \\                }
        \\            }
        \\        }
        \\    },
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .go, go_literals, &.{ .{ 9, 21 }, .{ 24, 29 } });
    try testing.expect_anchors(@This(), .rust, rust_closures, &.{ .{ 6, 21 }, .{ 22, 25 } });
    try testing.expect_anchors(@This(), .odin, odin_literals, &.{.{ 21, 25 }});
}

test "javascript class static blocks reset nesting depth and count their own body" {
    const nested = "export function outer(a, xs) {\n    if (a) {\n" ++
        "        for (const x of xs) {\n            while (a) {\n" ++
        "                class K {\n                    static {\n" ++
        "                        if (a) {\n                            if (x) {}\n" ++
        "                        }\n                    }\n                }\n" ++
        "            }\n        }\n    }\n}\n";

    const deep_static = "class K {\n    static {\n        if (a) {\n            if (b) {\n" ++
        "                if (c) {\n                    if (d) {\n" ++
        "                        if (e) {}\n                    }\n                }\n" ++
        "            }\n        }\n    }\n}\n";

    try testing.expect_quiet(@This(), .javascript, nested);
    try testing.expect_quiet(@This(), .typescript, nested);
    try testing.expect_anchors(@This(), .javascript, deep_static, &.{.{ 7, 25 }});
    try testing.expect_anchors(@This(), .typescript, deep_static, &.{.{ 7, 25 }});
}

test "a zig handler that opens a level is anchored at its own first token" {
    const cases = [_]struct { column: u32, value: []const u8 }{
        .{ .column = 37, .value = "find(1) orelse switch (a) {" },
        .{ .column = 42, .value = "fail(1) catch |err| switch (err) {" },
        .{ .column = 22, .value = "switch (a) {" },
    };

    for (cases) |case| {
        const gpa = std.testing.allocator;

        const source = try gpa.print(
            "fn run(a: bool) !u32 {{\n" ++
                "    if (a) {{\n        if (a) {{\n            if (a) {{\n" ++
                "                if (a) {{\n" ++
                "        const size = {s}\n                        else => 3,\n" ++
                "                    }};\n                    use(size);\n" ++
                "                }}\n            }}\n        }}\n    }}\n    return 0;\n}}\n",
            .{case.value},
        );

        defer gpa.free(source);

        errdefer std.debug.print("{s}", .{source});

        try testing.expect_anchors(@This(), .zig, source, &.{.{ 6, case.column }});
    }
}

const Nested = struct {
    frames: []const Wrapper,
    language: scylla.Language,
    leaf: []const u8,
    wrappers: []const Wrapper,

    const Wrapper = struct {
        close: []const u8,
        open: []const u8,
    };
};

const nested_depth: u32 = 14;
const nested_rounds: u32 = 24;

const nested_samples = [_]Nested{
    .{
        .frames = &.{
            .{ .close = "}\n", .open = "package a\n\nfunc f() {\n" },
            .{ .close = "}\n", .open = "package a\n\nvar f = func() {\n" },
            .{ .close = "}}\n", .open = "package a\n\nvar f = []func(){func() {\n" },
        },
        .language = .go,
        .leaf = "g()",
        .wrappers = &.{
            .{ .close = "}", .open = "if a {" },
            .{ .close = "}", .open = "if a {\n    g()\n} else if b {" },
            .{ .close = "}", .open = "if a {\n    g()\n} else {" },
            .{ .close = "}", .open = "for {" },
            .{ .close = "}", .open = "for i := range a {" },
            .{ .close = "}", .open = "switch a {\ncase 1:" },
            .{ .close = "}", .open = "select {\ncase <-a:" },
            .{ .close = "}()", .open = "func() {" },
            .{ .close = "}()", .open = "defer func() {" },
            .{ .close = "}", .open = "{" },
        },
    },
    .{
        .frames = &.{
            .{ .close = "}\n", .open = "function f() {\n" },
            .{ .close = "};\n", .open = "const f = () => {\n" },
        },
        .language = .javascript,
        .leaf = "g(a ? () => { if (a) { g(); } } : b);",
        .wrappers = &.{
            .{ .close = "}", .open = "if (a) {" },
            .{ .close = "}", .open = "if (a) {\n    g();\n} else if (b) {" },
            .{ .close = "}", .open = "if (a) {\n    g();\n} else {" },
            .{ .close = "}", .open = "for (;;) {" },
            .{ .close = "}", .open = "l_#: for (const c of a) {" },
            .{ .close = "} while (a);", .open = "do {" },
            .{ .close = "}", .open = "while (a) {" },
            .{ .close = "}\n}", .open = "switch (a) {\ncase 1: {" },
            .{ .close = "} catch (e) {\n    g();\n}", .open = "try {" },
            .{ .close = "}", .open = "try {\n    g();\n} catch (e) {" },
            .{ .close = "}", .open = "try {\n    g();\n} finally {" },
            .{ .close = "});", .open = "g(() => {" },
            .{ .close = "}", .open = "function h_#() {" },
            .{ .close = "}\n}", .open = "class C_# {\nstatic {" },
            .{ .close = "}", .open = "{" },
        },
    },
    .{
        .frames = &.{
            .{ .close = "}\n", .open = "package a\n\nf :: proc() {\n" },
            .{ .close = "}\n", .open = "package a\n\nf := proc() {\n" },
            .{ .close = "}\n}\n", .open = "package a\n\nwhen a {\nf := proc() {\n" },
        },
        .language = .odin,
        .leaf = "g()",
        .wrappers = &.{
            .{ .close = "}", .open = "if a {" },
            .{ .close = "}", .open = "if a {\n    g()\n} else if b {" },
            .{ .close = "}", .open = "if a {\n    g()\n} else {" },
            .{ .close = "}", .open = "when a {" },
            .{ .close = "}", .open = "for {" },
            .{ .close = "}", .open = "for c in a {" },
            .{ .close = "}", .open = "switch a {\ncase 1:" },
            .{ .close = "}", .open = "defer {" },
            .{ .close = "}", .open = "h_# :: proc() {" },
            .{ .close = "}", .open = "{" },
        },
    },
    .{
        .frames = &.{.{ .close = "", .open = "def f():\n" }},
        .language = .python,
        .leaf = "g()",
        .wrappers = &.{
            .{ .close = "", .open = "if a:" },
            .{ .close = "", .open = "if a:\n    g()\nelif b:" },
            .{ .close = "", .open = "if a:\n    g()\nelse:" },
            .{ .close = "else:\n    g()", .open = "for c in a:" },
            .{ .close = "", .open = "while a:" },
            .{ .close = "", .open = "with a:" },
            .{ .close = "", .open = "with a:\n    g()\nwith b:" },
            .{ .close = "except E:\n    g()", .open = "try:" },
            .{ .close = "", .open = "try:\n    g()\nexcept E:" },
            .{ .close = "", .open = "try:\n    g()\nfinally:" },
            .{ .close = "finally:\n    g()", .open = "try:\n    g()\nexcept E:" },
            .{ .close = "", .open = "match a:\n    case 1:\n        g()\nif b:" },
            .{ .close = "", .open = "def h_#():" },
            .{ .close = "", .open = "class C_#:" },
        },
    },
    .{
        .frames = &.{
            .{ .close = "}\n", .open = "fn f() {\n" },
            .{ .close = "};\n", .open = "const F: fn() = || {\n" },
            .{ .close = "});\n", .open = "static F: T = T::new(|| {\n" },
        },
        .language = .rust,
        .leaf = "g();",
        .wrappers = &.{
            .{ .close = "}", .open = "if a {" },
            .{ .close = "}", .open = "if let Some(c) = a {" },
            .{ .close = "}", .open = "if a {\n    g();\n} else if b {" },
            .{ .close = "}", .open = "if a {\n    g();\n} else {" },
            .{ .close = "}", .open = "'l_#: loop {" },
            .{ .close = "}", .open = "while a {" },
            .{ .close = "}", .open = "for c in a {" },
            .{ .close = "}\n}", .open = "match a {\n_ => {" },
            .{ .close = "}", .open = "unsafe {" },
            .{ .close = "};", .open = "let c = || {" },
            .{ .close = "};", .open = "let Some(c) = a else {" },
            .{ .close = "}", .open = "fn h_#() {" },
            .{ .close = "}", .open = "{" },
        },
    },
    .{
        .frames = &.{.{ .close = "}\n", .open = "fn f() void {\n" }},
        .language = .zig,
        .leaf = "_ = if (a) b else if (c) d else while (e) break g else h;",
        .wrappers = &.{
            .{ .close = "}", .open = "if (a) {" },
            .{ .close = "}", .open = "if (a) {\n    g();\n} else if (b) |c| {" },
            .{ .close = "}", .open = "if (a) {\n    g();\n} else |c| {" },
            .{ .close = "}", .open = "if (a) for (b) |c| {" },
            .{ .close = "}", .open = "if (a) if (b) {" },
            .{ .close = "};", .open = "const v_# = if (a) b else l_#: {" },
            .{ .close = "}", .open = "l_#: while (a) : (b += 1) {" },
            .{ .close = "}", .open = "for (a, 0..) |b, c| {" },
            .{ .close = "},\nelse => {},\n}", .open = "switch (a) {\n1 => {" },
            .{ .close = "},\nelse => {},\n}", .open = "switch (a) {\n1 => if (b) {" },
            .{ .close = "};", .open = "g() catch |err| {" },
            .{ .close = "};", .open = "g() orelse {" },
            .{ .close = "}", .open = "defer {" },
            .{ .close = "}", .open = "errdefer |err| {" },
            .{ .close = "}", .open = "comptime {" },
            .{ .close = "}", .open = "nosuspend {" },
            .{ .close = "}\n};", .open = "const T_# = struct {\nfn h() void {" },
            .{ .close = "}", .open = "l_#: {" },
        },
    },
};

test "a nesting count agrees with a walk over every ancestor" {
    var random: std.Random.DefaultPrng = .init(std.testing.random_seed);

    for (&nested_samples) |*sample| {
        for (0..nested_rounds) |_| try nested_agrees(sample, random.random());
    }
}

fn nested_agrees(sample: *const Nested, random: std.Random) !void {
    const gpa = std.testing.allocator;
    const source = try nested_source(gpa, sample, random);
    defer gpa.free(source);

    var fixture: testing.Fixture = undefined;

    try fixture.init(sample.language, source);
    defer fixture.deinit();

    const context = &fixture.context;
    var counted: u32 = 0;

    for (0..context.front.node_count()) |index| {
        const view = context.front.view(@intCast(index)) orelse continue;
        const may_stand_as_a_value = view.category() == .branch or view.category() == .loop;

        if (may_stand_as_a_value) {
            errdefer std.debug.print("{s}\n", .{source});

            const expected = stands_as_a_value_linear(context, view);

            try std.testing.expectEqual(expected, stands_as_a_value(context, view));
        }

        if (!listed(&nesting_categories, view.category())) continue;

        errdefer std.debug.print("{s}\n", .{source});

        try std.testing.expectEqual(
            nesting_of_linear(context, view),
            nesting_of(context, view),
        );

        counted += 1;
    }

    try std.testing.expect(counted >= nested_depth / 2);
}

fn nested_source(gpa: std.mem.Allocator, sample: *const Nested, random: std.Random) ![]u8 {
    assert(sample.frames.len > 0);
    assert(sample.wrappers.len > 0);

    const frame = &sample.frames[random.uintLessThan(u32, @intCast(sample.frames.len))];
    var chosen: [nested_depth]*const Nested.Wrapper = undefined;
    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, frame.open);

    for (&chosen, 1..) |*held, depth| {
        held.* = &sample.wrappers[random.uintLessThan(u32, @intCast(sample.wrappers.len))];

        try nested_append(gpa, &source, held.*.open, @intCast(depth));
    }

    try nested_append(gpa, &source, sample.leaf, nested_depth + 1);

    for (0..nested_depth) |step| {
        const depth: u32 = @intCast(nested_depth - step);

        try nested_append(gpa, &source, chosen[depth - 1].close, depth);
    }

    try source.appendSlice(gpa, frame.close);

    return source.toOwnedSlice(gpa);
}

fn nested_append(
    gpa: std.mem.Allocator,
    source: *std.ArrayList(u8),
    text: []const u8,
    depth: u32,
) !void {
    assert(depth > 0);
    assert(depth <= nested_depth + 1);
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return;

    var lines = std.mem.splitScalar(u8, text, '\n');

    for (0..text.len + 1) |_| {
        const line = lines.next() orelse break;

        try source.appendNTimes(gpa, ' ', depth * 4);

        for (line) |byte| {
            const written = if (byte == '#') 'a' + @as(u8, @intCast(depth)) else byte;

            try source.append(gpa, written);
        }

        try source.append(gpa, '\n');
    }
}

fn nesting_of_linear(context: *const Context, view: View) ?u32 {
    assert(view.span().end() <= context.source.len);

    var depth: u32 = 1;
    var chained = false;
    var handled = view.category() == .block or view.category() == .except;
    var header_previous = significant_header(context, view);
    var index_previous = view.index();
    var ancestors = view.ancestors();
    var lambda_outermost: ?u32 = null;
    const depth_max = ancestors.remaining + 1;

    assert(listed(&nesting_categories, view.category()));

    for (0..depth_max) |_| {
        const held = ancestors.next() orelse return lambda_outermost;
        const category = held.category();

        assert(held.index() < view.index());
        assert(depth <= depth_max);

        const returns = category == .function or (category == .lambda and held == .javascript);
        if (returns) return depth;
        if (category == .lambda) lambda_outermost = depth;
        if (opens_a_scope(context, held)) return depth;
        if (held.is_an_arm()) continue;

        const counts = nests(context, held);

        switch (category) {
            .branch => {
                if (!chained) {
                    if (counts) depth += 1;
                }

                chained = continues_a_chain(context, held);
            },
            .loop => {
                if (!chained) {
                    if (counts) depth += 1;
                }

                chained = false;
            },
            .@"try" => {
                if (!handled) {
                    if (counts) depth += 1;
                }
            },
            else => {
                if (counts) depth += 1;
            },
        }

        const handles = category == .block or category == .except;
        const header = significant_header(context, held);
        const header_shared = header != null and header == header_previous;
        const python_try_first = opens_a_python_try_body(context, held, index_previous);
        const carried = (header_shared or python_try_first) and !counts;

        if (!carried) handled = counts and handles;

        header_previous = header;
        index_previous = held.index();
    }

    return null;
}

fn stands_as_a_value_linear(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const walk_max = view.ancestors().remaining;
    var held = view;

    for (0..walk_max) |_| {
        const parent = held.parent() orelse return false;

        assert(parent.index() < held.index());

        if (parent.is_an_arm()) {
            held = parent.parent() orelse return false;

            continue;
        }

        if (is_defer_parent(context, parent)) return false;

        const category = parent.category();
        if (category == .@"try") return true;
        if (category == .match) return true;
        if (!listed(&control_parents, category)) return true;

        switch (category) {
            .branch, .loop => {
                if (!in_zig_branch_or_loop_body(&.{ .child = held, .parent = parent })) return true;

                held = parent;

                continue;
            },
            else => {},
        }

        const unbraced_wrapper = (category == .block and !is_braced_block(context, parent)) or
            (category == .except and Frame.of(context, parent) == null);
        if (!unbraced_wrapper) return false;

        held = parent;
    }

    return false;
}
