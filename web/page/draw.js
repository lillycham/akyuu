// ---- the graph drawing ---------------------------------------------------

const EDGE_VAR = { supersedes: 'sup', about: 'about', 'derived-from': 'derived', refines: 'refines', follows: 'follows' };

// The layout, the routes and the geometry of a graph.
function geometryOf(graph, lay, marks) {
  const plan = planRoutes(graph, lay);
  const geo = columnGeometry(graph, lay, marks, plan.gutterTracks);
  const routed = routeEdges(graph, lay, geo, plan);
  return { lay: lay, plan: plan, geo: geo, routed: routed, width: geo.width, height: routed.height + 30 };
}

// The by-time layout, or a compact one if that fits the canvas better. A
// compact layout stacks the chains in fewer columns, so the drawing is
// narrower and taller. The page tries fewer and fewer columns, and keeps the
// layout with the largest scale at which the drawing fits the canvas (before
// the floor of the scale), so a graph that fits as it is does not change.
function chooseLayout(graph, marks, cw, ch, compact) {
  let best = geometryOf(graph, layout(graph), marks);
  if (!compact || !(cw > 0 && ch > 0) || best.lay.columns <= 3 || graph.nodes.length > 800) return best;
  const score = (g) => Math.min(cw / g.width, ch / g.height, 1);
  let bestScore = score(best);
  if (bestScore >= 1) return best;
  for (let k = best.lay.columns - 1; k >= 3; k = Math.min(k - 1, Math.floor(k * 0.75))) {
    const lay = layout(graph, { maxColumns: k });
    if (lay.columns > k) continue;
    const g = geometryOf(graph, lay, marks);
    const s = score(g);
    if (s > bestScore + 0.005) { best = g; bestScore = s; }
  }
  return best;
}

function drawGraph(container, graph, opts) {
  const keep = { left: container.scrollLeft, top: container.scrollTop };
  container.replaceChildren();
  if (!graph || !graph.nodes.length) {
    container.appendChild(el('p', { class: 'pad muted', text: 'Nothing to draw: the store has no memories, or the window is empty.' }));
    return;
  }
  const marks = opts.marks || new Map();
  const chosen = chooseLayout(graph, marks, container.clientWidth, container.clientHeight, state.compact);
  const { lay, geo, routed } = chosen;
  const { colX, width, tagsOf } = geo;
  const rowY = routed.rowY;
  const height = routed.height + 30;
  const root = svg('svg', { class: 'graph', width: width, height: height, viewBox: '0 0 ' + width + ' ' + height, 'data-overview': '0' });
  const defs = svg('defs');
  const markerPrefix = (container.id || 'graph') + '-arrow-';
  for (const k of Object.keys(EDGE_VAR)) {
    const m = svg('marker', { id: markerPrefix + k, viewBox: '0 0 10 10', refX: '9', refY: '5', markerUnits: 'userSpaceOnUse', markerWidth: '9', markerHeight: '9', orient: 'auto' });
    m.appendChild(svg('path', { d: 'M1,1 L9,5 L1,9', style: 'stroke: var(--' + EDGE_VAR[k] + ')' }));
    defs.appendChild(m);
  }
  root.appendChild(defs);
  const byId = new Map(graph.nodes.map(n => [n.id, n]));
  const xy = (id) => { const p = lay.pos.get(id); return { x: colX[p.col], y: rowY[p.row] }; };

  // The time axis: a label where the day changes.
  let lastDay = null;
  const rowsSeen = new Set();
  for (const id of lay.order) {
    const p = lay.pos.get(id);
    if (rowsSeen.has(p.row)) continue;
    rowsSeen.add(p.row);
    const n = byId.get(id);
    const day = n.created ? String(n.created).slice(0, 10) : null;
    if (day && day !== lastDay) {
      root.appendChild(svg('text', { class: 'date', x: 8, y: rowY[p.row] + NODE_H / 2 + 4, text: day }));
      lastDay = day;
    }
  }

  const dimmed = (n) => opts.dim ? !!opts.dim(n) : false;
  const edgeLayer = svg('g');
  root.appendChild(edgeLayer);
  // The routes come from routeEdges: horizontal and vertical runs with
  // rounded corners, in the gutters and the row gaps.
  const edgeEls = new Map();   // node id -> its edges, for the highlight
  const nodeEls = new Map();   // node id -> its group
  const touch = (id, o) => { if (!edgeEls.has(id)) edgeEls.set(id, []); edgeEls.get(id).push(o); };
  for (const r of routed.routes.values()) {
    const e = r.edge;
    const dim = dimmed(byId.get(e.src)) && dimmed(byId.get(e.dst));
    const base = 'edge ' + e.kind + (dim ? ' dim' : '');
    const p = svg('path', { d: roundedPath(r.points, CORNER), class: base, 'marker-end': 'url(#' + markerPrefix + e.kind + ')' });
    p.appendChild(svg('title', { text: e.kind + ': ' + shortId(e.src) + ' → ' + shortId(e.dst) }));
    edgeLayer.appendChild(p);
    const o = { el: p, base: base, src: e.src, dst: e.dst };
    touch(e.src, o);
    touch(e.dst, o);
  }

  const seeds = new Set(opts.seeds || []);
  const fontCache = {
    '--font-mono': fontVar('--font-mono', 'monospace'),
    '--font-display': fontVar('--font-display', 'Georgia, serif'),
  };
  for (const id of lay.order) {
    const n = byId.get(id);
    const { x, y } = xy(id);
    const cls = ['node', n.status];
    if (n.inStore === false && n.status !== 'missing' && n.status !== 'pruned') cls.push('cacheonly');
    if (dimmed(n)) cls.push('dim');
    if (state.selected === id) cls.push('selected');
    if (seeds.has(id) && state.window.focus) cls.push('seed');
    const nodeBase = cls.join(' ');
    const g = svg('g', { class: nodeBase, transform: 'translate(' + x + ',' + y + ')', 'data-id': id, style: kindStyle(n.kind) });
    if (opts.halo && opts.halo.has(id)) g.appendChild(svg('rect', { class: 'halo', x: -5, y: -5, width: NODE_W + 10, height: NODE_H + 10, rx: 0 }));
    const box = svg('rect', { class: 'box', width: NODE_W, height: NODE_H, rx: 0 });
    g.appendChild(box);
    // A folded corner, as on a page.
    g.appendChild(svg('path', { class: 'cut', d: 'M' + (NODE_W - 9) + ',0 L' + NODE_W + ',0 L' + NODE_W + ',9 Z' }));
    g.appendChild(svg('path', { class: 'fold', d: 'M' + (NODE_W - 9) + ',-0.5 L' + (NODE_W - 9) + ',9 L' + (NODE_W + 0.5) + ',9 M' + (NODE_W - 9) + ',0 L' + NODE_W + ',9' }));
    if (n.status === 'head' || n.status === 'superseded') g.appendChild(svg('rect', { class: 'kindbar', x: 0, y: 0, width: 4, height: NODE_H, rx: 0 }));
    let top, bottom;
    if (n.status === 'missing') { top = 'missing target'; bottom = shortId(id); }
    else if (n.status === 'pruned') { top = 'pruned ' + fmtTime(n.prunedAt).slice(0, 10); bottom = shortId(id); }
    else { top = (n.kind || '?') + ' · ' + (n.agent || '?') + ' · ' + shortId(id).slice(0, 8); bottom = n.line || '(empty first line)'; }
    // The top line stays clear of the folded corner.
    g.appendChild(svg('text', { class: 'top', x: 10, y: 14 }, fitLabel(top, 400, 9.5, '--font-mono', NODE_W - 24, fontCache)));
    g.appendChild(svg('text', { class: 'line', x: 10, y: 30 }, fitLabel(bottom, 700, 13, '--font-display', NODE_W - 18, fontCache)));
    g.appendChild(svg('title', { text: id + '\n' + (n.line || n.status) }));
    if (opts.doomed && opts.doomed.has(id)) g.appendChild(svg('rect', { class: 'doomed', x: -3, y: -3, width: NODE_W + 6, height: NODE_H + 6, rx: 0 }));
    // Ref names: the current values solid in the first row, the older
    // values as ghosts in the second row.
    tagsOf.get(id).forEach((row, r) => {
      let tx = NODE_W + 6;
      for (const t of row) {
        const w = tagWidth(t.label);
        const tag = svg('g', { class: 'reftag' + (t.ghost ? ' ghost' : ''), transform: 'translate(' + tx + ',' + (r === 0 ? 2 : 19) + ')' });
        tag.appendChild(svg('rect', { width: w, height: TAG_H, rx: TAG_H / 2 }));
        tag.appendChild(svg('text', { x: w / 2, y: 11, 'text-anchor': 'middle', text: t.label }));
        tag.appendChild(svg('title', { text: t.title }));
        g.appendChild(tag);
        tx += w + TAG_GAP;
      }
    });
    if (opts.rootMark) {
      const t = opts.rootMark(id);
      if (t) g.appendChild(svg('text', { class: 'rootmark', x: NODE_W - 4, y: -4, 'text-anchor': 'end', text: t }));
    }
    g.addEventListener('click', () => (opts.onClick || selectNode)(id));
    g.addEventListener('mouseenter', () => light(id));
    g.addEventListener('mouseleave', () => light(state.selected));
    nodeEls.set(id, { el: g, base: nodeBase });
    root.appendChild(g);
  }
  // The highlight of a node: its edges are bold ("hot"), the boxes at the
  // other ends are marked ("nb"), and every other edge is faint (the class
  // "hl" on the root). The selected node stays lit when the mouse leaves.
  let lit = [];
  function light(id) {
    for (const o of lit) o.el.setAttribute('class', o.base);
    lit = [];
    if (id == null || !edgeEls.has(id)) { root.setAttribute('class', 'graph'); return; }
    root.setAttribute('class', 'graph hl');
    const mark = (o, c) => { o.el.setAttribute('class', o.base + ' ' + c); lit.push(o); };
    for (const o of edgeEls.get(id)) {
      mark(o, 'hot');
      const peer = nodeEls.get(o.src === id ? o.dst : o.src);
      if (peer) mark(peer, 'nb');
    }
  }
  light(state.selected);
  container.appendChild(root);
  // The scale: fitted to the canvas, or the one that the person chose.
  const view = viewOf(container);
  view.natural = { w: width, h: height };
  view.root = root;
  const fit = fitScale(width, height, container.clientWidth, container.clientHeight, MIN_SCALE);
  applyScale(container, view.mode === 'fit' ? fit : view.scale, null);
  if (opts.scrollTo && lay.pos.has(opts.scrollTo)) {
    const p = xy(opts.scrollTo);
    container.scrollTo({ left: Math.max(0, p.x * view.scale - 80), top: Math.max(0, p.y * view.scale - 120) });
  } else if (view.mode === 'fit') {
    container.scrollLeft = 0;
    container.scrollTop = 0;
  } else {
    container.scrollLeft = keep.left;
    container.scrollTop = keep.top;
  }
  return { scale: view.scale, tooBig: width * view.scale > container.clientWidth + 1 || height * view.scale > container.clientHeight + 1 };
}

// ---- zoom ------------------------------------------------------------------

// The view of each canvas: fitted to it, or at a scale that the person chose.
const views = new Map();
function viewOf(c) {
  let v = views.get(c);
  if (!v) { v = { mode: 'fit', scale: 1, natural: null, root: null }; views.set(c, v); }
  return v;
}
function zoomLabel(c) {
  const v = viewOf(c);
  for (const bar of document.querySelectorAll('.zoombar')) {
    if (bar.dataset.for !== c.id) continue;
    const lab = bar.querySelector('[data-zoom-label]');
    if (lab) lab.textContent = Math.round(v.scale * 100) + '%' + (v.scale < OVERVIEW_BELOW ? ' · overview' : '');
  }
}
// Set the scale of the drawing. The drawing keeps its natural viewBox, so
// the layout and the routes do not change. The point anchor (from the
// corner of the canvas) stays where it is, if one is given.
function applyScale(c, scale, anchor) {
  const v = viewOf(c);
  if (!v.natural || !v.root) return;
  const old = v.scale;
  v.scale = scale;
  v.root.setAttribute('width', String(Math.round(v.natural.w * scale)));
  v.root.setAttribute('height', String(Math.round(v.natural.h * scale)));
  v.root.setAttribute('data-overview', scale < OVERVIEW_BELOW ? '1' : '0');
  if (anchor) {
    c.scrollLeft = anchorScroll(c.scrollLeft, old, scale, anchor.x);
    c.scrollTop = anchorScroll(c.scrollTop, old, scale, anchor.y);
  }
  zoomLabel(c);
}
function fitCanvas(c) {
  const v = viewOf(c);
  v.mode = 'fit';
  if (!v.natural) return;
  applyScale(c, fitScale(v.natural.w, v.natural.h, c.clientWidth, c.clientHeight, MIN_SCALE), null);
  c.scrollLeft = 0;
  c.scrollTop = 0;
}
function zoomTo(c, scale, anchor) {
  const v = viewOf(c);
  v.mode = 'manual';
  applyScale(c, Math.min(MAX_SCALE, Math.max(MIN_SCALE, scale)), anchor || { x: (c.clientWidth || 0) / 2, y: (c.clientHeight || 0) / 2 });
}
function bindZoom(c) {
  for (const bar of document.querySelectorAll('.zoombar')) {
    if (bar.dataset.for !== c.id) continue;
    for (const b of bar.querySelectorAll('[data-zoom]')) {
      b.addEventListener('click', () => {
        const v = viewOf(c);
        const how = b.dataset.zoom;
        if (how === 'fit') fitCanvas(c);
        else if (how === 'one') zoomTo(c, 1);
        else zoomTo(c, v.scale * (how === 'in' ? 1.25 : 0.8));
      });
    }
  }
  // ctrl or cmd and the wheel zoom around the pointer. A plain wheel scrolls.
  c.addEventListener('wheel', (e) => {
    if (!(e.ctrlKey || e.metaKey)) return;
    e.preventDefault();
    const r = c.getBoundingClientRect ? c.getBoundingClientRect() : { left: 0, top: 0 };
    zoomTo(c, viewOf(c).scale * Math.exp(-e.deltaY * 0.0015), { x: e.clientX - r.left, y: e.clientY - r.top });
  }, { passive: false });
  // Drag on an empty place to pan. A click on a node still selects it.
  let drag = null;
  c.addEventListener('pointerdown', (e) => {
    if (e.button !== 0 || (e.target && e.target.closest && e.target.closest('.node'))) return;
    drag = { x: e.clientX, y: e.clientY, left: c.scrollLeft, top: c.scrollTop };
    c.classList.add('panning');
  });
  c.addEventListener('pointermove', (e) => {
    if (!drag) return;
    c.scrollLeft = drag.left - (e.clientX - drag.x);
    c.scrollTop = drag.top - (e.clientY - drag.y);
  });
  const stop = () => { drag = null; c.classList.remove('panning'); };
  c.addEventListener('pointerup', stop);
  c.addEventListener('pointercancel', stop);
  c.addEventListener('pointerleave', stop);
  // A new size of the canvas (the side panel opens) fits the drawing again.
  if (typeof ResizeObserver !== 'undefined') {
    new ResizeObserver(() => { if (viewOf(c).mode === 'fit') fitCanvas(c); }).observe(c);
  }
}

function legend(container, graph, extra) {
  container.replaceChildren();
  const kinds = graph ? Array.from(new Set(graph.nodes.map(n => n.kind).filter(Boolean))).sort() : [];
  for (const k of kinds) container.appendChild(el('span', {}, [el('span', { class: 'swatch kind', style: kindStyle(k) }), k]));
  for (const k of Object.keys(EDGE_VAR)) {
    const s = svg('svg', { class: 'graph', width: 34, height: 10 });
    s.appendChild(svg('path', { d: 'M2,5 L32,5', class: 'edge ' + k }));
    container.appendChild(el('span', {}, [s, ' ' + k]));
  }
  container.appendChild(el('span', { text: 'grey: superseded · dashed: pruned or missing target · red outline: only in the cache · tags: refs (dashed: an older value)' }));
  for (const x of extra || []) container.appendChild(x);
}
