/// Local queue for escalated commands and handoff prompts.
/// Approve from the MCP only with the machine pair code. Cancel does not need it.
module harnessmcp.queue;

import std.array : appender;
import std.file : exists, readText, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : strip;

struct QueueItem
{
    string id;
    string caller;
    string title;
    string detail;
    string handoff;
    string command;
    string cwd;
    string state;
}

class QueueTable
{
    private QueueItem[] items;
    private string path_;

    this(string path)
    {
        path_ = path;
        load();
    }

    QueueItem add(QueueItem item)
    {
        synchronized (this)
        {
            items = null;
            load();
            if (item.state.length == 0)
                item.state = "pending";
            items ~= item;
            save();
            return item;
        }
    }

    QueueItem[] pending()
    {
        synchronized (this)
        {
            items = null;
            load();
            QueueItem[] out_;
            foreach (item; items)
                if (item.state == "pending")
                    out_ ~= item;
            return out_;
        }
    }

    bool find(string id, out QueueItem item)
    {
        synchronized (this)
        {
            items = null;
            load();
            foreach (row; items)
            {
                if (row.id == id)
                {
                    item = row;
                    return true;
                }
            }
            return false;
        }
    }

    bool setState(string id, string state)
    {
        synchronized (this)
        {
            items = null;
            load();
            foreach (ref row; items)
            {
                if (row.id != id)
                    continue;
                row.state = state;
                save();
                return true;
            }
            return false;
        }
    }

    string listText()
    {
        auto rows = pending();
        if (rows.length == 0)
            return "No queued tasks.";
        auto app = appender!string();
        foreach (row; rows)
        {
            app.put(row.id);
            app.put("  ");
            app.put(row.caller);
            app.put("  ");
            app.put(row.title);
            app.put("\n");
            if (row.handoff.length)
            {
                app.put(row.handoff);
                app.put("\n");
            }
        }
        return app.data;
    }

    private void load()
    {
        if (path_.length == 0 || !exists(path_))
            return;
        foreach (line; splitLines(readText(path_)))
        {
            auto text = line.strip;
            if (text.length == 0)
                continue;
            try
            {
                auto v = parseJSON(text);
                if (v.type != JSONType.object)
                    continue;
                QueueItem item;
                item.id = strField(v, "id");
                item.caller = strField(v, "caller");
                item.title = strField(v, "title");
                item.detail = strField(v, "detail");
                item.handoff = strField(v, "handoff");
                item.command = strField(v, "command");
                item.cwd = strField(v, "cwd");
                item.state = strField(v, "state");
                items ~= item;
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
        auto app = appender!string();
        foreach (item; items)
        {
            JSONValue o = JSONValue.emptyObject;
            o["id"] = JSONValue(item.id);
            o["caller"] = JSONValue(item.caller);
            o["title"] = JSONValue(item.title);
            o["detail"] = JSONValue(item.detail);
            o["handoff"] = JSONValue(item.handoff);
            o["command"] = JSONValue(item.command);
            o["cwd"] = JSONValue(item.cwd);
            o["state"] = JSONValue(item.state);
            app.put(o.toString);
            app.put("\n");
        }
        write(path_, app.data);
    }
}

string handoffFor(string machine, string command)
{
    return "A command on " ~ machine
        ~ " is waiting for someone at the machine. Approve it there, or cancel it from this chat. Command: "
        ~ command;
}

private string strField(JSONValue v, string key)
{
    if ((key in v) is null || v[key].type != JSONType.string)
        return null;
    return v[key].str;
}

private string[] splitLines(string s) pure @safe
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
