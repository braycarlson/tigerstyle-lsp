const testing = @import("../testing.zig");
const no_dynamic_alloc = @import("no_dynamic_alloc.zig");
const expect_count = no_dynamic_alloc.expect_count;
const expect_count_at = no_dynamic_alloc.expect_count_at;

test "python initialization hooks and Django AppConfig ready are initialization" {
    const quiet = "class Item:\n    def __new__(cls):\n        return [1]\n\n" ++
        "    def __post_init__(self):\n        self.items = [1]\n\n" ++
        "    def __init_subclass__(cls):\n        cls.items = [1]\n\n" ++
        "    def __set_name__(self, owner, name):\n        self.names = [name]\n\n" ++
        "    def model_post_init(self, context):\n        self.items = [1]\n\n\n" ++
        "class OrdersConfig(AppConfig):\n    def ready(self):\n        self.items = [1]\n";

    const loud = "class Worker:\n    def ready(self):\n        return [1]\n";

    try testing.expect_quiet(no_dynamic_alloc, .python, quiet);
    try expect_count(.python, loud, 1);
}

test "TIGER-454 a slice after a link that returns no queryset copies" {
    const quiet =
        \\def work(item_set):
        \\    a = Guide.objects.db_manager("replica").in_pk_order()[:10]
        \\    b = Item.objects.all()[:10][:5]
        \\    c = (Item.objects.defer("name").reverse())[:5]
        \\    d = Item.objects.union(item_set)[:5]
        \\    return a, b, c, d
        \\
    ;

    const loud =
        \\def work(sql, pk):
        \\    a = Item.objects.get(pk=pk).name[:10]
        \\    b = Item.objects.first().name[:20]
        \\    c = Item.objects.all()[0].name[:10]
        \\    d = Item.objects.raw(sql)[:10]
        \\    e = Item.objects.get(pk=pk).name.split(",")[:3]
        \\    f = (Item.objects.all()[0])[:2]
        \\    return a, b, c, d, e, f
        \\
    ;

    try testing.expect_quiet(no_dynamic_alloc, .python, quiet);
    try expect_count(.python, loud, 7);
}

test "python container methods require container arity and skip querysets and modules" {
    const quiet = "import cv2\nimport mod\nimport pkg.sub\n\n\n" ++
        "def work(Row, rows, a, b, self):\n" ++
        "    Row.objects.filter(pk=1).update(name=\"b\")\n" ++
        "    Row.objects.exclude(active=False).update(name=\"b\")\n" ++
        "    Row.objects.all().update(name=\"b\")\n" ++
        "    self.get_queryset().update(name=\"b\")\n" ++
        "    qs = Row.objects.filter(pk=1)\n" ++
        "    qs.update(name=\"b\")\n" ++
        "    cv2.add(a, b)\n    cv2.add(a)\n    mod.update(a)\n    pkg.sub.update(a)\n" ++
        "    rows.add(name=\"a\")\n    rows.add()\n    rows.extend(1, 2)\n" ++
        "    rows.append()\n    rows.append(1, 2)\n    rows.insert(1)\n" ++
        "    rows.insert(0, 1, 2)\n    rows.update()\n";

    const loud = "import os\nimport sys\n\n\ndef work(items, more, seen, mapping, x):\n" ++
        "    items.append(x)\n    items.extend(more)\n    items.insert(0, x)\n" ++
        "    seen.add(x)\n    mapping.update(more)\n    mapping.update(key=1)\n" ++
        "    os.environ.update(mapping)\n    sys.path.append(x)\n";

    try testing.expect_quiet(no_dynamic_alloc, .python, quiet);
    try expect_count(.python, loud, 8);
}

test "python deque left-growth, heapq, bisect, and copy functions report" {
    const direct = "import bisect\nimport copy\nimport heapq\n\n\ndef work(rows, more, row):\n" ++
        "    rows.appendleft(row)\n    rows.extendleft(more)\n    heapq.heappush(rows, row)\n" ++
        "    bisect.insort(rows, row)\n    bisect.insort_left(rows, row)\n" ++
        "    bisect.insort_right(rows, row)\n    a = copy.copy(rows)\n" ++
        "    b = copy.deepcopy(rows)\n    return a, b\n";

    const renamed = "import bisect as bi\nimport copy as cp\nimport heapq as hq\n" ++
        "from bisect import insort as insert_sorted, insort_left as ins_l\n" ++
        "from bisect import insort_right as ins_r\n" ++
        "from copy import copy as shallow, deepcopy as dc\n" ++
        "from heapq import heappush as push\n\n\ndef work(rows, row):\n" ++
        "    hq.heappush(rows, row)\n    push(rows, row)\n    bi.insort(rows, row)\n" ++
        "    insert_sorted(rows, row)\n    ins_l(rows, row)\n    ins_r(rows, row)\n" ++
        "    a = cp.copy(rows)\n    b = cp.deepcopy(rows)\n    c = shallow(rows)\n" ++
        "    d = dc(rows)\n    return a, b, c, d\n";

    const quiet = "import heapq\nimport mod\nimport shutil\n" ++
        "from myapp import deepcopy, heappush, insort, insort_left, insort_right\n" ++
        "from shutil import copy\n\n\ndef work(rows, more, row, src, dst):\n" ++
        "    rows.appendleft()\n    rows.appendleft(1, 2)\n    rows.appendleft(item=row)\n" ++
        "    rows.extendleft()\n    rows.extendleft(1, 2)\n    rows.extendleft(items=more)\n" ++
        "    mod.appendleft(row)\n    mod.extendleft(more)\n    shutil.copy(src, dst)\n" ++
        "    copy(src, dst)\n    deepcopy(rows)\n    heappush(rows, row)\n" ++
        "    insort(rows, row)\n    insort_left(rows, row)\n    insort_right(rows, row)\n" ++
        "    heapq.heappushpop(rows, row)\n";

    try expect_count(.python, direct, 8);
    try expect_count(.python, renamed, 10);
    try testing.expect_quiet(no_dynamic_alloc, .python, quiet);
}

test "python renamed imports report for stdlib allocators and stay quiet for other modules" {
    const loud = "import builtins as b\nimport collections as c\n" ++
        "from builtins import dict as d, list as mklist\n" ++
        "from collections import Counter as C, OrderedDict as OD\n" ++
        "from collections import defaultdict as dd, deque as queue\n\nmake = queue\n\n\n" ++
        "def work(rows, names):\n    a = queue(rows)\n    b1 = dd(list)\n" ++
        "    b2 = dd.fromkeys(names)\n    c1 = C(rows)\n    c2 = OD()\n" ++
        "    d1 = c.deque(rows)\n    d2 = c.defaultdict(list)\n    d3 = c.Counter(rows)\n" ++
        "    d4 = c.OrderedDict()\n    d5 = c.OrderedDict.fromkeys(names)\n" ++
        "    e1 = mklist(rows)\n    e2 = d()\n    e3 = d.fromkeys(names)\n" ++
        "    f1 = b.list(rows)\n    f2 = b.dict.fromkeys(names)\n    g1 = make(rows)\n" ++
        "    return a, b1, b2, c1, c2, d1, d2, d3, d4, d5, e1, e2, e3, f1, f2, g1\n";

    const quiet = "import collections.abc as cabc\nimport myapp as collections\n" ++
        "import other as c\nfrom .collections import deque as rel_deque\n" ++
        "from myapp import Counter, OrderedDict, defaultdict, deque, list\n\n\n" ++
        "def local_deque(rows):\n    return rows\n\n\ndef work(rows):\n" ++
        "    a = deque(rows)\n    b = defaultdict(int)\n    c1 = Counter(rows)\n" ++
        "    d = OrderedDict()\n    e = list(rows)\n    f = collections.deque(rows)\n" ++
        "    g = c.deque(rows)\n    h = rel_deque(rows)\n    i = cabc.deque(rows)\n" ++
        "    j = local_deque(rows)\n    return a, b, c1, d, e, f, g, h, i, j\n";

    try expect_count(.python, loud, 16);
    try testing.expect_quiet(no_dynamic_alloc, .python, quiet);
}

test "python raise diagnostic messages and their immediate local bindings stay quiet" {
    const quiet = "def check(count, names, rows, err):\n    if count <= 0:\n" ++
        "        raise ValueError(f'count must be positive: {count}')\n    if count == 1:\n" ++
        "        raise ValueError('bad count: %s' % count)\n    if count == 2:\n" ++
        "        raise ValueError('bad count: {}'.format(count))\n    if count == 3:\n" ++
        "        raise ValueError('bad: ' + str(count))\n    if count == 4:\n" ++
        "        raise ValidationError({'count': 'a', 'items': ['x']})\n    if count == 5:\n" ++
        "        raise ValueError(', '.join(names))\n    if count == 6:\n" ++
        "        message = f'bad: {count}'\n        raise ValueError(message)\n" ++
        "    if count == 7:\n        errors: dict[str, str] = {'count': f'bad: {count}'}\n" ++
        "        raise ValidationError(errors)\n    if count == 8:\n" ++
        "        message = 'bad: {}'.format(count)\n" ++
        "        raise ValueError(message) from err\n    if count == 9:\n" ++
        "        errors = {\n            'count': 'a',\n        }\n\n" ++
        "        raise ValidationError(errors)\n    return rows\n";

    const loud = "def work(self, count, rows, name):\n    msg = f'hello {name}'\n" ++
        "    rows.append(msg)\n    data = {'a': 1}\n    unused = f'unused: {count}'\n" ++
        "    if count <= 0:\n        self.message = f'bad: {count}'\n" ++
        "        raise ValueError(self.message)\n    try:\n        escaped = f'bad: {count}'\n" ++
        "        raise ValueError(escaped)\n    except ValueError:\n" ++
        "        return escaped, data, unused\n";

    const global_loud = "message = ''\n\n\ndef fail(count):\n    global message\n" ++
        "    message = f'bad: {count}'\n    raise ValueError(message)\n";

    const nonlocal_loud = "def outer(count):\n    message = ''\n\n    def fail():\n" ++
        "        nonlocal message\n        message = f'bad: {count}'\n" ++
        "        raise ValueError(message)\n\n    return fail\n";

    const separated_loud = "def fail(count):\n    message = f'bad: {count}'\n" ++
        "    log(message)\n    raise ValueError(message)\n";

    const unused_before_raise = "def fail(count):\n    message = f'bad: {count}'\n" ++
        "    raise ValueError('constant')\n";

    try testing.expect_quiet(no_dynamic_alloc, .python, quiet);
    try expect_count(.python, loud, 6);
    try expect_count(.python, global_loud, 1);
    try expect_count(.python, nonlocal_loud, 1);
    try expect_count(.python, separated_loud, 1);
    try expect_count(.python, unused_before_raise, 1);
}

test "python list targets in for headers and comprehensions are quiet" {
    const quiet = "async def work(rows, ctx):\n    total = 0\n    for [a, b] in rows:\n" ++
        "        total += a + b\n    for a, [b, c] in rows:\n        total += a + b + c\n" ++
        "    for [a, b], c in rows:\n        total += a + b + c\n    for [[a, b], c] in rows:\n" ++
        "        total += a + b + c\n    async for [a, b] in rows:\n        total += a + b\n" ++
        "    total += sum(a for [a, b] in rows)\n    [x, [y, z]] = rows\n" ++
        "    ([p, q], r) = rows\n    with ctx() as [u, v]:\n        total += u + v\n" ++
        "    del [x, y]\n    return total, z, p, q, r\n";

    const loud = "def work(value, values, rows, allowed):\n    hit = [value] in values\n" ++
        "    total = sum(a for [a, b] in rows if [a] in allowed)\n" ++
        "    for item in [value, allowed]:\n        hit = item\n    return hit, total\n";

    try testing.expect_quiet(no_dynamic_alloc, .python, quiet);
    try expect_count(.python, loud, 3);
}

test "python bytes literal concatenation reports" {
    const loud = "def work(name):\n    a = name + b\"x\"\n    name += b\"x\"\n" ++
        "    b = b\"x\" + name\n    c = name + rb\"x\"\n    return a, b, c\n";

    try expect_count(.python, loud, 4);
}

test "django admin action queryset and related manager updates are quiet" {
    const quiet = "from django.contrib import admin\nfrom django.db import models\n\n\n" ++
        "class Order(models.Model):\n    tags = models.ManyToManyField(\"Tag\")\n\n\n" ++
        "class LineItem(models.Model):\n    order = models.ForeignKey(\n" ++
        "        Order, on_delete=models.CASCADE, related_name=\"items\",\n    )\n" ++
        "\n\nclass Note(models.Model):\n" ++
        "    order = models.ForeignKey(Order, on_delete=models.CASCADE)\n\n\n" ++
        "class OrderAdmin(admin.ModelAdmin):\n    actions = [\"archive\", \"mark_done\"]\n\n" ++
        "    def archive(self, request, queryset):\n        queryset.update(active=False)\n\n" ++
        "    def mark_done(self, request, selected):\n        selected.update(done=True)\n\n" ++
        "    @admin.action(description=\"Reset\")\n    def reset(self, request, qs):\n" ++
        "        alias = qs\n        alias.update(count=0)\n\n\n" ++
        "def publish(modeladmin, request, queryset):\n    queryset.update(published=True)\n\n\n" ++
        "def ship(order):\n    order.items.update(shipped=True)\n" ++
        "    order.note_set.update(read=True)\n    order.tags.update(active=True)\n" ++
        "    Order._default_manager.update(active=False)\n" ++
        "    rel = order.items\n    rel.update(shipped=True)\n";

    const loud = "def work(items, mapping, order):\n    items.update(shipped=True)\n" ++
        "    mapping.update(key=1)\n    order.meta.update(shipped=True)\n\n\n" ++
        "def typed_dict(self, request, queryset: dict):\n    queryset.update(active=False)\n";

    try testing.expect_quiet(no_dynamic_alloc, .python, quiet);
    try expect_count(.python, loud, 4);
}

test "TIGER-448 a constant collection in parentheses allocates nothing" {
    try expect_count(.python,
        \\def work(x, first):
        \\    for y in ([1, 2, 3]):
        \\        use(y)
        \\
        \\    if x in ((["a", "b"])):
        \\        return x not in ({"a", "b"})
        \\
        \\    return x in (
        \\        ["a"]  # letters
        \\    )
        \\
    , 0);

    try expect_count(.python,
        \\def work(x, first):
        \\    a = x in ([first, 1])
        \\    b = x in (["a"] + first)
        \\    c = x in (["a"], first)
        \\    return a, b, c, check(["a"])
        \\
    , 4);
}

test "TIGER-451 ready of a class that derives from AppConfig is initialization" {
    try expect_count(.python,
        \\from django.apps import AppConfig as Config
        \\
        \\class BaseConfig(Config):
        \\    pass
        \\
        \\class OrdersConfig(BaseConfig):
        \\    def ready(self):
        \\        self.handlers = []
        \\
        \\class BillingConfig(Config):
        \\    def ready(self):
        \\        self.handlers = []
        \\
    , 0);

    try expect_count(.python,
        \\class Worker(Thread):
        \\    def ready(self):
        \\        self.handlers = []
        \\
        \\class AppConfig:
        \\    def ready(self):
        \\        self.handlers = []
        \\
    , 2);
}

test "TIGER-455 a lambda in a parameter default builds its collection when called" {
    try expect_count(.python,
        \\def work(key=lambda: [1], pick=lambda rows: rows[1:]):
        \\    return key, pick
        \\
        \\class Table:
        \\    def method(self, key=lambda: {}):
        \\        return key
        \\
        \\BUILD = lambda key=lambda: [1]: key()
        \\
    , 4);
}

test "TIGER-1720 a default runs in the scope around its function" {
    try expect_count(.python,
        \\BUILD = lambda rows=list(): rows
        \\LABEL = lambda label=f"{NAME}!": label
        \\
        \\def build_table(count):
        \\    return [step for step in range(count)]
        \\
        \\def lookup(key, table=[1, 2], other=list(range(4)), third=build_table(4)):
        \\    return table, other, third
        \\
        \\class Table:
        \\    def __init__(self):
        \\        self.first = lambda rows=[]: rows
        \\        self.build = lambda rows=[]: rows
        \\
        \\    def method(self, *, rows=dict()):
        \\        return rows
        \\
    , 0);

    try expect_count(.python,
        \\def work():
        \\    def inner(rows=[]):
        \\        return rows
        \\
        \\    return inner, lambda rows=list(): rows
        \\
    , 2);
}

test "TIGER-1766 a function of an imported module path is no container method" {
    try expect_count(.python,
        \\import os
        \\from os import path
        \\from os import path as osp
        \\
        \\def work(name, parts):
        \\    a = os.path.split(name)
        \\    b = path.split(name)
        \\    c = osp.split(name)
        \\    d = os.path.join(*parts)
        \\    return a, b, c, d
        \\
    , 0);

    try expect_count(.python,
        \\import os
        \\
        \\def work(name, box):
        \\    return name.split("a"), os.environ.copy(), box.path.split("a")
        \\
    , 3);
}

test "TIGER-1720 the annotations of a nested signature build no collection" {
    const annotated = "def work(rows):\n    def each(row: Callable[[int], str], " ++
        "*rest: Callable[[], int]) -> Callable[[], int]:\n" ++
        "        return row\n\n    return each(rows)\n";

    const defaulted = "def work(rows):\n    def each(row: Callable[[int], str] = [1]) -> int:\n" ++
        "        return row\n\n    return each(rows)\n";

    try testing.expect_quiet(no_dynamic_alloc, .python, annotated);
    try testing.expect_anchors(no_dynamic_alloc, .python, defaulted, &.{.{ 2, 42 }});
}
