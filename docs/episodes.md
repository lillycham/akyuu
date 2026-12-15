# Episodic memory

*Implemented 2026-10-11 (`akyuu append`, `akyuu log`, and the `append` / `log` MCP tools).*

This document explains how episodic logs work in Akyuu, why they are structured the way they are, and how summarisation and forgetting fit into the model.

## Facts vs. episodes

| | Fact (semantic) | Episode (episodic) |
|---|---|---|
| Represents | Current state: a profile, preference, or project summary | Events: a decision, conversation, or observation at a point in time |
| Updated via | `supersede` (new text replaces the old) | `append` (new episode added to the chain; nothing is replaced) |
| Referenced by | A ref pointing to the latest version | A log: a ref pointing to the newest episode in a chain |
| Retention | Old versions become eligible for GC after ref generations roll over | Kept alive as long as the log ref exists |

Agents can write episodes cheaply and eagerly as work happens. Later, a consolidation pass distils clusters of episodes into facts stored under normal refs.

## How a log works

A log is simply a ref (such as `agent/episodes`) pointing at the **newest** episode. Each episode links to the previous one with a `follows` edge:

```
ref agent/episodes ──> e3 ──follows──> e2 ──follows──> e1
```

Logs created before `follows` existed chained episodes using a single `derived_from` edge. Akyuu reads both seamlessly: existing logs continue with `follows` on their next append without rewriting any older episodes.

`akyuu append REF --kind episode --agent NAME --body TEXT` writes the new episode, links it to the current head, and advances the ref under the shared mutation lock (creating the ref on the first append). Concurrent appends serialise cleanly against the latest head rather than creating discarded retry objects.

`akyuu log REF [-n N] [--full]` walks backwards from the newest episode, printing one line per entry and ending with `more: ID` when the output is truncated by a limit.

If a log stops because of `-n`, that is a normal continuation. If it hits a missing, corrupt, or unreadable episode instead, Akyuu reports an interruption with the offending ID and cause: the CLI prints the readable prefix and exits non-zero, while the MCP tool returns the prefix with `isError` set. An unreadable head is never treated as an empty log.

### Why `follows` instead of `supersedes`

Akyuu's garbage collector keeps any memory reachable from a ref, a pin, or a live memory's outgoing edges—liveness flows from newer memories to older ones. A `supersedes` edge intentionally does **not** keep its target alive, which is how replaced facts get collected. Because episodes shouldn't be dropped every time a new one is appended, logs use `follows`, which *does* keep its target alive. Giving it its own edge type (rather than reusing `derived_from`) also lets episodes cite separate evidence and lets `check` distinguish episodes from facts. As a result, the ref keeps `e3`, `e3` keeps `e2`, and the entire chain stays live.

Note that an episode that is merely `about` a topic is **not** kept alive by that edge, since the edge points *from* the episode *to* the topic. Without a log ref above it, an unattached note becomes eligible for GC once the grace period (1 hour by default) expires.

## Conventions and rules

- **Let the tool manage `follows`.** `append` adds the `follows` edge automatically and rejects memories that specify one manually. Use `about`, `about-ref`, or `refines` to link an episode to a topic, and `derived_from` for evidence. The very first episode in a log cannot have *exactly* one `derived_from` edge, because Akyuu interprets a single `derived_from` on legacy logs as a chain link.
- **No stale-link noise.** Because episodes capture what was true at the time they were written, `check` does not flag their links to older memory versions as stale.
- **One log per stream.** Keep separate logs for distinct streams (an agent, session, project, or persona). Multiple logs are fine, and a single summary can draw from more than one.
- **Keep episodes focused.** Short, single-topic episodes are much easier for search to surface later.

## Summaries

Logs only grow, so Akyuu supports layered summaries alongside a log. The underlying episodes remain intact; only the reading view changes.

- `akyuu log REF --todo` lists the oldest unsummarised stretches—runs of 8 episodes (`--size`) excluding the newest 10 (`--keep`).
- `akyuu summarise REF --source ID ... --agent NAME --body TEXT` writes a summary with `derived_from` edges to each source episode and appends it to `REF.l1` (itself a normal log). The sources must be the oldest unsummarised run, keeping coverage contiguous from the start of the log.
- Once `REF.l1` accumulates 8 unsummarised summaries, `--todo` prompts for level 2 (`REF.l2`, a summary of summaries), and so on up the hierarchy.
- `akyuu log REF --resolution` renders older covered stretches as their highest-level summary and everything else in full. Passing `--budget CHARS` trims older unsummarised episodes to their first line and reduces the number of full recent episodes until the output fits, adding a note at the end if it had to trim. If the budget is too small to fit even then, it fails and reports what it needs rather than silently dropping stretches.
- `akyuu unfold ID` prints the full source memories behind a summary. Always unfold before quoting a summary as fact.

Creating a summary requires complete, readable chains at every existing level: an unreadable episode or level ref aborts before publication. Only a missing level ref indicates that no higher level exists yet.

The corresponding MCP tools are `log` (with `todo` or `resolution`), `summarise`, and `unfold`.

## Reading episodes

- Use `log` to read recent entries from a specific stream.
- Use `search` to query across both logs and facts. Episodes are indexed in full, though ranking favours memories held directly by a ref and newer entries.
- Use `get ID` to inspect a single episode and `neighbours ID` to see what links to it.

## Forgetting

Forgetting in Akyuu is always deliberate so nothing disappears by accident. To prune the older history of a log, supersede the log ref with a summary:

```sh
akyuu supersede agent/episodes --kind summary --agent NAME --body "…"
```

Because `supersedes` does not keep its target alive, the old episode chain becomes eligible for GC once it ages out of the ref's generation history (`keepGenerations` is 5 by default, so after five further ref updates, or immediately with `--keep-generations 0`). Subsequent `append` calls continue from the new summary, which stays behind as a record of what was dropped.

If you want to keep a specific episode permanently, either pin it (`akyuu pin ID`) or cite it with a `derived_from` edge from a fact under a ref.

## Promoting episodes to facts

During consolidation (see `policy/consolidation`), an agent can read through a log, distil what matters into a fact under a ref, and link it back to the supporting episodes via `derived_from`. Those edges keep the cited episodes alive even if the rest of the log is later summarised and forgotten.

## Personas

A conversational agent with an evolving persona works best split into two memories:

- A **core** written and edited by you, kept stable in the `always` tier.
- An **adaptations** memory that the agent supersedes as it learns, bounded in size and reviewed during consolidation.

The episode log acts as the audit trail for those adaptations. Separating the two prevents silent persona drift: the core never changes on its own, and every revision of the adaptations remains inspectable.

## Not yet built

- Per-log retention policies (for example, keeping the last *N* episodes and automatically prompting to summarise the rest).
- Branching logs where two agents append to different heads of the same log. Because `append` compare-and-sets the ref, it never creates forks.
