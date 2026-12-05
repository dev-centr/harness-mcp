/// Bind a hostname on Cloudflare with a token the user creates. This process does not register an OAuth app.
module harnessmcp.dns;

import std.json : JSONType, JSONValue, parseJSON;
import std.string : strip;
import std.uri : encodeComponent;

struct DnsBind
{
    bool ok;
    string message;
    string hostname;
}

string zonesPath(string zoneName) pure @safe
{
    return "/client/v4/zones?name=" ~ encodeComponent(zoneName);
}

string recordsPath(string zoneId, string fqdn) pure @safe
{
    if (fqdn.length == 0)
        return "/client/v4/zones/" ~ zoneId ~ "/dns_records";
    return "/client/v4/zones/" ~ zoneId ~ "/dns_records?name=" ~ encodeComponent(fqdn);
}

DnsBind bindCloudflare(string token, string zoneName, string hostLabel, string type, string content)
{
    DnsBind result;
    if (token.length == 0)
    {
        result.message = "Set CLOUDFLARE_API_TOKEN. Create a token in the Cloudflare dashboard. This program does not register an app.";
        return result;
    }
    if (type != "A" && type != "CNAME")
    {
        result.message = "type must be A or CNAME.";
        return result;
    }
    auto zoneBody = cf("GET", zonesPath(zoneName), token, null);
    JSONValue zoneJson;
    try
        zoneJson = parseJSON(zoneBody);
    catch (Exception)
    {
        result.message = "Cloudflare did not return zone JSON.";
        return result;
    }
    if (!flag(zoneJson, "success") || zoneJson["result"].type != JSONType.array || zoneJson["result"].array.length == 0)
    {
        result.message = "No Cloudflare zone named " ~ zoneName ~ ".";
        return result;
    }
    auto zoneId = zoneJson["result"].array[0]["id"].str;
    auto fqdn = hostLabel.strip;
    if (fqdn.length == 0 || fqdn == "@")
        fqdn = zoneName;
    else if (indexOfDot(fqdn) < 0)
        fqdn = fqdn ~ "." ~ zoneName;
    auto existing = cf("GET", recordsPath(zoneId, fqdn), token, null);
    string recordId;
    try
    {
        auto found = parseJSON(existing);
        if (flag(found, "success") && found["result"].type == JSONType.array && found["result"].array.length)
            recordId = found["result"].array[0]["id"].str;
    }
    catch (Exception)
    {
    }
    JSONValue body = JSONValue.emptyObject;
    body["type"] = JSONValue(type);
    body["name"] = JSONValue(fqdn);
    body["content"] = JSONValue(content);
    body["proxied"] = JSONValue(true);
    body["ttl"] = JSONValue(1);
    string path = recordsPath(zoneId, null);
    string method = "POST";
    if (recordId.length)
    {
        path = "/client/v4/zones/" ~ zoneId ~ "/dns_records/" ~ recordId;
        method = "PUT";
    }
    auto saved = cf(method, path, token, body.toString());
    try
    {
        auto done = parseJSON(saved);
        if (!flag(done, "success"))
        {
            result.message = "Cloudflare refused the record.";
            return result;
        }
    }
    catch (Exception)
    {
        result.message = "Cloudflare did not return record JSON.";
        return result;
    }
    result.ok = true;
    result.hostname = fqdn;
    result.message = "Pointed " ~ fqdn ~ " at the target with a " ~ type ~ " record.";
    return result;
}

private bool flag(JSONValue v, string key)
{
    return (key in v) !is null && v[key].type == JSONType.true_;
}

private ptrdiff_t indexOfDot(string s) pure @safe
{
    import std.string : indexOf;

    return indexOf(s, '.');
}

private string cf(string method, string path, string token, string body)
{
    version (Windows)
        return winHttpJson(method, "api.cloudflare.com", path, token, body);
    else
        return `{"success":false,"errors":[{"message":"DNS bind is implemented with WinHTTP on Windows."}]}`;
}

version (Windows)
private string winHttpJson(string method, string host, string path, string token, string body)
{
    import core.sys.windows.winhttp;
    import std.utf : toUTF16z;

    auto session = WinHttpOpen(toUTF16z("harness-mcp"), WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
        null, null, 0);
    if (session is null)
        return `{"success":false}`;
    scope (exit)
        WinHttpCloseHandle(session);
    auto connect = WinHttpConnect(session, toUTF16z(host), INTERNET_DEFAULT_HTTPS_PORT, 0);
    if (connect is null)
        return `{"success":false}`;
    scope (exit)
        WinHttpCloseHandle(connect);
    auto req = WinHttpOpenRequest(connect, toUTF16z(method), toUTF16z(path),
        null, null, null, WINHTTP_FLAG_SECURE);
    if (req is null)
        return `{"success":false}`;
    scope (exit)
        WinHttpCloseHandle(req);
    auto headers = "Authorization: Bearer " ~ token ~ "\r\nContent-Type: application/json\r\n";
    WinHttpAddRequestHeaders(req, toUTF16z(headers), cast(uint) -1, WINHTTP_ADDREQ_FLAG_ADD);
    auto bytes = cast(ubyte[]) body;
    auto sent = WinHttpSendRequest(req, null, 0,
        bytes.length ? bytes.ptr : null, cast(uint) bytes.length, cast(uint) bytes.length, 0);
    if (!sent || !WinHttpReceiveResponse(req, null))
        return `{"success":false}`;
    ubyte[] sink;
    ubyte[2048] buf;
    uint got;
    while (WinHttpReadData(req, buf.ptr, cast(uint) buf.length, &got) && got > 0)
        sink ~= buf[0 .. got];
    return cast(string) sink;
}

unittest
{
    assert(zonesPath("example.com") == "/client/v4/zones?name=example.com");
    auto missing = bindCloudflare(null, "example.com", "ai", "A", "203.0.113.10");
    assert(!missing.ok);
    assert(missing.message.length > 0);
}
