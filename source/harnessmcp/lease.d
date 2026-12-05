/// Worktree lease. The caller id is a chat id, or a thread id when the chat has parallel threads.
module harnessmcp.lease;

import std.conv : to;
import std.datetime : Clock;
import std.file : exists, readText, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : strip;

struct Lease
{
    string worktree;
    string caller;
    long until;
}

class LeaseTable
{
    private Lease[] rows;
    private string path_;

    this(string path)
    {
        path_ = path;
        load();
    }

    /// Empty when this caller holds the tree. Otherwise the current holder's id.
    string tryHold(string worktree, string caller, long ttlSec = 1800)
    {
        synchronized (this)
        {
            rows = null;
            load();
            auto now = Clock.currTime.toUnixTime;
            string holder;
            bool found;
            foreach (ref row; rows)
            {
                if (row.worktree != worktree)
                    continue;
                found = true;
                if (row.until < now || row.caller == caller)
                {
                    row.caller = caller;
                    row.until = now + ttlSec;
                    holder = null;
                }
                else
                    holder = row.caller;
                break;
            }
            if (!found)
            {
                rows ~= Lease(worktree, caller, now + ttlSec);
                holder = null;
            }
            save();
            return holder;
        }
    }

    string holder(string worktree)
    {
        synchronized (this)
        {
            rows = null;
            load();
            auto now = Clock.currTime.toUnixTime;
            foreach (row; rows)
            {
                if (row.worktree == worktree && row.until >= now)
                    return row.caller;
            }
            return null;
        }
    }

    void drop(string worktree, string caller)
    {
        synchronized (this)
        {
            rows = null;
            load();
            Lease[] next;
            foreach (row; rows)
            {
                if (row.worktree == worktree && row.caller == caller)
                    continue;
                next ~= row;
            }
            rows = next;
            save();
        }
    }

    private void load()
    {
        if (path_.length == 0 || !exists(path_))
            return;
        foreach (line; readText(path_).splitLinesLocal)
        {
            auto text = line.strip;
            if (text.length == 0)
                continue;
            try
            {
                auto v = parseJSON(text);
                if (v.type != JSONType.object)
                    continue;
                Lease row;
                row.worktree = v["worktree"].str;
                row.caller = v["caller"].str;
                row.until = cast(long) v["until"].integer;
                rows ~= row;
            }
            catch (Exception)
            {
            }
        }
    }

    private void save()
    {
        if (path_.length == 0)
            return;
        import std.array : appender;

        auto app = appender!string();
        foreach (row; rows)
        {
            JSONValue o = JSONValue.emptyObject;
            o["worktree"] = JSONValue(row.worktree);
            o["caller"] = JSONValue(row.caller);
            o["until"] = JSONValue(row.until);
            app.put(o.toString);
            app.put("\n");
        }
        write(path_, app.data);
    }
}

private string[] splitLinesLocal(string s) pure @safe
{
    string[] lines;
    size_t start;
    foreach (i, c; s)
    {
        if (c == '\n')
        {
            lines ~= s[start .. i];
            start = i + 1;
        }
    }
    if (start < s.length)
        lines ~= s[start .. $];
    return lines;
}

unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.uuid : randomUUID;

    auto dir = buildPath(tempDir, "harness-mcp-lease-" ~ randomUUID.toString);
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    auto table = new LeaseTable(buildPath(dir, "leases.jsonl"));
    assert(table.tryHold(`C:\work`, "chat-a").length == 0);
    assert(table.tryHold(`C:\work`, "chat-a").length == 0);
    auto other = table.tryHold(`C:\work`, "thread-b");
    assert(other == "chat-a");
    table.drop(`C:\work`, "chat-a");
    assert(table.tryHold(`C:\work`, "thread-b").length == 0);
}
