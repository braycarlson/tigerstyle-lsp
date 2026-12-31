const no_recursion = @import("no_recursion.zig");
const testing = @import("../testing.zig");

test "a rust call through a path selects the impl by the type of its argument" {
    const source =
        \\use std::ffi::OsString;
        \\use std::path::PathBuf;
        \\
        \\pub enum Environment {
        \\    Owned(OsString),
        \\    Path(PathBuf),
        \\}
        \\
        \\impl From<Environment> for PathBuf {
        \\    fn from(environment: Environment) -> PathBuf {
        \\        match environment {
        \\            Environment::Owned(text) => PathBuf::from(text),
        \\            Environment::Path(path) => path,
        \\        }
        \\    }
        \\}
        \\
        \\pub struct Celsius(f64);
        \\
        \\fn scale() -> f32 {
        \\    1.8
        \\}
        \\
        \\impl From<Celsius> for f64 {
        \\    fn from(degrees: Celsius) -> f64 {
        \\        let factor = scale();
        \\        f64::from(factor) * f64::from(degrees.0 as f32)
        \\    }
        \\}
        \\
        \\pub struct Titled {
        \\    children: Vec<Titled>,
        \\    names: Vec<String>,
        \\}
        \\
        \\impl From<&Titled> for String {
        \\    fn from(titled: &Titled) -> String {
        \\        let mut text = String::from("titled");
        \\
        \\        for name in &titled.names {
        \\            text.push_str(&String::from(name));
        \\        }
        \\
        \\        for child in &titled.children {
        \\            let names = child.names.iter().map(|name| String::from(name));
        \\            text.extend(names);
        \\        }
        \\
        \\        text
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust call through a path closes a cycle when its argument has the type of the parameter" {
    const source =
        \\pub struct Chain {
        \\    next: Option<Box<Chain>>,
        \\    value: u64,
        \\}
        \\
        \\impl From<Chain> for u64 {
        \\    fn from(chain: Chain) -> u64 {
        \\        match chain.next {
        \\            Some(next) => chain.value + u64::from(*next),
        \\            None => chain.value,
        \\        }
        \\    }
        \\}
        \\
        \\pub struct Total(u64);
        \\
        \\impl From<&Chain> for Total {
        \\    fn from(chain: &Chain) -> Self {
        \\        match &chain.next {
        \\            Some(next) => Self::from(&**next),
        \\            None => Total(chain.value),
        \\        }
        \\    }
        \\}
        \\
        \\pub struct Tree {
        \\    children: Vec<Tree>,
        \\}
        \\
        \\pub struct Count(u32);
        \\
        \\impl From<&Tree> for Count {
        \\    fn from(tree: &Tree) -> Count {
        \\        let mut total = 1;
        \\
        \\        for child in &tree.children {
        \\            total += Count::from(child).0;
        \\        }
        \\
        \\        Count(total)
        \\    }
        \\}
        \\
        \\pub struct Depth(u32);
        \\
        \\impl From<Tree> for Depth {
        \\    fn from(tree: Tree) -> Depth {
        \\        let depths = tree.children.into_iter().map(|child| Depth::from(child).0);
        \\        Depth(depths.max().unwrap_or(0) + 1)
        \\    }
        \\}
        \\
        \\pub struct Width(u32);
        \\
        \\impl From<&[Tree]> for Width {
        \\    fn from(trees: &[Tree]) -> Width {
        \\        let mut total = 0;
        \\
        \\        for tree in trees.iter() {
        \\            total += tree.children.len() as u32;
        \\        }
        \\
        \\        if total > 8 {
        \\            return Width::from(trees);
        \\        }
        \\
        \\        Width(total)
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 9, 41 },
        .{ 20, 27 },
        .{ 37, 22 },
        .{ 48, 60 },
        .{ 64, 20 },
    });
}

test "a rust trait whose type argument is a parameter of its impl has one impl for every type" {
    const source =
        \\pub trait Fold<Item> {
        \\    fn fold(item: Item) -> Self;
        \\}
        \\
        \\pub trait Walk {
        \\    fn walk(tree: &Tree) -> u32;
        \\}
        \\
        \\pub struct Total(u64);
        \\
        \\pub struct Tree {
        \\    children: Vec<Tree>,
        \\}
        \\
        \\impl<Item: Clone + Into<u64>> Fold<Item> for Total {
        \\    fn fold(item: Item) -> Total {
        \\        let copy = item.clone();
        \\
        \\        if copy.into() > 8 {
        \\            return Total::fold(item.clone());
        \\        }
        \\
        \\        Total(0)
        \\    }
        \\}
        \\
        \\impl Walk for Total {
        \\    fn walk(tree: &Tree) -> u32 {
        \\        let mut total = 1;
        \\
        \\        for child in tree.children.iter() {
        \\            total += Total::walk(child);
        \\        }
        \\
        \\        total
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{ .{ 20, 20 }, .{ 32, 22 } });
}

test "a rust call to an impl of another file closes no cycle through the impl of this file" {
    const source =
        \\use std::borrow::Cow;
        \\
        \\pub struct Interned(String);
        \\
        \\impl Interned {
        \\    pub fn new(text: &str) -> Interned {
        \\        Interned::from(Cow::Borrowed(text))
        \\    }
        \\}
        \\
        \\impl From<&str> for Interned {
        \\    fn from(text: &str) -> Interned {
        \\        Interned::new(text)
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust method call is quiet when its argument or its result picks another impl of the trait" {
    const source =
        \\use std::ops::Mul;
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Vector(f32, f32);
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Matrix {
        \\    scale: f32,
        \\    turn: f32,
        \\}
        \\
        \\impl Mul<f32> for Vector {
        \\    type Output = Vector;
        \\
        \\    fn mul(self, by: f32) -> Vector {
        \\        Vector(self.0 * by, self.1 * by)
        \\    }
        \\}
        \\
        \\impl Mul<Matrix> for Vector {
        \\    type Output = Vector;
        \\
        \\    fn mul(self, by: Matrix) -> Vector {
        \\        if by.turn > 1.0 {
        \\            return self;
        \\        }
        \\
        \\        self.mul(by.scale)
        \\    }
        \\}
        \\
        \\pub struct Name(String);
        \\
        \\impl PartialEq<str> for Name {
        \\    fn eq(&self, other: &str) -> bool {
        \\        self.0 == other
        \\    }
        \\}
        \\
        \\impl PartialEq<&str> for Name {
        \\    fn eq(&self, other: &&str) -> bool {
        \\        if other.is_empty() {
        \\            return false;
        \\        }
        \\
        \\        self.eq(*other)
        \\    }
        \\}
        \\
        \\pub struct Bytes(Vec<u8>);
        \\
        \\impl Extend<u8> for Bytes {
        \\    fn extend<Items: IntoIterator<Item = u8>>(&mut self, items: Items) {
        \\        self.0.extend(items);
        \\    }
        \\}
        \\
        \\impl<'a> Extend<&'a u8> for Bytes {
        \\    fn extend<Items: IntoIterator<Item = &'a u8>>(&mut self, items: Items) {
        \\        let copied = items.into_iter().copied();
        \\
        \\        if self.0.len() < 8 {
        \\            self.extend(copied);
        \\        }
        \\    }
        \\}
        \\
        \\pub struct Chain(u32);
        \\
        \\impl Into<u32> for Chain {
        \\    fn into(self) -> u32 {
        \\        self.0
        \\    }
        \\}
        \\
        \\impl Into<u64> for Chain {
        \\    fn into(self) -> u64 {
        \\        if self.0 > 3 {
        \\            return 0;
        \\        }
        \\
        \\        let half: u32 = self.into();
        \\
        \\        u64::from(half)
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust method call closes a cycle when nothing in it can pick another impl" {
    const source =
        \\pub trait Visit<Item> {
        \\    fn count(&self) -> usize;
        \\    fn depth(&self, level: u32) -> u32;
        \\    fn merge(&mut self, other: Item);
        \\}
        \\
        \\pub struct Leaf(u8);
        \\
        \\pub struct Tree {
        \\    children: Vec<Tree>,
        \\    total: usize,
        \\}
        \\
        \\impl Visit<Leaf> for Tree {
        \\    fn count(&self) -> usize {
        \\        let mut total = 1;
        \\
        \\        for child in &self.children {
        \\            total += child.count();
        \\        }
        \\
        \\        total
        \\    }
        \\
        \\    fn depth(&self, level: u32) -> u32 {
        \\        if level > 8 {
        \\            return level;
        \\        }
        \\
        \\        self.depth(level + 1)
        \\    }
        \\
        \\    fn merge(&mut self, other: Leaf) {
        \\        if self.total < 8 {
        \\            self.total += 1;
        \\            self.merge(other);
        \\        }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 19, 22 },
        .{ 30, 9 },
        .{ 36, 13 },
    });
}

test "a rust method call is quiet when the file does not show that it stays in its own impl" {
    const source =
        \\use super::{Bytes, Chain, Matrix, Name, Vector};
        \\use std::ops::Mul;
        \\
        \\impl Mul<Matrix> for Vector {
        \\    type Output = Vector;
        \\
        \\    fn mul(self, by: Matrix) -> Vector {
        \\        if by.turn > 1.0 {
        \\            return self;
        \\        }
        \\
        \\        self.mul(by.scale)
        \\    }
        \\}
        \\
        \\impl PartialEq<&str> for Name {
        \\    fn eq(&self, other: &&str) -> bool {
        \\        if other.is_empty() {
        \\            return false;
        \\        }
        \\
        \\        self.eq(*other)
        \\    }
        \\}
        \\
        \\impl<'a> Extend<&'a u8> for Bytes {
        \\    fn extend<Items: IntoIterator<Item = &'a u8>>(&mut self, items: Items) {
        \\        let copied = items.into_iter().copied();
        \\
        \\        if self.0.len() < 8 {
        \\            self.extend(copied);
        \\        }
        \\    }
        \\}
        \\
        \\impl Into<u64> for Chain {
        \\    fn into(self) -> u64 {
        \\        if self.0 > 3 {
        \\            return 0;
        \\        }
        \\
        \\        let half: u32 = self.into();
        \\
        \\        u64::from(half)
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust call closes a cycle when the file shows the type of the value it passes" {
    const source =
        \\use std::ops::{Add, Sub};
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Step(u32);
        \\
        \\impl Step {
        \\    fn half(&self) -> Step {
        \\        Step(self.0 / 2)
        \\    }
        \\}
        \\
        \\pub struct Sum(u32);
        \\
        \\impl Add<Step> for Sum {
        \\    type Output = Sum;
        \\
        \\    fn add(self, step: Step) -> Sum {
        \\        let next = Step(step.0 - 1);
        \\
        \\        if step.0 == 0 { self } else { self.add(next) }
        \\    }
        \\}
        \\
        \\impl Sub<Step> for Sum {
        \\    type Output = Sum;
        \\
        \\    fn sub(self, step: Step) -> Sum {
        \\        if step.0 == 0 { self } else { self.sub(step.half()) }
        \\    }
        \\}
        \\
        \\#[derive(Clone)]
        \\pub enum Json {
        \\    Items(Vec<Json>),
        \\    Nested(Box<Json>),
        \\    Text(String),
        \\}
        \\
        \\pub struct Width(usize);
        \\
        \\impl From<&Json> for Width {
        \\    fn from(json: &Json) -> Width {
        \\        let Json::Items(items) = json else {
        \\            return Width(1);
        \\        };
        \\
        \\        Width(items.iter().fold(0, |total, item| total + Width::from(item).0))
        \\    }
        \\}
        \\
        \\pub struct Height(usize);
        \\
        \\impl From<&Json> for Height {
        \\    fn from(json: &Json) -> Height {
        \\        match json {
        \\            Json::Nested(inner) => Height::from(&**inner),
        \\            Json::Items(items) => Height(items.len()),
        \\            Json::Text(text) => Height(text.len()),
        \\        }
        \\    }
        \\}
        \\
        \\pub struct Depth(usize);
        \\
        \\impl From<Json> for Depth {
        \\    fn from(json: Json) -> Depth {
        \\        match json {
        \\            Json::Nested(inner) => Depth::from(*inner),
        \\            other => Depth(Depth::from(other.clone()).0 + 1),
        \\        }
        \\    }
        \\}
        \\
        \\pub struct Level(usize);
        \\
        \\impl From<&str> for Level {
        \\    fn from(text: &str) -> Level {
        \\        if text.is_empty() { Level(0) } else { Level::from(&text[1..]) }
        \\    }
        \\}
        \\
        \\pub struct Pair<Left, Right> {
        \\    left: Left,
        \\    right: Right,
        \\}
        \\
        \\pub struct Total(usize);
        \\
        \\impl From<&Pair<u32, Vec<Total>>> for Total {
        \\    fn from(pair: &Pair<u32, Vec<Total>>) -> Total {
        \\        let copy: &Pair<u32, Vec<Total>> = pair;
        \\
        \\        if pair.right.len() > 3 { Total(0) } else { Total::from(copy) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 20, 40 },
        .{ 28, 40 },
        .{ 47, 58 },
        .{ 56, 36 },
        .{ 68, 36 },
        .{ 78, 48 },
        .{ 93, 53 },
    });
}

test "a rust call is quiet when the value it passes has another type than the impl" {
    const source =
        \\use super::{Count, Leaf, Policy};
        \\use std::ops::Mul;
        \\use std::rc::Rc;
        \\
        \\pub struct Step(u32);
        \\
        \\pub struct Chain {
        \\    all: Vec<Chain>,
        \\    lent: Option<Rc<Chain>>,
        \\    rest: Option<Box<Chain>>,
        \\    step: Step,
        \\}
        \\
        \\impl Step {
        \\    pub const LIMIT: u8 = 8;
        \\}
        \\
        \\impl From<Step> for Count {
        \\    fn from(step: Step) -> Count {
        \\        if step.0 > 8 {
        \\            return Count::from(Step::LIMIT);
        \\        }
        \\
        \\        Count::from(Step::parsed("3"))
        \\    }
        \\}
        \\
        \\impl From<Chain> for Leaf {
        \\    fn from(chain: Chain) -> Leaf {
        \\        if let Some(rest) = &chain.rest {
        \\            return Leaf::from(&**rest);
        \\        }
        \\
        \\        if let Some(lent) = chain.lent {
        \\            return Leaf::from(lent);
        \\        }
        \\
        \\        for child in &chain.all {
        \\            let leaf = Leaf::from(child);
        \\            leaf.close();
        \\        }
        \\
        \\        match &chain {
        \\            Chain { all, .. } => Leaf::from(all),
        \\        }
        \\    }
        \\}
        \\
        \\impl From<&mut Chain> for Policy {
        \\    fn from(chain: &mut Chain) -> Policy {
        \\        if chain.step.0 > 8 {
        \\            return Policy::from(&*chain);
        \\        }
        \\
        \\        let shared: &Chain = chain;
        \\
        \\        Policy::from(shared)
        \\    }
        \\}
        \\
        \\impl Mul<&Chain> for Leaf {
        \\    type Output = Leaf;
        \\
        \\    fn mul(self, chain: &Chain) -> Leaf {
        \\        match &chain.rest {
        \\            Some(rest) => self.mul(rest),
        \\            None => self,
        \\        }
        \\    }
        \\}
        \\
        \\impl Mul<&Step> for Leaf {
        \\    type Output = Leaf;
        \\
        \\    fn mul(self, step: &Step) -> Leaf {
        \\        if step.0 > 8 { self } else { self.mul(step.0) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust call picks the impl whose type argument it passes when a file holds several" {
    const source =
        \\use std::ops::{Add, Mul};
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Step(u32);
        \\#[derive(Clone, Copy)]
        \\pub struct Total(u32);
        \\pub struct Name(Box<Name>);
        \\
        \\impl From<Step> for Total {
        \\    fn from(step: Step) -> Total {
        \\        if step.0 > 3 { Total(0) } else { Total::from(step) }
        \\    }
        \\}
        \\
        \\impl From<u8> for Total {
        \\    fn from(held: u8) -> Total {
        \\        Total::from(u32::from(held))
        \\    }
        \\}
        \\
        \\impl From<u32> for Total {
        \\    fn from(held: u32) -> Total {
        \\        Total(held)
        \\    }
        \\}
        \\
        \\impl TryFrom<Step> for u8 {
        \\    type Error = ();
        \\
        \\    fn try_from(step: Step) -> Result<u8, ()> {
        \\        if step.0 > 3 { Err(()) } else { Self::try_from(step) }
        \\    }
        \\}
        \\
        \\impl TryFrom<Total> for u8 {
        \\    type Error = ();
        \\
        \\    fn try_from(total: Total) -> Result<u8, ()> {
        \\        u8::try_from(Step(total.0))
        \\    }
        \\}
        \\
        \\impl Add<Step> for Total {
        \\    type Output = Total;
        \\
        \\    fn add(self, step: Step) -> Total {
        \\        if step.0 > 3 { self } else { self.add(step) }
        \\    }
        \\}
        \\
        \\impl Add<u32> for Total {
        \\    type Output = Total;
        \\
        \\    fn add(self, step: u32) -> Total {
        \\        self.add(Step(step))
        \\    }
        \\}
        \\
        \\impl Mul<&Name> for Total {
        \\    type Output = Total;
        \\
        \\    fn mul(self, name: &Name) -> Total {
        \\        if self.0 > 3 { self } else { self.mul(&*name.0) }
        \\    }
        \\}
        \\
        \\impl Mul<Name> for Total {
        \\    type Output = Total;
        \\
        \\    fn mul(self, name: Name) -> Total {
        \\        self.mul(&name)
        \\    }
        \\}
        \\
        \\impl From<Name> for Step {
        \\    fn from(name: Name) -> Step {
        \\        measured(*name.0)
        \\    }
        \\}
        \\
        \\impl From<u64> for Step {
        \\    fn from(held: u64) -> Step {
        \\        measured(Name(Box::new(named(held))))
        \\    }
        \\}
        \\
        \\fn measured(name: Name) -> Step {
        \\    Step::from(name)
        \\}
        \\
        \\fn named(held: u64) -> Name {
        \\    if held > 3 { named(held - 1) } else { named(held + 1) }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 11, 43 },
        .{ 31, 42 },
        .{ 47, 39 },
        .{ 63, 39 },
        .{ 76, 5 },
        .{ 87, 1 },
        .{ 92, 19 },
    });
}

test "a rust method call is quiet when its receiver reaches another impl first" {
    const source =
        \\use std::ops::{Add, Mul};
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Matrix(u32);
        \\#[derive(Clone, Copy)]
        \\pub struct Leaf(u32);
        \\pub struct Tree(Leaf);
        \\
        \\pub trait Scale {
        \\    fn add(&self, by: u32) -> Matrix;
        \\}
        \\
        \\pub trait Visit<Item> {
        \\    fn visit(&self, item: Item) -> u32;
        \\}
        \\
        \\impl Mul<u32> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, by: u32) -> Matrix {
        \\        if by > 3 { self } else { (&self).mul(by) }
        \\    }
        \\}
        \\
        \\impl Mul<u32> for &Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, by: u32) -> Matrix {
        \\        Matrix(self.0 * by)
        \\    }
        \\}
        \\
        \\impl Mul<Matrix> for &Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, by: Matrix) -> Matrix {
        \\        if by.0 > 3 { *self } else { (*self).mul(by) }
        \\    }
        \\}
        \\
        \\impl Mul<Matrix> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, by: Matrix) -> Matrix {
        \\        Matrix(self.0 * by.0)
        \\    }
        \\}
        \\
        \\impl Add<u32> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn add(self, by: u32) -> Matrix {
        \\        if by > 3 { self } else { (&self).add(by) }
        \\    }
        \\}
        \\
        \\impl Scale for Matrix {
        \\    fn add(&self, by: u32) -> Matrix {
        \\        Matrix(self.0 + by)
        \\    }
        \\}
        \\
        \\impl Visit<Leaf> for Tree {
        \\    fn visit(&self, item: Leaf) -> u32 {
        \\        if item.0 > 3 { self.0.0 } else { (&self).visit(item) }
        \\    }
        \\}
        \\
        \\impl<Held: Visit<Leaf>> Visit<Leaf> for &Held {
        \\    fn visit(&self, item: Leaf) -> u32 {
        \\        item.0
        \\    }
        \\}
        \\
        \\impl Visit<Leaf> for Box<Tree> {
        \\    fn visit(&self, item: Leaf) -> u32 {
        \\        if item.0 > 4 { item.0 } else { (**self).visit(Leaf(4)) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust method call closes a cycle when its receiver reaches its own impl first" {
    const source =
        \\use std::ops::{Add, Mul};
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Matrix(u32);
        \\#[derive(Clone, Copy)]
        \\pub struct Leaf(u32);
        \\pub struct Tree(Leaf);
        \\
        \\pub trait Visit<Item> {
        \\    fn visit(&self, item: Item) -> u32;
        \\}
        \\
        \\impl Mul<u32> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, by: u32) -> Matrix {
        \\        if by > 3 { self } else { self.mul(by) }
        \\    }
        \\}
        \\
        \\impl Mul<u32> for &Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, by: u32) -> Matrix {
        \\        if by > 3 { *self } else { self.mul(by) }
        \\    }
        \\}
        \\
        \\impl Add<&Matrix> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn add(self, other: &Matrix) -> Matrix {
        \\        (&self).add(other)
        \\    }
        \\}
        \\
        \\impl Add<&Matrix> for &Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn add(self, other: &Matrix) -> Matrix {
        \\        if other.0 > 3 { *self } else { (*self).add(other) }
        \\    }
        \\}
        \\
        \\impl Visit<Leaf> for Tree {
        \\    fn visit(&self, item: Leaf) -> u32 {
        \\        let mut next = Tree(item);
        \\        let held = &mut next;
        \\
        \\        if item.0 > 3 { self.0.0 } else { held.visit(item) }
        \\    }
        \\}
        \\
        \\impl Visit<&Leaf> for Tree {
        \\    fn visit(&self, item: &Leaf) -> u32 {
        \\        let held: Box<Tree> = Box::new(Tree(*item));
        \\
        \\        if item.0 > 3 { self.0.0 } else { held.visit(item) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 17, 35 },
        .{ 25, 36 },
        .{ 32, 5 },
        .{ 40, 5 },
        .{ 50, 43 },
        .{ 58, 43 },
    });
}

test "a rust call that names another type or another trait reaches another impl" {
    const source =
        \\use std::ops::{Add, Div, Mul, Sub};
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Matrix(u32);
        \\pub struct Leaf(u32);
        \\pub struct Tree(u32);
        \\
        \\pub trait Visit<Item> {
        \\    fn visit(&self, item: Item) -> u32;
        \\
        \\    fn walk(&self, item: Item) -> u32
        \\    where
        \\        Self: Sized,
        \\    {
        \\        self.visit(item)
        \\    }
        \\}
        \\
        \\pub trait Walk<Item> {
        \\    fn walk(&self, item: Item) -> u32;
        \\}
        \\
        \\macro_rules! scaled {
        \\    ($held:ty, $name:ident, $method:ident) => {
        \\        impl $name<u32> for $held {
        \\            type Output = Matrix;
        \\
        \\            fn $method(self, by: u32) -> Matrix {
        \\                Matrix(self.0 * by)
        \\            }
        \\        }
        \\    };
        \\}
        \\
        \\scaled!(Matrix, Mul, mul);
        \\scaled!(Matrix, Add, add);
        \\scaled!(&Matrix, Sub, sub);
        \\scaled!(&Matrix, Div, div);
        \\
        \\impl Mul<u32> for &Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, by: u32) -> Matrix {
        \\        if by > 3 { *self } else { Matrix::mul(*self, by) }
        \\    }
        \\}
        \\
        \\impl Add<u32> for &Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn add(self, by: u32) -> Matrix {
        \\        if by > 3 { *self } else { <Matrix as Add<u32>>::add(*self, by) }
        \\    }
        \\}
        \\
        \\impl Sub<u32> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn sub(self, by: u32) -> Matrix {
        \\        if by > 3 { self } else { <&Matrix>::sub(&self, by) }
        \\    }
        \\}
        \\
        \\impl Div<u32> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn div(self, by: u32) -> Matrix {
        \\        if by > 3 { self } else { <&Matrix as Div<u32>>::div(&self, by) }
        \\    }
        \\}
        \\
        \\impl Visit<Leaf> for Tree {
        \\    fn visit(&self, item: Leaf) -> u32 {
        \\        item.0
        \\    }
        \\}
        \\
        \\impl Walk<Leaf> for Tree {
        \\    fn walk(&self, item: Leaf) -> u32 {
        \\        if item.0 > 3 { self.0 } else { <Self as Visit<Leaf>>::walk(self, item) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust receiver is quiet when an impl outside the file could take it first" {
    const source =
        \\use std::io::{self, Read};
        \\use std::ops::{Add, Div, Mul, Neg, Sub};
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Matrix(i32);
        \\
        \\pub struct Source {
        \\    held: Vec<u8>,
        \\}
        \\
        \\pub struct Tree {
        \\    children: Vec<Tree>,
        \\}
        \\
        \\pub trait Visit<Item> {
        \\    fn visit(&self, item: Item) -> u32;
        \\}
        \\
        \\macro_rules! elsewhere {
        \\    ($($held:tt)*) => { $($held)* };
        \\}
        \\
        \\elsewhere! {
        \\    impl Add<i32> for Matrix {
        \\        type Output = Matrix;
        \\
        \\        fn add(self, by: i32) -> Matrix { Matrix(self.0 + by) }
        \\    }
        \\
        \\    impl Sub<i32> for &Matrix {
        \\        type Output = Matrix;
        \\
        \\        fn sub(self, by: i32) -> Matrix { Matrix(self.0 - by) }
        \\    }
        \\
        \\    impl Mul<&Matrix> for &Matrix {
        \\        type Output = Matrix;
        \\
        \\        fn mul(self, by: &Matrix) -> Matrix { Matrix(self.0 * by.0) }
        \\    }
        \\
        \\    impl Div<i32> for Matrix {
        \\        type Output = Matrix;
        \\
        \\        fn div(self, by: i32) -> Matrix { Matrix(self.0 / by) }
        \\    }
        \\
        \\    impl Neg for &Matrix {
        \\        type Output = Matrix;
        \\
        \\        fn neg(self) -> Matrix { Matrix(-self.0) }
        \\    }
        \\
        \\    impl Read for &Source {
        \\        fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        \\            self.held.as_slice().read(bytes)
        \\        }
        \\    }
        \\
        \\    impl Visit<u32> for Tree {
        \\        fn visit(&self, item: u32) -> u32 { self.children.len() as u32 + item }
        \\    }
        \\
        \\    impl Visit<u16> for Tree {
        \\        fn visit(&self, item: u16) -> u32 { item.into() }
        \\    }
        \\
        \\    impl Visit<u8> for &Tree {
        \\        fn visit(&self, item: u8) -> u32 { item.into() }
        \\    }
        \\}
        \\
        \\impl Add<i32> for &Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn add(self, by: i32) -> Matrix {
        \\        if by > 3 { *self } else { (*self).add(by) }
        \\    }
        \\}
        \\
        \\impl Sub<i32> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn sub(self, by: i32) -> Matrix {
        \\        if by > 3 { self } else { (&self).sub(by) }
        \\    }
        \\}
        \\
        \\impl Mul<&Matrix> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, by: &Matrix) -> Matrix {
        \\        if by.0 > 3 { self } else { by.mul(&self) }
        \\    }
        \\}
        \\
        \\impl Div<i32> for &Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn div(self, by: i32) -> Matrix {
        \\        if by > 3 { *self } else { self.clone().div(by) }
        \\    }
        \\}
        \\
        \\impl Neg for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn neg(self) -> Matrix {
        \\        if self.0 > 3 { self } else { (&self).neg() }
        \\    }
        \\}
        \\
        \\impl Read for Source {
        \\    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        \\        if bytes.is_empty() { Ok(0) } else { (&*self).read(bytes) }
        \\    }
        \\}
        \\
        \\impl Visit<u32> for &Tree {
        \\    fn visit(&self, item: u32) -> u32 {
        \\        if item > 3 { 0 } else { (*self).visit(item) }
        \\    }
        \\}
        \\
        \\impl Visit<u16> for &Tree {
        \\    fn visit(&self, item: u16) -> u32 {
        \\        let mut total = 0;
        \\        for child in &self.children { total += child.visit(item); }
        \\        total
        \\    }
        \\}
        \\
        \\impl Visit<u8> for Tree {
        \\    fn visit(&self, item: u8) -> u32 {
        \\        if item > 3 { 0 } else { (&self).visit(item) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust receiver closes a cycle over the parts of a tree that the compiler dereferences" {
    const source =
        \\use std::rc::Rc;
        \\
        \\pub enum Bush {
        \\    Leaf(u32),
        \\    Pair(Box<Bush>),
        \\}
        \\
        \\pub enum Tree {
        \\    Leaf(u32),
        \\    Pair(Box<Tree>, Rc<Tree>),
        \\}
        \\
        \\pub struct Chain {
        \\    held: u32,
        \\    rest: Box<Chain>,
        \\}
        \\
        \\pub trait Eval<Env> {
        \\    fn eval(self, env: Env) -> u32;
        \\}
        \\
        \\pub trait Visit<Item> {
        \\    fn visit(&self, item: Item) -> u32;
        \\}
        \\
        \\pub trait Measured {
        \\    fn measured(&self) -> u32;
        \\}
        \\
        \\impl Eval<u32> for Bush {
        \\    fn eval(self, env: u32) -> u32 {
        \\        match self {
        \\            Bush::Leaf(held) => held + env,
        \\            Bush::Pair(left) => left.eval(env),
        \\        }
        \\    }
        \\}
        \\
        \\impl Eval<u8> for &Tree {
        \\    fn eval(self, env: u8) -> u32 {
        \\        match self {
        \\            Tree::Leaf(held) => *held,
        \\            Tree::Pair(left, _) => left.eval(env),
        \\        }
        \\    }
        \\}
        \\
        \\impl Eval<u32> for &Chain {
        \\    fn eval(self, env: u32) -> u32 {
        \\        if env > 3 { self.held } else { self.rest.eval(env) }
        \\    }
        \\}
        \\
        \\impl Visit<u32> for Tree {
        \\    fn visit(&self, item: u32) -> u32 {
        \\        match self {
        \\            Tree::Leaf(held) => *held,
        \\            Tree::Pair(_, right) => right.visit(item),
        \\        }
        \\    }
        \\}
        \\
        \\impl Visit<u32> for Chain {
        \\    fn visit(&self, item: u32) -> u32 {
        \\        if item > 3 { self.held } else { (&self.rest).visit(item) }
        \\    }
        \\}
        \\
        \\impl Measured for Chain {
        \\    fn measured(&self) -> u32 {
        \\        if self.held > 3 { self.held } else { (*self.rest).measured() }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 34, 33 },
        .{ 43, 36 },
        .{ 50, 41 },
        .{ 58, 37 },
        .{ 65, 42 },
        .{ 71, 47 },
    });
}

test "a rust type argument differs when an alias or a module gives its name another meaning" {
    const source =
        \\pub mod parts {
        \\    use std::fmt::Error;
        \\
        \\    pub struct Part {
        \\        pub cause: Error,
        \\        pub causes: Vec<Error>,
        \\    }
        \\
        \\    pub fn cause() -> Error {
        \\        Error
        \\    }
        \\
        \\    pub fn part() -> Part {
        \\        Part { cause: Error, causes: Vec::new() }
        \\    }
        \\}
        \\
        \\use parts::{Part, cause, part};
        \\use std::io::Error;
        \\
        \\pub type Link<'held> = &'held Chain;
        \\pub type Many<Item> = Vec<Item>;
        \\pub type Own = Chain;
        \\
        \\pub struct Chain(u32);
        \\pub struct Failure(u32);
        \\
        \\pub struct Pair<'held> {
        \\    link: Link<'held>,
        \\}
        \\
        \\impl From<Error> for Failure {
        \\    fn from(error: Error) -> Failure {
        \\        if error.raw_os_error().is_some() { Failure(3) } else { Failure::from(cause()) }
        \\    }
        \\}
        \\
        \\impl From<std::fmt::Error> for Failure {
        \\    fn from(_: std::fmt::Error) -> Failure {
        \\        Failure(4)
        \\    }
        \\}
        \\
        \\impl From<Vec<Error>> for Failure {
        \\    fn from(errors: Vec<Error>) -> Failure {
        \\        let held: Part = part();
        \\
        \\        if errors.len() > 3 { Failure(3) } else { Failure::from(held.causes) }
        \\    }
        \\}
        \\
        \\impl From<Vec<std::fmt::Error>> for Failure {
        \\    fn from(_: Vec<std::fmt::Error>) -> Failure {
        \\        Failure(5)
        \\    }
        \\}
        \\
        \\impl From<Own> for Failure {
        \\    fn from(chain: Chain) -> Failure {
        \\        let link: Link = &chain;
        \\
        \\        match chain.0 {
        \\            1 => Failure::from(link),
        \\            2 => Failure::from(Pair { link: &chain }.link),
        \\            3 => Failure::from(Many::<u8>::new()),
        \\            _ => Failure(chain.0),
        \\        }
        \\    }
        \\}
        \\
        \\impl From<&Chain> for Failure {
        \\    fn from(chain: &Chain) -> Failure {
        \\        Failure(chain.0)
        \\    }
        \\}
        \\
        \\impl From<Many<u8>> for Failure {
        \\    fn from(held: Vec<u8>) -> Failure {
        \\        let other: Many<u32> = Vec::new();
        \\
        \\        if held.len() > 3 { Failure(3) } else { Failure::from(other) }
        \\    }
        \\}
        \\
        \\impl From<Many<u32>> for Failure {
        \\    fn from(_: Many<u32>) -> Failure {
        \\        Failure(6)
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust type argument is the same type when an alias or an import spells it another way" {
    const source =
        \\use std::io::Error;
        \\
        \\pub type Link<'held> = &'held Chain;
        \\pub type Own = Chain;
        \\
        \\pub struct Chain(u32);
        \\pub struct Failure(u32);
        \\
        \\pub struct Pair<'held> {
        \\    link: Link<'held>,
        \\    owned: Own,
        \\}
        \\
        \\impl From<std::io::Error> for Failure {
        \\    fn from(error: std::io::Error) -> Failure {
        \\        let next: Error = Error::other("next");
        \\
        \\        if error.raw_os_error().is_some() { Failure(3) } else { Failure::from(next) }
        \\    }
        \\}
        \\
        \\impl From<Own> for Failure {
        \\    fn from(chain: Chain) -> Failure {
        \\        let held: Pair = pair();
        \\
        \\        if chain.0 > 3 { Failure(3) } else { Failure::from(held.owned) }
        \\    }
        \\}
        \\
        \\impl From<&Chain> for Failure {
        \\    fn from(chain: &Chain) -> Failure {
        \\        let held: Pair = pair();
        \\
        \\        if chain.0 > 3 { Failure(3) } else { Failure::from(held.link) }
        \\    }
        \\}
        \\
        \\fn pair() -> Pair<'static> {
        \\    Pair { link: &Chain(3), owned: Chain(4) }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 18, 65 },
        .{ 26, 46 },
        .{ 34, 46 },
    });
}

test "a rust path call closes a cycle when it names the type and the trait of its own impl" {
    const source =
        \\use std::ops::{Div, Mul, Sub};
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Matrix(u32);
        \\
        \\pub enum Tree {
        \\    Leaf(u32),
        \\    Pair(Box<Tree>),
        \\}
        \\
        \\pub trait Visit<Item> {
        \\    fn visit(&self, item: Item) -> u32;
        \\}
        \\
        \\impl Visit<u32> for Tree {
        \\    fn visit(&self, item: u32) -> u32 {
        \\        match self {
        \\            Tree::Leaf(held) => *held,
        \\            Tree::Pair(left) => <Tree as Visit<u32>>::visit(left, item),
        \\        }
        \\    }
        \\}
        \\
        \\impl Visit<u8> for Tree {
        \\    fn visit(&self, item: u8) -> u32 {
        \\        match self {
        \\            Tree::Leaf(held) => *held,
        \\            Tree::Pair(left) => Tree::visit(left, item),
        \\        }
        \\    }
        \\}
        \\
        \\impl Mul<u32> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, by: u32) -> Matrix {
        \\        if by > 3 { self } else { Matrix::mul(self, by) }
        \\    }
        \\}
        \\
        \\impl Mul<u32> for &Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, by: u32) -> Matrix {
        \\        if by > 3 { *self } else { <&Matrix>::mul(self, by) }
        \\    }
        \\}
        \\
        \\impl Sub<u32> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn sub(self, by: u32) -> Matrix {
        \\        if by > 3 { self } else { <Self as Sub<u32>>::sub(self, by) }
        \\    }
        \\}
        \\
        \\impl Div<u32> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn div(self, by: u32) -> Matrix {
        \\        if by > 3 { self } else { Self::div(self, by) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 19, 33 },
        .{ 28, 33 },
        .{ 37, 35 },
        .{ 45, 36 },
        .{ 53, 35 },
        .{ 61, 35 },
    });
}

test "a rust operator trait without a type argument is implemented for the type itself" {
    const source =
        \\use std::iter::Sum;
        \\use std::ops::{Add, Mul};
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Matrix(u32);
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Leaf(u32);
        \\
        \\impl Add for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn add(self, other: Matrix) -> Matrix {
        \\        if self.0 > 3 { self } else { self.add(&other) }
        \\    }
        \\}
        \\
        \\impl Add<&Matrix> for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn add(self, other: &Matrix) -> Matrix {
        \\        if self.0 > 3 { self } else { self.add(other) }
        \\    }
        \\}
        \\
        \\impl Mul for Matrix {
        \\    type Output = Matrix;
        \\
        \\    fn mul(self, other: Self) -> Matrix {
        \\        if self.0 > 3 { self } else { self.mul(Matrix(other.0)) }
        \\    }
        \\}
        \\
        \\impl Sum for Matrix {
        \\    fn sum<Held: Iterator<Item = Matrix>>(mut held: Held) -> Matrix {
        \\        if let Some(first) = held.next() { first } else { Self::sum(held) }
        \\    }
        \\}
        \\
        \\impl PartialEq for Matrix {
        \\    fn eq(&self, other: &Matrix) -> bool {
        \\        self.0 > 3 || self.eq(&other.0)
        \\    }
        \\}
        \\
        \\impl PartialEq<u32> for Matrix {
        \\    fn eq(&self, other: &u32) -> bool {
        \\        self.0 == *other
        \\    }
        \\}
        \\
        \\impl PartialEq for Leaf {
        \\    fn eq(&self, other: &Self) -> bool {
        \\        self.0 > 3 || self.eq(other)
        \\    }
        \\}
        \\
        \\impl PartialOrd for Leaf {
        \\    fn partial_cmp(&self, other: &Leaf) -> Option<std::cmp::Ordering> {
        \\        let Leaf(left) = *self;
        \\        let Leaf(right) = *other;
        \\        if left > 3 { None } else { left.partial_cmp(&right) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 22, 39 },
        .{ 30, 39 },
        .{ 36, 59 },
        .{ 54, 23 },
    });
}

test "a rust number keeps its type through arithmetic and takes the type of a cast" {
    const source =
        \\use std::ops::Mul;
        \\
        \\pub struct Total(u32);
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Vector(f32);
        \\
        \\pub struct Wide {
        \\    high: usize,
        \\    low: usize,
        \\}
        \\
        \\impl From<u32> for Total {
        \\    fn from(count: u32) -> Total {
        \\        if count == 0 { Total(0) } else { Total::from(count - 1) }
        \\    }
        \\}
        \\
        \\impl From<u64> for Total {
        \\    fn from(count: u64) -> Total {
        \\        if count > 9 { return Self::from((count + 1) / 2); }
        \\
        \\        Total::from(count as u32)
        \\    }
        \\}
        \\
        \\impl From<&u8> for Total {
        \\    fn from(count: &u8) -> Total {
        \\        let next = 1 + *count;
        \\        if next == 0 { Total(0) } else { Total::from(&next) }
        \\    }
        \\}
        \\
        \\impl From<usize> for Total {
        \\    fn from(count: usize) -> Total {
        \\        let half = count / 2;
        \\        if count == 0 { return Total(0); }
        \\
        \\        Total::from(half + (count - half) % 7)
        \\    }
        \\}
        \\
        \\impl From<Wide> for Total {
        \\    fn from(wide: Wide) -> Total {
        \\        if wide.low == wide.high { return Total(0); }
        \\
        \\        Total::from((wide.high - wide.low) / 2)
        \\    }
        \\}
        \\
        \\impl From<i16> for Total {
        \\    fn from(count: i16) -> Total {
        \\        if count == 0 { Total(0) } else { Total::from(count as i32 as i16) }
        \\    }
        \\}
        \\
        \\impl From<&Wide> for bool {
        \\    fn from(wide: &Wide) -> bool {
        \\        if wide.low == 0 { false } else { bool::from(wide.high < 3) }
        \\    }
        \\}
        \\
        \\impl Mul<Vector> for f32 {
        \\    type Output = Vector;
        \\
        \\    fn mul(self, held: Vector) -> Vector {
        \\        Vector(held.0 * self)
        \\    }
        \\}
        \\
        \\impl From<f32> for Total {
        \\    fn from(scale: f32) -> Total {
        \\        let held = Vector(scale);
        \\        if scale > 3.0 { Total(0) } else { Total::from(scale * held) }
        \\    }
        \\}
        \\
        \\impl From<Vector> for Total {
        \\    fn from(held: Vector) -> Total {
        \\        Total(held.0 as u32)
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 15, 43 },
        .{ 21, 31 },
        .{ 30, 42 },
        .{ 39, 9 },
        .{ 53, 43 },
    });
}

test "a rust type that an import renames or takes from another file keeps its name" {
    const source =
        \\use crate::types::{Const, Folder, Interner, Kind, Ty as Type};
        \\use std::fmt::{self, Error as FmtError};
        \\use std::io;
        \\
        \\pub struct Canonicalizer {
        \\    inner: Vec<Canonicalizer>,
        \\    seen: u32,
        \\}
        \\
        \\pub struct Failure(u32);
        \\
        \\impl Folder<Interner> for Canonicalizer {
        \\    fn fold_const(&mut self, held: Const) -> Const {
        \\        if held.0 > self.seen {
        \\            return held;
        \\        }
        \\
        \\        self.fold_const(held)
        \\    }
        \\
        \\    fn fold_ty(&mut self, held: Type) -> Kind {
        \\        if held.0 > self.seen {
        \\            return held;
        \\        }
        \\
        \\        self.inner[0].fold_ty(held)
        \\    }
        \\}
        \\
        \\impl From<fmt::Error> for Failure {
        \\    fn from(error: FmtError) -> Failure {
        \\        if error == FmtError { Failure(0) } else { Failure::from(error) }
        \\    }
        \\}
        \\
        \\impl From<io::Error> for Failure {
        \\    fn from(error: std::io::Error) -> Failure {
        \\        if error.kind() == io::ErrorKind::Other { return Failure(0); }
        \\
        \\        Failure::from(FmtError)
        \\    }
        \\}
        \\
        \\impl From<(io::Error, u32)> for Failure {
        \\    fn from(error: (std::io::Error, u32)) -> Failure {
        \\        if error.1 > 3 { Failure(0) } else { Failure::from(error.0) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 18, 9 },
        .{ 26, 9 },
        .{ 32, 52 },
    });
}

test "a rust trait of the file declares the type argument that a header leaves out" {
    const source =
        \\#[derive(Clone, Copy)]
        \\pub struct Matrix(u32);
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Leaf(u32);
        \\
        \\pub trait Visit<Item = Self> {
        \\    fn visit(&self, item: Item) -> u32;
        \\}
        \\
        \\pub trait Walk<First: Clone + Copy, Second: Clone + Copy = Leaf> {
        \\    fn walk(&self, first: First, second: Second) -> u32;
        \\}
        \\
        \\impl Visit for Matrix {
        \\    fn visit(&self, item: Matrix) -> u32 {
        \\        if item.0 > 3 { self.0 } else { self.visit(item.0) }
        \\    }
        \\}
        \\
        \\impl Visit<u32> for Matrix {
        \\    fn visit(&self, item: u32) -> u32 {
        \\        if item > 3 { item } else { self.visit(item) }
        \\    }
        \\}
        \\
        \\impl Visit for Leaf {
        \\    fn visit(&self, item: Self) -> u32 {
        \\        if item.0 > 3 { self.0 } else { self.visit(item) }
        \\    }
        \\}
        \\
        \\impl Visit<u32> for Leaf {
        \\    fn visit(&self, item: u32) -> u32 {
        \\        if item > 3 { item } else { self.visit(Leaf(item)) }
        \\    }
        \\}
        \\
        \\impl Walk<u32> for Matrix {
        \\    fn walk(&self, first: u32, second: Leaf) -> u32 {
        \\        if second.0 > 3 { first } else { self.walk(first, second.0) }
        \\    }
        \\}
        \\
        \\impl Walk<u32, u32> for Matrix {
        \\    fn walk(&self, first: u32, second: u32) -> u32 {
        \\        if second > 3 { first } else { self.walk(first, second) }
        \\    }
        \\}
        \\
        \\impl Walk<u32> for Leaf {
        \\    fn walk(&self, first: u32, second: Leaf) -> u32 {
        \\        if second.0 > 3 { first } else { self.walk(first, second) }
        \\    }
        \\}
        \\
        \\pub trait Depth<Item = Self> {
        \\    fn depth(&self, level: u32) -> u32;
        \\    fn item(&self) -> Option<Item>;
        \\}
        \\
        \\pub struct Tree {
        \\    children: Vec<Tree>,
        \\}
        \\
        \\impl Depth for Tree {
        \\    fn depth(&self, level: u32) -> u32 {
        \\        if level > 9 { 0 } else { self.children[0].depth(level + 1) }
        \\    }
        \\
        \\    fn item(&self) -> Option<Tree> {
        \\        None
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 23, 37 },
        .{ 29, 41 },
        .{ 47, 40 },
        .{ 53, 42 },
        .{ 68, 35 },
    });
}

test "a rust path that spells the type argument of a trait picks the impl by itself" {
    const source =
        \\use std::ops::Mul;
        \\
        \\pub struct Total(u64);
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Vector(u32);
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Matrix(u32);
        \\
        \\pub trait Visit<Item, Context = ()> {
        \\    fn visit(&self, item: Item, context: Context) -> u32;
        \\}
        \\
        \\pub type Width = u32;
        \\
        \\impl From<u32> for Total {
        \\    fn from(count: u32) -> Total {
        \\        if count > 3 { Total(0) } else { <Total as From<u64>>::from(3) }
        \\    }
        \\}
        \\
        \\impl From<u64> for Total {
        \\    fn from(count: u64) -> Total {
        \\        if count > 3 { Total(0) } else { <Total as From<u64>>::from(3) }
        \\    }
        \\}
        \\
        \\impl From<u8> for Total {
        \\    fn from(count: u8) -> Total {
        \\        if count > 3 { Total(0) } else { <Total as From<u64>>::from(count.into()) }
        \\    }
        \\}
        \\
        \\impl Mul<Matrix> for Vector {
        \\    type Output = Vector;
        \\
        \\    fn mul(self, by: Matrix) -> Vector {
        \\        if by.0 > 3 { self } else { <Vector as Mul<u32>>::mul(self, by.0.pow(2)) }
        \\    }
        \\}
        \\
        \\impl Mul<Width> for Vector {
        \\    type Output = Vector;
        \\
        \\    fn mul(self, by: u32) -> Vector {
        \\        if by > 3 { self } else { <Vector as Mul<u32>>::mul(self, by.pow(2)) }
        \\    }
        \\}
        \\
        \\impl Visit<Matrix> for Vector {
        \\    fn visit(&self, item: Matrix, context: ()) -> u32 {
        \\        if item.0 > 3 { 0 } else { <Self as Visit<Matrix>>::visit(self, item, context) }
        \\    }
        \\}
        \\
        \\impl Visit<Matrix, u32> for Vector {
        \\    fn visit(&self, item: Matrix, context: u32) -> u32 {
        \\        if item.0 > 3 { context } else { <Self as Visit<Matrix>>::visit(self, item, ()) }
        \\    }
        \\}
        \\
        \\impl Visit<Vector, u32> for Vector {
        \\    fn visit(&self, item: Vector, by: u32) -> u32 {
        \\        if by > 3 { by } else { <Self as Visit<_, u32>>::visit(self, item, by.pow(2)) }
        \\    }
        \\}
        \\
        \\impl Visit<Vector, u8> for Vector {
        \\    fn visit(&self, item: Vector, by: u8) -> u32 {
        \\        if by > 3 { 0 } else { <Self as Visit<_, u32>>::visit(self, item, by.into()) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 25, 42 },
        .{ 47, 35 },
        .{ 53, 36 },
        .{ 65, 33 },
    });
}

test "a rust argument converts to the parameter type if the file shows every impl of the trait" {
    const source =
        \\pub struct Tree {
        \\    boxed: Option<Box<Tree>>,
        \\    kids: Vec<Tree>,
        \\}
        \\
        \\pub struct Counter(u32);
        \\pub struct Label(u32);
        \\pub struct Walker(u32);
        \\
        \\pub trait Read<Item> {
        \\    fn read(&self, item: Item) -> u32;
        \\}
        \\
        \\pub trait Visit<Item> {
        \\    fn visit(&self, item: Item) -> u32;
        \\}
        \\
        \\impl Visit<&Tree> for Walker {
        \\    fn visit(&self, item: &Tree) -> u32 {
        \\        match &item.boxed {
        \\            Some(boxed) => self.visit(boxed),
        \\            None => self.0,
        \\        }
        \\    }
        \\}
        \\
        \\impl Visit<&str> for Counter {
        \\    fn visit(&self, item: &str) -> u32 {
        \\        if item.is_empty() { self.0 } else { self.visit(&item[1..].to_string()) }
        \\    }
        \\}
        \\
        \\impl Visit<&[Tree]> for Label {
        \\    fn visit(&self, item: &[Tree]) -> u32 {
        \\        if item.is_empty() {
        \\            return self.0;
        \\        }
        \\
        \\        let tree: &Tree = &item[0];
        \\        self.visit(&tree.kids)
        \\    }
        \\}
        \\
        \\impl Read<&Tree> for Walker {
        \\    fn read(&self, item: &Tree) -> u32 {
        \\        match &item.boxed {
        \\            Some(boxed) => self.read(boxed),
        \\            None => self.0,
        \\        }
        \\    }
        \\}
        \\
        \\impl Read<&Box<Tree>> for Walker {
        \\    fn read(&self, item: &Box<Tree>) -> u32 {
        \\        match &item.boxed {
        \\            Some(boxed) => self.read(boxed),
        \\            None => self.0,
        \\        }
        \\    }
        \\}
        \\
        \\impl Read<&mut Tree> for Walker {
        \\    fn read(&self, item: &mut Tree) -> u32 {
        \\        if item.kids.is_empty() { self.0 } else { self.read(&*item) }
        \\    }
        \\}
        \\
        \\impl PartialEq<str> for Label {
        \\    fn eq(&self, other: &str) -> bool {
        \\        if other.is_empty() { self.0 == 0 } else { self.eq(&other.to_string()) }
        \\    }
        \\}
        \\
        \\impl PartialEq<String> for Label {
        \\    fn eq(&self, other: &String) -> bool {
        \\        self.0 as usize == other.len()
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 21, 28 },
        .{ 29, 46 },
        .{ 40, 9 },
        .{ 56, 28 },
    });
}

test "a macro of the file can write the impl that takes the argument without a conversion" {
    const source =
        \\pub struct Tree {
        \\    boxed: Option<Box<Tree>>,
        \\}
        \\
        \\pub struct Label(u32);
        \\pub struct Walker(u32);
        \\
        \\pub trait Visit<Item> {
        \\    fn visit(&self, item: Item) -> u32;
        \\}
        \\
        \\macro_rules! format {
        \\    ($text:expr) => {
        \\        &$text
        \\    };
        \\}
        \\
        \\macro_rules! visit_with {
        \\    ($($name:ty),*) => {
        \\        $(impl Visit<$name> for Walker {
        \\            fn visit(&self, _: $name) -> u32 {
        \\                self.0
        \\            }
        \\        })*
        \\    };
        \\}
        \\
        \\visit_with!(&Box<Tree>, &String);
        \\
        \\impl Visit<&Tree> for Walker {
        \\    fn visit(&self, item: &Tree) -> u32 {
        \\        match &item.boxed {
        \\            Some(boxed) => self.visit(boxed),
        \\            None => self.0,
        \\        }
        \\    }
        \\}
        \\
        \\impl Visit<&str> for Label {
        \\    fn visit(&self, item: &str) -> u32 {
        \\        if item.is_empty() { self.0 } else { self.visit(&item[1..]) }
        \\    }
        \\}
        \\
        \\impl Visit<&str> for Walker {
        \\    fn visit(&self, item: &str) -> u32 {
        \\        if item.is_empty() { self.0 } else { self.visit(&item.to_string()) }
        \\    }
        \\}
        \\
        \\impl Visit<String> for Walker {
        \\    fn visit(&self, item: String) -> u32 {
        \\        if item.is_empty() { self.0 } else { self.visit(format!(item)) }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{.{ 41, 46 }});
}

test "`Self` in the type of a field is the struct that declares the field" {
    const source =
        \\#[derive(Clone)]
        \\pub struct Forest {
        \\    trees: Vec<Self>,
        \\}
        \\
        \\#[derive(Clone)]
        \\pub struct Tree {
        \\    forest: Forest,
        \\    trees: Vec<Self>,
        \\}
        \\
        \\pub trait Visit<Item> {
        \\    fn visit(&self, item: Item) -> u32;
        \\}
        \\
        \\impl Visit<Vec<Self>> for Tree {
        \\    fn visit(&self, item: Vec<Self>) -> u32 {
        \\        if item.is_empty() { 0 } else { self.visit(self.forest.trees.clone()) }
        \\    }
        \\}
        \\
        \\impl Visit<Vec<Forest>> for Tree {
        \\    fn visit(&self, item: Vec<Forest>) -> u32 {
        \\        item.len() as u32
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust type can have `Copy` without a derive" {
    const source =
        \\pub struct Tree {
        \\    kids: &'static [Tree],
        \\    size: u32,
        \\}
        \\
        \\impl Clone for Tree {
        \\    fn clone(&self) -> Tree {
        \\        *self
        \\    }
        \\}
        \\
        \\impl Copy for Tree {}
        \\
        \\pub trait Eval {
        \\    fn eval(self) -> u32;
        \\}
        \\
        \\macro_rules! eval_by_size {
        \\    ($name:ty) => {
        \\        impl Eval for $name {
        \\            fn eval(self) -> u32 {
        \\                self.size
        \\            }
        \\        }
        \\    };
        \\}
        \\
        \\eval_by_size!(Tree);
        \\
        \\impl Eval for &Tree {
        \\    fn eval(self) -> u32 {
        \\        if self.size > 3 { 0 } else { self.kids[0].eval() }
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust method taken by value can be nearer than the one for a reference" {
    const source =
        \\#[derive(Clone, Copy)]
        \\pub struct Tree(pub u32);
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct Leaf(pub u32);
        \\
        \\pub type Link<'a> = &'a Tree;
        \\
        \\pub trait Visit<Item> {
        \\    fn visit(self, item: Item) -> u32;
        \\}
        \\
        \\pub trait Walk<Item> {
        \\    fn visit(&self, item: Item) -> u32
        \\    where
        \\        Self: Sized,
        \\    {
        \\        3
        \\    }
        \\}
        \\
        \\macro_rules! visit_by_value {
        \\    ($name:ty) => {
        \\        impl Visit<Leaf> for $name {
        \\            fn visit(self, item: Leaf) -> u32 {
        \\                self.0 + item.0
        \\            }
        \\        }
        \\    };
        \\}
        \\
        \\visit_by_value!(Tree);
        \\
        \\impl Visit<Leaf> for Link<'_> {
        \\    fn visit(self, item: Leaf) -> u32 {
        \\        if item.0 > 4 { return 3; }
        \\        Tree(3).visit(item)
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .rust, source);
}

test "a rust method of another trait of the file can be nearer" {
    const source =
        \\pub mod mutable {
        \\    pub struct Branch(pub u32);
        \\    pub struct Leaf(pub u32);
        \\
        \\    pub trait Visit<Item> {
        \\        fn visit(&self, item: Item) -> u32;
        \\    }
        \\
        \\    pub trait Walk<Item> {
        \\        fn visit(&mut self, item: Item) -> u32;
        \\    }
        \\
        \\    macro_rules! visit_lent {
        \\        ($name:ty) => {
        \\            impl Visit<Leaf> for $name {
        \\                fn visit(&self, item: Leaf) -> u32 {
        \\                    self.0 + item.0
        \\                }
        \\            }
        \\        };
        \\    }
        \\
        \\    visit_lent!(Branch);
        \\
        \\    impl Walk<Leaf> for Branch {
        \\        fn visit(&mut self, item: Leaf) -> u32 {
        \\            if item.0 > 4 { return 3; }
        \\            let mut branch: Branch = Branch(self.0 + 1);
        \\            branch.visit(item)
        \\        }
        \\    }
        \\}
        \\
        \\pub mod shared {
        \\    pub struct Root(pub u32);
        \\    pub struct Leaf(pub u32);
        \\
        \\    pub trait Visit<Item> {
        \\        fn visit(&self, item: Item) -> u32;
        \\    }
        \\
        \\    pub trait Walk<Item> {
        \\        fn visit(&mut self, item: Item) -> u32;
        \\    }
        \\
        \\    impl Visit<Leaf> for Root {
        \\        fn visit(&self, item: Leaf) -> u32 {
        \\            if item.0 > 4 { return 3; }
        \\            self.visit(Leaf(item.0 + 1))
        \\        }
        \\    }
        \\
        \\    impl Visit<u8> for Root {
        \\        fn visit(&self, item: u8) -> u32 {
        \\            if item > 4 { return 3; }
        \\            Root(self.0 + 1).visit(item)
        \\        }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{ .{ 49, 13 }, .{ 56, 13 } });
}

test "a rust macro of another module can be called format" {
    const source =
        \\pub mod text {
        \\    macro_rules! write_label {
        \\        ($held:expr) => {
        \\            crate::text::Label($held)
        \\        };
        \\    }
        \\
        \\    pub(crate) use write_label as format;
        \\
        \\    pub struct Label(pub u32);
        \\}
        \\
        \\pub struct Printer {
        \\    depth: u32,
        \\}
        \\
        \\pub trait Show<Item> {
        \\    fn show(&self, item: Item) -> u32;
        \\}
        \\
        \\impl Show<String> for Printer {
        \\    fn show(&self, item: String) -> u32 {
        \\        if item.is_empty() { self.depth } else { self.show(crate::text::format!(3)) }
        \\    }
        \\}
        \\
        \\impl Show<text::Label> for Printer {
        \\    fn show(&self, item: text::Label) -> u32 {
        \\        self.depth + item.0
        \\    }
        \\}
        \\
        \\impl Show<String> for text::Label {
        \\    fn show(&self, item: String) -> u32 {
        \\        if item.is_empty() { self.0 } else { self.show(std::format!("{}", &item[1..])) }
        \\    }
        \\}
        \\
        \\impl Show<u8> for text::Label {
        \\    fn show(&self, item: u8) -> u32 {
        \\        self.0 + u32::from(item)
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{.{ 35, 46 }});
}

test "a rust field picks the impl for a reference only where no impl could move it" {
    const source =
        \\pub struct Leaf(pub u32);
        \\
        \\pub struct Stem {
        \\    pub leaf: Leaf,
        \\    pub next: Box<Stem>,
        \\}
        \\
        \\pub trait Step<Item> {
        \\    fn step(self, item: Item) -> u32;
        \\}
        \\
        \\pub trait Walk<Item> {
        \\    fn walk(self, item: Item) -> u32;
        \\}
        \\
        \\impl Walk<u8> for &Leaf {
        \\    fn walk(self, item: u8) -> u32 {
        \\        let stem: Stem = made();
        \\        stem.leaf.walk(item)
        \\    }
        \\}
        \\
        \\impl Walk<u16> for &Leaf {
        \\    fn walk(self, item: u16) -> u32 {
        \\        let stem: Stem = made();
        \\        stem.next.leaf.walk(item)
        \\    }
        \\}
        \\
        \\impl Walk<u32> for &Leaf {
        \\    fn walk(self, item: u32) -> u32 {
        \\        let stem: &Stem = &made();
        \\        stem.next.leaf.walk(item)
        \\    }
        \\}
        \\
        \\impl Walk<u64> for &Leaf {
        \\    fn walk(self, item: u64) -> u32 {
        \\        let stem: &mut Stem = &mut made();
        \\        (*stem).leaf.walk(item)
        \\    }
        \\}
        \\
        \\impl Walk<usize> for &Leaf {
        \\    fn walk(self, item: usize) -> u32 {
        \\        let leaves: [Leaf; 2] = [Leaf(3), Leaf(4)];
        \\        leaves[item].walk(item)
        \\    }
        \\}
        \\
        \\impl Step<u8> for &mut Leaf {
        \\    fn step(self, item: u8) -> u32 {
        \\        let stem: &mut Stem = &mut made();
        \\        stem.leaf.step(item)
        \\    }
        \\}
        \\
        \\pub fn made() -> Stem {
        \\    loop {}
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .rust, source, &.{
        .{ 33, 9 },
        .{ 40, 9 },
        .{ 47, 9 },
    });
}
