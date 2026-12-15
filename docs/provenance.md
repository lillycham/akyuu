# Provenance: tracing where a memory came from

*Implemented: `source` pointers, `source add`, `source show`, `source verify`, the `source_show` MCP tool (supporting Claude Code, Codex, and omp/pi transcripts), integrity hashing (`--hash`), and the Claude Code session-start hook (`source hook`).*

When an agent writes down a fact during a session, a month later that note is often all you have left—with no easy way to check whether it was accurate or what the context was. Provenance pointers solve this by recording which session and timestamp a memory came from, letting `akyuu source show` pull up the surrounding conversation on demand.

Akyuu doesn't copy raw transcripts into the store. Transcripts stay where the agent harness writes them (or in your own archive), and the pointer simply records where to look. That keeps the store small, immutable, and free of raw conversation logs you may not want persisted.

## How a pointer looks

A pointer is a regular memory of kind `source` whose body is a small set of `key: value` lines:

```text
format: claude-code
session: 0775d85c-5836-4715-a3a7-f306d261bf49
at: 2026-11-01T19:00:58Z
```

| Field | Meaning |
|---|---|
| `format` | Transcript format: `claude-code`, `codex`, or `omp`. |
| `session` | Session identifier (the ID used in the transcript filename). |
| `at` | UTC timestamp the memory refers to, at whole-second precision. |
| `from`, `to` | Optional. IDs of the first and last record in a span; when both are present, `source show` prints that exact range. |
| `hint` | Optional. Human-readable path relative to a root. Never used for file lookup and must not contain a home directory. |
| `sha256` | Optional. Hash of the records between `from` and `to` after applying the strip rule (see [Integrity checks](#integrity-checks)). |

Memories link to their pointer with a `derived-from` edge. Because this doesn't alter the store format, older versions of Akyuu can still read stores containing pointers—they just see ordinary memories of kind `source`.

## Basic usage

Create a pointer and attach a memory to it:

```sh
$ akyuu source add --session 0775d85c-5836-4715-a3a7-f306d261bf49
sha256-…                                  # the pointer's ID
$ akyuu add --kind fact --agent me --derived-from sha256-… --body "We chose zstd for the archive."
```

Pass `--at` (e.g. `2026-11-01T19:00:58Z`) to pinpoint a past moment. If omitted, it defaults to the current time, which is usually what you want when an agent records a pointer mid-session.

Inspect the source conversation later:

```text
$ akyuu source show <id of the fact>
source sha256-ff9af3e764dc: claude-code session 0775d85c-…, around 2026-11-01 19:00:58 UTC
  read from live file /…/0775d85c-….jsonl

[2026-11-01T19:00:57Z] user: why did you pick zstd

[2026-11-01T19:00:58Z] assistant: it compresses these files well
```

`source show` accepts either the pointer's ID or the ID of any memory derived from it. Use `--before` and `--after` to adjust how many records are shown around the timestamp (defaults: 6 before, 2 after). Each entry displays its timestamp, speaker (`user`, `assistant`, or `tool` for tool output), and content; thinking blocks, tool calls, and tool results are labelled, and long passages are truncated.

`source verify <id>` checks whether the transcript can be located without printing it, exiting with status 1 if it isn't available.

## Configuring transcript roots

Pointers are resolved against roots declared in `~/.config/akyuu/config.toml`, each pairing a directory with its transcript format:

```toml
[source]
roots = [
  { format = "claude-code", path = "~/.claude/projects" },
  { format = "codex", path = "~/.codex/sessions" },
  { format = "omp", path = "~/.omp/agent/sessions" },
  { format = "omp", path = "~/archive/sessions/omp" },
]
```

There are no built-in defaults—Akyuu won't guess where your harnesses keep their logs. Run `akyuu config` to see which roots are active.

Supported formats:

| Format | Agent | Filename pattern | `session` value | Extracted records |
|---|---|---|---|---|
| `claude-code` | Claude Code | `<session>.jsonl` | Full filename stem | User and assistant turns, including tool calls and results. |
| `codex` | Codex CLI | `rollout-<time>-<session>.jsonl` | Trailing ID | Messages, summarised reasoning, tool calls/outputs, and inter-agent messages. Record IDs are ordinals. |
| `omp` | oh-my-pi / pi | `<time>_<session>.jsonl` | Trailing ID (or session name) | User, assistant, and tool-result messages. Record IDs are entry IDs. |

For `codex` and `omp`, the trailing ID must be the full identifier (36 characters for standard UUIDs)—partial suffixes won't match. Codex developer messages (host-injected instructions) are omitted from `source show`.

Akyuu searches recursively under each root for matching filenames (without following symlinks). The part before the extension is the *stem*, and three extensions are recognised:

- `.jsonl`: the agent's live transcript file.
- `.jsonl.zst`: an archived copy.
- `.N.jsonl.zst`: the *N*th archived version of a session that continued growing after an earlier archive. This matches the layout written by [engi](https://github.com/lillycham/engi), though any directory following the same naming works.

Live `.jsonl` files take precedence over archives. If multiple live copies exist, the largest file wins (since forked or copied sessions often leave a shorter duplicate behind). Among archived copies, the highest version number wins.

Compressed `.zst` files are decompressed via the `zstd` CLI rather than a linked library, so `zstd` must be on your `PATH`. If it isn't available, `source show` reports that the archive cannot be read.

## Missing sessions

Because pointers travel with the store (for example, when syncing across machines) while raw transcripts usually don't, a transcript may not exist on the current machine. In that case `source show` and `source verify` report `not available` and exit with status 1. This is expected and isn't treated as store corruption—`akyuu verify` and `akyuu check` don't flag it.

## Visibility and MCP access

On the command line, `source show` only prints transcripts you already have filesystem access to.

The `source_show` MCP tool exposes the same functionality (`id`, `before`, `after`) to agents, so it is **disabled by default**. To enable it, opt in explicitly in `~/.config/akyuu/config.toml`:

```toml
[source]
mcp = true
roots = [{ format = "claude-code", path = "~/.claude/projects" }]
```

It is off by default because enabling it lets one agent read transcripts from another agent's sessions. Once enabled, `source_show` is available across all tool sets (`ordinary`, `maintenance`, and `topic`). Missing transcripts or unconfigured roots return a descriptive tool error.

## Integrity checks

A pointer with `from` and `to` bounds can also store a hash of that transcript span:

```sh
$ akyuu source add --session 0775d85c-… --from <id> --to <id> --hash
```

This computes the SHA-256 of every raw line from record `from` through record `to` (including non-conversation lines in between), LF-terminated, after applying the *strip rule*—which replaces image data and opaque signatures with placeholders containing their length and hash, leaving everything else untouched. Running `source verify` re-hashes the span and reports one of:

- `hash intact`: the records match what was hashed when the pointer was created.
- `hash CHANGED`: the records differ (the transcript was edited or resolved to a different file).
- `hash not checked` (with a reason): verification couldn't run.

`source verify` exits 0 only when the hash is intact, and 1 otherwise.

The strip rule exists because [engi](https://github.com/lillycham/engi) strips raw image payloads when archiving transcripts, so hashing raw bytes wouldn't match between a live file and its archive. Hashing the stripped form produces the same digest for both while still catching modified images via their placeholder hashes.

Rather than reimplementing the rule, Akyuu shells out to `engi strip`, so `engi` must be on your `PATH` to use `--hash` or verify hashes. The canonical specification lives in `docs/strip-rule.md` in the `engi` repository. Note that if a future version of the strip rule changes the placeholder format, older hashes will report as `CHANGED`.

## Letting agents create pointers automatically

Agents don't normally know their own session ID, so Akyuu provides a start hook for Claude Code. `akyuu source hook` reads Claude Code's hook JSON from stdin, extracts `session_id`, and prints instructions for the agent:

```text
This is a claude-code session, id 0775d85c-….
When you write a memory that comes from this conversation, make a pointer to it …
  akyuu source add --format claude-code --session 0775d85c-…
It prints the id of the pointer. Give that id as derived_from when you write the memory. …
```

The Claude Code plugin in [contrib/claude-code](../contrib/claude-code) wires up this hook automatically, and its `memory` skill explains when to use it. To configure the hook manually, see [hooks.md](hooks.md). The command stays silent if stdin doesn't contain a valid session ID, and wrapping it with `2>/dev/null || true` keeps it quiet on older Akyuu builds that lack `source hook`.

During a session, the agent runs `akyuu source add --session <id>` whenever it records something a future session might want to verify, then passes the returned pointer ID as `derived_from`. The `note` MCP tool accepts `derived_from` in the `ordinary` and `maintenance` tool sets; the `topic` tool set omits it, so agents using `topic` link pointers with `akyuu add --derived-from` instead.

This hook currently supports Claude Code only. Other harnesses structure their hook payloads differently, and Codex's rollout filename ID can differ from the `session_id` inside its metadata, so hooks for Codex and omp need their own handling before being added.

## Not yet built

- Session-start hooks for Codex and omp.
