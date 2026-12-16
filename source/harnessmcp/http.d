/// Streamable HTTP door. One MCP call stays open for the command hold, then returns.
module harnessmcp.http;

import core.thread : Thread;

import std.algorithm : canFind;
import std.array : appender;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, TcpSocket;
import std.string : indexOf, strip, toLower;

import harnessmcp.desk : Desk;
import harnessmcp.door : initializeInstructions;
import harnessmcp.jobs : watchJob;
import harnessmcp.policy : PolicyMode;
import harnessmcp.store : mcpUrl, randomHex, Settings;

struct PendingCode
{
    string clientId;
    string redirect;
    string state;
    string challenge;
    string method;
}

struct RegisteredClient
{
    string clientId;
    string clientSecret;
    string[] redirects;
    string authMethod;
}

class DoorServer
{
    Desk desk;
    string[string] access;
    PendingCode[string] codes;
    RegisteredClient[string] dynamicClients;
    string sessionId;

    this(Desk desk)
    {
        this.desk = desk;
        sessionId = randomHex(8);
    }

    void serve()
    {
        auto listener = new TcpSocket();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, 1);
        listener.bind(new InternetAddress(desk.settings.listen, desk.settings.port));
        listener.listen(16);
        while (true)
        {
            auto client = listener.accept();
            auto self = this;
            auto thr = new Thread({
                try
                    self.handle(client);
                catch (Exception e)
                {
                    import std.stdio : stderr;

                    stderr.writeln("request failed: ", e.msg);
                }
                client.close();
            });
            thr.isDaemon = true;
            thr.start();
        }
    }

    private void handle(Socket client)
    {
        auto req = readHttp(client);
        if (req.method.length == 0)
            return;
        auto path = req.path;
        if (req.method == "OPTIONS")
        {
            respondCorsPreflight(client);
            return;
        }
        if (path == "/health")
        {
            respond(client, 200, "application/json",
                `{"ok":true,"machine":` ~ jsonString(desk.machine()) ~ `,"version":"0.2.0"}`);
            return;
        }
        if (path == "/.well-known/oauth-authorization-server")
        {
            respond(client, 200, "application/json", authServerMeta(desk));
            return;
        }
        if (path == "/.well-known/oauth-protected-resource"
            || path == "/.well-known/oauth-protected-resource/mcp")
        {
            respond(client, 200, "application/json", protectedMeta(desk));
            return;
        }
        if (path == "/oauth/register" && req.method == "POST")
        {
            auto reg = registerClient(req.body);
            respond(client, reg.status, "application/json", reg.body);
            return;
        }
        if (path == "/oauth/authorize" && req.method == "GET")
        {
            respond(client, 200, "text/html; charset=utf-8", authorizePage(desk.settings, req.query));
            return;
        }
        if (path == "/oauth/approve" && req.method == "POST")
        {
            auto form = formDecode(req.body);
            auto result = approve(form);
            if (result.redirect.length)
            {
                respondRedirect(client, result.redirect);
                return;
            }
            respond(client, 400, "text/plain; charset=utf-8", result.error);
            return;
        }
        if (path == "/oauth/token" && req.method == "POST")
        {
            auto form = formDecode(req.body);
            auto token = issueToken(form);
            respond(client, token.ok ? 200 : 400, "application/json", token.body);
            return;
        }
        if (path != "/mcp")
        {
            respond(client, 404, "text/plain; charset=utf-8", "not found");
            return;
        }
        if (!authorized(req.header("authorization")))
        {
            respondAuth(client, desk);
            return;
        }
        if (req.method == "GET" || req.method == "DELETE")
        {
            respond(client, 405, "application/json",
                `{"jsonrpc":"2.0","error":{"code":-32000,"message":"method not allowed"},"id":null}`);
            return;
        }
        JSONValue msg;
        try
            msg = parseJSON(req.body);
        catch (Exception)
        {
            respond(client, 400, "application/json",
                `{"jsonrpc":"2.0","error":{"code":-32700,"message":"parse error"},"id":null}`);
            return;
        }
        auto proto = req.header("mcp-protocol-version");
        auto sse = canFind(req.header("accept"), "text/event-stream");
        auto reply = dispatch(msg, sse ? client : null, proto);
        if (sse && client !is null && reply.streamed)
            return;
        string[string] extra;
        if (!reply.stateless)
            extra["Mcp-Session-Id"] = sessionId;
        extra["MCP-Protocol-Version"] = reply.protocolVersion;
        respond(client, 200, "application/json", reply.body, extra);
    }

    Reply dispatch(JSONValue msg, Socket stream, string protocolHeader = "")
    {
        auto id = ("id" in msg) ? msg["id"] : JSONValue(null);
        auto negotiated = negotiateProtocol(protocolHeader, msg);
        auto stateless = negotiated == "2026-07-28";
        if (("method" in msg) is null || msg["method"].type != JSONType.string)
            return Reply(rpcError(id, -32600, "invalid request"), false, stateless, negotiated);
        auto method = msg["method"].str;
        auto params = (("params" in msg) && msg["params"].type == JSONType.object)
            ? msg["params"] : JSONValue.emptyObject;
        if (method == "initialize")
            return Reply(rpcResult(id, initializeResult(desk, negotiated)), false, stateless, negotiated);
        if (method == "notifications/initialized" || method == "ping")
            return Reply(rpcResult(id, JSONValue.emptyObject), false, stateless, negotiated);
        if (method == "tools/list")
            return Reply(rpcResult(id, toolsList(desk.settings.policy.mode)), false, stateless, negotiated);
        if (method != "tools/call")
            return Reply(rpcError(id, -32601, "method not found"), false, stateless, negotiated);
        auto name = field(params, "name");
        auto args = (("arguments" in params) && params["arguments"].type == JSONType.object)
            ? params["arguments"] : JSONValue.emptyObject;
        auto answer = desk.call(name, args);
        if (answer.watchJob.length)
        {
            JSONValue token = JSONValue(1);
            if (("meta" in params) && params["meta"].type == JSONType.object
                && ("progressToken" in params["meta"]))
                token = params["meta"]["progressToken"];
            if (("_meta" in params) && params["_meta"].type == JSONType.object
                && ("progressToken" in params["_meta"]))
                token = params["_meta"]["progressToken"];
            void delegate(string) sink;
            if (stream !is null)
            {
                startSse(stream);
                sink = (string line) {
                    writeSse(stream, progressNote(token, line).toString());
                };
            }
            answer.text = watchJob(desk.jobs, answer.watchJob, desk.settings.policy.holdSec, sink);
        }
        auto body = rpcResult(id, toolResult(answer.text, answer.isError));
        if (stream !is null)
        {
            writeSse(stream, body);
            Reply reply;
            reply.streamed = true;
            reply.body = body;
            reply.stateless = stateless;
            reply.protocolVersion = negotiated;
            return reply;
        }
        return Reply(body, false, stateless, negotiated);
    }

    private bool authorized(string header)
    {
        auto value = header.strip;
        if (value.length < 7)
            return false;
        auto scheme = value[0 .. 7].toLower;
        if (scheme != "bearer ")
            return false;
        auto token = value[7 .. $].strip;
        if (token.length == 0)
            return false;
        if (token == desk.settings.bearer)
            return true;
        return (token in access) !is null;
    }

    private static struct ApproveResult
    {
        string redirect;
        string error;
    }

    private static struct RegisterResult
    {
        int status;
        string body;
    }

    RegisterResult registerClient(string rawBody)
    {
        RegisterResult res;
        JSONValue bodyJson;
        try
            bodyJson = parseJSON(rawBody);
        catch (Exception)
        {
            res.status = 400;
            res.body = `{"error":"invalid_client_metadata"}`;
            return res;
        }
        if (bodyJson.type != JSONType.object || ("redirect_uris" !in bodyJson)
            || bodyJson["redirect_uris"].type != JSONType.array
            || bodyJson["redirect_uris"].array.length == 0)
        {
            res.status = 400;
            res.body = `{"error":"invalid_redirect_uri"}`;
            return res;
        }
        string[] redirects;
        foreach (item; bodyJson["redirect_uris"].array)
        {
            if (item.type == JSONType.string && item.str.length)
                redirects ~= item.str;
        }
        if (redirects.length == 0)
        {
            res.status = 400;
            res.body = `{"error":"invalid_redirect_uri"}`;
            return res;
        }
        auto authMethod = field(bodyJson, "token_endpoint_auth_method");
        if (authMethod.length == 0)
            authMethod = "client_secret_post";
        RegisteredClient rc;
        rc.clientId = "dcr_" ~ randomHex(8);
        rc.clientSecret = authMethod == "none" ? "" : randomHex(24);
        rc.redirects = redirects;
        rc.authMethod = authMethod;
        synchronized (this)
            dynamicClients[rc.clientId] = rc;

        JSONValue reply = JSONValue.emptyObject;
        reply["client_id"] = JSONValue(rc.clientId);
        if (rc.clientSecret.length)
            reply["client_secret"] = JSONValue(rc.clientSecret);
        reply["token_endpoint_auth_method"] = JSONValue(rc.authMethod);
        JSONValue arr = JSONValue.emptyArray;
        foreach (r; rc.redirects)
            arr.array ~= JSONValue(r);
        reply["redirect_uris"] = arr;
        res.status = 201;
        res.body = reply.toString();
        return res;
    }

    private ApproveResult approve(string[string] form)
    {
        ApproveResult result;
        auto cid = form.get("client_id", "");
        auto redirect = form.get("redirect_uri", "");
        bool validClient = cid == desk.settings.clientId;
        bool validRedirect = validClient && allowedRedirect(desk.settings, redirect);
        if (!validClient)
        {
            synchronized (this)
            {
                if (auto dc = cid in dynamicClients)
                {
                    validClient = true;
                    foreach (r; dc.redirects)
                    {
                        if (r == redirect)
                        {
                            validRedirect = true;
                            break;
                        }
                    }
                }
            }
        }
        if (!validClient)
        {
            result.error = "Unknown client.";
            return result;
        }
        if (form.get("pair", "") != desk.settings.pairCode)
        {
            result.error = "Pair code did not match. Read it from harness-mcp credentials on the machine.";
            return result;
        }
        if (!validRedirect)
        {
            result.error = "That redirect URI is not allowed.";
            return result;
        }
        auto code = randomHex(16);
        PendingCode pending;
        pending.clientId = cid;
        pending.redirect = redirect;
        pending.state = form.get("state", "");
        pending.challenge = form.get("code_challenge", "");
        pending.method = form.get("code_challenge_method", "");
        codes[code] = pending;
        auto join = indexOf(redirect, "?") >= 0 ? "&" : "?";
        result.redirect = redirect ~ join ~ "code=" ~ code;
        if (pending.state.length)
            result.redirect ~= "&state=" ~ urlEncode(pending.state);
        return result;
    }

    private static struct TokenResult
    {
        bool ok;
        string body;
    }

    private TokenResult issueToken(string[string] form)
    {
        TokenResult result;
        auto cid = form.get("client_id", "");
        auto csec = form.get("client_secret", "");
        bool clientOk = (cid == desk.settings.clientId && csec == desk.settings.clientSecret);
        if (!clientOk)
        {
            synchronized (this)
            {
                if (auto dc = cid in dynamicClients)
                {
                    if (dc.authMethod == "none")
                        clientOk = true;
                    else
                        clientOk = (csec == dc.clientSecret);
                }
            }
        }
        if (!clientOk)
        {
            result.body = `{"error":"invalid_client"}`;
            return result;
        }
        auto grant = form.get("grant_type", "");
        if (grant != "authorization_code")
        {
            result.body = `{"error":"unsupported_grant_type"}`;
            return result;
        }
        auto code = form.get("code", "");
        auto p = code in codes;
        if (p is null)
        {
            result.body = `{"error":"invalid_grant"}`;
            return result;
        }
        auto pending = *p;
        codes.remove(code);
        if (pending.clientId.length && pending.clientId != cid)
        {
            result.body = `{"error":"invalid_grant"}`;
            return result;
        }
        if (pending.redirect != form.get("redirect_uri", pending.redirect))
        {
            result.body = `{"error":"invalid_grant"}`;
            return result;
        }
        if (pending.challenge.length && !pkce(form.get("code_verifier", ""), pending.challenge))
        {
            result.body = `{"error":"invalid_grant"}`;
            return result;
        }
        auto token = randomHex(24);
        access[token] = "ok";
        result.ok = true;
        result.body = `{"access_token":"` ~ token ~ `","token_type":"Bearer","expires_in":3600}`;
        return result;
    }
}

private struct Reply
{
    string body;
    bool streamed;
    bool stateless = true;
    string protocolVersion = "2026-07-28";
}

private string negotiateProtocol(string header, JSONValue msg)
{
    auto h = header.strip;
    if (h == "2026-07-28" || h == "2025-06-18")
        return h;
    if (("params" in msg) && msg["params"].type == JSONType.object)
    {
        auto pv = field(msg["params"], "protocolVersion");
        if (pv == "2025-06-18")
            return "2025-06-18";
        if (pv == "2026-07-28")
            return "2026-07-28";
    }
    return "2026-07-28";
}

private struct HttpRequest
{
    string method;
    string path;
    string query;
    string body;
    string[string] headers;

    string header(string name) const
    {
        auto p = name.toLower in headers;
        return p is null ? "" : *p;
    }
}

private HttpRequest readHttp(Socket client)
{
    ubyte[] raw;
    ptrdiff_t split = -1;
    while (split < 0)
    {
        ubyte[4096] tmp;
        auto n = client.receive(tmp);
        if (n <= 0)
            return HttpRequest.init;
        raw ~= tmp[0 .. n];
        split = findCrlf(raw);
        if (raw.length > 65_536)
            return HttpRequest.init;
    }
    auto head = cast(string) raw[0 .. split];
    auto rest = raw[split + 4 .. $];
    HttpRequest req;
    auto lines = head.split("\r\n");
    if (lines.length == 0)
        return req;
    auto parts = lines[0].split(" ");
    if (parts.length < 2)
        return req;
    req.method = parts[0];
    auto target = parts[1];
    auto q = indexOf(target, "?");
    if (q >= 0)
    {
        req.path = target[0 .. q];
        req.query = target[q + 1 .. $];
    }
    else
        req.path = target;
    foreach (line; lines[1 .. $])
    {
        auto colon = indexOf(line, ":");
        if (colon < 0)
            continue;
        req.headers[line[0 .. colon].strip.toLower] = line[colon + 1 .. $].strip;
    }
    size_t length;
    if (auto p = "content-length" in req.headers)
        length = (*p).to!size_t;
    if (length > rest.length && req.header("expect").toLower == "100-continue")
        sendAll(client, cast(const(ubyte)[]) "HTTP/1.1 100 Continue\r\n\r\n");
    while (rest.length < length)
    {
        ubyte[4096] tmp;
        auto n = client.receive(tmp);
        if (n <= 0)
            break;
        rest ~= tmp[0 .. n];
    }
    if (rest.length >= length)
        req.body = cast(string) rest[0 .. length];
    return req;
}

private ptrdiff_t findCrlf(const(ubyte)[] raw)
{
    if (raw.length < 4)
        return -1;
    foreach (i; 0 .. raw.length - 3)
    {
        if (raw[i] == '\r' && raw[i + 1] == '\n' && raw[i + 2] == '\r' && raw[i + 3] == '\n')
            return cast(ptrdiff_t) i;
    }
    return -1;
}

private void respond(Socket client, int status, string type, string body, string[string] extra = null)
{
    auto text = "HTTP/1.1 " ~ status.to!string ~ " " ~ reason(status)
        ~ "\r\nContent-Type: " ~ type
        ~ "\r\nContent-Length: " ~ body.length.to!string
        ~ "\r\nAccess-Control-Allow-Origin: *"
        ~ "\r\nConnection: close\r\n";
    foreach (name, value; extra)
        text ~= name ~ ": " ~ value ~ "\r\n";
    text ~= "\r\n" ~ body;
    sendAll(client, cast(const(ubyte)[]) text);
}

private void respondCorsPreflight(Socket client)
{
    auto text = "HTTP/1.1 204 No Content"
        ~ "\r\nAccess-Control-Allow-Origin: *"
        ~ "\r\nAccess-Control-Allow-Methods: GET, POST, DELETE, OPTIONS"
        ~ "\r\nAccess-Control-Allow-Headers: Authorization, Content-Type, Accept, MCP-Protocol-Version, Mcp-Session-Id"
        ~ "\r\nContent-Length: 0"
        ~ "\r\nConnection: close\r\n\r\n";
    sendAll(client, cast(const(ubyte)[]) text);
}

private void respondRedirect(Socket client, string location)
{
    auto text = "HTTP/1.1 302 Found\r\nLocation: " ~ location ~ "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    sendAll(client, cast(const(ubyte)[]) text);
}

private void respondAuth(Socket client, Desk desk)
{
    auto base = desk.settings.publicBase.strip;
    while (base.length && base[$ - 1] == '/')
        base = base[0 .. $ - 1];
    string[string] extra;
    extra["WWW-Authenticate"] = `Bearer realm="harness-mcp", resource_metadata="` ~ base ~ `/.well-known/oauth-protected-resource"`;
    respond(client, 401, "application/json",
        `{"jsonrpc":"2.0","error":{"code":-32001,"message":"unauthorized"},"id":null}`, extra);
}

private void startSse(Socket client)
{
    auto text = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";
    sendAll(client, cast(const(ubyte)[]) text);
}

private void writeSse(Socket client, string json)
{
    auto frame = "event: message\r\ndata: " ~ json ~ "\r\n\r\n";
    sendAll(client, cast(const(ubyte)[]) frame);
}

private void sendAll(Socket client, const(ubyte)[] data)
{
    size_t off;
    while (off < data.length)
    {
        auto n = client.send(data[off .. $]);
        if (n <= 0)
            return;
        off += n;
    }
}

private string reason(int status) pure
{
    switch (status)
    {
    case 200:
        return "OK";
    case 302:
        return "Found";
    case 400:
        return "Bad Request";
    case 401:
        return "Unauthorized";
    case 404:
        return "Not Found";
    case 405:
        return "Method Not Allowed";
    default:
        return "Error";
    }
}

private JSONValue initializeResult(Desk desk, string protocolVersion = "2026-07-28")
{
    JSONValue result = JSONValue.emptyObject;
    result["protocolVersion"] = JSONValue(protocolVersion);
    result["instructions"] = JSONValue(initializeInstructions(desk.endpoint(), desk.machine()));
    JSONValue caps = JSONValue.emptyObject;
    caps["tools"] = JSONValue.emptyObject;
    result["capabilities"] = caps;
    JSONValue info = JSONValue.emptyObject;
    info["name"] = JSONValue("harness-mcp");
    info["version"] = JSONValue("0.2.0");
    result["serverInfo"] = info;
    JSONValue machine = JSONValue.emptyObject;
    machine["name"] = JSONValue(desk.machine());
    machine["endpoint"] = JSONValue(desk.endpoint());
    result["machine"] = machine;
    return result;
}

private JSONValue toolsList(PolicyMode mode)
{
    JSONValue tools = JSONValue.emptyArray;
    void add(string name, string desc, string schema, bool readOnly)
    {
        JSONValue tool = JSONValue.emptyObject;
        tool["name"] = JSONValue(name);
        tool["description"] = JSONValue(desc);
        tool["inputSchema"] = parseJSON(schema);
        JSONValue notes = JSONValue.emptyObject;
        notes["readOnlyHint"] = JSONValue(readOnly);
        notes["destructiveHint"] = JSONValue(!readOnly);
        notes["openWorldHint"] = JSONValue(false);
        tool["annotations"] = notes;
        tools.array ~= tool;
    }
    add("rules_preamble",
        "Always-on rules plus skill descriptions. Call once at the start of a thread. Does not include skill bodies.",
        `{"type":"object","properties":{},"additionalProperties":false}`, true);
    add("rules_read",
        "One skill, or user, or a general/*.md file, with linked local detail inlined. Use the skill name from rules_preamble.",
        `{"type":"object","properties":{"id":{"type":"string"}},"required":["id"],"additionalProperties":false}`, true);
    add("machine_info",
        "Machine name, public MCP endpoint, and the timing policy.",
        `{"type":"object","properties":{},"additionalProperties":false}`, true);
    add("install_prompt",
        "The sentence a person pastes into a new chat so it uses this machine.",
        `{"type":"object","properties":{},"additionalProperties":false}`, true);
    add("mcps_list",
        "Names and when-to-use lines for other MCP servers on this machine. Not their manuals.",
        `{"type":"object","properties":{},"additionalProperties":false}`, true);
    add("mcps_manual",
        "The manual for one listed MCP server.",
        `{"type":"object","properties":{"name":{"type":"string"}},"required":["name"],"additionalProperties":false}`, true);
    add("file_list", "List one directory inside an exposed folder.",
        `{"type":"object","properties":{"path":{"type":"string"}},"required":["path"],"additionalProperties":false}`, true);
    add("file_read", "Read one file inside an exposed folder.",
        `{"type":"object","properties":{"path":{"type":"string"}},"required":["path"],"additionalProperties":false}`, true);
    add("file_search", "Search filenames and file text inside an exposed folder.",
        `{"type":"object","properties":{"path":{"type":"string"},"query":{"type":"string"},"maxResults":{"type":"integer"}},"required":["path","query"],"additionalProperties":false}`, true);
    add("file_write", "Write one file inside an exposed folder. Pass caller as the chat or thread id.",
        `{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"},"caller":{"type":"string"}},"required":["path","content","caller"],"additionalProperties":false}`, false);
    add("file_patch", "Search-and-replace patch inside an existing exposed file.",
        `{"type":"object","properties":{"path":{"type":"string"},"find":{"type":"string"},"replace":{"type":"string"},"replaceAll":{"type":"boolean"},"caller":{"type":"string"}},"required":["path","find","replace","caller"],"additionalProperties":false}`, false);
    add("file_delete", "Delete one file inside an exposed folder. Refuses directories.",
        `{"type":"object","properties":{"path":{"type":"string"},"caller":{"type":"string"}},"required":["path","caller"],"additionalProperties":false}`, false);
    if (mode != PolicyMode.filesOnly)
    {
        add("job_start",
            "Run a non-interactive CLI/shell command. Supports shell ('cmd','pwsh','powershell','sh') and optional timeoutSec.",
            `{"type":"object","properties":{"command":{"type":"string"},"cwd":{"type":"string"},"caller":{"type":"string"},"shell":{"type":"string","enum":["cmd","pwsh","powershell","sh"]},"timeoutSec":{"type":"integer"}},"required":["command","cwd","caller"],"additionalProperties":false}`, false);
        add("job_status",
            "Read a command that was still running. Stays open for holdSec.",
            `{"type":"object","properties":{"job":{"type":"string"}},"required":["job"],"additionalProperties":false}`, true);
        add("job_list", "List running and recent CLI/shell jobs in this process.",
            `{"type":"object","properties":{},"additionalProperties":false}`, true);
        add("job_cancel", "Cancel a running CLI/shell job by job id.",
            `{"type":"object","properties":{"job":{"type":"string"}},"required":["job"],"additionalProperties":false}`, false);
    }
    add("queue_list", "Tasks waiting on the machine, including handoff text.",
        `{"type":"object","properties":{},"additionalProperties":false}`, true);
    add("queue_cancel", "Cancel a queued task.",
        `{"type":"object","properties":{"id":{"type":"string"}},"required":["id"],"additionalProperties":false}`, false);
    add("queue_approve",
        "Approve a queued task. Requires the machine pair code, which the user types. Do not guess it.",
        `{"type":"object","properties":{"id":{"type":"string"},"pair":{"type":"string"}},"required":["id","pair"],"additionalProperties":false}`, false);
    add("lease_status", "Which chat or thread holds a worktree.",
        `{"type":"object","properties":{"worktree":{"type":"string"}},"required":["worktree"],"additionalProperties":false}`, true);
    JSONValue o = JSONValue.emptyObject;
    o["tools"] = tools;
    return o;
}

private JSONValue toolResult(string text, bool isError)
{
    JSONValue content = JSONValue.emptyArray;
    JSONValue part = JSONValue.emptyObject;
    part["type"] = JSONValue("text");
    part["text"] = JSONValue(text);
    content.array ~= part;
    JSONValue o = JSONValue.emptyObject;
    o["content"] = content;
    o["isError"] = JSONValue(isError);
    return o;
}

private string rpcResult(JSONValue id, JSONValue result)
{
    JSONValue o = JSONValue.emptyObject;
    o["jsonrpc"] = JSONValue("2.0");
    o["id"] = id;
    o["result"] = result;
    return o.toString();
}

private string rpcError(JSONValue id, int code, string message)
{
    JSONValue err = JSONValue.emptyObject;
    err["code"] = JSONValue(code);
    err["message"] = JSONValue(message);
    JSONValue o = JSONValue.emptyObject;
    o["jsonrpc"] = JSONValue("2.0");
    o["id"] = id;
    o["error"] = err;
    return o.toString();
}

private JSONValue progressNote(JSONValue token, string message)
{
    JSONValue params = JSONValue.emptyObject;
    params["progressToken"] = token;
    params["progress"] = JSONValue(1);
    params["message"] = JSONValue(message);
    JSONValue o = JSONValue.emptyObject;
    o["jsonrpc"] = JSONValue("2.0");
    o["method"] = JSONValue("notifications/progress");
    o["params"] = params;
    return o;
}

private string field(JSONValue obj, string key)
{
    if (obj.type != JSONType.object || (key in obj) is null || obj[key].type != JSONType.string)
        return null;
    return obj[key].str;
}

private string jsonString(string s)
{
    return JSONValue(s).toString();
}

private string authServerMeta(Desk desk)
{
    auto base = desk.settings.publicBase.strip;
    while (base.length && base[$ - 1] == '/')
        base = base[0 .. $ - 1];
    return `{"issuer":` ~ jsonString(base)
        ~ `,"authorization_endpoint":` ~ jsonString(base ~ "/oauth/authorize")
        ~ `,"token_endpoint":` ~ jsonString(base ~ "/oauth/token")
        ~ `,"registration_endpoint":` ~ jsonString(base ~ "/oauth/register")
        ~ `,"response_types_supported":["code"],"grant_types_supported":["authorization_code"],"code_challenge_methods_supported":["S256"]}`;
}

private string protectedMeta(Desk desk)
{
    auto url = desk.endpoint();
    auto base = desk.settings.publicBase.strip;
    while (base.length && base[$ - 1] == '/')
        base = base[0 .. $ - 1];
    return `{"resource":` ~ jsonString(url)
        ~ `,"authorization_servers":[` ~ jsonString(base) ~ `],"bearer_methods_supported":["header"]}`;
}

private bool allowedRedirect(Settings settings, string redirect)
{
    foreach (allowed; settings.redirects)
        if (allowed == redirect)
            return true;
    return false;
}

private string authorizePage(Settings settings, string query)
{
    auto q = formDecode(query);
    auto redirect = htmlEscape(q.get("redirect_uri", ""));
    auto state = htmlEscape(q.get("state", ""));
    auto client = htmlEscape(q.get("client_id", ""));
    auto challenge = htmlEscape(q.get("code_challenge", ""));
    auto method = htmlEscape(q.get("code_challenge_method", ""));
    return "<!doctype html><meta charset=\"utf-8\"><title>Allow this machine</title>"
        ~ "<p>This lets the chat use the folders and terminal this machine exposes.</p>"
        ~ "<form method=\"post\" action=\"/oauth/approve\">"
        ~ "<input type=\"hidden\" name=\"redirect_uri\" value=\"" ~ redirect ~ "\">"
        ~ "<input type=\"hidden\" name=\"state\" value=\"" ~ state ~ "\">"
        ~ "<input type=\"hidden\" name=\"client_id\" value=\"" ~ client ~ "\">"
        ~ "<input type=\"hidden\" name=\"code_challenge\" value=\"" ~ challenge ~ "\">"
        ~ "<input type=\"hidden\" name=\"code_challenge_method\" value=\"" ~ method ~ "\">"
        ~ "<label>Pair code from harness-mcp credentials <input name=\"pair\" autofocus></label> "
        ~ "<button type=\"submit\">Allow</button></form>";
}

private string htmlEscape(string s)
{
    import std.array : appender;

    auto app = appender!string();
    foreach (c; s)
    {
        if (c == '&')
            app.put("&amp;");
        else if (c == '<')
            app.put("&lt;");
        else if (c == '"')
            app.put("&quot;");
        else
            app.put(c);
    }
    return app.data;
}

private string[string] formDecode(string body)
{
    string[string] fields;
    if (body.length == 0)
        return fields;
    foreach (part; body.split("&"))
    {
        auto eq = indexOf(part, "=");
        if (eq < 0)
        {
            fields[urlDecode(part)] = "";
            continue;
        }
        fields[urlDecode(part[0 .. eq])] = urlDecode(part[eq + 1 .. $]);
    }
    return fields;
}

private string urlDecode(string s)
{
    import std.array : appender;

    auto app = appender!string();
    for (size_t i = 0; i < s.length; i++)
    {
        if (s[i] == '+' )
            app.put(' ');
        else if (s[i] == '%' && i + 2 < s.length)
        {
            app.put(cast(char) hexByte(s[i + 1 .. i + 3]));
            i += 2;
        }
        else
            app.put(s[i]);
    }
    return app.data;
}

private int hexByte(string hex)
{
    import std.ascii : isHexDigit;
    import std.conv : parse, to;

    if (hex.length != 2 || !isHexDigit(hex[0]) || !isHexDigit(hex[1]))
        return 0;
    return hex.to!int(16);
}

private string urlEncode(string s)
{
    import std.array : appender;
    import std.format : format;

    auto app = appender!string();
    foreach (c; s)
    {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~')
            app.put(c);
        else
            app.put(format("%%%02X", cast(uint) c));
    }
    return app.data;
}

private bool pkce(string verifier, string challenge)
{
    import std.base64 : Base64URLNoPadding;
    import std.digest.sha : sha256Of;

    if (verifier.length == 0)
        return false;
    auto dig = sha256Of(cast(const(ubyte)[]) verifier);
    auto encoded = Base64URLNoPadding.encode(dig);
    return encoded == challenge;
}

private string[] split(string s, string sep) pure @safe
{
    string[] parts;
    size_t start;
    while (start <= s.length)
    {
        auto hit = indexOf(s[start .. $], sep);
        if (hit < 0)
        {
            parts ~= s[start .. $];
            break;
        }
        parts ~= s[start .. start + hit];
        start = start + hit + sep.length;
    }
    return parts;
}

unittest
{
    auto s = Settings.init;
    auto desk = new Desk(s);
    auto srv = new DoorServer(desk);

    // Stateless MCP 2026-07-28: direct tools/list without prior initialize
    auto req = parseJSON(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`);
    auto rep = srv.dispatch(req, null, "2026-07-28");
    assert(rep.stateless);
    assert(rep.protocolVersion == "2026-07-28");
    assert(indexOf(rep.body, "file_patch") >= 0);
    assert(indexOf(rep.body, "job_cancel") >= 0);

    // RFC 7591 Dynamic Client Registration
    auto reg = srv.registerClient(`{"client_name":"Gemini","redirect_uris":["https://gemini.google.com/oauth/callback"],"token_endpoint_auth_method":"none"}`);
    assert(reg.status == 201, reg.body);
    assert(indexOf(reg.body, "dcr_") >= 0, reg.body);
}
