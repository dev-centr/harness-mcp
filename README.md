# harness-mcp

Remote door for one machine. A chat on another computer calls this process over MCP. File tools stay inside the folders you add. The terminal is a separate door. Rules arrive as an index, and one skill comes back in a single read.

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
