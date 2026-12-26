# Akyuu for Claude Code

This plugin connects Claude Code sessions to your local Akyuu store. It bundles:

- **MCP server:** runs `akyuu mcp` with the default (`ordinary`) tool set.
- **Session-start hooks:** three `SessionStart` hooks run `akyuu context --page 1` through `--page 3` so your `always`-tier and project-specific memories are loaded before your first prompt (and reloaded automatically after `/compact` or `/clear`). See [docs/hooks.md](../../docs/hooks.md) for why context is paginated. A fourth hook (`akyuu source hook`) passes the current session ID to Claude so it can attach provenance pointers when writing memories (see [docs/provenance.md](../../docs/provenance.md)); on older Akyuu builds without `source hook`, it stays silent and never fails.
- **`memory` skill:** concise guidance on reading and writing memories with the MCP tools (overridden by your store's own `policy/memory` if present).
- **Status line:** displays store counts and writes made in the current session, e.g. `650 memories, 50 refs · 2 written here`.
- **`/akyuu-note TEXT`:** appends a note straight to the current directory's episode log without spending a model turn.

## Installation

The plugin invokes `akyuu` from your `PATH` without passing `--root`. Make sure `root` is set in `~/.config/akyuu/config.toml` (or via `AKYUU_ROOT`) and confirm `akyuu status` works in your shell first (see [docs/install.md](../../docs/install.md)).

Then install the plugin inside Claude Code:

```text
/plugin install akyuu --marketplace lillycham/akyuu
```

If you previously configured the Akyuu MCP server or `SessionStart` hooks manually, remove them—otherwise each session will start two MCP servers and load your context twice.

If you run a shared local Streamable HTTP daemon (`akyuu mcp --http`), install `akyuu-http` instead (see [contrib/claude-code-http](../claude-code-http)). Do not install both `akyuu` and `akyuu-http` at the same time.

The status line and `/akyuu-note` rely on Claude Code's function hooks (an early-access feature). On Claude Code builds without function hooks, the MCP server, startup hooks, and skill continue to work normally.

## Development

```sh
claude plugin validate contrib/claude-code
claude plugin test contrib/claude-code
claude --plugin-dir contrib/claude-code
```
