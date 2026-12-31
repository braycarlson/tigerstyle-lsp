const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_side_effects = @import("assert_side_effects.zig");
const testing = @import("../testing.zig");
const Language = scylla.Language;

const alternatives_rust =
    \\#[cfg(unix)]
    \\fn width(items: &mut Vec<u32>) -> bool {
    \\    items.push(1);
    \\    true
    \\}
    \\
    \\#[cfg(not(unix))]
    \\fn width(items: &mut Vec<u32>) -> bool {
    \\    items.clear();
    \\    true
    \\}
    \\
    \\static mut TOTAL: u32 = 0;
    \\
    \\#[cfg(unix)]
    \\fn height() -> bool {
    \\    unsafe { TOTAL += 1 };
    \\    true
    \\}
    \\
    \\#[cfg(not(unix))]
    \\fn height() -> bool {
    \\    true
    \\}
    \\
    \\fn one() -> bool {
    \\    fn helper() -> bool {
    \\        unsafe { TOTAL += 1 };
    \\        true
    \\    }
    \\    assert!(helper()); // reports
    \\    helper()
    \\}
    \\
    \\fn two() -> bool {
    \\    fn helper() -> bool {
    \\        true
    \\    }
    \\    assert!(helper());
    \\    helper()
    \\}
    \\
    \\fn check(items: &mut Vec<u32>) {
    \\    assert!(width(items)); // reports
    \\    assert!(height());
    \\    assert!(one()); // reports
    \\    assert!(two());
    \\}
;

const attributes_python =
    \\import copy
    \\from unittest import mock
    \\
    \\TOTAL = []
    \\
    \\
    \\class Reader:
    \\    names = []
    \\    total = 0
    \\
    \\    def __init__(self):
    \\        self.count = 1
    \\        self.items = []
    \\
    \\    def class_adds(self):
    \\        type(self).total += 1
    \\        return True
    \\
    \\    def class_appends(self):
    \\        type(self).names.append(1)
    \\        return True
    \\
    \\    def class_sets(self):
    \\        setattr(type(self), "total", 2)
    \\        return True
    \\
    \\    def class_reads(self):
    \\        return type(self).total == 0
    \\
    \\    def class_built(self):
    \\        kind = type("Kind", (), {})
    \\        kind.total = 2
    \\        return True
    \\
    \\    def class_of_mock(self):
    \\        held = mock.Mock()
    \\        type(held).total = mock.PropertyMock(return_value=2)
    \\        return True
    \\
    \\    def class_calls(self):
    \\        type(self)().count = 2
    \\        return True
    \\
    \\    def fields_set(self):
    \\        vars(self)["count"] = 2
    \\        return True
    \\
    \\    def fields_updated(self):
    \\        self.__dict__.update(count=2)
    \\        return True
    \\
    \\    def fields_read(self):
    \\        return vars(self)["count"] == 1
    \\
    \\    def fields_copied(self):
    \\        held = dict(vars(self))
    \\        held["count"] = 2
    \\        return True
    \\
    \\    def copy_set(self):
    \\        held = copy.copy(self)
    \\        vars(held)["count"] = 2
    \\        held.__dict__.update(count=3)
    \\        return True
    \\
    \\    def copy_appended(self):
    \\        held = copy.copy(self)
    \\        vars(held)["items"].append(1)
    \\        return True
    \\
    \\    def copy_replaced(self):
    \\        held = copy.copy(self)
    \\        held.__dict__["items"] = []
    \\        held.items.append(1)
    \\        return True
    \\
    \\    def object_sets(self):
    \\        object.__setattr__(self, "count", 2)
    \\        return True
    \\
    \\    def object_sets_copy(self):
    \\        held = copy.copy(self)
    \\        object.__setattr__(held, "count", 2)
    \\        return True
    \\
    \\    def parent_sets(self):
    \\        super().__setattr__("count", 2)
    \\        return True
    \\
    \\
    \\def check(reader: Reader):
    \\    assert reader.class_adds()  # reports
    \\    assert reader.class_appends()  # reports
    \\    assert reader.class_sets()  # reports
    \\    assert reader.class_reads()
    \\    assert reader.class_built()
    \\    assert reader.class_of_mock()
    \\    assert reader.class_calls()
    \\    assert reader.fields_set()  # reports
    \\    assert reader.fields_updated()  # reports
    \\    assert reader.fields_read()
    \\    assert reader.fields_copied()
    \\    assert reader.copy_set()
    \\    assert reader.copy_appended()  # reports
    \\    assert reader.copy_replaced()
    \\    assert reader.object_sets()  # reports
    \\    assert reader.object_sets_copy()
    \\    assert reader.parent_sets()  # reports
;

const borrows_rust =
    \\struct Held<'n> {
    \\    items: Vec<u32>,
    \\    name: &'n str,
    \\    seen: u32,
    \\}
    \\
    \\struct Lent<'h> {
    \\    items: &'h mut Vec<u32>,
    \\}
    \\
    \\impl<'n> Held<'n> {
    \\    fn items_mut(&mut self) -> &mut Vec<u32> {
    \\        &mut self.items
    \\    }
    \\
    \\    fn lent(&mut self) -> Lent<'_> {
    \\        Lent { items: self.items_mut() }
    \\    }
    \\
    \\    fn lent_by_name<'h>(&'h mut self) -> Option<Lent<'h>> {
    \\        Some(self.lent())
    \\    }
    \\
    \\    fn lent_in_short(&mut self) -> Option<Lent> {
    \\        Some(self.lent())
    \\    }
    \\
    \\    fn counted(&mut self) -> &mut Vec<u32> {
    \\        self.seen += 1;
    \\        &mut self.items
    \\    }
    \\
    \\    fn counted_later(&mut self) -> Lent<'_> {
    \\        Lent { items: self.counted() }
    \\    }
    \\
    \\    fn first(&mut self) -> Option<&u32> {
    \\        self.items.first()
    \\    }
    \\
    \\    fn named(&mut self) -> &'n str {
    \\        self.name
    \\    }
    \\}
    \\
    \\struct Walk<'h> {
    \\    rest: Vec<&'h mut u32>,
    \\}
    \\
    \\impl<'h> Walk<'h> {
    \\    fn step(&mut self) -> Option<&'h mut u32> {
    \\        self.rest.pop()
    \\    }
    \\
    \\    fn peeked(&mut self) -> Option<&mut &'h mut u32> {
    \\        self.rest.last_mut()
    \\    }
    \\}
    \\
    \\struct Rows<'h> {
    \\    held: std::slice::IterMut<'h, u32>,
    \\    items: Vec<u32>,
    \\    order: std::vec::IntoIter<usize>,
    \\}
    \\
    \\impl<'h> Rows<'h> {
    \\    fn leading(&mut self) -> Option<&mut u32> {
    \\        self.items.iter_mut().next()
    \\    }
    \\
    \\    fn following(&mut self) -> Option<&mut u32> {
    \\        self.held.next()
    \\    }
    \\
    \\    fn ordered(&mut self) -> Option<&mut u32> {
    \\        let position = self.order.next()?;
    \\        self.items.get_mut(position)
    \\    }
    \\}
    \\
    \\fn first_of(items: &mut Vec<u32>) -> &mut u32 {
    \\    &mut items[0]
    \\}
    \\
    \\fn check(held: &mut Held, walk: &mut Walk, items: &mut Vec<u32>) {
    \\    assert!(held.items_mut().is_empty()); // reports
    \\    assert!(held.lent().items.is_empty()); // reports
    \\    assert!(walk.step().is_none()); // reports
    \\    assert!(*first_of(items) == 1); // reports
    \\}
    \\
    \\fn check_unknown<T>(
    \\    held: impl Fn(u32) -> Held<'static>,
    \\    rows: impl Fn(u32) -> Rows<'static>,
    \\    walk: impl Fn(u32) -> Walk<'static>,
    \\) {
    \\    let mut one = held(1);
    \\    assert!(one.items_mut().is_empty());
    \\    assert!(one.lent().items.is_empty());
    \\    assert!(one.lent_by_name().is_some());
    \\    assert!(one.lent_in_short().is_some());
    \\    assert!(one.counted().is_empty()); // reports
    \\    assert!(one.counted_later().items.is_empty()); // reports
    \\    assert!(one.first().is_none()); // reports
    \\    assert!(one.named().is_empty()); // reports
    \\
    \\    let mut two = walk(2);
    \\    assert!(two.step().is_none()); // reports
    \\    assert!(two.peeked().is_none());
    \\
    \\    let mut three = rows(3);
    \\    assert!(three.leading().is_none());
    \\    assert!(three.following().is_none()); // reports
    \\    assert!(three.ordered().is_none()); // reports
    \\}
;

const built_values_rust =
    \\struct Reader {
    \\    filled: u32,
    \\}
    \\
    \\static mut TOTAL: u32 = 0;
    \\
    \\impl Reader {
    \\    fn new() -> Self {
    \\        Reader { filled: 0 }
    \\    }
    \\
    \\    fn advance(&mut self) -> bool {
    \\        self.filled += 1;
    \\        true
    \\    }
    \\
    \\    fn fill(&mut self) -> bool {
    \\        self.filled += 1;
    \\        true
    \\    }
    \\
    \\    fn next(&mut self) -> bool {
    \\        unsafe { TOTAL += 1 };
    \\        true
    \\    }
    \\
    \\    fn chain(&mut self) -> &mut Self {
    \\        self.filled += 1;
    \\        self
    \\    }
    \\
    \\    fn push(mut self, value: u32) -> Self {
    \\        self.filled += value;
    \\        self
    \\    }
    \\}
    \\
    \\struct Wrapping(u32);
    \\
    \\impl Wrapping {
    \\    fn next(&mut self) -> bool {
    \\        self.0 += 1;
    \\        true
    \\    }
    \\}
    \\
    \\fn made() -> Reader {
    \\    Reader::new()
    \\}
    \\
    \\fn lent(held: &mut Reader) -> &mut Reader {
    \\    held
    \\}
    \\
    \\fn grown(items: &mut Vec<u32>) -> bool {
    \\    items.push(1);
    \\    true
    \\}
    \\
    \\fn check(held: &mut Reader, items: &mut Vec<u32>) {
    \\    assert!(Reader { filled: 0 }.fill());
    \\    assert!(Reader::new().fill() && Reader::new().advance());
    \\    assert!((Reader { filled: 0 }).fill() && (Reader::new()).fill());
    \\    assert!(made().fill() && made().advance());
    \\    assert!(Wrapping(3).next());
    \\    assert!(Reader::new().chain().fill());
    \\    assert!(Reader::new().push(1).push(2).filled == 3);
    \\    assert!(Reader::advance(&mut Reader::new()));
    \\    assert!(grown(&mut Vec::new()) && grown(&mut vec![1]));
    \\    assert!({
    \\        let mut inner = Reader::new();
    \\        inner.advance() && Reader::advance(&mut inner)
    \\    });
    \\    assert!(Reader::new().next()); // reports
    \\    assert!(lent(held).fill()); // reports
    \\    assert!(held.chain().fill()); // reports
    \\    assert!((held).fill()); // reports
    \\    assert!((&mut *held).advance()); // reports
    \\    assert!(grown(items)); // reports
    \\    assert!(grown(&mut *items)); // reports
    \\    assert!({
    \\        let inner = &mut *held;
    \\        inner.advance() // reports
    \\    });
    \\}
;

const callbacks_go =
    \\package main
    \\
    \\var items []int
    \\
    \\type Reader struct {
    \\    action func()
    \\    count  int
    \\}
    \\
    \\func apply(action func()) {
    \\    action()
    \\}
    \\
    \\func assert(ok bool) {
    \\    if !ok {
    \\        panic("assertion")
    \\    }
    \\}
    \\
    \\func calls() bool {
    \\    visit := func() { items = append(items, 1) }
    \\    visit()
    \\
    \\    return true
    \\}
    \\
    \\func keeps() bool {
    \\    held := Reader{action: func() { items = append(items, 1) }}
    \\
    \\    return held.count == 0
    \\}
    \\
    \\func runs() bool {
    \\    apply(func() { items = append(items, 1) })
    \\
    \\    return true
    \\}
    \\
    \\func check() {
    \\    assert(runs()) // reports
    \\    assert(calls()) // reports
    \\    assert(keeps())
    \\}
;

const callbacks_javascript =
    \\import assert from "node:assert";
    \\
    \\const items = [];
    \\
    \\function runs(values) {
    \\    values.forEach((value) => {
    \\        items.push(value);
    \\    });
    \\
    \\    return true;
    \\}
    \\
    \\function calls() {
    \\    const visit = () => items.push(1);
    \\
    \\    visit();
    \\
    \\    return true;
    \\}
    \\
    \\function keeps() {
    \\    const held = { visit: () => items.push(1) };
    \\
    \\    return held !== null;
    \\}
    \\
    \\function later() {
    \\    setTimeout(() => items.push(1), 0);
    \\
    \\    return true;
    \\}
    \\
    \\function check() {
    \\    assert(runs([1])); // reports
    \\    assert(calls()); // reports
    \\    assert(keeps());
    \\    assert(later());
    \\}
    \\
    \\check();
;

const callbacks_odin =
    \\package main
    \\
    \\items: [dynamic]int
    \\
    \\Reader :: struct {
    \\    action: proc(),
    \\    count:  int,
    \\}
    \\
    \\apply :: proc(action: proc()) {
    \\    action()
    \\}
    \\
    \\calls :: proc() -> bool {
    \\    visit :: proc() { append(&items, 1) }
    \\    visit()
    \\
    \\    return true
    \\}
    \\
    \\keeps :: proc() -> bool {
    \\    held := Reader{action = proc() { append(&items, 1) }}
    \\
    \\    return held.count == 0
    \\}
    \\
    \\runs :: proc() -> bool {
    \\    apply(proc() { append(&items, 1) })
    \\
    \\    return true
    \\}
    \\
    \\check :: proc() {
    \\    assert(runs()) // reports
    \\    assert(calls()) // reports
    \\    assert(keeps())
    \\}
;

const callbacks_python =
    \\import atexit
    \\
    \\
    \\class Counter:
    \\    count = 0
    \\
    \\
    \\def runs(values):
    \\    return list(filter(lambda value: setattr(Counter, "count", value), values)) == []
    \\
    \\
    \\def calls():
    \\    def visit():
    \\        Counter.count += 1
    \\
    \\    visit()
    \\    return True
    \\
    \\
    \\def keeps():
    \\    held = {"visit": lambda: setattr(Counter, "count", 4)}
    \\    return held is not None
    \\
    \\
    \\def later():
    \\    atexit.register(lambda: setattr(Counter, "count", 5))
    \\    return True
    \\
    \\
    \\def check():
    \\    assert runs([3])  # reports
    \\    assert calls()  # reports
    \\    assert keeps()
    \\    assert later()
;

const captures_python =
    \\import copy
    \\
    \\TOTAL = []
    \\
    \\
    \\class Reader:
    \\    def __init__(self):
    \\        self.count = 1
    \\        self.items = [[1], [2]]
    \\
    \\    def element(self):
    \\        match self.items:
    \\            case [first, *_]:
    \\                first.append(1)
    \\        return True
    \\
    \\    def element_of_copy(self):
    \\        match list(self.items):
    \\            case [first, *_]:
    \\                first.append(1)
    \\        return True
    \\
    \\    def element_of_own(self):
    \\        match [[1], [2]]:
    \\            case [first, *_]:
    \\                first.append(1)
    \\        return True
    \\
    \\    def element_read(self):
    \\        match self.items:
    \\            case [first, *_]:
    \\                return len(first) == 1
    \\        return True
    \\
    \\    def element_replaced(self):
    \\        match self.items:
    \\            case [first, *_]:
    \\                first = []
    \\                first.append(1)
    \\        return True
    \\
    \\    def field(self):
    \\        match self:
    \\            case Reader(items=held):
    \\                held.append(1)
    \\        return True
    \\
    \\    def field_added(self):
    \\        match self:
    \\            case Reader(count=held):
    \\                held += 1
    \\        return True
    \\
    \\    def whole(self):
    \\        match self.items:
    \\            case held:
    \\                held.append(1)
    \\        return True
    \\
    \\    def whole_named(self):
    \\        match self.items:
    \\            case [_, _] as held:
    \\                held.append(1)
    \\        return True
    \\
    \\    def whole_of_copy(self):
    \\        match list(self.items):
    \\            case held:
    \\                held.append(1)
    \\        return True
    \\
    \\    def rest(self):
    \\        match self.items:
    \\            case [_, *others]:
    \\                others.append(1)
    \\        return True
    \\
    \\    def rest_of_fields(self):
    \\        match vars(self):
    \\            case {"count": _, **others}:
    \\                others["count"] = 2
    \\        return True
    \\
    \\    def rest_element(self):
    \\        match self.items:
    \\            case [_, *others]:
    \\                others[0].append(1)
    \\        return True
    \\
    \\
    \\def check(reader: Reader):
    \\    assert reader.element()  # reports
    \\    assert reader.element_of_copy()  # reports
    \\    assert reader.element_of_own()
    \\    assert reader.element_read()
    \\    assert reader.element_replaced()
    \\    assert reader.field()  # reports
    \\    assert reader.field_added()
    \\    assert reader.whole()  # reports
    \\    assert reader.whole_named()  # reports
    \\    assert reader.whole_of_copy()
    \\    assert reader.rest()
    \\    assert reader.rest_of_fields()
    \\    assert reader.rest_element()  # reports
;

const closures_python =
    \\def counts():
    \\    count = 0
    \\
    \\    def bump():
    \\        nonlocal count
    \\        count += 1
    \\        return True
    \\
    \\    bump()
    \\    return count > 0
    \\
    \\
    \\def stores_in_a_capture():
    \\    held = []
    \\
    \\    def push():
    \\        held.append(1)
    \\        return True
    \\
    \\    assert push()  # reports
    \\    push()
    \\    return len(held) > 0
    \\
    \\
    \\def rebinds(values):
    \\    held = values
    \\    held = held + [1]
    \\    held.append(2)
    \\    return True
    \\
    \\
    \\def aliases(values):
    \\    held = values
    \\    held.append(2)
    \\    return True
    \\
    \\
    \\def branches(values, ready):
    \\    held = values if ready else []
    \\    held.append(2)
    \\    return True
    \\
    \\
    \\def nested(rows):
    \\    for row in rows:
    \\        row.append(1)
    \\    return True
    \\
    \\
    \\def nested_copy(rows):
    \\    held = list(rows)
    \\    held[0].append(1)
    \\    return True
    \\
    \\
    \\def fills(values=[]):
    \\    values.append(1)
    \\    return True
    \\
    \\
    \\def deletes(table):
    \\    del table["a"]
    \\    return True
    \\
    \\
    \\def names_only(values):
    \\    def later():
    \\        values.append(1)
    \\
    \\    return later is not None
    \\
    \\
    \\def run(values, rows, table):
    \\    assert counts()
    \\    assert stores_in_a_capture()
    \\    assert rebinds(values)
    \\    assert aliases(values)  # reports
    \\    assert branches(values, True)  # reports
    \\    assert nested(rows)  # reports
    \\    assert nested_copy(rows)  # reports
    \\    assert deletes(table)  # reports
    \\    assert names_only(values)
;

const copies_go =
    \\package copies
    \\
    \\import "slices"
    \\
    \\type Reader struct {
    \\    count int
    \\    items []int
    \\}
    \\
    \\func assert(ok bool) {
    \\    if !ok {
    \\        panic("not ok")
    \\    }
    \\}
    \\
    \\func (r Reader) Aliased(value int) bool {
    \\    r.items[0] = value
    \\
    \\    return true
    \\}
    \\
    \\func (r Reader) Cloned(value int) bool {
    \\    r.items = slices.Clone(r.items)
    \\    r.items[0] = value
    \\
    \\    return true
    \\}
    \\
    \\func (r Reader) Made(value int) bool {
    \\    r.items = make([]int, 4)
    \\    r.items[0] = value
    \\
    \\    return true
    \\}
    \\
    \\func (r Reader) Pop() bool {
    \\    held := make([]int, len(r.items))
    \\    copy(held, r.items)
    \\    held[0] = 1
    \\
    \\    return held[0] == 1
    \\}
    \\
    \\func (r *Reader) Reset() bool {
    \\    r.count = 0
    \\
    \\    return true
    \\}
    \\
    \\func test(r Reader) {
    \\    assert(r.Aliased(1)) // reports
    \\    assert(r.Cloned(1))
    \\    assert(r.Made(1))
    \\    assert(r.Pop())
    \\    assert(r.Reset()) // reports
    \\}
;

const copies_python =
    \\import copy
    \\
    \\
    \\class Query:
    \\    def __init__(self):
    \\        self.parts = []
    \\        self.tables = []
    \\
    \\    @property
    \\    def held(self):
    \\        return self.parts
    \\
    \\    def add(self, part):
    \\        self.parts.append(part)
    \\        return True
    \\
    \\    def grown(self, part):
    \\        made: Query = copy.copy(self)
    \\        made.parts = list(self.parts)
    \\        made.add(part)
    \\        return len(made.parts) > len(self.parts)
    \\
    \\    def pop(self):
    \\        self.held.append(1)
    \\        return True
    \\
    \\    def shared(self, part):
    \\        made: Query = copy.copy(self)
    \\        made.add(part)
    \\        return True
    \\
    \\
    \\def push_part(query):
    \\    query.parts.append(1)
    \\
    \\
    \\def cloned(query):
    \\    made = copy.copy(query)
    \\    made.parts = list(query.parts)
    \\    push_part(made)
    \\    return len(made.parts) > len(query.parts)
    \\
    \\
    \\def keyed(values):
    \\    made = dict(values)
    \\    made["parts"] = list(values["parts"])
    \\    push_key(made)
    \\    return len(made["parts"]) > len(values["parts"])
    \\
    \\
    \\def kept(query):
    \\    made = copy.copy(query)
    \\    push_part(made)
    \\    return True
    \\
    \\
    \\def push_key(values):
    \\    values["parts"].append(1)
    \\
    \\
    \\def test(query: Query, values):
    \\    assert query.grown(1)
    \\    assert query.pop()  # reports
    \\    assert query.shared(1)  # reports
    \\    assert cloned(query)
    \\    assert keyed(values)
    \\    assert kept(query)  # reports
;

const dispatched_rust =
    \\use std::cell::Cell;
    \\
    \\struct Counter {
    \\    count: Cell<u32>,
    \\}
    \\
    \\trait Counts {
    \\    fn bump(&self) -> bool;
    \\    fn cell(&self) -> &Cell<u32>;
    \\    fn push(&mut self) -> bool;
    \\
    \\    fn grow(&self) -> bool {
    \\        self.cell().set(1);
    \\        true
    \\    }
    \\
    \\    fn step(&self) -> bool {
    \\        self.cell().set(1);
    \\        true
    \\    }
    \\}
    \\
    \\impl Counts for Counter {
    \\    fn bump(&self) -> bool {
    \\        self.count.set(1);
    \\        true
    \\    }
    \\
    \\    fn cell(&self) -> &Cell<u32> {
    \\        &self.count
    \\    }
    \\
    \\    fn push(&mut self) -> bool {
    \\        true
    \\    }
    \\
    \\    fn step(&self) -> bool {
    \\        true
    \\    }
    \\}
    \\
    \\fn check(counter: &mut Counter) {
    \\    assert!(counter.bump()); // reports
    \\    assert!(Counter::bump(counter)); // reports
    \\    assert!(Counts::bump(counter));
    \\    assert!(<Counter as Counts>::bump(counter)); // reports
    \\    assert!(counter.grow()); // reports
    \\    assert!(Counts::grow(counter)); // reports
    \\    assert!(counter.push()); // reports
    \\    assert!(Counts::push(counter)); // reports
    \\    assert!(counter.step());
    \\    assert!(Counts::step(counter));
    \\}
    \\
    \\fn check_any<T: Counts>(counter: &T) {
    \\    assert!(counter.bump());
    \\    assert!(counter.grow()); // reports
    \\    assert!(counter.step());
    \\}
    \\
    \\fn check_some(counter: &impl Counts) {
    \\    assert!(counter.bump());
    \\    assert!(counter.grow()); // reports
    \\}
    \\
    \\fn check_dynamic(counter: &mut dyn Counts) {
    \\    assert!(counter.bump());
    \\    assert!(counter.grow()); // reports
    \\    assert!(counter.push()); // reports
    \\}
    \\
    \\fn main() {
    \\    let mut counter = Counter { count: Cell::new(1) };
    \\    check(&mut counter);
    \\    check_any(&counter);
    \\    check_some(&counter);
    \\    check_dynamic(&mut counter);
    \\}
;

const effects_go =
    \\package p
    \\
    \\import "sort"
    \\
    \\type Inner struct{ count int }
    \\
    \\type Reader struct {
    \\    filled int
    \\    inner  Inner
    \\    items  []int
    \\    seen   map[int]bool
    \\}
    \\
    \\var total int
    \\var names = map[string]int{}
    \\
    \\func assert(ok bool) {
    \\    if !ok {
    \\        panic("assertion")
    \\    }
    \\}
    \\
    \\func (r *Reader) Fill() bool {
    \\    r.filled++
    \\    return true
    \\}
    \\
    \\func (r *Reader) Ready() bool { return r.filled > 0 }
    \\
    \\func (r Reader) Copy() bool {
    \\    r.filled = 2
    \\    r.inner.count = 3
    \\    return r.filled > 1
    \\}
    \\
    \\func (r Reader) Store() bool {
    \\    r.items[0] = 2
    \\    return true
    \\}
    \\
    \\func bump() bool {
    \\    total++
    \\    return true
    \\}
    \\
    \\func mark(name string) bool {
    \\    names[name] = 1
    \\    return true
    \\}
    \\
    \\func grow(items *[]int) bool {
    \\    *items = append(*items, 1)
    \\    return true
    \\}
    \\
    \\func first(items []int) bool {
    \\    items[0] = 1
    \\    return true
    \\}
    \\
    \\func order(items []int) bool {
    \\    sort.Ints(items)
    \\    return items[0] > 0
    \\}
    \\
    \\func local(items []int) bool {
    \\    sum := 0
    \\    for _, item := range items {
    \\        sum += item
    \\    }
    \\    held := make([]int, 2)
    \\    held[0] = sum
    \\    reader := Reader{}
    \\    reader.Fill()
    \\    return sum > held[1]
    \\}
    \\
    \\func through(reader *Reader) bool { return reader.Fill() }
    \\
    \\func passes(reader Reader) bool { return reader.Fill() }
    \\
    \\func Run(reader *Reader, items []int) {
    \\    assert(reader.Fill()) // reports
    \\    assert(reader.Ready())
    \\    assert(reader.Copy())
    \\    assert(reader.Store()) // reports
    \\    assert(bump()) // reports
    \\    assert(mark("a")) // reports
    \\    assert(grow(&items)) // reports
    \\    assert(first(items)) // reports
    \\    assert(order(items)) // reports
    \\    assert(local(items))
    \\    assert(through(reader)) // reports
    \\    assert(passes(*reader))
    \\    assert(func() bool {
    \\        inner := Reader{}
    \\        return inner.Fill()
    \\    }())
    \\}
;

const effects_javascript =
    \\import assert from "node:assert";
    \\
    \\let total = 0;
    \\const items = [];
    \\
    \\class Reader {
    \\    #seen = 0;
    \\
    \\    constructor() {
    \\        this.filled = 0;
    \\    }
    \\
    \\    fill() {
    \\        this.filled += 1;
    \\        return true;
    \\    }
    \\
    \\    look() {
    \\        this.#seen += 1;
    \\        return true;
    \\    }
    \\
    \\    ready() {
    \\        return this.filled > this.#seen;
    \\    }
    \\}
    \\
    \\const bump = () => {
    \\    total += 1;
    \\    return true;
    \\};
    \\
    \\function pushOne() {
    \\    items.push(1);
    \\    return true;
    \\}
    \\
    \\function pure(value) {
    \\    let held = value;
    \\    held += 1;
    \\    value ??= 2;
    \\    return held > 0;
    \\}
    \\
    \\function local(values) {
    \\    const held = [];
    \\    for (const value of values) {
    \\        held.push(value);
    \\    }
    \\    const reader = new Reader();
    \\    reader.fill();
    \\    return held.sort().length > 0;
    \\}
    \\
    \\function grows(values) {
    \\    values.push(1);
    \\    return true;
    \\}
    \\
    \\function copies(values) {
    \\    const held = [...values];
    \\    held.push(1);
    \\    return true;
    \\}
    \\
    \\function through(values) {
    \\    return grows(values);
    \\}
    \\
    \\function closes() {
    \\    let count = 0;
    \\    const add = () => {
    \\        count += 1;
    \\    };
    \\    add();
    \\    return count > 0;
    \\}
    \\
    \\function removes(held) {
    \\    delete held.name;
    \\    return true;
    \\}
    \\
    \\function even(limit) {
    \\    return limit === 0 || odd(limit - 1);
    \\}
    \\
    \\function odd(limit) {
    \\    return limit !== 0 && even(limit - 1);
    \\}
    \\
    \\function down(values, limit) {
    \\    values.length = limit;
    \\    return limit === 0 || up(values, limit - 1);
    \\}
    \\
    \\function up(values, limit) {
    \\    return limit === 0 || down(values, limit - 1);
    \\}
    \\
    \\export function run(values, held) {
    \\    const reader = new Reader();
    \\    assert(reader.fill()); // reports
    \\    assert(reader.look()); // reports
    \\    assert(reader.ready());
    \\    assert(bump()); // reports
    \\    assert(pushOne()); // reports
    \\    assert(pure(1));
    \\    assert(local([1]));
    \\    assert(grows(values)); // reports
    \\    assert(copies(values));
    \\    assert(through(values)); // reports
    \\    assert(closes());
    \\    assert(removes(held)); // reports
    \\    assert(even(4));
    \\    assert(up(values, 3)); // reports
    \\}
;

const effects_odin =
    \\package p
    \\
    \\import "core:slice"
    \\
    \\Reader :: struct {
    \\    filled: int,
    \\    items:  []int,
    \\}
    \\
    \\total: int
    \\names: map[string]int
    \\queue: [dynamic]int
    \\
    \\fill :: proc(r: ^Reader) -> bool {
    \\    r.filled += 1
    \\    return true
    \\}
    \\
    \\ready :: proc(r: Reader) -> bool {
    \\    return r.filled > 0
    \\}
    \\
    \\copies :: proc(r: Reader) -> bool {
    \\    r := r
    \\    r.filled = 2
    \\    return r.filled > 1
    \\}
    \\
    \\stores :: proc(r: Reader) -> bool {
    \\    r.items[0] = 2
    \\    return true
    \\}
    \\
    \\bump :: proc() -> bool {
    \\    total += 1
    \\    return true
    \\}
    \\
    \\mark :: proc(name: string) -> bool {
    \\    names[name] = 1
    \\    return true
    \\}
    \\
    \\push_one :: proc() -> bool {
    \\    append(&queue, 1)
    \\    return true
    \\}
    \\
    \\orders :: proc(items: []int) -> bool {
    \\    slice.sort(items)
    \\    return true
    \\}
    \\
    \\local :: proc(items: []int) -> bool {
    \\    sum := 0
    \\    for item in items {
    \\        sum += item
    \\    }
    \\    reader: Reader
    \\    fill(&reader)
    \\    return sum > reader.filled
    \\}
    \\
    \\through :: proc(r: ^Reader) -> bool {
    \\    return fill(r)
    \\}
    \\
    \\even :: proc(limit: int) -> bool {
    \\    return limit == 0 || odd(limit - 1)
    \\}
    \\
    \\odd :: proc(limit: int) -> bool {
    \\    return limit != 0 && even(limit - 1)
    \\}
    \\
    \\down :: proc(r: ^Reader, limit: int) -> bool {
    \\    r.filled -= 1
    \\    return limit == 0 || up(r, limit - 1)
    \\}
    \\
    \\up :: proc(r: ^Reader, limit: int) -> bool {
    \\    return limit == 0 || down(r, limit - 1)
    \\}
    \\
    \\run :: proc(items: []int) {
    \\    r: Reader
    \\    assert(fill(&r)) // reports
    \\    assert(ready(r))
    \\    assert(copies(r))
    \\    assert(stores(r)) // reports
    \\    assert(bump()) // reports
    \\    assert(mark("a")) // reports
    \\    assert(push_one()) // reports
    \\    assert(orders(items)) // reports
    \\    assert(local(items))
    \\    assert(through(&r)) // reports
    \\    assert(even(4))
    \\    assert(up(&r, 3)) // reports
    \\}
;

const effects_python =
    \\total = 0
    \\items = []
    \\table = {}
    \\
    \\
    \\class Reader:
    \\    count = 0
    \\
    \\    def __init__(self):
    \\        self.filled = 0
    \\
    \\    def fill(self):
    \\        self.filled += 1
    \\        return True
    \\
    \\    def ready(self):
    \\        return self.filled > 0
    \\
    \\    @classmethod
    \\    def tally(cls):
    \\        cls.count += 1
    \\        return True
    \\
    \\    @staticmethod
    \\    def reads(value):
    \\        return value > 0
    \\
    \\
    \\def bump():
    \\    global total
    \\    total += 1
    \\    return True
    \\
    \\
    \\def starts():
    \\    global started
    \\    started = 1
    \\    return True
    \\
    \\
    \\def reads_a_global():
    \\    global table
    \\    return "a" in table
    \\
    \\
    \\def push_one():
    \\    items.append(1)
    \\    return True
    \\
    \\
    \\def mark(name):
    \\    table[name] = 1
    \\    return True
    \\
    \\
    \\def pure(value):
    \\    value = value + 1
    \\    value += 1
    \\    return value > 0
    \\
    \\
    \\def local(values):
    \\    held = []
    \\    for value in values:
    \\        held.append(value)
    \\    held.sort()
    \\    reader = Reader()
    \\    reader.fill()
    \\    return len(held) > 0
    \\
    \\
    \\def grows(values):
    \\    values.append(1)
    \\    return True
    \\
    \\
    \\def joins(values):
    \\    values += [1]
    \\    return True
    \\
    \\
    \\def copies(values):
    \\    values = list(values)
    \\    values.append(1)
    \\    return True
    \\
    \\
    \\def through(values):
    \\    return grows(values)
    \\
    \\
    \\def options(**kwargs):
    \\    kwargs["a"] = 1
    \\    return True
    \\
    \\
    \\def even(limit):
    \\    return limit == 0 or odd(limit - 1)
    \\
    \\
    \\def odd(limit):
    \\    return limit != 0 and even(limit - 1)
    \\
    \\
    \\def down(values, limit):
    \\    values.pop()
    \\    return limit == 0 or up(values, limit - 1)
    \\
    \\
    \\def up(values, limit):
    \\    return limit == 0 or down(values, limit - 1)
    \\
    \\
    \\def run(reader: Reader, values):
    \\    made = Reader()
    \\    assert made.fill()  # reports
    \\    assert made.ready()
    \\    assert reader.fill()  # reports
    \\    assert Reader().fill()  # reports
    \\    assert made.tally()  # reports
    \\    assert made.reads(1)
    \\    assert bump()  # reports
    \\    assert starts()  # reports
    \\    assert reads_a_global()
    \\    assert push_one()  # reports
    \\    assert mark("a")  # reports
    \\    assert pure(1)
    \\    assert local([1])
    \\    assert grows(values)  # reports
    \\    assert joins(values)  # reports
    \\    assert copies(values)
    \\    assert through(values)  # reports
    \\    assert options(a=1)
    \\    assert even(4)
    \\    assert up(values, 3)  # reports
;

const effects_typescript =
    \\import assert from "node:assert";
    \\
    \\interface Box {
    \\    count: number;
    \\    held?: Box;
    \\}
    \\
    \\class Store {
    \\    private boxes: Box[] = [];
    \\
    \\    add(box: Box): boolean {
    \\        this.boxes.push(box);
    \\        return true;
    \\    }
    \\
    \\    first(): Box | undefined {
    \\        return this.boxes[0];
    \\    }
    \\
    \\    has(count: number): boolean {
    \\        const held = this.boxes.map((box) => box.count);
    \\        held.sort();
    \\        return held.includes(count);
    \\    }
    \\}
    \\
    \\function raise(box: Box): boolean {
    \\    (box as Box).count = 2;
    \\    return true;
    \\}
    \\
    \\function deepens(box: Box): boolean {
    \\    box.held!.count += 1;
    \\    return true;
    \\}
    \\
    \\function unpacks({ held }: Box): boolean {
    \\    held!.count = 3;
    \\    return true;
    \\}
    \\
    \\function reads({ count }: Box): boolean {
    \\    count += 1;
    \\    return count > 0;
    \\}
    \\
    \\function rests(...boxes: Box[]): boolean {
    \\    boxes.pop();
    \\    return true;
    \\}
    \\
    \\function copies(box: Box): boolean {
    \\    const held = { ...box };
    \\    held.count = 2;
    \\    return held.count > box.count;
    \\}
    \\
    \\export function run(store: Store, box: Box): void {
    \\    assert(store.add(box)); // reports
    \\    assert(store.has(1));
    \\    assert(raise(box)); // reports
    \\    assert(deepens(box)); // reports
    \\    assert(unpacks(box)); // reports
    \\    assert(reads(box));
    \\    assert(rests(box));
    \\    assert(copies(box));
    \\}
;

const elements_javascript =
    \\import assert from "node:assert";
    \\
    \\function finds(rows) {
    \\    const row = rows.find((held) => held.id === 1);
    \\    row.seen = true;
    \\    return true;
    \\}
    \\
    \\function reads_a_map(table) {
    \\    table.get("a").seen = true;
    \\    return true;
    \\}
    \\
    \\function builds_rows(rows) {
    \\    const held = rows.map((row) => ({ id: row.id }));
    \\    held[0].id = 2;
    \\    return held.length > 0;
    \\}
    \\
    \\function filters(rows) {
    \\    const held = rows.filter((row) => row.id > 0);
    \\    held[0].id = 2;
    \\    return held.length > 0;
    \\}
    \\
    \\function loops(rows) {
    \\    for (const row of rows) {
    \\        row.seen = true;
    \\    }
    \\    return true;
    \\}
    \\
    \\function each(rows) {
    \\    rows.forEach((row) => {
    \\        row.seen = true;
    \\    });
    \\    return true;
    \\}
    \\
    \\function counts(rows) {
    \\    let count = 0;
    \\    rows.forEach((row) => {
    \\        count += row.id;
    \\    });
    \\    return count > 0;
    \\}
    \\
    \\function unpacks([first]) {
    \\    first.seen = true;
    \\    return true;
    \\}
    \\
    \\function swaps(rows) {
    \\    [rows[0], rows[1]] = [rows[1], rows[0]];
    \\    return true;
    \\}
    \\
    \\function rests(...rows) {
    \\    rows.push(1);
    \\    return true;
    \\}
    \\
    \\function defaults(held = {}) {
    \\    held.seen = true;
    \\    return true;
    \\}
    \\
    \\function makes() {
    \\    return class {
    \\        fill() {
    \\            this.filled = 1;
    \\            return true;
    \\        }
    \\    };
    \\}
    \\
    \\export function run(rows, table) {
    \\    assert(finds(rows)); // reports
    \\    assert(reads_a_map(table)); // reports
    \\    assert(builds_rows(rows));
    \\    assert(filters(rows)); // reports
    \\    assert(loops(rows)); // reports
    \\    assert(each(rows)); // reports
    \\    assert(counts(rows));
    \\    assert(unpacks(rows)); // reports
    \\    assert(swaps(rows)); // reports
    \\    assert(rests(1, 2));
    \\    assert(defaults(table)); // reports
    \\    assert(makes() !== undefined);
    \\}
;

const elements_python =
    \\from collections import deque
    \\
    \\
    \\def reads_a_table(table):
    \\    table.get("a").append(1)
    \\    return True
    \\
    \\
    \\def keeps_a_default(table):
    \\    table.setdefault("a", []).append(1)
    \\    return True
    \\
    \\
    \\def unpacks(pair):
    \\    first, _ = pair
    \\    first.append(1)
    \\    return True
    \\
    \\
    \\def swaps(items):
    \\    items[0], items[1] = items[1], items[0]
    \\    return True
    \\
    \\
    \\def slices(items):
    \\    items[1:] = []
    \\    return True
    \\
    \\
    \\def copies_a_slice(items):
    \\    held = items[1:]
    \\    held.append(1)
    \\    return True
    \\
    \\
    \\def writes_into_a_copy(rows):
    \\    held = rows[:]
    \\    held[0]["a"] = 1
    \\    return True
    \\
    \\
    \\def walrus(items):
    \\    if (held := items) is not None:
    \\        held.append(1)
    \\    return True
    \\
    \\
    \\def with_file(path, handler):
    \\    with open(path) as held:
    \\        handler.lines = held.name
    \\    return True
    \\
    \\
    \\def generates(items):
    \\    return any(items.append(item) for item in range(3))
    \\
    \\
    \\def queues():
    \\    held = deque([1, 2])
    \\    held.popleft()
    \\    return len(held) == 1
    \\
    \\
    \\def grows_in_place(items):
    \\    items += [1]
    \\    return True
    \\
    \\
    \\def merges(table):
    \\    table |= {"a": 1}
    \\    return True
    \\
    \\
    \\def grows_a_tuple(items):
    \\    items += (1,)
    \\    return True
    \\
    \\
    \\def rests(*items):
    \\    held = list(items)
    \\    held.append(1)
    \\    return True
    \\
    \\
    \\def run(table, pair, items, rows, handler):
    \\    assert reads_a_table(table)  # reports
    \\    assert keeps_a_default(table)  # reports
    \\    assert unpacks(pair)  # reports
    \\    assert swaps(items)  # reports
    \\    assert slices(items)  # reports
    \\    assert copies_a_slice(items)
    \\    assert writes_into_a_copy(rows)  # reports
    \\    assert walrus(items)  # reports
    \\    assert with_file("a", handler)  # reports
    \\    assert queues()
    \\    assert grows_in_place(items)  # reports
    \\    assert merges(table)  # reports
    \\    assert grows_a_tuple(items)
    \\    assert rests(items)
;

const expectations_go =
    \\package p
    \\
    \\import (
    \\    "testing"
    \\
    \\    "github.com/stretchr/testify/assert"
    \\    "github.com/stretchr/testify/require"
    \\)
    \\
    \\type Reader struct{ filled int }
    \\
    \\func (r *Reader) Fill() bool {
    \\    r.filled++
    \\    return true
    \\}
    \\
    \\func (r *Reader) Pop() int {
    \\    r.filled--
    \\    return r.filled
    \\}
    \\
    \\func (r *Reader) Scan() int { return r.filled + 1 }
    \\
    \\func check(t *testing.T, reader *Reader) {
    \\    require.Equal(t, 1, reader.Scan())
    \\    require.Equal(t, 1, reader.Pop()) // reports
    \\    require.True(t, reader.Fill())
    \\    assert.True(t, reader.Fill())
    \\
    \\    held := require.New(t)
    \\    held.True(reader.Fill())
    \\    held.Equal(1, reader.Pop()) // reports
    \\}
;

const expectations_javascript =
    \\class Reader {
    \\    filled = 0;
    \\
    \\    next() {
    \\        return this.filled + 1;
    \\    }
    \\
    \\    pop() {
    \\        this.filled -= 1;
    \\        return this.filled;
    \\    }
    \\
    \\    advance() {
    \\        this.filled += 1;
    \\        return true;
    \\    }
    \\}
    \\
    \\test("reader", () => {
    \\    const reader = new Reader();
    \\    expect(reader.next()).toBe(1);
    \\    expect(reader.pop()).toBe(0); // reports
    \\    expect(reader.advance()).toBe(true);
    \\    assert(reader.next() === 1);
    \\    assert(reader.pop() === 0); // reports
    \\    assert(reader.advance()); // reports
    \\});
;

const expectations_odin =
    \\package p
    \\
    \\import "core:testing"
    \\
    \\Reader :: struct {
    \\    filled: int,
    \\}
    \\
    \\fill :: proc(reader: ^Reader) -> bool {
    \\    reader.filled += 1
    \\    return true
    \\}
    \\
    \\pop :: proc(reader: ^Reader) -> int {
    \\    reader.filled -= 1
    \\    return reader.filled
    \\}
    \\
    \\reserve :: proc(reader: ^Reader) -> int {
    \\    return reader.filled + 1
    \\}
    \\
    \\check :: proc(t: ^testing.T, reader: ^Reader) {
    \\    testing.expect(t, reserve(reader) == 1)
    \\    testing.expect(t, pop(reader) == 1) // reports
    \\    testing.expect(t, fill(reader))
    \\}
;

const expectations_python =
    \\import unittest
    \\
    \\
    \\class Reader:
    \\    def __init__(self):
    \\        self.filled = 0
    \\
    \\    def pop(self):
    \\        self.filled -= 1
    \\        return self.filled
    \\
    \\    def next(self):
    \\        return self.filled + 1
    \\
    \\    def fill(self):
    \\        self.filled += 1
    \\        return True
    \\
    \\
    \\class ReaderTest(unittest.TestCase):
    \\    def test_reader(self):
    \\        reader = Reader()
    \\        self.assertEqual(reader.next(), 1)
    \\        self.assertEqual(reader.pop(), 1)  # reports
    \\        self.assertTrue(reader.fill())
    \\        assert reader.next() == 1
    \\        assert reader.pop() == 1  # reports
    \\        assert reader.fill()  # reports
;

const getters_typescript =
    \\type Item = { count: number; list: number[] };
    \\
    \\class Store {
    \\    readonly items: Item[] = [{ count: 0, list: [] }];
    \\
    \\    get copied(): Item[] {
    \\        return this.items.map((item) => ({ ...item }));
    \\    }
    \\
    \\    get first(): Item {
    \\        return this.items[0];
    \\    }
    \\
    \\    get fresh(): Item {
    \\        return { count: 0, list: [] };
    \\    }
    \\
    \\    grows() {
    \\        this.fresh.list.push(1);
    \\        this.fresh.count = 1;
    \\        return this.first.count === 0;
    \\    }
    \\
    \\    marks() {
    \\        this.first.count = 1;
    \\        return true;
    \\    }
    \\
    \\    pushes() {
    \\        this.first.list.push(1);
    \\        return true;
    \\    }
    \\
    \\    static marked(store: Store) {
    \\        store.first.count = 1;
    \\        return true;
    \\    }
    \\}
    \\
    \\function test(store: Store) {
    \\    assert(store.grows());
    \\    assert(store.marks()); // reports
    \\    assert(store.pushes()); // reports
    \\    assert(Store.marked(store)); // reports
    \\}
;

const links_go =
    \\package p
    \\
    \\import "container/list"
    \\
    \\type Node struct {
    \\    next  *Node
    \\    value int
    \\}
    \\
    \\type Outer struct {
    \\    Node
    \\    held *Node
    \\}
    \\
    \\var queue = list.New()
    \\
    \\func assert(ok bool) {
    \\    if !ok {
    \\        panic("assertion")
    \\    }
    \\}
    \\
    \\func (n *Node) set(value int) bool {
    \\    n.value = value
    \\    return true
    \\}
    \\
    \\func pushOne() bool {
    \\    queue.PushBack(1)
    \\    return true
    \\}
    \\
    \\func closes(count int) bool {
    \\    add := func() { count++ }
    \\    add()
    \\    return count > 0
    \\}
    \\
    \\func deferred(node *Node) bool {
    \\    defer node.set(1)
    \\    return node != nil
    \\}
    \\
    \\func walks(node *Node) bool {
    \\    for node != nil {
    \\        node = node.next
    \\    }
    \\    return true
    \\}
    \\
    \\func relinks(node *Node) bool {
    \\    last := node.next
    \\    last.value = 1
    \\    return true
    \\}
    \\
    \\func even(limit int) bool { return limit == 0 || odd(limit-1) }
    \\
    \\func odd(limit int) bool { return limit != 0 && even(limit-1) }
    \\
    \\func down(node *Node, limit int) bool {
    \\    node.value--
    \\    return limit == 0 || up(node, limit-1)
    \\}
    \\
    \\func up(node *Node, limit int) bool { return limit == 0 || down(node, limit-1) }
    \\
    \\func Run(node *Node, outer *Outer) {
    \\    assert(pushOne()) // reports
    \\    assert(closes(1))
    \\    assert(deferred(node)) // reports
    \\    assert(walks(node))
    \\    assert(relinks(node)) // reports
    \\    assert(even(4))
    \\    assert(up(node, 3)) // reports
    \\    assert(outer.held.set(1)) // reports
    \\}
;

const links_odin =
    \\package p
    \\
    \\import "core:sync"
    \\
    \\Child :: struct {
    \\    count: int,
    \\}
    \\
    \\Node :: struct {
    \\    using child: Child,
    \\    next: ^Node,
    \\    kids: [dynamic]^Child,
    \\    held: Child,
    \\    value: int,
    \\}
    \\
    \\lock: sync.Mutex
    \\queue: [dynamic]int
    \\
    \\set :: proc(node: ^Node, value: int) -> bool {
    \\    node.value = value
    \\    return true
    \\}
    \\
    \\using_field :: proc(node: ^Node) -> bool {
    \\    node.count = 1
    \\    return true
    \\}
    \\
    \\relinks :: proc(node: ^Node) -> bool {
    \\    last := node.next
    \\    last.value = 1
    \\    return true
    \\}
    \\
    \\copies_a_field :: proc(node: ^Node) -> bool {
    \\    held := node.held
    \\    held.count = 1
    \\    return held.count > 0
    \\}
    \\
    \\loops :: proc(node: ^Node) -> bool {
    \\    for kid in node.kids {
    \\        kid.count = 1
    \\    }
    \\    return true
    \\}
    \\
    \\through_a_copy :: proc(node: ^Node) -> bool {
    \\    held := node^
    \\    held.value = 1
    \\    return set(&held, 2)
    \\}
    \\
    \\locks :: proc() -> bool {
    \\    sync.lock(&lock)
    \\    defer sync.unlock(&lock)
    \\    return true
    \\}
    \\
    \\deferred :: proc(node: ^Node) -> bool {
    \\    defer set(node, 3)
    \\    return true
    \\}
    \\
    \\runs_a_literal :: proc(node: ^Node) -> bool {
    \\    bump := proc(node: ^Node) {
    \\        node.value += 1
    \\    }
    \\    bump(node)
    \\    return true
    \\}
    \\
    \\pops :: proc() -> bool {
    \\    return pop(&queue) == 1
    \\}
    \\
    \\own_queue :: proc() -> bool {
    \\    held: [dynamic]int
    \\    append(&held, 1)
    \\    return pop(&held) == 1
    \\}
    \\
    \\run :: proc(node: ^Node) {
    \\    held := Node{}
    \\    assert(set(node, 1)) // reports
    \\    assert(using_field(node)) // reports
    \\    assert(relinks(node)) // reports
    \\    assert(copies_a_field(node))
    \\    assert(loops(node)) // reports
    \\    assert(through_a_copy(node))
    \\    assert(locks()) // reports
    \\    assert(deferred(node)) // reports
    \\    assert(runs_a_literal(node)) // reports
    \\    assert(pops()) // reports
    \\    assert(own_queue())
    \\    assert(set(&held, 1)) // reports
    \\}
;

const listed_names_python =
    \\import copy
    \\
    \\defaults = []
    \\
    \\
    \\class Money:
    \\    def add(self, other):
    \\        made = copy.copy(self)
    \\        made.parts = [*self.parts, other]
    \\        made.parts.append(other)
    \\        return made
    \\
    \\    def append(self, value, into=defaults):
    \\        into.append(value)
    \\        return True
    \\
    \\    def clear(self):
    \\        held = {}
    \\        held["parts"] = self.parts
    \\        held["parts"].append(1)
    \\        return True
    \\
    \\    def extend(self, values):
    \\        held = {"parts": []}
    \\        for value in values:
    \\            held["parts"].append(value)
    \\        held["parts"].sort()
    \\        return len(held["parts"]) == 1
    \\
    \\    def insert(self, values):
    \\        [self.parts.append(value) for value in values]
    \\        return True
    \\
    \\    def pop(self, nodes):
    \\        found = []
    \\        for node in nodes:
    \\            found.append(node)
    \\        for node in found:
    \\            node.count = 1
    \\        return True
    \\
    \\    def remove(self, value, into=None):
    \\        into = into or []
    \\        into.append(value)
    \\        return len(into) == 1
    \\
    \\    def update(self, nodes):
    \\        found = {}
    \\        for node in nodes:
    \\            found[node.name] = node
    \\        for node in found.values():
    \\            node.count = 1
    \\        return True
    \\
    \\
    \\def test(money: Money, nodes):
    \\    assert money.add(1)
    \\    assert money.append(1)  # reports
    \\    assert money.clear()  # reports
    \\    assert money.extend(nodes)
    \\    assert money.insert(nodes)  # reports
    \\    assert money.pop(nodes)  # reports
    \\    assert money.remove(1)
    \\    assert money.update(nodes)  # reports
;

const listed_names_rust =
    \\use std::cell::Cell;
    \\use std::sync::atomic::{AtomicU32, Ordering};
    \\
    \\static TOTAL: AtomicU32 = AtomicU32::new(0);
    \\
    \\struct Parser<'a> {
    \\    text: &'a str,
    \\    at: usize,
    \\    seen: Cell<u32>,
    \\}
    \\
    \\impl<'a> Parser<'a> {
    \\    fn next(&mut self) -> Option<u8> {
    \\        let byte = self.text.as_bytes().get(self.at).copied();
    \\        self.at += 1;
    \\        byte
    \\    }
    \\
    \\    fn read(&self) -> usize {
    \\        self.text.len()
    \\    }
    \\
    \\    fn swap(&self, value: u32) -> u32 {
    \\        self.seen.replace(value)
    \\    }
    \\
    \\    fn insert(self, text: &'a str) -> Self {
    \\        Parser { text, ..self }
    \\    }
    \\}
    \\
    \\fn fill(into: &mut Vec<u8>, text: &str) {
    \\    into.extend_from_slice(text.as_bytes());
    \\}
    \\
    \\fn read(text: &str) -> usize {
    \\    let mut buffer = Vec::new();
    \\    fill(&mut buffer, text);
    \\    buffer.len()
    \\}
    \\
    \\fn insert(into: &mut Vec<u8>, byte: u8) -> usize {
    \\    into.push(byte);
    \\    into.len()
    \\}
    \\
    \\fn update(count: u32) -> u32 {
    \\    TOTAL.fetch_add(count, Ordering::Relaxed)
    \\}
    \\
    \\fn check(parser: &mut Parser, items: &mut Vec<u8>) {
    \\    assert!(read("a") == 1);
    \\    assert!(parser.read() == 1);
    \\    assert!(insert(&mut Vec::new(), 1) == 1);
    \\    assert!(parser.next().is_some()); // reports
    \\    assert!(parser.swap(2) == 1); // reports
    \\    assert!(insert(items, 1) == 1); // reports
    \\    assert!(update(1) == 1); // reports
    \\}
    \\
    \\fn consumes(parser: Parser) {
    \\    assert!(parser.insert("b").text == "b"); // reports
    \\}
;

const listed_names_typescript =
    \\type Item = { child: Item; count: number; list: number[] };
    \\
    \\class Bag {
    \\    list: number[] = [];
    \\
    \\    add(value: number) {
    \\        const held = this.list.slice();
    \\        held.push(value);
    \\        return held.length > 0;
    \\    }
    \\
    \\    append({ child }: { child: Item }) {
    \\        child.count = 1;
    \\        return true;
    \\    }
    \\
    \\    clear(items: Item[]) {
    \\        const found: Record<string, Item> = {};
    \\        for (const item of items) found[item.count] = item;
    \\        for (const item of Object.values(found)) item.count = 1;
    \\        return true;
    \\    }
    \\
    \\    push(value: number) {
    \\        const held = { list: [] as number[], total: 0 };
    \\        for (const item of this.list) held.list.push(item + value);
    \\        held.list.sort();
    \\        held.total = held.list.length;
    \\        return held.total > 0;
    \\    }
    \\
    \\    remove(item: Item) {
    \\        const held = { child: { list: [] as number[] } };
    \\        held.child.list = [];
    \\        held.child = item;
    \\        held.child.list.push(1);
    \\        return true;
    \\    }
    \\
    \\    set(item: Item) {
    \\        const held = { child: item };
    \\        held.child = structuredClone(item);
    \\        held.child.list.push(1);
    \\        return true;
    \\    }
    \\
    \\    shift(item: Item) {
    \\        const held = [];
    \\        held.push(item);
    \\        held[0].count = 1;
    \\        return true;
    \\    }
    \\}
    \\
    \\function test(bag: Bag, item: Item) {
    \\    assert(bag.add(1));
    \\    assert(bag.append({ child: item })); // reports
    \\    assert(bag.clear([item])); // reports
    \\    assert(bag.push(1));
    \\    assert(bag.remove(item)); // reports
    \\    assert(bag.set(item));
    \\    assert(bag.shift(item)); // reports
    \\}
;

const literals_go =
    \\package literals
    \\
    \\import (
    \\    "slices"
    \\    "sort"
    \\)
    \\
    \\type Thing struct {
    \\    count int
    \\    items []int
    \\    next  *Thing
    \\}
    \\
    \\func assert(ok bool) {
    \\    if !ok {
    \\        panic("not ok")
    \\    }
    \\}
    \\
    \\func setFirst(thing *Thing) {
    \\    thing.items[0] = 1
    \\}
    \\
    \\func (t Thing) Cloned() bool {
    \\    made := t
    \\    made.items = slices.Clone(t.items)
    \\    setFirst(&made)
    \\
    \\    return made.items[0] == 1
    \\}
    \\
    \\func (t Thing) Clear() bool {
    \\    held := t
    \\    setFirst(&held)
    \\
    \\    return true
    \\}
    \\
    \\func (t Thing) Insert() bool {
    \\    for node := t.next; node != nil; node = node.next {
    \\        node.count = 1
    \\    }
    \\
    \\    return true
    \\}
    \\
    \\func (t Thing) Pop() bool {
    \\    held := []*Thing{t.next}
    \\    held[0].count = 1
    \\
    \\    return true
    \\}
    \\
    \\func (t Thing) Push() bool {
    \\    held := &Thing{items: t.items}
    \\    sort.Ints(held.items)
    \\
    \\    return true
    \\}
    \\
    \\func (t Thing) Remove() bool {
    \\    held := map[string]*Thing{"next": {count: 1}}
    \\    held["next"].count = 2
    \\
    \\    return held["next"].count == 2
    \\}
    \\
    \\func (t Thing) Reset() bool {
    \\    held := &t
    \\    held.count = 0
    \\    held.next = nil
    \\
    \\    return true
    \\}
    \\
    \\func (t Thing) Set() bool {
    \\    node := &Thing{}
    \\
    \\    for range 2 {
    \\        node.count = 1
    \\        node = t.next
    \\    }
    \\
    \\    return true
    \\}
    \\
    \\func (t Thing) Write() bool {
    \\    held := &t
    \\    held.items[0] = 1
    \\
    \\    return true
    \\}
    \\
    \\func test(thing Thing) {
    \\    assert(thing.Cloned())
    \\    assert(thing.Clear()) // reports
    \\    assert(thing.Insert()) // reports
    \\    assert(thing.Pop()) // reports
    \\    assert(thing.Push()) // reports
    \\    assert(thing.Remove())
    \\    assert(thing.Reset())
    \\    assert(thing.Set()) // reports
    \\    assert(thing.Write()) // reports
    \\}
;

const literals_odin =
    \\package literals
    \\
    \\import "core:slice"
    \\
    \\Thing :: struct {
    \\    count: int,
    \\    items: []int,
    \\    next: ^Thing,
    \\}
    \\
    \\set_first :: proc(thing: ^Thing) {
    \\    thing.items[0] = 1
    \\}
    \\
    \\cloned :: proc(thing: Thing) -> bool {
    \\    made := thing
    \\    made.items = slice.clone(thing.items)
    \\    set_first(&made)
    \\    return made.items[0] == 1
    \\}
    \\
    \\clear_first :: proc(thing: Thing) -> bool {
    \\    held := thing
    \\    set_first(&held)
    \\    return true
    \\}
    \\
    \\insert :: proc(thing: Thing) -> bool {
    \\    for node := thing.next; node != nil; node = node.next {
    \\        node.count = 1
    \\    }
    \\    return true
    \\}
    \\
    \\pop :: proc(thing: Thing) -> bool {
    \\    held := [1]^Thing{thing.next}
    \\    held[0].count = 1
    \\    return true
    \\}
    \\
    \\push :: proc(thing: Thing) -> bool {
    \\    held := &Thing{items = thing.items}
    \\    slice.sort(held.items)
    \\    return true
    \\}
    \\
    \\remove :: proc(thing: Thing) -> bool {
    \\    held := [1]^Thing{new(Thing)}
    \\    held[0].count = 2
    \\    return held[0].count == 2
    \\}
    \\
    \\reset :: proc(thing: Thing) -> bool {
    \\    thing := thing
    \\    held := &thing
    \\    held.count = 0
    \\    held.next = nil
    \\    return true
    \\}
    \\
    \\reversed :: proc(thing: Thing) -> bool {
    \\    held := slice.clone(thing.items)
    \\    slice.reverse(held)
    \\    return len(held) == len(thing.items)
    \\}
    \\
    \\write :: proc(thing: Thing) -> bool {
    \\    thing := thing
    \\    held := &thing
    \\    held.items[0] = 1
    \\    return true
    \\}
    \\
    \\test :: proc(thing: Thing) {
    \\    assert(cloned(thing))
    \\    assert(clear_first(thing)) // reports
    \\    assert(insert(thing)) // reports
    \\    assert(pop(thing)) // reports
    \\    assert(push(thing)) // reports
    \\    assert(remove(thing))
    \\    assert(reset(thing))
    \\    assert(reversed(thing))
    \\    assert(write(thing)) // reports
    \\}
;

const loops_javascript =
    \\class List {
    \\    constructor() {
    \\        this.head = { count: 1, next: null };
    \\        this.items = [1];
    \\    }
    \\
    \\    add() {
    \\        let node = { count: 1, next: this.head };
    \\        while (node) {
    \\            node.count = 2;
    \\            node = node.next;
    \\        }
    \\        return true;
    \\    }
    \\
    \\    clear() {
    \\        let held = { count: 1 };
    \\        this.items.concat(2).forEach(() => {
    \\            held.count = 2;
    \\            held = this.head;
    \\        });
    \\        return true;
    \\    }
    \\
    \\    delete() {
    \\        let held;
    \\        for (const item of this.items) {
    \\            held = [];
    \\            held.push(item);
    \\            held = this.items;
    \\        }
    \\        return true;
    \\    }
    \\
    \\    fill() {
    \\        const held = [];
    \\        this.items.forEach((item) => {
    \\            held.push(item);
    \\        });
    \\        return held.length === this.items.length;
    \\    }
    \\
    \\    pop() {
    \\        for (let node = this.head; node; node = node.next) {
    \\            node.count = 2;
    \\        }
    \\        return true;
    \\    }
    \\
    \\    push() {
    \\        let held = { count: 1 };
    \\        for (let index = 0; index < 2; index++) {
    \\            held.count = 2;
    \\            held = this.head;
    \\        }
    \\        return true;
    \\    }
    \\
    \\    splice() {
    \\        const held = {};
    \\        for (const item of [1, 2]) {
    \\            if (held.last) held.last.count = item;
    \\            held.last = this.head;
    \\        }
    \\        return true;
    \\    }
    \\
    \\    unshift() {
    \\        let held = [];
    \\        for (const item of this.items) {
    \\            held.push(item);
    \\            held = held.slice();
    \\        }
    \\        return held.length === this.items.length;
    \\    }
    \\}
    \\
    \\function test() {
    \\    const list = new List();
    \\    assert(list.add()); // reports
    \\    assert(list.clear()); // reports
    \\    assert(list.delete());
    \\    assert(list.fill());
    \\    assert(list.pop()); // reports
    \\    assert(list.push()); // reports
    \\    assert(list.splice()); // reports
    \\    assert(list.unshift());
    \\}
;

const loops_python =
    \\class Node:
    \\    def __init__(self, following=None):
    \\        self.count = 1
    \\        self.following = following
    \\
    \\
    \\class Nodes:
    \\    def __init__(self):
    \\        self.head = Node()
    \\        self.items = [1, 2]
    \\
    \\    def add(self):
    \\        node = Node(self.head)
    \\        node.following = self.head
    \\        while node:
    \\            node.count = 2
    \\            node = node.following
    \\        return True
    \\
    \\    def append(self):
    \\        held = Node()
    \\        for _ in self.items:
    \\            held.count = 2
    \\            held = self.head
    \\        return True
    \\
    \\    def clear(self):
    \\        held = [self.head]
    \\
    \\        def bump():
    \\            held[0].count = 2
    \\
    \\        bump()
    \\        return True
    \\
    \\    def discard(self):
    \\        held = []
    \\
    \\        def bump():
    \\            held.append(1)
    \\
    \\        bump()
    \\        return len(held) == 1
    \\
    \\    def extend(self):
    \\        held = self.items
    \\        held += [1]
    \\        return True
    \\
    \\    def insert(self, value):
    \\        held = []
    \\        for item in self.items:
    \\            held.append(item)
    \\            held = list(held)
    \\        return value not in held
    \\
    \\    def pop(self):
    \\        held = []
    \\
    \\        def bump():
    \\            held.append(1)
    \\
    \\        held = self.items
    \\        bump()
    \\        return True
    \\
    \\    def remove(self):
    \\        held = None
    \\        for item in self.items:
    \\            held = []
    \\            held.append(item)
    \\            held = self.items
    \\        return held == self.items
    \\
    \\    def update(self, value):
    \\        held = Node()
    \\        if value:
    \\            held.items = self.items
    \\        else:
    \\            held.items = []
    \\        held.items.append(1)
    \\        return True
    \\
    \\
    \\def test():
    \\    nodes = Nodes()
    \\    assert nodes.add()  # reports
    \\    assert nodes.append()  # reports
    \\    assert nodes.clear()  # reports
    \\    assert nodes.discard()
    \\    assert nodes.extend()  # reports
    \\    assert nodes.insert(3)
    \\    assert nodes.pop()  # reports
    \\    assert nodes.remove()
    \\    assert nodes.update(1)  # reports
;

const members_go =
    \\package p
    \\
    \\type Inner struct{ count int }
    \\
    \\type Node struct {
    \\    next   *Node
    \\    inner  Inner
    \\    items  []int
    \\    nodes  []*Node
    \\    inners []Inner
    \\    value  int
    \\}
    \\
    \\func assert(ok bool) {
    \\    if !ok {
    \\        panic("assertion")
    \\    }
    \\}
    \\
    \\func pointerField(node *Node) bool {
    \\    last := node.next
    \\    last.value = 1
    \\    return true
    \\}
    \\
    \\func pointerPath(node *Node) bool {
    \\    last := node.next.next
    \\    last.value = 1
    \\    return true
    \\}
    \\
    \\func pointerElement(node *Node) bool {
    \\    last := node.nodes[0]
    \\    last.value = 1
    \\    return true
    \\}
    \\
    \\func pointerRange(node *Node) bool {
    \\    for _, held := range node.nodes {
    \\        held.value = 1
    \\    }
    \\    return true
    \\}
    \\
    \\func sliceField(node *Node) bool {
    \\    held := node.items
    \\    held[0] = 1
    \\    return true
    \\}
    \\
    \\func sliceElement(rows [][]int) bool {
    \\    row := rows[0]
    \\    row[0] = 1
    \\    return true
    \\}
    \\
    \\func structField(node *Node) bool {
    \\    held := node.inner
    \\    held.count = 1
    \\    return held.count > 0
    \\}
    \\
    \\func structElement(node *Node) bool {
    \\    held := node.inners[0]
    \\    held.count = 1
    \\    return held.count > 0
    \\}
    \\
    \\func structRange(node *Node) bool {
    \\    for _, held := range node.inners {
    \\        held.count = 1
    \\    }
    \\    return true
    \\}
    \\
    \\func ownPointer() bool {
    \\    node := &Node{next: &Node{}}
    \\    last := node.next
    \\    last.value = 1
    \\    return true
    \\}
    \\
    \\func Run(node *Node, rows [][]int) {
    \\    assert(pointerField(node)) // reports
    \\    assert(pointerPath(node)) // reports
    \\    assert(pointerElement(node)) // reports
    \\    assert(pointerRange(node)) // reports
    \\    assert(sliceField(node)) // reports
    \\    assert(sliceElement(rows)) // reports
    \\    assert(structField(node))
    \\    assert(structElement(node))
    \\    assert(structRange(node))
    \\    assert(ownPointer())
    \\}
;

const members_odin =
    \\package p
    \\
    \\Inner :: struct {
    \\    count: int,
    \\}
    \\
    \\Node :: struct {
    \\    next: ^Node,
    \\    inner: Inner,
    \\    items: []int,
    \\    nodes: [dynamic]^Node,
    \\    inners: []Inner,
    \\    value: int,
    \\}
    \\
    \\pointer_field :: proc(node: ^Node) -> bool {
    \\    last := node.next
    \\    last.value = 1
    \\    return true
    \\}
    \\
    \\pointer_path :: proc(node: ^Node) -> bool {
    \\    last := node.next.next
    \\    last.value = 1
    \\    return true
    \\}
    \\
    \\pointer_element :: proc(node: ^Node) -> bool {
    \\    last := node.nodes[0]
    \\    last.value = 1
    \\    return true
    \\}
    \\
    \\pointer_loop :: proc(node: ^Node) -> bool {
    \\    for held in node.nodes {
    \\        held.value = 1
    \\    }
    \\    return true
    \\}
    \\
    \\slice_field :: proc(node: ^Node) -> bool {
    \\    held := node.items
    \\    held[0] = 1
    \\    return true
    \\}
    \\
    \\slice_element :: proc(rows: [][]int) -> bool {
    \\    row := rows[0]
    \\    row[0] = 1
    \\    return true
    \\}
    \\
    \\struct_loop :: proc(node: ^Node) -> bool {
    \\    for &held in node.inners {
    \\        held.count = 1
    \\    }
    \\    return true
    \\}
    \\
    \\struct_field :: proc(node: ^Node) -> bool {
    \\    held := node.inner
    \\    held.count = 1
    \\    return held.count > 0
    \\}
    \\
    \\struct_element :: proc(node: ^Node) -> bool {
    \\    held := node.inners[0]
    \\    held.count = 1
    \\    return held.count > 0
    \\}
    \\
    \\own_pointer :: proc() -> bool {
    \\    node: Node
    \\    node.next = new(Node)
    \\    last := node.next
    \\    last.value = 1
    \\    return true
    \\}
    \\
    \\run :: proc(node: ^Node, rows: [][]int) {
    \\    assert(pointer_field(node)) // reports
    \\    assert(pointer_path(node)) // reports
    \\    assert(pointer_element(node)) // reports
    \\    assert(pointer_loop(node)) // reports
    \\    assert(slice_field(node)) // reports
    \\    assert(slice_element(rows)) // reports
    \\    assert(struct_loop(node)) // reports
    \\    assert(struct_field(node))
    \\    assert(struct_element(node))
    \\    assert(own_pointer())
    \\}
;

const modules_rust =
    \\pub struct Builder {
    \\    names: Vec<u32>,
    \\}
    \\
    \\impl Builder {
    \\    pub fn new() -> Builder {
    \\        Builder { names: Vec::new() }
    \\    }
    \\
    \\    pub fn add(&mut self) -> bool {
    \\        self.names.push(1);
    \\        true
    \\    }
    \\
    \\    pub fn count(&self) -> usize {
    \\        self.names.len()
    \\    }
    \\}
    \\
    \\struct Work(u32);
    \\
    \\impl Work {
    \\    fn add(&self) -> bool {
    \\        self.0 > 1
    \\    }
    \\
    \\    fn count(&mut self) -> usize {
    \\        self.0 += 1;
    \\        1
    \\    }
    \\}
    \\
    \\mod starred {
    \\    use super::*;
    \\
    \\    fn check(builder: &mut Builder, work: &mut Work) {
    \\        assert!(builder.add()); // reports
    \\        assert!(builder.count() == 1);
    \\        assert!(work.add());
    \\        assert!(work.count() == 1); // reports
    \\    }
    \\}
    \\
    \\mod named {
    \\    use super::{Builder, Work as Held};
    \\
    \\    fn check(builder: &mut Builder, work: &mut Held) {
    \\        assert!(builder.add()); // reports
    \\        assert!(builder.count() == 1);
    \\        assert!(work.add());
    \\        assert!(work.count() == 1); // reports
    \\    }
    \\
    \\    fn made() {
    \\        let mut builder = Builder::new();
    \\        assert!(builder.add()); // reports
    \\        let mut other = crate::Builder::new();
    \\        assert!(other.add()); // reports
    \\        assert!(other.count() == 1);
    \\    }
    \\}
;

const namesakes_rust =
    \\use std::cell::Cell;
    \\use std::sync::Arc;
    \\
    \\mod blocking {
    \\    use std::cell::Cell;
    \\
    \\    pub struct Pool {
    \\        pub count: Cell<u32>,
    \\    }
    \\
    \\    impl Pool {
    \\        pub fn fill(&self) -> bool {
    \\            self.count.set(1);
    \\            true
    \\        }
    \\
    \\        pub fn grow(&self) -> bool {
    \\            self.count.set(1);
    \\            true
    \\        }
    \\    }
    \\}
    \\
    \\pub struct Pool {
    \\    count: Cell<u32>,
    \\}
    \\
    \\impl Pool {
    \\    fn fill(&self) -> bool {
    \\        self.count.set(2);
    \\        true
    \\    }
    \\
    \\    fn grow(&self) -> bool {
    \\        self.count.get() > 0
    \\    }
    \\
    \\    #[cfg(unix)]
    \\    fn step(&self) -> bool {
    \\        self.count.set(2);
    \\        true
    \\    }
    \\
    \\    #[cfg(not(unix))]
    \\    fn step(&self) -> bool {
    \\        self.count.set(3);
    \\        true
    \\    }
    \\
    \\    #[cfg(unix)]
    \\    fn half(&self) -> bool {
    \\        self.count.set(2);
    \\        true
    \\    }
    \\
    \\    #[cfg(not(unix))]
    \\    fn half(&self) -> bool {
    \\        true
    \\    }
    \\}
    \\
    \\struct Lake {
    \\    count: u32,
    \\}
    \\
    \\impl Lake {
    \\    fn fill(&self) -> bool {
    \\        self.count > 0
    \\    }
    \\}
    \\
    \\fn check(pool: &Pool, shared: Arc<Pool>, other: &blocking::Pool, lake: &Lake) {
    \\    assert!(pool.fill()); // reports
    \\    assert!(shared.fill()); // reports
    \\    assert!(other.fill()); // reports
    \\    assert!(Pool::fill(pool)); // reports
    \\    assert!(Pool { count: Cell::new(1) }.fill());
    \\    assert!(lake.fill());
    \\    assert!(pool.grow());
    \\    assert!(other.grow());
    \\    assert!(pool.step()); // reports
    \\    assert!(Pool::step(pool)); // reports
    \\    assert!(pool.half());
    \\    assert!(Pool::half(pool));
    \\}
    \\
    \\fn main() {
    \\    let pool = Pool { count: Cell::new(1) };
    \\    let shared = Arc::new(Pool { count: Cell::new(1) });
    \\    let other = blocking::Pool { count: Cell::new(1) };
    \\    check(&pool, shared, &other, &Lake { count: 1 });
    \\}
;

const nested_rust =
    \\use std::cell::Cell;
    \\
    \\struct Counter {
    \\    count: Cell<u32>,
    \\}
    \\
    \\impl Counter {
    \\    fn check(&self) {
    \\        fn above(count: u32, limit: u32) -> bool {
    \\            count >= limit
    \\        }
    \\
    \\        fn bump(count: &Cell<u32>) -> bool {
    \\            count.set(1);
    \\            true
    \\        }
    \\
    \\        fn grow(count: &Cell<u32>) -> bool {
    \\            count.get() > 0
    \\        }
    \\
    \\        fn next(count: &Cell<u32>) -> bool {
    \\            count.get() > 0
    \\        }
    \\
    \\        fn size(count: &Cell<u32>) -> bool {
    \\            count.set(2);
    \\            true
    \\        }
    \\
    \\        fn take(count: &Cell<u32>) -> bool {
    \\            count.set(3);
    \\            true
    \\        }
    \\
    \\        assert!(above(self.count.get(), 0));
    \\        assert!(bump(&self.count)); // reports
    \\        assert!(grow(&self.count));
    \\        assert!(next(&self.count));
    \\        assert!(size(&self.count)); // reports
    \\        assert!(take(&self.count)); // reports
    \\        assert!(self.size());
    \\        assert!(self.grow()); // reports
    \\    }
    \\
    \\    fn grow(&self) -> bool {
    \\        self.count.set(4);
    \\        true
    \\    }
    \\
    \\    fn size(&self) -> bool {
    \\        self.count.get() > 0
    \\    }
    \\}
    \\
    \\trait Shown {
    \\    fn shown(&self) -> bool {
    \\        fn even(count: u32) -> bool {
    \\            count % 2 == 0
    \\        }
    \\
    \\        fn mark(count: &Cell<u32>) -> bool {
    \\            count.set(5);
    \\            true
    \\        }
    \\
    \\        let count = Cell::new(2);
    \\
    \\        assert!(even(count.get()));
    \\        assert!(mark(&count)); // reports
    \\
    \\        true
    \\    }
    \\}
    \\
    \\impl Shown for Counter {}
    \\
    \\fn main() {
    \\    let counter = Counter { count: Cell::new(6) };
    \\    counter.check();
    \\    assert!(counter.shown());
    \\}
;

const own_values_rust =
    \\use std::cell::Cell;
    \\
    \\struct Parser {
    \\    at: Cell<usize>,
    \\    text: String,
    \\}
    \\
    \\impl Parser {
    \\    fn new(text: &str) -> Self {
    \\        Parser { at: Cell::new(0), text: text.to_string() }
    \\    }
    \\
    \\    fn advance(&self) -> usize {
    \\        self.at.set(self.at.get() + 1);
    \\        self.at.get() + self.text.len()
    \\    }
    \\}
    \\
    \\struct Buffer {
    \\    items: Vec<u32>,
    \\}
    \\
    \\impl Buffer {
    \\    fn new() -> Self {
    \\        Buffer { items: Vec::new() }
    \\    }
    \\
    \\    fn add(&mut self, value: u32) -> &mut Self {
    \\        self.items.push(value);
    \\        self
    \\    }
    \\
    \\    fn size(&self) -> usize {
    \\        self.items.len()
    \\    }
    \\}
    \\
    \\fn fill(items: &mut Vec<u32>, value: u32) {
    \\    items.push(value);
    \\}
    \\
    \\fn a_built_cell(text: &str) -> usize {
    \\    Parser::new(text).advance()
    \\}
    \\
    \\fn a_local_cell(text: &str) -> usize {
    \\    let parser = Parser::new(text);
    \\    parser.advance()
    \\}
    \\
    \\fn a_built_chain(value: u32) -> usize {
    \\    Buffer::new().add(value).size()
    \\}
    \\
    \\fn a_lent_local(value: u32) -> bool {
    \\    let mut items = Vec::new();
    \\    fill(&mut items, value);
    \\    items.len() == 1
    \\}
    \\
    \\fn a_value_passed(mut items: Vec<u32>) -> bool {
    \\    items.push(1);
    \\    fill(&mut items, 2);
    \\    items.len() == 2
    \\}
    \\
    \\fn a_field_of_a_pair() -> bool {
    \\    let mut pair = (Buffer::new(), 0u32);
    \\    pair.0.add(1);
    \\    pair.1 += 1;
    \\    pair.0.items.len() == 1
    \\}
    \\
    \\fn a_rebound_slice(text: &str) -> bool {
    \\    let mut rest: &str = &text.replace("a", "b");
    \\    while let Some(at) = rest.find('b') {
    \\        rest = &rest[at + 1..];
    \\    }
    \\    rest.is_empty()
    \\}
    \\
    \\fn a_borrow_again(items: &mut Vec<u32>) -> bool {
    \\    let held = &mut *items;
    \\    held.push(1);
    \\    true
    \\}
    \\
    \\fn check(items: &mut Vec<u32>, parser: &Parser) {
    \\    assert!(a_built_cell("a") > 0);
    \\    assert!(a_local_cell("a") > 0);
    \\    assert!(a_built_chain(1) == 1);
    \\    assert!(a_lent_local(1));
    \\    assert!(a_value_passed(vec![]));
    \\    assert!(a_field_of_a_pair());
    \\    assert!(a_rebound_slice("a"));
    \\    assert!(a_borrow_again(items)); // reports
    \\    assert!(parser.advance() > 0); // reports
    \\}
;

const paths_rust =
    \\use inner::Pool as Basin;
    \\use inner::bump as rise;
    \\use reader::size;
    \\use std::cell::Cell;
    \\use std::ptr::eq;
    \\
    \\mod inner {
    \\    use std::cell::Cell;
    \\
    \\    pub struct Pool {
    \\        pub count: Cell<u32>,
    \\    }
    \\
    \\    impl Pool {
    \\        pub fn step(&self) -> bool {
    \\            self.count.set(1);
    \\            true
    \\        }
    \\
    \\        pub fn look(&self) -> bool {
    \\            self.count.get() > 0
    \\        }
    \\    }
    \\
    \\    pub fn bump(count: &Cell<u32>) -> bool {
    \\        count.set(1);
    \\        true
    \\    }
    \\
    \\    pub fn eq(left: &Cell<u32>, _: &Cell<u32>) -> bool {
    \\        left.set(1);
    \\        true
    \\    }
    \\
    \\    pub fn size(count: &Cell<u32>) -> bool {
    \\        count.set(1);
    \\        true
    \\    }
    \\
    \\    pub mod deeper {
    \\        use std::cell::Cell;
    \\
    \\        pub fn deep(count: &Cell<u32>) -> bool {
    \\            count.set(1);
    \\            true
    \\        }
    \\
    \\        pub fn check(count: &Cell<u32>) {
    \\            assert!(super::bump(count)); // reports
    \\            assert!(self::deep(count)); // reports
    \\            assert!(super::super::outer(count)); // reports
    \\            assert!(crate::reader::size(count));
    \\        }
    \\    }
    \\}
    \\
    \\mod reader {
    \\    use std::cell::Cell;
    \\
    \\    pub fn size(count: &Cell<u32>) -> bool {
    \\        count.get() > 0
    \\    }
    \\}
    \\
    \\fn outer(count: &Cell<u32>) -> bool {
    \\    count.set(2);
    \\    true
    \\}
    \\
    \\fn check(count: &Cell<u32>, basin: &Basin) {
    \\    assert!(inner::bump(count)); // reports
    \\    assert!(inner::deeper::deep(count)); // reports
    \\    assert!(crate::outer(count)); // reports
    \\    assert!(rise(count)); // reports
    \\    assert!(inner::size(count)); // reports
    \\    assert!(size(count));
    \\    assert!(eq(count, count));
    \\    assert!(Basin::step(basin)); // reports
    \\    assert!(Basin::look(basin));
    \\    assert!(inner::Pool::step(basin)); // reports
    \\}
    \\
    \\fn main() {
    \\    let count = Cell::new(1);
    \\    check(&count, &Basin { count: Cell::new(1) });
    \\    inner::deeper::check(&count);
    \\}
;

const receivers_rust =
    \\struct Reader {
    \\    filled: u32,
    \\}
    \\
    \\struct Pair(u32);
    \\
    \\struct Holder {
    \\    reader: Reader,
    \\    readers: Vec<Reader>,
    \\}
    \\
    \\trait Fill {
    \\    fn top_up(&mut self) -> bool;
    \\}
    \\
    \\impl Fill for Reader {
    \\    fn top_up(&mut self) -> bool {
    \\        self.filled += 1;
    \\        true
    \\    }
    \\}
    \\
    \\impl Reader {
    \\    fn new() -> Self {
    \\        Reader { filled: 0 }
    \\    }
    \\
    \\    fn advance(&mut self) -> bool {
    \\        self.filled += 1;
    \\        true
    \\    }
    \\
    \\    fn ready(&self) -> bool {
    \\        self.filled > 0
    \\    }
    \\
    \\    fn step(&self) -> bool {
    \\        self.filled > 1
    \\    }
    \\}
    \\
    \\impl Pair {
    \\    fn step(&mut self) -> bool {
    \\        self.0 += 1;
    \\        true
    \\    }
    \\}
    \\
    \\fn check(reader: &mut Reader, holder: &mut Holder, boxed: &mut Box<Reader>) {
    \\    assert!(reader.advance()); // reports
    \\    debug_assert!(reader.advance()); // reports
    \\    assert!(reader.top_up()); // reports
    \\    assert!(Reader::advance(reader)); // reports
    \\    assert!(Reader::advance(&mut holder.reader)); // reports
    \\    assert!(<Reader as Fill>::top_up(reader)); // reports
    \\    assert!(holder.reader.advance()); // reports
    \\    assert!(holder.readers[0].advance()); // reports
    \\    assert!(boxed.advance()); // reports
    \\    assert!(reader.ready());
    \\    assert!(holder.reader.ready() && holder.readers[0].ready());
    \\
    \\    let mut made = Reader::new();
    \\    assert!(made.advance()); // reports
    \\    assert!(made.step());
    \\
    \\    let mut pair = Pair(1);
    \\    assert!(pair.step()); // reports
    \\    assert!((1..3).all(|_| pair.step())); // reports
    \\}
;

const recursion_rust =
    \\static mut TOTAL: u32 = 0;
    \\
    \\fn counts_down(limit: u32) -> bool {
    \\    limit == 0 || counts_down(limit - 1)
    \\}
    \\
    \\fn writes_at_the_end(limit: u32) -> bool {
    \\    if limit == 0 {
    \\        unsafe { TOTAL += 1 };
    \\        return true;
    \\    }
    \\    writes_at_the_end(limit - 1)
    \\}
    \\
    \\fn is_even(limit: u32) -> bool {
    \\    limit == 0 || is_odd(limit - 1)
    \\}
    \\
    \\fn is_odd(limit: u32) -> bool {
    \\    limit != 0 && is_even(limit - 1)
    \\}
    \\
    \\fn first(limit: u32) -> bool {
    \\    limit == 0 || second(limit - 1)
    \\}
    \\
    \\fn second(limit: u32) -> bool {
    \\    limit == 0 || third(limit - 1)
    \\}
    \\
    \\fn third(limit: u32) -> bool {
    \\    unsafe { TOTAL += limit };
    \\    limit == 0 || first(limit - 1)
    \\}
    \\
    \\fn grows(items: &mut Vec<u32>, limit: u32) -> bool {
    \\    items.push(limit);
    \\    limit == 0 || grows(items, limit - 1)
    \\}
    \\
    \\fn grows_its_own(limit: u32) -> bool {
    \\    let mut items = Vec::new();
    \\    grows(&mut items, limit) && (limit == 0 || grows_its_own(limit - 1))
    \\}
    \\
    \\fn check(items: &mut Vec<u32>) {
    \\    assert!(counts_down(3));
    \\    assert!(is_even(4) && is_odd(3));
    \\    assert!(grows_its_own(3));
    \\    assert!(writes_at_the_end(3)); // reports
    \\    assert!(first(3)); // reports
    \\    assert!(second(3)); // reports
    \\    assert!(third(3)); // reports
    \\    assert!(grows(items, 3)); // reports
    \\}
;

const returns_python =
    \\import copy
    \\
    \\items = []
    \\
    \\
    \\class Node:
    \\    def __init__(self):
    \\        self.count = 0
    \\        self.items = []
    \\
    \\    def held(self):
    \\        return self.items
    \\
    \\    def itself(self):
    \\        return self
    \\
    \\    def grown(self):
    \\        self.held().append(1)
    \\        return True
    \\
    \\    def marked(self):
    \\        self.itself().count = 1
    \\        return True
    \\
    \\    def replaced(self, value):
    \\        made = copy.copy(self)
    \\        made.items = list(self.items)
    \\        made.items.append(value)
    \\        return made
    \\
    \\    def aliased(self, value):
    \\        made = copy.copy(self)
    \\        made.items.append(value)
    \\        return made
    \\
    \\
    \\def shared():
    \\    return items
    \\
    \\
    \\def same(value):
    \\    return value
    \\
    \\
    \\def chosen(first, second, which):
    \\    return first if which else second
    \\
    \\
    \\def fresh():
    \\    return []
    \\
    \\
    \\def repeated(value, count):
    \\    return repeated(value, count - 1) if count else value
    \\
    \\
    \\def grows_shared():
    \\    held = shared()
    \\    held.append(1)
    \\    return True
    \\
    \\
    \\def grows_given(values):
    \\    same(values).append(1)
    \\    return True
    \\
    \\
    \\def grows_chosen(values):
    \\    chosen([], values, True).append(1)
    \\    return True
    \\
    \\
    \\def grows_repeated(values):
    \\    repeated(values, 3).append(1)
    \\    return True
    \\
    \\
    \\def grows_own():
    \\    held = fresh()
    \\    held.append(1)
    \\    same([]).append(1)
    \\    return len(held) == 1
    \\
    \\
    \\def test(node: Node, values):
    \\    assert node.grown()  # reports
    \\    assert node.marked()  # reports
    \\    assert node.replaced(1)
    \\    assert node.aliased(1)  # reports
    \\    assert grows_shared()  # reports
    \\    assert grows_given(values)  # reports
    \\    assert grows_chosen(values)  # reports
    \\    assert grows_repeated(values)  # reports
    \\    assert grows_own()
;

const returns_typescript =
    \\type Item = { count: number; list: number[] };
    \\
    \\const items: number[] = [];
    \\const store: Item = { count: 0, list: [] };
    \\
    \\class Counter {
    \\    count = 0;
    \\    list: number[] = [];
    \\
    \\    late = () => {
    \\        this.count += 1;
    \\        return true;
    \\    };
    \\
    \\    itself() {
    \\        return this;
    \\    }
    \\
    \\    apart() {
    \\        const other = new Counter();
    \\        return other.late();
    \\    }
    \\
    \\    chained() {
    \\        return this.itself().late();
    \\    }
    \\
    \\    replaced(value: number) {
    \\        const made = { ...this, list: this.list };
    \\        made.list = this.list.slice();
    \\        made.list.push(value);
    \\        return made.list.length > 0;
    \\    }
    \\
    \\    aliased(value: number) {
    \\        const made = { ...this, list: this.list };
    \\        made.list.push(value);
    \\        return made.list.length > 0;
    \\    }
    \\}
    \\
    \\const shared = () => items;
    \\
    \\function same(value: Item) {
    \\    return value;
    \\}
    \\
    \\function fresh(): Item {
    \\    return { count: 0, list: [] };
    \\}
    \\
    \\async function waits() {
    \\    return store;
    \\}
    \\
    \\function growsShared() {
    \\    const held = shared();
    \\    held.push(1);
    \\    return true;
    \\}
    \\
    \\function growsGiven(item: Item) {
    \\    same(item).count = 1;
    \\    return true;
    \\}
    \\
    \\function growsOwn() {
    \\    const held = fresh();
    \\    held.count = 1;
    \\    same({ count: 0, list: [] }).count = 1;
    \\    return true;
    \\}
    \\
    \\async function growsWaited() {
    \\    (await waits()).count = 1;
    \\    return true;
    \\}
    \\
    \\function test(counter: Counter, item: Item) {
    \\    assert(counter.late()); // reports
    \\    assert(counter.apart());
    \\    assert(counter.chained()); // reports
    \\    assert(counter.replaced(1));
    \\    assert(counter.aliased(1)); // reports
    \\    assert(growsShared()); // reports
    \\    assert(growsGiven(item)); // reports
    \\    assert(growsOwn());
    \\    assert(growsWaited()); // reports
    \\}
;

const state_rust =
    \\use std::cell::{Cell, RefCell};
    \\use std::sync::atomic::{AtomicU32, Ordering};
    \\use std::sync::Mutex;
    \\
    \\static mut TOTAL: u32 = 0;
    \\static COUNT: AtomicU32 = AtomicU32::new(0);
    \\static ITEMS: Mutex<Vec<u32>> = Mutex::new(Vec::new());
    \\const LIMIT: u32 = 3;
    \\
    \\struct Counter {
    \\    count: Cell<u32>,
    \\    held: RefCell<Vec<u32>>,
    \\}
    \\
    \\impl Counter {
    \\    fn bump(&self) -> bool {
    \\        self.count.set(self.count.get() + 1);
    \\        true
    \\    }
    \\
    \\    fn keep(&self) -> bool {
    \\        self.held.borrow_mut().push(1);
    \\        true
    \\    }
    \\
    \\    fn size(&self) -> bool {
    \\        self.count.get() < LIMIT && self.held.borrow().is_empty()
    \\    }
    \\}
    \\
    \\fn adds() -> bool {
    \\    unsafe { TOTAL += 1 };
    \\    true
    \\}
    \\
    \\fn counts() -> u32 {
    \\    COUNT.fetch_add(1, Ordering::Relaxed)
    \\}
    \\
    \\fn pushes() -> bool {
    \\    ITEMS.lock().unwrap().push(1);
    \\    true
    \\}
    \\
    \\fn calls_it() -> bool {
    \\    adds()
    \\}
    \\
    \\fn sets_the_environment() -> bool {
    \\    unsafe { std::env::set_var("KEY", "1") };
    \\    true
    \\}
    \\
    \\fn writes_a_file() -> bool {
    \\    std::fs::write("a", "b").is_ok()
    \\}
    \\
    \\fn reads() -> bool {
    \\    COUNT.load(Ordering::Relaxed) > LIMIT && std::fs::read("a").is_ok()
    \\}
    \\
    \\fn check(counter: &Counter) {
    \\    assert!(adds()); // reports
    \\    assert!(counts() < 9); // reports
    \\    assert!(pushes()); // reports
    \\    assert!(calls_it()); // reports
    \\    assert!(sets_the_environment()); // reports
    \\    assert!(writes_a_file()); // reports
    \\    assert!(reads());
    \\    assert!(counter.bump()); // reports
    \\    assert!(counter.keep()); // reports
    \\    assert!(counter.size());
    \\}
;

const submodules_rust =
    \\use crate::Symbol;
    \\use std::cell::Cell;
    \\
    \\fn bump(count: &Cell<u32>) -> bool {
    \\    count.set(1);
    \\    true
    \\}
    \\
    \\pub fn exported(count: &Cell<u32>) -> bool {
    \\    count.set(1);
    \\    true
    \\}
    \\
    \\mod inner {
    \\    use std::cell::Cell;
    \\
    \\    pub fn bump(count: &Cell<u32>) -> bool {
    \\        count.set(1);
    \\        true
    \\    }
    \\}
    \\
    \\pub fn check(count: &Cell<u32>, _: &Symbol) {
    \\    assert!(crate::bump(count));
    \\    assert!(crate::inner::bump(count));
    \\    assert!(bump(count)); // reports
    \\    assert!(self::bump(count)); // reports
    \\    assert!(inner::bump(count)); // reports
    \\    assert!(crate::held::bump(count));
    \\}
    \\
    \\pub mod tests {
    \\    use crate::bump;
    \\    use crate::inner::bump as grow;
    \\    use std::cell::Cell;
    \\
    \\    pub fn check(count: &Cell<u32>) {
    \\        assert!(bump(count));
    \\        assert!(grow(count));
    \\        assert!(super::bump(count)); // reports
    \\    }
    \\}
;

const traits_rust =
    \\use std::future::Future;
    \\use std::pin::Pin;
    \\use std::task::{Context, Poll};
    \\
    \\struct Reader {
    \\    at: u32,
    \\}
    \\
    \\impl Future for Reader {
    \\    type Output = u32;
    \\
    \\    fn poll(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<u32> {
    \\        Poll::Ready(self.at)
    \\    }
    \\}
    \\
    \\impl Iterator for Reader {
    \\    type Item = u32;
    \\
    \\    fn next(&mut self) -> Option<u32> {
    \\        None
    \\    }
    \\}
    \\
    \\impl DoubleEndedIterator for Reader {
    \\    fn next_back(&mut self) -> Option<u32> {
    \\        None
    \\    }
    \\}
    \\
    \\impl AsMut<u32> for Reader {
    \\    fn as_mut(&mut self) -> &mut u32 {
    \\        &mut self.at
    \\    }
    \\}
    \\
    \\trait Grow {
    \\    fn grow(&mut self, by: u32) -> bool;
    \\    fn shrink(&self) -> bool;
    \\}
    \\
    \\impl Grow for Vec<u32> {
    \\    fn grow(&mut self, by: u32) -> bool {
    \\        self.push(by);
    \\        true
    \\    }
    \\
    \\    fn shrink(&self) -> bool {
    \\        self.is_empty()
    \\    }
    \\}
    \\
    \\fn check(
    \\    reader: &mut Reader,
    \\    cx: &mut Context<'_>,
    \\    items: &mut Vec<u32>,
    \\    held: &mut dyn Grow,
    \\) {
    \\    assert!(Pin::new(&mut *reader).poll(cx).is_ready()); // reports
    \\    assert!(items.iter().next_back().is_none());
    \\    let mut last = items.iter();
    \\    assert!(last.next_back().is_none()); // reports
    \\    assert!(Some(&mut *reader).as_mut().is_some());
    \\    assert!(items.grow(1)); // reports
    \\    assert!(items.shrink());
    \\    assert!(held.grow(1)); // reports
    \\    assert!(held.shrink());
    \\}
;

const line_count_max: u32 = 256;
const reported_mark = " reports";

fn expect_marked(language: Language, source: []const u8) !void {
    assert(language.lexes());
    assert(std.mem.find(u8, source, reported_mark) != null);

    var findings = try testing.analyze(assert_side_effects, language, source);
    defer findings.deinit();

    var difference_count: u32 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var offset: u32 = 0;

    for (0..line_count_max) |_| {
        const line = lines.next() orelse break;
        const end = offset + @as(u32, @intCast(line.len));

        const reports = for (0..findings.count()) |index| {
            const at = findings.span(@intCast(index)).offset;
            const is_inside = at >= offset and at < end;
            if (is_inside) break true;
        } else false;

        if (reports != std.mem.endsWith(u8, line, reported_mark)) {
            std.debug.print("{t} reports {}: {s}\n", .{ language, reports, line });
            difference_count += 1;
        }

        offset = end + 1;
    }

    const rest = lines.next();

    try std.testing.expectEqual(null, rest);
    try std.testing.expectEqual(@as(u32, 0), difference_count);
}

test "TIGER-1373 a call of a writer of the file reports in every language" {
    try expect_marked(.go, effects_go);
    try expect_marked(.javascript, effects_javascript);
    try expect_marked(.odin, effects_odin);
    try expect_marked(.python, effects_python);
    try expect_marked(.typescript, effects_typescript);
    try expect_marked(.rust, receivers_rust);
    try expect_marked(.rust, state_rust);
}

test "TIGER-1659 a function that writes only its own values reads state" {
    try expect_marked(.rust, own_values_rust);
}

test "a call through a field, an element, or an alias reaches what it was given" {
    try expect_marked(.javascript, elements_javascript);
    try expect_marked(.python, elements_python);
    try expect_marked(.go, links_go);
    try expect_marked(.odin, links_odin);
    try expect_marked(.go, members_go);
    try expect_marked(.odin, members_odin);
}

test "a closure writes what its function owns until it reaches outside" {
    try expect_marked(.python, closures_python);
}

test "a callback writes for the function that runs it" {
    try expect_marked(.go, callbacks_go);
    try expect_marked(.javascript, callbacks_javascript);
    try expect_marked(.odin, callbacks_odin);
    try expect_marked(.python, callbacks_python);
}

test "a class and an attribute dictionary belong to the object they are read from" {
    try expect_marked(.python, attributes_python);
}

test "a copy with a replaced field shares the fields it still has" {
    try expect_marked(.python, copies_python);
}

test "a cycle of calls settles on what each function writes" {
    try expect_marked(.rust, recursion_rust);
}

test "a getter is judged by what it returns" {
    try expect_marked(.typescript, getters_typescript);
}

test "a listed name of the file is judged by its body" {
    try expect_marked(.go, copies_go);
    try expect_marked(.python, listed_names_python);
    try expect_marked(.rust, listed_names_rust);
    try expect_marked(.typescript, listed_names_typescript);
}

test "a literal that holds a pointer reaches what it points to" {
    try expect_marked(.go, literals_go);
    try expect_marked(.odin, literals_odin);
}

test "a loop writes what its variable holds in a later round" {
    try expect_marked(.javascript, loops_javascript);
    try expect_marked(.python, loops_python);
}

test "a python case pattern names a part of the matched value" {
    try expect_marked(.python, captures_python);
}

test "a rust call by a path or an import reaches the function it names" {
    try expect_marked(.rust, paths_rust);
    try expect_marked(.rust, submodules_rust);
}

test "a rust call through a trait is judged by the receiver the trait takes" {
    try expect_marked(.rust, dispatched_rust);
}

test "a rust function declared inside a method is judged by its own body" {
    try expect_marked(.rust, nested_rust);
}

test "a rust function that hands its borrow back writes only on the evidence of its body" {
    try expect_marked(.rust, borrows_rust);
}

test "a rust receiver is typed through the imports of its module" {
    try expect_marked(.rust, modules_rust);
}

test "a rust trait method is judged by the signature of its trait" {
    try expect_marked(.rust, traits_rust);
}

test "a rust value the assertion builds may change" {
    try expect_marked(.rust, built_values_rust);
}

test "a test expectation allows an unlisted writer and a listed name that reads" {
    try expect_marked(.go, expectations_go);
    try expect_marked(.javascript, expectations_javascript);
    try expect_marked(.odin, expectations_odin);
    try expect_marked(.python, expectations_python);
}

test "a write through a returned value reaches what the function handed back" {
    try expect_marked(.python, returns_python);
    try expect_marked(.typescript, returns_typescript);
}

test "rust alternatives under cfg report when each of them writes" {
    try expect_marked(.rust, alternatives_rust);
}

test "rust types of one name report when the method of each of them writes" {
    try expect_marked(.rust, namesakes_rust);
}

test "TIGER-1904 a private python name is written by each function that binds it" {
    const outside =
        \\class A:
        \\    def run(self, items):
        \\        global __cache
        \\        __cache = items
        \\        return True
        \\
        \\    def check(self, items):
        \\        assert self.run(items)
        \\
    ;

    const older =
        \\class A:
        \\    def run(self, items):
        \\        __held = items
        \\        if items:
        \\            __held = []
        \\        __held.append(1)
        \\        return True
        \\
        \\    def check(self, items):
        \\        assert self.run(items)
        \\
    ;

    const repeated =
        \\class A:
        \\    def run(self, items):
        \\        __held = []
        \\        for item in items:
        \\            __held.append(item)
        \\            __held = items
        \\        return True
        \\
        \\    def check(self, items):
        \\        assert self.run(items)
        \\
    ;

    const replaced =
        \\class A:
        \\    def run(self, items):
        \\        __held = []
        \\
        \\        def bump():
        \\            __held.append(1)
        \\
        \\        bump()
        \\        __held = items
        \\        return True
        \\
        \\    def check(self, items):
        \\        assert self.run(items)
        \\
    ;

    try testing.expect_mangled_alike(assert_side_effects, outside, 1);
    try testing.expect_mangled_alike(assert_side_effects, older, 1);
    try testing.expect_mangled_alike(assert_side_effects, repeated, 1);
    try testing.expect_mangled_alike(assert_side_effects, replaced, 0);
}
