const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Channels = @This();
const Context = @import("../context.zig");
const RustResolver = @import("../rust_resolver.zig");
const Span = scylla.Span;
const bounded_loops = @import("bounded_loops.zig");
const rust_channels = @import("rust_channels.zig");
const scan = scylla.scan;
const stream = scylla.stream;

context: *const Context,
count: u32 = 0,
is_ready: bool = false,
names: [names_max]u32 = undefined,
resolver: RustResolver,

const Header = struct { end: u32, index: u32 };
const Iterated = struct { index: u32, method: u32 };
const Named = struct { name: []const u8, within: Span };
const Ranged = struct { anchor: u32, index: u32 };
const arrow_mark = "<-";
const binding_marks = [_][]const u8{ ":", ":=", "=" };
const function_nesting_max: u32 = 1 << 10;
const into_iterator_method = "into_iter";
const iteration_method = "iter";
const lifetime_quote = "'";
const make_word = "make";
const names_max: u32 = 1 << 10;
const path_segments_max: u32 = 16;
const self_name = "self";
const variable_word = "var";

pub fn init(context: *const Context) Channels {
    assert(context.tokens.len <= std.math.maxInt(u32));

    return .{ .context = context, .resolver = .{ .context = context } };
}

pub fn iterated_by(channels: *Channels, options: Iterated) bool {
    const context = channels.context;

    assert(options.index < context.tokens.len);
    assert(options.method < context.tokens.len);

    if (context.conventions.channel_word.len == 0) return false;
    if (options.method < 2) return false;

    const is_rust = context.front.language == .rust;
    const method = context.text(context.tokens[options.method]);

    const matches = std.mem.eql(u8, method, iteration_method) or
        (is_rust and std.mem.eql(u8, method, into_iterator_method));

    if (!matches) return false;
    if (!context.tokens[options.method - 1].is_punctuation(.dot)) return false;

    if (is_rust) {
        channels.resolver.prepare();

        switch (rust_channels.iterated_by(&channels.resolver, options.method)) {
            .channel => return true,
            .other => return false,
            .unknown => {},
        }
    }

    const receiver = context.tokens[options.method - 2];
    if (receiver.kind != .identifier) return false;

    const name = context.text(receiver);

    if (options.method >= 3) {
        if (bounded_loops.dots_only(context, context.tokens[options.method - 3])) {
            return channels.declares_in_file(name);
        }
    }

    return channels.declares_in_function(options.index, name);
}

pub fn ranged_over(channels: *Channels, options: Ranged) bool {
    const context = channels.context;

    assert(options.anchor <= options.index);
    assert(options.index < context.tokens.len);

    if (context.conventions.channel_word.len == 0) return false;
    if (context.conventions.iteration_word.len == 0) return false;

    if (context.front.language == .rust) {
        channels.resolver.prepare();

        switch (rust_channels.ranged_over(&channels.resolver, options.anchor)) {
            .channel => return true,
            .other => return false,
            .unknown => {},
        }
    }

    const end = stream.statement_end(context.tokens, options.index + 1);
    const first = channels.range_start(.{ .end = end, .index = options.index }) orelse return false;
    const last = bounded_loops.chain_end(context, .{ .end = end, .first = first }) - 1;

    assert(last >= first);

    if (last + 1 != end) return false;

    const name = context.text(context.tokens[last]);
    if (last == first) return channels.declares_in_function(options.index, name);
    return channels.declares_in_file(name);
}

fn collect(channels: *Channels) void {
    const context = channels.context;
    const channel_word = context.conventions.channel_word;

    assert(!channels.is_ready);
    assert(channel_word.len > 0);

    for (context.tokens, 0..) |token, position| {
        if (token.length != channel_word.len) continue;
        if (!std.mem.eql(u8, context.text(token), channel_word)) continue;

        channels.collect_names_of(@intCast(position));
    }

    channels.is_ready = true;
}

fn collect_names_of(channels: *Channels, channel: u32) void {
    assert(!channels.is_ready);
    assert(channel < channels.context.tokens.len);

    const is_rust = channels.context.front.language == .rust;

    var declared = if (is_rust)
        channels.rust_name_before(channel)
    else
        channels.go_name_before(channel);

    for (channels.count..names_max) |_| {
        const name = declared orelse return;

        assert(name < channel);

        channels.names[channels.count] = name;
        channels.count += 1;
        declared = if (is_rust) null else channels.go_name_grouped_with(name);
    }
}

fn declares(channels: *Channels, options: Named) bool {
    const context = channels.context;

    assert(options.name.len > 0);
    assert(options.within.end() <= context.source.len);

    if (!channels.is_ready) channels.collect();

    for (channels.names[0..channels.count]) |held| {
        const token = context.tokens[held];
        if (token.offset < options.within.offset) continue;
        if (token.offset >= options.within.end()) break;
        if (std.mem.eql(u8, context.text(token), options.name)) return true;
    }

    return false;
}

fn declares_in_file(channels: *Channels, name: []const u8) bool {
    assert(name.len > 0);

    const length: u32 = @intCast(channels.context.source.len);

    assert(length >= name.len);

    return channels.declares(.{ .name = name, .within = .{ .offset = 0, .length = length } });
}

fn declares_in_function(channels: *Channels, index: u32, name: []const u8) bool {
    const context = channels.context;

    assert(index < context.tokens.len);
    assert(name.len > 0);

    var outermost = context.function_at(context.tokens[index].offset) orelse return false;

    for (0..function_nesting_max) |_| {
        outermost = outermost.ancestor_of(.function) orelse
            outermost.ancestor_of(.lambda) orelse break;
    }

    return channels.declares(.{ .name = name, .within = outermost.span() });
}

fn go_name_before(channels: *const Channels, channel: u32) ?u32 {
    const context = channels.context;

    assert(context.front.language != .rust);
    assert(channel < context.tokens.len);

    var before = context.significant_before(channel) orelse return null;

    if (channels.spells(before, arrow_mark)) {
        before = context.significant_before(before) orelse return null;
    }

    if (context.tokens[before].kind == .identifier) return before;
    if (!context.tokens[before].is_punctuation(.paren_open)) return null;

    const called = context.significant_before(before) orelse return null;
    if (!channels.spells(called, make_word)) return channels.name_bound_by(called);

    return channels.name_bound_by(context.significant_before(called) orelse return null);
}

fn go_name_grouped_with(channels: *const Channels, name: u32) ?u32 {
    const context = channels.context;

    assert(context.front.language != .rust);
    assert(context.tokens[name].kind == .identifier);

    const comma = context.significant_before(name) orelse return null;
    if (!context.tokens[comma].is_punctuation(.comma)) return null;

    const grouped = context.significant_before(comma) orelse return null;
    if (context.tokens[grouped].kind != .identifier) return null;
    if (grouped == 0) return null;

    const opens = switch (context.tokens[grouped - 1].kind) {
        .block_start, .newline => true,
        .keyword => channels.spells(grouped - 1, variable_word),
        .punctuation => |punctuation| switch (punctuation) {
            .comma, .paren_open, .semicolon => true,
            else => false,
        },
        else => false,
    };

    if (!opens) return null;
    return grouped;
}

fn name_bound_by(channels: *const Channels, mark: u32) ?u32 {
    const context = channels.context;

    assert(mark < context.tokens.len);

    if (!scan.word_in(&binding_marks, context.text(context.tokens[mark]))) return null;

    const name = context.significant_before(mark) orelse return null;
    if (context.tokens[name].kind != .identifier) return null;

    assert(name < mark);

    return name;
}

fn range_start(channels: *const Channels, header: Header) ?u32 {
    const context = channels.context;

    assert(header.index < header.end);
    assert(header.end <= context.tokens.len);

    const iteration_word = context.conventions.iteration_word;

    var first: u32 = for (header.index + 1..header.end) |position| {
        if (channels.spells(@intCast(position), iteration_word)) break @intCast(position + 1);
    } else return null;

    const is_rust = context.front.language == .rust;

    if (is_rust) {
        if (first < header.end) {
            if (context.tokens[first].is_punctuation(.ampersand)) first += 1;
        }

        if (first < header.end) {
            if (context.tokens[first].is_keyword(.mutable)) first += 1;
        }
    }

    if (first >= header.end) return null;

    const opens_a_path = context.tokens[first].kind == .identifier or
        (is_rust and channels.spells(first, self_name));

    if (!opens_a_path) return null;

    assert(first > header.index);

    return first;
}

fn rust_name_before(channels: *const Channels, channel: u32) ?u32 {
    const context = channels.context;

    assert(context.front.language == .rust);
    assert(channel < context.tokens.len);

    var before = context.significant_before(channel) orelse return null;

    for (0..path_segments_max) |_| {
        if (!context.is_path_separator(context.tokens[before])) break;

        const segment = context.significant_before(before) orelse return null;

        before = switch (context.tokens[segment].kind) {
            .identifier, .keyword => context.significant_before(segment) orelse return null,
            else => segment,
        };
    }

    if (context.tokens[before].is_keyword(.mutable)) {
        before = context.significant_before(before) orelse return null;
    }

    if (before > 0) {
        if (channels.spells(before - 1, lifetime_quote)) {
            before = context.significant_before(before - 1) orelse return null;
        }
    }

    if (context.tokens[before].is_punctuation(.ampersand)) {
        before = context.significant_before(before) orelse return null;
    }

    return channels.name_bound_by(before);
}

fn spells(channels: *const Channels, index: u32, word: []const u8) bool {
    assert(index < channels.context.tokens.len);
    assert(word.len > 0);

    return std.mem.eql(u8, channels.context.text(channels.context.tokens[index]), word);
}
