const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const mentions_word = @import("no_dynamic_alloc_languages.zig").mentions_word;
const scan = scylla.scan;
const Context = @import("../context.zig");
const Edge = scylla.Calls.Edge;
const Namesakes = @import("namesakes.zig");
const Range = Namesakes.Range;
const Span = scylla.Span;
const View = scylla.View;

count: u32,
edges: [edge_count_max]Edge,

const StrayCalls = @This();
pub const CallShape = enum { bare, path, receiver };
const Slots = struct { high: u32, low: u32 };

pub const Site = struct {
    call: Span,
    rows: Range,
    source: u32,
};

pub const StrayCall = struct {
    count: ?u32,
    declared: ?[]const u8,
    inherited: bool,
    shape: CallShape,
    spelled: ?[]const u8,

    pub fn fits(stray: *const StrayCall, context: *const Context, row: u32) bool {
        const functions = context.tables.functions();

        assert(row < functions.len);
        assert(stray.shape != .bare);

        const function = context.view(functions[row].node).as_function() orelse return false;
        const is_held = functions[row].container != null;
        const slots = stray.slots_of(context, function, is_held) orelse return false;
        const count = stray.count orelse return true;

        return fills_the_parameters(function, .{
            .high = count + slots.high,
            .low = count + slots.low,
        });
    }

    fn admits(
        stray: *const StrayCall,
        context: *const Context,
        source: u32,
        container: []const u8,
    ) bool {
        assert(container.len > 0);
        assert(source < context.tables.functions().len);
        assert(stray.shape == .receiver);

        if (stray.inherited) {
            const header = header_of(context, source) orelse return false;
            return mentions_word(&.{ .text = header, .word = container });
        }

        if (stray.admits_every_container(context, source)) return true;
        if (mentions_word(&.{ .text = stray.spelled.?, .word = container })) return true;

        const declared = stray.declared orelse return false;

        return mentions_word(&.{ .text = declared, .word = container });
    }

    fn admits_every_container(
        stray: *const StrayCall,
        context: *const Context,
        source: u32,
    ) bool {
        const functions = context.tables.functions();

        assert(source < functions.len);
        assert(!stray.inherited);

        if (stray.is_untyped()) return true;
        if (context.front.language == .zig) return false;

        const enclosing = functions[source].container orelse return false;

        return std.mem.eql(u8, context.span_text(enclosing), stray.spelled.?);
    }

    fn is_untyped(stray: *const StrayCall) bool {
        assert(stray.shape == .receiver);
        assert(!stray.inherited);

        const spelled = stray.spelled orelse return true;

        return spelled.len == 0;
    }

    fn slots_of(
        stray: *const StrayCall,
        context: *const Context,
        function: View.Function,
        is_held: bool,
    ) ?Slots {
        assert(stray.shape != .bare);
        assert(function.view.span().end() <= context.source.len);

        const none: Slots = .{ .high = 0, .low = 0 };

        if (stray.shape == .path) return if (is_held) null else none;

        if (stray.inherited) {
            if (!is_held) return null;
        }

        return switch (function.view) {
            .go, .javascript => none,
            .odin, .zig => .{ .high = 1, .low = 0 },
            .python => if (is_held) .{ .high = 1, .low = 1 } else null,
            .rust => if (receives_itself(context, function)) .{ .high = 1, .low = 1 } else null,
        };
    }
};

const Search = struct {
    namesakes: *Namesakes,
    site: *const Site,
    stray: *const StrayCall,
    strays: *StrayCalls,

    fn run(search: *const Search) void {
        const first = search.strays.count;
        const rows = search.site.rows;

        assert(rows.count() > 0);

        const complete = if (rows.count() <= walked_count_max)
            search.push_reached(rows)
        else
            search.push_admitted();

        if (complete) {
            search.strays.arrange(first);

            return;
        }

        search.strays.count = first;

        for (0..search.namesakes.order.len) |position| {
            const row: u32 = @intCast(position);
            if (!search.namesakes.holds(rows, row)) continue;
            if (!search.reaches(row)) continue;
            if (!search.push(row)) return;
        }
    }

    fn sole(search: *const Search) ?u32 {
        const matches = search.namesakes.fitting(search.stray, search.site.rows);

        assert(search.stray.is_untyped());

        return matches.sole_beside(search.site.source);
    }

    fn push(search: *const Search, row: u32) bool {
        const strays = search.strays;

        assert(row < search.namesakes.order.len);

        if (row == search.site.source) return true;
        if (strays.is_full()) return false;

        strays.edges[strays.count] = .{
            .call = search.site.call,
            .source = search.site.source,
            .target = row,
        };

        strays.count += 1;

        return true;
    }

    fn push_admitted(search: *const Search) bool {
        const context = search.namesakes.context;
        const rows = search.site.rows;
        const stray = search.stray;
        const unheld = search.namesakes.unheld(rows);

        assert(rows.count() > 0);

        if (stray.shape == .path) return search.push_fitting(unheld);

        const spelled_out = search.namesakes.spelled_out(rows);

        if (stray.inherited) {
            const header = header_of(context, search.site.source) orelse return true;
            if (!search.push_reached(spelled_out)) return false;
            return search.push_words(header);
        }

        if (stray.admits_every_container(context, search.site.source)) {
            return search.push_fitting(rows);
        }

        if (!search.push_fitting(unheld)) return false;
        if (!search.push_reached(spelled_out)) return false;
        if (!search.push_words(stray.spelled.?)) return false;

        const declared = stray.declared orelse return true;

        return search.push_words(declared);
    }

    fn push_fitting(search: *const Search, range: Range) bool {
        assert(range.end <= search.namesakes.order.len);

        const matches = search.namesakes.fitting(search.stray, range);

        if (!matches.overflowed) {
            for (matches.rows[0..matches.count]) |row| {
                if (!search.push(row)) return false;
            }

            return true;
        }

        for (search.namesakes.rows_in(range)) |row| {
            if (!search.stray.fits(search.namesakes.context, row)) continue;
            if (!search.push(row)) return false;
        }

        return true;
    }

    fn push_reached(search: *const Search, range: Range) bool {
        assert(range.first <= range.end);
        assert(range.end <= search.namesakes.order.len);

        for (search.namesakes.rows_in(range)) |row| {
            if (!search.reaches(row)) continue;
            if (!search.push(row)) return false;
        }

        return true;
    }

    fn push_words(search: *const Search, text: []const u8) bool {
        assert(text.len > 0);
        assert(search.stray.shape == .receiver);

        var start: usize = 0;

        for (text, 0..) |byte, position| {
            if (scan.is_identifier_part(byte)) {
                if (position + 1 < text.len) continue;
            }

            const end = if (scan.is_identifier_part(byte)) position + 1 else position;
            const word = text[start..end];

            start = position + 1;

            if (word.len == 0) continue;

            const held = search.namesakes.held_by(search.site.rows, word);
            if (!search.push_fitting(held)) return false;
        }

        return true;
    }

    fn reaches(search: *const Search, row: u32) bool {
        const context = search.namesakes.context;
        const functions = context.tables.functions();

        assert(row < functions.len);

        if (row == search.site.source) return false;

        if (search.stray.shape == .receiver) {
            if (functions[row].container) |container| {
                const name = context.span_text(container);
                if (!search.stray.admits(context, search.site.source, name)) return false;
            }
        }

        return search.stray.fits(context, row);
    }
};

const edge_count_max: u32 = 4_096;
pub const empty: StrayCalls = .{ .count = 0, .edges = undefined };
const header_ends = [_][]const u8{ ":", "{" };
const header_token_max: u32 = 64;
const parameter_count_max = scylla.limits.parameter_count_max;
const self_word = "self";
const walked_count_max: u32 = 8;

pub fn is_full(strays: *const StrayCalls) bool {
    assert(strays.count <= edge_count_max);

    return strays.count == edge_count_max;
}

pub fn slice(strays: *const StrayCalls) []const Edge {
    assert(strays.count <= edge_count_max);

    return strays.edges[0..strays.count];
}

pub fn has_call(strays: *const StrayCalls, call: Span) bool {
    const edges = strays.slice();
    const first = std.sort.partitionPoint(Edge, edges, call.offset, opens_before);

    assert(first <= edges.len);

    for (edges[first..]) |*edge| {
        if (edge.call.offset != call.offset) return false;
        if (edge.call.length == call.length) return true;
    }

    return false;
}

pub fn reach(
    strays: *StrayCalls,
    namesakes: *Namesakes,
    site: *const Site,
    stray: *const StrayCall,
) void {
    assert(!strays.is_full());
    assert(stray.shape != .bare);

    var search: Search = .{
        .namesakes = namesakes,
        .site = site,
        .stray = stray,
        .strays = strays,
    };

    if (stray.shape == .path) return search.run();

    var widened = stray.*;

    widened.inherited = false;

    if (stray.inherited) {
        search.run();

        const first = strays.count;
        if (strays.count > first) return;

        search.stray = &widened;
    }

    if (!widened.is_untyped()) return search.run();

    const target = search.sole() orelse return;
    const pushed = search.push(target);

    assert(pushed);
}

fn arrange(strays: *StrayCalls, first: u32) void {
    assert(first <= strays.count);
    assert(strays.count <= edge_count_max);

    std.sort.pdq(Edge, strays.edges[first..strays.count], {}, targets_before);

    var kept = first;

    for (strays.edges[first..strays.count]) |edge| {
        if (kept > first) {
            if (strays.edges[kept - 1].target == edge.target) continue;
        }

        strays.edges[kept] = edge;
        kept += 1;
    }

    strays.count = kept;
}

fn opens_before(offset: u32, edge: Edge) bool {
    assert(edge.call.length > 0);

    return edge.call.offset < offset;
}

fn targets_before(_: void, left: Edge, right: Edge) bool {
    assert(left.call.offset == right.call.offset);
    assert(left.source == right.source);

    return left.target < right.target;
}

fn header_of(context: *const Context, source: u32) ?[]const u8 {
    const functions = context.tables.functions();

    assert(source < functions.len);

    const container = functions[source].container orelse return null;
    const first = context.lexer_index_from(container.end());
    const last = @min(first + header_token_max, context.tokens.len);

    for (context.tokens[first..last]) |token| {
        if (!scan.word_listed(&header_ends, context.text(token))) continue;
        if (token.offset == container.end()) return null;
        return context.source[container.end()..token.offset];
    }

    return null;
}

fn receives_itself(context: *const Context, function: View.Function) bool {
    assert(function.view.span().end() <= context.source.len);

    var parameters = function.parameters();
    const first = parameters.next() orelse return false;
    const position = first.name orelse return false;

    return std.mem.eql(u8, context.text(context.front_token(position)), self_word);
}

fn fills_the_parameters(function: View.Function, slots: Slots) bool {
    assert(function.view.index() < function.view.node_count());
    assert(slots.low <= slots.high);

    var parameters = function.parameters();
    var named: u32 = 0;
    var required: u32 = 0;

    for (0..parameter_count_max) |_| {
        const parameter = parameters.next() orelse break;
        if (parameter.variadic) return true;
        if (parameter.name == null) continue;

        named += 1;

        if (parameter.default == null) required += 1;
    }

    if (parameters.truncated()) return true;
    if (required > slots.high) return false;
    return slots.low <= named;
}
