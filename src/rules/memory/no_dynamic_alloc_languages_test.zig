const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_dynamic_alloc = @import("no_dynamic_alloc.zig");
const testing = @import("../testing.zig");
const Language = scylla.Language;

const Case = struct {
    anchors: []const [2]u32,
    language: Language,
    source: []const u8,
};

fn expect_cases(cases: []const Case) !void {
    assert(cases.len > 0);

    for (cases) |case| {
        assert(case.source.len > 0);

        errdefer std.debug.print("{s}\n", .{case.source});

        try testing.expect_anchors(no_dynamic_alloc, case.language, case.source, case.anchors);
    }
}

test "a member of a string literal decides what the plus adds" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    let t = n; t += "abc".length; return t;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".charCodeAt(i);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc"[i].length;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".includes(s);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".indexOf(s);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".lastIndexOf(s);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".length;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".localeCompare(s);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".codePointAt(i);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".search(s);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + tag`abc`;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + `abc`.length;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 18 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    let t = n; t += "abc".charAt(i); return t;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".at(-1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".charAt(i).valueOf();
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".charAt(i);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".red;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc"[i];
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc"?.charAt(i);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + ("abc").charAt(i);
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 2, 16 }, .{ 2, 14 } },
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "a b".split(" ")[i];
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + `abc`.charAt(i);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".toString();
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return n + "abc".valueOf();
            \\}
            ,
        },
    });
}

test "a helper handed over as a callback runs after initialization" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export class Base {
            \\    constructor(model) {
            \\        this.items = [];
            \\        model.on("change", this.update);
            \\    }
            \\
            \\    update(value) {
            \\        this.count = value;
            \\    }
            \\}
            \\import { Far } from "./far";
            \\export class Derived extends Far {
            \\    constructor(model) {
            \\        super(model);
            \\        this.update(1);
            \\    }
            \\
            \\    update(value) {
            \\        this.items.push([value, 2]);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export class Base {
            \\    constructor(model) {
            \\        this.items = [];
            \\        this.update(2);
            \\    }
            \\
            \\    update(value) {
            \\        this.count = value;
            \\    }
            \\}
            \\export class Derived extends Base {
            \\    constructor(model) {
            \\        super(model);
            \\        this.update(1);
            \\    }
            \\
            \\    update(value) {
            \\        this.items.push([value, 2]);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export class Base {
            \\    constructor(model) {
            \\        this.items = [];
            \\        model.on("change", this.other);
            \\    }
            \\
            \\    update(value) {
            \\        this.count = value;
            \\    }
            \\}
            \\export class Derived extends Base {
            \\    constructor(model) {
            \\        super(model);
            \\        this.update(1);
            \\    }
            \\
            \\    update(value) {
            \\        this.items.push([value, 2]);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\class Base:
            \\    def __init__(self, bus):
            \\        self.items = []
            \\        bus.subscribe(self.update)
            \\
            \\    def update(self, value):
            \\        self.count = value
            \\
            \\class Extra:
            \\    pass
            \\
            \\class Derived(Extra):
            \\    def __init__(self, bus):
            \\        super().__init__(bus)
            \\        self.update(1)
            \\
            \\    def update(self, value):
            \\        self.items.append([value, 2])
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export class Base {
            \\    constructor(model) {
            \\        this.items = [];
            \\        model.on("change", this.update);
            \\    }
            \\
            \\    update(value) {
            \\        this.count = value;
            \\    }
            \\}
            \\export class Other { constructor() { this.count = 0; } }
            \\export class Derived extends Other {
            \\    constructor(model) {
            \\        super(model);
            \\        this.update(1);
            \\    }
            \\
            \\    update(value) {
            \\        this.items.push([value, 2]);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 18, 9 }, .{ 18, 25 } },
            .language = .javascript,
            .source =
            \\export class Base {
            \\    constructor(model) {
            \\        this.items = [];
            \\        model.on("change", this.update.bind(this));
            \\    }
            \\
            \\    update(value) {
            \\        this.count = value;
            \\    }
            \\}
            \\export class Derived extends Base {
            \\    constructor(model) {
            \\        super(model);
            \\        this.update(1);
            \\    }
            \\
            \\    update(value) {
            \\        this.items.push([value, 2]);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 18, 9 }, .{ 18, 25 } },
            .language = .javascript,
            .source =
            \\export class Base {
            \\    constructor(model) {
            \\        this.items = [];
            \\        model.on("change", () => this.update(1));
            \\    }
            \\
            \\    update(value) {
            \\        this.count = value;
            \\    }
            \\}
            \\export class Derived extends Base {
            \\    constructor(model) {
            \\        super(model);
            \\        this.update(1);
            \\    }
            \\
            \\    update(value) {
            \\        this.items.push([value, 2]);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 18, 9 }, .{ 18, 25 } },
            .language = .javascript,
            .source =
            \\export class Base {
            \\    constructor(model) {
            \\        this.items = [];
            \\        model.on("change", this.update);
            \\    }
            \\
            \\    update(value) {
            \\        this.count = value;
            \\    }
            \\}
            \\export const Late = class Derived extends Base {
            \\    constructor(model) {
            \\        super(model);
            \\        this.update(1);
            \\    }
            \\
            \\    update(value) {
            \\        this.items.push([value, 2]);
            \\    }
            \\};
            ,
        },
        .{
            .anchors = &.{ .{ 18, 9 }, .{ 18, 25 } },
            .language = .typescript,
            .source =
            \\interface Model { on(listener: (value: number) => void): void; }
            \\export abstract class Base<T> {
            \\    items: T[] = [];
            \\
            \\    constructor(model: Model) {
            \\        model.on(this.update);
            \\    }
            \\
            \\    protected abstract update(value: number): void;
            \\}
            \\export class Derived extends Base<number[]> {
            \\    constructor(model: Model) {
            \\        super(model);
            \\        this.update(1);
            \\    }
            \\
            \\    protected override update(value: number): void {
            \\        this.items.push([value, 2]);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 18, 9 }, .{ 18, 25 } },
            .language = .javascript,
            .source =
            \\export class Base {
            \\    constructor(model) {
            \\        this.items = [];
            \\        model.on("change", this.update);
            \\    }
            \\
            \\    update(value) {
            \\        this.count = value;
            \\    }
            \\}
            \\export class Derived extends Base {
            \\    constructor(model) {
            \\        super(model);
            \\        this.update(1);
            \\    }
            \\
            \\    update(value) {
            \\        this.items.push([value, 2]);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 15, 9 }, .{ 15, 27 } },
            .language = .python,
            .source =
            \\class Base:
            \\    def __init__(self, bus):
            \\        self.items = []
            \\        bus.subscribe(self.update)
            \\
            \\    def update(self, value):
            \\        self.count = value
            \\
            \\class Derived(Base):
            \\    def __init__(self, bus):
            \\        super().__init__(bus)
            \\        self.update(1)
            \\
            \\    def update(self, value):
            \\        self.items.append([value, 2])
            ,
        },
        .{
            .anchors = &.{ .{ 21, 9 }, .{ 21, 27 } },
            .language = .python,
            .source =
            \\class Base:
            \\    def __init__(self, bus):
            \\        self.items = []
            \\        bus.subscribe(self.update)
            \\
            \\    def update(self, value):
            \\        self.count = value
            \\
            \\class Extra:
            \\    pass
            \\
            \\class Mid(Base):
            \\    pass
            \\
            \\class Derived(Extra, Mid):
            \\    def __init__(self, bus):
            \\        super().__init__(bus)
            \\        self.update(1)
            \\
            \\    def update(self, value):
            \\        self.items.append([value, 2])
            ,
        },
        .{
            .anchors = &.{ .{ 19, 9 }, .{ 19, 25 } },
            .language = .javascript,
            .source =
            \\export class Base {
            \\    constructor(model) {
            \\        this.items = [];
            \\        model.on("change", this.update);
            \\    }
            \\
            \\    update(value) {
            \\        this.count = value;
            \\    }
            \\}
            \\export class Mid extends Base {}
            \\export class Derived extends Mid {
            \\    constructor(model) {
            \\        super(model);
            \\        this.update(1);
            \\    }
            \\
            \\    update(value) {
            \\        this.items.push([value, 2]);
            \\    }
            \\}
            ,
        },
    });
}

test "the message of the panic builtin stays quiet and one of a shadow reports" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "fmt"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    panic(fmt.Sprintf("logged %d", len(name)))
            \\    return 1
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "fmt"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    if len(name) > 3 {
            \\        panic(fmt.Errorf("bad %s", name))
            \\    }
            \\    return 1
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "fmt"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    if len(name) > 3 {
            \\        panic := func(s string) { _ = s }
            \\        panic("fixed")
            \\    }
            \\    panic(fmt.Sprintf("logged %d", len(name)))
            \\    return 1
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 12, 11 }},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "fmt"
            \\)
            \\
            \\func panic(s string) {
            \\    _ = s
            \\}
            \\
            \\func run(name string, data []byte) int {
            \\    panic(fmt.Sprintf("logged %d", len(name)))
            \\    return 1
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 9, 11 }},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "fmt"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    panic := func(s string) { _ = s }
            \\    panic(fmt.Sprintf("logged %d", len(name)))
            \\    return 1
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 6, 11 }},
            .language = .go,
            .source =
            \\package main
            \\
            \\import "fmt"
            \\
            \\func run(panic func(string), n int) {
            \\    panic(fmt.Sprintf("logged %d", n))
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run(func(s string) {}, i)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 10, 11 }},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "fmt"
            \\)
            \\
            \\var panic = func(s string) {}
            \\
            \\func run(name string, data []byte) int {
            \\    panic(fmt.Sprintf("logged %d", len(name)))
            \\    return 1
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
    });
}

test "a transform that returns a new string reports in each language" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "strconv"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    n, _ := strconv.Atoi(name)
            \\    return n
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "bytes"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    return len(bytes.TrimSpace(data))
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "strings"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    return len(strings.TrimPrefix(name, "a"))
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "strings"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    return len(strings.TrimSpace(name))
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 8, 16 }},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "bytes"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    return len(bytes.ReplaceAll(data, data, data))
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 8, 16 }},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "bytes"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    return len(bytes.ToUpper(data))
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 8, 16 }},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "strconv"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    return len(strconv.Quote(name))
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 8, 16 }},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "strconv"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    return len(strconv.QuoteToASCII(name))
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 8, 16 }},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "strings"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    return len(strings.Title(name))
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 8, 16 }},
            .language = .go,
            .source =
            \\package main
            \\
            \\import (
            \\    "strings"
            \\)
            \\
            \\func run(name string, data []byte) int {
            \\    return len(strings.ToValidUTF8(name, "?"))
            \\}
            \\
            \\func main() {
            \\    for i := 0; i < 3; i++ {
            \\        run("a", nil)
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return s.charCodeAt(i);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return Codes.fromCharCode(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return s.normalize(1, 2);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return s.toWellFormed(1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 12 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return String.fromCharCode(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 12 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return String.fromCodePoint(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return s.normalize();
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 12 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return s.toWellFormed();
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\import re
            \\
            \\def run(name, data, table, value):
            \\    return hex(value)
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\import re
            \\
            \\def run(name, data, table, value):
            \\    return value.hex
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\import re
            \\
            \\def run(name, data, table, value):
            \\    return value.partition()
            ,
        },
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\import re
            \\
            \\def run(name, data, table, value):
            \\    return value.translate()
            ,
        },
        .{
            .anchors = &.{.{ 4, 12 }},
            .language = .python,
            .source =
            \\import re
            \\
            \\def run(name, data, table, value):
            \\    return name.format_map(table)
            ,
        },
        .{
            .anchors = &.{.{ 4, 12 }},
            .language = .python,
            .source =
            \\import re
            \\
            \\def run(name, data, table, value):
            \\    return data.hex()
            ,
        },
        .{
            .anchors = &.{.{ 4, 12 }},
            .language = .python,
            .source =
            \\import re
            \\
            \\def run(name, data, table, value):
            \\    return data.hex(":", 2)
            ,
        },
        .{
            .anchors = &.{.{ 4, 12 }},
            .language = .python,
            .source =
            \\import re
            \\
            \\def run(name, data, table, value):
            \\    return name.partition(",")
            ,
        },
        .{
            .anchors = &.{.{ 4, 12 }},
            .language = .python,
            .source =
            \\import re
            \\
            \\def run(name, data, table, value):
            \\    return name.rpartition(",")
            ,
        },
        .{
            .anchors = &.{.{ 4, 12 }},
            .language = .python,
            .source =
            \\import re
            \\
            \\def run(name, data, table, value):
            \\    return name.translate(table)
            ,
        },
        .{
            .anchors = &.{},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(name: u8) -> usize {
            \\    name.to_ascii_lowercase() as usize
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(_n: u8) -> usize {
            \\    b'A'.to_ascii_lowercase() as usize
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(name: char) -> usize {
            \\    name.to_ascii_lowercase() as usize
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(_n: u8) -> usize {
            \\    'A'.to_ascii_lowercase() as usize
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(name: &str) -> usize {
            \\    name.eq_ignore_ascii_case("a") as usize
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(held: &Held) -> usize {
            \\    held.byte.to_ascii_lowercase() as usize
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 5 }},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(held: &Held) -> usize {
            \\    held.name.to_ascii_lowercase().len()
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 5 }},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(_n: u8) -> usize {
            \\    "Abc".to_ascii_lowercase().len()
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 33 }},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(n: u8) -> usize {
            \\    let name: String = make(n); name.to_ascii_lowercase().len()
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 5 }},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(name: &String) -> usize {
            \\    name.to_ascii_uppercase().len()
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 5 }},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(name: &str) -> usize {
            \\    name.to_ascii_lowercase().len()
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 5 }},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(name: String) -> usize {
            \\    name.to_ascii_uppercase().len()
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 5 }},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(name: &str) -> usize {
            \\    name.trim().to_ascii_lowercase().len()
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 7, 5 }},
            .language = .rust,
            .source =
            \\pub struct Held {
            \\    name: String,
            \\    byte: u8,
            \\}
            \\
            \\pub fn run(name: &str) -> usize {
            \\    name.to_ascii_uppercase().len()
            \\}
            \\
            \\pub fn main() {
            \\    for step in 0..3 {
            \\        run(step);
            \\    }
            \\}
            ,
        },
    });
}

test "a Float16Array allocates like the other typed arrays" {
    try expect_cases(&.{
        .{
            .anchors = &.{.{ 2, 12 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return new Float16Array(n);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 12 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return new globalThis.Float16Array(n);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 12 }},
            .language = .javascript,
            .source =
            \\export function run(s, i, n, code) {
            \\    return new Uint8Array(n);
            \\}
            ,
        },
    });
}

test "a normalize call reports only when its receiver is shown to be a string" {
    try expect_cases(&.{
        .{
            .anchors = &.{.{ 2, 12 }},
            .language = .javascript,
            .source =
            \\function run(name) {
            \\    return name.normalize("NFC");
            \\}
            \\function main() {
            \\    while (true) run("a");
            \\}
            \\main();
            ,
        },
        .{
            .anchors = &.{ .{ 2, 12 }, .{ 2, 12 } },
            .language = .javascript,
            .source =
            \\function run(name) {
            \\    return name.trim().normalize();
            \\}
            \\function main() {
            \\    while (true) run("a");
            \\}
            \\main();
            ,
        },
        .{
            .anchors = &.{ .{ 2, 12 }, .{ 2, 12 } },
            .language = .javascript,
            .source =
            \\function run(name) {
            \\    return String(name).normalize();
            \\}
            \\function main() {
            \\    while (true) run("a");
            \\}
            \\main();
            ,
        },
        .{
            .anchors = &.{.{ 2, 12 }},
            .language = .typescript,
            .source =
            \\function run(name: string) {
            \\    return name.normalize();
            \\}
            \\function main() {
            \\    while (true) run("a");
            \\}
            \\main();
            ,
        },
        .{
            .anchors = &.{ .{ 2, 12 }, .{ 2, 18 } },
            .language = .javascript,
            .source =
            \\function run(name) {
            \\    return (name + "x").normalize();
            \\}
            \\function main() {
            \\    while (true) run("a");
            \\}
            \\main();
            ,
        },
        .{
            .anchors = &.{ .{ 2, 12 }, .{ 2, 12 } },
            .language = .javascript,
            .source =
            \\function run(name) {
            \\    return `${name}`.normalize();
            \\}
            \\function main() {
            \\    while (true) run("a");
            \\}
            \\main();
            ,
        },
        .{
            .anchors = &.{.{ 2, 12 }},
            .language = .javascript,
            .source =
            \\function run(name) {
            \\    return name.toString().normalize();
            \\}
            \\function main() {
            \\    while (true) run("a");
            \\}
            \\main();
            ,
        },
        .{
            .anchors = &.{ .{ 2, 18 }, .{ 3, 12 } },
            .language = .javascript,
            .source =
            \\function run(name) {
            \\    const held = name.trim();
            \\    return held.normalize();
            \\}
            \\function main() {
            \\    while (true) run("a");
            \\}
            \\main();
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const axis = make();
            \\function run(normal, path, other) {
            \\    normal.normalize();
            \\    normal.clone().normalize();
            \\    return path.normalize(other) + axis.normalize();
            \\}
            \\function main() {
            \\    while (true) run(make(), make(), make());
            \\}
            \\main();
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\function run(name: Vector) {
            \\    return name.normalize();
            \\}
            \\function main() {
            \\    while (true) run(make());
            \\}
            \\main();
            ,
        },
    });
}

test "a constructor read for its signature wakes no subclass constructor" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .python,
            .source =
            \\import inspect
            \\
            \\
            \\class Base:
            \\    def __init__(self):
            \\        self.items = ()
            \\
            \\    def identity(self):
            \\        return inspect.signature(self.__init__)
            \\
            \\
            \\class Derived(Base):
            \\    def __init__(self, *cases):
            \\        super().__init__()
            \\        self.cases = list(cases)
            ,
        },
    });
}
