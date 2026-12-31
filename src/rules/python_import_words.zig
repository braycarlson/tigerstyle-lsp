const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Context = @import("context.zig");
const NameLists = @import("name_lists.zig");
const Positions = @import("../linter.zig").NamePostings.Positions;
const PythonImport = scylla.python.Import;
const PythonView = scylla.python.View;

context: *const Context,
name: []const u8,
words: Positions,

const ImportWords = @This();

pub fn of(context: *const Context, name: []const u8) ImportWords {
    assert(context.front.language == .python);
    assert(name.len > 0);

    return .{
        .context = context,
        .name = name,
        .words = context.listed(&.{ .name = name, .role = .import_word }),
    };
}

pub fn next(imports: *ImportWords) ?PythonView {
    const context = imports.context;

    assert(imports.name.len > 0);

    for (0..imports.words.remaining()) |_| {
        const offset = imports.words.next() orelse return null;
        if (!std.mem.eql(u8, NameLists.word_at(context, offset), imports.name)) continue;

        const held = context.front.enclosing(.import, offset) orelse continue;

        return held.python;
    }

    return null;
}

pub fn next_statement(imports: *ImportWords) ?PythonImport {
    assert(imports.name.len > 0);

    for (0..imports.words.remaining()) |_| {
        const held = imports.next() orelse return null;
        if (held.as_import()) |statement| return statement;

        const parent = held.parent() orelse continue;
        if (parent.as_import()) |statement| return statement;
    }

    return null;
}
