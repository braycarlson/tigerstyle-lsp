const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../linter.zig").languages;
const ChangeError = scylla.TextDocument.ChangeError;
const Envelope = scylla.transport.rpc.Envelope;
const Handle = scylla.Documents.Handle;
const log = scylla.log;
const lsp = scylla.lsp;
const json = @import("json");
const Editor = @import("editor.zig");
const Entry = @import("../linter.zig").Document.Entry;
const Sender = scylla.transport.Sender;
const Session = @import("session.zig");

const FolderAction = enum {
    add,
    remove,
};

const refuse_backward = "the change runs backward";
const refuse_malformed = "the change did not parse";
const refuse_range = "the change lies outside the document";

pub fn did_open(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    const parameters = envelope.parameters orelse return;

    const uri = lsp.text_document_string(message, parameters, "uri") orelse {
        log.line("dropping an open without a uri", .{});

        return;
    };

    const handle = session.documents.open_text(message, uri) catch |err| switch (err) {
        error.DocumentsExhausted => {
            log.line("refusing an open past {d} documents", .{session.documents.count()});

            const uri_text = message.text_of(uri) orelse return;
            const version = lsp.text_document_integer(message, parameters, "version") orelse 0;

            return session.open_refused_notice(uri_text, version);
        },
        error.URIInvalid, error.URITooLong => {
            log.line("dropping an open with an unusable uri", .{});

            return;
        },
    };

    const entry = session.documents.get_mut(handle);
    const version = lsp.text_document_integer(message, parameters, "version") orelse 0;

    entry.state.language = languages.of_path(entry.file.uri());

    entry.file.version_set(version);

    const text = lsp.text_document_string(message, parameters, "text") orelse {
        log.line("dropping an open without text", .{});

        return;
    };

    entry.state.desynced = false;

    session.configuration_stale();

    if (entry.file.text_set(message, text)) |_| {
        try session.analyze(handle);
    } else |rejection| {
        try session.reject(handle, rejection);
    }

    try session.publish(handle);
}

pub fn did_change(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    const parameters = envelope.parameters orelse return;

    const uri = lsp.text_document_string(message, parameters, "uri") orelse {
        log.line("dropping a change without a uri", .{});

        return;
    };

    const handle = session.documents.find_text(message, uri) orelse {
        log.line("dropping a change for a document that is not open", .{});

        return;
    };

    var changes = lsp.Changes.init(message, parameters) catch |err| switch (err) {
        error.Malformed => return document_desync(session, handle, refuse_malformed),
    };

    const version = lsp.text_document_integer(message, parameters, "version") orelse 0;
    const entry = session.documents.get_mut(handle);

    if (changes_apply(entry, message, &changes)) |refusal| switch (refusal) {
        error.RangeBackward => return document_desync(session, handle, refuse_backward),
        error.RangeOutside => return document_desync(session, handle, refuse_range),
        error.LinesExhausted, error.TextExhausted, error.UTF8Invalid => |rejection| {
            entry.file.version_set(version);

            try session.reject(handle, rejection);

            return session.publish(handle);
        },
    };

    if (entry.state.desynced) {
        log.line("dropping a change for a document that is out of step with its client", .{});

        return;
    }

    entry.file.version_set(version);

    try session.analyze(handle);
    try session.publish(handle);
}

fn changes_apply(
    entry: Entry,
    message: *const json.Document,
    changes: *lsp.Changes,
) ?ChangeError {
    assert(entry.file.uri().len > 0);

    var refusal: ?ChangeError = null;

    for (0..changes.remaining) |_| {
        const change = changes.next() orelse break;

        if (change.range == null) {
            entry.state.desynced = false;
            refusal = null;
        } else if (entry.state.desynced) {
            continue;
        } else {
            assert(refusal == null);
        }

        entry.file.apply_text(change.range, message, change.text) catch |err| {
            entry.state.desynced = true;
            refusal = err;
        };
    }

    if (refusal != null) assert(entry.state.desynced);

    return refusal;
}

pub fn document_desync(session: *Session, handle: Handle, reason: []const u8) void {
    assert(handle.slot < session.documents.states.len);
    assert(reason.len > 0);

    const entry = session.documents.get_mut(handle);

    entry.state.desynced = true;
    entry.state.analysis_clear();
    session.documents.fixes_of_mut(handle).clear();
    session.dependencies.clear(handle.slot);

    log.line("marking a document out of step with its client: {s}", .{reason});
}

pub fn did_close(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    const parameters = envelope.parameters orelse return;

    const uri = lsp.text_document_string(message, parameters, "uri") orelse {
        log.line("dropping a close without a uri", .{});

        return;
    };

    const handle = session.documents.find_text(message, uri) orelse {
        const uri_text = message.text_of(uri) orelse return;
        if (uri_text.len == 0) return;

        return session.open_refused_clear(uri_text);
    };

    session.documents.get_mut(handle).state.diagnostics.clear();
    session.dependencies.clear(handle.slot);

    try session.publish(handle);

    session.documents.close(handle);

    assert(session.documents.find_text(message, uri) == null);
}

pub fn did_save(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    const parameters = envelope.parameters orelse return;

    const uri = lsp.text_document_string(message, parameters, "uri") orelse {
        log.line("dropping a save without a uri", .{});

        return;
    };

    const handle = session.documents.find_text(message, uri) orelse {
        log.line("dropping a save for a document that is not open", .{});

        return;
    };

    if (session.documents.get(handle).state.desynced) return;

    session.configuration_stale();
    try session.analyze(handle);
    session.dependencies.invalidate_importers(handle.slot);

    if (fixable(session, handle)) try session.fix_on_save(handle);

    try session.publish(handle);
}

fn fixable(session: *Session, handle: Handle) bool {
    if (!session.fixes_on_save(handle)) return false;
    if (!session.apply_edit) return false;

    const fixes = session.documents.fixes_of(handle);
    const document = session.documents.get(handle);

    for (document.state.diagnostics.slice()) |diagnostic| {
        const fix = fixes.fix_of(&diagnostic) orelse continue;
        if (fix.applicability.reaches(.safe)) return true;
    }

    return false;
}

pub fn did_change_configuration(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    assert(session.state == .initialized);

    if (session.workspace_configuration) return session.configuration_pull();

    const parameters = envelope.parameters orelse return;
    const settings = message.member(parameters, "settings") orelse return;

    if (message.kind_of(settings) == .null_value) {
        session.editor_clear(Editor.folder_count_max);

        return session.reload();
    }

    if (message.kind_of(settings) != .object) return;

    if (message.member(settings, "tigerstyle")) |section| {
        try session.editor_read(Editor.folder_count_max, message, section);
    } else {
        session.editor_clear(Editor.folder_count_max);
    }

    try session.reload();
}

pub fn did_change_workspace_folders(
    session: *Session,
    message: *const json.Document,
    envelope: *const Envelope,
) Sender.WriteError!void {
    assert(session.state == .initialized);

    const parameters = envelope.parameters orelse return;
    const event = message.member(parameters, "event") orelse return;
    if (message.kind_of(event) != .object) return;

    const removed = folders_apply(session, message, event, .remove);
    const added = folders_apply(session, message, event, .add);

    if (added) {
        if (session.workspace_configuration) return session.configuration_pull();

        return session.reload();
    }

    if (!removed) return;

    try session.reload();

    if (session.workspace_configuration) try session.configuration_pull();
}

fn folders_apply(
    session: *Session,
    message: *const json.Document,
    event: json.Node,
    action: FolderAction,
) bool {
    assert(@backingInt(event) < message.node_count);
    assert(message.kind_of(event) == .object);

    const key = switch (action) {
        .add => "added",
        .remove => "removed",
    };

    const listed = message.member(event, key) orelse return false;
    if (message.kind_of(listed) != .array) return false;

    var items = message.items(listed);
    var changed = false;

    for (0..items.remaining + 1) |_| {
        const folder = items.next() orelse break;
        const uri_node = message.member(folder, "uri") orelse continue;
        const uri_text = message.text_of(uri_node) orelse continue;

        const updated = switch (action) {
            .add => session.folder_add_uri(uri_text),
            .remove => session.folder_remove_uri(uri_text),
        };

        if (updated) changed = true;
    } else unreachable;

    return changed;
}
