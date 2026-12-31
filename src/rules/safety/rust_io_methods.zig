const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const RustResolver = @import("../rust_resolver.zig");
const RustView = scylla.rust.View;
const rust_origins = @import("../rust_origins.zig");
const scan = scylla.scan;
pub const Finding = union(enum) { fallible, function: RustView, other, unknown };
pub const Query = struct { awaited: bool, call: RustView };

const Bounds = struct {
    count: u32 = 0,
    held: [bounds_max]RustView = undefined,

    fn append(bounds: *Bounds, holder: RustView) void {
        assert(bounds.count <= bounds_max);
        assert(holder.kind().is_node());

        if (bounds.count == bounds_max) return;

        bounds.held[bounds.count] = holder;
        bounds.count += 1;
    }
};

const Call = struct {
    awaited: bool,
    method: *const Method,
    node: RustView,

    fn given_by(call: *const Call, held: []const u8) bool {
        assert(held.len > 0);

        for (call.method.interfaces) |interface| {
            if (interface.has(held)) return true;
        }

        return false;
    }

    fn is_library(call: *const Call, path: *const RustResolver.Path) bool {
        assert(path.count > 0);

        if (path.count == 1) return true;
        if (scan.word_in(&library_roots, path.first())) return true;
        return call.awaited and std.mem.eql(u8, path.first(), library_awaited);
    }

    fn reaches_slices(call: *const Call) bool {
        assert(call.method.interfaces.len > 0);

        return switch (call.method.interfaces[0]) {
            .file, .writer_of_text => false,
            .reader, .reader_buffered, .writer => true,
        };
    }
};

const Constrained = struct { holder: RustView, name: []const u8 };

const Interface = enum {
    file,
    reader,
    reader_buffered,
    writer,
    writer_of_text,

    fn has(interface: Interface, name: []const u8) bool {
        assert(name.len > 0);

        return switch (interface) {
            .file => std.mem.eql(u8, name, file_name),
            .reader => scan.word_in(&readers, name),
            .reader_buffered => scan.word_in(&readers_buffered, name),
            .writer => scan.word_in(&writers, name),
            .writer_of_text => scan.word_in(&writers_of_text, name),
        };
    }

    fn required(interface: Interface) ?[]const u8 {
        return switch (interface) {
            .file => null,
            .reader => "read",
            .reader_buffered => "fill_buf",
            .writer => "write",
            .writer_of_text => "write_str",
        };
    }
};

const Method = struct { arguments: u32, interfaces: []const Interface, name: []const u8 };
const Step = struct { held: []const u8, member: []const u8, result: []const u8 };
const Stream = struct { function: []const u8, type: []const u8 };
const bounds_max: u32 = 16;
const builder_names = [_][]const u8{ "Command", "OpenOptions" };
const file_name = "File";
const library_awaited = "tokio";
const library_roots = [_][]const u8{ "alloc", "core", "fmt", "fs", "io", "net", "process", "std" };

const methods = [_]Method{
    .{ .arguments = 0, .interfaces = &.{.writer}, .name = "flush" },
    .{ .arguments = 1, .interfaces = &.{.reader}, .name = "read_exact" },
    .{ .arguments = 1, .interfaces = &.{.reader_buffered}, .name = "read_line" },
    .{ .arguments = 1, .interfaces = &.{.reader}, .name = "read_to_end" },
    .{ .arguments = 1, .interfaces = &.{.reader}, .name = "read_to_string" },
    .{ .arguments = 2, .interfaces = &.{.reader_buffered}, .name = "read_until" },
    .{ .arguments = 0, .interfaces = &.{.file}, .name = "sync_all" },
    .{ .arguments = 0, .interfaces = &.{.file}, .name = "sync_data" },
    .{ .arguments = 1, .interfaces = &.{.writer}, .name = "write_all" },
    .{ .arguments = 1, .interfaces = &.{ .writer, .writer_of_text }, .name = "write_fmt" },
    .{ .arguments = 1, .interfaces = &.{.writer_of_text}, .name = "write_str" },
    .{ .arguments = 1, .interfaces = &.{.writer}, .name = "write_vectored" },
};

const operands_other: u32 = 2;

const readers = [_][]const u8{
    "AsyncBufRead",
    "AsyncBufReadExt",
    "AsyncRead",
    "AsyncReadExt",
    "BufRead",
    "BufReader",
    "Chain",
    "ChildStderr",
    "ChildStdout",
    "Cursor",
    "Empty",
    "File",
    "PipeReader",
    "Read",
    "Repeat",
    "Stdin",
    "StdinLock",
    "Take",
    "TcpStream",
    "UnixStream",
    "VecDeque",
};

const readers_buffered = [_][]const u8{
    "AsyncBufRead",
    "AsyncBufReadExt",
    "BufRead",
    "BufReader",
    "Chain",
    "Cursor",
    "Empty",
    "Stdin",
    "StdinLock",
    "Take",
    "VecDeque",
};

const self_name = "self";

const steps = [_]Step{
    .{ .held = "Child", .member = "stderr", .result = "ChildStderr" },
    .{ .held = "Child", .member = "stdin", .result = "ChildStdin" },
    .{ .held = "Child", .member = "stdout", .result = "ChildStdout" },
    .{ .held = "Command", .member = "spawn", .result = "Child" },
    .{ .held = "File", .member = "options", .result = "OpenOptions" },
    .{ .held = "File", .member = "try_clone", .result = "File" },
    .{ .held = "OpenOptions", .member = "open", .result = "File" },
    .{ .held = "Stderr", .member = "lock", .result = "StderrLock" },
    .{ .held = "Stdin", .member = "lock", .result = "StdinLock" },
    .{ .held = "Stdout", .member = "lock", .result = "StdoutLock" },
    .{ .held = "TcpListener", .member = "accept", .result = "TcpStream" },
    .{ .held = "TcpStream", .member = "try_clone", .result = "TcpStream" },
    .{ .held = "UnixListener", .member = "accept", .result = "UnixStream" },
    .{ .held = "UnixStream", .member = "try_clone", .result = "UnixStream" },
};

const streams = [_]Stream{
    .{ .function = "stderr", .type = "Stderr" },
    .{ .function = "stdin", .type = "Stdin" },
    .{ .function = "stdout", .type = "Stdout" },
};

const vector_macro = "vec";
const vector_name = "Vec";

const writers = [_][]const u8{
    "AsyncWrite",
    "AsyncWriteExt",
    "BorrowedCursor",
    "BufWriter",
    "ChildStdin",
    "Cursor",
    "Empty",
    "File",
    "LineWriter",
    "PipeWriter",
    "Sink",
    "Stderr",
    "StderrLock",
    "Stdout",
    "StdoutLock",
    "TcpStream",
    "UnixStream",
    "Vec",
    "VecDeque",
    "Write",
};

const writers_of_text = [_][]const u8{ "Formatter", "OsString", "String", "Write" };

pub fn finding_of(resolver: *const RustResolver, query: Query) Finding {
    assert(resolver.is_ready);
    assert(query.call.kind().category() == .call);

    if (query.call.kind() != .expr_method_call) return .other;

    const named = query.call.child_first_of(.ident) orelse return .unknown;
    const method = method_named(named.text(resolver.context.source)) orelse return .other;
    if (query.call.children().count() != method.arguments + operands_other) return .other;

    const call: Call = .{ .awaited = query.awaited, .method = method, .node = query.call };
    const receiver = query.call.child_first() orelse return .unknown;

    const origin = rust_origins.origin_of(resolver, receiver) orelse {
        var bounds: Bounds = .{};

        bounds.append(trait_of_self(resolver, receiver) orelse return .unknown);

        return finding_in_bounds(resolver, &bounds, &call);
    };

    if (origin.is_type()) return finding_of_type(resolver, &origin, &call);

    const made = type_made(resolver, &origin, &call) orelse return .unknown;
    return if (call.given_by(made)) .fallible else .unknown;
}

fn append_bounds_of(
    resolver: *const RustResolver,
    bounds: *Bounds,
    options: *const Constrained,
) void {
    assert(options.name.len > 0);
    assert(options.holder.kind().is_node());

    const clause = options.holder.child_first_of(.where_clause) orelse return;
    var predicates = clause.children_of(.predicate_type);

    for (0..predicates.remaining) |_| {
        const predicate = predicates.next() orelse break;
        const constrained = RustResolver.child_typed(predicate) orelse continue;
        if (constrained.kind() != .type_path) continue;

        const path = resolver.path_named(constrained) orelse continue;
        if (path.count > 1) continue;
        if (std.mem.eql(u8, path.last(), options.name)) bounds.append(predicate);
    }
}

fn finding_in_bounds(resolver: *const RustResolver, bounds: *Bounds, call: *const Call) Finding {
    assert(bounds.count > 0);
    assert(bounds.count <= bounds_max);

    for (0..bounds_max) |position| {
        if (position >= bounds.count) break;

        const holder = bounds.held[position];
        if (method_declared(resolver, holder, call)) |function| return .{ .function = function };

        var held = holder.children_of(.trait_bound);

        for (0..held.remaining) |_| {
            const bound = held.next() orelse break;
            const path = resolver.path_named(bound) orelse continue;

            switch (resolver.resolve(&path)) {
                .declared => |binding| bounds.append(resolver.holder_of(binding) orelse continue),
                .foreign => |foreign| if (gives(call, &foreign)) return .fallible,
                .items, .member, .module, .value => {},
            }
        }
    }

    return .unknown;
}

fn finding_in_file(
    resolver: *const RustResolver,
    typed: *const rust_origins.Typed,
    call: *const Call,
) Finding {
    assert(resolver.is_ready);

    const context = resolver.context;
    const held = rust_origins.name_of_type(resolver, typed) orelse return .unknown;

    if (context.tables.method_of(&.{ .held = held, .name = call.method.name })) |method| {
        return .{ .function = context.view(method.node).rust };
    }

    for (call.method.interfaces) |interface| {
        const name = interface.required() orelse continue;
        const required = context.tables.method_of(&.{ .held = held, .name = name }) orelse continue;
        const item = context.view(required.node).rust.parent() orelse continue;
        const spelled = item.child_first_of(.path) orelse continue;
        const path = resolver.path_spelled(spelled) orelse continue;

        switch (resolver.resolve(&path)) {
            .foreign => |foreign| if (gives(call, &foreign)) return .fallible,
            else => {},
        }
    }

    return .unknown;
}

fn finding_of_parameter(
    resolver: *const RustResolver,
    parameter: RustView,
    call: *const Call,
) Finding {
    assert(parameter.kind() == .type_param);

    const named = parameter.child_first_of(.ident) orelse return .unknown;
    const generics = parameter.parent() orelse return .unknown;
    const holder = generics.parent() orelse return .unknown;
    const name = named.text(resolver.context.source);
    var bounds: Bounds = .{};

    bounds.append(parameter);
    append_bounds_of(resolver, &bounds, &.{ .holder = holder, .name = name });

    if (resolver.context.function_at(call.node.span().offset)) |function| {
        if (function.rust.child_first_of(.signature)) |signature| {
            if (signature.index() != holder.index()) {
                append_bounds_of(resolver, &bounds, &.{ .holder = signature, .name = name });
            }
        }
    }

    return finding_in_bounds(resolver, &bounds, call);
}

fn finding_of_type(
    resolver: *const RustResolver,
    origin: *const rust_origins.Origin,
    call: *const Call,
) Finding {
    assert(resolver.is_ready);
    assert(origin.is_type());

    const typed = rust_origins.type_of(resolver, origin);

    if (typed == .foreign) {
        const path = typed.foreign.path;

        if (call.is_library(&path)) {
            const held = type_settled(path.last(), &origin.members) orelse return .unknown;
            if (call.given_by(held)) return .fallible;
        }
    }

    if (origin.members.count > 0) return .unknown;

    switch (typed) {
        .foreign, .record => return finding_in_file(resolver, &typed, call),
        .other => |other| {
            switch (other.kind()) {
                .type_impl_trait, .type_trait_object => {
                    var bounds: Bounds = .{};

                    bounds.append(other);

                    return finding_in_bounds(resolver, &bounds, call);
                },
                .type_slice => return if (call.reaches_slices()) .fallible else .unknown,
                else => return finding_in_file(resolver, &typed, call),
            }
        },
        .parameter => |parameter| return finding_of_parameter(resolver, parameter, call),
    }
}

fn gives(call: *const Call, path: *const RustResolver.Path) bool {
    assert(path.count > 0);

    if (!call.is_library(path)) return false;
    return call.given_by(path.last());
}

fn method_declared(resolver: *const RustResolver, holder: RustView, call: *const Call) ?RustView {
    assert(holder.kind().is_node());

    if (holder.kind() != .item_trait) return null;

    var functions = holder.children_of(.trait_item_fn);

    for (0..functions.remaining) |_| {
        const function = functions.next() orelse return null;
        const signature = function.child_first_of(.signature) orelse continue;
        const named = signature.child_first_of(.ident) orelse continue;
        if (std.mem.eql(u8, named.text(resolver.context.source), call.method.name)) return function;
    }

    return null;
}

fn method_named(name: []const u8) ?*const Method {
    assert(name.len > 0);

    for (&methods) |*method| {
        if (std.mem.eql(u8, method.name, name)) return method;
    }

    return null;
}

fn stepped(options: *const struct { held: []const u8, member: []const u8 }) ?[]const u8 {
    assert(options.held.len > 0);
    assert(options.member.len > 0);

    for (steps) |step| {
        if (!std.mem.eql(u8, step.held, options.held)) continue;
        if (std.mem.eql(u8, step.member, options.member)) return step.result;
    }

    if (scan.word_in(&builder_names, options.held)) return options.held;
    return null;
}

fn trait_of_self(resolver: *const RustResolver, receiver: RustView) ?RustView {
    assert(receiver.kind().is_node());

    if (receiver.kind() != .expr_path) return null;

    const path = resolver.path_named(receiver) orelse return null;
    if (path.count > 1) return null;
    if (!std.mem.eql(u8, path.last(), self_name)) return null;

    const holder = resolver.holder_of_self_at(receiver.span().offset) orelse return null;
    if (holder.kind() != .item_trait) return null;
    return holder;
}

fn type_called(resolver: *const RustResolver, node: RustView, call: *const Call) ?[]const u8 {
    assert(node.kind() == .expr_call);

    const callee = node.child_first() orelse return null;
    if (callee.kind() != .expr_path) return null;

    var path = resolver.path_named(callee) orelse return null;

    path.space = .value;

    var made = switch (resolver.resolve(&path)) {
        .foreign => |foreign| foreign,
        else => return null,
    };

    const function = made.last();

    if (call.is_library(&made)) {
        for (streams) |stream| {
            if (std.mem.eql(u8, stream.function, function)) return stream.type;
        }
    }

    if (made.count == 1) return null;

    made.count -= 1;

    if (!call.is_library(&made)) return null;
    return stepped(&.{ .held = made.last(), .member = function }) orelse made.last();
}

fn type_made(
    resolver: *const RustResolver,
    origin: *const rust_origins.Origin,
    call: *const Call,
) ?[]const u8 {
    assert(resolver.is_ready);
    assert(!origin.is_type());

    switch (origin.node.kind()) {
        .expr_call => {
            const called = type_called(resolver, origin.node, call) orelse return null;
            return type_settled(called, &origin.members);
        },
        .expr_macro => {
            const macro = origin.node.child_first_of(.macro) orelse return null;
            const path = resolver.path_named(macro) orelse return null;
            if (!std.mem.eql(u8, path.last(), vector_macro)) return null;
            return type_settled(vector_name, &origin.members);
        },
        else => return null,
    }
}

fn type_settled(start: []const u8, members: *const rust_origins.Members) ?[]const u8 {
    assert(start.len > 0);

    var held = start;
    var pending = members.count;

    for (0..members.count) |_| {
        pending -= 1;

        switch (members.held[pending]) {
            .index => |index| if (index > 0) return null,
            .name, .result => |member| held = stepped(&.{
                .held = held,
                .member = member,
            }) orelse return null,
            .success => {},
        }
    }

    return held;
}
