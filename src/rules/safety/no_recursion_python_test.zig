const std = @import("std");
const assert = std.debug.assert;
const no_recursion = @import("no_recursion.zig");
const testing = @import("../testing.zig");

const node_source =
    \\class Node:
    \\    kid: "Node | None"
    \\    other: "Node | None"
    \\    kids: "list[Node]"
    \\
;

fn expect_loud(source: []const u8) !void {
    assert(source.len > 0);

    var findings = try testing.analyze(no_recursion, .python, source);
    defer findings.deinit();

    errdefer std.debug.print("{s}\n", .{source});

    try std.testing.expect(findings.count() > 0);
}

fn expect_quiet(source: []const u8) !void {
    assert(source.len > 0);

    errdefer std.debug.print("{s}\n", .{source});

    try testing.expect_quiet(no_recursion, .python, source);
}

test "TIGER-681 a display hands its element type to a loop and an index" {
    inline for (.{
        "    def walk(self):\n" ++
            "        for held in (self.kid, self.other):\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        for held in {self.kid, self.other}:\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        for held in [self.kid]:\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        for held in (self,):\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        return [held.walk() for held in [None, self.kid]]\n",
        "    def walk(self):\n" ++
            "        for held in [*self.kids]:\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        for held in [1, *self.kids]:\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        [*self.kids][0].walk()\n",
        "    def walk(self):\n" ++
            "        [None, self.kid][-1].walk()\n",
        "    def walk(self, at):\n" ++
            "        [self.kid, self.other][at].walk()\n",
        "    def walk(self):\n" ++
            "        for held in list((self.kid, self.other)):\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        for _, held in enumerate([self.kid, self.other]):\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        for held in [[self.kid, self.other], [self]][0]:\n" ++
            "            held.walk()\n",
    }) |body| {
        try expect_loud(node_source ++ body);
    }

    inline for (.{
        "    def index(self, value):\n" ++
            "        return [self, value].index(value)\n",
        "    def count(self, value):\n" ++
            "        return [self.kid, self.other].count(value)\n",
        "    def union(self, value):\n" ++
            "        return {self.kid, value}.union(value)\n",
        "    def index(self, value):\n" ++
            "        held = [self, value]\n" ++
            "        return held.index(value)\n",
        "    def walk(self, leaf):\n" ++
            "        [self.kid, leaf][-1].walk()\n",
        "    def walk(self, leaf):\n" ++
            "        [self.kid, leaf][1].walk()\n",
        "    def walk(self):\n" ++
            "        for held in [1, 2]:\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        [].walk()\n",
    }) |body| {
        try expect_quiet(node_source ++ body);
    }
}

test "TIGER-321 unpacking hands each target the type of its place" {
    inline for (.{
        "    def __init__(self, pair: \"tuple[Node, Node]\"):\n" ++
            "        self.left, self.right = pair\n" ++
            "    def walk(self):\n" ++
            "        self.right.walk()\n",
        "    def __init__(self, kids: \"list[Node]\"):\n" ++
            "        self.left, self.right, self.last = kids\n" ++
            "    def walk(self):\n" ++
            "        self.last.walk()\n",
        "    def __init__(self, first: \"Node\", second: \"Node\"):\n" ++
            "        self.first, *self.rest = 1, first, second\n" ++
            "    def walk(self):\n" ++
            "        for held in self.rest:\n" ++
            "            held.walk()\n",
        "    def __init__(self, *kids: \"Node\"):\n" ++
            "        self.first, *self.rest = kids\n" ++
            "    def walk(self):\n" ++
            "        self.first.walk()\n",
        "    def __init__(self, *kids: \"Node\"):\n" ++
            "        self.first, *self.rest = kids\n" ++
            "    def walk(self):\n" ++
            "        for held in self.rest:\n" ++
            "            held.walk()\n",
        "    def __init__(self, first: \"Node\", *rest: \"Node\"):\n" ++
            "        self.first, *self.rest = first, *rest\n" ++
            "    def walk(self):\n" ++
            "        for held in self.rest:\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        first, *rest = 1, self.other\n" ++
            "        for held in rest:\n" ++
            "            held.walk()\n",
        "    def walk(self):\n" ++
            "        *rest, last = 1, 2, self.other\n" ++
            "        last.walk()\n",
        "    def walk(self):\n" ++
            "        first, *rest = self.kids\n" ++
            "        first.walk()\n",
        "    def walk(self):\n" ++
            "        first, second, third = self.kids\n" ++
            "        third.walk()\n",
    }) |body| {
        try expect_loud(node_source ++ body);
    }

    inline for (.{
        "    def __init__(self, pair: \"tuple[Node, int]\"):\n" ++
            "        self.left, self.right = pair\n" ++
            "    def walk(self):\n" ++
            "        self.right.walk()\n",
        "    def __init__(self, first: \"Node\", leaf):\n" ++
            "        self.first, *self.rest = first, leaf\n" ++
            "    def walk(self):\n" ++
            "        for held in self.rest:\n" ++
            "            held.walk()\n",
        "    def walk(self, leaf):\n" ++
            "        first, *rest = self.kid, leaf\n" ++
            "        for held in rest:\n" ++
            "            held.walk()\n",
        "    def walk(self, leaf):\n" ++
            "        *rest, last = self.kid, leaf\n" ++
            "        last.walk()\n",
        "    def index(self, value):\n" ++
            "        first, *rest = self.kids\n" ++
            "        return rest.index(value)\n",
    }) |body| {
        try expect_quiet(node_source ++ body);
    }
}

test "TIGER-1710 a class that an import may stand in for keeps its cycles" {
    inline for (.{
        "try:\n" ++
            "    from lib import Node\n" ++
            "except ImportError:\n" ++
            "    class Node:\n" ++
            "        def __init__(self, kid):\n" ++
            "            self.kid = kid\n" ++
            "        def walk(self, n):\n" ++
            "            return Node(self).walk(n - 1)\n",
        "from lib import Node\n" ++
            "class Node:\n" ++
            "    def __init__(self, kid):\n" ++
            "        self.kid = kid\n" ++
            "    def walk(self, n):\n" ++
            "        return Node(self).walk(n - 1)\n",
        "Node = None\n" ++
            "class Node:\n" ++
            "    def walk(self, n):\n" ++
            "        return Node().walk(n - 1)\n",
        "try:\n" ++
            "    from lib import Node\n" ++
            "except ImportError:\n" ++
            "    class Node:\n" ++
            "        def walk(self, held):\n" ++
            "            if isinstance(held, Node):\n" ++
            "                return held.walk(held)\n",
    }) |body| {
        try expect_loud(body);
    }

    inline for (.{
        "class Node:\n" ++
            "    def walk(self, n):\n" ++
            "        return Node().walk(n - 1)\n" ++
            "from lib import Node\n",
        "import lib\n" ++
            "class Node:\n" ++
            "    def walk(self, n):\n" ++
            "        return lib.Node().walk(n - 1)\n",
    }) |body| {
        try expect_quiet(body);
    }
}

test "TIGER-836 only a call that can reach the file keeps an earlier definition" {
    inline for (.{
        "def f(n):\n" ++
            "    return g(n)\n" ++
            "def g(n):\n" ++
            "    return f(n - 1)\n" ++
            "class Box:\n" ++
            "    value = f(3)\n" ++
            "def g(n):\n" ++
            "    return n\n",
        "def f(n):\n" ++
            "    return g(n)\n" ++
            "def g(n):\n" ++
            "    return f(n - 1)\n" ++
            "@(lambda held: f(3) or held)\n" ++
            "def h(n):\n" ++
            "    return n\n" ++
            "def g(n):\n" ++
            "    return n\n",
    }) |body| {
        try expect_loud(body);
    }

    inline for (.{
        "def f(n):\n" ++
            "    return g(n)\n" ++
            "def g(n):\n" ++
            "    return f(n - 1)\n" ++
            "print(\"loading\")\n" ++
            "def g(n):\n" ++
            "    return n\n",
        "import logging\n" ++
            "def f(n):\n" ++
            "    return g(n)\n" ++
            "def g(n):\n" ++
            "    return f(n - 1)\n" ++
            "logger = logging.getLogger(\"x\")\n" ++
            "logger.info(\"loading\")\n" ++
            "def g(n):\n" ++
            "    return n\n",
    }) |body| {
        try expect_quiet(body);
    }
}

test "TIGER-320 a callback is followed through every import that reaches the call" {
    inline for (.{
        "try:\n" ++
            "    from functools import reduce\n" ++
            "except ImportError:\n" ++
            "    from six.moves import reduce\n" ++
            "def walk(total, node):\n" ++
            "    return reduce(walk, node.kids, total)\n",
        "try:\n" ++
            "    import functools\n" ++
            "except ImportError:\n" ++
            "    functools = None\n" ++
            "def walk(total, node):\n" ++
            "    return functools.reduce(walk, node.kids, total)\n",
        "import sys\n" ++
            "if sys.version_info[0] == 3:\n" ++
            "    from functools import reduce\n" ++
            "else:\n" ++
            "    from compat import reduce\n" ++
            "def walk(total, node):\n" ++
            "    return reduce(walk, node.kids, total)\n",
        "try:\n" ++
            "    from itertools import imap as map\n" ++
            "except ImportError:\n" ++
            "    pass\n" ++
            "def walk(node):\n" ++
            "    return list(map(walk, node.kids))\n",
        "def walk(total, node):\n" ++
            "    try:\n" ++
            "        from functools import reduce as fold\n" ++
            "    except ImportError:\n" ++
            "        from six.moves import reduce as fold\n" ++
            "    return fold(walk, node.kids, total)\n",
        "import itertools\n" ++
            "def walk(total, node):\n" ++
            "    return list(itertools.accumulate(node.kids, walk, initial=total))\n",
        "from itertools import accumulate as running\n" ++
            "def walk(total, node):\n" ++
            "    return list(running(node.kids, func=walk))\n",
        "try:\n" ++
            "    from functools import partial\n" ++
            "except ImportError:\n" ++
            "    partial = None\n" ++
            "def walk(n):\n" ++
            "    return partial(walk, n - 1)()\n",
    }) |body| {
        try expect_loud(body);
    }

    inline for (.{
        "from compat import reduce\n" ++
            "def walk(total, node):\n" ++
            "    return reduce(walk, node.kids, total)\n",
        "from .functools import reduce\n" ++
            "def walk(total, node):\n" ++
            "    return reduce(walk, node.kids, total)\n",
        "import itertools\n" ++
            "def walk(total, node):\n" ++
            "    return list(itertools.accumulate(walk, node.kids))\n",
        "def reduce(first, second, third):\n" ++
            "    return third\n" ++
            "def walk(total, node):\n" ++
            "    return reduce(walk, node.kids, total)\n",
        "def walk(reduce, node):\n" ++
            "    return reduce(walk, node.kids)\n",
    }) |body| {
        try expect_quiet(body);
    }
}

test "TIGER-1890 a call of a python module follows no callback" {
    inline for (.{ "bisect", "functools", "heapq", "itertools" }) |module| {
        try expect_quiet("import " ++ module ++ " as held\n" ++
            "def walk(node):\n" ++
            "    return held(walk, node)\n");
    }

    try expect_loud("try:\n" ++
        "    from functools import reduce as fold\n" ++
        "except ImportError:\n" ++
        "    import itertools as fold\n" ++
        "def walk(total, node):\n" ++
        "    return fold(walk, node.kids, total)\n");
}

test "TIGER-691 a wrapper reads only the rebindings its branch can reach" {
    inline for (.{
        "def f(fn):\n" ++
            "    original = fn\n" ++
            "    def wrap_once(value):\n" ++
            "        return original(value)\n" ++
            "    fn = wrap_once\n" ++
            "    original = fn\n" ++
            "    def wrap_twice(value):\n" ++
            "        return original(value)\n" ++
            "    fn = wrap_twice\n" ++
            "    return fn\n",
    }) |body| {
        try expect_loud(body);
    }

    inline for (.{
        "def f(fn, verbose):\n" ++
            "    if verbose:\n" ++
            "        original = fn\n" ++
            "        def wrap_verbose(value):\n" ++
            "            return original(value)\n" ++
            "        fn = wrap_verbose\n" ++
            "        return fn\n" ++
            "    original = fn\n" ++
            "    def wrap(value):\n" ++
            "        return original(value)\n" ++
            "    fn = wrap\n" ++
            "    return fn\n",
        "def f(fn, verbose):\n" ++
            "    if verbose:\n" ++
            "        original = fn\n" ++
            "        def wrap_verbose(value):\n" ++
            "            return original(value)\n" ++
            "        fn = wrap_verbose\n" ++
            "        raise ValueError(fn)\n" ++
            "    original = fn\n" ++
            "    def wrap(value):\n" ++
            "        return original(value)\n" ++
            "    return wrap\n",
        "def f(fn):\n" ++
            "    try:\n" ++
            "        original = fn\n" ++
            "        def wrap_fast(value):\n" ++
            "            return original(value)\n" ++
            "        fn = wrap_fast\n" ++
            "    except ImportError:\n" ++
            "        original = fn\n" ++
            "        def wrap_slow(value):\n" ++
            "            return original(value)\n" ++
            "        fn = wrap_slow\n" ++
            "    return fn\n",
    }) |body| {
        try expect_quiet(body);
    }
}
