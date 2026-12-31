const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Analysis = @import("../rules.zig").Analysis;
const Diagnostic = scylla.Diagnostics.Diagnostic;
const Document = @import("../linter.zig").Document;
const Envelope = scylla.transport.rpc.Envelope;
const Fixes = scylla.Fixes;
const Grammar = @import("../linter.zig").Grammar;
const json = @import("json");
const jsx = @import("../linter.zig").jsx;
const jsx_suppress = @import("../cli.zig").jsx_suppress;
const Limits = @import("../limits.zig");
const lsp = scylla.lsp;
const Registry = scylla.rule.Registry;
const Rules = @import("../rules.zig");
const Sender = scylla.transport.Sender;
const Session = @import("session.zig");
const Settings = @import("../linter.zig").Settings;
const Span = scylla.Span;
const View = Document.View;

const Only = struct {
    fix_all: bool,
    quickfix: bool,

    pub const every: Only = .{ .fix_all = true, .quickfix = true };
};

const Action = struct {
    data: ?json.Node,
    diagnostics: ?json.Node,
    kind: ?json.Node,
    title: ?json.Node,

    const empty: Action = .{ .data = null, .diagnostics = null, .kind = null, .title = null };
};

const Bounds = struct {
    first: u32,
    last: u32,
};

const Directive = struct {
    code: []const u8,
    prefix: []const u8,
    suffix: []const u8 = "",

    fn at(directive: *const Directive, document: View, line: u32) Directive {
        assert(line <= document.file.line_count());
        assert(directive.prefix.len > 0);

        if (line == document.file.line_count()) return directive.*;
        if (!document.state.line_starts_in_children(line)) return directive.*;
        return .{ .code = directive.code, .prefix = "{/*", .suffix = " */}" };
    }
};

const Insertion = struct {
    offset: u32,
    part_count: u32,
    parts: [insertion_part_count_max][]const u8,

    fn of(document: View, offset: u32, parts: []const []const u8) Insertion {
        assert(offset <= document.file.text_count());
        assert(parts.len > 0);
        assert(parts.len <= insertion_part_count_max);

        var insertion: Insertion = .{
            .offset = offset,
            .part_count = @intCast(parts.len),
            .parts = undefined,
        };

        @memcpy(insertion.parts[0..parts.len], parts);

        return insertion;
    }

    fn text_parts(insertion: *const Insertion) []const []const u8 {
        assert(insertion.part_count > 0);
        assert(insertion.part_count <= insertion_part_count_max);

        return insertion.parts[0..insertion.part_count];
    }
};

const Insertions = struct {
    count: u32,
    items: [2]Insertion,

    fn one(insertion: *const Insertion) Insertions {
        assert(insertion.part_count > 0);
        assert(insertion.part_count <= insertion_part_count_max);

        return .{ .count = 1, .items = .{ insertion.*, undefined } };
    }

    fn slice(insertions: *const Insertions) []const Insertion {
        assert(insertions.count > 0);
        assert(insertions.count <= insertions.items.len);

        return insertions.items[0..insertions.count];
    }
};

const Offered = struct {
    context_diagnostics: ?json.Node,
    deferred: bool,
    document: View,
    fixes: *Fixes,
    message: *const json.Document,
    only: Only,
    prefix: []const u8,
    registry: *const Registry,
    selection: Selection,
};

const FilePlacement = union(enum) {
    extend: Span,
    insert,
};

const MatchLevel = enum(u8) {
    none = 0,
    line = 1,
    exact = 2,
};

const SeenAction = struct {
    code: []const u8,
    file_level: bool,
    line: u32,
};

const Payload = struct {
    file: bool,
    line: u32,
    rule_bytes: [scylla.limits.rule_code_bytes_max]u8,
    rule_length: u8,
    uri: json.Node,

    fn rule(payload: *const Payload) []const u8 {
        assert(payload.rule_length <= payload.rule_bytes.len);

        return payload.rule_bytes[0..payload.rule_length];
    }
};

const Placement = union(enum) {
    extend: Span,
    own_line: u32,
    trailing: u32,
    wrap: Bounds,
};

const Resolved = struct {
    action: Action,
    message: *const json.Document,
    target: ?Target,
};

const Selection = struct {
    line_first: u32,
    line_last: u32,

    fn covers(selection: Selection, document: View, span: Span) bool {
        assert(selection.line_first <= selection.line_last);
        assert(span.end() <= document.file.text_count());

        const lines = document.file.lines_index();
        const finding_first = lines.line_of(span.offset);
        const finding_last = if (span.length == 0) finding_first else lines.line_of(span.end() - 1);

        assert(finding_first <= finding_last);

        return finding_first <= selection.line_last and selection.line_first <= finding_last;
    }
};

const Target = struct {
    document: View,
    known: bool,
    payload: Payload,
    prefix: []const u8,
};

const comment_form_code = "TS031";
const indent_columns: u32 = 4;
const indent_run: [own_line_columns_max]u8 = @splat(' ');
const insertion_part_count_max = 9;
const kind_file = "suppressFile";
const kind_line = "suppressLine";
const marker_disable = "tigerstyle-disable:";
const marker_enable = "tigerstyle-enable:";
const marker_file = "tigerstyle-file-ignore:";
const marker_line = "tigerstyle-ignore:";
const own_line_columns_max: u32 = 80;
const seen_actions_max: u32 = 64;
const title_bytes_max: u32 = 64;
const words = [_][]const u8{ marker_disable, marker_enable, marker_file, marker_line };

pub fn code_action(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    if (!envelope.id.is_request()) return;

    const parameters = envelope.parameters orelse return empty_respond(session, envelope);

    const selection = selection_of(message, parameters) orelse {
        return empty_respond(session, envelope);
    };

    const uri = lsp.text_document_string(message, parameters, "uri") orelse {
        return empty_respond(session, envelope);
    };

    const handle = session.documents.find_text(message, uri) orelse {
        return empty_respond(session, envelope);
    };

    if (session.documents.get(handle).state.desynced) return empty_respond(session, envelope);

    const offered: Offered = .{
        .context_diagnostics = context_diagnostics_of(message, parameters),
        .deferred = session.resolve,
        .document = session.documents.get(handle),
        .fixes = session.documents.fixes_of_mut(handle),
        .message = message,
        .only = context_only(message, parameters),
        .prefix = session.prefix_of(handle),
        .registry = &session.rules.registry,
        .selection = selection,
    };

    assert(offered.prefix.len > 0);

    const writer = session.sender.respond_open(&envelope.id) catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(offered_write(writer, &offered));
}

fn context_diagnostics_of(message: *const json.Document, parameters: json.Node) ?json.Node {
    assert(@backingInt(parameters) < message.node_count);

    const context = message.member(parameters, "context") orelse return null;
    const diagnostics = message.member(context, "diagnostics") orelse return null;
    if (message.kind_of(diagnostics) != .array) return null;
    return diagnostics;
}

fn context_only(message: *const json.Document, parameters: json.Node) Only {
    assert(@backingInt(parameters) < message.node_count);

    const context = message.member(parameters, "context") orelse return .every;
    const kinds = message.member(context, "only") orelse return .every;
    if (message.kind_of(kinds) != .array) return .every;

    var only: Only = .{ .fix_all = false, .quickfix = false };
    var items = message.items(kinds);

    for (0..items.remaining + 1) |_| {
        const requested = items.next() orelse break;

        if (lsp.kind_covers(message, requested, "quickfix")) only.quickfix = true;
        if (lsp.kind_covers(message, requested, "source.fixAll.tigerstyle")) only.fix_all = true;
    } else unreachable;

    return only;
}

fn selection_of(message: *const json.Document, parameters: json.Node) ?Selection {
    assert(@backingInt(parameters) < message.node_count);

    const held = message.member(parameters, "range") orelse return null;
    const range = lsp.range_read(message, held) orelse return null;
    const start = range.start;
    const end = range.end;

    const line_last = switch (std.math.order(end.line, start.line)) {
        .lt => return null,
        .eq => if (end.character < start.character) return null else end.line,
        .gt => if (end.character == 0) end.line - 1 else end.line,
    };

    assert(start.line <= line_last);

    return .{ .line_first = start.line, .line_last = line_last };
}

fn empty_respond(session: *Session, envelope: *const Envelope) Sender.WriteError!void {
    const writer = session.sender.respond_open(&envelope.id) catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(empty_write(writer));
}

fn empty_write(writer: *json.Writer) json.Writer.Error!void {
    try writer.array_begin();
    try writer.array_end();
}

fn offered_write(writer: *json.Writer, offered: *const Offered) json.Writer.Error!void {
    const document = offered.document;

    assert(offered.prefix.len > 0);
    assert(offered.selection.line_first <= offered.selection.line_last);

    try writer.array_begin();

    if (!offered.only.quickfix) {
        if (offered.only.fix_all) try fix_all_write(writer, document, offered.fixes);

        try writer.array_end();

        return;
    }

    var anchor: ?*const Diagnostic = null;
    var best_level: MatchLevel = .none;

    for (document.state.diagnostics.slice()) |*diagnostic| {
        if (!offered.selection.covers(document, diagnostic.span)) continue;
        const level = context_match_level(offered, diagnostic);
        const is_better = anchor == null or @backingInt(level) > @backingInt(best_level);

        if (is_better) {
            anchor = diagnostic;
            best_level = level;
        }

        try quickfix_write(writer, document, offered.fixes, diagnostic);
    }

    if (anchor) |held| {
        try suppress_targets_write(writer, offered, best_level);
        try suppress_file_write(writer, offered, held);
    }

    if (offered.only.fix_all) try fix_all_write(writer, document, offered.fixes);

    try writer.array_end();
}

fn suppress_targets_write(
    writer: *json.Writer,
    offered: *const Offered,
    wanted: MatchLevel,
) json.Writer.Error!void {
    const document = offered.document;

    assert(offered.prefix.len > 0);
    assert(document.state.diagnostics.count() > 0);

    var seen: [seen_actions_max]SeenAction = undefined;
    var seen_count: u32 = 0;

    for (document.state.diagnostics.slice()) |*diagnostic| {
        if (!offered.selection.covers(document, diagnostic.span)) continue;

        if (wanted != .none) {
            if (context_match_level(offered, diagnostic) != wanted) continue;
        }

        const code = Session.code_wire(diagnostic);
        if (code.len == 0) continue;

        const file_level = span_file_level(diagnostic.span);
        const line = if (file_level) 0 else document.file.point_of(diagnostic.span.offset).line;
        const entry: SeenAction = .{ .code = code, .file_level = file_level, .line = line };

        if (seen_action(seen[0..seen_count], &entry)) continue;

        if (seen_count < seen_actions_max) {
            seen[seen_count] = entry;
            seen_count += 1;
        }

        try suppress_finding_write(writer, offered, diagnostic);
    }
}

fn seen_action(seen: []const SeenAction, candidate: *const SeenAction) bool {
    assert(seen.len <= seen_actions_max);
    assert(candidate.code.len > 0);

    for (seen) |held| {
        if (held.file_level != candidate.file_level) continue;
        if (held.line != candidate.line) continue;
        if (std.mem.eql(u8, held.code, candidate.code)) return true;
    }

    return false;
}

fn context_match_level(offered: *const Offered, diagnostic: *const Diagnostic) MatchLevel {
    assert(offered.document.file.uri().len > 0);

    const listed = offered.context_diagnostics orelse return .none;
    const code = Session.code_wire(diagnostic);
    if (code.len == 0) return .none;

    const message = offered.message;
    const expected = offered.document.file.range_of(diagnostic.span);
    var items = message.items(listed);
    var best: MatchLevel = .none;

    for (0..items.remaining + 1) |_| {
        const item = items.next() orelse break;
        if (message.kind_of(item) != .object) continue;

        const source_node = message.member(item, "source");

        if (source_node) |held| {
            if (!message.text_is(held, Session.source)) continue;
        }

        const code_node = message.member(item, "code") orelse continue;
        if (!message.text_is(code_node, code)) continue;

        const range_node = message.member(item, "range") orelse {
            if (best == .none) best = .line;

            continue;
        };

        const range = lsp.range_read(message, range_node) orelse continue;
        if (!range_ordered(range)) continue;

        if (ranges_equal(&.{ .left = range, .right = expected })) return .exact;

        if (range.start.line == expected.start.line) {
            if (best == .none) best = .line;
        }
    } else unreachable;

    return best;
}

fn range_ordered(range: scylla.LineIndex.Range) bool {
    if (range.start.line < range.end.line) return true;
    if (range.start.line > range.end.line) return false;
    return range.start.character <= range.end.character;
}

fn ranges_equal(
    pair: *const struct { left: scylla.LineIndex.Range, right: scylla.LineIndex.Range },
) bool {
    assert(range_ordered(pair.left));
    assert(range_ordered(pair.right));

    return pair.left.start.line == pair.right.start.line and
        pair.left.start.character == pair.right.start.character and
        pair.left.end.line == pair.right.end.line and
        pair.left.end.character == pair.right.end.character;
}

fn quickfix_write(
    writer: *json.Writer,
    document: View,
    fixes: *const Fixes,
    diagnostic: *const Diagnostic,
) json.Writer.Error!void {
    assert(document.file.uri().len > 0);

    const fix = fixes.fix_of(diagnostic) orelse return;
    if (!fix.applicability.reaches(.safe)) return;

    assert(fix.applicability != .display_only);

    try writer.object_begin();
    try writer.key("title");
    try writer.string(fixes.title_of(&fix));
    try writer.key("kind");
    try writer.string("quickfix");
    try writer.key("edit");
    try edit_open(writer, document);

    for (fixes.edits_of(&fix)) |*edit| {
        try Session.text_edit_write(writer, document, edit.span, fixes.replacement_of(edit));
    }

    try edit_close(writer);
    try writer.object_end();
}

fn fix_all_write(writer: *json.Writer, document: View, fixes: *Fixes) json.Writer.Error!void {
    assert(document.file.uri().len > 0);

    if (fixes.edits_planned(document.file.text_bytes(), .safe).len == 0) return;

    try writer.object_begin();
    try writer.key("title");
    try writer.string("Fix all TigerStyle findings");
    try writer.key("kind");
    try writer.string("source.fixAll.tigerstyle");
    try writer.key("edit");
    try edit_open(writer, document);
    try Session.safe_edits_write(writer, document, fixes);
    try edit_close(writer);
    try writer.object_end();
}

fn suppress_finding_write(
    writer: *json.Writer,
    offered: *const Offered,
    diagnostic: *const Diagnostic,
) json.Writer.Error!void {
    const document = offered.document;

    assert(document.state.diagnostics.count() > 0);
    assert(offered.prefix.len > 0);

    const code = Session.code_wire(diagnostic);
    if (offered.registry.index_of(code) == null) return;

    if (span_file_level(diagnostic.span)) {
        return suppress_file_finding_write(writer, offered, diagnostic, code);
    }

    const line = document.file.point_of(diagnostic.span.offset).line;
    const placement = line_placement(document, code, line) orelse return;
    var title_buffer: [title_bytes_max]u8 = undefined;

    const title = std.mem.print(
        &title_buffer,
        "Suppress {s} on its line",
        .{code},
    ) catch |err| switch (err) {
        error.NoSpaceLeft => "Suppress this finding on its line",
    };

    try suppress_action_open(writer, document, diagnostic, title);

    if (offered.deferred) {
        try data_write(writer, document, &.{ .code = code, .kind = kind_line }, line);
        try writer.object_end();

        return;
    }

    const directive: Directive = .{ .code = code, .prefix = offered.prefix };

    try writer.key("edit");
    try suppress_line_edit(writer, document, &directive, placement);
    try writer.object_end();
}

fn suppress_file_finding_write(
    writer: *json.Writer,
    offered: *const Offered,
    diagnostic: *const Diagnostic,
    code: []const u8,
) json.Writer.Error!void {
    const document = offered.document;

    assert(span_file_level(diagnostic.span));
    assert(code.len > 0);

    const placement = file_placement(document, code) orelse return;
    var title_buffer: [title_bytes_max]u8 = undefined;

    const title = std.mem.print(
        &title_buffer,
        "Suppress {s} in this file",
        .{code},
    ) catch |err| switch (err) {
        error.NoSpaceLeft => "Suppress this finding in this file",
    };

    try suppress_action_open(writer, document, diagnostic, title);

    if (offered.deferred) {
        try data_write(writer, document, &.{ .code = code, .kind = kind_file }, 0);
        try writer.object_end();

        return;
    }

    try writer.key("edit");

    switch (placement) {
        .extend => |payload| {
            const directive: Directive = .{ .code = code, .prefix = offered.prefix };

            try suppress_line_edit(writer, document, &directive, .{ .extend = payload });
        },
        .insert => {
            try suppress_file_edit(writer, document, &.{ .codes = code, .prefix = offered.prefix });
        },
    }

    try writer.object_end();
}

fn file_placement(document: View, code: []const u8) ?FilePlacement {
    assert(code.len > 0);

    const state = document.state;
    if (!state.placement_known) return null;

    if (state.directive_file()) |directive| {
        const payload = directive.payload.text(document.file.text_bytes());
        if (payload_contains(&.{ .code = code, .payload = payload })) return null;
        return .{ .extend = directive.payload };
    }

    if (state.directives_room == 0) return null;
    return .insert;
}

fn suppress_file_write(
    writer: *json.Writer,
    offered: *const Offered,
    diagnostic: *const Diagnostic,
) json.Writer.Error!void {
    const document = offered.document;

    assert(document.state.diagnostics.count() > 0);
    assert(offered.prefix.len > 0);

    try suppress_action_open(writer, document, diagnostic, "Suppress every finding in this file");

    if (offered.deferred) {
        try data_write(writer, document, &.{ .code = "*", .kind = kind_file }, 0);
        try writer.object_end();

        return;
    }

    try writer.key("edit");
    try suppress_file_edit(writer, document, &.{ .codes = "*", .prefix = offered.prefix });
    try writer.object_end();
}

fn suppress_action_open(
    writer: *json.Writer,
    document: View,
    diagnostic: *const Diagnostic,
    title: []const u8,
) json.Writer.Error!void {
    assert(document.state.diagnostics.count() > 0);
    assert(title.len > 0);

    try writer.object_begin();
    try writer.key("title");
    try writer.string(title);
    try writer.key("kind");
    try writer.string("quickfix");
    try diagnostics_write(writer, document, diagnostic);
}

fn data_write(
    writer: *json.Writer,
    document: View,
    options: *const struct { code: []const u8, kind: []const u8 },
    line: u32,
) json.Writer.Error!void {
    assert(document.file.uri().len > 0);
    assert(line < document.file.line_count());
    assert(options.kind.len > 0);

    try writer.key("data");
    try writer.object_begin();
    try writer.key("kind");
    try writer.string(options.kind);
    try writer.key("line");
    try writer.integer(line);
    try writer.key("rule");
    try writer.string(options.code);
    try writer.key("uri");
    try writer.string(document.file.uri());
    try writer.object_end();
}

fn diagnostics_write(
    writer: *json.Writer,
    document: View,
    diagnostic: *const Diagnostic,
) json.Writer.Error!void {
    assert(document.state.diagnostics.count() > 0);

    try writer.key("diagnostics");
    try writer.array_begin();
    try Session.diagnostic_write(writer, document, diagnostic);
    try writer.array_end();
}

fn line_placement(document: View, code: []const u8, line: u32) ?Placement {
    assert(line < document.file.line_count());
    assert(code.len > 0);

    const state = document.state;
    if (!state.placement_known) return null;

    if (state.directive_covering(line)) |directive| {
        const payload = directive.payload.text(document.file.text_bytes());
        if (payload_contains(&.{ .code = code, .payload = payload })) return null;

        return .{ .extend = directive.payload };
    }

    if (comment_run_bounds(document, line)) |bounds| {
        if (comment_run_needs_wrap(document, bounds, code)) {
            if (state.directives_room < 2) return null;
            return .{ .wrap = bounds };
        }
    }

    if (trailing_allowed(document, line)) {
        if (state.directives_room == 0) return null;

        const text = document.file.text_bytes();

        return .{ .trailing = document.file.lines_index().line_span(line, text).end() };
    }

    if (precede_allowed(document, line)) {
        if (!opening_holds_findings(document, line)) {
            if (state.directives_room == 0) return null;
            return .{ .own_line = line };
        }
    }

    if (state.directives_room < 2) return null;

    const bounds = wrap_bounds(document, line) orelse return null;

    return .{ .wrap = bounds };
}

fn trailing_allowed(document: View, line: u32) bool {
    assert(line < document.file.line_count());
    assert(document.state.placement_known);

    const state = document.state;

    if (line == 0) {
        if (line_shebang(document)) return false;
    }

    if (state.directive_touching(line)) return false;
    if (state.terminator_joined(line)) return false;
    if (state.terminator_enclosed(line)) return false;
    if (state.line_ends_in_children(line)) return false;

    return !state.trailer_blocked(line);
}

fn precede_allowed(document: View, line: u32) bool {
    assert(line < document.file.line_count());
    assert(document.state.placement_known);

    if (line <= 1) {
        if (cookie_line_of(document, document.file.text_bytes()) == 1) return false;
    }

    if (line == 0) return !line_shebang(document);
    if (document.state.terminator_enclosed(line - 1)) return false;

    return !document.state.terminator_joined(line - 1);
}

fn opening_holds_findings(document: View, line: u32) bool {
    assert(line < document.file.line_count());
    assert(document.state.placement_known);

    const lines = document.file.lines_index();
    const total = document.file.line_count();
    if (line + 1 >= total) return false;
    if (precede_allowed(document, line + 1)) return false;

    var last = line + 1;

    for (0..total - line - 1) |_| {
        if (last + 1 >= total) break;
        if (precede_allowed(document, last + 1)) break;

        last += 1;
    }

    for (document.state.diagnostics.slice()) |*held| {
        if (span_file_level(held.span)) continue;
        if (Session.code_wire(held).len == 0) continue;

        const target = lines.line_of(held.span.offset);
        if (target <= line) continue;
        if (target <= last) return true;
        break;
    }

    return false;
}

fn wrap_bounds(document: View, line: u32) ?Bounds {
    assert(line < document.file.line_count());
    assert(document.state.placement_known);

    const total = document.file.line_count();
    var first = line;

    for (0..line + 1) |_| {
        if (first == 0) break;

        if (precede_allowed(document, first)) {
            if (!document.state.directive_preceding(first)) break;
        }

        first -= 1;
    }

    if (!precede_allowed(document, first)) return null;

    var last = line;

    for (0..total - line) |_| {
        if (last + 1 >= total) break;
        if (precede_allowed(document, last + 1)) break;

        last += 1;
    }

    assert(first <= line);
    assert(line <= last);

    return .{ .first = first, .last = last };
}

fn comment_prefix_of(document: View) []const u8 {
    assert(document.file.line_count() > 0);

    const language = document.state.language orelse return "//";
    const prefix = Grammar.of(language).comment_prefix;

    assert(prefix.len > 0);

    return prefix;
}

fn comment_has_directive_word(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    for (words) |word| {
        if (std.mem.find(u8, text, word) != null) return true;
    }

    return false;
}

fn comment_run_line(document: View, line: u32) bool {
    assert(line < document.file.line_count());
    assert(document.state.placement_known);

    const state = document.state;
    const text = document.file.text_bytes();

    if (line == 0) {
        if (line_shebang(document)) return false;
    }

    if (cookie_line_of(document, text)) |cookie| {
        if (line == cookie) return false;
    }

    if (state.directive_touching(line)) return false;
    if (state.terminator_enclosed(line)) return false;
    if (state.line_starts_in_children(line)) return false;

    if (line > 0) {
        if (state.terminator_enclosed(line - 1)) return false;
    }

    const prefix = comment_prefix_of(document);
    const span = document.file.lines_index().line_span(line, text);
    const trimmed = std.mem.trimStart(u8, span.text(text), scan.ascii_whitespace);
    if (!std.mem.startsWith(u8, trimmed, prefix)) return false;
    return !comment_has_directive_word(trimmed);
}

fn comment_run_bounds(document: View, line: u32) ?Bounds {
    assert(line < document.file.line_count());
    assert(document.state.placement_known);

    if (!comment_run_line(document, line)) return null;

    const total = document.file.line_count();
    var first = line;

    for (0..line) |_| {
        if (first == 0) break;
        if (!comment_run_line(document, first - 1)) break;

        first -= 1;
    }

    var last = line;

    for (0..total - line) |_| {
        if (last + 1 >= total) break;
        if (!comment_run_line(document, last + 1)) break;

        last += 1;
    }

    if (first == last) return null;

    for (0..first) |_| {
        if (first == 0) break;

        if (precede_allowed(document, first)) {
            if (!document.state.directive_preceding(first)) break;
        }

        first -= 1;
    }

    if (!precede_allowed(document, first)) return null;

    assert(first <= line);
    assert(line <= last);

    return .{ .first = first, .last = last };
}

fn comment_run_needs_wrap(document: View, bounds: Bounds, code: []const u8) bool {
    assert(bounds.first < bounds.last);
    assert(bounds.last < document.file.line_count());

    if (std.mem.eql(u8, code, comment_form_code)) return true;

    const lines = document.file.lines_index();

    for (document.state.diagnostics.slice()) |*held| {
        if (span_file_level(held.span)) continue;
        if (!std.mem.eql(u8, Session.code_wire(held), comment_form_code)) continue;

        const target = lines.line_of(held.span.offset);

        if (target >= bounds.first) {
            if (target <= bounds.last) return true;
        }
    }

    return false;
}

fn span_file_level(span: Span) bool {
    assert(span.length <= std.math.maxInt(u32) - span.offset);

    if (span.offset != 0) return false;
    return span.length == 0;
}

fn line_shebang(document: View) bool {
    assert(document.file.line_count() > 0);

    const text = document.file.text_bytes();
    const line_zero = document.file.lines_index().line_span(0, text).text(text);

    return std.mem.startsWith(u8, line_zero, "#!");
}

fn payload_contains(options: *const struct { code: []const u8, payload: []const u8 }) bool {
    assert(options.code.len > 0);
    assert(options.payload.len <= std.math.maxInt(u32));

    var parts = std.mem.tokenizeAny(u8, options.payload, ", \t\n\r");

    for (0..options.payload.len + 1) |_| {
        const part = parts.next() orelse return false;
        if (std.mem.eql(u8, part, options.code)) return true;
    }

    unreachable;
}

fn suppress_line_edit(
    writer: *json.Writer,
    document: View,
    directive: *const Directive,
    placement: Placement,
) json.Writer.Error!void {
    assert(document.file.uri().len > 0);
    assert(directive.code.len > 0);
    assert(placement_valid(document, placement));

    const insertions = insertions_of(document, directive, placement);

    try edit_open(writer, document);

    for (insertions.slice()) |*insertion| {
        const range = document.file.range_of(.{ .offset = insertion.offset, .length = 0 });

        try writer.object_begin();
        try writer.key("range");
        try lsp.range_write(writer, range);
        try writer.key("newText");
        try writer.string_begin();

        for (insertion.text_parts()) |part| try writer.string_part(part);

        try writer.string_end();
        try writer.object_end();
    }

    try edit_close(writer);
}

fn insertions_of(document: View, directive: *const Directive, placement: Placement) Insertions {
    assert(directive.code.len > 0);
    assert(directive.prefix.len > 0);
    assert(placement_valid(document, placement));

    const trailing_gap: []const u8 = if (document.state.language == .zig) " " else "  ";

    return switch (placement) {
        .extend => |payload| .one(&Insertion.of(
            document,
            payload.end(),
            &.{ ", ", directive.code },
        )),
        .own_line => |line| .one(&insertion_own_line(document, directive, line)),
        .trailing => |offset| .one(&insertion_directive(document, offset, directive, &.{
            .indent = trailing_gap,
            .marker = marker_line,
        })),
        .wrap => |bounds| insertions_wrap(document, directive, bounds),
    };
}

fn placement_valid(document: View, placement: Placement) bool {
    const count = document.file.line_count();
    const length = document.file.text_count();

    return switch (placement) {
        .extend => |payload| payload.offset <= length and payload.length <= length,
        .own_line => |line| line < count,
        .trailing => |offset| offset <= length,
        .wrap => |bounds| bounds.first <= bounds.last and bounds.last < count,
    };
}

fn insertion_own_line(document: View, directive: *const Directive, line: u32) Insertion {
    assert(line < document.file.line_count());
    assert(directive.code.len > 0);

    const text = document.file.text_bytes();
    const span = document.file.lines_index().line_span(line, text);
    const placed = directive.at(document, line);
    const indent = indent_of(span.text(text), directive_width(&placed, marker_line));

    return insertion_directive(document, span.offset, &placed, &.{
        .ending = line_ending_at(document, line),
        .indent = indent,
        .marker = marker_line,
    });
}

fn insertions_wrap(document: View, directive: *const Directive, bounds: Bounds) Insertions {
    assert(bounds.first <= bounds.last);
    assert(bounds.last < document.file.line_count());
    assert(directive.code.len > 0);

    const lines = document.file.lines_index();
    const text = document.file.text_bytes();
    const span_first = lines.line_span(bounds.first, text);
    const span_last = lines.line_span(bounds.last, text);
    const terminated_last = lines.line_span_terminated(bounds.last, text);
    const ending = line_ending_at(document, bounds.first);
    const opening = directive.at(document, bounds.first);
    const closing = directive.at(document, bounds.last + 1);
    const indent = indent_of(span_first.text(text), directive_width(&opening, marker_disable));
    const lead = if (span_last.end() == terminated_last.end()) ending else "";

    assert(span_first.offset <= terminated_last.end());

    const disable = insertion_directive(document, span_first.offset, &opening, &.{
        .ending = ending,
        .indent = indent,
        .marker = marker_disable,
    });

    const enable = insertion_directive(document, terminated_last.end(), &closing, &.{
        .ending = ending,
        .indent = indent,
        .lead = lead,
        .marker = marker_enable,
    });

    return .{ .count = 2, .items = .{ disable, enable } };
}

fn insertion_directive(
    document: View,
    offset: u32,
    directive: *const Directive,
    layout: *const struct {
        ending: []const u8 = "",
        indent: []const u8,
        lead: []const u8 = "",
        marker: []const u8,
    },
) Insertion {
    assert(offset <= document.file.text_count());
    assert(directive.code.len > 0);
    assert(layout.marker.len > 0);

    return .of(document, offset, &.{
        layout.lead,
        layout.indent,
        directive.prefix,
        " ",
        layout.marker,
        " ",
        directive.code,
        directive.suffix,
        layout.ending,
    });
}

fn directive_width(directive: *const Directive, marker: []const u8) u32 {
    assert(directive.code.len > 0);
    assert(marker.len > 0);

    const words_width = directive.prefix.len + 1 + marker.len + 1 + directive.code.len;
    const width = words_width + directive.suffix.len;

    assert(width <= std.math.maxInt(u32));

    return @intCast(width);
}

fn indent_of(content: []const u8, width: u32) []const u8 {
    assert(width > 0);
    assert(content.len <= std.math.maxInt(u32));

    var spaces: u32 = 0;

    for (content) |byte| {
        if (byte != ' ') break;

        spaces += 1;
    }

    const aligned = spaces - spaces % indent_columns;

    assert(aligned % indent_columns == 0);

    if (aligned + width > own_line_columns_max) return "";

    return indent_run[0..aligned];
}

fn line_ending_at(document: View, line: u32) []const u8 {
    assert(line < document.file.line_count());
    assert(document.file.text_count() <= std.math.maxInt(u32));

    const own = terminator_of(document, line);
    if (own.len > 0) return own;
    if (line == 0) return "\n";

    const above = terminator_of(document, line - 1);
    if (above.len > 0) return above;

    return "\n";
}

fn terminator_of(document: View, line: u32) []const u8 {
    assert(line < document.file.line_count());
    assert(document.file.text_count() <= std.math.maxInt(u32));

    const lines = document.file.lines_index();
    const text = document.file.text_bytes();
    const span = lines.line_span(line, text);
    const terminated = lines.line_span_terminated(line, text);

    assert(span.end() <= terminated.end());

    return text[span.end()..terminated.end()];
}

fn line_ending_of(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const newline = std.mem.findScalar(u8, text, '\n') orelse return "\n";

    if (newline > 0) {
        if (text[newline - 1] == '\r') return "\r\n";
    }

    return "\n";
}

fn file_header_lines(document: View, text: []const u8) u32 {
    assert(document.file.line_count() > 0);
    assert(text.len <= std.math.maxInt(u32));

    const line_zero = document.file.lines_index().line_span(0, text).text(text);
    var header_lines: u32 = if (std.mem.startsWith(u8, line_zero, "#!")) 1 else 0;

    if (cookie_line_of(document, text)) |line| header_lines = @max(header_lines, line + 1);

    assert(header_lines <= 2);

    return header_lines;
}

fn cookie_line_of(document: View, text: []const u8) ?u32 {
    assert(document.file.line_count() > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (document.state.language != .python) return null;

    const declared = scylla.python.encoding.declaration(text);
    if (declared.name.length == 0) return null;

    const line = document.file.lines_index().line_of(declared.name.offset);

    assert(line <= 1);

    return line;
}

pub fn suppress_file_edit(
    writer: *json.Writer,
    document: View,
    options: *const struct { codes: []const u8, prefix: []const u8 },
) json.Writer.Error!void {
    assert(document.file.uri().len > 0);
    assert(options.prefix.len > 0);

    const text = document.file.text_bytes();
    const header_lines = file_header_lines(document, text);
    const append_at_end = header_lines >= document.file.line_count();

    const offset: u32 = if (header_lines == 0)
        scan.mark_width(text)
    else if (append_at_end)
        document.file.text_count()
    else
        document.file.line_start_offset(header_lines);

    assert(offset <= document.file.text_count());

    try edit_open(writer, document);
    try writer.object_begin();
    try writer.key("range");
    try lsp.range_write(writer, document.file.range_of(.{ .offset = offset, .length = 0 }));
    try writer.key("newText");
    try writer.string_begin();

    const ending = line_ending_of(text);

    if (append_at_end) try writer.string_part(ending);

    try writer.string_part(options.prefix);
    try writer.string_part(" tigerstyle-file-ignore: ");
    try writer.string_part(options.codes);
    try writer.string_part(ending);
    try writer.string_end();
    try writer.object_end();
    try edit_close(writer);
}

fn edit_open(writer: *json.Writer, document: View) json.Writer.Error!void {
    assert(document.file.uri().len > 0);

    try writer.object_begin();
    try writer.key("changes");
    try writer.object_begin();
    try writer.key(document.file.uri());
    try writer.array_begin();
}

fn edit_close(writer: *json.Writer) json.Writer.Error!void {
    try writer.array_end();
    try writer.object_end();
    try writer.object_end();
}

pub fn code_action_resolve(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    if (!envelope.id.is_request()) return;

    const parameters = envelope.parameters orelse {
        return session.sender.respond_null(&envelope.id) catch |err| session.sender.dropped(err);
    };

    var resolved: Resolved = .{
        .action = action_of(message, parameters),
        .message = message,
        .target = null,
    };

    if (resolved.action.data) |data| {
        if (payload_of(message, data)) |payload| {
            resolved.target = target_of(session, message, payload);
        }
    }

    const writer = session.sender.respond_open(&envelope.id) catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(resolved_write(writer, &resolved));
}

fn action_of(message: *const json.Document, parameters: json.Node) Action {
    assert(@backingInt(parameters) < message.node_count);

    if (message.kind_of(parameters) != .object) return .empty;

    return .{
        .data = message.member(parameters, "data"),
        .diagnostics = message.member(parameters, "diagnostics"),
        .kind = message.member(parameters, "kind"),
        .title = message.member(parameters, "title"),
    };
}

fn payload_of(message: *const json.Document, data: json.Node) ?Payload {
    assert(@backingInt(data) < message.node_count);

    const named = message.member(data, "kind") orelse return null;

    const file = file: {
        if (message.text_is(named, kind_file)) break :file true;
        if (message.text_is(named, kind_line)) break :file false;
        return null;
    };

    const line = message.member(data, "line") orelse return null;
    const rule = message.member(data, "rule") orelse return null;
    const uri = message.member(data, "uri") orelse return null;
    if (message.kind_of(uri) != .string) return null;
    if (message.kind_of(rule) != .string) return null;

    const line_number = message.unsigned_of(line) orelse return null;
    const decoded = message.text_of(rule) orelse return null;
    if (decoded.len > scylla.limits.rule_code_bytes_max) return null;

    var payload: Payload = .{
        .file = file,
        .line = std.math.cast(u32, line_number) orelse return null,
        .rule_bytes = undefined,
        .rule_length = 0,
        .uri = uri,
    };

    @memcpy(payload.rule_bytes[0..decoded.len], decoded);
    payload.rule_length = @intCast(decoded.len);

    return payload;
}

fn target_of(session: *Session, message: *const json.Document, payload: Payload) ?Target {
    assert(message.kind_of(payload.uri) == .string);

    const handle = session.documents.find_text(message, payload.uri) orelse return null;
    const document = session.documents.get(handle);
    if (document.state.desynced) return null;

    const known = session.rules.registry.index_of(payload.rule()) != null;

    if (!payload.file) {
        if (payload.line >= document.file.line_count()) return null;
        if (!known) return null;
    }

    return .{
        .document = document,
        .known = known,
        .payload = payload,
        .prefix = session.prefix_of(handle),
    };
}

fn resolved_write(writer: *json.Writer, resolved: *const Resolved) json.Writer.Error!void {
    const action = resolved.action;

    const fields = [_]struct { []const u8, ?json.Node }{
        .{ "title", action.title },
        .{ "kind", action.kind },
        .{ "diagnostics", action.diagnostics },
        .{ "data", action.data },
    };

    try writer.object_begin();

    for (fields) |field| {
        const held = field[1] orelse continue;

        try writer.key(field[0]);
        try writer.raw(resolved.message.source_of(held));
    }

    if (resolved.target) |target| try target_edit_write(writer, &target);

    try writer.object_end();
}

fn target_edit_write(writer: *json.Writer, target: *const Target) json.Writer.Error!void {
    assert(target.prefix.len > 0);

    const rule = target.payload.rule();

    if (target.payload.file) {
        if (target.known) {
            const placement = file_placement(target.document, rule) orelse return;

            try writer.key("edit");

            switch (placement) {
                .extend => |payload| {
                    const directive: Directive = .{ .code = rule, .prefix = target.prefix };

                    return suppress_line_edit(
                        writer,
                        target.document,
                        &directive,
                        .{ .extend = payload },
                    );
                },
                .insert => {
                    return suppress_file_edit(writer, target.document, &.{
                        .codes = rule,
                        .prefix = target.prefix,
                    });
                },
            }
        }

        try writer.key("edit");

        return suppress_file_edit(writer, target.document, &.{
            .codes = "*",
            .prefix = target.prefix,
        });
    }

    assert(target.known);

    const placement = line_placement(target.document, rule, target.payload.line) orelse return;
    const directive: Directive = .{ .code = rule, .prefix = target.prefix };

    try writer.key("edit");
    try suppress_line_edit(writer, target.document, &directive, placement);
}

fn planner_compare(document: *Document, analysis: *Analysis, tally: *Tally) !u32 {
    assert(document.state.placement_known);
    assert(document.state.language != null);

    const prefix = Grammar.of(document.state.language.?).comment_prefix;
    const lines = document.file.lines_index();
    const view = document.view();
    var compared: u32 = 0;

    try std.testing.expectEqual(@as(u32, 0), planner_run(document, analysis, prefix));

    for (document.state.diagnostics.slice()) |*held| {
        if (span_file_level(held.span)) continue;
        if (Session.code_wire(held).len == 0) continue;

        const placement = line_placement(view, held.code, lines.line_of(held.span.offset));
        const fix = analysis.fixes.fix_of(held);

        tally.record(placement);
        compared += 1;

        const found = placement orelse {
            try std.testing.expect(fix == null);

            continue;
        };

        const planned = fix orelse return error.TestUnexpectedResult;
        const directive: Directive = .{ .code = held.code, .prefix = prefix };
        const insertions = insertions_of(view, &directive, found);

        try planner_expect(&analysis.fixes, &planned, &insertions);
    }

    assert(compared <= document.state.diagnostics.count());

    return compared;
}

fn planner_run(document: *Document, analysis: *Analysis, prefix: []const u8) u32 {
    assert(document.state.placement_known);
    assert(prefix.len > 0);

    const language = document.state.language.?;
    const scripted = language == .javascript or language == .typescript;

    if (scripted) {
        const front = analysis.fronts.front(language);

        if (jsx.present(front)) {
            return jsx_suppress.plan(&.{
                .diagnostics = &document.state.diagnostics,
                .fixes = &analysis.fixes,
                .front = front,
                .lines = document.file.lines_index(),
                .source = document.file.text_bytes(),
                .suppressions = &analysis.suppressions,
                .tokens = analysis.tokens.const_slice(),
                .unnamed = Analysis.code_unnamed,
            });
        }
    }

    return analysis.suppressions_plan(document.entry(), prefix);
}

fn planner_expect(
    fixes: *const Fixes,
    planned: *const Fixes.Fix,
    insertions: *const Insertions,
) !void {
    assert(planned.edit_count > 0);
    assert(insertions.count > 0);
    assert(insertions.count <= insertions.items.len);

    const edits = fixes.edits_of(planned);

    try std.testing.expectEqual(insertions.count, edits.len);

    for (edits, insertions.slice()) |*edit, *insertion| {
        var buffer: [256]u8 = undefined;
        var length: usize = 0;

        for (insertion.text_parts()) |part| {
            @memcpy(buffer[length..][0..part.len], part);
            length += part.len;
        }

        try std.testing.expectEqual(insertion.offset, edit.span.offset);
        try std.testing.expectEqual(0, edit.span.length);
        try std.testing.expectEqualStrings(fixes.replacement_of(edit), buffer[0..length]);
    }
}

test "a line placement inserts what the suppression planner inserts" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS012").?);

    var tally: Tally = .{};

    for (planned_samples) |sample| {
        const crlf = try std.mem.replaceOwned(u8, gpa, sample.source, "\n", "\r\n");
        defer gpa.free(crlf);

        for ([_][]const u8{ sample.source, crlf }) |source| {
            document.reset();

            try document.file.uri_set(sample.uri);
            try document.file.text_replace(source);
            document.state.language = sample.language;

            analysis.run(document.entry(), &rules, &settings);

            try std.testing.expect(document.state.placement_known);

            const checked = try planner_compare(&document, &analysis, &tally);

            try std.testing.expect(checked > 0);
        }
    }

    try std.testing.expect(tally.extend > 0);
    try std.testing.expect(tally.own_line > 0);
    try std.testing.expect(tally.refused > 0);
    try std.testing.expect(tally.trailing > 0);
    try std.testing.expect(tally.wrap > 0);
}

const Planned = struct {
    language: scylla.Language,
    source: []const u8,
    uri: []const u8,
};

const Tally = struct {
    extend: u32 = 0,
    own_line: u32 = 0,
    refused: u32 = 0,
    trailing: u32 = 0,
    wrap: u32 = 0,

    fn record(tally: *Tally, placement: ?Placement) void {
        const before = tally.extend + tally.own_line + tally.refused + tally.trailing + tally.wrap;

        assert(before < std.math.maxInt(u32));

        const held = placement orelse {
            tally.refused += 1;

            return;
        };

        switch (held) {
            .extend => tally.extend += 1,
            .own_line => tally.own_line += 1,
            .trailing => tally.trailing += 1,
            .wrap => tally.wrap += 1,
        }
    }
};

const planned_wide: [101]u8 = @splat('w');

const planned_samples = [_]Planned{
    .{
        .language = .python,
        .source = "value = \"" ++ planned_wide ++ "\"\n" ++
            "# " ++ planned_wide ++ "\n" ++
            "total = 1  # note -- " ++ planned_wide ++ "\n" ++
            "other = 2  # tigerstyle-ignore: TS005 " ++ planned_wide ++ "\n" ++
            "# tigerstyle-ignore: TS005\n" ++
            "after = \"" ++ planned_wide ++ "\"\n" ++
            "joined = 1  # note \\\n" ++
            "# " ++ planned_wide ++ "\n",
        .uri = "a.py",
    },
    .{
        .language = .python,
        .source = "def helper():\n    \"\"\"Summary " ++ planned_wide ++ "\n\n" ++
            "    More " ++ planned_wide ++ "\n    \"\"\"\n" ++
            "    total = 1 + \\\n        " ++ planned_wide ++ " + \\\n        3\n" ++
            "    return total\n",
        .uri = "b.py",
    },
    .{
        .language = .python,
        .source = "#!/usr/bin/env python3 " ++ planned_wide ++ "\n" ++
            "def helper():\n    # tigerstyle-ignore: TS005\n    \"\"\"Inner\n" ++
            "    " ++ planned_wide ++ "\n    \"\"\"\n    return 1\n",
        .uri = "c.py",
    },
    .{
        .language = .rust,
        .source = "/// " ++ planned_wide ++ "\n" ++
            "pub fn first() -> usize {\n" ++
            "    let text = r#\"one\n" ++ planned_wide ++ "\ntwo\"#;\n" ++
            "    /* block\n    " ++ planned_wide ++ "\n    */\n" ++
            "    let value = 1; // note -- " ++ planned_wide ++ "\n" ++
            "    let other = 2; // plain " ++ planned_wide ++ "\n" ++
            "    text.len() + value + other\n}\n",
        .uri = "d.rs",
    },
    .{
        .language = .go,
        .source = "package main\n\n// " ++ planned_wide ++ "\n" ++
            "func main() {\n\ttext := `one\n" ++ planned_wide ++ "\ntwo`\n" ++
            "\tvalue := \"" ++ planned_wide ++ "\"\n\t_ = text + value\n}\n",
        .uri = "e.go",
    },
    .{
        .language = .javascript,
        .source = "const text = `one\n" ++ planned_wide ++ "\ntwo`;\n" ++
            "const value = \"" ++ planned_wide ++ "\"; // note -- reason\n" ++
            "/* " ++ planned_wide ++ " */\n",
        .uri = "f.js",
    },
    .{
        .language = .typescript,
        .source = "const value: string = \"" ++ planned_wide ++ "\";\n" ++
            "// tigerstyle-ignore: TS005\nconst other: string = `one\n" ++ planned_wide ++ "`;\n",
        .uri = "g.ts",
    },
    .{
        .language = .python,
        .source = "value = f\"{\n    " ++ planned_wide ++ "\n}\"\n",
        .uri = "i.py",
    },
    .{
        .language = .zig,
        .source = "const text =\n    \\\\" ++ planned_wide ++ "\n;\n" ++
            "pub fn main() void {\n    _ = text; // " ++ planned_wide ++ "\n}\n",
        .uri = "h.zig",
    },
};

const planned_jsx = "const first = (\n" ++
    "    <main title=\"" ++ planned_wide ++ "\">\n" ++
    "        <Item name=\"" ++ planned_wide ++ "\" />\n" ++
    "        <p>\n" ++
    "            one\n" ++
    "            " ++ planned_wide ++ "\n" ++
    "            three {value} " ++ planned_wide ++ "\n" ++
    "        </p>\n" ++
    "        {call(\n" ++
    "            \"" ++ planned_wide ++ "\",\n" ++
    "            <b>\n" ++
    "                {\"" ++ planned_wide ++ "\"}\n" ++
    "            </b>,\n" ++
    "        )}\n" ++
    "        <Item\n" ++
    "            name=\"" ++ planned_wide ++ "\"\n" ++
    "        />\n" ++
    "        {`one\n" ++ planned_wide ++ "\n`}\n" ++
    "    </main>\n" ++
    ");\n" ++
    "const second = <>\n" ++
    "    <Item name=\"" ++ planned_wide ++ "\" />\n" ++
    "</>;\n" ++
    "const third = \"" ++ planned_wide ++ "\";\n";

const planned_jsx_samples = [_]Planned{
    .{ .language = .javascript, .source = planned_jsx, .uri = "j.jsx" },
    .{ .language = .typescript, .source = planned_jsx, .uri = "k.tsx" },
};

test "a line placement inside JSX children matches the planner and suppresses the finding" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS012").?);
    settings.rules.insert(rules.registry.index_of("TS050").?);

    var tally: Tally = .{};

    for (planned_jsx_samples) |sample| {
        const crlf = try std.mem.replaceOwned(u8, gpa, sample.source, "\n", "\r\n");
        defer gpa.free(crlf);

        for ([_][]const u8{ sample.source, crlf }) |source| {
            document.reset();

            try document.file.uri_set(sample.uri);
            try document.file.text_replace(source);
            document.state.language = sample.language;

            analysis.run(document.entry(), &rules, &settings);

            const front = analysis.fronts.front(sample.language);

            try children_expect(&document, front);

            const checked = try planner_compare(&document, &analysis, &tally);

            try std.testing.expect(checked >= 8);
            try suppressed_expect(gpa, &document, &analysis, &rules, &settings);
        }
    }

    try std.testing.expect(tally.own_line > 0);
    try std.testing.expect(tally.trailing > 0);
    try std.testing.expect(tally.wrap > 0);
}

fn children_expect(document: *const Document, front: *const scylla.Front) !void {
    assert(document.state.placement_known);
    assert(front.node_count() > 0);

    const lines = document.file.lines_index();
    const text = document.file.text_bytes();
    var inside: u32 = 0;

    for (0..lines.count()) |index| {
        const line: u32 = @intCast(index);
        const starts = jsx.in_children(front, lines.line_start(line));
        const ends = jsx.in_children(front, lines.line_span(line, text).end());

        try std.testing.expectEqual(starts, document.state.line_starts_in_children(line));
        try std.testing.expectEqual(ends, document.state.line_ends_in_children(line));

        if (starts) inside += 1;
    }

    try std.testing.expect(inside > 0);
}

fn suppressed_expect(
    gpa: std.mem.Allocator,
    document: *Document,
    analysis: *Analysis,
    rules: *const Rules,
    settings: *const Settings,
) !void {
    const source = try gpa.dupe(u8, document.file.text_bytes());
    defer gpa.free(source);

    const count = document.state.diagnostics.count();

    for (0..count) |position| {
        document.state.analysis_clear();
        try document.file.text_replace(source);
        analysis.run(document.entry(), rules, settings);

        try std.testing.expectEqual(count, document.state.diagnostics.count());

        const held = document.state.diagnostics.slice()[position];
        const view = document.view();
        const line = document.file.lines_index().line_of(held.span.offset);
        const placement = line_placement(view, held.code, line) orelse continue;
        const directive: Directive = .{ .code = held.code, .prefix = "//" };
        const insertions = insertions_of(view, &directive, placement);
        var edited: std.ArrayList(u8) = .empty;
        defer edited.deinit(gpa);

        var copied: u32 = 0;

        for (insertions.slice()) |*insertion| {
            try edited.appendSlice(gpa, source[copied..insertion.offset]);
            for (insertion.text_parts()) |part| try edited.appendSlice(gpa, part);

            copied = insertion.offset;
        }

        try edited.appendSlice(gpa, source[copied..]);

        document.state.analysis_clear();
        try document.file.text_replace(edited.items);
        analysis.run(document.entry(), rules, settings);

        try std.testing.expect(document.state.placement_known);
        try std.testing.expect(document.state.diagnostics.count() < count);

        for (document.state.diagnostics.slice()) |*kept| {
            try std.testing.expectEqualStrings("TS012", kept.code);
        }
    }
}

test "a comment run with TS031 wraps the run identically in actions and planner" {
    const gpa = std.testing.allocator;
    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    var settings: Settings = .default;

    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS031").?);

    var tally: Tally = .{};

    const runs = [_]Planned{
        .{
            .language = .zig,
            .source = "// first.\n// second\npub fn f() void {}\n",
            .uri = "run.zig",
        },
        .{
            .language = .python,
            .source = "# first.\n# second\ndef f():\n    return 1\n",
            .uri = "run.py",
        },
    };

    for (runs) |sample| {
        document.reset();

        try document.file.uri_set(sample.uri);
        try document.file.text_replace(sample.source);
        document.state.language = sample.language;

        analysis.run(document.entry(), &rules, &settings);

        const checked = try planner_compare(&document, &analysis, &tally);

        try std.testing.expectEqual(@as(u32, 3), checked);
    }

    try std.testing.expectEqual(@as(u32, 6), tally.wrap);
}

test "range_ordered rejects backward lines and backward characters" {
    try std.testing.expect(range_ordered(.{
        .end = .{ .character = 0, .line = 0 },
        .start = .{ .character = 0, .line = 0 },
    }));

    try std.testing.expect(range_ordered(.{
        .end = .{ .character = 5, .line = 2 },
        .start = .{ .character = 10, .line = 1 },
    }));

    try std.testing.expect(!range_ordered(.{
        .end = .{ .character = 0, .line = 2 },
        .start = .{ .character = 0, .line = 5 },
    }));

    try std.testing.expect(!range_ordered(.{
        .end = .{ .character = 2, .line = 0 },
        .start = .{ .character = 5, .line = 0 },
    }));
}
