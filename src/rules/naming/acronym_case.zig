const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const naming = @import("../naming.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Declaration = Declarations.Declaration;
const Declarations = @import("../declarations.zig");
const Overrides = @import("../overrides.zig");
const Rendered = naming.Rendered;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const words_module = @import("../../linter.zig").words;

const PlacedWord = struct {
    name: []const u8,
    start: u32,
    word: []const u8,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use proper capitalization for acronyms (`VSRState`, not `VsrState`).\"",
        },
    },
    .code = "TS042",
    .default_on = false,
    .description = "An acronym keeps one case throughout a name, so VSRState reads as one word " ++
        "rather than two.",
    .explanation = "",
    .fix_title = "",
    .fixable = .sometimes,
    .group = .stable,
    .name = "acronym-case",
    .severity = .information,
    .summary = "Capitalize an acronym as an acronym",
    .url = "",
};

const message = "the name spells an acronym in mixed case; write it as {s}";

pub fn run(context: *const Context, sink: *Sink) void {
    var names = naming.names_of(context);

    for (0..names.count_max()) |_| {
        const declaration = names.next() orelse break;

        assert(declaration.token < context.tokens.len);

        if (naming.stub_dictates(context, &declaration)) continue;
        if (Overrides.dictates(context, &declaration)) continue;

        name_check(&names, sink, &declaration);
    }
}

fn name_check(names: *naming.Names, sink: *Sink, declaration: *const Declaration) void {
    const context = names.context;

    assert(declaration.token < context.tokens.len);

    const token = context.tokens[declaration.token];
    const name = naming.name_of(context, token);
    if (name.len == 0) return;
    if (naming.is_screaming(name)) return;
    if (naming.aliases_a_foreign_name(context, declaration, name)) return;
    if (naming.parses_enum_names(context, declaration)) return;

    const rendered = upper_cased(name) orelse return;

    const fixed = naming.rename_fixed(names, sink, declaration, &.{
        .rendered = rendered.slice(),
        .title = "Upper-case the acronym",
    });

    if (fixed) {
        sink.report_fixed_formatted(token.span(), message, .{
            scan.utf8_or(&.{ .bytes = rendered.slice(), .fallback = "the word" }),
        });
    } else {
        sink.report_formatted(token.span(), message, .{
            scan.utf8_or(&.{ .bytes = rendered.slice(), .fallback = "the word" }),
        });
    }
}

fn spells_both_cases(acronym: []const u8) bool {
    assert(acronym.len > 0);

    var lower = false;
    var upper = false;

    for (acronym) |byte| {
        if (std.ascii.isLower(byte)) lower = true;
        if (std.ascii.isUpper(byte)) upper = true;
    }

    if (!lower) return false;
    return upper;
}

fn upper_cased(name: []const u8) ?Rendered {
    assert(name.len > 0);

    if (name.len > naming.rendered_bytes_max) return null;

    var rendered: Rendered = .empty;

    for (name) |byte| rendered.append(byte);

    var words = words_module.word_parts(name);
    var changed = false;

    for (0..name.len) |_| {
        const word = words.next() orelse break;
        const start = @intFromPtr(word.ptr) - @intFromPtr(name.ptr);

        assert(start + word.len <= name.len);

        if (is_mixed_case_acronym(&.{
            .name = name,
            .start = @intCast(start),
            .word = word,
        })) continue;

        if (closes_a_plural(&.{
            .name = name,
            .start = @intCast(start),
            .word = word,
        })) continue;

        const length = naming.acronym_length(word) orelse continue;

        assert(length <= word.len);

        if (!spells_both_cases(word[0..length])) continue;

        changed = true;

        for (start..start + length) |index| {
            rendered.bytes[index] = std.ascii.toUpper(rendered.bytes[index]);
        }
    }

    if (!changed) return null;

    assert(rendered.length == name.len);

    return rendered;
}

fn closes_a_plural(placed: *const PlacedWord) bool {
    assert(placed.word.len > 0);
    assert(placed.start <= placed.name.len - placed.word.len);

    if (placed.word.len != 2) return false;
    if (placed.word[1] != 's') return false;
    if (!std.ascii.isUpper(placed.word[0])) return false;

    var first = placed.start;

    for (0..placed.start) |_| {
        if (!std.ascii.isUpper(placed.name[first - 1])) break;

        first -= 1;
    }

    if (first == placed.start) return false;

    const acronym = placed.name[first .. placed.start + 1];
    const length = naming.acronym_length(acronym) orelse return false;

    return length == acronym.len;
}

fn is_mixed_case_acronym(options: *const PlacedWord) bool {
    assert(options.word.len > 0);
    assert(options.name.len <= std.math.maxInt(u32));
    assert(options.word.len <= options.name.len);
    assert(options.start <= options.name.len - options.word.len);

    const end: u32 = options.start + @as(u32, @intCast(options.word.len));
    if (end >= options.name.len) return false;

    const tail: u8 = if (std.mem.eql(u8, options.word, "Io"))
        'T'
    else if (std.mem.eql(u8, options.word, "Id"))
        'P'
    else
        return false;

    if (options.name[end] != tail) return false;
    if (end + 1 == options.name.len) return true;
    return !std.ascii.isLower(options.name[end + 1]);
}

fn expect_named(language: scylla.Language, source: []const u8, names: []const []const u8) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(names.len <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != names.len) findings.print();

    try std.testing.expectEqual(names.len, findings.count());

    for (names, 0..) |name, index| {
        if (std.mem.find(u8, findings.message(@intCast(index)), name) != null) continue;

        findings.print();

        return error.TestUnexpectedMessage;
    }
}

test "a name a python stub declares is the runtime's spelling" {
    try testing.expect_stub_names(@This(), testing.stub_source, &.{ "tagOrId", "_AbiInfo" });

    var module = try testing.analyze(@This(), .python, testing.stub_source);
    defer module.deinit();

    if (module.count() != 3) module.print();

    try std.testing.expectEqual(@as(u32, 3), module.count());
}

test "a mixed case acronym renames in place" {
    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = "struct HTTPClient {\n}\n", .source = "struct HttpClient {\n}\n" },
        .unsafe,
    );
}

test "a rename reaches every use in the file or is not offered" {
    const private = "const JsonValue = struct {};\n\nfn read() JsonValue {\n" ++
        "    return JsonValue{};\n}\n";

    const renamed = "const JSONValue = struct {};\n\nfn read() JSONValue {\n" ++
        "    return JSONValue{};\n}\n";

    const public = "pub const JsonValue = struct {};\n";

    try testing.expect_fixed(@This(), .zig, &.{ .expected = renamed, .source = private }, .unsafe);
    try testing.expect_fixed(@This(), .zig, &.{ .expected = public, .source = public }, .unsafe);
}

test "a rename reaches a use above the declaration" {
    const source = "pub fn read() JsonValue {\n    return JsonValue{};\n}\n\n" ++
        "const JsonValue = struct {};\n";

    const renamed = "pub fn read() JSONValue {\n    return JSONValue{};\n}\n\n" ++
        "const JSONValue = struct {};\n";

    try testing.expect_fixed(@This(), .zig, &.{ .expected = renamed, .source = source }, .unsafe);
}

test "a rename reaches the test that names the declaration" {
    const source = "const JsonValue = struct {};\n\ntest JsonValue {\n    _ = JsonValue{};\n}\n";
    const renamed = "const JSONValue = struct {};\n\ntest JSONValue {\n    _ = JSONValue{};\n}\n";

    try testing.expect_fixed(@This(), .zig, &.{ .expected = renamed, .source = source }, .unsafe);
}

test "a mixed case acronym is reported" {
    try expect_named(.rust, "struct HttpClient {\n}\n", &.{"HTTP"});
}

test "an upper case acronym is quiet" {
    try testing.expect_quiet(@This(), .rust, "struct HTTPClient {\n}\n");
}

test "a rust unit struct is named" {
    try expect_named(.rust, "struct HttpServer;\n", &.{"HTTPServer"});
}

test "a zig container binding is a type name" {
    const source = "const JsonValue = struct {\n    value: u32,\n};\n";

    try expect_named(.zig, source, &.{"JSONValue"});
}

test "a zig container binding in upper case is quiet" {
    try testing.expect_quiet(@This(), .zig, "const JSONValue = struct {\n    value: u32,\n};\n");
}

test "an acronym in a function name is checked" {
    const source = "package main\n\nfunc ParseJson() {}\n\nfunc parse_json() {}\n";

    try expect_named(.go, source, &.{"ParseJSON"});
}

test "a digit suffixed acronym is found" {
    const source = "struct Utf8Reader;\nstruct Ipv4Address;\nstruct Crc32;\n";

    try expect_named(.rust, source, &.{ "UTF8Reader", "IPv4Address", "CRC32" });
}

test "a lowercase acronym keeps one case" {
    try testing.expect_quiet(@This(), .go, "package main\n\ntype url struct{}\n");
}

fn expect_unfixed(language: scylla.Language, source: []const u8, names: []const []const u8) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(names.len > 0);

    try expect_named(language, source, names);

    try testing.expect_fixed(
        @This(),
        language,
        &.{ .expected = source, .source = source },
        .unsafe,
    );
}

test "a zig quoted identifier is judged by the name inside the quotes" {
    try expect_unfixed(.zig, "const @\"HttpId\": u32 = 0;\n", &.{"HTTPID"});
    try testing.expect_quiet(@This(), .zig, "const @\"HTTPID\": u32 = 0;\n");
}

test "an error set declares its names" {
    const source = "const Err = error{ HttpFailed, InvalidUtf8 };\n\n" ++
        "fn f() error{JsonBad}!void {}\n";

    try expect_unfixed(.zig, source, &.{ "HTTPFailed", "InvalidUTF8", "JSONBad" });
}

test "a container name spelled behind member access carries no rename" {
    const source = "const Self" ++ " = @This();\nconst HttpClient = struct { port: u16 };\n\n" ++
        "pub fn make() Self.HttpClient {\n    return HttpClient{ .port = 1 };\n}\n";

    try expect_unfixed(.zig, source, &.{"HTTPClient"});
}

test "a foreign alias keeps the foreign spelling" {
    const aliases = "const std = @import(\"std\");\nconst Io = std.Io;\n" ++
        "const IpAddress = Io.net.IpAddress;\n" ++
        "const recoverableOsBugDetected = Io.Threaded.recoverableOsBugDetected;\n";

    const own = "const std = @import(\"std\");\nconst JsonValue = std.json.Value;\n";

    try testing.expect_quiet(@This(), .zig, aliases);
    try expect_named(.zig, own, &.{"JSONValue"});
}

test "an extern declaration keeps the name the linker binds" {
    const source = "pub extern \"ntdll\" fn NtCancelIoFileEx(handle: usize) u32;\n" ++
        "extern fn read(userId: u32) u32;\n";

    try expect_named(.zig, source, &.{"userID"});
}

test "a parameter of a typescript signature renames at its name alone" {
    const source = "type Callback = (rawJson: string) => number;\n\n" ++
        "interface Store {\n    load(userId: number): number;\n}\n\n" ++
        "declare function measure(pageUrl: string): number;\n";

    const renamed = "type Callback = (rawJSON: string) => number;\n\n" ++
        "interface Store {\n    load(userID: number): number;\n}\n\n" ++
        "declare function measure(pageURL: string): number;\n";

    try expect_named(.typescript, source, &.{ "rawJSON", "userID", "pageURL" });

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = renamed, .source = source },
        .unsafe,
    );
}

test "a shorthand property or pattern renames to the long form" {
    const source = "interface Page {\n    pageUrl: string;\n}\n\n" ++
        "export function made(userId: string): { userId: string } {\n    return { userId };\n}\n" ++
        "\nexport function picked({ pageUrl }: Page): string {\n    return pageUrl;\n}\n";

    const renamed = "interface Page {\n    pageUrl: string;\n}\n\n" ++
        "export function made(userID: string): { userId: string } {\n" ++
        "    return { userId: userID };\n}\n\n" ++
        "export function picked({ pageUrl: pageURL }: Page): string {\n    return pageURL;\n}\n";

    try expect_named(.typescript, source, &.{ "userID", "pageURL" });

    try testing.expect_fixed(
        @This(),
        .typescript,
        &.{ .expected = renamed, .source = source },
        .unsafe,
    );
}

test "TIGER-1903 a quoted script member keeps the spelling its readers use" {
    const bare = "class Held {\n    pageUrl = 1;\n    readHttp() {}\n}\n\n" ++
        "const held = { rawJson() {}, userId: 1 };\n";

    const quoted = "class Held {\n    \"pageUrl\" = 1;\n    \"readHttp\"() {}\n}\n\n" ++
        "const held = { \"rawJson\"() {}, \"userId\": 1 };\n";

    for ([_]scylla.Language{ .javascript, .typescript }) |language| {
        try expect_named(language, bare, &.{ "pageURL", "readHTTP", "rawJSON", "userID" });
        try testing.expect_quiet(@This(), language, quoted);
    }
}

test "a rust field shorthand takes the long form and a macro use withholds the rename" {
    const source = "pub struct Page {\n    pub pageUrl: String,\n}\n\n" ++
        "pub fn made(pageUrl: String) -> Page {\n    Page { pageUrl }\n}\n\n" ++
        "pub fn printed(userId: u32) -> String {\n    format!(\"{userId}\")\n}\n";

    const renamed = "pub struct Page {\n    pub pageUrl: String,\n}\n\n" ++
        "pub fn made(pageURL: String) -> Page {\n    Page { pageUrl: pageURL }\n}\n\n" ++
        "pub fn printed(userId: u32) -> String {\n    format!(\"{userId}\")\n}\n";

    try expect_named(.rust, source, &.{ "pageURL", "pageURL", "userID" });

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = renamed, .source = source },
        .unsafe,
    );
}

test "a python store under nonlocal or global reports its name once at the declaration" {
    const enclosed = "def outer():\n    jsonDb = 1\n\n    def inner():\n" ++
        "        nonlocal jsonDb\n        jsonDb += 1\n        return jsonDb\n\n" ++
        "    return inner()\n";

    const module = "jsonDb = 1\n\n\ndef bump():\n    global jsonDb\n    jsonDb += 1\n";

    const unbound = "def first():\n    global jsonDb\n    jsonDb = 1\n\n\n" ++
        "def second():\n    global jsonDb\n    jsonDb = 2\n";

    try testing.expect_anchors(@This(), .python, enclosed, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .python, module, &.{.{ 1, 1 }});
    try testing.expect_anchors(@This(), .python, unbound, &.{.{ 3, 5 }});
}

test "a python rename that a caller or the output spells is not offered" {
    const keyword = "def lookup(userId):\n    return userId\n\n\nlookup(userId=1)\n";

    const outer = "def outer():\n    jsonDb = 1\n\n    def inner():\n" ++
        "        nonlocal jsonDb\n        return jsonDb\n\n    return inner()\n";

    const documented = "def fstr():\n    cpuId = 1\n    return f\"{cpuId=}\"\n";

    try expect_unfixed(.python, keyword, &.{"userID"});
    try expect_unfixed(.python, outer, &.{"jsonDB"});
    try expect_unfixed(.python, documented, &.{"cpuID"});
}

test "mixed case IoT and IdP pass while repeated acronyms render at offset" {
    const quiet = "class IoTDevice:\n    pass\n\n\nclass IdPConfig:\n    pass\n";

    const reported = "class IdentityId:\n    pass\n\n\nclass JsonUrlTests:\n    pass\n\n\n" ++
        "class IoTest:\n    pass\n\n\nclass IdParser:\n    pass\n";

    try testing.expect_quiet(@This(), .python, quiet);

    try expect_named(.python, reported, &.{
        "IdentityID",
        "JSONURLTests",
        "IOTest",
        "IDParser",
    });
}

test "TIGER-492 a word that spells its own acronym is no plural" {
    const source = "class IosDevice:\n    pass\n\n\nclass OssClient:\n    pass\n\n\n" ++
        "class GcsBucket:\n    pass\n\n\nclass UserIds:\n    pass\n";

    try expect_named(.python, source, &.{ "IOSDevice", "OSSClient", "GCSBucket", "UserIDs" });
    try expect_named(.typescript, "export const isIos = true;\n", &.{"isIOS"});
    try expect_named(.go, "package main\n\ntype GcsClient struct{}\n", &.{"GCSClient"});

    const quiet = "class PendingIOs:\n    pass\n\n\nclass OpenOSs:\n    pass\n\n\n" ++
        "class ManyGCs:\n    pass\n\n\nclass PendingIOS:\n    pass\n";

    try testing.expect_quiet(@This(), .python, quiet);
    try expect_named(.python, "class HTTPOsName:\n    pass\n", &.{"HTTPOSName"});
}

test "TIGER-492 the fix writes the spelling the message names" {
    const source = "def drain(queue):\n    pendingIos = len(queue)\n    return pendingIos\n";
    const fixed = "def drain(queue):\n    pendingIOS = len(queue)\n    return pendingIOS\n";
    const plural = "def drain(queue):\n    pendingUrls = len(queue)\n    return pendingUrls\n";
    const kept = "def drain(queue):\n    pendingURLs = len(queue)\n    return pendingURLs\n";

    try expect_named(.python, source, &.{"pendingIOS"});
    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = fixed, .source = source },
        .unsafe,
    );

    try expect_named(.python, plural, &.{"pendingURLs"});
    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = kept, .source = plural },
        .unsafe,
    );
}

test "pdf sms llm and plural acronyms render with uppercase stems" {
    const reported = "class PdfReport:\n    pass\n\n\nclass SmsGateway:\n    pass\n\n\n" ++
        "class LlmClient:\n    pass\n\n\nclass OrderUrlsTests:\n    pass\n\n\n" ++
        "class UserIds:\n    pass\n";

    const quiet = "class PDFReport:\n    pass\n\n\nclass OrderURLsTests:\n    pass\n\n\n" ++
        "class UserIDs:\n    pass\n";

    try expect_named(.python, reported, &.{
        "PDFReport",
        "SMSGateway",
        "LLMClient",
        "OrderURLsTests",
        "UserIDs",
    });

    try testing.expect_quiet(@This(), .python, quiet);
}

test "a zig enum parsed with stringToEnum keeps the wire casing" {
    const source = "const Format = enum {\n    Json,\n    Html,\n\n" ++
        "    fn parse(text: []const u8) ?Format {\n" ++
        "        return std.meta.stringToEnum(@This(), text);\n    }\n};\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "python deferred annotations import order self alias class attribute and except fix" {
    const deferred = "from __future__ import annotations\n\n\ndef build(factory):\n" ++
        "    class Node:\n        parent: HttpHelper\n    HttpHelper, Other = factory()\n" ++
        "    return Node.__annotations__\n";

    const quoted = "def build(factory):\n    class Node:\n        parent: \"HttpHelper\"\n" ++
        "    HttpHelper, Other = factory()\n    return Node.__annotations__\n";

    const import_first = "def run():\n    from os import sep as maxHttpBuf\n" ++
        "    maxHttpBuf = 2\n    return maxHttpBuf\n";

    const class_attribute = "def HttpGet():\n    return 1\n\n\nclass Holder:\n" ++
        "    HttpGet = HttpGet\n";

    const except_source = "def run(work):\n    try:\n        work()\n" ++
        "    except ValueError as errorUrl:\n        return errorUrl\n    except* ValueError as " ++
        "groupUrl:\n        return groupUrl\n";

    const except_fixed = "def run(work):\n    try:\n        work()\n" ++
        "    except ValueError as errorURL:\n        return errorURL\n    except* ValueError as " ++
        "groupURL:\n        return groupURL\n";

    const cls_alias = "class Holder:\n    @classmethod\n    def load(cls, util):\n" ++
        "        cls.loadJson = util.loadJson\n";

    try expect_unfixed(.python, deferred, &.{"HTTPHelper"});
    try expect_unfixed(.python, quoted, &.{"HTTPHelper"});
    try expect_unfixed(.python, import_first, &.{"maxHTTPBuf"});
    try expect_named(.python, class_attribute, &.{ "HTTPGet", "HTTPGet" });

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = except_fixed, .source = except_source },
        .unsafe,
    );

    try testing.expect_quiet(@This(), .python, cls_alias);
}

test "TIGER-1501 extended acronyms render in uppercase" {
    const cases = [_][2][]const u8{
        .{ "WasmReader", "WASMReader" },
        .{ "WasiContext", "WASIContext" },
        .{ "PosixPath", "POSIXPath" },
        .{ "ElfHeader", "ELFHeader" },
        .{ "MimeType", "MIMEType" },
        .{ "isTty", "isTTY" },
        .{ "SimdLane", "SIMDLane" },
        .{ "LlvmPass", "LLVMPass" },
        .{ "AnsiColor", "ANSIColor" },
        .{ "DefaultPrng", "DefaultPRNG" },
        .{ "UidMap", "UIDMap" },
        .{ "GidMap", "GIDMap" },
        .{ "UsbDevice", "USBDevice" },
        .{ "DllExport", "DLLExport" },
        .{ "GuiWindow", "GUIWindow" },
        .{ "SrgbColor", "SRGBColor" },
        .{ "VfsNode", "VFSNode" },
        .{ "MmapRegion", "MMAPRegion" },
        .{ "EcdsaKey", "ECDSAKey" },
        .{ "AeadCipher", "AEADCipher" },
        .{ "KdfSalt", "KDFSalt" },
        .{ "GcmTag", "GCMTag" },
        .{ "PemBlock", "PEMBlock" },
        .{ "UtcTime", "UTCTime" },
        .{ "SmtpClient", "SMTPClient" },
        .{ "OauthToken", "OAUTHToken" },
        .{ "FifoQueue", "FIFOQueue" },
        .{ "CudaKernel", "CUDAKernel" },
        .{ "NumaNode", "NUMANode" },
        .{ "BmpImage", "BMPImage" },
    };

    const gpa = std.testing.allocator;

    for (cases) |pair| {
        const source = try gpa.print("class {s}:\n    pass\n", .{pair[0]});
        defer gpa.free(source);

        try expect_named(.python, source, &.{pair[1]});
    }
}

test "TIGER-1531 go type switch guard acronym rename updates every case clause" {
    const source = "package p\n\nfunc run(total any) int {\n" ++
        "\tswitch JsonValue := total.(type) {\n" ++
        "\tcase int:\n\t\treturn JsonValue\n" ++
        "\tcase int32:\n\t\treturn int(JsonValue)\n\t}\n\treturn 0\n}\n";

    const expected = "package p\n\nfunc run(total any) int {\n" ++
        "\tswitch JSONValue := total.(type) {\n" ++
        "\tcase int:\n\t\treturn JSONValue\n" ++
        "\tcase int32:\n\t\treturn int(JSONValue)\n\t}\n\treturn 0\n}\n";

    try testing.expect_fixed(
        @This(),
        .go,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "the acronym rename of a rust const reaches the patterns that name it" {
    const source =
        \\const userId: u32 = 1;
        \\
        \\pub fn one(x: Option<u32>) -> u32 {
        \\    match x {
        \\        Some(userId) => userId,
        \\        Some(httpId) => httpId,
        \\        None => 2,
        \\    }
        \\}
        \\
    ;

    const expected =
        \\const userID: u32 = 1;
        \\
        \\pub fn one(x: Option<u32>) -> u32 {
        \\    match x {
        \\        Some(userID) => userID,
        \\        Some(httpID) => httpID,
        \\        None => 2,
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 1, 7 }, .{ 6, 14 } });

    try testing.expect_fixed(
        @This(),
        .rust,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "a rust raw identifier is judged by the name after its prefix" {
    const source =
        \\pub struct r#HttpClient {
        \\    pub r#type: u32,
        \\}
        \\
        \\pub struct r#HTTPServer;
        \\
        \\pub fn first(r#userId: u32) -> u32 {
        \\    r#userId
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .rust, source, &.{ .{ 1, 12 }, .{ 7, 14 } });
}

test "TIGER-1904 the acronyms in the names that a base class declares are quiet" {
    const python =
        \\from typing import override
        \\
        \\
        \\class Child(Base):
        \\    @override
        \\    def readHttp(self, userId):
        \\        return userId
        \\
        \\    def writeHttp(self, userId):
        \\        return userId
        \\
    ;

    const typescript =
        \\class Child extends Base {
        \\    override get userId(): string {
        \\        return "";
        \\    }
        \\
        \\    set userId(httpUrl: string) {}
        \\
        \\    get groupId(): string {
        \\        return "";
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(@This(), .python, python, &.{ .{ 9, 9 }, .{ 9, 25 } });
    try testing.expect_anchors(@This(), .typescript, typescript, &.{ .{ 6, 16 }, .{ 8, 9 } });
}

test "TIGER-1904 a private python name is renamed at each of its uses" {
    const source =
        \\class A:
        \\    def run(self):
        \\        __userId = 1
        \\        return __userId
        \\
    ;

    const expected =
        \\class A:
        \\    def run(self):
        \\        __userID = 1
        \\        return __userID
        \\
    ;

    try testing.expect_mangled_alike(@This(), source, 1);
    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "TIGER-1904 a python name is not renamed to the mangled form of a private name" {
    const bound =
        \\class Outer:
        \\    def run(self):
        \\        _Outer__HttpClient = 1
        \\        __HTTPClient = 2
        \\        return _Outer__HttpClient, __HTTPClient
        \\
    ;

    const read =
        \\class Outer:
        \\    def run(self):
        \\        _Outer__HttpClient = 1
        \\        return lambda __HTTPClient: (_Outer__HttpClient, __HTTPClient)
        \\
    ;

    const underscored =
        \\class Outer_:
        \\    def run(self):
        \\        _Outer___HttpClient = 1
        \\        return _Outer___HttpClient, __HTTPClient
        \\
    ;

    const other =
        \\class Outer:
        \\    def run(self):
        \\        _Outer__HttpClient = 1
        \\
        \\        class Inner:
        \\            def read(self, __HTTPClient):
        \\                return __HTTPClient
        \\
        \\        return _Outer__HttpClient, Inner
        \\
    ;

    const other_renamed =
        \\class Outer:
        \\    def run(self):
        \\        _Outer__HTTPClient = 1
        \\
        \\        class Inner:
        \\            def read(self, __HTTPClient):
        \\                return __HTTPClient
        \\
        \\        return _Outer__HTTPClient, Inner
        \\
    ;

    try expect_unfixed(.python, bound, &.{"_Outer__HTTPClient"});
    try expect_unfixed(.python, read, &.{"_Outer__HTTPClient"});
    try expect_unfixed(.python, underscored, &.{"_Outer___HTTPClient"});

    try testing.expect_fixed(
        @This(),
        .python,
        &.{ .expected = other_renamed, .source = other },
        .unsafe,
    );
}
