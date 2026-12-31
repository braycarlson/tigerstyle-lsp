const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const ascii_whitespace = scylla.scan.ascii_whitespace;
const jsx = @import("jsx.zig");
const ArrayType = scylla.ArrayType;
const Diagnostics = scylla.Diagnostics;
const Language = scylla.Language;
const LineIndex = scylla.LineIndex;
const Regions = scylla.suppress.Regions;
const Span = scylla.Span;
const TextDocument = scylla.TextDocument;
const Token = scylla.Token;

file: TextDocument,
state: State,

const Document = @This();

pub const Analyzed = struct {
    front: ?*const scylla.Front = null,
    language: Language,
    lines: *const LineIndex,
    markers: []const []const u8,
    prefix: []const u8,
    source: []const u8,
    suppressions: *const Regions,
    tokens: []const Token,
};

pub const Capacity = struct {
    diagnostic_bytes_max: u32,
    diagnostic_count_max: u32,
    directive_count_max: u32,
    line_count_max: u32,
    text_bytes_max: u32,
    uri_bytes_max: u32,

    pub fn state(capacity: *const Capacity) State.Capacity {
        assert(capacity.diagnostic_count_max > 0);
        assert(capacity.diagnostic_bytes_max > 0);

        return .{
            .diagnostic_bytes_max = capacity.diagnostic_bytes_max,
            .diagnostic_count_max = capacity.diagnostic_count_max,
            .directive_count_max = capacity.directive_count_max,
            .line_count_max = capacity.line_count_max,
        };
    }
};

pub const Directive = struct {
    comment_line_first: u32,
    comment_line_last: u32,
    first: u32,
    kind: Regions.Suppression.Kind,
    line: u32,
    payload: Span,
    trailing: bool,
    unclosed: bool,
    wildcard: bool,
};

pub const LoadError = TextDocument.LoadError;
pub const OpenError = OpenFailureError || Rejection;
pub const OpenFailureError = error{
    AccessDenied,
    FileNotFound,
    FileUnreadable,
    IsDirectory,
    NameTooLong,
    NotDirectory,
    SymlinkLoop,
};
pub const Rejection = TextDocument.EncodingError || TextDocument.Error;

pub const Entry = struct {
    file: *TextDocument,
    state: *State,

    pub fn view(held: Entry) View {
        return .{ .file = held.file, .state = held.state };
    }
};

pub const State = struct {
    children_ends: std.bit_set.Dynamic,
    children_starts: std.bit_set.Dynamic,
    desynced: bool,
    diagnostics: Diagnostics,
    directives: ArrayType(Directive),
    directives_room: u32,
    language: ?Language,
    placement_known: bool,
    terminators_enclosed: std.bit_set.Dynamic,
    terminators_joined: std.bit_set.Dynamic,
    trailers_blocked: std.bit_set.Dynamic,

    pub const Capacity = struct {
        diagnostic_bytes_max: u32,
        diagnostic_count_max: u32,
        directive_count_max: u32,
        line_count_max: u32,
    };

    fn children_record(state: *State, analyzed: *const Analyzed) void {
        const lines = analyzed.lines;
        const every: std.bit_set.Range = .{ .start = 0, .end = lines.count() };

        assert(lines.count() <= state.children_ends.bit_length);
        assert(lines.count() <= state.children_starts.bit_length);

        state.children_ends.setRangeValue(every, false);
        state.children_starts.setRangeValue(every, false);

        const front = analyzed.front orelse return;

        if (analyzed.language != .javascript) {
            if (analyzed.language != .typescript) return;
        }

        if (front.node_count() == 0) return;

        const root = front.root_as(scylla.javascript.View);

        for (root.tree.slice()) |node| {
            switch (node.kind) {
                .jsx_element => {
                    const range = jsx.children_range(root, node) orelse continue;

                    state.children_mark(analyzed, range, true);
                },
                .jsx_closing_element,
                .jsx_expression,
                .jsx_opening_element,
                .jsx_self_closing_element,
                => {
                    const span = node.span(Token, root.tokens);
                    if (span.length < 2) continue;

                    state.children_mark(
                        analyzed,
                        .{ .offset = span.offset + 1, .length = span.length - 2 },
                        false,
                    );
                },
                else => {},
            }
        }

        for (root.raw, root.tokens) |kind, token| {
            if (!jsx.is_text(kind)) continue;
            if (token.length == 0) continue;

            const line_first = lines.line_of(token.offset);
            const line_last = lines.line_of(token.end());

            for (line_first..line_last) |index| {
                const line: u32 = @intCast(index);
                const splits = jsx.splits_text(front, lines.line_start(line + 1));

                state.terminators_enclosed.setValue(line, splits);
            }
        }
    }

    fn children_mark(state: *State, analyzed: *const Analyzed, span: Span, inside: bool) void {
        const lines = analyzed.lines;
        const source = analyzed.source;

        assert(span.end() <= source.len);
        assert(lines.count() > 0);

        const line_first = lines.line_of(span.offset);
        const line_last = lines.line_of(span.end());
        const starts_before = lines.line_start(line_first) < span.offset;
        const ends_before = lines.line_span(line_first, source).end() < span.offset;
        const ends_after = lines.line_span(line_last, source).end() > span.end();

        assert(line_first <= line_last);

        const starts: std.bit_set.Range = .{
            .start = line_first + @intFromBool(starts_before),
            .end = line_last + 1,
        };

        const ends: std.bit_set.Range = .{
            .start = line_first + @intFromBool(ends_before),
            .end = line_last + 1 - @as(u32, @intFromBool(ends_after)),
        };

        if (starts.start < starts.end) state.children_starts.setRangeValue(starts, inside);
        if (ends.start < ends.end) state.children_ends.setRangeValue(ends, inside);
    }

    fn directives_record(state: *State, analyzed: *const Analyzed) void {
        const regions = analyzed.suppressions;
        const room = regions.capacity() - regions.count();

        assert(regions.count() <= state.directives.capacity());
        assert(analyzed.lines.count() > 0);

        state.directives.clear();
        state.directives_room = if (regions.dropped_count() > 0) 0 else room;

        for (regions.entries.const_slice()) |suppression| {
            assert(suppression.span.length > 0);
            assert(suppression.span.end() <= analyzed.source.len);

            state.directives.push(.{
                .comment_line_first = analyzed.lines.line_of(suppression.span.offset),
                .comment_line_last = analyzed.lines.line_of(suppression.span.end() - 1),
                .first = suppression.first,
                .kind = suppression.kind,
                .line = suppression.line,
                .payload = suppression.payload,
                .trailing = suppression.trailing,
                .unclosed = suppression.unclosed,
                .wildcard = suppression.wildcard,
            });
        }

        assert(state.directives.count() == regions.count());
    }

    fn joins_mark(state: *State, analyzed: *const Analyzed) void {
        const lines = analyzed.lines;
        const joined = &state.terminators_joined;

        assert(lines.count() <= joined.bit_length);
        assert(analyzed.source.len <= std.math.maxInt(u32));

        joined.setRangeValue(.{ .start = 0, .end = lines.count() }, false);

        if (analyzed.language != .python) return;

        for (0..lines.count()) |index| {
            const line: u32 = @intCast(index);
            const span = lines.line_span(line, analyzed.source);
            if (span.length == 0) continue;

            if (analyzed.source[span.end() - 1] == '\\') joined.set(line);
        }
    }

    fn tokens_record(state: *State, analyzed: *const Analyzed) void {
        const lines = analyzed.lines;
        const source = analyzed.source;

        assert(lines.count() <= state.terminators_enclosed.bit_length);
        assert(analyzed.tokens.len <= std.math.maxInt(u32));

        state.terminators_enclosed.setRangeValue(.{ .start = 0, .end = lines.count() }, false);
        state.trailers_blocked.setRangeValue(.{ .start = 0, .end = lines.count() }, false);

        for (analyzed.tokens) |token| {
            if (token.length == 0) continue;

            switch (token.kind) {
                .comment, .string => {},
                else => continue,
            }

            assert(token.end() <= source.len);

            const line_first = lines.line_of(token.offset);
            const line_last = lines.line_of(token.end() - 1);
            const closing = lines.line_span(line_last, source);
            const inner: std.bit_set.Range = .{ .start = line_first, .end = line_last };

            assert(line_first <= line_last);

            state.terminators_enclosed.setRangeValue(inner, true);

            if (token.end() > closing.end()) state.terminators_enclosed.set(line_last);

            if (token.end() == closing.end()) {
                const blocking = trailer_blocking(analyzed, token, closing);

                if (blocking) state.trailers_blocked.set(line_last);
            }

            if (token.kind == .comment) {
                state.terminators_joined.setRangeValue(inner, false);

                if (token.end() >= closing.end()) state.terminators_joined.unset(line_last);
            }
        }

        state.f_strings_mark(analyzed);
    }

    fn f_strings_mark(state: *State, analyzed: *const Analyzed) void {
        assert(analyzed.lines.count() <= state.terminators_enclosed.bit_length);

        const front = analyzed.front orelse return;
        if (analyzed.language != .python) return;
        if (front.node_count() == 0) return;

        const root = front.root_as(scylla.python.View);
        const lines = analyzed.lines;

        assert(root.raw.len == root.tokens.len);

        var depth: u32 = 0;
        var open_line: u32 = 0;

        for (root.raw, root.tokens) |kind, token| {
            if (kind == .f_string_start) {
                if (depth == 0) open_line = lines.line_of(token.offset);

                depth += 1;

                continue;
            }

            if (kind != .f_string_end) continue;
            if (depth == 0) continue;

            depth -= 1;

            if (depth > 0) continue;

            const close_line = lines.line_of(token.end() -| 1);

            if (open_line < close_line) {
                state.terminators_enclosed.setRangeValue(
                    .{ .start = open_line, .end = close_line },
                    true,
                );
            }
        }
    }

    pub fn init(gpa: std.mem.Allocator, capacity: State.Capacity) std.mem.Allocator.Error!State {
        assert(capacity.diagnostic_count_max > 0);
        assert(capacity.diagnostic_bytes_max > 0);
        assert(capacity.directive_count_max > 0);
        assert(capacity.line_count_max > 0);

        var diagnostics: Diagnostics = try .init(gpa, .{
            .related_count_max = capacity.diagnostic_count_max,
            .row_count_max = capacity.diagnostic_count_max,
            .text_bytes_max = capacity.diagnostic_bytes_max,
        });

        errdefer diagnostics.deinit(gpa);

        var directives: ArrayType(Directive) = try .init(gpa, capacity.directive_count_max);
        errdefer directives.deinit(gpa);

        var enclosed: std.bit_set.Dynamic = try .initEmpty(gpa, capacity.line_count_max);
        errdefer enclosed.deinit(gpa);

        var joined: std.bit_set.Dynamic = try .initEmpty(gpa, capacity.line_count_max);
        errdefer joined.deinit(gpa);

        var blocked: std.bit_set.Dynamic = try .initEmpty(gpa, capacity.line_count_max);
        errdefer blocked.deinit(gpa);

        var children_ends: std.bit_set.Dynamic = try .initEmpty(gpa, capacity.line_count_max);
        errdefer children_ends.deinit(gpa);

        const children_starts: std.bit_set.Dynamic = try .initEmpty(gpa, capacity.line_count_max);

        assert(diagnostics.empty());
        assert(blocked.bit_length == capacity.line_count_max);

        return .{
            .children_ends = children_ends,
            .children_starts = children_starts,
            .desynced = false,
            .diagnostics = diagnostics,
            .directives = directives,
            .directives_room = 0,
            .language = null,
            .placement_known = false,
            .terminators_enclosed = enclosed,
            .terminators_joined = joined,
            .trailers_blocked = blocked,
        };
    }

    pub fn deinit(state: *State, gpa: std.mem.Allocator) void {
        assert(state.diagnostics.count() <= state.diagnostics.capacity());
        assert(state.terminators_enclosed.bit_length > 0);

        state.children_starts.deinit(gpa);
        state.children_ends.deinit(gpa);
        state.trailers_blocked.deinit(gpa);
        state.terminators_joined.deinit(gpa);
        state.terminators_enclosed.deinit(gpa);
        state.directives.deinit(gpa);
        state.diagnostics.deinit(gpa);
        state.* = undefined;
    }

    pub fn analysis_clear(state: *State) void {
        state.diagnostics.clear();
        state.placement_known = false;

        assert(state.diagnostics.empty());
        assert(!state.placement_known);
    }

    pub fn directive_covering(state: *const State, line: u32) ?Directive {
        assert(state.placement_known);
        assert(line < state.terminators_enclosed.bit_length);

        var matched: ?Directive = null;

        for (state.directives.const_slice()) |directive| {
            if (directive.kind != .line) continue;
            if (directive.wildcard) continue;
            if (directive.unclosed) continue;
            if (directive.payload.length == 0) continue;
            if (directive.first > line) continue;
            if (line > directive.line) continue;
            if (directive.trailing) return directive;

            matched = directive;
        }

        return matched;
    }

    pub fn directive_file(state: *const State) ?Directive {
        assert(state.placement_known);
        assert(state.directives.count() <= state.directives.capacity());

        for (state.directives.const_slice()) |directive| {
            if (directive.kind != .file) continue;
            if (directive.wildcard) continue;
            if (directive.unclosed) continue;
            if (directive.payload.length == 0) continue;
            return directive;
        }

        return null;
    }

    pub fn directive_preceding(state: *const State, line: u32) bool {
        assert(state.placement_known);
        assert(line < state.terminators_enclosed.bit_length);

        if (line == 0) return false;

        for (state.directives.const_slice()) |directive| {
            if (directive.kind != .line) continue;
            if (directive.trailing) continue;
            if (directive.comment_line_last != line - 1) continue;
            if (directive.first > line) continue;
            if (line <= directive.line) return true;
        }

        return false;
    }

    pub fn directive_touching(state: *const State, line: u32) bool {
        assert(state.placement_known);
        assert(line < state.terminators_enclosed.bit_length);

        for (state.directives.const_slice()) |directive| {
            if (line < directive.comment_line_first) continue;
            if (line <= directive.comment_line_last) return true;
        }

        return false;
    }

    pub fn line_ends_in_children(state: *const State, line: u32) bool {
        assert(state.placement_known);
        assert(line < state.children_ends.bit_length);

        return state.children_ends.isSet(line);
    }

    pub fn line_starts_in_children(state: *const State, line: u32) bool {
        assert(state.placement_known);
        assert(line < state.children_starts.bit_length);

        return state.children_starts.isSet(line);
    }

    pub fn placement_record(state: *State, analyzed: *const Analyzed) void {
        assert(analyzed.lines.count() <= state.terminators_enclosed.bit_length);
        assert(analyzed.suppressions.capacity() <= state.directives.capacity());
        assert(analyzed.source.len <= std.math.maxInt(u32));

        state.joins_mark(analyzed);
        state.tokens_record(analyzed);
        state.children_record(analyzed);
        state.directives_record(analyzed);
        state.placement_known = true;
    }

    pub fn reset(state: *State) void {
        state.desynced = false;

        state.diagnostics.clear();
        state.language = null;
        state.placement_known = false;

        assert(state.diagnostics.empty());
        assert(state.language == null);
    }

    pub fn terminator_enclosed(state: *const State, line: u32) bool {
        assert(state.placement_known);
        assert(line < state.terminators_enclosed.bit_length);

        return state.terminators_enclosed.isSet(line);
    }

    pub fn terminator_joined(state: *const State, line: u32) bool {
        assert(state.placement_known);
        assert(line < state.terminators_joined.bit_length);

        return state.terminators_joined.isSet(line);
    }

    pub fn trailer_blocked(state: *const State, line: u32) bool {
        assert(state.placement_known);
        assert(line < state.trailers_blocked.bit_length);

        return state.trailers_blocked.isSet(line);
    }
};

pub const View = struct {
    file: *const TextDocument,
    state: *const State,
};

const open_buffer_bytes: u32 = 1 << 12;
const open_access_denied = "the file could not be opened: permission denied";
const open_file_not_found = "the file could not be opened: no such file";
const open_is_directory = "the file could not be opened: path is a directory";
const open_name_too_long = "the file could not be opened: path is too long";
const open_not_directory = "the file could not be opened: a path component is not a directory";
const open_symlink_loop = "the file could not be opened: too many symbolic links";
const open_unreadable = "the file could not be opened";
const reason_mark = " -- ";
const reject_byte = "the file holds a byte the encoding it declares does not define";
const reject_encoding = "the file declares an encoding tigerstyle-lsp cannot decode";
const reject_lines = "the file has more lines than tigerstyle-lsp indexes";
const reject_null = "the file holds a null byte, which Python source cannot contain";
const reject_size = "the file is larger than tigerstyle-lsp analyzes";
const reject_utf8 = "the file is not valid UTF-8";

pub fn init(gpa: std.mem.Allocator, capacity: *const Capacity) std.mem.Allocator.Error!Document {
    assert(capacity.text_bytes_max > 0);
    assert(capacity.uri_bytes_max > 0);

    var state: State = try .init(gpa, capacity.state());
    errdefer state.deinit(gpa);

    const text: TextDocument = try .init(gpa, .{
        .line_count_max = capacity.line_count_max,
        .text_bytes_max = capacity.text_bytes_max,
        .uri_bytes_max = capacity.uri_bytes_max,
    });

    assert(text.line_count() == 1);

    return .{ .file = text, .state = state };
}

pub fn deinit(document: *Document, gpa: std.mem.Allocator) void {
    assert(document.file.line_count() > 0);

    document.state.deinit(gpa);
    document.file.deinit(gpa);
    document.* = undefined;
}

pub fn entry(document: *Document) Entry {
    assert(document.file.line_count() > 0);

    return .{ .file = &document.file, .state = &document.state };
}

pub fn reset(document: *Document) void {
    document.state.reset();
    document.file.reset();

    assert(document.file.uri().len == 0);
    assert(document.file.line_count() == 1);
}

pub fn view(document: *const Document) View {
    assert(document.file.line_count() > 0);

    return .{ .file = &document.file, .state = &document.state };
}

pub fn load_file(
    document: *Document,
    io: std.Io,
    path: []const u8,
    decode: ?TextDocument.Decode,
) OpenError!void {
    assert(path.len > 0);

    var opened = scylla.path.open(io, path) catch |err| return switch (err) {
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.FileNotFound, error.PathNotFound => error.FileNotFound,
        error.IsDirectory => error.IsDirectory,
        error.NameTooLong => error.NameTooLong,
        error.NotDirectory => error.NotDirectory,
        error.SymlinkLoop => error.SymlinkLoop,
        error.Unexpected => error.FileUnreadable,
    };

    defer opened.close(io);

    var buffer: [open_buffer_bytes]u8 = undefined;
    var reader = opened.reader(io, &buffer);

    document.file.text_read(&reader.interface, decode) catch |err| switch (err) {
        error.ByteUndefined,
        error.EncodingUnsupported,
        error.LinesExhausted,
        error.NullByte,
        error.TextExhausted,
        error.UTF8Invalid,
        => |rejection| return rejection,
        error.ReadFailed => return error.FileUnreadable,
    };
}

pub fn open_failure_text(err: OpenFailureError) []const u8 {
    const text: []const u8 = switch (err) {
        error.AccessDenied => open_access_denied,
        error.FileNotFound => open_file_not_found,
        error.FileUnreadable => open_unreadable,
        error.IsDirectory => open_is_directory,
        error.NameTooLong => open_name_too_long,
        error.NotDirectory => open_not_directory,
        error.SymlinkLoop => open_symlink_loop,
    };

    assert(text.len > 0);
    assert(std.mem.startsWith(u8, text, open_unreadable));

    return text;
}

pub fn rejection_text(rejection: Rejection) []const u8 {
    const text: []const u8 = switch (rejection) {
        error.ByteUndefined => reject_byte,
        error.EncodingUnsupported => reject_encoding,
        error.LinesExhausted => reject_lines,
        error.NullByte => reject_null,
        error.TextExhausted => reject_size,
        error.UTF8Invalid => reject_utf8,
    };

    assert(text.len > 0);
    assert(std.mem.startsWith(u8, text, "the file "));

    return text;
}

fn trailer_blocking(analyzed: *const Analyzed, token: Token, closing: Span) bool {
    assert(token.length > 0);
    assert(token.end() == closing.end());

    const text = token.text(analyzed.source);

    if (token.kind == .string) {
        if (analyzed.language != .zig) return false;
        return std.mem.startsWith(u8, text, "\\\\");
    }

    if (token.kind != .comment) return false;
    if (!std.mem.startsWith(u8, text, analyzed.prefix)) return false;

    if (token.offset >= closing.offset) {
        const before = analyzed.source[closing.offset..token.offset];

        if (std.mem.trim(u8, before, ascii_whitespace).len == 0) return true;
    }

    if (std.mem.startsWith(u8, text, "///")) return true;
    if (std.mem.startsWith(u8, text, "//!")) return true;
    if (std.mem.find(u8, text, reason_mark) != null) return true;

    for (analyzed.markers) |marker| {
        if (contains_ignore_case(&.{ .haystack = text, .needle = marker })) return true;
    }

    return false;
}

fn contains_ignore_case(options: *const struct { haystack: []const u8, needle: []const u8 }) bool {
    assert(options.needle.len > 0);
    assert(options.haystack.len <= std.math.maxInt(u32));

    if (options.haystack.len < options.needle.len) return false;

    const limit = options.haystack.len - options.needle.len + 1;

    for (0..limit) |offset| {
        if (std.ascii.startsWithIgnoreCase(options.haystack[offset..], options.needle)) return true;
    }

    return false;
}

test Document {
    const gpa = std.testing.allocator;
    var document: Document = try .init(gpa, &capacity_test);
    defer document.deinit(gpa);

    try document.file.uri_set("file:///a.rs");
    try document.file.text_replace("fn main() {}\n");
    document.state.language = .rust;

    const held = document.view();

    try std.testing.expectEqualStrings("fn main() {}\n", held.file.text_bytes());
    try std.testing.expectEqual(Language.rust, held.state.language.?);

    document.reset();

    const lines: [capacity_test.line_count_max + 1]u8 = @splat('\n');

    try std.testing.expectEqual(null, document.state.language);
    try std.testing.expectEqual(@as(usize, 0), document.file.uri().len);
    try std.testing.expectError(error.LinesExhausted, document.file.text_replace(&lines));
}

const capacity_test: Capacity = .{
    .diagnostic_bytes_max = 1 << 12,
    .diagnostic_count_max = 64,
    .directive_count_max = 8,
    .line_count_max = 8,
    .text_bytes_max = 4_096,
    .uri_bytes_max = 256,
};

test "a state forgets its line terminators when its analysis clears or it resets" {
    const gpa = std.testing.allocator;
    const source = "value = '''one\ntwo'''\n";
    const tokens = [_]Token{.{ .offset = 8, .length = 13, .kind = .string }};
    var document: Document = try .init(gpa, &capacity_test);
    defer document.deinit(gpa);

    var suppressions: Regions = try .init(gpa, capacity_test.directive_count_max);
    defer suppressions.deinit(gpa);

    try document.file.uri_set("file:///a.py");
    try document.file.text_replace(source);

    const analyzed: Analyzed = .{
        .language = .python,
        .lines = document.file.lines_index(),
        .markers = &.{"tigerstyle-ignore:"},
        .prefix = "#",
        .source = source,
        .suppressions = &suppressions,
        .tokens = &tokens,
    };

    try std.testing.expect(!document.state.placement_known);

    document.state.placement_record(&analyzed);

    try std.testing.expect(document.state.placement_known);
    try std.testing.expect(document.state.terminator_enclosed(0));
    try std.testing.expect(!document.state.terminator_enclosed(1));

    document.state.analysis_clear();

    try std.testing.expect(!document.state.placement_known);

    document.state.placement_record(&analyzed);
    document.reset();

    try std.testing.expect(!document.state.placement_known);
}

test rejection_text {
    const encoding = rejection_text(error.EncodingUnsupported);

    try std.testing.expectEqualStrings(reject_byte, rejection_text(error.ByteUndefined));
    try std.testing.expectEqualStrings(reject_encoding, encoding);
    try std.testing.expectEqualStrings(reject_lines, rejection_text(error.LinesExhausted));
    try std.testing.expectEqualStrings(reject_null, rejection_text(error.NullByte));
    try std.testing.expectEqualStrings(reject_size, rejection_text(error.TextExhausted));
    try std.testing.expectEqualStrings(reject_utf8, rejection_text(error.UTF8Invalid));
}

test "a document loads from a path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    var root_bytes: [scylla.limits.path_bytes_max]u8 = undefined;
    const root_length = try temporary.dir.realPath(io, &root_bytes);

    try temporary.dir.writeFile(io, .{ .sub_path = "a.rs", .data = "fn a() {}\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = "b.rs", .data = "\xff\n" });

    var document: Document = try .init(gpa, &capacity_test);
    defer document.deinit(gpa);

    var path_bytes: [scylla.limits.path_bytes_max]u8 = undefined;
    const root = root_bytes[0..root_length];

    try document.file.uri_set(try std.mem.print(&path_bytes, "{s}/a.rs", .{root}));
    try document.file.load_path(io, document.file.uri(), null);
    try std.testing.expectEqualStrings("fn a() {}\n", document.file.text_bytes());

    document.reset();

    try document.file.uri_set(try std.mem.print(&path_bytes, "{s}/b.rs", .{root}));
    const uri_b = document.file.uri();

    try std.testing.expectError(error.UTF8Invalid, document.file.load_path(io, uri_b, null));

    document.reset();

    try document.file.uri_set(try std.mem.print(&path_bytes, "{s}/c.rs", .{root}));
    const uri_c = document.file.uri();

    try std.testing.expectError(error.FileUnreadable, document.file.load_path(io, uri_c, null));
}

test "uppercase and mixed case directive markers block trailing placement" {
    const gpa = std.testing.allocator;
    const source = "x = 1  # TIGERSTYLE-IGNORE: TS015\n" ++
        "y = 2  # Tigerstyle-Disable: TS001\n" ++
        "z = 3  # plain note\n";

    const tokens = [_]Token{
        .{ .offset = 7, .length = 26, .kind = .comment },
        .{ .offset = 41, .length = 27, .kind = .comment },
        .{ .offset = 76, .length = 12, .kind = .comment },
    };

    var document: Document = try .init(gpa, &capacity_test);
    defer document.deinit(gpa);

    var suppressions: Regions = try .init(gpa, capacity_test.directive_count_max);
    defer suppressions.deinit(gpa);

    try document.file.uri_set("file:///a.py");
    try document.file.text_replace(source);

    const analyzed: Analyzed = .{
        .language = .python,
        .lines = document.file.lines_index(),
        .markers = &.{ "tigerstyle-disable:", "tigerstyle-ignore:" },
        .prefix = "#",
        .source = source,
        .suppressions = &suppressions,
        .tokens = &tokens,
    };

    document.state.placement_record(&analyzed);

    try std.testing.expect(document.state.trailer_blocked(0));
    try std.testing.expect(document.state.trailer_blocked(1));
    try std.testing.expect(!document.state.trailer_blocked(2));
}
