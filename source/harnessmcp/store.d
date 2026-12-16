/// Settings for the remote door. Secrets stay in the user data directory, not in the repo.
module harnessmcp.store;

import std.file : exists, mkdirRecurse, readText, write;
import std.path : buildPath, dirName;
import std.process : environment;
import std.string : strip;

import sdlang;

import harnessmcp.policy : Escalated, Policy, PolicyMode, parseEscalated, parseMode;

struct Settings
{
    string listen = "127.0.0.1";
    ushort port = 8765;
    string publicBase = "http://127.0.0.1:8765";
    string rulesRoot;
    string dataDir;
    Policy policy;
    string bearer;
    string clientId;
    string clientSecret;
    string pairCode;
    string[] roots;
    string[] redirects;
    string mcpsPath;
}

string defaultDataDir()
{
    version (Windows)
    {
        auto base = environment.get("LOCALAPPDATA", ".");
        return buildPath(base, "harness-mcp");
    }
    else
    {
        auto home = environment.get("HOME", ".");
        auto base = environment.get("XDG_CONFIG_HOME", buildPath(home, ".config"));
        return buildPath(base, "harness-mcp");
    }
}

string sdlQuote(string s) pure @safe
{
    import std.array : appender;

    auto app = appender!string();
    app.put('"');
    foreach (c; s)
    {
        if (c == '\\' || c == '"')
            app.put('\\');
        app.put(c);
    }
    app.put('"');
    return app.data;
}

Settings loadSettings()
{
    auto dir = defaultDataDir();
    mkdirRecurse(dir);
    auto path = buildPath(dir, "config.sdl");
    if (!exists(path))
        write(path, freshConfig(dir));
    return parseSettings(readText(path), dir);
}

Settings parseSettings(string text, string dataDir)
{
    Settings s;
    s.dataDir = dataDir;
    s.mcpsPath = buildPath(dataDir, "mcps.sdl");
    s.redirects = [
        "https://vertexaisearch.cloud.google.com/oauth-redirect",
        "https://gemini.google.com/oauth/callback",
        "https://claude.ai/api/mcp/auth_callback",
    ];
    if (text.length == 0)
        return s;
    auto root = parseSource(text);
    bool customRedirect;
    foreach (tag; root.tags)
    {
        if (tag.values.length == 0)
            continue;
        if (tag.name == "listen")
            s.listen = tag.values[0].get!string;
        else if (tag.name == "port")
            s.port = cast(ushort) tag.values[0].get!long;
        else if (tag.name == "publicBase")
            s.publicBase = tag.values[0].get!string;
        else if (tag.name == "rulesRoot")
            s.rulesRoot = tag.values[0].get!string;
        else if (tag.name == "mode")
            s.policy.mode = parseMode(tag.values[0].get!string);
        else if (tag.name == "escalated")
            s.policy.escalated = parseEscalated(tag.values[0].get!string);
        else if (tag.name == "holdSec")
            s.policy.holdSec = cast(int) tag.values[0].get!long;
        else if (tag.name == "timeoutSec")
            s.policy.timeoutSec = cast(int) tag.values[0].get!long;
        else if (tag.name == "bearer")
            s.bearer = tag.values[0].get!string;
        else if (tag.name == "clientId")
            s.clientId = tag.values[0].get!string;
        else if (tag.name == "clientSecret")
            s.clientSecret = tag.values[0].get!string;
        else if (tag.name == "pairCode")
            s.pairCode = tag.values[0].get!string;
        else if (tag.name == "root")
            s.roots ~= tag.values[0].get!string;
        else if (tag.name == "redirect")
        {
            if (!customRedirect)
            {
                s.redirects = null;
                customRedirect = true;
            }
            s.redirects ~= tag.values[0].get!string;
        }
        else if (tag.name == "mcps")
            s.mcpsPath = tag.values[0].get!string;
    }
    if (s.rulesRoot.length == 0)
        s.rulesRoot = environment.get("AGENT_RULES_PATH", "");
    if (s.policy.holdSec <= 0)
        s.policy.holdSec = 20;
    if (s.policy.timeoutSec <= 0)
        s.policy.timeoutSec = 600;
    return s;
}

void saveSettings(Settings s)
{
    mkdirRecurse(s.dataDir);
    write(buildPath(s.dataDir, "config.sdl"), serialize(s));
}

string serialize(Settings s) pure @safe
{
    import std.array : appender;
    import std.conv : to;

    import harnessmcp.policy : modeName;

    auto app = appender!string();
    app.put("listen ");
    app.put(sdlQuote(s.listen));
    app.put("\nport ");
    app.put(s.port.to!string);
    app.put("\npublicBase ");
    app.put(sdlQuote(s.publicBase));
    app.put("\nrulesRoot ");
    app.put(sdlQuote(s.rulesRoot));
    app.put("\nmode ");
    app.put(sdlQuote(modeName(s.policy.mode)));
    app.put("\nescalated ");
    app.put(sdlQuote(escalatedName(s.policy.escalated)));
    app.put("\nholdSec ");
    app.put(s.policy.holdSec.to!string);
    app.put("\ntimeoutSec ");
    app.put(s.policy.timeoutSec.to!string);
    app.put("\nbearer ");
    app.put(sdlQuote(s.bearer));
    app.put("\nclientId ");
    app.put(sdlQuote(s.clientId));
    app.put("\nclientSecret ");
    app.put(sdlQuote(s.clientSecret));
    app.put("\npairCode ");
    app.put(sdlQuote(s.pairCode));
    app.put("\n");
    foreach (root; s.roots)
    {
        app.put("root ");
        app.put(sdlQuote(root));
        app.put("\n");
    }
    foreach (redir; s.redirects)
    {
        app.put("redirect ");
        app.put(sdlQuote(redir));
        app.put("\n");
    }
    return app.data;
}

string escalatedName(Escalated e) pure @safe
{
    final switch (e)
    {
    case Escalated.queue:
        return "queue";
    case Escalated.deny:
        return "deny";
    case Escalated.allow:
        return "allow";
    }
}

string freshConfig(string dataDir)
{
    Settings s;
    s.dataDir = dataDir;
    s.rulesRoot = environment.get("AGENT_RULES_PATH", "");
    s.bearer = randomHex(24);
    s.clientId = "hmcp_" ~ randomHex(8);
    s.clientSecret = randomHex(24);
    s.pairCode = randomHex(3);
    s.redirects = [
        "https://vertexaisearch.cloud.google.com/oauth-redirect",
        "https://gemini.google.com/oauth/callback",
        "https://claude.ai/api/mcp/auth_callback",
    ];
    return serialize(s);
}

string randomHex(size_t nbytes)
{
    import std.digest : toHexString;

    ubyte[] buf = new ubyte[](nbytes);
    version (Windows)
    {
        import core.sys.windows.bcrypt : BCRYPT_USE_SYSTEM_PREFERRED_RNG, BCryptGenRandom;

        auto rc = BCryptGenRandom(null, buf.ptr, cast(uint) buf.length, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
        if (rc != 0)
            fillWeak(buf);
    }
    else
    {
        import std.stdio : File;

        try
            File("/dev/urandom").rawRead(buf);
        catch (Exception)
            fillWeak(buf);
    }
    return toHexString(buf).idup;
}

private void fillWeak(ubyte[] buf)
{
    import std.random : Mt19937, unpredictableSeed, uniform;

    auto rng = Mt19937(unpredictableSeed);
    foreach (ref b; buf)
        b = cast(ubyte) uniform(0, 256, rng);
}

string mcpUrl(string publicBase) pure @safe
{
    auto b = publicBase.strip;
    while (b.length && b[$ - 1] == '/')
        b = b[0 .. $ - 1];
    if (b.length >= 4 && b[$ - 4 .. $] == "/mcp")
        return b;
    return b ~ "/mcp";
}

unittest
{
    auto text = `listen "127.0.0.1"
port 9000
publicBase "https://ai.example"
mode "files"
escalated "deny"
root "D:/code"
`;
    auto s = parseSettings(text, `C:\data`);
    assert(s.port == 9000);
    assert(s.policy.mode == PolicyMode.filesOnly);
    assert(s.policy.escalated == Escalated.deny);
    assert(s.roots.length == 1);
    assert(mcpUrl(s.publicBase) == "https://ai.example/mcp");
    assert(mcpUrl("https://ai.example/mcp") == "https://ai.example/mcp");
}
