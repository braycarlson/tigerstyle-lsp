const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("../context.zig");
const Enclosures = @import("../enclosures.zig");
const Imports = @import("../../linter.zig").Imports;
const NamedNodes = @import("../../linter.zig").NamedNodes;
const Front = scylla.Front;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

pub const Held = struct {
    code_tokens: []const Token,
    enclosures: ?*const Enclosures,
    front: *const Front,
    nodes: *const NamedNodes,
    source: []const u8,

    pub fn local_of(context: *const Context) Held {
        assert(context.front.node_count() > 0);
        assert(context.source.len > 0);

        return .{
            .code_tokens = context.code_tokens,
            .enclosures = context.enclosures,
            .front = context.front,
            .nodes = context.nodes(),
            .source = context.source,
        };
    }

    pub fn branch_first(held: *const Held, branch: View) View {
        assert(branch.category() == .branch);

        const enclosures = held.enclosures orelse return branch;

        return enclosures.branch_first(held.front, branch);
    }

    fn span_text(held: *const Held, span: Span) []const u8 {
        assert(span.end() <= held.source.len);

        return held.source[span.offset..span.end()];
    }

    fn text_of(held: *const Held, token: Token) []const u8 {
        assert(token.end() <= held.source.len);

        return held.source[token.offset..token.end()];
    }
};

pub const StdPath = struct {
    bytes: [std_path_bytes_max]u8,
    length: u32,

    pub fn slice(path: *const StdPath) []const u8 {
        assert(path.length <= std_path_bytes_max);

        return path.bytes[0..path.length];
    }
};

const Patterns = struct {
    spans: [pattern_count_max]Span,
    count: u32,
    otherwise: bool,
    vague: bool,

    const empty: Patterns = .{
        .spans = undefined,
        .count = 0,
        .otherwise = false,
        .vague = false,
    };
};

pub const Arms = struct {
    budget: u32,
    children: View.Children,
    nested: ?View.Children,

    pub fn of(match: View) Arms {
        assert(match.index() < match.node_count());

        return .{
            .budget = match.node_count(),
            .children = match.children(),
            .nested = null,
        };
    }

    pub fn next(arms: *Arms) ?View {
        assert(arms.budget > 0);

        for (0..arms.budget) |_| {
            if (arms.nested) |*nested| {
                if (nested.next()) |held| {
                    if (held.is_an_arm()) return held;

                    continue;
                }

                arms.nested = null;
            }

            const child = arms.children.next() orelse return null;

            switch (child.category()) {
                .branch => if (child.is_an_arm()) return child,
                .block => arms.nested = child.children_of(.branch),
                else => {},
            }
        }

        return null;
    }
};

pub const BranchRead = struct {
    body: View,
    branch: View,
};

const TokenPair = struct {
    first: u32,
    last: u32,
};

const ResolvedType = struct {
    scope: View,
    text: []const u8,
};

const ScopedDecl = struct {
    scope: View,
    value: View,
};

const UnionLookup = struct {
    at: View,
    current: []const u8,
    from_path: []const u8,
    held: Held,
    scoped: bool,
};

const UnionStep = enum {
    advance,
    found_open,
    found_tagged,
};

const ImportedZig = struct {
    specifier: []const u8,
    suffix: []const u8,
};

const PackageEntry = struct {
    directory: []const u8,
    found: bool,
    name: []const u8,
    specifier: []const u8,
};

pub const Packages = struct {
    count: u32,
    slots: [package_slot_count]Slot,

    const Slot = struct {
        directory: [package_directory_bytes_max]u8,
        directory_length: u32,
        found: bool,
        name: [package_name_bytes_max]u8,
        name_length: u32,
        specifier: [package_specifier_bytes_max]u8,
        specifier_length: u32,
    };

    pub fn init(packages: *Packages) void {
        packages.count = 0;

        assert(packages.count == 0);
    }

    fn get(
        packages: *const Packages,
        options: *const struct { directory: []const u8, name: []const u8 },
    ) ?*const Slot {
        assert(packages.count <= package_slot_count);
        assert(options.name.len > 0);

        if (options.directory.len > package_directory_bytes_max) return null;

        for (packages.slots[0..packages.count]) |*slot| {
            if (!std.mem.eql(u8, slot.directory[0..slot.directory_length], options.directory)) {
                continue;
            }
            if (!std.mem.eql(u8, slot.name[0..slot.name_length], options.name)) continue;

            return slot;
        }

        return null;
    }

    fn put(packages: *Packages, entry: *const PackageEntry) void {
        assert(packages.count <= package_slot_count);
        assert(entry.name.len > 0);

        if (packages.count == package_slot_count) return;
        if (entry.directory.len > package_directory_bytes_max) return;
        if (entry.name.len > package_name_bytes_max) return;
        if (entry.specifier.len > package_specifier_bytes_max) return;

        const slot = &packages.slots[packages.count];

        @memcpy(slot.directory[0..entry.directory.len], entry.directory);
        @memcpy(slot.name[0..entry.name.len], entry.name);
        @memcpy(slot.specifier[0..entry.specifier.len], entry.specifier);
        slot.directory_length = @intCast(entry.directory.len);
        slot.found = entry.found;
        slot.name_length = @intCast(entry.name.len);
        slot.specifier_length = @intCast(entry.specifier.len);
        packages.count += 1;

        assert(packages.count <= package_slot_count);
    }
};

const ScanKind = enum { end, identifier, string, symbol };

const ScanToken = struct {
    end: u32,
    kind: ScanKind,
    text: []const u8,
};

const alias_depth_max: u32 = 6;
const call_closers = [_][]const u8{ ")", "]" };
const comparison_words = [_][]const u8{ "!=", "<", "<=", "==", ">", ">=" };
const exit_words = [_][]const u8{ "break", "continue", "return" };
const guard_scan_max: u32 = 64;
const pattern_count_max = 64;
const pattern_vague_words = [_][]const u8{ "(", "..." };
const std_assert_call = "std.debug.assert";
const std_expect_prefix = "std.testing.expect";
const std_import = "@import(\"std\")";
const std_import_prefix = "@import(\"std\").";
const std_max_int_prefix = "std.math.maxInt(";
const std_path_bytes_max: u32 = 128;
const std_prefix = "std.";
const std_starts_with_call = "std.mem.startsWith";

pub const std_calls_total = [_][]const u8{
    "std.Io.Dir.path.basename",
    "std.Io.Dir.path.extension",
    "std.ascii.endsWithIgnoreCase",
    "std.ascii.eqlIgnoreCase",
    "std.ascii.findIgnoreCase",
    "std.ascii.indexOfIgnoreCase",
    "std.ascii.isAlphabetic",
    "std.ascii.isAlphanumeric",
    "std.ascii.isAscii",
    "std.ascii.isControl",
    "std.ascii.isDigit",
    "std.ascii.isHex",
    "std.ascii.isLower",
    "std.ascii.isPrint",
    "std.ascii.isUpper",
    "std.ascii.isWhitespace",
    "std.ascii.orderIgnoreCase",
    "std.ascii.startsWithIgnoreCase",
    "std.ascii.toLower",
    "std.ascii.toUpper",
    "std.crypto.hash.sha2.Sha256.hash",
    "std.enums.fromInt",
    "std.fmt.bytesToHex",
    "std.fmt.charToDigit",
    "std.fmt.parseFloat",
    "std.fmt.parseInt",
    "std.fmt.parseUnsigned",
    "std.fs." ++ "path.basename",
    "std.fs." ++ "path.extension",
    "std.hash.Wyhash.hash",
    "std.hash.Wyhash.init",
    "std.math.add",
    "std.math.cast",
    "std.math.clamp",
    "std.math.isFinite",
    "std.math.isInf",
    "std.math.isNan",
    "std.math.isNegativeInf",
    "std.math.isPositiveInf",
    "std.math.lossyCast",
    "std.math.mul",
    "std.math.mulWide",
    "std.math.order",
    "std.math.rotl",
    "std.math.rotr",
    "std.math.sign",
    "std.math.signbit",
    "std.math.sub",
    "std.mem.allEqual",
    "std.mem.concat",
    "std.mem.count",
    "std.mem.countScalar",
    "std.mem.cutPrefix",
    "std.mem.cutSuffix",
    "std.mem.endsWith",
    "std.mem.eql",
    "std.mem.find",
    "std.mem.findAny",
    "std.mem.findLast",
    "std.mem.findScalar",
    "std.mem.findScalarLast",
    "std.mem.findScalarPos",
    "std.mem.join",
    "std.mem.lessThan",
    "std.mem.order",
    "std.mem.sort",
    "std.mem.splitAny",
    "std.mem.splitBackwardsAny",
    "std.mem.splitBackwardsScalar",
    "std.mem.splitBackwardsSequence",
    "std.mem.splitScalar",
    "std.mem.splitSequence",
    "std.mem.startsWith",
    "std.mem.tokenizeAny",
    "std.mem.tokenizeScalar",
    "std.mem.tokenizeSequence",
    "std.mem.trim",
    "std.mem.trimEnd",
    "std.mem.trimLeft",
    "std.mem.trimRight",
    "std.mem.trimStart",
    "std.meta.stringToEnum",
    "std.sort.binarySearch",
    "std.sort.block",
    "std.sort.equalRange",
    "std.sort.heap",
    "std.sort.insertion",
    "std.sort.lowerBound",
    "std.sort.partitionPoint",
    "std.sort.pdq",
    "std.sort.upperBound",
    "std.unicode.utf8ValidateSlice",
};

const std_log_calls = [_][]const u8{
    "std.log.debug",
    "std.log.default.debug",
    "std.log.default.err",
    "std.log.default.info",
    "std.log.default.warn",
    "std.log.err",
    "std.log.info",
    "std.log.warn",
};

const std_log_methods = [_][]const u8{ "debug", "err", "info", "warn" };
const std_log_scoped_prefix = "std.log.scoped(";
const std_write_int_call = "std.mem.writeInt";
const build_script = "build.zig";
const manifest_bytes_max: u32 = 32 * 1024;
const manifest_suffix = ".zon";
const package_climb_max: u32 = 16;
const package_directory_bytes_max: u32 = 256;
const package_name_bytes_max: u32 = 64;
const package_path_bytes_max: u32 = 1024;
const package_slot_count: u32 = 8;
const package_specifier_bytes_max: u32 = 256;
const package_window_max: u32 = 5;
pub const specifier_bytes_max: u32 = package_path_bytes_max;

pub fn decided(held: *const Held, body: View, offset: u32, root: []const u8) bool {
    assert(offset < held.source.len);
    assert(body.span().contains(offset));
    assert(root.len > 0);

    const name = held.front.view_at(.name, offset) orelse return false;
    var node = name;

    for (0..held.front.node_count()) |_| {
        const above = node.parent() orelse return false;
        if (above.index() <= body.index()) return false;

        node = if (above.category() == .branch) held.branch_first(above) else above;

        const matched = switch (above.category()) {
            .branch => branch_decided(held, &.{ .body = body, .branch = above }, offset),
            .loop => loop_decided(held, &.{ .loop = above, .name = name }),
            .match => match_decided(held, &.{ .body = body, .match = above }, offset),
            else => false,
        };

        if (!matched) continue;
        if (!called_before(held, &.{ .body = body, .construct = above }, root)) return true;
    }

    return false;
}

fn branch_decided(
    held: *const Held,
    options: *const struct { body: View, branch: View },
    offset: u32,
) bool {
    assert(options.body.span().contains(offset));
    assert(options.branch.span().contains(offset));
    assert(offset < held.source.len);

    if (options.branch.is_an_arm()) return false;
    if (!header_contains(options.branch, offset)) return false;
    if (!unreachable_after(held, options.branch)) return false;
    if (reads_computed(held, .{ .body = options.body, .branch = options.branch })) return false;
    if (!subject_direct(held, options.branch)) return false;
    if (else_unreachable(held, options.branch)) return true;

    if (options.branch.parent()) |above| {
        if (above.category() == .loop) return false;
    }

    return branch_falls_through(held, options.branch);
}

pub fn reads_computed(held: *const Held, options: BranchRead) bool {
    assert(options.branch.span().end() <= held.source.len);
    assert(options.body.span().end() <= held.source.len);

    const header = header_tokens(held, options.branch) orelse return false;
    const count = options.body.node_count();

    for (header) |token| {
        if (token.kind != .identifier) continue;

        var declarations = held.nodes.nodes_of(&.{
            .category = .declaration,
            .name = held.text_of(token),
            .place = .{ .parent = options.body.index() },
        });

        for (0..count) |_| {
            const node = declarations.next() orelse break;
            if (node.span().offset >= options.branch.span().offset) break;

            const declaration = node.as_declaration() orelse continue;
            const value = declaration.value() orelse continue;
            if (!copies_a_name(scan.trim_ascii(value.text(held.source)))) return true;
        }
    }

    return false;
}

fn branch_falls_through(held: *const Held, branch: View) bool {
    assert(branch.span().end() <= held.source.len);
    assert(branch.category() == .branch);

    const statement = branch.as_statement() orelse return false;
    const header = statement.header() orelse return false;
    const tokens = held.code_tokens;
    const after_header = token_index_at(tokens, header.span().end());
    const end = token_index_at(tokens, branch.span().end());

    assert(after_header <= end);

    var cursor = after_header;

    if (cursor < end) {
        if (std.mem.eql(u8, held.text_of(tokens[cursor]), ")")) cursor += 1;
    }

    cursor = skip_capture(held, tokens, .{ .end = end, .start = cursor });

    var depth: u32 = 0;
    var exits = false;

    for (0..end - cursor) |_| {
        if (cursor >= end) break;

        const word = held.text_of(tokens[cursor]);

        if (scan.word_in(&.{ "(", "[", "{" }, word)) {
            depth += 1;
            cursor += 1;

            continue;
        }

        if (scan.word_in(&.{ ")", "]", "}" }, word)) {
            depth -|= 1;
            cursor += 1;

            continue;
        }

        if (depth == 0) {
            if (std.mem.eql(u8, word, "else")) {
                cursor = skip_capture(held, tokens, .{ .end = end, .start = cursor + 1 });
                if (cursor >= end) return false;
                if (!std.mem.eql(u8, held.text_of(tokens[cursor]), "if")) return false;

                cursor += 1;

                continue;
            }
        }

        if (scan.word_in(&exit_words, word)) exits = true;

        cursor += 1;
    }

    return exits;
}

fn loop_body(held: *const Held, loop: View) ?View {
    assert(loop.category() == .loop);
    assert(loop.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, loop.span().offset);
    const end = token_index_at(tokens, loop.span().end());

    assert(first <= end);

    const open = find_word_in(held, tokens, .{ .end = end, .first = first }, "(") orelse
        return null;
    const close = matching_paren(held, tokens, .{ .end = end, .open = open }) orelse return null;
    var cursor = skip_capture(held, tokens, .{ .end = end, .start = close + 1 });

    if (cursor + 1 < end) {
        if (std.mem.eql(u8, held.text_of(tokens[cursor]), ":")) {
            if (std.mem.eql(u8, held.text_of(tokens[cursor + 1]), "(")) {
                const step_close = matching_paren(
                    held,
                    tokens,
                    .{ .end = end, .open = cursor + 1 },
                ) orelse return null;

                cursor = step_close + 1;
            }
        }
    }

    if (cursor >= end) return null;

    const body_offset = tokens[cursor].offset;
    var children = loop.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        if (child.span().offset >= body_offset) return child;
    }

    return null;
}

fn find_word_in(
    held: *const Held,
    tokens: []const Token,
    options: struct { end: u32, first: u32 },
    word: []const u8,
) ?u32 {
    assert(options.first <= options.end);
    assert(options.end <= tokens.len);
    assert(word.len > 0);

    for (tokens[options.first..options.end], options.first..) |token, index| {
        if (std.mem.eql(u8, held.text_of(token), word)) return @intCast(index);
    }

    return null;
}

fn matching_paren(
    held: *const Held,
    tokens: []const Token,
    options: struct { end: u32, open: u32 },
) ?u32 {
    assert(options.open < options.end);
    assert(options.end <= tokens.len);

    var depth: u32 = 0;

    for (tokens[options.open..options.end], options.open..) |token, index| {
        const word = held.text_of(token);

        if (std.mem.eql(u8, word, "(")) {
            depth += 1;
        } else if (std.mem.eql(u8, word, ")")) {
            depth -= 1;
            if (depth == 0) return @intCast(index);
        } else {
            continue;
        }
    }

    return null;
}

fn skip_capture(
    held: *const Held,
    tokens: []const Token,
    options: struct { end: u32, start: u32 },
) u32 {
    assert(options.start <= options.end);
    assert(options.end <= tokens.len);

    const first = next_significant(tokens, .{ .end = options.end, .start = options.start }) orelse
        return options.end;
    if (!std.mem.eql(u8, held.text_of(tokens[first]), "|")) return first;

    for (tokens[first + 1 .. options.end], first + 1..) |token, index| {
        if (std.mem.eql(u8, held.text_of(token), "|")) {
            const after = next_significant(
                tokens,
                .{ .end = options.end, .start = @intCast(index + 1) },
            ) orelse options.end;

            assert(after > first);
            assert(after <= options.end);

            return after;
        }
    }

    return first;
}

fn else_unreachable(held: *const Held, view: View) bool {
    assert(view.span().end() <= held.source.len);
    assert(view.span().length > 0);

    const tokens = held.code_tokens;
    const start = token_index_at(tokens, view.span().offset);
    const end = token_index_at(tokens, view.span().end());

    assert(start <= end);

    const last = significant_before(tokens, .{ .end = end, .start = start }) orelse return false;
    var before: u32 = 0;

    if (std.mem.eql(u8, held.text_of(tokens[last]), "unreachable")) {
        before = last;
    } else if (unreachable_block_open(held, tokens, .{ .last = last, .start = start })) |open| {
        before = open;
    } else {
        return false;
    }

    const preceding = significant_before(tokens, .{ .end = before, .start = start }) orelse
        return false;

    if (std.mem.eql(u8, held.text_of(tokens[preceding]), "|")) {
        var cursor = preceding;

        for (0..16) |_| {
            cursor = significant_before(tokens, .{ .end = cursor, .start = start }) orelse
                return false;

            if (std.mem.eql(u8, held.text_of(tokens[cursor]), "|")) {
                before = cursor;

                break;
            }
        }
    }

    const keyword = significant_before(tokens, .{ .end = before, .start = start }) orelse
        return false;
    return std.mem.eql(u8, held.text_of(tokens[keyword]), "else");
}

fn loop_decided(held: *const Held, options: *const struct { loop: View, name: View }) bool {
    assert(options.name.index() > options.loop.index());
    assert(options.loop.span().contains(options.name.span().offset));

    const offset = options.name.span().offset;

    if (!unreachable_after(held, options.loop)) return false;

    const inner = loop_body(held, options.loop) orelse return false;
    if (loops_until_return(held, &.{ .inner = inner, .loop = options.loop })) return false;
    if (offset < inner.span().offset) return true;
    if (!inner.span().contains(offset)) return false;

    if (!exit_named_below(
        held,
        &.{ .loop = options.loop, .name = options.name },
        offset,
    )) return false;

    const text = held.source[offset..options.name.span().end()];

    return exits_governed(held, &.{ .inner = inner, .loop = options.loop }, text);
}

fn exit_named_below(
    held: *const Held,
    options: *const struct { loop: View, name: View },
    offset: u32,
) bool {
    assert(options.loop.span().contains(offset));
    assert(options.name.index() > options.loop.index());

    var node = options.name;

    for (0..held.front.node_count()) |_| {
        const above = node.parent() orelse return false;
        if (above.index() <= options.loop.index()) return false;

        node = above;

        const deciding = switch (above.category()) {
            .branch => !above.is_an_arm(),
            .match => true,
            else => false,
        };

        if (!deciding) continue;
        if (!header_contains(above, offset)) continue;
        if (exits_within(held, above.span())) return true;
    }

    return false;
}

fn exits_governed(
    held: *const Held,
    options: *const struct { inner: View, loop: View },
    text: []const u8,
) bool {
    assert(options.inner.span().end() <= options.loop.span().end());
    assert(text.len > 0);

    const tokens = held.code_tokens;
    const opening = token_index_at(tokens, options.loop.span().offset);
    const first = token_index_at(tokens, options.inner.span().offset);
    const end = token_index_at(tokens, options.inner.span().end());
    const label = loop_label(held, tokens[opening..first]);

    assert(opening <= first);
    assert(first <= end);

    for (tokens[first..end], first..) |token, index| {
        if (!exit_leaves(held, options.inner, label, @intCast(index))) continue;
        if (!exit_governed(held, options.inner, token.offset, text)) return false;
    }

    return true;
}

fn exit_leaves(held: *const Held, inner: View, label: ?[]const u8, index: u32) bool {
    const tokens = held.code_tokens;

    assert(index < tokens.len);
    assert(inner.span().contains(tokens[index].offset));

    const word = held.text_of(tokens[index]);
    if (std.mem.eql(u8, word, "return")) return true;
    if (!std.mem.eql(u8, word, "break")) return false;

    if (index + 2 < tokens.len) {
        if (std.mem.eql(u8, held.text_of(tokens[index + 1]), ":")) {
            const target = held.text_of(tokens[index + 2]);

            if (label) |own| {
                if (std.mem.eql(u8, own, target)) return true;
            }

            return !label_inside(held, inner, target);
        }
    }

    return breaks_the_loop(held, inner, label, index);
}

fn label_inside(held: *const Held, inner: View, target: []const u8) bool {
    assert(inner.span().end() <= held.source.len);
    assert(target.len > 0);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, inner.span().offset);
    const end = token_index_at(tokens, inner.span().end());

    assert(first <= end);

    for (tokens[first..end], first..) |token, index| {
        if (index + 1 >= end) return false;
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, held.text_of(token), target)) continue;
        if (std.mem.eql(u8, held.text_of(tokens[index + 1]), ":")) return true;
    }

    return false;
}

fn exit_governed(held: *const Held, inner: View, offset: u32, text: []const u8) bool {
    assert(inner.span().contains(offset));
    assert(text.len > 0);

    var branches = views_before(held, .branch, inner.span(), offset);

    for (0..branches.remaining) |_| {
        const branch = branches.next() orelse break;

        if (branch.span().contains(offset)) {
            if (branch_names(held, branch, text)) return true;
        } else if (continue_guard(held, branch, offset, text)) {
            return true;
        } else {
            continue;
        }
    }

    return false;
}

fn branch_names(held: *const Held, branch: View, text: []const u8) bool {
    assert(branch.span().end() <= held.source.len);
    assert(text.len > 0);

    if (!branch.is_an_arm()) return header_names(held, branch, text);

    const owner = arm_owner(branch) orelse return false;

    return header_names(held, owner, text);
}

fn continue_guard(held: *const Held, branch: View, offset: u32, text: []const u8) bool {
    assert(branch.span().end() <= held.source.len);
    assert(offset < held.source.len);

    if (branch.is_an_arm()) return false;
    if (branch.span().end() > offset) return false;
    if (!header_names(held, branch, text)) return false;
    if (!word_within(held, branch.span(), "continue")) return false;

    const above = branch.parent() orelse return false;

    return above.span().contains(offset);
}

fn narrowed_before(held: *const Held, options: *const struct { body: View, match: View }) bool {
    assert(options.body.span().contains(options.match.span().offset));

    const subject = header_tokens(held, options.match) orelse return false;
    var candidates = views_before(
        held,
        .match,
        options.body.span(),
        options.match.span().offset,
    );

    for (0..candidates.remaining) |_| {
        const candidate = candidates.next() orelse break;
        const header = header_tokens(held, candidate) orelse continue;
        if (header.len != subject.len) continue;
        if (!tokens_lead(held, &.{ .inner = subject, .outer = header })) continue;
        if (!guard_ahead(held, &.{ .construct = options.match, .guard = candidate })) continue;

        var through: Patterns = .empty;
        if (!falls_through(held, candidate, &through)) continue;
        if (narrowed_by(held, &through, options.match)) return true;
    }

    return false;
}

fn falls_through(held: *const Held, guard: View, through: *Patterns) bool {
    assert(guard.span().end() <= held.source.len);
    assert(through.count == 0);

    var arms: Arms = .of(guard);
    var leaves = false;

    for (0..arms.budget) |_| {
        const arm = arms.next() orelse break;
        const returning = arm_returns(held, arm);

        if (arm_otherwise(held, arm)) {
            if (!returning) return false;

            leaves = true;
        } else if (returning) {
            continue;
        } else {
            patterns_add(held, arm, through);
        }
    }

    return leaves and !through.vague;
}

fn narrowed_by(held: *const Held, admitted: *const Patterns, match: View) bool {
    assert(admitted.count <= pattern_count_max);
    assert(match.span().end() <= held.source.len);

    if (admitted.vague) return false;
    if (admitted.otherwise) return false;

    var reached: Patterns = .empty;
    var handled: Patterns = .empty;

    prong_sets(held, match, .{ .handled = &handled, .reached = &reached });

    if (reached.vague) return false;
    if (handled.vague) return false;
    if (reached.otherwise) return patterns_cover(held, .{ .inner = admitted, .outer = &handled });
    return !patterns_meet(held, .{ .first = &reached, .second = admitted });
}

fn prong_sets(
    held: *const Held,
    match: View,
    options: struct { handled: *Patterns, reached: *Patterns },
) void {
    assert(match.span().end() <= held.source.len);
    assert(options.reached.count == 0);
    assert(options.handled.count == 0);

    var arms: Arms = .of(match);

    for (0..arms.budget) |_| {
        const arm = arms.next() orelse return;
        const set = if (arm_unreachable(held, arm)) options.reached else options.handled;

        patterns_add(held, arm, set);
    }
}

fn patterns_add(held: *const Held, arm: View, patterns: *Patterns) void {
    assert(arm.span().end() <= held.source.len);
    assert(patterns.count <= pattern_count_max);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, arm.span().offset);
    const arrow = arm_arrow(held, arm) orelse {
        patterns.vague = true;
        return;
    };
    var start: usize = first;

    for (tokens[first..arrow], first..) |token, index| {
        const text = held.text_of(token);

        if (std.mem.eql(u8, text, ",")) {
            pattern_item_add(held, tokens[start..index], patterns);
            start = index + 1;
        } else if (scan.word_in(&pattern_vague_words, text)) {
            patterns.vague = true;
        } else {
            continue;
        }
    }

    pattern_item_add(held, tokens[start..arrow], patterns);
}

fn pattern_item_add(held: *const Held, item: []const Token, patterns: *Patterns) void {
    assert(item.len <= held.code_tokens.len);
    assert(patterns.count <= pattern_count_max);

    var tokens = item;
    if (tokens.len == 0) return;
    if (std.mem.eql(u8, held.text_of(tokens[0]), "inline")) tokens = tokens[1..];
    if (tokens.len == 0) return;

    if (tokens.len == 1) {
        if (std.mem.eql(u8, held.text_of(tokens[0]), "else")) {
            patterns.otherwise = true;

            return;
        }
    }

    if (patterns.count == pattern_count_max) {
        patterns.vague = true;

        return;
    }

    const last = tokens[tokens.len - 1];

    patterns.spans[patterns.count] = .{
        .offset = tokens[0].offset,
        .length = last.offset + last.length - tokens[0].offset,
    };
    patterns.count += 1;
}

fn patterns_cover(
    held: *const Held,
    options: struct { inner: *const Patterns, outer: *const Patterns },
) bool {
    assert(options.outer.count <= pattern_count_max);
    assert(options.inner.count <= pattern_count_max);

    if (options.inner.otherwise) return false;

    for (options.inner.spans[0..options.inner.count]) |span| {
        if (!patterns_hold(held, options.outer, span)) return false;
    }

    return true;
}

fn patterns_meet(
    held: *const Held,
    options: struct { first: *const Patterns, second: *const Patterns },
) bool {
    assert(options.first.count <= pattern_count_max);
    assert(options.second.count <= pattern_count_max);

    for (options.second.spans[0..options.second.count]) |span| {
        if (patterns_hold(held, options.first, span)) return true;
    }

    return false;
}

fn patterns_hold(held: *const Held, patterns: *const Patterns, span: Span) bool {
    assert(patterns.count <= pattern_count_max);
    assert(span.end() <= held.source.len);

    const wanted = held.source[span.offset..span.end()];

    for (patterns.spans[0..patterns.count]) |item| {
        if (std.mem.eql(u8, held.source[item.offset..item.end()], wanted)) return true;
    }

    return false;
}

pub fn arm_arrow(held: *const Held, arm: View) ?u32 {
    assert(arm.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, arm.span().offset);
    const end = token_index_at(tokens, arm.span().end());

    assert(first <= end);

    for (tokens[first..end], first..) |token, index| {
        if (std.mem.eql(u8, held.text_of(token), "=>")) return @intCast(index);
    }

    return null;
}

fn arm_returns(held: *const Held, arm: View) bool {
    assert(arm.span().end() <= held.source.len);

    const tokens = held.code_tokens;
    const arrow = arm_arrow(held, arm) orelse return false;
    const end = token_index_at(tokens, arm.span().end());
    var next = next_significant(tokens, .{ .end = end, .start = arrow + 1 }) orelse return false;

    if (std.mem.eql(u8, held.text_of(tokens[next]), "{")) {
        next = next_significant(tokens, .{ .end = end, .start = next + 1 }) orelse return false;
    }

    return std.mem.eql(u8, held.text_of(tokens[next]), "return");
}

fn arm_otherwise(held: *const Held, arm: View) bool {
    assert(arm.span().end() <= held.source.len);

    var patterns: Patterns = .empty;

    patterns_add(held, arm, &patterns);

    return patterns.otherwise;
}

fn called_before(
    held: *const Held,
    options: *const struct { body: View, construct: View },
    root: []const u8,
) bool {
    assert(options.body.span().contains(options.construct.span().offset));
    assert(root.len > 0);

    var candidates = views_before(
        held,
        .branch,
        options.body.span(),
        options.construct.span().offset,
    );

    for (0..candidates.remaining) |_| {
        const candidate = candidates.next() orelse break;
        if (!guard_ahead(held, &.{ .construct = options.construct, .guard = candidate })) continue;
        if (header_calls_on(held, candidate, root)) return true;
    }

    return false;
}

fn header_calls_on(held: *const Held, branch: View, root: []const u8) bool {
    assert(branch.span().end() <= held.source.len);
    assert(root.len > 0);

    const tokens = header_tokens(held, branch) orelse return false;
    var depth: u32 = 0;
    var call: u32 = 0;
    var rooted = false;

    for (tokens, 0..) |token, index| {
        const text = held.text_of(token);

        if (std.mem.eql(u8, text, "(")) {
            depth += 1;
            if (call > 0) continue;
            if (!calls_after(held, tokens, index)) continue;
            if (rooted) return true;

            call = depth;
        } else if (std.mem.eql(u8, text, ")")) {
            if (depth == call) call = 0;

            depth -|= 1;
        } else if (token.kind == .identifier) {
            const named = std.mem.eql(u8, text, root);
            const argument = named and call > 0;
            if (argument) return true;

            if (!follows_a_dot(held, tokens, index)) rooted = named;
        } else {
            continue;
        }
    }

    return false;
}

fn follows_a_dot(held: *const Held, tokens: []const Token, index: usize) bool {
    assert(index < tokens.len);

    if (index == 0) return false;
    return std.mem.eql(u8, held.text_of(tokens[index - 1]), ".");
}

fn calls_after(held: *const Held, tokens: []const Token, index: usize) bool {
    assert(index < tokens.len);

    if (index == 0) return false;

    const callee = tokens[index - 1];
    if (callee.kind != .identifier) return false;
    return held.text_of(callee)[0] != '@';
}

fn guard_ahead(held: *const Held, options: *const struct { construct: View, guard: View }) bool {
    assert(options.guard.span().end() <= held.source.len);
    assert(options.construct.span().end() <= held.source.len);

    if (options.guard.is_an_arm()) return false;
    if (options.guard.span().end() > options.construct.span().offset) return false;
    if (!word_within(held, options.guard.span(), "return")) return false;

    const above = options.guard.parent() orelse return false;
    var node = options.construct;

    for (0..held.front.node_count()) |_| {
        if (node.index() == above.index()) return true;
        if (node.index() < above.index()) return false;

        node = node.parent() orelse return false;
    }

    return false;
}

fn word_within(held: *const Held, span: Span, word: []const u8) bool {
    assert(span.end() <= held.source.len);
    assert(word.len > 0);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, span.offset);
    const end = token_index_at(tokens, span.end());

    assert(first <= end);

    for (tokens[first..end]) |token| {
        if (std.mem.eql(u8, held.text_of(token), word)) return true;
    }

    return false;
}

fn header_names(held: *const Held, view: View, text: []const u8) bool {
    assert(view.span().end() <= held.source.len);
    assert(text.len > 0);

    const header = header_tokens(held, view) orelse return false;

    for (header) |token| {
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, held.text_of(token), text)) return true;
    }

    return false;
}

fn match_decided(
    held: *const Held,
    options: *const struct { body: View, match: View },
    offset: u32,
) bool {
    assert(options.body.span().contains(offset));
    assert(options.match.span().contains(offset));
    assert(offset < held.source.len);

    if (!header_contains(options.match, offset)) return false;
    if (!subject_direct(held, options.match)) return false;
    if (!prong_unreachable(held, options.match)) {
        if (!match_falls_through(held, options.match)) return false;
    }

    if (subject_narrowed(held, options.match)) return false;

    return !narrowed_before(held, &.{ .body = options.body, .match = options.match });
}

fn subject_direct(held: *const Held, match: View) bool {
    assert(match.span().end() <= held.source.len);

    const statement = match.as_statement() orelse return false;
    const header = statement.header() orelse return false;
    const tokens = held.code_tokens;
    const first = token_index_at(tokens, header.span().offset);
    const end = token_index_at(tokens, header.span().end());

    assert(first <= end);
    assert(end <= tokens.len);

    for (tokens[first..end], first..) |token, index| {
        if (index == first) continue;
        if (!std.mem.eql(u8, held.text_of(token), "(")) continue;

        const before = held.text_of(tokens[index - 1]);
        if (scan.word_in(&call_closers, before)) return false;
        if (tokens[index - 1].kind != .identifier) continue;
        if (before[0] != '@') return false;
    }

    return true;
}

fn subject_narrowed(held: *const Held, match: View) bool {
    assert(match.span().end() <= held.source.len);

    const inner = header_tokens(held, match) orelse return false;
    var node = match;

    for (0..held.front.node_count()) |_| {
        const above = node.parent() orelse return false;
        if (above.category() == .function) return false;

        if (above.is_an_arm()) {
            const owner = arm_owner(above) orelse return false;
            const outer = header_tokens(held, owner) orelse return false;

            if (tokens_lead(held, &.{ .inner = inner, .outer = outer })) {
                var admitted: Patterns = .empty;

                patterns_add(held, above, &admitted);

                if (narrowed_by(held, &admitted, match)) return true;
            }
        }

        node = above;
    }

    return false;
}

fn header_tokens(held: *const Held, view: View) ?[]const Token {
    assert(view.span().end() <= held.source.len);

    const statement = view.as_statement() orelse return null;
    const header = statement.header() orelse return null;
    const tokens = held.code_tokens;
    const first = token_index_at(tokens, header.span().offset);
    const end = token_index_at(tokens, header.span().end());

    assert(first <= end);
    assert(end <= tokens.len);

    return tokens[first..end];
}

fn tokens_lead(
    held: *const Held,
    options: *const struct { inner: []const Token, outer: []const Token },
) bool {
    assert(options.outer.len <= held.code_tokens.len);
    assert(options.inner.len <= held.code_tokens.len);

    if (options.inner.len == 0) return false;
    if (options.outer.len < options.inner.len) return false;

    for (options.inner, options.outer[0..options.inner.len]) |wanted, found| {
        if (!std.mem.eql(u8, held.text_of(wanted), held.text_of(found))) return false;
    }

    return true;
}

pub fn views_before(
    held: *const Held,
    category: View.Category,
    within: Span,
    offset: u32,
) Context.Views {
    assert(category != .other);
    assert(within.end() <= held.source.len);
    assert(offset <= within.end());

    const positions = held.front.nodes_of(category);
    const first = node_position_at(held, positions, within.offset);
    const after = node_position_at(held, positions, offset + 1);

    assert(first <= after);
    assert(after <= positions.len);

    return .{
        .front = held.front,
        .positions = positions[first..after],
        .remaining = after - first,
    };
}

fn node_position_at(held: *const Held, positions: []const u32, offset: u32) u32 {
    assert(positions.len <= held.front.node_count());
    assert(offset <= held.source.len + 1);

    var first: u32 = 0;
    var after: u32 = @intCast(positions.len);

    for (0..33) |_| {
        if (first == after) break;

        const middle = first + @divTrunc(after - first, 2);
        const node = held.front.view(positions[middle]).?;

        if (node.span().offset < offset) {
            first = middle + 1;
        } else {
            after = middle;
        }
    }

    assert(first == after);

    return first;
}

fn unreachable_after(held: *const Held, construct: View) bool {
    assert(construct.span().end() <= held.source.len);
    assert(construct.span().length > 0);

    if (else_unreachable(held, construct)) return true;

    const tokens = held.code_tokens;
    const end = token_index_at(tokens, construct.span().end());

    assert(end <= tokens.len);

    var index = end;

    if (index < tokens.len) {
        if (std.mem.eql(u8, held.text_of(tokens[index]), ";")) index += 1;
    }

    if (index >= tokens.len) return false;
    return std.mem.eql(u8, held.text_of(tokens[index]), "unreachable");
}

fn unreachable_block_open(
    held: *const Held,
    tokens: []const Token,
    options: struct { last: u32, start: u32 },
) ?u32 {
    assert(options.start <= options.last);
    assert(options.last < tokens.len);

    if (!std.mem.eql(u8, held.text_of(tokens[options.last]), "}")) return null;

    const semi = significant_before(
        tokens,
        .{ .end = options.last, .start = options.start },
    ) orelse return null;
    if (!std.mem.eql(u8, held.text_of(tokens[semi]), ";")) return null;

    const word = significant_before(tokens, .{ .end = semi, .start = options.start }) orelse
        return null;
    if (!std.mem.eql(u8, held.text_of(tokens[word]), "unreachable")) return null;

    const open = significant_before(tokens, .{ .end = word, .start = options.start }) orelse
        return null;
    if (!std.mem.eql(u8, held.text_of(tokens[open]), "{")) return null;
    return open;
}

fn loops_until_return(
    held: *const Held,
    options: *const struct { inner: View, loop: View },
) bool {
    assert(options.loop.span().end() <= held.source.len);
    assert(options.inner.span().end() <= options.loop.span().end());

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, options.loop.span().offset);
    const opening = token_index_at(tokens, options.inner.span().offset);
    const end = token_index_at(tokens, options.inner.span().end());

    assert(first <= opening);
    assert(opening <= end);

    if (!condition_true(held, tokens[first..opening])) return false;

    const label = loop_label(held, tokens[first..opening]);

    for (tokens[opening..end], opening..) |token, index| {
        if (!std.mem.eql(u8, held.text_of(token), "break")) continue;
        if (breaks_the_loop(held, options.inner, label, @intCast(index))) return false;
    }

    return true;
}

fn condition_true(held: *const Held, header: []const Token) bool {
    assert(header.len <= held.code_tokens.len);

    for (header, 0..) |token, index| {
        if (!std.mem.eql(u8, held.text_of(token), "while")) continue;
        if (index + 3 >= header.len) return false;
        if (!std.mem.eql(u8, held.text_of(header[index + 1]), "(")) return false;
        if (!std.mem.eql(u8, held.text_of(header[index + 2]), "true")) return false;
        return std.mem.eql(u8, held.text_of(header[index + 3]), ")");
    }

    return false;
}

fn loop_label(held: *const Held, header: []const Token) ?[]const u8 {
    assert(header.len <= held.code_tokens.len);

    if (header.len < 2) return null;
    if (header[0].kind != .identifier) return null;
    if (!std.mem.eql(u8, held.text_of(header[1]), ":")) return null;
    return held.text_of(header[0]);
}

fn breaks_the_loop(held: *const Held, inner: View, label: ?[]const u8, index: u32) bool {
    const tokens = held.code_tokens;

    assert(index < tokens.len);
    assert(inner.span().contains(tokens[index].offset));

    if (index + 2 < tokens.len) {
        if (std.mem.eql(u8, held.text_of(tokens[index + 1]), ":")) {
            const target = label orelse return false;
            return std.mem.eql(u8, held.text_of(tokens[index + 2]), target);
        }
    }

    const loop = held.front.enclosing(.loop, tokens[index].offset) orelse return true;

    return loop.span().offset < inner.span().offset;
}

fn header_contains(view: View, offset: u32) bool {
    assert(view.index() < view.node_count());
    assert(view.span().contains(offset));

    const statement = view.as_statement() orelse return false;
    const header = statement.header() orelse return false;

    return header.span().contains(offset);
}

fn exits_within(held: *const Held, span: Span) bool {
    assert(span.end() <= held.source.len);

    const tokens = held.code_tokens;
    const first = token_index_at(tokens, span.offset);
    const end = token_index_at(tokens, span.end());

    assert(first <= end);

    for (tokens[first..end]) |token| {
        if (scan.word_in(&exit_words, held.text_of(token))) return true;
    }

    return false;
}

fn match_falls_through(held: *const Held, match: View) bool {
    assert(match.span().end() <= held.source.len);
    assert(match.span().length > 0);

    if (!unreachable_after(held, match)) return false;

    var arms: Arms = .of(match);

    for (0..arms.budget) |_| {
        const arm = arms.next() orelse return false;
        if (exits_within(held, arm.span())) return true;
    }

    return false;
}

fn prong_unreachable(held: *const Held, match: View) bool {
    assert(match.span().end() <= held.source.len);
    assert(match.span().length > 0);

    var arms: Arms = .of(match);

    for (0..arms.budget) |_| {
        const arm = arms.next() orelse return false;
        if (arm_unreachable(held, arm)) return true;
    }

    return false;
}

fn arm_unreachable(held: *const Held, arm: View) bool {
    assert(arm.span().end() <= held.source.len);

    if (!arm.is_an_arm()) return false;

    const tokens = held.code_tokens;
    const start = token_index_at(tokens, arm.span().offset);
    const end = token_index_at(tokens, arm.span().end());

    assert(start <= end);

    const last = significant_before(tokens, .{ .end = end, .start = start }) orelse return false;
    if (!std.mem.eql(u8, held.text_of(tokens[last]), "unreachable")) return false;

    const before = significant_before(tokens, .{ .end = last, .start = start }) orelse return false;
    return std.mem.eql(u8, held.text_of(tokens[before]), "=>");
}

fn arm_owner(arm: View) ?View {
    assert(arm.index() < arm.node_count());

    const above = arm.parent() orelse return null;
    if (above.category() == .match) return above;

    const outer = above.parent() orelse return null;
    if (outer.category() == .match) return outer;
    return null;
}

pub fn token_index_at(tokens: []const Token, offset: u32) u32 {
    assert(tokens.len < std.math.maxInt(u32));

    var low: u32 = 0;
    var high: u32 = @intCast(tokens.len);

    for (0..64) |_| {
        if (low >= high) break;

        const middle = low + (high - low) / 2;

        if (tokens[middle].offset < offset) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }

    assert(low <= tokens.len);

    return low;
}

pub fn is_name_path(text: []const u8) bool {
    if (text.len == 0) return false;
    if (text[0] == '.') return false;
    if (text[text.len - 1] == '.') return false;
    if (std.mem.find(u8, text, "..") != null) return false;

    for (text) |byte| {
        if (byte == '.') continue;
        if (!scan.is_identifier_part(byte)) return false;
    }

    return !std.ascii.isDigit(text[0]);
}

pub fn copies_a_name(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    var inner = scan.trim_ascii(text);

    for (0..8) |_| {
        if (inner.len == 0) return false;
        if (inner[0] != '@') break;

        const open = std.mem.findScalar(u8, inner, '(') orelse return false;
        if (!std.mem.endsWith(u8, inner, ")")) return false;

        const arguments = inner[open + 1 .. inner.len - 1];
        const comma = std.mem.findScalarLast(u8, arguments, ',');

        inner = scan.trim_ascii(if (comma) |at| arguments[at + 1 ..] else arguments);
    }

    const end = std.mem.find(u8, inner, " orelse") orelse inner.len;
    const head = scan.trim_ascii(inner[0..end]);
    const name = std.mem.cutSuffix(u8, head, ".?") orelse head;

    return is_name_path(name);
}

pub fn significant_before(
    tokens: []const Token,
    options: struct { end: u32, start: u32 },
) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= tokens.len);

    var cursor = options.end;

    for (0..options.end - options.start) |_| {
        if (cursor <= options.start) break;

        cursor -= 1;

        if (Token.is_significant(tokens[cursor].kind)) {
            assert(cursor >= options.start);
            assert(cursor < options.end);

            return cursor;
        }
    }

    return null;
}

pub fn next_significant(
    tokens: []const Token,
    options: struct { end: u32, start: u32 },
) ?u32 {
    assert(options.start <= options.end);
    assert(options.end <= tokens.len);

    for (tokens[options.start..options.end], options.start..) |token, index| {
        if (Token.is_significant(token.kind)) return @intCast(index);
    }

    return null;
}

pub fn std_call_total(held: *const Held, call: View.Call, written: []const u8) bool {
    assert(call.view.span().end() <= held.source.len);
    assert(written.len > 0);

    const resolved = resolve_std_call(held, call, written) orelse return false;

    return scan.word_in(&std_calls_total, resolved.slice());
}

pub fn std_call_is(
    held: *const Held,
    call: View.Call,
    options: *const struct { target: []const u8, written: []const u8 },
) bool {
    assert(call.view.span().end() <= held.source.len);
    assert(options.written.len > 0);
    assert(options.target.len > 0);

    const resolved = resolve_std_call(held, call, options.written) orelse return false;

    return std.mem.eql(u8, resolved.slice(), options.target);
}

pub fn is_assert_callee(held: *const Held, call: View.Call, written: []const u8) bool {
    assert(call.view.span().end() <= held.source.len);
    assert(written.len > 0);

    if (std.mem.eql(u8, written, "assert")) return true;
    return std_call_is(held, call, &.{ .target = std_assert_call, .written = written });
}

pub fn is_assert_or_expect_local(
    context: *const Context,
    call: View.Call,
    written: []const u8,
) bool {
    assert(call.view.span().end() <= context.source.len);
    assert(written.len > 0);

    const held: Held = .local_of(context);

    if (is_assert_callee(&held, call, written)) return true;

    return is_expect_callee(&held, call, written);
}

pub fn is_expect_callee(held: *const Held, call: View.Call, written: []const u8) bool {
    assert(call.view.span().end() <= held.source.len);
    assert(written.len > 0);

    const resolved = resolve_std_call(held, call, written) orelse return names_testing(written);

    return std.mem.startsWith(u8, resolved.slice(), std_expect_prefix);
}

fn names_testing(written: []const u8) bool {
    assert(written.len > 0);
    assert(std_expect_prefix.len > 0);

    const cut = std.mem.find(u8, written, ".testing.expect") orelse return false;
    return cut > 0 and std.mem.findScalar(u8, written[0..cut], '.') == null;
}

pub fn std_assert_helper_name_local(
    context: *const Context,
    call: View.Call,
    written: []const u8,
) ?[]const u8 {
    assert(call.view.span().end() <= context.source.len);
    assert(written.len > 0);

    const held: Held = .local_of(context);
    const resolved = resolve_std_call(&held, call, written) orelse return null;
    const path = resolved.slice();

    if (std.mem.eql(u8, path, std_assert_call)) return "assert";
    if (std.mem.eql(u8, path, std_expect_prefix)) return "expect";
    return null;
}

pub fn std_starts_with_local(context: *const Context, branch: View, callee: []const u8) bool {
    assert(branch.span().end() <= context.source.len);
    assert(callee.len > 0);

    if (std.mem.eql(u8, callee, std_starts_with_call)) return true;

    const held: Held = .local_of(context);
    const span = branch.span();

    for (context.front.nodes_in(.call, span)) |position| {
        const node = context.view(position);
        if (node.span().end() > span.end()) continue;

        const call = node.as_call() orelse continue;
        const call_span = call_callee_span(&held, call) orelse continue;
        if (!std.mem.eql(u8, scan.trim_ascii(held.span_text(call_span)), callee)) continue;
        if (std_call_is(
            &held,
            call,
            &.{ .target = std_starts_with_call, .written = callee },
        )) return true;
    }

    return false;
}

pub fn resolve_std_call(held: *const Held, call: View.Call, written: []const u8) ?StdPath {
    assert(call.view.span().end() <= held.source.len);
    assert(written.len > 0);

    if (std_path_normalized(written)) |path| return path;
    if (written[0] == '@') return null;

    const tokens = held.code_tokens;
    const callee_span = call_callee_span(held, call) orelse return null;
    const head_index = next_significant_in_span(tokens, callee_span) orelse return null;
    var head = tokens[head_index];
    if (head.kind != .identifier) return null;
    if (head.end() > callee_span.end()) return null;

    var suffix_buffers: [2][std_path_bytes_max]u8 = undefined;
    var path_buffer: [std_path_bytes_max]u8 = undefined;
    var suffix = scan.trim_ascii(held.source[head.end()..callee_span.end()]);

    for (0..alias_depth_max) |step| {
        const value = constant_binding_value(held, head) orelse return null;
        const target = scan.trim_ascii(held.span_text(value.span()));
        if (target.len == 0) return null;

        const resolved = std_target_joined(
            &path_buffer,
            &.{ .suffix = suffix, .target = target },
        ) orelse return null;
        if (std_path_normalized(resolved)) |path| return path;

        const index_next = next_significant_in_span(tokens, value.span()) orelse return null;
        const head_next = tokens[index_next];
        if (head_next.kind != .identifier) return null;
        if (head_next.offset == head.offset) return null;
        if (head_next.end() > value.span().end()) return null;

        const tail_next = scan.trim_ascii(held.source[head_next.end()..value.span().end()]);
        suffix = join_bytes(
            &suffix_buffers[step % 2],
            &.{ .head = tail_next, .tail = suffix },
        ) orelse return null;
        head = head_next;
    }

    return null;
}

fn call_callee_span(held: *const Held, call: View.Call) ?Span {
    assert(call.view.span().end() <= held.source.len);

    if (call.callee()) |callee| return callee.span();

    const position = call.name_token() orelse return null;
    const tokens = held.front.tokens();

    assert(position < tokens.len);

    return tokens[position].span();
}

fn next_significant_in_span(tokens: []const Token, span: Span) ?u32 {
    assert(tokens.len < std.math.maxInt(u32));
    assert(span.offset <= span.end());

    const start = token_index_at(tokens, span.offset);
    const end = token_index_at(tokens, span.end());

    if (start >= end) return null;
    return next_significant(tokens, .{ .end = end, .start = start });
}

fn constant_declared_value(held: *const Held, head: Token) ?View {
    assert(head.end() <= held.source.len);
    assert(head.length > 0);

    const name = held.text_of(head);
    var current: ?View = held.front.view_at(.name, head.offset);

    for (0..held.front.node_count()) |_| {
        const node = current orelse return null;

        var members = held.nodes.nodes_of(&.{
            .category = .declaration,
            .name = name,
            .place = .{ .parent = node.index() },
        });

        for (0..held.front.node_count()) |_| {
            const child = members.next() orelse break;
            const declaration = child.as_declaration() orelse continue;
            if (declaration.is_mutable()) return null;

            return declaration.value();
        }

        current = node.parent();
    }

    return null;
}

fn constant_binding_value(held: *const Held, head: Token) ?View {
    assert(head.end() <= held.source.len);
    assert(head.length > 0);

    const bindings = held.front.bindings();
    if (bindings == .empty) return constant_declared_value(held, head);

    const reference = bindings.reference_bound_named(head.span()) orelse return null;

    const index = switch (bindings.reference_at(reference).resolution) {
        .bound => |bound_index| bound_index,
        .builtin, .external, .maybe, .unresolved => return null,
    };

    if (index >= bindings.count()) return null;

    const bound = bindings.at(index);
    if (bound.class != .constant) return null;
    if (bound.node >= held.front.node_count()) return null;

    const node = held.front.view(bound.node) orelse return null;
    const declaration = node.declaring_of().as_declaration() orelse return null;
    if (declaration.is_mutable()) return null;
    return declaration.value();
}

fn std_target_joined(
    buffer: *[std_path_bytes_max]u8,
    options: *const struct { suffix: []const u8, target: []const u8 },
) ?[]const u8 {
    assert(options.target.len <= std.math.maxInt(u32));
    assert(options.suffix.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, options.target, std_import)) {
        return join_bytes(buffer, &.{ .head = "std", .tail = options.suffix });
    }

    return join_bytes(buffer, &.{ .head = options.target, .tail = options.suffix });
}

fn std_path_normalized(spelled: []const u8) ?StdPath {
    assert(spelled.len <= std.math.maxInt(u32));

    const rest = std.mem.cutPrefix(u8, spelled, std_import_prefix) orelse
        std.mem.cutPrefix(u8, spelled, std_prefix) orelse
        return null;

    if (rest.len == 0) return null;
    if (rest[rest.len - 1] == '.') return null;

    const total = std_prefix.len + rest.len;
    if (total > std_path_bytes_max) return null;

    var path: StdPath = .{ .bytes = undefined, .length = @intCast(total) };

    @memcpy(path.bytes[0..std_prefix.len], std_prefix);
    @memcpy(path.bytes[std_prefix.len..total], rest);

    assert(path.length == total);
    assert(path.length <= std_path_bytes_max);

    return path;
}

fn join_bytes(
    buffer: *[std_path_bytes_max]u8,
    options: *const struct { head: []const u8, tail: []const u8 },
) ?[]const u8 {
    assert(options.head.len <= std.math.maxInt(u32));
    assert(options.tail.len <= std.math.maxInt(u32));

    const total = options.head.len + options.tail.len;
    if (total > buffer.len) return null;

    @memcpy(buffer[0..options.head.len], options.head);
    @memcpy(buffer[options.head.len..total], options.tail);

    return buffer[0..total];
}

pub fn compared_in_a_guard(
    held: *const Held,
    place: struct { end: u32, position: u32, start: u32 },
) bool {
    const tokens = held.code_tokens;

    assert(place.start <= place.position);
    assert(place.position < place.end);
    assert(place.end <= tokens.len);

    if (significant_before(tokens, .{ .end = place.position, .start = place.start })) |previous| {
        if (std.mem.eql(u8, held.text_of(tokens[previous]), ".")) return false;
    }

    const bounds = unwrapped_parens(
        held,
        tokens,
        .{ .end = place.end, .position = place.position, .start = place.start },
    );

    if (!compared_at(
        held,
        tokens,
        .{ .end = place.end, .first = bounds.first, .last = bounds.last, .start = place.start },
    )) return false;

    return opens_a_guard(held, .{ .index = bounds.first, .start = place.start });
}

fn unwrapped_parens(
    held: *const Held,
    tokens: []const Token,
    options: struct { end: u32, position: u32, start: u32 },
) TokenPair {
    assert(options.start <= options.position);
    assert(options.position < options.end);
    assert(options.end <= tokens.len);

    var first = options.position;
    var last = options.position;

    for (0..4) |_| {
        const before = significant_before(tokens, .{ .end = first, .start = options.start }) orelse
            break;
        const after = next_significant(tokens, .{ .end = options.end, .start = last + 1 }) orelse
            break;
        if (!std.mem.eql(u8, held.text_of(tokens[before]), "(")) break;
        if (!std.mem.eql(u8, held.text_of(tokens[after]), ")")) break;

        first = before;
        last = after;
    }

    return .{ .first = first, .last = last };
}

fn compared_at(
    held: *const Held,
    tokens: []const Token,
    options: struct { end: u32, first: u32, last: u32, start: u32 },
) bool {
    assert(options.start <= options.first);
    assert(options.first <= options.last);
    assert(options.last < options.end);
    assert(options.end <= tokens.len);

    if (significant_before(tokens, .{ .end = options.first, .start = options.start })) |before| {
        if (scan.word_in(&comparison_words, held.text_of(tokens[before]))) return true;
    }

    if (next_significant(tokens, .{ .end = options.end, .start = options.last + 1 })) |after| {
        if (scan.word_in(&comparison_words, held.text_of(tokens[after]))) return true;
    }

    return false;
}

fn opens_a_guard(held: *const Held, options: struct { index: u32, start: u32 }) bool {
    const tokens = held.code_tokens;

    assert(options.start <= options.index);
    assert(options.index < tokens.len);

    var cursor = options.index;
    var depth: u32 = 0;

    for (0..guard_scan_max) |_| {
        cursor = significant_before(tokens, .{ .end = cursor, .start = options.start }) orelse
            return false;

        const text = held.text_of(tokens[cursor]);

        if (std.mem.eql(u8, text, ")")) depth += 1;

        if (std.mem.eql(u8, text, "(")) {
            if (depth == 0) {
                const keyword = significant_before(
                    tokens,
                    .{ .end = cursor, .start = options.start },
                ) orelse return false;
                return std.mem.eql(u8, held.text_of(tokens[keyword]), "if");
            }

            depth -= 1;
        }
    }

    return false;
}

pub fn exits_by_return(
    held: *const Held,
    options: *const struct { header: View, statement: View },
) bool {
    assert(options.statement.span().end() <= held.source.len);
    assert(options.header.span().end() <= options.statement.span().end());

    if (options.statement == .zig) {
        if (options.statement.zig.holds(.else_keyword)) return false;
    }

    const tokens = held.code_tokens;
    const after_header = token_index_at(tokens, options.header.span().end());
    const end = token_index_at(tokens, options.statement.span().end());

    assert(after_header <= end);

    var cursor = next_significant(tokens, .{ .end = end, .start = after_header }) orelse
        return false;

    if (std.mem.eql(u8, held.text_of(tokens[cursor]), ")")) {
        cursor = next_significant(tokens, .{ .end = end, .start = cursor + 1 }) orelse
            return false;
    }

    if (std.mem.eql(u8, held.text_of(tokens[cursor]), "{")) {
        cursor = next_significant(tokens, .{ .end = end, .start = cursor + 1 }) orelse
            return false;
    }

    return std.mem.eql(u8, held.text_of(tokens[cursor]), "return");
}

pub fn name_at_max_int(condition: []const u8) ?[]const u8 {
    assert(condition.len <= std.math.maxInt(u32));

    const equal = std.mem.find(u8, condition, "==") orelse return null;
    const left = scan.trim_ascii(condition[0..equal]);
    const right = scan.trim_ascii(condition[equal + 2 ..]);

    if (is_max_int_call(right)) return left;
    return if (is_max_int_call(left)) right else null;
}

fn is_max_int_call(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, text, std_max_int_prefix)) return false;
    return std.mem.endsWith(u8, text, ")");
}

pub fn std_method_total(
    held: *const Held,
    call: View.Call,
    callee: []const u8,
    position: u32,
    options: struct { check_local_update: bool, is_slice: bool },
) bool {
    assert(call.view.span().end() <= held.source.len);
    assert(callee.len > 0);

    const dot = std.mem.findScalarLast(u8, callee, '.') orelse return false;
    if (dot + 1 >= callee.len) return false;

    const method = callee[dot + 1 ..];
    const argument_count = call.arguments().count();

    if (std.mem.eql(u8, method, "writeAll")) {
        return position == 0 and options.is_slice and argument_count == 1;
    }

    if (std.mem.eql(u8, method, "writeByte")) {
        return position == 0 and argument_count == 1;
    }

    if (std.mem.eql(u8, method, "writeInt")) {
        if (std_call_is(
            held,
            call,
            &.{ .target = std_write_int_call, .written = callee },
        )) return false;
        return argument_count == 3 and (position == 1 or position == 2);
    }

    if (std.mem.eql(u8, method, "update")) {
        if (position != 0) return false;
        if (!options.is_slice) return false;
        if (argument_count != 1) return false;

        if (options.check_local_update) {
            if (declares_function_named(held, "update")) return false;
        }

        return true;
    }

    return false;
}

fn declares_function_named(held: *const Held, name: []const u8) bool {
    assert(name.len > 0);
    assert(held.front.node_count() > 0);

    return held.nodes.first(&.{ .category = .function, .name = name }) != null;
}

pub fn is_std_log_call(held: *const Held, call: View.Call, written: []const u8) bool {
    assert(call.view.span().end() <= held.source.len);
    assert(written.len > 0);

    const resolved = resolve_std_call(held, call, written) orelse return false;
    const path = resolved.slice();

    if (scan.word_in(&std_log_calls, path)) return true;
    if (!std.mem.startsWith(u8, path, std_log_scoped_prefix)) return false;

    const close_dot = std.mem.findLast(u8, path, ").") orelse return false;
    const method = path[close_dot + 2 ..];

    return scan.word_in(&std_log_methods, method);
}

pub fn zig_closed_std_type(context: *const Context, scope: View, raw_text: []const u8) bool {
    assert(scope.span().end() <= context.source.len);
    assert(raw_text.len <= context.source.len);

    if (context.front.language != .zig) return false;

    const trimmed = unparenthesize_type(raw_text);
    if (trimmed.len == 0) return false;

    const held: Held = .local_of(context);
    var buffers: [2][std_path_bytes_max]u8 = undefined;
    const resolved = resolve_std_type_text(&held, scope, trimmed, &buffers);

    if (scan.word_listed(context.conventions.parameter_valueless_types, resolved.text)) {
        return true;
    }

    if (cut_balanced_type_call(
        &.{ .prefix = "std.EnumSet(", .text = resolved.text },
    ) != null) return true;

    if (cut_balanced_type_call(
        &.{ .prefix = "std.enums.EnumSet(", .text = resolved.text },
    ) != null) return true;

    if (cut_balanced_type_call(
        &.{ .prefix = "std.meta.Tag(", .text = resolved.text },
    )) |argument| {
        return is_tagged_union_argument(context, resolved.scope, argument);
    }

    return false;
}

fn resolve_std_type_text(
    held: *const Held,
    scope_start: View,
    text_start: []const u8,
    buffers: *[2][std_path_bytes_max]u8,
) ResolvedType {
    assert(scope_start.span().end() <= held.source.len);
    assert(text_start.len > 0);

    var current = text_start;
    var scope = scope_start;

    for (0..alias_depth_max) |step| {
        const buffer = &buffers[step % 2];
        const next = resolve_std_type_step(held, scope, current, buffer) orelse break;

        current = next.text;
        scope = next.scope;
    }

    return .{ .scope = scope, .text = current };
}

fn resolve_std_type_step(
    held: *const Held,
    scope: View,
    current: []const u8,
    buffer: *[std_path_bytes_max]u8,
) ?ResolvedType {
    assert(scope.span().end() <= held.source.len);
    assert(current.len > 0);

    if (std.mem.cutPrefix(u8, current, std_import_prefix)) |rest| {
        const joined = join_bytes(buffer, &.{ .head = std_prefix, .tail = rest }) orelse
            return null;

        return .{ .scope = scope, .text = joined };
    }

    if (std.mem.startsWith(u8, current, std_prefix)) return null;

    if (std.mem.findScalar(u8, current, '(')) |open| {
        const callee = scan.trim_ascii(current[0..open]);
        const arguments = current[open..];
        if (callee.len == 0) return null;
        if (!is_name_path(callee)) return null;

        var head_buffer: [std_path_bytes_max]u8 = undefined;
        const expanded = resolve_name_head(held, scope, callee, &head_buffer) orelse return null;
        const joined = join_bytes(
            buffer,
            &.{ .head = expanded.text, .tail = arguments },
        ) orelse return null;

        return .{ .scope = expanded.scope, .text = joined };
    }

    if (!is_name_path(current)) return null;

    return resolve_name_head(held, scope, current, buffer);
}

fn resolve_name_head(
    held: *const Held,
    scope: View,
    path: []const u8,
    buffer: *[std_path_bytes_max]u8,
) ?ResolvedType {
    assert(scope.span().end() <= held.source.len);
    assert(path.len > 0);

    const dot = std.mem.findScalar(u8, path, '.') orelse path.len;
    const head = path[0..dot];
    const suffix = path[dot..];
    const found = lookup_scoped_declaration(held, scope, head) orelse return null;
    const target = scan.trim_ascii(found.value.text(held.source));
    if (target.len == 0) return null;
    if (found.value.as_container() != null) return null;
    if (std.mem.eql(u8, target, "@This()")) return null;

    if (std.mem.startsWith(u8, target, "@import")) {
        if (!std.mem.eql(u8, target, std_import)) {
            if (!std.mem.startsWith(u8, target, std_import_prefix)) return null;
        }
    }

    const joined = std_target_joined(buffer, &.{ .suffix = suffix, .target = target }) orelse
        return null;
    if (std.mem.eql(u8, joined, path)) return null;

    return .{ .scope = found.scope, .text = joined };
}

fn lookup_scoped_declaration(held: *const Held, scope: View, name: []const u8) ?ScopedDecl {
    assert(scope.span().end() <= held.source.len);
    assert(name.len > 0);

    var current: ?View = scope;

    for (0..scylla.limits.parse_depth_max) |_| {
        const node = current orelse return null;

        if (lookup_member_declaration(held, node, name)) |value| {
            return .{ .scope = node, .value = value };
        }

        current = node.parent();
    }

    return null;
}

fn lookup_member_declaration(held: *const Held, container: View, name: []const u8) ?View {
    assert(container.span().end() <= held.source.len);
    assert(name.len > 0);

    var members = held.nodes.nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = .{ .parent = container.index() },
    });

    for (0..held.front.node_count()) |_| {
        const node = members.next() orelse break;
        const declaration = node.as_declaration() orelse continue;
        if (declaration.is_mutable()) continue;

        return declaration.value();
    }

    return null;
}

fn unparenthesize_type(raw: []const u8) []const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    var text = scan.trim_ascii(raw);

    for (0..4) |_| {
        if (text.len < 2) break;
        if (text[0] != '(') break;
        if (text[text.len - 1] != ')') break;
        if (!parens_match_ends(text)) break;

        text = scan.trim_ascii(text[1 .. text.len - 1]);
    }

    return text;
}

fn parens_match_ends(text: []const u8) bool {
    assert(text.len >= 2);
    assert(text[0] == '(');
    assert(text[text.len - 1] == ')');

    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        if (byte == '(') depth += 1;

        if (byte == ')') {
            if (depth == 0) return false;

            depth -= 1;

            if (depth == 0) return index + 1 == text.len;
        }
    }

    return false;
}

fn cut_balanced_type_call(
    options: *const struct { prefix: []const u8, text: []const u8 },
) ?[]const u8 {
    assert(options.text.len > 0);
    assert(options.prefix.len >= 2);
    assert(options.prefix[options.prefix.len - 1] == '(');

    const rest = std.mem.cutPrefix(u8, options.text, options.prefix) orelse return null;
    if (rest.len < 2) return null;
    if (rest[rest.len - 1] != ')') return null;

    const paren_slice = options.text[options.prefix.len - 1 ..];
    if (!parens_match_ends(paren_slice)) return null;

    const inner = scan.trim_ascii(rest[0 .. rest.len - 1]);
    return if (inner.len > 0) inner else null;
}

fn is_tagged_union_argument(
    context: *const Context,
    scope: View,
    raw_argument: []const u8,
) bool {
    assert(scope.span().end() <= context.source.len);
    assert(raw_argument.len > 0);

    const argument = unparenthesize_type(raw_argument);
    if (argument.len == 0) return false;
    if (is_tagged_union_text(argument)) return true;

    if (std.mem.eql(u8, argument, "@This()")) {
        const container = enclosing_container(scope) orelse return false;
        return is_tagged_union_text(container.text(context.source));
    }

    if (!is_name_path(argument)) return false;

    var state: UnionLookup = .{
        .at = scope,
        .current = argument,
        .from_path = context.path,
        .held = .local_of(context),
        .scoped = true,
    };
    var path_buffer: [2][std_path_bytes_max]u8 = undefined;

    for (0..12) |step| {
        switch (tagged_union_step(context, &state, &path_buffer[step % 2])) {
            .advance => continue,
            .found_open => return false,
            .found_tagged => return true,
        }
    }

    return false;
}

fn tagged_union_import(
    context: *const Context,
    state: *UnionLookup,
    imported: *const ImportedZig,
    rest: []const u8,
    buffer: *[std_path_bytes_max]u8,
) UnionStep {
    assert(imported.specifier.len > 0);
    assert(state.from_path.len <= std.math.maxInt(u32));

    const imports = context.imports orelse return .found_open;
    const opening: Imports.Opening = .{
        .from = state.from_path,
        .specifier = imported.specifier,
    };
    const opened = imports.open(&opening) orelse return .found_open;
    const next = join_dot_path(buffer, &.{ .head = imported.suffix, .tail = rest }) orelse
        return .found_open;
    if (next.len == 0) return .found_open;

    state.held = .{
        .code_tokens = opened.code_tokens,
        .enclosures = null,
        .front = opened.front,
        .nodes = opened.nodes(),
        .source = opened.source,
    };

    state.from_path = opened.path;
    state.at = opened.front.root() orelse return .found_open;
    state.scoped = false;
    state.current = next;

    return .advance;
}

fn tagged_union_step(
    context: *const Context,
    state: *UnionLookup,
    buffer: *[std_path_bytes_max]u8,
) UnionStep {
    assert(state.current.len > 0);
    assert(state.at.span().end() <= state.held.source.len);

    const dot = std.mem.findScalar(u8, state.current, '.') orelse state.current.len;
    const head = state.current[0..dot];
    const rest = if (dot < state.current.len) state.current[dot + 1 ..] else "";
    const found = lookup_union_declaration(state, head) orelse return .found_open;
    const spelled = scan.trim_ascii(found.value.text(state.held.source));
    if (spelled.len == 0) return .found_open;

    if (import_zig_specifier(spelled)) |imported| {
        return tagged_union_import(context, state, &imported, rest, buffer);
    }

    if (found.value.as_container() != null) {
        if (rest.len == 0) {
            return if (is_tagged_union_text(spelled)) .found_tagged else .found_open;
        }

        state.at = found.value;
        state.scoped = false;
        state.current = rest;

        return .advance;
    }

    if (std.mem.eql(u8, spelled, "@This()")) {
        const container = enclosing_container(found.scope) orelse return .found_open;

        if (rest.len == 0) {
            const text = container.text(state.held.source);
            return if (is_tagged_union_text(text)) .found_tagged else .found_open;
        }

        state.at = container;
        state.scoped = false;
        state.current = rest;

        return .advance;
    }

    if (!is_name_path(spelled)) return .found_open;

    state.current = join_dot_path(buffer, &.{ .head = spelled, .tail = rest }) orelse
        return .found_open;
    state.at = found.scope;
    state.scoped = true;

    return .advance;
}

fn lookup_union_declaration(state: *const UnionLookup, head: []const u8) ?ScopedDecl {
    assert(head.len > 0);
    assert(state.at.span().end() <= state.held.source.len);

    if (state.scoped) return lookup_scoped_declaration(&state.held, state.at, head);

    const value = lookup_member_declaration(&state.held, state.at, head) orelse return null;
    return .{ .scope = state.at, .value = value };
}

fn import_zig_specifier(spelled: []const u8) ?ImportedZig {
    assert(spelled.len > 0);

    const rest = std.mem.cutPrefix(u8, spelled, "@import(\"") orelse return null;
    const close_quote = std.mem.findScalar(u8, rest, '"') orelse return null;
    const specifier = rest[0..close_quote];
    if (!std.mem.endsWith(u8, specifier, ".zig")) return null;

    const after_quote = rest[close_quote + 1 ..];
    const after_paren = std.mem.cutPrefix(u8, scan.trim_ascii(after_quote), ")") orelse return null;
    const tail = scan.trim_ascii(after_paren);
    if (tail.len == 0) return .{ .specifier = specifier, .suffix = "" };

    const suffix = std.mem.cutPrefix(u8, tail, ".") orelse return null;
    if (suffix.len == 0) return null;
    if (!is_name_path(suffix)) return null;
    return .{ .specifier = specifier, .suffix = suffix };
}

fn join_dot_path(
    buffer: *[std_path_bytes_max]u8,
    options: *const struct { head: []const u8, tail: []const u8 },
) ?[]const u8 {
    assert(options.head.len <= std.math.maxInt(u32));
    assert(options.tail.len <= std.math.maxInt(u32));

    if (options.head.len == 0) return options.tail;
    if (options.tail.len == 0) return options.head;

    const total = options.head.len + 1 + options.tail.len;
    if (total > buffer.len) return null;

    @memcpy(buffer[0..options.head.len], options.head);
    buffer[options.head.len] = '.';
    @memcpy(buffer[options.head.len + 1 .. total], options.tail);

    return buffer[0..total];
}

fn enclosing_container(scope: View) ?View {
    assert(scope.index() < scope.node_count());

    var current: ?View = scope;

    for (0..scylla.limits.parse_depth_max) |_| {
        const node = current orelse return null;
        if (node.category() == .@"struct") return node;

        current = node.parent();
    }

    return null;
}

fn is_tagged_union_text(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    const brace = std.mem.findScalar(u8, text, '{') orelse return false;
    const header = text[0..brace];
    if (!scan.find_word(&.{ .haystack = header, .name = "union" })) return false;
    if (scan.find_word(&.{ .haystack = header, .name = "extern" })) return false;
    if (scan.find_word(&.{ .haystack = header, .name = "packed" })) return false;
    return std.mem.findScalar(u8, header, '(') != null;
}

pub fn package_specifier(
    imports: *Imports,
    packages: *Packages,
    opening: *const Imports.Opening,
    out: *[specifier_bytes_max]u8,
) ?[]const u8 {
    assert(opening.specifier.len > 0);
    assert(packages.count <= package_slot_count);

    const name = opening.specifier;
    if (!package_named(name)) return null;
    if (opening.from.len == 0) return null;

    const directory = std.Io.Dir.path.dirname(opening.from) orelse "";

    if (packages.get(&.{ .directory = directory, .name = name })) |slot| {
        if (!slot.found) return null;

        const length = slot.specifier_length;

        @memcpy(out[0..length], slot.specifier[0..length]);

        return out[0..length];
    }

    const found = package_lookup(imports, &.{ .from = opening.from, .name = name }, out);

    const entry: PackageEntry = .{
        .directory = directory,
        .found = found != null,
        .name = name,
        .specifier = found orelse "",
    };

    packages.put(&entry);

    return found;
}

fn package_named(name: []const u8) bool {
    assert(name.len > 0);

    if (name.len > package_name_bytes_max) return false;
    if (std.mem.endsWith(u8, name, ".zig")) return false;
    if (scan.word_in(&.{ "builtin", "root", "std" }, name)) return false;

    for (name) |byte| {
        if (byte == '-') continue;
        if (!scan.is_identifier_part(byte)) return false;
    }

    return true;
}

fn package_lookup(
    imports: *Imports,
    options: *const struct { from: []const u8, name: []const u8 },
    out: *[specifier_bytes_max]u8,
) ?[]const u8 {
    assert(options.name.len > 0);
    assert(options.from.len > 0);

    var climb: [package_climb_max * 3 + build_script.len]u8 = undefined;
    var manifest_path: [package_path_bytes_max]u8 = undefined;
    var length_previous: u32 = 0;
    var manifest: [manifest_bytes_max]u8 = undefined;

    for (0..package_climb_max) |depth| {
        const up_length: u32 = @intCast(depth * 3);

        for (0..depth) |step| @memcpy(climb[step * 3 ..][0..3], "../");
        @memcpy(climb[up_length..][0..build_script.len], build_script);

        const opening: Imports.Opening = .{
            .from = options.from,
            .specifier = climb[0 .. up_length + build_script.len],
        };

        const script = imports.path_resolve(&opening) orelse return null;
        const length = script.len + manifest_suffix.len;
        if (length > manifest_path.len) return null;

        if (length == length_previous) {
            if (std.mem.eql(u8, manifest_path[0..script.len], script)) return null;
        }

        @memcpy(manifest_path[0..script.len], script);
        @memcpy(manifest_path[script.len..length], manifest_suffix);
        length_previous = @intCast(length);

        imports.path_note(manifest_path[0..length]);

        const body = file_read(imports.io, manifest_path[0..length], &manifest) orelse continue;

        if (body.len == manifest.len) return null;

        const dependency = dependency_path(&.{ .manifest = body, .name = options.name }) orelse
            return null;

        return package_root(
            imports,
            &.{
                .buffer = &manifest,
                .dependency = dependency,
                .from = options.from,
                .name = options.name,
                .up = climb[0..up_length],
            },
            out,
        );
    }

    return null;
}

fn package_root(
    imports: *Imports,
    options: *const struct {
        buffer: *[manifest_bytes_max]u8,
        dependency: []const u8,
        from: []const u8,
        name: []const u8,
        up: []const u8,
    },
    out: *[specifier_bytes_max]u8,
) ?[]const u8 {
    assert(options.dependency.len > 0);
    assert(options.name.len > 0);

    const absolute = std.Io.Dir.path.isAbsolute(options.dependency);
    const up = if (absolute) "" else options.up;
    const base_length = up.len + options.dependency.len;
    if (base_length + 1 + build_script.len > out.len) return null;

    @memcpy(out[0..up.len], up);
    @memcpy(out[up.len..base_length], options.dependency);
    out[base_length] = '/';
    @memcpy(out[base_length + 1 ..][0..build_script.len], build_script);

    const opening: Imports.Opening = .{
        .from = options.from,
        .specifier = out[0 .. base_length + 1 + build_script.len],
    };

    const script_path = imports.path_resolve(&opening) orelse return null;

    imports.path_note(script_path);

    const body = file_read(imports.io, script_path, options.buffer) orelse return null;
    if (body.len == options.buffer.len) return null;

    const root = module_root(&.{ .name = options.name, .script = body }) orelse return null;
    if (!std.mem.endsWith(u8, root, ".zig")) return null;
    if (std.Io.Dir.path.isAbsolute(root)) return null;

    const length = base_length + 1 + root.len;
    if (length > out.len) return null;

    @memcpy(out[base_length + 1 ..][0..root.len], root);

    return out[0..length];
}

fn file_read(io: std.Io, path: []const u8, buffer: []u8) ?[]u8 {
    assert(path.len > 0);
    assert(buffer.len > 0);

    return std.Io.Dir.cwd().readFile(io, path, buffer) catch |err| switch (err) {
        error.BadPathName, error.FileNotFound, error.IsDir, error.NameTooLong => return null,
        error.AccessDenied, error.NotDir, error.PermissionDenied, error.SymLinkLoop => return null,
        else => |other| {
            std.log.scoped(.remote_domains).debug("cannot read {s}: {t}", .{ path, other });

            return null;
        },
    };
}

fn dependency_path(options: *const struct { manifest: []const u8, name: []const u8 }) ?[]const u8 {
    assert(options.name.len > 0);
    assert(options.manifest.len <= manifest_bytes_max);

    var window: [package_window_max]ScanToken = undefined;
    var seen: u32 = 0;
    var cursor: u32 = 0;
    var depth: u32 = 0;
    var section: ?u32 = null;
    var entry: ?u32 = null;
    var path: ?[]const u8 = null;
    var fetched = false;

    for (0..options.manifest.len + 1) |_| {
        const token = scan_token(options.manifest, cursor);
        if (token.kind == .end) return null;

        cursor = token.end;
        window_push(&window, &seen, &token);

        if (token_is(&token, .symbol, "{")) {
            const key = keyed_opening(&window, seen) orelse "";
            const key_dependencies = std.mem.eql(u8, key, "dependencies");
            const key_name = std.mem.eql(u8, key, options.name);
            const opens_section = section == null and depth == 1 and key_dependencies;
            const opens_entry = section == depth and entry == null and key_name;

            if (opens_section) section = depth + 1;
            if (opens_entry) entry = depth + 1;

            depth += 1;

            continue;
        }

        if (token_is(&token, .symbol, "}")) {
            if (depth == 0) return null;
            if (entry == depth) return if (fetched) null else path;
            if (section == depth) return null;

            depth -= 1;

            continue;
        }

        if (entry != depth) continue;
        if (seen < 4) continue;

        const previous = window[package_window_max - 2];
        const named = window[package_window_max - 3];

        if (token.kind == .identifier) {
            if (!token_is(&previous, .symbol, ".")) continue;
            if (scan.word_in(&.{ "hash", "url" }, token.text)) fetched = true;

            continue;
        }

        if (token.kind != .string) continue;
        if (!token_is(&previous, .symbol, "=")) continue;
        if (!token_is(&named, .identifier, "path")) continue;
        if (!token_is(&window[package_window_max - 4], .symbol, ".")) continue;
        if (std.mem.findScalar(u8, token.text, '\\') != null) return null;
        if (token.text.len == 0) return null;

        path = token.text;
    }

    return null;
}

fn module_root(options: *const struct { name: []const u8, script: []const u8 }) ?[]const u8 {
    assert(options.name.len > 0);
    assert(options.script.len <= manifest_bytes_max);

    var window: [package_window_max]ScanToken = undefined;
    var seen: u32 = 0;
    var cursor: u32 = 0;
    var call_depth: ?u32 = null;
    var depth: u32 = 0;

    for (0..options.script.len + 1) |_| {
        const token = scan_token(options.script, cursor);
        if (token.kind == .end) return null;

        cursor = token.end;
        window_push(&window, &seen, &token);

        if (token_is(&token, .symbol, "(")) {
            depth += 1;

            continue;
        }

        if (token_is(&token, .symbol, ")")) {
            if (depth == 0) return null;
            if (call_depth == depth) return null;

            depth -= 1;

            continue;
        }

        if (call_depth == null) {
            if (token.kind != .string) continue;
            if (!std.mem.eql(u8, token.text, options.name)) continue;
            if (seen < 3) continue;
            if (!token_is(&window[package_window_max - 2], .symbol, "(")) continue;
            if (!token_is(&window[package_window_max - 3], .identifier, "addModule")) continue;

            call_depth = depth;

            continue;
        }

        if (!token_is(&token, .identifier, "root_source_file")) continue;
        if (!token_is(&window[package_window_max - 2], .symbol, ".")) continue;

        return path_argument(options.script, cursor);
    }

    return null;
}

fn path_argument(script: []const u8, start: u32) ?[]const u8 {
    assert(start <= script.len);

    const expected = [_]struct { kind: ScanKind, text: ?[]const u8 }{
        .{ .kind = .symbol, .text = "=" },
        .{ .kind = .identifier, .text = null },
        .{ .kind = .symbol, .text = "." },
        .{ .kind = .identifier, .text = "path" },
        .{ .kind = .symbol, .text = "(" },
    };

    var cursor = start;

    for (expected) |shape| {
        const token = scan_token(script, cursor);
        if (token.kind != shape.kind) return null;

        if (shape.text) |text| {
            if (!std.mem.eql(u8, token.text, text)) return null;
        }

        cursor = token.end;
    }

    const argument = scan_token(script, cursor);

    if (argument.kind == .identifier) {
        if (argument.text.len == 0) return null;
        return script_string_constant(&.{ .name = argument.text, .script = script });
    }

    if (argument.kind != .string) return null;
    if (argument.text.len == 0) return null;
    if (std.mem.findScalar(u8, argument.text, '\\') != null) return null;
    return argument.text;
}

fn script_string_constant(
    options: *const struct { name: []const u8, script: []const u8 },
) ?[]const u8 {
    assert(options.name.len > 0);
    assert(options.script.len <= manifest_bytes_max);

    var cursor: u32 = 0;
    var depth: u32 = 0;
    var previous: ScanToken = .{ .end = 0, .kind = .end, .text = "" };

    for (0..options.script.len + 1) |_| {
        const token = scan_token(options.script, cursor);
        if (token.kind == .end) return null;

        cursor = token.end;

        if (token_is(&token, .symbol, "{")) {
            depth += 1;
            previous = token;

            continue;
        }

        if (token_is(&token, .symbol, "}")) {
            if (depth == 0) return null;

            depth -= 1;
            previous = token;

            continue;
        }

        if (depth != 0) {
            previous = token;

            continue;
        }

        if (token_is(&previous, .identifier, "const")) {
            if (token_is(&token, .identifier, options.name)) {
                if (assigned_string(options.script, cursor)) |value| return value;
            }
        }

        previous = token;
    }

    return null;
}

fn assigned_string(script: []const u8, start: u32) ?[]const u8 {
    assert(start <= script.len);

    var cursor = start;

    for (0..package_window_max + 4) |_| {
        const token = scan_token(script, cursor);
        if (token.kind == .end) return null;

        cursor = token.end;

        if (token_is(&token, .symbol, ";")) return null;
        if (!token_is(&token, .symbol, "=")) continue;

        const value = scan_token(script, cursor);
        if (value.kind != .string) return null;
        if (value.text.len == 0) return null;
        if (std.mem.findScalar(u8, value.text, '\\') != null) return null;
        return value.text;
    }

    return null;
}

fn keyed_opening(window: *const [package_window_max]ScanToken, seen: u32) ?[]const u8 {
    assert(seen > 0);

    if (seen < package_window_max) return null;
    if (!token_is(&window[package_window_max - 2], .symbol, ".")) return null;
    if (!token_is(&window[package_window_max - 3], .symbol, "=")) return null;
    if (window[package_window_max - 4].kind != .identifier) return null;
    if (!token_is(&window[package_window_max - 5], .symbol, ".")) return null;
    return window[package_window_max - 4].text;
}

fn window_push(window: *[package_window_max]ScanToken, seen: *u32, token: *const ScanToken) void {
    assert(token.kind != .end);

    std.mem.copyForwards(ScanToken, window[0 .. package_window_max - 1], window[1..]);
    window[package_window_max - 1] = token.*;
    seen.* +|= 1;
}

fn token_is(token: *const ScanToken, kind: ScanKind, text: []const u8) bool {
    assert(text.len > 0);

    if (token.kind != kind) return false;
    return std.mem.eql(u8, token.text, text);
}

fn scan_token(text: []const u8, start: u32) ScanToken {
    assert(start <= text.len);

    var cursor = start;

    for (0..text.len + 1) |_| {
        if (cursor >= text.len) return .{ .end = cursor, .kind = .end, .text = "" };

        if (std.ascii.isWhitespace(text[cursor])) {
            cursor += 1;

            continue;
        }

        if (!std.mem.startsWith(u8, text[cursor..], "//")) break;

        const newline = std.mem.findScalarPos(u8, text, cursor, '\n') orelse text.len;

        cursor = @intCast(newline);
    }

    if (cursor >= text.len) return .{ .end = cursor, .kind = .end, .text = "" };

    const byte = text[cursor];

    if (byte == '"') return quoted_token(text, .{ .open = cursor + 1, .start = cursor }, .string);

    if (byte == '@') {
        if (cursor + 1 < text.len) {
            if (text[cursor + 1] == '"') {
                return quoted_token(text, .{ .open = cursor + 2, .start = cursor }, .identifier);
            }
        }
    }

    if (scan.is_identifier_part(byte)) {
        var end = cursor;

        for (text[cursor..]) |part| {
            if (!scan.is_identifier_part(part)) break;

            end += 1;
        }

        return .{ .end = end, .kind = .identifier, .text = text[cursor..end] };
    }

    return .{ .end = cursor + 1, .kind = .symbol, .text = text[cursor .. cursor + 1] };
}

fn quoted_token(
    text: []const u8,
    options: struct { open: u32, start: u32 },
    kind: ScanKind,
) ScanToken {
    assert(options.start < options.open);
    assert(options.open <= text.len);

    var cursor = options.open;

    for (0..text.len) |_| {
        if (cursor >= text.len) break;

        const byte = text[cursor];
        if (byte == '\n') break;

        if (byte == '\\') {
            cursor += 2;

            continue;
        }

        if (byte == '"') {
            return .{ .end = cursor + 1, .kind = kind, .text = text[options.open..cursor] };
        }

        cursor += 1;
    }

    return .{
        .end = @intCast(@min(cursor, text.len)),
        .kind = .symbol,
        .text = text[options.start..options.open],
    };
}

pub fn call_argument_position(held: *const Held, call: View.Call, value: Span) ?u32 {
    assert(call.view.span().end() <= held.source.len);
    assert(value.end() <= held.source.len);

    var arguments = call.arguments();
    const total = arguments.remaining;

    for (0..total) |index| {
        const argument = arguments.next() orelse break;
        const span = argument.span();
        if (std.meta.eql(span, value)) return @intCast(index);
    }

    if (call.view != .zig) return null;
    if (call.view.zig.kind() != .builtin_call) return null;

    const name = call.name_token() orelse return null;
    if (!std.mem.eql(u8, held.front.tokens()[name].span().text(held.source), "@call")) return null;

    var argument_views = call.arguments();
    _ = argument_views.next() orelse return null;
    _ = argument_views.next() orelse return null;

    const raw_tuple = argument_views.next() orelse return null;
    const tuple = unwrap_zig_group(raw_tuple);
    if (tuple != .zig) return null;
    if (tuple.zig.kind() != .array_init_dot) return null;

    var fields = tuple.children();

    for (0..fields.remaining) |index| {
        const field = fields.next() orelse break;
        const span = field.span();
        if (std.meta.eql(span, value)) return @intCast(index);
    }

    return null;
}

pub fn builtin_call_target(held: *const Held, call: View.Call) ?[]const u8 {
    assert(call.view.span().end() <= held.source.len);
    assert(held.source.len <= std.math.maxInt(u32));

    var arguments = call.arguments();
    _ = arguments.next() orelse return null;

    const raw_target = arguments.next() orelse return null;
    const target = unwrap_zig_group(raw_target);
    const text = scan.trim_ascii(target.text(held.source));
    if (text.len == 0) return null;
    if (text[0] == '@') return null;
    return text;
}

fn unwrap_zig_group(initial: View) View {
    assert(initial.index() < initial.node_count());
    assert(initial.node_count() > 0);

    var current = initial;

    for (0..16) |_| {
        if (current != .zig) return current;
        if (current.zig.kind() != .grouped_expression) return current;

        current = current.child_first() orelse return current;
    }

    return current;
}
