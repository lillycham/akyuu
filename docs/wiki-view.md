# The wiki view

*Implemented 2026-10-13. Served as the default first tab of the web UI (`akyuu serve` and `akyuu viz`).*

While the graph tab shows how memories connect structurally, the wiki view is designed for reading them: every ref becomes a page whose current memory is rendered as Markdown.

## Page anatomy

Each wiki page displays:

- **Metadata:** the ref name, kind, author (`agent`), timestamp, and full memory ID.
- **Rendered body:** Markdown supporting headings, two-level lists, fenced code blocks, blockquotes, horizontal rules, paragraphs, inline `code`, **bold**, *italics*, `[text](https://...)` links, and bare `http(s)` URLs.
- **Automatic cross-links:** mentions of existing ref names (like `me/profile`) become links to their wiki pages, and full memory IDs link to the memory detail panel. Only existing refs are linked, and only on whole-word boundaries.
- **Links to:** outgoing `about`, `derived-from`, and `refines` edges, displaying the ref name when a target is held by one.
- **Linked from:** incoming graph edges alongside text backlinks from other pages that mention this ref.
- **History:** older generations of the ref, each with a diff action opening the Compare panel against the current version.
- **Episodes:** shown on log pages (refs with a `log` segment in their name, or whose current memory is an `episode` or `note`), listing entries newest first in batches of 15.

The left sidebar renders a filterable tree of refs grouped by path segment. Pages address cleanly via `#wiki/<ref>`, so URLs are shareable and browser back/forward navigation works.

## Security model

Because memory bodies come from the store, the UI treats them as untrusted text. The Markdown parser (`mdBlocks`, `mdInline`) parses bodies into plain data structures and builds DOM nodes exclusively through `textContent`. No raw HTML from a memory ever reaches the DOM, and the page test suite fails if `innerHTML` or a similar sink appears in the script. Links are only emitted as `<a>` elements for `http(s)` URLs, valid ref names, or memory IDs; `javascript:` and other schemes remain plain text.

Like the rest of `akyuu serve`, the wiki view is strictly read-only.

## Implementation notes

- `GET /api/pages` returns every ref with its current memory (`kind`, `agent`, `time`, `body`) and previous generations. Unreadable refs return an `error` field with no body.
- Static exports (`akyuu viz`) construct the same pages client-side from the bundled refs and memories, so the wiki works offline.
- Pure rendering and parsing helpers in `web/page/markdown.js` (`mdBlocks`, `mdInline`, `refMatcher`, `wikiTree`, `textBacklinks`, `isLogPage`) are tested in Node via `test/check-page.js` alongside a lightweight DOM harness.

## Not yet supported

- Markdown tables and embedded images.
- Full-text search inside the wiki tab (handled by the dedicated Search tab).
