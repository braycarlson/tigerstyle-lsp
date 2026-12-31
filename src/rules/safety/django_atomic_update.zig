const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const python_modules = @import("../python_modules.zig");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Imports = @import("../../linter.zig").Imports;
const Language = scylla.Language;
const NamePostings = @import("../../linter.zig").NamePostings;
const PythonAlias = scylla.python.Alias;
const PythonAssign = scylla.python.Assign;
const PythonCall = scylla.python.Call;
const PythonFunction = scylla.python.FunctionDef;
const ImportWords = @import("../python_import_words.zig");
const PythonImport = scylla.python.Import;
const PythonKind = scylla.python.Kind;
const PythonTargets = @import("../python_targets.zig");
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

const AttributeProbe = struct {
    attribute: []const u8,
    locals: ?*const LocalSources = null,
    node: PythonView,
    receiver: PythonView,
};

const LocalKind = enum {
    computed,
    direct,
    none,
};

const LocalProbe = struct {
    attribute: []const u8,
    locals: *const LocalSources,
    receiver: PythonView,
};

const AssignPair = struct { target: PythonView, value: ?PythonView };

const AssignPairs = struct {
    count: u32,
    items: [tuple_pair_max]AssignPair,

    const empty: AssignPairs = .{ .count = 0, .items = undefined };

    fn push(pairs: *AssignPairs, pair: *const AssignPair) void {
        assert(pairs.count <= tuple_pair_max);
        assert(pair.target.index() < pair.target.node_count());

        if (pairs.count == tuple_pair_max) return;

        pairs.items[pairs.count] = pair.*;
        pairs.count += 1;
    }

    fn slice(pairs: *const AssignPairs) []const AssignPair {
        assert(pairs.count <= tuple_pair_max);

        return pairs.items[0..pairs.count];
    }
};

const QuerysetKwOptions = struct {
    call_offset: u32,
    field_name: []const u8,
    queryset: PythonView,
    value: PythonView,
};

const SourceQuery = struct {
    attribute: []const u8,
    receiver: PythonView,
    until_offset: u32,
    value: PythonView,
};

const RowProbe = struct { call_offset: u32, queryset: PythonView, receiver: PythonView };
const RowRelation = enum { other, same, unnamed };

const SourceTrace = struct {
    count: u32,
    overflowed: bool,
    statements: [source_trace_max]u32,

    const empty: SourceTrace = .{ .count = 0, .overflowed = false, .statements = undefined };

    fn add(trace: *SourceTrace, statement: u32) void {
        assert(statement > 0);
        assert(trace.count <= source_trace_max);

        if (std.mem.findScalar(u32, trace.slice(), statement) != null) return;

        if (trace.count == source_trace_max) {
            trace.overflowed = true;

            return;
        }

        trace.statements[trace.count] = statement;
        trace.count += 1;
    }

    fn slice(trace: *const SourceTrace) []const u32 {
        assert(trace.count <= source_trace_max);

        return trace.statements[0..trace.count];
    }
};

const LocalSources = struct {
    count: u32,
    kinds: [local_source_max]LocalKind,
    names: [local_source_max][]const u8,

    const empty: LocalSources = .{
        .count = 0,
        .kinds = undefined,
        .names = undefined,
    };

    fn clear(sources: *LocalSources) void {
        assert(sources.count <= local_source_max);

        sources.count = 0;

        assert(sources.count == 0);
    }

    fn get(sources: *const LocalSources, name: []const u8) LocalKind {
        assert(sources.count <= local_source_max);
        assert(name.len <= std.math.maxInt(u32));

        for (sources.names[0..sources.count], sources.kinds[0..sources.count]) |held, kind| {
            if (std.mem.eql(u8, held, name)) return kind;
        }

        return .none;
    }

    fn set(sources: *LocalSources, name: []const u8, kind: LocalKind) void {
        assert(sources.count <= local_source_max);
        assert(name.len > 0);

        for (sources.names[0..sources.count], 0..) |held, index| {
            if (!std.mem.eql(u8, held, name)) continue;

            sources.kinds[index] = kind;

            return;
        }

        if (kind == .none) return;
        if (sources.count >= local_source_max) return;

        sources.names[sources.count] = name;
        sources.kinds[sources.count] = kind;
        sources.count += 1;
    }
};

const ClassInfo = struct {
    is_model: bool,
    name: []const u8,
    node: u32,
};

const CrossWorkItem = struct {
    from_buffer: [cross_file_path_max]u8,
    from_length: u16,
    target: ImportTarget,

    fn from_slice(item: *const CrossWorkItem) []const u8 {
        assert(item.from_length <= item.from_buffer.len);
        assert(item.target.symbol_length <= item.target.symbol_buffer.len);

        return item.from_buffer[0..item.from_length];
    }
};

const ExternalClassHeader = struct {
    bases: []const u8,
    body_start: u32,
};

const ExternalFile = struct {
    file_path: []const u8,
    source: []const u8,
};

const FileInfo = struct {
    class_count: u32,
    classes: [class_count_max]ClassInfo,
    copy_module_count: u32,
    copy_modules: [copy_module_max][]const u8,
    django_field_count: u32,
    django_fields: [import_name_max][]const u8,
    django_models_module_count: u32,
    django_models_modules: [user_models_max][]const u8,
    has_django_or_models_import: bool,
    model_base_count: u32,
    model_bases: [import_name_max][]const u8,
    non_django_name_count: u32,
    non_django_names: [import_name_max][]const u8,
    user_models_module_count: u32,
    user_models_modules: [user_models_max][]const u8,

    const empty: FileInfo = .{
        .class_count = 0,
        .classes = undefined,
        .copy_module_count = 0,
        .copy_modules = undefined,
        .django_field_count = 0,
        .django_fields = undefined,
        .django_models_module_count = 0,
        .django_models_modules = undefined,
        .has_django_or_models_import = false,
        .model_base_count = 0,
        .model_bases = undefined,
        .non_django_name_count = 0,
        .non_django_names = undefined,
        .user_models_module_count = 0,
        .user_models_modules = undefined,
    };

    fn class_at(file: *const FileInfo, node: u32) ?ClassInfo {
        assert(file.class_count <= class_count_max);
        assert(node < std.math.maxInt(u32));

        for (file.classes[0..file.class_count]) |entry| {
            if (entry.node == node) return entry;
        }

        return null;
    }

    fn class_named(file: *const FileInfo, name: []const u8) ?ClassInfo {
        assert(file.class_count <= class_count_max);
        assert(name.len <= std.math.maxInt(u32));

        if (name.len == 0) return null;

        for (file.classes[0..file.class_count]) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }

        return null;
    }
};

const FromImportFlags = struct {
    from_django: bool,
    from_django_fields: bool,
    from_models: bool,
    from_non_django: bool,
    is_db_models: bool,
    is_db_parent: bool,
};

const ImportTarget = struct {
    level: u32,
    module_buffer: [cross_file_path_max]u8,
    module_length: u16,
    symbol_buffer: [128]u8,
    symbol_length: u8,

    fn module_slice(target: *const ImportTarget) []const u8 {
        assert(target.module_length <= target.module_buffer.len);
        assert(target.symbol_length <= target.symbol_buffer.len);

        return target.module_buffer[0..target.module_length];
    }

    fn symbol_slice(target: *const ImportTarget) []const u8 {
        assert(target.symbol_length <= target.symbol_buffer.len);
        assert(target.module_length <= target.module_buffer.len);

        return target.symbol_buffer[0..target.symbol_length];
    }
};

const MethodContext = struct {
    class_node: ?u32,
    self_name: ?[]const u8,
};

const Outcomes = struct {
    breaks: bool = false,
    continues: bool = false,
    falls_through: bool = false,
    returns_or_raises: bool = false,

    fn merge(pair: *const struct { left: Outcomes, right: Outcomes }) Outcomes {
        const combined: Outcomes = .{
            .breaks = pair.left.breaks or pair.right.breaks,
            .continues = pair.left.continues or pair.right.continues,
            .falls_through = pair.left.falls_through or pair.right.falls_through,
            .returns_or_raises = pair.left.returns_or_raises or pair.right.returns_or_raises,
        };

        if (pair.left.falls_through) assert(combined.falls_through);
        if (pair.right.breaks) assert(combined.breaks);

        return combined;
    }
};

const ReceiverKind = enum {
    model,
    non_model,
    unknown,
};

const ReceiverNames = struct {
    count: u32,
    items: [receiver_name_max][]const u8,

    const empty: ReceiverNames = .{ .count = 0, .items = undefined };

    fn contains(names: *const ReceiverNames, needle: []const u8) bool {
        assert(names.count <= receiver_name_max);
        assert(needle.len <= std.math.maxInt(u32));

        if (needle.len == 0) return false;

        for (names.items[0..names.count]) |item| {
            if (std.mem.eql(u8, item, needle)) return true;
        }

        return false;
    }

    fn push(names: *ReceiverNames, name: []const u8) void {
        assert(names.count <= receiver_name_max);
        assert(name.len <= std.math.maxInt(u32));

        if (name.len == 0) return;
        if (names.contains(name)) return;
        if (names.count >= receiver_name_max) return;

        names.items[names.count] = name;
        names.count += 1;
    }
};

const SaveKind = enum {
    abulk_update,
    asave,
    bulk_update,
    none,
    save,
};

const SubscriptKey = union(enum) {
    integer: i64,
    name: []const u8,
    text: []const u8,
};

const Update = struct {
    attribute: []const u8,
    offset: u32,
    receiver_node: u32,
    span: Span,
    statement_node: u32,
};

const WalkOutcome = struct {
    outcomes: Outcomes,
    rebound: bool,
};

const CfgFrame = struct {
    accumulated: Outcomes,
    child: ?PythonView,
    has_else: bool,
    kind: enum { branch_union, sequence },
    node: PythonView,
};

pub const rule: Rule = .{
    .citations = &.{},
    .code = "TS061",
    .default_on = true,
    .description = "Updating a Django model counter in Python and calling save() loses " ++
        "concurrent updates; use F() or select_for_update().",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "django-atomic-update",
    .severity = .warning,
    .summary = "Use `F()` or `select_for_update()` when updating a Django counter before `save()`",
    .url = "",
};

const ancestor_depth_max: u32 = 64;
const configuration_stack_max: u32 = 32;
const class_count_max: u32 = 128;
const copy_module_max: u32 = 8;
const cross_file_hop_max: u32 = 8;
const cross_file_path_max: u32 = 512;
const cross_file_work_max: u32 = 16;
const import_name_max: u32 = 128;
const import_segment_max: u32 = 16;
const local_source_max: u32 = 32;
const quote_bytes = "\"'";
const receiver_max: u32 = 64;
const receiver_name_max: u32 = 8;
const source_trace_max: u32 = 64;
const tuple_pair_max: u32 = 16;
const unsaved_copy_hop_max: u32 = 4;
const unwrap_depth_max: u32 = 16;
const user_models_max: u32 = 32;

const django_field_exact_names = [_][]const u8{
    "ForeignKey",
    "GenericForeignKey",
    "GenericRelation",
    "ManyToManyField",
    "OneToOneField",
};

const django_model_bases = [_][]const u8{
    "AbstractBaseSession",
    "AbstractBaseUser",
    "AbstractUser",
};

const non_django_frameworks = [_][]const u8{
    "PIL",
    "attrs",
    "dataclasses",
    "marshmallow",
    "pydantic",
    "sqlalchemy",
    "sqlmodel",
};

const numeric_conversions = [_][]const u8{ "Decimal", "float", "int" };

const numeric_update_builtins = [_][]const u8{
    "abs",
    "max",
    "min",
    "pow",
    "round",
    "sum",
};

const queryset_chain_methods = [_][]const u8{
    "alias",
    "all",
    "annotate",
    "complex_filter",
    "defer",
    "distinct",
    "exclude",
    "extra",
    "filter",
    "none",
    "only",
    "order_by",
    "prefetch_related",
    "reverse",
    "select_related",
    "using",
};

const queryset_key_names = [_][]const u8{
    "id",
    "id__exact",
    "id__in",
    "pk",
    "pk__exact",
    "pk__in",
};

const queryset_manager_names = [_][]const u8{
    "_base_manager",
    "_default_manager",
    "objects",
};

pub fn run(context: *const Context, sink: *Sink) void {
    if (context.front.language != .python) return;

    var file = FileInfo.empty;

    collect_imports(context, &file);

    if (file.has_django_or_models_import) {
        collect_classes(context, &file);
    } else {
        if (context.imports == null) return;
        if (context.front.nodes_of(.@"struct").len == 0) return;

        collect_classes(context, &file);

        var any_model = false;

        for (file.classes[0..file.class_count]) |entry| {
            if (entry.is_model) {
                any_model = true;

                break;
            }
        }

        if (!any_model) return;

        file.has_django_or_models_import = true;
    }

    var functions = context.views(.function);

    for (0..functions.remaining) |_| {
        const function = functions.next() orelse break;

        assert(function.category() == .function);

        check_function(context, &file, function, sink);
    }
}

fn collect_imports(context: *const Context, file: *FileInfo) void {
    assert(context.front.language == .python);
    assert(file.class_count == 0);

    var imports = context.views(.import);

    for (0..imports.remaining) |_| {
        const view = imports.next() orelse break;
        const import_node = view.python.as_import() orelse continue;

        if (import_node.view.kind() == .import) {
            record_plain_import(context, import_node, file);
        } else {
            record_from_import(context, import_node, file);
        }
    }
}

fn record_plain_import(context: *const Context, import_node: PythonImport, file: *FileInfo) void {
    assert(context.front.language == .python);
    assert(import_node.view.kind() == .import);
    assert(file.class_count == 0);

    var aliases = import_node.aliases();

    for (0..aliases.remaining) |_| {
        const alias = aliases.next() orelse break;
        var storage: [import_segment_max]Span = undefined;
        var spans: scylla.ArrayType(Span) = .init_storage(&storage);

        alias.name_segments(&spans) catch |err| switch (err) {
            error.Truncated => {},
        };

        const slice = spans.const_slice();
        if (slice.len == 0) continue;

        const first = context.span_text(slice[0]);
        const name_last = context.span_text(slice[slice.len - 1]);
        const asname = alias_asname_identifier(alias);

        const bound = if (asname) |token|
            context.front_text(token)
        else
            first;

        if (std.mem.eql(u8, first, "django")) file.has_django_or_models_import = true;
        if (spans_contain(context, slice, "models")) file.has_django_or_models_import = true;

        if (std.mem.eql(u8, name_last, "models")) {
            if (is_django_db_models_path(context, slice)) {
                if (asname != null) {
                    push_name(
                        user_models_max,
                        &file.django_models_modules,
                        &file.django_models_module_count,
                        bound,
                    );
                }
            } else {
                const binds_models = asname != null or slice.len == 1;

                if (binds_models) {
                    push_name(
                        user_models_max,
                        &file.user_models_modules,
                        &file.user_models_module_count,
                        bound,
                    );
                }
            }
        }

        if (slice.len == 1) {
            if (std.mem.eql(u8, first, "copy")) {
                push_name(copy_module_max, &file.copy_modules, &file.copy_module_count, bound);
            }
        }

        if (scan.word_in(&non_django_frameworks, first)) {
            push_name(import_name_max, &file.non_django_names, &file.non_django_name_count, bound);
        }
    }
}

fn record_from_import(context: *const Context, import_node: PythonImport, file: *FileInfo) void {
    assert(context.front.language == .python);
    assert(import_node.view.kind() == .import_from);
    assert(file.class_count == 0);

    var storage: [import_segment_max]Span = undefined;
    var spans: scylla.ArrayType(Span) = .init_storage(&storage);

    import_node.module_segments(&spans) catch |err| switch (err) {
        error.Truncated => {},
    };

    const slice = spans.const_slice();
    const from_django = slice.len > 0 and std.mem.eql(u8, context.span_text(slice[0]), "django");
    const from_models = spans_contain(context, slice, "models");
    const from_non_django = slice.len > 0 and
        scan.word_in(&non_django_frameworks, context.span_text(slice[0]));

    if (from_django) file.has_django_or_models_import = true;
    if (from_models) file.has_django_or_models_import = true;

    const flags: FromImportFlags = .{
        .from_django = from_django,
        .from_django_fields = from_django and spans_contain(context, slice, "fields"),
        .from_models = from_models,
        .from_non_django = from_non_django,
        .is_db_models = is_django_db_models_path(context, slice),
        .is_db_parent = is_django_db_parent(context, slice, from_django),
    };

    var aliases = import_node.aliases();

    for (0..aliases.remaining) |_| {
        const alias = aliases.next() orelse break;
        const original_token = alias.view.token_first(.identifier) orelse continue;
        const original = context.front_text(original_token);

        const bound = if (alias_asname_identifier(alias)) |token|
            context.front_text(token)
        else
            original;

        record_from_alias(&flags, &.{ .bound = bound, .original = original }, file);
    }
}

fn record_from_alias(
    flags: *const FromImportFlags,
    options: *const struct { bound: []const u8, original: []const u8 },
    file: *FileInfo,
) void {
    assert(options.original.len > 0);
    assert(options.bound.len > 0);
    assert(file.model_base_count <= import_name_max);
    assert(file.non_django_name_count <= import_name_max);
    assert(file.user_models_module_count <= user_models_max);
    if (flags.is_db_models) assert(flags.from_django);
    if (flags.is_db_parent) assert(flags.from_django);

    record_from_field_alias(
        flags,
        &.{ .bound = options.bound, .original = options.original },
        file,
    );

    if (flags.from_models) {
        if (flags.is_db_models) {
            if (!is_model_type_name(options.original)) return;
        }

        push_name(import_name_max, &file.model_bases, &file.model_base_count, options.bound);

        return;
    }

    if (flags.from_django) {
        if (is_model_type_name(options.original)) {
            push_name(import_name_max, &file.model_bases, &file.model_base_count, options.bound);
        }

        return;
    }

    if (flags.from_non_django) {
        push_name(
            import_name_max,
            &file.non_django_names,
            &file.non_django_name_count,
            options.bound,
        );
    }
}

fn record_from_field_alias(
    flags: *const FromImportFlags,
    options: *const struct { bound: []const u8, original: []const u8 },
    file: *FileInfo,
) void {
    assert(options.original.len > 0);
    assert(options.bound.len > 0);

    if (std.mem.eql(u8, options.original, "models")) {
        file.has_django_or_models_import = true;

        if (flags.is_db_parent) {
            push_name(
                user_models_max,
                &file.django_models_modules,
                &file.django_models_module_count,
                options.bound,
            );
        } else {
            push_name(
                user_models_max,
                &file.user_models_modules,
                &file.user_models_module_count,
                options.bound,
            );
        }
    }

    if (flags.from_django) {
        if (std.mem.eql(u8, options.original, "fields")) {
            push_name(
                user_models_max,
                &file.django_models_modules,
                &file.django_models_module_count,
                options.bound,
            );
        }
    }

    const from_field_module = if (flags.is_db_models) true else flags.from_django_fields;

    if (from_field_module) {
        if (is_django_field_name(options.original)) {
            push_name(
                import_name_max,
                &file.django_fields,
                &file.django_field_count,
                options.bound,
            );
        }
    }
}

fn collect_classes(context: *const Context, file: *FileInfo) void {
    assert(context.front.language == .python);
    assert(file.class_count == 0);

    var classes = context.views(.@"struct");

    for (0..classes.remaining) |_| {
        const class_view = classes.next() orelse break;
        const class_def = class_view.python.as_class() orelse continue;
        const name_token = class_def.name_token() orelse continue;
        if (file.class_count >= class_count_max) break;

        file.classes[file.class_count] = .{
            .is_model = false,
            .name = context.front_text(name_token),
            .node = class_view.index(),
        };

        file.class_count += 1;
    }

    for (file.classes[0..file.class_count]) |*entry| {
        if (class_has_direct_model_base(context, file, entry.node)) {
            entry.is_model = true;

            continue;
        }

        if (class_declares_model_field(context, file, entry.node)) {
            entry.is_model = true;

            continue;
        }

        if (class_has_imported_model_base(context, file, entry.node)) entry.is_model = true;
    }

    for (0..file.class_count) |_| {
        var changed = false;

        for (file.classes[0..file.class_count]) |*entry| {
            if (entry.is_model) continue;
            if (!class_inherits_local_model(context, file, entry.node)) continue;

            entry.is_model = true;
            changed = true;
        }

        if (!changed) break;
    }
}

fn class_has_direct_model_base(context: *const Context, file: *const FileInfo, node: u32) bool {
    assert(context.front.language == .python);
    assert(node < context.front.node_count());
    assert(file.class_count <= class_count_max);

    const class_def = context.view(node).python.as_class() orelse return false;
    var bases = class_def.bases();

    for (0..bases.remaining) |_| {
        const base = unwrap_base(bases.next() orelse break);
        if (base_is_direct_model(context, file, base)) return true;
    }

    return false;
}

fn base_is_direct_model(context: *const Context, file: *const FileInfo, base: PythonView) bool {
    assert(context.front.language == .python);
    assert(base.index() < base.node_count());
    assert(file.class_count <= class_count_max);

    if (base.kind() == .name_node) {
        const token = base.token_first(.identifier) orelse return false;
        const name = context.front_text(token);
        if (file.class_named(name) != null) return false;
        if (list_contains(file.non_django_names[0..file.non_django_name_count], name)) return false;
        if (list_contains(file.model_bases[0..file.model_base_count], name)) return true;

        return is_model_type_name(name);
    }

    if (base.kind() != .attribute) return false;

    const token_last = base.token_first(.identifier) orelse return false;
    const name_last = context.front_text(token_last);
    var current = unwrap_parens(base.child_first() orelse return false);
    var has_user_models_segment = false;

    for (0..unwrap_depth_max) |_| {
        if (current.kind() == .name_node) {
            const root_token = current.token_first(.identifier) orelse return false;
            const root_name = context.front_text(root_token);

            if (list_contains(file.non_django_names[0..file.non_django_name_count], root_name)) {
                return false;
            }

            if (scan.word_in(&non_django_frameworks, root_name)) return false;
            if (is_model_type_name(name_last)) return true;

            if (list_contains(
                file.user_models_modules[0..file.user_models_module_count],
                root_name,
            )) {
                return true;
            }

            return has_user_models_segment;
        }

        if (current.kind() != .attribute) return false;

        const segment_token = current.token_first(.identifier) orelse return false;
        const segment = context.front_text(segment_token);
        const child = unwrap_parens(current.child_first() orelse return false);

        if (std.mem.eql(u8, segment, "models")) {
            if (!node_ends_with_name(context, child, "db")) has_user_models_segment = true;
        }

        current = child;
    }

    return false;
}

fn is_django_field_name(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    if (name.len == 0) return false;
    if (std.mem.endsWith(u8, name, "Field")) return true;
    return scan.word_in(&django_field_exact_names, name);
}

fn class_declares_model_field(context: *const Context, file: *const FileInfo, node: u32) bool {
    assert(context.front.language == .python);
    assert(node < context.front.node_count());
    assert(file.class_count <= class_count_max);

    const class_def = context.view(node).python.as_class() orelse return false;
    const body = class_def.body() orelse return false;
    var statements = body.children();

    for (0..statements.remaining) |_| {
        const statement = statements.next() orelse break;

        if (statement.kind() == .class_def) {
            if (file.has_django_or_models_import) {
                if (meta_sets_proxy(context, statement)) {
                    return !class_has_non_django_base(context, file, class_def);
                }
            }

            continue;
        }

        const assign = statement.as_assign() orelse continue;
        const value = assign.value() orelse continue;
        if (expression_is_django_field_call(context, file, value)) return true;
    }

    return false;
}

fn meta_sets_proxy(context: *const Context, class_view: PythonView) bool {
    assert(context.front.language == .python);
    assert(class_view.kind() == .class_def);

    const class_def = class_view.as_class() orelse return false;
    const name_token = class_def.name_token() orelse return false;
    if (!std.mem.eql(u8, context.front_text(name_token), "Meta")) return false;

    const body = class_def.body() orelse return false;
    var statements = body.children();

    for (0..statements.remaining) |_| {
        const assign = (statements.next() orelse break).as_assign() orelse continue;
        var targets = assign.targets();
        const target = unwrap_parens(targets.next() orelse continue);
        if (target.kind() != .name_node) continue;

        const target_token = target.token_first(.identifier) orelse continue;
        if (!std.mem.eql(u8, context.front_text(target_token), "proxy")) continue;

        const value = unwrap_parens(assign.value() orelse continue);
        if (is_constant_token(value, .true_keyword)) return true;
    }

    return false;
}

fn class_has_non_django_base(
    context: *const Context,
    file: *const FileInfo,
    class_def: scylla.python.ClassDef,
) bool {
    assert(context.front.language == .python);
    assert(file.non_django_name_count <= import_name_max);

    var bases = class_def.bases();

    for (0..bases.remaining) |_| {
        const base = unwrap_base(bases.next() orelse break);
        const root = path_root_name(context, base) orelse continue;
        if (list_contains(file.non_django_names[0..file.non_django_name_count], root)) return true;
        if (scan.word_in(&non_django_frameworks, root)) return true;
    }

    return false;
}

fn expression_is_django_field_call(
    context: *const Context,
    file: *const FileInfo,
    value: PythonView,
) bool {
    assert(context.front.language == .python);
    assert(value.index() < value.node_count());

    const call = unwrap_parens(value).as_call() orelse return false;
    const callee = unwrap_parens(call.callee() orelse return false);

    if (callee.kind() == .name_node) {
        const token = callee.token_first(.identifier) orelse return false;
        const name = context.front_text(token);
        return list_contains(file.django_fields[0..file.django_field_count], name);
    }

    if (callee.kind() != .attribute) return false;

    const field_token = callee.token_first(.identifier) orelse return false;
    if (!is_django_field_name(context.front_text(field_token))) return false;

    const owner = unwrap_parens(callee.child_first() orelse return false);
    const root = path_root_name(context, owner) orelse return false;
    if (list_contains(file.non_django_names[0..file.non_django_name_count], root)) return false;
    if (scan.word_in(&non_django_frameworks, root)) return false;

    if (list_contains(
        file.django_models_modules[0..file.django_models_module_count],
        root,
    )) return true;

    const owner_leaf = path_last_segment(context, owner) orelse return false;
    return file.has_django_or_models_import and std.mem.eql(u8, owner_leaf, "models");
}

fn class_has_imported_model_base(context: *const Context, file: *const FileInfo, node: u32) bool {
    assert(context.front.language == .python);
    assert(node < context.front.node_count());

    const imports = context.imports orelse return false;
    if (context.path.len == 0) return false;

    var from_buffer: [cross_file_path_max]u8 = undefined;
    const from_path = decode_context_path(imports, context.path, &from_buffer) orelse return false;
    const class_def = context.view(node).python.as_class() orelse return false;
    var bases = class_def.bases();

    for (0..bases.remaining) |_| {
        const base = unwrap_base(bases.next() orelse break);
        var target: ImportTarget = undefined;
        if (!find_context_base_import(context, file, base, &target)) continue;
        if (resolve_target_is_model(imports, from_path, &target)) return true;
    }

    return false;
}

fn decode_context_path(
    imports: *Imports,
    raw_path: []const u8,
    buffer: *[cross_file_path_max]u8,
) ?[]const u8 {
    assert(raw_path.len > 0);
    assert(buffer.len == cross_file_path_max);

    const decoded: []const u8 = blk: {
        scylla.uri.decode(&imports.located, raw_path) catch |err| switch (err) {
            error.Overflow => return null,
            error.SchemeNotFile => break :blk raw_path,
        };

        break :blk imports.located.const_slice();
    };

    if (decoded.len == 0) return null;
    if (decoded.len > buffer.len) return null;

    @memcpy(buffer[0..decoded.len], decoded);

    return buffer[0..decoded.len];
}

fn find_context_base_import(
    context: *const Context,
    file: *const FileInfo,
    base: PythonView,
    out: *ImportTarget,
) bool {
    assert(context.front.language == .python);
    assert(base.index() < base.node_count());

    if (base.kind() == .name_node) {
        const token = base.token_first(.identifier) orelse return false;
        const name = context.front_text(token);
        if (file.class_named(name) != null) return false;
        if (list_contains(file.non_django_names[0..file.non_django_name_count], name)) return false;

        return find_import_for_name(context, &.{ .lookup = name, .member = "" }, out);
    }

    if (base.kind() != .attribute) return false;

    const class_token = base.token_first(.identifier) orelse return false;
    const class_name = context.front_text(class_token);
    const owner = unwrap_parens(base.child_first() orelse return false);
    const root = path_root_name(context, owner) orelse return false;
    if (list_contains(file.non_django_names[0..file.non_django_name_count], root)) return false;
    if (scan.word_in(&non_django_frameworks, root)) return false;

    return find_import_for_name(context, &.{ .lookup = root, .member = class_name }, out);
}

fn find_import_for_name(
    context: *const Context,
    options: *const struct { lookup: []const u8, member: []const u8 },
    out: *ImportTarget,
) bool {
    assert(context.front.language == .python);
    assert(options.lookup.len > 0);
    assert(options.member.len <= std.math.maxInt(u32));

    var imports: ImportWords = .of(context, options.lookup);

    for (0..imports.words.remaining()) |_| {
        const import_node = imports.next_statement() orelse return false;

        if (import_node.view.kind() == .import_from) {
            if (match_from_import_target(
                context,
                import_node,
                &.{ .lookup = options.lookup, .member = options.member },
                out,
            )) return true;
        } else if (options.member.len > 0) {
            if (match_plain_import_target(
                context,
                import_node,
                &.{ .lookup = options.lookup, .member = options.member },
                out,
            )) return true;
        } else {}
    }

    return false;
}

fn match_from_import_target(
    context: *const Context,
    import_node: PythonImport,
    options: *const struct { lookup: []const u8, member: []const u8 },
    out: *ImportTarget,
) bool {
    assert(import_node.view.kind() == .import_from);
    assert(options.lookup.len > 0);
    assert(options.member.len <= std.math.maxInt(u32));

    var module_storage: [import_segment_max]Span = undefined;
    var module_spans: scylla.ArrayType(Span) = .init_storage(&module_storage);

    import_node.module_segments(&module_spans) catch |err| switch (err) {
        error.Truncated => return false,
    };

    var aliases = import_node.aliases();

    for (0..aliases.remaining) |_| {
        const alias = aliases.next() orelse break;
        if (alias.is_wildcard()) continue;

        const original_token = alias.view.token_first(.identifier) orelse continue;
        const original = context.front_text(original_token);

        const bound = if (alias_asname_identifier(alias)) |token|
            context.front_text(token)
        else
            original;

        if (!std.mem.eql(u8, bound, options.lookup)) continue;

        if (options.member.len == 0) {
            return build_import_target(
                import_node.level(),
                module_spans.const_slice(),
                &.{ .extra = "", .source = context.source, .symbol = original },
                out,
            );
        }

        return build_import_target(
            import_node.level(),
            module_spans.const_slice(),
            &.{ .extra = original, .source = context.source, .symbol = options.member },
            out,
        );
    }

    return false;
}

fn match_plain_import_target(
    context: *const Context,
    import_node: PythonImport,
    options: *const struct { lookup: []const u8, member: []const u8 },
    out: *ImportTarget,
) bool {
    assert(import_node.view.kind() == .import);
    assert(options.lookup.len > 0);
    assert(options.member.len > 0);

    var aliases = import_node.aliases();

    for (0..aliases.remaining) |_| {
        const alias = aliases.next() orelse break;
        var storage: [import_segment_max]Span = undefined;
        var spans: scylla.ArrayType(Span) = .init_storage(&storage);

        alias.name_segments(&spans) catch |err| switch (err) {
            error.Truncated => continue,
        };

        const slice = spans.const_slice();
        if (slice.len == 0) continue;

        const bound = if (alias_asname_identifier(alias)) |token|
            context.front_text(token)
        else
            context.span_text(slice[0]);

        if (!std.mem.eql(u8, bound, options.lookup)) continue;

        return build_import_target(
            0,
            slice,
            &.{ .extra = "", .source = context.source, .symbol = options.member },
            out,
        );
    }

    return false;
}

fn build_import_target(
    level: u32,
    segments: []const Span,
    options: *const struct { extra: []const u8, source: []const u8, symbol: []const u8 },
    out: *ImportTarget,
) bool {
    assert(options.source.len <= std.math.maxInt(u32));
    assert(level <= options.source.len);
    assert(options.extra.len <= options.source.len);
    assert(options.symbol.len > 0);
    assert(segments.len <= import_segment_max);

    if (level > cross_file_path_max) return false;
    if (options.symbol.len > out.symbol_buffer.len) return false;

    var length: usize = 0;

    for (segments) |segment| {
        const text = segment.text(options.source);
        if (length > 0) {
            if (length + 1 > out.module_buffer.len) return false;

            out.module_buffer[length] = '.';
            length += 1;
        }

        if (length + text.len > out.module_buffer.len) return false;

        @memcpy(out.module_buffer[length .. length + text.len], text);
        length += text.len;
    }

    if (options.extra.len > 0) {
        if (length > 0) {
            if (length + 1 > out.module_buffer.len) return false;

            out.module_buffer[length] = '.';
            length += 1;
        }

        if (length + options.extra.len > out.module_buffer.len) return false;

        @memcpy(out.module_buffer[length .. length + options.extra.len], options.extra);
        length += options.extra.len;
    }

    if (length == 0) return false;

    out.level = level;
    out.module_length = @intCast(length);
    @memcpy(out.symbol_buffer[0..options.symbol.len], options.symbol);
    out.symbol_length = @intCast(options.symbol.len);

    return true;
}

fn resolve_target_is_model(
    imports: *Imports,
    from_initial: []const u8,
    target_initial: *const ImportTarget,
) bool {
    assert(from_initial.len > 0);
    assert(target_initial.symbol_length > 0);

    return resolve_target_model_kind(imports, from_initial, target_initial) == .model;
}

fn resolve_target_model_kind(
    imports: *Imports,
    from_initial: []const u8,
    target_initial: *const ImportTarget,
) ReceiverKind {
    assert(from_initial.len > 0);
    assert(target_initial.symbol_length > 0);
    assert(target_initial.level <= cross_file_path_max);

    if (from_initial.len > cross_file_path_max) return .unknown;

    var work: [cross_file_work_max]CrossWorkItem = undefined;
    var head: u32 = 0;
    var tail: u32 = 1;
    var located_class = false;
    var unresolved_models = false;

    @memcpy(work[0].from_buffer[0..from_initial.len], from_initial);
    work[0].from_length = @intCast(from_initial.len);
    work[0].target = target_initial.*;

    for (0..cross_file_hop_max) |_| {
        if (head >= tail) break;

        const item = work[head];

        head += 1;

        var file_buffer: [cross_file_path_max]u8 = undefined;

        const resolved = python_modules.file_consulted(
            imports,
            &.{
                .from_file = item.from_slice(),
                .level = item.target.level,
                .module = item.target.module_slice(),
            },
            &file_buffer,
        ) orelse {
            if (target_is_models_module(&item.target)) unresolved_models = true;

            continue;
        };

        const body = read_external_source(imports, resolved) orelse continue;

        if (inspect_external_class(
            &.{ .class_name = item.target.symbol_slice(), .file_path = resolved, .source = body },
            &work,
            &tail,
            &located_class,
        )) return .model;
    }

    if (unresolved_models) return .model;
    if (located_class) return .non_model;
    return .unknown;
}

fn read_external_source(imports: *Imports, resolved: []const u8) ?[]const u8 {
    assert(resolved.len > 0);
    assert(imports.source.len > 0);

    imports.parsed.clear();
    imports.source_length = 0;
    imports.consulted = true;

    const body = std.Io.Dir.cwd().readFile(
        imports.io,
        resolved,
        imports.source,
    ) catch |err| switch (scylla.path.system_error_of(err)) {
        error.AccessDenied,
        error.FileNotFound,
        error.IsDirectory,
        error.NameTooLong,
        error.NotDirectory,
        error.PathNotFound,
        error.PermissionDenied,
        error.SymlinkLoop,
        error.Unexpected,
        => return null,
    };

    if (body.len == imports.source.len) return null;
    return body;
}

fn target_is_models_module(target: *const ImportTarget) bool {
    assert(target.module_length <= target.module_buffer.len);
    assert(target.symbol_length <= target.symbol_buffer.len);

    const symbol = target.symbol_slice();
    if (std.mem.eql(u8, symbol, "Model")) return true;
    if (scan.word_in(&django_model_bases, symbol)) return true;

    const module = target.module_slice();
    if (std.mem.eql(u8, module, "models")) return true;
    if (std.mem.startsWith(u8, module, "models.")) return true;
    if (std.mem.endsWith(u8, module, ".models")) return true;
    return std.mem.find(u8, module, ".models.") != null;
}

fn inspect_external_class(
    options: *const struct { class_name: []const u8, file_path: []const u8, source: []const u8 },
    work: *[cross_file_work_max]CrossWorkItem,
    tail: *u32,
    located_class: *bool,
) bool {
    assert(options.source.len <= std.math.maxInt(u32));
    assert(options.file_path.len > 0);
    assert(options.class_name.len > 0);

    const file: ExternalFile = .{ .file_path = options.file_path, .source = options.source };
    const has_django = std.mem.find(u8, options.source, "django") != null;
    var local_queue: [cross_file_work_max][]const u8 = undefined;
    var local_head: u32 = 0;
    var local_tail: u32 = 1;

    local_queue[0] = options.class_name;

    for (0..cross_file_work_max) |_| {
        if (local_head >= local_tail) break;

        const wanted = local_queue[local_head];

        local_head += 1;

        const header = find_external_class_header(&.{
            .class_name = wanted,
            .source = options.source,
        }) orelse {
            enqueue_external_import(&file, wanted, work, tail);

            continue;
        };

        located_class.* = true;

        if (has_django) {
            if (external_body_has_model_field(options.source, header.body_start)) return true;
        }

        var bases = std.mem.splitScalar(u8, header.bases, ',');

        for (0..16) |_| {
            const raw_base = bases.next() orelse break;
            const base = trim_external_base(raw_base);
            if (base.len == 0) continue;

            if (external_base_is_django_model(
                &.{ .base = base, .source = options.source },
                has_django,
            )) return true;

            if (std.mem.findScalarLast(u8, base, '.') == null) {
                if (find_external_class_header(&.{
                    .class_name = base,
                    .source = options.source,
                }) != null) {
                    push_external_local(&local_queue, &local_tail, base);

                    continue;
                }
            }

            enqueue_external_import(&file, base, work, tail);
        }
    }

    return false;
}

fn external_base_is_django_model(
    options: *const struct { base: []const u8, source: []const u8 },
    has_django: bool,
) bool {
    assert(options.source.len <= std.math.maxInt(u32));
    assert(options.base.len > 0);

    if (!has_django) return false;

    const dot = std.mem.findScalarLast(u8, options.base, '.');
    const leaf = if (dot) |position| options.base[position + 1 ..] else options.base;
    if (!is_model_type_name(leaf)) return false;
    return !external_base_is_non_django(&.{ .base = options.base, .source = options.source });
}

fn push_external_local(
    local_queue: *[cross_file_work_max][]const u8,
    local_tail: *u32,
    leaf: []const u8,
) void {
    assert(local_tail.* <= cross_file_work_max);
    assert(leaf.len > 0);

    if (local_tail.* >= cross_file_work_max) return;
    if (list_contains(local_queue[0..local_tail.*], leaf)) return;

    local_queue[local_tail.*] = leaf;
    local_tail.* += 1;
}

fn find_external_class_header(
    options: *const struct { class_name: []const u8, source: []const u8 },
) ?ExternalClassHeader {
    assert(options.class_name.len > 0);
    assert(options.source.len <= std.math.maxInt(u32));

    var line_start: usize = 0;

    for (0..options.source.len + 1) |_| {
        if (line_start >= options.source.len) break;

        const line_end = std.mem.findScalarPos(
            u8,
            options.source,
            line_start,
            '\n',
        ) orelse options.source.len;

        const line = options.source[line_start..line_end];

        line_start = if (line_end < options.source.len) line_end + 1 else options.source.len;

        if (!std.mem.startsWith(u8, line, "class ")) continue;

        const after = line[6..];
        if (!std.mem.startsWith(u8, after, options.class_name)) continue;

        const rest = std.mem.trimStart(u8, after[options.class_name.len..], " \t");
        if (rest.len == 0) continue;
        if (rest[0] == ':') return .{ .bases = "", .body_start = @intCast(line_start) };
        if (rest[0] != '(') continue;

        const close = std.mem.findScalar(u8, rest[1..], ')') orelse continue;

        return .{ .bases = rest[1 .. 1 + close], .body_start = @intCast(line_start) };
    }

    return null;
}

fn external_body_has_model_field(source: []const u8, body_start: usize) bool {
    assert(body_start <= source.len);
    assert(source.len <= std.math.maxInt(u32));

    var line_start = body_start;

    for (0..source.len + 1) |_| {
        if (line_start >= source.len) break;

        const line_end = std.mem.findScalarPos(u8, source, line_start, '\n') orelse source.len;
        const raw = source[line_start..line_end];

        line_start = if (line_end < source.len) line_end + 1 else source.len;

        const trimmed = scan.trim_ascii(raw);
        if (trimmed.len == 0) continue;
        if (trimmed[0] == '#') continue;

        switch (raw[0]) {
            ' ', '\t' => {},
            else => break,
        }

        if (std.mem.find(u8, trimmed, "models.") != null) {
            if (std.mem.find(u8, trimmed, "Field(") != null) return true;
            if (std.mem.find(u8, trimmed, "ForeignKey(") != null) return true;
        }
    }

    return false;
}

fn trim_external_base(raw: []const u8) []const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    var base = scan.trim_ascii(raw);
    if (std.mem.findScalar(u8, base, '=')) |_| return "";
    if (std.mem.findScalar(u8, base, '[')) |position| base = scan.trim_ascii(base[0..position]);

    assert(base.len <= raw.len);

    return base;
}

fn external_base_is_non_django(
    options: *const struct { base: []const u8, source: []const u8 },
) bool {
    assert(options.base.len > 0);
    assert(options.source.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalar(u8, options.base, '.');
    const root = if (dot) |position| options.base[0..position] else options.base;
    if (scan.word_in(&non_django_frameworks, root)) return true;

    for (non_django_frameworks) |framework| {
        if (std.mem.find(u8, options.source, framework) == null) continue;

        var line_start: usize = 0;

        for (0..options.source.len + 1) |_| {
            if (line_start >= options.source.len) break;

            const line_end = std.mem.findScalarPos(
                u8,
                options.source,
                line_start,
                '\n',
            ) orelse options.source.len;

            const line = scan.trim_ascii(options.source[line_start..line_end]);

            line_start = if (line_end < options.source.len) line_end + 1 else options.source.len;

            const is_import = if (std.mem.startsWith(u8, line, "from "))
                true
            else
                std.mem.startsWith(u8, line, "import ");

            if (!is_import) continue;
            if (std.mem.find(u8, line, framework) == null) continue;
            if (std.mem.find(u8, line, root) != null) return true;
        }
    }

    return false;
}

fn enqueue_external_import(
    file: *const ExternalFile,
    base: []const u8,
    work: *[cross_file_work_max]CrossWorkItem,
    tail: *u32,
) void {
    assert(file.source.len <= std.math.maxInt(u32));
    assert(file.file_path.len > 0);
    assert(base.len > 0);
    assert(tail.* <= cross_file_work_max);

    if (tail.* >= cross_file_work_max) return;
    if (file.file_path.len > cross_file_path_max) return;

    const dot = std.mem.findScalarLast(u8, base, '.');
    const lookup = if (dot) |position| base[0..position] else base;
    const member = if (dot) |position| base[position + 1 ..] else "";
    if (lookup.len == 0) return;

    var line_start: usize = 0;

    for (0..file.source.len + 1) |_| {
        if (line_start >= file.source.len) break;

        const line_end = std.mem.findScalarPos(
            u8,
            file.source,
            line_start,
            '\n',
        ) orelse file.source.len;

        const line = scan.trim_ascii(file.source[line_start..line_end]);

        line_start = if (line_end < file.source.len) line_end + 1 else file.source.len;

        if (!std.mem.startsWith(u8, line, "from ")) continue;

        const imp_position = std.mem.find(u8, line, " import ") orelse continue;
        const raw_module = scan.trim_ascii(line[5..imp_position]);
        const imported_list = line[imp_position + 8 ..];
        var level: u32 = 0;

        for (raw_module) |byte| {
            if (byte != '.') break;

            level += 1;
        }

        if (level > cross_file_path_max) continue;

        if (enqueue_from_import_list(
            &.{
                .level = level,
                .lookup = lookup,
                .member = member,
                .module_name = raw_module[level..],
            },
            &.{ .file_path = file.file_path, .imported_list = imported_list },
            work,
            tail,
        )) return;
    }
}

fn enqueue_from_import_list(
    specification: *const struct {
        level: u32,
        lookup: []const u8,
        member: []const u8,
        module_name: []const u8,
    },
    options: *const struct {
        file_path: []const u8,
        imported_list: []const u8,
    },
    work: *[cross_file_work_max]CrossWorkItem,
    tail: *u32,
) bool {
    assert(options.file_path.len <= cross_file_path_max);
    assert(specification.level <= cross_file_path_max);
    assert(specification.lookup.len > 0);
    assert(tail.* < cross_file_work_max);

    var parts = std.mem.splitScalar(u8, options.imported_list, ',');

    for (0..16) |_| {
        const entry = scan.trim_ascii(parts.next() orelse break);
        if (entry.len == 0) continue;

        const as_position = std.mem.find(u8, entry, " as ");
        const original = scan.trim_ascii(if (as_position) |position| entry[0..position] else entry);

        const bound = scan.trim_ascii(if (as_position) |position|
            entry[position + 4 ..]
        else
            entry);

        if (!std.mem.eql(u8, bound, specification.lookup)) continue;

        const target_module = mod: {
            if (specification.member.len == 0) break :mod specification.module_name;
            if (specification.module_name.len == 0) break :mod original;
            break :mod specification.module_name;
        };

        const target_symbol = if (specification.member.len > 0) specification.member else original;
        var item: CrossWorkItem = undefined;
        if (target_module.len == 0) return true;
        if (target_module.len > item.target.module_buffer.len) return true;
        if (target_symbol.len == 0) return true;
        if (target_symbol.len > item.target.symbol_buffer.len) return true;

        @memcpy(item.from_buffer[0..options.file_path.len], options.file_path);
        item.from_length = @intCast(options.file_path.len);
        item.target.level = specification.level;
        @memcpy(item.target.module_buffer[0..target_module.len], target_module);
        item.target.module_length = @intCast(target_module.len);
        @memcpy(item.target.symbol_buffer[0..target_symbol.len], target_symbol);
        item.target.symbol_length = @intCast(target_symbol.len);

        work[tail.*] = item;
        tail.* += 1;

        return true;
    }

    return false;
}

fn class_inherits_local_model(context: *const Context, file: *const FileInfo, node: u32) bool {
    assert(context.front.language == .python);
    assert(node < context.front.node_count());
    assert(file.class_count <= class_count_max);

    const class_def = context.view(node).python.as_class() orelse return false;
    var bases = class_def.bases();

    for (0..bases.remaining) |_| {
        const base = unwrap_base(bases.next() orelse break);
        if (base.kind() != .name_node) continue;

        const token = base.token_first(.identifier) orelse continue;
        const parent = file.class_named(context.front_text(token)) orelse continue;
        if (parent.is_model) return true;
    }

    return false;
}

fn check_function(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    sink: *Sink,
) void {
    assert(function.category() == .function);
    assert(function.span().end() <= context.source.len);
    assert(file.class_count <= class_count_max);

    const tokens = context.tokens_in(function.span());
    if (tokens.len == 0) return;
    if (function_holds_lock(context, tokens)) return;

    const method = method_context(context, function);

    check_queryset_updates(context, file, function, &method, sink);

    var updates: [receiver_max]Update = undefined;
    var update_count: u32 = 0;

    collect_updates(context, function, &updates, &update_count);

    if (update_count == 0) return;

    var reported: [receiver_max]u32 = undefined;
    var reported_count: u32 = 0;

    for (updates[0..update_count]) |*update| {
        if (offset_listed(reported[0..reported_count], update.span.offset)) continue;
        if (receiver_kind(context, file, function, &method, update) == .non_model) continue;
        if (created_locally(context, function, update)) continue;

        const save_kind = saved_after(context, file, function, &method, update);

        report_save_kind(sink, update.span, save_kind);

        if (save_kind != .none) {
            if (reported_count < receiver_max) {
                reported[reported_count] = update.span.offset;
                reported_count += 1;
            }
        }
    }
}

fn report_save_kind(sink: *Sink, span: Span, save_kind: SaveKind) void {
    assert(span.length > 0);

    const text: []const u8 = switch (save_kind) {
        .none => return,
        .save => "the attribute is updated in Python before save(); use F() or " ++
            "select_for_update() to prevent a lost update",
        .asave => "the attribute is updated in Python before asave(); use F() or " ++
            "select_for_update() to prevent a lost update",
        .bulk_update => "the attribute is updated in Python before bulk_update(); use F() or " ++
            "select_for_update() to prevent a lost update",
        .abulk_update => "the attribute is updated in Python before abulk_update(); use F() or " ++
            "select_for_update() to prevent a lost update",
    };

    assert(text.len > 0);

    sink.report(span, text);
}

fn offset_listed(items: []const u32, needle: u32) bool {
    assert(items.len <= receiver_max);
    assert(needle < std.math.maxInt(u32));

    for (items) |item| {
        if (item == needle) return true;
    }

    return false;
}

fn method_context(context: *const Context, function: View) MethodContext {
    assert(context.front.language == .python);
    assert(function.category() == .function);

    const class_view = function.ancestor_of(.@"struct") orelse {
        return .{ .class_node = null, .self_name = null };
    };

    var owner = function;

    for (0..ancestor_depth_max) |_| {
        const enclosing = owner.enclosing_function() orelse break;
        if (!class_view.span().contains(enclosing.span().offset)) break;

        owner = enclosing;
    }

    const function_def = owner.python.as_function() orelse {
        return .{ .class_node = class_view.index(), .self_name = null };
    };

    if (has_staticmethod_decorator(context, function_def)) {
        return .{ .class_node = class_view.index(), .self_name = null };
    }

    var parameters = function_def.parameters();
    const first = parameters.next() orelse {
        return .{ .class_node = class_view.index(), .self_name = null };
    };

    const name_token = first.name_token() orelse {
        return .{ .class_node = class_view.index(), .self_name = null };
    };

    const self_name = context.front_text(name_token);

    if (owner.index() != function.index()) {
        if (nested_shadows_name(context, &.{ .inner = function, .outer = owner }, self_name)) {
            return .{ .class_node = class_view.index(), .self_name = null };
        }
    }

    return .{ .class_node = class_view.index(), .self_name = self_name };
}

fn nested_shadows_name(
    context: *const Context,
    options: *const struct { inner: View, outer: View },
    name: []const u8,
) bool {
    assert(options.inner.category() == .function);
    assert(options.outer.category() == .function);
    assert(name.len > 0);

    var current = options.inner;

    for (0..ancestor_depth_max) |_| {
        if (current.index() == options.outer.index()) return false;

        if (current.python.as_function()) |function_def| {
            var parameters = function_def.parameters();

            for (0..parameters.remaining) |_| {
                const parameter = parameters.next() orelse break;
                const token = parameter.name_token() orelse continue;
                if (std.mem.eql(u8, context.front_text(token), name)) return true;
            }
        }

        current = current.enclosing_function() orelse return false;
    }

    return false;
}

fn has_staticmethod_decorator(context: *const Context, function_def: PythonFunction) bool {
    assert(context.front.language == .python);
    assert(function_def.view.index() < function_def.view.node_count());

    const view: View = .{ .python = function_def.view };
    var decorators = view.attributes_before();

    for (0..decorators.remaining) |_| {
        const decorator = decorators.next() orelse break;
        const inner = unwrap_parens(decorator.python.child_first() orelse continue);
        if (inner.kind() != .name_node) continue;

        const token = inner.token_first(.identifier) orelse continue;
        if (std.mem.eql(u8, context.front_text(token), "staticmethod")) return true;
    }

    return false;
}

fn function_holds_lock(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len <= context.tokens.len);
    assert(context.front.language == .python);

    for (tokens) |token| {
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), "select_for_update")) return true;
    }

    return false;
}

fn collect_updates(
    context: *const Context,
    function: View,
    updates: *[receiver_max]Update,
    count: *u32,
) void {
    assert(function.category() == .function);
    assert(count.* == 0);

    for (context.front.nodes_in(.assignment, function.span())) |position| {
        const view = context.view(position);
        if (!belongs_to_function(&.{ .function = function, .view = view })) continue;
        if (count.* >= receiver_max) break;

        const update = parse_augmented_update(context, view) orelse continue;
        updates[count.*] = update;
        count.* += 1;
    }

    for (context.front.nodes_in(.declaration, function.span())) |position| {
        const view = context.view(position);
        if (!belongs_to_function(&.{ .function = function, .view = view })) continue;
        if (count.* >= receiver_max) break;

        collect_plain_updates(context, &.{ .function = function, .view = view }, updates, count);
    }

    collect_setattr_updates(context, function, updates, count);
}

fn collect_setattr_updates(
    context: *const Context,
    function: View,
    updates: *[receiver_max]Update,
    count: *u32,
) void {
    assert(function.category() == .function);
    assert(count.* <= receiver_max);

    for (context.front.nodes_in(.call, function.span())) |position| {
        const call_view = context.view(position);
        if (count.* >= receiver_max) break;
        if (!belongs_to_function(&.{ .function = function, .view = call_view })) continue;

        const update = parse_setattr_update(context, &.{
            .call_view = call_view,
            .function = function,
        }) orelse continue;

        updates[count.*] = update;
        count.* += 1;
    }
}

fn parse_setattr_update(
    context: *const Context,
    options: *const struct { call_view: View, function: View },
) ?Update {
    assert(options.call_view.category() == .call);
    assert(options.function.category() == .function);

    const py_call = options.call_view.python.as_call() orelse return null;
    var keywords = py_call.keywords();
    if (keywords.next() != null) return null;

    const callee = unwrap_parens(py_call.callee() orelse return null);
    var arguments = py_call.arguments();
    var receiver: PythonView = undefined;
    var name_argument: PythonView = undefined;
    var value_argument: PythonView = undefined;

    if (callee.kind() == .name_node) {
        const token = callee.token_first(.identifier) orelse return null;
        if (!std.mem.eql(u8, context.front_text(token), "setattr")) return null;

        receiver = unwrap_parens(arguments.next() orelse return null);
        name_argument = unwrap_parens(arguments.next() orelse return null);
        value_argument = unwrap_parens(arguments.next() orelse return null);
        if (arguments.next() != null) return null;
    } else if (callee.kind() == .attribute) {
        const token = callee.token_first(.identifier) orelse return null;
        if (!std.mem.eql(u8, context.front_text(token), "__setattr__")) return null;

        receiver = unwrap_parens(callee.child_first() orelse return null);
        name_argument = unwrap_parens(arguments.next() orelse return null);
        value_argument = unwrap_parens(arguments.next() orelse return null);
        if (arguments.next() != null) return null;
    } else {
        return null;
    }

    if (!is_dotted_path(context, receiver)) return null;

    const attribute = string_literal_value(context, name_argument) orelse return null;
    if (uses_f_expression(context, context.tokens_in(value_argument.span()))) return null;
    if (has_top_level_string(context.tokens_in(value_argument.span()))) return null;

    const updates_self = updates_same_attribute_in_python(
        context,
        options.function,
        &.{
            .attribute = attribute,
            .receiver = receiver,
            .rhs = value_argument,
            .until_offset = options.call_view.span().offset,
        },
    );

    if (!updates_self) return null;

    return .{
        .attribute = attribute,
        .offset = options.call_view.span().offset,
        .receiver_node = receiver.index(),
        .span = options.call_view.span(),
        .statement_node = enclosing_statement_node(options.call_view.python),
    };
}

fn enclosing_statement_node(node: PythonView) u32 {
    assert(node.index() < node.node_count());

    var current = node;

    for (0..ancestor_depth_max) |_| {
        const parent = current.parent() orelse break;
        if (parent.kind() == .block) break;
        if (parent.kind() == .module) break;

        current = parent;
    }

    assert(current.index() <= node.index());

    return current.index();
}

fn string_literal_value(context: *const Context, node_in: PythonView) ?[]const u8 {
    assert(node_in.index() < node_in.node_count());
    assert(node_in.span().end() <= context.source.len);

    const node = unwrap_parens(node_in);
    if (node.kind() != .constant) return null;

    const constant = node.as_constant() orelse return null;
    if (constant.literal_class() != .text) return null;

    var pieces = constant.pieces();
    _ = pieces.next() orelse return null;
    if (pieces.next() != null) return null;

    const span = constant.content_span(context.source);
    if (span.length == 0) return null;
    return context.span_text(span);
}

fn parse_augmented_update(context: *const Context, view: View) ?Update {
    assert(view.category() == .assignment);
    assert(view.span().end() <= context.source.len);

    if (view.python.kind() != .aug_assign) return null;
    if (!aug_assign_is_arithmetic(view.python)) return null;

    const assign = view.python.as_assign() orelse return null;
    var targets = assign.targets();
    const target_raw = targets.next() orelse return null;
    const rhs = assign.value() orelse return null;
    if (target_raw.index() == rhs.index()) return null;

    const target = unwrap_parens(target_raw);
    if (target.kind() != .attribute) return null;

    const attribute_token = target.token_first(.identifier) orelse return null;
    const attribute = context.front_text(attribute_token);
    if (attribute.len == 0) return null;

    const receiver = unwrap_parens(target.child_first() orelse return null);
    if (!is_dotted_path(context, receiver)) return null;

    const rhs_tokens = context.tokens_in(rhs.span());
    if (uses_f_expression(context, rhs_tokens)) return null;
    if (has_top_level_string(context.tokens_in(unwrap_parens(rhs).span()))) return null;

    return .{
        .attribute = attribute,
        .offset = view.span().offset,
        .receiver_node = receiver.index(),
        .span = view.span(),
        .statement_node = view.index(),
    };
}

fn collect_plain_updates(
    context: *const Context,
    options: *const struct { function: View, view: View },
    updates: *[receiver_max]Update,
    count: *u32,
) void {
    assert(options.view.category() == .declaration);
    assert(count.* <= receiver_max);
    assert(options.function.category() == .function);

    switch (options.view.python.kind()) {
        .ann_assign, .assign => {},
        else => return,
    }

    const assign = options.view.python.as_assign() orelse return;
    const rhs = assign.value() orelse return;
    var targets = assign.targets();

    for (0..targets.remaining) |_| {
        if (count.* >= receiver_max) break;

        const target_raw = targets.next() orelse break;
        if (target_raw.index() == rhs.index()) continue;

        collect_target_value_updates(
            context,
            &.{
                .function = options.function,
                .rhs_in = rhs,
                .statement = options.view,
                .target_in = target_raw,
            },
            updates,
            count,
        );
    }
}

fn collect_target_value_updates(
    context: *const Context,
    options: *const struct {
        function: View,
        rhs_in: PythonView,
        statement: View,
        target_in: PythonView,
    },
    updates: *[receiver_max]Update,
    count: *u32,
) void {
    assert(options.statement.category() == .declaration);
    assert(count.* <= receiver_max);
    assert(options.function.category() == .function);

    const Pair = struct { rhs: PythonView, target: PythonView };
    var stack: [tuple_pair_max]Pair = undefined;
    var stack_count: u32 = 1;

    stack[0] = .{ .rhs = options.rhs_in, .target = options.target_in };

    for (0..tuple_pair_max * 4) |_| {
        if (stack_count == 0) break;
        if (count.* >= receiver_max) break;

        stack_count -= 1;

        const pair = stack[stack_count];
        const target = unwrap_parens(pair.target);
        const rhs = unwrap_parens(pair.rhs);

        if (target.kind() == .attribute) {
            record_plain_target_update(
                context,
                &.{
                    .function = options.function,
                    .rhs = rhs,
                    .statement = options.statement,
                    .target = target,
                },
                updates,
                count,
            );

            continue;
        }

        if (!is_sequence(target)) continue;
        if (!is_sequence(rhs)) continue;

        var lhs_items = target.children();
        var rhs_items = rhs.children();

        for (0..tuple_pair_max) |_| {
            const lhs_element = lhs_items.next() orelse break;
            const rhs_element = rhs_items.next() orelse break;
            if (lhs_element.kind() == .starred) break;
            if (rhs_element.kind() == .starred) break;
            if (stack_count >= tuple_pair_max) break;

            stack[stack_count] = .{ .rhs = rhs_element, .target = lhs_element };
            stack_count += 1;
        }
    }
}

fn is_sequence(node: PythonView) bool {
    assert(node.index() < node.node_count());

    return switch (node.kind()) {
        .list, .tuple => true,
        else => false,
    };
}

fn record_plain_target_update(
    context: *const Context,
    options: *const struct { function: View, rhs: PythonView, statement: View, target: PythonView },
    updates: *[receiver_max]Update,
    count: *u32,
) void {
    assert(options.statement.category() == .declaration);
    assert(options.target.kind() == .attribute);
    assert(count.* <= receiver_max);
    assert(options.function.category() == .function);

    if (count.* >= receiver_max) return;
    if (uses_f_expression(context, context.tokens_in(options.rhs.span()))) return;
    if (has_top_level_string(context.tokens_in(options.rhs.span()))) return;

    const attribute_token = options.target.token_first(.identifier) orelse return;
    const attribute = context.front_text(attribute_token);
    if (attribute.len == 0) return;

    const receiver = unwrap_parens(options.target.child_first() orelse return);
    if (!is_dotted_path(context, receiver)) return;

    const updates_self = updates_same_attribute_in_python(
        context,
        options.function,
        &.{
            .attribute = attribute,
            .receiver = receiver,
            .rhs = options.rhs,
            .until_offset = options.statement.span().offset,
        },
    );

    if (!updates_self) return;

    updates[count.*] = .{
        .attribute = attribute,
        .offset = options.statement.span().offset,
        .receiver_node = receiver.index(),
        .span = options.statement.span(),
        .statement_node = options.statement.index(),
    };

    count.* += 1;
}

fn aug_assign_is_arithmetic(node: PythonView) bool {
    assert(node.kind() == .aug_assign);
    assert(node.index() < node.node_count());

    var positions = node.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;

        const matched = switch (node.token_kind(position)) {
            .ampersand_equal,
            .bar_equal,
            .caret_equal,
            .greater_greater_equal,
            .less_less_equal,
            .minus_equal,
            .percent_equal,
            .plus_equal,
            .slash_equal,
            .slash_slash_equal,
            .star_equal,
            .star_star_equal,
            => true,
            else => false,
        };

        if (matched) return true;
    }

    return false;
}

fn updates_same_attribute_in_python(
    context: *const Context,
    function: View,
    options: *const struct {
        attribute: []const u8,
        receiver: PythonView,
        rhs: PythonView,
        until_offset: u32,
    },
) bool {
    assert(context.front.language == .python);
    assert(options.rhs.index() < options.rhs.node_count());
    assert(options.receiver.index() < options.receiver.node_count());
    assert(options.attribute.len > 0);
    assert(function.category() == .function);

    const locals = collect_local_sources(context, function, &.{
        .attribute = options.attribute,
        .receiver = options.receiver,
        .until_offset = options.until_offset,
        .value = options.rhs,
    });

    return rhs_updates_same_attribute(context, &.{
        .attribute = options.attribute,
        .locals = &locals,
        .node = options.rhs,
        .receiver = options.receiver,
    });
}

fn collect_local_sources(
    context: *const Context,
    function: View,
    options: *const SourceQuery,
) LocalSources {
    assert(function.category() == .function);
    assert(options.attribute.len > 0);

    var sources = LocalSources.empty;

    const range = source_range(context, function, &.{
        .attribute = options.attribute,
        .until_offset = options.until_offset,
    }) orelse return sources;

    var trace = trace_sources(context, function, options.value, range);

    if (trace.overflowed) return walk_local_sources(context, function, options, range);
    if (trace.count == 0) return sources;

    std.mem.sortUnstable(u32, trace.statements[0..trace.count], {}, std.sort.asc(u32));

    const rebound = receiver_rebound_last(context, function, options.receiver, range) orelse 0;

    for (trace.slice()) |position| {
        if (position <= rebound) continue;

        update_local_sources_from_statement(
            context,
            context.view(position).python,
            &.{ .attribute = options.attribute, .locals = &sources, .receiver = options.receiver },
            &sources,
        );
    }

    return sources;
}

fn source_range(
    context: *const Context,
    function: View,
    options: *const struct { attribute: []const u8, until_offset: u32 },
) ?NamePostings.Range {
    assert(function.category() == .function);
    assert(options.attribute.len > 0);

    const start = function.span().offset;
    const range = nodes_before(context, function, options.until_offset);
    const before: Span = .{ .length = options.until_offset - start, .offset = start };
    if (names_getattr(context, before)) return range;

    var reads = context.targets().reads(options.attribute, range);
    const first = reads.next() orelse return null;

    assert(first >= range.first);

    return .{ .first = first, .limit = range.limit };
}

fn walk_local_sources(
    context: *const Context,
    function: View,
    options: *const SourceQuery,
    range: NamePostings.Range,
) LocalSources {
    assert(function.category() == .function);
    assert(options.attribute.len > 0);
    assert(range.first <= range.limit);

    var sources = LocalSources.empty;
    var receiver_names = ReceiverNames.empty;

    collect_receiver_names(context, options.receiver, &receiver_names);

    for (range.first..range.limit) |position| {
        const view = context.view(@intCast(position));
        if (!stores_a_value(view.python)) continue;
        if (!belongs_to_function(&.{ .function = function, .view = view })) continue;

        if (statement_rebinds_receiver(context, &receiver_names, &.{
            .receiver = options.receiver,
            .statement = view.python,
        })) {
            sources.clear();

            continue;
        }

        update_local_sources_from_statement(
            context,
            view.python,
            &.{ .attribute = options.attribute, .locals = &sources, .receiver = options.receiver },
            &sources,
        );
    }

    return sources;
}

fn stores_a_value(node: PythonView) bool {
    assert(node.index() < node.node_count());

    return switch (node.kind()) {
        .ann_assign,
        .assign,
        .async_for,
        .async_with,
        .aug_assign,
        .@"for",
        .named_expr,
        .with,
        => true,
        else => false,
    };
}

fn trace_sources(
    context: *const Context,
    function: View,
    value: PythonView,
    range: NamePostings.Range,
) SourceTrace {
    assert(function.category() == .function);
    assert(range.first <= range.limit);
    assert(value.index() < value.node_count());

    var trace: SourceTrace = .empty;

    trace_names(context, function, value, range, &trace);

    for (0..source_trace_max) |cursor| {
        if (trace.overflowed) break;
        if (cursor >= trace.count) break;

        const position = trace.statements[cursor];
        const feed = value_feeding(context.view(position).python) orelse continue;

        trace_names(
            context,
            function,
            feed,
            .{ .first = range.first, .limit = position },
            &trace,
        );
    }

    return trace;
}

fn value_feeding(statement: PythonView) ?PythonView {
    assert(statement.index() < statement.node_count());
    assert(stores_a_value(statement));

    return switch (statement.kind()) {
        .ann_assign, .assign => value: {
            const assign = statement.as_assign() orelse break :value null;

            break :value assign.value();
        },
        .aug_assign => statement.child_first(),
        .named_expr => statement.child_at(1),
        else => null,
    };
}

fn trace_names(
    context: *const Context,
    function: View,
    value: PythonView,
    range: NamePostings.Range,
    trace: *SourceTrace,
) void {
    assert(function.category() == .function);
    assert(range.first <= range.limit);
    assert(value.index() < value.node_count());

    const nodes = nodes_of(context, value);

    for (nodes.first..nodes.limit) |position| {
        const node = value.at(@intCast(position));
        if (node.kind() != .name_node) continue;

        const token = node.token_first(.identifier) orelse continue;
        var names = ReceiverNames.empty;

        names.push(context.front_text(token));

        const statement = bound_last(context, function, &names, range) orelse continue;

        trace.add(statement);
    }
}

fn bound_last(
    context: *const Context,
    function: View,
    names: *const ReceiverNames,
    range: NamePostings.Range,
) ?u32 {
    assert(function.category() == .function);
    assert(names.count <= receiver_name_max);
    assert(range.first <= range.limit);

    var last: ?u32 = null;

    for (names.items[0..names.count]) |name| {
        const lowest = if (last) |held| held + 1 else range.first;

        var positions = context.targets().bindings(name, .{
            .first = lowest,
            .limit = range.limit,
        });

        for (0..positions.remaining()) |_| {
            const view = context.view(positions.next_last() orelse break);
            if (!stores_a_value(view.python)) continue;
            if (!belongs_to_function(&.{ .function = function, .view = view })) continue;
            if (!statement_binds_name(context, view.python, names)) continue;

            last = view.index();

            break;
        }
    }

    if (last) |held| assert(held < range.limit);

    return last;
}

fn receiver_rebound_last(
    context: *const Context,
    function: View,
    receiver: PythonView,
    range: NamePostings.Range,
) ?u32 {
    assert(function.category() == .function);
    assert(range.first <= range.limit);
    assert(receiver.index() < receiver.node_count());

    var names = ReceiverNames.empty;

    collect_receiver_names(context, receiver, &names);

    const bound = bound_last(context, function, &names, range);
    const name = PythonTargets.name_of(context, receiver) orelse return bound;

    var positions = context.targets().writes(name, .{
        .first = if (bound) |held| held + 1 else range.first,
        .limit = range.limit,
    });

    for (0..positions.remaining()) |_| {
        const view = context.view(positions.next_last() orelse break);
        if (!belongs_to_function(&.{ .function = function, .view = view })) continue;

        if (statement_rebinds_receiver(context, &names, &.{
            .receiver = receiver,
            .statement = view.python,
        })) {
            return view.index();
        }
    }

    return bound;
}

fn update_local_sources_from_statement(
    context: *const Context,
    statement: PythonView,
    probe: *const LocalProbe,
    out: *LocalSources,
) void {
    assert(statement.index() < statement.node_count());
    assert(probe.attribute.len > 0);

    switch (statement.kind()) {
        .ann_assign, .assign, .named_expr => {
            var pairs: AssignPairs = .empty;

            collect_assign_pairs(statement, &pairs);
            set_paired_locals(context, probe, &pairs, out);
        },
        .aug_assign => {
            const assign = statement.as_assign() orelse return;
            const rhs = assign.value() orelse return;
            var targets = assign.targets();
            const target = unwrap_parens(targets.next() orelse return);
            if (target.kind() != .name_node) return;

            const token = target.token_first(.identifier) orelse return;
            const name = context.front_text(token);
            const current = out.get(name);
            const clean = aug_assign_is_arithmetic(statement) and
                !uses_f_expression(context, context.tokens_in(rhs.span())) and
                !has_top_level_string(context.tokens_in(rhs.span()));

            const bound_cleanly = clean and (current == .direct or current == .computed);

            if (bound_cleanly) {
                out.set(name, .computed);
            } else {
                out.set(name, .none);
            }
        },
        .async_for, .@"for" => {
            if (statement.child_first()) |target| kill_target_locals(context, target, out);
        },
        .async_with, .with => {
            var items = statement.children_of(.with_item);

            for (0..items.remaining) |_| {
                const item = items.next() orelse break;
                if (item.child_at(1)) |target| kill_target_locals(context, target, out);
            }
        },
        else => {},
    }
}

fn set_paired_locals(
    context: *const Context,
    probe: *const LocalProbe,
    pairs: *const AssignPairs,
    out: *LocalSources,
) void {
    assert(pairs.count <= tuple_pair_max);
    assert(probe.attribute.len > 0);

    var kinds: [tuple_pair_max]LocalKind = undefined;

    for (pairs.slice(), 0..) |*pair, index| {
        kinds[index] = if (pair.value) |value| classify_local_rhs(context, value, probe) else .none;
    }

    for (pairs.slice(), kinds[0..pairs.count]) |*pair, kind| {
        if (pair.target.kind() != .name_node) continue;

        const token = pair.target.token_first(.identifier) orelse continue;

        out.set(context.front_text(token), kind);
    }
}

fn collect_assign_pairs(statement: PythonView, out: *AssignPairs) void {
    assert(statement.index() < statement.node_count());
    assert(out.count == 0);

    var stack: [tuple_pair_max]AssignPair = undefined;
    var count: u32 = 0;

    if (statement.kind() == .named_expr) {
        stack[0] = .{
            .target = statement.child_at(0) orelse return,
            .value = statement.child_at(1),
        };

        count = 1;
    } else {
        const assign = statement.as_assign() orelse return;
        const value = assign.value() orelse return;
        var targets = assign.targets();

        for (0..targets.remaining) |_| {
            const target = targets.next() orelse break;
            if (target.index() == value.index()) continue;
            if (count == tuple_pair_max) break;

            stack[count] = .{ .target = target, .value = value };
            count += 1;
        }
    }

    for (0..tuple_pair_max * 4) |_| {
        if (count == 0) return;

        count -= 1;

        const target = unwrap_parens(stack[count].target);
        const value = if (stack[count].value) |held| unwrap_parens(held) else null;

        switch (target.kind()) {
            .list, .tuple => push_sequence_pairs(target, value, &stack, &count),
            .starred => if (target.child_first()) |held| {
                stack[count] = .{ .target = held, .value = null };
                count += 1;
            },
            else => out.push(&.{ .target = target, .value = value }),
        }
    }
}

fn push_sequence_pairs(
    target: PythonView,
    value_in: ?PythonView,
    stack: *[tuple_pair_max]AssignPair,
    count: *u32,
) void {
    assert(target.kind() == .list or target.kind() == .tuple);
    if (value_in) |held| assert(held.index() < held.node_count());
    assert(count.* < tuple_pair_max);

    const value: ?PythonView = held: {
        const value = value_in orelse break :held null;

        switch (value.kind()) {
            .list, .tuple => {},
            else => break :held null,
        }

        break :held if (holds_starred(value)) null else value;
    };

    const target_count = sequence_length(target);
    const value_count = if (value) |held| sequence_length(held) else 0;
    var targets = target.children();
    var starred = false;

    for (0..target_count) |position| {
        const item = targets.next() orelse break;
        if (count.* == tuple_pair_max) break;

        if (item.kind() == .starred) starred = true;

        const from_end = target_count - position;
        const slot = if (starred) value_count -| from_end else position;
        const is_paired = item.kind() != .starred and value_count + 1 >= target_count;
        const holder = if (is_paired) value else null;

        stack[count.*] = .{
            .target = item,
            .value = if (holder) |held| held.child_at(@intCast(slot)) else null,
        };

        count.* += 1;
    }
}

fn sequence_length(sequence: PythonView) u32 {
    assert(sequence.kind() == .list or sequence.kind() == .tuple);
    assert(sequence.index() < sequence.node_count());

    var children = sequence.children();
    var count: u32 = 0;

    for (0..children.remaining) |_| {
        if (children.next() == null) break;

        count += 1;
    }

    assert(count < sequence.node_count());

    return count;
}

fn holds_starred(sequence: PythonView) bool {
    assert(sequence.kind() == .list or sequence.kind() == .tuple);
    assert(sequence.index() < sequence.node_count());

    return sequence.child_first_of(.starred) != null;
}

fn classify_local_rhs(
    context: *const Context,
    rhs_in: PythonView,
    probe: *const LocalProbe,
) LocalKind {
    assert(rhs_in.index() < rhs_in.node_count());
    assert(probe.attribute.len > 0);

    const rhs = unwrap_parens(rhs_in);
    if (uses_f_expression(context, context.tokens_in(rhs.span()))) return .none;
    if (has_top_level_string(context.tokens_in(rhs.span()))) return .none;

    if (expression_is_direct_attribute_read(context, &.{
        .attribute = probe.attribute,
        .locals = probe.locals,
        .node = rhs,
        .receiver = probe.receiver,
    })) return .direct;

    if (rhs_updates_same_attribute(context, &.{
        .attribute = probe.attribute,
        .locals = probe.locals,
        .node = rhs,
        .receiver = probe.receiver,
    })) return .computed;

    return .none;
}

fn kill_target_locals(context: *const Context, target_in: PythonView, out: *LocalSources) void {
    assert(target_in.index() < target_in.node_count());
    assert(out.count <= local_source_max);

    var stack: [tuple_pair_max]PythonView = undefined;
    var count: u32 = 1;

    stack[0] = target_in;

    for (0..tuple_pair_max * 4) |_| {
        if (count == 0) break;

        count -= 1;

        const current = unwrap_parens(stack[count]);

        switch (current.kind()) {
            .name_node => {
                const token = current.token_first(.identifier) orelse continue;

                out.set(context.front_text(token), .none);
            },
            .list, .starred, .tuple => {
                var children = current.children();

                for (0..children.remaining) |_| {
                    const child = children.next() orelse break;
                    if (count >= tuple_pair_max) break;

                    stack[count] = child;
                    count += 1;
                }
            },
            else => {},
        }
    }
}

fn local_value(context: *const Context, probe: *const AttributeProbe) LocalKind {
    assert(probe.node.index() < probe.node.node_count());
    assert(probe.node.kind() == .name_node);

    const locals = probe.locals orelse return .none;
    const token = probe.node.token_first(.identifier) orelse return .none;

    return locals.get(context.front_text(token));
}

fn rhs_updates_same_attribute(context: *const Context, probe: *const AttributeProbe) bool {
    assert(context.front.language == .python);
    assert(probe.node.index() < probe.node.node_count());
    assert(probe.receiver.index() < probe.receiver.node_count());
    assert(probe.attribute.len > 0);

    const unwrapped = unwrap_parens(probe.node);

    if (unwrapped.kind() == .name_node) {
        if (probe.locals) |locals| {
            const token = unwrapped.token_first(.identifier) orelse return false;
            return locals.get(context.front_text(token)) == .computed;
        }

        return false;
    }

    const limit = probe.node.token_end();
    const total = probe.node.node_count();
    var reads_self_attribute = false;
    var has_arithmetic = false;

    for (probe.node.index()..total) |position| {
        const candidate = probe.node.at(@intCast(position));
        if (candidate.token_start() >= limit) break;

        if (candidate.kind() == .bin_op) {
            if (bin_op_is_arithmetic(candidate)) {
                has_arithmetic = true;
            }
        }

        const sub_probe: AttributeProbe = .{
            .attribute = probe.attribute,
            .locals = probe.locals,
            .node = candidate,
            .receiver = probe.receiver,
        };

        if (candidate.kind() == .unary_op) {
            if (unary_op_updates_same_attribute(context, &sub_probe)) return true;
        }

        if (candidate.kind() == .call) {
            if (builtin_call_updates_same_attribute(context, &sub_probe)) return true;
        }

        if (candidate.kind() == .name_node) {
            switch (local_value(context, &sub_probe)) {
                .computed => return true,
                .direct => reads_self_attribute = true,
                .none => {},
            }
        }

        if (expression_matches_attribute_or_getattr(context, &sub_probe)) {
            reads_self_attribute = true;
        }

        if (reads_self_attribute) {
            if (has_arithmetic) return true;
        }
    }

    return false;
}

fn expression_is_direct_attribute_read(context: *const Context, probe: *const AttributeProbe) bool {
    assert(probe.node.index() < probe.node.node_count());
    assert(probe.attribute.len > 0);

    var stack: [tuple_pair_max]PythonView = undefined;
    var count: u32 = 1;

    stack[0] = probe.node;

    for (0..tuple_pair_max * 4) |_| {
        if (count == 0) return false;

        count -= 1;

        const node = unwrap_parens(stack[count]);

        if (expression_matches_attribute_or_getattr(context, &.{
            .attribute = probe.attribute,
            .locals = probe.locals,
            .node = node,
            .receiver = probe.receiver,
        })) return true;

        if (node.kind() == .name_node) {
            const locals = probe.locals orelse continue;
            const token = node.token_first(.identifier) orelse continue;
            if (locals.get(context.front_text(token)) == .direct) return true;
        } else {
            push_value_choices(context, node, &stack, &count);
        }
    }

    return false;
}

fn push_value_choices(
    context: *const Context,
    node: PythonView,
    stack: *[tuple_pair_max]PythonView,
    count: *u32,
) void {
    assert(context.front.language == .python);
    assert(node.index() < node.node_count());
    assert(count.* < tuple_pair_max);

    switch (node.kind()) {
        .bool_op => {
            var operands = node.children();

            for (0..operands.remaining) |_| {
                const operand = operands.next() orelse break;
                if (count.* == tuple_pair_max) break;

                stack[count.*] = operand;
                count.* += 1;
            }
        },
        .call => {
            const argument = conversion_argument(context, node) orelse return;

            stack[count.*] = argument;
            count.* += 1;
        },
        .if_exp => {
            for ([_]u32{ 0, 2 }) |position| {
                const arm = node.child_at(position) orelse continue;
                if (count.* == tuple_pair_max) break;

                stack[count.*] = arm;
                count.* += 1;
            }
        },
        .named_expr => {
            stack[count.*] = node.child_at(1) orelse return;
            count.* += 1;
        },
        else => {},
    }
}

fn conversion_argument(context: *const Context, node: PythonView) ?PythonView {
    assert(node.kind() == .call);
    assert(context.front.language == .python);

    const call = node.as_call() orelse return null;
    const name = path_last_segment(context, call.callee() orelse return null) orelse return null;
    if (!scan.word_in(&numeric_conversions, name)) return null;

    var arguments = call.arguments();
    const argument = arguments.next() orelse return null;
    if (arguments.next() != null) return null;
    return argument;
}

fn expression_matches_attribute_or_getattr(
    context: *const Context,
    probe: *const AttributeProbe,
) bool {
    assert(probe.node.index() < probe.node.node_count());
    assert(probe.attribute.len > 0);

    if (probe.node.kind() == .attribute) return attribute_matches(context, probe);
    if (probe.node.kind() != .call) return false;

    const call = probe.node.as_call() orelse return false;
    const callee = unwrap_parens(call.callee() orelse return false);
    if (callee.kind() != .name_node) return false;

    const token = callee.token_first(.identifier) orelse return false;
    if (!std.mem.eql(u8, context.front_text(token), "getattr")) return false;

    var arguments = call.arguments();
    const object = unwrap_parens(arguments.next() orelse return false);
    const name_argument = unwrap_parens(arguments.next() orelse return false);
    const attribute_name = string_literal_value(context, name_argument) orelse return false;
    if (!std.mem.eql(u8, attribute_name, probe.attribute)) return false;

    return same_dotted_path(context, &.{ .left = object, .right = probe.receiver });
}

fn unary_op_updates_same_attribute(context: *const Context, probe: *const AttributeProbe) bool {
    assert(context.front.language == .python);
    assert(probe.node.kind() == .unary_op);
    assert(probe.receiver.index() < probe.receiver.node_count());
    assert(probe.attribute.len > 0);

    if (!unary_op_is_toggle_or_negation(probe.node)) return false;

    const operand = unwrap_parens(probe.node.child_first() orelse return false);

    return expression_is_direct_attribute_read(context, &.{
        .attribute = probe.attribute,
        .locals = probe.locals,
        .node = operand,
        .receiver = probe.receiver,
    });
}

fn unary_op_is_toggle_or_negation(node: PythonView) bool {
    assert(node.kind() == .unary_op);
    assert(node.index() < node.node_count());

    var positions = node.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;

        const matched = switch (node.token_kind(position)) {
            .minus, .not_keyword, .tilde => true,
            else => false,
        };

        if (matched) return true;
    }

    return false;
}

fn builtin_call_updates_same_attribute(context: *const Context, probe: *const AttributeProbe) bool {
    assert(context.front.language == .python);
    assert(probe.node.kind() == .call);
    assert(probe.receiver.index() < probe.receiver.node_count());
    assert(probe.attribute.len > 0);

    const call = probe.node.as_call() orelse return false;
    const callee = unwrap_parens(call.callee() orelse return false);
    if (callee.kind() != .name_node) return false;

    const token = callee.token_first(.identifier) orelse return false;
    if (!scan.word_in(&numeric_update_builtins, context.front_text(token))) return false;

    var arguments = call.arguments();

    for (0..arguments.remaining) |_| {
        const argument = unwrap_parens(arguments.next() orelse break);
        if (argument_reads_attribute(context, argument, probe)) return true;
    }

    var keywords = call.keywords();

    for (0..keywords.remaining) |_| {
        const kw = keywords.next() orelse break;
        const value = unwrap_parens(kw.value() orelse continue);
        if (argument_reads_attribute(context, value, probe)) return true;
    }

    return false;
}

fn argument_reads_attribute(
    context: *const Context,
    argument: PythonView,
    probe: *const AttributeProbe,
) bool {
    assert(argument.index() < argument.node_count());
    assert(probe.attribute.len > 0);

    if (expression_is_direct_attribute_read(context, &.{
        .attribute = probe.attribute,
        .locals = probe.locals,
        .node = argument,
        .receiver = probe.receiver,
    })) return true;

    switch (argument.kind()) {
        .list, .set, .tuple => {},
        else => return false,
    }

    var items = argument.children();

    for (0..items.remaining) |_| {
        const item = unwrap_parens(items.next() orelse break);

        if (expression_is_direct_attribute_read(context, &.{
            .attribute = probe.attribute,
            .locals = probe.locals,
            .node = item,
            .receiver = probe.receiver,
        })) return true;
    }

    return false;
}

fn bin_op_is_arithmetic(node: PythonView) bool {
    assert(node.kind() == .bin_op);
    assert(node.index() < node.node_count());

    var positions = node.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;

        const matched = switch (node.token_kind(position)) {
            .ampersand,
            .bar,
            .caret,
            .greater_greater,
            .less_less,
            .minus,
            .percent,
            .plus,
            .slash,
            .slash_slash,
            .star,
            .star_star,
            => true,
            else => false,
        };

        if (matched) return true;
    }

    return false;
}

fn receiver_kind(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    method: *const MethodContext,
    update: *const Update,
) ReceiverKind {
    assert(function.category() == .function);
    assert(update.receiver_node < context.front.node_count());
    if (method.self_name != null) assert(method.class_node != null);

    const receiver = context.view(update.receiver_node).python;

    return receiver_kind_for_expression(context, file, function, method, receiver, update.offset);
}

fn receiver_kind_for_expression(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    method: *const MethodContext,
    receiver: PythonView,
    site_offset: u32,
) ReceiverKind {
    assert(function.category() == .function);
    assert(receiver.index() < receiver.node_count());
    if (method.self_name != null) assert(method.class_node != null);
    assert(site_offset <= context.source.len);

    if (method_self_kind(context, file, method, receiver)) |kind| return kind;

    const synthetic: Update = .{
        .attribute = "",
        .offset = site_offset,
        .receiver_node = receiver.index(),
        .span = receiver.span(),
        .statement_node = receiver.index(),
    };

    if (annotated_receiver_kind(context, file, function, method, &synthetic)) |kind| return kind;
    if (assigned_receiver_kind(context, file, function, &synthetic)) |kind| return kind;

    const segment = path_last_segment(context, receiver) orelse return .unknown;
    if (segment.len == 0) return .unknown;

    for (file.classes[0..file.class_count]) |entry| {
        if (std.mem.eql(u8, entry.name, "Meta")) continue;
        if (!snake_matches_pascal(&.{ .pascal = entry.name, .snake = segment })) continue;

        return if (entry.is_model) .model else .non_model;
    }

    return .unknown;
}

fn method_self_kind(
    context: *const Context,
    file: *const FileInfo,
    method: *const MethodContext,
    receiver: PythonView,
) ?ReceiverKind {
    assert(context.front.language == .python);
    assert(receiver.index() < receiver.node_count());
    if (method.self_name != null) assert(method.class_node != null);

    const class_node = method.class_node orelse return null;
    const self_name = method.self_name orelse return null;
    if (receiver.kind() != .name_node) return null;

    const token = receiver.token_first(.identifier) orelse return null;
    if (!std.mem.eql(u8, context.front_text(token), self_name)) return null;

    const entry = file.class_at(class_node) orelse return null;
    return if (entry.is_model) .model else .non_model;
}

fn annotated_receiver_kind(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    method: *const MethodContext,
    update: *const Update,
) ?ReceiverKind {
    assert(function.category() == .function);
    assert(update.receiver_node < context.front.node_count());
    if (method.self_name != null) assert(method.class_node != null);

    const receiver = context.view(update.receiver_node).python;

    if (receiver.kind() == .name_node) {
        const token = receiver.token_first(.identifier) orelse return null;
        const name = context.front_text(token);

        if (parameter_annotation_kind(context, file, function, name)) |kind| return kind;
    }

    if (local_annotation_kind(context, file, function, update)) |kind| return kind;

    return class_attribute_annotation_kind(context, file, method, receiver);
}

fn parameter_annotation_kind(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    name: []const u8,
) ?ReceiverKind {
    assert(function.category() == .function);
    assert(context.front.language == .python);
    assert(file.class_count <= class_count_max);

    const function_def = function.python.as_function() orelse return null;
    var parameters = function_def.parameters();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;
        const token = parameter.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(token), name)) continue;

        const annotation = parameter.annotation() orelse return null;
        return annotation_receiver_kind(context, file, annotation);
    }

    return null;
}

fn local_annotation_kind(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    update: *const Update,
) ?ReceiverKind {
    assert(function.category() == .function);
    assert(update.receiver_node < context.front.node_count());
    assert(file.class_count <= class_count_max);

    const receiver = context.view(update.receiver_node).python;
    var positions = writes_before(context, function, receiver, update.offset) orelse return null;

    for (0..positions.remaining()) |_| {
        const view = context.view(positions.next_last() orelse break);
        if (view.python.kind() != .ann_assign) continue;
        if (!belongs_to_function(&.{ .function = function, .view = view })) continue;

        const assign = view.python.as_assign() orelse continue;
        var targets = assign.targets();
        const target = targets.next() orelse continue;
        if (!same_dotted_path(context, &.{ .left = target, .right = receiver })) continue;

        const annotation = assign.annotation() orelse continue;
        return annotation_receiver_kind(context, file, annotation);
    }

    return null;
}

fn class_attribute_annotation_kind(
    context: *const Context,
    file: *const FileInfo,
    method: *const MethodContext,
    receiver: PythonView,
) ?ReceiverKind {
    assert(context.front.language == .python);
    assert(receiver.index() < receiver.node_count());
    if (method.self_name != null) assert(method.class_node != null);

    const class_node = method.class_node orelse return null;
    const self_name = method.self_name orelse return null;
    if (receiver.kind() != .attribute) return null;

    const owner = unwrap_parens(receiver.child_first() orelse return null);
    if (owner.kind() != .name_node) return null;

    const owner_token = owner.token_first(.identifier) orelse return null;
    if (!std.mem.eql(u8, context.front_text(owner_token), self_name)) return null;

    const attribute_token = receiver.token_first(.identifier) orelse return null;
    const attribute = context.front_text(attribute_token);
    const class_def = context.view(class_node).python.as_class() orelse return null;
    const body = class_def.body() orelse return null;
    var children = body.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind() != .ann_assign) continue;

        const assign = child.as_assign() orelse continue;
        var targets = assign.targets();
        const target = unwrap_parens(targets.next() orelse continue);
        if (target.kind() != .name_node) continue;

        const target_token = target.token_first(.identifier) orelse continue;
        if (!std.mem.eql(u8, context.front_text(target_token), attribute)) continue;

        const annotation = assign.annotation() orelse return null;
        return annotation_receiver_kind(context, file, annotation);
    }

    return null;
}

fn annotation_receiver_kind(
    context: *const Context,
    file: *const FileInfo,
    annotation: PythonView,
) ReceiverKind {
    assert(context.front.language == .python);
    assert(annotation.index() < annotation.node_count());

    const inner = annotation_target_expression(context, annotation) orelse return .unknown;

    if (inner.kind() == .name_node) {
        const token = inner.token_first(.identifier) orelse return .unknown;
        const name = context.front_text(token);

        if (file.class_named(name)) |entry| {
            return if (entry.is_model) .model else .non_model;
        }

        if (list_contains(file.non_django_names[0..file.non_django_name_count], name)) {
            return .non_model;
        }
    } else if (inner.kind() == .constant) {
        const name = string_literal_value(context, inner) orelse return .unknown;

        if (file.class_named(name)) |entry| {
            return if (entry.is_model) .model else .non_model;
        }

        if (list_contains(file.non_django_names[0..file.non_django_name_count], name)) {
            return .non_model;
        }

        var target: ImportTarget = undefined;

        if (find_import_for_name(context, &.{ .lookup = name, .member = "" }, &target)) {
            return imported_annotation_kind(context, &target);
        }

        return .unknown;
    } else {}

    var target: ImportTarget = undefined;

    if (find_context_base_import(context, file, inner, &target)) {
        return imported_annotation_kind(context, &target);
    }

    if (inner.kind() == .attribute) {
        const root = path_root_name(context, inner) orelse return .unknown;
        if (list_contains(file.non_django_names[0..file.non_django_name_count], root)) {
            return .non_model;
        }

        if (scan.word_in(&non_django_frameworks, root)) return .non_model;
    }

    return .unknown;
}

fn imported_annotation_kind(context: *const Context, target: *const ImportTarget) ReceiverKind {
    assert(context.front.language == .python);
    assert(target.symbol_length > 0);

    if (context.imports) |imports| {
        if (context.path.len > 0) {
            var from_buffer: [cross_file_path_max]u8 = undefined;

            if (decode_context_path(imports, context.path, &from_buffer)) |from_path| {
                const resolved = resolve_target_model_kind(imports, from_path, target);
                if (resolved != .unknown) return resolved;
            }
        }
    }

    return if (target_is_models_module(target)) .model else .non_model;
}

fn annotation_target_expression(context: *const Context, annotation: PythonView) ?PythonView {
    assert(context.front.language == .python);
    assert(annotation.index() < annotation.node_count());

    var current = annotation;

    for (0..unwrap_depth_max) |_| {
        current = unwrap_parens(current);

        switch (current.kind()) {
            .attribute, .constant, .name_node => return current,
            .bin_op => {
                current = union_non_none_arm(current) orelse return null;
            },
            .subscript => {
                const outer = unwrap_parens(current.child_first() orelse return null);

                if (node_ends_with_name(context, outer, "Optional")) {
                    current = current.child_at(1) orelse return null;

                    continue;
                }

                return outer;
            },
            else => return null,
        }
    }

    return null;
}

fn union_non_none_arm(node: PythonView) ?PythonView {
    assert(node.kind() == .bin_op);
    assert(node.index() < node.node_count());

    const left = unwrap_parens(node.child_at(0) orelse return null);
    const right = unwrap_parens(node.child_at(1) orelse return null);
    if (is_constant_token(left, .none_keyword)) return right;
    if (is_constant_token(right, .none_keyword)) return left;

    return null;
}

fn assigned_receiver_kind(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    update: *const Update,
) ?ReceiverKind {
    assert(function.category() == .function);
    assert(update.receiver_node < context.front.node_count());
    assert(file.class_count <= class_count_max);

    const value = assigned_value_last(context, function, update) orelse return null;
    const unwrapped = unwrap_await_and_parens(value);
    const call = unwrapped.as_call() orelse return null;
    const callee = unwrap_parens(call.callee() orelse return null);

    if (callee.kind() == .name_node) {
        const token = callee.token_first(.identifier) orelse return null;
        const name = context.front_text(token);

        if (file.class_named(name)) |entry| {
            return if (entry.is_model) .model else .non_model;
        }

        return function_return_class_kind(context, file, name);
    }

    if (callee.kind() != .attribute) return null;

    const root = path_root_name(context, callee) orelse return null;
    const entry = file.class_named(root) orelse return null;
    return if (entry.is_model) .model else .non_model;
}

fn function_return_class_kind(
    context: *const Context,
    file: *const FileInfo,
    name: []const u8,
) ?ReceiverKind {
    assert(context.front.language == .python);
    assert(file.class_count <= class_count_max);

    if (name.len == 0) return null;

    const view = context.nodes().first(&.{
        .category = .function,
        .name = name,
        .place = .{ .owner = 0 },
    }) orelse return null;

    const function_def = view.python.as_function() orelse return null;
    const annotation = function_def.returns_annotation() orelse return null;
    const kind = annotation_receiver_kind(context, file, annotation);
    if (kind == .unknown) return null;
    return kind;
}

fn created_locally(context: *const Context, function: View, update: *const Update) bool {
    assert(function.category() == .function);
    assert(update.receiver_node < context.front.node_count());

    const value = assigned_value_last(context, function, update) orelse return false;
    return value_creates(context, value);
}

fn assigned_value_last(
    context: *const Context,
    function: View,
    update: *const Update,
) ?PythonView {
    assert(function.category() == .function);
    assert(update.receiver_node < context.front.node_count());

    const receiver = context.view(update.receiver_node).python;
    var positions = writes_before(context, function, receiver, update.offset) orelse return null;

    for (0..positions.remaining()) |_| {
        const view = context.view(positions.next_last() orelse break);
        if (!belongs_to_function(&.{ .function = function, .view = view })) continue;

        switch (view.python.kind()) {
            .ann_assign, .assign => {},
            else => continue,
        }

        const assign = view.python.as_assign() orelse continue;
        const value = assign.value() orelse continue;
        if (assign_targets_path(context, assign, receiver, value.index())) return value;
    }

    return null;
}

fn writes_before(
    context: *const Context,
    function: View,
    path: PythonView,
    offset: u32,
) ?NamePostings.Positions {
    assert(function.category() == .function);
    assert(offset <= context.source.len);
    assert(path.index() < path.node_count());

    const name = PythonTargets.name_of(context, path) orelse return null;

    return context.targets().writes(name, nodes_before(context, function, offset));
}

fn nodes_before(context: *const Context, function: View, offset: u32) NamePostings.Range {
    assert(function.category() == .function);
    assert(offset <= context.source.len);

    const first = function.index() + 1;
    const limit = context.node_from(@min(offset, function.span().end()));

    return .{ .first = first, .limit = @max(first, limit) };
}

fn assign_targets_path(
    context: *const Context,
    assign: PythonAssign,
    receiver: PythonView,
    value_node: u32,
) bool {
    assert(context.front.language == .python);
    assert(assign.view.index() < assign.view.node_count());
    assert(receiver.index() < receiver.node_count());
    assert(value_node < context.front.node_count());

    var targets = assign.targets();

    for (0..targets.remaining) |_| {
        const target = targets.next() orelse break;
        if (target.index() == value_node) continue;
        if (same_dotted_path(context, &.{ .left = target, .right = receiver })) return true;
    }

    return false;
}

fn value_creates(context: *const Context, value: PythonView) bool {
    assert(context.front.language == .python);
    assert(value.index() < value.node_count());

    const unwrapped = unwrap_await_and_parens(value);
    const call = unwrapped.as_call() orelse return false;
    const callee = unwrap_parens(call.callee() orelse return false);
    const name = path_last_segment(context, callee) orelse return false;
    if (std.ascii.isUpper(name[0])) return true;
    if (callee.kind() != .attribute) return false;
    return std.mem.eql(u8, name, "create") or std.mem.eql(u8, name, "acreate");
}

fn saved_after(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    method: *const MethodContext,
    update: *const Update,
) SaveKind {
    assert(function.category() == .function);
    assert(update.receiver_node < context.front.node_count());
    if (method.self_name != null) assert(method.class_node != null);

    const receiver = context.view(update.receiver_node).python;

    for (context.front.nodes_in(.call, function.span())) |position| {
        const call_view = context.view(position);
        if (!belongs_to_function(&.{ .function = function, .view = call_view })) continue;

        const py_call = call_view.python.as_call() orelse continue;
        const callee = unwrap_parens(py_call.callee() orelse continue);
        if (callee.kind() != .attribute) continue;

        const method_token = callee.token_first(.identifier) orelse continue;
        const save_kind = save_method_kind(context.front_text(method_token));
        if (save_kind == .none) continue;
        if (call_has_positional_argument(py_call)) continue;

        const call_receiver = unwrap_parens(callee.child_first() orelse continue);

        const matches_receiver = save_receiver_matches(
            context,
            &.{ .call_receiver = call_receiver, .receiver = receiver },
            method,
        );

        if (!matches_receiver) continue;

        if (!save_reachable_after(context, function, update, &.{
            .receiver = receiver,
            .save_call = call_view.python,
        })) continue;

        if (unsaved_copy_before(context, file, function, &.{
            .receiver_in = receiver,
            .save_call = call_view.python,
        })) continue;

        return save_kind;
    }

    return bulk_updated_after(context, file, function, update);
}

fn bulk_updated_after(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    update: *const Update,
) SaveKind {
    assert(function.category() == .function);
    assert(update.statement_node < context.front.node_count());

    const iterable = enclosing_loop_iterable(context, function, update) orelse return .none;
    for (context.front.nodes_in(.call, function.span())) |position| {
        const call_view = context.view(position);
        if (!belongs_to_function(&.{ .function = function, .view = call_view })) continue;

        const py_call = call_view.python.as_call() orelse continue;
        const callee = unwrap_parens(py_call.callee() orelse continue);
        if (callee.kind() != .attribute) continue;

        const method_token = callee.token_first(.identifier) orelse continue;
        const method_name = context.front_text(method_token);
        const kind: SaveKind = if (std.mem.eql(u8, method_name, "bulk_update"))
            .bulk_update
        else if (std.mem.eql(u8, method_name, "abulk_update"))
            .abulk_update
        else
            continue;

        const call_receiver = unwrap_parens(callee.child_first() orelse continue);
        if (!call_receiver_is_queryset(
            context,
            file,
            function,
            call_receiver,
            call_view.span().offset,
        )) continue;

        const objs = call_argument_or_keyword(context, py_call, 0, "objs") orelse continue;
        if (!same_dotted_path(context, &.{ .left = objs, .right = iterable })) continue;

        const fields = call_argument_or_keyword(context, py_call, 1, "fields") orelse continue;
        if (!fields_contains_attribute(
            context,
            function,
            fields,
            update.attribute,
            call_view.span().offset,
        )) continue;

        if (!save_reachable_after(context, function, update, &.{
            .receiver = iterable,
            .save_call = call_view.python,
        })) continue;

        return kind;
    }

    return .none;
}

fn enclosing_loop_iterable(
    context: *const Context,
    function: View,
    update: *const Update,
) ?PythonView {
    assert(function.category() == .function);
    assert(update.receiver_node < context.front.node_count());

    const receiver = context.view(update.receiver_node).python;
    if (receiver.kind() != .name_node) return null;

    var names = ReceiverNames.empty;

    collect_receiver_names(context, receiver, &names);

    var current = context.view(update.statement_node).python;

    for (0..ancestor_depth_max) |_| {
        const parent = current.parent() orelse return null;
        if (parent.index() == function.index()) return null;

        const is_loop = parent.kind() == .@"for" or parent.kind() == .async_for;

        if (is_loop) {
            const target = parent.child_at(0) orelse return null;

            if (target_binds_any_name(context, target, &names)) {
                const raw_iterator = unwrap_parens(parent.child_at(1) orelse return null);
                const container = unwrap_loop_wrapper(context, raw_iterator);
                if (is_dotted_path(context, container)) return container;
            }
        }

        current = parent;
    }

    return null;
}

fn unwrap_loop_wrapper(context: *const Context, expression: PythonView) PythonView {
    assert(expression.index() < expression.node_count());
    assert(context.front.language == .python);

    const call = expression.as_call() orelse return expression;
    const callee = unwrap_parens(call.callee() orelse return expression);
    if (callee.kind() != .name_node) return expression;

    const token = callee.token_first(.identifier) orelse return expression;
    const name = context.front_text(token);

    const builds_nothing = !std.mem.eql(u8, name, "enumerate") and
        !std.mem.eql(u8, name, "list") and
        !std.mem.eql(u8, name, "tuple");

    if (builds_nothing) {
        return expression;
    }

    var arguments = call.arguments();
    return unwrap_parens(arguments.next() orelse return expression);
}

fn call_argument_or_keyword(
    context: *const Context,
    call: PythonCall,
    positional_index: u32,
    keyword_name: []const u8,
) ?PythonView {
    assert(call.view.kind() == .call);
    assert(keyword_name.len > 0);

    var arguments = call.arguments();
    var index: u32 = 0;

    for (0..arguments.remaining) |_| {
        const argument = arguments.next() orelse break;
        if (index == positional_index) return unwrap_parens(argument);

        index += 1;
    }

    var keywords = call.keywords();

    for (0..keywords.remaining) |_| {
        const kw = keywords.next() orelse break;
        const token = kw.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(token), keyword_name)) continue;
        return unwrap_parens(kw.value() orelse return null);
    }

    return null;
}

fn fields_contains_attribute(
    context: *const Context,
    function: View,
    fields_in: PythonView,
    attribute: []const u8,
    call_offset: u32,
) bool {
    assert(fields_in.index() < fields_in.node_count());
    assert(attribute.len > 0);
    assert(function.category() == .function);
    assert(call_offset <= context.source.len);

    var fields = unwrap_parens(fields_in);

    if (fields.kind() == .name_node) {
        const synthetic: Update = .{
            .attribute = "",
            .offset = call_offset,
            .receiver_node = fields.index(),
            .span = fields.span(),
            .statement_node = fields.index(),
        };

        fields = unwrap_parens(assigned_value_last(context, function, &synthetic) orelse {
            return false;
        });
    }

    switch (fields.kind()) {
        .list, .set, .tuple => {},
        else => return false,
    }

    var items = fields.children();

    for (0..items.remaining) |_| {
        const item = unwrap_parens(items.next() orelse break);
        const text = string_literal_value(context, item) orelse continue;
        if (std.mem.eql(u8, text, attribute)) return true;
    }

    return false;
}

fn check_queryset_updates(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    method: *const MethodContext,
    sink: *Sink,
) void {
    assert(function.category() == .function);
    assert(file.class_count <= class_count_max);

    for (context.front.nodes_in(.call, function.span())) |position| {
        const call_view = context.view(position);
        if (!belongs_to_function(&.{ .function = function, .view = call_view })) continue;

        const py_call = call_view.python.as_call() orelse continue;
        const callee = unwrap_parens(py_call.callee() orelse continue);
        if (callee.kind() != .attribute) continue;

        const method_token = callee.token_first(.identifier) orelse continue;
        const method_name = context.front_text(method_token);
        const is_update = std.mem.eql(u8, method_name, "update");
        const is_aupdate = std.mem.eql(u8, method_name, "aupdate");

        if (!is_update) {
            if (!is_aupdate) continue;
        }

        const call_receiver = unwrap_parens(callee.child_first() orelse continue);
        if (!call_receiver_is_queryset(
            context,
            file,
            function,
            call_receiver,
            call_view.span().offset,
        )) continue;

        var keywords = py_call.keywords();

        for (0..keywords.remaining) |_| {
            const kw = keywords.next() orelse break;

            check_queryset_update_keyword(
                context,
                file,
                function,
                method,
                .{
                    .call_offset = call_view.span().offset,
                    .is_aupdate = is_aupdate,
                    .keyword = kw.view,
                    .queryset = call_receiver,
                },
                sink,
            );
        }
    }
}

fn check_queryset_update_keyword(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    method: *const MethodContext,
    options: struct {
        call_offset: u32,
        is_aupdate: bool,
        keyword: PythonView,
        queryset: PythonView,
    },
    sink: *Sink,
) void {
    assert(options.keyword.kind() == .keyword);
    assert(function.category() == .function);

    const kw = options.keyword.as_keyword() orelse return;
    const name_token = kw.name_token() orelse return;
    const field_name = context.front_text(name_token);
    const value = unwrap_parens(kw.value() orelse return);
    if (uses_f_expression(context, context.tokens_in(value.span()))) return;
    if (has_top_level_string(context.tokens_in(value.span()))) return;

    const receiver = queryset_kw_stale_receiver(
        context,
        file,
        function,
        method,
        &.{
            .call_offset = options.call_offset,
            .field_name = field_name,
            .queryset = options.queryset,
            .value = value,
        },
    ) orelse return;

    assert(receiver.index() < receiver.node_count());

    const text = if (options.is_aupdate)
        "the attribute is updated in Python in aupdate(); use F() or " ++
            "select_for_update() to prevent a lost update"
    else
        "the attribute is updated in Python in update(); use F() or " ++
            "select_for_update() to prevent a lost update";

    sink.report(options.keyword.span(), text);
}

fn queryset_kw_stale_receiver(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    method: *const MethodContext,
    options: *const QuerysetKwOptions,
) ?PythonView {
    assert(options.field_name.len > 0);
    assert(options.value.index() < options.value.node_count());
    assert(function.category() == .function);

    const value = nodes_of(context, options.value);
    const local = queryset_kw_receiver_in(context, file, function, method, options, value);
    if (local != null) return local;

    const before = nodes_before(context, function, options.call_offset);

    if (names_getattr(context, options.value.span())) {
        return queryset_kw_receiver_in(context, file, function, method, options, before);
    }

    const range = source_range(context, function, &.{
        .attribute = options.field_name,
        .until_offset = options.call_offset,
    }) orelse return null;

    const trace = trace_sources(context, function, options.value, range);

    if (trace.overflowed) {
        return queryset_kw_receiver_in(context, file, function, method, options, before);
    }

    for (trace.slice()) |position| {
        const statement = context.view(position).python;
        const by_name = names_getattr(context, statement.span());
        const nodes = if (by_name) before else nodes_of(context, statement);
        const held = queryset_kw_receiver_in(context, file, function, method, options, nodes);
        if (held != null) return held;
    }

    return null;
}

fn names_getattr(context: *const Context, span: Span) bool {
    assert(context.front.language == .python);
    assert(span.end() <= context.source.len);

    var tokens = context.identifiers("getattr", span);

    return tokens.next() != null;
}

fn nodes_of(context: *const Context, node: PythonView) NamePostings.Range {
    assert(node.index() < node.node_count());

    const range: NamePostings.Range = .{
        .first = node.index(),
        .limit = context.node_from(node.span().end()),
    };

    assert(range.first < range.limit);

    return range;
}

fn queryset_kw_receiver_in(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    method: *const MethodContext,
    options: *const QuerysetKwOptions,
    range: NamePostings.Range,
) ?PythonView {
    assert(options.field_name.len > 0);
    assert(range.first <= range.limit);
    assert(function.category() == .function);

    for (range.first..range.limit) |position| {
        const candidate = options.value.at(@intCast(position));
        if (candidate.kind() != .attribute) continue;

        const token = candidate.token_first(.identifier) orelse continue;
        if (!std.mem.eql(u8, context.front_text(token), options.field_name)) continue;

        const receiver = unwrap_parens(candidate.child_first() orelse continue);
        if (!is_dotted_path(context, receiver)) continue;

        if (!updates_same_attribute_in_python(context, function, &.{
            .attribute = options.field_name,
            .receiver = receiver,
            .rhs = options.value,
            .until_offset = options.call_offset,
        })) continue;

        if (receiver_kind_for_expression(
            context,
            file,
            function,
            method,
            receiver,
            options.call_offset,
        ) == .non_model) continue;

        if (!queryset_holds_receiver(context, function, method, &.{
            .call_offset = options.call_offset,
            .queryset = options.queryset,
            .receiver = receiver,
        })) continue;

        return receiver;
    }

    return null;
}

fn queryset_holds_receiver(
    context: *const Context,
    function: View,
    method: *const MethodContext,
    probe: *const RowProbe,
) bool {
    assert(function.category() == .function);
    assert(probe.receiver.index() < probe.receiver.node_count());

    var current = unwrap_await_and_parens(probe.queryset);
    var relation: RowRelation = .unnamed;

    for (0..unwrap_depth_max) |_| {
        switch (current.kind()) {
            .call => {
                const call = current.as_call() orelse return false;
                const callee = unwrap_parens(call.callee() orelse return false);

                switch (call_row_relation(context, function, current, probe)) {
                    .other => return false,
                    .same => relation = .same,
                    .unnamed => {},
                }

                current = unwrap_await_and_parens(callee.child_first() orelse return false);
            },
            .name_node => {
                current = unwrap_await_and_parens(assigned_value_last(context, function, &.{
                    .attribute = "",
                    .offset = probe.call_offset,
                    .receiver_node = current.index(),
                    .span = current.span(),
                    .statement_node = current.index(),
                }) orelse return relation == .same);
            },
            .attribute => {
                if (relation == .same) return true;
                return manager_model_holds(context, function, method, current, probe);
            },
            else => return relation == .same,
        }
    }

    return false;
}

fn call_row_relation(
    context: *const Context,
    function: View,
    call: PythonView,
    probe: *const RowProbe,
) RowRelation {
    assert(call.kind() == .call);
    assert(function.category() == .function);

    const callee = (call.as_call() orelse return .unnamed).callee() orelse return .unnamed;
    const method_name = path_last_segment(context, callee) orelse return .unnamed;
    const is_excluded = std.mem.eql(u8, method_name, "exclude");
    var relation: RowRelation = .unnamed;

    for (callee.index() + 1..call.node_count()) |position| {
        const node = call.at(@intCast(position));
        if (node.token_start() >= call.token_end()) break;
        if (node.token_start() < callee.token_end()) continue;

        const keyword = node.as_keyword() orelse continue;
        const token = keyword.name_token() orelse continue;
        if (!scan.word_in(&queryset_key_names, context.front_text(token))) continue;

        const value = unwrap_parens(keyword.value() orelse continue);
        const names_row = key_names_receiver(context, function, value, probe);
        const is_negated = is_excluded != sits_under_invert(context, node, call.index());

        if (names_row) {
            if (is_negated) return .other;

            relation = .same;
        } else {
            if (is_negated) continue;
            if (relation == .unnamed) relation = .other;
        }
    }

    return relation;
}

fn sits_under_invert(context: *const Context, node: PythonView, limit: u32) bool {
    assert(node.index() > limit);
    assert(context.front.language == .python);

    var current = node;
    var inverted = false;

    for (0..ancestor_depth_max) |_| {
        current = current.parent() orelse break;
        if (current.index() <= limit) break;
        if (current.kind() != .unary_op) continue;
        if (current.token_first(.tilde) != null) inverted = !inverted;
    }

    return inverted;
}

fn key_names_receiver(
    context: *const Context,
    function: View,
    value: PythonView,
    probe: *const RowProbe,
) bool {
    assert(function.category() == .function);
    assert(value.index() < value.node_count());
    assert(probe.receiver.index() < probe.receiver.node_count());

    if (value_holds_key_of(context, &.{ .receiver = probe.receiver, .value = value })) return true;

    if (value.kind() == .name_node) {
        if (assigned_before(context, function, value, probe.call_offset)) |assigned| {
            if (value_holds_key_of(context, &.{ .receiver = probe.receiver, .value = assigned })) {
                return true;
            }
        }
    }

    const fetched = assigned_before(context, function, probe.receiver, probe.call_offset) orelse
        return false;

    for (fetched.index()..fetched.node_count()) |position| {
        const node = fetched.at(@intCast(position));
        if (node.token_start() >= fetched.token_end()) return false;

        const keyword = node.as_keyword() orelse continue;
        const token = keyword.name_token() orelse continue;
        if (!scan.word_in(&queryset_key_names, context.front_text(token))) continue;

        const fetched_key = keyword.value() orelse continue;
        if (same_dotted_path(context, &.{ .left = fetched_key, .right = value })) return true;
    }

    return false;
}

fn assigned_before(
    context: *const Context,
    function: View,
    path: PythonView,
    offset: u32,
) ?PythonView {
    assert(function.category() == .function);
    assert(path.index() < path.node_count());
    assert(offset <= context.source.len);

    return assigned_value_last(context, function, &.{
        .attribute = "",
        .offset = offset,
        .receiver_node = path.index(),
        .span = path.span(),
        .statement_node = path.index(),
    });
}

fn value_holds_key_of(
    context: *const Context,
    options: *const struct { receiver: PythonView, value: PythonView },
) bool {
    assert(options.value.index() < options.value.node_count());
    assert(options.receiver.index() < options.receiver.node_count());

    if (same_dotted_path(context, &.{ .left = options.value, .right = options.receiver })) {
        return true;
    }

    for (options.value.index()..options.value.node_count()) |position| {
        const node = options.value.at(@intCast(position));
        if (node.token_start() >= options.value.token_end()) return false;

        for ([_][]const u8{ "id", "pk" }) |attribute| {
            if (attribute_matches(context, &.{
                .attribute = attribute,
                .node = node,
                .receiver = options.receiver,
            })) return true;
        }

        const parent = node.parent() orelse continue;
        if (node.index() == options.value.index()) continue;

        switch (parent.kind()) {
            .list, .set, .tuple => {},
            else => continue,
        }

        if (same_dotted_path(context, &.{ .left = node, .right = options.receiver })) return true;
    }

    return false;
}

fn manager_model_holds(
    context: *const Context,
    function: View,
    method: *const MethodContext,
    manager: PythonView,
    probe: *const RowProbe,
) bool {
    assert(manager.kind() == .attribute);
    assert(function.category() == .function);

    const token = manager.token_first(.identifier) orelse return false;
    if (!scan.word_in(&queryset_manager_names, context.front_text(token))) return false;

    const owner = unwrap_parens(manager.child_first() orelse return false);
    const receiver = probe.receiver;

    if (owner.as_call()) |call| {
        const callee = path_last_segment(context, call.callee() orelse return false) orelse
            return false;

        if (!std.mem.eql(u8, callee, "type")) return false;

        var arguments = call.arguments();
        const argument = arguments.next() orelse return false;
        return same_dotted_path(context, &.{ .left = argument, .right = receiver });
    }

    if (attribute_matches(context, &.{
        .attribute = "__class__",
        .node = owner,
        .receiver = receiver,
    })) return true;

    const model = path_last_segment(context, owner) orelse return false;

    return receiver_model_named(context, function, method, &.{
        .model = model,
        .offset = probe.call_offset,
        .receiver = receiver,
    });
}

fn receiver_model_named(
    context: *const Context,
    function: View,
    method: *const MethodContext,
    options: *const struct { model: []const u8, offset: u32, receiver: PythonView },
) bool {
    assert(function.category() == .function);
    assert(options.model.len > 0);

    const segment = path_last_segment(context, options.receiver) orelse "";

    if (options.receiver.kind() == .name_node) {
        if (method.self_name) |self_name| {
            if (std.mem.eql(u8, segment, self_name)) {
                const class = context.view(method.class_node.?).as_container() orelse return false;
                const token = class.name_token() orelse return false;
                return std.mem.eql(u8, context.front_text(token), options.model);
            }
        }

        if (parameter_annotation_of(context, function, segment)) |annotation| {
            return span_names_word(context, annotation.span(), options.model);
        }
    }

    if (assigned_before(context, function, options.receiver, options.offset)) |value| {
        if (span_names_word(context, value.span(), options.model)) return true;
        if (names_a_class(context, value)) return false;
    }

    if (segment.len == 0) return false;
    return snake_matches_pascal(&.{ .pascal = options.model, .snake = segment });
}

fn parameter_annotation_of(
    context: *const Context,
    function: View,
    name: []const u8,
) ?PythonView {
    assert(function.category() == .function);
    assert(context.front.language == .python);

    const function_def = function.python.as_function() orelse return null;
    var parameters = function_def.parameters();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;
        const token = parameter.name_token() orelse continue;
        if (std.mem.eql(u8, context.front_text(token), name)) return parameter.annotation();
    }

    return null;
}

fn span_names_word(context: *const Context, span: Span, word: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(word.len > 0);

    for (context.tokens_in(span)) |token| {
        switch (token.kind) {
            .identifier => if (std.mem.eql(u8, context.text(token), word)) return true,
            .string => {
                const text = std.mem.trim(u8, context.text(token), quote_bytes);
                if (std.mem.eql(u8, text, word)) return true;
            },
            else => {},
        }
    }

    return false;
}

fn names_a_class(context: *const Context, value: PythonView) bool {
    assert(value.index() < value.node_count());
    assert(context.front.language == .python);

    for (context.tokens_in(value.span())) |token| {
        if (token.kind != .identifier) continue;
        if (std.ascii.isUpper(context.text(token)[0])) return true;
    }

    return false;
}

fn call_receiver_is_queryset(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    receiver_in: PythonView,
    call_offset: u32,
) bool {
    assert(receiver_in.index() < receiver_in.node_count());
    assert(function.category() == .function);
    assert(call_offset <= context.source.len);

    var current = unwrap_await_and_parens(receiver_in);
    var saw_qs_method = false;
    var alias_hops: u32 = 0;

    for (0..unwrap_depth_max) |_| {
        if (current.kind() == .call) {
            const call = current.as_call() orelse return false;
            const callee = unwrap_parens(call.callee() orelse return false);
            if (callee.kind() != .attribute) return false;

            const token = callee.token_first(.identifier) orelse return false;
            if (!scan.word_in(&queryset_chain_methods, context.front_text(token))) return false;

            saw_qs_method = true;
            current = unwrap_await_and_parens(callee.child_first() orelse return false);

            continue;
        }

        if (current.kind() == .attribute) {
            const token = current.token_first(.identifier) orelse return false;
            const attribute = context.front_text(token);
            const is_manager = scan.word_in(&queryset_manager_names, attribute);

            if (!is_manager) {
                if (!saw_qs_method) return false;
            }

            const root = path_root_name(context, current) orelse return true;
            if (file.class_named(root)) |entry| return entry.is_model;
            return true;
        }

        if (current.kind() == .name_node) {
            if (alias_hops < 8) {
                const synthetic: Update = .{
                    .attribute = "",
                    .offset = call_offset,
                    .receiver_node = current.index(),
                    .span = current.span(),
                    .statement_node = current.index(),
                };

                if (assigned_value_last(context, function, &synthetic)) |assigned| {
                    alias_hops += 1;
                    current = unwrap_await_and_parens(assigned);

                    continue;
                }
            }

            return saw_qs_method;
        }

        return false;
    }

    return false;
}

fn save_reachable_after(
    context: *const Context,
    function: View,
    update: *const Update,
    options: *const struct { receiver: PythonView, save_call: PythonView },
) bool {
    assert(function.category() == .function);
    assert(update.statement_node < context.front.node_count());
    assert(options.save_call.index() < options.save_call.node_count());
    assert(options.receiver.index() < options.receiver.node_count());

    var names = ReceiverNames.empty;

    collect_receiver_names(context, options.receiver, &names);

    var u_chain: [ancestor_depth_max]u32 = undefined;
    var s_chain: [ancestor_depth_max]u32 = undefined;

    const u_length = ancestors_to_function(
        context.view(update.statement_node).python,
        function.index(),
        &u_chain,
    );

    const s_length = ancestors_to_function(options.save_call, function.index(), &s_chain);
    if (u_length < 2) return false;
    if (s_length < 2) return false;

    const length_min = @min(u_length, s_length);
    var lca_position: u32 = 0;

    for (0..length_min) |index| {
        if (u_chain[index] != s_chain[index]) break;

        lca_position = @intCast(index);
    }

    if (descent_rebinds_receiver(
        context,
        s_chain[lca_position + 1 .. s_length],
        &names,
        options.receiver,
    )) return false;

    if (options.save_call.span().offset >= update.span.end()) {
        if (lca_position + 1 < length_min) {
            if (direct_forward_reachable(
                context,
                &.{ .s_chain = s_chain[0..s_length], .u_chain = u_chain[0..u_length] },
                lca_position,
                &names,
                options.receiver,
            )) return true;
        }
    }

    return loop_back_edge_reachable(
        context,
        &.{ .s_chain = s_chain[0..s_length], .u_chain = u_chain[0..u_length] },
        lca_position,
        &names,
        options.receiver,
    );
}

fn direct_forward_reachable(
    context: *const Context,
    options: *const struct { s_chain: []const u32, u_chain: []const u32 },
    lca_position: u32,
    names: *const ReceiverNames,
    receiver: PythonView,
) bool {
    assert(lca_position + 1 < options.u_chain.len);
    assert(lca_position + 1 < options.s_chain.len);

    const lca = context.view(options.u_chain[lca_position]).python;
    const u_child = context.view(options.u_chain[lca_position + 1]).python;
    const s_child = context.view(options.s_chain[lca_position + 1]).python;
    const below = options.u_chain[lca_position + 1 ..];

    switch (lca.kind()) {
        .@"if", .match => return false,
        .@"try", .try_star => {
            if (s_child.kind() == .finally_clause) return true;
            if (u_child.kind() != .block) return false;

            const walked = walk_up_from_update(context, below, names, receiver);
            if (walked.rebound) return false;
            if (s_child.kind() == .else_clause) return walked.outcomes.falls_through;
            if (s_child.kind() == .except_handler) return true;

            return false;
        },
        .@"for", .async_for, .@"while" => {
            if (u_child.kind() != .block) return false;
            if (s_child.kind() != .else_clause) return false;

            const walked = walk_up_from_update(context, below, names, receiver);
            if (walked.rebound) return false;
            return walked.outcomes.falls_through or walked.outcomes.continues;
        },
        .block => {
            if (u_child.index() >= s_child.index()) return false;

            const walked = walk_up_from_update(context, below, names, receiver);
            if (walked.rebound) return false;
            if (!walked.outcomes.falls_through) return false;

            const between = scan_block_range(context, lca, &.{
                .after = u_child.index(),
                .before = s_child.index(),
                .names = names,
                .receiver = receiver,
            });

            return !between.rebound and between.outcomes.falls_through;
        },
        else => return false,
    }
}

fn loop_back_edge_reachable(
    context: *const Context,
    options: *const struct { s_chain: []const u32, u_chain: []const u32 },
    lca_position: u32,
    names: *const ReceiverNames,
    receiver: PythonView,
) bool {
    assert(lca_position < options.u_chain.len);
    assert(lca_position < options.s_chain.len);

    var step: u32 = 0;

    for (0..lca_position + 1) |_| {
        const position = lca_position - step;

        step += 1;

        const anc = context.view(options.u_chain[position]).python;

        const is_loop = anc.kind() == .@"for" or
            anc.kind() == .async_for or
            anc.kind() == .@"while";

        if (!is_loop) continue;
        if (position + 2 >= options.u_chain.len) continue;
        if (position + 2 >= options.s_chain.len) continue;

        const loop_block = anc.child_first_of(.block) orelse continue;
        if (options.u_chain[position + 1] != loop_block.index()) continue;
        if (options.s_chain[position + 1] != loop_block.index()) continue;

        switch (anc.kind()) {
            .@"for", .async_for => {
                if (anc.child_first()) |target| {
                    if (target_binds_any_name(context, target, names)) continue;
                }
            },
            else => {},
        }

        const tail = walk_up_from_update(
            context,
            options.u_chain[position + 1 ..],
            names,
            receiver,
        );

        if (tail.rebound) continue;

        if (!tail.outcomes.falls_through) {
            if (!tail.outcomes.continues) continue;
        }

        const head = scan_block_range(context, loop_block, &.{
            .after = null,
            .before = options.s_chain[position + 2],
            .names = names,
            .receiver = receiver,
        });

        if (!head.rebound) {
            if (head.outcomes.falls_through) return true;
        }
    }

    return false;
}

fn walk_up_from_update(
    context: *const Context,
    chain: []const u32,
    names: *const ReceiverNames,
    receiver: PythonView,
) WalkOutcome {
    assert(chain.len >= 1);
    assert(chain.len <= ancestor_depth_max);

    var state: Outcomes = .{ .falls_through = true };
    var rebound = false;
    var index: usize = chain.len - 1;

    for (0..chain.len - 1) |_| {
        const child = chain[index];

        index -= 1;

        const parent = context.view(chain[index]).python;

        switch (parent.kind()) {
            .block => {
                if (!state.falls_through) continue;
                if (rebound) continue;

                const after = scan_block_range(context, parent, &.{
                    .after = child,
                    .before = null,
                    .names = names,
                    .receiver = receiver,
                });

                rebound = rebound or after.rebound;
                state.breaks = state.breaks or after.outcomes.breaks;
                state.continues = state.continues or after.outcomes.continues;
                state.returns_or_raises = state.returns_or_raises or
                    after.outcomes.returns_or_raises;
                state.falls_through = after.outcomes.falls_through;
            },
            .@"for", .async_for, .@"while" => {
                const exited_loop = state.falls_through or state.continues or state.breaks;

                state = .{
                    .falls_through = exited_loop,
                    .returns_or_raises = state.returns_or_raises,
                };
            },
            .@"try", .try_star => {
                const fin = parent.child_first_of(.finally_clause) orelse continue;
                const fin_block = fin.child_first_of(.block) orelse continue;
                const fin_out = block_outcomes(fin_block);
                if (!fin_out.falls_through) state = fin_out;
            },
            else => {},
        }
    }

    return .{ .outcomes = state, .rebound = rebound };
}

fn scan_block_range(
    context: *const Context,
    block: PythonView,
    options: *const struct {
        after: ?u32,
        before: ?u32,
        names: *const ReceiverNames,
        receiver: PythonView,
    },
) WalkOutcome {
    assert(block.kind() == .block);
    assert(block.index() < block.node_count());
    assert(options.receiver.index() < options.receiver.node_count());

    var state: Outcomes = .{ .falls_through = true };
    var rebound = false;
    var started = options.after == null;
    var statements = block.children();

    for (0..statements.remaining) |_| {
        const statement = statements.next() orelse break;

        if (!started) {
            if (statement.index() == options.after.?) started = true;

            continue;
        }

        if (options.before) |limit| {
            if (statement.index() >= limit) break;
        }

        if (!state.falls_through) break;
        if (rebound) break;

        rebound = statement_rebinds_receiver(context, options.names, &.{
            .receiver = options.receiver,
            .statement = statement,
        }) or
            header_rebinds_receiver(context, statement, options.names);

        if (rebound) break;

        const out = statement_outcomes(statement);

        state.breaks = state.breaks or out.breaks;
        state.continues = state.continues or out.continues;
        state.returns_or_raises = state.returns_or_raises or out.returns_or_raises;
        state.falls_through = out.falls_through;
    }

    return .{ .outcomes = state, .rebound = rebound };
}

fn block_outcomes(block: PythonView) Outcomes {
    assert(block.kind() == .block);
    assert(block.index() < block.node_count());

    return node_outcomes(block);
}

fn statement_outcomes(statement: PythonView) Outcomes {
    assert(statement.index() < statement.node_count());
    assert(statement.token_start() <= statement.token_end());

    return node_outcomes(statement);
}

fn node_outcomes(root: PythonView) Outcomes {
    assert(root.index() < root.node_count());
    assert(root.token_start() <= root.token_end());

    var stack: [configuration_stack_max]CfgFrame = undefined;
    var depth: u32 = 0;
    var result: ?Outcomes = null;
    var push_next: ?PythonView = root;

    for (0..configuration_stack_max * 16) |_| {
        if (push_next) |node| {
            push_next = null;

            if (simple_outcomes(node)) |direct| {
                result = direct;
            } else if (depth >= configuration_stack_max) {
                result = .{ .falls_through = true };
            } else {
                stack[depth] = open_configuration_frame(node);
                depth += 1;
            }

            continue;
        }

        if (depth == 0) return result orelse .{ .falls_through = true };

        const frame = &stack[depth - 1];

        if (result) |child_out| {
            result = null;
            apply_configuration_child(frame, child_out);
        }

        if (next_configuration_child(frame)) |child| {
            push_next = child;
        } else {
            result = finish_configuration_frame(frame);
            depth -= 1;
        }
    }

    return .{ .falls_through = true };
}

fn simple_outcomes(node: PythonView) ?Outcomes {
    assert(node.index() < node.node_count());
    assert(node.token_start() <= node.token_end());

    return switch (node.kind()) {
        .@"return", .raise => .{ .returns_or_raises = true },
        .@"break" => .{ .breaks = true },
        .@"continue" => .{ .continues = true },
        .block, .@"if", .else_clause, .with, .async_with, .@"try", .try_star, .match => null,
        else => .{ .falls_through = true },
    };
}

fn open_configuration_frame(node: PythonView) CfgFrame {
    assert(node.index() < node.node_count());
    assert(simple_outcomes(node) == null);

    return switch (node.kind()) {
        .block => .{
            .accumulated = .{ .falls_through = true },
            .child = node.child_first(),
            .has_else = true,
            .kind = .sequence,
            .node = node,
        },
        .else_clause, .with, .async_with => .{
            .accumulated = .{ .falls_through = true },
            .child = node.child_first_of(.block) orelse node.child_first_of(.@"if"),
            .has_else = true,
            .kind = .sequence,
            .node = node,
        },
        .@"if" => .{
            .accumulated = .{},
            .child = node.child_first_of(.block),
            .has_else = node.child_first_of(.else_clause) != null,
            .kind = .branch_union,
            .node = node,
        },
        .match => .{
            .accumulated = .{},
            .child = node.child_first_of(.match_case),
            .has_else = match_has_wildcard(node),
            .kind = .branch_union,
            .node = node,
        },
        .@"try", .try_star => .{
            .accumulated = .{},
            .child = node.child_first_of(.block),
            .has_else = true,
            .kind = .branch_union,
            .node = node,
        },
        else => .{
            .accumulated = .{ .falls_through = true },
            .child = null,
            .has_else = true,
            .kind = .sequence,
            .node = node,
        },
    };
}

fn apply_configuration_child(frame: *CfgFrame, child_out: Outcomes) void {
    assert(frame.node.index() < frame.node.node_count());
    assert(frame.kind == .sequence or frame.kind == .branch_union);

    if (frame.kind == .sequence) {
        frame.accumulated.breaks = frame.accumulated.breaks or child_out.breaks;
        frame.accumulated.continues = frame.accumulated.continues or child_out.continues;

        frame.accumulated.returns_or_raises = frame.accumulated.returns_or_raises or
            child_out.returns_or_raises;

        frame.accumulated.falls_through = child_out.falls_through;
        if (!frame.accumulated.falls_through) frame.child = null;
    } else {
        frame.accumulated = Outcomes.merge(&.{ .left = frame.accumulated, .right = child_out });
    }
}

fn next_configuration_child(frame: *CfgFrame) ?PythonView {
    assert(frame.node.index() < frame.node.node_count());

    const current = frame.child orelse return null;

    switch (frame.node.kind()) {
        .block => {
            frame.child = current.sibling_next();

            return current;
        },
        .@"if" => {
            frame.child = if (current.kind() == .block)
                frame.node.child_first_of(.else_clause)
            else
                null;

            return current;
        },
        .match => {
            frame.child = current.sibling_next();

            return current.child_first_of(.block) orelse current;
        },
        .@"try", .try_star => {
            var sibling = current.sibling_next();

            for (0..32) |_| {
                const held = sibling orelse break;

                switch (held.kind()) {
                    .else_clause, .except_handler => break,
                    else => sibling = held.sibling_next(),
                }
            }

            frame.child = sibling;

            return switch (current.kind()) {
                .else_clause, .except_handler => current.child_first_of(.block) orelse current,
                else => current,
            };
        },
        else => {
            frame.child = null;

            return current;
        },
    }
}

fn finish_configuration_frame(frame: *const CfgFrame) Outcomes {
    assert(frame.node.index() < frame.node.node_count());
    assert(frame.kind == .sequence or frame.kind == .branch_union);

    var out = frame.accumulated;

    if (frame.kind == .branch_union) {
        if (!frame.has_else) out.falls_through = true;
    }

    return out;
}

fn match_has_wildcard(match_node: PythonView) bool {
    assert(match_node.kind() == .match);
    assert(match_node.index() < match_node.node_count());

    var cases = match_node.children_of(.match_case);

    for (0..cases.remaining) |_| {
        const case_node = cases.next() orelse break;
        const pattern = case_node.child_first() orelse continue;
        if (pattern.kind() != .match_as) continue;
        if (case_node.children().count() > 2) continue;
        if (pattern.children().count() == 0) return true;
    }

    return false;
}

fn ancestors_to_function(
    node: PythonView,
    function_node: u32,
    out: *[ancestor_depth_max]u32,
) u32 {
    assert(node.index() < node.node_count());
    assert(function_node < node.node_count());

    var reversed: [ancestor_depth_max]u32 = undefined;
    var count: u32 = 0;
    var current = node;

    for (0..ancestor_depth_max) |_| {
        reversed[count] = current.index();
        count += 1;
        if (current.index() == function_node) break;

        current = current.parent() orelse return 0;
    }

    if (count == 0) return 0;
    if (reversed[count - 1] != function_node) return 0;

    for (0..count) |index| out[index] = reversed[count - 1 - index];

    assert(count <= ancestor_depth_max);
    assert(out[0] == function_node);

    return count;
}

fn collect_receiver_names(context: *const Context, receiver: PythonView, out: *ReceiverNames) void {
    assert(context.front.language == .python);
    assert(receiver.index() < receiver.node_count());

    var current = unwrap_parens(receiver);

    for (0..scylla.limits.parse_depth_max) |_| {
        switch (current.kind()) {
            .name_node => {
                if (current.token_first(.identifier)) |token| out.push(context.front_text(token));

                return;
            },
            .attribute => current = unwrap_parens(current.child_first() orelse return),
            .subscript => {
                push_subscript_index_name(context, current, out);

                current = unwrap_parens(current.child_first() orelse return);
            },
            else => return,
        }
    }
}

fn push_subscript_index_name(
    context: *const Context,
    subscript: PythonView,
    out: *ReceiverNames,
) void {
    assert(context.front.language == .python);
    assert(subscript.kind() == .subscript);

    const index_node = subscript.child_at(1) orelse return;
    const unwrapped = unwrap_parens(index_node);
    if (unwrapped.kind() != .name_node) return;

    const token = unwrapped.token_first(.identifier) orelse return;

    out.push(context.front_text(token));
}

fn statement_rebinds_receiver(
    context: *const Context,
    names: *const ReceiverNames,
    options: *const struct { receiver: PythonView, statement: PythonView },
) bool {
    assert(context.front.language == .python);
    assert(options.statement.index() < options.statement.node_count());

    if (statement_binds_name(context, options.statement, names)) return true;

    switch (options.statement.kind()) {
        .assign, .ann_assign, .aug_assign => {},
        else => return false,
    }

    const assign = options.statement.as_assign() orelse return false;
    var targets = assign.targets();

    for (0..targets.remaining) |_| {
        const target = targets.next() orelse break;
        if (same_dotted_path(context, &.{ .left = target, .right = options.receiver })) return true;
    }

    return false;
}

fn statement_binds_name(
    context: *const Context,
    statement: PythonView,
    names: *const ReceiverNames,
) bool {
    assert(context.front.language == .python);
    assert(statement.index() < statement.node_count());

    switch (statement.kind()) {
        .assign, .ann_assign, .aug_assign => {
            const assign = statement.as_assign() orelse return false;
            var targets = assign.targets();

            for (0..targets.remaining) |_| {
                const target = targets.next() orelse break;
                if (target_binds_any_name(context, target, names)) return true;
            }

            return false;
        },
        .@"for", .async_for, .named_expr => {
            const target = statement.child_first() orelse return false;
            return target_binds_any_name(context, target, names);
        },
        .with, .async_with => {
            var items = statement.children_of(.with_item);

            for (0..items.remaining) |_| {
                const item = items.next() orelse break;
                const target = item.child_at(1) orelse continue;
                if (target_binds_any_name(context, target, names)) return true;
            }

            return false;
        },
        else => return false,
    }
}

fn header_rebinds_receiver(
    context: *const Context,
    statement: PythonView,
    names: *const ReceiverNames,
) bool {
    assert(context.front.language == .python);
    assert(statement.index() < statement.node_count());

    const limit = if (statement.child_first_of(.block)) |body|
        body.token_start()
    else
        statement.token_end();

    for (statement.index() + 1..statement.node_count()) |position| {
        const node = statement.at(@intCast(position));
        if (node.token_start() >= limit) return false;
        if (node.kind() != .named_expr) continue;
        if (node_sits_in_lambda(node, statement.index())) continue;

        const target = node.child_first() orelse continue;
        if (target_binds_any_name(context, target, names)) return true;
    }

    return false;
}

fn node_sits_in_lambda(node: PythonView, limit: u32) bool {
    assert(node.index() > limit);

    var current = node;

    for (0..ancestor_depth_max) |_| {
        current = current.parent() orelse return false;
        if (current.index() <= limit) return false;
        if (current.kind() == .lambda) return true;
    }

    return false;
}

fn descent_rebinds_receiver(
    context: *const Context,
    chain: []const u32,
    names: *const ReceiverNames,
    receiver: PythonView,
) bool {
    assert(chain.len >= 1);
    assert(chain.len <= ancestor_depth_max);

    for (chain[0 .. chain.len - 1], chain[1..]) |held, child| {
        const node = context.view(held).python;

        if (node.kind() == .block) {
            const before = scan_block_range(context, node, &.{
                .after = null,
                .before = child,
                .names = names,
                .receiver = receiver,
            });

            if (before.rebound) return true;

            continue;
        }

        if (context.view(child).python.kind() != .block) continue;

        if (statement_rebinds_receiver(context, names, &.{
            .receiver = receiver,
            .statement = node,
        })) return true;

        if (header_rebinds_receiver(context, node, names)) return true;
    }

    return false;
}

fn target_binds_any_name(
    context: *const Context,
    target_in: PythonView,
    names: *const ReceiverNames,
) bool {
    assert(context.front.language == .python);
    assert(target_in.index() < target_in.node_count());

    var stack: [tuple_pair_max]PythonView = undefined;
    var count: u32 = 1;

    stack[0] = target_in;

    for (0..tuple_pair_max * 4) |_| {
        if (count == 0) break;

        count -= 1;

        const current = unwrap_parens(stack[count]);

        switch (current.kind()) {
            .name_node => {
                const token = current.token_first(.identifier) orelse continue;
                if (names.contains(context.front_text(token))) return true;
            },
            .list, .starred, .tuple => {
                var children = current.children();

                for (0..children.remaining) |_| {
                    const child = children.next() orelse break;
                    if (count >= tuple_pair_max) break;

                    stack[count] = child;
                    count += 1;
                }
            },
            else => {},
        }
    }

    return false;
}

fn save_method_kind(name: []const u8) SaveKind {
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, name, "save")) return .save;
    if (std.mem.eql(u8, name, "asave")) return .asave;

    return .none;
}

fn call_has_positional_argument(py_call: PythonCall) bool {
    assert(py_call.view.kind() == .call);
    assert(py_call.view.index() < py_call.view.node_count());

    var arguments = py_call.arguments();

    for (0..arguments.remaining) |_| {
        const argument = arguments.next() orelse break;
        if (argument.kind() != .starred) return true;
    }

    return false;
}

fn save_receiver_matches(
    context: *const Context,
    options: *const struct { call_receiver: PythonView, receiver: PythonView },
    method: *const MethodContext,
) bool {
    assert(context.front.language == .python);
    assert(options.call_receiver.index() < options.call_receiver.node_count());
    assert(options.receiver.index() < options.receiver.node_count());
    if (method.self_name != null) assert(method.class_node != null);

    if (same_dotted_path(
        context,
        &.{ .left = options.call_receiver, .right = options.receiver },
    )) return true;

    const super_call = options.call_receiver.as_call() orelse return false;
    const super_callee = unwrap_parens(super_call.callee() orelse return false);
    if (super_callee.kind() != .name_node) return false;

    const super_token = super_callee.token_first(.identifier) orelse return false;
    if (!std.mem.eql(u8, context.front_text(super_token), "super")) return false;

    var arguments = super_call.arguments();
    const first = arguments.next();

    if (first == null) {
        if (method.class_node == null) return false;

        const self_name = method.self_name orelse return false;
        if (options.receiver.kind() != .name_node) return false;

        const token = options.receiver.token_first(.identifier) orelse return false;
        return std.mem.eql(u8, context.front_text(token), self_name);
    }

    const second = arguments.next() orelse return false;
    if (arguments.next() != null) return false;

    return same_dotted_path(context, &.{ .left = second, .right = options.receiver });
}

fn unsaved_copy_before(
    context: *const Context,
    file: *const FileInfo,
    function: View,
    options: *const struct { receiver_in: PythonView, save_call: PythonView },
) bool {
    assert(function.category() == .function);
    assert(options.receiver_in.index() < options.receiver_in.node_count());

    var receiver = options.receiver_in;
    var until = options.save_call;

    for (0..unsaved_copy_hop_max) |_| {
        const assigned = assigned_before(context, function, receiver, until.span().offset);
        const since = if (assigned) |value| value.span().offset else 0;

        if (key_reset_between(context, function, receiver, &.{
            .since = since,
            .until = until,
        })) return true;

        const value = assigned orelse return false;

        receiver = copied_source(context, file, value) orelse return false;
        until = value;
    }

    return false;
}

fn key_reset_between(
    context: *const Context,
    function: View,
    receiver: PythonView,
    options: *const struct { since: u32, until: PythonView },
) bool {
    assert(function.category() == .function);
    assert(receiver.index() < receiver.node_count());

    const since = @max(function.span().offset, options.since);
    const until = @max(since, options.until.span().offset);
    const between: Span = .{ .length = until - since, .offset = since };

    for (context.front.nodes_in(.declaration, between)) |position| {
        const view = context.view(position);
        if (!belongs_to_function(&.{ .function = function, .view = view })) continue;

        switch (view.python.kind()) {
            .ann_assign, .assign => {},
            else => continue,
        }

        if (!resets_key(context, &.{ .receiver = receiver, .statement = view.python })) continue;

        if (statement_always_precedes(&.{ .later = options.until, .statement = view.python })) {
            return true;
        }
    }

    return false;
}

fn resets_key(
    context: *const Context,
    options: *const struct { receiver: PythonView, statement: PythonView },
) bool {
    assert(options.statement.index() < options.statement.node_count());
    assert(options.receiver.index() < options.receiver.node_count());

    var pairs: AssignPairs = .empty;

    collect_assign_pairs(options.statement, &pairs);

    for (pairs.slice()) |*pair| {
        const value = pair.value orelse continue;
        if (!is_constant_token(unwrap_parens(value), .none_keyword)) continue;

        for ([_][]const u8{ "id", "pk" }) |attribute| {
            if (attribute_matches(context, &.{
                .attribute = attribute,
                .node = pair.target,
                .receiver = options.receiver,
            })) return true;
        }
    }

    return false;
}

fn statement_always_precedes(
    options: *const struct { later: PythonView, statement: PythonView },
) bool {
    assert(options.statement.index() < options.statement.node_count());
    assert(options.later.index() < options.later.node_count());

    var current = options.statement;

    for (0..ancestor_depth_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .async_with, .block, .module, .with => {},
            else => return false,
        }

        if (parent.token_start() <= options.later.token_start()) {
            if (options.later.token_end() <= parent.token_end()) return true;
        }

        current = parent;
    }

    return false;
}

fn copied_source(
    context: *const Context,
    file: *const FileInfo,
    value: PythonView,
) ?PythonView {
    assert(value.index() < value.node_count());
    assert(file.copy_module_count <= copy_module_max);

    const call = unwrap_parens(value).as_call() orelse return null;
    const callee = unwrap_parens(call.callee() orelse return null);
    const name = path_last_segment(context, callee) orelse return null;
    const is_copy = std.mem.eql(u8, name, "copy") or std.mem.eql(u8, name, "deepcopy");
    if (!is_copy) return null;

    if (callee.kind() == .attribute) {
        const owner = path_last_segment(context, callee.child_first() orelse return null) orelse
            return null;

        const is_module = std.mem.eql(u8, owner, "copy") or
            list_contains(file.copy_modules[0..file.copy_module_count], owner);

        if (!is_module) return null;
    }

    var arguments = call.arguments();
    const source = unwrap_parens(arguments.next() orelse return null);
    if (!is_dotted_path(context, source)) return null;
    return source;
}

fn attribute_matches(context: *const Context, probe: *const AttributeProbe) bool {
    assert(context.front.language == .python);
    assert(probe.node.index() < probe.node.node_count());
    assert(probe.receiver.index() < probe.receiver.node_count());
    assert(probe.attribute.len > 0);

    if (probe.node.kind() != .attribute) return false;

    const token = probe.node.token_first(.identifier) orelse return false;
    if (!std.mem.eql(u8, context.front_text(token), probe.attribute)) return false;

    const owner = probe.node.child_first() orelse return false;
    return same_dotted_path(context, &.{ .left = owner, .right = probe.receiver });
}

fn same_dotted_path(
    context: *const Context,
    options: *const struct { left: PythonView, right: PythonView },
) bool {
    assert(context.front.language == .python);
    assert(options.left.index() < options.left.node_count());
    assert(options.right.index() < options.right.node_count());

    var left = unwrap_parens(options.left);
    var right = unwrap_parens(options.right);

    for (0..scylla.limits.parse_depth_max) |_| {
        if (left.kind() != right.kind()) return false;

        switch (left.kind()) {
            .name_node => {
                const left_token = left.token_first(.identifier) orelse return false;
                const right_token = right.token_first(.identifier) orelse return false;

                return std.mem.eql(
                    u8,
                    context.front_text(left_token),
                    context.front_text(right_token),
                );
            },
            .attribute => {
                const left_token = left.token_first(.identifier) orelse return false;
                const right_token = right.token_first(.identifier) orelse return false;

                if (!std.mem.eql(
                    u8,
                    context.front_text(left_token),
                    context.front_text(right_token),
                )) {
                    return false;
                }

                left = unwrap_parens(left.child_first() orelse return false);
                right = unwrap_parens(right.child_first() orelse return false);
            },
            .subscript => {
                const left_index = left.child_at(1) orelse return false;
                const right_index = right.child_at(1) orelse return false;
                const left_key = subscript_key(context, left_index) orelse return false;
                const right_key = subscript_key(context, right_index) orelse return false;
                if (!subscript_keys_equal(.{ .left = &left_key, .right = &right_key })) {
                    return false;
                }

                left = unwrap_parens(left.child_first() orelse return false);
                right = unwrap_parens(right.child_first() orelse return false);
            },
            else => return false,
        }
    }

    return false;
}

fn is_dotted_path(context: *const Context, node: PythonView) bool {
    assert(context.front.language == .python);
    assert(node.index() < node.node_count());
    assert(node.token_start() <= node.token_end());

    var current = unwrap_parens(node);

    for (0..scylla.limits.parse_depth_max) |_| {
        switch (current.kind()) {
            .name_node => return current.token_first(.identifier) != null,
            .attribute => {
                if (current.token_first(.identifier) == null) return false;

                current = unwrap_parens(current.child_first() orelse return false);
            },
            .subscript => {
                const index_node = current.child_at(1) orelse return false;
                if (subscript_key(context, index_node) == null) return false;

                current = unwrap_parens(current.child_first() orelse return false);
            },
            else => return false,
        }
    }

    return false;
}

fn subscript_key(context: *const Context, index_node_in: PythonView) ?SubscriptKey {
    assert(context.front.language == .python);
    assert(index_node_in.index() < index_node_in.node_count());

    const index_node = unwrap_parens(index_node_in);

    if (index_node.kind() == .name_node) {
        const token = index_node.token_first(.identifier) orelse return null;
        return .{ .name = context.front_text(token) };
    }

    if (index_node.kind() == .constant) {
        const constant = index_node.as_constant() orelse return null;

        return switch (constant.literal_class()) {
            .number => blk: {
                const value = parse_python_uint(index_node.text(context.source)) orelse return null;

                break :blk .{ .integer = value };
            },
            .text => .{ .text = constant.content_span(context.source).text(context.source) },
            else => null,
        };
    }

    if (index_node.kind() != .unary_op) return null;

    const sign = unary_sign(index_node) orelse return null;
    const operand = unwrap_parens(index_node.child_first() orelse return null);
    if (operand.kind() != .constant) return null;

    const constant = operand.as_constant() orelse return null;
    if (constant.literal_class() != .number) return null;

    const magnitude = parse_python_uint(operand.text(context.source)) orelse return null;
    const signed = if (sign < 0) -magnitude else magnitude;

    return .{ .integer = signed };
}

fn unary_sign(node: PythonView) ?i8 {
    assert(node.kind() == .unary_op);
    assert(node.index() < node.node_count());

    var positions = node.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;

        switch (node.token_kind(position)) {
            .minus => return -1,
            .plus => return 1,
            else => {},
        }
    }

    return null;
}

fn parse_python_uint(text: []const u8) ?i64 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return null;

    var base: i64 = 10;
    var slice = text;

    if (text.len >= 2) {
        if (text[0] == '0') {
            switch (text[1]) {
                'x', 'X' => {
                    base = 16;
                    slice = text[2..];
                },
                'b', 'B' => {
                    base = 2;
                    slice = text[2..];
                },
                'o', 'O' => {
                    base = 8;
                    slice = text[2..];
                },
                else => {},
            }
        }
    }

    var total: i64 = 0;
    var digits: u32 = 0;

    for (slice) |byte| {
        if (byte == '_') continue;

        const digit: i64 = switch (byte) {
            '0'...'9' => byte - '0',
            'a'...'f' => byte - 'a' + 10,
            'A'...'F' => byte - 'A' + 10,
            else => return null,
        };

        if (digit >= base) return null;

        total = std.math.mul(i64, total, base) catch |err| switch (err) {
            error.Overflow => return null,
        };

        total = std.math.add(i64, total, digit) catch |err| switch (err) {
            error.Overflow => return null,
        };

        digits += 1;
    }

    if (digits == 0) return null;
    if (digits == 1) assert(total < base);

    return total;
}

fn subscript_keys_equal(
    options: struct { left: *const SubscriptKey, right: *const SubscriptKey },
) bool {
    const matched = switch (options.left.*) {
        .integer => |left_int| switch (options.right.*) {
            .integer => |right_int| left_int == right_int,
            .name, .text => false,
        },
        .name => |left_name| switch (options.right.*) {
            .name => |right_name| std.mem.eql(u8, left_name, right_name),
            .integer, .text => false,
        },
        .text => |left_text| switch (options.right.*) {
            .text => |right_text| std.mem.eql(u8, left_text, right_text),
            .integer, .name => false,
        },
    };

    if (matched) assert(@as(std.meta.Tag(SubscriptKey), options.left.*) == options.right.*);
    if (@as(std.meta.Tag(SubscriptKey), options.left.*) != options.right.*) assert(!matched);

    return matched;
}

fn path_last_segment(context: *const Context, node: PythonView) ?[]const u8 {
    assert(context.front.language == .python);
    assert(node.index() < node.node_count());

    const unwrapped = unwrap_parens(node);

    switch (unwrapped.kind()) {
        .attribute, .name_node => {
            const token = unwrapped.token_first(.identifier) orelse return null;
            return context.front_text(token);
        },
        else => return null,
    }
}

fn path_root_name(context: *const Context, node: PythonView) ?[]const u8 {
    assert(context.front.language == .python);
    assert(node.index() < node.node_count());

    var current = unwrap_parens(node);

    for (0..unwrap_depth_max) |_| {
        switch (current.kind()) {
            .name_node => {
                const token = current.token_first(.identifier) orelse return null;
                return context.front_text(token);
            },
            .attribute => current = unwrap_parens(current.child_first() orelse return null),
            else => return null,
        }
    }

    return null;
}

fn belongs_to_function(options: *const struct { function: View, view: View }) bool {
    assert(options.view.index() < options.view.node_count());
    assert(options.function.category() == .function);

    const owner = options.view.enclosing_function() orelse return false;

    return owner.index() == options.function.index();
}

fn uses_f_expression(context: *const Context, tokens: []const Token) bool {
    assert(tokens.len <= context.tokens.len);
    assert(context.front.language == .python);

    for (tokens, 0..) |token, index| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), "F")) continue;
        if (index + 1 >= tokens.len) continue;
        if (tokens[index + 1].is_punctuation(.paren_open)) return true;
    }

    return false;
}

fn has_top_level_string(tokens: []const Token) bool {
    assert(tokens.len <= std.math.maxInt(u32));

    if (tokens.len > 0) assert(tokens[0].length <= std.math.maxInt(u32) - tokens[0].offset);

    var depth: u32 = 0;

    for (tokens) |token| {
        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind == .string) return true;
    }

    return false;
}

fn unwrap_parens(node: PythonView) PythonView {
    assert(node.index() < node.node_count());

    var current = node;

    for (0..unwrap_depth_max) |_| {
        if (current.kind() != .parenthesized) break;

        current = current.child_first() orelse break;
    }

    assert(current.index() < current.node_count());

    return current;
}

fn unwrap_await_and_parens(node: PythonView) PythonView {
    assert(node.index() < node.node_count());

    var current = node;

    for (0..unwrap_depth_max) |_| {
        switch (current.kind()) {
            .await, .parenthesized => current = current.child_first() orelse break,
            else => break,
        }
    }

    assert(current.index() < current.node_count());

    return current;
}

fn unwrap_base(node: PythonView) PythonView {
    assert(node.index() < node.node_count());

    var current = node;

    for (0..unwrap_depth_max) |_| {
        switch (current.kind()) {
            .parenthesized, .subscript => current = current.child_first() orelse break,
            else => break,
        }
    }

    assert(current.index() < current.node_count());

    return current;
}

fn is_constant_token(node: PythonView, expected: PythonKind) bool {
    assert(node.index() < node.node_count());
    assert(expected.is_token());

    if (node.kind() != .constant) return false;
    if (node.token_start() >= node.token_end()) return false;

    return node.token_kind(node.token_start()) == expected;
}

fn is_model_type_name(name: []const u8) bool {
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.endsWith(u8, name, "Model")) return true;

    return scan.word_in(&django_model_bases, name);
}

fn is_django_db_models_path(context: *const Context, slice: []const Span) bool {
    assert(context.front.language == .python);
    assert(slice.len <= import_segment_max);

    if (slice.len < 3) return false;
    if (!std.mem.eql(u8, context.span_text(slice[0]), "django")) return false;

    for (slice[1..], 1..) |span, index| {
        if (!std.mem.eql(u8, context.span_text(span), "models")) continue;
        if (std.mem.eql(u8, context.span_text(slice[index - 1]), "db")) return true;
    }

    return false;
}

fn is_django_db_parent(context: *const Context, slice: []const Span, from_django: bool) bool {
    assert(context.front.language == .python);
    assert(slice.len <= import_segment_max);

    if (!from_django) return false;
    if (slice.len == 0) return false;

    return std.mem.eql(u8, context.span_text(slice[slice.len - 1]), "db");
}

fn node_ends_with_name(context: *const Context, node: PythonView, expected: []const u8) bool {
    assert(context.front.language == .python);
    assert(node.index() < node.node_count());
    assert(expected.len > 0);

    const last = path_last_segment(context, node) orelse return false;
    return std.mem.eql(u8, last, expected);
}

fn spans_contain(context: *const Context, slice: []const Span, target: []const u8) bool {
    assert(context.front.language == .python);
    assert(slice.len <= import_segment_max);
    assert(target.len > 0);

    for (slice) |span| {
        if (std.mem.eql(u8, context.span_text(span), target)) return true;
    }

    return false;
}

fn alias_asname_identifier(alias: PythonAlias) ?u32 {
    assert(alias.view.kind() == .alias);
    assert(alias.view.index() < alias.view.node_count());

    const token = alias.asname_token() orelse return null;
    if (alias.view.token_kind(token) != .identifier) return null;

    return token;
}

fn list_contains(list: []const []const u8, target: []const u8) bool {
    assert(list.len <= import_name_max);
    assert(target.len <= std.math.maxInt(u32));

    if (target.len == 0) return false;

    for (list) |item| {
        if (std.mem.eql(u8, item, target)) return true;
    }

    return false;
}

fn push_name(
    comptime capacity: u32,
    items: *[capacity][]const u8,
    count: *u32,
    name: []const u8,
) void {
    comptime assert(capacity > 0);
    assert(count.* <= capacity);

    if (name.len == 0) return;
    if (count.* >= capacity) return;

    items[count.*] = name;
    count.* += 1;

    assert(count.* <= capacity);
}

fn snake_matches_pascal(
    options: *const struct { pascal: []const u8, snake: []const u8 },
) bool {
    assert(options.snake.len > 0);
    assert(options.pascal.len <= std.math.maxInt(u32));

    const snake = options.snake;
    const pascal = options.pascal;
    var snake_index: usize = 0;
    var pascal_index: usize = 0;
    var matched: u32 = 0;

    for (0..snake.len + pascal.len + 1) |_| {
        if (snake_index < snake.len) {
            if (snake[snake_index] == '_') {
                snake_index += 1;

                continue;
            }
        }

        if (pascal_index < pascal.len) {
            if (pascal[pascal_index] == '_') {
                pascal_index += 1;

                continue;
            }
        }

        if (snake_index >= snake.len) return pascal_index >= pascal.len and matched > 0;
        if (pascal_index >= pascal.len) return false;

        if (std.ascii.toLower(snake[snake_index]) != std.ascii.toLower(pascal[pascal_index])) {
            return false;
        }

        snake_index += 1;
        pascal_index += 1;
        matched += 1;
    }

    return false;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a python counter updated before save without F or select_for_update is reported" {
    const aug = "from django.db import models\n\n\n" ++
        "def view(page):\n    page.views += 1\n    page.save()\n";

    const plain = "from .models import Page\n\n\n" ++
        "def view(page):\n    page.views = page.views + 1\n" ++
        "    page.save(update_fields=[\"views\"])\n";

    try testing.expect_anchors(@This(), .python, aug, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, plain, &.{.{ 5, 5 }});
}

test "an F expression, select_for_update, or locally constructed object is quiet" {
    const with_f = "from django.db.models import F\n\n\ndef view(page):\n" ++
        "    page.views = F(\"views\") + 1\n    page.save(update_fields=[\"views\"])\n";

    const locked = "from .models import Page\n\n\ndef view(page_id):\n" ++
        "    page = Page.objects.select_for_update().get(pk=page_id)\n" ++
        "    page.views += 1\n    page.save()\n";

    const created = "from .models import Page\n\n\ndef build():\n    page = Page(views=0)\n" ++
        "    page.views += 1\n    page.save()\n";

    const created_orm = "from .models import Page\n\n\ndef build():\n" ++
        "    page = Page.objects.create(views=0)\n    page.views += 1\n    page.save()\n";

    const created_async = "from .models import Page\n\n\nasync def build():\n" ++
        "    page = await Page.objects.acreate(views=0)\n    page.views += 1\n" ++
        "    await page.asave()\n";

    const no_save = "from django.db import models\n\n\ndef count(page):\n" ++
        "    page.views += 1\n    return page.views\n";

    const text_concat = "from django.db import models\n\n\ndef rename(child, last_name):\n" ++
        "    child.name = child.name + \" \" + last_name\n    child.save()\n";

    const text_aug = "from django.db import models\n\n\ndef rename(child):\n" ++
        "    child.name += \" suffix\"\n    child.save()\n";

    try testing.expect_quiet(@This(), .python, with_f);
    try testing.expect_quiet(@This(), .python, locked);
    try testing.expect_quiet(@This(), .python, created);
    try testing.expect_quiet(@This(), .python, created_orm);
    try testing.expect_quiet(@This(), .python, created_async);
    try testing.expect_quiet(@This(), .python, no_save);
    try testing.expect_quiet(@This(), .python, text_concat);
    try testing.expect_quiet(@This(), .python, text_aug);
}

test "a file without django or models imports stays quiet" {
    const bare = "def view(page):\n    page.views += 1\n    page.save()\n";

    const pillow = "from PIL import Image\n\n\ndef resize(image):\n" ++
        "    image.scale += 1\n    image.save()\n";

    const with_django = "import django\n\n\ndef view(page):\n" ++
        "    page.views += 1\n    page.save()\n";

    const with_models_import = "from . import models\n\n\ndef view(page):\n" ++
        "    page.views += 1\n    page.save()\n";

    const with_nested_models = "from myapp.models.page import Page\n\n\ndef view(page):\n" ++
        "    page.views += 1\n    page.save()\n";

    try testing.expect_quiet(@This(), .python, bare);
    try testing.expect_quiet(@This(), .python, pillow);
    try expect_count(.python, with_django, 1);
    try expect_count(.python, with_models_import, 1);
    try expect_count(.python, with_nested_models, 1);
}

test "a save call with a positional argument stays quiet" {
    const image_save = "from django.db import models\n\n\ndef resize(image, path):\n" ++
        "    image.scale += 1\n    image.save(path)\n";

    const config_save = "from django.db import models\n\n\ndef write(config, path):\n" ++
        "    config.version += 1\n    config.save(path, indent=2)\n";

    const async_positional = "from django.db import models\n\n\nasync def resize(image, path):\n" ++
        "    image.scale += 1\n    await image.asave(path)\n";

    const keyword_arguments_only = "from django.db import models\n\n\ndef view(page, kwargs):\n" ++
        "    page.views += 1\n    page.save(**kwargs)\n";

    try testing.expect_quiet(@This(), .python, image_save);
    try testing.expect_quiet(@This(), .python, config_save);
    try testing.expect_quiet(@This(), .python, async_positional);
    try expect_count(.python, keyword_arguments_only, 1);
}

test "a same-file class that does not derive from a django model stays quiet" {
    const self_non_model = "from django.db import models\n\n\nclass Config:\n" ++
        "    def save(self):\n        pass\n\n    def bump(self):\n" ++
        "        self.version += 1\n        self.save()\n";

    const annotated_non_model = "from django.db import models\n\n\nclass Config:\n" ++
        "    def save(self):\n        pass\n\n\ndef update(cfg: Config):\n" ++
        "    cfg.version += 1\n    cfg.save()\n";

    const matched_non_model = "from django.db import models\n\n\nclass Config:\n" ++
        "    def save(self):\n        pass\n\n\ndef update(config):\n" ++
        "    config.version += 1\n    config.save()\n";

    const factory_non_model = "from django.db import models\n\n\nclass Config:\n" ++
        "    @classmethod\n    def load(cls):\n        return cls()\n\n" ++
        "    def save(self):\n        pass\n\n\ndef update():\n" ++
        "    cfg = Config.load()\n    cfg.version += 1\n    cfg.save()\n";

    const return_annotated = "from django.db import models\n\n\nclass Config:\n" ++
        "    def save(self):\n        pass\n\n\ndef get_config() -> Config:\n" ++
        "    return Config()\n\n\ndef update():\n    cfg = get_config()\n" ++
        "    cfg.version += 1\n    cfg.save()\n";

    const form_subclass = "from django import forms\n\n\nclass PageForm(forms.ModelForm):\n" ++
        "    def save(self, commit=True):\n        self.count += 1\n" ++
        "        return super().save(commit=commit)\n";

    const non_model_super = "from django.db import models\n\n\nclass BaseConfig:\n" ++
        "    def save(self, *args, **kwargs):\n        pass\n\n\nclass Config(BaseConfig):\n" ++
        "    def save(self, *args, **kwargs):\n        self.version += 1\n" ++
        "        super().save(*args, **kwargs)\n";

    const pydantic_model = "from django.db import models\nfrom pydantic import BaseModel\n\n\n" ++
        "class Payload(BaseModel):\n    def save(self):\n        pass\n\n" ++
        "    def bump(self):\n        self.version += 1\n        self.save()\n";

    const model_subclass = "from django.db import models\n\n\nclass BasePage(models.Model):\n" ++
        "    class Meta:\n        abstract = True\n\n\nclass Page(BasePage):\n" ++
        "    def bump(self):\n        self.views += 1\n        self.save()\n";

    const model_annotated = "from django.db import models\n\n\nclass Page(models.Model):\n" ++
        "    views = models.IntegerField(default=0)\n\n\ndef update(page: Page):\n" ++
        "    page.views += 1\n    page.save()\n";

    const view_dotted_model = "from django.views import View\nfrom .models import Page\n\n\n" ++
        "class PageView(View):\n    def post(self, request):\n" ++
        "        self.page.views += 1\n        self.page.save()\n";

    const static_helper = "from django.db import models\n\n\nclass Helper:\n" ++
        "    @staticmethod\n    def bump(page):\n" ++
        "        page.views += 1\n        page.save()\n";

    try testing.expect_quiet(@This(), .python, self_non_model);
    try testing.expect_quiet(@This(), .python, annotated_non_model);
    try testing.expect_quiet(@This(), .python, matched_non_model);
    try testing.expect_quiet(@This(), .python, factory_non_model);
    try testing.expect_quiet(@This(), .python, return_annotated);
    try testing.expect_quiet(@This(), .python, form_subclass);
    try testing.expect_quiet(@This(), .python, non_model_super);
    try testing.expect_quiet(@This(), .python, pydantic_model);
    try expect_count(.python, model_subclass, 1);
    try expect_count(.python, model_annotated, 1);
    try expect_count(.python, view_dotted_model, 1);
    try expect_count(.python, static_helper, 1);
}

test "a pk reset makes an insert while a copy or the adding flag alone does not" {
    const pk_none = "from .models import Page\n\n\ndef clone(page):\n    page.pk = None\n" ++
        "    page.version += 1\n    page.save()\n";

    const id_none = "from .models import Page\n\n\ndef clone(page):\n    page.id = None\n" ++
        "    page.version += 1\n    page.save()\n";

    const chained_none = "from .models import Page\n\n\ndef clone(page):\n" ++
        "    page.pk = page.id = None\n    page.version += 1\n    page.save()\n";

    const pk_between = "from .models import Page\n\n\ndef clone(page):\n" ++
        "    page.version += 1\n    page.pk = None\n    page.save()\n";

    const adding_true = "from .models import Page\n\n\ndef clone(page):\n" ++
        "    page._state.adding = True\n    page.version += 1\n    page.save()\n";

    const shallow_copy = "import copy\nfrom .models import Page\n\n\ndef clone(page):\n" ++
        "    draft = copy.copy(page)\n    draft.version += 1\n    draft.save()\n";

    const deep_copy = "import copy\nfrom .models import Page\n\n\ndef clone(page):\n" ++
        "    draft = copy.deepcopy(page)\n    draft.version += 1\n    draft.save()\n";

    const from_copy = "from copy import copy\nfrom .models import Page\n\n\ndef clone(page):\n" ++
        "    draft = copy(page)\n    draft.version += 1\n    draft.save()\n";

    const dotted_pk = "from .models import Page\n\n\ndef clone(self):\n" ++
        "    self.page.pk = None\n    self.page.version += 1\n    self.page.save()\n";

    const dotted_adding = "from .models import Page\n\n\ndef clone(self):\n" ++
        "    self.page._state.adding = True\n    self.page.version += 1\n    self.page.save()\n";

    const pk_after_save = "from .models import Page\n\n\ndef save_then_clone(page):\n" ++
        "    page.version += 1\n    page.save()\n    page.pk = None\n";

    try testing.expect_quiet(@This(), .python, pk_none);
    try testing.expect_quiet(@This(), .python, id_none);
    try testing.expect_quiet(@This(), .python, chained_none);
    try testing.expect_quiet(@This(), .python, pk_between);
    try expect_count(.python, adding_true, 1);
    try expect_count(.python, shallow_copy, 1);
    try expect_count(.python, deep_copy, 1);
    try expect_count(.python, from_copy, 1);
    try testing.expect_quiet(@This(), .python, dotted_pk);
    try expect_count(.python, dotted_adding, 1);
    try expect_count(.python, pk_after_save, 1);
}

test "a dotted receiver, division or bitwise operator, asave, or super save is reported" {
    const self_page = "from .models import Page\n\n\ndef view(self):\n" ++
        "    self.page.views += 1\n    self.page.save()\n";

    const deep_dotted = "from .models import Profile\n\n\ndef view(request):\n" ++
        "    request.user.profile.views += 1\n    request.user.profile.save()\n";

    const dotted_plain = "from .models import Page\n\n\ndef view(self):\n" ++
        "    self.page.views = self.page.views / 2\n    self.page.save()\n";

    const mismatched_dotted = "from .models import Page\n\n\ndef view(self, other):\n" ++
        "    self.page.views += 1\n    other.page.save()\n";

    const aug_operations = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.views /= 2\n    page.views //= 2\n    page.views %= 10\n" ++
        "    page.views **= 2\n    page.flags |= 1\n    page.flags &= 3\n" ++
        "    page.flags ^= 1\n    page.flags <<= 1\n    page.flags >>= 1\n" ++
        "    page.save()\n";

    const plain_operations = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.views = page.views / 2\n    page.views = page.views // 2\n" ++
        "    page.views = page.views % 10\n    page.views = page.views ** 2\n" ++
        "    page.flags = page.flags | 1\n    page.flags = page.flags & 3\n" ++
        "    page.flags = page.flags ^ 1\n    page.flags = page.flags << 1\n" ++
        "    page.flags = page.flags >> 1\n    page.save()\n";

    const async_save = "from .models import Page\n\n\nasync def view(page):\n" ++
        "    page.views += 1\n    await page.asave()\n";

    const dotted_asave = "from .models import Page\n\n\nasync def view(self):\n" ++
        "    self.page.views += 1\n    await self.page.asave()\n";

    const bare_asave = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.views += 1\n    return page.asave()\n";

    const super_save = "from django.db import models\n\n\nclass Page(models.Model):\n" ++
        "    def save(self, *args, **kwargs):\n        self.views += 1\n" ++
        "        super().save(*args, **kwargs)\n";

    const super_two_argument = "from django.db import models\n\n\nclass Page(models.Model):\n" ++
        "    def save(self, *args, **kwargs):\n        self.views += 1\n" ++
        "        super(Page, self).save(*args, **kwargs)\n";

    const super_asave = "from django.db import models\n\n\nclass Page(models.Model):\n" ++
        "    async def asave(self, *args, **kwargs):\n        self.views += 1\n" ++
        "        await super().asave(*args, **kwargs)\n";

    const super_unsaved = "from django.db import models\n\n\nclass Page(models.Model):\n" ++
        "    def save(self, *args, **kwargs):\n        self.pk = None\n" ++
        "        self.views += 1\n        super().save(*args, **kwargs)\n";

    try testing.expect_anchors(@This(), .python, self_page, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, deep_dotted, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, dotted_plain, &.{.{ 5, 5 }});
    try testing.expect_quiet(@This(), .python, mismatched_dotted);
    try expect_count(.python, aug_operations, 9);
    try expect_count(.python, plain_operations, 9);
    try testing.expect_anchors(@This(), .python, async_save, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, dotted_asave, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, bare_asave, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, super_save, &.{.{ 6, 9 }});
    try testing.expect_anchors(@This(), .python, super_two_argument, &.{.{ 6, 9 }});
    try testing.expect_anchors(@This(), .python, super_asave, &.{.{ 6, 9 }});
    try testing.expect_quiet(@This(), .python, super_unsaved);
}

test "a boolean toggle, negation, or min/max/abs/round update before save is reported" {
    const toggle = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.shown = not page.shown\n    page.save()\n";

    const paren_toggle = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.shown = not (page.shown)\n    page.save()\n";

    const dotted_toggle = "from .models import Page\n\n\ndef view(self):\n" ++
        "    self.page.shown = not self.page.shown\n    self.page.save()\n";

    const invert_flags = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.flags = ~page.flags\n    page.save()\n";

    const negate_balance = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.balance = -page.balance\n    page.save()\n";

    const update_max = "from .models import Page\n\n\ndef view(page, count):\n" ++
        "    page.views = max(page.views, count)\n    page.save()\n";

    const update_min = "from .models import Page\n\n\ndef view(page, limit):\n" ++
        "    page.views = min(limit, page.views)\n    page.save()\n";

    const nested_clamp = "from .models import Page\n\n\ndef view(page, low, high):\n" ++
        "    page.views = min(max(page.views, low), high)\n    page.save()\n";

    const absolute_update = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.balance = abs(page.balance)\n    page.save()\n";

    const round_update = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.price = round(page.price, 2)\n    page.save()\n";

    try testing.expect_anchors(@This(), .python, toggle, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, paren_toggle, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, dotted_toggle, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, invert_flags, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, negate_balance, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, update_max, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, update_min, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, nested_clamp, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, absolute_update, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, round_update, &.{.{ 5, 5 }});
}

test "safe boolean assignments, F() toggles, locks, and string methods stay quiet" {
    const constant = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.shown = True\n    page.save()\n";

    const other_toggle = "from .models import Page\n\n\ndef view(page, other):\n" ++
        "    page.shown = not other.shown\n    page.save()\n";

    const f_toggle = "from django.db.models import F\nfrom .models import Page\n\n\n" ++
        "def view(page):\n    page.shown = ~F('shown')\n    page.save()\n";

    const case_toggle = "from django.db.models import Case, When\nfrom .models import Page\n\n\n" ++
        "def view(page):\n    page.shown = Case(When(shown=True, then=False), default=True)\n" ++
        "    page.save()\n";

    const locked_toggle = "from .models import Page\n\n\ndef view(pk):\n" ++
        "    page = Page.objects.select_for_update().get(pk=pk)\n" ++
        "    page.shown = not page.shown\n    page.save()\n";

    const other_max = "from .models import Page\n\n\ndef view(page, other, count):\n" ++
        "    page.views = max(other.views, count)\n    page.save()\n";

    const strip_method = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.name = page.name.strip()\n    page.save()\n";

    const conditional_not = "from .models import Page\n\n\ndef view(page, flag, other):\n" ++
        "    page.name = page.name if not flag else other\n    page.save()\n";

    const slice_with_max = "from .models import Page\n\n\ndef view(page, limit):\n" ++
        "    page.name = page.name[:max(1, limit)]\n    page.save()\n";

    try testing.expect_quiet(@This(), .python, constant);
    try testing.expect_quiet(@This(), .python, other_toggle);
    try testing.expect_quiet(@This(), .python, f_toggle);
    try testing.expect_quiet(@This(), .python, case_toggle);
    try testing.expect_quiet(@This(), .python, locked_toggle);
    try testing.expect_quiet(@This(), .python, other_max);
    try testing.expect_quiet(@This(), .python, strip_method);
    try testing.expect_quiet(@This(), .python, conditional_not);
    try testing.expect_quiet(@This(), .python, slice_with_max);
}

test "a constant subscript receiver updated before save is reported" {
    const parameter_index = "from django.db import models\n\n\ndef view(pages):\n" ++
        "    pages[0].views += 1\n    pages[0].save()\n";

    const query_index = "from .models import Page\n\n\ndef view():\n" ++
        "    pages = Page.objects.filter(views__gte=0)\n" ++
        "    pages[0].views += 1\n    pages[0].save()\n";

    const dotted_index = "from .models import Page\n\n\ndef view(holder):\n" ++
        "    holder.pages[0].views += 1\n    holder.pages[0].save()\n";

    const negative_index = "from .models import Page\n\n\ndef view(pages):\n" ++
        "    pages[-1].views += 1\n    pages[-1].save()\n";

    const string_key = "from .models import Page\n\n\ndef view(items):\n" ++
        "    items[\"k\"].views += 1\n    items['k'].save()\n";

    const plain_assign = "from .models import Page\n\n\ndef view(pages):\n" ++
        "    pages[0].views = pages[0].views + 1\n    pages[0].save()\n";

    const mismatched_const = "from .models import Page\n\n\ndef view(pages):\n" ++
        "    pages[0].views += 1\n    pages[1].save()\n";

    const mismatched_key = "from .models import Page\n\n\ndef view(items):\n" ++
        "    items[\"a\"].views += 1\n    items[\"b\"].save()\n";

    const variable_index = "from .models import Page\n\n\ndef view(pages, i, j):\n" ++
        "    pages[i].views += 1\n    pages[j].save()\n";

    const same_variable_index = "from .models import Page\n\n\ndef view(pages, i):\n" ++
        "    pages[i].views += 1\n    pages[i].save()\n";

    const unsaved_index = "from .models import Page\n\n\ndef view(pages):\n" ++
        "    pages[0].pk = None\n    pages[0].views += 1\n    pages[0].save()\n";

    try testing.expect_anchors(@This(), .python, parameter_index, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, query_index, &.{.{ 6, 5 }});
    try testing.expect_anchors(@This(), .python, dotted_index, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, negative_index, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, string_key, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, plain_assign, &.{.{ 5, 5 }});
    try testing.expect_quiet(@This(), .python, mismatched_const);
    try testing.expect_quiet(@This(), .python, mismatched_key);
    try testing.expect_quiet(@This(), .python, variable_index);
    try testing.expect_anchors(@This(), .python, same_variable_index, &.{.{ 5, 5 }});
    try testing.expect_quiet(@This(), .python, unsaved_index);
}

fn analyze_python_at_path(
    options: *const struct { path: []const u8, source: []const u8 },
    imports: *Imports,
) !u32 {
    assert(options.source.len > 0);
    assert(options.path.len > 0);

    var fixture: testing.Fixture = undefined;

    try fixture.init(.python, options.source);
    defer fixture.deinit();

    fixture.context.imports = imports;
    fixture.context.path = options.path;

    var diagnostics: scylla.Diagnostics = try .init(std.testing.allocator, .{
        .related_count_max = testing.limits.diagnostic_count_max,
        .row_count_max = testing.limits.diagnostic_count_max,
        .text_bytes_max = testing.limits.diagnostic_bytes_max,
    });

    defer diagnostics.deinit(std.testing.allocator);

    var sink = Sink.init(&.{
        .applicability = null,
        .code = rule.code,
        .diagnostics = &diagnostics,
        .file = scylla.FileID.of(0),
        .fixable = false,
        .fixes = &fixture.harness.fixes,
        .lines = &fixture.harness.lines,
        .rule_index = 0,
        .severity = rule.severity,
        .suppressions = &fixture.harness.suppressions,
    });

    run(&fixture.context, &sink);

    return diagnostics.count();
}

test "a model whose base is imported from another file or declares model fields reports" {
    const field_body = "from django.db import models\n" ++
        "from treebeard.mp_tree import MP_Node\n\n\n" ++
        "class Node(MP_Node):\n    numchild = models.PositiveIntegerField(default=0)\n\n" ++
        "    def bump(self):\n        self.numchild += 1\n        self.save()\n";

    try testing.expect_anchors(@This(), .python, field_body, &.{.{ 9, 9 }});

    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    const io = std.testing.io;

    try temporary.dir.createDirPath(io, "catalog");

    try temporary.dir.writeFile(io, .{
        .data = "from django.db import models\n\n\nclass Product(models.Model):\n" ++
            "    stock = models.IntegerField(default=0)\n",
        .sub_path = "catalog/base.py",
    });

    const proxy_source = "from catalog.base import Product\n\n\nclass Discounted(Product):\n" ++
        "    class Meta:\n        proxy = True\n\n    def sell(self):\n" ++
        "        self.stock -= 1\n        self.save()\n";

    try temporary.dir.writeFile(io, .{ .data = proxy_source, .sub_path = "catalog/proxy.py" });

    var path_buffer: [cross_file_path_max]u8 = undefined;
    var imports: Imports = undefined;
    const path_length = try temporary.dir.realPathFile(io, "catalog/proxy.py", &path_buffer);

    try imports.init(std.testing.allocator, io, &Imports.test_capacity);
    defer imports.deinit(std.testing.allocator);

    const count = try analyze_python_at_path(
        &.{ .path = path_buffer[0..path_length], .source = proxy_source },
        &imports,
    );

    try std.testing.expectEqual(@as(u32, 1), count);
}

test "an update whose save cannot run after it stays quiet while loop back-edge reports" {
    const sibling_branch = "from .models import Page\n\n\ndef view(page, flag):\n" ++
        "    if flag:\n        page.views += 1\n    else:\n        page.save()\n";

    const behind_return = "from .models import Page\n\n\ndef view(page, flag):\n" ++
        "    if flag:\n        page.views += 1\n        return page\n    page.save()\n";

    const behind_raise = "from .models import Page\n\n\ndef view(page, flag):\n" ++
        "    if flag:\n        page.views += 1\n        raise ValueError(\"bad\")\n" ++
        "    page.save()\n";

    const loop_break_no_back_edge = "from .models import Page\n\n\ndef view(obj, items):\n" ++
        "    while items:\n        if items.pop():\n            obj.count += 1\n" ++
        "            break\n        else:\n            obj.save()\n";

    const loop_back_edge = "from .models import Page\n\n\ndef view(obj, items):\n" ++
        "    while items:\n        if items.pop():\n            obj.count += 1\n" ++
        "        else:\n            obj.save()\n            break\n";

    const break_to_after_loop = "from .models import Page\n\n\ndef view(page, items):\n" ++
        "    for item in items:\n        if item:\n            page.views += 1\n" ++
        "            break\n    page.save()\n";

    const finally_after_return = "from .models import Page\n\n\ndef view(page):\n" ++
        "    try:\n        page.views += 1\n        return page\n    finally:\n" ++
        "        page.save()\n";

    try testing.expect_quiet(@This(), .python, sibling_branch);
    try testing.expect_quiet(@This(), .python, behind_return);
    try testing.expect_quiet(@This(), .python, behind_raise);
    try testing.expect_quiet(@This(), .python, loop_break_no_back_edge);
    try testing.expect_anchors(@This(), .python, loop_back_edge, &.{.{ 7, 13 }});
    try testing.expect_anchors(@This(), .python, break_to_after_loop, &.{.{ 7, 13 }});
    try testing.expect_anchors(@This(), .python, finally_after_return, &.{.{ 6, 9 }});
}

test "a tuple or annotated assignment update before save is reported" {
    const tuple_both = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.views, page.likes = page.views + 1, page.likes + 1\n    page.save()\n";

    const tuple_second = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.views, page.likes = 0, page.likes + 1\n    page.save()\n";

    const tuple_mixed_f = "from django.db.models import F\nfrom .models import Page\n\n\n" ++
        "def view(page):\n    page.views, page.likes = F(\"views\") + 1, page.likes + 1\n" ++
        "    page.save()\n";

    const tuple_swap_quiet = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.views, page.likes = page.likes + 1, page.views + 1\n    page.save()\n";

    const annotated = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.views: int = page.views + 1\n    page.save()\n";

    const annotated_only = "from .models import Page\n\n\ndef view(page):\n" ++
        "    page.views: int\n    page.save()\n";

    try testing.expect_anchors(@This(), .python, tuple_both, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, tuple_second, &.{.{ 5, 5 }});
    try testing.expect_anchors(@This(), .python, tuple_mixed_f, &.{.{ 6, 5 }});
    try testing.expect_quiet(@This(), .python, tuple_swap_quiet);
    try testing.expect_anchors(@This(), .python, annotated, &.{.{ 5, 5 }});
    try testing.expect_quiet(@This(), .python, annotated_only);
}

test "a named subscript receiver reports unless index or container is rebound" {
    const loop_index = "from .models import Page\n\n\ndef view(pages):\n" ++
        "    for i in range(len(pages)):\n        pages[i].views += 1\n" ++
        "        pages[i].save()\n";

    const index_rebound = "from .models import Page\n\n\ndef view(pages, i):\n" ++
        "    pages[i].views += 1\n    i += 1\n    pages[i].save()\n";

    const container_rebound = "from .models import Page\n\n\ndef view(pages, other, i):\n" ++
        "    pages[i].views += 1\n    pages = other\n    pages[i].save()\n";

    const loop_rebinds_index = "from .models import Page\n\n\ndef view(pages, flag):\n" ++
        "    for i in range(len(pages)):\n        if flag:\n            pages[i].views += 1\n" ++
        "        else:\n            pages[i].save()\n";

    const name_vs_string = "from .models import Page\n\n\ndef view(pages, i):\n" ++
        "    pages[i].views += 1\n    pages[\"i\"].save()\n";

    try testing.expect_anchors(@This(), .python, loop_index, &.{.{ 6, 9 }});
    try testing.expect_quiet(@This(), .python, index_rebound);
    try testing.expect_quiet(@This(), .python, container_rebound);
    try testing.expect_quiet(@This(), .python, loop_rebinds_index);
    try testing.expect_quiet(@This(), .python, name_vs_string);
}

test "self in a nested function of a non-model class stays quiet while a model still reports" {
    const non_model_nested = "import django\n\n\nclass Cart:\n    def save(self):\n" ++
        "        pass\n\n    def add(self):\n        def inner():\n" ++
        "            self.count += 1\n            self.save()\n\n        inner()\n";

    const model_nested = "from django.db import models\n\n\nclass Page(models.Model):\n" ++
        "    def bump(self):\n        def inner():\n            self.views += 1\n" ++
        "            self.save()\n\n        inner()\n";

    try testing.expect_quiet(@This(), .python, non_model_nested);
    try testing.expect_anchors(@This(), .python, model_nested, &.{.{ 7, 13 }});
}

test "a counter read through a local before save reports unless rebound" {
    const read_then_add =
        \\from django.db import models
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def bump(page):
        \\    current = page.views
        \\    page.views = current + 1
        \\    page.save()
        \\
    ;

    const computed_local =
        \\from django.db import models
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def bump(page):
        \\    count = page.views + 1
        \\    page.views = count
        \\    page.save()
        \\
    ;

    const rebound_local =
        \\from django.db import models
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def bump(page):
        \\    current = page.views
        \\    current = 0
        \\    page.views = current + 1
        \\    page.save()
        \\
    ;

    const rebound_receiver =
        \\from django.db import models
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def bump(page, other):
        \\    current = page.views
        \\    page = other
        \\    page.views = current + 1
        \\    page.save()
        \\
    ;

    try testing.expect_anchors(@This(), .python, read_then_add, &.{.{ 10, 5 }});
    try testing.expect_anchors(@This(), .python, computed_local, &.{.{ 10, 5 }});
    try testing.expect_quiet(@This(), .python, rebound_local);
    try testing.expect_quiet(@This(), .python, rebound_receiver);
}

test "TIGER-1880 the last of 40 locals that hold a counter is a read of it" {
    const locals = comptime blk: {
        @setEvalBranchQuota(20_000);

        var text: []const u8 = "";

        for (0..40) |index| {
            text = text ++ std.fmt.comptimePrint("    local_{d} = page.views\n", .{index});
        }

        break :blk text;
    };

    const head = "from django.db import models\n\n\n" ++
        "class Page(models.Model):\n" ++
        "    views = models.IntegerField(default=0)\n\n\n" ++
        "def bump(page):\n" ++ locals;

    const tail = "    page.views = local_39 + 1\n    page.save()\n";
    const line: u32 = @intCast(std.mem.countScalar(u8, head, '\n') + 1);

    try testing.expect_anchors(@This(), .python, head ++ tail, &.{.{ line, 5 }});
    try testing.expect_quiet(@This(), .python, head ++ "    local_39 = 0\n" ++ tail);
}

test "a queryset update or aupdate computing a field from an instance reports" {
    const direct =
        \\from django.db import models
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def bump(page):
        \\    Page.objects.filter(pk=page.pk).update(views=page.views + 1)
        \\
    ;

    const after_get =
        \\from django.db import models
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\async def bump(page_id):
        \\    page = await Page.objects.aget(pk=page_id)
        \\    await Page.objects.filter(pk=page.pk).aupdate(views=page.views + 1)
        \\
    ;

    const quiet =
        \\from django.db import models
        \\from django.db.models import F
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def safe(page, data):
        \\    Page.objects.filter(pk=page.pk).update(views=F("views") + 1)
        \\    data.update(views=page.views + 1)
        \\
    ;

    try testing.expect_anchors(@This(), .python, direct, &.{.{ 9, 44 }});
    try testing.expect_anchors(@This(), .python, after_get, &.{.{ 10, 51 }});
    try testing.expect_quiet(@This(), .python, quiet);
}

test "an update stored through setattr or __setattr__ before save reports" {
    const reported =
        \\from django.db import models
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def bump(page):
        \\    setattr(page, "views", page.views + 1)
        \\    page.save()
        \\
        \\
        \\def bump_dunder(page):
        \\    page.__setattr__("views", page.views + 1)
        \\    page.save()
        \\
    ;

    const quiet =
        \\from django.db import models
        \\from django.db.models import F
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def safe(page, field):
        \\    setattr(page, "views", F("views") + 1)
        \\    setattr(page, field, page.views + 1)
        \\    page.save()
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{ .{ 9, 5 }, .{ 14, 5 } });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "sum and pow updates of a field before save report" {
    const reported =
        \\from django.db import models
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def bump(page):
        \\    page.views = sum([page.views, 1])
        \\    page.save()
        \\
        \\
        \\def square(page):
        \\    page.views = pow(page.views, 2)
        \\    page.save()
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{ .{ 9, 5 }, .{ 14, 5 } });
}

test "counters updated in a loop before bulk_update or abulk_update report" {
    const reported =
        \\from django.db import models
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def bump(pages):
        \\    for page in pages:
        \\        page.views += 1
        \\    Page.objects.bulk_update(pages, ["views"])
        \\
        \\
        \\async def bump_async(pages):
        \\    for page in pages:
        \\        page.views += 1
        \\    await Page.objects.abulk_update(pages, ["views"])
        \\
    ;

    const quiet =
        \\from django.db import models
        \\
        \\
        \\class Page(models.Model):
        \\    views = models.IntegerField(default=0)
        \\
        \\
        \\def safe(pages, other):
        \\    for page in pages:
        \\        page.views += 1
        \\    Page.objects.bulk_update(pages, ["title"])
        \\    Page.objects.bulk_update(other, ["views"])
        \\
    ;

    try testing.expect_anchors(@This(), .python, reported, &.{ .{ 10, 9 }, .{ 16, 9 } });
    try testing.expect_quiet(@This(), .python, quiet);
}

test "TIGER-637 only a pk or id reset that reaches the save makes an insert" {
    const branch_reset = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, fresh):\n" ++
        "    if fresh:\n" ++
        "        page.pk = None\n" ++
        "    page.version += 1\n" ++
        "    page.save()\n";

    const force_update = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    draft = copy.copy(page)\n" ++
        "    draft.version += 1\n" ++
        "    draft.save(force_update=True)\n";

    const source_reset_late = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    draft = copy.copy(page)\n" ++
        "    page.pk = None\n" ++
        "    draft.version += 1\n" ++
        "    draft.save()\n";

    const fetched_after_reset = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, key):\n" ++
        "    page.pk = None\n" ++
        "    page = Page.objects.get(slug=key)\n" ++
        "    page.version += 1\n" ++
        "    page.save()\n";

    const copy_reset = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    draft = copy.copy(page)\n" ++
        "    draft.pk = None\n" ++
        "    draft.version += 1\n" ++
        "    draft.save()\n";

    const reset_copied = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    page.pk = None\n" ++
        "    draft = copy.deepcopy(page)\n" ++
        "    draft.version += 1\n" ++
        "    draft.save()\n";

    const tuple_reset = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    page.pk, page.slug = None, \"next\"\n" ++
        "    page.version += 1\n" ++
        "    page.save()\n";

    const reset_in_with = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, lock):\n" ++
        "    with lock:\n" ++
        "        page.pk = None\n" ++
        "    page.version += 1\n" ++
        "    page.save()\n";

    for ([_][]const u8{
        branch_reset,
        force_update,
        source_reset_late,
        fetched_after_reset,
    }) |source| {
        try expect_count(.python, source, 1);
    }

    for ([_][]const u8{
        copy_reset,
        reset_copied,
        tuple_reset,
        reset_in_with,
    }) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "TIGER-1453 a local bound by unpacking, a default, a cast or a walrus is a read" {
    const tuple_local = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    current, marker = page.views, 0\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    const starred_local = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    *rest, current = 1, 2, page.views\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    const default_local = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    current = page.views or 0\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    const conditional_local = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    current = page.views if page.views else 0\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    const cast_local = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    current = int(page.views)\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    const walrus_local = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    if (current := page.views) >= 0:\n" ++
        "        page.views = current + 1\n" ++
        "        page.save()\n";

    const tuple_other = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, other):\n" ++
        "    marker, current = page.views, other.views\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    const starred_other = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    current, *rest = 1, 2, page.views\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    const cast_other = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, other):\n" ++
        "    current = int(other.views)\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    const swapped = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, other):\n" ++
        "    current = page.views\n" ++
        "    current, marker = other.views, current\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    for ([_][]const u8{
        tuple_local,
        starred_local,
        default_local,
        conditional_local,
        cast_local,
        walrus_local,
    }) |source| {
        try expect_count(.python, source, 1);
    }

    for ([_][]const u8{
        tuple_other,
        starred_other,
        cast_other,
        swapped,
    }) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "TIGER-1704 a named expression rebinds a receiver, an index or a local" {
    const index_lambda = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(pages, i, work):\n" ++
        "    pages[i].views += 1\n" ++
        "    work(lambda: (i := 3))\n" ++
        "    pages[i].save()\n";

    const index_untaken = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(pages, i, flag):\n" ++
        "    pages[i].views += 1\n" ++
        "    if flag:\n" ++
        "        pass\n" ++
        "    pages[i].save()\n";

    const local_kept = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, other, work):\n" ++
        "    current = page.views\n" ++
        "    work(marker := other.views)\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    const index_if = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(pages, i):\n" ++
        "    pages[i].views += 1\n" ++
        "    if (i := i + 1):\n" ++
        "        pass\n" ++
        "    pages[i].save()\n";

    const index_call = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(pages, i, work):\n" ++
        "    pages[i].views += 1\n" ++
        "    work(i := 3)\n" ++
        "    pages[i].save()\n";

    const container_call = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(pages, i, work):\n" ++
        "    pages[i].views += 1\n" ++
        "    work(pages := [])\n" ++
        "    pages[i].save()\n";

    const receiver_if = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, other):\n" ++
        "    page.views += 1\n" ++
        "    if (page := other):\n" ++
        "        pass\n" ++
        "    page.save()\n";

    const receiver_header = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, other):\n" ++
        "    page.views += 1\n" ++
        "    if (page := other):\n" ++
        "        page.save()\n";

    const receiver_loop = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, others):\n" ++
        "    page.views += 1\n" ++
        "    for page in others:\n" ++
        "        page.save()\n";

    const local_call = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page, other, work):\n" ++
        "    current = page.views\n" ++
        "    work(current := other.views)\n" ++
        "    page.views = current + 1\n" ++
        "    page.save()\n";

    for ([_][]const u8{
        index_lambda,
        index_untaken,
        local_kept,
    }) |source| {
        try expect_count(.python, source, 1);
    }

    for ([_][]const u8{
        index_if,
        index_call,
        container_call,
        receiver_if,
        receiver_header,
        receiver_loop,
        local_call,
    }) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "TIGER-1705 a queryset update reports only for the row the value came from" {
    const same_key = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    Page.objects.filter(pk=page.pk).update(views=page.views + 1)\n";

    const same_id_in = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    Page.objects.filter(id__in=[page.id]).update(views=page.views + 1)\n";

    const same_fetch = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(key):\n" ++
        "    page = Page.objects.get(pk=key)\n" ++
        "    Page.objects.filter(pk=key).update(views=page.views + 1)\n";

    const key_local = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    key = page.pk\n" ++
        "    Page.objects.filter(pk=key).update(views=page.views + 1)\n";

    const own_model = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    Page.objects.filter(slug=page.slug).update(views=page.views + 1)\n";

    const annotated = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(item: Page):\n" ++
        "    Page.objects.filter(slug=\"a\").update(views=item.views + 1)\n";

    const bound_queryset = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    rows = Page.objects.filter(pk=page.pk)\n" ++
        "    rows.update(views=page.views + 1)\n";

    const other_model = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(lead):\n" ++
        "    Activity.objects.filter(lead=lead).update(created=lead.created + 5)\n";

    const other_row = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(first, later):\n" ++
        "    Page.objects.filter(pk=later.pk).update(views=first.views + 1)\n";

    const related = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(lead):\n" ++
        "    start = lead.created\n" ++
        "    lead.activities.filter(verb=\"a\").update(created=start + 5)\n";

    const excluded = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page):\n" ++
        "    Page.objects.exclude(pk=page.pk).update(views=page.views + 1)\n";

    const annotated_other = "import copy\nfrom .models import Activity, Page\n\n\n" ++
        "def view(page: Activity):\n" ++
        "    Page.objects.filter(slug=\"a\").update(views=page.views + 1)\n";

    for ([_][]const u8{
        same_key,
        same_id_in,
        same_fetch,
        key_local,
        own_model,
        annotated,
        bound_queryset,
    }) |source| {
        try expect_count(.python, source, 1);
    }

    for ([_][]const u8{
        other_model,
        other_row,
        related,
        excluded,
        annotated_other,
    }) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a receiver annotated with an imported non-model stays quiet" {
    const session_store =
        \\from django.contrib.sessions.backends.db import SessionStore
        \\
        \\
        \\def hits(store: SessionStore):
        \\    store.hits += 1
        \\    store.save()
        \\
    ;

    const imported_model =
        \\from django.contrib.auth.models import User
        \\
        \\
        \\def bump(user: User):
        \\    user.logins += 1
        \\    user.save()
        \\
    ;

    try testing.expect_quiet(@This(), .python, session_store);
    try testing.expect_anchors(@This(), .python, imported_model, &.{.{ 5, 5 }});

    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.writeFile(io, .{
        .data = "class CacheStore:\n    def save(self):\n        pass\n",
        .sub_path = "stores.py",
    });

    try temporary.dir.writeFile(io, .{
        .data = "from django.db import models\n\n\nclass Counter(models.Model):\n" ++
            "    views = models.IntegerField(default=0)\n",
        .sub_path = "custom.py",
    });

    const view_non_model =
        \\from django.http import HttpResponse
        \\from .stores import CacheStore
        \\
        \\
        \\def bump(store: CacheStore):
        \\    store.hits += 1
        \\    store.save()
        \\    return HttpResponse()
        \\
    ;

    const view_model =
        \\from django.http import HttpResponse
        \\from .custom import Counter
        \\
        \\
        \\def bump(counter: Counter):
        \\    counter.views += 1
        \\    counter.save()
        \\    return HttpResponse()
        \\
    ;

    try temporary.dir.writeFile(io, .{ .data = view_non_model, .sub_path = "views_non_model.py" });
    try temporary.dir.writeFile(io, .{ .data = view_model, .sub_path = "views_model.py" });

    var imports: Imports = undefined;

    try imports.init(std.testing.allocator, io, &Imports.test_capacity);
    defer imports.deinit(std.testing.allocator);

    const path_non_model = try std.Io.Dir.path.join(
        std.testing.allocator,
        &.{ ".zig-cache/tmp", &temporary.sub_path, "views_non_model.py" },
    );

    defer std.testing.allocator.free(path_non_model);

    const path_model = try std.Io.Dir.path.join(
        std.testing.allocator,
        &.{ ".zig-cache/tmp", &temporary.sub_path, "views_model.py" },
    );

    defer std.testing.allocator.free(path_model);

    const non_model_count = try analyze_python_at_path(
        &.{ .path = path_non_model, .source = view_non_model },
        &imports,
    );

    const model_count = try analyze_python_at_path(
        &.{ .path = path_model, .source = view_model },
        &imports,
    );

    try std.testing.expectEqual(@as(u32, 0), non_model_count);
    try std.testing.expectEqual(@as(u32, 1), model_count);
}
