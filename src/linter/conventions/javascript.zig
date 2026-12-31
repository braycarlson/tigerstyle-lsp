const std = @import("std");
const Conventions = @import("../conventions.zig");

pub const conventions: Conventions = .{
    .allocation_functions = &allocation_functions,
    .allocation_methods = &allocation_methods,
    .arrows_open_lambdas = true,
    .bindings_alias_objects = true,
    .boolean_type_names = &.{"boolean"},
    .brace_literal_markers = &.{""},
    .call_value_methods = &value_methods,
    .call_value_names = &value_names,
    .call_void_names = &void_names,
    .callback_markers = &.{ "=>", "Function", "function(" },
    .collections_allocate = true,
    .comment_directives = &.{
        "eslint",
        "exported",
        "global",
        "globals",
        "jshint",
        "prettier",
        "ts-",
    },
    .comment_doc_markers = &.{"*"},
    .constants_bind_objects = true,
    .container_self_names = &.{"this"},
    .container_words = &.{"class"},
    .decorators_hand_over = true,
    .dictated_names = &.{ "afterEach", "beforeEach" },
    .dynamic_execution_names = &.{ "Function", "eval" },
    .dynamic_execution_paths = &dynamic_execution_paths,
    .dynamic_execution_string_names = &.{ "setInterval", "setTimeout" },
    .empty_braces_spell_options = true,
    .empty_option_suffixes = &.{"{}"},
    .fields_unbound = true,
    .global_host_names = &.{ "global", "globalThis", "window" },
    .members_unbound = true,
    .mutation_methods = &mutation_methods,
    .nested_functions_can_be_closures = true,
    .nesting_words = &.{ "catch", "finally" },
    .optional_markers = &.{ "null", "undefined" },
    .parameter_skip_names = &.{"this"},
    .recovery_event_names = &.{ "onerror", "uncaughtException", "unhandledRejection" },
    .returns_are_spelled = false,
    .returns_nothing_words = &.{"undefined"},
    .scope_evaluators = &.{"eval"},
    .statements_need_a_function = true,
    .strings_build_prefixes = &.{"`"},
    .strings_concatenate_allocate = true,
    .suppression_markers = &suppression_markers,
    .suspension_words = &.{ "await", "yield" },
    .title_case_names_types = true,
    .value_argument_functions = &.{ "reduce", "reduceRight" },
    .value_pair_functions = &.{"set"},
};

pub const typescript: Conventions = typescript: {
    var derived = conventions;

    derived.container_words = &.{ "class", "interface" };
    derived.title_case_names_types = true;

    break :typescript derived;
};

const allocation_functions = [_][]const u8{
    "Array",
    "Array.from",
    "Array.of",
    "ArrayBuffer",
    "BigInt64Array",
    "BigUint64Array",
    "Float16Array",
    "Float32Array",
    "Float64Array",
    "Int16Array",
    "Int32Array",
    "Int8Array",
    "JSON.parse",
    "Map",
    "Object",
    "Object.assign",
    "Object.create",
    "Set",
    "Uint16Array",
    "Uint32Array",
    "Uint8Array",
    "Uint8ClampedArray",
    "WeakMap",
    "WeakSet",
};

const allocation_methods = [_][]const u8{ "concat", "filter", "map", "push", "slice" };

const dynamic_execution_paths = [_][]const u8{
    "globalThis.Function",
    "globalThis.eval",
    "self.Function",
    "self.eval",
    "vm.Script",
    "vm.compileFunction",
    "vm.runInContext",
    "vm.runInNewContext",
    "vm.runInThisContext",
    "window.Function",
    "window.eval",
};

const mutation_methods = [_][]const u8{
    "add",
    "addEventListener",
    "append",
    "appendChild",
    "appendFile",
    "appendFileSync",
    "assign",
    "clear",
    "compareExchange",
    "copyWithin",
    "defineProperties",
    "defineProperty",
    "delete",
    "deleteProperty",
    "exchange",
    "fill",
    "freeze",
    "getRandomValues",
    "insertAdjacentElement",
    "insertAdjacentHTML",
    "insertAdjacentText",
    "insertBefore",
    "mkdir",
    "mkdirSync",
    "next",
    "notify",
    "pop",
    "prepend",
    "preventExtensions",
    "push",
    "randomFill",
    "randomFillSync",
    "remove",
    "removeAttribute",
    "removeChild",
    "removeEventListener",
    "removeItem",
    "replaceChild",
    "replaceChildren",
    "replaceWith",
    "reverse",
    "rm",
    "rmSync",
    "rmdir",
    "rmdirSync",
    "seal",
    "set",
    "setAttribute",
    "setItem",
    "setPrototypeOf",
    "shift",
    "sort",
    "splice",
    "store",
    "toggleAttribute",
    "unlink",
    "unlinkSync",
    "unshift",
    "write",
    "writeFile",
    "writeFileSync",
    "writeSync",
};

const suppression_markers = [_][]const u8{
    "biome-ignore",
    "eslint-disable",
    "ts-expect-error",
    "ts-ignore",
    "ts-nocheck",
    "tslint:disable",
};

const value_methods = [_][]const u8{
    "at",
    "charAt",
    "charCodeAt",
    "codePointAt",
    "concat",
    "delete",
    "endsWith",
    "every",
    "filter",
    "find",
    "findIndex",
    "findLast",
    "findLastIndex",
    "flat",
    "flatMap",
    "has",
    "includes",
    "indexOf",
    "join",
    "lastIndexOf",
    "map",
    "match",
    "matchAll",
    "normalize",
    "padEnd",
    "padStart",
    "pop",
    "reduce",
    "reduceRight",
    "repeat",
    "replace",
    "replaceAll",
    "search",
    "shift",
    "slice",
    "some",
    "split",
    "startsWith",
    "substring",
    "toLowerCase",
    "toReversed",
    "toSorted",
    "toSpliced",
    "toString",
    "toUpperCase",
    "trim",
    "trimEnd",
    "trimStart",
    "with",
};

const value_names = [_][]const u8{
    "Array.from",
    "Array.isArray",
    "Array.of",
    "Date.UTC",
    "Date.now",
    "Date.parse",
    "JSON.parse",
    "JSON.stringify",
    "Math.abs",
    "Math.acos",
    "Math.acosh",
    "Math.asin",
    "Math.asinh",
    "Math.atan",
    "Math.atan2",
    "Math.atanh",
    "Math.cbrt",
    "Math.ceil",
    "Math.clz32",
    "Math.cos",
    "Math.cosh",
    "Math.exp",
    "Math.expm1",
    "Math.f16round",
    "Math.floor",
    "Math.fround",
    "Math.hypot",
    "Math.imul",
    "Math.log",
    "Math.log10",
    "Math.log1p",
    "Math.log2",
    "Math.max",
    "Math.min",
    "Math.pow",
    "Math.random",
    "Math.round",
    "Math.sign",
    "Math.sin",
    "Math.sinh",
    "Math.sqrt",
    "Math.tan",
    "Math.tanh",
    "Math.trunc",
    "Number",
    "Number.isFinite",
    "Number.isInteger",
    "Number.isNaN",
    "Number.isSafeInteger",
    "Number.parseFloat",
    "Number.parseInt",
    "Object.entries",
    "Object.fromEntries",
    "Object.keys",
    "Object.values",
    "String",
    "fetch",
    "isFinite",
    "isNaN",
    "parseFloat",
    "parseInt",
    "structuredClone",
};

const void_names = [_][]const u8{
    "console.debug",
    "console.error",
    "console.info",
    "console.log",
    "console.trace",
    "console.warn",
    "process.exit",
    "queueMicrotask",
    "setImmediate",
    "setInterval",
    "setTimeout",
};

test "the conventions carry every field the lexer sets" {
    try std.testing.expect(conventions.carries(.allocation_functions));
    try std.testing.expect(conventions.carries(.bindings_alias_objects));
    try std.testing.expect(conventions.carries(.call_value_methods));
    try std.testing.expect(conventions.carries(.call_void_names));
    try std.testing.expect(conventions.carries(.callback_markers));
    try std.testing.expect(conventions.carries(.collections_allocate));
    try std.testing.expect(conventions.carries(.comment_directives));
    try std.testing.expect(conventions.carries(.comment_doc_markers));
    try std.testing.expect(conventions.carries(.container_self_names));
    try std.testing.expect(conventions.carries(.container_words));
    try std.testing.expect(conventions.carries(.decorators_hand_over));
    try std.testing.expect(conventions.carries(.dynamic_execution_names));
    try std.testing.expect(conventions.carries(.empty_braces_spell_options));
    try std.testing.expect(conventions.carries(.mutation_methods));
    try std.testing.expect(conventions.carries(.nested_functions_can_be_closures));
    try std.testing.expect(conventions.carries(.nesting_words));
    try std.testing.expect(conventions.carries(.optional_markers));
    try std.testing.expect(conventions.carries(.parameter_skip_names));
    try std.testing.expect(conventions.carries(.returns_are_spelled));
    try std.testing.expect(conventions.carries(.returns_nothing_words));
    try std.testing.expect(conventions.carries(.statements_need_a_function));
    try std.testing.expect(conventions.carries(.suppression_markers));
}

test "the typescript conventions carry every field the lexer sets" {
    try std.testing.expect(typescript.carries(.title_case_names_types));
    try std.testing.expectEqual(conventions.returns_are_spelled, typescript.returns_are_spelled);

    try std.testing.expectEqualDeep(
        conventions.returns_nothing_words,
        typescript.returns_nothing_words,
    );
}
