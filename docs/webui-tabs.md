# Web UI: Check tab and viewport-fitting graph

*Implemented 2026-10-11 in `web/index.html` and `web/page/` (the build puts them in one page). The Compare action runs client-side so it works in static `akyuu viz` exports as well as `akyuu serve`.*

This document explains two additions to the web UI: a dedicated **Check** tab for surfacing `akyuu check` findings, and viewport-aware scaling and overview controls for the graph view.

## The Check tab

Previously, `check` findings were tucked at the bottom of the Health tab underneath eight `verify` cards, making them easy to miss while adding empty placeholder cards on healthy stores. Separating them gives `Health` back to `verify` alone and puts store hygiene front and centre.

### Layout and behaviour

- **Tab and badge:** A **Check** tab sits between **GC** and **Health** (addressable via `#check`). When `problem`-severity findings exist, the tab displays a badge count (e.g. `Check 2`).
- **Summary header:** Displays either a breakdown (`2 problems, 3 suggestions, 1 note`) or a green `All clear: nothing needs attention.` pill, along with the report timestamp and a note that `check` is read-only.
- **Filters:** Kind and severity filter chips matching the graph tab.
- **Finding cards:** Ordered with problems first. Each card shows a severity pill, finding kind, one-sentence explanation, clickable memory IDs (annotated with their ref names), and—for stale links or forks—the current memories to read instead.
- **Compare action:** Clicking a memory ID opens it in the side panel as usual. On pair findings (`NearDuplicate` and `DuplicateBody`), a **Compare** button opens both memories side by side in the side panel, highlighting sentences unique to each.

### Polling and static exports

The Check tab badge needs finding counts before the user opens the tab. Rather than re-running `check` on every 2-second `/api/stats` poll (which reads every memory body), the page keeps each answer until the store fingerprint reported by `/api/stats` changes (`part` in `web/page/state.js`). A view asks for a part when it first needs it, and all the drawings share one graph. While the Check tab is not open, the badge is renewed after the other data, and at most once in 30 seconds. A hidden page does not poll.

In static exports (`akyuu viz`), the UI reads `data.check` directly from the embedded bundle; older exports without a `check` payload display *"This export has no check report."*

## Viewport-fitting graph

Drawing the graph strictly at natural layout size keeps labels legible at 12 px, but even a moderately sized store quickly overflows the viewport (a 961-node graph spans roughly 7,400 px horizontally), leaving no way to see the overall topology.

### Scaling and overview mode

Rather than altering the layout or edge-routing algorithms, scaling is handled entirely at the view layer:

- **Fixed `viewBox`, scaled CSS:** The SVG keeps its natural `viewBox` dimensions while its CSS size is scaled by `state.view = { mode: 'fit' | 'manual', scale }`.
- **Automatic fit:** On load and whenever the canvas resizes (tracked via `ResizeObserver` in `fit` mode, including when the side panel opens or closes), the scale is computed as `min(canvasWidth / width, canvasHeight / height)` clamped to `[MIN_SCALE, 1]`. Graphs smaller than the canvas stay at `1` rather than being blown up.
- **Minimum scale floor (`MIN_SCALE = 0.4`):** Below 0.4, shrinking a dense graph further stops being useful. Very wide graphs remain scrollable at the floor, with a notice suggesting narrower head or hop filters.
- **Overview mode (below `0.55`):** When scaled below 0.55, the SVG applies an `overview` class that hides node text labels while keeping boxes, kind colours, ref tags, and edges visible. Hovering and clicking still work, and the side panel displays the full text. Zooming back above 0.55 restores labels automatically.
- **Zoom and pan controls:** The toolbar provides `−`, `+`, `Fit`, `100%`, and a live percentage readout. Holding `Ctrl` or `Cmd` while scrolling zooms anchored around the cursor (plain scrolling still pans as normal), and dragging empty canvas space pans via pointer events without interfering with node clicks.
- **GC view:** The `#gc-canvas` graph shares `drawGraph` and uses the same fitting behaviour within its `max-height: 65vh` container.

## Verification and open questions

Pure helpers (`fitScale`, `anchorScroll`) and the Check tab rendering are covered in Node by `test/check-page.js` (and `test/WebTests.hs` covers `/api/check`). A few tuning details remain open to observation on larger stores in a real browser:

- **Scale thresholds:** `MIN_SCALE = 0.4` and the `0.55` overview cutoff are initial defaults that may be adjusted after visual inspection on stores with several hundred nodes.
- **Badge cost on large stores:** For stores around 3,000 memories, if fetching `/api/check` on fingerprint changes exceeds ~0.3 s, check counts can be cached server-side in `/api/stats` keyed by the same fingerprint.
- **Persisting UI state:** Saving the active tab and filters in `localStorage` is intentionally deferred so the UI has no storage failure modes in the first version.
