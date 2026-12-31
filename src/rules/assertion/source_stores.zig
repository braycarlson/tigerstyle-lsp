const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const effects = @import("effects.zig");
const source_declarations = @import("source_declarations.zig");
const source_literals = @import("source_literals.zig");
const source_origins = @import("source_origins.zig");
const source_values = @import("source_values.zig");
const Body = effects.Body;
const Context = @import("../context.zig");
const Fillings = StoreMemo.Fillings;
const Key = source_literals.Key;
const Keyed = source_origins.Keyed;
const Named = source_declarations.Named;
const scan = scylla.scan;
const StoreMemo = @import("../store_memo.zig");
const View = scylla.View;

pub const Filling = enum {
    absent,
    added,
    replaced,
};

pub const Found = struct {
    settles: bool,
    value: View,
};

pub const Stored = union(enum) {
    absent,
    found: Found,
    unknown,
};

const Match = enum { absent, part, whole };

const Path = struct {
    first: ?View,
    length: u32,
    top: View,
};

const Target = enum { absent, direct, unpacked };
const assignment_mark = "=";
const attribute_functions = [_][]const u8{ "delattr", "setattr", "vars" };
const key_ends = [_][]const u8{ ")", ",", ".", ";", "=", "]" };
const path_count_max: u32 = 16;
const path_marks = ".[?";
const read_marks = "(),.:;[]{}";
const reference_count_max: u32 = 256;

pub fn filling_before(body: *const Body, named: *const Named, keyed: ?Keyed) Filling {
    const context = body.context;
    const bindings = context.front.bindings();

    assert(named.binding < bindings.count());
    assert(named.offset <= context.source.len);
    if (keyed) |held| assert(held.member.index() < context.front.node_count());

    const fillings = fillings_of(context, named.binding, keyed);
    if (fillings.replaced < named.offset) return .replaced;

    const until = source_declarations.repeats_until(context, .{
        .stored = bindings.at(named.binding).name.offset,
        .used = named.offset,
    });

    return if (fillings.other_than(named.offset) < until) .added else .absent;
}

pub fn stored_before(body: *const Body, member: View) Stored {
    const context = body.context;
    const function = body.function.view.index();
    const memo = &context.function_effects.?.memo;

    assert(function < context.front.node_count());
    assert(member.index() < context.front.node_count());

    const key: StoreMemo.MemberKey = .{ .function = function, .member = member.index() };

    const store = memo.members.find(key) orelse
        memo.members.insert(key, store_before(body, member));

    return switch (store.*) {
        .absent => .absent,
        .found => |value| .{ .found = .{ .settles = false, .value = context.view(value) } },
        .settled => |value| .{ .found = .{ .settles = true, .value = context.view(value) } },
        .unknown => .unknown,
    };
}

fn filling_of(context: *const Context, name: View, keyed: ?Keyed) Filling {
    assert(name.index() < context.front.node_count());
    assert(name.span().end() <= context.source.len);
    if (keyed) |held| assert(held.member.index() < context.front.node_count());

    const path = path_from(context, name);

    const member = path.first orelse {
        return if (opens_the_attributes(context, name)) .replaced else .added;
    };

    const is_given = receives_an_argument(path.top);
    const target = target_at(path.top);
    const is_a_call_on_it = is_given and path.length == 1;
    if (is_a_call_on_it) return .added;

    const changes = is_given or target != .absent or is_handed_on(context, path.top);
    if (!changes) return .absent;
    if (source_values.special_member(context, member) == .attributes) return .replaced;

    const filling: Filling = if (target == .absent) .added else .replaced;
    const wanted = keyed orelse return filling;
    const key_stored = source_literals.key_of(context, member) orelse return filling;
    const key_wanted = source_literals.key_of(context, wanted.member) orelse return filling;
    if (!key_stored.equals(&key_wanted)) return .absent;

    const is_beyond = path.length > 1 or target == .absent;
    if (is_beyond) return if (wanted.is_deep) .added else .absent;

    const text_stored = member.text(context.source);
    const text_wanted = wanted.member.text(context.source);
    const is_known = target == .direct and std.mem.eql(u8, text_stored, text_wanted);

    return if (is_known) .absent else .replaced;
}

fn fillings_of(context: *const Context, binding: u32, keyed: ?Keyed) Fillings {
    const bindings = context.front.bindings();
    const memo = &context.function_effects.?.memo;

    assert(binding < bindings.count());
    if (keyed) |held| assert(held.member.index() < context.front.node_count());

    const key: StoreMemo.FillingsKey = .{
        .binding = binding,
        .is_deep = if (keyed) |held| held.is_deep else false,
        .member = if (keyed) |held| held.member.text(context.source) else "",
    };

    if (memo.fillings.find(key)) |known| return known.*;

    const wanted = if (keyed) |held| source_literals.key_of(context, held.member) else null;
    var fillings: Fillings = .none;
    var references = bindings.references_of(binding);

    for (0..reference_count_max) |_| {
        const reference = references.next() orelse break;
        if (reference.is_store) continue;

        const name = context.view(reference.node);

        if (wanted) |sought| {
            if (names_another_key(context, name, sought)) continue;
        }

        const offset = reference.name.offset;
        const filling = filling_of(context, name, keyed);
        if (filling != .absent) fillings.add(offset);
        if (filling == .replaced) fillings.replaced = @min(fillings.replaced, offset);
    }

    if (references.next()) |unread| fillings.until = unread.name.offset;

    return memo.fillings.insert(key, fillings).*;
}

fn is_handed_on(context: *const Context, view: View) bool {
    assert(view.index() < context.front.node_count());

    var below = view;

    for (0..path_count_max) |_| {
        const holder = below.parent() orelse return false;

        if (holder.as_call()) |call| {
            const callee = call.callee() orelse return true;

            return callee.index() != below.index();
        }

        if (source_declarations.is_an_assignment(holder)) return true;

        const passes = source_declarations.is_transparent(holder) or
            source_values.value_of(context, holder) == .address;

        if (!passes) return false;

        below = holder;
    }

    return true;
}

fn match_at(context: *const Context, offset: u32, path: []const u8) Match {
    assert(path.len > 0);
    assert(offset < context.source.len);

    const held = context.source[offset..];
    const shared = std.mem.findDiff(u8, held, path) orelse path.len;
    if (shared == 0) return .absent;

    const is_whole = shared == path.len;

    if (!is_whole) {
        if (std.mem.findScalar(u8, path_marks, path[shared]) == null) return .absent;
    }

    const end = offset + @as(u32, @intCast(shared));
    if (end >= context.source.len) return .absent;
    if (std.mem.findScalar(u8, read_marks, context.source[end]) != null) return .absent;

    const next = context.lexer_index_from(end);
    if (next == 0) return .absent;
    if (context.tokens[next - 1].end() != end) return .absent;

    const after = context.significant_after(next - 1) orelse return .absent;
    const is_stored = std.mem.eql(u8, context.text(context.tokens[after]), assignment_mark);
    if (!is_stored) return .absent;
    return if (is_whole) .whole else .part;
}

fn names_another_key(context: *const Context, name: View, wanted: Key) bool {
    assert(wanted.text.len <= context.source.len);
    assert(name.index() < context.front.node_count());

    const dot = name.token_end();
    if (dot + 2 >= context.tokens.len) return false;

    const key = context.tokens[dot + 1];
    const is_plain = key.kind == .identifier and context.tokens[dot].is_punctuation(.dot);
    if (!is_plain) return false;
    if (std.mem.eql(u8, context.text(key), wanted.text)) return false;
    if (std.mem.eql(u8, context.text(key), source_values.attributes_name)) return false;
    return scan.word_in(&key_ends, context.text(context.tokens[dot + 2]));
}

fn opens_the_attributes(context: *const Context, name: View) bool {
    assert(name.index() < context.front.node_count());
    assert(name.span().end() <= context.source.len);

    if (name != .python) return false;

    const holder = name.parent() orelse return false;
    const call = holder.as_call() orelse return false;
    var arguments = call.arguments();
    const first = arguments.next() orelse return false;
    if (first.index() != name.index()) return false;

    const callee = call.callee() orelse return false;
    if (callee.python.kind() != .name_node) return false;
    return scan.word_in(&attribute_functions, callee.text(context.source));
}

fn path_from(context: *const Context, name: View) Path {
    assert(name.index() < context.front.node_count());
    assert(name.span().end() <= context.source.len);

    var path: Path = .{ .first = null, .length = 0, .top = name };

    for (0..path_count_max) |_| {
        const holder = path.top.parent() orelse return path;

        const member = switch (source_values.value_of(context, holder)) {
            .member => |member| member,
            else => return path,
        };

        if (member.base.index() != path.top.index()) return path;
        if (path.first == null) path.first = holder;

        path.length += 1;
        path.top = holder;
    }

    return path;
}

fn receives_an_argument(callee: View) bool {
    assert(callee.index() < callee.node_count());

    const holder = callee.parent() orelse return false;
    const call = holder.as_call() orelse return false;
    const called = call.callee() orelse return false;
    if (called.index() != callee.index()) return false;

    var arguments = call.arguments();

    return arguments.next() != null;
}

fn root_of(context: *const Context, member: View) ?View {
    assert(member.index() < context.front.node_count());

    var current = member;

    for (0..path_count_max) |_| {
        current = switch (source_values.value_of(context, current)) {
            .member => |held| held.base,
            .name => return current,
            else => return null,
        };
    }

    return null;
}

fn store_before(body: *const Body, member: View) StoreMemo.MemberStore {
    const context = body.context;
    const bindings = context.front.bindings();

    assert(member.index() < context.front.node_count());
    assert(body.function.view.index() < context.front.node_count());

    const root = root_of(context, member) orelse return .absent;
    const found = context.reference_at(root.span().offset) orelse return .absent;

    const index = switch (bindings.reference_at(found).resolution) {
        .bound => |index| index,
        else => return .absent,
    };

    const binding = bindings.at(index);
    const is_shared = binding.class == .parameter and source_origins.holds_references(context);
    if (is_shared) return .absent;
    if (source_declarations.place_of(body, &binding) != .inside) return .absent;

    const path = member.text(context.source);
    const used = root.span().offset;

    const until = source_declarations.repeats_until(context, .{
        .stored = binding.name.offset,
        .used = used,
    });

    var is_split = false;
    var node: ?u32 = null;
    var references = bindings.references_of(index);
    var settles = true;

    for (0..reference_count_max) |_| {
        const reference = references.next() orelse break;
        const offset = reference.name.offset;
        if (offset >= until) break;
        if (offset == used) continue;

        const match = match_at(context, offset, path);
        if (match == .absent) continue;
        if (offset > used) return .unknown;

        settles = source_declarations.settles_at(context, .{ .stored = offset, .used = used });
        is_split = !settles and (is_split or node != null);
        node = if (match == .whole) reference.node else null;
    } else return .unknown;

    if (is_split) return .unknown;

    const stored = context.view(node orelse return .absent);
    const value = value_stored(context, stored, path) orelse return .unknown;

    return if (settles) .{ .settled = value.index() } else .{ .found = value.index() };
}

fn target_at(view: View) Target {
    assert(view.index() < view.node_count());

    var below = view;

    for (0..path_count_max) |_| {
        const holder = below.parent() orelse return .absent;

        if (source_declarations.is_an_assignment(holder)) {
            const target = holder.child_first() orelse return .absent;
            if (!target.span().contains(view.span().offset)) return .absent;
            return if (below.index() == view.index()) .direct else .unpacked;
        }

        if (!source_declarations.is_a_pattern(holder)) return .absent;

        below = holder;
    }

    return .absent;
}

fn value_stored(context: *const Context, root: View, path: []const u8) ?View {
    assert(path.len > 0);
    assert(root.index() < context.front.node_count());

    var current = root;

    for (0..path_count_max) |_| {
        const holder = current.parent() orelse return null;

        if (current.text(context.source).len == path.len) {
            if (!source_declarations.is_an_assignment(holder)) return null;
            return holder.children().last();
        }

        current = holder;
    }

    return null;
}
