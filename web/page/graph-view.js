// ---- the graph view -------------------------------------------------------

function fillSelect(sel, values, current) {
  sel.replaceChildren(el('option', { value: '', text: '(all)' }));
  for (const v of values) {
    const o = el('option', { value: v, text: v });
    if (v === current) o.selected = true;
    sel.appendChild(o);
  }
}

function refChain(name) {
  const r = (state.refs && state.refs.refs || []).find(x => x.name === name);
  return r && !r.error ? new Set([r.current].concat(r.history || [])) : new Set();
}

function renderGraph(scrollTo) {
  $('view-graph').setAttribute('data-mode', state.view);
  $('graph-canvas').hidden = state.view !== 'history';
  $('map-canvas').hidden = state.view !== 'map';
  if (state.view === 'map') return renderMap();
  const g = state.graph;
  const notice = $('graph-notice');
  if (!g) return;
  notice.className = 'notice';
  const kinds = Array.from(new Set(g.nodes.map(n => n.kind).filter(Boolean))).sort();
  const agents = Array.from(new Set(g.nodes.map(n => n.agent).filter(Boolean))).sort();
  const refNames = (state.refs && state.refs.refs || []).map(r => r.name);
  fillSelect($('f-kind'), kinds, state.filter.kind);
  fillSelect($('f-agent'), agents, state.filter.agent);
  fillSelect($('f-ref'), refNames, state.filter.ref);
  const focus = $('w-focus');
  focus.replaceChildren();
  if (state.window.focus) {
    focus.appendChild(el('span', { class: 'chip' }, ['focus ', idLink(state.window.focus),
      el('button', { title: 'Clear the focus', text: '×', onclick: () => { state.window.focus = null; loadGraph(); } })]));
  }
  const shown = g.shown || { nodes: g.nodes.length, edges: g.edges.length };
  let text = 'Showing ' + shown.nodes + ' of ' + g.total.nodes + ' nodes and ' + shown.edges + ' of ' + g.total.edges + ' edges';
  if (g.window && !g.window.all) text += g.window.focus ? ', within ' + g.window.hops + ' hops of the focus.' : ', from the ' + g.window.limit + ' newest heads and ' + g.window.hops + ' hops.';
  else text += '.';
  if (g.truncated) text += ' Some nodes are not shown: use "show all", or focus on a node.';
  notice.textContent = text;
  const chain = state.filter.ref ? refChain(state.filter.ref) : null;
  const dim = (n) => (state.filter.kind && n.kind !== state.filter.kind) ||
    (state.filter.agent && n.agent !== state.filter.agent) || (chain && !chain.has(n.id));
  const anyFilter = state.filter.kind || state.filter.agent || state.filter.ref;
  const drawn = drawGraph($('graph-canvas'), g, { marks: refMarks(), seeds: g.seeds, halo: state.hits, dim: anyFilter ? dim : null, scrollTo: scrollTo });
  if (drawn && drawn.tooBig && drawn.scale <= MIN_SCALE + 1e-9 && viewOf($('graph-canvas')).mode === 'fit') {
    notice.textContent += ' The drawing is bigger than the window at the smallest scale (' + Math.round(MIN_SCALE * 100) + '%). Scroll, or use fewer heads or hops, or focus on a node.';
  }
  legend($('legend'), g, state.hits.size ? [el('span', {}, [el('span', { class: 'swatch', style: 'background: var(--hit)' }), 'search hit'])] : []);
}

// ---- seals -------------------------------------------------------------------

// The path of each stroke in a 16 x 16 cell at (x, y).
const SEAL_STROKES = [
  (x, y) => 'M' + (x + 2) + ',' + (y + 8) + ' h12',
  (x, y) => 'M' + (x + 8) + ',' + (y + 2) + ' v12',
  (x, y) => 'M' + (x + 2) + ',' + (y + 2) + ' h12 v12',
  (x, y) => 'M' + (x + 14) + ',' + (y + 2) + ' h-12 v12',
  (x, y) => 'M' + (x + 2) + ',' + (y + 14) + ' h12 v-12',
  (x, y) => 'M' + (x + 2) + ',' + (y + 2) + ' L' + (x + 14) + ',' + (y + 14),
  (x, y) => 'M' + (x + 14) + ',' + (y + 2) + ' L' + (x + 2) + ',' + (y + 14),
  (x, y) => 'M' + (x + 8) + ',' + (y + 8) + ' h0.1',
];

// The seal as an element: decorative (hidden from screen readers), drawn in
// the current colour. Shown only when the page has the seals switched on.
function sealEl(seed, size) {
  const g = svg('g', { fill: 'none', stroke: 'currentColor', 'stroke-linecap': 'round', 'stroke-linejoin': 'round', filter: 'url(#ink)' });
  g.appendChild(svg('rect', { x: 2, y: 2, width: 50, height: 50, rx: 2, 'stroke-width': 3 }));
  sealCells(seed).forEach((k, i) => {
    g.appendChild(svg('path', { d: SEAL_STROKES[k](5 + (i % 3) * 15, 5 + Math.floor(i / 3) * 15), 'stroke-width': 3.2 }));
  });
  const root = svg('svg', { width: size, height: size, viewBox: '0 0 54 54', 'aria-hidden': 'true', focusable: 'false' }, [g]);
  return el('span', { class: 'stamp', 'aria-hidden': 'true' }, [root]);
}

// What decides the seal of a memory: the topic that it belongs to (as the
// map has it: held by a ref, or in the chain behind one), so that a topic and
// its memories show one seal; else a ref that holds it; else its own id.
// `held` is the list of refs of the memory, {name, generation}.
function sealSeed(id, held) {
  const owner = state.topicOwner && state.topicOwner.get(id);
  if (owner) return owner;
  const refs = (held || []).slice().sort((a, b) => (a.generation - b.generation) || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
  return refs.length ? refs[0].name : id;
}

function setSeals(on) {
  document.body.setAttribute('data-seals', on ? 'on' : 'off');
  $('seal-on').checked = on;
}

// ---- the topic map ----------------------------------------------------------

// A line from the rim of box a to the rim of box b, bent a little. Boxes are
// {x, y, w, h}, with (x, y) the centre.
function linkPath(a, b) {
  const dx = b.x - a.x, dy = b.y - a.y;
  const cx = (a.x + b.x) / 2 - dy * 0.12, cy = (a.y + b.y) / 2 + dx * 0.12;
  const rim = (box, tx, ty) => {
    const ux = tx - box.x, uy = ty - box.y;
    const t = Math.min(ux ? (box.w / 2 + 3) / Math.abs(ux) : Infinity, uy ? (box.h / 2 + 3) / Math.abs(uy) : Infinity);
    return [box.x + ux * t, box.y + uy * t];
  };
  const [x1, y1] = rim(a, cx, cy);
  const [x2, y2] = rim(b, cx, cy);
  return 'M' + x1.toFixed(1) + ',' + y1.toFixed(1) + ' Q' + cx.toFixed(1) + ',' + cy.toFixed(1) + ' ' + x2.toFixed(1) + ',' + y2.toFixed(1);
}

// The topic map of the whole store: a box for each ref, grouped by the
// namespace of the ref. The links of a topic show when the pointer is on it,
// or when it is selected.
function renderMap() {
  const host = $('map-canvas');
  const notice = $('graph-notice');
  const g = state.mapGraph;
  $('legend').replaceChildren();
  notice.className = 'notice';
  const keep = { left: host.scrollLeft, top: host.scrollTop };
  host.replaceChildren();
  if (!g) return;
  const refs = state.refs && state.refs.refs ? state.refs.refs : [];
  const map = topicMap(g, refs);
  state.topicOwner = map.owner;
  fillSelect($('f-kind'), Array.from(new Set(map.topics.map(t => t.kind).filter(Boolean))).sort(), state.filter.kind);
  fillSelect($('f-agent'), Array.from(new Set(map.topics.map(t => t.agent).filter(Boolean))).sort(), state.filter.agent);
  if (!map.topics.length) {
    notice.textContent = 'No refs yet. A topic is a ref: add a memory with a ref to see it here.';
    return;
  }
  const byName = new Map(map.topics.map(t => [t.name, t]));
  const mine = state.selected ? map.owner.get(state.selected) : null;
  let hover = null;
  const groupsOf = new Map();
  for (const t of map.topics) {
    if (!groupsOf.has(t.group)) groupsOf.set(t.group, []);
    groupsOf.get(t.group).push(t);
  }
  const byDate = (a, b) => (a.created < b.created ? 1 : a.created > b.created ? -1 : 0);
  for (const ts of groupsOf.values()) ts.sort(byDate);
  const order = Array.from(groupsOf.keys()).sort((a, b) => byDate(groupsOf.get(a)[0], groupsOf.get(b)[0]));
  const cards = new Map();
  const groups = el('div', { class: 'groups' });
  for (const name of order) {
    const ts = groupsOf.get(name);
    const grid = el('div', { class: 'mcards', style: '--cols: ' + Math.min(ts.length, ts.length > 6 ? 3 : 2) });
    for (const t of ts) {
      const what = t.count === 1 ? 'one memory' : t.count + (t.isLog ? ' episodes' : ' versions');
      const card = el('button', { type: 'button', class: 'topic', style: kindStyle(t.kind), title: t.name + '\n' + (t.line || '') }, [
        el('span', { class: 'nm', text: t.tail }),
        el('span', { class: 'ln', text: t.line || '' }),
        el('span', { class: 'meta' }, [el('span', { text: what }), el('span', { text: (t.created || '').slice(0, 10) })]),
        sealEl(t.name, 30),
      ]);
      card.addEventListener('click', () => selectNode(t.current));
      card.addEventListener('mouseenter', () => { hover = t.name; paint(); });
      card.addEventListener('mouseleave', () => { hover = null; paint(); });
      cards.set(t.name, card);
      grid.appendChild(card);
    }
    groups.appendChild(el('div', { class: 'mgroup' }, [
      el('h3', {}, [el('span', { text: name || '(top level)' }), el('span', { class: 'n', text: String(ts.length) })]),
      grid,
    ]));
  }
  const layer = svg('svg', { class: 'maplinks' });
  const defs = svg('defs');
  for (const [id, v] of [['mk-out', 'about'], ['mk-in', 'refines']]) {
    const m = svg('marker', { id: id, viewBox: '0 0 10 10', refX: '9', refY: '5', markerUnits: 'userSpaceOnUse', markerWidth: '9', markerHeight: '9', orient: 'auto' });
    m.appendChild(svg('path', { d: 'M1,1 L9,5 L1,9', fill: 'none', style: 'stroke: var(--' + v + ')' }));
    defs.appendChild(m);
  }
  layer.appendChild(defs);
  host.appendChild(layer);
  host.appendChild(groups);

  let cachedBoxes = null;
  function boxes() {
    if (cachedBoxes) return cachedBoxes;
    const origin = host.getBoundingClientRect();
    const m = new Map();
    for (const [name, c] of cards) {
      const r = c.getBoundingClientRect();
      m.set(name, { x: r.left - origin.left + host.scrollLeft + r.width / 2, y: r.top - origin.top + host.scrollTop + r.height / 2, w: r.width, h: r.height });
    }
    cachedBoxes = m;
    return m;
  }
  // The topic in focus is the one under the pointer, or else the selected one.
  function paint() {
    const focus = hover || mine;
    const near = new Set();
    const shown = [];
    for (const l of map.links) {
      const hot = !!focus && (l.from === focus || l.to === focus);
      if (hot) { near.add(l.from); near.add(l.to); }
      if (hot || state.mapAll) shown.push({ l: l, hot: hot });
    }
    for (const [name, c] of cards) {
      const t = byName.get(name);
      const off = (state.filter.kind && t.kind !== state.filter.kind) || (state.filter.agent && t.agent !== state.filter.agent);
      c.classList.toggle('dim', !!(off || (focus && !near.has(name) && name !== focus)));
      c.classList.toggle('nb', !!focus && near.has(name) && name !== focus);
      c.classList.toggle('sel', name === mine);
    }
    const bx = boxes();
    layer.setAttribute('width', host.scrollWidth);
    layer.setAttribute('height', host.scrollHeight);
    for (const p of Array.from(layer.querySelectorAll('path.link'))) p.remove();
    for (const { l, hot } of shown) {
      const a = bx.get(l.from), b = bx.get(l.to);
      if (!a || !b) continue;
      const out = !focus || l.from === focus;
      layer.appendChild(svg('path', { class: 'link ' + (out ? 'out' : 'in') + (hot ? '' : ' faint'), d: linkPath(a, b),
        'stroke-width': (1.2 + Math.min(2.4, Math.log2(l.n + 1) * 0.5)).toFixed(1), 'marker-end': 'url(#' + (out ? 'mk-out' : 'mk-in') + ')' }));
    }
    if (focus) {
      const t = byName.get(focus);
      const outs = map.links.filter(l => l.from === focus).length, ins = map.links.filter(l => l.to === focus).length;
      notice.textContent = t.name + ': ' + (t.isLog ? count(t.count, 'episode', 'episodes') : count(t.count, 'version', 'versions')) +
        ', links to ' + count(outs, 'topic', 'topics') + ', linked from ' + count(ins, 'topic', 'topics') + '.';
    } else {
      notice.textContent = count(map.topics.length, 'topic', 'topics') + ' (one for each ref), ' + count(map.links.length, 'link', 'links') +
        ' between them. Point at a topic to see its links, and click it to read it.';
    }
  }
  paint();
  host.scrollLeft = keep.left;
  host.scrollTop = keep.top;
}

async function loadGraph() {
  try {
    if (state.view === 'map') {
      state.mapGraph = await state.src.graph({ focus: null, hops: 0, limit: 1, all: true });
      renderGraph();
    } else {
      state.graph = await state.src.graph(state.window);
      renderGraph(state.window.focus);
    }
  } catch (e) {
    $('graph-notice').className = 'notice warn';
    $('graph-notice').textContent = 'The graph could not be read: ' + e.message;
  }
}
