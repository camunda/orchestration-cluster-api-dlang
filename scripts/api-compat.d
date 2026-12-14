/+ dub.sdl:
name "api-compat"
targetPath ".dub/bin"
+/
/**
Public-API compatibility checker for the D SDK.

Extracts the public API of the `camunda` packages (the root package, `:runtime`
and `:openapi`) as data with `ldc2 -X` and compares a baseline against the
current tree. It reports changes that can stop customer code from compiling:

  - a public/protected/export symbol (module, aggregate, function, variable,
    alias, enum, enum member, template) removed or renamed, or made less visible
  - a function overload with a changed signature: parameter types/order, return
    type, `ref`/`scope`/`return` storage, or a removed default argument
  - narrowed function attributes: dropped `@safe`/`@trusted`, `pure`, `nothrow`
    or `@nogc` (adding them is fine)
  - a changed enum member value, enum base type, variable/field type or alias
    (the generated spec hash/operation count and the release-stamped version
    constants are exempt: their values intentionally change on regeneration
    and release)
  - a reordered or removed public struct/union field (positional struct
    literals depend on the order); appending fields is fine
  - a changed template parameter list, specialisation or constraint, or a
    removed template default (adding one is fine)
  - a dropped base class / interface, a class made `final` or `abstract`, or
    a new abstract (required) member on an existing interface or class
  - a public import that no longer re-exports a name, or a removed `mixin`
    invocation (which drops the members it mixed in)

The host target and Windows (`x86_64-windows-msvc`) are both compared, so
`version (Windows)` declarations are covered.

Additions are not breaks.

Usage (run from the repository root; `make api-compat` wraps the first form):

  dub run -q --single scripts/api-compat.d -- --baseline-dir DIR [--repo DIR]
      Compare the API in --repo (default: .) with the API in DIR (a checkout of
      the baseline). Exit 0: compatible, 1: breaking changes, 2: error.

      Breaks listed in the suppressions file (default:
      <repo>/api-compat-suppressions.txt, override with --suppressions FILE)
      are approved: they are printed as `APPROVED ...` and do not fail.

  dub run -q --single scripts/api-compat.d -- --print-baseline-major N [--repo DIR]
      Print the newest published N.x.y release (no prerelease) tagged in the
      git repository DIR, without the leading `v`; print nothing if none.

  dub run -q --single scripts/api-compat.d -- --dump [--repo DIR]
      Print the normalised API (debugging aid).

Unit tests: dub run -q --build=unittest --single scripts/api-compat.d -- --DRT-testmode=test-only
*/
module api_compat;

import std.algorithm : all, any, canFind, filter, map, sort, startsWith, endsWith;
import std.array : array, join, replace;
import std.conv : to;
import std.file : exists, isDir, dirEntries, SpanMode, readText, tempDir, mkdirRecurse, rmdirRecurse, write;
import std.format : format;
import std.json : JSONValue, JSONType, parseJSON;
import std.path : buildPath, absolutePath;
import std.process : execute;
import std.regex : matchAll, matchFirst, ctRegex;
import std.stdio : writeln, stderr;
import std.string : strip, splitLines;

/// Source roots compiled separately (they mirror the dub sub-packages).
/// Each group is `[sourceRoots...]`; every group sees all roots as imports.
immutable string[][] sourceGroups = [
    ["source", "runtime/source"],
    ["openapi/source"],
];
immutable string[] importRoots = ["source", "runtime/source", "openapi/source"];

/// One normalised public symbol.
struct Sym
{
    string kind;        /// function, variable, struct, enum, enum member, …
    string path;        /// fully qualified, e.g. camunda.client.CamundaClient.fromEnv
    string protection;  /// public, protected, export
    string[] overloads; /// functions/constructors/templates: one signature each
    string type;        /// variables, aliases, enum base type
    string value;       /// enum members
    string[] fields;    /// structs/unions: public instance fields in layout order
    string[] bases;     /// classes/interfaces: base class + interfaces
    string[] modifiers; /// classes: `final` / `abstract`
    string[] required;  /// interfaces/classes: abstract members (name + signature)
    string[string] display; /// overload signature -> source-like text for messages
    string[string] overloadProtection; /// overload signature -> its own visibility
    bool overridable;   /// functions: a non-final class/interface method a subclass may override
    bool[string] overloadOverridable; /// overload signature -> that overload is overridable
}

alias Api = Sym[string]; // key: "<kind> <path>"

string keyOf(string kind, string path) => kind ~ " " ~ path;

// ---------------------------------------------------------------- extraction

/// Normalise the JSON produced by `ldc2 -X` (an array of modules).
Api normalise(JSONValue modules)
{
    Api api;
    foreach (m; modules.array)
    {
        const name = str(m, "name");
        if (name.length == 0)
            continue;
        add(api, Sym("module", name, "public"));
        if (auto mem = "members" in m)
            {
            const file = str(m, "file");
            const src = file.length && exists(file) ? readText(file) : "";
            walk(api, name, *mem, "module", src);
        }
    }
    return api;
}

private string str(JSONValue v, string field)
{
    if (auto p = field in v)
        if (p.type == JSONType.string)
            return p.str;
    return "";
}

private void add(ref Api api, Sym s)
{
    const k = keyOf(s.kind, s.path);
    if (auto existing = k in api)
    {
        existing.overloads ~= s.overloads;
        existing.overridable |= s.overridable; // conservative across overloads
        foreach (k2, v; s.overloadProtection)
            if (auto cur = k2 in existing.overloadProtection)
            {
                // Identical signatures: the most visible declaration counts.
                if (visRank(v) > visRank(*cur))
                    *cur = v;
            }
            else
                existing.overloadProtection[k2] = v;
        foreach (k2, v; s.display)
            existing.display[k2] = v;
        foreach (k2, v; s.overloadOverridable)
            existing.overloadOverridable[k2] = existing.overloadOverridable.get(k2, false) || v;
        return;
    }
    api[k] = s;
}

/// Visibility ordering: public/export > protected.
private int visRank(string protection)
{
    return protection == "protected" ? 1 : 2;
}

private bool visible(string protection)
{
    return protection == "" || protection == "public" || protection == "protected"
        || protection == "export";
}

/// The word characters D identifiers (and mangle codes) are made of.
private bool isWordChar(char c)
{
    return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9');
}

/// Strip the parameter name that trails a type in a parameter list. A name
/// is the last word of a parameter, preceded by whitespace and by a type
/// token in the same parameter; storage classes (`ref`, `const`, ...) are
/// not types, so `ref int` keeps `int`. Words glued to type punctuation
/// (`int[]`, `void delegate()`, `int[3]`) are part of the type, and an
/// unnamed parameter (`void(int, long)`) keeps its type. The last word
/// before `=` (a default) is always the name.
private string stripParamNames(string s)
{
    import std.algorithm.searching : canFind;

    static immutable storageClasses = ["ref", "out", "in", "lazy", "scope",
        "return", "const", "immutable", "shared", "inout", "auto", "final"];
    string outp;
    size_t wordStart;
    size_t wordEnd;
    bool inWord;
    bool spaceBefore; // whitespace directly before the current word
    bool typeSeen; // a type token precedes the current word in its parameter
    int depth;
    bool lastSpace;
    foreach (i, c; s)
    {
        const boundary = depth == 1 && (c == ',' || c == '=');
        if (isWordChar(c))
        {
            if (!inWord)
            {
                wordStart = i;
                inWord = true;
                spaceBefore = lastSpace;
            }
            wordEnd = i + 1;
        }
        if (inWord && (!isWordChar(c) || boundary))
        {
            const word = s[wordStart .. wordEnd];
            // A `)` that closes a nested type (`void delegate()`) never
            // ends a name; only the parameter list's own `)` does.
            const closesParam = c == ')' && depth == 1
                && (i + 1 >= s.length || s[i + 1] == ' ' || s[i + 1] == ',');
            const ends = c == ',' || closesParam;
            const isName = depth == 1
                && (c == '=' || (ends && spaceBefore && typeSeen));
            if (!isName)
                outp ~= word;
            if (depth >= 1 && !storageClasses.canFind(word))
                typeSeen = true;
            inWord = false;
        }
        else if (depth >= 1 && !isWordChar(c) && c != ' ' && c != ','
            && c != '(' && c != ')')
            typeSeen = true;
        if (boundary || !inWord)
            outp ~= c;
        if (c == '(' || c == '[')
        {
            depth++;
            if (depth == 1)
                typeSeen = false;
        }
        else if (c == ')' || c == ']')
            depth--;
        if (depth == 1 && c == ',')
            typeSeen = false;
        lastSpace = c == ' ';
    }
    if (inWord)
        outp ~= s[wordStart .. wordEnd];
    return outp;
}

/// Remove `= default` expressions at the top level of a parameter list, so
/// a changed default value is not a signature change (its availability is
/// tracked in the `|defaults=` mask).
private string stripDefaults(string s)
{
    string outp;
    int depth;
    bool skipping;
    char quote = 0; // open literal delimiter inside a skipped default, or 0
    bool escaped;
    foreach (c; s)
    {
        if (skipping)
        {
            // Delimiters, commas and parens inside a string or character
            // literal (`"a,b)"`, `','`, `` `x,y` ``) are not syntax.
            if (quote)
            {
                if (escaped)
                    escaped = false;
                else if (c == '\\' && quote != '`')
                    escaped = true;
                else if (c == quote)
                    quote = 0;
                continue;
            }
            if (c == '"' || c == '\'' || c == '`')
            {
                quote = c;
                continue;
            }
            if (c == '(' || c == '[' || c == '{')
                depth++;
            else if (c == ')' || c == ']' || c == '}')
                depth--;
            // The default runs to the next parameter or to the closing `)`
            // of the parameter list, which must be kept.
            if (depth == 1 && c == ',')
            {
                skipping = false;
                outp ~= c;
            }
            else if (depth == 0 && c == ')')
            {
                skipping = false;
                outp ~= c;
            }
            continue;
        }
        if (depth == 1 && c == '=')
        {
            // Drop the space between the name and `=` too, so the name is
            // still recognisable once the default is gone.
            if (outp.length && outp[$ - 1] == ' ')
                outp = outp[0 .. $ - 1];
            skipping = true;
            continue;
        }
        if (c == '(' || c == '[')
            depth++;
        else if (c == ')' || c == ']')
            depth--;
        outp ~= c;
    }
    return outp;
}

/// Signature of one function/constructor overload. With semantic info the
/// mangled type (`deco`) is exact; template members only carry source text,
/// from which parameter names and default values are removed so a rename or
/// a changed default is not reported as a break. A trailing `|defaults=`
/// mask records which parameters have defaults.
private string signature(JSONValue f)
{
    string mask;
    if (auto ps = "parameters" in f)
        foreach (p; ps.array)
            mask ~= str(p, "default").length ? "1" : "0";
    auto core = str(f, "deco");
    if (core.length == 0)
    {
        auto text = str(f, "type");
        if (!text.length)
            text = str(f, "originalType");
        // `extern (C)` etc. sit before the return type; the linkage is part
        // of the type, so keep the letters and drop the parens.
        core = "text:" ~ text.replace("extern (", "extern_").stripDefaults.stripParamNames;
    }
    // Staticness is a storage class, not part of the type: record it so a
    // static method turning into an instance method (or back) is caught.
    if (auto sc = "storageClass" in f)
        if (sc.type == JSONType.array && sc.array.any!(x => x.type == JSONType.string && x.str == "static"))
            core = "static:" ~ core;
    return core ~ "|defaults=" ~ mask;
}

/// Delimiters of the eponymous-member list inside a template signature.
private enum epoMark = " eponymous{", epoSep = "; ";

/// Signature of a template: each parameter (kind, name, type, specialisation)
/// plus the constraint, with defaults in a separate `|defaults=` mask so an
/// added default is compatible and a removed one is not.
/// The eponymous members' signatures (without their own defaults) are part of
/// the key: `void f(T)(T x)` and `void f(T)(T[] x)` share parameters and
/// constraint, and must never compare equal, or overload-set deduplication
/// would collapse them once one gains a default.
private string templateSignature(JSONValue t)
{
    import std.algorithm : among;
    string[] ps;
    string mask;
    if (auto tp = "parameters" in t)
        foreach (p; tp.array)
        {
            string[] parts;
            bool hasDefault;
            foreach (k; p.object.keys.sort)
            {
                if (k.startsWith("default"))
                {
                    hasDefault = true;
                    continue;
                }
                if (k.among("line", "char"))
                    continue;
                const v = p[k];
                parts ~= k ~ "=" ~ (v.type == JSONType.string ? v.str : v.toString);
            }
            ps ~= parts.join(";");
            mask ~= hasDefault ? "1" : "0";
        }
    string[] eponymous;
    if (auto ms = "members" in t)
        if (ms.type == JSONType.array)
            foreach (mm; ms.array)
                if (str(mm, "name") == str(t, "name"))
                    eponymous ~= str(mm, "kind") ~ " " ~ withoutDefaults(signature(mm));
    eponymous.sort();
    return "template:(" ~ ps.join(",") ~ ") if(" ~ str(t, "constraint") ~ ")"
        ~ (eponymous.length ? epoMark ~ eponymous.join(epoSep) ~ "}" : "")
        ~ "|defaults=" ~ mask;
}

/// `final` / `abstract` on a class declaration. `-X` does not record them, so
/// read the storage classes written before `class` in the source (back to the
/// previous `;`, `{` or `}`), which covers `final class C` and `abstract:`
/// labels in the same scope segment.
private string[] classModifiers(string src, JSONValue m)
{
    import std.regex : regex;
    if (!src.length || "line" !in m || "char" !in m)
        return [];
    const line = m["line"].integer, col = m["char"].integer;
    size_t off;
    long cur = 1;
    while (off < src.length && cur < line)
        if (src[off++] == '\n')
            cur++;
    off = off + (col > 0 ? col - 1 : 0);
    if (off > src.length)
        return [];
    import std.regex : replaceAll;
    // Doc comments may mention the words or braces; blank comments first,
    // keeping offsets (newlines preserved, everything else a space).
    char[] buf = src.dup;
    foreach (cm; matchAll(src, regex(`//[^\n]*|/\*[\s\S]*?\*/|/\+[\s\S]*?\+/`)))
    {
        const b = cm.pre.length;
        foreach (i; b .. b + cm.hit.length)
            if (buf[i] != '\n')
                buf[i] = ' ';
    }
    const clean = cast(string) buf.idup;
    // The attributes written directly before `class` (previous `;`/`{`/`}`).
    size_t start = off;
    while (start > 0 && !";{}".canFind(clean[start - 1]))
        start--;
    const seg = clean[start .. off];
    // Labels (`final:`) stay active for the rest of the enclosing scope, so
    // collect the scope's own text (nested bodies skipped) back to its `{`.
    string scopeText;
    int depth;
    for (size_t i = start; i > 0; i--)
    {
        const c = clean[i - 1];
        if (c == '}')
            depth++;
        else if (c == '{')
        {
            if (depth == 0)
                break;
            depth--;
        }
        else if (depth == 0)
            scopeText = c ~ scopeText;
    }
    string[] mods;
    foreach (w; ["final", "abstract"])
        if (!matchFirst(seg, regex(`(^|[^\w])` ~ w ~ `([^\w]|$)`)).empty
                || !matchFirst(scopeText, regex(`(^|[^\w])` ~ w ~ `\s*:`)).empty)
            mods ~= w;
    return mods;
}

/// `-X` flattens an anonymous enum's members into the enclosing scope and
/// drops the enum's base type. Read it from the source: the text between the
/// `enum` keyword and the `{` that opens the member's enum body.
private string anonymousEnumBase(string src, JSONValue m)
{
    import std.regex : regex, replaceAll;
    if (!src.length || "line" !in m || "char" !in m)
        return "";
    const line = m["line"].integer, col = m["char"].integer;
    size_t off;
    long cur = 1;
    while (off < src.length && cur < line)
        if (src[off++] == '\n')
            cur++;
    off = off + (col > 0 ? col - 1 : 0);
    if (off > src.length)
        return "";
    size_t brace = off;
    while (brace > 0 && src[brace - 1] != '{')
        brace--;
    if (brace == 0)
        return "";
    size_t start = brace - 1;
    while (start > 0 && !";{}".canFind(src[start - 1]))
        start--;
    const head = src[start .. brace - 1].replaceAll(regex(`//[^\n]*|/\*[\s\S]*?\*/|/\+[\s\S]*?\+/`), " ");
    auto c = matchFirst(head, regex(`(^|[^\w])enum\s*:\s*([^{]*)$`));
    if (c.empty)
        return "";
    return c[2].replaceAll(regex(`\s+`), " ").strip;
}

/// `ldc2 -X` kinds of module/class static constructors and destructors.
bool isStaticInitKind(string kind)
{
    return kind == "static constructor" || kind == "static destructor"
        || kind == "shared static constructor" || kind == "shared static destructor";
}

unittest // a static constructor that moved to another line is not a removed symbol
{
    import std.json : parseJSON;
    auto j = parseJSON(`[{"name":"m","members":[
        {"kind":"shared static constructor","name":"_sharedStaticCtor_L480_C5"},
        {"kind":"static destructor","name":"_staticDtor_L9_C1"},
        {"kind":"static constructor","name":"_staticCtor_L12_C1"},
        {"kind":"shared static destructor","name":"_sharedStaticDtor_L15_C1"},
        {"kind":"class","name":"C","members":[
            {"kind":"static destructor","name":"_staticDtor_L20_C5"},
            {"kind":"shared static constructor","name":"_sharedStaticCtor_L21_C5"}]},
        {"kind":"function","name":"f","type":"void()"}]}]`);
    auto api = normalise(j);
    foreach (k, _; api)
        assert(!k.canFind("Static"), k);
    assert(keyOf("function", "m.f") in api);
    foreach (k; ["static constructor", "static destructor",
            "shared static constructor", "shared static destructor"])
        assert(isStaticInitKind(k), k);
    assert(!isStaticInitKind("function") && !isStaticInitKind("static"));
}

private void walk(ref Api api, string parent, JSONValue members, string parentKind, string src)
{
    string[] fieldOrder;
    long[] fieldOffsets;
    foreach (m; members.array)
    {
        const kind = str(m, "kind");
        const name = str(m, "name");
        const prot = str(m, "protection");
        if (!visible(prot))
            continue;
        if (kind == "import" || kind == "static import")
        {
            // Public imports re-export names through this scope.
            Sym s = Sym("import", parent ~ ":" ~ name, "public");
            const sel = "selective" in m, ren = "renamed" in m;
            if (sel is null && ren is null)
                s.overloads ~= "*";
            if (sel !is null)
                foreach (b; sel.array)
                    s.overloads ~= b.str;
            if (ren !is null)
                foreach (k2, v; ren.object)
                    s.overloads ~= k2 ~ "=" ~ v.str;
            add(api, s);
            continue;
        }
        if (kind == "mixin")
        {
            // Mixed-in members are not expanded by `-X`; track the
            // invocations so dropping one (and its members) is a break.
            add(api, Sym("mixin", parent ~ ":" ~ name, "public", ["1"]));
            continue;
        }
        // Anonymous enums put their members in the enclosing scope.
        if (kind == "enum" && name.length == 0)
        {
            if (auto mem = "members" in m)
                walk(api, parent, *mem, parentKind, src);
            continue;
        }
        if (name.length == 0 || name.startsWith("__"))
            continue;
        // Static constructors/destructors run on their own and cannot be
        // called or named: not API. Their names are compiler-made from the
        // source line (`_sharedStaticCtor_L480_C5`), so any edit above one
        // would otherwise read as a removal.
        if (isStaticInitKind(kind))
            continue;
        const path = parent ~ "." ~ name;
        Sym s = Sym(kind, path, prot.length ? prot : "public");
        switch (kind)
        {
        case "function", "constructor":
            s.overloads = [signature(m)];
            s.overloadProtection[s.overloads[0]] = s.protection;
            if (kind == "function" && (parentKind == "class" || parentKind == "interface"))
            {
                auto fsc = "storageClass" in m;
                s.overridable = fsc is null || !fsc.array.any!(x => x.str == "final" || x.str == "static");
                s.overloadOverridable[s.overloads[0]] = s.overridable;
            }
            {
                auto shown = str(m, "originalType");
                if (!shown.length)
                    shown = str(m, "type");
                // The display text keys on the signature, so normalise it
                // the same way (no parameter names / default values) — a
                // rename must not orphan the message text.
                if (shown.length)
                    shown = shown.replace("extern (", "extern_")
                        .stripDefaults.stripParamNames;
                if (!shown.length)
                {
                    string[] ps;
                    if (auto params = "parameters" in m)
                        foreach (p; params.array)
                            ps ~= str(p, "name");
                    shown = "(" ~ ps.join(", ") ~ ") [" ~ str(m, "deco") ~ "]";
                }
                s.display[s.overloads[0]] = (s.overloads[0].startsWith("static:") ? "static " : "")
                    ~ name ~ " " ~ shown;
            }
            break;
        case "template":
            s.overloads = [templateSignature(m)];
            break;
        case "variable":
            s.type = str(m, "deco").length ? str(m, "deco") : str(m, "originalType");
            if (auto off = "offset" in m)
            {
                fieldOrder ~= name;
                fieldOffsets ~= off.integer;
            }
            break;
        case "alias":
            s.type = str(m, "deco").length ? str(m, "deco") : str(m, "originalType");
            break;
        case "enum":
            s.type = str(m, "baseDeco");
            break;
        case "enum member":
            s.value = str(m, "value");
            // Members of an anonymous enum are flattened into the enclosing
            // scope; keep that enum's base type as the member's type.
            if (parentKind != "enum")
                s.type = anonymousEnumBase(src, m);
            break;
        case "class", "interface":
            if (str(m, "base").length)
                s.bases ~= str(m, "base");
            if (auto ifs = "interfaces" in m)
                foreach (i; ifs.array)
                    s.bases ~= i.str;
            if (kind == "class")
                s.modifiers = classModifiers(src, m);
            if (auto mem = "members" in m)
                foreach (f; mem.array)
                    if (str(f, "kind") == "function" && visible(str(f, "protection")))
                        if (auto sc = "storageClass" in f)
                            if (sc.array.any!(x => x.str == "abstract")
                                    && !sc.array.any!(x => x.str == "final" || x.str == "static"))
                                s.required ~= str(f, "name") ~ " " ~ signature(f);
            s.required.sort();
            if (kind == "class" && s.required.length && !s.modifiers.canFind("abstract"))
                s.modifiers ~= "abstract";
            s.modifiers.sort();
            break;
        default:
            break;
        }
        add(api, s);
        if (auto mem = "members" in m)
            walk(api, path, *mem, kind, src);
    }
    if (parentKind == "struct" || parentKind == "union")
    {
        auto idx = new size_t[fieldOrder.length];
        foreach (i, ref x; idx)
            x = i;
        // Stable: union members share offset 0 and keep source order.
        import std.algorithm : sort, SwapStrategy;
        idx.sort!((a, b) => fieldOffsets[a] < fieldOffsets[b], SwapStrategy.stable);
        if (auto p = keyOf(parentKind, parent) in api)
            p.fields = idx.map!(i => fieldOrder[i]).array;
    }
}

/// Run `ldc2 -X` over the source roots that exist under `repo`.
Api extract(string repo, string compiler = "ldc2", string triple = "")
{
    repo = absolutePath(repo);
    string[] imports;
    foreach (r; importRoots)
        if (exists(buildPath(repo, r)))
            imports ~= "-I" ~ buildPath(repo, r);
    const tmp = buildPath(tempDir, format("api-compat-%s", randomSuffix()));
    mkdirRecurse(tmp);
    scope (exit)
        rmdirRecurse(tmp);
    Api api;
    foreach (gi, group; sourceGroups)
    {
        string[] files;
        foreach (root; group)
        {
            const dir = buildPath(repo, root);
            if (!exists(dir) || !isDir(dir))
                continue;
            foreach (e; dirEntries(dir, "*.d", SpanMode.depth))
                files ~= e.name;
        }
        if (!files.length)
            continue;
        files.sort();
        const json = buildPath(tmp, format("api-%s.json", gi));
        auto r = execute([compiler, "-o-", "-X", "-Xf=" ~ json,
            "-preview=dip1000", "-preview=nosharedaccess"] ~ (triple.length ? ["-mtriple=" ~ triple] : []) ~ imports ~ files);
        if (r.status != 0)
            throw new Exception(format("%s -X failed in %s:\n%s", compiler, repo, r.output));
        foreach (k, v; normalise(parseJSON(readText(json))))
            api[k] = v;
    }
    if (!api.length)
        throw new Exception("no D sources found under " ~ repo);
    return api;
}

private string randomSuffix()
{
    import std.random : uniform;
    import std.process : thisProcessID;
    return format("%s-%s", thisProcessID, uniform(0, uint.max));
}

// ---------------------------------------------------------------- comparison

private immutable string[] attrCodes = ["Na", "Nb", "Nc", "Nd", "Ne", "Nf", "Ni", "Nj", "Nl", "Nm", "Nn"];

/// Split a function deco into (prefix, attribute set, rest). Returns false
/// if the deco is not a function type.
private bool splitFuncDeco(string deco, out string prefix, out string[] attrs, out string rest)
{
    size_t i;
    while (i < deco.length)
    {
        if (deco[i] == 'x' || deco[i] == 'y' || deco[i] == 'O')
            i++;
        else if (i + 1 < deco.length && deco[i .. i + 2] == "Ng")
            i += 2;
        else
            break;
    }
    if (i >= deco.length || !"FUWRY".canFind(deco[i]))
        return false;
    i++;
    prefix = deco[0 .. i];
    while (i + 1 < deco.length && attrCodes.canFind(deco[i .. i + 2]))
    {
        attrs ~= deco[i .. i + 2];
        i += 2;
    }
    rest = deco[i .. $];
    return true;
}

/// Source-text counterpart of `splitFuncDeco` for template members: pull the
/// function attributes outside the parameter list (e.g. `nothrow @safe
/// void(int a)`) into mangle codes and return the remaining text.
private bool splitTextSig(string text, out string[] attrs, out string rest)
{
    immutable string[string] codes = ["pure": "Na", "nothrow": "Nb", "ref": "Nc",
        "@property": "Nd", "@trusted": "Ne", "@safe": "Nf", "@nogc": "Ni",
        "return": "Nj", "scope": "Nl", "@live": "Nm", "@system": ""];
    string[] kept;
    size_t i;
    int depth;
    bool sawParams;
    while (i < text.length)
    {
        const c = text[i];
        if (c == ' ')
        {
            i++;
            continue;
        }
        if (depth == 0 && (c == '@' || c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')))
        {
            size_t j = i + 1;
            while (j < text.length && (text[j] == '_' || (text[j] >= 'a' && text[j] <= 'z')
                    || (text[j] >= 'A' && text[j] <= 'Z') || (text[j] >= '0' && text[j] <= '9')))
                j++;
            const w = text[i .. j];
            if (auto code = w in codes)
            {
                if ((*code).length && !attrs.canFind(*code))
                    attrs ~= *code;
            }
            else
                kept ~= w;
            i = j;
            continue;
        }
        size_t j = i;
        while (j < text.length)
        {
            const d = text[j];
            if (d == '(' || d == '[')
                depth++;
            else if (d == ')' || d == ']')
                depth--;
            j++;
            if (depth == 0 && (d == ')' || d == ']' || j >= text.length || text[j] == ' '))
                break;
        }
        if (text[i] == '(')
            sawParams = true;
        kept ~= text[i .. j];
        i = j;
    }
    attrs.sort();
    rest = kept.join(" ");
    return sawParams;
}

/// Can callers of `old` keep calling `neu` unchanged?
/// `overridable`: the old member is a virtual class/interface method, so a
/// subclass overriding it breaks if it turns static.
bool overloadCompatible(string old, string neu, bool overridable = false)
{
    import std.string : chompPrefix, lastIndexOf;
    const oi = old.lastIndexOf("|defaults=");
    const ni = neu.lastIndexOf("|defaults=");
    const oCore = old[0 .. oi].chompPrefix("static:"), nCore = neu[0 .. ni].chompPrefix("static:");
    const oMask = old[oi + 10 .. $], nMask = neu[ni + 10 .. $];
    if (oMask.length != nMask.length)
        return false;
    // A static member stays callable through an instance, so instance ->
    // static only breaks overriders; static -> instance breaks `T.f()` calls.
    if (old.startsWith("static:") && !neu.startsWith("static:"))
        return false;
    if (!old.startsWith("static:") && neu.startsWith("static:") && overridable)
        return false;
    foreach (i; 0 .. oMask.length)
        if (oMask[i] == '1' && nMask[i] != '1')
            return false; // a default argument was removed
    if (oCore == nCore)
        return true;
    if (oCore.startsWith("template:") && nCore.startsWith("template:"))
        return templateCoreCompatible(oCore, nCore);
    string op, orest, np, nrest;
    string[] oa, na;
    if (oCore.startsWith("text:") && nCore.startsWith("text:"))
    {
        // Template members carry source text only: map the outer function
        // attributes to their mangle codes so the rules below apply.
        if (!splitTextSig(oCore[5 .. $], oa, orest) || !splitTextSig(nCore[5 .. $], na, nrest))
            return false;
    }
    else if (!splitFuncDeco(oCore, op, oa, orest) || !splitFuncDeco(nCore, np, na, nrest))
        return false;
    if (op != np || orest != nrest)
        return false;
    // Guarantees callers may rely on must not be dropped.
    foreach (g; ["Na", "Nb", "Ni"])
        if (oa.canFind(g) && !na.canFind(g))
            return false;
    const oSafe = oa.canFind("Nf") || oa.canFind("Ne");
    const nSafe = na.canFind("Nf") || na.canFind("Ne");
    if (oSafe && !nSafe)
        return false;
    // These change how a call is written or what callers may do with it.
    foreach (g; ["Nc", "Nd"])
        if (oa.canFind(g) != na.canFind(g))
            return false;
    if (oa.canFind("Nl") && !na.canFind("Nl"))
        return false; // `scope` this dropped
    if (!oa.canFind("Nj") && na.canFind("Nj"))
        return false; // `return` this added
    return true;
}


/// Template cores (defaults masks already checked): the parameter list and
/// constraint must match exactly, and the eponymous members must pair one to
/// one under the function-compatibility rules, so a compatible attribute
/// change on a member (e.g. added `nothrow`) is not a break.
private bool templateCoreCompatible(string oCore, string nCore)
{
    import std.string : lastIndexOf, split;
    static void parts(string c, out string head, out string[] members)
    {
        const i = c.lastIndexOf(epoMark);
        if (i < 0 || !c.endsWith("}"))
        {
            head = c;
            return;
        }
        head = c[0 .. i];
        members = c[i + epoMark.length .. $ - 1].split(epoSep);
    }
    string oh, nh;
    string[] om, nm;
    parts(oCore, oh, om);
    parts(nCore, nh, nm);
    // Extra current members are compatible additions (each old member still
    // needs its own partner); a template without eponymous members must stay
    // without them, since gaining one changes how the name resolves.
    if (oh != nh || nm.length < om.length || (om.length == 0) != (nm.length == 0))
        return false;
    static bool memberCompatible(string o, string n)
    {
        import std.string : indexOf;
        const oi = o.indexOf(' '), ni = n.indexOf(' ');
        if (oi < 0 || ni < 0 || o[0 .. oi] != n[0 .. ni])
            return o == n;
        return overloadCompatible(o[oi + 1 .. $] ~ "|defaults=", n[ni + 1 .. $] ~ "|defaults=");
    }
    return perfectMatch(om.length, nm.length, (size_t a, size_t b) => memberCompatible(om[a], nm[b]));
}

unittest // eponymous template members compare under the function rules
{
    enum h = "template:(kind=type;name=T) if()";
    const old = h ~ epoMark ~ "function text:void(T x)}|defaults=0";
    assert(overloadCompatible(old, h ~ epoMark ~ "function text:nothrow void(T x)}|defaults=0"));
    assert(!overloadCompatible(h ~ epoMark ~ "function text:nothrow void(T x)}|defaults=0", old));
    assert(!overloadCompatible(old, h ~ epoMark ~ "function text:void(T[] x)}|defaults=0"));
    // An added eponymous overload is compatible; a removed one is not.
    const two = h ~ epoMark ~ "function text:void(T x)" ~ epoSep ~ "function text:void(T[] x)}|defaults=0";
    const three = h ~ epoMark ~ "function text:void(T x)" ~ epoSep ~ "function text:void(T[] x)" ~ epoSep ~ "function text:void(T* x)}|defaults=0";
    assert(overloadCompatible(two, three));
    assert(!overloadCompatible(three, two));
    assert(!overloadCompatible(old, h ~ epoMark ~ "function text:void(T[] x)" ~ epoSep ~ "function text:void(T* x)}|defaults=0"));
    assert(!overloadCompatible(old, "template:(kind=type;name=U) if()" ~ epoMark ~ "function text:void(T x)}|defaults=0"));
}
/// Human-readable form of a signature for messages.
private string show(string sig)
{
    import std.string : lastIndexOf;
    auto s = sig[0 .. sig.lastIndexOf("|defaults=")];
    return s.startsWith("text:") ? s[5 .. $] : s;
}

/// Display text of an overload for break messages, with its defaults mask
/// when any parameter has a default, so removing successive defaults yields
/// distinct break lines.
private string label(string sig, const string[string] display, bool withId = false)
{
    import std.digest.crc : crc32Of;
    import std.digest : toHexString;
    import std.string : lastIndexOf;
    const mask = sig[sig.lastIndexOf("|defaults=") + 10 .. $];
    string base = (sig in display) ? display[sig] : show(sig);
    // Display text can be lossy (two signatures may render alike), so the
    // overload-set lists name each member by a short id of its canonical
    // signature without defaults: replacing one by another that renders
    // alike still changes the list and needs a fresh approval.
    if (withId)
        base ~= " #" ~ crc32Of(withoutDefaults(sig)).toHexString.idup;
    return mask.canFind('1') ? base ~ " (defaults " ~ mask ~ ")" : base;
}

/// The canonical (sorted) overload set of `n` for messages: one label per
/// distinct overload signature. Duplicates are removed by signature, never by
/// label: two overloads may share a display label, and collapsing them would
/// make the list's length depend on their defaults masks, so adding a default
/// to one of them would wrongly invalidate an approval of the full set.
private string nowList(Sym)(Sym n)
{
    import std.algorithm : uniq;
    // Visibility and `final` are not part of the signature, so name them
    // here: an approval for a public or overridable replacement must not cover
    // a later protected or final one (see labelKeepsDefaults).
    auto ls = n.overloads.dup.sort.uniq.map!(nv => "`"
            ~ (visRank(n.overloadProtection.get(nv, n.protection)) < 2 ? "protected " : "")
            ~ (!n.overloadOverridable.get(nv, true) && !nv.startsWith("static:") ? "final " : "")
            ~ label(nv, n.display, true) ~ "`").array;
    ls.sort();
    return ls.length ? ls.join(", ") : "none";
}

unittest // the overload set keeps every member, even ones sharing a label
{
    Sym approvedSet, grown, shrunk;
    approvedSet.protection = grown.protection = shrunk.protection = "public";
    // Two overloads that display alike (e.g. differing only in attributes).
    approvedSet.overloads = ["sigA|defaults=0", "sigB|defaults=0", "sigA|defaults=0"];
    approvedSet.display = ["sigA|defaults=0": "void f(int)", "sigB|defaults=0": "void f(int)"];
    grown = approvedSet;
    grown.overloads = ["sigA|defaults=1", "sigB|defaults=0"];
    grown.display = ["sigA|defaults=1": "void f(int)", "sigB|defaults=0": "void f(int)"];
    shrunk = approvedSet;
    shrunk.overloads = ["sigB|defaults=0"];
    { import std.algorithm : count; assert(nowList(approvedSet).count("`void f(int) #") == 2); }
    enum p = "v1.0.0 BREAK m.f: function overload `void f(string)` changed or removed; now: ";
    const approved = p ~ nowList(approvedSet);
    // A default added to one member while both remain keeps the approval.
    assert(suppressionCovers(approved, p ~ nowList(grown)));
    // A member really removed does not.
    assert(!suppressionCovers(approved, p ~ nowList(shrunk)));
    // Replacing a member by a distinct one that displays alike does not.
    Sym swapped = approvedSet;
    swapped.overloads = ["sigC|defaults=0", "sigB|defaults=0"];
    swapped.display = ["sigC|defaults=0": "void f(int)", "sigB|defaults=0": "void f(int)"];
    assert(!suppressionCovers(approved, p ~ nowList(swapped)));
}

/// The signature without its `|defaults=` mask. Required-member comparison
/// uses this: adding a default to an existing abstract/interface method does
/// not force implementations to change, and a removed default is already
/// reported by the overload comparison.
private string withoutDefaults(string sig)
{
    import std.string : lastIndexOf;
    return sig[0 .. sig.lastIndexOf("|defaults=")];
}

/// Enum members whose *values* are intentionally changing metadata: the
/// generated spec hash/operation count change on every regeneration, and the
/// release-stamped SDK version changes on every release. Their presence and
/// type are still checked; only the value is exempt. Domain enum values stay
/// strictly checked.
private bool metadataEnumValue(string path)
{
    switch (path)
    {
    case "camunda.generated.generatedSpecHash",
         "camunda.generated.generatedOperationCount",
         "camunda.version_.sdkVersion",
         "camunda.version_.sdkUserAgent":
        return true;
    default:
        return false;
    }
}

/// All breaking changes from `old` to `neu`, sorted.
string[] compare(Api old, Api neu)
{
    string[] out_;
    void brk(string path, string what)
    {
        out_ ~= format("BREAK %s: %s", path, what);
    }

    foreach (k, o; old)
    {
        auto np = k in neu;
        if (np is null)
        {
            brk(o.path, o.kind == "mixin" ? "mixin invocation removed" : format("%s removed", o.kind));
            continue;
        }
        auto n = *np;
        // Functions/constructors are checked per overload below: the symbol's
        // own protection is just the first declaration's, so reordering
        // mixed-visibility overloads must not count as narrowing.
        const perOverload = o.kind == "function" || o.kind == "constructor";
        if (!perOverload && visRank(n.protection) < visRank(o.protection))
            brk(o.path, format("visibility narrowed from %s to %s", o.protection, n.protection));
        switch (o.kind)
        {
        case "function", "constructor":
            foreach (ov; o.overloads)
            {
                const need = visRank(o.overloadProtection.get(ov, o.protection));
                // An overridable overload must stay overridable: making it
                // `final` breaks subclasses that override it, and `final` is
                // not part of the signature.
                const ovr = o.overloadOverridable.get(ov, o.overridable);
                bool compatible(string nv)
                {
                    return overloadCompatible(ov, nv, ovr)
                        && (!ovr || n.overloadOverridable.get(nv, false));
                }
                if (!n.overloads.any!compatible)
                    // Name the new overload set too (sorted, with default
                    // masks), so an approval covers this exact before/after
                    // pair and not a later replacement. Any added overload
                    // invalidates the approval; only reordering and the
                    // default/relaxation rules in applySuppressions keep it.
                    brk(o.path, format("%s overload `%s` changed or removed; now: %s", o.kind,
                            label(ov, o.display), nowList(n)));
                else if (!n.overloads.any!(nv => compatible(nv)
                        && visRank(n.overloadProtection.get(nv, n.protection)) >= need))
                    // Name the new overload set here too, so an approval
                    // for this narrowing lapses on any later change to f.
                    brk(o.path, format("%s overload `%s` visibility narrowed; now: %s", o.kind,
                            (ov in o.display) ? o.display[ov] : show(ov), nowList(n)));
            }
            break;
        case "template":
            foreach (ov; o.overloads)
                if (!n.overloads.any!(nv => overloadCompatible(ov, nv)))
                    brk(o.path, format("template parameters or constraint `%s` changed; now: %s",
                            label(ov, o.display), nowList(n)));
            break;
        case "import":
            foreach (b; o.overloads)
                // A wildcard import re-exports names, never renamed bindings.
                if (!n.overloads.canFind(b) && !(n.overloads.canFind("*") && !b.canFind('=')))
                    brk(o.path, format("public import no longer re-exports `%s`", b));
            break;
        case "mixin":
            if (n.overloads.length < o.overloads.length)
                brk(o.path, "mixin invocation removed");
            break;
        case "variable", "alias":
            if (o.type != n.type)
                brk(o.path, format("type changed from `%s` to `%s`", o.type, n.type));
            break;
        case "enum":
            if (o.type != n.type)
                brk(o.path, format("base type changed from `%s` to `%s`", o.type, n.type));
            break;
        case "enum member":
            if (o.value != n.value && !metadataEnumValue(o.path))
                brk(o.path, format("value changed from %s to %s", o.value, n.value));
            if (o.type != n.type)
                brk(o.path, format("type changed from `%s` to `%s`", o.type, n.type));
            break;
        case "struct", "union":
            if (o.fields.length > n.fields.length || n.fields[0 .. o.fields.length] != o.fields)
                brk(o.path, format("public field layout changed from (%s) to (%s)",
                        o.fields.join(", "), n.fields.join(", ")));
            break;
        case "class", "interface":
            foreach (b; o.bases)
                if (!n.bases.canFind(b))
                    brk(o.path, format("no longer derives from %s", b));
            foreach (mod; n.modifiers)
                if (!o.modifiers.canFind(mod))
                    brk(o.path, format("class made %s", mod));
            // Customer implementations of an existing interface / abstract
            // class do not provide newly required members. Compare without
            // the defaults mask: an added default requires nothing of
            // implementers.
            foreach (r; n.required)
                if (!o.required.any!(q => q.withoutDefaults == r.withoutDefaults))
                    brk(o.path, format("new required (abstract) member `%s`", r));
            break;
        default:
            break;
        }
    }
    out_.sort();
    return out_;
}

/// Extra targets whose `version` blocks are compared too (the host is always
/// compared). Breaks seen only there are tagged with the target.
immutable string[] extraTargets = ["x86_64-windows-msvc"];

string[] compareTargets(string baselineDir, string repo, string compiler)
{
    auto breaks = compare(extract(baselineDir, compiler), extract(repo, compiler));
    foreach (t; extraTargets)
        foreach (b; compare(extract(baselineDir, compiler, t), extract(repo, compiler, t)))
            if (!breaks.canFind(b))
                breaks ~= b ~ " [" ~ t ~ "]";
    breaks.sort();
    return breaks;
}

// ---------------------------------------------------------------- baselines

/// Newest `vN.x.y` tag (no prerelease) among `tags`, without the `v`.
string newestRelease(string[] tags, string major)
{
    import std.algorithm : maxElement;
    auto re = ctRegex!`^v(\d+)\.(\d+)\.(\d+)$`;
    int[3][] found;
    foreach (t; tags)
    {
        auto c = matchFirst(t.strip, re);
        if (!c.empty && c[1] == major)
            found ~= [c[1].to!int, c[2].to!int, c[3].to!int];
    }
    if (!found.length)
        return "";
    auto best = found.maxElement!(a => cast(long) a[1] * 1_000_000 + a[2]);
    return format("%s.%s.%s", best[0], best[1], best[2]);
}

// ---------------------------------------------------------------- suppressions

/// Default suppressions file, relative to the repository root.
enum suppressionsFile = "api-compat-suppressions.txt";

/// Parse a suppressions file: one break line per entry, exactly as the
/// checker prints it (`<baseline tag> BREAK <path>: <what>`), optionally with
/// a trailing ` [<target>]`. Blank lines and lines starting with `#` are ignored.
string[] parseSuppressions(string text)
{
    string[] out_;
    foreach (l; text.splitLines)
    {
        const t = l.strip;
        if (t.length && !t.startsWith("#"))
            out_ ~= t;
    }
    return out_;
}

/// Whether suppression entry `e` covers break line `b`.
///
/// Approvals stay valid across later *compatible* changes, so an approved
/// break keeps matching after:
/// - reordering overloads (`; now: ` list): the entry is keyed on the full
///   overload set, so every overload it names must still exist and no
///   overload may be added or removed (any such change to the symbol, e.g.
///   narrowing one of its overloads, needs a fresh approval);
/// - adding default arguments to an approved overload: a `(defaults MASK)`
///   label matches when it keeps every default the entry recorded;
/// - relaxing an approved overload: a `protected` or `final` the entry
///   recorded may be dropped (but a newly protected or final overload does
///   not match);
/// - appending fields after an approved layout change: the current layout
///   must start with the approved one.
/// Replacing the approved overload again, removing one of its defaults, or
/// reordering/removing approved fields does not match.
bool suppressionCovers(string e, string b)
{
    if (e == b)
        return true;
    import std.string : indexOf;
    // A target tag must match exactly.
    static string tag(string s)
    {
        auto c = matchFirst(s, ctRegex!` \[[^\]]+\]$`);
        return c.empty ? "" : c[0];
    }
    const et = tag(e), bt = tag(b);
    if (et != bt)
        return false;
    e = e[0 .. $ - et.length];
    b = b[0 .. $ - bt.length];

    enum sep = "; now: ";
    const ei = e.indexOf(sep), bi = b.indexOf(sep);
    if (ei >= 0 && bi >= 0)
    {
        if (e[0 .. ei] != b[0 .. bi])
            return false;
        const have = backticked(b[bi + sep.length .. $]);
        const want = backticked(e[ei + sep.length .. $]);
        // An approved `now: none` (a removal) must not approve a later
        // replacement: an empty list only matches an empty list.
        if (!want.length)
            return !have.length;
        // Key the approval on the whole set: a one-to-one match, so an added,
        // removed or narrowed overload invalidates it.
        if (want.length != have.length)
            return false;
        // A complete bipartite matching (augmenting paths): a greedy first
        // match could take the only partner a later label needs.
        return perfectMatch(want.length, have.length,
            (size_t w, size_t h) => labelKeepsDefaults(want[w], have[h]));
    }
    if (ei >= 0 || bi >= 0)
        return false;

    enum lay = ") to (";
    if (e.indexOf("public field layout changed from (") >= 0)
    {
        const el = e.indexOf(lay), bl = b.indexOf(lay);
        if (el < 0 || bl < 0 || e[0 .. el] != b[0 .. bl] || !e.endsWith(")") || !b.endsWith(")"))
            return false;
        const want = e[el + lay.length .. $ - 1];
        const have = b[bl + lay.length .. $ - 1];
        return want.length == 0 ? true : have.startsWith(want ~ ", ");
    }
    return false;
}

/// Whether every left node `0 .. n` can be matched to a distinct right node
/// `0 .. m` along `edge` (Kuhn's augmenting-path algorithm).
private bool perfectMatch(size_t n, size_t m, scope bool delegate(size_t, size_t) edge)
{
    auto owner = new ptrdiff_t[m];
    owner[] = -1;
    bool augment(size_t w, bool[] seen)
    {
        foreach (h; 0 .. m)
            if (!seen[h] && edge(w, h))
            {
                seen[h] = true;
                if (owner[h] < 0 || augment(cast(size_t) owner[h], seen))
                {
                    owner[h] = w;
                    return true;
                }
            }
        return false;
    }
    foreach (w; 0 .. n)
        if (!augment(w, new bool[m]))
            return false;
    return true;
}

/// The backtick-quoted items of a `now:` list.
private string[] backticked(string s)
{
    string[] r;
    foreach (m; matchAll(s, ctRegex!("`([^`]*)`")))
        r ~= m[1];
    return r;
}

/// Whether overload label `have` is the approved label `want`, possibly with
/// more default arguments (never fewer), and possibly relaxed: a `protected` or
/// `final` prefix the approval recorded may be gone, but none may be added.
private bool labelKeepsDefaults(string want, string have)
{
    if (want == have)
        return true;
    static bool take(ref string l, string prefix)
    {
        if (!l.startsWith(prefix))
            return false;
        l = l[prefix.length .. $];
        return true;
    }
    const wantProtected = take(want, "protected "), haveProtected = take(have, "protected ");
    const wantFinal = take(want, "final "), haveFinal = take(have, "final ");
    if ((haveProtected && !wantProtected) || (haveFinal && !wantFinal))
        return false;
    if (want == have)
        return true;
    static void split(string l, out string base, out string mask)
    {
        auto c = matchFirst(l, ctRegex!`^(.*) \(defaults ([01]+)\)$`);
        if (c.empty)
            base = l;
        else
        {
            base = c[1];
            mask = c[2];
        }
    }
    string wb, wm, hb, hm;
    split(want, wb, wm);
    split(have, hb, hm);
    if (wb != hb || !hm.length)
        return false;
    if (!wm.length)
        return true; // no defaults approved: any added default keeps it
    if (wm.length != hm.length)
        return false;
    foreach (i; 0 .. wm.length)
        if (wm[i] == '1' && hm[i] != '1')
            return false;
    return true;
}

unittest // approvals survive added defaults, but not removed ones
{
    const approved = "v1.0.0 BREAK m.f: function overload `void f(int)` changed or removed; now: `void f(string)`";
    const added = "v1.0.0 BREAK m.f: function overload `void f(int)` changed or removed; now: `void f(string) (defaults 1)`";
    assert(suppressionCovers(approved, added));
    assert(suppressionCovers(approved ~ " [x86_64-windows-msvc]", added ~ " [x86_64-windows-msvc]"));
    assert(!suppressionCovers(approved, added ~ " [x86_64-windows-msvc]"));
    const two = "v1.0.0 BREAK m.g: function overload `void g(int, int)` changed or removed; now: `void g(string, int) (defaults 01)`";
    const more = "v1.0.0 BREAK m.g: function overload `void g(int, int)` changed or removed; now: `void g(string, int) (defaults 11)`";
    const fewer = "v1.0.0 BREAK m.g: function overload `void g(int, int)` changed or removed; now: `void g(string, int) (defaults 10)`";
    const none = "v1.0.0 BREAK m.g: function overload `void g(int, int)` changed or removed; now: `void g(string, int)`";
    assert(suppressionCovers(two, more));
    assert(!suppressionCovers(two, fewer));
    assert(!suppressionCovers(two, none));
    // A different replacement still needs approval.
    assert(!suppressionCovers(approved, "v1.0.0 BREAK m.f: function overload `void f(int)` changed or removed; now: `void f(long) (defaults 1)`"));
}

unittest // overload-set approvals use a complete matching, not a greedy one
{
    enum p = "v1.0.0 BREAK m.h: function overload `void h(int, int, int)` changed or removed; now: ";
    enum lbl = "void h(string, int, int) (defaults ";
    const approved = p ~ "`" ~ lbl ~ "001)`, `" ~ lbl ~ "010)`";
    // Greedy would pair 001 with 011 and then fail 010; 001->101, 010->011 works.
    assert(suppressionCovers(approved, p ~ "`" ~ lbl ~ "011)`, `" ~ lbl ~ "101)`"));
    // A current set that drops an approved default still fails.
    assert(!suppressionCovers(approved, p ~ "`" ~ lbl ~ "011)`, `" ~ lbl ~ "100)`"));
}

unittest // approved layout changes survive appended fields only
{
    const approved = "v1.0.0 BREAK m.S: public field layout changed from (int a, int b) to (int b, int a)";
    assert(suppressionCovers(approved, "v1.0.0 BREAK m.S: public field layout changed from (int a, int b) to (int b, int a, int c)"));
    assert(!suppressionCovers(approved, "v1.0.0 BREAK m.S: public field layout changed from (int a, int b) to (int b, int c, int a)"));
    assert(!suppressionCovers(approved, "v1.0.0 BREAK m.S: public field layout changed from (int a, int b) to (int b)"));
    assert(!suppressionCovers(approved, "v1.0.0 BREAK m.S: public field layout changed from (int a, int b) to (int b, int ab)"));
    assert(!suppressionCovers(approved, "v2.0.0 BREAK m.S: public field layout changed from (int a, int b) to (int b, int a, int c)"));
    assert(!suppressionCovers(approved, "v1.0.0 BREAK m.S: public field layout changed from (int a, int b) to (int b, int a, int c) [x86_64-windows-msvc]"));
    assert(suppressionCovers(approved ~ " [t]", "v1.0.0 BREAK m.S: public field layout changed from (int a, int b) to (int b, int a, int c) [t]"));
}

unittest
{
    const removal = "v1.0.0 BREAK m.f: function overload `void f(int)` changed or removed; now: none";
    const replaced = "v1.0.0 BREAK m.f: function overload `void f(int)` changed or removed; now: `void f(string)`";
    string[] rem, ok;
    applySuppressions([replaced["v1.0.0 ".length .. $]], [removal], "v1.0.0", rem, ok);
    assert(rem.length == 1 && ok.length == 0);
    rem = null; ok = null;
    applySuppressions([removal["v1.0.0 ".length .. $]], [removal], "v1.0.0", rem, ok);
    assert(rem.length == 0 && ok.length == 1);
}

/// Split `breaks` into those not covered by `suppressions` and those that are.
/// Breaks are prefixed with `baselineTag`, so an entry only approves a break
/// against the release it was recorded for. An entry without a target tag
/// also covers the same break on every target.
void applySuppressions(string[] rawBreaks, string[] suppressions, string baselineTag,
    out string[] remaining, out string[] approved)
{
    if (!baselineTag.length)
        throw new Exception("applySuppressions needs a baseline tag");
    foreach (raw; rawBreaks)
    {
        string b = baselineTag ~ " " ~ raw;
        auto untagged = b;
        auto c = matchFirst(b, ctRegex!`^(.*) \[[^\]]+\]$`);
        if (!c.empty)
            untagged = c[1];
        if (suppressions.any!(e => suppressionCovers(e, b) || suppressionCovers(e, untagged)))
            approved ~= b;
        else
            remaining ~= b;
    }
}

// ---------------------------------------------------------------- main

int main(string[] args)
{
    string baselineDir, baselineTag, repo = ".", major, compiler = "ldc2", suppressPath;
    bool dump;
    for (size_t i = 1; i < args.length; i++)
    {
        string next()
        {
            if (i + 1 >= args.length)
                throw new Exception(args[i] ~ " needs a value");
            return args[++i];
        }

        switch (args[i])
        {
        case "--baseline-dir": baselineDir = next(); break;
        case "--baseline-tag": baselineTag = next(); break;
        case "--repo": repo = next(); break;
        case "--print-baseline-major": major = next(); break;
        case "--compiler": compiler = next(); break;
        case "--suppressions": suppressPath = next(); break;
        case "--dump": dump = true; break;
        default:
            stderr.writeln("api-compat: unknown argument ", args[i]);
            return 2;
        }
    }
    try
    {
        if (major.length)
        {
            auto r = execute(["git", "-C", repo, "tag", "--list", "v" ~ major ~ ".*"]);
            if (r.status != 0)
                throw new Exception("git tag failed: " ~ r.output);
            const v = newestRelease(r.output.splitLines, major);
            if (v.length)
                writeln(v);
            return 0;
        }
        if (dump)
        {
            auto api = extract(repo, compiler);
            foreach (k; api.keys.sort)
                writeln(k, " ", api[k].overloads, api[k].type, api[k].value, api[k].fields);
            return 0;
        }
        if (!baselineDir.length)
        {
            stderr.writeln("api-compat: need --baseline-dir, --print-baseline-major or --dump");
            return 2;
        }
        if (!baselineTag.length)
        {
            stderr.writeln("api-compat: --baseline-dir needs --baseline-tag (the release it holds)");
            return 2;
        }
        string[] suppressions;
        const sp = suppressPath.length ? suppressPath : buildPath(repo, suppressionsFile);
        if (exists(sp))
            suppressions = parseSuppressions(readText(sp));
        else if (suppressPath.length)
            throw new Exception("suppressions file not found: " ~ suppressPath);
        string[] breaks, approved;
        applySuppressions(compareTargets(baselineDir, repo, compiler), suppressions, baselineTag,
            breaks, approved);
        foreach (b; approved)
            writeln("APPROVED ", b);
        if (approved.length)
            writeln(format("%s approved break(s) listed in %s.", approved.length, sp));
        foreach (b; breaks)
            writeln(b);
        if (breaks.length)
        {
            writeln(format("%s breaking API change(s) compared with %s.", breaks.length, baselineDir));
            return 1;
        }
        writeln("No breaking API changes.");
        return 0;
    }
    catch (Exception e)
    {
        stderr.writeln("api-compat: ", e.msg);
        return 2;
    }
}

// ---------------------------------------------------------------- tests

version (unittest)
{
    /// Compile a one-module `camunda.t` before/after pair and compare.
    string[] diff(string before, string after, string triple = "")
    {
        Api ex(string src)
        {
            const dir = buildPath(tempDir, format("api-compat-test-%s", randomSuffix()));
            mkdirRecurse(buildPath(dir, "source", "camunda"));
            scope (exit)
                rmdirRecurse(dir);
            write(buildPath(dir, "source", "camunda", "t.d"), "module camunda.t;\n" ~ src);
            return extract(dir, "ldc2", triple);
        }

        return compare(ex(before), ex(after));
    }

    bool has(string[] breaks, string needle)
    {
        return breaks.any!(b => b.canFind(needle));
    }
}

unittest // no break: identical, additions, widened attributes, added defaults
{
    enum before = q{
        struct S { int a; int b; void m() {} }
        enum E { x, y }
        int f(int a, string b) { return a; }
        class C { this(int) {} }
        alias A = int;
        template T(X) { alias T = X; }
    };
    enum after = q{
        struct S { int a; int b; int c; void m() {} void m2() {} }
        enum E { x, y, z }
        int f(int a, string b = "") pure nothrow @safe @nogc { return a; }
        int f(double) { return 0; }
        int g() { return 1; }
        class C { this(int) {} this() {} }
        alias A = int;
        template T(X) { alias T = X; }
        private int hidden;
    };
    assert(diff(before, before) == [], diff(before, before).join("\n"));
    auto d = diff(before, after);
    assert(d == [], d.join("\n"));
}

unittest // removed and renamed symbols
{
    auto d = diff(q{ int f() { return 0; } struct S {} }, q{ int g() { return 0; } });
    assert(has(d, "camunda.t.f: function removed"), d.join("\n"));
    assert(has(d, "camunda.t.S: struct removed"), d.join("\n"));
}

unittest // symbol made private
{
    auto d = diff(q{ int f() { return 0; } }, q{ private int f() { return 0; } });
    assert(has(d, "camunda.t.f: function removed"), d.join("\n"));
}

unittest // changed parameter type, parameter order, return type
{
    assert(has(diff(q{ void f(int) {} }, q{ void f(long) {} }), "camunda.t.f: function overload"));
    assert(has(diff(q{ void f(int, string) {} }, q{ void f(string, int) {} }), "camunda.t.f"));
    assert(has(diff(q{ int f() { return 0; } }, q{ long f() { return 0; } }), "camunda.t.f"));
    assert(has(diff(q{ void f(int) {} }, q{ void f(ref int) {} }), "camunda.t.f"));
}

unittest // removed default argument
{
    assert(has(diff(q{ void f(int a = 1) {} }, q{ void f(int a) {} }), "camunda.t.f"));
}

unittest // narrowed attributes
{
    assert(has(diff(q{ void f() @safe {} }, q{ void f() @system {} }), "camunda.t.f"));
    assert(has(diff(q{ void f() nothrow {} }, q{ void f() {} }), "camunda.t.f"));
    assert(has(diff(q{ void f() pure {} }, q{ void f() {} }), "camunda.t.f"));
    assert(has(diff(q{ void f() @nogc {} }, q{ void f() {} }), "camunda.t.f"));
    // @safe -> @trusted is still callable from @safe code.
    assert(diff(q{ void f() @safe {} }, q{ void f() @trusted {} }) == []);
}

unittest // removed enum member, changed value, changed base type
{
    assert(has(diff(q{ enum E { x, y } }, q{ enum E { x } }), "camunda.t.E.y: enum member removed"));
    assert(has(diff(q{ enum E { x = 1 } }, q{ enum E { x = 2 } }), "camunda.t.E.x: value changed"));
    assert(has(diff(q{ enum E : int { x } }, q{ enum E : long { x } }), "camunda.t.E: base type"));
}

unittest // struct / class layout
{
    assert(has(diff(q{ struct S { int a; int b; } }, q{ struct S { int b; int a; } }),
            "camunda.t.S: public field layout"));
    assert(has(diff(q{ struct S { int a; } }, q{ struct S { long a; } }), "camunda.t.S.a: type changed"));
    assert(has(diff(q{ struct S { int a; } }, q{ class S { int a; } }), "camunda.t.S: struct removed"));
    assert(has(diff(q{ interface I {} class C : I {} }, q{ interface I {} class C {} }),
            "camunda.t.C: no longer derives"));
}

unittest // aliases and templates
{
    assert(has(diff(q{ alias A = int; }, q{ alias A = long; }), "camunda.t.A: type changed"));
    assert(has(diff(q{ template T(X) { enum T = 1; } }, q{ template T(X, Y) { enum T = 1; } }),
            "camunda.t.T: template parameters or constraint"));
    // Template members (e.g. the generated operations mixin) carry source text only.
    assert(has(diff(q{ mixin template M() { void op(int a) {} } },
            q{ mixin template M() { void op(string a) {} } }), "camunda.t.M.op"));
    assert(diff(q{ mixin template M() { void op(int a) {} } },
            q{ mixin template M() { void op(int a = 0) {} } }) == []);
}

unittest // baseline selection ignores prereleases and other majors
{
    assert(newestRelease(["v11.0.0-alpha.9", "v8.8.0"], "11") == "");
    assert(newestRelease(["v11.0.0", "v11.2.0", "v11.10.1", "v11.10.0-rc.1", "v12.0.0"], "11") == "11.10.1");
}

unittest // template defaults, constraints and specialisations
{
    assert(diff(q{ template T(X) { enum T = 1; } }, q{ template T(X = int) { enum T = 1; } }) == []);
    assert(has(diff(q{ template T(X = int) { enum T = 1; } }, q{ template T(X) { enum T = 1; } }),
            "camunda.t.T: template parameters"));
    assert(has(diff(q{ template T(X) { enum T = 1; } },
            q{ template T(X) if (is(X == int)) { enum T = 1; } }), "camunda.t.T: template parameters"));
    assert(has(diff(q{ template T(X) { enum T = 1; } }, q{ template T(X : int) { enum T = 1; } }),
            "camunda.t.T: template parameters"));
}

unittest // public re-exports
{
    assert(has(diff(q{ public import std.conv : to, text; }, q{ public import std.conv : to; }),
            "re-exports `text`"));
    assert(has(diff(q{ public import std.conv; }, q{ import std.conv; }), "import removed"));
    assert(diff(q{ public import std.conv : to; }, q{ public import std.conv; }) == []);
}

unittest // removing a mixin invocation while keeping its template
{
    enum tmpl = q{ mixin template M() { void op() {} } };
    assert(has(diff(tmpl ~ q{ class C { mixin M; } }, tmpl ~ q{ class C { } }),
            "mixin invocation removed"));
    assert(diff(tmpl ~ q{ class C { mixin M; } }, tmpl ~ q{ class C { mixin M; } }) == []);
}

unittest // Windows-only declarations are compared on the Windows target
{
    enum before = q{ version (Windows) { struct W { int a; } } };
    // The host build only sees `version (Windows)` code on Windows.
    version (Windows)
        assert(has(diff(before, "", ""), "camunda.t.W: struct removed"));
    else
        assert(diff(before, "", "") == []);
    assert(has(diff(before, "", "x86_64-windows-msvc"), "camunda.t.W: struct removed"));
}

unittest // final / abstract class modifiers
{
    assert(has(diff(q{ class C {} }, q{ final class C {} }), "camunda.t.C: class made final"));
    assert(has(diff(q{ class C {} }, q{ abstract class C {} }), "camunda.t.C: class made abstract"));
    assert(has(diff(q{ class C {} }, q{ abstract: class C {} }), "camunda.t.C: class made abstract"));
    // Dropping a modifier, or one only mentioned in a comment, is fine.
    assert(diff(q{ final class C {} }, q{ class C {} }) == []);
    assert(diff(q{ abstract class C {} }, q{ class C {} }) == []);
    assert(diff(q{ class C {} }, q{ /// not final
        class C {} }) == []);
}

unittest // new required members on existing interfaces and abstract classes
{
    auto d = diff(q{ interface I { void a(); } }, q{ interface I { void a(); void b(); } });
    assert(has(d, "camunda.t.I: new required (abstract) member `b"), d.join("\n"));
    assert(has(diff(q{ abstract class A { void a() {} } },
            q{ abstract class A { void a() {} abstract void b(); } }), "camunda.t.A: new required"));
    // A class gaining an abstract member becomes abstract.
    assert(has(diff(q{ class A { } }, q{ class A { abstract void b(); } }), "class made abstract"));
    // Members with a default implementation require nothing of implementers.
    assert(diff(q{ interface I { void a(); } },
            q{ interface I { void a(); final void c() {} static void s() {} } }) == []);
    assert(diff(q{ abstract class A { abstract void a(); } },
            q{ abstract class A { abstract void a(); void c() {} } }) == []);
}

unittest // function attributes in text-only (template member) signatures
{
    enum before = q{ mixin template M() { void op(int a) {} } };
    // Widening attributes is compatible.
    auto d = diff(before, q{ mixin template M() { void op(int a) @safe pure nothrow @nogc {} } });
    assert(d == [], d.join("\n"));
    // Narrowing is not.
    assert(has(diff(q{ mixin template M() { void op(int a) @safe nothrow {} } },
            q{ mixin template M() { void op(int a) @safe {} } }), "camunda.t.M.op"));
    assert(has(diff(q{ mixin template M() { void op(int a) @safe {} } },
            q{ mixin template M() { void op(int a) @system {} } }), "camunda.t.M.op"));
    // Attributes inside the parameter list are still part of the type.
    assert(has(diff(q{ mixin template M() { void op(void delegate() nothrow a) {} } },
            q{ mixin template M() { void op(void delegate() a) {} } }), "camunda.t.M.op"));
}

unittest // parameter names are not part of a signature
{
    // A rename is source-compatible for positional callers (named arguments
    // are not part of the stability contract), in plain functions and in the
    // text-only signatures of template members (the generated REST mixin).
    assert(diff(q{ void op(int a) {} }, q{ void op(int b) {} }) == []);
    assert(diff(q{ mixin template M() { void op(int a) {} } },
            q{ mixin template M() { void op(int b) {} } }) == []);
    // Names glued to type punctuation are part of the type, not a name.
    assert(diff(q{ mixin template M() { void op(int[] a, int[3] b, void delegate() c) {} } },
            q{ mixin template M() { void op(int[] d, int[3] e, void delegate() f) {} } }) == []);
    // A changed default value is not a break; removing one is.
    assert(diff(q{ mixin template M() { void op(int a = 1 + 1) {} } },
            q{ mixin template M() { void op(int b = 2) {} } }) == []);
    assert(has(diff(q{ mixin template M() { void op(int a = f(1, "x")) {} } },
            q{ mixin template M() { void op(int a) {} } }), "camunda.t.M.op"));
    // The type itself is still compared.
    assert(has(diff(q{ mixin template M() { void op(int a) {} } },
            q{ mixin template M() { void op(long a) {} } }), "camunda.t.M.op"));
    // Unnamed parameters keep their types (a bare type is never a name).
    assert(has(diff(q{ mixin template M() { void op(int) {} } },
            q{ mixin template M() { void op(long) {} } }), "camunda.t.M.op"));
    assert(has(diff(q{ mixin template M() { void op(int, long) {} } },
            q{ mixin template M() { void op(string, long) {} } }), "camunda.t.M.op"));
    assert(has(diff(q{ mixin template M() { void op(int, long) {} } },
            q{ mixin template M() { void op(int, string) {} } }), "camunda.t.M.op"));
    assert(has(diff(q{ mixin template M() { void op(ref int) {} } },
            q{ mixin template M() { void op(ref long) {} } }), "camunda.t.M.op"));
    assert(has(diff(q{ mixin template M() { void op(const int) {} } },
            q{ mixin template M() { void op(const long) {} } }), "camunda.t.M.op"));
    // Named storage-class parameters still treat a rename as compatible.
    assert(diff(q{ mixin template M() { void op(ref int a, const long b) {} } },
            q{ mixin template M() { void op(ref int c, const long d) {} } }) == []);
}

unittest // added defaults on required members are compatible
{
    // Implementations of `void a(int)` still satisfy `void a(int = 0)`.
    assert(diff(q{ interface I { void a(int x); } },
            q{ interface I { void a(int x = 0); } }) == []);
    assert(diff(q{ abstract class A { abstract void a(int x); } },
            q{ abstract class A { abstract void a(int x = 0); } }) == []);
    // A genuinely new abstract member is still a break.
    assert(has(diff(q{ interface I { void a(int x); } },
            q{ interface I { void a(int x); void b(int y = 0); } }), "new required"));
    // A removed default is caught by the overload comparison.
    assert(has(diff(q{ interface I { void a(int x = 0); } },
            q{ interface I { void a(int x); } }), "camunda.t.I.a"));
}

unittest // intentionally changing metadata values are exempt
{
    // Regeneration and release stamping change these values; their presence
    // and type are still checked.
    assert(diff(q{ enum generatedSpecHash = "sha256:a"; enum generatedOperationCount = 1; },
            q{ enum generatedSpecHash = "sha256:b"; enum generatedOperationCount = 2; }) == []);
    // A domain enum value change is still a break.
    assert(has(diff(q{ enum E { x = 1 } }, q{ enum E { x = 2 } }), "camunda.t.E.x: value changed"));
    // Removing the metadata is still a break.
    assert(has(diff(q{ enum generatedOperationCount = 1; }, q{ }), "generatedOperationCount"));
}

unittest // defaults containing literals with separators/delimiters are stripped whole
{
    assert(stripDefaults(`void(string a = "x,y", int b)`) == `void(string a, int b)`);
    assert(stripDefaults(`void(string a = "x,z")`) == `void(string a)`);
    assert(stripDefaults(`void(string a = "q\",)", int b)`) == `void(string a, int b)`);
    assert(stripDefaults(`void(char c = ',', int b)`) == `void(char c, int b)`);
    assert(stripDefaults(`void(char c = '\'', int b)`) == `void(char c, int b)`);
    assert(stripDefaults("void(string a = `x,)`, int b)") == `void(string a, int b)`);
    assert(stripDefaults(`void(int[] a = [1, 2], int b)`) == `void(int[] a, int b)`);
}

unittest // visibility is tracked per overload
{
    assert(has(diff(q{ class C { void f() {} void f(int a) {} } },
            q{ class C { void f() {} protected void f(int a) {} } }), "camunda.t.C.f: function overload"));
    assert(diff(q{ class C { void f() {} protected void f(int a) {} } },
            q{ class C { void f() {} void f(int a) {} } }) == []);
}

unittest // storage-class labels apply to every later declaration in the scope
{
    assert(has(diff(q{ final class A {} class B {} }, q{ final: class A {} class B {} }),
            "camunda.t.B: class made final"));
    assert(has(diff(q{ class A {} interface I {} class B {} },
            q{ abstract: class A {} interface I {} class B {} }), "camunda.t.B: class made abstract"));
    // A label inside a nested body does not leak out.
    assert(diff(q{ class A { } class B {} }, q{ class A { final: void f() {} } class B {} }) == []);
}

unittest // anonymous enum members keep their base type
{
    assert(has(diff(q{ enum : uint { x = 1 } }, q{ enum : ulong { x = 1 } }), "camunda.t.x: type changed"));
    assert(diff(q{ enum : uint { x = 1 } }, q{ enum : uint { x = 1, y = 2 } }) == []);
}

unittest // wildcard imports do not cover renamed bindings
{
    assert(has(diff(q{ public import std.conv : convert = to; }, q{ public import std.conv; }),
            "no longer re-exports `convert=to`"));
    assert(diff(q{ public import std.conv : to; }, q{ public import std.conv; }) == []);
}

unittest // reordering mixed-visibility overloads is not a visibility change
{
    assert(diff(q{ class C { void f() {} protected void f(int a) {} } },
            q{ class C { protected void f(int a) {} void f() {} } }) == []);
}

unittest // static -> instance breaks; instance -> static breaks only overriders
{
    assert(has(diff(q{ class C { static C make() { return null; } } },
            q{ class C { C make() { return null; } } }), "camunda.t.C.make: function overload"));
    assert(has(diff(q{ struct S { static S make() { return S.init; } } },
            q{ struct S { S make() { return S.init; } } }), "camunda.t.S.make: function overload"));
    // instance -> static: callers via an instance still compile ...
    assert(diff(q{ struct S { S make() { return S.init; } } },
            q{ struct S { static S make() { return S.init; } } }) == []);
    assert(diff(q{ class C { final C make() { return null; } } },
            q{ class C { static C make() { return null; } } }) == []);
    // ... but overriders of a virtual method break.
    assert(has(diff(q{ class C { C make() { return null; } } },
            q{ class C { static C make() { return null; } } }), "camunda.t.C.make: function overload"));
    assert(has(diff(q{ interface I { I make(); } },
            q{ interface I { static I make() { return null; } } }), "camunda.t.I.make: function overload"));
    assert(diff(q{ struct S { static S make() { return S.init; } } },
            q{ struct S { static S make() { return S.init; } } }) == []);
}

unittest // a virtual method made final breaks overriders; the reverse does not
{
    assert(has(diff(q{ class C { void f() {} } }, q{ class C { final void f() {} } }),
            "camunda.t.C.f: function overload"));
    assert(has(diff(q{ interface I { void f(); } }, q{ interface I { final void f() {} } }),
            "camunda.t.I.f: function overload"));
    assert(has(diff(q{ class C { void f() {} } }, q{ class C { final: void f() {} } }),
            "camunda.t.C.f: function overload"));
    // Overridability is tracked per overload: finalising one overload is a
    // break even while another overload of the same name stays virtual.
    assert(has(diff(q{ class C { void f() {} void f(int) {} } },
            q{ class C { final void f() {} void f(int) {} } }), "camunda.t.C.f: function overload"));
    assert(diff(q{ class C { final void f() {} } }, q{ class C { void f() {} } }) == []);
    assert(diff(q{ class C { final void f() {} } }, q{ class C { final void f() {} } }) == []);
    assert(diff(q{ struct S { void f() {} } }, q{ struct S { void f() {} } }) == []);
}

unittest // public and export are equally visible
{
    assert(diff(q{ public int x; }, q{ export int x; }) == []);
    assert(diff(q{ export int x; }, q{ public int x; }) == []);
    assert(diff(q{ public struct S {} }, q{ export struct S {} }) == []);
    assert(has(diff(q{ class C { public int x; } }, q{ class C { protected int x; } }),
            "visibility narrowed from public to protected"));
}

unittest // suppressions approve listed breaks only, against their baseline, on any target if untagged
{
    auto sup = parseSuppressions("# comment\n\n  v11.0.0 BREAK camunda.t.f: function removed  \nv11.0.0 BREAK camunda.t.g: x [x86_64-windows-msvc]\n");
    assert(sup == ["v11.0.0 BREAK camunda.t.f: function removed", "v11.0.0 BREAK camunda.t.g: x [x86_64-windows-msvc]"]);
    string[] rem, ok;
    auto raw = [
        "BREAK camunda.t.f: function removed",
        "BREAK camunda.t.f: function removed [x86_64-windows-msvc]",
        "BREAK camunda.t.g: x",
        "BREAK camunda.t.g: x [x86_64-windows-msvc]",
        "BREAK camunda.t.h: function removed",
    ];
    applySuppressions(raw, sup, "v11.0.0", rem, ok);
    assert(rem == ["v11.0.0 BREAK camunda.t.g: x", "v11.0.0 BREAK camunda.t.h: function removed"], rem.join("\n"));
    assert(ok.length == 3);
    // After a later release, the old approvals no longer apply.
    string[] rem2, ok2;
    applySuppressions(raw, sup, "v11.1.0", rem2, ok2);
    assert(ok2.length == 0 && rem2.length == raw.length);
}

unittest // an approved signature change does not approve a different replacement
{
    auto a = diff(q{ void f(int) {} }, q{ void f(string) {} });
    auto b = diff(q{ void f(int) {} }, q{ void f(double) {} });
    assert(a.length == 1 && b.length == 1, a.join("\n") ~ b.join("\n"));
    assert(a[0] != b[0], a[0]);
    string[] rem, ok;
    applySuppressions(b, ["v11.0.0 " ~ a[0]], "v11.0.0", rem, ok);
    assert(ok.length == 0 && rem.length == 1);
}

unittest // successive default removals and template replacements need fresh approvals
{
    auto a = diff(q{ void f(int a = 0, int b = 0) {} }, q{ void f(int a, int b = 0) {} });
    auto b = diff(q{ void f(int a = 0, int b = 0) {} }, q{ void f(int a, int b) {} });
    assert(a.length == 1 && b.length == 1, a.join("\n") ~ b.join("\n"));
    string[] rem, ok;
    applySuppressions(b, ["v11.0.0 " ~ a[0]], "v11.0.0", rem, ok);
    assert(ok.length == 0 && rem.length == 1, a[0] ~ "\n" ~ b[0]);
    auto t1 = diff(q{ void g(T)(T x) {} }, q{ void g(T, U)(T x) {} });
    auto t2 = diff(q{ void g(T)(T x) {} }, q{ void g(T, U, V)(T x) {} });
    assert(t1.length == 1 && t2.length == 1, t1.join("\n") ~ t2.join("\n"));
    string[] rem2, ok2;
    applySuppressions(t2, ["v11.0.0 " ~ t1[0]], "v11.0.0", rem2, ok2);
    assert(ok2.length == 0 && rem2.length == 1, t1[0] ~ "\n" ~ t2[0]);
}

unittest // distinct merged template overloads stay distinct when one gains a default
{
    // Same template parameters and no constraint: only the eponymous
    // function tells them apart.
    enum base = q{ void f(T)(T x) {} void f(T)(T[] x) {} void f(T)(T* x) {} };
    auto a = diff(base, q{ void f(T)(T x) {} void f(T)(T[] x) {} });
    auto b = diff(base, q{ void f(T = int)(T x) {} void f(T)(T[] x) {} });
    assert(a.length == 2 && b.length == 2, a.join("\n") ~ b.join("\n"));
    auto approvals = a.map!(x => "v11.0.0 " ~ x).array;
    string[] rem, ok;
    applySuppressions(b, approvals, "v11.0.0", rem, ok);
    assert(rem.length == 0 && ok.length == 2, a.join("\n") ~ "\n" ~ b.join("\n"));
    // Removing a second overload still invalidates the approval.
    auto c = diff(base, q{ void f(T = int)(T x) {} });
    string[] rem2, ok2;
    applySuppressions(c, approvals, "v11.0.0", rem2, ok2);
    assert(ok2.length == 0 && rem2.length == c.length, c.join("\n"));
}

unittest // an approval for a virtual replacement does not cover a final one
{
    auto a = diff(q{ class C { void f(int x = 0) {} } }, q{ class C { void f(int x) {} } });
    auto b = diff(q{ class C { void f(int x = 0) {} } }, q{ class C { final void f(int x) {} } });
    assert(a.length == 1 && b.length == 1, a.join("\n") ~ b.join("\n"));
    string[] rem, ok;
    applySuppressions(b, ["v11.0.0 " ~ a[0]], "v11.0.0", rem, ok);
    assert(ok.length == 0 && rem.length == 1, a[0] ~ "\n" ~ b[0]);
    // Static members already read as `static`, not `final static`.
    assert(!diff(q{ class C { void f(int x = 0) {} } }, q{ class C { static void f(int x) {} } })
            .join.canFind("final static"));
}

unittest // approvals survive relaxed visibility or overridability, not narrowed
{
    static string[] covered(string base, string approved, string now)
    {
        auto a = diff(base, approved), b = diff(base, now);
        assert(a.length == 1 && b.length == 1, a.join("\n") ~ "\n--\n" ~ b.join("\n"));
        string[] rem, ok;
        applySuppressions(b, ["v11.0.0 " ~ a[0]], "v11.0.0", rem, ok);
        return ok;
    }
    // A final replacement made virtual again keeps its approval ...
    assert(covered(q{ class C { void f(int x = 0) {} } }, q{ class C { final void f(int x) {} } },
            q{ class C { void f(int x) {} } }).length == 1);
    // ... and a protected one made public.
    assert(covered(q{ class C { void f(int) {} } }, q{ class C { protected void f(string) {} } },
            q{ class C { void f(string) {} } }).length == 1);
    // Narrowing the approved replacement needs a fresh approval.
    assert(covered(q{ class C { void f(int) {} } }, q{ class C { void f(string) {} } },
            q{ class C { protected void f(string) {} } }).length == 0);
    assert(covered(q{ class C { void f(int) {} } }, q{ class C { void f(string) {} } },
            q{ class C { final void f(string) {} } }).length == 0);
}

unittest // an approval is keyed on the full overload set: reordering keeps it
{
    auto a = diff(q{ void f(int) {} }, q{ void f() {} void f(string) {} });
    auto b = diff(q{ void f(int) {} }, q{ void f(string) {} void f() {} });
    assert(a.length == 1 && b.length == 1);
    assert(a[0] == b[0], a[0] ~ "\n" ~ b[0]);
    string[] rem, ok;
    applySuppressions(b, ["v11.0.0 " ~ a[0]], "v11.0.0", rem, ok);
    assert(ok.length == 1 && rem.length == 0, rem.join("\n"));
    // ... but an added overload changes the set and needs a fresh approval.
    auto c = diff(q{ void f(int) {} }, q{ void f(string) {} });
    string[] rem1, ok1;
    applySuppressions(a, ["v11.0.0 " ~ c[0]], "v11.0.0", rem1, ok1);
    assert(ok1.length == 0 && rem1.length == 1);
    // ... and approvals do not cross targets.
    string[] rem2, ok2;
    applySuppressions([a[0] ~ " [x86_64-windows-msvc]"], ["v11.0.0 " ~ a[0] ~ " [other]"], "v11.0.0", rem2, ok2);
    assert(ok2.length == 0);
}

unittest // narrowing an overload after approval re-requires approval
{
    const base = q{ class C { void f(int) {} void f(long) {} void f(double) {} } };
    // Approved: f(int) replaced, f(double) made protected.
    auto a = diff(base, q{ class C { void f(string) {} void f(long) {} protected void f(double) {} } });
    assert(a.length == 2, a.join("\n"));
    // Later f(long) is narrowed too: every line must need fresh approval.
    auto b = diff(base, q{ class C { void f(string) {} protected void f(long) {} protected void f(double) {} } });
    assert(b.length == 3, b.join("\n"));
    string[] rem, ok;
    applySuppressions(b, a.map!(x => "v11.0.0 " ~ x).array, "v11.0.0", rem, ok);
    assert(ok.length == 0 && rem.length == 3, ok.join("\n"));
    // An unchanged tree keeps the approval.
    string[] rem2, ok2;
    applySuppressions(a, a.map!(x => "v11.0.0 " ~ x).array, "v11.0.0", rem2, ok2);
    assert(ok2.length == 2 && rem2.length == 0);
}

unittest // a response field made optional/nullable is a break
{
    auto b = diff(q{ import std.typecons : Nullable; struct R { string id; } },
        q{ import std.typecons : Nullable; struct R { Nullable!string id; } });
    assert(has(b, "camunda.t.R.id"), b.join("\n"));
}
