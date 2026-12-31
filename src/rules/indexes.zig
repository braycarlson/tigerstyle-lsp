const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const memory = @import("memory.zig");
const BindingFacts = @import("binding_facts.zig");
const BindingWrites = @import("binding_writes.zig");
const CallbackNames = @import("callback_names.zig");
const CalleeVerdicts = @import("callee_verdicts.zig");
const Capacity = scylla.Front.Capacity;
const DiscardReads = @import("discard_reads.zig");
const DistanceIndex = @import("shape.zig").DistanceIndex;
const DivisionNames = @import("control.zig").DivisionNames;
const DomainIndex = @import("../linter.zig").DomainIndex;
const FailureSpans = memory.FailureSpans;
const FieldTypes = memory.FieldTypes;
const GoLists = @import("go_lists.zig");
const ImportedNames = @import("imported_names.zig");
const NameChains = @import("name_chains.zig");
const NameLists = @import("name_lists.zig");
const NameMentions = @import("name_mentions.zig");
const NameUses = @import("name_uses.zig");
const NamedNodes = @import("../linter.zig").NamedNodes;
const NamedTokens = @import("named_tokens.zig");
const OdinResolver = @import("odin_resolver.zig");
const Overrides = @import("overrides.zig");
const ParsedEnums = @import("parsed_enums.zig");
const PythonTargets = @import("python_targets.zig");
const RelatedManagers = memory.RelatedManagers;
const ReturnedNames = @import("shape.zig").ReturnedNames;
const ScopeNodes = @import("scope_nodes.zig");
const StandingChecks = @import("control.zig").StandingChecks;
const Subscripts = @import("subscripts.zig");
const TestScope = @import("test_scope.zig");
const TypeMemo = @import("type_memo.zig");
const ValueLists = @import("value_lists.zig");

binding_facts: BindingFacts,
binding_writes: BindingWrites,
callback_names: CallbackNames,
callee_verdicts: CalleeVerdicts,
discard_reads: DiscardReads,
distance_index: DistanceIndex,
division_names: DivisionNames,
domain_index: DomainIndex,
failure_spans: FailureSpans,
field_types: FieldTypes,
go_lists: GoLists,
imported_names: ImportedNames,
name_chains: NameChains,
name_lists: NameLists,
name_mentions: NameMentions,
name_uses: NameUses,
named_nodes: NamedNodes,
named_tokens: NamedTokens,
odin_usings: ?OdinResolver.Usings,
overrides: Overrides,
parsed_enums: ParsedEnums,
python_targets: PythonTargets,
related_managers: RelatedManagers,
returned_names: ReturnedNames,
scope_nodes: ScopeNodes,
standing_checks: StandingChecks,
subscripts: Subscripts,
test_scope: TestScope,
type_memo: TypeMemo,
value_lists: ValueLists,

const Indexes = @This();

pub fn init(
    indexes: *Indexes,
    gpa: std.mem.Allocator,
    capacity: *const Capacity,
) std.mem.Allocator.Error!void {
    assert(capacity.node_count_max > 0);
    assert(capacity.token_count_max > 0);

    const semantic = &capacity.semantic.?;

    indexes.binding_facts = try .init(gpa, semantic.fact_count_max);
    errdefer indexes.binding_facts.deinit(gpa);

    indexes.binding_writes = try .init(gpa, semantic);
    errdefer indexes.binding_writes.deinit(gpa);

    indexes.callback_names = try .init(gpa, capacity.node_count_max);
    errdefer indexes.callback_names.deinit(gpa);

    indexes.callee_verdicts.reset();

    indexes.discard_reads = try .init(gpa, semantic.scope_count_max);
    errdefer indexes.discard_reads.deinit(gpa);

    indexes.distance_index = try .init(gpa, capacity.node_count_max);
    errdefer indexes.distance_index.deinit(gpa);

    indexes.division_names = try .init(gpa, capacity);
    errdefer indexes.division_names.deinit(gpa);

    indexes.domain_index = try .init(gpa, capacity);
    errdefer indexes.domain_index.deinit(gpa);

    indexes.failure_spans = try .init(gpa, capacity.node_count_max);
    errdefer indexes.failure_spans.deinit(gpa);

    indexes.field_types = try .init(gpa, capacity.node_count_max);
    errdefer indexes.field_types.deinit(gpa);

    indexes.go_lists = .empty;
    indexes.odin_usings = null;

    try indexes.init_names(gpa, capacity);
    errdefer indexes.deinit_names(gpa);

    indexes.overrides = try .init(gpa, capacity.node_count_max);
    errdefer indexes.overrides.deinit(gpa);

    indexes.parsed_enums = try .init(gpa, capacity.node_count_max);
    errdefer indexes.parsed_enums.deinit(gpa);

    indexes.python_targets = try .init(gpa, capacity.node_count_max);
    errdefer indexes.python_targets.deinit(gpa);

    indexes.related_managers = .unbuilt;

    indexes.returned_names = try .init(gpa, capacity.token_count_max);
    errdefer indexes.returned_names.deinit(gpa);

    indexes.scope_nodes = try .init(gpa, semantic.scope_count_max);
    errdefer indexes.scope_nodes.deinit(gpa);

    indexes.standing_checks = try .init(gpa, capacity.token_count_max);
    errdefer indexes.standing_checks.deinit(gpa);

    indexes.subscripts = try .init(gpa, capacity.token_count_max);
    indexes.test_scope = .unbuilt;
    indexes.type_memo = .empty;
    indexes.value_lists = .empty;
}

pub fn deinit(indexes: *Indexes, gpa: std.mem.Allocator) void {
    assert(indexes.binding_facts.chains.links.len > 0);

    indexes.subscripts.deinit(gpa);
    indexes.standing_checks.deinit(gpa);
    indexes.scope_nodes.deinit(gpa);
    indexes.returned_names.deinit(gpa);
    indexes.python_targets.deinit(gpa);
    indexes.parsed_enums.deinit(gpa);
    indexes.overrides.deinit(gpa);
    indexes.deinit_names(gpa);
    indexes.field_types.deinit(gpa);
    indexes.failure_spans.deinit(gpa);
    indexes.domain_index.deinit(gpa);
    indexes.division_names.deinit(gpa);
    indexes.distance_index.deinit(gpa);
    indexes.discard_reads.deinit(gpa);
    indexes.callback_names.deinit(gpa);
    indexes.binding_writes.deinit(gpa);
    indexes.binding_facts.deinit(gpa);
    indexes.* = undefined;
}

pub fn reset(indexes: *Indexes) void {
    indexes.binding_facts.reset();
    indexes.binding_writes.reset();
    indexes.callback_names.reset();
    indexes.callee_verdicts.reset();
    indexes.discard_reads.reset();
    indexes.distance_index.clear();
    indexes.division_names.reset();
    indexes.domain_index.reset();
    indexes.failure_spans.clear();
    indexes.field_types.reset();
    indexes.go_lists = .empty;
    indexes.imported_names.reset();
    indexes.name_chains.reset();
    indexes.name_lists.reset();
    indexes.name_mentions.reset();
    indexes.name_uses.reset();
    indexes.named_nodes.reset();
    indexes.named_tokens.reset();
    indexes.odin_usings = null;
    indexes.overrides.reset();
    indexes.parsed_enums.reset();
    indexes.python_targets.reset();
    indexes.related_managers.reset();
    indexes.returned_names.reset();
    indexes.scope_nodes.reset();
    indexes.standing_checks.clear();
    indexes.subscripts.reset();
    indexes.test_scope.state = .unbuilt;
    indexes.type_memo = .empty;
    indexes.value_lists = .empty;

    assert(indexes.binding_facts.front == null);
}

fn init_names(
    indexes: *Indexes,
    gpa: std.mem.Allocator,
    capacity: *const Capacity,
) std.mem.Allocator.Error!void {
    const position_count_max = @max(capacity.node_count_max, capacity.token_count_max);
    const semantic = &capacity.semantic.?;

    assert(position_count_max > 0);
    assert(semantic.binding_count_max > 0);

    indexes.imported_names = try .init(gpa, semantic.binding_count_max);
    errdefer indexes.imported_names.deinit(gpa);

    indexes.name_chains = try .init(gpa, semantic);
    errdefer indexes.name_chains.deinit(gpa);

    indexes.name_lists = try .init(gpa, position_count_max);
    errdefer indexes.name_lists.deinit(gpa);

    indexes.name_mentions = try .init(gpa, semantic);
    errdefer indexes.name_mentions.deinit(gpa);

    indexes.name_uses = try .init(gpa, capacity.token_count_max);
    errdefer indexes.name_uses.deinit(gpa);

    indexes.named_nodes = try .init(gpa, capacity.node_count_max);
    errdefer indexes.named_nodes.deinit(gpa);

    indexes.named_tokens = try .init(gpa, capacity.token_count_max);
}

fn deinit_names(indexes: *Indexes, gpa: std.mem.Allocator) void {
    assert(indexes.named_tokens.positions.len == indexes.name_uses.written.positions.len);

    indexes.named_tokens.deinit(gpa);
    indexes.named_nodes.deinit(gpa);
    indexes.name_uses.deinit(gpa);
    indexes.name_mentions.deinit(gpa);
    indexes.name_lists.deinit(gpa);
    indexes.name_chains.deinit(gpa);
    indexes.imported_names.deinit(gpa);
}
