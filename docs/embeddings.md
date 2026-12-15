# Semantic search and embeddings

*Available since 2026-10-11, with config-file profiles added on 2026-10-14. Semantic search is disabled until you configure an embedding profile; without one, Akyuu behaves identically to text-only mode.*

Full-text search matches the literal words in a query, so searching for "my computer is running out of room" won't find a memory that says "the laptop is short of disk". An embedding model maps text to vectors where similar meanings sit close together. Akyuu stores a vector for each memory and merges the nearest vector matches with full-text hits during search.

## The embedding contract

Akyuu doesn't bundle or prescribe a specific model. Instead, it delegates embedding generation to an external command, so you can plug in LM Studio, Ollama, llama.cpp, MLX, or a custom script. The command and its associated model settings are grouped into a *profile* in `~/.config/akyuu/config.toml` (see `CONFIGURATION` in `man akyuu`):

```toml
[embed]
profile = "nomic"

[embed.profiles.nomic]
command = "akyuu-embed-llama"
key = "llama:nomic-v1.5-q8_0"
query-prefix = "search_query: "
document-prefix = "search_document: "
min = 0.55
timeout = 60
args = { gguf = "/models/nomic-embed-text-v1.5.Q8_0.gguf" }
```

| Key | Meaning |
|---|---|
| `command` | Shell command run via `sh -c`. Reads input text on stdin and prints a JSON vector on stdout. |
| `key` | Identifier for the vector space. Change this whenever the model, **runtime, or quantisation** changes—vectors with different keys are never compared. |
| `query-prefix`, `document-prefix` | Optional prefixes prepended to queries and memories for models that expect them. |
| `min` | Minimum cosine similarity required for a match (default: none). Model-dependent; see the evaluation notes below. |
| `timeout` | Per-call timeout in seconds (default: `10`). |
| `max-chars` | Maximum characters sent in a single call (default: `4000`). |
| `args` | Extra arguments passed to the command as environment variables (e.g. `gguf` becomes `AKYUU_EMBED_GGUF`). Akyuu passes them through without interpreting them. |

Akyuu also sets `AKYUU_EMBED_ROLE` to either `query` or `document` for each invocation.

The command may return any of these JSON shapes: a bare array of numbers, `{"embedding": [...]}`, `{"embeddings": [[...]]}`, or the OpenAI response format `{"data": [{"embedding": [...]}]}`.

The Nix flake ships two helper commands: `akyuu-embed-llama`, which manages a local `llama.cpp` server directly (taking `gguf`, `idle`, and `llama-port`), and `akyuu-embed-openai`, which talks to any OpenAI-compatible embeddings endpoint (taking `url` and `api-model`).

`akyuu-embed-llama` will only reuse an already-running server if its live `/props.model_path` matches the canonical absolute path of `gguf`—a healthy health-check alone isn't enough. If the port is occupied by a different or unverifiable model, the helper refuses to send text; stop that server or pick a different `llama-port`. Note that this checks the reported path rather than the file contents or trustworthiness of an external server, so don't swap a model file in place while its server is running—use a distinct path and vector `key` for a different model.

Keeping all settings for a model inside one profile lets you switch models by changing a single `profile` line, or test another model for one command with `akyuu --embed-profile NAME`. `embeddings.sqlite` stores a fingerprint of the profile (command, args, and prefixes) that produced each key's vectors. If the fingerprint changes without a matching `key` change, `embed` and `status` warn you so vectors from two different models don't get mixed.

The older environment-variable configuration (`AKYUU_EMBED_COMMAND` and other `AKYUU_EMBED_*` variables in the environment or `~/.config/akyuu/embed.env`) still works and synthesises a profile named `environment`. You can also override `AKYUU_EMBED_MIN`, `AKYUU_EMBED_TIMEOUT`, and `AKYUU_EMBED_MAX_CHARS` for a single command.

## How it works

- Vectors live in `embeddings.sqlite` alongside `cache.sqlite` in the store root. They are kept separate from the cache because the cache is frequently rebuilt, whereas computing embeddings is expensive—and because a memory ID uniquely identifies its text, a stored vector never goes stale.
- Write commands (`add`, `supersede`, `append`, and therefore `amend` and `note`) embed the new memory inline if the configured command succeeds. Configuration lookup, chunking, and vector writes share a single five-second budget (or the configured `timeout`, if shorter). The first failing chunk stops embedding, and SQLite contention skips writing the optional vectors. Embedding failures never fail the memory write itself, though cancellation still propagates. Running `akyuu embed` later backfills any missing vectors using the full per-call timeout.
- In `akyuu mcp`, embedding new memories is offloaded to a bounded background worker (capacity 32) so MCP write calls return as soon as the memory is durable on disk. Semantic reads (`search`, `related`) wait briefly for a small backlog to settle; EOF drains the queue for up to 2 seconds, and `SIGTERM` shuts the worker down cleanly. If the queue overflows or the server exits before a job completes, the memory remains safely on disk and `akyuu embed` can fill in the missing vectors later.
- `akyuu search` embeds the query and combines the full-text and vector rankings using reciprocal rank fusion (`1 / (60 + rank)` in each list). Because only ranks are combined, BM25 and cosine similarity don't need a shared scale. Current (referenced) memories still rank ahead of older versions.
- If the embedding command is missing, fails, or times out, `search` falls back to full-text search and appends a note (`note: the search by meaning did not run...`).
- Pass `--mode text`, `--mode meaning`, or `--mode fused` to `akyuu search` to select a specific retrieval mode.

## Setting up with LM Studio

1. Install the `llama.cpp` runtime:
   ```sh
   lms runtime get llama.cpp-mac-arm64-apple-metal-advsimd
   ```
   Without this, the server returns `No LM Runtime found for model format 'gguf'`.
2. Download the model at **Q8_0** (146 MB):
   ```sh
   lms get https://huggingface.co/nomic-ai/nomic-embed-text-v1.5-GGUF/blob/main/nomic-embed-text-v1.5.Q8_0.gguf --gguf -y
   ```
3. Start the server (`lms server start`) and add a profile to `~/.config/akyuu/config.toml`:
   ```toml
   [embed.profiles.lmstudio]
   command = "akyuu-embed-openai"
   key = "lmstudio:nomic-v1.5-q8_0"
   query-prefix = "search_query: "
   document-prefix = "search_document: "
   min = 0.55
   args = { api-model = "text-embedding-nomic-embed-text-v1.5@q8_0" }
   ```
4. Run `akyuu embed` once to index existing memories (80 memories took about 8 seconds), then check `akyuu config` to confirm the active profile.

If you use home-manager, `programs.akyuu.embed = { enable = true; model = "..."; apiModel = "..."; ... }` creates a `default` profile, and `programs.akyuu.embed.profiles` lets you define additional ones.

## Evaluation (2026-10-11)

We tested 25 queries from `policy/embedding-eval` against a copy of a real 80-memory store using `akyuu search-eval`. A query passes if an expected memory held by a ref appears in the top 3 results (excluding the eval set itself and unreferenced memories such as old versions or log episodes).

| Category | Searches | Text | Fused (Q8_0, min 0.55) |
|---|---|---|---|
| Exact words | 4 | 4 | 4 |
| Paraphrase (no shared word) | 13 | 1 | 12 |
| Vague question | 5 | 0 | 4 |
| Typing mistake | 2 | 0 | 1 |
| Nothing relevant (no hit is a pass) | 2 | 2 | 2 |

Key takeaways:

- **Quantisation matters a lot.** The same model at Q2_K (49 MB) passed 0 of 4 exact-word semantic queries and only 3 of 13 fused paraphrases, compared to 12 of 13 at Q8_0 (146 MB). The smaller download isn't worth the drop in quality—stick to Q8_0 or higher.
- **Set a similarity threshold to avoid false positives.** Vector search always has a nearest neighbour, so without `min`, both "nothing relevant" queries returned three irrelevant hits. Setting `min = 0.55` filtered them out cleanly, while `0.6` began dropping legitimate results. This threshold is model-specific; tune it for yours with `AKYUU_EMBED_MIN=... akyuu search-eval`.
- **No regression on exact queries.** Fusion preserves full-text matches, so exact-word queries still pass.
- **Why fused is still the default.** Pure meaning search scored just as well as fused search on this set, but literal keyword matching remains the safer signal for exact identifiers, filenames, and commands.

Caveats: this eval consists of 25 queries drafted by an AI model (including 5 guesses and only 2 negative cases). That is enough to confirm a clear signal, not to tune thresholds to two decimal places. Whenever a real search misses something it should have found, add a test case to `policy/embedding-eval`.

## Long memories, pruning, and the daily job

- Memories longer than the profile's `max-chars` are split into chunks on blank lines (up to 8 chunks per memory), and each chunk is embedded separately. Search ranks a memory by its highest-scoring chunk. On the eval set above, chunking bumped paraphrases from 12/13 to 13/13 because the long policy memory was finally embedded in full.
- `akyuu embed --prune` deletes vectors belonging to other models or to memories that GC has removed.
- When `embed.enable` is set, the home-manager module runs `akyuu embed --prune` daily at 04:30. Since new memories are embedded on write, this job mainly cleans up stale vectors and catches anything written while the model server was down.
- Both the MCP `search` tool (via its `mode` parameter: `fused`, `text`, or `meaning`) and the web UI support semantic search.
- If you are upgrading from 0.1.0.0, run `akyuu embed` once after upgrading: the schema moved from `vectors` to `chunks`. The old table is left in place until you run `akyuu embed --prune`, so an older Akyuu binary reading the same store keeps working in the meantime.

## Notes on EmbeddingGemma 2 (2026-10-13)

Google released EmbeddingGemma 2 on 2026-10-06 (740M parameters with optional vision/audio encoders, 768 dimensions, 8K context, Apache 2.0). We evaluated the `unsloth/embeddinggemma-2-GGUF` (`UD-Q4_K_XL`, 176 MB) build against the same 25-query set:

- **Runtime requirement:** Needs a `llama.cpp` build with `gemma-embedding2` support (merged in b11452 on 2026-10-06). `nixpkgs` shipped 0.4.1 (b10964) at the time and failed with `unknown model architecture`. Overriding `llama-cpp` to b11452 works (updating `src` and `npmDepsHash`), though it has to compile locally for a few minutes with no binary cache.
- **Prefixes:** `task: search result | query: ` and `title: none | text: `.
- **Results:** Matched nomic across the board (12/13 paraphrases, 4/5 vague, 1/2 typos, no regressions, and clean negative filtering). The safe `min` range was slightly wider—0.60 to 0.64 versus 0.54 to 0.56 for nomic—though 25 queries isn't enough to draw strong conclusions from that difference.
- **Footprint:** 176 MB on disk vs. 146 MB, roughly 335 MB RAM in use vs. 235 MB, plus the `llama.cpp` override.

There wasn't a compelling reason to switch yet. It's worth revisiting once `nixpkgs` carries `llama.cpp` b11452 or newer and the eval set is larger—at that point, switching is just a matter of adding a second profile, comparing with `akyuu --embed-profile gemma search-eval`, and updating `embed.profile` if it wins.
