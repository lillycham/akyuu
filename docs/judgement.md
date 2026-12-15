# Consolidation and judgement

*Implemented 2026-10-11 (steps 0–4 below; scheduled automation in step 5 is not yet built).*

`akyuu check` (see [check.md](check.md)) deterministically finds structural issues and potential duplicates. This document describes the second half of consolidation: deciding what to do with those findings.

## What needs an LLM

| Finding | Needs a model? | Resolution |
|---|---|---|
| `StaleLink` | No | Retarget the edge to the head returned by `resolve` (done manually). |
| `DuplicateBody` | No | Keep the referenced (or newest) memory and let GC collect the rest. |
| `Unreferenced` | Rarely | Assign a ref, pin it, or let GC collect it. |
| `Fork`, `NearDuplicate` | Yes | Decide whether the pair is a duplicate, replacement, merge candidate, or two distinct facts. |
| `Hub` | No | Informational only. |

An agent only weighs in on forks and near-duplicates, and only on the specific pairs `check` hands it.

## Design principles

- **No model inside Akyuu:** Akyuu never calls an LLM, hardcodes a model name, or stores API keys. Which agent runs consolidation is a deployment choice.
- **Portable procedure:** The consolidation instructions live inside the store itself under a configurable ref (e.g. `policy/consolidation`, set via `--policy-ref` or `AKYUU_POLICY_REF`) rather than hardcoded in code. Any agent connected to the store can follow them, and harness-specific skills simply point to that ref.
- **Mechanical guardrails:** `akyuu compare A B` extracts sentences unique to A and sentences unique to B. A `duplicate` verdict ("drop B, keep A") is rejected if B contains any sentence absent from A—forcing the verdict to be `merge`, `supersedes`, or `distinct` instead. Even a weak model can't silently drop a fact through this path.
- **Non-destructive:** Superseded memories remain in ref generation history (5 generations by default) and then in `trash/` (7 days by default).
- **Bounded and previewable:** A run caps the number of supersedes it can perform, and dry runs write only the report.
- **Explicit uncertainty:** `unclear` is always a valid verdict, leaving ambiguous pairs for a human to settle.

## Verdicts

For a pair or group of memories:

- `duplicate keep=A drop=B`: valid only when B has no sentence missing from A.
- `supersedes new=A old=B`: A replaces B (superseding B's ref if it has one).
- `merge`: write a new memory `derived_from` both A and B, superseding both.
- `distinct`: both memories are true and genuinely different; record the pair in `reviewed/` so `check` stops flagging them.
- `unclear`: skip and leave for human review.

For a fork, either choose a winning head (superseding the loser) or merge both heads.

## Model sizing

A small model is generally sufficient to inspect a narrow diff and classify it with a short justification. Writing a clean merged memory or resolving a fork where both heads carry unique information is better left to a larger model or a person. This guidance lives in the consolidation procedure rather than in code. Before trusting a model on a real store, test it against fixtures: after the `compare` guard, the false-`duplicate` rate should be zero and `unclear` should be uncommon.

The original fixtures come from real incidents on 2026-10-11: two `ultrakill` memories differing by one sentence, two `values` memories with a reworded closing line, stale links pointing to an old profile, and an unreferenced copy of the `akyuu` project memory.

## Consolidation reports

Each run writes a single summary memory to a dedicated ref (such as `policy/consolidation-log`), superseding the previous report. It records every pair inspected, its verdict, the reasoning, and any actions taken—giving you one document to review instead of chasing individual memories.

## Implementation status

0. [x] Configurable policy ref on the MCP server with a neutral default.
1. [x] `akyuu compare A B` (CLI and MCP tool) with the drop guard.
2. [x] `akyuu review A B --agent NAME [--note TEXT]`, `unreview`, `reviews`, and the `review` MCP tool, stored under `reviewed/` (similar to `pins/`). `check` skips reviewed pairs; because filenames are content hashes, a review automatically expires if either memory changes, and GC cleans up entries for deleted IDs.
3. [x] Procedure memory (`policy/consolidation`) and a thin `consolidate-memory` skill pointing to it. The first dry run against a store copy matched manual verdicts.
4. [x] First live run executed manually by an agent (no changes required; report written to `policy/consolidation-log`).
5. [ ] Optional future work: a weekly timer to run consolidation automatically.

## Key decisions

- Distinct ("both true") pairs are tracked as files in `reviewed/`, not as a new edge type in `Graph`.
- Automated consolidation may apply `duplicate` and `distinct` verdicts directly, but only *proposes* `merge` operations and fork resolutions.
- Retargeting stale links remains a manual step and is excluded from unattended runs.
