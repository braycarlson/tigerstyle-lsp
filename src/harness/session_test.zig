const std = @import("std");
const assert = std.debug.assert;
const Session = @import("session.zig");
const cli = @import("cli.zig");

const insert_first = "{\"range\":{\"start\":{\"line\":0,\"character\":0}," ++
    "\"end\":{\"line\":0,\"character\":0}},\"text\":\"z = 3\\n\"}";

const Characters = std.ArrayList(u32);

const Workspace = struct {
    root: []u8,
    uri: []u8,

    fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        options: *const struct { config: []const u8, name: []const u8 },
    ) !Workspace {
        assert(options.name.len > 0);
        assert(options.config.len > 0);

        var unique_bytes: [8]u8 = undefined;

        io.random(&unique_bytes);

        const unique = std.mem.readInt(u64, &unique_bytes, .little);
        const leaf = try gpa.print("tigerstyle-lsp-session-{s}-{x}", .{ options.name, unique });
        defer gpa.free(leaf);

        var temporary_bytes: [cli.temporary_bytes_max]u8 = undefined;
        const temporary = cli.temporary_root(&temporary_bytes);
        const root = try std.Io.Dir.path.join(gpa, &.{ temporary, leaf });
        errdefer gpa.free(root);

        const cwd = std.Io.Dir.cwd();

        tree_remove(io, root);

        try cwd.createDirPath(io, root);

        const config_path = try std.Io.Dir.path.join(gpa, &.{ root, "tigerstyle.toml" });
        defer gpa.free(config_path);

        try cwd.writeFile(io, .{ .sub_path = config_path, .data = options.config });

        const source = try std.Io.Dir.path.join(gpa, &.{ root, "a.rs" });
        defer gpa.free(source);

        try cwd.writeFile(io, .{ .sub_path = source, .data = "fn helper() {}\n" });

        const uri = try Session.uri_of(gpa, source);

        return .{ .root = root, .uri = uri };
    }

    fn deinit(workspace: *Workspace, gpa: std.mem.Allocator, io: std.Io) void {
        assert(workspace.root.len > 0);

        tree_remove(io, workspace.root);
        gpa.free(workspace.root);
        gpa.free(workspace.uri);
        workspace.* = undefined;
    }
};

const burst_change_count = 100;
const burst_filler: [110]u8 = @splat('x');
const burst_line = "    let value = 1; // " ++ burst_filler ++ "\\n";
const burst_line_count = 16;
const burst_published_bytes_min = 1 << 18;

const burst_text = text: {
    var text: []const u8 = "fn helper() {\\n";

    for (0..burst_line_count) |_| text = text ++ burst_line;

    break :text text ++ "}\\n";
};

const configuration_changed =
    \\{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":{}}}
;

const assertion_caught = "def collect(count):\\n    try:\\n        check(count)\\n" ++
    "    except AssertionError:\\n        return None\\n    return count\\n";

const bare_except = "try:\\n    run()\\nexcept:\\n    pass\\n";
const comment_lower = "# this is a note.\\n";
const comment_unspaced = "#Spaced note.\\n";
const exit = "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}";
const initialized = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}";
const named_text = "fn helper() {\\n    let valueMax = 1;\\n}\\n";
const python_star = "from os import *\\n";
const wide_text = "fn helper() {\\n    let s = \\\"\u{1f600}\\\"; let valueMax = 1;\\n}\\n";

fn tree_remove(io: std.Io, path: []const u8) void {
    assert(path.len > 0);

    std.Io.Dir.cwd().deleteTree(io, path) catch |err| {
        std.debug.print("the workspace {s} was left behind: {s}\n", .{ path, @errorName(err) });
    };
}

fn expect_contains(options: *const struct { part: []const u8, text: []const u8 }) !void {
    assert(options.part.len > 0);

    if (Session.contains(&.{ .part = options.part, .text = options.text })) return;

    std.debug.print("expected {s} in: {s}\n", .{ options.part, options.text });

    return error.TestUnexpectedResult;
}

fn expect_lacks(options: *const struct { part: []const u8, text: []const u8 }) !void {
    assert(options.part.len > 0);

    if (!Session.contains(&.{ .part = options.part, .text = options.text })) return;

    std.debug.print("did not expect {s} in: {s}\n", .{ options.part, options.text });

    return error.TestUnexpectedResult;
}

fn expect_received(session: *Session, gpa: std.mem.Allocator, part: []const u8) !void {
    assert(part.len > 0);

    const message = try session.receive(gpa);
    defer gpa.free(message);

    try expect_contains(&.{ .part = part, .text = message });
}

fn expect_finished(session: *Session, gpa: std.mem.Allocator, code: i32) !void {
    var finished = try session.finish(gpa);
    defer finished.deinit(gpa);

    if (finished.code != code) std.debug.print("{s}\n", .{finished.stderr});

    try std.testing.expectEqual(code, finished.code);
}

fn expect_logged(session: *Session, gpa: std.mem.Allocator, part: []const u8) !void {
    assert(part.len > 0);

    var finished = try session.finish(gpa);
    defer finished.deinit(gpa);

    try expect_contains(&.{ .part = part, .text = finished.stderr });
}

fn discard(session: *Session, gpa: std.mem.Allocator) !void {
    const message = try session.receive(gpa);

    gpa.free(message);
}

fn initialize_discard(session: *Session, gpa: std.mem.Allocator) !void {
    const response = try Session.initialize(session, gpa);

    gpa.free(response);
}

fn open_discard(
    session: *Session,
    gpa: std.mem.Allocator,
    options: *const struct { text: []const u8, uri: []const u8 },
) !void {
    assert(options.uri.len > 0);

    const published = try Session.open(session, gpa, &.{
        .text = options.text,
        .uri = options.uri,
    });

    gpa.free(published);
}

fn initialize_with(session: *Session, gpa: std.mem.Allocator, capabilities: []const u8) !void {
    assert(capabilities.len > 0);

    const body = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"," ++
            "\"params\":{{\"capabilities\":{s}}}}}",
        .{capabilities},
    );

    defer gpa.free(body);

    try session.send(body);
    try discard(session, gpa);
    try session.send(initialized);
}

fn configuration_answer(session: *Session, gpa: std.mem.Allocator, settings: []const u8) !void {
    assert(settings.len > 0);

    const body = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeConfiguration\"," ++
            "\"params\":{{\"settings\":{{\"tigerstyle\":{s}}}}}}}",
        .{settings},
    );

    defer gpa.free(body);

    try session.send(body);
}

fn named_session(
    session: *Session,
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const struct { text: []const u8, uri: []const u8 },
) !void {
    assert(options.uri.len > 0);

    try session.start(gpa, io);
    errdefer session.deinit();

    try initialize_with(session, gpa, "{\"workspace\":{\"configuration\":true}}");
    try expect_received(session, gpa, "workspace/configuration");
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[{\"extendSelect\":[\"TS032\"]}]}");
    try open_discard(session, gpa, &.{ .text = options.text, .uri = options.uri });
}

fn change_ranged(
    session: *Session,
    gpa: std.mem.Allocator,
    options: *const struct { changes: []const u8, uri: []const u8 },
    version: u32,
) !void {
    assert(options.uri.len > 0);
    assert(version > 0);

    const body = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":" ++
            "{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":{d}}}," ++
            "\"contentChanges\":[{s}]}}}}",
        .{ options.uri, version, options.changes },
    );

    defer gpa.free(body);

    try session.send(body);
}

fn diagnostic_request(session: *Session, gpa: std.mem.Allocator, id: u32, uri: []const u8) !void {
    assert(id > 0);
    assert(uri.len > 0);

    const body = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"textDocument/diagnostic\"," ++
            "\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}}}}}",
        .{ id, uri },
    );

    defer gpa.free(body);

    try session.send(body);
}

fn characters_of(gpa: std.mem.Allocator, published: []const u8) !Characters {
    assert(published.len > 0);

    const marker = "\"character\":";
    var characters: Characters = .empty;
    errdefer characters.deinit(gpa);

    var rest = published;

    for (0..published.len + 1) |_| {
        const index = std.mem.find(u8, rest, marker) orelse break;

        rest = rest[index + marker.len ..];

        const end = std.mem.findNone(u8, rest, "0123456789") orelse rest.len;

        try characters.append(gpa, try std.fmt.parseInt(u32, rest[0..end], 10));
        rest = rest[end..];
    }

    return characters;
}

fn expect_characters(gpa: std.mem.Allocator, published: []const u8, expected: []const u32) !void {
    assert(published.len > 0);
    assert(expected.len > 0);

    var characters = try characters_of(gpa, published);
    defer characters.deinit(gpa);

    if (!std.mem.eql(u32, expected, characters.items)) std.debug.print("{s}\n", .{published});

    try std.testing.expectEqualSlices(u32, expected, characters.items);
}

test "a handshake completes and shuts down" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    const response = try Session.initialize(&session, gpa);
    defer gpa.free(response);

    try expect_contains(&.{ .part = "\"id\":1", .text = response });
    try expect_contains(&.{ .part = "textDocumentSync", .text = response });
    try expect_contains(&.{ .part = "\"name\":\"tigerstyle-lsp\"", .text = response });
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"result\":null");
    try session.send(exit);
    try expect_finished(&session, gpa, 0);
}

test "the advertised capabilities name only what the server answers" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    const response = try Session.initialize(&session, gpa);
    defer gpa.free(response);

    try expect_contains(&.{ .part = "\"workspaceDiagnostics\":true", .text = response });

    try expect_contains(&.{
        .part = "\"commands\":[\"tigerstyle.suppressFile\",\"tigerstyle.suppressAll\"," ++
            "\"tigerstyle.printDebugInformation\"]",
        .text = response,
    });

    try expect_contains(&.{ .part = "\"resolveProvider\":false", .text = response });

    session.close();
}

test "a resolving client is told the server resolves" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try session.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize",
    ++
        \\"params":{"capabilities":{"textDocument":{"codeAction":{"resolveSupport":
    ++
        \\{"properties":["edit"]}}}}}}
    );

    try expect_received(&session, gpa, "\"resolveProvider\":true");

    session.close();
}

test "a request before initialize is refused" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try session.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "-32002");
    try expect_finished(&session, gpa, 1);
}

test "an unknown request is refused" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/definition","params":{}}
    );

    const response = try session.receive(gpa);
    defer gpa.free(response);

    try expect_contains(&.{ .part = "-32601", .text = response });
    try expect_contains(&.{ .part = "\"id\":2", .text = response });
    try expect_logged(&session, gpa, "frozen: ");
}

test "an unknown notification is ignored" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try session.send("{\"jsonrpc\":\"2.0\",\"method\":\"telemetry/event\",\"params\":{}}");
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"id\":3");
    try session.send(exit);
    try expect_finished(&session, gpa, 0);
}

test "a text identifier is echoed" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":"call-7","method":"textDocument/definition"}
    );

    try expect_received(&session, gpa, "\"id\":\"call-7\"");

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "a malformed message is answered with a parse error" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":}");
    try expect_received(&session, gpa, "-32700");

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "an oversized message is refused and the session survives" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const body = try gpa.alloc(u8, 5 * 1024 * 1024);
    defer gpa.free(body);

    @memset(body, ' ');

    const header = try gpa.print("Content-Length: {d}\r\n\r\n", .{body.len});
    defer gpa.free(header);

    try session.send_raw(&.{ .body = body, .header = header });
    try expect_received(&session, gpa, "-32600");
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"id\":5");
    try session.send(exit);
    try expect_finished(&session, gpa, 0);
}

test "a configuration carrying a selection reloads after freeze" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "select = [\"TS032\"]\n",
        .name = "selection",
    });

    defer workspace.deinit(gpa, io);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const notification = try Session.open(&session, gpa, &.{
        .text = "fn helper() {\\n    let valueMax = 1;\\n}\\n",
        .uri = workspace.uri,
    });

    defer gpa.free(notification);

    try expect_contains(&.{ .part = "TS032", .text = notification });

    var finished = try session.finish(gpa);
    defer finished.deinit(gpa);

    try expect_lacks(&.{ .part = "allocation guard tripped", .text = finished.stderr });
}

test "a configuration change pulls the editor settings" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"workspace\":{\"configuration\":true}}");
    try expect_received(&session, gpa, "workspace/configuration");
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[{}]}");
    try session.send(configuration_changed);

    const pull = try session.receive(gpa);
    defer gpa.free(pull);

    try expect_contains(&.{ .part = "workspace/configuration", .text = pull });
    try expect_contains(&.{ .part = "\"section\":\"tigerstyle\"", .text = pull });
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[{}]}");
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"id\":6");
    try session.send(exit);
    try expect_finished(&session, gpa, 0);
}

test "editor settings reach the open documents" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    try open_discard(&session, gpa, &.{
        .text = "fn helper() {\\n    let valueMax = 1;\\n}\\n",
        .uri = "file:///a.rs",
    });

    try configuration_answer(&session, gpa, "{\"extendSelect\":[\"TS032\"]}");
    try expect_received(&session, gpa, "TS032");

    session.close();
}

test "a file uri that names no path is linted without a configuration search" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const published = try Session.open(&session, gpa, &.{
        .text = "fn helper() {\\n    let valueMax = 1;\\n}\\n",
        .uri = "file://",
    });

    defer gpa.free(published);

    try std.testing.expect(std.mem.find(u8, published, "\"uri\":\"file://\"") != null);

    session.close();
}

test "a change whose tail is malformed marks the document out of step" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const published = try Session.open(&session, gpa, &.{
        .text = "fn walk(depth: u32) {\\n    walk(depth - 1);\\n}\\n",
        .uri = "file:///a.rs",
    });

    defer gpa.free(published);

    try expect_contains(&.{ .part = "TS001", .text = published });

    try session.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.rs","version":2},
    ++
        \\"contentChanges":[{"range":{"start":{"line":1,"character":0},"end":{"line":1,
    ++
        \\"character":20}},"text":"    let value = 1;"} {"text":"z"}]}}
    );

    try expect_received(&session, gpa, "-32700");

    try session.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.rs","version":3},
    ++
        \\"contentChanges":[]}}
    );

    try diagnostic_request(&session, gpa, 4, "file:///a.rs");
    try expect_received(&session, gpa, "\"items\":[]");

    var finished = try session.finish(gpa);
    defer finished.deinit(gpa);

    try expect_contains(&.{
        .part = "dropping a message that failed to parse",
        .text = finished.stderr,
    });

    try expect_contains(&.{
        .part = "marking a document out of step with its client",
        .text = finished.stderr,
    });

    try expect_contains(&.{
        .part = "dropping a change for a document that is out of step",
        .text = finished.stderr,
    });
}

test "a backward range after an applied one takes the document out of step" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    try open_discard(&session, gpa, &.{
        .text = "fn walk(depth: u32) {\\n    walk(depth - 1);\\n}\\n",
        .uri = "file:///a.rs",
    });

    try session.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.rs","version":2},
    ++
        \\"contentChanges":[{"range":{"start":{"line":1,"character":0},"end":{"line":1,
    ++
        \\"character":20}},"text":"    let value = 1;"},{"range":{"start":{"line":2,
    ++
        \\"character":0},"end":{"line":0,"character":0}},"text":"x"}]}}
    );

    try session.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.rs","version":3},
    ++
        \\"contentChanges":[]}}
    );

    var finished = try session.finish(gpa);
    defer finished.deinit(gpa);

    try expect_contains(&.{
        .part = "marking a document out of step with its client",
        .text = finished.stderr,
    });

    try expect_contains(&.{
        .part = "dropping a change for a document that is out of step",
        .text = finished.stderr,
    });
}

test "a document out of step offers no code actions or stale diagnostics" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try open_discard(&session, gpa, &.{ .text = "# this is a note.\\n", .uri = "file:///a.py" });
    try configuration_answer(&session, gpa, "{\"extendSelect\":[\"TS031\"]}");
    try expect_received(&session, gpa, "TS031");

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes = "{\"range\":{\"start\":{\"line\":0,\"character\":0}," ++
                "\"end\":{\"line\":1,\"character\":0}},\"text\":\"\"}," ++
                "{\"range\":{\"start\":{\"line\":2,\"character\":0}," ++
                "\"end\":{\"line\":2,\"character\":0}},\"text\":\"x\"}",
            .uri = "file:///a.py",
        },
        2,
    );

    try session.send(
        \\{"jsonrpc":"2.0","id":5,"method":"textDocument/codeAction",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.py"},"range":{"start":{"line":0,
    ++
        \\"character":0},"end":{"line":0,"character":0}},"context":{"diagnostics":[]}}}
    );

    try expect_received(&session, gpa, "\"result\":[]");
    try diagnostic_request(&session, gpa, 6, "file:///a.py");
    try expect_received(&session, gpa, "\"items\":[]");

    try session.send(
        \\{"jsonrpc":"2.0","id":7,"method":"textDocument/hover",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.py"},"position":{"line":0,"character":0}}}
    );

    try expect_received(&session, gpa, "\"result\":null");

    try session.send(
        \\{"jsonrpc":"2.0","id":8,"method":"codeAction/resolve",
    ++
        \\"params":{"title":"Suppress this finding on its line","kind":"quickfix",
    ++
        \\"data":{"kind":"suppressLine","line":0,"rule":"TS031","uri":"file:///a.py"}}}
    );

    const resolved = try session.receive(gpa);
    defer gpa.free(resolved);

    try expect_lacks(&.{ .part = "\"edit\"", .text = resolved });
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"result\":null");
    try session.send(exit);
    try expect_finished(&session, gpa, 0);
}

test "editor only never reads the file chain" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "extend_select = [\"TS032\"]\n",
        .name = "editor-only",
    });

    defer workspace.deinit(gpa, io);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const published = try Session.open(&session, gpa, &.{
        .text = "fn helper() {\\n    let valueMax = 1;\\n}\\n",
        .uri = workspace.uri,
    });

    defer gpa.free(published);

    try expect_contains(&.{ .part = "TS032", .text = published });
    try configuration_answer(&session, gpa, "{\"configurationPreference\":\"editorOnly\"}");

    const republished = try session.receive(gpa);
    defer gpa.free(republished);

    try expect_lacks(&.{ .part = "TS032", .text = republished });

    session.close();
}

test "a change reuses the file chain until a watched file or a save refreshes it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = chain_selected,
        .name = "chain-cache",
    });

    defer workspace.deinit(gpa, io);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const opened = try Session.open(&session, gpa, &.{ .text = named_text, .uri = workspace.uri });
    defer gpa.free(opened);

    try expect_contains(&.{ .part = "TS032", .text = opened });
    try chain_write(gpa, io, &workspace, "extend_select = []\n");

    const kept = try notified(&session, gpa, chain_changed, .{ workspace.uri, named_text });
    defer gpa.free(kept);

    try expect_contains(&.{ .part = "TS032", .text = kept });

    const refreshed = try notified(&session, gpa, chain_watched, .{workspace.uri});
    defer gpa.free(refreshed);

    try expect_lacks(&.{ .part = "TS032", .text = refreshed });
    try chain_write(gpa, io, &workspace, chain_selected);

    const saved = try notified(&session, gpa, chain_saved, .{workspace.uri});
    defer gpa.free(saved);

    try expect_contains(&.{ .part = "TS032", .text = saved });

    session.close();
}

const chain_selected = "extend_select = [\"TS032\"]\n";

const chain_changed =
    "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":" ++
    "{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":2}}," ++
    "\"contentChanges\":[{{\"text\":\"{s}\"}}]}}}}";

const chain_saved =
    "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didSave\"," ++
    "\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}}}}}";

const chain_watched =
    "{{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeWatchedFiles\"," ++
    "\"params\":{{\"changes\":[{{\"uri\":\"{s}\",\"type\":2}}]}}}}";

fn chain_write(
    gpa: std.mem.Allocator,
    io: std.Io,
    workspace: *const Workspace,
    config: []const u8,
) !void {
    assert(workspace.root.len > 0);
    assert(config.len > 0);

    const path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "tigerstyle.toml" });
    defer gpa.free(path);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = config });
}

fn notified(
    session: *Session,
    gpa: std.mem.Allocator,
    comptime format: []const u8,
    arguments: anytype,
) ![]u8 {
    comptime assert(format.len > 0);
    comptime assert(@typeInfo(@TypeOf(arguments)) == .@"struct");

    const body = try gpa.print(format, arguments);
    defer gpa.free(body);

    try session.send(body);

    return session.receive(gpa);
}

test "editor first wins over the file chain" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "line_length_max = 200\n",
        .name = "editor-first",
    });

    defer workspace.deinit(gpa, io);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(gpa);

    try long.appendSlice(gpa, "fn helper() {\\n    let value = 1; // ");

    for (0..25) |_| try long.appendSlice(gpa, "word ");

    try long.appendSlice(gpa, "\\n}\\n");
    try open_discard(&session, gpa, &.{ .text = long.items, .uri = workspace.uri });

    try configuration_answer(
        &session,
        gpa,
        "{\"configurationPreference\":\"editorFirst\",\"lineLengthMax\":80}",
    );

    try expect_received(&session, gpa, "TS012");

    session.close();
}

test "a bad editor selector is reported by name" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try configuration_answer(&session, gpa, "{\"extendSelect\":[\"nonsense\"]}");

    const message = try session.receive(gpa);
    defer gpa.free(message);

    try expect_contains(&.{ .part = "window/showMessage", .text = message });

    try expect_contains(&.{
        .part = "tigerstyle.extendSelect: the selector names no rule",
        .text = message,
    });

    try expect_contains(&.{ .part = "(named by the editor settings)", .text = message });

    session.close();
}

test "an open publishes diagnostics" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const notification = try Session.open(&session, gpa, &.{
        .text = "fn main() {}",
        .uri = "file:///a.rs",
    });

    defer gpa.free(notification);

    try expect_contains(&.{ .part = "textDocument/publishDiagnostics", .text = notification });
    try expect_contains(&.{ .part = "\"uri\":\"file:///a.rs\"", .text = notification });
    try expect_contains(&.{ .part = "\"diagnostics\":[]", .text = notification });

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "a change republishes for the new version" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try open_discard(&session, gpa, &.{ .text = "fn main() {}", .uri = "file:///a.rs" });

    try session.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.rs","version":2},
    ++
        \\"contentChanges":[{"text":"fn main() {\n}\n"}]}}
    );

    try expect_received(&session, gpa, "\"version\":2");

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "a burst of changes past a pipe's capacity is answered in order" {
    const gpa = std.testing.allocator;
    const change = "{\"text\":\"" ++ burst_text ++ "\"}";
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try open_discard(&session, gpa, &.{ .text = named_text, .uri = "file:///a.rs" });

    for (0..burst_change_count) |index| {
        try change_ranged(
            &session,
            gpa,
            &.{
                .changes = change,
                .uri = "file:///a.rs",
            },
            @intCast(index + 2),
        );
    }

    const marker_format = "\"version\":{d},\"diagnostics\"";
    var marker_bytes: [64]u8 = undefined;
    var published_bytes: u64 = 0;

    for (0..burst_change_count) |index| {
        const marker = try std.mem.print(&marker_bytes, marker_format, .{index + 2});
        const message = try session.receive(gpa);
        defer gpa.free(message);

        try expect_contains(&.{ .part = "textDocument/publishDiagnostics", .text = message });
        try expect_contains(&.{ .part = marker, .text = message });

        published_bytes += message.len;
    }

    try std.testing.expect(published_bytes > burst_published_bytes_min);

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "a close clears the diagnostics" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try open_discard(&session, gpa, &.{ .text = "fn main() {}", .uri = "file:///a.rs" });

    try session.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didClose",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.rs"}}}
    );

    try expect_received(&session, gpa, "\"diagnostics\":[]");
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"id\":9");

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "an oversized file is rejected with a diagnostic" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const text = try gpa.alloc(u8, 2 * 1024 * 1024);
    defer gpa.free(text);

    @memset(text, 'x');

    const notification = try Session.open(&session, gpa, &.{
        .text = text,
        .uri = "file:///big.rs",
    });

    defer gpa.free(notification);

    try expect_contains(&.{ .part = "larger than tigerstyle-lsp analyzes", .text = notification });

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "opens past the document count are refused with a notice" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    for (0..64) |index| {
        const uri = try gpa.print("file:///{d}.rs", .{index});
        defer gpa.free(uri);

        try open_discard(&session, gpa, &.{ .text = "fn main() {}", .uri = uri });
    }

    try Session.send_open(&session, gpa, &.{
        .text = "fn main() {}",
        .uri = "file:///overflow.rs",
    });

    const notice = try session.receive(gpa);
    defer gpa.free(notice);

    try expect_contains(&.{ .part = "textDocument/publishDiagnostics", .text = notice });
    try expect_contains(&.{ .part = "\"uri\":\"file:///overflow.rs\"", .text = notice });
    try expect_contains(&.{ .part = "at most 64 open documents", .text = notice });

    try session.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didClose",
    ++
        \\"params":{"textDocument":{"uri":"file:///overflow.rs"}}}
    );

    const cleared = try session.receive(gpa);
    defer gpa.free(cleared);

    try expect_contains(&.{ .part = "textDocument/publishDiagnostics", .text = cleared });
    try expect_contains(&.{ .part = "\"uri\":\"file:///overflow.rs\"", .text = cleared });
    try expect_contains(&.{ .part = "\"diagnostics\":[]", .text = cleared });

    try session.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"id\":9");
    try expect_logged(&session, gpa, "refusing an open past 64 documents");
}

test "an open publishes rule findings" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const notification = try Session.open(&session, gpa, &.{
        .text = "fn main() {\\n   let value = 1;\\n}\\n",
        .uri = "file:///a.rs",
    });

    defer gpa.free(notification);

    try expect_contains(&.{ .part = "TS029", .text = notification });
    try expect_contains(&.{ .part = "\"source\":\"tigerstyle-lsp\"", .text = notification });
    try expect_contains(&.{ .part = "3 columns", .text = notification });

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "a suppressed finding is not published" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const notification = try Session.open(&session, gpa, &.{
        .text = "fn main() {\\n    // tigerstyle-ignore: TS029\\n   let value = 1;\\n}\\n",
        .uri = "file:///a.rs",
    });

    defer gpa.free(notification);

    try expect_contains(&.{ .part = "\"diagnostics\":[]", .text = notification });

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "a file of an unknown language carries no findings" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const notification = try Session.open(&session, gpa, &.{
        .text = "   not code at all\\n",
        .uri = "file:///notes.txt",
    });

    defer gpa.free(notification);

    try expect_contains(&.{ .part = "\"diagnostics\":[]", .text = notification });

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "a hover over a finding explains the rule" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    try open_discard(&session, gpa, &.{
        .text = "fn main() {\\n   let value = 1;\\n}\\n",
        .uri = "file:///a.rs",
    });

    try session.send(
        \\{"jsonrpc":"2.0","id":7,"method":"textDocument/hover",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.rs"},"position":{"line":1,
    ++
        \\"character":0}}}
    );

    const response = try session.receive(gpa);
    defer gpa.free(response);

    try expect_contains(&.{ .part = "four-space-indent", .text = response });
    try expect_contains(&.{ .part = "markdown", .text = response });

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "a hover away from a finding returns nothing" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try open_discard(&session, gpa, &.{ .text = "fn main() {}\\n", .uri = "file:///a.rs" });

    try session.send(
        \\{"jsonrpc":"2.0","id":8,"method":"textDocument/hover",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.rs"},"position":{"line":0,
    ++
        \\"character":3}}}
    );

    try expect_received(&session, gpa, "\"result\":null");

    var finished = try session.finish(gpa);

    finished.deinit(gpa);
}

test "an incremental change splices the document" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    try Session.send_open(&session, gpa, &.{
        .text = "fn helper() {\\n    let value = 1;\\n}\\n",
        .uri = "file:///tmp/a.rs",
    });

    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange",
    ++
        \\"params":{"textDocument":{"uri":"file:///tmp/a.rs","version":2},
    ++
        \\"contentChanges":[{"range":{"start":{"line":1,"character":8},"end":{"line":1,
    ++
        \\"character":13}},"text":"valueMax"}]}}
    );

    try expect_received(&session, gpa, "publishDiagnostics");

    try session.send(
        \\{"jsonrpc":"2.0","id":9,"method":"textDocument/hover",
    ++
        \\"params":{"textDocument":{"uri":"file:///tmp/a.rs"},"position":{"line":1,
    ++
        \\"character":9}}}
    );

    try expect_received(&session, gpa, "\"id\":9");

    session.close();
}

test "a utf eight client gets utf eight columns" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try session.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize",
    ++
        \\"params":{"capabilities":{"general":{"positionEncodings":["utf-8",
    ++
        \\"utf-16"]}}}}
    );

    try expect_received(&session, gpa, "\"positionEncoding\":\"utf-8\"");

    session.close();
}

test "a pull client gets a report rather than a publish" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try session.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize",
    ++
        \\"params":{"capabilities":{"textDocument":{"diagnostic":{"dynamicRegistration":
    ++
        \\false}}}}}
    );

    try expect_received(&session, gpa, "diagnosticProvider");
    try Session.send_open(&session, gpa, &.{ .text = python_star, .uri = "file:///tmp/a.py" });
    try diagnostic_request(&session, gpa, 2, "file:///tmp/a.py");

    const report = try session.receive(gpa);
    defer gpa.free(report);

    try expect_contains(&.{ .part = "\"kind\":\"full\"", .text = report });
    try expect_contains(&.{ .part = "TS011", .text = report });

    session.close();
}

test "a code action offers a suppression" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try Session.send_open(&session, gpa, &.{ .text = python_star, .uri = "file:///tmp/a.py" });
    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/codeAction",
    ++
        \\"params":{"textDocument":{"uri":"file:///tmp/a.py"},
    ++
        \\"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},
    ++
        \\"context":{"diagnostics":[]}}}
    );

    const actions = try session.receive(gpa);
    defer gpa.free(actions);

    try expect_contains(&.{ .part = "tigerstyle-ignore:", .text = actions });
    try expect_contains(&.{ .part = "tigerstyle-file-ignore:", .text = actions });

    session.close();
}

test "the debug command answers" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":4,"method":"workspace/executeCommand",
    ++
        \\"params":{"command":"tigerstyle.printDebugInformation","arguments":[]}}
    );

    try expect_received(&session, gpa, "\"id\":4");

    session.close();
}

test "a workspace diagnostic reports every open document" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try Session.send_open(&session, gpa, &.{ .text = python_star, .uri = "file:///a.py" });
    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"workspace/diagnostic",
    ++
        \\"params":{"previousResultIds":[]}}
    );

    const report = try session.receive(gpa);
    defer gpa.free(report);

    try expect_contains(&.{ .part = "\"kind\":\"full\"", .text = report });
    try expect_contains(&.{ .part = "TS011", .text = report });
    try expect_contains(&.{ .part = "\"uri\":\"file:///a.py\"", .text = report });

    session.close();
}

test "a matching previous result id reports unchanged" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try Session.send_open(&session, gpa, &.{ .text = python_star, .uri = "file:///a.py" });
    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"workspace/diagnostic",
    ++
        \\"params":{"previousResultIds":[]}}
    );

    const report = try session.receive(gpa);
    defer gpa.free(report);

    const result_id = try result_id_of(report);

    const body = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"workspace/diagnostic\"," ++
            "\"params\":{{\"previousResultIds\":[{{\"uri\":\"file:///a.py\"," ++
            "\"value\":\"{s}\"}}]}}}}",
        .{result_id},
    );

    defer gpa.free(body);

    try session.send(body);

    const second = try session.receive(gpa);
    defer gpa.free(second);

    try expect_contains(&.{ .part = "\"kind\":\"unchanged\"", .text = second });
    try expect_lacks(&.{ .part = "TS011", .text = second });

    session.close();
}

fn result_id_of(report: []const u8) ![]const u8 {
    assert(report.len > 0);

    const marker = "\"resultId\":\"";
    const found = std.mem.find(u8, report, marker) orelse return error.TestUnexpectedResult;
    const start = found + marker.len;
    const end = std.mem.findScalarPos(u8, report, start, '"') orelse {
        return error.TestUnexpectedResult;
    };

    try std.testing.expect(end > start);

    return report[start..end];
}

test "a short workspace sweep emits no progress" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try Session.send_open(&session, gpa, &.{ .text = python_star, .uri = "file:///a.py" });
    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"workspace/diagnostic",
    ++
        \\"params":{"workDoneToken":"tigerstyle-lsp-1"}}
    );

    const report = try session.receive(gpa);
    defer gpa.free(report);

    try expect_contains(&.{ .part = "\"id\":2", .text = report });
    try expect_lacks(&.{ .part = "$/progress", .text = report });

    session.close();
}

test "a resolving client gets a suppression action without an edit" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(
        &session,
        gpa,
        "{\"textDocument\":{\"codeAction\":{\"resolveSupport\":{\"properties\":[\"edit\"]}}}}",
    );

    try Session.send_open(&session, gpa, &.{ .text = python_star, .uri = "file:///a.py" });
    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/codeAction",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.py"},"range":{"start":{"line":0,
    ++
        \\"character":0},"end":{"line":0,"character":0}},"context":{"diagnostics":[]}}}
    );

    const actions = try session.receive(gpa);
    defer gpa.free(actions);

    try expect_contains(&.{ .part = "\"kind\":\"suppressLine\"", .text = actions });
    try expect_contains(&.{ .part = "\"kind\":\"suppressFile\"", .text = actions });
    try expect_contains(&.{ .part = "\"rule\":\"TS011\"", .text = actions });

    try session.send(
        \\{"jsonrpc":"2.0","id":3,"method":"codeAction/resolve",
    ++
        \\"params":{"title":"Suppress this finding on its line","kind":"quickfix",
    ++
        \\"data":{"kind":"suppressLine","line":0,"rule":"TS011","uri":"file:///a.py"}}}
    );

    const resolved = try session.receive(gpa);
    defer gpa.free(resolved);

    try expect_contains(&.{ .part = "tigerstyle-ignore: TS011", .text = resolved });
    try expect_contains(&.{ .part = "\"changes\"", .text = resolved });

    session.close();
}

test "a stale resolve payload returns the action untouched" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"codeAction/resolve",
    ++
        \\"params":{"title":"Suppress this finding on its line","kind":"quickfix",
    ++
        \\"data":{"kind":"suppressLine","line":0,"rule":"TS011",
    ++
        \\"uri":"file:///gone.py"}}}
    );

    const resolved = try session.receive(gpa);
    defer gpa.free(resolved);

    try expect_contains(&.{ .part = "\"title\":\"Suppress", .text = resolved });
    try expect_lacks(&.{ .part = "\"edit\"", .text = resolved });

    session.close();
}

test "the suppress all command applies one edit" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"workspace\":{\"applyEdit\":true}}");
    try Session.send_open(&session, gpa, &.{ .text = python_star, .uri = "file:///a.py" });
    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"workspace/executeCommand",
    ++
        \\"params":{"command":"tigerstyle.suppressAll","arguments":["file:///a.py"]}}
    );

    const edit = try session.receive(gpa);
    defer gpa.free(edit);

    try expect_contains(&.{ .part = "workspace/applyEdit", .text = edit });
    try expect_contains(&.{ .part = "tigerstyle-file-ignore: TS011", .text = edit });

    session.close();
}

test "the suppress file command lands after a shebang" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"workspace\":{\"applyEdit\":true}}");

    try Session.send_open(&session, gpa, &.{
        .text = "#!/usr/bin/env python3\\nfrom os import *\\n",
        .uri = "file:///a.py",
    });

    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"workspace/executeCommand",
    ++
        \\"params":{"command":"tigerstyle.suppressFile","arguments":["file:///a.py"]}}
    );

    const edit = try session.receive(gpa);
    defer gpa.free(edit);

    try expect_contains(&.{ .part = "tigerstyle-file-ignore: *", .text = edit });
    try expect_contains(&.{ .part = "\"line\":1", .text = edit });

    session.close();
}

test "a command without apply edit support is dropped" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try Session.send_open(&session, gpa, &.{ .text = python_star, .uri = "file:///a.py" });
    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"workspace/executeCommand",
    ++
        \\"params":{"command":"tigerstyle.suppressAll","arguments":["file:///a.py"]}}
    );

    const response = try session.receive(gpa);
    defer gpa.free(response);

    try expect_contains(&.{ .part = "\"result\":null", .text = response });
    try expect_lacks(&.{ .part = "applyEdit", .text = response });

    session.close();
}

test "fix on save applies the safe fixes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "extend_select = [\"TS031\"]\n",
        .name = "fix-on-save",
    });

    defer workspace.deinit(gpa, io);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"workspace\":{\"applyEdit\":true}}");
    try configuration_answer(&session, gpa, "{\"fixOnSave\":true}");

    try Session.send_open(&session, gpa, &.{
        .text = "// a note about the work\\nfn helper() {}\\n",
        .uri = workspace.uri,
    });

    try discard(&session, gpa);

    const saved = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didSave\"," ++
            "\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}}}}}",
        .{workspace.uri},
    );

    defer gpa.free(saved);

    try session.send(saved);

    const edit = try session.receive(gpa);
    defer gpa.free(edit);

    try expect_contains(&.{ .part = "TigerStyle: Fix all on save", .text = edit });
    try expect_contains(&.{ .part = "workspace/applyEdit", .text = edit });
    try expect_received(&session, gpa, "publishDiagnostics");

    var finished = try session.finish(gpa);
    defer finished.deinit(gpa);

    try expect_lacks(&.{ .part = "allocation guard tripped", .text = finished.stderr });
}

test "a diagnostic tag rides on the unnecessary rules" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const notification = try Session.open(&session, gpa, &.{
        .text = python_star,
        .uri = "file:///a.py",
    });

    defer gpa.free(notification);

    try expect_contains(&.{ .part = "\"tags\":[1]", .text = notification });

    const quiet = try Session.open(&session, gpa, &.{
        .text = "def f(a, b, c, d, e, g, h, i):\\n    pass\\n",
        .uri = "file:///b.py",
    });

    defer gpa.free(quiet);

    try expect_lacks(&.{ .part = "\"tags\"", .text = quiet });

    session.close();
}

test "a root uri initialize survives the freeze" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    const response = try Session.initialize_rooted(
        &session,
        gpa,
        "\"rootUri\":\"file:///workspace\"",
    );

    defer gpa.free(response);

    try expect_contains(&.{ .part = "\"id\":1", .text = response });
    try expect_contains(&.{ .part = "textDocumentSync", .text = response });

    session.close();
}

test "a workspace folders initialize survives the freeze" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    const response = try Session.initialize_rooted(
        &session,
        gpa,
        \\"workspaceFolders":[{"uri":"file:///workspace","name":"workspace"}]
        ,
    );

    defer gpa.free(response);

    try expect_contains(&.{ .part = "\"id\":1", .text = response });
    try expect_contains(&.{ .part = "textDocumentSync", .text = response });

    session.close();
}

test "a root uri and workspace folders initialize survives the freeze" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    const response = try Session.initialize_rooted(
        &session,
        gpa,
        \\"rootUri":"file:///workspace",
        ++
            \\"workspaceFolders":[{"uri":"file:///workspace/one","name":"one"},
        ++
            \\{"uri":"file:///workspace/two","name":"two"}]
        ,
    );

    defer gpa.free(response);

    try expect_contains(&.{ .part = "\"id\":1", .text = response });
    try expect_contains(&.{ .part = "textDocumentSync", .text = response });

    session.close();
}

test "a code action filters by the requested kind" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try Session.send_open(&session, gpa, &.{ .text = python_star, .uri = "file:///tmp/a.py" });
    try discard(&session, gpa);
    try action_request(&session, gpa, 3, "[\"source.fixAll\"]");

    const fix_all = try session.receive(gpa);
    defer gpa.free(fix_all);

    try expect_lacks(&.{ .part = "tigerstyle-ignore:", .text = fix_all });
    try action_request(&session, gpa, 4, "[\"quickfix\"]");

    const quickfix = try session.receive(gpa);
    defer gpa.free(quickfix);

    try expect_contains(&.{ .part = "tigerstyle-ignore:", .text = quickfix });
    try expect_lacks(&.{ .part = "source.fixAll.tigerstyle", .text = quickfix });
    try action_request(&session, gpa, 5, "[\"refactor\"]");
    try expect_received(&session, gpa, "\"result\":[]");

    session.close();
}

test "fix all holds one fix of a group" {
    const gpa = std.testing.allocator;
    const mark = "# tigerstyle-ignore: ";
    const stacked = mark ++ "TS999\\n" ++ mark ++ "TS998\\n\\nvalue = 1\\n";
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try configuration_answer(&session, gpa, "{\"preview\":true}");
    try Session.send_open(&session, gpa, &.{ .text = stacked, .uri = "file:///tmp/a.py" });
    try discard(&session, gpa);
    try action_request(&session, gpa, 3, "[\"source.fixAll\"]");

    const fix_all = try session.receive(gpa);
    defer gpa.free(fix_all);

    try expect_contains(&.{ .part = "source.fixAll.tigerstyle", .text = fix_all });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, fix_all, "\"newText\""));

    session.close();
}

fn action_request(session: *Session, gpa: std.mem.Allocator, id: u32, only: []const u8) !void {
    assert(id > 0);
    assert(only.len > 0);

    const body = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"textDocument/codeAction\"," ++
            "\"params\":{{\"textDocument\":{{\"uri\":\"file:///tmp/a.py\"}}," ++
            "\"range\":{{\"start\":{{\"line\":0,\"character\":0}}," ++
            "\"end\":{{\"line\":0,\"character\":0}}}}," ++
            "\"context\":{{\"diagnostics\":[],\"only\":{s}}}}}}}",
        .{ id, only },
    );

    defer gpa.free(body);

    try session.send(body);
}

test "a code action answers after another document is linted" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try open_discard(&session, gpa, &.{ .text = bare_except, .uri = "file:///tmp/a.py" });
    try open_discard(&session, gpa, &.{ .text = "value = 1\\n", .uri = "file:///tmp/b.py" });

    try session.send(
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/codeAction",
    ++
        \\"params":{"textDocument":{"uri":"file:///tmp/a.py"},
    ++
        \\"range":{"start":{"line":2,"character":0},"end":{"line":2,"character":0}},
    ++
        \\"context":{"diagnostics":[],"only":["quickfix"]}}}
    );

    const actions = try session.receive(gpa);
    defer gpa.free(actions);

    try expect_contains(&.{ .part = "tigerstyle-ignore: TS009", .text = actions });
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"result\":null");
    try session.send(exit);
    try expect_finished(&session, gpa, 0);
}

test "a code action offers its own fixes after another document's are linted" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try configuration_answer(&session, gpa, "{\"extendSelect\":[\"TS031\"]}");
    try open_discard(&session, gpa, &.{ .text = comment_lower, .uri = "file:///tmp/a.py" });
    try open_discard(&session, gpa, &.{ .text = comment_unspaced, .uri = "file:///tmp/b.py" });
    try action_request(&session, gpa, 3, "[\"quickfix\",\"source.fixAll\"]");

    const actions = try session.receive(gpa);
    defer gpa.free(actions);

    try expect_contains(&.{ .part = "Capitalize the first word", .text = actions });
    try expect_contains(&.{ .part = "\"newText\":\"T\"", .text = actions });
    try expect_lacks(&.{ .part = "Insert a space", .text = actions });
    try expect_lacks(&.{ .part = "\"newText\":\" \"", .text = actions });

    session.close();
}

test "the initialize result carries the editor capabilities" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    const response = try Session.initialize(&session, gpa);
    defer gpa.free(response);

    try expect_contains(&.{ .part = "\"identifier\":\"tigerstyle-lsp\"", .text = response });
    try expect_contains(&.{ .part = "\"source.fixAll\"", .text = response });
    try expect_contains(&.{ .part = "\"workspaceFolders\"", .text = response });
    try expect_contains(&.{ .part = "\"changeNotifications\":true", .text = response });

    session.close();
}

test "two changes in one message apply in order" {
    const gpa = std.testing.allocator;
    const uri = "file:///tmp/ordered.rs";
    var session: Session = undefined;

    try named_session(&session, gpa, std.testing.io, &.{
        .text = "fn helper() {\\n    let a = 1; let b = 2;\\n}\\n",
        .uri = uri,
    });

    defer session.deinit();

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes =
            \\{"range":{"start":{"line":1,"character":8},"end":{"line":1,"character":9}},
            ++
                \\"text":"alphaName"},
            ++
                "\n           " ++
                \\{"range":{"start":{"line":1,"character":27},"end":{"line":1,"character":28}},
            ++
                \\"text":"betaName"}
            ,
            .uri = uri,
        },
        2,
    );

    const published = try session.receive(gpa);
    defer gpa.free(published);

    try expect_contains(&.{ .part = "TS032", .text = published });
    try expect_characters(gpa, published, &.{ 8, 17, 27, 35 });

    session.close();
}

test "a non bmp character shifts the columns a utf sixteen client reads" {
    const gpa = std.testing.allocator;
    const uri = "file:///tmp/wide.rs";
    var session: Session = undefined;

    try named_session(&session, gpa, std.testing.io, &.{ .text = wide_text, .uri = uri });
    defer session.deinit();

    try diagnostic_request(&session, gpa, 7, uri);

    const report = try session.receive(gpa);
    defer gpa.free(report);

    try expect_contains(&.{ .part = "TS032", .text = report });
    try expect_characters(gpa, report, &.{ 22, 30 });

    session.close();
}

test "a non bmp character shifts them further for a utf eight client" {
    const gpa = std.testing.allocator;
    const uri = "file:///tmp/wide.rs";
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try session.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":null,
    ++
        \\"rootUri":null,"capabilities":{"general":{"positionEncodings":["utf-8",
    ++
        \\"utf-16"]}}}}
    );

    try expect_received(&session, gpa, "\"positionEncoding\":\"utf-8\"");
    try session.send(initialized);
    try open_discard(&session, gpa, &.{ .text = wide_text, .uri = uri });
    try configuration_answer(&session, gpa, "{\"extendSelect\":[\"TS032\"]}");

    const published = try session.receive(gpa);
    defer gpa.free(published);

    try expect_contains(&.{ .part = "TS032", .text = published });
    try expect_characters(gpa, published, &.{ 24, 32 });

    session.close();
}

test "a backward first range marks the document out of step" {
    const gpa = std.testing.allocator;
    const uri = "file:///tmp/backward.rs";
    var session: Session = undefined;

    try named_session(&session, gpa, std.testing.io, &.{ .text = named_text, .uri = uri });
    defer session.deinit();

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes =
            \\{"range":{"start":{"line":1,"character":13},"end":{"line":1,"character":8}},
            ++
                \\"text":"x"}
            ,
            .uri = uri,
        },
        2,
    );

    try diagnostic_request(&session, gpa, 8, uri);

    const report = try session.receive(gpa);
    defer gpa.free(report);

    try expect_contains(&.{ .part = "\"id\":8", .text = report });
    try expect_contains(&.{ .part = "\"items\":[]", .text = report });

    try expect_logged(&session, gpa, "marking a document out of step with its client");
}

test "a first range past the end marks the document out of step" {
    const gpa = std.testing.allocator;
    const uri = "file:///tmp/beyond.rs";
    var session: Session = undefined;

    try named_session(&session, gpa, std.testing.io, &.{ .text = named_text, .uri = uri });
    defer session.deinit();

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes =
            \\{"range":{"start":{"line":99,"character":0},"end":{"line":99,"character":4}},
            ++
                \\"text":"x"}
            ,
            .uri = uri,
        },
        2,
    );

    try diagnostic_request(&session, gpa, 8, uri);

    const report = try session.receive(gpa);
    defer gpa.free(report);

    try expect_contains(&.{ .part = "\"id\":8", .text = report });
    try expect_contains(&.{ .part = "\"items\":[]", .text = report });

    try expect_logged(&session, gpa, "marking a document out of step with its client");
}

test "an edit that removes the violation publishes nothing" {
    const gpa = std.testing.allocator;
    const uri = "file:///tmp/healed.rs";
    var session: Session = undefined;

    try named_session(&session, gpa, std.testing.io, &.{ .text = named_text, .uri = uri });
    defer session.deinit();

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes =
            \\{"range":{"start":{"line":1,"character":8},"end":{"line":1,"character":16}},
            ++
                \\"text":"value"}
            ,
            .uri = uri,
        },
        2,
    );

    const published = try session.receive(gpa);
    defer gpa.free(published);

    try expect_contains(&.{ .part = "publishDiagnostics", .text = published });
    try expect_contains(&.{ .part = "\"diagnostics\":[]", .text = published });

    session.close();
}

fn opened_reports(
    session: *Session,
    gpa: std.mem.Allocator,
    options: *const struct { code: []const u8, path: []const u8, reported: bool },
) !void {
    assert(options.code.len > 0);
    assert(options.path.len > 0);

    const uri = try Session.uri_of(gpa, options.path);
    defer gpa.free(uri);

    const published = try Session.open(session, gpa, &.{ .text = assertion_caught, .uri = uri });
    defer gpa.free(published);

    if (options.reported) return expect_contains(&.{ .part = options.code, .text = published });
    return expect_lacks(&.{ .part = options.code, .text = published });
}

test "a workspace folder under a test named directory leaves its files production code" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    const response = try Session.initialize_rooted(
        &session,
        gpa,
        \\"workspaceFolders":[{"uri":"file:///workspace/bench/proj","name":"proj"}]
        ,
    );

    gpa.free(response);

    const production = try Session.open(&session, gpa, &.{
        .text = assertion_caught,
        .uri = "file:///workspace/bench/proj/app/views.py",
    });

    defer gpa.free(production);

    try expect_contains(&.{ .part = "TS052", .text = production });

    const helper = try Session.open(&session, gpa, &.{
        .text = assertion_caught,
        .uri = "file:///workspace/bench/proj/tests/helpers.py",
    });

    defer gpa.free(helper);

    try expect_lacks(&.{ .part = "TS052", .text = helper });

    session.close();
}

test "a configuration under a test named directory leaves its files production code" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "line_length_max = 100\n",
        .name = "project-root",
    });

    defer workspace.deinit(gpa, io);

    const project = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "bench", "proj" });
    defer gpa.free(project);

    const config_path = try std.Io.Dir.path.join(gpa, &.{ project, "tigerstyle.toml" });
    defer gpa.free(config_path);

    const views = try std.Io.Dir.path.join(gpa, &.{ project, "app", "views.py" });
    defer gpa.free(views);

    const helpers = try std.Io.Dir.path.join(gpa, &.{ project, "tests", "helpers.py" });
    defer gpa.free(helpers);

    const config_text = "line_length_max = 100\n";

    try std.Io.Dir.cwd().createDirPath(io, project);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = config_text });

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try opened_reports(&session, gpa, &.{ .code = "TS052", .path = views, .reported = true });
    try opened_reports(&session, gpa, &.{ .code = "TS052", .path = helpers, .reported = false });

    session.close();
}

fn opened_under(
    session: *Session,
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const struct { directory: []const u8, reported: bool, root: []const u8 },
) !void {
    assert(options.directory.len > 0);
    assert(options.root.len > 0);

    const directory = try std.Io.Dir.path.join(gpa, &.{ options.root, options.directory });
    defer gpa.free(directory);

    const path = try std.Io.Dir.path.join(gpa, &.{ directory, "views.py" });
    defer gpa.free(path);

    try std.Io.Dir.cwd().createDirPath(io, directory);

    try opened_reports(session, gpa, &.{
        .code = "TS052",
        .path = path,
        .reported = options.reported,
    });
}

test "a document an extended exclusion or a default skip covers publishes no findings" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "extend_exclude = [\"third_party\"]\ninclude = [\"src/*.py\"]\n",
        .name = "extend-exclude",
    });

    defer workspace.deinit(gpa, io);

    const root = workspace.root;
    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try opened_under(&session, gpa, io, &.{ .directory = "src", .reported = true, .root = root });
    try opened_under(&session, gpa, io, &.{ .directory = "other", .reported = true, .root = root });

    try opened_under(&session, gpa, io, &.{
        .directory = "third_party",
        .reported = false,
        .root = root,
    });

    try opened_under(&session, gpa, io, &.{
        .directory = "node_modules",
        .reported = false,
        .root = root,
    });

    session.close();
}

test "a document a replacing exclusion covers publishes no findings" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "exclude = [\"third_party\"]\n",
        .name = "exclude",
    });

    defer workspace.deinit(gpa, io);

    const root = workspace.root;
    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    try opened_under(&session, gpa, io, &.{
        .directory = "third_party",
        .reported = false,
        .root = root,
    });

    try opened_under(&session, gpa, io, &.{
        .directory = "node_modules",
        .reported = true,
        .root = root,
    });

    session.close();
}

test "a document outside every root keeps its findings whatever directory holds it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var unique_bytes: [8]u8 = undefined;

    io.random(&unique_bytes);

    const unique = std.mem.readInt(u64, &unique_bytes, .little);
    const leaf = try gpa.print("tigerstyle-lsp-session-unrooted-{x}", .{unique});
    defer gpa.free(leaf);

    var temporary_bytes: [cli.temporary_bytes_max]u8 = undefined;
    const temporary = cli.temporary_root(&temporary_bytes);
    const root = try std.Io.Dir.path.join(gpa, &.{ temporary, leaf });
    defer gpa.free(root);
    defer tree_remove(io, root);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    try opened_under(&session, gpa, io, &.{
        .directory = "node_modules",
        .reported = true,
        .root = root,
    });

    session.close();
}

fn generated_reports(
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const struct { config: []const u8, name: []const u8, reported: bool },
) !void {
    assert(options.config.len > 0);
    assert(options.name.len > 0);

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = options.config,
        .name = options.name,
    });

    defer workspace.deinit(gpa, io);

    const path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "0001_initial.py" });
    defer gpa.free(path);

    const uri = try Session.uri_of(gpa, path);
    defer gpa.free(uri);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const published = try Session.open(&session, gpa, &.{
        .text = "# Generated by Django 6.1.4 on 2026-12-09 22:35\\n\\n" ++ assertion_caught,
        .uri = uri,
    });

    defer gpa.free(published);

    if (options.reported) {
        try expect_contains(&.{ .part = "\"code\":\"TS052\"", .text = published });
    } else {
        try expect_lacks(&.{ .part = "TS052", .text = published });
    }

    session.close();
}

test "the lint generated key reaches a document whose header says it is generated" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try generated_reports(gpa, io, &.{
        .config = "lint_generated = false\n",
        .name = "generated-skipped",
        .reported = false,
    });

    try generated_reports(gpa, io, &.{
        .config = "lint_generated = true\n",
        .name = "generated-linted",
        .reported = true,
    });
}

test "suppress line edit targets the line end before the newline and merges directives" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const text = "from os import *\\nvalue = 1\\n";

    try Session.send_open(&session, gpa, &.{ .text = text, .uri = "file:///tmp/line.py" });
    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/codeAction",
    ++
        \\"params":{"textDocument":{"uri":"file:///tmp/line.py"},
    ++
        \\"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},
    ++
        \\"context":{"diagnostics":[]}}}
    );

    const plain = try session.receive(gpa);
    defer gpa.free(plain);

    try expect_contains(&.{
        .part = "\"start\":{\"line\":0,\"character\":16},\"end\":{\"line\":0,\"character\":16}",
        .text = plain,
    });

    const reasoned = "from os import *  # tigerstyle-ignore: TS004 -- keep\\n";

    try Session.send_open(&session, gpa, &.{ .text = reasoned, .uri = "file:///tmp/reason.py" });
    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/codeAction",
    ++
        \\"params":{"textDocument":{"uri":"file:///tmp/reason.py"},
    ++
        \\"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},
    ++
        \\"context":{"diagnostics":[]}}}
    );

    const merged = try session.receive(gpa);
    defer gpa.free(merged);

    try expect_contains(&.{
        .part = "\"start\":{\"line\":0,\"character\":44},\"end\":{\"line\":0,\"character\":44}",
        .text = merged,
    });
    try expect_contains(&.{ .part = "\"newText\":\", TS011\"", .text = merged });

    session.close();
}

test "a line suppression never lands above a shebang or a python coding line" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "extend_select = [\"TS004\", \"TS031\"]\n",
        .name = "header",
    });

    defer workspace.deinit(gpa, io);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const headers = [_][]const u8{
        "#!/usr/bin/env python3\\ndef helper(value):\\n    return value\\n",
        "# module note\\n# -*- coding: latin-1 -*-\\nvalue = 1\\n",
    };

    for (headers, 0..) |text, index| {
        const name = try gpa.print("header{d}.py", .{index});
        defer gpa.free(name);

        const path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, name });
        defer gpa.free(path);

        const uri = try Session.uri_of(gpa, path);
        defer gpa.free(uri);

        try Session.send_open(&session, gpa, &.{ .text = text, .uri = uri });
        try discard(&session, gpa);

        const request = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"textDocument/codeAction\"," ++
                "\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}," ++
                "\"range\":{{\"start\":{{\"line\":0,\"character\":0}}," ++
                "\"end\":{{\"line\":0,\"character\":0}}}}," ++
                "\"context\":{{\"diagnostics\":[]}}}}}}",
            .{ index + 3, uri },
        );

        defer gpa.free(request);

        try session.send(request);

        const actions = try session.receive(gpa);
        defer gpa.free(actions);

        try expect_contains(&.{ .part = "Suppress every finding in this file", .text = actions });
        try expect_lacks(&.{ .part = "Suppress this finding on its line", .text = actions });
    }

    session.close();
}

const Position = struct {
    character: u32,
    line: u32,
};

const Insertion = struct {
    at: Position,
    text: []const u8,
};

const Applied = struct {
    applied: []const u8,
    config: []const u8,
    insertions: []const Insertion,
    line: u32,
    name: []const u8,
    source: []const u8,
};

const Docstrings = struct {
    inside: []const u8,
    opening: []const u8,
    ordinary: []const u8,
};

const docstring_quotes = "\\\"\\\"\\\"";

const docstring_words = words: {
    var text: []const u8 = "";

    for (0..22) |_| text = text ++ "word ";

    break :words text;
};

const range_text = text: {
    var first: []const u8 = "first = [1";
    var second: []const u8 = "second = [2";

    for (0..39) |_| {
        first = first ++ ", 1";
        second = second ++ ", 2";
    }

    break :text first ++ "]\\n\\n\\n\\n\\n" ++ second ++ "]\\n";
};

const range_uri = "file:///tmp/range.py";

test "a code action covers only the findings in its range" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try configuration_answer(&session, gpa, "{\"extendSelect\":[\"TS012\"]}");
    try open_discard(&session, gpa, &.{ .text = range_text, .uri = range_uri });
    try action_ranged(&session, gpa, &.{ .id = 3, .start = .{ .character = 0, .line = 5 } });

    const cursor = try session.receive(gpa);
    defer gpa.free(cursor);

    try expect_line_five_actions(gpa, cursor);

    try action_ranged(&session, gpa, &.{
        .end = .{ .character = 3, .line = 5 },
        .id = 4,
        .start = .{ .character = 0, .line = 3 },
    });

    const selection = try session.receive(gpa);
    defer gpa.free(selection);

    try expect_line_five_actions(gpa, selection);
    try action_ranged(&session, gpa, &.{ .id = 5, .start = .{ .character = 0, .line = 2 } });
    try expect_received(&session, gpa, "\"result\":[]");

    try action_ranged(&session, gpa, &.{
        .end = .{ .character = 0, .line = 5 },
        .id = 6,
        .start = .{ .character = 0, .line = 1 },
    });

    try expect_received(&session, gpa, "\"result\":[]");

    try action_ranged(&session, gpa, &.{
        .end = .{ .character = 3, .line = 5 },
        .id = 7,
        .start = .{ .character = 3, .line = 0 },
    });

    const whole = try session.receive(gpa);
    defer gpa.free(whole);

    try expect_edit(gpa, whole, &.{
        .at = .{ .character = 128, .line = 0 },
        .text = "  # tigerstyle-ignore: TS005",
    });

    session.close();
}

fn action_ranged(
    session: *Session,
    gpa: std.mem.Allocator,
    options: *const struct {
        end: ?Position = null,
        id: u32,
        start: Position,
        uri: []const u8 = range_uri,
    },
) !void {
    assert(options.id > 0);
    assert(options.uri.len > 0);

    const end = options.end orelse options.start;

    const body = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"textDocument/codeAction\"," ++
            "\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}," ++
            "\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}}," ++
            "\"end\":{{\"line\":{d},\"character\":{d}}}}}," ++
            "\"context\":{{\"diagnostics\":[]}}}}}}",
        .{
            options.id,
            options.uri,
            options.start.line,
            options.start.character,
            end.line,
            end.character,
        },
    );

    defer gpa.free(body);

    try session.send(body);
}

fn expect_line_five_actions(gpa: std.mem.Allocator, actions: []const u8) !void {
    assert(actions.len > 0);

    const named_zero = "\"diagnostics\":[{\"range\":{\"start\":{\"line\":0,";
    const named_five = "\"diagnostics\":[{\"range\":{\"start\":{\"line\":5,";

    try expect_contains(&.{ .part = named_five, .text = actions });
    try expect_lacks(&.{ .part = named_zero, .text = actions });

    try expect_edit(gpa, actions, &.{
        .at = .{ .character = 129, .line = 5 },
        .text = "  # tigerstyle-ignore: TS005",
    });
}

fn expect_edit(gpa: std.mem.Allocator, actions: []const u8, insertion: *const Insertion) !void {
    assert(actions.len > 0);
    assert(insertion.text.len > 0);

    const part = try gpa.print(
        "{{\"start\":{{\"line\":{d},\"character\":{d}}}," ++
            "\"end\":{{\"line\":{d},\"character\":{d}}}}},\"newText\":\"{s}\"}}",
        .{
            insertion.at.line,
            insertion.at.character,
            insertion.at.line,
            insertion.at.character,
            insertion.text,
        },
    );

    defer gpa.free(part);

    try expect_contains(&.{ .part = part, .text = actions });
}

test "a code action offers only the quick fixes in its range" {
    const gpa = std.testing.allocator;
    const fix_two = "\"end\":{\"line\":2,\"character\":3}},\"newText\":\"A\"";
    const fix_zero = "\"end\":{\"line\":0,\"character\":3}},\"newText\":\"T\"";
    const uri = "file:///tmp/notes.py";
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try configuration_answer(&session, gpa, "{\"extendSelect\":[\"TS031\"]}");

    try open_discard(&session, gpa, &.{
        .text = comment_lower ++ "value = 1\\n# another note.\\n",
        .uri = uri,
    });

    try action_ranged(&session, gpa, &.{
        .id = 3,
        .start = .{ .character = 0, .line = 2 },
        .uri = uri,
    });

    const actions = try session.receive(gpa);
    defer gpa.free(actions);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, actions, "Capitalize the first"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, actions, fix_zero));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, actions, fix_two));

    try expect_edit(gpa, actions, &.{
        .at = .{ .character = 0, .line = 2 },
        .text = "# tigerstyle-ignore: TS031\\n",
    });

    session.close();
}

test "a code action without a usable range answers empty" {
    const gpa = std.testing.allocator;
    const uri = "file:///tmp/a.py";
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try open_discard(&session, gpa, &.{ .text = python_star, .uri = uri });

    try session.send(
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/codeAction",
    ++
        \\"params":{"textDocument":{"uri":"file:///tmp/a.py"},"context":{"diagnostics":[]}}}
    );

    try expect_received(&session, gpa, "\"result\":[]");

    try session.send(
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/codeAction",
    ++
        \\"params":{"textDocument":{"uri":"file:///tmp/a.py"},
    ++
        \\"range":{"start":{"line":0,"character":0}},"context":{"diagnostics":[]}}}
    );

    try expect_received(&session, gpa, "\"result\":[]");

    try action_ranged(&session, gpa, &.{
        .end = .{ .character = 0, .line = 0 },
        .id = 5,
        .start = .{ .character = 5, .line = 0 },
        .uri = uri,
    });

    try expect_received(&session, gpa, "\"result\":[]");

    try action_ranged(&session, gpa, &.{
        .id = 6,
        .start = .{ .character = 0, .line = 0 },
        .uri = uri,
    });

    try expect_received(&session, gpa, "tigerstyle-ignore: TS011");

    session.close();
}

test "a line suppression never lands inside a python docstring" {
    try expect_docstring_suppressions(std.testing.allocator, "\\n");
}

fn expect_docstring_suppressions(gpa: std.mem.Allocator, comptime ending: []const u8) !void {
    assert(std.mem.endsWith(u8, ending, "\\n"));

    const docstrings = docstrings_of(ending);
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try configuration_answer(&session, gpa, "{\"extendSelect\":[\"TS012\"]}");
    try docstrings_open(&session, gpa, &docstrings);

    try action_ranged(&session, gpa, &.{
        .id = 3,
        .start = .{ .character = 0, .line = 3 },
        .uri = "file:///tmp/inside.py",
    });

    const inside = try session.receive(gpa);
    defer gpa.free(inside);

    try expect_contains(&.{ .part = "Suppress every finding in this file", .text = inside });
    try expect_docstring_wrapped(gpa, &.{ .actions = inside, .ending = ending });

    try action_ranged(&session, gpa, &.{
        .id = 4,
        .start = .{ .character = 0, .line = 1 },
        .uri = "file:///tmp/opening.py",
    });

    const opening = try session.receive(gpa);
    defer gpa.free(opening);

    try expect_edit(gpa, opening, &.{
        .at = .{ .character = 0, .line = 1 },
        .text = "    # tigerstyle-ignore: TS012" ++ ending,
    });

    try expect_lacks(&.{ .part = "\"start\":{\"line\":1,\"character\":125}", .text = opening });

    try action_ranged(&session, gpa, &.{
        .id = 5,
        .start = .{ .character = 0, .line = 2 },
        .uri = "file:///tmp/ordinary.py",
    });

    const ordinary = try session.receive(gpa);
    defer gpa.free(ordinary);

    try expect_edit(gpa, ordinary, &.{
        .at = .{ .character = 125, .line = 2 },
        .text = "  # tigerstyle-ignore: TS012",
    });

    session.close();
}

fn docstrings_open(
    session: *Session,
    gpa: std.mem.Allocator,
    docstrings: *const Docstrings,
) !void {
    assert(docstrings.inside.len > 0);
    assert(docstrings.opening.len > 0);
    assert(docstrings.ordinary.len > 0);

    try open_discard(session, gpa, &.{
        .text = docstrings.inside,
        .uri = "file:///tmp/inside.py",
    });

    try open_discard(session, gpa, &.{
        .text = docstrings.opening,
        .uri = "file:///tmp/opening.py",
    });

    try open_discard(session, gpa, &.{
        .text = docstrings.ordinary,
        .uri = "file:///tmp/ordinary.py",
    });
}

fn expect_docstring_wrapped(
    gpa: std.mem.Allocator,
    options: *const struct { actions: []const u8, ending: []const u8 },
) !void {
    assert(options.actions.len > 0);
    assert(std.mem.endsWith(u8, options.ending, "\\n"));

    try expect_lacks(&.{
        .part = "\"start\":{\"line\":3,\"character\":114}",
        .text = options.actions,
    });

    const disable = try gpa.print("    # tigerstyle-disable: TS012{s}", .{options.ending});
    defer gpa.free(disable);

    const enable = try gpa.print("    # tigerstyle-enable: TS012{s}", .{options.ending});
    defer gpa.free(enable);

    try expect_edit(gpa, options.actions, &.{
        .at = .{ .character = 0, .line = 1 },
        .text = disable,
    });

    try expect_edit(gpa, options.actions, &.{
        .at = .{ .character = 0, .line = 5 },
        .text = enable,
    });
}

fn docstrings_of(comptime ending: []const u8) Docstrings {
    assert(std.mem.endsWith(u8, ending, "\\n"));

    const indent = "    ";
    const blank = ending ++ ending;
    const head = "def helper():" ++ ending ++ indent ++ docstring_quotes;
    const listed = indent ++ "return [\\\"" ++ docstring_words ++ "\\\"]" ++ ending;
    const more = indent ++ "More." ++ ending;
    const tail = indent ++ docstring_quotes ++ ending ++ indent ++ "return 1" ++ ending;

    return .{
        .inside = head ++ "Summary." ++ blank ++ indent ++ docstring_words ++ ending ++ tail,
        .opening = head ++ "Summary " ++ docstring_words ++ blank ++ more ++ tail,
        .ordinary = head ++ "Summary." ++ docstring_quotes ++ ending ++ listed,
    };
}

test "a line suppression never lands inside a python docstring with crlf endings" {
    try expect_docstring_suppressions(std.testing.allocator, "\\r\\n");
}

test "a resolving client gets the wrapped line action inside a python docstring" {
    const gpa = std.testing.allocator;
    const docstrings = docstrings_of("\\n");
    const deferred = "\"data\":{\"kind\":\"suppressLine\",\"line\":3,\"rule\":\"TS012\"";
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(
        &session,
        gpa,
        "{\"textDocument\":{\"codeAction\":{\"resolveSupport\":{\"properties\":[\"edit\"]}}}}",
    );

    try configuration_answer(&session, gpa, "{\"extendSelect\":[\"TS012\"]}");

    try open_discard(&session, gpa, &.{
        .text = docstrings.inside,
        .uri = "file:///tmp/inside.py",
    });

    try action_ranged(&session, gpa, &.{
        .id = 3,
        .start = .{ .character = 0, .line = 3 },
        .uri = "file:///tmp/inside.py",
    });

    const actions = try session.receive(gpa);
    defer gpa.free(actions);

    try expect_contains(&.{ .part = "\"kind\":\"suppressFile\"", .text = actions });
    try expect_contains(&.{ .part = deferred, .text = actions });
    try expect_lacks(&.{ .part = "\"newText\"", .text = actions });

    try session.send(
        \\{"jsonrpc":"2.0","id":4,"method":"codeAction/resolve",
    ++
        \\"params":{"title":"Suppress this finding on its line","kind":"quickfix",
    ++
        \\"data":{"kind":"suppressLine","line":3,"rule":"TS012","uri":"file:///tmp/inside.py"}}}
    );

    const resolved = try session.receive(gpa);
    defer gpa.free(resolved);

    try expect_contains(&.{ .part = "\"title\":\"Suppress", .text = resolved });
    try expect_docstring_wrapped(gpa, &.{ .actions = resolved, .ending = "\\n" });

    session.close();
}

const extend_twelve = "extend_select = [\"TS012\"]\n";
const filler_lifetime: [19]u8 = @splat('x');
const filler_note: [57]u8 = @splat('x');
const filler_ones: [101]u8 = @splat('1');
const select_twelve = "select = [\"TS012\"]\n";

const closing_words = words: {
    var text: []const u8 = "";

    for (0..19) |_| text = text ++ "word ";

    break :words text;
};

fn line_action_applied(gpa: std.mem.Allocator, io: std.Io, case: *const Applied) !void {
    assert(case.insertions.len > 0);
    assert(case.applied.len > case.source.len);

    var workspace: Workspace = try .init(gpa, io, &.{ .config = case.config, .name = "applied" });
    defer workspace.deinit(gpa, io);

    const path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, case.name });
    defer gpa.free(path);

    const uri = try Session.uri_of(gpa, path);
    defer gpa.free(uri);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const opened = try Session.open(&session, gpa, &.{ .text = case.source, .uri = uri });
    defer gpa.free(opened);

    try expect_contains(&.{ .part = "\"code\":\"TS012\"", .text = opened });

    try action_ranged(&session, gpa, &.{
        .id = 2,
        .start = .{ .character = 0, .line = case.line },
        .uri = uri,
    });

    const actions = try session.receive(gpa);
    defer gpa.free(actions);

    for (case.insertions) |*insertion| try expect_edit(gpa, actions, insertion);

    const change = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\"," ++
            "\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":2}}," ++
            "\"contentChanges\":[{{\"text\":\"{s}\"}}]}}}}",
        .{ uri, case.applied },
    );

    defer gpa.free(change);

    try session.send(change);
    try expect_received(&session, gpa, "\"diagnostics\":[]");

    session.close();
}

test "line suppression wraps a python backslash continuation so the finding is suppressed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const disable = "# tigerstyle-disable: TS012\\n";
    const enable = "# tigerstyle-enable: TS012\\n";
    const middle = "    " ++ filler_ones ++ " + \\\\";
    const source = "total = 1 + \\\\\\n" ++ middle ++ "\\n    3";

    try line_action_applied(gpa, io, &.{
        .applied = disable ++ source ++ "\\n" ++ enable,
        .config = extend_twelve,
        .insertions = &.{
            .{ .at = .{ .character = 0, .line = 0 }, .text = disable },
            .{ .at = .{ .character = 0, .line = 3 }, .text = enable },
        },
        .line = 1,
        .name = "cont.py",
        .source = source ++ "\\n",
    });

    try line_action_applied(gpa, io, &.{
        .applied = disable ++ source ++ "\\n" ++ enable,
        .config = extend_twelve,
        .insertions = &.{
            .{ .at = .{ .character = 0, .line = 0 }, .text = disable },
            .{ .at = .{ .character = 5, .line = 2 }, .text = "\\n" ++ enable },
        },
        .line = 1,
        .name = "cont.py",
        .source = source,
    });
}

test "a line resolve with an empty or unusable rule returns without an edit" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(
        &session,
        gpa,
        "{\"textDocument\":{\"codeAction\":{\"resolveSupport\":{\"properties\":[\"edit\"]}}}}",
    );

    const text = "first = [1, 2]  # tigerstyle-ignore: TS012\\n";

    try Session.send_open(&session, gpa, &.{ .text = text, .uri = "file:///tmp/empty_rule.py" });
    try discard(&session, gpa);

    const payloads = [_][]const u8{
        \\{"jsonrpc":"2.0","id":2,"method":"codeAction/resolve",
        ++
            \\"params":{"title":"Suppress this finding on its line","kind":"quickfix",
        ++
            \\"data":{"kind":"suppressLine","line":0,"rule":"","uri":"file:///tmp/empty_rule.py"}}}
        ,
        \\{"jsonrpc":"2.0","id":3,"method":"codeAction/resolve",
        ++
            \\"params":{"title":"Suppress this finding on its line","kind":"quickfix",
        ++
            \\"data":{"kind":"suppressLine","line":0,"rule":"TS012 -- bad",
        ++
            \\"uri":"file:///tmp/empty_rule.py"}}}
        ,
    };

    for (payloads) |payload| {
        try session.send(payload);

        const resolved = try session.receive(gpa);
        defer gpa.free(resolved);

        try expect_contains(&.{ .part = "\"title\":\"Suppress", .text = resolved });
        try expect_lacks(&.{ .part = "\"edit\"", .text = resolved });
    }

    try Session.send_open(&session, gpa, &.{ .text = "def (\\n", .uri = "file:///tmp/broken.py" });
    try discard(&session, gpa);

    try action_ranged(&session, gpa, &.{
        .id = 4,
        .start = .{ .character = 0, .line = 0 },
        .uri = "file:///tmp/broken.py",
    });

    const actions = try session.receive(gpa);
    defer gpa.free(actions);

    try expect_lacks(&.{ .part = "\"kind\":\"suppressLine\"", .text = actions });
    try expect_lacks(&.{ .part = "Suppress this finding on its line", .text = actions });

    session.close();
}

test "a resolve never writes a rule the registry does not know into the file" {
    const gpa = std.testing.allocator;
    const uri = "file:///tmp/forged.py";
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(
        &session,
        gpa,
        "{\"textDocument\":{\"codeAction\":{\"resolveSupport\":{\"properties\":[\"edit\"]}}}}",
    );

    try Session.send_open(&session, gpa, &.{ .text = "value = 1\\n", .uri = uri });
    try discard(&session, gpa);

    const rules = [_][]const u8{ "T\\nx", "a b", "TS999" };
    var identifier: u32 = 2;

    for ([_][]const u8{ "suppressLine", "suppressFile" }) |kind| {
        for (rules) |rule| {
            const request = try gpa.print(
                "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"codeAction/resolve\"," ++
                    "\"params\":{{\"title\":\"Suppress\",\"kind\":\"quickfix\",\"data\":" ++
                    "{{\"kind\":\"{s}\",\"line\":0,\"rule\":\"{s}\",\"uri\":\"{s}\"}}}}}}",
                .{ identifier, kind, rule, uri },
            );

            defer gpa.free(request);

            identifier += 1;

            try session.send(request);

            const resolved = try session.receive(gpa);
            defer gpa.free(resolved);

            try expect_contains(&.{ .part = "\"title\":\"Suppress\"", .text = resolved });

            if (std.mem.eql(u8, kind, "suppressLine")) {
                try expect_lacks(&.{ .part = "\"edit\"", .text = resolved });
            } else {
                try expect_edit(gpa, resolved, &.{
                    .at = .{ .character = 0, .line = 0 },
                    .text = "# tigerstyle-file-ignore: *\\n",
                });
            }
        }
    }

    session.close();
}

test "line suppression uses tokens for python triple quotes and rust lifetimes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const quotes = "\\\"\\\"\\\"";
    const note = "note = " ++ quotes ++ "a\\\"b # tigerstyle-ignore: TS005 ";
    const triple = note ++ filler_note ++ quotes;
    const lifetime_head = "pub fn first<'a>(value: &'a str) -> &'a str { value } ";
    const lifetime_directive = lifetime_head ++ "// tigerstyle-ignore: TS029";
    const lifetime_tail = " " ++ filler_lifetime ++ "\\n";

    try line_action_applied(gpa, io, &.{
        .applied = triple ++ "  # tigerstyle-ignore: TS012\\n",
        .config = select_twelve,
        .insertions = &.{
            .{ .at = .{ .character = 101, .line = 0 }, .text = "  # tigerstyle-ignore: TS012" },
        },
        .line = 0,
        .name = "triple.py",
        .source = triple ++ "\\n",
    });

    try line_action_applied(gpa, io, &.{
        .applied = lifetime_directive ++ ", TS012" ++ lifetime_tail,
        .config = select_twelve,
        .insertions = &.{.{ .at = .{ .character = 81, .line = 0 }, .text = ", TS012" }},
        .line = 0,
        .name = "lifetime.rs",
        .source = lifetime_directive ++ lifetime_tail,
    });
}

test "a line suppression extends the directive after a docstring's closing quotes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const directive = "  # tigerstyle-ignore: TS005";
    const closing = "    " ++ closing_words ++ "word" ++ docstring_quotes ++ directive;

    inline for (.{ "\\n", "\\r\\n" }) |ending| {
        const opening = "    " ++ docstring_quotes ++ "Summary." ++ ending;
        const head = "def helper():" ++ ending ++ opening;
        const tail = ending ++ "    return 1" ++ ending;

        try line_action_applied(gpa, io, &.{
            .applied = head ++ ending ++ closing ++ ", TS012" ++ tail,
            .config = extend_twelve,
            .insertions = &.{.{ .at = .{ .character = 134, .line = 3 }, .text = ", TS012" }},
            .line = 3,
            .name = "closing.py",
            .source = head ++ ending ++ closing ++ tail,
        });
    }
}

test "suppress file edit handles a single-line shebang and a python coding cookie" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"workspace\":{\"applyEdit\":true}}");

    try Session.send_open(&session, gpa, &.{
        .text = "#!/usr/bin/env python3",
        .uri = "file:///tmp/BadName.py",
    });

    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":5,"method":"workspace/executeCommand",
    ++
        \\"params":{"command":"tigerstyle.suppressFile","arguments":["file:///tmp/BadName.py"]}}
    );

    const shebang_edit = try session.receive(gpa);
    defer gpa.free(shebang_edit);

    try expect_contains(&.{
        .part = "\"start\":{\"line\":0,\"character\":22},\"end\":{\"line\":0,\"character\":22}",
        .text = shebang_edit,
    });

    try expect_contains(&.{
        .part = "\"newText\":\"\\n# tigerstyle-file-ignore: *\\n\"",
        .text = shebang_edit,
    });

    const shebang_reply = try session.receive(gpa);
    defer gpa.free(shebang_reply);

    const header = "#!/usr/bin/env python3\\n# coding: latin-1\\nfrom os import *\\n";

    try Session.send_open(&session, gpa, &.{ .text = header, .uri = "file:///tmp/cookie.py" });
    try discard(&session, gpa);

    try session.send(
        \\{"jsonrpc":"2.0","id":6,"method":"workspace/executeCommand",
    ++
        \\"params":{"command":"tigerstyle.suppressAll","arguments":["file:///tmp/cookie.py"]}}
    );

    const cookie_edit = try session.receive(gpa);
    defer gpa.free(cookie_edit);

    try expect_contains(&.{
        .part = "\"start\":{\"line\":2,\"character\":0},\"end\":{\"line\":2,\"character\":0}",
        .text = cookie_edit,
    });

    try expect_contains(&.{
        .part = "\"newText\":\"# tigerstyle-file-ignore: TS011\\n\"",
        .text = cookie_edit,
    });

    session.close();
}

test "line suppression targets context diagnostic and file-level offers file ignore" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "extend_select = [\"TS032\", \"TS055\"]\n",
        .name = "action-target",
    });

    defer workspace.deinit(gpa, io);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const py_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "trail.py" });
    defer gpa.free(py_path);

    const py_uri = try Session.uri_of(gpa, py_path);
    defer gpa.free(py_uri);

    try open_discard(&session, gpa, &.{
        .text = "values = [\\n    1,\\n    2\\n]\\n",
        .uri = py_uri,
    });

    const target_request = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/codeAction\"," ++
            "\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}," ++
            "\"range\":{{\"start\":{{\"line\":2,\"character\":4}}," ++
            "\"end\":{{\"line\":2,\"character\":5}}}}," ++
            "\"context\":{{\"diagnostics\":[{{\"code\":\"TS055\"," ++
            "\"range\":{{\"start\":{{\"line\":2,\"character\":4}}," ++
            "\"end\":{{\"line\":2,\"character\":5}}}}}}]}}}}}}",
        .{py_uri},
    );

    defer gpa.free(target_request);

    try session.send(target_request);

    const targeted = try session.receive(gpa);
    defer gpa.free(targeted);

    try expect_contains(&.{ .part = "Suppress TS055 on its line", .text = targeted });
    try expect_contains(&.{ .part = "  # tigerstyle-ignore: TS055", .text = targeted });
    try expect_lacks(&.{ .part = "Suppress TS005 on its line", .text = targeted });

    const zig_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "FileLevel.zig" });
    defer gpa.free(zig_path);

    const zig_uri = try Session.uri_of(gpa, zig_path);
    defer gpa.free(zig_uri);

    try open_discard(&session, gpa, &.{
        .text = "//! Doc.\\npub fn f() void {}\\n",
        .uri = zig_uri,
    });
    try action_ranged(&session, gpa, &.{
        .id = 4,
        .start = .{ .character = 0, .line = 0 },
        .uri = zig_uri,
    });

    const file_actions = try session.receive(gpa);
    defer gpa.free(file_actions);

    try expect_contains(&.{ .part = "Suppress TS032 in this file", .text = file_actions });
    try expect_contains(&.{ .part = "// tigerstyle-file-ignore: TS032\\n", .text = file_actions });

    session.close();
}

test "lsp uses one space for zig trailers, wraps TS031 runs, and checks python version" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "extend_select = [\"TS031\"]\ntarget_version = \"py39\"\n",
        .name = "lsp-checks",
    });

    defer workspace.deinit(gpa, io);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const zig_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "one.zig" });
    defer gpa.free(zig_path);

    const zig_uri = try Session.uri_of(gpa, zig_path);
    defer gpa.free(zig_uri);

    try open_discard(&session, gpa, &.{
        .text = "var counter: u32 = 0;\\n// first.\\n// second\\n",
        .uri = zig_uri,
    });

    try action_ranged(&session, gpa, &.{
        .id = 3,
        .start = .{ .character = 0, .line = 0 },
        .uri = zig_uri,
    });

    const zig_trailer = try session.receive(gpa);
    defer gpa.free(zig_trailer);

    try expect_contains(&.{
        .part = "\"newText\":\" // tigerstyle-ignore: TS005\"",
        .text = zig_trailer,
    });

    try action_ranged(&session, gpa, &.{
        .id = 4,
        .start = .{ .character = 0, .line = 2 },
        .uri = zig_uri,
    });

    const zig_run = try session.receive(gpa);
    defer gpa.free(zig_run);

    try expect_contains(&.{ .part = "// tigerstyle-disable: TS031\\n", .text = zig_run });
    try expect_contains(&.{ .part = "// tigerstyle-enable: TS031\\n", .text = zig_run });

    const py_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "alias.py" });
    defer gpa.free(py_path);

    const py_uri = try Session.uri_of(gpa, py_path);
    defer gpa.free(py_uri);

    try Session.send_open(&session, gpa, &.{ .text = "type Alias = int\\n", .uri = py_uri });

    const published = try session.receive(gpa);
    defer gpa.free(published);

    try expect_contains(&.{ .part = "Cannot use `type` alias statement", .text = published });

    session.close();
}

test "a backward or huge context diagnostic range in codeAction does not abort" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "select = [\"TS032\"]\n",
        .name = "backward-context",
    });

    defer workspace.deinit(gpa, io);

    const py_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "a.py" });
    defer gpa.free(py_path);

    const py_uri = try Session.uri_of(gpa, py_path);
    defer gpa.free(py_uri);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try open_discard(&session, gpa, &.{ .text = "fooBar = 1\\n", .uri = py_uri });

    const cases = [_][]const u8{
        "{\"start\":{\"line\":5,\"character\":0},\"end\":{\"line\":2,\"character\":0}}",
        "{\"start\":{\"line\":0,\"character\":5},\"end\":{\"line\":0,\"character\":2}}",
        "{\"start\":{\"line\":4294967295,\"character\":0},\"end\":{\"line\":0,\"character\":0}}",
    };

    for (cases, 0..) |bad_range, index| {
        const request = try gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"textDocument/codeAction\"," ++
                "\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}," ++
                "\"range\":{{\"start\":{{\"line\":0,\"character\":0}}," ++
                "\"end\":{{\"line\":0,\"character\":3}}}}," ++
                "\"context\":{{\"diagnostics\":[{{\"range\":{s},\"code\":\"TS032\"," ++
                "\"source\":\"tigerstyle-lsp\",\"message\":\"m\"}}]}}}}}}",
            .{ index + 3, py_uri, bad_range },
        );

        defer gpa.free(request);

        try session.send(request);

        const actions = try session.receive(gpa);
        defer gpa.free(actions);

        try expect_contains(&.{ .part = "Suppress TS032 on its line", .text = actions });
    }

    try session.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"result\":null");
    try session.send(exit);
    try expect_finished(&session, gpa, 0);
}

test "valid json that is not a json-rpc message gets invalid request" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const invalid_requests = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":1}",
        "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"textDocument/hover\"}",
        "[1]",
        "42",
        "{}",
    };

    for (invalid_requests) |payload| {
        try session.send(payload);

        const reply = try session.receive(gpa);
        defer gpa.free(reply);

        try expect_contains(&.{ .part = "-32600", .text = reply });
        try expect_contains(&.{ .part = "\"id\":null", .text = reply });
    }

    try session.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":}");
    try expect_received(&session, gpa, "-32700");
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"result\":null");
    try session.send(exit);
    try expect_finished(&session, gpa, 0);
}

test "a request using a notification method gets method not found with no side effects" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try open_discard(&session, gpa, &.{ .text = python_star, .uri = "file:///stay.py" });

    const requests = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"$/cancelRequest\",\"params\":{\"id\":1}}",
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"$/setTrace\",\"params\":{\"value\":\"off\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"textDocument/didClose\"," ++
            "\"params\":{\"textDocument\":{\"uri\":\"file:///stay.py\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"initialized\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"exit\"}",
    };

    for (requests, 0..) |payload, index| {
        try session.send(payload);

        const reply = try session.receive(gpa);
        defer gpa.free(reply);

        const marker = try gpa.print("\"id\":{d}", .{index + 6});
        defer gpa.free(marker);

        try expect_contains(&.{ .part = "-32601", .text = reply });
        try expect_contains(&.{ .part = marker, .text = reply });
    }

    try diagnostic_request(&session, gpa, 11, "file:///stay.py");

    const report = try session.receive(gpa);
    defer gpa.free(report);

    try expect_contains(&.{ .part = "TS011", .text = report });
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"result\":null");
    try session.send(exit);
    try expect_finished(&session, gpa, 0);
}

test "registerCapability obeys dynamicRegistration and fires at most once" {
    const gpa = std.testing.allocator;
    var plain: Session = undefined;

    try plain.start(gpa, std.testing.io);
    defer plain.deinit();

    try initialize_discard(&plain, gpa);
    try plain.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}");

    const plain_shutdown = try plain.receive(gpa);
    defer gpa.free(plain_shutdown);

    try expect_lacks(&.{ .part = "client/registerCapability", .text = plain_shutdown });
    try expect_contains(&.{ .part = "\"id\":2", .text = plain_shutdown });
    try plain.send(exit);
    try expect_finished(&plain, gpa, 0);

    var dynamic: Session = undefined;

    try dynamic.start(gpa, std.testing.io);
    defer dynamic.deinit();

    try initialize_with(
        &dynamic,
        gpa,
        "{\"workspace\":{\"didChangeWatchedFiles\":{\"dynamicRegistration\":true}}}",
    );

    try expect_received(&dynamic, gpa, "client/registerCapability");
    try dynamic.send(initialized);
    try dynamic.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\"}");

    const second_shutdown = try dynamic.receive(gpa);
    defer gpa.free(second_shutdown);

    try expect_lacks(&.{ .part = "client/registerCapability", .text = second_shutdown });
    try expect_contains(&.{ .part = "\"id\":3", .text = second_shutdown });
    try dynamic.send(exit);
    try expect_finished(&dynamic, gpa, 0);
}

test "initialized pulls workspace configuration once and settings take effect immediately" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"workspace\":{\"configuration\":true}}");

    const pull = try session.receive(gpa);
    defer gpa.free(pull);

    try expect_contains(&.{ .part = "workspace/configuration", .text = pull });
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[{\"ignore\":[\"TS009\"]}]}");
    try session.send(initialized);

    const published = try Session.open(&session, gpa, &.{
        .text = bare_except,
        .uri = "file:///a.py",
    });

    defer gpa.free(published);

    try expect_lacks(&.{ .part = "workspace/configuration", .text = published });
    try expect_lacks(&.{ .part = "TS009", .text = published });
    try expect_contains(&.{ .part = "TS010", .text = published });
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"shutdown\"}");
    try expect_received(&session, gpa, "\"id\":5");
    try session.send(exit);
    try expect_finished(&session, gpa, 0);
}

test "pushed didChangeConfiguration settings apply without a pull" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    const response = try Session.initialize_rooted(
        &session,
        gpa,
        "\"rootUri\":\"file:///workspace\"",
    );

    gpa.free(response);

    const first = try Session.open(&session, gpa, &.{
        .text = bare_except,
        .uri = "file:///workspace/a.py",
    });

    defer gpa.free(first);

    try expect_contains(&.{ .part = "TS009", .text = first });
    try expect_contains(&.{ .part = "TS010", .text = first });
    try configuration_answer(&session, gpa, "{\"ignore\":[\"TS009\"]}");

    const second = try session.receive(gpa);
    defer gpa.free(second);

    try expect_lacks(&.{ .part = "workspace/configuration", .text = second });
    try expect_contains(&.{ .part = "publishDiagnostics", .text = second });
    try expect_lacks(&.{ .part = "TS009", .text = second });
    try expect_contains(&.{ .part = "TS010", .text = second });

    session.close();
}

test "null configuration items, zero thresholds, and empty select raise no warnings" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "line_length_max = 100\n",
        .name = "editor-defaults",
    });

    defer workspace.deinit(gpa, io);

    const root_uri = try Session.uri_of(gpa, workspace.root);
    defer gpa.free(root_uri);

    const py_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "a.py" });
    defer gpa.free(py_path);

    const py_uri = try Session.uri_of(gpa, py_path);
    defer gpa.free(py_uri);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    const init_body = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{" ++
            "\"workspaceFolders\":[{{\"uri\":\"{s}\",\"name\":\"w\"}}]," ++
            "\"capabilities\":{{\"workspace\":{{\"configuration\":true}}}}}}}}",
        .{root_uri},
    );

    defer gpa.free(init_body);

    try session.send(init_body);
    try discard(&session, gpa);
    try session.send(initialized);
    try expect_received(&session, gpa, "workspace/configuration");
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[null,null]}");

    const after_null = try Session.open(&session, gpa, &.{ .text = bare_except, .uri = py_uri });
    defer gpa.free(after_null);

    try expect_lacks(&.{ .part = "showMessage", .text = after_null });
    try expect_contains(&.{ .part = "TS009", .text = after_null });
    try expect_contains(&.{ .part = "TS010", .text = after_null });

    const defaults =
        "{\"assertionsPerFunctionMin\":0,\"declarationDistanceMax\":0," ++
        "\"elseIfChainMax\":0,\"functionLinesMax\":0,\"lineLengthMax\":0," ++
        "\"nestingDepthMax\":0,\"parametersMax\":0,\"select\":[]}";

    try session.send(configuration_changed);
    try expect_received(&session, gpa, "workspace/configuration");

    const answer = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[{s},{s}]}}",
        .{ defaults, defaults },
    );

    defer gpa.free(answer);

    try session.send(answer);

    const after_defaults = try session.receive(gpa);
    defer gpa.free(after_defaults);

    try expect_lacks(&.{ .part = "showMessage", .text = after_defaults });
    try expect_contains(&.{ .part = "publishDiagnostics", .text = after_defaults });
    try expect_contains(&.{ .part = "TS009", .text = after_defaults });
    try expect_contains(&.{ .part = "TS010", .text = after_defaults });

    session.close();
}

test "didChangeWorkspaceFolders updates pulls, folder settings, and project roots" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try session.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{
    ++
        \\"workspaceFolders":[{"uri":"file:///workspace/bench/one","name":"one"}],
    ++
        \\"capabilities":{"workspace":{"configuration":true}}}}
    );

    try discard(&session, gpa);
    try session.send(initialized);

    const pull_initial = try session.receive(gpa);
    defer gpa.free(pull_initial);

    try expect_contains(&.{ .part = "file:///workspace/bench/one", .text = pull_initial });
    try expect_lacks(&.{ .part = "file:///workspace/bench/two", .text = pull_initial });
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[{},{}]}");

    try session.send(
        \\{"jsonrpc":"2.0","method":"workspace/didChangeWorkspaceFolders","params":{
    ++
        \\"event":{"added":[{"uri":"file:///workspace/bench/two","name":"two"}],"removed":[]}}}
    );

    const added_pull = try session.receive(gpa);
    defer gpa.free(added_pull);

    try expect_contains(&.{ .part = "file:///workspace/bench/one", .text = added_pull });
    try expect_contains(&.{ .part = "file:///workspace/bench/two", .text = added_pull });

    try session.send(
        \\{"jsonrpc":"2.0","id":4,"result":[{},{"ignore":["TS009"]},{}]}
    );

    const two_published = try Session.open(&session, gpa, &.{
        .text = bare_except,
        .uri = "file:///workspace/bench/two/b.py",
    });

    defer gpa.free(two_published);

    try expect_lacks(&.{ .part = "TS009", .text = two_published });
    try expect_contains(&.{ .part = "TS010", .text = two_published });

    const one_published = try Session.open(&session, gpa, &.{
        .text = assertion_caught,
        .uri = "file:///workspace/bench/one/app/views.py",
    });

    defer gpa.free(one_published);

    try expect_contains(&.{ .part = "TS052", .text = one_published });

    try session.send(
        \\{"jsonrpc":"2.0","method":"workspace/didChangeWorkspaceFolders","params":{
    ++
        \\"event":{"added":[],"removed":[{"uri":"file:///workspace/bench/one","name":"one"}]}}}
    );

    const reloaded_first = try session.receive(gpa);
    defer gpa.free(reloaded_first);

    const reloaded_second = try session.receive(gpa);
    defer gpa.free(reloaded_second);

    const combined = try gpa.print("{s}\n{s}", .{ reloaded_first, reloaded_second });
    defer gpa.free(combined);

    try expect_lacks(&.{ .part = "TS052", .text = combined });
    try expect_lacks(&.{ .part = "TS009", .text = combined });
    try expect_contains(&.{ .part = "TS010", .text = combined });

    const removed_pull = try session.receive(gpa);
    defer gpa.free(removed_pull);

    try expect_lacks(&.{ .part = "file:///workspace/bench/one", .text = removed_pull });
    try expect_contains(&.{ .part = "file:///workspace/bench/two", .text = removed_pull });

    session.close();
}

test "a broken tigerstyle.toml reports file line and reason via showMessage and defaults apply" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "select = [\"TS009\"]\n",
        .name = "broken-config",
    });

    defer workspace.deinit(gpa, io);

    const py_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "a.py" });
    defer gpa.free(py_path);

    const py_uri = try Session.uri_of(gpa, py_path);
    defer gpa.free(py_uri);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_discard(&session, gpa);

    const initial = try Session.open(&session, gpa, &.{ .text = bare_except, .uri = py_uri });
    defer gpa.free(initial);

    try expect_contains(&.{ .part = "TS009", .text = initial });
    try expect_lacks(&.{ .part = "TS010", .text = initial });

    const broken_cases = [_]struct { config: []const u8, reason: []const u8 }{
        .{ .config = "select = [\n", .reason = "unclosed array, expected `]`" },
        .{ .config = "nonsense = 1\n", .reason = "the key is not a tigerstyle-lsp option" },
        .{ .config = "select = [\"NOPE\"]\n", .reason = "the selector names no rule" },
    };

    const base_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "base.toml" });
    defer gpa.free(base_path);

    for (broken_cases ++ broken_cases, 0..) |case, index| {
        const extended = index >= broken_cases.len;

        if (extended) {
            const cwd = std.Io.Dir.cwd();

            try cwd.writeFile(io, .{ .sub_path = base_path, .data = case.config });
            try chain_write(gpa, io, &workspace, "\n\nextend = \"base.toml\"\n");
        } else {
            try chain_write(gpa, io, &workspace, case.config);
        }

        const shown = try notified(&session, gpa, chain_watched, .{py_uri});
        defer gpa.free(shown);

        const named = if (extended) "base.toml:1:" else "tigerstyle.toml:1:";

        try expect_contains(&.{ .part = "window/showMessage", .text = shown });
        try expect_contains(&.{ .part = named, .text = shown });
        try expect_contains(&.{ .part = case.reason, .text = shown });
        try expect_contains(&.{ .part = "the defaults apply", .text = shown });

        const published = try session.receive(gpa);
        defer gpa.free(published);

        try expect_contains(&.{ .part = "publishDiagnostics", .text = published });
        try expect_contains(&.{ .part = "TS009", .text = published });
        try expect_contains(&.{ .part = "TS010", .text = published });
    }

    var finished = try session.finish(gpa);
    defer finished.deinit(gpa);

    try expect_contains(&.{ .part = "the defaults apply", .text = finished.stderr });
    try expect_lacks(&.{ .part = "the previous settings stand", .text = finished.stderr });
}

test "pull diagnostic resultId is a string and previousResultId matches it" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"textDocument\":{\"diagnostic\":{}}}");
    try Session.send_open(&session, gpa, &.{ .text = python_star, .uri = "file:///a.py" });
    try diagnostic_request(&session, gpa, 2, "file:///a.py");

    const first = try session.receive(gpa);
    defer gpa.free(first);

    const result_id = try result_id_of(first);

    try expect_contains(&.{ .part = "\"kind\":\"full\"", .text = first });
    try expect_contains(&.{ .part = "TS011", .text = first });

    const unchanged_request = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/diagnostic\"," ++
            "\"params\":{{\"textDocument\":{{\"uri\":\"file:///a.py\"}}," ++
            "\"previousResultId\":\"{s}\"}}}}",
        .{result_id},
    );

    defer gpa.free(unchanged_request);

    try session.send(unchanged_request);

    const unchanged = try session.receive(gpa);
    defer gpa.free(unchanged);

    try expect_contains(&.{ .part = "\"kind\":\"unchanged\"", .text = unchanged });
    try expect_contains(&.{ .part = result_id, .text = unchanged });
    try expect_lacks(&.{ .part = "\"items\"", .text = unchanged });

    session.close();
}

test "workspace diagnostic reports full when a finding message changes at the same offset" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "select = [\"TS032\", \"TS004\"]\n",
        .name = "result-id-message",
    });

    defer workspace.deinit(gpa, io);

    const py_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "a.py" });
    defer gpa.free(py_path);

    const py_uri = try Session.uri_of(gpa, py_path);
    defer gpa.free(py_uri);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"textDocument\":{\"diagnostic\":{}}}");

    try Session.send_open(&session, gpa, &.{
        .text = "def f():\\n    return 1\\n",
        .uri = py_uri,
    });

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"workspace/diagnostic",
    ++
        \\"params":{"previousResultIds":[]}}
    );

    const first = try session.receive(gpa);
    defer gpa.free(first);

    const id_first = try result_id_of(first);

    try expect_contains(&.{ .part = "across 1 function", .text = first });

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes = "{\"text\":\"def f():\\n    return 1\\n\\n\\ndef g():\\n    return 2\\n\"}",
            .uri = py_uri,
        },
        2,
    );

    const second_request = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"workspace/diagnostic\"," ++
            "\"params\":{{\"previousResultIds\":[{{\"uri\":\"{s}\",\"value\":\"{s}\"}}]}}}}",
        .{ py_uri, id_first },
    );

    defer gpa.free(second_request);

    try session.send(second_request);

    const second = try session.receive(gpa);
    defer gpa.free(second);

    const id_second = try result_id_of(second);

    try expect_contains(&.{ .part = "\"kind\":\"full\"", .text = second });
    try expect_contains(&.{ .part = "across 2 functions", .text = second });
    try std.testing.expect(!std.mem.eql(u8, id_first, id_second));

    session.close();
}

test "pull mode sends diagnostic refresh after watched file and configuration changes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "select = [\"TS009\"]\n",
        .name = "pull-refresh",
    });

    defer workspace.deinit(gpa, io);

    const py_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "a.py" });
    defer gpa.free(py_path);

    const py_uri = try Session.uri_of(gpa, py_path);
    defer gpa.free(py_uri);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_with(
        &session,
        gpa,
        "{\"textDocument\":{\"diagnostic\":{}}," ++
            "\"workspace\":{\"configuration\":true,\"diagnostics\":{\"refreshSupport\":true}}}",
    );

    try expect_received(&session, gpa, "workspace/configuration");
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[{}]}");

    const init_refresh = try session.receive(gpa);
    defer gpa.free(init_refresh);

    try expect_contains(&.{ .part = "workspace/diagnostic/refresh", .text = init_refresh });
    try expect_lacks(&.{ .part = "\"params\"", .text = init_refresh });

    try Session.send_open(&session, gpa, &.{ .text = bare_except, .uri = py_uri });
    try chain_write(gpa, io, &workspace, "select = [\"TS010\"]\n");

    const watched_refresh = try notified(&session, gpa, chain_watched, .{py_uri});
    defer gpa.free(watched_refresh);

    try expect_contains(&.{ .part = "workspace/diagnostic/refresh", .text = watched_refresh });

    try diagnostic_request(&session, gpa, 10, py_uri);

    const report = try session.receive(gpa);
    defer gpa.free(report);

    try expect_lacks(&.{ .part = "TS009", .text = report });
    try expect_contains(&.{ .part = "TS010", .text = report });

    session.close();
}

test "pull mode omits diagnostic refresh when refreshSupport is false" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(
        &session,
        gpa,
        "{\"textDocument\":{\"diagnostic\":{}}," ++
            "\"workspace\":{\"diagnostics\":{\"refreshSupport\":false}}}",
    );

    try Session.send_open(&session, gpa, &.{ .text = bare_except, .uri = "file:///a.py" });
    try configuration_answer(&session, gpa, "{\"ignore\":[\"TS009\"]}");
    try session.send("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"shutdown\"}");

    const reply = try session.receive(gpa);
    defer gpa.free(reply);

    try expect_contains(&.{ .part = "\"id\":9", .text = reply });
    try expect_lacks(&.{ .part = "workspace/diagnostic/refresh", .text = reply });

    session.close();
}

test "pull diagnostic reports include the truncation notice" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "select = [\"ALL\"]\n",
        .name = "pull-truncation",
    });

    defer workspace.deinit(gpa, io);

    const py_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "many.py" });
    defer gpa.free(py_path);

    const py_uri = try Session.uri_of(gpa, py_path);
    defer gpa.free(py_uri);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);

    for (0..1_200) |index| {
        try text.print(gpa, "nameNo{d} = {d}\\n", .{ index, index });
    }

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"textDocument\":{\"diagnostic\":{}}}");
    try Session.send_open(&session, gpa, &.{ .text = text.items, .uri = py_uri });
    try diagnostic_request(&session, gpa, 2, py_uri);

    const document_report = try session.receive(gpa);
    defer gpa.free(document_report);

    try expect_contains(&.{
        .part = "the findings for this file were truncated",
        .text = document_report,
    });

    try session.send(
        \\{"jsonrpc":"2.0","id":3,"method":"workspace/diagnostic",
    ++
        \\"params":{"previousResultIds":[]}}
    );

    const workspace_report = try session.receive(gpa);
    defer gpa.free(workspace_report);

    try expect_contains(&.{
        .part = "the findings for this file were truncated",
        .text = workspace_report,
    });

    session.close();
}

test "refused first change and malformed contentChanges mark the document out of step" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try configuration_answer(&session, gpa, "{\"select\":[\"TS032\"]}");
    try open_discard(&session, gpa, &.{ .text = "a = 1\\nfooBar = 2\\n", .uri = "file:///a.py" });

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes = "{\"range\":{\"start\":{\"line\":99,\"character\":0}," ++
                "\"end\":{\"line\":99,\"character\":0}},\"text\":\"; cdEf = 3\"}",
            .uri = "file:///a.py",
        },
        2,
    );

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes = "{\"range\":{\"start\":{\"line\":1,\"character\":0}," ++
                "\"end\":{\"line\":1,\"character\":0}},\"text\":\"ghIj = 4; \"}",
            .uri = "file:///a.py",
        },
        3,
    );

    try open_discard(&session, gpa, &.{ .text = "a = 1\\n", .uri = "file:///b.py" });

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes = "{\"range\":{\"start\":{\"line\":1,\"character\":0}," ++
                "\"end\":{\"line\":1,\"character\":0}},\"text\":\"fooBar = 2\\n\"}," ++
                "{\"range\":{\"start\":{\"line\":0,\"character\":-1}," ++
                "\"end\":{\"line\":0,\"character\":0}},\"text\":\"x\"}",
            .uri = "file:///b.py",
        },
        2,
    );

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes = "{\"range\":{\"start\":{\"line\":0,\"character\":0}," ++
                "\"end\":{\"line\":0,\"character\":0}},\"text\":\"cdEf = 3\\n\"}",
            .uri = "file:///b.py",
        },
        3,
    );

    try diagnostic_request(&session, gpa, 5, "file:///a.py");
    try expect_received(&session, gpa, "\"items\":[]");
    try diagnostic_request(&session, gpa, 6, "file:///b.py");
    try expect_received(&session, gpa, "\"items\":[]");

    session.close();
}

test "pull mode reports refused opens past the document limit via showMessage" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"textDocument\":{\"diagnostic\":{}}}");

    for (0..64) |index| {
        const uri = try gpa.print("file:///{d}.py", .{index});
        defer gpa.free(uri);

        try Session.send_open(&session, gpa, &.{ .text = "value = 1\\n", .uri = uri });
    }

    try Session.send_open(&session, gpa, &.{
        .text = "camelCase64 = 1\\n",
        .uri = "file:///overflow.py",
    });

    const shown = try session.receive(gpa);
    defer gpa.free(shown);

    try expect_contains(&.{ .part = "window/showMessage", .text = shown });
    try expect_contains(&.{ .part = "at most 64 open documents", .text = shown });

    session.close();
}

test "workspace diagnostic re-lints when an imported file changes and keeps rejections" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "select = [\"TS036\"]\n",
        .name = "import-cache",
    });

    defer workspace.deinit(gpa, io);

    const status_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "status.zig" });
    defer gpa.free(status_path);

    const action_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "action.zig" });
    defer gpa.free(action_path);

    const action_uri = try Session.uri_of(gpa, action_path);
    defer gpa.free(action_uri);

    const reading_status =
        "pub const Tone = enum { idle, ready };\n" ++
        "pub const Status = enum {\n" ++
        "    offline,\n    online,\n" ++
        "    pub fn tone(status: Status) Tone {\n" ++
        "        return switch (status) {\n" ++
        "            .offline => .idle,\n" ++
        "            .online => .ready,\n" ++
        "        };\n    }\n};\n";

    const writing_status =
        "var hits: u32 = 0;\n" ++
        "pub const Tone = enum { idle, ready };\n" ++
        "pub const Status = enum {\n" ++
        "    offline,\n    online,\n" ++
        "    pub fn tone(status: Status) Tone {\n" ++
        "        hits += 1;\n" ++
        "        return switch (status) {\n" ++
        "            .offline => .idle,\n" ++
        "            .online => .ready,\n" ++
        "        };\n    }\n};\n";

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = status_path, .data = reading_status });

    const action_source =
        "const std = @import(\\\"std\\\");\\n" ++
        "const Status = @import(\\\"status.zig\\\").Status;\\n" ++
        "pub const Action = enum {\\n" ++
        "    connect,\\n    disconnect,\\n" ++
        "    pub fn toggle(status: Status) Action {\\n" ++
        "        return switch (status.tone()) {\\n" ++
        "            .idle => .connect,\\n" ++
        "            .ready => .disconnect,\\n" ++
        "        };\\n    }\\n};\\n" ++
        "test \\\"toggle\\\" {\\n" ++
        "    try std.testing.expectEqual(Action.connect, Action.toggle(.offline));\\n" ++
        "}\\n";

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_with(&session, gpa, "{\"textDocument\":{\"diagnostic\":{}}}");
    try Session.send_open(&session, gpa, &.{ .text = action_source, .uri = action_uri });

    const big = try gpa.alloc(u8, 2 * 1024 * 1024);
    defer gpa.free(big);

    @memset(big, 'x');
    try Session.send_open(&session, gpa, &.{ .text = big, .uri = "file:///big.rs" });

    try session.send(
        \\{"jsonrpc":"2.0","id":2,"method":"workspace/diagnostic",
    ++
        \\"params":{"previousResultIds":[]}}
    );

    const first = try session.receive(gpa);
    defer gpa.free(first);

    try expect_lacks(&.{ .part = "TS036", .text = first });
    try expect_contains(&.{ .part = "larger than tigerstyle-lsp analyzes", .text = first });

    const id_first = try result_id_of(first);

    const repeat_request = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"workspace/diagnostic\"," ++
            "\"params\":{{\"previousResultIds\":[{{\"uri\":\"{s}\",\"value\":\"{s}\"}}]}}}}",
        .{ action_uri, id_first },
    );

    defer gpa.free(repeat_request);

    try session.send(repeat_request);

    const repeated = try session.receive(gpa);
    defer gpa.free(repeated);

    try expect_contains(&.{ .part = "\"kind\":\"unchanged\"", .text = repeated });

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = status_path, .data = writing_status });

    const changed_request = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"workspace/diagnostic\"," ++
            "\"params\":{{\"previousResultIds\":[{{\"uri\":\"{s}\",\"value\":\"{s}\"}}]}}}}",
        .{ action_uri, id_first },
    );

    defer gpa.free(changed_request);

    try session.send(changed_request);

    const second = try session.receive(gpa);
    defer gpa.free(second);

    try expect_contains(&.{ .part = "TS036", .text = second });
    try expect_contains(&.{ .part = "larger than tigerstyle-lsp analyzes", .text = second });

    session.close();
}

test "a didChange of 15000 edits parses and applies without failing" {
    const gpa = std.testing.allocator;
    const edit_count: u32 = 15_000;
    const uri = "file:///many_edits.py";
    var initial: std.ArrayList(u8) = .empty;
    defer initial.deinit(gpa);

    for (0..edit_count) |_| try initial.appendSlice(gpa, "a = 1\\n");

    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(gpa);

    try message.print(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{{" ++
            "\"textDocument\":{{\"uri\":\"{s}\",\"version\":2}},\"contentChanges\":[",
        .{uri},
    );

    for (0..edit_count) |line| {
        if (line > 0) try message.append(gpa, ',');

        try message.print(
            gpa,
            "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":0}}," ++
                "\"end\":{{\"line\":{d},\"character\":1}}}},\"rangeLength\":1,\"text\":\"Xx\"}}",
            .{ line, line },
        );
    }

    try message.appendSlice(gpa, "]}}");

    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try open_discard(&session, gpa, &.{ .text = initial.items, .uri = uri });
    try session.send(message.items);

    const published = try session.receive(gpa);
    defer gpa.free(published);

    try expect_contains(&.{ .part = "textDocument/publishDiagnostics", .text = published });
    try expect_contains(&.{ .part = "\"version\":2", .text = published });
    try expect_lacks(&.{ .part = "-32700", .text = published });

    session.close();
}

test "a change too large to read takes its document out of step" {
    const gpa = std.testing.allocator;
    const padding = try gpa.alloc(u8, 5 * 1024 * 1024);
    defer gpa.free(padding);

    @memset(padding, ' ');

    const heads = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{" ++
            "\"textDocument\":{\"uri\":\"file:///a.py\",\"version\":2},\"contentChanges\":[",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{" ++
            "\"contentChanges\":[",
    };

    for (heads) |head| {
        var session: Session = undefined;

        try session.start(gpa, std.testing.io);
        defer session.deinit();

        try initialize_discard(&session, gpa);
        try configuration_answer(&session, gpa, "{\"select\":[\"TS032\"]}");
        try open_discard(&session, gpa, &.{ .text = "a = 1\\n", .uri = "file:///a.py" });

        const body = try std.mem.concat(gpa, u8, &.{ head, padding });
        defer gpa.free(body);

        try session.send(body);
        try expect_received(&session, gpa, "-32600");
        try change_ranged(&session, gpa, &.{ .changes = insert_first, .uri = "file:///a.py" }, 3);
        try diagnostic_request(&session, gpa, 7, "file:///a.py");
        try expect_received(&session, gpa, "\"items\":[]");
        try expect_logged(&session, gpa, "dropping a change for a document that is out of step");
    }
}

test "a change past the size limit takes the document out of step until its text arrives whole" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try configuration_answer(&session, gpa, "{\"select\":[\"TS032\"]}");

    try open_discard(&session, gpa, &.{
        .text = "a = 1\\nfooBar = 2\\n",
        .uri = "file:///a.py",
    });

    const comment = try gpa.alloc(u8, 1_100_000);
    defer gpa.free(comment);

    @memset(comment, '#');

    const oversized = try gpa.print(
        "{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}}," ++
            "\"end\":{{\"line\":0,\"character\":0}}}},\"text\":\"{s}\\n\"}}",
        .{comment},
    );

    defer gpa.free(oversized);

    try change_ranged(&session, gpa, &.{ .changes = oversized, .uri = "file:///a.py" }, 2);
    try expect_received(&session, gpa, "larger than tigerstyle-lsp analyzes");

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes = "{\"range\":{\"start\":{\"line\":0,\"character\":0}," ++
                "\"end\":{\"line\":1,\"character\":0}},\"text\":\"\"}",
            .uri = "file:///a.py",
        },
        3,
    );

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes = "{\"text\":\"a = 1\\nb = 2\\ncdEf = 3\\n\"}," ++ insert_first,
            .uri = "file:///a.py",
        },
        4,
    );

    const published = try session.receive(gpa);
    defer gpa.free(published);

    try expect_contains(&.{ .part = "\"version\":4", .text = published });
    try expect_contains(&.{ .part = "\"start\":{\"line\":3", .text = published });
    try expect_logged(&session, gpa, "dropping a change for a document that is out of step");
}

test "a document out of step takes the whole text its client sends next" {
    const gpa = std.testing.allocator;

    const refused = [_][]const u8{
        "{\"text\":\"fooBar = '\\ud800'\\n\"}",
        "{\"range\":{\"start\":{\"line\":0,\"character\":0}," ++
            "\"end\":{\"line\":0,\"character\":1}},\"text\":\"b\"}," ++
            "{\"range\":{\"start\":{\"line\":1,\"character\":0}," ++
            "\"end\":{\"line\":0,\"character\":0}},\"text\":\"x\"}",
    };

    for (refused) |changes| {
        var session: Session = undefined;

        try session.start(gpa, std.testing.io);
        defer session.deinit();

        try initialize_discard(&session, gpa);
        try configuration_answer(&session, gpa, "{\"select\":[\"TS032\"]}");
        try open_discard(&session, gpa, &.{ .text = "a = 1\\n", .uri = "file:///a.py" });

        try change_ranged(&session, gpa, &.{ .changes = changes, .uri = "file:///a.py" }, 2);

        try change_ranged(
            &session,
            gpa,
            &.{ .changes = "{\"text\":\"a = 1\\nfooBar = 2\\n\"}", .uri = "file:///a.py" },
            3,
        );

        const unreadable = std.mem.find(u8, changes, "ud800") != null;

        if (unreadable) try expect_received(&session, gpa, "-32700");

        const published = try session.receive(gpa);
        defer gpa.free(published);

        try expect_contains(&.{ .part = "\"version\":3", .text = published });
        try expect_contains(&.{ .part = "TS032", .text = published });
        try expect_contains(&.{ .part = "\"start\":{\"line\":1", .text = published });
        try expect_logged(&session, gpa, "marking a document out of step with its client");
    }
}

test "parser depth refusal is not parse error and lone surrogate change desyncs" {
    const gpa = std.testing.allocator;
    var session: Session = undefined;

    try session.start(gpa, std.testing.io);
    defer session.deinit();

    try initialize_discard(&session, gpa);
    try configuration_answer(&session, gpa, "{\"select\":[\"TS032\"]}");
    try open_discard(&session, gpa, &.{ .text = "a = 1\\n", .uri = "file:///a.py" });

    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);

    for (0..200) |_| try deep.append(gpa, '[');
    for (0..200) |_| try deep.append(gpa, ']');

    try session.send(deep.items);

    const depth_reply = try session.receive(gpa);
    defer gpa.free(depth_reply);

    try expect_contains(&.{ .part = "-32600", .text = depth_reply });
    try expect_contains(&.{ .part = "exceeds the parser limits", .text = depth_reply });
    try expect_lacks(&.{ .part = "-32700", .text = depth_reply });

    try session.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange",
    ++
        \\"params":{"textDocument":{"uri":"file:///a.py","version":2},
    ++
        \\"contentChanges":[{"text":"fooBar = '\ud800'\n"}]}}
    );

    try expect_received(&session, gpa, "-32700");

    try change_ranged(
        &session,
        gpa,
        &.{
            .changes = "{\"range\":{\"start\":{\"line\":0,\"character\":0}," ++
                "\"end\":{\"line\":0,\"character\":0}},\"text\":\"cdEf = 3\\n\"}",
            .uri = "file:///a.py",
        },
        3,
    );

    try diagnostic_request(&session, gpa, 7, "file:///a.py");
    try expect_received(&session, gpa, "\"items\":[]");

    var finished = try session.finish(gpa);
    defer finished.deinit(gpa);

    try expect_contains(&.{
        .part = "marking a document out of step with its client",
        .text = finished.stderr,
    });

    try expect_contains(&.{
        .part = "dropping a change for a document that is out of step",
        .text = finished.stderr,
    });
}

test "watchers register pyproject.toml and updating requires-python refreshes findings" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "select = [\"TS032\"]\n",
        .name = "pyproject-watch",
    });

    defer workspace.deinit(gpa, io);

    const pyproject = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "pyproject.toml" });
    defer gpa.free(pyproject);

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = pyproject,
        .data = "[project]\nrequires-python = \">=3.8\"\n",
    });

    const py_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "a.py" });
    defer gpa.free(py_path);

    const py_uri = try Session.uri_of(gpa, py_path);
    defer gpa.free(py_uri);

    const pyproject_uri = try Session.uri_of(gpa, pyproject);
    defer gpa.free(pyproject_uri);

    var session: Session = undefined;

    try session.start(gpa, io);
    defer session.deinit();

    try initialize_with(
        &session,
        gpa,
        "{\"workspace\":{\"didChangeWatchedFiles\":{\"dynamicRegistration\":true}}}",
    );

    const registration = try session.receive(gpa);
    defer gpa.free(registration);

    try expect_contains(&.{ .part = "**/pyproject.toml", .text = registration });

    const opened = try Session.open(&session, gpa, &.{
        .text = "match x:\\n    case 1:\\n        pass\\n",
        .uri = py_uri,
    });

    defer gpa.free(opened);

    try expect_contains(&.{ .part = "match", .text = opened });

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = pyproject,
        .data = "[project]\nrequires-python = \">=3.12\"\n",
    });

    const refreshed = try notified(&session, gpa, chain_watched, .{pyproject_uri});
    defer gpa.free(refreshed);

    try expect_contains(&.{ .part = "\"diagnostics\":[]", .text = refreshed });

    session.close();
}

test "hover honors plaintext format, lists all findings at position, and escapes markdown" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var workspace: Workspace = try .init(gpa, io, &.{
        .config = "select = [\"TS005\", \"TS032\"]\n",
        .name = "hover-all",
    });

    defer workspace.deinit(gpa, io);

    const py_path = try std.Io.Dir.path.join(gpa, &.{ workspace.root, "a.py" });
    defer gpa.free(py_path);

    const py_uri = try Session.uri_of(gpa, py_path);
    defer gpa.free(py_uri);

    const source = "fooBar = []\\n__registry__ = []\\n_cache_ = {}\\n__all__ = [\\\"x\\\"]\\n";
    var markdown_session: Session = undefined;

    try markdown_session.start(gpa, io);
    defer markdown_session.deinit();

    try initialize_with(
        &markdown_session,
        gpa,
        "{\"textDocument\":{\"hover\":{\"contentFormat\":[\"markdown\",\"plaintext\"]}}}",
    );

    try open_discard(&markdown_session, gpa, &.{ .text = source, .uri = py_uri });

    const both_markdown = try hover_at(&markdown_session, gpa, 2, py_uri, .{
        .character = 1,
        .line = 0,
    });

    defer gpa.free(both_markdown);

    try expect_contains(&.{ .part = "\"kind\":\"markdown\"", .text = both_markdown });
    try expect_contains(&.{ .part = "**TS005 no-mutable-globals**", .text = both_markdown });
    try expect_contains(&.{ .part = "**TS032 snake-case-names**", .text = both_markdown });
    try expect_contains(&.{ .part = "---", .text = both_markdown });

    const registry_markdown = try hover_at(&markdown_session, gpa, 3, py_uri, .{
        .character = 1,
        .line = 1,
    });

    defer gpa.free(registry_markdown);

    try expect_contains(&.{ .part = "\\\\_\\\\_registry\\\\_\\\\_", .text = registry_markdown });

    const cache_markdown = try hover_at(&markdown_session, gpa, 4, py_uri, .{
        .character = 1,
        .line = 2,
    });

    defer gpa.free(cache_markdown);

    try expect_contains(&.{ .part = "\\\\_cache\\\\_", .text = cache_markdown });

    const all_markdown = try hover_at(&markdown_session, gpa, 5, py_uri, .{
        .character = 1,
        .line = 3,
    });

    defer gpa.free(all_markdown);

    try expect_contains(&.{ .part = "\\\\_\\\\_all\\\\_\\\\_", .text = all_markdown });
    markdown_session.close();

    var plain_session: Session = undefined;

    try plain_session.start(gpa, io);
    defer plain_session.deinit();

    try initialize_with(
        &plain_session,
        gpa,
        "{\"textDocument\":{\"hover\":{\"contentFormat\":[\"plaintext\"]}}}",
    );

    try open_discard(&plain_session, gpa, &.{ .text = source, .uri = py_uri });

    const both_plain = try hover_at(&plain_session, gpa, 2, py_uri, .{
        .character = 1,
        .line = 0,
    });

    defer gpa.free(both_plain);

    try expect_contains(&.{ .part = "\"kind\":\"plaintext\"", .text = both_plain });
    try expect_contains(&.{ .part = "TS005 no-mutable-globals", .text = both_plain });
    try expect_contains(&.{ .part = "TS032 snake-case-names", .text = both_plain });
    try expect_lacks(&.{ .part = "**", .text = both_plain });
    try expect_lacks(&.{ .part = "---", .text = both_plain });

    const registry_plain = try hover_at(&plain_session, gpa, 3, py_uri, .{
        .character = 1,
        .line = 1,
    });

    defer gpa.free(registry_plain);

    try expect_contains(&.{ .part = "__registry__", .text = registry_plain });
    try expect_lacks(&.{ .part = "\\\\_", .text = registry_plain });
    plain_session.close();
}

fn hover_at(
    session: *Session,
    gpa: std.mem.Allocator,
    id: u32,
    uri: []const u8,
    position: Position,
) ![]u8 {
    assert(id > 0);
    assert(uri.len > 0);

    const request = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"textDocument/hover\"," ++
            "\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}," ++
            "\"position\":{{\"line\":{d},\"character\":{d}}}}}}}",
        .{ id, uri, position.line, position.character },
    );

    defer gpa.free(request);

    try session.send(request);

    return session.receive(gpa);
}
