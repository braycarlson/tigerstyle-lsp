const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const checks = @import("assert_side_effects_checks.zig");
const go_writers = @import("go_writers.zig");
const languages = @import("../../linter.zig").languages;
const member_index = @import("member_index.zig");
const odin_writers = @import("odin_writers.zig");
const python_iterators = @import("../python_iterators.zig");
const release_guards = @import("release_guards.zig");
const rust_effects = @import("rust_effects.zig");
const rust_value_calls = @import("rust_value_calls.zig");
const scan = scylla.scan;
const source_calls = @import("source_calls.zig");
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const writes = @import("writes.zig");
const Context = @import("../context.zig");
const Front = scylla.Front;
const Function = scylla.Calls.Function;
const Imports = @import("../../linter.zig").Imports;
const JavascriptKind = scylla.javascript.Kind;
const Language = scylla.Language;
const PythonImport = scylla.python.Import;
const Readers = @import("readers.zig").Readers;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Site = writes.Site;
const Span = scylla.Span;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;

const FunctionBound = struct {
    context: *const Context,
    offset: u32,

    fn before(bound: FunctionBound, position: u32) bool {
        assert(position < bound.context.front.node_count());

        return bound.context.view(position).span().offset < bound.offset;
    }
};

const Memo = struct {
    modules: Modules,
    readers: Readers,
    remote_readers: ZigMemo,
    writers: ZigMemo,

    const pending: Memo = .{
        .modules = .pending,
        .readers = .empty,
        .remote_readers = .empty,
        .writers = .empty,
    };
};

const Modules = struct {
    count: u32,
    names: [module_count_max][]const u8,
    state: State,

    const State = enum { listed, overflowed, pending };
    const pending: Modules = .{ .count = 0, .names = undefined, .state = .pending };

    fn includes(modules: *Modules, context: *const Context, name: []const u8) bool {
        assert(name.len > 0);
        assert(context.front.language == .python);

        if (modules.state == .pending) modules.list(context);

        assert(modules.state != .pending);
        assert(modules.count <= module_count_max);

        for (modules.names[0..modules.count]) |listed| {
            if (std.mem.eql(u8, listed, name)) return true;
        }

        return false;
    }

    fn list(modules: *Modules, context: *const Context) void {
        assert(modules.state == .pending);
        assert(modules.count == 0);
        assert(context.front.language == .python);

        modules.state = .listed;

        for (context.front.nodes_of(.import)) |position| {
            const held = switch (context.view(position)) {
                .python => |view| view.as_import() orelse continue,
                .go, .javascript, .odin, .rust, .zig => unreachable,
            };

            if (!modules.record_import(context, held)) return;
        }
    }

    fn push(modules: *Modules, name: []const u8) bool {
        assert(name.len > 0);
        assert(modules.count <= module_count_max);

        if (modules.count == module_count_max) {
            modules.state = .overflowed;

            return false;
        }

        modules.names[modules.count] = name;
        modules.count += 1;

        return true;
    }

    fn record_import(modules: *Modules, context: *const Context, import_node: PythonImport) bool {
        assert(context.front.language == .python);
        assert(modules.count <= module_count_max);
        assert(import_node.view.index() < context.front.node_count());

        if (import_node.view.kind() == .import) {
            var aliases = import_node.aliases();

            for (0..aliases.remaining) |_| {
                const alias = aliases.next() orelse break;
                const bound = alias.asname_token() orelse alias.view.token_first(.identifier) orelse
                    continue;

                if (!modules.push(context.front_text(bound))) return false;
            }

            return true;
        }

        var segments: [module_segment_count_max][]const u8 = undefined;
        const segment_count = python_import_segments(context, import_node, &segments);
        const level = import_node.level();
        var aliases = import_node.aliases();

        for (0..aliases.remaining) |_| {
            const alias = aliases.next() orelse break;
            const original_token = alias.view.token_first(.identifier) orelse continue;
            const bound_token = alias.asname_token() orelse original_token;
            const original = context.front_text(original_token);

            const binds = from_import_binds_a_module(context, &.{
                .level = level,
                .name = original,
                .segments = segments[0..segment_count],
            });

            if (!binds) continue;
            if (!modules.push(context.front_text(bound_token))) return false;
        }

        return true;
    }
};

const MutatingCall = struct {
    name: []const u8,
    span: Span,
};

const NameText = TextType(name_bytes_max);
const PathText = TextType(path_bytes_max);

const PythonImportKind = enum {
    module,
    object,
    unknown,
};

const PythonImportQuery = struct {
    level: u32,
    name: []const u8,
    segments: []const []const u8,
};

const PythonObject = struct {
    module: []const u8,
    name: []const u8,
};

const RemoteHeld = struct {
    front: *const Front,
    from: PathText,
    local: bool,
    path: []const u8,
    source: []const u8,
    specifier: PathText,

    fn span_text(held: *const RemoteHeld, span: Span) []const u8 {
        assert(span.end() <= held.source.len);
        assert(span.offset <= span.end());

        return held.source[span.offset..span.end()];
    }

    fn text_of(held: *const RemoteHeld, token: Token) []const u8 {
        assert(token.end() <= held.source.len);
        assert(token.length > 0);

        return held.source[token.offset..token.end()];
    }

    fn token_text(held: *const RemoteHeld, position: u32) []const u8 {
        const tokens = held.front.tokens();

        assert(position < tokens.len);

        return held.text_of(tokens[position]);
    }
};

const RemoteAdvance = union(enum) {
    advanced,
    hop: RemoteItem,
    stopped,
};

const RemoteItem = struct {
    depth: u32,
    from: PathText,
    node: ?u32,
    scope: u32,
    specifier: PathText,
    symbol: NameText,

    fn shares_file(options: struct { item: *const RemoteItem, other: *const RemoteItem }) bool {
        assert(options.item.depth <= remote_depth_max);
        assert(options.other.depth <= remote_depth_max);

        if (!std.mem.eql(u8, options.item.from.slice(), options.other.from.slice())) return false;
        return std.mem.eql(u8, options.item.specifier.slice(), options.other.specifier.slice());
    }
};

const RemoteResolved = struct {
    fn_node: u32,
    held: RemoteHeld,
};

const RemoteStep = union(enum) {
    found: u32,
    hop: RemoteItem,
    missing,
};

const RemoteVisited = struct {
    node: u32,
    path_hash: u64,
};

const RemoteWalk = struct {
    context: *const Context,
    count: u32,
    imports: *Imports,
    items: [remote_item_count_max]RemoteItem,
    visited: [remote_item_count_max]RemoteVisited,
    visited_count: u32,

    fn init(context: *const Context, imports: *Imports) RemoteWalk {
        assert(context.front.language == .zig);
        assert(context.path.len > 0);

        return .{
            .context = context,
            .count = 0,
            .imports = imports,
            .items = undefined,
            .visited = undefined,
            .visited_count = 0,
        };
    }

    fn starting_at(
        context: *const Context,
        imports: *Imports,
        first: *const RemoteItem,
    ) RemoteWalk {
        assert(first.depth == 0);

        var walk: RemoteWalk = .init(context, imports);
        const pushed = walk.push(first);

        assert(pushed);

        return walk;
    }

    fn local(walk: *const RemoteWalk) RemoteHeld {
        const context = walk.context;

        assert(context.front.language == .zig);
        assert(context.source.len <= std.math.maxInt(u32));

        return .{
            .front = context.front,
            .from = .empty,
            .local = true,
            .path = context.path,
            .source = context.source,
            .specifier = .empty,
        };
    }

    fn mark_visited(walk: *RemoteWalk, file_path: []const u8, node: u32) VisitState {
        assert(file_path.len > 0);
        assert(node < std.math.maxInt(u32));
        assert(walk.visited_count <= remote_item_count_max);

        const path_hash = std.hash.Fnv1a_64.hash(file_path);

        for (walk.visited[0..walk.visited_count]) |entry| {
            if (entry.node != node) continue;
            if (entry.path_hash == path_hash) return .seen;
        }

        if (walk.visited_count == remote_item_count_max) return .full;

        walk.visited[walk.visited_count] = .{ .node = node, .path_hash = path_hash };
        walk.visited_count += 1;

        return .fresh;
    }

    fn open_held(
        walk: *RemoteWalk,
        options: *const struct {
            from: []const u8,
            specifier: []const u8,
        },
    ) ?RemoteHeld {
        const from = options.from;
        const specifier = options.specifier;

        assert(specifier.len <= path_bytes_max);
        assert(from.len <= path_bytes_max);

        if (from.len == 0) return walk.local();

        const opening: Imports.Opening = .{ .from = from, .specifier = specifier };

        if (walk.imports.is_same_file(&opening, walk.context.path)) {
            walk.imports.consulted = true;

            return walk.local();
        }

        const file = walk.imports.open(&opening) orelse return null;
        const from_copy = PathText.from(from) orelse return null;
        const specifier_copy = PathText.from(specifier) orelse return null;

        return .{
            .front = file.front,
            .from = from_copy,
            .local = false,
            .path = file.path,
            .source = file.source,
            .specifier = specifier_copy,
        };
    }

    fn pop(walk: *RemoteWalk) ?RemoteItem {
        assert(walk.count <= remote_item_count_max);
        assert(walk.visited_count <= remote_item_count_max);

        if (walk.count == 0) return null;

        walk.count -= 1;

        return walk.items[walk.count];
    }

    fn push(walk: *RemoteWalk, item: *const RemoteItem) bool {
        assert(walk.count <= remote_item_count_max);
        assert(item.depth <= remote_depth_max);

        if (walk.count == remote_item_count_max) return false;

        walk.items[walk.count] = item.*;
        walk.count += 1;

        return true;
    }
};

const VisitState = enum {
    fresh,
    full,
    seen,
};

const WriterEntry = struct {
    function: *const Function,
    globals_only: bool,
};

const WriterWalk = struct {
    count: u32,
    entries: [writer_walk_count_max]WriterEntry,

    fn starting_at(function: *const Function, globals_only: bool) WriterWalk {
        assert(function.node < std.math.maxInt(u32));

        var walk: WriterWalk = .{ .count = 0, .entries = undefined };
        const added = walk.add(function, globals_only);

        assert(added);

        return walk;
    }

    fn add(walk: *WriterWalk, function: *const Function, globals_only: bool) bool {
        assert(walk.count <= writer_walk_count_max);
        assert(function.node < std.math.maxInt(u32));

        for (walk.entries[0..walk.count]) |held| {
            if (held.function != function) continue;
            if (!held.globals_only) return true;
            if (globals_only) return true;
        }

        if (walk.count == writer_walk_count_max) return false;

        walk.entries[walk.count] = .{ .function = function, .globals_only = globals_only };
        walk.count += 1;

        return true;
    }
};

const ZigMemo = struct {
    count: u32,
    entries: [zig_memo_count_max]Entry,

    const Entry = struct {
        flag: bool,
        node: u32,
        result: bool,
    };

    const empty: ZigMemo = .{ .count = 0, .entries = undefined };

    fn get(
        memo: *const ZigMemo,
        options: struct {
            flag: bool,
            limit: u32,
            node: u32,
        },
    ) ?bool {
        assert(options.node < options.limit);
        assert(options.limit > 0);

        for (memo.entries[0..@min(memo.count, zig_memo_count_max)]) |entry| {
            if (entry.node != options.node) continue;
            if (entry.flag == options.flag) return entry.result;
        }

        return null;
    }

    fn put(
        memo: *ZigMemo,
        options: struct {
            flag: bool,
            limit: u32,
            node: u32,
            result: bool,
        },
    ) void {
        assert(options.node < options.limit);
        assert(options.limit > 0);

        memo.entries[memo.count % zig_memo_count_max] = .{
            .flag = options.flag,
            .node = options.node,
            .result = options.result,
        };

        memo.count +|= 1;
    }
};

fn TextType(comptime capacity: u32) type {
    comptime assert(capacity > 0);

    return struct {
        bytes: [capacity]u8,
        length: u32,

        const Text = @This();
        const empty: Text = .{ .bytes = undefined, .length = 0 };

        fn from(slice_in: []const u8) ?Text {
            assert(capacity > 0);
            assert(slice_in.len <= std.math.maxInt(u32));

            if (slice_in.len > capacity) return null;

            var text: Text = .{ .bytes = undefined, .length = @intCast(slice_in.len) };

            @memcpy(text.bytes[0..slice_in.len], slice_in);

            return text;
        }

        fn joined(
            options: *const struct {
                head: []const u8,
                tail: []const u8,
            },
        ) ?Text {
            const head = options.head;
            const tail = options.tail;

            if (head.len > 0) assert(head[head.len - 1] != '.');
            if (tail.len > 0) assert(tail[0] != '.');

            const separator: usize = @intFromBool(head.len > 0 and tail.len > 0);
            const total = head.len + separator + tail.len;
            if (total > capacity) return null;

            var text: Text = .{ .bytes = undefined, .length = @intCast(total) };

            @memcpy(text.bytes[0..head.len], head);

            if (separator > 0) text.bytes[head.len] = '.';

            @memcpy(text.bytes[head.len + separator ..][0..tail.len], tail);

            assert(text.length == total);
            assert(text.length <= capacity);

            return text;
        }

        fn slice(text: *const Text) []const u8 {
            assert(capacity > 0);
            assert(text.length <= capacity);

            return text.bytes[0..text.length];
        }
    };
}

const Outside = struct {
    arguments: u32,
    given: u32,
    listed: bool,
    receiver: bool,

    fn any(outside: *const Outside) bool {
        assert(outside.given <= outside_argument_count_max);

        return outside.receiver or outside.arguments != 0;
    }

    fn parameters(outside: *const Outside, count: u32) u32 {
        assert(outside.given <= outside_argument_count_max);

        const bound = outside.given + 1 == count;
        if (!bound) return outside.arguments;

        const receiver = @intFromBool(outside.receiver);
        const shifted = (outside.arguments << 1) | receiver;

        assert(shifted & 1 == receiver);

        return shifted;
    }
};

const OutsideFrame = struct {
    fn_view: ?View,
    held: *const RemoteHeld,
    inner: Span,
    parameters: u32,
};

const OutsideWalk = struct {
    marks: [remote_item_count_max]Outside,
    remote: RemoteWalk,

    fn push(walk: *OutsideWalk, item: *const RemoteItem, outside: Outside) bool {
        assert(walk.remote.count <= remote_item_count_max);
        assert(outside.given <= outside_argument_count_max);

        const slot = walk.remote.count;
        if (!walk.remote.push(item)) return false;

        walk.marks[slot] = outside;

        return true;
    }
};

pub const ImportedCalls = struct {
    count: u32,
    entries: [imported_call_count_max]Entry,

    const Entry = struct {
        item: RemoteItem,
        name_token: u32,
        state: State,
        steps_left: u32,
    };

    const State = enum {
        accepted,
        refused,
        waiting,
    };

    pub const empty: ImportedCalls = .{ .count = 0, .entries = undefined };

    pub fn add(
        calls: *ImportedCalls,
        context: *const Context,
        call: View.Call,
        name_token: u32,
    ) void {
        assert(context.front.language == .zig);
        assert(call.view.span().end() <= context.source.len);
        assert(!calls.is_full());

        if (context.imports == null) return;
        if (context.path.len == 0) return;

        const enclosing = call.view.enclosing_function();
        const fn_node: ?u32 = if (enclosing) |view| view.index() else null;
        const held = held_local(context);

        calls.entries[calls.count] = .{
            .item = remote_call_target(&held, fn_node, call, 0) orelse return,
            .name_token = name_token,
            .state = .waiting,
            .steps_left = remote_step_max,
        };

        calls.count += 1;
    }

    pub fn add_accepted(calls: *ImportedCalls, name_token: u32) void {
        assert(!calls.is_full());
        assert(name_token < std.math.maxInt(u32));

        calls.entries[calls.count].name_token = name_token;
        calls.entries[calls.count].state = .accepted;
        calls.count += 1;
    }

    pub fn accepted_at(calls: *const ImportedCalls, position: u32) ?u32 {
        assert(position < calls.count);
        assert(calls.count <= calls.entries.len);

        const entry = &calls.entries[position];

        return switch (entry.state) {
            .accepted => entry.name_token,
            .refused => null,
            .waiting => unreachable,
        };
    }

    pub fn is_full(calls: *const ImportedCalls) bool {
        assert(calls.count <= calls.entries.len);

        return calls.count == calls.entries.len;
    }

    pub fn resolve(
        calls: *ImportedCalls,
        context: *const Context,
        comptime is_accepted: fn (View) bool,
    ) void {
        assert(context.front.language == .zig);
        assert(calls.count <= calls.entries.len);

        for (0..calls.count * remote_step_max + 1) |_| {
            const lead = for (calls.entries[0..calls.count]) |*entry| {
                if (entry.state == .waiting) break entry.item;
            } else break;

            var walk: RemoteWalk = .init(context, context.imports.?);

            const opened = walk.open_held(&.{
                .from = lead.from.slice(),
                .specifier = lead.specifier.slice(),
            });

            for (calls.entries[0..calls.count]) |*entry| {
                if (entry.state != .waiting) continue;
                if (!RemoteItem.shares_file(.{ .item = &entry.item, .other = &lead })) continue;

                if (opened) |*held| {
                    settle(entry, held, is_accepted);
                } else {
                    entry.state = .refused;
                }
            }
        } else unreachable;
    }

    fn settle(
        entry: *Entry,
        held: *const RemoteHeld,
        comptime is_accepted: fn (View) bool,
    ) void {
        assert(entry.state == .waiting);
        assert(entry.steps_left <= remote_step_max);

        switch (remote_resolve_within(held, &entry.item, &entry.steps_left)) {
            .found => |fn_node| {
                const accepted = !held.local and is_defined(held, fn_node, is_accepted);

                entry.state = if (accepted) .accepted else .refused;
            },
            .hop => |next| entry.item = next,
            .missing => entry.state = .refused,
        }
    }

    fn is_defined(
        held: *const RemoteHeld,
        fn_node: u32,
        comptime is_accepted: fn (View) bool,
    ) bool {
        assert(fn_node < held.front.node_count());
        assert(!held.local);

        const view = held.front.view(fn_node) orelse return false;
        const function = view.as_function() orelse return false;
        if (function.body() == null) return false;
        return is_accepted(view);
    }
};

const RemoteCursor = struct {
    held: *const RemoteHeld,
    lexical: bool,
    path: NameText,
    scope: View,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 5: \"Assertions must always be side-effect free and should " ++
                "be defined as Boolean tests.\"",
        },
    },
    .code = "TS036",
    .default_on = true,
    .description = "An assertion only reads state, because a build that strips assertions must " ++
        "run the same program.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "assert-side-effects",
    .severity = .@"error",
    .summary = "An assertion must not change the program",
    .url = "",
};

const anytype_word = "anytype";
const assembly_word = "asm";
const assert_word = "assert";
const async_word = "async";
const await_word = "await";
const builtin_next = "next";
const builtin_sigil = '@';
const ancestor_count_max: u32 = 256;
const callable_depth_max: u32 = 16;
const computing_namespaces = [_][]const u8{ "ascii", "enums", "math", "mem", "meta", "simd" };
const copy_name = "copy";
const delete_word = "delete";
const empty_call_readers = [_][]const u8{ "insert", "update" };
const expect_word = "expect";
const expectation_prefix = "expect";
const for_word = "for";
const binding_words = [_][]const u8{ "const", "var" };
const capture_bar = "|";
const import_builtin = "@import(";
const iterator_name = "iter";
const leaving_words = [_][]const u8{ "@panic(", "unreachable" };
const manager_names = [_][]const u8{ "_base_manager", "_default_manager", "objects" };
pub const matcher_range_count_max: u32 = 16;
const membership_word = "in";
const module_ancestor_depth_max: u32 = 8;
const module_count_max: u32 = 256;
const module_segment_count_max: u32 = 16;
const imported_call_count_max: u32 = 256;
const name_bytes_max: u32 = 128;
const none_word = "None";
const passed_along_depth_max: u32 = 32;
const outside_argument_count_max: u32 = 16;
const rollback_name = "rollback";
const path_bytes_max: u32 = 512;
const receive_operator = "<-";
const remote_depth_max: u32 = 4;
const remote_item_count_max: u32 = 32;
const remote_step_max: u32 = 16;
const remote_type_count_max: u32 = 16;
const reverse_name = "reverse";
const standard_prefix = "std.";
const strict_word = "strict";
const this_call = "@This()";
const truth_suffixes = [_][]const u8{ "false", "none", "true" };
const unresolved_builtins = [_][]const u8{ "@call", "@wasmMemoryGrow" };
const volatile_word = "volatile";
const writer_walk_count_max: u32 = 64;
const yield_word = "yield";
const zig_extension = ".zig";
const zig_memo_count_max: u32 = 64;

const python_container_mutation_functions = [_][]const u8{
    "heapify",
    "heappop",
    "heappush",
    "heappushpop",
    "heapreplace",
    "insort",
    "insort_left",
    "insort_right",
    "shuffle",
};

const python_extra_mutation_functions = [_][]const u8{
    "betavariate",
    "choice",
    "choices",
    "delattr",
    "expovariate",
    "gammavariate",
    "gauss",
    "getrandbits",
    "heapify",
    "heappop",
    "heappush",
    "heappushpop",
    "heapreplace",
    "insort",
    "insort_left",
    "insort_right",
    "lognormvariate",
    "normalvariate",
    "paretovariate",
    "randbytes",
    "randint",
    "random",
    "randrange",
    "sample",
    "setattr",
    "shuffle",
    "triangular",
    "uniform",
    "vonmisesvariate",
    "weibullvariate",
};

const python_extra_mutation_methods = [_][]const u8{
    "__delattr__",
    "__iadd__",
    "__iand__",
    "__ifloordiv__",
    "__ilshift__",
    "__imatmul__",
    "__imod__",
    "__imul__",
    "__ior__",
    "__ipow__",
    "__irshift__",
    "__isub__",
    "__itruediv__",
    "__ixor__",
    "__next__",
    "__setattr__",
    "appendleft",
    "bulk_create",
    "bulk_update",
    "close",
    "commit",
    "create",
    "decr",
    "delattr",
    "delete",
    "delete_many",
    "difference_update",
    "execute",
    "executemany",
    "executescript",
    "extendleft",
    "fetchall",
    "fetchmany",
    "fetchone",
    "flush",
    "force_login",
    "get_nowait",
    "get_or_create",
    "get_or_set",
    "incr",
    "integers",
    "intersection_update",
    "login",
    "logout",
    "patch",
    "post",
    "put",
    "put_nowait",
    "rand",
    "randn",
    "random_integers",
    "random_sample",
    "read1",
    "readall",
    "readinto",
    "readinto1",
    "readline",
    "readlines",
    "refresh_from_db",
    "release",
    "rollback",
    "rotate",
    "save",
    "seed",
    "seek",
    "set",
    "set_many",
    "setattr",
    "setstate",
    "standard_normal",
    "symmetric_difference_update",
    "touch",
    "truncate",
    "update_or_create",
    "wait",
    "writelines",
};

const python_fresh_constructors = [_][]const u8{
    "bytearray",
    "deque",
    "dict",
    "list",
    "set",
    "sorted",
};

const python_fresh_iterators = [_][]const u8{
    "enumerate",
    "filter",
    "map",
    "reversed",
    "zip",
};

const python_fresh_methods = [_][]const u8{
    "deepcopy",
    "deque",
    "difference",
    "fromkeys",
    "intersection",
    "rsplit",
    "split",
    "splitlines",
    "symmetric_difference",
    "union",
};

const python_non_module_objects = [_]PythonObject{
    .{ .module = "builtins", .name = "bytearray" },
    .{ .module = "builtins", .name = "dict" },
    .{ .module = "builtins", .name = "list" },
    .{ .module = "builtins", .name = "set" },
    .{ .module = "collections", .name = "deque" },
    .{ .module = "django.conf", .name = "settings" },
    .{ .module = "django.core.cache", .name = "cache" },
    .{ .module = "django.db", .name = "connection" },
    .{ .module = "django.db", .name = "connections" },
    .{ .module = "flask", .name = "current_app" },
    .{ .module = "flask", .name = "g" },
    .{ .module = "flask", .name = "request" },
    .{ .module = "flask", .name = "session" },
    .{ .module = "os", .name = "environ" },
    .{ .module = "sys", .name = "modules" },
    .{ .module = "sys", .name = "path" },
    .{ .module = "sys", .name = "stderr" },
    .{ .module = "sys", .name = "stdin" },
    .{ .module = "sys", .name = "stdout" },
};

const standard_writers = [_][]const u8{
    "allocLowerString",
    "allocUpperString",
    "byteSwap",
    "byteSwapAligned",
    "byteSwapAllElements",
    "collapseRepeats",
    "collapseRepeatsLen",
    "concat",
    "concatMaybeSentinel",
    "concatWithSentinel",
    "copySentinel",
    "copySentinelInclusive",
    "join",
    "joinZ",
    "lowerString",
    "printSentinel",
    "replace",
    "replaceOwned",
    "replaceScalar",
    "upperString",
    "writePackedInt",
    "writeVarPackedInt",
};

const synchronous_callers = [_][]const u8{
    "Promise",
    "all",
    "any",
    "every",
    "filter",
    "find",
    "findIndex",
    "findLast",
    "findLastIndex",
    "flatMap",
    "forEach",
    "map",
    "max",
    "min",
    "reduce",
    "reduceRight",
    "replace",
    "replaceAll",
    "some",
    "sort",
    "sorted",
    "toSorted",
};

const synchronous_paths = [_][]const u8{
    "Array.from",
    "JSON.parse",
    "JSON.stringify",
};

fn dotted_head(whole: []const u8) []const u8 {
    assert(whole.len <= name_bytes_max);

    const dot = std.mem.findScalar(u8, whole, '.') orelse return whole;

    assert(dot < whole.len);

    return whole[0..dot];
}

fn dotted_tail(whole: []const u8) []const u8 {
    assert(whole.len <= name_bytes_max);

    const dot = std.mem.findScalar(u8, whole, '.') orelse return "";

    assert(dot < whole.len);

    return whole[dot + 1 ..];
}

pub fn run(context: *const Context, sink: *Sink) void {
    var memo: Memo = .pending;

    for (context.tokens, 0..) |_, index| {
        const position: u32 = @intCast(index);
        if (!asserts_at(context, position)) continue;

        if (is_javascript(context)) {
            var ranges: [matcher_range_count_max]TokenRange = undefined;
            const count = js_assertion_ranges(context, position, &ranges);

            for (ranges[0..count]) |arguments| {
                assert(arguments.start > position);
                assert(arguments.start < arguments.end);

                if (report_a_side_effect(context, sink, &memo, &.{
                    .arguments = arguments,
                    .expectation = is_test_expectation(context, position),
                    .position = position,
                })) break;
            }

            continue;
        }

        const arguments = support.assert_arguments(context, position) orelse continue;

        assert(arguments.start > position);
        assert(arguments.start < arguments.end);

        _ = report_a_side_effect(context, sink, &memo, &.{
            .arguments = arguments,
            .expectation = is_test_expectation(context, position),
            .position = position,
        });
    }
}

fn is_javascript(context: *const Context) bool {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(context.tokens.len <= std.math.maxInt(u32));

    return switch (context.front.language) {
        .javascript, .typescript => true,
        .css, .go, .markup, .odin, .python, .rust, .zig => false,
    };
}

pub fn js_assertion_ranges(
    context: *const Context,
    position: u32,
    out: *[matcher_range_count_max]TokenRange,
) u32 {
    assert(is_javascript(context));
    assert(position < context.tokens.len);

    const tokens = context.tokens;
    const head = context.text(tokens[position]);
    var cursor = context.significant_after(position) orelse return 0;

    if (std.mem.eql(u8, head, assert_word)) {
        cursor = js_skip_assert_members(context, cursor) orelse return 0;
    }

    cursor = js_skip_type_arguments(context, cursor) orelse return 0;
    if (!tokens[cursor].is_punctuation(.paren_open)) return 0;

    const group = context.pairs.arguments_of(cursor) orelse return 0;

    out[0] = .{ .end = group.last + 1, .start = cursor };

    var count: u32 = 1;

    if (!std.mem.eql(u8, head, expect_word)) return count;

    var after = context.significant_after(group.last) orelse return count;

    for (0..matcher_range_count_max) |_| {
        if (!tokens[after].is_punctuation(.dot)) break;

        const member = context.significant_after(after) orelse break;
        if (!js_is_member_token(tokens[member])) break;

        const next = context.significant_after(member) orelse break;
        const call_open = js_skip_type_arguments(context, next) orelse break;

        if (tokens[call_open].is_punctuation(.paren_open)) {
            const matcher = context.pairs.arguments_of(call_open) orelse break;

            if (count < matcher_range_count_max) {
                out[count] = .{ .end = matcher.last + 1, .start = call_open };
                count += 1;
            }

            after = context.significant_after(matcher.last) orelse break;

            continue;
        }

        if (tokens[call_open].is_punctuation(.dot)) {
            after = call_open;

            continue;
        }

        break;
    }

    assert(count <= matcher_range_count_max);

    return count;
}

fn js_skip_assert_members(context: *const Context, start: u32) ?u32 {
    assert(is_javascript(context));
    assert(start < context.tokens.len);

    const tokens = context.tokens;
    var cursor = start;

    for (0..2) |step| {
        if (!tokens[cursor].is_punctuation(.dot)) return cursor;

        const member = context.significant_after(cursor) orelse return null;
        if (tokens[member].kind != .identifier) return null;

        const after = context.significant_after(member) orelse return null;

        if (step == 0) {
            if (std.mem.eql(u8, context.text(tokens[member]), strict_word)) {
                cursor = after;

                continue;
            }
        }

        return after;
    }

    return cursor;
}

fn js_skip_type_arguments(context: *const Context, start: u32) ?u32 {
    assert(is_javascript(context));
    assert(start < context.tokens.len);

    const tokens = context.tokens;
    if (!tokens[start].is_punctuation(.less)) return start;
    if (!std.mem.eql(u8, context.text(tokens[start]), "<")) return start;

    var angle_depth: u32 = 1;
    var group_depth: u32 = 0;

    for (start + 1..tokens.len) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];
        const kind = token.exact_kind(JavascriptKind);

        if (token.opens_a_group_or_block()) {
            group_depth += 1;

            continue;
        }

        if (js_closes_group_or_block(token)) {
            group_depth -|= 1;

            continue;
        }

        if (group_depth > 0) continue;

        if (kind == .less) {
            angle_depth += 1;

            continue;
        }

        if (js_closing_angle_count(kind)) |closings| {
            angle_depth -|= closings;

            if (angle_depth == 0) return context.significant_after(index);
        }
    }

    return null;
}

fn asserts_at(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    assert(token.end() <= context.source.len);

    if (token.is_keyword(.assert)) return true;
    if (token.kind != .identifier) return false;
    if (index + 1 == context.tokens.len) return false;
    if (!context.tokens[index + 1].is_punctuation(.paren_open)) return false;
    return context.calls_an_expectation_alias(index);
}

fn consequence_of(context: *const Context, index: u32) []const u8 {
    assert(index < context.tokens.len);
    assert(context.tokens[index].end() <= context.source.len);

    const reads = "; an assertion only reads";
    if (!survives_a_release(context, index)) return reads;
    return reads ++ ", and this one runs in release builds too";
}

fn survives_a_release(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(token.end() <= context.source.len);
    assert(token.is_keyword(.assert) or token.kind == .identifier);
    assert(text.len > 0);

    return switch (context.front.language) {
        .rust => rust_survives: {
            if (std.mem.startsWith(u8, text, "debug_assert")) break :rust_survives false;
            break :rust_survives !release_guards.strips_from_release(context, index);
        },
        .zig => zig_survives: {
            const target = context.expectation_alias_target(index) orelse text;

            break :zig_survives std.mem.eql(u8, target, assert_word) or
                std.mem.eql(u8, target, "unreachable");
        },
        .odin => odin_writers.always_runs(text),
        else => false,
    };
}

fn is_go_expectation(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .go);
    assert(index < tokens.len);

    if (index > 0) {
        if (tokens[index - 1].is_punctuation(.dot)) return true;
    }

    if (index + 1 == tokens.len) return false;
    return tokens[index + 1].is_punctuation(.dot);
}

fn is_test_expectation(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    assert(token.end() <= context.source.len);

    const text = context.text(token);

    return switch (context.front.language) {
        .go => is_go_expectation(context, index),
        .javascript, .typescript => std.mem.eql(u8, text, expect_word),
        .odin => std.mem.startsWith(u8, text, expectation_prefix),
        .python => token.kind != .keyword or !std.mem.eql(u8, text, assert_word),
        .zig => is_zig_expectation(context, index),
        .css, .markup, .rust => false,
    };
}

fn is_zig_expectation(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    assert(token.end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const name = context.expectation_alias_target(index) orelse context.text(token);

    assert(token.is_keyword(.assert) or token.kind == .identifier);
    assert(name.len > 0);

    return std.mem.startsWith(u8, name, expectation_prefix);
}

fn report_a_side_effect(
    context: *const Context,
    sink: *Sink,
    memo: *Memo,
    options: *const struct {
        arguments: TokenRange,
        expectation: bool,
        position: u32,
    },
) bool {
    assert(options.position < options.arguments.start);
    assert(options.arguments.start <= options.arguments.end);

    const open = options.arguments.start;
    const close = options.arguments.end;
    const tokens = context.tokens;
    const nested = nests_a_function(context, options.arguments);

    assert(open < close);
    assert(close <= tokens.len);

    var inner_end: u32 = open;

    for (open..close) |offset| {
        const site: Site = .{ .arguments = options.arguments, .index = @intCast(offset) };
        if (site.index < inner_end) continue;

        if (skip_end(context, site.index)) |end| {
            assert(end > site.index);

            inner_end = end;

            continue;
        }

        if (nested) {
            if (runs_later(context, .{ .index = site.index, .open = open })) continue;
        }

        if (suspension_at(context, site) orelse write_span_at(context, site)) |span| {
            sink.report_formatted(span, "the assertion changes state{s}", .{
                consequence_of(context, options.position),
            });

            return true;
        }

        const found = mutating_call_at(context, memo, .{
            .close = close,
            .expectation = options.expectation,
            .site = site,
        }) orelse continue;

        sink.report_formatted(found.span, "the assertion calls {s}, which changes state{s}", .{
            scan.utf8_or(&.{ .bytes = found.name, .fallback = "the name" }),
            consequence_of(context, options.position),
        });

        return true;
    }

    return false;
}

fn mutating_call_at(
    context: *const Context,
    memo: *Memo,
    options: struct { close: u32, expectation: bool, site: Site },
) ?MutatingCall {
    assert(options.site.index < context.tokens.len);
    assert(options.close <= context.tokens.len);

    if (is_javascript(context)) {
        return js_mutating_call(context, .{
            .expectation = options.expectation,
            .site = options.site,
        });
    }

    const name = mutates(context, memo, .{
        .expectation = options.expectation,
        .site = options.site,
    }) orelse return null;

    const first = context.pairs.receiver_start(options.site.index);
    const group = context.pairs.arguments_of(options.site.index + 1);
    const last = if (group) |held| held.last + 1 else options.site.index + 1;

    const span = stream.span_of_range(context.tokens, .{
        .start = first,
        .until = @min(last, options.close),
    });

    assert(first <= options.site.index);
    assert(last > options.site.index);

    return .{ .name = name, .span = span };
}

fn suspension_at(context: *const Context, site: Site) ?Span {
    assert(site.arguments.start <= site.index);
    assert(site.index < site.arguments.end);

    if (!suspends(context, site.index)) return null;

    if (site.index > site.arguments.start) {
        if (context.tokens[site.index - 1].is_punctuation(.dot)) {
            return postfix_span(context, site);
        }
    }

    return writes.node_span(context, site);
}

fn suspends(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);

    assert(text.len == token.length);

    if (std.mem.eql(u8, text, receive_operator)) {
        if (context.conventions.channel_word.len == 0) return false;

        const owner = writes.owner_at(context, token.offset) orelse return true;

        return owner.category() != .type;
    }

    if (std.mem.eql(u8, text, async_word)) {
        if (context.front.language != .python) return false;
        if (token.kind != .keyword) return false;

        const next = context.significant_after(index) orelse return false;
        const follower = context.tokens[next];

        assert(next > index);

        if (!follower.is_keyword(.loop)) return false;
        if (!std.mem.eql(u8, context.text(follower), for_word)) return false;
        return !python_waits_in_a_generator(context, token.offset);
    }

    if (is_javascript(context)) {
        if (token.kind == .keyword) {
            if (std.mem.eql(u8, text, yield_word)) {
                const owner = writes.owner_at(context, token.offset) orelse return false;
                if (owner != .javascript) return false;
                return owner.javascript.kind() == .yield_expression;
            }
        }
    }

    if (!std.mem.eql(u8, text, await_word)) return false;

    if (context.front.language == .python) {
        if (python_waits_in_a_generator(context, token.offset)) return false;
    }

    return support.suspends_at(context, index);
}

fn python_waits_in_a_generator(context: *const Context, offset: u32) bool {
    assert(context.front.language == .python);
    assert(offset < context.source.len);

    var current = writes.owner_at(context, offset) orelse return false;

    for (0..ancestor_count_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.python.kind()) {
            .assert, .async_function_def, .function_def => return false,
            .generator_exp => {
                const first = parent.python.child_at(1) orelse return true;
                if (first.node != current.index()) return true;

                const source = first.child_at(1) orelse return true;
                const span = source.span();
                if (offset < span.offset) return true;
                if (offset >= span.end()) return true;
            },
            else => {},
        }

        current = parent;
    }

    return false;
}

fn postfix_span(context: *const Context, site: Site) Span {
    assert(site.arguments.start <= site.index);
    assert(site.index < site.arguments.end);

    const tokens = context.tokens;
    const first = @max(context.pairs.receiver_start(site.index), site.arguments.start);
    var last = site.index + 1;

    assert(first <= site.index);

    if (last < site.arguments.end) {
        if (tokens[last].is_punctuation(.paren_open)) {
            if (context.pairs.partner_of(last)) |close| last = close + 1;
        }
    }

    return stream.span_of_range(tokens, .{
        .start = first,
        .until = @min(last, site.arguments.end),
    });
}

fn skip_end(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    if (asserts_at(context, index)) {
        if (is_javascript(context)) {
            var ranges: [matcher_range_count_max]TokenRange = undefined;
            const count = js_assertion_ranges(context, index, &ranges);

            if (count > 0) {
                const last = ranges[count - 1];

                assert(last.end > index);

                return last.end;
            }
        } else if (support.assert_arguments(context, index)) |inner| {
            assert(inner.start > index);

            return inner.end;
        } else {}
    }

    if (context.tokens[index].kind != .block_start) return null;
    return leaving_block_end(context, index);
}

fn leaving_block_end(context: *const Context, open: u32) ?u32 {
    assert(open < context.tokens.len);
    assert(context.tokens[open].kind == .block_start);

    const offset = context.tokens[open].offset;
    const block = context.view_at(.block, offset) orelse return null;
    if (block.span().offset != offset) return null;

    const parent = block.parent() orelse return null;

    for (Context.callable_categories) |category| {
        if (parent.category() == category) return null;
    }

    const last = block.children().last() orelse return null;
    if (!leaves_the_function(context, last)) return null;

    const close = context.pairs.partner_of(open) orelse return null;

    assert(close > open);

    return close + 1;
}

fn leaves_the_function(context: *const Context, statement: View) bool {
    assert(statement.span().end() <= context.source.len);

    if (statement.category() == .@"return") return true;

    const text = context.span_text(statement.span());

    for (leaving_words) |word| {
        if (std.mem.startsWith(u8, text, word)) return true;
    }

    return false;
}

fn nests_a_function(context: *const Context, arguments: TokenRange) bool {
    assert(arguments.start <= arguments.end);

    const opened = context.tokens[arguments.start].offset;
    const closed = context.tokens[arguments.end - 1].end();

    assert(arguments.start < arguments.end);
    assert(opened < closed);

    for (Context.callable_categories) |category| {
        const positions = context.front.nodes_of(category);
        const bound: FunctionBound = .{ .context = context, .offset = opened };
        const first = std.sort.partitionPoint(u32, positions, bound, FunctionBound.before);

        assert(first <= positions.len);

        if (first == positions.len) continue;
        if (context.view(positions[first]).span().offset < closed) return true;
    }

    return false;
}

fn runs_later(context: *const Context, options: struct { index: u32, open: u32 }) bool {
    assert(options.index < context.tokens.len);
    assert(options.open < context.tokens.len);

    const opened = context.tokens[options.open].offset;
    const offset = context.tokens[options.index].offset;
    var current = context.function_at(offset) orelse return false;

    assert(options.open <= options.index);

    for (0..callable_depth_max) |_| {
        assert(current.as_function() != null);

        if (current.span().offset <= opened) return false;

        if (!evaluates_at_definition(context, current, offset)) {
            if (passed_along(context, current)) return true;
        }

        current = current.enclosing_function() orelse return false;
    }

    return false;
}

fn evaluates_at_definition(context: *const Context, current: View, offset: u32) bool {
    assert(current.as_function() != null);
    assert(offset <= context.source.len);

    if (!current.signature_covers(offset)) return false;
    if (!is_javascript(context)) return true;

    const function = current.as_function() orelse return true;
    const parameters = function.parameters_span() orelse return true;

    return !parameters.contains(offset);
}

fn passed_along(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);
    assert(function.as_function() != null);

    var current = function;
    const limit: u32 = if (is_javascript(context)) passed_along_depth_max else 4;

    for (0..limit) |_| {
        const enclosing = current.parent() orelse return false;

        assert(enclosing.index() < current.index());

        if (enclosing.category() == .call) {
            const start = function.span().offset;
            const callee = enclosing.child_first() orelse return false;
            const span = callee.span();

            if (span.offset <= start) {
                if (start < span.end()) return false;
            }

            return !runs_its_argument(context, callee);
        }

        if (is_javascript(context)) {
            if (!js_wrapper_transparent(enclosing)) return false;
        } else {
            if (enclosing.category() != .expression) return false;
        }

        current = enclosing;
    }

    return false;
}

fn js_wrapper_transparent(enclosing: View) bool {
    assert(enclosing == .javascript);
    assert(enclosing.index() < enclosing.node_count());

    return switch (enclosing.javascript.kind()) {
        .arguments,
        .array,
        .as_expression,
        .binary_expression,
        .class,
        .non_null_expression,
        .object,
        .pair,
        .parenthesized_expression,
        .satisfies_expression,
        .sequence_expression,
        .spread_element,
        .ternary_expression,
        .type_assertion,
        => true,
        .class_body => found: {
            const owner = enclosing.parent() orelse break :found false;

            break :found owner.javascript.kind() == .class;
        },
        else => false,
    };
}

pub fn runs_its_argument(context: *const Context, callee: View) bool {
    assert(callee.span().end() <= context.source.len);

    const text = scan.trim_ascii(callee.text(context.source));
    if (scan.word_in(&synchronous_paths, text)) return true;

    const dot = std.mem.findScalarLast(u8, text, '.');
    const method = scan.trim_ascii(if (dot) |at| text[at + 1 ..] else text);

    assert(callee.parent() != null);
    assert(method.len <= text.len);

    return scan.word_in(&synchronous_callers, method);
}

fn write_span_at(context: *const Context, site: Site) ?Span {
    assert(site.arguments.start <= site.index);
    assert(site.index < site.arguments.end);

    if (context.front.language == .python) {
        if (python_names_an_argument(context, site.index)) return null;
    }

    if (is_javascript(context)) {
        if (js_delete_span_at(context, site)) |span| return span;
    }

    return writes.span_at(context, site);
}

fn js_delete_span_at(context: *const Context, site: Site) ?Span {
    assert(is_javascript(context));
    assert(site.index < site.arguments.end);

    const token = context.tokens[site.index];
    if (token.kind != .keyword) return null;
    if (token.exact_kind(JavascriptKind) != .delete_keyword) return null;
    if (!std.mem.eql(u8, context.text(token), delete_word)) return null;

    const owner = writes.owner_at(context, token.offset) orelse return null;
    if (owner != .javascript) return null;
    if (owner.javascript.kind() != .unary_expression) return null;

    if (context.significant_after(site.index)) |target| {
        if (target < site.arguments.end) {
            if (js_target_owns_local_value(context, site.arguments, target)) return null;
        }
    }

    return writes.node_span(context, site);
}

fn js_mutating_call(
    context: *const Context,
    options: struct { expectation: bool, site: Site },
) ?MutatingCall {
    const site = options.site;

    assert(is_javascript(context));
    assert(site.index < site.arguments.end);

    const token = context.tokens[site.index];
    if (!js_is_call_name_token(token)) return null;

    const call = js_call_named_at(context, site.index) orelse return null;
    if (call.view.javascript.kind() != .call_expression) return null;

    const name = js_call_name_text(context, call) orelse return null;

    const judgement = source_calls.judgement_of(context, &.{
        .arguments = site.arguments,
        .call = call,
    });

    const is_judged = judgement == .changes and !options.expectation;

    if (judgement == .keeps) return null;

    if (!is_judged) {
        const listed = is_mutating_name(context, name) or
            checks.js_contextual_mutation(context, call, name);

        if (!listed) return null;
        if (js_changes_its_own(context, call, site)) return null;
    }

    const span = call.view.span();
    const limit = context.tokens[site.arguments.end - 1].end();
    const end = @min(span.end(), limit);

    assert(span.offset <= end);

    return .{ .name = name, .span = .{ .length = end - span.offset, .offset = span.offset } };
}

fn js_changes_its_own(context: *const Context, call: View.Call, site: Site) bool {
    assert(is_javascript(context));
    assert(call.view.index() < context.front.node_count());
    assert(site.index < site.arguments.end);

    const name = js_call_name_text(context, call) orelse return false;
    if (checks.js_mutates_a_fresh_value(context, call, name)) return true;

    if (context.tokens[site.index].kind == .identifier) {
        if (writes.changes_a_local(context, site)) return true;
    }

    return js_call_receiver_is_local(context, call, site.arguments);
}

fn js_call_named_at(context: *const Context, index: u32) ?View.Call {
    assert(is_javascript(context));
    assert(index < context.tokens.len);

    const offset = context.tokens[index].offset;
    var current = writes.owner_at(context, offset) orelse return null;

    for (0..6) |_| {
        if (current.as_call()) |call| {
            const name_position = js_call_name_token(call) orelse return null;
            if (context.front_token(name_position).offset == offset) return call;
            return null;
        }

        current = current.parent() orelse return null;
    }

    return null;
}

fn js_call_name_token(call: View.Call) ?u32 {
    assert(call.view == .javascript);
    assert(call.view.index() < call.view.node_count());

    if (call.name_token()) |position| return position;
    return js_optional_subscript_name(call.view.javascript);
}

pub fn js_call_name_text(context: *const Context, call: View.Call) ?[]const u8 {
    assert(call.view == .javascript);
    assert(context.source.len <= std.math.maxInt(u32));

    if (call.name_text(context.source)) |text| return text;

    const position = js_optional_subscript_name(call.view.javascript) orelse return null;
    const raw = context.front_text(position);

    const quoted = raw.len >= 2 and
        (raw[0] == '\'' or raw[0] == '"') and
        raw[raw.len - 1] == raw[0];

    if (quoted) {
        return raw[1 .. raw.len - 1];
    }

    return if (raw.len > 0) raw else null;
}

pub fn js_call_receiver(call: View.Call) ?View {
    assert(call.view == .javascript);
    assert(call.view.index() < call.view.node_count());

    if (call.receiver()) |receiver| return receiver;

    const raw_callee = call.callee() orelse return null;
    if (raw_callee != .javascript) return null;

    const callee = js_unwrap_expression(raw_callee.javascript);
    if (callee.kind() != .subscript_expression) return null;

    const object = callee.child_first() orelse return null;

    return .{ .javascript = object };
}

fn js_unwrap_expression(initial: scylla.javascript.View) scylla.javascript.View {
    assert(initial.index() < initial.node_count());
    assert(initial.tokens.len == initial.raw.len);

    var current = initial;

    for (0..callable_depth_max) |_| {
        const inner = switch (current.kind()) {
            .as_expression,
            .instantiation_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current.child_first() orelse return current,
            .type_assertion => current.child_at(1) orelse return current,
            else => return current,
        };

        current = inner;
    }

    return current;
}

fn js_optional_subscript_name(held: scylla.javascript.View) ?u32 {
    assert(held.index() < held.node_count());
    assert(held.tokens.len == held.raw.len);

    const call = held.as_call() orelse return null;
    const raw_callee = call.callee() orelse return null;
    const callee = js_unwrap_expression(raw_callee);
    if (callee.kind() != .subscript_expression) return null;

    var children = callee.children();
    _ = children.next() orelse return null;

    var saw_chain = false;
    var raw_index: ?scylla.javascript.View = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        if (child.kind() == .optional_chain) {
            saw_chain = true;

            continue;
        }

        if (saw_chain) {
            raw_index = child;

            break;
        }
    }

    const index = js_unwrap_expression(raw_index orelse return null);

    if (index.kind() == .string_node) {
        var positions = index.positions();
        const position = positions.next() orelse return null;
        if (index.tokens[position].length <= 2) return null;
        return position;
    }

    if (index.kind() == .template_string) {
        if (index.child_first_of(.template_substitution) != null) return null;

        var positions = index.positions();

        for (0..index.raw.len + 1) |_| {
            const position = positions.next() orelse return null;
            if (index.raw[position] != .template_chars) continue;
            if (index.tokens[position].length == 0) return null;
            return position;
        }
    }

    return null;
}

fn js_call_receiver_is_local(context: *const Context, call: View.Call, arguments: TokenRange) bool {
    assert(is_javascript(context));
    assert(arguments.start < arguments.end);
    assert(call.view.span().end() <= context.source.len);

    const receiver = js_call_receiver(call) orelse return false;
    if (receiver != .javascript) return false;
    if (receiver.javascript.kind() != .identifier_node) return false;

    const target = context.lexer_index_at(receiver.span().offset) orelse return false;
    if (target < arguments.start) return false;
    if (target >= arguments.end) return false;

    return js_target_owns_local_value(context, arguments, target);
}

fn js_target_owns_local_value(context: *const Context, arguments: TokenRange, target: u32) bool {
    assert(is_javascript(context));
    assert(target < context.tokens.len);

    if (context.tokens[target].kind != .identifier) return false;
    if (!writes.is_local(context, .{ .arguments = arguments, .index = target })) return false;

    const value = writes.value_of(context, context.tokens[target].span()) orelse return false;
    if (value != .javascript) return false;

    return switch (value.javascript.kind()) {
        .array, .new_expression, .object => true,
        else => false,
    };
}

fn js_is_member_token(token: Token) bool {
    assert(token.offset <= std.math.maxInt(u32));
    assert(token.length <= std.math.maxInt(u32));

    return switch (token.kind) {
        .identifier, .keyword => true,
        else => false,
    };
}

fn js_is_call_name_token(token: Token) bool {
    assert(token.offset <= std.math.maxInt(u32));
    assert(token.length <= std.math.maxInt(u32));

    return switch (token.kind) {
        .identifier, .keyword, .string => true,
        else => false,
    };
}

fn js_closes_group_or_block(token: Token) bool {
    assert(token.offset <= std.math.maxInt(u32));
    assert(token.length <= std.math.maxInt(u32));

    if (token.closes_a_group()) return true;
    return token.kind == .block_end;
}

fn js_closing_angle_count(kind: ?JavascriptKind) ?u32 {
    const held = kind orelse return null;

    assert(@backingInt(held) <= std.math.maxInt(u16));

    return switch (held) {
        .greater => 1,
        .greater_greater => 2,
        .greater_greater_greater => 3,
        else => null,
    };
}

fn python_names_an_argument(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .python);
    assert(index < tokens.len);

    if (!tokens[index].is_punctuation(.assign)) return false;

    const name = context.significant_before(index) orelse return false;
    if (tokens[name].kind != .identifier) return false;

    const before = context.significant_before(name) orelse return false;
    const token = tokens[before];
    if (token.is_punctuation(.paren_open)) return true;
    if (token.is_punctuation(.comma)) return true;
    return token.is_keyword(.lambda);
}

fn mutates(
    context: *const Context,
    memo: *Memo,
    options: struct { expectation: bool, site: Site },
) ?[]const u8 {
    assert(options.site.index < context.tokens.len);

    const index = options.site.index;
    const tokens = context.tokens;

    if (tokens[index].kind != .identifier) return null;
    if (index + 1 >= tokens.len) return null;
    if (!tokens[index + 1].is_punctuation(.paren_open)) return null;

    if (context.front.language == .rust) {
        if (rust_skips_call(context, options.site)) return null;
    }

    const name = context.text(tokens[index]);

    assert(name.len > 0);

    switch (judgement_at(context, options.site)) {
        .changes => if (!options.expectation) return name,
        .keeps => return null,
        .unknown => {},
    }

    if (!changes_by_name(context, index, name)) {
        if (options.expectation) return null;

        if (context.front.language == .rust) {
            if (rust_effects.changes_state(context, options.site)) return name;
            return null;
        }

        if (context.front.language == .zig) {
            if (zig_local_function_writes(context, memo, options.site)) return name;
            if (zig_imported_site_writes(context, options.site)) return name;
            return null;
        }

        return null;
    }

    if (calls_a_function_of_the_file(context, index, name)) return null;
    if (calls_a_module_function(context, &memo.modules, index, name)) return null;
    if (mutates_a_fresh_value(context, &memo.modules, index)) return null;
    if (reverses_a_copy(context, index)) return null;
    if (arity_rules_out_a_mutation(context, index)) return null;
    if (memo.readers.includes(context, index)) return null;
    if (zig_reads_with_imports(context, memo, index)) return null;

    if (context.front.language == .rust) {
        if (rust_effects.keeps_state(context, options.site)) return null;
    }

    if (writes.changes_a_local(context, options.site)) return null;

    if (context.front.language == .zig) {
        if (call_at(context, index)) |call| {
            if (zig_receiver_is_local(context, call, options.site.arguments)) return null;
        }
    }

    return name;
}

fn judgement_at(context: *const Context, site: Site) source_calls.Judgement {
    assert(site.index < context.tokens.len);
    assert(site.arguments.start < site.arguments.end);

    switch (context.front.language) {
        .go, .odin, .python => {},
        else => return .unknown,
    }

    const call = checks.call_at_offset(context, site.index) orelse return .unknown;

    return source_calls.judgement_of(context, &.{
        .arguments = site.arguments,
        .call = call,
    });
}

fn changes_by_name(context: *const Context, index: u32, name: []const u8) bool {
    assert(index + 1 < context.tokens.len);
    assert(name.len > 0);

    if (checks.contextual_mutation(context, index, name)) return true;
    if (!is_mutating_name(context, name)) return false;

    switch (context.front.language) {
        .go => {
            const call = call_at(context, index) orelse return true;

            return go_writers.may_write(context, call.view.go, name);
        },
        .python => return !python_rolls_a_value_back(context, index, name),
        .rust => return !rust_value_calls.returns_a_new_value(context, index),
        else => return true,
    }
}

fn python_rolls_a_value_back(context: *const Context, index: u32, name: []const u8) bool {
    assert(context.front.language == .python);
    assert(index + 1 < context.tokens.len);
    assert(name.len > 0);

    if (!std.mem.eql(u8, name, rollback_name)) return false;
    if (!context.tokens[index + 1].is_punctuation(.paren_open)) return false;

    const count = argument_count(context, index + 1) orelse return false;
    return count > 0;
}

fn rust_skips_call(context: *const Context, site: Site) bool {
    assert(context.front.language == .rust);
    assert(site.index + 1 < context.tokens.len);

    const tokens = context.tokens;

    if (site.index > 0) {
        if (std.mem.eql(u8, context.text(tokens[site.index - 1]), "$")) return true;
    }

    const group = context.pairs.arguments_of(site.index + 1) orelse return false;
    const dot = group.last + 1;
    if (dot + 1 >= site.arguments.end) return false;
    if (!tokens[dot].is_punctuation(.dot)) return false;
    return std.mem.eql(u8, context.text(tokens[dot + 1]), await_word);
}

fn is_mutating_name(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= context.source.len);

    if (support.is_mutating_name(context, name)) return true;
    if (context.front.language != .python) return false;
    if (scan.word_in(&python_extra_mutation_functions, name)) return true;
    return scan.word_in(&python_extra_mutation_methods, name);
}

fn calls_a_function_of_the_file(context: *const Context, index: u32, name: []const u8) bool {
    assert(index < context.tokens.len);
    assert(name.len > 0);

    const functions = context.conventions.mutation_functions;
    if (functions.len == 0) return false;
    if (scan.word_listed(functions, name)) return false;

    if (context.front.language == .python) {
        if (scan.word_in(&python_extra_mutation_functions, name)) return false;
    }

    if (index == 0) return true;
    return !context.tokens[index - 1].is_punctuation(.dot);
}

fn calls_a_module_function(
    context: *const Context,
    modules: *Modules,
    index: u32,
    name: []const u8,
) bool {
    assert(index < context.tokens.len);
    assert(name.len > 0);

    if (context.conventions.mutation_functions.len == 0) return false;

    if (context.front.language == .python) {
        if (scan.word_in(&python_extra_mutation_functions, name)) return false;
    }

    if (index < 2) return false;

    const receiver = context.tokens[index - 2];

    if (!context.tokens[index - 1].is_punctuation(.dot)) return false;
    if (receiver.kind != .identifier) return false;

    if (index > 2) {
        if (context.tokens[index - 3].is_punctuation(.dot)) return false;
    }

    const bindings = context.front.bindings();

    if (bindings.reference_bound_named(receiver.span())) |reference| {
        switch (bindings.reference_at(reference).resolution) {
            .bound => |bound| {
                if (bindings.at(bound).class != .import) return false;
            },
            .builtin, .external, .maybe, .unresolved => {},
        }
    }

    assert(receiver.length > 0);

    return modules.includes(context, context.text(receiver));
}

fn python_import_segments(
    context: *const Context,
    import_node: PythonImport,
    out: *[module_segment_count_max][]const u8,
) u32 {
    assert(context.front.language == .python);
    assert(import_node.view.kind() == .import_from);

    var positions = import_node.view.positions();
    var started = false;
    var count: u32 = 0;

    for (0..import_node.view.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = import_node.view.token_kind(position);
        if (kind == .import_keyword) break;

        if (kind == .from_keyword) {
            started = true;

            continue;
        }

        if (!started) continue;
        if (kind != .identifier) continue;
        if (count == module_segment_count_max) break;

        out[count] = context.front_text(position);
        count += 1;
    }

    assert(count <= module_segment_count_max);

    return count;
}

fn from_import_binds_a_module(context: *const Context, query: *const PythonImportQuery) bool {
    assert(context.front.language == .python);
    assert(query.segments.len <= module_segment_count_max);

    if (query.name.len == 0) return false;

    if (query.level == 0) {
        if (query.segments.len == 0) return false;
    }

    if (has_uppercase(query.name)) return false;
    if (is_known_python_object(query.segments, query.name)) return false;

    return switch (python_import_kind_on_disk(context, query)) {
        .module, .unknown => true,
        .object => false,
    };
}

fn has_uppercase(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    for (text) |byte| {
        if (std.ascii.isUpper(byte)) return true;
    }

    return false;
}

fn is_known_python_object(segments: []const []const u8, name: []const u8) bool {
    assert(name.len > 0);
    assert(segments.len <= module_segment_count_max);

    if (segments.len == 0) return false;

    var module_text: NameText = .empty;

    for (segments) |segment| {
        module_text = NameText.joined(&.{
            .head = module_text.slice(),
            .tail = segment,
        }) orelse return false;
    }

    const dotted = module_text.slice();

    for (python_non_module_objects) |object| {
        if (!std.mem.eql(u8, object.name, name)) continue;
        if (std.mem.eql(u8, object.module, dotted)) return true;
    }

    return false;
}

fn python_import_kind_on_disk(
    context: *const Context,
    query: *const PythonImportQuery,
) PythonImportKind {
    assert(context.front.language == .python);
    assert(query.name.len > 0);

    const imports = context.imports orelse return .unknown;
    if (context.path.len == 0) return .unknown;

    const located = python_located_path(imports, context.path) orelse return .unknown;
    const directory = scylla.path.directory_of(located);

    imports.consulted = true;

    if (query.level > 0) return python_relative_kind(imports.io, directory, query);
    return python_absolute_kind(imports.io, directory, query);
}

fn python_located_path(imports: *Imports, raw: []const u8) ?[]const u8 {
    assert(raw.len > 0);
    assert(raw.len <= std.math.maxInt(u32));

    scylla.uri.decode(&imports.located, raw) catch |err| switch (err) {
        error.Overflow => return null,
        error.SchemeNotFile => return raw,
    };

    if (imports.located.empty()) return null;
    return imports.located.const_slice();
}

fn python_relative_kind(
    io: std.Io,
    directory: []const u8,
    query: *const PythonImportQuery,
) PythonImportKind {
    assert(query.level > 0);
    assert(directory.len > 0);

    var current = PathText.from(directory) orelse return .unknown;
    var scratch: [path_bytes_max]u8 = undefined;

    for (1..query.level) |_| {
        const up = python_join_relative(&scratch, &.{
            .base = current.slice(),
            .relative = "..",
        }) orelse return .unknown;

        current = PathText.from(up) orelse return .unknown;
    }

    const base = python_join_segments(&scratch, current.slice(), query.segments) orelse
        return .unknown;

    return python_module_at(io, &.{ .base = base, .name = query.name });
}

fn python_absolute_kind(
    io: std.Io,
    directory: []const u8,
    query: *const PythonImportQuery,
) PythonImportKind {
    assert(query.level == 0);
    assert(directory.len > 0);

    var current = directory;
    var scratch: [path_bytes_max]u8 = undefined;
    var source_root: [path_bytes_max]u8 = undefined;

    for (0..module_ancestor_depth_max) |_| {
        if (python_join_segments(&scratch, current, query.segments)) |base| {
            const direct = python_module_at(io, &.{ .base = base, .name = query.name });
            if (direct != .unknown) return direct;
        }

        if (python_join_relative(&source_root, &.{ .base = current, .relative = "src" })) |root| {
            if (python_join_segments(&scratch, root, query.segments)) |base| {
                const nested = python_module_at(io, &.{ .base = base, .name = query.name });
                if (nested != .unknown) return nested;
            }
        }

        const parent = scylla.path.directory_of(current);
        if (std.mem.eql(u8, parent, current)) break;

        current = parent;
    }

    return .unknown;
}

fn python_join_relative(
    out: *[path_bytes_max]u8,
    options: *const struct {
        base: []const u8,
        relative: []const u8,
    },
) ?[]const u8 {
    assert(options.base.len > 0);
    assert(options.relative.len > 0);

    const length = scylla.path.join(out, &.{
        .base = options.base,
        .relative = options.relative,
    }) catch |err| switch (err) {
        error.Overflow => return null,
    };

    assert(length <= out.len);

    return out[0..length];
}

fn python_join_segments(
    out: *[path_bytes_max]u8,
    base: []const u8,
    segments: []const []const u8,
) ?[]const u8 {
    assert(base.len > 0);
    assert(segments.len <= module_segment_count_max);

    var current = PathText.from(base) orelse return null;

    for (segments) |segment| {
        const joined = python_join_relative(out, &.{
            .base = current.slice(),
            .relative = segment,
        }) orelse return null;

        current = PathText.from(joined) orelse return null;
    }

    @memcpy(out[0..current.length], current.slice());

    return out[0..current.length];
}

fn python_module_at(
    io: std.Io,
    options: *const struct {
        base: []const u8,
        name: []const u8,
    },
) PythonImportKind {
    const base = options.base;
    const name = options.name;

    assert(base.len > 0);
    assert(name.len > 0);

    var joined: [path_bytes_max]u8 = undefined;
    var suffixed: [path_bytes_max]u8 = undefined;

    if (python_join_relative(&joined, &.{ .base = base, .relative = name })) |target| {
        if (python_file_with_suffix(io, &suffixed, &.{ .base = target, .suffix = ".py" })) {
            return .module;
        }

        if (python_file_with_suffix(io, &suffixed, &.{ .base = target, .suffix = ".pyi" })) {
            return .module;
        }

        if (python_join_relative(&suffixed, &.{
            .base = target,
            .relative = "__init__.py",
        })) |init_file| {
            if (scylla.path.is_file(io, init_file)) return .module;
        }

        if (scylla.path.is_directory(io, target)) return .module;
    }

    const plain_base = base[base.len - 1] != '/' and !std.mem.eql(u8, base, ".");

    if (plain_base) {
        if (python_file_with_suffix(io, &suffixed, &.{ .base = base, .suffix = ".py" })) {
            return .object;
        }

        if (python_file_with_suffix(io, &suffixed, &.{ .base = base, .suffix = ".pyi" })) {
            return .object;
        }
    }

    if (python_join_relative(&suffixed, &.{ .base = base, .relative = "__init__.py" })) |file| {
        if (scylla.path.is_file(io, file)) return .object;
    }

    return .unknown;
}

fn python_file_with_suffix(
    io: std.Io,
    buffer: *[path_bytes_max]u8,
    options: *const struct {
        base: []const u8,
        suffix: []const u8,
    },
) bool {
    const base = options.base;
    const suffix = options.suffix;

    assert(base.len > 0);
    assert(suffix.len > 0);

    const total = base.len + suffix.len;
    if (total > buffer.len) return false;

    @memcpy(buffer[0..base.len], base);
    @memcpy(buffer[base.len..total], suffix);

    return scylla.path.is_file(io, buffer[0..total]);
}

fn call_at(context: *const Context, index: u32) ?View.Call {
    assert(index + 1 < context.tokens.len);
    assert(context.tokens[index + 1].is_punctuation(.paren_open));

    const offset = context.tokens[index].offset;
    var current = writes.owner_at(context, context.tokens[index + 1].offset) orelse return null;

    for (0..6) |_| {
        if (current.as_call()) |call| {
            if (call.name_token()) |named| {
                if (context.front_token(named).offset == offset) return call;
            }
        }

        current = current.parent() orelse return null;
    }

    return null;
}

fn mutates_a_fresh_value(context: *const Context, modules: *Modules, index: u32) bool {
    assert(index + 1 < context.tokens.len);
    assert(context.tokens[index + 1].is_punctuation(.paren_open));

    if (context.front.language == .rust) {
        return checks.rust_mutates_a_fresh_value(context, index);
    }

    const call = call_at(context, index) orelse return false;
    const name = context.text(context.tokens[index]);

    return switch (context.front.language) {
        .go => checks.go_mutates_a_fresh_value(context, call, name),
        .python => python_mutates_a_fresh_value(context, modules, call, name),
        else => false,
    };
}

fn python_mutates_a_fresh_value(
    context: *const Context,
    modules: *Modules,
    call: View.Call,
    name: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(name.len > 0);
    assert(call.view.span().end() <= context.source.len);

    if (scan.word_in(&python_container_mutation_functions, name)) {
        var arguments = call.arguments();
        const first = arguments.next() orelse return false;

        return python_builds_a_fresh_value(context, modules, first);
    }

    if (call.receiver()) |receiver| {
        return python_builds_a_fresh_value(context, modules, receiver);
    }

    if (!std.mem.eql(u8, name, builtin_next)) return false;

    var arguments = call.arguments();
    const first = arguments.next() orelse return false;

    return python_builds_a_fresh_iterator(context, first);
}

fn python_unwrap_parens(view: View) View {
    assert(view == .python);
    assert(view.index() < view.node_count());

    var current = view;

    for (0..16) |_| {
        if (current.python.kind() != .parenthesized) break;

        current = current.child_first() orelse break;
    }

    return current;
}

fn python_builds_a_fresh_iterator(context: *const Context, expression: View) bool {
    assert(context.front.language == .python);
    assert(expression == .python);

    const held = python_unwrap_parens(expression);
    if (held.python.kind() == .generator_exp) return true;

    const call = held.as_call() orelse return false;
    if (call.receiver() != null) return false;

    const named = call.name_token() orelse return false;
    const callee_name = context.text(context.tokens[named]);

    if (std.mem.eql(u8, callee_name, iterator_name)) {
        if (call.arguments().count() != 1) return false;
    } else {
        if (!scan.word_in(&python_fresh_iterators, callee_name)) return false;
    }

    return !python_iterators.advances_a_held_iterator(context, held.python);
}

fn python_builds_a_fresh_value(
    context: *const Context,
    modules: *Modules,
    expression: View,
) bool {
    assert(context.front.language == .python);
    assert(expression == .python);

    const held = python_unwrap_parens(expression);

    switch (held.python.kind()) {
        .dict, .dict_comp, .generator_exp, .list, .list_comp, .set, .set_comp => return true,
        .call => {},
        else => return false,
    }

    const call = held.as_call() orelse return false;
    const named = call.name_token() orelse return false;
    const callee_name = context.text(context.tokens[named]);

    if (call.receiver() == null) {
        return scan.word_in(&python_fresh_constructors, callee_name);
    }

    if (std.mem.eql(u8, callee_name, copy_name)) {
        const count = call.arguments().count();
        if (count == 0) return true;
        if (count == 1) return calls_a_module_function(context, modules, named, callee_name);
        return false;
    }

    return scan.word_in(&python_fresh_methods, callee_name);
}

fn zig_local_function_writes(context: *const Context, memo: *Memo, site: Site) bool {
    assert(context.front.language == .zig);
    assert(site.index + 1 < context.tokens.len);

    const call = call_at(context, site.index) orelse return false;
    const called = writes.function_called(context, call) orelse return false;
    if (called.@"comptime") return false;

    const local_only = zig_call_mutates_only_local(context, call, site, called);
    const limit = context.front.node_count();

    if (memo.writers.get(.{
        .flag = local_only,
        .limit = limit,
        .node = called.node,
    })) |cached| {
        return cached;
    }

    const result = zig_walk_writes(context, memo, called, local_only);

    memo.writers.put(.{
        .flag = local_only,
        .limit = limit,
        .node = called.node,
        .result = result,
    });

    return result;
}

fn zig_imported_site_writes(context: *const Context, site: Site) bool {
    assert(context.front.language == .zig);
    assert(site.index + 1 < context.tokens.len);

    const call = call_at(context, site.index) orelse return false;
    if (writes.function_called(context, call) != null) return false;

    return zig_imported_call_writes(context, call, .{
        .inner = span_of_tokens(context, site.arguments),
        .parameters = std.math.maxInt(u32),
    });
}

fn zig_walk_writes(
    context: *const Context,
    memo: *Memo,
    called: *const Function,
    local_only: bool,
) bool {
    assert(context.front.language == .zig);
    assert(called.node < context.front.node_count());

    var walk: WriterWalk = .starting_at(called, local_only);

    for (0..writer_walk_count_max) |position| {
        if (position == walk.count) return false;

        const entry = walk.entries[position];
        if (entry.function.@"comptime") continue;

        if (zig_function_body_writes(context, memo, &walk, entry)) return true;
    }

    return false;
}

fn zig_function_body_writes(
    context: *const Context,
    memo: *Memo,
    walk: *WriterWalk,
    entry: WriterEntry,
) bool {
    assert(context.front.language == .zig);
    assert(entry.function.node < context.front.node_count());

    const function = context.view(entry.function.node).as_function() orelse return false;
    const body = function.body() orelse return false;
    const range: TokenRange = .{ .end = body.token_end(), .start = body.token_start() };
    if (range.start >= range.end) return false;

    const nested = nests_a_function(context, range);

    if (zig_body_tokens_write(context, function.view, .{
        .globals_only = entry.globals_only,
        .nested = nested,
        .range = range,
    })) return true;

    var calls = support.calls_within(context, body.span());

    for (0..calls.remaining) |_| {
        const view = calls.next() orelse break;

        if (nested) {
            const owner = context.function_at(view.span().offset) orelse continue;
            if (owner.index() != entry.function.node) continue;
        }

        if (zig_body_call_writes(context, memo, walk, .{
            .fn_view = function.view,
            .globals_only = entry.globals_only,
            .range = range,
            .view = view,
        })) return true;
    }

    return false;
}

fn zig_body_tokens_write(
    context: *const Context,
    fn_view: View,
    options: struct { globals_only: bool, nested: bool, range: TokenRange },
) bool {
    assert(context.front.language == .zig);
    assert(fn_view.index() < context.front.node_count());
    assert(options.range.start <= options.range.end);

    const tokens = context.tokens;

    for (options.range.start..options.range.end) |position| {
        const index: u32 = @intCast(position);

        if (options.nested) {
            const owner = context.function_at(tokens[index].offset) orelse continue;
            if (owner.index() != fn_view.index()) continue;
        }

        if (writes.span_at(context, .{ .arguments = options.range, .index = index })) |span| {
            const local_write = zig_write_stays_local(context, .{
                .fn_view = fn_view,
                .index = index,
                .range = options.range,
                .span = span,
            });

            if (local_write) continue;
            if (!options.globals_only) return true;
            if (zig_write_hits_global(context, fn_view, span)) return true;
        }

        if (!std.mem.eql(u8, context.text(tokens[index]), assembly_word)) continue;

        if (index + 1 < options.range.end) {
            if (std.mem.eql(u8, context.text(tokens[index + 1]), volatile_word)) return true;
        }
    }

    return false;
}

fn zig_body_call_writes(
    context: *const Context,
    memo: *Memo,
    walk: *WriterWalk,
    options: struct { fn_view: View, globals_only: bool, range: TokenRange, view: View },
) bool {
    assert(context.front.language == .zig);
    assert(options.view.category() == .call);

    const call = options.view.as_call() orelse return false;
    const index = call.name_token() orelse return false;
    if (asserts_at(context, index)) return false;

    const site: Site = .{ .arguments = options.range, .index = index };

    if (writes.function_called(context, call)) |callee| {
        if (callee.@"comptime") return false;

        const child_local = zig_call_mutates_only_local(context, call, site, callee);

        _ = walk.add(callee, options.globals_only or child_local);

        return false;
    }

    const name = context.text(context.tokens[index]);

    if (!support.is_mutating_name(context, name)) {
        return zig_imported_body_call_writes(context, call, options.range, options.globals_only);
    }

    if (memo.readers.includes(context, index)) return false;
    if (zig_reads_with_imports(context, memo, index)) return false;
    if (writes.changes_a_local(context, site)) return false;
    if (zig_receiver_is_local(context, call, site.arguments)) return false;
    if (!options.globals_only) return true;
    if (zig_call_hits_global(context, options.fn_view, call, index)) return true;
    return zig_imported_body_call_writes(context, call, options.range, true);
}

fn zig_imported_body_call_writes(
    context: *const Context,
    call: View.Call,
    body: TokenRange,
    globals_only: bool,
) bool {
    assert(context.front.language == .zig);
    assert(call.view.category() == .call);
    assert(body.start < body.end);

    return zig_imported_call_writes(context, call, .{
        .inner = span_of_tokens(context, body),
        .parameters = if (globals_only) 0 else std.math.maxInt(u32),
    });
}

fn zig_call_mutates_only_local(
    context: *const Context,
    call: View.Call,
    site: Site,
    callee: *const Function,
) bool {
    assert(context.front.language == .zig);
    assert(call.view.span().end() <= context.source.len);
    assert(site.index < context.tokens.len);
    assert(callee.node < context.front.node_count());

    const function = context.view(callee.node).as_function() orelse return false;
    var parameters = function.parameters();
    var arguments = call.arguments();
    const parameter_count = parameters.count();
    const given_count = arguments.count();
    const bound_receiver = call.receiver() != null and given_count + 1 == parameter_count;
    var ordinal: u32 = 0;

    for (0..parameter_count) |_| {
        const parameter = parameters.next() orelse break;

        const mutable = if (parameter.type_of) |spelled|
            writes.points_at_a_variable(context, spelled)
        else
            true;

        if (bound_receiver) {
            if (ordinal == 0) {
                if (!zig_bound_receiver_allowed(context, call, site, mutable)) return false;

                ordinal += 1;

                continue;
            }
        }

        if (mutable) {
            const held = arguments.next() orelse return false;
            if (!zig_argument_is_local(context, held, site.arguments)) return false;
        } else {
            _ = arguments.next();
        }

        ordinal += 1;
    }

    return true;
}

fn zig_bound_receiver_allowed(
    context: *const Context,
    call: View.Call,
    site: Site,
    mutable: bool,
) bool {
    assert(context.front.language == .zig);
    assert(call.view.span().end() <= context.source.len);
    assert(site.index < context.tokens.len);

    if (!mutable) return true;
    if (writes.changes_a_local(context, site)) return true;
    return zig_receiver_is_local(context, call, site.arguments);
}

fn zig_argument_is_local(context: *const Context, argument: View, range: TokenRange) bool {
    assert(context.front.language == .zig);
    assert(argument == .zig);
    assert(range.start <= range.end);

    var current = argument;

    for (0..8) |_| {
        switch (current.zig.kind()) {
            .identifier_node => return zig_span_is_local_owned(context, range, current.span()),
            .address_of, .array_access, .field_access, .slice => {
                current = current.child_first() orelse return false;
            },
            else => return false,
        }
    }

    return false;
}

fn zig_write_stays_local(
    context: *const Context,
    options: struct { fn_view: View, index: u32, range: TokenRange, span: Span },
) bool {
    assert(context.front.language == .zig);
    assert(options.index >= options.range.start);
    assert(options.index < options.range.end);

    const operator_offset = context.tokens[options.index].offset;
    if (operator_offset <= options.span.offset) return false;

    const left_span: Span = .{
        .length = operator_offset - options.span.offset,
        .offset = options.span.offset,
    };

    const left_tokens = context.tokens_in(left_span);
    var indirect = false;
    var multi_target = false;
    var target_first: ?Token = null;

    for (left_tokens) |token| {
        if (token.is_punctuation(.comma)) multi_target = true;
        if (token.is_punctuation(.dot)) indirect = true;
        if (token.is_punctuation(.bracket_open)) indirect = true;

        if (target_first == null) {
            if (token.kind == .identifier) target_first = token;
        }
    }

    const target = target_first orelse return false;

    if (multi_target) {
        if (indirect) return false;

        for (left_tokens) |token| {
            if (token.kind != .identifier) continue;

            const is_local = zig_span_is_local_variable(
                context,
                options.fn_view,
                options.range,
                token.span(),
            );

            if (!is_local) return false;
        }

        return true;
    }

    if (!indirect) {
        return zig_span_is_local_variable(context, options.fn_view, options.range, target.span());
    }

    return zig_span_is_local_owned(context, options.range, target.span());
}

fn zig_span_is_local_variable(
    context: *const Context,
    fn_view: View,
    range: TokenRange,
    span: Span,
) bool {
    assert(context.front.language == .zig);
    assert(fn_view.index() < context.front.node_count());
    assert(range.start <= range.end);
    assert(span.end() <= context.source.len);

    if (range.start == range.end) return false;

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(span) orelse return false;

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |position| position,
        .builtin, .external, .maybe, .unresolved => return false,
    };

    const binding = bindings.at(bound);
    if (binding.class == .parameter) return false;
    if (!fn_view.span().contains(binding.name.offset)) return false;
    if (binding.name.offset < context.tokens[range.start].offset) return false;
    return binding.name.offset < context.tokens[range.end - 1].end();
}

fn zig_receiver_is_local(context: *const Context, call: View.Call, arguments: TokenRange) bool {
    assert(context.front.language == .zig);
    assert(call.view.span().end() <= context.source.len);
    assert(arguments.start <= arguments.end);
    assert(arguments.end <= context.tokens.len);

    if (arguments.start == arguments.end) return false;

    const receiver = call.receiver() orelse return false;
    if (receiver != .zig) return false;
    if (receiver.zig.kind() != .identifier_node) return false;
    return zig_span_is_local_owned(context, arguments, receiver.span());
}

fn zig_span_is_local_owned(context: *const Context, range: TokenRange, span: Span) bool {
    assert(context.front.language == .zig);
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);
    assert(span.end() <= context.source.len);

    if (range.start == range.end) return false;

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(span) orelse return false;

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |position| position,
        .builtin, .external, .maybe, .unresolved => return false,
    };

    const binding = bindings.at(bound);
    if (binding.class == .parameter) return false;
    if (binding.name.offset < context.tokens[range.start].offset) return false;
    if (binding.name.offset >= context.tokens[range.end - 1].end()) return false;
    if (binding.node >= context.front.node_count()) return false;

    const node = context.view(binding.node);

    const declaration = node.as_declaration() orelse declaration: {
        const above = node.parent() orelse return false;

        break :declaration above.as_declaration() orelse return false;
    };

    const name = declaration.name_token() orelse return false;
    if (context.front_token(name).offset != binding.name.offset) return false;
    if (!declaration.is_mutable()) return false;
    if (declaration.type_of()) |spelled| return !writes.points_at_a_variable(context, spelled);

    const value = declaration.value() orelse return false;
    if (value != .zig) return false;

    return switch (value.zig.kind()) {
        .array_init, .array_init_dot, .deref, .struct_init, .struct_init_dot => true,
        .call => zig_call_returns_value(context, value),
        .@"try" => if (value.child_first()) |tried|
            zig_call_returns_value(context, tried)
        else
            false,
        else => false,
    };
}

fn zig_call_returns_value(context: *const Context, value: View) bool {
    assert(context.front.language == .zig);
    assert(value == .zig);

    const call = value.as_call() orelse return false;
    const called = writes.function_called(context, call) orelse return true;
    const function = context.view(called.node).as_function() orelse return true;
    const returned = function.returns() orelse return true;

    assert(returned == .zig);

    return !writes.points_at_a_variable(context, returned);
}

fn zig_write_hits_global(context: *const Context, fn_view: View, span: Span) bool {
    assert(context.front.language == .zig);
    assert(fn_view.index() < context.front.node_count());
    assert(span.end() <= context.source.len);

    const first = for (context.tokens_in(span)) |token| {
        if (token.kind == .identifier) break token;
    } else return false;

    return zig_name_reaches_global(context, fn_view, first.span());
}

fn zig_call_hits_global(context: *const Context, fn_view: View, call: View.Call, index: u32) bool {
    assert(context.front.language == .zig);
    assert(fn_view.index() < context.front.node_count());
    assert(call.view.span().end() <= context.source.len);
    assert(index < context.tokens.len);

    if (index >= 2) {
        const tokens = context.tokens;

        if (tokens[index - 1].is_punctuation(.dot)) {
            const start = context.pairs.receiver_start(index);

            if (tokens[start].kind == .identifier) {
                if (zig_name_reaches_global(context, fn_view, tokens[start].span())) return true;
            }
        }
    }

    var arguments = call.arguments();

    for (0..arguments.remaining) |_| {
        const argument = arguments.next() orelse break;

        if (zig_argument_hits_global(context, &.{ .argument = argument, .fn_view = fn_view })) {
            return true;
        }
    }

    return false;
}

fn zig_argument_hits_global(
    context: *const Context,
    options: *const struct {
        argument: View,
        fn_view: View,
    },
) bool {
    assert(context.front.language == .zig);
    assert(options.fn_view.index() < context.front.node_count());
    assert(options.argument == .zig);

    var current = options.argument;

    for (0..8) |_| {
        switch (current.zig.kind()) {
            .identifier_node => {
                return zig_name_reaches_global(context, options.fn_view, current.span());
            },
            .address_of, .array_access, .field_access, .slice => {
                current = current.child_first() orelse return false;
            },
            else => return false,
        }
    }

    return false;
}

fn zig_outer_binding_is_mutable(
    context: *const Context,
    binding: scylla.Front.Bindings.Binding,
) bool {
    assert(context.front.language == .zig);
    assert(binding.name.end() <= context.source.len);

    if (binding.class == .import) return false;
    if (binding.class == .function) return false;
    if (binding.class == .type) return false;
    if (binding.node >= context.front.node_count()) return false;

    const node = context.view(binding.node);

    const declaration = node.as_declaration() orelse declaration: {
        const above = node.parent() orelse return false;

        break :declaration above.as_declaration() orelse return false;
    };

    if (declaration.is_mutable()) return true;
    if (declaration.type_of()) |spelled| return writes.points_at_a_variable(context, spelled);
    return false;
}

fn zig_name_reaches_global(context: *const Context, fn_view: View, name: Span) bool {
    assert(context.front.language == .zig);
    assert(fn_view.index() < context.front.node_count());
    assert(name.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(name) orelse return false;

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |index| index,
        .builtin, .external, .maybe, .unresolved => return false,
    };

    const binding = bindings.at(bound);
    if (binding.class == .parameter) return false;

    if (!fn_view.span().contains(binding.name.offset)) {
        return zig_outer_binding_is_mutable(context, binding);
    }

    const value = writes.value_of(context, name) orelse return false;
    if (!std.mem.startsWith(u8, value.text(context.source), "&")) return false;

    const target = for (context.tokens_in(value.span())) |token| {
        if (token.kind == .identifier) break token;
    } else return false;

    const inner_reference = bindings.reference_bound_named(target.span()) orelse return false;

    const inner_bound = switch (bindings.reference_at(inner_reference).resolution) {
        .bound => |index| index,
        .builtin, .external, .maybe, .unresolved => return false,
    };

    const inner = bindings.at(inner_bound);
    if (inner.class == .parameter) return false;
    if (fn_view.span().contains(inner.name.offset)) return false;
    return zig_outer_binding_is_mutable(context, inner);
}

fn zig_reads_with_imports(context: *const Context, memo: *Memo, index: u32) bool {
    assert(index + 1 < context.tokens.len);
    assert(context.tokens[index + 1].is_punctuation(.paren_open));

    if (context.front.language != .zig) return false;

    const imports = context.imports orelse return false;
    if (context.path.len == 0) return false;

    const call = call_at(context, index) orelse return false;

    if (writes.function_called(context, call)) |called| {
        const limit = context.front.node_count();

        if (memo.remote_readers.get(.{
            .flag = false,
            .limit = limit,
            .node = called.node,
        })) |cached| {
            return cached;
        }

        const first: RemoteItem = .{
            .depth = 0,
            .from = .empty,
            .node = called.node,
            .scope = 0,
            .specifier = .empty,
            .symbol = .empty,
        };

        const reads = remote_walk_reads(context, imports, &first);

        memo.remote_readers.put(.{
            .flag = false,
            .limit = limit,
            .node = called.node,
            .result = reads,
        });

        return reads;
    }

    const enclosing = call.view.enclosing_function();
    const fn_node: ?u32 = if (enclosing) |view| view.index() else null;
    const held = held_local(context);
    const target = remote_call_target(&held, fn_node, call, 0) orelse return false;
    var root_item = target;
    root_item.depth = 0;

    return remote_walk_reads(context, imports, &root_item);
}

fn zig_imported_call_writes(
    context: *const Context,
    call: View.Call,
    options: struct { inner: Span, parameters: u32 },
) bool {
    assert(context.front.language == .zig);
    assert(call.view.category() == .call);
    assert(options.inner.end() <= context.source.len);

    const imports = context.imports orelse return false;
    if (context.path.len == 0) return false;

    const enclosing = call.view.enclosing_function();
    const fn_node: ?u32 = if (enclosing) |view| view.index() else null;
    const held = held_local(context);
    var target = remote_call_target(&held, fn_node, call, 0) orelse return false;

    target.depth = 0;

    const outside = remote_outside_of(
        &.{
            .fn_view = enclosing,
            .held = &held,
            .inner = options.inner,
            .parameters = options.parameters,
        },
        call,
    ) orelse return false;

    var walk: OutsideWalk = .{
        .marks = undefined,
        .remote = .starting_at(context, imports, &target),
    };

    walk.marks[0] = outside;

    for (0..remote_item_count_max * 2) |_| {
        const item = walk.remote.pop() orelse return false;
        const marks = walk.marks[walk.remote.count];

        const resolved = remote_resolve_item(&walk.remote, &item) orelse {
            if (item.depth == 0) continue;
            if (!marks.listed) continue;
            if (marks.any()) return true;

            continue;
        };

        switch (walk.remote.mark_visited(resolved.held.path, resolved.fn_node)) {
            .fresh => {},
            .full => return false,
            .seen => continue,
        }

        if (remote_function_writes(&walk, &resolved, marks, item.depth)) return true;
    }

    return false;
}

fn span_of_tokens(context: *const Context, range: TokenRange) Span {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    return stream.span_of_range(context.tokens, .{ .start = range.start, .until = range.end });
}

fn held_local(context: *const Context) RemoteHeld {
    assert(context.front.language == .zig);
    assert(context.source.len <= std.math.maxInt(u32));

    return .{
        .front = context.front,
        .from = .empty,
        .local = true,
        .path = context.path,
        .source = context.source,
        .specifier = .empty,
    };
}

fn remote_function_writes(
    walk: *OutsideWalk,
    resolved: *const RemoteResolved,
    marks: Outside,
    depth: u32,
) bool {
    const held = &resolved.held;

    assert(resolved.fn_node < held.front.node_count());
    assert(depth <= remote_depth_max);

    const view = held.front.view(resolved.fn_node) orelse return false;
    const function = view.as_function() orelse return false;
    const body = function.body() orelse return false;
    var parameters = function.parameters();

    const frame: OutsideFrame = .{
        .fn_view = view,
        .held = held,
        .inner = body.span(),
        .parameters = marks.parameters(parameters.count()),
    };

    var skip_until: u32 = 0;

    for (body.index() + 1..held.front.node_count()) |position| {
        const node = held.front.view(@intCast(position)) orelse break;
        const span = node.span();
        if (span.offset >= body.span().end()) break;
        if (span.offset < skip_until) continue;

        switch (node.category()) {
            .assignment => {
                const target = node.child_first() orelse continue;
                if (remote_reaches_outside(&frame, target)) return true;
            },
            .call => if (remote_call_writes(walk, &frame, node, depth)) return true,
            .function => skip_until = @max(skip_until, span.end()),
            else => {},
        }
    }

    return false;
}

fn remote_call_writes(
    walk: *OutsideWalk,
    frame: *const OutsideFrame,
    node: View,
    depth: u32,
) bool {
    assert(node.category() == .call);
    assert(depth <= remote_depth_max);

    const call = node.as_call() orelse return false;
    const index = call.name_token() orelse return false;
    const held = frame.held;
    const name = held.token_text(index);

    if (held.front.tokens()[index].is_keyword(.assert)) return false;
    if (std.mem.eql(u8, name, "assert")) return false;

    var outside = remote_outside_of(frame, call) orelse return false;

    outside.listed = support.is_mutating_name(walk.remote.context, name);

    if (name[0] == builtin_sigil) return outside.listed and outside.any();
    if (depth >= remote_depth_max) return false;

    const fn_node: ?u32 = if (frame.fn_view) |view| view.index() else null;

    const target = remote_call_target(held, fn_node, call, depth) orelse
        return outside.listed and outside.any();

    _ = walk.push(&target, outside);

    return false;
}

fn remote_outside_of(frame: *const OutsideFrame, call: View.Call) ?Outside {
    assert(call.view.category() == .call);
    assert(frame.inner.end() <= frame.held.source.len);

    var arguments = call.arguments();
    const given = arguments.count();
    if (given > outside_argument_count_max) return null;

    var outside: Outside = .{
        .arguments = 0,
        .given = given,
        .listed = false,
        .receiver = false,
    };

    if (call.receiver()) |receiver| outside.receiver = remote_reaches_outside(frame, receiver);

    for (0..given) |ordinal| {
        const argument = arguments.next() orelse break;
        if (!remote_reaches_outside(frame, argument)) continue;

        outside.arguments |= @as(u32, 1) << @intCast(ordinal);
    }

    return outside;
}

fn remote_reaches_outside(frame: *const OutsideFrame, start: View) bool {
    const held = frame.held;

    assert(start == .zig);
    assert(frame.inner.end() <= held.source.len);

    var current = start;

    for (0..remote_step_max) |_| {
        switch (current.zig.kind()) {
            .identifier_node => break,
            .address_of, .array_access, .deref, .field_access, .slice => {
                current = current.child_first() orelse return false;
            },
            else => return false,
        }
    }

    if (current.zig.kind() != .identifier_node) return false;
    if (!held.local) return remote_name_reaches_outside(frame, current);

    const bindings = held.front.bindings();
    const reference = bindings.reference_bound_named(current.span()) orelse return false;

    const bound = switch (bindings.reference_at(reference).resolution) {
        .bound => |position| position,
        .builtin, .external, .maybe, .unresolved => return false,
    };

    const binding = bindings.at(bound);
    if (frame.inner.contains(binding.name.offset)) return false;
    if (binding.class == .parameter) return remote_parameter_is_outside(frame, binding.name);

    const node = held.front.view(binding.node) orelse return false;

    const declaration = node.as_declaration() orelse declaration: {
        const above = node.parent() orelse return false;

        break :declaration above.as_declaration() orelse return false;
    };

    return remote_declaration_is_writable(held, declaration);
}

fn remote_name_reaches_outside(frame: *const OutsideFrame, named: View) bool {
    const held = frame.held;

    assert(!held.local);
    assert(named.zig.kind() == .identifier_node);

    const view = frame.fn_view orelse return false;
    const function = view.as_function() orelse return false;
    const name = held.span_text(named.span());
    if (remote_binds_inside(frame, name)) return false;

    var parameters = function.parameters();

    for (0..@min(parameters.count(), @bitSizeOf(u32))) |ordinal| {
        const parameter = parameters.next() orelse break;
        const spelled = parameter.name orelse continue;
        if (!std.mem.eql(u8, held.token_text(spelled), name)) continue;
        return (frame.parameters >> @intCast(ordinal)) & 1 == 1;
    }

    const scope = remote_declaring_scope(held, view, name) orelse return false;
    var declarations = scope.children_of(.declaration);

    for (0..declarations.remaining) |_| {
        const child = declarations.next() orelse return false;
        const declaration = child.as_declaration() orelse continue;
        const spelled = declaration.name_token() orelse continue;
        if (!std.mem.eql(u8, held.token_text(spelled), name)) continue;
        return remote_declaration_is_writable(held, declaration);
    }

    return false;
}

fn remote_binds_inside(frame: *const OutsideFrame, name: []const u8) bool {
    const held = frame.held;
    const tokens = held.front.tokens();

    assert(name.len > 0);
    assert(frame.inner.end() <= held.source.len);

    for (tokens, 0..) |token, index| {
        if (token.offset < frame.inner.offset) continue;
        if (token.offset >= frame.inner.end()) break;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, held.text_of(token), name)) continue;
        if (index < 2) continue;
        if (index + 1 >= tokens.len) continue;

        const before = held.text_of(tokens[index - 1]);
        const starred = std.mem.eql(u8, before, "*");
        const opener = if (starred) held.text_of(tokens[index - 2]) else before;

        if (scan.word_in(&binding_words, opener)) return true;
        if (std.mem.eql(u8, opener, capture_bar)) return true;
        if (!std.mem.eql(u8, opener, ",")) continue;
        if (std.mem.eql(u8, held.text_of(tokens[index + 1]), capture_bar)) return true;
    }

    return false;
}

fn remote_declaration_is_writable(held: *const RemoteHeld, declaration: View.Declaration) bool {
    assert(held.front.node_count() > 0);
    assert(declaration.view.index() < held.front.node_count());

    if (declaration.is_mutable()) return true;

    const spelled = declaration.type_of() orelse return false;
    if (spelled.zig.kind() != .ptr_type) return false;

    const target = spelled.children().last() orelse return false;

    return !remote_pointer_is_const(held, &.{ .pointer = spelled, .target = target });
}

fn remote_parameter_is_outside(frame: *const OutsideFrame, name: Span) bool {
    assert(name.end() <= frame.held.source.len);
    assert(name.length > 0);

    if (frame.parameters == std.math.maxInt(u32)) return true;

    const view = frame.fn_view orelse return false;
    const function = view.as_function() orelse return false;
    var parameters = function.parameters();

    for (0..@min(parameters.count(), @bitSizeOf(u32))) |ordinal| {
        const parameter = parameters.next() orelse return false;
        const named = parameter.name orelse continue;
        if (frame.held.front.tokens()[named].offset != name.offset) continue;
        return (frame.parameters >> @intCast(ordinal)) & 1 == 1;
    }

    return false;
}

pub fn zig_receiver_type(context: *const Context, call: View.Call, receiver: View) ?[]const u8 {
    assert(context.front.language == .zig);
    assert(call.view.category() == .call);
    assert(receiver.span().end() <= context.source.len);

    const text = scan.trim_ascii(receiver.text(context.source));
    if (!is_zig_name_path(text)) return null;

    const held = held_local(context);
    var rest = text;
    const head = dotted_head(rest);

    rest = dotted_tail(rest);

    var typed = zig_name_type(&held, call, head) orelse return null;

    for (0..remote_step_max) |_| {
        if (rest.len == 0) break;

        const container = zig_named_container(&held, call.view, typed) orelse return null;
        const field = remote_member_field_type(&held, container, dotted_head(rest)) orelse
            return null;

        typed = zig_type_name(field) orelse return null;
        rest = dotted_tail(rest);
    }

    if (rest.len > 0) return null;
    return zig_type_unaliased(&held, call.view, typed);
}

fn zig_name_type(held: *const RemoteHeld, call: View.Call, name: []const u8) ?[]const u8 {
    assert(call.view.category() == .call);
    assert(name.len > 0);
    assert(held.local);

    if (call.view.enclosing_function()) |view| {
        if (remote_local_type(
            held,
            .{ .before_offset = call.view.span().offset, .fn_node = view.index() },
            name,
        )) |typed| return typed;
    }

    const scope = remote_declaring_scope(held, call.view, name) orelse return null;
    var children = scope.children_of(.declaration);

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        const declaration = child.as_declaration() orelse continue;
        const named = declaration.name_token() orelse continue;
        if (!std.mem.eql(u8, held.token_text(named), name)) continue;

        const spelled = declaration.type_of() orelse return null;

        return zig_type_name(spelled.text(held.source));
    }

    return null;
}

fn zig_named_container(held: *const RemoteHeld, start: View, typed: []const u8) ?View {
    assert(typed.len > 0);
    assert(start.index() < held.front.node_count());

    var scope = start;
    var name = typed;

    for (0..remote_step_max) |_| {
        if (std.mem.eql(u8, name, this_call)) {
            const owner = remote_enclosing_container(held, scope);

            return held.front.view(owner);
        }

        const owner = remote_declaring_scope(held, scope, name) orelse return null;
        const value = remote_member_value(held, owner, name) orelse return null;
        if (value.as_container() != null) return value;

        const spelled = scan.trim_ascii(value.text(held.source));

        if (std.mem.eql(u8, spelled, this_call)) {
            return if (owner.as_container() == null) null else owner;
        }

        if (!is_zig_name_path(spelled)) return null;
        if (dotted_tail(spelled).len > 0) return null;

        scope = owner;
        name = spelled;
    }

    return null;
}

fn zig_type_unaliased(held: *const RemoteHeld, start: View, typed: []const u8) []const u8 {
    assert(typed.len > 0);
    assert(start.index() < held.front.node_count());

    var name = typed;

    for (0..remote_step_max) |_| {
        if (dotted_tail(name).len > 0) return name;

        const owner = remote_declaring_scope(held, start, name) orelse return name;
        const value = remote_member_value(held, owner, name) orelse return name;
        const spelled = scan.trim_ascii(value.text(held.source));
        if (!is_zig_name_path(spelled)) return spelled;
        if (std.mem.eql(u8, spelled, name)) return name;

        name = spelled;
    }

    return name;
}

fn remote_walk_reads(context: *const Context, imports: *Imports, first: *const RemoteItem) bool {
    assert(context.front.language == .zig);
    assert(first.depth == 0);

    var walk: RemoteWalk = .starting_at(context, imports, first);
    var root_item = true;

    for (0..remote_item_count_max * 2) |_| {
        const item = walk.pop() orelse return true;
        const resolved = remote_resolve_item(&walk, &item) orelse return false;
        const is_root = root_item;

        root_item = false;

        switch (walk.mark_visited(resolved.held.path, resolved.fn_node)) {
            .fresh => {},
            .full => return false,
            .seen => continue,
        }

        if (!remote_inspect_function(&walk, &resolved.held, .{
            .depth = item.depth,
            .fn_node = resolved.fn_node,
            .is_root = is_root,
        })) return false;
    }

    return false;
}

fn remote_resolve_item(walk: *RemoteWalk, item: *const RemoteItem) ?RemoteResolved {
    assert(item.depth <= remote_depth_max);
    assert(walk.count <= remote_item_count_max);

    var current = item.*;
    var steps_left = remote_step_max;

    for (0..remote_step_max + 1) |_| {
        const opened = walk.open_held(&.{
            .from = current.from.slice(),
            .specifier = current.specifier.slice(),
        }) orelse return null;

        switch (remote_resolve_within(&opened, &current, &steps_left)) {
            .found => |fn_node| return .{ .fn_node = fn_node, .held = opened },
            .hop => |next| current = next,
            .missing => return null,
        }
    } else unreachable;
}

fn remote_resolve_within(
    opened: *const RemoteHeld,
    item: *const RemoteItem,
    steps_left: *u32,
) RemoteStep {
    assert(item.depth <= remote_depth_max);
    assert(steps_left.* <= remote_step_max);

    if (item.node) |fn_node| {
        return if (fn_node < opened.front.node_count()) .{ .found = fn_node } else .missing;
    }

    if (item.symbol.length == 0) return .missing;
    if (item.scope >= opened.front.node_count()) return .missing;

    var cursor: RemoteCursor = .{
        .held = opened,
        .lexical = item.scope != 0,
        .path = item.symbol,
        .scope = opened.front.view(item.scope) orelse return .missing,
    };

    for (0..steps_left.*) |_| {
        steps_left.* -= 1;

        const whole = cursor.path;
        const head = dotted_head(whole.slice());
        const rest = dotted_tail(whole.slice());
        if (head.len == 0) return .missing;

        if (cursor.lexical) {
            cursor.scope = remote_declaring_scope(opened, cursor.scope, head) orelse
                return .missing;

            cursor.lexical = false;
        }

        if (remote_member_function(opened, cursor.scope, head)) |fn_node| {
            return if (rest.len == 0) .{ .found = fn_node } else .missing;
        }

        switch (remote_advance_cursor(&cursor, &.{
            .depth = item.depth,
            .head = head,
            .rest = rest,
        })) {
            .advanced => {},
            .hop => |next| return .{ .hop = next },
            .stopped => return .missing,
        }
    }

    return .missing;
}

fn remote_advance_cursor(
    cursor: *RemoteCursor,
    options: *const struct {
        depth: u32,
        head: []const u8,
        rest: []const u8,
    },
) RemoteAdvance {
    const head = options.head;
    const held = cursor.held;
    const rest = options.rest;

    assert(head.len > 0);
    assert(rest.len <= name_bytes_max);

    if (remote_member_field_type(held, cursor.scope, head)) |typed| {
        const stripped = zig_type_name(typed) orelse return .stopped;
        cursor.path = NameText.joined(&.{ .head = stripped, .tail = rest }) orelse return .stopped;
        cursor.lexical = true;

        return .advanced;
    }

    const value = remote_member_value(held, cursor.scope, head) orelse return .stopped;
    const spelled = scan.trim_ascii(value.text(held.source));
    if (spelled.len == 0) return .stopped;

    if (std.mem.eql(u8, spelled, this_call)) {
        cursor.path = NameText.from(rest) orelse return .stopped;

        return .advanced;
    }

    if (value.as_container() != null) {
        cursor.scope = value;
        cursor.path = NameText.from(rest) orelse return .stopped;

        return .advanced;
    }

    if (remote_import_specifier(spelled)) |specifier| {
        if (!std.mem.endsWith(u8, specifier, zig_extension)) return .stopped;

        const suffix = remote_import_suffix(spelled);

        return .{ .hop = .{
            .depth = options.depth,
            .from = PathText.from(held.path) orelse return .stopped,
            .node = null,
            .scope = 0,
            .specifier = PathText.from(specifier) orelse return .stopped,
            .symbol = NameText.joined(&.{ .head = suffix, .tail = rest }) orelse return .stopped,
        } };
    }

    if (!is_zig_name_path(spelled)) return .stopped;

    cursor.path = NameText.joined(&.{ .head = spelled, .tail = rest }) orelse return .stopped;
    cursor.lexical = true;

    return .advanced;
}

fn remote_inspect_function(
    walk: *RemoteWalk,
    held: *const RemoteHeld,
    options: struct { depth: u32, fn_node: u32, is_root: bool },
) bool {
    assert(options.fn_node < held.front.node_count());
    assert(options.depth <= remote_depth_max);

    const view = held.front.view(options.fn_node) orelse return false;
    const function = view.as_function() orelse return false;
    const body = function.body() orelse return false;

    if (options.is_root) {
        var parameters = function.parameters();
        if (parameters.next() == null) return false;
    }

    if (remote_takes_a_pointer(held, view, function)) return false;

    if (held.local) {
        if (!local_zig_body_tokens_read(walk.context, body)) return false;
    }

    return remote_inspect_body_nodes(walk, held, .{
        .body = body,
        .depth = options.depth,
        .fn_node = options.fn_node,
    });
}

fn local_zig_body_tokens_read(context: *const Context, body: View) bool {
    assert(context.front.language == .zig);
    assert(body.token_end() <= context.tokens.len);

    const range: TokenRange = .{ .end = body.token_end(), .start = body.token_start() };

    for (range.start..range.end) |position| {
        const index: u32 = @intCast(position);
        if (writes.span_at(context, .{ .arguments = range, .index = index }) != null) {
            return false;
        }

        if (std.mem.eql(u8, context.text(context.tokens[index]), assembly_word)) return false;
    }

    return true;
}

fn remote_inspect_body_nodes(
    walk: *RemoteWalk,
    held: *const RemoteHeld,
    options: struct { body: View, depth: u32, fn_node: u32 },
) bool {
    assert(options.body.index() < held.front.node_count());
    assert(options.depth <= remote_depth_max);

    const end = options.body.span().end();
    const range: TokenRange = .{
        .end = options.body.token_end(),
        .start = options.body.token_start(),
    };

    var skip_until: u32 = 0;

    for (options.body.index() + 1..held.front.node_count()) |position| {
        const node = held.front.view(@intCast(position)) orelse break;
        const span = node.span();
        if (span.offset >= end) break;
        if (span.offset < skip_until) continue;

        if (node.category() == .function) {
            skip_until = @max(skip_until, span.end());

            continue;
        }

        if (node.zig.kind() == .@"asm") return false;

        if (!held.local) {
            if (node.category() == .assignment) {
                if (!remote_assignment_is_local(held, &.{
                    .assignment = node,
                    .body = options.body,
                })) {
                    return false;
                }
            }
        }

        if (node.category() != .call) continue;

        if (!remote_inspect_call(walk, held, .{
            .depth = options.depth,
            .fn_node = options.fn_node,
            .node = node,
            .range = range,
        })) return false;
    }

    return true;
}

fn remote_inspect_call(
    walk: *RemoteWalk,
    held: *const RemoteHeld,
    options: struct { depth: u32, fn_node: u32, node: View, range: TokenRange },
) bool {
    assert(options.node.category() == .call);
    assert(options.depth <= remote_depth_max);

    const call = options.node.as_call() orelse return false;
    const index = call.name_token() orelse return false;
    const name = held.token_text(index);

    if (held.front.tokens()[index].is_keyword(.assert)) return true;
    if (std.mem.eql(u8, name, "assert")) return true;

    if (name[0] == builtin_sigil) {
        if (support.is_mutating_name(walk.context, name)) {
            if (!held.local) return false;
            return writes.changes_a_local(walk.context, .{
                .arguments = options.range,
                .index = index,
            });
        }

        return !scan.word_in(&unresolved_builtins, name);
    }

    if (held.local) {
        if (writes.function_called(walk.context, call)) |callee| {
            return walk.push(&.{
                .depth = options.depth,
                .from = .empty,
                .node = callee.node,
                .scope = 0,
                .specifier = .empty,
                .symbol = .empty,
            });
        }

        if (zig_local_iterates_computed(walk.context, options.range, index)) return true;
    }

    if (remote_call_computes(walk.context, held, call)) return true;
    if (options.depth >= remote_depth_max) return false;

    const target = remote_call_target(held, options.fn_node, call, options.depth) orelse
        return false;

    return walk.push(&target);
}

fn zig_local_iterates_computed(context: *const Context, range: TokenRange, index: u32) bool {
    assert(context.front.language == .zig);
    assert(index < context.tokens.len);

    const site: Site = .{ .arguments = range, .index = index };
    if (!writes.changes_a_local(context, site)) return false;
    if (index < 2) return false;
    if (!context.tokens[index - 1].is_punctuation(.dot)) return false;

    const value = writes.value_of(context, context.tokens[index - 2].span()) orelse return false;
    const call = value.as_call() orelse return false;
    const held: RemoteHeld = .{
        .front = context.front,
        .from = .empty,
        .local = true,
        .path = context.path,
        .source = context.source,
        .specifier = .empty,
    };

    return remote_call_computes(context, &held, call);
}

fn remote_call_computes(
    context: *const Context,
    held: *const RemoteHeld,
    call: View.Call,
) bool {
    assert(call.view.category() == .call);
    assert(held.source.len <= std.math.maxInt(u32));

    const callee = call.callee() orelse return false;
    var path = scan.trim_ascii(callee.text(held.source));

    for (0..4) |_| {
        if (std.mem.findScalarLast(u8, path, '.')) |separator| {
            const name = path[separator + 1 ..];
            if (name.len == 0) return false;
            if (separator == 0) return false;
            if (scan.word_in(&standard_writers, name)) return false;
            if (support.is_mutating_name(context, name)) return false;
            return remote_names_computing_namespace(held, path[0..separator]);
        }

        const value = remote_top_level_alias(held, path) orelse return false;

        path = scan.trim_ascii(value.text(held.source));
    }

    return false;
}

fn remote_names_computing_namespace(held: *const RemoteHeld, path: []const u8) bool {
    assert(path.len > 0);
    assert(held.source.len <= std.math.maxInt(u32));

    var current = path;

    for (0..4) |_| {
        if (std.mem.cutPrefix(u8, current, standard_prefix)) |namespace| {
            return scan.word_in(&computing_namespaces, namespace);
        }

        const value = remote_top_level_alias(held, current) orelse return false;

        current = scan.trim_ascii(value.text(held.source));
    }

    return false;
}

fn remote_top_level_alias(held: *const RemoteHeld, name: []const u8) ?View {
    assert(name.len > 0);
    assert(held.front.node_count() > 0);

    const root = held.front.root() orelse return null;

    return remote_member_value(held, root, name);
}

fn remote_call_target(
    held: *const RemoteHeld,
    fn_node: ?u32,
    call: View.Call,
    depth: u32,
) ?RemoteItem {
    assert(call.view.category() == .call);
    assert(depth <= remote_depth_max);
    if (fn_node) |owner| assert(owner < held.front.node_count());

    const callee = call.callee() orelse return null;
    const callee_text = scan.trim_ascii(callee.text(held.source));

    if (remote_import_specifier(callee_text)) |specifier| {
        if (!std.mem.endsWith(u8, specifier, zig_extension)) return null;

        const from_copy = PathText.from(held.path) orelse return null;
        const specifier_copy = PathText.from(specifier) orelse return null;
        const symbol = NameText.from(remote_import_suffix(callee_text)) orelse return null;

        return .{
            .depth = depth + 1,
            .from = from_copy,
            .node = null,
            .scope = 0,
            .specifier = specifier_copy,
            .symbol = symbol,
        };
    }

    const named = call.name_token() orelse return null;
    const method_name = held.token_text(named);
    const scope = remote_enclosing_container(held, call.view);
    const symbol = remote_call_symbol(held, fn_node, call, method_name) orelse return null;

    return .{
        .depth = depth + 1,
        .from = held.from,
        .node = null,
        .scope = scope,
        .specifier = held.specifier,
        .symbol = symbol,
    };
}

fn remote_call_symbol(
    held: *const RemoteHeld,
    fn_node: ?u32,
    call: View.Call,
    method_name: []const u8,
) ?NameText {
    assert(call.view.category() == .call);
    assert(method_name.len > 0);
    if (fn_node) |owner| assert(owner < held.front.node_count());

    const receiver = call.receiver() orelse return NameText.from(method_name);
    const text = scan.trim_ascii(receiver.text(held.source));
    if (text.len == 0) return null;

    if (fn_node) |owner| {
        const dot = std.mem.findScalar(u8, text, '.');
        const head = if (dot) |at| text[0..at] else text;

        if (remote_local_type(
            held,
            .{ .before_offset = call.view.span().offset, .fn_node = owner },
            head,
        )) |typed| {
            const tail = if (dot) |at| text[at + 1 ..] else "";

            if (std.mem.eql(u8, typed, this_call)) {
                return NameText.joined(&.{ .head = tail, .tail = method_name });
            }

            const prefix = NameText.joined(&.{ .head = typed, .tail = tail }) orelse return null;

            return NameText.joined(&.{ .head = prefix.slice(), .tail = method_name });
        }
    }

    if (!is_zig_name_path(text)) return null;
    return NameText.joined(&.{ .head = text, .tail = method_name });
}

fn remote_local_type(
    held: *const RemoteHeld,
    options: struct {
        before_offset: u32,
        fn_node: u32,
    },
    name: []const u8,
) ?[]const u8 {
    assert(options.fn_node < held.front.node_count());
    assert(name.len > 0);

    const fn_view = held.front.view(options.fn_node) orelse return null;
    const function = fn_view.as_function() orelse return null;
    var parameters = function.parameters();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;
        const parameter_name = parameter.name orelse continue;
        if (!std.mem.eql(u8, held.token_text(parameter_name), name)) continue;

        const span = parameter.type_span orelse return null;

        return zig_type_name(held.span_text(span));
    }

    const body = function.body() orelse return null;
    const declarations = held.front.nodes_of(.declaration);
    const start = std.sort.partitionPoint(u32, declarations, body.index(), node_at_or_before);

    for (declarations[start..]) |position| {
        const node = held.front.view(position) orelse break;
        if (node.span().offset >= options.before_offset) break;

        const declaration = node.as_declaration() orelse continue;
        const declaration_name = declaration.name_token() orelse continue;
        if (!std.mem.eql(u8, held.token_text(declaration_name), name)) continue;

        if (declaration.type_of()) |spelled| {
            return zig_type_name(spelled.text(held.source));
        }

        const value = declaration.value() orelse return null;
        if (value.zig.kind() != .field_access) return null;

        const first = value.child_first() orelse return null;

        return zig_type_name(first.text(held.source));
    }

    return null;
}

fn node_at_or_before(limit: u32, node: u32) bool {
    assert(limit < std.math.maxInt(u32));
    assert(node < std.math.maxInt(u32));

    return node <= limit;
}

fn remote_takes_a_pointer(
    held: *const RemoteHeld,
    fn_view: View,
    function: View.Function,
) bool {
    assert(fn_view.category() == .function);
    assert(fn_view.index() < held.front.node_count());
    assert(function.view.index() == fn_view.index());

    var parameters = function.parameters();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse return false;
        const spelled = parameter.type_of orelse return true;
        if (remote_type_is_writable(held, &.{ .scope = fn_view, .spelled = spelled })) return true;
    }

    return true;
}

fn remote_type_is_writable(
    held: *const RemoteHeld,
    options: *const struct {
        scope: View,
        spelled: View,
    },
) bool {
    assert(options.spelled == .zig);
    assert(options.scope.index() < held.front.node_count());

    var types: [remote_type_count_max]View = undefined;
    var count: u32 = 1;

    types[0] = options.spelled;

    for (0..remote_type_count_max) |slot| {
        if (slot == count) return false;

        const current = types[slot];
        if (remote_type_contains_anytype(held, current)) return true;

        if (!remote_scan_type_nodes(
            held,
            &.{ .scope = options.scope, .type_view = current },
            &types,
            &count,
        )) {
            return true;
        }
    }

    return true;
}

fn remote_type_contains_anytype(held: *const RemoteHeld, type_view: View) bool {
    assert(type_view.token_end() <= held.front.tokens().len);
    assert(type_view.token_start() <= type_view.token_end());

    const tokens = held.front.tokens();

    for (type_view.token_start()..type_view.token_end()) |position| {
        if (std.mem.eql(u8, held.text_of(tokens[position]), anytype_word)) return true;
    }

    return false;
}

fn remote_scan_type_nodes(
    held: *const RemoteHeld,
    options: *const struct {
        scope: View,
        type_view: View,
    },
    types: *[remote_type_count_max]View,
    count: *u32,
) bool {
    const scope = options.scope;
    const type_view = options.type_view;

    assert(scope.index() < held.front.node_count());
    assert(type_view.index() < held.front.node_count());
    assert(count.* <= remote_type_count_max);

    const end = type_view.span().end();
    var node_index = type_view.index();

    for (0..held.front.node_count() + 1) |_| {
        if (node_index >= held.front.node_count()) return true;

        const node = held.front.view(node_index) orelse return true;
        if (node.span().offset >= end) return true;

        if (node.zig.kind() == .ptr_type) {
            const target = node.children().last() orelse return false;

            if (!remote_pointer_is_const(held, &.{ .pointer = node, .target = target })) {
                return false;
            }

            node_index = target.index();

            continue;
        }

        if (node.category() == .name) {
            const name = scan.trim_ascii(node.text(held.source));

            if (remote_alias_type_value(held, scope, name)) |aliased| {
                if (count.* == remote_type_count_max) return false;

                types[count.*] = aliased;
                count.* += 1;
            }
        }

        node_index += 1;
    }

    return false;
}

fn remote_pointer_is_const(
    held: *const RemoteHeld,
    options: *const struct {
        pointer: View,
        target: View,
    },
) bool {
    const pointer = options.pointer;
    const target = options.target;

    assert(pointer.index() < target.index());
    assert(pointer.token_start() < target.token_start());

    const tokens = held.front.tokens();
    var depth: u32 = 0;

    for (pointer.token_start()..target.token_start()) |position| {
        const token = tokens[position];

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth == 0) {
            if (token.is_keyword(.constant)) return true;
        }
    }

    return false;
}

fn remote_alias_type_value(held: *const RemoteHeld, scope: View, name: []const u8) ?View {
    assert(scope.index() < held.front.node_count());
    assert(name.len <= held.source.len);

    if (name.len == 0) return null;

    const owner = remote_declaring_scope(held, scope, name) orelse return null;
    const value = remote_member_value(held, owner, name) orelse return null;

    return switch (value.category()) {
        .name, .type => value,
        else => null,
    };
}

fn remote_assignment_is_local(
    held: *const RemoteHeld,
    options: *const struct {
        assignment: View,
        body: View,
    },
) bool {
    const assignment = options.assignment;
    const body = options.body;

    assert(assignment.category() == .assignment);
    assert(body.index() < assignment.index());

    const target = assignment.child_first() orelse return false;
    if (target.zig.kind() != .identifier_node) return false;

    const name = scan.trim_ascii(target.text(held.source));
    if (std.mem.eql(u8, name, "_")) return true;

    for (body.index() + 1..assignment.index()) |position| {
        const node = held.front.view(@intCast(position)) orelse break;
        const declaration = node.as_declaration() orelse continue;
        if (!declaration.is_mutable()) continue;

        const declaration_name = declaration.name_token() orelse continue;
        if (std.mem.eql(u8, held.token_text(declaration_name), name)) return true;
    }

    return false;
}

fn remote_enclosing_container(held: *const RemoteHeld, node: View) u32 {
    assert(node.index() < held.front.node_count());
    assert(held.front.node_count() > 0);

    var current = node;

    for (0..remote_step_max) |_| {
        const above = current.parent() orelse return 0;

        if (above.as_container() != null) return above.index();
        if (above.category() == .file) return above.index();

        current = above;
    }

    return 0;
}

fn remote_declaring_scope(held: *const RemoteHeld, start: View, name: []const u8) ?View {
    assert(start.index() < held.front.node_count());
    assert(name.len > 0);

    var current = start;

    for (0..remote_step_max) |_| {
        if (remote_member_function(held, current, name) != null) return current;
        if (remote_member_value(held, current, name) != null) return current;
        if (remote_member_field_type(held, current, name) != null) return current;

        current = current.parent() orelse return null;
    }

    return null;
}

fn remote_member_function(held: *const RemoteHeld, scope: View, name: []const u8) ?u32 {
    assert(scope.index() < held.front.node_count());
    assert(name.len > 0);

    switch (member_index.member_named(held.front, scope, name)) {
        .absent => return null,
        .node => |node| {
            if (node.as_function() != null) return node.index();
            if (node.as_declaration() != null) return null;
        },
        .unindexed => {},
    }

    var children = scope.children_of(.function);

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        const function = child.as_function() orelse continue;
        const named = function.name_token() orelse continue;
        if (std.mem.eql(u8, held.token_text(named), name)) return child.index();
    }

    return null;
}

fn remote_member_value(held: *const RemoteHeld, scope: View, name: []const u8) ?View {
    assert(scope.index() < held.front.node_count());
    assert(name.len > 0);

    switch (member_index.member_named(held.front, scope, name)) {
        .absent => return null,
        .node => |node| {
            if (node.as_declaration()) |declaration| return declaration.value();
            if (node.as_function() != null) return null;
        },
        .unindexed => {},
    }

    var children = scope.children_of(.declaration);

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        const declaration = child.as_declaration() orelse continue;
        const named = declaration.name_token() orelse continue;
        if (std.mem.eql(u8, held.token_text(named), name)) return declaration.value();
    }

    return null;
}

fn remote_member_field_type(held: *const RemoteHeld, scope: View, name: []const u8) ?[]const u8 {
    assert(scope.index() < held.front.node_count());
    assert(name.len > 0);

    const container = scope.as_container() orelse return null;
    if (member_index.member_named(held.front, scope, name) == .absent) return null;

    var fields = container.fields();

    for (0..fields.remaining) |_| {
        const child = fields.next() orelse return null;
        const field = child.as_field() orelse continue;
        const named = field.name_token() orelse continue;
        if (!std.mem.eql(u8, held.token_text(named), name)) continue;

        const typed = field.type_of() orelse return null;

        return scan.trim_ascii(typed.text(held.source));
    }

    return null;
}

fn remote_import_specifier(spelled: []const u8) ?[]const u8 {
    assert(spelled.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, spelled, import_builtin)) return null;

    const open_quote = std.mem.findScalar(u8, spelled[import_builtin.len..], '"') orelse
        return null;

    const start = import_builtin.len + open_quote + 1;
    const length = std.mem.findScalar(u8, spelled[start..], '"') orelse return null;

    assert(start + length < spelled.len);

    if (length == 0) return null;
    return spelled[start .. start + length];
}

fn remote_import_suffix(spelled: []const u8) []const u8 {
    assert(std.mem.startsWith(u8, spelled, import_builtin));
    assert(spelled.len > import_builtin.len);

    const close = std.mem.findScalar(u8, spelled, ')') orelse return "";
    const after = scan.trim_ascii(spelled[close + 1 ..]);
    if (std.mem.startsWith(u8, after, ".")) return scan.trim_ascii(after[1..]);
    return "";
}

fn zig_type_name(spelled: []const u8) ?[]const u8 {
    assert(spelled.len <= std.math.maxInt(u32));

    var rest = scan.trim_ascii(spelled);

    for (0..16) |_| {
        if (rest.len == 0) return null;

        if (rest[0] == '?') {
            rest = scan.trim_ascii(rest[1..]);

            continue;
        }

        if (rest[0] == '*') {
            rest = scan.trim_ascii(rest[1..]);

            continue;
        }

        if (zig_cut_type_qualifier(rest)) |after| {
            rest = scan.trim_ascii(after);

            continue;
        }

        break;
    }

    assert(rest.len <= spelled.len);

    if (std.mem.eql(u8, rest, this_call)) return rest;
    if (is_zig_name_path(rest)) return rest;
    return null;
}

fn zig_cut_type_qualifier(rest: []const u8) ?[]const u8 {
    assert(rest.len > 0);
    assert(!scan.is_ascii_whitespace(rest[0]));

    const keywords = [_][]const u8{ "allowzero", "const", "volatile" };

    for (keywords) |word| {
        if (!std.mem.startsWith(u8, rest, word)) continue;
        if (rest.len == word.len) continue;
        if (scan.is_identifier_part(rest[word.len])) continue;
        return rest[word.len..];
    }

    const calls = [_][]const u8{ "addrspace(", "align(" };

    for (calls) |prefix| {
        if (!std.mem.startsWith(u8, rest, prefix)) continue;

        var depth: u32 = 0;

        for (rest, 0..) |byte, index| {
            if (byte == '(') depth += 1;

            if (byte == ')') {
                depth -|= 1;

                if (depth == 0) return rest[index + 1 ..];
            }
        }

        return null;
    }

    return null;
}

fn is_zig_name_path(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return false;
    if (text[0] == '.') return false;
    if (text[text.len - 1] == '.') return false;
    if (std.mem.find(u8, text, "..") != null) return false;

    for (text) |byte| {
        if (byte == '.') continue;
        if (!scan.is_identifier_part(byte)) return false;
    }

    assert(text.len > 0);

    return !std.ascii.isDigit(text[0]);
}

fn reverses_a_copy(context: *const Context, index: u32) bool {
    assert(index + 1 < context.tokens.len);

    const open = index + 1;
    const tokens = context.tokens;

    assert(tokens[open].is_punctuation(.paren_open));

    if (context.front.language != .python) return false;
    if (!std.mem.eql(u8, context.text(tokens[index]), reverse_name)) return false;

    const close = context.pairs.partner_of(open) orelse return false;
    if (stream.significant_next(tokens, .{ .from = open + 1, .until = close }) != null) return true;
    if (reaches_a_manager(context, index)) return true;

    const call = writes.owner_at(context, tokens[open].offset) orelse return false;
    if (call.category() != .call) return false;
    return is_read_as_a_value(context, call);
}

fn arity_rules_out_a_mutation(context: *const Context, index: u32) bool {
    assert(index + 1 < context.tokens.len);
    assert(context.tokens[index + 1].is_punctuation(.paren_open));

    if (index == 0) return false;
    if (!context.tokens[index - 1].is_punctuation(.dot)) return false;

    const name = context.text(context.tokens[index]);

    assert(name.len > 0);

    switch (context.front.language) {
        .python => {
            const count = argument_count(context, index + 1) orelse return false;
            if (count > 0) return false;
            return scan.word_in(&empty_call_readers, name);
        },
        .css, .go, .javascript, .markup, .odin, .rust, .typescript, .zig => return false,
    }
}

fn argument_count(context: *const Context, open: u32) ?u32 {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    const tokens = context.tokens;
    const close = context.pairs.partner_of(open) orelse return null;
    const depth = context.pairs.depth_of(open) + 1;

    assert(close > open);

    if (stream.significant_next(tokens, .{ .from = open + 1, .until = close }) == null) return 0;

    var count: u32 = 1;

    for (open + 1..close) |position| {
        if (context.pairs.depth_of(@intCast(position)) != depth) continue;
        if (!tokens[position].is_punctuation(.comma)) continue;

        if (stream.significant_next(tokens, .{
            .from = @intCast(position + 1),
            .until = close,
        }) == null) continue;

        count += 1;
    }

    assert(count <= close - open);

    return count;
}

fn reaches_a_manager(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const depth = context.pairs.depth_of(index);
    const first = context.pairs.receiver_start(index);
    const tokens = context.tokens;

    assert(first <= index);

    for (first + 1..index) |position| {
        if (context.pairs.depth_of(@intCast(position)) != depth) continue;
        if (!tokens[position - 1].is_punctuation(.dot)) continue;
        if (scan.word_in(&manager_names, context.text(tokens[position]))) return true;
    }

    return false;
}

fn is_read_as_a_value(context: *const Context, call: View) bool {
    assert(call.category() == .call);

    var ancestors = call.ancestors();
    var child = call;

    for (0..call.index()) |_| {
        const parent = ancestors.next() orelse return false;

        const kind = switch (parent) {
            .python => |held| held.kind(),
            .go, .javascript, .odin, .rust, .zig => return false,
        };

        switch (kind) {
            .attribute, .bin_op, .starred, .subscript => return true,
            .call => return is_passed_as_a_value(context, &.{ .passed = child, .view = parent }),
            .compare => return !stands_beside_none(context, parent.children(), child),
            .comprehension => return follows_membership(context, child),
            .keyword, .parenthesized => {},
            else => return false,
        }

        assert(parent.index() < child.index());

        child = parent;
    }

    return false;
}

fn is_passed_as_a_value(
    context: *const Context,
    options: *const struct {
        passed: View,
        view: View,
    },
) bool {
    const passed = options.passed;
    const view = options.view;

    assert(view.category() == .call);
    assert(view.index() < passed.index());

    const call = view.as_call() orelse return false;
    const position = call.name_token() orelse return true;
    const name = context.tokens[position];
    if (!name.is_keyword(.assert)) return true;

    for (truth_suffixes) |suffix| {
        if (std.ascii.endsWithIgnoreCase(context.text(name), suffix)) return false;
    }

    const arguments = call.arguments();
    if (arguments.count() < 2) return false;
    return !stands_beside_none(context, arguments, passed);
}

fn stands_beside_none(context: *const Context, siblings: View.Children, read: View) bool {
    assert(read.span().end() <= context.source.len);
    assert(siblings.remaining > 0);

    var rest = siblings;

    for (0..siblings.remaining) |_| {
        const sibling = rest.next() orelse return false;
        if (sibling.index() == read.index()) continue;
        if (std.mem.eql(u8, sibling.text(context.source), none_word)) return true;
    }

    return false;
}

fn follows_membership(context: *const Context, iterated: View) bool {
    assert(iterated.span().end() <= context.source.len);

    const start = iterated.token_start();

    assert(start < context.tokens.len);

    if (start == 0) return false;
    return std.mem.eql(u8, context.text(context.tokens[start - 1]), membership_word);
}

test "a zig expectation called through a file alias is an assertion" {
    const source = "const expect = std.testing.expect;\n\nfn f(list: *List) !void {\n" ++
        "    try expect(list.pop() != null);\n}\n";

    const unaliased = "fn f(list: *List) !void {\n    try expect(list.pop() != null);\n}\n";

    try expect_mention(.zig, &.{ .part = "pop", .source = source });
    try testing.expect_quiet(@This(), .zig, unaliased);
}

fn expect_count(language: Language, source: []const u8, count: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(count <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != count) findings.print();

    try std.testing.expectEqual(count, findings.count());
}

fn expect_mention(
    language: Language,
    options: *const struct {
        part: []const u8,
        source: []const u8,
    },
) !void {
    assert(languages.linted_set.contains(language));
    assert(options.source.len > 0);
    assert(options.part.len > 0);

    var findings = try testing.analyze(@This(), language, options.source);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), options.part) != null);
}

test "an assignment inside an assertion is reported" {
    try expect_count(.rust, "fn f() {\n    debug_assert!(count = 1);\n}\n", 1);
}

test "a named option after the compared values is no assignment" {
    const source = "fn f() {\n    assert_relative_eq!(a, b, epsilon = 1e-6);\n" ++
        "    assert_abs_diff_eq!(a.x, b.x, epsilon = 0.01, max_relative = 0.1);\n" ++
        "    assert!(ready, \"{name}\", name = label);\n}\n";

    const compared = "fn f() {\n    assert_eq!(a, b = 1);\n" ++
        "    debug_assert!(count = 1, \"x\");\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, compared, 2);
}

test "a call in a block that leaves the function runs instead of the assertion" {
    const leaving = "const std = @import(\"std\");\n\ntest \"lookup\" {\n" ++
        "    const id: ?u8 = find();\n" ++
        "    try std.testing.expectEqual(@as(u8, 1), id orelse {\n" ++
        "        std.debug.print(\"got null\\n\", .{});\n" ++
        "        return error.TestExpectedEqual;\n    });\n}\n";

    const yielding = "const std = @import(\"std\");\n\ntest \"lookup\" {\n" ++
        "    const id: ?u8 = find();\n" ++
        "    try std.testing.expectEqual(@as(u8, 1), id orelse fallback: {\n" ++
        "        std.debug.print(\"got null\\n\", .{});\n" ++
        "        break :fallback 0;\n    });\n}\n";

    try testing.expect_quiet(@This(), .zig, leaving);
    try expect_count(.zig, yielding, 1);
}

test "a mutating call inside an assertion is reported" {
    try expect_mention(.rust, &.{
        .part = "push",
        .source = "fn f() {\n    debug_assert!(queue.push(1));\n}\n",
    });
}

test "a reading assertion is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn f() {\n    debug_assert!(queue.len() > 0);\n}\n");
}

test "an assertion that survives a release is reported too" {
    try expect_mention(.rust, &.{
        .part = "release builds",
        .source = "fn f() {\n    assert!(queue.push(1));\n}\n",
    });

    const zig = "test \"f\" {\n    try std.testing.expect(list.pop() > 0);\n}\n";

    try expect_count(.zig, zig, 1);
}

test "a python statement assertion is reached" {
    try expect_count(.python, "def f(items):\n    assert items.append(1)\n", 1);
}

test "a zig field initializer is not an assignment" {
    const source = "fn f() void {\n    assert(std.meta.eql(x, .{ .value = 1, .other = 2 " ++
        "}));\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a typed zig literal initializes its fields" {
    const source = "fn f() void {\n    try testing.expectEqual(Value{ .key = 2, .value = 2 " ++
        "}, held);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a dotted assignment target is a mutation" {
    const javascript = "function f(values) {\n    assert(values.length = 0);\n}\n";

    try expect_count(.javascript, javascript, 1);

    const go = "func f(s *S) {\n\tassert(func() bool { s.count += 1; return true }())\n}\n";

    try expect_count(.go, go, 1);

    const rust = "fn f(s: &mut S) {\n    debug_assert!({ s.count = 1; true });\n}\n";

    try expect_count(.rust, rust, 1);
}

test "a callback a synchronous iterator runs is read" {
    const source = "function f(values) {\n    assert(values.filter((v) => v.count++ > " ++
        "0).length);\n}\n";

    try expect_count(.javascript, source, 1);

    const deferred = "function f(values) {\n    assert(later((v) => v.count++ > 0));\n}\n";

    try testing.expect_quiet(@This(), .javascript, deferred);
}

test "a channel receive inside an assertion is reported" {
    try expect_count(.go, "func f(done chan int) {\n\tassert(<-done > 0)\n}\n", 1);
}

test "an await inside an assertion is reported" {
    try expect_count(.javascript, "async function f(task) {\n    assert(await task);\n}\n", 1);
}

test "a mutation inside a nested assertion is reported once" {
    const inner = "fn f(rd: &mut Reader) {\n" ++
        "    assert_eq!(assert_ok!(rd.read(&mut []).await), 0);\n}\n";

    const both = "fn g() {\n" ++
        "    assert_ok!(spawn(async { assert_ok!(task.await) }).await);\n}\n";

    const listed = "fn h(tx: &Sender) {\n" ++
        "    assert!(assert_ok!(tx.reserve_many(0).await).next().is_none());\n}\n";

    try testing.expect_anchors(@This(), .rust, inner, &.{.{ 2, 27 }});
    try testing.expect_anchors(@This(), .rust, both, &.{ .{ 2, 16 }, .{ 2, 41 } });
    try testing.expect_anchors(@This(), .rust, listed, &.{ .{ 2, 13 }, .{ 2, 24 } });
}

test "an awaited call in a macro body is anchored at the receiver before its metavariable" {
    const source = "macro_rules! check {\n    ($read:ident) => {\n" ++
        "        assert_eq!(reader.$read().await.unwrap(), 1);\n    };\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 3, 20 }});
}

test "a zig enum literal named await inside an assertion is quiet" {
    const source = "fn f(kind: Kind) void {\n    assert(kind != .await);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "the added mutation names are reached" {
    try expect_count(.python, "def f(items):\n    assert next(items)\n", 1);

    const rust = "fn f(held: &Mutex<u32>) {\n    debug_assert!(held.lock().is_ok());\n}\n";

    try expect_count(.rust, rust, 1);
    try expect_count(.go, "func f(m map[int]int) {\n\tassert(delete(m, 1))\n}\n", 1);
}

test "a compound assignment inside an assertion is reported" {
    try expect_count(.rust, "fn f() {\n    debug_assert!(count += 1);\n}\n", 1);
}

test "an increment inside an assertion is reported" {
    const source = "func f() {\n\tassert(func() bool { count++; return true }())\n}\n";

    try expect_count(.go, source, 1);
}

test "a zig concatenation inside an assertion is not an increment" {
    const source = "test \"t\" {\n    try std.testing.expectEqual(3, f(word ++ \" = 1\"));\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a decrement inside an assertion is reported" {
    const source = "func f() {\n\tassert(func() bool { count--; return true }())\n}\n";

    try expect_count(.go, source, 1);
}

test "a comparison inside an assertion is not an assignment" {
    const sources = [_][]const u8{
        "fn f() {\n    debug_assert!(count >= 1);\n}\n",
        "fn f() {\n    debug_assert!(count <= 1);\n}\n",
        "fn f() {\n    debug_assert!(count == 1);\n}\n",
        "fn f() {\n    debug_assert!(count != 1);\n}\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(@This(), .rust, source);
    }
}

test "a named argument is not an assignment" {
    const sources = [_][]const u8{
        "def f(items):\n    assert helper(count = 1)\n",
        "def f(items):\n    assert helper(items, count = 1)\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "an odin named argument is not an assignment" {
    const named = "package p\n\nf :: proc(items: []int, loc := #caller_location) {\n" ++
        "\tassert(len(items) > 0, loc=loc)\n\tassert(condition=len(items) > 0)\n}\n";

    const mutating = "package p\n\nf :: proc(items: ^[dynamic]int) {\n" ++
        "\tassert(pop(items) > 0)\n}\n";

    try testing.expect_quiet(@This(), .odin, named);
    try expect_count(.odin, mutating, 1);
}

test "a dotted target in a python call is a mutation" {
    try expect_count(.python, "def f(items):\n    assert helper(items.count = 1)\n", 1);
}

test "a one byte operator is not an assignment" {
    const source = "fn helper() {\n    let a = 1;\n    debug_assert!(a + 1 > 0);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a switch prong arrow is not an assignment" {
    const source = "fn helper(kind: Kind) void {\n    std.debug." ++ "assert(switch (kind) {\n" ++
        "        .a => true,\n        else => false,\n    });\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a bracketed binding is not a named argument" {
    try expect_mention(.python, &.{
        .part = "changes state",
        .source = "def helper():\n    assert [item := 1]\n",
    });

    try testing.expect_quiet(@This(), .python, "def helper():\n    assert work(count = 1)\n");
}

test "a lambda default is not a mutation" {
    const quiet = "def helper():\n    assert (lambda x = 1: x)(2)\n" ++
        "    assert run(lambda x=1: x)\n    assert run(lambda y, x=1: x)\n";

    const mutating = "def helper(items):\n    assert run(lambda x=items.pop(): x)\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_mention(.python, &.{ .part = "pop", .source = mutating });
}

test "a mutating call is reported with its own arguments" {
    const source = "fn helper() {\n    debug_assert!(clear());\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    const span = findings.span(0);

    try std.testing.expectEqualStrings("clear()", source[span.offset..span.end()]);
}

test "a python function named like a mutating method is no mutation" {
    const source = "from django.urls import reverse\n\n\ndef f(self, items, values):\n" ++
        "    self.assertEqual(reverse(\"login\"), \"/login/\")\n    assert next(items)\n" ++
        "    assert values.reverse()\n";

    try expect_count(.python, source, 2);
}

test "a python function declared with an assertion's name is no assertion" {
    const source = "def assert_equal(a: object, b: object, fmt: str = \"{} != {}\") -> None:\n" ++
        "    pass\n\n\ndef f(items):\n    assert_equal(items.pop(), 1)\n";

    try expect_count(.python, source, 1);
}

test "a python call through an imported module is no mutating method" {
    const source = "import numpy as np\nimport flask, heapq\n\n\ndef f(arr, values):\n" ++
        "    assert_equal(np.sort(arr), np.add(arr, 1))\n    assert heapq.pop(values)\n" ++
        "    assert flask.g.pop(\"bar\")\n    assert values.sort()\n";

    try expect_count(.python, source, 2);
}

test "a python keyword argument named match is no assignment" {
    const source = "def f(tm, msg):\n    with tm.assert_produces_warning(\n        Warning,\n" ++
        "        match=msg,\n    ):\n        pass\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a walrus inside a call is not a named argument" {
    try expect_count(.python, "def f(h):\n    assert helper(count := len(h))\n", 1);
}

test "an operator closed by an equals sign reads as an assignment" {
    try expect_count(.javascript, "function f(a, b) {\n    assert(a ||= b);\n}\n", 1);
}

test "an inclusive range is not an assignment" {
    try testing.expect_quiet(@This(), .rust, "fn f() {\n    assert!((1..=5).contains(&0));\n}\n");
}

test "a named argument of a macro inside an assertion is not an assignment" {
    const sources = [_][]const u8{
        "fn f(x: u32) {\n    assert_eq!(format!(\"{x}\", x = x), \"1\");\n}\n",
        "fn f(cmd: Cmd) {\n    assert!(complete!(cmd, \"a\", current_dir = None).is_empty());\n}\n",
        "fn f() {\n    assert!(check![limit = 4]);\n}\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(@This(), .rust, source);
    }
}

test "a binding the assertion's own block declares changes nothing outside it" {
    const rust = "fn f(cap: Captures) {\n    assert_eq!((0, 3), {\n        let m = " ++
        "cap.get(0).unwrap();\n        (m.start(), m.end())\n    });\n}\n";

    const typed = "fn f() {\n    assert_eq!(parse(), {\n        let (set, union): (S, U) = " ++
        "(S {}, U {});\n        Ok((set, union))\n    });\n}\n";

    const zig = "fn f() void {\n    assert(blk: {\n        const held = g();\n        " ++
        "break :blk held > 0;\n    });\n}\n";

    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .rust, typed);
    try testing.expect_quiet(@This(), .zig, zig);
}

test "an assertion that opens on an assignment is reported" {
    try expect_count(.python, "def f():\n    assert = 1\n", 1);
    try expect_count(.python, "def f():\n    assert += 1\n", 1);
}

test "a group opened before an assertion ends the declaration scan" {
    try expect_count(.python, "(assert x) = 1\n", 1);
}

test "a binding that mutates or a reassignment inside an assertion is reported" {
    const popped = "fn f(queue: &mut Q) {\n    debug_assert!({\n        let held = " ++
        "queue.pop();\n        held.is_some()\n    });\n}\n";

    const reassigned = "fn f(total: &mut u32) {\n    debug_assert!({\n        let held = 1;\n" ++
        "        *total = held;\n        true\n    });\n}\n";

    try expect_mention(.rust, &.{ .part = "pop", .source = popped });
    try expect_count(.rust, reassigned, 1);
}

test "an assignment beside a macro inside an assertion is reported" {
    const sources = [_][]const u8{
        "fn f() {\n    debug_assert!(count = 1, \"{}\", format!(\"{x}\", x = 2));\n}\n",
        "fn f(s: &mut S) {\n    debug_assert!(check!(s.count = 1));\n}\n",
        "fn f() {\n    debug_assert!(check!({ count = 1; true }));\n}\n",
        "fn f() {\n    debug_assert!(!(count = 1));\n}\n",
    };

    for (sources) |source| {
        try expect_count(.rust, source, 1);
    }
}

test "a file-local method that takes a shared receiver reads state" {
    const shared = "impl Strategy {\n    fn next(&self) -> usize {\n        self.size\n" ++
        "    }\n}\n\nfn f(strategy: &Strategy) {\n    assert_eq!(strategy.next(), 8192);\n}\n";

    const exclusive = "impl Strategy {\n    fn next(&mut self) -> usize {\n        self.size\n" ++
        "    }\n}\n\nfn f(strategy: &mut Strategy) {\n    assert_eq!(strategy.next(), 8192);\n}\n";

    const foreign = "fn f(lines: &mut Lines) {\n    assert!(lines.next().is_some());\n}\n";

    try testing.expect_quiet(@This(), .rust, shared);
    try expect_count(.rust, exclusive, 1);
    try expect_count(.rust, foreign, 1);
}

test "a zig assertion called through a renamed alias is an assertion" {
    const renamed = "const std = @import(\"std\");\nconst check = std.debug.assert;\n\n" ++
        "fn f(list: *std.ArrayList(u32)) void {\n    check(list.pop() != null);\n}\n";

    const expectation = "const std = @import(\"std\");\nconst ok = std.testing.expect;\n\n" ++
        "test \"pop\" {\n    var list: std.ArrayList(u32) = .empty;\n" ++
        "    try ok(list.pop() == null);\n}\n";

    const unrelated = "const std = @import(\"std\");\nconst check = validate;\n\n" ++
        "fn validate(condition: bool) void {\n    _ = condition;\n}\n\n" ++
        "fn f(list: *std.ArrayList(u32)) void {\n    check(list.pop() != null);\n}\n";

    try expect_mention(.zig, &.{ .part = "pop", .source = renamed });
    try expect_mention(.zig, &.{ .part = "pop", .source = expectation });
    try testing.expect_quiet(@This(), .zig, unrelated);
}

test "a zig builtin that writes memory inside an assertion is reported" {
    const preamble = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n";

    const atomic = preamble ++ "fn add(count: *u32) void {\n" ++
        "    assert(@atomicRmw(u32, count, .Add, 1, .seq_cst) == 0);\n}\n";

    const exchange = preamble ++ "fn swap(count: *u32) void {\n" ++
        "    assert(@cmpxchgStrong(u32, count, 0, 1, .seq_cst, .seq_cst) == null);\n}\n";

    const labelled = preamble ++ "fn clear(buffer: []u8) void {\n    assert(blk: {\n" ++
        "        @memset(buffer, 0);\n        break :blk true;\n    });\n}\n";

    try expect_mention(.zig, &.{ .part = "@atomicRmw", .source = atomic });
    try expect_mention(.zig, &.{ .part = "@cmpxchgStrong", .source = exchange });
    try expect_mention(.zig, &.{ .part = "@memset", .source = labelled });
}

test "a zig standard library method that writes inside an assertion is reported" {
    const preamble = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n";

    const put = preamble ++
        "fn put(map: *std.AutoHashMapUnmanaged(u32, u32), gpa: std.mem.Allocator) !void {\n" ++
        "    assert(!(try map.getOrPut(gpa, 1)).found_existing);\n}\n";

    const own = preamble ++ "fn own(list: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {\n" ++
        "    assert((try list.toOwnedSlice(gpa)).len == 0);\n}\n";

    const take = preamble ++ "fn take(reader: *std.Io.Reader) !void {\n" ++
        "    assert(try reader.takeByte() == 0);\n}\n";

    try expect_mention(.zig, &.{ .part = "getOrPut", .source = put });
    try expect_mention(.zig, &.{ .part = "toOwnedSlice", .source = own });
    try expect_mention(.zig, &.{ .part = "takeByte", .source = take });
}

test "a zig queue, list, or bit set that changes inside an assertion is reported" {
    const preamble = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n";

    const deque = preamble ++ "fn take(queue: *std.Deque(u32)) void {\n" ++
        "    assert(queue.popFront() == 1);\n}\n";

    const events = preamble ++ "fn take(events: *Events) void {\n" ++
        "    assert(events.popMin() == 1);\n}\n";

    const list = preamble ++ "fn take(list: *std.DoublyLinkedList) void {\n" ++
        "    assert(list.popFirst() != null);\n}\n";

    const bits = preamble ++ "fn take(bits: *std.StaticBitSet(8)) void {\n" ++
        "    assert(bits.toggleFirstSet() == 1);\n}\n";

    try expect_mention(.zig, &.{ .part = "popFront", .source = deque });
    try expect_mention(.zig, &.{ .part = "popMin", .source = events });
    try expect_mention(.zig, &.{ .part = "popFirst", .source = list });
    try expect_mention(.zig, &.{ .part = "toggleFirstSet", .source = bits });
}

test "a python reverse whose result is read returns a new value" {
    const source = "def f(self, Article, resolver, query, expected, args, **kwargs):\n" ++
        "    self.assertSequenceEqual(Article.objects.order_by(\"x\").reverse(), expected)\n" ++
        "    self.assertQuerySetEqual(Article.objects.reverse()[:2], expected)\n" ++
        "    self.assertSequenceEqual(query.reverse(), list(reversed(expected)))\n" ++
        "    self.assertEqual(resolver.reverse(\"name\", *args, **kwargs), \"/name/\")\n" ++
        "    self.assertEqual(expected, query.order_by(\"x\").reverse().first())\n" ++
        "    self.assertEqual(list(query.reverse()), expected)\n" ++
        "    assert (query.reverse()) == expected\n" ++
        "    assert [item for item in query.reverse()]\n" ++
        "    assert sorted(*query.reverse(), key=query.reverse())\n" ++
        "    assert query.reverse() | expected\n" ++
        "    assert Article.objects.reverse()\n" ++
        "    assert Article._default_manager.all().reverse()\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python reverse that can only be in place is a mutation" {
    const source = "def f(self, values, flag):\n" ++
        "    assert values.reverse()\n" ++
        "    assert not values.reverse()\n" ++
        "    assert flag or values.reverse()\n" ++
        "    assert values.reverse() is None\n" ++
        "    self.assertIsNone(values.reverse())\n" ++
        "    self.assertEqual(values.reverse(), None)\n" ++
        "    self.assertFalse(values.reverse(), \"reversed\")\n" ++
        "    self.assertEqual(None, values.copy(a.objects).reverse(), \"reversed\")\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 2, 12 },
        .{ 3, 16 },
        .{ 4, 20 },
        .{ 5, 12 },
        .{ 6, 23 },
        .{ 7, 22 },
        .{ 8, 22 },
        .{ 9, 28 },
    });
}

test "a python insert or update without arguments cannot change a builtin" {
    const source = "def f(self, t, users, keyed):\n" ++
        "    self.assert_compile(t.insert(), \"INSERT INTO t\")\n" ++
        "    self.assert_compile(t.update().values({\"col1\": 123}), \"UPDATE t\")\n" ++
        "    self.assert_compile(keyed.insert(\n    ), \"INSERT INTO keyed\")\n" ++
        "    assert users.update() is not None\n";

    const mutating = "def f(self, xs, d, v, other):\n" ++
        "    assert xs.insert(0, v)\n" ++
        "    assert d.update(k=1)\n" ++
        "    self.assertIsNone(d.update(other))\n";

    try testing.expect_quiet(@This(), .python, source);
    try expect_count(.python, mutating, 3);
}

test "a rust replace with two arguments returns a new string" {
    const source = "fn f(v: String, text: &str) {\n" ++
        "    assert_eq!(v, text.replace(\"-\", \"_\"));\n" ++
        "    assert_eq!(\n        v,\n" ++
        "        EVERYTHING.replace(\"{{version}}\", env!(\"CARGO_PKG_VERSION\")),\n    );\n}\n";

    const mutating = "fn f(slot: &mut Option<u32>, cell: &Cell<u32>, held: &mut u32) {\n" ++
        "    assert!(slot.replace(2).is_none());\n" ++
        "    assert_eq!(cell.replace(2), 1);\n" ++
        "    assert_eq!(std::mem::replace(held, 5), 1);\n" ++
        "    assert_eq!(mem::replace(held, 5), 1);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try expect_count(.rust, mutating, 4);
}

test "a python replacement field is read as code" {
    const source = "def f(self, items, h, d):\n" ++
        "    assert f\"{items.pop()}\"\n" ++
        "    assert f\"{ items.pop()!r}\" == \"1\"\n" ++
        "    assert t\"{items.pop()}\"\n" ++
        "    self.assertTrue(f\"{items.pop()}\")\n" ++
        "    assert f\"{h:>{items.pop()}}\"\n" ++
        "    assert f\"{f'{items.pop()}'}\"\n" ++
        "    assert f\"{h}{items.pop()=}\"\n" ++
        "    assert f\"a{items.pop():>{h}}b\" \"c\"\n" ++
        "    assert f\"{h!r:{items.pop()}}\"\n" ++
        "    assert rf\"\"\"{\n        items.pop()\n    }\"\"\"\n" ++
        "    assert f\"{[x := 1]}\"\n" ++
        "    assert f\"{h[(y := 1)]}\"\n" ++
        "    assert f\"{d[0].held().pop()}\"\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 2, 15 },
        .{ 3, 16 },
        .{ 4, 15 },
        .{ 5, 24 },
        .{ 6, 19 },
        .{ 7, 18 },
        .{ 8, 18 },
        .{ 9, 16 },
        .{ 10, 20 },
        .{ 12, 9 },
        .{ 14, 16 },
        .{ 15, 18 },
        .{ 16, 15 },
    });
}

test "the text of a python format string is no code" {
    const source = "def f(items, h):\n    assert f\"{h:=5}\"\n    assert f\"{h:{h}=5}\"\n" ++
        "    assert f\"{h=}\"\n    assert f\"{h = }\"\n    assert f\"{h==1}\"\n" ++
        "    assert f\"{h!=1}\"\n    assert f\"{dict(a=1)}\"\n" ++
        "    assert f\"{h:items.pop()}\"\n    assert f\"items.pop()\"\n" ++
        "    assert f\"{{items.pop()}}\"\n    assert t\"{h:=5}\"\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a file-local zig function that can only read its parameters reads state" {
    const members = "const Node = struct {\n    link: ?*Node,\n\n" ++
        "    fn next(node: *const Node) ?*Node {\n        return node.link;\n    }\n\n" ++
        "    fn reset(node: Node) bool {\n        return node.link == null;\n    }\n};\n\n" ++
        "fn f(node: Node) void {\n    assert(node.next() == null);\n" ++
        "    assert(node.reset());\n}\n";

    const generic = "pub fn HeldType(comptime T: type) type {\n    return struct {\n" ++
        "        const Self" ++ " = @This();\n\n        count: T,\n\n" ++
        "        pub fn next(self: *const Self) T {\n            return self.count;\n" ++
        "        }\n\n        pub fn pop(self: Self) T {\n            return self.count;\n" ++
        "        }\n\n        pub fn reset(self: *const @This()) bool {\n" ++
        "            return self.count == 0;\n        }\n\n" ++
        "        pub fn set(noalias self: @This(), comptime U: type) bool {\n" ++
        "            return U == T and self.count == 0;\n        }\n    };\n}\n\n" ++
        "fn f(held: HeldType(u32)) void {\n    assert(held.next() == 1);\n" ++
        "    assert(held.pop() == 1);\n    assert(held.reset());\n    assert(held.set(u32));\n}\n";

    const spelled = "fn read(held: ?*const u32, rest: []const u8) bool {\n" ++
        "    return held == null and rest.len == 0;\n}\n\n" ++
        "fn take(held: *align(@alignOf(*u32)) const volatile u32, rest: [*:0]const u8) bool {\n" ++
        "    return held.* == rest[0];\n}\n\nfn sort(pair: [2]u8, order: enum { up }) bool {\n" ++
        "    return order == .up and pair[0] < pair[1];\n}\n\n" ++
        "fn f(held: *const u32) void {\n    assert(read(held, \"\"));\n" ++
        "    assert(take(held, \"\"));\n" ++
        "    assert(sort(.{ 1, 2 }, .up));\n}\n";

    try testing.expect_quiet(@This(), .zig, members);
    try testing.expect_quiet(@This(), .zig, generic);
    try testing.expect_quiet(@This(), .zig, spelled);
}

test "a file-local zig function that can write through a parameter is a mutation" {
    const functions = [_][]const u8{
        "fn next(node: *Node) u32 {}",
        "fn next(node: ?*Node) u32 {}",
        "fn next(node: *align(4) Node) u32 {}",
        "fn next(node: *align(@alignOf(*const Node)) Node) u32 {}",
        "fn next(node: *const *Node) u32 {}",
        "fn next(nodes: []Node) u32 {}",
        "fn next(nodes: [*c]Node) u32 {}",
        "fn next(nodes: []const *Node) u32 {}",
        "fn next(node: *const Node, into: []u8) u32 {}",
        "fn next(node: anytype) u32 {}",
        "fn next(options: struct { node: *Node }) u32 {}",
        "fn next() u32 {}",
        "fn step(node: *const Node) u32 {}",
        "extern fn next(node: *const Node) u32;",
    };

    const call = "\n\nfn f(node: *Node) void {\n    assert(next(node) == 1);\n}\n";

    inline for (functions) |function| {
        try expect_mention(.zig, &.{ .part = "next", .source = function ++ call });
    }

    const mixed = "const Reader = struct {\n    fn next(reader: *const Reader) u32 {}\n};\n\n" ++
        "const Walker = struct {\n    fn next(walker: *Walker) u32 {}\n};\n\n" ++
        "fn f(walker: *Walker) void {\n    assert(walker.next() == 1);\n" ++
        "    assert(walker.next() == 2);\n}\n";

    try expect_count(.zig, mixed, 2);
}

test "a zig parameter type is read through the aliases the file declares" {
    const types = "const Handle = ?*Node;\nconst Nested = Handle;\n" ++
        "const Reader = *const Node;\nconst Looped = ?Looped;\n\n";

    const writable = [_][]const u8{
        "fn next(node: Handle) u32 {}",
        "fn next(node: ?Nested) u32 {}",
        "fn next(nodes: []const Nested) u32 {}",
        "fn next(options: struct { count: u32, node: Handle }) u32 {}",
        "fn next(node: Looped) u32 {}",
    };

    const call = "\n\nfn f(node: *Node) void {\n    assert(next(node) == 1);\n}\n";

    inline for (writable) |function| {
        try expect_mention(.zig, &.{ .part = "next", .source = types ++ function ++ call });
    }

    const readable = types ++ "fn next(node: Reader) u32 {}" ++ call;

    try testing.expect_quiet(@This(), .zig, readable);
}

test "a rust method reads state when no parameter is an exclusive reference" {
    const shared = [_][]const u8{
        "fn next(&'a self) -> u32",
        "fn next(self: &Self) -> u32",
        "fn next(self: &'a Self, mut held: Vec<u8>, (mut a, mut b): (u8, u8)) -> u32",
        "fn next(&self, held: &Vec<u8>, rest: *const u8) -> u32",
    };

    const exclusive = [_][]const u8{
        "fn next(&'a mut self) -> u32",
        "fn next(mut self) -> u32",
        "fn next(self) -> u32",
        "fn next(self: Pin<&mut Self>) -> u32",
        "fn next(&self, into: &mut Vec<u8>) -> u32",
        "fn next(&self, into: &'a mut Vec<u8>) -> u32",
        "fn next(&self, into: *mut u8) -> u32",
        "fn next(held: &Node) -> u32",
    };

    const call = " { 1 }\n}\n\nfn f(node: &mut Node) {\n    assert_eq!(node.next(), 1);\n}\n";

    inline for (shared) |signature| {
        try testing.expect_quiet(@This(), .rust, "impl<'a> Node {\n    " ++ signature ++ call);
    }

    inline for (exclusive) |signature| {
        try expect_count(.rust, "impl<'a> Node {\n    " ++ signature ++ call, 1);
    }
}

test "a zig call is judged by the method its receiver declares" {
    const types = "const Software = struct {\n" ++
        "    fn update(initial: u32, bytes: []const u8) u32 {\n" ++
        "        return initial + bytes.len;\n    }\n};\n\n" ++
        "const Running = struct {\n    crc: u32,\n\n" ++
        "    fn update(running: *Running, bytes: []const u8) bool {\n" ++
        "        running.crc += 1;\n\n        return bytes.len > 0;\n    }\n\n" ++
        "    fn next(running: *const Running) u32 {\n        return running.crc;\n    }\n};\n\n" ++
        "const Iterator = struct {\n    position: u32,\n\n" ++
        "    fn next(iterator: *Iterator) u32 {\n        iterator.position += 1;\n\n" ++
        "        return iterator.position;\n    }\n};\n\n";

    const reads = "fn check(held: *const Running) void {\n" ++
        "    assert(Software.update(1, \"a\") == 2);\n    assert(held.next() == 1);\n}\n";

    const writing = "fn check(running: *Running, iterator: *Iterator) void {\n" ++
        "    assert(running.update(\"a\"));\n    assert(iterator.next() == 1);\n}\n";

    try testing.expect_quiet(@This(), .zig, types ++ reads);
    try testing.expect_anchors(@This(), .zig, types ++ writing, &.{ .{ 32, 12 }, .{ 33, 12 } });
}

fn analyze_python_at_path(
    imports: *Imports,
    options: *const struct {
        path: []const u8,
        source: []const u8,
    },
) !u32 {
    assert(options.source.len > 0);
    assert(options.path.len > 0);

    var fixture: testing.Fixture = undefined;

    try fixture.init(.python, options.source);
    defer fixture.deinit();

    fixture.context.imports = imports;
    fixture.context.path = options.path;

    var diagnostics: scylla.Diagnostics = try .init(std.testing.allocator, .{
        .related_count_max = testing.limits.diagnostic_count_max,
        .row_count_max = testing.limits.diagnostic_count_max,
        .text_bytes_max = testing.limits.diagnostic_bytes_max,
    });

    defer diagnostics.deinit(std.testing.allocator);

    var sink = Sink.init(&.{
        .applicability = null,
        .code = rule.code,
        .diagnostics = &diagnostics,
        .file = scylla.FileID.of(0),
        .fixable = true,
        .fixes = &fixture.harness.fixes,
        .lines = &fixture.harness.lines,
        .rule_index = 0,
        .severity = rule.severity,
        .suppressions = &fixture.harness.suppressions,
    });

    run(&fixture.context, &sink);

    return diagnostics.count();
}

test "a python keyword argument after a comment is no assignment" {
    const quiet = "def f(self, value):\n" ++
        "    assert check(\n        value,  # The target.\n        count=1,\n    )\n" ++
        "    assert check(\n        # Leading note.\n        count=1,\n    )\n" ++
        "    self.assertTrue(\n        value,  # why\n        msg=\"ok\",\n    )\n";

    const mutating = "def f(items):\n" ++
        "    assert check(\n        items,  # target\n        items.count=1,\n    )\n" ++
        "    assert check(\n        # note\n        (count := 1),\n    )\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, mutating, 2);
}

test "a python from-import module is distinguished from an imported object" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "app");
    try temporary.dir.writeFile(io, .{ .sub_path = "app/__init__.py", .data = "queue = []\n" });

    try temporary.dir.writeFile(io, .{
        .sub_path = "app/storage.py",
        .data = "def read(file):\n    return b\"a\"\n",
    });

    try temporary.dir.writeFile(io, .{ .sub_path = "app/test_storage.py", .data = "" });

    const from = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "app",
        "test_storage.py",
    });

    defer gpa.free(from);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    const modules = "from app import storage\nfrom . import storage as local_storage\n" ++
        "from numpy import ma\n\n\ndef f(file, values):\n" ++
        "    assert storage.read(file) == b\"a\"\n" ++
        "    assert local_storage.read(file) == b\"a\"\n" ++
        "    assert ma.sort(values) is not None\n";

    const objects = "from app import queue\nfrom app.storage import handle\n" ++
        "from flask import g\nfrom app import storage\n\n\ndef f(storage, file):\n" ++
        "    assert queue.pop() == 1\n    assert handle.read() == b\"a\"\n" ++
        "    assert g.pop(\"bar\") == 1\n    assert storage.read(file) == b\"a\"\n";

    const modules_count = try analyze_python_at_path(&imports, &.{
        .path = from,
        .source = modules,
    });

    const objects_count = try analyze_python_at_path(&imports, &.{
        .path = from,
        .source = objects,
    });

    try std.testing.expectEqual(@as(u32, 0), modules_count);
    try std.testing.expectEqual(@as(u32, 4), objects_count);
}

test "a python call on an iterator or value the assertion makes is quiet" {
    const quiet = "def f(ordered, rows, text, values, items):\n" ++
        "    assert next(iter(ordered)) == 1\n" ++
        "    assert next(row for row in rows) == 1\n" ++
        "    assert next((row for row in rows), None) == 1\n" ++
        "    assert next(reversed(ordered)) == 1\n" ++
        "    assert text.split(\"/\").pop() == \"a\"\n" ++
        "    assert sorted(values).pop() == 1\n" ++
        "    assert list(values).pop() == 1\n" ++
        "    assert items.copy().pop() == 1\n" ++
        "    assert [1, 2].pop() == 2\n";

    const mutating = "def f(stream, items, rows):\n" ++
        "    assert next(stream) == 1\n" ++
        "    assert next(iter(stream, None)) == 1\n" ++
        "    assert next(items.pop() for _ in rows) == 1\n" ++
        "    assert items.pop() == 1\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, mutating, 4);
}

test "a python lambda is judged by its callee regardless of argument form" {
    const quiet = "def f(queue, xs):\n" ++
        "    assert queue.later(lambda: xs.pop()) is None\n" ++
        "    assert queue.later(task=lambda: xs.pop()) is None\n" ++
        "    assert queue.later(lambda: list(map(lambda x: xs.pop(), xs))) is None\n";

    const mutating = "def f(xs, seen):\n" ++
        "    assert max(xs, key=lambda x: seen.pop()) == 1\n" ++
        "    assert min(xs, key=lambda x: seen.pop()) == 1\n" ++
        "    assert sorted(xs, key=lambda x: seen.pop())\n" ++
        "    assert list(filter(lambda x: seen.pop(), xs))\n" ++
        "    assert (lambda: seen.pop())() == 1\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, mutating, 5);
}

test "a python assertion reports deque, set, file, builtin, and django writers" {
    const mutating = "def f(queue, seen, handle, obj, form, order, Order):\n" ++
        "    assert queue.appendleft(1) is None\n" ++
        "    assert queue.extendleft([1]) is None\n" ++
        "    assert queue.rotate(1) is None\n" ++
        "    assert seen.difference_update({1}) is None\n" ++
        "    assert seen.intersection_update({1}) is None\n" ++
        "    assert seen.symmetric_difference_update({1}) is None\n" ++
        "    assert handle.readline() == \"a\"\n" ++
        "    assert handle.readlines() == []\n" ++
        "    assert handle.writelines([\"a\"]) is None\n" ++
        "    assert handle.seek(0) == 0\n" ++
        "    assert handle.truncate(0) == 0\n" ++
        "    assert handle.flush() is None\n" ++
        "    assert handle.close() is None\n" ++
        "    assert setattr(obj, \"x\", 1) is None\n" ++
        "    assert delattr(obj, \"x\") is None\n" ++
        "    assert Order.objects.create(name=\"a\").pk\n" ++
        "    assert form.save()\n" ++
        "    assert order.delete()[0] == 1\n" ++
        "    assert Order.objects.bulk_create([]) == []\n" ++
        "    assert Order.objects.get_or_create(name=\"a\")[1]\n" ++
        "    assert Order.objects.update_or_create(name=\"a\")[1]\n";

    const quiet = "def f():\n    assert save(1) == 1\n    assert create(\"a\") == \"a\"\n" ++
        "    assert delete(1) == 1\n";

    try expect_count(.python, mutating, 21);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "a zig assertion reports an unlisted writer of the same file" {
    const preamble = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "var total: u32 = 0;\n\n" ++
        "const Counter = struct {\n    count: u32 = 0,\n\n" ++
        "    fn bump(counter: *Counter) bool {\n        counter.count += 1;\n\n" ++
        "        return counter.count > 0;\n    }\n\n" ++
        "    fn peek(counter: *Counter) bool {\n        return counter.count > 0;\n    }\n};\n\n" ++
        "fn tick() bool {\n    total += 1;\n\n    return total > 0;\n}\n\n" ++
        "fn check_local() bool {\n    var local: Counter = .{};\n\n" ++
        "    return local.bump();\n}\n\n" ++
        "fn touch_global(counter: *Counter) bool {\n    total += 1;\n\n" ++
        "    return counter.count == 0;\n}\n\n";

    const mutating = preamble ++
        "fn f(counter: *Counter) void {\n    assert(counter.bump());\n    assert(tick());\n" ++
        "    assert(blk: {\n        var local: Counter = .{};\n" ++
        "        break :blk touch_global(&local);\n    });\n}\n";

    const quiet = preamble ++
        "fn f(counter: *Counter) void {\n    assert(counter.peek());\n" ++
        "    assert(check_local());\n    assert(blk: {\n        var local: Counter = .{};\n" ++
        "        break :blk local.bump();\n    });\n}\n";

    try expect_count(.zig, mutating, 3);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a zig reader that calls a reading imported method is quiet" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const reading_status = "pub const Tone = enum { idle, ready };\n\n" ++
        "pub const Status = enum {\n    offline,\n    online,\n\n" ++
        "    pub fn tone(status: Status) Tone {\n        return switch (status) {\n" ++
        "            .offline => .idle,\n            .online => .ready,\n        };\n" ++
        "    }\n};\n";

    const writing_status = "var hits: u32 = 0;\npub const Tone = enum { idle, ready };\n\n" ++
        "pub const Status = enum {\n    offline,\n    online,\n\n" ++
        "    pub fn tone(status: Status) Tone {\n        hits += 1;\n\n" ++
        "        return switch (status) {\n            .offline => .idle,\n" ++
        "            .online => .ready,\n        };\n    }\n};\n";

    const action = "const std = @import(\"std\");\n" ++
        "const Status = @import(\"status.zig\").Status;\n" ++
        "\npub const Action = enum {\n    connect,\n    disconnect,\n\n" ++
        "    pub fn toggle(status: Status) Action {\n        return switch (status.tone()) {\n" ++
        "            .idle => .connect,\n            .ready => .disconnect,\n        };\n" ++
        "    }\n};\n\ntest \"toggle\" {\n" ++
        "    try std.testing.expectEqual(Action.connect, Action.toggle(.offline));\n}\n";

    try temporary.dir.writeFile(io, .{ .sub_path = "status.zig", .data = reading_status });
    try temporary.dir.writeFile(io, .{ .sub_path = "action.zig", .data = action });

    const from = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "action.zig",
    });

    defer gpa.free(from);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    var quiet = try testing.analyze_imported(@This(), action, &.{
        .imports = &imports,
        .path = from,
    });

    defer quiet.deinit();

    try std.testing.expectEqual(@as(u32, 0), quiet.count());

    try temporary.dir.writeFile(io, .{ .sub_path = "status.zig", .data = writing_status });
    imports.reset();

    var reported = try testing.analyze_imported(@This(), action, &.{
        .imports = &imports,
        .path = from,
    });

    defer reported.deinit();

    try std.testing.expectEqual(@as(u32, 1), reported.count());
}

test "a zig helper that mutates only its own locals is quiet in an assertion" {
    const local_counter = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
        "fn sum(items: []const u32) u32 {\n    var total: u32 = 0;\n" ++
        "    for (items) |item| {\n        total += item;\n    }\n    return total;\n}\n\n" ++
        "fn check(items: []const u32) void {\n    assert(sum(items) > 0);\n}\n";

    const local_struct = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const State = struct { value: u32 };\n\n" ++
        "fn add_one(state: *State) void {\n    var bytes: [4]u8 = undefined;\n" ++
        "    std.mem.writeInt(u32, &bytes, state.value, .little);\n" ++
        "    state.value += bytes[0];\n}\n\n" ++
        "fn compute(input: *const State) u32 {\n" ++
        "    var copy: State = .{ .value = input.value };\n" ++
        "    add_one(&copy);\n    copy.value += 1;\n    return copy.value;\n}\n\n" ++
        "fn check(input: *const State) void {\n    assert(compute(input) > 0);\n}\n";

    const parameter_writer = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "const State = struct { value: u32 };\n\n" ++
        "fn bump(state: *State) bool {\n    state.value += 1;\n    return true;\n}\n\n" ++
        "fn check(state: *State) void {\n    assert(bump(state));\n}\n";

    const global_writer = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n" ++
        "var total: u32 = 0;\n\n" ++
        "fn record() bool {\n    total += 1;\n    return true;\n}\n\n" ++
        "fn check() void {\n    assert(record());\n}\n";

    try testing.expect_quiet(@This(), .zig, local_counter);
    try testing.expect_quiet(@This(), .zig, local_struct);
    try expect_count(.zig, parameter_writer, 1);
    try expect_count(.zig, global_writer, 1);
}

test "a zig expectation allows an unlisted same-file call while assert still reports it" {
    const types = "const std = @import(\"std\");\n\n" ++
        "const Counter = struct {\n    count: u32 = 0,\n\n" ++
        "    fn step(counter: *Counter) u32 {\n        counter.count += 1;\n\n" ++
        "        return counter.count;\n    }\n};\n\n" ++
        "const Parser = struct {\n    index: u32 = 0,\n\n" ++
        "    fn advance(parser: *Parser) bool {\n        parser.index += 1;\n\n" ++
        "        return true;\n    }\n};\n\n" ++
        "fn run_helper(counter: *Counter) !bool {\n    return counter.step() == 1;\n}\n\n";

    const quiet = "const expect = std.testing.expect;\n" ++
        "const expectEqual = std.testing.expectEqual;\n" ++
        "const same = std.testing.expectEqual;\n\n" ++
        "fn check_parser(parser: *Parser) !void {\n    try expect(parser.advance());\n}\n\n" ++
        "test \"expectations\" {\n    var counter: Counter = .{};\n" ++
        "    try expectEqual(@as(u32, 1), counter.step());\n" ++
        "    try std.testing.expectEqual(@as(u32, 2), counter.step());\n" ++
        "    try same(@as(u32, 3), counter.step());\n" ++
        "    try expect(try run_helper(&counter));\n}\n";

    const direct_assert = "test \"direct\" {\n    var counter: Counter = .{};\n" ++
        "    std.debug." ++ "assert(counter.step() == 1);\n}\n";

    const aliased_assert = "const assert = std.debug.assert;\n" ++
        "const check = std.debug.assert;\n\n" ++
        "test \"aliased\" {\n    var counter: Counter = .{};\n" ++
        "    assert(counter.step() == 1);\n    check(counter.step() == 2);\n}\n";

    const nested_assert = "const assert = std.debug.assert;\n\n" ++
        "test \"nested\" {\n    var counter: Counter = .{};\n" ++
        "    try std.testing.expect(blk: {\n        assert(counter.step() == 1);\n" ++
        "        break :blk true;\n    });\n}\n";

    const listed_and_write = "test \"still reported\" {\n" ++
        "    var items: std.ArrayList(u32) = .empty;\n    var count: u32 = 0;\n" ++
        "    try std.testing.expect(items.pop() == 1);\n" ++
        "    try std.testing.expect(blk: {\n        count = 1;\n" ++
        "        break :blk true;\n    });\n}\n";

    try testing.expect_quiet(@This(), .zig, types ++ quiet);
    try expect_mention(.zig, &.{ .part = "step", .source = types ++ direct_assert });
    try expect_count(.zig, types ++ aliased_assert, 2);
    try expect_mention(.zig, &.{ .part = "step", .source = types ++ nested_assert });
    try expect_count(.zig, types ++ listed_and_write, 2);
}

test "a python assertion reports queue, heap, bisect, shuffle, and in-place dunder writers" {
    const mutating = "import bisect\nimport heapq\nimport random\n" ++
        "from bisect import insort\n\n\n" ++
        "def f(queue, heap, items):\n" ++
        "    assert queue.put(1) is None\n" ++
        "    assert queue.put_nowait(1) is None\n" ++
        "    assert queue.get_nowait()\n" ++
        "    assert heapq.heappush(heap, 1) is None\n" ++
        "    assert heapq.heappop(heap)\n" ++
        "    assert heapq.heapify(heap) is None\n" ++
        "    assert bisect.insort(items, 1) is None\n" ++
        "    assert insort(items, 1) is None\n" ++
        "    assert random.shuffle(items) is None\n" ++
        "    assert items.__iadd__([1])\n" ++
        "    assert items.__ior__({1})\n";

    const fresh = "import heapq\nfrom bisect import insort\n\n\n" ++
        "def f(items):\n" ++
        "    assert heapq.heappush([1, 2], 3) is None\n" ++
        "    assert insort(items.copy(), 1) is None\n" ++
        "    assert [1].__iadd__([2])\n";

    try expect_count(.python, mutating, 11);
    try testing.expect_quiet(@This(), .python, fresh);
}

test "a python assertion reports an async comprehension" {
    const mutating = "async def f(stream):\n" ++
        "    assert [x async for x in stream]\n" ++
        "    assert {x async for x in stream}\n" ++
        "    assert {k: v async for k, v in stream}\n";

    const quiet = "async def f(items):\n" ++
        "    assert [x for x in items]\n" ++
        "    assert {x for x in items}\n";

    try expect_count(.python, mutating, 3);
    try testing.expect_quiet(@This(), .python, quiet);
}

test "TIGER-833 a python generator expression waits for nothing until something iterates it" {
    const quiet = "async def f(stream, tasks):\n" ++
        "    assert (x async for x in stream) is not None\n" ++
        "    assert keep(x async for x in stream)\n" ++
        "    assert keep(await task for task in tasks)\n" ++
        "    assert keep([y async for y in x] for x in tasks)\n";

    const waits = "async def f(stream, tasks):\n" ++
        "    assert (x for x in await stream.read())\n" ++
        "    assert [x async for x in stream]\n" ++
        "    assert keep(x for x in [y async for y in stream])\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, waits, 3);
}

test "TIGER-372 next on an iterator that outlives the assertion reports" {
    const held = "from typing import Iterator\n\n\ndef numbers():\n    yield 1\n\n\n" ++
        "def check(rows, path, source: Iterator[int]):\n    stream = numbers()\n" ++
        "    assert next(iter(stream)) == 1\n    lazy = (row for row in rows)\n" ++
        "    assert next(iter(lazy)) == 1\n    with open(path) as lines:\n" ++
        "        assert next(enumerate(lines)) == 1\n" ++
        "    assert next(zip(rows, iter(lazy))) == 1\n    pairs = map(str, rows)\n" ++
        "    assert next(iter(pairs)) == 1\n    assert next(iter(source)) == 1\n" ++
        "    kept = stream\n    assert next(iter(kept)) == 1\n" ++
        "    found = path.open()\n    assert next(iter(found)) == 1\n";

    const fresh = "def numbers():\n    yield 1\n\n\ndef check(rows, model):\n" ++
        "    ordered = [1, 2]\n    assert next(iter(ordered)) == 1\n" ++
        "    assert next(iter(rows)) == 1\n    assert next(iter(numbers())) == 1\n" ++
        "    found = model.objects.filter(rows)\n    assert next(iter(found)) == 1\n" ++
        "    assert next(iter(map(str, ordered))) == 1\n" ++
        "    table = {1: 2}\n    assert next(iter(table.items())) == 1\n" ++
        "    lazy = list(row for row in rows)\n    assert next(iter(lazy)) == 1\n";

    try expect_count(.python, held, 8);
    try testing.expect_quiet(@This(), .python, fresh);
}

test "TIGER-1778 a store into the callee's own keywords changes nothing outside" {
    const own = "def level(*args, **kwargs):\n    kwargs[\"level\"] = 1\n" ++
        "    return kwargs\n\n\ndef check():\n    assert level()\n";

    const shared = "def level(options, **kwargs):\n    options[\"level\"] = 1\n" ++
        "    return kwargs\n\n\ndef held(**kwargs):\n    kwargs[\"row\"].level = 1\n" ++
        "    return kwargs\n\n\ndef nested(**kwargs):\n    kwargs[\"row\"][0] = 1\n" ++
        "    return kwargs\n\n\ndef check(options, row):\n    assert level(options)\n" ++
        "    assert held(row=row)\n    assert nested(row=row)\n";

    try testing.expect_quiet(@This(), .python, own);
    try expect_count(.python, shared, 3);
}

test "a python rollback changes state only when it takes no argument" {
    const source = "def check(session, offset, day):\n" ++
        "    assert offset.rollback(day) == day\n" ++
        "    assert session.rollback() is None\n";

    try testing.expect_anchors(@This(), .python, source, &.{.{ 3, 12 }});
}

test "TIGER-1779 a python call reads the function its name is bound to" {
    const source = "def outer():\n    def validate(value):\n        value.t1 = 1\n" ++
        "        return value\n\n    return validate\n\n\n" ++
        "def check(first, second):\n    for validate in (first, second):\n" ++
        "        assert validate(\"a\") is not None\n\n\n" ++
        "def other():\n    assert validate(\"a\")\n";

    const nested = "def outer(row):\n    def store(value):\n        value.t1 = 1\n" ++
        "        return value\n\n    assert store(row)\n";

    try testing.expect_quiet(@This(), .python, source);
    try expect_count(.python, nested, 1);
}

test "a javascript call anchor includes optional chains, non-null assertions, and new" {
    const optional_chain = "function f(neighborSource) {\n" ++
        "    assert.strictEqual(neighborSource.get(0)?.shift(), 1);\n}\n";

    const non_null = "function f(req: { headers: { cookies?: string[] } }) {\n" ++
        "    expect(req.headers.cookies!.sort());\n}\n";

    const constructed = "function f() {\n" ++
        "    assert.deepStrictEqual(new Order().sort(), []);\n}\n";

    var optional_findings = try testing.analyze(@This(), .javascript, optional_chain);
    defer optional_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), optional_findings.count());
    try std.testing.expectEqualStrings(
        "neighborSource.get(0)?.shift()",
        optional_chain[optional_findings.span(0).offset..optional_findings.span(0).end()],
    );

    var non_null_findings = try testing.analyze(@This(), .typescript, non_null);
    defer non_null_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), non_null_findings.count());
    try std.testing.expectEqualStrings(
        "req.headers.cookies!.sort()",
        non_null[non_null_findings.span(0).offset..non_null_findings.span(0).end()],
    );

    var constructed_findings = try testing.analyze(@This(), .javascript, constructed);
    defer constructed_findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), constructed_findings.count());
    try std.testing.expectEqualStrings(
        "new Order().sort()",
        constructed[constructed_findings.span(0).offset..constructed_findings.span(0).end()],
    );
}

test "a javascript optional or bracket call of a listed method is reported" {
    const optional_call = "function f(items) {\n    assert(items.pop?.());\n}\n";
    const single_quoted = "function f(items) {\n    assert(items['pop']());\n}\n";
    const double_quoted = "function f(items) {\n    assert(items[\"shift\"]());\n}\n";
    const template_call = "function f(items) {\n    assert(items[`reverse`]());\n}\n";

    const local_bracket = "function f() {\n" ++
        "    assert((() => {\n        const items = [1, 2];\n" ++
        "        return items['pop']() === 2;\n    })());\n}\n";

    var option = try testing.analyze(@This(), .typescript, optional_call);
    defer option.deinit();

    try std.testing.expectEqual(@as(u32, 1), option.count());
    try std.testing.expectEqualStrings(
        "items.pop?.()",
        optional_call[option.span(0).offset..option.span(0).end()],
    );

    var bracket = try testing.analyze(@This(), .javascript, single_quoted);
    defer bracket.deinit();

    try std.testing.expectEqual(@as(u32, 1), bracket.count());
    try std.testing.expectEqualStrings(
        "items['pop']()",
        single_quoted[bracket.span(0).offset..bracket.span(0).end()],
    );

    try expect_mention(.javascript, &.{ .part = "shift", .source = double_quoted });
    try expect_mention(.javascript, &.{ .part = "reverse", .source = template_call });
    try testing.expect_quiet(@This(), .javascript, local_bracket);
}

test "a javascript helper outside the assertion list is quiet while node assert.strict reports" {
    const unlisted = "async function f(dom, task, items) {\n" ++
        "    expectTypeOf(await task);\n" ++
        "    assertEquals(await task, 1);\n" ++
        "    assertOutcome(items.pop());\n" ++
        "    console.assert(items.pop());\n" ++
        "    return dom.assertDone(await task);\n}\n";

    const listed = "function f(items: number[]) {\n" ++
        "    assert.strict.equal(items.pop(), 1);\n" ++
        "    expect<number[]>(items.reverse());\n}\n";

    try testing.expect_quiet(@This(), .typescript, unlisted);
    try expect_count(.typescript, listed, 2);
}

test "a javascript callback nested in options, conditionals, or a class expression is deferred" {
    const deferred = "function f(axios, register, cond) {\n" ++
        "    let calls = 0;\n" ++
        "    assert.rejects(axios.get('/r', { adapter: function (c) { " ++
        "calls++; return c; } }));\n" ++
        "    expect(axios.post('/r', {}, { env: { fetch() { calls++; } } }));\n" ++
        "    assert(register(class { m() { calls++; } }));\n" ++
        "    assert(register(cond ? () => { calls++; } : null));\n" ++
        "    assert(register([() => { calls++; }]));\n}\n";

    const immediate = "function f(items, register, cond) {\n" ++
        "    let calls = 0;\n" ++
        "    assert(items.map(cond ? (x) => { calls++; return x; } : (x) => x));\n" ++
        "    assert(register((() => { calls++; return true; })()));\n" ++
        "    assert(register(class { static { calls++; } }));\n" ++
        "    assert(new (class { constructor() { calls++; } })());\n}\n";

    try testing.expect_quiet(@This(), .javascript, deferred);
    try expect_count(.javascript, immediate, 4);
}

test "a matcher chained on expect is part of the assertion" {
    const mutating = "async function f(value, data, expected, wsPromise) {\n" ++
        "    let i = 0;\n" ++
        "    expect(value).toBe(data.shift()!);\n" ++
        "    expect(value).not.toHaveText(expected[i++]);\n" ++
        "    expect([value, 1]).resolves.toStrictEqual(await wsPromise);\n}\n";

    const both_sides = "function f(a, b) {\n    expect(a.pop()).toBe(b.shift());\n}\n";

    const nested = "function f(x, items) {\n" ++
        "    assert(expect(x).toBe(items.pop()));\n}\n";

    try expect_count(.typescript, mutating, 3);
    try expect_mention(.javascript, &.{ .part = "pop", .source = both_sides });
    try expect_count(.javascript, nested, 1);
}

test "a javascript delete or yield inside an assertion is reported" {
    const mutating = "function* g(obj, items) {\n" ++
        "    assert(delete obj.x);\n" ++
        "    assert(yield items);\n" ++
        "    assert(yield* items);\n}\n";

    const quiet = "function f(obj, yield) {\n" ++
        "    assert(obj.delete === 1);\n" ++
        "    assert(yield > 0);\n" ++
        "    assert((() => { const local = { x: 1 }; return delete local.x; })());\n" ++
        "    assert((() => { const local = new Set(); return local.delete(1); })());\n}\n";

    const method_delete = "function f(items, key) {\n    assert(items.delete(key));\n}\n";
    var findings = try testing.analyze(@This(), .javascript, mutating);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 3), findings.count());
    try std.testing.expectEqualStrings(
        "delete obj.x",
        mutating[findings.span(0).offset..findings.span(0).end()],
    );
    try std.testing.expectEqualStrings(
        "yield items",
        mutating[findings.span(1).offset..findings.span(1).end()],
    );
    try std.testing.expectEqualStrings(
        "yield* items",
        mutating[findings.span(2).offset..findings.span(2).end()],
    );

    try expect_mention(.javascript, &.{ .part = "delete", .source = method_delete });
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test "a javascript write to underscore reports and carries no release build note" {
    const source = "function f(items) {\n" ++
        "    assert(_ = 1);\n" ++
        "    assert.ok(items.pop());\n" ++
        "    invariant(items.shift());\n" ++
        "    expect(items.reverse());\n}\n";

    var findings = try testing.analyze(@This(), .javascript, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 4), findings.count());

    for (0..findings.count()) |index| {
        const message = findings.message(@intCast(index));

        try std.testing.expect(std.mem.endsWith(u8, message, "; an assertion only reads"));
        try std.testing.expect(std.mem.find(u8, message, "release builds") == null);
    }
}

test "a javascript default parameter in a stored callback runs at call time" {
    const deferred = "function f(register, items) {\n" ++
        "    let counter = 0;\n" ++
        "    assert(register((a = counter++) => a));\n" ++
        "    assert(register(function (a = items.pop()) { return a; }));\n" ++
        "    assert(register(class { m(a = counter++) { return a; } }));\n}\n";

    const immediate = "function f(items, register) {\n" ++
        "    let counter = 0;\n" ++
        "    assert(items.map((a = counter++) => a));\n" ++
        "    assert(((a = counter++) => a)());\n" ++
        "    assert(register(class { [counter++]() {} }));\n}\n";

    try testing.expect_quiet(@This(), .typescript, deferred);
    try expect_count(.typescript, immediate, 3);
}

test "go testify instance and suite assertions report side effects in their arguments" {
    const instances =
        \\package demo
        \\
        \\func TestInstances(t *testing.T, f *File) {
        \\    a := assert.New(t)
        \\    r := require.New(t)
        \\    a.NoError(f.Close())
        \\    r.NoError(f.Close())
        \\}
        \\
    ;

    const shadowed =
        \\package demo
        \\
        \\func TestShadowed(t *testing.T, f *File) {
        \\    assert := assert.New(t)
        \\    assert.NoError(f.Close())
        \\}
        \\
    ;

    const suite_source =
        \\package demo
        \\
        \\type MySuite struct {
        \\    suite.Suite
        \\    f *File
        \\}
        \\
        \\func (s *MySuite) TestSuite() {
        \\    s.NoError(s.f.Close())
        \\    s.Require().NoError(s.f.Close())
        \\    s.Assert().NoError(s.f.Close())
        \\}
        \\
    ;

    const plain =
        \\package demo
        \\
        \\type Plain struct{}
        \\
        \\func (p *Plain) TestPlain(f *File) {
        \\    p.NoError(f.Close())
        \\}
        \\
    ;

    var instance_findings = try testing.analyze(@This(), .go, instances);
    defer instance_findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), instance_findings.count());
    try std.testing.expect(std.mem.find(u8, instance_findings.message(0), "Close") != null);
    try std.testing.expect(std.mem.find(u8, instance_findings.message(1), "Close") != null);
    try expect_mention(.go, &.{ .part = "Close", .source = shadowed });

    var suite_findings = try testing.analyze(@This(), .go, suite_source);
    defer suite_findings.deinit();

    try std.testing.expectEqual(@as(u32, 3), suite_findings.count());

    for (0..suite_findings.count()) |index| {
        const message = suite_findings.message(@intCast(index));

        try std.testing.expect(std.mem.find(u8, message, "Close") != null);
    }

    try testing.expect_quiet(@This(), .go, plain);
}

test "javascript optional element access mutators report under TS036" {
    const source_javascript =
        \\export function f(items, obj, map) {
        \\    assert(items?.['pop']());
        \\    assert(items?.["pop"]());
        \\    assert(obj.list?.['shift']());
        \\    assert(items?.['pop']?.());
        \\    assert(map?.[`set`](1, 2));
        \\    expect(items?.['pop']()).toBe(1);
        \\    assert(console?.['log']('x'));
        \\}
        \\
    ;

    const source_typescript =
        \\export function f(items: number[], cache: Map<string, number>): void {
        \\    assert(items?.['pop']() === 1);
        \\    assert(cache?.['delete']('k'));
        \\    expect(items?.['push'](1)).toBe(1);
        \\    assert(items?.['at'](0) === 1);
        \\}
        \\
    ;

    const quiet = "export function f(items) {\n" ++
        "    assert(items?.['at'](0));\n" ++
        "    assert([1, 2]?.['pop']());\n" ++
        "    assert(items.slice()?.['pop']());\n" ++
        "    assert((() => { const local = [1, 2]; return local?.['pop'](); })());\n}\n";

    var js_findings = try testing.analyze(@This(), .javascript, source_javascript);
    defer js_findings.deinit();

    var ts_findings = try testing.analyze(@This(), .typescript, source_typescript);
    defer ts_findings.deinit();

    try std.testing.expectEqual(@as(u32, 7), js_findings.count());
    try std.testing.expectEqual(@as(u32, 3), ts_findings.count());
    try testing.expect_quiet(@This(), .javascript, quiet);
}

test {
    _ = checks;
}

test "a zig write behind an import is a side effect of the assertion" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const status =
        \\const std = @import("std");
        \\pub var calls: u32 = 0;
        \\var queue: std.ArrayList(u32) = .empty;
        \\pub fn bump() bool {
        \\    calls += 1;
        \\    return true;
        \\}
        \\pub fn peek() u32 {
        \\    return calls;
        \\}
        \\pub fn measure(count: u32) u32 {
        \\    var total: u32 = count;
        \\    total += 1;
        \\    return total;
        \\}
        \\pub fn take() bool {
        \\    return queue.pop() == null;
        \\}
        \\pub fn first_of(first: *u32, second: *u32) bool {
        \\    first.* = second.*;
        \\    return true;
        \\}
        \\pub fn relay(first: *u32, second: *u32) bool {
        \\    return first_of(second, first);
        \\}
        \\pub const Counter = struct {
        \\    count: u32 = 0,
        \\    pub fn advance(counter: *Counter) bool {
        \\        counter.count += 1;
        \\        return true;
        \\    }
        \\    pub fn read(counter: *Counter) bool {
        \\        return counter.count == 0;
        \\    }
        \\};
        \\
    ;

    const head =
        \\const std = @import("std");
        \\const status = @import("status.zig");
        \\const Holder = struct {
        \\    counter: status.Counter = .{},
        \\    fn settle(holder: *Holder) bool {
        \\        return holder.counter.advance();
        \\    }
        \\    fn look(holder: *Holder) bool {
        \\        return holder.counter.read();
        \\    }
        \\};
        \\fn refresh() bool {
        \\    return status.bump();
        \\}
        \\fn drain() bool {
        \\    return status.take();
        \\}
        \\fn local() bool {
        \\    var first: u32 = 1;
        \\    var second: u32 = 2;
        \\    return status.first_of(&first, &second) and status.relay(&first, &second);
        \\}
        \\fn outer(held: *u32) bool {
        \\    var first: u32 = 1;
        \\    return status.first_of(held, &first);
        \\}
        \\fn inner(held: *u32) bool {
        \\    var first: u32 = 1;
        \\    return status.first_of(&first, held);
        \\}
        \\fn relayed(held: *u32) bool {
        \\    var first: u32 = 1;
        \\    return status.relay(&first, held);
        \\}
        \\fn printed() bool {
        \\    std.debug.print("a", .{});
        \\    return true;
        \\}
        \\
    ;

    const reported = [_][]const u8{
        "refresh()",
        "drain()",
        "holder.settle()",
        "outer(held)",
        "relayed(held)",
        "status.bump()",
        "holder.counter.advance()",
    };

    const quiet = [_][]const u8{
        "local()",
        "holder.look()",
        "inner(held)",
        "printed()",
        "status.peek() == 0",
        "status.measure(1) == 2",
    };

    try temporary.dir.writeFile(io, .{ .sub_path = "status.zig", .data = status });

    const from = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "check.zig",
    });

    defer gpa.free(from);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    inline for (reported ++ quiet, 0..) |condition, index| {
        const source = head ++ "fn check(holder: *Holder, held: *u32) void {\n" ++
            "    _ = .{ holder, held };\n    assert(" ++ condition ++ ");\n}\n";

        var findings = try testing.analyze_imported(@This(), source, &.{
            .imports = &imports,
            .path = from,
        });

        defer findings.deinit();

        const expected: u32 = if (index < reported.len) 1 else 0;
        if (findings.count() != expected) std.debug.print("{s}\n", .{condition});

        try std.testing.expectEqual(expected, findings.count());
    }
}

test "a zig draw reports wherever the receiver is typed std.Random" {
    const reported =
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\const Random = std.Random;
        \\var shared: std.Random = undefined;
        \\const Fuzz = struct {
        \\    random: std.Random,
        \\    fn run(fuzz: *Fuzz) void {
        \\        assert(fuzz.random.boolean());
        \\    }
        \\};
        \\fn draws(random: std.Random, other: Random, fuzz: *const Fuzz) void {
        \\    assert(random.float(f64) < 1.0);
        \\    assert(other.int(u64) != 0);
        \\    assert(fuzz.random.boolean());
        \\    assert(shared.boolean());
        \\}
        \\
    ;

    const quiet =
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\const Random = struct {
        \\    value: u32,
        \\    fn int(random: Random, comptime T: type) T {
        \\        return @intCast(random.value);
        \\    }
        \\};
        \\const Node = struct { value: u32 };
        \\fn reads(json: std.json.Value, node: Node, typed: Table) void {
        \\    assert(json.int(u64) != 0);
        \\    assert(node.boolean());
        \\    assert(typed.random.boolean());
        \\}
        \\
    ;

    try expect_count(.zig, reported, 5);
    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a rust or go temporary the assertion builds may change" {
    const rust_quiet = "fn f(v: &Vec<u32>, w: &mut Vec<u32>, n: u32) {\n" ++
        "    assert!(vec![1u32, 2].into_iter().next().is_some());\n" ++
        "    assert!([1u32, 2].into_iter().next().is_some());\n" ++
        "    assert!(v.clone().into_iter().next().is_some());\n" ++
        "    assert!(w.iter_mut().next().is_some());\n" ++
        "    assert_eq!((0..3).next(), Some(0));\n" ++
        "    assert_eq!((0..=n).rev().next(), Some(n));\n" ++
        "    assert_eq!((1..).next(), Some(1));\n}\n";

    const rust_reported = "fn f(mut it: Range<u32>, w: &mut Vec<u32>) {\n" ++
        "    assert!(it.next().is_some());\n" ++
        "    assert!((it).next().is_some());\n" ++
        "    assert!((&mut it).into_iter().next().is_some());\n" ++
        "    assert!(w.pop().is_some());\n}\n";

    const go_quiet = "package p\n\nfunc f(t *testing.T, xs []int) {\n" ++
        "\tassert.Len(t, append(slices.Clone(xs), 1), 4)\n" ++
        "\tassert.Len(t, append(slices.Concat(xs, xs), 1), 7)\n" ++
        "\tassert.Len(t, append(bytes.Clone(b), 1), 4)\n}\n";

    const go_reported = "package p\n\nfunc f(t *testing.T, xs []int) {\n" ++
        "\tassert.Len(t, append(slices.Grow(xs, 1), 1), 4)\n" ++
        "\tassert.Len(t, append(own.Clone(xs), 1), 4)\n" ++
        "\tassert.Len(t, append(xs[:0], 1), 1)\n}\n";

    try testing.expect_quiet(@This(), .rust, rust_quiet);
    try expect_count(.rust, rust_reported, 4);
    try testing.expect_quiet(@This(), .go, go_quiet);
    try expect_count(.go, go_reported, 3);
}

test {
    _ = @import("assert_side_effects_model_test.zig");
    _ = @import("assert_side_effects_test.zig");
}
