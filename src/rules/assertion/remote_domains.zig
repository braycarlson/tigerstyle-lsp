const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const CalleeVerdicts = @import("../callee_verdicts.zig");
const Context = @import("../context.zig");
const DomainIndex = @import("../../linter.zig").DomainIndex;
const Imports = @import("../../linter.zig").Imports;
const captures = @import("assert_return_value_captures.zig");
const domain_lookups = @import("domain_lookups.zig");
const float_operands = @import("float_operands.zig");
const operand_regions = @import("operand_regions.zig");
const paired_lengths = @import("paired_lengths.zig");
const parameter_domains = @import("parameter_domains.zig");
const remote_operands = @import("remote_operands.zig");
const remote_types = @import("remote_types.zig");
const support = @import("../support.zig");
const unreachable_domains = @import("unreachable_domains.zig");
const Arms = unreachable_domains.Arms;
const Function = scylla.View.Function;
const Parameter = scylla.View.Parameter;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
pub const Packages = unreachable_domains.Packages;
pub const copies_a_name = unreachable_domains.copies_a_name;
pub const is_assert_or_expect_local = unreachable_domains.is_assert_or_expect_local;
pub const package_specifier = unreachable_domains.package_specifier;
pub const specifier_bytes_max = unreachable_domains.specifier_bytes_max;
pub const std_assert_helper_name_local = unreachable_domains.std_assert_helper_name_local;
pub const std_starts_with_local = unreachable_domains.std_starts_with_local;
pub const token_index_at = unreachable_domains.token_index_at;
pub const zig_closed_std_type = unreachable_domains.zig_closed_std_type;
pub const Held = remote_types.Held;
pub const Judging = remote_types.Judging;
pub const integer_type = remote_types.integer_type;
pub const narrow_integer_type = remote_types.narrow_integer_type;
pub const parameter_at = remote_operands.parameter_at;
pub const slice_element = remote_types.slice_element;
const Holding = remote_operands.Holding;
const Range = remote_types.Range;
const StoreTarget = remote_operands.StoreTarget;
const argument_holding = remote_operands.argument_holding;
const array_type = remote_types.array_type;
const assigned_before = remote_operands.assigned_before;
const binding_at = remote_types.binding_at;
const binding_type = remote_types.binding_type;
const bits_of = remote_operands.bits_of;
const call_argument_covering = remote_operands.call_argument_covering;
const call_closers = remote_operands.call_closers;
const callee_text = remote_operands.callee_text;
const cast_destination = remote_operands.cast_destination;
const called_name = remote_operands.called_name;
const casts_total = remote_operands.casts_total;
const comptime_word = remote_operands.comptime_word;
const constant_token = remote_operands.constant_token;
const declaration_bound = remote_types.declaration_bound;
const declared_name = remote_operands.declared_name;
const declares = remote_types.declares;
const declares_a_struct = remote_types.declares_a_struct;
const declaring_scope = remote_types.declaring_scope;
const delimiter_close = remote_operands.delimiter_close;
const delimiter_close_within = remote_operands.delimiter_close_within;
const depth_max = remote_types.depth_max;
const element_judging = remote_types.element_judging;
const enclosing_brace = remote_operands.enclosing_brace;
const enclosing_scope = remote_types.enclosing_scope;
const enum_closed = remote_types.enum_closed;
const extern_word = remote_types.extern_word;
const field_after_path = remote_operands.field_after_path;
const field_depth_max = remote_types.field_depth_max;
const field_path_end = remote_operands.field_path_end;
const field_type_named = remote_types.field_type_named;
const float_types = remote_types.float_types;
const group_open = remote_operands.group_open;
const group_scan_max = remote_operands.group_scan_max;
const grouped = remote_operands.grouped;
const holders_of = remote_types.holders_of;
const identifier_type = remote_types.identifier_type;
const index_before = remote_operands.index_before;
const index_from = remote_operands.index_from;
const initializer_field_from = remote_operands.initializer_field_from;
const inline_container = remote_types.inline_container;
const integer_limit = remote_types.integer_limit;
const integer_range = remote_types.integer_range;
const left_shift_bits = remote_operands.left_shift_bits;
const list_element = remote_types.list_element;
const local_type_value = remote_types.local_type_value;
const member_declaration = remote_types.member_declaration;
const member_extern = remote_types.member_extern;
const member_field_type = remote_types.member_field_type;
const member_function = remote_types.member_function;
const member_value = remote_types.member_value;
const names_a_type = remote_types.names_a_type;
const operand_at = remote_operands.operand_at;
const operand_before = remote_operands.operand_before;
const operand_token_max = remote_operands.operand_token_max;
const passed_literal = remote_operands.passed_literal;
const parse_int_optional = remote_types.parse_int_optional;
const path_type_at = remote_types.path_type_at;
const payload_exempt = remote_types.payload_exempt;
const positions_before = remote_types.positions_before;
const positive_constant = remote_types.positive_constant;
const prefixed = remote_operands.prefixed;
const range_combined = remote_operands.range_combined;
const reader_head = remote_operands.reader_head;
const resolve_type = remote_types.resolve_type;
const root_node = remote_types.root_node;
const results_are_total = remote_operands.results_are_total;
const results_total = remote_operands.results_total;
const shifted_down = remote_operands.shifted_down;
const store_target = remote_operands.store_target;
const strip_pointer_type = remote_types.strip_pointer_type;
const struct_named = remote_types.struct_named;
const struct_scope = remote_types.struct_scope;
const this_call = remote_types.this_call;
const this_is_a_struct = remote_types.this_is_a_struct;
const token_before = remote_operands.token_before;
const tokens_within = remote_types.tokens_within;
const wrapper_depth_max = remote_operands.wrapper_depth_max;
const writing_scope = remote_types.writing_scope;
const written_offset = remote_types.written_offset;
const guarded_before = domain_lookups.guarded_before;
const is_name_path = unreachable_domains.is_name_path;
const next_significant = unreachable_domains.next_significant;
const significant_before = unreachable_domains.significant_before;
const std_call_is = unreachable_domains.std_call_is;
const parameter_count_max = scylla.limits.parameter_count_max;
const scope_depth_max = scylla.limits.parse_depth_max;

fn TextType(comptime capacity: u32) type {
    comptime assert(capacity > 0);

    return struct {
        bytes: [capacity]u8,
        length: u32,

        const Text = @This();
        pub const empty: Text = .{ .bytes = undefined, .length = 0 };

        pub fn from(text: []const u8) ?Text {
            assert(text.len <= std.math.maxInt(u32));
            if (text.len > 0) assert(text[text.len - 1] != '.');

            return joined(&.{ .head = text, .tail = "" });
        }

        fn joined(options: *const struct { head: []const u8, tail: []const u8 }) ?Text {
            if (options.head.len > 0) assert(options.head[options.head.len - 1] != '.');
            if (options.tail.len > 0) assert(options.tail[0] != '.');

            const separator: usize = @intFromBool(options.head.len > 0 and options.tail.len > 0);
            const total = options.head.len + separator + options.tail.len;
            if (total > capacity) return null;

            var text: Text = .{ .bytes = undefined, .length = @intCast(total) };

            @memcpy(text.bytes[0..options.head.len], options.head);

            if (separator > 0) text.bytes[options.head.len] = '.';

            @memcpy(text.bytes[options.head.len + separator ..][0..options.tail.len], options.tail);

            assert(text.length == total);
            assert(text.length <= capacity);

            return text;
        }

        fn followed_by(text: *const Text, tail: []const u8) ?Text {
            assert(text.length <= capacity);
            assert(tail.len > 0);

            const total = text.length + tail.len;
            if (total > capacity) return null;

            var whole = text.*;

            @memcpy(whole.bytes[text.length..][0..tail.len], tail);
            whole.length = @intCast(total);

            return whole;
        }

        pub fn slice(text: *const Text) []const u8 {
            assert(text.length <= capacity);

            return text.bytes[0..text.length];
        }

        fn first(text: *const Text) []const u8 {
            const whole = text.slice();
            const dot = std.mem.findScalar(u8, whole, '.') orelse return whole;

            assert(dot < whole.len);

            return whole[0..dot];
        }

        fn rest(text: *const Text) []const u8 {
            const whole = text.slice();
            const dot = std.mem.findScalar(u8, whole, '.') orelse return "";

            assert(dot < whole.len);

            return whole[dot + 1 ..];
        }
    };
}

pub const NameText = TextType(name_bytes_max);
const PathText = TextType(path_bytes_max);

pub const Item = struct {
    depth: u32,
    fanned: bool = false,
    query: Query = .accepts,
    forced: NameText,
    from: PathText,
    method: bool,
    path: NameText,
    position: u32,
    scope: u32,
    specifier: PathText,
};

const Cursor = struct {
    applied: []const u8,
    calling: bool,
    held: Held,
    lexical: bool,
    path: NameText,
    pending: NameText,
    result: []const u8,
    scope: View,
};

const Entry = enum { asserted, handled, unchecked };
const Outcome = enum { fails, returns };

const Spelled = union(enum) {
    known: []const u8,
    stale,
    written,
};

const Step = union(enum) {
    advance,
    function: View,
    settled: bool,
};

pub const Named = struct {
    capped: ?float_operands.Capped = null,
    carried: ?Bounds = null,
    derived: bool = false,
    name: []const u8,
};

pub const Use = union(enum) {
    aliased: Named,
    destructured: u32,
    forwarded: Forward,
    refused,
    total,
};

pub const Destructured = struct {
    count: u32,
    names: [destructure_count_max][]const u8,
};

const Element = struct {
    name: []const u8,
    start: u32,
};

const Walked = enum { absent, complete, overflowed };

pub const Forward = struct {
    call: View.Call,
    callee: []const u8,
    position: u32,
};

const Names = struct {
    bounds: [alias_count_max]Bound,
    count: u32,
    values: [alias_count_max][]const u8,

    fn contains(names: *const Names, text: []const u8) bool {
        assert(names.count <= alias_count_max);
        assert(text.len > 0);

        for (names.values[0..names.count]) |name| {
            if (std.mem.eql(u8, name, text)) return true;
        }

        return false;
    }

    fn add(names: *Names, text: []const u8, bound: *const Bound) bool {
        assert(names.count <= alias_count_max);
        assert(text.len > 0);

        if (names.contains(text)) return true;
        if (names.count == alias_count_max) return false;

        names.bounds[names.count] = bound.*;
        names.values[names.count] = text;
        names.count += 1;

        return true;
    }

    fn of(text: []const u8, bound: *const Bound) Names {
        assert(text.len > 0);

        var names: Names = .{ .bounds = undefined, .count = 0, .values = undefined };
        const added = names.add(text, bound);

        assert(added);
        assert(names.count == 1);

        return names;
    }

    fn bound_of(names: *const Names, text: []const u8) ?Bound {
        assert(names.count <= alias_count_max);
        assert(text.len > 0);

        for (names.values[0..names.count], names.bounds[0..names.count]) |name, bound| {
            if (std.mem.eql(u8, name, text)) return bound;
        }

        return null;
    }
};

const Bound = struct {
    capped: ?float_operands.Capped = null,
    carried: ?Bounds = null,
    judging: Judging,
    pointer: bool = false,
    typed: []const u8,
};

const Alias = struct {
    bound: Bound,
    name: []const u8,
};

pub const Query = enum {
    accepts,
    mutates,
    returns,
    structure,
    unforced,
};

const Walk = struct {
    context: *const Context,
    count: u32,
    forced: bool = false,
    foreign: Context,
    imports: ?*Imports,
    items: [item_count_max]Item,
    memo: *Memo,
    query: Query,

    fn push(walk: *Walk, item: *const Item) bool {
        assert(walk.count <= item_count_max);
        assert(item.depth <= depth_max);

        if (walk.count == item_count_max) return false;

        walk.items[walk.count] = item.*;
        walk.count += 1;

        return true;
    }

    fn pop(walk: *Walk) ?Item {
        assert(walk.count <= item_count_max);

        if (walk.count == 0) return null;

        walk.count -= 1;

        return walk.items[walk.count];
    }

    fn drained(walk: *Walk) bool {
        assert(walk.count <= item_count_max);

        for (0..processed_max) |_| {
            const item = walk.pop() orelse return true;
            if (!walk.settled(&item)) return false;
        }

        return false;
    }

    fn held_of(walk: *Walk, item: *const Item) ?Held {
        assert(item.from.length <= path_bytes_max);

        if (item.from.length == 0) return walk.local();

        const opening: Imports.Opening = .{
            .from = item.from.slice(),
            .specifier = item.specifier.slice(),
        };

        return walk.opened(&opening);
    }

    fn local(walk: *const Walk) Held {
        assert(walk.context.source.len <= std.math.maxInt(u32));

        return .local_of(walk.context);
    }

    fn opened(walk: *Walk, original: *const Imports.Opening) ?Held {
        assert(original.specifier.len > 0);

        const imports = walk.imports orelse return null;
        var translated: [specifier_bytes_max]u8 = undefined;
        const packages = &walk.memo.packages;
        const specifier = package_specifier(imports, packages, original, &translated);

        const opening: Imports.Opening = .{
            .from = original.from,
            .specifier = specifier orelse original.specifier,
        };

        if (imports.is_same_file(&opening, walk.context.path)) {
            imports.consulted = true;

            return walk.local();
        }

        const file = imports.open(&opening) orelse return null;

        walk.foreign = walk.context.of_file(&file);

        return .{
            .code_tokens = file.code_tokens,
            .context = &walk.foreign,
            .front = file.front,
            .local = false,
            .nodes = file.nodes(),
            .path = file.path,
            .source = file.source,
        };
    }

    fn settled(walk: *Walk, item: *const Item) bool {
        assert(item.path.length > 0);
        assert(item.depth <= depth_max);

        walk.query = item.query;

        const held = walk.held_of(item) orelse return walk.unforced(item);
        if (item.scope >= held.front.node_count()) return false;

        var cursor: Cursor = .{
            .applied = "",
            .calling = false,
            .held = held,
            .lexical = true,
            .path = item.path,
            .pending = .empty,
            .result = "",
            .scope = held.front.view(item.scope) orelse return false,
        };

        for (0..resolution_step_max) |_| {
            switch (walk.step(&cursor, item)) {
                .advance => continue,
                .function => |node| {
                    const accepted = walk.function_settled(&cursor.held, node, item);

                    return accepted or walk.unforced(item);
                },
                .settled => |accepted| return accepted or walk.unforced(item),
            }
        }

        return walk.unforced(item);
    }

    fn unforced(walk: *const Walk, item: *const Item) bool {
        assert(walk.count <= item_count_max);
        assert(item.depth <= depth_max);

        return item.query == .unforced and !walk.forced;
    }

    fn step(walk: *Walk, cursor: *Cursor, item: *const Item) Step {
        assert(cursor.path.length <= name_bytes_max);
        assert(item.depth <= depth_max);

        const held = &cursor.held;
        const head = cursor.path.first();
        const rest = cursor.path.rest();
        if (head.len == 0) return refused_step;
        if (type_call(head)) |callee| return applied_directly(cursor, callee);

        if (cursor.lexical) {
            cursor.lexical = false;

            cursor.scope = declaring_scope(held, cursor.scope, head) orelse {
                const typed = member_field_type(held, cursor.scope, head) orelse
                    return refused_step;

                return walk.field_stepped(cursor, typed);
            };
        }

        if (member_function(held, cursor.scope, head)) |node| {
            if (rest.len > 0) return entered_generic(cursor, node);
            if (cursor.calling) return walk.returned(cursor, node);
            return .{ .function = node };
        }

        if (member_extern(held, cursor.scope, head)) {
            return .{ .settled = rest.len == 0 and walk.query == .accepts };
        }

        if (member_field_type(held, cursor.scope, head)) |typed| {
            return walk.field_stepped(cursor, typed);
        }

        const value = member_value(held, cursor.scope, head) orelse return refused_step;
        const spelled = scan.trim_ascii(value.text(held.source));
        if (spelled.len == 0) return refused_step;

        if (std.mem.eql(u8, spelled, this_call)) {
            if (rest.len == 0) return walk.structure_settled(this_is_a_struct(held, cursor.scope));
            return entered(cursor, rest);
        }

        if (value.as_container() != null) {
            if (rest.len == 0) return walk.structure_settled(declares_a_struct(spelled));

            cursor.scope = value;

            return entered(cursor, rest);
        }

        if (import_specifier(spelled)) |specifier| {
            walk.hop_record(cursor, &.{ .head = head, .specifier = specifier, .spelled = spelled });

            return walk.imported(cursor, &.{ .specifier = specifier, .spelled = spelled });
        }

        if (is_name_path(spelled)) return renamed(cursor, &.{ .head = spelled, .tail = rest });

        if (type_call(spelled)) |callee| {
            return called(cursor, &.{ .callee = callee, .spelled = spelled });
        }

        return .{ .settled = walk.branches_pushed(held, value, rest, item) };
    }

    fn field_stepped(walk: *const Walk, cursor: *Cursor, typed: []const u8) Step {
        assert(typed.len > 0);
        assert(cursor.path.length > 0);

        const rest = cursor.path.rest();
        const stripped = type_stripped(typed);
        const returning = walk.query == .returns and rest.len > 0 and stripped.len > 0;

        if (returning) {
            if (type_call(stripped)) |callee| {
                return called(cursor, &.{ .callee = callee, .spelled = stripped });
            }
        }

        cursor.path = field_path(&.{ .rest = rest, .typed = typed }) orelse return refused_step;
        cursor.lexical = true;

        return .advance;
    }

    fn result_of(walk: *Walk, cursor: *Cursor, item: *const Item) ?[]const u8 {
        assert(walk.query == .returns);
        assert(item.depth == 0);

        for (0..resolution_step_max) |_| {
            switch (walk.step(cursor, item)) {
                .advance => continue,
                .function => return null,
                .settled => |found| {
                    if (!found) return null;
                    if (cursor.result.len == 0) return null;
                    return cursor.result;
                },
            }
        }

        return null;
    }

    fn structure_settled(walk: *const Walk, structure: bool) Step {
        assert(walk.count <= item_count_max);

        return .{ .settled = walk.query == .structure and structure };
    }

    fn returned(walk: *const Walk, cursor: *Cursor, node: View) Step {
        assert(cursor.calling);
        assert(node.span().end() <= cursor.held.source.len);

        const container = returned_container(&cursor.held, node) orelse return refused_step;
        const spelled = scan.trim_ascii(container.text(cursor.held.source));

        cursor.calling = false;

        if (walk.query == .returns) {
            return result_settled(cursor, &.{ .container = container, .generic = node });
        }
        if (cursor.pending.length == 0) return walk.structure_settled(declares_a_struct(spelled));

        cursor.path = cursor.pending;
        cursor.scope = container;
        cursor.lexical = false;

        return .advance;
    }

    fn type_spelled(walk: *Walk, held: *const Held, node: View, written: []const u8) Spelled {
        assert(written.len > 0);
        assert(node.span().end() <= held.source.len);

        const resolved = resolve_type(held, node, written);
        const core = resolved[type_prefix_length(resolved)..];
        if (type_plain(core)) return .written;
        if (!is_name_path(core)) return .written;

        const head = std.mem.sliceTo(core, '.');
        const scope = declaring_scope(held, node, head) orelse return .written;
        const value = member_value(held, scope, head) orelse return .written;

        if (import_specifier(scan.trim_ascii(value.text(held.source)))) |specifier| {
            if (std.mem.eql(u8, specifier, "std")) return .written;
        }

        const key: Memo.SpellingKey = .{
            .path = held.path,
            .scope = enclosing_scope(node),
            .written = written,
        };

        if (walk.memo.spelling_get(&key)) |text| {
            return if (text.length == 0) .written else .{ .known = text.slice() };
        }

        const hash = Memo.spelling_hash(&key);
        const judged_locally = held.local;
        const found = walk.type_followed(held, node, resolved) orelse NameText.empty;
        const text = walk.memo.spelling_put(hash, key.scope, &found);
        if (!judged_locally) return .stale;
        return if (text.length == 0) .written else .{ .known = text.slice() };
    }

    fn type_followed(walk: *Walk, held: *const Held, node: View, resolved: []const u8) ?NameText {
        assert(resolved.len > 0);
        assert(node.span().end() <= held.source.len);

        const prefix_length = type_prefix_length(resolved);
        const prefix = NameText.from(resolved[0..prefix_length]) orelse return null;

        var cursor: Cursor = .{
            .applied = "",
            .calling = false,
            .held = held.*,
            .lexical = true,
            .path = NameText.from(resolved[prefix_length..]) orelse return null,
            .pending = .empty,
            .result = "",
            .scope = node,
        };

        for (0..resolution_step_max) |_| {
            if (!walk.type_advanced(&cursor)) return null;

            const reached = cursor.path.slice();
            const reached_plain = type_plain(reached[type_prefix_length(reached)..]) or
                std.mem.startsWith(u8, reached, "std.");

            if (reached_plain) return prefix.followed_by(reached);
        }

        return null;
    }

    fn type_advanced(walk: *Walk, cursor: *Cursor) bool {
        assert(cursor.path.length > 0);
        assert(!cursor.calling);

        const held = &cursor.held;
        const head = cursor.path.first();
        const rest = cursor.path.rest();
        if (head.len == 0) return false;

        if (cursor.lexical) {
            cursor.lexical = false;
            cursor.scope = declaring_scope(held, cursor.scope, head) orelse return false;
        }

        const value = member_value(held, cursor.scope, head) orelse return false;
        const spelled = scan.trim_ascii(value.text(held.source));
        if (spelled.len == 0) return false;

        if (import_specifier(spelled)) |specifier| {
            if (std.mem.eql(u8, specifier, "std")) return std_advanced(cursor, spelled);

            const step_next = walk.imported(cursor, &.{
                .specifier = specifier,
                .spelled = spelled,
            });

            return step_next == .advance;
        }

        if (value.as_container() != null) {
            if (rest.len == 0) return false;

            cursor.path = NameText.from(rest) orelse return false;
            cursor.scope = value;

            return true;
        }

        if (is_name_path(spelled)) {
            cursor.lexical = true;
            cursor.path = NameText.joined(&.{ .head = spelled, .tail = rest }) orelse return false;

            return true;
        }

        if (rest.len > 0) return false;

        cursor.path = NameText.from(spelled) orelse return false;

        return type_plain(spelled[type_prefix_length(spelled)..]);
    }

    fn hop_record(
        walk: *Walk,
        cursor: *const Cursor,
        options: *const struct { head: []const u8, specifier: []const u8, spelled: []const u8 },
    ) void {
        assert(options.head.len > 0);
        assert(options.specifier.len > 0);
        assert(options.spelled.len > options.specifier.len);

        if (cursor.held.local) return;
        if (cursor.calling) return;
        if (cursor.scope.parent() != null) return;
        if (!std.mem.endsWith(u8, options.specifier, ".zig")) return;

        const imports = walk.imports orelse return;

        imports.hop_put(
            &.{ .member = options.head, .path = cursor.held.path },
            &.{ .specifier = options.specifier, .suffix = import_suffix(options.spelled) },
        );
    }

    fn imported(
        walk: *Walk,
        cursor: *Cursor,
        options: *const struct { specifier: []const u8, spelled: []const u8 },
    ) Step {
        assert(options.specifier.len > 0);
        assert(options.spelled.len > options.specifier.len);

        if (walk.imports == null) return refused_step;

        const rest = cursor.path.rest();
        var path_next = NameText.joined(&.{
            .head = import_suffix(options.spelled),
            .tail = rest,
        }) orelse return refused_step;
        var from_path = PathText.from(cursor.held.path) orelse return refused_step;
        var specifier_current = PathText.from(options.specifier) orelse return refused_step;

        if (!cursor.calling) {
            walk.hops_follow(
                .{ .from_path = &from_path, .specifier = &specifier_current },
                &path_next,
            );
        }

        const opening: Imports.Opening = .{
            .from = from_path.slice(),
            .specifier = specifier_current.slice(),
        };

        cursor.path = path_next;
        cursor.held = walk.opened(&opening) orelse return refused_step;

        if (cursor.path.length == 0) return walk.structure_settled(!cursor.calling);

        cursor.scope = cursor.held.front.root() orelse return refused_step;
        cursor.lexical = false;

        return .advance;
    }

    fn hops_follow(
        walk: *Walk,
        options: struct { from_path: *PathText, specifier: *PathText },
        path_next: *NameText,
    ) void {
        assert(options.from_path.length > 0);
        assert(options.specifier.length > 0);

        const imports = walk.imports orelse return;

        for (0..resolution_step_max) |_| {
            if (path_next.length == 0) break;

            const opening: Imports.Opening = .{
                .from = options.from_path.slice(),
                .specifier = options.specifier.slice(),
            };

            const resolved = imports.path_resolve(&opening) orelse break;

            const hop = imports.hop_get(&.{
                .member = path_next.first(),
                .path = resolved,
            }) orelse break;

            const resolved_copy = PathText.from(resolved) orelse break;
            const hopped_specifier = PathText.from(hop.specifier) orelse break;
            const hopped_path = NameText.joined(&.{
                .head = hop.suffix,
                .tail = path_next.rest(),
            }) orelse break;

            options.from_path.* = resolved_copy;
            options.specifier.* = hopped_specifier;
            path_next.* = hopped_path;
        }
    }

    fn branches_pushed(
        walk: *Walk,
        held: *const Held,
        value: View,
        rest: []const u8,
        item: *const Item,
    ) bool {
        assert(item.depth <= depth_max);
        assert(value.span().end() <= held.source.len);
        assert(rest.len < name_bytes_max);

        if (walk.query == .returns) return false;

        const tokens = tokens_within(held, value.span());
        if (tokens.len == 0) return false;

        const leading = held.text_of(tokens[0]);
        if (!std.mem.eql(u8, leading, "if")) {
            if (!std.mem.eql(u8, leading, "switch")) return false;
        }

        if (!results_import(held, tokens)) return false;

        var pushed: u32 = 0;

        for (tokens, 0..) |token, index| {
            if (!std.mem.eql(u8, held.text_of(token), import_word)) continue;

            const branch = branch_item(held, tokens[index..], rest, item) orelse return false;
            if (!walk.push(&branch)) return false;

            pushed += 1;
        }

        assert(pushed <= tokens.len);

        return pushed > 0;
    }

    fn function_settled(walk: *Walk, held: *const Held, node: View, item: *const Item) bool {
        assert(node.span().end() <= held.source.len);
        assert(item.depth <= depth_max);

        const nested = inside_a_function(node);
        const function = node.as_function() orelse return false;

        if (walk.query == .returns) return false;
        if (walk.query == .structure) return false;
        if (item.forced.length > 0) return !union_forced(held, node, item.forced.slice());

        if (walk.query == .mutates) return !nested and receiver_mutable(held, function, item);

        if (function.body() == null) return !nested and declares_extern(held, node);

        if (item.depth > follow_depth_max) {
            if (!item.fanned) return walk.fanned_push(function, item);
        }

        return walk.argument_remembered(held, node, item);
    }

    fn argument_remembered(walk: *Walk, held: *const Held, node: View, item: *const Item) bool {
        assert(node.span().end() <= held.source.len);
        assert(!walk.forced);

        const indexes = (if (held.local) walk.context.indexes else null) orelse
            return walk.argument_settled(held, node, item);
        const verdicts = &indexes.callee_verdicts;
        const key: CalleeVerdicts.Key = .{
            .depth = item.depth,
            .function = node.index(),
            .parameter = item.position + @intFromBool(item.method),
            .query = walk.query,
        };

        if (verdicts.repeated(&key, walk.items[walk.count..])) |repeated| {
            walk.count += repeated.item_count;
            walk.forced = repeated.forced;

            return repeated.accepted;
        }

        const first = walk.count;
        const accepted = walk.argument_settled(held, node, item);

        if (walk.count < item_count_max) {
            verdicts.put(
                &key,
                .{ .accepted = accepted, .forced = walk.forced },
                walk.items[first..walk.count],
            );
        }

        return accepted;
    }

    fn argument_settled(walk: *Walk, held: *const Held, node: View, item: *const Item) bool {
        assert(node.span().end() <= held.source.len);
        assert(item.depth <= depth_max);

        const function = node.as_function() orelse return false;
        const index = item.position + @intFromBool(item.method);
        const parameter = parameter_at(function, index) orelse return false;
        const position = parameter.name orelse return false;
        const name = held.token_text(position);
        if (std.mem.eql(u8, name, "_")) return true;

        const body = function.body() orelse unreachable;
        if (parameter_discarded_only(held, body, name)) return true;

        if (walk.query == .unforced) {
            walk.forced = forces_a_value(held.context, function, parameter);
            if (walk.forced) return false;

            walk.optional_forwarded(held, function, &.{ .body = body, .item = item, .name = name });

            return true;
        }

        const span = parameter.type_span orelse return false;
        const written = scan.trim_ascii(held.span_text(span));
        if (written.len == 0) return false;
        if (parameter_domains.compiler_checks_format(held.context, body, parameter)) return true;

        const typed = switch (walk.type_spelled(held, node, written)) {
            .known => |spelled| spelled,
            .stale => return walk.push(item),
            .written => written,
        };

        if (valueless(held, node, typed)) return true;
        if (typed[0] == '*') return true;
        if (std.mem.eql(u8, typed, type_word)) return true;

        if (optional_of_no_value(typed)) return false;

        switch (entry_of(held, body, name)) {
            .asserted => return false,
            .handled => return !asserted_anywhere(held, body, name),
            .unchecked => {},
        }

        const domain: Domain = .{
            .body = body,
            .function = function,
            .name = name,
            .typed = typed,
        };

        return walk.domain_settled(held, &domain, item);
    }

    fn fanned_push(walk: *Walk, function: Function, item: *const Item) bool {
        assert(item.depth > follow_depth_max);
        assert(!item.fanned);
        assert(function.view.index() < function.view.node_count());

        var next = item.*;

        next.fanned = true;
        next.method = false;

        for (0..parameter_count_max) |position| {
            next.position = @intCast(position);

            if (parameter_at(function, next.position) == null) return true;
            if (!walk.push(&next)) return false;
        }

        return false;
    }

    fn domain_settled(
        walk: *Walk,
        held: *const Held,
        domain: *const Domain,
        item: *const Item,
    ) bool {
        assert(domain.body.span().end() <= held.source.len);
        assert(domain.function.view.span().end() <= held.source.len);
        assert(domain.name.len > 0);
        assert(domain.typed.len > 0);
        assert(item.depth <= depth_max);

        const node = domain.function.view;
        const resolved = resolve_type(held, node, domain.typed);
        const slice = slice_element(resolved) != null;
        const optional = resolved[0] == '?';
        const scalar = scalar_named(held, node, resolved);
        const wide = (integer_type(resolved) and !narrow_integer_type(resolved)) or
            std.mem.eql(u8, resolved, "anytype");
        const store_total = !optional and !wide;
        const recorded = !store_total and !optional;

        if (recorded) {
            if (!walk.records_settled(held, domain.body, domain.name, item)) return false;
        }

        const judging: Judging = .{
            .arithmetic_total = arithmetic_total_type(resolved),
            .fields_readable = slice or struct_named(held, node, resolved),
            .records_released = !store_total and integer_type(resolved),
            .scalar = scalar,
            .store_total = store_total,
            .typed = resolved,
        };
        var queue: PendingQueue = .{ .count = 1, .items = undefined };

        queue.items[0] = .{
            .bound = .{ .judging = judging, .typed = resolved },
            .capture_end = domain.body.span().end(),
            .name = domain.name,
            .start = domain.body.span().offset,
        };

        for (0..pending_max) |_| {
            if (queue.count == 0) return true;

            queue.count -= 1;

            const current = queue.items[queue.count];
            const captured = current.start != domain.body.span().offset;
            const asserted = captured and scope_asserts(held, &current);

            if (asserted) {
                if (item.path.length == 0) continue;
                return false;
            }

            var names = Names.of(current.name, &current.bound);
            const accepted = walk.uses_settled(held, domain.function, domain.body, &names, &.{
                .capture_end = current.capture_end,
                .item = item,
                .queue = &queue,
                .start = current.start,
            });

            if (!accepted) return false;
        }

        return queue.count == 0;
    }

    fn uses_settled(
        walk: *Walk,
        held: *const Held,
        function: Function,
        body: View,
        names: *Names,
        options: *const Settling,
    ) bool {
        assert(body.span().end() <= held.source.len);
        assert(names.count > 0);
        assert(function.view.span().end() <= held.source.len);
        assert(options.item.depth <= depth_max);
        assert(options.start >= body.span().offset);
        assert(options.capture_end <= body.span().end());

        const tokens = held.code_tokens;
        const first = token_index_at(tokens, options.start);
        var used: u32 = 0;

        for (tokens[first..], first..) |token, index| {
            if (token.offset >= body.span().end()) break;

            if (token.offset >= options.capture_end) {
                if (names.count == 1) break;
                if (std.mem.eql(u8, held.text_of(token), names.values[0])) continue;
            }

            if (token.kind != .identifier) continue;
            if (!names.contains(held.text_of(token))) continue;
            if (index == 0) return false;
            if (scan.word_in(&.{ ".", "const", "var" }, held.text_of(tokens[index - 1]))) continue;
            if (declares_a_field(held, @intCast(index))) continue;

            used += 1;

            const at: Settled = .{
                .body = body,
                .function = function,
                .index = @intCast(index),
                .place = .none,
            };
            if (!walk.occurrence_settled(held, &at, names, options)) return false;
        }

        return used > 0 or options.item.depth == 0;
    }

    fn occurrence_settled(
        walk: *Walk,
        held: *const Held,
        at: *const Settled,
        names: *Names,
        options: *const Settling,
    ) bool {
        const tokens = held.code_tokens;

        assert(at.index < tokens.len);
        assert(names.count > 0);
        assert(options.item.depth <= depth_max);

        const decided_held = held.as_unreachable();
        const offset = tokens[at.index].offset;
        if (unreachable_domains.decided(&decided_held, at.body, offset, names.values[0])) {
            return false;
        }

        if (options.item.depth > 0) {
            if (panics_on(held, at.body, offset)) return false;
        }

        if (options.item.path.length == 0) {
            if (options.item.depth == 0) {
                if (assertion_at(held, at.body, offset) != null) return true;
            }
        }

        if (alias_receiver(held, at.body, names, at.index)) |receiver| {
            return walk.receiver_pushed(held, at.function, &receiver, options.item);
        }

        const bound = names.bound_of(held.text_of(tokens[at.index])) orelse return false;
        const rooted = std.mem.eql(u8, held.text_of(tokens[at.index]), names.values[0]);

        const reached: Settled = .{
            .body = at.body,
            .function = at.function,
            .index = at.index,
            .place = switch (placed_at(held, at, &bound, rooted)) {
                .handled => return true,
                .place => |place| place,
                .refused => return false,
            },
        };

        const place = &reached.place;

        if (place.deferred.len > 0) {
            if (!walk.structure_pushed(held, at.function, place.deferred, options.item)) {
                return false;
            }
        }

        return walk.place_settled(held, &reached, names, &bound, options);
    }

    fn structure_pushed(
        walk: *Walk,
        held: *const Held,
        function: Function,
        typed: []const u8,
        item: *const Item,
    ) bool {
        assert(typed.len > 0);
        assert(item.depth <= depth_max);
        assert(function.view.span().end() <= held.source.len);

        if (item.depth == depth_max) return false;

        var next: Item = .{
            .depth = item.depth + 1,
            .forced = .empty,
            .from = .empty,
            .method = false,
            .path = NameText.from(typed) orelse return false,
            .position = 0,
            .query = .structure,
            .scope = function.view.index(),
            .specifier = .empty,
        };

        if (!located_in(held, &next)) return false;
        return walk.push(&next);
    }

    fn place_settled(
        walk: *Walk,
        held: *const Held,
        at: *const Settled,
        names: *Names,
        bound: *const Bound,
        options: *const Settling,
    ) bool {
        assert(at.place.last >= at.index);
        assert(names.count > 0);
        assert(options.item.depth <= depth_max);

        var released = bound.judging.records_released;

        if (bound.typed.len > 0) {
            switch (walk.subject_settled(held, at, bound, options)) {
                .accepted => return true,
                .refused => return false,
                .released => released = true,
                .undecided => {},
            }
        }

        const name = held.text_of(held.code_tokens[at.index]);
        const rooted = options.start == at.body.span().offset and
            std.mem.eql(u8, name, names.values[0]);

        var occurrence = occurrence_of(held, at, .{
            .carried = if (at.place.last == at.index) bound.carried else null,
            .released = released,
            .rooted = rooted and !std.mem.endsWith(u8, held.path, fuzz_suffix),
        });

        occurrence.capped = bound.capped;

        return switch (use_of(held, &occurrence)) {
            .total => true,
            .refused => walk.bounded_settled(held, at, names, options.item),
            .aliased => |alias| {
                const aliased: Alias = .{
                    .bound = named_bound(held, at, bound, &alias),
                    .name = alias.name,
                };

                return walk.alias_settled(held, at.body, names, &aliased, options.item);
            },
            .destructured => |destructured_offset| {
                const destructured = destructured_at(held, destructured_offset);

                return destructured_added(held, at, names, &destructured);
            },
            .forwarded => |forward| {
                if (names_a_comptime_function(held, at.function, forward.callee)) return true;
                if (accepted_unread(held, at, &forward)) return true;
                return walk.forward_pushed(held, at.function, &forward, options.item);
            },
        };
    }

    fn bounded_settled(
        walk: *Walk,
        held: *const Held,
        at: *const Settled,
        names: *Names,
        item: *const Item,
    ) bool {
        assert(names.count > 0);
        assert(at.index < held.code_tokens.len);

        const context = held.context;
        const typed = resolve_type(held, at.function.view, at.place.typed);
        if (typed.len == 0) return false;

        const offset = held.code_tokens[at.index].offset;
        const position = context.lexer_index_from(offset);
        const member = at.place.last != at.index;

        if (member) {
            if (!std.mem.eql(u8, held.code_text(at.place.last), "len")) return false;
        }

        if (parameter_domains.bracket_index_proven(
            context,
            at.body,
            context.tokens,
            position,
            typed,
        )) return true;
        if (member) return false;

        return switch (parameter_domains.bounded_arithmetic_outcome(
            context,
            at.body,
            offset,
            typed,
        )) {
            .total => true,
            .refused => false,
            .aliased => |name| {
                const written = annotation_text(held, name) orelse typed;

                const aliased: Alias = .{
                    .bound = .{
                        .judging = element_judging(held, at.function.view, written),
                        .typed = written,
                    },
                    .name = name,
                };

                return walk.alias_settled(held, at.body, names, &aliased, item);
            },
            .recorded => |stored| walk.record_settled(held, at.body, stored, item),
        };
    }

    fn subject_settled(
        walk: *Walk,
        held: *const Held,
        at: *const Settled,
        bound: *const Bound,
        options: *const Settling,
    ) Decision {
        assert(bound.typed.len > 0);
        assert(at.index < held.code_tokens.len);

        switch (capture_pushed(held, at, options.queue)) {
            .accepted => return .accepted,
            .refused => return .refused,
            .released, .undecided => {},
        }

        return walk.parameter_settled(held, at, options.item);
    }

    fn alias_settled(
        walk: *Walk,
        held: *const Held,
        body: View,
        names: *Names,
        alias: *const Alias,
        item: *const Item,
    ) bool {
        assert(body.span().end() <= held.source.len);
        assert(alias.name.len > 0);
        assert(item.depth <= depth_max);

        if (copy_asserted(held, body, alias.name)) return true;

        var bound = alias.bound;

        if (!bound.judging.store_total) {
            if (!walk.records_settled(held, body, alias.name, item)) return false;

            bound.judging.records_released = true;
        }

        return names.add(alias.name, &bound);
    }

    fn parameter_settled(
        walk: *Walk,
        held: *const Held,
        at: *const Settled,
        item: *const Item,
    ) Decision {
        const tokens = held.code_tokens;

        assert(at.index > 0);
        assert(at.index < tokens.len);
        assert(at.body.span().end() <= held.source.len);
        assert(at.place.last >= at.index);

        const last = at.place.last;
        const offset = tokens[at.index].offset;

        if (receiver_method_at(held, last)) |method| {
            if (assertion_at(held, at.body, offset) != null) return .undecided;
            return walk.method_settled(held, at, &.{ .item = item, .name = method });
        }

        const typed = at.place.typed;
        if (typed.len == 0) return .undecided;
        if (last == at.index) return walk.optional_orelse_settled(held, at, item);
        if (!at.place.readable) return .undecided;

        const view = at.function.view;

        if (assertion_at(held, at.body, offset) == null) {
            if (payload_exempt(held, view, typed)) return .accepted;

            if (typed[0] == '?') {
                if (!optional_opened(held, last)) {
                    if (payload_exempt(held, view, stripped_payload(typed))) {
                        return walk.optional_field_settled(held, at, item);
                    }
                }
            }
        }

        var effective = typed;

        if (typed[0] == '?') {
            if (orelse_after(held, last)) effective = stripped_payload(typed);
        }

        if (effective.len > 0) {
            const whole = stored_whole(held, .{ .first = at.index, .last = last });

            if (record_field_refused(held, at.body, offset, effective, whole)) {
                if (!walk.record_settled(held, at.body, offset, item)) return .refused;
                if (whole) return .accepted;
                return .released;
            }
        }

        if (stored_whole(held, .{ .first = at.index, .last = last })) {
            if (field_store_total(held, view, typed)) return .accepted;
        }

        if (effective.len == 0) return .undecided;
        if (effective[0] == '?') return .undecided;
        if (!returned_record_at(held, at.body, offset)) return .released;
        return .undecided;
    }

    fn method_settled(
        walk: *Walk,
        held: *const Held,
        at: *const Settled,
        options: *const struct { item: *const Item, name: []const u8 },
    ) Decision {
        assert(options.name.len > 0);
        assert(at.place.last >= at.index);
        assert(at.body.span().end() <= held.source.len);

        const receiver: Receiver = .{
            .forced = field_forced(held, at.place.last + 3) orelse "",
            .method = options.name,
            .typed = at.place.typed,
        };
        const pushed = walk.receiver_pushed(held, at.function, &receiver, options.item);

        return if (pushed) .accepted else .refused;
    }

    fn optional_field_settled(
        walk: *Walk,
        held: *const Held,
        at: *const Settled,
        item: *const Item,
    ) Decision {
        const tokens = held.code_tokens;

        assert(at.place.last < tokens.len);
        assert(at.body.span().end() <= held.source.len);

        const offset = tokens[at.index].offset;
        const value: Span = .{ .length = tokens[at.place.last].end() - offset, .offset = offset };
        const holding = argument_holding(held, at.body, value) orelse return .accepted;
        const callee = callee_text(held, holding.call) orelse return .accepted;
        if (names_a_builtin(callee)) return .accepted;

        var unforced_item = item.*;

        unforced_item.query = .unforced;

        const pushed = walk.forward_pushed(
            held,
            at.function,
            &.{ .call = holding.call, .callee = callee, .position = holding.position },
            &unforced_item,
        );

        assert(!pushed or walk.count > 0);

        return .accepted;
    }

    fn optional_orelse_settled(
        walk: *Walk,
        held: *const Held,
        at: *const Settled,
        item: *const Item,
    ) Decision {
        assert(at.index < held.code_tokens.len);
        assert(at.place.typed.len > 0);

        if (at.place.typed[0] != '?') return .undecided;
        if (!orelse_after(held, at.index)) return .undecided;

        const payload = stripped_payload(at.place.typed);
        if (payload.len == 0) return .undecided;

        const offset = held.code_tokens[at.index].offset;
        const whole = std.mem.eql(u8, token_before(held, offset), "=") and
            declared_name(held, offset) == null;

        if (record_field_refused(held, at.body, offset, payload, whole)) {
            if (!walk.record_settled(held, at.body, offset, item)) return .refused;
            return .released;
        }

        return if (returned_record_at(held, at.body, offset)) .undecided else .released;
    }

    fn receiver_pushed(
        walk: *Walk,
        held: *const Held,
        function: Function,
        receiver: *const Receiver,
        item: *const Item,
    ) bool {
        assert(function.view.span().end() <= held.source.len);
        assert(receiver.method.len > 0);
        assert(item.depth <= depth_max);

        if (item.depth == depth_max) return false;
        if (receiver.typed.len == 0) return false;

        const stripped = type_stripped(receiver.typed);
        const is_this = std.mem.eql(u8, stripped, this_call);

        if (!is_this) {
            if (!is_name_path(stripped)) return false;
        }

        const path = if (is_this)
            NameText.from(receiver.method) orelse return false
        else
            NameText.joined(&.{ .head = stripped, .tail = receiver.method }) orelse return false;

        var next: Item = .{
            .depth = item.depth + 1,
            .forced = .empty,
            .from = .empty,
            .method = false,
            .path = path,
            .position = 0,
            .scope = if (is_this)
                enclosing_scope(function.view)
            else
                naming_scope(held, function.view, stripped),
            .specifier = .empty,
        };

        if (!located_in(held, &next)) return false;
        if (!walk.push(&next)) return false;
        if (receiver.forced.len == 0) return true;

        next.forced = NameText.from(receiver.forced) orelse return false;

        return walk.push(&next);
    }

    fn forward_pushed(
        walk: *Walk,
        held: *const Held,
        function: Function,
        forward: *const Forward,
        item: *const Item,
    ) bool {
        assert(function.view.span().end() <= held.source.len);
        assert(forward.callee.len > 0);
        assert(item.depth <= depth_max);

        if (item.depth == depth_max) return false;
        if (forward.position >= parameter_count_max) return false;

        var next: Item = .{
            .depth = item.depth + 1,
            .forced = .empty,
            .from = .empty,
            .method = false,
            .path = .empty,
            .position = forward.position,
            .query = item.query,
            .scope = function.view.index(),
            .specifier = .empty,
        };

        switch (bound_translated(
            held,
            function,
            &.{ .callee = forward.callee, .offset = forward.call.view.span().offset },
            &next,
        )) {
            .refused => {
                if (!method_tabled(held, function, forward, &next)) return false;
            },
            .translated => {},
            .unbound => {
                const typed = method_tabled(held, function, forward, &next) or
                    capture_translated(held, function, forward, &next);

                if (!typed) {
                    if (!receiver_translated(held, function, forward.callee, &next)) return false;
                }
            },
        }

        if (!located_in(held, &next)) return false;
        if (!walk.push(&next)) return false;

        const close = call_close(held, forward.call) orelse return true;
        const field = field_after(held, close) orelse return true;

        next.forced = NameText.from(field) orelse return false;

        return walk.push(&next);
    }

    fn optional_forwarded(
        walk: *Walk,
        held: *const Held,
        function: Function,
        options: *const struct { body: View, item: *const Item, name: []const u8 },
    ) void {
        assert(options.name.len > 0);
        assert(options.item.query == .unforced);
        assert(function.view.span().end() <= held.source.len);

        const end = options.body.span().end();

        for (positions_before(held, .call, options.body, end)) |position| {
            const node = held.front.view(position) orelse continue;
            if (!options.body.span().contains(node.span().offset)) continue;

            const call = node.as_call() orelse continue;
            const callee = callee_text(held, call) orelse continue;
            if (names_a_builtin(callee)) continue;

            var arguments = call.arguments();

            for (0..arguments.remaining) |index| {
                const argument = arguments.next() orelse break;
                if (!std.mem.eql(u8, scan.trim_ascii(argument.text(held.source)), options.name)) {
                    continue;
                }

                const forward: Forward = .{
                    .call = call,
                    .callee = callee,
                    .position = @intCast(index),
                };

                if (walk.forward_pushed(held, function, &forward, options.item)) continue;

                assert(walk.count <= item_count_max);
            }
        }
    }

    fn record_settled(
        walk: *Walk,
        held: *const Held,
        body: View,
        offset: u32,
        item: *const Item,
    ) bool {
        assert(offset < body.span().end());
        assert(body.span().end() <= held.source.len);
        assert(item.depth <= depth_max);

        var release: Release = .empty;
        const releasing: Releasing = .{ .memo = walk.memo, .release = &release };

        if (!record_release(held, body, offset, releasing)) return false;

        return walk.release_pushed(held, &release, item);
    }

    fn records_settled(
        walk: *Walk,
        held: *const Held,
        body: View,
        name: []const u8,
        item: *const Item,
    ) bool {
        assert(body.span().end() <= held.source.len);
        assert(name.len > 0);
        assert(item.depth <= depth_max);

        var release: Release = .empty;
        const releasing: Releasing = .{ .memo = walk.memo, .release = &release };

        if (!records_released(held, body, name, releasing)) return false;

        return walk.release_pushed(held, &release, item);
    }

    fn release_pushed(
        walk: *Walk,
        held: *const Held,
        release: *const Release,
        item: *const Item,
    ) bool {
        assert(release.count <= release_forward_max);
        assert(item.depth <= depth_max);

        const forwards = release.forwards[0..release.count];
        const functions = release.functions[0..release.count];

        for (forwards, functions) |*forward, function| {
            if (!walk.forward_pushed(held, function, forward, item)) return false;
        }

        return true;
    }
};

const BitLayout = struct {
    layout: View,
    owner: View,
};

const Decision = enum { accepted, refused, released, undecided };

const Domain = struct {
    body: View,
    function: Function,
    name: []const u8,
    typed: []const u8,
};

pub const Receiver = struct {
    forced: []const u8,
    method: []const u8,
    typed: []const u8,
};

const Settled = struct {
    body: View,
    function: Function,
    index: u32,
    place: Place,
};

const Subject = struct {
    first: u32,
    last: u32,
};

const Place = struct {
    deferred: []const u8,
    judging: Judging,
    last: u32,
    readable: bool,
    stepped: bool,
    typed: []const u8,

    const none: Place = .{
        .deferred = "",
        .judging = unresolved_bound().judging,
        .last = 0,
        .readable = false,
        .stepped = false,
        .typed = "",
    };
};

const Placed = union(enum) {
    handled,
    place: Place,
    refused,
};

const Pending = struct {
    bound: Bound,
    capture_end: u32,
    name: []const u8,
    start: u32,
};

const PendingQueue = struct {
    count: u32,
    items: [pending_max]Pending,

    fn push(queue: *PendingQueue, entry: *const Pending) bool {
        assert(queue.count <= pending_max);
        assert(entry.name.len > 0);

        if (queue.count == pending_max) return false;

        queue.items[queue.count] = entry.*;
        queue.count += 1;

        return true;
    }
};

pub const SwitchCapture = struct {
    body_start: u32,
    name: []const u8,
    payload: []const u8,
};

pub const SwitchCaptures = struct {
    arms: [switch_capture_max]View,
    captures: [switch_capture_max]SwitchCapture,
    count: u32,
    overflow: bool,
};

const Settling = struct {
    capture_end: u32,
    item: *const Item,
    queue: *PendingQueue,
    start: u32,
};

const Occurrence = struct {
    arithmetic_total: bool,
    body: View,
    capped: ?float_operands.Capped = null,
    carried: ?Bounds = null,
    fields_readable: bool,
    index: u32,
    last: u32,
    records_released: bool,
    scalar: bool,
    stepped: bool,
    store_total: bool,
    typed: []const u8,
    whole: bool,
};

const Bounds = struct {
    limit: ?Range,
    range: ?Range,
    sized: bool,
};

const Passed = struct {
    bounds: Bounds,
    value: Span,
};

const Derived = struct {
    bounds: *const Bounds,
    callee: []const u8,
    limited: bool,
    masked: bool,
    value: Span,
};

const Division = enum { modulus, quotient, remainder };

const Operated = union(enum) {
    passed: Passed,
    use: Use,
};

const ReaderUse = enum { allowed, refused, released };
const Readers = enum { forwarded, limited, unlimited };

pub const Memo = struct {
    packages: Packages,
    reader_count: u32,
    readers: [readers_slot_count]ReadersSlot,
    spelling_count: u32,
    spellings: [spelling_slot_count]SpellingSlot,

    const ReadersKey = struct {
        container: u32,
        field: []const u8,
        path: []const u8,
    };

    const ReadersSlot = struct {
        container: u32,
        hash: u64,
        verdict: Readers,
    };

    const SpellingKey = struct {
        path: []const u8,
        scope: u32,
        written: []const u8,
    };

    const SpellingSlot = struct {
        hash: u64,
        scope: u32,
        text: NameText,
    };

    pub fn init(memo: *Memo) void {
        memo.packages.init();
        memo.reader_count = 0;
        memo.spelling_count = 0;

        assert(memo.reader_count == 0);
        assert(memo.packages.count == 0);
    }

    fn readers_hash(key: *const ReadersKey) u64 {
        assert(key.field.len > 0);
        assert(key.path.len <= std.math.maxInt(u32));

        var hasher = std.hash.Fnv1a_64.init();

        hasher.update(key.path);
        hasher.update(&.{0});
        hasher.update(key.field);

        return hasher.final();
    }

    fn readers_get(memo: *const Memo, key: *const ReadersKey) ?Readers {
        assert(memo.reader_count <= readers_slot_count);
        assert(key.field.len > 0);

        const hash = readers_hash(key);

        for (memo.readers[0..memo.reader_count]) |*slot| {
            if (slot.hash != hash) continue;
            if (slot.container != key.container) continue;

            return slot.verdict;
        }

        return null;
    }

    fn spelling_hash(key: *const SpellingKey) u64 {
        assert(key.written.len > 0);
        assert(key.path.len <= std.math.maxInt(u32));

        var hasher = std.hash.Fnv1a_64.init();

        hasher.update(key.path);
        hasher.update(&.{0});
        hasher.update(key.written);

        return hasher.final();
    }

    fn spelling_get(memo: *const Memo, key: *const SpellingKey) ?*const NameText {
        assert(key.written.len > 0);
        assert(spelling_slot_count > 0);

        const hash = spelling_hash(key);

        for (memo.spellings[0..@min(memo.spelling_count, spelling_slot_count)]) |*slot| {
            if (slot.hash != hash) continue;
            if (slot.scope != key.scope) continue;

            return &slot.text;
        }

        return null;
    }

    fn spelling_put(memo: *Memo, hash: u64, scope: u32, text: *const NameText) *const NameText {
        assert(text.length <= name_bytes_max);
        assert(memo.spelling_count < std.math.maxInt(u32));

        const slot = &memo.spellings[memo.spelling_count % spelling_slot_count];

        slot.* = .{ .hash = hash, .scope = scope, .text = text.* };
        memo.spelling_count += 1;

        return &slot.text;
    }

    fn readers_put(memo: *Memo, key: *const ReadersKey, verdict: Readers) void {
        assert(memo.reader_count <= readers_slot_count);
        assert(key.field.len > 0);

        if (memo.reader_count == readers_slot_count) return;

        memo.readers[memo.reader_count] = .{
            .container = key.container,
            .hash = readers_hash(key),
            .verdict = verdict,
        };
        memo.reader_count += 1;

        assert(memo.reader_count <= readers_slot_count);
    }
};

const Release = struct {
    count: u32,
    forwards: [release_forward_max]Forward,
    functions: [release_forward_max]Function,

    const empty: Release = .{ .count = 0, .forwards = undefined, .functions = undefined };

    fn add(release: *Release, function: Function, forward: *const Forward) bool {
        assert(release.count <= release_forward_max);
        assert(forward.callee.len > 0);

        if (release.count == release_forward_max) return false;

        release.forwards[release.count] = forward.*;
        release.functions[release.count] = function;
        release.count += 1;

        return true;
    }

    fn joined(release: *Release, other: *const Release) bool {
        assert(release.count <= release_forward_max);
        assert(other.count <= release_forward_max);

        const forwards = other.forwards[0..other.count];
        const functions = other.functions[0..other.count];

        for (forwards, functions) |*forward, function| {
            if (!release.add(function, forward)) return false;
        }

        return true;
    }
};

const Releasing = struct {
    memo: *Memo,
    release: *Release,
};

pub const Cache = struct {
    bytes: [cache_bytes_max]u8,
    memo: Memo,
    slots: [cache_slot_count]Slot,
    used: u32,

    const Slot = struct {
        length: u8,
        method: bool,
        occupied: bool,
        offset: u16,
        position: u8,
        query: Query,
        result: bool,
        scope: u32,
    };

    const Key = struct {
        method: bool,
        path: []const u8,
        position: u32,
        query: Query,
        scope: u32,
    };

    pub fn init(cache: *Cache) void {
        cache.used = 0;

        for (&cache.slots) |*slot| slot.occupied = false;

        cache.memo.init();

        assert(cache.used == 0);
        assert(!cache.slots[0].occupied);
    }

    fn hash_of(key: *const Key) u64 {
        assert(key.path.len > 0);
        assert(key.position < parameter_count_max);

        var hasher = std.hash.Fnv1a_64.init();
        const tag: u8 = @backingInt(key.query);
        const method_byte: u8 = @intFromBool(key.method);
        const position_byte: u8 = @intCast(key.position);

        hasher.update(std.mem.asBytes(&key.scope));
        hasher.update(&.{ tag, method_byte, position_byte });
        hasher.update(key.path);

        return hasher.final();
    }

    fn matches(cache: *const Cache, slot: *const Slot, key: *const Key) bool {
        assert(slot.occupied);
        assert(key.path.len > 0);

        if (slot.scope != key.scope) return false;
        if (slot.query != key.query) return false;
        if (slot.method != key.method) return false;
        if (slot.position != key.position) return false;
        if (slot.length != key.path.len) return false;

        const stored = cache.bytes[slot.offset .. @as(usize, slot.offset) + slot.length];

        return std.mem.eql(u8, stored, key.path);
    }

    fn get(cache: *const Cache, key: *const Key) ?bool {
        assert(cache.used <= cache_bytes_max);
        assert(key.path.len > 0);

        if (key.path.len > std.math.maxInt(u8)) return null;

        const base: u32 = @intCast(hash_of(key) % cache_slot_count);

        for (0..cache_probe_max) |step| {
            const index: u32 = (base + @as(u32, @intCast(step))) % cache_slot_count;
            const slot = &cache.slots[index];
            if (!slot.occupied) return null;
            if (cache.matches(slot, key)) return slot.result;
        }

        return null;
    }

    fn put(cache: *Cache, key: *const Key, result: bool) void {
        assert(cache.used <= cache_bytes_max);
        assert(key.path.len > 0);

        if (key.path.len > std.math.maxInt(u8)) return;
        if (cache.used + key.path.len > cache_bytes_max) return;

        const base: u32 = @intCast(hash_of(key) % cache_slot_count);

        for (0..cache_probe_max) |step| {
            const index: u32 = (base + @as(u32, @intCast(step))) % cache_slot_count;
            const slot = &cache.slots[index];

            if (slot.occupied) {
                if (cache.matches(slot, key)) {
                    slot.result = result;

                    return;
                }

                continue;
            }

            const offset: u16 = @intCast(cache.used);
            const length: u8 = @intCast(key.path.len);

            @memcpy(cache.bytes[cache.used .. cache.used + key.path.len], key.path);
            cache.used += @intCast(key.path.len);

            slot.* = .{
                .length = length,
                .method = key.method,
                .occupied = true,
                .offset = offset,
                .position = @intCast(key.position),
                .query = key.query,
                .result = result,
                .scope = key.scope,
            };

            return;
        }
    }
};

const Indexed = struct {
    element: []const u8,
    span: Span,
};

const Translated = enum { refused, translated, unbound };
const ProvenStep = enum { handled, refused, stepped, unknown };
const FieldKind = enum { known, none, unknown };

const ConditionBounds = struct {
    close: usize,
    open: usize,
};

const ScopedCapture = struct {
    body_start: u32,
    end: u32,
    name: []const u8,
    pointer: bool,
};

pub const FieldPath = struct {
    first: u32,
    last: u32,
};

const alias_count_max: u32 = 32;
const annotation_scan_max: u32 = 32;
const cache_bytes_max: u32 = 16_384;
const cache_probe_max: u32 = 8;
const cache_slot_count: u32 = 512;

const arithmetic_words = [_][]const u8{
    "%",
    "%=",
    "*",
    "*=",
    "+",
    "+=",
    "-",
    "-=",
    "/",
    "/=",
};

const bitwise_assignment_words = [_][]const u8{ "&=", "^=", "|=" };
const bitwise_words = [_][]const u8{ "&", "^", "and", "or", "|" };
const capture_scan_max: u32 = 16;
const clamp_call = "std.math.clamp";
const comparison_words = [_][]const u8{ "==", "!=", "<", "<=", ">", ">=" };
const compile_error_word = "@compileError";
const constant_divisions = [_][]const u8{ "@divFloor", "@divTrunc", "@mod", "@rem" };
const alias_depth_max: u32 = 4;
const annotation_token_max: u32 = 16;
const derived_words = [_][]const u8{ "&", "*%", "*|", "+%", "+|", "-%", "-|", "^", "|" };
const destructure_count_max: u32 = 8;
const division_assignments = [_][]const u8{ "%=", "/=" };
const division_words = [_][]const u8{ "%", "/" };
const encode_call = "std.mem.writeInt";
pub const field_call = "@field";
const guard_word_count_max: u32 = 8;
const if_scan_max: u32 = 32;
const import_word = "@import";
const inspection_words = [_][]const u8{ ".", "[", "(" };
const follow_depth_max: u32 = 4;
const fuzz_suffix = "_fuzz.zig";
const literal_openers = [_][]const u8{ "&", "(", ",", ":", "=", "return", "{" };
const list_store_methods = [_][]const u8{
    "append",
    "appendAssumeCapacity",
    "appendBounded",
    "appendSlice",
    "appendSliceAssumeCapacity",
    "appendSliceBounded",
};

pub const item_count_max: u32 = 32;
const loop_prefix_max: u32 = 4;
const name_bytes_max: u32 = 128;
const operand_step_max: u32 = 16;
const operation_count_max: u32 = 4;
const orelse_word = "orelse";
const partial_count_max: u32 = 32;
const partial_visit_max: u32 = 64;
const path_bytes_max: u32 = 1024;
const pending_max: u32 = 32;
const pointer_sized_types = [_][]const u8{ "isize", "usize" };

const precedence_levels = [_][]const []const u8{
    &.{"or"},
    &.{"and"},
    &comparison_words,
    &.{ "&", "^", "|", "catch", "orelse" },
    &.{ "<<", "<<|", ">>" },
    &.{ "+", "++", "+%", "+|", "-", "-%", "-|" },
    &.{ "%", "*", "**", "*%", "*|", "/", "||" },
};

const prefix_words = [_][]const u8{ "!", "~" };

const print_methods = [_][]const u8{
    "allocPrint",
    "allocPrintSentinel",
    "bufPrint",
    "bufPrintZ",
    "comptimePrint",
    "print",
};

const processed_max: u32 = 256;
const readers_slot_count: u32 = 64;
const refused_step: Step = .{ .settled = false };
const release_forward_max: u32 = 8;
const resolution_step_max: u32 = 16;
const returned_constants = [_][]const u8{ "false", "null", "true" };

const results_derived = [_][]const u8{
    "@abs",
    "@addWithOverflow",
    "@bitReverse",
    "@byteSwap",
    "@clz",
    "@ctz",
    "@intCast",
    "@max",
    "@min",
    "@mulWithOverflow",
    "@popCount",
    "@shlWithOverflow",
    "@subWithOverflow",
};

const shift_words = [_][]const u8{ "<<", "<<=", ">>", ">>=" };
const spelling_slot_count: u32 = 128;
const statement_openers = [_][]const u8{
    ")",
    ";",
    "=>",
    "defer",
    "else",
    "errdefer",
    "{",
    "|",
    "}",
};

const switch_capture_max: u32 = 24;
const type_prefixes = [_][]const u8{ "?", "[]const ", "[]" };
const type_word = "type";
const widening_words = prefix_words ++ [_][]const u8{orelse_word};
const wrapping_words = [_][]const u8{
    "*%",
    "*%=",
    "*|",
    "*|=",
    "+%",
    "+%=",
    "+|",
    "+|=",
    "-%",
    "-%=",
    "-|",
    "-|=",
};

fn valueless(held: *const Held, function: View, typed: []const u8) bool {
    assert(typed.len > 0);
    assert(function.span().end() <= held.source.len);

    const context = held.context;
    if (scan.word_listed(context.conventions.parameter_valueless_types, typed)) return true;
    return zig_closed_std_type(context, function, typed);
}

fn located_in(held: *const Held, item: *Item) bool {
    assert(held.source.len > 0);
    assert(item.depth <= depth_max);

    if (held.local) return true;
    if (item.from.length > 0) return true;

    const basename = std.Io.Dir.path.basename(held.path);

    item.from = PathText.from(held.path) orelse return false;
    item.specifier = PathText.from(basename) orelse return false;

    return true;
}

pub fn accepts(context: *const Context, origin: Function, callee: []const u8, position: u32) bool {
    assert(callee.len > 0);
    assert(origin.view.span().end() <= context.source.len);
    assert(position < parameter_count_max);

    return walked_cached(context, origin, callee, .{
        .cache = null,
        .position = position,
        .query = .accepts,
    });
}

pub fn returned_type_local(context: *const Context, origin: Function, call: View.Call) ?[]const u8 {
    assert(origin.view.span().end() <= context.source.len);
    assert(call.view.span().end() <= context.source.len);

    if (context.front.language != .zig) return null;

    const imports = context.imports orelse return null;
    const held = Held.local_of(context);
    const callee = callee_text(&held, call) orelse return null;

    var item: Item = .{
        .depth = 0,
        .forced = .empty,
        .from = .empty,
        .method = false,
        .path = .empty,
        .position = 0,
        .scope = origin.view.index(),
        .specifier = .empty,
    };

    var cursor: Cursor = .{
        .applied = "",
        .calling = false,
        .held = held,
        .lexical = true,
        .path = .empty,
        .pending = .empty,
        .result = "",
        .scope = origin.view,
    };

    if (!applied_translated(&held, origin, callee, &cursor)) {
        if (!receiver_translated(&held, origin, callee, &item)) return null;

        cursor.path = item.path;
    }

    var spare: Memo = undefined;

    spare.init();

    var walk: Walk = .{
        .context = context,
        .count = 0,
        .foreign = undefined,
        .imports = imports,
        .items = undefined,
        .memo = &spare,
        .query = .returns,
    };

    return walk.result_of(&cursor, &item);
}

pub fn mutates(context: *const Context, origin: Function, callee: []const u8) bool {
    assert(callee.len > 0);
    assert(origin.view.span().end() <= context.source.len);

    return walked_cached(context, origin, callee, .{
        .cache = null,
        .position = 0,
        .query = .mutates,
    });
}

pub fn mutates_cached(
    context: *const Context,
    cache: ?*Cache,
    origin: Function,
    callee: []const u8,
) bool {
    assert(callee.len > 0);
    assert(origin.view.span().end() <= context.source.len);
    if (cache) |cached| assert(cached.used <= cache_bytes_max);

    return walked_cached(context, origin, callee, .{
        .cache = cache,
        .position = 0,
        .query = .mutates,
    });
}

fn walked_cached(
    context: *const Context,
    origin: Function,
    callee: []const u8,
    options: struct { cache: ?*Cache, position: u32, query: Query },
) bool {
    assert(callee.len > 0);
    assert(origin.view.span().end() <= context.source.len);
    assert(options.position < parameter_count_max);

    if (context.front.language != .zig) return false;

    const held = Held.local_of(context);

    var first: Item = .{
        .depth = 0,
        .forced = .empty,
        .from = .empty,
        .method = false,
        .path = .empty,
        .position = options.position,
        .query = options.query,
        .scope = origin.view.index(),
        .specifier = .empty,
    };

    if (!receiver_translated(&held, origin, callee, &first)) return false;

    const key: Cache.Key = .{
        .method = first.method,
        .path = first.path.slice(),
        .position = first.position,
        .query = options.query,
        .scope = enclosing_scope(origin.view),
    };

    const cache = if (first.from.length == 0) options.cache else null;

    if (cache) |cached| {
        if (cached.get(&key)) |result| return result;
    }

    var spare: Memo = undefined;

    spare.init();

    const memo = if (options.cache) |cached| &cached.memo else &spare;
    const result = walked_run(context, memo, &first, options.query);

    if (cache) |cached| cached.put(&key, result);

    return result;
}

fn walked_run(
    context: *const Context,
    memo: *Memo,
    first: *const Item,
    query: Query,
) bool {
    assert(first.path.length > 0);
    assert(first.depth == 0);

    var walk: Walk = .{
        .context = context,
        .count = 0,
        .foreign = undefined,
        .imports = context.imports,
        .items = undefined,
        .memo = memo,
        .query = query,
    };

    if (!walk.push(first)) return false;

    return walk.drained();
}

pub fn parameter_accepts(
    context: *const Context,
    cache: *Cache,
    function: Function,
    options: *const struct {
        body: View,
        name: []const u8,
        parameter: Parameter,
        typed: []const u8,
    },
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(options.body.span().end() <= context.source.len);
    assert(options.name.len > 0);

    if (options.typed.len == 0) return false;

    var walk: Walk = .{
        .context = context,
        .count = 0,
        .foreign = undefined,
        .imports = context.imports,
        .items = undefined,
        .memo = &cache.memo,
        .query = .accepts,
    };

    if (parameter_domains.compiler_checks_format(context, options.body, options.parameter)) {
        return true;
    }

    const held = Held.local_of(context);
    const item: Item = .{
        .depth = 0,
        .forced = .empty,
        .from = .empty,
        .method = false,
        .path = .empty,
        .position = 0,
        .scope = function.view.index(),
        .specifier = .empty,
    };
    const domain: Domain = .{
        .body = options.body,
        .function = function,
        .name = options.name,
        .typed = switch (walk.type_spelled(&held, function.view, options.typed)) {
            .known => |spelled| spelled,
            .stale, .written => options.typed,
        },
    };

    if (!walk.domain_settled(&held, &domain, &item)) return false;

    return walk.drained();
}

pub fn forces_an_optional(
    context: *const Context,
    function: Function,
    parameter: Parameter,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    if (forces_a_value(context, function, parameter)) return true;

    const position = parameter.name orelse return true;
    const body = function.body() orelse return false;
    var spare: Memo = undefined;

    spare.init();

    var walk: Walk = .{
        .context = context,
        .count = 0,
        .foreign = undefined,
        .imports = context.imports,
        .items = undefined,
        .memo = &spare,
        .query = .unforced,
    };
    const held = Held.local_of(context);
    const item: Item = .{
        .depth = 0,
        .forced = .empty,
        .from = .empty,
        .method = false,
        .path = .empty,
        .position = 0,
        .query = .unforced,
        .scope = function.view.index(),
        .specifier = .empty,
    };

    walk.optional_forwarded(&held, function, &.{
        .body = body,
        .item = &item,
        .name = context.front_text(position),
    });

    const drained = walk.drained();

    if (drained) assert(!walk.forced);
    return walk.forced;
}

fn forces_a_value(context: *const Context, function: Function, parameter: Parameter) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);

    const position = parameter.name orelse return true;
    const name = context.front_text(position);
    const body = function.body() orelse return false;
    const tokens = scylla.stream.in_span(Token, context.code_tokens, body.span());

    assert(name.len > 0);

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (index + 1 == tokens.len) continue;

        const next = context.text(tokens[index + 1]);

        if (support.starts_a_force_unwrap(context, tokens, index + 1)) {
            if (!parameter_domains.optional_unwrap_proven(context, body, name, token.offset)) {
                return true;
            }

            continue;
        }

        if (index + 2 == tokens.len) continue;
        if (!std.mem.eql(u8, next, orelse_word)) continue;
        if (std.mem.eql(u8, context.text(tokens[index + 2]), "unreachable")) return true;
    }

    return false;
}

fn receiver_translated(
    held: *const Held,
    function: Function,
    callee: []const u8,
    item: *Item,
) bool {
    assert(callee.len > 0);
    assert(item.depth <= depth_max);
    assert(function.view.span().end() <= held.source.len);

    item.method = false;

    if (std.mem.startsWith(u8, callee, this_call ++ ".")) {
        item.path = NameText.from(callee[this_call.len + 1 ..]) orelse return false;
        item.scope = enclosing_scope(function.view);

        return true;
    }

    if (import_specifier(callee)) |specifier| {
        const suffix = import_suffix(callee);
        if (suffix.len == 0) return false;

        item.from = PathText.from(held.path) orelse return false;
        item.path = NameText.from(suffix) orelse return false;
        item.scope = root_node;
        item.specifier = PathText.from(specifier) orelse return false;

        return true;
    }

    const dot = std.mem.findScalar(u8, callee, '.') orelse {
        item.path = NameText.from(callee) orelse return false;

        return true;
    };

    if (dot == 0) return false;

    const head = callee[0..dot];
    const rest = callee[dot + 1 ..];
    const typed = parameter_type_named(held, function, head) orelse {
        item.path = NameText.from(callee) orelse return false;

        return true;
    };

    if (typed.len == 0) return false;

    const stripped = type_stripped(typed);

    if (std.mem.eql(u8, stripped, this_call)) {
        item.path = NameText.from(rest) orelse return false;
        item.scope = enclosing_scope(function.view);
        item.method = true;

        return true;
    }

    if (!is_name_path(stripped)) return false;

    item.path = NameText.joined(&.{ .head = stripped, .tail = rest }) orelse return false;
    item.method = true;

    return true;
}

fn applied_translated(
    held: *const Held,
    function: Function,
    callee: []const u8,
    cursor: *Cursor,
) bool {
    assert(callee.len > 0);
    assert(function.view.span().end() <= held.source.len);

    const dot = std.mem.findScalar(u8, callee, '.') orelse return false;
    if (dot == 0) return false;
    if (dot + 1 == callee.len) return false;

    const typed = parameter_type_named(held, function, callee[0..dot]) orelse return false;
    if (typed.len == 0) return false;

    const stripped = type_stripped(typed);
    if (stripped.len == 0) return false;

    const generic = type_call(stripped) orelse return false;
    const pending = NameText.from(callee[dot + 1 ..]) orelse return false;
    const path = NameText.from(generic) orelse return false;

    cursor.applied = applied_of(held, stripped);
    cursor.calling = true;
    cursor.path = path;
    cursor.pending = pending;

    return true;
}

fn parameter_type_named(held: *const Held, function: Function, name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    assert(function.view.span().end() <= held.source.len);

    var parameters = function.parameters();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse return null;
        const position = parameter.name orelse continue;
        if (!std.mem.eql(u8, held.token_text(position), name)) continue;

        const span = parameter.type_span orelse return null;

        return scan.trim_ascii(held.span_text(span));
    }

    return null;
}

fn std_advanced(cursor: *Cursor, spelled: []const u8) bool {
    assert(cursor.path.length > 0);
    assert(spelled.len > 0);

    const inner = NameText.joined(&.{
        .head = import_suffix(spelled),
        .tail = cursor.path.rest(),
    }) orelse return false;

    if (inner.length == 0) return false;

    cursor.path = NameText.joined(&.{ .head = "std", .tail = inner.slice() }) orelse return false;

    return true;
}

fn type_plain(typed: []const u8) bool {
    assert(typed.len <= std.math.maxInt(u32));

    if (typed.len == 0) return false;
    if (std.mem.eql(u8, typed, "bool")) return true;
    if (scan.word_in(&float_types, typed)) return true;
    return integer_type(typed);
}

fn type_prefix_length(typed: []const u8) u32 {
    assert(typed.len <= std.math.maxInt(u32));

    var length: usize = 0;

    for (0..wrapper_depth_max) |_| {
        const rest = typed[length..];

        for (type_prefixes) |prefix| {
            if (!std.mem.startsWith(u8, rest, prefix)) continue;

            length += prefix.len;

            break;
        } else break;
    }

    assert(length <= typed.len);

    return @intCast(length);
}

fn type_stripped(typed: []const u8) []const u8 {
    assert(typed.len > 0);

    var text = scan.trim_ascii(typed);

    for (0..4) |_| {
        if (std.mem.startsWith(u8, text, "?")) {
            text = scan.trim_ascii(text[1..]);
        } else if (std.mem.startsWith(u8, text, "*")) {
            text = scan.trim_ascii(text[1..]);
        } else if (std.mem.startsWith(u8, text, "const ")) {
            text = scan.trim_ascii(text["const ".len..]);
        } else {
            break;
        }
    }

    assert(text.len <= typed.len);

    return text;
}

fn receiver_mutable(held: *const Held, function: Function, item: *const Item) bool {
    assert(function.view.span().end() <= held.source.len);
    assert(item.depth <= depth_max);

    if (!item.method) return false;

    const receiver = parameter_at(function, 0) orelse return false;
    const span = receiver.type_span orelse return false;
    const typed = scan.trim_ascii(held.span_text(span));

    if (!std.mem.startsWith(u8, typed, "*")) return false;
    return !scan.find_word(&.{ .haystack = typed, .name = "const" });
}

fn field_path(options: *const struct { rest: []const u8, typed: []const u8 }) ?NameText {
    assert(options.typed.len > 0);
    assert(options.rest.len < name_bytes_max);

    if (options.rest.len == 0) return null;

    const stripped = type_stripped(options.typed);
    if (!is_name_path(stripped)) return null;

    return NameText.joined(&.{ .head = stripped, .tail = options.rest });
}

fn inside_a_function(view: View) bool {
    assert(view.index() < view.node_count());

    var current = view.parent();

    for (0..scope_depth_max) |_| {
        const above = current orelse return false;
        if (above.category() == .function) return true;

        current = above.parent();
    }

    return true;
}

fn declares_extern(held: *const Held, node: View) bool {
    assert(node.span().end() <= held.source.len);

    const tokens = tokens_within(held, node.span());

    for (tokens) |token| {
        const text = held.text_of(token);

        if (std.mem.eql(u8, text, "fn")) return false;
        if (std.mem.eql(u8, text, extern_word)) return true;
    }

    return false;
}

fn records_released(held: *const Held, body: View, name: []const u8, releasing: Releasing) bool {
    assert(body.span().end() <= held.source.len);
    assert(name.len > 0);
    assert(releasing.release.count <= release_forward_max);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, body.span().offset);

    for (tokens[first..], first..) |token, index| {
        if (token.offset >= body.span().end()) break;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, held.text_of(token), name)) continue;

        const dotted = index > 0 and std.mem.eql(u8, held.text_of(tokens[index - 1]), ".");
        if (dotted) continue;

        if (store_target(held, body, token.offset) == null) continue;
        if (!record_release(held, body, token.offset, releasing)) return false;
    }

    return true;
}

fn record_release(held: *const Held, body: View, offset: u32, releasing: Releasing) bool {
    assert(offset < body.span().end());
    assert(body.span().end() <= held.source.len);
    assert(releasing.release.count <= release_forward_max);

    const target = store_target(held, body, offset) orelse return false;
    const typed = member_field_type(held, target.container, target.field) orelse return false;
    if (field_store_total(held, target.container, typed)) return true;

    const key: Memo.ReadersKey = .{
        .container = target.container.index(),
        .field = target.field,
        .path = held.path,
    };

    const remembered = releasing.memo.readers_get(&key);
    if (remembered == .limited) return false;
    if (remembered == .unlimited) return true;

    var found: Release = .empty;
    const verdict = readers_judged(held, &target, &found);

    if (remembered == null) releasing.memo.readers_put(&key, verdict);

    if (verdict == .limited) return false;
    return releasing.release.joined(&found);
}

fn passed_in_a_record(held: *const Held, body: View, offset: u32) ?Use {
    assert(offset < body.span().end());
    assert(body.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const start = token_index_at(tokens, body.span().offset);
    const target = token_index_at(tokens, offset);
    if (target <= start) return null;

    const open = enclosing_brace(held, tokens, .{ .start = start, .target = target }) orelse
        return null;
    if (open < start + 2) return null;
    if (initializer_field_from(held, .{ .first = open + 1, .target = target }) == null) {
        return null;
    }

    if (!scan.word_in(&.{ "(", "," }, held.text_of(tokens[open - 2]))) return null;

    const literal = passed_literal(held, open) orelse return .refused;
    const holding = argument_holding(held, body, literal) orelse return .refused;
    const callee = callee_text(held, holding.call) orelse return .refused;
    if (names_a_builtin(callee)) return null;

    return .{
        .forwarded = .{ .call = holding.call, .callee = callee, .position = holding.position },
    };
}

fn declares_a_field(held: *const Held, index: u32) bool {
    const tokens = held.code_tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    const after = index_from(tokens, index + 1) orelse return false;
    if (!std.mem.eql(u8, held.text_of(tokens[after]), ":")) return false;

    const before = index_before(tokens, index) orelse return false;

    return scan.word_in(&.{ ",", ";", "{", "}" }, held.text_of(tokens[before]));
}

fn brace_partner_end(held: *const Held, offset: u32) ?u32 {
    assert(offset < held.source.len);
    assert(held.source[offset] == '{');

    const context = held.context;
    const close = context.pairs.partner_of(context.lexer_index_from(offset)) orelse return null;

    return context.tokens[close].end();
}

fn readers_judged(held: *const Held, target: *const StoreTarget, release: *Release) Readers {
    assert(target.field.len > 0);
    assert(release.count == 0);

    if (domain_lookups.fields_computed(held)) return .limited;

    var readers = domain_lookups.readers_of(held, &.{
        .container = target.container.index(),
        .field = target.field,
    });

    for (0..held.code_tokens.len) |_| {
        const index = readers.next() orelse break;
        if (!reads_a_member(held, index)) continue;
        if (!reader_judged(held, target, index, release)) return .limited;
    }

    return if (release.count == 0) .unlimited else .forwarded;
}

pub fn reads_a_member(held: *const Held, index: u32) bool {
    const tokens = held.code_tokens;

    assert(index < tokens.len);
    assert(tokens[index].end() <= held.source.len);

    if (std.mem.eql(u8, held.text_of(tokens[index]), field_call)) {
        return !field_call_on_a_type(held, index);
    }

    if (tokens[index].kind != .identifier) return false;

    const dot = index_before(tokens, index) orelse return false;
    if (!std.mem.eql(u8, held.text_of(tokens[dot]), ".")) return false;

    const after = index_from(tokens, index + 1) orelse return true;

    return !std.mem.eql(u8, held.text_of(tokens[after]), "(");
}

fn field_call_on_a_type(held: *const Held, index: u32) bool {
    const tokens = held.code_tokens;

    assert(index < tokens.len);
    assert(std.mem.eql(u8, held.text_of(tokens[index]), field_call));

    if (index + 2 >= tokens.len) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[index + 1]), "(")) return false;
    if (tokens[index + 2].kind != .identifier) return false;

    const last = field_path_end(held, index + 2);
    if (last + 1 >= tokens.len) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[last + 1]), ",")) return false;

    const text = held.text_of(tokens[last]);

    assert(text.len > 0);

    return std.ascii.isUpper(text[0]);
}

fn reader_judged(
    held: *const Held,
    target: *const StoreTarget,
    index: u32,
    release: *Release,
) bool {
    const tokens = held.code_tokens;

    assert(index < tokens.len);
    assert(target.field.len > 0);

    const dot = index_before(tokens, index) orelse return true;

    assert(std.mem.eql(u8, held.text_of(tokens[dot]), "."));

    const reading = domain_lookups.reading_at(held, index);
    const before = index_before(tokens, dot) orelse return true;

    if (tokens[before].kind != .identifier) {
        const text = held.text_of(tokens[before]);
        if (scan.word_in(&.{ ")", "*", "?", "]", "}" }, text)) return false;

        reading.* = .released;

        return true;
    }

    const head = reader_head(held, before) orelse return false;

    if (reading.* == .unknown) {
        reading.* = reading_of(held, .{ .end = before, .head = head });
        if (reading.passes(target.container.index())) return true;
    }

    const use = if (field_written(held, head))
        .released
    else
        reader_use(held, target, head, release);

    if (use == .released) reading.* = .released;

    return use != .refused;
}

fn reading_of(held: *const Held, path: struct { end: u32, head: u32 }) DomainIndex.Reading {
    const tokens = held.code_tokens;

    assert(path.head <= path.end);
    assert(path.end < tokens.len);

    const node = held.front.function_at(tokens[path.head].offset) orelse return .untyped;
    const function = node.as_function() orelse return .untyped;
    const block = function.body() orelse return .untyped;
    const raw = path_type_at(held, block, .{ .end = path.end, .head = path.head }) orelse
        return .untyped;
    const typed = resolve_type(held, node, strip_pointer_type(raw) orelse raw);
    if (typed.len == 0) return .untyped;

    const container = struct_scope(held, node, typed) orelse return .untyped;

    return .of(container.index());
}

fn field_written(held: *const Held, head: u32) bool {
    const tokens = held.code_tokens;

    assert(head < tokens.len);
    assert(tokens[head].kind == .identifier);

    const last = field_path_end(held, head);
    const offset = tokens[head].offset;
    const value: Span = .{ .offset = offset, .length = tokens[last].end() - offset };

    return assigned_to(held, value);
}

fn reader_use(
    held: *const Held,
    target: *const StoreTarget,
    head: u32,
    release: *Release,
) ReaderUse {
    const tokens = held.code_tokens;

    assert(head < tokens.len);
    assert(tokens[head].kind == .identifier);
    assert(target.field.len > 0);

    const offset = tokens[head].offset;
    const node = held.front.function_at(offset) orelse return .refused;
    const function = node.as_function() orelse return .refused;
    const body = function.body() orelse return .refused;
    if (!body.span().contains(offset)) return .refused;

    const last = field_path_end(held, head);

    if (head > 0) {
        if (last > head) {
            if (stored_whole(held, .{ .first = head, .last = last })) {
                if (reader_copy_allowed(held, body, offset, target)) return .allowed;
            }
        }
    }

    const occurrence: Occurrence = .{
        .arithmetic_total = false,
        .body = body,
        .fields_readable = true,
        .index = head,
        .last = last,
        .records_released = false,
        .scalar = false,
        .stepped = last > head,
        .store_total = false,
        .typed = "",
        .whole = false,
    };

    return switch (use_of(held, &occurrence)) {
        .total => .released,
        .aliased, .destructured, .refused => .refused,
        .forwarded => |forward| {
            if (names_a_comptime_function(held, function, forward.callee)) return .released;
            return if (release.add(function, &forward)) .allowed else .refused;
        },
    };
}

fn reader_copy_allowed(
    held: *const Held,
    body: View,
    offset: u32,
    target: *const StoreTarget,
) bool {
    assert(offset < body.span().end());
    assert(target.field.len > 0);

    if (store_target(held, body, offset)) |other| {
        if (other.container.index() != target.container.index()) return false;
        return std.mem.eql(u8, other.field, target.field);
    }

    return stored_in_field_or_deref(held, offset);
}

fn names_a_comptime_function(held: *const Held, function: Function, callee: []const u8) bool {
    assert(function.view.span().end() <= held.source.len);
    assert(callee.len > 0);

    if (std.mem.findScalar(u8, callee, '.') != null) return false;

    var current: ?View = function.view;

    for (0..scope_depth_max) |_| {
        const node = current orelse return false;

        if (node.as_function()) |enclosing| {
            if (parameter_is_comptime_function(held, enclosing, callee)) |matched| return matched;
        } else if (node.as_container()) |_| {
            if (declares(held, node, callee)) return false;
        } else {}

        current = node.parent();
    }

    return false;
}

fn parameter_is_comptime_function(held: *const Held, function: Function, callee: []const u8) ?bool {
    assert(function.view.span().end() <= held.source.len);
    assert(callee.len > 0);

    var parameters = function.parameters();

    for (0..parameter_count_max) |_| {
        const parameter = parameters.next() orelse return null;
        const name = parameter.name orelse continue;
        if (!std.mem.eql(u8, held.token_text(name), callee)) continue;

        const offset = held.front.tokens()[name].offset;
        if (!std.mem.eql(u8, token_before(held, offset), comptime_word)) return false;

        const span = parameter.type_span orelse return false;
        const typed = scan.trim_ascii(held.span_text(span));

        return std.mem.startsWith(u8, typed, "fn ") or std.mem.startsWith(u8, typed, "fn(");
    }

    return null;
}

pub fn parameter_discarded_only_local(context: *const Context, body: View, name: []const u8) bool {
    assert(body.span().end() <= context.source.len);
    assert(name.len > 0);

    const held = Held.local_of(context);

    return parameter_discarded_only(&held, body, name);
}

fn parameter_discarded_only(held: *const Held, body: View, name: []const u8) bool {
    assert(body.span().end() <= held.source.len);
    assert(name.len > 0);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, body.span().offset);
    var discarded: u32 = 0;

    for (tokens[first..], first..) |token, index| {
        if (token.offset >= body.span().end()) break;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, held.text_of(token), name)) continue;

        if (index > 0) {
            if (std.mem.eql(u8, held.text_of(tokens[index - 1]), ".")) continue;
        }

        if (!is_standalone_discard(held, tokens, @intCast(index))) return false;

        discarded += 1;
    }

    return discarded > 0;
}

fn is_standalone_discard(held: *const Held, tokens: []const Token, index: u32) bool {
    assert(index < tokens.len);

    if (index < 2) return false;
    if (index + 1 >= tokens.len) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[index - 1]), "=")) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[index - 2]), "_")) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[index + 1]), ";")) return false;
    if (index == 2) return true;
    return scan.word_in(&statement_openers, held.text_of(tokens[index - 3]));
}

fn alias_receiver(held: *const Held, body: View, names: *const Names, index: u32) ?Receiver {
    const tokens = held.code_tokens;

    assert(index < tokens.len);
    assert(body.span().end() <= held.source.len);

    const name = held.text_of(tokens[index]);
    if (std.mem.eql(u8, name, names.values[0])) return null;

    const method = receiver_method_at(held, index) orelse return null;
    if (assertion_at(held, body, tokens[index].offset) != null) return null;

    const typed = binding_type(held, body, name) orelse return null;

    return .{
        .forced = field_forced(held, index + 3) orelse "",
        .method = method,
        .typed = typed,
    };
}

pub fn returned_record_at_local(context: *const Context, body: View, offset: u32) bool {
    assert(offset < body.span().end());
    assert(body.span().end() <= context.source.len);

    const held = Held.local_of(context);

    return returned_record_at(&held, body, offset);
}

pub fn resolve_type_local(context: *const Context, scope: View, typed: []const u8) []const u8 {
    assert(scope.span().end() <= context.source.len);
    assert(typed.len <= std.math.maxInt(u32));

    const held = Held.local_of(context);

    return resolve_type(&held, scope, typed);
}

fn scalar_named(held: *const Held, function: View, typed: []const u8) bool {
    assert(typed.len > 0);
    assert(function.span().end() <= held.source.len);

    const resolved = resolve_type(held, function, typed);

    if (integer_type(resolved)) return true;
    if (std.mem.eql(u8, resolved, "bool")) return true;
    if (std.mem.startsWith(u8, resolved, "@Vector(")) return true;
    if (!is_name_path(resolved)) return false;
    if (std.mem.findScalar(u8, resolved, '.') != null) return false;

    const scope = declaring_scope(held, function, resolved) orelse return false;
    const value = member_value(held, scope, resolved) orelse return false;
    const spelled = scan.trim_ascii(value.text(held.source));
    const container = value.as_container() orelse return false;
    if (!std.mem.startsWith(u8, spelled, "enum")) return false;
    return enum_closed(held, container);
}

pub fn struct_scope_local(context: *const Context, function: View, typed: []const u8) ?View {
    assert(typed.len > 0);
    assert(function.span().end() <= context.source.len);

    const held = Held.local_of(context);

    return struct_scope(&held, function, typed);
}

fn field_store_total(held: *const Held, function: View, typed: []const u8) bool {
    assert(typed.len > 0);
    assert(function.span().end() <= held.source.len);

    const resolved = resolve_type(held, function, typed);

    if (resolved[0] == '*') return true;
    if (slice_element(resolved) != null) return true;
    if (std.mem.eql(u8, resolved, "bool")) return true;
    if (narrow_integer_type(resolved)) return true;
    if (scan.word_in(&float_types, resolved)) return true;
    if (!is_name_path(resolved)) return false;
    if (std.mem.findScalar(u8, resolved, '.') != null) return false;

    const scope = declaring_scope(held, function, resolved) orelse return false;
    const value = member_value(held, scope, resolved) orelse return false;
    const container = value.as_container() orelse return false;
    if (!std.mem.startsWith(u8, scan.trim_ascii(value.text(held.source)), "enum")) return false;
    return enum_closed(held, container);
}

fn record_field_refused(
    held: *const Held,
    body: View,
    offset: u32,
    typed: []const u8,
    whole: bool,
) bool {
    assert(offset < body.span().end());
    assert(body.span().end() <= held.source.len);
    assert(typed.len > 0);

    const resolved = resolve_type(held, body, typed);
    const wide = integer_type(resolved) and !narrow_integer_type(resolved);
    if (!wide) return false;

    const target = store_target(held, body, offset) orelse return false;

    return target.returned or whole;
}

fn returned_record_at(held: *const Held, body: View, offset: u32) bool {
    assert(offset < body.span().end());
    assert(body.span().end() <= held.source.len);

    return store_target(held, body, offset) != null;
}

fn bit_cast_partial(held: *const Held, body: View, call: View.Call) bool {
    assert(call.view.span().end() <= held.source.len);
    assert(body.span().end() <= held.source.len);

    const function = body.parent() orelse return false;
    const destination = cast_destination(held, body, call) orelse return false;
    if (destination.len == 0) return false;

    return bit_patterns_partial(held, function, destination);
}

fn bit_patterns_partial(held: *const Held, function: View, typed: []const u8) bool {
    assert(typed.len > 0);
    assert(function.span().end() <= held.source.len);

    var names: [partial_count_max][]const u8 = undefined;
    var scopes: [partial_count_max]View = undefined;
    var count: u32 = 1;

    names[0] = typed;
    scopes[0] = function;

    for (0..partial_visit_max) |_| {
        if (count == 0) return false;

        count -= 1;

        const found = bit_layout(held, scopes[count], names[count]) orelse continue;
        const layout = found.layout;
        const spelled = scan.trim_ascii(layout.text(held.source));

        const container = layout.as_container() orelse {
            if (!is_name_path(spelled)) continue;
            if (count == partial_count_max) return false;

            names[count] = spelled;
            scopes[count] = found.owner;
            count += 1;

            continue;
        };

        if (std.mem.startsWith(u8, spelled, "enum")) {
            if (enum_partial(held, spelled, container)) return true;
            continue;
        }

        if (!std.mem.startsWith(u8, spelled, "packed struct")) continue;

        var fields = container.fields();

        for (0..fields.remaining) |_| {
            const node = fields.next() orelse break;
            const field = node.as_field() orelse continue;
            const type_of = field.type_of() orelse continue;
            if (count == partial_count_max) return false;

            names[count] = scan.trim_ascii(type_of.text(held.source));
            scopes[count] = layout;
            count += 1;
        }
    }

    return false;
}

fn bit_layout(held: *const Held, scope: View, name: []const u8) ?BitLayout {
    assert(name.len > 0);
    assert(scope.span().end() <= held.source.len);

    if (std.mem.eql(u8, name, this_call)) {
        const owner = held.front.view(enclosing_scope(scope)) orelse return null;

        return .{ .layout = owner, .owner = owner };
    }

    if (!is_name_path(name)) return null;
    if (std.mem.findScalar(u8, name, '.') != null) return null;

    const owner = declaring_scope(held, scope, name) orelse return null;
    const value = member_value(held, owner, name) orelse return null;
    const named = scan.trim_ascii(value.text(held.source));
    const layout = if (std.mem.eql(u8, named, this_call)) owner else value;

    return .{ .layout = layout, .owner = owner };
}

fn enum_partial(held: *const Held, spelled: []const u8, container: View.Container) bool {
    assert(std.mem.startsWith(u8, spelled, "enum"));
    assert(container.view.span().end() <= held.source.len);

    var fields = container.fields();
    var named: u64 = 0;

    for (0..fields.remaining) |_| {
        const field = fields.next() orelse break;
        if (std.mem.eql(u8, scan.trim_ascii(field.text(held.source)), "_")) return false;

        named += 1;
    }

    const bits = enum_tag_bits(spelled, named) orelse return false;
    if (bits >= 64) return true;

    return named < @as(u64, 1) << @intCast(bits);
}

fn enum_tag_bits(spelled: []const u8, named: u64) ?u32 {
    assert(std.mem.startsWith(u8, spelled, "enum"));
    assert(named <= spelled.len);

    const opening = scan.trim_ascii(spelled["enum".len..]);

    if (std.mem.startsWith(u8, opening, "{")) {
        if (named <= 1) return 0;

        const inferred: u32 = 64 - @as(u32, @clz(named - 1));

        assert(inferred <= 64);

        return inferred;
    }

    if (!std.mem.startsWith(u8, opening, "(")) return null;

    const close = std.mem.findScalar(u8, opening, ')') orelse return null;
    const tag = scan.trim_ascii(opening[1..close]);
    if (scan.word_in(&.{ "isize", "usize" }, tag)) return 64;
    if (!integer_type(tag)) return null;

    const bits = parse_int_optional(u32, tag[1..], 10) orelse return null;
    if (bits > std.math.maxInt(u16)) return null;

    assert(bits <= std.math.maxInt(u16));

    return bits;
}

fn arithmetic_total_type(typed: []const u8) bool {
    if (scan.word_in(&float_types, typed)) return true;
    return std.mem.eql(u8, typed, "comptime_int");
}

fn store_total_for(held: *const Held, scope: View, typed: []const u8) bool {
    assert(scope.span().end() <= held.source.len);
    assert(typed.len <= std.math.maxInt(u32));

    if (typed.len == 0) return false;

    const resolved = resolve_type(held, scope, typed);
    if (resolved.len == 0) return false;
    if (resolved[0] == '?') return false;
    if (std.mem.findScalar(u8, resolved, '!') != null) return false;

    const wide = (integer_type(resolved) and !narrow_integer_type(resolved)) or
        std.mem.eql(u8, resolved, "anytype");

    return !wide;
}

fn accepted_unread(held: *const Held, at: *const Settled, forward: *const Forward) bool {
    assert(forward.callee.len > 0);
    assert(at.index < held.code_tokens.len);

    if (std.mem.endsWith(u8, held.path, fuzz_suffix)) {
        const typed = at.place.typed;
        if (integer_type(typed)) return true;
    }

    if (at.place.last == at.index) {
        const name = held.text_of(held.code_tokens[at.index]);
        if (parameter_domains.formats_arguments(held.context, at.function, forward, name)) {
            return true;
        }
    }

    if (!at.place.judging.store_total) return false;
    return stored_in_a_list(held, at, forward);
}

fn stored_in_a_list(held: *const Held, at: *const Settled, forward: *const Forward) bool {
    assert(forward.callee.len > 0);
    assert(forward.call.view.span().end() <= held.source.len);

    const dot = std.mem.findScalarLast(u8, forward.callee, '.') orelse return false;
    if (!scan.word_in(&list_store_methods, forward.callee[dot + 1 ..])) return false;

    const arguments = forward.call.arguments();
    if (forward.position + 1 != arguments.count()) return false;

    const typed = receiver_typed(held, at.function, &.{
        .offset = forward.call.view.span().offset,
        .path = forward.callee[0..dot],
    }) orelse return false;

    const resolved = type_stripped(resolve_type(held, at.function.view, typed));

    return list_element(held, at.function.view, resolved) != null;
}

fn receiver_typed(
    held: *const Held,
    function: Function,
    receiver: *const struct { offset: u32, path: []const u8 },
) ?[]const u8 {
    assert(receiver.path.len > 0);
    assert(receiver.offset < held.source.len);
    assert(function.view.span().end() <= held.source.len);

    const view = function.view;
    const body = function.body() orelse return null;
    var parts = std.mem.splitScalar(u8, receiver.path, '.');
    const head = parts.first();
    if (head.len == 0) return null;

    var typed = parameter_type_named(held, function, head) orelse annotated: {
        const declaration = binding_at(held, body, &.{
            .name = head,
            .offset = receiver.offset,
        }) orelse member_declaration(held, view, head) orelse return null;
        const annotation = declaration.type_of() orelse return null;

        break :annotated scan.trim_ascii(annotation.text(held.source));
    };

    for (0..field_depth_max) |_| {
        if (typed.len == 0) return null;

        const field = parts.next() orelse return typed;
        if (field.len == 0) return null;

        const stripped = type_stripped(typed);
        if (stripped.len == 0) return null;

        const scope = struct_scope(held, view, resolve_type(held, view, stripped)) orelse
            return null;

        typed = member_field_type(held, scope, field) orelse return null;
    }

    return null;
}

fn bound_translated(
    held: *const Held,
    function: Function,
    receiver: *const struct { callee: []const u8, offset: u32 },
    item: *Item,
) Translated {
    assert(receiver.callee.len > 0);
    assert(function.view.span().end() <= held.source.len);

    const body = function.body() orelse return .unbound;
    const dot = std.mem.findScalar(u8, receiver.callee, '.') orelse return .unbound;
    var path = NameText.from(receiver.callee[dot + 1 ..]) orelse return .refused;
    if (path.length == 0) return .refused;

    var head = receiver.callee[0..dot];
    var offset = receiver.offset;

    for (0..alias_depth_max) |step| {
        if (head.len == 0) return .refused;

        if (parameter_type_named(held, function, head)) |typed| {
            if (step == 0) return .unbound;
            return typed_translated(held, function, typed, &path, item);
        }

        const declaration = binding_at(held, body, &.{ .name = head, .offset = offset }) orelse {
            if (step == 0) return .unbound;
            return path_translated(item, head, &path);
        };

        if (declaration.type_of()) |annotation| {
            const typed = scan.trim_ascii(annotation.text(held.source));

            return typed_translated(held, function, typed, &path, item);
        }

        const value = declaration.value() orelse return .refused;

        if (names_a_type(held, value)) {
            item.scope = value.index();

            return path_translated(item, head, &path);
        }

        if (value.as_call()) |call| {
            if (!held.local) return .refused;

            const typed = returned_type_local(held.context, function, call) orelse
                return .refused;

            return typed_translated(held, function, typed, &path, item);
        }

        const spelled = scan.trim_ascii(value.text(held.source));
        if (!is_name_path(spelled)) return .refused;

        const cut = std.mem.findScalar(u8, spelled, '.') orelse spelled.len;

        if (cut < spelled.len) {
            path = NameText.joined(&.{ .head = spelled[cut + 1 ..], .tail = path.slice() }) orelse
                return .refused;
        }

        head = spelled[0..cut];
        offset = value.span().offset;
    }

    return .refused;
}

fn method_tabled(
    held: *const Held,
    function: Function,
    forward: *const Forward,
    item: *Item,
) bool {
    assert(forward.callee.len > 0);
    assert(function.view.span().end() <= held.source.len);

    if (!held.local) return false;

    const receiver = forward.call.receiver() orelse return false;
    const dot = std.mem.findScalarLast(u8, forward.callee, '.') orelse return false;
    const method = NameText.from(forward.callee[dot + 1 ..]) orelse return false;
    if (method.length == 0) return false;

    if (names_a_type(held, receiver)) return false;

    const written = scan.trim_ascii(receiver.text(held.source));
    if (std.mem.startsWith(u8, written, this_call)) return false;
    if (std.mem.startsWith(u8, written, import_word ++ "(")) return false;

    if (is_name_path(written)) {
        if (!headed_by_a_value(held, function, forward)) return false;
    }

    const typed = held.context.tables.receiver_type_of(&.{
        .node = forward.call.view,
        .receiver = receiver,
    }) orelse return false;

    return typed_translated(held, function, scan.trim_ascii(typed), &method, item) == .translated;
}

fn path_translated(item: *Item, head: []const u8, path: *const NameText) Translated {
    assert(head.len > 0);
    assert(path.length > 0);

    item.path = NameText.joined(&.{ .head = head, .tail = path.slice() }) orelse return .refused;

    return .translated;
}

fn capture_translated(
    held: *const Held,
    function: Function,
    forward: *const Forward,
    item: *Item,
) bool {
    assert(forward.callee.len > 0);
    assert(function.view.span().end() <= held.source.len);

    const body = function.body() orelse return false;
    const offset = forward.call.view.span().offset;
    const dot = std.mem.findScalar(u8, forward.callee, '.') orelse return false;
    const head = forward.callee[0..dot];
    if (!std.mem.startsWith(u8, held.source[offset..], head)) return false;

    var typed = captured_type(held, function, body, offset) orelse return false;
    var rest = forward.callee[dot + 1 ..];

    for (0..field_depth_max) |_| {
        const next = std.mem.findScalar(u8, rest, '.') orelse break;
        if (next == 0) return false;
        if (typed.len == 0) return false;

        typed = field_type_named(held, function.view, &.{
            .member = rest[0..next],
            .typed = typed,
        }) orelse return false;
        rest = rest[next + 1 ..];
    }

    if (rest.len == 0) return false;
    if (std.mem.findScalar(u8, rest, '.') != null) return false;

    const method = NameText.from(rest) orelse return false;

    return typed_translated(held, function, typed, &method, item) == .translated;
}

fn captured_type(held: *const Held, function: Function, body: View, offset: u32) ?[]const u8 {
    const tokens = held.code_tokens;
    const first = token_index_at(tokens, offset);

    assert(first <= tokens.len);
    assert(body.span().end() <= held.source.len);
    assert(function.view.span().end() <= held.source.len);

    if (first == tokens.len) return null;

    const captured = captures.captured_by(held.context, tokens[first]) orelse return null;
    if (captured.subject.len == 0) return null;

    const place = captured_place(held, captured.subject) orelse return null;
    const typed = path_type_at(held, body, .{ .end = place.last, .head = place.first }) orelse
        return null;
    if (typed.len == 0) return null;

    switch (captured.step) {
        .element => {
            const stripped = strip_pointer_type(typed) orelse typed;
            if (!std.mem.startsWith(u8, stripped, "[")) return null;

            const close = std.mem.findScalar(u8, stripped, ']') orelse return null;

            return scan.trim_ascii(stripped[close + 1 ..]);
        },
        .member => |member| {
            const stripped = strip_pointer_type(typed) orelse typed;
            const container = union_scope_of(held, function.view, stripped) orelse return null;

            return member_field_type(held, container, member);
        },
        .unwrap => return std.mem.cutPrefix(u8, typed, "?"),
        .whole => return typed,
    }
}

fn captured_place(held: *const Held, subject: []const Token) ?Subject {
    const tokens = held.code_tokens;

    assert(subject.len > 0);
    assert(subject.len <= tokens.len);

    var first = token_index_at(tokens, subject[0].offset);
    var last = token_index_at(tokens, subject[subject.len - 1].offset);

    if (std.mem.eql(u8, held.text_of(tokens[first]), "&")) first += 1;

    if (std.mem.eql(u8, held.text_of(tokens[last]), "]")) {
        const open = group_open(held, last) orelse return null;
        if (open <= first) return null;
        if (!spans_a_range(held, tokens[open..last])) return null;

        last = open - 1;
    }

    if (first > last) return null;
    if (!is_name_path(held.source[tokens[first].offset..tokens[last].end()])) return null;
    return .{ .first = first, .last = last };
}

fn spans_a_range(held: *const Held, tokens: []const Token) bool {
    assert(tokens.len > 0);
    assert(tokens.len <= held.code_tokens.len);

    for (tokens) |token| {
        if (std.mem.eql(u8, held.text_of(token), "..")) return true;
    }

    return false;
}

fn headed_by_a_value(held: *const Held, function: Function, forward: *const Forward) bool {
    assert(held.local);
    assert(forward.callee.len > 0);
    assert(function.view.span().end() <= held.source.len);

    const body = function.body() orelse return false;
    const head = std.mem.sliceTo(forward.callee, '.');
    const offset = forward.call.view.span().offset;
    if (binding_at(held, body, &.{ .name = head, .offset = offset }) != null) return true;

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, offset);
    if (first >= tokens.len) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[first]), head)) return false;

    return captures.captured_by(held.context, tokens[first]) != null;
}

fn typed_translated(
    held: *const Held,
    function: Function,
    typed: []const u8,
    path: *const NameText,
    item: *Item,
) Translated {
    assert(path.length > 0);
    assert(item.depth <= depth_max);
    assert(function.view.span().end() <= held.source.len);
    assert(typed.len <= std.math.maxInt(u32));

    if (typed.len == 0) return .refused;

    const stripped = type_stripped(typed);

    item.method = true;

    if (std.mem.eql(u8, stripped, this_call)) {
        item.path = path.*;
        item.scope = enclosing_scope(function.view);

        return .translated;
    }

    if (!is_name_path(stripped)) return .refused;

    item.path = NameText.joined(&.{ .head = stripped, .tail = path.slice() }) orelse
        return .refused;
    item.scope = naming_scope(held, function.view, stripped);

    return .translated;
}

fn naming_scope(held: *const Held, function: View, path: []const u8) u32 {
    assert(path.len > 0);
    assert(function.span().end() <= held.source.len);

    const head = std.mem.sliceTo(path, '.');
    if (head.len == 0) return function.index();
    if (declaring_scope(held, function, head) != null) return function.index();

    const scope = writing_scope(held, head) orelse return function.index();

    return scope.index();
}

fn destructured_added(
    held: *const Held,
    at: *const Settled,
    names: *Names,
    destructured: *const Destructured,
) bool {
    assert(destructured.count >= 2);
    assert(destructured.count <= destructure_count_max);
    assert(at.body.span().end() <= held.source.len);

    for (destructured.names[0..destructured.count], 0..) |name, position| {
        if (std.mem.eql(u8, name, "_")) continue;

        const element = element_bound(
            held,
            at.function.view,
            at.place.typed,
            @intCast(position),
        );

        if (!names.add(name, &element)) return false;
    }

    return true;
}

fn placed_at(held: *const Held, at: *const Settled, bound: *const Bound, rooted: bool) Placed {
    assert(at.index < held.code_tokens.len);
    assert(at.body.span().end() <= held.source.len);
    assert(bound.typed.len <= held.source.len);

    var place: Place = .{
        .deferred = "",
        .judging = bound.judging,
        .last = at.index,
        .readable = true,
        .stepped = false,
        .typed = bound.typed,
    };

    if (bound.pointer) {
        const tokens = held.code_tokens;
        const after = index_from(tokens, at.index + 1) orelse return .handled;
        if (!std.mem.eql(u8, held.text_of(tokens[after]), ".*")) return .handled;

        place.last = after;
    }

    for (0..field_depth_max) |_| {
        if (place.typed.len > 0) {
            if (rooted) {
                switch (proven_step(held, at, &place)) {
                    .handled => return .handled,
                    .refused => return .refused,
                    .stepped => continue,
                    .unknown => {},
                }
            }

            if (field_follows(held, place.last)) {
                const container = union_container_of(held, at.function.view, place.typed, false);
                if (container != null) return .refused;
            }
        }

        if (!field_follows(held, place.last)) break;

        field_step(held, at.function.view, &place);
    }

    return .{ .place = place };
}

fn proven_step(held: *const Held, at: *const Settled, place: *Place) ProvenStep {
    assert(place.typed.len > 0);
    assert(place.last >= at.index);

    const context = held.context;
    const path: FieldPath = .{ .first = at.index, .last = place.last };
    const element = if (place.typed[0] == '?') unwrapped: {
        const end = unwrap_end(held, place.last) orelse return .unknown;
        const offset = held.code_tokens[at.index].offset;
        const name = held.source[offset..held.code_tokens[place.last].end()];

        if (!parameter_domains.optional_unwrap_proven(context, at.body, name, offset)) {
            return .refused;
        }

        break :unwrapped end;
    } else indexed: {
        if (slice_element(place.typed) == null) return .unknown;

        if (parameter_domains.slice_index_proven(context, at.body, path)) |proven| {
            switch (proven) {
                .element => |end| break :indexed end,
                .handled => return .handled,
            }
        }

        break :indexed parameter_domains.counter_subscript_end(context, at.body, path) orelse
            return .unknown;
    };
    const payload = stripped_payload(place.typed);
    if (payload.len == 0) return .refused;
    if (payload[0] == '*') return .handled;

    place.* = .{
        .deferred = place.deferred,
        .judging = element_judging(held, at.function.view, payload),
        .last = element,
        .readable = place.readable,
        .stepped = false,
        .typed = payload,
    };

    return .stepped;
}

fn field_step(held: *const Held, function: View, place: *Place) void {
    assert(function.span().end() <= held.source.len);
    assert(place.typed.len <= held.source.len);

    const field = field_after_path(held, place.last) orelse return;

    if (!place.judging.fields_readable) {
        if (place.readable) {
            if (declared_elsewhere(held, function, place.typed)) {
                place.deferred = place.typed;
                place.judging.fields_readable = true;
            }
        }
    }

    const readable = place.readable and place.judging.fields_readable;
    var typed: []const u8 = "";

    if (readable) {
        if (place.typed.len > 0) {
            typed = field_type_named(held, function, &.{
                .member = held.code_text(field),
                .typed = place.typed,
            }) orelse "";
        }

        if (arithmetic_total_type(typed)) place.judging.arithmetic_total = true;

        place.judging.fields_readable = true;
        place.judging.store_total = store_total_for(held, function, typed);
    }

    place.last = field;
    place.readable = readable;
    place.stepped = true;
    place.typed = typed;
}

fn declared_elsewhere(held: *const Held, function: View, typed: []const u8) bool {
    assert(function.span().end() <= held.source.len);
    assert(typed.len <= held.source.len);

    if (typed.len == 0) return false;
    if (!is_name_path(typed)) return false;
    if (scalar_named(held, function, typed)) return false;

    var path = typed;

    for (0..alias_depth_max) |_| {
        const head = path[0 .. std.mem.findScalar(u8, path, '.') orelse path.len];
        const scope = declaring_scope(held, function, head) orelse return false;
        const value = member_value(held, scope, head) orelse return false;
        const spelled = scan.trim_ascii(value.text(held.source));
        if (import_specifier(spelled) != null) return true;
        if (!is_name_path(spelled)) return false;

        path = spelled;
    }

    return false;
}

fn field_follows(held: *const Held, last: u32) bool {
    assert(last < held.code_tokens.len);

    return field_after_path(held, last) != null;
}

fn unwrap_end(held: *const Held, last: u32) ?u32 {
    const tokens = held.code_tokens;

    assert(last < tokens.len);

    if (last + 1 >= tokens.len) return null;
    if (std.mem.eql(u8, held.text_of(tokens[last + 1]), ".?")) return last + 1;
    if (last + 2 >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[last + 1]), ".")) return null;
    if (std.mem.eql(u8, held.text_of(tokens[last + 2]), "?")) return last + 2;
    return null;
}

fn occurrence_of(
    held: *const Held,
    at: *const Settled,
    options: struct { carried: ?Bounds, released: bool, rooted: bool },
) Occurrence {
    assert(at.index < held.code_tokens.len);
    assert(at.place.last >= at.index);
    if (options.carried != null) assert(at.place.last == at.index);

    const place = &at.place;
    const resolved = !place.stepped or place.typed.len > 0;

    return .{
        .arithmetic_total = place.judging.arithmetic_total,
        .body = at.body,
        .carried = options.carried,
        .fields_readable = place.readable,
        .index = at.index,
        .last = place.last,
        .records_released = options.released and resolved,
        .scalar = place.judging.scalar,
        .stepped = place.stepped,
        .store_total = place.judging.store_total and resolved,
        .typed = place.typed,
        .whole = options.rooted and place.last == at.index,
    };
}

fn use_of(held: *const Held, occurrence: *const Occurrence) Use {
    const tokens = held.code_tokens;
    const token = tokens[occurrence.index];

    assert(occurrence.index < tokens.len);
    assert(token.kind == .identifier);

    if (assertion_at(held, occurrence.body, token.offset)) |assertion| {
        if (postcondition_at(held, &.{ .assertion = assertion, .body = occurrence.body })) {
            return .total;
        }

        return .refused;
    }

    const end = tokens[occurrence.last].end();
    var field: FieldKind = if (occurrence.stepped) .known else .none;
    var value: Span = .{ .offset = token.offset, .length = end - token.offset };

    if (assigned_to(held, value)) return .total;

    if (field != .none) {
        if (!occurrence.fields_readable) return .refused;
    }

    var adjusted = occurrence.*;
    if (adjust_indexed_or_deref(held, &adjusted, &value, &field)) return .total;

    if (scan.word_in(&inspection_words, token_after(held, value.end()))) return .refused;
    if (unreachable_after(held, value.end())) return .refused;
    if (loop_header_refused(held, &adjusted)) return .refused;
    if (computed_asserted(held, &adjusted, value)) return .total;

    const resolved_typed = resolve_type(held, occurrence.body, adjusted.typed);

    adjusted.typed = resolved_typed;
    if (float_use(held, &adjusted, value)) |use| return use;

    const typed_range = integer_range(resolved_typed);

    const start: Passed = .{
        .bounds = occurrence.carried orelse .{
            .limit = typed_range,
            .range = typed_range,
            .sized = scan.word_in(&pointer_sized_types, resolved_typed),
        },
        .value = value,
    };

    return passed_use(held, &adjusted, &start, field);
}

fn float_use(held: *const Held, occurrence: *const Occurrence, value: Span) ?Use {
    assert(value.end() <= held.source.len);

    if (!scan.word_in(&float_types, occurrence.typed)) return null;

    return switch (float_operands.reached(held, occurrence.body, &.{
        .capped = occurrence.capped,
        .value = value,
    })) {
        .bound => |capped| {
            const name = declared_name(held, value.offset) orelse return null;
            if (!declares_a_constant(held, name)) return null;
            return .{ .aliased = .{ .capped = capped, .derived = true, .name = name } };
        },
        .cast => if (asserted_before(held, occurrence, value)) .total else .refused,
        .elsewhere => if (occurrence.capped == null) null else .total,
    };
}

fn adjust_indexed_or_deref(
    held: *const Held,
    adjusted: *Occurrence,
    value: *Span,
    field: *FieldKind,
) bool {
    assert(value.end() <= held.source.len);
    assert(adjusted.body.span().end() <= held.source.len);

    if (array_indexed(held, adjusted.body, value.*, adjusted.typed)) |indexed| {
        value.* = indexed.span;
        field.* = .known;
        adjusted.arithmetic_total = arithmetic_total_type(indexed.element);
        adjusted.store_total = store_total_for(held, adjusted.body, indexed.element);
        adjusted.typed = indexed.element;

        if (assigned_to(held, value.*)) return true;
    }

    if (dereferenced_pointer(held, value.*, adjusted.typed)) |deref| {
        value.* = deref.span;
        field.* = .known;
        adjusted.arithmetic_total = arithmetic_total_type(deref.element);
        adjusted.store_total = store_total_for(held, adjusted.body, deref.element);
        adjusted.typed = deref.element;

        if (assigned_to(held, value.*)) return true;
    }

    return false;
}

fn unreachable_after(held: *const Held, offset: u32) bool {
    assert(offset <= held.source.len);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);

    assert(index <= tokens.len);

    if (index + 1 >= tokens.len) return false;
    if (!scan.word_in(&.{ "catch", orelse_word }, held.text_of(tokens[index]))) return false;
    return std.mem.eql(u8, held.text_of(tokens[index + 1]), "unreachable");
}

fn array_indexed(held: *const Held, body: View, value: Span, typed: []const u8) ?Indexed {
    assert(body.span().end() <= held.source.len);
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    if (typed.len == 0) return null;

    const array = array_type(held, body, resolve_type(held, body, typed)) orelse return null;
    const tokens = held.code_tokens;
    const open = token_index_at(tokens, value.end());
    if (open + 2 >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[open]), "[")) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[open + 2]), "]")) return null;

    const index = constant_token(held, open + 1) orelse return null;
    if (index >= array.length) return null;

    return .{
        .element = array.element,
        .span = .{ .offset = value.offset, .length = tokens[open + 2].end() - value.offset },
    };
}

fn dereferenced_pointer(held: *const Held, value: Span, typed: []const u8) ?Indexed {
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    if (typed.len < 2) return null;
    if (typed[0] != '*') return null;

    const tokens = held.code_tokens;
    const operator = token_index_at(tokens, value.end());
    if (operator >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[operator]), ".*")) return null;

    const inner = scan.trim_ascii(typed[1..]);
    const element = scan.trim_ascii(std.mem.cutPrefix(u8, inner, "const ") orelse inner);
    if (element.len == 0) return null;

    return .{
        .element = element,
        .span = .{ .offset = value.offset, .length = tokens[operator].end() - value.offset },
    };
}

fn passed_use(
    held: *const Held,
    occurrence: *Occurrence,
    start: *const Passed,
    field_initial: FieldKind,
) Use {
    assert(start.value.end() <= held.source.len);
    assert(bounds_valid(&start.bounds));

    var field = field_initial;
    var passed = start.*;

    for (0..wrapper_depth_max) |_| {
        if (operation_step(held, occurrence, &passed)) |step| {
            switch (step) {
                .passed => |next| passed = next,
                .use => |use| return use,
            }

            continue;
        }

        const value = passed.value;
        const before = token_before(held, value.offset);
        const after = token_after(held, value.end());

        if (operated_use(held, occurrence, value)) |use| return use;

        if (std.mem.eql(u8, after, orelse_word)) {
            if (orelse_step(held, occurrence, &passed, &field)) |use| return use;

            continue;
        }

        if (settled_whole(held, value)) return .total;

        if (chosen_by_a_branch(&.{ .after = after, .before = before })) {
            const chosen = if_value_use(held, occurrence, value.offset);
            if (chosen != .refused) return chosen;

            passed = .{
                .bounds = .{ .limit = null, .range = null, .sized = false },
                .value = branch_whole(held, occurrence.body, value) orelse return .refused,
            };

            continue;
        }

        if (std.mem.eql(u8, before, "=")) return stored_use(held, occurrence, &passed, field);

        if (prefix_step(held, value, before, &passed, &field)) continue;
        if (format_passed_total(held, occurrence.body, value)) return .total;
        if (element_use(held, occurrence, value)) |use| return use;
        if (range_bound_total(held, occurrence, value)) return .total;

        if (grouped(held, value)) |group| {
            passed.value = group;

            continue;
        }

        if (block_widened(held, occurrence, &passed)) continue;

        const holding = argument_holding(held, occurrence.body, value) orelse return .refused;
        if (holding_step(held, occurrence, holding, &passed, &field)) |use| return use;
    }

    return .refused;
}

fn operated_use(held: *const Held, occurrence: *const Occurrence, value: Span) ?Use {
    assert(value.length > 0);
    assert(value.end() <= held.source.len);

    const after = token_after(held, value.end());

    if (operator_use(held, occurrence, value)) |use| {
        if (use != .total) return use;
        if (occurrence.arithmetic_total) return use;
        if (!derives(&.{ .after = after, .before = token_before(held, value.offset) })) return use;
        return derived_use(held, occurrence, &.{ .callee = "", .value = value });
    }

    if (scan.word_in(&inspection_words, after)) return .refused;
    return if (unreachable_after(held, value.end())) .refused else null;
}

fn settled_whole(held: *const Held, value: Span) bool {
    assert(value.length > 0);
    assert(value.end() <= held.source.len);

    const before = token_before(held, value.offset);
    if (std.mem.eql(u8, before, "return")) return true;

    if (std.mem.eql(u8, token_after(held, value.end()), ";")) {
        if (scan.word_in(&.{ ";", "{", "}" }, before)) return true;
    }

    if (subject_of_switch(held, value.offset)) return true;
    return assembly_operand(held, value);
}

fn stored_use(
    held: *const Held,
    occurrence: *const Occurrence,
    passed: *const Passed,
    field: FieldKind,
) Use {
    assert(bounds_valid(&passed.bounds));
    assert(passed.value.end() <= held.source.len);

    const value = passed.value;
    if (format_tuple_member(held, occurrence.body, value)) return .total;

    const after = token_after(held, value.end());

    return assigned_use(held, occurrence, &.{
        .after = if (std.mem.eql(u8, after, "else")) ";" else after,
        .bounds = &passed.bounds,
        .field = field,
        .value = value,
    });
}

fn chosen_by_a_branch(pair: *const struct { after: []const u8, before: []const u8 }) bool {
    assert(pair.before.len <= std.math.maxInt(u32));
    assert(pair.after.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, pair.before, "else")) return true;
    if (std.mem.eql(u8, pair.before, "=")) return false;
    return std.mem.eql(u8, pair.after, "else");
}

fn branch_whole(held: *const Held, body: View, value: Span) ?Span {
    assert(value.end() <= held.source.len);
    assert(body.span().end() <= held.source.len);

    var holders = holders_of(held, .branch, body, value.offset);

    for (0..holders.remaining) |_| {
        const node = holders.next() orelse return null;
        const span = node.span();
        if (span.offset == value.offset) continue;
        if (span.end() < value.end()) continue;

        return if (std.mem.eql(u8, token_before(held, span.offset), "=")) null else span;
    }

    return null;
}

fn assembly_operand(held: *const Held, value: Span) bool {
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, value.offset);
    if (index < 2) return false;
    if (tokens[index - 2].kind != .string) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[index - 1]), "(")) return false;
    return std.mem.eql(u8, token_after(held, value.end()), ")");
}

fn element_use(held: *const Held, occurrence: *const Occurrence, value: Span) ?Use {
    assert(value.end() <= held.source.len);
    assert(occurrence.body.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const start = token_index_at(tokens, occurrence.body.span().offset);
    var element = value;

    for (0..field_depth_max) |_| {
        const target = token_index_at(tokens, element.offset);
        if (target <= start) return null;
        if (!scan.word_in(&.{ "{", "," }, token_before(held, element.offset))) return null;
        if (!scan.word_in(&.{ "}", "," }, token_after(held, element.end()))) return null;

        const open = enclosing_brace(held, tokens, .{ .start = start, .target = target }) orelse
            return null;
        if (group_left_open(held, tokens[open + 1 .. target])) return null;

        const first = literal_start(held, .{ .open = open, .start = start }) orelse return null;
        const before = token_before(held, tokens[first].offset);

        if (scan.word_in(&.{ "return", "=" }, before)) return .total;
        if (scan.word_in(&.{ "(", ":" }, before)) return element_passed(occurrence);

        const close = group_close(held, tokens, open) orelse return null;

        element = .{
            .length = tokens[close].end() - tokens[first].offset,
            .offset = tokens[first].offset,
        };
    }

    return null;
}

fn group_left_open(held: *const Held, tokens: []const Token) bool {
    assert(tokens.len <= group_scan_max);
    assert(tokens.len < held.code_tokens.len);

    var depth: u32 = 0;

    for (tokens) |token| {
        const text = held.text_of(token);
        if (scan.word_in(&.{ "(", "[" }, text)) depth += 1;
        if (scan.word_in(&call_closers, text)) depth -|= 1;
    }

    return depth > 0;
}

fn element_passed(occurrence: *const Occurrence) ?Use {
    assert(occurrence.last >= occurrence.index);
    assert(occurrence.typed.len <= std.math.maxInt(u32));

    return if (occurrence.store_total) .total else null;
}

fn literal_start(held: *const Held, options: struct { open: u32, start: u32 }) ?u32 {
    const tokens = held.code_tokens;

    assert(options.start <= options.open);
    assert(options.open < tokens.len);

    var cursor = options.open;
    var depth: u32 = 0;

    for (0..group_scan_max) |_| {
        if (cursor <= options.start) return null;

        cursor -= 1;

        const text = held.text_of(tokens[cursor]);

        if (scan.word_in(&call_closers, text)) {
            depth += 1;

            continue;
        }

        if (scan.word_in(&.{ "(", "[" }, text)) {
            if (depth > 0) {
                depth -= 1;

                continue;
            }
        }

        if (depth > 0) continue;
        if (scan.word_in(&.{ ";", "}", "switch", "|" }, text)) return null;
        if (!scan.word_in(&literal_openers, text)) continue;

        var first = cursor + 1;
        if (std.mem.eql(u8, text, "&")) {
            const outer = token_before(held, tokens[cursor].offset);
            if (!scan.word_in(&literal_openers, outer)) return null;

            first = cursor;
        }

        return if (first < options.open) first else null;
    }

    return null;
}

fn prefix_step(
    held: *const Held,
    value: Span,
    before: []const u8,
    passed: *Passed,
    field: *FieldKind,
) bool {
    assert(value.end() <= held.source.len);
    assert(before.len <= value.offset);
    assert(bounds_valid(&passed.bounds));

    if (std.mem.eql(u8, before, comptime_word)) {
        passed.value = prefixed(held, value);

        return true;
    }

    if (std.mem.eql(u8, before, "&")) {
        passed.value = prefixed(held, value);
        passed.bounds = .{ .limit = null, .range = null, .sized = false };
        field.* = .none;

        return true;
    }

    if (!scan.word_in(&widening_words, before)) return false;

    const next = widened(held, value, before) orelse return false;

    passed.value = next;
    passed.bounds = .{ .limit = null, .range = null, .sized = false };

    return true;
}

fn orelse_step(
    held: *const Held,
    occurrence: *Occurrence,
    passed: *Passed,
    field: *FieldKind,
) ?Use {
    assert(passed.value.end() <= held.source.len);
    assert(bounds_valid(&passed.bounds));

    const end = orelse_right_end(held, passed.value.end()) orelse return .refused;
    const owner = occurrence.body.parent() orelse occurrence.body;

    passed.value = .{
        .length = end - passed.value.offset,
        .offset = passed.value.offset,
    };
    field.* = .none;

    if (!std.mem.startsWith(u8, occurrence.typed, "?")) {
        passed.bounds = .{ .limit = null, .range = null, .sized = false };

        return null;
    }

    const raw_payload = stripped_payload(occurrence.typed);
    if (raw_payload.len == 0) return .refused;

    const payload = resolve_type(held, owner, raw_payload);
    if (payload_exempt(held, owner, payload)) return .total;

    occurrence.arithmetic_total = arithmetic_total_type(payload);
    occurrence.fields_readable = slice_element(payload) != null or
        struct_named(held, owner, payload);
    occurrence.scalar = scalar_named(held, owner, payload);
    occurrence.store_total = store_total_for(held, owner, payload);
    occurrence.typed = payload;

    const range = integer_range(payload);

    passed.bounds = .{
        .limit = range,
        .range = range,
        .sized = scan.word_in(&pointer_sized_types, payload),
    };

    return null;
}

fn orelse_after(held: *const Held, last: u32) bool {
    const tokens = held.code_tokens;

    assert(last < tokens.len);

    if (last + 2 >= tokens.len) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[last + 1]), orelse_word)) return false;
    return !std.mem.eql(u8, held.text_of(tokens[last + 2]), "unreachable");
}

fn orelse_right_end(held: *const Held, offset: u32) ?u32 {
    assert(offset <= held.source.len);

    const tokens = held.code_tokens;
    const orelse_index = token_index_at(tokens, offset);
    if (orelse_index + 1 >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[orelse_index]), orelse_word)) return null;

    const first = orelse_index + 1;
    var depth: u32 = 0;
    var last: ?u32 = null;

    for (tokens[first..], first..) |token, index| {
        const text = held.text_of(token);
        if (std.mem.eql(u8, text, "unreachable")) return null;

        if (depth == 0) {
            if (scan.word_in(&.{ ")", ",", ";", "]", "}" }, text)) break;
            if (scan.word_in(&comparison_words, text)) break;
            if (scan.word_in(&.{ "and", "or" }, text)) break;
        }

        if (scan.word_in(&.{ "(", "[", "{" }, text)) {
            depth += 1;
        } else if (scan.word_in(&.{ ")", "]", "}" }, text)) {
            if (depth == 0) break;

            depth -= 1;
        } else {}

        last = @intCast(index);
    }

    if (depth != 0) return null;

    const end = last orelse return null;

    return tokens[end].end();
}

fn block_widened(held: *const Held, occurrence: *const Occurrence, passed: *Passed) bool {
    assert(occurrence.body.span().end() <= held.source.len);
    assert(bounds_valid(&passed.bounds));

    const widened_span = break_block(held, occurrence.body, passed.value) orelse
        arm_switch_block(held, occurrence, passed.value) orelse return false;

    passed.* = .{
        .bounds = .{ .limit = null, .range = null, .sized = false },
        .value = widened_span,
    };

    return true;
}

fn holding_step(
    held: *const Held,
    occurrence: *const Occurrence,
    holding: Holding,
    passed: *Passed,
    field: *FieldKind,
) ?Use {
    assert(holding.call.view.span().end() <= held.source.len);
    assert(bounds_valid(&passed.bounds));

    if (reads_a_field(held, holding)) {
        if (!occurrence.fields_readable) return .refused;

        if (field.* != .none) {
            if (occurrence.typed.len == 0) return .refused;

            const owner = occurrence.body.parent() orelse occurrence.body;
            if (!struct_named(held, owner, occurrence.typed)) return .refused;
        }

        field.* = .unknown;
        passed.* = .{
            .bounds = .{ .limit = null, .range = null, .sized = false },
            .value = holding.call.view.span(),
        };

        return null;
    }

    if (argument_use(held, occurrence, holding, &passed.bounds)) |use| {
        if (use != .total) return use;

        const callee = callee_text(held, holding.call) orelse return use;
        if (occurrence.arithmetic_total) return use;
        if (!scan.word_in(&results_derived, callee)) return use;

        return derived_use(held, occurrence, &.{
            .callee = callee,
            .value = holding.call.view.span(),
        });
    }

    passed.* = .{
        .bounds = call_bounds(held, occurrence.body, holding, &passed.bounds),
        .value = holding.call.view.span(),
    };

    return null;
}

fn derives(pair: *const struct { after: []const u8, before: []const u8 }) bool {
    assert(pair.before.len <= std.math.maxInt(u32));
    assert(pair.after.len <= std.math.maxInt(u32));

    if (scan.word_in(&derived_words, pair.after)) return true;
    if (scan.word_in(&.{ "<<", "<<|", ">>" }, pair.after)) return true;
    if (scan.word_in(&comparison_words, pair.after)) return false;
    return scan.word_in(&derived_words, pair.before);
}

fn derived_use(
    held: *const Held,
    occurrence: *const Occurrence,
    start: *const struct { callee: []const u8, value: Span },
) Use {
    assert(start.value.end() <= held.source.len);
    assert(occurrence.body.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const text: operand_regions.Text = .{ .source = held.source, .tokens = tokens };
    var masked = std.mem.eql(u8, start.callee, "@min");
    var bounds = derived_bounds(held, occurrence, start.callee);
    var reduced = false;
    var shifted = false;
    var value = start.value;

    for (0..wrapper_depth_max) |_| {
        const region = operand_regions.around(&text, .{
            .first = token_index_at(tokens, value.offset),
            .last = token_index_at(tokens, value.end()) - 1,
        }) orelse return .total;

        masked = masked or region.masked;
        reduced = reduced or region.reduced;

        if (region.shift) |amount| {
            shifted = true;

            if (bounds.range) |range| {
                const bits = if (amount.first == amount.last)
                    constant_token(held, amount.first)
                else
                    null;

                bounds.range = shifted_down(&range, bits orelse 0);
            }
        }

        value = region.span;

        if (grouped(held, value)) |whole| {
            value = whole;

            continue;
        }

        const step = derived_step(held, occurrence, &.{
            .bounds = &bounds,
            .callee = start.callee,
            .limited = masked or shifted,
            .masked = masked or reduced,
            .value = value,
        });

        switch (step) {
            .passed => |next| {
                bounds = next.bounds;
                value = next.value;
            },
            .use => |use| return use,
        }
    }

    return .total;
}

fn derived_step(
    held: *const Held,
    occurrence: *const Occurrence,
    derived: *const Derived,
) Operated {
    assert(derived.value.end() <= held.source.len);
    assert(bounds_valid(derived.bounds));

    const value = derived.value;
    const before = token_before(held, value.offset);
    const unlimited = derived.bounds.range != null and !derived.limited;

    if (std.mem.eql(u8, before, "=")) {
        if (!unlimited) return .{ .use = .total };

        if (derived.callee.len > 0) {
            if (!std.mem.eql(u8, derived.callee, "@intCast")) return .{ .use = .total };
        }

        return .{ .use = derived_alias(held, value.offset, derived.bounds) };
    }

    const indexed = std.mem.eql(u8, before, "[") or
        std.mem.eql(u8, token_after(held, value.end()), "]");

    if (indexed) return .{ .use = if (unlimited) .refused else .total };

    const holding = argument_holding(held, occurrence.body, value) orelse
        return .{ .use = .total };
    const callee = callee_text(held, holding.call) orelse return .{ .use = .total };

    const next: Passed = .{
        .bounds = call_bounds(held, occurrence.body, holding, derived.bounds),
        .value = holding.call.view.span(),
    };

    if (std.mem.eql(u8, callee, "@intCast")) {
        if (derived.masked) return .{ .passed = next };
        if (derived_cast_fits(held, occurrence, holding, derived)) return .{ .passed = next };
        return .{ .use = .refused };
    }

    if (scan.word_in(&results_derived, callee)) return .{ .passed = next };

    const use = argument_use(held, occurrence, holding, derived.bounds) orelse
        return .{ .passed = next };

    return .{ .use = if (unlimited) use else .total };
}

fn derived_cast_fits(
    held: *const Held,
    occurrence: *const Occurrence,
    holding: Holding,
    derived: *const Derived,
) bool {
    assert(holding.call.view.span().end() <= held.source.len);
    assert(derived.value.end() <= held.source.len);

    if (guarded_before(held, occurrence.body, occurrence.index)) return true;

    const range = derived.bounds.range orelse return !std.mem.eql(u8, derived.callee, "@abs");
    const destination = cast_destination(held, occurrence.body, holding.call) orelse
        return derived.limited;
    const owner = occurrence.body.parent() orelse occurrence.body;
    const typed = resolve_type(held, owner, destination);
    const limit = integer_limit(typed, derived.bounds.sized) orelse return derived.limited;

    return range.low >= limit.low and range.high <= limit.high;
}

fn derived_alias(held: *const Held, offset: u32, bounds: *const Bounds) Use {
    assert(offset < held.source.len);
    assert(bounds_valid(bounds));

    const name = declared_name(held, offset) orelse return .total;
    if (!declares_a_constant(held, name)) return .total;
    return .{ .aliased = .{ .carried = bounds.*, .derived = true, .name = name } };
}

fn derived_bounds(held: *const Held, occurrence: *const Occurrence, callee: []const u8) Bounds {
    assert(occurrence.body.span().end() <= held.source.len);
    assert(callee.len <= std.math.maxInt(u32));

    const owner = occurrence.body.parent() orelse occurrence.body;
    const typed = resolve_type(held, owner, occurrence.typed);
    const sized = scan.word_in(&pointer_sized_types, typed);

    const limit = integer_range(typed) orelse
        return .{ .limit = null, .range = null, .sized = sized };

    if (scan.word_in(&.{ "@clz", "@ctz", "@popCount" }, callee)) {
        const counted: Range = .{ .high = bits_of(&limit), .low = 0 };

        return .{ .limit = counted, .range = counted, .sized = sized };
    }

    if (!std.mem.eql(u8, callee, "@abs")) {
        return .{ .limit = limit, .range = limit, .sized = sized };
    }

    const largest: Range = .{ .high = @max(limit.high, -limit.low), .low = 0 };

    return .{ .limit = largest, .range = largest, .sized = sized };
}

fn widened(held: *const Held, value: Span, before: []const u8) ?Span {
    assert(value.end() <= held.source.len);
    assert(scan.word_in(&widening_words, before));

    if (std.mem.eql(u8, before, orelse_word)) return orelse_whole(held, value);
    return prefixed(held, value);
}

fn reads_a_field(held: *const Held, holding: Holding) bool {
    assert(holding.call.view.span().end() <= held.source.len);

    if (holding.position != 0) return false;

    const callee = callee_text(held, holding.call) orelse return false;

    return std.mem.eql(u8, callee, field_call);
}

fn orelse_whole(held: *const Held, value: Span) ?Span {
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, value.offset);
    if (first < 2) return null;

    assert(std.mem.eql(u8, held.text_of(tokens[first - 1]), orelse_word));

    const start = operand_start(held, first - 2) orelse return null;
    const offset = tokens[start].offset;

    assert(offset < value.offset);

    return .{ .offset = offset, .length = value.end() - offset };
}

fn operand_start(held: *const Held, last: u32) ?u32 {
    const tokens = held.code_tokens;

    assert(last < tokens.len);

    var cursor = last;

    for (0..operand_step_max) |_| {
        const token = tokens[cursor];
        const text = held.text_of(token);

        if (scan.word_in(&.{ ")", "]" }, text)) {
            const open = group_open(held, cursor) orelse return null;
            if (open == 0) return null;

            cursor = open - 1;

            continue;
        }

        if (std.mem.eql(u8, text, "?")) {
            if (cursor < 2) return null;
            if (!std.mem.eql(u8, held.text_of(tokens[cursor - 1]), ".")) return null;

            cursor -= 2;

            continue;
        }

        if (token.kind != .identifier) {
            if (text.len < 2) return null;
            if (text[0] != '@') return null;
        }

        if (cursor < 2) {
            assert(cursor <= last);

            return cursor;
        }

        if (!std.mem.eql(u8, held.text_of(tokens[cursor - 1]), ".")) {
            assert(cursor <= last);

            return cursor;
        }

        cursor -= 2;
    }

    return null;
}

fn operation_step(
    held: *const Held,
    occurrence: *const Occurrence,
    passed: *const Passed,
) ?Operated {
    assert(passed.value.end() <= held.source.len);
    assert(bounds_valid(&passed.bounds));

    const before = token_before(held, passed.value.offset);
    const after = token_after(held, passed.value.end());

    if (scan.word_in(&arithmetic_words, before)) {
        if (precedence_of(after) <= precedence_of(before)) {
            if (occurrence.arithmetic_total) return .{ .use = .total };
            if (ranged_left(held, occurrence.body, passed)) |next| return .{ .passed = next };
            return null;
        }
    }

    if (scan.word_in(&division_words, after)) {
        if (occurrence.arithmetic_total) return .{ .use = .total };

        const divided = dividend_passed(held, passed.value, &passed.bounds);

        return if (divided) |next| .{ .passed = next } else .{ .use = .refused };
    }

    if (scan.word_in(&division_assignments, after)) return .{ .use = .total };
    if (!scan.word_in(&arithmetic_words, after)) return null;
    if (occurrence.arithmetic_total) return .{ .use = .total };
    if (increment_guarded(held, occurrence, passed.value)) return .{ .use = .total };

    const shifted = ranged_passed(held, occurrence.body, passed.value, &passed.bounds);

    return if (shifted) |next| .{ .passed = next } else .{ .use = .refused };
}

fn bounds_valid(bounds: *const Bounds) bool {
    if (!range_valid(&bounds.limit)) return false;
    return range_valid(&bounds.range);
}

fn range_valid(range: *const ?Range) bool {
    const known = range.* orelse return true;

    return known.low <= known.high;
}

fn argument_use(
    held: *const Held,
    occurrence: *const Occurrence,
    holding: Holding,
    bounds: *const Bounds,
) ?Use {
    assert(holding.call.view.span().end() <= held.source.len);
    assert(occurrence.index < held.code_tokens.len);
    assert(bounds_valid(bounds));

    const target = held.as_unreachable();
    const callee = called_name(held, &target, holding.call) orelse return .refused;

    if (unreachable_domains.is_assert_callee(&target, holding.call, callee)) return .refused;
    if (unreachable_domains.is_expect_callee(&target, holding.call, callee)) return .total;

    if (std.mem.eql(u8, callee, "@tagName")) {
        return if (enum_open(held, occurrence)) .refused else .total;
    }

    if (std_call_is(&target, holding.call, &.{ .target = clamp_call, .written = callee })) {
        if (occurrence.arithmetic_total) return .total;
        return if (clamped_range(held, holding) == null) .total else null;
    }

    if (results_are_total(&target, holding.call, callee)) return .total;

    if (std_call_is(&target, holding.call, &.{ .target = encode_call, .written = callee })) {
        return position_use(holding, 2);
    }

    if (std.mem.eql(u8, callee, "@intCast")) {
        if (guarded_before(held, occurrence.body, occurrence.index)) return .total;

        return if (cast_fits(held, occurrence.body, holding.call, bounds)) .total else .refused;
    }

    if (std.mem.eql(u8, callee, "@bitCast")) {
        return if (bit_cast_partial(held, occurrence.body, holding.call)) .refused else null;
    }

    if (scan.word_in(&casts_total, callee)) return null;

    if (scan.word_in(&constant_divisions, callee)) {
        return if (division_constant(held, holding) == null) .refused else null;
    }

    const is_slice = slice_element(occurrence.typed) != null;

    if (std.mem.eql(u8, callee, "@memset")) {
        const fits = if (holding.position == 1) occurrence.store_total else is_slice;
        return if (fits) .total else .refused;
    }

    if (unreachable_domains.std_method_total(
        &target,
        holding.call,
        callee,
        holding.position,
        .{ .check_local_update = true, .is_slice = is_slice },
    )) return .total;

    if (std.mem.eql(u8, callee, "@as")) return if (holding.position == 1) null else .refused;
    if (names_a_builtin(callee)) return .refused;

    return .{
        .forwarded = .{ .call = holding.call, .callee = callee, .position = holding.position },
    };
}

fn enum_open(held: *const Held, occurrence: *const Occurrence) bool {
    assert(occurrence.body.span().end() <= held.source.len);
    assert(occurrence.typed.len <= std.math.maxInt(u32));

    if (!is_name_path(occurrence.typed)) return false;

    const value = local_type_value(held, occurrence.body, occurrence.typed) orelse return false;
    const container = value.as_container() orelse return false;
    if (!std.mem.startsWith(u8, scan.trim_ascii(value.text(held.source)), "enum")) return false;
    return !enum_closed(held, container);
}

fn clamped_range(held: *const Held, holding: Holding) ?Range {
    assert(holding.call.view.span().end() <= held.source.len);
    assert(holding.position < parameter_count_max);

    if (holding.position != 0) return null;

    const tokens = held.code_tokens;
    var arguments = holding.call.arguments();
    var limits: [2]i256 = undefined;

    if (arguments.next() == null) return null;

    for (&limits) |*limit| {
        const argument = arguments.next() orelse return null;
        const first = token_index_at(tokens, argument.span().offset);
        if (first >= tokens.len) return null;
        if (tokens[first].end() != argument.span().end()) return null;

        limit.* = constant_token(held, first) orelse return null;
    }

    if (limits[0] > limits[1]) return null;
    return .{ .high = limits[1], .low = limits[0] };
}

fn assigned_to(held: *const Held, value: Span) bool {
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    if (!std.mem.eql(u8, token_after(held, value.end()), "=")) return false;

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, value.offset);

    assert(index < tokens.len);

    if (index == 0) return true;

    const previous = held.text_of(tokens[index - 1]);
    if (scan.word_in(&statement_openers, previous)) return true;

    if (std.mem.eql(u8, previous, "(")) {
        if (index >= 2) return std.mem.eql(u8, held.text_of(tokens[index - 2]), ":");
    }

    return false;
}

fn assigned_use(
    held: *const Held,
    occurrence: *const Occurrence,
    options: *const struct {
        after: []const u8,
        bounds: *const Bounds,
        field: FieldKind,
        value: Span,
    },
) Use {
    assert(options.value.end() <= held.source.len);
    assert(options.value.length > 0);

    if (destructured_of(held, options.value.offset)) |use| return use;
    if (declared_name(held, options.value.offset)) |name| {
        const constant = declares_a_constant(held, name);

        return .{ .aliased = .{
            .carried = if (constant) options.bounds.* else null,
            .name = name,
        } };
    }

    if (occurrence.records_released) {
        if (returned_record_at(held, occurrence.body, options.value.offset)) return .total;
    }

    if (assigned_back(held, occurrence, options.value)) return .total;
    if (!scan.word_in(&.{ ";", ",", "}" }, options.after)) return .refused;

    if (integer_type(occurrence.typed)) {
        if (occurrence.whole) {
            if (passed_in_a_record(held, occurrence.body, options.value.offset)) |use| return use;
        }
    }

    if (options.field == .unknown) {
        if (scan.word_in(&float_types, occurrence.typed)) return .total;
        return if (byte_limited(&options.bounds.limit)) .total else .refused;
    }

    if (occurrence.store_total) return .total;

    if (occurrence.records_released) {
        if (stored_in_field_or_deref(held, options.value.offset)) {
            return if (integer_type(occurrence.typed)) .total else .refused;
        }
    }

    return if (byte_limited(&options.bounds.limit)) .total else .refused;
}

fn stored_in_field_or_deref(held: *const Held, offset: u32) bool {
    assert(offset < held.source.len);

    const tokens = held.code_tokens;
    const at = token_index_at(tokens, offset);
    const deref = at >= 2 and std.mem.eql(u8, held.code_text(at - 2), ".*");
    const field = at >= 3 and std.mem.eql(u8, held.code_text(at - 3), ".");

    return deref or (field and tokens[at - 2].kind == .identifier);
}

fn byte_limited(limit: *const ?Range) bool {
    assert(range_valid(limit));

    const known = limit.* orelse return false;
    if (known.low < std.math.minInt(i8)) return false;
    if (known.high > std.math.maxInt(u8)) return false;

    return known.high - known.low <= std.math.maxInt(u8);
}

fn break_block(held: *const Held, body: View, value: Span) ?Span {
    assert(body.span().end() <= held.source.len);
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, value.offset);
    if (first < 3) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[first - 3]), "break")) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[first - 2]), ":")) return null;
    if (tokens[first - 1].kind != .identifier) return null;

    const after = token_after(held, value.end());
    if (!scan.word_in(&.{ ";", "}", ")", "," }, after)) return null;

    const label = held.text_of(tokens[first - 1]);
    const start = token_index_at(tokens, body.span().offset);
    var cursor = first - 3;

    for (0..group_scan_max) |_| {
        if (cursor <= start) return null;

        cursor -= 1;

        if (tokens[cursor].kind != .identifier) continue;
        if (!std.mem.eql(u8, held.text_of(tokens[cursor]), label)) continue;
        if (cursor + 2 >= first) continue;
        if (!std.mem.eql(u8, held.text_of(tokens[cursor + 1]), ":")) continue;
        if (!std.mem.eql(u8, held.text_of(tokens[cursor + 2]), "{")) continue;

        const end = brace_partner_end(held, tokens[cursor + 2].offset) orelse continue;
        if (end <= value.end()) continue;

        const offset = tokens[cursor].offset;

        assert(offset < value.offset);

        return .{ .offset = offset, .length = end - offset };
    }

    return null;
}

fn assigned_back(held: *const Held, occurrence: *const Occurrence, value: Span) bool {
    assert(value.end() <= held.source.len);
    assert(occurrence.index < held.code_tokens.len);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, value.offset);
    if (index < 2) return false;

    const target = tokens[index - 2];
    const dotted = index >= 3 and tokens[index - 3].is_punctuation(.dot);
    if (target.kind != .identifier) return false;
    if (dotted) return false;

    const target_name = held.text_of(target);
    if (std.mem.eql(u8, target_name, "_")) return true;

    return std.mem.eql(u8, target_name, held.text_of(tokens[occurrence.index]));
}

fn scope_asserts(held: *const Held, pending: *const Pending) bool {
    assert(pending.name.len > 0);
    assert(pending.start < pending.capture_end);

    const block = held.front.view_at(.block, pending.start) orelse return false;
    if (block.span().offset != pending.start) return false;
    if (block.span().end() > pending.capture_end) return false;
    return entry_of(held, block, pending.name) == .asserted;
}

fn opens_a_group(held: *const Held, index: u32) bool {
    const tokens = held.code_tokens;

    assert(index < tokens.len);

    if (index == 0) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[index]), "(")) return false;
    return scan.word_in(&.{ "(", ")", "=", "else", "return" }, held.text_of(tokens[index - 1]));
}

fn operator_use(held: *const Held, occurrence: *const Occurrence, value: Span) ?Use {
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    const before = token_before(held, value.offset);
    const after = token_after(held, value.end());
    const arithmetic: Use = if (occurrence.arithmetic_total) .total else .refused;

    if (scan.word_in(&arithmetic_words, before)) {
        if (precedence_of(after) <= precedence_of(before)) return arithmetic;
    }

    if (scan.word_in(&comparison_words, after)) return .total;
    if (scan.word_in(&bitwise_words, after)) return .total;
    if (scan.word_in(&bitwise_assignment_words, after)) return .total;
    if (scan.word_in(&shift_words, after)) return .total;
    if (scan.word_in(&wrapping_words, after)) return .total;

    if (scan.word_in(&shift_words, before)) {
        return if (shift_fits(held, occurrence.body, value.offset, occurrence.typed))
            .total
        else
            .refused;
    }

    if (scan.word_in(&comparison_words, before)) return .total;
    if (scan.word_in(&bitwise_assignment_words, before)) return .total;
    if (scan.word_in(&wrapping_words, before)) return .total;

    if (scan.word_in(&bitwise_words, before)) {
        if (binary_before(held, value.offset)) return .total;
        return null;
    }

    if (scan.word_in(&arithmetic_words, before)) return arithmetic;
    return null;
}

fn precedence_of(operator: []const u8) u32 {
    assert(operator.len <= std.math.maxInt(u32));

    inline for (precedence_levels, 1..) |words, level| {
        if (scan.word_in(words, operator)) return level;
    }

    return 0;
}

fn binary_before(held: *const Held, offset: u32) bool {
    assert(offset <= held.source.len);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);
    if (index < 2) return false;

    const operand = tokens[index - 2];
    const text = held.text_of(operand);

    assert(index <= tokens.len);

    if (closes_a_capture(held, index - 1)) return false;
    if (operand.kind == .identifier) return true;
    if (operand.kind == .number) return true;
    return scan.word_in(&.{ ")", "]" }, text);
}

fn closes_a_capture(held: *const Held, bar: u32) bool {
    const tokens = held.code_tokens;

    assert(bar < tokens.len);

    if (!std.mem.eql(u8, held.text_of(tokens[bar]), "|")) return false;

    var cursor = bar;

    for (0..capture_scan_max) |_| {
        if (cursor == 0) return false;

        cursor -= 1;

        const text = held.text_of(tokens[cursor]);

        if (std.mem.eql(u8, text, "|")) return opens_a_capture(held, cursor);
        if (tokens[cursor].kind == .identifier) continue;
        if (!scan.word_in(&.{ ",", "*" }, text)) return false;
    }

    return false;
}

fn opens_a_capture(held: *const Held, bar: u32) bool {
    const tokens = held.code_tokens;

    assert(bar < tokens.len);
    assert(std.mem.eql(u8, held.text_of(tokens[bar]), "|"));

    if (bar == 0) return false;

    const before = held.text_of(tokens[bar - 1]);

    if (scan.word_in(&.{ "=>", "catch", "else" }, before)) return true;
    if (!std.mem.eql(u8, before, ")")) return false;

    const open = group_open(held, bar - 1) orelse return false;
    if (open == 0) return false;

    return scan.word_in(&.{ "for", "if", "while" }, held.text_of(tokens[open - 1]));
}

fn receiver_method_at(held: *const Held, index: u32) ?[]const u8 {
    const tokens = held.code_tokens;

    assert(index < tokens.len);

    if (index + 3 >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[index + 1]), ".")) return null;
    if (tokens[index + 2].kind != .identifier) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[index + 3]), "(")) return null;

    return held.text_of(tokens[index + 2]);
}

fn stored_whole(held: *const Held, options: struct { first: u32, last: u32 }) bool {
    const tokens = held.code_tokens;

    assert(options.first > 0);
    assert(options.first < options.last);
    assert(options.last < tokens.len);

    if (!std.mem.eql(u8, token_before(held, tokens[options.first].offset), "=")) return false;
    if (!scan.word_in(&.{ ";", ",", "}" }, token_after(held, tokens[options.last].end()))) {
        return false;
    }

    return declared_name(held, tokens[options.first].offset) == null;
}

fn if_value_use(held: *const Held, occurrence: *const Occurrence, offset: u32) Use {
    assert(offset <= held.source.len);
    assert(occurrence.body.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);
    var cursor = index;
    var depth: u32 = 0;

    for (0..if_scan_max) |_| {
        if (cursor == 0) return .refused;

        cursor -= 1;

        const text = held.text_of(tokens[cursor]);

        if (scan.word_in(&.{ ")", "]" }, text)) depth += 1;

        if (scan.word_in(&.{ "(", "[" }, text)) {
            if (depth == 0) {
                if (opens_a_group(held, cursor)) continue;
                return .refused;
            }

            depth -= 1;

            continue;
        }

        if (depth > 0) continue;

        if (std.mem.eql(u8, text, "}")) {
            if (!std.mem.eql(u8, held.text_of(tokens[cursor + 1]), "else")) return .refused;

            cursor = group_open(held, cursor) orelse return .refused;

            continue;
        }

        if (scan.word_in(&.{ ";", "{" }, text)) return .refused;
        if (!std.mem.eql(u8, text, "if")) continue;
        if (cursor > 0) {
            if (opens_a_group(held, cursor - 1)) continue;
        }

        if (cursor == 0) return .refused;

        const leading = held.text_of(tokens[cursor - 1]);

        if (scan.word_in(&.{ ")", "else" }, leading)) continue;
        if (std.mem.eql(u8, leading, "return")) return .total;
        if (!std.mem.eql(u8, leading, "=")) return .refused;
        if (declared_name(held, tokens[cursor].offset)) |name| {
            return .{ .aliased = .{ .name = name } };
        }

        return if (occurrence.store_total) .total else .refused;
    }

    return .refused;
}

fn position_use(holding: Holding, wanted: u32) Use {
    assert(holding.call.view.category() == .call);
    assert(wanted < std.math.maxInt(u32));

    return if (holding.position == wanted) .total else .refused;
}

fn entry_of(held: *const Held, body: View, name: []const u8) Entry {
    assert(body.span().end() <= held.source.len);
    assert(name.len > 0);

    var children = body.children();
    var handled = false;

    for (0..children.remaining) |_| {
        const statement = children.next() orelse break;
        const tokens = tokens_within(held, statement.span());
        if (!names_in(held, tokens, name)) continue;
        if (asserts_at_start(held, statement)) return .asserted;

        if (statement == .zig) {
            if (statement.zig.holds(.else_keyword)) break;
        }

        const bounds = condition_bounds(held, tokens) orelse break;
        const outcome = guard_outcome(held, tokens[bounds.close + 1 ..]) orelse break;
        if (outcome == .fails) return .asserted;
        if (!compared_in(held, tokens[bounds.open + 1 .. bounds.close], name)) break;

        handled = true;
    }

    return if (handled) .handled else .unchecked;
}

pub fn names_in(held: *const Held, tokens: []const Token, name: []const u8) bool {
    assert(name.len > 0);
    assert(tokens.len <= held.code_tokens.len);

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, held.text_of(token), name)) continue;
        if (index == 0) return true;
        if (!tokens[index - 1].is_punctuation(.dot)) return true;
    }

    return false;
}

fn asserts_at_start(held: *const Held, statement: View) bool {
    assert(statement.span().end() <= held.source.len);

    var current = statement;

    if (current.category() != .call) {
        const text = scan.trim_ascii(current.text(held.source));
        const rest = std.mem.cutPrefix(u8, text, comptime_word) orelse return false;
        if (rest.len == 0) return false;
        if (scan.is_identifier_part(rest[0])) return false;

        for (0..wrapper_depth_max) |_| {
            var children = current.children();
            const child = children.next() orelse return false;
            if (children.next() != null) return false;

            current = child;

            if (current.category() == .call) break;
        }
    }

    const call = current.as_call() orelse return false;
    const callee = callee_text(held, call) orelse return false;
    const target = held.as_unreachable();

    return unreachable_domains.is_assert_callee(&target, call, callee);
}

fn condition_bounds(held: *const Held, tokens: []const Token) ?ConditionBounds {
    assert(tokens.len <= held.code_tokens.len);

    const limit: u32 = @intCast(tokens.len);
    const first = next_significant(tokens, .{ .end = limit, .start = 0 }) orelse return null;
    if (!std.mem.eql(u8, held.text_of(tokens[first]), "if")) return null;

    const open = next_significant(tokens, .{ .end = limit, .start = first + 1 }) orelse return null;
    if (!std.mem.eql(u8, held.text_of(tokens[open]), "(")) return null;

    var depth: u32 = 0;

    for (tokens[open..], open..) |token, index| {
        if (!Token.is_significant(token.kind)) continue;

        const text = held.text_of(token);

        if (std.mem.eql(u8, text, "(")) depth += 1;

        if (std.mem.eql(u8, text, ")")) {
            depth -= 1;

            if (depth == 0) return .{ .close = index, .open = open };
        }
    }

    return null;
}

fn guard_outcome(held: *const Held, branch: []const Token) ?Outcome {
    assert(branch.len <= held.code_tokens.len);

    var words: [guard_word_count_max][]const u8 = undefined;
    var count: usize = 0;

    for (branch) |token| {
        if (!Token.is_significant(token.kind)) continue;

        const text = held.text_of(token);
        if (std.mem.eql(u8, text, "{")) continue;
        if (std.mem.eql(u8, text, "}")) continue;
        if (std.mem.eql(u8, text, ";")) continue;
        if (count == guard_word_count_max) return null;

        words[count] = text;
        count += 1;
    }

    if (count == 0) return null;
    if (std.mem.eql(u8, words[0], compile_error_word)) return .fails;
    if (count == 1) return if (std.mem.eql(u8, words[0], "unreachable")) .fails else null;
    if (!std.mem.eql(u8, words[0], "return")) return null;
    if (count == 2) return if (scan.word_in(&returned_constants, words[1])) .returns else null;
    if (count != 4) return null;
    if (!std.mem.eql(u8, words[1], "error")) return null;
    if (!std.mem.eql(u8, words[2], ".")) return null;
    return .returns;
}

fn compared_in(held: *const Held, condition: []const Token, name: []const u8) bool {
    assert(name.len > 0);
    assert(condition.len <= held.code_tokens.len);

    const limit: u32 = @intCast(condition.len);
    var compared: u32 = 0;

    for (condition, 0..) |token, index| {
        const text = held.text_of(token);
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, text, name)) continue;

        if (significant_before(condition, .{ .end = @intCast(index), .start = 0 })) |previous| {
            if (std.mem.eql(u8, held.text_of(condition[previous]), ".")) continue;
        }

        var first: u32 = @intCast(index);
        var last: u32 = @intCast(condition_path_end(held, condition, index));

        for (0..4) |_| {
            const left = significant_before(condition, .{ .end = first, .start = 0 }) orelse break;
            const right = next_significant(condition, .{ .end = limit, .start = last + 1 }) orelse
                break;
            if (!std.mem.eql(u8, held.text_of(condition[left]), "(")) break;
            if (!std.mem.eql(u8, held.text_of(condition[right]), ")")) break;

            first = left;
            last = right;
        }

        const before = if (significant_before(condition, .{ .end = first, .start = 0 })) |at|
            held.text_of(condition[at])
        else
            "";
        const after = if (next_significant(condition, .{ .end = limit, .start = last + 1 })) |at|
            held.text_of(condition[at])
        else
            "";
        const left_comparison = scan.word_in(&comparison_words, before);
        const right_comparison = scan.word_in(&comparison_words, after);
        const left_valid = left_comparison or scan.word_in(&.{ "", "(", "!", "and", "or" }, before);
        const right_valid = right_comparison or scan.word_in(&.{ "", ")", "and", "or" }, after);
        const valid = (left_comparison or right_comparison) and left_valid and right_valid;
        if (!valid) return false;

        compared += 1;
    }

    return compared > 0;
}

fn condition_path_end(held: *const Held, condition: []const Token, index: usize) usize {
    assert(index < condition.len);
    assert(condition.len <= held.code_tokens.len);

    var last = index;

    for (0..field_depth_max) |_| {
        if (last + 2 >= condition.len) break;
        if (!std.mem.eql(u8, held.text_of(condition[last + 1]), ".")) break;
        if (condition[last + 2].kind != .identifier) break;

        if (last + 3 < condition.len) {
            if (std.mem.eql(u8, held.text_of(condition[last + 3]), "(")) break;
        }

        last += 2;
    }

    assert(last < condition.len);

    return last;
}

fn asserted_anywhere(held: *const Held, body: View, name: []const u8) bool {
    assert(body.span().end() <= held.source.len);
    assert(name.len > 0);

    for (tokens_within(held, body.span())) |token| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, held.text_of(token), name)) continue;
        if (std.mem.eql(u8, token_before(held, token.offset), ".")) continue;

        const assertion = assertion_at(held, body, token.offset) orelse continue;
        if (!postcondition_at(held, &.{ .assertion = assertion, .body = body })) return true;
    }

    return false;
}

fn panics_on(held: *const Held, body: View, offset: u32) bool {
    assert(offset <= held.source.len);
    assert(body.span().end() <= held.source.len);

    var found: ?View = null;
    var holders = holders_of(held, .branch, body, offset);

    for (0..holders.remaining) |_| {
        const branch = holders.next() orelse break;
        const condition = support.panic_guard_condition_span(held.context, branch) orelse continue;
        if (condition.contains(offset)) found = branch;
    }

    const branch = found orelse return false;
    const target = held.as_unreachable();

    return !unreachable_domains.reads_computed(&target, .{ .body = body, .branch = branch });
}

fn assertion_at(held: *const Held, body: View, offset: u32) ?View {
    assert(offset <= held.source.len);
    assert(body.span().end() <= held.source.len);

    const target = held.as_unreachable();
    var found: ?View = null;
    var holders = holders_of(held, .call, body, offset);

    for (0..holders.remaining) |_| {
        const node = holders.next() orelse break;
        const call = node.as_call() orelse continue;
        const callee = callee_text(held, call) orelse continue;

        if (unreachable_domains.is_assert_callee(&target, call, callee)) found = node;
    }

    return found;
}

fn postcondition_at(
    held: *const Held,
    options: *const struct { assertion: View, body: View },
) bool {
    assert(options.assertion.span().end() <= held.source.len);
    assert(options.body.span().end() <= held.source.len);

    const captured = captured_span(held, options.assertion) orelse Span.empty;
    const offset = options.assertion.span().offset;
    var scope = options.assertion.parent();

    for (0..options.assertion.index()) |_| {
        const above = scope orelse break;
        if (above.index() < options.body.index()) break;

        for ([_]Span{ options.assertion.span(), captured }) |span| {
            for (tokens_within(held, span)) |token| {
                if (token.kind != .identifier) continue;
                if (computed_within(held, above, held.text_of(token), offset)) return true;
            }
        }

        scope = above.parent();
    }

    return assigned_before(held, options.body, &.{
        .offset = offset,
        .text = options.assertion.text(held.source),
    });
}

fn computed_within(held: *const Held, scope: View, name: []const u8, offset: u32) bool {
    assert(name.len > 0);
    assert(offset <= held.source.len);

    var declarations = held.nodes.nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = scope.index() },
        .spelling = .unquoted,
    });

    for (0..scope.node_count()) |_| {
        const node = declarations.next() orelse return false;
        if (node.span().end() > offset) return false;

        const declaration = node.as_declaration() orelse continue;
        const value = declaration.value() orelse continue;
        if (!copies_a_name(value.text(held.source))) return true;
    }

    return false;
}

fn copy_asserted(held: *const Held, body: View, name: []const u8) bool {
    assert(name.len > 0);
    assert(body.span().end() <= held.source.len);

    var naming = domain_lookups.statements_naming(held, name, body);
    const declared = naming.next() orelse return false;
    const declaration = declared.as_declaration() orelse return false;
    const position = declaration.name_token() orelse return false;
    const value = declaration.value() orelse return false;
    if (!std.mem.eql(u8, held.token_text(position), name)) return false;
    if (!copies_a_name(value.text(held.source))) return false;

    const statement = naming.next() orelse return false;

    return asserts_at_start(held, statement);
}

fn captured_span(held: *const Held, assertion: View) ?Span {
    assert(assertion.span().end() <= held.source.len);
    assert(assertion.category() == .call);

    for (tokens_within(held, assertion.span())) |token| {
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, token_before(held, token.offset), ".")) continue;

        const captured = captures.captured_by(held.context, token) orelse continue;
        if (captured.subject.len == 0) continue;

        const last = captured.subject[captured.subject.len - 1];

        return .between(.{ .start = captured.subject[0].offset, .stop = last.end() });
    }

    return null;
}

fn computed_asserted(held: *const Held, occurrence: *const Occurrence, value: Span) bool {
    assert(value.end() <= held.source.len);
    assert(occurrence.index < held.code_tokens.len);

    if (occurrence.last != occurrence.index) return false;

    const indexed = std.mem.eql(u8, token_before(held, value.offset), "[") and
        std.mem.eql(u8, token_after(held, value.end()), "]");

    if (!indexed) {
        const holding = argument_holding(held, occurrence.body, value) orelse return false;
        const callee = callee_text(held, holding.call) orelse return false;
        if (!std.mem.eql(u8, callee, "@intCast")) return false;
    }

    return asserted_before(held, occurrence, value);
}

fn asserted_before(held: *const Held, occurrence: *const Occurrence, value: Span) bool {
    assert(value.end() <= held.source.len);
    assert(occurrence.index < held.code_tokens.len);

    const target = held.as_unreachable();
    const name = held.text_of(held.code_tokens[occurrence.index]);
    const place: domain_lookups.Place = .{ .body = occurrence.body, .offset = value.offset };
    var assertions = domain_lookups.assertions_on(held, name, place);

    for (0..assertions.remaining()) |_| {
        const node = held.front.view(assertions.next() orelse break) orelse continue;
        if (!occurrence.body.span().contains(node.span().offset)) continue;
        if (node.span().end() > value.offset) continue;

        const scope = node.parent() orelse continue;
        if (!scope.span().contains(value.offset)) continue;

        const call = node.as_call() orelse continue;
        const callee = callee_text(held, call) orelse continue;
        if (!unreachable_domains.is_assert_callee(&target, call, callee)) continue;
        if (!names_in(held, tokens_within(held, node.span()), name)) continue;

        if (postcondition_at(held, &.{ .assertion = node, .body = occurrence.body })) return true;
    }

    return false;
}

pub fn result_total(callee: []const u8) bool {
    assert(callee.len > 0);

    return scan.word_in(&results_total, callee);
}

fn division_constant(held: *const Held, holding: Holding) ?u64 {
    assert(holding.call.view.span().end() <= held.source.len);

    if (holding.position != 0) return null;

    var arguments = holding.call.arguments();

    _ = arguments.next() orelse return null;

    const divisor = arguments.next() orelse return null;
    const value = positive_constant(held, divisor) orelse return null;
    if (value == 0) return null;

    return value;
}

pub fn declaration_at(context: *const Context, offset: u32) ?View {
    const held = Held.local_of(context);

    assert(offset <= held.source.len);

    return declaration_bound(&held, offset);
}

fn increment_guarded(held: *const Held, occurrence: *const Occurrence, value: Span) bool {
    const tokens = held.code_tokens;
    const index = occurrence.index;

    assert(index < tokens.len);
    assert(value.end() <= held.source.len);

    if (value.offset != tokens[index].offset) return false;
    if (value.end() != tokens[index].end()) return false;
    if (index + 2 >= tokens.len) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[index + 1]), "+")) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[index + 2]), "1")) return false;

    const place: domain_lookups.Place = .{
        .body = occurrence.body,
        .offset = tokens[index].offset,
    };

    return domain_lookups.exits_at_maximum(held.context, held.text_of(tokens[index]), place);
}

fn loop_header_refused(held: *const Held, occurrence: *const Occurrence) bool {
    const tokens = held.code_tokens;
    const token = tokens[occurrence.index];

    assert(occurrence.index < tokens.len);
    assert(token.end() <= held.source.len);

    if (!occurrence.scalar) return false;

    if (index_from(tokens, occurrence.index + 1)) |after| {
        if (std.mem.eql(u8, held.text_of(tokens[after]), "[")) return false;
    }

    const name = held.front.view_at(.name, token.offset) orelse return false;
    var node = name;

    for (0..held.front.node_count()) |_| {
        const above = node.parent() orelse return false;
        if (above.index() <= occurrence.body.index()) return false;

        node = if (above.category() == .branch) held.branch_first(above) else above;

        if (above.category() != .loop) continue;

        const end = loop_header_end(held, above) orelse continue;
        if (token.offset >= end) continue;

        return !domain_lookups.compared_before_exit(
            held,
            held.text_of(token),
            .{ .body = occurrence.body, .offset = above.span().offset },
        );
    }

    return false;
}

fn loop_header_end(held: *const Held, loop: View) ?u32 {
    assert(loop.span().end() <= held.source.len);
    assert(loop.category() == .loop);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, loop.span().offset);
    const last = token_index_at(tokens, loop.span().end());
    const open = loop_condition_open(held, .{ .first = first, .last = last }) orelse return null;
    var close = delimiter_close_within(held, .{ .end = last, .open = open }) orelse return null;

    if (token_spelled(held, .{ .index = close + 1, .last = last }, "|")) {
        close = capture_close(held, .{ .bar = close + 1, .last = last }) orelse return null;
    }

    if (token_spelled(held, .{ .index = close + 1, .last = last }, ":")) {
        if (!token_spelled(held, .{ .index = close + 2, .last = last }, "(")) return null;
        close = delimiter_close_within(held, .{ .end = last, .open = close + 2 }) orelse
            return null;
    }

    assert(close < last);

    return tokens[close].end();
}

fn loop_condition_open(held: *const Held, options: struct { first: u32, last: u32 }) ?u32 {
    assert(options.first <= options.last);
    assert(options.last <= held.code_tokens.len);

    const tokens = held.code_tokens;
    const end = @min(options.last, options.first + loop_prefix_max);

    for (options.first..end) |index| {
        if (std.mem.eql(u8, held.text_of(tokens[index]), "(")) return @intCast(index);
    }

    return null;
}

fn capture_close(held: *const Held, options: struct { bar: u32, last: u32 }) ?u32 {
    assert(options.bar < options.last);
    assert(options.last <= held.code_tokens.len);

    const tokens = held.code_tokens;

    for (options.bar + 1..options.last) |index| {
        if (std.mem.eql(u8, held.text_of(tokens[index]), "|")) return @intCast(index);
    }

    return null;
}

fn token_spelled(
    held: *const Held,
    options: struct { index: u32, last: u32 },
    text: []const u8,
) bool {
    assert(options.last <= held.code_tokens.len);
    assert(text.len > 0);

    if (options.index >= options.last) return false;
    return std.mem.eql(u8, held.text_of(held.code_tokens[options.index]), text);
}

fn range_bound_total(held: *const Held, occurrence: *const Occurrence, value: Span) bool {
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    if (!occurrence.scalar) return false;

    const before = token_before(held, value.offset);
    const after = token_after(held, value.end());

    if (std.mem.eql(u8, after, "..")) return scan.word_in(&.{ "(", "," }, before);
    if (!std.mem.eql(u8, before, "..")) return false;
    return scan.word_in(&.{ ")", "," }, after);
}

fn cast_target(held: *const Held, holding: Holding) ?[]const u8 {
    assert(holding.call.view.span().end() <= held.source.len);

    if (holding.position != 1) return null;

    const callee = callee_text(held, holding.call) orelse return null;
    if (!std.mem.eql(u8, callee, "@as")) return null;

    var arguments = holding.call.arguments();
    const target = arguments.next() orelse return null;

    return scan.trim_ascii(target.text(held.source));
}

fn ranged_passed(held: *const Held, body: View, value: Span, bounds: *const Bounds) ?Passed {
    assert(body.span().end() <= held.source.len);
    assert(value.end() <= held.source.len);
    assert(value.length > 0);
    assert(bounds_valid(bounds));

    const tokens = held.code_tokens;
    var limit = bounds.limit orelse return null;
    var reached = bounds.range orelse return null;
    var operator = token_index_at(tokens, value.end());

    for (0..operation_count_max) |_| {
        if (operator + 1 >= tokens.len) return null;

        const operation = held.text_of(tokens[operator]);
        const rhs = operand_at(held, body, operator + 1, bounds.sized) orelse return null;

        limit = wider_limit(&limit, &rhs.limit) orelse return null;
        reached = range_combined(.{ .left = &reached, .right = &rhs.range }, operation) orelse
            return null;
        if (reached.low < limit.low) return null;
        if (reached.high > limit.high) return null;

        operator = rhs.end + 1;
        if (operator >= tokens.len) return null;

        const closer = held.text_of(tokens[operator]);
        if (scan.word_in(&.{ "+", "-" }, closer)) continue;
        if (!operand_closed(closer)) return null;

        const last = tokens[rhs.end];

        return .{
            .bounds = .{ .limit = limit, .range = reached, .sized = bounds.sized },
            .value = .{ .offset = value.offset, .length = last.end() - value.offset },
        };
    }

    return null;
}

fn ranged_left(held: *const Held, body: View, passed: *const Passed) ?Passed {
    assert(body.span().end() <= held.source.len);
    assert(passed.value.end() <= held.source.len);
    assert(bounds_valid(&passed.bounds));

    const right_range = passed.bounds.range orelse return null;
    const right_limit = passed.bounds.limit orelse return null;
    const tokens = held.code_tokens;
    const first = token_index_at(tokens, passed.value.offset);
    if (first < 2) return null;

    const operator = held.text_of(tokens[first - 1]);
    if (!scan.word_in(&.{ "+", "-", "*" }, operator)) return null;

    const lhs = operand_before(held, body, first - 1, passed.bounds.sized) orelse return null;

    if (lhs.start > 0) {
        if (precedence_of(held.text_of(tokens[lhs.start - 1])) >= precedence_of(operator)) {
            return null;
        }
    }

    const limit = wider_limit(&right_limit, &lhs.limit) orelse return null;
    const reached = range_combined(.{ .left = &lhs.range, .right = &right_range }, operator) orelse
        return null;
    if (reached.low < limit.low) return null;
    if (reached.high > limit.high) return null;

    const start_offset = tokens[lhs.start].offset;

    return .{
        .bounds = .{ .limit = limit, .range = reached, .sized = passed.bounds.sized },
        .value = .{ .offset = start_offset, .length = passed.value.end() - start_offset },
    };
}

fn wider_limit(base: *const Range, other: *const ?Range) ?Range {
    assert(base.low <= base.high);

    const extra = other.* orelse return base.*;

    assert(extra.low <= extra.high);

    const extra_covers = extra.low <= base.low and extra.high >= base.high;
    if (extra_covers) return extra;

    const base_covers = base.low <= extra.low and base.high >= extra.high;
    return if (base_covers) base.* else null;
}

fn shift_fits(held: *const Held, body: View, offset: u32, typed: []const u8) bool {
    assert(offset < held.source.len);
    assert(body.span().end() <= held.source.len);
    assert(typed.len <= std.math.maxInt(u32));

    const resolved = resolve_type(held, body, typed);
    const unsigned = resolved.len >= 2 and resolved[0] == 'u';
    if (!unsigned) return false;

    const bits = parse_int_optional(u4, resolved[1..], 10) orelse return false;
    if (bits == 0) return false;

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);
    if (index < 2) return false;

    const lhs_bits = left_shift_bits(held, body, index - 1) orelse return false;

    return (@as(u32, 1) << @intCast(bits)) <= lhs_bits;
}

fn dividend_passed(held: *const Held, value: Span, bounds: *const Bounds) ?Passed {
    assert(value.end() <= held.source.len);
    assert(value.length > 0);
    assert(bounds_valid(bounds));

    const tokens = held.code_tokens;
    const operator = token_index_at(tokens, value.end());
    if (operator + 1 >= tokens.len) return null;

    const last = operand_end(held, operator + 1) orelse return null;
    const divisor = if (last == operator + 1) constant_token(held, last) else null;
    if ((divisor orelse 1) == 0) return null;

    const modulus = std.mem.eql(u8, held.text_of(tokens[operator]), "%");
    const range = divided_range(&bounds.range, divisor, if (modulus) .modulus else .quotient);

    assert(last > operator);

    return .{
        .bounds = .{ .limit = bounds.limit, .range = range, .sized = bounds.sized },
        .value = .{ .offset = value.offset, .length = tokens[last].end() - value.offset },
    };
}

fn divided_range(range: *const ?Range, divisor: ?u64, division: Division) ?Range {
    assert(range_valid(range));
    assert((divisor orelse 1) != 0);

    const amount: i256 = divisor orelse 0;
    const known = range.* orelse return remainder_range(&amount, division);
    if (known.low < 0) return remainder_range(&amount, division);
    if (amount == 0) return .{ .high = known.high, .low = 0 };

    const high = @divTrunc(known.high, amount);
    const low = @divTrunc(known.low, amount);

    return switch (division) {
        .modulus, .remainder => .{ .high = @min(known.high, amount - 1), .low = 0 },
        .quotient => .{ .high = high, .low = low },
    };
}

fn remainder_range(amount: *const i256, division: Division) ?Range {
    const value = amount.*;

    assert(value >= 0);

    if (value == 0) return null;

    return switch (division) {
        .modulus => .{ .high = value - 1, .low = 0 },
        .quotient => null,
        .remainder => .{ .high = value - 1, .low = 1 - value },
    };
}

fn call_bounds(held: *const Held, body: View, holding: Holding, bounds: *const Bounds) Bounds {
    assert(body.span().end() <= held.source.len);
    assert(holding.call.view.span().end() <= held.source.len);
    assert(bounds_valid(bounds));

    const unknown: Bounds = .{ .limit = null, .range = null, .sized = bounds.sized };
    const callee = callee_text(held, holding.call) orelse return unknown;

    if (cast_target(held, holding)) |target| {
        const resolved = resolve_type(held, body, target);

        return .{
            .limit = integer_limit(resolved, bounds.sized),
            .range = bounds.range,
            .sized = bounds.sized,
        };
    }

    if (std.mem.eql(u8, callee, "@intCast")) {
        const destination = cast_destination(held, body, holding.call) orelse return unknown;
        const resolved = resolve_type(held, body, destination);

        return .{
            .limit = integer_limit(resolved, bounds.sized),
            .range = bounds.range,
            .sized = bounds.sized,
        };
    }

    if (std.mem.eql(u8, callee, "@truncate")) {
        const destination = cast_destination(held, body, holding.call) orelse return unknown;
        const resolved = resolve_type(held, body, destination);
        const limit = integer_limit(resolved, bounds.sized);

        return .{ .limit = limit, .range = limit, .sized = bounds.sized };
    }

    if (std_call_is(
        &held.as_unreachable(),
        holding.call,
        &.{ .target = clamp_call, .written = callee },
    )) {
        const range = clamped_range(held, holding) orelse return unknown;

        return .{ .limit = bounds.limit, .range = range, .sized = bounds.sized };
    }

    if (!scan.word_in(&constant_divisions, callee)) return unknown;

    const divisor = division_constant(held, holding) orelse return unknown;
    const division: Division = if (std.mem.eql(u8, callee, "@mod"))
        .modulus
    else if (std.mem.eql(u8, callee, "@rem"))
        .remainder
    else
        .quotient;

    return .{
        .limit = bounds.limit,
        .range = divided_range(&bounds.range, divisor, division),
        .sized = bounds.sized,
    };
}

fn names_a_builtin(callee: []const u8) bool {
    assert(callee.len > 0);
    assert(callee.len <= std.math.maxInt(u32));

    if (callee[0] != '@') return false;
    if (std.mem.startsWith(u8, callee, "@\"")) return false;
    return std.mem.findScalar(u8, callee, '.') == null;
}

fn cast_fits(held: *const Held, body: View, call: View.Call, bounds: *const Bounds) bool {
    assert(call.view.span().end() <= held.source.len);
    assert(body.span().end() <= held.source.len);
    assert(bounds_valid(bounds));

    const range = bounds.range orelse return false;
    const destination = cast_destination(held, body, call) orelse return false;
    const result = integer_limit(destination, bounds.sized) orelse return false;
    if (range.low < result.low) return false;

    return range.high <= result.high;
}

fn operand_end(held: *const Held, first: u32) ?u32 {
    const tokens = held.code_tokens;

    assert(first < tokens.len);

    const opening = tokens[first];
    var last = first;

    if (std.mem.eql(u8, held.text_of(opening), "(")) {
        last = delimiter_close(held, first) orelse return null;
    } else {
        if (!operand_token(opening)) return null;
    }

    for (0..operand_token_max) |_| {
        if (last + 1 >= tokens.len) break;

        const next = held.text_of(tokens[last + 1]);

        if (scan.word_in(&.{ "(", "[" }, next)) {
            last = delimiter_close(held, last + 1) orelse return null;

            continue;
        }

        if (scan.word_in(&.{ ".*", ".?" }, next)) {
            last += 1;

            continue;
        }

        if (!std.mem.eql(u8, next, ".")) break;
        if (last + 2 >= tokens.len) return null;
        if (tokens[last + 2].kind != .identifier) return null;

        last += 2;
    } else return null;

    assert(last >= first);
    assert(last < tokens.len);

    return last;
}

fn operand_token(token: Token) bool {
    assert(token.length > 0);

    if (token.kind == .identifier) return true;
    return token.kind == .number;
}

fn operand_closed(text: []const u8) bool {
    assert(text.len > 0);

    if (scan.word_in(&comparison_words, text)) return true;
    if (scan.word_in(&bitwise_words, text)) return true;
    if (scan.word_in(&shift_words, text)) return true;
    return scan.word_in(&.{ ")", ",", "..", ";", "]", "else", "}" }, text);
}

fn field_forced(held: *const Held, open: u32) ?[]const u8 {
    assert(open < held.code_tokens.len);

    const close = group_close(held, held.code_tokens, open) orelse return null;

    return field_after(held, close);
}

fn call_close(held: *const Held, call: View.Call) ?u32 {
    assert(call.view.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const after = token_index_at(tokens, call.view.span().end());
    if (after == 0) return null;

    const close = after - 1;
    if (!std.mem.eql(u8, held.text_of(tokens[close]), ")")) return null;

    assert(close < tokens.len);

    return close;
}

fn field_after(held: *const Held, close: u32) ?[]const u8 {
    const tokens = held.code_tokens;

    assert(close < tokens.len);

    if (close + 2 >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[close + 1]), ".")) return null;
    if (tokens[close + 2].kind != .identifier) return null;
    if (close + 3 == tokens.len) return held.text_of(tokens[close + 2]);
    if (std.mem.eql(u8, held.text_of(tokens[close + 3]), "(")) return null;
    return held.text_of(tokens[close + 2]);
}

fn union_forced(held: *const Held, node: View, field: []const u8) bool {
    assert(node.span().end() <= held.source.len);
    assert(field.len > 0);

    const function = node.as_function() orelse return false;
    const returned = function.returns() orelse return false;
    const container = return_type_container(held, &.{ .node = node, .returned = returned }) orelse
        return false;

    return union_holds(held, container, field);
}

fn return_type_container(
    held: *const Held,
    options: *const struct { node: View, returned: View },
) ?View {
    assert(options.returned.index() > options.node.index());
    assert(options.returned.span().end() <= held.source.len);

    if (options.returned.as_container() != null) return options.returned;

    var children = options.returned.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.as_container() != null) return child;
    }

    const spelled = scan.trim_ascii(options.returned.text(held.source));
    if (!is_name_path(spelled)) return null;
    if (std.mem.findScalar(u8, spelled, '.') != null) return null;

    const scope = declaring_scope(held, options.node, spelled) orelse return null;
    const value = member_value(held, scope, spelled) orelse return null;
    if (value.as_container() == null) return null;
    return value;
}

fn union_holds(held: *const Held, container: View, field: []const u8) bool {
    assert(container.span().end() <= held.source.len);
    assert(field.len > 0);

    const text = container.text(held.source);
    const brace = std.mem.findScalar(u8, text, '{') orelse return false;
    const header = text[0..brace];
    if (!scan.find_word(&.{ .haystack = header, .name = "union" })) return false;
    if (scan.find_word(&.{ .haystack = header, .name = "extern" })) return false;
    if (scan.find_word(&.{ .haystack = header, .name = "packed" })) return false;

    var declarations = container.children_of(.declaration);
    var count: u32 = 0;
    var named = false;

    for (0..declarations.remaining) |_| {
        const declaration = declarations.next() orelse break;
        const member = declaration.as_field() orelse continue;
        const position = member.name_token() orelse continue;

        count += 1;
        named = named or std.mem.eql(u8, held.token_text(position), field);
    }

    return named and count > 1;
}

fn union_header(text: []const u8, allow_raw: bool) bool {
    assert(text.len > 0);

    const brace = std.mem.findScalar(u8, text, '{') orelse return false;
    const header = text[0..brace];
    if (!scan.find_word(&.{ .haystack = header, .name = "union" })) return false;
    if (allow_raw) return true;
    if (scan.find_word(&.{ .haystack = header, .name = "extern" })) return false;
    return !scan.find_word(&.{ .haystack = header, .name = "packed" });
}

fn union_field_count(container: View) u32 {
    assert(container.span().length > 0);

    var declarations = container.children_of(.declaration);
    const total = declarations.remaining;
    var count: u32 = 0;

    for (0..total) |_| {
        const declaration = declarations.next() orelse break;
        const member = declaration.as_field() orelse continue;
        if (member.name_token() != null) count += 1;
    }

    assert(count <= total);

    return count;
}

fn union_container_of(
    held: *const Held,
    function: View,
    typed: []const u8,
    allow_single: bool,
) ?View {
    assert(function.span().end() <= held.source.len);
    assert(typed.len > 0);

    const container = union_scope_of(held, function, typed) orelse return null;
    if (container.parent() == null) return null;

    const text = container.text(held.source);
    if (text.len == 0) return null;
    if (!union_header(text, allow_single)) return null;

    const minimum: u32 = if (allow_single) 1 else 2;
    if (union_field_count(container) < minimum) return null;
    return container;
}

pub fn union_scope_of(held: *const Held, function: View, typed: []const u8) ?View {
    assert(function.span().end() <= held.source.len);
    assert(typed.len > 0);

    if (union_header(typed, true)) return inline_container(held, typed);
    if (std.mem.eql(u8, typed, this_call)) return held.front.view(enclosing_scope(function));
    if (!is_name_path(typed)) return null;
    if (std.mem.findScalar(u8, typed, '.') != null) return null;

    const scope = declaring_scope(held, function, typed) orelse return null;
    const value = member_value(held, scope, typed) orelse return null;
    const spelled = scan.trim_ascii(value.text(held.source));

    if (std.mem.eql(u8, spelled, this_call)) return scope;
    if (value.as_container() == null) return null;
    return value;
}

fn unresolved_bound() Bound {
    return .{
        .judging = .{
            .arithmetic_total = false,
            .fields_readable = false,
            .records_released = false,
            .scalar = false,
            .store_total = false,
            .typed = "",
        },
        .typed = "",
    };
}

fn payload_bound(held: *const Held, function: View, typed: []const u8) Bound {
    assert(function.span().end() <= held.source.len);
    assert(typed.len > 0);

    const payload = stripped_payload(typed);
    if (payload.len == 0) return unresolved_bound();

    return .{ .judging = element_judging(held, function, payload), .typed = payload };
}

fn stripped_payload(typed: []const u8) []const u8 {
    assert(typed.len > 0);

    var payload = typed;

    if (std.mem.startsWith(u8, payload, "?")) payload = scan.trim_ascii(payload[1..]);
    if (slice_element(payload)) |element| payload = element;

    payload = std.mem.cutPrefix(u8, payload, "const ") orelse payload;

    return scan.trim_ascii(payload);
}

fn capture_pushed(
    held: *const Held,
    at: *const Settled,
    queue: *PendingQueue,
) Decision {
    assert(at.place.last >= at.index);
    assert(at.index < held.code_tokens.len);

    const last = at.place.last;
    const resolved = at.place.typed;

    if (std.mem.startsWith(u8, resolved, "?")) {
        if (optional_forced_at(held, last)) return .refused;

        if (optional_capture_spanning(held, at.body, .{ .first = at.index, .last = last })) |cap| {
            return scoped_capture_push(held, at.function.view, &cap, resolved, queue);
        }
    }

    if (slice_element(resolved) != null) {
        if (loop_capture_spanning(held, at.body, .{ .first = at.index, .last = last })) |captured| {
            const own: paired_lengths.Object = .{ .first = at.index, .last = last };
            if (paired_lengths.unproven(held.context, at.body, own)) {
                return .refused;
            }

            return scoped_capture_push(held, at.function.view, &captured, resolved, queue);
        }
    }

    if (resolved.len > 0) {
        if (union_switch_captures(
            held,
            at.function.view,
            .{ .first = at.index, .last = last },
            resolved,
        )) |found| {
            if (found.overflow) return .refused;

            for (0..found.count) |position| {
                const capture = found.captures[position];
                const capture_bound: Bound = if (capture.payload.len > 0)
                    .{
                        .judging = element_judging(held, at.function.view, capture.payload),
                        .typed = capture.payload,
                    }
                else
                    unresolved_bound();

                const pushed = queue.push(&.{
                    .bound = capture_bound,
                    .capture_end = found.arms[position].span().end(),
                    .name = capture.name,
                    .start = capture.body_start,
                });

                if (!pushed) return .refused;
            }

            return .accepted;
        }
    }

    return .undecided;
}

fn scoped_capture_push(
    held: *const Held,
    function: View,
    captured: *const ScopedCapture,
    outer_typed: []const u8,
    queue: *PendingQueue,
) Decision {
    assert(function.span().end() <= held.source.len);
    assert(captured.name.len > 0);
    assert(captured.body_start < captured.end);
    assert(outer_typed.len > 0);

    if (std.mem.eql(u8, captured.name, "_")) return .accepted;

    const payload = stripped_payload(outer_typed);
    if (payload_exempt(held, function, payload)) return .accepted;

    var bound = payload_bound(held, function, outer_typed);

    bound.pointer = captured.pointer;

    const pushed = queue.push(&.{
        .bound = bound,
        .capture_end = captured.end,
        .name = captured.name,
        .start = captured.body_start,
    });

    return if (pushed) .accepted else .refused;
}

fn optional_opened(held: *const Held, last: u32) bool {
    const tokens = held.code_tokens;

    assert(last < tokens.len);
    assert(tokens[last].end() <= held.source.len);

    const after = token_after(held, tokens[last].end());

    return scan.word_in(&.{ ".", ".?", orelse_word }, after);
}

fn optional_forced_at(held: *const Held, index: u32) bool {
    const tokens = held.code_tokens;

    assert(index < tokens.len);

    if (index + 1 >= tokens.len) return false;

    const first = held.text_of(tokens[index + 1]);
    if (std.mem.eql(u8, first, ".?")) return true;
    if (index + 2 >= tokens.len) return false;

    const second = held.text_of(tokens[index + 2]);
    if (std.mem.eql(u8, first, orelse_word)) return std.mem.eql(u8, second, "unreachable");
    return false;
}

fn optional_capture_spanning(
    held: *const Held,
    body: View,
    options: struct { first: u32, last: u32 },
) ?ScopedCapture {
    const tokens = held.code_tokens;

    assert(options.first <= options.last);
    assert(options.last < tokens.len);
    assert(body.span().end() <= held.source.len);

    if (options.first < 2) return null;
    if (options.last + 5 >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[options.first - 1]), "(")) return null;
    if (!scan.word_in(&.{ "if", "while" }, held.text_of(tokens[options.first - 2]))) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[options.last + 1]), ")")) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[options.last + 2]), "|")) return null;

    var name_at = options.last + 3;
    const pointer = std.mem.eql(u8, held.text_of(tokens[name_at]), "*");

    if (pointer) name_at += 1;
    if (name_at + 2 >= tokens.len) return null;
    if (tokens[name_at].kind != .identifier) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[name_at + 1]), "|")) return null;

    const end = enclosing_construct_end(held, body, tokens[options.first].offset, false);
    const start = tokens[name_at + 2].offset;
    if (start >= end) return null;

    return .{
        .body_start = start,
        .end = end,
        .name = held.text_of(tokens[name_at]),
        .pointer = pointer,
    };
}

fn loop_capture_spanning(
    held: *const Held,
    body: View,
    options: struct { first: u32, last: u32 },
) ?ScopedCapture {
    const tokens = held.code_tokens;

    assert(options.first <= options.last);
    assert(options.last < tokens.len);
    assert(body.span().end() <= held.source.len);

    var cursor = options.first;
    var subject: u32 = 0;

    for (0..if_scan_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;

        const text = held.text_of(tokens[cursor]);

        if (std.mem.eql(u8, text, ",")) {
            subject += 1;

            continue;
        }

        if (std.mem.eql(u8, text, "(")) break;
        if (cursor + 1 == options.first) return null;
        if (scan.word_in(&.{ ")", ";", "{", "}" }, text)) return null;
    } else return null;

    if (cursor == 0) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[cursor - 1]), "for")) return null;

    return loop_capture_found(held, body, .{ .last = options.last, .subject = subject });
}

fn loop_capture_found(
    held: *const Held,
    body: View,
    options: struct { last: u32, subject: u32 },
) ?ScopedCapture {
    const tokens = held.code_tokens;

    assert(options.last < tokens.len);
    assert(options.subject < if_scan_max);
    assert(body.span().end() <= held.source.len);

    const after = options.last + 1;
    if (after >= tokens.len) return null;
    if (!scan.word_in(&.{ ",", ")" }, held.text_of(tokens[after]))) return null;

    var cursor = after;

    for (0..if_scan_max) |_| {
        if (cursor >= tokens.len) return null;
        if (std.mem.eql(u8, held.text_of(tokens[cursor]), ")")) break;

        cursor += 1;
    } else return null;

    if (cursor + 2 >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[cursor + 1]), "|")) return null;

    var captured: u32 = 0;
    var name: ?[]const u8 = null;
    var pointer = false;

    for (tokens[cursor + 2 ..], cursor + 2..) |token, position| {
        const spelled = held.text_of(token);

        if (std.mem.eql(u8, spelled, "|")) {
            if (position + 1 >= tokens.len) return null;

            const chosen = name orelse return null;
            const end = enclosing_construct_end(held, body, tokens[options.last].offset, true);
            const start = tokens[position + 1].offset;
            if (start >= end) return null;

            return .{ .body_start = start, .end = end, .name = chosen, .pointer = pointer };
        }

        if (std.mem.eql(u8, spelled, ",")) {
            captured += 1;

            continue;
        }

        if (captured != options.subject) continue;

        if (std.mem.eql(u8, spelled, "*")) {
            pointer = true;

            continue;
        }

        if (token.kind != .identifier) return null;
        if (name == null) name = spelled;
    }

    return null;
}

fn enclosing_construct_end(held: *const Held, body: View, offset: u32, loop_only: bool) u32 {
    assert(offset < held.source.len);
    assert(body.span().end() <= held.source.len);

    const name = held.front.view_at(.name, offset) orelse return body.span().end();
    var node = name;

    for (0..held.front.node_count()) |_| {
        const above = node.parent() orelse return body.span().end();
        if (above.index() <= body.index()) return body.span().end();

        if (above.category() == .loop) return above.span().end();
        if (!loop_only) {
            if (above.category() == .branch) return above.span().end();
        }

        node = above;
    }

    return body.span().end();
}

fn union_switch_captures(
    held: *const Held,
    function: View,
    path: FieldPath,
    typed: []const u8,
) ?SwitchCaptures {
    const tokens = held.code_tokens;

    assert(function.span().end() <= held.source.len);
    assert(path.last < tokens.len);
    assert(typed.len > 0);

    const last = path.last;
    if (last + 1 >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[last + 1]), ")")) return null;

    const match = switch_of(held, tokens[path.first].offset) orelse return null;
    const container = union_container_of(held, function, typed, true) orelse return null;

    var found: SwitchCaptures = .{
        .arms = undefined,
        .captures = undefined,
        .count = 0,
        .overflow = false,
    };
    var arms = Arms.of(match);

    for (0..match.node_count()) |_| {
        const arm = arms.next() orelse break;
        const capture = arm_capture(
            held,
            &.{ .arm = arm, .container = container },
            typed,
        ) orelse continue;
        if (payload_exempt(held, function, capture.payload)) continue;

        if (found.count == switch_capture_max) {
            found.overflow = true;

            return found;
        }

        found.arms[found.count] = arm;
        found.captures[found.count] = capture;
        found.count += 1;
    }

    return found;
}

fn switch_of(held: *const Held, offset: u32) ?View {
    assert(offset < held.source.len);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);
    if (index < 2) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[index - 1]), "(")) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[index - 2]), "switch")) return null;

    const name = held.front.view_at(.name, offset) orelse return null;
    var node = name;

    for (0..held.front.node_count()) |_| {
        const above = node.parent() orelse return null;
        if (above.category() == .match) return above;

        node = above;
    }

    return null;
}

fn arm_capture(
    held: *const Held,
    options: *const struct { arm: View, container: View },
    subject_typed: []const u8,
) ?SwitchCapture {
    assert(options.arm.span().end() <= held.source.len);
    assert(options.container.span().end() <= held.source.len);
    assert(subject_typed.len > 0);

    const arm_held: unreachable_domains.Held = held.as_unreachable();
    const arrow = unreachable_domains.arm_arrow(&arm_held, options.arm) orelse return null;
    const tokens = held.code_tokens;
    if (arrow + 4 >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[arrow + 1]), "|")) return null;

    var name_at = arrow + 2;
    if (std.mem.eql(u8, held.text_of(tokens[name_at]), "*")) name_at += 1;
    if (name_at + 2 >= tokens.len) return null;
    if (tokens[name_at].kind != .identifier) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[name_at + 1]), "|")) return null;

    const name = held.text_of(tokens[name_at]);
    if (std.mem.eql(u8, name, "_")) return null;

    const body_start = tokens[name_at + 2].offset;
    if (body_start >= options.arm.span().end()) return null;

    const first = token_index_at(tokens, options.arm.span().offset);
    const payload = arm_payload(held, options.container, subject_typed, .{
        .arrow = arrow,
        .first = first,
    });

    return .{ .body_start = body_start, .name = name, .payload = payload };
}

fn arm_payload(
    held: *const Held,
    container: View,
    subject_typed: []const u8,
    range: struct { arrow: u32, first: u32 },
) []const u8 {
    assert(container.span().end() <= held.source.len);
    assert(subject_typed.len > 0);
    assert(range.first <= range.arrow);
    assert(range.arrow < held.code_tokens.len);

    const tokens = held.code_tokens;

    if (range.arrow == range.first + 1) {
        if (std.mem.eql(u8, held.text_of(tokens[range.first]), "else")) return subject_typed;
        return "";
    }

    if (range.arrow == range.first + 2) {
        if (std.mem.eql(u8, held.text_of(tokens[range.first]), "inline")) {
            if (std.mem.eql(u8, held.text_of(tokens[range.first + 1]), "else")) {
                return uniform_union_payload(held, container);
            }
        }
    }

    var cursor = range.first;
    var common: ?[]const u8 = null;

    for (0..if_scan_max) |_| {
        if (cursor >= range.arrow) break;
        if (std.mem.eql(u8, held.text_of(tokens[cursor]), ",")) {
            cursor += 1;

            continue;
        }

        if (cursor + 1 >= range.arrow) return "";
        if (!std.mem.eql(u8, held.text_of(tokens[cursor]), ".")) return "";
        if (tokens[cursor + 1].kind != .identifier) return "";

        const tag = held.text_of(tokens[cursor + 1]);
        const field_typed = member_field_type(held, container, tag) orelse return "";

        if (common) |held_common| {
            if (!std.mem.eql(u8, held_common, field_typed)) return "";
        } else {
            common = field_typed;
        }

        cursor += 2;
    }

    return common orelse "";
}

fn uniform_union_payload(held: *const Held, container: View) []const u8 {
    assert(container.span().end() <= held.source.len);

    var declarations = container.children_of(.declaration);
    var common: ?[]const u8 = null;

    for (0..declarations.remaining) |_| {
        const declaration = declarations.next() orelse break;
        const member = declaration.as_field() orelse continue;
        if (member.name_token() == null) continue;

        const typed_view = member.type_of() orelse return "";
        const field_typed = scan.trim_ascii(typed_view.text(held.source));
        if (field_typed.len == 0) return "";

        if (common) |held_common| {
            if (!std.mem.eql(u8, held_common, field_typed)) return "";
        } else {
            common = field_typed;
        }
    }

    return common orelse "";
}

fn arm_switch_block(held: *const Held, occurrence: *const Occurrence, value: Span) ?Span {
    assert(occurrence.body.span().end() <= held.source.len);
    assert(value.end() <= held.source.len);
    assert(value.length > 0);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, value.offset);
    if (first < 4) return null;
    if (!scan.word_in(&.{ ",", "}" }, token_after(held, value.end()))) return null;
    if (!opens_an_arm(held, first)) return null;

    const name = held.front.view_at(.name, tokens[occurrence.index].offset) orelse return null;
    var node = name;

    for (0..held.front.node_count()) |_| {
        const above = node.parent() orelse return null;
        if (above.index() <= occurrence.body.index()) return null;

        node = above;

        if (above.category() != .match) continue;

        const span = above.span();
        if (span.offset >= value.offset) continue;
        if (span.end() >= value.end()) return span;
    }

    return null;
}

fn opens_an_arm(held: *const Held, first: u32) bool {
    const tokens = held.code_tokens;

    assert(first > 0);
    assert(first < tokens.len);

    if (std.mem.eql(u8, held.text_of(tokens[first - 1]), "=>")) return true;
    if (!std.mem.eql(u8, held.text_of(tokens[first - 1]), "|")) return false;

    var open = first - 1;

    for (0..capture_scan_max) |_| {
        if (open == 0) return false;

        open -= 1;

        if (std.mem.eql(u8, held.text_of(tokens[open]), "|")) break;
    } else return false;

    if (open == 0) return false;
    return std.mem.eql(u8, held.text_of(tokens[open - 1]), "=>");
}

fn subject_of_switch(held: *const Held, offset: u32) bool {
    assert(offset <= held.source.len);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);
    if (index < 2) return false;

    const open = held.text_of(tokens[index - 1]);
    const keyword = held.text_of(tokens[index - 2]);

    return std.mem.eql(u8, open, "(") and std.mem.eql(u8, keyword, "switch");
}

fn destructured_of(held: *const Held, offset: u32) ?Use {
    assert(offset <= held.source.len);

    var destructured: Destructured = undefined;

    return switch (destructure_walked(held, offset, &destructured)) {
        .absent => null,
        .complete => .{ .destructured = offset },
        .overflowed => .refused,
    };
}

fn destructured_at(held: *const Held, offset: u32) Destructured {
    assert(offset <= held.source.len);

    var destructured: Destructured = undefined;
    const walked = destructure_walked(held, offset, &destructured);

    assert(walked == .complete);
    assert(destructured.count >= 2);

    return destructured;
}

fn destructure_walked(held: *const Held, offset: u32, destructured: *Destructured) Walked {
    assert(offset <= held.source.len);

    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);
    if (index < 2) return .absent;

    var reversed: [destructure_count_max][]const u8 = undefined;
    var count: u32 = 0;
    var cursor: u32 = index - 1;
    var ended = false;

    for (0..destructure_count_max) |_| {
        const element = destructure_element(held, cursor) orelse {
            return if (count == 0) .absent else .overflowed;
        };

        reversed[count] = element.name;
        count += 1;

        if (element.start == 0) {
            ended = true;

            break;
        }

        if (!std.mem.eql(u8, held.text_of(tokens[element.start - 1]), ",")) {
            ended = true;

            break;
        }

        cursor = element.start - 1;
    }

    if (!ended) return .overflowed;
    if (count < 2) return .absent;

    destructured.count = count;

    for (0..count) |position| destructured.names[position] = reversed[count - 1 - position];

    return .complete;
}

fn destructure_element(held: *const Held, end: u32) ?Element {
    const tokens = held.code_tokens;

    assert(end < tokens.len);

    const named = annotation_start(held, end) orelse end;
    if (named == 0) return null;

    const name = tokens[named - 1];
    if (name.kind != .identifier) return null;

    const text = held.text_of(name);

    if (named >= 2) {
        const start = named - 2;
        const keyword = held.text_of(tokens[start]);

        if (scan.word_in(&.{ "const", "var" }, keyword)) return .{ .name = text, .start = start };
    }

    if (named != end) return null;
    if (!std.mem.eql(u8, text, "_")) return null;
    return .{ .name = text, .start = end - 1 };
}

fn annotation_start(held: *const Held, end: u32) ?u32 {
    const tokens = held.code_tokens;

    assert(end < tokens.len);

    var cursor = end;
    var depth: u32 = 0;

    for (0..annotation_scan_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;

        const text = held.text_of(tokens[cursor]);

        if (scan.word_in(&.{ ")", "]", "}" }, text)) depth += 1;

        if (scan.word_in(&.{ "(", "[", "{" }, text)) {
            if (depth == 0) return null;

            depth -= 1;
        }

        if (depth > 0) continue;

        if (std.mem.eql(u8, text, ":")) {
            assert(cursor < end);

            return cursor;
        }

        if (scan.word_in(&.{ ",", ";", "=" }, text)) return null;
    }

    return null;
}

fn named_bound(
    held: *const Held,
    at: *const Settled,
    source: *const Bound,
    alias: *const Named,
) Bound {
    assert(alias.name.len > 0);
    assert(at.place.last >= at.index);

    if (annotated_bound(held, at, source, alias)) |annotated| return annotated;

    var bound = alias_bound(held, at, source);
    const typed = if (at.place.last == at.index) source.typed else at.place.typed;

    if (alias.derived) {
        if (typed.len == 0) return bound;

        bound = .{ .judging = element_judging(held, at.function.view, typed), .typed = typed };
        bound.judging.store_total = true;
        bound.capped = alias.capped;
    }

    const carried = alias.carried orelse return bound;

    if (bound.typed.len == 0) {
        if (carried.range == null) return bound;
        if (!integer_type(resolve_type(held, at.function.view, typed))) return bound;

        bound = .{ .judging = element_judging(held, at.function.view, typed), .typed = typed };
    }

    bound.carried = carried;

    return bound;
}

fn annotated_bound(
    held: *const Held,
    at: *const Settled,
    source: *const Bound,
    alias: *const Named,
) ?Bound {
    assert(alias.name.len > 0);
    assert(at.index < held.code_tokens.len);

    if (!declares_a_constant(held, alias.name)) return null;

    const typed = annotation_text(held, alias.name) orelse return null;
    const resolved = resolve_type(held, at.function.view, typed);
    if (!integer_type(resolved)) return null;

    var carried = alias.carried orelse whole: {
        if (at.place.last != at.index) return null;

        const written = resolve_type(held, at.function.view, source.typed);
        const range = integer_range(written) orelse return null;
        const sized = scan.word_in(&pointer_sized_types, written);

        break :whole Bounds{ .limit = null, .range = range, .sized = sized };
    };

    carried.limit = integer_limit(resolved, carried.sized);

    return .{
        .carried = carried,
        .judging = element_judging(held, at.function.view, typed),
        .typed = typed,
    };
}

fn annotation_text(held: *const Held, name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    assert(held.source.len > 0);

    const tokens = held.code_tokens;
    const offset = written_offset(held, name) orelse return null;
    const index = token_index_at(tokens, offset);
    if (index + 2 >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[index + 1]), ":")) return null;

    const start = tokens[index + 2].offset;

    for (tokens[index + 2 ..][0..@min(annotation_token_max, tokens.len - index - 2)]) |token| {
        const text = held.text_of(token);
        if (std.mem.eql(u8, text, ";")) return null;
        if (!std.mem.eql(u8, text, "=")) continue;

        const typed = scan.trim_ascii(held.source[start..token.offset]);

        return if (typed.len == 0) null else typed;
    }

    return null;
}

fn declares_a_constant(held: *const Held, name: []const u8) bool {
    assert(name.len > 0);
    assert(held.source.len > 0);

    const tokens = held.code_tokens;
    const offset = written_offset(held, name) orelse return false;
    const index = token_index_at(tokens, offset);
    if (index == 0) return false;
    if (index + 1 >= tokens.len) return false;
    if (!std.mem.eql(u8, held.text_of(tokens[index - 1]), "const")) return false;
    return scan.word_in(&.{ ":", "=" }, held.text_of(tokens[index + 1]));
}

fn alias_bound(held: *const Held, at: *const Settled, source: *const Bound) Bound {
    const tokens = held.code_tokens;

    assert(at.index < tokens.len);
    assert(source.typed.len <= held.source.len);

    const unresolved = unresolved_bound();
    const end = at.place.last;
    const before = if (at.index > 0) held.text_of(tokens[at.index - 1]) else "";
    const after = if (end + 1 < tokens.len) held.text_of(tokens[end + 1]) else "";

    if (end != at.index) {
        const typed = at.place.typed;
        if (typed.len == 0) return unresolved;
        if (!std.mem.eql(u8, before, "=")) return unresolved;

        if (std.mem.eql(u8, after, ";")) {
            return .{ .judging = element_judging(held, at.function.view, typed), .typed = typed };
        }

        if (std.mem.eql(u8, after, orelse_word)) {
            if (std.mem.startsWith(u8, typed, "?")) {
                return payload_bound(held, at.function.view, typed);
            }
        }

        if (scan.word_in(&.{ "%", "/" }, after)) {
            if (narrow_integer_type(resolve_type(held, at.function.view, typed))) {
                return .{
                    .judging = element_judging(held, at.function.view, typed),
                    .typed = typed,
                };
            }
        }

        return unresolved;
    }

    if (std.mem.eql(u8, after, orelse_word)) {
        if (std.mem.startsWith(u8, source.typed, "?")) {
            return payload_bound(held, at.function.view, source.typed);
        }
    }

    if (std.mem.eql(u8, before, "=")) return source.*;
    if (std.mem.eql(u8, before, orelse_word)) return source.*;

    if (at.index >= 3) {
        if (std.mem.eql(u8, held.text_of(tokens[at.index - 3]), "break")) {
            if (std.mem.eql(u8, held.text_of(tokens[at.index - 2]), ":")) return source.*;
        }
    }

    return unresolved;
}

fn element_bound(held: *const Held, function: View, tuple: []const u8, position: u32) Bound {
    assert(function.span().end() <= held.source.len);
    assert(tuple.len <= held.source.len);
    assert(position < destructure_count_max);

    const unresolved = unresolved_bound();
    if (tuple.len == 0) return unresolved;

    const scope = struct_scope(held, function, tuple) orelse return unresolved;
    const typed = tuple_field_type(held.source, scope, position) orelse return unresolved;

    return .{ .judging = element_judging(held, function, typed), .typed = typed };
}

pub fn tuple_field_type(source: []const u8, scope: View, position: u32) ?[]const u8 {
    assert(scope.span().end() <= source.len);
    assert(position < destructure_count_max);

    var declarations = scope.children_of(.declaration);
    var seen: u32 = 0;

    for (0..declarations.remaining) |_| {
        const node = declarations.next() orelse break;
        const field = node.as_field() orelse continue;
        if (field.name_token() != null) return null;

        if (seen == position) {
            const typed = field.type_of() orelse return null;
            const text = scan.trim_ascii(typed.text(source));

            return if (text.len == 0) null else text;
        }

        seen += 1;
    }

    return null;
}

fn format_passed_total(held: *const Held, body: View, value: Span) bool {
    assert(value.end() <= held.source.len);
    assert(body.span().end() <= held.source.len);

    const before = token_before(held, value.offset);
    const after = token_after(held, value.end());
    const concat = std.mem.eql(u8, before, "++") or std.mem.eql(u8, after, "++");

    if (concat) {
        if (concat_format_total(held, body, value)) return true;
    }

    return format_tuple_member(held, body, value);
}

fn concat_format_total(held: *const Held, body: View, value: Span) bool {
    assert(value.end() <= held.source.len);
    assert(body.span().end() <= held.source.len);

    const holding = call_argument_covering(held, body, value, false) orelse return false;
    if (holding.position == 0) return false;
    if (!format_argument_valid(held, body, holding)) return false;
    return formats_a_tuple(held, body, holding);
}

fn format_tuple_member(held: *const Held, body: View, value: Span) bool {
    assert(value.end() <= held.source.len);
    assert(body.span().end() <= held.source.len);

    if (!scan.word_in(&.{ "{", ",", "=" }, token_before(held, value.offset))) return false;
    if (!scan.word_in(&.{ "}", "," }, token_after(held, value.end()))) return false;

    const holding = call_argument_covering(held, body, value, true) orelse return false;
    if (holding.position == 0) return false;
    if (!format_argument_valid(held, body, holding)) return false;

    return formats_a_tuple(held, body, holding);
}

fn format_argument_valid(held: *const Held, body: View, holding: Holding) bool {
    assert(holding.position > 0);
    assert(body.span().end() <= held.source.len);

    var arguments = holding.call.arguments();
    var format: ?View = null;

    for (0..holding.position) |_| format = arguments.next();

    const view = format orelse return false;
    const spelled = scan.trim_ascii(view.text(held.source));
    if (spelled.len == 0) return false;
    if (spelled[0] == '"') return true;

    const tokens = tokens_within(held, view.span());
    if (tokens.len == 0) return false;

    for (tokens) |token| {
        if (token.kind == .string) return true;
    }

    if (tokens.len != 1) return false;
    if (tokens[0].kind != .identifier) return false;

    const at = token_index_at(held.code_tokens, tokens[0].offset);
    const raw = identifier_type(held, body, at) orelse return false;

    return std.mem.eql(u8, raw, "[]const u8");
}

pub fn is_print_call_local(context: *const Context, call: View.Call, callee: []const u8) bool {
    const held = unreachable_domains.Held.local_of(context);

    assert(callee.len > 0);
    assert(call.view.span().end() <= held.source.len);

    return is_print_call(&held, call, callee);
}

fn is_print_call(
    held: *const unreachable_domains.Held,
    call: View.Call,
    callee: []const u8,
) bool {
    assert(callee.len > 0);
    assert(call.view.span().end() <= held.source.len);

    if (names_a_print(callee)) return true;
    if (unreachable_domains.is_std_log_call(held, call, callee)) return true;

    const resolved = unreachable_domains.resolve_std_call(held, call, callee) orelse return false;

    return names_a_print(resolved.slice());
}

fn formats_by_method(held: *const Held, body: View, holding: Holding) bool {
    assert(holding.position > 0);
    assert(body.span().end() <= held.source.len);

    const callee = callee_text(held, holding.call) orelse return false;
    const dot = std.mem.findScalar(u8, callee, '.') orelse return false;
    const method = callee[dot + 1 ..];
    if (dot == 0) return false;
    if (method.len == 0) return false;

    const owner = body.parent() orelse return false;
    const start = token_index_at(held.code_tokens, holding.call.view.span().offset);
    const typed = identifier_type(held, body, start) orelse return false;
    const stripped = type_stripped(typed);
    if (stripped.len == 0) return false;

    const container = struct_scope(held, owner, stripped) orelse return false;
    const node = member_function(held, container, method) orelse return false;
    const function = node.as_function() orelse return false;

    return forwards_a_format(held, function, holding.position + 1);
}

pub fn names_a_print(callee: []const u8) bool {
    assert(callee.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalarLast(u8, callee, '.') orelse return false;

    return scan.word_in(&print_methods, callee[dot + 1 ..]);
}

fn formats_a_tuple(held: *const Held, body: View, holding: Holding) bool {
    assert(holding.position > 0);
    assert(body.span().end() <= held.source.len);

    const callee = callee_text(held, holding.call) orelse return false;
    const target = held.as_unreachable();
    if (is_print_call(&target, holding.call, callee)) return true;

    for (&[_][]const u8{ "std.debug.panic", "std.process.fatal" }) |stopping| {
        if (std_call_is(&target, holding.call, &.{ .target = stopping, .written = callee })) {
            return true;
        }
    }

    if (std.mem.findScalar(u8, callee, '.') != null) return formats_by_method(held, body, holding);

    const scope = declaring_scope(held, body, callee) orelse return false;
    const node = member_function(held, scope, callee) orelse return false;
    const function = node.as_function() orelse return false;

    return forwards_a_format(held, function, holding.position);
}

fn forwards_a_format(held: *const Held, function: Function, position: u32) bool {
    assert(position > 0);
    assert(function.view.span().end() <= held.source.len);

    const format = parameter_at(function, position - 1) orelse return false;
    const arguments = parameter_at(function, position) orelse return false;
    const format_type = format.type_span orelse return false;
    const arguments_type = arguments.type_span orelse return false;
    const name = format.name orelse return false;

    if (!std.mem.eql(u8, scan.trim_ascii(held.span_text(arguments_type)), "anytype")) return false;
    if (!std.mem.eql(u8, scan.trim_ascii(held.span_text(format_type)), "[]const u8")) return false;
    return std.mem.eql(u8, token_before(held, held.front.tokens()[name].offset), comptime_word);
}

fn results_import(held: *const Held, tokens: []const Token) bool {
    assert(tokens.len > 0);

    for (tokens, 0..) |token, index| {
        const text = held.text_of(token);
        const result = result_after(held, tokens, @intCast(index), text) orelse continue;
        if (result >= tokens.len) return false;

        const opening = held.text_of(tokens[result]);

        if (std.mem.eql(u8, opening, import_word)) continue;
        if (std.mem.eql(u8, opening, compile_error_word)) continue;
        if (std.mem.eql(u8, opening, "if")) continue;
        if (std.mem.eql(u8, opening, "switch")) continue;
        return false;
    }

    return true;
}

fn result_after(held: *const Held, tokens: []const Token, index: u32, text: []const u8) ?u32 {
    assert(index < tokens.len);
    assert(text.len > 0);

    const result: ?u32 = if (std.mem.eql(u8, text, "=>"))
        index + 1
    else if (std.mem.eql(u8, text, "else"))
        else_result(held, tokens, index)
    else if (std.mem.eql(u8, text, "if"))
        condition_result(held, tokens, index)
    else
        null;

    if (result) |position| assert(position > index);

    return result;
}

fn else_result(held: *const Held, tokens: []const Token, index: u32) ?u32 {
    assert(index < tokens.len);
    assert(std.mem.eql(u8, held.text_of(tokens[index]), "else"));

    const next = index + 1;

    if (next < tokens.len) {
        if (std.mem.eql(u8, held.text_of(tokens[next]), "=>")) return null;
    }

    assert(next > index);

    return next;
}

fn condition_result(held: *const Held, tokens: []const Token, index: u32) u32 {
    assert(index < tokens.len);
    assert(std.mem.eql(u8, held.text_of(tokens[index]), "if"));

    const found = group_close(held, tokens, index + 1);
    const result: u32 = if (found) |close| close + 1 else @intCast(tokens.len);

    assert(result > index);

    return result;
}

fn group_close(held: *const Held, tokens: []const Token, open: u32) ?u32 {
    if (open >= tokens.len) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[open]), "(")) return null;

    var depth: u32 = 0;

    for (tokens[open..], open..) |token, index| {
        const text = held.text_of(token);

        if (std.mem.eql(u8, text, "(")) depth += 1;

        if (std.mem.eql(u8, text, ")")) {
            depth -= 1;

            if (depth == 0) {
                const close: u32 = @intCast(index);

                assert(close > open);

                return close;
            }
        }
    }

    return null;
}

fn branch_item(
    held: *const Held,
    tokens: []const Token,
    rest: []const u8,
    item: *const Item,
) ?Item {
    assert(tokens.len > 0);
    assert(std.mem.eql(u8, held.text_of(tokens[0]), import_word));
    assert(rest.len < name_bytes_max);

    if (tokens.len < 4) return null;
    if (!std.mem.eql(u8, held.text_of(tokens[1]), "(")) return null;
    if (tokens[2].kind != .string) return null;

    const quoted = held.text_of(tokens[2]);
    if (quoted.len < 3) return null;

    const specifier = quoted[1 .. quoted.len - 1];
    const suffix = suffix_after(held, tokens[3..]);

    const branch: Item = .{
        .depth = item.depth,
        .forced = .empty,
        .from = PathText.from(held.path) orelse return null,
        .method = item.method,
        .path = NameText.joined(&.{ .head = suffix, .tail = rest }) orelse return null,
        .position = item.position,
        .scope = root_node,
        .specifier = PathText.from(specifier) orelse return null,
    };

    if (branch.path.length == 0) return null;

    return branch;
}

fn suffix_after(held: *const Held, tokens: []const Token) []const u8 {
    assert(tokens.len <= held.code_tokens.len);

    if (tokens.len < 3) return "";
    if (!std.mem.eql(u8, held.text_of(tokens[0]), ")")) return "";
    if (!std.mem.eql(u8, held.text_of(tokens[1]), ".")) return "";

    const start = tokens[2].offset;
    var end = tokens[2].end();

    for (tokens[2..], 2..) |token, index| {
        if (index % 2 == 0) {
            if (token.kind != .identifier) break;

            end = token.end();
        } else {
            if (!std.mem.eql(u8, held.text_of(token), ".")) break;
        }
    }

    assert(start <= end);

    return held.source[start..end];
}

fn import_specifier(spelled: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, spelled, import_word ++ "(")) return null;

    const inner = scan.trim_ascii(spelled[import_word.len + 1 ..]);
    if (inner.len < 2) return null;
    if (inner[0] != '"') return null;

    const closing = std.mem.findScalarPos(u8, inner, 1, '"') orelse return null;
    if (closing == 1) return null;

    assert(closing < inner.len);

    return inner[1..closing];
}

fn import_suffix(spelled: []const u8) []const u8 {
    assert(std.mem.startsWith(u8, spelled, import_word));

    const close = std.mem.findScalar(u8, spelled, ')') orelse return "";
    const after = spelled[close + 1 ..];

    if (std.mem.startsWith(u8, after, ".")) return after[1..];
    return "";
}

fn type_call(spelled: []const u8) ?[]const u8 {
    assert(spelled.len > 0);

    if (!std.mem.endsWith(u8, spelled, ")")) return null;

    const open = std.mem.findScalar(u8, spelled, '(') orelse return null;
    const callee = scan.trim_ascii(spelled[0..open]);
    if (callee.len == 0) return null;
    if (callee[0] == '@') return null;
    if (!is_name_path(callee)) return null;

    return callee;
}

fn called(
    cursor: *Cursor,
    options: *const struct { callee: []const u8, spelled: []const u8 },
) Step {
    assert(options.callee.len > 0);
    assert(options.callee.len < options.spelled.len);
    assert(cursor.path.length > 0);

    if (cursor.calling) return refused_step;

    cursor.applied = applied_of(&cursor.held, options.spelled);
    cursor.pending = NameText.from(cursor.path.rest()) orelse return refused_step;
    cursor.path = NameText.from(options.callee) orelse return refused_step;
    cursor.calling = true;
    cursor.lexical = true;

    return .advance;
}

fn optional_of_no_value(typed: []const u8) bool {
    assert(typed.len > 0);

    if (typed[0] != '?') return false;

    const payload = scan.trim_ascii(typed[1..]);

    return payload.len == 0 or std.mem.findScalar(u8, payload, '?') != null;
}

fn renamed(cursor: *Cursor, options: *const struct { head: []const u8, tail: []const u8 }) Step {
    assert(options.head.len > 0);
    assert(cursor.path.length > 0);

    cursor.path = NameText.joined(&.{ .head = options.head, .tail = options.tail }) orelse
        return refused_step;
    cursor.lexical = true;

    return .advance;
}

fn applied_directly(cursor: *Cursor, callee: []const u8) Step {
    assert(callee.len > 0);
    assert(cursor.path.length > callee.len);

    if (cursor.calling) return refused_step;

    const factory = NameText.from(callee) orelse return refused_step;
    const pending = NameText.from(cursor.path.rest()) orelse return refused_step;

    cursor.applied = "";
    cursor.calling = true;
    cursor.lexical = true;
    cursor.path = factory;
    cursor.pending = pending;

    return .advance;
}

fn result_settled(
    cursor: *Cursor,
    options: *const struct { container: View, generic: View },
) Step {
    assert(options.generic.span().end() <= cursor.held.source.len);
    assert(options.container.span().end() <= cursor.held.source.len);

    const held = &cursor.held;
    const method = cursor.pending.slice();
    if (method.len == 0) return refused_step;
    if (std.mem.findScalar(u8, method, '.') != null) return refused_step;

    const node = member_function(held, options.container, method) orelse return refused_step;
    const function = node.as_function() orelse return refused_step;
    const factory = options.generic.as_function() orelse return refused_step;
    const returns = function.returns() orelse return refused_step;
    const result = scan.trim_ascii(returns.text(held.source));
    if (result.len == 0) return refused_step;
    if (declares(held, options.container, result)) return refused_step;

    const position = type_parameter_position(held, factory, result) orelse return refused_step;

    cursor.result = argument_at(cursor.applied, position) orelse return refused_step;

    return .{ .settled = true };
}

fn type_parameter_position(held: *const Held, function: Function, name: []const u8) ?u32 {
    assert(function.view.span().end() <= held.source.len);
    assert(name.len <= held.source.len);

    if (name.len == 0) return null;

    var parameters = function.parameters();

    for (0..parameter_count_max) |position| {
        const parameter = parameters.next() orelse return null;
        const named = parameter.name orelse continue;
        if (!std.mem.eql(u8, held.token_text(named), name)) continue;

        const span = parameter.type_span orelse return null;
        if (!std.mem.eql(u8, scan.trim_ascii(held.span_text(span)), type_word)) return null;

        assert(position < parameter_count_max);

        return @intCast(position);
    }

    return null;
}

fn applied_of(held: *const Held, spelled: []const u8) []const u8 {
    assert(spelled.len <= held.source.len);

    if (!held.local) return "";
    if (spelled.len < 2) return "";
    if (spelled[spelled.len - 1] != ')') return "";

    const open = std.mem.findScalar(u8, spelled, '(') orelse return "";

    assert(open < spelled.len - 1);

    return scan.trim_ascii(spelled[open + 1 .. spelled.len - 1]);
}

fn argument_at(applied: []const u8, position: u32) ?[]const u8 {
    assert(applied.len <= std.math.maxInt(u32));
    assert(position < parameter_count_max);

    var depth: u32 = 0;
    var seen: u32 = 0;
    var start: usize = 0;

    for (applied, 0..) |byte, index| {
        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ',' => {
                if (depth > 0) continue;
                if (seen == position) return named_argument(applied[start..index]);

                seen += 1;
                start = index + 1;
            },
            else => {},
        }
    }

    if (seen != position) return null;
    return named_argument(applied[start..]);
}

fn named_argument(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(text);
    if (!is_name_path(trimmed)) return null;

    assert(trimmed.len > 0);

    return trimmed;
}

fn entered(cursor: *Cursor, rest: []const u8) Step {
    assert(rest.len > 0);
    assert(cursor.path.length > 0);

    cursor.path = NameText.from(rest) orelse return refused_step;

    return .advance;
}

fn entered_generic(cursor: *Cursor, node: View) Step {
    assert(cursor.path.length > 0);
    assert(node.span().end() <= cursor.held.source.len);

    if (cursor.calling) return refused_step;

    cursor.scope = returned_container(&cursor.held, node) orelse return refused_step;
    cursor.path = NameText.from(cursor.path.rest()) orelse return refused_step;

    return .advance;
}

fn returned_container(held: *const Held, node: View) ?View {
    assert(node.span().end() <= held.source.len);

    const function = node.as_function() orelse return null;
    const body = function.body() orelse return null;
    var found: ?View = null;

    for (positions_before(held, .@"return", body, body.span().end())) |position| {
        const statement = held.front.view(position) orelse continue;
        if (!body.span().contains(statement.span().offset)) continue;

        if (found) |container| {
            if (container.span().contains(statement.span().offset)) continue;
            return null;
        }

        const value = statement.child_first() orelse return null;
        if (value.as_container() == null) return null;

        found = value;
    }

    return found;
}

fn token_after(held: *const Held, offset: u32) []const u8 {
    const tokens = held.code_tokens;
    const index = token_index_at(tokens, offset);

    assert(index <= tokens.len);

    if (index == tokens.len) return "";
    return held.text_of(tokens[index]);
}

test "a name path splits into its first segment and the rest" {
    const path = NameText.joined(&.{ .head = "platform.backend", .tail = "loop.post" }).?;

    try std.testing.expectEqualStrings("platform.backend.loop.post", path.slice());
    try std.testing.expectEqualStrings("platform", path.first());
    try std.testing.expectEqualStrings("backend.loop.post", path.rest());
    try std.testing.expectEqualStrings("Writer", type_stripped("*const Writer"));
    try std.testing.expectEqualStrings("Writer", type_stripped("?*Writer"));

    const long: [name_bytes_max]u8 = @splat('a');

    try std.testing.expect(NameText.joined(&.{ .head = &long, .tail = "b" }) == null);
}
