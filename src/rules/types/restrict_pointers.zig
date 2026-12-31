const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const safety = @import("../safety.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const types = @import("../types.zig");
const Context = @import("../context.zig");
const HandOvers = @import("../hand_overs.zig");
const Language = scylla.Language;
const PythonSemantic = scylla.python.Semantic;
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const ZigKind = scylla.zig.Kind;
const is_identifier_part = scan.is_identifier_part;

const ImportedPointers = struct {
    alias_count: u32,
    aliases: [import_count_max]Alias,
    bindings_sorted: bool,
    member_count: u32,
    members: [import_count_max]Member,
    wildcard_count: u32,
    wildcards: [import_count_max][]const u8,

    const Alias = struct {
        module: []const u8,
        name: []const u8,
        position: u32,
    };

    const Member = struct {
        is_pointer: bool,
        name: []const u8,
        position: u32,
    };

    fn of(context: *const Context) ImportedPointers {
        var imported: ImportedPointers = .{
            .alias_count = 0,
            .aliases = undefined,
            .bindings_sorted = false,
            .member_count = 0,
            .members = undefined,
            .wildcard_count = 0,
            .wildcards = undefined,
        };

        if (context.front.language != .python) return imported;

        imported.bindings_sorted = python_bindings_are_sorted(context);

        for (context.tokens, 0..) |token, position| {
            const index: u32 = @intCast(position);

            if (!token.is_keyword(.import)) continue;
            if (!safety.follows_a_statement_or_header(context, index)) continue;

            const text = context.text(token);

            if (std.mem.eql(u8, text, from_word)) imported.members_collect(context, index);
            if (std.mem.eql(u8, text, import_word)) imported.aliases_collect(context, index);
        }

        assert(imported.alias_count <= import_count_max);
        assert(imported.member_count <= import_count_max);
        assert(imported.wildcard_count <= import_count_max);

        return imported;
    }

    fn aliases_collect(imported: *ImportedPointers, context: *const Context, keyword: u32) void {
        assert(keyword < context.tokens.len);
        assert(context.tokens[keyword].is_keyword(.import));

        const tokens = context.tokens;
        const end = stream.statement_end(tokens, keyword + 1);

        for (keyword + 1..end) |position| {
            const start: u32 = @intCast(position);

            if (tokens[start].kind != .identifier) continue;
            if (!opens_an_import_entry(context, start)) continue;

            const last = dotted_path_end(context, .{ .end = end, .start = start });
            const alias = alias_after(context, .{ .end = end, .last = last }) orelse continue;
            const module = context.source[tokens[start].offset..tokens[last].end()];
            if (!holds_a_pointer_name(context, module)) continue;
            if (imported.alias_count == import_count_max) return;

            imported.aliases[imported.alias_count] = .{
                .module = module,
                .name = context.text(tokens[alias]),
                .position = alias,
            };

            imported.alias_count += 1;
        }
    }

    fn names_aliased_member(
        imported: *const ImportedPointers,
        context: *const Context,
        index: u32,
    ) bool {
        const tokens = context.tokens;

        assert(index < tokens.len);
        assert(imported.alias_count <= import_count_max);

        if (tokens[index].kind != .identifier) return false;

        const dot = context.significant_after(index) orelse return false;
        if (!tokens[dot].is_punctuation(.dot)) return false;

        const member_index = context.significant_after(dot) orelse return false;
        if (tokens[member_index].kind != .identifier) return false;

        const name = context.text(tokens[index]);
        const member = context.text(tokens[member_index]);

        for (imported.aliases[0..imported.alias_count]) |alias| {
            if (!std.mem.eql(u8, alias.name, name)) continue;

            if (matches_module_member(
                context,
                &.{ .member = member, .module = alias.module },
                member_index,
            )) return true;
        }

        return false;
    }

    fn alias_for_binding(
        imported: *const ImportedPointers,
        context: *const Context,
        binding_name: Span,
    ) ?Alias {
        assert(binding_name.end() <= context.source.len);
        assert(imported.alias_count <= import_count_max);

        for (imported.aliases[0..imported.alias_count]) |alias| {
            if (context.tokens[alias.position].offset == binding_name.offset) return alias;
        }

        return null;
    }

    fn alias_for_name(imported: *const ImportedPointers, name: []const u8) ?Alias {
        assert(name.len > 0);
        assert(imported.alias_count <= import_count_max);

        for (imported.aliases[0..imported.alias_count]) |alias| {
            if (std.mem.eql(u8, alias.name, name)) return alias;
        }

        return null;
    }

    fn member_for_name(imported: *const ImportedPointers, name: []const u8) ?Member {
        assert(name.len > 0);
        assert(imported.member_count <= import_count_max);

        for (imported.members[0..imported.member_count]) |member| {
            if (std.mem.eql(u8, member.name, name)) return member;
        }

        return null;
    }

    fn has_alias_for(
        imported: *const ImportedPointers,
        options: *const struct { module: []const u8, name: []const u8 },
    ) bool {
        assert(options.name.len > 0);
        assert(options.module.len > 0);

        for (imported.aliases[0..imported.alias_count]) |alias| {
            if (!std.mem.eql(u8, alias.name, options.name)) continue;
            if (std.mem.eql(u8, alias.module, options.module)) return true;
        }

        return false;
    }

    fn has_member_named(imported: *const ImportedPointers, name: []const u8) bool {
        assert(name.len > 0);
        assert(imported.member_count <= import_count_max);

        for (imported.members[0..imported.member_count]) |member| {
            if (std.mem.eql(u8, member.name, name)) return true;
        }

        return false;
    }

    fn has_wildcard_for(imported: *const ImportedPointers, module: []const u8) bool {
        assert(module.len > 0);
        assert(imported.wildcard_count <= import_count_max);

        for (imported.wildcards[0..imported.wildcard_count]) |held| {
            if (std.mem.eql(u8, held, module)) return true;
        }

        return false;
    }

    fn owns_alias_binding(
        imported: *const ImportedPointers,
        context: *const Context,
        binding_name: Span,
    ) bool {
        assert(binding_name.end() <= context.source.len);
        assert(imported.alias_count <= import_count_max);

        for (imported.aliases[0..imported.alias_count]) |alias| {
            if (context.tokens[alias.position].offset == binding_name.offset) return true;
        }

        return false;
    }

    fn member_for_binding(
        imported: *const ImportedPointers,
        context: *const Context,
        binding_name: Span,
    ) ?Member {
        assert(binding_name.end() <= context.source.len);
        assert(imported.member_count <= import_count_max);

        for (imported.members[0..imported.member_count]) |member| {
            if (context.tokens[member.position].offset == binding_name.offset) return member;
        }

        return null;
    }

    fn names_wildcard_member(
        imported: *const ImportedPointers,
        context: *const Context,
        name: []const u8,
    ) bool {
        assert(name.len > 0);
        assert(imported.wildcard_count <= import_count_max);

        for (imported.wildcards[0..imported.wildcard_count]) |module| {
            if (names_a_member(context, &.{ .member = name, .module = module })) return true;
        }

        return false;
    }

    fn members_collect(imported: *ImportedPointers, context: *const Context, from: u32) void {
        assert(from < context.tokens.len);

        const tokens = context.tokens;
        const keyword = import_keyword_after(context, from) orelse return;

        const module_start = stream.significant_next(
            tokens,
            .{ .from = from + 1, .until = keyword },
        ) orelse return;

        const module_end = stream.significant_previous(tokens, keyword) orelse return;
        if (module_start > module_end) return;

        const module = context.source[tokens[module_start].offset..tokens[module_end].end()];
        if (!holds_a_pointer_name(context, module)) return;

        const end = stream.statement_end(tokens, keyword + 1);

        assert(keyword > from + 1);
        assert(end > keyword);

        const first = stream.significant_next(
            tokens,
            .{ .from = keyword + 1, .until = end },
        ) orelse return;

        if (tokens[first].is_punctuation(.star)) {
            if (imported.wildcard_count == import_count_max) return;

            imported.wildcards[imported.wildcard_count] = module;
            imported.wildcard_count += 1;

            return;
        }

        for (first..end) |position| {
            const index: u32 = @intCast(position);

            if (tokens[index].kind != .identifier) continue;
            if (!opens_an_import_entry(context, index)) continue;

            const member = context.text(tokens[index]);
            const bound = alias_after(context, .{ .end = end, .last = index }) orelse index;

            if (!imported.member_record(context, &.{ .member = member, .module = module }, bound)) {
                return;
            }
        }
    }

    fn member_record(
        imported: *ImportedPointers,
        context: *const Context,
        options: *const struct { member: []const u8, module: []const u8 },
        bound: u32,
    ) bool {
        assert(options.module.len > 0);
        assert(options.member.len > 0);
        assert(bound < context.tokens.len);

        if (std.mem.eql(u8, options.module, ctypes_module)) {
            if (std.mem.eql(u8, options.member, wintypes_submodule)) {
                if (imported.alias_count < import_count_max) {
                    imported.aliases[imported.alias_count] = .{
                        .module = ctypes_wintypes_module,
                        .name = context.text(context.tokens[bound]),
                        .position = bound,
                    };

                    imported.alias_count += 1;
                }

                return true;
            }
        }

        const is_pointer = names_a_member(context, &.{
            .member = options.member,
            .module = options.module,
        });

        const track_ctypes = std.mem.eql(u8, options.module, ctypes_module) or
            std.mem.eql(u8, options.module, ctypes_wintypes_module);

        const keep_member = is_pointer or track_ctypes;
        if (!keep_member) return true;
        if (imported.member_count == import_count_max) return false;

        imported.members[imported.member_count] = .{
            .is_pointer = is_pointer,
            .name = context.text(context.tokens[bound]),
            .position = bound,
        };

        imported.member_count += 1;

        return true;
    }
};

const CtypesState = struct {
    visited: [ctypes_work_max]u32 = undefined,
    visited_count: u32 = 0,
    work: [ctypes_work_max]CtypesWork = undefined,
    work_count: u32 = 0,

    fn push_assignment(state: *CtypesState, context: *const Context, node: u32) void {
        assert(context.front.language == .python);
        assert(node <= context.front.node_count());
        assert(state.work_count <= ctypes_work_max);
        assert(state.visited_count <= ctypes_work_max);

        if (!state.visit(node)) return;

        const assigned = python_assignment_value_range(context, node) orelse return;

        state.push_work(.{ .token_range = assigned });
    }

    fn push_work(state: *CtypesState, item: CtypesWork) void {
        assert(state.work_count <= ctypes_work_max);

        if (state.work_count >= ctypes_work_max) return;

        state.work[state.work_count] = item;
        state.work_count += 1;
    }

    fn visit(state: *CtypesState, node: u32) bool {
        assert(state.visited_count <= ctypes_work_max);

        if (node_listed(state.visited[0..state.visited_count], node)) return false;

        if (state.visited_count < ctypes_work_max) {
            state.visited[state.visited_count] = node;
            state.visited_count += 1;
        }

        return true;
    }
};

const CtypesWork = union(enum) {
    class_node: u32,
    token_range: Context.TokenRange,
};

const QuotedFrame = enum {
    annotated,
    literal,
    other,
};

const QuotedStack = struct {
    argument_index: [quoted_depth_max]u32,
    depth: u32,
    frames: [quoted_depth_max]QuotedFrame,

    const empty: QuotedStack = .{
        .argument_index = @splat(0),
        .depth = 0,
        .frames = @splat(.other),
    };

    fn in_value_position(stack: *const QuotedStack) bool {
        assert(stack.depth <= quoted_depth_max);

        for (0..stack.depth) |level| {
            if (stack.frames[level] == .literal) return true;

            if (stack.frames[level] == .annotated) {
                if (stack.argument_index[level] >= 1) return true;
            }
        }

        return false;
    }

    fn push(stack: *QuotedStack, frame: QuotedFrame) void {
        assert(stack.depth <= quoted_depth_max);

        if (stack.depth >= quoted_depth_max) return;

        stack.frames[stack.depth] = frame;
        stack.argument_index[stack.depth] = 0;
        stack.depth += 1;
    }

    fn pop(stack: *QuotedStack) void {
        assert(stack.depth <= quoted_depth_max);

        if (stack.depth > 0) stack.depth -= 1;
    }

    fn comma(stack: *QuotedStack) void {
        assert(stack.depth <= quoted_depth_max);

        if (stack.depth > 0) stack.argument_index[stack.depth - 1] +|= 1;
    }
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 9: \"The use of pointers should be restricted. Specifically, " ++
                "no more than one level of dereferencing is allowed. Pointer dereference " ++
                "operations may not be hidden in macro definitions or inside typedef " ++
                "declarations. Function pointers are not permitted.\"",
        },
        .{
            .standard = "TigerStyle",
            .text = "\"Callbacks go last in the list of parameters. This mirrors control flow: " ++
                "callbacks are also _invoked_ last.\"",
        },
    },
    .code = "TS019",
    .default_on = false,
    .description = "A raw pointer takes the lifetime out of the type, so nothing checks the " ++
        "access that follows.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "restrict-pointers",
    .severity = .@"error",
    .summary = "A raw pointer bypasses the type system",
    .url = "",
};

const alias_word = "as";
const brace_words = [_][]const u8{ "{", "}" };
const configuration_prefix = "cfg";
const context_lookbehind_max: u32 = 8;
const context_names = [_][]const u8{ "context", "ctx", "user_data", "userdata" };
const context_type_sigils = [_][]const u8{ "&", "*", "?", "^" };
const context_type_words = [_][]const u8{ "const", "mut", "volatile" };
const ctypes_module = "ctypes";
const ctypes_steps_max: u32 = 64;
const ctypes_wintypes_module = "ctypes.wintypes";
const ctypes_work_max: u32 = 32;
const extern_word = "extern";
const from_address_name = "from_address";
const from_word = "from";
const function_builtin = "@Fn";
const function_builtin_depth_max: u32 = 8;
const import_count_max: u32 = 1_024;
const import_word = "import";
const optional_sigil = "?";
const quoted_depth_max: u32 = 16;
const raw_message = "the type is a raw pointer; take a reference the compiler can check";
const return_type_sigils = [_][]const u8{ "?", "^", "||" };
const signature_scan_max: u32 = 256;
const type_alias_count_max: u32 = 16;
const wintypes_submodule = "wintypes";

const python_ctypes_bare_pointers = [_][]const u8{
    "CFUNCTYPE",
    "PYFUNCTYPE",
    "WINFUNCTYPE",
    "c_char_p",
    "c_wchar_p",
};

const python_ctypes_class_bases = [_][]const u8{
    "Array",
    "BigEndianStructure",
    "BigEndianUnion",
    "LittleEndianStructure",
    "LittleEndianUnion",
    "Structure",
    "Union",
    "_SimpleCData",
};

const python_ctypes_extra_members = [_][]const u8{
    "CFUNCTYPE",
    "PYFUNCTYPE",
    "WINFUNCTYPE",
    "addressof",
    "byref",
    "c_char_p",
    "c_wchar_p",
    "memmove",
    "memset",
    "string_at",
    "wstring_at",
};

const odin_cstring_names = [_][]const u8{
    "cstring",
    "cstring16",
};

const odin_transmute_prefix = "transmute(^";
const rust_address_of_macros = [_][]const u8{ "addr_of", "addr_of_mut" };
const rust_non_null_name = "NonNull";
const rust_path_segments_max: u32 = 8;
const zig_pointer_from_integer_name = "@ptrFromInt";

const python_wintypes_pointers = [_][]const u8{
    "HACCEL",
    "HANDLE",
    "HBITMAP",
    "HBRUSH",
    "HCOLORSPACE",
    "HCONV",
    "HCONVLIST",
    "HCURSOR",
    "HDC",
    "HDDEDATA",
    "HDESK",
    "HDROP",
    "HDWP",
    "HENHMETAFILE",
    "HFONT",
    "HGDIOBJ",
    "HGLOBAL",
    "HHOOK",
    "HICON",
    "HINSTANCE",
    "HKEY",
    "HKL",
    "HLOCAL",
    "HMENU",
    "HMETAFILE",
    "HMODULE",
    "HMONITOR",
    "HPALETTE",
    "HPEN",
    "HRGN",
    "HRSRC",
    "HSTR",
    "HSZ",
    "HTASK",
    "HWINSTA",
    "HWND",
    "LPBOOL",
    "LPBYTE",
    "LPCOLESTR",
    "LPCOLORREF",
    "LPCSTR",
    "LPCVOID",
    "LPCWSTR",
    "LPDWORD",
    "LPFILETIME",
    "LPHANDLE",
    "LPHKL",
    "LPINT",
    "LPLONG",
    "LPMSG",
    "LPOLESTR",
    "LPPOINT",
    "LPRECT",
    "LPRECTL",
    "LPSC_HANDLE",
    "LPSIZE",
    "LPSIZEL",
    "LPSTR",
    "LPUINT",
    "LPVOID",
    "LPWIN32_FIND_DATAA",
    "LPWIN32_FIND_DATAW",
    "LPWORD",
    "LPWSTR",
    "OLESTR",
    "PBOOL",
    "PBOOLEAN",
    "PBYTE",
    "PCHAR",
    "PDWORD",
    "PFILETIME",
    "PFLOAT",
    "PHANDLE",
    "PHKEY",
    "PINT",
    "PLARGE_INTEGER",
    "PLCID",
    "PLONG",
    "PMSG",
    "PPOINT",
    "PPOINTL",
    "PRECT",
    "PRECTL",
    "PSHORT",
    "PSIZE",
    "PSIZEL",
    "PSMALL_RECT",
    "PUINT",
    "PULARGE_INTEGER",
    "PULONG",
    "PUSHORT",
    "PWCHAR",
    "PWIN32_FIND_DATAA",
    "PWIN32_FIND_DATAW",
    "PWORD",
    "SC_HANDLE",
    "SERVICE_STATUS_HANDLE",
};

const python_ctypes_type_names = [_][]const u8{
    "Array",
    "BigEndianStructure",
    "BigEndianUnion",
    "LittleEndianStructure",
    "LittleEndianUnion",
    "Structure",
    "Union",
    "c_bool",
    "c_byte",
    "c_char",
    "c_double",
    "c_float",
    "c_int",
    "c_int16",
    "c_int32",
    "c_int64",
    "c_int8",
    "c_long",
    "c_longdouble",
    "c_longlong",
    "c_short",
    "c_size_t",
    "c_ssize_t",
    "c_ubyte",
    "c_uint",
    "c_uint16",
    "c_uint32",
    "c_uint64",
    "c_uint8",
    "c_ulong",
    "c_ulonglong",
    "c_ushort",
    "c_wchar",
    "py_object",
};

const unsafe_message = "the declaration widens the unchecked surface; confine it to the block " ++
    "that needs it";

pub fn run(context: *const Context, sink: *Sink) void {
    const imported = ImportedPointers.of(context);
    var hand_overs: HandOvers = undefined;

    assert(context.tokens.len <= std.math.maxInt(u32));
    assert(imported.alias_count <= import_count_max);

    hand_overs.begin();

    report_pointer_types(context, sink, &hand_overs, &imported);
    report_pointer_tokens(context, sink, &hand_overs, &imported);
    report_python_quoted_annotations(context, sink, &imported);
    report_wide_unsafe(context, sink);
}

fn report_pointer_types(
    context: *const Context,
    sink: *Sink,
    hand_overs: *HandOvers,
    imported: *const ImportedPointers,
) void {
    var held_types = context.views(.type);

    for (0..held_types.remaining) |_| {
        const held = held_types.next() orelse break;
        const span = held.span();

        assert(held.category() == .type);
        assert(span.end() <= context.source.len);

        const index = context.lexer_index_from(span.offset);
        if (index >= context.tokens.len) continue;

        assert(context.tokens[index].offset >= span.offset);

        if (!spells_a_pointer(context, imported, index, held.text(context.source))) continue;
        if (crosses_a_boundary(context, hand_overs, index)) continue;

        sink.report(span, raw_message);
    }
}

fn report_pointer_tokens(
    context: *const Context,
    sink: *Sink,
    hand_overs: *HandOvers,
    imported: *const ImportedPointers,
) void {
    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);
        const rest = rest_of_line(context, token);
        if (!points_raw(context, imported, index, rest)) continue;

        assert(rest.len > 0);

        if (points_at_a_function(context, rest)) continue;
        if (opens_a_multilevel_pointer(context, rest)) continue;
        if (follows_a_raw_prefix(context, index)) continue;
        if (crosses_a_boundary(context, hand_overs, index)) continue;

        assert(token.end() <= context.source.len);

        sink.report(token.span(), raw_message);
    }
}

fn report_wide_unsafe(context: *const Context, sink: *Sink) void {
    const word = context.conventions.unsafe_word;
    if (word.len == 0) return;

    var foreign_end: u32 = 0;

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (foreign_block_end(context, index)) |end| foreign_end = @max(foreign_end, end);
        if (!std.mem.eql(u8, context.text(token), word)) continue;

        assert(token.length == word.len);

        if (index < foreign_end) continue;
        if (opens_a_block(context, index)) continue;
        if (!declares(context, index)) continue;

        const first = context.pairs.modifier_start(context.source, .{
            .index = index,
            .skip_count_max = support.modifier_count_max,
        });

        assert(first <= index);

        sink.report(context.tokens[first].span(), unsafe_message);
    }
}

fn foreign_block_end(context: *const Context, index: u32) ?u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);

    if (!std.mem.eql(u8, context.text(tokens[index]), extern_word)) return null;

    var open = context.significant_after(index) orelse return null;

    if (tokens[open].kind == .string) open = context.significant_after(open) orelse return null;
    if (tokens[open].kind != .block_start) return null;

    const close = context.pairs.partner_of(open) orelse return null;

    assert(close > open);

    return close;
}

fn rest_of_line(context: *const Context, token: Token) []const u8 {
    assert(token.offset <= context.source.len);

    const line = context.line_of(token.offset);
    const end = @max(context.line_span(line).end(), token.offset);

    assert(end <= context.source.len);

    return context.source[token.offset..end];
}

fn points_raw(
    context: *const Context,
    imported: *const ImportedPointers,
    index: u32,
    rest: []const u8,
) bool {
    assert(index < context.tokens.len);
    assert(rest.len <= context.source.len - context.tokens[index].offset);

    if (names_a_pointee(context, rest)) return true;

    if (opens_with_a_raw_prefix(context, rest)) {
        if (context.front.language == .odin) {
            if (opens_with(&.{ .prefix = odin_transmute_prefix, .rest = rest })) {
                return !odin_transmute_from_typed_pointer(context, index);
            }
        }

        return true;
    }

    if (rust_manufactures_raw_pointer(context, index)) return true;
    if (follows_a_member_dot(context, index)) return false;
    if (declared_by_a_keyword(context, index)) return false;

    if (!spells_a_pointer(context, imported, index, rest)) return false;
    return !types.starts_a_type(context, index);
}

fn rust_manufactures_raw_pointer(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].end() <= context.source.len);

    if (context.front.language != .rust) return false;

    const token = tokens[index];

    if (token.is_punctuation(.ampersand)) {
        const raw_token = context.significant_after(index) orelse return false;
        if (tokens[raw_token].kind != .identifier) return false;
        if (!std.mem.eql(u8, context.text(tokens[raw_token]), "raw")) return false;

        const qual_token = context.significant_after(raw_token) orelse return false;
        const qual = context.text(tokens[qual_token]);
        return std.mem.eql(u8, qual, "const") or std.mem.eql(u8, qual, "mut");
    }

    if (token.kind != .identifier) return false;
    if (!scan.word_in(&rust_address_of_macros, context.text(token))) return false;
    if (follows_a_member_dot(context, index)) return false;

    const bang = context.significant_after(index) orelse return false;
    return tokens[bang].is_punctuation(.bang);
}

fn odin_transmute_from_typed_pointer(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .odin);
    assert(index < tokens.len);

    const open = context.significant_after(index) orelse return false;
    if (!tokens[open].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(open) orelse return false;
    var cursor = context.significant_after(close) orelse return false;

    for (0..function_builtin_depth_max) |_| {
        if (!tokens[cursor].is_punctuation(.paren_open)) break;

        cursor = context.significant_after(cursor) orelse return false;
    }

    if (tokens[cursor].is_punctuation(.ampersand)) return true;

    if (std.mem.eql(u8, context.text(tokens[cursor]), "cast")) {
        const cast_open = context.significant_after(cursor) orelse return false;

        if (tokens[cast_open].is_punctuation(.paren_open)) {
            const first = context.significant_after(cast_open) orelse return false;
            if (std.mem.eql(u8, context.text(tokens[first]), "^")) return true;
        }
    }

    if (tokens[cursor].kind != .identifier) return false;

    if (context.significant_after(cursor)) |after| {
        const trailing = tokens[after];
        if (trailing.is_punctuation(.dot)) return false;
        if (trailing.is_punctuation(.bracket_open)) return false;
        if (trailing.is_punctuation(.paren_open)) return false;
        if (std.mem.eql(u8, context.text(trailing), "^")) return false;
    }

    return odin_identifier_is_typed_pointer(context, cursor);
}

fn odin_identifier_is_typed_pointer(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .odin);
    assert(index < tokens.len);

    const bindings = context.front.bindings();

    if (bindings.reference_bound_named(tokens[index].span())) |reference_index| {
        const bound = bindings.reference_at(reference_index).resolution.bound;

        if (bound < bindings.count()) {
            const declared = bindings.at(bound).name.offset;
            return odin_declaration_is_typed_pointer(context, declared);
        }
    }

    const name = context.text(tokens[index]);
    const function = context.function_at(tokens[index].offset) orelse return false;
    const first = context.lexer_index_from(function.span().offset);

    assert(first <= index);

    for (first..index) |position| {
        const cursor: u32 = @intCast(position);
        if (tokens[cursor].kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(tokens[cursor]), name)) continue;
        if (odin_declaration_is_typed_pointer(context, tokens[cursor].offset)) return true;
    }

    return false;
}

fn odin_declaration_is_typed_pointer(context: *const Context, name_offset: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .odin);
    assert(name_offset <= context.source.len);

    const start = context.lexer_index_at(name_offset) orelse return false;
    var cursor = start;

    for (0..context_lookbehind_max) |_| {
        const next = context.significant_after(cursor) orelse return false;
        const token = tokens[next];

        if (token.is_punctuation(.comma)) {
            const sibling = context.significant_after(next) orelse return false;
            if (tokens[sibling].kind != .identifier) return false;

            cursor = sibling;

            continue;
        }

        if (token.is_punctuation(.colon)) {
            const type_token = context.significant_after(next) orelse return false;
            return std.mem.eql(u8, context.text(tokens[type_token]), "^");
        }

        if (std.mem.eql(u8, context.text(token), ":=")) {
            var rhs = context.significant_after(next) orelse return false;

            for (0..function_builtin_depth_max) |_| {
                if (!tokens[rhs].is_punctuation(.paren_open)) break;

                rhs = context.significant_after(rhs) orelse return false;
            }

            return tokens[rhs].is_punctuation(.ampersand);
        }

        return false;
    }

    return false;
}

fn declared_by_a_keyword(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index == 0) return false;

    const before = context.tokens[index - 1];

    assert(before.offset <= context.tokens[index].offset);

    if (before.is_keyword(.function)) return true;
    return before.is_keyword(.@"struct");
}

fn follows_a_member_dot(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const previous = context.significant_before(index) orelse return false;

    assert(previous < index);

    return context.tokens[previous].is_punctuation(.dot);
}

fn crosses_a_boundary(context: *const Context, hand_overs: *HandOvers, index: u32) bool {
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;

    assert(offset <= context.source.len);

    if (types.line_marks_a_boundary(context, offset)) return true;
    if (types.signature_marks_a_boundary(context, offset)) return true;
    if (types.nests_a_boundary(context, index)) return true;
    if (inside_a_function_type(context, index)) return true;
    if (argument_of_a_boundary_call(context, index)) return true;
    if (signs_a_function_handed_over(context, hand_overs, offset)) return true;
    if (signs_a_function_a_macro_takes(context, index)) return true;
    if (types.declares_without_a_body(context, offset)) return true;
    if (receives_foreign_out_parameter(context, index)) return true;
    return binds_an_exempt_name(context, index);
}

fn signs_a_function_a_macro_takes(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);

    if (!context.conventions.macros_invoke_with_bang) return false;

    const keyword = function_keyword_before(context, index) orelse return false;
    const enclosing = context.pairs.enclosing_at(tokens[keyword].offset) orelse return false;
    const opener = enclosing.open;

    assert(opener < keyword);

    if (opener < 2) return false;
    if (!tokens[opener - 1].is_punctuation(.bang)) return false;
    if (tokens[opener - 2].kind != .identifier) return false;
    return !std.mem.startsWith(u8, context.text(tokens[opener - 2]), configuration_prefix);
}

fn function_keyword_before(context: *const Context, index: u32) ?u32 {
    assert(index <= context.tokens.len);

    const tokens = context.tokens;
    var cursor = index;

    assert(index < tokens.len);

    for (0..signature_scan_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;
        assert(cursor < index);

        const token = tokens[cursor];
        if (token.is_keyword(.function)) return cursor;
        if (token.kind == .block_start) return null;
        if (token.kind == .block_end) return null;
        if (token.is_punctuation(.semicolon)) return null;
        if (scan.word_in(&brace_words, context.text(token))) return null;
        if (!token.closes_a_group()) continue;

        cursor = context.pairs.partner_of(cursor) orelse return null;
    }

    return null;
}

fn signs_a_function_handed_over(
    context: *const Context,
    hand_overs: *HandOvers,
    offset: u32,
) bool {
    assert(offset <= context.source.len);

    const function = support.signature_owner(context, offset) orelse return false;

    assert(function.signature_covers(offset));

    if (hand_overs.covers(context, function)) return true;
    return handed_over_through_type_factory(context, function);
}

fn handed_over_through_type_factory(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);
    assert(function.index() < context.front.node_count());

    if (context.front.language != .zig) return false;

    const fn_name_token = function.name_token() orelse return false;
    const fn_name = context.front_text(fn_name_token);
    const factory = enclosing_type_factory(context, function) orelse return false;
    const factory_name_token = factory.name_token() orelse return false;
    const factory_name = context.front_text(factory_name_token);
    var aliases: [type_alias_count_max][]const u8 = undefined;
    var alias_count: u32 = 0;

    for (context.token_index.identifiers()) |index| {
        if (!std.mem.eql(u8, context.text(context.tokens[index]), factory_name)) continue;

        const open = context.significant_after(index) orelse continue;
        if (!context.tokens[open].is_punctuation(.paren_open)) continue;

        const close = context.pairs.partner_of(open) orelse continue;

        if (factory_member_handed_over(context, &.{
            .close = close,
            .fn_name = fn_name,
            .start = index,
        })) return true;

        if (alias_count == type_alias_count_max) continue;

        if (factory_alias_name(context, .{ .close = close, .start = index })) |alias_name| {
            aliases[alias_count] = alias_name;
            alias_count += 1;
        }
    }

    if (alias_count == 0) return false;

    return alias_member_handed_over(context, aliases[0..alias_count], fn_name);
}

fn enclosing_type_factory(context: *const Context, function: View) ?View {
    assert(function.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    var cursor = function.parent() orelse return null;
    var saw_struct = false;

    for (0..function_builtin_depth_max) |_| {
        switch (cursor.category()) {
            .@"struct" => saw_struct = true,
            .function => {
                if (!saw_struct) return null;

                const held = cursor.as_function() orelse return null;
                const returned = support.returns_span(context, held) orelse return null;
                const text = scan.trim_ascii(context.span_text(returned));
                if (!std.mem.eql(u8, text, "type")) return null;
                return cursor;
            },
            else => {},
        }

        cursor = cursor.parent() orelse return null;
    }

    return null;
}

fn factory_member_handed_over(
    context: *const Context,
    options: *const struct { close: u32, fn_name: []const u8, start: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.start < options.close);
    assert(options.close < tokens.len);

    const dot = context.significant_after(options.close) orelse return false;
    if (!tokens[dot].is_punctuation(.dot)) return false;
    if (tokens[dot].length != 1) return false;

    const member = context.significant_after(dot) orelse return false;
    if (tokens[member].kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(tokens[member]), options.fn_name)) return false;

    return zig_value_hands_over(context, .{
        .end = member,
        .start = zig_path_start(context, options.start),
    });
}

fn factory_alias_name(
    context: *const Context,
    options: struct { close: u32, start: u32 },
) ?[]const u8 {
    const tokens = context.tokens;

    assert(options.start < options.close);
    assert(options.close < tokens.len);

    const after = context.significant_after(options.close) orelse return null;
    if (!tokens[after].is_punctuation(.semicolon)) return null;

    const start = zig_path_start(context, options.start);
    const assign = context.significant_before(start) orelse return null;
    if (!tokens[assign].is_punctuation(.assign)) return null;

    const name = context.significant_before(assign) orelse return null;
    if (tokens[name].kind != .identifier) return null;

    const keyword = context.significant_before(name) orelse return null;
    if (!tokens[keyword].is_keyword(.constant)) return null;
    return context.text(tokens[name]);
}

fn alias_member_handed_over(
    context: *const Context,
    aliases: []const []const u8,
    fn_name: []const u8,
) bool {
    const tokens = context.tokens;

    assert(aliases.len > 0);
    assert(fn_name.len > 0);

    for (context.token_index.identifiers()) |index| {
        if (!scan.word_listed(aliases, context.text(tokens[index]))) continue;

        const dot = context.significant_after(index) orelse continue;
        if (!tokens[dot].is_punctuation(.dot)) continue;
        if (tokens[dot].length != 1) continue;

        const member = context.significant_after(dot) orelse continue;
        if (tokens[member].kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(tokens[member]), fn_name)) continue;

        if (zig_value_hands_over(context, .{ .end = member, .start = index })) return true;
    }

    return false;
}

fn zig_path_start(context: *const Context, index: u32) u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    var start = index;

    for (0..context_lookbehind_max) |_| {
        const dot = context.significant_before(start) orelse break;
        if (!tokens[dot].is_punctuation(.dot)) break;
        if (tokens[dot].length != 1) break;

        const before = context.significant_before(dot) orelse break;
        if (tokens[before].kind != .identifier) break;

        start = before;
    }

    assert(start <= index);

    return start;
}

fn zig_value_hands_over(context: *const Context, options: struct { end: u32, start: u32 }) bool {
    assert(options.start < options.end);
    assert(options.end < context.tokens.len);

    return HandOvers.value_hands_over(context, .{ .last = options.end, .start = options.start });
}

fn receives_foreign_out_parameter(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.front.language != .zig) return false;

    const variable_name = zig_variable_name_for_type(context, index) orelse return false;
    const enclosing = context.function_at(context.tokens[variable_name].offset) orelse return false;
    const name_text = context.text(context.tokens[variable_name]);
    const tokens = context.tokens;
    const end = context.lexer_index_from(enclosing.span().end());

    assert(variable_name < index);
    assert(end <= tokens.len);

    if (variable_name + 1 >= end) return false;

    for (variable_name + 1..end) |position| {
        const cursor: u32 = @intCast(position);
        if (!tokens[cursor].is_punctuation(.ampersand)) continue;

        const target = context.significant_after(cursor) orelse continue;
        if (target >= end) continue;
        if (tokens[target].kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(tokens[target]), name_text)) continue;

        if (!binds_to_declaration(context, .{
            .declaration = variable_name,
            .reference = target,
        })) continue;

        if (context.significant_after(target)) |after| {
            if (tokens[after].is_punctuation(.dot)) continue;
            if (tokens[after].is_punctuation(.bracket_open)) continue;
        }

        if (passes_to_foreign_out_parameter(context, cursor)) return true;
    }

    return false;
}

fn zig_variable_name_for_type(context: *const Context, index: u32) ?u32 {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(context.front.language == .zig);

    var cursor = index;

    for (0..context_lookbehind_max) |_| {
        const before = context.significant_before(cursor) orelse return null;
        const token = tokens[before];

        if (token.is_punctuation(.colon)) {
            const name = context.significant_before(before) orelse return null;
            if (tokens[name].kind != .identifier) return null;

            const keyword = context.significant_before(name) orelse return null;
            if (!tokens[keyword].is_keyword(.mutable)) return null;
            return name;
        }

        if (token.is_punctuation(.paren_close)) {
            cursor = context.pairs.open_of(before) orelse return null;

            continue;
        }

        if (!precedes_a_type(context, token)) {
            if (!scan.word_in(&types.pointer_qualifier_groups, context.text(token))) return null;
        }

        cursor = before;
    }

    return null;
}

fn binds_to_declaration(
    context: *const Context,
    options: struct { declaration: u32, reference: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.reference < tokens.len);
    assert(options.declaration < tokens.len);

    const bindings = context.front.bindings();
    const span = tokens[options.reference].span();
    const found = bindings.reference_bound_named(span) orelse return true;
    const reference = bindings.reference_at(found);
    const binding = bindings.at(reference.resolution.bound);

    return binding.name.offset == tokens[options.declaration].offset;
}

fn passes_to_foreign_out_parameter(context: *const Context, amp_index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .zig);
    assert(amp_index < tokens.len);
    assert(tokens[amp_index].is_punctuation(.ampersand));

    const open = types.enclosing_group_opener(context, amp_index) orelse return false;
    if (!tokens[open].is_punctuation(.paren_open)) return false;

    const callee_token = context.significant_before(open) orelse return false;
    if (tokens[callee_token].kind != .identifier) return false;

    const callee_name = context.text(tokens[callee_token]);

    const argument_ordinal = call_argument_ordinal(context, .{
        .argument = amp_index,
        .open = open,
    });

    var spelled = context.identifiers_named(callee_name);

    for (0..spelled.rows.len) |_| {
        const offset = tokens[spelled.next() orelse break].offset;
        const prototype = context.front.enclosing(.parameters, offset) orelse continue;
        const held = prototype.zig.as_function() orelse continue;
        const name_token = held.name_token() orelse continue;
        const paren = prototype.zig.token_first(.paren_open) orelse continue;
        if (name_token >= paren) continue;
        if (context.front_token(name_token).offset != offset) continue;
        if (!types.signature_marks_a_boundary(context, prototype.span().offset)) continue;
        if (prototype_parameter_is_pointer(context, prototype.zig, argument_ordinal)) return true;
    }

    return false;
}

fn call_argument_ordinal(
    context: *const Context,
    options: struct { argument: u32, open: u32 },
) u32 {
    const tokens = context.tokens;

    assert(options.open < options.argument);
    assert(options.argument < tokens.len);

    var ordinal: u32 = 0;
    var cursor = options.open + 1;

    for (0..options.argument - options.open) |_| {
        if (cursor >= options.argument) break;

        const token = tokens[cursor];

        if (token.opens_a_group_or_block()) {
            if (context.pairs.partner_of(cursor)) |partner| {
                if (partner < options.argument) {
                    cursor = partner + 1;

                    continue;
                }
            }
        }

        if (token.is_punctuation(.comma)) ordinal += 1;

        cursor += 1;
    }

    assert(ordinal < options.argument - options.open);

    return ordinal;
}

fn prototype_parameter_is_pointer(
    context: *const Context,
    prototype: scylla.zig.View,
    ordinal: u32,
) bool {
    assert(prototype.kind() == .fn_proto);
    assert(prototype.span().end() <= context.source.len);
    assert(ordinal < context.tokens.len);

    const open = prototype.token_first(.paren_open) orelse return false;
    const close = prototype.token_first(.paren_close) orelse return false;
    if (open + 1 >= close) return false;

    var positions = prototype.positions();
    var current: u32 = 0;
    var start = open + 1;
    var end = close;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        if (position <= open) continue;
        if (position >= close) break;
        if (prototype.token_kind(position) != .comma) continue;

        if (current == ordinal) {
            end = position;

            break;
        }

        current += 1;
        start = position + 1;
    }

    if (current != ordinal) return false;
    if (start >= end) return false;

    var children = prototype.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() < start) continue;
        if (child.token_start() >= end) break;

        const trimmed = scan.trim_ascii(child.text(context.source));
        const rest = types.pointer_qualifiers_skipped(trimmed);
        if (rest.len == 0) return false;
        return rest[0] == '*' or std.mem.startsWith(u8, rest, "[*");
    }

    return false;
}

fn binds_an_exempt_name(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..context_lookbehind_max) |_| {
        if (cursor == 0) return false;

        cursor -= 1;

        const token = context.tokens[cursor];
        if (token.kind == .identifier) return exempts_the_name(context, context.text(token));
        if (!precedes_a_type(context, token)) return false;
    }

    assert(cursor < index);

    return false;
}

fn exempts_the_name(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    if (support.names_the_discard(context, name)) return true;
    return ends_with_a_context_word(name);
}

fn precedes_a_type(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.is_punctuation(.colon)) return true;
    if (token.is_punctuation(.star)) return true;

    const text = context.text(token);

    assert(text.len == token.length);

    if (scan.word_in(&context_type_words, text)) return true;
    if (!token.is_punctuation(.other)) return false;
    return scan.word_in(&context_type_sigils, text);
}

fn ends_with_a_context_word(name: []const u8) bool {
    assert(name.len > 0);

    for (context_names) |word| {
        assert(word.len > 0);

        if (std.mem.eql(u8, name, word)) return true;
        if (name.len <= word.len) continue;
        if (!std.mem.endsWith(u8, name, word)) continue;
        if (name[name.len - word.len - 1] != '_') continue;

        assert(name.len >= word.len + 1);

        return true;
    }

    return false;
}

fn inside_a_function_type(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.conventions.pointer_function_markers.len == 0) return false;

    var cursor = index;

    for (0..function_builtin_depth_max) |_| {
        const opener = types.enclosing_group_opener(context, cursor) orelse break;

        assert(opener < cursor);

        if (opens_a_function_type(context, opener)) return true;
        if (opens_a_result_list(context, opener)) return true;
        if (context.tokens[opener].kind == .block_start) break;
        if (returned_by_a_function_type(context, opener)) return true;

        cursor = opener;
    }

    if (built_by_a_function_builtin(context, index)) return true;
    return returned_by_a_function_type(context, index);
}

fn built_by_a_function_builtin(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..function_builtin_depth_max) |_| {
        const opener = types.enclosing_group_opener(context, cursor) orelse return false;

        assert(opener < cursor);

        cursor = opener;

        if (opener == 0) return false;
        if (!context.tokens[opener].is_punctuation(.paren_open)) continue;

        const callee = context.text(context.tokens[opener - 1]);

        if (std.mem.eql(u8, callee, function_builtin)) return true;
    }

    return false;
}

fn opens_a_function_type(context: *const Context, opener: u32) bool {
    assert(opener < context.tokens.len);

    if (opener == 0) return false;
    if (!context.tokens[opener].is_punctuation(.paren_open)) return false;

    assert(context.tokens[opener - 1].offset <= context.tokens[opener].offset);

    const convention = context.tokens[opener - 1].kind == .string and opener > 1;
    const before = if (convention) opener - 2 else opener - 1;
    const word = context.text(context.tokens[before]);

    const named = for (context.conventions.pointer_function_markers) |marker| {
        if (std.mem.eql(u8, function_word(marker), word)) break true;
    } else false;

    if (!named) return false;
    return !opens_a_signature_list(context, opener);
}

fn opens_a_signature_list(context: *const Context, opener: u32) bool {
    assert(opener < context.tokens.len);
    assert(context.tokens[opener].is_punctuation(.paren_open));

    const offset = context.tokens[opener].offset;
    const owner = support.signature_owner(context, offset) orelse return false;
    const function = owner.as_function() orelse return false;
    if (function.body() == null) return false;

    if (function.parameters_span()) |parameters| {
        if (parameters.offset == offset) return true;
    }

    const receiver = function.receiver() orelse return false;
    const close = context.pairs.partner_of(opener) orelse return false;
    const span = receiver.span();

    assert(close > opener);

    if (span.offset < offset) return false;
    return span.end() <= context.tokens[close].end();
}

fn opens_a_result_list(context: *const Context, opener: u32) bool {
    assert(opener < context.tokens.len);

    if (opener < 2) return false;
    if (!context.tokens[opener].is_punctuation(.paren_open)) return false;

    const arrowed = context.tokens[opener - 1].is_punctuation(.arrow);
    const close = if (arrowed) opener - 2 else opener - 1;
    if (!context.tokens[close].is_punctuation(.paren_close)) return false;

    const partner = context.pairs.partner_of(close) orelse return false;

    assert(partner < close);

    return opens_a_function_type(context, partner);
}

fn returned_by_a_function_type(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..types.function_type_scan_max) |_| {
        if (cursor == 0) return false;

        cursor -= 1;

        const token = context.tokens[cursor];

        if (token.closes_a_group()) {
            const partner = context.pairs.partner_of(cursor) orelse return false;

            assert(partner < cursor);

            if (opens_a_function_type(context, partner)) return true;

            cursor = partner;

            continue;
        }

        if (token.kind == .block_end) {
            if (context.front.language != .zig) return false;

            const partner = context.pairs.partner_of(cursor) orelse return false;

            assert(partner < cursor);

            const before = context.significant_before(partner) orelse return false;
            if (context.tokens[before].exact_kind(ZigKind) != .error_keyword) return false;

            cursor = before;

            continue;
        }

        if (!continues_a_return_type(context, token)) return false;
    }

    assert(cursor < index);

    return false;
}

fn continues_a_return_type(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    const continues = switch (token.kind) {
        .comment, .identifier => true,
        .keyword => |keyword| switch (keyword) {
            .constant, .mutable, .other => true,
            else => false,
        },
        .punctuation => |punctuation| switch (punctuation) {
            .ampersand, .arrow, .bang, .dot, .less, .star => true,
            .colon => token.length == Context.path_separator.len,
            .other => scan.word_in(&return_type_sigils, context.text(token)),
            else => false,
        },
        .block_end, .block_start, .newline, .number, .string => false,
    };

    if (continues) assert(token.kind != .string);

    return continues;
}

fn function_word(marker: []const u8) []const u8 {
    assert(marker.len > 0);

    const trimmed = std.mem.trimEnd(u8, marker, scan.ascii_whitespace);
    const opened = std.mem.endsWith(u8, trimmed, "(");
    const stripped = if (opened) trimmed[0 .. trimmed.len - 1] else trimmed;
    const word = std.mem.trimEnd(u8, stripped, scan.ascii_whitespace);

    assert(word.len > 0);
    assert(word.len <= marker.len);

    return word;
}

fn argument_of_a_boundary_call(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (context.conventions.pointer_boundary_markers.len == 0) return false;

    const opener = types.enclosing_group_opener(context, index) orelse return false;
    const token = context.tokens[opener];

    assert(opener < index);

    if (!token.is_punctuation(.paren_open)) return false;
    return types.line_marks_a_boundary(context, token.offset);
}

fn points_at_a_function(context: *const Context, rest: []const u8) bool {
    assert(rest.len > 0);
    assert(rest.len <= context.source.len);

    const pointee = pointee_of(rest) orelse return false;

    assert(rest[0] == '*');
    assert(pointee.len < rest.len);

    for (context.conventions.pointer_function_markers) |marker| {
        const word = function_word(marker);
        if (!std.mem.startsWith(u8, pointee, word)) continue;
        if (pointee.len == word.len) return true;
        if (!is_identifier_part(pointee[word.len])) return true;
    }

    return false;
}

fn spells_a_pointer(
    context: *const Context,
    imported: *const ImportedPointers,
    index: u32,
    text: []const u8,
) bool {
    assert(index < context.tokens.len);
    assert(text.len <= context.source.len);

    if (context.front.language == .python) {
        return python_spells_a_pointer(context, imported, index, text);
    }

    if (context.front.language == .rust) {
        if (rust_spells_a_pointer(context, index, text)) return true;
    }

    return names_a_pointer(context, text);
}

fn rust_spells_a_pointer(context: *const Context, index: u32, text: []const u8) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index < tokens.len);
    assert(text.len <= context.source.len);

    if (!rust_text_names_non_null(text)) return false;
    if (context.inside(.import, tokens[index].offset)) return false;

    if (context.significant_before(index)) |previous| {
        const before = tokens[previous];
        if (context.is_path_separator(before)) return false;

        if (context.is_path_separator(tokens[index])) {
            if (before.kind == .identifier) return false;
            if (before.closes_a_group()) return false;
            if (before.is_punctuation(.greater)) return false;
        }
    }

    return true;
}

fn rust_text_names_non_null(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var cursor: u32 = 0;

    if (std.mem.startsWith(u8, text, "::")) cursor = 2;

    for (0..rust_path_segments_max) |_| {
        cursor = skip_spaces(text, cursor);
        if (cursor >= text.len) return false;

        const length = types.identifier_length(text[cursor..]);
        if (length == 0) return false;

        const segment = text[cursor .. cursor + length];
        const after = skip_spaces(text, cursor + length);

        if (std.mem.eql(u8, segment, rust_non_null_name)) {
            if (after >= text.len) return false;
            if (text[after] == '<') return true;

            if (std.mem.startsWith(u8, text[after..], "::")) {
                const after_separator = skip_spaces(text, after + 2);
                const parametrized = after_separator < text.len and text[after_separator] == '<';
                if (parametrized) return true;
            }

            return false;
        }

        if (!std.mem.startsWith(u8, text[after..], "::")) return false;

        cursor = after + 2;
    }

    return false;
}

fn python_spells_a_pointer(
    context: *const Context,
    imported: *const ImportedPointers,
    index: u32,
    text: []const u8,
) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(context.front.language == .python);
    assert(text.len <= context.source.len);

    const token = tokens[index];

    if (token.is_punctuation(.paren_open)) {
        if (!python_parenthesized_from_address(context, imported, index)) return false;
        return !context.inside(.import, token.offset);
    }

    if (token.kind != .identifier) return false;

    const name = context.text(token);

    if (!python_pointer_candidate(context, imported, index, &.{ .name = name, .text = text })) {
        return false;
    }

    if (context.inside(.import, token.offset)) return false;

    switch (context.front.bindings()) {
        .python => |semantic| {
            if (semantic.reference_bound_named(token.span())) |reference_index| {
                const reference = semantic.reference_at(reference_index);
                if (reference.context == .store) return false;

                return python_binding_chain_spells_pointer(
                    context,
                    imported,
                    semantic,
                    .{ .bound = reference.resolution.bound, .index = index },
                    text,
                );
            }
        },
        .empty => {},
        else => unreachable,
    }

    if (precedes_assign(context, index)) return false;
    if (is_python_binding_site(context, imported, index)) return false;
    if (names_a_pointer(context, text)) return true;
    if (imported.names_wildcard_member(context, name)) return true;

    if (std.mem.eql(u8, name, ctypes_module)) {
        if (names_dotted_member(context, index, ctypes_module)) return true;
    }

    if (has_from_address_member(context, index)) {
        return is_ctypes_type_name(name);
    }

    return false;
}

fn python_pointer_candidate(
    context: *const Context,
    imported: *const ImportedPointers,
    index: u32,
    options: *const struct { name: []const u8, text: []const u8 },
) bool {
    assert(index < context.tokens.len);
    assert(options.name.len > 0);

    if (std.mem.eql(u8, options.name, ctypes_module)) return true;
    if (imported.alias_for_name(options.name) != null) return true;
    if (imported.member_for_name(options.name) != null) return true;
    if (imported.names_wildcard_member(context, options.name)) return true;
    if (names_a_pointer(context, options.text)) return true;
    return has_from_address_member(context, index);
}

fn python_binding_chain_spells_pointer(
    context: *const Context,
    imported: *const ImportedPointers,
    semantic: *const PythonSemantic,
    options: struct { bound: u32, index: u32 },
    text: []const u8,
) bool {
    assert(options.bound < semantic.count());
    assert(options.index < context.tokens.len);
    assert(text.len <= context.source.len);

    const token = context.tokens[options.index];
    var current = options.bound;

    for (0..semantic.count() + 1) |_| {
        const binding = semantic.at(current);

        if (python_binding_spells_pointer(context, imported, binding, options.index, text)) {
            return true;
        }

        const handler = enclosing_except_handler(context, binding.node) orelse return false;
        if (handler.span().contains(token.offset)) return false;

        const previous = binding.name_previous;
        if (previous >= semantic.count()) return false;

        assert(previous < current);

        current = previous;
    }

    return false;
}

fn python_binding_spells_pointer(
    context: *const Context,
    imported: *const ImportedPointers,
    binding: PythonSemantic.Binding,
    index: u32,
    text: []const u8,
) bool {
    assert(binding.name.end() <= context.source.len);
    assert(index < context.tokens.len);
    assert(text.len <= context.source.len);

    if (binding.kind == .class_definition) {
        if (!has_from_address_member(context, index)) return false;
        return python_is_ctypes_type(context, imported, .{ .class_node = binding.node });
    }

    if (binding.kind.imports()) {
        if (imported.member_for_binding(context, binding.name)) |member| {
            if (member.is_pointer) return true;
            return has_from_address_member(context, index);
        }

        if (imported.alias_for_binding(context, binding.name)) |_| {
            return imported.names_aliased_member(context, index);
        }

        if (std.mem.eql(u8, context.span_text(binding.name), ctypes_module)) {
            if (names_a_pointer(context, text)) return true;
            return names_dotted_member(context, index, ctypes_module);
        }

        return false;
    }

    if (binding.kind == .assignment) {
        if (has_from_address_member(context, index)) {
            if (enclosing_except_handler(context, binding.node) == null) {
                if (python_assignment_value_range(context, binding.node)) |range| {
                    return python_is_ctypes_type(context, imported, .{ .token_range = range });
                }
            }
        }
    }

    return false;
}

fn enclosing_except_handler(context: *const Context, node_index: u32) ?PythonView {
    assert(context.front.language == .python);
    assert(node_index <= context.front.node_count());

    if (node_index >= context.front.node_count()) return null;

    var current = context.view(node_index).python.parent();

    for (0..context.front.node_count()) |_| {
        const held = current orelse return null;

        switch (held.kind()) {
            .except_handler => return held,
            .async_function_def, .class_def, .function_def, .lambda, .module => return null,
            else => {},
        }

        current = held.parent();
    }

    return null;
}

fn python_parenthesized_from_address(
    context: *const Context,
    imported: *const ImportedPointers,
    open: u32,
) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    const close = context.pairs.partner_of(open) orelse return false;
    if (!has_from_address_member(context, close)) return false;
    if (open + 1 >= close) return false;

    return python_is_ctypes_type(context, imported, .{
        .token_range = .{ .end = close, .start = open + 1 },
    });
}

fn python_assignment_value_range(
    context: *const Context,
    node_index: u32,
) ?Context.TokenRange {
    assert(context.front.language == .python);

    if (node_index >= context.front.node_count()) return null;

    const assign = context.view(node_index).declaring_of().python.as_assign() orelse return null;
    const value = assign.value() orelse return null;
    const span = value.span();
    const start = context.lexer_index_from(span.offset);
    const end = context.lexer_index_from(span.end());
    if (start >= end) return null;

    assert(end <= context.tokens.len);

    return .{ .end = end, .start = start };
}

fn python_is_ctypes_type(
    context: *const Context,
    imported: *const ImportedPointers,
    initial: CtypesWork,
) bool {
    assert(context.front.language == .python);
    assert(imported.alias_count <= import_count_max);

    var state: CtypesState = .{};

    state.push_work(initial);

    for (0..ctypes_steps_max) |_| {
        if (state.work_count == 0) return false;

        state.work_count -= 1;

        switch (state.work[state.work_count]) {
            .class_node => |node| {
                if (!state.visit(node)) continue;

                push_class_bases(context, node, &state);
            },
            .token_range => |range| {
                if (step_ctypes_range(
                    context,
                    imported,
                    .{ .end = range.end, .start = range.start },
                    &state,
                )) return true;
            },
        }
    }

    return false;
}

fn node_listed(nodes: []const u32, target: u32) bool {
    assert(nodes.len <= ctypes_work_max);

    for (nodes) |held| {
        if (held == target) return true;
    }

    return false;
}

fn push_class_bases(
    context: *const Context,
    node: u32,
    state: *CtypesState,
) void {
    assert(state.work_count <= ctypes_work_max);
    assert(context.front.language == .python);
    assert(node <= context.front.node_count());

    if (node >= context.front.node_count()) return;

    const class_def = context.view(node).python.as_class() orelse return;
    var bases = class_def.bases();

    for (0..bases.remaining) |_| {
        const base = bases.next() orelse break;
        const span = base.span();
        const start = context.lexer_index_from(span.offset);
        const end = context.lexer_index_from(span.end());
        if (start >= end) continue;
        if (state.work_count >= ctypes_work_max) return;

        state.push_work(.{ .token_range = .{ .end = end, .start = start } });
    }
}

fn step_ctypes_range(
    context: *const Context,
    imported: *const ImportedPointers,
    range: struct { end: u32, start: u32 },
    state: *CtypesState,
) bool {
    const tokens = context.tokens;

    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var lo = stream.significant_next(
        tokens,
        .{ .from = range.start, .until = range.end },
    ) orelse return false;

    var hi = significant_end(tokens, .{ .limit = range.end, .start = lo });
    if (lo >= hi) return false;

    for (0..ctypes_work_max) |_| {
        if (!tokens[lo].is_punctuation(.paren_open)) break;

        const close = context.pairs.partner_of(lo) orelse break;
        if (close + 1 != hi) break;

        lo = stream.significant_next(
            tokens,
            .{ .from = lo + 1, .until = close },
        ) orelse return false;

        hi = significant_end(tokens, .{ .limit = close, .start = lo });
        if (lo >= hi) return false;
    }

    if (top_level_star(context, .{ .hi = hi, .start = lo })) |star| {
        state.push_work(.{ .token_range = .{ .end = star, .start = lo } });
        state.push_work(.{ .token_range = .{ .end = hi, .start = star + 1 } });

        return false;
    }

    return step_ctypes_atom(context, imported, .{ .end = hi, .start = lo }, state);
}

fn significant_end(tokens: []const Token, bounds: struct { limit: u32, start: u32 }) u32 {
    assert(bounds.start <= bounds.limit);
    assert(bounds.limit <= tokens.len);

    var end = bounds.limit;

    for (0..bounds.limit - bounds.start) |_| {
        if (Token.is_significant(tokens[end - 1].kind)) break;

        end -= 1;
    }

    assert(end >= bounds.start);

    return end;
}

fn top_level_star(context: *const Context, bounds: struct { hi: u32, start: u32 }) ?u32 {
    const tokens = context.tokens;

    assert(bounds.start < bounds.hi);
    assert(bounds.hi <= tokens.len);

    var depth: u32 = 0;

    for (bounds.start..bounds.hi) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];

        if (token.opens_a_group()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (!token.is_punctuation(.star)) continue;

        if (token.length == 1) {
            assert(index >= bounds.start);
            assert(index < bounds.hi);

            return index;
        }
    }

    return null;
}

fn step_ctypes_atom(
    context: *const Context,
    imported: *const ImportedPointers,
    range: struct { end: u32, start: u32 },
    state: *CtypesState,
) bool {
    const tokens = context.tokens;

    assert(range.start < range.end);
    assert(range.end <= tokens.len);

    if (tokens[range.start].kind != .identifier) return false;

    const after = stream.significant_next(tokens, .{ .from = range.start + 1, .until = range.end });

    if (after) |dot| {
        if (!tokens[dot].is_punctuation(.dot)) return false;

        return dotted_atom_is_ctypes_type(context, imported, .{
            .end = range.end,
            .head_index = range.start,
        });
    }

    const token = tokens[range.start];
    const name = context.text(token);

    switch (context.front.bindings()) {
        .python => |semantic| {
            if (semantic.reference_bound_named(token.span())) |reference_index| {
                const bound = semantic.reference_at(reference_index).resolution.bound;

                return step_ctypes_binding_chain(
                    context,
                    imported,
                    semantic,
                    .{ .bound = bound, .offset = token.offset },
                    state,
                );
            }
        },
        .empty => {},
        else => unreachable,
    }

    if (!is_ctypes_type_name(name)) return false;
    if (imported.has_member_named(name)) return true;
    if (imported.has_wildcard_for(ctypes_module)) return true;
    return imported.has_wildcard_for(ctypes_wintypes_module);
}

fn step_ctypes_binding_chain(
    context: *const Context,
    imported: *const ImportedPointers,
    semantic: *const PythonSemantic,
    options: struct { bound: u32, offset: u32 },
    state: *CtypesState,
) bool {
    assert(options.bound < semantic.count());
    assert(options.offset <= context.source.len);

    var current = options.bound;

    for (0..semantic.count() + 1) |_| {
        const binding = semantic.at(current);

        if (binding.kind.imports()) {
            if (imported.member_for_binding(context, binding.name) != null) return true;
        }

        if (binding.kind == .class_definition) {
            state.push_work(.{ .class_node = binding.node });

            return false;
        }

        if (binding.kind == .assignment) {
            if (enclosing_except_handler(context, binding.node) == null) {
                state.push_assignment(context, binding.node);

                return false;
            }
        }

        const handler = enclosing_except_handler(context, binding.node) orelse return false;
        if (handler.span().contains(options.offset)) return false;

        const previous = binding.name_previous;
        if (previous >= semantic.count()) return false;

        current = previous;
    }

    return false;
}

fn dotted_atom_is_ctypes_type(
    context: *const Context,
    imported: *const ImportedPointers,
    bounds: struct { end: u32, head_index: u32 },
) bool {
    const tokens = context.tokens;

    assert(bounds.head_index < bounds.end);
    assert(bounds.end <= tokens.len);

    const module = resolve_ctypes_module_at(
        context,
        imported,
        bounds.head_index,
    ) orelse return false;

    const dot = stream.significant_next(
        tokens,
        .{ .from = bounds.head_index + 1, .until = bounds.end },
    ) orelse return false;

    if (!tokens[dot].is_punctuation(.dot)) return false;

    const member_index = stream.significant_next(
        tokens,
        .{ .from = dot + 1, .until = bounds.end },
    ) orelse return false;

    if (tokens[member_index].kind != .identifier) return false;

    const member = context.text(tokens[member_index]);

    const rest = stream.significant_next(tokens, .{
        .from = member_index + 1,
        .until = bounds.end,
    });

    if (rest) |dot_two| {
        if (!std.mem.eql(u8, module, ctypes_module)) return false;
        if (!std.mem.eql(u8, member, wintypes_submodule)) return false;
        if (!tokens[dot_two].is_punctuation(.dot)) return false;

        const leaf_index = stream.significant_next(
            tokens,
            .{ .from = dot_two + 1, .until = bounds.end },
        ) orelse return false;

        if (tokens[leaf_index].kind != .identifier) return false;

        return stream.significant_next(tokens, .{
            .from = leaf_index + 1,
            .until = bounds.end,
        }) == null;
    }

    if (std.mem.eql(u8, module, ctypes_wintypes_module)) return true;
    return is_ctypes_type_name(member);
}

fn resolve_ctypes_module_at(
    context: *const Context,
    imported: *const ImportedPointers,
    head_index: u32,
) ?[]const u8 {
    const tokens = context.tokens;

    assert(head_index < tokens.len);
    assert(tokens[head_index].kind == .identifier);

    const token = tokens[head_index];

    switch (context.front.bindings()) {
        .python => |semantic| {
            if (semantic.reference_bound_named(token.span())) |reference_index| {
                const bound = semantic.reference_at(reference_index).resolution.bound;

                return resolve_ctypes_module_bound(
                    context,
                    imported,
                    semantic,
                    .{ .bound = bound, .offset = token.offset },
                );
            }
        },
        .empty => {},
        else => unreachable,
    }

    const name = context.text(token);
    if (std.mem.eql(u8, name, ctypes_module)) return ctypes_module;
    if (imported.alias_for_name(name)) |alias| return alias.module;
    return null;
}

fn resolve_ctypes_module_bound(
    context: *const Context,
    imported: *const ImportedPointers,
    semantic: *const PythonSemantic,
    options: struct { bound: u32, offset: u32 },
) ?[]const u8 {
    assert(options.bound < semantic.count());
    assert(options.offset <= context.source.len);

    var current = options.bound;

    for (0..semantic.count() + 1) |_| {
        const binding = semantic.at(current);

        if (binding.kind.imports()) {
            if (imported.alias_for_binding(context, binding.name)) |alias| {
                return alias.module;
            }

            if (std.mem.eql(u8, context.span_text(binding.name), ctypes_module)) {
                return ctypes_module;
            }

            return null;
        }

        const handler = enclosing_except_handler(context, binding.node) orelse return null;
        if (handler.span().contains(options.offset)) return null;

        const previous = binding.name_previous;
        if (previous >= semantic.count()) return null;

        current = previous;
    }

    return null;
}

fn is_ctypes_type_name(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (scan.word_in(&python_ctypes_class_bases, name)) return true;
    if (scan.word_in(&python_ctypes_type_names, name)) return true;
    if (scan.word_in(&python_ctypes_bare_pointers, name)) return true;
    return std.mem.eql(u8, name, "c_void_p");
}

fn has_from_address_member(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(context.front.language == .python);

    const dot = context.significant_after(index) orelse return false;
    if (!tokens[dot].is_punctuation(.dot)) return false;

    const member = context.significant_after(dot) orelse return false;
    if (tokens[member].kind != .identifier) return false;
    return std.mem.eql(u8, context.text(tokens[member]), from_address_name);
}

fn report_python_quoted_annotations(
    context: *const Context,
    sink: *Sink,
    imported: *const ImportedPointers,
) void {
    assert(imported.alias_count <= import_count_max);
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.front.language != .python) return;

    var functions = context.views(.function);

    for (0..functions.remaining) |_| {
        const view = functions.next() orelse break;

        report_python_function_annotations(context, sink, imported, view);
    }

    var declarations = context.views(.declaration);

    for (0..declarations.remaining) |_| {
        const view = declarations.next() orelse break;
        const assign = view.python.as_assign() orelse continue;
        const annotation = assign.annotation() orelse continue;

        if (view.as_declaration()) |declaration| {
            if (declaration.name_token()) |name_token| {
                if (exempts_the_name(context, context.front_text(name_token))) continue;
            }
        }

        scan_python_annotation_strings(context, sink, imported, annotation.span());
    }
}

fn report_python_function_annotations(
    context: *const Context,
    sink: *Sink,
    imported: *const ImportedPointers,
    view: View,
) void {
    assert(imported.alias_count <= import_count_max);
    assert(view.category() == .function);

    if (view.as_function()) |callable| {
        var parameters = callable.parameters();

        for (0..scylla.limits.parameter_count_max) |_| {
            const parameter = parameters.next() orelse break;
            const span = parameter.type_span orelse continue;

            if (parameter.name) |name_token| {
                if (exempts_the_name(context, context.front_text(name_token))) continue;
            }

            scan_python_annotation_strings(context, sink, imported, span);
        }
    }

    const fn_def = view.python.as_function() orelse return;

    if (fn_def.returns_annotation()) |returned| {
        scan_python_annotation_strings(context, sink, imported, returned.span());
    }
}

fn scan_python_annotation_strings(
    context: *const Context,
    sink: *Sink,
    imported: *const ImportedPointers,
    span: Span,
) void {
    assert(span.end() <= context.source.len);
    assert(imported.alias_count <= import_count_max);

    const tokens = context.tokens_in(span);
    var stack: QuotedStack = .empty;
    var name_previous: []const u8 = "";

    for (tokens) |token| {
        if (token.kind == .identifier) {
            name_previous = context.text(token);

            continue;
        }

        if (token.is_punctuation(.bracket_open)) {
            stack.push(quoted_bracket_frame(name_previous));
            name_previous = "";

            continue;
        }

        if (token.is_punctuation(.paren_open)) {
            stack.push(.other);
            name_previous = "";

            continue;
        }

        if (token.is_punctuation(.bracket_close)) {
            stack.pop();
            name_previous = "";

            continue;
        }

        if (token.is_punctuation(.paren_close)) {
            stack.pop();
            name_previous = "";

            continue;
        }

        if (token.is_punctuation(.comma)) {
            stack.comma();
            name_previous = "";

            continue;
        }

        name_previous = "";

        if (token.kind != .string) continue;
        if (stack.in_value_position()) continue;

        const inner = python_unquoted_string_span(context.source, token.span()) orelse continue;

        scan_python_quoted_type(context, sink, imported, inner);
    }
}

fn quoted_bracket_frame(name: []const u8) QuotedFrame {
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, name, "Literal")) return .literal;
    if (std.mem.eql(u8, name, "Annotated")) return .annotated;
    return .other;
}

fn python_unquoted_string_span(source: []const u8, span: Span) ?Span {
    assert(span.end() <= source.len);
    assert(source.len <= std.math.maxInt(u32));

    const raw = span.text(source);
    if (raw.len < 2) return null;

    var quote_offset: u32 = 0;

    for (0..2) |_| {
        if (quote_offset >= raw.len) return null;

        const byte = raw[quote_offset];
        if (byte == '"') break;
        if (byte == '\'') break;

        const lower = std.ascii.toLower(byte);
        if (lower != 'r') {
            if (lower != 'u') return null;
        }

        quote_offset += 1;
    }

    if (quote_offset >= raw.len) return null;

    const quote = raw[quote_offset];
    if (quote != '"') {
        if (quote != '\'') return null;
    }

    const rest = raw[quote_offset..];
    const triple = rest.len >= 6 and rest[1] == quote and rest[2] == quote and
        rest[rest.len - 1] == quote and rest[rest.len - 2] == quote and
        rest[rest.len - 3] == quote;

    const delim: u32 = if (triple) 3 else 1;
    if (rest.len < delim * 2) return null;
    if (rest[rest.len - 1] != quote) return null;

    const inner_length: u32 = @intCast(rest.len - delim * 2);

    return .{ .length = inner_length, .offset = span.offset + quote_offset + delim };
}

fn scan_python_quoted_type(
    context: *const Context,
    sink: *Sink,
    imported: *const ImportedPointers,
    inner: Span,
) void {
    assert(inner.end() <= context.source.len);
    assert(imported.alias_count <= import_count_max);

    const text = inner.text(context.source);
    var stack: QuotedStack = .empty;
    var name_last: []const u8 = "";
    var cursor: u32 = 0;

    for (0..text.len) |_| {
        if (cursor >= text.len) break;

        const byte = text[cursor];

        if (step_quoted_punctuation(&stack, byte, name_last)) {
            name_last = "";
            cursor += 1;

            continue;
        }

        if (!is_quoted_identifier_start(byte)) {
            if (!scan.is_ascii_whitespace(byte)) name_last = "";

            cursor += 1;

            continue;
        }

        const start = cursor;
        const length = types.identifier_length(text[start..]);

        assert(length > 0);

        const head = text[start .. start + length];

        name_last = head;
        cursor = start + length;

        if (stack.in_value_position()) continue;

        const matched_end = match_quoted_pointer(context, imported, text, &.{
            .after_head = cursor,
            .head = head,
        }) orelse continue;

        const span: Span = .{ .length = matched_end - start, .offset = inner.offset + start };

        sink.report(span, raw_message);
        cursor = matched_end;
        name_last = "";
    }
}

fn is_quoted_identifier_start(byte: u8) bool {
    if (std.ascii.isDigit(byte)) return false;
    return is_identifier_part(byte);
}

fn step_quoted_punctuation(stack: *QuotedStack, byte: u8, name_last: []const u8) bool {
    assert(stack.depth <= quoted_depth_max);
    assert(name_last.len <= std.math.maxInt(u32));

    switch (byte) {
        '[' => stack.push(quoted_bracket_frame(name_last)),
        '(' => stack.push(.other),
        ']', ')' => stack.pop(),
        ',' => stack.comma(),
        else => return false,
    }

    return true;
}

fn match_quoted_pointer(
    context: *const Context,
    imported: *const ImportedPointers,
    text: []const u8,
    options: *const struct { after_head: u32, head: []const u8 },
) ?u32 {
    assert(options.after_head <= text.len);
    assert(options.head.len > 0);

    const after_space = skip_spaces(text, options.after_head);

    if (after_space < text.len) {
        if (text[after_space] == '.') {
            return match_quoted_dotted_pointer(context, imported, text, &.{
                .dot = after_space,
                .head = options.head,
            });
        }
    }

    if (quoted_bare_is_pointer(context, imported, options.head)) return options.after_head;
    return null;
}

fn match_quoted_dotted_pointer(
    context: *const Context,
    imported: *const ImportedPointers,
    text: []const u8,
    options: *const struct { dot: u32, head: []const u8 },
) ?u32 {
    assert(options.dot < text.len);
    assert(text[options.dot] == '.');
    assert(options.head.len > 0);

    const member_start = skip_spaces(text, options.dot + 1);
    if (member_start >= text.len) return null;

    const member_length = types.identifier_length(text[member_start..]);
    if (member_length == 0) return null;

    const member = text[member_start .. member_start + member_length];
    const member_end = member_start + member_length;
    const module = quoted_module_of(context, imported, options.head) orelse return null;

    assert(member_end <= text.len);

    if (names_a_member(context, &.{ .member = member, .module = module })) return member_end;

    if (!std.mem.eql(u8, module, ctypes_module)) return null;
    if (!std.mem.eql(u8, member, wintypes_submodule)) return null;

    const dot_two = skip_spaces(text, member_end);
    if (dot_two >= text.len) return null;
    if (text[dot_two] != '.') return null;

    const leaf_start = skip_spaces(text, dot_two + 1);
    if (leaf_start >= text.len) return null;

    const leaf_length = types.identifier_length(text[leaf_start..]);
    if (leaf_length == 0) return null;

    const leaf = text[leaf_start .. leaf_start + leaf_length];

    if (!names_a_member(context, &.{ .member = leaf, .module = ctypes_wintypes_module })) {
        return null;
    }

    const leaf_end = leaf_start + leaf_length;

    assert(leaf_end <= text.len);

    return leaf_end;
}

fn quoted_module_of(
    context: *const Context,
    imported: *const ImportedPointers,
    head: []const u8,
) ?[]const u8 {
    assert(head.len > 0);
    assert(imported.alias_count <= import_count_max);

    if (imported.alias_for_name(head)) |alias| return alias.module;
    if (!std.mem.eql(u8, head, ctypes_module)) return null;
    if (python_name_shadowed_non_ctypes(context, imported, head)) return null;
    return ctypes_module;
}

fn quoted_bare_is_pointer(
    context: *const Context,
    imported: *const ImportedPointers,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(imported.member_count <= import_count_max);

    if (imported.member_for_name(name)) |member| return member.is_pointer;
    if (python_name_shadowed_non_ctypes(context, imported, name)) return false;
    if (imported.names_wildcard_member(context, name)) return true;
    return names_a_pointer(context, name);
}

fn python_name_shadowed_non_ctypes(
    context: *const Context,
    imported: *const ImportedPointers,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(context.front.language == .python);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        .empty => return false,
        else => unreachable,
    };

    const memo = &context.type_memo().shadowed;
    if (memo.find(.{ .text = name })) |shadowed| return shadowed.*;

    var candidates = context.names().bindings_named(name);
    var shadowed = false;

    for (0..semantic.count()) |_| {
        const binding = semantic.at(candidates.next() orelse break);
        if (!std.mem.eql(u8, context.span_text(binding.name), name)) continue;
        if (enclosing_except_handler(context, binding.node) != null) continue;

        shadowed = !names_ctypes(context, imported, &binding);
        if (!shadowed) break;
    }

    return memo.insert(.{ .text = name }, shadowed).*;
}

fn names_ctypes(
    context: *const Context,
    imported: *const ImportedPointers,
    binding: *const PythonSemantic.Binding,
) bool {
    assert(binding.name.end() <= context.source.len);
    assert(imported.alias_count <= import_count_max);

    if (!binding.kind.imports()) return false;
    if (imported.member_for_binding(context, binding.name) != null) return true;
    if (imported.alias_for_binding(context, binding.name) != null) return true;
    return std.mem.eql(u8, context.span_text(binding.name), ctypes_module);
}

fn skip_spaces(text: []const u8, start: u32) u32 {
    assert(start <= text.len);
    assert(text.len <= std.math.maxInt(u32));

    var cursor = start;

    for (0..text.len - start) |_| {
        if (cursor >= text.len) break;
        if (!scan.is_ascii_whitespace(text[cursor])) break;

        cursor += 1;
    }

    assert(cursor >= start);
    assert(cursor <= text.len);

    return cursor;
}

fn python_bindings_are_sorted(context: *const Context) bool {
    assert(context.front.language == .python);
    assert(context.source.len <= std.math.maxInt(u32));

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        .empty => return true,
        else => unreachable,
    };

    const bindings = semantic.binding_slice();
    if (bindings.len < 2) return true;

    for (1..bindings.len) |position| {
        if (bindings[position].name.offset < bindings[position - 1].name.offset) return false;
    }

    return true;
}

fn binding_offset_before(offset: u32, binding: PythonSemantic.Binding) bool {
    assert(binding.name.length <= std.math.maxInt(u32) - binding.name.offset);

    return binding.name.offset < offset;
}

fn is_python_binding_site(
    context: *const Context,
    imported: *const ImportedPointers,
    index: u32,
) bool {
    assert(index < context.tokens.len);
    assert(context.front.language == .python);

    const token = context.tokens[index];

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        .empty => return false,
        else => unreachable,
    };

    const bindings = semantic.binding_slice();

    if (imported.bindings_sorted) {
        const start = std.sort.partitionPoint(
            PythonSemantic.Binding,
            bindings,
            token.offset,
            binding_offset_before,
        );

        assert(start <= bindings.len);

        for (bindings[start..]) |binding| {
            if (binding.name.offset > token.offset) return false;
            if (binding.name.length == token.length) return true;
        }

        return false;
    }

    for (bindings) |binding| {
        if (binding.name.offset != token.offset) continue;
        if (binding.name.length == token.length) return true;
    }

    return false;
}

fn precedes_assign(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.front.language == .python);

    const next = context.significant_after(index) orelse return false;
    return context.tokens[next].is_punctuation(.assign);
}

fn names_a_pointer(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);

    for (context.conventions.pointer_unsafe_names) |name| {
        assert(name.len > 0);

        if (!types.names_exactly(&.{ .name = name, .text = text })) continue;

        assert(text.len >= name.len);

        return true;
    }

    if (context.front.language == .odin) {
        for (odin_cstring_names) |name| {
            if (types.names_exactly(&.{ .name = name, .text = text })) return true;
        }

        return false;
    }

    if (context.front.language == .zig) {
        return types.names_exactly(&.{ .name = zig_pointer_from_integer_name, .text = text });
    }

    if (context.front.language != .python) return false;

    for (python_ctypes_bare_pointers) |name| {
        if (types.names_exactly(&.{ .name = name, .text = text })) return true;
    }

    const prefix = ctypes_module ++ ".";

    if (std.mem.startsWith(u8, text, prefix)) {
        const member_text = text[prefix.len..];

        for (python_ctypes_extra_members) |member| {
            if (types.names_exactly(&.{ .name = member, .text = member_text })) return true;
        }
    }

    return false;
}

fn opens_with_a_raw_prefix(context: *const Context, rest: []const u8) bool {
    assert(rest.len <= context.source.len);

    for (context.conventions.pointer_raw_prefixes) |prefix| {
        if (!opens_with(&.{ .prefix = prefix, .rest = rest })) continue;

        assert(rest.len >= prefix.len);

        return true;
    }

    return false;
}

fn opens_with(options: *const struct { prefix: []const u8, rest: []const u8 }) bool {
    assert(options.prefix.len > 0);

    if (!std.mem.startsWith(u8, options.rest, options.prefix)) return false;
    if (!is_identifier_part(options.prefix[options.prefix.len - 1])) return true;

    assert(options.rest.len >= options.prefix.len);

    if (options.rest.len == options.prefix.len) return true;
    return !is_identifier_part(options.rest[options.prefix.len]);
}

fn raw_sigil_length(context: *const Context, rest: []const u8) ?u32 {
    assert(rest.len <= context.source.len);

    for (context.conventions.pointer_raw_prefixes) |prefix| {
        if (!opens_with(&.{ .prefix = prefix, .rest = rest })) continue;
        if (prefix[0] == '[') return types.group_length(rest);

        assert(rest.len >= prefix.len);

        return @intCast(prefix.len);
    }

    return null;
}

fn opens_a_multilevel_pointer(context: *const Context, rest: []const u8) bool {
    assert(rest.len > 0);
    assert(rest.len <= context.source.len);

    const length = raw_sigil_length(context, rest) orelse return false;

    assert(length <= rest.len);

    const pointee = types.pointer_qualifiers_skipped(rest[length..]);

    assert(pointee.len < rest.len);

    return opens_with_a_raw_prefix(context, pointee);
}

fn follows_a_raw_prefix(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const line = context.line_span(context.line_of(token.offset));
    const before = context.source[line.offset..token.offset];
    const trimmed = std.mem.trimEnd(u8, before, scan.ascii_whitespace);

    assert(line.offset <= token.offset);
    assert(trimmed.len <= before.len);

    for (context.conventions.pointer_raw_prefixes) |prefix| {
        if (std.mem.endsWith(u8, trimmed, prefix)) return true;
    }

    return follows_a_raw_bracket(context, index);
}

fn follows_a_raw_bracket(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    var cursor = index;

    for (0..types.pointer_qualifiers_max) |_| {
        if (cursor == 0) return false;

        cursor -= 1;

        const token = context.tokens[cursor];
        if (token.is_punctuation(.bracket_close)) return closes_a_raw_sigil(context, cursor);

        if (token.is_punctuation(.paren_close)) {
            const partner = context.pairs.partner_of(cursor) orelse return false;
            if (partner == 0) return false;

            const word = context.text(context.tokens[partner - 1]);
            if (!scan.word_in(&types.pointer_qualifier_groups, word)) return false;

            cursor = partner - 1;

            continue;
        }

        if (!qualifies_a_pointer(context, token)) return false;
    }

    assert(cursor < index);

    return false;
}

fn closes_a_raw_sigil(context: *const Context, close: u32) bool {
    assert(close < context.tokens.len);
    assert(context.tokens[close].is_punctuation(.bracket_close));

    const open = context.pairs.partner_of(close) orelse return false;
    const rest = rest_of_line(context, context.tokens[open]);
    const length = raw_sigil_length(context, rest) orelse return false;

    assert(open < close);

    return context.tokens[open].offset + length == context.tokens[close].end();
}

fn qualifies_a_pointer(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    const text = context.text(token);

    assert(text.len == token.length);

    if (std.mem.eql(u8, text, optional_sigil)) return true;
    return scan.word_in(&types.pointer_qualifier_words, text);
}

fn names_a_pointee(context: *const Context, rest: []const u8) bool {
    assert(rest.len <= context.source.len);

    const markers = context.conventions.pointer_pointee_markers;
    if (markers.len == 0) return false;

    const pointee = pointee_of(rest) orelse return false;

    assert(rest[0] == '*');
    assert(pointee.len < rest.len);

    for (markers) |marker| {
        if (opens_with(&.{ .prefix = marker, .rest = pointee })) return true;
    }

    return false;
}

fn pointee_of(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "*")) return null;

    assert(text[0] == '*');

    const pointee = types.pointer_qualifiers_skipped(text[1..]);

    assert(pointee.len < text.len);

    return pointee;
}

fn opens_a_block(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    if (index + 1 >= context.tokens.len) return false;

    assert(context.tokens[index + 1].offset >= context.tokens[index].offset);

    return context.tokens[index + 1].kind == .block_start;
}

fn declares(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].length > 0);

    for (context.tokens[index + 1 ..], index + 1..) |token, position| {
        if (token.is_keyword(.function)) {
            if (position + 1 >= context.tokens.len) return true;
            return !context.tokens[position + 1].is_punctuation(.paren_open);
        }

        if (token.is_keyword(.@"struct")) return true;
        if (token.is_keyword(.import)) return true;
        if (!token.is_keyword(.other)) return false;
    }

    return false;
}

fn import_keyword_after(context: *const Context, from: u32) ?u32 {
    assert(from < context.tokens.len);

    const end = stream.statement_end(context.tokens, from + 1);

    assert(end > from);

    const keyword: u32 = for (context.tokens[from + 1 .. end], from + 1..) |token, position| {
        if (!token.is_keyword(.import)) continue;
        if (position == from + 1) return null;
        if (std.mem.eql(u8, context.text(token), import_word)) break @intCast(position);
    } else return null;

    assert(keyword > from + 1);
    assert(keyword < end);

    return keyword;
}

fn opens_an_import_entry(context: *const Context, index: u32) bool {
    assert(index > 0);
    assert(index < context.tokens.len);

    const previous = context.significant_before(index) orelse return false;
    const before = context.tokens[previous];
    if (before.is_keyword(.import)) return true;
    if (before.is_punctuation(.comma)) return true;
    return before.is_punctuation(.paren_open);
}

fn dotted_path_end(context: *const Context, options: struct { end: u32, start: u32 }) u32 {
    assert(options.start < options.end);
    assert(options.end <= context.tokens.len);

    const tokens = context.tokens;
    var last = options.start;

    for (options.start..options.end) |_| {
        const dot = stream.significant_next(
            tokens,
            .{ .from = last + 1, .until = options.end },
        ) orelse break;

        if (!tokens[dot].is_punctuation(.dot)) break;

        const next = stream.significant_next(
            tokens,
            .{ .from = dot + 1, .until = options.end },
        ) orelse break;

        if (tokens[next].kind != .identifier) break;

        last = next;
    }

    assert(last < options.end);

    return last;
}

fn alias_after(context: *const Context, options: struct { end: u32, last: u32 }) ?u32 {
    assert(options.last < options.end);
    assert(options.end <= context.tokens.len);

    const tokens = context.tokens;

    const keyword = stream.significant_next(
        tokens,
        .{ .from = options.last + 1, .until = options.end },
    ) orelse return null;

    if (!std.mem.eql(u8, context.text(tokens[keyword]), alias_word)) return null;

    const name = stream.significant_next(
        tokens,
        .{ .from = keyword + 1, .until = options.end },
    ) orelse return null;

    if (tokens[name].kind != .identifier) return null;

    assert(name < options.end);

    return name;
}

fn names_dotted_member(context: *const Context, index: u32, module: []const u8) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(module.len > 0);

    if (tokens[index].kind != .identifier) return false;

    const dot = context.significant_after(index) orelse return false;
    if (!tokens[dot].is_punctuation(.dot)) return false;

    const member_index = context.significant_after(dot) orelse return false;
    if (tokens[member_index].kind != .identifier) return false;

    return matches_module_member(
        context,
        &.{ .member = context.text(tokens[member_index]), .module = module },
        member_index,
    );
}

fn matches_module_member(
    context: *const Context,
    options: *const struct { member: []const u8, module: []const u8 },
    member_index: u32,
) bool {
    const tokens = context.tokens;

    assert(options.module.len > 0);
    assert(options.member.len > 0);
    assert(member_index < tokens.len);

    if (names_a_member(context, &.{ .member = options.member, .module = options.module })) {
        return true;
    }

    if (std.mem.eql(u8, options.module, ctypes_module)) {
        if (has_from_address_member(context, member_index)) return true;

        if (std.mem.eql(u8, options.member, wintypes_submodule)) {
            const dot = context.significant_after(member_index) orelse return false;
            if (!tokens[dot].is_punctuation(.dot)) return false;

            const leaf_index = context.significant_after(dot) orelse return false;
            if (tokens[leaf_index].kind != .identifier) return false;

            const leaf = context.text(tokens[leaf_index]);
            if (names_a_member(context, &.{ .member = leaf, .module = ctypes_wintypes_module })) {
                return true;
            }

            return has_from_address_member(context, leaf_index);
        }
    }

    if (std.mem.eql(u8, options.module, ctypes_wintypes_module)) {
        return has_from_address_member(context, member_index);
    }

    return false;
}

fn holds_a_pointer_name(context: *const Context, module: []const u8) bool {
    assert(module.len > 0);

    if (context.front.language == .python) {
        if (std.mem.eql(u8, module, ctypes_wintypes_module)) return true;
    }

    for (context.conventions.pointer_unsafe_names) |name| {
        if (name.len <= module.len + 1) continue;
        if (!std.mem.startsWith(u8, name, module)) continue;

        assert(name.len > module.len);

        if (name[module.len] == '.') return true;
    }

    return false;
}

fn names_a_member(
    context: *const Context,
    options: *const struct { member: []const u8, module: []const u8 },
) bool {
    assert(options.member.len > 0);
    assert(options.module.len > 0);

    for (context.conventions.pointer_unsafe_names) |name| {
        if (name.len != options.module.len + 1 + options.member.len) continue;
        if (!std.mem.startsWith(u8, name, options.module)) continue;
        if (name[options.module.len] != '.') continue;
        if (std.mem.endsWith(u8, name, options.member)) return true;
    }

    if (std.mem.eql(u8, options.module, ctypes_module)) {
        return scan.word_in(&python_ctypes_extra_members, options.member);
    }

    if (std.mem.eql(u8, options.module, ctypes_wintypes_module)) {
        return scan.word_in(&python_wintypes_pointers, options.member);
    }

    return false;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a pointer reports the same under crlf as under lf" {
    const unix = "package fixture\n\nfunc read() int {\n\tvar address uintptr\n\treturn 0\n}\n";

    const windows = "package fixture\r\n\r\nfunc read() int {\r\n\tvar address uintptr\r\n" ++
        "\treturn 0\r\n}\r\n";

    var unix_findings = try testing.analyze(@This(), .go, unix);
    defer unix_findings.deinit();

    var windows_findings = try testing.analyze(@This(), .go, windows);
    defer windows_findings.deinit();

    try std.testing.expect(unix_findings.count() > 0);
    try std.testing.expectEqual(unix_findings.count(), windows_findings.count());

    for (0..unix_findings.count()) |index| {
        const unix_message = unix_findings.message(@intCast(index));

        try std.testing.expectEqualStrings(unix_message, windows_findings.message(@intCast(index)));
    }
}

test "an audited unsafe block is quiet" {
    const source = "fn read() {\n    // SAFETY: the pointer comes from a Vec.\n" ++
        "                       let value = unsafe {\n        get()\n    };\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "an opaque pointer at a platform boundary is quiet" {
    const source = "const Env = opaque {\n    pub fn take(address: *anyopaque) void {\n" ++
        "    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a pointer in a multi-line c abi signature is at the boundary" {
    const source = "pub fn write(\n    target: [*]u8,\n    count: usize,\n" ++
        ") callconv(.c) void {\n    _ = target;\n    _ = count;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "an opaque pointer outside a platform boundary is reported" {
    try expect_count(.zig, "const Env = struct {\n    address: *anyopaque,\n};\n", 1);
}

test "an opaque pointer parameter is reported off a boundary" {
    const source = "const Env = struct {\n    pub fn take(address: *anyopaque) void {\n" ++
        "    }\n};\n";

    const exported = "export fn take(address: *anyopaque) void {\n}\n";

    try expect_count(.zig, source, 1);
    try testing.expect_quiet(@This(), .zig, exported);
}

test "a raw pointer local is reported" {
    const source = "fn read() -> u32 {\n    let buffer: *const u8 = core::ptr::null();\n" ++
        "    return 0;\n}\n";

    try expect_count(.rust, source, 1);
}

test "a function a macro takes as input has the signature the macro gives it" {
    const source = "ffi_fn! {\n    fn take(pattern: *const c_char) -> *const Regex {\n" ++
        "        work()\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a pointer in the body of a macro input or under a configuration gate reports" {
    const body = "ffi_fn! {\n    fn take(pattern: Pattern) -> u32 {\n        let held = " ++
        "pattern as *const u8;\n        0\n    }\n}\n";

    const gated = "cfg_io! {\n    fn take(pattern: *const u8) -> u32 {\n        0\n    }\n}\n";

    try expect_count(.rust, body, 1);
    try expect_count(.rust, gated, 1);
}

test "a raw pointer parameter is reported off an extern boundary" {
    const source = "fn read(buffer: *const u8) -> u32 {\n    return 0;\n}\n";
    const foreign = "extern \"C\" fn read(buffer: *const u8) -> u32 {\n    return 0;\n}\n";

    try expect_count(.rust, source, 1);
    try testing.expect_quiet(@This(), .rust, foreign);
}

test "a local typed as the return type is still reported" {
    const source = "fn read() -> *const u8 {\n    let held: *const u8 = core::ptr::null();\n" ++
        "held\n}\n";

    try expect_count(.rust, source, 2);
}

test "a callback context is the other half of a callback" {
    const source = "const Env = struct {\n    user_data: ?*anyopaque,\n    ctx: *anyopaque,\n};\n";
    const named = "const Env = struct {\n    buffer: *anyopaque,\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
    try expect_count(.zig, named, 1);
}

test "an odin procedure without a body declares a signature defined elsewhere" {
    const declared = "offset_of :: proc{offset_of_selector}\n\n" ++
        "offset_of_selector :: proc(selector: $T) -> uintptr ---\n\n" ++
        "raw_data :: proc(\n    value: []$E,\n) -> [^]E ---\n";

    const defined = "raw_data :: proc(value: []u8) -> [^]u8 {\n    return nil\n}\n";

    try testing.expect_quiet(@This(), .odin, declared);
    try expect_count(.odin, defined, 1);
}

test "a function handed to a vtable takes the vtable's pointer types" {
    const vtable = "fn allocator(arena: *Arena) Allocator {\n" ++
        "    return .{ .ptr = arena, .vtable = &.{ .alloc = alloc } };\n}\n\n" ++
        "fn alloc(context: *anyopaque, length: usize) ?[*]u8 {\n    return null;\n}\n";

    const called = "fn read(arena: *Arena) void {\n    _ = alloc(arena, 1);\n}\n\n" ++
        "fn alloc(context: *anyopaque, length: usize) ?[*]u8 {\n    return null;\n}\n";

    try testing.expect_quiet(@This(), .zig, vtable);
    try expect_count(.zig, called, 1);
}

test "a discarded parameter fills the signature it is handed" {
    const discarded = "fn seek(_: ?*anyopaque, offset: i64) void {\n    _ = offset;\n}\n";

    const named = "fn seek(handle: ?*anyopaque, offset: i64) void {\n    _ = handle;\n" ++
        "    _ = offset;\n}\n";

    try testing.expect_quiet(@This(), .zig, discarded);
    try expect_count(.zig, named, 1);
}

test "a prong of a switch that fills a field hands the function over" {
    const field = "fn benchmark(mode: Mode) Benchmark {\n    return .init(.{\n" ++
        "        .step = switch (mode) {\n            .simd => step_simd,\n" ++
        "            .table => step_table,\n        },\n    });\n}\n\n" ++
        "fn step_simd(ptr: *anyopaque) void {\n    _ = ptr;\n}\n\n" ++
        "fn step_table(ptr: *anyopaque) void {\n    _ = ptr;\n}\n";

    const aliased = "fn run(mode: Mode) void {\n    const step = switch (mode) {\n" ++
        "        .simd => step_simd,\n    };\n    _ = step;\n}\n\n" ++
        "fn step_simd(ptr: *anyopaque) void {\n    _ = ptr;\n}\n";

    try testing.expect_quiet(@This(), .zig, field);
    try expect_count(.zig, aliased, 1);
}

test "a prong of a switch nested in a prong hands the function over" {
    const field = "fn benchmark(mode: Mode, width: Width) Benchmark {\n    return .init(.{\n" ++
        "        .step = switch (mode) {\n            .simd => switch (width) {\n" ++
        "                .wide => step_simd,\n                .narrow => step_simd,\n" ++
        "            },\n        },\n    });\n}\n\n" ++
        "fn step_simd(ptr: *anyopaque) void {\n    _ = ptr;\n}\n";

    const aliased = "fn run(mode: Mode, width: Width) void {\n    const step = switch (mode) {\n" ++
        "        .simd => switch (width) {\n            .wide => step_simd,\n        },\n" ++
        "    };\n    _ = step;\n}\n\n" ++
        "fn step_simd(ptr: *anyopaque) void {\n    _ = ptr;\n}\n";

    try testing.expect_quiet(@This(), .zig, field);
    try expect_count(.zig, aliased, 1);
}

test "a function named through its anonymous container is handed over" {
    const handed = "fn open(grid: *Grid) void {\n    grid.open(struct {\n" ++
        "        fn ready(ptr: *anyopaque) void {\n            _ = ptr;\n        }\n" ++
        "    }.ready);\n}\n";

    const called = "const Ready = struct {\n    fn ready(ptr: *anyopaque) void {\n" ++
        "        _ = ptr;\n    }\n};\n\nfn open(grid: *Grid) void {\n" ++
        "    Ready.ready(grid);\n}\n";

    try testing.expect_quiet(@This(), .zig, handed);
    try expect_count(.zig, called, 1);
}

test "a function named through its parenthesized anonymous container is handed over" {
    const field = "fn open(loop: *Loop) void {\n    loop.add(.{\n        .callback = (struct {\n" ++
        "            fn ready(ud: ?*anyopaque) void {\n                _ = ud;\n" ++
        "            }\n        }).ready,\n    });\n}\n";

    const typed = "fn open(loop: *Loop) void {\n    const callback: Callback = (struct {\n" ++
        "        fn ready(ud: ?*anyopaque) void {\n            _ = ud;\n        }\n" ++
        "    }).ready;\n    loop.add(callback);\n}\n";

    const argument = "fn open(loop: *Loop) void {\n    loop.timer(1, (extern struct {\n" ++
        "        fn ready(ud: ?*anyopaque) void {\n            _ = ud;\n        }\n" ++
        "    }).ready);\n}\n";

    try testing.expect_quiet(@This(), .zig, field);
    try testing.expect_quiet(@This(), .zig, typed);
    try testing.expect_quiet(@This(), .zig, argument);
}

test "a function named through its container by an untyped alias or a call is not handed over" {
    const aliased = "fn open(loop: *Loop) void {\n    const callback = (struct {\n" ++
        "        fn ready(ud: ?*anyopaque) void {\n            _ = ud;\n        }\n" ++
        "    }).ready;\n    loop.add(callback);\n}\n";

    const bare = "fn open(loop: *Loop) void {\n    const callback = struct {\n" ++
        "        fn ready(ud: ?*anyopaque) void {\n            _ = ud;\n        }\n" ++
        "    }.ready;\n    loop.add(callback);\n}\n";

    const called = "fn open(loop: *Loop) void {\n    (struct {\n" ++
        "        fn ready(ud: ?*anyopaque) void {\n            _ = ud;\n        }\n" ++
        "    }).ready(loop);\n}\n";

    try expect_count(.zig, aliased, 1);
    try expect_count(.zig, bare, 1);
    try expect_count(.zig, called, 1);
}

test "an odin procedure type that names its calling convention is a function pointer" {
    const source = "package p\n\nVTable :: struct {\n" ++
        "\tquery: proc \"system\" (this: ^Unknown, out: ^rawptr) -> i32,\n" ++
        "\tdata: ^rawptr,\n}\n";

    try expect_count(.odin, source, 1);
}

test "an odin transmute to a pointer is reported" {
    const source = "package fixture\n\nread :: proc(e: int) -> int {\n" ++
        "    p := transmute(^int)e\n    return p^\n}\n";

    try expect_count(.odin, source, 1);
}

test "a python ctypes pointer is reported" {
    const source = "import ctypes\n\n\ndef read(value: int) -> int:\n" ++
        "    address = ctypes.c_void_p(value)\n    return address.value\n";

    try expect_count(.python, source, 1);
}

test "a python name a def or class declares is no pointer use" {
    const declared = "def POINTER(cls: type) -> type: ...\n\n\nclass c_void_p(object):\n    pass\n";

    const used = "from ctypes import POINTER\n\n\ndef make(cls: type) -> type:\n" ++
        "    return POINTER(cls)\n";

    try testing.expect_quiet(@This(), .python, declared);
    try expect_count(.python, used, 1);
}

test "a go pointer is quiet and an unsafe one is not" {
    const plain = "func read() int {\n\tvar buffer *byte\n\treturn 0\n}\n";
    const unchecked = "func read() int {\n\tvar buffer unsafe.Pointer\n\treturn 0\n}\n";

    try testing.expect_quiet(@This(), .go, plain);
    try expect_count(.go, unchecked, 1);
}

test "a zig pointer reports only where it erases the type" {
    const plain = "const Env = struct {\n    buffer: *const u8,\n};\n";
    const opaque_pointer = "const Env = struct {\n    buffer: *anyopaque,\n};\n";
    const many = "const Env = struct {\n    buffer: [*]u8,\n};\n";

    try testing.expect_quiet(@This(), .zig, plain);
    try expect_count(.zig, opaque_pointer, 1);
    try expect_count(.zig, many, 1);
}

test "an unsafe block and an unsafe declaration read apart" {
    const block = "fn read() {\n    unsafe {\n        step();\n    }\n}\n";
    const declaration = "unsafe impl Send for Reader {\n}\n";

    try testing.expect_quiet(@This(), .rust, block);

    var findings = try testing.analyze(@This(), .rust, declaration);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "declaration") != null);
}

test "a multi-level raw pointer is the pointer depth rule's" {
    const source = "const _: () = assert!(align_of::<*const *const str>() == 8);\n\n" ++
        "fn read(cell: *mut *mut u8, held: *const u8) -> u8 {\n    0\n}\n";

    try expect_count(.rust, source, 1);
}

test "a reference is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn read(buffer: &[u8]) -> u32 {\n    return 0;\n}\n");
}

test "an unsafe function type declares nothing" {
    const source = "struct Table {\n    pub(super) poll: unsafe fn(NonNull<Header>),\n" ++
        "    drop: Option<for<'a> unsafe fn(OwningPtr<'a>)>,\n}\n\n" ++
        "type Step = unsafe fn();\n\n" ++
        "unsafe fn poll(header: NonNull<Header>) {\n    header.poll();\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 8, 24 }, .{ 8, 1 } });
}

test "an unsafe declaration anchors past its visibility" {
    const source = "pub(crate) unsafe fn f(p: u32) -> u32 {\n    p\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 1, 1 }});
}

test "a marker word in a comment or a string is no boundary" {
    const strung = "fn read() void {\n    const p: [*]const u8 = \"not an export\";\n" ++
        "    _ = p;\n}\n";

    const commented = "fn read() void {\n    const q: [*]u8 = undefined; // no opaque here\n" ++
        "    _ = q;\n}\n";

    const signed = "pub fn commented(p: [*]u8) void { // must match the extern header\n" ++
        "    _ = p;\n}\n";

    const nested = "const Env = struct { // not opaque\n    buffer: [*]u8,\n};\n";

    try expect_count(.zig, strung, 1);
    try expect_count(.zig, commented, 1);
    try expect_count(.zig, signed, 1);
    try expect_count(.zig, nested, 1);
}

test "a multi-line extern prototype is at the boundary" {
    const bare = "pub extern fn read(\n    buffer: [*]u8,\n    count: usize,\n) void;\n";
    const named = "pub extern \"c\" fn read(\n    buffer: [*]u8,\n) callconv(.c) void;\n";

    try testing.expect_quiet(@This(), .zig, bare);
    try testing.expect_quiet(@This(), .zig, named);
}

test "the return type of a function type belongs to the function type" {
    const zig = "const VTable = struct {\n    alloc: *const fn (*anyopaque, usize) ?[*]u8,\n" ++
        "    remap: *const fn (\n        context: *anyopaque,\n        length: usize,\n" ++
        "    ) ?[*]u8,\n};\n";

    const rust = "type Read = fn(*const u8) -> *mut u8;\n\nstruct Table {\n" ++
        "    take: fn(usize) -> Option<*mut u8>,\n}\n";

    const go = "package fixture\n\ntype Read func(unsafe.Pointer) unsafe.Pointer\n\n" ++
        "type Take func() (unsafe.Pointer, error)\n";

    const odin = "package fixture\n\nRead :: proc(p: rawptr) -> rawptr\n\n" ++
        "Take :: proc \"contextless\" (n: int) -> [^]u8\n\nPair :: proc() -> (rawptr, int)\n";

    try testing.expect_quiet(@This(), .zig, zig);
    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .odin, odin);
}

test "the return type of a declared function still reports" {
    const zig = "fn read() ?[*]u8 {\n    return null;\n}\n";
    const go = "package fixture\n\nfunc (r *Reader) Read() unsafe.Pointer {\n\treturn nil\n}\n";
    const odin = "package fixture\n\nread :: proc() -> rawptr {\n\treturn nil\n}\n";

    try expect_count(.zig, zig, 1);
    try expect_count(.go, go, 1);
    try expect_count(.odin, odin, 1);
}

test "an odin procedure declaration is no function type" {
    const plain = "package fixture\n\nread :: proc(p: rawptr, n: uintptr) -> int {\n" ++
        "\treturn 0\n}\n";

    const contextless = "package fixture\n\nwrite :: proc \"contextless\" (p: rawptr) -> int {\n" ++
        "\treturn 0\n}\n";

    const c_abi = "package fixture\n\nwrite :: proc \"c\" (p: rawptr) -> rawptr {\n" ++
        "\treturn p\n}\n";

    const typed = "package fixture\n\nCallback :: proc(p: rawptr)\n";

    try expect_count(.odin, plain, 2);
    try expect_count(.odin, contextless, 1);
    try testing.expect_quiet(@This(), .odin, c_abi);
    try testing.expect_quiet(@This(), .odin, typed);
}

test "a function literal is handed over or reports" {
    const handed = "package fixture\n\nfunc run() {\n\tregister(func(p unsafe.Pointer) {})\n}\n";

    const bound = "package fixture\n\nfunc run() {\n\tf := func(p unsafe.Pointer) {}\n" ++
        "\tf(nil)\n}\n";

    try testing.expect_quiet(@This(), .go, handed);
    try expect_count(.go, bound, 1);
}

test "a raw pointer to a raw pointer is the pointer depth rule's in zig" {
    const many = "pub fn f(p: [*][*]u8) void {\n    _ = p;\n}\n";
    const c_pointer = "pub fn f(p: [*c][*c]u8) void {\n    _ = p;\n}\n";
    const sentinel = "pub fn f(p: [*]const [*:0]const u8) void {\n    _ = p;\n}\n";
    const optional = "pub fn f(p: [*:null]?[*:0]const u8) void {\n    _ = p;\n}\n";
    const mixed = "pub fn f(p: *[*]u8) void {\n    _ = p;\n}\n";

    try testing.expect_quiet(@This(), .zig, many);
    try testing.expect_quiet(@This(), .zig, c_pointer);
    try testing.expect_quiet(@This(), .zig, sentinel);
    try testing.expect_quiet(@This(), .zig, optional);
    try expect_count(.zig, mixed, 1);
}

test "a qualified pointer to anyopaque is reported" {
    const aligned = "pub fn a(p: *align(8) anyopaque) void {\n    _ = p;\n}\n";
    const zeroable = "pub fn a(p: *allowzero anyopaque) void {\n    _ = p;\n}\n";
    const spaced = "pub fn a(p: *addrspace(.generic) anyopaque) void {\n    _ = p;\n}\n";
    const constant = "pub fn a(p: *align(4) const anyopaque) void {\n    _ = p;\n}\n";
    const optional = "pub fn a(p: ?*align(8) anyopaque) void {\n    _ = p;\n}\n";

    try expect_count(.zig, aligned, 1);
    try expect_count(.zig, zeroable, 1);
    try expect_count(.zig, spaced, 1);
    try expect_count(.zig, constant, 1);
    try expect_count(.zig, optional, 1);
}

test "a dereference of a name that begins with a qualifier is no raw pointer" {
    const source = "fn read(const_value: &u8, mut_count: &u8) -> u8 {\n" ++
        "    let held = *const_value + *mut_count;\n    held\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a python ctypes pointer reports under an import alias" {
    const aliased = "import ctypes as ct\n\n\ndef read(value: int) -> int:\n" ++
        "    address = ct.c_void_p(value)\n    kind = ct.POINTER(ct.c_int)\n" ++
        "    held = ct.pointer(address)\n    return ct.cast(held, kind).value\n";

    const annotated = "import ctypes as ct\n\n\ndef take(address: ct.c_void_p) -> None:\n" ++
        "    pass\n";

    const renamed = "from ctypes import POINTER as P\n\n\ndef make(cls: type) -> type:\n" ++
        "    return P(cls)\n";

    const member = "from ctypes import cast, pointer\n\n\ndef make(value: object) -> object:\n" ++
        "    return cast(pointer(value), None)\n";

    const starred = "from ctypes import *\n\n\ndef make(value: object) -> object:\n" ++
        "    return pointer(value)\n";

    const plain = "import ctypes as ct\n\n\ndef read() -> int:\n    return ct.c_int(0).value\n";

    try expect_count(.python, aliased, 4);
    try expect_count(.python, annotated, 1);
    try expect_count(.python, renamed, 1);
    try expect_count(.python, member, 2);
    try expect_count(.python, starred, 1);
    try testing.expect_quiet(@This(), .python, plain);
}

test "an extern builtin marks the boundary" {
    const symbol = "const a = @extern(*anyopaque, .{ .name = \"a_mystery_symbol\" });\n";
    const counters = "const pcs = @extern([*]usize, .{ .name = \"pcs\" });\n";

    try testing.expect_quiet(@This(), .zig, symbol);
    try testing.expect_quiet(@This(), .zig, counters);
}

test "the types a zig function builtin builds from belong to the function type" {
    const built = "const C = @Fn(&.{?[*]u8}, &.{.{}}, *const anyopaque, .{ .varargs = true });\n";
    const quoted = "const kind = .{ .T = *anyopaque, .kind = .@\"opaque\" };\n";

    try testing.expect_quiet(@This(), .zig, built);
    try expect_count(.zig, quoted, 1);
}

test "an odin map keyed by a pointer holds no multi-pointer" {
    const parameter = "package fixture\n\ncollect :: proc(visited: ^map[^Symbol]struct {}) {\n}\n";
    const field = "package fixture\n\nWalker :: struct {\n\tseen: map[^Node]bool,\n}\n";
    const many = "package fixture\n\nWalker :: struct {\n\tbuffer: [^]u8,\n}\n";

    try testing.expect_quiet(@This(), .odin, parameter);
    try testing.expect_quiet(@This(), .odin, field);
    try expect_count(.odin, many, 1);
}

test "a zig function type returning an inline error set or generic type is quiet" {
    const inline_error = "const V = struct {\n" ++
        "    f: *const fn (held: *anyopaque) error{Closed}!*anyopaque,\n" ++
        "    g: *const fn (held: *anyopaque) error{Closed}![*]const u8,\n" ++
        "    h: *const fn (held: *anyopaque) std.ArrayList(*anyopaque),\n};\n";

    const declared_error = "fn f() error{Closed}!*anyopaque {\n    return error.Closed;\n}\n";
    const declared_generic = "fn f() std.ArrayList(*anyopaque) {\n    return .empty;\n}\n";

    try testing.expect_quiet(@This(), .zig, inline_error);
    try expect_count(.zig, declared_error, 1);
    try expect_count(.zig, declared_generic, 1);
}

test "a zig callback inside a type-returning function hands over through a call or alias" {
    const direct = "fn AdapterType(comptime T: type) type {\n    return struct {\n" ++
        "        fn run(held: *anyopaque) void {\n            _ = held;\n" ++
        "            _ = T;\n        }\n    };\n}\n\n" ++
        "fn setup() void {\n    register(AdapterType(u32).run);\n}\n";

    const addressed = "fn AdapterType(comptime T: type) type {\n    return struct {\n" ++
        "        fn run(held: *anyopaque) void {\n            _ = held;\n" ++
        "            _ = T;\n        }\n    };\n}\n\n" ++
        "fn setup() void {\n    register(&AdapterType(u32).run);\n}\n";

    const field = "fn AdapterType(comptime T: type) type {\n    return struct {\n" ++
        "        fn run(held: *anyopaque) void {\n            _ = held;\n" ++
        "            _ = T;\n        }\n    };\n}\n\n" ++
        "fn setup() Hook {\n    return .{ .cb = AdapterType(u32).run };\n}\n";

    const aliased = "fn AdapterType(comptime T: type) type {\n    return struct {\n" ++
        "        fn run(held: *anyopaque) void {\n            _ = held;\n" ++
        "            _ = T;\n        }\n    };\n}\n\n" ++
        "fn setup() void {\n    const adapter = AdapterType(u32);\n" ++
        "    register(adapter.run);\n}\n";

    const called = "fn AdapterType(comptime T: type) type {\n    return struct {\n" ++
        "        fn run(held: *anyopaque) void {\n            _ = held;\n" ++
        "            _ = T;\n        }\n    };\n}\n\n" ++
        "fn setup(p: *anyopaque) void {\n    AdapterType(u32).run(p);\n}\n";

    try testing.expect_quiet(@This(), .zig, direct);
    try testing.expect_quiet(@This(), .zig, addressed);
    try testing.expect_quiet(@This(), .zig, field);
    try testing.expect_quiet(@This(), .zig, aliased);
    try expect_count(.zig, called, 2);
}

test "a python ctypes import does not report on imports, keywords, locals, or rebindings" {
    const imported_only = "from ctypes import POINTER, c_void_p\n";

    const shadowed = "from ctypes import pointer\n\n\n" ++
        "def f(pointer: int) -> int:\n    work(pointer=1)\n    return pointer\n\n\n" ++
        "def g(xs: list[int]) -> int:\n    for pointer in xs:\n        use(pointer)\n" ++
        "    pointer = 1\n    return pointer\n";

    const typing_cast = "from ctypes import *\nfrom typing import cast\n\n\n" ++
        "def f(value: object) -> int:\n    return cast(int, value)\n";

    const real_use = "from ctypes import pointer\n\n\n" ++
        "def f(value: object) -> object:\n    return pointer(value)\n";

    try testing.expect_quiet(@This(), .python, imported_only);
    try testing.expect_quiet(@This(), .python, shadowed);
    try testing.expect_quiet(@This(), .python, typing_cast);
    try expect_count(.python, real_use, 1);
}

test "a zig local passed by address to a foreign out-parameter is at the boundary" {
    const foreign = "extern fn open(out: *?*anyopaque) void;\n\n" ++
        "pub fn start() void {\n    var held: ?*anyopaque = null;\n" ++
        "    open(&held);\n}\n";

    const local = "fn open(out: *?*anyopaque) void {\n    _ = out;\n}\n\n" ++
        "pub fn start() void {\n    var held: ?*anyopaque = null;\n" ++
        "    open(&held);\n}\n";

    const unused = "extern fn open(out: *?*anyopaque) void;\n\n" ++
        "pub fn start() void {\n    var held: ?*anyopaque = null;\n" ++
        "    _ = held;\n}\n";

    try testing.expect_quiet(@This(), .zig, foreign);
    try expect_count(.zig, local, 2);
    try expect_count(.zig, unused, 1);
}

test "a comment inside a wrapped python ctypes import keeps every name" {
    const after_comment = "from ctypes import (\n    cast,  # note\n    POINTER,\n" ++
        "    pointer,\n)\n\n\ndef make(cls: type, value: object) -> object:\n" ++
        "    return cast(pointer(value), POINTER(cls))\n";

    const leading_and_aliased = "from ctypes import (  # opening\n    # middle\n" ++
        "    POINTER  # before as\n    as  # after as\n    P,  # trailing\n" ++
        "    c_void_p,\n)\n\n\ndef make(cls: type, value: int) -> object:\n" ++
        "    return P(cls), c_void_p(value)\n";

    const dotted = "import ctypes as ct\n\n\ndef read(value: int) -> object:\n" ++
        "    return (\n        ct  # module\n        .c_void_p(value)\n    )\n";

    const safe_name = "from ctypes import (\n    cast,  # note\n    c_int,\n)\n\n\n" ++
        "def make() -> int:\n    return c_int(0).value\n";

    try expect_count(.python, after_comment, 3);
    try expect_count(.python, leading_and_aliased, 2);
    try expect_count(.python, dotted, 1);
    try testing.expect_quiet(@This(), .python, safe_name);
}

test "a python ctypes surface covers char pointers, callbacks, byref, addressof, and from_address" {
    const qualified = "import ctypes\n\n\ndef read(value: int, address: int) -> object:\n" ++
        "    raw = ctypes.c_char_p(b\"a\")\n    wide = ctypes.c_wchar_p(\"b\")\n" ++
        "    cb = ctypes.CFUNCTYPE(ctypes.c_int)\n    win = ctypes.WINFUNCTYPE(ctypes.c_int)\n" ++
        "    ref = ctypes.byref(value)\n    addr = ctypes.addressof(value)\n" ++
        "    loaded = ctypes.c_int.from_address(address)\n" ++
        "    return (raw, wide, cb, win, ref, addr, loaded)\n";

    const aliased = "import ctypes as ct\n\n\ndef read(value: int, address: int) -> object:\n" ++
        "    raw = ct.c_char_p(b\"a\")\n    wide = ct.c_wchar_p(\"b\")\n" ++
        "    cb = ct.CFUNCTYPE(ct.c_int)\n    win = ct.WINFUNCTYPE(ct.c_int)\n" ++
        "    ref = ct.byref(value)\n    addr = ct.addressof(value)\n" ++
        "    loaded = ct.c_int.from_address(address)\n" ++
        "    return (raw, wide, cb, win, ref, addr, loaded)\n";

    const imported = "from ctypes import (\n    CFUNCTYPE,\n    WINFUNCTYPE,\n    addressof,\n" ++
        "    byref,\n    c_char_p,\n    c_int,\n    c_wchar_p,\n)\n\n\n" ++
        "def read(value: int, address: int) -> object:\n" ++
        "    return (\n        c_char_p(b\"a\"),\n        c_wchar_p(\"b\"),\n" ++
        "        CFUNCTYPE(c_int),\n        WINFUNCTYPE(c_int),\n        byref(value),\n" ++
        "        addressof(value),\n        c_int.from_address(address),\n    )\n";

    const renamed = "from ctypes import (\n    CFUNCTYPE as Callback,\n" ++
        "    addressof as addr_of,\n" ++
        "    byref as make_ref,\n    c_char_p as CharPtr,\n    c_int as Int,\n)\n\n\n" ++
        "def read(value: int, address: int) -> object:\n" ++
        "    return (CharPtr(b\"a\"), Callback(Int), make_ref(value), addr_of(value), " ++
        "Int.from_address(address))\n";

    const subclass = "from ctypes import Structure, c_int\n\n\nclass Point(Structure):\n" ++
        "    _fields_ = [(\"x\", c_int)]\n\n\nclass Plain:\n    @classmethod\n" ++
        "    def from_address(cls, address: int) -> int:\n        return address\n\n\n" ++
        "def read(address: int) -> object:\n" ++
        "    return (Point.from_address(address), Plain.from_address(address))\n";

    const quiet = "from other import addressof, byref, c_int\n\n\n" ++
        "def read(value: int, address: int) -> object:\n" ++
        "    return (byref(value), addressof(value), c_int.from_address(address))\n";

    try expect_count(.python, qualified, 7);
    try expect_count(.python, aliased, 7);
    try expect_count(.python, imported, 7);
    try expect_count(.python, renamed, 5);
    try expect_count(.python, subclass, 1);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a zig pointer to a type whose name starts with anyopaque or fn is quiet" {
    const source = "const anyopaque_box = struct { x: u32 };\n" ++
        "const fn_table = struct { y: u32 };\n\n" ++
        "fn read(a: *anyopaque_box, b: *fn_table, c: *const fn_table) u32 {\n" ++
        "    return a.x + b.y + c.y;\n}\n\n" ++
        "fn walk(tag: Tag, items: []Item) void {\n" ++
        "    switch (tag) {\n        .fn_proto => |*fn_proto| _ = fn_proto,\n    }\n" ++
        "    for (items) |*fn_item| _ = fn_item;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig untyped alias or switched alias of &f does not hand f over" {
    const file_alias = "fn simd(ptr: *anyopaque) void {\n    _ = ptr;\n}\n\n" ++
        "pub const build = &simd;\n";

    const local_alias = "fn simd(ptr: *anyopaque) void {\n    _ = ptr;\n}\n\n" ++
        "fn run() void {\n    const step = &simd;\n    _ = step;\n}\n";

    const switched_alias = "fn simd(ptr: *anyopaque) void {\n    _ = ptr;\n}\n\n" ++
        "fn scalar(ptr: *anyopaque) void {\n    _ = ptr;\n}\n\n" ++
        "fn run(fast: bool) void {\n    const step = switch (fast) {\n" ++
        "        true => &simd,\n        false => &scalar,\n    };\n    _ = step;\n}\n";

    const handed_field = "fn simd(ptr: *anyopaque) void {\n    _ = ptr;\n}\n\n" ++
        "fn scalar(ptr: *anyopaque) void {\n    _ = ptr;\n}\n\n" ++
        "fn run(fast: bool) Hook {\n    return .{\n        .step = switch (fast) {\n" ++
        "            true => &simd,\n            false => &scalar,\n        },\n    };\n}\n";

    try expect_count(.zig, file_alias, 1);
    try expect_count(.zig, local_alias, 1);
    try expect_count(.zig, switched_alias, 2);
    try testing.expect_quiet(@This(), .zig, handed_field);
}

test "a python ctypes fallback binding in except ImportError still reports pointer uses" {
    const module_fallback = "try:\n    import ctypes\nexcept ImportError:\n    ctypes = None\n\n" ++
        "def run(obj: object, kind: object) -> object:\n" ++
        "    if ctypes is None:\n        return None\n" ++
        "    base = ctypes.c_void_p(0)\n" ++
        "    return ctypes.cast(obj, ctypes.POINTER(kind)), base\n";

    const member_fallback = "try:\n    from ctypes import byref\nexcept ImportError:\n" ++
        "    byref = None\n\n" ++
        "def run(value: object) -> object:\n    return byref(value)\n";

    const alias_fallback = "try:\n    import ctypes as ct\nexcept ImportError:\n" ++
        "    ct = None\n\n" ++
        "def run() -> object:\n    return ct.c_void_p(0)\n";

    const handler_only = "try:\n    from ctypes import byref\nexcept ImportError:\n" ++
        "    def byref(value: object) -> object:\n        return value\n" ++
        "    _ = byref(1)\n";

    try expect_count(.python, module_fallback, 3);
    try expect_count(.python, member_fallback, 1);
    try expect_count(.python, alias_fallback, 1);
    try testing.expect_quiet(@This(), .python, handler_only);
}

test "a python from_address reports on simple, nested, and array ctypes types" {
    const source = "import ctypes\n\n\n" ++
        "class Count(ctypes.c_int):\n    pass\n\n\n" ++
        "class Point(ctypes.Structure):\n    pass\n\n\n" ++
        "class Nested(Point):\n    pass\n\n\n" ++
        "def run(address: int) -> object:\n" ++
        "    a = Count.from_address(address)\n" ++
        "    b = Nested.from_address(address)\n" ++
        "    c = (ctypes.c_int * 4).from_address(address)\n" ++
        "    d = (4 * Point).from_address(address)\n" ++
        "    return a, b, c, d\n";

    const quiet = "class Plain:\n    @classmethod\n" ++
        "    def from_address(cls, address: int) -> int:\n        return address\n\n\n" ++
        "def run(address: int) -> object:\n" ++
        "    return Plain.from_address(address), (Plain * 4).from_address(address)\n";

    try expect_count(.python, source, 4);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a python quoted forward-reference annotation reports ctypes pointers" {
    const reported = "import ctypes\nfrom ctypes import c_void_p\n\n\n" ++
        "def f(handle: \"ctypes.c_void_p\") -> \"c_void_p\":\n    return handle\n\n\n" ++
        "def g(item: \"Optional[ctypes.c_char_p]\") -> \"ctypes.c_void_p | None\":\n" ++
        "    return item\n\n\n" ++
        "slot: \"ctypes.c_void_p\" = None\n";

    const quiet = "import ctypes\nfrom ctypes import c_void_p\n\n\n" ++
        "def f(ctx: \"ctypes.c_void_p\", x: Literal[\"ctypes.c_void_p\"]) -> " ++
        "Annotated[int, \"c_void_p\"]:\n" ++
        "    _ = ctx, x\n    label: str = \"ctypes.c_void_p\"\n    return len(label)\n";

    const shadowed = "from other import c_void_p\n\n\n" ++
        "def f(handle: \"c_void_p\") -> \"c_void_p\":\n    return handle\n";

    try expect_count(.python, reported, 5);
    try testing.expect_quiet(@This(), .python, quiet);
    try testing.expect_quiet(@This(), .python, shadowed);
}

test "a python ctypes surface reports PYFUNCTYPE, wintypes pointers, and raw memory helpers" {
    const source = "import ctypes\nfrom ctypes import wintypes\n\n\n" ++
        "def run(address: int, dst: object, src: object) -> object:\n" ++
        "    cb = ctypes.PYFUNCTYPE(None)\n" ++
        "    p1 = wintypes.LPVOID\n    p2 = wintypes.HANDLE\n" ++
        "    p3 = wintypes.LPCVOID\n    p4 = wintypes.LPSTR\n" ++
        "    p5 = wintypes.LPCSTR\n    p6 = wintypes.LPWSTR\n" ++
        "    p7 = wintypes.LPCWSTR\n" ++
        "    s1 = ctypes.string_at(address, 4)\n" ++
        "    s2 = ctypes.wstring_at(address)\n" ++
        "    ctypes.memmove(dst, src, 4)\n" ++
        "    ctypes.memset(dst, 0, 4)\n" ++
        "    p8 = ctypes.wintypes.HANDLE\n" ++
        "    return cb, p1, p2, p3, p4, p5, p6, p7, s1, s2, p8\n";

    const imported = "from ctypes import PYFUNCTYPE, memmove, memset, string_at, wstring_at\n" ++
        "from ctypes.wintypes import HANDLE, LPVOID\n\n\n" ++
        "def run(address: int, dst: object, src: object) -> object:\n" ++
        "    memmove(dst, src, 4)\n    memset(dst, 0, 4)\n" ++
        "    return PYFUNCTYPE(None), string_at(address, 4), wstring_at(address), HANDLE, LPVOID\n";

    const quiet = "from ctypes import wintypes\nfrom other import string_at, memmove\n\n\n" ++
        "def run(a: object, b: object) -> object:\n" ++
        "    return wintypes.DWORD, wintypes.INT, string_at(a), memmove(a, b)\n";

    try expect_count(.python, source, 13);
    try expect_count(.python, imported, 7);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a rust unsafe extern block is quiet while unsafe fn, impl, and trait report" {
    const quiet = "unsafe extern \"C\" {\n    fn ext(p: *const u8);\n}\n\n" ++
        "unsafe extern {\n    fn other(p: *mut u8);\n}\n";

    const reported = "pub unsafe fn b() {}\n\nunsafe impl Send for Holder {}\n\n" ++
        "pub unsafe trait Marker {}\n";

    try testing.expect_quiet(@This(), .rust, quiet);
    try expect_count(.rust, reported, 3);
}

test "an unsafe fn inside a rust extern block is quiet and one inside an extern fn reports" {
    const source =
        \\unsafe extern "C" {
        \\    pub unsafe fn plain(p: *mut u8);
        \\    #[link_name = "renamed"]
        \\    pub(crate) unsafe fn wrapped(
        \\        p: *mut u8,
        \\    );
        \\    pub unsafe static COUNT: u32;
        \\}
        \\
        \\unsafe extern {
        \\    unsafe fn bare(n: u32);
        \\}
        \\
        \\keep! {
        \\    unsafe extern /* abi */ r"system" /* open */ {
        \\        unsafe fn inside_macro(n: u32);
        \\    }
        \\}
        \\
        \\pub extern "C" fn holds() {
        \\    unsafe fn nested() {}
        \\}
        \\
        \\mod inner {
        \\    unsafe extern "C" {
        \\        unsafe fn deep(n: u32);
        \\    }
        \\
        \\    pub(super) unsafe fn beside() {}
        \\}
        \\
        \\unsafe fn after() {}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 21, 5 }, .{ 29, 5 }, .{ 32, 1 } });
}

test "rust NonNull reports as a raw pointer outside boundaries and function types" {
    const reported = "use std::ptr::NonNull;\n\nstruct BytesMut {\n    ptr: NonNull<u8>,\n" ++
        "    other: core::ptr::NonNull<u8>,\n}\n\n" ++
        "fn take(p: NonNull<u8>) -> Option<NonNull<u8>> {\n    Some(p)\n}\n";

    const quiet = "use std::ptr::NonNull;\n\nextern \"C\" fn ext(p: NonNull<u8>) {}\n\n" ++
        "type Callback = fn(NonNull<u8>) -> NonNull<u8>;\n\n" ++
        "fn cb(ctx: NonNull<u8>, _: NonNull<u8>) {}\n";

    try expect_count(.rust, reported, 4);
    try testing.expect_quiet(@This(), .rust, quiet);
}

test "rust raw borrow operators and addr_of macros report as raw pointers" {
    const reported = "fn c(v: &mut u32) {\n    let t = &raw const *v;\n" ++
        "    let m = &raw mut *v;\n    let s = std::ptr::addr_of!(*v);\n" ++
        "    let r = addr_of_mut!(*v);\n    let _ = (t, m, s, r);\n}\n";

    const quiet = "use std::ptr::addr_of;\n\nfn c(raw: &u32, raw_value: &u32) -> &u32 {\n" ++
        "    let _ = (&raw, &raw_value);\n    raw\n}\n";

    try expect_count(.rust, reported, 4);
    try testing.expect_quiet(@This(), .rust, quiet);
}

test "odin transmute from a typed pointer or address-of is quiet while from integer reports" {
    const quiet = "package main\n\nread :: proc(p: ^u32, t: ^$T/Tree($Value), x: u32) {\n" ++
        "\ta := transmute(^u8)p\n\tb := transmute(^Tree(Value))t\n" ++
        "\tc := transmute(^u8) &x\n\tlocal := &x\n\td := transmute(^u8)local\n" ++
        "\t_ = a; _ = b; _ = c; _ = d\n}\n";

    const reported = "package main\n\nread :: proc(e: int, r: rawptr, p: ^int) {\n" ++
        "\ta := transmute(^u8)e\n\tb := transmute(^u8)r\n" ++
        "\tc := transmute(^u8)p^\n\t_ = a; _ = b; _ = c\n}\n";

    try testing.expect_quiet(@This(), .odin, quiet);
    try expect_count(.odin, reported, 4);
}

test "odin cstring and cstring16 report off a foreign boundary" {
    const reported = "package main\n\na :: proc(s: cstring, w: cstring16) -> cstring {\n" ++
        "\t_ = w\n\treturn s\n}\n";

    const quiet = "package main\n\nforeign lib {\n" ++
        "\text :: proc(s: cstring) -> cstring16 ---\n}\n\n" ++
        "cb :: proc \"c\" (s: cstring) -> cstring {\n\treturn s\n}\n\n" ++
        "Callback :: proc(s: cstring)\n";

    try expect_count(.odin, reported, 3);
    try testing.expect_quiet(@This(), .odin, quiet);
}

test "zig @ptrFromInt reports outside a boundary while @intFromPtr stays quiet" {
    const reported = "pub fn read(x: usize) *u8 {\n    const ptr: *u8 = @ptrFromInt(x);\n" ++
        "    return ptr;\n}\n";

    const quiet = "pub fn addr(ptr: *const u8) usize {\n    return @intFromPtr(ptr);\n}\n\n" ++
        "pub fn foreign(x: usize) callconv(.c) *u8 {\n    return @ptrFromInt(x);\n}\n";

    try expect_count(.zig, reported, 1);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "python ctypes.wintypes reports pointer aliases while non-pointers stay quiet" {
    const source = "from ctypes import wintypes\n" ++
        "from ctypes.wintypes import HWND, LPDWORD, LPOLESTR\n" ++
        "import ctypes.wintypes as wt\n\n\n" ++
        "def run(h: \"ctypes.wintypes.HWND\") -> object:\n" ++
        "    return (\n        h,\n        wintypes.HWND,\n        wintypes.HMODULE,\n" ++
        "        wintypes.HINSTANCE,\n        wintypes.HMENU,\n        wintypes.HGLOBAL,\n" ++
        "        wintypes.HDC,\n        wintypes.LPDWORD,\n        wintypes.PDWORD,\n" ++
        "        wintypes.PHANDLE,\n        wintypes.LPBYTE,\n        wintypes.LPRECT,\n" ++
        "        wintypes.LPCOLESTR,\n        wintypes.OLESTR,\n        wt.SC_HANDLE,\n" ++
        "        HWND,\n        LPDWORD,\n        LPOLESTR,\n    )\n";

    const quiet = "from ctypes import wintypes\nfrom ctypes.wintypes import HFILE, HRESULT\n\n\n" ++
        "def run() -> object:\n    return wintypes.HFILE, wintypes.HRESULT, HFILE, HRESULT\n";

    try expect_count(.python, source, 18);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "python binding-site lookup uses sorted binary search on many functions and bindings" {
    var buffer: [4096]u8 = undefined;
    var length: usize = 0;

    for (0..80) |index| {
        const chunk = std.mem.print(
            buffer[length..],
            "def f{d}():\n    y = {d}\n    return y\n",
            .{ index, index },
        ) catch unreachable;

        length += chunk.len;
    }

    const source = buffer[0..length];
    var fixture: testing.Fixture = undefined;

    try fixture.init(.python, source);
    defer fixture.deinit();

    const imported = ImportedPointers.of(&fixture.context);

    try std.testing.expect(imported.bindings_sorted);
    try testing.expect_quiet(@This(), .python, source);
    try testing.expect_quiet(@This(), .python, "call(\n    first,\n    second,\n)\n");
    try testing.expect_quiet(@This(), .python, "value = 1\n");
}

test "TIGER-505 a ctypes import on the line of its header is read" {
    const loud = [_][]const u8{
        "if True: import ctypes as ct\n" ++
            "ct.c_void_p(0)\n",
        "if False: pass\n" ++
            "else: import ctypes as ct\n" ++
            "ct.c_void_p(0)\n",
        "try: from ctypes import c_void_p as handle\n" ++
            "except ImportError: pass\n" ++
            "handle(0)\n",
        "with lock: import ctypes as ct\n" ++
            "ct.c_void_p(0)\n",
    };

    const quiet = "if True: import numbers as ct\nct.c_void_p(0)\n";

    try testing.expect_quiet(@This(), .python, quiet);

    for (loud) |source| {
        errdefer std.debug.print("{s}\n", .{source});

        var findings = try testing.analyze(@This(), .python, source);
        defer findings.deinit();

        try std.testing.expectEqual(1, findings.count());
    }
}

test "TIGER-1769 a ctypes name imported after many others is still a pointer" {
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    for (0..200) |index| {
        try source.print(gpa, "from ctypes import c_int as n{d}\n", .{index});
    }

    try source.appendSlice(gpa, "from ctypes import POINTER\n");
    try source.appendSlice(gpa, "from ctypes.wintypes import HWND\n\n");
    try source.appendSlice(gpa, "first = POINTER(value)\nsecond = HWND(0)\n");
    try expect_count(.python, source.items, 2);
}

fn is_shadowed_by_scan(
    context: *const Context,
    imported: *const ImportedPointers,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(context.front.language == .python);

    const semantic = context.front.bindings().python;
    var shadowed = false;

    for (0..semantic.count()) |position| {
        const binding = semantic.at(@intCast(position));
        if (!std.mem.eql(u8, context.span_text(binding.name), name)) continue;
        if (enclosing_except_handler(context, binding.node) != null) continue;

        if (binding.kind.imports()) {
            if (imported.member_for_binding(context, binding.name) != null) return false;
            if (imported.alias_for_binding(context, binding.name) != null) return false;
            if (std.mem.eql(u8, name, ctypes_module)) return false;
        }

        shadowed = true;
    }

    return shadowed;
}

test "a python name is shadowed when a scan of all bindings says so" {
    const source =
        \\import ctypes
        \\import ctypes as kinds
        \\from ctypes import c_void_p, POINTER as pointer
        \\from other import c_char_p
        \\try:
        \\    from held import c_wchar_p
        \\except ImportError:
        \\    c_wchar_p = c_bool = None
        \\def run(ctypes, c_void_p, kinds):
        \\    from other import pointer
        \\    first = c_char_p
        \\    return first
        \\def first(c_bool):
        \\    from ctypes import c_char_p
        \\    return c_char_p
        \\
    ;

    var fixture: testing.Fixture = undefined;
    try fixture.init(.python, source);
    defer fixture.deinit();

    const context = &fixture.context;
    const imported: ImportedPointers = .of(context);
    const semantic = context.front.bindings().python;
    var shadowed_count: u32 = 0;

    for (0..2) |_| {
        for (semantic.binding_slice()) |binding| {
            const name = binding.name.text(source);
            const expected = is_shadowed_by_scan(context, &imported, name);
            const shadowed = python_name_shadowed_non_ctypes(context, &imported, name);

            try std.testing.expectEqual(expected, shadowed);

            shadowed_count += @intFromBool(shadowed);
        }
    }

    try std.testing.expect(shadowed_count > 4);
    try std.testing.expect(shadowed_count < 2 * semantic.count());
}

test {
    _ = @import("restrict_pointers_test.zig");
}
