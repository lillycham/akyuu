# Places, notes and hooks

*Implemented 2026-10-11.*

This guide covers how Akyuu automatically loads project-specific memories based on your working directory, how `note` and `amend` streamline day-to-day writes, and how to wire up session-start hooks.

## Directory-aware manifests

The tier manifest (`policy/tiers`) supports two directory-based directives alongside regular tiers:

```text
always: me/profile me/preferences policy/memory
at ~/code/garden: me/projects/garden
log ~/code/garden: me/log/garden
log *: me/log
```

- `at DIR: refs` appends those refs to `context` whenever a session runs inside `DIR` or any of its subdirectories, placed after the regular tier refs.
- `log DIR: ref` sets the default episode log used by `note`. The most specific matching directory wins, and `*` acts as a fallback for any directory. Each `log` line names exactly one ref.
- `~` expands to your home directory.

Both the CLI and the MCP server use their current working directory by default. The `context` and `note` MCP tools also accept an explicit `cwd` argument for clients like Claude Desktop that don't launch the server from a project folder.

## Quick notes

`akyuu note TEXT` (and the `note` MCP tool) appends an episode directly to the log configured for the current directory, without needing to specify a ref. The memory kind defaults to `note` unless overridden with `--kind`.

The author (`agent`) is resolved in this order:
1. `--agent`
2. `$AKYUU_AGENT`
3. `agent` in `~/.config/akyuu/config.toml`
4. The client name reported over MCP (`clientInfo.name`, e.g. `claude-code`)
5. `agent` as a final fallback

If no `log` line in `policy/tiers` matches the current directory, `note` returns an error telling you which line to add.

## Amending memories

`akyuu amend REF --from TEXT --to TEXT` (or `--append TEXT`, and the matching `amend` MCP tool) updates a single passage without rewriting the entire memory. The `--from` text must match exactly once. The resulting memory preserves the original kind, author (unless overridden), and `about`, `derived_from`, and `refines` edges, then supersedes the old version under `REF`.

## Short IDs

Commands and MCP tools accept any unique prefix of 8 or more hex digits (with or without the `sha256-` prefix). List views truncate IDs to 12 hex digits, while `get` and `context` print full IDs and full bodies.

## Session-start hooks (Claude Code)

The Claude Code plugin in [contrib/claude-code](../contrib/claude-code) sets up these hooks automatically. If you prefer to configure them manually, add a `SessionStart` hook to `~/.claude/settings.json`:

```json
{
  "hooks": {
    "SessionStart": [
      { "hooks": [
        { "type": "command", "command": "akyuu context --page 1" },
        { "type": "command", "command": "akyuu context --page 2" },
        { "type": "command", "command": "akyuu context --page 3" }
      ] }
    ]
  }
}
```

Claude Code only keeps roughly 10,000 characters of output from a single hook; anything longer is spilled to a file with only a ~2,000-character preview shown to the model. `--page N` splits `context` into 9,500-character pages (configurable via `--budget`) so each hook prints one page. Pages past the end print nothing, so extra hook slots have no cost. Any single memory too large for a page is shown as its first line so the agent can fetch it on demand with `get`.

Because `akyuu context` inspects the current working directory, matching `at DIR` project refs are included automatically. Using the hook saves an initial tool call, though you shouldn't also instruct the agent to call `context` at startup—doing both duplicates a large block of text.

You can add a fourth hook to pass Claude Code's session ID to the agent for provenance pointers (see [provenance.md](provenance.md)). `akyuu source hook` reads Claude Code's hook payload from stdin and formats it as a brief note:

```json
        { "type": "command", "command": "akyuu source hook 2>/dev/null || true" }
```

Avoid putting `akyuu note` in a session-end hook: a shell script doesn't have the context to decide what was worth remembering. Let the agent record notes during the session instead.

Akyuu never edits `~/.claude/settings.json` on its own—add these entries yourself or install the plugin.

## Temporarily disabling memory

Occasionally you may want a session to start with a clean slate. Disabling the MCP server in your client settings doesn't disable `SessionStart` hooks because they invoke the CLI directly, so Akyuu provides its own kill switch that covers both:

- `AKYUU_DISABLED=1` disables memory for a single shell or session (`0`, `false`, `no`, `off`, or an empty value re-enables it). The environment variable takes precedence over the file below.
- `akyuu disable` creates a `disabled` marker file in the store root, keeping memory off for all sessions until you run `akyuu enable`.

While disabled, `akyuu context` prints nothing (so startup hooks stay silent) and every MCP tool call returns an error stating that memory is disabled. Other CLI commands continue to work normally so you can still inspect or edit the store manually.
