const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Context = @import("context.zig");
const Span = scylla.Span;
const View = scylla.View;
const collection_mark = ':';
const folder_mark = '/';
const quote_length: usize = 1;
const standard_collections = [_][]const u8{ "base:", "core:" };

pub fn is_standard(path: []const u8) bool {
    assert(path.len <= std.math.maxInt(u32));

    for (standard_collections) |collection| {
        if (std.mem.startsWith(u8, path, collection)) return true;
    }

    return false;
}

pub fn name_of(path: []const u8) []const u8 {
    assert(path.len <= std.math.maxInt(u32));

    const collection = if (std.mem.findScalarLast(u8, path, collection_mark)) |at| at + 1 else 0;
    const folder = if (std.mem.findScalarLast(u8, path, folder_mark)) |at| at + 1 else 0;
    const name = path[@max(collection, folder)..];

    assert(name.len <= path.len);

    return name;
}

pub fn path_of(context: *const Context, name: Span) ?[]const u8 {
    assert(context.front.language == .odin);
    assert(name.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(name) orelse return null;
    const binding = bindings.at(bindings.reference_at(reference).resolution.bound);
    if (binding.class != .import) return null;

    const written = context.view(binding.node).odin.child_first_of(.string) orelse return null;
    const text = context.span_text(written.span());
    if (text.len <= 2 * quote_length) return null;
    return text[quote_length .. text.len - quote_length];
}

pub fn receives(context: *const Context, member: u32, path: []const u8) bool {
    assert(member < context.tokens.len);
    assert(is_standard(path));

    const receiver = receiver_of(context, member) orelse return false;
    if (path_of(context, receiver)) |imported| return std.mem.eql(u8, imported, path);
    if (context.front.bindings().reference_bound_named(receiver) != null) return false;
    return std.mem.eql(u8, context.span_text(receiver), name_of(path));
}

pub fn receiver_of(context: *const Context, member: u32) ?Span {
    assert(context.front.language == .odin);
    assert(member < context.tokens.len);

    const dot = context.significant_before(member) orelse return null;
    if (!context.tokens[dot].is_punctuation(.dot)) return null;

    const receiver = context.significant_before(dot) orelse return null;
    if (context.tokens[receiver].kind != .identifier) return null;

    if (context.significant_before(receiver)) |before| {
        if (context.tokens[before].is_punctuation(.dot)) return null;
    }

    return context.tokens[receiver].span();
}
