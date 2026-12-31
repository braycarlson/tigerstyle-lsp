const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const control = @import("../control.zig");
const javascript_loops = @import("bounded_loops_javascript.zig");
const labeled_switch = @import("../labeled_switch.zig");
const literal_values = @import("literal_values.zig");
const loop_bounds = @import("loop_bounds.zig");
const odin_iterators = @import("../odin_iterators.zig");
const odin_loops = @import("odin_loops.zig");
const odin_packages = @import("../odin_packages.zig");
const scan = scylla.scan;
const step_amounts = @import("step_amounts.zig");
const stream = scylla.stream;
const support = @import("../support.zig");
const Category = scylla.View.Category;
const Channels = @import("channels.zig");
pub const ComparisonOp = literal_values.Operator;
const ConstantValue = literal_values.Value;
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const Language = scylla.Language;
const NameLists = @import("../name_lists.zig");
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const StepAmount = step_amounts.Amount;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;

const Verdict = union(enum) {
    bounded,
    called,
    channel,
    endless,
    unbounded,
    unreassigned: []const u8,
};

pub const Arm = struct {
    exits: bool,
    extra: ?TokenRange = null,
    range: TokenRange,
};

pub const ArmList = struct {
    after: u32 = 0,
    count: u32 = 0,
    exhaustive: bool = false,
    falls_through: bool = false,
    items: [arm_count_max]Arm = undefined,
    tail: ?TokenRange = null,

    pub fn add(list: *ArmList, arm: Arm) bool {
        assert(list.count <= arm_count_max);
        assert(arm.range.start <= arm.range.end);

        if (list.count == arm_count_max) return false;

        list.items[list.count] = arm;
        list.count += 1;

        return true;
    }

    fn continuing_count(list: *const ArmList) u32 {
        assert(list.count <= arm_count_max);

        var count: u32 = 0;

        for (list.items[0..list.count]) |arm| {
            if (!arm.exits) count += 1;
        }

        assert(count <= list.count);

        return count;
    }
};

pub const AssignSite = struct {
    cursor: u32,
    loop: Loop,
    range: TokenRange,

    pub fn before(site: *const AssignSite) TokenRange {
        assert(site.cursor >= site.range.start);
        assert(site.cursor < site.range.end);

        return .{ .end = site.cursor, .start = site.range.start };
    }
};

pub const BodyState = struct {
    all_steps: StepList = .{},
    containers: PathList = .{},
    continue_first: u32 = 0,
    cursors: CursorList = .{},
    growing_containers: PathList = .{},
    receivers: PathList = .{},
    resets: PathList = .{},
    shrinking_containers: PathList = .{},
    steps: StepList = .{},
    written_once: PathList = .{},
    written_twice: PathList = .{},

    pub fn record_write(state: *BodyState, path: *const Path) void {
        assert(path.count > 0);
        assert(state.written_once.count <= step_count_max);

        if (state.written_once.contains(path)) {
            state.written_twice.add(path);

            return;
        }

        state.written_once.add(path);
    }
};

pub const BoundKind = enum {
    assertion,
    guard,
};

const BranchPair = struct {
    else_view: ?View,
    then_view: View,
};

pub const ComparisonSplit = struct {
    left: TokenRange,
    operator: ComparisonOp,
    right: TokenRange,
};

const Chain = struct {
    called: bool,
    end: u32,
};

pub const ClockSide = struct {
    elapsed_start: ?TokenRange = null,
    timer: ?Path = null,
};

const CursorList = struct {
    count: u32 = 0,
    items: [step_count_max]CursorUpdate = undefined,

    fn add(list: *CursorList, update: *const CursorUpdate) void {
        assert(update.cursor.count > 0);
        assert(list.count <= step_count_max);

        if (list.count == step_count_max) return;

        list.items[list.count] = update.*;
        list.count += 1;
    }
};

const CursorShift = enum {
    minus_const,
    minus_saturating,
    none,
    plus_const,
};

const CursorUpdate = struct {
    base: TokenRange,
    cursor: Path,
    rhs: TokenRange,
    shift: CursorShift,
};

const GroupCount = struct {
    count: u32,
    cursor: u32,
};

const CompoundSite = struct { cursor: u32, limit: u32, loop: Loop };

pub const Loop = struct {
    body: TokenRange,
    condition: TokenRange,
    index: u32,
};

pub const Path = struct {
    count: u8,
    segments: [path_segment_count_max][]const u8,

    pub fn equal(left: *const Path, right: *const Path) bool {
        assert(left.count > 0);
        assert(right.count > 0);

        if (left.count != right.count) return false;

        for (0..left.count) |index| {
            if (!std.mem.eql(u8, left.segments[index], right.segments[index])) return false;
        }

        return true;
    }

    pub fn starts_with(options: struct { full: *const Path, prefix: *const Path }) bool {
        assert(options.full.count > 0);
        assert(options.prefix.count > 0);

        if (options.prefix.count > options.full.count) return false;

        for (0..options.prefix.count) |index| {
            if (!std.mem.eql(u8, options.full.segments[index], options.prefix.segments[index])) {
                return false;
            }
        }

        return true;
    }
};

pub const PathList = struct {
    count: u32 = 0,
    items: [step_count_max]Path = undefined,

    pub fn add(list: *PathList, path: *const Path) void {
        assert(path.count > 0);
        assert(list.count <= step_count_max);

        if (list.count == step_count_max) return;

        for (list.items[0..list.count]) |*held| {
            if (held.equal(path)) return;
        }

        list.items[list.count] = path.*;
        list.count += 1;
    }

    pub fn contains(list: *const PathList, path: *const Path) bool {
        assert(path.count > 0);
        assert(list.count <= step_count_max);

        for (list.items[0..list.count]) |*held| {
            if (held.equal(path)) return true;
        }

        return false;
    }
};

pub const PathSpan = struct {
    end: u32,
    path: Path,
};

const OdinCalled = struct {
    callee: u32,
    close: u32,
    comma_count: u32,
    loop: u32,
    separator: u32,
    stands_alone: bool,
};

const PointerPhase = enum {
    condition,
    hazard,
    unconditional,
};

pub const Region = struct {
    mutates: bool,
    range: TokenRange,
};

pub const Relation = enum {
    equal,
    greater,
    greater_equal,
    less,
    less_equal,
    not_equal,
};

pub const Search = struct {
    loop: Loop,
    path: *const Path,
};

pub const Site = struct {
    mutates: bool,
    offset: u32,
    range: TokenRange,
    rows_rebind: bool,
};

const Statement = struct {
    anchor: u32,
    category: Category,
    index: u32,
};

pub const StepKind = enum {
    constant,
    pointer,
    variable,

    fn merge(left: *const StepKind, right: StepKind) StepKind {
        if (left.* == .variable) return .variable;
        if (right == .variable) return .variable;
        if (left.* == .pointer) return .pointer;
        if (right == .pointer) return .pointer;
        return .constant;
    }
};

pub const Step = struct {
    kind: StepKind,
    path: Path,
    rising: bool,
    wraps: bool = false,
};

const StepInfo = struct {
    constant: bool,
    rising: bool,
    wraps: bool,
};

const StepList = struct {
    count: u32 = 0,
    items: [step_count_max]Step = undefined,

    pub fn add(list: *StepList, step: *const Step) void {
        assert(step.path.count > 0);
        assert(list.count <= step_count_max);

        for (list.items[0..list.count]) |*held| {
            if (held.rising != step.rising) continue;
            if (!held.path.equal(&step.path)) continue;

            held.kind = held.kind.merge(step.kind);
            held.wraps = held.wraps and step.wraps;

            return;
        }

        if (list.count == step_count_max) return;

        list.items[list.count] = step.*;
        list.count += 1;
    }

    fn intersect(list: *StepList, other: *const StepList) void {
        assert(list.count <= step_count_max);
        assert(other.count <= step_count_max);

        var kept: u32 = 0;

        for (list.items[0..list.count], 0..) |*step, index| {
            const matched = other.find(step) orelse continue;
            const kind = step.kind.merge(matched.kind);

            if (kept != index) list.items[kept] = step.*;

            list.items[kept].kind = kind;
            list.items[kept].wraps = step.wraps or matched.wraps;
            kept += 1;
        }

        list.count = kept;
    }

    fn add_all(list: *StepList, steps: []const Step) void {
        assert(list.count <= step_count_max);
        assert(steps.len <= step_count_max);

        for (steps) |*step| list.add(step);
    }

    fn find(list: *const StepList, step: *const Step) ?Step {
        assert(step.path.count > 0);
        assert(list.count <= step_count_max);

        for (list.items[0..list.count]) |*held| {
            if (held.rising != step.rising) continue;
            if (held.path.equal(&step.path)) return held.*;
        }

        return null;
    }

    fn is_monotonic(list: *const StepList, step: *const Step) bool {
        assert(step.path.count > 0);
        assert(list.count <= step_count_max);

        for (list.items[0..list.count]) |*held| {
            if (held.rising == step.rising) continue;
            if (held.path.equal(&step.path)) return false;
        }

        return true;
    }
};

pub const Target = struct {
    end: u32,
    range: TokenRange,
    start: u32,
};

const TargetItem = struct {
    after: u32,
    declared: bool,
    end: u32,
    start: u32,
};

pub const UnaryStep = struct {
    end: u32,
    rising: bool,
};

const WriteTarget = struct {
    allow_read_method: bool,
    loop: Loop,
    path: *const Path,
};

pub const WritePrefix = union(enum) {
    called,
    matched: struct { cursor: u32, matched: u8 },
    mismatch,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"For example, all loops and all queues must have a fixed upper bound to " ++
                "prevent infinite loops or tail latency spikes. [...] Where a loop cannot " ++
                "terminate (e.g. an event loop), this must be asserted.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 2: \"All loops must have a fixed upper-bound. It must be " ++
                "trivially possible for a checking tool to prove statically that a preset " ++
                "upper-bound on the number of iterations of a loop cannot be exceeded.\"",
        },
    },
    .code = "TS006",
    .default_on = true,
    .description = "A loop carries a fixed upper bound, so a violation surfaces as a crash " ++
        "rather than as a hang.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "bounded-loops",
    .severity = .warning,
    .summary = "A loop must have a provable upper bound",
    .url = "",
};

pub const arm_count_max: u32 = 16;
pub const chain_length_max: u32 = 64;
pub const group_depth_max: u32 = 16;
pub const path_segment_count_max: u8 = 8;
const assertion_prefix_words = [_][]const u8{ "await", "comptime", "try" };
const assign_operators = [_][]const u8{ "&&=", "??=", "||=" };
const async_word = "async";
const block_depth_max: u32 = 4;
const bounding_adapters = [_][]const u8{ "islice", "take", "zip" };
const builtin_mark = '@';
const call_prefix_count_max: u32 = 8;
const capture_length_max: u32 = 16;
const closure_calls_max: u32 = 16;
const conjunct_count_max: u32 = 16;
const conjunct_step_count_max: u32 = 64;
const datetime_module = "datetime";
const deletion_words = [_][]const u8{ "del", "delete" };
const dereference_mark = ".*";
const django_timezone_module = "django.utils.timezone";
const django_utilities_module = "django.utils";
const else_word = "else";
const endless_module = "itertools";
const errdefer_word = "errdefer";
const falling_assigns = [_][]const u8{ "-%=", "-=", "-|=" };
const falling_operators = [_][]const u8{ "-", "-%", "-|" };
const heapq_module = "heapq";
const heapq_pop_functions = [_][]const u8{ "heappop", "heappop_max" };
const int_cast_builtin = "@intCast";
const is_word = "is";
const islice_word = "islice";
const iteration_method = "iter";
const lifetime_quote = "'";
const minus_mark = "-";
const minus_saturating_mark = "-|";
const not_word = "not";
const now_word = "now";
const odin_builtin_calls = [_][]const u8{
    "align_of",
    "cstring",
    "offset_of",
    "pop",
    "pop_front",
    "size_of",
    "string",
    "type_of",
};
const odin_in_word = "in";
const odin_iterator_words = [_][]const u8{
    "next",
    "pop",
    "pop_back",
    "pop_back_safe",
    "pop_front",
    "pop_front_safe",
    "pop_safe",
    "prev",
    "recv",
    "try_recv",
    "walk",
};
const panic_words = [_][]const u8{ "@panic", "panic" };
const path_separator = "::";
const plus_mark = "+";
const postfix_count_max: u32 = 4;
const prefix_words = [_][]const u8{ "await", "try" };
const python_endless_functions = [_][]const u8{ "count", "cycle", "repeat" };

const python_time_clocks = [_][]const u8{
    "monotonic",
    "monotonic_ns",
    "perf_counter",
    "perf_counter_ns",
    "time",
    "time_ns",
};

const raise_words = [_][]const u8{ "raise", "throw" };
const range_mark = "..";
const read_word = "read";
const repeat_word = "repeat";
const rising_assigns = [_][]const u8{ "+%=", "+=", "+|=" };
const rising_operators = [_][]const u8{ "+", "+%", "+|" };
const size_words = [_][]const u8{ "count", "len", "length", "size" };
const statement_prefix_count_max: u32 = 4;
const step_count_max: u32 = 32;
const step_operators = [_][]const u8{ "++", "--" };
const step_words = [_][]const u8{ "+", "-" };
const stdin_word = "stdin";
const strict_operators = [_][]const u8{ "!==", "===", "is" };
const time_module = "time";
const timer_suffix = "_timer";
const timer_word = "timer";
const timestamp_type = "Timestamp";
const timezone_word = "timezone";
const truth_words = [_][]const u8{ "1", "True", "true" };
const type_span_max: u32 = 32;
const unbounded_functions = [_][]const u8{ "from_fn", "repeat", "repeat_with", "successors" };
const unbounded_methods = [_][]const u8{ "cycle", "recv" };
const unbounded_stdin_source = "lines";
const unpacked_span_max: u32 = 64;
const unpacked_target_count_max: u32 = 16;
const unreachable_word = "unreachable";
const unwrap_mark = "?";
const walrus = ":=";
const while_word = "while";
const with_word = "with";
const wrapping_assigns = [_][]const u8{ "-%=", "-|=" };
const wrapping_operators = [_][]const u8{ "-%", "-|" };
const word_length = "len";
const word_next = "next";
const zig_bare_clocks = [_][]const u8{ "microTimestamp", "milliTimestamp", "nanoTimestamp" };

const zig_runtime_builtins = [_][]const u8{
    "@atomicLoad",
    "@atomicRmw",
    "@cVaArg",
    "@call",
    "@cmpxchgStrong",
    "@cmpxchgWeak",
};

const zig_time_clocks = [_][]const u8{
    "microTimestamp",
    "milliTimestamp",
    "nanoTimestamp",
    "timestamp",
};

const zig_timer_methods = [_][]const u8{ "lap", "read" };
const zip_word = "zip";

pub fn run(context: *const Context, sink: *Sink) void {
    var channels: Channels = .init(context);

    for (0..context.tokens.len) |position| {
        const index: u32 = @intCast(position);
        const category = loop_category(context, index) orelse continue;
        const anchor = loop_anchor(context, index);

        assert(anchor <= index);
        assert(context.tokens[anchor].length > 0);

        const statement: Statement = .{ .anchor = anchor, .category = category, .index = index };
        if (asserted_non_terminating(context, statement)) continue;

        const verdict: Verdict = if (category == .match) .unbounded else verdict_of(
            context,
            &channels,
            statement,
        );

        report(sink, anchor_span(context, anchor), &verdict);
    }
}

fn report(sink: *Sink, span: Span, verdict: *const Verdict) void {
    assert(span.length > 0);

    switch (verdict.*) {
        .bounded => {},
        .called => sink.report(
            span,
            "the loop runs until a call says stop; assert or decrement a bound in the body",
        ),
        .channel => sink.report(
            span,
            "the loop iterates a channel, which never ends; bound it with a count or a break",
        ),
        .endless => sink.report(
            span,
            "the loop iterates a source that never ends; bound it with take or a count",
        ),
        .unbounded => sink.report(span, "the loop carries no upper bound; give it a fixed maximum"),
        .unreassigned => |name| {
            assert(name.len > 0);

            sink.report_formatted(
                span,
                "the loop carries no upper bound; {s} is never reassigned in the body",
                .{scan.utf8_or(&.{ .bytes = name, .fallback = "the condition" })},
            );
        },
    }
}

fn loop_category(context: *const Context, index: u32) ?Category {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    if (token.is_keyword(.match)) {
        if (labeled_switch.loops(context, index)) return .match;
        return null;
    }

    const loops = token.is_keyword(.loop) or token.is_keyword(.loop_unbounded);
    if (!loops) return null;
    if (implements_a_trait(context, index)) return null;
    if (control.opens_a_do_loop(context, index)) return null;

    assert(token.kind == .keyword);

    return .loop;
}

fn verdict_of(context: *const Context, channels: *Channels, statement: Statement) Verdict {
    assert(statement.anchor <= statement.index);
    assert(statement.index < context.tokens.len);

    const index = statement.index;
    const condition = loop_condition(context, index);
    const body = loop_body(context, statement);

    const candidate: Verdict = candidate: {
        if (is_unbounded(context, index)) break :candidate .unbounded;
        const ranges = channels.ranged_over(.{ .anchor = statement.anchor, .index = index });
        if (ranges) break :candidate .channel;
        if (iterates_without_end(context, channels, index)) break :candidate .endless;
        if (odin_iterates_a_call(context, index)) break :candidate .called;
        if (iterates(context, index)) return .bounded;
        if (condition.start >= condition.end) return .bounded;
        if (call_range_in(context, condition) != null) break :candidate .called;

        const opened = body orelse return .bounded;
        const loop: Loop = .{ .body = opened, .condition = condition, .index = index };
        const name = unreassigned_condition_name(context, loop) orelse return .bounded;

        assert(name.len > 0);

        break :candidate .{ .unreassigned = name };
    };

    const opened = body orelse return candidate;
    const loop: Loop = .{ .body = opened, .condition = condition, .index = index };
    if (body_bounds(context, loop, candidate == .called)) return .bounded;
    return candidate;
}

fn implements_a_trait(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const first = stream.line_start_of_token(context.tokens, context.source, index);

    assert(first <= index);

    for (context.tokens[first..index]) |token| {
        if (token.is_keyword(.@"struct")) return true;
    }

    return false;
}

fn loop_anchor(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    if (javascript_loops.do_loop_anchor(context, index)) |do_index| {
        return label_start(context, do_index);
    }

    const labelled = label_start(context, index);
    const closed = stream.significant_previous(context.tokens, index) orelse return labelled;
    if (context.tokens[closed].kind != .block_end) return labelled;

    const opened = scylla.Brackets.block_open(context.tokens, closed) orelse return labelled;
    const before = stream.significant_previous(context.tokens, opened) orelse return labelled;
    if (!control.opens_a_do_loop(context, before)) return labelled;

    assert(before < closed);

    return before;
}

fn label_start(context: *const Context, index: u32) u32 {
    assert(index <= context.tokens.len);

    const tokens = context.tokens;
    const labelled = stream.label_start(tokens, context.source, index) orelse return index;

    assert(labelled < index);

    if (labelled == 0) return labelled;

    const quote = labelled - 1;
    if (tokens[quote].end() != tokens[labelled].offset) return labelled;
    if (!std.mem.eql(u8, context.text(tokens[quote]), lifetime_quote)) return labelled;
    if (quote == stream.line_start_of_token(tokens, context.source, quote)) return index;

    assert(quote < labelled);

    return quote;
}

fn anchor_span(context: *const Context, anchor: u32) Span {
    assert(anchor < context.tokens.len);

    const token = context.tokens[anchor];
    if (!std.mem.eql(u8, context.text(token), lifetime_quote)) return token.span();

    const label = context.tokens[anchor + 1];

    assert(label.offset == token.end());
    assert(label.kind == .identifier);

    return .{ .offset = token.offset, .length = label.end() - token.offset };
}

fn asserted_non_terminating(context: *const Context, statement: Statement) bool {
    assert(statement.anchor <= statement.index);
    assert(statement.index < context.tokens.len);

    const assertion = preceding_assertion(context, statement) orelse return false;
    const claimed = support.assert_condition(context, assertion) orelse return false;
    if (claimed.start >= claimed.end) return false;

    const claim = stripped_text(context, claimed);
    if (scan.word_in(&truth_words, claim)) return true;

    const condition = loop_condition(context, statement.index);
    if (condition.start >= condition.end) return false;
    return claims_condition(context, .{ .claimed = claimed, .condition = condition });
}

fn claims_condition(
    context: *const Context,
    options: struct { claimed: TokenRange, condition: TokenRange },
) bool {
    assert(options.claimed.start < options.claimed.end);
    assert(options.condition.start < options.condition.end);

    var claimed_storage: [conjunct_count_max]TokenRange = undefined;
    var wanted_storage: [conjunct_count_max]TokenRange = undefined;
    const claimed = conjuncts_of(context, options.claimed, &claimed_storage);
    const wanted = conjuncts_of(context, options.condition, &wanted_storage);
    if (wanted.len == 0) return false;

    for (wanted) |term| {
        const is_claimed = for (claimed) |held| {
            if (ranges_equal_tokens(context, .{ .left = held, .right = term })) break true;
        } else false;

        if (!is_claimed) return false;
    }

    return true;
}

fn conjuncts_of(
    context: *const Context,
    range: TokenRange,
    out: *[conjunct_count_max]TokenRange,
) []const TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var pending: [conjunct_count_max]TokenRange = undefined;
    var pending_count: u32 = 1;
    var count: u32 = 0;

    pending[0] = range;

    for (0..conjunct_step_count_max) |_| {
        if (pending_count == 0) return out[0..count];

        pending_count -= 1;

        const part = unwrapped_parens(context, pending[pending_count]);
        if (part.start >= part.end) continue;

        const has_or = control.top_level_punctuation(context, part, .bar_double) != null;
        const split = control.top_level_punctuation(context, part, .ampersand_double);
        const is_term = split == null or has_or;

        if (is_term) {
            if (count == out.len) return out[0..0];

            out[count] = part;
            count += 1;

            continue;
        }

        if (pending_count + 2 > conjunct_count_max) return out[0..0];

        pending[pending_count] = .{ .end = part.end, .start = split.? + 1 };
        pending[pending_count + 1] = .{ .end = split.?, .start = part.start };
        pending_count += 2;
    }

    return out[0..0];
}

pub fn unwrapped_parens(context: *const Context, range: TokenRange) TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var current = trimmed_range(context, range);

    for (0..group_depth_max) |_| {
        if (current.start >= current.end) break;
        if (!context.tokens[current.start].is_punctuation(.paren_open)) break;

        const closed = context.pairs.partner_of(current.start) orelse break;
        if (closed + 1 != current.end) break;

        current = trimmed_range(context, .{ .end = closed, .start = current.start + 1 });
    }

    return current;
}

pub fn trimmed_range(context: *const Context, range: TokenRange) TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const first = significant_in_range(context, range) orelse {
        return .{ .end = range.start, .start = range.start };
    };

    var last = range.end;

    for (0..range.end - first) |_| {
        if (Token.is_significant(context.tokens[last - 1].kind)) break;

        last -= 1;
    }

    assert(first < last);

    return .{ .end = last, .start = first };
}

pub fn significant_in_range(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    for (context.tokens[range.start..range.end], range.start..) |token, offset| {
        if (Token.is_significant(token.kind)) return @intCast(offset);
    }

    return null;
}

fn ranges_equal_tokens(
    context: *const Context,
    options: struct { left: TokenRange, right: TokenRange },
) bool {
    assert(options.left.start <= options.left.end);
    assert(options.right.start <= options.right.end);

    var left_cursor = options.left.start;
    var right_cursor = options.right.start;
    const limit = (options.left.end - options.left.start) +
        (options.right.end - options.right.start) + 1;

    for (0..limit) |_| {
        const left_next = significant_in_range(context, .{
            .end = options.left.end,
            .start = left_cursor,
        });

        const right_next = significant_in_range(context, .{
            .end = options.right.end,
            .start = right_cursor,
        });

        const left_index = left_next orelse return right_next == null;
        const right_index = right_next orelse return false;
        const left_text = context.text(context.tokens[left_index]);
        const right_text = context.text(context.tokens[right_index]);
        if (!std.mem.eql(u8, left_text, right_text)) return false;

        left_cursor = left_index + 1;
        right_cursor = right_index + 1;
    }

    return false;
}

fn preceding_assertion(context: *const Context, statement: Statement) ?u32 {
    assert(statement.anchor <= statement.index);
    assert(statement.index < context.tokens.len);

    var found = statement_view(context, statement) orelse return null;
    if (javascript_loops.is_javascript(context)) {
        found = javascript_loops.unwrap_labeled_statement(found);
    }

    const previous = found.sibling_previous() orelse return null;
    const child_last = asserting_statement(context, previous) orelse return null;

    if (!context.is_assertion(child_last)) {
        if (!prefixed_assertion(context, child_last)) return null;
    }

    const assert_index = assertion_token_in(context, child_last) orelse return null;
    if (!statement_runs_assertion(context, child_last, assert_index)) return null;
    return assert_index;
}

fn asserting_statement(context: *const Context, statement: View) ?View {
    assert(statement.index() < statement.node_count());
    assert(statement.span().end() <= context.source.len);

    var current = statement;

    for (0..block_depth_max) |_| {
        switch (current.category()) {
            .branch, .function, .lambda, .loop, .match, .@"return" => return null,
            .block => if (is_labeled_block(context, current)) return null,
            else => return current,
        }

        current = current.child_last() orelse return null;
    }

    return null;
}

fn is_labeled_block(context: *const Context, block: View) bool {
    assert(block.category() == .block);
    assert(block.span().end() <= context.source.len);

    const first = context.significant_from(block.span().offset) orelse return false;
    const token = context.tokens[first];
    return token.kind == .identifier or std.mem.eql(u8, context.text(token), lifetime_quote);
}

fn prefixed_assertion(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    const first = context.significant_from(statement.span().offset) orelse return false;

    assert(first < context.tokens.len);

    return scan.word_in(&assertion_prefix_words, context.text(context.tokens[first]));
}

fn assertion_token_in(context: *const Context, statement: View) ?u32 {
    assert(statement.span().end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.tokens_in(statement.span())) |token| {
        if (token.is_keyword(.assert)) return context.lexer_index_at(token.offset);
        if (token.kind != .identifier) continue;

        const index = context.lexer_index_at(token.offset) orelse continue;
        if (context.calls_an_expectation_alias(index)) return index;
    }

    return null;
}

fn statement_runs_assertion(context: *const Context, statement: View, assert_index: u32) bool {
    assert(statement.span().end() <= context.source.len);
    assert(assert_index < context.tokens.len);

    var first = context.significant_from(statement.span().offset) orelse return false;

    for (0..2) |_| {
        if (first >= assert_index) break;

        const token = context.tokens[first];
        if (token.kind != .keyword) break;
        if (!scan.word_in(&assertion_prefix_words, context.text(token))) break;

        first = context.significant_after(first) orelse return false;
    }

    var head = context.pairs.receiver_start(assert_index);

    for (0..chain_length_max) |_| {
        const separator = context.significant_before(head) orelse break;
        if (!context.is_path_separator(context.tokens[separator])) break;

        const owner = context.significant_before(separator) orelse break;
        if (context.tokens[owner].kind != .identifier) break;

        head = owner;
    }

    return head == first;
}

fn statement_view(context: *const Context, statement: Statement) ?View {
    assert(statement.anchor <= statement.index);
    assert(statement.index < context.tokens.len);

    if (statement.category == .loop) {
        if (javascript_loops.do_loop_view(context, statement.index)) |view| return view;
    }

    const anchored = context.tokens[statement.anchor].offset;
    if (context.view_at(statement.category, anchored)) |view| return view;

    var start = statement.index;

    for (0..statement_prefix_count_max) |_| {
        if (context.view_at(statement.category, context.tokens[start].offset)) |view| return view;

        start = prefix_start(context, start) orelse return null;
    }

    return null;
}

fn prefix_start(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    if (index == 0) return null;

    const before = index - 1;

    assert(before < index);

    if (context.tokens[before].is_keyword(.other)) return before;
    if (!context.tokens[before].is_punctuation(.colon)) return null;
    if (before == 0) return null;

    const label = before - 1;

    assert(label < before);

    if (context.tokens[label].kind != .identifier) return null;
    if (label == 0) return label;
    if (!quoted(context, label)) return label;

    const quote = label - 1;

    assert(quote < label);

    return quote;
}

fn quoted(context: *const Context, label: u32) bool {
    assert(label > 0);
    assert(label < context.tokens.len);

    const quote = context.tokens[label - 1];
    if (quote.end() != context.tokens[label].offset) return false;
    return std.mem.eql(u8, context.text(quote), lifetime_quote);
}

fn stripped_text(context: *const Context, range: TokenRange) []const u8 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const span = stream.span_of_range(
        context.tokens,
        .{ .start = range.start, .until = range.end },
    );

    return scan.stripped_group(context.span_text(span));
}

fn is_unbounded(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.tokens[index].is_keyword(.loop_unbounded)) return true;
    if (clauses_omit_a_condition(context, index)) return true;

    const condition = loop_condition(context, index);

    assert(condition.start <= condition.end);

    if (condition_is_true(context, condition)) return true;
    return ranges_without_end(context, condition);
}

fn clauses_omit_a_condition(context: *const Context, index: u32) bool {
    assert(index <= context.tokens.len);

    const clause = control.clauses(context, index) orelse return false;

    assert(clause.start <= clause.end);
    assert(clause.end <= context.tokens.len);

    return significant_in_range(context, clause) == null;
}

fn condition_is_true(context: *const Context, condition: TokenRange) bool {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    const inner = unwrapped_parens(context, condition);
    if (inner.start >= inner.end) return false;
    if (javascript_loops.is_javascript(context)) {
        return javascript_loops.condition_is_true(context, inner);
    }

    var current = inner;
    var negated = false;

    for (0..group_depth_max) |_| {
        current = unwrapped_parens(context, current);
        if (current.start >= current.end) return false;
        if (!is_logical_negation(context, context.tokens[current.start])) break;

        negated = !negated;
        current = trimmed_range(context, .{ .end = current.end, .start = current.start + 1 });
    }

    const truth = constant_condition_truth(context, current) orelse return false;
    return if (negated) !truth else truth;
}

fn is_logical_negation(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (token.is_punctuation(.bang)) return true;
    if (context.front.language != .python) return false;
    return token.kind == .keyword and std.mem.eql(u8, context.text(token), not_word);
}

fn constant_condition_truth(context: *const Context, range: TokenRange) ?bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (range.start >= range.end) return null;
    if (constant_comparison_truth(context, range)) |compared| return compared;

    const first = context.tokens[range.start];
    const second = significant_in_range(context, .{ .end = range.end, .start = range.start + 1 });

    if (second) |next| {
        if (context.front.language != .python) return null;
        if (significant_in_range(context, .{ .end = range.end, .start = next + 1 }) != null) {
            return null;
        }

        const sign = context.text(first);

        if (!std.mem.eql(u8, sign, plus_mark)) {
            if (!std.mem.eql(u8, sign, minus_mark)) return null;
        }

        if (context.tokens[next].kind != .number) return null;
        return javascript_loops.number_is_nonzero(context.text(context.tokens[next]));
    }

    const text = context.text(first);

    return switch (first.kind) {
        .identifier => literal_identifier_truth(context.front.language, text),
        .number => if (context.front.language == .python)
            javascript_loops.number_is_nonzero(text)
        else if (std.mem.eql(u8, text, "1"))
            true
        else if (std.mem.eql(u8, text, "0"))
            false
        else
            null,
        .string => if (context.front.language == .python)
            python_string_truth(text)
        else
            null,
        else => null,
    };
}

fn literal_identifier_truth(language: Language, text: []const u8) ?bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (language == .python) {
        if (std.mem.eql(u8, text, "True")) return true;
        if (std.mem.eql(u8, text, "False")) return false;
        if (std.mem.eql(u8, text, "None")) return false;
        return null;
    }

    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return null;
}

fn python_string_truth(text: []const u8) ?bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var start: usize = 0;

    for (0..2) |_| {
        if (start >= text.len) return null;

        const byte = text[start];
        if (byte == 'f') return null;
        if (byte == 'F') return null;

        const prefix = byte == 'b' or byte == 'B' or byte == 'r' or byte == 'R' or
            byte == 'u' or byte == 'U';
        if (!prefix) break;

        start += 1;
    }

    const body = text[start..];
    if (body.len < 2) return null;

    const quote = body[0];

    if (quote != '"') {
        if (quote != '\'') return null;
    }

    if (body[body.len - 1] != quote) return null;

    const triple_quoted = body.len >= 6 and body[1] == quote and body[2] == quote;

    if (triple_quoted) {
        if (body[body.len - 2] == quote) {
            if (body[body.len - 3] == quote) return body.len > 6;
        }
    }

    return body.len > 2;
}

pub fn constant_comparison_truth(context: *const Context, range: TokenRange) ?bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const split = split_single_comparison(context, range) orelse return null;
    const left = constant_value(context, split.left) orelse return null;
    const right = constant_value(context, split.right) orelse return null;

    return literal_values.comparison_truth(&.{
        .language = context.front.language,
        .left = left,
        .operator = split.operator,
        .right = right,
        .strict = compares_strictly(context, &split),
    });
}

fn compares_strictly(context: *const Context, split: *const ComparisonSplit) bool {
    assert(split.left.end <= split.right.start);
    assert(split.right.end <= context.tokens.len);

    for (context.tokens[split.left.end..split.right.start]) |token| {
        if (scan.word_in(&strict_operators, context.text(token))) return true;
    }

    return false;
}

fn split_single_comparison(context: *const Context, range: TokenRange) ?ComparisonSplit {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;
    var found: ?struct { end: u32, operator: ComparisonOp, start: u32 } = null;
    var cursor = range.start;

    for (0..range.end - range.start) |_| {
        if (cursor >= range.end) break;

        const token = context.tokens[cursor];

        if (control.opens_a_nesting(context, token)) {
            depth += 1;
            cursor += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;
            cursor += 1;

            continue;
        }

        if (depth > 0) {
            cursor += 1;

            continue;
        }

        if (token.is_punctuation(.ampersand_double)) return null;
        if (token.is_punctuation(.bar_double)) return null;

        if (comparison_operator_at(context, .{ .end = range.end, .index = cursor })) |matched| {
            if (found != null) return null;

            found = .{ .end = matched.end, .operator = matched.operator, .start = cursor };
            cursor = matched.end;

            continue;
        }

        cursor += 1;
    }

    const split = found orelse return null;
    const left = trimmed_range(context, .{ .end = split.start, .start = range.start });
    const right = trimmed_range(context, .{ .end = range.end, .start = split.end });
    if (left.start >= left.end) return null;
    if (right.start >= right.end) return null;
    return .{ .left = left, .operator = split.operator, .right = right };
}

fn comparison_operator_at(
    context: *const Context,
    bounds: struct { end: u32, index: u32 },
) ?struct { end: u32, operator: ComparisonOp } {
    assert(bounds.index < bounds.end);
    assert(bounds.end <= context.tokens.len);

    const token = context.tokens[bounds.index];

    if (token.kind == .punctuation) {
        const operator: ?ComparisonOp = switch (token.kind.punctuation) {
            .equal => .equal,
            .greater => .greater,
            .greater_equal => .greater_equal,
            .less => .less,
            .less_equal => .less_equal,
            .not_equal => .not_equal,
            else => null,
        };

        if (operator) |held| return .{ .end = bounds.index + 1, .operator = held };
    }

    if (context.front.language != .python) return null;
    if (!token.is_keyword(.other)) return null;
    if (!std.mem.eql(u8, context.text(token), is_word)) return null;

    if (significant_in_range(context, .{ .end = bounds.end, .start = bounds.index + 1 })) |next| {
        if (is_logical_negation(context, context.tokens[next])) {
            return .{ .end = next + 1, .operator = .not_equal };
        }
    }

    return .{ .end = bounds.index + 1, .operator = .equal };
}

fn constant_value(context: *const Context, range: TokenRange) ?ConstantValue {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var current = javascript_loops.peel_typescript_expression(context, range);
    if (current.start >= current.end) return null;

    var negated = false;
    var sign: i128 = 1;
    var saw_sign = false;

    for (0..group_depth_max) |_| {
        current = javascript_loops.peel_typescript_expression(context, current);
        if (current.start >= current.end) return null;

        const first = context.tokens[current.start];
        const negates = !saw_sign and is_logical_negation(context, first);

        if (negates) {
            negated = !negated;
            current = trimmed_range(context, .{ .end = current.end, .start = current.start + 1 });

            continue;
        }

        const may_sign = !negated and first.is_punctuation(.other);

        if (may_sign) {
            const text = context.text(first);
            const minus = std.mem.eql(u8, text, minus_mark);
            const signed = minus or std.mem.eql(u8, text, plus_mark);

            if (signed) {
                if (minus) sign = -sign;

                saw_sign = true;
                current = trimmed_range(context, .{
                    .end = current.end,
                    .start = current.start + 1,
                });

                continue;
            }
        }

        break;
    }

    if (current.start >= current.end) return null;

    if (!saw_sign) {
        if (!negated) {
            if (javascript_loops.plain_template_text(context, current)) |inner| {
                return .{ .string = literal_values.Text.template(context.front.language, inner) };
            }
        }
    }

    const rest = TokenRange{ .end = current.end, .start = current.start + 1 };
    if (significant_in_range(context, rest) != null) return null;
    return constant_atom_value(context, current.start, &.{
        .negated = negated,
        .saw_sign = saw_sign,
        .sign = sign,
    });
}

fn constant_atom_value(
    context: *const Context,
    offset: u32,
    prefix: *const struct { negated: bool, saw_sign: bool, sign: i128 },
) ?ConstantValue {
    assert(offset < context.tokens.len);
    assert(prefix.sign == 1 or prefix.sign == -1);

    const token = context.tokens[offset];
    const text = context.text(token);

    if (token.kind == .number) {
        if (prefix.negated) return null;

        const value = literal_values.number(context.front.language, text) orelse return null;
        return if (prefix.sign < 0) literal_values.negated(&value) else value;
    }

    if (prefix.saw_sign) return null;

    if (token.kind == .identifier) {
        if (literal_identifier_truth(context.front.language, text)) |boolean| {
            if (std.mem.eql(u8, text, "None")) {
                if (prefix.negated) return .{ .boolean = true };
                return .null_value;
            }

            return .{ .boolean = if (prefix.negated) !boolean else boolean };
        }

        if (prefix.negated) return null;

        if (std.mem.eql(u8, text, "undefined")) return .undefined_value;
        if (std.mem.eql(u8, text, "null")) return .null_value;
        if (std.mem.eql(u8, text, "nil")) return .null_value;
        return null;
    }

    if (prefix.negated) return null;
    if (token.kind != .string) return null;
    if (control.opens_a_nesting(context, token)) return null;

    const string = literal_values.Text.init(context.front.language, text) orelse return null;
    return .{ .string = string };
}

fn is_constant_operand(context: *const Context, range: TokenRange) bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (constant_value(context, range) != null) return true;

    const current = javascript_loops.peel_typescript_expression(context, range);
    if (current.start >= current.end) return false;

    const first = context.tokens[current.start];
    const rest = TokenRange{ .end = current.end, .start = current.start + 1 };
    const second = significant_in_range(context, rest);

    if (second == null) return first.kind == .number;

    const next = second.?;
    if (significant_in_range(context, .{ .end = current.end, .start = next + 1 }) != null) {
        return false;
    }

    if (first.is_punctuation(.other)) {
        if (context.tokens[next].kind == .number) {
            const sign = context.text(first);

            return std.mem.eql(u8, sign, plus_mark) or std.mem.eql(u8, sign, minus_mark);
        }
    }

    const has_labels = context.front.language == .zig or context.front.language == .odin;

    if (has_labels) {
        if (dots_only(context, first)) {
            if (first.length == 1) return context.tokens[next].kind == .identifier;
        }
    }

    return false;
}

fn ranges_without_end(context: *const Context, condition: TokenRange) bool {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    if (condition.end < condition.start + 2) return false;

    const last = context.tokens[condition.end - 1];
    if (!dots_only(context, last)) return false;

    if (last.length == 1) {
        if (condition.end < condition.start + 3) return false;

        const before = context.tokens[condition.end - 2];
        if (!before.is_punctuation(.dot)) return false;
        if (before.offset + 1 != last.offset) return false;
    }

    for (context.tokens[condition.start..condition.end]) |token| {
        if (token.is_punctuation(.comma)) return false;
    }

    return true;
}

fn iterates_without_end(context: *const Context, channels: *Channels, index: u32) bool {
    assert(index < context.tokens.len);

    const language = context.front.language;
    if (language == .python) return python_iterates_without_end(context, index);
    if (language == .zig) return false;

    const condition = loop_condition(context, index);
    const stop = @min(condition.end, context.tokens.len -| 1);

    assert(condition.end <= context.tokens.len);

    if (stop <= condition.start) return false;

    var endless = false;

    for (context.tokens[condition.start..stop], condition.start..) |token, offset| {
        if (token.kind != .identifier) continue;
        if (!context.tokens[offset + 1].is_punctuation(.paren_open)) continue;

        const name = context.text(token);
        if (scan.word_in(&bounding_adapters, name)) return false;
        if (endless) continue;

        endless = names_an_endless_source(context, @intCast(offset)) or
            reads_stdin_lines(context, condition, name) or
            channels.iterated_by(.{ .index = index, .method = @intCast(offset) });
    }

    return endless;
}

fn python_iterates_without_end(context: *const Context, index: u32) bool {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);

    if (std.mem.eql(u8, context.text(context.tokens[index]), while_word)) return false;

    const condition = loop_condition(context, index);
    const stop = @min(condition.end, context.tokens.len -| 1);
    if (stop <= condition.start) return false;

    var endless = false;

    for (context.tokens[condition.start..stop], condition.start..) |token, offset| {
        if (token.kind != .identifier) continue;
        if (!context.tokens[offset + 1].is_punctuation(.paren_open)) continue;

        const token_index: u32 = @intCast(offset);
        if (is_bare_word(context, token_index, zip_word)) return false;

        if (is_bare_word(context, token_index, iteration_method)) {
            if (context.front.bindings().reference_bound_named(token.span()) == null) {
                if (has_second_argument(context, token_index)) endless = true;
            }

            continue;
        }

        const member = python_import_member(context, token_index, endless_module) orelse continue;
        if (std.mem.eql(u8, member, islice_word)) return false;
        if (endless) continue;
        if (!scan.word_in(&python_endless_functions, member)) continue;

        if (std.mem.eql(u8, member, repeat_word)) {
            if (has_second_argument(context, token_index)) continue;
        }

        endless = true;
    }

    return endless;
}

fn is_bare_word(context: *const Context, index: u32, word: []const u8) bool {
    assert(index < context.tokens.len);
    assert(word.len > 0);

    if (index > 0) {
        if (dots_only(context, context.tokens[index - 1])) return false;
    }

    return std.mem.eql(u8, context.text(context.tokens[index]), word);
}

fn names_an_endless_source(context: *const Context, index: u32) bool {
    assert(context.front.language != .zig);
    assert(index + 1 < context.tokens.len);

    const name = context.text(context.tokens[index]);

    assert(name.len > 0);

    if (scan.word_in(&unbounded_methods, name)) return true;
    if (!scan.word_in(&unbounded_functions, name)) return false;

    if (std.mem.eql(u8, name, repeat_word)) {
        if (has_second_argument(context, index)) return false;
    }

    if (index == 0) return true;
    return !context.tokens[index - 1].is_punctuation(.dot);
}

fn python_import_member(
    context: *const Context,
    index: u32,
    module_name: []const u8,
) ?[]const u8 {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);
    assert(module_name.len > 0);

    if (index > 0) {
        if (dots_only(context, context.tokens[index - 1])) {
            if (index < 2) return null;
            if (context.tokens[index - 2].kind != .identifier) return null;

            if (index >= 3) {
                if (dots_only(context, context.tokens[index - 3])) return null;
            }

            if (!python_imports_module(context, index - 2, module_name)) return null;
            return context.text(context.tokens[index]);
        }
    }

    return python_imports_symbol(context, index, module_name);
}

fn python_imports_module(context: *const Context, qualifier: u32, module_name: []const u8) bool {
    assert(context.front.language == .python);
    assert(qualifier < context.tokens.len);

    const token = context.tokens[qualifier];
    const bindings = context.front.bindings();

    const reference = bindings.reference_bound_named(token.span()) orelse {
        return std.mem.eql(u8, context.text(token), module_name);
    };

    const binding_index = switch (bindings.reference_at(reference).resolution) {
        .bound => |bound| bound,
        else => return false,
    };

    const binding = bindings.at(binding_index);
    if (binding.class != .import) return false;
    if (binding.name.length == 0) return false;
    if (binding.node >= context.front.node_count()) return false;

    const parent = context.view(binding.node).parent() orelse return false;
    if (parent.python.kind() != .import) return false;

    const fact = context.named_import_of(binding_index) orelse return false;
    return std.mem.eql(u8, context.span_text(fact.specifier), module_name);
}

fn python_imports_symbol(context: *const Context, index: u32, module_name: []const u8) ?[]const u8 {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);
    assert(module_name.len > 0);

    const token = context.tokens[index];
    const bindings = context.front.bindings();

    const reference = bindings.reference_bound_named(token.span()) orelse {
        if (has_namespace_import(context, module_name)) return context.text(token);
        return null;
    };

    const binding_index = switch (bindings.reference_at(reference).resolution) {
        .bound => |bound| bound,
        else => return null,
    };

    const binding = bindings.at(binding_index);
    if (binding.class != .import) return null;
    if (binding.name.length == 0) return null;
    if (binding.node >= context.front.node_count()) return null;

    const parent = context.view(binding.node).parent() orelse return null;
    if (parent.python.kind() != .import_from) return null;

    const fact = context.named_import_of(binding_index) orelse return null;
    if (!std.mem.eql(u8, context.span_text(fact.specifier), module_name)) return null;
    return context.span_text(fact.remote);
}

fn has_namespace_import(context: *const Context, module_name: []const u8) bool {
    assert(context.front.language == .python);
    assert(module_name.len > 0);

    var facts = context.facts_named(module_name);

    for (0..context.front.facts().len) |_| {
        const fact = facts.next() orelse return false;
        if (fact.kind != .import_namespace) continue;
        if (std.mem.eql(u8, context.span_text(fact.specifier), module_name)) return true;
    }

    return false;
}

fn has_second_argument(context: *const Context, index: u32) bool {
    assert(index + 1 < context.tokens.len);
    assert(context.tokens[index + 1].is_punctuation(.paren_open));

    const open = index + 1;
    const close = context.pairs.partner_of(open) orelse return false;
    if (close <= open) return false;

    const arguments: TokenRange = .{ .end = close, .start = open + 1 };
    const comma = control.top_level_punctuation(context, arguments, .comma) orelse return false;
    const after = control.significant_after(context, comma + 1) orelse return false;
    return after < close;
}

fn reads_stdin_lines(context: *const Context, condition: TokenRange, name: []const u8) bool {
    assert(condition.end <= context.tokens.len);
    assert(name.len > 0);

    if (!std.mem.eql(u8, name, unbounded_stdin_source)) return false;

    for (context.tokens[condition.start..condition.end]) |token| {
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), stdin_word)) return true;
    }

    return false;
}

pub fn chain_end(context: *const Context, options: struct { end: u32, first: u32 }) u32 {
    assert(options.first < options.end);
    assert(options.end <= context.tokens.len);

    var last = options.first + 1;

    for (0..options.end - options.first) |_| {
        if (last >= options.end) break;

        if (javascript_loops.is_non_null_bang(context, context.tokens[last])) {
            last += 1;

            continue;
        }

        if (last + 1 >= options.end) break;
        if (!javascript_loops.is_member_dot(context, context.tokens[last])) break;

        const next = context.tokens[last + 1];
        if (!is_member_token(next)) break;

        last += 2;
    }

    assert(last > options.first);

    return last;
}

pub fn is_member_token(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    return switch (token.kind) {
        .identifier, .number => true,
        else => false,
    };
}

fn loop_condition(context: *const Context, index: u32) TokenRange {
    assert(index < context.tokens.len);

    const header = control.condition_of(context, index);
    const condition = body_word_trimmed(context, walrus_extended(context, header));

    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    return condition;
}

fn walrus_extended(context: *const Context, condition: TokenRange) TokenRange {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    if (!context.conventions.handlers_end_with_colon) return condition;
    if (condition.end >= context.tokens.len) return condition;
    if (!is_walrus(context, context.tokens[condition.end])) return condition;

    const after = condition.end + 1;
    const header: TokenRange = .{ .end = control.header_end(context, after), .start = after };
    const colon = control.top_level_punctuation(context, header, .colon) orelse return condition;

    assert(colon > condition.end);

    return .{ .end = colon, .start = condition.start };
}

fn body_word_trimmed(context: *const Context, condition: TokenRange) TokenRange {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    if (condition.start == condition.end) return condition;
    if (!is_body_word(context, context.tokens[condition.end - 1])) return condition;
    return .{ .end = condition.end - 1, .start = condition.start };
}

fn is_walrus(context: *const Context, token: Token) bool {
    if (!token.is_punctuation(.colon)) return false;

    const text = context.text(token);

    assert(text.len > 0);
    assert(token.kind == .punctuation);

    return std.mem.eql(u8, text, walrus);
}

fn is_body_word(context: *const Context, token: Token) bool {
    if (!token.is_keyword(.other)) return false;

    const text = context.text(token);

    assert(text.len > 0);
    assert(token.kind == .keyword);

    return std.mem.eql(u8, text, control.body_word);
}

fn odin_iterates_a_call(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.front.language != .odin) return false;
    if (context.tokens[index].is_keyword(.loop_unbounded)) return false;
    if (control.clauses(context, index) != null) return false;

    const header = body_word_trimmed(context, control.header_range(context, index));
    if (header.start >= header.end) return false;

    var depth: u32 = 0;
    var comma_count: u32 = 0;
    var in_position: ?u32 = null;

    for (context.tokens[header.start..header.end], header.start..) |token, offset| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.comma)) comma_count += 1;
        if (!token.is_keyword(.other)) continue;

        if (std.mem.eql(u8, context.text(token), odin_in_word)) {
            in_position = @intCast(offset);

            break;
        }
    }

    const separator = in_position orelse return false;
    const expression = trimmed_range(context, .{ .end = header.end, .start = separator + 1 });
    if (expression.start >= expression.end) return false;
    if (!condition_is_a_call(context, expression)) return false;

    const peeled = call_peeled(context, expression) orelse return false;
    const close = peeled.end - 1;
    const open = context.pairs.partner_of(close) orelse return false;
    if (open <= peeled.start) return false;

    const callee = open - 1;
    if (context.tokens[callee].kind != .identifier) return false;

    return odin_callee_iterates(context, &.{
        .callee = callee,
        .close = close,
        .comma_count = comma_count,
        .loop = index,
        .separator = separator,
        .stands_alone = callee == peeled.start,
    });
}

fn odin_callee_iterates(context: *const Context, called: *const OdinCalled) bool {
    assert(called.callee < called.close);
    assert(called.close < context.tokens.len);

    const shown = odin_loops.iterates(context, &.{
        .callee = called.callee,
        .loop = called.loop,
        .separator = called.separator,
    });

    if (shown) |iterates_shown| return iterates_shown;

    const name = context.text(context.tokens[called.callee]);

    if (called.stands_alone) {
        if (odin_local_procedure_iterates(context, name)) |iterates_bool| return iterates_bool;
        if (scan.word_in(&odin_builtin_calls, name)) return false;
        if (odin_builtin_iterates(name)) return true;
    }

    if (odin_packages.receiver_of(context, called.callee)) |receiver| {
        if (odin_packages.path_of(context, receiver)) |path| {
            if (odin_packages.is_standard(path)) {
                return odin_iterators.iterates(&.{ .name = name, .path = path });
            }
        }
    }

    if (called.comma_count >= 2) return true;

    const takes_an_address = odin_arguments_take_address(context, .{
        .close = called.close,
        .start = called.callee + 2,
    });

    if (takes_an_address) return true;
    return odin_name_signals_iterator(name);
}

fn odin_builtin_iterates(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    return odin_iterators.iterates(&.{ .name = name, .path = odin_iterators.builtin_path });
}

fn odin_local_procedure_iterates(context: *const Context, name: []const u8) ?bool {
    assert(context.front.language == .odin);
    assert(name.len > 0);

    for (context.tables.functions()) |*function| {
        if (!std.mem.eql(u8, context.span_text(function.name), name)) continue;

        const held = context.view(function.node).as_function() orelse return false;
        const span = support.returns_span(context, held) orelse return false;
        return odin_loops.returns_end_with_bool(context.span_text(span));
    }

    return null;
}

fn odin_arguments_take_address(
    context: *const Context,
    bounds: struct { close: u32, start: u32 },
) bool {
    assert(bounds.start <= bounds.close);
    assert(bounds.close <= context.tokens.len);

    for (context.tokens[bounds.start..bounds.close]) |token| {
        if (token.is_punctuation(.ampersand)) return true;
    }

    return false;
}

fn odin_name_signals_iterator(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (scan.contains_folded(&.{ .haystack = name, .needle = "iter" })) return true;

    for (odin_iterator_words) |word| {
        if (std.mem.eql(u8, name, word)) return true;

        const parted = name.len > word.len and name[name.len - word.len - 1] == '_' and
            std.mem.endsWith(u8, name, word);

        if (parted) {
            return true;
        }
    }

    return false;
}

fn call_range_in(context: *const Context, condition: TokenRange) ?TokenRange {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    if (condition_is_a_call(context, condition)) return condition;

    const inner = unwrapped_parens(context, condition);
    if (inner.start >= inner.end) return null;

    const split = split_single_comparison(context, inner) orelse return null;

    if (condition_is_a_call(context, split.left)) {
        if (is_constant_operand(context, split.right)) return split.left;
    }

    if (is_constant_operand(context, split.left)) {
        if (condition_is_a_call(context, split.right)) return split.right;
    }

    return null;
}

fn condition_is_a_call(context: *const Context, condition: TokenRange) bool {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    const peeled = call_peeled(context, condition) orelse return false;
    if (peeled.start + 2 >= peeled.end) return false;

    const starter = context.tokens[peeled.start];
    const opens_receiver = starter.kind == .identifier or
        starter.is_punctuation(.paren_open) or
        javascript_loops.opens_call_receiver(context, starter);
    if (!opens_receiver) return false;
    if (!context.tokens[peeled.end - 1].is_punctuation(.paren_close)) return false;

    const open = context.pairs.partner_of(peeled.end - 1) orelse return false;
    if (open <= peeled.start) return false;
    if (!opens_arguments(context, open)) return false;

    if (calls_a_builtin(context, open - 1)) {
        if (!calls_a_runtime_builtin(context, open - 1)) return false;
    }

    return chains_a_call(context, peeled);
}

fn call_peeled(context: *const Context, condition: TokenRange) ?TokenRange {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    var range = trimmed_range(context, condition);

    for (0..call_prefix_count_max) |_| {
        if (range.start >= range.end) return null;

        const unwrapped = unwrapped_parens(context, range);

        if (unwrapped.start != range.start) {
            range = unwrapped;

            continue;
        }

        if (unwrapped.end != range.end) {
            range = unwrapped;

            continue;
        }

        const ended = call_end(context, range);
        if (ended < range.end) {
            range = trimmed_range(context, .{ .end = ended, .start = range.start });

            continue;
        }

        const advanced = call_prefix_advance(context, range) orelse return null;
        if (advanced > range.start) {
            range = trimmed_range(context, .{ .end = range.end, .start = advanced });

            continue;
        }

        return range;
    }

    return range;
}

fn call_prefix_advance(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const first = context.tokens[range.start];

    if (first.is_keyword(.declare)) {
        const assigned = control.top_level_punctuation(context, range, .assign) orelse return null;
        const after = assigned + 1;

        assert(after > range.start);
        assert(after <= range.end);

        return after;
    }

    if (first.is_punctuation(.bang)) return range.start + 1;
    if (prefixes_a_call(context, first)) return range.start + 1;

    if (range.start + 1 < range.end) {
        if (first.kind == .identifier) {
            if (is_walrus(context, context.tokens[range.start + 1])) return range.start + 2;
        }
    }

    if (javascript_loops.call_assignment_advance(context, range)) |after| return after;

    return range.start;
}

fn prefixes_a_call(context: *const Context, token: Token) bool {
    if (token.kind != .keyword) return false;

    const text = context.text(token);

    assert(text.len > 0);
    assert(token.kind == .keyword);

    return scan.word_in(&prefix_words, text);
}

fn call_end(context: *const Context, condition: TokenRange) u32 {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    var end = fallback_start(context, condition);

    for (0..postfix_count_max) |_| {
        if (end < condition.start + 2) break;

        if (unwraps(context, context.tokens[end - 1])) {
            end -= 1;

            continue;
        }

        if (!prefixes_a_call(context, context.tokens[end - 1])) break;
        if (!context.tokens[end - 2].is_punctuation(.dot)) break;

        end -= 2;
    }

    assert(end <= condition.end);

    return end;
}

fn fallback_start(context: *const Context, condition: TokenRange) u32 {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    const held = context.tokens[condition.start..condition.end];
    var depth: u32 = 0;

    const fallback: u32 = for (held, condition.start..) |token, offset| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (token.is_keyword(.except)) break @intCast(offset);
    } else condition.end;

    assert(fallback >= condition.start);
    assert(fallback <= condition.end);

    return fallback;
}

fn chains_a_call(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;
    var cursor = range.start;

    for (0..range.end - range.start) |_| {
        if (cursor >= range.end) break;

        const token = context.tokens[cursor];

        if (control.opens_a_nesting(context, token)) {
            depth += 1;
            cursor += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;
            cursor += 1;

            continue;
        }

        if (depth == 0) {
            if (javascript_loops.type_arguments_end(context, range, cursor)) |after| {
                cursor = after;

                continue;
            }

            const ok = !Token.is_significant(token.kind) or
                token.kind == .identifier or
                dots_only(context, token) or
                dereferences(context, token) or
                context.is_path_separator(token) or
                selects_with_an_arrow(context, token) or
                unwraps_in_chain(context, .{ .offset = cursor, .start = range.start }) or
                javascript_loops.continues_call_chain(context, range, cursor);

            if (!ok) return false;
        }

        cursor += 1;
    }

    return true;
}

fn dereferences(context: *const Context, token: Token) bool {
    if (!token.is_punctuation(.dot)) return false;

    const text = context.text(token);

    assert(token.kind == .punctuation);
    assert(text.len > 0);

    return std.mem.eql(u8, text, dereference_mark);
}

fn selects_with_an_arrow(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (context.front.language != .odin) return false;
    return token.is_punctuation(.arrow);
}

fn unwraps_in_chain(context: *const Context, options: struct { offset: u32, start: u32 }) bool {
    assert(options.offset >= options.start);
    assert(options.offset < context.tokens.len);

    if (!unwraps(context, context.tokens[options.offset])) return false;
    if (context.front.language == .rust) return true;
    if (context.front.language != .zig) return false;
    if (options.offset == options.start) return false;
    return dots_only(context, context.tokens[options.offset - 1]);
}

pub fn dots_only(context: *const Context, token: Token) bool {
    if (!token.is_punctuation(.dot)) return false;

    const text = context.text(token);

    assert(token.kind == .punctuation);
    assert(text.len > 0);

    return std.mem.allEqual(u8, text, '.');
}

fn loop_body(context: *const Context, statement: Statement) ?TokenRange {
    assert(statement.anchor <= statement.index);
    assert(statement.index < context.tokens.len);

    if (context.front.language == .zig) return zig_loop_body(context, statement);
    if (javascript_loops.do_loop_body(context, statement.index)) |range| return range;

    if (control.opens_a_do_loop(context, statement.anchor)) {
        if (control.keyword_frame(context, statement.anchor)) |frame| {
            return frame_range(context, frame);
        }
    }

    if (control.keyword_frame(context, statement.index)) |frame| return frame_range(context, frame);

    const view = statement_view(context, statement) orelse return null;

    assert(view.span().end() <= context.source.len);

    if (Frame.of(context, view)) |frame| return frame_range(context, frame);
    return braceless_body(context, .{ .index = statement.index, .view = view });
}

fn zig_loop_body(context: *const Context, statement: Statement) ?TokenRange {
    assert(context.front.language == .zig);
    assert(statement.index < context.tokens.len);

    const start = body_start(context, header_close(context, statement.index)) orelse return null;

    if (context.tokens[start].kind == .block_start) {
        return frame_range(context, Frame.at_block(context, start));
    }

    if (labeled_block_start(context, start)) |opened| {
        return frame_range(context, Frame.at_block(context, opened));
    }

    const view = statement_view(context, statement) orelse return null;
    const end = statement_close(context, .{ .start = start, .view = view });
    if (end <= start) return null;
    return .{ .end = end, .start = start };
}

fn labeled_block_start(context: *const Context, start: u32) ?u32 {
    assert(start < context.tokens.len);

    if (context.tokens[start].kind != .identifier) return null;
    if (start + 2 >= context.tokens.len) return null;
    if (!context.tokens[start + 1].is_punctuation(.colon)) return null;

    const opened = control.significant_after(context, start + 2) orelse return null;

    assert(opened > start);

    if (context.tokens[opened].kind != .block_start) return null;
    return opened;
}

fn frame_range(context: *const Context, frame: Frame) TokenRange {
    assert(frame.start <= context.tokens.len);

    const length: u32 = @intCast(frame.body(context.tokens).len);
    const range: TokenRange = .{ .end = frame.start + length, .start = frame.start };

    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    return range;
}

fn braceless_body(context: *const Context, options: struct { index: u32, view: View }) ?TokenRange {
    assert(options.index < context.tokens.len);
    assert(options.view.span().end() <= context.source.len);

    const start = body_start(context, header_close(context, options.index)) orelse return null;
    const end = statement_close(context, .{ .start = start, .view = options.view });
    if (end <= start) return null;

    return .{ .end = end, .start = start };
}

fn header_close(context: *const Context, index: u32) u32 {
    assert(index < context.tokens.len);

    const closed = if (control.header_group(context, index)) |group|
        group.closed + 1
    else
        control.header_range(context, index).end;

    assert(closed > index);
    assert(closed <= context.tokens.len);

    return closed;
}

fn body_start(context: *const Context, from: u32) ?u32 {
    assert(from <= context.tokens.len);

    var cursor = control.significant_after(context, from) orelse return null;

    if (control.captures(context, cursor)) {
        const closed = capture_close(context, cursor) orelse return null;
        cursor = control.significant_after(context, closed + 1) orelse return null;
    }

    if (continue_expression_open(context, cursor)) |open| {
        const closed = context.pairs.partner_of(open) orelse return null;
        cursor = control.significant_after(context, closed + 1) orelse return null;
    }

    assert(cursor >= from);
    assert(cursor < context.tokens.len);

    return cursor;
}

fn capture_close(context: *const Context, open: u32) ?u32 {
    assert(open < context.tokens.len);
    assert(control.captures(context, open));

    const end = @min(open + 1 + capture_length_max, context.tokens.len);

    for (open + 1..end) |position| {
        const cursor: u32 = @intCast(position);
        if (!control.captures(context, cursor)) continue;

        assert(cursor > open);

        return cursor;
    }

    return null;
}

fn continue_expression_open(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    if (!context.tokens[index].is_punctuation(.colon)) return null;

    const open = control.significant_after(context, index + 1) orelse return null;

    assert(open > index);

    if (!context.tokens[open].is_punctuation(.paren_open)) return null;
    return open;
}

fn statement_close(context: *const Context, options: struct { start: u32, view: View }) u32 {
    assert(options.start < context.tokens.len);
    assert(options.view.span().end() <= context.source.len);

    const offset = context.tokens[options.start].offset;
    var children = options.view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        const span = child.span();
        if (span.end() <= offset) continue;
        if (span.offset > offset) break;

        return context.lexer_index_from(span.end());
    }

    return context.lexer_index_from(options.view.span().end());
}

fn body_bounds(context: *const Context, loop: Loop, allow_decrement: bool) bool {
    assert(loop.body.start <= loop.body.end);
    assert(loop.body.end <= context.tokens.len);

    const tail = continue_expression_range(context, loop);
    const inner = body_inner(context, loop.body);
    var state: BodyState = .{ .continue_first = continue_first_in(context, loop, inner) };
    const top_range: TokenRange = .{ .end = state.continue_first, .start = inner.start };

    collect_containers(context, loop.condition, &state.containers);
    collect_condition_calls(context, loop, &state);
    javascript_loops.scan_condition_hazards(context, loop.condition, loop, &state);
    scan_hazards_in(context, tail, loop, &state);
    scan_hazards_in(context, inner, loop, &state);
    javascript_loops.scan_expression_steps(context, loop.condition, loop, &state);
    scan_unconditional_in(context, tail, loop, &state);
    scan_unconditional_in(context, top_range, loop, &state);

    if (allow_decrement) {
        if (has_valid_decrement(&state)) return true;
    }

    return body_checks_bound(context, loop, &state);
}

fn has_valid_decrement(state: *const BodyState) bool {
    assert(state.steps.count <= step_count_max);
    assert(state.resets.count <= step_count_max);

    for (state.steps.items[0..state.steps.count]) |*step| {
        if (step.rising) continue;
        if (step.kind != .constant) continue;
        if (step.wraps) continue;
        if (state.resets.contains(&step.path)) continue;
        if (state.all_steps.is_monotonic(step)) return true;
    }

    return false;
}

pub fn continue_expression_range(context: *const Context, loop: Loop) TokenRange {
    assert(loop.body.start <= loop.body.end);
    assert(loop.body.end <= context.tokens.len);

    if (loop.condition.end > loop.body.start) return .{ .end = 0, .start = 0 };

    const raw: TokenRange = .{ .end = loop.body.start, .start = loop.condition.end };
    if (context.front.language != .zig) return raw;

    for (raw.start..raw.end) |position| {
        const open = continue_expression_open(context, @intCast(position)) orelse continue;
        const closed = context.pairs.partner_of(open) orelse return .{ .end = 0, .start = 0 };
        if (closed <= open) return .{ .end = 0, .start = 0 };
        if (closed >= raw.end) return .{ .end = 0, .start = 0 };

        const expression = trimmed_range(context, .{ .end = closed, .start = open + 1 });
        if (expression.start >= expression.end) return .{ .end = 0, .start = 0 };
        if (context.tokens[expression.start].kind == .block_start) {
            return body_inner(context, expression);
        }

        return expression;
    }

    return .{ .end = 0, .start = 0 };
}

pub fn body_inner(context: *const Context, body: TokenRange) TokenRange {
    assert(body.start <= body.end);
    assert(body.end <= context.tokens.len);

    if (body.start >= body.end) return body;

    const first = context.tokens[body.start];

    if (first.kind == .block_start) {
        const start = body.start + 1;
        var end = body.end;

        if (end > start) {
            if (context.tokens[end - 1].kind == .block_end) end -= 1;
        }

        return .{ .end = end, .start = start };
    }

    if (context.front.language == .python) {
        if (first.is_punctuation(.colon)) return .{ .end = body.end, .start = body.start + 1 };
    }

    return body;
}

pub fn continue_first_in(context: *const Context, loop: Loop, inner: TokenRange) u32 {
    assert(loop.index < context.tokens.len);
    assert(inner.start <= inner.end);
    assert(inner.end <= context.tokens.len);

    const own_label = loop_label_name(context, loop.index);
    var cursor = inner.start;

    for (0..inner.end - inner.start) |_| {
        if (cursor >= inner.end) break;

        if (nested_skip(context, .{ .cursor = cursor, .end = inner.end })) |after| {
            cursor = after;

            continue;
        }

        if (context.tokens[cursor].is_keyword(.@"continue")) {
            if (continues_this_loop(context, &.{
                .cursor = cursor,
                .inner = inner,
                .own_label = own_label,
            })) return cursor;
        }

        cursor += 1;
    }

    return inner.end;
}

fn loop_label_name(context: *const Context, index: u32) ?[]const u8 {
    assert(index < context.tokens.len);

    var cursor = index;

    if (cursor > 0) {
        if (context.tokens[cursor - 1].is_keyword(.other)) cursor -= 1;
    }

    assert(cursor <= index);

    if (cursor < 2) return null;
    if (!context.tokens[cursor - 1].is_punctuation(.colon)) return null;
    if (context.tokens[cursor - 2].kind != .identifier) return null;
    return context.text(context.tokens[cursor - 2]);
}

fn continues_this_loop(
    context: *const Context,
    options: *const struct { cursor: u32, inner: TokenRange, own_label: ?[]const u8 },
) bool {
    assert(options.cursor >= options.inner.start);
    assert(options.cursor < options.inner.end);

    if (context.front.language == .python) return true;

    const label = break_label_after(context, .{
        .end = options.inner.end,
        .index = options.cursor,
    }) orelse return true;

    const own = options.own_label orelse return false;
    return std.mem.eql(u8, own, label);
}

fn body_checks_bound(context: *const Context, loop: Loop, state: *const BodyState) bool {
    assert(loop.body.start <= loop.body.end);
    assert(loop.body.end <= context.tokens.len);

    const inner = body_inner(context, loop.body);
    const limit = @min(state.continue_first, inner.end);
    var cursor = inner.start;

    for (0..limit -| inner.start) |_| {
        if (cursor >= limit) break;

        if (nested_skip(context, .{ .cursor = cursor, .end = limit })) |after| {
            cursor = after;

            continue;
        }

        if (python_with_body_start(context, .{ .cursor = cursor, .limit = limit })) |after| {
            cursor = after;

            continue;
        }

        if (token_checks_bound(context, .{
            .cursor = cursor,
            .loop = loop,
            .state = state,
        })) return true;

        if (compound_arms_at(context, .{
            .cursor = cursor,
            .limit = inner.end,
            .loop = loop,
        })) |arms| {
            if (arms.exhaustive) {
                if (arms_check_bound(context, &arms, loop, state)) return true;
            }

            cursor = @min(arms.after, limit);

            continue;
        }

        if (conditional_advance(context, .{
            .cursor = cursor,
            .limit = limit,
            .loop = loop,
        })) |after| {
            cursor = after;

            continue;
        }

        cursor += 1;
    }

    return false;
}

fn token_checks_bound(
    context: *const Context,
    options: struct { cursor: u32, loop: Loop, state: *const BodyState },
) bool {
    assert(options.cursor < context.tokens.len);
    assert(options.loop.body.end <= context.tokens.len);

    const token = context.tokens[options.cursor];

    const asserts = token.is_keyword(.assert) or
        (token.kind == .identifier and context.calls_an_expectation_alias(options.cursor));

    if (asserts) {
        const condition = support.assert_condition(context, options.cursor) orelse return false;
        if (condition.start >= condition.end) return false;

        return bounds_comparison(context, .{
            .condition = condition,
            .kind = .assertion,
            .loop = options.loop,
            .state = options.state,
        });
    }

    if (token.is_keyword(.branch)) {
        return branch_bounds_loop(context, options.cursor, options.loop, options.state);
    }

    return false;
}

fn branch_bounds_loop(
    context: *const Context,
    cursor: u32,
    loop: Loop,
    state: *const BodyState,
) bool {
    assert(cursor >= loop.body.start);
    assert(cursor < loop.body.end);

    if (follows_an_else_keyword(context, cursor)) return false;

    const condition = body_word_trimmed(context, control.condition_of(context, cursor));
    if (condition.start >= condition.end) return false;

    if (!bounds_comparison(context, .{
        .condition = condition,
        .kind = .guard,
        .loop = loop,
        .state = state,
    })) return false;

    return branch_exits_loop(context, cursor, loop);
}

pub fn follows_an_else_keyword(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const previous = context.significant_before(index) orelse return false;

    assert(previous < index);

    return context.tokens[previous].is_keyword(.branch_else);
}

fn conditional_advance(
    context: *const Context,
    options: struct { cursor: u32, limit: u32, loop: Loop },
) ?u32 {
    assert(options.cursor < options.limit);
    assert(options.limit <= context.tokens.len);

    const token = context.tokens[options.cursor];

    if (token.kind == .block_start) {
        return block_end_after(context, .{ .limit = options.limit, .start = options.cursor });
    }

    if (token.kind != .keyword) return null;

    if (token.is_keyword(.branch)) {
        if (exiting_branch_else_start(
            context,
            .{ .branch_index = options.cursor, .limit = options.limit },
            options.loop,
        )) |at| {
            return at;
        }

        return view_skip(context, .branch, .{ .cursor = options.cursor, .limit = options.limit });
    }

    if (token.is_keyword(.match)) {
        return view_skip(context, .match, .{ .cursor = options.cursor, .limit = options.limit });
    }

    if (token.is_keyword(.@"try")) {
        if (context.front.language == .zig) return null;

        return view_skip(context, .@"try", .{ .cursor = options.cursor, .limit = options.limit });
    }

    if (token.is_keyword(.except)) {
        return view_skip(context, .except, .{ .cursor = options.cursor, .limit = options.limit });
    }

    if (context.front.language == .zig) {
        if (token.is_keyword(.other)) {
            if (std.mem.eql(u8, context.text(token), errdefer_word)) {
                return view_skip(context, .except, .{
                    .cursor = options.cursor,
                    .limit = options.limit,
                });
            }
        }
    }

    return null;
}

fn view_skip(
    context: *const Context,
    category: Category,
    options: struct { cursor: u32, limit: u32 },
) ?u32 {
    assert(options.cursor < options.limit);
    assert(options.limit <= context.tokens.len);

    const view = context.view_at(category, context.tokens[options.cursor].offset) orelse {
        return null;
    };

    const after = context.lexer_index_from(view.span().end());
    if (after <= options.cursor) return null;
    return @min(after, options.limit);
}

fn block_end_after(context: *const Context, options: struct { limit: u32, start: u32 }) u32 {
    assert(options.start < options.limit);
    assert(context.tokens[options.start].kind == .block_start);

    if (context.tokens[options.start].length == 1) {
        if (context.pairs.partner_of(options.start)) |closed| {
            if (closed > options.start) {
                const end = @min(closed + 1, options.limit);

                assert(end > options.start);

                return end;
            }
        }
    }

    var depth: u32 = 1;

    for (context.tokens[options.start + 1 .. options.limit], options.start + 1..) |token, index| {
        if (token.kind == .block_start) {
            depth += 1;
        } else if (token.kind == .block_end) {
            depth -= 1;

            if (depth == 0) {
                const end: u32 = @intCast(index + 1);

                assert(end > options.start);

                return end;
            }
        } else {}
    }

    return options.limit;
}

fn exiting_branch_else_start(
    context: *const Context,
    options: struct { branch_index: u32, limit: u32 },
    loop: Loop,
) ?u32 {
    assert(options.branch_index < options.limit);
    assert(options.limit <= context.tokens.len);

    if (options.branch_index < loop.body.start) return null;
    if (options.branch_index >= loop.body.end) return null;
    if (!branch_exits_loop(context, options.branch_index, loop)) return null;

    const branch_view = context.view_at(
        .branch,
        context.tokens[options.branch_index].offset,
    ) orelse return null;

    const branch_end = @min(context.lexer_index_from(branch_view.span().end()), options.limit);
    const after_header = header_close(context, options.branch_index);
    if (after_header >= branch_end) return null;

    const else_index = else_after_header(context, .{
        .after_header = after_header,
        .branch_end = branch_end,
        .branch_view = branch_view,
    }) orelse return null;

    return else_body_start(context, .{ .else_index = else_index, .end = branch_end });
}

fn else_after_header(
    context: *const Context,
    options: struct { after_header: u32, branch_end: u32, branch_view: View },
) ?u32 {
    assert(options.after_header < options.branch_end);
    assert(options.branch_end <= context.tokens.len);

    if (then_block_of(context, options.branch_view, options.after_header)) |block| {
        var cursor = @min(context.lexer_index_from(block.span().end()), options.branch_end);

        for (0..group_depth_max) |_| {
            const found = significant_in_range(context, .{
                .end = options.branch_end,
                .start = cursor,
            }) orelse return null;

            const token = context.tokens[found];

            if (token.kind == .block_end) {
                cursor = found + 1;

                continue;
            }

            if (!token.is_keyword(.branch_else)) return null;
            if (!std.mem.eql(u8, context.text(token), else_word)) return null;
            return found;
        }

        return null;
    }

    var depth: u32 = 0;

    for (
        context.tokens[options.after_header..options.branch_end],
        options.after_header..,
    ) |token, offset| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_keyword(.branch_else)) continue;
        if (std.mem.eql(u8, context.text(token), else_word)) return @intCast(offset);
        return null;
    }

    return null;
}

fn else_body_start(context: *const Context, options: struct { else_index: u32, end: u32 }) ?u32 {
    assert(options.else_index < options.end);
    assert(options.end <= context.tokens.len);

    var cursor = significant_in_range(context, .{
        .end = options.end,
        .start = options.else_index + 1,
    }) orelse return null;

    if (context.tokens[cursor].is_keyword(.branch)) return null;

    if (context.front.language == .python) {
        if (context.tokens[cursor].is_punctuation(.colon)) {
            cursor = significant_in_range(context, .{
                .end = options.end,
                .start = cursor + 1,
            }) orelse return null;
        }
    }

    if (context.front.language == .zig) {
        if (control.captures(context, cursor)) {
            const closed = capture_close(context, cursor) orelse return null;

            cursor = significant_in_range(context, .{
                .end = options.end,
                .start = closed + 1,
            }) orelse return null;
        }
    }

    if (context.tokens[cursor].kind == .block_start) {
        if (cursor + 1 >= options.end) return null;

        const inner_start = cursor + 1;

        assert(inner_start < options.end);

        return inner_start;
    }

    return cursor;
}

fn python_with_body_start(
    context: *const Context,
    options: struct { cursor: u32, limit: u32 },
) ?u32 {
    assert(options.cursor < options.limit);
    assert(options.limit <= context.tokens.len);

    if (context.front.language != .python) return null;

    const token = context.tokens[options.cursor];
    if (!token.is_keyword(.other)) return null;

    const text = context.text(token);

    if (std.mem.eql(u8, text, async_word)) {
        const next = significant_in_range(context, .{
            .end = options.limit,
            .start = options.cursor + 1,
        }) orelse return null;

        if (!std.mem.eql(u8, context.text(context.tokens[next]), with_word)) return null;
    } else if (std.mem.eql(u8, text, with_word)) {} else {
        return null;
    }

    const view = context.view_at(.block, token.offset) orelse return null;

    switch (view.python.kind()) {
        .async_with, .with => {},
        else => return null,
    }

    const body = view.child_first_of(.block) orelse return null;
    var start = context.lexer_index_from(body.span().offset);
    if (start >= options.limit) return null;
    if (context.tokens[start].kind == .block_start) start += 1;
    if (start <= options.cursor) return null;
    if (start >= options.limit) return null;

    assert(start > options.cursor);

    return start;
}

fn compound_arms_at(context: *const Context, options: CompoundSite) ?ArmList {
    assert(options.cursor < options.limit);
    assert(options.limit <= context.tokens.len);

    var arms = compound_arms_held(context, options) orelse return null;

    if (arms.count == 0) return arms;
    if (!tail_exits_loop(context, options.cursor, options.loop)) return arms;

    for (arms.items[0..arms.count]) |*arm| {
        if (continue_first_in(context, options.loop, arm.range) < arm.range.end) continue;

        if (arm.extra) |extra| {
            if (continue_first_in(context, options.loop, extra) < extra.end) continue;
        }

        arm.exits = true;
    }

    if (arms.falls_through) arms.exhaustive = true;

    return arms;
}

fn tail_exits_loop(context: *const Context, cursor: u32, loop: Loop) bool {
    assert(cursor < loop.body.end);
    assert(loop.body.end <= context.tokens.len);

    const token = context.tokens[cursor];

    const category: Category = if (token.is_keyword(.branch))
        .branch
    else if (token.is_keyword(.match))
        .match
    else
        .@"try";

    const statement = context.view_at(category, token.offset) orelse return false;
    const parent = statement.parent() orelse return false;
    if (context.lexer_index_from(parent.span().offset) < loop.body.start) return false;

    var siblings = parent.children();

    for (0..siblings.remaining) |_| {
        const sibling = siblings.next() orelse return false;
        if (sibling.span().offset < statement.span().end()) continue;

        const range: TokenRange = .{
            .end = @min(context.lexer_index_from(sibling.span().end()), loop.body.end),
            .start = context.lexer_index_from(sibling.span().offset),
        };

        if (range.start >= range.end) return false;
        if (continue_first_in(context, loop, range) < range.end) return false;
        if (unwrapped_block_exits(context, sibling, loop)) return true;
    }

    return false;
}

fn compound_arms_held(context: *const Context, options: CompoundSite) ?ArmList {
    assert(options.cursor < options.limit);
    assert(options.limit <= context.tokens.len);

    if (options.cursor < options.loop.body.start) return null;
    if (options.cursor >= options.loop.body.end) return null;

    const bound = @min(options.limit, options.loop.body.end);
    const range: TokenRange = .{ .end = bound, .start = options.cursor };
    const token = context.tokens[options.cursor];
    if (token.kind != .keyword) return null;

    if (token.is_keyword(.branch)) {
        if (follows_an_else_keyword(context, options.cursor)) return null;
        return branch_arms_at(context, range, options.loop);
    }

    if (javascript_loops.is_javascript(context)) {
        if (token.is_keyword(.@"try")) {
            return javascript_loops.try_arms_at(context, range, options.loop);
        }

        if (token.is_keyword(.match)) {
            return javascript_loops.switch_arms_at(context, range, options.loop);
        }

        return null;
    }

    if (context.front.language != .python) return null;
    if (token.is_keyword(.@"try")) return try_arms_at(context, range, options.loop);
    if (token.is_keyword(.match)) return match_arms_at(context, range, options.loop);

    return null;
}

fn branch_arms_at(context: *const Context, range: TokenRange, loop: Loop) ?ArmList {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);
    assert(loop.body.end <= context.tokens.len);

    const view = context.view_at(.branch, context.tokens[range.start].offset) orelse return null;
    const after = @min(context.lexer_index_from(view.span().end()), range.end);
    if (after <= range.start) return null;

    var arms: ArmList = .{ .after = after };
    var current = view;

    for (0..arm_count_max) |_| {
        const pair = branch_pair_of(context, current) orelse return arms;
        if (!arms.add(arm_of_view(context, pair.then_view, loop))) {
            arms.exhaustive = false;

            return arms;
        }

        const alternate = pair.else_view orelse {
            arms.falls_through = true;

            return arms;
        };

        if (chained_branch_of(alternate)) |chained| {
            current = chained;

            continue;
        }

        const else_body = unwrapped_else_block(alternate);
        if (!arms.add(arm_of_view(context, else_body, loop))) {
            arms.exhaustive = false;

            return arms;
        }

        arms.exhaustive = true;

        return arms;
    }

    arms.exhaustive = false;

    return arms;
}

fn branch_pair_of(context: *const Context, branch: View) ?BranchPair {
    assert(branch.category() == .branch);
    assert(branch.span().end() <= context.source.len);

    switch (context.front.language) {
        .javascript, .python, .typescript, .zig => {
            var children = branch.children();
            _ = children.next() orelse return null;
            const then_view = children.next() orelse return null;
            const else_view = children.next();

            return .{ .else_view = else_view, .then_view = then_view };
        },
        else => {},
    }

    const branch_index = context.lexer_index_from(branch.span().offset);
    if (branch_index >= context.tokens.len) return null;

    const after_header = header_close(context, branch_index);
    const then_view = then_block_of(context, branch, after_header) orelse return null;
    var children = branch.children();
    var seen_then = false;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (!seen_then) {
            if (child.index() == then_view.index()) seen_then = true;

            continue;
        }

        const start = context.lexer_index_from(then_view.span().end());
        const end = context.lexer_index_from(child.span().offset);
        if (has_else_between(context, .{ .end = end, .start = start })) {
            return .{ .else_view = child, .then_view = then_view };
        }
    }

    return .{ .else_view = null, .then_view = then_view };
}

fn chained_branch_of(alternate: View) ?View {
    assert(alternate.index() < alternate.node_count());

    if (alternate.category() == .branch) return alternate;
    if (alternate != .python) return javascript_loops.chained_branch_of(alternate);
    if (alternate.python.kind() != .else_clause) return null;

    const child = alternate.child_first() orelse return null;
    if (child.category() != .branch) return null;

    return child;
}

fn unwrapped_else_block(alternate: View) View {
    assert(alternate.index() < alternate.node_count());

    if (javascript_loops.unwrapped_else_block(alternate)) |body| return body;
    if (alternate != .python) return alternate;
    if (alternate.python.kind() != .else_clause) return alternate;
    return alternate.child_first_of(.block) orelse alternate;
}

fn try_arms_at(context: *const Context, range: TokenRange, loop: Loop) ?ArmList {
    assert(context.front.language == .python);
    assert(range.start < range.end);
    assert(loop.body.end <= context.tokens.len);

    const view = context.view_at(.@"try", context.tokens[range.start].offset) orelse return null;
    const after = @min(context.lexer_index_from(view.span().end()), range.end);
    if (after <= range.start) return null;

    var arms: ArmList = .{ .after = after };
    var children = view.children();
    var try_block: ?View = null;
    var else_block: ?View = null;
    var finally_block: ?View = null;
    var except_blocks: [arm_count_max]View = undefined;
    var except_count: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        switch (child.python.kind()) {
            .block => if (try_block == null) {
                try_block = child;
            },
            .except_handler => {
                const body = child.child_first_of(.block) orelse return arms;
                if (except_count == arm_count_max) return arms;

                except_blocks[except_count] = body;
                except_count += 1;
            },
            .else_clause => else_block = child.child_first_of(.block) orelse child,
            .finally_clause => finally_block = child.child_first_of(.block) orelse child,
            else => {},
        }
    }

    const held_try = try_block orelse return arms;

    const finally_exits = if (finally_block) |block|
        arm_exits_loop(context, block, loop)
    else
        false;

    if (finally_block) |block| arms.tail = view_inner_range(context, block, loop.body.end);

    const normal = try_normal_arm(context, .{
        .else_block = else_block,
        .finally_exits = finally_exits,
        .loop = loop,
        .try_block = held_try,
    });

    if (!arms.add(normal)) return arms;

    for (except_blocks[0..except_count]) |body| {
        const arm: Arm = .{
            .exits = arm_exits_loop(context, body, loop) or finally_exits,
            .range = view_inner_range(context, body, loop.body.end),
        };

        if (!arms.add(arm)) return arms;
    }

    arms.exhaustive = true;

    return arms;
}

fn try_normal_arm(
    context: *const Context,
    options: struct { else_block: ?View, finally_exits: bool, loop: Loop, try_block: View },
) Arm {
    assert(options.try_block.span().end() <= context.source.len);
    assert(options.loop.body.end <= context.tokens.len);

    const try_range = view_inner_range(context, options.try_block, options.loop.body.end);
    const has_continue = continue_first_in(context, options.loop, try_range) < try_range.end;

    const try_exits = !has_continue and unwrapped_block_exits(
        context,
        options.try_block,
        options.loop,
    );

    if (options.else_block) |held_else| {
        if (!has_continue) {
            const else_range = view_inner_range(context, held_else, options.loop.body.end);
            const else_exits = arm_exits_loop(context, held_else, options.loop);

            return .{
                .exits = try_exits or else_exits or options.finally_exits,
                .extra = else_range,
                .range = try_range,
            };
        }
    }

    return .{
        .exits = try_exits or options.finally_exits,
        .range = try_range,
    };
}

fn match_arms_at(context: *const Context, range: TokenRange, loop: Loop) ?ArmList {
    assert(context.front.language == .python);
    assert(range.start < range.end);
    assert(loop.body.end <= context.tokens.len);

    const view = context.view_at(.match, context.tokens[range.start].offset) orelse return null;
    const after = @min(context.lexer_index_from(view.span().end()), range.end);
    if (after <= range.start) return null;

    var arms: ArmList = .{ .after = after };
    var children = view.children();
    var seen_false = false;
    var seen_true = false;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.python.kind() != .match_case) continue;

        const body = child.child_first_of(.block) orelse return arms;
        if (!arms.add(arm_of_view(context, body, loop))) return arms;

        if (child.python.token_first(.if_keyword) != null) continue;

        if (match_case_is_irrefutable(child.python)) {
            arms.exhaustive = true;

            break;
        }

        if (match_case_singleton(child.python)) |kind| {
            if (kind == .true_keyword) seen_true = true;
            if (kind == .false_keyword) seen_false = true;
        }
    }

    if (seen_true) {
        if (seen_false) arms.exhaustive = true;
    }

    arms.falls_through = !arms.exhaustive;

    return arms;
}

fn match_case_is_irrefutable(case_view: scylla.python.View) bool {
    assert(case_view.kind() == .match_case);

    const pattern = case_view.child_first() orelse return false;

    if (pattern.kind() == .match_as) return pattern.child_first() == null;
    if (pattern.kind() != .match_or) return false;

    var parts = pattern.children();

    for (0..parts.remaining) |_| {
        const part = parts.next() orelse break;
        if (part.kind() != .match_as) continue;
        if (part.child_first() == null) return true;
    }

    return false;
}

fn match_case_singleton(case_view: scylla.python.View) ?scylla.python.Kind {
    assert(case_view.kind() == .match_case);

    const pattern = case_view.child_first() orelse return null;
    if (pattern.kind() != .match_singleton) return null;
    if (pattern.token_start() >= pattern.token_end()) return null;

    return pattern.token_kind(pattern.token_start());
}

pub fn arm_of_view(context: *const Context, view: View, loop: Loop) Arm {
    assert(view.span().end() <= context.source.len);
    assert(loop.body.end <= context.tokens.len);

    return .{
        .exits = arm_exits_loop(context, view, loop),
        .range = view_inner_range(context, view, loop.body.end),
    };
}

pub fn view_inner_range(context: *const Context, view: View, limit: u32) TokenRange {
    assert(view.span().end() <= context.source.len);
    assert(limit <= context.tokens.len);

    const start = context.lexer_index_from(view.span().offset);
    const end = @min(context.lexer_index_from(view.span().end()), limit);
    if (start >= end) return .{ .end = start, .start = start };
    return body_inner(context, .{ .end = end, .start = start });
}

pub fn arm_exits_loop(context: *const Context, view: View, loop: Loop) bool {
    assert(view.span().end() <= context.source.len);
    assert(loop.body.end <= context.tokens.len);

    const range = view_inner_range(context, view, loop.body.end);
    if (range.start >= range.end) return false;
    if (continue_first_in(context, loop, range) < range.end) return false;
    return unwrapped_block_exits(context, view, loop);
}

fn unwrapped_block_exits(context: *const Context, view: View, loop: Loop) bool {
    assert(view.span().end() <= context.source.len);
    assert(loop.body.end <= context.tokens.len);

    var current = view;

    for (0..group_depth_max) |_| {
        if (current.category() == .block) {
            current = current.children().last() orelse return false;

            continue;
        }

        break;
    }

    const token_first = context.significant_from(current.span().offset) orelse return false;
    if (token_first < loop.body.start) return false;
    if (token_first >= loop.body.end) return false;
    return exits_loop_at(context, token_first, loop);
}

fn record_arms_steps(
    context: *const Context,
    arms: *const ArmList,
    loop: Loop,
    state: *BodyState,
) void {
    assert(arms.exhaustive);
    assert(arms.count <= arm_count_max);
    assert(loop.body.end <= context.tokens.len);

    const continuing = arms.continuing_count();
    if (continuing == 0) return;

    if (continuing == 1) {
        for (arms.items[0..arms.count]) |arm| {
            if (arm.exits) continue;

            scan_arm_into(context, arm, loop, state);
        }

        if (arms.tail) |tail| {
            scan_flat_state(context, clipped_arm(context, tail, loop), loop, state);
        }

        return;
    }

    var initialized = false;
    var shared: StepList = .{};

    for (arms.items[0..arms.count]) |arm| {
        if (arm.exits) continue;

        var arm_state: BodyState = .{};

        scan_arm_into(context, arm, loop, &arm_state);

        if (arms.tail) |tail| {
            scan_flat_state(context, clipped_arm(context, tail, loop), loop, &arm_state);
        }

        if (initialized) {
            shared.intersect(&arm_state.steps);
        } else {
            shared = arm_state.steps;
            initialized = true;
        }
    }

    state.steps.add_all(shared.items[0..shared.count]);
}

fn scan_arm_into(context: *const Context, arm: Arm, loop: Loop, state: *BodyState) void {
    assert(arm.range.start <= arm.range.end);
    assert(arm.range.end <= context.tokens.len);
    assert(loop.body.end <= context.tokens.len);

    const clipped = clipped_arm(context, arm.range, loop);

    scan_flat_state(context, clipped, loop, state);

    if (clipped.end < arm.range.end) return;

    if (arm.extra) |extra| {
        scan_flat_state(context, clipped_arm(context, extra, loop), loop, state);
    }
}

fn clipped_arm(context: *const Context, range: TokenRange, loop: Loop) TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);
    assert(loop.body.end <= context.tokens.len);

    const limit = continue_first_in(context, loop, range);

    return .{ .end = @min(limit, range.end), .start = range.start };
}

fn scan_flat_state(
    context: *const Context,
    range: TokenRange,
    loop: Loop,
    state: *BodyState,
) void {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);
    assert(loop.body.end <= context.tokens.len);

    var cursor = range.start;

    for (0..range.end - range.start) |_| {
        if (cursor >= range.end) break;

        if (nested_skip(context, .{ .cursor = cursor, .end = range.end })) |after| {
            cursor = after;

            continue;
        }

        if (python_with_body_start(context, .{ .cursor = cursor, .limit = range.end })) |after| {
            cursor = after;

            continue;
        }

        javascript_loops.scan_branch_condition_steps(context, cursor, loop, state);

        if (scan_assert_condition_steps(
            context,
            .{ .cursor = cursor, .limit = range.end },
            loop,
            state,
        )) |after| {
            cursor = after;

            continue;
        }

        if (conditional_advance(context, .{
            .cursor = cursor,
            .limit = range.end,
            .loop = loop,
        })) |after| {
            cursor = after;

            continue;
        }

        cursor = step_at_token(context, .{ .cursor = cursor, .loop = loop, .range = range }, state);
    }
}

fn step_at_token(context: *const Context, site: AssignSite, state: *BodyState) u32 {
    assert(site.cursor >= site.range.start);
    assert(site.cursor < site.range.end);
    assert(site.loop.body.end <= context.tokens.len);

    record_container_call(context, &state.containers, .{
        .cursor = site.cursor,
        .range = site.range,
    });
    javascript_loops.record_shrinking_container(context, state, site.cursor, site.range);

    record_pointer_arguments_at(context, state, .{
        .cursor = site.cursor,
        .loop = site.loop,
        .phase = .unconditional,
        .range = site.range,
    });

    if (javascript_loops.unary_step_at(context, .{
        .cursor = site.cursor,
        .end = site.range.end,
    })) |step| {
        javascript_loops.record_unary_step(context, state, .{
            .cursor = site.cursor,
            .loop = site.loop,
            .range = site.range,
            .step = step,
            .unconditional = true,
        });

        return step.end;
    }

    record_assign_step(context, site, state);

    return site.cursor + 1;
}

fn arms_check_bound(
    context: *const Context,
    arms: *const ArmList,
    loop: Loop,
    state: *const BodyState,
) bool {
    assert(arms.exhaustive);
    assert(arms.count <= arm_count_max);
    assert(loop.body.end <= context.tokens.len);

    if (arms.continuing_count() == 0) return false;

    if (arms.tail) |tail| {
        if (flat_checks_bound(context, clipped_arm(context, tail, loop), loop, state)) return true;
    }

    for (arms.items[0..arms.count]) |arm| {
        if (arm.exits) continue;

        const clipped = clipped_arm(context, arm.range, loop);
        if (flat_checks_bound(context, clipped, loop, state)) continue;

        if (clipped.end == arm.range.end) {
            if (arm.extra) |extra| {
                if (flat_checks_bound(context, clipped_arm(context, extra, loop), loop, state)) {
                    continue;
                }
            }
        }

        return false;
    }

    return true;
}

fn flat_checks_bound(
    context: *const Context,
    range: TokenRange,
    loop: Loop,
    state: *const BodyState,
) bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);
    assert(loop.body.end <= context.tokens.len);

    var cursor = range.start;

    for (0..range.end - range.start) |_| {
        if (cursor >= range.end) break;

        if (nested_skip(context, .{ .cursor = cursor, .end = range.end })) |after| {
            cursor = after;

            continue;
        }

        if (python_with_body_start(context, .{ .cursor = cursor, .limit = range.end })) |after| {
            cursor = after;

            continue;
        }

        if (token_checks_bound(context, .{
            .cursor = cursor,
            .loop = loop,
            .state = state,
        })) return true;

        if (conditional_advance(context, .{
            .cursor = cursor,
            .limit = range.end,
            .loop = loop,
        })) |after| {
            cursor = after;

            continue;
        }

        cursor += 1;
    }

    return false;
}

fn callable_skip(context: *const Context, options: struct { cursor: u32, end: u32 }) ?u32 {
    assert(options.cursor < options.end);
    assert(options.end <= context.tokens.len);

    const token = context.tokens[options.cursor];
    if (token.kind != .keyword) return null;

    const view = if (token.is_keyword(.function))
        context.view_at(.function, token.offset)
    else
        context.view_at(.lambda, token.offset);

    const held = view orelse return null;
    const after = context.lexer_index_from(held.span().end());
    if (after <= options.cursor) return null;
    return @min(after, options.end);
}

fn nested_skip(context: *const Context, options: struct { cursor: u32, end: u32 }) ?u32 {
    assert(options.cursor < options.end);
    assert(options.end <= context.tokens.len);

    const token = context.tokens[options.cursor];
    if (token.kind != .keyword) return null;

    switch (token.kind.keyword) {
        .loop, .loop_unbounded => {
            if (implements_a_trait(context, options.cursor)) return null;

            const statement: Statement = .{
                .anchor = label_start(context, options.cursor),
                .category = .loop,
                .index = options.cursor,
            };

            const view = statement_view(context, statement) orelse return null;
            const after = context.lexer_index_from(view.span().end());
            if (after <= options.cursor) return null;
            return @min(after, options.end);
        },
        else => {},
    }

    return callable_skip(context, .{ .cursor = options.cursor, .end = options.end });
}

fn collect_condition_calls(context: *const Context, loop: Loop, state: *BodyState) void {
    assert(loop.condition.start <= loop.condition.end);
    assert(loop.condition.end <= context.tokens.len);

    if (loop.condition.start >= loop.condition.end) return;

    if (call_receiver_in(context, loop.condition)) |receiver| {
        state.receivers.add(&receiver);
    }

    for (loop.condition.start..loop.condition.end) |position| {
        record_pointer_arguments_at(context, state, .{
            .cursor = @intCast(position),
            .loop = loop,
            .phase = .condition,
            .range = loop.condition,
        });
    }
}

fn call_receiver_in(context: *const Context, condition: TokenRange) ?Path {
    assert(condition.start <= condition.end);
    assert(condition.end <= context.tokens.len);

    const call_range = call_range_in(context, condition) orelse return null;
    const peeled = call_peeled(context, call_range) orelse return null;
    const open = context.pairs.partner_of(peeled.end - 1) orelse return null;
    const dot = javascript_loops.call_receiver_end(context, peeled, open) orelse return null;
    return read_path_before(context, .{ .end = dot, .start = peeled.start });
}

fn record_pointer_arguments_at(
    context: *const Context,
    state: *BodyState,
    options: struct { cursor: u32, loop: Loop, phase: PointerPhase, range: TokenRange },
) void {
    assert(options.cursor >= options.range.start);
    assert(options.cursor < options.range.end);

    if (context.front.language != .zig) return;

    const token = context.tokens[options.cursor];
    if (token.kind != .identifier) return;
    if (context.calls_an_expectation_alias(options.cursor)) return;
    if (options.cursor + 1 >= options.range.end) return;
    if (!context.tokens[options.cursor + 1].is_punctuation(.paren_open)) return;

    const open = options.cursor + 1;
    const close = context.pairs.partner_of(open) orelse return;
    if (close <= open + 1) return;
    if (close > options.range.end) return;

    var argument_start = open + 1;

    for (0..unpacked_target_count_max) |_| {
        if (argument_start >= close) break;

        const argument_range: TokenRange = .{ .end = close, .start = argument_start };
        const comma = control.top_level_punctuation(context, argument_range, .comma);
        const argument_end = comma orelse close;

        if (pointer_argument_path(context, .{
            .end = argument_end,
            .start = argument_start,
        })) |path| {
            if (!is_loop_local(context, options.loop, &path)) {
                const step: Step = .{ .kind = .pointer, .path = path, .rising = true };

                switch (options.phase) {
                    .condition => {
                        state.steps.add(&step);
                        state.all_steps.add(&step);
                        state.receivers.add(&path);
                    },
                    .hazard => {
                        state.all_steps.add(&step);
                        state.record_write(&path);
                    },
                    .unconditional => state.steps.add(&step),
                }
            }
        }

        argument_start = if (comma) |split| split + 1 else close;
    }
}

fn pointer_argument_path(context: *const Context, argument: TokenRange) ?Path {
    assert(argument.start <= argument.end);
    assert(argument.end <= context.tokens.len);

    const first = significant_in_range(context, argument) orelse return null;
    if (!context.tokens[first].is_punctuation(.ampersand)) return null;
    if (context.tokens[first].length != 1) return null;

    const start = significant_in_range(context, .{
        .end = argument.end,
        .start = first + 1,
    }) orelse return null;

    const parsed = read_path_span(context, .{ .end = argument.end, .start = start }) orelse
        return null;

    if (significant_in_range(context, .{ .end = argument.end, .start = parsed.end }) != null) {
        return null;
    }

    return parsed.path;
}

fn collect_containers(context: *const Context, range: TokenRange, containers: *PathList) void {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    for (range.start..range.end) |position| {
        const cursor: u32 = @intCast(position);
        record_container_call(context, containers, .{ .cursor = cursor, .range = range });
    }
}

fn record_container_call(
    context: *const Context,
    containers: *PathList,
    options: struct { cursor: u32, range: TokenRange },
) void {
    assert(options.cursor >= options.range.start);
    assert(options.cursor < options.range.end);

    const token = context.tokens[options.cursor];
    if (token.kind != .identifier) return;
    if (options.cursor + 1 >= options.range.end) return;
    if (!context.tokens[options.cursor + 1].is_punctuation(.paren_open)) return;

    if (options.cursor >= options.range.start + 2) {
        record_method_container(context, options.range, options.cursor, containers);
    }

    if (context.front.language == .python) {
        const member = python_import_member(context, options.cursor, heapq_module) orelse return;
        if (!scan.word_in(&heapq_pop_functions, member)) return;

        const open = options.cursor + 1;
        const close = context.pairs.partner_of(open) orelse return;
        if (close <= open + 1) return;
        if (close > options.range.end) return;

        const first = significant_in_range(context, .{ .end = close, .start = open + 1 }) orelse
            return;

        if (read_path_span(context, .{ .end = close, .start = first })) |parsed| {
            containers.add(&parsed.path);
        }
    }
}

fn record_method_container(
    context: *const Context,
    range: TokenRange,
    cursor: u32,
    containers: *PathList,
) void {
    assert(cursor >= range.start + 2);
    assert(cursor < range.end);

    if (!dots_only(context, context.tokens[cursor - 1])) return;

    const method = context.text(context.tokens[cursor]);
    if (std.mem.eql(u8, method, word_next)) return;
    if (!support.is_mutating_name(context, method)) return;

    if (read_path_before(context, .{ .end = cursor - 1, .start = range.start })) |path| {
        containers.add(&path);
    }
}

fn scan_hazards_in(
    context: *const Context,
    range: TokenRange,
    loop: Loop,
    state: *BodyState,
) void {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start;

    for (0..range.end - range.start) |_| {
        if (cursor >= range.end) break;

        if (callable_skip(context, .{ .cursor = cursor, .end = range.end })) |after| {
            cursor = after;

            continue;
        }

        if (javascript_loops.unary_step_at(
            context,
            .{ .cursor = cursor, .end = range.end },
        )) |step| {
            javascript_loops.record_unary_step(context, state, .{
                .cursor = cursor,
                .loop = loop,
                .range = range,
                .step = step,
                .unconditional = false,
            });

            cursor = step.end;

            continue;
        }

        record_pointer_arguments_at(context, state, .{
            .cursor = cursor,
            .loop = loop,
            .phase = .hazard,
            .range = range,
        });

        record_assign_hazard(context, .{ .cursor = cursor, .loop = loop, .range = range }, state);
        javascript_loops.record_growing_container(context, state, cursor, range);

        cursor += 1;
    }
}

fn scan_unconditional_in(
    context: *const Context,
    range: TokenRange,
    loop: Loop,
    state: *BodyState,
) void {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);
    assert(loop.body.end <= context.tokens.len);

    var cursor = range.start;

    for (0..range.end - range.start) |_| {
        if (cursor >= range.end) break;

        if (nested_skip(context, .{ .cursor = cursor, .end = range.end })) |after| {
            cursor = after;

            continue;
        }

        if (python_with_body_start(context, .{ .cursor = cursor, .limit = range.end })) |after| {
            cursor = after;

            continue;
        }

        javascript_loops.scan_branch_condition_steps(context, cursor, loop, state);

        if (scan_assert_condition_steps(
            context,
            .{ .cursor = cursor, .limit = range.end },
            loop,
            state,
        )) |after| {
            cursor = after;

            continue;
        }

        if (compound_arms_at(context, .{
            .cursor = cursor,
            .limit = @max(loop.body.end, range.end),
            .loop = loop,
        })) |arms| {
            if (arms.exhaustive) record_arms_steps(context, &arms, loop, state);

            cursor = @min(arms.after, range.end);

            continue;
        }

        if (conditional_advance(context, .{
            .cursor = cursor,
            .limit = range.end,
            .loop = loop,
        })) |after| {
            cursor = after;

            continue;
        }

        cursor = step_at_token(context, .{ .cursor = cursor, .loop = loop, .range = range }, state);
    }
}

fn scan_assert_condition_steps(
    context: *const Context,
    bounds: struct { cursor: u32, limit: u32 },
    loop: Loop,
    state: *BodyState,
) ?u32 {
    assert(bounds.cursor < bounds.limit);
    assert(bounds.limit <= context.tokens.len);

    const token = context.tokens[bounds.cursor];
    const asserts = token.is_keyword(.assert) or
        (token.kind == .identifier and context.calls_an_expectation_alias(bounds.cursor));
    if (!asserts) return null;

    const condition = support.assert_condition(context, bounds.cursor) orelse return null;
    if (condition.start < condition.end) {
        javascript_loops.scan_expression_steps(context, condition, loop, state);
    }

    if (support.assert_arguments(context, bounds.cursor)) |arguments| {
        if (arguments.end > bounds.cursor) return @min(arguments.end, bounds.limit);
    }

    if (condition.end > bounds.cursor) return @min(condition.end, bounds.limit);
    return bounds.cursor + 1;
}

pub fn record_assign_hazard(context: *const Context, site: AssignSite, state: *BodyState) void {
    assert(site.cursor >= site.range.start);
    assert(site.cursor < site.range.end);

    const token = context.tokens[site.cursor];

    if (token.is_punctuation(.other)) {
        const text = context.text(token);
        const rising = scan.word_in(&rising_assigns, text);
        const falling = !rising and scan.word_in(&falling_assigns, text);
        const assign_stepped = rising or falling;

        if (assign_stepped) {
            const path = read_path_before(context, site.before()) orelse return;
            if (is_loop_local(context, site.loop, &path)) return;

            const right: TokenRange = .{ .end = site.range.end, .start = site.cursor + 1 };
            const amount = rhs_step_amount(context, right);

            state.record_write(&path);

            if (amount == .zero) return;

            state.all_steps.add(&.{
                .kind = if (amount == .positive_constant) .constant else .variable,
                .path = path,
                .rising = rising,
            });

            return;
        }

        if (!compounds(context, token)) return;

        const path = read_path_before(context, site.before()) orelse return;
        if (is_loop_local(context, site.loop, &path)) return;

        state.resets.add(&path);
        state.record_write(&path);

        return;
    }

    if (is_walrus(context, token)) {
        record_walrus_hazard(context, site, state);

        return;
    }

    if (!token.is_punctuation(.assign)) return;
    if (is_python_keyword_assign(context, site.before())) return;

    record_plain_assign_hazard(context, site, state);
}

fn record_walrus_hazard(context: *const Context, site: AssignSite, state: *BodyState) void {
    assert(site.cursor >= site.range.start);
    assert(site.cursor < site.range.end);

    const path = read_path_before(context, site.before()) orelse return;
    if (is_loop_local(context, site.loop, &path)) return;

    state.record_write(&path);

    const right: TokenRange = .{ .end = site.range.end, .start = site.cursor + 1 };

    if (assign_step(context, &path, right)) |information| {
        state.all_steps.add(&.{
            .kind = if (information.constant) .constant else .variable,
            .path = path,
            .rising = information.rising,
        });

        return;
    }

    state.resets.add(&path);
}

fn record_plain_assign_hazard(
    context: *const Context,
    site: AssignSite,
    state: *BodyState,
) void {
    assert(site.cursor >= site.range.start);
    assert(site.cursor < site.range.end);

    if (site.cursor > site.range.start) {
        if (splits_a_compound(context, site.cursor - 1)) {
            const path = read_path_before(context, .{
                .end = site.cursor - 1,
                .start = site.range.start,
            }) orelse return;

            if (is_loop_local(context, site.loop, &path)) return;

            state.resets.add(&path);
            state.record_write(&path);

            return;
        }
    }

    javascript_loops.record_pattern_hazards(context, site, state);

    const left = read_path_before(context, site.before()) orelse return;
    const right: TokenRange = .{ .end = site.range.end, .start = site.cursor + 1 };

    record_destructure_hazards(context, site, state);

    if (is_loop_local(context, site.loop, &left)) return;

    state.record_write(&left);

    if (assign_step(context, &left, right)) |information| {
        state.all_steps.add(&.{
            .kind = if (information.constant) .constant else .variable,
            .path = left,
            .rising = information.rising,
            .wraps = information.wraps,
        });

        return;
    }

    state.resets.add(&left);
}

fn record_destructure_hazards(
    context: *const Context,
    site: AssignSite,
    state: *BodyState,
) void {
    assert(site.cursor >= site.range.start);
    assert(site.cursor < site.range.end);

    if (javascript_loops.is_javascript(context)) return;

    var targets: [unpacked_target_count_max]Path = undefined;
    var count: u32 = 0;
    var end_exclusive = site.cursor;
    var start_first = site.cursor;

    for (0..unpacked_target_count_max) |_| {
        const before = path_start_before(context, .{
            .end = end_exclusive,
            .start = site.range.start,
        }) orelse break;

        start_first = before;

        const comma = significant_last_in(context, .{
            .end = before,
            .start = site.range.start,
        }) orelse break;

        if (!context.tokens[comma].is_punctuation(.comma)) break;

        const target = read_path_before(context, .{
            .end = comma,
            .start = site.range.start,
        }) orelse break;

        targets[count] = target;
        count += 1;
        end_exclusive = comma;
        start_first = path_start_before(context, .{
            .end = comma,
            .start = site.range.start,
        }) orelse break;
    }

    if (count == 0) return;

    if (!starts_destructure_statement(context, .{
        .first = start_first,
        .range_start = site.range.start,
    })) return;

    for (targets[0..count]) |*target| {
        if (is_loop_local(context, site.loop, target)) continue;

        state.resets.add(target);
        state.record_write(target);
    }
}

fn starts_destructure_statement(
    context: *const Context,
    options: struct { first: u32, range_start: u32 },
) bool {
    assert(options.range_start <= options.first);
    assert(options.first <= context.tokens.len);

    const before = significant_last_in(context, .{
        .end = options.first,
        .start = options.range_start,
    }) orelse
        return true;

    const token = context.tokens[before];
    if (ends_preceding_statement(context, token)) return true;

    const declares = token.is_keyword(.constant) or
        token.is_keyword(.declare) or
        token.is_keyword(.mutable);

    if (!declares) return false;

    const earlier = significant_last_in(context, .{
        .end = before,
        .start = options.range_start,
    }) orelse
        return true;

    return ends_preceding_statement(context, context.tokens[earlier]);
}

fn path_start_before(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = significant_last_in(context, range) orelse return null;

    for (0..chain_length_max) |_| {
        const token = context.tokens[cursor];

        const postfix = dereferences(context, token) or
            javascript_loops.is_non_null_bang(context, token);

        if (postfix) {
            cursor = significant_last_in(context, .{ .end = cursor, .start = range.start }) orelse
                return null;

            continue;
        }

        if (unwraps(context, token)) {
            const dot = significant_last_in(context, .{
                .end = cursor,
                .start = range.start,
            }) orelse return null;

            if (!dots_only(context, context.tokens[dot])) return null;

            cursor = significant_last_in(context, .{ .end = dot, .start = range.start }) orelse
                return null;

            continue;
        }

        if (!is_member_token(token)) {
            if (!javascript_loops.is_this(context, token)) return null;
        }

        const before = significant_last_in(context, .{ .end = cursor, .start = range.start }) orelse
            return cursor;

        if (!javascript_loops.is_member_dot(context, context.tokens[before])) return cursor;

        cursor = significant_last_in(context, .{ .end = before, .start = range.start }) orelse
            return null;
    }

    return null;
}

pub fn record_assign_step(context: *const Context, site: AssignSite, state: *BodyState) void {
    assert(site.cursor >= site.range.start);
    assert(site.cursor < site.range.end);

    const token = context.tokens[site.cursor];

    if (token.is_punctuation(.other)) {
        const text = context.text(token);
        const rising = scan.word_in(&rising_assigns, text);

        if (!rising) {
            const falling = scan.word_in(&falling_assigns, text);
            if (!falling) return;
        }

        const path = read_path_before(context, site.before()) orelse return;
        if (is_loop_local(context, site.loop, &path)) return;

        const right: TokenRange = .{ .end = site.range.end, .start = site.cursor + 1 };
        const amount = rhs_step_amount(context, right);
        if (amount == .zero) return;

        state.steps.add(&.{
            .kind = if (amount == .positive_constant) .constant else .variable,
            .path = path,
            .rising = rising,
            .wraps = scan.word_in(&wrapping_assigns, text),
        });

        return;
    }

    if (is_walrus(context, token)) {
        record_walrus_step(context, site, state);

        return;
    }

    if (!token.is_punctuation(.assign)) return;
    if (is_python_keyword_assign(context, site.before())) return;

    if (site.cursor > site.range.start) {
        if (splits_a_compound(context, site.cursor - 1)) return;
    }

    const left = read_path_before(context, site.before()) orelse return;
    if (is_loop_local(context, site.loop, &left)) return;

    const right: TokenRange = .{ .end = site.range.end, .start = site.cursor + 1 };

    if (assign_step(context, &left, right)) |information| {
        state.steps.add(&.{
            .kind = if (information.constant) .constant else .variable,
            .path = left,
            .rising = information.rising,
            .wraps = information.wraps,
        });

        return;
    }

    record_cursor_update(context, state, &.{
        .cursor = site.cursor,
        .left = &left,
        .loop = site.loop,
        .range = site.range,
    });
}

fn record_walrus_step(context: *const Context, site: AssignSite, state: *BodyState) void {
    assert(site.cursor >= site.range.start);
    assert(site.cursor < site.range.end);

    const left = read_path_before(context, site.before()) orelse return;
    if (is_loop_local(context, site.loop, &left)) return;

    const right: TokenRange = .{ .end = site.range.end, .start = site.cursor + 1 };

    if (assign_step(context, &left, right)) |information| {
        state.steps.add(&.{
            .kind = if (information.constant) .constant else .variable,
            .path = left,
            .rising = information.rising,
            .wraps = information.wraps,
        });
    }
}

fn record_cursor_update(
    context: *const Context,
    state: *BodyState,
    options: *const struct { cursor: u32, left: *const Path, loop: Loop, range: TokenRange },
) void {
    assert(options.cursor >= options.range.start);
    assert(options.cursor < options.range.end);
    assert(options.left.count > 0);

    if (options.loop.condition.start >= options.loop.condition.end) return;
    if (!path_in_range(context, options.loop.condition, options.left)) return;

    const rhs_end = expression_end(context, .{
        .end = options.range.end,
        .start = options.cursor + 1,
    });

    const rhs: TokenRange = .{ .end = rhs_end, .start = options.cursor + 1 };
    const update = parse_cursor_update(context, options.left, rhs) orelse return;

    state.cursors.add(&update);

    if (update.shift != .none) return;
    if (update.base.start + 1 != update.base.end) return;
    if (context.tokens[update.base.start].kind != .identifier) return;

    const name = context.text(context.tokens[update.base.start]);

    const init_range = const_initializer_in(
        context,
        .{ .end = options.cursor, .start = options.range.start },
        name,
    ) orelse return;

    if (parse_cursor_update(context, options.left, init_range)) |resolved| {
        state.cursors.add(&resolved);
    }
}

fn parse_cursor_update(
    context: *const Context,
    left: *const Path,
    raw_rhs: TokenRange,
) ?CursorUpdate {
    assert(left.count > 0);
    assert(raw_rhs.end <= context.tokens.len);

    if (raw_rhs.start >= raw_rhs.end) return null;

    const rhs = unwrap_int_cast(context, unwrapped_parens(context, raw_rhs));
    if (rhs.start >= rhs.end) return null;
    if (expression_exact_path(context, rhs, left)) return null;

    if (top_level_step_operator(context, rhs)) |operator| {
        if (shifted_cursor_update(context, left, rhs, operator)) |update| return update;
    }

    if (context.tokens[rhs.start].kind != .identifier) return null;
    return .{ .base = rhs, .cursor = left.*, .rhs = rhs, .shift = .none };
}

fn shifted_cursor_update(
    context: *const Context,
    left: *const Path,
    rhs: TokenRange,
    operator: u32,
) ?CursorUpdate {
    assert(left.count > 0);
    assert(operator >= rhs.start);
    assert(operator < rhs.end);

    const base = unwrapped_parens(context, .{ .end = operator, .start = rhs.start });
    if (base.start >= base.end) return null;
    if (context.tokens[base.start].kind != .identifier) return null;
    if (expression_exact_path(context, base, left)) return null;

    const amount = rhs_step_amount(context, .{ .end = rhs.end, .start = operator + 1 });
    if (amount != .positive_constant) return null;

    const text = context.text(context.tokens[operator]);
    if (std.mem.eql(u8, text, plus_mark)) {
        return .{ .base = base, .cursor = left.*, .rhs = rhs, .shift = .plus_const };
    }

    if (std.mem.eql(u8, text, minus_mark)) {
        return .{ .base = base, .cursor = left.*, .rhs = rhs, .shift = .minus_const };
    }

    if (std.mem.eql(u8, text, minus_saturating_mark)) {
        return .{ .base = base, .cursor = left.*, .rhs = rhs, .shift = .minus_saturating };
    }

    return null;
}

fn unwrap_int_cast(context: *const Context, range: TokenRange) TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (range.start + 3 >= range.end) return range;

    const first = context.tokens[range.start];
    if (first.kind != .identifier) return range;
    if (!std.mem.eql(u8, context.text(first), int_cast_builtin)) return range;
    if (!context.tokens[range.start + 1].is_punctuation(.paren_open)) return range;

    const close = context.pairs.partner_of(range.start + 1) orelse return range;
    if (close + 1 != range.end) return range;
    return unwrapped_parens(context, .{ .end = close, .start = range.start + 2 });
}

fn top_level_step_operator(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, offset| {
        if (control.opens_a_nesting(context, token)) depth += 1;
        if (control.closes_a_nesting(context, token)) depth -|= 1;
        if (depth > 0) continue;
        if (offset == range.start) continue;
        if (!token.is_punctuation(.other)) continue;

        const text = context.text(token);
        if (scan.word_in(&rising_operators, text)) return @intCast(offset);
        if (scan.word_in(&falling_operators, text)) return @intCast(offset);
    }

    return null;
}

fn const_initializer_in(
    context: *const Context,
    range: TokenRange,
    name: []const u8,
) ?TokenRange {
    assert(range.start <= range.end);
    assert(name.len > 0);

    var cursor = range.start;

    for (0..range.end - range.start) |_| {
        if (cursor >= range.end) break;

        if (nested_skip(context, .{ .cursor = cursor, .end = range.end })) |after| {
            cursor = after;

            continue;
        }

        const token = context.tokens[cursor];

        if (token.kind == .block_start) {
            cursor = block_end_after(context, .{ .limit = range.end, .start = cursor });

            continue;
        }

        if (token.is_keyword(.constant)) {
            if (const_initializer_at(
                context,
                .{ .cursor = cursor, .end = range.end },
                name,
            )) |init_range| {
                return init_range;
            }
        }

        cursor += 1;
    }

    return null;
}

fn const_initializer_at(
    context: *const Context,
    options: struct { cursor: u32, end: u32 },
    name: []const u8,
) ?TokenRange {
    assert(options.cursor < options.end);
    assert(name.len > 0);

    const ident = significant_in_range(context, .{
        .end = options.end,
        .start = options.cursor + 1,
    }) orelse return null;

    if (context.tokens[ident].kind != .identifier) return null;
    if (!std.mem.eql(u8, context.text(context.tokens[ident]), name)) return null;

    const after_type = skip_type_annotation(context, .{
        .end = options.end,
        .grouped = false,
        .start = ident + 1,
    }) orelse return null;

    const assigned = significant_in_range(context, .{
        .end = options.end,
        .start = after_type,
    }) orelse return null;

    if (!context.tokens[assigned].is_punctuation(.assign)) return null;

    const rhs_end = expression_end(context, .{ .end = options.end, .start = assigned + 1 });
    return .{ .end = rhs_end, .start = assigned + 1 };
}

pub fn expression_end(context: *const Context, range: TokenRange) u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, offset| {
        if (control.opens_a_nesting(context, token)) {
            depth += 1;

            continue;
        }

        if (control.closes_a_nesting(context, token)) {
            if (depth == 0) return @intCast(offset);

            depth -= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.semicolon)) return @intCast(offset);
        if (token.is_punctuation(.comma)) return @intCast(offset);

        if (token.kind == .newline) {
            if (!context.grammar.statements_end_with_semicolon) return @intCast(offset);
        }
    }

    return range.end;
}

fn is_python_keyword_assign(context: *const Context, range: TokenRange) bool {
    assert(range.start <= range.end);
    assert(range.end < context.tokens.len);

    if (context.front.language != .python) return false;

    var depth: u32 = 0;

    for (0..range.end - range.start) |step| {
        const cursor = range.end - 1 - @as(u32, @intCast(step));
        const token = context.tokens[cursor];

        if (token.closes_a_group()) {
            depth += 1;
        } else if (token.opens_a_group()) {
            if (depth == 0) return true;

            depth -= 1;
        } else {}
    }

    return false;
}

fn assign_step(context: *const Context, left: *const Path, right: TokenRange) ?StepInfo {
    assert(left.count > 0);
    assert(right.end <= context.tokens.len);

    const end = expression_end(context, right);

    const first = significant_in_range(context, .{ .end = end, .start = right.start }) orelse
        return null;

    const parsed = read_path_span(context, .{ .end = end, .start = first }) orelse return null;
    if (!parsed.path.equal(left)) return null;

    const operator = significant_in_range(context, .{ .end = end, .start = parsed.end }) orelse
        return null;

    const token = context.tokens[operator];
    if (!token.is_punctuation(.other)) return null;

    const text = context.text(token);
    const rising = scan.word_in(&rising_operators, text);

    if (!rising) {
        const falling = scan.word_in(&falling_operators, text);
        if (!falling) return null;
    }

    const amount = rhs_step_amount(context, .{ .end = end, .start = operator + 1 });
    if (amount == .zero) return null;
    return .{
        .constant = amount == .positive_constant,
        .rising = rising,
        .wraps = scan.word_in(&wrapping_operators, text),
    };
}

fn rhs_step_amount(context: *const Context, range: TokenRange) StepAmount {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const end = expression_end(context, range);
    const held = unwrapped_parens(context, .{ .end = end, .start = range.start });
    if (held.start >= held.end) return .other;
    return step_amounts.amount_of(context, held);
}

pub fn is_loop_local(context: *const Context, loop: Loop, path: *const Path) bool {
    assert(loop.body.start <= loop.body.end);
    assert(path.count > 0);

    if (local_in_body(context, loop.body, path)) return true;
    if (path.count != 1) return false;
    return captured_in_header(context, loop, path.segments[0]);
}

fn captured_in_header(context: *const Context, loop: Loop, name: []const u8) bool {
    assert(loop.body.end <= context.tokens.len);
    assert(name.len > 0);

    if (context.front.language == .zig) {
        if (loop.condition.end > loop.body.start) return false;

        const raw: TokenRange = .{ .end = loop.body.start, .start = loop.condition.end };

        for (raw.start..raw.end) |position| {
            const open: u32 = @intCast(position);
            if (!control.captures(context, open)) continue;

            const closed = capture_close(context, open) orelse break;

            for (context.tokens[open + 1 .. @min(closed, raw.end)]) |token| {
                if (token.kind != .identifier) continue;
                if (std.mem.eql(u8, context.text(token), name)) return true;
            }

            break;
        }

        return false;
    }

    if (context.front.language == .python) {
        for (loop.condition.start..loop.condition.end) |position| {
            const index: u32 = @intCast(position);
            const token = context.tokens[index];
            if (token.kind != .identifier) continue;
            if (!std.mem.eql(u8, context.text(token), name)) continue;
            if (index + 1 >= loop.condition.end) continue;
            if (is_walrus(context, context.tokens[index + 1])) return true;
        }

        return false;
    }

    if (context.front.language == .rust) {
        const assigned = control.top_level_punctuation(context, loop.condition, .assign) orelse
            return false;

        for (context.tokens[loop.condition.start..assigned]) |token| {
            if (token.kind != .identifier) continue;
            if (std.mem.eql(u8, context.text(token), name)) return true;
        }
    }

    if (javascript_loops.captured_in_condition(context, loop.condition, name)) return true;

    return false;
}

fn path_in_range(context: *const Context, range: TokenRange, target: *const Path) bool {
    assert(range.start <= range.end);
    assert(target.count > 0);

    for (range.start..range.end) |position| {
        const offset: u32 = @intCast(position);
        if (!is_a_segment(context, offset)) continue;
        if (follows_a_separator(context, offset)) continue;
        if (opens_a_path(context, .{ .end = range.end, .offset = offset })) continue;
        if (calls_a_builtin(context, offset)) continue;

        const parsed = read_path_span(context, .{ .end = range.end, .start = offset }) orelse
            continue;
        if (parsed.path.equal(target)) return true;
    }

    return false;
}

fn local_in_body(context: *const Context, body: TokenRange, path: *const Path) bool {
    assert(body.start <= body.end);
    assert(path.count > 0);

    if (path.count != 1) return false;

    const name = path.segments[0];
    var cursor = body.start;

    for (0..body.end - body.start) |_| {
        if (cursor >= body.end) break;

        if (nested_skip(context, .{ .cursor = cursor, .end = body.end })) |after| {
            cursor = after;

            continue;
        }

        if (matches_local_declaration(context, cursor, body, name)) return true;

        cursor += 1;
    }

    return false;
}

fn matches_local_declaration(
    context: *const Context,
    cursor: u32,
    body: TokenRange,
    name: []const u8,
) bool {
    assert(cursor >= body.start);
    assert(cursor < body.end);
    assert(name.len > 0);

    const token = context.tokens[cursor];
    if (token.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(token), name)) return false;
    if (follows_a_separator(context, cursor)) return false;
    return declares_identifier(context, cursor, body);
}

fn declares_identifier(context: *const Context, index: u32, body: TokenRange) bool {
    assert(index >= body.start);
    assert(index < body.end);

    if (index + 1 < body.end) {
        if (context.tokens[index + 1].is_punctuation(.assign_declare)) return true;
    }

    const previous = context.significant_before(index) orelse return false;
    if (previous < body.start) return false;

    const token = context.tokens[previous];
    if (token.is_keyword(.constant)) return true;
    if (token.is_keyword(.declare)) return true;
    if (!token.is_keyword(.mutable)) return false;
    if (context.front.language != .rust) return true;

    const before = context.significant_before(previous) orelse return false;
    if (before < body.start) return false;
    return context.tokens[before].is_keyword(.declare);
}

pub fn read_path_span(context: *const Context, range: TokenRange) ?PathSpan {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (javascript_loops.is_javascript(context)) {
        return javascript_loops.read_path_span(context, range);
    }

    if (range.start >= range.end) return null;
    if (!is_a_segment(context, range.start)) return null;

    var path: Path = .{ .count = 1, .segments = undefined };
    var cursor = range.start + 1;

    path.segments[0] = context.text(context.tokens[range.start]);

    for (0..chain_length_max) |_| {
        if (cursor >= range.end) break;

        const token = context.tokens[cursor];

        if (dereferences(context, token)) {
            cursor += 1;

            continue;
        }

        if (!dots_only(context, token)) break;
        if (cursor + 1 >= range.end) break;

        const next = context.tokens[cursor + 1];

        if (unwraps(context, next)) {
            cursor += 2;

            continue;
        }

        if (!is_member_token(next)) break;
        if (path.count == path_segment_count_max) return null;

        path.segments[path.count] = context.text(next);
        path.count += 1;
        cursor += 2;
    }

    return .{ .end = cursor, .path = path };
}

pub fn read_path_before(context: *const Context, range: TokenRange) ?Path {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (javascript_loops.path_wrapped_before(context, range)) |wrapped| return wrapped;

    var cursor = significant_last_in(context, range) orelse return null;
    var reversed: [path_segment_count_max][]const u8 = undefined;
    var count: u8 = 0;

    for (0..chain_length_max) |_| {
        const token = context.tokens[cursor];
        const postfix = dereferences(context, token) or
            javascript_loops.is_non_null_bang(context, token);

        if (postfix) {
            if (cursor == range.start) return null;

            cursor = significant_last_in(context, .{ .end = cursor, .start = range.start }) orelse
                return null;

            continue;
        }

        if (unwraps(context, token)) {
            const dot = significant_last_in(context, .{
                .end = cursor,
                .start = range.start,
            }) orelse return null;

            if (!dots_only(context, context.tokens[dot])) return null;

            cursor = significant_last_in(context, .{ .end = dot, .start = range.start }) orelse
                return null;

            continue;
        }

        if (!is_member_token(token)) {
            if (!javascript_loops.is_this(context, token)) return null;
        }

        if (count == path_segment_count_max) return null;

        reversed[count] = context.text(token);
        count += 1;

        const before = significant_last_in(context, .{
            .end = cursor,
            .start = range.start,
        }) orelse break;

        if (!javascript_loops.is_member_dot(context, context.tokens[before])) break;

        cursor = significant_last_in(context, .{ .end = before, .start = range.start }) orelse
            return null;
    }

    if (count == 0) return null;

    const root_token = context.tokens[cursor];

    if (root_token.kind != .identifier) {
        if (!javascript_loops.is_this(context, root_token)) return null;
    }

    if (support.is_literal_constant(reversed[count - 1])) return null;

    return path_from_reversed(reversed[0..count]);
}

fn path_from_reversed(reversed: []const []const u8) Path {
    assert(reversed.len > 0);
    assert(reversed.len <= path_segment_count_max);

    var path: Path = .{ .count = @intCast(reversed.len), .segments = undefined };

    for (0..reversed.len) |position| {
        path.segments[position] = reversed[reversed.len - 1 - position];
    }

    return path;
}

pub fn significant_last_in(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.end;

    for (0..range.end - range.start) |_| {
        cursor -= 1;

        if (Token.is_significant(context.tokens[cursor].kind)) {
            assert(cursor >= range.start);
            assert(cursor < range.end);

            return cursor;
        }
    }

    return null;
}

fn bounds_comparison(
    context: *const Context,
    options: struct {
        condition: TokenRange,
        kind: BoundKind,
        loop: Loop,
        state: *const BodyState,
    },
) bool {
    assert(options.condition.start < options.condition.end);
    assert(options.condition.end <= context.tokens.len);

    const kind = options.kind;
    const splitter: Token.Punctuation = if (kind == .assertion) .ampersand_double else .bar_double;
    const forbidden: Token.Punctuation = if (kind == .assertion) .bar_double else .ampersand_double;
    var pending: [conjunct_count_max]TokenRange = undefined;
    var count: u32 = 1;

    pending[0] = options.condition;

    for (0..conjunct_step_count_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const part = unwrapped_parens(context, pending[count]);
        if (part.start >= part.end) continue;

        if (control.top_level_punctuation(context, part, splitter)) |split| {
            if (count + 2 > conjunct_count_max) return false;

            pending[count] = .{ .end = part.end, .start = split + 1 };
            pending[count + 1] = .{ .end = split, .start = part.start };
            count += 2;

            continue;
        }

        if (control.top_level_punctuation(context, part, forbidden) != null) continue;

        if (term_bounds(context, .{
            .guard_condition = options.condition,
            .kind = kind,
            .loop = options.loop,
            .state = options.state,
            .term = part,
        })) return true;
    }

    return false;
}

fn term_bounds(
    context: *const Context,
    options: struct {
        guard_condition: TokenRange,
        kind: BoundKind,
        loop: Loop,
        state: *const BodyState,
        term: TokenRange,
    },
) bool {
    assert(options.term.start < options.term.end);
    assert(options.term.end <= context.tokens.len);

    const found = top_level_comparison(context, options.term) orelse return false;
    const left = trimmed_range(context, .{ .end = found.index, .start = options.term.start });
    const right = trimmed_range(context, .{ .end = options.term.end, .start = found.index + 1 });
    if (left.start >= left.end) return false;
    if (right.start >= right.end) return false;

    if (state_bounds_sides(context, .{
        .kind = options.kind,
        .left = left,
        .loop = options.loop,
        .relation = found.relation,
        .right = right,
        .state = options.state,
    })) return true;

    if (options.kind != .guard) return false;

    return deadline_bounds_sides(context, .{
        .guard_condition = options.guard_condition,
        .left = left,
        .loop = options.loop,
        .relation = found.relation,
        .right = right,
    });
}

fn state_bounds_sides(
    context: *const Context,
    options: struct {
        kind: BoundKind,
        left: TokenRange,
        loop: Loop,
        relation: Relation,
        right: TokenRange,
        state: *const BodyState,
    },
) bool {
    assert(options.left.start < options.left.end);
    assert(options.right.start < options.right.end);

    const state = options.state;

    for (state.steps.items[0..state.steps.count]) |*step| {
        if (step.kind == .variable) continue;
        if (state.resets.contains(&step.path)) continue;
        if (!state.all_steps.is_monotonic(step)) continue;

        if (step_bounds_sides(context, &.{
            .kind = options.kind,
            .left = options.left,
            .loop = options.loop,
            .relation = options.relation,
            .right = options.right,
            .state = state,
            .step = step,
        })) return true;
    }

    if (state.receivers.count > 0) {
        if (receiver_bounds_sides(context, &.{
            .kind = options.kind,
            .left = options.left,
            .receivers = &state.receivers,
            .relation = options.relation,
            .resets = &state.resets,
            .right = options.right,
        })) return true;
    }

    const tracked = state.containers.count > 0 or state.shrinking_containers.count > 0;

    if (tracked) {
        if (javascript_loops.containers_bound_sides(context, .{
            .kind = options.kind,
            .left = options.left,
            .relation = options.relation,
            .right = options.right,
            .state = state,
        })) return true;
    }

    for (state.cursors.items[0..state.cursors.count]) |*update| {
        if (state.written_twice.contains(&update.cursor)) continue;

        if (cursor_bounds_sides(context, &.{
            .kind = options.kind,
            .left = options.left,
            .relation = options.relation,
            .right = options.right,
            .update = update,
        })) return true;
    }

    return false;
}

fn top_level_comparison(
    context: *const Context,
    range: TokenRange,
) ?struct { index: u32, relation: Relation } {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, offset| {
        if (control.opens_a_nesting(context, token)) depth += 1;
        if (control.closes_a_nesting(context, token)) depth -|= 1;
        if (depth > 0) continue;

        if (relation_of(context, token)) |relation| {
            return .{ .index = @intCast(offset), .relation = relation };
        }
    }

    return null;
}

fn relation_of(context: *const Context, token: Token) ?Relation {
    assert(token.length > 0);
    assert(token.end() <= context.source.len);

    const punctuation = switch (token.kind) {
        .punctuation => |punctuation| punctuation,
        else => return null,
    };

    return switch (punctuation) {
        .equal => .equal,
        .greater => if (token.length == 1) .greater else null,
        .greater_equal => .greater_equal,
        .less => if (token.length == 1) .less else null,
        .less_equal => .less_equal,
        .not_equal => .not_equal,
        else => null,
    };
}

fn step_bounds_sides(
    context: *const Context,
    options: *const struct {
        kind: BoundKind,
        left: TokenRange,
        loop: Loop,
        relation: Relation,
        right: TokenRange,
        state: *const BodyState,
        step: *const Step,
    },
) bool {
    assert(options.left.start < options.left.end);
    assert(options.right.start < options.right.end);

    const is_less = options.relation == .less or options.relation == .less_equal;
    const is_greater = options.relation == .greater or options.relation == .greater_equal;

    const left_matches = switch (options.kind) {
        .assertion => if (options.step.rising) is_less else is_greater,
        .guard => if (options.step.rising) is_greater else is_less,
    };

    const right_matches = switch (options.kind) {
        .assertion => if (options.step.rising) is_greater else is_less,
        .guard => if (options.step.rising) is_less else is_greater,
    };

    const equality = if (options.kind == .assertion)
        options.relation == .not_equal
    else
        options.relation == .equal;

    const bounds_right = left_matches or equality;

    if (bounds_right) {
        if (expression_matches_path(context, options.left, &options.step.path)) {
            if (!loop_bounds.written_in_loop(context, options.loop, options.state, options.right)) {
                return true;
            }
        }
    }

    const bounds_left = right_matches or equality;

    if (bounds_left) {
        if (expression_matches_path(context, options.right, &options.step.path)) {
            if (!loop_bounds.written_in_loop(context, options.loop, options.state, options.left)) {
                return true;
            }
        }
    }

    return false;
}

fn receiver_bounds_sides(
    context: *const Context,
    options: *const struct {
        kind: BoundKind,
        left: TokenRange,
        receivers: *const PathList,
        relation: Relation,
        resets: *const PathList,
        right: TokenRange,
    },
) bool {
    assert(options.left.start < options.left.end);
    assert(options.right.start < options.right.end);

    const is_less = options.relation == .less or options.relation == .less_equal;
    const is_greater = options.relation == .greater or options.relation == .greater_equal;
    const left_matches = if (options.kind == .assertion) is_less else is_greater;
    const right_matches = if (options.kind == .assertion) is_greater else is_less;

    if (left_matches) {
        if (expression_is_receiver_field(context, .{
            .expression = options.left,
            .receivers = options.receivers,
            .resets = options.resets,
        })) return true;
    }

    if (right_matches) {
        if (expression_is_receiver_field(context, .{
            .expression = options.right,
            .receivers = options.receivers,
            .resets = options.resets,
        })) return true;
    }

    return false;
}

fn expression_is_receiver_field(
    context: *const Context,
    options: struct {
        expression: TokenRange,
        receivers: *const PathList,
        resets: *const PathList,
    },
) bool {
    assert(options.expression.start < options.expression.end);
    assert(options.receivers.count > 0);

    const held = unwrapped_parens(context, options.expression);
    if (held.start >= held.end) return false;

    const parsed = read_path_span(context, held) orelse return false;

    if (significant_in_range(context, .{ .end = held.end, .start = parsed.end }) != null) {
        return false;
    }

    if (options.resets.contains(&parsed.path)) return false;

    for (options.receivers.items[0..options.receivers.count]) |*receiver| {
        if (options.resets.contains(receiver)) continue;
        if (parsed.path.count <= receiver.count) continue;
        if (Path.starts_with(.{ .full = &parsed.path, .prefix = receiver })) return true;
    }

    return false;
}

pub fn container_bounds_sides(
    context: *const Context,
    options: struct {
        containers: *const PathList,
        kind: BoundKind,
        left: TokenRange,
        relation: Relation,
        right: TokenRange,
    },
) bool {
    assert(options.left.start < options.left.end);
    assert(options.right.start < options.right.end);

    const is_less = options.relation == .less or options.relation == .less_equal;
    const is_greater = options.relation == .greater or options.relation == .greater_equal;

    const left_matches = switch (options.kind) {
        .assertion => is_less,
        .guard => is_greater or options.relation == .equal,
    };

    if (left_matches) {
        if (expression_is_container_size(context, options.left, options.containers)) return true;
    }

    const right_matches = switch (options.kind) {
        .assertion => is_greater,
        .guard => is_less or options.relation == .equal,
    };

    if (right_matches) {
        if (expression_is_container_size(context, options.right, options.containers)) return true;
    }

    return false;
}

fn cursor_bounds_sides(
    context: *const Context,
    options: *const struct {
        kind: BoundKind,
        left: TokenRange,
        relation: Relation,
        right: TokenRange,
        update: *const CursorUpdate,
    },
) bool {
    assert(options.left.start < options.left.end);
    assert(options.right.start < options.right.end);

    const oriented: struct {
        expression: TokenRange,
        relation: Relation,
    } = if (expression_exact_path(context, options.right, &options.update.cursor))
        .{ .expression = options.left, .relation = options.relation }
    else if (expression_exact_path(context, options.left, &options.update.cursor))
        .{
            .expression = options.right,
            .relation = switch (options.relation) {
                .equal => .equal,
                .greater => .less,
                .greater_equal => .less_equal,
                .less => .greater,
                .less_equal => .greater_equal,
                .not_equal => .not_equal,
            },
        }
    else
        return false;

    const held = unwrapped_parens(context, oriented.expression);
    if (held.start >= held.end) return false;

    if (ranges_equal_tokens(context, .{ .left = held, .right = options.update.rhs })) {
        const direct = switch (options.kind) {
            .assertion => oriented.relation == .less or oriented.relation == .greater,
            .guard => oriented.relation == .greater_equal or oriented.relation == .less_equal,
        };

        if (direct) return true;
    }

    if (options.update.shift == .none) return false;
    if (!ranges_equal_tokens(context, .{ .left = held, .right = options.update.base })) {
        return false;
    }

    return switch (options.update.shift) {
        .plus_const => switch (options.kind) {
            .assertion => oriented.relation == .greater or oriented.relation == .greater_equal,
            .guard => oriented.relation == .less or oriented.relation == .less_equal,
        },
        .minus_const => switch (options.kind) {
            .assertion => oriented.relation == .less or oriented.relation == .less_equal,
            .guard => oriented.relation == .greater or oriented.relation == .greater_equal,
        },
        .minus_saturating => switch (options.kind) {
            .assertion => oriented.relation == .less,
            .guard => oriented.relation == .greater_equal,
        },
        .none => unreachable,
    };
}

fn expression_exact_path(
    context: *const Context,
    expression: TokenRange,
    target: *const Path,
) bool {
    assert(expression.start < expression.end);
    assert(target.count > 0);

    const held = unwrapped_parens(context, expression);
    if (held.start >= held.end) return false;

    const parsed = read_path_span(context, held) orelse return false;
    if (!parsed.path.equal(target)) return false;
    return significant_in_range(context, .{ .end = held.end, .start = parsed.end }) == null;
}

fn deadline_bounds_sides(
    context: *const Context,
    options: struct {
        guard_condition: TokenRange,
        left: TokenRange,
        loop: Loop,
        relation: Relation,
        right: TokenRange,
    },
) bool {
    assert(options.left.start < options.left.end);
    assert(options.right.start < options.right.end);

    const is_less = options.relation == .less or options.relation == .less_equal;
    const is_greater = options.relation == .greater or options.relation == .greater_equal;

    if (is_greater) {
        if (clock_expression(context, options.left)) |clock| {
            return deadline_sides_clean(context, &.{
                .bound = options.right,
                .clock = &clock,
                .loop = options.loop,
                .skip = options.guard_condition,
            });
        }
    }

    if (is_less) {
        if (clock_expression(context, options.right)) |clock| {
            return deadline_sides_clean(context, &.{
                .bound = options.left,
                .clock = &clock,
                .loop = options.loop,
                .skip = options.guard_condition,
            });
        }
    }

    return false;
}

fn deadline_sides_clean(
    context: *const Context,
    options: *const struct {
        bound: TokenRange,
        clock: *const ClockSide,
        loop: Loop,
        skip: TokenRange,
    },
) bool {
    assert(options.bound.start < options.bound.end);
    assert(options.skip.end <= context.tokens.len);

    if (clock_expression(context, options.bound) != null) return false;

    if (range_written_outside(context, options.loop, .{
        .range = options.bound,
        .skip = options.skip,
    })) {
        return false;
    }

    if (options.clock.elapsed_start) |start_range| {
        if (range_written_outside(context, options.loop, .{
            .range = start_range,
            .skip = options.skip,
        })) {
            return false;
        }
    }

    if (options.clock.timer) |*timer| {
        if (path_written_outside(context, &.{
            .allow_read_method = true,
            .loop = options.loop,
            .path = timer,
            .skip = options.skip,
        })) return false;
    }

    return true;
}

fn clock_expression(context: *const Context, range: TokenRange) ?ClockSide {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const held = unwrapped_parens(context, range);
    if (held.start >= held.end) return null;

    if (top_level_minus(context, held)) |minus| {
        const left_part = unwrapped_parens(context, .{ .end = minus, .start = held.start });
        const right_part = unwrapped_parens(context, .{ .end = held.end, .start = minus + 1 });
        if (left_part.start >= left_part.end) return null;
        if (right_part.start >= right_part.end) return null;

        const clock = clock_call_in(context, left_part) orelse return null;

        return .{
            .elapsed_start = right_part,
            .timer = clock.timer,
        };
    }

    return clock_call_in(context, held);
}

fn top_level_minus(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[range.start..range.end], range.start..) |token, offset| {
        if (control.opens_a_nesting(context, token)) depth += 1;
        if (control.closes_a_nesting(context, token)) depth -|= 1;
        if (depth > 0) continue;
        if (offset == range.start) continue;
        if (!token.is_punctuation(.other)) continue;
        if (std.mem.eql(u8, context.text(token), minus_mark)) return @intCast(offset);
    }

    return null;
}

fn clock_call_in(context: *const Context, held: TokenRange) ?ClockSide {
    assert(held.start < held.end);
    assert(held.end <= context.tokens.len);

    const open = paren_open_first(context, held) orelse return null;
    if (open <= held.start) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    if (close >= held.end) return null;
    if (!valid_clock_suffix(context, .{ .end = held.end, .start = close + 1 })) return null;

    const callee = open - 1;
    if (context.tokens[callee].kind != .identifier) return null;

    return switch (context.front.language) {
        .javascript, .typescript => javascript_loops.clock_call(context, .{
            .callee = callee,
            .close = close,
            .open = open,
            .start = held.start,
        }),
        .python => python_clock_call(context, .{
            .callee = callee,
            .close = close,
            .open = open,
            .start = held.start,
        }),
        .zig => zig_clock_call(context, .{
            .callee = callee,
            .close = close,
            .open = open,
            .start = held.start,
        }),
        else => null,
    };
}

fn paren_open_first(context: *const Context, range: TokenRange) ?u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    for (context.tokens[range.start..range.end], range.start..) |token, offset| {
        if (token.is_punctuation(.paren_open)) return @intCast(offset);
    }

    return null;
}

fn valid_clock_suffix(context: *const Context, suffix: TokenRange) bool {
    assert(suffix.start <= suffix.end);
    assert(suffix.end <= context.tokens.len);

    const first = significant_in_range(context, suffix) orelse return true;
    if (!dots_only(context, context.tokens[first])) return false;

    const member = significant_in_range(context, .{ .end = suffix.end, .start = first + 1 }) orelse
        return false;

    if (context.tokens[member].kind != .identifier) return false;

    const after = significant_in_range(context, .{ .end = suffix.end, .start = member + 1 }) orelse
        return true;

    if (!context.tokens[after].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(after) orelse return false;
    if (close >= suffix.end) return false;
    if (significant_in_range(context, .{ .end = close, .start = after + 1 }) != null) return false;
    return significant_in_range(context, .{ .end = suffix.end, .start = close + 1 }) == null;
}

fn python_clock_call(
    context: *const Context,
    options: struct { callee: u32, close: u32, open: u32, start: u32 },
) ?ClockSide {
    assert(context.front.language == .python);
    assert(options.callee >= options.start);
    assert(options.close > options.open);

    const no_arguments = significant_in_range(context, .{
        .end = options.close,
        .start = options.open + 1,
    }) == null;

    if (no_arguments) {
        if (python_import_member(context, options.callee, time_module)) |member| {
            if (scan.word_in(&python_time_clocks, member)) {
                const exact = options.callee == options.start or
                    (options.callee == options.start + 2 and
                        dots_only(context, context.tokens[options.callee - 1]));

                if (exact) return .{};
            }
        }
    }

    if (!std.mem.eql(u8, context.text(context.tokens[options.callee]), now_word)) return null;
    if (options.callee < options.start + 2) return null;
    if (!dots_only(context, context.tokens[options.callee - 1])) return null;

    const receiver = options.callee - 2;
    if (context.tokens[receiver].kind != .identifier) return null;

    if (receiver == options.start) {
        if (!python_names_clock_owner(context, receiver)) return null;
        return .{};
    }

    if (receiver == options.start + 2) {
        if (!dots_only(context, context.tokens[receiver - 1])) return null;
        if (!std.mem.eql(u8, context.text(context.tokens[receiver]), datetime_module)) return null;
        if (!python_imports_module(context, options.start, datetime_module)) return null;
        return .{};
    }

    return null;
}

fn python_names_clock_owner(context: *const Context, index: u32) bool {
    assert(context.front.language == .python);
    assert(index < context.tokens.len);

    if (python_import_member(context, index, datetime_module)) |member| {
        if (std.mem.eql(u8, member, datetime_module)) return true;
    }

    if (python_import_member(context, index, django_utilities_module)) |member| {
        if (std.mem.eql(u8, member, timezone_word)) return true;
    }

    if (python_imports_module(context, index, django_timezone_module)) return true;

    const token = context.tokens[index];
    if (context.front.bindings().reference_bound_named(token.span()) != null) return false;

    const text = context.text(token);
    if (std.mem.eql(u8, text, datetime_module)) return true;
    return std.mem.eql(u8, text, timezone_word);
}

fn zig_clock_call(
    context: *const Context,
    options: struct { callee: u32, close: u32, open: u32, start: u32 },
) ?ClockSide {
    assert(context.front.language == .zig);
    assert(options.callee >= options.start);
    assert(options.close > options.open);

    const name = context.text(context.tokens[options.callee]);

    const no_arguments = significant_in_range(context, .{
        .end = options.close,
        .start = options.open + 1,
    }) == null;

    if (options.callee == options.start) {
        if (!no_arguments) return null;
        if (!scan.word_in(&zig_bare_clocks, name)) return null;
        return .{};
    }

    if (options.callee < options.start + 2) return null;
    if (!dots_only(context, context.tokens[options.callee - 1])) return null;

    const prefix = read_path_span(context, .{
        .end = options.callee - 1,
        .start = options.start,
    }) orelse return null;

    if (significant_in_range(context, .{
        .end = options.callee - 1,
        .start = prefix.end,
    }) != null) return null;

    const last = prefix.path.segments[prefix.path.count - 1];

    if (std.mem.eql(u8, name, now_word)) {
        if (!std.mem.eql(u8, last, timestamp_type)) return null;
        return .{};
    }

    if (!no_arguments) return null;

    if (scan.word_in(&zig_time_clocks, name)) {
        if (!std.mem.eql(u8, last, time_module)) return null;
        return .{};
    }

    if (!scan.word_in(&zig_timer_methods, name)) return null;

    const is_timer = std.mem.eql(u8, last, timer_word) or std.mem.endsWith(u8, last, timer_suffix);
    if (!is_timer) return null;
    return .{ .timer = prefix.path };
}

fn range_written_outside(
    context: *const Context,
    loop: Loop,
    ranges: struct { range: TokenRange, skip: TokenRange },
) bool {
    assert(ranges.range.start < ranges.range.end);
    assert(ranges.range.end <= context.tokens.len);

    for (ranges.range.start..ranges.range.end) |position| {
        const offset: u32 = @intCast(position);
        if (!is_a_segment(context, offset)) continue;
        if (follows_a_separator(context, offset)) continue;
        if (opens_a_path(context, .{ .end = ranges.range.end, .offset = offset })) continue;
        if (calls_a_builtin(context, offset)) continue;

        const parsed = read_path_span(context, .{
            .end = ranges.range.end,
            .start = offset,
        }) orelse continue;

        if (path_written_outside(context, &.{
            .allow_read_method = false,
            .loop = loop,
            .path = &parsed.path,
            .skip = ranges.skip,
        })) return true;
    }

    return false;
}

fn path_written_outside(
    context: *const Context,
    options: *const struct {
        allow_read_method: bool,
        loop: Loop,
        path: *const Path,
        skip: TokenRange,
    },
) bool {
    assert(options.path.count > 0);
    assert(options.loop.body.end <= context.tokens.len);

    if (is_loop_local(context, options.loop, options.path)) return true;
    if (rebound_in_body(context, options.loop, options.path)) return true;

    const target: WriteTarget = .{
        .allow_read_method = options.allow_read_method,
        .loop = options.loop,
        .path = options.path,
    };

    const tail = continue_expression_range(context, options.loop);
    if (written_in_region(context, &target, tail)) return true;

    const before_end = @min(options.skip.start, options.loop.body.end);

    if (options.loop.body.start < before_end) {
        const before: TokenRange = .{ .end = before_end, .start = options.loop.body.start };
        if (written_in_region(context, &target, before)) return true;
    }

    const after_start = @max(options.skip.end, options.loop.body.start);

    if (after_start < options.loop.body.end) {
        const after: TokenRange = .{ .end = options.loop.body.end, .start = after_start };
        if (written_in_region(context, &target, after)) return true;
    }

    return false;
}

pub fn rebound_in_body(context: *const Context, loop: Loop, path: *const Path) bool {
    assert(path.count > 0);
    assert(loop.body.end <= context.tokens.len);

    if (!binds_by_rows(context)) return false;
    if (loop.body.start >= loop.body.end) return false;

    const first = context.tokens[loop.body.start].offset;
    const last = context.tokens[loop.body.end - 1].end();

    return binds_within(context, path.segments[0], .{
        .span = .between(.{ .start = first, .stop = last }),
        .statement = context.tokens[loop.index].offset,
    });
}

fn binds_within(
    context: *const Context,
    name: []const u8,
    options: struct { span: Span, statement: u32 },
) bool {
    const bindings = context.front.bindings();

    assert(name.len > 0);
    assert(options.span.end() <= context.source.len);

    var declared = context.bindings_within(name, options.span);

    for (0..bindings.count()) |_| {
        const scope = bindings.at(declared.next() orelse return false).scope;
        if (encloses(context, .{ .offset = options.statement, .scope = scope })) return true;
    }

    return false;
}

fn written_in_region(
    context: *const Context,
    target: *const WriteTarget,
    range: TokenRange,
) bool {
    assert(target.path.count > 0);
    assert(range.end <= context.tokens.len);

    if (range.start >= range.end) return false;

    if (!target.allow_read_method) {
        return written_in(
            context,
            &.{ .loop = target.loop, .path = target.path },
            .{ .mutates = true, .range = range },
        );
    }

    const rows_rebind = binds_by_rows(context);
    const root = target.path.segments[0];

    for (range.start..range.end) |position| {
        const offset: u32 = @intCast(position);
        if (!names_root(context, offset, root)) continue;
        if (shadowed(context, .{ .loop = target.loop, .offset = offset })) continue;

        if (calls_timer_read_only(context, &.{
            .offset = offset,
            .path = target.path,
            .range = range,
        })) continue;

        const site: Site = .{
            .mutates = true,
            .offset = offset,
            .range = range,
            .rows_rebind = rows_rebind,
        };

        if (writes_path_at(context, target.path, site)) return true;
    }

    return false;
}

fn calls_timer_read_only(
    context: *const Context,
    options: *const struct { offset: u32, path: *const Path, range: TokenRange },
) bool {
    assert(options.path.count > 0);
    assert(options.offset < options.range.end);

    const parsed = read_path_span(context, .{
        .end = options.range.end,
        .start = options.offset,
    }) orelse return false;

    if (parsed.path.count != options.path.count + 1) return false;
    if (!Path.starts_with(.{ .full = &parsed.path, .prefix = options.path })) return false;

    const method = parsed.path.segments[parsed.path.count - 1];
    if (!std.mem.eql(u8, method, read_word)) return false;
    if (parsed.end >= options.range.end) return false;
    return context.tokens[parsed.end].is_punctuation(.paren_open);
}

fn expression_matches_path(
    context: *const Context,
    expression: TokenRange,
    target: *const Path,
) bool {
    assert(expression.start < expression.end);
    assert(target.count > 0);

    const held = unwrapped_parens(context, expression);
    if (held.start >= held.end) return false;
    if (javascript_loops.matches_unary_step_expression(context, held, target)) return true;
    if (matches_assign_step_expression(context, held, target)) return true;

    const parsed = read_path_span(context, held) orelse return false;
    if (!parsed.path.equal(target)) return false;

    const next = significant_in_range(context, .{ .end = held.end, .start = parsed.end }) orelse
        return true;

    const text = context.text(context.tokens[next]);
    if (!scan.word_in(&step_words, text)) return false;

    const right = significant_in_range(context, .{ .end = held.end, .start = next + 1 }) orelse
        return false;

    if (!is_member_token(context.tokens[right])) return false;
    return significant_in_range(context, .{ .end = held.end, .start = right + 1 }) == null;
}

fn matches_assign_step_expression(
    context: *const Context,
    held: TokenRange,
    target: *const Path,
) bool {
    assert(held.start < held.end);
    assert(target.count > 0);

    const parsed = read_path_span(context, held) orelse return false;
    if (!parsed.path.equal(target)) return false;

    const op_index = significant_in_range(context, .{
        .end = held.end,
        .start = parsed.end,
    }) orelse return false;

    const op_token = context.tokens[op_index];
    const right: TokenRange = .{ .end = held.end, .start = op_index + 1 };
    if (expression_end(context, right) != held.end) return false;

    if (op_token.is_punctuation(.other)) {
        const text = context.text(op_token);

        if (!scan.word_in(&rising_assigns, text)) {
            if (!scan.word_in(&falling_assigns, text)) return false;
        }

        return rhs_step_amount(context, right) == .positive_constant;
    }

    if (!op_token.is_punctuation(.assign)) {
        if (!is_walrus(context, op_token)) return false;
    }

    const information = assign_step(context, target, right) orelse return false;

    return information.constant;
}

pub fn expression_is_container_size(
    context: *const Context,
    expression: TokenRange,
    containers: *const PathList,
) bool {
    assert(expression.start < expression.end);
    assert(containers.count > 0);

    const held = unwrapped_parens(context, expression);
    if (held.start >= held.end) return false;

    if (path_in_length_call(context, held)) |inner| {
        for (containers.items[0..containers.count]) |*container| {
            if (Path.starts_with(.{ .full = &inner, .prefix = container })) return true;
        }

        return false;
    }

    const parsed = read_path_span(context, held) orelse return false;
    if (parsed.path.count < 2) return false;
    if (!scan.word_in(&size_words, parsed.path.segments[parsed.path.count - 1])) return false;

    if (significant_in_range(context, .{ .end = held.end, .start = parsed.end })) |after| {
        if (!context.tokens[after].is_punctuation(.paren_open)) return false;

        const closed = context.pairs.partner_of(after) orelse return false;
        if (closed >= held.end) return false;
        if (significant_in_range(context, .{ .end = closed, .start = after + 1 }) != null) {
            return false;
        }

        if (significant_in_range(context, .{ .end = held.end, .start = closed + 1 }) != null) {
            return false;
        }
    }

    for (containers.items[0..containers.count]) |*container| {
        if (Path.starts_with(.{ .full = &parsed.path, .prefix = container })) return true;
    }

    return false;
}

fn path_in_length_call(context: *const Context, held: TokenRange) ?Path {
    assert(held.start < held.end);
    assert(held.end <= context.tokens.len);

    if (held.start + 3 >= held.end) return null;

    const first = context.tokens[held.start];
    if (first.kind != .identifier) return null;
    if (!std.mem.eql(u8, context.text(first), word_length)) return null;
    if (!context.tokens[held.start + 1].is_punctuation(.paren_open)) return null;

    const closed = context.pairs.partner_of(held.start + 1) orelse return null;
    if (closed >= held.end) return null;
    if (significant_in_range(context, .{ .end = held.end, .start = closed + 1 }) != null) {
        return null;
    }

    const inner = significant_in_range(context, .{ .end = closed, .start = held.start + 2 }) orelse
        return null;

    const parsed = read_path_span(context, .{ .end = closed, .start = inner }) orelse return null;
    if (significant_in_range(context, .{ .end = closed, .start = parsed.end }) != null) return null;
    return parsed.path;
}

fn branch_exits_loop(context: *const Context, branch_index: u32, loop: Loop) bool {
    assert(branch_index >= loop.body.start);
    assert(branch_index < loop.body.end);

    const after_header = header_close(context, branch_index);

    if (context.view_at(.branch, context.tokens[branch_index].offset)) |branch_view| {
        if (then_block_of(context, branch_view, after_header)) |block| {
            return block_exits_loop(context, block, loop);
        }
    }

    var after = after_header;

    if (after < context.tokens.len) {
        if (context.tokens[after].is_punctuation(.colon)) after += 1;
    }

    var token_first = control.significant_after(context, after) orelse return false;

    if (context.front.language == .zig) {
        if (control.captures(context, token_first)) {
            const closed = capture_close(context, token_first) orelse return false;

            token_first = control.significant_after(context, closed + 1) orelse return false;
        }
    }

    if (token_first < loop.body.start) return false;
    if (token_first >= loop.body.end) return false;
    return exits_loop_at(context, token_first, loop);
}

fn block_exits_loop(context: *const Context, block: View, loop: Loop) bool {
    assert(block.span().end() <= context.source.len);
    assert(loop.body.end <= context.tokens.len);

    const children = block.children();
    const final_statement = children.last() orelse return false;
    const token_first = context.significant_from(final_statement.span().offset) orelse return false;
    if (token_first < loop.body.start) return false;
    if (token_first >= loop.body.end) return false;
    return exits_loop_at(context, token_first, loop);
}

fn then_block_of(context: *const Context, branch: View, after_header: u32) ?View {
    assert(branch.category() == .branch);
    assert(after_header <= context.tokens.len);

    var bodies = branch.children_of(.block);

    for (0..bodies.remaining) |_| {
        const child = bodies.next() orelse break;
        if (child.span().offset <= branch.span().offset) continue;
        if (javascript_loops.is_else_clause(child)) return null;

        const block_index = context.lexer_index_from(child.span().offset);
        if (has_else_between(context, .{ .end = block_index, .start = after_header })) return null;
        return child;
    }

    return null;
}

fn has_else_between(context: *const Context, range: TokenRange) bool {
    assert(range.start <= context.tokens.len);
    assert(range.end <= context.tokens.len);

    if (range.start >= range.end) return false;

    for (context.tokens[range.start..range.end]) |token| {
        if (token.is_keyword(.branch_else)) return true;
    }

    return false;
}

pub fn exits_loop_at(context: *const Context, index: u32, loop: Loop) bool {
    assert(index >= loop.body.start);
    assert(index < loop.body.end);

    const token = context.tokens[index];
    const text = context.text(token);

    if (token.is_keyword(.@"return")) return true;

    if (token.is_keyword(.other)) {
        if (scan.word_in(&raise_words, text)) return true;
    }

    if (token.is_keyword(.assert)) {
        if (std.mem.eql(u8, text, unreachable_word)) return true;
    }

    if (scan.word_in(&panic_words, text)) return true;
    if (!token.is_keyword(.@"break")) return false;

    if (break_label_after(context, .{ .end = loop.body.end, .index = index })) |name| {
        return !label_defined_in(context, loop.body, index, name);
    }

    return !break_targets_switch(context, index, loop);
}

fn break_label_after(
    context: *const Context,
    options: struct { end: u32, index: u32 },
) ?[]const u8 {
    assert(options.index < options.end);
    assert(options.end <= context.tokens.len);

    const next = significant_in_range(context, .{
        .end = options.end,
        .start = options.index + 1,
    }) orelse return null;

    const token = context.tokens[next];

    if (context.front.language == .zig) {
        if (!token.is_punctuation(.colon)) return null;

        const name = significant_in_range(context, .{
            .end = options.end,
            .start = next + 1,
        }) orelse return null;

        if (context.tokens[name].kind != .identifier) return null;
        return context.text(context.tokens[name]);
    }

    if (context.front.language == .rust) {
        if (!std.mem.eql(u8, context.text(token), lifetime_quote)) return null;
        if (next + 1 >= options.end) return null;
        if (context.tokens[next + 1].kind != .identifier) return null;
        return context.text(context.tokens[next + 1]);
    }

    if (context.line_of(token.offset) != context.line_of(context.tokens[options.index].offset)) {
        return null;
    }

    if (token.kind != .identifier) return null;
    return context.text(token);
}

fn label_defined_in(context: *const Context, body: TokenRange, before: u32, name: []const u8) bool {
    assert(body.start <= before);
    assert(name.len > 0);

    for (body.start..before) |position| {
        const cursor: u32 = @intCast(position);
        const token = context.tokens[cursor];
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (cursor + 1 >= before) continue;
        if (context.tokens[cursor + 1].is_punctuation(.colon)) return true;
    }

    return false;
}

fn break_targets_switch(context: *const Context, index: u32, loop: Loop) bool {
    assert(index >= loop.body.start);
    assert(index < loop.body.end);

    const breaks_switch = switch (context.front.language) {
        .go, .javascript, .odin, .typescript => true,
        else => false,
    };

    if (!breaks_switch) return false;

    const offset = context.tokens[index].offset;
    const match = context.front.enclosing(.match, offset) orelse return false;

    return match.span().offset >= context.tokens[loop.body.start].offset;
}

fn iterates(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.is_keyword(.loop_unbounded)) return false;
    if (std.mem.eql(u8, context.text(token), while_word)) return false;
    if (javascript_loops.is_javascript(context)) return javascript_loops.iterates(context, index);
    if (captures_after_the_header(context, index)) return true;

    const header = control.header_range(context, index);

    assert(header.start <= header.end);

    for (context.tokens[header.start..header.end]) |held| {
        const keyword = switch (held.kind) {
            .keyword => |keyword| keyword,
            else => continue,
        };

        switch (keyword) {
            .constant, .declare => return true,
            .other => if (!is_body_word(context, held)) return true,
            else => {},
        }
    }

    return destructures_a_struct(context, header);
}

fn destructures_a_struct(context: *const Context, header: TokenRange) bool {
    const iteration_word = context.conventions.iteration_word;

    assert(header.start <= header.end);
    assert(header.end <= context.tokens.len);

    if (iteration_word.len == 0) return false;
    if (header.end == context.tokens.len) return false;

    const close = pattern_close(context, header) orelse return false;
    const after = control.significant_after(context, close + 1) orelse return false;

    assert(after > close);

    return std.mem.eql(u8, context.text(context.tokens[after]), iteration_word);
}

fn pattern_close(context: *const Context, header: TokenRange) ?u32 {
    assert(header.start <= header.end);
    assert(header.end < context.tokens.len);

    for (context.tokens[header.start..header.end], header.start..) |token, position| {
        if (!token.opens_a_group()) continue;

        const open: u32 = @intCast(position);
        const group_close = context.pairs.partner_of(open) orelse continue;
        if (group_close <= header.end) continue;

        assert(group_close > open);

        return group_close;
    }

    if (context.tokens[header.end].kind != .block_start) return null;

    const close = context.pairs.partner_of(header.end) orelse return null;
    if (close <= header.end) return null;

    assert(close < context.tokens.len);

    return close;
}

fn captures_after_the_header(context: *const Context, index: u32) bool {
    assert(index <= context.tokens.len);

    const group = control.header_group(context, index) orelse return false;

    assert(group.open > index);
    assert(group.closed > group.open);

    const after = control.significant_after(context, group.closed + 1) orelse return false;

    return control.captures(context, after);
}

fn unreassigned_condition_name(context: *const Context, loop: Loop) ?[]const u8 {
    assert(loop.condition.start < loop.condition.end);
    assert(loop.body.start <= loop.body.end);

    const condition = loop.condition;
    const is_do_while = loop.body.end <= condition.start;

    if (!is_do_while) {
        if (condition.end > loop.body.start) return null;
    }

    if (reads_beyond_a_name(context, condition)) return null;
    if (holds_a_call(context, condition)) return null;

    if (javascript_loops.is_javascript(context)) {
        return javascript_loops.unreassigned_condition_name(context, loop);
    }

    for (condition.start..condition.end) |position| {
        const offset: u32 = @intCast(position);
        if (!is_a_segment(context, offset)) continue;
        if (follows_a_separator(context, offset)) continue;
        if (opens_a_path(context, .{ .end = condition.end, .offset = offset })) continue;
        if (calls_a_builtin(context, offset)) continue;

        const parsed = read_path_span(context, .{ .end = condition.end, .start = offset }) orelse
            continue;
        if (path_written_in_loop(context, loop, &parsed.path)) return null;
    }

    const named = reported_name(context, condition) orelse return null;
    const last = chain_end(context, .{ .end = condition.end, .first = named });

    assert(named < last);
    assert(last <= condition.end);

    const span = stream.span_of_range(context.tokens, .{ .start = named, .until = last });

    return context.span_text(span);
}

fn reads_beyond_a_name(context: *const Context, condition: TokenRange) bool {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    for (context.tokens[condition.start..condition.end]) |token| {
        const beyond = switch (token.kind) {
            .punctuation => |punctuation| switch (punctuation) {
                .assign, .assign_declare => true,
                .colon => is_walrus(context, token),
                else => scan.word_in(&assign_operators, context.text(token)),
            },
            else => false,
        };

        if (beyond) return true;
    }

    return false;
}

fn holds_a_call(context: *const Context, condition: TokenRange) bool {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    if (javascript_loops.holds_a_constructor_call(context, condition)) return true;

    for (condition.start + 1..condition.end) |position| {
        const open: u32 = @intCast(position);

        if (!context.tokens[open].is_punctuation(.paren_open)) continue;
        if (!opens_arguments(context, open)) continue;
        if (!calls_a_builtin(context, open - 1)) return true;
        if (calls_a_runtime_builtin(context, open - 1)) return true;
    }

    return false;
}

pub fn calls_a_builtin(context: *const Context, callee: u32) bool {
    assert(callee < context.tokens.len);

    const token = context.tokens[callee];
    if (token.kind != .identifier) return false;

    const text = context.text(token);

    assert(text.len > 0);
    assert(token.kind == .identifier);

    return text[0] == builtin_mark;
}

fn calls_a_runtime_builtin(context: *const Context, callee: u32) bool {
    assert(callee < context.tokens.len);

    const token = context.tokens[callee];
    if (token.kind != .identifier) return false;

    const text = context.text(token);

    assert(text.len > 0);
    assert(token.kind == .identifier);

    return scan.word_in(&zig_runtime_builtins, text);
}

pub fn is_a_segment(context: *const Context, offset: u32) bool {
    assert(offset < context.tokens.len);

    const token = context.tokens[offset];
    if (javascript_loops.is_this(context, token)) return true;
    if (token.kind != .identifier) return false;

    const text = context.text(token);

    assert(text.len > 0);
    assert(token.kind == .identifier);

    return !support.is_literal_constant(text);
}

pub fn path_written_in_loop(context: *const Context, loop: Loop, path: *const Path) bool {
    assert(path.count > 0);
    assert(loop.condition.end <= loop.body.start or loop.body.end <= loop.condition.start);

    const search: Search = .{ .loop = loop, .path = path };
    const tail: TokenRange = if (loop.condition.end <= loop.body.start)
        .{ .end = loop.body.start, .start = loop.condition.end }
    else
        .{ .end = 0, .start = 0 };

    if (rebound(context, &search)) return true;
    if (written_in(context, &search, .{ .mutates = false, .range = loop.condition })) return true;
    if (written_in(context, &search, .{ .mutates = true, .range = tail })) return true;
    if (written_in(context, &search, .{ .mutates = true, .range = loop.body })) return true;
    return written_by_called_closure(context, &search, tail);
}

fn written_by_called_closure(
    context: *const Context,
    search: *const Search,
    tail: TokenRange,
) bool {
    assert(search.path.count > 0);
    assert(search.loop.body.end <= context.tokens.len);
    assert(tail.start <= tail.end);
    assert(tail.end <= context.tokens.len);

    switch (context.front.language) {
        .go, .javascript, .odin, .python, .rust, .typescript, .zig => {},
        .css, .markup => return false,
    }

    var queue: [closure_calls_max][]const u8 = undefined;
    var count: u32 = 0;

    collect_bare_callees(context, search.loop.body, &queue, &count);
    collect_bare_callees(context, tail, &queue, &count);

    if (count == 0) return false;

    const loop_offset = context.tokens[search.loop.index].offset;
    const root = search.path.segments[0];
    var head: u32 = 0;

    for (0..closure_calls_max) |_| {
        if (head >= count) break;

        const callee = queue[head];
        head += 1;

        var closures = context.listed(&.{ .name = callee, .role = .closure });

        for (0..closures.remaining()) |_| {
            const closure = NameLists.closure_at(context, closures.next() orelse break);

            if (!closure_matches_callee(
                context,
                closure,
                &.{ .callee = callee, .root = root },
                loop_offset,
            )) continue;

            if (closure_writes_path(context, closure, search)) return true;

            if (closure.as_function()) |held| {
                if (held.body()) |body| {
                    const range = body_token_range(context, body);

                    collect_bare_callees(context, range, &queue, &count);
                }
            }
        }
    }

    return false;
}

fn collect_bare_callees(
    context: *const Context,
    range: TokenRange,
    queue: *[closure_calls_max][]const u8,
    count: *u32,
) void {
    assert(range.start <= range.end);
    assert(count.* <= closure_calls_max);

    if (range.start >= range.end) return;

    for (range.start..range.end) |position| {
        const offset: u32 = @intCast(position);
        const token = context.tokens[offset];
        if (token.kind != .identifier) continue;
        if (follows_a_separator(context, offset)) continue;

        if (offset > range.start) {
            const previous = context.tokens[offset - 1];
            if (previous.is_keyword(.function)) continue;
            if (previous.is_keyword(.@"struct")) continue;
        }

        const next = significant_in_range(context, .{
            .end = range.end,
            .start = offset + 1,
        }) orelse continue;

        if (!context.tokens[next].is_punctuation(.paren_open)) continue;

        add_callee_name(context.text(token), queue, count);
    }
}

fn add_callee_name(
    name: []const u8,
    queue: *[closure_calls_max][]const u8,
    count: *u32,
) void {
    assert(name.len > 0);
    assert(count.* <= closure_calls_max);

    for (queue[0..count.*]) |held| {
        if (std.mem.eql(u8, held, name)) return;
    }

    if (count.* == closure_calls_max) return;

    queue[count.*] = name;
    count.* += 1;
}

fn bound_in_a_function(context: *const Context, name: []const u8, offset: u32) bool {
    assert(name.len > 0);
    assert(offset <= context.source.len);

    const bindings = context.front.bindings();
    var namesakes = context.names().bindings_named(name);

    for (0..bindings.count()) |_| {
        const binding = bindings.at(namesakes.next() orelse return false);
        if (!std.mem.eql(u8, context.span_text(binding.name), name)) continue;

        const scope = bindings.scope_at(binding.scope);

        switch (scope.class) {
            .block, .function, .other => {},
            .module, .type => continue,
        }

        if (scope.node >= context.front.node_count()) continue;
        if (context.view(scope.node).span().contains(offset)) return true;
    }

    return false;
}

fn closure_matches_callee(
    context: *const Context,
    closure: View,
    options: *const struct { callee: []const u8, root: []const u8 },
    loop_offset: u32,
) bool {
    assert(options.callee.len > 0);
    assert(loop_offset <= context.source.len);
    assert(options.root.len > 0);

    if (closure.span().contains(loop_offset)) return false;

    const name_token = support.bound_name_of(context, closure) orelse return false;
    if (!std.mem.eql(u8, context.front_text(name_token), options.callee)) return false;

    const owner = closure.ancestor_of(.function) orelse closure.ancestor_of(.lambda);
    if (owner) |parent| return parent.span().contains(loop_offset);
    if (context.function_at(loop_offset) == null) return true;
    if (bound_in_a_function(context, options.callee, loop_offset)) return false;
    return !bound_in_a_function(context, options.root, loop_offset);
}

fn body_token_range(context: *const Context, body: View) TokenRange {
    assert(body.span().end() <= context.source.len);

    const span = body.span();
    const start = context.lexer_index_from(span.offset);
    const end = @min(context.lexer_index_from(span.end()), @as(u32, @intCast(context.tokens.len)));

    assert(start <= end);

    return .{ .end = end, .start = start };
}

fn closure_writes_path(context: *const Context, closure: View, search: *const Search) bool {
    assert(search.path.count > 0);
    assert(closure.span().end() <= context.source.len);

    const held = closure.as_function() orelse return false;
    const body = held.body() orelse return false;
    const root = search.path.segments[0];
    var parameters = held.parameters();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;
        const parameter_name = parameter.name orelse continue;
        if (std.mem.eql(u8, context.front_text(parameter_name), root)) return false;
    }

    const range = body_token_range(context, body);
    if (range.start >= range.end) return false;

    if (context.front.language == .python) {
        if (written_in(context, search, .{ .mutates = true, .range = range })) return true;
        if (!python_closure_declares_nonlocal(context, range, root)) return false;
        return closure_assigns_name(context, range, search.path);
    }

    if (closure_declares_local(context, range, root)) return false;
    return written_in(context, search, .{ .mutates = true, .range = range });
}

fn python_closure_declares_nonlocal(
    context: *const Context,
    range: TokenRange,
    root: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(root.len > 0);
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    for (range.start..range.end) |position| {
        const offset: u32 = @intCast(position);
        const token = context.tokens[offset];
        const word = context.text(token);

        if (!std.mem.eql(u8, word, "nonlocal")) {
            if (!std.mem.eql(u8, word, "global")) continue;
        }

        for (offset + 1..range.end) |scan_position| {
            const held = context.tokens[scan_position];
            if (held.kind == .newline) break;
            if (held.is_punctuation(.semicolon)) break;

            if (held.kind == .identifier) {
                if (std.mem.eql(u8, context.text(held), root)) return true;
            }
        }
    }

    return false;
}

fn closure_assigns_name(context: *const Context, range: TokenRange, path: *const Path) bool {
    assert(path.count > 0);
    assert(range.end <= context.tokens.len);

    const root = path.segments[0];

    for (range.start..range.end) |position| {
        const offset: u32 = @intCast(position);
        if (!names_root(context, offset, root)) continue;

        const site: Site = .{
            .mutates = true,
            .offset = offset,
            .range = range,
            .rows_rebind = false,
        };

        if (writes_path_at(context, path, site)) return true;
    }

    return false;
}

fn closure_declares_local(context: *const Context, range: TokenRange, root: []const u8) bool {
    assert(range.start < range.end);
    assert(root.len > 0);

    for (range.start..range.end) |position| {
        const offset: u32 = @intCast(position);
        const token = context.tokens[offset];
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), root)) continue;
        if (follows_a_separator(context, offset)) continue;

        if (offset > range.start) {
            const previous = context.tokens[offset - 1];
            const declares = previous.is_keyword(.constant) or
                previous.is_keyword(.declare) or
                previous.is_keyword(.mutable);

            if (declares) return true;
        }

        if (offset + 1 < range.end) {
            if (context.tokens[offset + 1].is_punctuation(.assign_declare)) return true;
        }
    }

    return false;
}

fn rebound(context: *const Context, search: *const Search) bool {
    assert(search.path.count > 0);
    assert(search.loop.condition.start < search.loop.condition.end);

    if (!binds_by_rows(context)) return false;

    const end = @max(search.loop.body.end, search.loop.condition.end);
    const first = context.tokens[search.loop.condition.start].offset;
    const last = context.tokens[end - 1].end();

    return binds_within(context, search.path.segments[0], .{
        .span = .between(.{ .start = first, .stop = last }),
        .statement = context.tokens[search.loop.index].offset,
    });
}

fn binds_by_rows(context: *const Context) bool {
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.front.language != .python) return false;

    const bound = context.front.bindings() != .empty;

    if (bound) assert(context.front.bindings().scope_count() > 0);

    return bound;
}

fn encloses(context: *const Context, options: struct { offset: u32, scope: u32 }) bool {
    const bindings = context.front.bindings();

    assert(options.scope < bindings.scope_count());
    assert(options.offset <= context.source.len);

    const node = bindings.scope_at(options.scope).node;

    assert(node < context.front.node_count());

    return context.view(node).span().offset <= options.offset;
}

pub fn written_in(context: *const Context, search: *const Search, region: Region) bool {
    assert(search.path.count > 0);
    assert(region.range.start <= region.range.end);
    assert(region.range.end <= context.tokens.len);

    const range = region.range;
    const rows_rebind = binds_by_rows(context);
    const root = search.path.segments[0];

    for (range.start..range.end) |position| {
        const offset: u32 = @intCast(position);
        if (!names_root(context, offset, root)) continue;
        if (shadowed(context, .{ .loop = search.loop, .offset = offset })) continue;

        const site: Site = .{
            .mutates = region.mutates,
            .offset = offset,
            .range = range,
            .rows_rebind = rows_rebind,
        };

        if (writes_path_at(context, search.path, site)) return true;
    }

    return false;
}

pub fn names_root(context: *const Context, offset: u32, root: []const u8) bool {
    assert(offset < context.tokens.len);
    assert(root.len > 0);

    const token = context.tokens[offset];

    if (token.kind != .identifier) {
        if (!javascript_loops.is_this(context, token)) return false;
    }

    if (!std.mem.eql(u8, context.text(token), root)) return false;
    return !follows_a_separator(context, offset);
}

pub fn shadowed(context: *const Context, options: struct { loop: Loop, offset: u32 }) bool {
    assert(options.offset < context.tokens.len);
    assert(options.loop.index < context.tokens.len);

    if (!binds_by_rows(context)) return false;

    const bindings = context.front.bindings();
    const token = context.tokens[options.offset];
    const reference = bindings.reference_bound_named(token.span()) orelse return false;

    const binding = switch (bindings.reference_at(reference).resolution) {
        .bound => |bound| bound,
        else => return false,
    };

    const statement = context.tokens[options.loop.index].offset;
    return !encloses(context, .{ .offset = statement, .scope = bindings.at(binding).scope });
}

pub fn stored(context: *const Context, offset: u32) bool {
    assert(offset < context.tokens.len);

    const token = context.tokens[offset];

    assert(token.kind == .identifier);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(token.span()) orelse return false;

    return bindings.reference_at(reference).is_store;
}

pub fn match_write_prefix(context: *const Context, path: *const Path, site: Site) WritePrefix {
    assert(path.count > 0);
    assert(site.offset < site.range.end);

    var cursor = site.offset + 1;
    var matched: u8 = 1;

    for (0..chain_length_max) |_| {
        if (cursor >= site.range.end) break;

        const token = context.tokens[cursor];

        if (javascript_loops.advance_write_chain(context, .{
            .cursor = cursor,
            .end = site.range.end,
            .root_start = site.offset,
        })) |cursor_next| {
            cursor = cursor_next;

            continue;
        }

        if (dereferences(context, token)) {
            cursor += 1;

            continue;
        }

        if (!javascript_loops.is_member_dot(context, token)) break;
        if (cursor + 1 >= site.range.end) break;

        const next = context.tokens[cursor + 1];

        if (unwraps(context, next)) {
            cursor += 2;

            continue;
        }

        if (!is_member_token(next)) break;
        if (matched == path.count) break;

        const calls = opens_a_call(context, .{ .end = site.range.end, .index = cursor + 2 }) or
            javascript_loops.opens_javascript_call(context, .{
                .end = site.range.end,
                .start = cursor + 2,
            });

        if (calls) {
            return .called;
        }

        if (!std.mem.eql(u8, context.text(next), path.segments[matched])) return .mismatch;

        matched += 1;
        cursor += 2;
    }

    return .{ .matched = .{ .cursor = cursor, .matched = matched } };
}

pub fn writes_path_at(context: *const Context, path: *const Path, site: Site) bool {
    assert(path.count > 0);
    assert(site.offset >= site.range.start);
    assert(site.offset < site.range.end);

    const prefix = switch (match_write_prefix(context, path, site)) {
        .called => return site.mutates,
        .mismatch => return false,
        .matched => |held| held,
    };

    if (deleted(context, site)) return true;
    if (javascript_loops.stepped(context, site)) return true;
    if (borrowed(context, site.offset)) return site.mutates;

    const prefix_target: Target = .{
        .end = prefix.cursor,
        .range = site.range,
        .start = site.offset,
    };

    if (drained_by_call(context, prefix_target)) return site.mutates;
    if (takes_a_slice(context, prefix.cursor - 1)) return site.mutates;

    const final_end = if (prefix.matched == path.count) end: {
        const chain = chain_of(context, .{ .end = site.range.end, .offset = prefix.cursor - 1 });
        if (chain.called) return site.mutates;

        break :end chain.end;
    } else prefix.cursor;

    if (final_end >= site.range.end) return false;
    if (javascript_loops.written_through_a_cast(context, site, final_end)) return true;

    if (final_end == site.offset + 1) {
        if (site.rows_rebind) return stored(context, site.offset);
    }

    const target: Target = .{ .end = final_end, .range = site.range, .start = site.offset };
    if (unpacked(context, target)) return true;
    if (javascript_loops.written_by_pattern_or_for(context, target)) return true;
    return assigns_at(context, final_end);
}

fn drained_by_call(context: *const Context, target: Target) bool {
    assert(target.start < target.end);
    assert(target.end <= target.range.end);

    if (context.front.language != .python) return false;

    const open = context.significant_before(target.start) orelse return false;
    if (open == 0) return false;
    if (!context.tokens[open].is_punctuation(.paren_open)) return false;

    const callee = open - 1;
    if (context.tokens[callee].kind != .identifier) return false;

    const member = python_import_member(context, callee, heapq_module) orelse return false;
    if (!scan.word_in(&heapq_pop_functions, member)) return false;

    const after = significant_in_range(context, .{
        .end = target.range.end,
        .start = target.end,
    }) orelse return false;

    return context.tokens[after].is_punctuation(.paren_close) or
        context.tokens[after].is_punctuation(.comma);
}

fn chain_of(context: *const Context, options: struct { end: u32, offset: u32 }) Chain {
    assert(options.offset < options.end);
    assert(options.end <= context.tokens.len);

    var cursor = options.offset + 1;

    for (0..chain_length_max) |_| {
        if (cursor >= options.end) break;

        const token = context.tokens[cursor];

        if (token.is_punctuation(.bracket_open)) {
            const closed = context.pairs.partner_of(cursor) orelse break;
            if (closed <= cursor) break;

            cursor = closed + 1;

            continue;
        }

        if (javascript_loops.is_non_null_bang(context, token)) {
            cursor += 1;

            continue;
        }

        if (!javascript_loops.is_member_dot(context, token)) break;
        if (cursor + 1 >= options.end) break;

        const next = context.tokens[cursor + 1];
        const member = next.kind == .identifier or next.kind == .number;

        if (!member) {
            cursor += if (unwraps(context, next)) 2 else 1;

            continue;
        }

        const calls = opens_a_call(context, .{ .end = options.end, .index = cursor + 2 }) or
            javascript_loops.opens_javascript_call(context, .{
                .end = options.end,
                .start = cursor + 2,
            });

        if (calls) {
            return .{ .called = true, .end = cursor + 2 };
        }

        cursor += 2;
    }

    assert(cursor > options.offset);

    return .{ .called = false, .end = cursor };
}

fn unwraps(context: *const Context, token: Token) bool {
    if (!token.is_punctuation(.other)) return false;

    const text = context.text(token);

    assert(text.len > 0);
    assert(token.kind == .punctuation);

    return std.mem.eql(u8, text, unwrap_mark);
}

fn opens_a_call(context: *const Context, options: struct { end: u32, index: u32 }) bool {
    assert(options.end <= context.tokens.len);
    assert(options.index > 0);

    if (options.index >= options.end) return false;
    return context.tokens[options.index].is_punctuation(.paren_open);
}

pub fn assigns_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    const punctuation = switch (token.kind) {
        .punctuation => |punctuation| punctuation,
        else => return false,
    };

    assert(token.length > 0);

    return switch (punctuation) {
        .assign, .assign_declare => true,
        .equal, .greater_equal, .less_equal, .not_equal => false,
        else => compounds(context, token) or splits_a_compound(context, index),
    };
}

fn compounds(context: *const Context, token: Token) bool {
    assert(token.kind == .punctuation);

    const text = context.text(token);

    assert(text.len > 0);

    if (scan.word_in(&step_operators, text)) return true;
    if (text.len < 2) return false;
    return text[text.len - 1] == '=';
}

fn splits_a_compound(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const operator = context.tokens[index];

    const split = operator.is_punctuation(.ampersand) or
        operator.is_punctuation(.bang) or
        operator.is_punctuation(.slash) or
        operator.is_punctuation(.star);

    if (!split) return false;
    if (index + 1 >= context.tokens.len) return false;

    assert(operator.kind == .punctuation);

    return context.tokens[index + 1].is_punctuation(.assign);
}

pub fn follows_a_separator(context: *const Context, offset: u32) bool {
    assert(offset < context.tokens.len);
    assert(context.tokens[offset].kind == .identifier or
        javascript_loops.is_this(context, context.tokens[offset]));

    if (offset == 0) return false;

    const previous = context.tokens[offset - 1];
    if (previous.is_punctuation(.dot)) return true;
    if (javascript_loops.is_optional_chain(context, previous)) return true;
    if (!previous.is_punctuation(.colon)) return false;
    return std.mem.eql(u8, context.text(previous), path_separator);
}

fn reported_name(context: *const Context, condition: TokenRange) ?u32 {
    assert(condition.start < condition.end);
    assert(condition.end <= context.tokens.len);

    var bound: ?u32 = null;
    var nested: ?u32 = null;

    for (condition.start..condition.end) |position| {
        const offset: u32 = @intCast(position);
        if (!is_a_candidate(context, .{ .end = condition.end, .offset = offset })) continue;

        assert(offset < condition.end);

        if (!inside_arguments(context, condition, offset)) return offset;
        if (bound != null) continue;

        if (nested == null) nested = offset;
        if (resolves(context, offset)) bound = offset;
    }

    return bound orelse nested;
}

fn is_a_candidate(context: *const Context, options: struct { end: u32, offset: u32 }) bool {
    assert(options.offset < options.end);
    assert(options.end <= context.tokens.len);

    if (!is_a_segment(context, options.offset)) return false;
    if (follows_a_separator(context, options.offset)) return false;
    if (opens_a_path(context, .{ .end = options.end, .offset = options.offset })) return false;

    const chain = chain_of(context, .{ .end = options.end, .offset = options.offset });
    if (chain.called) return false;
    if (chain.end >= options.end) return true;
    return !context.tokens[chain.end].is_punctuation(.paren_open);
}

pub fn opens_a_path(context: *const Context, options: struct { end: u32, offset: u32 }) bool {
    assert(options.offset < options.end);
    assert(options.end <= context.tokens.len);

    if (options.offset + 1 >= options.end) return false;

    const next = context.tokens[options.offset + 1];
    if (!next.is_punctuation(.colon)) return false;

    return std.mem.eql(u8, context.text(next), path_separator);
}

fn inside_arguments(context: *const Context, condition: TokenRange, offset: u32) bool {
    assert(condition.start <= offset);
    assert(offset < condition.end);

    var depth: u32 = 0;

    for (0..offset - condition.start) |step| {
        const cursor = offset - 1 - @as(u32, @intCast(step));
        const token = context.tokens[cursor];

        if (token.closes_a_group()) {
            depth += 1;

            continue;
        }

        if (!token.opens_a_group()) continue;

        if (depth > 0) {
            depth -= 1;

            continue;
        }

        if (opens_arguments(context, cursor)) return true;
    }

    return false;
}

fn opens_arguments(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].opens_a_group());

    if (open == 0) return false;

    const before = context.tokens[open - 1];
    if (before.kind == .identifier) return true;
    return before.closes_a_group() or javascript_loops.precedes_call_arguments(context, open);
}

fn resolves(context: *const Context, offset: u32) bool {
    assert(offset < context.tokens.len);

    const token = context.tokens[offset];
    if (token.kind != .identifier) return false;

    return context.front.bindings().reference_bound_named(token.span()) != null;
}

pub fn borrowed(context: *const Context, offset: u32) bool {
    assert(offset < context.tokens.len);

    if (offset < 2) return false;

    const tokens = context.tokens;
    const mutable = tokens[offset - 1].is_keyword(.mutable);
    const operator = if (mutable) offset - 2 else offset - 1;
    const shared = context.front.language == .rust and !mutable;

    if (shared) return false;
    if (!tokens[operator].is_punctuation(.ampersand)) return false;
    if (operator == 0) return true;

    assert(operator < offset);

    return !ends_an_operand(context, operator - 1);
}

fn ends_an_operand(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(text.len > 0);

    return switch (token.kind) {
        .identifier, .number, .string => true,
        .punctuation => |punctuation| switch (punctuation) {
            .bracket_close, .paren_close => true,
            .dot => std.mem.eql(u8, text, dereference_mark),
            else => unwraps(context, token),
        },
        .block_end, .block_start, .comment, .keyword, .newline => false,
    };
}

fn takes_a_slice(context: *const Context, offset: u32) bool {
    assert(offset < context.tokens.len);

    const language = context.front.language;
    const aliases = language == .go or language == .odin or language == .zig;
    const open = offset + 1;

    if (!aliases) return false;
    if (open >= context.tokens.len) return false;
    if (!context.tokens[open].is_punctuation(.bracket_open)) return false;

    const close = context.pairs.partner_of(open) orelse return false;
    if (close <= open) return false;

    assert(close < context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[open + 1 .. close]) |token| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;
        if (marks_a_slice(context, token)) return true;
    }

    return false;
}

fn marks_a_slice(context: *const Context, token: Token) bool {
    assert(token.length > 0);
    assert(token.end() <= context.source.len);

    if (context.front.language == .zig) {
        return token.is_punctuation(.dot) and std.mem.eql(u8, context.text(token), range_mark);
    }

    return token.is_punctuation(.colon) and token.length == 1;
}

pub fn deleted(context: *const Context, site: Site) bool {
    assert(site.offset >= site.range.start);
    assert(site.offset < context.tokens.len);

    if (site.offset == site.range.start) return false;
    return scan.word_in(&deletion_words, context.text(context.tokens[site.offset - 1]));
}

fn unpacked(context: *const Context, target: Target) bool {
    assert(target.start >= target.range.start);
    assert(target.end <= target.range.end);
    assert(target.start < target.end);

    const start = target_list_start(context, target);
    var cursor = start;
    var open_groups: u32 = 0;
    var target_count: u32 = 0;
    var found = false;

    for (0..unpacked_target_count_max) |_| {
        const opened = consume_open_groups(context, .{ .end = target.range.end, .start = cursor });
        cursor = opened.cursor;
        open_groups += opened.count;

        const item = parse_target_item(context, .{
            .end = target.range.end,
            .grouped = open_groups > 0,
            .start = cursor,
        }) orelse return false;

        if (item.start == target.start) {
            if (item.end == target.end) {
                if (item.declared) return false;

                found = true;
            }
        }

        target_count += 1;
        cursor = item.after;

        const step = step_target_separator(context, .{
            .end = target.range.end,
            .open = open_groups,
            .start = cursor,
        }) orelse return false;

        cursor = step.cursor;
        open_groups = step.open;

        if (!step.more) break;
    }

    if (!found) return false;
    if (open_groups != 0) return false;

    if (target_count < 2) {
        if (start == target.start) return false;
    }
    if (cursor >= target.range.end) return false;
    return context.tokens[cursor].is_punctuation(.assign);
}

fn step_target_separator(
    context: *const Context,
    options: struct { end: u32, open: u32, start: u32 },
) ?struct { cursor: u32, more: bool, open: u32 } {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    const closed = consume_close_groups(context, .{
        .end = options.end,
        .open = options.open,
        .start = options.start,
    });
    var open_groups = options.open - closed.count;

    const next = next_target_token(context, .{
        .end = options.end,
        .grouped = open_groups > 0,
        .start = closed.cursor,
    }) orelse return null;

    if (!context.tokens[next].is_punctuation(.comma)) {
        return .{ .cursor = next, .more = false, .open = open_groups };
    }

    const trailing = consume_close_groups(context, .{
        .end = options.end,
        .open = open_groups,
        .start = next + 1,
    });

    if (trailing.count == 0) {
        return .{ .cursor = next + 1, .more = true, .open = open_groups };
    }

    open_groups -= trailing.count;

    const after = next_target_token(context, .{
        .end = options.end,
        .grouped = open_groups > 0,
        .start = trailing.cursor,
    }) orelse return null;

    if (!context.tokens[after].is_punctuation(.comma)) {
        return .{ .cursor = after, .more = false, .open = open_groups };
    }

    return .{ .cursor = after + 1, .more = true, .open = open_groups };
}

fn target_list_start(context: *const Context, target: Target) u32 {
    assert(target.start >= target.range.start);
    assert(target.start < target.range.end);

    var cursor = target.start;
    var depth: u32 = 0;

    for (0..unpacked_span_max) |_| {
        if (cursor <= target.range.start) break;

        const previous = cursor - 1;
        const token = context.tokens[previous];

        if (token.closes_a_group()) {
            if (depth == 0) {
                if (opens_header_before(context, previous)) break;
            }

            depth += 1;
            cursor = previous;

            continue;
        }

        if (token.opens_a_group()) {
            depth -|= 1;
            cursor = previous;

            continue;
        }

        if (depth == 0) {
            if (ends_preceding_statement(context, token)) break;
        }

        cursor = previous;
    }

    return significant_in_range(context, .{ .end = target.range.end, .start = cursor }) orelse
        target.start;
}

fn opens_header_before(context: *const Context, close: u32) bool {
    assert(close < context.tokens.len);
    assert(context.tokens[close].closes_a_group());

    const open = context.pairs.partner_of(close) orelse return false;
    const before = context.significant_before(open) orelse return false;
    const token = context.tokens[before];

    return token.is_keyword(.branch) or token.is_keyword(.loop);
}

fn ends_preceding_statement(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (token.kind == .newline) return true;
    if (token.kind == .block_start) return true;
    if (token.kind == .block_end) return true;
    if (token.is_punctuation(.semicolon)) return true;
    return token.is_keyword(.branch_else) or is_body_word(context, token);
}

fn consume_open_groups(context: *const Context, range: TokenRange) GroupCount {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start;
    var count: u32 = 0;

    for (0..group_depth_max) |_| {
        const next = next_target_token(context, .{
            .end = range.end,
            .grouped = count > 0,
            .start = cursor,
        }) orelse break;

        if (!context.tokens[next].opens_a_group()) break;

        count += 1;
        cursor = next + 1;
    }

    return .{ .count = count, .cursor = cursor };
}

fn consume_close_groups(
    context: *const Context,
    options: struct { end: u32, open: u32, start: u32 },
) GroupCount {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    var cursor = options.start;
    var count: u32 = 0;

    for (0..group_depth_max) |_| {
        if (count >= options.open) break;

        const next = next_target_token(context, .{
            .end = options.end,
            .grouped = true,
            .start = cursor,
        }) orelse break;

        if (!context.tokens[next].closes_a_group()) break;

        count += 1;
        cursor = next + 1;
    }

    return .{ .count = count, .cursor = cursor };
}

fn next_target_token(
    context: *const Context,
    options: struct { end: u32, grouped: bool, start: u32 },
) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    for (context.tokens[options.start..options.end], options.start..) |token, offset| {
        if (token.kind == .comment) continue;
        if (token.kind == .newline) {
            if (options.grouped) continue;
            return null;
        }

        return @intCast(offset);
    }

    return null;
}

fn parse_target_item(
    context: *const Context,
    options: struct { end: u32, grouped: bool, start: u32 },
) ?TargetItem {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    var cursor = next_target_token(context, .{
        .end = options.end,
        .grouped = options.grouped,
        .start = options.start,
    }) orelse return null;
    var declared = false;

    for (0..statement_prefix_count_max) |_| {
        const token = context.tokens[cursor];

        const prefix = token.is_keyword(.constant) or
            token.is_keyword(.declare) or
            token.is_keyword(.mutable);

        if (prefix) {
            declared = true;
            cursor = next_target_token(context, .{
                .end = options.end,
                .grouped = options.grouped,
                .start = cursor + 1,
            }) orelse return null;

            continue;
        }

        if (token.is_punctuation(.star)) {
            cursor = next_target_token(context, .{
                .end = options.end,
                .grouped = options.grouped,
                .start = cursor + 1,
            }) orelse return null;

            continue;
        }

        break;
    }

    const anonymous = context.tokens[cursor].kind != .identifier and
        !javascript_loops.is_this(context, context.tokens[cursor]);

    if (anonymous) {
        return null;
    }

    const item_end = target_chain_end(context, .{ .end = options.end, .start = cursor });

    const after = skip_type_annotation(context, .{
        .end = options.end,
        .grouped = options.grouped,
        .start = item_end,
    }) orelse return null;

    return .{ .after = after, .declared = declared, .end = item_end, .start = cursor };
}

fn target_chain_end(context: *const Context, range: TokenRange) u32 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start + 1;

    for (0..chain_length_max) |_| {
        if (cursor >= range.end) break;

        const token = context.tokens[cursor];

        if (token.is_punctuation(.bracket_open)) {
            const closed = context.pairs.partner_of(cursor) orelse break;
            if (closed <= cursor) break;
            if (closed >= range.end) break;

            cursor = closed + 1;

            continue;
        }

        if (dereferences(context, token)) {
            cursor += 1;

            continue;
        }

        if (!dots_only(context, token)) break;
        if (cursor + 1 >= range.end) break;

        const next = context.tokens[cursor + 1];

        if (unwraps(context, next)) {
            cursor += 2;

            continue;
        }

        if (!is_member_token(next)) break;

        cursor += 2;
    }

    assert(cursor > range.start);
    assert(cursor <= range.end);

    return cursor;
}

fn skip_type_annotation(
    context: *const Context,
    options: struct { end: u32, grouped: bool, start: u32 },
) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    const next = next_target_token(context, .{
        .end = options.end,
        .grouped = options.grouped,
        .start = options.start,
    }) orelse return options.start;
    const token = context.tokens[next];
    if (!token.is_punctuation(.colon)) return options.start;
    if (is_walrus(context, token)) return options.start;

    var cursor = next + 1;
    var depth: u32 = 0;

    for (0..type_span_max) |_| {
        if (cursor >= options.end) return null;

        const held = context.tokens[cursor];

        if (held.opens_a_group_or_block()) {
            depth += 1;
            cursor += 1;

            continue;
        }

        if (held.closes_a_group_or_block()) {
            if (depth == 0) {
                assert(cursor > options.start);
                assert(cursor < options.end);

                return cursor;
            }

            depth -= 1;
            cursor += 1;

            continue;
        }

        if (depth == 0) {
            if (ends_type_annotation(held)) {
                assert(cursor > options.start);
                assert(cursor < options.end);

                return cursor;
            }

            if (held.is_punctuation(.semicolon)) return null;

            if (held.kind == .newline) {
                if (!options.grouped) return null;
            }
        }

        cursor += 1;
    }

    return null;
}

fn ends_type_annotation(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (token.is_punctuation(.comma)) return true;
    return token.is_punctuation(.assign);
}

test {
    _ = @import("bounded_loops_test.zig");
    _ = @import("loop_bounds_test.zig");
    _ = @import("odin_loops_test.zig");
    _ = javascript_loops;
}
