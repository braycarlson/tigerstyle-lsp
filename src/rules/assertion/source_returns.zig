const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const effects = @import("effects.zig");
const source_origins = @import("source_origins.zig");
const Body = effects.Body;
const Context = @import("../context.zig");
const Effect = @import("../function_effects.zig").Effect;
const Function = scylla.Calls.Function;
const View = scylla.View;
const yield_word = "yield";

pub fn returned_by(context: *const Context, function: *const Function) Effect {
    assert(source_origins.holds_references(context));
    assert(function.node < context.front.node_count());

    const body = Body.of(context, function) orelse return .unknown;
    const held = body.function.body() orelse return .none;
    var returned: Effect = .none;

    if (held.category() != .block) {
        trace_a_value(&body, held, &returned);

        return returned;
    }

    const returns = context.front.nodes_of(.@"return");
    const first = std.sort.partitionPoint(u32, returns, held.index(), precedes);

    for (returns[first..]) |position| {
        const statement = context.view(position);
        if (statement.span().offset >= held.span().end()) break;
        if (!belongs_to(&body, statement.span().offset)) continue;

        const value = statement.child_first() orelse continue;

        trace_a_value(&body, value, &returned);
    }

    if (returned.is_none()) return returned;
    return if (is_a_generator(&body, held)) .unknown else returned;
}

fn belongs_to(body: *const Body, offset: u32) bool {
    const context = body.context;

    assert(offset <= context.source.len);
    assert(body.function.view.index() < context.front.node_count());

    const holder = context.function_at(offset) orelse return false;

    return holder.index() == body.function.view.index();
}

fn is_a_generator(body: *const Body, block: View) bool {
    const context = body.context;

    assert(block.category() == .block);
    assert(block.token_end() <= context.tokens.len);

    for (context.tokens[block.token_start()..block.token_end()]) |token| {
        if (!std.mem.eql(u8, context.text(token), yield_word)) continue;
        if (belongs_to(body, token.offset)) return true;
    }

    return false;
}

fn precedes(position: u32, held: u32) bool {
    return held < position;
}

fn trace_a_value(body: *const Body, value: View, returned: *Effect) void {
    assert(value.index() < body.context.front.node_count());
    assert(value.span().end() <= body.context.source.len);

    source_origins.trace(body, .{ .mode = .through, .subject = .{ .view = value } }, returned);
}
