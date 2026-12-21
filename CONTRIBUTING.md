# Contributing

Thanks for taking an interest in Akyuu. It's a small codebase, so this guide is short.

## Building and testing

You will need Nix with flakes enabled:

```sh
nix develop            # GHC, cabal, ormolu, and check dependencies
cabal build all
cabal test             # unit tests
nix flake check        # unit tests, eval/ and smoke checks, and module checks
ormolu -i $(git ls-files '*.hs')  # formatter (verified by nix flake check)
```

The test suite is self-contained and never touches your personal store or embedding configuration.

`eval/` provides a broader integration suite—shell checks covering the full CLI, MCP server, and web UI, plus agent scenarios. `eval/checks.sh` runs in about 25 seconds; see [eval/README.md](eval/README.md) for details.

## Submitting changes

- For larger changes, open an issue first so we can align on the design.
- Keep pull requests focused, explain the motivation, and include tests (each source module has a corresponding test module).
- [docs/format.md](docs/format.md) documents the stable on-disk layout. Any breaking change to the store format must include a `CHANGELOG.md` entry and a migration path for existing stores.
- Use Conventional Commits for commit subjects (`feat:`, `fix:`, `docs:`, etc.), with clear, concise commit bodies.

## Where to help

Check [ROADMAP.md](ROADMAP.md) for open work. Testing the Linux `systemd` user timers on a real machine—and Linux reports in general—would be especially welcome.
