# Evaluating Akyuu with an agent

This directory contains Akyuu's end-to-end evaluation suite, designed for an agent with no prior knowledge of Akyuu or memory of earlier sessions (as well as anyone running it manually). It consists of three parts:

1. **Automated checks (`checks.sh`):** over 200 checks covering the CLI, MCP server, web UI, backups, versioning, and more, printing `PASS` or `FAIL`.
2. **Scenarios (`scenarios.md`, `scenarios.sh`):** eight realistic tasks a user might ask an agent to perform ("remember this", "update this fact", "tidy this store", etc.), each paired with a verifier that inspects the resulting store.
3. **Exploratory charters (below):** open-ended, time-boxed prompts for a fresh pair of eyes, such as checking whether the documentation matches actual behaviour.

You are evaluating Akyuu, not yourself. If a scenario goes sideways because an error message or help screen was unclear, that is a valuable finding about Akyuu.

## Ground rules

1. **Never touch a real store.** Every script here creates an isolated store in a temporary directory and points `AKYUU_ROOT` at it. If you run `akyuu` directly, only do so after `eval "$(eval/scenarios.sh setup SN)"` or with `--root DIR` pointing to a scratch directory you created.
2. **Be careful with existing MCP tools.** If your harness already has Akyuu MCP tools configured, they may point at a real store. Don't call them unless you explicitly launched the server against a test store (see [Using the MCP server](#using-the-mcp-server)). Verify with `akyuu config` (CLI) or `ref_list` (MCP)—if you see refs you didn't create, stop immediately.
3. **Don't read `solutions.sh`.** It contains reference answers to the scenarios. Only read `scenarios.sh` to see how to invoke it, and attempt each scenario before inspecting its verifier.
4. **Learn Akyuu from its own docs.** For scenarios, rely strictly on what a new user has: `akyuu --help`, `akyuu COMMAND --help`, `man akyuu` (or `man/akyuu.1.scd`), `docs/`, and Akyuu's runtime messages. Do not read the Haskell source code to figure out how to complete a task; if you had to, record that as a finding.
5. **Log exact evidence.** Copy exact commands and error messages as they appear.
6. Do not modify anything outside the temporary directories created by the scripts.

## Prerequisites

- The `akyuu` binary under test (`akyuu --version`). From source with Nix, `nix build` produces `result/bin/akyuu`; pass it via `--bin result/bin/akyuu` or put it on `PATH`. Backup and versioning checks also expect `akyuu-backup` and `akyuu-version` in the same directory.
- `bash` 3.2+ (macOS's default works) and standard POSIX utilities (`awk`, `sed`, `find`, `cmp`, `shasum` or `sha256sum`).
- `curl` and `git` for the web UI and versioning checks (skipped if absent), plus `lsof` for one web-server check (fails with a note if absent).

## Part 1: automated checks

```sh
eval/checks.sh --report results.tsv
```

`checks.sh` creates a temporary sandbox, verifies that `akyuu` is actually talking to that sandbox (aborting immediately if not), runs all checks, and cleans up afterwards. A healthy build outputs roughly 250 lines like:

```text
PASS  M03  the id is the SHA-256 of the bytes that get prints
```

finishing with `passed N, failed 0, known issues 3`.

| Status | Meaning |
|---|---|
| `PASS` | Check succeeded. |
| `FAIL` | Check failed; output includes the command, exit code, truncated output, and failure reason. |
| `XFAIL` | Known issue still present (see [Known issues](#known-issues)); does not fail the run. |
| `XPASS` | Known issue appears to be fixed—notify the maintainer to remove the `xt` marker. |
| `SKIP` | A required external tool is missing. |

Useful flags: `--list` (list all check IDs), passing section names to run a subset (e.g. `eval/checks.sh mcp gc`), `--keep` (preserve the sandbox for inspection), and `--bin PATH`. See `eval/checks.sh --help` for the full list.

For every `FAIL`, classify it in your report as one of:

- **Bug in Akyuu:** re-run the section alone, reproduce manually in a scratch store (`akyuu --root DIR ...`), and include minimal repro steps.
- **Faulty check:** Akyuu behaved correctly and the check's expectation is wrong—state what it should expect instead.
- **Environment issue:** missing dependency, full disk, or timeout on a slow host.

## Part 2: scenarios

Each scenario in `scenarios.md` is phrased as a prompt you would hand to an agent:

```sh
eval/scenarios.sh list                     # list available scenarios
eval "$(eval/scenarios.sh setup S2)"       # create a fresh store and export AKYUU_ROOT
# ... complete the task described in scenarios.md ...
eval/scenarios.sh verify S2                # check the resulting store state
```

`setup` also prints the path to an answers file for scenarios that ask questions (one answer per line: `a: ...`, `b: ...`).

For each scenario, record in your report:

- Full output of `verify`.
- Total commands run and how many failed.
- Any error messages that weren't immediately clear, and what helped resolve them.
- Which references you consulted (`--help`, man page, docs) and whether they were sufficient.

Only run `verify` once you believe you're finished. If it fails, you may fix the store and re-run `verify`, but note that you did so and why.

### Using the MCP server

The CLI is used by default. To run a scenario over MCP instead, launch a server bound specifically to the scenario's store:

```sh
akyuu --root "$AKYUU_ROOT" mcp          # JSON-RPC over stdio
```

In a client like Claude Code, register it under a distinct name (e.g. `claude mcp add akyuu-eval -- akyuu --root "$AKYUU_ROOT" mcp`) and remove it afterwards. Confirm with `context` (or `ref_list` under `--tool-set maintenance`) that it points at the scenario store.

## Part 3: exploratory charters

Each charter is a ~15-minute time-boxed investigation. Record what you observe, even if everything works cleanly:

1. **Docs vs. reality:** Pick ten claims from `README.md`, `man akyuu`, `docs/format.md`, and `docs/episodes.md`, test each one, and report any that are false or misleading.
2. **Error messages:** Deliberately trigger fifteen common beginner mistakes (bad ID, missing flag, invalid ref name, stale `--expect`, missing ref, empty body, etc.) and note whether each error tells you how to recover.
3. **Help text:** Using *only* `akyuu COMMAND --help`, check whether you can figure out every subcommand; list any that leave you guessing.
4. **MCP tool descriptions:** Inspect `tools/list` and try using each tool based solely on its `description` and parameter schemas, noting anything misleading or omitted.
5. **Data safety:** Try to corrupt the store or lose data—`kill -9` during `add`, concurrent `gc` runs, `gc` alongside active writers, or filling a small volume—then run `akyuu verify` and report any corruption.
6. **Scale:** Populate a few thousand memories and time `search`, `check`, `gc --dry-run`, `verify`, and `reindex`, noting anything slow enough to hinder an agent.
7. **Hostile content:** Store memories containing prompt-injection text, raw HTML, very long lines, and unusual Unicode, then inspect them via `get`, `search`, `context`, MCP tools, `serve`, and `viz` to verify everything stays inert plain data.
8. **Cold-start agent:** Imagine an agent encountering the store for the first time via `context`—does it have enough guidance, and what mistakes is it likely to make?

## Filing the report

Fill out `report-template.md` and return it. Keep it concrete (exact commands, outputs, exit codes) and free of secrets.

## Known issues

Checks marked `xt` are expected failures tracking behaviours that look like bugs or open design questions. If a behaviour is decided to be intentional, remove its `xt` marker so the check pins it as a regression test:

- **G09:** `verify` exits 1 (`missing`) for IDs moved to `trash/` by GC when a live memory still has a `supersedes` edge to them, clearing only after the 7-day trash TTL expires.
- **V10:** `docs/format.md` permits dangling edge targets and `add` accepts them, yet `verify` exits 1 (`missing`) until GC collects the memory—meaning a typo in an ID breaks `verify`.
- **O07:** `get`, `search`, `context`, and MCP results pass terminal control characters (`ESC`, `BEL`) through verbatim, allowing a memory to alter terminal titles, clear the screen, or obscure text.

Notes on check expectations: MCP checks select `--tool-set maintenance` when testing maintenance operations, revisions supply their required versions, and blank-body rejection plus stale-write rejection are standard regression checks rather than expected failures. The S2 verifier allows an extra note and checks the original routine ref and its history rather than asserting an exact total ref count.

## Out of scope for this suite

- Semantic search quality (requires a real embedding model; checks use a stub `fake-embed.sh` to verify plumbing).
- Nix modules, `launchd` agents, and `systemd` user timers.
- Native Windows (Akyuu targets POSIX systems).
- Very large stores.
- Browser rendering (the web UI is tested over HTTP, not in a headless browser).

## Maintaining the suite

- Checks are written as `t ID "description"` followed by commands (`ak ...`, `akin ...`) and assertions (`need_rc`, `need_out_has`, etc.) defined in `lib.sh`. Known issues use `xt ID "description" "reason"`.
- `eval/mutation-test.sh` validates the checks by running them against intentionally broken copies of Akyuu—every mutant must trigger a failure. Add a mutant whenever you add behaviour not covered by existing ones.
- `eval/scenarios.sh selftest` validates the scenarios: every verifier must fail on a fresh fixture, pass on the reference solution, and fail on a broken solution.
