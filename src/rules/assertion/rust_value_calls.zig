const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const rust_types = @import("../rust_types.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const Context = @import("../context.zig");
const each_name = "for_each";
const ordering_name = "Ordering";
const replace_name = "replace";
const take_name = "take";
const unit_methods = [_][]const u8{ "extend", "reverse", "rotate_left", "rotate_right" };

const value_types = [_][]const u8{
    "i128",
    "i16",
    "i32",
    "i64",
    "i8",
    "isize",
    "u128",
    "u16",
    "u32",
    "u64",
    "u8",
    "usize",
};

pub fn returns_a_new_value(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index + 1 < tokens.len);
    assert(tokens[index + 1].is_punctuation(.paren_open));

    const name = context.text(tokens[index]);

    if (scan.word_in(&unit_methods, name)) {
        if (!drops_its_value(context, index)) return true;
        return receives_a_value(context, index);
    }

    if (index == 0) return false;
    if (!tokens[index - 1].is_punctuation(.dot)) return false;
    if (std.mem.eql(u8, name, replace_name)) return argument_second(context, index + 1) != null;
    if (std.mem.eql(u8, name, take_name)) return takes_a_count(context, index + 1);
    return false;
}

fn argument_first(context: *const Context, open: u32) ?u32 {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    const close = context.pairs.partner_of(open) orelse return null;

    return stream.significant_next(context.tokens, .{ .from = open + 1, .until = close });
}

fn argument_second(context: *const Context, open: u32) ?u32 {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    const close = context.pairs.partner_of(open) orelse return null;
    const first = context.pairs.argument_end(open + 1, .{ .first = open, .last = close });
    if (first >= close) return null;

    return stream.significant_next(context.tokens, .{ .from = first + 1, .until = close });
}

fn drops_its_value(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index + 1 < tokens.len);

    const first = context.pairs.receiver_start(index);
    const group = context.pairs.arguments_of(index + 1) orelse return false;

    assert(first <= index);
    assert(group.last > index);

    if (context.significant_after(group.last)) |after| {
        if (tokens[after].is_punctuation(.semicolon)) {
            return stream.opens_a_statement(tokens, first);
        }
    }

    const bar = context.significant_before(first) orelse return false;
    if (!std.mem.eql(u8, context.text(tokens[bar]), "|")) return false;

    const enclosing = context.pairs.enclosing_at(tokens[bar].offset) orelse return false;
    const called = context.significant_before(enclosing.open) orelse return false;

    return std.mem.eql(u8, context.text(tokens[called]), each_name);
}

fn receives_a_value(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    if (index < 2) return false;
    if (!context.tokens[index - 1].is_punctuation(.dot)) return false;

    const receiver = context.tokens[index - 2];
    if (receiver.kind != .identifier) return false;
    if (context.pairs.receiver_start(index) != index - 2) return false;

    const spelled = type_of_name(context, index - 2) orelse return false;
    const last = context.tokens[spelled.token_end() - 1];
    if (std.mem.eql(u8, context.text(last), ordering_name)) return true;

    const name = rust_types.primitive_name(context, spelled) orelse return false;

    return scan.word_in(&value_types, name);
}

fn takes_a_count(context: *const Context, open: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(tokens[open].is_punctuation(.paren_open));

    const first = argument_first(context, open) orelse return false;
    const token = tokens[first];

    assert(first > open);

    if (token.is_punctuation(.ampersand)) return false;
    if (token.is_punctuation(.ampersand_double)) return false;
    if (token.kind == .string) return false;
    if (token.kind != .identifier) return true;

    const spelled = type_of_name(context, first) orelse return true;

    return spelled.kind() != .type_reference;
}

fn type_of_name(context: *const Context, index: u32) ?scylla.rust.View {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const name = context.tokens[index].span();
    const binding = rust_types.binding_named(context, name) orelse return null;

    return rust_types.declared_type(context, binding);
}
