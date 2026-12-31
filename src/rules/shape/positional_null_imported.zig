const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("../naming.zig");
const positional_null_argument = @import("positional_null_argument.zig");
const python_modules = @import("../python_modules.zig");
const python_text = @import("../python_text.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const PyLexer = python_text.PyLexer;
const PyLines = python_text.PyLines;
const PyToken = python_text.PyToken;
const Span = scylla.Span;
const View = scylla.View;

pub const Signature = struct {
    named_end: u32,
    named_first: u32,

    pub fn is_namable(signature: *const Signature, position: u32) bool {
        assert(signature.named_first <= signature.named_end);
        assert(signature.named_end <= parameters_max);

        return position >= signature.named_first and position < signature.named_end;
    }
};

const Statement = union(enum) {
    declared: ?Signature,
    other,
    rebound,
};

const attribute_depth_max: u32 = 16;
const hop_max: u32 = 6;
const parameters_max: u32 = scylla.limits.parameter_count_max;

pub fn python_import_head(callee: View) ?Span {
    assert(callee == .python);
    assert(callee.index() < callee.node_count());

    var current = callee.python;

    for (0..attribute_depth_max) |_| {
        switch (current.kind()) {
            .attribute => current = current.child_first() orelse return null,
            .name_node => return current.span(),
            else => return null,
        }
    }

    return null;
}

pub fn python_signature(context: *const Context, callee: View) ?Signature {
    assert(context.front.language == .python);
    assert(callee.span().end() <= context.source.len);

    const imports = context.imports orelse return null;
    const written = callee.text(context.source);
    const dot = std.mem.findScalarLast(u8, written, '.');
    const qualifier = if (dot) |position| written[0..position] else "";
    const symbol = if (dot) |position| written[position + 1 ..] else written;
    if (symbol.len == 0) return null;

    var file = naming.python_context_file_path(context, imports) orelse return null;

    var target = target_of(&.{
        .qualifier = qualifier,
        .source = context.source,
        .symbol = symbol,
    }) orelse return null;

    for (0..hop_max) |_| {
        var buffer: [python_modules.path_bytes_max]u8 = undefined;

        const found = python_modules.file_consulted(
            imports,
            &.{ .from_file = file.slice(), .level = target.level, .module = target.module.slice() },
            &buffer,
        ) orelse return null;

        file = naming.ImportPathText.from(found) orelse return null;

        const source = naming.python_read_file(imports, file.slice()) orelse return null;
        const wanted = target.symbol.slice();

        switch (declaration_of(&.{ .source = source, .symbol = wanted })) {
            .declared => |signature| return signature,
            .other => target = target_of(&.{
                .qualifier = "",
                .source = source,
                .symbol = wanted,
            }) orelse return null,
            .rebound => return null,
        }
    }

    return null;
}

fn target_of(
    options: *const struct { qualifier: []const u8, source: []const u8, symbol: []const u8 },
) ?naming.ImportTarget {
    assert(options.source.len <= std.math.maxInt(u32));
    assert(options.qualifier.len <= options.source.len);
    assert(options.symbol.len > 0);

    var targets: naming.ImportTargetList = .empty;

    naming.collect_python_source_imports(
        &.{ .qualifier = options.qualifier, .source = options.source, .symbol = options.symbol },
        &targets,
    );

    if (targets.count == 0) return null;

    const first = targets.items[0];

    for (targets.items[1..targets.count]) |*other| {
        if (other.level != first.level) return null;
        if (!std.mem.eql(u8, other.module.slice(), first.module.slice())) return null;
        if (!std.mem.eql(u8, other.symbol.slice(), first.symbol.slice())) return null;
    }

    assert(first.symbol.length > 0);

    return first;
}

fn declaration_of(options: *const struct { source: []const u8, symbol: []const u8 }) Statement {
    assert(options.source.len <= std.math.maxInt(u32));
    assert(options.symbol.len > 0);

    var lines: PyLines = .init(options.source);
    var held: Statement = .other;

    for (0..options.source.len + 1) |_| {
        const line = lines.next() orelse break;
        if (line.indent > 0) continue;

        const statement = statement_of(&.{ .source = options.source, .symbol = options.symbol }, .{
            .end = line.end,
            .start = line.start,
        });

        if (statement != .other) held = statement;
    }

    return held;
}

fn statement_of(
    options: *const struct { source: []const u8, symbol: []const u8 },
    range: python_text.ByteRange,
) Statement {
    assert(range.start <= range.end);
    assert(range.end <= options.source.len);
    assert(options.symbol.len > 0);

    var lexer: PyLexer = .init(options.source, range);
    var token = lexer.next();

    if (token.is_word(&.{ .source = options.source, .word = options.symbol })) {
        const next = lexer.next();
        const assigned = next.kind == .equal or next.kind == .colon;

        return if (assigned) .rebound else .other;
    }

    if (token.is_word(&.{ .source = options.source, .word = "async" })) token = lexer.next();

    const defines = token.is_word(&.{ .source = options.source, .word = "def" });
    const constructs = token.is_word(&.{ .source = options.source, .word = "class" });
    const declares = defines or constructs;
    if (!declares) return .other;

    if (!lexer.next().is_word(&.{ .source = options.source, .word = options.symbol })) {
        return .other;
    }

    if (constructs) return .rebound;
    return .{ .declared = signature_of(options.source, &lexer) };
}

fn signature_of(source: []const u8, lexer: *PyLexer) ?Signature {
    assert(lexer.offset <= lexer.end);
    assert(lexer.end <= source.len);

    if (!parameters_open(lexer)) return null;

    var signature: Signature = .{ .named_end = 0, .named_first = 0 };
    var depth: u32 = 1;
    var leading = true;

    for (0..lexer.end - lexer.offset + 1) |_| {
        const token = lexer.next();

        switch (token.kind) {
            .brace_close, .bracket_close, .paren_close => {
                depth -= 1;
                if (depth == 0) return signature;
            },
            .brace_open, .bracket_open, .paren_open => depth += 1,
            .comma => if (depth == 1) {
                leading = true;

                continue;
            },
            .eof => return null,
            .identifier => if (leading) {
                if (signature.named_end == parameters_max) return signature;

                signature.named_end += 1;
            },
            .other => {
                const separates = leading and std.mem.eql(u8, token.text(source), "/");
                if (separates) signature.named_first = signature.named_end;
            },
            .star => if (leading) return signature,
            else => {},
        }

        leading = false;
    }

    return null;
}

fn parameters_open(lexer: *PyLexer) bool {
    assert(lexer.offset <= lexer.end);
    assert(lexer.end <= lexer.source.len);

    var brackets: u32 = 0;

    for (0..lexer.end - lexer.offset + 1) |_| {
        const token: PyToken = lexer.next();

        switch (token.kind) {
            .bracket_close => brackets -|= 1,
            .bracket_open => brackets += 1,
            .eof => return false,
            .paren_open => if (brackets == 0) return true,
            else => {},
        }
    }

    return false;
}

test "TIGER-348 a python null argument to an imported function reports by its parameters" {
    const files = [_]testing.ProjectFile{
        .{ .data = "", .name = "app/__init__.py" },
        .{ .data = "from .scopes import scope_open as opened\n", .name = "app/api.py" },
        .{
            .data = "import functools\n\n\ndef scope_open(kind, parent: dict[str, int] = {}):\n" ++
                "    return kind\n\n\n" ++
                "async def later[T](kind: T, /, parent=(1, 2), *, name=None):\n" ++
                "    return kind\n\n\ndef rest(kind, *parents, **names):\n    return kind\n\n\n" ++
                "def rebound(kind, parent):\n    return kind\n\n\n" ++
                "rebound = functools.partial(rebound, 1)\n\n\n" ++
                "class Held:\n    def scope_open(self, kind, parent):\n        return kind\n",
            .name = "app/scopes.py",
        },
    };

    const head = "import json\nimport app.scopes\nfrom app import scopes\n" ++
        "from app.api import opened\n" ++
        "from app.scopes import later, rebound, rest, scope_open\n\n";

    const reporting = head ++ "scope_open(1, None)\nscopes.scope_open(1, None)\n" ++
        "app.scopes.scope_open(1, None)\nopened(1, (None))\nlater(None, None)\n" ++
        "rest(None, None)\n";

    const quiet = head ++ "scope_open(1, parent=None)\nscope_open(*held, None)\n" ++
        "rebound(1, None)\nscopes.missing(1, None)\nscopes.Held.scope_open(1, 2, None)\n" ++
        "json.dumps(1, None)\n\n\ndef run(scope_open):\n    scope_open(1, None)\n";

    try testing.expect_project_anchors(positional_null_argument, .python, &.{
        .expected = &.{ .{ 7, 15 }, .{ 8, 22 }, .{ 9, 26 }, .{ 10, 12 }, .{ 11, 13 }, .{ 12, 6 } },
        .files = &files,
        .name = "main.py",
        .source = reporting,
    });

    try testing.expect_project_anchors(positional_null_argument, .python, &.{
        .expected = &.{},
        .files = &files,
        .name = "main.py",
        .source = quiet,
    });
}

test "TIGER-348 a zig null argument to a function in an imported file reports" {
    const files = [_]testing.ProjectFile{.{
        .data = "pub fn scope_open(kind: u32, parent: ?u32) u32 {\n" ++
            "    return parent orelse kind;\n}\n" ++
            "pub extern fn foreign(kind: u32, parent: ?u32) u32;\n" ++
            "pub export fn exported(kind: u32, parent: ?u32) u32 {\n" ++
            "    return parent orelse kind;\n}\n" ++
            "pub const Held = struct {\n    callback: *const fn (?u32) void,\n" ++
            "    pub fn seek(held: *const Held, at: ?u32) void {\n        held.callback(at);\n" ++
            "    }\n};\n",
        .name = "other.zig",
    }};

    const head = "const std = @import(\"std\");\nconst other = @import(\"other.zig\");\n" ++
        "const scope_open = other.scope_open;\n\ntest {\n";

    const reporting = head ++ "    _ = other.scope_open(1, null);\n" ++
        "    _ = scope_open(1, (null));\n}\n\nfn run(held: *const other.Held) void {\n" ++
        "    held.seek(null);\n}\n";

    const quiet = head ++ "    _ = other.foreign(1, null);\n    _ = other.exported(1, null);\n" ++
        "    _ = std.mem.sliceTo(null, 0);\n" ++
        "    _ = other.missing(1, null);\n    _ = other.scope_open(1, first(null));\n}\n\n" ++
        "fn run(held: *const other.Held) void {\n    held.callback(null);\n}\n";

    try testing.expect_project_anchors(positional_null_argument, .zig, &.{
        .expected = &.{ .{ 6, 29 }, .{ 7, 24 }, .{ 11, 15 } },
        .files = &files,
        .name = "main.zig",
        .source = reporting,
    });

    try testing.expect_project_anchors(positional_null_argument, .zig, &.{
        .expected = &.{},
        .files = &files,
        .name = "main.zig",
        .source = quiet,
    });
}

test "TIGER-1856 calls that alternate between imported files report in source order" {
    const files = [_]testing.ProjectFile{
        .{
            .data = "pub fn left(at: ?u32) void {\n    _ = at;\n}\n" ++
                "pub extern fn foreign_left(at: ?u32) void;\n" ++
                "pub const again = @import(\"right.zig\");\n",
            .name = "left.zig",
        },
        .{
            .data = "pub fn right(at: ?u32) void {\n    _ = at;\n}\n" ++
                "pub const back = @import(\"facade.zig\").left.left;\n",
            .name = "right.zig",
        },
        .{
            .data = "pub const left = @import(\"left.zig\");\n" ++
                "pub const right = @import(\"right.zig\");\n" ++
                "pub const loop = @import(\"facade.zig\").loop;\n" ++
                "pub const home = @import(\"main.zig\").own;\n",
            .name = "facade.zig",
        },
    };

    const source = "const facade = @import(\"facade.zig\");\n" ++
        "const left = @import(\"left.zig\");\n\n" ++
        "pub fn own(at: ?u32) void {\n    _ = at;\n}\n\ntest {\n" ++
        "    facade.left.left(null);\n    facade.right.right(null);\n" ++
        "    own(null);\n    facade.left.foreign_left(null);\n    left.left(null);\n" ++
        "    facade.right.back(null);\n    left.again.right(null);\n" ++
        "    facade.loop(null);\n    facade.home(null);\n" ++
        "    facade.left.missing(null);\n    facade.left.left(null);\n}\n";

    try testing.expect_project_anchors(positional_null_argument, .zig, &.{
        .expected = &.{
            .{ 9, 22 },
            .{ 10, 24 },
            .{ 11, 9 },
            .{ 13, 15 },
            .{ 14, 23 },
            .{ 15, 22 },
            .{ 19, 22 },
        },
        .files = &files,
        .name = "main.zig",
        .source = source,
    });
}
