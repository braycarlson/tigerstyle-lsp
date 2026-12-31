const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const django_unordered_slice = @import("django_unordered_slice.zig");
const languages = @import("../../linter.zig").languages;
const testing = @import("../testing.zig");
const Imports = @import("../../linter.zig").Imports;
const Language = scylla.Language;
const Sink = scylla.rule.Sink;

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
        .code = django_unordered_slice.rule.code,
        .diagnostics = &diagnostics,
        .file = scylla.FileID.of(0),
        .fixable = true,
        .fixes = &fixture.harness.fixes,
        .lines = &fixture.harness.lines,
        .rule_index = 0,
        .severity = django_unordered_slice.rule.severity,
        .suppressions = &fixture.harness.suppressions,
    });

    django_unordered_slice.run(&fixture.context, &sink);

    return diagnostics.count();
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(django_unordered_slice, language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "an unordered Django queryset slice or paginator is reported" {
    const direct = "def recent(user):\n    return Order.objects.filter(user=user)[:10]\n";

    const local = "def recent(user):\n    orders = Order.objects.filter(user=user)\n    return " ++
        "orders[:10]\n";

    const cleared = "def recent(user):\n    return Order.objects.filter(user=user).order_by()[:1" ++
        "0]\n";

    const paged = "def page(user):\n    return Paginator(Order.objects.filter(user=user), 25)\n";

    try testing.expect_anchors(django_unordered_slice, .python, direct, &.{.{ 2, 43 }});
    try testing.expect_anchors(django_unordered_slice, .python, local, &.{.{ 3, 18 }});
    try testing.expect_anchors(django_unordered_slice, .python, cleared, &.{.{ 2, 54 }});
    try testing.expect_anchors(django_unordered_slice, .python, paged, &.{.{ 2, 12 }});
}

test "an ordered queryset, custom manager method, or Meta.ordering model is quiet" {
    const ordered = "def recent(user):\n    return Order.objects.filter(user=user).order_by(\"-c" ++
        "reated_at\")[:10]\n";

    const custom = "def recent(user):\n    return Order.objects.filter(user=user).oldest_first()" ++
        "[:10]\n";

    const meta = "class Order(models.Model):\n    class Meta:\n        ordering = [\"id\"]\n\n\n" ++
        "def recent(user):\n    return Order.objects.filter(user=user)[:10]\n";

    try testing.expect_quiet(django_unordered_slice, .python, ordered);
    try testing.expect_quiet(django_unordered_slice, .python, custom);
    try testing.expect_quiet(django_unordered_slice, .python, meta);
}

test "same-file inherited Meta, annotated ordering, and ordered manager stay quiet" {
    const abstract_base = "class Base(models.Model):\n    class Meta:\n        abstract = True\n" ++
        "        ordering = [\"pk\"]\n\n\nclass Order(Base):\n    total = " ++
        "models.IntegerField()\n\n\ndef recent():\n    return Order.objects.all()[:10]\n";

    const inline_base = "class Base(models.Model): class Meta: abstract = True; ordering = " ++
        "[\"pk\"]\n\n\nclass Order(Base):\n    total = models.IntegerField()\n\n\ndef " ++
        "recent():\n    return Order.objects.all()[:10]\n";

    const meta_subclass = "class Base(models.Model):\n    class Meta:\n        abstract = True\n" ++
        "        ordering = [\"pk\"]\n\n\nclass Order(Base):\n    class Meta(Base.Meta):\n      " ++
        "  db_table = \"orders\"\n\n\ndef recent():\n    return Order.objects.all()[:10]\n";

    const annotated_meta = "class Order(models.Model):\n    class Meta:\n        ordering: " ++
        "list[str] = [\"pk\"]\n\n\ndef recent():\n    return Order.objects.all()[:10]\n";

    const ordered_manager = "class OrderedManager(models.Manager):\n    def " ++
        "get_queryset(self):\n        return super().get_queryset().order_by(\"pk\")\n\n\nclass " ++
        "Order(models.Model):\n    objects = OrderedManager()\n\n\ndef recent():\n    return " ++
        "Order.objects.all()[:10]\ndef recent_default():\n    return Order._default_manager.all(" ++
        ")[:10]\n";

    const base_manager_still_reports = "class OrderedManager(models.Manager):\n    def " ++
        "get_queryset(self):\n        return super().get_queryset().order_by(\"pk\")\n\n\nclass " ++
        "Order(models.Model):\n    objects = OrderedManager()\n\n\ndef recent():\n    return " ++
        "Order._base_manager.all()[:10]\n";

    const cleared_meta_reports = "class Base(models.Model):\n    class Meta:\n        ordering " ++
        "= [\"pk\"]\n\n\nclass Order(Base):\n    class Meta:\n        ordering = []\n\n\ndef " ++
        "recent():\n    return Order.objects.all()[:10]\n";

    try testing.expect_quiet(django_unordered_slice, .python, abstract_base);
    try testing.expect_quiet(django_unordered_slice, .python, inline_base);
    try testing.expect_quiet(django_unordered_slice, .python, meta_subclass);
    try testing.expect_quiet(django_unordered_slice, .python, annotated_meta);
    try testing.expect_quiet(django_unordered_slice, .python, ordered_manager);
    try expect_count(.python, base_manager_still_reports, 1);
    try expect_count(.python, cleared_meta_reports, 1);
}

test "cross-file model ordering, re-exports, unique fields, and missing imports" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "core");
    try temporary.dir.createDirPath(io, "shop/models");
    try temporary.dir.writeFile(io, .{ .sub_path = "core/__init__.py", .data = "" });

    try temporary.dir.writeFile(io, .{
        .sub_path = "core/models.py",
        .data = "class AbstractOrdered(models.Model):\n    class Meta:\n        abstract = " ++
            "True\n        ordering = [\"pk\"]\n",
    });

    try temporary.dir.writeFile(io, .{ .sub_path = "shop/__init__.py", .data = "" });

    try temporary.dir.writeFile(io, .{
        .sub_path = "shop/models/__init__.py",
        .data = "from .order import (\n    InheritedOrder,\n    ManagedOrder,\n    " ++
            "OrderedOrder,\n    PlainOrder,\n)\n",
    });

    try temporary.dir.writeFile(io, .{
        .sub_path = "shop/models/order.py",
        .data = "from core.models import AbstractOrdered\n\n\nclass OrderedManager(models.Manage" ++
            "r):\n    def get_queryset(self):\n        return super().get_queryset().order_by(\"" ++
            "pk\")\n\n\nclass OrderedOrder(models.Model):\n    class Meta:\n        ordering = " ++
            "[\"pk\"]\n\n\nclass InheritedOrder(AbstractOrdered):\n    total = " ++
            "models.IntegerField()\n\n\nclass ManagedOrder(models.Model):\n    objects = " ++
            "OrderedManager()\n\n\nclass PlainOrder(models.Model):\n    slug = " ++
            "models.SlugField(unique=True)\n    total = models.IntegerField()\n",
    });

    try temporary.dir.writeFile(io, .{ .sub_path = "shop/views.py", .data = "" });

    const gpa = std.testing.allocator;

    const views_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "shop",
        "views.py",
    });

    defer gpa.free(views_path);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    const ordered_views = "from shop.models import OrderedOrder, InheritedOrder, ManagedOrder\n" ++
        "from .models import PlainOrder\nimport shop.models as models\nfrom missing_app.models " ++
        "import MissingOrder\n\n\nclass OrderedListView(ListView):\n    model = OrderedOrder\n  " ++
        "  paginate_by = 25\n\n\nclass MissingListView(ListView):\n    model = MissingOrder\n   " ++
        " paginate_by = 25\n\n\ndef ok(slug):\n    a = OrderedOrder.objects.all()[:10]\n    b = " ++
        "InheritedOrder.objects.all()[:10]\n    c = ManagedOrder.objects.all()[:10]\n    d = " ++
        "models.OrderedOrder.objects.all()[:10]\n    e = MissingOrder.objects.all()[:10]\n    f " ++
        "= PlainOrder.objects.filter(slug=slug)[:1]\n    return (a, b, c, d, e, f)\n";

    const unordered_views = "from shop.models import PlainOrder, OrderedOrder\nimport " ++
        "shop.models as models\n\n\nclass PlainListView(ListView):\n    model = PlainOrder\n    " ++
        "paginate_by = 25\n\n\ndef bad():\n    a = PlainOrder.objects.all()[:10]\n    b = " ++
        "models.PlainOrder.objects.filter(total=0)[:10]\n    c = OrderedOrder.objects.all().orde" ++
        "r_by()[:10]\n    return (a, b, c)\n";

    const quiet_count = try analyze_python_at_path(
        &.{ .path = views_path, .source = ordered_views },
        &imports,
    );

    const bad_count = try analyze_python_at_path(
        &.{ .path = views_path, .source = unordered_views },
        &imports,
    );

    try std.testing.expectEqual(@as(u32, 0), quiet_count);
    try std.testing.expectEqual(@as(u32, 4), bad_count);
}

test "slices whose order cannot matter stay quiet" {
    const unique_pk = "def single(key):\n    a = Order.objects.filter(pk=key)[:1]\n    b = " ++
        "Order.objects.filter(id=key)[:1]\n    c = Subquery(\n        Order.objects.filter(pk=Ou" ++
        "terRef(\"order_id\")).values(\"total\")[:1]\n    )\n    return (a, b, c)\n";

    const unique_field = "class Order(models.Model):\n    slug = models.SlugField(unique=True)\n" ++
        "    code = models.CharField(max_length=16, primary_key=True)\n    total = " ++
        "models.IntegerField()\n\n\ndef single(slug, code):\n    a = Order.objects.filter(slug=s" ++
        "lug)[:1]\n    b = Order.objects.filter(code=code)[:1]\n    return (a, b)\n";

    const exists_count_none = "def checks():\n    a = Order.objects.filter(total=0)[:5].exists()" ++
        "\n    b = Order.objects.filter(total=0)[:5].count()\n    c = (Order.objects.filter(tota" ++
        "l=0)[:5]).exists()\n    d = Order.objects.none()[:5]\n    return (a, b, c, d)\n";

    const batch_delete = "def purge():\n    keys = Order.objects.filter(total=0).values(\"pk\")[" ++
        ":1000]\n    Order.objects.filter(pk__in=keys).delete()\n\n\ndef purge_loop():\n    " ++
        "while True:\n        keys = list(\n            Order.objects.filter(total=0).values_lis" ++
        "t(\"pk\", flat=True)[:1000]\n        )\n        if not keys:\n            break\n      " ++
        "  Order.objects.filter(pk__in=keys).delete()\n\n\ndef purge_walrus():\n    while keys " ++
        ":= Order.objects.filter(total=0).values(\"pk\")[:1000]:\n        " ++
        "Order.objects.filter(pk__in=keys).delete()\n";

    const non_unique_still_reports = "class Order(models.Model):\n    total = " ++
        "models.IntegerField()\n\n\ndef bad(keys):\n    a = Order.objects.filter(total=0)[:1]\n " ++
        "   b = Order.objects.filter(pk__in=keys)[:1]\n    return (a, b)\n";

    try testing.expect_quiet(django_unordered_slice, .python, unique_pk);
    try testing.expect_quiet(django_unordered_slice, .python, unique_field);
    try testing.expect_quiet(django_unordered_slice, .python, exists_count_none);
    try testing.expect_quiet(django_unordered_slice, .python, batch_delete);
    try expect_count(.python, non_unique_still_reports, 2);
}

test "missed unordered slice, paginator, manager, binding, and ListView forms report" {
    const keyword_paginator = "def page():\n    a = Paginator(object_list=Order.objects.all(), " ++
        "per_page=25)\n    b = Paginator(per_page=25, object_list=Order.objects.all())\n    " ++
        "return (a, b)\n";

    const parenthesised = "def recent():\n    return (Order.objects.all())[:10]\n";

    const other_managers = "class Order(models.Model):\n    total = models.IntegerField()\n\n   " ++
        " @classmethod\n    def recent(cls):\n        return cls.objects.all()[:10]\n\n    def " ++
        "siblings(self):\n        return self.__class__._default_manager.all()[:10]\n\n\ndef " ++
        "managers():\n    a = Order._default_manager.all()[:10]\n    b = " ++
        "Order._base_manager.all()[:10]\n    return (a, b)\n";

    const cls_ordered = "class Order(models.Model):\n    class Meta:\n        ordering = " ++
        "[\"pk\"]\n\n    @classmethod\n    def recent(cls):\n        return " ++
        "cls.objects.all()[:10]\n";

    const annotated_and_walrus = "def recent():\n    orders: QuerySet = Order.objects.all()\n   " ++
        " first = orders[:10]\n    if more := Order.objects.all():\n        return (first, " ++
        "more[:10])\n    return first\n";

    const cleared_chain = "def recent():\n    a = Order.objects.order_by(\"pk\").order_by()[:10]" ++
        "\n    orders = Order.objects.order_by(\"pk\")\n    orders = orders.order_by()\n    " ++
        "return (a, orders[:10])\n";

    const list_views = "class UnorderedView(ListView):\n    model = Order\n    paginate_by = " ++
        "25\n\n\nclass OrderedAttrView(ListView):\n    model = Order\n    paginate_by = 25\n    " ++
        "ordering = [\"-created_at\"]\n\n\nclass OrderedMethodView(ListView):\n    model = " ++
        "Order\n    paginate_by = 25\n\n    def get_queryset(self):\n        return " ++
        "super().get_queryset().order_by(\"pk\")\n\n\nclass UnpagedView(ListView):\n    model = " ++
        "Order\n";

    try expect_count(.python, keyword_paginator, 2);
    try expect_count(.python, parenthesised, 1);
    try expect_count(.python, other_managers, 4);
    try testing.expect_quiet(django_unordered_slice, .python, cls_ordered);
    try expect_count(.python, annotated_and_walrus, 2);
    try expect_count(.python, cleared_chain, 2);
    try expect_count(.python, list_views, 1);
}

test "integer indexing into an unordered queryset reports like slicing" {
    const unordered_indexes = "def pick(user, i, offset):\n    a = Order.objects.all()[0]\n    " ++
        "b = Order.objects.filter(user=user)[5]\n    qs = Order.objects.filter(user=user)\n    " ++
        "c = qs[0]\n    d = qs[i]\n    e = Order.objects.all()[offset + 1]\n    f = " ++
        "Order.objects.all()[0x1e]\n    g = Order.objects.values(\"name\")[0][\"name\"]\n    h " ++
        "= Order.objects.values_list(\"name\", flat=True)[0][0]\n    return (a, b, c, d, e, f, " ++
        "g, h)\n";

    const cleared_index = "class Order(models.Model):\n    class Meta:\n        ordering = " ++
        "[\"pk\"]\n\n\ndef cleared():\n    return Order.objects.all().order_by()[0]\n";

    const quiet_indexes = "class Ordered(models.Model):\n    slug = models.SlugField(unique=True" ++
        ")\n\n    class Meta:\n        ordering = [\"pk\"]\n\n\nclass Plain(models.Model):\n    " ++
        "slug = models.SlugField(unique=True)\n\n\ndef ok(key, slug):\n    a = " ++
        "Plain.objects.order_by(\"id\")[0]\n    b = Ordered.objects.all()[0]\n    c = " ++
        "Plain.objects.filter(pk=key)[0]\n    d = Plain.objects.filter(slug=slug)[0]\n    e = " ++
        "Plain.objects.none()[0]\n    qs = Plain.objects.all()\n    f = qs[\"a\"]\n    g = " ++
        "qs[1.5]\n    h = qs[None]\n    i = qs[True]\n    j = qs[0, 1]\n    k = [0]\n    items: " ++
        "list[Plain] = []\n    return (a, b, c, d, e, f, g, h, i, j, k, items)\n";

    try expect_count(.python, unordered_indexes, 8);
    try expect_count(.python, cleared_index, 1);
    try testing.expect_quiet(django_unordered_slice, .python, quiet_indexes);
}

test "slicing or indexing a reverse or many-to-many relation manager reports when unordered" {
    const reverse_unordered = "class Article(models.Model):\n    title = " ++
        "models.CharField(max_length=100)\n\n\nclass Comment(models.Model):\n    article = " ++
        "models.ForeignKey(\n        Article,\n        on_delete=models.CASCADE,\n        " ++
        "related_name=\"comments\",\n    )\n\n\nclass Pool(models.Model):\n    article = " ++
        "models.ForeignKey(Article, on_delete=models.CASCADE)\n\n\nclass Tag(models.Model):\n   " ++
        " articles = models.ManyToManyField(Article, related_name=\"tags\")\n\n\ndef bad(self, " ++
        "article, articles, tournament):\n    a = article.comments.all()[:10]\n    b = " ++
        "article.comments.filter(active=True)[0]\n    c = self.article.comments.all()[:10]\n    " ++
        "d = get_article().comments.all()[:10]\n    e = articles[0].comments.all()[:10]\n    qs " ++
        "= article.comments.filter(active=True)\n    f = qs[:10]\n    g = " ++
        "Paginator(article.comments.all(), 25)\n    h = article.pool_set.all()[:10]\n    i = " ++
        "tournament.pool_set.all()[0]\n    j = article.tags.filter(name=\"x\")[:10]\n    return " ++
        "(a, b, c, d, e, f, g, h, i, j)\n";

    const forward_m2m = "class Label(models.Model):\n    name = models.CharField(max_length=32)" ++
        "\n\n\nclass OrderedLabel(models.Model):\n    name = models.CharField(max_length=32)\n\n" ++
        "    class Meta:\n        ordering = [\"name\"]\n\n\nclass Article(models.Model):\n    " ++
        "labels = models.ManyToManyField(Label)\n    ordered_labels = models.ManyToManyField(Ord" ++
        "eredLabel)\n\n\ndef check(article):\n    bad = article.labels.filter(name=\"x\")[:10]\n" ++
        "    good = article.ordered_labels.all()[:10]\n    return (bad, good)\n";

    const external_set = "def bad(article, tournament):\n    a = article.pool_set.all()[:10]\n  " ++
        "  b = tournament.pool_set.all()[0]\n    return (a, b)\n";

    try expect_count(.python, reverse_unordered, 10);
    try expect_count(.python, forward_m2m, 1);
    try testing.expect_quiet(django_unordered_slice, .python, external_set);
}

test "ordered, suppressed, one-to-one, and python-set reverse managers stay quiet" {
    const reverse_quiet = "class Article(models.Model):\n    title = models.CharField(max_length" ++
        "=100)\n\n\nclass OrderedComment(models.Model):\n    article = models.ForeignKey(\n     " ++
        "   Article,\n        on_delete=models.CASCADE,\n        related_name=\"comments\",\n   " ++
        " )\n\n    class Meta:\n        ordering = [\"created_at\"]\n\n\nclass " ++
        "OrderedPool(models.Model):\n    article = models.ForeignKey(Article, " ++
        "on_delete=models.CASCADE)\n\n    class Meta:\n        ordering = [\"name\"]\n\n\nclass " ++
        "Hidden(models.Model):\n    article = models.ForeignKey(\n        Article,\n        " ++
        "on_delete=models.CASCADE,\n        related_name=\"+\",\n    )\n\n\nclass " ++
        "Detail(models.Model):\n    article = models.OneToOneField(\n        Article,\n        " ++
        "on_delete=models.CASCADE,\n        related_name=\"detail\",\n    )\n\n\ndef ok(self, " ++
        "article, other):\n    a = article.comments.all()[:10]\n    b = " ++
        "article.comments.all()[0]\n    c = article.orderedpool_set.all()[:10]\n    d = " ++
        "article.hidden_set.all()[:10]\n    e = article.detail.all()[:10]\n    f = " ++
        "Paginator(self.tag_set.union(other), 10)\n    return (a, b, c, d, e, f)\n";

    try testing.expect_quiet(django_unordered_slice, .python, reverse_quiet);
}

test "cross-file reverse relation managers resolve the related model ordering" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.createDirPath(io, "blog");
    try temporary.dir.writeFile(io, .{ .sub_path = "blog/__init__.py", .data = "" });

    try temporary.dir.writeFile(io, .{
        .sub_path = "blog/models.py",
        .data = "class Article(models.Model):\n    title = models.CharField(max_length=100)\n\n" ++
            "\nclass Comment(models.Model):\n    article = models.ForeignKey(\n        " ++
            "Article,\n        on_delete=models.CASCADE,\n        related_name=\"comments\",\n  " ++
            "  )\n\n\nclass Note(models.Model):\n    article = models.ForeignKey(\n        " ++
            "Article,\n        on_delete=models.CASCADE,\n        related_name=\"notes\",\n    " ++
            ")\n\n    class Meta:\n        ordering = [\"id\"]\n",
    });

    try temporary.dir.writeFile(io, .{ .sub_path = "blog/views.py", .data = "" });

    const views_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "blog",
        "views.py",
    });

    defer gpa.free(views_path);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    const views_source = "from blog.models import Article\n\n\ndef show(article):\n    a = " ++
        "article.comments.all()[:10]\n    b = article.notes.all()[:10]\n    return (a, b)\n";

    const count = try analyze_python_at_path(
        &.{ .path = views_path, .source = views_source },
        &imports,
    );

    try std.testing.expectEqual(@as(u32, 1), count);
}

test "branch-partial order_by still reports reaching unordered paths" {
    const partial_branches = "def single_if(request):\n    qs = Order.objects.filter(user=reques" ++
        "t.user)\n    if request.GET.get(\"sort\"):\n        qs = qs.order_by(request.GET[\"sort" ++
        "\"])\n    return qs[:20]\n\n\ndef unordered_else(cond):\n    qs = " ++
        "Order.objects.filter(active=True)\n    if cond:\n        qs = qs.order_by(\"a\")\n    " ++
        "else:\n        qs = qs.filter(x=1)\n    return qs[:20]\n\n\ndef elif_without_else(a, " ++
        "b):\n    qs = Order.objects.filter(active=True)\n    if a:\n        qs = " ++
        "qs.order_by(\"a\")\n    elif b:\n        qs = qs.order_by(\"b\")\n    return qs[:20]\n" ++
        "\n\ndef clobbered_branch(cond):\n    qs = Order.objects.order_by(\"id\")\n    if " ++
        "cond:\n        qs = Order.objects.filter(x=1)\n    return qs[:20]\n\n\ndef " ++
        "early_return_only_orders_inside(sort):\n    qs = Order.objects.filter(active=True)\n   " ++
        " if sort:\n        qs = qs.order_by(sort)\n        return qs[:20]\n    return qs[:20]\n" ++
        "\n\ndef loop_may_not_run(items):\n    qs = Order.objects.filter(active=True)\n    for " ++
        "item in items:\n        qs = qs.order_by(\"id\")\n    return qs[:20]\n\n\ndef " ++
        "try_except_falls_through():\n    qs = Order.objects.filter(active=True)\n    try:\n    " ++
        "    qs = qs.order_by(\"id\")\n    except ValueError:\n        pass\n    return qs[:20]\n";

    try expect_count(.python, partial_branches, 7);
}

test "branches that order every reaching path or exit early stay quiet" {
    const all_paths_ordered = "def both_arms(cond):\n    qs = Order.objects.filter(active=True)" ++
        "\n    if cond:\n        qs = qs.order_by(\"a\")\n    else:\n        qs = " ++
        "qs.order_by(\"b\")\n    return qs[:20]\n\n\ndef elif_with_else(a, b):\n    qs = " ++
        "Order.objects.filter(active=True)\n    if a:\n        qs = qs.order_by(\"a\")\n    " ++
        "elif b:\n        qs = qs.order_by(\"b\")\n    else:\n        qs = qs.order_by(\"c\")\n " ++
        "   return qs[:20]\n\n\ndef unconditional():\n    qs = Order.objects.filter(active=True)" ++
        "\n    qs = qs.order_by(\"id\")\n    return qs[:20]\n\n\ndef else_exits(cond):\n    qs " ++
        "= Order.objects.filter(active=True)\n    if cond:\n        qs = qs.order_by(\"id\")\n  " ++
        "  else:\n        return []\n    return qs[:20]\n\n\ndef guard_then_order(sort):\n    " ++
        "qs = Order.objects.filter(active=True)\n    if not sort:\n        return []\n    qs = " ++
        "qs.order_by(sort)\n    return qs[:20]\n\n\ndef except_exits():\n    qs = " ++
        "Order.objects.filter(active=True)\n    try:\n        qs = qs.order_by(\"id\")\n    " ++
        "except ValueError:\n        return []\n    return qs[:20]\n";

    try testing.expect_quiet(django_unordered_slice, .python, all_paths_ordered);
}

test "slices of querysets bound in enclosing or module scopes report" {
    const enclosing_unordered = "RECENT = Entry.objects.filter(title__startswith=\"a\")\n\n\n" ++
        "def outer():\n    entries = Entry.objects.filter(title__startswith=\"a\")\n\n    def " ++
        "first_page():\n        return entries[:10]\n\n    quick = lambda: entries[:10]\n    " ++
        "return (first_page, quick)\n\n\ndef from_module():\n    return RECENT[:10]\n\n\ndef " ++
        "forward_module():\n    return LATER[:10]\n\n\nLATER = Entry.objects.filter(title__start" ++
        "swith=\"b\")\n\n\nclass ViewHelper:\n    def page(self):\n        return RECENT[:10]\n";

    const shadowed_and_ordered = "ORDERED = Entry.objects.order_by(\"id\")\nRAW = " ++
        "Entry.objects.filter(title__startswith=\"a\")\n\n\ndef outer():\n    entries = " ++
        "Entry.objects.filter(title__startswith=\"a\")\n\n    def reordered():\n        entries " ++
        "= Entry.objects.order_by(\"id\")\n        return entries[:10]\n\n    def " ++
        "plain_list():\n        entries = [1, 2, 3]\n        return entries[:10]\n\n    def " ++
        "by_param(entries):\n        return entries[:10]\n\n    lam = lambda entries: " ++
        "entries[:10]\n    return (reordered, plain_list, by_param, lam)\n\n\ndef " ++
        "uses_ordered():\n    return ORDERED[:10]\n\n\ndef shadows_module(RAW):\n    return " ++
        "RAW[:10]\n";

    try expect_count(.python, enclosing_unordered, 5);
    try testing.expect_quiet(django_unordered_slice, .python, shadowed_and_ordered);
}

test "aggregate annotate, extra, reverse, complex_filter, fetch_mode, and empty slices" {
    const models_source =
        "class Plain(models.Model):\n    name = models.CharField(max_length=32)\n" ++
        "\n\nclass Sorted(models.Model):\n    name = models.CharField(max_length=32)\n\n    " ++
        "class Meta:\n        ordering = [\"name\"]\n\n\n";

    const bad = models_source ++
        "def bad():\n    a = Sorted.objects.annotate(n=Count(\"posts\"))[:10]\n    b = " ++
        "Sorted.objects.values(\"name\").annotate(n=Count(\"posts\"))[:10]\n    c = " ++
        "Sorted.objects.alias(n=Count(\"posts\")).filter(n__gt=1)[:10]\n    d = " ++
        "Paginator(Sorted.objects.annotate(n=models.Count(\"posts\")), 25)\n    e = " ++
        "Plain.objects.extra(where=[\"1=1\"])[:10]\n    f = Plain.objects.extra(order_by=[])[:10" ++
        "]\n    g = Plain.objects.reverse()[:10]\n    h = Plain.objects.complex_filter({\"name\"" ++
        ": \"x\"})[:10]\n    i = Plain.objects.fetch_mode(models.FETCH_PEERS)[:10]\n    j = " ++
        "Plain.objects.all()[:1]\n    k = Plain.objects.all()[1:2]\n    return (a, b, c, d, e, " ++
        "f, g, h, i, j, k)\n";

    const quiet = models_source ++
        "def ok():\n    a = Sorted.objects.annotate(upper=Upper(\"name\"))[:10]\n    b = " ++
        "Sorted.objects.annotate(n=Window(expression=Count(\"posts\")))[:10]\n    c = " ++
        "Sorted.objects.order_by(\"name\").annotate(n=Count(\"posts\"))[:10]\n    d = " ++
        "Sorted.objects.annotate(n=Count(\"posts\")).order_by(\"n\")[:10]\n    e = " ++
        "Plain.objects.extra(order_by=[\"name\"])[:10]\n    f = Plain.objects.extra(select={\"n" ++
        "\": \"1\"}, order_by=[\"-n\"])[:10]\n    g = Paginator(Plain.objects.extra(order_by=[\"" ++
        "name\"]), 25)\n    h = Plain.objects.extra(None, None, None, None, [\"name\"])[:10]\n  " ++
        "  i = Plain.objects.order_by(\"name\").reverse()[:10]\n    j = " ++
        "Sorted.objects.reverse()[:10]\n    k = Plain.objects.all()[0:0]\n    l = " ++
        "Plain.objects.filter(name=\"a\")[:0]\n    m = Plain.objects.all()[1:1]\n    n = " ++
        "Plain.objects.all()[5:2]\n    return (a, b, c, d, e, f, g, h, i, j, k, l, m, n)\n";

    try expect_count(.python, bad, 11);
    try testing.expect_quiet(django_unordered_slice, .python, quiet);
}

test "ListView get_queryset, get_paginate_by, and aliased Paginator" {
    const models_source =
        "from django.core.paginator import (\n    AsyncPaginator as APag,\n    " ++
        "Paginator as DjangoPaginator,\n)\n\n\nclass Plain(models.Model):\n    name = " ++
        "models.CharField(max_length=32)\n\n\nclass Sorted(models.Model):\n    name = " ++
        "models.CharField(max_length=32)\n\n    class Meta:\n        ordering = [\"name\"]\n\n\n";

    const bad = models_source ++
        "class MethodOnly(ListView):\n    paginate_by = 10\n\n    def get_queryset(self):\n     " ++
        "   return Plain.objects.filter(name=\"a\")\n\n\nclass DynamicPage(ListView):\n    " ++
        "model = Plain\n\n    def get_paginate_by(self, queryset):\n        return 20\n\n\n" ++
        "class CondPage(ListView):\n    model = Plain\n\n    def get_paginate_by(self, " ++
        "queryset):\n        return 20 if self.request else None\n\n\nclass " ++
        "ClearedSuper(ListView):\n    model = Sorted\n    paginate_by = 10\n\n    def " ++
        "get_queryset(self):\n        return super().get_queryset().order_by()\n\n\ndef " ++
        "pages():\n    return (DjangoPaginator(Plain.objects.all(), 25), " ++
        "APag(Plain.objects.all(), 25))\n";

    const quiet = models_source ++
        "class OrderedMethodOnly(ListView):\n    paginate_by = 10\n\n    def " ++
        "get_queryset(self):\n        return Plain.objects.filter(name=\"a\").order_by(\"name\")" ++
        "\n\n\nclass SortedMethodOnly(ListView):\n    paginate_by = 10\n\n    def " ++
        "get_queryset(self):\n        return Sorted.objects.filter(name=\"a\")\n\n\nclass " ++
        "ZeroPage(ListView):\n    model = Plain\n    paginate_by = 10\n\n    def " ++
        "get_paginate_by(self, queryset):\n        return 0\n\n\nclass NonePage(ListView):\n    " ++
        "model = Plain\n\n    def get_paginate_by(self, queryset):\n        return None\n\n\n" ++
        "class DynamicOrdered(ListView):\n    model = Plain\n    ordering = [\"name\"]\n\n    " ++
        "def get_paginate_by(self, queryset):\n        return 20\n\n\ndef pages():\n    a = " ++
        "DjangoPaginator(Sorted.objects.all(), 25)\n    b = APag(Plain.objects.order_by(\"id\")," ++
        " 25)\n    return (a, b)\n";

    try expect_count(.python, bad, 6);
    try testing.expect_quiet(django_unordered_slice, .python, quiet);
}

test "non-models, one-to-one pk/Q filters, order_with_respect_to, and clearing managers" {
    const non_models = "from mongoengine import Document, StringField\n\n\nclass " ++
        "Post(Document):\n    title = StringField()\n\n\ndef mongo():\n    a = " ++
        "Post.objects.filter(title=\"x\")[:10]\n    b = Post.objects.all()[0]\n    c = " ++
        "Ext.objects.all()[:10]\n    return (a, b, c)\n";

    const peewee_model = "from peewee import Model, CharField\n\n\nclass Entry(Model):\n    " ++
        "name = CharField()\n\n\ndef check():\n    return Entry.objects.all()[:10]\n";

    const plain_class = "class Registry:\n    objects = None\n\n\ndef check():\n    return " ++
        "(Registry.objects.all()[:10], Registry.objects.all().order_by()[:10])\n";

    const o2o_and_owrt = "class Question(models.Model):\n    text = models.CharField(max_length=" ++
        "64)\n\n\nclass Answer(models.Model):\n    question = models.ForeignKey(Question, " ++
        "on_delete=models.CASCADE)\n\n    class Meta:\n        order_with_respect_to = " ++
        "\"question\"\n\n\nclass Item(models.Model):\n    owner = models.OneToOneField(\"auth.Us" ++
        "er\", on_delete=models.CASCADE)\n    author = models.ForeignKey(\"auth.User\", " ++
        "on_delete=models.CASCADE)\n\n\ndef ok(question):\n    a = Item.objects.filter(owner__pk" ++
        "=1)[0]\n    b = Item.objects.filter(owner__id=1)[0]\n    c = Item.objects.filter(models" ++
        ".Q(pk=1))[0]\n    d = Item.objects.filter(Q(owner__pk=1) & Q(active=True))[0]\n    e = " ++
        "Answer.objects.all()[0]\n    f = question.answer_set.all()[0]\n    return (a, b, c, d, " ++
        "e, f)\n";

    const o2o_bad = "class Question(models.Model):\n    text = models.CharField(max_length=64)\n" ++
        "\n\nclass Answer(models.Model):\n    question = models.ForeignKey(Question, " ++
        "on_delete=models.CASCADE)\n\n    class Meta:\n        order_with_respect_to = " ++
        "\"question\"\n\n\nclass Item(models.Model):\n    owner = models.OneToOneField(\"auth.Us" ++
        "er\", on_delete=models.CASCADE)\n    author = models.ForeignKey(\"auth.User\", " ++
        "on_delete=models.CASCADE)\n\n\ndef bad():\n    a = Item.objects.filter(~Q(pk=1))[0]\n  " ++
        "  b = Item.objects.filter(Q(pk=1) | Q(active=True))[0]\n    c = " ++
        "Item.objects.filter(author__pk=1)[0]\n    d = Answer.objects.all().order_by()[0]\n    " ++
        "return (a, b, c, d)\n";

    const clearing_manager =
        "class ClearingManager(models.Manager):\n    def get_queryset(self):\n " ++
        "       return super().get_queryset().order_by()\n\n\nclass SortedTag(models.Model):\n  " ++
        "  objects = ClearingManager()\n\n    class Meta:\n        ordering = [\"name\"]\n\n\n" ++
        "def check():\n    a = SortedTag.objects.all()[:10]\n    b = SortedTag._default_manager." ++
        "all()[:10]\n    c = SortedTag._base_manager.all()[:10]\n    d = " ++
        "SortedTag.objects.order_by(\"name\")[:10]\n    return (a, b, c, d)\n";

    try testing.expect_quiet(django_unordered_slice, .python, non_models);
    try testing.expect_quiet(django_unordered_slice, .python, peewee_model);
    try testing.expect_quiet(django_unordered_slice, .python, plain_class);
    try testing.expect_quiet(django_unordered_slice, .python, o2o_and_owrt);
    try expect_count(.python, o2o_bad, 4);
    try expect_count(.python, clearing_manager, 2);
}

test "tuple unpacking and querysets joined by |, &, or inline conditional" {
    const models_source = "class Plain(models.Model):\n    amount = models.IntegerField()\n\n\n" ++
        "class Sorted(models.Model):\n    amount = models.IntegerField()\n\n    class Meta:\n   " ++
        "     ordering = [\"amount\"]\n\n\n";

    const bad = models_source ++
        "def bad(flag):\n    first, second = Plain.objects.all(), Sorted.objects.all()\n    a, " ++
        "b = Plain.objects.filter(active=True), None\n    qs = Plain.objects.filter(amount=1) | " ++
        "Plain.objects.filter(amount=2)\n    r1 = first[:10]\n    r2 = a[:10]\n    r3 = " ++
        "(Plain.objects.filter(active=True) | Plain.objects.filter(amount=1))[:10]\n    r4 = " ++
        "(Plain.objects.filter(active=True) & Plain.objects.filter(amount=1))[:10]\n    r5 = " ++
        "qs[:10]\n    r6 = (Plain.objects.all() if flag else Sorted.objects.all())[:10]\n    r7 " ++
        "= (Plain.objects.filter(pk=1) | Plain.objects.filter(pk=2))[:10]\n    return (second, " ++
        "b, r1, r2, r3, r4, r5, r6, r7)\n";

    const quiet = models_source ++
        "def ok(flag):\n    first, second = Plain.objects.all(), Sorted.objects.all()\n    r1 = " ++
        "second[:10]\n    r2 = (Plain.objects.filter(a=1) | Plain.objects.order_by(\"id\"))[:10]" ++
        "\n    r3 = (Plain.objects.filter(pk=1) & Plain.objects.filter(active=True))[:10]\n    " ++
        "r4 = (Sorted.objects.all() if flag else Plain.objects.order_by(\"id\"))[:10]\n    " ++
        "return (first, r1, r2, r3, r4)\n";

    try expect_count(.python, bad, 7);
    try testing.expect_quiet(django_unordered_slice, .python, quiet);
}

test "islice, list or tuple slices, and next iter over an unordered queryset report" {
    const models_source =
        \\import itertools
        \\import itertools as it
        \\from itertools import islice, islice as take_slice
        \\
        \\
        \\class Order(models.Model):
        \\    total = models.IntegerField()
        \\
        \\
        \\class OrderedOrder(models.Model):
        \\    total = models.IntegerField()
        \\
        \\    class Meta:
        \\        ordering = ["pk"]
        \\
        \\
    ;

    const bad = models_source ++
        \\def bad():
        \\    qs = Order.objects.all()
        \\    items = list(qs)
        \\    iterator = iter(qs)
        \\    a = list(islice(Order.objects.all(), 10))
        \\    b = list(itertools.islice(qs, 0, 10))
        \\    c = list(it.islice(Order.objects.all(), 5))
        \\    d = list(take_slice(qs, 5))
        \\    e = list(Order.objects.all())[:10]
        \\    f = tuple(Order.objects.all())[0]
        \\    g = items[:10]
        \\    h = next(iter(Order.objects.all()))
        \\    i = next(iter(qs), None)
        \\    j = next(iterator)
        \\    return (a, b, c, d, e, f, g, h, i, j)
        \\
    ;

    const quiet = models_source ++
        \\def ok(pk_val):
        \\    ordered = Order.objects.order_by("id")
        \\    a = list(islice(ordered, 10))
        \\    b = list(islice(OrderedOrder.objects.all(), 10))
        \\    c = list(islice(Order.objects.filter(pk=pk_val), 1))
        \\    d = list(islice(Order.objects.none(), 10))
        \\    e = list(islice(Order.objects.all(), 0))
        \\    f = list(islice(Order.objects.all(), 5, 5))
        \\    g = list(ordered)[:10]
        \\    h = tuple(OrderedOrder.objects.all())[0]
        \\    i = list(Order.objects.filter(pk=pk_val))[:1]
        \\    j = list(Order.objects.none())[:10]
        \\    k = next(iter(ordered))
        \\    l = next(iter(Order.objects.filter(pk=pk_val)), None)
        \\    m = next(iter(Order.objects.none()), None)
        \\    n = list(Order.objects.all())
        \\    sorted_items = list(Order.objects.all())
        \\    sorted_items.sort(key=lambda o: o.total)
        \\    o = sorted_items[:10]
        \\    return (a, b, c, d, e, f, g, h, i, j, k, l, m, n, o)
        \\
    ;

    try expect_count(.python, bad, 10);
    try testing.expect_quiet(django_unordered_slice, .python, quiet);
}

test "TIGER-1471 unsorted alias chains and cycles do not panic" {
    const chain =
        \\from django.db import models
        \\
        \\
        \\class Item(models.Model):
        \\    name = models.CharField(max_length=10)
        \\
        \\
        \\def first_items():
        \\    beta = Item.objects.all()
        \\    alpha = beta
        \\    zeta = alpha
        \\    return zeta[:5]
        \\
    ;

    const cycle =
        \\from django.db import models
        \\
        \\
        \\class Item(models.Model):
        \\    name = models.CharField(max_length=10)
        \\
        \\
        \\def cyclic(beta, alpha, zeta):
        \\    beta = alpha
        \\    alpha = zeta
        \\    zeta = beta
        \\    return zeta[:5]
        \\
    ;

    try expect_count(.python, chain, 1);
    try testing.expect_quiet(django_unordered_slice, .python, cycle);
}

const models_prefix =
    "from django.db import models\n" ++
    "class Plain(models.Model):\n" ++
    "    title = models.CharField(max_length=9)\n" ++
    "class Sorted(models.Model):\n" ++
    "    title = models.CharField(max_length=9)\n" ++
    "    class Meta:\n" ++
    "        ordering = [\"title\"]\n";

test "TIGER-764 a rebinding that reaches the slice around a loop is read" {
    inline for (.{
        "def view(total):\n" ++
            "    rows = Plain.objects.order_by(\"pk\")\n" ++
            "    while True:\n" ++
            "        batch = list(rows[:10])\n" ++
            "        if not batch:\n" ++
            "            break\n" ++
            "        rows = Plain.objects.filter(title__gt=batch[-1].title)\n",
        "def view(total):\n" ++
            "    rows = Plain.objects.order_by(\"pk\")\n" ++
            "    for _ in range(3):\n" ++
            "        print(rows[:10])\n" ++
            "        rows = Plain.objects.all()\n",
    }) |source| {
        try expect_count(.python, models_prefix ++ source, 1);
    }

    inline for (.{
        "def view(total):\n" ++
            "    rows = Plain.objects.order_by(\"pk\")\n" ++
            "    for _ in range(3):\n" ++
            "        print(rows[:10])\n" ++
            "        rows = rows.filter(title=\"a\")\n",
        "def view(total):\n" ++
            "    rows = Plain.objects.order_by(\"pk\")\n" ++
            "    for _ in range(3):\n" ++
            "        print(rows[:10])\n" ++
            "        rows = Plain.objects.all()\n" ++
            "        break\n",
        "def view(total):\n" ++
            "    rows = Plain.objects.order_by(\"pk\")\n" ++
            "    print(rows[:10])\n" ++
            "    rows = Plain.objects.all()\n",
    }) |source| {
        try testing.expect_quiet(django_unordered_slice, .python, models_prefix ++ source);
    }
}

test "TIGER-773 a free name takes the value it holds when the function runs" {
    inline for (.{
        "def view():\n" ++
            "    rows = Plain.objects.order_by(\"pk\")\n" ++
            "    def first():\n" ++
            "        return rows[:10]\n" ++
            "    rows = Plain.objects.all()\n" ++
            "    return first\n",
        "ROWS = Plain.objects.order_by(\"pk\")\n" ++
            "def first():\n" ++
            "    return ROWS[:10]\n" ++
            "ROWS = Plain.objects.all()\n",
        "def load():\n" ++
            "    global ROWS\n" ++
            "    ROWS = Plain.objects.all()\n" ++
            "def first():\n" ++
            "    return ROWS[:10]\n",
        "ROWS = None\n" ++
            "def first():\n" ++
            "    return ROWS[:10]\n" ++
            "def load():\n" ++
            "    global ROWS\n" ++
            "    ROWS = Plain.objects.all()\n",
        "def view(flag):\n" ++
            "    rows = Plain.objects.all()\n" ++
            "    def first():\n" ++
            "        return rows[:10]\n" ++
            "    if flag:\n" ++
            "        return first\n" ++
            "    rows = rows.order_by(\"pk\")\n" ++
            "    return first\n",
        "def view(flag):\n" ++
            "    rows = Plain.objects.all()\n" ++
            "    if flag:\n" ++
            "        rows = rows.order_by(\"pk\")\n" ++
            "    return lambda: rows[:10]\n",
    }) |source| {
        try expect_count(.python, models_prefix ++ source, 1);
    }

    inline for (.{
        "def view():\n" ++
            "    rows = Plain.objects.all()\n" ++
            "    def first():\n" ++
            "        return rows[:10]\n" ++
            "    rows = rows.order_by(\"pk\")\n" ++
            "    return first\n",
        "def load():\n" ++
            "    ROWS = Plain.objects.all()\n" ++
            "    return ROWS\n" ++
            "ROWS = Sorted.objects.all()\n" ++
            "def first():\n" ++
            "    return ROWS[:10]\n",
    }) |source| {
        try testing.expect_quiet(django_unordered_slice, .python, models_prefix ++ source);
    }
}

test "TIGER-790 a starred target binds the names on each side by position" {
    inline for (.{
        "def view():\n" ++
            "    first, *rest = Plain.objects.all(), Sorted.objects.all()\n" ++
            "    return first[:10], rest\n",
        "def view():\n" ++
            "    *rest, last = Sorted.objects.all(), Sorted.objects.all(), Plain.objects.all()\n" ++
            "    return last[:10], rest\n",
        "def view():\n" ++
            "    first, *rest, last = Sorted.objects.all(), Plain.objects.all()\n" ++
            "    return last[:10], first[:10], rest\n",
    }) |source| {
        try expect_count(.python, models_prefix ++ source, 1);
    }

    inline for (.{
        "def view():\n" ++
            "    first, *rest = Sorted.objects.all(), Plain.objects.all(), Plain.objects.all()\n" ++
            "    return first[:10], rest[:1]\n",
        "def view():\n" ++
            "    *rest, last = Plain.objects.all(), Plain.objects.all(), Sorted.objects.all()\n" ++
            "    return last[:10], rest\n",
        "def view(more):\n" ++
            "    first, *rest, last = *more, Plain.objects.all(), Plain.objects.all()\n" ++
            "    return first[:10], rest\n",
    }) |source| {
        try testing.expect_quiet(django_unordered_slice, .python, models_prefix ++ source);
    }
}

test "TIGER-791 a queryset joined by ^ is unordered when both operands are" {
    inline for (.{
        "def view():\n" ++
            "    return (Plain.objects.all() ^ Plain.objects.filter(title=\"a\"))[:10]\n",
        "def view():\n" ++
            "    rows = Plain.objects.all() ^ Plain.objects.filter(title=\"a\")\n" ++
            "    return rows[:10]\n",
    }) |source| {
        try expect_count(.python, models_prefix ++ source, 1);
    }

    inline for (.{
        "def view():\n" ++
            "    return (Plain.objects.order_by(\"pk\") ^ Plain.objects.all())[:10]\n",
        "def view():\n" ++
            "    return (Plain.objects.all() ^ Plain.objects.order_by(\"pk\"))[:10]\n",
    }) |source| {
        try testing.expect_quiet(django_unordered_slice, .python, models_prefix ++ source);
    }
}

test "TIGER-792 a paginator is read through its import" {
    inline for (.{
        "from django.core.paginator import Paginator as Pager\n" ++
            "def view():\n" ++
            "    return Pager(Plain.objects.all(), 25)\n",
        "from django.core import paginator as pages\n" ++
            "def view():\n" ++
            "    return pages.Paginator(Plain.objects.all(), 25)\n",
        "import django.core.paginator\n" ++
            "def view():\n" ++
            "    return django.core.paginator.AsyncPaginator(Plain.objects.all(), 25)\n",
        "from django.core.paginator import Paginator\n" ++
            "Pager = Paginator\n" ++
            "def view():\n" ++
            "    return Pager(Plain.objects.all(), 25)\n",
        "def view():\n" ++
            "    return Paginator(Plain.objects.all(), 25)\n",
    }) |source| {
        try expect_count(.python, models_prefix ++ source, 1);
    }

    inline for (.{
        "from shop.paginator import Paginator as Pager\n" ++
            "def view():\n" ++
            "    return Pager(Plain.objects.all(), 25)\n",
        "from rest_framework.pagination import PageNumberPagination as Paginator\n" ++
            "def view():\n" ++
            "    return Paginator(Plain.objects.all(), 25)\n",
        "class Paginator:\n" ++
            "    pass\n" ++
            "def view():\n" ++
            "    return Paginator(Plain.objects.all(), 25)\n",
        "from django.core.paginator import EmptyPage as Paginator\n" ++
            "def view():\n" ++
            "    return Paginator(Plain.objects.all(), 25)\n",
    }) |source| {
        try testing.expect_quiet(django_unordered_slice, .python, models_prefix ++ source);
    }
}

test "TIGER-1694 the default manager is the named one, else the first declared" {
    inline for (.{
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Post(models.Model):\n" ++
            "    first = Clearing()\n" ++
            "    objects = models.Manager()\n" ++
            "    class Meta:\n" ++
            "        ordering = [\"title\"]\n" ++
            "def view():\n" ++
            "    return Post._default_manager.all()[:10]\n",
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Post(models.Model):\n" ++
            "    first = Ordering()\n" ++
            "    objects = models.Manager()\n" ++
            "    class Meta:\n" ++
            "        default_manager_name = \"objects\"\n" ++
            "def view():\n" ++
            "    return Post._default_manager.all()[:10]\n",
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Base(models.Model):\n" ++
            "    first = Ordering()\n" ++
            "    class Meta:\n" ++
            "        abstract = True\n" ++
            "        default_manager_name = \"first\"\n" ++
            "class Post(Base):\n" ++
            "    own = models.Manager()\n" ++
            "    class Meta:\n" ++
            "        verbose_name = \"post\"\n" ++
            "def view():\n" ++
            "    return Post._default_manager.all()[:10]\n",
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Post(models.Model):\n" ++
            "    rows = Rows.as_manager()\n" ++
            "    first = Ordering()\n" ++
            "def view():\n" ++
            "    return Post._default_manager.all()[:10]\n",
    }) |source| {
        try expect_count(.python, models_prefix ++ source, 1);
    }

    inline for (.{
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Post(models.Model):\n" ++
            "    first = Ordering()\n" ++
            "    objects = models.Manager()\n" ++
            "def view():\n" ++
            "    return Post._default_manager.all()[:10]\n",
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Base(models.Model):\n" ++
            "    first = Ordering()\n" ++
            "    class Meta:\n" ++
            "        abstract = True\n" ++
            "        default_manager_name = \"first\"\n" ++
            "class Post(Base):\n" ++
            "    own = models.Manager()\n" ++
            "def view():\n" ++
            "    return Post._default_manager.all()[:10]\n",
    }) |source| {
        try testing.expect_quiet(django_unordered_slice, .python, models_prefix ++ source);
    }
}

test "TIGER-1695 any manager a model binds starts a queryset" {
    inline for (.{
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Post(models.Model):\n" ++
            "    custom = models.Manager()\n" ++
            "def view():\n" ++
            "    return Post.custom.all()[:10]\n",
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Post(models.Model):\n" ++
            "    cleared = Clearing()\n" ++
            "    class Meta:\n" ++
            "        ordering = [\"title\"]\n" ++
            "def view():\n" ++
            "    return Post.cleared.all()[:10]\n",
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Post(models.Model):\n" ++
            "    rows = Rows.as_manager()\n" ++
            "def view():\n" ++
            "    return Post.rows.filter(title=\"a\")[0]\n",
    }) |source| {
        try expect_count(.python, models_prefix ++ source, 1);
    }

    inline for (.{
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Post(models.Model):\n" ++
            "    ordered = Ordering()\n" ++
            "def view():\n" ++
            "    return Post.ordered.all()[:10]\n",
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Post(models.Model):\n" ++
            "    custom = models.Manager()\n" ++
            "    class Meta:\n" ++
            "        ordering = [\"title\"]\n" ++
            "def view():\n" ++
            "    return Post.custom.all()[:10]\n",
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "class Shelf:\n" ++
            "    def all(self):\n" ++
            "        return []\n" ++
            "class Post(models.Model):\n" ++
            "    shelf = Shelf()\n" ++
            "def view():\n" ++
            "    return Post.shelf.all()[:10]\n",
        "class Clearing(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by()\n" ++
            "class Ordering(models.Manager):\n" ++
            "    def get_queryset(self):\n" ++
            "        return super().get_queryset().order_by(\"title\")\n" ++
            "class Rows(models.QuerySet):\n" ++
            "    pass\n" ++
            "from lib import Helper\n" ++
            "class Post(models.Model):\n" ++
            "    helper = Helper()\n" ++
            "def view():\n" ++
            "    return Post.helper.all()[:10]\n",
    }) |source| {
        try testing.expect_quiet(django_unordered_slice, .python, models_prefix ++ source);
    }
}

test "TIGER-1882 a binding behind 520 statements decides whether a slice is ordered" {
    const filler = comptime blk: {
        @setEvalBranchQuota(2_000);

        var text: []const u8 = "";

        for (0..520) |_| text = text ++ "    pass\n";

        break :blk text;
    };

    const head = models_prefix ++ "class Order(models.Model):\n" ++
        "    open = models.BooleanField()\n" ++
        "def latest(request):\n";

    const ordered = head ++ "    orders = Order.objects.filter(open=True)\n" ++ filler ++
        "    orders = orders.order_by(\"id\")\n" ++
        "    return orders[:5]\n";

    const unordered = head ++ "    orders = Order.objects.order_by(\"id\")\n" ++ filler ++
        "    orders = Order.objects.filter(open=True)\n" ++
        "    return orders[:5]\n";

    const line: u32 = @intCast(std.mem.countScalar(u8, unordered, '\n'));

    try testing.expect_quiet(django_unordered_slice, .python, ordered);
    try testing.expect_anchors(django_unordered_slice, .python, unordered, &.{.{ line, 18 }});
}
