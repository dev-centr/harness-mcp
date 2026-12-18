/// Direct file tools. The root list is the jail. The terminal does not use it.
module harnessmcp.files;

import std.file : dirEntries, exists, getSize, isDir, isFile, mkdirRecurse, readText, remove, SpanMode, write;
import std.path : baseName, buildPath, dirName, isAbsolute;
import std.string : indexOf, replace, toLower;
import std.utf : toUTF8, toUTF16z;

version (Windows)
{
    import core.sys.windows.windows;
    import core.sys.windows.winbase : GetFinalPathNameByHandleW;
}

private char fold(char c) @safe @nogc pure nothrow
{
    version (Windows)
    {
        if (c >= 'A' && c <= 'Z')
            return cast(char) (c + 32);
        if (c == '/')
            return '\\';
    }
    return c;
}

/// Drop a trailing separator. Keeps a Windows drive root (`C:\`) and `/`.
scope const(char)[] stripSep(scope const(char)[] p) @safe @nogc pure nothrow
{
    while (p.length > 1 && (p[$ - 1] == '\\' || p[$ - 1] == '/'))
    {
        version (Windows)
        {
            if (p.length == 3 && p[1] == ':')
                break;
        }
        p = p[0 .. $ - 1];
    }
    return p;
}

bool isDriveRoot(scope const(char)[] p) @safe @nogc pure nothrow
{
    auto s = stripSep(p);
    version (Windows)
    {
        return s.length == 3 && s[1] == ':';
    }
    else
        return s.length == 1 && s[0] == '/';
}

/// `child` is `root` or a path inside it. Both should already be canonical.
bool pathIsUnder(scope const(char)[] root, scope const(char)[] child) @safe @nogc pure nothrow
{
    root = stripSep(root);
    child = stripSep(child);
    if (root.length == 0 || child.length < root.length)
        return false;
    foreach (i; 0 .. root.length)
    {
        if (fold(root[i]) != fold(child[i]))
            return false;
    }
    if (child.length == root.length)
        return true;
    auto n = fold(child[root.length]);
    version (Windows)
        return n == '\\';
    else
        return n == '/';
}

bool hasSecretSegment(scope const(char)[] path) @safe @nogc pure nothrow
{
    size_t start = 0;
    foreach (i; 0 .. path.length + 1)
    {
        if (i == path.length || path[i] == '\\' || path[i] == '/')
        {
            auto seg = path[start .. i];
            if (segEquals(seg, ".ssh") || segEquals(seg, ".gnupg"))
                return true;
            start = i + 1;
        }
    }
    return false;
}

private bool segEquals(scope const(char)[] a, scope const(char)[] b) @safe @nogc pure nothrow
{
    if (a.length != b.length)
        return false;
    foreach (i; 0 .. a.length)
        if (fold(a[i]) != fold(b[i]))
            return false;
    return true;
}

/// Final path of an existing file or directory. Empty when it cannot be resolved.
string canonicalPath(string path) @trusted
{
    version (Windows)
    {
        if (path.length == 0)
            return null;
        auto w = toUTF16z(path);
        HANDLE h = CreateFileW(w, 0,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, null);
        if (h == INVALID_HANDLE_VALUE)
            return null;
        scope (exit)
            CloseHandle(h);
        wchar[] buf = new wchar[](1024);
        auto n = GetFinalPathNameByHandleW(h, buf.ptr, cast(uint) buf.length, 0);
        if (n == 0)
            return null;
        if (n >= buf.length)
        {
            buf.length = n + 1;
            n = GetFinalPathNameByHandleW(h, buf.ptr, cast(uint) buf.length, 0);
            if (n == 0)
                return null;
        }
        string s = toUTF8(buf[0 .. n]);
        if (s.length >= 8 && s[0 .. 8] == `\\?\UNC\`)
            return `\\` ~ s[8 .. $];
        if (s.length >= 4 && s[0 .. 4] == `\\?\`)
            return s[4 .. $];
        return s;
    }
    else
    {
        import core.sys.posix.stdlib : realpath;
        import core.stdc.string : strlen;
        import std.string : fromStringz, toStringz;

        auto c = toStringz(path);
        char* resolved = realpath(c, null);
        if (resolved is null)
            return null;
        scope (exit)
        {
            import core.stdc.stdlib : free;

            free(resolved);
        }
        return fromStringz(resolved).idup;
    }
}

string resolveInside(string[] roots, string dataDir, string request, out string error)
{
    if (request.length == 0)
    {
        error = "Pass a path.";
        return null;
    }
    string candidate = request;
    if (!isAbsolute(candidate))
    {
        if (roots.length != 1)
        {
            error = "Pass an absolute path. More than one folder is exposed.";
            return null;
        }
        candidate = buildPath(roots[0], candidate);
    }
    if (!exists(candidate))
    {
        error = "That path does not exist.";
        return null;
    }
    auto canon = canonicalPath(candidate);
    if (canon.length == 0)
    {
        error = "Could not resolve that path.";
        return null;
    }
    if (hasSecretSegment(canon))
    {
        error = "That path is a secret directory and is not available through the file tools.";
        return null;
    }
    if (dataDir.length)
    {
        auto data = canonicalPath(dataDir);
        if (data.length && pathIsUnder(data, canon))
        {
            error = "The bridge's own settings directory is not available through the file tools.";
            return null;
        }
    }
    foreach (root; roots)
    {
        if (!exists(root))
            continue;
        auto cr = canonicalPath(root);
        if (cr.length && pathIsUnder(cr, canon))
            return canon;
    }
    error = "That path is outside the folders this machine exposes.";
    return null;
}

string listDir(string canon)
{
    import std.array : appender;

    if (!isDir(canon))
        return "Not a directory: " ~ canon;
    auto app = appender!string();
    int n;
    foreach (entry; dirEntries(canon, SpanMode.shallow))
    {
        if (n >= 500)
        {
            app.put("\n(stopped at 500 entries)");
            break;
        }
        auto name = entry.name;
        app.put(isDir(name) ? "dir  " : "file ");
        app.put(name);
        app.put("\n");
        n++;
    }
    if (n == 0)
        return "(empty directory)";
    return app.data;
}

string readFileCapped(string canon, size_t cap = 262_144)
{
    if (!isFile(canon))
        return "Not a file: " ~ canon;
    auto text = readText(canon);
    if (text.length <= cap)
        return text;
    return text[0 .. cap] ~ "\n\n(truncated; the file is longer than the file tool returns in one call)";
}

string writeFileInside(string canon, string content)
{
    auto parent = dirName(canon);
    if (!exists(parent))
        mkdirRecurse(parent);
    write(canon, content);
    return "wrote " ~ canon;
}

string patchFileInside(string canon, string findStr, string replaceStr, bool replaceAll, out bool ok)
{
    if (!exists(canon) || !isFile(canon))
    {
        ok = false;
        return "Not a file: " ~ canon;
    }
    if (findStr.length == 0)
    {
        ok = false;
        return "Pass a non-empty find string.";
    }
    auto text = readText(canon);
    auto first = indexOf(text, findStr);
    if (first < 0)
    {
        ok = false;
        return "Pattern not found in " ~ canon;
    }
    string updated;
    size_t count;
    if (replaceAll)
    {
        updated = text.replace(findStr, replaceStr);
        size_t pos = 0;
        while (pos <= text.length)
        {
            auto hit = indexOf(text[pos .. $], findStr);
            if (hit < 0)
                break;
            count++;
            pos += hit + findStr.length;
        }
    }
    else
    {
        auto second = indexOf(text[first + findStr.length .. $], findStr);
        if (second >= 0)
        {
            ok = false;
            return "Pattern matched more than once in " ~ canon ~ ". Provide more context or set replaceAll=true.";
        }
        updated = text[0 .. first] ~ replaceStr ~ text[first + findStr.length .. $];
        count = 1;
    }
    write(canon, updated);
    ok = true;
    import std.conv : to;

    return "patched " ~ canon ~ " (" ~ count.to!string ~ " occurrence(s))";
}

string deleteFileInside(string canon, out bool ok)
{
    if (!exists(canon))
    {
        ok = false;
        return "That path does not exist.";
    }
    if (isDir(canon))
    {
        ok = false;
        return "Refusing to delete a directory through file_delete: " ~ canon;
    }
    remove(canon);
    ok = true;
    return "deleted " ~ canon;
}

string searchFilesInside(string canon, string query, size_t maxResults = 100)
{
    import std.array : appender;
    import std.conv : to;
    import std.string : splitLines, strip;

    if (query.length == 0)
        return "Pass a non-empty query.";
    if (maxResults == 0)
        maxResults = 100;
    auto needle = query.toLower;
    auto app = appender!string();
    size_t matches;

    bool shouldSkipDir(string path)
    {
        auto name = baseName(path).toLower;
        return name == ".git" || name == "node_modules" || name == ".dub"
            || name == "target" || name == ".venv" || name == "__pycache__";
    }

    void scanFile(string filePath)
    {
        if (matches >= maxResults)
            return;
        if (baseName(filePath).toLower.indexOf(needle) >= 0)
        {
            app.put(filePath ~ ":0: [filename match]\n");
            matches++;
            if (matches >= maxResults)
                return;
        }
        try
        {
            if (getSize(filePath) > 524_288)
                return;
            auto content = readText(filePath);
            if (content.indexOf('\0') >= 0)
                return;
            size_t lineNo = 1;
            foreach (line; content.splitLines)
            {
                if (line.toLower.indexOf(needle) >= 0)
                {
                    auto preview = line.strip;
                    if (preview.length > 220)
                        preview = preview[0 .. 220] ~ "...";
                    app.put(filePath ~ ":" ~ lineNo.to!string ~ ": " ~ preview ~ "\n");
                    matches++;
                    if (matches >= maxResults)
                        return;
                }
                lineNo++;
            }
        }
        catch (Exception)
        {
        }
    }

    if (isFile(canon))
    {
        scanFile(canon);
    }
    else if (isDir(canon))
    {
        void walk(string dir)
        {
            if (matches >= maxResults)
                return;
            foreach (entry; dirEntries(dir, SpanMode.shallow))
            {
                if (matches >= maxResults)
                    return;
                if (entry.isDir)
                {
                    if (!shouldSkipDir(entry.name))
                        walk(entry.name);
                }
                else if (entry.isFile)
                {
                    scanFile(entry.name);
                }
            }
        }
        walk(canon);
    }
    if (matches == 0)
        return "No matches found.";
    if (matches >= maxResults)
        app.put("(stopped at maxResults)");
    return app.data;
}

unittest
{
    version (Windows)
    {
        assert(pathIsUnder(`C:\code`, `C:\code`));
        assert(pathIsUnder(`C:\code`, `C:\code\app\main.d`));
        assert(!pathIsUnder(`C:\code`, `C:\code2\main.d`));
        assert(!pathIsUnder(`C:\code`, `C:\other`));
        assert(isDriveRoot(`C:\`));
        assert(!isDriveRoot(`C:\code`));
    }
    else
    {
        assert(pathIsUnder(`/tmp/work`, `/tmp/work/a`));
        assert(!pathIsUnder(`/tmp/work`, `/tmp/work2`));
        assert(isDriveRoot(`/`));
        assert(!isDriveRoot(`/tmp`));
    }
    assert(hasSecretSegment(`C:\Users\me\.ssh\id_ed25519`));
    assert(!hasSecretSegment(`C:\code\app\main.d`));
}
