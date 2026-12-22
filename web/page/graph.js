// ---------------------------------------------------------------------
// Pure helpers. They use no DOM, so node can run them for a check.
// ---------------------------------------------------------------------

// The first 12 hex digits of an id, for labels.
function shortId(id) {
  return typeof id === 'string' && id.indexOf('sha256-') === 0 ? id.slice(7, 19) : String(id);
}

function hashText(t) {
  let h = 2166136261;
  for (let i = 0; i < t.length; i++) { h ^= t.charCodeAt(i); h = Math.imul(h, 16777619); }
  return h >>> 0;
}

// A colour for each kind of memory, always the same for the same kind.
function kindHue(kind) { return kind == null ? 0 : (hashText(kind) % 360); }

function timeOf(t) {
  if (t == null) return null;
  const n = Date.parse(t);
  return isNaN(n) ? null : n;
}

// Newest first by created time, then by id. A node with no time goes last.
function newestFirst(a, b) {
  const ta = timeOf(a.created), tb = timeOf(b.created);
  if (ta !== tb) {
    if (ta == null) return 1;
    if (tb == null) return -1;
    return tb - ta;
  }
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
}

// The window of a whole graph, as /api/graph makes it. The static export
// has the whole graph and uses this to show the same window.
function windowGraph(full, opts) {
  const o = Object.assign({ focus: null, hops: 2, limit: 200, all: false }, opts || {});
  const windowInfo = { focus: o.focus, hops: o.hops, limit: o.limit, all: !!o.all };
  const total = { nodes: full.nodes.length, edges: full.edges.length };
  if (o.all) {
    return { nodes: full.nodes, edges: full.edges, truncated: false, total: total,
             shown: total, seeds: [], window: windowInfo };
  }
  const adj = new Map();
  for (const n of full.nodes) adj.set(n.id, []);
  for (const e of full.edges) {
    if (adj.has(e.src)) adj.get(e.src).push(e.dst);
    if (adj.has(e.dst)) adj.get(e.dst).push(e.src);
  }
  let seeds;
  if (o.focus) {
    seeds = [o.focus];
  } else {
    seeds = full.nodes.filter(n => n.status === 'head').sort(newestFirst).slice(0, o.limit).map(n => n.id);
  }
  const shown = new Set(seeds);
  let frontier = seeds.slice();
  for (let h = 0; h < o.hops && frontier.length; h++) {
    const next = [];
    for (const id of frontier) {
      for (const x of adj.get(id) || []) {
        if (!shown.has(x)) { shown.add(x); next.push(x); }
      }
    }
    frontier = next;
  }
  const nodes = full.nodes.filter(n => shown.has(n.id));
  const edges = full.edges.filter(e => shown.has(e.src) && shown.has(e.dst));
  return { nodes: nodes, edges: edges,
           truncated: nodes.length < total.nodes || edges.length < total.edges,
           total: total, shown: { nodes: nodes.length, edges: edges.length },
           seeds: seeds, window: windowInfo };
}

// The seal of a memory or a ref: nine cells, each one of eight carved
// strokes. A memory id (sha256-<64 hex>) gives the cells by its first nine hex
// digits. Any other text, such as the name of a ref, goes through two FNV-1a
// hashes first, so that a topic keeps its seal when its memory is replaced.
// The result is a list of nine numbers from 0 to 7. (Like the randomart of an
// ssh key, it lets a person tell hashes apart at a glance; unlike it, each
// cell is one hex digit and there is no random walk.)
function sealCells(seed) {
  let hex;
  if (/^sha256-[0-9a-f]{64}$/.test(seed)) hex = seed.slice(7, 16);
  else {
    hex = '';
    for (const basis of [0x811c9dc5, 0x01000193 ^ 0x5bd1e995]) {
      let h = basis >>> 0;
      for (let i = 0; i < seed.length; i++) { h ^= seed.charCodeAt(i); h = Math.imul(h, 0x01000193) >>> 0; }
      hex += h.toString(16).padStart(8, '0');
    }
    hex = hex.slice(0, 9);
  }
  return Array.from(hex, c => parseInt(c, 16) & 7);
}

// The topic map: one topic for each ref, and the links between topics.
// A topic owns the memory that its ref holds now and the chain behind it
// (what that memory supersedes, and the episode that it follows), so a log
// of 90 episodes is one topic. A memory that two refs reach stays with the
// first ref by name, and a ref's own memory always stays with that ref.
// A link goes from topic A to topic B if a memory of A has an edge to a
// memory of B, or an about-ref link to the ref of B. `refs` is the list of
// /api/refs.
function topicMap(graph, refs) {
  const node = new Map(graph.nodes.map(n => [n.id, n]));
  const out = new Map();
  for (const e of graph.edges) {
    if (!out.has(e.src)) out.set(e.src, []);
    out.get(e.src).push(e);
  }
  const topics = (refs || []).filter(r => !r.error && node.has(r.current))
    .map(r => ({ name: r.name, current: r.current, ids: new Set(), steps: 0, episodes: 0 }))
    .sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
  const owner = new Map();
  for (const t of topics) if (!owner.has(t.current)) { owner.set(t.current, t); t.ids.add(t.current); }
  for (const t of topics) {
    const todo = [t.current];
    while (todo.length) {
      for (const e of out.get(todo.pop()) || []) {
        if ((e.kind !== 'supersedes' && e.kind !== 'follows') || owner.has(e.dst) || !node.has(e.dst)) continue;
        owner.set(e.dst, t);
        t.ids.add(e.dst);
        if (e.kind === 'follows') t.episodes++; else t.steps++;
        todo.push(e.dst);
      }
    }
  }
  const links = new Map();
  const link = (a, b, kind) => {
    if (!a || !b || a === b) return;
    const key = a.name + '\n' + b.name;
    if (!links.has(key)) links.set(key, { from: a.name, to: b.name, n: 0, kinds: new Set() });
    const l = links.get(key);
    l.n++;
    l.kinds.add(kind);
  };
  for (const e of graph.edges) link(owner.get(e.src), owner.get(e.dst), e.kind);
  // An about-ref link names a ref, so it leads to the topic of that ref.
  const byName = new Map(topics.map(t => [t.name, t]));
  for (const n of graph.nodes) for (const r of n.aboutRefs || []) link(owner.get(n.id), byName.get(r), 'about-ref');
  for (const t of topics) {
    const n = node.get(t.current);
    t.kind = n.kind; t.agent = n.agent; t.created = n.created; t.line = n.line;
    const slash = t.name.lastIndexOf('/');
    t.group = slash < 0 ? '' : t.name.slice(0, slash);
    t.tail = t.name.slice(slash + 1);
    t.count = t.ids.size;
    t.isLog = t.episodes > t.steps;
  }
  return { topics: topics, links: Array.from(links.values()), owner: new Map(Array.from(owner, ([id, t]) => [id, t.name])) };
}
