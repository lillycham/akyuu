# Installing Akyuu (agent guide)

This runbook is for an AI agent installing Akyuu on a user's machine. Humans can read it too, though [install.md](install.md) is the more concise guide for manual setups.

Follow the steps in order. Each step begins with a check—if the check already passes, skip the step so re-running the guide is idempotent.

## Ground rules

- **Ask before modifying:** Whenever a step says **Ask**, show the exact change you plan to make (or package you plan to install) and wait for explicit approval.
- **Never delete user data:** Never delete a store, memory, or config file. Before editing any config file that isn't tracked in Git, back it up to `FILE.bak`.
- **Pin to a release tag:** Read this guide from a release tag and install that exact tag. If the user pointed you at `main`, let them know and fetch the latest release tag via `git ls-remote --tags https://github.com/lillycham/akyuu`. Below, `TAG` refers to that tag (for example, `v0.5.1.0`).
- **Resolve paths in full:** Before step 2, ask the user where they want their store to live (the standard location is `~/.local/share/akyuu`). Below, `ROOT` is that absolute path—e.g. `/Users/NAME/.local/share/akyuu` or `/home/NAME/.local/share/akyuu`. Although Akyuu's own `config.toml` expands `~`, client config files (Nix, JSON, and Codex TOML `args`) do not, so always write `ROOT` as a full path.
- **Use a stable binary path:** Below, `AKYUU` is the absolute path to the `akyuu` binary. GUI apps and MCP hosts don't inherit your shell's `PATH`, and `/nix/store/...` paths break on upgrade, so always use a stable profile symlink and verify it exists:
  - **home-manager:** `/etc/profiles/per-user/NAME/bin/akyuu` (when used as a NixOS or nix-darwin module), otherwise `~/.nix-profile/bin/akyuu` (expanded in full)
  - **NixOS or nix-darwin:** `/run/current-system/sw/bin/akyuu`
  - **Imperative profile install:** `~/.nix-profile/bin/akyuu` (expanded in full)
- `YOUR-NAME` is your client identifier (e.g. `claude-code` or `codex`).
- Finish by giving the summary in step 7.

## 1. Check Nix

Check that both `nix --version` and `nix flake --help` succeed.

- **Nix not installed:** **Ask** the user to install Nix (<https://nixos.org/download>). Do not install it yourself; stop until it is available.
- **Flakes disabled:** **Ask** for permission to add `experimental-features = nix-command flakes` to `~/.config/nix/nix.conf`.

## 2. Install the binary

Check whether `command -v akyuu` succeeds and `akyuu --version` matches `TAG`. If so, check where the binary comes from:

- If it lives under `/etc/profiles`, `/run/current-system`, or the home-manager profile, it is already declaratively managed—skip the rest of step 2.
- If it came from an imperative install (`nix profile list` lists `akyuu`), let the user know. If they maintain a Nix configuration, ask whether they'd like to move Akyuu into it; if yes, follow the declarative option below and remind them to run `nix profile remove akyuu` after switching.

Most Nix users prefer declarative configuration over `nix profile`. Ask the user how they manage their system, where their config repo lives, and which extras from step 6.3 they want so everything can be applied in a single switch. Then use the first matching option:

### Option A: home-manager

The home-manager module installs `akyuu`, writes `root` to `~/.config/akyuu/config.toml`, creates the store directory, and configures the scheduled jobs from step 6.3. **Ask**, then add the input and module:

```nix
# in flake.nix
inputs.akyuu.url = "github:lillycham/akyuu/TAG";

# in the home-manager configuration
imports = [ inputs.akyuu.homeModules.default ];
programs.akyuu = {
  enable = true;
  root = "ROOT";
  # include any extras chosen from step 6.3
};
```

Make sure `inputs` is passed into the home-manager module: `extraSpecialArgs = { inherit inputs; };` for standalone home-manager, or `home-manager.extraSpecialArgs = { inherit inputs; };` when used inside NixOS or nix-darwin.

### Option B: NixOS or nix-darwin without home-manager

**Ask**, then add the input and package:

```nix
inputs.akyuu.url = "github:lillycham/akyuu/TAG";

environment.systemPackages = [ inputs.akyuu.packages.${pkgs.stdenv.hostPlatform.system}.default ];
environment.variables.AKYUU_ROOT = "ROOT";
```

(Alternatively, apply `inputs.akyuu.overlays.default` and install `pkgs.akyuu`.)

### Option C: Nix without a declarative configuration

Install into the user profile and note that this is an imperative install:

```sh
nix profile install github:lillycham/akyuu/TAG
```

### Applying a declarative change

- Lock the input with `nix flake update akyuu` inside the config directory.
- Nix flakes only see files tracked by Git, so `git add` any new files and the updated `flake.lock` before building.
- Show the diff. If the config is a Git repo, ask before committing.
- Never run `home-manager switch`, `darwin-rebuild switch`, or `nixos-rebuild switch` without approval. If the switch requires `sudo`, have the user run it and wait for them to finish.
- If the user's configuration isn't flake-based, don't convert it—ask how they want to proceed.

## 3. Initialise the store

Check whether `ROOT` exists and `akyuu --root ROOT status` lists `policy/memory` and `policy/tiers`. If it already contains other memories, report what's there and leave the store untouched.

Otherwise, initialise it:

```sh
akyuu --root ROOT init
akyuu --root ROOT status
```

`init` creates `ROOT` if needed without overwriting existing refs, seeding a default agent policy (`policy/memory`) and tier manifest (`policy/tiers`).

Without `--root`, Akyuu resolves the store from `~/.config/akyuu/config.toml` or `AKYUU_ROOT`. Option A writes the config file and Option B sets the environment variable after switching. For an imperative profile install (Option C), **ask** before writing `root = "ROOT"` to `~/.config/akyuu/config.toml`. Verify with `akyuu config`.

## 4. Connect the MCP client

Akyuu runs as an MCP server over stdio using `AKYUU --root ROOT mcp`. Connect whichever client the user uses, and remind them that MCP servers only become visible in a new session.

### Choosing a tool set

- **`ordinary` (default):** Exposes `context`, `search`, `get`, `log`, `unfold`, `note`, `add`, `amend`, and `supersede`. Use `note` for episodes and `add` with a new `ref` for facts (the ref keeps the memory alive). Always read a memory with `get` before revising it, passing its ID as `expected` to `supersede` or `amend`; if the version is stale, re-read the current memory and revise again rather than replaying the old edit. `add` and `supersede` default to the configured agent name unless `agent` is passed explicitly.
- **`maintenance` (`--tool-set maintenance`):** Exposes all tools for consolidation clients. Still enforces version checks on revisions; `add` may omit `ref`, though unreferenced objects are eligible for GC (outgoing links don't keep a memory alive). Note that tool sets select an interface—they are not an access-control boundary.
- **`topic` (`--tool-set topic`):** Designed for agents that shouldn't deal with raw IDs or hashes. Operates on named topics (refs) in plain text:
  - `recall` with `query` searches topics (returning versions); with `topic` it reads a topic's body, version, and links.
  - `remember` creates a new topic (failing if it already exists). Prefer one topic per independently changing subject rather than a single giant profile.
  - `add_to` appends a line and `revise` replaces a passage without requiring a version check.
  - `replace` rewrites the full body and requires the version returned by `recall`; if the topic changed in the meantime, the write is rejected and the error includes the latest version and text.
  - `note` appends to the directory's episode log; `add_to`, `revise`, and `replace` reject logs.
  - `context`, `log`, and `unfold` behave the same as in other tool sets.

Updating a memory never immediately erases the old text—previous versions remain in ref history and `trash/` until GC cleans them up (which can take days). The server reminds agents to explain this if a user asks them to forget something.

### Claude Code

Check whether `claude mcp list` already includes `akyuu`. If not:

```sh
claude mcp add --scope user akyuu -- AKYUU --root ROOT mcp
```

### Claude Desktop

**Ask** first. Edit `~/Library/Application Support/Claude/claude_desktop_config.json` (macOS) or `%APPDATA%\Claude\claude_desktop_config.json` (Windows). Check if `mcpServers.akyuu` already exists; if not, merge this entry into `mcpServers` while preserving all existing entries:

```json
{ "mcpServers": { "akyuu": { "command": "AKYUU", "args": ["--root", "ROOT", "mcp"] } } }
```

The user will need to restart Claude Desktop for the change to take effect.

### Codex

Check whether `codex mcp list` includes `akyuu`. If not:

```sh
codex mcp add akyuu -- AKYUU --root ROOT mcp
```

If this Codex build doesn't have `mcp add`, **ask** before adding the following to `~/.codex/config.toml`:

```toml
[mcp_servers.akyuu]
command = "AKYUU"
args = ["--root", "ROOT", "mcp"]
```

### Other MCP clients

Follow the client's documentation using `AKYUU --root ROOT mcp`, and let the user know this guide hasn't been tested against that client.

### Shared daemon over Streamable HTTP (optional)

To run one long-lived `akyuu` process instead of spawning a stdio process per agent thread, start the Streamable HTTP server on loopback (or enable `programs.akyuu.mcp.enable = true;` in the home-manager module):

```sh
AKYUU --root ROOT mcp --http --port 7421
```

Then connect clients to `http://127.0.0.1:7421/mcp` (use `127.0.0.1`, not `localhost`, because Node clients may resolve `localhost` to `::1` first):

- **Claude Code:** `claude mcp add --transport http --scope user akyuu http://127.0.0.1:7421/mcp`
- **Codex (`~/.codex/config.toml`):**

  ```toml
  [mcp_servers.akyuu]
  url = "http://127.0.0.1:7421/mcp"
  ```

Standard stores also expose `/mcp/ordinary`, `/mcp/topic`, and `/mcp/maintenance` on the same daemon. Because a shared daemon does not inherit per-client environment variables or working directories, configuration is read at startup (restart the daemon after changing `config.toml`), one daemon serves one store, disabling uses the `disabled` marker file (`akyuu disable`), and agents pass an absolute `cwd` to `context` and `note`.

## 5. Verify the installation

```sh
akyuu --root ROOT status
akyuu --root ROOT note --agent YOUR-NAME "Installed akyuu TAG."
akyuu --root ROOT search installed
```

Confirm that `search` finds the new note. Next, open a new session in the connected client and call the `context` MCP tool—it should return `policy/memory`. If you can't start a new session yourself, ask the user to start one and verify that calling `context` returns `policy/memory`.

## 6. Optional extras

Briefly describe each extra to the user and only configure the ones they want.

### 6.1 Automatic session-start context

While `policy/memory` tells agents to call `context` first, you can also load it automatically:

- **Claude Code:** If the user installed the plugin (`/plugin install akyuu --marketplace lillycham/akyuu`, see [contrib/claude-code](../contrib/claude-code)), it already bundles the hooks and MCP server—skip this step and remove any duplicate `akyuu` server added in step 4. Otherwise, check `~/.claude/settings.json` for a `SessionStart` hook running `context`. **Ask**, then create or merge the hooks below (preserving any existing hooks) and validate the JSON with `nix run nixpkgs#jq -- . ~/.claude/settings.json`. Pagination is needed because Claude Code truncates individual hook outputs around 10,000 characters ([hooks.md](hooks.md)); spare pages past the end print nothing.

  ```json
  { "hooks": { "SessionStart": [ { "hooks": [
    { "type": "command", "command": "AKYUU --root ROOT context --page 1" },
    { "type": "command", "command": "AKYUU --root ROOT context --page 2" },
    { "type": "command", "command": "AKYUU --root ROOT context --page 3" }
  ] } ] } }
  ```

- **Codex:** Check `~/.codex/AGENTS.md`. **Ask**, then add: *"At the start of each task, call the akyuu tool `context` with `cwd` set to the working directory, and follow the policy that it returns."*
- **Claude Desktop:** Give the user that same instruction to paste into their app instructions (you can't edit it for them).

### 6.2 User profile memory

Ask whether the user wants a short profile loaded into every session. Record only what they tell you, in their own words.

Check `akyuu --root ROOT get --ref me/profile`. If it already exists, show it and ask if they'd like to update it. Otherwise create it:

```sh
akyuu --root ROOT add --ref me/profile --kind user --agent YOUR-NAME --body "TEXT"
```

Then add `me/profile` to the `always` tier. Read `akyuu --root ROOT get --ref policy/tiers` and check the `always:` line. If `me/profile` isn't already listed, amend it using the exact existing line (`LINE`, which is `always: policy/memory` on a fresh store):

```sh
akyuu --root ROOT amend policy/tiers --from "LINE" --to "LINE me/profile"
```

### 6.3 Scheduled jobs, web UI, and semantic search

These require the home-manager module (step 2, Option A). **Ask**, then add whichever options the user wants to `programs.akyuu` (if you already asked in step 2, they're already included):

```nix
gc.enable = true;           # runs akyuu gc daily at 03:30
backup.enable = true;       # runs akyuu-backup daily at 04:00
versioning.enable = true;   # runs akyuu-version (Git commit) daily at 04:15
serve.enable = true;        # runs the read-only web UI at http://127.0.0.1:7420
```

Backups default to `~/.local/share/akyuu-backups` on the same disk as the store; ask if the user prefers another path via `backup.directory` (such as an external drive or synced folder).

See [install.md](install.md) for details on each option. Semantic search requires choosing an embedding model—point the user to [embeddings.md](embeddings.md). Without home-manager, remind them that `akyuu gc` and `akyuu serve` can still be run manually.

## 7. Wrap-up report

Summarise for the user:

- The installed version, store `ROOT`, and connected clients.
- Which extras were configured and which were skipped.
- Every file modified, along with its `.bak` backup or Git diff.
- Any manual steps left for them (running a Nix switch, restarting Claude Desktop, or verifying `context` in a new session).
- A reminder that Akyuu has no access control: every connected agent can read and modify the entire store, so passwords and API keys should never be stored in memories.

Once this is done, stop following this install guide and follow the store's own policy (`policy/memory`) going forward.
