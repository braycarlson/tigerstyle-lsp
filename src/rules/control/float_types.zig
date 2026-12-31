const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const rust_types = @import("../rust_types.zig");
const value_places = @import("value_places.zig");
const Context = @import("../context.zig");
const Span = scylla.Span;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const scan = scylla.scan;
pub const Name = struct { index: u32, macro: ?u32 };
pub const Site = struct { macro: ?u32, range: TokenRange };

pub const Spelled = struct {
    admits: bool,
    bindings: [binding_count_max]u32,
    count: u32,

    pub const any: Spelled = .{ .admits = true, .bindings = undefined, .count = 0 };
    pub const nothing: Spelled = .{ .admits = false, .bindings = undefined, .count = 0 };

    pub fn slice(spelled: *const Spelled) []const u32 {
        assert(spelled.count <= binding_count_max);

        return spelled.bindings[0..spelled.count];
    }

    fn push(spelled: *Spelled, binding: u32) void {
        assert(binding < std.math.maxInt(u32));
        assert(spelled.count <= binding_count_max);

        if (spelled.count == binding_count_max) {
            spelled.admits = true;

            return;
        }

        spelled.bindings[spelled.count] = binding;
        spelled.count += 1;
    }

    fn push_named(spelled: *Spelled, context: *const Context, name: Name) void {
        assert(name.index < context.tokens.len);
        assert(context.tokens[name.index].kind == .identifier);

        const declared = binding_named(context, name);
        const is_imported = if (declared) |binding|
            context.front.bindings().at(binding).class == .import
        else
            true;

        if (!is_imported) {
            spelled.push(declared.?);

            return;
        }

        if (names_an_open_type(context, context.text(context.tokens[name.index]))) {
            spelled.admits = true;
        }
    }
};

const Atom = struct {
    next: u32,
    whole: bool,
};

pub const pointer_marks = [_][]const u8{ "&", "&&", "*", "**", "?", "^", "~" };

pub const pointer_words = [_][]const u8{
    "allowzero",
    "comptime",
    "const",
    "distinct",
    "mut",
    "readonly",
    "volatile",
};

pub const python_transparent_types = [_][]const u8{ "Annotated", "Final", "Optional" };

pub const rust_transparent_types = [_][]const u8{
    "Arc",
    "Box",
    "Cell",
    "Cow",
    "ManuallyDrop",
    "Option",
    "Rc",
    "Ref",
    "RefCell",
    "RefMut",
    "Result",
};

pub const script_float_arrays = [_][]const u8{
    "Float16Array",
    "Float32Array",
    "Float64Array",
};

pub const typescript_transparent_types = [_][]const u8{
    "Awaited",
    "NonNullable",
    "Partial",
    "Promise",
    "PromiseLike",
    "Readonly",
    "Required",
};

const arrow_marker = "=>";
const binding_count_max: u32 = 16;
const cgo_float_name = "double";

const float_type_names = [_][]const u8{
    "Decimal",
    "c_longdouble",
    "complex",
    "complex128",
    "complex32",
    "complex64",
    "comptime_float",
    "float",
    "float32",
    "float64",
    "quaternion128",
    "quaternion256",
    "quaternion64",
};

const float_widths = [_][]const u8{
    "128",
    "16",
    "16be",
    "16le",
    "32",
    "32be",
    "32le",
    "64",
    "64be",
    "64le",
    "80",
};

const go_open_names = [_][]const u8{"any"};
const odin_optional_type = "Maybe";
const open_keywords = [_][]const u8{ "anytype", "impl", "interface" };
const python_new_type = "NewType";
const python_open_names = [_][]const u8{ "Any", "object" };
const python_type_variable = "TypeVar";
const python_union_type = "Union";
const string_length_max: u32 = 256;
const suffix_count_max: u32 = 32;
const type_token_count_max: u32 = 64;
const typescript_open_names = [_][]const u8{ "any", "number", "unknown" };
const typescript_suffixes = [_][]const u8{ ".", "<", "[" };
const typescript_type_prefixes = [_][]const u8{ "keyof", "readonly", "typeof", "unique" };
const zig_type_of = "@TypeOf";

pub fn binding_named(context: *const Context, name: Name) ?u32 {
    assert(name.index < context.tokens.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const span = context.tokens[name.index].span();

    if (name.macro) |macro| {
        assert(context.front.language == .rust);

        return rust_types.binding_in_macro(context, &.{ .macro = macro, .name = span });
    }

    const bindings = context.front.bindings();
    const found = bindings.reference_bound_named(span) orelse return null;

    return bindings.reference_at(found).resolution.bound;
}

pub fn mentioned_in(context: *const Context, site: Site) Spelled {
    assert(site.range.start <= site.range.end);
    assert(site.range.end <= context.tokens.len);

    var cursor = site.range.start;
    var in_a_length = false;
    var spelled: Spelled = .nothing;

    for (0..type_token_count_max) |_| {
        if (cursor >= site.range.end) return spelled;

        const token = context.tokens[cursor];

        if (context.front.language == .rust) {
            if (token.is_punctuation(.semicolon)) in_a_length = true;
            if (token.is_punctuation(.bracket_close)) in_a_length = false;
            if (std.mem.eql(u8, context.text(token), "'")) cursor += 1;
        }

        const skips = spells_a_length(context, cursor, site.range) or
            spells_the_fields(context, cursor, site.range);

        if (skips) {
            cursor = value_places.past_group(context, cursor);

            continue;
        }

        if (token.kind == .string) push_quoted(&spelled, context, token);

        const reads = token.kind == .identifier and !in_a_length;
        if (reads) spelled.push_named(context, .{ .index = cursor, .macro = site.macro });

        const admits = opens_a_type(context, token) or
            scan.word_in(&script_float_arrays, context.text(token));

        if (admits) spelled.admits = true;

        cursor += 1;
    }

    spelled.admits = true;

    return spelled;
}

pub fn names_a_float(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (scan.word_in(&float_type_names, text)) return true;
    if (!std.mem.startsWith(u8, text, "f")) return false;
    return scan.word_in(&float_widths, text[1..]);
}

pub fn path_last(context: *const Context, bounds: struct { end: u32, start: u32 }) u32 {
    assert(bounds.start < bounds.end);
    assert(bounds.end <= context.tokens.len);

    var last = bounds.start;

    for (0..type_token_count_max) |_| {
        const mark = context.significant_after(last) orelse return last;
        if (mark >= bounds.end) return last;

        const token = context.tokens[mark];
        const joins = token.is_punctuation(.dot) or context.is_path_separator(token);
        if (!joins) return last;

        const following = context.significant_after(mark) orelse return last;
        if (following >= bounds.end) return last;
        if (context.tokens[following].kind != .identifier) return last;

        last = following;
    }

    assert(last >= bounds.start);

    return last;
}

pub fn payload_start(context: *const Context, range: TokenRange) u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    if (context.front.language != .zig) return range.start;

    var cursor = range.start;
    var start = range.start;

    for (0..type_token_count_max) |_| {
        if (cursor >= range.end) return start;

        const token = context.tokens[cursor];
        if (token.is_punctuation(.bang)) start = cursor + 1;

        const opens = token.opens_a_group_or_block();
        const partner = if (opens) context.pairs.partner_of(cursor) else null;

        cursor = (partner orelse cursor) + 1;
    }

    assert(start >= range.start);

    return start;
}

pub fn read(context: *const Context, site: Site) Spelled {
    assert(site.range.start <= site.range.end);
    assert(site.range.end <= context.tokens.len);

    return switch (context.front.language) {
        .css, .javascript, .markup => .nothing,
        .go, .odin, .rust, .zig => read_value(context, site),
        .python => read_python(context, site),
        .typescript => read_typescript(context, site),
    };
}

fn angle_end(context: *const Context, bounds: struct { end: u32, open: u32 }) ?u32 {
    assert(bounds.open < bounds.end);
    assert(bounds.end <= context.tokens.len);

    var depth: u32 = 0;

    for (context.tokens[bounds.open..bounds.end], bounds.open..) |token, position| {
        const text = context.text(token);

        if (std.mem.eql(u8, text, "<")) depth += 1;
        if (std.mem.eql(u8, text, ">")) depth -|= 1;
        if (std.mem.eql(u8, text, ">>")) depth -|= 2;

        if (depth > 0) continue;

        const after: u32 = @intCast(position + 1);

        assert(after > bounds.open);

        return after;
    }

    return null;
}

fn names_an_open_type(context: *const Context, text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= context.source.len);

    return switch (context.front.language) {
        .css, .javascript, .markup => false,
        .go => names_a_float(text) or
            std.mem.eql(u8, text, cgo_float_name) or
            scan.word_in(&go_open_names, text),
        .odin => names_a_float(text) or scan.word_in(&go_open_names, text),
        .python => names_a_float(text) or scan.word_in(&python_open_names, text),
        .rust => names_a_float(text),
        .typescript => scan.word_in(&typescript_open_names, text),
        .zig => names_a_float(text) or std.mem.eql(u8, text, zig_type_of),
    };
}

fn opens_a_type(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    return switch (context.front.language) {
        .css, .javascript, .markup, .python, .typescript => false,
        .go, .rust, .zig => token.kind == .keyword and
            scan.word_in(&open_keywords, context.text(token)),
        .odin => std.mem.eql(u8, context.text(token), "$"),
    };
}

fn push_quoted(spelled: *Spelled, context: *const Context, token: Token) void {
    assert(token.kind == .string);
    assert(token.end() <= context.source.len);

    if (context.front.language != .python) return;

    const text = context.text(token);

    if (text.len > string_length_max) {
        spelled.admits = true;

        return;
    }

    var start: u32 = 0;

    for (0..text.len + 1) |position| {
        const ends = position == text.len or
            (!std.ascii.isAlphanumeric(text[position]) and text[position] != '_');

        if (!ends) continue;

        const end: u32 = @intCast(position);
        const word = text[start..end];

        if (word.len > 0) {
            const span: Span = .{ .length = end - start, .offset = token.offset + start };
            const bindings = context.front.bindings();

            if (bindings.reference_bound_named(span)) |found| {
                spelled.push(bindings.reference_at(found).resolution.bound);
            } else {
                if (names_an_open_type(context, word)) spelled.admits = true;
            }
        }

        start = end + 1;
    }
}

fn read_python(context: *const Context, site: Site) Spelled {
    assert(context.front.language == .python);
    assert(site.range.end <= context.tokens.len);

    const range = site.range;
    var cursor = range.start;
    var spelled: Spelled = .nothing;

    for (0..type_token_count_max) |_| {
        if (cursor >= range.end) return spelled;

        const token = context.tokens[cursor];
        if (token.kind == .string) push_quoted(&spelled, context, token);

        if (token.kind == .identifier) {
            const last = path_last(context, .{ .end = range.end, .start = cursor });
            const head = context.text(context.tokens[last]);

            if (std.mem.eql(u8, head, python_type_variable)) {
                return read_python_variable(context, .{ .end = range.end, .start = last + 1 });
            }

            const descends = std.mem.eql(u8, head, python_new_type) or
                std.mem.eql(u8, head, python_union_type) or
                scan.word_in(&python_transparent_types, head);

            spelled.push_named(context, .{ .index = last, .macro = site.macro });

            const name: TokenRange = .{ .end = range.end, .start = last };

            cursor = if (descends) last + 1 else past_subscript(context, name);

            continue;
        }

        cursor += 1;
    }

    spelled.admits = true;

    return spelled;
}

fn past_subscript(context: *const Context, name: TokenRange) u32 {
    assert(name.start < name.end);
    assert(name.end <= context.tokens.len);

    const after = name.start + 1;
    if (after >= name.end) return after;
    if (!context.tokens[after].opens_a_group()) return after;

    const close = context.pairs.partner_of(after) orelse after;

    assert(close >= after);

    return close + 1;
}

fn read_python_variable(context: *const Context, range: TokenRange) Spelled {
    assert(context.front.language == .python);
    assert(range.end <= context.tokens.len);

    var constrained = false;

    for (range.start..@min(range.end, range.start + type_token_count_max)) |position| {
        const token = context.tokens[position];

        if (token.is_punctuation(.comma)) constrained = true;
        if (token.kind != .identifier) continue;
        if (names_an_open_type(context, context.text(token))) return .any;
    }

    return if (constrained) .nothing else .any;
}

fn read_typescript(context: *const Context, site: Site) Spelled {
    assert(context.front.language == .typescript);
    assert(site.range.end <= context.tokens.len);

    const range = site.range;
    var cursor = range.start;
    var joined = true;
    var spelled: Spelled = .nothing;

    for (0..type_token_count_max) |_| {
        if (cursor >= range.end) return spelled;

        const token = context.tokens[cursor];
        const text = context.text(token);
        const joins = std.mem.eql(u8, text, "|") or std.mem.eql(u8, text, "&");
        if (joins) joined = true;

        const steps_over = joins or
            !Token.is_significant(token.kind) or
            token.is_punctuation(.paren_close);

        if (steps_over) {
            cursor += 1;

            continue;
        }

        if (!joined) return spelled;

        const unwraps = scan.word_in(&typescript_transparent_types, text) and
            cursor + 1 < range.end and
            std.mem.eql(u8, context.text(context.tokens[cursor + 1]), "<");

        if (unwraps) {
            cursor += 2;

            continue;
        }

        if (token.is_punctuation(.paren_open)) {
            const close = context.pairs.partner_of(cursor) orelse return spelled;
            const follower = context.significant_after(close) orelse close;
            const calls = std.mem.eql(u8, context.text(context.tokens[follower]), arrow_marker);
            if (calls) return spelled;

            const indexed = context.tokens[follower].is_punctuation(.bracket_open);

            joined = !indexed;
            cursor = if (indexed) close + 1 else cursor + 1;

            continue;
        }

        const atom = typescript_atom(context, .{
            .end = range.end,
            .start = cursor,
        }) orelse return spelled;

        const named = atom.whole and token.kind == .identifier;

        if (named) spelled.push_named(context, .{ .index = cursor, .macro = site.macro });

        cursor = atom.next;
        joined = false;
    }

    spelled.admits = true;

    return spelled;
}

fn read_value(context: *const Context, site: Site) Spelled {
    assert(site.range.start <= site.range.end);
    assert(site.range.end <= context.tokens.len);

    const range = site.range;
    var cursor = payload_start(context, range);
    var spelled: Spelled = .nothing;

    for (0..type_token_count_max) |_| {
        if (cursor >= range.end) return spelled;

        const token = context.tokens[cursor];
        const text = context.text(token);
        if (opens_a_type(context, token)) return .any;

        if (token.kind == .identifier) {
            const last = path_last(context, .{ .end = range.end, .start = cursor });

            if (wraps_a_type(context, .{ .end = range.end, .name = last })) {
                cursor = last + 2;

                continue;
            }

            spelled.push_named(context, .{ .index = cursor, .macro = site.macro });

            if (last != cursor) {
                spelled.push_named(context, .{ .index = last, .macro = site.macro });
            }

            return spelled;
        }

        if (std.mem.eql(u8, text, "'")) {
            cursor += 2;

            continue;
        }

        if (token.is_keyword(.branch)) return mentioned_in(context, site);

        const steps_over = !Token.is_significant(token.kind) or
            scan.word_in(&pointer_marks, text) or
            scan.word_in(&pointer_words, text);

        if (!steps_over) return spelled;

        cursor += 1;
    }

    return .any;
}

fn spells_a_length(context: *const Context, index: u32, range: TokenRange) bool {
    assert(index < range.end);
    assert(range.end <= context.tokens.len);

    switch (context.front.language) {
        .css, .javascript, .markup, .python, .rust, .typescript => return false,
        .go, .odin, .zig => {},
    }

    if (!context.tokens[index].is_punctuation(.bracket_open)) return false;
    if (index == range.start) return true;
    if (context.front.language == .zig) return true;

    const previous = context.tokens[index - 1];
    if (previous.kind == .identifier) return false;

    return !std.mem.eql(u8, context.text(previous), "map");
}

fn spells_the_fields(context: *const Context, index: u32, range: TokenRange) bool {
    assert(index < range.end);
    assert(range.end <= context.tokens.len);

    if (context.tokens[index].kind != .block_start) return false;
    if (context.front.language != .typescript) return true;
    if (value_places.trimmed(context, range).start != index) return true;
    return value_places.past_group(context, index) < value_places.trimmed(context, range).end;
}

fn typescript_atom(context: *const Context, bounds: struct { end: u32, start: u32 }) ?Atom {
    assert(bounds.start < bounds.end);
    assert(context.front.language == .typescript);

    var cursor = bounds.start;
    var prefixed = false;

    for (0..typescript_type_prefixes.len) |_| {
        if (cursor >= bounds.end) return null;
        if (!scan.word_in(&typescript_type_prefixes, context.text(context.tokens[cursor]))) break;

        prefixed = true;
        cursor += 1;
    }

    if (cursor >= bounds.end) return null;

    const head = context.tokens[cursor];
    const after = if (head.opens_a_group_or_block())
        context.pairs.partner_of(cursor) orelse return null
    else
        cursor;

    const next = typescript_suffixes_end(context, .{
        .end = bounds.end,
        .start = after + 1,
    }) orelse return null;

    return .{ .next = next, .whole = !prefixed and next == cursor + 1 };
}

fn typescript_suffixes_end(context: *const Context, bounds: struct { end: u32, start: u32 }) ?u32 {
    assert(bounds.start <= bounds.end);
    assert(bounds.end <= context.tokens.len);

    var cursor = bounds.start;

    for (0..suffix_count_max) |_| {
        const follows = cursor < bounds.end and
            scan.word_in(&typescript_suffixes, context.text(context.tokens[cursor]));

        if (!follows) {
            assert(cursor >= bounds.start);

            return cursor;
        }

        cursor = switch (context.text(context.tokens[cursor])[0]) {
            '.' => @min(cursor + 2, bounds.end),
            '[' => (context.pairs.partner_of(cursor) orelse return null) + 1,
            else => angle_end(context, .{ .end = bounds.end, .open = cursor }) orelse return null,
        };
    }

    return null;
}

fn wraps_a_type(context: *const Context, bounds: struct { end: u32, name: u32 }) bool {
    assert(bounds.name < bounds.end);
    assert(bounds.end <= context.tokens.len);

    if (bounds.name + 1 >= bounds.end) return false;

    const text = context.text(context.tokens[bounds.name]);
    const opener = context.tokens[bounds.name + 1];

    return switch (context.front.language) {
        .css, .go, .javascript, .markup, .python, .typescript, .zig => false,
        .odin => std.mem.eql(u8, text, odin_optional_type) and
            opener.is_punctuation(.paren_open),
        .rust => std.mem.eql(u8, context.text(opener), "<") and
            scan.word_in(&rust_transparent_types, text),
    };
}
