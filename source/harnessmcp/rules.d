/// Compile the rules stack.
///
/// The preamble is the always-on layer plus each skill's description.
/// `rules_read` returns one skill and the local files it links, in one response.
module harnessmcp.rules;

import std.array : appender, join;
import std.file : dirEntries, exists, isFile, readText, SpanMode;
import std.path : buildNormalizedPath, buildPath, dirName;
import std.string : indexOf, strip, stripRight;

import harnessmcp.files : canonicalPath, pathIsUnder, stripSep;

struct SkillInfo
{
    string name;
    string description;
    string file;
    string body;
}

struct RulesStack
{
    string root;
    string userLayer;
    SkillInfo[] skills;
}

struct FrontMatter
{
    string name;
    string description;
    string body;
}

private string unquote(string s) pure @safe
{
    s = s.strip;
    if (s.length >= 2 && ((s[0] == '"' && s[$ - 1] == '"') || (s[0] == '\'' && s[$ - 1] == '\'')))
        return s[1 .. $ - 1];
    return s;
}

FrontMatter parseFrontMatter(string text) pure @safe
{
    FrontMatter f;
    if (text.length < 3 || text[0 .. 3] != "---")
    {
        f.body = text;
        return f;
    }
    auto rest = text[3 .. $];
    if (rest.length && (rest[0] == '\n' || rest[0] == '\r'))
        rest = rest.stripLeft;
    auto end = indexOf(rest, "\n---");
    if (end < 0)
    {
        f.body = text;
        return f;
    }
    auto yaml = rest[0 .. end];
    f.body = rest[end + 4 .. $];
    if (f.body.length && f.body[0] == '\n')
        f.body = f.body[1 .. $];
    bool folding;
    string[] desc;
    foreach (raw; yaml.splitLinesLocal)
    {
        auto line = raw.stripRight;
        if (folding)
        {
            if (line.length && (line[0] == ' ' || line[0] == '\t'))
            {
                desc ~= line.strip;
                continue;
            }
            folding = false;
        }
        auto colon = indexOf(line, ':');
        if (colon < 0)
            continue;
        auto key = line[0 .. colon].strip;
        auto val = line[colon + 1 .. $].strip;
        if (key == "name")
            f.name = unquote(val);
        else if (key == "description")
        {
            if (val == ">-" || val == ">" || val == "|" || val == "|-")
                folding = true;
            else
                f.description = unquote(val);
        }
    }
    if (desc.length)
        f.description = desc.join(" ");
    return f;
}

private string[] splitLinesLocal(string s) pure @safe
{
    string[] lines;
    size_t start;
    foreach (i, c; s)
    {
        if (c == '\n')
        {
            auto end = i;
            if (end > start && s[end - 1] == '\r')
                end--;
            lines ~= s[start .. end];
            start = i + 1;
        }
    }
    if (start <= s.length)
    {
        auto tail = s[start .. $];
        if (tail.length && tail[$ - 1] == '\r')
            tail = tail[0 .. $ - 1];
        lines ~= tail;
    }
    return lines;
}

private string stripLeft(string s) pure @safe
{
    size_t i;
    while (i < s.length && (s[i] == '\n' || s[i] == '\r'))
        i++;
    return s[i .. $];
}

RulesStack loadRules(string root)
{
    RulesStack stack;
    stack.root = root;
    auto userPath = buildPath(root, "user.md");
    if (exists(userPath) && isFile(userPath))
        stack.userLayer = readText(userPath);
    auto skillsDir = buildPath(root, "skills");
    if (!exists(skillsDir))
        return stack;
    foreach (entry; dirEntries(skillsDir, "SKILL.md", SpanMode.depth))
    {
        auto text = readText(entry.name);
        auto front = parseFrontMatter(text);
        SkillInfo info;
        info.file = entry.name;
        info.body = front.body;
        info.description = front.description;
        info.name = front.name.length ? front.name : dirName(entry.name).baseNameSafe;
        stack.skills ~= info;
    }
    import std.algorithm.sorting : sort;

    sort!((a, b) => a.name < b.name)(stack.skills);
    return stack;
}

private string baseNameSafe(string path) pure @safe
{
    import std.path : baseName;

    return baseName(path);
}

string buildPreamble(const(RulesStack) stack) @safe
{
    auto app = appender!string();
    app.put("# Rules preamble\n\n");
    app.put("This is the always-on layer and the skill index. Skill bodies are not included.\n");
    app.put("Call rules_read with a skill name to get that skill and its linked local detail in one response.\n\n");
    app.put("## Always on\n\n");
    if (stack.userLayer.length)
        app.put(stack.userLayer);
    else
        app.put("(no user.md in this rules root)\n");
    if (stack.userLayer.length && stack.userLayer[$ - 1] != '\n')
        app.put("\n");
    app.put("\n## Skills\n\n");
    if (stack.skills.length == 0)
        app.put("(no skills)\n");
    foreach (skill; stack.skills)
    {
        app.put("- ");
        app.put(skill.name);
        app.put(": ");
        app.put(skill.description.length ? skill.description : "(no description)");
        app.put("\n");
    }
    app.put("\nBytes: ");
    import std.conv : to;

    auto text = app.data;
    return text ~ (text.length + 16).to!string ~ "\n";
}

string readRule(const(RulesStack) stack, string id) @safe
{
    import std.conv : to;

    id = id.strip;
    if (id.length >= 6 && id[0 .. 6] == "skill:")
        id = id[6 .. $].strip;
    if (id == "user" || id == "user.md")
        return stack.userLayer.length ? stack.userLayer : "(no user.md)";
    if (id.length > 8 && id[0 .. 8] == "general/")
        return readUnderRoot(stack.root, buildPath(stack.root, id));
    if (id.length > 8 && id[0 .. 8] == "general:")
        return readUnderRoot(stack.root, buildPath(stack.root, "general", id[8 .. $] ~ ".md"));
    foreach (skill; stack.skills)
    {
        if (skill.name != id)
            continue;
        auto flat = inlineLocal(stack.root, skill.file, skill.body, 48_000);
        return "# " ~ skill.name ~ "\n\n" ~ flat;
    }
    return "No rule named " ~ id ~ ". Call rules_preamble for the index.";
}

private string readUnderRoot(string root, string path) @safe
{
    if (!exists(path) || !isFile(path))
        return "That rule file is not in the stack.";
    auto canon = canonicalPath(path);
    auto rootCanon = canonicalPath(root);
    if (canon.length == 0 || rootCanon.length == 0 || !pathIsUnder(rootCanon, canon))
        return "That path is outside the rules root.";
    auto text = readText(canon);
    if (text.length > 48_000)
        return text[0 .. 48_000] ~ "\n\n(truncated)";
    return text;
}

private string inlineLocal(string rulesRoot, string fromFile, string body, size_t cap) @safe
{
    auto app = appender!string();
    size_t i;
    size_t added;
    bool[string] seen;
    while (i < body.length)
    {
        auto rel = indexOf(body[i .. $], "](");
        if (rel < 0)
        {
            app.put(body[i .. $]);
            break;
        }
        app.put(body[i .. i + rel + 2]);
        i += rel + 2;
        auto end = indexOf(body[i .. $], ')');
        if (end < 0)
        {
            app.put(body[i .. $]);
            break;
        }
        auto target = body[i .. i + end];
        app.put(target);
        app.put(")");
        i += end + 1;
        if (added >= cap)
            continue;
        auto resolved = resolveLocal(rulesRoot, fromFile, target);
        if (resolved.length == 0 || (resolved in seen))
            continue;
        seen[resolved] = true;
        auto chunk = readText(resolved);
        if (added + chunk.length > cap)
            chunk = chunk[0 .. cap - added] ~ "\n(truncated)";
        app.put("\n\n");
        app.put(chunk);
        if (chunk.length == 0 || chunk[$ - 1] != '\n')
            app.put("\n");
        added += chunk.length;
    }
    return app.data;
}

private string resolveLocal(string rulesRoot, string fromFile, string target) @safe
{
    target = target.strip;
    auto hash = indexOf(target, '#');
    if (hash >= 0)
        target = target[0 .. hash];
    target = target.strip;
    if (target.length == 0)
        return null;
    if (target.length >= 7 && target[0 .. 7] == "http://")
        return null;
    if (target.length >= 8 && target[0 .. 8] == "https://")
        return null;
    auto candidate = buildNormalizedPath(dirName(fromFile), target);
    if (!exists(candidate) || !isFile(candidate))
        return null;
    auto canon = canonicalPath(candidate);
    auto root = canonicalPath(rulesRoot);
    if (canon.length == 0 || root.length == 0)
        return null;
    if (!pathIsUnder(stripSep(root), stripSep(canon)) && canon != root)
        return null;
    return canon;
}

unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;

    auto root = buildPath(tempDir, "harness-mcp-rules-" ~ randomUUID.toString);
    mkdirRecurse(buildPath(root, "skills", "demo"));
    mkdirRecurse(buildPath(root, "general"));
    scope (exit)
        rmdirRecurse(root);
    write(buildPath(root, "user.md"), "# User\n\n- Always keep the index small.\n");
    write(buildPath(root, "general", "demo-detail.md"), "INLINED-DETAIL-MARKER\n");
    write(buildPath(root, "skills", "demo", "SKILL.md"),
        "---\nname: demo\ndescription: >-\n  Use when the task says demo-marker-index.\n---\n"
        ~ "Body has BODY-MARKER-UNIQUE.\n\nSee [detail](../../general/demo-detail.md).\n");
    auto stack = loadRules(root);
    assert(stack.skills.length == 1);
    assert(stack.skills[0].name == "demo");
    auto pre = buildPreamble(stack);
    assert(indexOf(pre, "demo-marker-index") >= 0);
    assert(indexOf(pre, "BODY-MARKER-UNIQUE") < 0);
    assert(indexOf(pre, "Always keep the index small") >= 0);
    auto full = readRule(stack, "demo");
    assert(indexOf(full, "BODY-MARKER-UNIQUE") >= 0);
    assert(indexOf(full, "INLINED-DETAIL-MARKER") >= 0);
}
