const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const check_return_value = @import("check_return_value.zig");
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

        try testing.expect_anchors(check_return_value, case.language, case.source, case.anchors);
    }
}

test "a call discarded by a named function, an arrow, or an assignment reports alike" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const api = { remove: function (k) { return k; } };
            \\function f(el) {
            \\    remove(el);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\jQuery.remove = function (k) { return k; };
            \\function f(el) {
            \\    remove(el);
            \\    el.remove();
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const api = { remove(k) { return k; } };
            \\function f(el) {
            \\    el.remove(1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\const compute = (k) => k + 1;
            \\function f(el) {
            \\    compute(el);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 5 }},
            .language = .javascript,
            .source =
            \\let compute;
            \\compute = function (k) { return k + 1; };
            \\function f(el) {
            \\    compute(el);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\function compute(k) { return k + 1; }
            \\function f(el) {
            \\    compute(el);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\const compute = function inner(k) { return k + 1; };
            \\function f(el) {
            \\    compute(el);
            \\}
            ,
        },
    });
}

test "a call result reads a free function of its name only from the block that holds it" {
    try expect_cases(&.{
        .{
            .anchors = &.{.{ 8, 13 }},
            .language = .javascript,
            .source =
            \\(function () {
            \\    function remove(elem) {
            \\        return elem;
            \\    }
            \\    jQuery.event = { remove: function (elem) { elem.x = 1; } };
            \\    function parse(make, scripts) {
            \\        if (scripts) {
            \\            make(scripts).remove();
            \\        }
            \\    }
            \\    parse(1, 2);
            \\})();
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\function outer(list) {
            \\    const dispose = () => list.pop();
            \\    list.push(dispose);
            \\}
            \\function other(refs) {
            \\    refs.get(1).dispose();
            \\}
            ,
        },
    });
}

test "an assertion module names its functions through each import form" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const assert = require("chai").assert;
            \\function f(a) {
            \\    assert.match(a, /x/);
            \\    assert.include(a, 1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\import assert from "node:assert";
            \\function f(a) {
            \\    assert.match(a, /x/);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const { assert } = require("chai");
            \\function f(a) {
            \\    assert.match(a, /x/);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const { expect } = require("chai");
            \\function f(a) {
            \\    expect(a).to.match(/x/);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\import { strict as check } from "node:assert";
            \\function f(a) {
            \\    check.match(a, /x/);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\import * as check from "assert";
            \\function f(a) {
            \\    check.match(a, /x/);
            \\    check.strict.match(a, /x/);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\import check from "node:assert/strict";
            \\function f(a) {
            \\    check.match(a, /x/);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const check = require("assert");
            \\function f(a) {
            \\    check.match(a, /x/);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const check = require("assert").strict;
            \\function f(a) {
            \\    check.match(a, /x/);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 3, 5 }},
            .language = .javascript,
            .source =
            \\function f() {
            \\    const assert = "abc";
            \\    assert.match(/x/);
            \\}
            ,
        },
        .{
            .anchors = &.{ .{ 3, 5 }, .{ 4, 5 } },
            .language = .javascript,
            .source =
            \\import route from "./router.js";
            \\function f() {
            \\    "a".concat("b");
            \\    route.trim();
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 5 }},
            .language = .javascript,
            .source =
            \\function f(a) {
            \\    a.match(/x/);
            \\}
            ,
        },
    });
}

test "a declared return type is read through aliases and generic aliases" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\type Nothing = void;
            \\declare function done(a: number): Nothing;
            \\function f() {
            \\    done(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\type A = void;
            \\type B = A;
            \\declare function done(a: number): B;
            \\function f() {
            \\    done(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\type Maybe<T> = T | undefined;
            \\declare function done(a: number): Maybe<void>;
            \\function f() {
            \\    done(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\type Later = Promise<void>;
            \\declare function done(a: number): Later;
            \\async function f() {
            \\    await done(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\type Later<T> = Promise<T>;
            \\declare function done(a: number): Later<void>;
            \\async function f() {
            \\    await done(1);
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\type Nothing = void | undefined;
            \\declare function done(a: number): Nothing;
            \\function f() {
            \\    done(1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 5, 5 }},
            .language = .typescript,
            .source =
            \\type A = B | number;
            \\type B = A;
            \\declare function sum(a: number): A;
            \\function f() {
            \\    sum(1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 5 }},
            .language = .typescript,
            .source =
            \\type Maybe<T> = T | undefined;
            \\declare function sum(a: number): Maybe<number>;
            \\function f() {
            \\    sum(1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 5 }},
            .language = .typescript,
            .source =
            \\interface Total { a: number }
            \\declare function sum(a: number): Total;
            \\function f() {
            \\    sum(1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 5 }},
            .language = .typescript,
            .source =
            \\import type { Other } from "./o";
            \\declare function sum(a: number): Other;
            \\function f() {
            \\    sum(1);
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 4, 5 }},
            .language = .typescript,
            .source =
            \\type Total = number;
            \\declare function sum(a: number): Total;
            \\function f() {
            \\    sum(1);
            \\}
            ,
        },
    });
}
