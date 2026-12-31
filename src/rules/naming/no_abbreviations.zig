const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const naming = @import("../naming.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Declaration = Declarations.Declaration;
const Declarations = @import("../declarations.zig");
const Lowered = naming.Lowered;
const Overrides = @import("../overrides.zig");
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Subscripts = @import("../subscripts.zig");
const Token = scylla.Token;
const View = scylla.View;
const word_in = scan.word_in;
const words_module = @import("../../linter.zig").words;

const Abbreviation = struct {
    long: []const u8,
    short: []const u8,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Do not abbreviate variable names, unless the variable is a primitive " ++
                "integer type used as an argument to a sort function or matrix calculation. Use " ++
                "long form arguments in scripts: `--force`, not `-f`. Single letter flags are " ++
                "for interactive usage.\"",
        },
    },
    .code = "TS037",
    .default_on = false,
    .description = "A name spells its words out, because an abbreviation saves a few characters " ++
        "and costs every later reader.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "no-abbreviations",
    .severity = .information,
    .summary = "Do not abbreviate names",
    .url = "",
};

const abbreviations = [_]Abbreviation{
    .{ .short = "abs", .long = "absolute" },
    .{ .short = "acc", .long = "accumulator" },
    .{ .short = "addr", .long = "address" },
    .{ .short = "alloc", .long = "allocate" },
    .{ .short = "alt", .long = "alternative" },
    .{ .short = "arg", .long = "argument" },
    .{ .short = "args", .long = "arguments" },
    .{ .short = "attr", .long = "attribute" },
    .{ .short = "attrs", .long = "attributes" },
    .{ .short = "auth", .long = "authentication" },
    .{ .short = "avg", .long = "average" },
    .{ .short = "btn", .long = "button" },
    .{ .short = "buf", .long = "buffer" },
    .{ .short = "bufs", .long = "buffers" },
    .{ .short = "calc", .long = "calculate" },
    .{ .short = "cb", .long = "callback" },
    .{ .short = "cfg", .long = "configuration" },
    .{ .short = "chan", .long = "channel" },
    .{ .short = "cmd", .long = "command" },
    .{ .short = "cmds", .long = "commands" },
    .{ .short = "cmp", .long = "compare" },
    .{ .short = "cnt", .long = "count" },
    .{ .short = "col", .long = "column" },
    .{ .short = "cols", .long = "columns" },
    .{ .short = "conf", .long = "configuration" },
    .{ .short = "conn", .long = "connection" },
    .{ .short = "ctx", .long = "context" },
    .{ .short = "cur", .long = "cursor" },
    .{ .short = "curr", .long = "current" },
    .{ .short = "dbg", .long = "debug" },
    .{ .short = "dec", .long = "decrement" },
    .{ .short = "decl", .long = "declaration" },
    .{ .short = "decls", .long = "declarations" },
    .{ .short = "desc", .long = "description" },
    .{ .short = "dest", .long = "destination" },
    .{ .short = "dict", .long = "dictionary" },
    .{ .short = "dir", .long = "directory" },
    .{ .short = "dirs", .long = "directories" },
    .{ .short = "dst", .long = "destination" },
    .{ .short = "dup", .long = "duplicate" },
    .{ .short = "elem", .long = "element" },
    .{ .short = "elems", .long = "elements" },
    .{ .short = "env", .long = "environment" },
    .{ .short = "err", .long = "error" },
    .{ .short = "errs", .long = "errors" },
    .{ .short = "evt", .long = "event" },
    .{ .short = "exec", .long = "execute" },
    .{ .short = "expr", .long = "expression" },
    .{ .short = "ext", .long = "extension" },
    .{ .short = "fmt", .long = "format" },
    .{ .short = "fns", .long = "functions" },
    .{ .short = "func", .long = "function" },
    .{ .short = "funcs", .long = "functions" },
    .{ .short = "gen", .long = "generate" },
    .{ .short = "grp", .long = "group" },
    .{ .short = "hdl", .long = "handle" },
    .{ .short = "hdr", .long = "header" },
    .{ .short = "idx", .long = "index" },
    .{ .short = "iface", .long = "interface" },
    .{ .short = "img", .long = "image" },
    .{ .short = "impl", .long = "implementation" },
    .{ .short = "inc", .long = "increment" },
    .{ .short = "info", .long = "information" },
    .{ .short = "inst", .long = "instance" },
    .{ .short = "iter", .long = "iterator" },
    .{ .short = "kwargs", .long = "keyword arguments" },
    .{ .short = "lang", .long = "language" },
    .{ .short = "lbl", .long = "label" },
    .{ .short = "len", .long = "length" },
    .{ .short = "loc", .long = "location" },
    .{ .short = "lst", .long = "list" },
    .{ .short = "lvl", .long = "level" },
    .{ .short = "mem", .long = "memory" },
    .{ .short = "mgr", .long = "manager" },
    .{ .short = "misc", .long = "miscellaneous" },
    .{ .short = "mod", .long = "module" },
    .{ .short = "msg", .long = "message" },
    .{ .short = "msgs", .long = "messages" },
    .{ .short = "neg", .long = "negative" },
    .{ .short = "num", .long = "number" },
    .{ .short = "obj", .long = "object" },
    .{ .short = "objs", .long = "objects" },
    .{ .short = "ops", .long = "operations" },
    .{ .short = "opt", .long = "option" },
    .{ .short = "opts", .long = "options" },
    .{ .short = "orig", .long = "original" },
    .{ .short = "param", .long = "parameter" },
    .{ .short = "params", .long = "parameters" },
    .{ .short = "pct", .long = "percent" },
    .{ .short = "perm", .long = "permission" },
    .{ .short = "pkg", .long = "package" },
    .{ .short = "pos", .long = "position" },
    .{ .short = "prev", .long = "previous" },
    .{ .short = "priv", .long = "private" },
    .{ .short = "proc", .long = "process" },
    .{ .short = "prog", .long = "program" },
    .{ .short = "prop", .long = "property" },
    .{ .short = "props", .long = "properties" },
    .{ .short = "ptr", .long = "pointer" },
    .{ .short = "qty", .long = "quantity" },
    .{ .short = "recv", .long = "receive" },
    .{ .short = "ref", .long = "reference" },
    .{ .short = "refs", .long = "references" },
    .{ .short = "reg", .long = "register" },
    .{ .short = "rel", .long = "relative" },
    .{ .short = "rem", .long = "remainder" },
    .{ .short = "repo", .long = "repository" },
    .{ .short = "req", .long = "request" },
    .{ .short = "reqs", .long = "requests" },
    .{ .short = "res", .long = "result" },
    .{ .short = "resp", .long = "response" },
    .{ .short = "ret", .long = "returned" },
    .{ .short = "rng", .long = "random number generator" },
    .{ .short = "sched", .long = "schedule" },
    .{ .short = "sec", .long = "second" },
    .{ .short = "secs", .long = "seconds" },
    .{ .short = "seg", .long = "segment" },
    .{ .short = "sep", .long = "separator" },
    .{ .short = "seq", .long = "sequence" },
    .{ .short = "sig", .long = "signature" },
    .{ .short = "sock", .long = "socket" },
    .{ .short = "spec", .long = "specification" },
    .{ .short = "specs", .long = "specifications" },
    .{ .short = "src", .long = "source" },
    .{ .short = "srv", .long = "server" },
    .{ .short = "stats", .long = "statistics" },
    .{ .short = "stmt", .long = "statement" },
    .{ .short = "stmts", .long = "statements" },
    .{ .short = "str", .long = "string" },
    .{ .short = "svc", .long = "service" },
    .{ .short = "sym", .long = "symbol" },
    .{ .short = "sync", .long = "synchronize" },
    .{ .short = "sz", .long = "size" },
    .{ .short = "tbl", .long = "table" },
    .{ .short = "temp", .long = "temporary" },
    .{ .short = "tgt", .long = "target" },
    .{ .short = "tmp", .long = "temporary" },
    .{ .short = "tok", .long = "token" },
    .{ .short = "tpl", .long = "template" },
    .{ .short = "txt", .long = "text" },
    .{ .short = "typ", .long = "type" },
    .{ .short = "usr", .long = "user" },
    .{ .short = "util", .long = "utility" },
    .{ .short = "utils", .long = "utilities" },
    .{ .short = "val", .long = "value" },
    .{ .short = "vals", .long = "values" },
    .{ .short = "var", .long = "variable" },
    .{ .short = "vars", .long = "variables" },
    .{ .short = "vec", .long = "vector" },
    .{ .short = "ver", .long = "version" },
    .{ .short = "wnd", .long = "window" },
};

const arguments_scanned_max: u32 = 64;
const chroma_blue = "cb";
const chroma_red = "cr";

const comparator_words = [_][]const u8{
    "cmp",
    "comparator",
    "compare",
    "dot",
    "less",
    "matmul",
    "matrix",
    "mul",
    "multiply",
    "sort",
    "sorted",
    "sorter",
};

const coordinate_names = [_][]const u8{ "x", "y", "z" };
const double_underscore = "__";
const fourth_coordinate = "w";

const integer_type_names = [_][]const u8{
    "bigint",
    "byte",
    "c_char",
    "c_int",
    "c_long",
    "c_longlong",
    "c_short",
    "c_uint",
    "c_ulong",
    "c_ulonglong",
    "c_ushort",
    "comptime_int",
    "i128",
    "i16",
    "i32",
    "i64",
    "i8",
    "int",
    "int128",
    "int16",
    "int32",
    "int64",
    "int8",
    "isize",
    "number",
    "rune",
    "u128",
    "u16",
    "u32",
    "u64",
    "u8",
    "uint",
    "uint128",
    "uint16",
    "uint32",
    "uint64",
    "uint8",
    "uintptr",
    "usize",
};

const keyword_word = "keyword";
const loop_word = "for";
const membership_word = "in";
const option_directions = [_][]const u8{ "in", "out" };
const option_verbs = [_][]const u8{ "opt", "opts" };
const payload_bar = "|";
const payload_token_count_max: u32 = 16;
const primary_key_word = "pk";
const python_standard_words = [_][]const u8{ "args", "dict", "kwargs", "str" };
const short_name_scalars_max: u32 = 2;
const target_brackets = [_][]const u8{ "(", ")", "[", "]" };

const short_forms = [_][]const u8{
    "cc",
    "ci",
    "cm",
    "eb",
    "gb",
    "gw",
    "hz",
    "kb",
    "kg",
    "kj",
    "km",
    "kv",
    "kw",
    "mb",
    "mg",
    "ml",
    "mm",
    "ms",
    "mv",
    "mw",
    "nm",
    "ns",
    "pb",
    "ps",
    "px",
    "tb",
    "tw",
    "vm",
};

const short_words = [_][]const u8{
    "am",
    "an",
    "as",
    "at",
    "be",
    "by",
    "do",
    "go",
    "he",
    "hi",
    "if",
    "in",
    "is",
    "it",
    "me",
    "my",
    "no",
    "of",
    "ok",
    "on",
    "or",
    "ox",
    "so",
    "to",
    "up",
    "us",
    "we",
};

comptime {
    for (abbreviations) |abbreviation| {
        assert(abbreviation.short.len <= naming.word_bytes_max);
        assert(abbreviation.short.len < abbreviation.long.len);
    }

    for (python_standard_words) |word| {
        assert(word.len <= naming.word_bytes_max);
    }
}

pub fn run(context: *const Context, sink: *Sink) void {
    var header_mirror: ?bool = null;
    var names = naming.names_of(context);

    for (0..names.count_max()) |_| {
        const declaration = names.next() orelse break;

        assert(declaration.token < context.tokens.len);

        if (declaration.kind == .type) continue;
        if (naming.stub_dictates(context, &declaration)) continue;
        if (naming.framework_dictates(context, &declaration)) continue;
        if (Overrides.dictates(context, &declaration)) continue;

        if (declaration.kind == .function) {
            if (support.implements_a_trait(context, declaration.token)) continue;
        }

        name_check(context, sink, &declaration, &header_mirror);
    }
}

fn name_check(
    context: *const Context,
    sink: *Sink,
    declaration: *const Declaration,
    header_mirror: *?bool,
) void {
    assert(declaration.kind != .type);
    assert(declaration.token < context.tokens.len);

    const token = context.tokens[declaration.token];
    const name = naming.name_of(context, token);
    const trimmed = naming.trimmed_underscores(name);
    if (trimmed.len == 0) return;
    if (support.names_the_data_model(context, name)) return;
    if (is_zig_data_model_name(context, name)) return;

    const abbreviated = abbreviation_in(context, declaration, trimmed);

    if (abbreviated == null) {
        if (scalar_count(trimmed) > short_name_scalars_max) return;
    }

    if (naming.zig_header_exempt(context, declaration, name, header_mirror)) return;
    if (naming.aliases_a_foreign_name(context, declaration, name)) return;
    if (naming.names_a_type_declaration(context, declaration, trimmed)) return;
    if (naming.parses_enum_names(context, declaration)) return;

    if (abbreviated) |abbreviation| {
        sink.report_formatted(token.span(), "the name abbreviates {s}; write {s} out", .{
            scan.utf8_or(&.{ .bytes = abbreviation.short, .fallback = "the word" }),
            abbreviation.long,
        });

        return;
    }

    assert(scalar_count(trimmed) <= short_name_scalars_max);

    if (short_name_exempt(context, declaration, trimmed)) return;

    sink.report_formatted(
        token.span(),
        "the name {s} is too short to spell a word; write the word out",
        .{scan.utf8_or(&.{ .bytes = trimmed, .fallback = "the word" })},
    );
}

fn is_zig_data_model_name(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= context.source.len);

    if (context.front.language != .zig) return false;
    if (name.len <= double_underscore.len * 2) return false;
    if (!std.mem.startsWith(u8, name, double_underscore)) return false;
    return std.mem.endsWith(u8, name, double_underscore);
}

fn abbreviation_in(
    context: *const Context,
    declaration: *const Declaration,
    trimmed: []const u8,
) ?*const Abbreviation {
    assert(declaration.token < context.tokens.len);
    assert(trimmed.len > 0);

    var words = words_module.word_parts(trimmed);
    var pending: ?*const Abbreviation = null;

    for (0..trimmed.len) |_| {
        const word = words.next() orelse break;
        const lowered: Lowered = .of(word);

        assert(word.len > 0);

        if (pending) |held| {
            if (!names_a_term(held, lowered.text())) return held;
        }

        pending = abbreviation_of(context, &.{
            .declaration = declaration,
            .whole = word.len == trimmed.len,
            .word = lowered.text(),
        });
    }

    return pending;
}

fn names_a_term(held: *const Abbreviation, following: []const u8) bool {
    assert(held.short.len > 0);
    assert(following.len > 0);

    if (std.mem.eql(u8, following, keyword_word)) return true;

    if (word_in(&option_verbs, held.short)) {
        if (word_in(&option_directions, following)) return true;
    }

    if (!std.mem.eql(u8, held.short, chroma_blue)) return false;
    return std.mem.eql(u8, following, chroma_red);
}

fn abbreviation_of(
    context: *const Context,
    options: *const struct { declaration: *const Declaration, whole: bool, word: []const u8 },
) ?*const Abbreviation {
    assert(options.declaration.token < context.tokens.len);
    assert(options.word.len > 0);
    assert(options.word.len <= naming.word_bytes_max);

    if (context.front.language == .python) {
        if (word_in(&python_standard_words, options.word)) return null;
    }

    for (&abbreviations) |*abbreviation| {
        if (!std.mem.eql(u8, abbreviation.short, options.word)) continue;

        if (options.whole) {
            const reserved = context.conventions.reserved_words;
            if (scan.word_listed(reserved, abbreviation.long)) return null;

            if (naming.is_script(context)) {
                if (naming.is_reserved_expansion(
                    context,
                    options.declaration,
                    abbreviation.long,
                )) return null;
            }
        }

        assert(abbreviation.long.len > 0);

        return abbreviation;
    }

    return null;
}

fn short_name_exempt(
    context: *const Context,
    declaration: *const Declaration,
    trimmed: []const u8,
) bool {
    assert(trimmed.len > 0);
    assert(scalar_count(trimmed) <= short_name_scalars_max);

    if (!holds_a_letter(trimmed)) return true;

    const lowered: Lowered = .of(trimmed);
    const word = lowered.text();
    if (word_in(&short_words, word)) return true;
    if (word_in(&short_forms, word)) return true;
    if (word_in(&coordinate_names, word)) return true;

    if (std.mem.eql(u8, word, fourth_coordinate)) {
        if (joins_three_coordinates(context, declaration)) return true;
    }

    if (std.mem.eql(u8, word, primary_key_word)) {
        if (naming.imports_django(context)) return true;
    }

    if (naming.acronym_length(word)) |length| {
        if (length == trimmed.len) return true;
    }

    if (loop_header_binds(context, declaration)) return true;
    if (rebinds_a_loop_variable(context, declaration, trimmed)) return true;

    if (declaration.parameter) {
        if (!is_catch_binding(context, declaration)) {
            if (compares(context, declaration.node)) {
                if (comparator_parameter_is_integer(context, declaration)) return true;
            }
        }
    }

    if (naming.declares_an_unbound_parameter(declaration)) return false;
    return indexes(context, declaration, trimmed);
}

fn joins_three_coordinates(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);
    assert(coordinate_names.len == 3);

    const container = container_of(declaration.node);
    var spelled: [coordinate_names.len]bool = @splat(false);

    for (context.tokens_in(container.span())) |token| {
        if (token.length != 1) continue;

        coordinate_mark(&spelled, context.text(token));
    }

    if (!all_marked(&spelled)) return false;

    var declared: [coordinate_names.len]bool = @splat(false);
    var names = naming.names_of(context);

    for (0..names.count_max()) |_| {
        const sibling = names.next() orelse break;
        if (container_of(sibling.node).index() != container.index()) continue;

        const text = naming.name_of(context, context.tokens[sibling.token]);

        coordinate_mark(&declared, naming.trimmed_underscores(text));
    }

    return all_marked(&declared);
}

fn coordinate_mark(marks: *[coordinate_names.len]bool, text: []const u8) void {
    assert(text.len <= std.math.maxInt(u32));
    assert(marks.len == coordinate_names.len);

    for (coordinate_names, marks) |name, *mark| {
        if (std.ascii.eqlIgnoreCase(name, text)) mark.* = true;
    }
}

fn all_marked(marks: *const [coordinate_names.len]bool) bool {
    assert(marks.len > 0);
    assert(marks.len == coordinate_names.len);

    for (marks) |mark| {
        if (!mark) return false;
    }

    return true;
}

fn container_of(node: View) View {
    assert(node.index() < node.node_count());

    if (holds_names(node)) return node;

    var ancestors = node.ancestors();
    var outermost = node;

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return outermost;
        if (holds_names(parent)) return parent;

        outermost = parent;
    }

    return outermost;
}

fn holds_names(node: View) bool {
    assert(node.index() < node.node_count());

    return switch (node.category()) {
        .function, .lambda, .@"struct" => true,
        else => false,
    };
}

fn is_catch_binding(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);
    assert(declaration.node.index() < context.front.node_count());

    if (declaration.node.category() == .except) return true;
    if (naming.is_script(context)) return naming.is_catch_binding(context, declaration);
    return false;
}

fn comparator_parameter_is_integer(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.parameter);
    assert(declaration.token < context.tokens.len);

    const offset = context.tokens[declaration.token].offset;
    const spelled = naming.parameter_type_of(context, declaration.node, offset) orelse return true;
    const text = scan.trim_ascii(spelled);
    if (text.len == 0) return true;
    if (word_in(&integer_type_names, text)) return true;

    if (context.front.language == .zig) return is_zig_integer_type(text);
    return false;
}

fn is_zig_integer_type(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 2) return false;

    switch (text[0]) {
        'i', 'u' => {},
        else => return false,
    }

    for (text[1..]) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }

    return true;
}

fn scalar_count(text: []const u8) u32 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    var offset: u32 = 0;
    var count: u32 = 0;

    for (0..text.len) |_| {
        if (offset >= text.len) break;

        const decoded = scylla.unicode.decode(text, offset) orelse {
            offset += 1;
            count += 1;

            continue;
        };

        offset += decoded.width;
        count += 1;
    }

    assert(count > 0);
    assert(count <= text.len);

    return count;
}

fn holds_a_letter(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    var offset: u32 = 0;

    for (0..name.len) |_| {
        if (offset >= name.len) return false;

        const decoded = scylla.unicode.decode(name, offset) orelse {
            offset += 1;

            continue;
        };

        if (scylla.unicode.is_alphabetic(decoded.value)) return true;

        offset += decoded.width;
    }

    return false;
}

fn loop_header_binds(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);
    assert(declaration.node.index() < context.front.node_count());

    if (declaration.parameter) return false;
    if (naming.is_script(context)) return naming.enclosing_loop(declaration.node) != null;
    if (follows_a_loop_word(context, declaration.token)) return true;

    const node = declaration.node;
    if (node.category() != .loop) return naming.enclosing_loop(node) != null;
    return !binds_in_an_else(context, declaration.token);
}

fn follows_a_loop_word(context: *const Context, name: u32) bool {
    assert(name < context.tokens.len);

    var cursor = name;

    for (0..payload_token_count_max) |_| {
        const before = context.significant_before(cursor) orelse return false;
        const token = context.tokens[before];

        assert(before < cursor);

        if (token.kind == .keyword) return std.mem.eql(u8, context.text(token), loop_word);
        if (!target_token(context, token)) return false;

        cursor = before;
    }

    return false;
}

fn target_token(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (payload_token(token)) return true;
    return scan.word_in(&target_brackets, context.text(token));
}

fn rebinds_a_loop_variable(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(declaration.token < context.tokens.len);

    if (declaration.parameter) return false;
    if (!context.conventions.bindings_outlive_blocks) return false;

    var ancestors = declaration.node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return false;

        switch (parent.category()) {
            .function, .lambda, .@"struct" => return false,
            .loop => if (loop_header_names(context, parent, name)) return true,
            else => {},
        }
    }

    return false;
}

fn loop_header_names(context: *const Context, loop: View, name: []const u8) bool {
    assert(loop.category() == .loop);
    assert(name.len > 0);

    var children = loop.children();
    var end = loop.span().end();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.category() != .block) continue;

        end = child.span().offset;

        break;
    }

    const start = loop.span().offset;

    assert(start <= end);

    const header: Span = .{ .length = end - start, .offset = start };
    var named = false;

    for (context.tokens_in(header)) |token| {
        const text = context.text(token);
        if (std.mem.eql(u8, text, membership_word)) return named;
        if (token.kind != .identifier) continue;

        if (std.mem.eql(u8, text, name)) named = true;
    }

    return false;
}

fn binds_in_an_else(context: *const Context, name: u32) bool {
    assert(name < context.tokens.len);

    var cursor = name;

    for (0..payload_token_count_max) |_| {
        const before = context.significant_before(cursor) orelse return false;
        const token = context.tokens[before];

        if (std.mem.eql(u8, context.text(token), payload_bar)) {
            const opener = context.significant_before(before) orelse return false;

            return context.tokens[opener].is_keyword(.branch_else);
        }

        if (!payload_token(token)) return false;

        cursor = before;
    }

    return false;
}

fn payload_token(token: Token) bool {
    if (token.kind == .identifier) return true;
    if (token.is_punctuation(.comma)) return true;
    return token.is_punctuation(.star);
}

fn compares(context: *const Context, node: View) bool {
    assert(node.span().end() <= context.source.len);
    assert(node.index() < node.node_count());

    const callable = callable_owning(node) orelse return false;

    if (callable.category() == .function) {
        if (callable.as_function()) |function| {
            if (function.name_token()) |named| {
                const text = context.front_text(named);

                assert(text.len <= context.source.len);

                return names_a_comparator(text);
            }
        }
    }

    const called = callable_call_name_of(context, callable) orelse return false;

    assert(called.len <= context.source.len);

    return names_a_comparator(called);
}

fn names_a_comparator(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var segments = std.mem.tokenizeAny(u8, text, ".:");

    for (0..text.len + 1) |_| {
        const segment = segments.next() orelse return false;
        var words = words_module.word_parts(segment);

        assert(segment.len <= text.len);

        for (0..segment.len) |_| {
            const part = words.next() orelse break;
            const lowered: Lowered = .of(part);
            if (word_in(&comparator_words, lowered.text())) return true;
        }
    }

    return false;
}

fn callable_owning(node: View) ?View {
    assert(node.index() < node.node_count());

    switch (node.category()) {
        .function, .lambda => return node,
        else => {},
    }

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return null;

        assert(parent.index() < node.index());

        switch (parent.category()) {
            .function, .lambda => return parent,
            else => {},
        }
    }

    return null;
}

fn callable_call_name_of(context: *const Context, callable: View) ?[]const u8 {
    assert(callable.span().end() <= context.source.len);
    assert(callable.category() == .function or callable.category() == .lambda);

    const call = direct_call_of(callable) orelse return null;
    const invoked = call.as_call() orelse return null;
    const named = invoked.name_token() orelse return null;
    const span = callable.span();
    var arguments = invoked.arguments();

    assert(call.index() < callable.index());

    for (0..arguments_scanned_max) |_| {
        const argument = arguments.next() orelse return null;
        const held = argument.span();
        if (held.offset > span.offset) return null;
        if (held.end() >= span.end()) return context.front_text(named);
    }

    return null;
}

fn direct_call_of(callable: View) ?View {
    assert(callable.index() < callable.node_count());

    var ancestors = callable.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return null;

        assert(parent.index() < callable.index());

        switch (parent.category()) {
            .call => return parent,
            .block, .function, .lambda, .@"struct" => return null,
            else => {},
        }
    }

    return null;
}

fn indexes(context: *const Context, declaration: *const Declaration, name: []const u8) bool {
    assert(declaration.node.span().end() <= context.source.len);
    assert(name.len > 0);

    if (declaration.kind == .function) return false;
    if (naming.is_script(context)) return naming.script_indexes(context, declaration);

    const whole: Span = .{ .offset = 0, .length = @intCast(context.source.len) };
    const span = if (naming.enclosing_body(declaration.node)) |owner| owner.span() else whole;

    var query: Subscripts.Query = .{
        .name = name,
        .range = .{
            .end = context.lexer_index_from(span.end()),
            .start = context.lexer_index_from(span.offset),
        },
    };

    if (context.front.language == .python) {
        const binding = python_declaration_binding(context, declaration) orelse return false;
        const held = context.front.bindings().at(binding);

        query.name = context.span_text(held.name);
        query.scope = held.scope;
    }

    return context.subscripts_of().reads(context, &query);
}

fn python_declaration_binding(context: *const Context, declaration: *const Declaration) ?u32 {
    assert(context.front.language == .python);
    assert(declaration.token < context.tokens.len);

    const bindings = context.front.bindings();
    const span = context.tokens[declaration.token].span();
    if (Subscripts.python_binding_index_at(context, span)) |binding| return binding;

    const reference = bindings.reference_bound_named(span) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |held| if (held < bindings.count()) held else null,
        else => null,
    };
}

fn expect_count(language: scylla.Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

fn expect_message(findings: *const testing.Findings, index: u32, text: []const u8) !void {
    assert(index < findings.count());
    assert(text.len > 0);

    if (std.mem.find(u8, findings.message(index), text) != null) return;

    findings.print();

    return error.TestUnexpectedMessage;
}

test "a name a python stub declares is the runtime's spelling" {
    try testing.expect_stub_names(@This(), testing.stub_source, &.{"obj"});

    var module = try testing.analyze(@This(), .python, testing.stub_source);
    defer module.deinit();

    if (module.count() != 3) module.print();

    try std.testing.expectEqual(@as(u32, 3), module.count());
}

test "a trait method name belongs to the trait" {
    const source = "impl fmt::Display for Error {\n" ++
        "    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {\n" ++
        "        formatter.write_str(\"error\")\n    }\n}\n\n" ++
        "fn fmt(value: u32) -> u32 {\n    value\n}\n";

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try expect_message(&findings, 0, "fmt");
}

test "an abbreviated name is reported" {
    var findings = try testing.analyze(@This(), .python, "def read(self):\n    idx_value = 1\n");
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try expect_message(&findings, 0, "idx");
}

test "a spelled name is quiet" {
    try testing.expect_quiet(@This(), .python, "def read(self):\n    index_value = 1\n");
}

test "a short name is reported outside the exemptions" {
    const source = "fn f() {\n    let v = 1;\n    let ok = 2;\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try expect_message(&findings, 0, "f is too short");
    try expect_message(&findings, 1, "v is too short");
}

test "a loop counter an index and a comparator argument may be short" {
    const source = "package main\n\nfunc sort_pair(a int, b int) bool {\n" ++
        "\tfor i := 0; i < 10; i++ {\n\t\tuse(i)\n\t}\n\tj := 0\n\tuse(held[j])\n" ++
        "\treturn a < b\n}\n";

    try expect_count(.go, source, 0);
}

test "a lambda handed to a sort call may name its arguments short" {
    const rust = "fn order(values: &mut Vec<u32>) {\n    values.sort_by(|a, b| a.cmp(b));\n" ++
        "    sort_by(values, |a, b| a.cmp(b));\n    values.retain(|v| v > 0);\n}\n";

    const python = "def order(values):\n    values.sort(key=lambda a: a)\n" ++
        "    sorted(values, key=lambda a: a)\n    filter(lambda v: v, values)\n";

    try testing.expect_anchors(@This(), .rust, rust, &.{.{ 4, 20 }});
    try testing.expect_anchors(@This(), .python, python, &.{.{ 4, 19 }});
}

test "a zig loop capture is the variable a loop header binds" {
    const loops = "fn walk(height: usize, items: []const u8) void {\n" ++
        "    for (0..height) |y| {\n        _ = y;\n    }\n\n" ++
        "    for (items, 0..) |b, i| {\n        _ = b;\n        _ = i;\n    }\n\n" ++
        "    while (next()) |w| {\n        _ = w;\n    }\n}\n";

    const captured = "fn walk(item: ?u8) void {\n    if (item) |b| {\n        _ = b;\n    }\n}\n";

    const otherwise = "fn walk() void {\n    while (next()) |value| {\n        _ = value;\n" ++
        "    } else |e| {\n        _ = e;\n    }\n}\n";

    try testing.expect_quiet(@This(), .zig, loops);
    try expect_count(.zig, captured, 1);
    try expect_count(.zig, otherwise, 1);
}

test "a lifetime is not an index use" {
    const source = "fn cycle() {\n    struct B<'a> {\n        a: [Cell<Option<&'a B<'a>>>; 2],\n" ++
        "    }\n}\n";

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try expect_message(&findings, 0, "a is too short");
}

test "a python data model name is the language's" {
    const source = "class Title:\n    def __len__(self):\n        return 0\n\n" ++
        "    def _len(self):\n        return 0\n";

    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try expect_message(&findings, 0, "length");
}

test "a python loop variable the body rebinds is still the header's" {
    const rebound = "def redact(items):\n    for k, v in items:\n        if hidden(k):\n" ++
        "            v = mask(v)\n        yield k, v\n";

    const fresh = "def redact(items):\n    for key, value in items:\n        v = mask(value)\n" ++
        "        yield key, v\n";

    const read = "def normalize(codes, items):\n    for c in find(codes, v):\n" ++
        "        v = items.replace(c, c.upper())\n    return v\n";

    try expect_count(.python, rebound, 0);
    try expect_count(.python, fresh, 1);
    try expect_count(.python, read, 1);
}

test "init is the standard libraries' word, alone or inside a longer name" {
    const go = "package main\n\nfunc init() {}\n\nfunc Init() {}\n";
    const rust = "fn init() {}\n\nfn get_or_init() {}\n\nfn assume_init() {}\n\nfn init_buf() {}\n";
    const zig = "fn init() void {}\n\nfn initCapacity() void {}\n\nfn init_capacity() void {}\n";
    var findings = try testing.analyze(@This(), .rust, rust);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try expect_message(&findings, 0, "buffer");

    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .zig, zig);
}

test "an expansion the language reserves is quiet" {
    const zig = "fn run() void {\n    work() catch |err| report(err);\n}\n";
    const go = "package main\n\nfunc run() {\n\terr := work()\n\treport(err)\n}\n";

    try testing.expect_quiet(@This(), .zig, zig);
    try expect_count(.go, go, 1);
}

test "a reserved expansion is quiet only for the abbreviation alone" {
    const zig = "const err_count: u32 = 0;\nconst typ_name: u32 = 0;\n";
    const go = "package main\n\nvar typ_name = 0\n";
    var findings = try testing.analyze(@This(), .zig, zig);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try expect_message(&findings, 0, "abbreviates err");
    try expect_message(&findings, 1, "abbreviates typ");

    try expect_count(.go, go, 1);
    try testing.expect_quiet(@This(), .zig, "fn run(typ: type) void {\n    _ = typ;\n}\n");
}

test "a zig quoted identifier is judged by the name inside the quotes" {
    const source = "const @\"buf\": u32 = 0;\nconst @\"ab\": u32 = 0;\n";
    const numbered = "const Width = enum {\n    @\"32\",\n    @\"64\",\n};\n";
    var findings = try testing.analyze(@This(), .zig, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try expect_message(&findings, 0, "abbreviates buf");
    try expect_message(&findings, 1, "ab is too short");

    try testing.expect_quiet(@This(), .zig, numbered);
}

test "a capture whose unbraced body assigns is still a name" {
    const source = "fn branch(option: ?u32, out: *u32) void {\n" ++
        "    if (option) |someVal| out.* = someVal;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 2, 18 }});
}

test "an error set declares its names" {
    try testing.expect_anchors(@This(), .zig, "const Err = error{bufFull};\n", &.{.{ 1, 19 }});
}

test "an extern declaration keeps the name the linker binds" {
    const source = "pub extern \"c\" fn str_len(text: [*:0]const u8) usize;\n" ++
        "extern fn write(buf: [*]const u8) usize;\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 2, 17 }});
}

test "a parameter of a typescript signature is a name" {
    const source = "type Callback = (bufLen: number) => number;\n\n" ++
        "interface Store {\n    load(dirPath: string): number;\n}\n\n" ++
        "declare function measure(envName: string): number;\n";

    var findings = try testing.analyze(@This(), .typescript, source);
    defer findings.deinit();

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 1, 18 },
        .{ 4, 10 },
        .{ 7, 26 },
    });

    try expect_message(&findings, 0, "buffer");
    try expect_message(&findings, 1, "directory");
    try expect_message(&findings, 2, "environment");
}

test "a parameter no binding holds is never an index" {
    const typescript = "const items = [1, 2, 3];\nconst ix = 0;\nconst first = items[ix];\n\n" ++
        "type Visit = (ix: number) => void;\n\n" ++
        "interface Sorter {\n    compare(ab: number, cd: number): number;\n}\n";

    const zig = "const Visit = *const fn (ix: usize) void;\n\n" ++
        "fn first(items: []const u32, ix: usize) u32 {\n    return items[ix];\n}\n";

    try testing.expect_anchors(@This(), .typescript, typescript, &.{.{ 5, 15 }});
    try testing.expect_anchors(@This(), .zig, zig, &.{.{ 1, 26 }});
}

test "a python index is a subscript and a comprehension binds its own loop variable" {
    const module = "v = 1\n\n\ndef gather(items):\n    return [v for v in items]\n";
    const later = "def gather(items):\n    held = [v for v in items]\n    v = 2\n" ++
        "    return v, held\n";

    const displays = "def first():\n    zz = 1\n    return [zz]\n\n\ndef second():\n" ++
        "    ab = 1\n    return {\"k\": ab}\n\n\ndef third():\n    ef = 1\n    return {ef}\n";

    const patterns = "def match_it(value):\n    match value:\n        case [pp, *dd]:\n" ++
        "            return pp, dd\n        case {\"k\": qq}:\n            return qq\n";

    const quiet = "def pick(items, rows):\n    ix = 0\n    jx = 1\n" ++
        "    total = sum(y for y in items)\n" ++
        "    return items[ix], rows[0][jx], [z for row in rows for z in row], total\n\n\n" ++
        "def lookup(kk, case, pp):\n    case[pp] = 1\n    return {\"a\": 1}[kk], case\n";

    const target = "def parse(data):\n    data = data[:5]\n    [dd, mn] = data\n" ++
        "    return dd, mn\n";

    try testing.expect_anchors(@This(), .python, module, &.{.{ 1, 1 }});
    try testing.expect_anchors(@This(), .python, later, &.{.{ 3, 5 }});
    try testing.expect_anchors(@This(), .python, displays, &.{ .{ 2, 5 }, .{ 7, 5 }, .{ 12, 5 } });

    try testing.expect_anchors(@This(), .python, patterns, &.{
        .{ 3, 15 },
        .{ 3, 20 },
        .{ 5, 20 },
    });

    try testing.expect_anchors(@This(), .python, target, &.{ .{ 3, 6 }, .{ 3, 10 } });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a zig array type indexes nothing" {
    const source = "fn take(comptime n: usize) [n]u8 {\n    return @splat(0);\n}\n\n" ++
        "fn grid(comptime m: usize) void {\n    var cells: [2][m]u8 = undefined;\n" ++
        "    _ = &cells;\n}\n\n" ++
        "fn get(rows: []const []const u8, ab: usize, cd: usize) u8 {\n" ++
        "    return rows[ab][cd];\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{ .{ 1, 18 }, .{ 5, 18 } });
}

test "a zig subscript after a force unwrap indexes" {
    const source = "fn get(rows: ?[]const u8, ab: usize) u8 {\n    return rows.?[ab];\n}\n\n" ++
        "fn spaced(rows: ?[]const u8, cd: usize) u8 {\n    return rows. ?[cd];\n}\n\n" ++
        "fn other(ef: usize) usize {\n    return ef;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 9, 10 }});
}

test "an acronym is the understood short form" {
    const source = "fn read(io: Io, id: u32, fd: i32) void {\n    work(io, id, fd);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig type parameter or a tuple field is a type name" {
    const source = "fn List(comptime T: type) type {\n    return struct {\n" ++
        "        pair: struct { T, u8 },\n    };\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "an enum the file parses from text keeps the text's names" {
    const parsed = "const Kind = enum {\n    gen_decl,\n    expr_list,\n\n" ++
        "    fn of_name(text: []const u8) ?Kind {\n" ++
        "        return std.meta.stringToEnum(Kind, text);\n    }\n};\n";

    const named = "const Kind = enum {\n    gen_decl,\n    expr_list,\n};\n";

    try testing.expect_quiet(@This(), .zig, parsed);
    try expect_count(.zig, named, 2);
}

test "the chroma components of a color space are not callbacks" {
    const space = "fn rgbToYCbCr(red: u8) u8 {\n    return red;\n}\n";
    const callback = "fn run(cbList: u8, cb_red: u8) u8 {\n    return cbList + cb_red;\n}\n";

    try testing.expect_quiet(@This(), .zig, space);
    try expect_count(.zig, callback, 2);
}

test "a word before keyword spells the keyword" {
    const source = "fn run() void {\n    const var_keyword = 1;\n    work(var_keyword);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "an import named after its file is a foreign name" {
    try testing.expect_quiet(@This(), .zig, "const ir = @import(\"format/ir.zig\");\n");
}

test "a private alias of a foreign name keeps the foreign spelling" {
    const private = "_GetCursorInfo = windll.kernel32.GetCursorInfo\n";
    const renamed = "_GetInfo = windll.kernel32.GetCursorInfo\n";
    const own = "mgr = self._mgr\nv = v_\n";

    try testing.expect_quiet(@This(), .python, private);
    try expect_count(.python, renamed, 1);
    try expect_count(.python, own, 2);
}

test "a name a python framework reads by its spelling is dictated" {
    const dictated = "from django import forms\nfrom django.contrib import admin\n\n" ++
        "AUTH_USER_MODEL = \"accounts.User\"\nFILE_UPLOAD_TEMP_DIR = None\n\n\n" ++
        "class Widget(forms.Widget):\n" ++
        "    def render(self, name, value, attrs=None, renderer=None):\n" ++
        "        return name\n\n\n" ++
        "class Admin(admin.ModelAdmin):\n" ++
        "    def has_view_permission(self, request, obj=None):\n        return True\n\n\n" ++
        "class Timing:\n    sync_capable = True\n";

    const chosen = "from django import forms\n\n\ndef render(attrs):\n    return attrs\n";
    const unrelated = "class Holder:\n    def keep(self, obj):\n        return obj\n";

    try testing.expect_quiet(@This(), .python, dictated);
    try expect_count(.python, chosen, 1);
    try expect_count(.python, unrelated, 1);
}

test "an empty quoted zig name is dictated by no framework" {
    try testing.expect_quiet(@This(), .zig, "const @\"\": u32 = 0;\n");
}

fn analyze_at(
    comptime path: []const u8,
    options: *const struct { language: scylla.Language, source: []const u8 },
) !testing.Findings {
    assert(path.len > 0);
    assert(options.source.len > 0);

    const subject = @This();

    const Scoped = struct {
        pub const rule = subject.rule;

        pub fn run(context: *const Context, sink: *Sink) void {
            var scoped = context.*;

            scoped.path = path;
            subject.run(&scoped, sink);
        }
    };

    return testing.analyze(Scoped, options.language, options.source);
}

test "python type variables and type aliases are type names" {
    const quiet = "from collections import namedtuple\n" ++
        "from typing import Any, NewType, ParamSpec, TypeAlias, TypeVar\n\n" ++
        "T = TypeVar(\"T\")\n_VT = TypeVar(\"_VT\", bound=Any)\nP = ParamSpec(\"P\")\n" ++
        "ParamsMap: TypeAlias = dict[str, int]\nBufMap = dict[str, int]\n" ++
        "UserId = NewType(\"UserId\", int)\nCfgRow = namedtuple(\"CfgRow\", [\"name\"])\n";

    const values = "Buf = 1\nCfg = load()\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, values, 2);
}

test "a zig bare module or zon import named after its stem is a foreign name" {
    const quiet = "const vd = @import(\"vd\");\nconst buf_pool = @import(\"buf_pool\");\n" ++
        "const cfg = @import(\"cfg.zon\");\nconst build = @import(\"build.zig.zon\");\n";

    const renamed = "const vd = @import(\"other\");\nconst cfg = @import(\"settings.zon\");\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, renamed, 2);
}

test "pytest fixtures are dictated in tests and fixture definitions" {
    const quiet = "import pytest\n\n\n" ++
        "def test_export(tmp_path, tmp_path_factory, rf, django_assert_num_queries, " ++
        "django_assert_max_num_queries, browser_context_args, browser_type_launch_args):\n" ++
        "    return tmp_path\n\n\n" ++
        "@pytest.fixture\ndef browser_context_args(tmp_path):\n    return {\"dir\": tmp_path}\n";

    const chosen = "def build(tmp_path, rf):\n    return tmp_path, rf\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, chosen, 2);
}

test "django primary key name pk is exempt in django code and reported elsewhere" {
    const django = "from django import forms\nfrom django.db import models\n\n\n" ++
        "class Select(forms.Select):\n    option_inherits_attrs = True\n\n\n" ++
        "class Order(models.Model):\n    @property\n    def pk(self):\n        return self.id\n" ++
        "\n\ndef order_detail_view(request, pk):\n    return pk\n";

    const plain = "def order_detail_view(request, pk):\n    return pk\n";

    try testing.expect_quiet(@This(), .python, django);
    try expect_count(.python, plain, 1);
}

test "comparator exemption matches whole words and requires primitive integers when typed" {
    const quiet = "fn sort_ints(a: u32, b: u32) bool {\n    return a < b;\n}\n\n" ++
        "fn matrix_mul(a: i64, b: i64) i64 {\n    return a * b;\n}\n";

    const zig_reported = "fn simulate(n: u32) u32 {\n    return n;\n}\n\n" ++
        "fn formula(n: u32) u32 {\n    return n;\n}\n\n" ++
        "fn stateless(n: u32) u32 {\n    return n;\n}\n\n" ++
        "fn cursorTimerCallback(n: u32) u32 {\n    return n;\n}\n\n" ++
        "fn sort_names(a: []const u8, b: []const u8) bool {\n    return a.len < b.len;\n}\n";

    const python_reported = "def upload_multiple(p):\n    return p\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, zig_reported, 6);
    try expect_count(.python, python_reported, 1);
}

test "newly added abbreviations report their expansions" {
    const source = "fn run() void {\n    const cmd: u32 = 1;\n    const decl: u32 = 1;\n" ++
        "    const dirs: u32 = 1;\n    const func: u32 = 1;\n    const kwargs: u32 = 1;\n" ++
        "    const specs: u32 = 1;\n    const stmt: u32 = 1;\n    const temp: u32 = 1;\n" ++
        "    const wnd: u32 = 1;\n    _ = .{ cmd, decl, dirs, func, kwargs, specs, stmt, temp, " ++
        "wnd };\n}\n";

    try expect_count(.zig, source, 9);
}

test "a computed value is not a foreign alias and a trailing comment does not break one" {
    const computed_py = "def read(row, self):\n    col = int(row.col)\n" ++
        "    cols = [cell.width for cell in row.cols]\n    msg = \"a \" + self.msg\n" ++
        "    return col, cols, msg\n";

    const computed_zig = "fn pick(source: anytype, target: anytype) usize {\n" ++
        "    const len = @min(source.size, target.len);\n    return len;\n}\n";

    const commented = "def read(self, request):\n" ++
        "    opts = self.opts  # type: ignore[attr-defined]\n" ++
        "    attrs: int = self.attrs  # note\n    return opts, attrs\n";

    const comment_fake = "def read():\n    opts = load()  # like self.opts\n    return opts\n";

    try expect_count(.python, computed_py, 3);
    try expect_count(.zig, computed_zig, 1);
    try testing.expect_quiet(@This(), .python, commented);
    try expect_count(.python, comment_fake, 1);
}

test "a dotted member or keyword argument inside a subscript is not an index" {
    const python = "def lookup(names, order, pk, kk):\n" ++
        "    return names[order.pk], names[key_of(kk=1)]\n";

    const zig = "fn lookup(names: []const u32, order: anytype, pk: usize) u32 {\n" ++
        "    return names[order.pk] + @as(u32, @intCast(pk));\n}\n";

    try expect_count(.python, python, 2);
    try expect_count(.zig, zig, 1);
}

test "coordinates x and y are exempt while other one letter names report" {
    const python = "def move(x: float, y: float):\n    return x + y\n";
    const zig = "const Point = struct {\n    x: f32,\n    y: f32,\n};\n";
    const other = "def move(q: float):\n    return q\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .zig, zig);
    try expect_count(.python, other, 1);
}

test "zig non type title case and screaming declarations are checked" {
    const reported = "const Buf = 1;\nconst BUF_SIZE: u32 = 4096;\n" ++
        "const State = enum { BUF_FULL };\nconst Err = error{ BufFull };\n";

    const quiet = "const Buf = ArrayList(u8);\nconst Ext = @FieldType(Record, \"value\");\n";

    try expect_count(.zig, reported, 4);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "stringToEnum handles this inline enums qualified paths multiline calls and ignores comments" {
    const quiet = "const Kind = enum {\n    ctx,\n    decl,\n\n" ++
        "    fn parse(text: []const u8) ?Kind {\n" ++
        "        return std.meta.stringToEnum(\n            @This(),\n            text,\n" ++
        "        );\n    }\n};\n\n" ++
        "const Other = enum {\n    buf,\n\n" ++
        "    const Self" ++ " = @This();\n\n" ++
        "    fn parse(text: []const u8) ?Self {\n" ++
        "        return std.meta.stringToEnum(Self, text);\n    }\n};\n\n" ++
        "fn inline_parse(text: []const u8) bool {\n" ++
        "    return std.meta.stringToEnum(enum { ctx, stmt }, text) != null;\n}\n\n" ++
        "const Qualified = enum { cfg, dir };\n\n" ++
        "fn lookup(text: []const u8) ?Qualified {\n" ++
        "    return std.meta.stringToEnum(module.Qualified, text);\n}\n";

    const commented = "const Kind = enum { ctx, decl };\n" ++
        "// std.meta.stringToEnum(Kind, text)\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, commented, 2);
}

test "standard units short domain forms and two letter words are exempt" {
    const zig = "const Duration = struct {\n    ns: u64,\n    vm: Vm,\n\n" ++
        "    fn ms(duration: Duration) u64 {\n        return duration.ns / 1000;\n    }\n};\n\n" ++
        "fn run(ci: u32, kb: u32, mb: u32, gb: u32, cm: u32, kw: u32, kv: u32) u32 {\n" ++
        "    return ci + kb + mb + gb + cm + kw + kv;\n}\n";

    const python = "def send(cc, me, be, an, as_value):\n    return cc, me, be, an, as_value\n";
    const unknown = "fn run(qx: u32) u32 {\n    return qx;\n}\n";

    try testing.expect_quiet(@This(), .zig, zig);
    try testing.expect_quiet(@This(), .python, python);
    try expect_count(.zig, unknown, 1);
}

test "opt in and opt out are English verbs rather than option abbreviations" {
    const python = "OPT_IN = True\nopt_out = False\n\n\n" ++
        "def test_a_reader_opts_in():\n    return OPT_IN and opt_out\n";

    const zig = "const Flags = struct {\n    opt_out: bool,\n};\n";
    const abbreviated = "opt_level = 2\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .zig, zig);
    try expect_count(.python, abbreviated, 1);
}

test "zig python data model methods are exempt while plain short names report" {
    const quiet = "const Bag = struct {\n    pub fn __len__(bag: *const Bag) u32 {\n" ++
        "        _ = bag;\n        return 0;\n    }\n\n" ++
        "    pub fn __eq__(bag: *const Bag, other: *const Bag) bool {\n" ++
        "        return bag == other;\n    }\n};\n";

    const reported = "const Bag = struct {\n    pub fn len(bag: *const Bag) u32 {\n" ++
        "        _ = bag;\n        return 0;\n    }\n\n" ++
        "    pub fn _len(bag: *const Bag) u32 {\n        _ = bag;\n        return 0;\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 2);
}

test "gunicorn sphinx and django ninja settings are dictated" {
    const gunicorn = "worker_tmp_dir = \"/dev/shm\"\nproc_name = \"app\"\n";
    const sphinx = "today_fmt = \"%Y-%m-%d\"\nhtml_last_updated_fmt = \"%Y\"\nlocale_dirs = []\n";
    const ninja = "NINJA_NUM_PROXIES = 1\n";

    var gunicorn_findings = try analyze_at("gunicorn.conf.py", &.{
        .language = .python,
        .source = gunicorn,
    });

    defer gunicorn_findings.deinit();

    var other_findings = try analyze_at("worker.py", &.{
        .language = .python,
        .source = gunicorn,
    });

    defer other_findings.deinit();

    var sphinx_findings = try analyze_at("docs/conf.py", &.{
        .language = .python,
        .source = sphinx,
    });

    defer sphinx_findings.deinit();

    try std.testing.expectEqual(@as(u32, 0), gunicorn_findings.count());
    try std.testing.expectEqual(@as(u32, 2), other_findings.count());
    try std.testing.expectEqual(@as(u32, 0), sphinx_findings.count());
    try testing.expect_quiet(@This(), .python, ninja);
}

test "zig extern struct and extern union fields keep their header spelling" {
    const quiet = "const Vtbl = extern struct {\n" ++
        "    AddRef: *const fn (*Unknown) callconv(.winapi) u32,\n" ++
        "    cbSize: u32,\n    w: i32,\n};\n\n" ++
        "const Value = extern union {\n    buf_ptr: [*]u8,\n    err_code: i32,\n};\n";

    const parameter_reports = "const Vtbl = extern struct {\n" ++
        "    AddRef: *const fn (ref_ptr: *Unknown) callconv(.winapi) u32,\n};\n";

    const plain = "const Box = struct {\n    ref_count: u32,\n    btn_left: u16,\n};\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, parameter_reports, &.{.{ 2, 24 }});
    try expect_count(.zig, plain, 2);
}

test "zig extern builtin and string named declarations keep their symbol spelling" {
    const quiet = "pub const PyErr_Format = @extern(\n" ++
        "    *const fn (?*anyopaque) callconv(.c) void,\n" ++
        "    .{ .name = \"PyErr_Format\" },\n);\n\n" ++
        "pub const _PyArg_Parse_SizeT = @extern(\n" ++
        "    *const fn () callconv(.c) void,\n" ++
        "    .{ .name = \"_PyArg_Parse_SizeT\" },\n);\n\n" ++
        "pub const PyErr_SetExcInfo = declare(\n" ++
        "    *const fn () void,\n    \"PyErr_SetExcInfo\",\n);\n";

    const renamed = "const err_fmt = @extern(*const Function, .{ .name = \"PyErr_Format\" });\n" ++
        "const buf_fmt = @extern(*const Function, .{ .name = prefix ++ \"_Format\" });\n";

    const reported = "const buf_name = \"other\";\nconst err_msg = \"const err_msg = u32;\";\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_count(.zig, reported, 2);
    try testing.expect_anchors(@This(), .zig, renamed, &.{.{ 1, 7 }});
}

test "zig header mirror constants enum tags and packed flags stay quiet while locals report" {
    const header = "pub const BTN_LEFT: u16 = 0x110;\n" ++
        "pub const Key = enum(u32) {\n    BTN_RIGHT = 0x111,\n" ++
        "    ERR_NONE = 0x0000,\n};\n\n" ++
        "pub const Flags = packed struct(u32) {\n    btn_down: u1 = 0,\n    _: u31 = 0,\n};\n\n" ++
        "pub extern \"user32\" fn DefWindowProcW(message: u32) callconv(.winapi) isize;\n" ++
        "pub extern \"user32\" fn GetMessageTime() callconv(.winapi) i32;\n\n" ++
        "fn read_btn(btn_code: u16) u16 {\n    const buf_local: u16 = btn_code;\n" ++
        "    return buf_local;\n}\n";

    const plain_in_header = "pub extern \"c\" fn read_data() void;\n\n" ++
        "const Plain = struct {\n    ref_count: u32,\n};\n";

    const c_enum = "pub const Status = enum(c_int) {\n    OK = 0,\n    ERR_FAIL = 1,\n};\n";

    const ordinary = "const BTN_LEFT: u16 = 0x110;\n" ++
        "const Key = enum(u32) {\n    BTN_RIGHT = 1,\n    ERR_NONE = 2,\n};\n" ++
        "const Flags = packed struct(u32) {\n    btn_down: u1 = 0,\n    _: u31 = 0,\n};\n";

    try testing.expect_anchors(@This(), .zig, header, &.{ .{ 15, 4 }, .{ 15, 13 }, .{ 16, 11 } });
    try testing.expect_anchors(@This(), .zig, plain_in_header, &.{.{ 4, 5 }});
    try testing.expect_quiet(@This(), .zig, c_enum);
    try expect_count(.zig, ordinary, 4);
}

test "python standard words args kwargs dict and str are exempt only in python" {
    const python_quiet = "class View:\n    def save(self, *args, **kwargs):\n" ++
        "        self.args = ()\n        self.kwargs = {}\n" ++
        "        date_str = \"2026-01-01\"\n        return date_str\n\n" ++
        "    def to_dict(self):\n        extra_kwargs = {}\n        return extra_kwargs\n";

    const python_reported = "def build(arg, opt_str, str_buf, dict_obj):\n" ++
        "    return arg, opt_str, str_buf, dict_obj\n";

    const zig_reported = "fn run() void {\n    const args: u32 = 1;\n" ++
        "    const kwargs: u32 = 1;\n    const dict: u32 = 1;\n    const str: u32 = 1;\n" ++
        "    const date_str: u32 = 1;\n    _ = .{ args, kwargs, dict, str, date_str };\n}\n\n" ++
        "fn to_dict() void {}\n";

    const rust_reported = "fn run() {\n    let args = 1;\n    let kwargs = 1;\n" ++
        "    let dict = 1;\n    let str = 1;\n    let _ = (args, kwargs, dict, str);\n}\n";

    try testing.expect_quiet(@This(), .python, python_quiet);
    try expect_count(.python, python_reported, 4);
    try expect_count(.zig, zig_reported, 6);
    try expect_count(.rust, rust_reported, 4);
}

test "a slice bound after a range operator is an index while a dotted member is not" {
    const zig_quiet = "fn take(buffer: []u8) []u8 {\n    const n = fill(buffer);\n" ++
        "    return buffer[0..n];\n}\n\n" ++
        "fn slice_pair(buffer: []const u8, a: usize, b: usize) []const u8 {\n" ++
        "    return buffer[a..b];\n}\n\n" ++
        "fn sentinel(buffer: []const u8, n: usize) []const u8 {\n" ++
        "    return buffer[0..n:0];\n}\n";

    const zig_member = "fn take(buffer: []const u8, order: anytype, n: usize) []const u8 {\n" ++
        "    return buffer[0..order.n] + @as(usize, n);\n}\n";

    const rust_quiet = "fn take(buffer: &[u8]) -> &[u8] {\n    let n = fill(buffer);\n" ++
        "    &buffer[0..n]\n}\n\nfn inclusive(buffer: &[u8]) -> &[u8] {\n" ++
        "    let n = fill(buffer);\n    &buffer[0..=n]\n}\n";

    const js_member = "function take(names, order, pk) {\n    return names[order?.pk] + pk;\n}\n";

    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try testing.expect_anchors(@This(), .zig, zig_member, &.{.{ 1, 45 }});
    try testing.expect_quiet(@This(), .rust, rust_quiet);
    try testing.expect_anchors(@This(), .javascript, js_member, &.{.{ 1, 29 }});
}

test "python typing names imported under an alias still exempt type declarations" {
    const quiet = "from collections import namedtuple as _namedtuple\n" ++
        "from enum import Enum as _Enum, IntEnum as _IntEnum, StrEnum as _StrEnum\n" ++
        "from enum import Flag as _Flag, IntFlag as _IntFlag\n" ++
        "from typing import Any, NamedTuple as _NamedTuple, NewType as _NewType\n" ++
        "from typing import Optional as _Optional, ParamSpec as _ParamSpec\n" ++
        "from typing import TypeAlias as _TypeAlias, TypeAliasType as _TypeAliasType\n" ++
        "from typing import TypeVar as _TypeVar, TypeVarTuple as _TypeVarTuple\n" ++
        "from typing import TypedDict as _TypedDict\n" ++
        "from typing_extensions import TypeAlias as _ExtTypeAlias, TypeVar as _ExtTypeVar\n" ++
        "import collections as c\nimport enum as e\nimport typing as t\n\n" ++
        "T = _TypeVar(\"T\")\n_VT = _TypeVar(\"_VT\", bound=Any)\n" ++
        "U = _ExtTypeVar(\"U\")\nP = _ParamSpec(\"P\")\nTs = _TypeVarTuple(\"Ts\")\n" ++
        "ParamsMap: _TypeAlias = dict[str, int]\nBufMap: _ExtTypeAlias = dict[str, int]\n" ++
        "CfgMap: t.TypeAlias = dict[str, int]\nBufId = _NewType(\"BufId\", int)\n" ++
        "CfgRow = _namedtuple(\"CfgRow\", [\"name\"])\n" ++
        "DirRow = c.namedtuple(\"DirRow\", [\"name\"])\n" ++
        "BufRow = _NamedTuple(\"BufRow\", [(\"name\", str)])\n" ++
        "BufDict = _TypedDict(\"BufDict\", {\"name\": str})\n" ++
        "BufKind = _Enum(\"BufKind\", [\"A\"])\nCfgKind = e.Enum(\"CfgKind\", [\"A\"])\n" ++
        "BufCode = _IntEnum(\"BufCode\", [\"A\"])\nBufMode = _StrEnum(\"BufMode\", [\"A\"])\n" ++
        "BufFlag = _Flag(\"BufFlag\", [\"A\"])\nBufBits = _IntFlag(\"BufBits\", [\"A\"])\n" ++
        "BufAlias = _TypeAliasType(\"BufAlias\", int)\nBufOpt = _Optional[int]\n";

    const non_typing = "from myapp import Thing as _TypeAlias, Other as _TypeVar\n" ++
        "from myapp import TypeAlias as _LocalAlias, TypeVar as _LocalVar\n" ++
        "from .typing import TypeAlias as _RelAlias\nimport myapp as m\n\n" ++
        "ParamsMap: _TypeAlias = \"dict[str, int]\"\n" ++
        "BufMap: _LocalAlias = \"dict[str, int]\"\n" ++
        "CfgMap: _RelAlias = \"dict[str, int]\"\n" ++
        "DirMap: m.TypeAlias = \"dict[str, int]\"\n" ++
        "T = _TypeVar(\"T\")\nU = _LocalVar(\"U\")\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, non_typing, 6);
}

test "python comparator parameters must be primitive integers when annotated" {
    const quiet = "def compare_rows(a: int, b: int) -> bool:\n    return a < b\n\n\n" ++
        "def sort_unannotated(a, b):\n    return a < b\n\n\n" ++
        "def matrix_mul(a: int = 0, b: int = 1) -> int:\n    return a * b\n";

    const reported = "def compare_rows(a: str, b: str) -> bool:\n    return a < b\n\n\n" ++
        "def sort_names(a: list[str], b: list[str]) -> bool:\n    return a < b\n\n\n" ++
        "def compare_items(a: float, b: Model) -> bool:\n    return a < b\n";

    const mixed = "def compare_mixed(a: str, b: int) -> bool:\n    return len(a) < b\n";
    const rust_reported = "fn sort_names(a: &str, b: &str) -> bool {\n    a < b\n}\n";
    const rust_quiet = "fn sort_ints(a: i32, b: i32) -> bool {\n    a < b\n}\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, reported, 6);
    try testing.expect_anchors(@This(), .python, mixed, &.{.{ 1, 19 }});
    try expect_count(.rust, rust_reported, 2);
    try testing.expect_quiet(@This(), .rust, rust_quiet);
}

test "django staticfiles and fixture dirs settings are dictated at module level" {
    const quiet = "STATICFILES_DIRS = [\"static\"]\nFIXTURE_DIRS = []\n";
    const local = "def build():\n    STATICFILES_DIRS = []\n    FIXTURE_DIRS = []\n" ++
        "    return STATICFILES_DIRS, FIXTURE_DIRS\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, local, 2);
}

test "python import before assignment and self cls or walrus value exemptions" {
    const import_before = "def run():\n    from os import sep as buf\n" ++
        "    buf = 2\n    return buf\n";

    const quiet = "from typing import TypeVar\n\n\nclass Box:\n" ++
        "    def __init__(self, helper, master):\n" ++
        "        self.buf = helper.buf\n" ++
        "        self._tk = master.tk\n" ++
        "        self.T = TypeVar(\"T\")\n\n" ++
        "    @classmethod\n    def load(cls, defaults):\n" ++
        "        cls.cfg = defaults.cfg\n\n\n" ++
        "def pick(defn, holder):\n" ++
        "    if (impl := defn.impl) is not None:\n" ++
        "        return impl\n" ++
        "    if (buf := holder.buf) is not None:\n" ++
        "        return buf\n" ++
        "    return None\n";

    const computed_walrus = "def pick(holder):\n    if (buf := wrap(holder.buf)) is not None:\n" ++
        "        return buf\n    return None\n";

    try testing.expect_anchors(@This(), .python, import_before, &.{.{ 3, 5 }});
    try testing.expect_quiet(@This(), .python, quiet);
    try testing.expect_anchors(@This(), .python, computed_walrus, &.{.{ 2, 9 }});
}

test "zig file own extern struct does not exempt container constants" {
    const top_extern = "pub const msg_max = 8;\n\nconst Thing = extern struct {\n" ++
        "    buf_ptr: [*]u8,\n};\n";

    const test_extern = "pub const msg_max = 8;\n\ntest \"layout\" {\n" ++
        "    const T10 = extern struct { buf_len: u32 };\n    _ = T10;\n}\n";

    try testing.expect_anchors(@This(), .zig, top_extern, &.{.{ 1, 11 }});
    try testing.expect_anchors(@This(), .zig, test_extern, &.{.{ 1, 11 }});
}

test "zig constants whose if switch comptime block or typeInfo yields a type are exempt" {
    const quiet = "const Field = struct { type: type };\n\n" ++
        "fn build(comptime wide: bool, comptime ST: type, comptime Key: ?type,\n" ++
        "    comptime bits: u16, comptime field: Field, y: [4]u8) void {\n" ++
        "    const Ptr = if (wide) u64 else u32;\n" ++
        "    const UT = switch (ST) { i32 => u32, else => unreachable };\n" ++
        "    const I = comptime @Int(.unsigned, bits);\n" ++
        "    const K = Key.?;\n" ++
        "    const Ret = Key orelse void;\n" ++
        "    const Buf = blk: {\n        if (wide) break :blk u64;\n        break :blk u32;\n" ++
        "    };\n" ++
        "    const B = blk: {\n        break :blk u64;\n    };\n" ++
        "    const Elem = @typeInfo(*u8).pointer.child;\n" ++
        "    const C = @typeInfo(@Vector(4, f32)).vector.child;\n" ++
        "    const TY = @typeInfo(@TypeOf(y)).array.child;\n" ++
        "    const FT = field.type;\n" ++
        "    _ = .{ Ptr, UT, I, K, Ret, Buf, B, Elem, C, TY, FT };\n}\n";

    const values = "fn build(flag: bool) u32 {\n" ++
        "    const ptr = if (flag) @as(u32, 1) else 2;\n" ++
        "    const buf = chosen: {\n        if (flag) break :chosen @as(u32, 1);\n" ++
        "        break :chosen 2;\n    };\n" ++
        "    const b = chosen: {\n        break :chosen @as(u32, 1);\n    };\n" ++
        "    return ptr + buf + b;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, values, &.{ .{ 2, 11 }, .{ 3, 11 }, .{ 7, 11 } });
}

test "python implicit type aliases are exempt regardless of case" {
    const quiet = "from typing import Annotated, Optional\n\n" ++
        "buf_map = dict[str, int]\n" ++
        "BUF_MAP = dict[str, int]\n" ++
        "_BUF_VAL = dict[str, int]\n" ++
        "opt_value = Optional[int]\n" ++
        "elem_ref = Annotated[int, \"x\"]\n" ++
        "a1 = Annotated[str, validate_as(int)]\n" ++
        "_TYPE_VERSION_INFO = tuple[int, int, int, str, int]\n" ++
        "_HSTORE_VAL = dict[str, str | None]\n";

    const values = "buf_map = 1\nopt_value = \"x\"\na1 = 2\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, values, 3);
}

test "python index carve out requires the subscript to read the same binding" {
    const reported = "from typing import TypeVar\n\n" ++
        "T = TypeVar(\"T\")\n\n\n" ++
        "def comp_shadow(data, rows):\n" ++
        "    j = 3\n" ++
        "    return [data[j] for j in rows], j\n\n\n" ++
        "def lambda_shadow(data):\n" ++
        "    k = 2\n" ++
        "    pick = lambda k: data[k]\n" ++
        "    return k, pick\n\n\n" ++
        "def nested_shadow(data):\n" ++
        "    n = 1\n" ++
        "    def inner(n):\n" ++
        "        return data[n]\n" ++
        "    return n, inner\n\n\n" ++
        "class Mapper:\n" ++
        "    qq = 1\n\n" ++
        "    def tp(self):\n" ++
        "        return 1\n\n" ++
        "    def T(self):\n" ++
        "        return self\n\n\n" ++
        "def ab():\n" ++
        "    return 1\n\n\n" ++
        "def reader(rows, tp, qq, ab, other: list[T]):\n" ++
        "    return rows[tp], rows[qq], rows[ab], other\n";

    const quiet = "def closure_reads_outer(data):\n" ++
        "    n = 1\n\n" ++
        "    def inner():\n" ++
        "        return data[n]\n\n" ++
        "    return inner\n\n\n" ++
        "def branch_assign(rows, flag):\n" ++
        "    if flag:\n        ix = 0\n    else:\n        ix = 1\n" ++
        "    return rows[ix]\n";

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 7, 5 },
        .{ 12, 5 },
        .{ 18, 5 },
        .{ 25, 5 },
        .{ 27, 9 },
        .{ 30, 9 },
        .{ 34, 5 },
    });

    try testing.expect_quiet(@This(), .python, quiet);
}

test "python lambda parameters are judged by their own call and never as loop rebindings" {
    const reported = "def sort_rows(rows):\n" ++
        "    return list(map(lambda qa: qa, rows))\n\n\n" ++
        "def assert_array_compare(items):\n" ++
        "    pick = lambda xy: xy\n" ++
        "    return pick(items)\n\n\n" ++
        "def test_size_sort(frame):\n" ++
        "    return frame.apply(lambda a: a.shape[0])\n\n\n" ++
        "def walk(items):\n" ++
        "    for op in items:\n" ++
        "        pick = lambda op=op: op\n" ++
        "        yield pick\n";

    const quiet = "def sort_rows(rows):\n" ++
        "    rows.sort(key=lambda a: a)\n" ++
        "    return sorted(rows, key=lambda b: b)\n";

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 2, 28 },
        .{ 6, 19 },
        .{ 11, 31 },
        .{ 16, 23 },
    });

    try testing.expect_quiet(@This(), .python, quiet);
}

test "python list displays inside f string fields do not count as subscripts" {
    const reported = "def first(items):\n    qd = items\n    return f\"{[qd]}\"\n\n\n" ++
        "def second(qg):\n    return f\"text {[e for e in qg]} more\"\n\n\n" ++
        "def third(qh):\n    return f\"{'a'} {[qh]}\"\n\n\n" ++
        "def fourth(qf):\n    return f\"{qf[0]}\"\n";

    const quiet = "def indexed(items, ix, jx, kx):\n" ++
        "    return f\"{items[ix]}\", f\"abc\"[jx], \"abc\"[kx]\n";

    try testing.expect_anchors(@This(), .python, reported, &.{
        .{ 2, 5 },
        .{ 6, 12 },
        .{ 10, 11 },
        .{ 14, 12 },
    });

    try testing.expect_quiet(@This(), .python, quiet);
}

test "python short names count unicode scalars and letters outside ascii" {
    const reported = "ñ = 1\né = 1\nλ = 1\nññ = 1\nαβ = 1\nqé = 1\n";
    const quiet = "ñññ = 1\nαβγ = 1\ncafé = 1\n\n\ndef walk(items):\n" ++
        "    for λ in items:\n        yield λ\n\n\n" ++
        "def pick(items):\n    λ = 0\n    return items[λ]\n";

    try expect_count(.python, reported, 6);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "TIGER-1494 extended abbreviations report their expansions" {
    const words = [_][]const u8{
        "alloc",
        "alt",
        "avg",
        "cmp",
        "conn",
        "dbg",
        "dec",
        "dup",
        "exec",
        "grp",
        "hdl",
        "iface",
        "inc",
        "lang",
        "lbl",
        "loc",
        "lvl",
        "misc",
        "neg",
        "ops",
        "orig",
        "pct",
        "perm",
        "priv",
        "prog",
        "reg",
        "rel",
        "rem",
        "repo",
        "rng",
        "sched",
        "sec",
        "secs",
        "seg",
        "sock",
        "srv",
        "stats",
        "svc",
        "sym",
        "sz",
        "tgt",
        "tok",
        "tpl",
        "util",
        "utils",
        "ver",
    };

    const gpa = std.testing.allocator;

    for (words) |word| {
        const source = try gpa.print("{s}_value = 1\n", .{word});
        defer gpa.free(source);

        var findings = try testing.analyze(@This(), .python, source);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), findings.count());
        try expect_message(&findings, 0, word);
    }
}

test "a unit of measure is an understood short form" {
    const units = "def run(mm, kg, mg, ml, ps, mw, mv, gw, pb, km, hz, px, tb):\n    pass\n";
    const words = "def run(qx, fs, pt):\n    pass\n";

    try testing.expect_quiet(@This(), .python, units);
    try testing.expect_anchors(@This(), .python, words, &.{ .{ 1, 9 }, .{ 1, 13 }, .{ 1, 17 } });
}

test "a fourth coordinate is a name only beside the other three" {
    const quiet = "const Axis = enum(u3) { x, y, z, w };\n" ++
        "const Quaternion = struct { x: f32, y: f32, z: f32, w: f32 };\n\n" ++
        "fn make(x: f32, y: f32, z: f32, w: f32) Quaternion {\n" ++
        "    return .{ .x = x, .y = y, .z = z, .w = w };\n}\n";

    const reported = "fn fill(w: f32) Quaternion {\n" ++
        "    return .{ .x = w, .y = w, .z = w, .w = w };\n}\n\n" ++
        "fn pair(x: f32, y: f32, w: f32) f32 {\n    return x + y + w;\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, reported, &.{ .{ 1, 9 }, .{ 5, 25 } });
}

test "an expansion strict code reserves is quiet only for a binding in strict code" {
    const module = "export const table = { func: 1, pkg: 2, args: 3 };\n" ++
        "const iface = 1;\nconst priv = 2;\n";

    const sloppy = "var func = 1;\nvar pkg = 2;\nvar iface = 3;\n\n" ++
        "function strict(pkg) {\n    \"use strict\";\n    return pkg;\n}\n\n" ++
        "class Holder {\n    read(pkg) {\n        return pkg;\n    }\n\n    args() {}\n}\n";

    const typescript = "class Holder {\n    constructor(private pkg: number) {}\n}\n\n" ++
        "enum Kind { pkg }\n";

    try testing.expect_anchors(@This(), .javascript, module, &.{
        .{ 1, 24 },
        .{ 1, 33 },
        .{ 1, 41 },
    });

    try testing.expect_anchors(@This(), .javascript, sloppy, &.{
        .{ 2, 5 },
        .{ 3, 5 },
        .{ 15, 5 },
    });

    try testing.expect_anchors(@This(), .typescript, typescript, &.{.{ 5, 13 }});
    try testing.expect_quiet(@This(), .go, "package main\n\nvar iface = 0\n");
    try testing.expect_quiet(@This(), .odin, "package main\n\nctx := 0\n");
}

test "TIGER-1903 a quoted script member keeps the spelling its readers use" {
    const bare = "const held = { buf: 1, dir() {} };\n\n" ++
        "class Held {\n    env = 1;\n    idx() {}\n}\n";

    const quoted = "const held = { \"buf\": 1, \"dir\"() {} };\n\n" ++
        "class Held {\n    \"env\" = 1;\n    \"idx\"() {}\n}\n";

    for ([_]scylla.Language{ .javascript, .typescript }) |language| {
        try expect_count(language, bare, 4);
        try testing.expect_quiet(@This(), language, quoted);
    }
}

test "a member alias in parentheses keeps the foreign spelling" {
    const quiet = "const len = (target.len);\nconst buf = ((target.buf));\n";
    const reported = "const len = (target.len) + 1;\nconst buf = (target.other);\n";

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, reported, &.{ .{ 1, 7 }, .{ 2, 7 } });
}

test "the type of a struct field is a type" {
    const quiet = "fn first(comptime field: std." ++
        "builtin.Type.StructField) type {\n" ++
        "    const FT = field.type;\n" ++
        "    return FT;\n" ++
        "}\n" ++
        "\n" ++
        "fn second(comptime T: type) type {\n" ++
        "    const field = std.meta.fields(T)[0];\n" ++
        "    const FT = field.type;\n" ++
        "    return FT;\n" ++
        "}\n" ++
        "\n";

    const reported =
        \\fn third(field: Entry) u32 {
        \\    const FT = field.type;
        \\    return FT;
        \\}
        \\
    ;

    try testing.expect_quiet(@This(), .zig, quiet);
    try testing.expect_anchors(@This(), .zig, reported, &.{.{ 2, 11 }});
}

test "the enum the path names is the one that is parsed" {
    const source =
        \\const input = struct {
        \\    pub const Mode = enum { ctx, plain };
        \\};
        \\
        \\const output = struct {
        \\    pub const Mode = enum { tmp, plain };
        \\};
        \\
        \\const Alias = input.Mode;
        \\
        \\fn read(text: []const u8) ?input.Mode {
        \\    return std.meta.stringToEnum(Alias, text);
        \\}
        \\
    ;

    const imported =
        \\const kinds = @import("kinds.zig");
        \\const Kind = enum { tmp, plain };
        \\
        \\fn read(text: []const u8) ?kinds.Kind {
        \\    return std.meta.stringToEnum(kinds.Kind, text);
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 6, 29 }});
    try testing.expect_anchors(@This(), .zig, imported, &.{.{ 2, 21 }});
}

test "one foreign declaration does not make a file a header mirror" {
    const prototype = "extern \"c\" fn getpid() c_int;\nconst pid_fmt = \"{d}\";\n";
    const callback = "fn handle(_: c_int) callconv(.c) void {}\nconst max_ctx: u32 = 8;\n";
    const callback_type = "const Handler = *const fn (c_int) callconv(.c) void;\n" ++
        "const max_ctx: u32 = 8;\n";

    const outnumbered = "extern \"c\" fn getpid() c_int;\nextern \"c\" fn getppid() c_int;\n" ++
        "const max_ctx: u32 = 8;\n\nfn first() void {}\n\nfn second() void {}\n";

    const mirror = "extern \"c\" fn getpid() c_int;\nextern \"c\" fn getppid() c_int;\n" ++
        "const MAX_CTX: u32 = 8;\n";

    try testing.expect_anchors(@This(), .zig, prototype, &.{.{ 2, 7 }});
    try testing.expect_anchors(@This(), .zig, callback, &.{.{ 2, 7 }});
    try testing.expect_anchors(@This(), .zig, callback_type, &.{.{ 2, 7 }});
    try testing.expect_anchors(@This(), .zig, outnumbered, &.{.{ 3, 7 }});
    try testing.expect_quiet(@This(), .zig, mirror);
}

test "a table of integer constants beside one prototype is a header mirror" {
    const prototype = "extern \"c\" fn kevent() c_int;\n";

    const table = prototype ++
        "const EVFILT_BUF: i32 = -1;\nconst Code = enum(u32) { ERR_A = 1, ERR_B = 2 };\n" ++
        "const CODE01 = 1;\nconst CODE02 = 2;\nconst CODE03 = 3;\nconst CODE04 = 4;\n" ++
        "const CODE05 = 5;\nconst CODE06 = 6;\nconst CODE07 = 7;\nconst CODE08 = 8;\n" ++
        "const CODE09 = 9;\nconst CODE10 = 10;\nconst CODE11 = 11;\nconst CODE12 = 12;\n" ++
        "const CODE13 = 13;\n";

    try testing.expect_quiet(@This(), .zig, table);

    const without = table[prototype.len..];
    const shorter = table[0 .. table.len - "const CODE13 = 13;\n".len];

    try testing.expect_anchors(@This(), .zig, without, &.{ .{ 1, 7 }, .{ 2, 26 }, .{ 2, 37 } });
    try testing.expect_anchors(@This(), .zig, shorter, &.{ .{ 2, 7 }, .{ 3, 26 }, .{ 3, 37 } });
}

test "a rust pattern that names a const is judged at the const alone" {
    const source =
        \\use std::ptr;
        \\
        \\const buf_max: u32 = 3;
        \\
        \\pub fn one(x: Option<u32>) -> u32 {
        \\    match x {
        \\        Some(buf_max) => 1,
        \\        Some(ptr) => ptr,
        \\        None => 2,
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 3, 7 }, .{ 8, 14 } });
}

test "a rust raw identifier is judged by the name after its prefix" {
    const source =
        \\pub struct Held {
        \\    pub r#ref: u32,
        \\    pub r#u8: u32,
        \\    pub r#type: u32,
        \\    pub r#in: u32,
        \\}
        \\
        \\pub fn first(r#buf: u32) -> u32 {
        \\    r#buf
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 2, 9 }, .{ 3, 9 }, .{ 8, 14 } });
}

test "TIGER-1468 a go method that a standard interface fixes keeps its abbreviations" {
    const source =
        \\package p
        \\
        \\type held struct{}
        \\
        \\func (value held) Len() int { return 0 }
        \\
        \\type sized interface {
        \\    Len() int
        \\}
        \\
        \\type other struct{}
        \\
        \\func (value other) Len(limit int) int { return limit }
        \\
        \\func Len() int { return 0 }
        \\
    ;

    try testing.expect_anchors(@This(), .go, source, &.{
        .{ 13, 20 },
        .{ 15, 6 },
    });
}

test "TIGER-1904 the abbreviations in the names that a base class declares are quiet" {
    const python =
        \\from html.parser import HTMLParser
        \\from typing import override
        \\
        \\
        \\class Reader(HTMLParser):
        \\    @override
        \\    def handle_starttag(self, tag, attrs):
        \\        buf = attrs
        \\        return buf
        \\
        \\    @override
        \\    def get_attr(self, attrs, /, *vals):
        \\        return attrs, vals
        \\
        \\    def handle_endtag(self, tag, attrs):
        \\        return tag, attrs
        \\
    ;

    const typescript =
        \\class Child extends Base {
        \\    override onAttr = (attrs: string): string => attrs;
        \\
        \\    override getElem(attrs: string): string {
        \\        return attrs;
        \\    }
        \\
        \\    getAttr(): void {}
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .python, python, &.{
        .{ 8, 9 },
        .{ 12, 24 },
        .{ 12, 35 },
        .{ 15, 34 },
    });

    try testing.expect_anchors(@This(), .typescript, typescript, &.{
        .{ 2, 24 },
        .{ 4, 22 },
        .{ 8, 5 },
    });
}

test "TIGER-1904 one marked definition exempts a long run of overloads" {
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    try source.appendSlice(gpa, "from typing import overload, override\n\n\nclass Child(Base):\n");

    for (0..80) |_| {
        try source.appendSlice(gpa, "    @overload\n    def run(self, attrs): ...\n");
    }

    var unmarked = try testing.analyze(@This(), .python, source.items);
    defer unmarked.deinit();

    try std.testing.expect(unmarked.count() > 0);

    try source.appendSlice(gpa, "    @override\n    def run(self, attrs):\n        return attrs\n");
    try testing.expect_quiet(@This(), .python, source.items);
}
