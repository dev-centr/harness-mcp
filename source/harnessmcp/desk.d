/// Tool calls for the remote door.
module harnessmcp.desk;

import core.thread : Thread;

import std.file : exists, isDir;
import std.json : JSONType, JSONValue;
import std.string : strip;

import harnessmcp.door : initializeInstructions, installPrompt, listMcps, loadMcps, machineName, manualFor;
import harnessmcp.files : canonicalPath, deleteFileInside, isDriveRoot, listDir, patchFileInside, readFileCapped, resolveInside, searchFilesInside, writeFileInside;
import harnessmcp.jobs : formatJob, Job, JobTable, listJobsText, runJob;
import harnessmcp.lease : LeaseTable;
import harnessmcp.policy : commandIsEscalated, Escalated, PolicyMode;
import harnessmcp.queue : handoffFor, QueueItem, QueueTable;
import harnessmcp.rules : buildPreamble, loadRules, readRule;
import harnessmcp.store : mcpUrl, randomHex, Settings;

struct Answer
{
    string text;
    bool isError;
    /// When set, the HTTP door streams until the job finishes or the hold elapses.
    string watchJob;
}

class Desk
{
    Settings settings;
    LeaseTable leases;
    QueueTable queue;
    JobTable jobs;

    this(Settings settings)
    {
        this.settings = settings;
        import std.path : buildPath;

        leases = new LeaseTable(buildPath(settings.dataDir, "leases.jsonl"));
        queue = new QueueTable(buildPath(settings.dataDir, "queue.jsonl"));
        jobs = new JobTable();
    }

    string endpoint() const
    {
        return mcpUrl(settings.publicBase);
    }

    string machine() const
    {
        return machineName();
    }

    Answer call(string name, JSONValue args)
    {
        auto caller = field(args, "caller");
        switch (name)
        {
        case "rules_preamble":
            return Answer(preamble(), false);
        case "rules_read":
            return Answer(readOne(field(args, "id")), false);
        case "machine_info":
            return Answer(machineText(), false);
        case "install_prompt":
            return Answer(installPrompt(endpoint(), machine()), false);
        case "mcps_list":
            return Answer(listMcps(loadMcps(settings.mcpsPath)), false);
        case "mcps_manual":
            return Answer(manualFor(settings.mcpsPath, loadMcps(settings.mcpsPath), field(args, "name")), false);
        case "file_list":
            return fileList(field(args, "path"));
        case "file_read":
            return fileRead(field(args, "path"));
        case "file_search":
            return fileSearch(field(args, "path"), field(args, "query"), intField(args, "maxResults", 100));
        case "file_write":
            return fileWrite(caller, field(args, "path"), field(args, "content"));
        case "file_patch":
            return filePatch(caller, field(args, "path"), field(args, "find"), field(args, "replace"), boolField(args, "replaceAll", false));
        case "file_delete":
            return fileDelete(caller, field(args, "path"));
        case "job_start":
            return jobStart(caller, field(args, "command"), field(args, "cwd"), field(args, "shell"), intField(args, "timeoutSec", 0));
        case "job_status":
            return jobStatus(field(args, "job"));
        case "job_list":
            return Answer(listJobsText(jobs), false);
        case "job_cancel":
            return jobCancel(field(args, "job"));
        case "queue_list":
            return Answer(queue.listText(), false);
        case "queue_cancel":
            return queueCancel(field(args, "id"));
        case "queue_approve":
            return queueApprove(field(args, "id"), field(args, "pair"));
        case "lease_status":
            return Answer(leaseText(field(args, "worktree")), false);
        default:
            return Answer("Unknown tool " ~ name, true);
        }
    }

    string preamble()
    {
        if (settings.rulesRoot.length == 0)
            return "No rules root is set. Set AGENT_RULES_PATH or rulesRoot in the bridge config.";
        if (!exists(settings.rulesRoot))
            return "Rules root does not exist: " ~ settings.rulesRoot;
        return buildPreamble(loadRules(settings.rulesRoot));
    }

    string readOne(string id)
    {
        if (id.length == 0)
            return "Pass id, for example a skill name, user, or general/some-file.md.";
        if (settings.rulesRoot.length == 0 || !exists(settings.rulesRoot))
            return "No rules root is set.";
        return readRule(loadRules(settings.rulesRoot), id);
    }

    string machineText() const
    {
        import harnessmcp.policy : modeName;

        return "machine: " ~ machine() ~ "\nendpoint: " ~ endpoint()
            ~ "\npolicy: " ~ modeName(settings.policy.mode)
            ~ "\nholdSec: " ~ toText(settings.policy.holdSec)
            ~ "\ntimeoutSec: " ~ toText(settings.policy.timeoutSec);
    }

    private Answer fileList(string path)
    {
        string error;
        auto canon = resolveInside(settings.roots, settings.dataDir, path, error);
        if (canon.length == 0)
            return Answer(error, true);
        return Answer(listDir(canon), false);
    }

    private Answer fileRead(string path)
    {
        string error;
        auto canon = resolveInside(settings.roots, settings.dataDir, path, error);
        if (canon.length == 0)
            return Answer(error, true);
        return Answer(readFileCapped(canon), false);
    }

    private Answer fileSearch(string path, string query, int maxResults)
    {
        if (path.length == 0 && settings.roots.length == 1)
            path = settings.roots[0];
        string error;
        auto canon = resolveInside(settings.roots, settings.dataDir, path, error);
        if (canon.length == 0)
            return Answer(error, true);
        auto cap = maxResults > 0 ? cast(size_t) maxResults : 100;
        return Answer(searchFilesInside(canon, query, cap), false);
    }

    private Answer fileWrite(string caller, string path, string content)
    {
        if (caller.length == 0)
            return Answer("Pass caller as the chat or thread id.", true);
        if (settings.policy.mode == PolicyMode.confirm)
            return queueWrite(caller, path, content);
        string error;
        auto canon = resolveForWrite(path, error);
        if (canon.length == 0)
            return Answer(error, true);
        auto root = containingRoot(canon);
        auto holder = leases.tryHold(root, caller);
        if (holder.length)
            return Answer(conflictText(root, holder), true);
        auto wrote = writeFileInside(canon, content);
        recordEdit(caller, canon, content.length);
        return Answer(wrote, false);
    }

    private Answer filePatch(string caller, string path, string findStr, string replaceStr, bool replaceAll)
    {
        if (caller.length == 0)
            return Answer("Pass caller as the chat or thread id.", true);
        if (settings.policy.mode == PolicyMode.confirm)
            return Answer("file_patch requires yolo mode or file_write queueing.", true);
        string error;
        auto canon = resolveInside(settings.roots, settings.dataDir, path, error);
        if (canon.length == 0)
            return Answer(error, true);
        auto root = containingRoot(canon);
        auto holder = leases.tryHold(root, caller);
        if (holder.length)
            return Answer(conflictText(root, holder), true);
        bool ok;
        auto msg = patchFileInside(canon, findStr, replaceStr, replaceAll, ok);
        if (ok)
            recordEdit(caller, canon, replaceStr.length);
        return Answer(msg, !ok);
    }

    private Answer fileDelete(string caller, string path)
    {
        if (caller.length == 0)
            return Answer("Pass caller as the chat or thread id.", true);
        if (settings.policy.mode == PolicyMode.confirm)
            return Answer("file_delete requires yolo mode.", true);
        string error;
        auto canon = resolveInside(settings.roots, settings.dataDir, path, error);
        if (canon.length == 0)
            return Answer(error, true);
        auto root = containingRoot(canon);
        auto holder = leases.tryHold(root, caller);
        if (holder.length)
            return Answer(conflictText(root, holder), true);
        bool ok;
        auto msg = deleteFileInside(canon, ok);
        if (ok)
            recordEdit(caller, canon, 0);
        return Answer(msg, !ok);
    }

    private Answer jobStart(string caller, string command, string cwd, string shellName = null, int timeoutOverrideSec = 0)
    {
        if (settings.policy.mode == PolicyMode.filesOnly)
            return Answer("This profile does not include a terminal. File tools are still available.", true);
        if (caller.length == 0)
            return Answer("Pass caller as the chat or thread id.", true);
        if (command.strip.length == 0)
            return Answer("Pass a command.", true);
        string error;
        auto dir = resolveInside(settings.roots, settings.dataDir, cwd, error);
        if (dir.length == 0)
            return Answer(error, true);
        if (!isDir(dir))
            return Answer("cwd is not a directory.", true);
        if (commandIsEscalated(command))
        {
            final switch (settings.policy.escalated)
            {
            case Escalated.allow:
                break;
            case Escalated.deny:
                return Answer("That command is escalated and this machine will not run it.", true);
            case Escalated.queue:
                return queueCommand(caller, command, dir);
            }
        }
        if (settings.policy.mode == PolicyMode.confirm)
            return queueCommand(caller, command, dir);
        return launch(caller, command, dir, shellName, timeoutOverrideSec);
    }

    private Answer launch(string caller, string command, string cwd, string shellName = null, int timeoutOverrideSec = 0)
    {
        auto holder = leases.tryHold(cwd, caller);
        if (holder.length)
            return Answer(conflictText(cwd, holder), true);
        Job job;
        job.id = randomHex(4);
        job.caller = caller;
        job.command = command;
        job.cwd = cwd;
        job.state = "running";
        jobs.save(job);
        auto table = jobs;
        auto policy = settings.policy;
        auto sh = shellName;
        auto tmo = timeoutOverrideSec;
        auto thr = new Thread({
            runJob(table, job.id, policy, cwd, command, caller, sh, tmo);
        });
        thr.isDaemon = true;
        thr.start();
        Answer answer;
        answer.watchJob = job.id;
        answer.text = formatJob(job);
        return answer;
    }

    private Answer jobCancel(string id)
    {
        if (id.length == 0)
            return Answer("Pass job.", true);
        Job job;
        if (!jobs.cancel(id, job))
            return Answer("No job " ~ id ~ " in this process.", true);
        return Answer(formatJob(job), false);
    }

    private Answer jobStatus(string id)
    {
        if (id.length == 0)
            return Answer("Pass job.", true);
        Job job;
        if (!jobs.snapshot(id, job))
            return Answer("No job " ~ id ~ " in this process.", true);
        Answer answer;
        answer.watchJob = id;
        answer.text = formatJob(job);
        return answer;
    }

    private Answer queueCommand(string caller, string command, string cwd)
    {
        QueueItem item;
        item.id = randomHex(4);
        item.caller = caller;
        item.title = "terminal";
        item.command = command;
        item.cwd = cwd;
        item.detail = command;
        item.handoff = handoffFor(machine(), command);
        item.state = "pending";
        queue.add(item);
        return Answer("status: queued\nid: " ~ item.id ~ "\n" ~ item.handoff
                ~ "\nCancel with queue_cancel. Approving from the chat requires the machine pair code.",
            false);
    }

    private Answer queueWrite(string caller, string path, string content)
    {
        QueueItem item;
        item.id = randomHex(4);
        item.caller = caller;
        item.title = "write " ~ path;
        item.detail = content;
        item.cwd = path;
        item.handoff = "A file write on " ~ machine() ~ " is waiting. Path: " ~ path;
        item.state = "pending";
        queue.add(item);
        return Answer("status: queued\nid: " ~ item.id ~ "\n" ~ item.handoff, false);
    }

    private Answer queueCancel(string id)
    {
        QueueItem item;
        if (!queue.find(id, item) || item.state != "pending")
            return Answer("No pending task " ~ id, true);
        queue.setState(id, "cancelled");
        return Answer("Cancelled " ~ id, false);
    }

    private Answer queueApprove(string id, string pair)
    {
        if (pair != settings.pairCode || pair.length == 0)
            return Answer("Approve from the chat only with the machine pair code. Otherwise approve on the machine.", true);
        QueueItem item;
        if (!queue.find(id, item) || item.state != "pending")
            return Answer("No pending task " ~ id, true);
        queue.setState(id, "approved");
        if (item.command.length)
            return launch(item.caller, item.command, item.cwd);
        if (item.cwd.length && item.title.length >= 6 && item.title[0 .. 6] == "write ")
        {
            string error;
            auto canon = resolveForWrite(item.cwd, error);
            if (canon.length == 0)
                return Answer(error, true);
            return Answer(writeFileInside(canon, item.detail), false);
        }
        return Answer("Approved " ~ id, false);
    }

    private string leaseText(string worktree)
    {
        if (worktree.length == 0)
            return "Pass worktree.";
        string error;
        auto canon = resolveInside(settings.roots, settings.dataDir, worktree, error);
        if (canon.length == 0)
            return error;
        auto who = leases.holder(canon);
        if (who.length == 0)
            return canon ~ " is free.";
        return canon ~ " is held by " ~ who;
    }

    private string resolveForWrite(string path, out string error)
    {
        if (path.length == 0)
        {
            error = "Pass a path.";
            return null;
        }
        import std.path : dirName, isAbsolute, buildPath;

        auto parent = isAbsolute(path) ? dirName(path) : path;
        if (!isAbsolute(path))
        {
            if (settings.roots.length != 1)
            {
                error = "Pass an absolute path.";
                return null;
            }
            path = buildPath(settings.roots[0], path);
            parent = dirName(path);
        }
        if (!exists(parent))
        {
            error = "The parent directory does not exist.";
            return null;
        }
        if (exists(path))
            return resolveInside(settings.roots, settings.dataDir, path, error);
        auto parentCanon = resolveInside(settings.roots, settings.dataDir, parent, error);
        if (parentCanon.length == 0)
            return null;
        import std.path : baseName;

        import harnessmcp.files : hasSecretSegment;

        auto canon = buildPath(parentCanon, baseName(path));
        if (hasSecretSegment(canon))
        {
            error = "That path is a secret directory and is not available through the file tools.";
            return null;
        }
        return canon;
    }

    private string containingRoot(string canon)
    {
        foreach (root; settings.roots)
        {
            if (!exists(root))
                continue;
            auto cr = canonicalPath(root);
            import harnessmcp.files : pathIsUnder;

            if (cr.length && pathIsUnder(cr, canon))
                return cr;
        }
        return canon;
    }

    private void recordEdit(string caller, string path, size_t bytes)
    {
        import std.datetime : Clock;
        import std.file : append;
        import std.path : buildPath;

        auto line = Clock.currTime.toISOExtString() ~ "\t" ~ caller ~ "\t" ~ path ~ "\t"
            ~ toText(cast(long) bytes) ~ "\n";
        append(buildPath(settings.dataDir, "edits.log"), line);
    }

    private string conflictText(string worktree, string holder)
    {
        return "Worktree " ~ worktree ~ " is held by " ~ holder
            ~ ". Wait for that chat or thread, or work in another folder.";
    }
}

string rejectRoot(string path)
{
    import harnessmcp.files : canonicalPath, hasSecretSegment;

    if (path.length == 0)
        return "Pass a path.";
    if (!exists(path) || !isDir(path))
        return "That folder does not exist.";
    auto canon = canonicalPath(path);
    if (canon.length == 0)
        return "Could not resolve that folder.";
    if (isDriveRoot(canon))
        return "Refusing a drive root. Add a project folder.";
    if (hasSecretSegment(canon))
        return "Refusing a secret directory.";
    return null;
}

private string field(JSONValue args, string key)
{
    if (args.type != JSONType.object)
        return null;
    auto p = key in args;
    if (p is null)
        return null;
    if (p.type == JSONType.string)
        return p.str;
    return null;
}

private bool boolField(JSONValue args, string key, bool fallback)
{
    if (args.type != JSONType.object)
        return fallback;
    auto p = key in args;
    if (p is null)
        return fallback;
    if (p.type == JSONType.true_)
        return true;
    if (p.type == JSONType.false_)
        return false;
    return fallback;
}

private int intField(JSONValue args, string key, int fallback)
{
    if (args.type != JSONType.object)
        return fallback;
    auto p = key in args;
    if (p is null)
        return fallback;
    if (p.type == JSONType.integer)
        return cast(int) p.integer;
    return fallback;
}

private string toText(long n)
{
    import std.conv : to;

    return n.to!string;
}

unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.string : indexOf;
    import std.uuid : randomUUID;

    auto dir = buildPath(tempDir, "harness-mcp-desk-" ~ randomUUID.toString);
    auto data = buildPath(dir, "bridge-data");
    mkdirRecurse(data);
    scope (exit)
        rmdirRecurse(dir);
    Settings s;
    s.dataDir = data;
    s.roots = [dir];
    s.policy.mode = PolicyMode.yolo;
    s.policy.escalated = Escalated.queue;
    s.pairCode = "secret-pair";
    auto desk = new Desk(s);
    JSONValue args = JSONValue.emptyObject;
    args["command"] = JSONValue("sudo echo no");
    args["cwd"] = JSONValue(dir);
    args["caller"] = JSONValue("thread-a");
    auto queued = desk.call("job_start", args);
    assert(indexOf(queued.text, "status: queued") >= 0, queued.text);
    assert(!queued.isError);

    args = JSONValue.emptyObject;
    args["path"] = JSONValue(buildPath(dir, "note.txt"));
    args["content"] = JSONValue("hello");
    args["caller"] = JSONValue("thread-a");
    auto wrote = desk.call("file_write", args);
    assert(!wrote.isError, wrote.text);
    auto read = desk.call("file_read", args);
    assert(indexOf(read.text, "hello") >= 0, read.text);

    write(buildPath(data, "config.kdl"), "secret");
    JSONValue hidden = JSONValue.emptyObject;
    hidden["path"] = JSONValue(buildPath(data, "config.kdl"));
    auto blocked = desk.call("file_read", hidden);
    assert(blocked.isError, blocked.text);

    auto outside = buildPath(tempDir, "harness-mcp-outside-" ~ randomUUID.toString);
    mkdirRecurse(outside);
    scope (exit)
        rmdirRecurse(outside);
    write(buildPath(outside, "x.txt"), "nope");
    JSONValue bad = JSONValue.emptyObject;
    bad["path"] = JSONValue(buildPath(outside, "x.txt"));
    auto denied = desk.call("file_read", bad);
    assert(denied.isError);

    // file_patch + file_search + file_delete + job_list
    JSONValue patchArgs = JSONValue.emptyObject;
    patchArgs["path"] = JSONValue(buildPath(dir, "note.txt"));
    patchArgs["find"] = JSONValue("hello");
    patchArgs["replace"] = JSONValue("hello stateless");
    patchArgs["caller"] = JSONValue("thread-a");
    auto patched = desk.call("file_patch", patchArgs);
    assert(!patched.isError, patched.text);

    JSONValue searchArgs = JSONValue.emptyObject;
    searchArgs["path"] = JSONValue(dir);
    searchArgs["query"] = JSONValue("stateless");
    auto found = desk.call("file_search", searchArgs);
    assert(!found.isError && indexOf(found.text, "note.txt") >= 0, found.text);

    JSONValue delArgs = JSONValue.emptyObject;
    delArgs["path"] = JSONValue(buildPath(dir, "note.txt"));
    delArgs["caller"] = JSONValue("thread-a");
    auto deleted = desk.call("file_delete", delArgs);
    assert(!deleted.isError, deleted.text);

    auto listedJobs = desk.call("job_list", JSONValue.emptyObject);
    assert(!listedJobs.isError, listedJobs.text);
}
