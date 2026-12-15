# Install, backup and versioning

## Installing Akyuu

With Nix and home-manager, add the flake as an input and import its module:

```nix
inputs.akyuu.url = "github:lillycham/akyuu";

# in your home-manager configuration
imports = [ inputs.akyuu.homeModules.default ];
programs.akyuu = {
  enable = true;        # installs the binary, writes ~/.config/akyuu/config.toml, and creates the store directory
  gc.enable = true;     # runs `akyuu gc` daily at 03:30
  backup.enable = true; # runs `akyuu-backup` daily at 04:00
  # gc.keepGenerations = 5;  # number of older ref generations to retain during GC
  # gc.gracePeriod = "1h";   # minimum age before an unreferenced memory can be collected
  # gc.trashTTL = "7d";      # how long swept files stay in trash/ before permanent deletion
  # root = "~/.local/share/akyuu";
  # serve.enable = true;  # runs the read-only web UI as a user service on port 7420
};
```

The three `gc` options map directly to `akyuu gc`'s `--keep-generations`, `--grace`, and `--trash-ttl` flags. Durations take a number followed by a unit (`s`, `m`, `h`, or `d`). The commented-out values above are the defaults.

The module writes `root`, `policyRef`, `tiersRef`, and any embedding profiles to `~/.config/akyuu/config.toml`, so your shell, desktop apps, and background services all pick up the same configuration. You can pass any additional config keys through `programs.akyuu.settings` (see the `CONFIGURATION` section of `man akyuu`), and run `akyuu config` to inspect the active settings and where each one came from.

On macOS, the scheduled jobs are set up as `launchd` agents, logging to `~/Library/Logs`. On Linux, they run as `systemd` user timers (`systemctl --user list-timers 'akyuu-*'`, with logs under `journalctl --user -u akyuu-gc`). If a timer is missed while the machine is asleep or powered off, it runs on the next wake or boot.

If you are on NixOS or nix-darwin without home-manager, you can install the package directly. The scheduled jobs are only provided by the home-manager module, so you will need to run `akyuu gc` manually (or wire up your own timers):

```nix
inputs.akyuu.url = "github:lillycham/akyuu";

environment.systemPackages = [ inputs.akyuu.packages.${pkgs.stdenv.hostPlatform.system}.default ];
environment.variables.AKYUU_ROOT = "/home/you/.local/share/akyuu";
```

Environment variables only reach processes that inherit them, so to give every client the same store location it is usually better to set `root = "~/.local/share/akyuu"` in `~/.config/akyuu/config.toml` instead.

The flake also exposes `overlays.default`, which adds `pkgs.akyuu`.

If you want to try Akyuu without installing it, run `nix run github:lillycham/akyuu -- --help`. `nix profile install github:lillycham/akyuu` also works, though it is an imperative install outside your declarative configuration.

Once installed, see [Quick start & installation](../README.md#quick-start--installation) to connect an agent to the store.

## Backups

`akyuu-backup --root DIR --dest DIR [--keep N]` creates a snapshot of `store`, `trash`, `tombstones`, `pins`, `reviewed`, and `refs`. It skips the SQLite cache since `akyuu reindex` rebuilds it from disk. Unchanged files are hard-linked to the previous snapshot, so taking frequent snapshots of a mostly idle store uses almost no extra space.

Refs are copied before store objects. Because writers always persist a memory object before updating a ref to point to it, copying in that order guarantees that every ref in a snapshot resolves to an object present in the same snapshot.

To restore from a backup, copy the snapshot's directories into an empty root directory, rebuild the index, and verify integrity:

```sh
akyuu --root ROOT reindex
akyuu --root ROOT verify
```

## Versioning

`akyuu-version [--root DIR] [--message TEXT]` tracks your memories in a Git repository inside the store root. It versions `store`, `refs`, `pins`, `reviewed`, and `tombstones`, while generating a `.gitignore` to exclude the cache, lock files, and `trash`. Each run creates a single commit summarising what changed (for example, `3 memories added, 1 removed, 2 refs changed`), or does nothing if the store is unchanged.

This gives you a full history of the store: memories removed by GC remain recoverable in Git, and moved refs can be rolled back. It also doubles as an off-machine backup—add a remote with `git -C ROOT remote add …` and pass `--push` (or set `programs.akyuu.versioning.push = true`) to push to the first configured remote. Push failures are logged as warnings rather than aborting the run. Make sure any remote you push to is private.

With home-manager, setting `programs.akyuu.versioning.enable = true` runs `akyuu-version` daily at 04:15, right after GC (03:30) and the backup job (04:00).
