# Roadmap

Open work, roughly in priority order. For the history behind past design decisions, see [docs/development-log.md](docs/development-log.md).

## Next

- **Multi-machine sync.** The experimental replica store already supports local CLI, MCP, context, search, and read-only web views for checkpoint topics, along with DAG logs, summary levels, bounded log pagination, exact source reads, local archival/GC protecting pending exports, and causal events for pins and reviews. Manual Git exchange, fresh replica joins, and explicit legacy snapshot migration are also prototyped. Remaining work covers full consumer integration, performance acceptance, and coordinated live cutover (see [the implementation plan](docs/plans/sync-v1.md)).
  - A two-machine SSH test passed, though synthetic benchmarks exposed long mutation-lock windows and slow archive copies ([2026-11-03 benchmark](bench/results/2026-11-03.md)).
  - Moving archive preparation outside the writer lock unblocked concurrent writers during preparation, though larger writes remained slow ([2026-11-07 follow-up](bench/results/2026-11-07.md)).
  - Reusing verified payloads and cutting redundant work on unchanged syncs reduced write and sync costs, though independent writers could still hit contention at 5,000 entries ([before/after measurements](bench/results/2026-11-07-performance.md)).
  - Preflight inventory validation with bounded checkpoint retries improved write acceptance at 5,000 entries at the cost of higher contended latency ([writer preflight](bench/results/2026-11-08-writer-preflight.md)); reusing parsed values ([validation reuse](bench/results/2026-11-08-validation-reuse.md)) and size-aware bounded reads ([sized reads](bench/results/2026-11-08-sized-reads.md)) brought latency and allocation churn down further, leaving whole-inventory reads and decoding as the main remaining bottleneck.
- **Broaden the `topic` tool-set evaluation.** Sonnet and Haiku runs are recorded in [docs/plans/mcp-eval-results.md](docs/plans/mcp-eval-results.md), while `ordinary` remains the default. We need held-out tasks (not used when designing `topic`) before considering a default switch.
- **Evaluate related-topic suggestions.** Exact-topic recall can surface related topics; we need to measure agent discovery with the feature toggled on and off using a new scenario ID (S8 already tests graph history). Current synthetic measurements only go up to 500 topics and don't reflect large stores or real embeddings.
- **Real-world Linux `systemd` testing.** The home-manager module evaluates cleanly and the package builds on Linux, but the `systemd` user timers haven't yet been exercised on a live Linux machine.

## Later

- **Non-Nix installation.** Nothing in Akyuu's code depends on Nix—only the packaging does. The path to making it broadly installable:
  - Add a `cabal.project` with a pinned `index-state` and a CI job building and testing with GHCup.
  - Publish release binaries from CI for macOS (`arm64`, `x86_64`) and Linux (static musl or glibc), followed potentially by Hackage and a Homebrew tap.
  - Move helper scripts from `nix/` to `scripts/`, document their runtime dependencies (`rsync`, `git`, `curl`, `jq`, `llama.cpp`), and ship example `launchd` and `systemd` unit files in `contrib/`.
  - Document non-Nix installation in [docs/install.md](docs/install.md) and [docs/agent-install.md](docs/agent-install.md).
  - Native Windows support would require replacing `unix` calls (`fsync`, process group signals, `touchFile`); not planned unless requested (WSL works).
- **Assisted supersession.** Building on `check` and consolidation, a pass that drafts proposed `supersede` operations for human approval.
- **Stale link retargeting.** Intentionally manual for now.
- **Search:** Re-evaluate EmbeddingGemma 2 once `nixpkgs` ships `llama.cpp` b11452 or newer (see [docs/embeddings.md](docs/embeddings.md)).
- **Trimming MCP tool descriptions.** `tools/list` currently weighs ~13 KB for `ordinary` (~8 KB for `topic`), which clients pay in context tokens on every session.
- **Wiki view:** Support Markdown tables and embedded images.
- **Code cleanup:**
  - Unify `Store.orNotFound` and `Refs.orNoSuchRef` behind a shared helper (see [docs/development-log.md](docs/development-log.md)).
  - Replace positional fields on multi-argument `ToolCall` constructors in `Akyuu.MCP` (e.g. `CallContext`, `CallReview`) with records or dedicated argument types so the compiler catches swapped arguments.
  - Split the ~2,600 lines of inline JavaScript in `web/index.html` into `web/*.js` files and concatenate them at build time (similar to `web/fonts.css` in `Page.hs`) while keeping the output a single self-contained page.

## Not planned

- Built-in access control or encryption. Akyuu is single-user software; protect the store directory and any Git remote at the OS/transport layer.
- Bundling or running LLM/embedding models directly. Akyuu only invokes the command you configure.
