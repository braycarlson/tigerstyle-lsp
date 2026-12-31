const std = @import("std");
const assert = std.debug.assert;
const json = @import("json");
const scylla = @import("scylla");
const Envelope = scylla.transport.rpc.Envelope;
const Reader = scylla.transport.Reader;
const Refusal = scylla.transport.rpc.Refusal;
const log = scylla.log;
const rpc = scylla.transport.rpc;
const Editor = @import("editor.zig");
const Limits = @import("../limits.zig");
const Options = @import("../config.zig").options.Options;
const Sender = scylla.transport.Sender;
const Session = @import("session.zig");
const actions = @import("actions.zig");
const cli = @import("../config.zig").options;
const notifications = @import("notifications.zig");
const requests = @import("requests.zig");

parsed: json.Document,
session: Session,
stdin: std.Io.File.Reader,
storage: json.Storage,
transport: Reader,

const Server = @This();

const Method = enum {
    code_action,
    code_action_resolve,
    command,
    configuration,
    configuration_changed,
    diagnostic,
    diagnostic_workspace,
    did_change,
    did_close,
    did_open,
    did_save,
    folders_changed,
    hover,
    ignored,
    initialize,
    initialized,
    shutdown,
    unknown,

    fn is_notification(method: Method) bool {
        return switch (method) {
            .configuration,
            .configuration_changed,
            .did_change,
            .did_close,
            .did_open,
            .did_save,
            .folders_changed,
            .ignored,
            .initialized,
            => true,
            .code_action,
            .code_action_resolve,
            .command,
            .diagnostic,
            .diagnostic_workspace,
            .hover,
            .initialize,
            .shutdown,
            .unknown,
            => false,
        };
    }
};

const ParseOutcome = enum {
    capacity,
    malformed,
    ok,
};

const ScanExpected = enum {
    method,
    none,
    parameters,
    text_document,
    uri,
};

const ScanKind = enum {
    change,
    open,
    other,
    unread,
};

const ScanState = struct {
    depth: u32 = 0,
    expected: ScanExpected = .none,
    in_parameters: bool = false,
    in_text_document: bool = false,
    kind: ScanKind = .unread,
    uri_length: u32 = 0,
};

const ScanTarget = union(enum) {
    every,
    none,
    uri_length: u32,
};

const UnicodeStep = struct {
    consumed: u32,
    written: u32,
};

const message_count_max: u64 = 1 << 48;
const node_bytes_divisor: u32 = 2;
const parser_limit_message = "the message exceeds the parser limits";
const scan_key_bytes_max: u32 = 64;
const scan_uri_bytes_max: u32 = 4_096;
const stdin_buffer_bytes: u32 = 1 << 16;

const methods = std.StaticStringMap(Method).initComptime(.{
    .{ "$/cancelRequest", .ignored },
    .{ "$/setTrace", .ignored },
    .{ "codeAction/resolve", .code_action_resolve },
    .{ "initialize", .initialize },
    .{ "initialized", .initialized },
    .{ "shutdown", .shutdown },
    .{ "textDocument/codeAction", .code_action },
    .{ "textDocument/diagnostic", .diagnostic },
    .{ "textDocument/didChange", .did_change },
    .{ "textDocument/didClose", .did_close },
    .{ "textDocument/didOpen", .did_open },
    .{ "textDocument/didSave", .did_save },
    .{ "textDocument/hover", .hover },
    .{ "workspace/diagnostic", .diagnostic_workspace },
    .{ "workspace/didChangeConfiguration", .configuration_changed },
    .{ "workspace/didChangeWatchedFiles", .configuration },
    .{ "workspace/didChangeWorkspaceFolders", .folders_changed },
    .{ "workspace/executeCommand", .command },
});

pub fn init(
    server: *Server,
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    limits: *const Limits,
) std.mem.Allocator.Error!void {
    assert(options.mode == .server);
    assert(limits.message_bytes_max > limits.file_bytes_max);

    const node_count_max = @divFloor(limits.message_bytes_max, node_bytes_divisor) + 2;
    const buffer = try gpa.alloc(u8, stdin_buffer_bytes);

    server.storage = try .init(gpa, .{
        .node_count_max = node_count_max,
        .text_bytes_max = limits.message_bytes_max,
    });

    server.transport = try .init(gpa, limits.message_bytes_max);
    server.stdin = std.Io.File.stdin().readerStreaming(io, buffer);

    try server.session.init(gpa, io, options, limits);

    assert(server.transport.capacity() == limits.message_bytes_max);
    assert(server.session.state == .uninitialized);
}

pub fn run(server: *Server) u8 {
    assert(server.session.state == .uninitialized);

    for (0..message_count_max) |_| {
        const received = server.transport.read(&server.stdin.interface);

        const handled = if (received) |message|
            server.message_handle(message)
        else |err| switch (err) {
            error.Closed => return server.closed(),
            error.ReadFailed => return read_failed("Failed"),
            error.Malformed => return read_failed("Malformed"),
            error.TooLarge => server.oversized(),
        };

        handled catch |err| switch (err) {
            error.WriteFailed => {
                const name = server.session.stdout.failure_name();

                log.line("the transport failed to write: {s}", .{name});

                return cli.exit_failure;
            },
        };

        if (server.session.state == .exited) return server.session.exit_code;
    } else unreachable;
}

fn read_failed(name: []const u8) u8 {
    assert(name.len > 0);

    log.line("the transport failed to read: {s}", .{name});

    return cli.exit_failure;
}

fn closed(server: *const Server) u8 {
    assert(server.session.state != .exited);

    if (server.session.state == .shutting_down) return cli.exit_success;

    log.line("the client closed the connection without a shutdown request", .{});

    return cli.exit_failure;
}

fn message_handle(server: *Server, message: []const u8) Sender.WriteError!void {
    assert(message.len <= server.transport.capacity());

    const outcome: ParseOutcome = if (server.parsed.parse(server.storage, message))
        .ok
    else |err| switch (err) {
        error.DepthExceeded, error.NodesExhausted, error.TextExhausted => .capacity,
        error.Malformed => .malformed,
    };

    try server.dispatch(message, outcome);
}

fn dispatch(server: *Server, message: []const u8, outcome: ParseOutcome) Sender.WriteError!void {
    assert(message.len <= server.transport.capacity());

    const session = &server.session;
    const document = &server.parsed;

    assert(session.state != .exited);

    switch (outcome) {
        .ok => {},
        .capacity => return server.capacity_refused(message),
        .malformed => return server.malformed_refused(message),
    }

    const envelope = envelope_of(document, document.root()) orelse return server.invalid_request();
    const method = envelope.method orelse return server.response_handle(&envelope);
    const name = document.text_of(method) orelse "";

    if (std.mem.eql(u8, name, "exit")) {
        if (!envelope.id.is_request()) return server.exit();
    }

    if (session.state == .uninitialized) {
        if (!std.mem.eql(u8, name, "initialize")) {
            return server.reject(&envelope, .not_initialized);
        }
    }

    if (session.state == .shutting_down) return server.reject(&envelope, .shutting_down);

    try server.route(&.{ .message = message, .name = name }, &envelope);
}

fn capacity_refused(server: *Server, message: []const u8) Sender.WriteError!void {
    assert(message.len <= server.transport.capacity());

    server.unreadable_desync(&.{
        .message = message,
        .reason = "the message exceeded the parser limits",
    });

    log.line("dropping a message that exceeded the parser limits", .{});

    const sender = &server.session.sender;

    sender.respond_error(
        &.absent,
        .invalid_request,
        parser_limit_message,
    ) catch |err| return sender.dropped(err);
}

fn malformed_refused(server: *Server, message: []const u8) Sender.WriteError!void {
    assert(message.len <= server.transport.capacity());

    server.unreadable_desync(&.{ .message = message, .reason = "the message failed to parse" });
    log.line("dropping a message that failed to parse", .{});

    return server.refused(.unparsable);
}

fn unreadable_desync(
    server: *Server,
    options: *const struct { message: []const u8, reason: []const u8 },
) void {
    assert(options.reason.len > 0);
    assert(options.message.len <= server.transport.capacity());

    const session = &server.session;
    var uri_buffer: [scan_uri_bytes_max]u8 = undefined;

    switch (unreadable_target(options.message, &uri_buffer)) {
        .every => documents_desync(session, options.reason),
        .none => {},
        .uri_length => |length| {
            const handle = session.documents.find(uri_buffer[0..length]) orelse return;

            notifications.document_desync(session, handle, options.reason);
        },
    }
}

fn documents_desync(session: *Session, reason: []const u8) void {
    assert(reason.len > 0);

    var handles = session.documents.handles();

    for (0..handles.remaining + 1) |_| {
        const handle = handles.next() orelse break;

        notifications.document_desync(session, handle, reason);
    } else unreachable;

    assert(handles.remaining == 0);
}

fn unreadable_target(message: []const u8, uri_buffer: *[scan_uri_bytes_max]u8) ScanTarget {
    assert(message.len <= std.math.maxInt(u32));

    var state: ScanState = .{};
    var index: usize = 0;

    for (0..message.len) |_| {
        if (index >= message.len) break;

        const byte = message[index];

        switch (byte) {
            ' ', '\t', '\r', '\n' => index += 1,
            '{', '[' => {
                scan_open(&state, byte == '{');
                index += 1;
            },
            '}', ']' => {
                if (!scan_close(&state)) break;

                index += 1;
            },
            ':' => index += 1,
            ',' => {
                state.expected = .none;
                index += 1;
            },
            '"' => {
                index = scan_string(message, index, &state, uri_buffer) orelse break;

                if (state.kind == .other) return .none;

                if (state.uri_length > 0) {
                    if (state.kind != .unread) break;
                }
            },
            else => {
                state.expected = .none;
                index += 1;
            },
        }
    }

    assert(state.uri_length <= uri_buffer.len);

    if (state.uri_length > 0) {
        if (state.kind != .unread) return .{ .uri_length = state.uri_length };
    }

    return if (state.kind == .change) .every else .none;
}

fn scan_open(state: *ScanState, is_object: bool) void {
    assert(state.depth < std.math.maxInt(u32));

    state.depth += 1;

    if (is_object) {
        if (state.depth == 2) {
            if (state.expected == .parameters) state.in_parameters = true;
        }

        if (state.depth == 3) {
            if (state.in_parameters) {
                if (state.expected == .text_document) state.in_text_document = true;
            }
        }
    }

    state.expected = .none;
}

fn scan_close(state: *ScanState) bool {
    if (state.depth == 0) return false;
    if (state.depth == 3) state.in_text_document = false;
    if (state.depth == 2) state.in_parameters = false;

    state.depth -= 1;
    state.expected = .none;

    return true;
}

fn scan_string(
    message: []const u8,
    quote: usize,
    state: *ScanState,
    uri_buffer: *[scan_uri_bytes_max]u8,
) ?usize {
    assert(quote < message.len);
    assert(message[quote] == '"');

    const close = string_close(message, quote) orelse return null;
    const raw = message[quote + 1 .. close];
    const next = close + 1;

    if (next_non_space_is_colon(message, next)) {
        scan_key(state, raw);
    } else {
        scan_value(state, raw, uri_buffer);
    }

    assert(next <= message.len);

    return next;
}

fn string_close(message: []const u8, quote: usize) ?usize {
    assert(quote < message.len);
    assert(message[quote] == '"');

    var index = quote + 1;
    var escaped = false;

    for (0..message.len - index) |_| {
        const byte = message[index];

        if (escaped) {
            escaped = false;
        } else if (byte == '\\') {
            escaped = true;
        } else if (byte == '"') {
            return index;
        } else {
            escaped = false;
        }

        index += 1;
    }

    return null;
}

fn next_non_space_is_colon(message: []const u8, start: usize) bool {
    assert(start <= message.len);

    for (message[start..]) |byte| {
        switch (byte) {
            ' ', '\t', '\r', '\n' => continue,
            ':' => return true,
            else => return false,
        }
    }

    return false;
}

fn scan_key(state: *ScanState, raw: []const u8) void {
    assert(raw.len <= std.math.maxInt(u32));

    state.expected = .none;

    if (state.depth == 1) {
        if (json_string_eql(&.{ .expected = "method", .raw = raw })) {
            state.expected = .method;
        } else if (json_string_eql(&.{ .expected = "params", .raw = raw })) {
            state.expected = .parameters;
        } else {
            state.expected = .none;
        }

        return;
    }

    if (state.depth == 2) {
        if (state.in_parameters) {
            if (json_string_eql(&.{ .expected = "textDocument", .raw = raw })) {
                state.expected = .text_document;
            } else if (json_string_eql(&.{ .expected = "contentChanges", .raw = raw })) {
                if (state.kind == .unread) state.kind = .change;
            } else {
                state.expected = .none;
            }
        }

        return;
    }

    if (state.depth == 3) {
        if (state.in_text_document) {
            if (json_string_eql(&.{ .expected = "uri", .raw = raw })) state.expected = .uri;
        }
    }
}

fn scan_value(state: *ScanState, raw: []const u8, uri_buffer: *[scan_uri_bytes_max]u8) void {
    assert(raw.len <= std.math.maxInt(u32));

    switch (state.expected) {
        .method => {
            if (state.depth == 1) {
                state.kind = if (json_string_eql(&.{
                    .expected = "textDocument/didChange",
                    .raw = raw,
                }))
                    .change
                else if (json_string_eql(&.{ .expected = "textDocument/didOpen", .raw = raw }))
                    .open
                else
                    .other;
            }
        },
        .uri => {
            if (state.depth == 3) {
                if (state.in_text_document) {
                    if (json_string_decode(raw, uri_buffer)) |length| {
                        state.uri_length = length;
                    }
                }
            }
        },
        .none, .parameters, .text_document => {},
    }

    state.expected = .none;
}

fn json_string_eql(options: *const struct { expected: []const u8, raw: []const u8 }) bool {
    assert(options.raw.len <= std.math.maxInt(u32));
    assert(options.expected.len <= scan_key_bytes_max);

    if (std.mem.findScalar(u8, options.raw, '\\') == null) {
        return std.mem.eql(u8, options.raw, options.expected);
    }

    var buffer: [scan_key_bytes_max]u8 = undefined;
    const length = json_string_decode(options.raw, &buffer) orelse return false;

    return std.mem.eql(u8, buffer[0..length], options.expected);
}

fn json_string_decode(raw: []const u8, target: []u8) ?u32 {
    assert(raw.len <= std.math.maxInt(u32));
    assert(target.len <= std.math.maxInt(u32));

    var read_index: usize = 0;
    var write_index: usize = 0;

    for (0..raw.len) |_| {
        if (read_index >= raw.len) break;

        const byte = raw[read_index];

        if (byte != '\\') {
            if (write_index >= target.len) return null;

            target[write_index] = byte;
            read_index += 1;
            write_index += 1;

            continue;
        }

        if (read_index + 1 >= raw.len) return null;

        const escaped = raw[read_index + 1];

        if (escaped == 'u') {
            const step = unicode_decode(raw[read_index..], target[write_index..]) orelse {
                return null;
            };

            read_index += step.consumed;
            write_index += step.written;

            continue;
        }

        const decoded: u8 = switch (escaped) {
            '"' => '"',
            '\\' => '\\',
            '/' => '/',
            'b' => 0x08,
            'f' => 0x0c,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            else => return null,
        };

        if (write_index >= target.len) return null;

        target[write_index] = decoded;
        read_index += 2;
        write_index += 1;
    }

    assert(write_index <= target.len);

    return @intCast(write_index);
}

fn unicode_decode(raw: []const u8, target: []u8) ?UnicodeStep {
    assert(raw.len >= 2);
    assert(raw[0] == '\\');
    assert(raw[1] == 'u');

    if (raw.len < 6) return null;

    const first = hex_u16(raw[2..6]) orelse return null;
    var codepoint: u21 = first;
    var consumed: u32 = 6;

    switch (first) {
        0xd800...0xdbff => {
            if (raw.len < 12) return null;
            if (raw[6] != '\\') return null;
            if (raw[7] != 'u') return null;

            const second = hex_u16(raw[8..12]) orelse return null;

            switch (second) {
                0xdc00...0xdfff => {
                    const high = (@as(u21, first) - 0xd800) << 10;
                    const low = @as(u21, second) - 0xdc00;

                    codepoint = 0x10000 + high + low;
                    consumed = 12;
                },
                else => return null,
            }
        },
        0xdc00...0xdfff => return null,
        else => codepoint = first,
    }

    var encoded: [4]u8 = undefined;

    const written = std.unicode.utf8Encode(codepoint, &encoded) catch |err| switch (err) {
        error.CodepointTooLarge, error.Utf8CannotEncodeSurrogateHalf => return null,
    };

    if (written > target.len) return null;

    @memcpy(target[0..written], encoded[0..written]);

    return .{ .consumed = consumed, .written = written };
}

fn hex_u16(digits: []const u8) ?u16 {
    assert(digits.len == 4);

    return std.fmt.parseInt(u16, digits, 16) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => null,
    };
}

fn envelope_of(document: *const json.Document, root: json.Node) ?Envelope {
    assert(@backingInt(root) < document.node_count);

    const envelope = Envelope.of(document, root) orelse return null;

    assert(document.kind_of(root) == .object);

    if (envelope.method != null) return envelope;
    if (document.member(root, "id") == null) return null;
    if (envelope.result != null) return envelope;
    if (document.member(root, "error") != null) return envelope;
    return null;
}

fn invalid_request(server: *Server) Sender.WriteError!void {
    assert(server.session.state != .exited);

    log.line("dropping a message that is not a valid JSON-RPC request", .{});

    const sender = &server.session.sender;

    sender.respond_error(
        &.absent,
        .invalid_request,
        "the message is not a valid JSON-RPC request",
    ) catch |err| return sender.dropped(err);
}

fn response_handle(server: *Server, envelope: *const Envelope) Sender.WriteError!void {
    const session = &server.session;

    assert(envelope.method == null);

    if (!envelope.id.equals(Session.configuration_request)) return;

    const listed = envelope.result orelse return;
    const document = &server.parsed;
    if (document.kind_of(listed) != .array) return;

    const folder_count = session.folders.count();

    assert(folder_count <= Editor.folder_count_max);

    var items = document.items(listed);

    for (0..folder_count + 1) |position| {
        const settings = items.next() orelse break;
        const index: u32 = @intCast(position);
        const slot = if (index == folder_count) Editor.folder_count_max else index;

        try session.editor_read(slot, document, settings);
    }

    try session.reload();
}

fn exit(server: *Server) void {
    const session = &server.session;

    assert(session.state != .exited);

    if (session.state == .shutting_down) {
        session.exit_code = cli.exit_success;
    } else {
        log.line("exiting without a shutdown request", .{});

        session.exit_code = cli.exit_failure;
    }

    session.state = .exited;
}

fn oversized(server: *Server) Sender.WriteError!void {
    assert(server.session.state != .exited);

    server.unreadable_desync(&.{
        .message = server.transport.truncated(),
        .reason = "the message was too large to read",
    });

    log.line("dropping an inbound message larger than the transport buffer", .{});

    try server.refused(.oversized);
}

fn refused(server: *Server, refusal: Refusal) Sender.WriteError!void {
    assert(refusal != .method_not_found);
    assert(refusal != .not_initialized);
    assert(refusal != .shutting_down);

    const sender = &server.session.sender;

    sender.respond_error(&.absent, refusal.code(), refusal.text()) catch |err| {
        return sender.dropped(err);
    };
}

fn reject(server: *Server, envelope: *const Envelope, refusal: Refusal) Sender.WriteError!void {
    assert(envelope.method != null);
    assert(refusal != .oversized);
    assert(refusal != .unparsable);

    if (!envelope.id.is_request()) return;

    const sender = &server.session.sender;

    sender.respond_error(&envelope.id, refusal.code(), refusal.text()) catch |err| {
        return sender.dropped(err);
    };
}

fn route(
    server: *Server,
    options: *const struct { message: []const u8, name: []const u8 },
    envelope: *const Envelope,
) Sender.WriteError!void {
    const session = &server.session;

    assert(session.state != .exited);
    assert(session.state != .shutting_down);

    const document = &server.parsed;

    assert(options.message.len > 0);

    const method = methods.get(options.name) orelse .unknown;

    if (envelope.id.is_request()) {
        if (method.is_notification()) return server.reject(envelope, .method_not_found);
    }

    try switch (method) {
        .code_action => actions.code_action(session, document, envelope),
        .code_action_resolve => actions.code_action_resolve(session, document, envelope),
        .command => requests.command(session, document, envelope),
        .configuration => session.reload(),
        .configuration_changed => notifications.did_change_configuration(
            session,
            document,
            envelope,
        ),
        .diagnostic => requests.diagnostic(session, document, envelope),
        .diagnostic_workspace => requests.workspace_diagnostic(session, document, envelope),
        .did_change => notifications.did_change(session, document, envelope),
        .did_close => notifications.did_close(session, document, envelope),
        .did_open => notifications.did_open(session, document, envelope),
        .did_save => notifications.did_save(session, document, envelope),
        .folders_changed => notifications.did_change_workspace_folders(
            session,
            document,
            envelope,
        ),
        .hover => requests.hover(session, document, envelope),
        .ignored => {},
        .initialize => requests.initialize(session, document, envelope),
        .initialized => session.initialized_handle(),
        .shutdown => requests.shutdown(session, envelope),
        .unknown => server.reject(envelope, .method_not_found),
    };
}

test "envelope_of rejects valid JSON that is neither request notification nor response" {
    const TestDocument = json.DocumentType(.{ .node_count_max = 64, .text_bytes_max = 256 });
    var document: TestDocument = undefined;

    const invalid = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":1}",
        "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"textDocument/hover\"}",
        "[1]",
        "42",
        "{}",
        "{\"jsonrpc\":\"2.0\",\"id\":5}",
        "{\"result\":1}",
    };

    for (invalid) |body| {
        try document.parse(body);
        try std.testing.expect(envelope_of(&document.base, document.root()) == null);
    }

    const valid = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[null]}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"no\"}}",
    };

    for (valid) |body| {
        try document.parse(body);
        try std.testing.expect(envelope_of(&document.base, document.root()) != null);
    }
}

test "method classification marks every notification method" {
    try std.testing.expect(Method.ignored.is_notification());
    try std.testing.expect(Method.initialized.is_notification());
    try std.testing.expect(Method.did_close.is_notification());
    try std.testing.expect(Method.folders_changed.is_notification());
    try std.testing.expect(Method.configuration_changed.is_notification());
    try std.testing.expect(!Method.initialize.is_notification());
    try std.testing.expect(!Method.hover.is_notification());
    try std.testing.expect(!Method.shutdown.is_notification());
}

test "unreadable_target extracts uri for unparsable didChange and didOpen messages" {
    var buffer: [scan_uri_bytes_max]u8 = undefined;

    const surrogate =
        \\{"jsonrpc":"2.0","method":"textDocument/didChange",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.py","version":2},
    ++
        \\"contentChanges":[{"text":"fooBar = '\ud800'\n"}]}}
    ;

    const direct = unreadable_target(surrogate, &buffer).uri_length;

    try std.testing.expectEqualStrings("file:///a.py", buffer[0..direct]);

    const reversed =
        \\{"params":{"textDocument":{"uri":"file:\/\/\/b.py"},
    ++
        \\"contentChanges":[{"text":"\ud800"}]},"method":"textDocument\/didOpen"}
    ;

    const late = unreadable_target(reversed, &buffer).uri_length;

    try std.testing.expectEqualStrings("file:///b.py", buffer[0..late]);

    const nested_text =
        \\{"jsonrpc":"2.0","method":"textDocument/hover",
    ++
        \\"params":{"textDocument":{"uri":"file:///c.py"},
    ++
        \\"text":"{\"method\":\"textDocument/didChange\",\"uri\":\"file:///x.py\"}"}}
    ;

    try std.testing.expectEqual(ScanTarget.none, unreadable_target(nested_text, &buffer));
    try std.testing.expectEqual(ScanTarget.none, unreadable_target("{{{", &buffer));
}

test "unreadable_target reads the head of a message cut short" {
    var buffer: [scan_uri_bytes_max]u8 = undefined;

    const changes_first =
        \\{"jsonrpc":"2.0","method":"textDocument/didChange",
    ++
        \\"params":{"contentChanges":[{"text":"a = 1
    ;

    const method_last =
        \\{"jsonrpc":"2.0","params":{"contentChanges":[{"range":{"start":{"line":0,
    ;

    const uri_first =
        \\{"params":{"textDocument":{"uri":"file:///a.py"},"contentChanges":[{"text":"
    ;

    const open_text =
        \\{"method":"textDocument/didOpen","params":{"textDocument":{"text":"a = 1
    ;

    const answer =
        \\{"id":4,"result":[{"uri":"file:///a.py","text":"textDocument/didChange
    ;

    try std.testing.expectEqual(ScanTarget.every, unreadable_target(changes_first, &buffer));
    try std.testing.expectEqual(ScanTarget.every, unreadable_target(method_last, &buffer));
    try std.testing.expectEqual(ScanTarget.none, unreadable_target(open_text, &buffer));
    try std.testing.expectEqual(ScanTarget.none, unreadable_target(answer, &buffer));
    try std.testing.expectEqual(ScanTarget.none, unreadable_target("", &buffer));

    const length = unreadable_target(uri_first, &buffer).uri_length;

    try std.testing.expectEqualStrings("file:///a.py", buffer[0..length]);
}
