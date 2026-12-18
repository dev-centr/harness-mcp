# harness-mcp

Remote Stateless Streamable HTTP MCP door (`2026-07-28` + `2025-06-18`) for one machine. A remote web chat (such as **Gemini Web Custom Apps** or **Claude Web**) calls this process over HTTPS to drive files (`file_list`, `file_read`, `file_search`, `file_write`, `file_patch`, `file_delete`), CLI/shell jobs (`job_start` with `cmd`/`pwsh`/`powershell`/`sh`, `job_status`, `job_list`, `job_cancel`), and on-demand skills/rules (`rules_preamble`, `rules_read`).

> **Remote-only warning:** Do **not** install `harness-mcp` in local coding harnesses (Antigravity, Cursor, Claude Code, Codex, OpenCode, Hermes, Grok Bot). Local harnesses already have direct shell and filesystem access; keep local harnesses MCP-free for CLI tools and reserve `harness-mcp` exclusively for shell-less remote web chats.

## Gemini Web Custom Apps setup (`gemini.google.com`)

Gemini Web supports custom remote MCP servers via **Settings → Connected Apps → Custom apps → Add a custom app** when exposed over HTTPS **Streamable HTTP** (`https://<your-host>/mcp`):

1. Add at least one project root: `harness-mcp root add Z:\code\your-repo`
2. Expose `127.0.0.1:8765` over HTTPS via a Cloudflare Tunnel (`cloudflared`) and bind your hostname with `harness-mcp dns bind ...` (or set `publicBase` in `%LOCALAPPDATA%\harness-mcp\config.kdl`).
3. Start the server (`harness-mcp serve`), check `harness-mcp credentials` locally for the pair code, and authorize once in the browser OAuth flow (supports PKCE + RFC 7591 Dynamic Client Registration + RFC 9728 metadata).

## Start

`harness-mcp ?` prints the command reference.

`harness-mcp serve` listens on `127.0.0.1` and prints the install sentence. Paste that sentence into the chat. It names the machine and the endpoint.

`harness-mcp credentials` prints the connector client id, client secret, and pair code. Those stay on this machine. Do not paste them into the chat.

`harness-mcp root add <folder>` exposes one folder to the file tools.

## Rules

`harness-mcp rules preamble` prints the always-on layer and each skill description.

`harness-mcp rules read <skill>` prints that skill and the local files it links.

## Terminal

A command call stays open for `holdSec` (20 seconds unless you change it). If the command is still going, the result says `running` and includes a job id. The chat tells you it is running and calls `job_status` later. The process is killed at `timeoutSec`.

Escalated commands (`sudo`, `gsudo`, `runas`) are queued. Approve them on this machine with `harness-mcp queue approve <id>`, or cancel them from the chat. Approving from the chat requires the pair code.

## Hostname

`harness-mcp dns bind` updates a Cloudflare A or CNAME record using `CLOUDFLARE_API_TOKEN`. You create that token in the Cloudflare dashboard. This program does not register an application there. The record has to point at a public address or a tunnel hostname you already have. This program does not start the tunnel. On success the install sentence uses `https://` that hostname.

## Setup window

This version is the command line. A Dew window is waiting on readable text in Dew. The software backend still draws a bar in place of each glyph.

## Changelog

See [CHANGELOG.adoc](CHANGELOG.adoc).
