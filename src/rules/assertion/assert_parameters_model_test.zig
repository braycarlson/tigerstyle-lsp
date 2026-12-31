const std = @import("std");
const assert = std.debug.assert;
const Imports = @import("../../linter.zig").Imports;
const assert_parameters = @import("assert_parameters.zig");
const testing = @import("../testing.zig");
const Span = @import("scylla").Span;
const asserting_prefix = "pub fn asserting_";
const written_bytes_max: u32 = 32 * 1024;
const message_bytes_max: u32 = 128;
const quiet_prefix = "pub fn quiet_";
const reported_prefix = "pub fn reported_";

const model_capacity: Imports.Capacity = .{
    .front = .{
        .diagnostic_count_max = 64,
        .event_count_max = 1 << 14,
        .node_count_max = 1 << 12,
        .semantic = null,
        .tag_count_max = 64,
        .token_count_max = 1 << 13,
    },
    .path_bytes_max = 512,
    .source_bytes_max = 1 << 14,
};

const Model = struct {
    files: []const File = &.{},
    source: []const u8,

    const File = struct {
        data: []const u8,
        name: []const u8,
    };
};

const Written = struct {
    bytes: [written_bytes_max]u8,
    length: u32,

    fn append(written: *Written, parts: []const []const u8) void {
        assert(parts.len > 0);
        assert(written.length <= written_bytes_max);

        for (parts) |part| {
            assert(part.len <= written_bytes_max - written.length);

            @memcpy(written.bytes[written.length..][0..part.len], part);

            written.length += @intCast(part.len);
        }
    }

    fn append_line(written: *Written, line: []const u8) void {
        assert(line.len <= std.math.maxInt(u32));
        assert(written.length > 0);

        if (std.mem.find(u8, line, " = @import(") != null) {
            written.append(&.{ line, "\n" });
        } else if (std.mem.startsWith(u8, line, "pub const ")) {
            const name = until(&.{ .end = " ", .text = line["pub const ".len..] });

            written.append(&.{ "pub const ", name, " = model.", name, ";\n" });
        } else if (is_forwarded(line)) {
            const name = until(&.{ .end = "(", .text = line["pub fn ".len..] });

            written.append(&.{ line, "\n    return model.", name, "(" });
            written.append_arguments(line);
            written.append(&.{");\n}\n"});
        } else {}
    }

    fn append_arguments(written: *Written, line: []const u8) void {
        assert(is_forwarded(line));
        assert(written.length > 0);

        const opened = std.mem.findScalar(u8, line, '(').?;
        var depth: u32 = 0;
        var start = opened + 1;

        for (line[opened..], opened..) |byte, index| {
            if (std.mem.findScalar(u8, "([", byte) != null) depth += 1;

            const ends = depth == 1 and (byte == ',' or byte == ')');

            if (ends) {
                const parameter = std.mem.trim(u8, line[start..index], " ");
                const bare = std.mem.cutPrefix(u8, parameter, "comptime ") orelse parameter;

                written.append(&.{ until(&.{ .end = ":", .text = bare }), ", " });

                start = index + 1;
            }

            if (std.mem.findScalar(u8, ")]", byte) != null) depth -= 1;
            if (depth == 0) return;
        }

        unreachable;
    }
};

fn until(options: *const struct { end: []const u8, text: []const u8 }) []const u8 {
    assert(options.text.len > 0);
    assert(options.end.len > 0);

    return options.text[0..std.mem.find(u8, options.text, options.end).?];
}

fn is_case(line: []const u8) bool {
    assert(line.len <= std.math.maxInt(u32));
    assert(asserting_prefix.len > 0);

    if (std.mem.startsWith(u8, line, asserting_prefix)) return true;
    return is_forwarded(line);
}

fn is_forwarded(line: []const u8) bool {
    assert(line.len <= std.math.maxInt(u32));
    assert(quiet_prefix.len < reported_prefix.len);

    if (std.mem.startsWith(u8, line, quiet_prefix)) return true;
    return std.mem.startsWith(u8, line, reported_prefix);
}

fn expect_model(model: *const Model) !void {
    assert(model.source.len > 0);
    assert(model.files.len <= std.math.maxInt(u32));

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    for (model.files) |file| {
        try temporary.dir.writeFile(io, .{ .sub_path = file.name, .data = file.data });
    }

    try temporary.dir.writeFile(io, .{ .sub_path = "model.zig", .data = model.source });

    var imports: Imports = undefined;

    try imports.init(gpa, io, &model_capacity);
    defer imports.deinit(gpa);

    var commented: Written = .{ .bytes = undefined, .length = 0 };
    var forwards: Written = .{ .bytes = undefined, .length = 0 };

    forwards.append(&.{"const model = @import(\"model.zig\");\n"});

    var lines = std.mem.splitScalar(u8, model.source, '\n');

    for (0..model.source.len + 1) |_| {
        const line = lines.next() orelse break;

        commented.append(&.{ line, "\n// written between two lines\n" });
        forwards.append_line(line);
    }

    try expect_cases(&imports, &.{ .directory = &temporary.sub_path, .source = model.source });

    try expect_cases(&imports, &.{
        .directory = &temporary.sub_path,
        .source = commented.bytes[0..commented.length],
    });

    try expect_cases(&imports, &.{
        .directory = &temporary.sub_path,
        .source = forwards.bytes[0..forwards.length],
    });
}

fn expect_cases(
    imports: *Imports,
    options: *const struct { directory: []const u8, source: []const u8 },
) !void {
    assert(options.source.len > 0);
    assert(options.directory.len > 0);

    const gpa = std.testing.allocator;

    const path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        options.directory,
        "linted.zig",
    });

    defer gpa.free(path);

    const imported: testing.Imported = .{ .imports = imports, .path = path };
    var findings = try testing.analyze_imported(assert_parameters, options.source, &imported);
    defer findings.deinit();

    try expect_verdicts(&findings, options.source);
}

fn expect_verdicts(findings: *const testing.Findings, source: []const u8) !void {
    assert(source.len > 0);
    assert(testing.limits.diagnostic_count_max > 0);

    var offset: u32 = 0;
    var wrong: u32 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');

    for (0..source.len + 1) |_| {
        const line = lines.next() orelse break;

        if (is_case(line)) {
            const span: Span = .{ .length = @intCast(line.len), .offset = offset };

            if (!try case_holds(findings, line, span)) {
                wrong += 1;
                std.debug.print("judged the other way: {s}\n", .{line});
            }
        }

        offset += @intCast(line.len + 1);
    }

    if (wrong == 0) return;

    findings.print();

    return error.TestUnexpectedVerdict;
}

fn case_holds(findings: *const testing.Findings, line: []const u8, span: Span) !bool {
    assert(is_case(line));
    assert(span.length == line.len);

    const names = if (std.mem.find(u8, line, "// ")) |at| line[at + "// ".len ..] else "";
    if (std.mem.startsWith(u8, line, reported_prefix)) assert(names.len > 0);

    var buffer: [message_bytes_max]u8 = undefined;

    const message = try std.mem.print(
        &buffer,
        "the function does not assert {s} at entry",
        .{names},
    );

    for (0..findings.count()) |index| {
        if (!span.contains(findings.span(@intCast(index)).offset)) continue;
        return std.mem.eql(u8, findings.message(@intCast(index)), message);
    }

    return names.len == 0;
}

test "arithmetic, casts, and ranges reach the verdict their operands decide" {
    try expect_model(&.{
        .source =
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\pub const Held = struct { n: u32 };
        \\pub const Mode = enum { a, b, c };
        \\pub const Kind = enum(u8) { a, b, _ };
        \\pub const Byte = u8;
        \\pub const Milliseconds = u32;
        \\pub const size: u32 = 4;
        \\pub const Thresholds = struct { first_max: u32, second_max: u32 };
        \\pub const Fe = struct {
        \\    limbs: [5]u64,
        \\
        \\    fn reduce(fe: *Fe) void {
        \\        assert(fe.limbs[0] < 5);
        \\        fe.limbs[0] -= 1;
        \\    }
        \\};
        \\
        \\pub fn quiet_print(line: u32) void {
        \\    std.debug.print("{d}\n", .{line});
        \\}
        \\pub fn quiet_print_named(line: u32) void {
        \\    std.debug.print("{[line]d}\n", .{ .line = line });
        \\}
        \\pub fn reported_print_sum(line: u32) void { // line
        \\    std.debug.print("{d}\n", .{line + 1});
        \\}
        \\pub fn quiet_shift(position: u5) u32 {
        \\    return @as(u32, 1) << position;
        \\}
        \\pub fn quiet_shift_field(value: u32, position: u5) u32 {
        \\    var result = value;
        \\    result = result << position;
        \\    return result;
        \\}
        \\pub fn reported_shift_u24(position: u5) u24 { // position
        \\    return @as(u24, 1) << position;
        \\}
        \\pub fn reported_add(x: u32) u32 { // x
        \\    return (x) + 1;
        \\}
        \\pub fn reported_divide(x: u32) u32 { // x
        \\    return 100 / (x);
        \\}
        \\pub fn reported_arm_store(held: *Held, wide: bool, x: u32) void { // x
        \\    held.n = if (wide) 100 / x else 0;
        \\}
        \\pub fn reported_if_paren(x: u32, wide: bool) u32 { // x
        \\    return if (wide) (x) + 1 else 0;
        \\}
        \\pub fn reported_if_divide(x: u32, wide: bool) u32 { // x
        \\    return if (wide) 100 / x else 0;
        \\}
        \\pub fn reported_else_add(x: u32, wide: bool) u32 { // x
        \\    return if (wide) 0 else x + 1;
        \\}
        \\pub fn reported_bound_multiply(x: u32, flag: bool) u32 { // x
        \\    const y = if (flag) 3 * x else 0;
        \\    return y;
        \\}
        \\pub fn reported_statement_divide(held: *Held, x: u32, wide: bool) void { // x
        \\    if (wide) held.n = 100 / x else held.n = 0;
        \\}
        \\pub fn reported_minus_else(x: u32, flag: bool) u32 { // x
        \\    return if (flag) x - 1 else 0;
        \\}
        \\pub fn quiet_if_value(x: u32, flag: bool) u32 {
        \\    return if (flag) x else 0;
        \\}
        \\pub fn quiet_nested_if(x: u32, a: bool, b: bool) u32 {
        \\    return if (a) (if (b) x else 1) else 0;
        \\}
        \\pub fn quiet_float(ratio: f64) f64 {
        \\    return ratio * 2;
        \\}
        \\pub fn asserting_fallback(table: []const ?[]const u8, index: u32) []const u8 {
        \\    assert(index < table.len);
        \\    return table[index] orelse "";
        \\}
        \\pub fn reported_orelse_add(value: ?u32, fallback: u32) u32 { // value, fallback
        \\    return (value orelse fallback) + 1;
        \\}
        \\pub fn quiet_orelse_compare(count: ?u32) bool {
        \\    return (count orelse 0) == 4;
        \\}
        \\pub fn small(count: u32) bool {
        \\    return count < 4;
        \\}
        \\pub fn quiet_orelse_call(count: ?u32) bool {
        \\    return small(count orelse 0);
        \\}
        \\pub fn quiet_orelse_print(count: ?u32) void {
        \\    std.debug.print("{d}\n", .{count orelse 0});
        \\}
        \\pub const Out = struct { x: u32 };
        \\pub fn quiet_orelse_record(x: ?u32) Out {
        \\    return .{ .x = x orelse 0 };
        \\}
        \\pub fn quiet_orelse_return(x: ?u32) ?Out {
        \\    return .{ .x = x orelse return null };
        \\}
        \\pub fn reported_orelse_unreachable(x: ?u32) u32 { // x
        \\    return x orelse unreachable;
        \\}
        \\pub fn reported_closed_orelse(value: ?Mode) Mode { // value
        \\    return value orelse unreachable;
        \\}
        \\pub fn reported_closed_forced(value: ?Mode) Mode { // value
        \\    return value.?;
        \\}
        \\pub fn quiet_closed_capture(value: ?Mode) Mode {
        \\    if (value) |held| return held;
        \\    return .a;
        \\}
        \\pub fn quiet_hex(byte: u8) ?u8 {
        \\    return switch (byte) {
        \\        '0'...'9' => byte - '0',
        \\        'a'...'f' => byte - 'a' + 10,
        \\        else => null,
        \\    };
        \\}
        \\pub fn quiet_guarded_minus(x: u32) u32 {
        \\    if (x == 0) return 0;
        \\    return x - 1;
        \\}
        \\pub fn quiet_guarded_plus(x: u32) u32 {
        \\    if (x >= 10) return 0;
        \\    return x + 1;
        \\}
        \\pub fn quiet_if_minus(x: u32) u32 {
        \\    return if (x > 5) x - 5 else 0;
        \\}
        \\pub fn reported_if_minus_wide(x: u32) u32 { // x
        \\    return if (x > 4) x - 6 else 0;
        \\}
        \\pub fn quiet_nested_guard(byte: u8) u8 {
        \\    if (byte >= 'A') {
        \\        if (byte <= 'Z') return byte + 32;
        \\    }
        \\    return byte;
        \\}
        \\pub fn reported_comptime_add(comptime a: i32, b: i32) i32 { // a, b
        \\    return (comptime a) + b;
        \\}
        \\pub fn reported_comptime_as(comptime a: i32, b: i32) i32 { // a, b
        \\    return @as(i32, (comptime a)) + b;
        \\}
        \\pub fn reported_comptime_trunc(comptime a: i32, b: i32) i32 { // a, b
        \\    return @divTrunc((comptime a), b);
        \\}
        \\pub fn reported_comptime_mod(comptime a: i32, b: i32) i32 { // a, b
        \\    return @mod(b, (comptime a));
        \\}
        \\pub fn reported_comptime_rem(comptime a: i32, b: i32) i32 { // a, b
        \\    return @rem(b, (comptime a));
        \\}
        \\pub fn quiet_tag(mode: Mode) []const u8 {
        \\    return @tagName(mode);
        \\}
        \\pub fn reported_tag(kind: Kind) []const u8 { // kind
        \\    return @tagName(kind);
        \\}
        \\pub fn quiet_clamp(x: u32) u32 {
        \\    return std.math.clamp(x, 1, 5);
        \\}
        \\pub fn quiet_clamp_cast(x: u32) u8 {
        \\    return @intCast(std.math.clamp(x, 1, 5));
        \\}
        \\pub fn reported_clamp_cast(x: u32) u8 { // x
        \\    return @intCast(std.math.clamp(x, 1, 500));
        \\}
        \\pub fn quiet_min_cast(x: u32) u8 {
        \\    return @intCast(@min(x, 5));
        \\}
        \\pub fn reported_byte_alias(x: Byte) u8 { // x
        \\    return x + 1;
        \\}
        \\pub fn quiet_byte_alias(x: Byte) u32 {
        \\    return @as(u32, x) + 1;
        \\}
        \\pub fn quiet_copied_field(held: *Held, pair: Thresholds) void {
        \\    const count = pair.first_max;
        \\    held.n = count;
        \\}
        \\pub fn quiet_copy_reduced(fe: Fe) bool {
        \\    var reduced = fe;
        \\    reduced.reduce();
        \\    return reduced.limbs[0] == 0;
        \\}
        \\pub fn quiet_copy_read(fe: Fe) bool {
        \\    const reduced = fe;
        \\    return reduced.limbs[0] == 0;
        \\}
        \\pub fn quiet_copy_field(pair: Thresholds, x: u32) bool {
        \\    const held = pair;
        \\    return x < held.first_max;
        \\}
        \\
        ,
    });
}

test "an assertion, a mask, or a resolved callee settles the value bound from it" {
    try expect_model(&.{
        .source =
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\const shift = 3;
        \\pub const Pair = struct { byte: u8, held: u8 };
        \\pub const Count = struct { count: u32, other: u32 };
        \\pub const Lexer = struct { source: []const u8, position: u32 };
        \\pub const Element = struct {
        \\    hash: u64,
        \\    pub fn is_named(element: *const Element, hash: u64) bool {
        \\        return element.hash == hash;
        \\    }
        \\    pub fn asserting_named(element: *const Element, hash: u64) bool {
        \\        assert(hash > 1);
        \\        return element.hash == 1;
        \\    }
        \\};
        \\pub const Build = struct { elements: [8]Element, count: u32 };
        \\pub fn SeparatorType(comptime wide: bool) type {
        \\    return struct {
        \\        pub fn is_separator(byte: u8) bool {
        \\            return byte == '/' or wide;
        \\        }
        \\        pub fn asserting_separator(byte: u8) bool {
        \\            assert(byte > 1);
        \\            return wide;
        \\        }
        \\    };
        \\}
        \\pub fn quiet_shift_by_name(table: *const [32]u8, byte: u8) u8 {
        \\    return table[byte >> shift];
        \\}
        \\pub fn quiet_shift_bound(table: *const [32]u8, byte: u8) u8 {
        \\    const slot = byte >> shift;
        \\    assert(slot < 32);
        \\    return table[slot];
        \\}
        \\pub fn reported_wrapped_index(table: *const [32]u8, byte: u8) u8 { // byte
        \\    const slot = byte +% 1;
        \\    return table[slot];
        \\}
        \\pub fn quiet_wrapped_index_asserted(table: *const [32]u8, byte: u8) u8 {
        \\    const slot = byte +% 1;
        \\    assert(slot < 32);
        \\    return table[slot];
        \\}
        \\pub fn quiet_wrapped_cast_asserted(byte: u8) u4 {
        \\    const slot = byte +% 1;
        \\    assert(slot < 16);
        \\    return @intCast(slot);
        \\}
        \\pub fn quiet_copy_asserted(table: *const [32]u8, byte: u8) u8 {
        \\    const slot = byte;
        \\    assert(slot < 32);
        \\    return table[slot];
        \\}
        \\pub fn reported_copy_read_first(table: *const [32]u8, byte: u8) u8 { // byte
        \\    const slot = byte;
        \\    const held = table[slot];
        \\    assert(slot < 32);
        \\    return held;
        \\}
        \\pub fn quiet_digit(byte: u8) ?u8 {
        \\    const digit: ?u8 = switch (byte) {
        \\        '0'...'9' => byte - '0',
        \\        else => null,
        \\    };
        \\    if (digit) |value| assert(value < 10);
        \\    return digit;
        \\}
        \\pub fn reported_digit_raised(byte: u8) ?u8 { // byte
        \\    const digit: ?u8 = switch (byte) {
        \\        '0'...'9' => byte - '0',
        \\        else => null,
        \\    };
        \\    if (digit) |value| return value + 250;
        \\    return digit;
        \\}
        \\fn mixed(key: u64) u64 {
        \\    var hash = key;
        \\    hash ^= hash >> 33;
        \\    assert((hash == 0) == (key == 0));
        \\    return hash;
        \\}
        \\pub fn quiet_mixed(key: u64) u64 {
        \\    return mixed(key) & 7;
        \\}
        \\fn byte_at(lexer: *const Lexer, position: u32) ?u8 {
        \\    assert(lexer.position <= lexer.source.len);
        \\    if (position >= lexer.source.len) return null;
        \\    return lexer.source[position];
        \\}
        \\pub fn quiet_field_namesake(lexer: *const Lexer, position: u32) bool {
        \\    const byte = byte_at(lexer, position) orelse return false;
        \\    return byte == '/';
        \\}
        \\pub fn quiet_caught_switch(raw: i64) ?u32 {
        \\    const adjusted = if (raw < 0)
        \\        std.math.add(i64, raw, 8) catch |err| switch (err) {
        \\            error.Overflow => return null,
        \\        }
        \\    else
        \\        raw;
        \\    if (adjusted < 0) return null;
        \\    if (adjusted >= 8) return null;
        \\    return @intCast(adjusted);
        \\}
        \\fn same_byte(pair: Pair) bool {
        \\    return pair.byte == pair.held;
        \\}
        \\pub fn quiet_passed_record(byte: u8, held: u8) bool {
        \\    return same_byte(.{ .byte = byte, .held = held });
        \\}
        \\fn checked_count(pair: Count) u32 {
        \\    assert(pair.count > 0);
        \\    return 1;
        \\}
        \\pub fn reported_passed_record(count: u32) u32 { // count
        \\    return checked_count(.{ .count = count, .other = 0 });
        \\}
        \\pub fn reported_unresolved_record(count: u32) bool { // count
        \\    return outside.take(.{ .count = count, .other = 0 });
        \\}
        \\const outside = @import("outside");
        \\pub fn quiet_applied_type(byte: u8) bool {
        \\    const inner = SeparatorType(true);
        \\    return inner.is_separator(byte);
        \\}
        \\pub fn reported_applied_type(byte: u8) bool { // byte
        \\    const inner = SeparatorType(true);
        \\    return inner.asserting_separator(byte);
        \\}
        \\pub fn quiet_applied_directly(byte: u8) bool {
        \\    return SeparatorType(true).is_separator(byte);
        \\}
        \\pub fn reported_applied_directly(byte: u8) bool { // byte
        \\    return SeparatorType(true).asserting_separator(byte);
        \\}
        \\pub fn GlobType(comptime wide: bool) type {
        \\    const inner = SeparatorType(wide);
        \\    return struct {
        \\        pub fn quiet_enclosing_type(byte: u8) bool {
        \\            return inner.is_separator(byte);
        \\        }
        \\        pub fn reported_enclosing_type(byte: u8) bool { // byte
        \\            return inner.asserting_separator(byte);
        \\        }
        \\    };
        \\}
        \\pub fn quiet_sliced_capture(build: *const Build, hash: u64) bool {
        \\    for (build.elements[0..build.count]) |*element| {
        \\        if (element.is_named(hash)) return true;
        \\    }
        \\    return false;
        \\}
        \\pub fn reported_sliced_capture(build: *const Build, hash: u64) bool { // hash
        \\    for (build.elements[0..build.count]) |*element| {
        \\        if (element.asserting_named(hash)) return true;
        \\    }
        \\    return false;
        \\}
        \\pub const Sought = struct { target: u64 };
        \\pub const Kind = enum { near, far };
        \\pub fn asserting_kind(comptime name: []const u8) Kind {
        \\    assert(name.len > 0);
        \\    return @field(Kind, name);
        \\}
        \\pub fn quiet_type_field(target: u64) Sought {
        \\    return .{ .target = target };
        \\}
        \\fn between(first: u8, words: []const u8, last: u8) u32 {
        \\    assert(words.len > 0);
        \\    return @as(u32, first) | last;
        \\}
        \\fn between_any(first: u8, words: []const u8, last: u8) usize {
        \\    return words.len | first | last;
        \\}
        \\pub fn reported_middle_argument(words: []const u8) Count { // words
        \\    return .{ .count = between(1, words, 2), .other = 0 };
        \\}
        \\pub fn reported_middle_element(words: []const u8) [2]u32 { // words
        \\    return [_]u32{ 1, between(1, words, 2) };
        \\}
        \\pub fn quiet_middle_element(words: []const u8) [2]usize {
        \\    return [_]usize{ 1, between_any(1, words, 2) };
        \\}
        \\pub fn quiet_middle_stored(words: []const u8) [3][]const u8 {
        \\    return .{ "", words, "" };
        \\}
        \\pub fn reported_cast_twice(x: i64) i32 { // x
        \\    return @intCast(@as(i64, @intCast(x)) - 5);
        \\}
        \\pub fn reported_cast_bound(x: i64) i32 { // x
        \\    const low = @as(i64, @intCast(x)) - 5;
        \\    return @intCast(low);
        \\}
        \\pub fn reported_magnitude_added(x: u32) i32 { // x
        \\    return @intCast(@abs(x) + 5);
        \\}
        \\pub fn quiet_cast_masked(x: i64) i32 {
        \\    const low = @as(i64, @intCast(x)) & 0xff;
        \\    return @intCast(low);
        \\}
        \\pub fn quiet_cast_high_half(a: u32, b: u32) u32 {
        \\    return @intCast(@as(u64, @intCast(a)) * @as(u64, @intCast(b)) >> 32);
        \\}
        \\pub fn quiet_sign(x: i64) i64 {
        \\    return std.math.sign(x);
        \\}
        \\pub fn quiet_padding(x: u32) u2 {
        \\    return @intCast((4 -% x) % 4);
        \\}
        \\pub fn reported_padding_index(table: *const [4]u8, x: u32) u8 { // x
        \\    return table[(4 -% x) % 4];
        \\}
        \\
        ,
    });
}

test "guards, assertions, and unreachable prongs decide what the entry window owes" {
    try expect_model(&.{
        .source =
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\pub const limit: u32 = 100;
        \\pub const Clock = struct { frames: []const u64 };
        \\pub const Index = u32;
        \\pub const Buffer = struct { bytes: []const u8, count: usize };
        \\
        \\pub fn ready() bool {
        \\    return true;
        \\}
        \\pub fn asserting_implied(wide: bool, x: u32) u32 {
        \\    if (wide) assert(x > 0);
        \\    return 100 / x;
        \\}
        \\pub fn asserting_implied_call(x: u32) u32 {
        \\    if (ready()) assert(x > 0);
        \\    return 100 / x;
        \\}
        \\pub fn asserting_implied_block(x: u32) u32 {
        \\    if (ready()) {
        \\        assert(x > 0);
        \\    }
        \\    return 100 / x;
        \\}
        \\pub fn reported_guard_minus(bytes: []const u8, cursor: usize) ?u8 { // bytes, cursor
        \\    if (bytes.len - cursor < 2) return null;
        \\    return bytes[cursor];
        \\}
        \\pub fn reported_minus_unreachable(bytes: []const u8, cursor: usize) u8 { // bytes, cursor
        \\    if (bytes.len - cursor < 2) unreachable;
        \\    return bytes[cursor];
        \\}
        \\pub fn reported_minus_panic(bytes: []const u8, cursor: usize) u8 { // bytes, cursor
        \\    if (bytes.len - cursor < 2) @panic("short");
        \\    return bytes[cursor];
        \\}
        \\pub fn asserting_guard_unreachable(bytes: []const u8, cursor: usize) u8 {
        \\    if (cursor >= bytes.len) unreachable;
        \\    return bytes[cursor];
        \\}
        \\pub fn reported_fallthrough(x: u32) u32 { // x
        \\    switch (x) {
        \\        3 => return 1,
        \\        4 => return 2,
        \\        else => {},
        \\    }
        \\    unreachable;
        \\}
        \\pub fn quiet_fallthrough_total(x: u32) u32 {
        \\    switch (x) {
        \\        3 => return 1,
        \\        else => return 2,
        \\    }
        \\}
        \\pub fn reported_if_unreachable(x: u32) u32 { // x
        \\    if (x == 3) return 1;
        \\    unreachable;
        \\}
        \\pub fn reported_else_unreachable(x: ?u32) u32 { // x
        \\    return if (x) |n| n else unreachable;
        \\}
        \\pub fn reported_search(xs: []const u32, wanted: u32) u32 { // xs, wanted
        \\    for (xs) |x| if (x == wanted) return 1;
        \\    unreachable;
        \\}
        \\pub fn reported_tautology(clock: *const Clock, index: u32) u64 { // index
        \\    assert(index <= std.math.maxInt(u32));
        \\    return clock.frames[index];
        \\}
        \\pub fn reported_tautology_typeof(clock: *const Clock, index: u32) u64 { // index
        \\    assert(index <= std.math.maxInt(@TypeOf(index)));
        \\    return clock.frames[index];
        \\}
        \\pub fn reported_tautology_alias(clock: *const Clock, index: Index) u64 { // index
        \\    assert(index <= std.math.maxInt(Index));
        \\    return clock.frames[index];
        \\}
        \\pub fn reported_tautology_over(clock: *const Clock, index: u32) u64 { // index
        \\    assert(index < std.math.maxInt(u32) + 1);
        \\    return clock.frames[index];
        \\}
        \\pub fn asserting_maximum_below(clock: *const Clock, index: u32) u64 {
        \\    assert(index < std.math.maxInt(u32));
        \\    return clock.frames[index];
        \\}
        \\pub fn asserting_maximum_narrow(clock: *const Clock, index: u32) u64 {
        \\    assert(index <= std.math.maxInt(u8));
        \\    return clock.frames[index];
        \\}
        \\pub fn quiet_comment_guard(count: u32) !u32 {
        \\    if (count > 4) { // too many
        \\        // so many
        \\        return error.TooMany; // stop
        \\    }
        \\    return count + 1;
        \\}
        \\pub fn quiet_comment_line(count: u32) !u32 {
        \\    if (count > 4) // Too many.
        \\        return error.TooMany;
        \\    return count + 1;
        \\}
        \\pub const Mods = packed struct { alt: bool, shift: bool };
        \\pub fn quiet_comment_arm(flag: bool, mods: Mods) bool {
        \\    return if (flag) mods.alt // alt
        \\    else // otherwise
        \\    mods.shift;
        \\}
        \\pub const Record = struct { n: u32 };
        \\pub fn quiet_comment_field(n: u32) Record {
        \\    return .{
        \\        // the count
        \\        .n = // here
        \\        n, // there
        \\    };
        \\}
        \\pub fn quiet_late_computed(a: i32, b: i32) i32 {
        \\    const sum = a +% b;
        \\    if (((sum ^ a) & (sum ^ b)) < 0) @panic("overflow");
        \\    return sum;
        \\}
        \\pub fn quiet_late_computed_unreachable(a: i32, b: i32) i32 {
        \\    const sum = a +% b;
        \\    if (((sum ^ a) & (sum ^ b)) < 0) unreachable;
        \\    return sum;
        \\}
        \\pub fn quiet_late_wrapped(value: u32) u32 {
        \\    const result = value *% 3;
        \\    if (result < value) @panic("wrapped");
        \\    return result;
        \\}
        \\pub fn quiet_late_std_panic(value: u32) u32 {
        \\    const result = value *% 3;
        \\    if (result < value) std.debug.panic("wrapped {d}", .{result});
        \\    return result;
        \\}
        \\pub fn reported_late_panic(value: u32) u32 { // value
        \\    const result = value *% 3;
        \\    if (value > 9) @panic("wide");
        \\    return result;
        \\}
        \\pub const Mode = enum { a, b, c };
        \\pub fn quiet_closed_switch(mode: Mode) u32 {
        \\    return switch (mode) {
        \\        .a => 1,
        \\        .b => 2,
        \\        .c => unreachable,
        \\    };
        \\}
        \\pub fn quiet_closed_if(mode: Mode) u32 {
        \\    if (mode == .a) return 1;
        \\    unreachable;
        \\}
        \\pub fn quiet_closed_bool(flag: bool) u32 {
        \\    if (flag) return 1;
        \\    unreachable;
        \\}
        \\pub fn reported_open_switch(mode: u8) u32 { // mode
        \\    return switch (mode) {
        \\        0 => 1,
        \\        1 => 2,
        \\        else => unreachable,
        \\    };
        \\}
        \\pub const prefix = "tool: ";
        \\pub fn quiet_format_joined(comptime format: []const u8, arguments: anytype) void {
        \\    std.debug.print("error: " ++ format ++ "\n", arguments);
        \\}
        \\pub fn quiet_format_constant(comptime format: []const u8, arguments: anytype) void {
        \\    std.debug.print(prefix ++ format ++ "\n", arguments);
        \\}
        \\pub fn quiet_format_tuple(path: []const u8, arguments: anytype) void {
        \\    std.debug.print("{s}: {d}\n", .{path} ++ arguments);
        \\}
        \\
        ,
    });
}

test "a value spread over lines keeps its verdict when a comment splits it" {
    try expect_model(&.{
        .source =
        \\const std = @import("std");
        \\pub const Mods = packed struct { alt: bool, shift: bool };
        \\pub const Table = struct {
        \\    found: ?u32,
        \\    first: u32,
        \\};
        \\pub fn quiet_orelse_lines(table: *const Table, fallback: u32) u32 {
        \\    return table.found orelse
        \\        fallback;
        \\}
        \\pub fn reported_orelse_lines(found: ?u32, fallback: u32) u32 { // found, fallback
        \\    return 100 / (found orelse
        \\        fallback);
        \\}
        \\pub fn quiet_arm_lines(mods: Mods, flag: bool) bool {
        \\    return if (flag)
        \\        mods.alt
        \\    else
        \\        mods.shift;
        \\}
        \\pub fn quiet_store_lines(out: *Table, first: u32) void {
        \\    out.* = .{
        \\        .found = null,
        \\        .first = first,
        \\    };
        \\}
        \\pub fn reported_index_lines(words: []const u32, at: usize) u32 { // words, at
        \\    return words[
        \\        at
        \\    ];
        \\}
        \\pub fn quiet_call_lines(left: []const u8, right: []const u8) bool {
        \\    return std.mem.eql(
        \\        u8,
        \\        left,
        \\        right,
        \\    );
        \\}
        \\pub fn reported_sum_lines(left: u32, right: u32) u32 { // left, right
        \\    return left +
        \\        right;
        \\}
        \\pub fn quiet_wrapped_lines(left: u32, right: u32) u32 {
        \\    return left +%
        \\        right;
        \\}
        \\const Kind = enum { left, right };
        \\const Event = struct { button: ?Kind, words: []const u8 };
        \\pub fn quiet_and_lines(event: Event) bool {
        \\    return event.button != null and
        \\        event.button.? == .left;
        \\}
        \\pub fn quiet_if_lines(value: ?u32) u32 {
        \\    if (value == null or
        \\        value.? == 3) return 0;
        \\    return value.?;
        \\}
        \\pub fn reported_or_lines(value: ?u32) bool { // value
        \\    return value != null or
        \\        value.? == 3;
        \\}
        \\pub fn quiet_length_lines(words: []const u8) u8 {
        \\    if (words.len <
        \\        4) return 0;
        \\    return words[3];
        \\}
        \\pub fn reported_length_lines(words: []const u8) u8 { // words
        \\    if (words.len <
        \\        2) return 0;
        \\    return words[3];
        \\}
        \\pub fn quiet_quoted(value: ?u32, text: []const u8) u32 {
        \\    if (value != null and !same(text, "or (")) return value.?;
        \\    return 0;
        \\}
        \\fn same(left: []const u8, right: []const u8) bool {
        \\    return left.len == right.len;
        \\}
        \\pub fn quiet_or_return(value: ?u32) bool {
        \\    return value == null or value.? == 3;
        \\}
        \\pub fn quiet_or_chain(value: ?u32, wide: bool) bool {
        \\    return wide or value == null or value.? == 3;
        \\}
        \\pub fn quiet_or_and(value: ?u32, wide: bool) bool {
        \\    return value == null or wide and value.? == 3;
        \\}
        \\pub fn reported_and_or(value: ?u32, wide: bool) bool { // value
        \\    return wide and value == null or value.? == 3;
        \\}
        \\pub fn reported_held_or(value: ?u32, wide: bool) bool { // value
        \\    return value != null and wide or value.? == 3;
        \\}
        \\pub fn quiet_or_and_held(value: ?u32, wide: bool) bool {
        \\    return wide or value != null and value.? == 3;
        \\}
        \\pub fn reported_null_and(value: ?u32) bool { // value
        \\    return value == null and value.? == 3;
        \\}
        \\
        ,
    });
}

test "a forced optional refuses while a handled one accepts" {
    try expect_model(&.{
        .source =
        \\const std = @import("std");
        \\const outside = @import("outside");
        \\pub const Mode = enum { a, b, c };
        \\pub const Flags = struct { mode: ?Mode, wide: ?bool };
        \\pub fn reported_mode_forced(value: ?Mode) Mode { // value
        \\    return value.?;
        \\}
        \\pub fn reported_mode_passed(value: ?Mode) Mode { // value
        \\    return reported_mode_forced(value);
        \\}
        \\pub fn reported_mode_later(value: ?Mode) Mode { // value
        \\    _ = quiet_mode_capture(value);
        \\    return reported_mode_forced(value);
        \\}
        \\pub fn quiet_mode_capture(value: ?Mode) Mode {
        \\    if (value) |mode| return mode;
        \\    return .a;
        \\}
        \\pub fn quiet_mode_passed(value: ?Mode) Mode {
        \\    return quiet_mode_capture(value);
        \\}
        \\pub fn quiet_mode_checked(value: ?Mode) Mode {
        \\    if (value == null) return .a;
        \\    return value.?;
        \\}
        \\pub fn quiet_mode_unresolved(value: ?Mode) void {
        \\    outside.take(value);
        \\}
        \\pub fn reported_field_forced(flags: Flags) Mode { // flags
        \\    return reported_mode_forced(flags.mode);
        \\}
        \\pub fn quiet_field_passed(flags: Flags) Mode {
        \\    return quiet_mode_capture(flags.mode);
        \\}
        \\pub fn quiet_field_unresolved(flags: Flags) void {
        \\    outside.take(flags.mode);
        \\    outside.take(flags.wide);
        \\}
        \\pub fn reported_level_forced(value: ?std.log.Level) std.log.Level { // value
        \\    return value.?;
        \\}
        \\pub fn reported_level_passed(value: ?std.log.Level) std.log.Level { // value
        \\    return reported_level_forced(value);
        \\}
        \\pub fn quiet_level_compared(value: ?std.log.Level) bool {
        \\    return value == null;
        \\}
        \\pub fn quiet_flag(value: ?bool) bool {
        \\    return value orelse false;
        \\}
        \\pub fn reported_pointer(value: ?*u32) *u32 { // value
        \\    return value.?;
        \\}
        \\pub fn quiet_mode_repeated(value: ?Mode, again: bool) Mode {
        \\    if (again) return quiet_mode_repeated(value, false);
        \\    if (value) |mode| return mode;
        \\    return quiet_mode_repeated(value, true);
        \\}
        \\
        ,
    });
}

test "a record field passes its readers' limits to the value stored in it" {
    try expect_model(&.{
        .source =
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\const outside = @import("outside");
        \\
        \\pub const CodeSet = struct {
        \\    bits: u128,
        \\    fn empty(set: CodeSet) bool {
        \\        return set.bits == 0;
        \\    }
        \\    fn count(set: CodeSet) u32 {
        \\        return @popCount(set.bits);
        \\    }
        \\};
        \\pub fn quiet_of_bits(bits: u128) CodeSet {
        \\    return .{ .bits = bits };
        \\}
        \\pub fn quiet_set_bits(set: *CodeSet, bits: u128) void {
        \\    set.bits = bits;
        \\}
        \\pub fn quiet_set_all(set: *CodeSet, bits: u128) void {
        \\    set.* = .{ .bits = bits };
        \\}
        \\pub fn quiet_typed(bits: u128) CodeSet {
        \\    return CodeSet{ .bits = bits };
        \\}
        \\
        \\pub const Commented = struct {
        \\    n: u32,
        \\    fn zero(held: Commented) bool {
        \\        return held
        \\            // a comment
        \\            .n == 0;
        \\    }
        \\};
        \\pub fn quiet_commented(n: u32) Commented {
        \\    return .{ .n = n };
        \\}
        \\
        \\pub const Count = struct {
        \\    count: u32,
        \\    fn divided(held: Count) u32 {
        \\        assert(held.count > 0);
        \\        return 100 / held.count;
        \\    }
        \\};
        \\pub const Other = struct { count: u32 };
        \\pub fn quiet_other_count(other: *Other, count: u32) void {
        \\    other.count = count;
        \\}
        \\pub fn reported_count(held: *Count, count: u32) void { // count
        \\    held.count = count;
        \\}
        \\pub fn reported_count_returned(count: u32) Count { // count
        \\    return .{ .count = count };
        \\}
        \\
        \\pub const Key = struct { hash: u64 };
        \\pub fn quiet_key(hash: u64) Key {
        \\    return .{ .hash = hash };
        \\}
        \\
        \\pub const Set = struct { bits: u64 };
        \\pub fn quiet_copy(set: Set) Set {
        \\    return .{ .bits = set.bits };
        \\}
        \\pub const Ref = struct { x: u16 };
        \\pub fn quiet_copy_through(out: *u16, ref: Ref) void {
        \\    out.* = ref.x;
        \\}
        \\
        \\pub const Pin = struct {
        \\    y: u32,
        \\    fn row(pin: Pin) u32 {
        \\        return pin.y & 7;
        \\    }
        \\};
        \\pub const Range = struct {
        \\    start: Pin,
        \\    pub fn quiet_method_field(self: Range) u32 {
        \\        return self.start.row();
        \\    }
        \\};
        \\
        \\pub const Wide = struct { wide: u32, signed: i32, narrow: u8 };
        \\pub fn quiet_paren_store(out: *Wide, x: u32) void {
        \\    out.wide = (x);
        \\}
        \\pub fn quiet_bitcast_store(out: *Wide, x: u32) void {
        \\    out.signed = @bitCast(x);
        \\}
        \\pub fn quiet_as_store(x: u32) Set {
        \\    return .{ .bits = @as(u64, x) };
        \\}
        \\pub fn quiet_truncate_store(x: u32) u8 {
        \\    var held: u8 = 0;
        \\    held = @truncate(x);
        \\    return held;
        \\}
        \\pub fn quiet_truncate_element(bytes: *[4]u8, x: u32) void {
        \\    bytes[0] = @truncate(x);
        \\}
        \\
        \\pub const Flags = struct { tls: bool, count: u32 };
        \\pub fn quiet_flag(flags: Flags) u32 {
        \\    if (flags.tls) return 1;
        \\    return 2;
        \\}
        \\pub fn quiet_flag_not(flags: Flags) u32 {
        \\    if (!flags.tls) return 1;
        \\    return 2;
        \\}
        \\pub fn quiet_flag_bound(flags: Flags) u32 {
        \\    const tls = flags.tls;
        \\    if (tls) return 1;
        \\    return 2;
        \\}
        \\pub fn quiet_flag_passed(flags: Flags) void {
        \\    outside.take(flags.tls);
        \\}
        \\pub const Mode = enum { a, b };
        \\pub const Options = struct { mode: ?Mode, depth: u32 };
        \\pub fn quiet_optional_mode(options: Options) void {
        \\    outside.take(options.mode);
        \\}
        \\pub fn reported_count_passed(flags: Flags) void { // flags
        \\    outside.take(flags.count);
        \\}
        \\
        \\pub const Outer = struct {
        \\    pub const It = struct {
        \\        words: []const u32,
        \\        offset: usize = 0,
        \\        pub fn step(self: *It) void {
        \\            assert(self.offset < self.words.len);
        \\            self.offset += 1;
        \\        }
        \\        pub fn init(words: []const u32, start: usize) It {
        \\            return .{ .words = words, .offset = start };
        \\        }
        \\        pub fn swapped(start: usize, words: []const u32) It {
        \\            return .{ .words = words, .offset = start };
        \\        }
        \\    };
        \\    pub fn quiet_this(words: []const u32) It {
        \\        return @This().It.init(words, 0);
        \\    }
        \\};
        \\pub fn quiet_wrap(words: []const u32) Outer.It {
        \\    return Outer.It.init(words, 0);
        \\}
        \\pub fn reported_wrap_swapped(n: usize) Outer.It { // n
        \\    return Outer.It.swapped(n, &.{});
        \\}
        \\pub const Node = union(enum) { index: u32, target: u32 };
        \\pub const Handle = struct {
        \\    raw: u32,
        \\    fn unwrap(handle: Handle) Node {
        \\        return if (handle.raw > 9) .{ .index = handle.raw } else .{ .target = 0 };
        \\    }
        \\};
        \\pub fn reported_forced_union(handle: Handle) u32 { // handle
        \\    return handle.unwrap().index;
        \\}
        \\
        ,
    });
}

test "copies, derived values, callees, and blocks keep the limits of their source" {
    try expect_model(&.{
        .source =
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\const outside = @import("outside");
        \\pub const Mode = enum { a, b, c };
        \\pub const Pair = struct { count: u32, narrow: u8 };
        \\pub const Fe = struct {
        \\    limbs: [5]u64,
        \\};
        \\pub const Failure = error{ Early, Late };
        \\pub const table = [_]u8{ 1, 2, 3 };
        \\pub var held: Pair = undefined;
        \\pub var wide_held: u64 = 0;
        \\pub fn halted(value: u32) u32 {
        \\    if (value >= 4) @panic("wide");
        \\    return value;
        \\}
        \\pub fn refused(value: u32) u32 {
        \\    if (value >= 4) return 0;
        \\    return value;
        \\}
        \\pub fn asserted(value: u32) void {
        \\    assert(value > 3);
        \\}
        \\pub fn reported_halted(value: u32) u32 { // value
        \\    return halted(value);
        \\}
        \\pub fn quiet_refused(value: u32) u32 {
        \\    return refused(value);
        \\}
        \\pub fn quiet_block(fe: Fe) Fe {
        \\    return blk: {
        \\        var copy = fe;
        \\        copy.limbs[0] = 0;
        \\        break :blk copy;
        \\    };
        \\}
        \\pub fn reported_block(fe: Fe) u64 { // fe
        \\    const copy = blk: {
        \\        break :blk fe;
        \\    };
        \\    return copy.limbs[0] + 1;
        \\}
        \\pub fn reported_caught(value: Failure!u32) u32 { // value
        \\    return value catch unreachable;
        \\}
        \\pub fn quiet_caught(value: Failure!u32) u32 {
        \\    return value catch 0;
        \\}
        \\pub fn reported_derived_cast(value: i32) i32 { // value
        \\    return @intCast(@abs(value));
        \\}
        \\pub fn quiet_derived_cast(value: i32) u32 {
        \\    return @intCast(@abs(value));
        \\}
        \\pub fn reported_derived_index(value: u32) u8 { // value
        \\    return table[value +% 1];
        \\}
        \\pub fn quiet_derived_index(value: u32) u8 {
        \\    return table[value & 1];
        \\}
        \\pub fn reported_derived_call(value: u32) void { // value
        \\    asserted(value ^ 7);
        \\}
        \\pub fn quiet_derived_call(value: u32) u32 {
        \\    return refused(value ^ 7);
        \\}
        \\pub fn reported_derived_enum(value: u8) Mode { // value
        \\    return @fromBackingInt(@intCast(value +% 1));
        \\}
        \\pub fn quiet_typed_wide(value: u32) u64 {
        \\    const wide: u64 = value;
        \\    return wide + 1;
        \\}
        \\pub fn reported_typed_same(value: u32) u32 { // value
        \\    const same: u32 = value;
        \\    return same + 1;
        \\}
        \\pub fn quiet_typed_half(value: u32) u32 {
        \\    const half: u32 = value / 2;
        \\    return half + 1;
        \\}
        \\pub fn reported_typed_half_cast(value: u32) u8 { // value
        \\    const half: u32 = value / 2;
        \\    return @intCast(half);
        \\}
        \\pub fn quiet_untyped_half(value: u32) u32 {
        \\    const half = value / 2;
        \\    return half + 1;
        \\}
        \\pub fn reported_reassigned(value: u32) u32 { // value
        \\    var half: u32 = value / 2;
        \\    half += value;
        \\    return half + 1;
        \\}
        \\pub fn quiet_chain(value: u32) u32 {
        \\    if (value == 0) {
        \\        return 1;
        \\    } else if (value > 10) {
        \\        return 2;
        \\    } else {
        \\        return value - 1;
        \\    }
        \\}
        \\pub fn reported_chain_open(value: u32) u32 { // value
        \\    if (value == 0) {
        \\        return 1;
        \\    } else if (value > 10) {
        \\        return 2;
        \\    }
        \\    return 100 / (value - 5);
        \\}
        \\pub fn quiet_float_sum(ratio: f32, other: f32) f32 {
        \\    const sum = ratio + other;
        \\    return sum * sum;
        \\}
        \\pub fn reported_float_cast(ratio: f32) u32 { // ratio
        \\    return @intFromFloat(ratio);
        \\}
        \\pub fn reported_std_panic(text: []const u8) noreturn { // text
        \\    std.debug.panic("{d}", .{text[0]});
        \\}
        \\pub fn quiet_std_panic(text: []const u8) noreturn {
        \\    std.debug.panic("{s}", .{text});
        \\}
        \\pub fn quiet_array_literal(value: u32) [2]u32 {
        \\    return .{ value, 0 };
        \\}
        \\pub fn reported_array_literal_sum(value: u32) [2]u32 { // value
        \\    return .{ value + 1, 0 };
        \\}
        \\pub fn quiet_pair_stored(pair: Pair) void {
        \\    held = pair;
        \\}
        \\pub fn reported_pair_added(pair: Pair) u32 { // pair
        \\    return pair.count + 1;
        \\}
        \\pub fn reported_pair_copied(pair: Pair) u32 { // pair
        \\    const copy = pair;
        \\    return copy.count + 1;
        \\}
        \\pub fn quiet_pair_masked(pair: Pair) u32 {
        \\    const low = pair.count & 7;
        \\    return low + 1;
        \\}
        \\pub fn quiet_shifted(value: u32) u8 {
        \\    return @intCast(value >> 24);
        \\}
        \\pub fn reported_shifted(value: u32) u8 { // value
        \\    return @intCast(value >> 23);
        \\}
        \\pub fn quiet_discarded(value: u32) void {
        \\    _ = value;
        \\}
        \\pub fn quiet_unresolved(mode: Mode) void {
        \\    outside.take(mode);
        \\}
        \\pub fn reported_unresolved(value: u32) void { // value
        \\    outside.take(value);
        \\}
        \\pub const Bare = struct {
        \\    pub fn path(bare: Bare, step: ?*Bare) bool {
        \\        _ = bare;
        \\        return step == null;
        \\    }
        \\};
        \\pub const Row = struct { row: bool };
        \\pub const Arm = union(enum) { wide: Row, far: Bare, near: Bare, none: void };
        \\pub fn quiet_second_arm(arm: Arm, step: ?*Bare) bool {
        \\    return switch (arm) {
        \\        .none => false,
        \\        .wide => |held| held.row,
        \\        .far, .near => |held| held.path(step),
        \\    };
        \\}
        \\pub fn quiet_nested_scope(flag: bool, target: u64) u64 {
        \\    if (flag) {
        \\        const Search = struct {
        \\            target: u64,
        \\            fn is_past(search: @This(), other: u64) bool {
        \\                return search.target >= other;
        \\            }
        \\        };
        \\        outside.take(Search{ .target = target });
        \\    }
        \\    return target;
        \\}
        \\
        ,
    });
}

test "a float computed from a parameter refuses at an integer cast unless both ends are capped" {
    try expect_model(&.{
        .source =
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\const outside = @import("outside");
        \\pub const Measure = struct { ratio: f32 };
        \\pub fn reported_float_product(ratio: f32) u32 { // ratio
        \\    return @intFromFloat(ratio * 2);
        \\}
        \\pub fn reported_float_product_right(ratio: f32) u32 { // ratio
        \\    return @intFromFloat(0.5 + 2 * ratio);
        \\}
        \\pub fn reported_float_negated(ratio: f32) u32 { // ratio
        \\    return @intFromFloat(-ratio);
        \\}
        \\pub fn reported_float_rounded(ratio: f32) u32 { // ratio
        \\    return @intFromFloat(@round(ratio));
        \\}
        \\pub fn reported_float_grouped(ratio: f64) u32 { // ratio
        \\    return @intFromFloat(@floor((ratio + 0.5) / 2));
        \\}
        \\pub fn reported_float_coerced(ratio: f64) bool { // ratio
        \\    return @as(u32, @intFromFloat(@as(f32, @floatCast(ratio)) * 2)) == 3;
        \\}
        \\pub fn reported_float_scaled(ratio: f32) u32 { // ratio
        \\    const scaled = ratio * 2;
        \\    return @intFromFloat(scaled);
        \\}
        \\pub fn reported_float_scaled_twice(ratio: f32) u32 { // ratio
        \\    const scaled = ratio * 2;
        \\    const rounded = @round(scaled);
        \\    return @intFromFloat(rounded + 1);
        \\}
        \\pub fn reported_float_field(measure: Measure) u32 { // measure
        \\    return @intFromFloat(measure.ratio * 2);
        \\}
        \\pub fn reported_float_capped_above(ratio: f32) u32 { // ratio
        \\    return @intFromFloat(@min(ratio * 2, 100));
        \\}
        \\pub fn quiet_float_capped(ratio: f32) u32 {
        \\    return @intFromFloat(@max(0, @min(ratio * 2, 100)));
        \\}
        \\pub fn quiet_float_capped_apart(ratio: f32) u32 {
        \\    const low = @max(ratio, 0);
        \\    const high = @min(low, 1);
        \\    return @intFromFloat(high * 255);
        \\}
        \\pub fn quiet_float_clamped(ratio: f32) u32 {
        \\    return @intFromFloat(std.math.clamp(ratio * 2, 0, 1) * 255);
        \\}
        \\pub fn quiet_float_rounded(ratio: f32) f32 {
        \\    const rounded = @round(ratio * 2);
        \\    return rounded / 2;
        \\}
        \\pub fn quiet_float_raised(ratio: f32) f32 {
        \\    const scaled = ratio / 100;
        \\    return std.math.pow(f32, scaled, 3) + outside.adjusted(scaled);
        \\}
        \\pub fn quiet_float_checked(ratio: f32) u32 {
        \\    const scaled = ratio * 2;
        \\    assert(scaled >= 0);
        \\    assert(scaled <= 100);
        \\    return @intFromFloat(scaled) + @intFromFloat(@round(scaled));
        \\}
        \\pub fn quiet_float_chain(ratio: f32) f32 {
        \\    const a = ratio * 2;
        \\    const b = a * 2;
        \\    const c = b * 2;
        \\    const d = c * 2;
        \\    const e = d * 2;
        \\    const f = e * 2;
        \\    const g = f * 2;
        \\    const h = g * 2;
        \\    const i = h * 2;
        \\    const j = i * 2;
        \\    return j;
        \\}
        \\pub fn quiet_float_compared(ratio: f32, count: u32) u32 {
        \\    return if (ratio * 2 > 1) count else 0;
        \\}
        ,
    });
}

test "an index, a capture, or a paired loop refuses unless its bounds are proven" {
    try expect_model(&.{
        .source =
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\pub const Lists = struct { items: []const u8, weights: []const u8 };
        \\
        \\pub fn quiet_last(bytes: []const u8) u8 {
        \\    if (bytes.len == 0) return 0;
        \\    return bytes[bytes.len - 1];
        \\}
        \\pub fn quiet_from(line: []const u8) []const u8 {
        \\    if (line.len < 4) return line;
        \\    return line[4..];
        \\}
        \\pub fn quiet_prefix(line: []const u8) []const u8 {
        \\    if (!std.mem.startsWith(u8, line, "//")) return line;
        \\    return line[2..];
        \\}
        \\pub fn quiet_while(line: []const u8) u32 {
        \\    var index: u32 = 0;
        \\    var total: u32 = 0;
        \\    while (index < line.len) : (index += 1) {
        \\        total +%= line[index];
        \\    }
        \\    return total;
        \\}
        \\pub fn quiet_for_index(bytes: []const u8) u32 {
        \\    var total: u32 = 0;
        \\    for (bytes, 0..) |_, index| total +%= bytes[index];
        \\    return total;
        \\}
        \\pub fn quiet_at(text: []const u8, at: u32) u8 {
        \\    if (at >= text.len) return 0;
        \\    return text[at];
        \\}
        \\pub fn quiet_at_flipped(text: []const u8, at: u32) u8 {
        \\    if (text.len <= at) return 0;
        \\    return text[at];
        \\}
        \\pub fn quiet_at_within(text: []const u8, at: u32) u8 {
        \\    if (at < text.len) return text[at];
        \\    return 0;
        \\}
        \\pub fn quiet_at_and(text: []const u8, at: u32) bool {
        \\    return at < text.len and text[at] == 3;
        \\}
        \\pub fn quiet_at_from(text: []const u8, at: u32) []const u8 {
        \\    if (at > text.len) return text;
        \\    return text[at..];
        \\}
        \\pub fn reported_at(text: []const u8, at: u32) u8 { // text, at
        \\    return text[at];
        \\}
        \\pub fn reported_at_loose(text: []const u8, at: u32) u8 { // text, at
        \\    if (at > text.len) return 0;
        \\    return text[at];
        \\}
        \\pub fn reported_constant_index(bytes: []const u8) u8 { // bytes
        \\    return bytes[0];
        \\}
        \\pub fn quiet_append(list: *std.ArrayList([]const u8), text: []const u8) void {
        \\    list.appendAssumeCapacity(text);
        \\}
        \\pub const Holder = struct { list: std.ArrayList([]const u8) };
        \\pub fn quiet_held(holder: *Holder, gpa: std.mem.Allocator, text: []const u8) !void {
        \\    try holder.list.append(gpa, text);
        \\}
        \\pub fn peek(value: *const u32) bool {
        \\    return value.* > 3;
        \\}
        \\pub fn quiet_address(items: []const u32) u32 {
        \\    var total: u32 = 0;
        \\    for (items) |item| {
        \\        if (peek(&item)) total +%= 1;
        \\    }
        \\    return total;
        \\}
        \\pub fn quiet_pointer(items: []const u32) u32 {
        \\    var total: u32 = 0;
        \\    for (items) |*item| {
        \\        if (peek(item)) total +%= 1;
        \\    }
        \\    return total;
        \\}
        \\pub fn reported_pointer_divide(items: []const u32) u32 { // items
        \\    var total: u32 = 0;
        \\    for (items) |*item| {
        \\        total +%= 100 / item.*;
        \\    }
        \\    return total;
        \\}
        \\pub fn reported_pointer_add(items: []u32) void { // items
        \\    for (items) |*item| item.* += 1;
        \\}
        \\pub fn quiet_pointer_store(items: []u32) void {
        \\    for (items) |*item| item.* = 0;
        \\}
        \\pub fn reported_zip(items: []const u8, weights: []const u8) u32 { // items, weights
        \\    var total: u32 = 0;
        \\    for (items, weights) |item, weight| total +%= item *% weight;
        \\    return total;
        \\}
        \\pub fn reported_zip_fields(lists: Lists) u32 { // lists
        \\    var total: u32 = 0;
        \\    for (lists.items, lists.weights) |item, weight| total +%= item *% weight;
        \\    return total;
        \\}
        \\pub fn quiet_zip_counter(items: []const u8) u32 {
        \\    var total: u32 = 0;
        \\    for (items, 0..) |item, index| total +%= item *% @as(u32, @intCast(index & 1));
        \\    return total;
        \\}
        \\pub fn quiet_zip_checked(items: []const u8, weights: []const u8) u32 {
        \\    if (items.len != weights.len) return 0;
        \\    var total: u32 = 0;
        \\    for (items, weights) |item, weight| total +%= item *% weight;
        \\    return total;
        \\}
        \\pub fn asserting_zip_asserted(items: []const u8, weights: []const u8) u32 {
        \\    assert(items.len == weights.len);
        \\    var total: u32 = 0;
        \\    for (items, weights) |item, weight| total +%= item *% weight;
        \\    return total;
        \\}
        \\pub const equals = std.mem.eql;
        \\pub fn quiet_std_alias(bytes: []const u8) bool {
        \\    return equals(u8, bytes, "a");
        \\}
        \\pub fn less(value: u32, other: u32) bool {
        \\    return value < other;
        \\}
        \\pub fn accept_all(value: u32) bool {
        \\    return value == 0;
        \\}
        \\pub fn reported_zero(value: u32) u32 { // value
        \\    return 100 / value;
        \\}
        \\pub fn quiet_call(value: u32) bool {
        \\    return @call(.auto, accept_all, .{value});
        \\}
        \\pub fn reported_call(value: u32) u32 { // value
        \\    return @call(.auto, bad_zero, .{value});
        \\}
        \\pub fn quiet_tuple_paren(count: u32) void {
        \\    std.debug.print("{d}\n", .{(count)});
        \\    std.debug.print("{d}\n", .{@as(u64, count)});
        \\}
        \\pub fn quiet_forced_after_null(a: ?u32) u32 {
        \\    if (a == null) return 0;
        \\    return a.?;
        \\}
        \\pub fn quiet_forced_inside(a: ?u32) u32 {
        \\    if (a != null) return a.?;
        \\    return 0;
        \\}
        \\pub fn quiet_forced_and(value: ?u32) bool {
        \\    return value != null and value.? > 3;
        \\}
        \\pub fn reported_forced_while(value: ?u32) u32 { // value
        \\    var count: u32 = 0;
        \\    while (value != null and value.? > count) count += 1;
        \\    return count;
        \\}
        \\pub fn quiet_forced_bound(value: ?u32) bool {
        \\    const wide = value != null and value.? > 3;
        \\    return wide;
        \\}
        \\pub fn reported_forced_or(value: ?u32) bool { // value
        \\    return value != null or value.? > 3;
        \\}
        \\pub fn reported_forced(value: ?u32) u32 { // value
        \\    return value.?;
        \\}
        \\
        ,
    });
}

test "an imported alias keeps the verdict of the type it names" {
    const types: Model.File = .{
        .data =
        \\const std = @import("std");
        \\const more = @import("more.zig");
        \\pub const Byte = u8;
        \\pub const Bytes = []const u8;
        \\pub const Config = struct { count: u32 };
        \\pub const Deep = more.inner.Deep;
        \\pub const Far = more.Far;
        \\pub const Flag = bool;
        \\pub const Level = std.log.Level;
        \\pub const Ratio = f32;
        \\pub const Word = u32;
        \\
        \\pub fn next(value: u32) u32 {
        \\    return value + 1;
        \\}
        \\
        \\pub fn small(value: u32) bool {
        \\    return value < 4;
        \\}
        \\
        ,
        .name = "types.zig",
    };

    const more: Model.File = .{
        .data =
        \\pub const Far = u16;
        \\pub const inner = struct {
        \\    const Low = u4;
        \\    pub const Deep = Low;
        \\};
        \\
        ,
        .name = "more.zig",
    };

    try expect_model(&.{
        .files = &.{ more, types },
        .source =
        \\pub const types = @import("types.zig");
        \\pub const Word = @import("types.zig").Word;
        \\pub const local = struct {
        \\    const Byte = u8;
        \\};
        \\var total: u64 = 0;
        \\pub fn quiet_byte(x: types.Byte) u32 {
        \\    return @as(u32, x) + 1;
        \\}
        \\pub fn reported_word(x: types.Word) u32 { // x
        \\    return @as(u32, x) + 1;
        \\}
        \\pub fn reported_name(x: Word) u32 { // x
        \\    return x + 1;
        \\}
        \\pub fn quiet_chained(x: types.Far) u32 {
        \\    return @as(u32, x) + 1;
        \\}
        \\pub fn quiet_nested(x: types.Deep) u32 {
        \\    return @as(u32, x) + 1;
        \\}
        \\pub fn quiet_level(x: types.Level) u32 {
        \\    return local.gone(x);
        \\}
        \\pub fn quiet_level_optional(x: ?types.Level) u32 {
        \\    return local.gone(x);
        \\}
        \\pub fn reported_word_passed(x: types.Word) u32 { // x
        \\    return local.gone(x);
        \\}
        \\pub fn quiet_bytes(x: types.Bytes) usize {
        \\    return x.len;
        \\}
        \\pub fn reported_bytes(x: types.Bytes) u8 { // x
        \\    return x[0];
        \\}
        \\pub fn quiet_ratio(x: types.Ratio) f32 {
        \\    return x * 2 + 1;
        \\}
        \\pub fn quiet_flag(x: types.Flag) u32 {
        \\    return if (x) 1 else 2;
        \\}
        \\pub fn quiet_local(x: local.Byte) u32 {
        \\    return @as(u32, x) + 1;
        \\}
        \\pub fn reported_words(x: []const types.Word) u32 { // x
        \\    var sum: u32 = 0;
        \\    for (x) |word| sum += word;
        \\    return sum;
        \\}
        \\pub fn quiet_byte_optional(x: ?types.Byte) u32 {
        \\    return @as(u32, x orelse 0) + 1;
        \\}
        \\pub fn reported_word_optional(x: ?types.Word) u32 { // x
        \\    return (x orelse 0) + 1;
        \\}
        \\pub fn reported_config(x: types.Config) u32 { // x
        \\    return x.count + 1;
        \\}
        \\pub fn quiet_config(x: types.Config) bool {
        \\    return x.count == 1;
        \\}
        \\pub fn quiet_path(x: u32) bool {
        \\    return @import("types.zig").small(x);
        \\}
        \\pub fn reported_path(x: u32) u32 { // x
        \\    return @import("types.zig").next(x);
        \\}
        \\pub fn quiet_this(x: u32) bool {
        \\    return @This().quiet_path(x);
        \\}
        \\pub fn reported_this(x: u32) u32 { // x
        \\    return @This().reported_path(x);
        \\}
        \\
        ,
    });
}

test "a short circuit proves an element below its loop counter" {
    const quiet = "fn arrow(text: []const u8) bool {\n    for (text, 0..) |byte, index| {\n" ++
        "        const found = byte == '>' and index > 0 and text[index - 1] == '=';\n\n" ++
        "        if (found) return true;\n    }\n\n    return false;\n}\n\n" ++
        "fn repeated(lines: []const []const u8) u32 {\n    var count: u32 = 0;\n\n" ++
        "    for (lines, 0..) |line, index| {\n" ++
        "        if (index != 0 and std.mem.eql(u8, lines[index - 1], line)) count +%= 1;\n" ++
        "    }\n\n    return count;\n}\n\n" ++
        "fn spelled(words: []const []const u8, at: usize, word: []const u8) bool {\n" ++
        "    return at < words.len and std.mem.eql(u8, words[at], word);\n}\n\n" ++
        "fn swapped(text: []const u8) bool {\n    for (text, 0..) |byte, index| {\n" ++
        "        if ((2 <= index) and (text[index - 2] == byte)) return true;\n    }\n\n" ++
        "    return false;\n}\n";

    const reported = "fn beside(text: []const u8) bool {\n    for (text, 0..) |byte, index| {\n" ++
        "        if (both(index > 0 and byte > 9, text[index - 1] == byte)) return true;\n" ++
        "    }\n\n    return false;\n}\n\n" ++
        "fn either(text: []const u8) bool {\n    for (text, 0..) |byte, index| {\n" ++
        "        if (index > 0 or text[index - 1] == byte) return true;\n    }\n\n" ++
        "    return false;\n}\n\n" ++
        "fn far(text: []const u8) bool {\n    for (text, 0..) |byte, index| {\n" ++
        "        if (index > 0 and text[index - 2] == byte) return true;\n    }\n\n" ++
        "    return false;\n}\n\n" ++
        "fn late(text: []const u8) bool {\n    for (text, 0..) |byte, index| {\n" ++
        "        if (text[index - 1] == byte and index > 0) return true;\n    }\n\n" ++
        "    return false;\n}\n\n" ++
        "fn negated(text: []const u8) bool {\n    for (text, 0..) |byte, index| {\n" ++
        "        if (!(index > 0) and text[index - 1] == byte) return true;\n    }\n\n" ++
        "    return false;\n}\n\n" ++
        "fn other(text: []const u8, count: u32) bool {\n    for (text, 0..) |byte, index| {\n" ++
        "        if (count > 0 and text[index - 1] == byte) return true;\n    }\n\n" ++
        "    return false;\n}\n";

    try testing.expect_quiet(assert_parameters, .zig, quiet);

    var findings = try testing.analyze(assert_parameters, .zig, reported);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 6), findings.count());
}
