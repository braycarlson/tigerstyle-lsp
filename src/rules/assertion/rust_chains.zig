const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const rust_paths = @import("../rust_paths.zig");
const rust_types = @import("../rust_types.zig");
const scan = scylla.scan;
const Context = @import("../context.zig");
const TokenRange = Context.TokenRange;

pub const Called = struct {
    name: u32,
    open: u32,
};

pub const Place = struct {
    last: u32,
    use: Use,
};

pub const Root = union(enum) {
    called: Called,
    fresh,
    named: u32,
};

pub const Use = enum { advanced, assigned, interior, lent, listed };

const Step = union(enum) {
    before: u32,
    root: Root,
};

const copying_methods = [_][]const u8{
    "clone",
    "cloned",
    "collect",
    "copied",
    "into_inner",
    "into_iter",
};

const copying_prefix = "to_";
const group_token_count_max: u32 = 64;

const iterating_methods = [_][]const u8{
    "chunks_exact_mut",
    "chunks_mut",
    "iter_mut",
    "rchunks_exact_mut",
    "rchunks_mut",
    "rsplit_mut",
    "rsplitn_mut",
    "split_inclusive_mut",
    "split_mut",
    "splitn_mut",
    "values_mut",
};

const lending_methods = [_][]const u8{
    "as_mut",
    "as_ref",
    "borrow",
    "by_ref",
    "deref",
    "entry",
    "expect",
    "get_or_insert_with",
    "lock",
    "or_default",
    "or_insert",
    "or_insert_with",
    "unwrap",
    "unwrap_or_else",
    "unwrap_unchecked",
    "write",
};

const lending_suffix = "_mut";
const lending_types = [_][]const u8{ "Guard", "Ref", "RefMut" };
const lending_wrappers = [_][]const u8{ "LockResult", "Option", "Result", "TryLockResult" };
const method_count_max: u32 = 16;
const operand_ends = [_][]const u8{ ">", "?" };
const place_words = [_][]const u8{ "Self", "await", "crate", "self", "super" };
const returned_token_count_max: u32 = 32;
const step_count_max: u32 = 64;

pub fn grouped_last(context: *const Context, close: u32) ?u32 {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(close < tokens.len);

    if (!tokens[close].is_punctuation(.paren_close)) return null;

    const open = context.pairs.open_of(close) orelse return null;
    const before = context.significant_before(open) orelse return null;
    if (ends_an_operand(context, before)) return null;
    if (open + 1 == close) return null;
    if (!closes_a_place(context, .{ .end = close, .start = open + 1 })) return null;
    return context.significant_before(close);
}

pub fn is_dot(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    return token.length == 1 and context.source[token.offset] == '.';
}

pub fn lends(context: *const Context, function: scylla.View.Function) bool {
    assert(context.front.language == .rust);
    assert(function.view.index() < context.front.node_count());

    const returned = function.returns() orelse return false;
    const tokens = context.tokens;
    const first = returned.token_start();
    const until = @min(returned.token_end(), first + returned_token_count_max);

    for (first..until) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];

        if (token.is_punctuation(.ampersand)) return true;
        if (token.is_punctuation(.star)) return true;
        if (token.is_punctuation(.less)) continue;
        if (context.is_path_separator(token)) continue;
        if (token.kind != .identifier) return false;

        const text = context.text(token);

        for (lending_types) |name| {
            if (std.mem.endsWith(u8, text, name)) return true;
        }

        if (scan.word_in(&lending_wrappers, text)) continue;
        if (index + 1 == until) return false;
        if (!context.is_path_separator(tokens[index + 1])) return false;
    }

    return false;
}

pub fn name_before(context: *const Context, open: u32) ?u32 {
    assert(context.front.language == .rust);
    assert(open < context.tokens.len);

    const before = context.significant_before(open) orelse return null;
    const generic = rust_paths.turbofish_start(context, before);
    const name = if (generic) |separator| context.significant_before(separator) else before;
    const index = name orelse return null;

    assert(index < open);

    return if (context.tokens[index].kind == .identifier) index else null;
}

pub fn root_of(context: *const Context, place: *const Place) Root {
    assert(context.front.language == .rust);
    assert(place.last < context.tokens.len);

    var cursor = place.last;

    for (0..step_count_max) |_| {
        switch (step_before(context, cursor, place.use)) {
            .before => |next| {
                assert(next < cursor);

                cursor = next;
            },
            .root => |root| return root,
        }
    }

    return .fresh;
}

fn closes_a_place(context: *const Context, group: TokenRange) bool {
    const tokens = context.tokens;

    assert(group.start < group.end);
    assert(group.end <= tokens.len);

    var cursor = group.start;
    var leads = true;

    for (0..group_token_count_max) |_| {
        if (cursor == group.end) return !leads;

        const token = tokens[cursor];

        const prefixes = token.is_punctuation(.ampersand) or
            token.is_punctuation(.ampersand_double) or
            token.is_punctuation(.star) or
            token.is_keyword(.mutable);

        if (prefixes) {
            if (!leads) return false;
        } else if (token.opens_a_group_or_block()) {
            leads = false;
            cursor = context.pairs.partner_of(cursor) orelse return false;
        } else {
            const text = context.text(token);

            const joins = is_dot(context, cursor) or
                std.mem.eql(u8, text, "?") or
                context.is_path_separator(token);
            const continues = joins or names_a_place(context, cursor);
            if (!continues) return false;

            leads = false;
        }

        cursor += 1;
    }

    return false;
}

fn ends_an_operand(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.kind == .identifier) return true;
    if (token.closes_a_group_or_block()) return true;
    return scan.word_in(&operand_ends, context.text(token));
}

fn lends_by_declaration(context: *const Context, name: []const u8) ?bool {
    assert(context.front.language == .rust);
    assert(name.len > 0);

    const bindings = context.front.bindings();
    var candidates = context.names().bindings_named(name);
    var found = false;

    for (0..method_count_max) |_| {
        const index = candidates.next() orelse break;
        const binding = bindings.at(index);
        if (binding.class != .method) continue;
        if (!std.mem.eql(u8, context.span_text(binding.name), name)) continue;

        const held = rust_types.function_bound(context, &binding) orelse continue;
        const function = context.view(held.node).as_function() orelse continue;
        if (lends(context, function)) return true;

        found = true;
    }

    return if (found) false else null;
}

fn names_a_place(context: *const Context, index: u32) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    return switch (token.kind) {
        .identifier => true,
        .keyword => scan.word_in(&place_words, context.text(token)),
        .number => index > 0 and is_dot(context, index - 1),
        else => false,
    };
}

fn passes_through(context: *const Context, index: u32, use: Use) bool {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const name = context.text(context.tokens[index]);

    assert(name.len > 0);

    if (scan.word_in(&copying_methods, name)) return false;
    if (std.mem.startsWith(u8, name, copying_prefix)) return false;
    if (lends_by_declaration(context, name)) |lending| return lending;

    if (use == .advanced) {
        if (scan.word_in(&iterating_methods, name)) return false;
    }

    if (std.mem.endsWith(u8, name, lending_suffix)) return true;
    if (scan.word_in(&lending_methods, name)) return true;

    return switch (use) {
        .advanced, .lent, .listed => false,
        .assigned, .interior => true,
    };
}

fn step_before(context: *const Context, cursor: u32, use: Use) Step {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(cursor < tokens.len);

    const token = tokens[cursor];

    if (std.mem.eql(u8, context.text(token), "?")) {
        return .{ .before = context.significant_before(cursor) orelse return .{ .root = .fresh } };
    }

    if (token.is_punctuation(.bracket_close)) return step_before_an_index(context, cursor);
    if (token.is_punctuation(.paren_close)) return step_before_a_group(context, cursor, use);
    if (!names_a_place(context, cursor)) return .{ .root = .fresh };

    const dot = context.significant_before(cursor) orelse {
        return .{ .root = .{ .named = cursor } };
    };

    if (!is_dot(context, dot)) return .{ .root = .{ .named = cursor } };
    return .{ .before = context.significant_before(dot) orelse return .{ .root = .fresh } };
}

fn step_before_a_group(context: *const Context, close: u32, use: Use) Step {
    const tokens = context.tokens;

    assert(close < tokens.len);
    assert(tokens[close].is_punctuation(.paren_close));

    const fresh: Step = .{ .root = .fresh };
    const open = context.pairs.open_of(close) orelse return fresh;

    assert(open < close);

    const inside: TokenRange = .{ .end = close, .start = open + 1 };
    var called = context.significant_before(open);

    if (called) |before| {
        if (rust_paths.turbofish_start(context, before)) |separator| {
            called = context.significant_before(separator);
        }
    }

    if (called) |name| {
        if (tokens[name].is_punctuation(.bang)) return fresh;

        if (tokens[name].kind == .identifier) {
            const root: Step = .{ .root = .{ .called = .{ .name = name, .open = open } } };
            const dot = context.significant_before(name) orelse return root;
            if (!is_dot(context, dot)) return root;
            if (!passes_through(context, name, use)) return fresh;
            return .{ .before = context.significant_before(dot) orelse return fresh };
        }
    }

    if (inside.start == inside.end) return fresh;
    if (!closes_a_place(context, inside)) return fresh;
    return .{ .before = context.significant_before(close) orelse return fresh };
}

fn step_before_an_index(context: *const Context, close: u32) Step {
    const tokens = context.tokens;

    assert(close < tokens.len);
    assert(tokens[close].is_punctuation(.bracket_close));

    const fresh: Step = .{ .root = .fresh };
    const open = context.pairs.open_of(close) orelse return fresh;
    const before = context.significant_before(open) orelse return fresh;

    assert(before < close);

    if (tokens[before].is_punctuation(.bang)) return fresh;
    if (std.mem.eql(u8, context.text(tokens[before]), "?")) return .{ .before = before };
    if (tokens[before].closes_a_group()) return .{ .before = before };
    if (!names_a_place(context, before)) return fresh;
    return .{ .before = before };
}
