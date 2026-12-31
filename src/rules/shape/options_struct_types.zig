const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("../naming.zig");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const Context = @import("../context.zig");
const Function = scylla.View.Function;
const Language = scylla.Language;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

pub const TypeAliases = struct {
    count: u32,
    entries: [alias_count_max]Entry,
    state: State,
    typing_count: u32,
    typing_names: [typing_count_max]TypingName,

    const Entry = struct {
        name: []const u8,
        owner: u32,
        target: Span,
    };

    const Found = struct {
        owner: u32,
        target: Span,
    };

    const TypingName = struct {
        local: []const u8,
        original: ?[]const u8,
    };

    const State = enum {
        built,
        unbuilt,
    };

    const file_owner: u32 = std.math.maxInt(u32);

    pub const unbuilt: TypeAliases = .{
        .count = 0,
        .entries = undefined,
        .state = .unbuilt,
        .typing_count = 0,
        .typing_names = undefined,
    };

    pub fn ensure_built(aliases: *TypeAliases, context: *const Context) void {
        assert(context.source.len <= std.math.maxInt(u32));

        if (aliases.state == .built) return;

        aliases.state = .built;
        aliases.count = 0;
        aliases.typing_count = 0;

        switch (context.front.language) {
            .go => aliases.collect_go(context),
            .odin => aliases.collect_odin(context),
            .python => aliases.collect_python(context),
            .rust => aliases.collect_rust(context),
            .typescript => aliases.collect_typescript(context),
            .zig => aliases.collect_zig(context),
            .css, .javascript, .markup => {},
        }

        assert(aliases.count <= alias_count_max);
    }

    fn add(aliases: *TypeAliases, name: []const u8, owner: u32, target: Span) void {
        assert(name.len > 0);
        assert(target.length > 0);
        assert(owner != 0);

        if (aliases.count >= alias_count_max) return;

        aliases.entries[aliases.count] = .{ .name = name, .owner = owner, .target = target };
        aliases.count += 1;
    }

    fn collect_zig(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .zig);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const node = declarations.next() orelse break;
            const declaration = node.as_declaration() orelse continue;
            if (!declaration.is_constant()) continue;

            const parent = node.parent() orelse continue;

            const owner: u32 = switch (parent.category()) {
                .file => file_owner,
                .@"struct" => parent.index(),
                else => continue,
            };

            const name_position = declaration.name_token() orelse continue;
            const value = declaration.value() orelse continue;
            if (!zig_value_is_type_alias(value)) continue;
            if (zig_declares_a_container(context, value)) continue;

            const name = context.front_text(name_position);
            if (name.len == 0) continue;

            aliases.add(name, owner, value.span());
        }
    }

    fn collect_rust(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .rust);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const node = declarations.next() orelse break;

            switch (node.rust.kind()) {
                .assoc_type, .impl_item_type, .item_type => {},
                else => continue,
            }

            if (node.rust.child_first_of(.generics) != null) continue;

            const equal = node.rust.token_first(.equal) orelse continue;
            const ident = node.rust.child_first_of(.ident) orelse continue;
            if (ident.span().end() > context.front_token(equal).offset) continue;

            const name = context.span_text(ident.span());
            if (name.len == 0) continue;

            const target = rust_span_after_equal(context, node, equal) orelse continue;
            const owner = rust_alias_owner(node);

            aliases.add(name, owner, target);
        }
    }

    fn collect_go(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .go);

        var structs = context.views(.@"struct");

        for (0..structs.remaining) |_| {
            const node = structs.next() orelse break;
            if (node.go.kind() != .type_spec) continue;
            if (node.go.token_first(.equal) == null) continue;

            const specification = node.go.as_specification() orelse continue;
            const target = specification.type_spelled() orelse continue;
            const ident = node.go.child_first_of(.ident) orelse continue;
            const name = context.span_text(ident.span());
            if (name.len == 0) continue;
            if (go_type_specification_has_parameters(node, target.span().offset)) continue;

            aliases.add(name, file_owner, target.span());
        }
    }

    fn collect_odin(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .odin);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const node = declarations.next() orelse break;
            const declaration = node.as_declaration() orelse continue;
            if (!declaration.is_constant()) continue;

            const parent = node.parent() orelse continue;
            if (parent.category() != .file) continue;

            const name_position = declaration.name_token() orelse continue;
            const value = declaration.value() orelse continue;
            if (!odin_value_is_type_alias(context, value)) continue;

            const target = odin_alias_target(context, &.{ .declaration = node, .value = value });

            aliases.add(context.front_text(name_position), file_owner, target);
        }
    }

    fn collect_typescript(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .typescript);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const node = declarations.next() orelse break;
            if (node.javascript.kind() != .type_alias_declaration) continue;
            if (node.javascript.child_first_of(.type_parameters) != null) continue;

            const ident = node.javascript.child_first_of(.type_identifier) orelse continue;
            const target = typescript_alias_rhs(node) orelse continue;
            const name = context.span_text(ident.span());
            if (name.len == 0) continue;

            aliases.add(name, typescript_alias_owner(node), target.span());
        }
    }

    fn collect_python(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .python);

        aliases.collect_python_typing(context);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const node = declarations.next() orelse break;
            const owner = python_alias_owner(node) orelse continue;

            switch (node.python.kind()) {
                .type_alias => aliases.record_python_type_alias(context, node, owner),
                .ann_assign => aliases.record_python_ann_alias(context, node, owner),
                .assign => aliases.record_python_assign_alias(context, node, owner),
                else => {},
            }
        }
    }

    fn collect_python_typing(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .python);
        assert(aliases.typing_count == 0);

        for (context.front.facts()) |fact| {
            if (fact.kind != .import_named) continue;
            if (fact.placement != .module) continue;
            if (fact.local.length == 0) continue;
            if (aliases.typing_count == typing_count_max) return;

            const specifier = scan.trim_ascii(context.span_text(fact.specifier));
            if (!scan.word_in(&naming.python_typing_modules, specifier)) continue;

            const is_module = fact.remote.offset == fact.specifier.offset;
            const remote = scan.trim_ascii(context.span_text(fact.remote));

            aliases.typing_names[aliases.typing_count] = .{
                .local = context.span_text(fact.local),
                .original = if (is_module) null else remote,
            };

            aliases.typing_count += 1;
        }
    }

    fn names_typing(aliases: *const TypeAliases, word: []const u8) bool {
        assert(aliases.typing_count <= typing_count_max);
        assert(word.len > 0);

        for (aliases.typing_names[0..aliases.typing_count]) |held| {
            if (held.original != null) continue;
            if (std.mem.eql(u8, held.local, word)) return true;
        }

        return scan.word_in(&naming.python_typing_modules, word);
    }

    fn typing_original(aliases: *const TypeAliases, word: []const u8) ?[]const u8 {
        assert(aliases.typing_count <= typing_count_max);
        assert(word.len > 0);

        for (aliases.typing_names[0..aliases.typing_count]) |held| {
            const original = held.original orelse continue;
            if (std.mem.eql(u8, held.local, original)) continue;
            if (std.mem.eql(u8, held.local, word)) return original;
        }

        return null;
    }

    fn record_python_type_alias(
        aliases: *TypeAliases,
        context: *const Context,
        node: View,
        owner: u32,
    ) void {
        assert(node == .python);
        assert(node.python.kind() == .type_alias);
        assert(owner == file_owner or owner < context.front.node_count());

        if (node.python.child_first_of(.type_params) != null) return;

        const name_node = node.python.child_first_of(.name_node) orelse return;
        const equal = node.python.token_first(.equal) orelse return;
        const target = python_child_after(node, equal) orelse return;
        const name = context.span_text(name_node.span());
        if (name.len == 0) return;

        aliases.add(name, owner, target.span());
    }

    fn record_python_ann_alias(
        aliases: *TypeAliases,
        context: *const Context,
        node: View,
        owner: u32,
    ) void {
        assert(node == .python);
        assert(node.python.kind() == .ann_assign);
        assert(owner == file_owner or owner < context.front.node_count());

        const assign = node.python.as_assign() orelse return;
        const annotation = assign.annotation() orelse return;
        const ann_text = scan.trim_ascii(context.span_text(annotation.span()));
        if (!aliases.spells_type_alias(ann_text)) return;

        const value = assign.value() orelse return;
        const target = node.python.child_first() orelse return;
        if (target.kind() != .name_node) return;

        const name = context.span_text(target.span());
        if (name.len == 0) return;

        aliases.add(name, owner, value.span());
    }

    fn spells_type_alias(aliases: *const TypeAliases, annotation: []const u8) bool {
        assert(annotation.len <= std.math.maxInt(u32));
        assert(type_alias_word.len > 0);

        if (annotation.len == 0) return false;

        const dot = std.mem.findScalarLast(u8, annotation, '.') orelse {
            const original = aliases.typing_original(annotation) orelse annotation;

            return std.mem.eql(u8, original, type_alias_word);
        };

        if (dot == 0) return false;
        if (!std.mem.eql(u8, annotation[dot + 1 ..], type_alias_word)) return false;
        return aliases.names_typing(annotation[0..dot]);
    }

    fn record_python_assign_alias(
        aliases: *TypeAliases,
        context: *const Context,
        node: View,
        owner: u32,
    ) void {
        assert(node == .python);
        assert(node.python.kind() == .assign);
        assert(owner == file_owner or owner < context.front.node_count());

        const assign = node.python.as_assign() orelse return;
        const value = assign.value() orelse return;
        if (!python_value_is_type_expression(value)) return;

        var children = node.children();
        const first = children.next() orelse return;
        if (first.python.kind() != .name_node) return;

        const second = children.next() orelse return;
        if (second.index() != value.index()) return;
        if (children.next() != null) return;

        const name = context.span_text(first.span());
        if (name.len == 0) return;

        aliases.add(name, owner, value.span());
    }

    fn lookup(
        aliases: *const TypeAliases,
        function: View,
        name: []const u8,
    ) ?Found {
        assert(aliases.state == .built);
        assert(name.len > 0);
        assert(function.index() < function.node_count());

        var ancestors = function.ancestors();

        for (0..ancestors.remaining) |_| {
            const ancestor = ancestors.next() orelse break;

            if (aliases.find_in_owner(ancestor.index(), name)) |found| return found;
        }

        return aliases.find_in_owner(file_owner, name);
    }

    fn find_in_owner(aliases: *const TypeAliases, owner: u32, name: []const u8) ?Found {
        assert(aliases.count <= alias_count_max);
        assert(name.len > 0);

        for (aliases.entries[0..aliases.count]) |*entry| {
            if (entry.owner != owner) continue;
            if (!std.mem.eql(u8, entry.name, name)) continue;

            return .{ .owner = owner, .target = entry.target };
        }

        return null;
    }
};

pub const Canonical = struct {
    buffer: [canonical_bytes_max]u8,
    length: u32,

    pub fn slice(canonical: *const Canonical) []const u8 {
        assert(canonical.length <= canonical_bytes_max);

        return canonical.buffer[0..canonical.length];
    }
};

const BuiltinAlias = struct {
    builtin: []const u8,
    spelled: []const u8,
};

const ExpandState = struct {
    in_quote: u8,
    literal_depth: u32,
    position: usize,
    written: u32,
};

const alias_count_max: u32 = 256;
const canonical_bytes_max: u32 = 512;
const canonical_passes_max: u32 = 8;
const container_mark = '#';
const type_alias_word = "TypeAlias";
const typing_count_max: u32 = 64;
const union_arms_max: u32 = 32;
const zig_container_words = [_][]const u8{ "enum", "opaque", "struct", "union" };
const zig_this_builtin = "@This";

const python_builtin_aliases = [_]BuiltinAlias{
    .{ .builtin = "dict", .spelled = "Dict" },
    .{ .builtin = "frozenset", .spelled = "FrozenSet" },
    .{ .builtin = "list", .spelled = "List" },
    .{ .builtin = "set", .spelled = "Set" },
    .{ .builtin = "tuple", .spelled = "Tuple" },
    .{ .builtin = "type", .spelled = "Type" },
};

const python_typing_builtins = [_][]const u8{
    "Any",
    "Callable",
    "Dict",
    "FrozenSet",
    "Iterable",
    "Iterator",
    "List",
    "Mapping",
    "Optional",
    "Sequence",
    "Set",
    "Tuple",
    "Type",
    "Union",
};

const odin_non_alias_openers = [_][]const u8{
    "bit_field",
    "bit_set",
    "distinct",
    "enum",
    "proc",
    "struct",
    "union",
};

pub fn types_match(
    context: *const Context,
    aliases: *TypeAliases,
    function: Function,
    options: struct { left: Span, right: Span },
) bool {
    assert(options.left.end() <= context.source.len);
    assert(options.right.end() <= context.source.len);
    assert(function.view.index() < context.front.node_count());

    if (shape.spelled_alike(context, .{ .left = options.left, .right = options.right })) {
        return true;
    }

    aliases.ensure_built(context);

    var left_out: Canonical = undefined;
    var right_out: Canonical = undefined;
    const left_ok = canonicalize(context, aliases, function, options.left, &left_out);
    const right_ok = canonicalize(context, aliases, function, options.right, &right_out);
    if (!left_ok) return false;
    if (!right_ok) return false;

    return std.mem.eql(u8, left_out.slice(), right_out.slice());
}

pub fn display_type(
    context: *const Context,
    aliases: *TypeAliases,
    function: Function,
    options: struct { left: Span, right: Span },
    out: *Canonical,
) []const u8 {
    assert(options.left.end() <= context.source.len);
    assert(options.right.end() <= context.source.len);
    assert(function.view.index() < context.front.node_count());

    if (shape.spelled_alike(context, .{ .left = options.left, .right = options.right })) {
        return context.span_text(options.left);
    }

    aliases.ensure_built(context);

    if (canonicalize(context, aliases, function, options.left, out)) {
        const canonical = out.slice();
        const is_marked = context.front.language == .zig and
            std.mem.findScalar(u8, canonical, container_mark) != null;

        if (is_marked) return context.span_text(options.left);
        if (canonical.len > 0) return canonical;
    }

    return context.span_text(options.left);
}

fn canonicalize(
    context: *const Context,
    aliases: *const TypeAliases,
    function: Function,
    span: Span,
    out: *Canonical,
) bool {
    assert(span.end() <= context.source.len);
    assert(aliases.state == .built);
    assert(function.view.index() < context.front.node_count());

    var buffer_a: [canonical_bytes_max]u8 = undefined;
    var buffer_b: [canonical_bytes_max]u8 = undefined;
    const container = if (function.view.ancestor_of(.@"struct")) |held|
        held.index()
    else
        TypeAliases.file_owner;

    var length = compact_spell(
        context,
        .{ .container = container, .span = span },
        &buffer_a,
    ) orelse return false;
    var current: []u8 = buffer_a[0..length];
    var scratch: []u8 = &buffer_b;

    for (0..canonical_passes_max) |_| {
        const length_next = normalize_pass(
            context,
            aliases,
            function,
            current,
            scratch,
        ) orelse return false;

        const next = scratch[0..length_next];
        const unchanged = std.mem.eql(u8, current, next);
        const full_previous = if (current.ptr == &buffer_a) buffer_a[0..] else buffer_b[0..];
        current = next;
        scratch = full_previous;
        length = length_next;

        if (unchanged) break;
    }

    @memcpy(out.buffer[0..length], current);
    out.length = length;

    return true;
}

fn normalize_pass(
    context: *const Context,
    aliases: *const TypeAliases,
    function: Function,
    input: []const u8,
    output: []u8,
) ?u32 {
    assert(input.len <= canonical_bytes_max);
    assert(output.len == canonical_bytes_max);
    assert(function.view.index() < context.front.node_count());

    var step_a: [canonical_bytes_max]u8 = undefined;

    const expanded_length = expand_identifiers(context, aliases, function, input, &step_a) orelse {
        return null;
    };

    var step_b: [canonical_bytes_max]u8 = undefined;
    const unwrapped = unwrap_outer_parens(step_a[0..expanded_length]);

    const normalized_length = switch (context.front.language) {
        .python => normalize_python(unwrapped, &step_b) orelse return null,
        .typescript => normalize_typescript(unwrapped, &step_b) orelse return null,
        else => copy_into(&step_b, unwrapped),
    };

    const final = unwrap_outer_parens(step_b[0..normalized_length]);

    return copy_into(output, final);
}

fn expand_identifiers(
    context: *const Context,
    aliases: *const TypeAliases,
    function: Function,
    input: []const u8,
    output: []u8,
) ?u32 {
    assert(input.len <= canonical_bytes_max);
    assert(output.len == canonical_bytes_max);
    assert(function.view.index() < context.front.node_count());

    var state: ExpandState = .{ .in_quote = 0, .literal_depth = 0, .position = 0, .written = 0 };

    for (0..canonical_bytes_max + 1) |_| {
        if (state.position >= input.len) break;
        if (!expand_step(context, aliases, function, input, output, &state)) return null;
    }

    return state.written;
}

fn expand_step(
    context: *const Context,
    aliases: *const TypeAliases,
    function: Function,
    input: []const u8,
    output: []u8,
    state: *ExpandState,
) bool {
    assert(state.position < input.len);
    assert(state.written <= output.len);
    assert(function.view.index() < context.front.node_count());

    const byte = input[state.position];

    if (state.in_quote != 0) {
        if (!push_byte(output, &state.written, byte)) return false;

        if (byte == state.in_quote) {
            const escaped = state.position > 0 and input[state.position - 1] == '\\';
            if (!escaped) state.in_quote = 0;
        }

        state.position += 1;

        return true;
    }

    const is_quote = byte == '"' or byte == '\'';

    if (is_quote) {
        if (context.front.language == .python) {
            if (state.literal_depth == 0) {
                state.position += 1;

                return true;
            }
        }

        state.in_quote = byte;
        state.position += 1;

        return push_byte(output, &state.written, byte);
    }

    if (context.front.language == .python) {
        if (state.literal_depth > 0) {
            if (byte == '[') state.literal_depth += 1;
            if (byte == ']') state.literal_depth -|= 1;
        }
    }

    if (!is_word_start(byte)) {
        state.position += 1;

        return push_byte(output, &state.written, byte);
    }

    return expand_word(context, aliases, function, input, output, state);
}

fn expand_word(
    context: *const Context,
    aliases: *const TypeAliases,
    function: Function,
    input: []const u8,
    output: []u8,
    state: *ExpandState,
) bool {
    assert(state.position < input.len);
    assert(is_word_start(input[state.position]));
    assert(function.view.index() < context.front.node_count());
    assert(output.len == canonical_bytes_max);

    const start = state.position;
    const end = scan_word_end(input, start);
    const word = input[start..end];

    state.position = end;

    const is_literal = context.front.language == .python and
        std.mem.eql(u8, word, "Literal") and
        end < input.len and input[end] == '[';

    if (is_literal) {
        state.literal_depth = 1;
    }

    const qualifies_typing = context.front.language == .python and
        aliases.names_typing(word) and
        end + 1 < input.len and input[end] == '.' and
        is_word_start(input[end + 1]);

    if (qualifies_typing) {
        const end_next = scan_word_end(input, end + 1);
        const word_next = input[end + 1 .. end_next];

        if (scan.word_in(&python_typing_builtins, word_next)) {
            state.position = end + 1;

            return true;
        }
    }

    const preceded = start > 0 and (input[start - 1] == '.' or input[start - 1] == ':');

    if (!preceded) {
        if (builtin_alias_of(context.front.language, word)) |replacement| {
            return push_slice(output, &state.written, replacement);
        }

        if (!shadows_type_parameter(context, function, word)) {
            if (aliases.lookup(function.view, word)) |found| {
                return emit_expanded_alias(context, &found, input, end, output, &state.written);
            }

            if (aliases.typing_original(word)) |original| {
                return push_slice(output, &state.written, original);
            }
        }
    }

    return push_slice(output, &state.written, word);
}

fn emit_expanded_alias(
    context: *const Context,
    found: *const TypeAliases.Found,
    input: []const u8,
    after: usize,
    output: []u8,
    written: *u32,
) bool {
    assert(found.target.end() <= context.source.len);
    assert(written.* <= output.len);

    var expanded: [canonical_bytes_max]u8 = undefined;

    const exp_length = compact_spell(
        context,
        .{ .container = found.owner, .span = found.target },
        &expanded,
    ) orelse return false;

    const exp_slice = expanded[0..exp_length];
    const needs_parens = has_top_level_bar(exp_slice) and
        (after < input.len and input[after] == '[');

    const follows = exp_slice.len > 0 and written.* > 0;

    if (follows) {
        const parted = output[written.* - 1] == ' ' and !is_word_part(exp_slice[0]);
        if (parted) written.* -= 1;
    }

    if (needs_parens) {
        if (!push_byte(output, written, '(')) return false;
    }

    if (!push_slice(output, written, exp_slice)) return false;

    if (needs_parens) {
        if (!push_byte(output, written, ')')) return false;
    }

    return true;
}

fn builtin_alias_of(language: Language, word: []const u8) ?[]const u8 {
    assert(word.len > 0);

    return switch (language) {
        .go => if (std.mem.eql(u8, word, "byte"))
            "uint8"
        else if (std.mem.eql(u8, word, "rune"))
            "int32"
        else if (std.mem.eql(u8, word, "any"))
            "interface{}"
        else
            null,
        .python => for (python_builtin_aliases) |alias| {
            if (std.mem.eql(u8, word, alias.spelled)) break alias.builtin;
        } else null,
        else => null,
    };
}

fn normalize_python(input: []const u8, output: []u8) ?u32 {
    assert(input.len <= canonical_bytes_max);
    assert(output.len == canonical_bytes_max);

    var rewritten: [canonical_bytes_max]u8 = undefined;
    const rw_length = rewrite_python_unions(input, &rewritten) orelse return null;

    return canonicalize_top_level_union(rewritten[0..rw_length], output);
}

fn rewrite_python_unions(input: []const u8, output: []u8) ?u32 {
    assert(input.len <= canonical_bytes_max);
    assert(output.len == canonical_bytes_max);

    var written: u32 = 0;
    var position: usize = 0;

    for (0..canonical_bytes_max + 1) |_| {
        if (position >= input.len) break;

        const is_optional = std.mem.startsWith(u8, input[position..], "Optional[") and
            (position == 0 or (!is_word_part(input[position - 1]) and input[position - 1] != '.'));

        if (is_optional) {
            const open = position + "Optional".len;

            if (matching_close(input, open, .{ .close_ch = ']', .open_ch = '[' })) |close| {
                const inner = input[open + 1 .. close];
                const wrap = position > 0 or close + 1 < input.len;
                const opened = !wrap or push_byte(output, &written, '(');
                if (!opened) return null;

                if (!push_slice(output, &written, inner)) return null;
                if (!push_slice(output, &written, "|None")) return null;

                const closed = !wrap or push_byte(output, &written, ')');
                if (!closed) return null;

                position = close + 1;

                continue;
            }
        }

        const is_union = std.mem.startsWith(u8, input[position..], "Union[") and
            (position == 0 or (!is_word_part(input[position - 1]) and input[position - 1] != '.'));

        if (is_union) {
            const open = position + "Union".len;

            if (matching_close(input, open, .{ .close_ch = ']', .open_ch = '[' })) |close| {
                const inner = input[open + 1 .. close];
                const wrap = position > 0 or close + 1 < input.len;
                const opened = !wrap or push_byte(output, &written, '(');
                if (!opened) return null;

                if (!push_commas_as_bars(output, &written, inner)) return null;

                const closed = !wrap or push_byte(output, &written, ')');
                if (!closed) return null;

                position = close + 1;

                continue;
            }
        }

        if (!push_byte(output, &written, input[position])) return null;

        position += 1;
    }

    return written;
}

fn push_commas_as_bars(output: []u8, written: *u32, inner: []const u8) bool {
    assert(written.* <= output.len);

    var depth: u32 = 0;

    for (inner) |byte| {
        const closes = byte == ']' or byte == ')' or byte == '>' or byte == '}';
        const opens = byte == '[' or byte == '(' or byte == '<' or byte == '{';

        if (opens) {
            depth += 1;
        } else if (closes) {
            depth -|= 1;
        } else {}

        const parts = depth == 0 and byte == ',';
        const out_byte: u8 = if (parts) '|' else byte;
        if (!push_byte(output, written, out_byte)) return false;
    }

    return true;
}

fn normalize_typescript(input: []const u8, output: []u8) ?u32 {
    assert(input.len <= canonical_bytes_max);
    assert(output.len == canonical_bytes_max);

    var array_buffer: [canonical_bytes_max]u8 = undefined;
    const array_length = rewrite_typescript_arrays(input, &array_buffer) orelse return null;
    const slice = array_buffer[0..array_length];

    if (has_top_level_arrow(slice)) return copy_into(output, slice);
    return canonicalize_top_level_union(slice, output);
}

fn rewrite_typescript_arrays(input: []const u8, output: []u8) ?u32 {
    assert(input.len <= canonical_bytes_max);
    assert(output.len == canonical_bytes_max);

    var written: u32 = 0;
    var position: usize = 0;

    for (0..canonical_bytes_max + 1) |_| {
        if (position >= input.len) break;

        const is_array = position + 1 < input.len and input[position] == '[' and
            input[position + 1] == ']';

        if (is_array) {
            if (rewritten_array_suffix(output, &written)) {
                position += 2;

                continue;
            }
        }

        if (!push_byte(output, &written, input[position])) return null;

        position += 1;
    }

    return written;
}

fn rewritten_array_suffix(output: []u8, written: *u32) bool {
    assert(written.* <= output.len);

    if (written.* == 0) return false;

    const end = written.*;
    const element_start = ts_array_element_start(output[0..end]) orelse return false;
    var prefix_start = element_start;
    var is_readonly = false;

    const follows_readonly = element_start >= "readonly ".len and
        std.mem.eql(u8, output[element_start - "readonly ".len .. element_start], "readonly ");

    if (follows_readonly) {
        const before = element_start - "readonly ".len;
        const stands_alone = before == 0 or !is_word_part(output[before - 1]);

        if (stands_alone) {
            prefix_start = @intCast(before);
            is_readonly = true;
        }
    }

    const element = unwrap_outer_parens(output[element_start..end]);
    const wrapper = if (is_readonly) "ReadonlyArray<" else "Array<";
    var saved: [canonical_bytes_max]u8 = undefined;
    if (element.len > saved.len) return false;

    @memcpy(saved[0..element.len], element);

    written.* = prefix_start;

    if (!push_slice(output, written, wrapper)) return false;
    if (!push_slice(output, written, saved[0..element.len])) return false;
    return push_byte(output, written, '>');
}

fn ts_array_element_start(prefix: []const u8) ?u32 {
    assert(prefix.len > 0);
    assert(prefix.len <= canonical_bytes_max);

    const last = prefix[prefix.len - 1];
    const closed = last == ')' or last == ']' or last == '}' or last == '>';

    if (closed) {
        const open_char: u8 = switch (last) {
            ')' => '(',
            ']' => '[',
            '}' => '{',
            '>' => '<',
            else => unreachable,
        };

        const open = matching_open_backward(prefix, prefix.len - 1, .{
            .close_ch = last,
            .open_ch = open_char,
        }) orelse
            return null;

        if (last == '>') return scan_qualified_word_backward(prefix, open);
        if (last == ']') return scan_qualified_word_backward(prefix, open);

        assert(open < prefix.len - 1);

        return @intCast(open);
    }

    if (!is_word_part(last)) return null;

    return scan_qualified_word_backward(prefix, prefix.len);
}

fn scan_qualified_word_backward(text: []const u8, stop: usize) u32 {
    assert(stop <= text.len);

    var cursor = stop;

    for (0..stop) |_| {
        if (cursor == 0) break;

        const character = text[cursor - 1];

        if (!is_word_part(character)) {
            if (character != '.') break;
        }

        cursor -= 1;
    }

    assert(cursor <= stop);

    return @intCast(cursor);
}

fn canonicalize_top_level_union(input: []const u8, output: []u8) ?u32 {
    assert(input.len <= canonical_bytes_max);
    assert(output.len == canonical_bytes_max);

    if (!has_top_level_bar(input)) return copy_into(output, input);

    var arms: [union_arms_max][]const u8 = undefined;
    var count: u32 = 0;
    var depth: u32 = 0;
    var start: usize = 0;

    for (input, 0..) |byte, index| {
        const parts = depth == 0 and byte == '|';
        const closes = byte == ']' or byte == ')' or byte == '>' or byte == '}';
        const opens = byte == '[' or byte == '(' or byte == '<' or byte == '{';

        if (opens) {
            depth += 1;
        } else if (closes) {
            depth -|= 1;
        } else if (parts) {
            if (!append_union_arm(&arms, &count, input[start..index])) {
                return copy_into(output, input);
            }

            start = index + 1;
        } else {}
    }

    if (!append_union_arm(&arms, &count, input[start..])) {
        return copy_into(output, input);
    }

    std.sort.pdq([]const u8, arms[0..count], {}, slice_less);

    var written: u32 = 0;

    for (arms[0..count], 0..) |arm, index| {
        if (index > 0) {
            if (std.mem.eql(u8, arm, arms[index - 1])) continue;
        }

        if (written > 0) {
            if (!push_byte(output, &written, '|')) return null;
        }

        if (!push_slice(output, &written, arm)) return null;
    }

    return written;
}

fn append_union_arm(arms: *[union_arms_max][]const u8, count: *u32, raw: []const u8) bool {
    assert(count.* <= union_arms_max);
    assert(raw.len <= canonical_bytes_max);

    const arm = unwrap_outer_parens(raw);
    if (arm.len == 0) return false;
    if (count.* >= union_arms_max) return false;

    arms[count.*] = arm;
    count.* += 1;

    return true;
}

fn shadows_type_parameter(context: *const Context, function: Function, word: []const u8) bool {
    assert(word.len > 0);
    assert(function.view.span().end() <= context.source.len);

    return switch (function.view) {
        .zig => zig_parameter_is_type_parameter(context, function, word),
        .odin => odin_parameter_is_type_parameter(context, function, word),
        .rust => rust_declares_type_parameter(context, function.view, word),
        .go => go_declares_type_parameter(context, function.view, word),
        .javascript => typescript_declares_type_parameter(context, function.view, word),
        .python => python_declares_type_parameter(context, function.view, word),
    };
}

fn zig_parameter_is_type_parameter(
    context: *const Context,
    function: Function,
    word: []const u8,
) bool {
    assert(function.view == .zig);
    assert(word.len > 0);

    var parameters = function.parameters();

    for (0..scylla.limits.parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;
        const name_position = parameter.name orelse continue;
        if (!std.mem.eql(u8, context.front_text(name_position), word)) continue;

        const type_span = parameter.type_span orelse continue;
        if (shape.spelled_as(context, type_span, shape.type_word)) return true;
    }

    return false;
}

fn odin_parameter_is_type_parameter(
    context: *const Context,
    function: Function,
    word: []const u8,
) bool {
    assert(function.view == .odin);
    assert(word.len > 0);

    var parameters = function.parameters();

    for (0..scylla.limits.parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse break;
        const name_position = parameter.name orelse continue;
        const name = std.mem.trimStart(u8, context.front_text(name_position), "$");
        if (!std.mem.eql(u8, name, word)) continue;

        const type_span = parameter.type_span orelse continue;
        if (shape.spelled_as(context, type_span, "typeid")) return true;
    }

    return false;
}

fn rust_declares_type_parameter(context: *const Context, function: View, word: []const u8) bool {
    assert(function == .rust);
    assert(word.len > 0);

    if (function.rust.child_first_of(.signature)) |signature| {
        if (signature.child_first_of(.generics)) |generics| {
            if (tokens_declare_name(context, generics.span(), word)) return true;
        }
    }

    if (function.rust.child_first_of(.generics)) |generics| {
        if (tokens_declare_name(context, generics.span(), word)) return true;
    }

    var ancestors = function.ancestors();

    for (0..ancestors.remaining) |_| {
        const ancestor = ancestors.next() orelse break;

        if (ancestor.rust.child_first_of(.generics)) |generics| {
            if (tokens_declare_name(context, generics.span(), word)) return true;
        }
    }

    return false;
}

fn go_declares_type_parameter(context: *const Context, function: View, word: []const u8) bool {
    assert(function == .go);
    assert(word.len > 0);

    const parameters_span = (function.as_function() orelse return false).parameters_span() orelse
        return false;

    const head_start = function.span().offset;
    if (parameters_span.offset <= head_start) return false;

    const header = Span.between(.{ .start = head_start, .stop = parameters_span.offset });
    const open = std.mem.findScalar(u8, context.span_text(header), '[') orelse return false;
    const type_parameters = Span.between(.{
        .start = head_start + @as(u32, @intCast(open)),
        .stop = parameters_span.offset,
    });

    return tokens_declare_name(context, type_parameters, word);
}

fn typescript_declares_type_parameter(
    context: *const Context,
    function: View,
    word: []const u8,
) bool {
    assert(function == .javascript);
    assert(word.len > 0);

    if (function.javascript.child_first_of(.type_parameters)) |type_parameters| {
        if (tokens_declare_name(context, type_parameters.span(), word)) return true;
    }

    var ancestors = function.ancestors();

    for (0..ancestors.remaining) |_| {
        const ancestor = ancestors.next() orelse break;

        if (ancestor.javascript.child_first_of(.type_parameters)) |type_parameters| {
            if (tokens_declare_name(context, type_parameters.span(), word)) return true;
        }
    }

    return false;
}

fn python_declares_type_parameter(context: *const Context, function: View, word: []const u8) bool {
    assert(function == .python);
    assert(word.len > 0);

    if (function.python.child_first_of(.type_params)) |type_parameters| {
        if (tokens_declare_name(context, type_parameters.span(), word)) return true;
    }

    var ancestors = function.ancestors();

    for (0..ancestors.remaining) |_| {
        const ancestor = ancestors.next() orelse break;

        if (ancestor.python.child_first_of(.type_params)) |type_parameters| {
            if (tokens_declare_name(context, type_parameters.span(), word)) return true;
        }
    }

    return false;
}

fn tokens_declare_name(context: *const Context, span: Span, word: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(word.len > 0);

    for (context.tokens_in(span)) |token| {
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), word)) return true;
    }

    return false;
}

fn zig_value_is_type_alias(value: View) bool {
    assert(value == .zig);
    assert(value.index() < value.node_count());

    return switch (value.category()) {
        .@"struct", .function, .lambda, .value => false,
        else => true,
    };
}

fn zig_declares_a_container(context: *const Context, value: View) bool {
    assert(value == .zig);
    assert(value.span().end() <= context.source.len);

    for (context.tokens_in(value.span())) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (scan.word_in(&zig_container_words, context.text(token))) return true;
    }

    return false;
}

fn odin_alias_target(
    context: *const Context,
    options: *const struct { declaration: View, value: View },
) Span {
    assert(options.declaration == .odin);
    assert(options.value.span().end() <= context.source.len);

    const start = options.value.span().offset;
    if (context.source[start] != '#') return options.value.span();

    assert(options.declaration.span().end() >= options.value.span().end());

    return .between(.{ .start = start, .stop = options.declaration.span().end() });
}

fn odin_value_is_type_alias(context: *const Context, value: View) bool {
    assert(value == .odin);
    assert(value.span().end() <= context.source.len);

    const is_container = value.category() == .@"struct" or
        value.category() == .function or
        value.category() == .lambda or
        value.category() == .value;

    if (is_container) {
        return false;
    }

    const tokens = context.tokens_in(value.span());

    for (tokens) |token| {
        if (!Token.is_significant(token.kind)) continue;

        return !scan.word_in(&odin_non_alias_openers, context.text(token));
    }

    return false;
}

fn rust_span_after_equal(context: *const Context, node: View, equal: u32) ?Span {
    assert(node == .rust);
    assert(equal < context.front.tokens().len);

    const equal_end = context.front_token(equal).end();
    const stop = node.span().end();
    if (equal_end >= stop) return null;

    var first: ?Token = null;
    var last: ?Token = null;

    for (context.tokens_in(Span.between(.{ .start = equal_end, .stop = stop }))) |token| {
        if (!Token.is_significant(token.kind)) continue;
        if (token.is_punctuation(.semicolon)) break;

        if (first == null) first = token;

        last = token;
    }

    const opened = first orelse return null;
    const closed = last.?;

    return Span.between(.{ .start = opened.offset, .stop = closed.end() });
}

fn rust_alias_owner(node: View) u32 {
    assert(node == .rust);

    const parent = node.parent() orelse return TypeAliases.file_owner;

    return switch (parent.category()) {
        .file => TypeAliases.file_owner,
        else => parent.index(),
    };
}

fn go_type_specification_has_parameters(node: View, target_offset: u32) bool {
    assert(node == .go);
    assert(node.go.kind() == .type_spec);

    var positions = node.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        const token = node.token_at(position);
        if (token.offset >= target_offset) break;
        if (node.go.token_kind(position) == .bracket_open) return true;
    }

    return false;
}

fn typescript_alias_rhs(node: View) ?View {
    assert(node == .javascript);
    assert(node.javascript.kind() == .type_alias_declaration);

    const last = node.children().last() orelse return null;
    const first = node.child_first() orelse return null;
    if (last.index() == first.index()) return null;
    return last;
}

fn typescript_alias_owner(node: View) u32 {
    assert(node == .javascript);

    const parent = node.parent() orelse return TypeAliases.file_owner;

    if (parent.javascript.kind() == .export_statement) {
        const grand = parent.parent() orelse return TypeAliases.file_owner;
        return if (grand.category() == .file) TypeAliases.file_owner else grand.index();
    }

    return if (parent.category() == .file) TypeAliases.file_owner else parent.index();
}

fn python_alias_owner(node: View) ?u32 {
    assert(node == .python);

    const parent = node.parent() orelse return null;

    return switch (parent.category()) {
        .file => TypeAliases.file_owner,
        .@"struct" => parent.index(),
        .block => blk: {
            const grand = parent.parent() orelse break :blk null;
            if (grand.category() == .@"struct") break :blk grand.index();
            if (grand.category() == .branch) {
                const above = grand.parent() orelse break :blk null;
                if (above.category() == .file) break :blk TypeAliases.file_owner;
            }

            break :blk null;
        },
        else => null,
    };
}

fn python_child_after(node: View, token_index: u32) ?View {
    assert(node == .python);

    var children = node.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() > token_index) return child;
    }

    return null;
}

fn python_value_is_type_expression(value: scylla.python.View) bool {
    assert(value.index() < value.node_count());

    return switch (value.kind()) {
        .attribute, .bin_op, .name_node, .parenthesized, .subscript => true,
        .constant => if (value.as_constant()) |constant|
            constant.literal_class() == .text
        else
            false,
        else => false,
    };
}

fn compact_spell(
    context: *const Context,
    options: struct { container: u32, span: Span },
    output: []u8,
) ?u32 {
    assert(options.span.end() <= context.source.len);
    assert(output.len == canonical_bytes_max);

    var written: u32 = 0;
    var word_before = false;

    for (context.tokens_in(options.span)) |token| {
        if (!Token.is_significant(token.kind)) continue;

        const text = context.text(token);
        if (text.len == 0) continue;

        const names_container = context.front.language == .zig and
            std.mem.eql(u8, text, zig_this_builtin);

        if (names_container) {
            if (!push_container(output, &written, options.container)) return null;

            word_before = true;

            continue;
        }

        if (word_before) {
            if (is_word_part(text[0])) {
                if (!push_byte(output, &written, ' ')) return null;
            }
        }

        if (!push_slice(output, &written, text)) return null;

        word_before = is_word_part(text[text.len - 1]);
    }

    return written;
}

fn push_container(output: []u8, written: *u32, container: u32) bool {
    assert(output.len == canonical_bytes_max);
    assert(written.* <= output.len);
    assert(container != 0);

    var digits: [scan.decimal_bytes_max]u8 = undefined;
    const length = scan.decimal_write(&digits, container);

    if (!push_slice(output, written, zig_this_builtin)) return false;
    if (!push_byte(output, written, container_mark)) return false;
    return push_slice(output, written, digits[0..length]);
}

fn unwrap_outer_parens(text: []const u8) []const u8 {
    assert(text.len <= canonical_bytes_max);

    var current = scan.trim_ascii(text);

    for (0..canonical_passes_max) |_| {
        if (current.len < 2) break;
        if (current[0] != '(') break;
        if (current[current.len - 1] != ')') break;

        const close = matching_close(current, 0, .{ .close_ch = ')', .open_ch = '(' }) orelse break;
        if (close != current.len - 1) break;

        const inner = scan.trim_ascii(current[1 .. current.len - 1]);
        if (inner.len == 0) break;
        if (has_top_level_comma(inner)) break;

        current = inner;
    }

    return current;
}

fn matching_close(
    text: []const u8,
    open: usize,
    options: struct { close_ch: u8, open_ch: u8 },
) ?usize {
    assert(open < text.len);
    assert(text[open] == options.open_ch);

    var depth: u32 = 0;

    for (text[open..], open..) |byte, index| {
        if (byte == options.open_ch) {
            depth += 1;
        } else if (byte == options.close_ch) {
            depth -= 1;

            if (depth == 0) return index;
        } else {}
    }

    return null;
}

fn matching_open_backward(
    text: []const u8,
    close: usize,
    options: struct { close_ch: u8, open_ch: u8 },
) ?usize {
    assert(close < text.len);
    assert(text[close] == options.close_ch);

    var depth: u32 = 0;
    var cursor: usize = close + 1;

    for (0..close + 1) |_| {
        cursor -= 1;

        const byte = text[cursor];

        if (byte == options.close_ch) {
            depth += 1;
        } else if (byte == options.open_ch) {
            depth -= 1;

            if (depth == 0) {
                assert(cursor < close);

                return cursor;
            }
        } else {}
    }

    return null;
}

fn has_top_level_bar(text: []const u8) bool {
    var depth: u32 = 0;

    for (text) |byte| {
        const parts = depth == 0 and byte == '|';
        const closes = byte == ']' or byte == ')' or byte == '>' or byte == '}';
        const opens = byte == '[' or byte == '(' or byte == '<' or byte == '{';

        if (opens) {
            depth += 1;
        } else if (closes) {
            depth -|= 1;
        } else if (parts) {
            return true;
        } else {}
    }

    return false;
}

fn has_top_level_comma(text: []const u8) bool {
    var depth: u32 = 0;

    for (text) |byte| {
        const parts = depth == 0 and byte == ',';
        const closes = byte == ']' or byte == ')' or byte == '>' or byte == '}';
        const opens = byte == '[' or byte == '(' or byte == '<' or byte == '{';

        if (opens) {
            depth += 1;
        } else if (closes) {
            depth -|= 1;
        } else if (parts) {
            return true;
        } else {}
    }

    return false;
}

fn has_top_level_arrow(text: []const u8) bool {
    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        const is_arrow = depth == 0 and byte == '>' and index > 0 and text[index - 1] == '=';
        const closes = byte == ']' or byte == ')' or byte == '>' or byte == '}';
        const opens = byte == '[' or byte == '(' or byte == '<' or byte == '{';

        if (opens) {
            depth += 1;
        } else if (closes) {
            depth -|= 1;
        } else if (is_arrow) {
            return true;
        } else {}
    }

    return false;
}

fn scan_word_end(text: []const u8, start: usize) u32 {
    assert(start < text.len);

    var position = start;

    for (text[start..]) |byte| {
        if (!is_word_part(byte)) break;

        position += 1;
    }

    assert(position > start);

    return @intCast(position);
}

fn is_word_start(byte: u8) bool {
    if (byte >= 0x80) return true;
    return std.ascii.isAlphabetic(byte) or byte == '_' or byte == '$';
}

fn is_word_part(byte: u8) bool {
    if (byte >= 0x80) return true;
    return scan.is_javascript_identifier_part(byte);
}

fn copy_into(output: []u8, text: []const u8) u32 {
    assert(output.len == canonical_bytes_max);
    assert(text.len <= output.len);

    @memcpy(output[0..text.len], text);

    return @intCast(text.len);
}

fn push_byte(output: []u8, written: *u32, byte: u8) bool {
    assert(written.* <= output.len);

    if (written.* >= output.len) return false;

    output[written.*] = byte;
    written.* += 1;

    return true;
}

fn push_slice(output: []u8, written: *u32, text: []const u8) bool {
    assert(written.* <= output.len);

    if (text.len > output.len - written.*) return false;

    @memcpy(output[written.* .. written.* + text.len], text);
    written.* += @intCast(text.len);

    return true;
}

fn slice_less(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}
