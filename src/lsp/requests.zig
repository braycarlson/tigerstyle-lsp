const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Diagnostic = scylla.Diagnostics.Diagnostic;
const Encoding = scylla.LineIndex.Encoding;
const Envelope = scylla.transport.rpc.Envelope;
const Handle = scylla.Documents.Handle;
const Progress = scylla.lsp.Progress;
const Rules = @import("../rules.zig");
const Span = scylla.Span;
const json = @import("json");
const log = scylla.log;
const lsp = scylla.lsp;
const Sender = scylla.transport.Sender;
const Session = @import("session.zig");
const View = @import("../linter.zig").Document.View;
const actions = @import("actions.zig");
const cli = @import("../config.zig").options;

const Command = enum {
    debug,
    suppress_all,
    suppress_file,
    unknown,
};

const Hovered = struct {
    document: View,
    markdown: bool,
    offset: u32,
    rules: *const Rules,
    span: Span,
};

const Codes = enum {
    listed,
    star,
};

const advertised_commands = [_][]const u8{
    "tigerstyle.suppressFile",
    "tigerstyle.suppressAll",
    "tigerstyle.printDebugInformation",
};

const extension_bytes_max: u32 = 1 << 20;
const progress_message = "Checking the workspace";
const progress_title = "tigerstyle-lsp";
const label_all = "TigerStyle: Suppress every finding in this file";
const label_file = "TigerStyle: Suppress this file";
const listing_bytes_max: u32 = scylla.limits.rule_count_max * 7;
const suppress_request: i64 = 2;

pub fn initialize(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    if (!envelope.id.is_request()) return;

    if (session.state != .uninitialized) {
        return session.sender.respond_error(
            &envelope.id,
            .invalid_request,
            "the server is already initialized",
        ) catch |err| session.sender.dropped(err);
    }

    if (envelope.parameters) |parameters| {
        session.encoding_set(lsp.encoding_negotiate(message, parameters));

        session.pull = capability_of(message, parameters, &.{
            .inner = "diagnostic",
            .outer = "textDocument",
        }) != null;

        session.apply_edit = applies_edits(message, parameters);
        session.diagnostic_refresh = supports_diagnostic_refresh(message, parameters);
        session.hover_markdown = supports_hover_markdown(message, parameters);
        session.resolve = resolves_actions(message, parameters);
        session.watchers_dynamic = registers_watchers(message, parameters);
        session.workspace_configuration = supports_configuration(message, parameters);

        session.roots_read(message, parameters);
    }

    const writer = session.sender.respond_open(&envelope.id) catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(advertised_write(writer, session.encoding, session.resolve));
    session.state_set(.initialized);

    assert(session.state == .initialized);
}

fn capability_of(
    message: *const json.Document,
    parameters: json.Node,
    options: *const struct { inner: []const u8, outer: []const u8 },
) ?json.Node {
    assert(@backingInt(parameters) < message.node_count);
    assert(options.outer.len > 0);
    assert(options.inner.len > 0);

    const capabilities = message.member(parameters, "capabilities") orelse return null;
    const held = message.member(capabilities, options.outer) orelse return null;

    return message.member(held, options.inner);
}

fn applies_edits(message: *const json.Document, parameters: json.Node) bool {
    assert(@backingInt(parameters) < message.node_count);

    const held = capability_of(message, parameters, &.{
        .inner = "applyEdit",
        .outer = "workspace",
    }) orelse return false;

    const applies = message.boolean_of(held) orelse return false;

    assert(message.kind_of(held) == .boolean);

    return applies;
}

fn registers_watchers(message: *const json.Document, parameters: json.Node) bool {
    assert(@backingInt(parameters) < message.node_count);

    const watched = capability_of(message, parameters, &.{
        .inner = "didChangeWatchedFiles",
        .outer = "workspace",
    }) orelse return false;

    const held = message.member(watched, "dynamicRegistration") orelse return false;
    const dynamic = message.boolean_of(held) orelse return false;

    assert(message.kind_of(held) == .boolean);

    return dynamic;
}

fn supports_configuration(message: *const json.Document, parameters: json.Node) bool {
    assert(@backingInt(parameters) < message.node_count);

    const held = capability_of(message, parameters, &.{
        .inner = "configuration",
        .outer = "workspace",
    }) orelse return false;

    const supported = message.boolean_of(held) orelse return false;

    assert(message.kind_of(held) == .boolean);

    return supported;
}

fn supports_diagnostic_refresh(message: *const json.Document, parameters: json.Node) bool {
    assert(@backingInt(parameters) < message.node_count);

    const diagnostics = capability_of(message, parameters, &.{
        .inner = "diagnostics",
        .outer = "workspace",
    }) orelse return false;

    const held = message.member(diagnostics, "refreshSupport") orelse return false;
    const supported = message.boolean_of(held) orelse return false;

    assert(message.kind_of(held) == .boolean);

    return supported;
}

fn supports_hover_markdown(message: *const json.Document, parameters: json.Node) bool {
    assert(@backingInt(parameters) < message.node_count);

    const hover_capability = capability_of(message, parameters, &.{
        .inner = "hover",
        .outer = "textDocument",
    }) orelse return true;

    const formats = message.member(hover_capability, "contentFormat") orelse return true;
    if (message.kind_of(formats) != .array) return true;

    var items = message.items(formats);

    for (0..items.remaining + 1) |_| {
        const format = items.next() orelse return false;
        if (message.text_is(format, "markdown")) return true;
    } else unreachable;
}

fn resolves_actions(message: *const json.Document, parameters: json.Node) bool {
    assert(@backingInt(parameters) < message.node_count);

    const code_action = capability_of(message, parameters, &.{
        .inner = "codeAction",
        .outer = "textDocument",
    }) orelse {
        return false;
    };

    const resolves = message.member(code_action, "resolveSupport") != null;

    if (resolves) assert(message.kind_of(code_action) == .object);

    return resolves;
}

fn advertised_write(
    writer: *json.Writer,
    encoding: Encoding,
    resolve: bool,
) json.Writer.Error!void {
    try writer.object_begin();
    try writer.key("capabilities");
    try writer.object_begin();
    try writer.key("positionEncoding");
    try writer.string(encoding.name());
    try writer.key("textDocumentSync");
    try writer.object_begin();
    try writer.key("openClose");
    try writer.boolean(true);
    try writer.key("change");
    try writer.integer(2);
    try writer.key("save");
    try writer.object_begin();
    try writer.key("includeText");
    try writer.boolean(false);
    try writer.object_end();
    try writer.object_end();
    try writer.key("hoverProvider");
    try writer.boolean(true);
    try writer.key("diagnosticProvider");
    try writer.object_begin();
    try writer.key("identifier");
    try writer.string("tigerstyle-lsp");
    try writer.key("interFileDependencies");
    try writer.boolean(false);
    try writer.key("workspaceDiagnostics");
    try writer.boolean(true);
    try writer.object_end();
    try providers_write(writer, resolve);
    try writer.object_end();
    try writer.key("serverInfo");
    try writer.object_begin();
    try writer.key("name");
    try writer.string("tigerstyle-lsp");
    try writer.key("version");
    try writer.string(cli.version);
    try writer.object_end();
    try writer.object_end();
}

fn providers_write(writer: *json.Writer, resolve: bool) json.Writer.Error!void {
    try writer.key("codeActionProvider");
    try writer.object_begin();
    try writer.key("codeActionKinds");
    try writer.array_begin();
    try writer.string("quickfix");
    try writer.string("source.fixAll");
    try writer.string("source.fixAll.tigerstyle");
    try writer.array_end();
    try writer.key("resolveProvider");
    try writer.boolean(resolve);
    try writer.object_end();
    try writer.key("workspace");
    try writer.object_begin();
    try writer.key("workspaceFolders");
    try writer.object_begin();
    try writer.key("changeNotifications");
    try writer.boolean(true);
    try writer.key("supported");
    try writer.boolean(true);
    try writer.object_end();
    try writer.object_end();
    try writer.key("executeCommandProvider");
    try writer.object_begin();
    try writer.key("commands");
    try writer.array_begin();

    for (advertised_commands) |name| try writer.string(name);

    try writer.array_end();
    try writer.object_end();
}

pub fn shutdown(session: *Session, envelope: *const Envelope) Sender.WriteError!void {
    if (!envelope.id.is_request()) return;

    assert(session.state == .initialized);

    session.sender.respond_null(&envelope.id) catch |err| return session.sender.dropped(err);
    session.state_set(.shutting_down);
}

pub fn hover(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    if (!envelope.id.is_request()) return;

    const hovered = hovered_of(session, message, envelope) orelse {
        return session.sender.respond_null(&envelope.id) catch |err| session.sender.dropped(err);
    };

    assert(hovered.offset >= hovered.span.offset);

    const writer = session.sender.respond_open(&envelope.id) catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(hovered_write(writer, &hovered));
}

fn hovered_of(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) ?Hovered {
    const parameters = envelope.parameters orelse return null;
    const uri = lsp.text_document_string(message, parameters, "uri") orelse return null;
    const handle = session.documents.find_text(message, uri) orelse return null;
    const position = lsp.position_of(message, parameters) orelse return null;
    const document = session.documents.get(handle);
    const offset = document.file.offset_of(position) orelse return null;
    const span = hover_span(document, offset) orelse return null;

    assert(offset >= span.offset);
    assert(offset <= span.end());

    return .{
        .document = document,
        .markdown = session.hover_markdown,
        .offset = offset,
        .rules = &session.rules,
        .span = span,
    };
}

fn hover_span(document: View, offset: u32) ?Span {
    assert(offset <= document.file.text_count());

    var start: u32 = 0;
    var stop: u32 = 0;
    var matched = false;

    for (document.state.diagnostics.slice()) |*held| {
        if (!finding_covers(held, offset)) continue;

        if (matched) {
            start = @min(start, held.span.offset);
            stop = @max(stop, held.span.end());
        } else {
            start = held.span.offset;
            stop = held.span.end();
            matched = true;
        }
    }

    if (!matched) return null;

    assert(start <= stop);

    return Span.between(.{ .start = start, .stop = stop });
}

fn finding_covers(finding: *const Diagnostic, offset: u32) bool {
    assert(finding.code.len > 0);
    assert(finding.span.length <= std.math.maxInt(u32) - finding.span.offset);

    if (offset < finding.span.offset) return false;
    return offset <= finding.span.end();
}

fn hovered_write(writer: *json.Writer, hovered: *const Hovered) json.Writer.Error!void {
    assert(hovered.document.file.uri().len > 0);

    try writer.object_begin();
    try writer.key("contents");
    try writer.object_begin();
    try writer.key("kind");
    try writer.string(if (hovered.markdown) "markdown" else "plaintext");
    try writer.key("value");
    try writer.string_begin();

    var written: u32 = 0;

    for (hovered.document.state.diagnostics.slice()) |*finding| {
        if (!finding_covers(finding, hovered.offset)) continue;

        if (written > 0) {
            try writer.string_part(if (hovered.markdown) "\n\n---\n\n" else "\n\n");
        }

        try hovered_finding_write(writer, hovered, finding);
        written += 1;
    }

    assert(written > 0);

    try writer.string_end();
    try writer.object_end();
    try writer.key("range");
    try lsp.range_write(writer, hovered.document.file.range_of(hovered.span));
    try writer.object_end();
}

fn hovered_finding_write(
    writer: *json.Writer,
    hovered: *const Hovered,
    finding: *const Diagnostic,
) json.Writer.Error!void {
    assert(finding.code.len > 0);

    if (hovered.rules.of(finding)) |rule| {
        if (hovered.markdown) {
            try writer.string_part("**");
            try writer.string_part(rule.code);
            try writer.string_part(" ");
            try writer.string_part(rule.name);
            try writer.string_part("**\n\n");
            try writer.string_part(rule.description);
            try writer.string_part("\n\n");
        } else {
            try writer.string_part(rule.code);
            try writer.string_part(" ");
            try writer.string_part(rule.name);
            try writer.string_part("\n");
            try writer.string_part(rule.description);
            try writer.string_part("\n");
        }
    }

    const message = hovered.document.state.diagnostics.message_of(finding);
    const text = scan.utf8_or(&.{ .bytes = message, .fallback = "" });

    if (hovered.markdown) {
        try markdown_escape_write(writer, text);
    } else {
        try writer.string_part(text);
    }
}

fn markdown_escape_write(writer: *json.Writer, text: []const u8) json.Writer.Error!void {
    assert(text.len <= std.math.maxInt(u32));

    var start: usize = 0;

    for (text, 0..) |byte, index| {
        if (!is_markdown_special(byte)) continue;

        if (index > start) try writer.string_part(text[start..index]);

        try writer.string_part("\\");
        try writer.string_part(text[index .. index + 1]);
        start = index + 1;
    }

    if (start < text.len) try writer.string_part(text[start..]);

    assert(start <= text.len);
}

fn is_markdown_special(byte: u8) bool {
    return switch (byte) {
        '\\', '`', '*', '_', '[', ']', '<', '>', '~', '|', '#', '&' => true,
        else => false,
    };
}

pub fn diagnostic(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    if (!envelope.id.is_request()) return;

    const parameters = envelope.parameters orelse return empty_respond(session, envelope);

    const uri = lsp.text_document_string(message, parameters, "uri") orelse {
        return empty_respond(session, envelope);
    };

    const handle = session.documents.find_text(message, uri) orelse {
        return empty_respond(session, envelope);
    };

    assert(session.documents.count() > 0);

    try session.refresh_if_stale(handle);

    const previous = if (message.member(parameters, "previousResultId")) |node|
        message.text_of(node)
    else
        null;

    try session.respond_report(envelope.id, handle, previous);
}

fn empty_respond(session: *Session, envelope: *const Envelope) Sender.WriteError!void {
    const writer = session.sender.respond_open(&envelope.id) catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(empty_write(writer));
}

fn empty_write(writer: *json.Writer) json.Writer.Error!void {
    try writer.object_begin();
    try writer.key("kind");
    try writer.string("full");
    try writer.key("items");
    try writer.array_begin();
    try writer.array_end();
    try writer.object_end();
}

pub fn workspace_diagnostic(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    if (!envelope.id.is_request()) return;

    const count = session.documents.count();

    const token = if (envelope.parameters) |parameters| message.member(
        parameters,
        "workDoneToken",
    ) else null;

    const progress_token: ?Progress.Token = if (token) |node|
        .{ .source = message.source_of(node) }
    else
        null;

    var progress: Progress = .init(session.io, &progress_token);
    var handles = session.documents.handles();
    var checked: u32 = 0;

    for (0..handles.remaining + 1) |_| {
        const handle = handles.next() orelse break;

        try session.refresh_if_stale(handle);
        checked += 1;

        try progress_report(&progress, session, .{ .checked = checked, .count = count });
    } else unreachable;

    assert(checked == count);

    try progress_finish(&progress, session);
    try session.respond_workspace_report(envelope.id, message, envelope.parameters);
}

fn progress_begin(progress: *Progress, session: *Session) Sender.WriteError!void {
    assert(progress.token != null);

    if (progress.begun) return;

    progress.begun = true;

    try progress_send(progress, session, &.{
        .kind = .begin,
        .message = progress_message,
        .title = progress_title,
    });
}

fn progress_finish(progress: *Progress, session: *Session) Sender.WriteError!void {
    if (!progress.begun) return;

    progress.begun = false;

    assert(progress.token != null);

    try progress_send(progress, session, &.{ .kind = .end });
}

fn progress_report(
    progress: *Progress,
    session: *Session,
    options: struct { checked: u32, count: u32 },
) Sender.WriteError!void {
    assert(options.checked > 0);
    assert(options.checked <= options.count);

    if (!progress.is_due()) return;

    try progress_begin(progress, session);

    try progress_send(progress, session, &.{
        .kind = .report,
        .percentage = Progress.percentage_of(.{
            .checked = options.checked,
            .count = options.count,
        }),
    });
}

fn progress_send(
    progress: *const Progress,
    session: *Session,
    step: *const Progress.Step,
) Sender.WriteError!void {
    if (step.percentage) |held| assert(held <= 100);

    const writer = session.sender.notify_open(Progress.method) catch |err| {
        return session.sender.dropped(err);
    };

    try session.sender.delivered(progress.write(writer, step));
}

pub fn command(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    if (!envelope.id.is_request()) return;

    const parameters = envelope.parameters orelse {
        return session.sender.respond_null(&envelope.id) catch |err| session.sender.dropped(err);
    };
    const named_node = message.member(parameters, "command");
    const arguments = message.member(parameters, "arguments");
    const named: Command = if (named_node) |held| command_of(message, held) else .unknown;
    const uri = if (arguments) |listed| argument_uri(message, listed) else null;

    switch (named) {
        .debug => session.debug_log(),
        .suppress_all => try suppress(session, message, uri, .listed),
        .suppress_file => try suppress(session, message, uri, .star),
        .unknown => {},
    }

    session.sender.respond_null(&envelope.id) catch |err| return session.sender.dropped(err);
}

fn command_of(message: *const json.Document, name: json.Node) Command {
    assert(@backingInt(name) < message.node_count);

    const commands = [_]struct { []const u8, Command }{
        .{ "tigerstyle.printDebugInformation", .debug },
        .{ "tigerstyle.suppressAll", .suppress_all },
        .{ "tigerstyle.suppressFile", .suppress_file },
    };

    for (commands) |held| {
        if (message.text_is(name, held[0])) return held[1];
    }

    return .unknown;
}

fn argument_uri(message: *const json.Document, arguments: json.Node) ?json.Node {
    if (message.kind_of(arguments) != .array) return null;

    var items = message.items(arguments);

    for (0..items.remaining + 1) |_| {
        const item = items.next() orelse return null;
        if (message.kind_of(item) == .string) return item;
    } else unreachable;
}

fn suppress(
    session: *Session,
    message: *const json.Document,
    uri: ?json.Node,
    codes: Codes,
) Sender.WriteError!void {
    if (uri) |named| assert(@backingInt(named) < message.node_count);

    if (!session.apply_edit) {
        log.line("the client does not support workspace/applyEdit", .{});

        return;
    }

    const named = uri orelse {
        log.line("dropping a suppress command without a document uri", .{});

        return;
    };

    const handle = session.documents.find_text(message, named) orelse {
        log.line("dropping a suppress command for a document that is not open", .{});

        return;
    };

    if (session.documents.get(handle).state.desynced) return;

    var listing: [listing_bytes_max]u8 = undefined;

    const length = switch (codes) {
        .listed => codes_written(session, handle, &listing),
        .star => star_written(&listing),
    };

    if (length == 0) return;

    const label = switch (codes) {
        .listed => label_all,
        .star => label_file,
    };

    const writer = session.sender.request_open(
        suppress_request,
        "workspace/applyEdit",
    ) catch |err| return session.sender.dropped(err);

    try session.sender.delivered(suppressed_write(
        writer,
        &.{
            .codes = scan.utf8_or(&.{ .bytes = listing[0..length], .fallback = "*" }),
            .label = label,
            .prefix = session.prefix_of(handle),
        },
        session.documents.get(handle),
    ));
}

fn suppressed_write(
    writer: *json.Writer,
    options: *const struct { codes: []const u8, label: []const u8, prefix: []const u8 },
    document: View,
) json.Writer.Error!void {
    assert(document.file.uri().len > 0);
    assert(options.label.len > 0);

    try writer.object_begin();
    try writer.key("label");
    try writer.string(options.label);
    try writer.key("edit");

    try actions.suppress_file_edit(writer, document, &.{
        .codes = options.codes,
        .prefix = options.prefix,
    });

    try writer.object_end();
}

fn codes_written(session: *const Session, handle: Handle, listing: *[listing_bytes_max]u8) u32 {
    assert(handle.slot < session.documents.states.len);

    const document = session.documents.get(handle);
    var named: scylla.rule.CodeSet = .empty;

    for (document.state.diagnostics.slice()) |held| {
        const code = held.rule orelse continue;

        named.insert(code);
    }

    const registry = &session.rules.registry;

    const length = registry.codes_written(listing, named) catch |err| switch (err) {
        error.TargetExhausted => return 0,
    };

    assert(length <= listing.len);

    return length;
}

fn star_written(listing: *[listing_bytes_max]u8) u32 {
    assert(listing.len > 0);

    listing[0] = '*';

    return 1;
}

test "client capability parsers read dynamic watchers and workspace configuration" {
    const TestDocument = json.DocumentType(.{ .node_count_max = 64, .text_bytes_max = 512 });
    var document: TestDocument = undefined;

    try document.parse("{\"capabilities\":{}}");
    try std.testing.expect(!registers_watchers(&document.base, document.root()));
    try std.testing.expect(!supports_configuration(&document.base, document.root()));

    try document.parse(
        \\{"capabilities":{"workspace":{"configuration":true,
    ++
        \\"didChangeWatchedFiles":{"dynamicRegistration":true}}}}
    );

    try std.testing.expect(registers_watchers(&document.base, document.root()));
    try std.testing.expect(supports_configuration(&document.base, document.root()));

    try document.parse(
        \\{"capabilities":{"workspace":{"configuration":false,
    ++
        \\"didChangeWatchedFiles":{"dynamicRegistration":false}}}}
    );

    try std.testing.expect(!registers_watchers(&document.base, document.root()));
    try std.testing.expect(!supports_configuration(&document.base, document.root()));
}

test "client capability parsers read diagnostic refresh and hover content format" {
    const TestDocument = json.DocumentType(.{ .node_count_max = 64, .text_bytes_max = 512 });
    var document: TestDocument = undefined;

    try document.parse("{\"capabilities\":{}}");
    try std.testing.expect(!supports_diagnostic_refresh(&document.base, document.root()));
    try std.testing.expect(supports_hover_markdown(&document.base, document.root()));

    try document.parse(
        \\{"capabilities":{"workspace":{"diagnostics":{"refreshSupport":true}},
    ++
        \\"textDocument":{"hover":{"contentFormat":["plaintext"]}}}}
    );

    try std.testing.expect(supports_diagnostic_refresh(&document.base, document.root()));
    try std.testing.expect(!supports_hover_markdown(&document.base, document.root()));

    try document.parse(
        \\{"capabilities":{"workspace":{"diagnostics":{"refreshSupport":false}},
    ++
        \\"textDocument":{"hover":{"contentFormat":["plaintext","markdown"]}}}}
    );

    try std.testing.expect(!supports_diagnostic_refresh(&document.base, document.root()));
    try std.testing.expect(supports_hover_markdown(&document.base, document.root()));

    try document.parse(
        \\{"capabilities":{"textDocument":{"hover":{"contentFormat":[]}}}}
    );

    try std.testing.expect(!supports_hover_markdown(&document.base, document.root()));
}

test "markdown_escape_write escapes markdown special characters in messages" {
    var bytes: [256]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&bytes);
    var writer: json.Writer = .init(&sink, .{ .layout = .compact });

    try writer.string_begin();
    try markdown_escape_write(
        &writer,
        "the global __registry__ and _cache_ <T> [x]*`a`\\b a&amp;b",
    );

    try writer.string_end();
    writer.finish();

    const TestDocument = json.DocumentType(.{ .node_count_max = 8, .text_bytes_max = 256 });
    var parsed: TestDocument = undefined;

    try parsed.parse(sink.buffered());

    try std.testing.expectEqualStrings(
        "the global \\_\\_registry\\_\\_ and \\_cache\\_ \\<T\\> \\[x\\]\\*\\`a\\`\\\\b a\\&amp;b",
        parsed.text_of(parsed.root()).?,
    );
}

test "the vscode extension never double registers a server executeCommand" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const source = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "editors/vscode/src/extension.ts",
        gpa,
        .limited(extension_bytes_max),
    );

    defer gpa.free(source);

    for (advertised_commands) |name| {
        const single = try gpa.print("registerCommand('{s}'", .{name});
        defer gpa.free(single);

        const double = try gpa.print("registerCommand(\"{s}\"", .{name});
        defer gpa.free(double);

        try std.testing.expect(std.mem.find(u8, source, single) == null);
        try std.testing.expect(std.mem.find(u8, source, double) == null);
    }
}

test "the intellij plugin uses no internal client manager listener" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const descriptor = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "editors/intellij/src/main/resources/META-INF/plugin.xml",
        gpa,
        .limited(extension_bytes_max),
    );

    defer gpa.free(descriptor);

    try std.testing.expect(std.mem.find(u8, descriptor, "TigerstyleStartup") == null);

    var directory = try std.Io.Dir.cwd().openDir(
        io,
        "editors/intellij/src/main/kotlin/tigerstyle",
        .{ .iterate = true },
    );

    defer directory.close(io);

    var iterator = directory.iterate();
    var file_count: u32 = 0;

    for (0..32) |_| {
        const entry = try iterator.next(io) orelse break;

        file_count += 1;

        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".kt")) continue;

        const kotlin = try directory.readFileAlloc(
            io,
            entry.name,
            gpa,
            .limited(extension_bytes_max),
        );

        defer gpa.free(kotlin);

        try std.testing.expect(std.mem.find(u8, kotlin, "LspClientManagerListener") == null);
        try std.testing.expect(std.mem.find(u8, kotlin, "addListener") == null);
    } else unreachable;

    try std.testing.expect(file_count > 0);
}
