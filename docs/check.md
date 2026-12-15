# `akyuu check`: deterministic store inspection

*Implemented: detectors 1–5 and 7–9 across the CLI, MCP server, and web UI. Detector 6 (`SameProject`) is not implemented. On a real ~80-memory store, the initial run surfaced two import orphans, a stale link, and an unreferenced copy of a project memory, with zero false positives at the 0.8 similarity threshold.*

## Purpose

`akyuu check` finds memories that need human or agent attention without involving an LLM. It forms the first half of the consolidation pipeline described in [development-log.md](development-log.md); the second half—deciding whether a finding is a duplicate, replacement, or distinct fact—is covered in [judgement.md](judgement.md).

In a single pass, `check` catches issues that otherwise require manual auditing, such as near-duplicate memories on the same topic without a `supersedes` edge or memories whose `about` edges still point at a superseded version.

Design constraints:

- **Exhaustive:** Every detector inspects the full store, rather than relying on what an agent happens to notice.
- **Deterministic:** Identical store state always yields the same findings in the same order.
- **Read-only:** `check` never writes to the store, cache, or lock files. It reads the graph the same way `GC.snapshot` does and does not call `Cache.sync`.
- **Fast:** A 3,000-memory store should check in roughly a second.
- **Report-only:** `check` never mutates anything. Fixes happen through ordinary `supersede`, `add`, or `pin` operations.

## Architecture

Detection lives in a pure module, `Akyuu.Check`, modelled after `Akyuu.GC.plan`:

```haskell
data Severity = Problem | Suggestion | Info   -- ordered, Problem first

data Finding = Finding
  { findingKind     :: FindingKind
  , findingSeverity :: Severity
  , findingIds      :: [Id]            -- sorted; the memories involved
  , findingWhy      :: Text            -- one-sentence explanation
  }

check :: CheckOptions -> Inputs -> [Finding]   -- pure, sorted, deduplicated

data Inputs = Inputs
  { inGraph  :: Graph
  , inBodies :: Map Id Text       -- body of each memory in the graph
  , inRoots  :: Roots             -- refs and pins (from GC.readRoots)
  , inNames  :: Map Id [Name]     -- current ref names pointing at each ID
  }
```

`Akyuu.Ops.checkStore :: Env -> CheckOptions -> IO (Either AkyuuError [Finding])` gathers these inputs—reading the graph via `GC.snapshot` and bodies from the SQLite cache with a store fallback for uncached objects—and runs `check`. The CLI, MCP server, and web UI all render the same `Finding` values. By default, roots retain the same number of ref generations as `akyuu gc`; `Akyuu.Ops.checkStoreWith` and `akyuu check --keep-generations N` override this so `check` and `gc` agree on liveness.

Keeping detection pure makes it straightforward to unit-test each detector on small synthetic graphs and property-test determinism and ordering.

## Detectors

Each detector has type `Inputs -> [Finding]`. `check` takes their union and sorts by severity, kind, and IDs.

| # | Kind | Severity | What it flags |
|---|------|----------|---------------|
| 1 | `StaleLink` | Problem | A live memory has an `about` or `refines` edge pointing to a superseded memory (or a dangling target with a known successor via `Query.resolve`). The finding names the current head and its ref so you can switch to `about-ref`. `derived_from` edges are excluded because they cite specific historical text, and episodes on a log chain are excluded because they record past state. |
| 2 | `Fork` | Problem | Two or more live heads supersede the same memory. |
| 3 | `DuplicateBody` | Suggestion | Two or more memories outside a single `supersedes` chain have identical normalised bodies. |
| 4 | `NearDuplicate` | Suggestion | Two heads outside a single `supersedes` chain share a high proportion of word shingles (see below). |
| 5 | `Unreferenced` | Suggestion | A head held by no ref, no pin, and no live retaining edge—eligible for GC once the grace period expires. |
| 6 | `SameProject` | Suggestion | *(Not built.)* Two heads under different refs whose first line mentions the same filesystem path (e.g. `~/devel/akyuu`). |
| 7 | `Hub` | Info | A memory with more than *N* incoming retaining edges (default 5), often a hint that a topic belongs in a tier. |
| 8 | `LongLog` | Info | A log ref with more than *N* unsummarised episodes (default 30) along its `follows` chain (or legacy `derived_from` chain). See `akyuu log --todo`. |
| 9 | `MissingRef` | Problem | A live memory has an `about-ref` link pointing to a ref that does not exist. |

### Detector details

1. **`StaleLink`** resolves the current successor via `Query.resolve`. If the target has forked, the finding lists every live successor.
2. **`Fork`** looks for nodes where `Graph.predecessors Supersedes x` resolves to two or more live heads, emitting one finding per forked ancestor.
3. **`DuplicateBody`** normalises text with simple rules only—trimming, collapsing whitespace, and lowercasing—then groups exact matches.
4. **`NearDuplicate`** hashes word 3-grams (shingles) to 64-bit values and computes Jaccard similarity (default threshold `0.8`). To avoid quadratic pairwise comparisons, it builds an inverted index from shingles to memories and ignores shingles appearing in more than 10% of the store. Bodies shorter than 5 words are skipped to avoid coincidental matches, and pairs within the same `supersedes` chain are ignored since revisions are expected to overlap.
5. **`Unreferenced`** only inspects heads; superseded memories are ordinary garbage already handled by GC.
6. **`SameProject`** (unimplemented) would extract the first path-like token (`~/` or `/`) on line one, kept behind an opt-in flag until proven useful.
7. **`Hub`** counts incoming `about`, `derived_from`, and `refines` edges from live memories to help inform tier layout.

Note that a single ref cannot point to two live hashes simultaneously—each ref holds one current head. In practice, conflicting versions show up either as a `Fork` in one lineage or as `DuplicateBody` / `NearDuplicate` across two different ref names, both of which `check` catches.

## Interfaces

### CLI

```sh
akyuu check [--kind KIND]... [--severity problem|suggestion|info]
            [--near-threshold 0.8] [--min-words 5] [--hub-degree 5]
            [--long-log 30] [--strict] [--json]
```

- **Text output:** One block per finding with severity, kind, full IDs (for easy copy-paste or agent use), and the explanation. Exits 0 even when findings are present; pass `--strict` to exit 1 when any `Problem` exists (useful in timers or hooks).
- **`--json`:** Emits the same findings as JSON for scripts and the web UI.

### MCP

Exposes a read-only `check` tool accepting the same options. Because it cannot mutate the store, it is safe for agents to invoke as the input to consolidation: call `check`, inspect the flagged IDs with `get`, and decide how to resolve them.

### Web UI

Served at `GET /api/check` and displayed in a "Check" tab alongside health information, with links from each ID to its memory view. Like other read endpoints, it does not trigger `Cache.sync`. The `viz` export also includes findings.

## Cache and performance

Bodies are read from the existing SQLite FTS table (falling back to disk if needed), and shingles are computed on the fly. For 3,000 memories averaging 1 KB each (~3 MB of text), computing shingles takes only a few tens of milliseconds. If profiling ever shows that becoming a bottleneck, shingle hashes can be cached in a derived table keyed by `Id` (schema version 3)—since memories are immutable, those rows would never need invalidation.

## Testing

- Unit tests for each detector on small hand-built graphs, including negative cases (a `supersedes` chain isn't a duplicate; short text isn't a near-duplicate; a referenced head isn't unreferenced).
- Property tests verifying that `check` is deterministic, sorted, and only references valid graph nodes or dangling targets.
- Integration tests against `seed --demo`, which includes a fork, superseded memory, pruned target, garbage, near-duplicate pair, and stale link.
- A CLI smoke test in `test/smoke-cli.sh` and a regression test reproducing the 2026-10-11 store issues in miniature.

## Notes and open questions

- **Threshold tuning:** `0.8` is a starting point; inspecting pairs between `0.5` and `0.9` on real stores will tell whether it needs adjusting.
- **Where to surface problems:** `gc` runs unattended on a timer where output is rarely read, so printing `check` warnings there isn't ideal. A dedicated scheduled `check --strict` job or manual review is a better fit.
- **Reviewed findings:** A human-approved pair of near-duplicates is now handled via `reviewed/` files (see [judgement.md](judgement.md)) rather than adding a new edge kind to `Graph`.
- **Normalisation:** Simple trimming and lowercasing keeps exact-duplicate behaviour predictable; stemming (as FTS does) would match more aggressively but be harder to explain.
