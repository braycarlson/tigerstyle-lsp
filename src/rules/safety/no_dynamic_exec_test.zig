const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_dynamic_exec = @import("no_dynamic_exec.zig");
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

        try testing.expect_anchors(no_dynamic_exec, case.language, case.source, case.anchors);
    }
}

test "TIGER-1271 a vm module reached through promise callbacks and Promise.all reports" {
    try expect_cases(&.{
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const vm = await import("node:vm").then((m) => m.default);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const [vm] = await Promise.all([import("node:vm")]);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const [, vm] = await Promise.all([import("node:fs"), import("node:vm")]);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const [fs, { default: vm }] = await Promise.all([load(), import("node:vm")]);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const [fs, { runInThisContext }] = await Promise.all([load(), import("node:vm")]);
            \\    runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const m = await import("node:vm");
            \\    m.default.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const vm = await import("node:vm").then((m) => { return m.default; });
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const vm = await import("node:vm").then(function (m) { return m; });
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const { runInThisContext } = await import("node:vm").then((m) => m);
            \\    runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const run = await import("node:vm").then((m) => m.runInThisContext);
            \\    run(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const run =
            \\        await import("node:vm").then(({ runInThisContext }) => runInThisContext);
            \\    run(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 12 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    (await import("node:vm").then((m) => m.default)).runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const vm = await import("node:vm").catch(() => null);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const vm = await import("node:vm").then((m) => m).then((m) => m.default);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 1, 49 }},
            .language = .javascript,
            .source =
            \\Promise.all([import("node:vm")]).then(([vm]) => vm.runInThisContext(code));
            ,
        },
        .{
            .anchors = &.{.{ 4, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const mod = await import("node:module").then((m) => m.default);
            \\    const nodeRequire = mod.createRequire(import.meta.url);
            \\    nodeRequire("vm").runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const { default: { runInThisContext } } = await import("node:vm");
            \\    runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 5 }},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    let vm;
            \\    vm = await import("node:vm").then((m) => m.default);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const vm = await import("node:fs").then((m) => m.default);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const [vm] = await Promise.all([import("node:fs"), import("node:vm")]);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const [...vm] = await Promise.all([import("node:vm")]);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const Promise = { all: (x) => x };
            \\    const [vm] = await Promise.all([import("node:vm")]);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const vm = await import("node:vm").then((m) => fake(m));
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const vm = await import("node:vm").then((m) => { log(m); });
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const { ...vm } = await import("node:fs");
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const [vm] = await Promise.all([...list, import("node:vm")]);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\async function load(code, s) {
            \\    const vm = await import("node:vm").then((m) => m.constants);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
    });
}

test "TIGER-1293 exported aliases and shorthand properties report the eval they hold" {
    try expect_cases(&.{
        .{
            .anchors = &.{.{ 2, 5 }},
            .language = .javascript,
            .source =
            \\export const F = Function;
            \\new F(s);
            ,
        },
        .{
            .anchors = &.{.{ 2, 5 }},
            .language = .javascript,
            .source =
            \\export let F = Function;
            \\new F(s);
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\const F = Function;
            \\export { F };
            \\new F(s);
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .javascript,
            .source =
            \\export const g = globalThis;
            \\g.eval(s);
            ,
        },
        .{
            .anchors = &.{.{ 1, 18 }},
            .language = .javascript,
            .source =
            \\export const e = eval;
            ,
        },
        .{
            .anchors = &.{.{ 1, 13 }},
            .language = .javascript,
            .source =
            \\const o = { eval };
            ,
        },
        .{
            .anchors = &.{.{ 1, 20 }},
            .language = .javascript,
            .source =
            \\export const a = { eval, other: 1 };
            ,
        },
        .{
            .anchors = &.{.{ 2, 14 }},
            .language = .javascript,
            .source =
            \\function f() {
            \\    return { eval };
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .javascript,
            .source =
            \\const w = globalThis;
            \\w.window.eval(s);
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const o = { eval() { return 1; } };
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const { eval: ev } = config;
            \\ev(s);
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\function eval2() {}
            \\export const e = { eval2 };
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\function g(o) {
            \\    ({ log } = o);
            \\    return { log };
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\function eval(s) {
            \\    return s;
            \\}
            \\eval(s);
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\setTimeout(a + b + c);
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const { eval } = config;
            \\eval(s);
            \\const o = { eval };
            ,
        },
    });
}

test "TIGER-1294 a string anywhere in a chain of additions is evaluated" {
    try expect_cases(&.{
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .javascript,
            .source =
            \\setTimeout("x" + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a + a +
            \\a + a + a + a );
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .javascript,
            .source =
            \\setTimeout(a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a +
            \\(a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a +
            \\(a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a +
            \\(a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + (a + ("x") ) )
            \\) ) ) ) ) ) )) ) ) ) ) ) ) ) ) )) ) ) ) ) ) ) ) ) )) ) ) ) ) ) ) ) ) )) ) ) ) )
            \\) ) ) ) )) ) ) ) ) ) ) ) ) ));
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .javascript,
            .source =
            \\setTimeout( ( ( ( ( ( ( ( ( (( ( ( ( ( ( ( ( ( (( ( ( ( ( ( ( ( ( (( ( ( ( ( ( (
            \\( ( (( ( ( ( ( ( ( ( ( (( ( ( ( ( ( ( ( ( (("x" + a) + a) + a) + a) + a) + a) +
            \\a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) +
            \\a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) +
            \\a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) + a) +
            \\a) + a) + a) + a) + a) + a));
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .javascript,
            .source =
            \\setTimeout(a + `b${c}`);
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .typescript,
            .source =
            \\setTimeout(("x" as string) + a);
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .typescript,
            .source =
            \\setTimeout((<string>"x") + a);
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\setTimeout(a + b + c);
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\setTimeout(a - "x");
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\setTimeout(f("x") + g("y"));
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\setTimeout(a ? "x" : b);
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\setTimeout(a as "x");
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\setTimeout((<"x">a) + b);
            ,
        },
    });
}

test "TIGER-1786 an ambient declaration shadows no builtin or host" {
    try expect_cases(&.{
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .typescript,
            .source =
            \\declare function eval(code: string): unknown;
            \\eval(s);
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .typescript,
            .source =
            \\declare let Function: FunctionConstructor;
            \\Function(s);
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .typescript,
            .source =
            \\declare function setTimeout(code: string): number;
            \\setTimeout("run(" + s + ")");
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .typescript,
            .source =
            \\declare const window: any;
            \\window.eval(s);
            ,
        },
        .{
            .anchors = &.{.{ 4, 1 }},
            .language = .typescript,
            .source =
            \\declare global {
            \\    function eval(code: string): unknown;
            \\}
            \\eval(s);
            \\export {};
            ,
        },
        .{
            .anchors = &.{.{ 2, 11 }},
            .language = .typescript,
            .source =
            \\declare const window: any;
            \\lines.map(window.eval);
            ,
        },
        .{
            .anchors = &.{.{ 2, 11 }},
            .language = .typescript,
            .source =
            \\declare function eval(code: string): unknown;
            \\lines.map(eval);
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .typescript,
            .source =
            \\declare const require: any;
            \\require(name);
            ,
        },
        .{
            .anchors = &.{.{ 1, 13 }},
            .language = .typescript,
            .source =
            \\const o = { eval };
            ,
        },
        .{
            .anchors = &.{.{ 3, 1 }},
            .language = .typescript,
            .source =
            \\declare const globalThis: any;
            \\const g = globalThis;
            \\g.eval(s);
            ,
        },
        .{
            .anchors = &.{.{ 4, 5 }},
            .language = .typescript,
            .source =
            \\async function load(code, s) {
            \\    declare var Promise: any;
            \\    const [vm] = await Promise.all([import("node:vm")]);
            \\    vm.runInThisContext(code);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\declare const vm: any;
            \\vm.log(code);
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\declare const vm: Machine;
            \\vm.runInContext(code);
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\declare function eval(code: string): unknown;
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\declare function setTimeout(code: string): unknown;
            \\function run(setTimeout: (x: string) => void) {
            \\    setTimeout("s");
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const window = make();
            \\window.eval(s);
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\declare const window: any;
            \\setTimeout(run);
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\declare class compile {}
            \\new compile();
            ,
        },
    });
}
