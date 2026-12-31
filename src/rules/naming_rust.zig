const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const support = @import("support.zig");
const Context = @import("context.zig");
const NameChains = @import("name_chains.zig");
const RustResolver = @import("rust_resolver.zig");
const RustView = scylla.rust.View;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

pub const Patterns = struct {
    resolver: RustResolver,

    pub fn is_a_use(patterns: *Patterns, binding: u32) bool {
        assert(patterns.resolver.context.front.language == .rust);
        assert(binding < patterns.resolver.context.front.bindings().count());

        return switch (patterns.named_by(binding)) {
            .item, .unknown => true,
            .nothing => false,
        };
    }

    pub fn of(context: *const Context) Patterns {
        assert(context.source.len <= std.math.maxInt(u32));

        return .{ .resolver = .{ .context = context } };
    }

    pub fn uses_of(patterns: *Patterns, item: u32) ?Uses {
        const context = patterns.resolver.context;
        const bindings = context.front.bindings();

        assert(context.front.language == .rust);
        assert(item < bindings.count());

        const held = bindings.at(item);
        if (!is_an_item(held.class)) return null;
        if (is_constant_parameter(context.view(held.node).declaring_of())) return null;

        const name = context.span_text(held.name);

        return .{
            .candidates = context.names().bindings_named(name),
            .extent = context.view(bindings.scope_at(held.scope).node).span(),
            .name = name,
            .patterns = patterns,
            .scope = held.scope,
        };
    }

    fn named_by(patterns: *Patterns, binding: u32) Named {
        const context = patterns.resolver.context;
        const bindings = context.front.bindings();

        assert(binding < bindings.count());

        const held = bindings.at(binding);

        assert(held.name.length > 0);

        if (!is_a_pattern(held.class)) return .nothing;

        const name = context.span_text(held.name);
        if (!context.names().may_match_an_item(name)) return .nothing;

        const pattern = lone_pattern_of(&patterns.resolver, binding) orelse return .nothing;
        const start = context.lexer_index_at(held.name.offset) orelse return .nothing;

        patterns.resolver.prepare_globs();

        return switch (patterns.resolver.item_named_at(start, name)) {
            .declared => |item| .{ .item = item },
            .foreign => |path| if (may_match_an_import(&path, pattern, name))
                .unknown
            else
                .nothing,
            .items, .module => .nothing,
            .member => |member| if (patterns.resolver.variant_named(&member)) |variant|
                .{ .item = variant }
            else
                .nothing,
            .value => |item| if (is_matchable(&patterns.resolver, item))
                .{ .item = item }
            else
                .nothing,
        };
    }
};

pub const Uses = struct {
    candidates: NameChains.Candidates,
    extent: Span,
    name: []const u8,
    patterns: *Patterns,
    scope: u32,

    pub fn next(uses: *Uses) ?u32 {
        const context = uses.patterns.resolver.context;
        const bindings = context.front.bindings();

        assert(uses.scope < bindings.scope_count());

        for (0..bindings.count()) |_| {
            const index = uses.candidates.next() orelse return null;
            const candidate = bindings.at(index);
            if (!is_a_pattern(candidate.class)) continue;
            if (!uses.extent.contains(candidate.name.offset)) continue;
            if (!std.mem.eql(u8, context.span_text(candidate.name), uses.name)) continue;

            switch (uses.patterns.named_by(index)) {
                .item => |item| if (bindings.at(item).scope == uses.scope) return index,
                .nothing, .unknown => {},
            }
        }

        return null;
    }
};

const Named = union(enum) { item: u32, nothing, unknown };
const Place = struct { context: *const Context, first: u32, offset: u32 };
const pattern_levels_max: u32 = 64;
const raw_prefix = "r#";

const reserved_words = [_][]const u8{
    "abstract",
    "as",
    "async",
    "await",
    "become",
    "box",
    "break",
    "const",
    "continue",
    "crate",
    "do",
    "dyn",
    "else",
    "enum",
    "extern",
    "false",
    "final",
    "fn",
    "for",
    "gen",
    "if",
    "impl",
    "in",
    "let",
    "loop",
    "macro",
    "match",
    "mod",
    "move",
    "mut",
    "override",
    "priv",
    "pub",
    "ref",
    "return",
    "self",
    "static",
    "struct",
    "super",
    "trait",
    "true",
    "try",
    "type",
    "typeof",
    "unsafe",
    "unsized",
    "use",
    "virtual",
    "where",
    "while",
    "yield",
};

const symbol_attribute = "no_mangle";

pub fn bare(name: []const u8) []const u8 {
    assert(name.len > 0);

    return if (is_raw(name)) name[raw_prefix.len..] else name;
}

pub fn is_a_foreign_item(node: RustView) bool {
    assert(node.index() < node.tree.count());

    return switch (node.kind()) {
        .foreign_item_fn, .foreign_item_static, .foreign_item_type => true,
        .signature => if (node.parent()) |holder| holder.kind() == .foreign_item_fn else false,
        else => false,
    };
}

pub fn is_an_item(class: scylla.Front.Bindings.Class) bool {
    return switch (class) {
        .constant, .import, .type, .variant => true,
        .field, .function, .local, .method, .other, .parameter => false,
    };
}

pub fn is_constant_parameter(node: View) bool {
    assert(node.index() < node.node_count());

    return switch (node) {
        .rust => |held| held.kind() == .const_param,
        .go, .javascript, .odin, .python, .zig => false,
    };
}

pub fn is_raw(name: []const u8) bool {
    assert(name.len > 0);

    if (name.len == raw_prefix.len) return false;
    return std.mem.startsWith(u8, name, raw_prefix);
}

pub fn is_reserved(name: []const u8) bool {
    assert(name.len > 0);

    return scylla.scan.word_in(&reserved_words, name);
}

pub fn names_a_symbol(context: *const Context, node: u32) bool {
    assert(context.front.language == .rust);
    assert(node < context.front.node_count());

    const holder = context.view(node).rust.parent() orelse return false;
    const item = if (holder.kind() == .signature) holder.parent() orelse return false else holder;
    var attributes = item.children_of(.attribute);

    for (0..attributes.remaining) |_| {
        const attribute = attributes.next() orelse return false;

        for (context.tokens_in(attribute.span())) |token| {
            if (std.mem.eql(u8, context.text(token), symbol_attribute)) return true;
        }
    }

    return false;
}

pub fn spelled_in_a_stream(
    context: *const Context,
    options: struct { extent: Span, name: []const u8 },
) bool {
    assert(context.front.language == .rust);
    assert(options.extent.end() <= context.source.len);
    assert(options.name.len > 0);

    const streams = context.names().streams_of(options.name) orelse return false;

    for ([_]u32{ streams.first, streams.last }) |position| {
        const node = context.view(position).rust;
        if (!options.extent.contains(node.span().offset)) continue;
        if (stream_spells(context, node, options.name)) return true;
    }

    const place: Place = .{
        .context = context,
        .first = streams.first,
        .offset = options.extent.offset,
    };

    for ([_]View.Category{ .attribute, .call }) |category| {
        const positions = context.front.nodes_of(category);
        const start = std.sort.partitionPoint(u32, positions, place, starts_before);

        for (positions[start..]) |position| {
            if (position > streams.last) break;

            const node = context.view(position).rust;
            if (node.span().offset >= options.extent.end()) break;

            const is_a_stream = switch (node.kind()) {
                .attribute, .macro => true,
                else => false,
            };

            if (!is_a_stream) continue;
            if (stream_spells(context, node, options.name)) return true;
        }
    }

    return false;
}

fn holds_uppercase(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    for (name) |character| {
        if (std.ascii.isUpper(character)) return true;
    }

    return false;
}

fn is_a_pattern(class: scylla.Front.Bindings.Class) bool {
    return switch (class) {
        .local, .parameter => true,
        .constant, .field, .function, .import, .method, .other, .type, .variant => false,
    };
}

fn is_matchable(resolver: *const RustResolver, item: u32) bool {
    assert(item < resolver.context.front.bindings().count());

    const holder = resolver.holder_of(item) orelse return false;

    return switch (holder.kind()) {
        .item_const, .variant => true,
        else => false,
    };
}

fn lone_pattern_of(resolver: *const RustResolver, binding: u32) ?RustView {
    const bindings = resolver.context.front.bindings();

    assert(binding < bindings.count());

    const held = bindings.at(binding);

    assert(is_a_pattern(held.class));

    const pattern = resolver.holder_of(binding) orelse return null;
    if (pattern.kind() != .pat_ident) return null;

    const span = pattern.span();
    if (span.offset != held.name.offset) return null;
    if (span.length != held.name.length) return null;
    return pattern;
}

fn may_fail(pattern: RustView) bool {
    assert(pattern.kind() == .pat_ident);

    var current = pattern;

    for (0..pattern_levels_max) |_| {
        current = current.parent() orelse return false;

        switch (current.kind()) {
            .arm, .expr_let => return true,
            .field_pat,
            .pat_ident,
            .pat_or,
            .pat_paren,
            .pat_reference,
            .pat_slice,
            .pat_struct,
            .pat_tuple,
            .pat_tuple_struct,
            => {},
            else => return false,
        }
    }

    return false;
}

fn may_match_an_import(
    path: *const RustResolver.Path,
    pattern: RustView,
    name: []const u8,
) bool {
    assert(path.count > 0);
    assert(pattern.kind() == .pat_ident);
    assert(name.len > 0);

    if (path.qualifier() == null) return false;
    return holds_uppercase(name) and may_fail(pattern);
}

fn opens_a_stream(stream: RustView, token: Token) bool {
    assert(stream.span().contains(token.offset));

    return switch (stream.kind()) {
        .attribute => token.is_punctuation(.paren_open) or token.is_punctuation(.assign),
        .macro => token.is_punctuation(.bang),
        else => unreachable,
    };
}

fn starts_before(place: Place, node: u32) bool {
    assert(node < place.context.front.node_count());
    assert(place.offset <= place.context.source.len);

    return node < place.first or place.context.view(node).span().offset < place.offset;
}

fn stream_spells(context: *const Context, stream: RustView, name: []const u8) bool {
    assert(stream.span().end() <= context.source.len);
    assert(name.len > 0);

    var is_open = false;

    for (context.tokens_in(stream.span())) |token| {
        if (is_open) {
            if (token_spells(context, token, name)) return true;
        } else {
            is_open = opens_a_stream(stream, token);
        }
    }

    return false;
}

fn token_spells(context: *const Context, token: Token, name: []const u8) bool {
    assert(token.end() <= context.source.len);
    assert(name.len > 0);

    return switch (token.kind) {
        .identifier => std.mem.eql(u8, context.text(token), name),
        .string => support.interpolates(&.{ .name = name, .text = context.text(token) }),
        else => false,
    };
}
