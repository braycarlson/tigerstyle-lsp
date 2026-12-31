const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const testing = @import("testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Context = @import("context.zig");
const Enclosures = @import("enclosures.zig");
const Function = scylla.Calls.Function;
const Path = RustResolver.Path;
const RustChildren = scylla.rust.Children;
const RustResolver = @import("rust_resolver.zig");
const RustSemantic = scylla.rust.semantic.Semantic;
const RustView = scylla.rust.View;
const Span = scylla.Span;
const word_in = scylla.scan.word_in;

pub const MacroName = struct {
    macro: u32,
    name: Span,
};

pub const MethodSource = enum { inherent, trait_declared, trait_imported };

pub const Receiver = union(enum) {
    foreign,
    named: []const u8,
    unknown,
};

const BoundSite = struct {
    name: Span,
    scope: u32,
};

const Place = union(enum) {
    item: RustView,
    spelled: RustView,

    fn view(place: Place) RustView {
        return switch (place) {
            .item, .spelled => |held| held,
        };
    }
};

const PlacedReference = struct { index: u32, scope: u32 };

const Step = union(enum) {
    element,
    member: []const u8,
};

const alias_depth_max: u32 = 4;
const container_slot = Enclosures.slot_of(.@"struct").?;
const containers = [_][]const u8{ "BTreeMap", "HashMap", "Vec", "VecDeque" };
const member_dot = ".";
const neighbour_count_max: u32 = 64;
const newer_count_max: u32 = 8;
const outer_words = [_][]const u8{ "Self", "crate", "self", "super" };
const paren_depth_max: u32 = 8;
const path_token_count_max: u32 = 32;
const place_depth_max: u32 = 32;
const pointer_depth_max: u32 = 8;
const receiver_word = "self";
const self_word = "Self";
const smart_pointers = [_][]const u8{ "Arc", "Box", "Rc" };
const variant_count_max: u32 = 256;

pub fn binding_in_macro(context: *const Context, named: *const MacroName) ?u32 {
    assert(context.front.language == .rust);
    assert(named.macro < context.tokens.len);
    assert(named.name.length > 0);

    const semantic = switch (context.front.bindings()) {
        .rust => |held| held,
        .empty, .go, .javascript, .odin, .python, .zig => return null,
    };

    var scope = scope_of_macro(context, semantic, named.macro) orelse return null;

    for (0..semantic.scope_count()) |_| {
        const site: BoundSite = .{ .name = named.name, .scope = scope };
        if (bound_in(context, semantic, &site)) |index| return index;

        const held = semantic.scope_row(scope);
        if (held.class == .module) return null;

        scope = held.parent orelse return null;
    }

    return null;
}

pub fn binding_named(context: *const Context, name: Span) ?u32 {
    const bindings = context.front.bindings();

    assert(context.front.language == .rust);
    assert(name.end() <= context.source.len);

    if (bindings.reference_bound_named(name)) |found| {
        return bindings.reference_at(found).resolution.bound;
    }

    const index = context.lexer_index_at(name.offset) orelse return null;
    const macro = macro_around(context, index) orelse return null;

    return binding_in_macro(context, &.{ .macro = macro, .name = name });
}

pub fn binding_of(context: *const Context, named: RustView) ?u32 {
    assert(context.front.language == .rust);
    assert(named.node < context.front.node_count());

    return binding_at(context, name_token_of(named) orelse return null);
}

pub fn binding_returned_name(context: *const Context, binding: u32) ?[]const u8 {
    assert(context.front.language == .rust);
    assert(binding < context.front.bindings().count());

    return primitive_name(context, returned_type(context, binding) orelse return null);
}

pub fn declaration_of(context: *const Context, named: RustView) ?RustView {
    assert(context.front.language == .rust);
    assert(named.node < context.front.node_count());

    const name = name_token_of(named) orelse return declaration_along(context, named);

    return declaration_at(context, name);
}

pub fn declared_type(context: *const Context, binding: u32) ?RustView {
    assert(context.front.language == .rust);
    assert(binding < context.front.bindings().count());

    var above = above_name(context, binding) orelse return null;

    switch (above.kind()) {
        .const_param, .item_const, .item_static => return type_last_of(above),
        .pat_ident => {},
        else => return null,
    }

    for (0..paren_depth_max) |_| {
        above = above.parent() orelse return null;

        switch (above.kind()) {
            .pat_paren => {},
            .pat_type => return type_last_of(above),
            else => return null,
        }
    }

    return null;
}

pub fn element_type(context: *const Context, item: RustView, ordinal: u32) ?RustView {
    assert(item.node < context.front.node_count());
    assert(ordinal < context.front.node_count());

    var fields = fields_of(item) orelse return null;

    for (0..ordinal) |_| {
        if (fields.next() == null) return null;
    }

    const field = (fields.next() orelse return null).as_field() orelse return null;

    return spelled_out(context, field.type_of() orelse return null);
}

pub fn field_type(context: *const Context, item: RustView, name: []const u8) ?RustView {
    assert(item.node < context.front.node_count());
    assert(name.len > 0);

    var fields = fields_of(item) orelse return null;

    for (0..context.front.node_count()) |_| {
        const held = fields.next() orelse return null;
        const field = held.as_field() orelse continue;
        const position = field.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), name)) continue;
        return spelled_out(context, field.type_of() orelse return null);
    }

    return null;
}

pub fn function_bound(context: *const Context, binding: *const Binding) ?*const Function {
    assert(context.front.language == .rust);
    assert(binding.name.end() <= context.source.len);

    if (binding.node >= context.front.node_count()) return null;

    const signature = context.view(binding.node).rust.parent() orelse return null;
    if (signature.kind() != .signature) return null;

    const item = signature.parent() orelse return null;

    assert(item.node < signature.node);

    return context.tables.function_at(item.node);
}

pub fn implementer_at(context: *const Context, offset: u32) Receiver {
    assert(context.front.language == .rust);
    assert(offset <= context.source.len);

    const container = container_at(context, offset) orelse return .unknown;

    if (container.kind() != .item_impl) {
        const definition = container.as_definition() orelse return .unknown;
        const name = definition.name_token() orelse return .unknown;

        return .{ .named = context.front_text(name) };
    }

    const implemented = type_last_of(container) orelse return .unknown;
    const path = implemented.child_first_of(.path) orelse return .unknown;
    const segment = path.children_of(.path_segment).last() orelse return .unknown;

    return .{ .named = context.front_text(segment.token_start()) };
}

pub fn initializer_of(context: *const Context, binding: u32) ?RustView {
    assert(context.front.language == .rust);
    assert(binding < context.front.bindings().count());

    var above = above_name(context, binding) orelse return null;
    if (above.kind() != .pat_ident) return null;

    for (0..paren_depth_max) |_| {
        above = above.parent() orelse return null;

        switch (above.kind()) {
            .local => return above.child_at(1),
            .pat_paren => {},
            else => return null,
        }
    }

    return null;
}

pub fn macro_around(context: *const Context, index: u32) ?u32 {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const semantic = switch (context.front.bindings()) {
        .rust => |held| held,
        .empty, .go, .javascript, .odin, .python, .zig => return null,
    };

    const tokens = context.tokens;
    const head = reference_before(context, semantic, index) orelse return null;
    var name = head.index;

    for (0..path_token_count_max) |_| {
        if (name + 2 >= tokens.len) return null;
        if (!context.is_path_separator(tokens[name + 1])) break;

        name += 2;
    } else return null;

    if (!tokens[name + 1].is_punctuation(.bang)) return null;
    if (!tokens[name + 2].opens_a_group_or_block()) return null;

    const close = context.pairs.partner_of(name + 2) orelse return null;
    if (close <= index) return null;

    assert(name <= index);

    return name;
}

pub fn ordinal_of(digits: []const u8) ?u16 {
    assert(digits.len <= std.math.maxInt(u32));

    const ordinal = std.fmt.parseInt(u16, digits, 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    assert(digits.len > 0);

    return ordinal;
}

pub fn place_type(context: *const Context, place: RustView) ?RustView {
    assert(context.front.language == .rust);
    assert(place.node < context.front.node_count());

    const held = place_of(context, place) orelse return null;

    return switch (held) {
        .item => null,
        .spelled => |spelled| spelled,
    };
}

pub fn pointee(context: *const Context, spelled: RustView) RustView {
    assert(context.front.language == .rust);
    assert(spelled.node < context.front.node_count());

    var current = resolved(context, spelled);

    for (0..pointer_depth_max) |_| {
        const inner = switch (current.kind()) {
            .type_path => type_argument_of(context, current, &smart_pointers),
            .type_reference => type_last_of(current),
            else => null,
        } orelse return current;

        current = resolved(context, inner);
    }

    return current;
}

pub fn primitive_name(context: *const Context, spelled: RustView) ?[]const u8 {
    assert(context.front.language == .rust);
    assert(spelled.node < context.front.node_count());

    const held = pointee(context, spelled);
    if (held.kind() != .type_path) return null;
    if (declaration_of(context, held) != null) return null;

    return context.front_text(name_token_of(held) orelse return null);
}

pub fn returned_name(context: *const Context, call: RustView) ?[]const u8 {
    assert(context.front.language == .rust);
    assert(call.kind() == .expr_call or call.kind() == .expr_method_call);

    const target = call.child_first() orelse return null;

    if (call.kind() == .expr_method_call) {
        const held = place_of(context, target) orelse return null;

        const item = switch (held) {
            .item => |item| item,
            .spelled => |spelled| declaration_of(context, pointee(context, spelled)),
        } orelse return null;

        if (!declares_a_type(item)) return null;
        return method_returned_name(context, call.child_at(1) orelse return null);
    }

    if (target.kind() != .expr_path) return null;

    if (binding_of(context, target)) |binding| return binding_returned_name(context, binding);

    const path = target.child_first_of(.path) orelse return null;
    if (path.children_of(.path_segment).count() != 2) return null;

    const owner = path.child_first_of(.path_segment) orelse return null;
    const item = declaration_of_segment(context, owner) orelse return null;
    if (!declares_a_type(item)) return null;

    const method = path.children().last() orelse return null;

    return method_returned_name(context, method.child_first_of(.ident) orelse return null);
}

pub fn names_a_type_of(
    context: *const Context,
    spelled: RustView,
    comptime names: []const []const u8,
) bool {
    comptime assert(names.len > 0);

    assert(context.front.language == .rust);
    assert(spelled.node < context.front.node_count());

    if (spelled.kind() != .type_path) return false;

    const segment = segment_of_other_file(context, spelled) orelse return false;

    return word_in(names, context.front_text(segment.token_start()));
}

pub fn reads_a_scope_at(context: *const Context, macro: u32) bool {
    assert(context.front.language == .rust);
    assert(macro < context.tokens.len);

    const semantic = switch (context.front.bindings()) {
        .rust => |held| held,
        .empty, .go, .javascript, .odin, .python, .zig => return false,
    };

    return scope_of_macro(context, semantic, macro) != null;
}

pub fn receiver_built(context: *const Context, name: u32) Receiver {
    assert(context.front.language == .rust);
    assert(name < context.tokens.len);

    const index = binding_named(context, context.tokens[name].span()) orelse return .unknown;
    const binding = context.front.bindings().at(index);
    if (binding.node >= context.front.node_count()) return .unknown;

    const item = context.view(binding.node).rust.parent() orelse return .unknown;

    return type_named(context, item);
}

pub fn receiver_of(context: *const Context, last: u32) Receiver {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(last < tokens.len);

    var cursor = last;
    var step_count: u32 = 0;
    var steps: [place_depth_max]Step = undefined;

    const root = for (0..place_depth_max) |_| {
        const before = context.significant_before(cursor) orelse break cursor;

        if (tokens[cursor].is_punctuation(.bracket_close)) {
            const open = context.pairs.open_of(cursor) orelse return .unknown;

            steps[step_count] = .element;
            cursor = context.significant_before(open) orelse return .unknown;
        } else if (std.mem.eql(u8, context.text(tokens[before]), member_dot)) {
            steps[step_count] = .{ .member = context.text(tokens[cursor]) };
            cursor = context.significant_before(before) orelse return .unknown;
        } else break cursor;

        step_count += 1;
    } else return .unknown;

    if (step_count == 0) {
        if (std.mem.eql(u8, context.text(tokens[root]), receiver_word)) {
            return implementer_at(context, tokens[root].offset);
        }
    }

    const start = place_named(context, root) orelse return .unknown;
    const held = place_after(context, start, steps[0..step_count]) orelse return .unknown;

    return receiver_named(context, held);
}

pub fn receiver_returned(context: *const Context, function: *const Function) Receiver {
    assert(context.front.language == .rust);
    assert(function.node < context.front.node_count());

    const binding = function.binding orelse return .unknown;
    const spelled = returned_type(context, binding) orelse return .unknown;

    return receiver_named(context, .{ .spelled = spelled });
}

pub fn resolved(context: *const Context, spelled: RustView) RustView {
    assert(context.front.language == .rust);
    assert(spelled.node < context.front.node_count());

    var current = unparenthesized(spelled);

    for (0..alias_depth_max) |_| {
        const item = declaration_of(context, current) orelse return current;
        if (item.kind() != .item_type) return current;
        if (item.child_first_of(.generics) != null) return current;

        const target = type_last_of(item) orelse return current;

        current = unparenthesized(target);
    }

    return current;
}

pub fn source_of_method(context: *const Context, function: *const Function) MethodSource {
    assert(context.front.language == .rust);
    assert(function.node < context.front.node_count());

    const container = context.view(function.node).rust.parent() orelse return .inherent;
    if (container.kind() == .item_trait) return .trait_declared;
    if (container.kind() != .item_impl) return .inherent;

    const implemented = container.child_first_of(.path) orelse return .inherent;
    const name = name_token_of(implemented) orelse return .trait_imported;
    const declared = bound_by(context, name) orelse return .trait_imported;
    return if (declared.kind() == .item_trait) .trait_declared else .trait_imported;
}

fn above_name(context: *const Context, binding: u32) ?RustView {
    const bindings = context.front.bindings();

    assert(context.front.language == .rust);
    assert(binding < bindings.count());

    const node = bindings.at(binding).node;
    if (node >= context.front.node_count()) return null;

    const above = context.view(node).rust.parent() orelse return null;
    if (above.holds(.ref_keyword)) return null;
    return above;
}

fn binding_at(context: *const Context, name: u32) ?u32 {
    assert(context.front.language == .rust);
    assert(name < context.front.tokens().len);

    const bindings = context.front.bindings();
    const found = bindings.reference_bound_named(context.front_token(name).span()) orelse
        return null;

    return bindings.reference_at(found).resolution.bound;
}

fn bound_by(context: *const Context, name: u32) ?RustView {
    assert(context.front.language == .rust);
    assert(name < context.front.tokens().len);

    const index = binding_at(context, name) orelse return null;
    const binding = context.front.bindings().at(index);
    if (binding.node >= context.front.node_count()) return null;

    const declared = context.view(binding.node).rust;

    return declared.parent();
}

fn bound_in(context: *const Context, semantic: *const RustSemantic, site: *const BoundSite) ?u32 {
    assert(site.scope < semantic.scope_count());
    assert(site.name.length > 0);

    const name = context.span_text(site.name);

    var candidate = semantic.binding_newest_in(
        site.scope,
        .value,
        &.{ .name = name, .source = context.source },
    );

    for (0..semantic.count()) |step| {
        const index = candidate orelse return null;

        if (step == newer_count_max) {
            if (declared_before(context, semantic, site)) |nearest| {
                if (nearest < index) {
                    candidate = nearest;

                    continue;
                }
            }
        }

        const held = semantic.at(index);

        if (held.from <= site.name.offset) {
            if (held.kind.opens(.value)) return index;
        }

        candidate = semantic.binding_older(
            index,
            &.{ .name = name, .source = context.source },
        );
    }

    return null;
}

fn constructed(context: *const Context, value: RustView) ?Place {
    assert(context.front.language == .rust);
    assert(value.node < context.front.node_count());

    switch (value.kind()) {
        .expr_call => {},
        .expr_path => return .{ .item = struct_named(context, value) orelse return null },
        .expr_struct => return .{ .item = declaration_followed(context, value) orelse return null },
        else => return null,
    }

    const target = value.child_first() orelse return null;
    if (target.kind() != .expr_path) return null;
    if (struct_named(context, target)) |item| return .{ .item = item };

    if (binding_of(context, target)) |binding| {
        return .{ .spelled = returned_type(context, binding) orelse return null };
    }

    const path = target.child_first_of(.path) orelse return null;
    const item = holder_called(context, path) orelse return null;
    const definition = item.as_definition() orelse return null;
    const holder = definition.name_token() orelse return null;
    const method = path.children().last() orelse return null;

    const called = context.tables.method_of(&.{
        .held = context.front_text(holder),
        .name = context.front_text(method.token_start()),
    }) orelse return null;

    const returned = returned_type(context, called.binding orelse return null) orelse return null;
    const held = declaration_of(context, returned) orelse return .{ .spelled = returned };
    return if (held.node == item.node) .{ .item = item } else .{ .spelled = returned };
}

fn container_at(context: *const Context, offset: u32) ?RustView {
    assert(context.front.language == .rust);
    assert(offset <= context.source.len);

    const found = context.enclosures.innermost(context.front, .{
        .offset = offset,
        .slot = container_slot,
    });

    return switch (found) {
        .absent, .unordered => null,
        .found => |position| context.view(position).rust,
    };
}

fn declaration_along(context: *const Context, named: RustView) ?RustView {
    assert(context.front.language == .rust);
    assert(named.node < context.front.node_count());

    const path = if (named.kind() == .path)
        named
    else
        named.child_first_of(.path) orelse return null;

    const resolver: RustResolver = .{ .context = context };
    const spelled = resolver.path_spelled(path) orelse return null;
    if (spelled.count < 2) return null;

    if (std.mem.eql(u8, spelled.first(), self_word)) {
        const offset = context.front_token(spelled.start).offset;
        const owner = resolver.implementor_at(offset) orelse return null;
        const held = declaration_of_type(&resolver, owner) orelse return null;

        return variant_named(context, held, spelled.last());
    }

    return switch (resolver.resolve(&spelled)) {
        .declared => |binding| resolver.holder_of(binding),
        .foreign, .module, .value => null,
        .items => |items| item_declared(context, &items),
        .member => |member| variant_named(
            context,
            resolver.holder_of(member.binding) orelse return null,
            member.name,
        ),
    };
}

fn declaration_followed(context: *const Context, named: RustView) ?RustView {
    assert(context.front.language == .rust);
    assert(named.node < context.front.node_count());

    const item = declaration_of(context, named) orelse return null;
    if (!imports(item)) return item;

    const resolver: RustResolver = .{ .context = context };

    return declaration_of_type(&resolver, named);
}

fn declared_before(
    context: *const Context,
    semantic: *const RustSemantic,
    site: *const BoundSite,
) ?u32 {
    const bindings = semantic.binding_slice();
    const name = context.span_text(site.name);

    assert(name.len > 0);
    assert(site.scope < semantic.scope_count());

    const count = std.sort.partitionPoint(
        RustSemantic.Binding,
        bindings,
        site.name.offset,
        is_named_at_or_before,
    );

    var index: u32 = @intCast(count);

    for (0..@min(count, neighbour_count_max)) |_| {
        index -= 1;

        const held = &bindings[index];
        if (held.scope != site.scope) continue;
        if (!std.mem.eql(u8, context.span_text(held.name), name)) continue;

        assert(index < count);

        return index;
    }

    return null;
}

fn declaration_of_type(resolver: *const RustResolver, typed: RustView) ?RustView {
    assert(typed.node < typed.tree.count());

    const spelled = resolver.path_named(typed) orelse return null;

    return declaration_resolved(resolver, &spelled);
}

fn declaration_resolved(resolver: *const RustResolver, spelled: *const Path) ?RustView {
    assert(spelled.count > 0);
    assert(spelled.start < resolver.context.tokens.len);

    return switch (resolver.resolve(spelled)) {
        .declared => |binding| resolver.holder_of(binding),
        .foreign, .member, .module, .value => null,
        .items => |items| item_declared(resolver.context, &items),
    };
}

fn declaration_at(context: *const Context, name: u32) ?RustView {
    assert(context.front.language == .rust);
    assert(name < context.front.tokens().len);

    if (!std.mem.eql(u8, context.front_text(name), self_word)) return bound_by(context, name);
    return item_at(context, context.front_token(name).offset);
}

fn declaration_of_segment(context: *const Context, segment: RustView) ?RustView {
    assert(segment.kind() == .path_segment);
    assert(segment.node < context.front.node_count());

    const ident = segment.child_first_of(.ident) orelse return null;

    return declaration_at(context, ident.token_start());
}

fn declares_a_type(item: RustView) bool {
    assert(item.node < item.tree.count());

    return switch (item.kind()) {
        .item_enum, .item_struct, .item_trait, .item_union => true,
        else => false,
    };
}

fn indexed_type(context: *const Context, spelled: RustView) ?RustView {
    assert(context.front.language == .rust);
    assert(spelled.node < context.front.node_count());

    const held = pointee(context, spelled);

    return switch (held.kind()) {
        .type_array, .type_slice => type_last_of(held),
        .type_path => type_argument_of(context, held, &containers),
        else => null,
    };
}

fn fields_of(item: RustView) ?RustChildren {
    assert(item.node < item.tree.count());

    switch (item.kind()) {
        .item_struct, .item_union, .variant => {},
        else => return null,
    }

    const holder = item.child_first_of(.fields_named) orelse
        item.child_first_of(.fields_unnamed) orelse return null;

    return holder.children_of(.field);
}

fn holder_called(context: *const Context, path: RustView) ?RustView {
    assert(path.kind() == .path);
    assert(path.node < context.front.node_count());

    const resolver: RustResolver = .{ .context = context };
    const owner = path.child_first_of(.path_segment) orelse return null;
    var spelled = resolver.path_spelled(path) orelse return null;
    if (spelled.count < 2) return null;

    spelled.count -= 1;

    const local = if (spelled.count == 1) declaration_of_segment(context, owner) else null;

    if (local) |item| {
        if (declares_a_type(item)) return item;
        if (!imports(item)) return null;
    }

    const item = declaration_resolved(&resolver, &spelled) orelse return null;
    return if (declares_a_type(item)) item else null;
}

fn imports(item: RustView) bool {
    assert(item.node < item.tree.count());

    return switch (item.kind()) {
        .use_name, .use_path, .use_rename => true,
        else => false,
    };
}

fn is_named_at_or_before(offset: u32, binding: RustSemantic.Binding) bool {
    return binding.name.offset <= offset;
}

fn item_at(context: *const Context, offset: u32) ?RustView {
    assert(context.front.language == .rust);
    assert(offset <= context.source.len);

    const container = container_at(context, offset) orelse return null;
    if (container.kind() != .item_impl) return container;

    const implemented = type_last_of(container) orelse return null;
    const held = name_token_of(implemented) orelse return null;

    return bound_by(context, held);
}

fn leads_out_of_the_file(context: *const Context, spelled: RustView) bool {
    assert(spelled.kind() == .type_path);
    assert(spelled.node < context.front.node_count());

    const path = spelled.child_first_of(.path) orelse return false;
    const segment = path.child_first_of(.path_segment) orelse return false;
    const name = segment.token_start();

    if (word_in(&outer_words, context.front_text(name))) return false;

    const binding = binding_at(context, name) orelse return true;

    return context.front.bindings().at(binding).class == .import;
}

fn member_type(context: *const Context, place: Place, name: []const u8) ?RustView {
    assert(context.front.language == .rust);
    assert(place.view().node < context.front.node_count());
    assert(name.len > 0);

    const ordinal = if (std.ascii.isDigit(name[0]))
        ordinal_of(name) orelse return null
    else
        null;

    const item = switch (place) {
        .item => |held| held,
        .spelled => |spelled| inner: {
            const held = pointee(context, spelled);
            if (held.kind() == .type_tuple) return held.child_at(ordinal orelse return null);
            break :inner declaration_of(context, held) orelse return null;
        },
    };

    if (ordinal) |position| return element_type(context, item, position);
    return field_type(context, item, name);
}

fn method_returned_name(context: *const Context, named: RustView) ?[]const u8 {
    assert(named.kind() == .ident);
    assert(named.node < context.front.node_count());

    const bindings = context.front.bindings();
    const name = context.front_text(named.token_start());
    var candidates = context.names().bindings_named(name);
    var found: ?[]const u8 = null;

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse break;
        const binding = bindings.at(index);
        if (binding.class != .method) continue;
        if (!std.mem.eql(u8, context.span_text(binding.name), name)) continue;

        const returned = binding_returned_name(context, index) orelse return null;

        if (found) |held| {
            if (!std.mem.eql(u8, held, returned)) return null;
        }

        found = returned;
    }

    return found;
}

fn item_declared(context: *const Context, items: *const RustResolver.Items) ?RustView {
    const held = items.slice();

    assert(held.len > 0);
    assert(context.front.language == .rust);

    if (held.len > 1) return null;

    const node = held[0].node orelse return null;

    return context.view(node).rust.parent();
}

fn name_token_of(named: RustView) ?u32 {
    assert(named.node < named.tree.count());

    const path = if (named.kind() == .path)
        named
    else
        named.child_first_of(.path) orelse return null;

    assert(path.kind() == .path);

    var segments = path.children_of(.path_segment);
    const segment = segments.next() orelse return null;
    if (segments.next() != null) return null;

    const ident = segment.child_first_of(.ident) orelse return null;
    const position = ident.token_start();

    assert(position < ident.token_end());

    return position;
}

fn place_after(context: *const Context, start: Place, steps: []const Step) ?Place {
    assert(context.front.language == .rust);
    assert(start.view().node < context.front.node_count());
    assert(steps.len <= place_depth_max);

    var held = start;

    for (0..steps.len) |taken| {
        const spelled = switch (steps[steps.len - taken - 1]) {
            .element => switch (held) {
                .item => null,
                .spelled => |spelled| indexed_type(context, spelled),
            },
            .member => |name| member_type(context, held, name),
        };

        held = .{ .spelled = spelled orelse return null };
    }

    return held;
}

fn place_at(context: *const Context, named: RustView) ?Place {
    assert(context.front.language == .rust);
    assert(named.node < context.front.node_count());

    if (named.kind() == .expr_struct) {
        return .{ .item = declaration_of(context, named) orelse return null };
    }

    if (named.kind() != .expr_path) return null;

    const name = name_token_of(named) orelse return null;

    if (std.mem.eql(u8, context.front_text(name), receiver_word)) {
        return .{ .item = item_at(context, named.span().offset) orelse return null };
    }

    const binding = binding_at(context, name) orelse return null;
    if (declared_type(context, binding)) |spelled| return .{ .spelled = spelled };

    const value = initializer_of(context, binding) orelse return null;
    if (value.kind() != .expr_struct) return null;
    return .{ .item = declaration_of(context, value) orelse return null };
}

fn place_named(context: *const Context, index: u32) ?Place {
    assert(context.front.language == .rust);
    assert(index < context.tokens.len);

    const token = context.tokens[index];

    if (std.mem.eql(u8, context.text(token), receiver_word)) {
        return .{ .item = item_at(context, token.offset) orelse return null };
    }

    if (token.kind != .identifier) return null;

    const binding = binding_named(context, token.span()) orelse return null;
    if (declared_type(context, binding)) |spelled| return .{ .spelled = spelled };
    return constructed(context, initializer_of(context, binding) orelse return null);
}

fn place_of(context: *const Context, place: RustView) ?Place {
    assert(context.front.language == .rust);
    assert(place.node < context.front.node_count());

    var current = place;
    var step_count: u32 = 0;
    var steps: [place_depth_max]Step = undefined;

    for (0..place_depth_max) |_| {
        const step: ?Step = switch (current.kind()) {
            .expr_field => member: {
                const named = current.child_at(1) orelse return null;

                break :member .{ .member = context.front_text(named.token_start()) };
            },
            .expr_group, .expr_paren, .expr_reference, .expr_unary => null,
            .expr_index => .element,
            else => break,
        };

        if (step) |held| {
            steps[step_count] = held;
            step_count += 1;
        }

        current = current.child_first() orelse return null;
    }

    const held = place_at(context, current) orelse return null;

    return place_after(context, held, steps[0..step_count]);
}

fn receiver_named(context: *const Context, place: Place) Receiver {
    assert(context.front.language == .rust);

    assert(place.view().node < context.front.node_count());

    switch (place) {
        .item => |item| return type_named(context, item),
        .spelled => |spelled| {
            const held = pointee(context, spelled);

            switch (held.kind()) {
                .type_array, .type_slice, .type_tuple => return .foreign,
                .type_path => {},
                else => return .unknown,
            }

            if (declaration_followed(context, held)) |item| {
                if (declares_a_type(item)) return type_named(context, item);
                if (item.kind() == .type_param) return .unknown;
            }

            const name = name_token_of(held) orelse {
                return if (leads_out_of_the_file(context, held)) .foreign else .unknown;
            };

            return .{ .named = context.front_text(name) };
        },
    }
}

fn reference_before(
    context: *const Context,
    semantic: *const RustSemantic,
    index: u32,
) ?PlacedReference {
    const references = semantic.reference_slice();

    assert(index < context.tokens.len);
    assert(references.len <= std.math.maxInt(u32));

    if (!semantic.references_sorted) return null;

    const after = std.sort.partitionPoint(
        RustSemantic.Reference,
        references,
        context.tokens[index].offset,
        starts_at_or_before,
    );

    if (after == 0) return null;

    const found = references[after - 1];
    const first = context.lexer_index_at(found.name.offset) orelse return null;

    assert(first <= index);

    return .{ .index = first, .scope = found.scope };
}

fn returned_type(context: *const Context, binding: u32) ?RustView {
    assert(context.front.language == .rust);
    assert(binding < context.front.bindings().count());

    const signature = above_name(context, binding) orelse return null;
    if (signature.kind() != .signature) return null;
    if (!signature.holds(.r_arrow)) return null;
    return type_last_of(signature);
}

fn scope_of_macro(context: *const Context, semantic: *const RustSemantic, macro: u32) ?u32 {
    assert(macro < context.tokens.len);
    assert(context.front.language == .rust);

    const head = reference_before(context, semantic, macro) orelse return null;
    if (macro - head.index > path_token_count_max) return null;

    for (context.tokens[head.index..macro]) |token| {
        if (token.kind == .identifier) continue;
        if (token.kind == .keyword) continue;
        if (!context.is_path_separator(token)) return null;
    }

    return head.scope;
}

fn segment_of_other_file(context: *const Context, spelled: RustView) ?RustView {
    assert(spelled.kind() == .type_path);
    assert(spelled.node < context.front.node_count());

    if (declaration_of(context, spelled)) |item| {
        if (declares_a_type(item)) return null;
    }

    const path = spelled.child_first_of(.path) orelse return null;
    const segment = path.children().last() orelse return null;
    if (segment.kind() != .path_segment) return null;
    if (segment.child_first_of(.ident) == null) return null;
    return segment;
}

fn spelled_out(context: *const Context, spelled: RustView) ?RustView {
    assert(context.front.language == .rust);
    assert(spelled.node < context.front.node_count());

    const declared = declaration_of(context, spelled) orelse return spelled;
    if (declared.kind() == .type_param) return null;
    return spelled;
}

fn starts_at_or_before(offset: u32, reference: RustSemantic.Reference) bool {
    return reference.name.offset <= offset;
}

fn struct_named(context: *const Context, named: RustView) ?RustView {
    assert(named.kind() == .expr_path);
    assert(named.node < context.front.node_count());

    const item = declaration_followed(context, named) orelse return null;
    return if (item.kind() == .item_struct) item else null;
}

fn type_argument_of(
    context: *const Context,
    spelled: RustView,
    comptime generics: []const []const u8,
) ?RustView {
    comptime assert(generics.len > 0);

    assert(spelled.kind() == .type_path);
    assert(spelled.node < context.front.node_count());

    const segment = segment_of_other_file(context, spelled) orelse return null;
    if (!word_in(generics, context.front_text(segment.token_start()))) return null;
    return type_last_of(segment);
}

fn type_last_of(node: RustView) ?RustView {
    assert(node.node < node.tree.count());

    var children = node.children();
    var found: ?RustView = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind().is_type()) found = child;
    }

    if (found) |held| assert(held.node > node.node);

    return found;
}

fn type_named(context: *const Context, item: RustView) Receiver {
    assert(context.front.language == .rust);
    assert(item.node < context.front.node_count());

    if (!declares_a_type(item)) return .unknown;

    const definition = item.as_definition() orelse return .unknown;
    const name = definition.name_token() orelse return .unknown;

    return .{ .named = context.front_text(name) };
}

fn unparenthesized(spelled: RustView) RustView {
    assert(spelled.node < spelled.tree.count());

    var current = spelled;

    for (0..paren_depth_max) |_| {
        if (current.kind() != .type_paren) return current;

        current = current.child_first() orelse return current;
    }

    return current;
}

fn variant_named(context: *const Context, holder: RustView, name: []const u8) ?RustView {
    const bindings = context.front.bindings();

    assert(context.front.language == .rust);
    assert(name.len > 0);

    if (holder.kind() != .item_enum) return null;

    var candidates = context.names().bindings_named(name);

    for (0..variant_count_max) |_| {
        const held = bindings.at(candidates.next() orelse return null);
        if (held.class != .variant) continue;
        if (!std.mem.eql(u8, context.span_text(held.name), name)) continue;

        const variant = context.view(held.node).rust.parent() orelse continue;
        const owner = variant.parent() orelse continue;
        if (owner.node == holder.node) return variant;
    }

    return null;
}

test "a name a macro holds resolves as the same name outside a macro" {
    const source = "const LIMIT: u32 = 1;\n\n" ++
        "fn f<const N: usize>(a: u32, (b, c): (u32, i32), held: Option<i32>) {\n" ++
        "    g(a, b, c, N, LIMIT);\n    let a = a as i64 - 1;\n    g(a, b, c);\n" ++
        "    if let Some(a) = held { g(a, b); }\n" ++
        "    while let Some(b) = held { g(a, b); }\n" ++
        "    match held { Some(c) if c > 1 => g(a, c), _ => g(a, c) }\n" ++
        "    for b in -5i32..5 { let c = b; g(b, c); }\n" ++
        "    let check = |a: i32| g(a, b);\n    { const LIMIT: u8 = 2; g(LIMIT, a); }\n" ++
        "    let Some(b) = held else { return g(a, b) };\n    g(b, check, LIMIT);\n" ++
        "    fn inner(a: i8) { g(a, LIMIT); }\n    unsafe { let b = c; g(b); }\n}\n\n" ++
        "impl Held { fn a(&self, b: u8) { let c = b; g(b, c, LIMIT); } }\n";

    var fixture: testing.Fixture = undefined;
    try fixture.init(.rust, source);
    defer fixture.deinit();

    const context = &fixture.context;
    const bindings = context.front.bindings();
    const semantic = bindings.rust;
    var checked: u32 = 0;

    for (semantic.reference_slice()) |reference| {
        if (reference.namespace != .value) continue;
        if (reference.resolution != .bound) continue;

        const binding = reference.resolution.bound;
        if (bindings.scope_at(bindings.at(binding).scope).class == .module) continue;

        const index = context.lexer_index_at(reference.name.offset) orelse
            return error.TestUnexpectedResult;
        const found = binding_in_macro(context, &.{ .macro = index, .name = reference.name });

        try std.testing.expectEqual(@as(?u32, binding), found);

        checked += 1;
    }

    try std.testing.expectEqual(@as(u32, 38), checked);
}
