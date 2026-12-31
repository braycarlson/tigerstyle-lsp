const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const float_types = @import("float_types.zig");
const value_places = @import("value_places.zig");
const Context = @import("../context.zig");
const Enclosures = @import("../enclosures.zig");
const Place = value_places.Place;
const RustResolver = @import("../rust_resolver.zig");
const Step = value_places.Step;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;
const scan = scylla.scan;

pub const Stepped = union(enum) {
    absent,
    any,
    binding: u32,
    moved: Place,
    stuck: TokenRange,
    value: u32,
};

const Group = struct {
    is_a_list: bool,
    range: TokenRange,
};

const angle_token_count_max: u32 = 256;
const container_slot = Enclosures.slot_of(.@"struct").?;
const container_words = [_][]const u8{ "extern", "packed", "struct", "union" };
const header_token_count_max: u32 = 64;
const item_count_max: u32 = 64;
const layer_count_max: u32 = 16;
const member_count_max: u32 = 64;
const odin_component_names = [_][]const u8{ "a", "b", "g", "r", "w", "x", "y", "z" };
const odin_optional_type = "Maybe";

const python_mapping_types = [_][]const u8{
    "ChainMap",
    "Counter",
    "DefaultDict",
    "Dict",
    "Mapping",
    "MutableMapping",
    "OrderedDict",
    "TypedDict",
    "defaultdict",
    "dict",
};

const receive_mark = "<-";
const script_size_names = [_][]const u8{ "byteLength", "length", "size" };
const self_type_name = "Self";
const this_type_builtin = "@This";
const typescript_map_types = [_][]const u8{ "Map", "ReadonlyMap" };
const vanishing_types = [_][]const u8{ "None", "null", "undefined" };
const variadic_marks = [_][]const u8{ "..", "..." };
const zig_slice_names = [_][]const u8{ "len", "ptr" };

pub fn angle_close(context: *const Context, bounds: struct { end: u32, open: u32 }) ?u32 {
    assert(bounds.open < bounds.end);
    assert(bounds.end <= context.tokens.len);

    var depth: u32 = 0;

    for (bounds.open..@min(bounds.end, bounds.open + angle_token_count_max)) |position| {
        const text = context.text(context.tokens[position]);

        if (std.mem.eql(u8, text, "<")) depth += 1;
        if (std.mem.eql(u8, text, ">")) depth -|= 1;
        if (std.mem.eql(u8, text, ">>")) depth -|= 2;

        if (depth == 0) return @intCast(position);
    }

    return null;
}

pub fn enclosing_type(context: *const Context, offset: u32) ?TokenRange {
    assert(offset <= context.source.len);
    assert(context.front.language == .rust);

    const container = container_at(context, offset) orelse return null;
    if (container.rust.kind() != .item_impl) return null;

    var children = container.children();
    var spelled: ?View = null;

    for (0..item_count_max) |_| {
        const child = children.next() orelse break;

        switch (child.rust.kind()) {
            .generics, .impl_item_const, .impl_item_type, .path, .where_clause => {},
            .impl_item_fn => break,
            else => spelled = child,
        }
    }

    return range_of(context, spelled orelse return null);
}

pub fn payload_in(context: *const Context, raw: TokenRange) TokenRange {
    assert(raw.start <= raw.end);
    assert(raw.end <= context.tokens.len);

    var range: TokenRange = .{ .end = raw.end, .start = float_types.payload_start(context, raw) };

    for (0..layer_count_max) |_| {
        range = value_places.trimmed(context, range);
        if (range.start >= range.end) return range;

        const inner = unlayered(context, range) orelse return range;

        assert(inner.start >= range.start);
        assert(inner.end <= range.end);

        range = inner;
    }

    return range;
}

pub fn range_of(context: *const Context, node: View) TokenRange {
    assert(node.index() < node.node_count());
    assert(node.span().end() <= context.source.len);

    const span = node.span();
    const start = context.lexer_index_from(span.offset);

    return .{ .end = @max(start, context.lexer_index_from(span.end())), .start = start };
}

pub fn reads_a_size(context: *const Context, place: *const Place) bool {
    assert(place.range.start <= place.range.end);
    assert(place.range.end <= context.tokens.len);

    const key = switch (place.steps.last() orelse return false) {
        .key => |held| held,
        .element, .iterated, .pointee, .position, .result, .unknown => return false,
    };

    return switch (context.front.language) {
        .css, .go, .markup, .odin, .python, .rust => false,
        .javascript, .typescript => scan.word_in(&script_size_names, key),
        .zig => scan.word_in(&zig_slice_names, key),
    };
}

pub fn spells_a_container(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (context.front.language != .zig) return false;
    return scan.word_in(&container_words, context.text(context.tokens[range.start]));
}

pub fn step(context: *const Context, place: *const Place) Stepped {
    assert(place.is_a_type);
    assert(place.steps.count > 0);

    const range = payload_in(context, place.range);
    if (range.start >= range.end) return .absent;

    const held = place.at(range);
    if (place.steps.last().? == .pointee) return .{ .moved = popped(&held, range) };

    if (written_group(context, range)) |group| return step_into(context, &held, group);

    if (step_map_entry(context, &held)) |moved| return .{ .moved = moved };

    switch (place.steps.last().?) {
        .element, .position => if (element_in(context, range)) |element| {
            return .{ .moved = popped(&held, element) };
        },
        .key => |key| if (context.tokens[range.start].is_punctuation(.bracket_open)) {
            const names_an_element = context.front.language == .odin and
                scan.word_in(&odin_component_names, key);

            if (!names_an_element) return .absent;
            if (element_in(context, range)) |element| return .{ .moved = popped(&held, element) };
        },
        .iterated => |position| if (step_iterated(context, &held, position)) |stepped| {
            return stepped;
        },
        .pointee, .result, .unknown => {},
    }

    const stepped = step_named(context, &held);
    if (stepped != .stuck) return stepped;
    return if (reads_a_size(context, &held)) .absent else stepped;
}

pub fn step_declared(context: *const Context, binding: u32, place: *const Place) Stepped {
    assert(binding < context.front.bindings().count());
    assert(place.is_a_type);
    assert(place.steps.count > 0);

    if (declares_an_enumeration(context, binding)) {
        return if (place.steps.last().? == .result) .absent else .any;
    }

    if (declares_a_python_class(context, binding)) {
        return step_into_a_class(context, binding, place.steps.last().?);
    }

    const container = container_of(context, binding) orelse return .{ .binding = binding };
    const group = fields_of(context, container) orelse return .any;

    return step_into(context, place, group);
}

pub fn step_enclosing(context: *const Context, place: *const Place) Stepped {
    assert(place.is_a_type);
    assert(place.steps.count > 0);

    const offset = context.tokens[place.range.start].offset;

    if (context.front.language == .rust) {
        const spelled = enclosing_type(context, offset) orelse return .any;
        if (spelled.start == place.range.start) return .any;
        return .{ .moved = place.at(spelled) };
    }

    const container = container_at(context, offset) orelse return .any;
    const group = fields_of(context, container) orelse return .any;

    return step_into(context, place, group);
}

fn argument_last(context: *const Context, group: TokenRange) ?TokenRange {
    assert(group.start <= group.end);
    assert(group.end <= context.tokens.len);

    var found: ?TokenRange = null;

    for (0..item_count_max) |position| {
        const item = value_places.nth_in(context, group, @intCast(position)) orelse break;

        found = item;
    }

    return found;
}

fn arguments_in(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (context.tokens[range.start].kind != .identifier) return null;

    const open = float_types.path_last(context, .{ .end = range.end, .start = range.start }) + 1;
    if (open >= range.end) return null;

    const close = switch (context.front.language) {
        .css, .go, .javascript, .markup, .zig => return null,
        .odin => if (context.tokens[open].is_punctuation(.paren_open))
            context.pairs.partner_of(open) orelse return null
        else
            return null,
        .python => if (context.tokens[open].is_punctuation(.bracket_open))
            context.pairs.partner_of(open) orelse return null
        else
            return null,
        .rust, .typescript => if (std.mem.eql(u8, context.text(context.tokens[open]), "<"))
            angle_close(context, .{ .end = range.end, .open = open }) orelse return null
        else
            return null,
    };

    if (close + 1 != range.end) return null;
    return .{ .end = close, .start = open + 1 };
}

fn container_at(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const found = context.enclosures.innermost(context.front, .{
        .offset = offset,
        .slot = container_slot,
    });

    return switch (found) {
        .absent, .unordered => null,
        .found => |position| context.view(position),
    };
}

fn container_of(context: *const Context, binding: u32) ?View {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    const node = bindings.at(binding).node;
    if (node >= context.front.node_count()) return null;

    const declared = context.view(node);

    switch (declared) {
        .go => {
            const above = declared.parent() orelse return null;
            if (above.go.kind() != .type_spec) return null;

            const spelled = above.children().last() orelse return null;

            return if (spelled.go.kind() == .struct_type) spelled else null;
        },
        .javascript => |held| switch (held.kind()) {
            .class_declaration, .interface_declaration => return declared,
            else => return null,
        },
        .odin => {
            const above = declared.parent() orelse return null;

            return if (above.odin.kind() == .struct_declaration) above else null;
        },
        .python => return null,
        .rust => {
            const above = declared.parent() orelse return null;

            return switch (above.rust.kind()) {
                .item_struct, .item_union, .variant => above,
                else => null,
            };
        },
        .zig => |held| {
            if (held.kind() != .var_decl) return null;

            const value = declared.children().last() orelse return null;
            if (value.as_container() != null) return value;
            if (!std.mem.startsWith(u8, value.text(context.source), this_type_builtin)) return null;
            return container_at(context, value.span().offset);
        },
    }
}

fn declares_a_python_class(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    if (context.front.language != .python) return false;

    const node = bindings.at(binding).node;
    if (node >= context.front.node_count()) return false;
    return context.view(node).python.kind() == .class_def;
}

fn declares_an_enumeration(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    if (context.front.language != .rust) return false;

    const node = bindings.at(binding).node;
    if (node >= context.front.node_count()) return false;

    const above = context.view(node).rust.parent() orelse return false;

    return above.kind() == .item_enum;
}

fn element_after(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    var cursor = range.start;

    for (0..layer_count_max) |_| {
        if (cursor >= range.end) return null;

        const token = context.tokens[cursor];
        const text = context.text(token);

        if (token.is_punctuation(.bracket_open)) {
            const close = context.pairs.partner_of(cursor) orelse return null;
            if (close + 1 >= range.end) return null;
            return .{ .end = range.end, .start = close + 1 };
        }

        if (std.mem.eql(u8, text, "chan")) {
            if (cursor + 1 >= range.end) return null;
            return .{ .end = range.end, .start = cursor + 1 };
        }

        if (scan.word_in(&variadic_marks, text)) {
            if (cursor + 1 >= range.end) return null;
            return .{ .end = range.end, .start = cursor + 1 };
        }

        const precedes = std.mem.eql(u8, text, "map") or
            std.mem.eql(u8, text, "matrix") or
            std.mem.eql(u8, text, receive_mark) or
            std.mem.startsWith(u8, text, "#");

        if (!precedes) return null;

        cursor += 1;
    }

    return null;
}

fn element_in(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    switch (context.front.language) {
        .css, .javascript, .markup => return null,
        .go, .odin, .zig => return element_after(context, range),
        .python => return argument_last(context, arguments_in(context, range) orelse return null),
        .rust => {
            if (context.tokens[range.start].is_punctuation(.bracket_open)) {
                const close = context.pairs.partner_of(range.start) orelse return null;
                const inner: TokenRange = .{ .end = close, .start = range.start + 1 };

                return value_places.nth_in(context, inner, 0);
            }

            return argument_last(context, arguments_in(context, range) orelse return null);
        },
        .typescript => {
            const last = range.end - 1;

            if (context.tokens[last].is_punctuation(.bracket_close)) {
                const open = context.pairs.partner_of(last) orelse return null;
                if (open <= range.start) return null;
                return .{ .end = open, .start = range.start };
            }

            return argument_last(context, arguments_in(context, range) orelse return null);
        },
    }
}

fn fields_of(context: *const Context, container: View) ?Group {
    assert(container.index() < container.node_count());

    const range = range_of(context, container);
    var cursor = range.start;

    for (0..header_token_count_max) |_| {
        if (cursor >= range.end) return null;

        const token = context.tokens[cursor];
        const is_a_list = context.front.language == .rust and token.is_punctuation(.paren_open);
        const opens = token.kind == .block_start or is_a_list;

        if (opens) {
            const close = context.pairs.partner_of(cursor) orelse return null;

            return .{
                .is_a_list = is_a_list,
                .range = .{ .end = close, .start = cursor + 1 },
            };
        }

        cursor = value_places.past_group(context, cursor);
    }

    return null;
}

fn heads_a_path(context: *const Context, range: TokenRange) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    return float_types.path_last(context, .{
        .end = range.end,
        .start = range.start,
    }) != range.start;
}

fn go_names_an_item(context: *const Context, item: TokenRange) bool {
    assert(context.front.language == .go);
    assert(item.start < item.end);

    if (item.start + 1 >= item.end) return false;
    if (context.tokens[item.start].kind != .identifier) return false;

    const after = context.tokens[item.start + 1];
    if (after.is_punctuation(.dot)) return false;
    if (!after.is_punctuation(.bracket_open)) return true;

    const close = context.pairs.partner_of(item.start + 1) orelse return false;

    return close + 1 != item.end;
}

fn item_is_typed(context: *const Context, inner: TokenRange) bool {
    assert(inner.start <= inner.end);
    assert(inner.end <= context.tokens.len);

    if (inner.start == inner.end) return true;
    if (type_after_colon(context, inner) != null) return true;
    if (context.front.language != .go) return false;
    return go_names_an_item(context, inner);
}

fn item_named(context: *const Context, group: TokenRange, position: u32) ?TokenRange {
    assert(group.start <= group.end);
    assert(group.end <= context.tokens.len);

    if (position >= item_count_max) return null;

    const item = value_places.nth_in(context, group, position) orelse return null;

    if (context.front.language == .go) {
        if (!names_its_items(context, group)) return item;
    } else if (type_after_colon(context, item)) |typed| {
        return typed;
    } else {
        if (context.front.language != .odin) return item;
    }

    for (position..item_count_max) |later| {
        const held = value_places.nth_in(context, group, @intCast(later)) orelse return item;

        if (context.front.language == .go) {
            if (go_names_an_item(context, held)) return .{
                .end = held.end,
                .start = held.start + 1,
            };
        } else {
            if (type_after_colon(context, held)) |typed| return typed;
        }
    }

    return item;
}

fn names_its_items(context: *const Context, group: TokenRange) bool {
    assert(context.front.language == .go);
    assert(group.end <= context.tokens.len);

    for (0..item_count_max) |position| {
        const item = value_places.nth_in(context, group, @intCast(position)) orelse return false;
        if (go_names_an_item(context, item)) return true;
    }

    return false;
}

fn popped(place: *const Place, range: TokenRange) Place {
    assert(place.steps.count > 0);
    assert(range.start <= range.end);

    return .{
        .is_a_type = place.is_a_type,
        .macro = place.macro,
        .range = range,
        .steps = place.steps.popped(),
    };
}

fn returned_container(context: *const Context, binding: u32) ?View {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    if (context.front.language != .zig) return null;

    const node = bindings.at(binding).node;
    if (node >= context.front.node_count()) return null;

    const function = context.view(node).as_function() orelse return null;
    const body = function.body() orelse return null;
    const statement = body.children().last() orelse return null;
    if (statement.zig.kind() != .@"return") return null;

    const returned = statement.child_first() orelse return null;

    return if (returned.as_container() == null) null else returned;
}

fn sole_member(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    switch (context.front.language) {
        .python, .typescript => {},
        .css, .go, .javascript, .markup, .odin, .rust, .zig => return null,
    }

    var cursor = range.start;
    var found: ?TokenRange = null;
    var start = range.start;
    var part_count: u32 = 0;

    for (range.start..range.end + 1) |_| {
        const ends = cursor == range.end or
            std.mem.eql(u8, context.text(context.tokens[cursor]), "|");

        if (ends) {
            const part = value_places.trimmed(context, .{ .end = cursor, .start = start });

            const vanishes = part.start + 1 == part.end and
                scan.word_in(&vanishing_types, context.text(context.tokens[part.start]));

            part_count += 1;
            start = cursor + 1;

            if (!vanishes) {
                if (found != null) return null;

                found = part;
            }
        }

        if (cursor == range.end) break;

        cursor = value_places.past_group(context, cursor);
    }

    if (part_count < 2) return null;
    return found;
}

fn step_into(context: *const Context, place: *const Place, group: Group) Stepped {
    assert(place.is_a_type);
    assert(place.steps.count > 0);
    assert(group.range.end <= context.tokens.len);

    switch (place.steps.last().?) {
        .element, .iterated => {
            if (group.is_a_list) return .{ .stuck = group.range };

            if (context.front.language == .typescript) {
                if (value_places.signed_in(context, group.range)) |typed| {
                    return .{ .moved = popped(place, typed) };
                }

                return .{ .stuck = group.range };
            }

            return .any;
        },
        .key => |key| {
            if (group.is_a_list) return .absent;

            const entry = value_places.keyed_in(context, group.range, key) orelse {
                const typed = value_places.signed_in(context, group.range) orelse return .any;

                return .{ .moved = popped(place, typed) };
            };

            var moved = popped(place, entry.range);

            moved.is_a_type = !entry.is_assigned;

            return .{ .moved = moved };
        },
        .position => |position| {
            const item = item_named(context, group.range, position) orelse {
                return .{ .stuck = group.range };
            };

            return .{ .moved = popped(place, item) };
        },
        .pointee, .result => return .absent,
        .unknown => return .any,
    }
}

fn step_into_a_class(context: *const Context, class: u32, taken: Step) Stepped {
    const bindings = context.front.bindings();

    assert(class < bindings.count());
    assert(context.front.language == .python);

    const name = switch (taken) {
        .element, .iterated, .position, .unknown => return .any,
        .key => |key| key,
        .pointee, .result => return .absent,
    };

    var candidates = context.names().bindings_named(name);

    for (0..member_count_max) |_| {
        const index = candidates.next() orelse return .any;
        const held = bindings.at(index);
        if (held.class != .local) continue;
        if (!std.mem.eql(u8, context.span_text(held.name), name)) continue;
        if (bindings.scope_at(held.scope).node != bindings.at(class).node) continue;
        return .{ .value = index };
    }

    return .any;
}

fn step_iterated(context: *const Context, place: *const Place, position: u32) ?Stepped {
    const range = place.range;

    assert(range.start < range.end);
    assert(position < 2);

    if (context.front.language == .python) {
        const last = float_types.path_last(context, .{ .end = range.end, .start = range.start });
        const arguments = arguments_in(context, range) orelse return null;
        const maps = scan.word_in(&python_mapping_types, context.text(context.tokens[last]));
        const element = if (maps)
            value_places.nth_in(context, arguments, 0)
        else
            argument_last(context, arguments);

        return .{ .moved = popped(place, element orelse return null) };
    }

    if (std.mem.eql(u8, context.text(context.tokens[range.start]), "map")) {
        if (range.start + 1 >= range.end) return null;

        const close = context.pairs.partner_of(range.start + 1) orelse return null;
        if (close + 1 >= range.end) return null;

        return .{ .moved = popped(
            place,
            if (position == 0)
                .{ .end = close, .start = range.start + 2 }
            else
                .{ .end = range.end, .start = close + 1 },
        ) };
    }

    const element = element_after(context, range) orelse return null;
    const first = context.tokens[range.start];
    const counts = first.is_punctuation(.bracket_open) or
        scan.word_in(&variadic_marks, context.text(first));

    if (counts) {
        const element_first = context.front.language == .odin;
        if ((position == 0) != element_first) return .absent;
    }

    return .{ .moved = popped(place, element) };
}

fn step_map_entry(context: *const Context, place: *const Place) ?Place {
    const range = place.range;

    assert(range.start < range.end);
    assert(place.steps.count > 0);

    if (context.front.language != .typescript) return null;
    if (place.steps.last().? != .element) return null;

    const head = context.text(context.tokens[range.start]);
    if (!scan.word_in(&typescript_map_types, head)) return null;

    const entry = popped(place, range);

    const position = switch (entry.steps.last() orelse return null) {
        .position => |held| held,
        .element, .iterated, .key, .pointee, .result, .unknown => return null,
    };

    const arguments = arguments_in(context, range) orelse return null;
    const argument = value_places.nth_in(context, arguments, position) orelse return null;

    return popped(&entry, argument);
}

fn step_named(context: *const Context, place: *const Place) Stepped {
    assert(place.is_a_type);
    assert(place.range.start < place.range.end);

    const range = place.range;
    const first = context.tokens[range.start];
    const text = context.text(first);

    const names_the_enclosing = std.mem.eql(u8, text, this_type_builtin) or
        std.mem.eql(u8, text, self_type_name);

    if (names_the_enclosing) {
        if (float_types.binding_named(context, .{ .index = range.start, .macro = null }) == null) {
            return step_enclosing(context, place);
        }
    }

    if (first.kind != .identifier) return .{ .stuck = range };

    const binding = float_types.binding_named(
        context,
        .{ .index = range.start, .macro = place.macro },
    ) orelse return .{ .stuck = range };

    switch (context.front.bindings().at(binding).class) {
        .function, .method => {
            const container = returned_container(context, binding) orelse return .any;

            return step_into(context, place, fields_of(context, container) orelse return .any);
        },
        .import => return .{ .stuck = range },
        .constant, .field, .local, .other, .parameter, .type, .variant => {},
    }

    if (heads_a_path(context, range)) return step_path(context, place);

    return step_declared(context, binding, place);
}

fn step_path(context: *const Context, place: *const Place) Stepped {
    assert(place.is_a_type);
    assert(place.steps.count > 0);

    if (context.front.language != .rust) return .{ .stuck = place.range };

    const resolver: RustResolver = .{ .context = context };
    var paths = resolver.paths_in(&.{ .end = place.range.end, .first = place.range.start });
    const path = paths.next() orelse return .{ .stuck = place.range };

    const items = switch (resolver.resolve(&path)) {
        .items => |held| held,
        .declared, .foreign, .member, .module, .value => return .{ .stuck = place.range },
    };

    for (items.slice()) |item| {
        const range: TokenRange = .{ .end = item.range.end, .start = item.range.first };

        return switch (item.kind) {
            .alias => .{ .moved = place.at(range) },
            .record => step_into(context, place, ungrouped(context, range)),
        };
    }

    return .{ .stuck = place.range };
}

fn type_after_colon(context: *const Context, item: TokenRange) ?TokenRange {
    assert(item.start <= item.end);
    assert(item.end <= context.tokens.len);

    if (item.start + 2 >= item.end) return null;
    if (context.tokens[item.start].kind != .identifier) return null;

    const colon = context.tokens[item.start + 1];
    if (!colon.is_punctuation(.colon)) return null;
    if (context.is_path_separator(colon)) return null;
    return .{ .end = item.end, .start = item.start + 2 };
}

fn ungrouped(context: *const Context, range: TokenRange) Group {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (range.start == range.end) return .{ .is_a_list = false, .range = range };

    const is_a_list = context.tokens[range.start].is_punctuation(.paren_open);
    const inner = value_places.grouped_in(context, range) orelse range;

    return .{ .is_a_list = is_a_list, .range = inner };
}

fn unlayered(context: *const Context, range: TokenRange) ?TokenRange {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const first = context.tokens[range.start];
    const text = context.text(first);

    const steps_over = scan.word_in(&float_types.pointer_marks, text) or
        scan.word_in(&float_types.pointer_words, text);

    if (steps_over) return .{ .end = range.end, .start = range.start + 1 };
    if (std.mem.eql(u8, text, "'")) return .{
        .end = range.end,
        .start = @min(range.start + 2, range.end),
    };

    if (sole_member(context, range)) |member| return member;

    if (first.is_punctuation(.paren_open)) {
        const inner = value_places.grouped_in(context, range) orelse return null;
        if (value_places.nth_in(context, inner, 1) != null) return null;
        if (item_is_typed(context, inner)) return null;
        return inner;
    }

    if (first.kind != .identifier) return null;

    const head = context.text(context.tokens[
        float_types.path_last(context, .{ .end = range.end, .start = range.start })
    ]);

    const wraps = switch (context.front.language) {
        .css, .go, .javascript, .markup, .zig => false,
        .odin => std.mem.eql(u8, head, odin_optional_type),
        .python => scan.word_in(&float_types.python_transparent_types, head),
        .rust => scan.word_in(&float_types.rust_transparent_types, head),
        .typescript => scan.word_in(&float_types.typescript_transparent_types, head),
    };

    if (!wraps) return null;
    return value_places.nth_in(context, arguments_in(context, range) orelse return null, 0);
}

fn written_group(context: *const Context, range: TokenRange) ?Group {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    if (value_places.grouped_in(context, range)) |inner| {
        const opener = context.tokens[range.start];

        if (opener.is_punctuation(.bracket_open)) {
            if (context.front.language != .typescript) return null;
            return .{ .is_a_list = true, .range = inner };
        }

        return .{ .is_a_list = opener.is_punctuation(.paren_open), .range = inner };
    }

    if (context.front.language == .python) {
        const head = context.text(context.tokens[range.start]);
        if (!std.ascii.eqlIgnoreCase(head, "tuple")) return null;
        return .{ .is_a_list = true, .range = arguments_in(context, range) orelse return null };
    }

    if (!scan.word_in(&container_words, context.text(context.tokens[range.start]))) return null;
    if (context.tokens[range.end - 1].kind != .block_end) return null;

    const open = context.pairs.partner_of(range.end - 1) orelse return null;
    if (open <= range.start) return null;
    return .{ .is_a_list = false, .range = .{ .end = range.end - 1, .start = open + 1 } };
}
