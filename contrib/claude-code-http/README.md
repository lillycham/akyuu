# Akyuu for Claude Code (Streamable HTTP)

This plugin connects Claude Code sessions to a shared local Akyuu Streamable HTTP daemon (`akyuu mcp --http`) at `http://127.0.0.1:7421/mcp` instead of spawning one stdio `akyuu mcp` process per session. It bundles the same session-start hooks, `memory` skill, status line, and `/akyuu-note` command as [contrib/claude-code](../claude-code).

## Installation

1. Start the Streamable HTTP daemon on `127.0.0.1:7421` (either manually with `akyuu mcp --http` or persistently via `programs.akyuu.mcp.enable = true;` in the home-manager module; see [docs/agent-install.md](../../docs/agent-install.md)).
2. Confirm `akyuu status` works in your shell (the `SessionStart` hooks and `/akyuu-note` invoke `akyuu` from your `PATH`).
3. Install this plugin inside Claude Code:

```text
/plugin install akyuu-http --marketplace lillycham/akyuu
```

Do not install both `akyuu` and `akyuu-http` at the same time, and remove any manually configured Akyuu MCP server or `SessionStart` hooks—otherwise each session will register duplicate MCP servers and load context twice.

## Development

```sh
claude plugin validate contrib/claude-code-http
claude plugin test contrib/claude-code-http
claude --plugin-dir contrib/claude-code-http
```
