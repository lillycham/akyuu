# Security

Akyuu is designed for a single user on their own machine. See the [Trust and safety](README.md#trust-and-safety) section of the README for the full trust model.

## Reporting a vulnerability

Please report security issues privately using GitHub's **Report a vulnerability** button under the repository's Security tab. If that isn't available, email `me@lillycham.com`. Please do not open a public issue.

Include reproduction steps, what you expected to happen, and what happened instead. I aim to respond within a week and will let you know when a fix is released.

## In scope

- Vulnerabilities in the web UI (`akyuu serve`) or MCP server (`akyuu mcp`) that allow reading or modifying the store without the user's agent initiating it (for example, via a malicious web page visited in a browser).
- Path traversal or command injection allowing Akyuu to write outside the store root or execute an unconfigured command.
- Crafted memory files that crash, hang, or corrupt Akyuu.

## Out of scope

- An agent you intentionally connected to the MCP server reading or modifying your memories—that is the intended function of Akyuu.
- Commands configured in embedding profiles (`~/.config/akyuu/config.toml`, `AKYUU_EMBED_COMMAND`, or `embed.env`), which are executed with your user privileges by design.
