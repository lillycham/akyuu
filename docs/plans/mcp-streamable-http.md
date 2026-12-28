# MCP Streamable HTTP Transport

Status: implemented.

## Goal

Run a single long-lived local `akyuu` MCP server over Streamable HTTP so N concurrent agent threads share one process, one SQLite cache, and one background embedding worker instead of spawning N `akyuu mcp` stdio processes.

Stdio remains the default transport so existing client configurations keep working unchanged.

## 1. Transport and Protocol

Implement MCP Streamable HTTP for protocol versions `2025-11-25`, `2025-06-18`, and `2025-03-26` using WAI and Warp (already in `akyuu.cabal`). Exclude `2024-11-05` over HTTP (that version used the legacy HTTP+SSE transport).

Akyuu is tools-only (no server-initiated requests, sampling, progress notifications, or `listChanged`), so SSE streams are not needed:

- `POST /mcp` (and tool-set subpaths below) accepts one JSON-RPC 2.0 object:
  - Requests (`initialize`, `ping`, `tools/list`, `tools/call`) return HTTP `200` with `Content-Type: application/json; charset=utf-8` (including JSON-RPC method-not-found and `isError` tool results).
  - Notifications and client responses (where `answerValue` returns `Nothing`) return HTTP `202 Accepted` with an empty body.
  - Malformed JSON (`-32700`) or invalid JSON-RPC requests (`-32600`, including JSON arrays/batches) return HTTP `400` with the JSON-RPC error object.
- `GET /mcp` returns `405 Method Not Allowed` with `Allow: POST, DELETE`.
- `DELETE /mcp` returns `204 No Content`.
- Unknown paths (including OAuth discovery probes such as `/.well-known/oauth-*`) return `404 Not Found`.

### Headers and Security

Because MCP can write to the store, keep this listener separate from the read-only `akyuu serve` web UI (`Akyuu.Web.Server`) and enforce:

- **Loopback only:** bind exclusively to `127.0.0.1` using the same socket verification as `Akyuu.Web.Server.serveApplication`.
- **`Host` validation:** reuse `Akyuu.Web.Server.hostAllowed` (`127.0.0.1:PORT` or `localhost:PORT`); reject missing or mismatched `Host` with `403`.
- **`Origin` rejection:** reject any request carrying an `Origin` header with `403` to block cross-origin browser CSRF.
- **`Content-Type`:** require `application/json` (ignoring parameters such as `; charset=utf-8`) on `POST`; otherwise return `415 Unsupported Media Type`.
- **`Accept`:** lenient—return `406 Not Acceptable` only when `Accept` is present and permits neither `application/json` nor `*/*`.
- **`MCP-Protocol-Version`:** if present, must be one of the HTTP-supported versions (`2025-11-25`, `2025-06-18`, `2025-03-26`), else `400`. If absent, default to `2025-03-26`.
- **Bounded request body:** reject `Content-Length > maxRequestLine` (16 MiB) with `413 Payload Too Large`, and read the body through a bounded `getRequestBodyChunk` loop (never `strictRequestBody`) that also returns `413` if chunked input exceeds the limit.
- **Timeouts:** call `Warp.pauseTimeout req` after reading the request body so long-running tool calls (e.g. cold embedder start in semantic search, `check` on a large store, or lock wait) are not killed by Warp's 30 s inactivity timer.

## 2. Self-Contained Session IDs

Rather than keeping an in-memory session table that breaks clients with `404` on daemon restart, encode the session's tiny state directly into the `Mcp-Session-Id` header value:

```text
<base64url(agent)>.<protocolVersion>.<randomHex>
```

- On `initialize`, derive the effective agent from `clientInfo.name` (when no static agent is configured in `config.toml` or env), mint a 128-bit random suffix from `/dev/urandom`, and return `Mcp-Session-Id` on the response.
- On subsequent requests carrying `Mcp-Session-Id`, decode the agent (applying it only when no static agent is configured) and validate the version format.
- Requests without `Mcp-Session-Id` (or with an unparseable one) still work gracefully when a client omits it on `initialize`, while malformed session headers on non-`initialize` requests return `400`.
- `DELETE /mcp` returns `204 No Content`.

Since any local client can already pass `agent` explicitly in tool arguments, self-contained session tokens introduce no new trust boundary while surviving daemon restarts seamlessly.

## 3. Working Directory (`cwd`) and `HOME`

In stdio mode, `akyuu mcp` inherits the agent's working directory. A shared HTTP daemon runs from a fixed directory (e.g. `~` or `/`), so it has no meaningful default `cwd`.

- Split `mcpPlace :: Maybe Place` in `McpConfig` into `mcpHome :: Text` (always populated from `HOME`) and `mcpCwd :: Maybe Text` (`Just dir` in stdio, `Nothing` in HTTP).
- Make the corresponding fix in `Akyuu.Sync.Context.ContextOptions` / `Akyuu.Sync.Api.withDirectory` so `~`-prefixed tier rules (`at ~/...`, `log ~/...`) still expand `HOME` when `cwd` is passed explicitly and default `cwd` is `Nothing`.
- Add `mcpHttp :: Bool` (default `False`) to `McpConfig` so stdio's `tools/list` golden hashes remain untouched while HTTP mode:
  - excludes `2024-11-05` from `initialize` version negotiation,
  - updates `context`, `note`, and `configured_context` tool descriptions to say `cwd` should be an absolute path (instead of defaulting to the server's directory),
  - adds a sentence to `initialize` `instructions` telling agents to pass `cwd` to `context` and `note`,
  - rejects relative `cwd` arguments (not starting with `/` or `~`) with `BadInput`, and
  - appends a brief hint when `context` is called without `cwd` in HTTP mode.

## 4. Concurrency, Graceful Shutdown, and Future Pooling

`Env` holds a single SQLite `Cache` connection and `envShingles`. Keep concurrency control outside `Akyuu.Ops` and outside the HTTP protocol code by parameterizing the HTTP server on:

```haskell
type Runner c = McpConfig -> c -> IO ToolResult
```

- **v1 (serialized):** wrap `runTool` with `serialised :: MVar () -> Runner c -> Runner c`, logging lock-wait durations when notable so we can measure contention. `Disabled.isDisabled`, header checks, body reading, and JSON decoding stay outside the lock.
- **Pooling (done, `Akyuu.MCP.Pool`):** lanes of connections for reads, writes and `check`. The `Cache`s share one sync state, because two syncs that overlap can delete a row that is new. The plan was:
- **Future pooling seam:** replacing `serialised` with `pooled :: Pool Env -> Runner (ToolCall IdSpec)` (one `Cache` per pooled `Env`, shared `envStore`, `envEmbedding`, and `envShingles`) requires no changes to `Akyuu.Ops` or `Akyuu.MCP.Http`—`meaningFor` opens `vectors.sqlite` independently of `Cache`, so embedder waits leave the critical section automatically.
- **Replica server:** `Topics.LocalReplica` has no shared SQLite connection and uses file locks for writes, so `serveReplicaHttp` can run directly (or share the same `Runner` interface).
- **EmbedQueue capacity:** use a higher queue capacity (e.g. `128`) in HTTP mode to accommodate bursts from N concurrent threads.
- **Graceful shutdown:** on `SIGTERM` or `SIGINT`, use Warp's `setInstallShutdownHandler` to close the listening socket, wait for any in-flight tool call to release the lock (bounded timeout), and return normally from `serveHttp` so `withEmbedQueue` runs its 2 s graceful drain and `withEnvConfig` closes SQLite only after all handlers finish.

## 5. CLI, Tool-Set Routing, Nix Module, and Docs

- **CLI:** add `--http` and `--port N` (default `7421`, `0` for ephemeral) to `akyuu mcp`, threaded through both standard and `--tool-set replicated` branches. Print `http://127.0.0.1:<port>/mcp` to stdout on bind and a brief status line to stderr.
- **Tool-set routing:** for standard stores, route `/mcp` to the configured `--tool-set` and also expose `/mcp/ordinary`, `/mcp/topic`, and `/mcp/maintenance` on the same `Env` and lock via `Map [Text] McpConfig`. For `replicated`, expose `/mcp` (and `/mcp/replicated`).
- **Home-manager module (`nix/home-module.nix`):** add `programs.akyuu.mcp.{enable, port, toolSet}` as a persistent job (`at = null`). Do not set `ProcessType = "Background"` on macOS `launchd` for interactive daemon jobs (`mcp` and `serve`) so macOS does not throttle CPU/I/O.
- **Docs (`docs/agent-install.md`):** document connecting Claude Code (`claude mcp add --transport http`) and Codex using `http://127.0.0.1:7421/mcp` (explicitly `127.0.0.1`, not `localhost`, to avoid Node IPv6 `::1` resolution issues), and note daemon semantics (config loaded at startup, one daemon = one store, disable via the `disabled` marker file rather than per-session `AKYUU_DISABLED`).

## Delivery Order

1. Refactor `McpConfig` (`mcpHome`, `mcpCwd`, `mcpHttp`) and `ContextOptions` (`home`, `cwd`) with unit tests.
2. Implement `Akyuu.MCP.Http` (protocol, headers, self-contained session IDs, bounded body read, `pauseTimeout`, graceful shutdown, `Runner` seam) and wire `--http`/`--port` in `Akyuu.CLI`.
3. Add WAI/HTTP unit tests, concurrency + live-socket integration tests, and CLI parser tests.
4. Update `nix/home-module.nix`, `nix/module-check.nix`, and `docs/agent-install.md`.
5. Run `nix develop -c cabal test` and Nix flake checks.
