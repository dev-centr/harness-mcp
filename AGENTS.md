# harness-mcp

D. Link `tgc` and set `Tgc_default`. `@nogc` only for checks that do not call Phobos (`pathIsUnder`, `commandIsEscalated`). Process spawn, files, and JSON stay on the thread-local collector.

The file jail and the terminal policy are different doors. Do not enforce the folder list by wrapping the terminal in a path check.

Rules preamble is the always-on layer plus skill descriptions. Do not put skill bodies in that string.
