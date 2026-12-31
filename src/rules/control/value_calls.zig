const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const float_types = @import("float_types.zig");
const support = @import("../support.zig");
const type_places = @import("type_places.zig");
const value_places = @import("value_places.zig");
const value_sources = @import("value_sources.zig");
const Calls = scylla.Calls;
const Context = @import("../context.zig");
const TokenRange = Context.TokenRange;
const View = scylla.View;

pub const Call = struct {
    arguments: TokenRange,
    callee: u32,
    macro: ?u32,
    start: u32,

    pub fn base(call: *const Call, context: *const Context) ?TokenRange {
        assert(call.start <= call.callee);
        assert(call.arguments.end <= context.tokens.len);

        if (!call.is_a_member(context)) return null;
        if (call.callee < call.start + 2) return null;
        return .{ .end = call.callee - 1, .start = call.start };
    }

    pub fn is_a_member(call: *const Call, context: *const Context) bool {
        assert(call.callee < context.tokens.len);
        assert(call.start <= call.callee);

        if (call.callee == call.start) return false;

        const joint = context.tokens[call.callee - 1];
        if (joint.is_punctuation(.dot)) return true;
        if (context.is_path_separator(joint)) return true;
        return std.mem.eql(u8, context.text(joint), optional_joint);
    }
};

pub const Returned = struct {
    admits: bool,
    count: u32,
    is_whole: bool,
    ranges: [range_count_max]TokenRange,
    row_count: u32,

    const any: Returned = .{
        .admits = true,
        .count = 0,
        .is_whole = true,
        .ranges = undefined,
        .row_count = 0,
    };

    const nothing: Returned = .{
        .admits = false,
        .count = 0,
        .is_whole = true,
        .ranges = undefined,
        .row_count = 0,
    };

    const unread: Returned = .{
        .admits = false,
        .count = 0,
        .is_whole = false,
        .ranges = undefined,
        .row_count = 0,
    };

    pub fn slice(returned: *const Returned) []const TokenRange {
        assert(returned.count <= range_count_max);

        return returned.ranges[0..returned.count];
    }

    fn push(returned: *Returned, context: *const Context, range: TokenRange) void {
        assert(range.start < range.end);
        assert(range.end <= context.tokens.len);

        const text = context.text(context.tokens[range.start]);
        const repeats = range.start + 1 == range.end and !std.mem.eql(u8, text, self_type_name);

        if (repeats) {
            for (returned.slice()) |held| {
                if (held.start + 1 != held.end) continue;
                if (std.mem.eql(u8, context.text(context.tokens[held.start]), text)) return;
            }
        }

        if (returned.count == range_count_max) {
            returned.admits = true;

            return;
        }

        returned.ranges[returned.count] = range;
        returned.count += 1;
    }
};

const Holder = union(enum) {
    any,
    container: []const u8,
    foreign,
};

const import_builtin = "@import";
const alias_count_max: u32 = 4;
const member_count_max: u32 = 16;
const name_depth_max: u32 = 3;
const optional_joint = "?.";
const range_count_max: u32 = 16;
const row_count_max: u32 = 256;
const self_type_name = "Self";

pub fn returned_by(context: *const Context, call: *const Call) Returned {
    assert(call.callee < context.tokens.len);
    assert(context.tokens[call.callee].kind == .identifier);

    if (call.base(context)) |base| {
        const name = context.text(context.tokens[call.callee]);

        switch (holder_of(context, call, base)) {
            .any => return returned_by_name(context, name),
            .container => |held| {
                const method = context.tables.method_of(
                    &.{ .held = held, .name = name },
                ) orelse return returned_by_name(context, name);

                return returned_from(context, context.view(method.node));
            },
            .foreign => return .unread,
        }
    }

    const binding = float_types.binding_named(
        context,
        .{ .index = call.callee, .macro = call.macro },
    ) orelse return .unread;

    return returned_from(context, function_bound(context, binding) orelse return .unread);
}

fn function_bound(context: *const Context, binding: u32) ?View {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    const held = bindings.at(binding);
    if (held.node >= context.front.node_count()) return null;

    switch (held.class) {
        .function, .method => {
            var view = context.view(held.node);

            for (0..name_depth_max) |_| {
                if (view.as_function() != null) return view;

                view = view.parent() orelse return null;
            }

            return null;
        },
        .constant, .local, .other => return function_held(context, binding),
        .field, .import, .parameter, .type, .variant => return null,
    }
}

fn function_held(context: *const Context, binding: u32) ?View {
    assert(binding < context.front.bindings().count());

    const source = value_sources.source_of(context, .{ .binding = binding, .is_a_type = false });

    const place = switch (source) {
        .absent, .any => return null,
        .place => |held| held,
    };

    if (place.is_a_type) return null;
    if (place.steps.count > 0) return null;

    const range = value_places.trimmed(context, place.range);
    if (range.start >= range.end) return null;

    const offset = context.tokens[range.start].offset;
    const found = context.function_at(offset) orelse return null;
    if (found.span().offset != offset) return null;

    assert(found.as_function() != null);

    return found;
}

fn holder_of(context: *const Context, call: *const Call, base: TokenRange) Holder {
    assert(base.start < base.end);
    assert(base.end < context.tokens.len);

    if (is_foreign(context, call, base)) return .foreign;

    const joint = context.tokens[base.end];
    if (!context.is_path_separator(joint)) return receiver_of(context, call, base);

    const last = context.tokens[base.end - 1];
    if (last.kind != .identifier) return .any;
    if (std.mem.eql(u8, context.text(last), self_type_name)) return .any;
    return .{ .container = context.text(last) };
}

fn is_foreign(context: *const Context, call: *const Call, base: TokenRange) bool {
    assert(base.start < base.end);
    assert(base.end <= context.tokens.len);

    const bindings = context.front.bindings();
    var index = base.start;

    for (0..alias_count_max) |_| {
        const token = context.tokens[index];
        if (token.kind != .identifier) return false;
        if (std.mem.eql(u8, context.text(token), self_type_name)) return false;

        const binding = float_types.binding_named(
            context,
            .{ .index = index, .macro = call.macro },
        ) orelse return true;

        if (bindings.at(binding).class == .import) return true;
        if (context.front.language != .zig) return false;

        const source = value_sources.source_of(
            context,
            .{ .binding = binding, .is_a_type = false },
        );

        const range = switch (source) {
            .absent, .any => return false,
            .place => |place| place.range,
        };

        if (range.start >= range.end) return false;

        const first = context.text(context.tokens[range.start]);
        if (std.mem.eql(u8, first, import_builtin)) return true;
        if (!spells_a_path(context, range)) return false;

        index = range.start;
    }

    return true;
}

fn receiver_of(context: *const Context, call: *const Call, base: TokenRange) Holder {
    assert(base.start < base.end);
    assert(base.end <= context.tokens.len);

    if (base.start + 1 != base.end) return .any;

    const bindings = context.front.bindings();
    const binding = float_types.binding_named(
        context,
        .{ .index = base.start, .macro = call.macro },
    ) orelse return .any;

    if (bindings.at(binding).class == .type) return .any;

    const source = value_sources.source_of(context, .{ .binding = binding, .is_a_type = false });

    const place = switch (source) {
        .absent, .any => return .any,
        .place => |held| held,
    };

    if (!place.is_a_type) return .any;
    if (place.steps.count > 0) return .any;

    const range = type_places.payload_in(context, place.range);
    if (range.start >= range.end) return .any;
    if (context.tokens[range.start].kind != .identifier) return .any;

    const typed = float_types.binding_named(
        context,
        .{ .index = range.start, .macro = null },
    ) orelse return .foreign;

    return switch (bindings.at(typed).class) {
        .import => .foreign,
        .type => .{ .container = context.span_text(bindings.at(typed).name) },
        .constant, .field, .function, .local, .method, .other, .parameter, .variant => .any,
    };
}

fn returned_by_function(context: *const Context, view: View) Returned {
    assert(view.index() < view.node_count());
    assert(context.tokens.len <= std.math.maxInt(u32));

    const function = view.as_function() orelse return .unread;

    const span = support.returns_span(context, function) orelse {
        return switch (context.front.language) {
            .javascript, .typescript => .any,
            .css, .go, .markup, .odin, .python, .rust, .zig => .unread,
        };
    };

    assert(span.end() <= context.source.len);

    const first = context.lexer_index_from(span.offset);
    const end = context.lexer_index_from(span.end());
    if (first >= end) return .unread;

    const start = if (context.tokens[first].is_punctuation(.colon)) first + 1 else first;
    if (start >= end) return .unread;

    var returned: Returned = .nothing;

    returned.push(context, .{ .end = end, .start = start });

    return returned;
}

fn returned_by_group(context: *const Context, group: View) Returned {
    assert(group.odin.kind() == .overloaded_procedure_declaration);
    assert(group.index() < group.node_count());

    var children = group.children();
    var returned: Returned = .nothing;

    if (children.next() == null) return .any;

    for (0..member_count_max) |_| {
        const child = children.next() orelse return returned;
        const name = context.lexer_index_from(child.span().offset);

        const binding = float_types.binding_named(
            context,
            .{ .index = name, .macro = null },
        ) orelse return .any;

        const function = function_bound(context, binding) orelse return .any;
        const held = returned_by_function(context, function);
        if (!held.is_whole) return .any;

        for (held.slice()) |range| returned.push(context, range);
    }

    return .any;
}

fn returned_by_name(context: *const Context, name: []const u8) Returned {
    const tables = context.tables;

    assert(name.len > 0);
    assert(tables.names.count() == tables.functions().len);

    const start = tables.names_start(&.{ .first = name, .second = context.source });
    var returned: Returned = .nothing;

    for (tables.names.const_slice()[start..], 0..) |position, step| {
        const row = &tables.functions()[position];
        if (!std.mem.eql(u8, context.span_text(row.name), name)) break;
        if (step == row_count_max) return .any;

        const held = returned_from(context, context.view(row.node));
        if (held.admits) return .any;
        if (!held.is_whole) returned.is_whole = false;

        returned.row_count += 1;

        for (held.slice()) |range| returned.push(context, range);
    }

    if (returned.count == 0) returned.is_whole = false;

    return returned;
}

fn returned_from(context: *const Context, view: View) Returned {
    assert(view.index() < view.node_count());

    if (view == .odin) {
        if (view.odin.kind() == .overloaded_procedure_declaration) {
            return returned_by_group(context, view);
        }
    }

    return returned_by_function(context, view);
}

fn spells_a_path(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    return float_types.path_last(context, .{
        .end = range.end,
        .start = range.start,
    }) + 1 == range.end;
}
