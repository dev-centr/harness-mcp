/// Terminal jobs. The MCP call stays open for `holdSec`, then reports running.
/// The process keeps going until it exits or `timeoutSec` kills it.
module harnessmcp.jobs;

import core.thread : Thread;
import core.time : msecs, seconds;

import std.datetime.stopwatch : AutoStart, StopWatch;
import std.file : mkdirRecurse;
import std.json : JSONValue;
import std.path : buildPath;
import std.process : Config, Pid, pipeProcess, Redirect, tryWait, environment;

import harnessmcp.policy : Policy;

struct Job
{
    string id;
    string caller;
    string command;
    string cwd;
    string state = "running";
    int exitCode = -1;
    string log;
    string note;
}

class JobTable
{
    private Job[string] byId;
    private Pid[string] activePids;

    void save(Job job)
    {
        synchronized (this)
            byId[job.id] = job;
    }

    void setPid(string id, Pid pid)
    {
        synchronized (this)
            activePids[id] = pid;
    }

    void clearPid(string id)
    {
        synchronized (this)
            activePids.remove(id);
    }

    bool cancel(string id, out Job snapshotOut)
    {
        Pid pid;
        bool hasPid;
        synchronized (this)
        {
            auto p = id in byId;
            if (p is null)
                return false;
            if (p.state == "running")
            {
                p.state = "cancelled";
                p.note = "cancelled";
                if (auto pp = id in activePids)
                {
                    pid = *pp;
                    hasPid = true;
                }
            }
            snapshotOut = *p;
        }
        if (hasPid && pid !is null)
            stopPid(pid);
        return true;
    }

    bool snapshot(string id, out Job job)
    {
        synchronized (this)
        {
            auto p = id in byId;
            if (p is null)
                return false;
            job = *p;
            return true;
        }
    }

    void appendLog(string id, string line)
    {
        synchronized (this)
        {
            auto p = id in byId;
            if (p is null)
                return;
            p.log ~= line;
            p.log ~= "\n";
            if (p.log.length > 65_536)
                p.log = p.log[$ - 65_536 .. $];
        }
    }

    void finish(string id, string state, int code, string note)
    {
        synchronized (this)
        {
            activePids.remove(id);
            auto p = id in byId;
            if (p is null)
                return;
            if (p.state == "cancelled")
            {
                p.exitCode = code;
                return;
            }
            p.state = state;
            p.exitCode = code;
            if (note.length)
                p.note = note;
        }
    }

    Job[] all()
    {
        synchronized (this)
        {
            Job[] jobs;
            foreach (job; byId)
                jobs ~= job;
            return jobs;
        }
    }
}

struct ShellStart
{
    string kind;
    string id;
    string text;
}

const(string)[] shellArgs(string shellName, string command) pure @safe
{
    import std.string : toLower;

    auto s = shellName.toLower;
    if (s == "pwsh")
        return ["pwsh", "-NoProfile", "-NonInteractive", "-Command", command];
    if (s == "powershell")
        return ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command];
    if (s == "sh" || s == "bash")
    {
        version (Windows)
            return s == "bash" ? ["bash", "-c", command] : ["cmd.exe", "/d", "/c", command];
        else
            return [s == "bash" ? "/bin/bash" : "/bin/sh", "-c", command];
    }
    version (Windows)
        return ["cmd.exe", "/d", "/c", command];
    else
        return ["/bin/sh", "-c", command];
}

void runJob(JobTable table, string id, Policy policy, string cwd, string command, string caller,
    string shellName = null, int timeoutOverrideSec = 0)
{
    try
    {
        auto env = environment.toAA();
        env["CI"] = "1";
        env["GIT_PAGER"] = "cat";
        env["PAGER"] = "cat";
        env["GIT_TERMINAL_PROMPT"] = "0";
        env["HARNESS_MCP_CALLER"] = caller;
        auto args = shellArgs(shellName, command);
        auto pipes = pipeProcess(args,
            Redirect.stdout | Redirect.stderrToStdout | Redirect.stdin,
            env, Config.suppressConsole, cwd);
        table.setPid(id, pipes.pid);
        pipes.stdin.close();
        auto effectiveTimeout = (timeoutOverrideSec > 0 && timeoutOverrideSec < policy.timeoutSec)
            ? timeoutOverrideSec : policy.timeoutSec;
        auto reader = new Thread({
            try
            {
                foreach (line; pipes.stdout.byLineCopy)
                    table.appendLog(id, line.idup);
            }
            catch (Exception e)
            {
                table.appendLog(id, e.msg);
            }
        });
        reader.isDaemon = true;
        reader.start();
        auto clock = StopWatch(AutoStart.yes);
        int code = -1;
        bool killed;
        while (true)
        {
            auto st = tryWait(pipes.pid);
            if (st.terminated)
            {
                code = st.status;
                break;
            }
            if (clock.peek.total!"seconds" >= effectiveTimeout)
            {
                stopPid(pipes.pid);
                killed = true;
                code = st.status;
                break;
            }
            Thread.sleep(200.msecs);
        }
        reader.join();
        if (killed)
            table.finish(id, "failed", code, "timed out");
        else
            table.finish(id, code == 0 ? "done" : "failed", code, null);
    }
    catch (Exception e)
    {
        table.finish(id, "failed", -1, e.msg);
    }
}

string watchJob(JobTable table, string id, int holdSec, void delegate(string line) sink)
{
    Job job;
    if (!table.snapshot(id, job))
        return "No job " ~ id;
    string prev;
    int spins;
    auto maxSpins = holdSec * 5;
    if (maxSpins < 1)
        maxSpins = 1;
    while (true)
    {
        if (!table.snapshot(id, job))
            return "No job " ~ id;
        if (sink !is null && job.log != prev)
        {
            sink(lastLine(job.log));
            prev = job.log;
        }
        if (job.state != "running")
            return formatJob(job);
        if (spins >= maxSpins)
            return formatJob(job);
        spins++;
        Thread.sleep(200.msecs);
    }
}

string formatJob(Job job)
{
    auto tail = job.log.length > 8_192 ? job.log[$ - 8_192 .. $] : job.log;
    string head = "status: " ~ job.state ~ "\njob: " ~ job.id ~ "\n";
    if (job.state != "running")
        head ~= "exit: " ~ toText(job.exitCode) ~ "\n";
    if (job.note.length)
        head ~= job.note ~ "\n";
    if (job.state == "running")
    {
        head ~= "The command is still running. Tell the user it is running, then call job_status with this job id.\n";
    }
    if (tail.length)
        head ~= "--- log ---\n" ~ tail;
    return head;
}

string listJobsText(JobTable table)
{
    import std.array : appender;

    auto rows = table.all();
    if (rows.length == 0)
        return "No jobs recorded in this process.";
    auto app = appender!string();
    foreach (j; rows)
    {
        app.put(j.id);
        app.put("  ");
        app.put(j.state);
        app.put("  ");
        app.put(j.caller);
        app.put("  ");
        app.put(j.command);
        app.put("\n");
    }
    return app.data;
}

private string lastLine(string log)
{
    if (log.length == 0)
        return "running";
    auto end = log.length;
    if (log[$ - 1] == '\n')
        end--;
    size_t i = end;
    while (i > 0 && log[i - 1] != '\n')
        i--;
    auto line = log[i .. end];
    if (line.length > 240)
        line = line[$ - 240 .. $];
    return line.length ? line : "running";
}

private string toText(int n)
{
    import std.conv : to;

    return n.to!string;
}

private void stopPid(Pid pid)
{
    version (Windows)
    {
        import core.sys.windows.windows;

        enum PROCESS_TERMINATE = 0x0001;
        auto h = OpenProcess(PROCESS_TERMINATE, 0, cast(uint) pid.processID);
        if (h)
        {
            TerminateProcess(h, 1);
            CloseHandle(h);
        }
    }
    else
    {
        import core.sys.posix.signal : kill, SIGKILL;

        kill(pid.processID, SIGKILL);
    }
}

void ensureDir(string path)
{
    if (path.length)
        mkdirRecurse(path);
}

unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.string : indexOf;
    import std.uuid : randomUUID;

    import harnessmcp.policy : Policy;

    auto dir = buildPath(tempDir, "harness-mcp-job-" ~ randomUUID.toString);
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    auto table = new JobTable();
    Job job;
    job.id = "t1";
    job.caller = "chat-a";
    job.command = "echo hi";
    job.cwd = dir;
    job.state = "running";
    table.save(job);
    auto thr = new Thread({
        runJob(table, "t1", Policy.init, dir, "echo hi", "chat-a");
    });
    thr.start();
    auto text = watchJob(table, "t1", 15, null);
    thr.join();
    assert(indexOf(text, "status: done") >= 0, text);
    assert(indexOf(text, "hi") >= 0, text);
}
