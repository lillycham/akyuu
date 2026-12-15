# Store format (version 1)

*Applies to Akyuu 0.1 through 0.5 (`follows` and `about-ref` were added in 0.3). There is no explicit version marker on disk; any store without one is version 1.*

This document describes Akyuu's on-disk layout for anyone who wants to inspect a store directly, build tooling around it, or migrate it manually. Everything in the source-of-truth layer is plain text.

## What is stable

| Component | Location | Stable? |
|---|---|---|
| Memories | `store/` | Yes. Both the file format and content-addressed IDs are fixed (see below). |
| Refs | `refs/` | Yes. Plain-text files with one ID per line, newest first. |
| Pins, reviews, tombstones | `pins/`, `reviewed/`, `tombstones/` | Yes. Small metadata files that Akyuu can also regenerate if needed. |
| Trash | `trash/` | Objects moved out by GC, using the same file format as `store/`. |
| Cache | `cache.sqlite` | No. Purely derived—safe to delete at any time and rebuild with `akyuu reindex`. |
| Vectors | `embeddings.sqlite` | No. Derived from the memories and the configured embedding model. |
| Locks | `*.lock`, `.lock` | No. Coordination files that hold no data. |

Since Akyuu is pre-1.0, breaking changes to the stable parts remain possible; if one happens, the CHANGELOG will document it along with migration steps. Newer versions of Akyuu can always read stores written by older versions. Older versions reject files containing headers they don't recognise rather than silently misparsing them.

## Memory files

Each memory is a single UTF-8 file at `store/<xx>/sha256-<64 hex digits>.md`, where `<xx>` is the first byte of the digest in hex. The filename is the memory's ID, and that ID is the SHA-256 hash of the file's exact bytes. Because the content determines the ID, memories are immutable—editing the text produces a new memory.

```text
kind: fact
created: 2026-10-05T12:00:00Z
agent: claude
supersedes: sha256-<64 hex digits>
about: sha256-<64 hex digits>
derived-from: sha256-<64 hex digits>
refines: sha256-<64 hex digits>
follows: sha256-<64 hex digits>
about-ref: me/notes

The body is free text. It may have many lines.
```

### Canonical format rules

- `kind`, `created`, and `agent` are mandatory, appear once each, and must come in that exact order. `kind` and `agent` are single-line, non-empty values with no leading or trailing whitespace.
- `created` is a UTC timestamp at whole-second precision (`YYYY-MM-DDTHH:MM:SSZ`).
- Edge headers are optional and may repeat, one ID per line. They must appear in the order `supersedes`, `about`, `derived-from`, `refines`, `follows`, with IDs sorted in ascending order within each header type. Duplicate edges are invalid.
- `about-ref` is optional and may repeat, one ref name per line. It comes after all edge headers, with ref names sorted in ascending order and no duplicates.
- Every header line consists of the header name, a colon, a single space, and the value.
- The body is everything after the first blank line, stored verbatim without trimming or normalisation. Line endings must be LF (`\n`). Readers accept an empty body for backwards compatibility with older stores, but write commands (`add`, `append`, `note`, `supersede`, `amend`, and `summarise`) reject bodies that contain only whitespace.
- This canonical representation is strict: Akyuu rejects files with out-of-order headers, duplicate edges, or unknown headers, since the ID must correspond to the exact hashed bytes.

## Edges

Edges point from a newer memory to an older one (or to an ID that isn't present in the store—dangling targets are permitted).

| Header | Meaning | Keeps target alive for GC? |
|---|---|---|
| `supersedes` | Replaces an older version of a memory. | No |
| `about` | States that this memory is about the target. | Yes |
| `derived-from` | Cites the target as source material or evidence. | Yes |
| `refines` | Adds detail or clarification to the target. | Yes |
| `follows` | Links an episode to the previous episode in a log. | Yes |

Logs created before `follows` was introduced linked episodes using a single `derived-from` edge. Akyuu still reads those chains, and subsequent appends continue them with `follows`. Versions 0.2.0.0 and earlier will reject memories containing a `follows` header.

Because an edge can only point to a memory that already existed when the new one was created, the graph is guaranteed to be acyclic.

## Links to refs

`about-ref: NAME` associates a memory with whatever memory the ref `NAME` currently points to, rather than pinning it to one specific immutable version. Use `about-ref` for evolving topics like a project, `about` with an ID when you mean a specific text, and `derived-from` for evidence.

Unlike edges, ref links aren't part of the static graph—they are resolved on read (`neighbours`, `search`, and the web UI), so they don't go stale when a ref moves. GC does not trace through `about-ref` links, as the target ref already keeps its own memory alive. A link to a non-existent ref is flagged as a `missing-ref` finding by `check`, and `add`, `supersede`, `append`, and `note` refuse to create one.

Versions 0.2.0.0 and earlier don't recognise `about-ref` and will reject memories that use it.

## Refs

Each ref is a text file at `refs/<name>` containing one memory ID per line. The first line is the current memory; the remaining lines are previous generations, newest first, up to the number retained by GC (`--keep-generations`).

Ref names consist of segments made of `a-z`, `0-9`, `-`, `_`, and `.`, separated by `/`. Because segments correspond to directories on disk, one ref name cannot be a path prefix of another. Updates are atomic: a writer acquires `store.lock`, then `refs/.lock`, verifies the expected current value, and atomically replaces the file.

## Concurrent writes

Object writes, ref updates, pin changes, and GC all coordinate through an exclusive `store.lock`. GC holds this lock from its initial snapshot through the sweep and cache sync. Target validation for refs and pins also runs under this lock. If the lock remains contended for roughly one second, the waiting writer or GC job reports a contention error.

Ref updates acquire `refs/.lock` after `store.lock`, followed by any cache or SQLite locks. External embedding commands run only after publication releases the mutation lock.

Make sure all writers and GC jobs are upgraded together: older binaries don't participate in this locking protocol, even though the underlying memory files, IDs, and refs remain format-compatible.

The lock prevents concurrent validation and publication races, but it does not turn multi-file updates into a crash-atomic transaction. A crash or I/O failure after writing the memory object can leave an unreferenced, searchable object in `store/` (whose edges may still participate in version resolution), since the ref is always updated last.

## Other files

- `pins/sha256-<...>`: an empty marker file whose filename is a pinned memory ID.
- `tombstones/sha256-<...>`: a single line (`pruned: <time>`) written by GC when it permanently deletes an object, allowing lookups to report that the memory was pruned and point to a newer version.
- `reviewed/<id>_<id>`: a small text file recording a pair of memories a human has judged to be distinct (ordered with the lower ID first).
- `trash/sha256-<...>.md`: a swept memory moved out of `store/` by GC, deleted permanently after the trash TTL expires (7 days by default).
- `disabled`: a marker file that disables memory reads and writes for `context` and MCP tool calls (`akyuu disable` / `akyuu enable`).

## Moving or copying a store

Copy `refs` and `pins` first, followed by `store`, `reviewed`, and `tombstones`. Because writers always create the memory file before updating a ref, copying in this order ensures every ref in the copy resolves to a memory that is also present (`akyuu-backup` follows the same ordering). Afterwards, run `akyuu reindex` and `akyuu verify` on the destination.
