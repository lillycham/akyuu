# Changelog

## Unreleased

### Fixed

- A search with an empty query, or with only white space, finds nothing in
  every mode. Before, a search by words and meaning, or by meaning only, ran the
  embedding command and gave an arbitrary list of memories.
- `akyuu context` says that the manifest names a missing ref only if it does. A
  missing ref that only the caller asked for (`--ref`, or `refs` over MCP) has
  its own line.

## 0.5.2.0 (2026-12-22)

### Added

- `akyuu mcp --http` serves MCP over Streamable HTTP on `127.0.0.1` (port 7421,
  or `--port`), so that many agents can share one process, one cache and one
  embedding worker. `/mcp` has the tool set of `--tool-set`, and
  `/mcp/ordinary`, `/mcp/topic` and `/mcp/maintenance` have the others. The
  server does not know where a client works, so give `cwd` to `context` and
  `note`. The home-manager module has `programs.akyuu.mcp` for it.

### Changed

- The web view asks only for the data that the open tab shows, and once for
  each change of the store. Before, each change read the graph and ran the
  check on every tab. A hidden page asks for nothing.
- A search by meaning, a recall of a topic and `akyuu check` are faster. On a
  store of 1,543 memories, a fused search takes 50 ms (80 ms before) and
  `check` takes 341 ms (624 ms before). The results are the same.

### Fixed

- `akyuu serve` and `akyuu replica serve` refuse an API request that a page of
  another website makes. Such a page could not read the answer, but it could
  start a check or run the embedding command.
- The web view keeps the tab that you click while it starts. It leaves an open
  wiki page alone when something else in the store changes, so the older
  episodes that you opened stay open. "Show hits in the graph" always draws the
  graph, and the Check tab notices `akyuu review`.
- `akyuu replica sync` no longer saves the tip of a branch that belongs to
  another store. Before, one such sync (also with `--dry-run`) could stop the
  replica from syncing again. `replica sync-config` takes a new target while
  the replica has not synced yet.
- `akyuu replica append` refuses a first episode with exactly one
  `--derived-from`, as `akyuu append` does. A reader took that evidence for
  an episode of the log.
- `akyuu context` works when a ref that it does not show is damaged.
- `akyuu check` and the web view work when one object is not a valid memory.
  `akyuu verify` reports the object.
- `akyuu check` reports a fork once, and not again for each older version. It
  also finds a duplicate when two other copies of the text are related.
- `akyuu serve` answers other requests while a search waits for the embedding
  command.
- Text in arguments is read as UTF-8 in any locale. On Linux with the C locale
  (a container, a timer), each non-ASCII byte of `--body`, `--kind` or a search
  became a replacement character, and `akyuu add` stored the damaged text.
- On macOS, `akyuu mcp` stops when the last writer of a named pipe on its input
  is gone. Since 0.5.1 it went on running. Ordinary pipes had no problem.
- The helper shell of a sync or an embedding call ends when akyuu is killed.

## 0.5.1.0 (2026-12-15)

### Added

- A switch that turns memory off. `akyuu disable` writes the file `disabled`
  in the root, and `akyuu enable` removes it. `AKYUU_DISABLED=1` does the same
  for one shell or session, and `AKYUU_DISABLED=0` turns memory on again when
  the file is there. While memory is off, `context` prints nothing and the MCP
  tools refuse with a message. The other commands still work.

### Changed

- `akyuu mcp` moves new-memory embedding off the synchronous write reply path
  onto a bounded background worker (capacity 32) with drop-and-log
  backpressure, brief settle-before-read for semantic queries, bounded drain
  on EOF, and clean `SIGTERM` shutdown.
- `akyuu` is built with `-threaded -rtsopts=ignore`, uses `PRAGMA
  synchronous = NORMAL` and `temp_store = MEMORY` on derived SQLite caches
  (`cache.sqlite`, `embeddings.sqlite`), streams `stdio` MCP I/O in chunks
  with `Builder` replies, resolves 2+-hex ID prefixes in a single shard
  directory, caches live-head topic shingles in memory, and reuses preloaded
  replica snapshots across commit writes.
- Removed `x86_64-darwin` from the flake systems.

### Fixed

- The SQLite caches (`cache.sqlite`, `embeddings.sqlite`) get the owner-only
  mode, like every other file of a store: each run sets a creation mask of
  `077`, and each open sets the mode of its two files back to `0600`. A
  cache that an older akyuu has left readable by others is repaired the
  next time akyuu runs.
- `akyuu config` shows each free-form arg of the embed profile as
  `(set, N characters)` instead of its value. The args go to the embed
  command in the environment, and any one of them can hold a secret.
- `akyuu mcp` reads each request line with a limit of 16 MiB. A client that
  sends one line far larger (a broken or hostile one) gets one parse
  error, and the server goes on reading the requests behind it.
- The sync transport no longer removes the reserved name of the git status
  file before the command runs. The name is in place from the start, so
  there is no window for another user to place their own file at it.
- The sync transport runs the revision arguments of `merge-base` and
  `ls-tree` behind `--`, as its other git calls do. Both were already
  validated as hex, so this is consistency, not a fix on its own.
- Hardened Nix helper scripts (`backup.sh`, `embed-llama.sh`,
  `embed-openai.sh`), process-group cleanup, and `home-manager` module helper
  paths.
- Fixed stale async races and rendering overhead in the web UI, along with
  bugs and races across core, CLI/MCP, and sync.

## 0.5.0.0 (2026-11-13)

### Compatibility

- Every command and MCP tool that writes a memory refuses a body with only
  white space. Old empty memories remain readable.

### Added

- `verify` says "in trash" for an edge target that GC moved to the trash and
  has not deleted yet. It was "missing" until the trash TTL had passed. The
  JSON of the web UI has a new key `trashed`.
- A Claude Code plugin in `contrib/claude-code`, with a marketplace at the
  root of the repository. It adds the MCP server and the `SessionStart` hooks.
  It also adds a `memory` skill, a status line and `/akyuu-note`.
- `mcp --tool-set topic`: tools for an agent that should not handle ids. It
  names topics (refs) and writes plain text. `recall` finds topics or reads
  one, `remember` makes a topic, `add_to` adds a line, `revise` changes a
  part, `replace` rewrites the whole text, and `note` records an episode.
  `context`, `log` and `unfold` are in the set too. `add_to`, `revise` and
  `replace` change a topic under the store lock, so they never lose a race
  and leave no spare memory. Only `replace` takes a version: the one that
  `recall` shows. A stale version is refused with the current text. The
  tools refuse a log. The list of tools is about 8 KB, against 13 KB for
  the ordinary set. The default stays `ordinary`.
- `recall` of a topic in the topic tool set ends with a `related:` line. It
  lists up to three other topics that belong with the topic, each with a
  reason: `linked`, `mentioned` or `similar text`. The list is computed when
  `recall` runs and is never stored. It uses the vectors if an embedding
  profile is set. Without vectors it lists only topics that are linked or
  mentioned. Topics that the topic is about, or that are about it, are not
  listed again. Set `[topic] related = false` (or `AKYUU_TOPIC_RELATED=false`)
  to turn it off. `[topic] parallel` (or `AKYUU_TOPIC_PARALLEL`, a list
  separated by commas) names namespaces whose topics are parallel instances
  of one kind, such as `work/projects`. Two such topics are then related only
  if they are linked or mentioned.

- An evaluation harness for the CLI and MCP, with isolated fixture stores
  and model-free checks of the agent scenarios.

- Provenance: a memory can point at the part of an agent session that it came
  from (docs/provenance.md). A pointer is a memory of kind `source` with a
  few `key: value` lines, so the store format does not change. `source add`
  makes one, `source show` prints the records of the session around its time,
  and `source verify` says where the session is. Transcripts are found under
  the new `[source] roots` of the config file, as the agent's own files or as
  an archive (`<session>.jsonl.zst`, read with `zstd`). The formats are
  `claude-code`, `codex` (the rollouts of the Codex CLI) and `omp` (oh-my-pi,
  and pi, which has the same shape). With `[source] mcp = true`, `akyuu mcp` offers the
  tool `source_show` (the arguments are `id`, `before` and `after`) in every
  tool set. It is off by default, because it hands the text of one agent's
  sessions to another. `source add --hash` stores the SHA-256 of the records
  from `--from` to `--to` after the strip rule of the archive tool engi, and
  `source verify` says `hash intact` or `hash CHANGED`. akyuu runs `engi
  strip` for the rule, so `engi` must be on the PATH for that.
  `source hook` reads the JSON that a start hook of Claude Code gets on its
  standard input and prints the id of the session, with the command that makes
  a pointer to it. The Claude Code plugin has this hook, and its `memory` skill
  says when to use it.

- An experimental replicated store (`replica` and `mcp --tool-set replicated`,
  docs/sync-architecture.md). A replica records causal events over topics,
  logs, pins and reviews, publishes immutable checkpoints through `CURRENT`,
  keeps a durable archive outbox, and syncs over a bare Git repository with
  incremental bundle trees. Concurrent heads stay visible until an explicit
  resolution (`resolve`, with `--select`, `--as-log`, or a merged body). `replica migrate` copies
  a snapshot of an existing store into a new replica, `replica verify` checks
  every accepted file and link, `replica gc` evicts inactive local copies
  after archiving, and `replica serve` runs a read-only browser for the
  replica.

### Fixed

- A memory with one `derived-from` edge to an episode that has a `follows`
  edge is no longer read as an episode of an old log. Before, a project that
  derived from one note showed the whole log of that note as its own history,
  and `check` reported it as a long log.
- Parallel namespaces require a link or a mention for related topics.
  A high cosine score cannot bypass this requirement.
- Related-topic statistics compute each vector's norm once and do not retain
  the list of all pair scores.
- Evaluation checks use the maintenance tool set for maintenance operations.
  They supply the required version for `amend`. A note does not invalidate
  the scenario that changes an existing fact.

## 0.4.0.0 (2026-10-25)

### Compatibility

- MCP uses the ordinary tool set by default. Use `mcp --tool-set maintenance`
  for raw object, ref, and consolidation tools.
- MCP `supersede` and `amend` require `expected` in both tool sets.
  Read the current memory before each revision. A stale version causes an error.
- Ordinary `add` requires a new `ref`. Ordinary `add` and `supersede` use
  the configured agent as the default author. An explicit `agent` overrides it.

- Update all writers and GC jobs together. Old processes do not use the shared
  mutation lock. Restart old MCP servers before concurrent use.
- An unreadable log returns an error instead of a complete or empty history.
  The CLI preserves its readable prefix and fails. MCP sets `isError`.

Memory bytes, IDs and the ref file format do not change.

### Added

- The web UI Graph tab opens on a topic map: one box for each ref, grouped by
  namespace, with the number of versions or episodes. Point at a box to see
  its links to other topics. The old view of every memory stays as "history".
- Optional seals in the web UI: a small carved mark on each topic and in the
  memory panel, made from the id of the memory or the name of the ref. The
  "seals" switch in the header turns them on. They are off by default.
- `/api/graph` nodes have `aboutRefs`, the refs that the memory is about.

### Fixed

- GC and writers share one mutation lock. Reference and pin target checks run
  under that lock. A sweep also checks its candidates against current roots.
- A stale expectation or reference name conflict rejects a proposal before
  the store saves it. Reference creation and episode append use the same
  publication checks.
- Log traversal distinguishes completion, a limit and an unreadable episode.
  Summary creation refuses incomplete chains. Corrupt level refs are errors,
  not absent levels.
- The llama.cpp helper checks the live model path before reuse or text
  transmission. It refuses a different or unverifiable server on the port.
- Optional embeddings share one five-second deadline across configuration,
  all chunks and vector writes. The first failed chunk stops the operation.
  SQLite contention skips optional vectors. Cancellation stops command
  children without stopping successful persistent model servers.
- Helper checks keep a live process-group owner until cleanup finishes.
  This avoids macOS permission errors for groups with only zombie processes.

Object publication and reference replacement are still separate file writes.
A crash or I/O failure between them can leave a searchable, unreferenced
object. A stale expectation does not create such an object.

## 0.3.0.0 (2026-10-17)

### Compatibility

- A store that this version writes can have memories with `about-ref` and
  `follows` headers. akyuu 0.2.0.0 and older refuse those memories, and the
  store has no format version, so update every machine and backup tool that
  reads the store together.
- The cache has a new table (schema 4). It is rebuilt by itself on the first
  run. Restart the clients that run `akyuu mcp` after the update: while an old
  and a new server run side by side, each one rebuilds the cache of the other.

### Added

- Summaries in levels on top of a log. `log REF --todo` lists the oldest
  stretches that need a summary, `summarise` records one in the log `REF.l1`
  (and summaries of summaries in `REF.l2`, and so on), and `unfold ID` prints
  the sources of a summary whole. The episodes stay. The MCP tools are `log`
  (with `todo`), `summarise` and `unfold`.
- `log REF --resolution` shows each older stretch as its highest summary, and
  every other episode whole. With `--budget`, older episodes with no summary
  are cut to their first line, then fewer recent ones are whole, until it
  fits; if it cannot fit, it fails and says what it needs.
- A new edge kind, `follows`, links an episode to the one before it in its
  log. `append` and `note` write it. Before, that link was the one
  `derived_from` edge of an episode, so an episode could not cite evidence.
  Now `append` and `note` take `derived_from` for evidence. akyuu still reads
  older logs, and their next episode follows them. akyuu 0.2.0.0 and older
  refuse a memory with this header.
- About-ref links: a memory can be about a ref, not one exact memory, with the
  header `about-ref: NAME`. The link names whatever memory the ref names when
  it is read, so it does not go stale when the ref moves. Use `about_refs` in
  the MCP tools `add`, `supersede`, `append` and `note`, and `--about-ref` on
  the command line. A ref must exist to be linked. `neighbours`, `search` and
  the web view resolve the links. akyuu 0.2.0.0 and older refuse a memory with
  this header.
- `check` reports `missing-ref`: a link to a ref that does not exist.
- `get` tells the id of the memory it read: the MCP tool `get` starts its
  result with a line `id: ID`, and `akyuu get --with-id` prints the same line.
  It is the value for `expected` in `supersede` and `amend`, so an agent needs
  no `ref_get` before an update. Without `--with-id`, `akyuu get` still prints
  the stored file exactly.
- A config file, `~/.config/akyuu/config.toml` (or `$AKYUU_CONFIG`), for every
  setting: the root, the refs of the policy and the manifest, the agent, and
  search by meaning. A variable of the environment wins over the file, and an
  option wins over both. An unknown key is reported with its line.
- Embedding profiles: `[embed.profiles.NAME]` keeps the command, the key, the
  prefixes, the minimum similarity and the arguments of one model together.
  `embed.profile` picks one, and `--embed-profile NAME` (or
  `$AKYUU_EMBED_PROFILE`) picks another for one command.
- `akyuu config` shows each setting in effect and where it came from. It needs
  no store.
- `embed` and `status` warn when the vectors of a key were made by another
  command, other arguments or other prefixes (a fingerprint in
  `embeddings.sqlite`).
- The home-manager module writes `config.toml`, has the options
  `embed.profiles`, `embed.profile` and `settings`, and no longer sets session
  variables or writes `embed.env`.
- Man pages: `akyuu(1)` for the commands, `akyuu-backup` and `akyuu-version`,
  and `akyuu(5)` for the files of a store. The package installs them, and
  completions for bash, zsh and fish. A check of the flake fails when a
  command or a flag of `akyuu --help` is missing from `akyuu(1)`.

### Fixes

- The MCP server refuses an argument that a tool does not have, with the
  arguments it has and a "did you mean" hint. Before, it ignored the argument,
  so a misspelt `expected` made a compare-and-set into a plain write.
- When the root is missing, the error says to run `akyuu init`.
- A config file that is there but cannot be read is an error, not no file.
  An argument of a profile may not name a variable that akyuu sets itself.

### Changes

- The `long-log` finding of `check` counts only the episodes that no summary
  covers, and points at `log --todo`, not at replacing the log.
- `check` knows which memories are episodes (a memory on a log chain), and
  does not report their links to old versions as stale: an episode records a
  past state, and an episode is never superseded.
- `check` no longer reports a `derived-from` edge to an old version as a stale
  link: that edge is evidence of one exact text. A stale `about` link names the
  ref that holds the current memory, so the fix is an about-ref link.
- akyuu puts the prefix of the model before the text. The commands
  `akyuu-embed-llama` and `akyuu-embed-openai` no longer add it, so a command
  of your own that adds the prefix itself must stop, or the text gets it twice.
- `status` names the profile and the key, and the config file.
- The README (Trust and safety) and the policy that `akyuu init` writes warn
  that a memory can carry a prompt injection to every later session.
- The web view has a new look, "Akyuu Manuscript": a page of a chronicle
  in indigo ink. It has a paper theme (light) and an indigo theme (dark), one
  accent for what is current, and status colours for problems (vermilion),
  good results (pine) and search hits (gold). Text is in Shippori Mincho B1,
  and labels, ids and dates are in Spline Sans Mono. Every tab changes.
- The web view contains its fonts (Latin subsets, as data: URIs). It still
  loads nothing from the network. The Content-Security-Policy now allows
  `font-src data:`. A page and an `akyuu viz` export are about 134 KB bigger.
  The fonts are under the SIL Open Font License 1.1 (see "Licence" in the
  README, and `web/fonts/`).
- Graph nodes show their kind as a strip at the left edge. The colours follow
  the theme, also when it changes after the page loads. Labels are cut to fit
  by their measured width.
- The web view works in small windows and on phones (below 720 px), and in
  forced colours (Windows high contrast).

## 0.2.0.0 (2026-10-13)

The store format does not change (`docs/format.md`). The table of vectors for
search by meaning changes, and a hook for Claude Code needs a new command: see
"Upgrading".

### Highlights

- A Wiki tab, the first tab of the web view. Each ref is a page, and the body
  of its memory is rendered as Markdown (built as DOM nodes, never as HTML).
  Ref names and ids in the text are links. A page shows its links, backlinks,
  history and, for a log, its episodes. The first page is the first ref of the
  tier `always` of the manifest (`docs/wiki-view.md`, `GET /api/pages`).
- `context --page N` (and `--budget`) splits the context into pages that fit the
  10,000-character limit of a Claude Code hook. The MCP tool `context` takes
  `budget` and `page` too (`docs/hooks.md`).
- `akyuu init` starts a store: the root, a short policy for agents
  (`policy/memory`) and a manifest (`policy/tiers`). Existing refs are kept.
- `akyuu status` shows the counts, the manifest, the policy, search by meaning
  and versioning in a few lines.

### Changes

- Search by meaning embeds a long memory in chunks (at most 8) and ranks it by
  its best chunk. `akyuu embed --prune` removes the vectors of other models and
  of deleted memories, and the home-manager module runs it daily. The MCP
  search takes `mode` (`fused`, `text` or `meaning`), and the web view searches
  by meaning too.
- `context` on a store without a manifest gives a hint, not an error.
- `add --ref` (and `ref` for the MCP tool `add`) makes a new ref in the same
  call.
- `log --since 7d` (and `since` for the MCP tool `log`) shows the episodes of
  the last length of time.
- The MCP server takes the name of the client (`clientInfo.name`, for example
  `claude-code`) as the default agent of `note`, when `AKYUU_AGENT` is not set.
- `akyuu --version`, and the MCP server reports the version of the package.
- `nix flake check` checks the formatting (ormolu). CI runs on Linux and macOS.

### Fixes

- A file that is not a valid memory (for example one edited by hand) no longer
  stops every search: the cache skips it, and `verify` reports it.
- The backup copies the refs before the objects, so a ref in a snapshot always
  has its object.
- The idle stop of `akyuu-embed-llama` works (it used a BSD form of `stat`), and
  two callers can no longer start two servers.
- A timeout of the embedding command stops its children too. An error of the
  vector table falls back to a text search. The settings file accepts
  `export`, quotes and CRLF.
- An append retries up to 20 times when other agents append at the same time.

### Upgrading

- Run `akyuu embed` once if you use search by meaning: the vectors are now in a
  table of chunks. The old table stays until `akyuu embed --prune`, so an older
  akyuu on the same store keeps working.
- If a Claude Code SessionStart hook runs `akyuu context`, use three hooks with
  `akyuu context --page 1`, `--page 2` and `--page 3` (`docs/hooks.md`).

## 0.1.0.0 (2026-10-13)

The first release. It is for people who use Nix, a Mac or Linux, and Claude
Code, Claude Desktop or another MCP client. Before 1.0, the commands and the
tools of the MCP server can change. The store format is described in
`docs/format.md`.

### The store

- Content-addressed memories (SHA-256) in plain text, a graph of edges
  (`supersedes`, `about`, `derived-from`, `refines`), refs with generations,
  pins, and a garbage collector (grace period, trash, tombstones).
- A disposable SQLite cache with a full-text index (porter stems).
- `akyuu-backup` and `akyuu-version` (a git repository of the memories, with
  an optional push to a remote).

### Using it

- A command line, an MCP server (stdio) and a read-only web view with a graph.
- Search forgives typing mistakes, ranks held and new memories higher, and
  can search by meaning with an embedding command you choose
  (`docs/embeddings.md`).
- `context` (tiers and places in a manifest memory), `note`, `amend` and
  short ids for agents (`docs/hooks.md`).
- Episodic logs (`append`, `log`; `docs/episodes.md`).
- `check` finds stale links, forks, duplicates, memories that nothing
  keeps, hubs and long logs. `compare` and `review` support the judgement of
  an agent (`docs/check.md`, `docs/judgement.md`).
- A home-manager module for the binary, the daily jobs (launchd agents on
  macOS, systemd user timers on Linux), the embedding model and the settings.

### Known limits

- One user, one machine. There is no access control: a client of the MCP
  server can change every ref. The web view is read-only and loopback only.
- The embedding command is a shell command that you set. Treat the file
  `~/.config/akyuu/embed.env` like a script.
- A memory that you forget stays in the git history, if you use
  `akyuu-version`.
- The Linux timers are checked by evaluation only (`nix flake check`): the
  author runs macOS. Reports from Linux are welcome.
