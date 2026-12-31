const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const operand_regions = @import("operand_regions.zig");
const remote_operands = @import("remote_operands.zig");
const remote_types = @import("remote_types.zig");
const unreachable_domains = @import("unreachable_domains.zig");
const Held = remote_types.Held;
const Span = scylla.Span;
const View = scylla.View;
const token_index_at = unreachable_domains.token_index_at;

pub const Capped = struct {
    above: bool = false,
    below: bool = false,

    fn whole(capped: Capped) bool {
        return capped.above and capped.below;
    }
};

pub const Reached = union(enum) {
    bound: Capped,
    cast,
    elsewhere,
};

const Start = struct {
    capped: ?Capped,
    value: Span,
};

const cast_word = "@intFromFloat";
const coercion_word = "@as";
const results_float = [_][]const u8{
    "@abs",
    "@ceil",
    "@cos",
    "@divExact",
    "@divFloor",
    "@divTrunc",
    "@exp",
    "@exp2",
    "@floatCast",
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

const step_count_max: u32 = 16;

pub fn reached(held: *const Held, body: View, start: *const Start) Reached {
    assert(body.span().end() <= held.source.len);
    assert(start.value.end() <= held.source.len);

    const tokens = held.code_tokens;
    const text: operand_regions.Text = .{ .source = held.source, .tokens = tokens };
    var capped: Capped = start.capped orelse .{};
    var computed = start.capped != null;
    var value = start.value;

    for (0..step_count_max) |_| {
        const region = operand_regions.around(&text, .{
            .first = token_index_at(tokens, value.offset),
            .last = token_index_at(tokens, value.end()) - 1,
        }) orelse return .elsewhere;

        computed = computed or region.span.length > value.length;
        value = region.span;

        if (remote_operands.grouped(held, value)) |whole| {
            value = whole;

            continue;
        }

        if (std.mem.eql(u8, remote_operands.token_before(held, value.offset), "=")) {
            return if (computed) .{ .bound = capped } else .elsewhere;
        }

        const holding = remote_operands.argument_holding(held, body, value) orelse
            return .elsewhere;
        const callee = remote_operands.callee_text(held, holding.call) orelse return .elsewhere;

        if (std.mem.eql(u8, callee, cast_word)) {
            if (!computed) return .elsewhere;
            return if (capped.whole()) .elsewhere else .cast;
        }

        if (std.mem.eql(u8, callee, coercion_word)) {
            if (holding.position != 1) return .elsewhere;
        } else {
            if (!scan.word_in(&results_float, callee)) return .elsewhere;

            computed = true;
            capped.above = capped.above or std.mem.eql(u8, callee, "@min");
            capped.below = capped.below or std.mem.eql(u8, callee, "@max");
        }

        value = holding.call.view.span();
    }

    return .elsewhere;
}
