/// Command policy for the terminal door.
///
/// `commandIsEscalated` is `@nogc`. Starting a process uses Phobos
/// `std.process`, which has no `@nogc` implementation, so that call stays on
/// a thread-local collector (`tgc`) instead of the process-wide GC.
module harnessmcp.policy;

enum PolicyMode : ubyte
{
    /// Ordinary file writes and non-escalated commands run.
    yolo,
    /// Writes and commands wait on the local queue.
    confirm,
    /// File tools only. The terminal is not offered.
    filesOnly,
}

enum Escalated : ubyte
{
    /// Keep the command for a person at the machine, or a pair-code bypass.
    queue,
    deny,
    allow,
}

struct Policy
{
    PolicyMode mode = PolicyMode.yolo;
    Escalated escalated = Escalated.queue;
    /// How long one MCP call stays open while a command runs.
    int holdSec = 20;
    /// When the process is killed if it is still running.
    int timeoutSec = 600;
}

PolicyMode parseMode(string s) pure nothrow @safe
{
    switch (s)
    {
    case "confirm":
        return PolicyMode.confirm;
    case "files":
        return PolicyMode.filesOnly;
    default:
        return PolicyMode.yolo;
    }
}

Escalated parseEscalated(string s) pure nothrow @safe
{
    switch (s)
    {
    case "deny":
        return Escalated.deny;
    case "allow":
        return Escalated.allow;
    default:
        return Escalated.queue;
    }
}

string modeName(PolicyMode m) pure nothrow @safe
{
    final switch (m)
    {
    case PolicyMode.yolo:
        return "yolo";
    case PolicyMode.confirm:
        return "confirm";
    case PolicyMode.filesOnly:
        return "files";
    }
}

private bool isBoundary(char c) @safe @nogc pure nothrow
{
    return c <= ' ' || c == '"' || c == '\'' || c == '|' || c == '&' || c == ';'
        || c == '(' || c == ')' || c == '`' || c == '=';
}

private char fold(char c) @safe @nogc pure nothrow
{
    if (c >= 'A' && c <= 'Z')
        return cast(char) (c + 32);
    return c;
}

private bool hasToken(scope const(char)[] hay, scope const(char)[] needle) @safe @nogc pure nothrow
{
    if (needle.length == 0 || hay.length < needle.length)
        return false;
    foreach (i; 0 .. hay.length - needle.length + 1)
    {
        bool match = true;
        foreach (j; 0 .. needle.length)
        {
            if (fold(hay[i + j]) != fold(needle[j]))
            {
                match = false;
                break;
            }
        }
        if (!match)
            continue;
        if (i > 0 && !isBoundary(hay[i - 1]))
            continue;
        auto after = i + needle.length;
        if (after < hay.length && !isBoundary(hay[after]))
            continue;
        return true;
    }
    return false;
}

private bool hasPhrase(scope const(char)[] hay, scope const(char)[] needle) @safe @nogc pure nothrow
{
    if (needle.length == 0 || hay.length < needle.length)
        return false;
    foreach (i; 0 .. hay.length - needle.length + 1)
    {
        bool match = true;
        foreach (j; 0 .. needle.length)
        {
            if (fold(hay[i + j]) != fold(needle[j]))
            {
                match = false;
                break;
            }
        }
        if (match)
            return true;
    }
    return false;
}

/// Elevation is a different door from a normal command. Path checks do not apply here.
bool commandIsEscalated(scope const(char)[] command) @safe @nogc pure nothrow
{
    return hasToken(command, "sudo")
        || hasToken(command, "gsudo")
        || hasToken(command, "runas")
        || hasPhrase(command, "-verb runas")
        || hasPhrase(command, "start-process");
}

unittest
{
    assert(commandIsEscalated("sudo apt update"));
    assert(commandIsEscalated("gsudo dub build"));
    assert(commandIsEscalated("Start-Process notepad -Verb RunAs"));
    assert(!commandIsEscalated("echo hello"));
    assert(!commandIsEscalated("pseudocode review"));
    assert(parseMode("files") == PolicyMode.filesOnly);
    assert(parseMode("yolo") == PolicyMode.yolo);
    assert(parseEscalated("allow") == Escalated.allow);
}
