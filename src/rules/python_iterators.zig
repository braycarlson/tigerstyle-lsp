const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const python_origins = @import("python_origins.zig");
const safety = @import("safety.zig");
const scan = scylla.scan;
const Context = @import("context.zig");
const PythonView = scylla.python.View;
const View = scylla.View;

const Pending = struct {
    count: u32 = 0,
    items: [pending_max]Item = undefined,

    const Item = struct {
        held: bool,
        view: PythonView,
    };

    fn push(pending: *Pending, item: Item) void {
        assert(pending.count <= pending_max);
        assert(item.view.node < item.view.node_count());

        if (pending.count == pending_max) return;

        pending.items[pending.count] = item;
        pending.count += 1;
    }
};

const annotation_names = [_][]const u8{
    "BinaryIO",
    "Generator",
    "IO",
    "Iterator",
    "TextIO",
};
const builtin_builders = [_][]const u8{
    "enumerate",
    "filter",
    "iter",
    "map",
    "open",
    "reversed",
    "zip",
};
const function_builders = [_][]const u8{ "filter", "map" };
const method_builders = [_][]const u8{ "finditer", "iterdir", "open", "scandir" };
const module_builders = [_][]const u8{
    "csv.reader",
    "io.open",
    "itertools.accumulate",
    "itertools.chain",
    "itertools.chain.from_iterable",
    "itertools.count",
    "itertools.cycle",
    "itertools.islice",
    "itertools.repeat",
    "itertools.starmap",
    "os.scandir",
    "re.finditer",
};
const pending_max: u32 = 16;
const step_max: u32 = 64;

pub fn advances_a_held_iterator(context: *const Context, expression: PythonView) bool {
    assert(context.front.language == .python);
    assert(expression.node < expression.node_count());

    var pending: Pending = .{};

    pending.push(.{ .held = false, .view = expression });

    for (0..step_max) |_| {
        if (pending.count == 0) return false;

        pending.count -= 1;

        const item = pending.items[pending.count];
        const view = item.view.unwrap_parenthesized();

        switch (view.kind()) {
            .call => if (item.held) {
                if (builds_an_iterator(context, view)) return true;
            } else {
                sources_push(context, view, &pending);
            },
            .generator_exp => if (item.held) return true,
            .name_node => {
                if (names_an_annotated_iterator(context, view)) return true;

                values_push(context, view, &pending);
            },
            else => {},
        }
    }

    return false;
}

pub fn function_yields(context: *const Context, function: View) bool {
    assert(context.front.language == .python);
    assert(function.span().end() <= context.source.len);

    for (context.tokens_in(function.span())) |token| {
        if (token.exact_kind(scylla.python.Kind) != .yield_keyword) continue;

        const innermost = context.function_at(token.offset) orelse continue;
        if (innermost.index() == function.index()) return true;
    }

    return false;
}

fn sources_push(context: *const Context, view: PythonView, pending: *Pending) void {
    assert(view.kind() == .call);
    assert(view.span().end() <= context.source.len);

    const call = view.as_call() orelse return;
    const callee = (call.callee() orelse return).unwrap_parenthesized();
    if (callee.kind() != .name_node) return;

    const name = callee.text(context.source);
    if (!scan.word_in(&builtin_builders, name)) return;

    const takes_a_function = scan.word_in(&function_builders, name);
    var arguments = call.arguments();

    for (0..pending_max) |index| {
        const argument = arguments.next() orelse return;

        if (takes_a_function) {
            if (index == 0) continue;
        }

        pending.push(.{ .held = false, .view = argument });
    }
}

fn values_push(context: *const Context, view: PythonView, pending: *Pending) void {
    assert(view.kind() == .name_node);
    assert(view.span().end() <= context.source.len);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return,
    };

    const candidates = safety.no_recursion_python.declaration_candidates(context, semantic, view);

    for (candidates.slice()) |node| {
        const declaration = context.view(node).python;
        if (declaration.kind() != .name_node) continue;

        const value = safety.no_recursion_python.binding_assigned_value(declaration) orelse
            entered_value(declaration) orelse
            continue;

        if (value.node == view.node) continue;

        pending.push(.{ .held = true, .view = value });
    }
}

fn entered_value(declaration: PythonView) ?PythonView {
    assert(declaration.kind() == .name_node);
    assert(declaration.node < declaration.node_count());

    const item = declaration.parent() orelse return null;
    if (item.kind() != .with_item) return null;

    const entered = item.child_first() orelse return null;
    if (entered.node == declaration.node) return null;
    return entered;
}

fn builds_an_iterator(context: *const Context, view: PythonView) bool {
    assert(view.kind() == .call);
    assert(view.span().end() <= context.source.len);

    const call = view.as_call() orelse return false;
    const callee = (call.callee() orelse return false).unwrap_parenthesized();
    if (python_origins.names_origin(context, callee, &module_builders)) return true;

    if (callee.kind() == .attribute) {
        const position = safety.no_recursion_callbacks.attribute_name(callee) orelse return false;
        const name = callee.token_at(position).span().text(context.source);

        return scan.word_in(&method_builders, name);
    }

    if (callee.kind() != .name_node) return false;

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return false,
    };

    const candidates = safety.no_recursion_python.declaration_candidates(context, semantic, callee);

    if (candidates.count == 0) {
        return scan.word_in(&builtin_builders, callee.text(context.source));
    }

    for (candidates.slice()) |node| {
        const declaration = context.view(node).declaring_of();
        if (declaration.as_function() == null) return false;
        if (declaration.python.kind() != .function_def) return false;
        if (!function_yields(context, declaration)) return false;
    }

    return true;
}

fn names_an_annotated_iterator(context: *const Context, view: PythonView) bool {
    assert(view.kind() == .name_node);
    assert(view.span().end() <= context.source.len);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return false,
    };

    const candidates = safety.no_recursion_python.declaration_candidates(context, semantic, view);
    if (candidates.count != 1) return false;

    const parameter = context.view(candidates.slice()[0]).python;
    const argument = parameter.as_argument() orelse return false;
    const annotation = (argument.annotation() orelse return false).unwrap_parenthesized();

    const head = if (annotation.kind() == .subscript)
        annotation.child_first() orelse return false
    else
        annotation;

    const origins = python_origins.origins_of(context, head.unwrap_parenthesized());

    for (origins.slice()) |*origin| {
        const text = origin.path.text();
        const dot = std.mem.findScalarLast(u8, text, '.') orelse continue;
        const module = text[0..dot];
        if (!scan.word_in(&annotation_names, text[dot + 1 ..])) continue;
        if (scan.word_in(&.{ "collections.abc", "typing", "typing_extensions" }, module)) {
            return true;
        }
    }

    return false;
}
