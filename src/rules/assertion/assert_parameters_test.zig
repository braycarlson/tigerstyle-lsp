const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_parameters = @import("assert_parameters.zig");
const languages = @import("../../linter.zig").languages;
const testing = @import("../testing.zig");
const Language = scylla.Language;
const expect_count = assert_parameters.expect_count;

fn expect_mentions(language: Language, source: []const u8, parts: []const []const u8) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(parts.len > 0);

    var findings = try testing.analyze(assert_parameters, language, source);
    defer findings.deinit();

    if (findings.count() != parts.len) findings.print();

    try std.testing.expectEqual(parts.len, findings.count());

    for (parts, 0..) |part, index| {
        const message = findings.message(@intCast(index));

        try std.testing.expect(std.mem.find(u8, message, part) != null);
    }
}

test "TIGER-811 a qualified type resolves through the bases its class declares in the file" {
    const quiet =
        \\import enum
        \\from typing import Literal
        \\
        \\
        \\class Base:
        \\    Kind = Literal["x", "y"]
        \\    Size = int
        \\
        \\    class Status(enum.Enum):
        \\        OPEN = 1
        \\
        \\
        \\class Plain:
        \\    pass
        \\
        \\
        \\class Order(Plain, Base):
        \\    pass
        \\
        \\
        \\class Closed(Order):
        \\    Status = str
        \\
        \\
        \\class Late(Closed, Base):
        \\    pass
        \\
        \\
        \\def mark(status: Order.Status, kind: "Order.Kind") -> bool:
        \\    return bool(status) and bool(kind)
        \\
    ;

    const loud =
        \\import enum
        \\from typing import Literal
        \\
        \\
        \\class Base:
        \\    Kind = Literal["x", "y"]
        \\    Size = int
        \\
        \\    class Status(enum.Enum):
        \\        OPEN = 1
        \\
        \\
        \\class Plain:
        \\    pass
        \\
        \\
        \\class Order(Plain, Base):
        \\    pass
        \\
        \\
        \\class Closed(Order):
        \\    Status = str
        \\
        \\
        \\class Late(Closed, Base):
        \\    pass
        \\
        \\
        \\def cover(status: Closed.Status, size: Order.Size) -> bool:
        \\    return bool(status) and bool(size)
        \\
        \\
        \\def late(status: Late.Status) -> bool:
        \\    return bool(status)
        \\
    ;

    try testing.expect_quiet(assert_parameters, .python, quiet);
    try testing.expect_anchors(assert_parameters, .python, loud, &.{ .{ 29, 10 }, .{ 33, 9 } });
}

test "a python nested enum, choices, or class type alias resolves through its class path" {
    const quiet = "from enum import Enum\nfrom typing import Literal, Optional\n" ++
        "from django.db import models\n\n\n" ++
        "class Order(models.Model):\n    class Status(models.TextChoices):\n" ++
        "        OPEN = \"open\", \"Open\"\n\n    def mark(self, status: \"Order.Status\"):\n" ++
        "        return status\n\n\ndef nested(status: Order.Status):\n    return status\n\n\n" ++
        "def maybe(status: Optional[\"Order.Status\"]):\n    return status\n\n\n" ++
        "class Outer:\n    Kind = Literal[\"x\", \"y\"]\n    class Color(Enum):\n" ++
        "        RED = 1\n\n    def inside_bare(self, color: Color, kind: Kind):\n" ++
        "        return color, kind\n\n" ++
        "    def inside_dotted(self, color: \"Outer.Color\", kind: \"Outer.Kind\"):\n" ++
        "        return color, kind\n\n\n" ++
        "def outside(color: Outer.Color, kind: Outer.Kind):\n    return color, kind\n";

    const open = "class Bad:\n    class Status:\n        pass\n    Kind = int\n\n\n" ++
        "def f(status: Bad.Status, kind: Bad.Kind):\n    return status, kind\n";

    try testing.expect_quiet(assert_parameters, .python, quiet);
    try expect_mentions(.python, open, &.{"assert status, kind at entry"});
}

test "a python dict lambda is unnamed and relaxed decorators work for staticmethod and fixtures" {
    const quiet = "import pytest\n\n" ++
        "TABLE = {bytes: lambda o: o.decode()}\n\n\n" ++
        "def make():\n    return {int: lambda o: o}\n\n\n" ++
        "@(pytest.fixture)\n" ++
        "def parenthesized(request, tmp_path):\n    return request, tmp_path\n\n\n" ++
        "@(pytest.fixture(scope=\"module\"))\n" ++
        "def called_parenthesized(request):\n    return request\n";

    const reported = "import builtins\nimport pytest\n\n\n" ++
        "class C:\n    @ staticmethod\n    def spaced(self, x):\n        return self, x\n\n" ++
        "    @builtins.staticmethod\n    def qualified(self, x):\n        return self, x\n\n" ++
        "    @(staticmethod)\n    def grouped(self, x):\n        return self, x\n\n\n" ++
        "@(pytest.mark.parametrize(\"value\", [1, 2]))\n" ++
        "def test_param(value, tmp_path):\n    return value, tmp_path\n";

    try testing.expect_quiet(assert_parameters, .python, quiet);
    try expect_mentions(.python, reported, &.{
        "assert self, x at entry",
        "assert self, x at entry",
        "assert self, x at entry",
        "assert value at entry",
    });
}

test "python imports nested defs and calls that skip a parameter do not end the entry window" {
    const source = "def load(count: int, closed: bool) -> int:\n" ++
        "    from app.models import Order\n" ++
        "    def helper() -> int:\n        return 1\n" ++
        "    class Local:\n        pass\n" ++
        "    if closed:\n        return 0\n" ++
        "    assert count > 0\n" ++
        "    return Order.pick(helper(), Local, count)\n\n\n" ++
        "class Sub:\n    def __init__(self, count: int) -> None:\n" ++
        "        super().__init__()\n        assert count > 0\n" ++
        "        self.count = count\n\n\n" ++
        "def late(count: int) -> int:\n    work(count)\n    assert count > 0\n    return count\n";

    try expect_mentions(.python, source, &.{"assert count at entry"});
}

test "python multi name discards exempt each discarded parameter at entry" {
    const source = "def bare(parser, token, count):\n" ++
        "    _ = parser, token\n    assert count > 0\n    return count\n\n\n" ++
        "def tuple_form(parser, token):\n    _ = (parser, token)\n\n\n" ++
        "def list_form(parser, token):\n    _ = [parser, token]\n\n\n" ++
        "def non_ident(parser, token):\n    _ = parser + 1, token\n";

    try expect_mentions(.python, source, &.{"assert parser, token at entry"});
}

test "python stub bodies with docstrings pass or NotImplementedError are exempt" {
    const source = "def doc_ellipsis(x: int) -> None:\n    \"\"\"Doc.\"\"\"\n    ...\n\n\n" ++
        "def doc_only(x: int) -> None:\n    \"\"\"Doc.\"\"\"\n\n\n" ++
        "def pass_only(x: int) -> None:\n    pass\n\n\n" ++
        "def doc_pass(x: int) -> None:\n    \"\"\"Doc.\"\"\"\n    pass\n\n\n" ++
        "def raise_ni(x: int) -> None:\n    raise NotImplementedError\n\n\n" ++
        "def raise_ni_msg(x: int) -> None:\n    raise NotImplementedError(\"subclasses\")\n\n\n" ++
        "def raise_other(x: int) -> None:\n    raise ValueError(\"bad\")\n";

    try expect_mentions(.python, source, &.{"assert x at entry"});
}

test "python None type parameter is exempt while optional union reports" {
    const source = "def ignored(db: None) -> None:\n    work(db)\n\n\n" ++
        "def maybe(x: int | None) -> int:\n    return 0 if x is None else x\n";

    try expect_mentions(.python, source, &.{"assert x at entry"});
}

test "pytest tests fixtures and exit handlers exempt framework arguments but check parametrize" {
    const source = "import pytest\n\n\n" ++
        "def test_export(client, db):\n    assert client.get(\"/\")\n\n\n" ++
        "@pytest.fixture\ndef sample_user(db):\n    return db.create()\n\n\n" ++
        "@pytest.fixture(scope=\"module\")\ndef module_client(db):\n    return db.client()\n\n\n" ++
        "class Guard:\n    def __exit__(self, exc_type, exc_val, exc_tb):\n" ++
        "        return False\n\n    async def __aexit__(self, exc_type, exc_val, exc_tb):\n" ++
        "        return False\n\n\n" ++
        "@pytest.mark.parametrize(\"count\", [1, 2])\n" ++
        "def test_counted(client, count):\n    return client.fetch(count)\n";

    try expect_mentions(.python, source, &.{"assert count at entry"});
}

test "django TextChoices IntegerChoices and transitive python enum subclasses are closed" {
    const source = "from django.db import models\nfrom enum import Enum\n\n\n" ++
        "class State(models.TextChoices):\n    OPEN = \"open\", \"Open\"\n\n\n" ++
        "class Priority(models.IntegerChoices):\n    LOW = 1, \"Low\"\n\n\n" ++
        "class BaseEnum(Enum):\n    A = 1\n\n\n" ++
        "class ChildEnum(BaseEnum):\n    B = 2\n\n\n" ++
        "class Plain:\n    X = 1\n\n\n" ++
        "def run(state: State, prio: Priority, child: ChildEnum, plain: Plain):\n" ++
        "    return (state, prio, child, plain)\n";

    try expect_mentions(.python, source, &.{"assert plain at entry"});
}

test "python type annotation is a runtime class value and reports while zig type stays exempt" {
    const python = "def build(model: type) -> object:\n    return model()\n";
    const zig = "fn wrap(comptime T: type, count: u32) usize {\n" ++
        "    assert(count > 0);\n\n    return @sizeOf(T) + count;\n}\n";

    try expect_mentions(.python, python, &.{"assert model at entry"});
    try testing.expect_quiet(assert_parameters, .zig, zig);
}

test "unusual python parameter annotations like ellipsis empty string or leading dot do not crash" {
    const source = "def ellip(path: ...) -> int:\n    return len(path)\n\n\n" ++
        "def empty_str(path: \"\") -> int:\n    return len(path)\n\n\n" ++
        "def dot_num(path: .5) -> int:\n    return len(path)\n\n\n" ++
        "def union_ellip(path: ... | None) -> int:\n    return len(path)\n\n\n" ++
        "def dot_str(path: \".foo\") -> int:\n    return len(path)\n";

    try expect_mentions(.python, source, &.{
        "assert path at entry",
        "assert path at entry",
        "assert path at entry",
        "assert path at entry",
        "assert path at entry",
    });
}

test "TIGER-629 an empty string anywhere in a python annotation does not crash" {
    const annotations = [_][]const u8{
        "\"\" | None",
        "int | \"\"",
        "\"None\" | \"\"",
        "Optional[\"\"]",
        "Annotated[\"\", 1]",
        "Final[\"\"]",
        "ClassVar[\"\"]",
        "Union[\"\", None]",
        "\" \"",
        "\"\"[int]",
    };

    for (annotations) |annotation| {
        var buffer: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);

        try writer.print(
            "def measure(path: {s}) -> int:\n    return len(path)\n",
            .{annotation},
        );

        const source = writer.buffered();

        try expect_mentions(.python, source, &.{"assert path at entry"});
    }
}

test "python unions of closed types and literals are exempt while open unions report" {
    const quiet = "from enum import Enum\n" ++
        "from typing import Annotated, ClassVar, Final, Literal, Optional, TypeAlias, Union\n" ++
        "from typing import Literal as Lit\n\n\n" ++
        "class Kind(Enum):\n    A = 'a'\n    B = 'b'\n\n\n" ++
        "Mode = Literal['a', 'b']\n" ++
        "TypedMode: TypeAlias = Literal['x', 'y']\n" ++
        "type ShortMode = Literal[1, 2]\n\n\n" ++
        "def take_bool(flag: bool | None) -> int:\n    return 1 if flag else 0\n\n\n" ++
        "def take_opt(flag: Optional[bool], kind: Optional[Kind]) -> int:\n" ++
        "    return 1 if flag and kind else 0\n\n\n" ++
        "def take_union(flag: Union[bool, None], kind: Kind | None) -> int:\n" ++
        "    return 1 if flag and kind else 0\n\n\n" ++
        "def take_lit(\n" ++
        "    mode: Literal['a', 'b'],\n" ++
        "    opt_mode: Literal['a', 'b'] | None,\n" ++
        "    pipe_lit: Literal['a|b', 'c'],\n" ++
        "    imported: Lit['a', 'b'],\n" ++
        ") -> str:\n    return str((mode, opt_mode, pipe_lit, imported))\n\n\n" ++
        "def take_aliases(\n" ++
        "    a: Mode,\n" ++
        "    b: TypedMode | None,\n" ++
        "    c: ShortMode,\n" ++
        ") -> str:\n    return str((a, b, c))\n\n\n" ++
        "def take_quoted_and_wrapped(\n" ++
        "    a: \"bool | None\",\n" ++
        "    b: \"Literal['a', 'b']\",\n" ++
        "    c: Annotated[bool | None, 'meta'],\n" ++
        "    d: Final[bool],\n" ++
        "    e: ClassVar[Literal['on', 'off']],\n" ++
        ") -> int:\n    return 1 if (a, b, c, d, e) else 0\n";

    const reported = "from typing import Literal, Optional, Union\n\n\n" ++
        "def open_int(value: int | None) -> int:\n    return value or 0\n\n\n" ++
        "def open_str(text: str | None) -> str:\n    return text or ''\n\n\n" ++
        "def open_opt(value: Optional[int]) -> int:\n    return value or 0\n\n\n" ++
        "def mixed_lit(value: Literal['a'] | int) -> int:\n    return 1 if value else 0\n\n\n" ++
        "def mixed_bool(value: Union[bool, int]) -> int:\n    return 1 if value else 0\n\n\n" ++
        "def open_request(request: HttpRequest | None) -> int:\n    return 1 if request else 0\n";

    try testing.expect_quiet(assert_parameters, .python, quiet);
    try expect_mentions(.python, reported, &.{
        "assert value at entry",
        "assert text at entry",
        "assert value at entry",
        "assert value at entry",
        "assert value at entry",
        "assert request at entry",
    });
}

test "TIGER-475 a discard of several names holds through comments and parentheses" {
    for ([_][]const u8{
        "_ = parser, token",
        "_ = (parser, token)",
        "_ = [parser, token]",
        "_ = ((parser, token))",
        "_ = (parser), (token)",
        "_ = (\n        parser,  # unused by this visitor\n        token,\n    )",
        "_ = (  # unused\n        parser,\n        # and\n        token,\n    )",
        "_ = [\n        parser,  # unused\n        token,\n    ]",
    }) |discard| {
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);

        try writer.print(
            "def visit(parser, token, count):\n    {s}\n    assert count > 0\n",
            .{discard},
        );

        const source = writer.buffered();

        try testing.expect_quiet(assert_parameters, .python, source);
    }

    try expect_mentions(
        .python,
        "def visit(parser, token):\n    _ = parser, token + 1\n    return 1\n",
        &.{"assert parser, token at entry"},
    );
}

test "TIGER-477 an imported NoneType names the type with one value" {
    for ([_][2][]const u8{
        .{ "from types import NoneType", "NoneType" },
        .{ "from types import NoneType", "\"NoneType\"" },
        .{ "from types import NoneType", "NoneType | None" },
        .{ "from types import NoneType as Empty", "Empty" },
        .{ "import types as t", "t.NoneType" },
    }) |row| {
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);

        try writer.print(
            "{s}\n\n\ndef export(db: {s}) -> None:\n    print(db)\n",
            .{ row[0], row[1] },
        );

        const source = writer.buffered();

        try testing.expect_quiet(assert_parameters, .python, source);
    }

    try expect_mentions(
        .python,
        "from store import NoneType\n\n\ndef export(db: NoneType) -> None:\n    print(db)\n",
        &.{"assert db at entry"},
    );
}

test "TIGER-478 a pytestmark that parametrizes a test names the author's values" {
    const list = "import pytest\n\npytestmark = [\n    pytest.mark.slow,\n" ++
        "    pytest.mark.parametrize(\"count\", [1, 2]),\n]\n\n\n";
    const module = "import pytest\n\npytestmark = pytest.mark.parametrize(\"count\", [1])\n\n\n";
    const free = "def test_count(count, db):\n    print(count)\n";
    const class = "import pytest\n\n\nclass TestCount:\n" ++
        "    pytestmark = pytest.mark.parametrize(\"count\", [1])\n\n" ++
        "    def test_count(self, count, db):\n        print(count)\n\n\n" ++
        "class TestOther:\n    def test_count(self, count):\n        print(count)\n";

    try expect_mentions(.python, list ++ free, &.{"assert count at entry"});
    try expect_mentions(.python, module ++ free, &.{"assert count at entry"});
    try expect_mentions(.python, class, &.{"assert count at entry"});
}

test "TIGER-481 a keyword argument name reads no parameter" {
    try testing.expect_quiet(
        assert_parameters,
        .python,
        "def read(path, encoding):\n    assert path\n" ++
            "    open(\"data.csv\", encoding=\"utf-8\").close()\n    assert encoding\n",
    );

    try expect_mentions(
        .python,
        "def read(path, encoding):\n    assert path\n" ++
            "    open(\"data.csv\", encoding=encoding).close()\n    assert encoding\n",
        &.{"assert encoding at entry"},
    );

    try expect_mentions(
        .python,
        "def read(limit):\n    if ready():\n        first, limit = pair()\n\n" ++
            "    assert limit > 0\n",
        &.{"assert limit at entry"},
    );
}

test "TIGER-1736 pytest supplies the arguments of the tests it collects" {
    const source = "class BaseLayer:\n    def test_capability(self, capability):\n" ++
        "        return capability\n\n\n" ++
        "class TestLayer:\n    def test_layer(self, db):\n        return db\n\n\n" ++
        "def test_outer(db):\n    def test_inner(value):\n        return value\n\n" ++
        "    return test_inner(db)\n";

    for ([_]struct { []const u8, u32 }{
        .{ "tests/test_layer.py", 1 },
        .{ "src/layer_test.py", 1 },
        .{ "shop/tests.py", 1 },
        .{ "src/layer.py", 4 },
        .{ "tests/helpers.py", 2 },
    }) |row| {
        var findings = try testing.analyze_at(assert_parameters, .python, &.{
            .path = row[0],
            .source = source,
        });

        defer findings.deinit();

        try std.testing.expectEqual(row[1], findings.count());
    }
}

test "typescript reads the bound of a generic an enclosing class or function declares" {
    const source =
        \\export class Emitter<L extends (value: number) => void> {
        \\    on(listener: L, count: number) {
        \\        assert(count > 0);
        \\        listener(count);
        \\    }
        \\}
        \\export class Plain<L> {
        \\    on(kept: L, count: number) {
        \\        assert(count > 0);
        \\        return kept;
        \\    }
        \\}
        \\export function make<F extends (value: number) => void>(first: F) {
        \\    function inner(callback: F, count: number) {
        \\        assert(count > 0);
        \\        callback(count);
        \\    }
        \\    function shadowed<F>(hidden: F, count: number) {
        \\        assert(count > 0);
        \\        return hidden;
        \\    }
        \\    first(1);
        \\    return [inner, shadowed];
        \\}
        \\
    ;

    try expect_mentions(.typescript, source, &.{
        "assert kept at entry",
        "assert hidden at entry",
    });
}

test "typescript decorators and modifiers leave the pattern of a parameter in view" {
    const source =
        \\export class Held {
        \\    constructor(@Inject(TOKEN) { first, second }: { first: object; second: object }) {
        \\        this.first = first;
        \\    }
        \\    listed(@Inject(TOKEN) [head, tail]: object[]) {
        \\        return head;
        \\    }
        \\    single(@Inject(TOKEN) value: object) {
        \\        return value;
        \\    }
        \\}
        \\
    ;

    try expect_mentions(.typescript, source, &.{
        "assert first, second at entry",
        "assert head, tail at entry",
        "assert value at entry",
    });
}

test "typescript members of an enum the file declares are closed" {
    const source =
        \\enum Kind { Low, High }
        \\namespace inner { export enum Level { Up, Down } }
        \\type Some = Kind.Low | "none";
        \\export function member(kind: Kind.Low | Kind.High) { return kind; }
        \\export function aliased(some: Some) { return some; }
        \\export function nested(level: inner.Level.Up) { return level; }
        \\export function foreign(other: Other.Low) { return other; }
        \\export function missing(absent: inner.Missing) { return absent; }
        \\
    ;

    try expect_mentions(.typescript, source, &.{
        "assert other at entry",
        "assert absent at entry",
    });
}

test "node assert methods count under each name an import gives them" {
    const source =
        \\import assert, { strictEqual, strictEqual as same, ok } from "node:assert";
        \\import * as checks from "node:assert";
        \\export function named(count, limit) { strictEqual(count, limit); return count; }
        \\export function renamed(count, limit) { same(count, limit); return count; }
        \\export function spaced(count, limit) { checks.strictEqual(count, limit); return count; }
        \\export function held(count) { checks.ok(count > 0); return count; }
        \\export function noted(count, limit) { ok(count, String(limit)); return count; }
        \\export function other(count) { unknown.ok(count > 0); return count; }
        \\
    ;

    try expect_mentions(.javascript, source, &.{
        "assert limit at entry",
        "assert count at entry",
    });
}

test "a class or an interface that extends Function names a function type" {
    const source =
        \\class Runner extends Function { label = ""; }
        \\class Sub extends Runner {}
        \\class Holder extends Array<() => void> {}
        \\interface Handler extends Function {}
        \\interface Plain extends Object {}
        \\export function direct(runner: Runner, name: string) { assert(name); return runner; }
        \\export function derived(sub: Sub, name: string) { assert(name); return sub; }
        \\export function handled(handler: Handler, name: string) { assert(name); return handler; }
        \\export function listed(holder: Holder, name: string) { assert(name); return holder; }
        \\export function plain(object: Plain, name: string) { assert(name); return object; }
        \\
    ;

    try expect_mentions(.typescript, source, &.{
        "assert holder at entry",
        "assert object at entry",
    });
}

test "zig closed std enums sets system handles and tagged union tags are exempt" {
    const quiet = "const std = @import(\"std\");\n" ++
        "const Io = std.Io;\n" ++
        "const log = std.log;\n" ++
        "const math = std.math;\n" ++
        "const meta = std.meta;\n" ++
        "const process = std.process;\n" ++
        "const Tag = std.meta.Tag;\n\n" ++
        "const Kind = enum { alpha, beta };\n" ++
        "const Data = union(enum) {\n    number: u32,\n    text: []const u8,\n};\n" ++
        "const Explicit = union(Kind) {\n    alpha: u32,\n    beta: bool,\n};\n" ++
        "const DataTag = std.meta.Tag(Data);\n" ++
        "const Flags = std.EnumSet(Kind);\n\n" ++
        "fn take_tag(tag: std.meta.Tag(Data)) void {\n    work(tag);\n}\n\n" ++
        "fn take_alias_tag(tag: DataTag) void {\n    work(tag);\n}\n\n" ++
        "fn take_meta_tag(tag: meta.Tag(Data)) void {\n    work(tag);\n}\n\n" ++
        "fn take_direct_tag(tag: Tag(Explicit)) void {\n    work(tag);\n}\n\n" ++
        "fn take_set(flags: std.EnumSet(Kind), aliased: Flags) void {\n" ++
        "    work(flags);\n    work(aliased);\n}\n\n" ++
        "fn take_std_closed(\n" ++
        "    level: std.log.Level,\n" ++
        "    short_level: log.Level,\n" ++
        "    signedness: std." ++ "builtin.Signedness,\n" ++
        "    endian: std." ++ "builtin.Endian,\n" ++
        "    optimize: std." ++ "builtin.OptimizeMode,\n" ++
        "    order: std.math.Order,\n" ++
        "    short_order: math.Order,\n" ++
        "    op: std.math.CompareOperator,\n" ++
        "    dir: std.Io.Dir,\n" ++
        "    short_dir: Io.Dir,\n" ++
        "    environ: std.process.Environ,\n" ++
        "    short_environ: process.Environ,\n" ++
        "    limit: std.Io.Limit,\n" ++
        "    short_limit: Io.Limit,\n" ++
        "    maybe_limit: ?std.Io.Limit,\n" ++
        ") void {\n" ++
        "    work(level, short_level, signedness, endian, optimize);\n" ++
        "    work(order, short_order, op, dir, short_dir);\n" ++
        "    work(environ, short_environ, limit, short_limit, maybe_limit);\n}\n";

    const reported = "const std = @import(\"std\");\n\n" ++
        "const Kind = enum(u8) { alpha, beta };\n" ++
        "const Plain = struct { count: u32 };\n" ++
        "const Bare = union { number: u32, float: f32 };\n" ++
        "const KindTag = std.meta.Tag(Kind);\n\n" ++
        "fn enum_tag(tag: std.meta.Tag(Kind)) void {\n    work(tag);\n}\n\n" ++
        "fn enum_tag_alias(tag: KindTag) void {\n    work(tag);\n}\n\n" ++
        "fn struct_tag(tag: std.meta.Tag(Plain)) void {\n    work(tag);\n}\n\n" ++
        "fn bare_union_tag(tag: std.meta.Tag(Bare)) void {\n    work(tag);\n}\n\n" ++
        "fn forced_limit(limit: ?std.Io.Limit) std.Io.Limit {\n" ++
        "    return limit.?;\n}\n";

    try testing.expect_quiet(assert_parameters, .zig, quiet);
    try expect_mentions(.zig, reported, &.{
        "assert tag at entry",
        "assert tag at entry",
        "assert tag at entry",
        "assert tag at entry",
        "assert limit at entry",
    });
}

test "total zig stdlib calls writer methods hasher update and log tuples accept every value" {
    const quiet = "const std = @import(\"std\");\n" ++
        "const log = std.log.scoped(.app);\n" ++
        "const math = std.math;\n" ++
        "const mem = std.mem;\n\n" ++
        "const Kind = enum(u8) { a, b };\n" ++
        "const Opts = struct { count: u32 };\n\n" ++
        "fn clamped(x: u32) u32 {\n    return std.math.clamp(x, 1, 5);\n}\n\n" ++
        "fn casted(x: u32) ?u16 {\n    return std.math.cast(u16, x);\n}\n\n" ++
        "fn lossy(x: u32) u16 {\n    return math.lossyCast(u16, x);\n}\n\n" ++
        "fn scalar_search(bytes: []const u8, start: usize, needle: u8) ?usize {\n" ++
        "    return std.mem.findScalarPos(u8, bytes, start, needle);\n}\n\n" ++
        "fn scalar_count(bytes: []const u8, needle: u8) usize {\n" ++
        "    return mem.countScalar(u8, bytes, needle);\n}\n\n" ++
        "fn path_parts(path: []const u8) []const u8 {\n" ++
        "    const ext = std.Io.Dir.path.extension(path);\n" ++
        "    if (ext.len > 0) return ext;\n\n" ++
        "    return std.Io.Dir.path.basename(path);\n}\n\n" ++
        "fn enum_parse(raw: u8) ?Kind {\n    return std.enums.fromInt(Kind, raw);\n}\n\n" ++
        "fn hash_bytes(seed: u64, bytes: []const u8) u64 {\n" ++
        "    var hasher = std.hash.Wyhash.init(seed);\n" ++
        "    hasher.update(bytes);\n\n" ++
        "    return hasher.final();\n}\n\n" ++
        "fn utf8_and_digit(bytes: []const u8, byte: u8) !bool {\n" ++
        "    _ = try std.fmt.charToDigit(byte, 16);\n\n" ++
        "    return std.unicode.utf8ValidateSlice(bytes);\n}\n\n" ++
        "fn write_values(writer: *std.Io.Writer, byte: u8, value: u32) !void {\n" ++
        "    try writer.writeByte(byte);\n" ++
        "    try writer.writeInt(u32, value, .little);\n}\n\n" ++
        "fn write_inferred(byte: u8, value: u32) !void {\n" ++
        "    var buf: [8]u8 = undefined;\n" ++
        "    var w = std.Io.Writer.fixed(&buf);\n" ++
        "    try w.writeByte(byte);\n" ++
        "    try w.writeInt(u32, value, .little);\n}\n\n" ++
        "fn log_values(x: u32, text: []const u8, opts: Opts) void {\n" ++
        "    std.log.info(\"x={d} s={s}\", .{ x, text });\n" ++
        "    log.debug(\"n={d}\", .{opts.count});\n}\n";

    const reported = "const std = @import(\"std\");\n" ++
        "const assert = std.debug.assert;\n\n" ++
        "const Guarded = struct {\n" ++
        "    fn update(self: *Guarded, bytes: []const u8) void {\n" ++
        "        assert(bytes.len > 0);\n        _ = self;\n    }\n};\n\n" ++
        "fn log_expr(x: u32) void {\n" ++
        "    std.log.info(\"x={d}\", .{x + 1});\n}\n\n" ++
        "fn write_expr(writer: *std.Io.Writer, value: u32) !void {\n" ++
        "    try writer.writeInt(u32, value + 1, .little);\n}\n\n" ++
        "fn local_update(g: *Guarded, bytes: []const u8) void {\n" ++
        "    g.update(bytes);\n}\n";

    try testing.expect_quiet(assert_parameters, .zig, quiet);
    try expect_mentions(.zig, reported, &.{
        "assert x at entry",
        "assert value at entry",
        "assert bytes at entry",
    });
}

test "zig early return branch and short circuit guards prove variable slice accesses" {
    const quiet = "const Holder = struct {\n    text: []const u8,\n\n" ++
        "    fn byte_at(self: *const Holder, at: u32) u8 {\n" ++
        "        if (at >= self.text.len) return 0;\n\n" ++
        "        return self.text[at];\n    }\n};\n\n" ++
        "fn ge_return(text: []const u8, at: u32) u8 {\n" ++
        "    if (at >= text.len) return 0;\n\n" ++
        "    return text[at];\n}\n\n" ++
        "fn le_swapped_return(text: []const u8, at: u32) u8 {\n" ++
        "    if (text.len <= at) return 0;\n\n" ++
        "    return text[at];\n}\n\n" ++
        "fn lt_branch(text: []const u8, at: u32) u8 {\n" ++
        "    if (at < text.len) return text[at];\n\n" ++
        "    return 0;\n}\n\n" ++
        "fn gt_swapped_branch(text: []const u8, at: u32) u8 {\n" ++
        "    if (text.len > at) {\n        return text[at];\n    }\n\n" ++
        "    return 0;\n}\n\n" ++
        "fn short_circuit(text: []const u8, at: u32) bool {\n" ++
        "    return at < text.len and text[at] == 3;\n}\n\n" ++
        "fn short_circuit_swapped(text: []const u8, at: u32) bool {\n" ++
        "    return text.len > at and text[at] == 3;\n}\n\n" ++
        "fn tail_gt_return(text: []const u8, at: u32) []const u8 {\n" ++
        "    if (at > text.len) return text;\n\n" ++
        "    return text[at..];\n}\n\n" ++
        "fn tail_lt_swapped_return(text: []const u8, at: u32) []const u8 {\n" ++
        "    if (text.len < at) return text;\n\n" ++
        "    return text[at..];\n}\n\n" ++
        "fn prefix_gt_return(text: []const u8, at: u32) []const u8 {\n" ++
        "    if (at > text.len) return text;\n\n" ++
        "    return text[0..at];\n}\n\n" ++
        "fn tail_le_branch(text: []const u8, at: u32) []const u8 {\n" ++
        "    if (at <= text.len) return text[at..];\n\n" ++
        "    return text;\n}\n\n" ++
        "fn expr_if(text: []const u8, at: u32) u8 {\n" ++
        "    return if (at < text.len) text[at] else 0;\n}\n";

    const reported = "fn unguarded(text: []const u8, at: u32) u8 {\n" ++
        "    return text[at];\n}\n\n" ++
        "fn gt_not_strict(text: []const u8, at: u32) u8 {\n" ++
        "    if (at > text.len) return 0;\n\n" ++
        "    return text[at];\n}\n\n" ++
        "fn lt_swapped_not_strict(text: []const u8, at: u32) u8 {\n" ++
        "    if (text.len < at) return 0;\n\n" ++
        "    return text[at];\n}\n\n" ++
        "fn le_and_not_strict(text: []const u8, at: u32) bool {\n" ++
        "    return at <= text.len and text[at] == 3;\n}\n\n" ++
        "fn or_not_and(text: []const u8, at: u32) bool {\n" ++
        "    return at < text.len or text[at] == 3;\n}\n\n" ++
        "fn wrong_order_and(text: []const u8, at: u32) bool {\n" ++
        "    return text[at] == 3 and at < text.len;\n}\n\n" ++
        "fn wrong_else_branch(text: []const u8, at: u32) u8 {\n" ++
        "    if (at < text.len) return 0 else return text[at];\n}\n\n" ++
        "fn eq_not_bound(text: []const u8, at: u32) u8 {\n" ++
        "    if (at == text.len) return 0;\n\n" ++
        "    return text[at];\n}\n";

    try testing.expect_quiet(assert_parameters, .zig, quiet);
    try expect_mentions(.zig, reported, &.{
        "assert text, at at entry",
        "assert text, at at entry",
        "assert text, at at entry",
        "assert text, at at entry",
        "assert text, at at entry",
        "assert text, at at entry",
        "assert text, at at entry",
        "assert text, at at entry",
    });
}

test "a TypeScript type name is read from the innermost scope that declares it" {
    const filler = comptime blk: {
        @setEvalBranchQuota(100_000);

        var text: []const u8 = "";

        for (0..130) |index| {
            text = text ++ std.fmt.comptimePrint("enum Y{d} {{ A }}\n", .{index});
        }

        break :blk text;
    };

    const source = "type Listener = () => void;\ntype Mode = \"a\" | \"b\";\n" ++
        "enum Kind { A, B }\n" ++
        "namespace Held { export type Inner = () => void; export enum State { A } }\n" ++
        "export function outer(run: Listener, mode: Mode, kind: Kind.A, count: number) {}\n" ++
        "export function qualified(inner: Held.Inner, state: Held.State, count: number) {}\n" ++
        "export function unbound(inner: Inner, state: State) {}\n" ++
        "namespace Held { export function again(inner: Inner, state: State, size: number) {} }\n" ++
        "export function shadows() {\n    type Listener = number;\n    type Mode = number;\n" ++
        "    class Kind { value = 1; }\n" ++
        "    function nested(listener: Listener, mode: Mode, kind: Kind) {}\n" ++
        "    return nested;\n}\n" ++
        "export function bounded<Mode extends Listener>(mode: Mode, total: number) {}\n";

    const expected = [_][]const u8{
        "assert count at entry",
        "assert count at entry",
        "assert inner, state at entry",
        "assert size at entry",
        "assert listener, mode, kind at entry",
        "assert total at entry",
    };

    try expect_mentions(.typescript, source, &expected);
    try expect_mentions(.typescript, filler ++ source, &expected);
}

test "TIGER-1904 a private python type resolves on the class that declares it" {
    const quiet =
        \\from __future__ import annotations
        \\
        \\import enum
        \\
        \\
        \\class Held:
        \\    __Flag = bool
        \\
        \\    class __Mode(enum.Enum):
        \\        ON = 1
        \\
        \\    def run(self, flag: Held.__Flag, mode: Held.__Mode, count: int):
        \\        assert count > 0
        \\        return count
        \\
    ;

    const inherited =
        \\from __future__ import annotations
        \\
        \\
        \\class Base:
        \\    Flag = bool
        \\    __Flag = bool
        \\
        \\
        \\class Child(Base):
        \\    def run(self, flag: Child.Flag, held: Child.__Flag, count: int):
        \\        assert count > 0
        \\        return count
        \\
    ;

    try testing.expect_quiet(assert_parameters, .python, quiet);
    try expect_mentions(.python, inherited, &.{"assert held at entry"});
}
