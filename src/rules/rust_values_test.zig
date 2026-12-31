const std = @import("std");
const assert = std.debug.assert;
const rust_values = @import("rust_values.zig");
const scylla = @import("scylla");
const testing = @import("testing.zig");
const RustResolver = @import("rust_resolver.zig");
const RustView = scylla.rust.View;
const probe_word = "held";

test "the type of an arithmetic expression or a cast agrees with rustc" {
    const source =
        \\pub struct Range {
        \\    high: usize,
        \\    low: usize,
        \\    step: u8,
        \\}
        \\
        \\fn byte(held: u8) {}
        \\fn flag(held: bool) {}
        \\fn long(held: u64) {}
        \\fn long_lent(held: &u64) {}
        \\fn position(held: usize) {}
        \\fn position_lent(held: &usize) {}
        \\fn ratio(held: f32) {}
        \\
        \\fn probe(count: u8, is_open: bool, lent: &usize, range: Range, scale: &f32) {
        \\    let half = lent / 2;
        \\    let one = 1;
        \\    byte(count + 1);
        \\    byte(1 + count * 2 % 7);
        \\    byte(range.step ^ count);
        \\    flag(is_open & true);
        \\    long(count as u64 + 3);
        \\    long(range.low as u64);
        \\    long_lent(&(range.low as u64));
        \\    position(range.low + (range.high - range.low) / 2);
        \\    position(*lent | half);
        \\    position(lent - one);
        \\    position(range.low + half * one);
        \\    position_lent(&(half - 1));
        \\    ratio(scale * 2.0);
        \\    ratio((count as f32 - scale) / 4.0);
        \\}
        \\
    ;

    try types_agree(source, 14);
}

test "the type of a place or a call agrees with rustc" {
    const source =
        \\use std::rc::Rc;
        \\
        \\#[derive(Clone)]
        \\pub struct Chain {
        \\    all: Vec<Chain>,
        \\    rest: Option<Box<Chain>>,
        \\    step: Step,
        \\}
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Step(u32);
        \\
        \\pub struct Pair<Left, Right> {
        \\    left: Left,
        \\    right: Right,
        \\}
        \\
        \\impl Chain {
        \\    fn first(&self) -> &Chain {
        \\        chain_lent(self);
        \\        chain(self.clone());
        \\
        \\        &self.all[0]
        \\    }
        \\
        \\    fn made(self: Box<Self>) -> Self {
        \\        chain_lent(&*self);
        \\        chain_lent(&**&self);
        \\
        \\        *self
        \\    }
        \\}
        \\
        \\fn boxed(held: Box<Chain>) {}
        \\fn chain(held: Chain) {}
        \\fn chain_lent(held: &Chain) {}
        \\fn chain_lent_twice(held: &&Chain) {}
        \\fn chain_mutable(held: &mut Chain) {}
        \\fn chains(held: &[Chain]) {}
        \\fn step(held: Step) {}
        \\fn step_lent(held: &Step) {}
        \\fn text(held: &str) {}
        \\
        \\fn probe(
        \\    inner: Box<Chain>,
        \\    lent: &Chain,
        \\    pair: Pair<Step, &Chain>,
        \\    held: &str,
        \\    index: usize,
        \\) -> Option<()> {
        \\    let built = inner.clone().made();
        \\    let mut spare = lent.clone();
        \\    let shared: Rc<Chain> = Rc::new(lent.clone());
        \\    let trees: &[Chain] = &lent.all;
        \\
        \\    chain_lent(&built);
        \\    chain_mutable(&mut spare);
        \\    chain_lent(&*shared);
        \\    chain_lent(built.first());
        \\    chain_lent(pair.right);
        \\    chain_lent(lent.rest.as_deref()?);
        \\    chain_lent(&trees[0]);
        \\    chain_lent(&trees[index]);
        \\    chain_lent(&built.all[index + 1]);
        \\    chain_lent_twice(&lent);
        \\    chains(trees);
        \\    chains(&trees[1..]);
        \\    step(pair.left);
        \\    step(lent.step);
        \\    step(Step(3));
        \\    step_lent(&lent.step);
        \\    text(held);
        \\    text(&held[1..]);
        \\    boxed(lent.rest.clone()?);
        \\    chain(*inner);
        \\    chain(built);
        \\
        \\    for position in 0..trees.len() {
        \\        chain_lent(&trees[position]);
        \\    }
        \\
        \\    Some(())
        \\}
        \\
    ;

    try types_agree(source, 26);
}

test "the type of a matched or an iterated value agrees with rustc" {
    const source =
        \\pub enum Json {
        \\    Items(Vec<Json>),
        \\    Named { inner: Box<Json>, title: String },
        \\    Nested(Box<Json>),
        \\}
        \\
        \\fn json(held: Json) {}
        \\fn json_boxed(held: Box<Json>) {}
        \\fn json_boxed_lent(held: &Box<Json>) {}
        \\fn json_lent(held: &Json) {}
        \\fn json_mutable(held: &mut Json) {}
        \\fn title(held: String) {}
        \\fn title_lent(held: &String) {}
        \\
        \\fn lent(value: &Json) -> u32 {
        \\    match value {
        \\        Json::Items(items) => {
        \\            for item in items {
        \\                json_lent(item);
        \\            }
        \\
        \\            items.iter().rev().for_each(|item| json_lent(item));
        \\
        \\            items.iter().fold(0, |total, item| {
        \\                json_lent(item);
        \\                total + 1
        \\            })
        \\        }
        \\        Json::Named { inner, title } => {
        \\            json_boxed_lent(inner);
        \\            json_lent(&**inner);
        \\            title_lent(title);
        \\
        \\            2
        \\        }
        \\        Json::Nested(inner) => {
        \\            let next = inner;
        \\            json_boxed_lent(next);
        \\
        \\            3
        \\        }
        \\    }
        \\}
        \\
        \\fn mutable(value: &mut Json) {
        \\    if let Json::Items(items) = value {
        \\        for item in items.iter_mut() {
        \\            json_mutable(item);
        \\        }
        \\
        \\        if let Some(item) = items.first_mut() {
        \\            mutable(item);
        \\        }
        \\    }
        \\}
        \\
        \\fn owned(value: Json, raised: Result<Json, String>, maybe: Option<&Json>) -> Option<()> {
        \\    let Json::Named { inner, title: named } = value else {
        \\        return None;
        \\    };
        \\
        \\    title(named);
        \\    json_boxed(inner);
        \\    json_lent(maybe?);
        \\
        \\    match raised {
        \\        Ok(Json::Items(items)) => {
        \\            for item in items {
        \\                json(item);
        \\            }
        \\        }
        \\        Ok(found) => json(found),
        \\        Err(_) => return None,
        \\    }
        \\
        \\    Some(())
        \\}
        \\
    ;

    try types_agree(source, 13);
}

test "the type of a text or a slice agrees with rustc" {
    const source =
        \\#[derive(Clone)]
        \\pub struct Chain {
        \\    all: Vec<Chain>,
        \\    title: String,
        \\}
        \\
        \\pub struct Near<'a> {
        \\    chain: Option<&'a Chain>,
        \\    label: &'a str,
        \\}
        \\
        \\fn chain(held: Chain) {}
        \\fn chain_lent(held: &Chain) {}
        \\fn chain_maybe(held: Option<&Chain>) {}
        \\fn chains(held: Vec<Chain>) {}
        \\fn chains_viewed(held: &[Chain]) {}
        \\fn chains_viewed_mutable(held: &mut [Chain]) {}
        \\fn text(held: String) {}
        \\fn text_lent(held: &String) {}
        \\fn title(held: &str) {}
        \\fn title_lent(held: &&str) {}
        \\
        \\fn probe(
        \\    lent: &Chain,
        \\    lent_twice: &&Chain,
        \\    list: &mut Vec<Chain>,
        \\    name: &str,
        \\    near: Near,
        \\    row: [Chain; 3],
        \\) {
        \\    let label = "held";
        \\
        \\    chain(lent.to_owned());
        \\    chain_lent(lent_twice.clone());
        \\    chain_lent(lent_twice.to_owned());
        \\    chain_lent(near.chain.unwrap());
        \\    chain_maybe(near.chain);
        \\    chains(lent.all.to_owned());
        \\    chains_viewed(&lent.all[1..]);
        \\    chains_viewed(lent.all.as_slice());
        \\    chains_viewed(&row[..2]);
        \\    chains_viewed_mutable(list.as_mut_slice());
        \\    chains_viewed_mutable(&mut list[1..]);
        \\    text(String::from(name));
        \\    text(format!("{name}{label}"));
        \\    text(label.to_owned());
        \\    text(lent.title.clone());
        \\    text(name.to_string());
        \\    text("held".to_uppercase());
        \\    text_lent(&name.to_owned());
        \\    title("held");
        \\    title(label);
        \\    title(lent.title.as_str());
        \\    title(lent.title.trim());
        \\    title(near.label);
        \\    title(r"held");
        \\    title(&lent.title[1..]);
        \\    title_lent(&"held");
        \\    title_lent(&near.label);
        \\}
        \\
    ;

    try types_agree(source, 27);
}

fn annotation_probed(resolver: *const RustResolver, function: RustView) ?RustView {
    if (function.kind() != .item_fn) return null;

    const signature = function.child_first_of(.signature) orelse return null;
    if (signature.children_of(.pat_type).count() != 1) return null;

    const parameter = signature.child_first_of(.pat_type) orelse return null;
    const name = parameter.child_first() orelse return null;

    assert(name.token_start() < name.token_end());

    if (!std.mem.eql(u8, name.text(resolver.context.source), probe_word)) return null;
    return RustResolver.child_typed(parameter);
}

fn annotation_wanted(resolver: *const RustResolver, call: RustView) ?RustView {
    if (call.kind() != .expr_call) return null;

    const context = resolver.context;
    const callee = call.child_first() orelse return null;

    for (context.front.nodes_of(.function)) |node| {
        const function = context.view(node).rust;
        const annotation = annotation_probed(resolver, function) orelse continue;
        const name = function.child_first().?.child_first_of(.ident) orelse continue;

        assert(annotation.index() > function.index());

        if (std.mem.eql(u8, name.text(context.source), callee.text(context.source))) {
            return annotation;
        }
    }

    return null;
}

fn type_read(resolver: *const RustResolver, value: RustView) []const u8 {
    const context = resolver.context;
    var found: ?RustView = null;

    assert(resolver.is_ready);
    assert(value.kind().is_node());

    for (context.front.nodes_of(.function)) |node| {
        const function = context.view(node).rust;
        const annotation = annotation_probed(resolver, function) orelse continue;

        const is_held = rust_values.has_type(resolver, &.{
            .annotation = annotation,
            .coerces = false,
            .value = value,
        });

        if (!is_held) continue;
        if (found != null) return "several types";

        found = annotation;
    }

    const annotation = found orelse return "no type";
    return annotation.text(context.source);
}

fn types_agree(source: []const u8, count: u32) !void {
    assert(source.len > 0);
    assert(count > 0);

    var fixture: testing.Fixture = undefined;

    try fixture.init(.rust, source);
    defer fixture.deinit();

    const context = &fixture.context;
    var resolver: RustResolver = .{ .context = context };
    var checked: u32 = 0;

    resolver.prepare();

    for (context.front.nodes_of(.call)) |node| {
        const call = context.view(node).rust;
        const wanted = annotation_wanted(&resolver, call) orelse continue;
        const value = call.children().last() orelse return error.TestUnexpectedResult;

        try std.testing.expectEqualStrings(wanted.text(source), type_read(&resolver, value));

        checked += 1;
    }

    try std.testing.expectEqual(count, checked);
}
