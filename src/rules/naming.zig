const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming_javascript = @import("naming_javascript.zig");
const naming_python = @import("naming_python.zig");
const naming_rust = @import("naming_rust.zig");
const naming_support = @import("naming/support.zig");
const naming_zig_headers = @import("naming_zig_headers.zig");
const python_modules = @import("python_modules.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("support.zig");
const testing = @import("testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Context = @import("context.zig");
const Declaration = Declarations.Declaration;
const Declarations = @import("declarations.zig");
const Imports = @import("../linter.zig").Imports;
const OdinView = scylla.odin.View;
const PythonCall = scylla.python.Call;
const PythonView = scylla.python.View;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Statement = @import("value_lists.zig").Statement;
const Token = scylla.Token;
const View = scylla.View;
const Views = Context.Views;
const ZigView = scylla.zig.View;
const parameter_count_max = scylla.limits.parameter_count_max;
pub const SourceWrites = @import("naming/source_writes.zig");
pub const acronym_case = @import("naming/acronym_case.zig");
pub const big_endian_names = @import("naming/big_endian_names.zig");
pub const callback_name_prefix = @import("naming/callback_name_prefix.zig");
pub const is_catch_binding = naming_javascript.is_catch_binding;
pub const is_reserved_expansion = naming_javascript.is_reserved_expansion;
pub const is_rust_constant_parameter = naming_rust.is_constant_parameter;
pub const is_script = naming_javascript.is_script;
pub const no_abbreviations = @import("naming/no_abbreviations.zig");
pub const no_alias = @import("naming/no_alias.zig");
pub const script_alias_rebinds = naming_javascript.alias_rebinds;
pub const script_binding_moves = naming_javascript.binding_moves;
pub const script_header_binds = naming_javascript.header_binds;
pub const script_is_file_variable = naming_javascript.is_file_variable;
pub const script_indexes = naming_javascript.indexes;
pub const short_flag_argument = @import("naming/short_flag_argument.zig");
pub const snake_case_names = @import("naming/snake_case_names.zig");
pub const zig_header_exempt = naming_zig_headers.header_exempt;

pub const Names = struct {
    attributes: Views,
    attributes_seen: AttributesSeen,
    context: *const Context,
    declarations: Declarations,
    errors: ErrorMembers,
    functions: Views,
    javascript_extras: naming_javascript.Extras,
    keys: Views,
    parameters: PrototypeParameters,
    patterns: naming_rust.Patterns,
    rebound_index: u32,

    pub fn next(names: *Names) ?Declaration {
        assert(names.functions.remaining <= names.functions.positions.len);
        assert(names.keys.remaining <= names.keys.positions.len);

        for (0..names.count_max()) |_| {
            const declaration = names.candidate_next() orelse return null;
            if (!binds_a_linker_name(names.context, &declaration)) return declaration;
        }

        return null;
    }

    pub fn count_max(names: *const Names) u32 {
        const front = names.context.front;
        const bindings = front.bindings().count();
        const tokens: u32 = @intCast(names.context.tokens.len);
        const count = bindings * 2 + front.node_count() * name_count_per_node_max + tokens + 1;

        assert(count > bindings);
        assert(count > front.node_count());

        return count;
    }

    fn candidate_next(names: *Names) ?Declaration {
        if (names.declaration_next()) |declaration| return declaration;
        if (names.rebound_next()) |declaration| return declaration;
        if (names.member_next()) |declaration| return declaration;
        if (names.attribute_next()) |declaration| return declaration;
        if (names.errors.next(names.context)) |declaration| return declaration;
        if (names.javascript_extras.next(names.context)) |declaration| return declaration;
        return names.parameters.next(names.context);
    }

    fn declaration_next(names: *Names) ?Declaration {
        const context = names.context;

        assert(names.functions.remaining <= names.functions.positions.len);
        assert(names.attributes.remaining <= names.attributes.positions.len);

        for (0..names.count_max()) |_| {
            const declaration = names.declarations.next() orelse return null;
            if (python_skipped_binding(&names.declarations, &declaration)) continue;
            if (names.matches_an_item(&declaration)) continue;

            if (naming_support.go_duplicate_guard_binding(
                context,
                &names.declarations,
                &declaration,
            )) continue;

            if (naming_javascript.is_script(context)) {
                const adjusted = naming_javascript.adjust_declaration(
                    &names.declarations,
                    declaration,
                );

                if (adjusted) |held| return held;

                continue;
            }

            return declaration;
        }

        return null;
    }

    fn matches_an_item(names: *Names, declaration: *const Declaration) bool {
        const context = names.context;

        assert(declaration.token < context.tokens.len);

        if (context.front.language != .rust) return false;
        if (declaration.kind != .value) return false;

        const binding = binding_declared_at(context, context.tokens[declaration.token].offset);

        return if (binding) |held| names.patterns.is_a_use(held) else false;
    }

    fn rebound_next(names: *Names) ?Declaration {
        const context = names.context;
        if (context.front.language != .python) return null;

        const bindings = context.front.bindings();

        assert(names.rebound_index <= bindings.count());

        for (names.rebound_index..bindings.count()) |position| {
            const index: u32 = @intCast(position);

            names.rebound_index = index + 1;

            if (bindings.at(index).class != .import) continue;
            if (naming_python.import_rebound(context, index)) |declaration| return declaration;
        }

        return null;
    }

    fn member_next(names: *Names) ?Declaration {
        if (!names.context.conventions.members_unbound) return null;

        const declaration = names.function_next() orelse names.key_next() orelse return null;

        assert(declaration.token < names.context.tokens.len);
        assert(!declaration.parameter);

        return declaration;
    }

    fn function_next(names: *Names) ?Declaration {
        const context = names.context;
        if (!naming_javascript.is_script(context)) return null;

        for (0..names.functions.remaining) |_| {
            const node = names.functions.next() orelse return null;

            assert(node.category() == .function);

            const function = node.as_function() orelse continue;
            const named = function.name_token() orelse continue;

            if (!naming_javascript.is_member_function(context, node)) continue;

            const offset = context.front_token(named).offset;
            const token = context.lexer_index_at(offset) orelse continue;

            assert(context.tokens[token].offset == offset);

            if (context.tokens[token].kind == .string) continue;

            return .{
                .field = false,
                .kind = .function,
                .node = node,
                .parameter = false,
                .token = token,
            };
        }

        return null;
    }

    fn key_next(names: *Names) ?Declaration {
        const context = names.context;
        if (!naming_javascript.is_script(context)) return null;

        for (0..names.keys.remaining) |_| {
            const node = names.keys.next() orelse return null;

            assert(node.category() == .expression);

            const token = naming_javascript.literal_key_of(context, node) orelse continue;

            assert(token < context.tokens.len);

            return .{
                .field = true,
                .kind = .value,
                .node = node,
                .parameter = false,
                .token = token,
            };
        }

        return null;
    }

    fn attribute_next(names: *Names) ?Declaration {
        const context = names.context;
        if (!context.conventions.assignment_declares) return null;
        if (context.conventions.receiver_names.len == 0) return null;

        for (0..names.attributes.remaining) |_| {
            const node = names.attributes.next() orelse return null;
            const target = receiver_attribute_target(context, node) orelse continue;
            if (names.attributes_seen.holds(context, node, target.token)) continue;

            assert(target.token < context.tokens.len);
            assert(context.tokens[target.token].kind == .identifier);

            return .{
                .field = true,
                .kind = .value,
                .node = target.statement,
                .parameter = false,
                .token = target.token,
            };
        }

        return null;
    }
};

const AttributesSeen = struct {
    count: u32,
    slots: [slot_count]u32,

    const slot_count: u32 = 1 << 14;
    const slot_empty: u32 = std.math.maxInt(u32);
    const count_max: u32 = slot_count / 4 * 3;

    fn holds(seen: *AttributesSeen, context: *const Context, node: View, token: u32) bool {
        assert(node.index() < context.front.node_count());
        assert(token < context.tokens.len);
        assert(seen.count <= count_max);

        if (seen.count == 0) seen.slots = @splat(slot_empty);

        const name = context.text(context.tokens[token]);
        const hash: u32 = @truncate(std.hash.Wyhash.hash(0, name));
        var slot = hash % slot_count;

        for (0..slot_count) |_| {
            const held = seen.slots[slot];

            if (held == slot_empty) break;
            if (std.mem.eql(u8, context.text(context.tokens[held]), name)) return true;

            slot = (slot + 1) % slot_count;
        }

        if (seen.count == count_max) {
            return receiver_attribute_declared_before(context, node, token);
        }

        assert(seen.slots[slot] == slot_empty);

        seen.slots[slot] = token;
        seen.count += 1;

        return false;
    }
};

const ErrorMembers = struct {
    containers: Views,
    cursor: u32,
    end: u32,
    node: ?View,

    fn next(members: *ErrorMembers, context: *const Context) ?Declaration {
        assert(members.cursor <= members.end);
        assert(members.end <= context.tokens.len);

        const step_count_max = context.tokens.len + members.containers.positions.len + 1;

        for (0..step_count_max) |_| {
            if (members.cursor < members.end) {
                const token = members.cursor;

                members.cursor += 1;

                if (!names_an_error(context, token)) continue;

                return .{
                    .field = true,
                    .kind = .value,
                    .node = members.node.?,
                    .parameter = false,
                    .token = token,
                };
            }

            const container = members.containers.next() orelse return null;
            const range = error_set_range(context, container) orelse continue;

            members.cursor = range.start;
            members.end = range.end;
            members.node = container;
        }

        return null;
    }
};

const PrototypeParameters = struct {
    holder: ?View,
    node: ?View,
    positions: ?View.Positions,
    prototypes: Views,

    fn next(parameters: *PrototypeParameters, context: *const Context) ?Declaration {
        assert(parameters.prototypes.remaining <= parameters.prototypes.positions.len);
        if (parameters.positions != null) assert(parameters.node != null);
        if (parameters.positions != null) assert(parameters.holder != null);

        const step_count_max = context.front.tokens().len + parameters.prototypes.positions.len + 1;

        for (0..step_count_max) |_| {
            if (parameters.positions) |*positions| {
                if (positions.next()) |position| {
                    const holder = parameters.holder.?;
                    const token = parameter_named_at(context, holder, position) orelse continue;

                    return .{
                        .field = false,
                        .kind = .value,
                        .node = parameters.node.?,
                        .parameter = true,
                        .token = token,
                    };
                }
            }

            const prototype = parameters.prototypes.next() orelse return null;
            const holder = unbound_parameters_of(prototype) orelse continue;

            parameters.holder = holder;
            parameters.node = prototype;
            parameters.positions = holder.positions();
        }

        return null;
    }
};

const Bindings = struct {
    assigned: Views,
    declared: Views,

    pub fn next(bindings: *Bindings) ?View {
        if (bindings.declared.next()) |node| {
            assert(node.category() == .declaration);

            return node;
        }

        const node = bindings.assigned.next() orelse return null;

        assert(node.category() == .assignment);
        assert(bindings.declared.remaining == 0);

        return node;
    }

    pub fn count(bindings: *const Bindings) u32 {
        const total = bindings.assigned.positions.len + bindings.declared.positions.len;

        assert(total >= bindings.assigned.positions.len);
        assert(total >= bindings.declared.positions.len);

        return @intCast(total);
    }
};

pub const Lowered = struct {
    bytes: [word_bytes_max]u8,
    length: u32,

    pub fn of(part: []const u8) Lowered {
        assert(part.len <= std.math.maxInt(u32));

        const length: u32 = @intCast(@min(part.len, word_bytes_max));
        var lowered: Lowered = .{ .bytes = @splat(0), .length = length };

        for (part[0..length], 0..) |byte, index| {
            lowered.bytes[index] = std.ascii.toLower(byte);
        }

        assert(lowered.length <= word_bytes_max);
        assert(lowered.length <= part.len);

        return lowered;
    }

    pub fn text(lowered: *const Lowered) []const u8 {
        assert(lowered.length <= word_bytes_max);

        return lowered.bytes[0..lowered.length];
    }
};

pub const Rendered = struct {
    bytes: [rendered_bytes_max]u8,
    length: u32,

    pub const empty: Rendered = .{ .bytes = @splat(0), .length = 0 };

    pub fn append(rendered: *Rendered, byte: u8) void {
        assert(rendered.length < rendered_bytes_max);

        rendered.bytes[rendered.length] = byte;
        rendered.length += 1;

        assert(rendered.length <= rendered_bytes_max);
    }

    pub fn slice(rendered: *const Rendered) []const u8 {
        assert(rendered.length <= rendered_bytes_max);

        return rendered.bytes[0..rendered.length];
    }
};

const ScalarRange = struct {
    first: u21,
    last: u21,
    step: u2,
};

const TypeWorklist = struct {
    count: u32,
    items: [worklist_count_max]ZigView,
    overflowed: bool,

    fn push(worklist: *TypeWorklist, item: ZigView) void {
        assert(worklist.count <= worklist_count_max);

        if (worklist.count == worklist_count_max) {
            worklist.overflowed = true;

            return;
        }

        worklist.items[worklist.count] = item;
        worklist.count += 1;

        assert(worklist.count <= worklist_count_max);
    }

    fn pop(worklist: *TypeWorklist) ?ZigView {
        assert(worklist.count <= worklist_count_max);

        if (worklist.count == 0) return null;

        worklist.count -= 1;

        assert(worklist.count < worklist_count_max);

        return worklist.items[worklist.count];
    }
};

fn FixedTextType(comptime capacity: u32) type {
    assert(capacity > 0);

    return struct {
        bytes: [capacity]u8,
        length: u32,

        const SelfText = @This();
        const empty: SelfText = .{ .bytes = @splat(0), .length = 0 };

        pub fn from(text: []const u8) ?SelfText {
            assert(text.len <= std.math.maxInt(u32));

            if (text.len > capacity) return null;

            var held: SelfText = .empty;

            @memcpy(held.bytes[0..text.len], text);
            held.length = @intCast(text.len);

            assert(held.length <= capacity);

            return held;
        }

        pub fn slice(held: *const SelfText) []const u8 {
            assert(held.length <= capacity);

            return held.bytes[0..held.length];
        }

        fn append_segment(held: *const SelfText, segment: []const u8) ?SelfText {
            assert(held.length <= capacity);
            assert(segment.len <= std.math.maxInt(u32));

            if (segment.len == 0) return held.*;
            if (held.length == 0) return from(segment);
            if (held.length + 1 + segment.len > capacity) return null;

            var next = held.*;

            next.bytes[next.length] = '.';
            @memcpy(next.bytes[next.length + 1 .. next.length + 1 + segment.len], segment);
            next.length += 1 + @as(u32, @intCast(segment.len));

            assert(next.length <= capacity);

            return next;
        }
    };
}

const ModuleClasses = struct {
    modules: []const []const u8,
    names: []const []const u8,
};

pub const ZigNamed = union(enum) {
    container: ZigView,
    foreign,
    unknown,
};

const MetatypeState = struct {
    count: *u32,
    seen: *bool,
    stack: *[target_depth_max]Span,
};

const ImportedPrefix = struct {
    after: u32,
    literal: []const u8,
};

const ImportNameText = FixedTextType(name_bytes_max);
pub const ImportPathText = FixedTextType(import_path_bytes_max);

pub const ImportTarget = struct {
    level: u32,
    module: ImportNameText,
    symbol: ImportNameText,
};

pub const ImportTargetList = struct {
    count: u32,
    items: [import_target_max]ImportTarget,

    pub const empty: ImportTargetList = .{ .count = 0, .items = undefined };

    fn add(list: *ImportTargetList, target: *const ImportTarget) void {
        assert(list.count <= import_target_max);
        assert(target.symbol.length > 0);

        if (list.count >= import_target_max) return;

        list.items[list.count] = target.*;
        list.count += 1;
    }
};

const ImportPending = struct {
    depth: u32,
    from_file: ImportPathText,
    target: ImportTarget,
};

const BaseNameList = struct {
    count: u32,
    found: bool,
    items: [class_base_count_max]ImportNameText,

    const empty: BaseNameList = .{ .count = 0, .found = false, .items = undefined };

    fn add(list: *BaseNameList, text: []const u8) void {
        assert(list.count <= class_base_count_max);
        assert(text.len <= std.math.maxInt(u32));

        if (text.len == 0) return;
        if (list.count >= class_base_count_max) return;

        const copied = ImportNameText.from(text) orelse return;

        list.items[list.count] = copied;
        list.count += 1;
    }
};

const PythonBaseStep = struct {
    bases: []const []const u8,
    depth: u32,
    file_path: *const ImportPathText,
    symbol: []const u8,
};

const DeclarationTests = struct {
    count: u32,
    spans: [declaration_test_count_max]Span,

    const empty: DeclarationTests = .{ .count = 0, .spans = @splat(Span.empty) };

    fn slice(tests: *const DeclarationTests) []const Span {
        assert(tests.count <= declaration_test_count_max);

        return tests.spans[0..tests.count];
    }
};

const Siblings = struct {
    count: u32,
    indices: [rename_siblings_max]u32,
    overflowed: bool,
    total: u32,

    const Pair = struct { binding: u32, sibling: u32 };

    const empty: Siblings = .{
        .count = 0,
        .indices = @splat(0),
        .overflowed = false,
        .total = 0,
    };

    fn admit(siblings: *Siblings, context: *const Context, pair: Pair) bool {
        const bindings = context.front.bindings();

        assert(pair.binding < bindings.count());
        assert(pair.sibling < bindings.count());

        if (context.front.language == .python) {
            const class = bindings.at(pair.binding).class;
            const other = bindings.at(pair.sibling).class;
            if (python_binding_class_mismatch(&.{ .left = class, .right = other })) return false;
            if (naming_python.spelled_by_class(context, &.{
                .binding = pair.binding,
                .sibling = pair.sibling,
            })) return false;
        }

        if (!renamable_at(context, pair.sibling)) return false;
        if (rename_withheld(context, pair.sibling)) return false;

        siblings.push(context, pair.sibling);

        return true;
    }

    fn push(siblings: *Siblings, context: *const Context, index: u32) void {
        assert(index < context.front.bindings().count());
        assert(siblings.count <= rename_siblings_max);
        assert(siblings.count <= siblings.total);

        siblings.total += 1;

        if (siblings.count == rename_siblings_max) {
            siblings.overflowed = true;

            return;
        }

        siblings.indices[siblings.count] = index;
        siblings.count += 1;
    }

    fn slice(siblings: *const Siblings) []const u32 {
        assert(siblings.count <= rename_siblings_max);

        return siblings.indices[0..siblings.count];
    }

    fn take_guards(siblings: *Siblings, context: *const Context, binding: u32) bool {
        const bindings = context.front.bindings();

        assert(context.front.language == .go);
        assert(binding < bindings.count());

        const held = bindings.at(binding);
        var guards = context.names().bindings_at(held.name.offset);

        for (0..bindings.count()) |_| {
            const index = guards.next() orelse return true;
            const guard = bindings.at(index);
            if (guard.scope == held.scope) continue;
            if (guard.node != held.node) continue;
            if (!std.meta.eql(guard.name, held.name)) continue;
            if (!siblings.admit(context, .{ .binding = binding, .sibling = index })) return false;
        }

        return true;
    }

    fn take_uses(siblings: *Siblings, context: *const Context, found: ?naming_rust.Uses) bool {
        assert(context.front.language == .rust);
        assert(siblings.total > 0);

        var uses = found orelse return true;

        for (0..rename_siblings_max + 1) |_| {
            const index = uses.next() orelse return true;

            siblings.push(context, index);

            if (siblings.overflowed) return false;
        }

        return false;
    }
};

const RenameTarget = struct {
    name: []const u8,
    spelling: []const u8,
};

const Renamed = struct {
    binding: u32,
    siblings: Siblings,
    tests: DeclarationTests,
};

const AnnotationSearch = struct {
    future: bool,
    name: []const u8,
};

const AttributeTarget = struct {
    statement: View,
    token: u32,
};

pub const name_bytes_max: u32 = 128;
pub const python_collections_modules = [_][]const u8{"collections"};
pub const python_enum_modules = [_][]const u8{"enum"};
pub const python_typing_modules = [_][]const u8{ "typing", "typing_extensions" };
pub const rendered_bytes_max: u32 = name_bytes_max * 2;
pub const word_bytes_max: u32 = 16;

const acronyms = [_][]const u8{
    "abi",
    "ack",
    "aead",
    "aes",
    "ansi",
    "aof",
    "api",
    "ascii",
    "asgi",
    "ast",
    "bgra",
    "bmp",
    "cli",
    "cors",
    "cpu",
    "crc",
    "crud",
    "csrf",
    "css",
    "csv",
    "cuda",
    "db",
    "dll",
    "dns",
    "dom",
    "ecdsa",
    "edi",
    "elf",
    "eof",
    "fd",
    "ffi",
    "fifo",
    "gc",
    "gcm",
    "gcs",
    "gid",
    "gif",
    "gpu",
    "grpc",
    "gui",
    "guid",
    "hmac",
    "hsl",
    "hsv",
    "html",
    "http",
    "https",
    "id",
    "io",
    "iops",
    "ios",
    "ip",
    "ipc",
    "jit",
    "jpeg",
    "jpg",
    "json",
    "jwt",
    "kdf",
    "llm",
    "llvm",
    "lru",
    "lsm",
    "lsp",
    "mac",
    "md5",
    "mime",
    "mmap",
    "nak",
    "numa",
    "oauth",
    "orm",
    "os",
    "oss",
    "pdf",
    "pem",
    "pid",
    "png",
    "posix",
    "prng",
    "ram",
    "rgb",
    "rgba",
    "rpc",
    "rsa",
    "sdk",
    "sha",
    "simd",
    "sms",
    "smtp",
    "sql",
    "srgb",
    "ssh",
    "ssl",
    "svg",
    "tcp",
    "tls",
    "toml",
    "ttl",
    "tty",
    "udp",
    "ui",
    "uid",
    "uri",
    "url",
    "usb",
    "utc",
    "utf",
    "uuid",
    "vfs",
    "vsr",
    "wal",
    "wasi",
    "wasm",
    "webp",
    "wsgi",
    "xml",
    "xss",
    "yaml",
};

const alias_depth_max: u32 = 8;
const annotation_key_other = "\x80";
const brace_opener = "{";
const builtin_type_arguments_max: u32 = 4;
const class_base_count_max: u32 = 8;
const class_chain_count_max: u32 = 16;
const compile_error_builtin = "@compileError";
const decorator_count_max: u32 = 8;
const decorator_mark = "@";
const digits = "0123456789";
const error_word = "error";
const extern_word = "extern";
const file_visit_max: u32 = 16;
const foreign_level_count_max: u32 = 8;
const future_annotations_name = "annotations";
const future_modules = [_][]const u8{"__future__"};
const import_builtin = "@import";
const import_hop_max: u32 = 6;
const import_path_bytes_max: u32 = 512;
const import_statement_openers = [_][]const u8{ "from ", "import " };
const import_target_max: u32 = 8;
const linker_prefix_token_count_max: u32 = 4;
const linker_prefix_words = [_][]const u8{ "const", "fn", "threadlocal", "var" };
const module_ancestor_depth_max: u32 = 8;
const name_count_per_node_max: u32 = 5;
const panic_builtin = "@panic";
const quote_closer = "\"";
const quote_opener = "@\"";
const receiver_keywords = [_][]const u8{ "self", "super", "this" };
const spread_marks = [_][]const u8{ "*", "**" };
const stub_only_decorator = "type_check_only";
const target_depth_max: u32 = 16;
const type_information_builtin = "@typeInfo";
const version_mark = 'v';
const worklist_count_max: u32 = 32;

const extra_django_member_names = [_][]const u8{
    "first_name",
    "last_name",
    "max_digits",
    "max_post_process_passes",
    "max_random_bytes",
    "max_value",
    "min_length",
    "min_value",
    "option_inherits_attrs",
    "pk",
};

const extra_python_dictated_setting_names = [_][]const u8{
    "FIXTURE_DIRS",
    "NINJA_DEFAULT_THROTTLE_RATES",
    "NINJA_FIX_REQUEST_FILES_METHODS",
    "NINJA_MAX_PER_PAGE_SIZE",
    "NINJA_NUM_PROXIES",
    "NINJA_PAGINATION_CLASS",
    "NINJA_PAGINATION_DEFAULT_ORDERING",
    "NINJA_PAGINATION_MAX_LIMIT",
    "NINJA_PAGINATION_MAX_OFFSET",
    "NINJA_PAGINATION_PER_PAGE",
    "STATICFILES_DIRS",
};

const extra_unittest_names = [_][]const u8{
    "countTestCases",
    "defaultTestResult",
    "failureException",
    "shortDescription",
};

const formatter_bases = [_][]const u8{"Formatter"};

const formatter_names = [_][]const u8{
    "formatException",
    "formatMessage",
    "formatStack",
    "formatTime",
    "usesTime",
};

const gunicorn_setting_names = [_][]const u8{
    "cert_reqs",
    "default_proc_name",
    "dirty_max_requests",
    "dirty_max_requests_jitter",
    "http2_initial_window_size",
    "http2_max_concurrent_streams",
    "http2_max_frame_size",
    "http2_max_header_list_size",
    "logconfig_dict",
    "max_requests",
    "max_requests_jitter",
    "pre_exec",
    "proc_name",
    "raw_env",
    "raw_paste_global_conf",
    "syslog_addr",
    "tmp_upload_dir",
    "worker_tmp_dir",
};

const http_handler_bases = [_][]const u8{ "HTTPRequestHandler", "XMLRPCRequestHandler" };
const http_handler_prefix = "do_";

const pytest_fixture_names = [_][]const u8{
    "browser_context_args",
    "browser_type_launch_args",
    "django_assert_max_num_queries",
    "django_assert_num_queries",
    "rf",
    "tmp_path",
    "tmp_path_factory",
};

pub const python_builtin_class_names = [_][]const u8{
    "ArithmeticError",
    "AssertionError",
    "AttributeError",
    "BaseException",
    "BaseExceptionGroup",
    "BlockingIOError",
    "BrokenPipeError",
    "BufferError",
    "BytesWarning",
    "ChildProcessError",
    "ConnectionAbortedError",
    "ConnectionError",
    "ConnectionRefusedError",
    "ConnectionResetError",
    "DeprecationWarning",
    "EOFError",
    "EncodingWarning",
    "EnvironmentError",
    "Exception",
    "ExceptionGroup",
    "FileExistsError",
    "FileNotFoundError",
    "FloatingPointError",
    "FutureWarning",
    "GeneratorExit",
    "IOError",
    "ImportError",
    "ImportWarning",
    "IndentationError",
    "IndexError",
    "InterruptedError",
    "IsADirectoryError",
    "KeyError",
    "KeyboardInterrupt",
    "LookupError",
    "MemoryError",
    "ModuleNotFoundError",
    "NameError",
    "NotADirectoryError",
    "NotImplementedError",
    "OSError",
    "OverflowError",
    "PendingDeprecationWarning",
    "PermissionError",
    "ProcessLookupError",
    "PythonFinalizationError",
    "RecursionError",
    "ReferenceError",
    "ResourceWarning",
    "RuntimeError",
    "RuntimeWarning",
    "StopAsyncIteration",
    "StopIteration",
    "SyntaxError",
    "SyntaxWarning",
    "SystemError",
    "SystemExit",
    "TabError",
    "TimeoutError",
    "TypeError",
    "UnboundLocalError",
    "UnicodeDecodeError",
    "UnicodeEncodeError",
    "UnicodeError",
    "UnicodeTranslateError",
    "UnicodeWarning",
    "UserWarning",
    "ValueError",
    "Warning",
    "WindowsError",
    "ZeroDivisionError",
    "bytearray",
    "classmethod",
    "complex",
    "enumerate",
    "filter",
    "map",
    "memoryview",
    "property",
    "range",
    "reversed",
    "slice",
    "staticmethod",
    "super",
    "zip",
};

const python_builtin_type_names = [_][]const u8{"type"};
const python_builtins_modules = [_][]const u8{"builtins"};
const python_metatype_annotated = [_][]const u8{"Annotated"};
const python_metatype_single_wrappers = [_][]const u8{ "ClassVar", "Final", "Optional" };
const python_metatype_union = [_][]const u8{"Union"};
const python_typing_type_names = [_][]const u8{"Type"};

const python_module_classes = [_]ModuleClasses{
    .{ .modules = &.{"array"}, .names = &.{"array"} },
    .{ .modules = &.{"ast"}, .names = &python_syntax_class_names },
    .{ .modules = &python_type_modules, .names = &.{ "defaultdict", "deque" } },
    .{ .modules = &.{"csv"}, .names = &.{ "excel", "excel_tab", "unix_dialect" } },
    .{ .modules = &.{"datetime"}, .names = &python_datetime_class_names },
    .{ .modules = &.{"functools"}, .names = &.{ "cached_property", "partial", "partialmethod" } },
    .{ .modules = &.{"mmap"}, .names = &.{"mmap"} },
    .{ .modules = &.{"operator"}, .names = &.{ "attrgetter", "itemgetter", "methodcaller" } },
    .{ .modules = &.{"socket"}, .names = &.{"socket"} },
    .{ .modules = &.{"threading"}, .names = &.{"local"} },
    .{ .modules = &.{"uuid"}, .names = &.{"UUID"} },
    .{ .modules = &.{"weakref"}, .names = &.{ "finalize", "ref" } },
};

const python_datetime_class_names = [_][]const u8{
    "date",
    "datetime",
    "time",
    "timedelta",
    "timezone",
    "tzinfo",
};

const python_syntax_class_names = [_][]const u8{
    "alias",
    "arg",
    "arguments",
    "boolop",
    "cmpop",
    "comprehension",
    "excepthandler",
    "expr",
    "expr_context",
    "keyword",
    "match_case",
    "mod",
    "operator",
    "pattern",
    "slice",
    "stmt",
    "type_ignore",
    "type_param",
    "unaryop",
    "withitem",
};

const python_class_factory_names = [_][]const u8{
    "automap_base",
    "create_model",
    "declarative_base",
    "formset_factory",
    "generic_inlineformset_factory",
    "get_model",
    "get_user_model",
    "inlineformset_factory",
    "make_class",
    "make_dataclass",
    "model_class",
    "modelform_factory",
    "modelformset_factory",
    "new_class",
};

const python_class_factory_methods = [_][]const u8{
    "from_queryset",
    "get_changelist",
    "get_changelist_form",
    "get_changelist_formset",
    "get_formset",
};

const python_collections_constructors = [_][]const u8{"namedtuple"};
const python_django_enum_constructors = [_][]const u8{ "Choices", "IntegerChoices", "TextChoices" };

const python_django_model_modules = [_][]const u8{
    "django.contrib.gis.db.models",
    "django.db.models",
    "django.db.models.enums",
};

pub const python_enum_constructors = [_][]const u8{
    "Enum",
    "Flag",
    "IntEnum",
    "IntFlag",
    "StrEnum",
};

const python_keywords = [_][]const u8{
    "False",
    "None",
    "True",
    "and",
    "as",
    "assert",
    "async",
    "await",
    "break",
    "class",
    "continue",
    "def",
    "del",
    "elif",
    "else",
    "except",
    "finally",
    "for",
    "from",
    "global",
    "if",
    "import",
    "in",
    "is",
    "lambda",
    "nonlocal",
    "not",
    "or",
    "pass",
    "raise",
    "return",
    "try",
    "while",
    "with",
    "yield",
};

const python_type_alias_names = [_][]const u8{"TypeAlias"};

pub const python_type_modules = [_][]const u8{
    "collections",
    "collections.abc",
    "enum",
    "typing",
    "typing_extensions",
};

const python_typing_constructors = [_][]const u8{
    "NamedTuple",
    "NewType",
    "ParamSpec",
    "TypeAliasType",
    "TypeVar",
    "TypeVarTuple",
    "TypedDict",
};

const unicode_lower_ranges = [_]ScalarRange{
    .{ .first = 0x00b5, .last = 0x00b5, .step = 1 },
    .{ .first = 0x00df, .last = 0x00f6, .step = 1 },
    .{ .first = 0x00f8, .last = 0x00ff, .step = 1 },
    .{ .first = 0x0101, .last = 0x0137, .step = 2 },
    .{ .first = 0x0138, .last = 0x0148, .step = 2 },
    .{ .first = 0x0149, .last = 0x0177, .step = 2 },
    .{ .first = 0x017a, .last = 0x017e, .step = 2 },
    .{ .first = 0x017f, .last = 0x0180, .step = 1 },
    .{ .first = 0x0183, .last = 0x0185, .step = 2 },
    .{ .first = 0x0188, .last = 0x0188, .step = 1 },
    .{ .first = 0x018c, .last = 0x018d, .step = 1 },
    .{ .first = 0x0192, .last = 0x0192, .step = 1 },
    .{ .first = 0x0195, .last = 0x0195, .step = 1 },
    .{ .first = 0x0199, .last = 0x019b, .step = 1 },
    .{ .first = 0x019e, .last = 0x019e, .step = 1 },
    .{ .first = 0x01a1, .last = 0x01a5, .step = 2 },
    .{ .first = 0x01a8, .last = 0x01aa, .step = 2 },
    .{ .first = 0x01ab, .last = 0x01ad, .step = 2 },
    .{ .first = 0x01b0, .last = 0x01b0, .step = 1 },
    .{ .first = 0x01b4, .last = 0x01b6, .step = 2 },
    .{ .first = 0x01b9, .last = 0x01ba, .step = 1 },
    .{ .first = 0x01bd, .last = 0x01bf, .step = 1 },
    .{ .first = 0x01c6, .last = 0x01c6, .step = 1 },
    .{ .first = 0x01c9, .last = 0x01c9, .step = 1 },
    .{ .first = 0x01cc, .last = 0x01dc, .step = 2 },
    .{ .first = 0x01dd, .last = 0x01ef, .step = 2 },
    .{ .first = 0x01f0, .last = 0x01f0, .step = 1 },
    .{ .first = 0x01f3, .last = 0x01f5, .step = 2 },
    .{ .first = 0x01f9, .last = 0x0233, .step = 2 },
    .{ .first = 0x0234, .last = 0x0239, .step = 1 },
    .{ .first = 0x023c, .last = 0x023c, .step = 1 },
    .{ .first = 0x023f, .last = 0x0240, .step = 1 },
    .{ .first = 0x0242, .last = 0x0242, .step = 1 },
    .{ .first = 0x0247, .last = 0x024f, .step = 2 },
    .{ .first = 0x0250, .last = 0x0293, .step = 1 },
    .{ .first = 0x0295, .last = 0x02af, .step = 1 },
    .{ .first = 0x0371, .last = 0x0373, .step = 2 },
    .{ .first = 0x0377, .last = 0x0377, .step = 1 },
    .{ .first = 0x037b, .last = 0x037d, .step = 1 },
    .{ .first = 0x0390, .last = 0x0390, .step = 1 },
    .{ .first = 0x03ac, .last = 0x03ce, .step = 1 },
    .{ .first = 0x03d0, .last = 0x03d1, .step = 1 },
    .{ .first = 0x03d5, .last = 0x03d7, .step = 1 },
    .{ .first = 0x03d9, .last = 0x03ef, .step = 2 },
    .{ .first = 0x03f0, .last = 0x03f3, .step = 1 },
    .{ .first = 0x03f5, .last = 0x03f5, .step = 1 },
    .{ .first = 0x03f8, .last = 0x03f8, .step = 1 },
    .{ .first = 0x03fb, .last = 0x03fc, .step = 1 },
    .{ .first = 0x0430, .last = 0x045f, .step = 1 },
    .{ .first = 0x0461, .last = 0x0481, .step = 2 },
    .{ .first = 0x048b, .last = 0x04bf, .step = 2 },
    .{ .first = 0x04c2, .last = 0x04ce, .step = 2 },
    .{ .first = 0x04cf, .last = 0x052f, .step = 2 },
    .{ .first = 0x0560, .last = 0x0588, .step = 1 },
    .{ .first = 0x10d0, .last = 0x10fa, .step = 1 },
    .{ .first = 0x10fd, .last = 0x10ff, .step = 1 },
    .{ .first = 0x13f8, .last = 0x13fd, .step = 1 },
    .{ .first = 0x1c80, .last = 0x1c88, .step = 1 },
    .{ .first = 0x1c8a, .last = 0x1c8a, .step = 1 },
    .{ .first = 0x1d00, .last = 0x1d2b, .step = 1 },
    .{ .first = 0x1d6b, .last = 0x1d77, .step = 1 },
    .{ .first = 0x1d79, .last = 0x1d9a, .step = 1 },
    .{ .first = 0x1e01, .last = 0x1e95, .step = 2 },
    .{ .first = 0x1e96, .last = 0x1e9d, .step = 1 },
    .{ .first = 0x1e9f, .last = 0x1eff, .step = 2 },
    .{ .first = 0x1f00, .last = 0x1f07, .step = 1 },
    .{ .first = 0x1f10, .last = 0x1f15, .step = 1 },
    .{ .first = 0x1f20, .last = 0x1f27, .step = 1 },
    .{ .first = 0x1f30, .last = 0x1f37, .step = 1 },
    .{ .first = 0x1f40, .last = 0x1f45, .step = 1 },
    .{ .first = 0x1f50, .last = 0x1f57, .step = 1 },
    .{ .first = 0x1f60, .last = 0x1f67, .step = 1 },
    .{ .first = 0x1f70, .last = 0x1f7d, .step = 1 },
    .{ .first = 0x1f80, .last = 0x1f87, .step = 1 },
    .{ .first = 0x1f90, .last = 0x1f97, .step = 1 },
    .{ .first = 0x1fa0, .last = 0x1fa7, .step = 1 },
    .{ .first = 0x1fb0, .last = 0x1fb4, .step = 1 },
    .{ .first = 0x1fb6, .last = 0x1fb7, .step = 1 },
    .{ .first = 0x1fbe, .last = 0x1fbe, .step = 1 },
    .{ .first = 0x1fc2, .last = 0x1fc4, .step = 1 },
    .{ .first = 0x1fc6, .last = 0x1fc7, .step = 1 },
    .{ .first = 0x1fd0, .last = 0x1fd3, .step = 1 },
    .{ .first = 0x1fd6, .last = 0x1fd7, .step = 1 },
    .{ .first = 0x1fe0, .last = 0x1fe7, .step = 1 },
    .{ .first = 0x1ff2, .last = 0x1ff4, .step = 1 },
    .{ .first = 0x1ff6, .last = 0x1ff7, .step = 1 },
    .{ .first = 0x210a, .last = 0x210a, .step = 1 },
    .{ .first = 0x210e, .last = 0x210f, .step = 1 },
    .{ .first = 0x2113, .last = 0x2113, .step = 1 },
    .{ .first = 0x212f, .last = 0x212f, .step = 1 },
    .{ .first = 0x2134, .last = 0x2134, .step = 1 },
    .{ .first = 0x2139, .last = 0x2139, .step = 1 },
    .{ .first = 0x213c, .last = 0x213d, .step = 1 },
    .{ .first = 0x2146, .last = 0x2149, .step = 1 },
    .{ .first = 0x214e, .last = 0x214e, .step = 1 },
    .{ .first = 0x2184, .last = 0x2184, .step = 1 },
    .{ .first = 0x2c30, .last = 0x2c5f, .step = 1 },
    .{ .first = 0x2c61, .last = 0x2c61, .step = 1 },
    .{ .first = 0x2c65, .last = 0x2c66, .step = 1 },
    .{ .first = 0x2c68, .last = 0x2c6c, .step = 2 },
    .{ .first = 0x2c71, .last = 0x2c73, .step = 2 },
    .{ .first = 0x2c74, .last = 0x2c76, .step = 2 },
    .{ .first = 0x2c77, .last = 0x2c7b, .step = 1 },
    .{ .first = 0x2c81, .last = 0x2ce3, .step = 2 },
    .{ .first = 0x2ce4, .last = 0x2ce4, .step = 1 },
    .{ .first = 0x2cec, .last = 0x2cee, .step = 2 },
    .{ .first = 0x2cf3, .last = 0x2cf3, .step = 1 },
    .{ .first = 0x2d00, .last = 0x2d25, .step = 1 },
    .{ .first = 0x2d27, .last = 0x2d27, .step = 1 },
    .{ .first = 0x2d2d, .last = 0x2d2d, .step = 1 },
    .{ .first = 0xa641, .last = 0xa66d, .step = 2 },
    .{ .first = 0xa681, .last = 0xa69b, .step = 2 },
    .{ .first = 0xa723, .last = 0xa72f, .step = 2 },
    .{ .first = 0xa730, .last = 0xa731, .step = 1 },
    .{ .first = 0xa733, .last = 0xa771, .step = 2 },
    .{ .first = 0xa772, .last = 0xa778, .step = 1 },
    .{ .first = 0xa77a, .last = 0xa77c, .step = 2 },
    .{ .first = 0xa77f, .last = 0xa787, .step = 2 },
    .{ .first = 0xa78c, .last = 0xa78e, .step = 2 },
    .{ .first = 0xa791, .last = 0xa793, .step = 2 },
    .{ .first = 0xa794, .last = 0xa795, .step = 1 },
    .{ .first = 0xa797, .last = 0xa7a9, .step = 2 },
    .{ .first = 0xa7af, .last = 0xa7af, .step = 1 },
    .{ .first = 0xa7b5, .last = 0xa7c3, .step = 2 },
    .{ .first = 0xa7c8, .last = 0xa7ca, .step = 2 },
    .{ .first = 0xa7cd, .last = 0xa7cd, .step = 1 },
    .{ .first = 0xa7d1, .last = 0xa7db, .step = 2 },
    .{ .first = 0xa7f6, .last = 0xa7f6, .step = 1 },
    .{ .first = 0xa7fa, .last = 0xa7fa, .step = 1 },
    .{ .first = 0xab30, .last = 0xab5a, .step = 1 },
    .{ .first = 0xab60, .last = 0xab68, .step = 1 },
    .{ .first = 0xab70, .last = 0xabbf, .step = 1 },
    .{ .first = 0xfb00, .last = 0xfb06, .step = 1 },
    .{ .first = 0xfb13, .last = 0xfb17, .step = 1 },
    .{ .first = 0xff41, .last = 0xff5a, .step = 1 },
    .{ .first = 0x10428, .last = 0x1044f, .step = 1 },
    .{ .first = 0x104d8, .last = 0x104fb, .step = 1 },
    .{ .first = 0x10597, .last = 0x105a1, .step = 1 },
    .{ .first = 0x105a3, .last = 0x105b1, .step = 1 },
    .{ .first = 0x105b3, .last = 0x105b9, .step = 1 },
    .{ .first = 0x105bb, .last = 0x105bc, .step = 1 },
    .{ .first = 0x10cc0, .last = 0x10cf2, .step = 1 },
    .{ .first = 0x10d70, .last = 0x10d85, .step = 1 },
    .{ .first = 0x118c0, .last = 0x118df, .step = 1 },
    .{ .first = 0x16e60, .last = 0x16e7f, .step = 1 },
    .{ .first = 0x1d41a, .last = 0x1d433, .step = 1 },
    .{ .first = 0x1d44e, .last = 0x1d454, .step = 1 },
    .{ .first = 0x1d456, .last = 0x1d467, .step = 1 },
    .{ .first = 0x1d482, .last = 0x1d49b, .step = 1 },
    .{ .first = 0x1d4b6, .last = 0x1d4b9, .step = 1 },
    .{ .first = 0x1d4bb, .last = 0x1d4bd, .step = 2 },
    .{ .first = 0x1d4be, .last = 0x1d4c3, .step = 1 },
    .{ .first = 0x1d4c5, .last = 0x1d4cf, .step = 1 },
    .{ .first = 0x1d4ea, .last = 0x1d503, .step = 1 },
    .{ .first = 0x1d51e, .last = 0x1d537, .step = 1 },
    .{ .first = 0x1d552, .last = 0x1d56b, .step = 1 },
    .{ .first = 0x1d586, .last = 0x1d59f, .step = 1 },
    .{ .first = 0x1d5ba, .last = 0x1d5d3, .step = 1 },
    .{ .first = 0x1d5ee, .last = 0x1d607, .step = 1 },
    .{ .first = 0x1d622, .last = 0x1d63b, .step = 1 },
    .{ .first = 0x1d656, .last = 0x1d66f, .step = 1 },
    .{ .first = 0x1d68a, .last = 0x1d6a5, .step = 1 },
    .{ .first = 0x1d6c2, .last = 0x1d6da, .step = 1 },
    .{ .first = 0x1d6dc, .last = 0x1d6e1, .step = 1 },
    .{ .first = 0x1d6fc, .last = 0x1d714, .step = 1 },
    .{ .first = 0x1d716, .last = 0x1d71b, .step = 1 },
    .{ .first = 0x1d736, .last = 0x1d74e, .step = 1 },
    .{ .first = 0x1d750, .last = 0x1d755, .step = 1 },
    .{ .first = 0x1d770, .last = 0x1d788, .step = 1 },
    .{ .first = 0x1d78a, .last = 0x1d78f, .step = 1 },
    .{ .first = 0x1d7aa, .last = 0x1d7c2, .step = 1 },
    .{ .first = 0x1d7c4, .last = 0x1d7c9, .step = 1 },
    .{ .first = 0x1d7cb, .last = 0x1d7cb, .step = 1 },
    .{ .first = 0x1df00, .last = 0x1df09, .step = 1 },
    .{ .first = 0x1df0b, .last = 0x1df1e, .step = 1 },
    .{ .first = 0x1df25, .last = 0x1df2a, .step = 1 },
    .{ .first = 0x1e922, .last = 0x1e943, .step = 1 },
};

const unicode_upper_ranges = [_]ScalarRange{
    .{ .first = 0x00c0, .last = 0x00d6, .step = 1 },
    .{ .first = 0x00d8, .last = 0x00de, .step = 1 },
    .{ .first = 0x0100, .last = 0x0136, .step = 2 },
    .{ .first = 0x0139, .last = 0x0147, .step = 2 },
    .{ .first = 0x014a, .last = 0x0178, .step = 2 },
    .{ .first = 0x0179, .last = 0x017d, .step = 2 },
    .{ .first = 0x0181, .last = 0x0182, .step = 1 },
    .{ .first = 0x0184, .last = 0x0186, .step = 2 },
    .{ .first = 0x0187, .last = 0x0189, .step = 2 },
    .{ .first = 0x018a, .last = 0x018b, .step = 1 },
    .{ .first = 0x018e, .last = 0x0191, .step = 1 },
    .{ .first = 0x0193, .last = 0x0194, .step = 1 },
    .{ .first = 0x0196, .last = 0x0198, .step = 1 },
    .{ .first = 0x019c, .last = 0x019d, .step = 1 },
    .{ .first = 0x019f, .last = 0x01a0, .step = 1 },
    .{ .first = 0x01a2, .last = 0x01a6, .step = 2 },
    .{ .first = 0x01a7, .last = 0x01a9, .step = 2 },
    .{ .first = 0x01ac, .last = 0x01ae, .step = 2 },
    .{ .first = 0x01af, .last = 0x01b1, .step = 2 },
    .{ .first = 0x01b2, .last = 0x01b3, .step = 1 },
    .{ .first = 0x01b5, .last = 0x01b7, .step = 2 },
    .{ .first = 0x01b8, .last = 0x01b8, .step = 1 },
    .{ .first = 0x01bc, .last = 0x01bc, .step = 1 },
    .{ .first = 0x01c4, .last = 0x01c5, .step = 1 },
    .{ .first = 0x01c7, .last = 0x01c8, .step = 1 },
    .{ .first = 0x01ca, .last = 0x01cb, .step = 1 },
    .{ .first = 0x01cd, .last = 0x01db, .step = 2 },
    .{ .first = 0x01de, .last = 0x01ee, .step = 2 },
    .{ .first = 0x01f1, .last = 0x01f2, .step = 1 },
    .{ .first = 0x01f4, .last = 0x01f6, .step = 2 },
    .{ .first = 0x01f7, .last = 0x01f8, .step = 1 },
    .{ .first = 0x01fa, .last = 0x0232, .step = 2 },
    .{ .first = 0x023a, .last = 0x023b, .step = 1 },
    .{ .first = 0x023d, .last = 0x023e, .step = 1 },
    .{ .first = 0x0241, .last = 0x0243, .step = 2 },
    .{ .first = 0x0244, .last = 0x0246, .step = 1 },
    .{ .first = 0x0248, .last = 0x024e, .step = 2 },
    .{ .first = 0x0370, .last = 0x0372, .step = 2 },
    .{ .first = 0x0376, .last = 0x0376, .step = 1 },
    .{ .first = 0x037f, .last = 0x037f, .step = 1 },
    .{ .first = 0x0386, .last = 0x0388, .step = 2 },
    .{ .first = 0x0389, .last = 0x038a, .step = 1 },
    .{ .first = 0x038c, .last = 0x038e, .step = 2 },
    .{ .first = 0x038f, .last = 0x0391, .step = 2 },
    .{ .first = 0x0392, .last = 0x03a1, .step = 1 },
    .{ .first = 0x03a3, .last = 0x03ab, .step = 1 },
    .{ .first = 0x03cf, .last = 0x03cf, .step = 1 },
    .{ .first = 0x03d2, .last = 0x03d4, .step = 1 },
    .{ .first = 0x03d8, .last = 0x03ee, .step = 2 },
    .{ .first = 0x03f4, .last = 0x03f4, .step = 1 },
    .{ .first = 0x03f7, .last = 0x03f9, .step = 2 },
    .{ .first = 0x03fa, .last = 0x03fa, .step = 1 },
    .{ .first = 0x03fd, .last = 0x042f, .step = 1 },
    .{ .first = 0x0460, .last = 0x0480, .step = 2 },
    .{ .first = 0x048a, .last = 0x04c0, .step = 2 },
    .{ .first = 0x04c1, .last = 0x04cd, .step = 2 },
    .{ .first = 0x04d0, .last = 0x052e, .step = 2 },
    .{ .first = 0x0531, .last = 0x0556, .step = 1 },
    .{ .first = 0x10a0, .last = 0x10c5, .step = 1 },
    .{ .first = 0x10c7, .last = 0x10c7, .step = 1 },
    .{ .first = 0x10cd, .last = 0x10cd, .step = 1 },
    .{ .first = 0x13a0, .last = 0x13f5, .step = 1 },
    .{ .first = 0x1c89, .last = 0x1c89, .step = 1 },
    .{ .first = 0x1c90, .last = 0x1cba, .step = 1 },
    .{ .first = 0x1cbd, .last = 0x1cbf, .step = 1 },
    .{ .first = 0x1e00, .last = 0x1e94, .step = 2 },
    .{ .first = 0x1e9e, .last = 0x1efe, .step = 2 },
    .{ .first = 0x1f08, .last = 0x1f0f, .step = 1 },
    .{ .first = 0x1f18, .last = 0x1f1d, .step = 1 },
    .{ .first = 0x1f28, .last = 0x1f2f, .step = 1 },
    .{ .first = 0x1f38, .last = 0x1f3f, .step = 1 },
    .{ .first = 0x1f48, .last = 0x1f4d, .step = 1 },
    .{ .first = 0x1f59, .last = 0x1f5f, .step = 2 },
    .{ .first = 0x1f68, .last = 0x1f6f, .step = 1 },
    .{ .first = 0x1f88, .last = 0x1f8f, .step = 1 },
    .{ .first = 0x1f98, .last = 0x1f9f, .step = 1 },
    .{ .first = 0x1fa8, .last = 0x1faf, .step = 1 },
    .{ .first = 0x1fb8, .last = 0x1fbc, .step = 1 },
    .{ .first = 0x1fc8, .last = 0x1fcc, .step = 1 },
    .{ .first = 0x1fd8, .last = 0x1fdb, .step = 1 },
    .{ .first = 0x1fe8, .last = 0x1fec, .step = 1 },
    .{ .first = 0x1ff8, .last = 0x1ffc, .step = 1 },
    .{ .first = 0x2102, .last = 0x2102, .step = 1 },
    .{ .first = 0x2107, .last = 0x2107, .step = 1 },
    .{ .first = 0x210b, .last = 0x210d, .step = 1 },
    .{ .first = 0x2110, .last = 0x2112, .step = 1 },
    .{ .first = 0x2115, .last = 0x2115, .step = 1 },
    .{ .first = 0x2119, .last = 0x211d, .step = 1 },
    .{ .first = 0x2124, .last = 0x212a, .step = 2 },
    .{ .first = 0x212b, .last = 0x212d, .step = 1 },
    .{ .first = 0x2130, .last = 0x2133, .step = 1 },
    .{ .first = 0x213e, .last = 0x213f, .step = 1 },
    .{ .first = 0x2145, .last = 0x2145, .step = 1 },
    .{ .first = 0x2183, .last = 0x2183, .step = 1 },
    .{ .first = 0x2c00, .last = 0x2c2f, .step = 1 },
    .{ .first = 0x2c60, .last = 0x2c62, .step = 2 },
    .{ .first = 0x2c63, .last = 0x2c64, .step = 1 },
    .{ .first = 0x2c67, .last = 0x2c6d, .step = 2 },
    .{ .first = 0x2c6e, .last = 0x2c70, .step = 1 },
    .{ .first = 0x2c72, .last = 0x2c72, .step = 1 },
    .{ .first = 0x2c75, .last = 0x2c75, .step = 1 },
    .{ .first = 0x2c7e, .last = 0x2c80, .step = 1 },
    .{ .first = 0x2c82, .last = 0x2ce2, .step = 2 },
    .{ .first = 0x2ceb, .last = 0x2ced, .step = 2 },
    .{ .first = 0x2cf2, .last = 0x2cf2, .step = 1 },
    .{ .first = 0xa640, .last = 0xa66c, .step = 2 },
    .{ .first = 0xa680, .last = 0xa69a, .step = 2 },
    .{ .first = 0xa722, .last = 0xa72e, .step = 2 },
    .{ .first = 0xa732, .last = 0xa76e, .step = 2 },
    .{ .first = 0xa779, .last = 0xa77d, .step = 2 },
    .{ .first = 0xa77e, .last = 0xa786, .step = 2 },
    .{ .first = 0xa78b, .last = 0xa78d, .step = 2 },
    .{ .first = 0xa790, .last = 0xa792, .step = 2 },
    .{ .first = 0xa796, .last = 0xa7aa, .step = 2 },
    .{ .first = 0xa7ab, .last = 0xa7ae, .step = 1 },
    .{ .first = 0xa7b0, .last = 0xa7b4, .step = 1 },
    .{ .first = 0xa7b6, .last = 0xa7c4, .step = 2 },
    .{ .first = 0xa7c5, .last = 0xa7c7, .step = 1 },
    .{ .first = 0xa7c9, .last = 0xa7cb, .step = 2 },
    .{ .first = 0xa7cc, .last = 0xa7cc, .step = 1 },
    .{ .first = 0xa7d0, .last = 0xa7d0, .step = 1 },
    .{ .first = 0xa7d6, .last = 0xa7dc, .step = 2 },
    .{ .first = 0xa7f5, .last = 0xa7f5, .step = 1 },
    .{ .first = 0xff21, .last = 0xff3a, .step = 1 },
    .{ .first = 0x10400, .last = 0x10427, .step = 1 },
    .{ .first = 0x104b0, .last = 0x104d3, .step = 1 },
    .{ .first = 0x10570, .last = 0x1057a, .step = 1 },
    .{ .first = 0x1057c, .last = 0x1058a, .step = 1 },
    .{ .first = 0x1058c, .last = 0x10592, .step = 1 },
    .{ .first = 0x10594, .last = 0x10595, .step = 1 },
    .{ .first = 0x10c80, .last = 0x10cb2, .step = 1 },
    .{ .first = 0x10d50, .last = 0x10d65, .step = 1 },
    .{ .first = 0x118a0, .last = 0x118bf, .step = 1 },
    .{ .first = 0x16e40, .last = 0x16e5f, .step = 1 },
    .{ .first = 0x1d400, .last = 0x1d419, .step = 1 },
    .{ .first = 0x1d434, .last = 0x1d44d, .step = 1 },
    .{ .first = 0x1d468, .last = 0x1d481, .step = 1 },
    .{ .first = 0x1d49c, .last = 0x1d49e, .step = 2 },
    .{ .first = 0x1d49f, .last = 0x1d49f, .step = 1 },
    .{ .first = 0x1d4a2, .last = 0x1d4a2, .step = 1 },
    .{ .first = 0x1d4a5, .last = 0x1d4a6, .step = 1 },
    .{ .first = 0x1d4a9, .last = 0x1d4ac, .step = 1 },
    .{ .first = 0x1d4ae, .last = 0x1d4b5, .step = 1 },
    .{ .first = 0x1d4d0, .last = 0x1d4e9, .step = 1 },
    .{ .first = 0x1d504, .last = 0x1d505, .step = 1 },
    .{ .first = 0x1d507, .last = 0x1d50a, .step = 1 },
    .{ .first = 0x1d50d, .last = 0x1d514, .step = 1 },
    .{ .first = 0x1d516, .last = 0x1d51c, .step = 1 },
    .{ .first = 0x1d538, .last = 0x1d539, .step = 1 },
    .{ .first = 0x1d53b, .last = 0x1d53e, .step = 1 },
    .{ .first = 0x1d540, .last = 0x1d544, .step = 1 },
    .{ .first = 0x1d546, .last = 0x1d546, .step = 1 },
    .{ .first = 0x1d54a, .last = 0x1d550, .step = 1 },
    .{ .first = 0x1d56c, .last = 0x1d585, .step = 1 },
    .{ .first = 0x1d5a0, .last = 0x1d5b9, .step = 1 },
    .{ .first = 0x1d5d4, .last = 0x1d5ed, .step = 1 },
    .{ .first = 0x1d608, .last = 0x1d621, .step = 1 },
    .{ .first = 0x1d63c, .last = 0x1d655, .step = 1 },
    .{ .first = 0x1d670, .last = 0x1d689, .step = 1 },
    .{ .first = 0x1d6a8, .last = 0x1d6c0, .step = 1 },
    .{ .first = 0x1d6e2, .last = 0x1d6fa, .step = 1 },
    .{ .first = 0x1d71c, .last = 0x1d734, .step = 1 },
    .{ .first = 0x1d756, .last = 0x1d76e, .step = 1 },
    .{ .first = 0x1d790, .last = 0x1d7a8, .step = 1 },
    .{ .first = 0x1d7ca, .last = 0x1d7ca, .step = 1 },
    .{ .first = 0x1e900, .last = 0x1e921, .step = 1 },
};

const qt_base_names = [_][]const u8{
    "QAbstractItemModel",
    "QAbstractListModel",
    "QAbstractTableModel",
    "QApplication",
    "QComboBox",
    "QCoreApplication",
    "QDialog",
    "QDockWidget",
    "QFrame",
    "QGraphicsItem",
    "QGraphicsObject",
    "QGraphicsScene",
    "QGraphicsView",
    "QGraphicsWidget",
    "QGuiApplication",
    "QItemDelegate",
    "QLabel",
    "QLineEdit",
    "QListView",
    "QMainWindow",
    "QMenu",
    "QObject",
    "QPlainTextEdit",
    "QPushButton",
    "QScrollArea",
    "QSortFilterProxyModel",
    "QStyledItemDelegate",
    "QSystemTrayIcon",
    "QTabWidget",
    "QTableView",
    "QTextEdit",
    "QThread",
    "QTreeView",
    "QWebEnginePage",
    "QWebEngineView",
    "QWidget",
    "QWindow",
};

const qt_event_suffix = "Event";
const qt_modules = [_][]const u8{ "PyQt5", "PyQt6", "PySide2", "PySide6" };

const qt_override_names = [_][]const u8{
    "boundingRect",
    "canFetchMore",
    "columnCount",
    "createEditor",
    "displayText",
    "eventFilter",
    "fetchMore",
    "filterAcceptsColumn",
    "filterAcceptsRow",
    "focusNextPrevChild",
    "hasChildren",
    "hasHeightForWidth",
    "headerData",
    "heightForWidth",
    "hitButton",
    "indexAt",
    "inputMethodQuery",
    "insertColumns",
    "insertRows",
    "itemChange",
    "lessThan",
    "minimumSizeHint",
    "nextCheckState",
    "paintEngine",
    "removeColumns",
    "removeRows",
    "rowCount",
    "setData",
    "setEditorData",
    "setModelData",
    "sizeHint",
    "supportedDropActions",
    "updateEditorGeometry",
    "visualRect",
};

const sax_bases = [_][]const u8{
    "ContentHandler",
    "DTDHandler",
    "EntityResolver",
    "ErrorHandler",
    "LexicalHandler",
    "PullDOM",
    "SAX2DOM",
    "XMLFilterBase",
    "XMLGenerator",
};

const sax_names = [_][]const u8{
    "endCDATA",
    "endDTD",
    "endDocument",
    "endElement",
    "endElementNS",
    "endPrefixMapping",
    "fatalError",
    "ignorableWhitespace",
    "notationDecl",
    "processingInstruction",
    "resolveEntity",
    "setDocumentLocator",
    "skippedEntity",
    "startCDATA",
    "startDTD",
    "startDocument",
    "startElement",
    "startElementNS",
    "startPrefixMapping",
    "unparsedEntityDecl",
};

const sphinx_setting_names = [_][]const u8{
    "graphviz_dot_args",
    "html_last_updated_fmt",
    "imgmath_dvipng_args",
    "imgmath_dvisvgm_args",
    "imgmath_latex_args",
    "linkcheck_auth",
    "locale_dirs",
    "maximum_signature_line_length",
    "napoleon_attr_annotations",
    "napoleon_use_param",
    "today_fmt",
};

const zig_debug_hooks = [_][]const u8{
    "getDebugInfoAllocator",
    "handleSegfault",
    "printLineFromFile",
};

const zig_field_information_types = [_][]const u8{ "StructField", "UnionField" };

const zig_method_hooks = [_][]const u8{
    "decodeDer",
    "encodeDer",
    "jsonParse",
    "jsonParseFromValue",
    "jsonStringify",
};

const zig_path_segments_max: u32 = 16;
const zig_path_steps_max: u32 = 64;

const zig_root_hooks = [_][]const u8{
    "DllMain",
    "EfiMain",
    "WinMain",
    "WinMainCRTStartup",
    "std_options_FilePermissions",
    "wWinMain",
    "wWinMainCRTStartup",
};

const zig_type_builtins = [_][]const u8{
    "@Enum",
    "@ErrorSet",
    "@FieldType",
    "@Float",
    "@Fn",
    "@Int",
    "@Opaque",
    "@Pointer",
    "@Struct",
    "@This",
    "@Tuple",
    "@Type",
    "@TypeOf",
    "@Union",
    "@Vector",
};

const zig_type_information_fields = [_][]const u8{
    "backing_integer",
    "child",
    "error_set",
    "payload",
    "return_type",
    "tag_type",
    "type",
};

const zig_type_information_unambiguous_fields = [_][]const u8{
    "backing_integer",
    "error_set",
    "return_type",
    "tag_type",
};

const zig_type_information_variants = [_][]const u8{
    "array",
    "enum",
    "error_union",
    "fn",
    "optional",
    "pointer",
    "struct",
    "union",
    "vector",
};

const zig_type_list_fields = [_][]const u8{
    "field_types",
    "param_types",
};

const declaration_test_count_max: u32 = 8;
const rename_isolation_bit: u32 = 0x8000_0000;
const rename_isolation_mask: u32 = 0x3fff_ffff;
const rename_siblings_max: u32 = 64;
const rename_spans_max: u32 = 256;
const shorthand_depth_max: u32 = 8;
const context_annotation_depth_max: u32 = 32;

pub fn is_unicode_lower(scalar: u21) bool {
    assert(scalar <= 0x10ffff);

    if (scalar < 0x80) return std.ascii.isLower(@intCast(scalar));

    assert(scalar >= 0x80);

    return in_scalar_ranges(scalar, &unicode_lower_ranges);
}

pub fn is_unicode_upper(scalar: u21) bool {
    assert(scalar <= 0x10ffff);

    if (scalar < 0x80) return std.ascii.isUpper(@intCast(scalar));

    assert(scalar >= 0x80);

    return in_scalar_ranges(scalar, &unicode_upper_ranges);
}

fn in_scalar_ranges(scalar: u21, ranges: []const ScalarRange) bool {
    assert(scalar >= 0x80);
    assert(ranges.len > 0);

    var low: u32 = 0;
    var high: u32 = @intCast(ranges.len);

    for (0..ranges.len) |_| {
        if (low >= high) break;

        const middle = low + (high - low) / 2;
        const range = ranges[middle];

        if (scalar < range.first) {
            high = middle;
        } else if (scalar > range.last) {
            low = middle + 1;
        } else {
            if (range.step == 1) return true;
            return (scalar - range.first) % 2 == 0;
        }
    }

    return false;
}

pub fn names_of(context: *const Context) Names {
    const names: Names = .{
        .attributes = context.views(.expression),
        .attributes_seen = .{ .count = 0, .slots = undefined },
        .context = context,
        .declarations = Declarations.of(context),
        .errors = .{
            .containers = context.views(.@"struct"),
            .cursor = 0,
            .end = 0,
            .node = null,
        },
        .functions = context.views(.function),
        .javascript_extras = naming_javascript.Extras.init(context),
        .keys = context.views(.expression),
        .parameters = .{
            .holder = null,
            .node = null,
            .positions = null,
            .prototypes = prototypes_of(context),
        },
        .patterns = .of(context),
        .rebound_index = 0,
    };

    assert(names.functions.remaining == names.functions.positions.len);
    assert(names.keys.remaining == names.keys.positions.len);

    return names;
}

pub fn name_of(context: *const Context, token: Token) []const u8 {
    assert(token.end() <= context.source.len);

    const text = context.text(token);
    if (context.front.language == .rust) return naming_rust.bare(text);
    if (naming_javascript.is_script(context)) return naming_javascript.name_of(text);
    if (!is_quoted(text)) return text;

    const name = text[quote_opener.len .. text.len - quote_closer.len];

    assert(name.len + quote_opener.len + quote_closer.len == text.len);

    return name;
}

fn is_quoted(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < quote_opener.len + quote_closer.len) return false;
    if (!std.mem.startsWith(u8, text, quote_opener)) return false;
    return std.mem.endsWith(u8, text, quote_closer);
}

fn error_set_range(context: *const Context, container: View) ?Context.TokenRange {
    assert(container.category() == .@"struct");

    if (context.front.language != .zig) return null;

    const first = context.lexer_index_at(container.span().offset) orelse return null;
    if (!std.mem.eql(u8, context.text(context.tokens[first]), error_word)) return null;

    const open = context.significant_after(first) orelse return null;
    if (!std.mem.eql(u8, context.text(context.tokens[open]), brace_opener)) return null;

    const close = context.pairs.partner_of(open) orelse return null;

    assert(open < close);
    assert(close < context.tokens.len);

    return .{ .end = close, .start = open + 1 };
}

fn names_an_error(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);

    if (context.tokens[token].kind != .identifier) return false;

    const before = context.significant_before(token) orelse return false;
    const opener = context.tokens[before];

    assert(before < token);

    if (opener.is_punctuation(.comma)) return true;
    return std.mem.eql(u8, context.text(opener), brace_opener);
}

fn prototypes_of(context: *const Context) Views {
    const category: View.Category = switch (context.front.language) {
        .rust => .parameter,
        .zig => .parameters,
        else => return .{ .front = context.front, .positions = &.{}, .remaining = 0 },
    };

    const prototypes = context.views(category);

    assert(prototypes.remaining == prototypes.positions.len);

    return prototypes;
}

fn unbound_parameters_of(node: View) ?View {
    assert(node.index() < node.node_count());

    switch (node) {
        .rust => |held| {
            if (held.kind() != .bare_fn_arg) return null;
            return node.child_first_of(.name);
        },
        .zig => {
            if (node.category() != .parameters) return null;

            const parent = node.parent() orelse return node;

            assert(parent.index() < node.index());

            if (parent.category() == .function) return null;
            return node;
        },
        .go, .javascript, .odin, .python => return null,
    }
}

fn parameter_named_at(context: *const Context, holder: View, position: u32) ?u32 {
    const tokens = context.front.tokens();

    assert(position < tokens.len);
    assert(holder.span().contains(tokens[position].offset));

    if (tokens[position].kind != .identifier) return null;

    if (holder.category() != .name) {
        if (position + 1 == tokens.len) return null;
        if (!tokens[position + 1].is_punctuation(.colon)) return null;
    }

    const token = context.lexer_index_at(tokens[position].offset) orelse return null;

    assert(context.tokens[token].offset == tokens[position].offset);

    return token;
}

fn binds_a_linker_name(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);

    return switch (declaration.node) {
        .odin => |node| inside_a_foreign_block(node),
        .rust => |node| naming_rust.is_a_foreign_item(node),
        .zig => follows_extern(context, declaration.token),
        .go, .javascript, .python => false,
    };
}

fn follows_extern(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);

    var cursor = token;

    for (0..linker_prefix_token_count_max) |_| {
        const before = context.significant_before(cursor) orelse return false;
        const held = context.tokens[before];
        const text = context.text(held);

        assert(before < cursor);

        if (std.mem.eql(u8, text, extern_word)) return true;

        if (held.kind != .string) {
            if (!scan.word_in(&linker_prefix_words, text)) return false;
        }

        cursor = before;
    }

    return false;
}

fn inside_a_foreign_block(node: OdinView) bool {
    assert(node.index() < node.tree.count());

    var current = node;

    for (0..foreign_level_count_max) |_| {
        current = current.parent() orelse return false;

        switch (current.kind()) {
            .block, .else_clause, .else_when_clause, .when_statement => {},
            .foreign_block => return true,
            else => return false,
        }
    }

    return false;
}

pub fn bindings_of(context: *const Context) Bindings {
    const bindings: Bindings = .{
        .assigned = context.views(.assignment),
        .declared = context.views(.declaration),
    };

    assert(bindings.assigned.remaining == bindings.assigned.positions.len);
    assert(bindings.declared.remaining == bindings.declared.positions.len);

    return bindings;
}

pub fn is_screaming(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    var letters: u32 = 0;
    var offset: u32 = 0;

    for (0..name.len) |_| {
        if (offset >= name.len) break;

        if (scylla.unicode.decode(name, offset)) |scalar| {
            if (is_unicode_lower(scalar.value)) return false;

            if (is_unicode_upper(scalar.value)) letters += 1;

            offset += scalar.width;
        } else {
            offset += 1;
        }
    }

    assert(letters <= name.len);

    return letters > 0;
}

pub fn trimmed_underscores(name: []const u8) []const u8 {
    assert(name.len <= std.math.maxInt(u32));

    const trimmed = std.mem.trim(u8, name, "_");

    assert(trimmed.len <= name.len);

    if (trimmed.len > 0) assert(trimmed[0] != '_');

    return trimmed;
}

pub fn is_title_case(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    if (name.len == 0) return false;

    const first = scylla.unicode.decode(name, 0) orelse return false;
    if (!is_unicode_upper(first.value)) return false;

    const plain = std.mem.findScalar(u8, name, '_') == null;

    if (plain) assert(name.len > 0);

    return plain;
}

pub fn is_zig_error_member(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);
    assert(declaration.node.index() < context.front.node_count());

    if (context.front.language != .zig) return false;
    if (!declaration.field) return false;
    return declaration.node.zig.kind() == .error_set_decl;
}

pub fn imports_django(context: *const Context) bool {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.tokens.len <= std.math.maxInt(u32));

    if (context.front.language != .python) return false;
    return imports_a_module(context, context.conventions.dictated_member_modules);
}

pub fn names_a_type_declaration(
    context: *const Context,
    declaration: *const Declaration,
    trimmed: []const u8,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(trimmed.len > 0);

    if (declaration.kind == .type) return true;

    return switch (context.front.language) {
        .odin => is_title_case(trimmed) or support.is_primitive_type(context, trimmed),
        .python => python_declares_a_type(context, declaration, trimmed),
        .zig => zig_declares_a_type(context, declaration, trimmed),
        else => false,
    };
}

pub fn python_aliases_a_class(context: *const Context, declaration: *const Declaration) bool {
    assert(context.front.language == .python);
    assert(declaration.token < context.tokens.len);

    if (declaration.parameter) return false;
    if (declaration.kind == .function) return false;

    if (declaration.field) {
        if (!python_single_attribute_target(context, declaration)) return false;
    }

    const held = declaration.node.as_declaration() orelse return false;
    const value = held.value() orelse return false;
    if (value != .python) return false;

    return switch (value.python.unwrap_parenthesized().kind()) {
        .attribute, .name_node => python_value_is_class_binding(context, value.python),
        else => false,
    };
}

pub fn python_deletes(context: *const Context, node_index: u32) bool {
    assert(context.front.node_count() <= std.math.maxInt(u32));
    assert(context.source.len <= std.math.maxInt(u32));

    if (context.front.language != .python) return false;
    if (node_index >= context.front.node_count()) return false;

    var current = context.view(node_index).python;

    for (0..target_depth_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .delete => return true,
            .list, .parenthesized, .tuple => current = parent,
            else => return false,
        }
    }

    return false;
}

pub fn parses_enum_names(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);
    assert(declaration.node.index() < context.front.node_count());

    if (context.front.language != .zig) return false;
    if (!declaration.field) return false;

    const container = declaration.node.ancestor_of(.@"struct") orelse return false;
    if (container.zig.kind() != .container_decl) return false;
    if (!container.zig.holds(.enum_keyword)) return false;
    return context.parsed_enums().holds(context, container);
}

pub fn container_name_of(context: *const Context, container: View) ?[]const u8 {
    assert(container.category() == .@"struct");

    const held = container.as_container() orelse return null;
    const named = held.name_token() orelse return null;
    const text = context.front_text(named);

    assert(text.len > 0);

    return text;
}

pub fn zig_container_named(context: *const Context, initial: ZigView) ZigNamed {
    assert(initial.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    var segments: [zig_path_segments_max][]const u8 = undefined;
    var depth: u32 = 0;
    var current = initial;

    for (0..zig_path_steps_max) |_| {
        const expression = zig_unwrap_expression(current);

        const container: ZigView = switch (expression.kind()) {
            .builtin_call => builtin: {
                if (!zig_is_this_builtin(context, expression)) {
                    return if (zig_is_import(context, expression)) .foreign else .unknown;
                }

                break :builtin zig_enclosing_container(expression);
            },
            .container_decl => expression,
            .field_access => {
                const last = expression.positions_of(.identifier).last() orelse return .unknown;
                if (depth == segments.len) return .unknown;

                segments[depth] = context.front_text(last);
                depth += 1;
                current = expression.child_first() orelse return .unknown;

                continue;
            },
            .identifier_node => {
                current = zig_value_declared(context, expression) orelse return .unknown;

                continue;
            },
            else => return .unknown,
        };

        if (depth == 0) return .{ .container = container };

        depth -= 1;

        current = zig_member_value(context, container, segments[depth]) orelse return .unknown;
    }

    return .unknown;
}

fn zig_enclosing_container(expression: ZigView) ZigView {
    assert(expression.kind() == .builtin_call);
    assert(expression.token_start() < expression.token_end());

    var current = expression;

    for (0..expression.index()) |_| {
        current = current.parent() orelse break;

        if (current.kind() == .container_decl) break;
    }

    assert(current.index() < expression.index());

    return current;
}

fn zig_is_import(context: *const Context, expression: ZigView) bool {
    assert(expression.kind() == .builtin_call);
    assert(expression.span().end() <= context.source.len);

    const builtin = expression.token_first(.builtin) orelse return false;

    return std.mem.eql(u8, context.front_text(builtin), import_builtin);
}

fn zig_member_value(context: *const Context, container: ZigView, name: []const u8) ?ZigView {
    assert(container.span().end() <= context.source.len);
    assert(name.len > 0);

    var members = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = container.index() },
    });

    for (0..members.candidates.remaining) |_| {
        const member = members.next() orelse return null;
        const held = member.zig.as_declaration() orelse continue;

        return held.value();
    }

    return null;
}

fn zig_value_declared(context: *const Context, identifier: ZigView) ?ZigView {
    assert(identifier.kind() == .identifier_node);
    assert(context.front.language == .zig);

    const bound = zig_resolved_binding(context, identifier.span()) orelse return null;
    const binding = context.front.bindings().at(bound);
    if (binding.node >= context.front.node_count()) return null;

    const node = context.view(binding.node).declaring_of().zig;
    if (node.kind() != .var_decl) return null;

    const held = node.as_declaration() orelse return null;

    return held.value();
}

fn zig_is_this_builtin(context: *const Context, node: scylla.zig.View) bool {
    assert(node.span().end() <= context.source.len);

    if (node.kind() != .builtin_call) return false;

    const builtin = node.token_first(.builtin) orelse return false;

    assert(builtin < context.front.tokens().len);

    return std.mem.eql(u8, context.front_text(builtin), "@This");
}

pub fn zig_unwrap_expression(initial: ZigView) ZigView {
    assert(initial.kind().is_node());

    var current = initial;

    for (0..target_depth_max) |_| {
        switch (current.kind()) {
            .@"comptime", .grouped_expression => {},
            else => break,
        }

        current = current.child_first() orelse break;
    }

    assert(current.kind().is_node());

    return current;
}

fn zig_declares_a_type(
    context: *const Context,
    declaration: *const Declaration,
    trimmed: []const u8,
) bool {
    assert(context.front.language == .zig);
    assert(declaration.token < context.tokens.len);
    assert(trimmed.len > 0);

    if (declaration.kind == .function) {
        return zig_function_returns_optional_type(context, declaration.node);
    }

    if (declaration.parameter) return zig_parameter_holds_type(context, declaration);
    if (declaration.field) return zig_field_holds_type(context, declaration);

    if (declaration.node.zig.kind() == .var_decl) {
        return zig_variable_holds_type(context, declaration, trimmed);
    }

    return false;
}

pub fn zig_text_is_type_annotation(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(text);
    if (trimmed.len == 0) return false;

    const inner = if (trimmed[0] == '?') scan.trim_ascii(trimmed[1..]) else trimmed;

    assert(inner.len <= trimmed.len);

    return std.mem.eql(u8, inner, "type");
}

fn zig_text_is_type_list_annotation(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(text);
    if (trimmed.len < 6) return false;
    if (trimmed[0] != '[') return false;

    const close = std.mem.findScalar(u8, trimmed, ']') orelse return false;
    var rest = scan.trim_ascii(trimmed[close + 1 ..]);

    if (std.mem.startsWith(u8, rest, "const")) {
        if (rest.len > 5) {
            if (!scan.is_identifier_part(rest[5])) rest = scan.trim_ascii(rest[5..]);
        }
    }

    assert(rest.len <= trimmed.len);

    return zig_text_is_type_annotation(rest);
}

pub fn zig_function_returns_optional_type(context: *const Context, node: View) bool {
    assert(context.front.language == .zig);
    assert(node.span().end() <= context.source.len);

    const function = node.as_function() orelse return false;
    const span = support.returns_span(context, function) orelse return false;

    return zig_text_is_type_annotation(span.text(context.source));
}

fn zig_parameter_holds_type(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.parameter);
    assert(declaration.token < context.tokens.len);

    if (zig_parameter_token_is_type(context, declaration.token)) return true;

    const offset = context.tokens[declaration.token].offset;
    const spelled = parameter_type_of(context, declaration.node, offset) orelse return false;

    return zig_text_is_type_annotation(spelled);
}

pub fn zig_parameter_token_is_type(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);
    assert(context.front.language == .zig);

    const colon = context.significant_after(token) orelse return false;
    if (!context.tokens[colon].is_punctuation(.colon)) return false;

    const first = context.significant_after(colon) orelse return false;
    const text = context.text(context.tokens[first]);
    if (std.mem.eql(u8, text, "type")) return true;
    if (!std.mem.eql(u8, text, "?")) return false;

    const second = context.significant_after(first) orelse return false;

    return std.mem.eql(u8, context.text(context.tokens[second]), "type");
}

fn zig_field_holds_type(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.field);
    assert(declaration.token < context.tokens.len);

    if (declaration.node.zig.kind() != .container_field) return false;

    if (!declaration.node.zig.holds(.colon)) {
        const container = declaration.node.ancestor_of(.@"struct") orelse return false;
        if (container.zig.kind() != .container_decl) return false;
        return container.zig.holds(.struct_keyword);
    }

    const field = declaration.node.as_field() orelse return false;
    const spelled = field.type_of() orelse return false;

    return zig_text_is_type_annotation(spelled.text(context.source));
}

fn zig_variable_holds_type(
    context: *const Context,
    declaration: *const Declaration,
    trimmed: []const u8,
) bool {
    assert(declaration.node.zig.kind() == .var_decl);
    assert(trimmed.len > 0);

    const held = declaration.node.zig.as_declaration() orelse return false;

    if (held.type_of()) |spelled| {
        return zig_text_is_type_annotation(spelled.text(context.source));
    }

    if (held.is_mutable()) return false;

    const value = held.value() orelse return false;

    return zig_expression_is_type(context, value, trimmed);
}

pub fn zig_expression_is_type(context: *const Context, root: ZigView, trimmed: []const u8) bool {
    assert(root.span().end() <= context.source.len);
    assert(trimmed.len > 0);

    var worklist: TypeWorklist = .{ .count = 0, .items = undefined, .overflowed = false };
    var seen_type = false;

    worklist.push(root);

    for (0..worklist_count_max * 2) |_| {
        const expression = worklist.pop() orelse return !worklist.overflowed and seen_type;

        switch (expression.kind()) {
            .@"comptime", .grouped_expression, .unwrap_optional => {
                const inner = expression.child_first() orelse return false;

                worklist.push(inner);
            },
            .block => {
                if (!zig_push_block_breaks(context, expression, &worklist)) return false;
            },
            .@"if" => {
                if (!zig_push_if_branches(context, expression, &worklist)) return false;
            },
            .@"switch" => {
                if (!zig_push_switch_arms(context, expression, &worklist)) return false;
            },
            .@"orelse" => {
                if (!zig_push_orelse_branch(context, expression, &worklist)) return false;
            },
            else => {
                if (!zig_leaf_is_type(context, expression, trimmed)) return false;

                seen_type = true;
            },
        }
    }

    return false;
}

fn zig_block_label(context: *const Context, block: ZigView) ?[]const u8 {
    assert(block.kind() == .block);
    assert(block.span().end() <= context.source.len);

    const brace = block.token_first(.brace_open) orelse return null;
    const colon = block.token_first(.colon) orelse return null;
    if (colon >= brace) return null;
    if (colon <= block.token_start()) return null;

    const label_position = colon - 1;
    if (block.token_kind(label_position) != .identifier) return null;
    return context.front_text(label_position);
}

fn zig_push_block_breaks(
    context: *const Context,
    block: ZigView,
    worklist: *TypeWorklist,
) bool {
    assert(block.kind() == .block);
    assert(worklist.count <= worklist_count_max);

    const label = zig_block_label(context, block) orelse return false;
    const block_end = block.span().end();
    const total = context.front.node_count();
    var pushed: u32 = 0;

    for (block.index() + 1..total) |position| {
        const node = context.view(@intCast(position)).zig;
        if (node.span().offset >= block_end) break;
        if (node.kind() != .@"break") continue;
        if (!zig_break_targets_block(context, node, .{ .block = block, .label = label })) continue;

        const value = node.child_first() orelse return false;

        if (!zig_expression_is_diverging_or_null(context, value)) worklist.push(value);

        pushed += 1;
    }

    return pushed > 0;
}

fn zig_break_targets_block(
    context: *const Context,
    branch: ZigView,
    target: struct { block: ZigView, label: []const u8 },
) bool {
    assert(branch.kind() == .@"break");
    assert(target.block.kind() == .block);
    assert(target.label.len > 0);

    const colon = branch.token_first(.colon) orelse return false;
    if (colon + 1 >= branch.token_end()) return false;
    if (branch.token_kind(colon + 1) != .identifier) return false;
    if (!std.mem.eql(u8, context.front_text(colon + 1), target.label)) return false;

    var current = branch;

    for (0..context.front.node_count()) |_| {
        const parent = current.parent() orelse return false;
        if (parent.index() == target.block.index()) return true;

        switch (parent.kind()) {
            .container_decl, .fn_decl, .test_decl => return false,
            .block => {
                if (zig_block_label(context, parent)) |inner_label| {
                    if (std.mem.eql(u8, inner_label, target.label)) return false;
                }
            },
            else => {},
        }

        current = parent;
    }

    return false;
}

fn zig_push_if_branches(
    context: *const Context,
    expression: ZigView,
    worklist: *TypeWorklist,
) bool {
    assert(expression.kind() == .@"if");
    assert(worklist.count <= worklist_count_max);

    var children = expression.children();
    _ = children.next() orelse return false;

    const then_arm = children.next() orelse return false;

    if (!zig_expression_is_diverging_or_null(context, then_arm)) worklist.push(then_arm);

    if (children.next()) |else_arm| {
        if (!zig_expression_is_diverging_or_null(context, else_arm)) worklist.push(else_arm);
    }

    return true;
}

fn zig_push_switch_arms(
    context: *const Context,
    expression: ZigView,
    worklist: *TypeWorklist,
) bool {
    assert(expression.kind() == .@"switch");
    assert(worklist.count <= worklist_count_max);

    var cases = expression.children_of(.switch_case);
    var pushed: u32 = 0;

    for (0..cases.remaining) |_| {
        const case = cases.next() orelse break;
        if (!case.holds(.arrow)) return false;

        const arm = case.children().last() orelse return false;

        if (!zig_expression_is_diverging_or_null(context, arm)) worklist.push(arm);

        pushed += 1;
    }

    return pushed > 0;
}

fn zig_push_orelse_branch(
    context: *const Context,
    expression: ZigView,
    worklist: *TypeWorklist,
) bool {
    assert(expression.kind() == .@"orelse");
    assert(worklist.count <= worklist_count_max);

    var children = expression.children();
    const left = children.next() orelse return false;
    const right = children.next() orelse return false;

    if (zig_expression_is_diverging_or_null(context, right)) {
        worklist.push(left);

        return true;
    }

    if (zig_expression_is_literal_value(left)) return false;

    worklist.push(right);

    return true;
}

fn zig_expression_is_literal_value(expression: ZigView) bool {
    assert(expression.kind().is_node());

    const unwrapped = zig_unwrap_expression(expression);

    assert(unwrapped.kind().is_node());

    return switch (unwrapped.kind()) {
        .char_literal, .multiline_string_literal, .number_literal, .string_literal => true,
        else => false,
    };
}

fn zig_expression_is_diverging_or_null(context: *const Context, initial: ZigView) bool {
    assert(initial.span().end() <= context.source.len);

    const expression = zig_unwrap_expression(initial);

    assert(expression.span().end() <= context.source.len);

    return switch (expression.kind()) {
        .@"break", .@"continue", .@"return", .unreachable_literal => true,
        .identifier_node => std.mem.eql(u8, expression.text(context.source), "null"),
        .builtin_call => zig_is_diverging_builtin(context, expression),
        .block => block: {
            if (zig_block_label(context, expression) != null) break :block false;

            const last = expression.children().last() orelse break :block false;

            break :block switch (last.kind()) {
                .@"break", .@"continue", .@"return", .unreachable_literal => true,
                .builtin_call => zig_is_diverging_builtin(context, last),
                else => false,
            };
        },
        else => false,
    };
}

fn zig_is_diverging_builtin(context: *const Context, expression: ZigView) bool {
    assert(expression.kind() == .builtin_call);
    assert(expression.span().end() <= context.source.len);

    const builtin = expression.token_first(.builtin) orelse return false;
    const text = context.front_text(builtin);
    if (std.mem.eql(u8, text, compile_error_builtin)) return true;
    return std.mem.eql(u8, text, panic_builtin);
}

fn zig_leaf_is_type(context: *const Context, expression: ZigView, trimmed: []const u8) bool {
    assert(expression.span().end() <= context.source.len);
    assert(trimmed.len > 0);

    return switch (expression.kind()) {
        .anyframe_type,
        .array_type,
        .container_decl,
        .error_set_decl,
        .error_union,
        .fn_proto,
        .merge_error_sets,
        .optional_type,
        .ptr_type,
        .tagged_union,
        => true,
        .identifier_node => identifier: {
            const text = expression.text(context.source);
            if (support.is_primitive_type(context, text)) break :identifier true;
            if (is_title_case(text)) break :identifier true;
            break :identifier zig_identifier_declared_as_type(context, expression);
        },
        .field_access => field: {
            const last = expression.positions_of(.identifier).last() orelse break :field false;
            if (is_title_case(zig_unquote_identifier(context.front_text(last)))) {
                break :field true;
            }

            break :field zig_field_access_is_type_information_type(context, expression);
        },
        .array_access => array: {
            const base = expression.child_first() orelse break :array false;
            break :array zig_iterable_literal_or_field(context, base) or
                zig_identifier_declared_as_type_list(context, base);
        },
        .builtin_call => builtin: {
            const name = expression.token_first(.builtin) orelse break :builtin false;
            const text = context.front_text(name);
            if (scan.word_in(&zig_type_builtins, text)) break :builtin true;

            if (std.mem.eql(u8, text, import_builtin)) {
                break :builtin is_title_case(trimmed);
            }

            break :builtin false;
        },
        .call => call: {
            const held = expression.as_call() orelse break :call false;
            const named = held.name_token() orelse break :call false;
            if (is_title_case(context.front_text(named))) break :call true;
            break :call zig_call_returns_type(context, expression);
        },
        else => false,
    };
}

pub fn zig_field_access_is_type_information_type(
    context: *const Context,
    expression: ZigView,
) bool {
    assert(expression.kind() == .field_access);
    assert(expression.span().end() <= context.source.len);

    const last = expression.positions_of(.identifier).last() orelse return false;
    const member = zig_unquote_identifier(context.front_text(last));
    if (scan.word_in(&zig_type_information_unambiguous_fields, member)) return true;

    const receiver = expression.child_first() orelse return false;

    if (scan.word_in(&zig_type_information_fields, member)) {
        if (zig_receiver_is_type_information(context, receiver)) return true;
    }

    if (receiver.kind() == .identifier_node) {
        return zig_receiver_has_type_field(context, receiver, member);
    }

    if (receiver.kind() == .array_access) {
        if (std.mem.eql(u8, member, "type")) {
            const base = receiver.child_first() orelse return false;
            return naming_support.zig_expression_yields_struct_fields(context, base);
        }
    }

    return false;
}

fn zig_receiver_has_type_field(
    context: *const Context,
    receiver: ZigView,
    member: []const u8,
) bool {
    assert(receiver.kind() == .identifier_node);
    assert(member.len > 0);

    const bound = zig_resolved_binding(context, receiver.span()) orelse return false;
    const binding = context.front.bindings().at(bound);

    if (binding.class == .parameter) {
        if (binding.node >= context.front.node_count()) return false;

        const node = context.view(binding.node).declaring_of();
        const spelled = parameter_type_of(context, node, binding.name.offset) orelse return false;

        return zig_type_text_has_type_field(context, &.{ .member = member, .spelled = spelled });
    }

    if (binding.class != .constant) {
        if (binding.class != .local) return false;
    }

    if (binding.node >= context.front.node_count()) return false;

    const node = context.view(binding.node).declaring_of().zig;

    if (node.kind() == .var_decl) {
        const held = node.as_declaration() orelse return false;

        if (held.type_of()) |spelled| {
            return zig_type_text_has_type_field(context, &.{
                .member = member,
                .spelled = spelled.text(context.source),
            });
        }

        const value = held.value() orelse return false;

        return zig_value_is_struct_field(context, zig_unwrap_expression(value), member);
    }

    if (node.kind() == .@"for") {
        if (!std.mem.eql(u8, member, "type")) return false;

        const capture_index = naming_support.zig_for_capture_index_at(
            context,
            node,
            binding.name.offset,
        ) orelse 0;

        const input = zig_for_input_at(node, capture_index) orelse return false;

        return naming_support.zig_expression_yields_struct_fields(context, input);
    }

    return false;
}

fn zig_type_text_has_type_field(
    context: *const Context,
    options: *const struct { member: []const u8, spelled: []const u8 },
) bool {
    assert(options.spelled.len <= context.source.len);
    assert(options.member.len > 0);

    const name = zig_base_type_name(options.spelled) orelse return false;

    if (zig_struct_named_has_type_field(context, &.{
        .member = options.member,
        .struct_name = name,
    })) return true;

    if (!std.mem.eql(u8, options.member, "type")) return false;
    return scan.word_in(&zig_field_information_types, name);
}

fn zig_value_is_struct_field(context: *const Context, value: ZigView, member: []const u8) bool {
    assert(value.span().end() <= context.source.len);
    assert(member.len > 0);

    if (!std.mem.eql(u8, member, "type")) return false;

    if (value.kind() == .call) {
        const held = value.as_call() orelse return false;
        const named = held.name_token() orelse return false;

        return std.mem.eql(u8, context.front_text(named), "fieldInfo");
    }

    if (value.kind() != .array_access) return false;

    const base = value.child_first() orelse return false;

    return naming_support.zig_expression_yields_struct_fields(context, base);
}

fn zig_base_type_name(spelled: []const u8) ?[]const u8 {
    assert(spelled.len <= std.math.maxInt(u32));

    var text = scan.trim_ascii(spelled);

    for (0..alias_depth_max) |_| {
        if (text.len == 0) return null;

        switch (text[0]) {
            '?', '*' => {
                text = scan.trim_ascii(text[1..]);

                continue;
            },
            else => {},
        }

        if (std.mem.startsWith(u8, text, "const")) {
            if (text.len > 5) {
                if (!scan.is_identifier_part(text[5])) {
                    text = scan.trim_ascii(text[5..]);

                    continue;
                }
            }
        }

        break;
    }

    if (text.len == 0) return null;

    const segment = segment_last(text);
    if (segment.len == 0) return null;
    return segment;
}

fn zig_struct_named_has_type_field(
    context: *const Context,
    options: *const struct { member: []const u8, struct_name: []const u8 },
) bool {
    assert(context.front.language == .zig);
    assert(options.struct_name.len > 0);
    assert(options.member.len > 0);

    var declarations = context.nodes().nodes_of(&.{
        .category = .declaration,
        .name = options.struct_name,
        .spelling = .unquoted,
    });

    for (0..context.front.node_count()) |_| {
        const node = declarations.next() orelse break;
        if (node.zig.kind() != .var_decl) continue;

        const held = node.zig.as_declaration() orelse continue;
        const named = held.name_token() orelse continue;

        if (!std.mem.eql(
            u8,
            zig_unquote_identifier(context.front_text(named)),
            options.struct_name,
        )) {
            continue;
        }

        const value = held.value() orelse continue;
        const unwrapped = zig_unwrap_expression(value);
        if (unwrapped.kind() != .container_decl) continue;
        if (zig_container_has_type_field(context, unwrapped, options.member)) return true;
    }

    return false;
}

fn zig_container_has_type_field(
    context: *const Context,
    container: ZigView,
    member: []const u8,
) bool {
    assert(container.kind() == .container_decl);
    assert(member.len > 0);

    var fields = container.children_of(.container_field);

    for (0..fields.remaining) |_| {
        const node = fields.next() orelse break;
        if (!node.holds(.colon)) continue;

        const field = node.as_field() orelse continue;
        const token = field.name_token() orelse continue;
        if (!std.mem.eql(u8, zig_unquote_identifier(context.front_text(token)), member)) continue;

        const spelled = field.type_of() orelse continue;
        if (zig_text_is_type_annotation(spelled.text(context.source))) return true;
    }

    return false;
}

fn zig_receiver_is_type_information(context: *const Context, receiver: ZigView) bool {
    assert(receiver.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    return switch (receiver.kind()) {
        .field_access => field: {
            const last = receiver.positions_of(.identifier).last() orelse break :field false;
            const variant = zig_unquote_identifier(context.front_text(last));
            break :field scan.word_in(&zig_type_information_variants, variant);
        },
        .builtin_call => builtin: {
            const name = receiver.token_first(.builtin) orelse break :builtin false;
            break :builtin std.mem.eql(u8, context.front_text(name), type_information_builtin);
        },
        .identifier_node => zig_identifier_is_type_information_receiver(context, receiver),
        else => false,
    };
}

fn zig_identifier_is_type_information_receiver(context: *const Context, receiver: ZigView) bool {
    assert(receiver.kind() == .identifier_node);
    assert(receiver.span().end() <= context.source.len);

    const bound = zig_resolved_binding(context, receiver.span()) orelse return false;
    const binding = context.front.bindings().at(bound);
    if (binding.node >= context.front.node_count()) return false;

    const node = context.view(binding.node).declaring_of().zig;

    if (node.kind() == .var_decl) {
        const held = node.as_declaration() orelse return false;
        const value = held.value() orelse return false;
        const unwrapped = zig_unwrap_expression(value);

        if (unwrapped.kind() == .builtin_call) {
            const name = unwrapped.token_first(.builtin) orelse return false;
            return std.mem.eql(u8, context.front_text(name), type_information_builtin);
        }

        if (unwrapped.kind() == .field_access) {
            const last = unwrapped.positions_of(.identifier).last() orelse return false;
            const variant = zig_unquote_identifier(context.front_text(last));
            return scan.word_in(&zig_type_information_variants, variant);
        }
    }

    if (node.kind() != .switch_case) return false;

    const parent = node.parent() orelse return false;
    if (parent.kind() != .@"switch") return false;

    const subject = parent.child_first() orelse return false;
    const unwrapped = zig_unwrap_expression(subject);
    if (unwrapped.kind() != .builtin_call) return false;

    const name = unwrapped.token_first(.builtin) orelse return false;

    return std.mem.eql(u8, context.front_text(name), type_information_builtin);
}

pub fn zig_call_returns_type(context: *const Context, call: ZigView) bool {
    assert(call.kind() == .call);
    assert(call.span().end() <= context.source.len);

    const held = call.as_call() orelse return false;
    const callee = held.callee() orelse return false;
    if (callee.kind() != .identifier_node) return false;

    const bound = zig_resolved_binding(context, callee.span()) orelse return false;
    const binding = context.front.bindings().at(bound);
    if (binding.class != .function) return false;
    if (binding.node >= context.front.node_count()) return false;
    return zig_function_returns_optional_type(context, context.view(binding.node));
}

pub fn zig_identifier_declared_as_type(context: *const Context, identifier: ZigView) bool {
    assert(identifier.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    if (identifier.kind() != .identifier_node) return false;

    const bound = zig_resolved_binding(context, identifier.span()) orelse return false;
    const binding = context.front.bindings().at(bound);

    if (binding.class == .parameter) {
        const token = context.lexer_index_at(binding.name.offset) orelse return false;
        return zig_parameter_token_is_type(context, token);
    }

    if (binding.class != .constant) {
        if (binding.class != .local) return false;
    }

    if (binding.node >= context.front.node_count()) return false;

    const view = context.view(binding.node).declaring_of();
    if (view.declares_a_container()) return true;
    if (view.zig.kind() != .var_decl) return false;

    const held = view.zig.as_declaration() orelse return false;

    if (held.type_of()) |spelled| {
        return zig_text_is_type_annotation(spelled.text(context.source));
    }

    if (held.is_mutable()) return false;

    const value = held.value() orelse return false;
    const unwrapped = zig_unwrap_expression(value);

    return switch (unwrapped.kind()) {
        .field_access => zig_field_access_is_type_information_type(context, unwrapped),
        .call => zig_call_returns_type(context, unwrapped),
        else => false,
    };
}

pub fn zig_for_input_at(node: ZigView, target: u32) ?ZigView {
    assert(node.kind() == .@"for");
    assert(target <= node.token_end() - node.token_start());

    const close = node.token_first(.paren_close) orelse return null;
    var children = node.children();
    var index: u32 = 0;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_end() > close) break;
        if (index == target) return child;

        index += 1;
    }

    return null;
}

pub fn zig_iterable_literal_or_field(context: *const Context, input: ZigView) bool {
    assert(input.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    return switch (input.kind()) {
        .struct_init, .array_init => init: {
            const header = input.child_first() orelse break :init false;
            if (header.kind() != .array_type) break :init false;

            const element = header.children().last() orelse break :init false;
            break :init zig_text_is_type_annotation(element.text(context.source));
        },
        .field_access => field: {
            const last = input.positions_of(.identifier).last() orelse break :field false;
            const member = zig_unquote_identifier(context.front_text(last));
            break :field scan.word_in(&zig_type_list_fields, member);
        },
        else => false,
    };
}

pub fn zig_identifier_declared_as_type_list(context: *const Context, identifier: ZigView) bool {
    assert(identifier.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    if (identifier.kind() != .identifier_node) return false;

    const bound = zig_resolved_binding(context, identifier.span()) orelse return false;
    const binding = context.front.bindings().at(bound);

    if (binding.class == .parameter) {
        const token = context.lexer_index_at(binding.name.offset) orelse return false;
        return zig_parameter_token_is_type_list(context, token);
    }

    if (binding.class != .constant) {
        if (binding.class != .local) return false;
    }

    if (binding.node >= context.front.node_count()) return false;

    const node = context.view(binding.node).declaring_of().zig;
    if (node.kind() != .var_decl) return false;

    const held = node.as_declaration() orelse return false;

    if (held.type_of()) |spelled| {
        return zig_text_is_type_list_annotation(spelled.text(context.source));
    }

    const value = held.value() orelse return false;

    return zig_iterable_literal_or_field(context, zig_unwrap_expression(value));
}

fn zig_parameter_token_is_type_list(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);
    assert(context.front.language == .zig);

    const colon = context.significant_after(token) orelse return false;
    if (!context.tokens[colon].is_punctuation(.colon)) return false;

    const start = context.significant_after(colon) orelse return false;
    if (!context.tokens[start].is_punctuation(.bracket_open)) return false;

    const close = context.pairs.partner_of(start) orelse return false;
    var cursor = context.significant_after(close) orelse return false;

    if (std.mem.eql(u8, context.text(context.tokens[cursor]), "const")) {
        cursor = context.significant_after(cursor) orelse return false;
    }

    const text = context.text(context.tokens[cursor]);
    if (std.mem.eql(u8, text, "type")) return true;
    if (!std.mem.eql(u8, text, "?")) return false;

    const next = context.significant_after(cursor) orelse return false;

    return std.mem.eql(u8, context.text(context.tokens[next]), "type");
}

pub fn zig_resolved_binding(context: *const Context, span: Span) ?u32 {
    assert(span.end() <= context.source.len);
    assert(context.front.language == .zig);

    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(span) orelse return null;
    const reference = bindings.reference_at(reference_index);

    assert(reference.resolution == .bound);

    const bound = reference.resolution.bound;
    if (bound >= bindings.count()) return null;
    return bound;
}

pub fn zig_unquote_identifier(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 3) return text;
    if (!std.mem.startsWith(u8, text, "@\"")) return text;
    if (text[text.len - 1] != '"') return text;

    const inner = text[2 .. text.len - 1];

    assert(inner.len + 3 == text.len);

    return inner;
}

fn python_declares_a_type(
    context: *const Context,
    declaration: *const Declaration,
    trimmed: []const u8,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(trimmed.len > 0);

    if (declaration.node.python.kind() == .type_alias) return true;
    if (declaration.kind == .function) return false;

    if (declaration.parameter) {
        if (!is_title_case(trimmed)) return false;
        return python_parameter_annotation_is_type(context, declaration);
    }

    if (declaration.field) {
        if (!python_single_attribute_target(context, declaration)) return false;
    }

    const held = declaration.node.as_declaration() orelse return false;

    if (held.type_of()) |annotation| {
        if (python_resolve_symbol(context, annotation.span(), &.{
            .modules = &python_typing_modules,
            .targets = &python_type_alias_names,
        }) != null) return true;

        if (is_title_case(trimmed)) {
            if (python_annotation_is_metatype(context, annotation.span())) return true;
        }
    }

    const value = held.value() orelse return false;
    if (value != .python) return false;
    if (python_calls_type_constructor(context, value.python)) return true;
    if (python_value_is_type_expression(context, value.python)) return true;
    if (!is_title_case(trimmed)) return false;
    if (naming_python.subscript_takes_a_variable(context, value.python)) return true;
    return python_value_is_class_binding(context, value.python);
}

fn python_single_attribute_target(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);
    assert(declaration.field);

    if (context.front.language != .python) return false;

    const statement = declaration.node.python;
    const offset = context.tokens[declaration.token].offset;

    return switch (statement.kind()) {
        .ann_assign => ann: {
            const first = statement.child_first() orelse break :ann false;
            break :ann first.kind() == .attribute and first.span().contains(offset);
        },
        .assign => assign: {
            const assigned = statement.as_assign() orelse break :assign false;
            var targets = assigned.targets();

            for (0..targets.remaining) |_| {
                const target = targets.next() orelse break;
                if (!target.span().contains(offset)) continue;
                break :assign target.unwrap_parenthesized().kind() == .attribute;
            }

            break :assign false;
        },
        else => false,
    };
}

fn python_parameter_annotation_is_type(
    context: *const Context,
    declaration: *const Declaration,
) bool {
    assert(context.front.language == .python);
    assert(declaration.parameter);
    assert(declaration.token < context.tokens.len);

    const offset = context.tokens[declaration.token].offset;
    const span = parameter_type_span(context, declaration.node, offset) orelse return false;

    return python_annotation_is_metatype(context, span);
}

fn python_annotation_is_metatype(context: *const Context, root: Span) bool {
    assert(context.front.language == .python);
    assert(root.end() <= context.source.len);

    var stack: [target_depth_max]Span = undefined;
    var count: u32 = 1;
    var seen_metatype = false;

    stack[0] = root;

    for (0..target_depth_max * 2) |_| {
        if (count == 0) return seen_metatype;

        count -= 1;

        const span = python_unwrap_annotation_span(context.source, stack[count]);
        if (span.length == 0) return false;

        const text = context.span_text(span);
        if (std.mem.eql(u8, text, "None")) continue;

        if (python_annotation_split_union(context.source, span, &stack, &count)) continue;

        if (text[text.len - 1] == ']') {
            if (!python_metatype_subscript_step(
                context,
                span,
                &.{ .count = &count, .seen = &seen_metatype, .stack = &stack },
            )) return false;

            continue;
        }

        if (!python_span_names_metatype(context, span)) return false;

        seen_metatype = true;
    }

    return false;
}

fn python_metatype_subscript_step(
    context: *const Context,
    span: Span,
    state: *const MetatypeState,
) bool {
    assert(span.end() <= context.source.len);
    assert(state.count.* <= target_depth_max);

    const text = context.span_text(span);
    const bracket = python_matching_bracket_open(text) orelse return false;
    const head: Span = .{ .length = bracket, .offset = span.offset };
    const inner: Span = .{
        .length = span.length - bracket - 2,
        .offset = span.offset + bracket + 1,
    };

    if (python_span_names_metatype(context, head)) {
        state.seen.* = true;

        return true;
    }

    if (python_span_is_metatype_wrapper(context, head, &python_metatype_single_wrappers)) {
        if (state.count.* >= target_depth_max) return false;

        state.stack[state.count.*] = inner;
        state.count.* += 1;

        return true;
    }

    if (python_span_is_metatype_wrapper(context, head, &python_metatype_annotated)) {
        if (state.count.* >= target_depth_max) return false;

        state.stack[state.count.*] = python_first_comma_item(context.source, inner);
        state.count.* += 1;

        return true;
    }

    if (python_span_is_metatype_wrapper(context, head, &python_metatype_union)) {
        return python_push_comma_items(context.source, inner, state.stack, state.count);
    }

    return false;
}

fn python_unwrap_annotation_span(source: []const u8, initial: Span) Span {
    assert(initial.end() <= source.len);

    var current = span_trimmed(source, initial);

    for (0..alias_depth_max) |_| {
        if (current.length < 2) break;

        const text = current.text(source);

        if (text[0] == '(') {
            if (text[text.len - 1] == ')') {
                if (python_parens_wrap_whole(text)) {
                    current = span_trimmed(source, .{
                        .length = current.length - 2,
                        .offset = current.offset + 1,
                    });

                    continue;
                }
            }
        }

        const stripped = python_strip_outer_quotes_span(source, current);

        if (!std.meta.eql(stripped, current)) {
            current = span_trimmed(source, stripped);

            continue;
        }

        break;
    }

    assert(current.end() <= source.len);

    return current;
}

fn python_parens_wrap_whole(text: []const u8) bool {
    assert(text.len >= 2);
    assert(text[0] == '(');

    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) return false;

                depth -= 1;

                if (depth == 0) return index + 1 == text.len;
            },
            else => {},
        }
    }

    return false;
}

pub fn python_strip_outer_quotes_span(source: []const u8, span: Span) Span {
    assert(span.end() <= source.len);

    const text = span.text(source);
    if (text.len < 2) return span;

    const quote = text[0];

    switch (quote) {
        '"', '\'' => {},
        else => return span,
    }

    if (text[text.len - 1] != quote) return span;

    const triple = [_]u8{ quote, quote, quote };

    const width: u32 = width: {
        if (text.len < 6) break :width 1;
        if (!std.mem.startsWith(u8, text, &triple)) break :width 1;
        if (!std.mem.endsWith(u8, text, &triple)) break :width 1;
        break :width 3;
    };

    const body = text[width .. text.len - width];
    var escaped = false;
    var quote_count: u32 = 0;

    for (body) |byte| {
        if (escaped) {
            escaped = false;
            quote_count = 0;

            continue;
        }

        if (byte == '\\') {
            escaped = true;
            quote_count = 0;

            continue;
        }

        if (byte == quote) {
            quote_count += 1;

            if (quote_count == width) return span;
        } else {
            quote_count = 0;
        }
    }

    return .{ .length = span.length - width * 2, .offset = span.offset + width };
}

fn python_annotation_split_union(
    source: []const u8,
    span: Span,
    stack: *[target_depth_max]Span,
    count: *u32,
) bool {
    assert(span.end() <= source.len);
    assert(count.* <= target_depth_max);

    const text = span.text(source);
    var depth: u32 = 0;
    var quote: u8 = 0;
    var start: u32 = 0;
    var found = false;

    for (text, 0..) |byte, index| {
        if (quote != 0) {
            if (byte == quote) quote = 0;

            continue;
        }

        switch (byte) {
            '"', '\'' => quote = byte,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            '|' => {
                if (depth != 0) continue;

                found = true;

                if (count.* >= target_depth_max) return false;

                stack[count.*] = .{
                    .length = @intCast(index - start),
                    .offset = span.offset + start,
                };

                count.* += 1;
                start = @intCast(index + 1);
            },
            else => {},
        }
    }

    if (!found) return false;
    if (count.* >= target_depth_max) return false;

    stack[count.*] = .{ .length = span.length - start, .offset = span.offset + start };
    count.* += 1;

    return true;
}

fn python_matching_bracket_open(text: []const u8) ?u32 {
    assert(text.len > 0);
    assert(text[text.len - 1] == ']');

    var depth: u32 = 0;
    var index = text.len;

    for (0..text.len) |_| {
        index -= 1;

        const byte = text[index];

        switch (byte) {
            ']', ')', '}' => depth += 1,
            '[', '(', '{' => {
                if (depth == 0) return null;

                depth -= 1;

                if (depth > 0) continue;
                if (byte != '[') return null;

                const open: u32 = @intCast(index);

                assert(open < text.len - 1);

                return open;
            },
            else => {},
        }
    }

    return null;
}

fn python_first_comma_item(source: []const u8, span: Span) Span {
    assert(span.end() <= source.len);

    const text = span.text(source);
    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ',' => {
                if (depth == 0) return .{ .length = @intCast(index), .offset = span.offset };
            },
            else => {},
        }
    }

    return span;
}

fn python_push_comma_items(
    source: []const u8,
    span: Span,
    stack: *[target_depth_max]Span,
    count: *u32,
) bool {
    assert(span.end() <= source.len);
    assert(count.* <= target_depth_max);

    const text = span.text(source);
    var depth: u32 = 0;
    var start: u32 = 0;
    var pushed: u32 = 0;

    for (text, 0..) |byte, index| {
        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ',' => {
                if (depth != 0) continue;

                const part = span_trimmed(source, .{
                    .length = @intCast(index - start),
                    .offset = span.offset + start,
                });

                if (part.length > 0) {
                    if (count.* >= target_depth_max) return false;

                    stack[count.*] = part;
                    count.* += 1;
                    pushed += 1;
                }

                start = @intCast(index + 1);
            },
            else => {},
        }
    }

    const tail = span_trimmed(source, .{
        .length = span.length - start,
        .offset = span.offset + start,
    });

    if (tail.length > 0) {
        if (count.* >= target_depth_max) return false;

        stack[count.*] = tail;
        count.* += 1;
        pushed += 1;
    }

    return pushed > 0;
}

fn python_span_names_metatype(context: *const Context, span: Span) bool {
    assert(span.end() <= context.source.len);
    assert(context.front.language == .python);

    const trimmed = span_trimmed(context.source, span);
    if (trimmed.length == 0) return false;

    if (python_resolve_symbol(context, trimmed, &.{
        .modules = &python_builtins_modules,
        .targets = &python_builtin_type_names,
    }) != null) return true;

    return python_resolve_symbol(context, trimmed, &.{
        .modules = &python_typing_modules,
        .targets = &python_typing_type_names,
    }) != null;
}

fn python_span_is_metatype_wrapper(
    context: *const Context,
    span: Span,
    targets: []const []const u8,
) bool {
    assert(span.end() <= context.source.len);
    assert(targets.len > 0);

    const trimmed = span_trimmed(context.source, span);
    if (trimmed.length == 0) return false;

    return python_resolve_symbol(context, trimmed, &.{
        .modules = &python_typing_modules,
        .targets = targets,
    }) != null;
}

fn python_calls_type_constructor(context: *const Context, value: PythonView) bool {
    assert(value.span().end() <= context.source.len);
    assert(context.front.language == .python);

    if (value.kind() != .call) return false;

    const call = value.as_call() orelse return false;
    const callee = call.callee() orelse return false;

    switch (callee.kind()) {
        .attribute, .name_node => {},
        else => return false,
    }

    const span = callee.span();

    if (python_resolve_symbol(context, span, &.{
        .modules = &python_typing_modules,
        .targets = &python_typing_constructors,
    }) != null) return true;

    if (python_resolve_symbol(context, span, &.{
        .modules = &python_collections_modules,
        .targets = &python_collections_constructors,
    }) != null) return true;

    if (python_resolve_symbol(context, span, &.{
        .modules = &python_enum_modules,
        .targets = &python_enum_constructors,
    }) != null) return true;

    return python_resolve_symbol(context, span, &.{
        .modules = &python_django_model_modules,
        .targets = &python_django_enum_constructors,
    }) != null;
}

pub fn python_resolve_symbol(
    context: *const Context,
    span: Span,
    options: *const struct {
        modules: []const []const u8,
        targets: []const []const u8,
    },
) ?[]const u8 {
    assert(span.end() <= context.source.len);
    assert(options.modules.len > 0);
    assert(options.targets.len > 0);

    if (context.front.language != .python) return null;

    var current = span;

    for (0..alias_depth_max) |_| {
        const trimmed = span_trimmed(context.source, current);
        if (trimmed.length == 0) return null;

        const text = context.span_text(trimmed);

        if (std.mem.findScalarLast(u8, text, '.')) |dot| {
            const leaf = scan.trim_ascii(text[dot + 1 ..]);
            if (leaf.len == 0) return null;
            if (!scan.word_listed(options.targets, leaf)) return null;

            const prefix: Span = .{ .length = @intCast(dot), .offset = trimmed.offset };
            if (python_prefix_is_module(context, prefix, options.modules)) return leaf;
            return null;
        }

        const bound = python_binding_at(context, trimmed) orelse {
            if (scan.word_listed(options.targets, text)) return text;
            return null;
        };

        switch (bound.class) {
            .import => return python_imported_target(context, bound, &.{
                .local = text,
                .modules = options.modules,
                .targets = options.targets,
            }),
            .constant, .local => {
                const value = python_assigned_value(context, bound) orelse return null;
                const next = value.span();

                if (next.offset == current.offset) {
                    if (next.length == current.length) return null;
                }

                current = next;
            },
            else => return null,
        }
    }

    return null;
}

pub fn span_trimmed(source: []const u8, span: Span) Span {
    assert(span.end() <= source.len);
    assert(source.len <= std.math.maxInt(u32));

    var start = span.offset;
    var end = span.end();

    for (0..span.length) |_| {
        if (start == end) break;
        if (!scan.is_ascii_whitespace(source[start])) break;

        start += 1;
    }

    for (0..end - start) |_| {
        if (end == start) break;
        if (!scan.is_ascii_whitespace(source[end - 1])) break;

        end -= 1;
    }

    assert(start <= end);
    assert(end <= source.len);

    return .{ .length = end - start, .offset = start };
}

pub fn python_imported_origin_in(
    context: *const Context,
    span: Span,
    modules: []const []const u8,
) ?[]const u8 {
    assert(span.end() <= context.source.len);
    assert(modules.len > 0);

    var current = span;

    for (0..alias_depth_max) |_| {
        const trimmed = span_trimmed(context.source, current);
        if (trimmed.length == 0) return null;

        const text = context.span_text(trimmed);

        if (std.mem.findScalarLast(u8, text, '.')) |dot| {
            const leaf = scan.trim_ascii(text[dot + 1 ..]);
            if (leaf.len == 0) return null;

            const prefix: Span = .{ .length = @intCast(dot), .offset = trimmed.offset };
            if (python_prefix_is_module(context, prefix, modules)) return leaf;
            return null;
        }

        const bound = python_binding_at(context, trimmed) orelse return null;

        switch (bound.class) {
            .import => return python_import_from_origin(context, bound, modules),
            .constant, .local => {
                const value = python_assigned_value(context, bound) orelse return null;
                const next = value.span();

                if (next.offset == current.offset) {
                    if (next.length == current.length) return null;
                }

                current = next;
            },
            else => return null,
        }
    }

    return null;
}

fn python_prefix_is_module(
    context: *const Context,
    prefix: Span,
    modules: []const []const u8,
) bool {
    assert(prefix.end() <= context.source.len);
    assert(modules.len > 0);

    var current = prefix;

    for (0..alias_depth_max) |_| {
        const trimmed = span_trimmed(context.source, current);
        if (trimmed.length == 0) return false;

        const text = context.span_text(trimmed);

        if (std.mem.findScalar(u8, text, '.')) |dot| {
            if (!scan.word_listed(modules, text)) return false;

            const root: Span = .{ .length = @intCast(dot), .offset = trimmed.offset };
            const root_bound = python_binding_at(context, root) orelse return true;
            if (root_bound.class != .import) return false;

            const root_modules = [_][]const u8{text[0..dot]};

            return python_import_is_module(context, root_bound, &root_modules);
        }

        const bound = python_binding_at(context, trimmed) orelse {
            return scan.word_listed(modules, text);
        };

        switch (bound.class) {
            .import => return python_import_is_module(context, bound, modules),
            .constant, .local => {
                const value = python_assigned_value(context, bound) orelse return false;
                const next = value.span();

                if (next.offset == current.offset) {
                    if (next.length == current.length) return false;
                }

                current = next;
            },
            else => return false,
        }
    }

    return false;
}

fn python_import_is_module(
    context: *const Context,
    bound: Binding,
    modules: []const []const u8,
) bool {
    assert(bound.class == .import);
    assert(modules.len > 0);

    if (bound.node >= context.front.node_count()) return false;

    const view = context.view(bound.node);
    if (view != .python) return false;

    const alias = view.python;
    if (alias.kind() != .alias) return false;

    const parent = alias.parent() orelse return false;

    if (parent.kind() == .import) {
        return python_import_matches(context, alias, modules);
    }

    if (parent.kind() != .import_from) return false;

    const original_position = alias.token_first(.identifier) orelse return false;
    const original = context.front_text(original_position);

    for (modules) |module| {
        const dot = std.mem.findScalarLast(u8, module, '.') orelse continue;
        if (!std.mem.eql(u8, module[dot + 1 ..], original)) continue;

        const packages = [_][]const u8{module[0..dot]};
        if (python_import_from_matches(context, parent, &packages)) return true;
    }

    return false;
}

fn python_import_matches(
    context: *const Context,
    alias: PythonView,
    modules: []const []const u8,
) bool {
    assert(alias.kind() == .alias);
    assert(modules.len > 0);

    var positions = alias.positions();
    var start: ?u32 = null;
    var end: u32 = 0;
    var end_first: u32 = 0;
    var aliased = false;
    var dotted = false;

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;

        switch (alias.token_kind(position)) {
            .as_keyword => {
                aliased = true;

                break;
            },
            .dot => dotted = true,
            .identifier => {
                const token = context.front_token(position);

                if (start == null) {
                    start = token.offset;
                    end_first = token.end();
                }

                end = token.end();
            },
            else => {},
        }
    }

    const head = start orelse return false;
    const stop = if (dotted) (if (aliased) end else end_first) else end;

    assert(head < stop);
    assert(stop <= context.source.len);

    return scan.word_listed(modules, context.source[head..stop]);
}

fn python_import_from_matches(
    context: *const Context,
    import_view: PythonView,
    modules: []const []const u8,
) bool {
    assert(import_view.kind() == .import_from);
    assert(modules.len > 0);

    const import = import_view.as_import() orelse return false;
    if (import.level() > 0) return false;

    const from_position = import_view.token_first(.from_keyword) orelse return false;
    const import_position = import_view.token_first(.import_keyword) orelse return false;
    if (from_position + 1 >= import_position) return false;

    const start = context.front_token(from_position).end();
    const end = context.front_token(import_position).offset;
    if (start >= end) return false;

    const module = scan.trim_ascii(context.source[start..end]);

    return scan.word_listed(modules, module);
}

fn python_import_from_origin(
    context: *const Context,
    bound: Binding,
    modules: []const []const u8,
) ?[]const u8 {
    assert(bound.class == .import);
    assert(modules.len > 0);

    if (bound.node >= context.front.node_count()) return null;

    const view = context.view(bound.node);
    if (view != .python) return null;

    const alias = view.python;
    if (alias.kind() != .alias) return null;

    const parent = alias.parent() orelse return null;
    if (parent.kind() != .import_from) return null;
    if (!python_import_from_matches(context, parent, modules)) return null;

    const original_position = alias.token_first(.identifier) orelse return null;

    return context.front_text(original_position);
}

fn python_imported_target(
    context: *const Context,
    bound: Binding,
    options: *const struct {
        local: []const u8,
        modules: []const []const u8,
        targets: []const []const u8,
    },
) ?[]const u8 {
    assert(bound.class == .import);
    assert(options.local.len > 0);
    assert(options.modules.len > 0);
    assert(options.targets.len > 0);

    if (bound.node >= context.front.node_count()) return null;

    const view = context.view(bound.node);
    if (view != .python) return null;

    const alias = view.python;
    if (alias.kind() != .alias) return null;

    const parent = alias.parent() orelse return null;
    if (parent.kind() != .import_from) return null;

    const original_position = alias.token_first(.identifier) orelse return null;
    const original = context.front_text(original_position);
    if (!scan.word_listed(options.targets, original)) return null;
    if (python_import_from_matches(context, parent, options.modules)) return original;
    if (std.mem.eql(u8, options.local, original)) return original;
    return null;
}

fn python_import_original(context: *const Context, bound: Binding) ?[]const u8 {
    assert(bound.class == .import);
    assert(context.front.language == .python);

    if (bound.node >= context.front.node_count()) return null;

    const view = context.view(bound.node);
    if (view != .python) return null;

    const alias = view.python;
    if (alias.kind() != .alias) return null;

    const parent = alias.parent() orelse return null;
    if (parent.kind() != .import_from) return null;

    const original_position = alias.token_first(.identifier) orelse return null;

    return context.front_text(original_position);
}

pub fn python_binding_at(context: *const Context, span: Span) ?Binding {
    assert(span.end() <= context.source.len);
    assert(span.length > 0);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(span) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| if (index < bindings.count()) bindings.at(index) else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn python_assigned_value(context: *const Context, bound: Binding) ?View {
    assert(bound.name.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (bound.node >= context.front.node_count()) return null;

    const declaration = context.view(bound.node).declaring_of().as_declaration() orelse {
        return null;
    };

    return declaration.value();
}

pub fn python_trailing_name(context: *const Context, node: PythonView) ?[]const u8 {
    assert(node.span().end() <= context.source.len);
    assert(node.index() < context.front.node_count());

    return switch (node.kind()) {
        .name_node => node.text(context.source),
        .attribute => attr: {
            const named = node.token_first(.identifier) orelse break :attr null;
            break :attr context.front_text(named);
        },
        else => null,
    };
}

fn python_binding_has_type_annotation(context: *const Context, bound: Binding) bool {
    assert(bound.name.end() <= context.source.len);
    assert(context.front.language == .python);

    if (bound.node >= context.front.node_count()) return false;

    const declaration = context.view(bound.node).declaring_of().as_declaration() orelse {
        return false;
    };

    const annotation = declaration.type_of() orelse return false;

    if (python_resolve_symbol(context, annotation.span(), &.{
        .modules = &python_typing_modules,
        .targets = &python_type_alias_names,
    }) != null) return true;

    return python_annotation_is_metatype(context, annotation.span());
}

pub fn python_binding_holds_a_type(context: *const Context, bound: Binding) bool {
    assert(bound.name.end() <= context.source.len);
    assert(context.front.language == .python);

    if (python_binding_has_type_annotation(context, bound)) return true;

    const value = python_assigned_value(context, bound) orelse return false;
    if (value != .python) return false;
    return python_calls_type_constructor(context, value.python.unwrap_parenthesized());
}

pub fn python_names_a_module_class(context: *const Context, span: Span) bool {
    assert(span.end() <= context.source.len);
    assert(context.front.language == .python);

    for (&python_module_classes) |*held| {
        const origin = python_imported_origin_in(context, span, held.modules) orelse continue;
        if (scan.word_listed(held.names, origin)) return true;
    }

    return false;
}

fn python_value_is_type_expression(context: *const Context, initial: PythonView) bool {
    assert(initial.span().end() <= context.source.len);
    assert(initial.index() < context.front.node_count());

    var current = initial;

    for (0..alias_depth_max) |_| {
        current = current.unwrap_parenthesized();

        switch (current.kind()) {
            .bin_op => return naming_python.union_is_type(context, current),
            .subscript => return naming_python.subscript_is_type(context, current),
            .name_node => {
                const text = current.text(context.source);
                if (text.len == 0) return false;
                if (support.is_literal_constant(text)) return false;
                if (support.is_primitive_type(context, text)) return true;

                const bound = python_binding_at(context, current.span()) orelse return false;

                switch (bound.class) {
                    .type => {
                        if (bound.node >= context.front.node_count()) return false;
                        return context.view(bound.node).declaring_of().python.kind() == .type_alias;
                    },
                    .constant, .local => {
                        if (python_binding_has_type_annotation(context, bound)) return true;

                        const value = python_assigned_value(context, bound) orelse return false;
                        if (value != .python) return false;
                        if (value.python.index() == current.index()) return false;

                        current = value.python;
                    },
                    else => return false,
                }
            },
            else => return false,
        }
    }

    return false;
}

fn python_value_is_class_binding(context: *const Context, initial: PythonView) bool {
    assert(initial.span().end() <= context.source.len);
    assert(initial.index() < context.front.node_count());

    var current = initial;

    for (0..alias_depth_max) |_| {
        current = current.unwrap_parenthesized();

        switch (current.kind()) {
            .attribute => return python_attribute_is_type(context, current),
            .bin_op => return naming_python.union_is_type(context, current),
            .call => return python_call_returns_type(context, current),
            .name_node => {
                const text = current.text(context.source);
                if (text.len == 0) return false;
                if (support.is_literal_constant(text)) return false;
                if (support.is_primitive_type(context, text)) return true;
                if (scan.word_in(&python_builtin_class_names, text)) return true;
                if (class_named(context, text) != null) return true;

                const bound = python_binding_at(context, current.span()) orelse return false;

                switch (bound.class) {
                    .type => return true,
                    .import => return python_imported_is_class(context, bound, current.span()),
                    .constant, .local => {
                        if (python_binding_has_type_annotation(context, bound)) return true;

                        const value = python_assigned_value(context, bound) orelse return false;
                        if (value != .python) return false;
                        if (value.python.index() == current.index()) return false;

                        current = value.python;
                    },
                    else => return false,
                }
            },
            .subscript => return naming_python.subscript_is_type(context, current),
            else => return false,
        }
    }

    return false;
}

pub fn python_imported_is_class(context: *const Context, bound: Binding, span: Span) bool {
    assert(bound.class == .import);
    assert(span.end() <= context.source.len);

    if (python_names_a_module_class(context, span)) return true;

    const original = python_import_original(context, bound) orelse return false;
    const bare = trimmed_underscores(original);
    if (bare.len == 0) return false;
    return naming_python.type_identifier(bare);
}

fn python_attribute_is_type(context: *const Context, node: PythonView) bool {
    assert(node.kind() == .attribute);
    assert(node.span().end() <= context.source.len);

    if (python_names_a_module_class(context, node.span())) return true;

    const tail = python_trailing_name(context, node) orelse return false;
    const bare = trimmed_underscores(tail);
    if (bare.len == 0) return false;
    if (!naming_python.type_identifier(bare)) return false;

    return python_attribute_root_is_import_or_type(context, node);
}

pub fn python_attribute_root_is_import_or_type(context: *const Context, node: PythonView) bool {
    assert(node.kind() == .attribute);
    assert(node.span().end() <= context.source.len);

    var root = node;

    for (0..target_depth_max) |_| {
        root = root.unwrap_parenthesized();

        if (root.kind() != .attribute) break;

        root = root.child_first() orelse return false;
    }

    if (root.kind() != .name_node) return false;

    const bound = python_binding_at(context, root.span()) orelse return false;

    return switch (bound.class) {
        .import, .type => true,
        else => false,
    };
}

fn python_call_returns_type(context: *const Context, value: PythonView) bool {
    assert(value.kind() == .call);
    assert(context.front.language == .python);

    if (python_calls_type_constructor(context, value)) return true;

    const call = value.as_call() orelse return false;
    if (python_calls_builtin_type(context, call)) return true;
    return python_calls_class_factory(context, call);
}

fn python_calls_builtin_type(context: *const Context, call: PythonCall) bool {
    assert(call.view.kind() == .call);
    assert(context.front.language == .python);

    const callee = call.callee() orelse return false;

    switch (callee.kind()) {
        .attribute, .name_node => {},
        else => return false,
    }

    const resolved = python_resolve_symbol(context, callee.span(), &.{
        .modules = &python_builtins_modules,
        .targets = &python_builtin_type_names,
    }) orelse return false;

    assert(resolved.len > 0);

    var arguments = call.arguments();
    var count: u32 = 0;

    for (0..builtin_type_arguments_max) |_| {
        _ = arguments.next() orelse break;
        count += 1;
    }

    return count == 1 or count == 3;
}

fn python_calls_class_factory(context: *const Context, call: PythonCall) bool {
    assert(call.view.kind() == .call);
    assert(context.front.language == .python);

    const callee = call.callee() orelse return false;

    return switch (callee.kind()) {
        .attribute => attr: {
            const name = python_trailing_name(context, callee) orelse break :attr false;
            if (scan.word_in(&python_class_factory_names, name)) break :attr true;
            if (scan.word_in(&python_class_factory_methods, name)) break :attr true;
            break :attr python_calls_admin_form(context, call, name);
        },
        .name_node => named: {
            const text = callee.text(context.source);
            if (scan.word_in(&python_class_factory_names, text)) break :named true;

            const bound = python_binding_at(context, callee.span()) orelse break :named false;
            if (bound.class != .import) break :named false;

            const original = python_import_original(context, bound) orelse break :named false;
            break :named scan.word_in(&python_class_factory_names, original);
        },
        else => false,
    };
}

fn python_calls_admin_form(context: *const Context, call: PythonCall, name: []const u8) bool {
    assert(call.view.kind() == .call);
    assert(name.len > 0);

    if (!std.mem.eql(u8, name, "get_form")) return false;

    var arguments = call.arguments();
    const first = arguments.next() orelse return false;
    if (arguments.next() != null) return true;

    const passed = python_trailing_name(context, first.unwrap_parenthesized()) orelse
        return false;

    return std.mem.endsWith(u8, passed, "request");
}

pub fn acronym_length(word: []const u8) ?u32 {
    assert(word.len <= std.math.maxInt(u32));

    const lowered: Lowered = .of(word);
    const whole = digits_through(lowered.text());

    assert(whole.len <= word_bytes_max);

    if (scan.word_in(&acronyms, whole)) {
        assert(whole.len > 0);
        assert(whole.len <= word.len);

        return @intCast(whole.len);
    }

    if (whole.len > 2) {
        if (whole[whole.len - 1] == 's') {
            const singular: u32 = @intCast(whole.len - 1);

            if (scan.word_in(&acronyms, whole[0..singular])) {
                assert(singular > 1);
                assert(singular < word.len);

                return singular;
            }
        }
    }

    const last = std.mem.findLastNone(u8, whole, digits) orelse return null;
    const end: u32 = @intCast(last + 1);
    if (end == whole.len) return null;

    assert(end < whole.len);

    if (end > 1) {
        const stem = end - 1;

        assert(stem < whole.len);

        if (whole[stem] == version_mark) {
            if (scan.word_in(&acronyms, whole[0..stem])) return stem;
        }
    }

    if (!scan.word_in(&acronyms, whole[0..end])) return null;
    return end;
}

pub fn aliases_a_foreign_name(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(name.len > 0);

    if (naming_javascript.is_script(context)) {
        return naming_javascript.aliases_a_foreign_name(context, declaration, name);
    }

    if (declaration.parameter) return false;

    if (declaration.field) {
        if (!python_single_attribute_target(context, declaration)) return false;
    }

    switch (declaration.node.category()) {
        .branch, .except, .loop => return false,
        else => {},
    }

    const spelled_range = declared_value_range(context, declaration) orelse return false;
    const range = range_within_parens(context, spelled_range);
    const bare = trimmed_underscores(name);
    if (bare.len == 0) return false;

    const tokens = context.tokens;

    if (import_prefix_of(context, range)) |imported| {
        const next = stream.significant_next(
            tokens,
            .{ .from = imported.after, .until = range.end },
        ) orelse {
            const stem = imported_stem(imported.literal) orelse return false;
            return names_either(&.{ .bare = bare, .name = name, .spelled = stem });
        };

        const spelled = dotted_member_tail(context, .{ .end = range.end, .start = next }) orelse {
            return false;
        };

        return names_either(&.{ .bare = bare, .name = name, .spelled = spelled });
    }

    const after_first = stream.significant_next(
        tokens,
        .{ .from = range.start + 1, .until = range.end },
    ) orelse return false;

    if (!starts_a_member_chain(context, tokens[range.start])) return false;

    const tail_range: Context.TokenRange = .{ .end = range.end, .start = after_first };
    const spelled = dotted_member_tail(context, tail_range) orelse return false;

    return names_either(&.{ .bare = bare, .name = name, .spelled = spelled });
}

fn range_within_parens(context: *const Context, initial: Context.TokenRange) Context.TokenRange {
    assert(initial.start < initial.end);
    assert(initial.end <= context.tokens.len);

    var range = initial;

    for (0..initial.end - initial.start) |_| {
        if (!context.tokens[range.start].is_punctuation(.paren_open)) return range;

        const close = context.pairs.partner_of(range.start) orelse return range;
        if (close >= range.end) return range;

        const after = stream.significant_next(
            context.tokens,
            .{ .from = close + 1, .until = range.end },
        );

        if (after != null) return range;

        const start = stream.significant_next(
            context.tokens,
            .{ .from = range.start + 1, .until = close },
        ) orelse return range;

        range = .{ .end = close, .start = start };
    }

    return range;
}

fn import_prefix_of(context: *const Context, range: Context.TokenRange) ?ImportedPrefix {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    const opener = tokens[range.start];

    if (!opener.is_keyword(.import)) {
        if (opener.kind != .identifier) return null;
    }

    if (!std.mem.eql(u8, context.text(opener), import_builtin)) return null;

    const open = stream.significant_next(
        tokens,
        .{ .from = range.start + 1, .until = range.end },
    ) orelse return null;

    if (!tokens[open].is_punctuation(.paren_open)) return null;

    const path = stream.significant_next(
        tokens,
        .{ .from = open + 1, .until = range.end },
    ) orelse return null;

    if (tokens[path].kind != .string) return null;

    const close = stream.significant_next(
        tokens,
        .{ .from = path + 1, .until = range.end },
    ) orelse return null;

    if (!tokens[close].is_punctuation(.paren_close)) return null;

    return .{ .after = close + 1, .literal = context.text(tokens[path]) };
}

fn starts_a_member_chain(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(Token.is_significant(token.kind));

    if (token.kind == .identifier) return true;
    if (token.kind != .keyword) return false;
    return scan.word_in(&receiver_keywords, context.text(token));
}

fn dotted_member_tail(context: *const Context, range: Context.TokenRange) ?[]const u8 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    var cursor = range.start;
    var last: ?[]const u8 = null;

    for (0..range.end - range.start) |_| {
        const text = context.text(tokens[cursor]);

        if (std.mem.eql(u8, text, ".*")) {
            last = null;

            cursor = stream.significant_next(
                tokens,
                .{ .from = cursor + 1, .until = range.end },
            ) orelse break;

            continue;
        }

        if (!std.mem.eql(u8, text, ".")) return null;

        const member = stream.significant_next(
            tokens,
            .{ .from = cursor + 1, .until = range.end },
        ) orelse return null;

        if (std.mem.eql(u8, context.text(tokens[member]), "?")) {
            last = null;
        } else if (tokens[member].kind == .identifier) {
            last = name_of(context, tokens[member]);
        } else {
            return null;
        }

        cursor = stream.significant_next(
            tokens,
            .{ .from = member + 1, .until = range.end },
        ) orelse break;
    }

    return last;
}

fn names_either(
    options: *const struct { bare: []const u8, name: []const u8, spelled: []const u8 },
) bool {
    assert(options.bare.len <= options.name.len);

    if (std.mem.eql(u8, options.spelled, options.name)) return true;
    return std.mem.eql(u8, options.spelled, options.bare);
}

pub fn stub_dictates(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);

    if (context.front.language == .typescript) {
        return naming_javascript.stub_dictates(context, declaration);
    }

    if (context.front.flavor != .stub) return false;
    if (declaration.parameter) return !positional_only(context, declaration.token);
    return !checked_only(context, declaration.token);
}

fn positional_only(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);

    const tokens = context.tokens;
    const enclosing = context.pairs.enclosing_at(tokens[token].offset) orelse return false;
    const close = context.pairs.partner_of(enclosing.open) orelse return false;
    const depth = context.pairs.depth_of(enclosing.open) + 1;

    assert(close > token);

    for (tokens[token + 1 .. close], token + 1..) |held, index| {
        if (!held.is_punctuation(.slash)) continue;
        if (context.pairs.depth_of(@intCast(index)) != depth) continue;
        if (!tokens[index - 1].is_punctuation(.comma)) continue;
        if (tokens[index + 1].is_punctuation(.comma)) return true;
        if (tokens[index + 1].is_punctuation(.paren_close)) return true;
    }

    return false;
}

fn checked_only(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);

    var line = context.line_of(context.tokens[token].offset);

    for (0..decorator_count_max) |_| {
        if (line == 0) return false;

        line -= 1;

        const text = scan.trim_ascii(context.line_text(line));
        if (!std.mem.startsWith(u8, text, decorator_mark)) return false;
        if (std.mem.endsWith(u8, text, stub_only_decorator)) return true;
    }

    return false;
}

pub fn framework_dictates(context: *const Context, declaration: *const Declaration) bool {
    assert(declaration.token < context.tokens.len);

    const conventions = context.conventions;
    const name = name_of(context, context.tokens[declaration.token]);
    if (name.len == 0) return false;

    if (setting_dictated(context, name)) {
        if (class_of(declaration) != null) return false;
        return declaration.node.ancestor_of(.function) == null;
    }

    if (member_dictated(context, name)) {
        if (member_class_of(declaration) == null) return false;
        return imports_a_module(context, conventions.dictated_member_modules);
    }

    if (context.front.language == .python) {
        if (pytest_fixture_dictated(context, declaration, name)) return true;
    }

    if (context.front.language == .go) {
        if (naming_support.go_dictated(context, declaration, name)) return true;
    }

    if (context.front.language == .zig) {
        if (zig_dictated(context, declaration, name)) return true;
    }

    if (naming_javascript.is_script(context)) {
        if (naming_javascript.framework_dictates(context, declaration, name)) return true;
    }

    if (scan.word_listed(conventions.dictated_module_names, name)) {
        if (class_of(declaration) != null) return false;
        if (declaration.node.ancestor_of(.function) != null) return false;
        return file_derives_from(context, conventions.dictated_module_bases);
    }

    return hook_dictated(context, declaration, name);
}

fn setting_dictated(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);
    assert(context.path.len <= std.math.maxInt(u32));

    if (scan.word_listed(context.conventions.dictated_setting_names, name)) return true;
    if (context.front.language != .python) return false;
    if (scan.word_in(&extra_python_dictated_setting_names, name)) return true;

    const file = scylla.path.file_name(context.path);

    if (std.mem.eql(u8, file, "gunicorn.conf.py")) {
        return scan.word_in(&gunicorn_setting_names, name);
    }

    if (std.mem.eql(u8, file, "conf.py")) return scan.word_in(&sphinx_setting_names, name);
    return false;
}

fn member_dictated(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);
    assert(context.source.len <= std.math.maxInt(u32));

    if (scan.word_listed(context.conventions.dictated_member_names, name)) return true;
    if (context.front.language != .python) return false;
    return scan.word_in(&extra_django_member_names, name);
}

fn pytest_fixture_dictated(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(name.len > 0);

    if (!scan.word_in(&pytest_fixture_names, name)) return false;

    if (declaration.parameter) {
        const function = if (declaration.node.category() == .function)
            declaration.node
        else
            declaration.node.ancestor_of(.function) orelse return false;

        if (python_function_starts_with(context, function, "test_")) return true;
        return has_fixture_decorator(context, function);
    }

    if (declaration.kind == .function) return has_fixture_decorator(context, declaration.node);
    return false;
}

fn python_function_starts_with(
    context: *const Context,
    node: View,
    prefix: []const u8,
) bool {
    assert(node.category() == .function);
    assert(prefix.len > 0);

    const function = node.as_function() orelse return false;
    const named = function.name_token() orelse return false;

    return std.mem.startsWith(u8, context.front_text(named), prefix);
}

fn has_fixture_decorator(context: *const Context, node: View) bool {
    assert(node == .python);
    assert(node.index() < context.front.node_count());

    const function = node.python.as_function() orelse return false;
    var decorators = function.decorators();

    for (0..decorator_count_max) |_| {
        const decorator = decorators.next() orelse return false;
        const text = decorator.text(context.source);
        const body = std.mem.trimStart(u8, text, "@");
        const segment = segment_last(body);
        if (std.mem.endsWith(u8, segment, "fixture")) return true;
    }

    return false;
}

fn zig_dictated(context: *const Context, declaration: *const Declaration, name: []const u8) bool {
    assert(name.len > 0);
    assert(context.front.language == .zig);

    if (declaration.parameter) return false;
    if (declaration.field) return false;

    const holder = zig_holder_of(declaration.node.zig) orelse return false;
    if (scan.word_in(&zig_method_hooks, name)) return true;
    if (holder.kind() == .root) return scan.word_in(&zig_root_hooks, name);
    if (!scan.word_in(&zig_debug_hooks, name)) return false;

    const owner = holder.parent() orelse return false;
    if (owner.kind() != .var_decl) return false;

    const held = owner.as_declaration() orelse return false;
    const named = held.name_token() orelse return false;
    if (!std.mem.eql(u8, context.front_text(named), "debug")) return false;

    const above = zig_holder_of(owner) orelse return false;

    return above.kind() == .root;
}

fn zig_holder_of(node: ZigView) ?ZigView {
    assert(node.token_start() < node.token_end());

    var parent = node.parent() orelse return null;

    if (node.kind() == .fn_proto) {
        if (parent.kind() == .fn_decl) parent = parent.parent() orelse return null;
    }

    return switch (parent.kind()) {
        .container_decl, .root, .tagged_union => parent,
        else => null,
    };
}

fn hook_dictated(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(name.len > 0);

    if (names_a_hook(context, name)) {
        if (context.conventions.dictated_name_bases.len == 0) return true;

        const class = class_of(declaration) orelse return false;

        return class_serves_framework(
            context,
            class,
            declaration,
            &.{ .bases = context.conventions.dictated_name_bases, .name = name },
        );
    }

    if (context.front.language != .python) return false;

    const class = class_of(declaration) orelse return false;

    return python_framework_hook_dictated(context, class, declaration, name);
}

fn python_framework_hook_dictated(
    context: *const Context,
    class: View,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(class.category() == .@"struct");
    assert(name.len > 0);

    if (starts_with_upper_after(&.{ .name = name, .prefix = http_handler_prefix })) {
        return class_serves_framework(
            context,
            class,
            declaration,
            &.{ .bases = &http_handler_bases, .name = name },
        );
    }

    if (scan.word_in(&formatter_names, name)) {
        return class_serves_framework(
            context,
            class,
            declaration,
            &.{ .bases = &formatter_bases, .name = name },
        );
    }

    if (scan.word_in(&sax_names, name)) {
        return class_serves_framework(
            context,
            class,
            declaration,
            &.{ .bases = &sax_bases, .name = name },
        );
    }

    if (names_a_qt_hook(name)) return class_serves_qt(context, class, declaration, name);
    return false;
}

fn starts_with_upper_after(options: *const struct { name: []const u8, prefix: []const u8 }) bool {
    assert(options.prefix.len > 0);
    assert(options.name.len <= std.math.maxInt(u32));

    if (options.name.len <= options.prefix.len) return false;
    if (!std.mem.startsWith(u8, options.name, options.prefix)) return false;
    return std.ascii.isUpper(options.name[options.prefix.len]);
}

fn names_a_qt_hook(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (scan.word_in(&qt_override_names, name)) return true;
    if (name.len <= qt_event_suffix.len) return false;
    if (!std.ascii.isLower(name[0])) return false;
    return std.mem.endsWith(u8, name, qt_event_suffix);
}

fn class_serves_framework(
    context: *const Context,
    class: View,
    declaration: *const Declaration,
    options: *const struct { bases: []const []const u8, name: []const u8 },
) bool {
    assert(class.category() == .@"struct");
    assert(options.bases.len > 0);

    if (derives_from(context, class, options.bases)) return true;
    if (mixed_into(context, class, options.bases)) return true;

    if (declaration.kind == .function) {
        if (calls_super_method(context, declaration.node, options.name)) return true;
    }

    return false;
}

fn class_serves_qt(
    context: *const Context,
    class: View,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(class.category() == .@"struct");
    assert(name.len > 0);

    if (derives_from_qt(context, class)) return true;
    if (mixed_into_qt(context, class)) return true;

    if (declaration.kind == .function) {
        if (calls_super_method(context, declaration.node, name)) return true;
    }

    return false;
}

fn derives_from_qt(context: *const Context, class: View) bool {
    assert(class.category() == .@"struct");
    assert(class.index() < context.front.node_count());

    if (derives_from(context, class, &qt_base_names)) return true;
    if (!imports_a_module(context, &qt_modules)) return false;

    var pending: [class_chain_count_max]View = undefined;
    var count: u32 = 1;

    pending[0] = class;

    for (0..class_chain_count_max) |step| {
        if (step == count) return false;

        const held = pending[step].as_container() orelse continue;
        var named = held.bases();

        for (0..named.count()) |_| {
            const base = named.next() orelse break;
            const segment = segment_last(base.text(context.source));
            if (segment.len == 0) continue;

            if (is_qt_class_name(segment)) return true;

            if (count == class_chain_count_max) continue;

            const declared = class_named(context, segment) orelse continue;

            pending[count] = declared;
            count += 1;
        }
    }

    return false;
}

fn is_qt_class_name(segment: []const u8) bool {
    assert(segment.len > 0);
    assert(segment.len <= std.math.maxInt(u32));

    if (segment.len < 2) return false;
    if (segment[0] != 'Q') return false;
    return std.ascii.isUpper(segment[1]);
}

fn mixed_into(context: *const Context, class: View, bases: []const []const u8) bool {
    assert(class.category() == .@"struct");
    assert(bases.len > 0);

    const name = container_name_of(context, class) orelse return false;

    for (context.front.nodes_of(.@"struct")) |position| {
        const candidate = context.view(position);
        if (candidate.index() == class.index()) continue;
        if (!inherits_class(context, candidate, name)) continue;
        if (derives_from(context, candidate, bases)) return true;
    }

    return false;
}

fn mixed_into_qt(context: *const Context, class: View) bool {
    assert(class.category() == .@"struct");
    assert(class.index() < context.front.node_count());

    const name = container_name_of(context, class) orelse return false;

    for (context.front.nodes_of(.@"struct")) |position| {
        const candidate = context.view(position);
        if (candidate.index() == class.index()) continue;
        if (!inherits_class(context, candidate, name)) continue;
        if (derives_from_qt(context, candidate)) return true;
    }

    return false;
}

fn inherits_class(context: *const Context, class: View, wanted: []const u8) bool {
    assert(class.category() == .@"struct");
    assert(wanted.len > 0);

    var pending: [class_chain_count_max]View = undefined;
    var count: u32 = 1;

    pending[0] = class;

    for (0..class_chain_count_max) |step| {
        if (step == count) return false;

        const held = pending[step].as_container() orelse continue;
        var named = held.bases();

        for (0..named.count()) |_| {
            const base = named.next() orelse break;
            const segment = segment_last(base.text(context.source));
            if (segment.len == 0) continue;
            if (std.mem.eql(u8, segment, wanted)) return true;
            if (count == class_chain_count_max) continue;

            const declared = class_named(context, segment) orelse continue;

            pending[count] = declared;
            count += 1;
        }
    }

    return false;
}

fn calls_super_method(context: *const Context, function: View, name: []const u8) bool {
    assert(function.span().end() <= context.source.len);
    assert(name.len > 0);

    if (function != .python) return false;

    var calls = support.calls_within(context, function.span());

    for (0..context.front.node_count()) |_| {
        const call = calls.next() orelse return false;
        const owner = enclosing_body(call) orelse continue;
        if (owner.index() != function.index()) continue;

        const held = call.python.as_call() orelse continue;
        const callee = held.callee() orelse continue;
        if (callee.kind() != .attribute) continue;

        const method = callee.token_first(.identifier) orelse continue;
        if (!std.mem.eql(u8, context.front_text(method), name)) continue;

        const receiver = callee.child_first() orelse continue;
        if (receiver.kind() != .call) continue;

        const super_call = receiver.as_call() orelse continue;
        const super_callee = super_call.callee() orelse continue;
        if (super_callee.kind() != .name_node) continue;
        if (std.mem.eql(u8, super_callee.text(context.source), "super")) return true;
    }

    return false;
}

fn names_a_hook(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    if (scan.word_listed(context.conventions.dictated_names, name)) return true;

    if (context.front.language == .python) {
        if (scan.word_in(&extra_unittest_names, name)) return true;
    }

    for (context.conventions.dictated_name_prefixes) |prefix| {
        assert(prefix.len > 0);

        if (starts_with_upper_after(&.{ .name = name, .prefix = prefix })) return true;
    }

    return false;
}

fn class_of(declaration: *const Declaration) ?View {
    var ancestors = declaration.node.ancestors();
    var crossed = false;

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return null;

        assert(parent.index() < declaration.node.index());

        switch (parent.category()) {
            .@"struct" => return parent,
            .function, .lambda => {
                if (crossed) return null;
                if (!declaration.field) return null;

                crossed = true;
            },
            else => {},
        }
    }

    return null;
}

fn member_class_of(declaration: *const Declaration) ?View {
    if (declaration.field) return class_of(declaration);

    var node = declaration.node;

    if (declaration.parameter) {
        if (node.category() != .function) node = node.ancestor_of(.function) orelse return null;
    }

    assert(node.index() < node.node_count());

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return null;

        assert(parent.index() < node.index());

        switch (parent.category()) {
            .@"struct" => return parent,
            .function, .lambda => return null,
            else => {},
        }
    }

    return null;
}

fn imports_a_module(context: *const Context, modules: []const []const u8) bool {
    assert(context.source.len <= std.math.maxInt(u32));

    if (modules.len == 0) return false;

    for (context.front.nodes_of(.import)) |position| {
        const text = context.span_text(context.view(position).span());
        const path = imported_path(text) orelse continue;

        for (modules) |module| {
            assert(module.len > 0);

            if (!std.mem.startsWith(u8, path, module)) continue;
            if (path.len == module.len) return true;
            if (!scan.is_identifier_part(path[module.len])) return true;
        }
    }

    return false;
}

fn imported_path(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    for (import_statement_openers) |opener| {
        if (!std.mem.startsWith(u8, text, opener)) continue;

        const path = scan.trim_ascii(text[opener.len..]);

        assert(path.len < text.len);

        return path;
    }

    return null;
}

fn file_derives_from(context: *const Context, bases: []const []const u8) bool {
    assert(context.source.len <= std.math.maxInt(u32));

    if (bases.len == 0) return false;

    for (context.front.nodes_of(.@"struct")) |position| {
        if (derives_from(context, context.view(position), bases)) return true;
    }

    return false;
}

pub fn derives_from(context: *const Context, class: View, bases: []const []const u8) bool {
    assert(class.category() == .@"struct");
    assert(bases.len > 0);

    var pending: [class_chain_count_max]View = undefined;
    var count: u32 = 1;

    pending[0] = class;

    for (0..class_chain_count_max) |step| {
        if (step == count) return false;

        const held = pending[step].as_container() orelse continue;
        if (named_by_a_base(context, held, bases)) return true;

        var named = held.bases();

        for (0..named.count()) |_| {
            const base = python_alias_followed(context, named.next() orelse break);
            const segment = base_segment_of(context, base);
            if (segment.len == 0) continue;

            for (bases) |suffix| {
                if (std.mem.endsWith(u8, segment, suffix)) return true;
            }

            if (count == class_chain_count_max) continue;

            if (class_named(context, segment)) |declared| {
                pending[count] = declared;
                count += 1;
            } else if (context.front.language == .python) {
                if (python_imported_base_derives_from(context, base, bases)) return true;
            } else {}
        }
    }

    return false;
}

fn python_alias_followed(context: *const Context, base: View) View {
    assert(base.span().end() <= context.source.len);
    assert(base.index() < context.front.node_count());

    if (base != .python) return base;

    var current = base;

    for (0..alias_depth_max) |_| {
        const held = current.python.unwrap_parenthesized();
        if (held.kind() != .name_node) return context.view(held.index());

        const bound = python_binding_at(context, held.span()) orelse return current;

        switch (bound.class) {
            .constant, .local => {},
            else => return current,
        }

        const value = python_assigned_value(context, bound) orelse return current;

        switch (value.python.unwrap_parenthesized().kind()) {
            .attribute, .name_node, .subscript => {},
            else => return current,
        }

        if (value.index() == current.index()) return current;

        current = value;
    }

    return current;
}

fn python_imported_base_derives_from(
    context: *const Context,
    base: View,
    bases: []const []const u8,
) bool {
    assert(context.front.language == .python);
    assert(base.span().end() <= context.source.len);
    assert(bases.len > 0);

    const imports = context.imports orelse return false;
    const start_file = python_context_file_path(context, imports) orelse return false;
    const raw = base.text(context.source);
    const end = std.mem.findAny(u8, raw, "[(") orelse raw.len;
    const split = split_qualified_name(raw[0..end]);
    if (split.symbol.len == 0) return false;

    var queue: [file_visit_max]ImportPending = undefined;
    var head: u32 = 0;
    var tail: u32 = 0;

    if (python_enqueue_source_import(
        context.source,
        &.{
            .bases = bases,
            .depth = 0,
            .file = &start_file,
            .qualifier = split.qualifier,
            .symbol = split.symbol,
        },
        &queue,
        &tail,
    )) return true;

    var visited: [file_visit_max]u64 = undefined;
    var visited_count: u32 = 0;

    for (0..file_visit_max) |_| {
        if (head == tail) return false;

        const item = queue[head];

        head += 1;

        if (python_visit_import_item(imports, &item, bases, &visited, &queue, .{
            .tail = &tail,
            .visited_count = &visited_count,
        })) return true;
    }

    return false;
}

fn python_visit_import_item(
    imports: *Imports,
    item: *const ImportPending,
    bases: []const []const u8,
    visited: *[file_visit_max]u64,
    queue: *[file_visit_max]ImportPending,
    options: struct { tail: *u32, visited_count: *u32 },
) bool {
    assert(bases.len > 0);
    assert(options.visited_count.* <= file_visit_max);

    var path_buffer: [import_path_bytes_max]u8 = undefined;
    const resolved = python_modules.file_consulted(
        imports,
        &.{
            .from_file = item.from_file.slice(),
            .level = item.target.level,
            .module = item.target.module.slice(),
        },
        &path_buffer,
    ) orelse return false;

    const resolved_path = ImportPathText.from(resolved) orelse return false;
    const symbol = item.target.symbol.slice();
    const key = python_visit_hash(&.{ .path = resolved_path.slice(), .symbol = symbol });
    if (python_hash_seen(visited[0..options.visited_count.*], key)) return false;

    if (options.visited_count.* < file_visit_max) {
        visited[options.visited_count.*] = key;
        options.visited_count.* += 1;
    }

    const body = python_read_file(imports, resolved_path.slice()) orelse return false;

    return python_file_class_derives_from(
        body,
        &.{
            .bases = bases,
            .depth = item.depth,
            .file_path = &resolved_path,
            .symbol = symbol,
        },
        queue,
        options.tail,
    );
}

fn python_file_class_derives_from(
    source: []const u8,
    options: *const PythonBaseStep,
    queue: *[file_visit_max]ImportPending,
    tail: *u32,
) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(options.symbol.len > 0);
    assert(options.bases.len > 0);

    var local_pending: [class_base_count_max]ImportNameText = undefined;
    var local_head: u32 = 0;
    var local_tail: u32 = 1;

    local_pending[0] = ImportNameText.from(options.symbol) orelse return false;

    for (0..class_base_count_max) |_| {
        if (local_head == local_tail) return false;

        const current = local_pending[local_head];

        local_head += 1;

        var found: BaseNameList = .empty;

        scan_python_class_bases(&.{ .source = source, .symbol = current.slice() }, &found);

        if (!found.found) {
            if (options.depth + 1 >= import_hop_max) continue;

            if (python_enqueue_source_import(
                source,
                &.{
                    .bases = options.bases,
                    .depth = options.depth + 1,
                    .file = options.file_path,
                    .qualifier = "",
                    .symbol = current.slice(),
                },
                queue,
                tail,
            )) return true;

            continue;
        }

        if (python_check_found_bases(source, &found, options, &local_pending, queue, .{
            .local_tail = &local_tail,
            .tail = tail,
        })) return true;
    }

    return false;
}

fn python_check_found_bases(
    source: []const u8,
    found: *const BaseNameList,
    options: *const PythonBaseStep,
    local_pending: *[class_base_count_max]ImportNameText,
    queue: *[file_visit_max]ImportPending,
    pair: struct { local_tail: *u32, tail: *u32 },
) bool {
    assert(source.len > 0);
    assert(found.found);
    assert(pair.local_tail.* <= class_base_count_max);

    for (found.items[0..found.count]) |base_text| {
        const split = split_qualified_name(base_text.slice());
        if (split.symbol.len == 0) continue;
        if (name_ends_with_any(split.symbol, options.bases)) return true;

        if (split.qualifier.len == 0) {
            if (python_file_declares_class(&.{ .source = source, .symbol = split.symbol })) {
                if (pair.local_tail.* < class_base_count_max) {
                    local_pending[pair.local_tail.*] = ImportNameText.from(
                        split.symbol,
                    ) orelse continue;

                    pair.local_tail.* += 1;
                }

                continue;
            }
        }

        if (options.depth + 1 >= import_hop_max) continue;

        if (python_enqueue_source_import(
            source,
            &.{
                .bases = options.bases,
                .depth = options.depth + 1,
                .file = options.file_path,
                .qualifier = split.qualifier,
                .symbol = split.symbol,
            },
            queue,
            pair.tail,
        )) return true;
    }

    return false;
}

fn python_file_declares_class(
    options: *const struct { source: []const u8, symbol: []const u8 },
) bool {
    assert(options.symbol.len > 0);
    assert(options.source.len <= std.math.maxInt(u32));

    var probe: BaseNameList = .empty;

    scan_python_class_bases(&.{ .source = options.source, .symbol = options.symbol }, &probe);

    return probe.found;
}

fn python_enqueue_source_import(
    source: []const u8,
    options: *const struct {
        bases: []const []const u8,
        depth: u32,
        file: *const ImportPathText,
        qualifier: []const u8,
        symbol: []const u8,
    },
    queue: *[file_visit_max]ImportPending,
    tail: *u32,
) bool {
    assert(source.len <= std.math.maxInt(u32));
    assert(options.symbol.len > 0);
    assert(tail.* <= file_visit_max);

    var targets: ImportTargetList = .empty;

    collect_python_source_imports(
        &.{ .qualifier = options.qualifier, .source = source, .symbol = options.symbol },
        &targets,
    );

    return enqueue_import_targets(
        &targets,
        &.{ .bases = options.bases, .depth = options.depth, .file = options.file },
        queue,
        tail,
    );
}

fn enqueue_import_targets(
    targets: *const ImportTargetList,
    options: *const struct { bases: []const []const u8, depth: u32, file: *const ImportPathText },
    queue: *[file_visit_max]ImportPending,
    tail: *u32,
) bool {
    assert(targets.count <= import_target_max);
    assert(options.bases.len > 0);
    assert(options.depth < import_hop_max);
    assert(tail.* <= file_visit_max);

    for (targets.items[0..targets.count]) |target| {
        if (name_ends_with_any(target.symbol.slice(), options.bases)) return true;
        if (tail.* == file_visit_max) break;

        queue[tail.*] = .{
            .depth = options.depth,
            .from_file = options.file.*,
            .target = target,
        };

        tail.* += 1;
    }

    return false;
}

fn name_ends_with_any(name: []const u8, suffixes: []const []const u8) bool {
    assert(name.len > 0);
    assert(suffixes.len > 0);

    for (suffixes) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }

    return false;
}

fn split_qualified_name(text: []const u8) struct { qualifier: []const u8, symbol: []const u8 } {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(text);

    if (std.mem.findScalarLast(u8, trimmed, '.')) |dot| {
        return .{
            .qualifier = scan.trim_ascii(trimmed[0..dot]),
            .symbol = scan.trim_ascii(trimmed[dot + 1 ..]),
        };
    }

    return .{ .qualifier = "", .symbol = trimmed };
}

pub fn python_context_file_path(context: *const Context, imports: *Imports) ?ImportPathText {
    assert(context.front.language == .python);
    assert(context.path.len <= std.math.maxInt(u32));

    if (context.path.len == 0) return null;

    scylla.uri.decode(&imports.located, context.path) catch |err| switch (err) {
        error.Overflow => return null,
        error.SchemeNotFile => return ImportPathText.from(context.path),
    };

    if (imports.located.empty()) return null;
    return ImportPathText.from(imports.located.const_slice());
}

pub fn python_read_file(imports: *Imports, path: []const u8) ?[]const u8 {
    assert(path.len > 0);
    assert(imports.source.len > 0);

    imports.parsed.clear();
    imports.source_length = 0;
    imports.consulted = true;

    const body = std.Io.Dir.cwd().readFile(
        imports.io,
        path,
        imports.source,
    ) catch |err| switch (scylla.path.system_error_of(err)) {
        error.AccessDenied,
        error.FileNotFound,
        error.IsDirectory,
        error.NameTooLong,
        error.NotDirectory,
        error.PathNotFound,
        error.PermissionDenied,
        error.SymlinkLoop,
        error.Unexpected,
        => return null,
    };

    if (body.len == imports.source.len) return null;
    return body;
}

fn python_visit_hash(options: *const struct { path: []const u8, symbol: []const u8 }) u64 {
    assert(options.path.len > 0);
    assert(options.symbol.len > 0);

    var hasher = std.hash.Fnv1a_64.init();

    hasher.update(options.path);
    hasher.update(&.{0});
    hasher.update(options.symbol);

    return hasher.final();
}

fn python_hash_seen(visited: []const u64, candidate: u64) bool {
    assert(visited.len <= file_visit_max);

    for (visited) |held| {
        if (held == candidate) return true;
    }

    return false;
}

fn scan_python_class_bases(
    options: *const struct { source: []const u8, symbol: []const u8 },
    out: *BaseNameList,
) void {
    assert(options.source.len <= std.math.maxInt(u32));
    assert(options.symbol.len > 0);
    assert(out.count == 0);

    var offset: usize = 0;

    for (0..options.source.len + 1) |_| {
        if (offset >= options.source.len) return;

        const line_end = std.mem.findScalarPos(
            u8,
            options.source,
            offset,
            '\n',
        ) orelse options.source.len;

        const line_start = offset;
        const trimmed = scan.trim_ascii(options.source[line_start..line_end]);

        offset = if (line_end < options.source.len) line_end + 1 else options.source.len;

        if (!std.mem.startsWith(u8, trimmed, "class ")) {
            const value = python_alias_value(&.{
                .line = trimmed,
                .symbol = options.symbol,
            }) orelse continue;

            out.found = true;
            out.add(value);

            return;
        }

        const after_kw = scan.trim_ascii(trimmed["class ".len..]);
        if (!python_starts_with_word(&.{ .text = after_kw, .word = options.symbol })) continue;

        const rest = scan.trim_ascii(after_kw[options.symbol.len..]);
        if (rest.len == 0) continue;

        switch (rest[0]) {
            '(', ':', '[' => {},
            else => continue,
        }

        out.found = true;

        const class_start = line_start + (@intFromPtr(after_kw.ptr) -
            @intFromPtr(options.source[line_start..].ptr));

        extract_python_class_bases(options.source[class_start + options.symbol.len ..], out);

        return;
    }
}

fn python_alias_value(options: *const struct { line: []const u8, symbol: []const u8 }) ?[]const u8 {
    assert(options.line.len <= std.math.maxInt(u32));
    assert(options.symbol.len > 0);

    if (!python_starts_with_word(&.{ .text = options.line, .word = options.symbol })) return null;

    const rest = scan.trim_ascii(options.line[options.symbol.len..]);
    if (rest.len == 0) return null;

    switch (rest[0]) {
        ':', '=' => {},
        else => return null,
    }

    const equal = std.mem.findScalar(u8, rest, '=') orelse return null;
    const value = strip_python_comments_and_space(rest[equal + 1 ..]);
    if (value.len == 0) return null;
    if (!scan.is_identifier_part(value[0])) return null;
    if (std.ascii.isDigit(value[0])) return null;

    for (value) |byte| {
        if (byte == '.') continue;
        if (!scan.is_identifier_part(byte)) return null;
    }

    if (std.mem.eql(u8, value, options.symbol)) return null;
    return value;
}

fn extract_python_class_bases(tail: []const u8, out: *BaseNameList) void {
    assert(tail.len <= std.math.maxInt(u32));
    assert(out.found);

    var position: usize = 0;
    var bracket_depth: u32 = 0;

    for (0..tail.len) |_| {
        if (position >= tail.len) return;

        switch (tail[position]) {
            '[' => bracket_depth += 1,
            ']' => bracket_depth -|= 1,
            '(' => {
                if (bracket_depth == 0) {
                    position += 1;

                    break;
                }
            },
            ':' => if (bracket_depth == 0) return,
            else => {},
        }

        position += 1;
    }

    var depth: u32 = 1;
    var item_start = position;
    var in_comment = false;

    for (position..tail.len) |index| {
        const byte = tail[index];

        if (in_comment) {
            if (byte == '\n') in_comment = false;

            continue;
        }

        if (byte == '#') {
            in_comment = true;

            continue;
        }

        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                depth -= 1;

                if (depth == 0) {
                    add_python_base_item(tail[item_start..index], out);

                    return;
                }
            },
            ',' => if (depth == 1) {
                add_python_base_item(tail[item_start..index], out);
                item_start = index + 1;
            },
            else => {},
        }
    }
}

fn add_python_base_item(raw: []const u8, out: *BaseNameList) void {
    assert(raw.len <= std.math.maxInt(u32));
    assert(out.found);
    assert(out.count <= class_base_count_max);

    const cleaned = strip_python_comments_and_space(raw);
    if (cleaned.len == 0) return;
    if (std.mem.findScalar(u8, cleaned, '=') != null) return;

    const end = std.mem.findAny(u8, cleaned, "[(") orelse cleaned.len;
    const head = scan.trim_ascii(cleaned[0..end]);
    if (head.len > 0) out.add(head);
}

fn strip_python_comments_and_space(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var slice = scan.trim_ascii(text);

    for (0..text.len + 1) |_| {
        if (slice.len == 0) break;
        if (slice[0] != '#') break;

        const newline = std.mem.findScalar(u8, slice, '\n') orelse return "";
        slice = scan.trim_ascii(slice[newline + 1 ..]);
    }

    if (std.mem.findScalar(u8, slice, '#')) |hash| {
        slice = scan.trim_ascii(slice[0..hash]);
    }

    return slice;
}

pub fn collect_python_source_imports(
    options: *const struct { qualifier: []const u8, source: []const u8, symbol: []const u8 },
    out: *ImportTargetList,
) void {
    assert(options.source.len <= std.math.maxInt(u32));
    assert(options.qualifier.len <= std.math.maxInt(u32));
    assert(options.symbol.len > 0);
    assert(out.count <= import_target_max);

    var wildcards: ImportTargetList = .empty;
    var offset: usize = 0;

    for (0..options.source.len + 1) |_| {
        if (offset >= options.source.len) break;

        const line_end = std.mem.findScalarPos(
            u8,
            options.source,
            offset,
            '\n',
        ) orelse options.source.len;

        const line = strip_python_comments_and_space(options.source[offset..line_end]);

        if (std.mem.startsWith(u8, line, "from ")) {
            const statement_end = python_import_statement_end(options.source, .{
                .line_end = line_end,
                .start = offset,
            });

            match_python_from_line(
                options.source[offset..statement_end],
                &.{ .qualifier = options.qualifier, .symbol = options.symbol },
                .{ .out = out, .wildcards = &wildcards },
            );

            offset = if (statement_end < options.source.len)
                statement_end + 1
            else
                options.source.len;

            continue;
        }

        if (std.mem.startsWith(u8, line, "import ")) {
            if (options.qualifier.len > 0) {
                match_python_import_line(
                    &.{
                        .body = line["import ".len..],
                        .qualifier = options.qualifier,
                        .symbol = options.symbol,
                    },
                    out,
                );
            }
        }

        offset = if (line_end < options.source.len) line_end + 1 else options.source.len;
    }

    if (out.count == 0) {
        if (options.qualifier.len == 0) out.* = wildcards;
    }
}

fn python_import_statement_end(
    source: []const u8,
    bounds: struct { line_end: usize, start: usize },
) usize {
    assert(bounds.start <= bounds.line_end);
    assert(bounds.line_end <= source.len);

    const open = std.mem.findScalar(
        u8,
        source[bounds.start..bounds.line_end],
        '(',
    ) orelse return bounds.line_end;

    var depth: u32 = 0;

    for (source[bounds.start + open ..], bounds.start + open..) |byte, index| {
        if (byte == '(') {
            depth += 1;
        } else if (byte == ')') {
            depth -|= 1;

            if (depth == 0) return std.mem.findScalarPos(u8, source, index, '\n') orelse source.len;
        } else {}
    }

    return bounds.line_end;
}

fn match_python_from_line(
    raw: []const u8,
    wanted: *const struct { qualifier: []const u8, symbol: []const u8 },
    outputs: struct { out: *ImportTargetList, wildcards: *ImportTargetList },
) void {
    assert(raw.len >= "from ".len);
    assert(wanted.symbol.len > 0);
    assert(outputs.out.count <= import_target_max);

    const trimmed = scan.trim_ascii(raw);
    if (!std.mem.startsWith(u8, trimmed, "from ")) return;

    const after_from = scan.trim_ascii(trimmed["from ".len..]);
    const import_position = std.mem.find(u8, after_from, " import ") orelse return;
    const specification = scan.trim_ascii(after_from[0..import_position]);
    var level: u32 = 0;

    for (specification) |byte| {
        if (byte != '.') break;

        level += 1;
    }

    if (level > module_ancestor_depth_max) return;

    const module_name = scan.trim_ascii(specification[level..]);
    const list_raw = scan.trim_ascii(after_from[import_position + " import ".len ..]);
    const body = std.mem.trim(u8, list_raw, "() \t\r\n");
    var items = std.mem.splitScalar(u8, body, ',');

    for (0..body.len + 1) |_| {
        const entry = strip_python_comments_and_space(items.next() orelse break);
        if (entry.len == 0) continue;

        if (std.mem.eql(u8, entry, "*")) {
            if (wanted.qualifier.len == 0) {
                const module = ImportNameText.from(module_name) orelse continue;
                const symbol = ImportNameText.from(wanted.symbol) orelse continue;

                outputs.wildcards.add(&.{ .level = level, .module = module, .symbol = symbol });
            }

            continue;
        }

        const pair = split_python_as_alias(entry);
        if (pair.original.len == 0) continue;
        if (pair.bound.len == 0) continue;

        if (wanted.qualifier.len == 0) {
            if (!std.mem.eql(u8, pair.bound, wanted.symbol)) continue;

            const module = ImportNameText.from(module_name) orelse continue;
            const symbol = ImportNameText.from(pair.original) orelse continue;

            outputs.out.add(&.{ .level = level, .module = module, .symbol = symbol });
        } else {
            const head_tail = split_dotted_head(wanted.qualifier);
            if (!std.mem.eql(u8, pair.bound, head_tail.head)) continue;

            const base_module = ImportNameText.from(module_name) orelse continue;
            const with_original = base_module.append_segment(pair.original) orelse continue;
            const full_module = with_original.append_segment(head_tail.tail) orelse continue;
            const symbol = ImportNameText.from(wanted.symbol) orelse continue;

            outputs.out.add(&.{ .level = level, .module = full_module, .symbol = symbol });
        }
    }
}

fn match_python_import_line(
    options: *const struct { body: []const u8, qualifier: []const u8, symbol: []const u8 },
    out: *ImportTargetList,
) void {
    assert(options.qualifier.len > 0);
    assert(options.symbol.len > 0);
    assert(std.mem.findScalar(u8, options.body, '\n') == null);

    const head_tail = split_dotted_head(options.qualifier);
    var items = std.mem.splitScalar(u8, options.body, ',');

    for (0..options.body.len + 1) |_| {
        const entry = strip_python_comments_and_space(items.next() orelse break);
        if (entry.len == 0) continue;

        const pair = split_python_as_alias(entry);
        const bound = if (pair.aliased) pair.bound else split_dotted_head(pair.original).head;
        if (!std.mem.eql(u8, bound, head_tail.head)) continue;

        const base_module = ImportNameText.from(if (pair.aliased) pair.original else bound) orelse {
            continue;
        };

        const full_module = base_module.append_segment(head_tail.tail) orelse continue;
        const symbol_copy = ImportNameText.from(options.symbol) orelse continue;

        out.add(&.{ .level = 0, .module = full_module, .symbol = symbol_copy });
    }
}

fn split_python_as_alias(
    entry: []const u8,
) struct { aliased: bool, bound: []const u8, original: []const u8 } {
    assert(entry.len <= std.math.maxInt(u32));

    if (std.mem.find(u8, entry, " as ")) |as_position| {
        const original = scan.trim_ascii(entry[0..as_position]);
        const bound = scan.trim_ascii(entry[as_position + " as ".len ..]);

        return .{ .aliased = true, .bound = bound, .original = original };
    }

    const trimmed = scan.trim_ascii(entry);

    return .{ .aliased = false, .bound = trimmed, .original = trimmed };
}

fn split_dotted_head(text: []const u8) struct { head: []const u8, tail: []const u8 } {
    assert(text.len > 0);

    if (std.mem.findScalar(u8, text, '.')) |dot| {
        return .{ .head = text[0..dot], .tail = text[dot + 1 ..] };
    }

    return .{ .head = text, .tail = "" };
}

fn python_starts_with_word(options: *const struct { text: []const u8, word: []const u8 }) bool {
    assert(options.word.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, options.text, options.word)) return false;
    if (options.text.len == options.word.len) return true;
    return !scan.is_identifier_part(options.text[options.word.len]);
}

fn base_segment_of(context: *const Context, base: View) []const u8 {
    assert(base.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const text = base.text(context.source);
    const segment = segment_last(text);
    if (segment.len == 0) return segment;
    if (context.front.language != .python) return segment;

    const end = std.mem.findAny(u8, text, "[(") orelse text.len;
    const head: Span = .{ .length = @intCast(end), .offset = base.span().offset };
    const trimmed = span_trimmed(context.source, head);
    if (trimmed.length == 0) return segment;

    if (python_imported_origin_in(context, trimmed, &python_enum_modules)) |origin| return origin;

    const local = context.span_text(trimmed);
    if (std.mem.findScalar(u8, local, '.') != null) return segment;

    const bound = python_binding_at(context, trimmed) orelse return segment;
    if (bound.class != .import) return segment;

    const original = python_import_original(context, bound) orelse return segment;
    if (std.mem.eql(u8, local, original)) return original;
    if (scan.word_in(&python_enum_constructors, original)) return "";
    return original;
}

fn named_by_a_base(context: *const Context, class: View.Container, bases: []const []const u8) bool {
    assert(class.view.index() < class.view.node_count());
    assert(bases.len > 0);

    const named = class.name_token() orelse return false;
    const name = context.front_text(named);

    assert(name.len <= context.source.len);

    for (bases) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }

    return false;
}

pub fn segment_last(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const end = std.mem.findAny(u8, text, "[(") orelse text.len;
    const dotted = scan.trim_ascii(text[0..end]);
    const dot = std.mem.findScalarLast(u8, dotted, '.') orelse return dotted;

    assert(dot < dotted.len);

    return dotted[dot + 1 ..];
}

pub fn class_named(context: *const Context, name: []const u8) ?View {
    assert(name.len > 0);
    assert(context.source.len <= std.math.maxInt(u32));

    return context.nodes().first(&.{ .category = .@"struct", .name = name });
}

pub fn parameter_type_of(context: *const Context, node: View, offset: u32) ?[]const u8 {
    assert(node.span().end() <= context.source.len);
    assert(offset < context.source.len);

    const span = parameter_type_span(context, node, offset) orelse return null;

    return context.span_text(span);
}

pub fn parameter_type_span(context: *const Context, node: View, offset: u32) ?Span {
    assert(node.span().end() <= context.source.len);
    assert(offset < context.source.len);

    if (node == .javascript) {
        if (naming_javascript.parameter_type_span(context, node, offset)) |span| return span;
    }

    const function = function_of(node) orelse return null;
    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse return null;
        const name = parameter.name orelse continue;
        if (context.front_token(name).offset != offset) continue;

        const span = parameter.type_span orelse return null;

        assert(span.end() <= context.source.len);

        return span;
    }

    return null;
}

fn function_of(node: View) ?View.Function {
    assert(node.index() < node.node_count());

    if (node.as_function()) |function| return function;

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return null;

        assert(parent.index() < node.index());

        if (parent.as_function()) |function| return function;
        if (parent.category() == .block) return null;
    }

    return null;
}

pub fn rename_fixed(
    names: *Names,
    sink: *Sink,
    declaration: *const Declaration,
    options: *const struct { rendered: []const u8, title: []const u8 },
) bool {
    const context = names.context;

    assert(declaration.token < context.tokens.len);
    assert(options.rendered.len > 0);

    if (reserved_rename_target(context, options.rendered)) return false;

    const token = context.tokens[declaration.token];
    const isolation = rename_isolation(options.rendered);

    if (declares_an_unbound_parameter(declaration)) {
        if (is_quoted(context.text(token))) return false;
        if (prototype_names(context, declaration.node, options.rendered)) return false;
        if (signature_spells(context, declaration, options.rendered)) return false;

        sink.fix_begin(options.title, .unsafe, isolation);
        rename_edit(context, sink, .{ .name = token.span(), .rendered = options.rendered });

        return true;
    }

    const binding = renamable_binding(context, token, options.rendered) orelse return false;
    var siblings = siblings_collect(context, binding) orelse return false;

    if (context.front.language == .rust) {
        if (!siblings.take_uses(context, names.patterns.uses_of(binding))) return false;
        if (rust_stream_spells(context, binding, options.rendered)) return false;
    }

    const tests = declaration_tests_of(context, binding) orelse return false;

    sink.fix_begin(options.title, .unsafe, isolation);

    var cursor: u32 = 0;
    var spans: [rename_spans_max]Span = undefined;

    if (spans_collect(context, &siblings, &tests, &spans)) |span_count| {
        for (spans[0..span_count]) |name| {
            if (name.offset < cursor) continue;

            rename_edit(context, sink, .{ .name = name, .rendered = options.rendered });
            cursor = name.end();
        }
    } else {
        const renamed: Renamed = .{ .binding = binding, .siblings = siblings, .tests = tests };
        const reference_count = context.front.bindings().reference_count();
        const span_count_max = reference_count + siblings.total + tests.count + 1;

        for (0..span_count_max) |_| {
            const name = rename_span_next(context, &renamed, cursor) orelse break;

            assert(name.offset >= cursor);

            rename_edit(context, sink, .{ .name = name, .rendered = options.rendered });
            cursor = name.end();
        }
    }

    assert(cursor >= token.end());

    return true;
}

fn rename_edit(
    context: *const Context,
    sink: *Sink,
    options: struct { name: Span, rendered: []const u8 },
) void {
    assert(options.name.end() <= context.source.len);
    assert(options.rendered.len > 0);

    if (shorthand_start(context, options.name)) |start| {
        assert(start <= options.name.offset);

        const edited: Span = .{ .length = options.name.end() - start, .offset = start };
        const prefix = context.source[start..options.name.offset];
        const spelled = context.span_text(options.name);

        sink.fix_edit_formatted(edited, "{s}: {s}{s}", .{ spelled, prefix, options.rendered });

        return;
    }

    if (naming_support.collapsed_shorthand(context, options.name, options.rendered)) |collapsed| {
        assert(collapsed.start < options.name.offset);

        const edited: Span = .{
            .length = options.name.end() - collapsed.start,
            .offset = collapsed.start,
        };

        sink.fix_edit_formatted(edited, "{s}{s}", .{ collapsed.prefix, options.rendered });

        return;
    }

    sink.fix_edit(options.name, options.rendered);
}

fn shorthand_start(context: *const Context, name: Span) ?u32 {
    assert(name.end() <= context.source.len);

    const held = context.view_at(.name, name.offset) orelse return null;

    return switch (held) {
        .javascript => |node| switch (node.kind()) {
            .shorthand_property_identifier, .shorthand_property_identifier_pattern => name.offset,
            else => null,
        },
        .rust => |node| field_shorthand_start(context, node),
        .go, .odin, .python, .zig => null,
    };
}

fn field_shorthand_start(context: *const Context, name: scylla.rust.View) ?u32 {
    assert(name.span().end() <= context.source.len);

    var current = name;

    for (0..shorthand_depth_max) |_| {
        const above = current.parent() orelse return null;

        switch (above.kind()) {
            .expr_path, .ident, .pat_ident, .path, .path_segment => current = above,
            .field_pat, .field_value => {
                if (above.child_first_of(.ident) != null) return null;
                if (above.child_first_of(.index) != null) return null;

                const attributes = above.children_of(.attribute);
                const last = attributes.last();
                const after = if (last) |attribute| attribute.span().end() else above.span().offset;
                const first = context.significant_from(after) orelse return null;

                return context.tokens[first].offset;
            },
            else => return null,
        }
    }

    return null;
}

fn rename_isolation(rendered: []const u8) u32 {
    assert(rendered.len > 0);
    assert(rendered.len <= rendered_bytes_max);

    const hashed = std.hash.Fnv1a_32.hash(rendered);
    const group = rename_isolation_bit | (hashed & rename_isolation_mask);

    assert(group < std.math.maxInt(u32));

    return group;
}

pub fn declares_an_unbound_parameter(declaration: *const Declaration) bool {
    assert(declaration.node.index() < declaration.node.node_count());

    if (!declaration.parameter) return false;

    if (declaration.node == .javascript) {
        return naming_javascript.signature_of(declaration.node) != null;
    }

    return unbound_parameters_of(declaration.node) != null;
}

fn prototype_names(context: *const Context, prototype: View, rendered: []const u8) bool {
    assert(prototype.index() < prototype.node_count());
    assert(rendered.len > 0);

    const holder = unbound_parameters_of(prototype) orelse return false;
    var positions = holder.positions();

    for (0..positions.remaining + 1) |_| {
        const position = positions.next() orelse return false;
        const token = parameter_named_at(context, holder, position) orelse continue;
        if (std.mem.eql(u8, name_of(context, context.tokens[token]), rendered)) return true;
    }

    return false;
}

fn signature_spells(
    context: *const Context,
    declaration: *const Declaration,
    rendered: []const u8,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(rendered.len > 0);

    if (declaration.node != .javascript) return false;

    const signature = naming_javascript.signature_of(declaration.node) orelse return false;
    const declared = context.tokens[declaration.token];
    const name = context.text(declared);

    assert(signature.span().contains(declared.offset));

    for (context.tokens_in(signature.span())) |held| {
        if (held.kind != .identifier) continue;
        if (held.offset == declared.offset) continue;

        const text = context.text(held);
        if (std.mem.eql(u8, text, name)) return true;
        if (std.mem.eql(u8, text, rendered)) return true;
    }

    return false;
}

fn siblings_collect(context: *const Context, binding: u32) ?Siblings {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    const held = bindings.at(binding);
    const name = context.span_text(held.name);
    const mangled = context.mangled_text(held.name);
    var siblings: Siblings = .empty;

    var pending = bindings.binding_newest(held.scope, &.{
        .name = mangled,
        .source = context.source,
    });

    assert(name.len > 0);

    for (0..bindings.count()) |_| {
        const index = pending orelse break;

        pending = bindings.binding_older(index, &.{ .name = mangled, .source = context.source });

        if (context.front.language != .python) {
            if (!std.mem.eql(u8, context.span_text(bindings.at(index).name), name)) continue;
        }

        if (!siblings.admit(context, .{ .binding = binding, .sibling = index })) return null;
    }

    if (context.front.language == .go) {
        if (!siblings.take_guards(context, binding)) return null;
    }

    if (naming_javascript.is_script(context)) {
        if (naming_javascript.class_self_binding(context, binding)) |self_index| {
            if (rename_withheld(context, self_index)) return null;

            siblings.push(context, self_index);
        }
    }

    assert(siblings.total > 0);
    assert(siblings.total <= bindings.count());

    return siblings;
}

fn spans_collect(
    context: *const Context,
    siblings: *const Siblings,
    tests: *const DeclarationTests,
    spans: *[rename_spans_max]Span,
) ?u32 {
    const bindings = context.front.bindings();

    assert(siblings.total > 0);
    assert(tests.count <= declaration_test_count_max);

    if (siblings.overflowed) return null;

    const name_first = bindings.at(siblings.indices[0]).name;
    var count: u32 = 0;

    for (siblings.slice(), 0..) |index, position| {
        const span = bindings.at(index).name;
        const repeats = position == 0 or !std.meta.eql(span, name_first);

        if (repeats) {
            if (count == rename_spans_max) return null;

            spans[count] = span;
            count += 1;
        }

        var references = bindings.references_of(index);

        for (0..bindings.reference_count()) |_| {
            const reference = references.next() orelse break;
            if (count == rename_spans_max) return null;

            spans[count] = reference.name;
            count += 1;
        }
    }

    for (tests.slice()) |span| {
        if (count == rename_spans_max) return null;

        spans[count] = span;
        count += 1;
    }

    std.sort.heap(Span, spans[0..count], {}, span_before);

    assert(count > 0);

    return count;
}

fn span_before(_: void, left: Span, right: Span) bool {
    assert(left.length <= std.math.maxInt(u32) - left.offset);
    assert(right.length <= std.math.maxInt(u32) - right.offset);

    if (left.offset != right.offset) return left.offset < right.offset;
    return left.end() < right.end();
}

fn binds_the_same_name(
    context: *const Context,
    options: struct { binding: u32, other: u32 },
) bool {
    const bindings = context.front.bindings();

    assert(options.binding < bindings.count());
    assert(options.other < bindings.count());

    const held = bindings.at(options.binding);
    const candidate = bindings.at(options.other);

    if (naming_javascript.is_script(context)) {
        if (naming_javascript.class_self_binding(context, options.binding)) |self_index| {
            if (self_index == options.other) return true;
        }
    }

    if (context.front.language == .go) {
        if (candidate.node == held.node) {
            if (std.meta.eql(candidate.name, held.name)) return true;
        }
    }

    if (candidate.scope != held.scope) return false;

    return std.mem.eql(u8, context.span_text(candidate.name), context.span_text(held.name));
}

fn rename_withheld(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    const held = bindings.at(binding);
    const name = context.span_text(held.name);

    assert(name.len > 0);

    if (is_quoted(name)) return true;

    if (context.front.language == .rust) {
        if (naming_rust.is_raw(name)) return true;
        if (naming_rust.names_a_symbol(context, held.node)) return true;
        if (rust_stream_spells(context, binding, name)) return true;
    }

    if (held.scope == 0) {
        if (spelled_as_a_member(context, name)) return true;
    }

    if (held.class == .parameter) {
        if (spelled_by_a_caller(context, held.name)) return true;
    }

    if (named_by_an_outer_scope_statement(context, name)) return true;
    if (spelled_as_an_undecided_key(context, binding)) return true;
    if (read_by_name(context, binding)) return true;
    if (python_in_deferred_annotation(context, binding)) return true;
    if (naming_python.comprehension_shadows(context, binding)) return true;

    if (naming_javascript.is_script(context)) {
        if (naming_javascript.used_inside_with(context, binding)) return true;
    }

    return printed_by_a_use(context, binding);
}

fn python_binding_class_mismatch(
    pair: *const struct { left: scylla.Front.Bindings.Class, right: scylla.Front.Bindings.Class },
) bool {
    if (pair.left == pair.right) return false;

    const left_statement = pair.left == .function or pair.left == .type;
    const right_statement = pair.right == .function or pair.right == .type;

    return left_statement or right_statement;
}

fn python_in_deferred_annotation(context: *const Context, binding: u32) bool {
    assert(binding < context.front.bindings().count());

    if (context.front.language != .python) return false;

    const bindings = context.front.bindings();
    const held = bindings.at(binding);
    const name = context.span_text(held.name);
    const future = python_has_future_annotations(context);
    var references = bindings.references_of(binding);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;
        if (reference.node >= context.front.node_count()) continue;

        const node = context.view(reference.node).python;
        if (node.kind() == .constant) return true;

        if (future) {
            if (python_node_in_annotation(node)) return true;
        }
    }

    if (!context.names().may_annotate(name)) return false;

    const extent = binding_extent(context, binding);

    return python_extent_annotations_spell(context, extent, &.{ .future = future, .name = name });
}

fn python_has_future_annotations(context: *const Context) bool {
    assert(context.front.language == .python);
    assert(context.source.len <= std.math.maxInt(u32));

    for (context.front.nodes_of(.import)) |position| {
        const import_view = context.view(position).python;
        if (import_view.kind() != .import_from) continue;
        if (!python_import_from_matches(context, import_view, &future_modules)) continue;

        const import = import_view.as_import() orelse continue;
        var aliases = import.aliases();

        for (0..aliases.remaining) |_| {
            const alias = aliases.next() orelse break;
            const original = alias.view.token_first(.identifier) orelse continue;
            if (std.mem.eql(u8, context.front_text(original), future_annotations_name)) return true;
        }
    }

    return false;
}

pub fn python_node_in_annotation(initial: PythonView) bool {
    assert(initial.node < initial.node_count());

    var current = initial;

    for (0..context_annotation_depth_max) |_| {
        const child = current;
        const parent = child.parent() orelse return false;

        current = parent;

        switch (parent.kind()) {
            .ann_assign => {
                const annotation = parent.child_at(1) orelse continue;
                if (annotation.index() == child.index()) return true;
            },
            .arg => {
                const annotation = parent.child_first() orelse continue;
                if (annotation.index() == child.index()) return true;
            },
            .async_function_def, .function_def => {
                const function = parent.as_function() orelse continue;
                const returns = function.returns_annotation() orelse continue;
                if (returns.index() == child.index()) return true;
            },
            else => {},
        }
    }

    return false;
}

fn python_extent_annotations_spell(
    context: *const Context,
    extent: Span,
    options: *const AnnotationSearch,
) bool {
    assert(extent.end() <= context.source.len);
    assert(options.name.len > 0);

    var holders = context.listed(&.{
        .name = annotation_key(options.name),
        .role = .annotation_word,
    });

    for (0..holders.remaining()) |_| {
        const holder = context.view(holders.next() orelse return false).python;
        const annotation = python_annotation_of(holder) orelse continue;

        if (python_span_within_extent(.{ .extent = extent, .span = annotation.span() })) {
            if (python_annotation_span_spells(context, annotation.span(), options)) return true;
        }
    }

    return false;
}

pub fn python_annotation_of(node: PythonView) ?PythonView {
    assert(node.node < node.node_count());

    return switch (node.kind()) {
        .ann_assign => node.child_at(1),
        .arg => node.child_first(),
        else => {
            const function = node.as_function() orelse return null;

            return function.returns_annotation();
        },
    };
}

pub fn annotation_key(word: []const u8) []const u8 {
    assert(word.len > 0);

    for (word) |byte| {
        if (!scan.is_identifier_part(byte)) return annotation_key_other;
    }

    return word;
}

fn python_span_within_extent(options: struct { extent: Span, span: Span }) bool {
    assert(options.span.length <= std.math.maxInt(u32) - options.span.offset);
    assert(options.extent.length <= std.math.maxInt(u32) - options.extent.offset);

    if (options.span.offset < options.extent.offset) return false;
    return options.span.end() <= options.extent.end();
}

fn python_annotation_span_spells(
    context: *const Context,
    span: Span,
    options: *const AnnotationSearch,
) bool {
    assert(span.end() <= context.source.len);
    assert(options.name.len > 0);

    for (context.tokens_in(span)) |token| {
        if (options.future) {
            if (token.kind == .identifier) {
                if (std.mem.eql(u8, context.text(token), options.name)) return true;
            }
        }

        if (token.kind == .string) {
            if (text_contains_identifier(&.{ .name = options.name, .text = context.text(token) })) {
                return true;
            }
        }
    }

    return false;
}

fn text_contains_identifier(options: *const struct { name: []const u8, text: []const u8 }) bool {
    assert(options.name.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    var cursor: u32 = 0;

    for (0..options.text.len + 1) |_| {
        const found = std.mem.findPos(u8, options.text, cursor, options.name) orelse return false;
        const left_ok = found == 0 or !scan.is_identifier_part(options.text[found - 1]);

        if (left_ok) {
            const end = found + options.name.len;
            const right_ok = end == options.text.len or !scan.is_identifier_part(options.text[end]);
            if (right_ok) return true;
        }

        cursor = @intCast(found + 1);
    }

    return false;
}

fn binding_extent(context: *const Context, binding: u32) Span {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    const held = bindings.at(binding);
    const whole: Span = .{ .length = @intCast(context.source.len), .offset = 0 };
    if (held.scope == 0) return whole;

    const function = context.function_at(held.name.offset) orelse return whole;

    return function.span();
}

fn rust_stream_spells(context: *const Context, binding: u32, name: []const u8) bool {
    assert(context.front.language == .rust);
    assert(binding < context.front.bindings().count());
    assert(name.len > 0);

    return naming_rust.spelled_in_a_stream(context, .{
        .extent = binding_extent(context, binding),
        .name = name,
    });
}

fn read_by_name(context: *const Context, binding: u32) bool {
    assert(binding < context.front.bindings().count());

    const conventions = context.conventions;
    if (conventions.namespace_readers.len + conventions.scope_evaluators.len == 0) return false;

    const extent = binding_extent(context, binding);
    if (!context.names().may_read_scope(extent)) return false;

    const first = context.lexer_index_from(extent.offset);

    for (context.tokens[first..], first..) |token, position| {
        if (token.offset >= extent.end()) return false;
        if (token.kind != .identifier) continue;
        if (reads_the_scope(context, @intCast(position))) return true;
    }

    return false;
}

pub fn reads_the_scope(context: *const Context, position: u32) bool {
    assert(position < context.tokens.len);
    assert(context.tokens[position].kind == .identifier);

    const word = context.text(context.tokens[position]);
    const evaluates = scan.word_listed(context.conventions.scope_evaluators, word);

    if (!evaluates) {
        const reads = scan.word_listed(context.conventions.namespace_readers, word);
        if (!reads) return false;
    }

    if (context.significant_before(position)) |before| {
        if (is_member_dot(context, context.tokens[before])) return false;
    }

    const opener = context.significant_after(position) orelse return false;
    if (!context.tokens[opener].is_punctuation(.paren_open)) return false;
    if (evaluates) return true;

    const closer = context.significant_after(opener) orelse return false;

    return context.tokens[closer].is_punctuation(.paren_close);
}

fn spelled_as_an_undecided_key(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    switch (context.front.language) {
        .go, .odin => {},
        .css, .javascript, .markup, .python, .rust, .typescript, .zig => return false,
    }

    const name = context.span_text(bindings.at(binding).name);
    const extent = binding_extent(context, binding);
    const first = context.lexer_index_from(extent.offset);

    for (context.tokens[first..]) |token| {
        if (token.offset >= extent.end()) return false;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (bindings.reference_bound_named(token.span()) != null) continue;
        if (key_undecided(context, token.span())) return true;
    }

    return false;
}

fn key_undecided(context: *const Context, name: Span) bool {
    assert(name.end() <= context.source.len);

    const held = context.view_at(.name, name.offset) orelse return false;

    return switch (held) {
        .go => |node| key_undecided_go(context, node),
        .odin => |node| key_undecided_odin(context, node),
        .javascript, .python, .rust, .zig => false,
    };
}

fn key_undecided_go(context: *const Context, key: scylla.go.View) bool {
    assert(key.span().end() <= context.source.len);

    const pair = key.parent() orelse return false;
    if (pair.kind() != .key_value_expr) return false;

    const first = pair.child_first() orelse return false;
    if (first.index() != key.index()) return false;

    return switch (pair.key_role(context.source)) {
        .expression, .field => false,
        .named => !declares_a_struct(context, literal_type_name_go(pair) orelse return true),
        .unknown => true,
    };
}

fn literal_type_name_go(pair: scylla.go.View) ?Span {
    assert(pair.kind() == .key_value_expr);

    const literal = pair.parent() orelse return null;
    const governing = literal.literal_type() orelse return null;

    return governing.type_origin().span();
}

fn key_undecided_odin(context: *const Context, key: scylla.odin.View) bool {
    assert(key.span().end() <= context.source.len);

    const element = key.parent() orelse return false;
    if (element.kind() != .struct_field) return false;

    const first = element.child_first() orelse return false;
    if (first.index() != key.index()) return false;

    const assigned = element.token_first(.equal) orelse return false;
    if (key.token_start() > assigned) return false;

    const literal = element.parent() orelse return true;
    const named = literal.child_first() orelse return true;
    const brace = literal.token_first(.brace_open) orelse return true;

    if (named.token_start() > brace) return true;

    return switch (named.kind()) {
        .identifier_node => !declares_a_struct(context, named.span()),
        .struct_type => false,
        else => true,
    };
}

fn declares_a_struct(context: *const Context, named: Span) bool {
    assert(named.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(named) orelse return false;

    const target = switch (bindings.reference_at(reference).resolution) {
        .bound => |index| index,
        .builtin, .external, .maybe, .unresolved => return false,
    };

    const declared = bindings.at(target);
    if (declared.class != .type) return false;

    const held = context.view_at(.name, declared.name.offset) orelse return false;

    return switch (held) {
        .go => |node| declares_a_struct_go(node),
        .odin => |node| declares_a_struct_odin(node),
        .javascript, .python, .rust, .zig => false,
    };
}

fn declares_a_struct_go(name: scylla.go.View) bool {
    assert(name.node < name.tree.count());

    const specification = name.parent() orelse return false;
    if (specification.kind() != .type_spec) return false;

    const spelled = specification.as_specification().?.type_spelled() orelse return false;

    return spelled.kind() == .struct_type;
}

fn declares_a_struct_odin(name: scylla.odin.View) bool {
    assert(name.node < name.tree.count());

    const declaration = name.parent() orelse return false;

    return declaration.kind() == .struct_declaration;
}

fn spelled_as_a_member(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    var spellings = context.listed(&.{ .name = name, .role = .member_spelling });

    for (0..spellings.remaining()) |_| {
        const position = spellings.next() orelse return false;
        const spelled = member_spelled_at(context, position) orelse continue;
        if (std.mem.eql(u8, spelled, name)) return true;
    }

    return false;
}

pub fn member_spelled_at(context: *const Context, position: u32) ?[]const u8 {
    assert(position < context.tokens.len);

    if (position == 0) return null;

    const token = context.tokens[position];
    if (token.kind == .string) return name_in_quotes(context.text(token));
    if (token.kind != .identifier) return null;

    const before = context.significant_before(position) orelse return null;
    const opener = context.tokens[before];
    const is_a_member = is_member_dot(context, opener) or context.is_path_separator(opener);

    assert(before < position);

    if (!is_a_member) return null;

    const name = name_of(context, token);
    if (name.len == 0) return null;
    return name;
}

pub fn is_member_dot(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (!token.is_punctuation(.dot)) return false;

    const text = context.text(token);
    if (std.mem.eql(u8, text, ".")) return true;
    return std.mem.eql(u8, text, "?.");
}

pub fn spells_in_quotes(options: *const struct { name: []const u8, text: []const u8 }) bool {
    assert(options.text.len <= std.math.maxInt(u32));
    assert(options.name.len > 0);

    const quoted = name_in_quotes(options.text) orelse return false;

    return std.mem.eql(u8, quoted, options.name);
}

fn name_in_quotes(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 3) return null;
    if (text[0] != '"') return null;
    if (text[text.len - 1] != '"') return null;

    const name = text[1 .. text.len - 1];

    assert(name.len > 0);

    return name;
}

fn spelled_by_a_caller(context: *const Context, name: Span) bool {
    assert(name.length > 0);

    if (!context.conventions.arguments_are_named) return false;

    const token = context.lexer_index_at(name.offset) orelse return true;
    if (positional_only(context, token)) return false;

    const before = context.significant_before(token) orelse return true;

    assert(before < token);

    return !scan.word_in(&spread_marks, context.text(context.tokens[before]));
}

fn named_by_an_outer_scope_statement(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);

    if (context.conventions.outer_scope_words.len == 0) return false;
    if (!context.names().may_name_outer_scope(name)) return false;

    var listed = context.listed(&.{ .name = name, .role = .outer_scope_name });

    for (0..listed.remaining()) |_| {
        const token = context.tokens[listed.next() orelse return false];
        if (std.mem.eql(u8, context.text(token), name)) return true;
    }

    return false;
}

fn printed_by_a_use(context: *const Context, binding: u32) bool {
    const bindings = context.front.bindings();

    assert(binding < bindings.count());

    var references = bindings.references_of(binding);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse return false;
        if (reference.node >= context.front.node_count()) continue;
        if (echoed_by_a_field(context.view(reference.node))) return true;
    }

    return false;
}

fn echoed_by_a_field(node: View) bool {
    assert(node.index() < node.node_count());

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const above = ancestors.next() orelse return false;

        assert(above.index() < node.index());

        if (echoes_its_source(above)) return true;
    }

    return false;
}

fn echoes_its_source(node: View) bool {
    const constant = switch (node) {
        .python => |held| held,
        .go, .javascript, .odin, .rust, .zig => return false,
    };

    assert(constant.node < constant.node_count());

    if (constant.kind() != .constant) return false;
    if (constant.token_end() == constant.token_start()) return false;

    const field = constant.parent() orelse return false;
    if (field.kind() != .formatted_value) return false;

    return constant.token_kind(constant.token_end() - 1) == .equal;
}

fn rename_span_next(context: *const Context, renamed: *const Renamed, cursor: u32) ?Span {
    assert(cursor <= context.source.len);

    const bindings = context.front.bindings();

    assert(renamed.binding < bindings.count());

    var found: ?Span = null;

    if (renamed.siblings.overflowed) {
        for (0..bindings.count()) |position| {
            const index: u32 = @intCast(position);
            if (!binds_the_same_name(context, .{
                .binding = renamed.binding,
                .other = index,
            })) continue;

            found = binding_span_earlier(bindings, found, .{ .cursor = cursor, .index = index });
        }
    } else {
        for (renamed.siblings.slice()) |index| {
            found = binding_span_earlier(bindings, found, .{ .cursor = cursor, .index = index });
        }
    }

    for (renamed.tests.slice()) |span| found = span_earlier(found, span, cursor);

    if (found) |held| assert(held.offset >= cursor);

    return found;
}

fn binding_span_earlier(
    bindings: scylla.Front.Bindings,
    found_initial: ?Span,
    options: struct { cursor: u32, index: u32 },
) ?Span {
    assert(options.index < bindings.count());
    if (found_initial) |present| assert(present.length > 0);

    var found = span_earlier(found_initial, bindings.at(options.index).name, options.cursor);
    var references = bindings.references_of(options.index);

    for (0..bindings.reference_count()) |_| {
        const reference = references.next() orelse break;

        found = span_earlier(found, reference.name, options.cursor);
    }

    return found;
}

fn span_earlier(found: ?Span, candidate: Span, cursor: u32) ?Span {
    if (found) |present| assert(present.length > 0);
    assert(candidate.length > 0);

    if (candidate.offset < cursor) return found;

    const held = found orelse return candidate;
    if (held.offset <= candidate.offset) return found;

    assert(candidate.offset < held.offset);

    return candidate;
}

fn declaration_tests_of(context: *const Context, binding: u32) ?DeclarationTests {
    assert(binding < context.front.bindings().count());

    const bindings = context.front.bindings();
    const name = context.span_text(bindings.at(binding).name);
    const tokens = context.tokens;
    const words = context.conventions.declaration_test_words;

    assert(name.len > 0);

    if (words.len == 0) return .empty;
    if (bindings.at(binding).scope > 0) return .empty;

    var tests: DeclarationTests = .empty;
    var spelled = context.identifiers_named(name);

    for (0..spelled.rows.len) |_| {
        const position = spelled.next() orelse break;
        if (position == 0) continue;
        if (tokens[position].kind != .identifier) continue;

        const opener = tokens[position - 1];
        if (opener.kind != .keyword) continue;
        if (!scan.word_listed(words, context.text(opener))) continue;
        if (tests.count == declaration_test_count_max) return null;

        tests.spans[tests.count] = tokens[position].span();
        tests.count += 1;
    }

    if (tests.count == 0) return tests;
    if (named_twice(context, binding)) return null;
    return tests;
}

fn named_twice(context: *const Context, binding: u32) bool {
    assert(binding < context.front.bindings().count());

    const bindings = context.front.bindings();
    const name = context.span_text(bindings.at(binding).name);
    var namesakes = context.names().bindings_named(name);

    assert(name.len > 0);

    for (0..bindings.count()) |_| {
        const index = namesakes.next() orelse return false;
        if (index == binding) continue;
        if (std.mem.eql(u8, context.span_text(bindings.at(index).name), name)) return true;
    }

    return false;
}

fn renamable_binding(context: *const Context, token: Token, rendered: []const u8) ?u32 {
    assert(token.end() <= context.source.len);
    assert(rendered.len > 0);

    const bindings = context.front.bindings();
    const index = binding_declared_at(context, token.offset) orelse return null;

    assert(index < bindings.count());
    assert(bindings.at(index).name.offset == token.offset);

    if (!renamable_at(context, index)) return null;

    const held = bindings.at(index);

    if (context.front.language == .python) {
        var buffer: [naming_python.mangled_bytes_max]u8 = undefined;

        const mangled = naming_python.mangled_rename(context, &buffer, &.{
            .name = held.name,
            .rendered = rendered,
        }) orelse return null;

        var spellings: naming_python.Spellings = .{ .name = mangled };

        for (0..mangled.len) |_| {
            const spelling = spellings.next() orelse break;
            const target: RenameTarget = .{ .name = mangled, .spelling = spelling };
            if (is_name_used(context, held.scope, &target)) return null;
        }

        return index;
    }

    const target: RenameTarget = .{ .name = rendered, .spelling = rendered };

    return if (is_name_used(context, held.scope, &target)) null else index;
}

fn is_name_used(context: *const Context, scope: u32, wanted: *const RenameTarget) bool {
    const bindings = context.front.bindings();

    assert(scope < bindings.scope_count());
    assert(std.mem.endsWith(u8, wanted.name, wanted.spelling));

    var candidates = context.names().bindings_named(wanted.spelling);

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse break;
        const candidate = bindings.at(index);
        if (!is_named(context, candidate.name, wanted.name)) continue;
        if (scopes_related(bindings, .{ .left = scope, .right = candidate.scope })) return true;
    }

    return captures_reference(context, scope, wanted);
}

pub fn is_named(context: *const Context, name: Span, wanted: []const u8) bool {
    assert(name.length > 0);
    assert(wanted.len > 0);

    const text = context.mangled_text(name);
    if (context.front.language == .python) return scylla.python.identifier.equal(text, wanted);
    return std.mem.eql(u8, text, wanted);
}

fn binding_declared_at(context: *const Context, offset: u32) ?u32 {
    assert(offset < context.source.len);

    const bindings = context.front.bindings();
    var candidates = context.names().bindings_at(offset);

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse return null;

        assert(index < bindings.count());

        if (bindings.at(index).name.offset == offset) return index;
    }

    return null;
}

fn reserved_rename_target(context: *const Context, rendered: []const u8) bool {
    assert(rendered.len > 0);
    assert(rendered.len <= rendered_bytes_max);

    return switch (context.front.language) {
        .python => scan.word_in(&python_keywords, rendered),
        .rust => naming_rust.is_reserved(rendered),
        .zig => std.zig.Token.keywords.has(rendered) or
            std.zig.primitives.isPrimitive(rendered),
        .css, .go, .javascript, .markup, .odin, .typescript => false,
    };
}

fn captures_reference(context: *const Context, scope: u32, wanted: *const RenameTarget) bool {
    const bindings = context.front.bindings();

    assert(scope < bindings.scope_count());
    assert(wanted.spelling.len > 0);

    var candidates = context.names().references_named(wanted.spelling);

    for (0..bindings.reference_count()) |_| {
        const position = candidates.next() orelse break;
        const reference = bindings.reference_at(position);
        if (!is_named(context, reference.name, wanted.name)) continue;
        if (!scope_is_ancestor(bindings, .{
            .ancestor = scope,
            .descendant = reference.scope,
        })) continue;

        switch (reference.resolution) {
            .builtin, .external, .maybe, .unresolved => return true,
            .bound => |target| {
                if (!scope_is_ancestor(bindings, .{
                    .ancestor = scope,
                    .descendant = bindings.at(target).scope,
                })) return true;
            },
        }
    }

    return false;
}

fn scopes_related(
    bindings: scylla.Front.Bindings,
    options: struct { left: u32, right: u32 },
) bool {
    assert(options.left < bindings.scope_count());
    assert(options.right < bindings.scope_count());

    if (options.left == options.right) return true;

    if (options.left < options.right) {
        return scope_is_ancestor(bindings, .{
            .ancestor = options.left,
            .descendant = options.right,
        });
    }

    return scope_is_ancestor(bindings, .{
        .ancestor = options.right,
        .descendant = options.left,
    });
}

pub fn scope_is_ancestor(
    bindings: scylla.Front.Bindings,
    options: struct { ancestor: u32, descendant: u32 },
) bool {
    assert(options.ancestor < bindings.scope_count());
    assert(options.descendant < bindings.scope_count());

    var scopes = bindings.scopes_from(options.descendant);

    for (0..bindings.scope_count()) |_| {
        const scope = scopes.next() orelse return false;
        if (scope == options.ancestor) return true;
    }

    return false;
}

fn renamable_at(context: *const Context, index: u32) bool {
    const bindings = context.front.bindings();

    assert(index < bindings.count());

    const binding = bindings.at(index);

    switch (binding.class) {
        .constant, .function, .local, .parameter, .type => {},
        .other => if (!python_implicit_except_deletion(context, index)) return false,
        .field, .import, .method, .variant => return false,
    }

    if (naming_javascript.is_script(context)) {
        return naming_javascript.is_renamable_binding(context, index);
    }

    if (binding.scope > 0) {
        const holder = context.view(binding.node).declaring_of();
        if (naming_rust.is_constant_parameter(holder)) return true;

        return switch (bindings.scope_at(binding.scope).class) {
            .block, .function => true,
            .module, .other, .type => false,
        };
    }

    if (!context.conventions.declarations_spell_visibility) return false;
    return !context.declares_publicly(index);
}

fn python_implicit_except_deletion(context: *const Context, index: u32) bool {
    const bindings = context.front.bindings();

    assert(index < bindings.count());

    if (context.front.language != .python) return false;

    const held = bindings.at(index);

    assert(held.class == .other);

    var declared = context.names().bindings_at(held.name.offset);

    for (0..bindings.count()) |_| {
        const other_index = declared.next() orelse return false;
        if (other_index == index) continue;

        const other = bindings.at(other_index);
        if (other.class != .local) continue;
        if (other.scope != held.scope) continue;
        if (other.name.offset != held.name.offset) continue;
        if (other.name.length == held.name.length) return true;
    }

    return false;
}

fn imported_stem(literal: []const u8) ?[]const u8 {
    assert(literal.len <= std.math.maxInt(u32));

    if (literal.len < 3) return null;
    if (literal[0] != '"') return null;
    if (literal[literal.len - 1] != '"') return null;

    const path = literal[1 .. literal.len - 1];
    const file = scylla.path.file_name(path);
    if (file.len == 0) return null;

    assert(file.len <= path.len);

    if (std.mem.endsWith(u8, file, ".zig.zon")) {
        const stem = file[0 .. file.len - ".zig.zon".len];
        return if (stem.len > 0) stem else null;
    }

    if (std.mem.endsWith(u8, file, ".zig")) {
        const stem = file[0 .. file.len - ".zig".len];
        return if (stem.len > 0) stem else null;
    }

    if (std.mem.endsWith(u8, file, ".zon")) {
        const stem = file[0 .. file.len - ".zon".len];
        return if (stem.len > 0) stem else null;
    }

    if (std.mem.findScalar(u8, file, '.') != null) return null;
    return file;
}

pub fn enclosing_loop(node: View) ?View {
    assert(node.index() < node.node_count());

    if (node == .javascript) return naming_javascript.enclosing_loop(node);

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return null;

        assert(parent.index() < node.index());

        if (parent.category() == .loop) return parent;
        if (parent.category() != .declaration) return null;
    }

    return null;
}

pub fn enclosing_body(node: View) ?View {
    assert(node.index() < node.node_count());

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

fn declared_value_range(
    context: *const Context,
    declaration: *const Declaration,
) ?Context.TokenRange {
    assert(declaration.token < context.tokens.len);

    if (context.front.language == .python) {
        if (python_declared_value_span(context, declaration)) |span| {
            return token_range_of_span(context, span);
        }

        if (declaration.node.python.kind() == .named_expr) return null;
    }

    const token = declaration.token;
    const tokens = context.tokens;

    const statement: Statement = if (context.value_lists()) |lists|
        lists.statement_at(tokens, token)
    else
        .of(tokens, token);

    const end = statement.end;
    const offset = statement.assigned;

    assert(token <= end);
    assert(end <= tokens.len);

    if (offset + 1 >= end) return null;

    if (end < tokens.len) {
        if (tokens[end].kind == .block_start) return null;
    }

    const start = stream.significant_next(
        tokens,
        .{ .from = offset + 1, .until = end },
    ) orelse return null;

    var stop = end;

    for (0..end - start) |_| {
        if (Token.is_significant(tokens[stop - 1].kind)) break;

        stop -= 1;
    }

    if (start >= stop) return null;

    assert(Token.is_significant(tokens[start].kind));
    assert(Token.is_significant(tokens[stop - 1].kind));

    return .{ .end = stop, .start = start };
}

fn python_declared_value_span(context: *const Context, declaration: *const Declaration) ?Span {
    assert(context.front.language == .python);
    assert(declaration.token < context.tokens.len);

    const node = declaration.node.python;
    const offset = context.tokens[declaration.token].offset;

    switch (node.kind()) {
        .named_expr => {
            const target = node.child_first() orelse return null;
            if (!target.span().contains(offset)) return null;

            const value = target.sibling_next() orelse return null;

            return value.unwrap_parenthesized().span();
        },
        .ann_assign => {
            const target = node.child_first() orelse return null;
            const kind = target.unwrap_parenthesized().kind();

            switch (kind) {
                .attribute, .name_node => {},
                else => return null,
            }

            const assigned = node.as_assign() orelse return null;
            const value = assigned.value() orelse return null;

            return value.unwrap_parenthesized().span();
        },
        .assign => {
            const assigned = node.as_assign() orelse return null;
            var targets = assigned.targets();

            for (0..targets.remaining) |_| {
                const target = targets.next() orelse break;
                if (!target.span().contains(offset)) continue;

                const kind = target.unwrap_parenthesized().kind();

                switch (kind) {
                    .attribute, .name_node => {},
                    else => return null,
                }

                const value = assigned.value() orelse return null;

                return value.unwrap_parenthesized().span();
            }

            return null;
        },
        else => return null,
    }
}

fn token_range_of_span(context: *const Context, span: Span) ?Context.TokenRange {
    assert(span.end() <= context.source.len);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const tokens = context.tokens;
    const raw_start = context.lexer_index_from(span.offset);
    const raw_end: u32 = @intCast(@min(context.lexer_index_from(span.end()), tokens.len));
    if (raw_start >= raw_end) return null;

    const start = stream.significant_next(
        tokens,
        .{ .from = raw_start, .until = raw_end },
    ) orelse return null;

    var stop = raw_end;

    for (0..raw_end - start) |_| {
        if (Token.is_significant(tokens[stop - 1].kind)) break;

        stop -= 1;
    }

    if (start >= stop) return null;

    assert(Token.is_significant(tokens[start].kind));
    assert(Token.is_significant(tokens[stop - 1].kind));

    return .{ .end = stop, .start = start };
}

fn digits_through(word: []const u8) []const u8 {
    assert(word.len <= word_bytes_max);

    const first = std.mem.findAny(u8, word, digits) orelse return word;
    const end = std.mem.findNonePos(u8, word, first, digits) orelse word.len;

    assert(first < end);
    assert(end <= word.len);

    return word[0..end];
}

fn python_skipped_binding(declarations: *const Declarations, declaration: *const Declaration) bool {
    const context = declarations.context;

    assert(declaration.token < context.tokens.len);

    if (context.front.language != .python) return false;

    if (declaration.node == .python) {
        if (declaration.node.python.kind() == .aug_assign) return true;
    }

    if (declarations.binding_index == 0) return false;

    const held_index = declarations.binding_index - 1;
    const bindings = context.front.bindings();
    if (held_index >= bindings.count()) return false;

    const held = bindings.at(held_index);
    if (held.name.offset != context.tokens[declaration.token].offset) return false;
    if (held.class == .other) return false;

    return python_name_bound_before(context, held_index);
}

fn python_name_bound_before(context: *const Context, index: u32) bool {
    assert(context.front.language == .python);

    const bindings = context.front.bindings();
    const semantic = bindings.python;

    assert(index < bindings.count());

    const held = bindings.at(index);
    const name = context.span_text(held.name);
    var previous = semantic.at(index).name_previous;

    for (0..index) |_| {
        if (previous >= index) return false;

        const other = bindings.at(previous);

        assert(other.scope == held.scope);

        previous = semantic.at(previous).name_previous;

        if (other.class == .other) continue;
        if (other.class == .import) continue;
        if (other.name.offset == held.name.offset) continue;
        if (std.mem.eql(u8, context.span_text(other.name), name)) return true;
    }

    return false;
}

fn receiver_attribute_target(context: *const Context, node: View) ?AttributeTarget {
    assert(node.span().end() <= context.source.len);

    const held = switch (node) {
        .python => |python| python,
        .go, .javascript, .odin, .rust, .zig => return null,
    };

    if (held.kind() != .attribute) return null;

    const receiver = held.child_first() orelse return null;
    if (receiver.kind() != .name_node) return null;
    if (!scan.word_listed(context.conventions.receiver_names, receiver.text(context.source))) {
        return null;
    }

    const statement = python_target_statement(held) orelse return null;
    const named = held.token_first(.identifier) orelse return null;
    const offset = context.front_token(named).offset;
    const token = context.lexer_index_at(offset) orelse return null;
    if (context.tokens[token].kind != .identifier) return null;

    assert(context.tokens[token].offset == offset);

    return .{ .statement = .{ .python = statement }, .token = token };
}

fn python_target_statement(attribute: scylla.python.View) ?scylla.python.View {
    assert(attribute.kind() == .attribute);

    var current = attribute;

    for (0..target_depth_max) |_| {
        const parent = current.parent() orelse return null;

        assert(parent.index() < current.index());

        switch (parent.kind()) {
            .list, .parenthesized, .starred, .tuple => current = parent,
            .assign => return if (current.sibling_next() == null) null else parent,
            .ann_assign, .async_for, .comprehension, .@"for" => {
                const first = parent.child_first() orelse return null;
                return if (first.index() == current.index()) parent else null;
            },
            .with_item => {
                const optional = parent.child_at(1) orelse return null;
                return if (optional.index() == current.index()) parent else null;
            },
            else => return null,
        }
    }

    return null;
}

fn receiver_attribute_declared_before(context: *const Context, node: View, token: u32) bool {
    assert(node.span().end() <= context.source.len);
    assert(token < context.tokens.len);
    assert(context.tokens[token].kind == .identifier);

    const name = context.text(context.tokens[token]);

    for (context.front.nodes_of(.expression)) |position| {
        if (position >= node.index()) continue;

        const target = receiver_attribute_target(context, context.view(position)) orelse continue;
        if (std.mem.eql(u8, context.text(context.tokens[target.token]), name)) return true;
    }

    return false;
}

fn named_collect(named: *Named, context: *const Context) !void {
    var names = names_of(context);

    for (0..names.count_max()) |_| {
        const declaration = names.next() orelse return;

        try std.testing.expect(named.count < named_count_max);

        named.texts[named.count] = context.text(context.tokens[declaration.token]);
        named.count += 1;
    }
}

test "a computed class field yields its key once" {
    const source = "class Held {\n    readonly [maxCount] = 1;\n    readonly [minSize] = 2;\n}\n";
    var named: Named = .{ .count = 0, .texts = undefined };
    var fixture: testing.Fixture = undefined;

    try fixture.init(.typescript, source);
    defer fixture.deinit();

    try named_collect(&named, &fixture.context);
    try std.testing.expectEqual(@as(u32, 3), named.count);
    try std.testing.expectEqualStrings("Held", named.texts[0]);
    try std.testing.expectEqualStrings("[", named.texts[1]);
    try std.testing.expectEqualStrings("[", named.texts[2]);
}

const named_count_max: u32 = 16;

const Named = struct {
    count: u32,
    texts: [named_count_max][]const u8,
};

test "a zig quoted identifier is judged by the name inside the quotes" {
    try testing.expect_findings(big_endian_names, .zig, "const @\"max_len\": u32 = 0;\n", &.{
        "the name leads with the qualifier max; put it last",
    });
}

test "an error set member is a declared value name" {
    try testing.expect_anchors(
        big_endian_names,
        .zig,
        "const Err = error{ LengthMax, MaxLength };\n",
        &.{.{ 1, 31 }},
    );
}

test "an extern declaration keeps the name the linker binds in every naming rule" {
    const source = "extern fn max_extern(x: u32) u32;\n" ++
        "pub extern \"c\" fn first_symbol() void;\nextern var max_global: u32;\n" ++
        "extern fn sum_all(max_value: u32) u32;\n";

    try testing.expect_anchors(big_endian_names, .zig, source, &.{.{ 4, 19 }});
}

test "two declarations targeting the same snake case name do not collide" {
    const zig_same = "pub fn run() u32 {\n    const fooBar: u32 = 1;\n    const x = fooBar;\n" ++
        "    const foo_Bar: u32 = 2;\n    return x + foo_Bar;\n}\n";

    const zig_same_expected = "pub fn run() u32 {\n    const foo_bar: u32 = 1;\n" ++
        "    const x = foo_bar;\n    const foo_Bar: u32 = 2;\n    return x + foo_Bar;\n}\n";

    const zig_nested = "pub fn run(flag: bool) u32 {\n    const fooBar: u32 = 1;\n" ++
        "    if (flag) {\n        const foo_Bar: u32 = 2;\n        return foo_Bar;\n" ++
        "    }\n    return fooBar;\n}\n";

    const zig_nested_expected = "pub fn run(flag: bool) u32 {\n    const foo_bar: u32 = 1;\n" ++
        "    if (flag) {\n        const foo_Bar: u32 = 2;\n        return foo_Bar;\n" ++
        "    }\n    return foo_bar;\n}\n";

    const py_same = "def run():\n    myHTTP = 1\n    a = myHTTP\n" ++
        "    my_HTTP = 2\n    b = my_HTTP\n    return a + b\n";

    const py_same_expected = "def run():\n    my_http = 1\n    a = my_http\n" ++
        "    my_HTTP = 2\n    b = my_HTTP\n    return a + b\n";

    try testing.expect_fixed(
        snake_case_names,
        .zig,
        &.{ .expected = zig_same_expected, .source = zig_same },
        .unsafe,
    );

    try testing.expect_fixed(
        snake_case_names,
        .zig,
        &.{ .expected = zig_nested_expected, .source = zig_nested },
        .unsafe,
    );

    try testing.expect_fixed(
        snake_case_names,
        .python,
        &.{ .expected = py_same_expected, .source = py_same },
        .unsafe,
    );
}

test "unbound prototype parameters targeting the same name do not duplicate" {
    const source = "pub const Callback = fn (fooBar: u32, foo_Bar: u32) void;\n" ++
        "pub const Existing = fn (fooBar: u32, foo_bar: u32) void;\n";

    const expected = "pub const Callback = fn (foo_bar: u32, foo_Bar: u32) void;\n" ++
        "pub const Existing = fn (fooBar: u32, foo_bar: u32) void;\n";

    try testing.expect_fixed(
        snake_case_names,
        .zig,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "separate functions still rename unrelated locals to the same snake case name" {
    const source = "pub fn first() u32 {\n    const fooBar: u32 = 1;\n    return fooBar;\n}\n\n" ++
        "pub fn second() u32 {\n    const fooBar: u32 = 2;\n    return fooBar;\n}\n";

    const expected = "pub fn first() u32 {\n    const foo_bar: u32 = 1;\n" ++
        "    return foo_bar;\n}\n\n" ++
        "pub fn second() u32 {\n    const foo_bar: u32 = 2;\n    return foo_bar;\n}\n";

    try testing.expect_fixed(
        snake_case_names,
        .zig,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "zig rename withholds keywords and primitive types" {
    const source = "pub const Callback = fn (VOID: u32, FN: u32, U8: u32, COUNT: u32) void;\n\n" ++
        "pub fn run() u32 {\n    const VOID: u32 = 1;\n    const U8: u32 = 2;\n" ++
        "    const FN: u32 = 4;\n    const TRUE: u32 = 5;\n    const NULL: u32 = 6;\n" ++
        "    const ERROR: u32 = 7;\n    const I64: u32 = 8;\n    const UNDEFINED: u32 = 9;\n" ++
        "    const COUNT: u32 = 10;\n" ++
        "    return VOID + U8 + FN + TRUE + NULL + ERROR + I64 + UNDEFINED + COUNT;\n}\n";

    const expected = "pub const Callback = fn (VOID: u32, FN: u32, U8: u32, " ++
        "count: u32) void;\n\n" ++
        "pub fn run() u32 {\n    const VOID: u32 = 1;\n    const U8: u32 = 2;\n" ++
        "    const FN: u32 = 4;\n    const TRUE: u32 = 5;\n    const NULL: u32 = 6;\n" ++
        "    const ERROR: u32 = 7;\n    const I64: u32 = 8;\n    const UNDEFINED: u32 = 9;\n" ++
        "    const count: u32 = 10;\n" ++
        "    return VOID + U8 + FN + TRUE + NULL + ERROR + I64 + UNDEFINED + count;\n}\n";

    try testing.expect_fixed(
        snake_case_names,
        .zig,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "python rename withholds keywords and captured builtins or outer references" {
    const keywords = "def run():\n    Class = 1\n    Pass = 2\n    Lambda = 3\n" ++
        "    Import = 4\n    Await = 5\n    As = [6]\n    Count = 7\n" ++
        "    return (Class, Pass, Lambda, Import, Await, As, Count)\n";

    const keywords_expected = "def run():\n    Class = 1\n    Pass = 2\n    Lambda = 3\n" ++
        "    Import = 4\n    Await = 5\n    As = [6]\n    count = 7\n" ++
        "    return (Class, Pass, Lambda, Import, Await, As, count)\n";

    const builtins = "def run(items, value):\n    Sorted = 1\n    Type = 2\n" ++
        "    return (Sorted, sorted(items), Type, type(value))\n\n\n" ++
        "def nested(items):\n    Sorted = 1\n\n    def inner():\n" ++
        "        return sorted(items)\n\n    return (Sorted, inner())\n\n\n" ++
        "def separate():\n    Sorted = 1\n    return Sorted\n";

    const builtins_expected = "def run(items, value):\n    Sorted = 1\n    Type = 2\n" ++
        "    return (Sorted, sorted(items), Type, type(value))\n\n\n" ++
        "def nested(items):\n    Sorted = 1\n\n    def inner():\n" ++
        "        return sorted(items)\n\n    return (Sorted, inner())\n\n\n" ++
        "def separate():\n    sorted = 1\n    return sorted\n";

    const acronym_builtin = "def run(work):\n    OsError = 3\n    try:\n        work()\n" ++
        "    except OSError:\n        return OsError\n    return 0\n\n\n" ++
        "def separate():\n    OsError = 3\n    return OsError\n";

    const acronym_expected = "def run(work):\n    OsError = 3\n    try:\n        work()\n" ++
        "    except OSError:\n        return OsError\n    return 0\n\n\n" ++
        "def separate():\n    OSError = 3\n    return OSError\n";

    const unresolved = "def run():\n    Helper = 1\n    return (Helper, helper())\n";

    try testing.expect_fixed(
        snake_case_names,
        .python,
        &.{ .expected = keywords_expected, .source = keywords },
        .unsafe,
    );

    try testing.expect_fixed(
        snake_case_names,
        .python,
        &.{ .expected = builtins_expected, .source = builtins },
        .unsafe,
    );

    try testing.expect_fixed(
        acronym_case,
        .python,
        &.{ .expected = acronym_expected, .source = acronym_builtin },
        .unsafe,
    );

    try testing.expect_fixed(
        snake_case_names,
        .python,
        &.{ .expected = unresolved, .source = unresolved },
        .unsafe,
    );
}

test {
    _ = naming_javascript;
    _ = naming_support;
}
