// ---- data sources -----------------------------------------------------

function liveSource() {
  async function get(path, params) {
    const qs = params ? '?' + new URLSearchParams(params).toString() : '';
    const r = await fetch(path + qs, { headers: { Accept: 'application/json' }, cache: 'no-store' });
    let j = null;
    try { j = await r.json(); } catch (e) { j = null; }
    if (!r.ok) throw new Error((j && j.error) || ('HTTP ' + r.status));
    return j;
  }
  return {
    live: true,
    stats: () => get('/api/stats'),
    graph: (w) => {
      const p = { hops: String(w.hops), limit: String(w.limit) };
      if (w.focus) p.focus = w.focus;
      if (w.all) p.all = '1';
      return get('/api/graph', p);
    },
    memory: (id) => get('/api/memory/' + encodeURIComponent(id)),
    refs: () => get('/api/refs'),
    pages: () => get('/api/pages'),
    search: (q, limit, hops) => get('/api/search', { q: q, limit: String(limit), hops: String(hops) }),
    plan: () => get('/api/gc/plan'),
    explain: (id) => get('/api/gc/explain/' + encodeURIComponent(id)),
    trash: () => get('/api/trash'),
    verify: () => get('/api/verify'),
    check: () => get('/api/check'),
  };
}

function staticSource(data) {
  const part = (v) => {
    if (v && typeof v === 'object' && typeof v.error === 'string' && Object.keys(v).length === 1) throw new Error(v.error);
    return v;
  };
  const found = (v, what) => { if (v == null) throw new Error(what + ' is not in this export.'); return v; };
  return {
    live: false,
    generatedAt: data.generatedAt,
    stats: async () => part(data.stats),
    graph: async (w) => windowGraph(part(data.graph), w),
    memory: async (id) => found(part(data.memories)[id], 'This memory'),
    refs: async () => part(data.refs),
    // The pages from the refs and the memories of the export.
    pages: async () => {
      // An export from this version has the pages; an older one has only
      // the refs and the memories.
      if (data.pages && !data.pages.error) return data.pages;
      const ms = part(data.memories);
      return { pages: part(data.refs).refs.map(r => {
        if (r.error) return { name: r.name, error: r.error };
        const m = ms[r.current];
        if (!m) return { name: r.name, id: r.current, error: 'This memory is not in this export.' };
        return { name: r.name, id: r.current, history: r.history || [], kind: m.kind, agent: m.agent, created: m.created, body: m.body };
      }) };
    },
    search: async (q, limit) => staticSearch(part(data.memories), q, limit),
    plan: async () => part(data.plan),
    explain: async (id) => found(part(data.explain)[id], 'The GC explanation of this id'),
    trash: async () => part(data.trash),
    verify: async () => part(data.verify),
    check: async () => found(part(data.check), 'The check report'),
  };
}

// ---- state ------------------------------------------------------------

const state = {
  src: null,
  tab: 'wiki',
  pages: null,
  pagesError: null,
  wikiPage: null,
  wikiHome: null,
  stats: null,
  graph: null,
  mapGraph: null,
  topicOwner: null,
  view: 'map',
  mapAll: false,
  gcGraph: null,
  refs: null,
  plan: null,
  trash: null,
  window: { focus: null, hops: 2, limit: 200, all: false },
  filter: { kind: '', agent: '', ref: '' },
  selected: null,
  hits: new Set(),
  lastSearch: null,
  verifyFingerprint: null,
  compact: true,
  check: null,
  checkError: null,
  checkFilter: { kind: '', level: '' },
};

const $ = (id) => document.getElementById(id);

function setStatus(text, bad) {
  const s = $('status');
  s.textContent = text;
  s.className = bad ? 'bad' : '';
}

// id -> [{name, gen, kept}]: the refs that point at each id now or before.
function refMarks() {
  const marks = new Map();
  const refs = state.refs && state.refs.refs ? state.refs.refs : [];
  const kept = state.refs ? state.refs.kept : 0;
  for (const r of refs) {
    if (r.error) continue;
    [r.current].concat(r.history || []).forEach((id, gen) => {
      if (!marks.has(id)) marks.set(id, []);
      marks.get(id).push({ name: r.name, gen: gen, kept: gen <= kept });
    });
  }
  return marks;
}

let nodeIndex = null;
let nodeIndexGraphs = [null, null, null];
function nodeInfo(id) {
  const gs = [state.graph, state.mapGraph, state.gcGraph];
  if (!nodeIndex || gs[0] !== nodeIndexGraphs[0] || gs[1] !== nodeIndexGraphs[1] || gs[2] !== nodeIndexGraphs[2]) {
    nodeIndex = new Map();
    for (let k = gs.length - 1; k >= 0; k--) {
      if (!gs[k]) continue;
      for (const n of gs[k].nodes) nodeIndex.set(n.id, n);
    }
    nodeIndexGraphs = gs;
  }
  return nodeIndex.get(id) || null;
}
