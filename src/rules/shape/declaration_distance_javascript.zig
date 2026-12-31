const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const declaration_distance = @import("declaration_distance.zig");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Declared = declaration_distance.Declared;
const DistanceIndex = @import("declaration_distance_index.zig");
const JavascriptCall = scylla.javascript.Call;
const JavascriptKind = scylla.javascript.Kind;
const JavascriptSemantic = @typeInfo(@FieldType(scylla.Front.Bindings, "javascript")).pointer.child;
const JavascriptView = scylla.javascript.View;
const Site = declaration_distance.Site;
const Span = scylla.Span;
const Token = scylla.Token;
const Variable = declaration_distance.Variable;
const View = scylla.View;

const ReadPath = struct {
    count: u32,
    end: u32,
    segments: [path_segments_max]Token,
};

const SegmentPath = struct {
    count: u32,
    deeper: bool,
    segments: [path_segments_max]Token,
};

const SegmentWrite = struct {
    count: u32,
    deeper: bool,
    segments: []const Token,
    variable: Variable,
};

const commonjs_globals = [_][]const u8{
    "exports",
    "module",
    "require",
};

const date_word = "Date";
const function_scope_kinds = [_]JavascriptKind{ .class_static_block, .internal_module, .module };

const global_prefixes = [_][]const u8{
    "globalThis",
    "window",
};

const hrtime_word = "hrtime";
const import_word = "import";
const member_operators = [_][]const u8{ ".", "?." };

const module_extensions = [_][]const u8{
    ".cjs",
    ".cts",
    ".mjs",
    ".mts",
};

const now_word = "now";

const object_arg0_mutators = [_][]const u8{
    "assign",
    "defineProperties",
    "defineProperty",
    "setPrototypeOf",
};

const object_word = "Object";
const path_segments_max: u32 = 16;
const performance_word = "performance";
const process_word = "process";

const receiver_mutation_methods = [_][]const u8{
    "add",
    "append",
    "appendChild",
    "assign",
    "clear",
    "copyWithin",
    "delete",
    "fill",
    "insertBefore",
    "next",
    "pop",
    "push",
    "remove",
    "removeAttribute",
    "removeChild",
    "replaceChild",
    "reset",
    "reverse",
    "set",
    "setAttribute",
    "shift",
    "sort",
    "splice",
    "unshift",
    "write",
};

const reflect_arg0_mutators = [_][]const u8{
    "deleteProperty",
    "set",
};

const reflect_word = "Reflect";
const unwrap_depth_max: u32 = 16;

comptime {
    for (function_scope_kinds) |kind| assert(kind.is_boundary());
}

pub fn is_ambient_declaration(view: View) bool {
    assert(view.index() < view.node_count());
    assert(view.token_start() <= view.token_end());

    return switch (view) {
        .javascript => |held| held.kind() == .ambient_declaration,
        .go, .odin, .python, .rust, .zig => false,
    };
}

pub fn is_else_clause(view: View) bool {
    assert(view.index() < view.node_count());
    assert(view.token_start() <= view.token_end());

    return switch (view) {
        .javascript => |held| held.kind() == .else_clause,
        .go, .odin, .python, .rust, .zig => false,
    };
}

pub fn is_label(view: View) bool {
    assert(view.index() < view.node_count());
    assert(view.token_start() <= view.token_end());

    return switch (view) {
        .javascript => |held| held.kind() == .labeled_statement,
        .go, .odin, .python, .rust, .zig => false,
    };
}

pub fn is_statement_block(view: View) bool {
    assert(view.index() < view.node_count());
    assert(view.token_start() <= view.token_end());

    return switch (view) {
        .javascript => |held| held.kind() == .statement_block,
        .go, .odin, .python, .rust, .zig => false,
    };
}

pub fn opens_a_function_scope(view: View) bool {
    assert(view.index() < view.node_count());
    assert(view.category() == .block);

    return switch (view) {
        .javascript => |held| std.mem.findScalar(
            JavascriptKind,
            &function_scope_kinds,
            held.kind(),
        ) != null,
        .go, .odin, .python, .rust, .zig => false,
    };
}

pub fn exported_declaration(statement: View) ?View {
    assert(statement.index() < statement.node_count());
    assert(statement.token_start() <= statement.token_end());

    if (statement != .javascript) return null;
    if (statement.javascript.kind() != .export_statement) return null;

    var children = statement.children_of(.declaration);

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        assert(child.index() > statement.index());

        switch (child.javascript.kind()) {
            .lexical_declaration, .variable_declaration => return child,
            else => {},
        }
    }

    return null;
}

pub fn is_variable_statement(statement: View) bool {
    assert(statement.index() < statement.node_count());
    assert(statement == .javascript);

    const inner = exported_declaration(statement) orelse statement;

    assert(inner.index() >= statement.index());

    return inner.javascript.kind() == .variable_declaration;
}

pub fn unwrap_value(view: View) View {
    assert(view.index() < view.node_count());
    assert(view == .javascript);

    var current = view;

    for (0..unwrap_depth_max) |_| {
        const next: ?JavascriptView = switch (current.javascript.kind()) {
            .as_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current.javascript.child_first(),
            .type_assertion => current.javascript.child_at(1),
            else => null,
        };

        const child = next orelse break;

        assert(child.node > current.index());

        current = .{ .javascript = child };
    }

    assert(current.index() >= view.index());

    return current;
}

pub fn holds_a_literal(context: *const Context, declared: Declared) bool {
    assert(declared.view == .javascript);
    assert(declared.reads_start <= declared.view.span().end());

    const declaration = declared.view.as_declaration() orelse return false;
    const value = declaration.value() orelse return false;
    const end = value.span().end();
    var skipped = value.span().offset;

    assert(end <= context.source.len);

    for (value.index()..context.front.node_count()) |node| {
        const view = context.view(@intCast(node));
        const offset = view.span().offset;
        if (offset >= end) break;
        if (offset < skipped) continue;

        if (view.category() == .type) {
            skipped = view.span().end();

            continue;
        }

        switch (view.javascript.kind()) {
            .false,
            .null,
            .number_node,
            .regex_node,
            .string_node,
            .true,
            .undefined,
            => skipped = view.span().end(),
            .template_string => {
                if (view.javascript.child_first_of(.template_substitution) != null) return false;

                skipped = view.span().end();
            },
            .array,
            .as_expression,
            .binary_expression,
            .computed_property_name,
            .non_null_expression,
            .object,
            .parenthesized_expression,
            .satisfies_expression,
            .spread_element,
            .ternary_expression,
            .type_assertion,
            => {},
            .unary_expression => {
                const token = context.front_token(view.token_start());
                if (token.exact_kind(JavascriptKind) == .delete_keyword) return false;
            },
            .pair => {
                const key = view.javascript.child_first() orelse return false;
                if (is_static_pair_key(key.kind())) skipped = key.span().end();
            },
            .member_expression => {
                if (!is_enum_member(context, view)) return false;

                skipped = view.span().end();
            },
            else => return false,
        }
    }

    return true;
}

fn is_static_pair_key(kind: JavascriptKind) bool {
    assert(kind.is_node());

    const static = switch (kind) {
        .number_node,
        .private_property_identifier,
        .property_identifier,
        .string_node,
        => true,
        else => false,
    };

    if (kind == .computed_property_name) assert(!static);

    return static;
}

fn is_enum_member(context: *const Context, member: View) bool {
    assert(member == .javascript);
    assert(member.javascript.kind() == .member_expression);

    var current = member.javascript;
    var hops: u32 = 0;

    for (0..path_segments_max) |_| {
        if (current.kind() != .member_expression) break;
        if (current.child_first_of(.optional_chain) != null) return false;

        const expression = current.as_member() orelse return false;
        const property = expression.property() orelse return false;
        if (property.kind() != .property_identifier) return false;

        current = expression.object() orelse return false;
        hops += 1;
    }

    if (hops == 0) return false;
    if (current.kind() != .identifier_node) return false;

    const base_span = current.span();
    const base_text = context.span_text(base_span);
    if (!shape.names_a_type(context, base_text)) return false;
    if (declaration_distance.names_a_constant(base_text)) return false;

    return base_names_an_enum(context, base_span, hops);
}

fn base_names_an_enum(context: *const Context, base_span: Span, hops: u32) bool {
    assert(base_span.end() <= context.source.len);
    assert(hops > 0);

    const typed = context.front.language == .typescript;

    if (shape.binding_of(context, base_span)) |index| {
        const binding = context.front.bindings().at(index);

        if (binding.node < context.front.node_count()) {
            const declared = context.view(binding.node).javascript.kind();
            if (declared == .enum_declaration) return true;
            if (declared == .internal_module) return typed and hops >= 2;
        }

        if (binding.class == .import) return typed;
        return false;
    }

    return typed;
}

pub fn call_reads_a_clock(context: *const Context, call: View.Call) bool {
    assert(call.view == .javascript);
    assert(call.view.span().end() <= context.source.len);

    const kind = call.view.javascript.kind();
    const js_call = call.view.javascript.as_call() orelse return false;
    const callee = js_call.callee() orelse return false;
    const path = callee_path(context, callee) orelse return false;
    const parts = strip_global_prefix(context, &path);

    if (parts.len == 0) return false;
    if (root_is_shadowed_locally(context, path.segments[0])) return false;

    const argument_count = call_argument_count(js_call);

    if (kind == .new_expression) {
        if (argument_count != 0) return false;
        if (parts.len != 1) return false;
        return std.mem.eql(u8, context.text(parts[0]), date_word);
    }

    if (parts.len == 2) {
        const receiver = context.text(parts[0]);
        const method = context.text(parts[1]);

        if (std.mem.eql(u8, method, now_word)) {
            if (argument_count != 0) return false;
            if (std.mem.eql(u8, receiver, date_word)) return true;
            return std.mem.eql(u8, receiver, performance_word);
        }

        if (std.mem.eql(u8, receiver, process_word)) {
            if (std.mem.eql(u8, method, hrtime_word)) return argument_count <= 1;
        }

        return false;
    }

    if (parts.len == 3) {
        if (argument_count != 0) return false;
        return std.mem.eql(u8, context.text(parts[0]), process_word) and
            std.mem.eql(u8, context.text(parts[1]), hrtime_word) and
            std.mem.eql(u8, context.text(parts[2]), "bigint");
    }

    return false;
}

fn call_argument_count(call: JavascriptCall) u32 {
    assert(call.view.index() < call.view.node_count());

    var arguments = call.arguments();
    var count: u32 = 0;

    for (0..3) |_| {
        if (arguments.next() == null) break;

        count += 1;
    }

    assert(count <= 3);

    return count;
}

fn callee_path(context: *const Context, callee: JavascriptView) ?SegmentPath {
    assert(callee.index() < callee.node_count());

    const path = extract_path(context, .{ .javascript = callee }) orelse return null;
    if (path.deeper) return null;

    assert(path.count > 0);

    return path;
}

fn strip_global_prefix(context: *const Context, path: *const SegmentPath) []const Token {
    assert(path.count > 0);
    assert(path.count <= path_segments_max);

    const slice = path.segments[0..path.count];

    if (slice.len >= 2) {
        if (scan.word_in(&global_prefixes, context.text(slice[0]))) return slice[1..];
    }

    return slice;
}

fn root_is_shadowed_locally(context: *const Context, root: Token) bool {
    assert(root.end() <= context.source.len);
    assert(context.front.bindings() == .javascript);

    if (root.kind != .identifier) return false;

    const index = shape.binding_of(context, root.span()) orelse return false;
    const binding = context.front.bindings().at(index);

    return binding.class != .import;
}

pub fn call_writes_a_read(context: *const Context, declared: Declared, call: View.Call) bool {
    assert(call.view == .javascript);
    assert(declared.reads_start <= declared.view.span().end());

    const receiver = call.receiver() orelse return false;
    const named = call.name_token() orelse return false;
    const method = context.front_text(named);

    if (mutated_argument(context, call, receiver, method)) |target| {
        if (reads_segment_path(context, declared, &.{
            .count = target.count,
            .deeper = true,
            .segments = target.segments[0..target.count],
            .variable = .reference,
        })) return true;
    }

    if (!scan.word_in(&receiver_mutation_methods, method)) return false;

    const path = extract_path(context, receiver) orelse return false;

    return reads_segment_path(context, declared, &.{
        .count = path.count,
        .deeper = true,
        .segments = path.segments[0..path.count],
        .variable = .reference,
    });
}

pub fn call_writes_push(context: *const Context, index: *DistanceIndex, call: View.Call) void {
    assert(call.view == .javascript);
    assert(call.view.span().end() <= context.source.len);

    const node = call.view.index();
    const receiver = call.receiver() orelse return;
    const named = call.name_token() orelse return;
    const method = context.front_text(named);

    if (mutated_argument(context, call, receiver, method)) |target| {
        index.writes.push(context.text(target.segments[0]), node);
    }

    if (!scan.word_in(&receiver_mutation_methods, method)) return;

    const path = extract_path(context, receiver) orelse return;

    index.writes.push(context.text(path.segments[0]), node);
}

pub fn target_push(
    context: *const Context,
    index: *DistanceIndex,
    options: struct { target: View, view: View },
) void {
    assert(options.target == .javascript);
    assert(options.target.index() >= options.view.index());

    const path = extract_path(context, options.target) orelse return;

    index.writes.push(context.text(path.segments[0]), options.view.index());
}

fn mutated_argument(
    context: *const Context,
    call: View.Call,
    receiver: View,
    method: []const u8,
) ?SegmentPath {
    assert(call.view == .javascript);
    assert(method.len > 0);
    assert(receiver == .javascript);

    const receiver_path = extract_path(context, receiver) orelse return null;
    if (receiver_path.deeper) return null;

    const parts = strip_global_prefix(context, &receiver_path);
    if (parts.len != 1) return null;

    const host = context.text(parts[0]);

    const matches = (std.mem.eql(u8, host, object_word) and
        scan.word_in(&object_arg0_mutators, method)) or
        (std.mem.eql(u8, host, reflect_word) and
            scan.word_in(&reflect_arg0_mutators, method));

    if (!matches) return null;
    if (root_is_shadowed_locally(context, receiver_path.segments[0])) return null;

    var arguments = call.arguments();
    const target = arguments.next() orelse return null;

    return extract_path(context, target);
}

pub fn target_writes_a_read(
    context: *const Context,
    declared: Declared,
    target: View,
    variable: Variable,
) bool {
    assert(target == .javascript);
    assert(declared.names_end <= declared.reads_start);

    const path = extract_path(context, target) orelse return false;

    return reads_segment_path(context, declared, &.{
        .count = path.count,
        .deeper = path.deeper,
        .segments = path.segments[0..path.count],
        .variable = variable,
    });
}

fn extract_path(context: *const Context, view: View) ?SegmentPath {
    assert(view == .javascript);
    assert(view.span().end() <= context.source.len);

    var reversed: [path_segments_max]Token = undefined;
    var count: u32 = 0;
    var deeper = false;
    var current = view;

    for (0..path_segments_max * 2) |_| {
        current = unwrap_value(current);

        switch (current.javascript.kind()) {
            .member_expression => {
                const member = current.javascript.as_member() orelse return null;
                const property = member.property() orelse return null;
                const token = context.front_token(property.token_start());
                if (count >= path_segments_max) return null;

                reversed[count] = token;
                count += 1;
                current = .{ .javascript = member.object() orelse return null };
            },
            .subscript_expression => {
                deeper = true;
                count = 0;
                current = .{ .javascript = current.javascript.child_first() orelse return null };
            },
            .identifier_node,
            .shorthand_property_identifier,
            .shorthand_property_identifier_pattern,
            .super,
            .this,
            => {
                if (count >= path_segments_max) return null;

                reversed[count] = context.front_token(current.token_start());
                count += 1;

                return reverse_path(&reversed, count, deeper);
            },
            else => return null,
        }
    }

    return null;
}

fn reverse_path(reversed: *const [path_segments_max]Token, count: u32, deeper: bool) SegmentPath {
    assert(count > 0);
    assert(count <= path_segments_max);

    var segments: [path_segments_max]Token = undefined;

    for (0..count) |index| {
        segments[index] = reversed[count - 1 - index];
    }

    return .{ .count = count, .deeper = deeper, .segments = segments };
}

fn reads_segment_path(
    context: *const Context,
    declared: Declared,
    write: *const SegmentWrite,
) bool {
    assert(declared.reads_start <= declared.view.span().end());
    assert(write.count > 0);

    const tokens = declared.reads(context);

    for (tokens, 0..) |token, index| {
        if (!declaration_distance.opens_a_path(context, token)) continue;

        if (index > 0) {
            if (scan.word_in(&member_operators, context.text(tokens[index - 1]))) continue;
        }

        const position: u32 = @intCast(index);
        const read = read_segments_at(context, tokens, position);

        if (!segments_overlap(context, &.{
            .read = read.segments[0..read.count],
            .write = write.segments,
        })) continue;

        const matched = names_the_variable(
            context,
            tokens,
            position,
            write.segments[0],
            write.variable,
        );

        if (!matched) continue;
        if (!aliases_an_object(context, declared, &read, write)) return true;
    }

    return false;
}

fn read_segments_at(context: *const Context, tokens: []const Token, start: u32) ReadPath {
    assert(start < tokens.len);

    var segments: [path_segments_max]Token = undefined;
    var count: u32 = 1;
    var cursor: u32 = start + 1;

    segments[0] = tokens[start];

    for (0..tokens.len) |_| {
        var next = cursor;

        if (next < tokens.len) {
            if (tokens[next].is_punctuation(.bang)) next += 1;
        }

        if (next + 1 >= tokens.len) break;
        if (!std.mem.eql(u8, context.text(tokens[next]), ".")) break;
        if (tokens[next + 1].kind != .identifier) break;
        if (count >= path_segments_max) break;

        segments[count] = tokens[next + 1];
        count += 1;
        cursor = next + 2;
    }

    if (count > 1) {
        if (declaration_distance.is_called(context, tokens, cursor)) {
            count -= 1;
            cursor = start;
        }
    }

    assert(count > 0);
    assert(cursor <= tokens.len);

    return .{ .count = count, .end = cursor, .segments = segments };
}

fn segments_overlap(
    context: *const Context,
    options: *const struct { read: []const Token, write: []const Token },
) bool {
    assert(options.read.len > 0);
    assert(options.write.len > 0);

    const shared = @min(options.read.len, options.write.len);

    for (0..shared) |index| {
        const left = context.text(options.read[index]);
        const right = context.text(options.write[index]);
        if (!std.mem.eql(u8, left, right)) return false;
    }

    return true;
}

fn aliases_an_object(
    context: *const Context,
    declared: Declared,
    read: *const ReadPath,
    write: *const SegmentWrite,
) bool {
    assert(read.count > 0);
    assert(write.count > 0);

    if (!context.conventions.bindings_alias_objects) return false;
    if (read.end != declared.reads(context).len) return false;
    if (write.count < read.count) return false;

    if (write.count == read.count) {
        if (!write.deeper) return false;
    }

    return !declared.unpacks(context);
}

pub fn names_the_variable(
    context: *const Context,
    tokens: []const Token,
    index: u32,
    write_root: Token,
    variable: Variable,
) bool {
    assert(context.front.bindings() == .javascript);
    assert(index < tokens.len);
    assert(write_root.end() <= context.source.len);

    const token = tokens[index];

    if (token.kind != .identifier) {
        return switch (variable) {
            .any => true,
            .reference => write_root.kind != .identifier,
            .scope => false,
        };
    }

    const semantic = context.front.bindings().javascript;
    const reference = reference_at(semantic, token.span()) orelse return false;
    if (reference.namespace == .type) return false;

    const read_scope: ?u32 = switch (reference.resolution) {
        .bound => |binding| semantic.at(binding).scope,
        .builtin, .external, .maybe, .unresolved => null,
    };

    const read = read_scope orelse {
        if (variable == .scope) return false;

        if (variable == .reference) {
            if (declaration_distance.scope_of_name(context, write_root) != null) return false;
        }

        return !declaration_distance.names_a_key(context, tokens, index);
    };

    return switch (variable) {
        .any => true,
        .reference => {
            const written = declaration_distance.scope_of_name(context, write_root) orelse {
                return false;
            };

            return written == read;
        },
        .scope => |node| semantic.scope_at(read).node == node,
    };
}

fn reference_before(offset: u32, reference: JavascriptSemantic.Reference) bool {
    assert(reference.name.length <= std.math.maxInt(u32) - reference.name.offset);

    return reference.name.offset < offset;
}

pub fn names_the_declared(context: *const Context, name: Span, block: View) bool {
    assert(name.end() <= context.source.len);
    assert(block.span().end() <= context.source.len);

    const bindings = context.front.bindings();
    if (bindings != .javascript) return true;

    const reference = reference_at(bindings.javascript, name) orelse return false;

    const bound = switch (reference.resolution) {
        .bound => |bound| bound,
        .builtin, .external, .maybe, .unresolved => return true,
    };

    return bindings.scope_at(bindings.at(bound).scope).node <= block.index();
}

fn reference_at_or_before(offset: u32, reference: JavascriptSemantic.Reference) bool {
    assert(reference.name.length <= std.math.maxInt(u32) - reference.name.offset);

    return reference.name.offset <= offset;
}

fn reference_at(semantic: *const JavascriptSemantic, span: Span) ?JavascriptSemantic.Reference {
    assert(span.length <= std.math.maxInt(u32) - span.offset);

    const references = semantic.reference_slice();
    const sorted = semantic.references_sorted;

    const start = if (sorted)
        std.sort.partitionPoint(
            JavascriptSemantic.Reference,
            references,
            span.offset,
            reference_before,
        )
    else
        0;

    const stop = if (sorted)
        std.sort.partitionPoint(
            JavascriptSemantic.Reference,
            references,
            span.offset,
            reference_at_or_before,
        )
    else
        references.len;

    assert(start <= stop);
    assert(stop <= references.len);

    for (references[start..stop]) |held| {
        if (held.name.offset != span.offset) continue;
        if (held.name.length != span.length) continue;
        return held;
    }

    return null;
}

pub fn is_exposed_outside_block(
    context: *const Context,
    site: Site,
    declared: Declared,
) bool {
    assert(site.statement == .javascript);
    assert(declared.view == .javascript);

    if (site.statement.javascript.kind() == .export_statement) return true;
    if (exported_by_fact(context, declared)) return true;

    const home = declaration_distance.home_of(context, site);
    if (home.category() != .file) return false;
    if (site.index.classic_script) |held| return held;

    const classic = is_classic_script(context);

    site.index.classic_script = classic;

    return classic;
}

fn exported_by_fact(context: *const Context, declared: Declared) bool {
    assert(declared.view == .javascript);
    assert(declared.view.span().end() <= context.source.len);

    if (context.front.facts().len == 0) return false;

    const bindings = context.front.bindings();
    var names = declared.names(context);

    for (0..context.front.node_count()) |_| {
        const name = names.next() orelse return false;
        const span = context.front_token(name.position).span();
        var candidates = context.names().bindings_at(span.offset);

        for (0..bindings.count()) |_| {
            const binding = candidates.next() orelse break;
            const held = bindings.at(binding);
            if (held.name.offset != span.offset) continue;
            if (held.name.length != span.length) continue;
            if (is_exported(context, binding)) return true;
        }
    }

    return false;
}

fn is_exported(context: *const Context, binding: u32) bool {
    assert(binding < context.front.bindings().count());

    var facts = context.facts_of(binding);

    for (0..context.front.facts().len) |_| {
        const fact = facts.next() orelse return false;
        if (fact.kind.exports()) return true;
    }

    return false;
}

fn is_classic_script(context: *const Context) bool {
    assert(context.front.bindings() == .javascript);
    assert(context.front.node_count() > 0);

    for (module_extensions) |suffix| {
        if (std.mem.endsWith(u8, context.path, suffix)) return false;
    }

    for (context.front.facts()) |fact| {
        if (fact.kind != .import_dynamic) return false;
    }

    const root = context.view(0);
    var top = root.children();

    for (0..top.remaining) |_| {
        const child = top.next() orelse break;

        switch (child.javascript.kind()) {
            .export_statement, .import_alias, .import_statement => return false,
            else => {},
        }
    }

    if (has_import_meta(context)) return false;
    return !has_commonjs_reference(context);
}

fn has_import_meta(context: *const Context) bool {
    assert(context.front.node_count() > 0);

    var expressions = context.views(.expression);

    for (0..expressions.remaining) |_| {
        const view = expressions.next() orelse break;
        if (view.javascript.kind() != .meta_property) continue;

        const first = context.front_text(view.token_start());
        if (std.mem.eql(u8, first, import_word)) return true;
    }

    assert(expressions.remaining == 0);

    return false;
}

fn has_commonjs_reference(context: *const Context) bool {
    assert(context.front.bindings() == .javascript);

    const semantic = context.front.bindings().javascript;
    const references = semantic.reference_slice();

    for (references) |reference| {
        if (reference.namespace == .type) continue;
        if (reference.resolution == .bound) continue;

        const text = context.span_text(reference.name);
        if (scan.word_in(&commonjs_globals, text)) return true;
    }

    assert(references.len <= context.front.bindings().reference_count());

    return false;
}

test "TIGER-1099 typescript value named like a primitive type is not a literal" {
    const words = [_][]const u8{
        "any",
        "bigint",
        "boolean",
        "never",
        "number",
        "object",
        "string",
        "symbol",
        "unknown",
    };

    inline for (words) |word| {
        const source = "function place(" ++ word ++ ", flag, sink) {\n" ++
            "    const position = " ++ word ++ ".position;\n" ++
            "    if (flag) {\n        sink.push(position);\n    }\n    return sink;\n}\n";

        try declaration_distance.expect_one(.typescript, source, "opens on line 3;");
        try declaration_distance.expect_one(.javascript, source, "opens on line 3;");
    }

    const direct = "function place(object, sink) {\n    const held = object;\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(held);\n    return sink;\n}\n";

    const contextual = "export function place(kind: { type: string }, flag: boolean, " ++
        "sink: string[]): string[] {\n    const type = kind.type;\n    if (flag) {\n" ++
        "        sink.push(type);\n    }\n    return sink;\n}\n";

    try declaration_distance.expect_one(.typescript, direct, "declared 7 statements before");
    try declaration_distance.expect_one(.typescript, contextual, "opens on line 3;");
}

test "TIGER-1223 javascript module level, top-level blocks, and namespace exports are measured" {
    const module = "const held = read();\nwork(1);\nwork(2);\nwork(3);\nwork(4);\n" ++
        "work(5);\nwork(6);\nwork(held);\n\n{\n    const inner = read();\n    work(1);\n" ++
        "    work(2);\n    work(3);\n    work(4);\n    work(5);\n    work(6);\n" ++
        "    work(inner);\n}\n";

    try testing.expect_anchors(declaration_distance, .javascript, module, &.{
        .{ 11, 11 },
        .{ 1, 7 },
    });

    const namespace_source = "namespace Box {\n    export const shared = read();\n" ++
        "    const local = read();\n    work(1);\n    work(2);\n    work(3);\n    work(4);\n" ++
        "    work(5);\n    work(6);\n    work(shared, local);\n}\n";

    try testing.expect_anchors(declaration_distance, .typescript, namespace_source, &.{
        .{ 2, 18 },
        .{ 3, 11 },
    });

    const chained_export = "export const first = read(), second = work(first);\nwork(1);\n" ++
        "work(2);\nwork(3);\nwork(4);\nwork(5);\nwork(6);\nwork(second);\n";

    try testing.expect_anchors(declaration_distance, .javascript, chained_export, &.{.{ 1, 30 }});

    const ambient = "declare const globalValue: number;\nwork(1);\nwork(2);\nwork(3);\n" ++
        "work(4);\nwork(5);\nwork(6);\nwork(globalValue);\n";

    const class_fields = "class Box {\n    held = read();\n    one = work(1);\n" ++
        "    two = work(2);\n    three = work(3);\n    four = work(4);\n    five = work(5);\n" ++
        "    six = work(6);\n    last = work(this.held);\n}\n";

    try testing.expect_quiet(declaration_distance, .typescript, ambient);
    try testing.expect_quiet(declaration_distance, .javascript, class_fields);
}

test "TIGER-1224 exported and classic script top-level bindings are not confined" {
    const exported_scope = "export const internal = read();\nif (flag) {\n" ++
        "    work(internal);\n}\n";

    const exported_distance = "export const internal = read();\nwork(1);\nwork(2);\n" ++
        "work(3);\nwork(4);\nwork(5);\nwork(6);\nwork(internal);\n";

    const classic_scope = "const thead = addElem('thead', table);\nif (flag) {\n" ++
        "    work(thead);\n}\n";

    const classic_block = "{\n    const inner = read();\n    if (flag) {\n" ++
        "        work(inner);\n    }\n}\n";

    const classic_hoisted = "{\n    var leaked = read();\n    if (flag) {\n" ++
        "        work(leaked);\n    }\n}\n";

    const esm_scope = "import { read } from './read';\nconst held = read();\n" ++
        "if (flag) {\n    work(held);\n}\n";

    const cjs_scope = "const { read } = require('./read');\nconst held = read();\n" ++
        "if (flag) {\n    work(held);\n}\n";

    const cjs_exports = "const held = read();\nif (flag) {\n    work(held);\n}\n" ++
        "module.exports = {};\n";

    const namespace_exported = "namespace Box {\n    export const shared = read();\n" ++
        "    if (flag) {\n        work(shared);\n    }\n}\n";

    const namespace_local = "namespace Box {\n    const local = read();\n" ++
        "    if (flag) {\n        work(local);\n    }\n}\n";

    try testing.expect_quiet(declaration_distance, .typescript, exported_scope);
    try declaration_distance.expect_one(.typescript, exported_distance, "declared 7 statements");
    try testing.expect_quiet(declaration_distance, .javascript, classic_scope);
    try declaration_distance.expect_one(.javascript, classic_block, "opens on line 3;");
    try testing.expect_quiet(declaration_distance, .javascript, classic_hoisted);
    try declaration_distance.expect_one(.javascript, esm_scope, "opens on line 3;");
    try declaration_distance.expect_one(.javascript, cjs_scope, "opens on line 3;");
    try declaration_distance.expect_one(.javascript, cjs_exports, "opens on line 2;");
    try testing.expect_quiet(declaration_distance, .typescript, namespace_exported);
    try declaration_distance.expect_one(.typescript, namespace_local, "opens on line 3;");
}

test "TIGER-1225 javascript binding used only in a finally block is not confined" {
    const scope = "function run(state, work) {\n    const saved = state.depth;\n" ++
        "    try {\n        work(state);\n    } finally {\n        state.depth = saved;\n" ++
        "    }\n}\n";

    const distant = "function run(state, work) {\n    const saved = state.depth;\n" ++
        "    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n    work(6);\n" ++
        "    try {\n        work(state);\n    } finally {\n        state.depth = saved;\n" ++
        "    }\n}\n";

    try testing.expect_quiet(declaration_distance, .javascript, scope);
    try declaration_distance.expect_one(.javascript, distant, "declared 7 statements before");
}

test "TIGER-1226 javascript mutating method call writes its receiver" {
    try declaration_distance.expect_held(.javascript, &.{
        .value = "items.length",
        .write = "items.push(1);",
    });

    try declaration_distance.expect_held(.javascript, &.{
        .value = "items[0]",
        .write = "items.splice(0, 1);",
    });

    try declaration_distance.expect_held(.javascript, &.{
        .value = "state.items.size",
        .write = "state.items.add(1);",
    });

    try declaration_distance.expect_held(.javascript, &.{
        .value = "state.map.get('a')",
        .write = "state.map.set('a', 2);",
    });

    try declaration_distance.expect_held(.javascript, &.{
        .value = "state.map.has('a')",
        .write = "state.map.delete('a');",
    });

    try declaration_distance.expect_held(.javascript, &.{
        .value = "state.map.size",
        .write = "state.map.clear();",
    });

    try declaration_distance.expect_held(.javascript, &.{
        .value = "state.value",
        .write = "Object.assign(state, { value: 2 });",
    });

    try declaration_distance.expect_movable(.javascript, &.{
        .value = "items",
        .write = "items.push(1);",
    });

    try declaration_distance.expect_movable(.javascript, &.{
        .value = "state.value",
        .write = "state.items.push(1);",
    });

    try declaration_distance.expect_movable(.javascript, &.{
        .value = "state.value",
        .write = "work(state);",
    });

    try declaration_distance.expect_movable(.javascript, &.{
        .value = "items.length",
        .write = "items.slice(0);",
    });

    try declaration_distance.expect_movable(.javascript, &.{
        .value = "state.value",
        .write = "state.items(0).push(1);",
    });
}

test "TIGER-1227 javascript binding used only in a catch block is confined" {
    const confined = "function run(state, work, log) {\n    const label = state.name;\n" ++
        "    try {\n        work();\n    } catch (error) {\n        log(label, error);\n" ++
        "    }\n}\n";

    const bare_catch = "function run(state, work, log) {\n    const label = state.name;\n" ++
        "    try {\n        work();\n    } catch {\n        log(label);\n    }\n}\n";

    const written_in_try = "function run(state, work, log) {\n    const label = state.name;\n" ++
        "    try {\n        state.name = 'next';\n        work();\n    } catch (error) {\n" ++
        "        log(label, error);\n    }\n}\n";

    const mutated_in_try = "function run(items, work, log) {\n    const count = items.length;\n" ++
        "    try {\n        items.push(1);\n        work();\n    } catch (error) {\n" ++
        "        log(count, error);\n    }\n}\n";

    const catch_parameter = "function run(state, work, log) {\n    const label = state.name;\n" ++
        "    try {\n        work();\n    } catch ({ msg = label }) {\n        log(msg);\n" ++
        "    }\n}\n";

    try declaration_distance.expect_one(.javascript, confined, "opens on line 5;");
    try declaration_distance.expect_one(.javascript, bare_catch, "opens on line 5;");
    try testing.expect_quiet(declaration_distance, .javascript, written_in_try);
    try testing.expect_quiet(declaration_distance, .javascript, mutated_in_try);
    try testing.expect_quiet(declaration_distance, .javascript, catch_parameter);
}

test "TIGER-1228 javascript literals with bare keys, parens, casts, or enums are exempt" {
    const exempt = "import { Severity } from './severity';\n\nenum Mode {\n    Fast = 1,\n}\n\n" ++
        "export function run(sink: unknown[]): unknown[] {\n" ++
        "    const box = { value: 0 };\n" ++
        "    const quoted = { 'value': 0 };\n" ++
        "    const grouped = (1 + 2) * 3;\n" ++
        "    const limit = 5 as number;\n" ++
        "    const shaped = {} as Shape;\n" ++
        "    const frozen = { value: 1 } as const;\n" ++
        "    const checked = { value: 1 } satisfies Shape;\n" ++
        "    const angled = <Shape>{ value: 1 };\n" ++
        "    const mode = Mode.Fast;\n" ++
        "    const level = Severity.Warning;\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n" ++
        "    sink.push(box, quoted, grouped, limit, shaped, frozen, checked, angled);\n" ++
        "    sink.push(mode, level);\n    return sink;\n}\n";

    const shorthand = "function run(value: number, sink: unknown[]) {\n" ++
        "    const box = { value };\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(box);\n}\n";

    const computed = "function run(key: string, sink: unknown[]) {\n" ++
        "    const box = { [key]: 0 };\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(box);\n}\n";

    const parameter_type_case = "function run(State: any, sink: unknown[]) {\n" ++
        "    const value = State.count;\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(value);\n}\n";

    const class_static = "class Box { static count = 0; }\nfunction run(sink: unknown[]) {\n" ++
        "    const value = Box.count;\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(value);\n}\n";

    const mutable_object = "function run(sink: unknown[]) {\n    let box = { value: 0 };\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(box);\n}\n";

    try testing.expect_quiet(declaration_distance, .typescript, exempt);
    try declaration_distance.expect_one(.typescript, shorthand, "declared 7 statements before");
    try declaration_distance.expect_one(.typescript, computed, "declared 7 statements before");
    try declaration_distance.expect_one(.typescript, parameter_type_case, "declared 7 statements");
    try declaration_distance.expect_one(.typescript, class_static, "declared 7 statements");
    try declaration_distance.expect_one(.typescript, mutable_object, "declared 7 statements");
}

test "TIGER-1229 closure binding in initializer is not a read of an outer variable" {
    const parameter_shadow = "function run(wrap, sink, item) {\n" ++
        "    const handler = wrap(function (item) {\n        return item;\n    });\n" ++
        "    item = 2;\n    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n" ++
        "    sink.push(4);\n    sink.push(5);\n    sink.push(handler, item);\n" ++
        "    return sink;\n}\n";

    const local_shadow = "function run(wrap, sink, item) {\n" ++
        "    const handler = wrap(() => {\n        const item = 1;\n        return item;\n" ++
        "    });\n    item = 2;\n    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n" ++
        "    sink.push(4);\n    sink.push(5);\n    sink.push(handler, item);\n" ++
        "    return sink;\n}\n";

    const global_write = "function run(wrap, sink) {\n" ++
        "    const handler = wrap(function (item) {\n        return item;\n    });\n" ++
        "    item = 2;\n    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n" ++
        "    sink.push(4);\n    sink.push(5);\n    sink.push(handler);\n    return sink;\n}\n";

    const genuine_capture = "function run(wrap, sink, item) {\n" ++
        "    const handler = wrap(() => item + 1);\n" ++
        "    item = 2;\n    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n" ++
        "    sink.push(4);\n    sink.push(5);\n    sink.push(handler, item);\n" ++
        "    return sink;\n}\n";

    try declaration_distance.expect_one(
        .javascript,
        parameter_shadow,
        "declared 7 statements before",
    );

    try declaration_distance.expect_one(.javascript, local_shadow, "declared 7 statements before");
    try declaration_distance.expect_one(.javascript, global_write, "declared 7 statements before");
    try testing.expect_quiet(declaration_distance, .javascript, genuine_capture);
}

test "TIGER-1230 destructuring skips unused and exempt leading names" {
    const unused_first = "function unused(read, sink) {\n    const [skipped, kept] = read();\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(kept);\n    return sink;\n}\n";

    const titled_first = "function titled(read, sink) {\n    const { Shape, size } = read();\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(Shape, size);\n    return sink;\n}\n";

    const titled_scope = "function titled(read, flag, sink) {\n" ++
        "    const { type: Component, vnode, proxy } = read();\n" ++
        "    if (flag) {\n        sink.push(Component, vnode, proxy);\n    }\n" ++
        "    return sink;\n}\n";

    const all_titled = "function titled(read, sink) {\n    const { Shape, Kind } = read();\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(Shape, Kind);\n    return sink;\n}\n";

    const nearest_second = "function ordered(read, sink) {\n" ++
        "    const [first, second] = read();\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(second);\n    sink.push(first);\n" ++
        "    return sink;\n}\n";

    try testing.expect_anchors(declaration_distance, .javascript, unused_first, &.{.{ 2, 21 }});
    try testing.expect_anchors(declaration_distance, .javascript, titled_first, &.{.{ 2, 20 }});
    try testing.expect_anchors(declaration_distance, .javascript, titled_scope, &.{
        .{ 2, 30 },
        .{ 2, 37 },
    });
    try testing.expect_quiet(declaration_distance, .javascript, all_titled);
    try testing.expect_anchors(declaration_distance, .javascript, nearest_second, &.{.{ 2, 19 }});
}

test "TIGER-1231 binding captured by a function above it is exempt" {
    const captured = "function run(read, sink) {\n    const report = () => sink.push(held);\n" ++
        "    const held = read();\n    report();\n    sink.push(1);\n    sink.push(2);\n" ++
        "    sink.push(3);\n    sink.push(4);\n    sink.push(5);\n    sink.push(held);\n" ++
        "    return sink;\n}\n";

    const shadowed = "function run(read, sink) {\n" ++
        "    const report = (held) => sink.push(held);\n" ++
        "    const held = read();\n    report(0);\n    sink.push(1);\n    sink.push(2);\n" ++
        "    sink.push(3);\n    sink.push(4);\n    sink.push(5);\n    sink.push(held);\n" ++
        "    return sink;\n}\n";

    try testing.expect_quiet(declaration_distance, .javascript, captured);
    try declaration_distance.expect_one(.javascript, shadowed, "declared 7 statements before");
}

test "TIGER-1232 braceless else arm is not a confinement target" {
    const braceless = "function run(flag, read, sink) {\n    const held = read();\n" ++
        "    if (flag) {\n        sink.push(1);\n    } else sink.push(held);\n" ++
        "    return sink;\n}\n";

    const braced = "function run(flag, read, sink) {\n    const held = read();\n" ++
        "    if (flag) {\n        sink.push(1);\n    } else {\n        sink.push(held);\n" ++
        "    }\n    return sink;\n}\n";

    try testing.expect_quiet(declaration_distance, .javascript, braceless);
    try declaration_distance.expect_one(.javascript, braced, "opens on line 5;");
}

test "TIGER-1233 bare block holding a nested block or header use is a target" {
    const header = "function header(read, sink) {\n    const held = read();\n    {\n" ++
        "        if (held) {\n            sink.push(held);\n        }\n    }\n" ++
        "    return sink;\n}\n";

    const nested = "function nested(read, sink) {\n    const held = read();\n    {\n" ++
        "        sink.push(held);\n        {\n            sink.push(2);\n        }\n" ++
        "        sink.push(held);\n    }\n    return sink;\n}\n";

    try declaration_distance.expect_one(.javascript, header, "opens on line 3;");
    try declaration_distance.expect_one(.javascript, nested, "opens on line 3;");
}

test "TIGER-1234 deep else if chain confines bindings past the fourth else if" {
    const chain = "function run(kind, read, sink) {\n    const held = read();\n" ++
        "    if (kind === 1) {\n        sink.push(1);\n" ++
        "    } else if (kind === 2) {\n        sink.push(2);\n" ++
        "    } else if (kind === 3) {\n        sink.push(3);\n" ++
        "    } else if (kind === 4) {\n        sink.push(4);\n" ++
        "    } else if (kind === 5) {\n        sink.push(5);\n" ++
        "    } else if (kind === 6) {\n        sink.push(held);\n" ++
        "    }\n    return sink;\n}\n";

    try declaration_distance.expect_one(.javascript, chain, "opens on line 13;");
}

test "TIGER-1235 with statement is not a bare block for scope or distance" {
    const target = "function target(scope, read, sink) {\n    var held = read();\n" ++
        "    with (scope) {\n        sink.push(held);\n    }\n    return sink;\n}\n";

    const between = "function between(scope, read, sink) {\n    var held = read();\n" ++
        "    with (scope) {\n        sink.push(0);\n    }\n    sink.push(1);\n" ++
        "    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n    sink.push(held);\n" ++
        "    return sink;\n}\n";

    try testing.expect_quiet(declaration_distance, .javascript, target);
    try declaration_distance.expect_one(.javascript, between, "declared 6 statements before");
}

test "TIGER-1236 labelled block confines bindings like an unlabelled bare block" {
    const labelled = "function run(sink, flag, read) {\n    const held = read();\n" ++
        "    outer: {\n        if (flag) break outer;\n        sink.push(held);\n" ++
        "    }\n    sink.push(2);\n}\n";

    const labelled_loop = "function run(sink, items, read) {\n    const held = read();\n" ++
        "    outer: for (const item of items) {\n        sink.push(held, item);\n" ++
        "    }\n    sink.push(2);\n}\n";

    const labelled_with = "function run(sink, scope, read) {\n    var held = read();\n" ++
        "    outer: with (scope) {\n        sink.push(held);\n    }\n    sink.push(2);\n}\n";

    try declaration_distance.expect_one(.javascript, labelled, "opens on line 3;");
    try testing.expect_quiet(declaration_distance, .javascript, labelled_loop);
    try testing.expect_quiet(declaration_distance, .javascript, labelled_with);
}

test "TIGER-1237 closure wrapped in parentheses or cast is exempt" {
    const paren_arrow = "function run(sink) {\n    const handler = ((item) => item + 1);\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(handler);\n    return sink;\n}\n";

    const paren_fn = "function run(sink) {\n" ++
        "    const handler = (function (item) { return item + 1; });\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(handler);\n    return sink;\n}\n";

    const cast_arrow = "function run(sink: unknown[]) {\n" ++
        "    const handler = ((item: number) => item + 1) as unknown;\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(handler);\n    return sink;\n}\n";

    try testing.expect_quiet(declaration_distance, .javascript, paren_arrow);
    try testing.expect_quiet(declaration_distance, .javascript, paren_fn);
    try testing.expect_quiet(declaration_distance, .typescript, cast_arrow);
}

test "TIGER-1238 bindings named assert, expect, or invariant count their calls as uses" {
    const cases = [_][]const u8{
        "function run(read, sink) {\n    const assert = read('assert');\n" ++
            "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
            "    sink.push(5);\n    sink.push(6);\n    assert.ok(sink);\n    return sink;\n}\n",
        "function run(read, sink) {\n    const expect = read('expect');\n" ++
            "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
            "    sink.push(5);\n    sink.push(6);\n    expect(sink);\n    return sink;\n}\n",
        "function run(read, sink) {\n    const invariant = read('invariant');\n" ++
            "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
            "    sink.push(5);\n    sink.push(6);\n    invariant(sink);\n    return sink;\n}\n",
        "function run(read, sink) {\n    const expectNoError = read();\n" ++
            "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
            "    sink.push(5);\n    sink.push(6);\n    expectNoError(sink);\n    return sink;\n}\n",
    };

    for (cases) |source| {
        try declaration_distance.expect_one(.javascript, source, "declared 7 statements before");
    }

    const scoped = "function run(flag, read, sink) {\n    const assert = read('assert');\n" ++
        "    if (flag) {\n        assert.ok(sink);\n    }\n    return sink;\n}\n";

    const member_not_use = "function run(flag, other, read, sink) {\n" ++
        "    const assert = read('assert');\n    if (flag) {\n        assert.ok(sink);\n" ++
        "    }\n    other.assert(sink);\n}\n";

    try declaration_distance.expect_one(.javascript, scoped, "opens on line 3;");
    try declaration_distance.expect_one(.javascript, member_not_use, "opens on line 3;");
}

test "TIGER-1239 javascript clock readings are snapshots for distance and scope" {
    const tail = ";\n    work(1);\n    work(2);\n    work(3);\n    work(4);\n" ++
        "    work(5);\n    work(6);\n    sink.push(started);\n    return sink;\n}\n";

    const clocks = [_][]const u8{
        "Date.now()",
        "globalThis.Date.now()",
        "window.Date.now()",
        "performance.now()",
        "globalThis.performance.now()",
        "process.hrtime()",
        "process.hrtime(previous)",
        "process.hrtime.bigint()",
        "new Date()",
        "new Date",
        "new globalThis.Date()",
    };

    inline for (clocks) |call| {
        const distant = "function run(work, sink, previous) {\n    const started = " ++
            call ++ tail;

        try testing.expect_quiet(declaration_distance, .javascript, distant);
    }

    const scoped = "function run(flag, work, sink) {\n    const started = Date.now();\n" ++
        "    work();\n    if (flag) {\n        sink.push(Date.now() - started);\n    }\n}\n";

    const date_conversion = "function run(ms, work, sink) {\n    const created = new Date(ms);\n" ++
        "    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n    work(6);\n" ++
        "    sink.push(created);\n    return sink;\n}\n";

    const shadowed_date = "function run(Date, work, sink) {\n    const started = Date.now();\n" ++
        "    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n    work(6);\n" ++
        "    sink.push(started);\n    return sink;\n}\n";

    const imported_perf = "import { performance } from 'node:perf_hooks';\n" ++
        "function run(work, sink) {\n    const started = performance.now();\n" ++
        "    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n    work(6);\n" ++
        "    sink.push(started);\n}\n";

    try testing.expect_quiet(declaration_distance, .javascript, scoped);
    try declaration_distance.expect_one(.javascript, date_conversion, "declared 7 statements");
    try declaration_distance.expect_one(.javascript, shadowed_date, "declared 7 statements");
    try testing.expect_quiet(declaration_distance, .javascript, imported_perf);
}

test "TIGER-1240 writes through a call result or cast follow the exact target path" {
    const call_target = "export function call(state: any, sink: unknown[]): unknown[] {\n" ++
        "    const held = state.size;\n    state.items(0).value = 1;\n    sink.push(1);\n" ++
        "    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n    sink.push(5);\n" ++
        "    sink.push(held);\n    return sink;\n}\n";

    const cast_sibling = "export function cast(state: { size: number }, sink: unknown[]) {\n" ++
        "    const held = state.size;\n    (state as any).other = 1;\n    sink.push(1);\n" ++
        "    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n    sink.push(5);\n" ++
        "    sink.push(held);\n    return sink;\n}\n";

    const cast_same = "export function cast(state: { size: number }, sink: unknown[]) {\n" ++
        "    const held = state.size;\n    (state as any).size = 1;\n    sink.push(1);\n" ++
        "    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n    sink.push(5);\n" ++
        "    sink.push(held);\n    return sink;\n}\n";

    const angle_sibling = "export function cast(state: { size: number }, sink: unknown[]) {\n" ++
        "    const held = state.size;\n    (<any>state).other = 1;\n    sink.push(1);\n" ++
        "    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n    sink.push(5);\n" ++
        "    sink.push(held);\n    return sink;\n}\n";

    const non_null_sibling = "export function cast(state: { size: number } | null, " ++
        "sink: unknown[]) {\n    const held = state!.size;\n    state!.other = 1;\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(held);\n    return sink;\n}\n";

    const non_null_same = "export function cast(state: { size: number } | null, " ++
        "sink: unknown[]) {\n    const held = state!.size;\n    state!.size = 1;\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(held);\n    return sink;\n}\n";

    const inject_target = "export function run(TestBed: any, Guard: any, sink: unknown[]) {\n" ++
        "    const router = TestBed.inject(Router);\n    TestBed.inject(Guard).allow = false;\n" ++
        "    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(router);\n    return sink;\n}\n";

    try declaration_distance.expect_one(.typescript, call_target, "declared 7 statements before");
    try declaration_distance.expect_one(.typescript, cast_sibling, "declared 7 statements before");
    try testing.expect_quiet(declaration_distance, .typescript, cast_same);
    try declaration_distance.expect_one(.typescript, angle_sibling, "declared 7 statements before");
    try declaration_distance.expect_one(.typescript, non_null_sibling, "declared 7 statements");
    try testing.expect_quiet(declaration_distance, .typescript, non_null_same);
    try declaration_distance.expect_one(.typescript, inject_target, "declared 7 statements before");
}

test "TIGER-1698 only the listed receiver mutators write in javascript" {
    const head = "function run(sink) {\n    const input = document.querySelector('input');\n    ";
    const tail = "\n    sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    sink.push(input);\n}\n";

    const listener = head ++ "document.addEventListener('keydown', handle);" ++ tail;
    const removal = head ++ "document.remove();" ++ tail;

    try declaration_distance.expect_one(.javascript, listener, "statements before it is used");
    try testing.expect_quiet(declaration_distance, .javascript, removal);
}

test "TIGER-1702 a name an inner scope binds is not a use of the outer one" {
    const inner = [_][]const u8{
        "sink.push((check) => check(1));",
        "sink.push(function (check) { return check(1); });",
        "sink.push({ run(check) { return check(1); } });",
        "sink.push(({ check }) => check(1));",
        "try { sink.push(0); } catch (check) { sink.push(check); }",
        "{ let check = 2; sink.push(check); }",
        "sink.push(class { run(check) { return check(1); } });",
        "sink.push({ check: 1 });",
    };

    const head = "function run(sink, read) {\n    const check = read();\n    ";
    const pushes = "sink.push(1);\n    sink.push(2);\n    sink.push(3);\n    sink.push(4);\n" ++
        "    sink.push(5);\n    sink.push(6);\n    ";

    inline for (inner) |statement| {
        const unused = head ++ pushes ++ statement ++ "\n}\n";
        const later = head ++ statement ++ "\n    " ++ pushes ++ "sink.push(check);\n}\n";

        inline for (.{ .javascript, .typescript }) |language| {
            try testing.expect_quiet(declaration_distance, language, unused);
            try declaration_distance.expect_one(language, later, "statements before it is used");
        }
    }

    const captured = head ++ pushes ++ "sink.push(() => check(1));\n}\n";
    const shorthand = head ++ pushes ++ "sink.push({ check });\n}\n";

    try declaration_distance.expect_one(.javascript, captured, "statements before it is used");
    try declaration_distance.expect_one(.javascript, shorthand, "statements before it is used");
}

test "a dynamic import does not turn a classic javascript script into a module" {
    const classic_with_dynamic =
        \\const value = compute();
        \\async function load() {
        \\    const mod = await import('./lazy.js');
        \\    return mod;
        \\}
        \\if (ready) {
        \\    use(value);
        \\}
        \\
    ;

    const module_with_static =
        \\import { ready } from './env.js';
        \\const value = compute();
        \\if (ready) {
        \\    use(value);
        \\}
        \\
    ;

    try testing.expect_quiet(declaration_distance, .javascript, classic_with_dynamic);
    try declaration_distance.expect_one(.javascript, module_with_static, "declare it inside");
}
