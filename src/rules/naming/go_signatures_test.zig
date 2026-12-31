const std = @import("std");
const assert = std.debug.assert;
const go_interfaces = @import("go_interfaces.zig");
const go_signatures = @import("go_signatures.zig");
const testing = @import("../testing.zig");

const Case = struct {
    is_fixed: bool,
    method: []const u8,
};

const Program = struct {
    cases: [method_count_max]Case,
    count: u32,
    declarations: std.ArrayList(u8),
    path_count: u32,
    paths: [path_count_max][]const u8,

    const empty: Program = .{
        .cases = undefined,
        .count = 0,
        .declarations = .empty,
        .path_count = 0,
        .paths = undefined,
    };

    fn append(
        program: *Program,
        gpa: std.mem.Allocator,
        method: []const u8,
        spelling: Spelling,
    ) !void {
        assert(method.len > 0);
        assert(program.count < method_count_max);

        const declarations = &program.declarations;
        const index = program.count;
        const parameters = std.mem.findScalar(u8, method, '(').?;
        var names_a_package = false;
        var offset: usize = 0;

        try declarations.print(
            gpa,
            "\ntype held_{d} struct{{}}\n\nfunc (h held_{d}) ",
            .{ index, index },
        );

        for (0..method.len) |_| {
            if (offset == method.len) break;

            const word = word_at(method, offset);

            if (std.mem.findScalarLast(u8, word, '.')) |dot| {
                const path = program.path_index(word[0..dot]);

                names_a_package = true;
                try declarations.print(gpa, "p{d}{s}", .{ path, word[dot..] });
            } else {
                try declarations.appendSlice(gpa, word);
            }

            offset += word.len;
            if (offset == method.len) break;

            const mark = if (std.mem.startsWith(u8, method[offset..], variadic_mark))
                variadic_mark
            else
                method[offset..][0..1];

            try declarations.appendSlice(gpa, mark);
            offset += mark.len;

            if (spelling != .extended) continue;
            if (offset != parameters + 1) continue;

            try declarations.appendSlice(gpa, "[7]complex64");
            if (method[offset] != ')') try declarations.append(gpa, ',');
        }

        try declarations.appendSlice(gpa, " {\n\tpanic(0)\n}\n");

        program.cases[index] = .{
            .is_fixed = switch (spelling) {
                .extended => false,
                .moved => !names_a_package,
                .standard => true,
            },
            .method = method[0..parameters],
        };

        program.count += 1;
    }

    fn path_index(program: *Program, path: []const u8) u32 {
        assert(path.len > 0);
        assert(program.path_count < path_count_max);

        for (program.paths[0..program.path_count], 0..) |held, index| {
            if (std.mem.eql(u8, held, path)) return @intCast(index);
        }

        const added = program.path_count;

        program.paths[added] = path;
        program.path_count += 1;

        assert(added < program.path_count);

        return added;
    }

    fn source_of(program: *const Program, gpa: std.mem.Allocator, spelling: Spelling) ![]u8 {
        assert(program.count > 0);
        assert(program.path_count <= path_count_max);

        const suffix = if (spelling == .moved) "/other" else "";
        var source: std.ArrayList(u8) = .empty;
        errdefer source.deinit(gpa);

        try source.appendSlice(gpa, "package p\n\n");

        for (program.paths[0..program.path_count], 0..) |path, index| {
            try source.print(gpa, "import p{d} \"{s}{s}\"\n", .{ index, path, suffix });
        }

        try source.appendSlice(gpa, program.declarations.items);

        return source.toOwnedSlice(gpa);
    }

    fn word_at(method: []const u8, offset: usize) []const u8 {
        assert(offset < method.len);

        const rest = method[offset..];
        if (std.mem.startsWith(u8, rest, variadic_mark)) return "";

        const length = std.mem.findAny(u8, rest, name_marks) orelse rest.len;

        assert(length <= rest.len);

        return rest[0..length];
    }
};

const Spelling = enum { extended, moved, standard };
const method_count_max: u32 = 16;
const name_marks = "()[],* ";
const path_count_max: u32 = 32;
const variadic_mark = "...";

fn expect_fixed(source: []const u8, cases: []const Case) !void {
    assert(source.len > 0);
    assert(cases.len > 0);

    var fixture: testing.Fixture = undefined;
    try fixture.init(.go, source);
    defer fixture.deinit();

    const context = &fixture.context;
    var checked: u32 = 0;

    for (0..context.front.node_count()) |index| {
        const function = context.view(@intCast(index)).go.as_function() orelse continue;
        if (function.receiver() == null) continue;

        const case = &cases[checked];
        const signature = function.signature().?;
        const name = signature.child_first_of(.ident).?.text(source);

        errdefer std.debug.print("{s} in\n{s}\n", .{ name, source });

        try std.testing.expectEqualStrings(case.method, name);
        try std.testing.expectEqual(
            case.is_fixed,
            go_signatures.is_fixed(context, name, signature),
        );

        checked += 1;
    }

    try std.testing.expectEqual(cases.len, checked);
}

fn growing_methods(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package http\n\nimport . \"io/fs\"\n\n");

    for (0..count) |index| {
        try source.print(gpa, "type held_{d} struct{{}}\n\n" ++
            "func (a held_{d}) ServeHTTP(w ResponseWriter, r *Request) {{}}\n\n" ++
            "func (a held_{d}) Stat() (FileInfo, error) {{ return nil, nil }}\n\n" ++
            "type member_{d} interface {{\n\tOpen(name string) (File, error)\n}}\n\n", .{
            index,
            index,
            index,
            index,
        });
    }

    return source.toOwnedSlice(gpa);
}

test "TIGER-1468 the go methods of the table are sorted by name" {
    const methods = &go_interfaces.methods;

    for (methods[0 .. methods.len - 1], methods[1..]) |method, next| {
        const name = method[0..std.mem.findScalar(u8, method, '(').?];
        const name_next = next[0..std.mem.findScalar(u8, next, '(').?];
        const order = std.mem.order(u8, name, name_next);

        try std.testing.expect(order != .gt);
        if (order == .eq) try std.testing.expect(std.mem.order(u8, method, next) == .lt);
    }
}

test "TIGER-1468 every go method of the table is fixed only as the interface spells it" {
    const gpa = std.testing.allocator;

    var chunks = std.mem.window(
        []const u8,
        &go_interfaces.methods,
        method_count_max,
        method_count_max,
    );

    for (0..go_interfaces.methods.len) |_| {
        const methods = chunks.next() orelse break;

        for (std.enums.values(Spelling)) |spelling| {
            var program: Program = .empty;
            defer program.declarations.deinit(gpa);

            for (methods) |method| try program.append(gpa, method, spelling);

            const source = try program.source_of(gpa, spelling);
            defer gpa.free(source);

            try expect_fixed(source, program.cases[0..program.count]);
        }
    } else unreachable;
}

test "TIGER-1468 a go signature is the standard one in any spelling" {
    const source =
        \\package p
        \\
        \\import (
        \\    "io"
        \\    . "io/fs"
        \\    h "net/http"
        \\    "os"
        \\    "time"
        \\)
        \\
        \\type anything = interface{}
        \\type instant = time.Time
        \\type held struct{}
        \\
        \\func (a held) As(target anything) bool { panic(0) }
        \\func (a held) Errorf(format string, values ...interface{}) {}
        \\func (a held) Less(i, j int) bool { panic(0) }
        \\func (a held) ReadDir(name string) ([]os.DirEntry, error) { panic(0) }
        \\func (a held) ReadFrom(r (io.Reader)) (count int64, err error) { panic(0) }
        \\func (a *held) ServeHTTP(w h.ResponseWriter, r *h.Request) {}
        \\func (a held) SetDeadline(at instant) error { panic(0) }
        \\func (a held) Stat() (FileInfo, error) { panic(0) }
        \\func (a held) Swap(i int, j int) {}
        \\func (a held) Write([]uint8) (int, error) { panic(0) }
        \\
    ;

    try expect_fixed(source, &.{
        .{ .is_fixed = true, .method = "As" },
        .{ .is_fixed = true, .method = "Errorf" },
        .{ .is_fixed = true, .method = "Less" },
        .{ .is_fixed = true, .method = "ReadDir" },
        .{ .is_fixed = true, .method = "ReadFrom" },
        .{ .is_fixed = true, .method = "ServeHTTP" },
        .{ .is_fixed = true, .method = "SetDeadline" },
        .{ .is_fixed = true, .method = "Stat" },
        .{ .is_fixed = true, .method = "Swap" },
        .{ .is_fixed = true, .method = "Write" },
    });
}

test "TIGER-1655 a go signature with other types under the same names is not fixed" {
    const source =
        \\package p
        \\
        \\import (
        \\    "example.org/other/http"
        \\    "io"
        \\    "os"
        \\)
        \\
        \\type FileInfo struct{}
        \\type Time = int
        \\type error string
        \\type held struct{}
        \\
        \\func (a held) Less(i int, j int64) bool { panic(0) }
        \\func (a held) MarshalText() []byte { panic(0) }
        \\func (a held) ReadFrom(r *io.Reader) int { panic(0) }
        \\func (a held) ServeHTTP(w http.ResponseWriter, r *http.Request) {}
        \\func (a held) Set(value ...string) error { panic(0) }
        \\func (a held) Stat() (FileInfo, os.PathError) { panic(0) }
        \\func (a held) Swap(i, j, k int) {}
        \\func (a held) Timeout() Time { panic(0) }
        \\func (a held) Write(data []byte) (int, error) { panic(0) }
        \\
    ;

    try expect_fixed(source, &.{
        .{ .is_fixed = false, .method = "Less" },
        .{ .is_fixed = false, .method = "MarshalText" },
        .{ .is_fixed = false, .method = "ReadFrom" },
        .{ .is_fixed = false, .method = "ServeHTTP" },
        .{ .is_fixed = false, .method = "Set" },
        .{ .is_fixed = false, .method = "Stat" },
        .{ .is_fixed = false, .method = "Swap" },
        .{ .is_fixed = false, .method = "Timeout" },
        .{ .is_fixed = false, .method = "Write" },
    });
}

test "TIGER-1655 a bare go type name is the standard one only inside its own package" {
    const methods = "\n\ntype held struct{}\n\n" ++
        "func (a held) ServeHTTP(w ResponseWriter, r *Request) {}\n";

    try expect_fixed(
        "package http" ++ methods,
        &.{.{ .is_fixed = true, .method = "ServeHTTP" }},
    );
    try expect_fixed(
        "package main" ++ methods,
        &.{.{ .is_fixed = false, .method = "ServeHTTP" }},
    );
    try expect_fixed(
        "package main\n\nimport . \"net/http\"" ++ methods,
        &.{.{ .is_fixed = true, .method = "ServeHTTP" }},
    );
    try expect_fixed(
        "package main\n\nimport . \"net/http\"\n\ntype Request struct{}" ++ methods,
        &.{.{ .is_fixed = false, .method = "ServeHTTP" }},
    );
}

test "TIGER-1655 a go package is the standard one only in a directory that can hold it" {
    const source = "package http\n\ntype held struct{}\n\n" ++
        "func (a held) ServeHTTP(w ResponseWriter, r *Request) {}\n";

    const places = [_]struct { bool, []const u8 }{
        .{ true, "http/server.go" },
        .{ true, "server.go" },
        .{ true, "src/net/http/server.go" },
        .{ false, "src/server.go" },
        .{ false, "src/web/http/server.go" },
    };

    var fixture: testing.Fixture = undefined;
    try fixture.init(.go, source);
    defer fixture.deinit();

    const context = &fixture.context;
    const method = context.view(context.front.nodes_of(.function)[0]).go;
    const signature = method.as_function().?.signature().?;

    for (places) |place| {
        context.path = place[1];

        const is_fixed = go_signatures.is_fixed(context, "ServeHTTP", signature);

        errdefer std.debug.print("{s}\n", .{place[1]});

        try std.testing.expectEqual(place[0], is_fixed);
    }
}

test "TIGER-1655 a go type declared inside a function is not the standard one" {
    const source =
        \\package http
        \\
        \\type Request struct{}
        \\
        \\type outer interface{ ServeHTTP(w ResponseWriter, r *Request) }
        \\
        \\func run() {
        \\    type Request struct{}
        \\    type inner interface{ ServeHTTP(w ResponseWriter, r *Request) }
        \\}
        \\
    ;

    var fixture: testing.Fixture = undefined;
    try fixture.init(.go, source);
    defer fixture.deinit();

    const context = &fixture.context;
    var member_count: u32 = 0;

    for (0..context.front.node_count()) |index| {
        const signature = context.view(@intCast(index)).go;
        if (signature.kind() != .func_type) continue;
        if (signature.parent().?.kind() != .field) continue;

        const is_fixed = go_signatures.is_fixed(context, "ServeHTTP", signature);

        try std.testing.expectEqual(member_count == 0, is_fixed);

        member_count += 1;
    }

    try std.testing.expectEqual(2, member_count);
}

test "TIGER-1468 go methods with standard signatures take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS032",
        .count = 200,
        .language = .go,
        .path = "methods.go",
        .source_of = growing_methods,
    });
}
