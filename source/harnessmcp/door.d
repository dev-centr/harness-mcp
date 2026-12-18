/// First response text, install prompt, and the short catalog of other MCP servers.
module harnessmcp.door;

import std.file : exists, isFile, readText;
import std.path : buildPath, dirName;
import std.process : environment;
import std.string : indexOf, strip;

import kdl;

struct McpEntry
{
    string name;
    string description;
    string manual;
}

string machineName()
{
    auto n = environment.get("COMPUTERNAME", environment.get("HOSTNAME", ""));
    if (n.length)
        return n;
    try
    {
        import std.socket : Socket;

        return Socket.hostName;
    }
    catch (Exception)
    {
        return "this-machine";
    }
}

string installPrompt(string url, string machine) pure @safe
{
    return "Install and use the MCP at " ~ url
        ~ " for agentic tasks on " ~ machine
        ~ ", including file editing, Terminal, and Browser use. "
        ~ "At the start of a thread, call rules_preamble once, then rules_read for a skill only when its description matches the task. "
        ~ "Pass caller as this chat or thread id on file and terminal calls. The machine records that caller on each edit.";
}

string initializeInstructions(string url, string machine) pure @safe
{
    return "Machine " ~ machine ~ ". MCP endpoint " ~ url ~ ". "
        ~ "Call rules_preamble once at the start of a thread. "
        ~ "Call rules_read with a skill name to receive that skill in one response. "
        ~ "Pass caller set to the chat id, or the thread id when the chat has parallel threads. "
        ~ "A terminal call stays open briefly and may return status running. Call job_status with the job id to check again. "
        ~ "Escalated commands are queued on the machine instead of running.";
}

McpEntry[] loadMcps(string path)
{
    McpEntry[] entries;
    if (path.length == 0 || !exists(path) || !isFile(path))
        return entries;
    auto root = parseKdl(readText(path));
    foreach (node; root.nodes)
    {
        if (node.name != "mcp" || node.arguments.length == 0 || node.arguments[0].kind != KdlValueKind.string_)
            continue;
        McpEntry entry;
        entry.name = node.arguments[0].asString;
        foreach (child; node.children)
        {
            if (child.arguments.length == 0 || child.arguments[0].kind != KdlValueKind.string_)
                continue;
            if (child.name == "description")
                entry.description = child.arguments[0].asString;
            else if (child.name == "manual")
                entry.manual = child.arguments[0].asString;
        }
        entries ~= entry;
    }
    return entries;
}

string listMcps(const(McpEntry)[] entries) pure @safe
{
    import std.array : appender;

    if (entries.length == 0)
        return "No other MCP servers are listed. Add them to mcps.kdl with a name and a description. The manual stays out of this list.";
    auto app = appender!string();
    foreach (entry; entries)
    {
        app.put("- ");
        app.put(entry.name);
        app.put(": ");
        app.put(entry.description.length ? entry.description : "(no description)");
        app.put("\n");
    }
    app.put("\nCall mcps_manual with a name when you need the manual. This list is only when to use each one.");
    return app.data;
}

string manualFor(string catalogPath, const(McpEntry)[] entries, string name)
{
    foreach (entry; entries)
    {
        if (entry.name != name)
            continue;
        if (entry.manual.length == 0)
            return entry.name ~ ": " ~ entry.description ~ "\n\n(no manual file)";
        string path = entry.manual;
        import std.path : isAbsolute;

        if (!isAbsolute(path))
            path = buildPath(dirName(catalogPath), path);
        if (!exists(path) || !isFile(path))
            return "Manual file is missing for " ~ name;
        auto text = readText(path);
        if (text.length > 48_000)
            text = text[0 .. 48_000] ~ "\n\n(truncated)";
        return text;
    }
    return "No listed MCP named " ~ name;
}

unittest
{
    auto text = installPrompt("https://ai.example/mcp", "DESK");
    assert(indexOf(text, "https://ai.example/mcp") >= 0);
    assert(indexOf(text, "DESK") >= 0);
    assert(indexOf(text, "rules_preamble") >= 0);
    auto intro = initializeInstructions("https://ai.example/mcp", "DESK");
    assert(indexOf(intro, "Machine DESK") >= 0);
}
