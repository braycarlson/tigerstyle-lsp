const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const naming = @import("../naming.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Declaration = Declarations.Declaration;
const Declarations = @import("../declarations.zig");
const Frame = @import("../frame.zig");
const Lowered = naming.Lowered;
const NameKind = Declarations.NameKind;
const Overrides = @import("../overrides.zig");
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const View = scylla.View;
const word_in = scan.word_in;
const words_module = @import("../../linter.zig").words;

const Misordered = struct {
    earlier: []const u8,
    later: []const u8,
};

const Ranked = struct {
    tier: u8,
    word: []const u8,
};

const Squashed = struct {
    bytes: [naming.name_bytes_max]u8,
    length: u32,

    fn of(text: []const u8) ?Squashed {
        assert(text.len <= std.math.maxInt(u32));

        var squashed: Squashed = .{ .bytes = @splat(0), .length = 0 };

        for (text) |byte| {
            if (!std.ascii.isAlphanumeric(byte)) continue;
            if (squashed.length == naming.name_bytes_max) return null;

            squashed.bytes[squashed.length] = std.ascii.toLower(byte);
            squashed.length += 1;
        }

        assert(squashed.length <= naming.name_bytes_max);
        assert(squashed.length <= text.len);

        return squashed;
    }

    fn slice(squashed: *const Squashed) []const u8 {
        assert(squashed.length <= naming.name_bytes_max);

        return squashed.bytes[0..squashed.length];
    }
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Add units or qualifiers to variable names, and put the units or " ++
                "qualifiers last, sorted by descending significance, so that the variable " ++
                "starts with the most significant word, and ends with the least significant " ++
                "word. For example, `latency_ms_max` rather than `max_latency_ms`.\"",
        },
    },
    .code = "TS025",
    .default_on = true,
    .description = "A name is ordered from most significant word to least, so related names " ++
        "sort and read together.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "big-endian-names",
    .severity = .information,
    .summary = "Qualifiers go last: `latency_ms_max`, never `max_latency_ms`",
    .url = "",
};

const ambiguous_size_unit_words = [_][]const u8{"tb"};
const ambiguous_time_unit_words = [_][]const u8{ "ms", "ns", "us" };
const attribute_line_count_max: u32 = 16;
const attribute_openings = [_][]const u8{ "#[", "#![" };
const brace_opener = "{";

const bound_words = [_][]const u8{
    "average",
    "avg",
    "cur",
    "curr",
    "current",
    "first",
    "initial",
    "last",
    "max",
    "maximum",
    "mean",
    "min",
    "minimum",
    "new",
    "next",
    "num",
    "old",
    "prev",
    "previous",
    "sum",
    "total",
};

const container_words = [_][]const u8{ "enum", "error", "struct", "union" };
const enum_bases = [_][]const u8{ "Choices", "Enum", "Flag" };
const leading_measures = [_][]const u8{ "index", "offset", "size" };
const measure_words = [_][]const u8{ "count", "index", "len", "length", "n", "offset", "size" };
const null_type_names = [_][]const u8{ "None", "null", "undefined" };

const python_transparent_wrappers = [_][]const u8{
    "Annotated",
    "ClassVar",
    "Final",
    "NotRequired",
    "Optional",
    "ReadOnly",
    "Required",
    "Union",
};

const participle_ending = "ed";
const participle_exceptions = [_][]const u8{ "embed", "hundred", "shred" };
const participle_length_min: u32 = 4;
const rate_preposition = "per";
const serde_markers = [_][]const u8{ "Deserialize", "Serialize", "serde(" };
const set_words = [_][]const u8{ "enum", "error" };

const size_quantity_words = [_][]const u8{
    "alloc",
    "allocated",
    "allocation",
    "available",
    "bandwidth",
    "budget",
    "buffered",
    "cap",
    "capacity",
    "chunk",
    "committed",
    "count",
    "delta",
    "diff",
    "disk",
    "downloaded",
    "extent",
    "footprint",
    "free",
    "heap",
    "len",
    "length",
    "limit",
    "mem",
    "memory",
    "overhead",
    "padding",
    "page",
    "payload",
    "quota",
    "ram",
    "read",
    "received",
    "remaining",
    "reserved",
    "resident",
    "sent",
    "size",
    "space",
    "stack",
    "storage",
    "stride",
    "threshold",
    "throughput",
    "transferred",
    "usage",
    "used",
    "virtual",
    "volume",
    "written",
};

const subject_heads = [_][]const u8{ "bytes", "count", "len", "length" };

const subject_qualifiers = [_][]const u8{
    "active",
    "actual",
    "after",
    "agreed",
    "available",
    "before",
    "built",
    "dead",
    "dirty",
    "done",
    "drawn",
    "empty",
    "found",
    "free",
    "freed",
    "full",
    "given",
    "guaranteed",
    "held",
    "hidden",
    "idle",
    "invalid",
    "kept",
    "known",
    "left",
    "limit",
    "live",
    "lost",
    "mismatch",
    "missing",
    "open",
    "original",
    "outstanding",
    "overflow",
    "pending",
    "read",
    "ready",
    "remaining",
    "seen",
    "sent",
    "spent",
    "stale",
    "taken",
    "unique",
    "unknown",
    "unread",
    "unsent",
    "unwritten",
    "valid",
    "written",
};

const tier_bound: u8 = 3;
const tier_measure: u8 = 1;
const tier_unit: u8 = 2;

const time_position_words = [_][]const u8{
    "begin",
    "drift",
    "end",
    "gap",
    "lost",
    "offset",
    "overhead",
    "skew",
    "start",
    "value",
};

const time_quantity_words = [_][]const u8{
    "age",
    "ago",
    "backoff",
    "billed",
    "budget",
    "clock",
    "cooldown",
    "count",
    "cutoff",
    "deadline",
    "delay",
    "delta",
    "diff",
    "downtime",
    "duration",
    "elapsed",
    "epoch",
    "expiration",
    "expiry",
    "grace",
    "idle",
    "interval",
    "jitter",
    "lag",
    "late",
    "latency",
    "lease",
    "left",
    "len",
    "length",
    "lifetime",
    "limit",
    "now",
    "pause",
    "period",
    "poll",
    "quota",
    "remaining",
    "retry",
    "rtt",
    "since",
    "sleep",
    "span",
    "spent",
    "stale",
    "step",
    "taken",
    "threshold",
    "tick",
    "ticks",
    "time",
    "timeout",
    "timestamp",
    "ttl",
    "until",
    "uptime",
    "wait",
    "waited",
    "window",
    "worked",
};

const transparent_wrappers = [_][]const u8{
    "Annotated",
    "Arc",
    "Box",
    "ClassVar",
    "Final",
    "NonNull",
    "NotRequired",
    "Option",
    "Optional",
    "Pin",
    "Rc",
    "ReadOnly",
    "Required",
};

const type_qualifier_prefixes = [_][]const u8{
    "allowzero ",
    "const ",
    "mut ",
    "readonly ",
    "volatile ",
};

const type_unwrap_steps_max: u32 = 16;

const unit_words = [_][]const u8{
    "bytes",
    "gb",
    "gib",
    "hours",
    "kb",
    "kib",
    "mb",
    "mib",
    "minutes",
    "ms",
    "ns",
    "px",
    "seconds",
    "tb",
    "tib",
    "ticks",
    "us",
};

const verb_qualifiers = [_][]const u8{ "average", "count", "new", "next", "sum", "total" };

comptime {
    @setEvalBranchQuota(10_000);

    assert(tier_measure < tier_unit);
    assert(tier_unit < tier_bound);

    for (ambiguous_size_unit_words) |unit| {
        assert(scan.word_listed(&unit_words, unit));
    }

    for (ambiguous_time_unit_words) |unit| {
        assert(scan.word_listed(&unit_words, unit));
    }
}

pub fn run(context: *const Context, sink: *Sink) void {
    var names = naming.names_of(context);

    for (0..names.count_max()) |_| {
        const declaration = names.next() orelse break;

        assert(declaration.token < context.tokens.len);

        if (declaration.kind == .type) continue;
        if (naming.stub_dictates(context, &declaration)) continue;
        if (naming.framework_dictates(context, &declaration)) continue;
        if (Overrides.dictates(context, &declaration)) continue;

        name_check(context, sink, &declaration);
    }
}

fn name_check(context: *const Context, sink: *Sink, declaration: *const Declaration) void {
    assert(declaration.kind != .type);
    assert(declaration.token < context.tokens.len);

    const token = context.tokens[declaration.token];
    const name = naming.name_of(context, token);
    const trimmed = naming.trimmed_underscores(name);
    if (trimmed.len == 0) return;
    if (support.names_the_data_model(context, name)) return;
    if (naming.names_a_type_declaration(context, declaration, trimmed)) return;
    if (naming.aliases_a_foreign_name(context, declaration, name)) return;
    if (naming.parses_enum_names(context, declaration)) return;

    if (declaration.field) {
        if (serde_dictates(context, declaration.token)) return;
    }

    if (leading_qualifier(trimmed, declaration.kind)) |leading| {
        if (names_its_own_type(context, declaration, trimmed)) return;
        if (names_its_own_text(context, declaration, trimmed)) return;
        if (discriminates_a_series(context, declaration, trimmed)) return;

        sink.report_formatted(
            token.span(),
            "the name leads with the qualifier {s}; put it last",
            .{scan.utf8_or(&.{ .bytes = leading, .fallback = "the word" })},
        );

        return;
    }

    const misordered = misordered_qualifiers(trimmed) orelse return;

    sink.report_formatted(
        token.span(),
        "the name puts {s} before {s}; order the qualifiers by descending significance, " ++
            "as in latency_ms_max",
        .{
            scan.utf8_or(&.{ .bytes = misordered.earlier, .fallback = "the word" }),
            scan.utf8_or(&.{ .bytes = misordered.later, .fallback = "the word" }),
        },
    );
}

fn leading_qualifier(name: []const u8, kind: NameKind) ?[]const u8 {
    assert(name.len > 0);

    var words = words_module.word_parts(name);
    const first = words.next() orelse return null;
    const second = words.next() orelse return null;
    const lowered: Lowered = .of(first);
    const word = lowered.text();

    assert(first.len > 0);
    assert(first.len < name.len);

    if (word_in(&leading_measures, word)) return null;

    if (kind == .function) {
        if (word_in(&verb_qualifiers, word)) return null;
    }

    const tier = tier_of(word) orelse return null;

    if (is_rate_unit(tier, second)) return null;
    if (is_capital_prefix(&.{ .first = first, .name = name, .tier = tier })) return null;
    if (!unit_measures_name(&.{ .first = word, .name = name, .tier = tier })) return null;
    if (outranks_the_rest(name, tier)) return null;
    return first;
}

fn unit_measures_name(options: *const struct {
    first: []const u8,
    name: []const u8,
    tier: u8,
}) bool {
    assert(options.first.len > 0);
    assert(options.name.len > 0);

    if (options.tier != tier_unit) return true;

    const measures_time = word_in(&ambiguous_time_unit_words, options.first);

    if (!measures_time) {
        if (!word_in(&ambiguous_size_unit_words, options.first)) return true;
    }

    const quantity_words: []const []const u8 =
        if (measures_time) &time_quantity_words else &size_quantity_words;

    var words = words_module.word_parts(options.name);
    var described = true;
    var states: u32 = 0;

    _ = words.next() orelse return false;

    for (0..options.name.len) |position| {
        const part = words.next() orelse break;
        const lowered: Lowered = .of(part);
        const text = lowered.text();
        if (scan.word_listed(quantity_words, text)) return true;

        const positioned = measures_time and word_in(&time_position_words, text);
        const qualifies = positioned or is_participle(text);

        if (qualifies) {
            states += 1;
        } else if (tier_of(text) == null) {
            described = false;
        } else {
            assert(states <= position);
        }
    }

    return described and states > 0;
}

fn is_participle(word: []const u8) bool {
    assert(word.len <= naming.word_bytes_max);
    assert(participle_length_min > participle_ending.len);

    if (word.len < participle_length_min) return false;
    if (!std.mem.endsWith(u8, word, participle_ending)) return false;
    if (word[word.len - participle_ending.len - 1] == 'e') return false;
    return !word_in(&participle_exceptions, word);
}

fn is_rate_unit(tier: u8, following: []const u8) bool {
    assert(tier >= tier_measure);
    assert(tier <= tier_bound);
    assert(following.len > 0);

    if (tier != tier_unit) return false;
    return std.ascii.eqlIgnoreCase(following, rate_preposition);
}

fn discriminates_a_series(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(declaration.token < context.tokens.len);

    const set = container_of(context, declaration) orelse return false;
    if (!declares_a_set(context, set)) return false;

    var names = naming.names_of(context);

    for (0..names.count_max()) |_| {
        const sibling = names.next() orelse break;
        if (sibling.token == declaration.token) continue;

        const holder = container_of(context, &sibling) orelse continue;
        if (holder.index() != set.index()) continue;

        const spelled = naming.trimmed_underscores(
            naming.name_of(context, context.tokens[sibling.token]),
        );

        if (spelled.len == 0) continue;
        if (leads_a_parallel(&.{ .name = name, .sibling = spelled })) return true;
    }

    return false;
}

fn container_of(context: *const Context, declaration: *const Declaration) ?View {
    assert(declaration.token < context.tokens.len);

    if (declaration.kind != .value) return null;
    if (declaration.parameter) return null;

    const node = declaration.node;
    if (node.category() == .@"struct") return node;
    if (declaration.field) return node.ancestor_of(.@"struct");
    if (context.front.language != .python) return null;

    var ancestors = node.ancestors();

    for (0..ancestors.remaining + 1) |_| {
        const parent = ancestors.next() orelse return null;

        assert(parent.index() < node.index());

        switch (parent.category()) {
            .@"struct" => return parent,
            .function, .lambda => return null,
            else => {},
        }
    }

    return null;
}

fn declares_a_set(context: *const Context, container: View) bool {
    assert(container.category() == .@"struct");

    switch (context.front.language) {
        .odin, .zig => {},
        .python => return naming.derives_from(context, container, &enum_bases),
        .typescript => return container.javascript.kind() == .enum_declaration,
        .css, .go, .javascript, .markup, .rust => return false,
    }

    for (context.tokens_in(container.span())) |token| {
        const text = context.text(token);
        if (std.mem.eql(u8, text, brace_opener)) return false;
        if (word_in(&container_words, text)) return word_in(&set_words, text);
    }

    return false;
}

fn leads_a_parallel(options: *const struct { name: []const u8, sibling: []const u8 }) bool {
    assert(options.name.len > 0);
    assert(options.sibling.len <= std.math.maxInt(u32));

    const name_count = word_count(options.name);
    const sibling_count = word_count(options.sibling);
    if (name_count < 2) return false;
    if (sibling_count < name_count) return false;

    var siblings = words_module.word_parts(options.sibling);
    const lead = siblings.next() orelse return false;
    const lowered: Lowered = .of(lead);
    if (tier_of(lowered.text()) != null) return false;

    for (0..sibling_count - name_count) |_| _ = siblings.next();

    var words = words_module.word_parts(options.name);
    _ = words.next();

    for (1..name_count) |_| {
        const wanted = words.next() orelse return false;
        const found = siblings.next() orelse return false;
        if (!std.ascii.eqlIgnoreCase(wanted, found)) return false;
    }

    return true;
}

fn word_count(name: []const u8) u32 {
    assert(name.len <= std.math.maxInt(u32));

    var words = words_module.word_parts(name);
    var count: u32 = 0;

    for (0..name.len) |_| {
        if (words.next() == null) break;

        count += 1;
    }

    assert(count <= name.len);

    return count;
}

fn is_capital_prefix(options: *const struct {
    first: []const u8,
    name: []const u8,
    tier: u8,
}) bool {
    assert(options.first.len > 0);
    assert(options.first.len <= options.name.len);

    if (options.tier != tier_unit) return false;

    for (options.first) |byte| {
        if (!std.ascii.isUpper(byte)) return false;
    }

    for (options.name[options.first.len..]) |byte| {
        if (std.ascii.isLower(byte)) return true;
    }

    return false;
}

fn outranks_the_rest(name: []const u8, tier: u8) bool {
    assert(name.len > 0);
    assert(tier >= tier_measure);
    assert(tier <= tier_bound);

    var words = words_module.word_parts(name);
    const first = words.next() orelse return false;
    const head_lowered: Lowered = .of(first);
    const subject = word_in(&subject_heads, head_lowered.text());

    assert(first.len < name.len);

    for (0..name.len) |_| {
        const word = words.next() orelse return true;
        const lowered: Lowered = .of(word);
        const text = lowered.text();

        if (tier_of(text)) |later| {
            if (later <= tier) return false;

            continue;
        }

        if (!subject) return false;
        if (word_in(&subject_qualifiers, text)) continue;
        if (!is_participle(text)) return false;
    }

    return true;
}

fn misordered_qualifiers(name: []const u8) ?Misordered {
    assert(name.len > 0);

    var words = words_module.word_parts(name);
    var highest: ?Ranked = null;
    var found: ?Misordered = null;

    for (0..name.len) |step| {
        const word = words.next() orelse break;
        const lowered: Lowered = .of(word);

        const tier = tier_of(lowered.text()) orelse {
            highest = null;
            found = null;

            continue;
        };

        assert(tier >= tier_measure);
        assert(tier <= tier_bound);

        if (step == 0) {
            const unfit = is_capital_prefix(&.{ .first = word, .name = name, .tier = tier }) or
                !unit_measures_name(&.{ .first = lowered.text(), .name = name, .tier = tier });

            if (unfit) {
                highest = null;
                found = null;

                continue;
            }
        }

        if (highest) |seen| {
            if (tier < seen.tier) {
                if (found == null) found = .{ .earlier = seen.word, .later = word };

                continue;
            }

            if (tier == seen.tier) continue;
        }

        highest = .{ .tier = tier, .word = word };
    }

    return found;
}

fn tier_of(word: []const u8) ?u8 {
    assert(word.len <= naming.word_bytes_max);

    if (word_in(&bound_words, word)) return tier_bound;
    if (word_in(&unit_words, word)) return tier_unit;
    if (word_in(&measure_words, word)) return tier_measure;
    return null;
}

fn names_its_own_text(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(name.len > 0);
    assert(declaration.token < context.tokens.len);

    if (declaration.parameter) return false;

    const held = declaration.node.as_declaration() orelse return false;

    if (held.is_mutable()) {
        if (context.front.language != .python) return false;
        if (!naming.is_screaming(name)) return false;
    }

    var names = held.names();
    const position = names.next() orelse return false;
    if (context.front_token(position).offset != context.tokens[declaration.token].offset) {
        return false;
    }

    const value = held.value() orelse return false;
    const tokens = context.tokens_in(value.span());
    if (tokens.len != 1) return false;
    if (tokens[0].kind != .string) return false;

    const spelled = Squashed.of(context.text(tokens[0])) orelse return false;
    if (spelled.length == 0) return false;

    return opens_with(name, &spelled);
}

fn opens_with(name: []const u8, spelled: *const Squashed) bool {
    assert(name.len > 0);
    assert(spelled.length > 0);

    var words = words_module.word_parts(name);
    var remaining = spelled.slice();

    for (0..name.len) |_| {
        const word = words.next() orelse return false;
        const part = Squashed.of(word) orelse return false;
        if (!std.mem.startsWith(u8, remaining, part.slice())) return false;

        remaining = remaining[part.length..];

        if (remaining.len == 0) return true;
    }

    return false;
}

fn names_its_own_type(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
) bool {
    assert(name.len > 0);

    const spelled = declared_type_span(context, declaration) orelse return false;
    const head = type_head_of(context, spelled) orelse return false;
    const wanted = Squashed.of(name) orelse return false;
    if (wanted.length == 0) return false;

    assert(wanted.length <= name.len);

    if (Squashed.of(head)) |whole| {
        if (std.mem.eql(u8, whole.slice(), wanted.slice())) return true;
    }

    const segment = path_segment_last(head);

    if (Squashed.of(segment)) |tail| {
        if (std.mem.eql(u8, tail.slice(), wanted.slice())) return true;
    }

    return false;
}

fn type_head_of(context: *const Context, spelled: Span) ?[]const u8 {
    assert(spelled.end() <= context.source.len);
    assert(context.source.len <= std.math.maxInt(u32));

    var current = naming.span_trimmed(context.source, spelled);

    for (0..type_unwrap_steps_max) |_| {
        current = naming.span_trimmed(context.source, current);
        if (current.length == 0) return null;

        if (strip_outer_parens(context.source, current)) |inner| {
            current = inner;

            continue;
        }

        if (context.front.language == .python) {
            if (strip_outer_python_quotes(context.source, current)) |inner| {
                current = inner;

                continue;
            }
        }

        if (strip_type_prefix(context.source, current)) |rest| {
            current = rest;

            continue;
        }

        if (unwrap_nullable_union(context.source, current, '|')) |arm| {
            current = arm;

            continue;
        }

        if (unwrap_transparent_wrapper(context, current)) |inner| {
            current = inner;

            continue;
        }

        break;
    }

    const stripped = strip_trailing_generics(context.span_text(current)) orelse return null;
    if (!is_plain_type_path(stripped)) return null;

    assert(stripped.len <= spelled.length);

    return stripped;
}

fn strip_outer_parens(source: []const u8, span: Span) ?Span {
    assert(span.length > 0);
    assert(span.end() <= source.len);

    const text = span.text(source);
    if (text.len < 2) return null;
    if (text[0] != '(') return null;
    if (text[text.len - 1] != ')') return null;

    var depth: u32 = 0;

    for (text[0 .. text.len - 1]) |byte| {
        if (byte == '(') depth += 1;

        if (byte == ')') {
            if (depth == 0) return null;

            depth -= 1;

            if (depth == 0) return null;
        }
    }

    if (depth != 1) return null;
    return .{ .length = span.length - 2, .offset = span.offset + 1 };
}

fn strip_outer_python_quotes(source: []const u8, span: Span) ?Span {
    assert(span.length > 0);
    assert(span.end() <= source.len);

    const text = span.text(source);
    if (text.len < 2) return null;

    const quote = text[0];

    switch (quote) {
        '"', '\'' => {},
        else => return null,
    }

    if (text.len >= 6) {
        if (std.mem.eql(u8, text[1..3], &[_]u8{ quote, quote })) {
            if (text[text.len - 1] != quote) return null;
            if (text[text.len - 2] != quote) return null;
            if (text[text.len - 3] != quote) return null;
            if (!python_quote_body_unbroken(text[3 .. text.len - 3], quote, 3)) return null;
            return .{ .length = span.length - 6, .offset = span.offset + 3 };
        }
    }

    if (text[text.len - 1] != quote) return null;
    if (!python_quote_body_unbroken(text[1 .. text.len - 1], quote, 1)) return null;
    return .{ .length = span.length - 2, .offset = span.offset + 1 };
}

fn python_quote_body_unbroken(body: []const u8, quote: u8, width: u32) bool {
    assert(quote == '"' or quote == '\'');
    assert(width == 1 or width == 3);

    var escaped = false;
    var quote_count: u32 = 0;

    for (body) |byte| {
        if (escaped) {
            escaped = false;
            quote_count = 0;

            continue;
        }

        if (byte == '\\') {
            escaped = true;
            quote_count = 0;

            continue;
        }

        if (byte == quote) {
            quote_count += 1;

            if (quote_count == width) return false;
        } else {
            quote_count = 0;
        }
    }

    return !escaped;
}

fn strip_type_prefix(source: []const u8, span: Span) ?Span {
    assert(span.length > 0);
    assert(span.end() <= source.len);

    const text = span.text(source);

    switch (text[0]) {
        '!', '&', '*', '?', '^' => {
            return .{ .length = span.length - 1, .offset = span.offset + 1 };
        },
        else => {},
    }

    for (type_qualifier_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) {
            const length: u32 = @intCast(prefix.len);
            return .{ .length = span.length - length, .offset = span.offset + length };
        }
    }

    const stop = std.mem.findAny(u8, text, "(,<[{|") orelse text.len;
    const bang = std.mem.findScalar(u8, text[0..stop], '!') orelse return null;
    const skipped: u32 = @intCast(bang + 1);

    assert(skipped <= span.length);

    return .{ .length = span.length - skipped, .offset = span.offset + skipped };
}

fn unwrap_nullable_union(source: []const u8, span: Span, separator: u8) ?Span {
    assert(separator == '|' or separator == ',');
    assert(span.length > 0);
    assert(span.end() <= source.len);

    const text = span.text(source);
    var depth: u32 = 0;
    var separators: u32 = 0;
    var start: u32 = 0;
    var non_null: ?Span = null;

    for (text, 0..) |byte, index| {
        switch (byte) {
            '(', '<', '[', '{' => depth += 1,
            ')', '>', ']', '}' => if (depth > 0) {
                depth -= 1;
            },
            '|', ',' => {
                if (byte != separator) continue;
                if (depth != 0) continue;

                separators += 1;

                const end: u32 = @intCast(index);
                const arm_raw: Span = .{ .length = end - start, .offset = span.offset + start };
                const arm = naming.span_trimmed(source, arm_raw);

                if (!word_in(&null_type_names, arm.text(source))) {
                    if (non_null != null) return null;

                    non_null = arm;
                }

                start = end + 1;
            },
            else => {},
        }
    }

    if (separators == 0) return null;

    const tail_raw: Span = .{ .length = span.length - start, .offset = span.offset + start };
    const tail = naming.span_trimmed(source, tail_raw);

    if (separator == ',') {
        if (tail.length == 0) return non_null;
    }

    if (!word_in(&null_type_names, tail.text(source))) {
        if (non_null != null) return null;

        non_null = tail;
    }

    return non_null;
}

fn unwrap_transparent_wrapper(context: *const Context, span: Span) ?Span {
    assert(span.length > 0);
    assert(span.end() <= context.source.len);

    const text = context.span_text(span);
    const open = std.mem.findAny(u8, text, "<[") orelse return null;
    const closer: u8 = if (text[open] == '[') ']' else '>';
    if (text[text.len - 1] != closer) return null;

    const wrapper_raw: Span = .{ .length = @intCast(open), .offset = span.offset };
    const wrapper_span = naming.span_trimmed(context.source, wrapper_raw);
    if (wrapper_span.length == 0) return null;

    const wrapper = wrapper_name_of(context, wrapper_span) orelse return null;
    const open_u32: u32 = @intCast(open);
    const inner_raw: Span = .{
        .length = span.length - open_u32 - 2,
        .offset = span.offset + open_u32 + 1,
    };

    const inner = naming.span_trimmed(context.source, inner_raw);
    if (inner.length == 0) return null;
    if (std.mem.eql(u8, wrapper, "Union")) return unwrap_nullable_union(context.source, inner, ',');
    if (!std.mem.eql(u8, wrapper, "Annotated")) return inner;

    const inner_text = context.span_text(inner);
    var depth: u32 = 0;

    for (inner_text, 0..) |byte, index| {
        switch (byte) {
            '(', '<', '[', '{' => depth += 1,
            ')', '>', ']', '}' => if (depth > 0) {
                depth -= 1;
            },
            ',' => if (depth == 0) {
                const first: Span = .{ .length = @intCast(index), .offset = inner.offset };
                return naming.span_trimmed(context.source, first);
            },
            else => {},
        }
    }

    return inner;
}

fn wrapper_name_of(context: *const Context, wrapper_span: Span) ?[]const u8 {
    assert(wrapper_span.length > 0);
    assert(wrapper_span.end() <= context.source.len);

    if (context.front.language == .python) {
        return naming.python_resolve_symbol(context, wrapper_span, &.{
            .modules = &naming.python_typing_modules,
            .targets = &python_transparent_wrappers,
        });
    }

    const wrapper = path_segment_last(context.span_text(wrapper_span));
    if (!word_in(&transparent_wrappers, wrapper)) return null;
    return wrapper;
}

fn strip_trailing_generics(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const open = std.mem.findAny(u8, text, "<[") orelse return text;
    const closer: u8 = if (text[open] == '[') ']' else '>';
    if (text[text.len - 1] != closer) return null;

    const head = scan.trim_ascii(text[0..open]);

    assert(head.len <= open);

    return head;
}

fn is_plain_type_path(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return false;

    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;

        switch (byte) {
            '_', '.', ':' => continue,
            else => return false,
        }
    }

    assert(text.len > 0);

    return true;
}

fn path_segment_last(path: []const u8) []const u8 {
    assert(path.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalarLast(u8, path, '.');
    const colon = std.mem.findScalarLast(u8, path, ':');

    const separator = if (dot) |dot_index|
        (if (colon) |colon_index| @max(dot_index, colon_index) else dot_index)
    else
        colon;

    const index = separator orelse return path;

    assert(index < path.len);

    return path[index + 1 ..];
}

fn declared_type_span(context: *const Context, declaration: *const Declaration) ?Span {
    assert(declaration.token < context.tokens.len);

    const offset = context.tokens[declaration.token].offset;

    if (declaration.parameter) {
        if (naming.parameter_type_span(context, declaration.node, offset)) |span| return span;
    }

    const raw = declaration.node.type_of() orelse return null;
    var spelled = raw;

    if (raw == .javascript) {
        if (raw.javascript.kind() == .type_annotation) {
            spelled = raw.child_first() orelse raw;
        }
    }

    const span = spelled.span();

    assert(span.end() <= context.source.len);

    if (span.offset <= offset) {
        if (offset < span.end()) return null;
    }

    return span;
}

fn serde_dictates(context: *const Context, token: u32) bool {
    assert(token < context.tokens.len);

    const container = enclosing_type(context, token) orelse return false;
    var line = context.line_of(context.tokens[container].offset);

    for (0..attribute_line_count_max) |_| {
        if (line == 0) return false;

        line -= 1;

        assert(line < context.line_count());

        const text = scan.trim_ascii(context.line_text(line));
        if (!opens_an_attribute(text)) return false;

        for (serde_markers) |marker| {
            if (scan.find(&.{ .haystack = text, .needle = marker }) != null) return true;
        }
    }

    return false;
}

fn opens_an_attribute(text: []const u8) bool {
    assert(std.mem.findScalar(u8, text, '\n') == null);

    for (attribute_openings) |opening| {
        if (std.mem.startsWith(u8, text, opening)) return true;
    }

    return false;
}

fn enclosing_type(context: *const Context, token: u32) ?u32 {
    assert(token < context.tokens.len);

    var frames = Frame.covering(context, token);

    for (0..context.front.node_count()) |_| {
        const covering = frames.next() orelse return null;
        if (covering.view.category() != .@"struct") continue;
        if (covering.frame.end == null) continue;
        if (token <= covering.frame.start) continue;

        assert(covering.frame.header < context.tokens.len);

        return covering.frame.header;
    }

    return null;
}

fn expect_count(language: scylla.Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

fn expect_named(name: []const u8, expected: u32) !void {
    assert(name.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    const gpa = std.testing.allocator;
    const source = try gpa.print("fn f() {{\n    let {s} = 1;\n}}\n", .{name});
    defer gpa.free(source);

    try expect_count(.rust, source, expected);
}

test "TIGER-350 a comprehension target binds an attribute" {
    const source = "class Table:\n    def load(self, rows):\n" ++
        "        list(0 for self.current_row in rows)\n" ++
        "        return {0: 1 for self.first_row, other.last_row in rows}\n";

    try testing.expect_anchors(@This(), .python, source, &.{ .{ 3, 25 }, .{ 4, 31 } });
}

test "TIGER-1735 a nullable union spells the type it holds" {
    const source = "import typing\nfrom typing import Union as Either\n\n\n" ++
        "def a(next_tick: typing.Union[NextTick, None] = None): ...\n\n\n" ++
        "def b(next_tick: Either[\"NextTick\", None]): ...\n\n\n" ++
        "def c(next_tick: \"typing.Union[None, NextTick]\"): ...\n\n\n" ++
        "def d(next_tick: typing.Union[NextTick, int]): ...\n\n\n" ++
        "def e(next_tick: typing.Union[NextTick, int, None]): ...\n\n\n" ++
        "def f(next_tick: typing.Union[list[NextTick], None]): ...\n";

    try testing.expect_anchors(
        @This(),
        .python,
        source,
        &.{ .{ 14, 7 }, .{ 17, 7 }, .{ 20, 7 } },
    );
}

test "a name a python stub declares is the runtime's spelling" {
    try testing.expect_stub_names(@This(), testing.stub_source, &.{"max_width"});

    var module = try testing.analyze(@This(), .python, testing.stub_source);
    defer module.deinit();

    if (module.count() != 3) module.print();

    try std.testing.expectEqual(@as(u32, 3), module.count());
}

test "a python annotated declaration is a declaration" {
    try expect_count(.python, "class Adapter:\n    max_retries: Retry\n", 1);
}

test "a python annotated binding is a declaration" {
    try expect_count(.python, "old_value: str | None = None\n", 1);
}

test "a little endian name is reported" {
    var findings = try testing.analyze(
        @This(),
        .rust,
        "fn f() {\n    let max_connection_delay = 1;\n}\n",
    );

    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "max") != null);
}

test "a big endian name is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn f() {\n    let connection_delay_max = 1;\n}\n");
}

test "a camel case qualifier leads without an underscore" {
    const source = "package main\n\nfunc run() int {\n\tmaxSize := 1\n\tMaxRetries := 3\n" ++
        "\treturn maxSize + MaxRetries\n}\n";

    try expect_count(.go, source, 2);
}

test "every qualifier the standard names is known" {
    const reported = [_][]const u8{
        "count_items",
        "len_items",
        "first_index",
        "n_items",
        "sum_total",
    };

    const quiet = [_][]const u8{
        "latency_ms_max",
        "items_count",
        "index_first",
        "size_max",
        "max",
    };

    for (reported) |name| try expect_named(name, 1);
    for (quiet) |name| try expect_named(name, 0);
}

test "a qualifier that outranks every later word is the subject" {
    const reported = [_][]const u8{
        "bytes_count",
        "count_items_max",
        "max_count",
        "minimum_count",
    };

    const quiet = [_][]const u8{
        "bytes_max",
        "count_max",
        "count_maximum",
        "count_new",
        "length_bytes_max",
    };

    for (reported) |name| try expect_named(name, 1);
    for (quiet) |name| try expect_named(name, 0);
}

test "a unit after a bound is misordered" {
    const source = "fn f() {\n    let latency_max_ms = 1;\n    let buffer_max_size = 2;\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "max before ms") != null);
}

test "a function name leads with a qualifier unless it is a verb" {
    try expect_count(.rust, "fn max_connections() {}\n\nfn count_items() {}\n", 1);
}

test "a python attribute assignment declares a field once" {
    const source = "class Held:\n    def __init__(self):\n        self.max_count = 1\n\n" ++
        "    def reset(self):\n        self.max_count = 0\n";

    try expect_count(.python, source, 1);
}

test "a zig parameter that spells its own type is exempt" {
    const spelled = [_][]const u8{
        "fn a(next_tick: *Grid.NextTick) void {\n    _ = next_tick;\n}\n",
        "fn a(next_tick: *NextTick) void {\n    _ = next_tick;\n}\n",
        "fn a(next_tick: NextTick) void {\n    _ = next_tick;\n}\n",
        "fn a(next_tick: ?*Grid.NextTick) void {\n    _ = next_tick;\n}\n",
    };

    for (spelled) |source| try testing.expect_quiet(@This(), .zig, source);

    try expect_count(.zig, "fn a(max_value: u32) void {\n    _ = max_value;\n}\n", 1);
    try testing.expect_quiet(@This(), .rust, "fn a(next_tick: &NextTick) {}\n");
}

test "a parameter of a typescript signature is a name" {
    const source = "type Callback = (maxCount: number) => number;\n\n" ++
        "interface Store {\n    load(minSize: number): number;\n}\n\n" ++
        "declare function measure(maxValue: number): number;\n\n" ++
        "interface NextTick {\n    count: number;\n}\n\n" ++
        "type Ticker = (nextTick: NextTick) => void;\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 1, 18 },
        .{ 4, 10 },
        .{ 7, 26 },
    });
}

test "TIGER-1903 a quoted script member keeps the spelling its readers use" {
    const bare = "const held = { max_count: 1, min_size() {} };\n\n" ++
        "class Held {\n    max_value = 1;\n    min_width() {}\n}\n";

    const quoted = "const held = { \"max_count\": 1, \"min_size\"() {} };\n\n" ++
        "class Held {\n    \"max_value\" = 1;\n    \"min_width\"() {}\n}\n";

    for ([_]scylla.Language{ .javascript, .typescript }) |language| {
        try expect_count(language, bare, 4);
        try testing.expect_quiet(@This(), language, quoted);
    }
}

test "a zig enum member spells no type of its own" {
    const members = [_][]const u8{
        "const A = enum { max_value, other };\n",
        "const A = enum(u8) { max_value = 1, other };\n",
        "const A = union(enum) { max_value, other: u32 };\n",
        "const A = struct { max_value: u32 };\n",
    };

    for (members) |source| try expect_count(.zig, source, 1);
}

test "a function name may lead with new or next" {
    const source = "fn new_buffer() void {}\n\nfn next_item() void {}\n\n" ++
        "fn nextItem() void {}\n\nfn max_item() void {}\n\nfn first_item() void {}\n";

    try expect_count(.zig, source, 2);
    try expect_count(.python, "def next_item():\n    pass\n\n\ndef first_item():\n    pass\n", 1);
}

test "an odin foreign block name is the linker's spelling" {
    const foreign = "package probe\n\nforeign import libc \"system:c\"\n\nforeign libc {\n" ++
        "    max_extern :: proc(max_param: u32) -> u32 ---\n    max_global: u32\n}\n";

    try testing.expect_anchors(@This(), .odin, foreign, &.{.{ 6, 24 }});
    try expect_count(.odin, "package probe\n\nHeld :: struct {\n    max_value: u32,\n}\n", 1);
}

test "a unit in capitals before a mixed case name is a prefix rather than a unit" {
    const prefixes = [_][]const u8{
        "const NSCachesDirectory: u32 = 13;\n",
        "const MSDate: u32 = 1;\n",
        "const USLaborDay: u32 = 1;\n",
        "const MSDateTimeOffset: u32 = 1;\n",
        "const MS: u32 = 1;\n",
    };

    const units = [_][]const u8{
        "const MS_ELAPSED: u32 = 10;\n",
        "const ms_elapsed: u32 = 10;\n",
        "const msElapsed: u32 = 10;\n",
        "const MsElapsed: u32 = 10;\n",
        "const latencyMaxMSTotal: u32 = 10;\n",
    };

    for (prefixes) |source| try testing.expect_quiet(@This(), .zig, source);
    for (units) |source| try expect_count(.zig, source, 1);
}

test "a name a python framework reads by its spelling is dictated" {
    const dictated = [_][]const u8{
        "import unittest\n\n\nclass OrderTests(unittest.TestCase):\n    maxDiff = None\n",
        "FILE_UPLOAD_MAX_MEMORY_SIZE = 1\nFIRST_DAY_OF_WEEK = 1\n",
        "from django.contrib import admin\n\n\nclass Inline(admin.TabularInline):\n" ++
            "    max_num = 10\n    min_num = 1\n",
        "from django.contrib import admin\n\n\nclass Inline(admin.TabularInline):\n" ++
            "    def get_max_num(self, request, obj=None):\n        return 1\n",
    };

    const chosen = [_][]const u8{
        "class Plain:\n    maxDiff = None\n",
        "def configure():\n    FIRST_DAY_OF_WEEK = 1\n    return FIRST_DAY_OF_WEEK\n",
        "class Plain:\n    max_num = 10\n",
        "from django.contrib import admin\n\n\ndef build(max_num):\n    return max_num\n",
        "from django.contrib import admin\n\n\nclass Inline(admin.TabularInline):\n" ++
            "    def run(self):\n        max_num = 1\n        return max_num\n",
    };

    for (dictated) |source| try testing.expect_quiet(@This(), .python, source);
    for (chosen) |source| try expect_count(.python, source, 1);
}

test "an empty quoted zig name is dictated by no framework" {
    try testing.expect_quiet(@This(), .zig, "const @\"\": u32 = 0;\n");
}

test "a qualifier that leads one member of a parallel series is a discriminator" {
    const zig = [_][]const u8{
        "const Section = enum(u8) { future, third_party, first_party };\n",
        "const Section = enum { ThirdParty, FirstParty };\n",
        "const Capacity = error{ BytesExhausted, ClassesExhausted, PatternsExhausted };\n",
        "const Failure = error{ third_party, first_party };\n",
        "const Kind = enum { let_keyword, new_keyword, null_keyword, of_keyword };\n",
        "const Kind = enum { new_expression, non_null_expression };\n",
        "const Callable = enum { bool, new_type, type_alias_type };\n",
    };

    const members = "    THIRD_PARTY = 1\n    FIRST_PARTY = 2\n";
    const odin = "package probe\n\nSection :: enum {\n\tThird_Party,\n\tFirst_Party,\n}\n";

    const python = [_][]const u8{
        "from enum import Enum\n\n\nclass Section(Enum):\n" ++ members,
        "from enum import Flag\n\n\nclass Section(Flag):\n" ++ members,
    };

    for (zig) |source| try testing.expect_quiet(@This(), .zig, source);
    for (python) |source| try testing.expect_quiet(@This(), .python, source);

    try testing.expect_quiet(@This(), .odin, odin);
}

test "a series whose other members also lead with a qualifier still reports" {
    const odin = "package probe\n\nBound :: enum {\n\tMax_Count,\n\tMin_Count,\n}\n";

    try expect_count(.zig, "const Bound = enum { max_count, min_count };\n", 2);
    try expect_count(.zig, "const Bound = error{ MaxCount, MinCount };\n", 2);
    try expect_count(.zig, "const Bound = enum { count, max_count };\n", 1);
    try expect_count(.odin, odin, 2);
}

test "a name outside an enum or an error set is judged as before" {
    const local = "fn f() void {\n    const third_party = 1;\n    const first_party = 2;\n" ++
        "    _ = third_party + first_party;\n}\n";

    try expect_count(.zig, "const Fields = struct { third_party: u32, first_party: u32 };\n", 1);
    try expect_count(.zig, "const Tagged = union(enum) { third_party, first_party: u32 };\n", 1);
    try expect_count(.zig, local, 1);
    try expect_count(.python, "class Plain:\n    THIRD_PARTY = 1\n    FIRST_PARTY = 2\n", 1);
}

fn analyze_at(
    comptime path: []const u8,
    options: *const struct { language: scylla.Language, source: []const u8 },
) !testing.Findings {
    assert(path.len > 0);
    assert(options.source.len > 0);

    const subject = @This();

    const Scoped = struct {
        pub const rule = subject.rule;

        pub fn run(context: *const Context, sink: *Sink) void {
            var scoped = context.*;

            scoped.path = path;
            subject.run(&scoped, sink);
        }
    };

    return testing.analyze(Scoped, options.language, options.source);
}

test "a type declaration in zig or python is left to acronym case" {
    const zig_types = "fn MaxWidthType(comptime T: type) type {\n" ++
        "    return struct { value: T };\n}\n\n" ++
        "const MaxWidth = MaxWidthType(u32);\nconst FirstRow = *const fn () void;\n";

    const zig_values = "const MaxCount = 3;\n\nfn MaxOrder() u32 {\n    return 1;\n}\n";

    const python_types = "from typing import TypeAlias\n\nMaxWidth = tuple[int, int]\n" ++
        "FirstRow: TypeAlias = dict[str, int]\nMaxSize = int | str\n";

    const python_values = "MaxCount = 3\nFirstItem = items[0]\n";

    try testing.expect_quiet(@This(), .zig, zig_types);
    try expect_count(.zig, zig_values, 2);
    try testing.expect_quiet(@This(), .python, python_types);
    try expect_count(.python, python_values, 2);
}

test "a python receiver attribute in unpacking chaining for or with is a field" {
    const source = "class Held:\n    def load(self, pair, items, path):\n" ++
        "        self.width, self.max_height = pair\n" ++
        "        self.limit = self.min_limit = 1\n" ++
        "        for self.next_item in items:\n            pass\n" ++
        "        with open(path) as self.last_handle:\n            pass\n" ++
        "        self.max_height += 1\n        del self.max_height\n" ++
        "        other = self.max_other\n        return other\n";

    try testing.expect_anchors(@This(), .python, source, &.{
        .{ 3, 26 },
        .{ 4, 27 },
        .{ 5, 18 },
        .{ 7, 33 },
    });
}

test "a python augmented assignment or duplicate binding in the same scope does not double report" {
    const augmented = "from limits import max_width\n\nmax_width += 1\n";

    const branched = "def choose(flag):\n    if flag:\n        max_width = 1\n" ++
        "    else:\n        max_width = 2\n    return max_width\n";

    const parameter = "def grow(max_width):\n    max_width += 1\n    return max_width\n";

    try testing.expect_quiet(@This(), .python, augmented);
    try testing.expect_anchors(@This(), .python, branched, &.{.{ 3, 9 }});
    try testing.expect_anchors(@This(), .python, parameter, &.{.{ 1, 10 }});
}

test "prev curr and common units are qualifiers" {
    const reported = [_][]const u8{
        "prev_row",
        "curr_row",
        "request_timeout_max_seconds",
        "cache_max_mib",
        "gap_min_px",
        "seconds_elapsed",
    };

    const quiet = [_][]const u8{
        "row_prev",
        "row_curr",
        "request_timeout_seconds_max",
        "cache_mib_max",
        "gap_px_min",
        "length_seconds",
    };

    for (reported) |name| try expect_named(name, 1);
    for (quiet) |name| try expect_named(name, 0);
}

test "misordered qualifiers check only the trailing qualifier run" {
    const quiet = "def test_next_due_dates_honours_count():\n    pass\n\n\n" ++
        "def test_max_size_fails():\n    pass\n";

    const reported = "def check():\n    buffer_max_size = 1\n    latency_max_ms = 2\n" ++
        "    return buffer_max_size + latency_max_ms\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, reported, 2);
}

test "a private name opening with an underscore is still checked" {
    const source = "_max_width = 3\n\n\nclass Held:\n    def __init__(self, width):\n" ++
        "        self._max_width = width\n";

    try expect_count(.python, source, 2);
}

test "count length and bytes may lead when followed by a qualifying state" {
    const quiet = [_][]const u8{
        "count_before",
        "count_after",
        "count_limit",
        "length_expected",
        "bytes_read",
        "bytes_written",
    };

    const reported = [_][]const u8{
        "count_items",
        "count_items_max",
        "bytes_count",
        "ms_elapsed",
    };

    for (quiet) |name| try expect_named(name, 0);
    for (reported) |name| try expect_named(name, 1);

    try testing.expect_quiet(@This(), .zig, "const Err = error{ LengthInvalid, Full };\n");
}

test "a foreign alias keeps the foreign module's name" {
    const zig = "const std = @import(\"std\");\nconst maxInt = std.math.maxInt;\n";
    const python = "max_width = limits.max_width\n";
    const computed = "max_width = max(left.width, right.max_width)\n";

    try testing.expect_quiet(@This(), .zig, zig);
    try testing.expect_quiet(@This(), .python, python);
    try expect_count(.python, computed, 1);
}

test "a constant that names the text it holds leads with no qualifier" {
    const zig = "const new_word = \"new\";\nconst max_int_name = \"maxInt\";\n" ++
        "const last_modified = \"Last-Modified\";\n";

    const others = "const new_word = \"fresh\";\nconst max_name = \"maximum\";\n" ++
        "const last_modified = \"Last-Modified-By\";\nvar next_word: Text = \"next\";\n" ++
        "const count_label = \"count\" ++ suffix;\nconst min_size = 5;\n";

    try testing.expect_quiet(@This(), .zig, zig);
    try expect_count(.zig, others, 6);
    try testing.expect_quiet(@This(), .go, "package p\n\nconst maxAgeKey = \"max-age\"\n");
    try expect_count(.go, "package p\n\nvar maxAgeKey = \"max-age\"\n", 1);
    try testing.expect_quiet(@This(), .odin, "package p\n\nMAX_AGE :: \"max-age\"\n");
    try testing.expect_quiet(@This(), .rust, "const MAX_AGE: &str = \"max-age\";\n");
    try expect_count(.rust, "const MAX_AGE: &str = \"age\";\n", 1);
    try testing.expect_quiet(@This(), .python, "MAX_AGE = \"max-age\"\n");
    try expect_count(.python, "max_age = \"max-age\"\n", 1);
    try testing.expect_quiet(@This(), .typescript, "const nextLabel = \"Next\";\n");
    try expect_count(.typescript, "let nextLabel = \"Next\";\n", 1);
    try expect_count(.typescript, "const nextLabel = `Next ${page}`;\n", 1);
}

test "only the head type of an annotation matches its name" {
    const annotated_bad = "def read(current_user: Annotated[User, Depends(get_current_user)]):\n" ++
        "    return current_user\n";

    const annotated_good = "def read(next_tick: Annotated[NextTick, Field(title=\"tick\")]):\n" ++
        "    return next_tick\n";

    const inline_struct = "const Held = struct {\n" ++
        "    next_tick: struct { source: NextTickSource },\n};\n";

    const generic_argument = "def read(next_tick: list[NextTick]):\n    return next_tick\n";

    try expect_count(.python, annotated_bad, 1);
    try testing.expect_quiet(@This(), .python, annotated_good);
    try expect_count(.zig, inline_struct, 1);
    try expect_count(.python, generic_argument, 1);
}

test "django choices subclasses are parallel series" {
    const source = "from django.db import models\n\n\nclass Kind(models.TextChoices):\n" ++
        "    THIRD_PARTY = \"third\"\n    FIRST_PARTY = \"first\"\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "django model and form options are dictated" {
    const dictated = "from django.contrib.auth.models import AbstractUser\n" ++
        "from django import forms\n\n\nclass User(AbstractUser):\n" ++
        "    first_name = forms.CharField()\n    last_name = forms.CharField()\n" ++
        "    max_random_bytes = 50\n    max_post_process_passes = 5\n\n" ++
        "    def __init__(self, max_digits=None, max_value=None, min_value=None, " ++
        "min_length=None):\n        self.first_name = \"\"\n";

    const chosen = "from django.contrib import admin\n\n\nclass Inline(admin.TabularInline):\n" ++
        "    max_orders = 3\n";

    try testing.expect_quiet(@This(), .python, dictated);
    try expect_count(.python, chosen, 1);
}

test "a zig enum parsed with stringToEnum keeps the wire names" {
    const parsed = "const Option = enum {\n    max_size,\n    min_size,\n\n" ++
        "    fn parse(text: []const u8) ?Option {\n" ++
        "        return std.meta.stringToEnum(@This(), text);\n    }\n};\n";

    const unparsed = "const Option = enum {\n    max_size,\n    min_size,\n};\n";

    try testing.expect_quiet(@This(), .zig, parsed);
    try expect_count(.zig, unparsed, 2);
}

test "TIGER-625 pre_exec and the django-ninja settings keep the name their reader spells" {
    const hooks = "def pre_exec(server):\n    pass\n";
    const settings = "NINJA_PAGINATION_MAX_OFFSET = 1000\nNINJA_MAX_PER_PAGE_SIZE = 5\n";

    var hook_findings = try testing.analyze_at(naming.no_abbreviations, .python, &.{
        .path = "gunicorn.conf.py",
        .source = hooks,
    });

    defer hook_findings.deinit();

    var other_findings = try testing.analyze_at(naming.no_abbreviations, .python, &.{
        .path = "server.py",
        .source = hooks,
    });

    defer other_findings.deinit();

    try std.testing.expectEqual(@as(u32, 0), hook_findings.count());
    try std.testing.expectEqual(@as(u32, 1), other_findings.count());
    try testing.expect_quiet(@This(), .python, settings);
    try testing.expect_quiet(naming.no_abbreviations, .python, "NINJA_NUM_PROXIES = 1\n");
    try testing.expect_anchors(
        @This(),
        .python,
        "SHOP_PAGINATION_MAX_OFFSET = 1000\n",
        &.{.{ 1, 1 }},
    );
}

test "gunicorn and sphinx settings are dictated in their config files" {
    const gunicorn = "max_requests = 300\nmax_requests_jitter = 50\n";
    const sphinx = "maximum_signature_line_length = 88\n";

    var gunicorn_findings = try analyze_at("gunicorn.conf.py", &.{
        .language = .python,
        .source = gunicorn,
    });

    defer gunicorn_findings.deinit();

    var other_findings = try analyze_at("server.py", &.{
        .language = .python,
        .source = gunicorn,
    });

    defer other_findings.deinit();

    var sphinx_findings = try analyze_at("docs/conf.py", &.{
        .language = .python,
        .source = sphinx,
    });

    defer sphinx_findings.deinit();

    try std.testing.expectEqual(@as(u32, 0), gunicorn_findings.count());
    try std.testing.expectEqual(@as(u32, 2), other_findings.count());
    try std.testing.expectEqual(@as(u32, 0), sphinx_findings.count());
}

test "a unit followed by per names a rate subject while non-rate unit leads still report" {
    const zig_rates = "const seconds_per_minute: u32 = 60;\n" ++
        "const ticks_per_second: u32 = 100;\n" ++
        "const bytes_per_row: u32 = 64;\n" ++
        "const ns_per_ms: u64 = 1_000_000;\n" ++
        "const MS_PER_TICK: u32 = 10;\n" ++
        "const msPerTick: u32 = 10;\n" ++
        "const bytes_per_row_max: u32 = 256;\n" ++
        "const requests_per_second_limit: u32 = 1000;\n" ++
        "const headers_per_sector: u32 = 8;\n";

    const python_rates = "SECONDS_PER_DAY = 86_400\nBYTES_PER_ROW = 64\n" ++
        "ticks_per_second = 100\n";

    const reported = [_][]const u8{
        "ms_timeout",
        "bytes_count",
        "seconds_elapsed",
        "ticks_remaining",
        "max_bytes_per_second",
        "max_per_second",
        "bytes_per_row_max_size",
    };

    try testing.expect_quiet(@This(), .zig, zig_rates);
    try testing.expect_quiet(@This(), .python, python_rates);

    for (reported) |name| try expect_named(name, 1);
}

test "python typing and enum names imported under an alias keep their exemptions" {
    const quiet = "from collections import namedtuple as _namedtuple\n" ++
        "from enum import Enum as _Enum, Enum as BaseChoice, Flag as _Flag\n" ++
        "from enum import IntEnum as _IntEnum, IntFlag as _IntFlag, StrEnum as _StrEnum\n" ++
        "from typing import Annotated as _Annotated, ClassVar as _ClassVar, Final as _Final\n" ++
        "from typing import NamedTuple as _NamedTuple, NewType as _NewType\n" ++
        "from typing import Optional as _Optional, ParamSpec as _ParamSpec\n" ++
        "from typing import TypeAlias as _TypeAlias, TypeAliasType as _TypeAliasType\n" ++
        "from typing import TypeVar as _TypeVar, TypeVarTuple as _TypeVarTuple\n" ++
        "from typing import TypedDict as _TypedDict\n" ++
        "from typing_extensions import NotRequired as _NotRequired, ReadOnly as _ReadOnly\n" ++
        "from typing_extensions import Required as _Required, TypeVar as _ExtTypeVar\n" ++
        "import collections as c\nimport enum as e\nimport typing as t\n\n" ++
        "MaxSize = _TypeVar(\"MaxSize\")\nMinSize = _ExtTypeVar(\"MinSize\")\n" ++
        "NextType = t.TypeVar(\"NextType\")\nFirstRow: _TypeAlias = dict[str, int]\n" ++
        "LastRow: t.TypeAlias = dict[str, int]\n" ++
        "MaxRow = _NamedTuple(\"MaxRow\", [(\"x\", int)])\n" ++
        "MaxEntry = _namedtuple(\"MaxEntry\", [\"x\"])\n" ++
        "MinEntry = c.namedtuple(\"MinEntry\", [\"x\"])\nMaxId = _NewType(\"MaxId\", int)\n" ++
        "MaxPayload = _TypedDict(\"MaxPayload\", {\"x\": int})\n" ++
        "MaxKind = _Enum(\"MaxKind\", [\"A\"])\nMinKind = e.Enum(\"MinKind\", [\"A\"])\n" ++
        "MaxCode = _IntEnum(\"MaxCode\", [\"A\"])\nMaxMode = _StrEnum(\"MaxMode\", [\"A\"])\n" ++
        "MaxFlags = _Flag(\"MaxFlags\", [\"A\"])\nMaxBits = _IntFlag(\"MaxBits\", [\"A\"])\n" ++
        "MaxParams = _ParamSpec(\"MaxParams\")\nMaxShape = _TypeVarTuple(\"MaxShape\")\n" ++
        "MaxAlias = _TypeAliasType(\"MaxAlias\", int)\n\n\n" ++
        "class Section(BaseChoice):\n    THIRD_PARTY = 1\n    FIRST_PARTY = 2\n\n\n" ++
        "class Held:\n    next_tick: _ClassVar[NextTick]\n    last_tick: _Final[LastTick]\n" ++
        "    prev_tick: _Required[PrevTick]\n    curr_tick: _NotRequired[CurrTick]\n" ++
        "    old_tick: _ReadOnly[OldTick]\n\n\n" ++
        "def read(next_tick: _Optional[NextTick], last_tick: t.Optional[LastTick]):\n" ++
        "    return next_tick, last_tick\n\n\n" ++
        "def check(next_tick: _Annotated[NextTick, Field(title=\"tick\")]):\n" ++
        "    return next_tick\n";

    const non_typing = "from myapp import Box as _Optional, Thing as _TypeVar\n" ++
        "from myapp import Other as _TypeAlias, TypeVar as _LocalVar\n" ++
        "from myapp import Thing as _Enum, Enum as _LocalEnum\n" ++
        "from typing import Annotated as _Annotated\nimport myapp as m\n\n" ++
        "MaxSize = _TypeVar(\"MaxSize\")\nMinSize = _LocalVar(\"MinSize\")\n" ++
        "FirstRow: _TypeAlias = \"dict[str, int]\"\n" ++
        "LastRow: m.TypeAlias = \"dict[str, int]\"\n\n\n" ++
        "class FakeSection(_Enum):\n    THIRD_PARTY = 1\n    FIRST_PARTY = 2\n\n\n" ++
        "class LocalSection(_LocalEnum):\n    THIRD_PARTY = 1\n    FIRST_PARTY = 2\n\n\n" ++
        "def read(next_tick: _Optional[NextTick]):\n    return next_tick\n\n\n" ++
        "def bad(current_user: _Annotated[User, Depends(get_current_user)]):\n" ++
        "    return current_user\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, non_typing, 8);
}

test "python quoted forward-reference annotations exempt matching parameter and field names" {
    const quiet = "from typing import Annotated, Optional\n\n\n" ++
        "class Node:\n" ++
        "    next_tick: \"NextTick\" = None\n" ++
        "    last_tick: 'LastTick' = None\n\n\n" ++
        "def run(\n" ++
        "    next_tick: \"NextTick\",\n" ++
        "    prev_tick: \"Optional[PrevTick]\",\n" ++
        "    curr_tick: Optional[\"CurrTick\"],\n" ++
        "    old_tick: \"OldTick | None\",\n" ++
        "    new_tick: \"NewTick\" | None,\n" ++
        "    first_tick: Annotated[\"FirstTick\", \"meta\"],\n" ++
        "    last_tick: \"\"\"LastTick\"\"\",\n" ++
        "):\n" ++
        "    return next_tick, prev_tick, curr_tick, old_tick, new_tick, first_tick, last_tick\n";

    const reported = "def bad(\n" ++
        "    next_tick: \"OtherTick\",\n" ++
        "    prev_tick: \"PrevTick\" | \"OtherTick\",\n" ++
        "):\n" ++
        "    return next_tick, prev_tick\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, reported, 2);
}

test "python self attribute walrus and import order follow naming rules" {
    const quiet = "class Holder:\n    def bind(self, util):\n" ++
        "        self.maxSize = util.maxSize\n\n\n" ++
        "def walk(obj):\n    if (maxCount := obj.maxCount) is not None:\n" ++
        "        return maxCount\n    return 0\n";

    const reported = "def first():\n    from os import sep as maxWidth\n" ++
        "    maxWidth = 2\n    return maxWidth\n\n\n" ++
        "def second(obj):\n    if (maxCount := wrap(obj.maxCount)) is not None:\n" ++
        "        return maxCount\n    return 0\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_count(.python, reported, 2);
}

test "TIGER-1530 leading units report only when the rest names a quantity in that dimension" {
    const zig_quiet = "pub fn init(tb_client_out: *tb_client_t) void {\n" ++
        "    const tb_packet: u32 = 1;\n" ++
        "    _ = .{ tb_client_out, tb_packet };\n}\n";

    const go_quiet = "package main\n\nfunc run() {\n\ttb_client := new(tb_client_t)\n" ++
        "\tuse(tb_client)\n}\n";

    const python_quiet = "def resolve(tb_data, tb_offset, ns_resolver, ns_violation, " ++
        "ns_for_function):\n" ++
        "    return tb_data, tb_offset, ns_resolver, ns_violation, ns_for_function\n";

    const reported = [_][]const u8{
        "ms_elapsed",
        "ms_timeout",
        "ns_elapsed",
        "ns_latency",
        "us_delay",
        "seconds_elapsed",
        "ticks_remaining",
        "bytes_count",
        "tb_storage",
        "gb_memory_limit",
        "px_width",
    };

    const quiet = [_][]const u8{
        "tb_client",
        "tb_client_out",
        "tb_data",
        "tb_offset",
        "ns_resolver",
        "ns_violation",
        "ns_for_function",
    };

    try testing.expect_quiet(@This(), .zig, zig_quiet);
    try testing.expect_quiet(@This(), .go, go_quiet);
    try testing.expect_quiet(@This(), .python, python_quiet);

    for (reported) |name| try expect_named(name, 1);
    for (quiet) |name| try expect_named(name, 0);
}

test "TIGER-1649 unambiguous leading units always report while ambiguous prefixes stay guarded" {
    const reported = [_][]const u8{
        "seconds_late",
        "ms_spent",
        "hours_billed",
        "minutes_idle",
        "mb_downloaded",
        "gb_transferred",
        "kb_written",
        "hours_worked",
        "minutes_late",
        "bytes_a",
        "bytes_file",
        "kb_buffer",
    };

    const quiet = [_][]const u8{
        "bytes_left",
        "bytes_per_row",
        "ms_client",
        "tb_client_out",
        "ns_resolver",
    };

    for (reported) |name| try expect_named(name, 1);
    for (quiet) |name| try expect_named(name, 0);
}

test "a qualifying state is a class rather than a list" {
    const quiet = [_][]const u8{
        "bytes_committed",
        "bytes_reserved",
        "bytes_transferred",
        "count_exceeded",
        "count_rounded",
        "count_unique",
        "length_mismatch",
        "length_original",
        "length_truncated",
    };

    const reported = [_][]const u8{
        "bytes_embed",
        "bytes_feed",
        "count_rounded_items",
        "count_seed",
        "count_speed",
        "kb_written",
        "length_padded_count",
    };

    for (quiet) |name| try expect_named(name, 0);
    for (reported) |name| try expect_named(name, 1);
}

test "a time unit leading a position or a participle reports" {
    const quiet = [_][]const u8{
        "ns_end_tag",
        "ns_ordered_prefixes",
        "ns_pkg_untyped",
        "ns_resolver",
        "tb_client",
        "tb_offset",
        "us_standard",
    };

    const reported = [_][]const u8{
        "ms_downloaded_time",
        "ms_drift",
        "ms_end",
        "ms_gap",
        "ms_loop_time",
        "ms_lost",
        "ms_offset",
        "ms_overhead",
        "ms_passed",
        "ms_start",
        "ms_value",
        "ns_passed",
        "ns_start",
        "us_consumed",
        "us_start",
    };

    for (quiet) |name| try expect_named(name, 0);
    for (reported) |name| try expect_named(name, 1);
}

test "a rust pattern that names a const is judged at the const alone" {
    const source =
        \\const max_count: u32 = 3;
        \\
        \\pub fn one(x: u32) -> u32 {
        \\    match x {
        \\        max_count => 1,
        \\        min_count => min_count,
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 1, 7 }, .{ 6, 9 } });
}

test "a rust raw identifier is judged by the name after its prefix" {
    const source =
        \\pub struct Held {
        \\    pub r#max_count: u32,
        \\    pub r#count_max: u32,
        \\    pub r#type: u32,
        \\}
        \\
        \\pub fn first(r#min_len: u32) -> u32 {
        \\    r#min_len
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 2, 9 }, .{ 7, 14 } });
}

test "TIGER-1904 the word order of the names that a base class declares is quiet" {
    const python =
        \\from typing import override
        \\
        \\
        \\class Child(Base):
        \\    @override
        \\    def max_count(self, max_size):
        \\        return max_size
        \\
        \\    def max_total(self, max_width):
        \\        return max_width
        \\
    ;

    const typescript =
        \\class Child extends Base {
        \\    override maxCount = 1;
        \\    maxTotal = 2;
        \\
        \\    override maxSize(maxWidth: number): number {
        \\        return maxWidth;
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .python, python, &.{ .{ 9, 9 }, .{ 9, 25 } });
    try testing.expect_anchors(@This(), .typescript, typescript, &.{ .{ 5, 22 }, .{ 3, 5 } });
}
