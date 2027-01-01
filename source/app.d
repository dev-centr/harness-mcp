module app;

import tgc.gcobj;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow, runServiceWithLaunchWindow;

import std.stdio : stderr, writeln;
import std.string : indexOf;

import prohelp.config : InterceptConfig;
import prohelp.intercept : intercept, interceptHelp;

import harnessmcp.desk : Desk, rejectRoot;
import harnessmcp.door : installPrompt, machineName;
import harnessmcp.dns : bindCloudflare;
import harnessmcp.files : canonicalPath;
import harnessmcp.http : DoorServer;
import harnessmcp.jobs : Job, JobTable, runJob, watchJob;
import harnessmcp.queue : QueueTable;
import harnessmcp.rules : buildPreamble, loadRules, readRule;
import harnessmcp.store : loadSettings, mcpUrl, saveSettings;

private enum helpText = import("help.kdl");

int main(string[] args)
{
    version (unittest)
        return 0;
    else
        CliLaunchSpec spec;
        spec.toolName = "Harness MCP";
        bool serving = args.length >= 2 && (args[1] == "serve" || args[1] == "listen");
        if (serving)
            return runServiceWithLaunchWindow(spec, () => cli(args));
        return runCliWithLaunchWindow(spec, () => cli(args));
}

private int cli(string[] args)
{
    if (args.length >= 2 && args[1] == "-help")
        args[1] = "--help";
    auto help = InterceptConfig.fromContent(helpText, "help.kdl");
    auto helpResult = interceptHelp(args, help);
    if (helpResult.consumed)
        return helpResult.exitCode;
    auto cmd = args[1];
    if (cmd == "--version" || cmd == "-V")
    {
        writeln("harness-mcp 0.2.1");
        return 0;
    }
    if (cmd == "serve")
        return serve();
    if (cmd == "install-prompt")
        return showPrompt();
    if (cmd == "credentials")
        return showCredentials();
    if (cmd == "rules")
        return rules(args[2 .. $]);
    if (cmd == "root")
        return roots(args[2 .. $]);
    if (cmd == "queue")
        return queueCmd(args[2 .. $]);
    if (cmd == "dns")
        return dns(args[2 .. $]);
    intercept([args[0], "-help"], help);
    return 2;
}

private int serve()
{
    auto settings = loadSettings();
    auto desk = new Desk(settings);
    writeln(installPrompt(desk.endpoint(), desk.machine()));
    writeln();
    writeln("Listening on ", settings.listen, ":", settings.port, ".");
    writeln("Run harness-mcp credentials for the connector id, secret, and pair code. Do not put those in the chat.");
    auto server = new DoorServer(desk);
    server.serve();
    return 0;
}

private int showPrompt()
{
    auto settings = loadSettings();
    writeln(installPrompt(mcpUrl(settings.publicBase), machineName()));
    return 0;
}

private int showCredentials()
{
    auto settings = loadSettings();
    writeln(installPrompt(mcpUrl(settings.publicBase), machineName()));
    writeln();
    writeln("Paste the sentence above into the chat. Do not paste the secrets below into the chat.");
    writeln("Connector URL: ", mcpUrl(settings.publicBase));
    writeln("Client id: ", settings.clientId);
    writeln("Client secret: ", settings.clientSecret);
    writeln("Pair code: ", settings.pairCode);
    return 0;
}

private int rules(string[] args)
{
    if (args.length == 0)
    {
        stderr.writeln("harness-mcp rules preamble | harness-mcp rules read <id>");
        return 2;
    }
    auto settings = loadSettings();
    auto root = settings.rulesRoot;
    string id;
    if (args[0] == "preamble")
    {
        root = option(args, "--root", root);
    }
    else if (args[0] == "read" && args.length >= 2)
    {
        id = args[1];
        root = option(args, "--root", root);
    }
    else
    {
        stderr.writeln("harness-mcp rules preamble | harness-mcp rules read <id>");
        return 2;
    }
    if (root.length == 0)
    {
        stderr.writeln("Set AGENT_RULES_PATH or rulesRoot in the bridge config.");
        return 1;
    }
    auto stack = loadRules(root);
    if (args[0] == "preamble")
        writeln(buildPreamble(stack));
    else
        writeln(readRule(stack, id));
    return 0;
}

private int roots(string[] args)
{
    auto settings = loadSettings();
    if (args.length == 0 || args[0] == "list")
    {
        if (settings.roots.length == 0)
            writeln("No folders yet. harness-mcp root add <folder>");
        foreach (root; settings.roots)
            writeln(root);
        return 0;
    }
    if (args[0] == "add" && args.length >= 2)
    {
        auto reason = rejectRoot(args[1]);
        if (reason.length)
        {
            stderr.writeln(reason);
            return 1;
        }
        auto canon = canonicalPath(args[1]);
        foreach (root; settings.roots)
            if (root == canon)
                return 0;
        settings.roots ~= canon;
        saveSettings(settings);
        writeln(canon);
        return 0;
    }
    stderr.writeln("harness-mcp root list | harness-mcp root add <folder>");
    return 2;
}

private int queueCmd(string[] args)
{
    import std.path : buildPath;

    auto settings = loadSettings();
    auto table = new QueueTable(buildPath(settings.dataDir, "queue.jsonl"));
    if (args.length == 0 || args[0] == "list")
    {
        writeln(table.listText());
        return 0;
    }
    if (args.length < 2)
    {
        stderr.writeln("harness-mcp queue list | queue approve <id> | queue cancel <id>");
        return 2;
    }
    import harnessmcp.queue : QueueItem;

    QueueItem item;
    if (!table.find(args[1], item) || item.state != "pending")
    {
        stderr.writeln("No pending task ", args[1]);
        return 1;
    }
    if (args[0] == "cancel")
    {
        table.setState(item.id, "cancelled");
        writeln("Cancelled ", item.id);
        return 0;
    }
    if (args[0] != "approve")
        return 2;
    table.setState(item.id, "approved");
    if (item.command.length == 0)
    {
        writeln("Approved ", item.id);
        return 0;
    }
    auto jobs = new JobTable();
    Job job;
    job.id = item.id;
    job.caller = item.caller;
    job.command = item.command;
    job.cwd = item.cwd;
    jobs.save(job);
    import core.thread : Thread;

    auto thr = new Thread({
        runJob(jobs, job.id, settings.policy, job.cwd, job.command, job.caller);
    });
    thr.start();
    writeln(watchJob(jobs, job.id, settings.policy.holdSec, null));
    thr.join();
    return 0;
}

private int dns(string[] args)
{
    if (args.length == 0 || args[0] != "bind")
    {
        stderr.writeln("harness-mcp dns bind --zone ZONE --name HOST --type A|CNAME --content TARGET");
        return 2;
    }
    auto zone = option(args, "--zone", null);
    auto name = option(args, "--name", null);
    auto type = option(args, "--type", "CNAME");
    auto content = option(args, "--content", null);
    if (zone.length == 0 || name.length == 0 || content.length == 0)
    {
        stderr.writeln("Need --zone, --name, and --content.");
        return 2;
    }
    import std.process : environment;

    auto token = environment.get("CLOUDFLARE_API_TOKEN", "");
    auto bound = bindCloudflare(token, zone, name, type, content);
    if (!bound.ok)
    {
        stderr.writeln(bound.message);
        return 1;
    }
    auto settings = loadSettings();
    settings.publicBase = "https://" ~ bound.hostname;
    saveSettings(settings);
    writeln(bound.message);
    writeln(installPrompt(mcpUrl(settings.publicBase), machineName()));
    return 0;
}

private string option(string[] args, string name, string fallback)
{
    foreach (i, arg; args)
    {
        if (arg == name && i + 1 < args.length)
            return args[i + 1];
        auto eq = name ~ "=";
        if (arg.length > eq.length && arg[0 .. eq.length] == eq)
            return arg[eq.length .. $];
    }
    return fallback;
}
