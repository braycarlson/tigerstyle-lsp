const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const stream = scylla.stream;
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Context = @import("../context.zig");
const Extent = @import("../name_uses.zig").Extent;
const Language = scylla.Language;
const Readers = @import("../assertion.zig").readers.Readers;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Token = scylla.Token;
const View = scylla.View;

const Faults = struct {
    above: bool,
    below: bool,
    inside: Inside,

    fn is_empty(faults: Faults) bool {
        if (faults.above) return false;
        if (faults.below) return false;
        return faults.inside == .none;
    }
};

const ForHeader = struct {
    bar_close: u32,
    bar_open: u32,
    close: u32,
    open: u32,
    tokens: []const Token,
};

const Inside = enum { none, separated, split, welded };

const InsideOptions = struct {
    deferred: u32,
    ends: u32,
    fenced: bool,
    position: u32,
    separated: bool,
};

const MatchOptions = struct {
    acquired: View,
    match: TargetMatch,
    statement: View,
};

const MethodCall = struct {
    method: u32,
    open: u32,
    receiver: []const u8,
};

const NamespaceStep = union(enum) {
    imported,
    none,
    root: Token,
};

const Pairing = struct {
    acquired: View,
    chain: u32,
    inside: Inside,
    opens: u32,
    standalone: bool,
    statement: View,
};

const Release = struct {
    after: Siblings,
    after_count: u32,
    position: u32,
    span: scylla.Span,
    statement: View,
};

const AssertionRole = enum { alone, reads, separates, unrelated };
const ReleaseWord = struct { lowercase: []const u8, titlecase: []const u8 };
const Siblings = [sibling_scan_max]?View;
const TargetMatch = enum { group, set_off };

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use newlines to **group resource allocation and deallocation**, i.e. " ++
                "before the resource allocation and after the corresponding `defer` statement, " ++
                "to make leaks easier to spot.\"",
        },
    },
    .code = "TS046",
    .default_on = false,
    .description = "An allocation and the defer that releases it sit together, set off by blank " ++
        "lines, so a missing defer is visible.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "allocation-grouping",
    .severity = .information,
    .summary = "Set a resource's allocation apart from the code around it",
    .url = "",
};

const allocator_accessors = [_][]const u8{ "allocator", "io", "threadSafeAllocator" };
const allocator_release_methods = [_][]const u8{ "destroy", "free" };

const atomic_orderings = [_][]const u8{
    "acq_rel",
    "acquire",
    "monotonic",
    "release",
    "seq_cst",
    "unordered",
};

const capability_names = [_][]const u8{ "alloc", "allocator", "arena", "gpa", "io" };
const capture_bar = "|";

const deallocation_call_names = [_][]const u8{
    "close",
    "deallocate",
    "deinit",
    "delete",
    "destroy",
    "dispose",
    "free",
    "munmap",
    "unmap",
};

const deallocation_call_prefixes = [_][]const u8{
    "close",
    "deinit",
    "destroy",
    "free",
};

const deallocation_call_suffixes = [_][]const u8{
    "_close",
    "_deinit",
    "_delete",
    "_destroy",
    "_free",
};

const dereference = ".*";
const discard_word = "_";
const else_word = "else";
const error_check_words = [_][]const u8{ "err", "error", "nil", "ok" };
const error_defer_word = "errdefer";
const fill_builtin_names = [_][]const u8{ "@memcpy", "@memset" };
const for_word = "for";
const go_load_word = "Load";
const handle_release_affixes = [_]ReleaseWord{
    .{ .lowercase = "close", .titlecase = "Close" },
    .{ .lowercase = "destroy", .titlecase = "Destroy" },
    .{ .lowercase = "free", .titlecase = "Free" },
    .{ .lowercase = "release", .titlecase = "Release" },
    .{ .lowercase = "unmap", .titlecase = "Unmap" },
    .{ .lowercase = "unref", .titlecase = "Unref" },
};

const handle_release_names = [_][]const u8{ "Release", "release", "unref" };
const import_builtin = "@import(";
const load_word = "load";
const optional_unwrap = "?";
const package_depth_max: u32 = 8;
const pointer_star = "*";

const read_only_method_names = [_][]const u8{
    "alive",
    "at",
    "back",
    "cap",
    "capacity",
    "closed",
    "cmp",
    "compare",
    "constSlice",
    "const_slice",
    "contains",
    "containsKey",
    "contains_key",
    "count",
    "done",
    "empty",
    "endsWith",
    "ends_with",
    "eof",
    "eql",
    "equal",
    "equals",
    "exists",
    "find",
    "first",
    "front",
    "full",
    "get",
    "has",
    "hash",
    "indexOf",
    "index_of",
    "items",
    "keys",
    "last",
    "lastIndexOf",
    "last_index_of",
    "len",
    "length",
    "null",
    "ok",
    "order",
    "peek",
    "peekFirst",
    "peekLast",
    "peek_first",
    "peek_last",
    "ptr",
    "ready",
    "size",
    "slice",
    "startsWith",
    "starts_with",
    "valid",
    "value",
    "values",
};

const read_only_method_prefixes = [_][]const u8{
    "can",
    "contains",
    "has",
    "is",
};

const read_only_method_suffixes = [_][]const u8{
    "_capacity",
    "_count",
    "_empty",
    "_len",
    "_length",
    "_size",
};

const release_call_names = [_][]const u8{
    "abandon",
    "abort",
    "cancel",
    "clear",
    "close",
    "deallocate",
    "deinit",
    "delete",
    "destroy",
    "detach",
    "dispose",
    "drop",
    "flush",
    "free",
    "pop",
    "release",
    "remove",
    "reset",
    "rollback",
    "shutdown",
    "unlock",
    "unmap",
};

const release_call_prefixes = [_][]const u8{
    "clear",
    "close",
    "deinit",
    "destroy",
    "free",
    "release",
    "remove",
    "unlock",
};

const release_words = [_]ReleaseWord{
    .{ .lowercase = "close", .titlecase = "Close" },
    .{ .lowercase = "deallocate", .titlecase = "Deallocate" },
    .{ .lowercase = "delete", .titlecase = "Delete" },
    .{ .lowercase = "destroy", .titlecase = "Destroy" },
    .{ .lowercase = "free", .titlecase = "Free" },
    .{ .lowercase = "release", .titlecase = "Release" },
    .{ .lowercase = "unlock", .titlecase = "Unlock" },
    .{ .lowercase = "unmap", .titlecase = "Unmap" },
};

const scoped_word = "scoped";
const sibling_scan_max: u32 = 16;
const state_question_prefixes = [_][]const u8{ "can", "count", "has", "is", "was" };
const storage_value = "undefined";
const status_check_token_min: u32 = 5;
const type_query_builtins = [_][]const u8{ "@TypeOf", "@alignOf", "@bitSizeOf", "@sizeOf" };
const zig_std_module = "std";

comptime {
    assert(sibling_scan_max > 1);
}

pub fn run(context: *const Context, sink: *Sink) void {
    const word = context.grammar.defer_word;
    if (word.len == 0) return;

    assert(word.len > 0);

    var readers: Readers = .empty;

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (!defers(&.{ .text = context.text(token), .word = word })) continue;

        const statement = owning_statement(context, token.offset) orelse continue;
        const end = deferred_end(context, index, statement) orelse continue;
        if (is_postcondition_defer(context, .{ .end = end, .index = index })) continue;

        const pairing = pairing_of(context, .{
            .index = index,
            .readers = &readers,
            .statement = statement,
        }) orelse continue;

        assert(end > index);
        assert(end <= context.tokens.len);

        const closes = context.line_of(context.tokens[end - 1].offset);
        const faults = faults_of(context, pairing, closes);

        if (faults.is_empty()) continue;

        report_faults(sink, token.span(), faults);
    }
}

fn report_faults(sink: *Sink, span: scylla.Span, faults: Faults) void {
    assert(!faults.is_empty());
    assert(span.length > 0);

    const sides = sides_message(faults);

    const inside: ?[]const u8 = switch (faults.inside) {
        .none => null,
        .separated => "other code separates the allocation from its defer",
        .split => "a blank line splits the allocation from its defer",
        .welded => "the multi-line allocation is not fenced from its defer by a blank line",
    };

    if (inside) |pair| {
        if (sides) |side| return sink.report_formatted(span, "{s}; {s}", .{ pair, side });
        return sink.report(span, pair);
    }

    sink.report(span, sides.?);
}

fn sides_message(faults: Faults) ?[]const u8 {
    if (faults.above) {
        if (faults.below) return "the allocation and its defer are not set off by blank lines";
        return "the allocation is not set off by a blank line above it";
    }

    if (faults.below) return "the defer is not set off by a blank line below it";
    return null;
}

fn defers(options: *const struct { text: []const u8, word: []const u8 }) bool {
    assert(options.word.len > 0);
    if (std.mem.eql(u8, options.text, options.word)) return true;
    return std.mem.eql(u8, options.text, error_defer_word);
}

fn deferred_end(context: *const Context, index: u32, statement: View) ?u32 {
    assert(index < context.tokens.len);
    assert(statement.span().contains(context.tokens[index].offset));

    const limit = statement.span().end();
    var cursor = index;

    for (index..context.tokens.len) |position| {
        const current: u32 = @intCast(position);
        const token = context.tokens[current];
        if (token.offset >= limit) break;

        if (token.kind == .block_start) {
            if (context.pairs.partner_of(current) == null) return null;
        }

        cursor = current + 1;
    }

    if (context.significant_from(limit)) |after| {
        if (context.tokens[after].is_punctuation(.semicolon)) {
            cursor = after + 1;
        }
    }

    assert(cursor > index);
    assert(cursor <= context.tokens.len);

    return cursor;
}

fn statement_end_line(context: *const Context, view: View) u32 {
    assert(view.span().end() <= context.source.len);
    assert(context.line_count() > 0);

    const span = view.span();
    var end_offset = @max(span.end() -| 1, span.offset);

    if (context.front.language == .zig) {
        if (context.significant_from(span.end())) |after| {
            if (context.tokens[after].is_punctuation(.semicolon)) {
                end_offset = context.tokens[after].offset;
            }
        }
    }

    return context.line_of(end_offset);
}

fn faults_of(context: *const Context, pairing: Pairing, closes: u32) Faults {
    assert(pairing.opens <= closes);
    assert(closes < context.line_count());

    if (pairing.standalone) {
        return .{
            .above = false,
            .below = !closes_a_group(context, closes + 1),
            .inside = .none,
        };
    }

    return .{
        .above = !set_off_above(context, pairing.opens),
        .below = !closes_a_group(context, closes + 1),
        .inside = pairing.inside,
    };
}

fn set_off_above(context: *const Context, opens: u32) bool {
    assert(opens < context.line_count());
    assert(context.line_count() > 0);

    const cursor = comment_top(context, opens);
    if (cursor == 0) return true;

    const above = cursor - 1;
    if (is_blank(context, above)) return true;
    return opens_a_group(context, above);
}

fn inside_of(context: *const Context, siblings: *const Siblings, options: InsideOptions) Inside {
    assert(options.ends < context.line_count());
    assert(options.deferred < context.line_count());

    if (options.separated) return .separated;

    const first = options.ends + 1;

    if (options.fenced) {
        if (first >= options.deferred) return .welded;
        if (!is_blank(context, first)) return .welded;
    }

    const start = if (options.fenced) first + 1 else first;
    if (start >= options.deferred) return .none;

    for (start..options.deferred) |line| {
        const current: u32 = @intCast(line);
        if (!is_blank(context, current)) continue;
        if (in_braced_guard(context, siblings, .{
            .line = current,
            .position = options.position,
        })) continue;

        return .split;
    }

    return .none;
}

fn in_braced_guard(
    context: *const Context,
    siblings: *const Siblings,
    options: struct { line: u32, position: u32 },
) bool {
    assert(options.line < context.line_count());
    assert(options.position < sibling_scan_max);

    for (options.position + 1..sibling_scan_max) |index| {
        const sibling = siblings[index] orelse continue;
        if (!is_braced_multiline_guard(context, sibling)) continue;

        const span = sibling.span();
        const first = context.line_of(span.offset);
        const last = context.line_of(@max(span.end() -| 1, span.offset));

        if (options.line >= first) {
            if (options.line <= last) return true;
        }

        const top = comment_top(context, first);

        if (options.line + 1 == top) {
            if (options.line == 0) return true;
            if (!is_blank(context, options.line - 1)) return true;
        }

        if (options.line == last + 1) {
            if (!is_blank(context, options.line + 1)) return true;
        }
    }

    return false;
}

fn is_braced_multiline_guard(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (view.category() != .branch) return false;
    if (single_line(context, view)) return false;

    const body = view.children().last() orelse return false;
    return body.category() == .block;
}

fn set_apart_above(context: *const Context, line: u32) bool {
    assert(line < context.line_count());
    assert(context.line_count() > 0);

    const cursor = comment_top(context, line);
    if (cursor == 0) return false;
    return is_blank(context, cursor - 1);
}

fn comment_top(context: *const Context, line: u32) u32 {
    assert(line < context.line_count());
    assert(context.line_count() > 0);

    var cursor = line;

    for (0..line) |_| {
        if (cursor == 0) break;
        if (!is_comment(context, cursor - 1)) break;

        cursor -= 1;
    }

    assert(cursor <= line);

    return cursor;
}

fn comment_bottom(context: *const Context, line: u32) u32 {
    const count = context.line_count();

    assert(line <= count);
    assert(count > 0);

    var cursor = line;

    for (line..count) |_| {
        if (!is_comment(context, cursor)) break;

        cursor += 1;
    }

    assert(cursor >= line);
    assert(cursor <= count);

    return cursor;
}

fn chain_opens(
    context: *const Context,
    siblings: *const Siblings,
    position: u32,
    statement: View,
) u32 {
    assert(position < sibling_scan_max);
    assert(statement.span().end() <= context.source.len);

    var opens = statement;
    var cursor: u32 = sibling_scan_max;

    for (0..sibling_scan_max) |_| {
        if (cursor <= position + 1) break;

        const earlier = siblings[cursor - 1] orelse break;
        if (!adjoins(context, .{ .earlier = earlier, .later = opens })) break;

        opens = earlier;
        cursor -= 1;
    }

    assert(opens.span().offset <= statement.span().offset);

    return context.line_of(opens.span().offset);
}

fn starts_a_defer(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    const word = leading_word(context.span_text(view.span()));

    return defers(&.{ .text = word, .word = context.grammar.defer_word });
}

fn opens_with_a_defer(context: *const Context, line: u32) bool {
    assert(line < context.line_count());

    const text = scan.trim_ascii(context.line_text(line));

    return defers(&.{ .text = leading_word(text), .word = context.grammar.defer_word });
}

fn group_releases_statement(
    context: *const Context,
    siblings: *const Siblings,
    readers: *Readers,
    options: *const struct { first: u32, position: u32, statement: View },
) bool {
    assert(options.first <= options.position);
    assert(options.position < sibling_scan_max);

    for (options.first..options.position + 1) |index| {
        const view = siblings[index] orelse continue;

        if (releases_view_by_statement(context, readers, &.{
            .acquired = view,
            .match = .group,
            .statement = options.statement,
        })) return true;
    }

    return false;
}

fn group_pairs_when_set_off(
    context: *const Context,
    siblings: *const Siblings,
    readers: *Readers,
    options: *const struct { first: u32, position: u32, statement: View },
) bool {
    assert(options.first <= options.position);
    assert(options.position < sibling_scan_max);

    const view_last = siblings[options.position].?;

    for (options.first..options.position) |index| {
        const view = siblings[index] orelse continue;

        if (declaration_filled_for_statement(context, readers, &.{
            .declaration = view,
            .filler = view_last,
            .statement = options.statement,
        })) return true;
    }

    return releases_view_by_statement(context, readers, &.{
        .acquired = view_last,
        .match = .set_off,
        .statement = options.statement,
    });
}

fn declaration_filled_for_statement(
    context: *const Context,
    readers: *Readers,
    options: *const struct { declaration: View, filler: View, statement: View },
) bool {
    assert(options.declaration.span().end() <= context.source.len);
    assert(options.filler.span().end() <= context.source.len);

    if (options.declaration.as_declaration()) |declaration| {
        if (declares_a_package(context, declaration)) return false;

        const named = declaration.name_token() orelse return false;
        const name = context.front_text(named);
        if (!statement_names_binding(context, options.statement, name)) return false;
        if (statement_fills_name(context, options.filler, name, readers)) return true;

        if (declaration.value()) |value| {
            if (moves_and_resets(context, &.{ .value = value, .view = options.filler })) {
                return true;
            }
        }

        return false;
    }

    if (!is_destructuring_declaration(options.declaration)) return false;

    var declarations = options.declaration.zig.children_of(.var_decl);

    for (0..declarations.remaining) |_| {
        const child = declarations.next() orelse break;
        const declaration = child.as_declaration() orelse continue;
        const named = declaration.name_token() orelse continue;
        const name = context.front_text(named);
        if (!statement_names_binding(context, options.statement, name)) continue;
        if (statement_fills_name(context, options.filler, name, readers)) return true;
    }

    return false;
}

fn releases_view_by_statement(
    context: *const Context,
    readers: *Readers,
    options: *const struct { acquired: View, match: TargetMatch, statement: View },
) bool {
    assert(options.acquired.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);

    if (guard_acquires_for_statement(context, readers, &.{
        .match = options.match,
        .statement = options.statement,
        .view = options.acquired,
    })) return true;

    if (declares_any_named_by(context, &.{
        .statement = options.statement,
        .view = options.acquired,
    })) return true;

    if (acquired_target_path(context, options.acquired)) |path| {
        if (statement_names_path(context, options.statement, path)) return true;

        if (options.match == .group) {
            if (statement_releases_target(context, options.statement, path)) return true;
        }
    }

    if (acquired_addresses_target(context, &.{
        .acquired = options.acquired,
        .match = options.match,
        .statement = options.statement,
    })) return true;

    if (call_passes_for_statement(context, readers, &.{
        .acquired = options.acquired,
        .match = options.match,
        .statement = options.statement,
    })) return true;

    return block_writes_for_statement(context, readers, &.{
        .acquired = options.acquired,
        .match = options.match,
        .statement = options.statement,
    });
}

fn releases_the_view(
    context: *const Context,
    siblings: *const Siblings,
    readers: *Readers,
    options: *const struct { acquired: View, release: Release },
) bool {
    assert(options.acquired.span().end() <= context.source.len);
    assert(options.release.position <= sibling_scan_max);

    if (releases_view_by_statement(context, readers, &.{
        .acquired = options.acquired,
        .match = .group,
        .statement = options.release.statement,
    })) return true;

    for (options.release.position..sibling_scan_max) |index| {
        const sibling = siblings[index] orelse continue;
        if (!starts_a_defer(context, sibling)) continue;

        if (releases_view_by_statement(context, readers, &.{
            .acquired = options.acquired,
            .match = .group,
            .statement = sibling,
        })) return true;
    }

    for (0..options.release.after_count) |index| {
        const sibling = options.release.after[index] orelse continue;

        if (releases_view_by_statement(context, readers, &.{
            .acquired = options.acquired,
            .match = .group,
            .statement = sibling,
        })) return true;
    }

    return false;
}

fn acquired_addresses_target(
    context: *const Context,
    options: *const struct { acquired: View, match: TargetMatch, statement: View },
) bool {
    assert(options.acquired.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);

    const tokens = context.tokens_in(options.acquired.span());

    for (tokens, 0..) |token, position| {
        if (!token.is_punctuation(.ampersand)) continue;

        const path = address_path_after(context, tokens, @intCast(position)) orelse continue;

        if (statement_matches_target(context, &.{
            .match = options.match,
            .statement = options.statement,
            .target = path,
        })) return true;
    }

    return false;
}

fn acquired_target_path(context: *const Context, view: View) ?[]const u8 {
    assert(view.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (is_declaration(view)) return null;
    if (starts_a_defer(context, view)) return released_receiver_path(context, view);

    const tokens = context.tokens_in(view.span());
    const start = leading_start(context, tokens);
    if (start >= tokens.len) return null;
    if (tokens[start].kind != .identifier) return null;
    if (names_a_package(context, tokens[start])) return null;

    return target_path(context, tokens, start);
}

fn declares_any_named_by(
    context: *const Context,
    options: *const struct { statement: View, view: View },
) bool {
    assert(options.view.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);

    if (options.view.as_declaration()) |declaration| {
        if (declares_a_package(context, declaration)) return false;

        const named = declaration.name_token() orelse return false;
        return statement_names_binding(context, options.statement, context.front_text(named));
    }

    if (!is_destructuring_declaration(options.view)) return false;

    var declarations = options.view.zig.children_of(.var_decl);

    for (0..declarations.remaining) |_| {
        const child = declarations.next() orelse break;
        const declaration = child.as_declaration() orelse continue;
        const named = declaration.name_token() orelse continue;

        if (statement_names_binding(context, options.statement, context.front_text(named))) {
            return true;
        }
    }

    return false;
}

fn statement_names_binding(context: *const Context, statement: View, name: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens_in(statement.span());
    var tuple_depth: u32 = 0;

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (update_tuple_depth(tokens, index, &tuple_depth)) continue;
        if (tuple_depth > 0) continue;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (member_dot_precedes(context, tokens, index)) continue;

        return true;
    }

    return false;
}

fn statement_names_path(context: *const Context, statement: View, prefix: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(prefix.len > 0);

    const tokens = context.tokens_in(statement.span());
    var tuple_depth: u32 = 0;

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (update_tuple_depth(tokens, index, &tuple_depth)) continue;
        if (tuple_depth > 0) continue;
        if (token.kind != .identifier) continue;
        if (member_dot_precedes(context, tokens, index)) continue;

        const candidate = target_path(context, tokens, index) orelse continue;
        if (extends_the_path(&.{ .path = candidate, .prefix = prefix })) return true;
    }

    return false;
}

fn statement_matches_target(
    context: *const Context,
    options: *const struct { match: TargetMatch, statement: View, target: []const u8 },
) bool {
    assert(options.statement.span().end() <= context.source.len);
    assert(options.target.len > 0);

    return switch (options.match) {
        .group => statement_releases_target(context, options.statement, options.target),
        .set_off => statement_names_path(context, options.statement, options.target),
    };
}

fn is_declaration(view: View) bool {
    assert(view.index() < view.node_count());
    assert(view.span().length <= std.math.maxInt(u32) - view.span().offset);

    if (view.as_declaration() != null) return true;
    return is_destructuring_declaration(view);
}

fn is_destructuring_declaration(view: View) bool {
    assert(view.index() < view.node_count());
    assert(view.span().length <= std.math.maxInt(u32) - view.span().offset);

    if (view != .zig) return false;
    if (view.zig.kind() != .assign_destructure) return false;
    return view.zig.child_first_of(.var_decl) != null;
}

fn binding_of_token(context: *const Context, token: Token) ?Binding {
    assert(token.end() <= context.source.len);
    assert(token.length > 0);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(token.span()) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| if (index < bindings.count()) bindings.at(index) else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn declares_a_package(context: *const Context, declaration: View.Declaration) bool {
    assert(declaration.view.span().end() <= context.source.len);
    assert(declaration.view.index() < context.front.node_count());

    if (!declaration.is_constant()) return false;

    return switch (namespace_step(context, declaration)) {
        .imported => true,
        .none => false,
        .root => |root| names_a_package(context, root),
    };
}

fn names_a_package(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);
    assert(token.length > 0);

    var current = token;

    for (0..package_depth_max) |_| {
        const name = context.text(current);

        const bound = binding_of_token(context, current) orelse {
            return context.front.language == .zig and std.mem.eql(u8, name, zig_std_module);
        };

        switch (bound.class) {
            .function, .import => return true,
            .constant => {},
            else => return false,
        }

        if (bound.node >= context.front.node_count()) return false;

        const declaration = context.view(bound.node).declaring_of().as_declaration() orelse {
            return false;
        };

        switch (namespace_step(context, declaration)) {
            .imported => return true,
            .none => return false,
            .root => |root| {
                if (root.offset == current.offset) return false;

                current = root;
            },
        }
    }

    return false;
}

fn namespace_step(context: *const Context, declaration: View.Declaration) NamespaceStep {
    assert(declaration.view.span().end() <= context.source.len);
    assert(declaration.view.index() < context.front.node_count());

    const value = declaration.value() orelse return .none;
    const text = value.text(context.source);

    if (std.mem.startsWith(u8, text, import_builtin)) return .imported;
    if (!is_namespace_path(context, value)) return .none;

    const tokens = context.tokens_in(value.span());
    if (tokens.len == 0) return .none;
    if (tokens[0].kind != .identifier) return .none;
    return .{ .root = tokens[0] };
}

fn is_namespace_path(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const tokens = context.tokens_in(value.span());
    if (tokens.len == 0) return false;
    if (tokens[0].kind != .identifier) return false;

    var expect_dot = true;
    var previous = tokens[0];

    for (tokens[1..]) |token| {
        if (!Token.is_significant(token.kind)) continue;

        if (expect_dot) {
            if (token.is_punctuation(.paren_open)) {
                return std.mem.eql(u8, context.text(previous), scoped_word);
            }

            if (!separates_a_member(context, token)) return false;

            expect_dot = false;
        } else {
            if (token.kind != .identifier) return false;

            previous = token;
            expect_dot = true;
        }
    }

    return expect_dot;
}

fn is_postcondition_defer(
    context: *const Context,
    options: struct { end: u32, index: u32 },
) bool {
    assert(options.index < context.tokens.len);
    assert(options.end <= context.tokens.len);

    if (context.front.language != .zig) return false;

    const tokens = context.tokens;
    var cursor = context.significant_after(options.index) orelse return false;
    if (cursor >= options.end) return false;

    if (std.mem.eql(u8, context.text(tokens[cursor]), capture_bar)) {
        cursor = skip_capture(context, .{ .bar = cursor, .end = options.end }) orelse return false;
    }

    for (0..package_depth_max) |_| {
        if (tokens[cursor].is_keyword(.assert)) break;
        if (tokens[cursor].kind != .identifier) return false;

        const dot = context.significant_after(cursor) orelse return false;
        if (dot >= options.end) return false;
        if (!separates_a_member(context, tokens[dot])) return false;

        const next = context.significant_after(dot) orelse return false;
        if (next >= options.end) return false;

        cursor = next;
    }

    if (!tokens[cursor].is_keyword(.assert)) return false;

    const open = context.significant_after(cursor) orelse return false;
    if (open >= options.end) return false;
    if (!tokens[open].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(open) orelse return false;
    if (close >= options.end) return false;

    if (context.significant_after(close)) |after| {
        if (after < options.end) {
            if (!tokens[after].is_punctuation(.semicolon)) return false;
        }
    }

    return !calls_a_release(context, .{ .end = close, .start = open + 1 });
}

fn skip_capture(context: *const Context, options: struct { bar: u32, end: u32 }) ?u32 {
    assert(options.bar < context.tokens.len);
    assert(options.end <= context.tokens.len);

    var cursor = context.significant_after(options.bar) orelse return null;

    for (0..package_depth_max) |_| {
        if (cursor >= options.end) return null;

        if (std.mem.eql(u8, context.text(context.tokens[cursor]), capture_bar)) {
            const after = context.significant_after(cursor) orelse return null;
            if (after >= options.end) return null;
            return after;
        }

        cursor = context.significant_after(cursor) orelse return null;
    }

    return null;
}

fn calls_a_release(context: *const Context, options: struct { end: u32, start: u32 }) bool {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    const tokens = context.tokens;

    for (options.start..options.end) |position| {
        const token = tokens[position];
        if (token.kind != .identifier) continue;

        const next = context.significant_after(@intCast(position)) orelse break;
        if (next >= options.end) break;
        if (!tokens[next].is_punctuation(.paren_open)) continue;

        const name = context.text(token);
        if (names_a_release(name)) return true;

        const first = context.significant_after(next) orelse break;
        if (first >= options.end) continue;
        if (tokens[first].is_punctuation(.paren_close)) continue;
        if (ends_with_a_release_word(name)) return true;
    }

    return false;
}

fn ends_with_a_release_word(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    for (state_question_prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return false;
    }

    if (names_a_deallocation(name)) return true;

    for (release_words) |words| {
        if (std.mem.endsWith(u8, name, words.lowercase)) return true;
        if (scan.find(&.{ .haystack = name, .needle = words.titlecase }) != null) return true;
    }

    return false;
}

fn names_a_release(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (scan.word_listed(&release_call_names, name)) return true;

    for (release_call_prefixes) |prefix| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        if (name.len == prefix.len) return true;

        const next = name[prefix.len];
        if (next == '_') return true;
        if (std.ascii.isUpper(next)) return true;
    }

    return false;
}

fn names_a_deallocation(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (matches_case_word_or_prefix(name, &.{
        .exact = &deallocation_call_names,
        .prefixes = &deallocation_call_prefixes,
    })) return true;

    for (deallocation_call_suffixes) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }

    return false;
}

fn names_an_allocator_release(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    return matches_case_word_or_prefix(name, &.{
        .exact = &allocator_release_methods,
        .prefixes = &allocator_release_methods,
    });
}

fn matches_case_word_or_prefix(
    name: []const u8,
    options: *const struct {
        exact: []const []const u8,
        prefixes: []const []const u8,
    },
) bool {
    assert(name.len > 0);
    assert(options.exact.len > 0);
    assert(options.prefixes.len > 0);

    for (options.exact) |word| {
        if (matches_lower_or_title(&.{ .lowercase = word, .text = name })) return true;
    }

    for (options.prefixes) |prefix| {
        if (name.len < prefix.len) continue;

        if (!matches_lower_or_title(&.{
            .lowercase = prefix,
            .text = name[0..prefix.len],
        })) continue;

        if (name.len == prefix.len) return true;

        const next = name[prefix.len];
        if (next == '_') return true;
        if (std.ascii.isUpper(next)) return true;
    }

    return false;
}

fn matches_lower_or_title(options: *const struct { lowercase: []const u8, text: []const u8 }) bool {
    assert(options.text.len > 0);
    assert(options.lowercase.len > 0);

    if (options.text.len != options.lowercase.len) return false;
    if (std.ascii.toLower(options.text[0]) != options.lowercase[0]) return false;
    return std.mem.eql(u8, options.text[1..], options.lowercase[1..]);
}

fn released_receiver_path(context: *const Context, released: View) ?[]const u8 {
    assert(released.span().end() <= context.source.len);
    assert(context.grammar.defer_word.len > 0);

    const tokens = context.tokens_in(released.span());
    if (tokens.len < 2) return null;

    if (!defers(&.{
        .text = context.text(tokens[0]),
        .word = context.grammar.defer_word,
    })) return null;

    const start = 1 + leading_start(context, tokens[1..]);
    if (start >= tokens.len) return null;
    if (tokens[start].kind != .identifier) return null;
    if (names_a_package(context, tokens[start])) return null;

    const last = dotted_path_end(context, tokens, start);
    if (last == start) return null;

    const limit: u32 = @intCast(tokens.len);

    const open = stream.significant_next(
        tokens,
        .{ .from = last + 1, .until = limit },
    ) orelse return null;

    if (!tokens[open].is_punctuation(.paren_open)) return null;
    if (is_allocator_call(context, tokens, last)) return null;

    const path = context.source[tokens[start].offset..tokens[last].end()];
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return null;

    return path[0..dot];
}

fn dotted_path_end(context: *const Context, tokens: []const Token, start: u32) u32 {
    assert(start < tokens.len);
    assert(tokens[start].kind == .identifier);

    const limit: u32 = @intCast(tokens.len);
    var last = start;

    for (0..tokens.len) |_| {
        const dot = stream.significant_next(
            tokens,
            .{ .from = last + 1, .until = limit },
        ) orelse break;

        if (!separates_a_member(context, tokens[dot])) break;

        const member = stream.significant_next(
            tokens,
            .{ .from = dot + 1, .until = limit },
        ) orelse break;

        if (tokens[member].kind != .identifier) break;

        last = member;
    }

    assert(last >= start);
    assert(last < tokens.len);

    return last;
}

fn released_path(context: *const Context, released: View) ?[]const u8 {
    assert(released.span().end() <= context.source.len);

    const tokens = context.tokens_in(released.span());
    if (tokens.len < 2) return null;

    if (!defers(&.{
        .text = context.text(tokens[0]),
        .word = context.grammar.defer_word,
    })) return null;

    const start = 1 + leading_start(context, tokens[1..]);

    assert(start >= 1);
    assert(start <= tokens.len);

    return target_path(context, tokens, start);
}

fn target_path(context: *const Context, tokens: []const scylla.Token, start: u32) ?[]const u8 {
    assert(tokens.len <= context.tokens.len);

    if (start >= tokens.len) return null;
    if (tokens[start].kind != .identifier) return null;

    var last = start;

    for (0..tokens.len) |_| {
        if (last + 1 >= tokens.len) break;

        if (std.mem.eql(u8, context.text(tokens[last + 1]), dereference)) {
            if (last + 3 >= tokens.len) break;
            if (!separates_a_member(context, tokens[last + 2])) break;
            if (tokens[last + 3].kind != .identifier) break;

            last += 3;

            continue;
        }

        if (last + 2 >= tokens.len) break;
        if (!separates_a_member(context, tokens[last + 1])) break;

        if (std.mem.eql(u8, context.text(tokens[last + 2]), optional_unwrap)) {
            if (last + 4 >= tokens.len) break;
            if (!separates_a_member(context, tokens[last + 3])) break;
            if (tokens[last + 4].kind != .identifier) break;

            last += 4;

            continue;
        }

        if (tokens[last + 2].kind != .identifier) break;

        last += 2;
    }

    assert(last >= start);
    assert(last < tokens.len);

    const path = context.source[tokens[start].offset..tokens[last].end()];
    if (last + 1 == tokens.len) return path;
    if (!tokens[last + 1].is_punctuation(.paren_open)) return path;
    if (names_a_package(context, tokens[start])) return null;

    const dot = std.mem.findScalarLast(u8, path, '.') orelse return null;
    const prefix = path[0..dot];

    if (std.mem.endsWith(u8, prefix, dereference)) return prefix[0 .. prefix.len - dereference.len];
    if (std.mem.endsWith(u8, prefix, ".?")) return prefix[0 .. prefix.len - 2];

    return prefix;
}

fn separates_a_member(context: *const Context, token: scylla.Token) bool {
    assert(token.end() <= context.source.len);

    if (!token.is_punctuation(.dot)) return false;
    return std.mem.eql(u8, context.text(token), ".");
}

fn extends_the_path(options: *const struct { path: []const u8, prefix: []const u8 }) bool {
    assert(options.prefix.len > 0);
    assert(options.path.len > 0);
    if (!std.mem.startsWith(u8, options.path, options.prefix)) return false;
    if (options.path.len == options.prefix.len) return true;
    return options.path[options.prefix.len] == '.';
}

fn leading_start(context: *const Context, tokens: []const scylla.Token) u32 {
    var start: u32 = 0;

    assert(tokens.len <= context.tokens.len);

    if (tokens.len > 1) {
        if (std.mem.eql(u8, context.text(tokens[0]), discard_word)) {
            if (tokens[1].is_punctuation(.assign)) start = 2;
        }
    }

    if (start < tokens.len) {
        if (tokens[start].is_keyword(.@"try")) start += 1;
    }

    assert(start <= tokens.len);

    return start;
}

fn pairing_of(
    context: *const Context,
    options: struct { index: u32, readers: *Readers, statement: View },
) ?Pairing {
    assert(options.index < context.tokens.len);
    assert(options.statement.span().end() <= context.source.len);

    const deferred = context.line_of(context.tokens[options.index].offset);
    const statement = options.statement;
    const parent = statement.parent() orelse return null;
    const siblings = siblings_before(statement);
    const position = acquisition_of(context, &siblings, statement, options.readers) orelse {
        return null;
    };

    const acquired = siblings[position].?;
    const release = release_of(context, &siblings, position, statement);
    const first = storage_of(context, &siblings, position, &release, options.readers);
    const chain = chain_opens(context, &siblings, position, statement);

    if (separated_pairing_of(context, &siblings, options.readers, &.{
        .chain = chain,
        .first = first,
        .parent = parent,
        .position = position,
        .statement = statement,
    })) |separated| return separated;

    const top = declarations_top(context, &siblings, first);
    const span = acquired.span();
    const ends = statement_end_line(context, acquired);

    const inside = inside_of(context, &siblings, .{
        .deferred = deferred,
        .ends = ends,
        .fenced = !single_line(context, acquired),
        .position = position,
        .separated = false,
    });

    const standalone = set_apart_above(context, chain) and
        !group_pairs_when_set_off(context, &siblings, options.readers, &.{
            .first = first,
            .position = position,
            .statement = statement,
        });

    const pairing: Pairing = .{
        .acquired = acquired,
        .chain = chain,
        .inside = inside,
        .opens = context.line_of(siblings[top].?.span().offset),
        .standalone = standalone,
        .statement = statement,
    };

    assert(pairing.opens <= ends);
    assert(span.offset < statement.span().offset);

    return pairing;
}

fn separated_pairing_of(
    context: *const Context,
    siblings: *const Siblings,
    readers: *Readers,
    options: *const struct {
        chain: u32,
        first: u32,
        parent: View,
        position: u32,
        statement: View,
    },
) ?Pairing {
    assert(options.first <= options.position);
    assert(options.position < sibling_scan_max);

    const releases = group_releases_statement(context, siblings, readers, &.{
        .first = options.first,
        .position = options.position,
        .statement = options.statement,
    });

    const separated = separated_declaration_of(context, &.{
        .acquired = siblings[options.first].?,
        .parent = options.parent,
        .statement = options.statement,
    }) orelse return null;

    if (releases) {
        if (!allocates_what_the_filler_fills(context, readers, &.{
            .declaration = separated,
            .filler = siblings[options.first].?,
            .statement = options.statement,
        })) return null;
    }

    return .{
        .acquired = separated,
        .chain = options.chain,
        .inside = .separated,
        .opens = declaration_run_start(context, &.{
            .parent = options.parent,
            .target = separated,
        }),
        .standalone = false,
        .statement = options.statement,
    };
}

fn allocates_what_the_filler_fills(
    context: *const Context,
    readers: *Readers,
    options: *const struct { declaration: View, filler: View, statement: View },
) bool {
    assert(options.filler.span().end() <= context.source.len);
    assert(options.declaration.span().end() <= options.filler.span().offset);

    if (context.front.language != .zig) return false;

    const declaration = options.declaration.as_declaration() orelse return false;
    const named = declaration.name_token() orelse return false;
    const name = context.front_text(named);
    const value = declaration.value() orelse return false;
    if (direct_call_of(context, value) == null) return false;
    if (!allocator_releases(context, options.statement, name)) return false;

    return statement_fills_name(context, options.filler, name, readers);
}

fn allocator_releases(context: *const Context, statement: View, name: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens_in(statement.span());

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);
        if (token.kind != .identifier) continue;
        if (!names_an_allocator_release(context.text(token))) continue;
        if (!dot_precedes(tokens, index)) continue;
        if (index + 1 >= tokens.len) return false;
        if (!tokens[index + 1].is_punctuation(.paren_open)) continue;

        const close = closing_paren_of(tokens, index + 1) orelse continue;
        if (close != index + 3) continue;
        if (std.mem.eql(u8, context.text(tokens[index + 2]), name)) return true;
    }

    return false;
}

fn separated_declaration_of(
    context: *const Context,
    options: *const struct { acquired: View, parent: View, statement: View },
) ?View {
    assert(options.acquired.span().end() <= options.statement.span().offset);
    assert(options.parent.span().contains(options.statement.span().offset));

    const found = released_declaration_before(context, .{
        .acquired = options.acquired,
        .parent = options.parent,
        .statement = options.statement,
    }) orelse return null;

    const name = released_declaration_name(context, &.{
        .statement = options.statement,
        .view = found,
    }) orelse return null;

    var reads = context.identifiers(
        name,
        .between(.{ .start = found.span().end(), .stop = options.statement.span().offset }),
    );

    for (0..context.tokens.len) |_| {
        const index = reads.next() orelse return found;
        const child = options.parent.child_covering(context.tokens[index].span()) orelse continue;
        if (!starts_a_defer(context, child)) continue;
        if (declaration_released_by(context, child, name)) return null;
        if (handle_released_by(context, child, name)) return null;
    }

    return found;
}

fn released_declaration_before(
    context: *const Context,
    options: struct { acquired: View, parent: View, statement: View },
) ?View {
    assert(options.parent.index() < options.acquired.index());
    assert(options.parent.index() < options.statement.index());

    const extent: Extent = .{
        .from = options.parent.span().offset,
        .until = options.acquired.span().offset,
    };

    assert(extent.from <= extent.until);
    assert(extent.until <= options.statement.span().offset);

    var latest: ?View = null;

    for (context.tokens_in(options.statement.span())) |token| {
        if (token.kind != .identifier) continue;

        const after = if (latest) |held| held.span().offset else null;
        const later = extent.clipped(.{ .after = after, .before = extent.until });
        var writes = context.uses().writes(context, context.text(token), later);

        for (0..writes.remaining()) |_| {
            const node = context.view(writes.next_last() orelse break);

            const view = declaring_child(&.{
                .node = node,
                .parent = options.parent,
            }) orelse continue;

            if (starts_a_defer(context, view)) continue;

            const name = released_declaration_name(context, &.{
                .statement = options.statement,
                .view = view,
            });

            if (name == null) continue;

            latest = view;

            break;
        }
    }

    return latest;
}

fn declaring_child(options: *const struct { node: View, parent: View }) ?View {
    assert(options.parent.index() < options.parent.node_count());
    assert(options.node.index() < options.node.node_count());

    const above = options.node.parent() orelse return null;
    if (above.index() == options.parent.index()) return options.node;
    if (!is_destructuring_declaration(above)) return null;

    const outer = above.parent() orelse return null;

    return if (outer.index() == options.parent.index()) above else null;
}

fn released_declaration_name(
    context: *const Context,
    options: *const struct { statement: View, view: View },
) ?[]const u8 {
    assert(options.view.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);

    if (options.view.as_declaration()) |declaration| {
        if (declares_a_package(context, declaration)) return null;

        const named = declaration.name_token() orelse return null;
        const name = context.front_text(named);

        if (declaration_released_by(context, options.statement, name)) return name;

        if (!releases_an_acquired_handle(
            context,
            declaration.value(),
            options.statement,
            name,
        )) return null;

        return name;
    }

    if (!is_destructuring_declaration(options.view)) return null;

    var declarations = options.view.zig.children_of(.var_decl);

    for (0..declarations.remaining) |_| {
        const child = declarations.next() orelse break;
        const declaration = child.as_declaration() orelse continue;
        const named = declaration.name_token() orelse continue;
        const name = context.front_text(named);

        if (declaration_released_by(context, options.statement, name)) return name;
    }

    return null;
}

fn declaration_run_start(
    context: *const Context,
    options: *const struct { parent: View, target: View },
) u32 {
    assert(options.parent.span().contains(options.target.span().offset));
    assert(options.target.span().end() <= context.source.len);

    if (!single_line_declaration(context, options.target)) {
        return context.line_of(options.target.span().offset);
    }

    const before = siblings_before(options.target);
    var current = options.target;
    var cursor: u32 = sibling_scan_max;

    for (0..sibling_scan_max) |_| {
        if (cursor == 0) break;

        const earlier = before[cursor - 1] orelse break;
        if (!adjoins(context, .{ .earlier = earlier, .later = current })) break;
        if (!single_line_declaration(context, earlier)) break;

        current = earlier;
        cursor -= 1;
    }

    assert(current.span().offset <= options.target.span().offset);

    return context.line_of(current.span().offset);
}

fn is_an_acquiring_call(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const call = direct_call_of(context, value) orelse return false;
    const named = call.name_token() orelse return false;
    const name = context.front_text(named);
    if (name[0] == '@') return false;
    return !scan.word_in(&allocator_accessors, name);
}

fn handle_released_by(context: *const Context, statement: View, name: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    if (scan.word_in(&capability_names, name)) return false;

    const tokens = context.tokens_in(statement.span());
    const limit: u32 = @intCast(tokens.len);

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);
        if (token.kind != .identifier) continue;

        const open = stream.significant_next(
            tokens,
            .{ .from = index + 1, .until = limit },
        ) orelse continue;

        if (!tokens[open].is_punctuation(.paren_open)) continue;
        if (!names_a_handle_release(context.text(token))) continue;

        const first = stream.significant_next(
            tokens,
            .{ .from = open + 1, .until = limit },
        ) orelse continue;

        if (tokens[first].is_punctuation(.paren_close)) {
            const root = receiver_root_before(context, tokens, index) orelse continue;
            if (std.mem.eql(u8, context.text(tokens[root]), name)) return true;

            continue;
        }

        if (!std.mem.eql(u8, context.text(tokens[first]), name)) continue;

        const after = stream.significant_next(
            tokens,
            .{ .from = first + 1, .until = limit },
        ) orelse continue;

        if (tokens[after].is_punctuation(.comma)) return true;
        if (tokens[after].is_punctuation(.paren_close)) return true;
    }

    return false;
}

fn names_a_handle_release(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (scan.word_in(&handle_release_names, name)) return true;

    for (handle_release_affixes) |words| {
        if (std.mem.endsWith(u8, name, words.titlecase)) return true;

        const at = scan.find(&.{ .haystack = name, .needle = words.lowercase }) orelse continue;
        const after = at + words.lowercase.len;
        const suffixed = at > 0 and after == name.len and name[at - 1] == '_';
        if (suffixed) return true;
        if (at > 0) continue;
        if (after == name.len) continue;
        if (name[after] == '_') return true;
        if (std.ascii.isUpper(name[after])) return true;
    }

    return std.mem.startsWith(u8, name, "Close");
}

fn declaration_released_by(context: *const Context, statement: View, name: []const u8) bool {
    assert(statement.span().end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens_in(statement.span());
    const limit: u32 = @intCast(tokens.len);
    var tuple_depth: u32 = 0;

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (update_tuple_depth(tokens, index, &tuple_depth)) continue;
        if (tuple_depth > 0) continue;
        if (token.kind != .identifier) continue;

        const open = stream.significant_next(
            tokens,
            .{ .from = index + 1, .until = limit },
        ) orelse continue;

        if (!tokens[open].is_punctuation(.paren_open)) continue;
        if (!names_a_deallocation(context.text(token))) continue;

        if (call_releases_name(context, tokens, &.{
            .method = index,
            .name = name,
            .open = open,
        })) return true;
    }

    return false;
}

fn update_tuple_depth(tokens: []const Token, position: u32, depth: *u32) bool {
    assert(position < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    const token = tokens[position];

    if (token.kind == .block_start) {
        if (depth.* > 0) {
            depth.* += 1;

            return true;
        }

        if (dot_precedes(tokens, position)) depth.* += 1;

        return true;
    }

    if (token.kind == .block_end) {
        depth.* -|= 1;

        return true;
    }

    return false;
}

fn call_releases_name(
    context: *const Context,
    tokens: []const Token,
    options: *const struct { method: u32, name: []const u8, open: u32 },
) bool {
    assert(options.method < options.open);
    assert(options.open < tokens.len);
    assert(options.name.len > 0);

    const close = closing_paren_of(tokens, options.open) orelse return false;

    if (!dot_precedes(tokens, options.method)) {
        return arguments_contain_name(context, tokens[options.open + 1 .. close], options.name);
    }

    if (is_allocator_call(context, tokens, options.method)) {
        return arguments_contain_name(context, tokens[options.open + 1 .. close], options.name);
    }

    const root = receiver_root_before(context, tokens, options.method) orelse return false;

    if (names_a_package(context, tokens[root])) {
        return arguments_contain_name(context, tokens[options.open + 1 .. close], options.name);
    }

    return std.mem.eql(u8, context.text(tokens[root]), options.name);
}

fn closing_paren_of(tokens: []const Token, open: u32) ?u32 {
    assert(open < tokens.len);
    assert(tokens[open].is_punctuation(.paren_open));

    var depth: u32 = 0;

    for (tokens[open..], open..) |token, position| {
        if (token.is_punctuation(.paren_open)) depth += 1;

        if (token.is_punctuation(.paren_close)) {
            depth -= 1;

            if (depth == 0) return @intCast(position);
        }
    }

    return null;
}

fn receiver_root_before(context: *const Context, tokens: []const Token, method: u32) ?u32 {
    assert(method < tokens.len);
    assert(tokens.len <= context.tokens.len);

    var cursor = stream.significant_previous(tokens, method) orelse return null;
    if (!separates_a_member(context, tokens[cursor])) return null;

    var root: ?u32 = null;

    for (0..tokens.len) |_| {
        const before = stream.significant_previous(tokens, cursor) orelse break;
        const text = context.text(tokens[before]);

        if (std.mem.eql(u8, text, dereference)) {
            cursor = before;

            continue;
        }

        if (std.mem.eql(u8, text, optional_unwrap)) {
            const dot = stream.significant_previous(tokens, before) orelse break;
            if (!separates_a_member(context, tokens[dot])) break;

            cursor = dot;

            continue;
        }

        if (tokens[before].kind != .identifier) break;

        root = before;

        const dot = stream.significant_previous(tokens, before) orelse break;
        if (!separates_a_member(context, tokens[dot])) break;

        cursor = dot;
    }

    const held = root orelse return null;
    if (dot_precedes(tokens, held)) return null;
    return held;
}

fn arguments_contain_name(context: *const Context, tokens: []const Token, name: []const u8) bool {
    assert(tokens.len <= context.tokens.len);
    assert(name.len > 0);

    var tuple_depth: u32 = 0;

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (update_tuple_depth(tokens, index, &tuple_depth)) continue;
        if (tuple_depth > 0) continue;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (dot_precedes(tokens, index)) continue;
        if (is_allocator_receiver(context, tokens, index)) continue;

        return true;
    }

    return false;
}

fn dot_precedes(tokens: []const Token, position: u32) bool {
    assert(position < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    const previous = stream.significant_previous(tokens, position) orelse return false;
    return tokens[previous].is_punctuation(.dot);
}

fn is_allocator_call(context: *const Context, tokens: []const Token, method: u32) bool {
    assert(method < tokens.len);
    assert(tokens.len <= context.tokens.len);

    if (tokens[method].kind != .identifier) return false;
    if (!names_an_allocator_release(context.text(tokens[method]))) return false;

    const limit: u32 = @intCast(tokens.len);

    const open = stream.significant_next(
        tokens,
        .{ .from = method + 1, .until = limit },
    ) orelse return false;

    if (!tokens[open].is_punctuation(.paren_open)) return false;

    const first = stream.significant_next(
        tokens,
        .{ .from = open + 1, .until = limit },
    ) orelse return false;

    return !tokens[first].is_punctuation(.paren_close);
}

fn is_allocator_receiver(context: *const Context, tokens: []const Token, position: u32) bool {
    assert(position < tokens.len);
    assert(tokens.len <= context.tokens.len);

    const limit: u32 = @intCast(tokens.len);

    const dot = stream.significant_next(
        tokens,
        .{ .from = position + 1, .until = limit },
    ) orelse return false;

    if (!separates_a_member(context, tokens[dot])) return false;

    const method = stream.significant_next(
        tokens,
        .{ .from = dot + 1, .until = limit },
    ) orelse return false;

    return is_allocator_call(context, tokens, method);
}

fn release_of(
    context: *const Context,
    siblings: *const Siblings,
    acquisition: u32,
    statement: View,
) Release {
    assert(acquisition < sibling_scan_max);
    assert(statement.span().end() <= context.source.len);

    var position: u32 = sibling_scan_max;

    for (acquisition + 1..sibling_scan_max) |index| {
        const sibling = siblings[index] orelse continue;
        if (!starts_a_defer(context, sibling)) continue;

        position = @intCast(index);
        break;
    }

    var after: Siblings = @splat(null);
    var after_count: u32 = 0;
    var previous = statement;
    var current = statement;

    for (0..statement.node_count()) |_| {
        current = current.sibling_next() orelse break;
        if (current.span().offset <= statement.span().offset) continue;
        if (!starts_a_defer(context, current)) break;
        if (!adjoins(context, .{ .earlier = previous, .later = current })) break;
        if (after_count == sibling_scan_max) break;

        after[after_count] = current;
        after_count += 1;
        previous = current;
    }

    const span = statement.span();
    const opened = if (position < sibling_scan_max)
        siblings[position].?.span().offset
    else
        span.offset;

    const closed = previous.span().end();

    assert(opened <= span.offset);
    assert(closed >= span.end());

    return .{
        .after = after,
        .after_count = after_count,
        .position = position,
        .span = .{ .offset = opened, .length = closed - opened },
        .statement = statement,
    };
}

fn storage_of(
    context: *const Context,
    siblings: *const Siblings,
    position: u32,
    release: *const Release,
    readers: *Readers,
) u32 {
    assert(position < sibling_scan_max);
    assert(release.span.end() <= context.source.len);

    var cursor = position;

    for (0..sibling_scan_max) |_| {
        if (cursor == 0) break;

        const first = siblings[cursor].?;
        const earlier = siblings[cursor - 1] orelse break;
        if (!adjoins(context, .{ .earlier = earlier, .later = first })) break;

        if (!stores_for(
            context,
            &.{
                .cursor = cursor,
                .earlier = earlier,
                .position = position,
                .readers = readers,
                .release = release.*,
                .siblings = siblings,
            },
            first.span().offset,
        )) break;

        cursor -= 1;
    }

    assert(cursor <= position);
    assert(siblings[cursor] != null);

    return cursor;
}

fn declarations_top(context: *const Context, siblings: *const Siblings, position: u32) u32 {
    assert(position < sibling_scan_max);
    assert(siblings[position] != null);

    if (!single_line_declaration(context, siblings[position].?)) return position;

    var cursor = position;

    for (0..sibling_scan_max) |_| {
        if (cursor == 0) break;

        const earlier = siblings[cursor - 1] orelse break;
        if (!adjoins(context, .{ .earlier = earlier, .later = siblings[cursor].? })) break;
        if (!single_line_declaration(context, earlier)) break;

        cursor -= 1;
    }

    assert(cursor <= position);
    assert(siblings[cursor] != null);

    return cursor;
}

fn single_line_declaration(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (!is_declaration(view)) return false;
    return single_line(context, view);
}

fn single_line(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    const span = view.span();

    assert(span.end() <= context.source.len);

    return context.line_of(span.offset) == statement_end_line(context, view);
}

fn adjoins(context: *const Context, options: struct { earlier: View, later: View }) bool {
    assert(options.earlier.span().end() <= context.source.len);
    assert(options.later.span().end() <= context.source.len);

    const span = options.earlier.span();
    const ends = statement_end_line(context, options.earlier);
    const later_line = context.line_of(options.later.span().offset);

    assert(span.offset < options.later.span().offset);
    assert(ends <= later_line);

    return ends + 1 == comment_top(context, later_line);
}

fn stores_for(
    context: *const Context,
    options: *const struct {
        cursor: u32,
        earlier: View,
        position: u32,
        readers: *Readers,
        release: Release,
        siblings: *const Siblings,
    },
    opened: u32,
) bool {
    assert(opened <= options.release.span.offset);
    assert(options.release.span.end() <= context.source.len);

    const release = options.release;

    if (options.earlier.as_declaration()) |declaration| {
        const named = declaration.name_token() orelse return false;
        const name = context.front_text(named);

        if (declares_a_package(context, declaration)) {
            return names_a_token(context, context.tokens_in(release.span), name);
        }

        if (declaration_stores_for(context, name, &.{
            .cursor = options.cursor,
            .moved = declaration.value(),
            .opened = opened,
            .position = options.position,
            .readers = options.readers,
            .release = release,
            .siblings = options.siblings,
        })) return true;

        const value = declaration.value() orelse return false;
        if (!std.mem.eql(u8, value.text(context.source), storage_value)) return false;

        const acquisition = context.tokens_in(.{
            .offset = opened,
            .length = release.span.offset - opened,
        });

        return names_a_token(context, acquisition, name);
    }

    if (is_destructuring_declaration(options.earlier)) {
        return destructuring_stores_for(context, &.{
            .cursor = options.cursor,
            .earlier = options.earlier,
            .opened = opened,
            .position = options.position,
            .readers = options.readers,
            .release = release,
            .siblings = options.siblings,
        });
    }

    const tokens = context.tokens_in(options.earlier.span());
    const path = target_path(context, tokens, leading_start(context, tokens)) orelse return false;

    return release_targets_path(context, options.siblings, &release, path);
}

fn destructuring_stores_for(
    context: *const Context,
    options: *const struct {
        cursor: u32,
        earlier: View,
        opened: u32,
        position: u32,
        readers: *Readers,
        release: Release,
        siblings: *const Siblings,
    },
) bool {
    assert(is_destructuring_declaration(options.earlier));
    assert(options.opened <= options.release.span.offset);

    var declarations = options.earlier.zig.children_of(.var_decl);

    for (0..declarations.remaining) |_| {
        const child = declarations.next() orelse break;
        const declaration = child.as_declaration() orelse continue;
        const named = declaration.name_token() orelse continue;
        const name = context.front_text(named);

        if (declaration_stores_for(context, name, &.{
            .cursor = options.cursor,
            .moved = null,
            .opened = options.opened,
            .position = options.position,
            .readers = options.readers,
            .release = options.release,
            .siblings = options.siblings,
        })) return true;
    }

    return false;
}

fn declaration_stores_for(
    context: *const Context,
    name: []const u8,
    options: *const struct {
        cursor: u32,
        moved: ?View,
        opened: u32,
        position: u32,
        readers: *Readers,
        release: Release,
        siblings: *const Siblings,
    },
) bool {
    assert(options.opened <= options.release.span.offset);
    assert(name.len > 0);

    const release = options.release;
    const released = context.span_text(release.span);
    if (!scan.find_word(&.{ .haystack = released, .name = name })) return false;

    const view_first = options.siblings[options.cursor].?;

    if (fills_in_group(context, options.siblings, options.readers, &.{
        .cursor = options.cursor,
        .name = name,
        .position = options.position,
    })) return true;

    if (options.moved) |value| {
        if (moves_and_resets(context, &.{ .value = value, .view = view_first })) return true;
    }

    const acquisition = context.tokens_in(.{
        .offset = options.opened,
        .length = release.span.offset - options.opened,
    });

    if (names_a_token(context, acquisition, name)) return false;

    const releases = chain_deallocates_name(context, options.siblings, &release, name) or
        releases_an_acquired_handle(context, options.moved, release.statement, name);

    if (!releases) return true;

    return releases_the_view(context, options.siblings, options.readers, &.{
        .acquired = view_first,
        .release = release,
    });
}

fn releases_an_acquired_handle(
    context: *const Context,
    value: ?View,
    statement: View,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(statement.span().end() <= context.source.len);
    if (value) |held| assert(held.span().end() <= context.source.len);

    const acquired = value orelse return false;
    if (!is_an_acquiring_call(context, acquired)) return false;
    return handle_released_by(context, statement, name);
}

fn chain_deallocates_name(
    context: *const Context,
    siblings: *const Siblings,
    release: *const Release,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(release.position <= sibling_scan_max);

    if (declaration_released_by(context, release.statement, name)) return true;

    for (release.position..sibling_scan_max) |index| {
        const sibling = siblings[index] orelse continue;
        if (!starts_a_defer(context, sibling)) continue;
        if (declaration_released_by(context, sibling, name)) return true;
    }

    for (0..release.after_count) |index| {
        const sibling = release.after[index] orelse continue;
        if (declaration_released_by(context, sibling, name)) return true;
    }

    return false;
}

fn moves_and_resets(
    context: *const Context,
    options: *const struct { value: View, view: View },
) bool {
    assert(options.value.span().end() <= context.source.len);
    assert(options.view.span().end() <= context.source.len);

    if (options.view.category() != .assignment) return false;

    const source_path = moved_source_path(context, options.value) orelse return false;
    const target = assignment_target_path(context, options.view) orelse return false;

    return std.mem.eql(u8, source_path, target);
}

fn moved_source_path(context: *const Context, value: View) ?[]const u8 {
    assert(value.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const tokens = context.tokens_in(value.span());
    if (tokens.len == 0) return null;
    if (tokens[0].kind != .identifier) return null;

    var last: u32 = 0;

    for (0..tokens.len) |_| {
        if (last + 2 >= tokens.len) break;
        if (!separates_a_member(context, tokens[last + 1])) break;
        if (tokens[last + 2].kind != .identifier) break;

        last += 2;
    }

    if (last == 0) return null;

    const limit: u32 = @intCast(tokens.len);

    if (stream.significant_next(tokens, .{ .from = last + 1, .until = limit })) |next| {
        if (tokens[next].is_punctuation(.paren_open)) return null;
    }

    return context.source[tokens[0].offset..tokens[last].end()];
}

fn fills_in_group(
    context: *const Context,
    siblings: *const Siblings,
    readers: *Readers,
    options: *const struct { cursor: u32, name: []const u8, position: u32 },
) bool {
    assert(options.cursor <= options.position);
    assert(options.position < sibling_scan_max);

    for (options.cursor..options.position + 1) |index| {
        const view = siblings[index] orelse continue;
        if (statement_fills_name(context, view, options.name, readers)) return true;
    }

    return false;
}

fn statement_fills_name(
    context: *const Context,
    view: View,
    name: []const u8,
    readers: *Readers,
) bool {
    assert(view.span().end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens_in(view.span());

    if (assigns_the_name(context, tokens, name)) return true;

    if (starts_a_defer(context, view)) {
        return statement_releases_target(context, view, name);
    }

    if (is_guard_or_assertion(context, view)) {
        return guard_fills_name(context, view, name, readers);
    }

    if (is_compound_statement(view)) {
        return block_fills_name(context, view, name, readers);
    }

    if (direct_call_of(context, view)) |call| {
        return call_fills_name(context, call, name, readers);
    }

    if (view.as_declaration()) |declaration| {
        const value = declaration.value() orelse return false;
        const call = direct_call_of(context, value) orelse return false;
        return call_fills_name(context, call, name, readers);
    }

    return false;
}

fn guard_fills_name(
    context: *const Context,
    view: View,
    name: []const u8,
    readers: *Readers,
) bool {
    assert(view.span().end() <= context.source.len);
    assert(name.len > 0);

    if (is_stripped_assertion(context, view)) return false;

    const span = condition_span_of(context, view) orelse return false;
    const tokens = context.tokens_in(span);

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.is_punctuation(.ampersand)) {
            const path = address_path_after(context, tokens, index) orelse continue;
            if (extends_the_path(&.{ .path = path, .prefix = name })) return true;

            continue;
        }

        if (token.kind != .identifier) continue;
        if (dot_precedes(tokens, index)) continue;

        const call = method_call_at(context, tokens, index) orelse continue;
        if (method_only_reads(context, tokens, &call, readers)) continue;
        if (extends_the_path(&.{ .path = call.receiver, .prefix = name })) return true;
    }

    return false;
}

fn call_fills_name(
    context: *const Context,
    call: View.Call,
    name: []const u8,
    readers: *Readers,
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens_in(call.view.span());
    if (method_call_fills_name(context, tokens, name, readers)) return true;
    if (builtin_call_fills_name(context, call, name)) return true;
    if (call_only_reads(context, call, readers)) return false;

    var arguments = call.arguments();

    for (0..arguments.remaining) |position| {
        const argument = arguments.next() orelse break;

        if (std.mem.eql(u8, argument.text(context.source), name)) {
            if (parameter_can_fill(context, call, @intCast(position))) return true;
        }

        const path = address_argument_path(context, argument) orelse continue;
        if (extends_the_path(&.{ .path = path, .prefix = name })) return true;
    }

    return false;
}

fn parameter_can_fill(context: *const Context, call: View.Call, position: u32) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(position <= std.math.maxInt(u16));

    if (context.front.language != .zig) return false;

    const named = call.name_token() orelse return false;
    const name = context.front_text(named);
    const functions = context.tables.functions();

    for (context.tables.rows_named(name)) |row| {
        const function = &functions[row];
        if (!std.mem.eql(u8, context.span_text(function.name), name)) continue;

        const held = context.view(function.node).as_function() orelse continue;
        var parameters = held.parameters();

        for (0..position) |_| _ = parameters.next();

        const parameter = parameters.next() orelse continue;
        const span = parameter.type_span orelse continue;
        if (is_a_writable_reference(scan.trim_ascii(context.span_text(span)))) return true;
    }

    return false;
}

fn is_a_writable_reference(spelled: []const u8) bool {
    assert(spelled.len <= std.math.maxInt(u32));

    const text = if (std.mem.startsWith(u8, spelled, "?")) spelled[1..] else spelled;

    const pointee = if (std.mem.startsWith(u8, text, pointer_star))
        text[pointer_star.len..]
    else if (std.mem.startsWith(u8, text, "[]"))
        text["[]".len..]
    else
        return false;

    return !std.mem.startsWith(u8, scan.trim_ascii(pointee), "const ");
}

fn method_call_fills_name(
    context: *const Context,
    tokens: []const Token,
    name: []const u8,
    readers: *Readers,
) bool {
    assert(tokens.len <= context.tokens.len);
    assert(name.len > 0);

    if (tokens.len == 0) return false;
    if (tokens[0].kind != .identifier) return false;

    const method = method_call_at(context, tokens, 0) orelse return false;
    if (method_only_reads(context, tokens, &method, readers)) return false;
    return extends_the_path(&.{ .path = method.receiver, .prefix = name });
}

fn builtin_call_fills_name(
    context: *const Context,
    call: View.Call,
    name: []const u8,
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(name.len > 0);

    const named = call.name_token() orelse return false;
    if (!scan.word_in(&fill_builtin_names, context.front_text(named))) return false;

    var arguments = call.arguments();
    const argument_first = arguments.next() orelse return false;
    const path = leading_path_of(context, argument_first) orelse return false;
    return extends_the_path(&.{ .path = path, .prefix = name });
}

fn block_fills_name(
    context: *const Context,
    view: View,
    name: []const u8,
    readers: *Readers,
) bool {
    assert(view.span().end() <= context.source.len);
    assert(name.len > 0);

    if (loop_mutates_path(context, view, name)) return true;

    const end = view.span().end();
    var skip_end: u32 = 0;

    for (view.index() + 1..context.front.node_count()) |node_index| {
        const node = context.view(@intCast(node_index));
        const span = node.span();
        if (span.offset >= end) break;
        if (span.offset < skip_end) continue;

        if (is_stripped_assertion(context, node)) {
            skip_end = @max(skip_end, span.end());

            continue;
        }

        if (node.category() == .assignment) {
            if (assignment_target_path(context, node)) |path| {
                if (extends_the_path(&.{ .path = path, .prefix = name })) return true;
            }

            continue;
        }

        if (node.category() != .call) continue;

        const call = node.as_call() orelse continue;
        if (call_fills_name(context, call, name, readers)) return true;
    }

    return false;
}

fn leading_path_of(context: *const Context, view: View) ?[]const u8 {
    assert(view.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const tokens = context.tokens_in(view.span());
    const limit: u32 = @intCast(tokens.len);
    var start = stream.significant_next(tokens, .{ .from = 0, .until = limit }) orelse return null;

    if (tokens[start].is_punctuation(.ampersand)) {
        start = stream.significant_next(
            tokens,
            .{ .from = start + 1, .until = limit },
        ) orelse return null;
    }

    if (tokens[start].kind != .identifier) return null;
    if (names_a_package(context, tokens[start])) return null;

    return target_path(context, tokens, start);
}

fn address_argument_path(context: *const Context, argument: View) ?[]const u8 {
    assert(argument.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const tokens = context.tokens_in(argument.span());
    const limit: u32 = @intCast(tokens.len);

    const start = stream.significant_next(
        tokens,
        .{ .from = 0, .until = limit },
    ) orelse return null;

    if (!tokens[start].is_punctuation(.ampersand)) return null;

    return address_path_after(context, tokens, start);
}

fn loop_mutates_path(context: *const Context, view: View, prefix: []const u8) bool {
    assert(view.span().end() <= context.source.len);
    assert(prefix.len > 0);

    const header = zig_for_header(context, view) orelse return false;

    for (0..sibling_scan_max) |slot| {
        const index: u32 = @intCast(slot);

        const cap = nth_comma_item(header.tokens, .{
            .end = header.bar_close,
            .index = index,
            .start = header.bar_open + 1,
        }) orelse break;

        const input = nth_comma_item(header.tokens, .{
            .end = header.close,
            .index = index,
            .start = header.open + 1,
        }) orelse break;

        if (!std.mem.eql(u8, context.text(header.tokens[cap]), pointer_star)) continue;

        const path = target_path(context, header.tokens, input) orelse continue;
        if (extends_the_path(&.{ .path = path, .prefix = prefix })) return true;
    }

    return false;
}

fn loop_mutates_for_statement(context: *const Context, options: *const MatchOptions) bool {
    assert(options.acquired.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);

    const header = zig_for_header(context, options.acquired) orelse return false;

    for (0..sibling_scan_max) |slot| {
        const index: u32 = @intCast(slot);

        const cap = nth_comma_item(header.tokens, .{
            .end = header.bar_close,
            .index = index,
            .start = header.bar_open + 1,
        }) orelse break;

        const input = nth_comma_item(header.tokens, .{
            .end = header.close,
            .index = index,
            .start = header.open + 1,
        }) orelse break;

        if (!std.mem.eql(u8, context.text(header.tokens[cap]), pointer_star)) continue;

        const path = target_path(context, header.tokens, input) orelse continue;

        if (statement_matches_target(context, &.{
            .match = options.match,
            .statement = options.statement,
            .target = path,
        })) return true;
    }

    return false;
}

fn zig_for_header(context: *const Context, view: View) ?ForHeader {
    assert(view.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (view != .zig) return null;
    if (view.zig.kind() != .@"for") return null;

    const tokens = context.tokens_in(view.span());
    const limit: u32 = @intCast(tokens.len);
    const search_limit = @min(limit, 8);
    var for_index: ?u32 = null;

    for (0..search_limit) |position| {
        const token = tokens[position];
        if (token.kind != .keyword) continue;
        if (!std.mem.eql(u8, context.text(token), for_word)) continue;

        for_index = @intCast(position);
        break;
    }

    const keyword = for_index orelse return null;

    const open = stream.significant_next(
        tokens,
        .{ .from = keyword + 1, .until = limit },
    ) orelse return null;

    if (!tokens[open].is_punctuation(.paren_open)) return null;

    const close = closing_paren_of(tokens, open) orelse return null;

    const bar_open = stream.significant_next(
        tokens,
        .{ .from = close + 1, .until = limit },
    ) orelse return null;

    if (!std.mem.eql(u8, context.text(tokens[bar_open]), capture_bar)) return null;

    var bar_close: ?u32 = null;

    for (bar_open + 1..limit) |position| {
        if (!std.mem.eql(u8, context.text(tokens[position]), capture_bar)) continue;

        bar_close = @intCast(position);
        break;
    }

    return .{
        .bar_close = bar_close orelse return null,
        .bar_open = bar_open,
        .close = close,
        .open = open,
        .tokens = tokens,
    };
}

fn nth_comma_item(
    tokens: []const Token,
    options: struct { end: u32, index: u32, start: u32 },
) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= tokens.len);

    var current: u32 = 0;
    var depth: u32 = 0;
    var item_start = options.start;

    for (options.start..options.end) |position| {
        const token = tokens[position];

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth != 0) continue;
        if (!token.is_punctuation(.comma)) continue;

        if (current == options.index) {
            return stream.significant_next(
                tokens,
                .{ .from = item_start, .until = @intCast(position) },
            );
        }

        current += 1;
        item_start = @intCast(position + 1);
    }

    if (current != options.index) return null;
    return stream.significant_next(tokens, .{ .from = item_start, .until = options.end });
}

fn release_targets_path(
    context: *const Context,
    siblings: *const Siblings,
    release: *const Release,
    target: []const u8,
) bool {
    assert(target.len > 0);
    assert(release.position <= sibling_scan_max);

    if (statement_releases_target(context, release.statement, target)) return true;

    for (release.position..sibling_scan_max) |index| {
        const sibling = siblings[index] orelse continue;
        if (!starts_a_defer(context, sibling)) continue;
        if (statement_releases_target(context, sibling, target)) return true;
    }

    for (0..release.after_count) |index| {
        const sibling = release.after[index] orelse continue;
        if (statement_releases_target(context, sibling, target)) return true;
    }

    return false;
}

fn member_dot_precedes(context: *const Context, tokens: []const Token, position: u32) bool {
    assert(position < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    const previous = stream.significant_previous(tokens, position) orelse return false;
    return separates_a_member(context, tokens[previous]);
}

fn names_a_token(context: *const Context, tokens: []const scylla.Token, name: []const u8) bool {
    assert(tokens.len <= context.tokens.len);
    assert(name.len > 0);

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (member_dot_precedes(context, tokens, @intCast(index))) continue;

        return true;
    }

    return false;
}

fn assigns_the_name(context: *const Context, tokens: []const scylla.Token, name: []const u8) bool {
    assert(tokens.len <= context.tokens.len);
    assert(name.len > 0);

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (member_dot_precedes(context, tokens, @intCast(index))) continue;
        if (assignment_after(context, tokens, @intCast(index + 1))) return true;
    }

    return false;
}

fn assignment_after(context: *const Context, tokens: []const scylla.Token, start: u32) bool {
    assert(start <= tokens.len);
    assert(tokens.len <= context.tokens.len);

    const limit: u32 = @intCast(tokens.len);
    var cursor = start;

    for (0..tokens.len) |_| {
        const next = stream.significant_next(
            tokens,
            .{ .from = cursor, .until = limit },
        ) orelse return false;

        const token = tokens[next];

        if (token.is_punctuation(.assign)) return true;

        if (std.mem.eql(u8, context.text(token), dereference)) {
            cursor = next + 1;

            continue;
        }

        if (separates_a_member(context, token)) {
            const member = stream.significant_next(
                tokens,
                .{ .from = next + 1, .until = limit },
            ) orelse return false;

            if (tokens[member].kind != .identifier) {
                if (!std.mem.eql(u8, context.text(tokens[member]), optional_unwrap)) return false;
            }

            cursor = member + 1;

            continue;
        }

        if (token.is_punctuation(.bracket_open)) {
            const close = closing_bracket_of(tokens, next) orelse return false;

            cursor = close + 1;

            continue;
        }

        return false;
    }

    return false;
}

fn closing_bracket_of(tokens: []const Token, open: u32) ?u32 {
    assert(open < tokens.len);
    assert(tokens[open].is_punctuation(.bracket_open));

    var depth: u32 = 0;

    for (tokens[open..], open..) |token, position| {
        if (token.is_punctuation(.bracket_open)) depth += 1;

        if (token.is_punctuation(.bracket_close)) {
            depth -= 1;

            if (depth == 0) return @intCast(position);
        }
    }

    return null;
}

fn owning_statement(context: *const Context, offset: u32) ?View {
    assert(offset < context.source.len);
    assert(context.front.node_count() > 0);

    const root = context.front.root() orelse return null;
    var current = root.covering(.{ .length = 1, .offset = offset }) orelse return null;

    for (0..current.index() + 1) |_| {
        const parent = current.parent() orelse return null;

        if (parent.category() == .block) {
            assert(current.span().contains(offset));

            return current;
        }

        current = parent;
    }

    return null;
}

fn siblings_before(target: View) Siblings {
    assert(target.index() < target.node_count());

    const opened = target.span().offset;
    var siblings: Siblings = @splat(null);
    var slot = sibling_scan_max;
    var current = target;

    for (0..target.index()) |_| {
        if (slot == 0) break;

        current = current.sibling_previous() orelse break;
        if (current.span().offset >= opened) continue;

        slot -= 1;
        siblings[slot] = current;
    }

    if (siblings[0] != null) assert(siblings[1] != null);

    return siblings;
}

fn acquisition_of(
    context: *const Context,
    siblings: *const Siblings,
    statement: View,
    readers: *Readers,
) ?u32 {
    if (siblings[0] != null) assert(siblings[sibling_scan_max - 1] != null);
    assert(statement.span().end() <= context.source.len);

    var position: u32 = sibling_scan_max - 1;
    if (siblings[position] == null) return null;

    for (0..sibling_scan_max - 1) |_| {
        if (!passed_over(context, siblings, readers, &.{
            .position = position,
            .statement = statement,
        })) break;

        if (siblings[position - 1] == null) break;

        position -= 1;
    }

    assert(siblings[position].?.span().end() <= context.source.len);

    if (passed_over(context, siblings, readers, &.{
        .position = position,
        .statement = statement,
    })) return null;

    return position;
}

fn passed_over(
    context: *const Context,
    siblings: *const Siblings,
    readers: *Readers,
    options: *const struct { position: u32, statement: View },
) bool {
    assert(options.position < sibling_scan_max);
    assert(options.statement.span().end() <= context.source.len);

    const view = siblings[options.position].?;

    if (is_guard_or_assertion(context, view)) {
        const asserts = context.is_assertion(view) and view.category() != .branch;

        if (asserts) {
            if (assertion_acquires_for_assertion(context, &.{
                .assertion = view,
                .statement = options.statement,
            })) return false;

            const role = assertion_role_of(context, siblings, &.{
                .position = options.position,
                .statement = options.statement,
            });

            switch (role) {
                .alone, .reads => {},
                .separates => return false,
                .unrelated => {
                    const later = if (options.position + 1 < sibling_scan_max)
                        siblings[options.position + 1].?
                    else
                        options.statement;

                    if (!adjoins(context, .{ .earlier = view, .later = later })) return false;
                },
            }
        }

        return !guard_acquires_for_chain(context, siblings, readers, &.{
            .position = options.position,
            .statement = options.statement,
            .view = view,
        });
    }

    if (checks_the_status_filled(context, siblings, &.{
        .position = options.position,
        .statement = options.statement,
    })) return true;

    if (!starts_a_defer(context, view)) return false;

    const later = if (options.position + 1 < sibling_scan_max)
        siblings[options.position + 1].?
    else
        options.statement;

    if (!starts_a_defer(context, later)) return false;
    return adjoins(context, .{ .earlier = view, .later = later });
}

fn is_guard_or_assertion(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);
    assert(context.grammar.defer_word.len > 0);

    if (context.is_assertion(view)) return true;

    if (view.category() == .branch) {
        if (checks_an_error(context, view)) return true;
        if (exits_without_else(context, view)) return true;
    }

    return false;
}

fn assertion_acquires_for_assertion(
    context: *const Context,
    options: *const struct { assertion: View, statement: View },
) bool {
    assert(options.assertion.span().end() <= options.statement.span().offset);
    assert(options.statement.span().end() <= context.source.len);

    if (context.front.language != .zig) return false;

    const is_asserted = for (context.tokens_in(options.statement.span())) |token| {
        if (token.is_keyword(.assert)) break true;
    } else false;

    if (!is_asserted) return false;

    const tokens = context.tokens_in(options.assertion.span());

    for (tokens, 0..) |token, position| {
        if (!token.is_punctuation(.ampersand)) continue;

        const path = address_path_after(context, tokens, @intCast(position)) orelse continue;

        if (statement_matches_target(context, &.{
            .match = .group,
            .statement = options.statement,
            .target = path,
        })) return true;
    }

    return false;
}

fn checks_the_status_filled(
    context: *const Context,
    siblings: *const Siblings,
    options: *const struct { position: u32, statement: View },
) bool {
    assert(options.position < sibling_scan_max);
    assert(siblings[options.position] != null);

    if (context.front.language != .zig) return false;
    if (options.position == 0) return false;

    const view = siblings[options.position].?;
    const earlier = siblings[options.position - 1] orelse return false;
    if (!adjoins(context, .{ .earlier = earlier, .later = view })) return false;

    const declaration = earlier.as_declaration() orelse return false;
    const named = declaration.name_token() orelse return false;
    const name = context.front_text(named);
    if (!statement_names_binding(context, options.statement, name)) return false;

    const status = status_checked_by(context, view) orelse return false;
    const tokens = context.tokens_in(earlier.span());

    for (tokens, 0..) |token, position| {
        if (!token.is_punctuation(.ampersand)) continue;

        const path = address_path_after(context, tokens, @intCast(position)) orelse continue;
        if (std.mem.eql(u8, path, status)) return true;
    }

    return false;
}

fn status_checked_by(context: *const Context, view: View) ?[]const u8 {
    assert(view.span().end() <= context.source.len);
    assert(context.front.language == .zig);

    const tokens = context.tokens_in(view.span());
    if (tokens.len < status_check_token_min) return null;

    const word = context.text(tokens[0]);

    if (std.mem.eql(u8, word, "switch")) {
        if (tokens[2].kind != .identifier) return null;
        if (!tokens[3].is_punctuation(.paren_close)) return null;

        const returns = for (tokens[4..]) |token| {
            if (std.mem.eql(u8, context.text(token), "return")) break true;
        } else false;

        if (!returns) return null;

        for (tokens[4..]) |token| {
            if (token.is_punctuation(.paren_open)) return null;
        }

        return context.text(tokens[2]);
    }

    if (!std.mem.eql(u8, word, "try")) return null;

    const is_terminated = tokens[tokens.len - 1].is_punctuation(.semicolon);
    const close = if (is_terminated) tokens.len - 2 else tokens.len - 1;

    if (!tokens[close].is_punctuation(.paren_close)) return null;
    if (tokens[close - 1].kind != .identifier) return null;
    if (!tokens[close - 2].is_punctuation(.paren_open)) return null;
    return context.text(tokens[close - 1]);
}

fn assertion_role_of(
    context: *const Context,
    siblings: *const Siblings,
    options: *const struct { position: u32, statement: View },
) AssertionRole {
    assert(options.position < sibling_scan_max);
    assert(siblings[options.position] != null);

    const assertion = siblings[options.position].?;
    var cursor = options.position;
    var role: AssertionRole = .alone;

    for (0..options.position) |_| {
        const earlier = siblings[cursor - 1] orelse break;
        const later = siblings[cursor].?;
        if (!adjoins(context, .{ .earlier = earlier, .later = later })) break;

        cursor -= 1;

        const is_nearest = role == .alone and !is_guard_or_assertion(context, earlier);
        if (is_nearest) role = .unrelated;

        const declaration = earlier.as_declaration() orelse continue;
        if (declares_a_package(context, declaration)) continue;

        const named = declaration.name_token() orelse continue;
        const name = context.front_text(named);
        if (!statement_names_binding(context, options.statement, name)) continue;
        if (reads_the_value(context, assertion, name)) {
            return if (is_nearest) .reads else .unrelated;
        }

        role = .separates;
    }

    return role;
}

fn reads_the_value(context: *const Context, view: View, name: []const u8) bool {
    assert(view.span().end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens_in(view.span());
    var cursor: u32 = 0;

    for (0..tokens.len) |_| {
        if (cursor >= tokens.len) return false;

        const token = tokens[cursor];
        const text = context.text(token);

        cursor += 1;

        if (token.kind != .identifier) continue;

        if (scan.word_in(&type_query_builtins, text)) {
            cursor = (closing_paren_of(tokens, cursor) orelse return false) + 1;

            continue;
        }

        if (!std.mem.eql(u8, text, name)) continue;
        if (!member_dot_precedes(context, tokens, cursor - 1)) return true;
    }

    return false;
}

fn is_stripped_assertion(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (view.category() == .branch) return false;
    if (!context.is_assertion(view)) return false;
    if (context.front.language != .zig) return true;

    const call = view.as_call() orelse call: {
        const child = view.child_first_of(.call) orelse return true;

        break :call child.as_call() orelse return true;
    };

    const named = call.name_token() orelse return true;
    const index = context.lexer_index_at(context.front_token(named).offset) orelse return true;

    const target = context.expectation_alias_target(index) orelse
        context.text(context.tokens[index]);

    return !scan.word_listed(context.conventions.assertions_survive_release, target);
}

fn guard_acquires_for_chain(
    context: *const Context,
    siblings: *const Siblings,
    readers: *Readers,
    options: *const struct { position: u32, statement: View, view: View },
) bool {
    assert(options.position < sibling_scan_max);
    assert(options.statement.span().end() <= context.source.len);

    if (guard_acquires_for_statement(context, readers, &.{
        .match = .group,
        .statement = options.statement,
        .view = options.view,
    })) return true;

    for (options.position + 1..sibling_scan_max) |index| {
        const sibling = siblings[index] orelse continue;
        if (!starts_a_defer(context, sibling)) continue;

        if (guard_acquires_for_statement(context, readers, &.{
            .match = .group,
            .statement = sibling,
            .view = options.view,
        })) return true;
    }

    return false;
}

fn guard_acquires_for_statement(
    context: *const Context,
    readers: *Readers,
    options: *const struct { match: TargetMatch, statement: View, view: View },
) bool {
    assert(options.view.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);

    if (!is_guard_or_assertion(context, options.view)) return false;
    if (is_stripped_assertion(context, options.view)) return false;

    const span = condition_span_of(context, options.view) orelse return false;
    const tokens = context.tokens_in(span);

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.is_punctuation(.ampersand)) {
            const path = address_path_after(context, tokens, index) orelse continue;

            if (statement_matches_target(context, &.{
                .match = options.match,
                .statement = options.statement,
                .target = path,
            })) return true;

            continue;
        }

        if (token.kind != .identifier) continue;
        if (dot_precedes(tokens, index)) continue;

        const call = method_call_at(context, tokens, index) orelse continue;
        if (method_only_reads(context, tokens, &call, readers)) continue;

        if (statement_matches_target(context, &.{
            .match = options.match,
            .statement = options.statement,
            .target = call.receiver,
        })) return true;
    }

    return false;
}

fn call_passes_for_statement(
    context: *const Context,
    readers: *Readers,
    options: *const struct { acquired: View, match: TargetMatch, statement: View },
) bool {
    assert(options.acquired.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);

    if (is_declaration(options.acquired)) return false;
    if (is_compound_statement(options.acquired)) return false;
    if (is_guard_or_assertion(context, options.acquired)) return false;

    const call = direct_call_of(context, options.acquired) orelse return false;

    return call_arguments_release_target(context, call, readers, &.{
        .match = options.match,
        .statement = options.statement,
    });
}

fn block_writes_for_statement(
    context: *const Context,
    readers: *Readers,
    options: *const MatchOptions,
) bool {
    assert(options.acquired.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);

    if (!is_compound_statement(options.acquired)) return false;
    if (is_guard_or_assertion(context, options.acquired)) return false;

    if (loop_mutates_for_statement(context, options)) return true;

    const end = options.acquired.span().end();
    var skip_end: u32 = 0;

    for (options.acquired.index() + 1..context.front.node_count()) |node_index| {
        const node = context.view(@intCast(node_index));
        const span = node.span();
        if (span.offset >= end) break;
        if (span.offset < skip_end) continue;

        if (is_stripped_assertion(context, node)) {
            skip_end = @max(skip_end, span.end());

            continue;
        }

        if (node.category() == .assignment) {
            if (assignment_target_path(context, node)) |path| {
                if (statement_matches_target(context, &.{
                    .match = options.match,
                    .statement = options.statement,
                    .target = path,
                })) return true;
            }

            continue;
        }

        if (node.category() != .call) continue;

        const call = node.as_call() orelse continue;

        if (call_mutates_receiver(context, call, readers, &.{
            .match = options.match,
            .statement = options.statement,
        })) return true;

        if (call_arguments_release_target(context, call, readers, &.{
            .match = options.match,
            .statement = options.statement,
        })) return true;
    }

    return false;
}

fn is_compound_statement(view: View) bool {
    assert(view.index() < view.node_count());
    assert(view.span().length <= std.math.maxInt(u32) - view.span().offset);

    return switch (view.category()) {
        .block, .branch, .loop, .match => true,
        else => false,
    };
}

fn direct_call_of(context: *const Context, view: View) ?View.Call {
    assert(view.span().end() <= context.source.len);
    assert(view.index() < context.front.node_count());

    if (view.as_call()) |call| return call;

    switch (view.category()) {
        .expression => {
            var children = view.children();
            const inner = children.next() orelse return null;
            if (children.next() != null) return null;
            return unwrap_call(inner);
        },
        .@"try", .except => return unwrap_call(view),
        .assignment => {
            const tokens = context.tokens_in(view.span());
            if (tokens.len < 3) return null;
            if (!std.mem.eql(u8, context.text(tokens[0]), discard_word)) return null;
            if (!tokens[1].is_punctuation(.assign)) return null;

            var children = view.children();
            _ = children.next() orelse return null;
            const rhs = children.next() orelse return null;
            return unwrap_call(rhs);
        },
        else => return null,
    }
}

fn unwrap_call(view: View) ?View.Call {
    assert(view.index() < view.node_count());
    assert(view.span().length <= std.math.maxInt(u32) - view.span().offset);

    var current = view;

    for (0..package_depth_max) |_| {
        if (current.as_call()) |call| return call;

        switch (current.category()) {
            .@"try", .except => current = current.child_first() orelse return null,
            else => return null,
        }
    }

    return null;
}

fn call_mutates_receiver(
    context: *const Context,
    call: View.Call,
    readers: *Readers,
    options: *const struct { match: TargetMatch, statement: View },
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);

    const tokens = context.tokens_in(call.view.span());
    if (tokens.len == 0) return false;
    if (tokens[0].kind != .identifier) return false;

    const method = method_call_at(context, tokens, 0) orelse return false;
    if (method_only_reads(context, tokens, &method, readers)) return false;

    return statement_matches_target(context, &.{
        .match = options.match,
        .statement = options.statement,
        .target = method.receiver,
    });
}

fn call_arguments_release_target(
    context: *const Context,
    call: View.Call,
    readers: *Readers,
    options: *const struct { match: TargetMatch, statement: View },
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(options.statement.span().end() <= context.source.len);

    if (call_only_reads(context, call, readers)) return false;

    var arguments = call.arguments();

    for (0..arguments.remaining) |_| {
        const argument = arguments.next() orelse break;
        const path = argument_target_path(context, argument) orelse continue;

        if (statement_matches_target(context, &.{
            .match = options.match,
            .statement = options.statement,
            .target = path,
        })) return true;
    }

    return false;
}

fn call_only_reads(context: *const Context, call: View.Call, readers: *Readers) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(call.view.index() < context.front.node_count());

    const named = call.name_token() orelse return false;
    const global = context.lexer_index_at(context.front_token(named).offset) orelse return false;

    if (global + 1 < context.tokens.len) {
        if (context.tokens[global].kind == .identifier) {
            if (readers.includes(context, global)) return true;
        }
    }

    return false;
}

fn argument_target_path(context: *const Context, argument: View) ?[]const u8 {
    assert(argument.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    const tokens = context.tokens_in(argument.span());
    const limit: u32 = @intCast(tokens.len);
    var start = stream.significant_next(tokens, .{ .from = 0, .until = limit }) orelse return null;

    if (tokens[start].is_punctuation(.ampersand)) {
        start = stream.significant_next(
            tokens,
            .{ .from = start + 1, .until = limit },
        ) orelse return null;
    }

    if (tokens[start].kind != .identifier) return null;
    if (names_a_package(context, tokens[start])) return null;

    const last = dotted_path_end(context, tokens, start);
    var trailing = stream.significant_next(tokens, .{ .from = last + 1, .until = limit });

    for (0..tokens.len) |_| {
        const cursor = trailing orelse break;
        const text = context.text(tokens[cursor]);

        if (std.mem.eql(u8, text, dereference)) {
            trailing = stream.significant_next(tokens, .{ .from = cursor + 1, .until = limit });

            continue;
        }

        if (separates_a_member(context, tokens[cursor])) {
            const next = stream.significant_next(
                tokens,
                .{ .from = cursor + 1, .until = limit },
            ) orelse return null;

            if (!std.mem.eql(u8, context.text(tokens[next]), optional_unwrap)) return null;

            trailing = stream.significant_next(tokens, .{ .from = next + 1, .until = limit });

            continue;
        }

        return null;
    }

    return context.source[tokens[start].offset..tokens[last].end()];
}

fn assignment_target_path(context: *const Context, assignment: View) ?[]const u8 {
    assert(assignment.span().end() <= context.source.len);
    assert(assignment.category() == .assignment);

    const tokens = context.tokens_in(assignment.span());
    const limit: u32 = @intCast(tokens.len);

    const start = stream.significant_next(
        tokens,
        .{ .from = 0, .until = limit },
    ) orelse return null;

    if (tokens[start].kind != .identifier) return null;
    if (std.mem.eql(u8, context.text(tokens[start]), discard_word)) return null;
    if (names_a_package(context, tokens[start])) return null;

    const last = dotted_path_end(context, tokens, start);

    return context.source[tokens[start].offset..tokens[last].end()];
}

fn method_only_reads(
    context: *const Context,
    tokens: []const Token,
    call: *const MethodCall,
    readers: *Readers,
) bool {
    assert(call.method < call.open);
    assert(call.open < tokens.len);

    const token = tokens[call.method];
    const name = context.text(token);

    if (context.lexer_index_at(token.offset)) |global| {
        if (global + 1 < context.tokens.len) {
            if (context.tokens[global].kind == .identifier) {
                if (readers.includes(context, global)) return true;
            }
        }
    }

    if (is_atomic_load_call(context, tokens, call)) return true;
    return names_a_read_only_method(name);
}

fn is_atomic_load_call(
    context: *const Context,
    tokens: []const Token,
    call: *const MethodCall,
) bool {
    assert(call.method < call.open);
    assert(call.open < tokens.len);

    const name = context.text(tokens[call.method]);
    const close = closing_paren_of(tokens, call.open) orelse return false;

    if (context.front.language == .go) {
        if (!std.mem.eql(u8, name, go_load_word)) return false;
        return stream.significant_next(tokens, .{ .from = call.open + 1, .until = close }) == null;
    }

    if (context.front.language != .zig) return false;
    if (!std.mem.eql(u8, name, load_word)) return false;

    const dot = stream.significant_next(
        tokens,
        .{ .from = call.open + 1, .until = close },
    ) orelse return false;

    if (!separates_a_member(context, tokens[dot])) return false;

    const ordering = stream.significant_next(
        tokens,
        .{ .from = dot + 1, .until = close },
    ) orelse return false;

    if (tokens[ordering].kind != .identifier) return false;

    const after = stream.significant_next(tokens, .{ .from = ordering + 1, .until = close });
    if (after != null) return false;
    return scan.word_in(&atomic_orderings, context.text(tokens[ordering]));
}

fn names_a_read_only_method(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (matches_case_word_or_prefix(name, &.{
        .exact = &read_only_method_names,
        .prefixes = &read_only_method_prefixes,
    })) return true;

    for (read_only_method_suffixes) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }

    return false;
}

fn condition_span_of(context: *const Context, view: View) ?scylla.Span {
    assert(view.span().end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    if (view.category() == .branch) {
        const body = view.children().last() orelse return null;
        const span = view.span();
        if (body.span().offset <= span.offset) return null;

        return .{ .offset = span.offset, .length = body.span().offset - span.offset };
    }

    const call = view.as_call() orelse call: {
        const child = view.child_first_of(.call) orelse return null;

        break :call child.as_call() orelse return null;
    };

    const span = call.view.span();
    const callee = call.callee() orelse return span;
    const start = callee.span().end();
    if (start >= span.end()) return null;

    return .{ .offset = start, .length = span.end() - start };
}

fn address_path_after(context: *const Context, tokens: []const Token, ampersand: u32) ?[]const u8 {
    assert(ampersand < tokens.len);
    assert(tokens[ampersand].is_punctuation(.ampersand));

    const limit: u32 = @intCast(tokens.len);

    const start = stream.significant_next(
        tokens,
        .{ .from = ampersand + 1, .until = limit },
    ) orelse return null;

    if (tokens[start].kind != .identifier) return null;
    if (names_a_package(context, tokens[start])) return null;

    const last = dotted_path_end(context, tokens, start);

    return context.source[tokens[start].offset..tokens[last].end()];
}

fn method_call_at(context: *const Context, tokens: []const Token, start: u32) ?MethodCall {
    assert(start < tokens.len);
    assert(tokens[start].kind == .identifier);

    if (names_a_package(context, tokens[start])) return null;

    const limit: u32 = @intCast(tokens.len);
    var last = start;
    var end_previous: ?u32 = null;

    for (0..tokens.len) |_| {
        const dot = stream.significant_next(
            tokens,
            .{ .from = last + 1, .until = limit },
        ) orelse break;

        if (!separates_a_member(context, tokens[dot])) break;

        const member = stream.significant_next(
            tokens,
            .{ .from = dot + 1, .until = limit },
        ) orelse break;

        if (tokens[member].kind != .identifier) break;

        end_previous = tokens[last].end();
        last = member;
    }

    const receiver_end = end_previous orelse return null;

    const open = stream.significant_next(
        tokens,
        .{ .from = last + 1, .until = limit },
    ) orelse return null;

    if (!tokens[open].is_punctuation(.paren_open)) return null;

    return .{
        .method = last,
        .open = open,
        .receiver = context.source[tokens[start].offset..receiver_end],
    };
}

fn statement_releases_target(
    context: *const Context,
    statement: View,
    target: []const u8,
) bool {
    assert(statement.span().end() <= context.source.len);
    assert(target.len > 0);

    if (released_receiver_path(context, statement)) |prefix| {
        return extends_the_path(&.{ .path = target, .prefix = prefix });
    }

    return statement_contains_target(context, statement, target);
}

fn statement_contains_target(
    context: *const Context,
    statement: View,
    target: []const u8,
) bool {
    assert(statement.span().end() <= context.source.len);
    assert(target.len > 0);

    const tokens = context.tokens_in(statement.span());
    var tuple_depth: u32 = 0;

    for (tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (update_tuple_depth(tokens, index, &tuple_depth)) continue;
        if (tuple_depth > 0) continue;
        if (token.kind != .identifier) continue;
        if (dot_precedes(tokens, index)) continue;

        const last = dotted_path_end(context, tokens, index);

        if (last > index) {
            if (is_allocator_call(context, tokens, last)) continue;
        }

        const candidate = target_path(context, tokens, index) orelse continue;
        if (extends_the_path(&.{ .path = target, .prefix = candidate })) return true;
    }

    return false;
}

fn exits_without_else(context: *const Context, branch: View) bool {
    assert(branch.category() == .branch);
    assert(branch.span().end() <= context.source.len);

    var positions = branch.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        if (std.mem.eql(u8, context.front_text(position), else_word)) return false;
    }

    const body = branch.children().last() orelse return false;

    const final = if (body.category() == .block)
        body.children().last() orelse return false
    else
        body;

    const tokens = context.tokens_in(final.span());
    if (tokens.len == 0) return false;
    if (tokens[0].is_keyword(.@"return")) return true;
    if (tokens[0].is_keyword(.@"break")) return true;
    return tokens[0].is_keyword(.@"continue");
}

fn checks_an_error(context: *const Context, branch: View) bool {
    assert(branch.span().end() <= context.source.len);

    const line = context.line_text(context.line_of(branch.span().offset));

    assert(branch.category() == .branch);
    assert(line.len <= context.source.len);

    for (error_check_words) |word| {
        if (scan.find_word(&.{ .haystack = line, .name = word })) return true;
    }

    return false;
}

fn opens_a_group(context: *const Context, line: u32) bool {
    assert(line < context.line_count());
    assert(context.source.len <= std.math.maxInt(u32));

    const tokens = context.tokens_in(context.line_span(line));
    var index = tokens.len;

    for (0..tokens.len) |_| {
        index -= 1;

        const token = tokens[index];
        if (!Token.is_significant(token.kind)) continue;
        if (token.kind == .block_start) return true;
        if (token.is_punctuation(.colon)) return true;
        return false;
    }

    return false;
}

fn is_comment(context: *const Context, line: u32) bool {
    assert(line < context.line_count());

    const prefix = context.grammar.comment_prefix;
    if (prefix.len == 0) return false;

    return std.mem.startsWith(u8, scan.trim_ascii(context.line_text(line)), prefix);
}

fn closes_a_group(context: *const Context, line: u32) bool {
    if (is_blank(context, line)) return true;

    assert(line < context.line_count());

    const next = comment_bottom(context, line);
    if (next >= context.line_count()) return true;
    if (std.mem.startsWith(u8, scan.trim_ascii(context.line_text(next)), "}")) return true;
    return opens_with_a_defer(context, next);
}

fn leading_word(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var end: u32 = 0;

    for (text) |byte| {
        if (!scan.is_identifier_part(byte)) break;

        end += 1;
    }

    assert(end <= text.len);

    return text[0..end];
}

fn is_blank(context: *const Context, line: u32) bool {
    if (line >= context.line_count()) return true;

    assert(line < context.line_count());

    const span = context.line_span(line);

    assert(span.end() <= context.source.len);

    return scan.gap_is_blank(context.source, span);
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

test "a closing brace that opens its line ends the block below a defer" {
    const source = "package p\n\nf :: proc() {\n\twork()\n\n\twhen A {\n\t\tx: Element\n" ++
        "\t\tdefer clear(&x)\n\t} else when B {\n\t\twork()\n\t}\n" ++
        "\tbuffer := make([]u8, 4)\n\tdefer delete(buffer)\n\twork()\n}\n";

    try testing.expect_anchors(@This(), .odin, source, &.{.{ 13, 2 }});
}

test "a defer at the end of the token stream stays in bounds" {
    const source = "fn run(list: *List) void {\n    list.reset();\n" ++
        "    var buffer = list.alloc();\n    defer buffer.deinit()";

    try expect_count(.zig, source, 1);
}

test "a crowded defer is reported" {
    const source = "func work() {\n\tfile := open()\n\tdefer file.close()\n\tuse(file)\n}\n";

    try expect_count(.go, source, 1);
}

test "every defer is the release half of a pair" {
    const source = "func work() {\n\tctx, cancel := context.WithCancel(parent)\n" ++
        "\tdefer cancel()\n\tuse(ctx)\n}\n";

    const odin = "package fixture\n\nwork :: proc() {\n    values := make([]int, 4)\n" ++
        "    defer delete(values)\n    use(values)\n}\n";

    try expect_count(.go, source, 1);
    try expect_count(.odin, odin, 1);
}

test "an errdefer is a defer" {
    const source = "fn work(gpa: Allocator) !void {\n    const buffer = try gpa.alloc(u8, 4);\n" ++
        "    errdefer gpa.free(buffer);\n    use(buffer);\n}\n";

    const apart = "fn work(gpa: Allocator) !void {\n    const buffer = try gpa.alloc(u8, 4);\n" ++
        "    errdefer gpa.free(buffer);\n\n    use(buffer);\n}\n";

    try expect_count(.zig, source, 1);
    try testing.expect_quiet(@This(), .zig, apart);
}

test "a set apart defer is quiet" {
    const source = "func work() {\n\n\tfile := open()\n\tdefer file.close()\n\n\tuse(file)\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a deferred block is read to its own end" {
    const source = "func work() {\n\tfile := open()\n\n\tdefer func() {\n\t\tfile.close()\n" ++
        "\t}()\n\n\tuse(file)\n}\n";

    try expect_count(.go, source, 1);
}

test "a zig deferred block is read to its own end" {
    const source = "fn work() void {\n    const f = open();\n\n    defer {\n" ++
        "        f.deinit();\n    }\n\n    use(f);\n}\n";

    try expect_count(.zig, source, 1);
}

test "a defer at the end of the source is read without running off it" {
    const source = "func work() {\n\tfile := open()\n\tdefer file.close()";

    try testing.expect_quiet(@This(), .go, source);
}

test "a pair opening a block needs no blank line above" {
    const source = "func work() {\n\tfile := open()\n\tdefer file.close()\n\n\tuse(file)\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "an error check between the pair belongs to the acquisition" {
    const source = "func work() {\n\tfile, err := open()\n\tif err != nil {\n\t\treturn\n\t}\n" ++
        "\tdefer file.close()\n\n\tuse(file)\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "an unclosed deferred block is given up on" {
    const source = "func work() {\n\tfile := open()\n\tdefer func() {\n\t\tfile.close()";

    try testing.expect_quiet(@This(), .go, source);
}

test "a blank line inside the pair is still reported" {
    const source = "func work() {\n\tfile := open()\n\n\tdefer file.close()\n\n\tuse(file)\n}\n";

    try expect_count(.go, source, 1);
}

test "storage declared for an acquisition in place belongs to it" {
    const apart = "fn work(gpa: Allocator) !void {\n    const limit = 4;\n\n" ++
        "    var built: Built = undefined;\n    try built.init(gpa, limit);\n" ++
        "    defer built.deinit(gpa);\n\n    use(&built);\n}\n";

    const welded = "fn work(gpa: Allocator) !void {\n    const limit = 4;\n" ++
        "    var built: Built = undefined;\n    try built.init(gpa, limit);\n" ++
        "    defer built.deinit(gpa);\n\n    use(&built);\n}\n";

    const crowded = "fn work(gpa: Allocator) !void {\n    reset(gpa);\n" ++
        "    var built: Built = undefined;\n    try built.init(gpa, 4);\n" ++
        "    defer built.deinit(gpa);\n\n    use(&built);\n}\n";

    try testing.expect_quiet(@This(), .zig, apart);
    try testing.expect_quiet(@This(), .zig, welded);
    try expect_count(.zig, crowded, 1);
}

test "a run of fields the defer releases belongs to the acquisition" {
    const source = "fn init(holder: *Holder, gpa: Allocator) !void {\n" ++
        "    holder.first = null;\n    holder.second = null;\n" ++
        "    errdefer holder.deinit(gpa);\n\n    try holder.load(gpa);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a defer set apart from a statement it does not release stands alone" {
    const source = "fn step(shadow: *Shadow) !void {\n" ++
        "    if (shadow.failed) return error.Overflow;\n\n    errdefer shadow.failed = true;\n\n" ++
        "    try shadow.run();\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a group is closed by a blank line or by the brace" {
    const followed = "func work() {\n\n\tfile := open()\n\tdefer file.close()\n\tuse(file)\n}\n";
    const braced = "func work() {\n\n\tfile := open()\n\tdefer file.close()\n}\n";
    const blank = "func work() {\n\n\tfile := open()\n\tdefer file.close()\n\n\tuse(file)\n}\n";

    try expect_count(.go, followed, 1);
    try testing.expect_quiet(@This(), .go, braced);
    try testing.expect_quiet(@This(), .go, blank);
}

test "a declaration the defer releases joins the acquisition below it" {
    const second = "fn emit(gpa: Allocator) void {\n    var section = Section.init(gpa);\n" ++
        "    var params = Section.init(gpa);\n    defer {\n        section.deinit();\n" ++
        "        params.deinit();\n    }\n\n    use(&section, &params);\n}\n";

    const filled = "fn make(gpa: Allocator) !*Texture {\n" ++
        "    var texture = try gpa.create(Texture);\n    texture.* = .{ .size = 1 };\n" ++
        "    errdefer gpa.destroy(texture);\n\n    return texture;\n}\n";

    const input = "fn run(gpa: Allocator) !void {\n    var iter = Iterator{ .items = &.{} };\n" ++
        "    var res = try parse(gpa, &iter);\n    defer res.deinit();\n\n    use(res);\n}\n";

    const called = "fn run(gpa: Allocator) !void {\n    iter.reset();\n" ++
        "    var res = try parse(gpa, &iter);\n    defer res.deinit();\n\n    use(res);\n}\n";

    try testing.expect_quiet(@This(), .zig, second);
    try testing.expect_quiet(@This(), .zig, filled);
    try testing.expect_quiet(@This(), .zig, input);
    try expect_count(.zig, called, 1);
}

test "a multi-line acquisition is fenced from its defer by exactly one blank line" {
    const fenced = "fn run(gpa: Allocator) u8 {\n    const limit = 4;\n\n" ++
        "    const buffer = gpa.alloc(u8, limit) catch {\n        return 1;\n    };\n\n" ++
        "    defer gpa.free(buffer);\n\n    return use(buffer);\n}\n";

    const chained = "fn run(encoder: *Encoder) !void {\n    work();\n\n" ++
        "    encoder.frames[0] = .{\n        .depth = 0,\n    };\n\n" ++
        "    errdefer encoder.frames_release();\n    errdefer encoder.sections_end();\n\n" ++
        "    try encoder.run();\n}\n";

    const welded = "fn run(gpa: Allocator) u8 {\n    const limit = 4;\n\n" ++
        "    const buffer = gpa.alloc(u8, limit) catch {\n        return 1;\n    };\n" ++
        "    defer gpa.free(buffer);\n\n    return use(buffer);\n}\n";

    const welded_chain = "fn run(gpa: Allocator) u8 {\n    work();\n\n" ++
        "    const result = run_child(.{\n        .gpa = gpa,\n    });\n" ++
        "    defer gpa.free(result.stdout);\n    defer gpa.free(result.stderr);\n\n" ++
        "    return use(result);\n}\n";

    const doubled = "fn run(encoder: *Encoder) !void {\n    work();\n\n" ++
        "    encoder.frames[0] = .{\n        .depth = 0,\n    };\n\n" ++
        "    errdefer encoder.frames_release();\n\n    errdefer encoder.sections_end();\n\n" ++
        "    try encoder.run();\n}\n";

    try testing.expect_quiet(@This(), .zig, fenced);
    try testing.expect_quiet(@This(), .zig, chained);
    try expect_count(.zig, welded, 1);
    try expect_count(.zig, welded_chain, 2);
    try expect_count(.zig, doubled, 1);
}

test "a chain of defers closes the group after its last defer" {
    const welded = "func work() {\n\n\tfile := open()\n\tdefer file.close()\n" ++
        "\tdefer log.flush()\n\n\tuse(file)\n}\n";

    const crowded = "func work() {\n\n\tfile := open()\n\tdefer file.close()\n" ++
        "\tdefer log.flush()\n\tuse(file)\n}\n";

    const deferred = "fn work(gpa: Allocator) !void {\n\n" ++
        "    const buffer = try gpa.alloc(u8, 4);\n    defer gpa.free(buffer);\n" ++
        "    deferred_count += 1;\n\n    use(buffer);\n}\n";

    try testing.expect_quiet(@This(), .go, welded);
    try expect_count(.go, crowded, 1);
    try expect_count(.zig, deferred, 1);
}

test "a chain of defers set apart from the code above stands alone as a whole" {
    const source = "fn run(encoder: *Encoder, problem: *?Problem) !void {\n" ++
        "    if (extended) encoder.attach();\n    defer if (extended) encoder.detach();\n\n" ++
        "    errdefer encoder.output.deinit();\n    errdefer problem.* = encoder.problem;\n\n" ++
        "    try encoder.run();\n}\n";

    const crowded = "fn run(encoder: *Encoder, problem: *?Problem) !void {\n" ++
        "    if (extended) encoder.attach();\n    defer if (extended) encoder.detach();\n\n" ++
        "    errdefer encoder.output.deinit();\n    errdefer problem.* = encoder.problem;\n" ++
        "    try encoder.run();\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
    try expect_count(.zig, crowded, 1);
}

test "a single-line acquisition still welds to its defer" {
    const source = "fn run(gpa: Allocator) !void {\n    work();\n\n" ++
        "    const buffer = try gpa.alloc(u8, 4);\n\n    defer gpa.free(buffer);\n\n" ++
        "    use(buffer);\n}\n";

    try expect_count(.zig, source, 1);
}

test "a run of single-line declarations ending in the acquisition is one group" {
    const declarations = "fn run(gpa: Allocator, io: Io) !void {\n    work();\n\n" ++
        "    const root = paths.root;\n    const sub = paths.sub;\n" ++
        "    var directory = try open(io, root, sub);\n    defer directory.close(io);\n\n" ++
        "    use(directory, gpa);\n}\n";

    const opened = "fn run(gpa: Allocator, io: Io) !void {\n    const root = paths.root;\n" ++
        "    var directory = try open(io, root);\n    defer directory.close(io);\n\n" ++
        "    use(directory, gpa);\n}\n";

    const statement = "fn run(gpa: Allocator, io: Io) !void {\n    work();\n" ++
        "    const root = paths.root;\n    var directory = try open(io, root);\n" ++
        "    defer directory.close(io);\n\n    use(directory, gpa);\n}\n";

    const multi_line = "fn run(gpa: Allocator, io: Io) !void {\n    const options = .{\n" ++
        "        .iterate = true,\n    };\n    var directory = try open(io, options);\n" ++
        "    defer directory.close(io);\n\n    use(directory, gpa);\n}\n";

    try testing.expect_quiet(@This(), .zig, declarations);
    try testing.expect_quiet(@This(), .zig, opened);
    try expect_count(.zig, statement, 1);
    try expect_count(.zig, multi_line, 1);
}

test "a comment above an allocation still needs a blank line above the comment" {
    const crowded = "fn run(gpa: Allocator) !void {\n    work();\n    // The scratch buffer.\n" ++
        "    const size = 4;\n    const buffer = try gpa.alloc(u8, size);\n" ++
        "    defer gpa.free(buffer);\n\n    use(buffer);\n}\n";

    const apart = "fn run(gpa: Allocator) !void {\n    work();\n\n    // The scratch buffer.\n" ++
        "    const size = 4;\n    const buffer = try gpa.alloc(u8, size);\n" ++
        "    defer gpa.free(buffer);\n\n    use(buffer);\n}\n";

    const trailing = "fn run(gpa: Allocator, count: usize) !void {\n" ++
        "    work(); // the request:\n    const bytes = try gpa.alloc(u8, count);\n" ++
        "    defer gpa.free(bytes);\n\n    use(bytes);\n}\n";

    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = crowded,
    });

    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = trailing,
    });

    try testing.expect_quiet(@This(), .zig, apart);
}

test "a chain of defers that opens its block has nothing to pair with" {
    const zig = "pub fn take(m: *M) Files {\n    defer m.files = .empty;\n" ++
        "    defer m.contents = .empty;\n    return borrow(m);\n}\n";

    const go = "func work() {\n\tdefer a.close()\n\tdefer b.close()\n\tuse(a, b)\n}\n";

    const checked = "func work() {\n\tif err != nil {\n\t\treturn\n\t}\n" ++
        "\tdefer a.close()\n\tuse(a)\n}\n";

    try testing.expect_quiet(@This(), .zig, zig);
    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .go, checked);
}

test "a comment above a set apart defer belongs to the defer" {
    const source = "fn run(arg: []const u8, index: usize) void {\n" ++
        "    const short = names.short orelse return;\n    check(short, arg[index]);\n\n" ++
        "    // Set the state before returning.\n    defer {\n        state = .normal;\n" ++
        "    }\n\n    finish(short);\n}\n";

    const welded = "fn run(arg: []const u8, index: usize) void {\n" ++
        "    const short = names.short orelse return;\n    check(short, arg[index]);\n" ++
        "    // Set the state before returning.\n    defer {\n        state = .normal;\n" ++
        "    }\n\n    finish(short);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
    try expect_count(.zig, welded, 1);
}

test "a deferred block is a link in a chain of defers" {
    const source = "fn run(pool: *Pool, log: *Log) void {\n    pool.start();\n" ++
        "    pool.wait();\n\n    defer {\n        log.flush();\n    }\n" ++
        "    defer log.close();\n\n    work();\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a package name is no receiver" {
    const package = "const std = @import(\"std\");\n\nfn run(buffer: []u8) void {\n" ++
        "    std.debug.print(\"start\", .{});\n\n" ++
        "    defer std.heap.page_allocator.free(buffer);\n\n    use(buffer);\n}\n";

    const receiver = "fn run(heap: *Heap, buffer: []u8) void {\n    heap.prepare();\n\n" ++
        "    defer heap.free(buffer);\n\n    use(buffer);\n}\n";

    try testing.expect_quiet(@This(), .zig, package);
    try expect_count(.zig, receiver, 1);
}

test "a chain of defers releases every path its defers name" {
    const source = "fn init(self: *Self, gpa: Allocator) !void {\n    work();\n\n" ++
        "    self.first = try First.init(gpa);\n    self.second = try Second.init(gpa);\n" ++
        "    errdefer self.first.deinit(gpa);\n    errdefer self.second.deinit(gpa);\n\n" ++
        "    use(self);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a statement named like the defer word is no defer" {
    const source = "fn run(state: *State) void {\n    setup();\n\n    work();\n" ++
        "    deferred_count += 1;\n    defer cleanup(state);\n\n    use(state);\n}\n";

    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = source,
    });
}

test "the finding names the side of the pair that is wrong" {
    const split = "fn run(gpa: Allocator) !void {\n    work();\n\n" ++
        "    const a = try gpa.alloc(u8, 10);\n\n    defer gpa.free(a);\n\n    use(a);\n}\n";

    const above = "fn run(gpa: Allocator) !void {\n    work();\n" ++
        "    const a = try gpa.alloc(u8, 10);\n    defer gpa.free(a);\n\n    use(a);\n}\n";

    const below = "fn run(gpa: Allocator) !void {\n    work();\n\n" ++
        "    const a = try gpa.alloc(u8, 10);\n    defer gpa.free(a);\n    use(a);\n}\n";

    const both = "fn run(gpa: Allocator) !void {\n    work();\n" ++
        "    const a = try gpa.alloc(u8, 10);\n    defer gpa.free(a);\n    use(a);\n}\n";

    const welded = "fn run(gpa: Allocator) u8 {\n    work();\n\n" ++
        "    const a = gpa.alloc(u8, 10) catch {\n        return 1;\n    };\n" ++
        "    defer gpa.free(a);\n\n    return use(a);\n}\n";

    const crowded = "fn run(gpa: Allocator) !void {\n    work();\n\n" ++
        "    const a = try gpa.alloc(u8, 10);\n\n    defer gpa.free(a);\n    use(a);\n}\n";

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = split,
    });

    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = above,
    });

    try expect_message(&.{
        .message = "the defer is not set off by a blank line below it",
        .source = below,
    });

    try expect_message(&.{
        .message = "the allocation and its defer are not set off by blank lines",
        .source = both,
    });

    try expect_message(&.{
        .message = "the multi-line allocation is not fenced from its defer by a blank line",
        .source = welded,
    });

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer; " ++
            "the defer is not set off by a blank line below it",
        .source = crowded,
    });
}

test "a blank line inside a deferred block is not a gap in the pair" {
    const source = "fn work() void {\n    const f = open();\n    defer {\n" ++
        "        f.flush();\n\n        f.deinit();\n    }\n\n    use(f);\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "assertions and exiting guards before a defer are passed over" {
    const assertions = "fn run(count: usize) void {\n    assert(count > 0);\n" ++
        "    assert(count < 9);\n    defer abandon();\n\n    work();\n}\n";

    const guards = "fn run(a: bool, b: bool) void {\n    if (a) return;\n" ++
        "    if (b) return;\n    defer abandon();\n\n    work();\n}\n";

    const checked = "fn run() void {\n    const descriptor = open();\n" ++
        "    if (descriptor < 0) return;\n    defer close(descriptor);\n\n" ++
        "    use(descriptor);\n}\n";

    const assert_between = "fn run(pipe: HANDLE) !void {\n" ++
        "    var parent: HANDLE = undefined;\n" ++
        "    const read_size = try ReadFile(pipe, asBytes(&parent), null);\n" ++
        "    assert(read_size == @sizeOf(@TypeOf(parent)));\n" ++
        "    defer CloseHandle(parent);\n\n" ++
        "    try WaitForSingleObject(parent, INFINITE);\n}\n";

    const filtered = "fn visit(worker: *Worker, file: *File) void {\n" ++
        "    assert(file.name.len > 0);\n\n" ++
        "    const carried = contains(worker.carried, file.name);\n" ++
        "    if (carried != worker.residue) return;\n" ++
        "    defer _ = worker.arena.reset(.retain_capacity);\n\n    work();\n}\n";

    try testing.expect_quiet(@This(), .zig, assertions);
    try testing.expect_quiet(@This(), .zig, guards);
    try testing.expect_quiet(@This(), .zig, checked);
    try testing.expect_quiet(@This(), .zig, filtered);
    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = assert_between,
    });
}

test "a package alias and a bare call are no resource receivers" {
    const aliased = "const std = @import(\"std\");\nconst log = std.log;\n\nfn run() void {\n" ++
        "    log.info(\"start\", .{});\n\n    defer log.info(\"stop\", .{});\n\n    step();\n}\n";

    const bare = "fn run() void {\n    work();\n\n    defer work();\n\n    step();\n}\n";

    try testing.expect_quiet(@This(), .zig, aliased);
    try testing.expect_quiet(@This(), .zig, bare);
}

test "other code separating an allocation from its defer reports" {
    const tight = "fn run(gpa: Allocator, count: usize) !void {\n" ++
        "    const bytes = try gpa.alloc(u8, count);\n    work();\n" ++
        "    defer gpa.free(bytes);\n\n    use(bytes);\n}\n";

    const spaced = "fn run(gpa: Allocator, count: usize) !void {\n" ++
        "    const bytes = try gpa.alloc(u8, count);\n\n    work();\n\n" ++
        "    defer gpa.free(bytes);\n\n    use(bytes);\n}\n";

    const paired = "fn run(gpa: Allocator) !void {\n" ++
        "    const a = try gpa.alloc(u8, 4);\n    const b = try gpa.alloc(u8, 4);\n" ++
        "    defer gpa.free(b);\n    defer gpa.free(a);\n\n    use(a, b);\n}\n";

    const restored = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    const level = std.testing.log_level;\n    std.testing.log_level = .err;\n" ++
        "    defer std.testing.log_level = level;\n\n    work();\n}\n";

    const allocator_only = "fn run(arena: *Arena, other: []u8) void {\n" ++
        "    const gpa = arena.allocator();\n\n    work();\n\n    defer gpa.free(other);\n\n" ++
        "    finish();\n}\n";

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = tight,
    });

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = spaced,
    });
    try testing.expect_quiet(@This(), .zig, paired);
    try testing.expect_quiet(@This(), .zig, restored);
    try testing.expect_quiet(@This(), .zig, allocator_only);
}

test "a zig assertion-only defer postcondition is skipped while a release assert stays" {
    const postconditions = "fn run(state: *State, list: *List, count: usize) void {\n" ++
        "    work();\n    defer assert(state.* == .free);\n" ++
        "    defer assert(list.items.len == count + 1);\n" ++
        "    defer std.debug." ++ "assert(state.done());\n    finish();\n}\n";

    const release_crowded = "fn run() void {\n" ++
        "    var debug = DebugAllocator(.{}){};\n    defer assert(debug.deinit() == .ok);\n" ++
        "    work();\n}\n";

    const release_grouped = "fn run() void {\n" ++
        "    var debug = DebugAllocator(.{}){};\n    defer assert(debug.deinit() == .ok);\n\n" ++
        "    work();\n}\n";

    try testing.expect_quiet(@This(), .zig, postconditions);

    try expect_message(&.{
        .message = "the defer is not set off by a blank line below it",
        .source = release_crowded,
    });

    try testing.expect_quiet(@This(), .zig, release_grouped);
}

test "a local namespace alias is no separated allocation" {
    const local_log = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    const log = std.log;\n    log.info(\"start\", .{});\n\n" ++
        "    defer log.info(\"stop\", .{});\n\n    step();\n}\n";

    const local_spaced = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    const log = std.log;\n\n    log.info(\"start\", .{});\n\n" ++
        "    defer log.info(\"stop\", .{});\n\n    step();\n}\n";

    const local_debug = "fn run() void {\n    const debug = std.debug;\n\n" ++
        "    work();\n\n    defer debug.print(\"stop\\n\", .{});\n\n    step();\n}\n";

    const local_scoped = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    const log = std.log.scoped(.app);\n\n    log.info(\"start\", .{});\n\n" ++
        "    defer log.info(\"stop\", .{});\n\n    step();\n}\n";

    const direct_alias = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    const log = std.log;\n\n    defer log.info(\"stop\", .{});\n\n    step();\n}\n";

    const local_resource = "fn run(gpa: Allocator) !void {\n" ++
        "    const logger = try Logger.init(gpa);\n    work();\n" ++
        "    defer logger.deinit(gpa);\n\n    step();\n}\n";

    try testing.expect_quiet(@This(), .zig, local_log);
    try testing.expect_quiet(@This(), .zig, local_spaced);
    try testing.expect_quiet(@This(), .zig, local_debug);
    try testing.expect_quiet(@This(), .zig, local_scoped);
    try testing.expect_quiet(@This(), .zig, direct_alias);

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = local_resource,
    });
}

test "an acquiring guard or expectation is not passed over" {
    const address_guard = "fn run(gpa: Allocator) !void {\n" ++
        "    var golden: Golden = undefined;\n\n" ++
        "    if (!try load(gpa, &golden)) return;\n" ++
        "    defer golden.deinit(gpa);\n\n    use(&golden);\n}\n";

    const method_guard = "fn run(gpa: Allocator) !void {\n" ++
        "    var instance = Instance.init(gpa);\n\n" ++
        "    if (!try instance.claim()) return;\n" ++
        "    defer instance.release();\n\n    use(&instance);\n}\n";

    const expectation = "fn run() !void {\n" ++
        "    var printer = Printer.init();\n\n" ++
        "    try testing.expect(printer.font_add(1));\n" ++
        "    defer printer.fonts_release();\n\n    use(&printer);\n}\n";

    const adjacent_check = "fn run() void {\n    work();\n\n" ++
        "    const file = open();\n    if (file.is_null()) return;\n" ++
        "    defer file.close();\n\n    use(file);\n}\n";

    const body_address = "fn run() void {\n    const file = open();\n" ++
        "    if (file.invalid) {\n        log_err(&file);\n        return;\n    }\n" ++
        "    defer file.close();\n\n    use(file);\n}\n";

    const split_address = "fn run(gpa: Allocator) !void {\n" ++
        "    var golden: Golden = undefined;\n\n" ++
        "    if (!try load(gpa, &golden)) return;\n\n" ++
        "    defer golden.deinit(gpa);\n\n    use(&golden);\n}\n";

    const split_method = "fn run(gpa: Allocator) !void {\n" ++
        "    var instance = Instance.init(gpa);\n\n" ++
        "    if (!try instance.claim()) return;\n\n" ++
        "    defer instance.release();\n\n    use(&instance);\n}\n";

    const crowded_expect = "fn run() !void {\n" ++
        "    var printer = Printer.init();\n    work();\n" ++
        "    try testing.expect(printer.font_add(1));\n" ++
        "    defer printer.fonts_release();\n\n    use(&printer);\n}\n";

    try testing.expect_quiet(@This(), .zig, address_guard);
    try testing.expect_quiet(@This(), .zig, method_guard);
    try testing.expect_quiet(@This(), .zig, expectation);
    try testing.expect_quiet(@This(), .zig, adjacent_check);
    try testing.expect_quiet(@This(), .zig, body_address);

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = split_address,
    });

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = split_method,
    });

    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = crowded_expect,
    });
}

test "a saved or looked-up value is not a separated allocation" {
    const level_restore = "fn run() void {\n    const level = level_get();\n" ++
        "    level_set(0);\n    defer level_set(level);\n\n    work();\n}\n";

    const state_lock = "fn run() void {\n    const state = state_of();\n\n" ++
        "    lock(state);\n    defer unlock(state);\n\n    work();\n}\n";

    const path_remove = "fn run() !void {\n    const path = path_of();\n\n" ++
        "    try make(path);\n    defer remove(path);\n\n    work();\n}\n";

    const loop_advance = "fn walk(first: ?*Node) void {\n    var child = first;\n\n" ++
        "    while (child) |node| {\n        const next = node.next;\n\n" ++
        "        work(node);\n        defer child = next;\n    }\n}\n";

    const loop_apart = "fn walk(first: ?*Node) void {\n    var child = first;\n\n" ++
        "    while (child) |node| {\n        const next = node.next;\n" ++
        "        work(node);\n\n        defer child = next;\n\n" ++
        "        finish(node);\n    }\n}\n";

    const gpa_argument = "fn run(arena: *Arena, other: *List) void {\n" ++
        "    const gpa = arena.allocator();\n\n    work();\n\n" ++
        "    defer other.deinit(gpa);\n\n    finish();\n}\n";

    const separated_deinit = "fn run(gpa: Allocator) !void {\n" ++
        "    var list = try List.init(gpa);\n    work();\n" ++
        "    defer list.deinit(gpa);\n\n    use(&list);\n}\n";

    const separated_close = "fn run() !void {\n    const file = try open();\n" ++
        "    work();\n    defer file.close();\n\n    use(file);\n}\n";

    const separated_destroy = "fn run(gpa: Allocator) !void {\n" ++
        "    const item = try gpa.create(Item);\n    work();\n" ++
        "    defer gpa.destroy(item);\n\n    use(item);\n}\n";

    try testing.expect_quiet(@This(), .zig, level_restore);
    try testing.expect_quiet(@This(), .zig, state_lock);
    try testing.expect_quiet(@This(), .zig, path_remove);
    try testing.expect_quiet(@This(), .zig, loop_advance);
    try testing.expect_quiet(@This(), .zig, loop_apart);
    try testing.expect_quiet(@This(), .zig, gpa_argument);

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = separated_deinit,
    });

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = separated_close,
    });

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = separated_destroy,
    });
}

test "a multi-line braced guard allows internal and fencing blank lines" {
    const fenced = "fn run() !void {\n    const color = create(1);\n\n" ++
        "    if (color == null) {\n        return error.CreateFailed;\n    }\n\n" ++
        "    defer delete(color.?);\n\n    use(color.?);\n}\n";

    const above_only = "fn run() !void {\n    const color = create(1);\n\n" ++
        "    if (color == null) {\n        return error.CreateFailed;\n    }\n" ++
        "    defer delete(color.?);\n\n    use(color.?);\n}\n";

    const below_only = "fn run() !void {\n    const color = create(1);\n" ++
        "    if (color == null) {\n        return error.CreateFailed;\n    }\n\n" ++
        "    defer delete(color.?);\n\n    use(color.?);\n}\n";

    const internal_blank = "fn run() !void {\n    const color = create(1);\n\n" ++
        "    if (color == null) {\n        log_failure();\n\n" ++
        "        return error.CreateFailed;\n    }\n\n" ++
        "    defer delete(color.?);\n\n    use(color.?);\n}\n";

    const welded_internal = "fn run() !void {\n    const color = create(1);\n" ++
        "    if (color == null) {\n        log_failure();\n\n" ++
        "        return error.CreateFailed;\n    }\n" ++
        "    defer delete(color.?);\n\n    use(color.?);\n}\n";

    const single_guard_above = "fn run() void {\n    const descriptor = open();\n\n" ++
        "    if (descriptor < 0) return;\n    defer close(descriptor);\n\n" ++
        "    use(descriptor);\n}\n";

    const single_guard_below = "fn run() void {\n    const descriptor = open();\n" ++
        "    if (descriptor < 0) return;\n\n    defer close(descriptor);\n\n" ++
        "    use(descriptor);\n}\n";

    const double_above = "fn run() !void {\n    const color = create(1);\n\n\n" ++
        "    if (color == null) {\n        return error.CreateFailed;\n    }\n\n" ++
        "    defer delete(color.?);\n\n    use(color.?);\n}\n";

    const double_below = "fn run() !void {\n    const color = create(1);\n\n" ++
        "    if (color == null) {\n        return error.CreateFailed;\n    }\n\n\n" ++
        "    defer delete(color.?);\n\n    use(color.?);\n}\n";

    const unguarded = "fn run() void {\n    const color = create(1);\n\n" ++
        "    defer delete(color.?);\n\n    use(color.?);\n}\n";

    try testing.expect_quiet(@This(), .zig, fenced);
    try testing.expect_quiet(@This(), .zig, above_only);
    try testing.expect_quiet(@This(), .zig, below_only);
    try testing.expect_quiet(@This(), .zig, internal_blank);
    try testing.expect_quiet(@This(), .zig, welded_internal);

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = single_guard_above,
    });

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = single_guard_below,
    });

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = double_above,
    });

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = double_below,
    });

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = unguarded,
    });
}

test "a zig destructuring declaration groups and pairs each declared name" {
    const grouped_first = "fn run(gpa: Allocator) !void {\n    work();\n\n" ++
        "    const limit = 4;\n    const first, const second = try pair(gpa, limit);\n" ++
        "    defer first.deinit(gpa);\n\n    use(first, second);\n}\n";

    const grouped_second = "fn run(gpa: Allocator) !void {\n    work();\n\n" ++
        "    const limit = 4;\n    var first, var second = try pair(gpa, limit);\n" ++
        "    defer second.deinit(gpa);\n\n    use(first, second);\n}\n";

    const earlier_run = "fn run(gpa: Allocator, limit: usize) !void {\n    work();\n\n" ++
        "    const count, const offset = bounds(limit);\n" ++
        "    const bytes = try gpa.alloc(u8, count);\n" ++
        "    defer gpa.free(bytes);\n\n    use(bytes, offset);\n}\n";

    const split_first = "fn run(gpa: Allocator, limit: usize) !void {\n" ++
        "    const first, const second = try pair(gpa, limit);\n\n" ++
        "    defer first.deinit(gpa);\n\n    use(first, second);\n}\n";

    const split_second = "fn run(gpa: Allocator, limit: usize) !void {\n" ++
        "    _, const second = try pair(gpa, limit);\n\n" ++
        "    defer second.deinit(gpa);\n\n    use(second);\n}\n";

    const crowded = "fn run(gpa: Allocator) !void {\n    work();\n" ++
        "    const limit = 4;\n    const first, const second = try pair(gpa, limit);\n" ++
        "    defer first.deinit(gpa);\n\n    use(first, second);\n}\n";

    const separated = "fn run(gpa: Allocator, limit: usize) !void {\n" ++
        "    const first, const second = try pair(gpa, limit);\n" ++
        "    work();\n    defer second.deinit(gpa);\n\n    use(first, second);\n}\n";

    try testing.expect_quiet(@This(), .zig, grouped_first);
    try testing.expect_quiet(@This(), .zig, grouped_second);
    try testing.expect_quiet(@This(), .zig, earlier_run);

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = split_first,
    });

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = split_second,
    });

    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = crowded,
    });

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = separated,
    });
}

test "assertions and read-only guards are passed over rather than treated as acquisitions" {
    const assert_count = "fn run(pool: *Pool) !void {\n    assert(pool.rows.count() > 0);\n\n" ++
        "    errdefer pool_delete(pool);\n\n    try work(pool);\n}\n";

    const assert_load = "fn run(window: *Window) void {\n" ++
        "    assert(!window.busy.load(.acquire));\n\n" ++
        "    defer window.busy.store(false, .release);\n\n    work(window);\n}\n";

    const assert_open = "fn run(pool: *Pool) !void {\n    assert(pool.is_open());\n\n" ++
        "    errdefer pool_delete(pool);\n\n    try work(pool);\n}\n";

    const assert_std = "const std = @import(\"std\");\n\nfn run(pool: *Pool) !void {\n" ++
        "    std.debug." ++ "assert(pool.is_open());\n\n" ++
        "    errdefer pool_delete(pool);\n\n    try work(pool);\n}\n";

    const guard_count = "fn run(pool: *Pool) !void {\n" ++
        "    if (pool.rows.count() == 0) return;\n\n" ++
        "    errdefer pool_delete(pool);\n\n    try work(pool);\n}\n";

    const guard_open = "fn run(pool: *Pool) !void {\n    if (!pool.is_open()) return;\n\n" ++
        "    errdefer pool_delete(pool);\n\n    try work(pool);\n}\n";

    const guard_load = "fn run(window: *Window) void {\n" ++
        "    if (window.busy.load(.acquire)) return;\n\n" ++
        "    defer window.busy.store(false, .release);\n\n    work(window);\n}\n";

    const guard_reader = "const Pool = struct {\n    rows: u32,\n\n" ++
        "    fn active(pool: *const Pool) bool {\n        return pool.rows > 0;\n    }\n};\n\n" ++
        "fn run(pool: *Pool) !void {\n    if (!pool.active()) return;\n\n" ++
        "    errdefer pool_delete(pool);\n\n    try work(pool);\n}\n";

    const guard_save = "fn run(painting: *Painting) void {\n    if (!painting.save()) return;\n" ++
        "    defer painting.restore();\n\n    draw(painting);\n}\n";

    const split_save = "fn run(painting: *Painting) void {\n" ++
        "    if (!painting.save()) return;\n\n" ++
        "    defer painting.restore();\n\n    draw(painting);\n}\n";

    try testing.expect_quiet(@This(), .zig, assert_count);
    try testing.expect_quiet(@This(), .zig, assert_load);
    try testing.expect_quiet(@This(), .zig, assert_open);
    try testing.expect_quiet(@This(), .zig, assert_std);
    try testing.expect_quiet(@This(), .zig, guard_count);
    try testing.expect_quiet(@This(), .zig, guard_open);
    try testing.expect_quiet(@This(), .zig, guard_load);
    try testing.expect_quiet(@This(), .zig, guard_reader);
    try testing.expect_quiet(@This(), .zig, guard_save);

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = split_save,
    });
}

test "a call given a value by name or a block that fills it counts as the acquisition" {
    const by_name = "fn run(pool: *Pool) !void {\n    const menu = &pool.menu;\n\n" ++
        "    try build_menu(menu);\n    defer menu.destroy();\n\n    use(menu);\n}\n";

    const second_defer = "fn run() !void {\n    const held = try fixture_create();\n" ++
        "    defer fixture_destroy(held);\n\n    try connect(held, 4);\n" ++
        "    defer held.deinit();\n\n    use(held);\n}\n";

    const filled_block = "fn run() !void {\n    var rows: Rows = .empty;\n\n    {\n" ++
        "        try rows.append(1);\n    }\n\n    defer rows.free();\n\n    use(rows);\n}\n";

    const filled_if = "fn run(flag: bool) !void {\n    var rows: Rows = .empty;\n\n" ++
        "    if (flag) {\n        try rows.append(1);\n    } else {\n" ++
        "        try rows.append(2);\n    }\n\n    defer rows.free();\n\n    use(rows);\n}\n";

    const filled_switch = "fn run(kind: Kind) !void {\n    var rows: Rows = .empty;\n\n" ++
        "    switch (kind) {\n        .first => try rows.append(1),\n" ++
        "        .second => try rows.append(2),\n    }\n\n    defer rows.free();\n\n" ++
        "    use(rows);\n}\n";

    const filled_loop = "fn run(items: []const u32) !void {\n    var rows: Rows = .empty;\n\n" ++
        "    for (items) |item| {\n        try rows.append(item);\n    }\n\n" ++
        "    defer rows.free();\n\n    use(rows);\n}\n";

    const filled_while = "fn run(source: *Source) !void {\n    var rows: Rows = .empty;\n\n" ++
        "    while (source.next()) |item| {\n        try rows.append(item);\n    }\n\n" ++
        "    defer rows.free();\n\n    use(rows);\n}\n";

    const read_only_block = "fn run(gpa: Allocator) !void {\n" ++
        "    const rows = try Rows.init(gpa);\n\n    if (rows.count() > 0) {\n" ++
        "        log(1);\n    } else {\n        log(0);\n    }\n\n" ++
        "    defer rows.free();\n\n    use(rows);\n}\n";

    const welded_block = "fn run(flag: bool) !void {\n    var rows: Rows = .empty;\n\n" ++
        "    if (flag) {\n        try rows.append(1);\n    } else {\n" ++
        "        try rows.append(2);\n    }\n    defer rows.free();\n\n    use(rows);\n}\n";

    try testing.expect_quiet(@This(), .zig, by_name);
    try testing.expect_quiet(@This(), .zig, second_defer);
    try testing.expect_quiet(@This(), .zig, filled_block);
    try testing.expect_quiet(@This(), .zig, filled_if);
    try testing.expect_quiet(@This(), .zig, filled_switch);
    try testing.expect_quiet(@This(), .zig, filled_loop);
    try testing.expect_quiet(@This(), .zig, filled_while);

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = read_only_block,
    });

    try expect_message(&.{
        .message = "the multi-line allocation is not fenced from its defer by a blank line",
        .source = welded_block,
    });
}

test "a saved value matching its field name and a local log or print alias group cleanly" {
    const saved_field = "fn run(held: *Held) void {\n    work();\n\n" ++
        "    const level = held.level;\n    held.level = 3;\n" ++
        "    defer held.level = level;\n\n    step();\n}\n";

    const saved_crowded_above = "fn run(held: *Held) void {\n    work();\n" ++
        "    const level = held.level;\n    held.level = 3;\n" ++
        "    defer held.level = level;\n\n    step();\n}\n";

    const saved_crowded_below = "fn run(held: *Held) void {\n    work();\n\n" ++
        "    const level = held.level;\n    held.level = 3;\n" ++
        "    defer held.level = level;\n    step();\n}\n";

    const saved_used = "fn run(held: *Held) void {\n    work();\n\n" ++
        "    const level = held.level;\n    use(level);\n" ++
        "    defer held.level = level;\n\n    step();\n}\n";

    const local_log = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    const log = std.log;\n    log.info(\"start\", .{});\n" ++
        "    defer log.info(\"stop\", .{});\n\n    step();\n}\n";

    const local_log_after = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    work();\n\n    const log = std.log;\n    log.info(\"start\", .{});\n" ++
        "    defer log.info(\"stop\", .{});\n\n    step();\n}\n";

    const local_print = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    const print = std.debug.print;\n    print(\"start\", .{});\n" ++
        "    defer print(\"stop\", .{});\n\n    step();\n}\n";

    const local_scoped = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    const log = std.log.scoped(.app);\n    log.info(\"start\", .{});\n" ++
        "    defer log.info(\"stop\", .{});\n\n    step();\n}\n";

    const local_log_crowded = "const std = @import(\"std\");\n\nfn run() void {\n" ++
        "    work();\n    const log = std.log;\n    log.info(\"start\", .{});\n" ++
        "    defer log.info(\"stop\", .{});\n\n    step();\n}\n";

    const unrelated_alias = "const std = @import(\"std\");\n\nfn run(file: *File) void {\n" ++
        "    const log = std.log;\n    file.open();\n" ++
        "    defer file.close();\n\n    log.info(\"done\", .{});\n}\n";

    try testing.expect_quiet(@This(), .zig, saved_field);
    try testing.expect_quiet(@This(), .zig, local_log);
    try testing.expect_quiet(@This(), .zig, local_log_after);
    try testing.expect_quiet(@This(), .zig, local_print);
    try testing.expect_quiet(@This(), .zig, local_scoped);

    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = saved_crowded_above,
    });

    try expect_message(&.{
        .message = "the defer is not set off by a blank line below it",
        .source = saved_crowded_below,
    });

    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = saved_used,
    });

    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = local_log_crowded,
    });

    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = unrelated_alias,
    });
}

test "a declaration joins a call, memset, loop, out-param, or field write that fills it" {
    const capacity = "fn run(gpa: Allocator, count: usize) !void {\n    work();\n\n" ++
        "    var stash: Map = .{};\n    try stash.ensureTotalCapacity(gpa, count);\n" ++
        "    errdefer stash.deinit(gpa);\n\n    use(&stash);\n}\n";

    const menu_open = "fn run(gpa: Allocator) !void {\n    work();\n\n" ++
        "    const menu = try gpa.create(Menu);\n    try menu.open();\n" ++
        "    defer gpa.destroy(menu);\n\n    use(menu);\n}\n";

    const memset_fill = "fn run(gpa: Allocator, count: usize) !void {\n    work();\n\n" ++
        "    const buf = try gpa.alloc(u8, count);\n    @memset(buf, 0);\n" ++
        "    defer gpa.free(buf);\n\n    use(buf);\n}\n";

    const loop_fill = "fn run(gpa: Allocator, count: usize) !void {\n    work();\n\n" ++
        "    const used = try gpa.alloc(bool, count);\n    for (used) |*u| u.* = false;\n" ++
        "    defer gpa.free(used);\n\n    use(used);\n}\n";

    const loop_read = "fn run(gpa: Allocator, count: usize) !void {\n" ++
        "    const used = try gpa.alloc(bool, count);\n    for (used) |u| log(u);\n" ++
        "    defer gpa.free(used);\n\n    use(used);\n}\n";

    const out_parameter = "fn run(lib: *Lib) void {\n    const x = blk: {\n" ++
        "        var fmt_mask: ?*Mask = null;\n" ++
        "        _ = lib.snd_pcm_format_mask_malloc(&fmt_mask);\n" ++
        "        defer lib.snd_pcm_format_mask_free(fmt_mask);\n" ++
        "        lib.snd_pcm_format_mask_none(fmt_mask);\n" ++
        "        break :blk 0;\n    };\n    _ = x;\n}\n";

    try testing.expect_quiet(@This(), .zig, capacity);
    try testing.expect_quiet(@This(), .zig, menu_open);
    try testing.expect_quiet(@This(), .zig, memset_fill);
    try testing.expect_quiet(@This(), .zig, loop_fill);

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = loop_read,
    });

    try expect_message(&.{
        .message = "the defer is not set off by a blank line below it",
        .source = out_parameter,
    });
}

test "a declaration joins field writes that initialize it" {
    const array_split = "fn run(gpa: Allocator) !void {\n    work();\n\n" ++
        "    var list: std.ArrayList(u8) = try .initCapacity(gpa, 4);\n" ++
        "    list.items.len = 0;\n    list.capacity = 4;\n\n" ++
        "    defer list.deinit(gpa);\n\n    use(list);\n}\n";

    const text_run = "fn run(px_per_pt: f32) !void {\n    work();\n\n" ++
        "    var run_obj = try TextRun.init();\n" ++
        "    run_obj.font_size_px = 12 * px_per_pt;\n    run_obj.px_density = 1;\n\n" ++
        "    defer run_obj.deinit();\n\n    use(run_obj);\n}\n";

    const texture_field = "fn run(gpa: Allocator) !*Texture {\n    work();\n\n" ++
        "    const texture = try gpa.create(Texture);\n    texture.width = 1;\n" ++
        "    texture.height = 2;\n    errdefer gpa.destroy(texture);\n\n    return texture;\n}\n";

    const texture_deref = "fn run(gpa: Allocator) !*Texture {\n    work();\n\n" ++
        "    const texture = try gpa.create(Texture);\n    texture.*.width = 1;\n" ++
        "    errdefer gpa.destroy(texture);\n\n    return texture;\n}\n";

    const reader_seek = "fn run(dis: *Dis) void {\n    work();\n\n" ++
        "    var reader: std.Io.Reader = .fixed(dis.code);\n    reader.seek = dis.pos;\n" ++
        "    defer dis.pos = reader.seek;\n\n    step(&reader);\n}\n";

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = array_split,
    });

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = text_run,
    });

    try testing.expect_quiet(@This(), .zig, texture_field);
    try testing.expect_quiet(@This(), .zig, texture_deref);
    try testing.expect_quiet(@This(), .zig, reader_seek);
}

test "a declaration-order chain, undefined init, or moved field reset is not separated" {
    const chain_two = "fn run(gpa: Allocator) !void {\n    const first = try gpa.create(T);\n" ++
        "    const second = try gpa.create(T);\n    defer gpa.destroy(first);\n" ++
        "    defer gpa.destroy(second);\n\n    use(first, second);\n}\n";

    const chain_three = "fn run(gpa: Allocator) !void {\n    const first = try gpa.create(T);\n" ++
        "    const second = try gpa.create(T);\n    const third = try gpa.create(T);\n" ++
        "    defer gpa.destroy(first);\n    defer gpa.destroy(second);\n" ++
        "    defer gpa.destroy(third);\n\n    use(first, second, third);\n}\n";

    const missing_second = "fn run(gpa: Allocator) !void {\n" ++
        "    const first = try gpa.create(T);\n    const second = try gpa.create(T);\n" ++
        "    defer gpa.destroy(first);\n\n    use(first, second);\n}\n";

    const real_gap = "fn run(gpa: Allocator) !void {\n    const first = try gpa.create(T);\n" ++
        "    work();\n\n    const second = try gpa.create(T);\n    defer gpa.destroy(first);\n" ++
        "    defer gpa.destroy(second);\n\n    use(first, second);\n}\n";

    const undef_init = "fn run(gpa: Allocator) !void {\n    var built: Built = undefined;\n" ++
        "    const handle = try built.init(gpa);\n    defer built.deinit();\n\n" ++
        "    use(&built, handle);\n}\n";

    const move_strtab = "fn run(gpa: Allocator, header: *Header) void {\n" ++
        "    var strtab = header.strtab;\n    header.strtab = .empty;\n" ++
        "    defer strtab.deinit(gpa);\n\n    use(strtab);\n}\n";

    const move_sections = "fn run(gpa: Allocator, header: *Header) !void {\n" ++
        "    const sections = header.sections;\n    header.sections = &.{};\n" ++
        "    errdefer gpa.free(sections);\n\n    try use(sections);\n}\n";

    const wrong_field = "fn run(gpa: Allocator, header: *Header) void {\n" ++
        "    var strtab = header.strtab;\n    header.other = .empty;\n" ++
        "    defer strtab.deinit(gpa);\n\n    use(strtab);\n}\n";

    try testing.expect_quiet(@This(), .zig, chain_two);
    try testing.expect_quiet(@This(), .zig, chain_three);
    try testing.expect_quiet(@This(), .zig, undef_init);
    try testing.expect_quiet(@This(), .zig, move_strtab);
    try testing.expect_quiet(@This(), .zig, move_sections);

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = missing_second,
    });

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = real_gap,
    });

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = wrong_field,
    });
}

test "a set-off defer does not pair by the root of a sibling or child member path" {
    const sibling_call = "fn run(self: *Self) void {\n    self.trace.start();\n\n" ++
        "    defer self.bus.stop();\n\n    work();\n}\n";

    const parent_call = "fn run(self: *Self) void {\n    self.trace.start();\n\n" ++
        "    defer self.verify();\n\n    work();\n}\n";

    const same_call = "fn run(self: *Self) void {\n    self.trace.start();\n\n" ++
        "    defer self.trace.stop();\n\n    work();\n}\n";

    const sibling_field = "fn run(state: *State) void {\n    state.count = 0;\n\n" ++
        "    defer if (state.ready) {\n        state.other = 1;\n    };\n\n    work();\n}\n";

    const same_field = "fn run(state: *State) void {\n    state.count = 0;\n\n" ++
        "    defer state.count = 1;\n\n    work();\n}\n";

    const child_to_parent = "fn run(self: *Self) void {\n" ++
        "    _ = self.child.wait() catch {};\n\n    defer self.* = undefined;\n\n    work();\n}\n";

    const terminal_cursor = "fn run(screen: *Screen) void {\n" ++
        "    screen.cursor.pending_wrap = false;\n\n" ++
        "    defer if (screen.cursor.semantic_content != .output) {\n" ++
        "        screen.semantic_content_clear_eol();\n    } else {\n" ++
        "        screen.page_row();\n    };\n\n    work();\n}\n";

    try testing.expect_quiet(@This(), .zig, sibling_call);
    try testing.expect_quiet(@This(), .zig, parent_call);
    try testing.expect_quiet(@This(), .zig, sibling_field);
    try testing.expect_quiet(@This(), .zig, child_to_parent);
    try testing.expect_quiet(@This(), .zig, terminal_cursor);

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = same_call,
    });

    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = same_field,
    });
}

test "a deferred statement with else or anonymous literals is read to its full end" {
    const defer_if_else = "fn run(state: *State) void {\n    work();\n\n" ++
        "    defer if (state.ready) {\n        state.a = 1;\n    } else {\n" ++
        "        state.b = 2;\n    };\n\n    finish();\n}\n";

    const errdefer_else_if = "fn run(a: bool, b: bool) !void {\n    work();\n\n" ++
        "    errdefer if (a) {\n        one();\n    } else if (b) {\n" ++
        "        two();\n    };\n\n    try finish();\n}\n";

    const defer_while_else = "fn run(cond: bool) void {\n    work();\n\n" ++
        "    defer while (cond) {\n        one();\n    } else {\n" ++
        "        two();\n    };\n\n    finish();\n}\n";

    const defer_for_else = "fn run(items: []u8) void {\n    work();\n\n" ++
        "    defer for (items) |*item| {\n        item.* = 0;\n    } else {\n" ++
        "        two();\n    };\n\n    finish();\n}\n";

    const wrapped_errdefer = "const std = @import(\"std\");\nconst log = std.log;\n\n" ++
        "fn run(exit_status: ?u8) !void {\n    work();\n\n" ++
        "    errdefer log.err(\n        \"failed {?}\",\n        .{exit_status},\n    );\n\n" ++
        "    try finish();\n}\n";

    const split_semi = "fn run(state: *State) void {\n    work();\n\n" ++
        "    defer state.* = .{ .count = 0 }\n    ;\n\n    finish();\n}\n";

    const crowded_if_else = "fn run(state: *State) void {\n    work();\n\n" ++
        "    defer if (state.ready) {\n        state.a = 1;\n    } else {\n" ++
        "        state.b = 2;\n    };\n    finish();\n}\n";

    try testing.expect_quiet(@This(), .zig, defer_if_else);
    try testing.expect_quiet(@This(), .zig, errdefer_else_if);
    try testing.expect_quiet(@This(), .zig, defer_while_else);
    try testing.expect_quiet(@This(), .zig, defer_for_else);
    try testing.expect_quiet(@This(), .zig, wrapped_errdefer);
    try testing.expect_quiet(@This(), .zig, split_semi);

    try expect_message(&.{
        .message = "the defer is not set off by a blank line below it",
        .source = crowded_if_else,
    });
}

test "a lone defer crowded below reports only the missing blank below" {
    const bare_defer = "fn run() void {\n    work();\n\n    defer work();\n    work();\n}\n";

    const errdefer_print = "const std = @import(\"std\");\n\nfn run() !void {\n" ++
        "    work();\n\n    errdefer std.debug.print(\"x\", .{});\n    work();\n}\n";

    const block_chain = "fn run() void {\n    print(\"a\", .{});\n\n" ++
        "    defer {\n        print(\"b\", .{});\n    }\n" ++
        "    defer {\n        print(\"c\", .{});\n    }\n    print(\"d\", .{});\n}\n";

    try expect_message(&.{
        .message = "the defer is not set off by a blank line below it",
        .source = bare_defer,
    });

    try expect_message(&.{
        .message = "the defer is not set off by a blank line below it",
        .source = errdefer_print,
    });

    try expect_message(&.{
        .message = "the defer is not set off by a blank line below it",
        .source = block_chain,
    });
}

test "a defer under a passed-over guard or assertion or set-off defer stands alone" {
    const under_guard = "fn run(state: *State) void {\n    state.count = 0;\n\n" ++
        "    if (!begin()) return;\n    defer end();\n\n    work();\n}\n";

    const under_guard_crowded = "fn run(state: *State) void {\n    state.count = 0;\n\n" ++
        "    if (!begin()) return;\n    defer end();\n    work();\n}\n";

    const under_assert = "fn run(gpa: Allocator, state: *State) !void {\n" ++
        "    const a = try gpa.alloc(u8, 4);\n    defer gpa.free(a);\n\n" ++
        "    assert(state.count == 0);\n    errdefer state.other = 0;\n\n    try work(a);\n}\n";

    const past_defer = "fn run(state: *State) void {\n" ++
        "    if (state.ready) {\n        state.dirty = true;\n    }\n\n" ++
        "    defer work();\n\n    defer state.dirty = false;\n\n    finish();\n}\n";

    const past_errdefer = "fn run(self: *Self, ready: bool) !void {\n" ++
        "    if (ready) {\n        self.terminal_state.dirty = .true;\n    }\n\n" ++
        "    errdefer comptime unreachable;\n\n" ++
        "    defer self.terminal_state.dirty = .false;\n\n    finish();\n}\n";

    try testing.expect_quiet(@This(), .zig, under_guard);
    try testing.expect_quiet(@This(), .zig, under_assert);
    try testing.expect_quiet(@This(), .zig, past_defer);
    try testing.expect_quiet(@This(), .zig, past_errdefer);

    try expect_message(&.{
        .message = "the defer is not set off by a blank line below it",
        .source = under_guard_crowded,
    });
}

test "TIGER-456 an assertion on the acquired value is passed over" {
    const quiet = "fn run(env: *Env, first: u32) !void {\n" ++
        "    use(env);\n" ++
        "\n" ++
        "    const object = env.find_class(\"java/lang/Throwable\");\n" ++
        "    try std.testing.expect(object != null);\n" ++
        "    defer env.delete_local_ref(object);\n" ++
        "\n" ++
        "    use(env);\n" ++
        "\n" ++
        "    const count = first +% 1;\n" ++
        "    assert(count > 0);\n" ++
        "    assert(count < 9);\n" ++
        "    defer abandon();\n" ++
        "\n" ++
        "    work();\n" ++
        "}\n";

    const separated = "fn run(pipe: HANDLE) !void {\n" ++
        "    var parent: HANDLE = undefined;\n" ++
        "    const read_size = try ReadFile(pipe, asBytes(&parent), null);\n" ++
        "    assert(read_size == @sizeOf(@TypeOf(parent)));\n" ++
        "    defer CloseHandle(parent);\n" ++
        "\n" ++
        "    use(parent);\n" ++
        "}\n";

    try testing.expect_quiet(@This(), .zig, quiet);

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = separated,
    });
}

test "TIGER-1818 an error check on the status an acquisition fills belongs to the pair" {
    const head = "fn run() !void {\n    var err: c_int = 0;\n\n" ++
        "    const encoder = encoder_create(1, &err);\n";

    const tail = "    defer encoder_destroy(encoder);\n\n    work();\n}\n";

    const switched = head ++ "    switch (err) {\n        0 => {},\n" ++
        "        else => return error.Unknown,\n    }\n" ++ tail;

    try testing.expect_quiet(@This(), .zig, head ++ "    try check(err);\n" ++ tail);
    try testing.expect_quiet(@This(), .zig, switched);

    try expect_message(&.{
        .message = "other code separates the allocation from its defer",
        .source = head ++ "    try check(other);\n" ++ tail,
    });
}

test "TIGER-456 a defer set off below an unrelated assertion stands alone" {
    const alone = "fn run(buffer: *Buffer, pool: *Pool) void {\n    buffer.advance();\n" ++
        "    assert(buffer.size == 0);\n\n    defer buffer.message = pool.take();\n\n" ++
        "    work();\n}\n";

    const earlier = "fn run(held: *Held) void {\n    const write = held.take();\n" ++
        "    const self = write.owner;\n    const slot = self.writes.index(write);\n" ++
        "    assert(self.blocks[slot] == 1);\n\n" ++
        "    defer {\n        self.writes.recycle(write);\n    }\n\n    work();\n}\n";

    const split = "fn run() void {\n    const handle = open();\n" ++
        "    assert(handle != null);\n\n    defer close(handle);\n\n    work();\n}\n";

    try testing.expect_quiet(@This(), .zig, alone);
    try testing.expect_quiet(@This(), .zig, earlier);
    try expect_message(&.{
        .message = "a blank line splits the allocation from its defer",
        .source = split,
    });
}

test "TIGER-577 an asserted lock pairs with its asserted unlock" {
    const body = "    assert(mutex_lock(&held.mutex) == 0);\n" ++
        "    defer assert(mutex_unlock(&held.mutex) == 0);\n\n    work();\n}\n";

    const quiet = "fn run(held: *Held) void {\n    if (held.done) {\n        work();\n" ++
        "    }\n\n" ++ body;

    try testing.expect_quiet(@This(), .zig, quiet);
    try expect_message(&.{
        .message = "the allocation is not set off by a blank line above it",
        .source = "fn run(held: *Held) void {\n    work();\n" ++ body,
    });
}

test "TIGER-873 a defer that frees a value held by the declaration pairs with the store" {
    const quiet = "fn run(gpa: Allocator, files: *Files) !void {\n" ++
        "    const slot = try files.get_or_put(gpa);\n    if (slot.found) return;\n" ++
        "    errdefer files.remove(slot.index);\n\n" ++
        "    slot.value.* = try gpa.create(File);\n    errdefer gpa.destroy(slot.value.*);\n\n" ++
        "    work();\n}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
}

test "TIGER-577 a deferred assertion that calls a release is the release half" {
    const calls = [_][]const u8{
        "CloseHandle(handle) != 0",
        "NtUnmapViewOfSection(handle) == 0",
        "fclose(handle) == 0",
        "munmap(handle) == 0",
        "mutex_unlock(handle) == 0",
        "sqlite3_close(handle) == 0",
    };

    inline for (calls) |call| {
        try expect_message(&.{
            .message = "the allocation is not set off by a blank line above it",
            .source = "fn run() void {\n    work();\n    const handle = open_handle();\n" ++
                "    defer assert(" ++ call ++ ");\n\n    work();\n}\n",
        });
    }

    const quiet = "fn run(pool: *Pool) void {\n" ++
        "    work();\n" ++
        "    const before = pool.count();\n" ++
        "    defer assert(pool.count() == before);\n" ++
        "    defer assert(pool.is_free(before));\n" ++
        "    defer assert(pool.bytes_free() == before);\n" ++
        "    work();\n" ++
        "}\n";

    try testing.expect_quiet(@This(), .zig, quiet);
}

test "TIGER-873 a blank line under an allocation leaves its filler as other code" {
    const fills = [_][]const u8{
        "    const menu = try gpa.create(Menu);\n\n    try menu.open();\n" ++
            "    defer gpa.destroy(menu);\n",
        "    const bytes = try gpa.alloc(u8, 4);\n\n    @memset(bytes, 0);\n" ++
            "    defer gpa.free(bytes);\n",
    };

    inline for (fills) |body| {
        try expect_message(&.{
            .message = "other code separates the allocation from its defer",
            .source = "fn run(gpa: Allocator) !void {\n    work();\n\n" ++ body ++
                "\n    work();\n}\n",
        });
    }

    const head = "const Menu = struct {\n    fn open(menu: *Menu) !void {\n" ++
        "        menu.items = 1;\n    }\n};\n\n" ++
        "fn menu_open(menu: *Menu) !void {\n    menu.items = 1;\n}\n\n" ++
        "fn menu_read(menu: *const Menu) !void {\n    use(menu.items);\n}\n\n" ++
        "fn run(gpa: Allocator) !void {\n    work();\n\n" ++
        "    const menu = try gpa.create(Menu);\n";

    const tail = "    defer gpa.destroy(menu);\n\n    work();\n}\n";

    try testing.expect_quiet(@This(), .zig, head ++ "    try Menu.open(menu);\n" ++ tail);
    try testing.expect_quiet(@This(), .zig, head ++ "    try menu_open(menu);\n" ++ tail);
    try expect_count(.zig, head ++ "    try menu_read(menu);\n" ++ tail, 1);
}

test "TIGER-1818 a handle passed to its release reports the code between" {
    const Case = struct { acquire: []const u8, release: []const u8 };

    const reported = [_]Case{
        .{ .acquire = "pool.acquire()", .release = "pool.release(handle)" },
        .{ .acquire = "bus.get_message()", .release = "bus.unref(handle)" },
        .{ .acquire = "acquire()", .release = "release(handle)" },
        .{ .acquire = "pool.acquire()", .release = "pool.CloseHandle(handle)" },
        .{ .acquire = "pool.acquire()", .release = "pool.handle_close(handle)" },
        .{ .acquire = "pool.acquire()", .release = "handle.release()" },
        .{ .acquire = "HeapAlloc()", .release = "_ = HeapFree(handle, 0)" },
    };

    const quiet = [_]Case{
        .{ .acquire = "level.*", .release = "release(handle)" },
        .{ .acquire = "level_get()", .release = "level_set(handle)" },
        .{ .acquire = "lock_key()", .release = "lock.unlock(handle)" },
        .{ .acquire = "arena.allocator()", .release = "list.release(handle)" },
        .{ .acquire = "options.read()", .release = "list.deinit(handle)" },
    };

    inline for (reported) |case| {
        try expect_message(&.{
            .message = "other code separates the allocation from its defer",
            .source = "fn run() void {\n    const handle = " ++ case.acquire ++
                ";\n\n    work();\n    defer " ++ case.release ++ ";\n\n    work();\n}\n",
        });
    }

    inline for (quiet) |case| {
        const source = "fn run() void {\n    const handle = " ++ case.acquire ++
            ";\n\n    work();\n    defer " ++ case.release ++ ";\n\n    work();\n}\n";

        var findings = try testing.analyze(@This(), .zig, source);
        defer findings.deinit();

        try std.testing.expect(!findings.contains(
            "other code separates the allocation from its defer",
        ));
    }
}

test "a comment line does not break a declaration run, defer chain, or storage join" {
    const declaration_comment = "fn run(context: *Ctx) !void {\n    const gpa = context.gpa;\n" ++
        "    // Allocate the buffer.\n    const buffer = try gpa.alloc(u8, 4);\n" ++
        "    defer gpa.free(buffer);\n\n    use(buffer);\n}\n";

    const chain_comment = "fn run(gpa: Allocator) !void {\n" ++
        "    const a = try gpa.alloc(u8, 4);\n    const b = try gpa.alloc(u8, 4);\n" ++
        "    defer gpa.free(b);\n    // Then the first.\n    defer gpa.free(a);\n\n" ++
        "    use(a, b);\n}\n";

    const storage_comment = "fn run(gpa: Allocator) !void {\n    work();\n\n" ++
        "    var built: Built = undefined;\n    // Initialize in place.\n" ++
        "    try built.init(gpa);\n    defer built.deinit(gpa);\n\n    use(&built);\n}\n";

    const crowded_below_comment = "fn run(gpa: Allocator) !void {\n" ++
        "    const a = try gpa.alloc(u8, 4);\n    defer gpa.free(a);\n" ++
        "    // Use the buffer.\n    use(a);\n}\n";

    try testing.expect_quiet(@This(), .zig, declaration_comment);
    try testing.expect_quiet(@This(), .zig, chain_comment);
    try testing.expect_quiet(@This(), .zig, storage_comment);

    try expect_message(&.{
        .message = "the defer is not set off by a blank line below it",
        .source = crowded_below_comment,
    });
}

fn expect_message(options: *const struct { message: []const u8, source: []const u8 }) !void {
    assert(options.source.len > options.message.len);
    assert(options.message.len > 0);

    var findings = try testing.analyze(@This(), .zig, options.source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expectEqualStrings(options.message, findings.message(0));
}
