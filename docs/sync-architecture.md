# Replica sync architecture

*Experimental prototype (`akyuu replica` and `akyuu mcp --tool-set replicated`). This document describes the current design rather than a production migration path or background sync daemon. The wire and repository formats are still experimental, and all participating replicas must run compatible versions.*

## System overview

```mermaid
flowchart LR
  subgraph Replica[One local replica]
    Client[CLI or replicated MCP]
    Run[Sync.Run coordinator]
    Repo[Sync.Repository]
    State[Sync.State and event validation]
    Files[(Local repository)]
    Client -->|local read or write| Repo
    Client -->|sync, join, status| Run
    Run --> Repo
    Repo --> State
    Repo <--> Files
    Files --- Current[CURRENT checkpoint pointer]
    Files --- Pool[Immutable objects and events]
    Files --- Archive[Durable archive and outbox]
  end

  subgraph Remote[Git transport]
    Git[Sync.Git: bounded fetch, verify, push]
    Bare[(Bare Git repository)]
    Git <--> Bare
  end
  Run <--> Git

  subgraph Meaning[Replicated meaning]
    Events[Causal events]
    Payloads[Content-addressed memory payloads]
    Heads[Per-resource causal heads]
    Events --> Heads
    Payloads --> Events
  end
  State --> Meaning
```

Each local repository is authoritative for that replica's accepted state, while Git acts as a transport for immutable event and memory objects. Fetched bundles are validated before import, and sync merges remote events with local history rather than picking winners by wall-clock timestamp. Concurrent heads remain visible until explicitly resolved.

## Data and causal model

Every event carries a store ID, replica ID, nonce, parent event IDs, an action, and a timestamp, with its ID computed by hashing its canonical bytes. Events never inline memory bodies; instead, actions reference content-addressed memory IDs, and the repository verifies that all required payloads exist before accepting a checkpoint.

The event DAG records mutations to topics, logs, pins, reviews, and replica registrations. A resource's *heads* are the accepted events for that resource that no later accepted event consumes:

- **Topics:** concurrent edits retain all heads as visible conflicts.
- **Logs:** reads traverse all predecessor branches.
- **Pins and reviews:** concurrent updates remain visible rather than overwriting each other.

Timestamps are informational only—they never order or discard concurrent events.

Local writes require an opaque resource version token encoding the store identity and the current event heads. Before publishing, a write verifies that both the token and the full parent set still match; if another local writer modified the resource in the meantime, the stale token is rejected so the caller can re-read and retry. Remote imports, by contrast, can merge unseen concurrent events without a local version token.

## Checkpoints and durable publication

The `CURRENT` file points to a single immutable checkpoint manifest recording accepted event and payload inventories, pending export obligations, and object residency. Readers capture one checkpoint and only read objects named by it—they never infer state by scanning directories.

A local transaction validates its inputs, writes any missing immutable objects and events, writes the new manifest, and atomically replaces `CURRENT` last, with file and directory fsyncs enforcing that order. A crash before `CURRENT` is replaced leaves the prior checkpoint intact; a failure after replacement can leave the caller uncertain of the outcome, so callers should inspect current state before retrying.

Unexported events and payloads form a durable outbox. Before pushing, archive preparation copies accepted data into durable archive paths and publishes archive manifests, and a publication receipt lets the local repository mark those exports as acknowledged. Garbage collection retains every causal branch, pending export, pin, and retaining memory edge; inactive local copies are archived before eviction so they can be restored later if needed.

## Sync and join flows

`Sync.Run` coordinates Git transport with the local repository. During a sync, it fetches the configured remote tip, reads the bundle under strict output and storage limits, and verifies the Git tree, object hashes, canonical event encodings, causal closure, and payload links. Verified remote events are merged against the latest local checkpoint, staying marked as pending export until remote publication succeeds.

Before pushing, `Sync.Run` prepares the immutable archive for export, pushes the resulting Git commit, and records the verified receipt. If the push response is lost over the network, the next sync inspects the remote tip and accepted inventories before deciding whether to retry or acknowledge publication. A force-pushed or rewritten remote tip is treated as an explicit error. Sync is currently manual (invoked by command) with no background loop.

Joining an existing store downloads and verifies the remote bundle, initialises a fresh local repository, imports the full state, and registers the new replica (resumable if interrupted). Migrating from a v1 store is a separate explicit snapshot-copy step and does not cut over a live store.

```mermaid
sequenceDiagram
  participant C as CLI or MCP client
  participant R as Sync.Run
  participant L as Local repository
  participant G as Git remote
  C->>R: sync
  R->>G: fetch configured tip
  G-->>R: commit and archive bundle
  R->>R: bound, parse and verify bundle
  R->>L: merge verified events and payloads
  L-->>R: accepted checkpoint with pending export
  R->>L: prepare durable archive
  R->>G: push merged archive commit
  G-->>R: publication receipt
  R->>L: acknowledge published inventory
  R-->>C: checkpoint and sync result
```

## Locking and validation

The repository uses a short-lived mutation lock to serialise checkpoint publication. Writers load a snapshot before acquiring the lock, then verify under the lock that `IDENTITY` and `CURRENT` haven't changed—reloading up to three times on contention. Resource and policy versions are likewise checked under the lock before publishing.

Loading a snapshot reads the manifest and accepted events, verifying their hashes, canonical bytes, and causal graph structure. Accepted events are also cached in `events.pack`, where records are only trusted if their hash appears in the manifest. Payloads are verified on ingest and on read, while `replica verify` and `replica gc` audit every event file, payload, and reference across the full inventory.

File reads use the open file's size only as an initial allocation hint, reading in chunks until EOF or the configured byte cap—so a growing file cannot bypass the cap, a truncated file stops cleanly at EOF, and hash/canonical checks always run on the actual bytes read.

## Current scope and caveats

The prototype has extensive automated coverage across unit tests, crash boundaries, CLI, MCP, HTTP, sync, join, GC, and migration. However, it has **not** yet been validated for live-store compatibility, coordinated migrations, HTTPS authentication, packet-loss recovery, or Linux performance. It remains an opt-in experimental store alongside the v1 format.

For exact format rules and test history, see [Sync v1 implementation status](plans/sync-v1.md) and the benchmark logs in [`bench/results/`](../bench/results/).
