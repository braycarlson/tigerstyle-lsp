const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_recursion_python = @import("no_recursion_python.zig");
const scan = scylla.scan;
const Context = @import("../context.zig");
const ImportWords = @import("../python_import_words.zig");
const PythonView = scylla.python.View;
const Span = scylla.Span;

pub const Origin = struct {
    module: []const u8,
    name: []const u8,
};

const Origins = struct {
    count: u32 = 0,
    is_unbound: bool = false,
    items: [origin_count_max]Origin = undefined,

    fn holds(origins: *const Origins, wanted: *const Origin) bool {
        assert(origins.count <= origin_count_max);
        assert(wanted.module.len > 0);

        for (origins.items[0..origins.count]) |held| {
            if (!std.mem.eql(u8, held.module, wanted.module)) continue;
            if (std.mem.eql(u8, held.name, wanted.name)) return true;
        }

        return false;
    }
};

const module_segment_max: u32 = 8;
const origin_count_max: u32 = 8;
const parameter_count_max = scylla.limits.parameter_count_max;
const type_peel_max: u32 = 8;

const builtin_modules = [_][]const u8{
    "__builtin__",
    "__builtins__",
    "builtins",
    "six.moves",
    "six.moves.builtins",
};

const argument_first_builtins = [_][]const u8{ "filter", "map" };

const argument_first_stdlib = [_][]const u8{
    "dropwhile",
    "filterfalse",
    "ifilter",
    "ifilterfalse",
    "imap",
    "starmap",
    "takewhile",
};

const key_argument_builtins = [_][]const u8{ "max", "min", "sorted" };

const key_argument_bisect = [_][]const u8{
    "bisect",
    "bisect_left",
    "bisect_right",
    "insort",
    "insort_left",
    "insort_right",
};

pub fn callback_of(
    context: *const Context,
    call: scylla.python.Call,
    raw_callee: PythonView,
) ?PythonView {
    assert(context.front.language == .python);
    assert(call.view.span().end() <= context.source.len);
    assert(raw_callee.index() < raw_callee.tree.count());

    const callee = unwrap_expression(raw_callee);

    if (callee.kind() == .attribute) return callback_of_attribute(context, call, callee);
    if (callee.kind() != .name_node) return null;

    const origins = origins_of(context, callee);

    if (origins.is_unbound) return callback_unbound(context, call, callee.text(context.source));

    for (origins.items[0..origins.count]) |*origin| {
        if (callback_argument(context, call, origin)) |callback| return callback;
    }

    return null;
}

fn callback_of_attribute(
    context: *const Context,
    call: scylla.python.Call,
    callee: PythonView,
) ?PythonView {
    assert(callee.kind() == .attribute);
    assert(call.view.span().end() <= context.source.len);
    assert(context.front.language == .python);

    const position = attribute_name(callee) orelse return null;
    const name = callee.token_at(position).text(context.source);
    if (std.mem.eql(u8, name, "sort")) return keyword_value(context, call, "key");

    const receiver = unwrap_expression(callee.child_first() orelse return null);
    if (receiver.kind() != .name_node) return null;

    const origins = origins_of(context, receiver);

    if (origins.is_unbound) {
        const module = receiver.text(context.source);

        return callback_argument(context, call, &.{ .module = module, .name = name });
    }

    for (origins.items[0..origins.count]) |held| {
        if (held.name.len > 0) continue;

        const origin: Origin = .{ .module = held.module, .name = name };
        if (callback_argument(context, call, &origin)) |callback| return callback;
    }

    return null;
}

fn callback_unbound(
    context: *const Context,
    call: scylla.python.Call,
    name: []const u8,
) ?PythonView {
    assert(name.len > 0);
    assert(call.view.span().end() <= context.source.len);

    for ([_][]const u8{ "builtins", "functools", "itertools", "heapq", "bisect" }) |module| {
        const origin: Origin = .{ .module = module, .name = name };
        if (callback_argument(context, call, &origin)) |callback| return callback;
    }

    return null;
}

fn callback_argument(
    context: *const Context,
    call: scylla.python.Call,
    origin: *const Origin,
) ?PythonView {
    assert(origin.module.len > 0);
    assert(call.view.span().end() <= context.source.len);

    const name = origin.name;
    if (name.len == 0) return null;

    if (scan.word_in(&builtin_modules, origin.module)) {
        if (scan.word_in(&argument_first_builtins, name)) return positional_argument(call, 0);

        if (scan.word_in(&key_argument_builtins, name)) {
            return keyword_value(context, call, "key");
        }
    }

    if (std.mem.eql(u8, name, "reduce")) {
        if (std.mem.eql(u8, origin.module, "functools")) return positional_argument(call, 0);
        if (std.mem.eql(u8, origin.module, "six.moves")) return positional_argument(call, 0);
        return null;
    }

    if (std.mem.eql(u8, origin.module, "itertools")) {
        return callback_itertools(context, call, name);
    }

    if (std.mem.eql(u8, origin.module, "heapq")) {
        const takes_key = std.mem.eql(u8, name, "nlargest") or std.mem.eql(u8, name, "nsmallest");
        if (!takes_key) return null;
        return keyword_value(context, call, "key") orelse positional_argument(call, 2);
    }

    if (!std.mem.eql(u8, origin.module, "bisect")) return null;
    if (!scan.word_in(&key_argument_bisect, name)) return null;
    return keyword_value(context, call, "key");
}

fn callback_itertools(
    context: *const Context,
    call: scylla.python.Call,
    name: []const u8,
) ?PythonView {
    assert(context.front.language == .python);
    assert(call.view.span().end() <= context.source.len);
    assert(name.len > 0);

    if (scan.word_in(&argument_first_stdlib, name)) return positional_argument(call, 0);

    if (std.mem.eql(u8, name, "accumulate")) {
        return keyword_value(context, call, "func") orelse positional_argument(call, 1);
    }

    if (!std.mem.eql(u8, name, "groupby")) return null;
    return keyword_value(context, call, "key") orelse positional_argument(call, 1);
}

pub fn names_dataclass(context: *const Context, callee: PythonView) bool {
    assert(context.front.language == .python);
    assert(callee.index() < callee.tree.count());

    return names_symbol(context, callee, &.{ .module = "dataclasses", .name = "dataclass" });
}

pub fn names_getattr(context: *const Context, callee: PythonView) bool {
    assert(context.front.language == .python);
    assert(callee.index() < callee.tree.count());

    return names_symbol(context, callee, &.{ .module = "builtins", .name = "getattr" });
}

pub fn names_partial(context: *const Context, callee: PythonView) bool {
    assert(context.front.language == .python);
    assert(callee.index() < callee.tree.count());

    return names_symbol(context, callee, &.{ .module = "functools", .name = "partial" });
}

fn names_symbol(context: *const Context, callee: PythonView, wanted: *const Origin) bool {
    assert(callee.index() < callee.tree.count());
    assert(wanted.module.len > 0);
    assert(wanted.name.len > 0);

    const is_builtin = std.mem.eql(u8, wanted.module, "builtins");

    if (callee.kind() == .name_node) {
        const origins = origins_of(context, callee);
        if (!origins.is_unbound) return origins.holds(wanted);
        if (!std.mem.eql(u8, callee.text(context.source), wanted.name)) return false;
        return is_builtin or has_star_import(context, wanted.module);
    }

    if (callee.kind() != .attribute) return false;

    const position = attribute_name(callee) orelse return false;
    if (!std.mem.eql(u8, callee.token_at(position).text(context.source), wanted.name)) return false;

    const receiver = unwrap_parentheses(callee.child_first() orelse return false);
    if (receiver.kind() != .name_node) return false;

    const origins = origins_of(context, receiver);
    if (!origins.is_unbound) return origins.holds(&.{ .module = wanted.module, .name = "" });

    const text = receiver.text(context.source);
    if (std.mem.eql(u8, text, wanted.module)) return true;
    return is_builtin and std.mem.eql(u8, text, "__builtins__");
}

fn origins_of(context: *const Context, name_node: PythonView) Origins {
    assert(name_node.kind() == .name_node);
    assert(context.front.language == .python);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return .{},
    };

    if (semantic.reference_bound_named(name_node.span()) == null) return .{ .is_unbound = true };

    const candidates = no_recursion_python.declaration_candidates(context, semantic, name_node);
    var origins: Origins = .{};

    for (candidates.slice()) |node| {
        if (origins.count == origin_count_max) break;

        const declaration = context.view(node).python;
        if (declaration.kind() != .alias) continue;

        origins.items[origins.count] = origin_of(context, declaration) orelse continue;
        origins.count += 1;
    }

    return origins;
}

pub fn origin_of(context: *const Context, declaration: PythonView) ?Origin {
    assert(declaration.kind() == .alias);
    assert(context.front.language == .python);

    const alias = declaration.as_alias() orelse return null;
    const parent = declaration.parent() orelse return null;
    const import = parent.as_import() orelse return null;
    var name_storage: [module_segment_max]Span = undefined;
    var names: scylla.ArrayType(Span) = .init_storage(&name_storage);

    alias.name_segments(&names) catch |err| switch (err) {
        error.Truncated => return null,
    };

    if (names.const_slice().len == 0) return null;

    if (import.view.kind() == .import) {
        const is_renamed = alias.asname_token() != null;
        const count: u32 = if (is_renamed) @intCast(names.const_slice().len) else 1;
        return .{ .module = dotted_text(context, names.const_slice()[0..count]), .name = "" };
    }

    if (import.level() > 0) return null;

    var module_storage: [module_segment_max]Span = undefined;
    var modules: scylla.ArrayType(Span) = .init_storage(&module_storage);

    import.module_segments(&modules) catch |err| switch (err) {
        error.Truncated => return null,
    };

    if (modules.const_slice().len == 0) return null;

    return .{
        .module = dotted_text(context, modules.const_slice()),
        .name = names.const_slice()[0].text(context.source),
    };
}

fn dotted_text(context: *const Context, segments: []const Span) []const u8 {
    assert(segments.len > 0);
    assert(segments.len <= module_segment_max);

    const start = segments[0].offset;
    const end = segments[segments.len - 1].end();

    assert(start < end);

    return context.source[start..end];
}

pub fn has_star_import(context: *const Context, module: []const u8) bool {
    assert(context.front.language == .python);
    assert(module.len > 0);

    var imports: ImportWords = .of(context, module);

    for (0..imports.words.remaining()) |_| {
        const import_node = imports.next_statement() orelse return false;
        if (import_node.view.kind() != .import_from) continue;
        if (import_node.level() != 0) continue;

        var storage: [4]Span = undefined;
        var spans: scylla.ArrayType(Span) = .init_storage(&storage);

        import_node.module_segments(&spans) catch |err| switch (err) {
            error.Truncated => continue,
        };

        const slice = spans.const_slice();
        if (slice.len != 1) continue;
        if (!std.mem.eql(u8, context.span_text(slice[0]), module)) continue;

        var aliases = import_node.aliases();

        for (0..aliases.remaining) |_| {
            const alias = aliases.next() orelse break;
            if (alias.is_wildcard()) return true;
        }
    }

    return false;
}

pub fn keyword_value(
    context: *const Context,
    call: scylla.python.Call,
    wanted: []const u8,
) ?PythonView {
    assert(wanted.len > 0);
    assert(call.view.span().end() <= context.source.len);

    var keywords = call.keywords();

    for (0..keywords.remaining) |_| {
        const keyword = keywords.next() orelse break;
        const position = keyword.name_token() orelse continue;
        if (std.mem.eql(u8, keyword.view.token_at(position).text(context.source), wanted)) {
            return keyword.value();
        }
    }

    return null;
}

pub fn positional_argument(call: scylla.python.Call, ordinal: u32) ?PythonView {
    assert(ordinal <= parameter_count_max);
    assert(call.view.kind() == .call);

    var arguments = call.arguments();

    for (0..ordinal) |_| {
        if (arguments.next() == null) return null;
    }

    return arguments.next();
}

pub fn attribute_name(attribute: PythonView) ?u32 {
    assert(attribute.kind() == .attribute);
    assert(attribute.index() < attribute.tree.count());

    var positions = attribute.positions_of(.identifier);
    var last: ?u32 = null;

    for (0..positions.remaining) |_| {
        last = positions.next() orelse break;
    }

    return last;
}

pub fn unwrap_expression(expression: PythonView) PythonView {
    assert(expression.index() < expression.tree.count());

    var current = expression;

    for (0..type_peel_max) |_| {
        if (current.kind() == .parenthesized) {
            current = current.child_first() orelse break;
        } else if (current.kind() == .named_expr) {
            current = current.child_at(1) orelse break;
        } else {
            break;
        }
    }

    assert(current.index() < current.tree.count());

    return current;
}

pub fn unwrap_parentheses(expression: PythonView) PythonView {
    assert(expression.index() < expression.tree.count());

    var current = expression;

    for (0..type_peel_max) |_| {
        if (current.kind() != .parenthesized) break;

        current = current.child_first() orelse break;
    }

    assert(current.index() < current.tree.count());

    return current;
}
